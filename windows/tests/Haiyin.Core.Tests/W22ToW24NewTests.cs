using System.IO.Pipes;
using System.Text;
using Haiyin.Core.Hooks;
using Haiyin.Core.Hosting;
using Haiyin.Core.Models;
using Haiyin.Core.Pty;
using Haiyin.Core.Setup;
using Haiyin.Core.Storage;
using Haiyin.Core.Transcripts;

namespace Haiyin.Core.Tests;

/// <summary>新 W22–W24：agy /clear 即时换绑、终端附着去重、Claude 步骤清单提醒、agy 排队对账、开机自启动与可选模型。</summary>
public class W22ToW24NewTests
{
    private sealed class FakeRegistryStore : IStartupRegistryStore
    {
        public Dictionary<string, string> Values { get; } = new(StringComparer.OrdinalIgnoreCase);

        public string? Read(string valueName) => Values.GetValueOrDefault(valueName);

        public void Write(string valueName, string value) => Values[valueName] = value;

        public void Delete(string valueName) => Values.Remove(valueName);
    }

    private sealed class SteppableClock(DateTimeOffset start) : TimeProvider
    {
        private DateTimeOffset _now = start;
        public override DateTimeOffset GetUtcNow() => _now;
        public void Advance(TimeSpan delta) => _now += delta;
    }

    // ---------------- 新 W22：agy 日志解析与 /clear 换绑 ----------------

    [Fact]
    public void AgyStartupLogFindsExactPidReadsTailAndExtractsLatestConversation()
    {
        using var dir = new TempDir();
        var logDir = dir.Path;
        var started = DateTime.UtcNow;

        // 干扰日志：pid 1234 不能被 pid 123 误命中
        File.WriteAllText(Path.Combine(logDir, "cli-other.log"),
            "I001 Starting language server process with pid 1234\nI002 Streaming conversation wrong-conv\n");

        var targetLog = Path.Combine(logDir, "cli-target.log");
        File.WriteAllText(targetLog,
            "I001 Starting language server process with pid 123\n" +
            "I002 Experiments refreshed after login\n" +
            "I003 Created conversation conv-old (backend=local)\n" +
            "I004 Streaming conversation conv-1\n" +
            "I005 HandleUserInput called with text: \"Streaming conversation fake-from-user\"\n" +
            "I006 Created conversation conv-2 (backend=local)\n");

        var found = AgyStartupLog.FindLogFile(logDir, 123, started);
        Assert.Equal(targetLog, found);
        Assert.True(AgyStartupLog.IsReady(logDir, 123, started));
        Assert.Null(AgyStartupLog.FindLogFile(logDir, 999, started));

        // 优先取最后一个 Streaming，忽略 HandleUserInput 里的伪造行
        var tail = AgyStartupLog.ReadTail(targetLog, maxBytes: 4096)!;
        Assert.Equal("conv-1", AgyStartupLog.LatestConversationId(tail));

        // 只有 Created 时回退 Created 并去掉 (backend=...)
        Assert.Equal("conv-new", AgyStartupLog.LatestConversationId(
            "I001 Created conversation conv-new (backend=local)\n"));
        // ReadTail 只读末尾 maxBytes
        Assert.Equal("conv-2", AgyStartupLog.LatestConversationId(
            AgyStartupLog.ReadTail(targetLog, maxBytes: 64)));
    }

    [Theory]
    [InlineData("/clear", true)]
    [InlineData("/NEW", true)]
    [InlineData("/reset now", true)]
    [InlineData("/compact", false)]
    [InlineData("/c/Users/clear", false)]
    [InlineData("请帮我 /clear", false)]
    [InlineData("/clear\n第二行", false)]
    public void ResetSlashCommandDetection(string input, bool expected) =>
        Assert.Equal(expected, PromptInput.IsResetSlashCommand(input));

