using System.Diagnostics;
using System.Text;
using Haiyin.Core.Pty;

namespace Haiyin.Core.Tests;

public class ConPtySessionTests
{
    private static readonly string Cmd = Path.Combine(Environment.SystemDirectory, "cmd.exe");

    private static async Task<string> WaitForOutputAsync(ConPtySession session, string needle, TimeSpan timeout)
    {
        var deadline = DateTime.UtcNow + timeout;
        while (DateTime.UtcNow < deadline)
        {
            var text = session.RecentOutputText();
            if (text.Contains(needle, StringComparison.Ordinal))
            {
                return text;
            }
            await Task.Delay(50);
        }
        return session.RecentOutputText();
    }

    [Fact]
    public async Task RunsCommandHiddenAndCapturesOutputAndExitCode()
    {
        using var dir = new TempDir();
        using var session = ConPtySession.Start(new ConPtyStartInfo
        {
            FileName = Cmd,
            Arguments = ["/c", "echo haiyin-ok-%HAIYIN_TEST_VAR%"],
            WorkingDirectory = dir.Path,
            Environment = new Dictionary<string, string?> { ["HAIYIN_TEST_VAR"] = "42" },
        });

        var code = await session.Exited.WaitAsync(TimeSpan.FromSeconds(20));

        Assert.Equal(0, code);
        Assert.True(session.ProcessId > 0);
        Assert.Contains("haiyin-ok-42", await WaitForOutputAsync(session, "haiyin-ok-42", TimeSpan.FromSeconds(5)), StringComparison.Ordinal);
    }

    [Fact]
    public async Task WritesToStdinAndReportsExitCode()
    {
        using var dir = new TempDir();
        using var session = ConPtySession.Start(new ConPtyStartInfo
        {
            FileName = Cmd,
            Arguments = ["/q", "/k"],
            WorkingDirectory = dir.Path,
        });

        session.SendLine("echo typed-%CD%");
        var text = await WaitForOutputAsync(session, "typed-" + dir.Path, TimeSpan.FromSeconds(15));
        Assert.Contains("typed-" + dir.Path, text, StringComparison.Ordinal);

        session.SendLine("exit 7");
        Assert.Equal(7, await session.Exited.WaitAsync(TimeSpan.FromSeconds(15)));
        Assert.Throws<InvalidOperationException>(() => session.SendLine("too late"));
    }

    [Fact]
    public async Task DisposeKillsWholeProcessTree()
    {
        using var dir = new TempDir();
        var marker = "haiyin-job-" + Guid.NewGuid().ToString("N")[..8];
        var session = ConPtySession.Start(new ConPtyStartInfo
        {
            FileName = Cmd,
            Arguments = ["/c", $"title {marker} & ping -n 120 127.0.0.1"],
            WorkingDirectory = dir.Path,
        });
        await WaitForOutputAsync(session, "127.0.0.1", TimeSpan.FromSeconds(15));
        var pings = Process.GetProcessesByName("PING").Where(p => ParentIs(p, session.ProcessId)).ToList();
        Assert.NotEmpty(pings);

        session.Dispose();

        foreach (var ping in pings)
        {
            Assert.True(ping.WaitForExit(10_000), "子进程应随 Job Object 关闭被结束");
        }
        Assert.True(session.HasExited);
        Assert.Throws<ArgumentException>(() => Process.GetProcessById(session.ProcessId).WaitForExit(0));
    }

    [Fact]
    public async Task KillEndsProcess()
    {
        using var dir = new TempDir();
        using var session = ConPtySession.Start(new ConPtyStartInfo { FileName = Cmd, Arguments = ["/q", "/k"], WorkingDirectory = dir.Path });

        session.Kill();

        Assert.Equal(1, await session.Exited.WaitAsync(TimeSpan.FromSeconds(10)));
    }

    /// <summary>回归：进程退出回调与 Dispose 同时发生时不能抛出未处理异常（会让整个程序崩溃）。</summary>
    [Fact]
    public async Task DisposeRacingWithExitNeverCrashes()
    {
        using var dir = new TempDir();
        await Parallel.ForEachAsync(Enumerable.Range(0, 40), new ParallelOptions { MaxDegreeOfParallelism = 4 }, async (i, _) =>
        {
            var session = ConPtySession.Start(new ConPtyStartInfo { FileName = Cmd, Arguments = ["/q", "/k"], WorkingDirectory = dir.Path });
            session.Kill();
            await Task.Delay(i % 4, CancellationToken.None);
            session.Dispose();
            await session.Exited.WaitAsync(TimeSpan.FromSeconds(10), CancellationToken.None);
        });
    }

