using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using Haiyin.Core;
using Haiyin.Core.Pty;

namespace Haiyin.Cli;

/// <summary>
/// <c>haiyin attach &lt;会话 id&gt;</c>：把当前终端接到海印后台正在跑的会话上，看实时画面并直接操作。
/// <c>Ctrl+]</c> 或直接关掉终端只是断开，后台会话照常运行。
/// </summary>
internal static class AttachCommand
{
    private const int StdInput = -10;
    private const int StdOutput = -11;
    private const uint EnableWindowInput = 0x0008;
    private const uint EnableExtendedFlags = 0x0080;
    private const uint EnableVirtualTerminalInput = 0x0200;
    private const uint EnableProcessedOutput = 0x0001;
    private const uint EnableWrapAtEolOutput = 0x0002;
    private const uint EnableVirtualTerminalProcessing = 0x0004;
    private const uint DisableNewlineAutoReturn = 0x0008;

    // 开：括号粘贴、Win32 按键上报（会话开头发过的开关可能已滚出历史缓冲，这里补齐）
    private const string EnterModes = "\u001b[?2004h\u001b[?9001h";
    // 关：按键 / 焦点 / 鼠标上报、括号粘贴、扩展键盘协议、备用屏幕；恢复光标与颜色
    private const string LeaveModes = "\u001b[?9001l\u001b[?1004l\u001b[?1000l\u001b[?1002l\u001b[?1003l\u001b[?1006l\u001b[?2004l\u001b[<u\u001b[?1049l\u001b[?25h\u001b[0m";

    private enum Ending
    {
        Detached,
        Exited,
        Lost,
    }

    public static int Run(string[] args)
    {
        if (!TryParse(args, out var sessionId, out var pipeName))
        {
            Console.Error.WriteLine("用法：haiyin attach <会话 id>（一般由海印的「在终端打开」调用）");
            return 2;
        }
        var input = GetStdHandle(StdInput);
        var output = GetStdHandle(StdOutput);
        if (!GetConsoleMode(input, out var inputMode) || !GetConsoleMode(output, out var outputMode))
        {
            Console.Error.WriteLine("haiyin attach：需要在终端窗口里运行");
            return 2;
        }

        PtyAttachClient client;
        try
        {
            client = PtyAttachClient.ConnectAsync(pipeName, sessionId, Console.WindowWidth, Console.WindowHeight, TimeSpan.FromSeconds(8)).GetAwaiter().GetResult();
        }
        catch (InvalidOperationException ex)
        {
            Console.Error.WriteLine("haiyin attach：" + ex.Message);
            return 1;
        }

        var clock = Stopwatch.StartNew();
        Ending ending;
        using var stdout = Console.OpenStandardOutput();
        using (client)
        {
            try
            {
                // 不带行缓冲、回显和 Ctrl+C 处理：Ctrl+C、Esc、方向键都原样交给底层 CLI
                SetConsoleMode(input, EnableVirtualTerminalInput | EnableExtendedFlags | (inputMode & EnableWindowInput));
                SetConsoleMode(output, EnableProcessedOutput | EnableWrapAtEolOutput | EnableVirtualTerminalProcessing | DisableNewlineAutoReturn);
                stdout.Write(Encoding.ASCII.GetBytes(EnterModes));
                ending = RelayAsync(client, input, stdout).GetAwaiter().GetResult();
            }
            finally
            {
                stdout.Write(Encoding.ASCII.GetBytes(LeaveModes));
                stdout.Flush();
                SetConsoleMode(output, outputMode);
                SetConsoleMode(input, inputMode);
            }
        }

        Console.WriteLine();
        switch (ending)
        {
            case Ending.Detached:
                Console.WriteLine("已断开终端视图，后台会话仍在运行。");
                return 0;
            case Ending.Exited:
                Console.WriteLine("会话已结束。");
                // 刚接上就结束多半是启动失败：以非 0 退出，让终端保留标签页好看清报错
                return clock.Elapsed < TimeSpan.FromSeconds(10) ? 1 : 0;
            default:
                Console.WriteLine("与海印的连接已断开（海印可能已退出）。");
                return 1;
        }
    }