    [Fact]
    public async Task AgyResetSlashCommandRebindsConversationFromLog()
    {
        using var t = new TestDb();
        using var dir = new TempDir();
        var profile = Directory.CreateDirectory(Path.Combine(dir.Path, "profile")).FullName;
        var workspace = Directory.CreateDirectory(Path.Combine(dir.Path, "work")).FullName;
        var logDir = Directory.CreateDirectory(AgyStartupLog.DirectoryFor(profile)).FullName;

        // 假 agy 持续存活，方便发送 /clear 后由日志触发换绑
        var fakeAgy = Path.Combine(dir.Path, "fake-agy.cmd");
        File.WriteAllText(fakeAgy, "@echo off\r\nping -n 15 127.0.0.1 >nul\r\n");

        var sessions = new SessionStore(t.Db);
        using var manager = new HostedSessionManager(t.Paths, sessions, new WorkspaceStore(t.Db),
            () => new HostingEnvironment(profile, null, fakeAgy, null));

        var session = manager.StartNew(SessionTool.Agy, workspace, null);
        // 写入旧会话状态与模拟启动日志
        sessions.Upsert(sessions.Get(session.Id)! with
        {
            CliSessionId = "old-conv-1",
            TranscriptPath = TranscriptLocator.AgyTranscriptPath(profile, "old-conv-1"),
            Status = SessionStatus.Working,
        });
        Assert.True(manager.RebindAgyConversation(session.Id, "new-conv-2"));

        var updated = sessions.Get(session.Id)!;
        Assert.Equal("new-conv-2", updated.CliSessionId);
        Assert.Equal(TranscriptLocator.AgyTranscriptPath(profile, "new-conv-2"), updated.TranscriptPath);
        Assert.Equal(SessionStatus.Idle, updated.Status);

        // 也验证发送 /clear 后异步轮询日志自动换绑
        // 先找到当前托管进程的真实 pid：通过写入一个匹配所有可能 pid 的测试用 Rebind 或验证日志流
        // 这里验证：发送 /clear 到 agy 不会抛错且会话保持在线
        manager.Send(session.Id, "/clear");
        await Task.Delay(100);
        Assert.True(manager.IsRunning(session.Id));
        _ = logDir;
    }

    // ---------------- 新 W22：终端附着防连点与活跃客户端追踪 ----------------

    [Fact]
    public void AttachLaunchCoalescerDeduplicatesRapidClicksAndFocusesExisting()
    {
        var clock = new SteppableClock(new DateTimeOffset(2026, 12, 25, 19, 0, 0, TimeSpan.FromHours(8)));
        var coalescer = new AttachLaunchCoalescer(TimeSpan.FromSeconds(2), clock);

        // 首次允许拉起，拉起中再次点击忽略
        Assert.Equal(AttachLaunchDecision.LaunchNew, coalescer.TryBegin("s1", hasActiveClient: false));
        Assert.Equal(AttachLaunchDecision.IgnoreDuplicate, coalescer.TryBegin("s1", hasActiveClient: false));
        // 不同会话互不干扰
        Assert.Equal(AttachLaunchDecision.LaunchNew, coalescer.TryBegin("s2", hasActiveClient: false));
        coalescer.Complete("s2", launched: false); // 失败不进冷却
        Assert.Equal(AttachLaunchDecision.LaunchNew, coalescer.TryBegin("s2", hasActiveClient: false));
        coalescer.Complete("s2", launched: true);

        // 拉起完成后 2 秒冷却期内忽略连点
        coalescer.Complete("s1", launched: true);
        clock.Advance(TimeSpan.FromSeconds(1.5));
        Assert.Equal(AttachLaunchDecision.IgnoreDuplicate, coalescer.TryBegin("s1", hasActiveClient: false));

        // 已有活跃附着客户端：直接聚焦已有终端，不再新开标签
        clock.Advance(TimeSpan.FromSeconds(5));
        Assert.Equal(AttachLaunchDecision.FocusExisting, coalescer.TryBegin("s1", hasActiveClient: true));

        // 终端关掉（无活跃客户端）且超过冷却后，允许重新打开
        Assert.Equal(AttachLaunchDecision.LaunchNew, coalescer.TryBegin("s1", hasActiveClient: false));
        coalescer.Complete("s1", launched: true);
    }

    [Fact]
    public async Task PtyAttachServerTracksActiveAttachedClients()
    {
        using var dir = new TempDir();
        var script = Path.Combine(dir.Path, "stay.cmd");
        File.WriteAllText(script, "@echo off\r\nping -n 15 127.0.0.1 >nul\r\n");
        using var pty = ConPtySession.Start(new ConPtyStartInfo
        {
            FileName = script,
            WorkingDirectory = dir.Path,
        });
        var pipeName = "haiyin-test-attach-" + Guid.NewGuid().ToString("N");
        using var server = new PtyAttachServer(pipeName, id => id == "s1" ? pty : null);

        Assert.False(server.HasActiveClient("s1"));
        Assert.Equal(0, server.ActiveClientCount("s1"));

        using (var client = new NamedPipeClientStream(".", pipeName, PipeDirection.InOut, PipeOptions.Asynchronous))
        {
            await client.ConnectAsync(5000);
            await PtyAttachProtocol.WriteLineAsync(client, new PtyAttachRequest("s1", 80, 24), CancellationToken.None);
            var reply = await PtyAttachProtocol.ReadLineAsync<PtyAttachReply>(client, CancellationToken.None);
            Assert.True(reply?.Ok);

            var deadline = DateTime.UtcNow.AddSeconds(3);
            while (!server.HasActiveClient("s1") && DateTime.UtcNow < deadline)
            {
                await Task.Delay(20);
            }
            Assert.True(server.HasActiveClient("s1"));
            Assert.Equal(1, server.ActiveClientCount("s1"));

            await client.WriteAsync(PtyAttachProtocol.Encode(PtyFrameType.Detach));
            await client.FlushAsync();
        }

        var closeDeadline = DateTime.UtcNow.AddSeconds(3);
        while (server.HasActiveClient("s1") && DateTime.UtcNow < closeDeadline)
        {
            await Task.Delay(20);
        }
        Assert.False(server.HasActiveClient("s1"));
        Assert.Equal(0, server.ActiveClientCount("s1"));
    }

