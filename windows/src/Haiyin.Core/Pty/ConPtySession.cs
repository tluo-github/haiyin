using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;
using static Haiyin.Core.Pty.ConPtyNative;

namespace Haiyin.Core.Pty;

/// <summary>启动参数：可执行文件 + 已按 Windows 规则拼好的参数串。</summary>
public sealed record ConPtyStartInfo
{
    /// <summary>可执行文件完整路径（<c>.cmd</c> / <c>.bat</c> 会自动经 <c>cmd.exe /d /s /c</c> 启动）。</summary>
    public required string FileName { get; init; }
    public IReadOnlyList<string> Arguments { get; init; } = [];
    public required string WorkingDirectory { get; init; }
    /// <summary>在继承当前环境变量的基础上追加或覆盖（值为 null 表示删除）。</summary>
    public IReadOnlyDictionary<string, string?> Environment { get; init; } = new Dictionary<string, string?>();
    public short Columns { get; init; } = 120;
    public short Rows { get; init; } = 40;
}

/// <summary>
/// Win32 ConPTY 无黑框托管：CreatePseudoConsole + CreateProcessW（伪终端属性，不弹任何控制台窗口），
/// 进程放进 Job Object（KILL_ON_JOB_CLOSE），海印退出或会话释放时整棵进程树一并回收、不留孤儿。
/// 终端输出只排空并留最近一段供「排错」查看，绝不拿来解析状态（状态只认 hooks，内容只读 JSONL）。
/// </summary>
public sealed class ConPtySession : IDisposable
{
    public const string BracketedPasteStart = "\u001b[200~";
    public const string BracketedPasteEnd = "\u001b[201~";
    private const int TailCapacity = 64 * 1024;

    private readonly IntPtr _pseudoConsole;
    private readonly SafeFileHandle _job;
    private readonly SafeProcessHandle _process;
    private readonly FileStream _input;
    private readonly FileStream _output;
    private readonly Thread _reader;
    private readonly ManualResetEvent _exitEvent;
    private readonly RegisteredWaitHandle _exitWait;
    private readonly TaskCompletionSource<int> _exited = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private readonly object _tailLock = new();
    private readonly object _inputLock = new();
    private readonly LinkedList<byte[]> _tail = new();
    private int _tailBytes;
    private int _disposed;

    private ConPtySession(IntPtr pseudoConsole, SafeFileHandle job, SafeProcessHandle process, int processId, FileStream input, FileStream output)
    {
        _pseudoConsole = pseudoConsole;
        _job = job;
        _process = process;
        ProcessId = processId;
        _input = input;
        _output = output;

        _reader = new Thread(ReadLoop) { IsBackground = true, Name = $"conpty-{processId}" };
        _reader.Start();

        _exitEvent = new ManualResetEvent(false) { SafeWaitHandle = new SafeWaitHandle(process.DangerousGetHandle(), ownsHandle: false) };
        _exitWait = ThreadPool.RegisterWaitForSingleObject(_exitEvent, (_, _) => OnExited(), null, Timeout.Infinite, executeOnlyOnce: true);
    }

    public int ProcessId { get; }

    /// <summary>进程退出（值为退出码）。</summary>
    public Task<int> Exited => _exited.Task;

    public bool HasExited => _exited.Task.IsCompleted;

    /// <summary>收到终端输出（原始字节，可能含 ANSI 控制序列）。只用于排错日志。</summary>
    public event EventHandler<ReadOnlyMemory<byte>>? OutputReceived;

