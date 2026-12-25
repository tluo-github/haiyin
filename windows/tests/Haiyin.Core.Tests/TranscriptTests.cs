using System.Text;
using Haiyin.Core.Models;
using Haiyin.Core.Storage;
using Haiyin.Core.Transcripts;

namespace Haiyin.Core.Tests;

public class TranscriptLocatorTests
{
    [Fact]
    public void ClaudePathMatchesObservedMangling()
    {
        Assert.Equal(
            @"C:\Users\u\.claude\projects\C--Users-someone-AppData-Local-Temp-fresh-ws\abc.jsonl",
            TranscriptLocator.ClaudeTranscriptPath(@"C:\Users\u", @"C:\Users\someone\AppData\Local\Temp\fresh-ws", "abc"));
        Assert.Equal(
            @"C:\u\.claude\projects\D--Code-my-proj-\s.jsonl",
            TranscriptLocator.ClaudeTranscriptPath(@"C:\u", @"D:\Code\my proj中\", "s"));
    }

    [Fact]
    public void ResolvePrefersHookPath()
    {
        var session = new Session { Id = "h", Tool = SessionTool.Claude, Cwd = @"D:\w", CliSessionId = "s1" };

        Assert.Equal(@"C:\u\.claude\projects\D--w\s1.jsonl", TranscriptLocator.Resolve(session, @"C:\u"));
        Assert.Equal(@"E:\t.jsonl", TranscriptLocator.Resolve(session with { TranscriptPath = @"E:\t.jsonl" }, @"C:\u"));
        Assert.Null(TranscriptLocator.Resolve(session with { Tool = SessionTool.Agy, CliSessionId = null }, @"C:\u"));
    }
}

public class TranscriptTailTests
{
    [Fact]
    public void ReadsOnlyCompleteLinesAndHandlesCrLf()
    {
        using var dir = new TempDir();
        var file = Path.Combine(dir.Path, "t.jsonl");
        File.WriteAllBytes(file, Encoding.UTF8.GetBytes("{\"a\":1}\r\n{\"b\":2}\n{\"c\":"));
        var tail = new TranscriptTail(file);

        Assert.Equal(["{\"a\":1}", "{\"b\":2}"], tail.ReadNewLines());
        Assert.Empty(tail.ReadNewLines());

        File.AppendAllText(file, "3}\r\n\n{\"d\":\"中文\"}\n");
        Assert.Equal(["{\"c\":3}", "{\"d\":\"中文\"}"], tail.ReadNewLines());
        Assert.False(tail.WasReset);
    }

    [Fact]
    public void RestartsWhenFileIsTruncated()
    {
        using var dir = new TempDir();
        var file = Path.Combine(dir.Path, "t.jsonl");
        File.WriteAllText(file, "{\"a\":1}\n{\"b\":2}\n");
        var tail = new TranscriptTail(file);
        tail.ReadNewLines();

        File.WriteAllText(file, "{\"x\":1}\n");

        Assert.Equal(["{\"x\":1}"], tail.ReadNewLines());
        Assert.True(tail.WasReset);
    }

    [Fact]
    public void MissingFileYieldsNothing()
    {
        Assert.Empty(new TranscriptTail(@"C:\definitely\missing.jsonl").ReadNewLines());
    }
}

public class TranscriptParserTests
{
    private static readonly string[] ClaudeLines =
    [
        """{"type":"mode","mode":"normal"}""",
        """{"type":"user","isMeta":true,"message":{"role":"user","content":"<local-command-caveat>x</local-command-caveat>"}}""",
        """{"type":"user","message":{"role":"user","content":"<command-name>/model</command-name>"},"timestamp":"2026-12-24T06:00:00Z"}""",
        """{"type":"user","message":{"role":"user","content":"帮我跑测试"},"timestamp":"2026-12-24T06:00:01Z"}""",
        """{"type":"assistant","message":{"id":"m1","content":[{"type":"thinking","thinking":""},{"type":"text","text":"好的，先看看。"}]},"timestamp":"2026-12-24T06:00:02Z"}""",
        """{"type":"assistant","message":{"id":"m1","content":[{"type":"tool_use","id":"tu1","name":"Bash","input":{"command":"dotnet test"}}]}}""",
        """{"type":"assistant","message":{"id":"m1","content":[{"type":"tool_use","id":"tu2","name":"Read","input":{"file_path":"C:\\a.cs"}}]}}""",
        """{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"tu1","is_error":true,"content":"exit 1"}]}}""",
        """{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"tu2","content":"..."}]}}""",
        """{"type":"user","isSidechain":true,"message":{"role":"user","content":"子代理的话"}}""",
        """{"type":"user","origin":{"kind":"task-notification"},"message":{"role":"user","content":"后台通知"}}""",
        """{"type":"user","message":{"role":"user","content":[{"type":"text","text":"<pasted_content n=\"1\">\n粘贴的长文\n</pasted_content>"}]}}""",
        """{"type":"assistant","message":{"id":"m2","content":[{"type":"text","text":"测试失败了。"}]}}""",
        "not json at all",
    ];

    [Fact]
    public void ClaudeTimelineHasUserRepliesAndToolsWithStatus()
    {
        var parser = new TranscriptParser(SessionTool.Claude);
        parser.Feed(ClaudeLines);

        var items = parser.Items;
        Assert.Equal(
            [TranscriptItemKind.User, TranscriptItemKind.Reply, TranscriptItemKind.Tool, TranscriptItemKind.Tool, TranscriptItemKind.User, TranscriptItemKind.Reply],
            items.Select(i => i.Kind));
        Assert.Equal("帮我跑测试", items[0].Text);
        Assert.Equal(new DateTimeOffset(2026, 12, 24, 6, 0, 1, TimeSpan.Zero), items[0].Timestamp);
        Assert.Equal("好的，先看看。", items[1].Text);
        Assert.Equal("Bash：dotnet test", items[2].Text);
        Assert.Equal(ToolCallStatus.Failed, items[2].ToolStatus);
        Assert.Equal("Read", items[3].ToolName);
        Assert.Equal(ToolCallStatus.Ok, items[3].ToolStatus);
        Assert.Equal("粘贴的长文", items[4].Text);
        Assert.Equal("测试失败了。", items[5].Text);
    }

    [Fact]
    public void IncrementalFeedEqualsBatchFeed()
    {
        var batch = new TranscriptParser(SessionTool.Claude);
        batch.Feed(ClaudeLines);
        var incremental = new TranscriptParser(SessionTool.Claude);
        foreach (var line in ClaudeLines)
        {
            incremental.Feed(line);
        }

        Assert.Equal(batch.Items, incremental.Items);
        incremental.Reset();
        Assert.Empty(incremental.Items);
    }

    [Fact]
    public void AgyTimelineExtractsRequestRepliesAndToolStatuses()
    {
        var parser = new TranscriptParser(SessionTool.Agy);
        parser.Feed(
        [
            """{"type":"USER_INPUT","content":"<USER_REQUEST>整理目录</USER_REQUEST><ADDITIONAL_METADATA>...</ADDITIONAL_METADATA>","created_at":"2026-12-24T06:00:00Z"}""",
            """{"type":"PLANNER_RESPONSE","content":"我先列一下文件。","tool_calls":[{"name":"list_dir","id":"c1","args":{"DirectoryPath":"D:\\w"}},{"name":"run_command","id":"c2","args":"{\"CommandLine\":\"dir\"}"}]}""",
            """{"type":"GENERIC","status":"RUNNING"}""",
            """{"type":"GENERIC","status":"DONE"}""",
            """{"type":"GENERIC","status":"ERROR"}""",
            """{"type":"PLANNER_RESPONSE","content":"整理完了。"}""",
        ]);

        var items = parser.Items;
        Assert.Equal("整理目录", items[0].Text);
        Assert.Equal("我先列一下文件。", items[1].Text);
        Assert.Equal(ToolCallStatus.Ok, items[2].ToolStatus);
        Assert.Equal("run_command：dir", items[3].Text);
        Assert.Equal(ToolCallStatus.Failed, items[3].ToolStatus);
        Assert.Equal("整理完了。", items[4].Text);
    }

    [Theory]
    [InlineData("<system-reminder>x</system-reminder>", true)]
    [InlineData("  <command-name>/clear</command-name>", true)]
    [InlineData("<div>html 讨论</div>", false)]
    [InlineData("普通的话", false)]
    public void SystemTagDetection(string text, bool expected)
    {
        Assert.Equal(expected, TranscriptParser.StartsWithSystemTag(text));
    }
}

public class TokenUsageParserTests
{
    private static readonly TimeZoneInfo Utc8 = TimeZoneInfo.CreateCustomTimeZone("UTC+8", TimeSpan.FromHours(8), "UTC+8", "UTC+8");

    [Fact]
    public void ClaudeDedupesStreamedLinesAndSplitsByLocalDayAndModel()
    {
        var lines = new[]
        {
            """{"type":"user","cwd":"D:\\Code\\haiyin","message":{"content":"hi"}}""",
            """{"type":"assistant","requestId":"r1","timestamp":"2026-12-24T15:59:00Z","message":{"id":"m1","model":"claude-opus-5-5","usage":{"input_tokens":10,"output_tokens":1,"cache_read_input_tokens":100,"cache_creation_input_tokens":0,"cache_creation":{"ephemeral_5m_input_tokens":7,"ephemeral_1h_input_tokens":3}}}}""",
            """{"type":"assistant","requestId":"r1","timestamp":"2026-12-24T15:59:01Z","message":{"id":"m1","model":"claude-opus-5-5","usage":{"input_tokens":10,"output_tokens":50,"cache_read_input_tokens":100,"cache_creation_input_tokens":0}}}""",
            """{"type":"assistant","requestId":"r2","timestamp":"2026-12-24T16:30:00Z","message":{"id":"m2","model":"claude-opus-5-5","usage":{"input_tokens":5,"output_tokens":5,"cache_read_input_tokens":0,"cache_creation_input_tokens":20}}}""",
            """{"type":"assistant","requestId":"r3","timestamp":"2026-12-24T16:31:00Z","message":{"id":"m3","model":"claude-haiku-5-5","usage":{"input_tokens":1,"output_tokens":2}}}""",
            """{"type":"assistant","timestamp":"2026-12-24T16:32:00Z","message":{"id":"m4","model":"<synthetic>","usage":{"input_tokens":0,"output_tokens":0}}}""",
        };

        var result = TokenUsageParser.Parse(SessionTool.Claude, lines, Utc8);

        Assert.Equal(@"D:\Code\haiyin", result.Cwd);
        Assert.Equal(
            [
                new DailyModelUsage("2026-12-24", "claude-opus-5-5", 10, 50, 100, 10, 1),
                new DailyModelUsage("2026-12-25", "claude-haiku-5-5", 1, 2, 0, 0, 1),
                new DailyModelUsage("2026-12-25", "claude-opus-5-5", 5, 5, 0, 20, 1),
            ],
            result.Daily);
    }

    [Fact]
    public void AgyDedupesByStepIndex()
    {
        var lines = new[]
        {
            """{"step_index":1,"input_tokens":100,"output_tokens":10,"cache_read_tokens":5,"model":"gemini-4","created_at":"2026-12-24T01:00:00Z"}""",
            """{"step_index":1,"input_tokens":100,"output_tokens":12,"cache_read_tokens":5,"model":"gemini-4","created_at":"2026-12-24T01:00:00Z"}""",
            """{"step_index":2,"input_tokens":50,"output_tokens":5,"model":"gemini-4","created_at":"2026-12-24T02:00:00Z"}""",
            """{"type":"USER_INPUT","content":"x"}""",
        };

        var result = TokenUsageParser.Parse(SessionTool.Agy, lines, TimeZoneInfo.Utc);

        Assert.Equal([new DailyModelUsage("2026-12-24", "gemini-4", 150, 17, 5, 0, 2)], result.Daily);
    }
}

public class TokenUsageIndexerTests
{
    private static void WriteClaude(string file, long output)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(file)!);
        File.WriteAllText(file,
            "{\"type\":\"user\",\"cwd\":\"D:\\\\Code\\\\haiyin\",\"message\":{\"content\":\"hi\"}}\n" +
            $"{{\"type\":\"assistant\",\"requestId\":\"r1\",\"timestamp\":\"2026-12-24T06:00:00Z\",\"message\":{{\"id\":\"m1\",\"model\":\"claude-opus-5-5\",\"usage\":{{\"input_tokens\":3,\"output_tokens\":{output}}}}}}}\n");
    }