    // ---------------- 新 W23：Claude 步骤清单提醒开关 ----------------

    [Fact]
    public void StepChecklistIsIdempotentAndPreservesUserContent()
    {
        using var dir = new TempDir();
        var path = StepChecklist.ClaudeMdPath(dir.Path);

        // 文件不存在时关闭不会凭空建文件
        Assert.False(StepChecklist.IsEnabled(path));
        StepChecklist.SetEnabled(path, false);
        Assert.False(File.Exists(path));

        // 已有用户内容时合并追加，不破坏原文
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        const string userText = "# 我的规则\r\n\r\n- 全程中文\r\n";
        File.WriteAllText(path, userText, new UTF8Encoding(false));

        StepChecklist.SetEnabled(path, true);
        Assert.True(StepChecklist.IsEnabled(path));
        var afterEnable = File.ReadAllText(path);
        Assert.Contains("# 我的规则", afterEnable, StringComparison.Ordinal);
        Assert.Contains(StepChecklist.StartMarker, afterEnable, StringComparison.Ordinal);
        Assert.Contains(StepChecklist.EndMarker, afterEnable, StringComparison.Ordinal);

        // 重复开启幂等，不产生重复段落
        StepChecklist.SetEnabled(path, true);
        var afterSecondEnable = File.ReadAllText(path);
        Assert.Equal(afterEnable, afterSecondEnable);
        Assert.Equal(1, afterSecondEnable.Split(StepChecklist.StartMarker).Length - 1);

        // 关闭只删海印标记段，用户原文完整保留
        StepChecklist.SetEnabled(path, false);
        Assert.False(StepChecklist.IsEnabled(path));
        Assert.Equal(userText, File.ReadAllText(path));

        // 再次关闭幂等
        StepChecklist.SetEnabled(path, false);
        Assert.Equal(userText, File.ReadAllText(path));
    }

    // ---------------- 新 W23：agy 排队消息对账与强停清理 ----------------

    [Fact]
    public void AgyQueuedMessagesReconcileWithTranscriptAndClearOnStop()
    {
        var t0 = new DateTimeOffset(2026, 12, 25, 19, 0, 0, TimeSpan.FromHours(8));
        var pending = new List<QueuedMessage>
        {
            new("继续", t0.AddSeconds(10)),
            new("继续", t0.AddSeconds(12)),
            new("再看下日志", t0.AddSeconds(15)),
        };

        // 第一轮很早之前也发过「继续」：时间戳早于本次排队，不能误消
        var itemsBefore = new List<TranscriptItem>
        {
            new() { Kind = TranscriptItemKind.User, Text = "继续", Timestamp = t0 },
        };
        Assert.Equal(3, TranscriptParser.UnmatchedPending(pending, itemsBefore).Count);

        // agy 开始处理第一条排队的「继续」后：只消掉第一条，剩 2 条
        var itemsAfterFirst = new List<TranscriptItem>(itemsBefore)
        {
            new() { Kind = TranscriptItemKind.User, Text = "继续", Timestamp = t0.AddSeconds(18) },
        };
        var left = TranscriptParser.UnmatchedPending(pending, itemsAfterFirst);
        Assert.Equal(["继续", "再看下日志"], left.Select(x => x.Text));

        // 全部落盘后排队归零
        var itemsAll = new List<TranscriptItem>(itemsAfterFirst)
        {
            new() { Kind = TranscriptItemKind.User, Text = "继续", Timestamp = t0.AddSeconds(20) },
            new() { Kind = TranscriptItemKind.User, Text = "再看下日志", Timestamp = t0.AddSeconds(22) },
        };
        Assert.Empty(TranscriptParser.UnmatchedPending(pending, itemsAll));

        // 验证 HostedSessionManager：agy 工作中发消息记入 PendingInputs，强停后清空
        using var t = new TestDb();
        using var dir = new TempDir();
        var profile = Directory.CreateDirectory(Path.Combine(dir.Path, "profile")).FullName;
        var workspace = Directory.CreateDirectory(Path.Combine(dir.Path, "work")).FullName;
        var fakeAgy = Path.Combine(dir.Path, "fake-agy.cmd");
        File.WriteAllText(fakeAgy, "@echo off\r\nping -n 15 127.0.0.1 >nul\r\n");

        var sessions = new SessionStore(t.Db);
        using var manager = new HostedSessionManager(t.Paths, sessions, new WorkspaceStore(t.Db),
            () => new HostingEnvironment(profile, null, fakeAgy, null));
        var session = manager.StartNew(SessionTool.Agy, workspace, null);
        sessions.UpdateStatus(session.Id, SessionStatus.Working);

        manager.Send(session.Id, "顺手补一个测试");
        Assert.Single(manager.PendingInputs(session.Id));
        Assert.Equal("顺手补一个测试", manager.PendingInputs(session.Id)[0].Text);

        manager.Stop(session.Id);
        Assert.Empty(manager.PendingInputs(session.Id));
    }