    public static ConPtySession Start(ConPtyStartInfo info)
    {
        ArgumentNullException.ThrowIfNull(info);
        var commandLine = CommandLine.Build(info.FileName, info.Arguments);

        SafeFileHandle? inputRead = null, inputWrite = null, outputRead = null, outputWrite = null;
        var pseudoConsole = IntPtr.Zero;
        var attributeList = IntPtr.Zero;
        var environment = IntPtr.Zero;
        SafeFileHandle? job = null;
        try
        {
            if (!CreatePipe(out inputRead, out inputWrite, IntPtr.Zero, 0) ||
                !CreatePipe(out outputRead, out outputWrite, IntPtr.Zero, 0))
            {
                throw new Win32Exception(Marshal.GetLastWin32Error(), "创建伪终端管道失败");
            }

            var hr = CreatePseudoConsole(new COORD { X = info.Columns, Y = info.Rows }, inputRead, outputWrite, 0, out pseudoConsole);
            if (hr != 0)
            {
                throw new Win32Exception(hr, "创建伪终端失败（需要 Windows 10 1809 及以上）");
            }
            // 伪终端已持有这两端，本进程不再需要。
            inputRead.Dispose();
            outputWrite.Dispose();

            var size = IntPtr.Zero;
            InitializeProcThreadAttributeList(IntPtr.Zero, 1, 0, ref size);
            attributeList = Marshal.AllocHGlobal(size);
            if (!InitializeProcThreadAttributeList(attributeList, 1, 0, ref size) ||
                !UpdateProcThreadAttribute(attributeList, 0, PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE, pseudoConsole, IntPtr.Size, IntPtr.Zero, IntPtr.Zero))
            {
                throw new Win32Exception(Marshal.GetLastWin32Error(), "设置伪终端属性失败");
            }

            var startup = new STARTUPINFOEX { lpAttributeList = attributeList };
            startup.StartupInfo.cb = Marshal.SizeOf<STARTUPINFOEX>();
            // 不让子进程继承本进程（可能被重定向的）标准句柄，只走伪终端。
            startup.StartupInfo.dwFlags = STARTF_USESTDHANDLES;

            environment = Marshal.StringToHGlobalUni(BuildEnvironmentBlock(info.Environment));

            if (!CreateProcess(null, (commandLine + '\0').ToCharArray(), IntPtr.Zero, IntPtr.Zero, false,
                    EXTENDED_STARTUPINFO_PRESENT | CREATE_UNICODE_ENVIRONMENT | CREATE_SUSPENDED,
                    environment, info.WorkingDirectory, ref startup, out var pi))
            {
                throw new Win32Exception(Marshal.GetLastWin32Error(), $"启动失败：{info.FileName}");
            }

            var process = new SafeProcessHandle(pi.hProcess, ownsHandle: true);
            job = CreateKillOnCloseJob();
            if (!AssignProcessToJobObject(job, process))
            {
                var error = Marshal.GetLastWin32Error();
                _ = ResumeThread(pi.hThread);
                _ = CloseHandle(pi.hThread);
                process.Dispose();
                throw new Win32Exception(error, "加入 Job Object 失败");
            }
            _ = ResumeThread(pi.hThread);
            _ = CloseHandle(pi.hThread);

            var input = new FileStream(inputWrite, FileAccess.Write, 1, isAsync: false);
            var output = new FileStream(outputRead, FileAccess.Read, 1, isAsync: false);
            var session = new ConPtySession(pseudoConsole, job, process, pi.dwProcessId, input, output);
            pseudoConsole = IntPtr.Zero;
            job = null;
            inputWrite = null;
            outputRead = null;
            return session;
        }
        finally
        {
            if (attributeList != IntPtr.Zero)
            {
                DeleteProcThreadAttributeList(attributeList);
                Marshal.FreeHGlobal(attributeList);
            }
            if (environment != IntPtr.Zero)
            {
                Marshal.FreeHGlobal(environment);
            }
            if (pseudoConsole != IntPtr.Zero)
            {
                ClosePseudoConsole(pseudoConsole);
            }
            job?.Dispose();
            inputRead?.Dispose();
            inputWrite?.Dispose();
            outputRead?.Dispose();
            outputWrite?.Dispose();
        }
    }

    /// <summary>原样写入（UTF-8）。</summary>
    public void Write(string text)
    {
        ArgumentNullException.ThrowIfNull(text);
        if (HasExited || Volatile.Read(ref _disposed) != 0)
        {
            throw new InvalidOperationException("会话已结束");
        }
        var bytes = Encoding.UTF8.GetBytes(text);
        lock (_inputLock)
        {
            _input.Write(bytes);
            _input.Flush();
        }
    }

    /// <summary>单行文本 + 回车。</summary>
    public void SendLine(string text) => Write(OneLine(text) + "\r");

    /// <summary>括号粘贴（多行原样送达，不会被逐行当成回车提交）+ 回车。</summary>
    public void SendPaste(string text) => Write(PasteSequence(text));

    public void SendEscape() => Write("\u001b");

    public void SendInterrupt() => Write("\u0003");

    public void Resize(short columns, short rows)
    {
        if (Volatile.Read(ref _disposed) == 0)
        {
            _ = ResizePseudoConsole(_pseudoConsole, new COORD { X = columns, Y = rows });
        }
    }

