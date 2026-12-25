using System.IO.Pipes;
using System.Runtime.InteropServices;
using System.Text;
using Haiyin.Core.Pty;

namespace Haiyin.Core.Tests;

/// <summary>W16：终端附着——帧协议、回放清理、脱附键，以及真实伪终端 + 命名管道 + haiyin.exe attach 的整条链路。</summary>
public class W16Tests
{
    private static readonly string Cmd = Path.Combine(Environment.SystemDirectory, "cmd.exe");
    private static readonly TimeSpan Timeout = TimeSpan.FromSeconds(20);

    // ---------------- 协议 ----------------

    [Fact]
    public async Task FramesRoundTripIncludingEmptyAndLarge()
    {
        var large = new byte[PtyAttachProtocol.MaxPayload];
        Random.Shared.NextBytes(large);
        using var stream = new MemoryStream();
        stream.Write(PtyAttachProtocol.Encode(PtyFrameType.Data, "中\u001b[31m"u8));
        stream.Write(PtyAttachProtocol.Encode(PtyFrameType.Data, large));
        stream.Write(PtyAttachProtocol.EncodeResize(120, 36));
        stream.Write(PtyAttachProtocol.Encode(PtyFrameType.Detach));
        stream.Position = 0;

        Assert.Equal("中\u001b[31m", Encoding.UTF8.GetString((await PtyAttachProtocol.ReadFrameAsync(stream))!.Value.Payload));
        Assert.Equal(large, (await PtyAttachProtocol.ReadFrameAsync(stream))!.Value.Payload);
        var resize = (await PtyAttachProtocol.ReadFrameAsync(stream))!.Value;
        Assert.Equal([0, 120, 0, 36], resize.Payload);
        Assert.Equal(((short)120, (short)36), PtyAttachProtocol.DecodeResize(resize.Payload));
        var detach = (await PtyAttachProtocol.ReadFrameAsync(stream))!.Value;
        Assert.Equal(PtyFrameType.Detach, detach.Type);
        Assert.Empty(detach.Payload);
        Assert.Null(await PtyAttachProtocol.ReadFrameAsync(stream));
    }

    [Fact]
    public async Task BadFramesAreRejected()
    {
        Assert.Equal([0x01, 0, 0, 0, 2, (byte)'h', (byte)'i'], PtyAttachProtocol.Encode(PtyFrameType.Data, "hi"u8));
        await Assert.ThrowsAsync<EndOfStreamException>(() => PtyAttachProtocol.ReadFrameAsync(new MemoryStream([1, 0, 0])));
        await Assert.ThrowsAsync<EndOfStreamException>(() => PtyAttachProtocol.ReadFrameAsync(new MemoryStream([1, 0, 0, 0, 5, 1])));
        await Assert.ThrowsAsync<InvalidDataException>(() => PtyAttachProtocol.ReadFrameAsync(new MemoryStream([9, 0, 0, 0, 0])));
        await Assert.ThrowsAsync<InvalidDataException>(() => PtyAttachProtocol.ReadFrameAsync(new MemoryStream([1, 0xFF, 0, 0, 0])));
        Assert.Throws<InvalidDataException>(() => PtyAttachProtocol.DecodeResize([1, 2]));
        Assert.Throws<ArgumentOutOfRangeException>(() => PtyAttachProtocol.Encode(PtyFrameType.Data, new byte[PtyAttachProtocol.MaxPayload + 1]));
    }

    [Fact]
    public async Task HandshakeLineDoesNotSwallowFollowingFrames()
    {
        using var stream = new MemoryStream();
        await PtyAttachProtocol.WriteLineAsync(stream, new PtyAttachRequest("s1", 100, 30));
        Assert.Equal("""{"sessionId":"s1","cols":100,"rows":30}""" + "\n", Encoding.UTF8.GetString(stream.ToArray()));
        stream.Write(PtyAttachProtocol.Encode(PtyFrameType.Detach));
        stream.Position = 0;

        Assert.Equal(new PtyAttachRequest("s1", 100, 30), await PtyAttachProtocol.ReadLineAsync<PtyAttachRequest>(stream));
        Assert.Equal(PtyFrameType.Detach, (await PtyAttachProtocol.ReadFrameAsync(stream))!.Value.Type);
    }

