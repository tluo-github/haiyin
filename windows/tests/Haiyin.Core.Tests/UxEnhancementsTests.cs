using Haiyin.Core.Hooks;
using Haiyin.Core.Hosting;
using Haiyin.Core.Markdown;
using Haiyin.Core.Models;
using Haiyin.Core.Roles;
using Haiyin.Core.Setup;
using Haiyin.Core.Sidebar;

namespace Haiyin.Core.Tests;

/// <summary>日常高频体验 5 项增强单测：代码高亮、未读追踪、引导向导、项目文档与守则模板、投递回执确认。</summary>
public class UxEnhancementsTests
{
    [Fact]
    public void CodeHighlighterCoversEntireInputAndHighlightsTokens()
    {
        const string cs = """
            // 注释
            public static int Add(int a) => a + 42;
            var s = "hello";
            """;
        var spans = CodeHighlighter.Highlight(cs, "csharp");
        Assert.Equal(cs, string.Concat(spans.Select(s => cs.Substring(s.Start, s.Length))));
        Assert.Contains(spans, s => s.Kind == CodeTokenKind.Comment && cs.Substring(s.Start, s.Length).StartsWith("//", StringComparison.Ordinal));
        Assert.Contains(spans, s => s.Kind == CodeTokenKind.Keyword && cs.Substring(s.Start, s.Length) == "public");
        Assert.Contains(spans, s => s.Kind == CodeTokenKind.Number && cs.Substring(s.Start, s.Length) == "42");
        Assert.Contains(spans, s => s.Kind == CodeTokenKind.StringLiteral && cs.Substring(s.Start, s.Length) == "\"hello\"");

        // 未知语言或超长代码降级为整段 Plain
        var plain = CodeHighlighter.Highlight("hello world", "unknown-lang");
        Assert.Single(plain);
        Assert.Equal(CodeTokenKind.Plain, plain[0].Kind);
        var huge = new string('a', CodeHighlighter.MaxHighlightChars + 10);
        Assert.Single(CodeHighlighter.Highlight(huge, "cs"));
    }