    [Fact]
    public void StartFailsClearlyForMissingExecutable()
    {
        using var dir = new TempDir();

        var ex = Assert.ThrowsAny<Exception>(() => ConPtySession.Start(new ConPtyStartInfo
        {
            FileName = Path.Combine(dir.Path, "missing.exe"),
            WorkingDirectory = dir.Path,
        }));
        Assert.Contains("missing.exe", ex.Message, StringComparison.Ordinal);
    }

    private static bool ParentIs(Process process, int parentId)
    {
        try
        {
            using var query = new ManagementLite(process.Id);
            return query.ParentId == parentId;
        }
        catch (InvalidOperationException)
        {
            return false;
        }
    }

    /// <summary>用 Toolhelp 快照取父进程 id（避免引入 WMI）。</summary>
    private sealed class ManagementLite : IDisposable
    {
        public ManagementLite(int pid)
        {
            ParentId = Toolhelp.ParentOf(pid) ?? throw new InvalidOperationException();
        }

        public int ParentId { get; }

        public void Dispose()
        {
        }
    }
}

public class PtyTextTests
{
    [Theory]
    [InlineData("simple", "simple")]
    [InlineData("has space", "\"has space\"")]
    [InlineData("", "\"\"")]
    [InlineData("say \"hi\"", "\"say \\\"hi\\\"\"")]
    [InlineData(@"C:\dir with space\", "\"C:\\dir with space\\\\\"")]
    [InlineData(@"a\\b", @"a\\b")]
    public void QuoteFollowsCommandLineToArgvRules(string arg, string expected)
    {
        Assert.Equal(expected, CommandLine.Quote(arg));
    }

    [Fact]
    public void BuildRoutesCmdShimsThroughComSpec()
    {
        var line = CommandLine.Build(@"C:\npm\claude.cmd", ["--permission-mode", "auto"]);

        Assert.EndsWith("/d /s /c \"C:\\npm\\claude.cmd --permission-mode auto\"", line, StringComparison.Ordinal);
        Assert.Contains("cmd.exe", line, StringComparison.OrdinalIgnoreCase);
        Assert.Throws<ArgumentException>(() => CommandLine.Build(@"C:\npm\claude.cmd", ["a & b"]));
        Assert.Equal(@"C:\bin\claude.exe ""hello world""", CommandLine.Build(@"C:\bin\claude.exe", ["hello world"]));
    }

    [Fact]
    public void PasteSequenceWrapsAndNormalizesNewlines()
    {
        var seq = ConPtySession.PasteSequence("第一行\r\n第二行\n第三行\u001b[201~");

        Assert.Equal("\u001b[200~第一行\r第二行\r第三行\u001b[201~\r", seq);
        Assert.Equal("a b c", ConPtySession.OneLine("a\r\nb\nc"));
    }

    [Fact]
    public void EnvironmentBlockInheritsOverridesRemovesAndDoubleTerminates()
    {
        var block = ConPtySession.BuildEnvironmentBlock(new Dictionary<string, string?>
        {
            ["HAIYIN_PANE_ID"] = "pane-1",
            ["PATH"] = null,
        });

        Assert.Contains("HAIYIN_PANE_ID=pane-1\0", block, StringComparison.Ordinal);
        Assert.DoesNotContain("\0PATH=", "\0" + block, StringComparison.OrdinalIgnoreCase);
        Assert.Contains("SystemRoot=", block, StringComparison.OrdinalIgnoreCase);
        Assert.EndsWith("\0\0", block, StringComparison.Ordinal);
    }

    [Fact]
    public void AnsiStripRemovesControlSequences()
    {
        Assert.Equal("hello\nworld", Ansi.Strip("\u001b[31mhello\u001b[0m\r\n\u001b]0;title\u0007world"));
        Assert.Equal("ok", Encoding.UTF8.GetString(Encoding.UTF8.GetBytes(Ansi.Strip("\u001b[?25lok"))));
    }
}
