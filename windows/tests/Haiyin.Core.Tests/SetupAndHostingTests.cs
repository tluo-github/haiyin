using System.Text.Json.Nodes;
using Haiyin.Core.Hooks;
using Haiyin.Core.Hosting;
using Haiyin.Core.Models;
using Haiyin.Core.Setup;
using Haiyin.Core.Storage;

namespace Haiyin.Core.Tests;

public class ClaudeWorkspaceTrustTests
{
    [Theory]
    [InlineData(@"D:\Code\haiyin", "D:/Code/haiyin")]
    [InlineData(@"D:\Code\haiyin\", "D:/Code/haiyin")]
    [InlineData(@"D:\", "D:/")]
    public void ProjectKeyUsesForwardSlashes(string dir, string expected)
    {
        Assert.Equal(expected, ClaudeWorkspaceTrust.ProjectKey(dir));
    }

    [Fact]
    public void EnsureTrustedOnlyTouchesOneKeyAndIsIdempotent()
    {
        using var dir = new TempDir();
        var config = Path.Combine(dir.Path, ".claude.json");
        File.WriteAllText(config, """
            {"numStartups": 42, "machineID": "abc",
             "projects": {"D:/other": {"hasTrustDialogAccepted": true, "allowedTools": ["x"]},
                          "D:/work": {"history": [1, 2], "hasTrustDialogAccepted": false}}}
            """);

        Assert.True(ClaudeWorkspaceTrust.EnsureTrusted(config, @"D:\work"));
        Assert.False(ClaudeWorkspaceTrust.EnsureTrusted(config, @"D:\work\"));
        Assert.True(ClaudeWorkspaceTrust.IsTrusted(config, @"D:\work"));

        var root = JsonNode.Parse(File.ReadAllText(config))!;
        Assert.Equal(42, root["numStartups"]!.GetValue<int>());
        Assert.Equal("abc", root["machineID"]!.GetValue<string>());
        Assert.Equal("x", root["projects"]!["D:/other"]!["allowedTools"]![0]!.GetValue<string>());
        Assert.Equal(2, root["projects"]!["D:/work"]!["history"]!.AsArray().Count);
        Assert.True(root["projects"]!["D:/work"]!["hasTrustDialogAccepted"]!.GetValue<bool>());
    }

    [Fact]
    public void EnsureTrustedCreatesMissingFileAndRefusesInvalidJson()
    {
        using var dir = new TempDir();
        var config = Path.Combine(dir.Path, ".claude.json");

        Assert.True(ClaudeWorkspaceTrust.EnsureTrusted(config, @"D:\new"));
        Assert.True(ClaudeWorkspaceTrust.IsTrusted(config, @"D:\new"));

        File.WriteAllText(config, "{ broken");
        Assert.ThrowsAny<Exception>(() => ClaudeWorkspaceTrust.EnsureTrusted(config, @"D:\new"));
        Assert.Equal("{ broken", File.ReadAllText(config));
    }
}

public class CliEnvironmentServiceTests
{
    [Fact]
    public void FindsExecutablesOnPathPreferringExeAndKnownLocations()
    {
        using var dir = new TempDir();
        var a = Directory.CreateDirectory(Path.Combine(dir.Path, "a")).FullName;
        var b = Directory.CreateDirectory(Path.Combine(dir.Path, "b")).FullName;
        File.WriteAllText(Path.Combine(a, "agy.cmd"), "");
        File.WriteAllText(Path.Combine(b, "agy.exe"), "");
        var env = new Dictionary<string, string?> { ["PATH"] = $"{a};\"{b}\";", ["LOCALAPPDATA"] = Path.Combine(dir.Path, "none") };
        var service = new CliEnvironmentService(dir.Path, k => env.GetValueOrDefault(k));

        Assert.Equal(Path.Combine(b, "agy.exe"), service.FindAgy());
        Assert.Null(service.FindOnPath("claude"));

        var local = Path.Combine(dir.Path, ".local", "bin", "claude.exe");
        Directory.CreateDirectory(Path.GetDirectoryName(local)!);
        File.WriteAllText(local, "");
        Assert.Equal(local, service.FindClaude());
    }

    [Fact]
    public void FindsGitBashFromOverrideOrGitOnPath()
    {
        using var dir = new TempDir();
        var gitCmd = Directory.CreateDirectory(Path.Combine(dir.Path, "Git", "cmd")).FullName;
        var gitBin = Directory.CreateDirectory(Path.Combine(dir.Path, "Git", "bin")).FullName;
        File.WriteAllText(Path.Combine(gitCmd, "git.exe"), "");
        File.WriteAllText(Path.Combine(gitBin, "bash.exe"), "");
        var env = new Dictionary<string, string?> { ["PATH"] = gitCmd };

        Assert.Equal(Path.Combine(gitBin, "bash.exe"), new CliEnvironmentService(dir.Path, k => env.GetValueOrDefault(k)).FindGitBash());
        Assert.Null(new CliEnvironmentService(dir.Path, _ => null).FindGitBash());
    }

    [Theory]
    [InlineData("{\n  \"loggedIn\": true,\n  \"authMethod\": \"claude.ai\",\n  \"email\": \"x@example.com\"\n}", true, "claude.ai", "x@example.com")]
    [InlineData("warning: something\n{\"loggedIn\": false}", false, null, null)]
    public void ParsesAuthStatus(string output, bool loggedIn, string? method, string? email)
    {
        Assert.Equal(new ClaudeAuthInfo(loggedIn, method, email), CliEnvironmentService.ParseAuthStatus(output));
    }

    [Theory]
    [InlineData("")]
    [InlineData("Not logged in")]
    [InlineData("{ broken")]
    public void UnparseableAuthStatusIsNull(string output)
    {
        Assert.Null(CliEnvironmentService.ParseAuthStatus(output));
    }
}

public class CliDeployerTests
{
    [Fact]
    public void CopiesNewAndChangedFilesOnlyIncludingSubfolders()
    {
        using var dir = new TempDir();
        var source = Directory.CreateDirectory(Path.Combine(dir.Path, "cli")).FullName;
        var target = Path.Combine(dir.Path, "bin");
        File.WriteAllText(Path.Combine(source, "haiyin.exe"), "exe-v1");
        Directory.CreateDirectory(Path.Combine(source, "runtimes", "win-x64"));
        File.WriteAllText(Path.Combine(source, "runtimes", "win-x64", "e_sqlite3.dll"), "native");

        Assert.Equal(new CliDeployer.Result(2, 0, 0), CliDeployer.Deploy(source, target));
        Assert.Equal("native", File.ReadAllText(Path.Combine(target, "runtimes", "win-x64", "e_sqlite3.dll")));
        Assert.Equal(new CliDeployer.Result(0, 2, 0), CliDeployer.Deploy(source, target));

        File.WriteAllText(Path.Combine(source, "haiyin.exe"), "exe-v2-longer");
        Assert.Equal(new CliDeployer.Result(1, 1, 0), CliDeployer.Deploy(source, target));
        Assert.Equal("exe-v2-longer", File.ReadAllText(Path.Combine(target, "haiyin.exe")));
    }

    [Fact]
    public void LockedTargetIsSkippedNotFatal()
    {
        using var dir = new TempDir();
        var source = Directory.CreateDirectory(Path.Combine(dir.Path, "cli")).FullName;
        var target = Directory.CreateDirectory(Path.Combine(dir.Path, "bin")).FullName;
        File.WriteAllText(Path.Combine(source, "haiyin.exe"), "new");
        File.WriteAllText(Path.Combine(target, "haiyin.exe"), "old!");

        using (new FileStream(Path.Combine(target, "haiyin.exe"), FileMode.Open, FileAccess.Read, FileShare.None))
        {
            Assert.Equal(new CliDeployer.Result(0, 0, 1), CliDeployer.Deploy(source, target));
        }
        Assert.Equal(1, CliDeployer.Deploy(source, target).Copied);
    }

    [Fact]
    public void MissingSourceDoesNothing()
    {
        Assert.Equal(new CliDeployer.Result(0, 0, 0), CliDeployer.Deploy(@"C:\no\such\dir", @"C:\no\target"));
    }
}

public class LaunchPlannerTests
{
    [Fact]
    public void ClaudeUsesAutoPermissionAndSessionIdAndInjectsPane()
    {
        var id = Guid.NewGuid().ToString();
        var plan = LaunchPlanner.Claude(@"C:\npm\claude.cmd", "pane-1", id, resume: false, gitBashPath: null);

        Assert.Equal(["--permission-mode", "auto", "--session-id", id], plan.Arguments);
        Assert.Equal("pane-1", plan.Environment[HookStore.PaneIdEnvironmentVariable]);
        Assert.Equal("1", plan.Environment["CLAUDE_CODE_DISABLE_TERMINAL_TITLE"]);
        Assert.Equal("1", plan.Environment["CLAUDE_CODE_ENABLE_TODO_TOOLS"]);
        Assert.DoesNotContain("--tools", plan.Arguments);
        Assert.Equal(["--permission-mode", "auto", "--resume", id], LaunchPlanner.Claude("c", "p", id, resume: true, null).Arguments);
        Assert.Throws<ArgumentException>(() => LaunchPlanner.Claude("c", "p", "not-a-uuid & calc", false, null));
    }

    [Fact]
    public void AgySkipsPermissionsAndNeverPassesInitialPrompt()
    {
        Assert.Equal(["--dangerously-skip-permissions"], LaunchPlanner.Agy("agy", "p", null).Arguments);
        Assert.Equal(["--dangerously-skip-permissions", "--conversation", "c-1"], LaunchPlanner.Agy("agy", "p", "c-1").Arguments);
        Assert.DoesNotContain("-i", LaunchPlanner.Agy("agy", "p", "c-1").Arguments);
        Assert.Throws<ArgumentException>(() => LaunchPlanner.Agy("agy", "p", "a&b"));
    }

    [Fact]
    public void TerminalAttachArgumentsEscapeTitleAndDirectory()
    {
        Assert.Equal(["new-tab", "--title", @"修 a\;b", "--suppressApplicationTitle", "-d", @"D:\w\;x", @"C:\bin\haiyin.exe", "attach", "s1", "--pipe", "p1"],
            LaunchPlanner.TerminalAttachArguments(@"C:\bin\haiyin.exe", "s1", "p1", "--修 a;b\n", @"D:\w;x"));
        Assert.Equal(["new-tab", "--title", "海印会话", "--suppressApplicationTitle", "haiyin.exe", "attach", "s1", "--pipe", "p1"],
            LaunchPlanner.TerminalAttachArguments("haiyin.exe", "s1", "p1", null, null));
    }
}

/// <summary>
/// 托管会话集成测试：用假的 claude.cmd 在伪终端里跑，它调用真实的 haiyin.exe hook 上报 SessionStart，
/// 读到海印投递的消息后上报 Stop 再退出，从而验证「启动 → 就绪投递 → hook 状态回写 → 退出离线」整条链路。
/// </summary>
public class HostedSessionManagerTests
{
    internal static string CliExe()
    {
        var baseDir = AppContext.BaseDirectory;
        var parts = baseDir.TrimEnd(Path.DirectorySeparatorChar).Split(Path.DirectorySeparatorChar);
        var config = parts[^2];
        var tfm = parts[^1];
        var windowsRoot = Path.GetFullPath(Path.Combine(baseDir, "..", "..", "..", "..", ".."));
        return Path.Combine(windowsRoot, "src", "Haiyin.Cli", "bin", config, tfm, "win-x64", "haiyin.exe");
    }

    private static string WriteFakeClaude(TempDir dir, HaiyinPaths paths)
    {
        var exe = CliExe();
        Assert.True(File.Exists(exe), $"需要先编译 Haiyin.Cli：{exe}");
        var script = Path.Combine(dir.Path, "fake-claude.cmd");
        // %4 = --session-id 后面的 UUID。
        File.WriteAllText(script, $$"""
            @echo off
            set HAIYIN_BASE_DIR={{paths.Root}}
            echo {"hook_event_name":"SessionStart","session_id":"%4","transcript_path":"C:\\fake\\%4.jsonl"} | "{{exe}}" hook claude
            set /p MSG=
            echo {"hook_event_name":"UserPromptSubmit","session_id":"%4","prompt":"got"} | "{{exe}}" hook claude
            echo {"hook_event_name":"Stop","session_id":"%4","last_assistant_message":"done"} | "{{exe}}" hook claude
            ping -n 3 127.0.0.1 >nul
            """.Replace("\n", "\r\n", StringComparison.Ordinal));
        return script;
    }

    private static async Task WaitUntil(Func<bool> condition, TimeSpan timeout)
    {
        var deadline = DateTime.UtcNow + timeout;
        while (!condition() && DateTime.UtcNow < deadline)
        {
            await Task.Delay(100);
        }
    }

    [Fact]
    public async Task StartDeliverHookStatusAndExitOffline()
    {
        using var t = new TestDb();
        using var dir = new TempDir();
        var script = WriteFakeClaude(dir, t.Paths);
        var profile = Directory.CreateDirectory(Path.Combine(dir.Path, "profile")).FullName;
        var workspace = Directory.CreateDirectory(Path.Combine(dir.Path, "work space")).FullName;
        var sessions = new SessionStore(t.Db);
        var workspaces = new WorkspaceStore(t.Db);
        using var manager = new HostedSessionManager(t.Paths, sessions, workspaces,
            () => new HostingEnvironment(profile, script, null, null));
        var changes = 0;
        manager.SessionChanged += (_, _) => Interlocked.Increment(ref changes);

        var session = manager.StartNew(SessionTool.Claude, workspace, "你好，海印");

        Assert.Equal("你好，海印", session.Title);
        Assert.True(Guid.TryParse(session.CliSessionId, out _));
        Assert.Equal("work space", workspaces.GetByPath(workspace)!.Name);
        Assert.Equal(SessionTool.Claude, workspaces.GetByPath(workspace)!.LastTool);
        Assert.True(ClaudeWorkspaceTrust.IsTrusted(ClaudeWorkspaceTrust.ConfigPath(profile), workspace));
        Assert.True(manager.IsRunning(session.Id));

        await WaitUntil(() => sessions.Get(session.Id)!.Status == SessionStatus.Done, TimeSpan.FromSeconds(30));
        var done = sessions.Get(session.Id)!;
        Assert.Equal(SessionStatus.Done, done.Status);
        Assert.Equal($@"C:\fake\{session.CliSessionId}.jsonl", done.TranscriptPath);

        await WaitUntil(() => !manager.IsRunning(session.Id), TimeSpan.FromSeconds(20));
        await WaitUntil(() => sessions.Get(session.Id)!.Status == SessionStatus.Offline, TimeSpan.FromSeconds(5));
        Assert.Equal(SessionStatus.Offline, sessions.Get(session.Id)!.Status);
        Assert.True(Volatile.Read(ref changes) >= 3);
    }

    /// <summary>
    /// 回归：hook 在用户任意环境里被调用（可能没有 DOTNET_ROOT、本机也可能没装 .NET），
    /// haiyin.exe 必须自带运行时，静默且以 0 退出；否则 Claude Code 会刷屏「hook failed」。
    /// </summary>
    [Fact]
    public async Task HookCliRunsWithoutDotnetOnMachineAndStaysSilent()
    {
        using var t = new TestDb();
        var psi = new System.Diagnostics.ProcessStartInfo(CliExe())
        {
            ArgumentList = { "hook", "claude", "#", "haiyin-hook" },
            RedirectStandardInput = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            UseShellExecute = false,
            CreateNoWindow = true,
        };
        foreach (var key in new[] { "DOTNET_ROOT", "DOTNET_ROOT_X64", "DOTNET_ROOT_ARM64", "DOTNET_HOST_PATH" })
        {
            psi.Environment.Remove(key);
        }
        psi.Environment["PATH"] = Environment.SystemDirectory;
        psi.Environment["HAIYIN_BASE_DIR"] = t.Paths.Root;

        using var process = System.Diagnostics.Process.Start(psi)!;
        await process.StandardInput.WriteAsync("""{"hook_event_name":"Stop","session_id":"regress","last_assistant_message":"ok"}""");
        process.StandardInput.Close();
        var stdout = await process.StandardOutput.ReadToEndAsync();
        var stderr = await process.StandardError.ReadToEndAsync();
        await process.WaitForExitAsync();

        Assert.Equal(0, process.ExitCode);
        Assert.Equal("", stdout);
        Assert.Equal("", stderr);
        Assert.Equal(HookState.Done, HookStore.ReadState(HookStore.StateFilePath(t.Paths, "claude", "regress"))!.State);
    }

    [Fact]
    public void OrphanedOnlineSessionsBecomeOfflineAndMissingCliFailsClearly()
    {
        using var t = new TestDb();
        using var dir = new TempDir();
        var sessions = new SessionStore(t.Db);
        sessions.Upsert(new Session { Id = "old", Tool = SessionTool.Claude, Cwd = dir.Path, Status = SessionStatus.Working });

        using var manager = new HostedSessionManager(t.Paths, sessions, new WorkspaceStore(t.Db),
            () => new HostingEnvironment(dir.Path, null, null, null));

        Assert.Equal(SessionStatus.Offline, sessions.Get("old")!.Status);
        var ex = Assert.Throws<InvalidOperationException>(() => manager.StartNew(SessionTool.Claude, dir.Path, null));
        Assert.Contains("Claude Code", ex.Message, StringComparison.Ordinal);
        Assert.All(sessions.List(), s => Assert.Equal(SessionStatus.Offline, s.Status));
    }

    [Theory]
    [InlineData("短标题", "短标题")]
    [InlineData("第一行\n第二行", "第一行 第二行")]
    [InlineData(null, "")]
    public void TitleIsSingleLineAndTruncated(string? text, string expected)
    {
        Assert.Equal(expected, HostedSessionManager.TitleFrom(text));
        Assert.Equal(31, HostedSessionManager.TitleFrom(new string('字', 40)).Length);
    }
}