    [Fact]
    public void IndexesClaudeAndAgyFilesAndOnlyRewritesChangedRows()
    {
        using var t = new TestDb();
        var clock = new FakeClock(new DateTimeOffset(2026, 12, 24, 8, 0, 0, TimeSpan.Zero));
        var store = new DailyTokenStore(t.Db, clock);
        var profile = Path.Combine(t.Paths.Root, "profile");
        var claudeFile = Path.Combine(profile, ".claude", "projects", "D--Code-haiyin", "s1.jsonl");
        var subagent = Path.Combine(profile, ".claude", "projects", "D--Code-haiyin", "s1", "subagents", "a.jsonl");
        var agyFile = Path.Combine(profile, ".gemini", "antigravity-cli", "brain", "c1", ".system_generated", "logs", "transcript_full.jsonl");
        WriteClaude(claudeFile, 7);
        WriteClaude(subagent, 1);
        Directory.CreateDirectory(Path.GetDirectoryName(agyFile)!);
        File.WriteAllText(agyFile, """{"step_index":1,"input_tokens":4,"output_tokens":2,"model":"gemini-4","created_at":"2026-12-24T06:00:00Z"}""" + "\n");
        var indexer = new TokenUsageIndexer(store, profile, TimeZoneInfo.Utc);

        Assert.Equal(3, indexer.DiscoverFiles().Count());
        Assert.Equal(3, indexer.IndexChanged());
        var row = store.ListForFile(claudeFile).Single();
        Assert.Equal(("2026-12-24", "claude-opus-5-5", "claude", 7L, @"D:\Code\haiyin"), (row.Day, row.Model, row.Source, row.TokensOut, row.Project));
        Assert.Equal("agy", store.ListForFile(agyFile).Single().Source);

        // 没变的文件跳过；变了的文件只改那一行。
        Assert.Equal(0, indexer.IndexChanged());
        clock.Advance(TimeSpan.FromMinutes(1));
        WriteClaude(claudeFile, 9);
        File.SetLastWriteTimeUtc(claudeFile, DateTime.UtcNow.AddSeconds(5));
        Assert.Equal(1, indexer.IndexChanged());
        Assert.Equal(9, store.ListForFile(claudeFile).Single().TokensOut);
        Assert.Equal(new DateTimeOffset(2026, 12, 24, 8, 0, 0, TimeSpan.Zero), store.ListForFile(subagent).Single().UpdatedAt);
    }