    /// <summary>立即结束整棵进程树。</summary>
    public void Kill()
    {
        if (Volatile.Read(ref _disposed) == 0)
        {
            _ = TerminateJobObject(_job, 1);
        }
    }

    /// <summary>最近一段终端输出（原始字节转文本、去掉 ANSI 控制序列），仅供排错查看。</summary>
    public string RecentOutputText()
    {
        byte[] all;
        lock (_tailLock)
        {
            all = _tail.SelectMany(b => b).ToArray();
        }
        return Ansi.Strip(Encoding.UTF8.GetString(all));
    }

    internal static string OneLine(string text) =>
        text.Replace("\r\n", " ", StringComparison.Ordinal).Replace('\n', ' ').Replace('\r', ' ');

    internal static string PasteSequence(string text)
    {
        ArgumentNullException.ThrowIfNull(text);
        // 终端粘贴里的换行按回车字符送；正文里若混进粘贴结束符要去掉，防止提前结束粘贴。
        var body = text.Replace("\r\n", "\r", StringComparison.Ordinal).Replace('\n', '\r')
            .Replace(BracketedPasteEnd, "", StringComparison.Ordinal);
        return BracketedPasteStart + body + BracketedPasteEnd + "\r";
    }

    internal static string BuildEnvironmentBlock(IReadOnlyDictionary<string, string?> overrides)
    {
        var env = new SortedDictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        foreach (System.Collections.DictionaryEntry entry in System.Environment.GetEnvironmentVariables())
        {
            env[(string)entry.Key] = (string?)entry.Value ?? "";
        }
        foreach (var (key, value) in overrides)
        {
            if (value is null)
            {
                env.Remove(key);
            }
            else
            {
                env[key] = value;
            }
        }
        var sb = new StringBuilder();
        foreach (var (key, value) in env)
        {
            if (key.Length == 0 || key.Contains('\0', StringComparison.Ordinal) || value.Contains('\0', StringComparison.Ordinal))
            {
                continue;
            }
            sb.Append(key).Append('=').Append(value).Append('\0');
        }
        // 块以两个 \0 结尾：这里补一个，StringToHGlobalUni 再补一个。
        sb.Append('\0');
        return sb.ToString();
    }

    private static SafeFileHandle CreateKillOnCloseJob()
    {
        var job = CreateJobObject(IntPtr.Zero, null);
        if (job.IsInvalid)
        {
            throw new Win32Exception(Marshal.GetLastWin32Error(), "创建 Job Object 失败");
        }
        var info = new JOBOBJECT_EXTENDED_LIMIT_INFORMATION();
        info.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        if (!SetInformationJobObject(job, JobObjectExtendedLimitInformation, ref info, Marshal.SizeOf<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>()))
        {
            var error = Marshal.GetLastWin32Error();
            job.Dispose();
            throw new Win32Exception(error, "设置 Job Object 失败");
        }
        return job;
    }

    private void ReadLoop()
    {
        var buffer = new byte[8192];
        try
        {
            while (true)
            {
                var read = _output.Read(buffer, 0, buffer.Length);
                if (read <= 0)
                {
                    break;
                }
                var chunk = buffer.AsSpan(0, read).ToArray();
                lock (_tailLock)
                {
                    _tail.AddLast(chunk);
                    _tailBytes += chunk.Length;
                    while (_tailBytes > TailCapacity && _tail.First is { } first)
                    {
                        _tailBytes -= first.Value.Length;
                        _tail.RemoveFirst();
                    }
                }
                OutputReceived?.Invoke(this, chunk);
            }
        }
        catch (Exception ex) when (ex is IOException or ObjectDisposedException)
        {
            // 伪终端关闭后管道断开，正常结束。
        }
    }

    private void OnExited()
    {
        var code = GetExitCodeProcess(_process, out var exitCode) ? unchecked((int)exitCode) : -1;
        _exited.TrySetResult(code);
    }

    public void Dispose()
    {
        if (Interlocked.Exchange(ref _disposed, 1) != 0)
        {
            return;
        }
        // 关 Job 句柄即结束整棵进程树；再关伪终端，输出管道随之断开，读线程退出。
        _job.Dispose();
        ClosePseudoConsole(_pseudoConsole);
        _input.Dispose();
        _reader.Join(TimeSpan.FromSeconds(2));
        _output.Dispose();
        _exitWait.Unregister(null);
        _exitEvent.Dispose();
        if (!_exited.Task.IsCompleted)
        {
            OnExited();
        }
        _process.Dispose();
    }
}