    private static bool TryParse(string[] args, out string sessionId, out string pipeName)
    {
        sessionId = "";
        pipeName = HaiyinPaths.Default.PtyAttachPipeName;
        for (var i = 0; i < args.Length; i++)
        {
            if (args[i] == "--pipe" && i + 1 < args.Length)
            {
                pipeName = args[++i];
            }
            else if (sessionId.Length == 0 && !args[i].StartsWith('-'))
            {
                sessionId = args[i];
            }
            else
            {
                return false;
            }
        }
        return sessionId.Length > 0 && pipeName.All(c => char.IsAsciiLetterOrDigit(c) || c == '-');
    }

    private static async Task<Ending> RelayAsync(PtyAttachClient client, IntPtr input, Stream stdout)
    {
        var detached = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        // 读键盘会一直阻塞，放后台线程，进程退出时随之结束
        new Thread(() => ReadKeyboard(client, input, detached)) { IsBackground = true, Name = "attach-input" }.Start();
        using var stop = new CancellationTokenSource();
        var resize = WatchSizeAsync(client, stop.Token);
        var receive = ReceiveAsync(client, stdout);

        var first = await Task.WhenAny(receive, detached.Task).ConfigureAwait(false);
        await stop.CancelAsync().ConfigureAwait(false);
        await resize.ConfigureAwait(false);
        return first == receive ? await receive.ConfigureAwait(false) : Ending.Detached;
    }

    private static async Task<Ending> ReceiveAsync(PtyAttachClient client, Stream stdout)
    {
        try
        {
            while (await client.ReadAsync().ConfigureAwait(false) is { } frame)
            {
                if (frame.Type == PtyFrameType.Exit)
                {
                    return Ending.Exited;
                }
                if (frame.Type == PtyFrameType.Data)
                {
                    stdout.Write(frame.Payload);
                    stdout.Flush();
                }
            }
        }
        catch (Exception ex) when (ex is IOException or InvalidDataException or ObjectDisposedException)
        {
            // 主动脱附后管道已关，或终端没了
        }
        return Ending.Lost;
    }

    private static void ReadKeyboard(PtyAttachClient client, IntPtr input, TaskCompletionSource detached)
    {
        var scanner = new DetachKeyScanner();
        // 按 UTF-16 读再转 UTF-8：直接按字节读控制台，中文在部分系统上会丢；编码器保留跨次的代理对
        var encoder = new UTF8Encoding(false).GetEncoder();
        var chars = new char[4096];
        try
        {
            while (ReadConsole(input, chars, chars.Length, out var count, IntPtr.Zero))
            {
                if (count == 0)
                {
                    continue;
                }
                var (forward, detach) = scanner.Scan(new string(chars, 0, count));
                var bytes = new byte[Encoding.UTF8.GetMaxByteCount(forward.Length + 1)];
                var length = encoder.GetBytes(forward, bytes, flush: false);
                if (length > 0)
                {
                    client.SendInputAsync(bytes.AsMemory(0, length)).GetAwaiter().GetResult();
                }
                if (detach)
                {
                    client.DetachAsync().GetAwaiter().GetResult();
                    detached.TrySetResult();
                    return;
                }
            }
        }
        catch (Exception ex) when (ex is IOException or ObjectDisposedException)
        {
            // 连接断了：由接收端收尾
        }
    }

    private static async Task WatchSizeAsync(PtyAttachClient client, CancellationToken cancellationToken)
    {
        try
        {
            var last = (Console.WindowWidth, Console.WindowHeight);
            while (true)
            {
                await Task.Delay(200, cancellationToken).ConfigureAwait(false);
                var now = (Console.WindowWidth, Console.WindowHeight);
                if (now != last)
                {
                    last = now;
                    await client.ResizeAsync(now.WindowWidth, now.WindowHeight).ConfigureAwait(false);
                }
            }
        }
        catch (Exception ex) when (ex is IOException or ObjectDisposedException or OperationCanceledException)
        {
            // 断开了
        }
    }

    [DllImport("kernel32.dll", SetLastError = true)]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    private static extern IntPtr GetStdHandle(int nStdHandle);

    [DllImport("kernel32.dll", SetLastError = true)]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetConsoleMode(IntPtr hConsoleHandle, out uint lpMode);

    [DllImport("kernel32.dll", SetLastError = true)]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetConsoleMode(IntPtr hConsoleHandle, uint dwMode);

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode, EntryPoint = "ReadConsoleW")]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool ReadConsole(IntPtr hConsoleInput, [Out] char[] lpBuffer, int nNumberOfCharsToRead, out int lpNumberOfCharsRead, IntPtr pInputControl);
}