    [Fact]
    public void ReplaceForFileDeletesVanishedRowsAndSkipsUnchanged()
    {
        using var t = new TestDb();
        var clock = new FakeClock(new DateTimeOffset(2026, 12, 24, 8, 0, 0, TimeSpan.Zero));
        var store = new DailyTokenStore(t.Db, clock);
        DailyTokenUsage Row(string day, long output) => new() { SessionFile = "f", Day = day, Model = "m", Source = "claude", TokensOut = output };

        Assert.Equal(2, store.ReplaceForFile("f", [Row("2026-12-23", 1), Row("2026-12-24", 2)]));
        clock.Advance(TimeSpan.FromMinutes(1));
        Assert.Equal(0, store.ReplaceForFile("f", [Row("2026-12-23", 1), Row("2026-12-24", 2)]));
        Assert.Equal(2, store.ReplaceForFile("f", [Row("2026-12-24", 3)]));

        var left = store.ListForFile("f").Single();
        Assert.Equal(3, left.TokensOut);
        Assert.Equal(clock.GetUtcNow(), left.UpdatedAt);
    }
}

/// <summary>W09：关联文件提取与长会话尾部窗口。</summary>
public class SessionFilesAndWindowTests
{
    private static TranscriptItem Tool(string name, string detail) =>
        new() { Kind = TranscriptItemKind.Tool, ToolName = name, Text = name, Detail = detail, ToolStatus = ToolCallStatus.Ok };