    [Fact]
    public void UnreadTrackerMarksBackgroundCompletionAndClearsOnRead()
    {
        var tracker = new UnreadTracker();
        var s1 = new Session { Id = "s1", Tool = SessionTool.Claude, Cwd = @"D:\", Status = SessionStatus.Working };
        var s2 = new Session { Id = "s2", Tool = SessionTool.Agy, Cwd = @"D:\", Status = SessionStatus.Done };
        tracker.Seed([s1, s2]);
        Assert.Equal(0, tracker.Count); // 启动已有 Done 不算新未读

        // 后台完成 -> 标未读
        Assert.True(tracker.Observe(s1 with { Status = SessionStatus.Done }, isSelected: false, windowActive: true));
        Assert.True(tracker.IsUnread("s1"));
        Assert.Equal(1, tracker.Count);

        // 正在前台看着该会话 -> 不标未读并清除
        Assert.True(tracker.Observe(s1 with { Status = SessionStatus.Waiting }, isSelected: true, windowActive: true));
        Assert.False(tracker.IsUnread("s1"));

        // 选中但窗口不在前台 -> 标未读
        Assert.True(tracker.Observe(s2 with { Status = SessionStatus.Error }, isSelected: true, windowActive: false));
        Assert.True(tracker.IsUnread("s2"));

        // 序列化往返 & 全部已读
        var roundtrip = UnreadTracker.ParseIds(UnreadTracker.FormatIds(tracker.Snapshot()));
        Assert.Equal(["s2"], roundtrip);
        Assert.True(tracker.MarkAllRead());
        Assert.Equal(0, tracker.Count);
    }

    [Fact]
    public void OnboardingProgressComputesStepsAndAutoShowRule()
    {
        var none = new CliEnvironmentReport(
            new CliToolInfo(SessionTool.Claude, null, null),
            new CliToolInfo(SessionTool.Agy, null, null),
            null, null,
            new HookTargetStatus(SessionTool.Claude, "c", false, false, false),
            new HookTargetStatus(SessionTool.Agy, "a", false, false, false));
        Assert.True(OnboardingProgress.ShouldShowOnLaunch(none, dismissed: false));
        Assert.False(OnboardingProgress.ShouldShowOnLaunch(none, dismissed: true));
        Assert.All(OnboardingProgress.Steps(none), s => Assert.False(s.Done));

        var ready = new CliEnvironmentReport(
            new CliToolInfo(SessionTool.Claude, "claude.exe", "1.0"),
            new CliToolInfo(SessionTool.Agy, null, null),
            "bash.exe",
            new ClaudeAuthInfo(true, "claude.ai", "a@example.com"),
            new HookTargetStatus(SessionTool.Claude, "c", true, true, false),
            new HookTargetStatus(SessionTool.Agy, "a", false, false, false));
        Assert.False(OnboardingProgress.ShouldShowOnLaunch(ready, dismissed: false));
        Assert.All(OnboardingProgress.Steps(ready), s => Assert.True(s.Done));
    }

    [Fact]
    public void ProjectDocsPinsCoreFilesAndSortsTaskSpecsDescending()
    {
        using var dir = new TempDir();
        File.WriteAllText(Path.Combine(dir.Path, "NOTES.md"), "");
        File.WriteAllText(Path.Combine(dir.Path, "README.md"), "");
        File.WriteAllText(Path.Combine(dir.Path, "AGENTS.md"), "");
        File.WriteAllText(Path.Combine(dir.Path, ".hidden.md"), "");
        Directory.CreateDirectory(Path.Combine(dir.Path, "docs", "tasks"));
        File.WriteAllText(Path.Combine(dir.Path, "docs", "design.md"), "");
        File.WriteAllText(Path.Combine(dir.Path, "docs", "tasks", "T09.md"), "");
        File.WriteAllText(Path.Combine(dir.Path, "docs", "tasks", "T120.md"), "");
        Directory.CreateDirectory(Path.Combine(dir.Path, "windows", "tasks"));
        File.WriteAllText(Path.Combine(dir.Path, "windows", "tasks", "W24.md"), "");

        var listing = ProjectDocs.Scan(dir.Path);
        Assert.Equal(["README.md", "AGENTS.md", "docs/design.md", "NOTES.md"],
            listing.Docs.Select(p => ProjectDocs.RelativePath(p, dir.Path)));
        Assert.Equal(["T120.md", "W24.md", "T09.md"],
            listing.TaskSpecs.Select(Path.GetFileName));
    }

    [Fact]
    public void RuleTemplatesCreateOnceAndNeverOverwriteExisting()
    {
        using var dir = new TempDir();
        var tpl = RuleTemplates.All[0];
        var path = RuleTemplates.EnsureFile(dir.Path, tpl);
        Assert.True(File.Exists(path));
        Assert.Contains(tpl.Title, File.ReadAllText(path), StringComparison.Ordinal);

        File.WriteAllText(path, "# 用户自定义内容\n");
        var second = RuleTemplates.EnsureFile(dir.Path, tpl);
        Assert.Equal(path, second);
        Assert.Equal("# 用户自定义内容\n", File.ReadAllText(path));
    }

    [Fact]
    public void DeliveryVerifierMatchesHookFingerprintAndAgyLogInput()
    {
        var fp = DeliveryVerifier.Fingerprint("请帮我   查一下  W24 的日志");
        Assert.Equal("请帮我查一下W24的日志", fp);

        var records = new[]
        {
            new HookStateRecord
            {
                Tool = "claude",
                SessionId = "s1",
                PaneId = "p1",
                State = HookState.Working,
                Event = "UserPromptSubmit",
                LastPrompt = "请帮我 查一下 W24 的日志并总结",
                UpdatedAt = "2026-12-25T11:00:00Z",
                UpdatedAtEpoch = 100.2,
            },
        };
        Assert.Equal(DeliveryProbeOutcome.Confirmed,
            DeliveryVerifier.CheckHooks(records, SessionTool.Claude, "p1", sentEpoch: 100.0, fp));
        Assert.Equal(DeliveryProbeOutcome.Pending,
            DeliveryVerifier.CheckHooks(records, SessionTool.Claude, "p1", sentEpoch: 105.0, fp));

        const string agyLog = "I001 input_loop.go:145] HandleUserInput called with text: \"请帮我查一下\\n日志\"\n";
        Assert.True(DeliveryVerifier.CheckAgyLog(agyLog, "请帮我查一下\n日志"));
        Assert.False(DeliveryVerifier.CheckAgyLog(agyLog, "完全无关的另一句话"));
    }

    [Fact]
    public void ZhiyueAppFindsExecutableInLocalAppDataOrPath()
    {
        using var dir = new TempDir();
        var zhiyueExe = Path.Combine(dir.Path, "Programs", "Zhiyue", "Zhiyue.exe");
        Directory.CreateDirectory(Path.GetDirectoryName(zhiyueExe)!);
        File.WriteAllText(zhiyueExe, "");
        var env = new Dictionary<string, string?> { ["LOCALAPPDATA"] = dir.Path };
        Assert.Equal(zhiyueExe, ZhiyueApp.FindExecutable(k => env.GetValueOrDefault(k)));
        Assert.True(ZhiyueApp.IsInstalled(k => env.GetValueOrDefault(k)));
        Assert.False(ZhiyueApp.IsInstalled(_ => null));
    }

    [Fact]
    public void MarkdownFoldDoesNotSliceMarkdownLinksMidLine()
    {
        var lines = new List<string>();
        for (var i = 0; i < 20; i++)
        {
            lines.Add($"- 第 {i:00} 行详细说明 [File{i}.cs](file:///D:/Code/haiyin/windows/src/Haiyin.App/Views/File{i}.cs) 的改动内容与回归验证要点，用于测试超过一千四百字时的整行折叠。");
        }
        var fold = MarkdownFold.Message(string.Join("\n", lines));
        Assert.True(fold.Folded);
        // 绝不把 [FileX.cs](file:///...) 从中间截断，最后一行必须是完整的一行
        Assert.EndsWith("。", fold.Preview, StringComparison.Ordinal);
        var lastLine = fold.Preview.Split('\n')[^1];
        Assert.Contains(")", lastLine, StringComparison.Ordinal);
    }

    [Fact]
    public void AgyTranscriptResolvesLeftoverPendingToolsWhenNextReplyArrives()
    {
        var parser = new Haiyin.Core.Transcripts.TranscriptParser(SessionTool.Agy);
        parser.Feed("""{"type":"PLANNER_RESPONSE","step_index":1,"tool_calls":[{"id":"c1","name":"update_steps","args":{}}]}""");
        Assert.Equal(Haiyin.Core.Transcripts.ToolCallStatus.Pending, parser.Items.Single().ToolStatus);

        // 下一轮 PLANNER_RESPONSE 到达后，前面未收到 GENERIC 的工具自动置为完成，避免工具胶囊永远卡转圈
        parser.Feed("""{"type":"PLANNER_RESPONSE","step_index":2,"content":"已完成"}""");
        Assert.Equal(Haiyin.Core.Transcripts.ToolCallStatus.Ok, parser.Items[0].ToolStatus);
    }
}