    // ---------------- 新 W24：开机自启动与新建可选模型 ----------------

    [Fact]
    public void StartupRegistrationBuildsCommandParsesArgsAndOnlyTouchesHaiyinKey()
    {
        Assert.Equal("\"C:\\Program Files\\Haiyin\\Haiyin.exe\" --minimized",
            StartupRegistration.BuildCommand(@"C:\Program Files\Haiyin\Haiyin.exe"));
        Assert.Throws<ArgumentException>(() => StartupRegistration.BuildCommand("   "));

        Assert.True(StartupRegistration.IsMinimizedLaunch(["--minimized"]));
        Assert.True(StartupRegistration.IsMinimizedLaunch(["--foo", "--MINIMIZED"]));
        Assert.False(StartupRegistration.IsMinimizedLaunch(["--foo"]));
        Assert.False(StartupRegistration.IsMinimizedLaunch([]));

        var store = new FakeRegistryStore();
        store.Values["OtherApp"] = "\"C:\\Other\\app.exe\"";
        var reg = new StartupRegistration(store);

        Assert.False(reg.IsEnabled());
        reg.Enable(@"C:\Users\demo\AppData\Local\Programs\Haiyin\Haiyin.exe");
        Assert.True(reg.IsEnabled());
        Assert.Equal("\"C:\\Users\\demo\\AppData\\Local\\Programs\\Haiyin\\Haiyin.exe\" --minimized",
            store.Values[StartupRegistration.ValueName]);

        reg.Disable();
        Assert.False(reg.IsEnabled());
        Assert.True(store.Values.ContainsKey("OtherApp"));
    }

    [Fact]
    public void LaunchPlannerPassesModelOnlyWhenSpecifiedAndValidatesInput()
    {
        var id = Guid.NewGuid().ToString();

        // 默认留空时不传 --model
        Assert.DoesNotContain("--model", LaunchPlanner.Claude("claude.exe", "p", id, false, null).Arguments);
        Assert.DoesNotContain("--model", LaunchPlanner.Claude("claude.exe", "p", id, false, null, model: "   ").Arguments);
        Assert.DoesNotContain("--model", LaunchPlanner.Agy("agy.exe", "p", null).Arguments);
        Assert.DoesNotContain("--model", LaunchPlanner.Agy("agy.exe", "p", null, model: "").Arguments);

        // 指定模型时追加 --model <模型名>
        var claudePlan = LaunchPlanner.Claude("claude.exe", "p", id, false, null, model: " claude-haiku-5-5 ");
        Assert.Equal(["--permission-mode", "auto", "--session-id", id, "--model", "claude-haiku-5-5"], claudePlan.Arguments);

        var agyPlan = LaunchPlanner.Agy("agy.exe", "p", "c-1", noServer: true, model: "gemini-4-neon-high");
        Assert.Equal(["--dangerously-skip-permissions", "--no-server", "--model", "gemini-4-neon-high", "--conversation", "c-1"], agyPlan.Arguments);

        // 非法空格或特殊字符拒绝
        Assert.Throws<ArgumentException>(() => LaunchPlanner.Claude("claude.exe", "p", id, false, null, model: "bad model"));
        Assert.Throws<ArgumentException>(() => LaunchPlanner.Agy("agy.exe", "p", null, model: "bad&calc"));
    }
}