    private static TranscriptItem User(string text) => new() { Kind = TranscriptItemKind.User, Text = text };

    [Fact]
    public void ExtractsToolAndAttachmentPathsRecentFirstAndDeduped()
    {
        using var dir = new TempDir();
        var cwd = dir.Path;
        var readme = Path.Combine(cwd, "README.md");
        var src = Directory.CreateDirectory(Path.Combine(cwd, "src")).FullName;
        var app = Path.Combine(src, "app.cs");
        var shot = Path.Combine(cwd, "截图 1.png");
        var doc = Path.Combine(cwd, "需求`说明.docx");
        foreach (var f in new[] { readme, app, shot, doc })
        {
            File.WriteAllText(f, "x");
        }
        var message = Attachments.BuildMessage("看看这些", [Attachments.Classify(doc), Attachments.Classify(src)]);

        var files = SessionFilesExtractor.Extract(
        [
            User(message + $"\n还有截图 `{shot}`"),
            Tool("Read", "文件：README.md"),
            Tool("list_dir", "目录：" + src.Replace('\\', '/')),
            Tool("Bash", "命令：type " + readme),          // 命令不算
            Tool("Grep", "匹配：foo\n路径：" + cwd),        // 搜索不算
            Tool("Edit", "文件：" + app),
            Tool("Read", "文件：" + readme.ToUpperInvariant()), // 大小写不同算同一个
            Tool("Write", "文件：" + Path.Combine(cwd, "不存在.txt")),
            Tool("Read", "文件：src/*.cs"),                // 通配符不算
        ], cwd);

        // 倒序：最近的在前；同一条用户消息里先附件行、再正文里的图片
        Assert.Equal(new[] { readme, app, src, doc, shot }, files.Select(f => f.Path), StringComparer.OrdinalIgnoreCase);
        Assert.True(files.Single(f => f.Path.EndsWith("app.cs", StringComparison.Ordinal)).Written);
        Assert.False(files[0].Written);
        var folder = files.Single(f => f.Kind == SessionFileKind.Folder);
        Assert.True(folder.Attached); // 先拖进来，后来 AI 又列过
        Assert.Equal(SessionFileKind.Image, files.Single(f => f.Path == shot).Kind);
        Assert.True(files.Single(f => f.Path == doc).Attached);
    }