    [Fact]
    public void ReplayDropsTerminalQueriesAndPartialHead()
    {
        const string kept = "\u001b[?2004h\u001b[2 q\u001b[>4;2m\u001b[1;1H中文\u001b[0m";
        const string queries = "\u001b[c\u001b[>0c\u001b[6n\u001b[?6n\u001b[>0q\u001b[?2026$p\u001b[?u\u001b]11;?\u0007\u001b]4;1;?\u001b\\\u001bP+q544e\u001b\\";
        Assert.Equal(kept, Encoding.UTF8.GetString(PtyReplay.Sanitize(Encoding.UTF8.GetBytes(queries + kept + queries), truncated: false)));
        Assert.Equal("\u001b[0mok", Encoding.UTF8.GetString(PtyReplay.Sanitize(Encoding.UTF8.GetBytes(";31m残\u001b[0mok"), truncated: true)));
    }

    [Theory]
    [InlineData("abc\u001dxyz", "abc", true)]
    [InlineData("\u001b[221;27;29;1;8;1_", "", true)] // Win32 输入模式：按下
    [InlineData("\u001b[221;27;29;0;8;1_", "\u001b[221;27;29;0;8;1_", false)] // 抬起不算
    [InlineData("\u001b[93;5u", "", true)]
    [InlineData("\u0003\u001b[A\u001b", "\u0003\u001b[A\u001b", false)] // Ctrl+C、方向键、单按 Esc 原样转发
    [InlineData("中文]", "中文]", false)]
    public void DetachKeyIsRecognizedAndOthersPassThrough(string input, string forward, bool detached) =>
        Assert.Equal((forward, detached), new DetachKeyScanner().Scan(input));

    [Fact]
    public void DetachKeyIsRecognizedAcrossReads()
    {
        var scanner = new DetachKeyScanner();
        Assert.Equal(("a\u001b[221;27", false), scanner.Scan("a\u001b[221;27"));
        Assert.Equal(("", true), scanner.Scan(";29;1;8;1_"));
    }

    // ---------------- 真实伪终端 ----------------

    private sealed class Fixture : IDisposable
    {
        public Fixture()
        {
            Pty = ConPtySession.Start(new ConPtyStartInfo { FileName = Cmd, Arguments = ["/q", "/k", "prompt $G"], WorkingDirectory = Dir.Path });
            Server = new PtyAttachServer(PipeName, id => id == "s1" ? Pty : null);
        }

        public TempDir Dir { get; } = new();
        public string PipeName { get; } = "haiyin-test-" + Guid.NewGuid().ToString("N");
        public ConPtySession Pty { get; }
        public PtyAttachServer Server { get; }

        public Task<PtyAttachClient> AttachAsync(string id = "s1") => PtyAttachClient.ConnectAsync(PipeName, id, 100, 30, Timeout);

        public void Dispose()
        {
            Server.Dispose();
            Pty.Dispose();
            Dir.Dispose();
        }
    }

    private static async Task<string> ReadUntilAsync(PtyAttachClient client, string needle)
    {
        using var cts = new CancellationTokenSource(Timeout);
        var bytes = new List<byte>();
        while (true)
        {
            var frame = await client.ReadAsync(cts.Token) ?? throw new InvalidOperationException("连接断开，已收到：" + Text());
            bytes.AddRange(frame.Payload);
            if (Text().Contains(needle, StringComparison.Ordinal))
            {
                return Text();
            }
        }

        string Text() => Ansi.Strip(Encoding.UTF8.GetString(bytes.ToArray()));
    }

    private static async Task WaitForAsync(Func<bool> condition, Func<string>? describe = null)
    {
        var deadline = DateTime.UtcNow + Timeout;
        while (!condition())
        {
            Assert.True(DateTime.UtcNow < deadline, "等待超时：" + describe?.Invoke());
            await Task.Delay(50);
        }
    }

    [Fact]
    public async Task AttachReplaysHistoryPassesInputResizesAndSurvivesDisconnects()
    {
        using var f = new Fixture();
        f.Pty.SendLine("echo before-%OS%");
        await WaitForAsync(() => f.Pty.RecentOutputText().Contains("before-Windows_NT", StringComparison.Ordinal));

        using (var client = await f.AttachAsync())
        {
            await ReadUntilAsync(client, "before-Windows_NT");
            await client.SendInputAsync("echo 中文-%OS%\r"u8.ToArray());
            await ReadUntilAsync(client, "中文-Windows_NT");
            // 握手尺寸 100 列已生效，改成 90 后程序看到的也是 90
            await client.ResizeAsync(90, 25);
            await client.SendInputAsync("mode con\r"u8.ToArray());
            await ReadUntilAsync(client, "90");
            await client.DetachAsync();
        }
        Assert.False(f.Pty.HasExited);

        // 不打招呼直接断开（等于关掉终端标签页）
        (await f.AttachAsync()).Dispose();
        await Task.Delay(200);
        Assert.False(f.Pty.HasExited);

        // 两个终端可以同时附着，都看得到
        using var a = await f.AttachAsync();
        using var b = await f.AttachAsync();
        await a.SendInputAsync("echo again-%OS%\r"u8.ToArray());
        await Task.WhenAll(ReadUntilAsync(a, "again-Windows_NT"), ReadUntilAsync(b, "again-Windows_NT"));
    }