    [Fact]
    public void ExtractRespectsLimitAndToleratesBadPaths()
    {
        var items = Enumerable.Range(0, 10).Select(i => Tool("Read", $"文件：C:\\f{i}.txt")).Append(Tool("Read", "文件：  ")).ToList();
        var files = SessionFilesExtractor.Extract(items, @"C:\", fileExists: _ => true, directoryExists: _ => false, limit: 3);
        Assert.Equal([@"C:\f9.txt", @"C:\f8.txt", @"C:\f7.txt"], files.Select(f => f.Path));
        Assert.Null(SessionFilesExtractor.Resolve("相对.txt", ""));
        Assert.Equal(@"D:\a\b.txt", SessionFilesExtractor.Resolve("`D:/a/b.txt`", @"C:\"));
    }

    [Fact]
    public void TimelineWindowAnchorsStartAndPagesUpward()
    {
        Assert.Equal(0, TimelineWindow.InitialStart(40));
        Assert.Equal(140, TimelineWindow.InitialStart(200));
        Assert.Equal(140, TimelineWindow.Keep(140, 260));     // 新块只在尾部追加，起点不动
        Assert.Equal(40, TimelineWindow.Keep(140, 100));      // 块数缩到起点之前：重新取尾部
        Assert.Equal(80, TimelineWindow.LoadEarlier(140));
        Assert.Equal(0, TimelineWindow.LoadEarlier(30));
    }
}