    [Fact]
    public async Task SessionExitSendsExitFrameAndLaterAttachIsRefused()
    {
        using var f = new Fixture();
        using var client = await f.AttachAsync();
        await client.SendInputAsync("exit\r"u8.ToArray());

        using var cts = new CancellationTokenSource(Timeout);
        PtyFrame? last;
        do
        {
            last = await client.ReadAsync(cts.Token);
        }
        while (last is { Type: PtyFrameType.Data });
        Assert.Equal(PtyFrameType.Exit, last?.Type);

        var ended = await Assert.ThrowsAsync<InvalidOperationException>(() => f.AttachAsync());
        Assert.Contains("已经结束", ended.Message, StringComparison.Ordinal);
        await Assert.ThrowsAsync<InvalidOperationException>(() => f.AttachAsync("没有这个会话"));
    }

    [Fact]
    public async Task GarbageClientDoesNotBreakServer()
    {
        using var f = new Fixture();
        using (var raw = new NamedPipeClientStream(".", f.PipeName, PipeDirection.InOut, PipeOptions.Asynchronous | PipeOptions.CurrentUserOnly))
        {
            await raw.ConnectAsync(5000);
            await raw.WriteAsync("not json\n"u8.ToArray());
        }
        using var client = await f.AttachAsync();
        await client.SendInputAsync("echo ok-%OS%\r"u8.ToArray());
        await ReadUntilAsync(client, "ok-Windows_NT");
    }

    [DllImport("kernel32.dll")]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetConsoleCtrlHandler(IntPtr handler, [MarshalAs(UnmanagedType.Bool)] bool add);

    /// <summary>用真正的 haiyin.exe attach（它自己也跑在一个伪终端里，等同于在 Windows Terminal 中运行）。</summary>
    [Fact]
    public async Task CliAttachRelaysAndCtrlBracketDetachesWithoutStoppingSession()
    {
        // 从脚本 / Git Bash 启动的测试进程可能带「忽略 Ctrl+C」标志，且会传给子进程：先清掉
        SetConsoleCtrlHandler(IntPtr.Zero, false);
        using var f = new Fixture();
        using var terminal = ConPtySession.Start(new ConPtyStartInfo
        {
            FileName = HostedSessionManagerTests.CliExe(),
            Arguments = ["attach", "s1", "--pipe", f.PipeName],
            WorkingDirectory = f.Dir.Path,
        });
        string Dump() => $"[终端] {terminal.RecentOutputText()} [会话] {f.Pty.RecentOutputText()}";
        await WaitForAsync(() => terminal.RecentOutputText().Contains('>', StringComparison.Ordinal), Dump);

        terminal.Write("echo cli-%OS%-中文\r");
        await WaitForAsync(() => terminal.RecentOutputText().Contains("cli-Windows_NT-中文", StringComparison.Ordinal), Dump);
        // Ctrl+C 交给底层程序，不结束 attach
        terminal.Write("ping -n 60 127.0.0.1\r");
        await WaitForAsync(() => f.Pty.RecentOutputText().Contains("TTL=", StringComparison.Ordinal), Dump);
        terminal.SendInterrupt();
        terminal.Write("echo after-%OS%\r");
        await WaitForAsync(() => terminal.RecentOutputText().Contains("after-Windows_NT", StringComparison.Ordinal), Dump);
        Assert.False(terminal.HasExited);

        terminal.Write("\u001d");
        Assert.Equal(0, await terminal.Exited.WaitAsync(Timeout));
        await WaitForAsync(() => terminal.RecentOutputText().Contains("后台会话仍在运行", StringComparison.Ordinal), Dump);
        Assert.False(f.Pty.HasExited);
        f.Pty.SendLine("echo alive-%OS%");
        await WaitForAsync(() => f.Pty.RecentOutputText().Contains("alive-Windows_NT", StringComparison.Ordinal), Dump);
    }
}
