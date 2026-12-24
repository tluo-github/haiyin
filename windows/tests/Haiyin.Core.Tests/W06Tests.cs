using System.Text;
using Haiyin.Core.Models;
using Haiyin.Core.Storage;
using Haiyin.Core.WeChat;
using Xunit;

namespace Haiyin.Core.Tests;

public sealed class WeChatSliceTests
{
    private static readonly TimeZoneInfo Utc8 = TimeZoneInfo.CreateCustomTimeZone("UTC+8", TimeSpan.FromHours(8), "UTC+8", "UTC+8");

    private const string Head = """
        ---
        title: "测试群"
        ---

        # 测试群

        > 来源：微信

        ## 聊天记录

        **张三** · 2026-12-24 09:00

        早上好

        **李四** · 2026-12-24 09:05

        今天开会

        """;

    private const string Tail = """

        **王五** · 2026-12-24 10:30

        补充一下

        **张三** · 2026-12-24 11:00

        好的

        ![](附件/截图2.png)

        """;

    private static byte[] Bytes(string s) => Encoding.UTF8.GetBytes(s);

    [Fact]
    public void FirstTimeIsFullAndCountsAllMessages()
    {
        var md = Bytes(Head);
        var slice = WeChatInbox.Slice(md, null, null, [], ["a.png"], Utc8);

        Assert.True(slice.IsFull);
        Assert.Equal(2, slice.MessageCount);
        Assert.Equal(md.Length, slice.NewOffset);
        Assert.Equal(new DateTimeOffset(2026, 12, 24, 9, 0, 0, TimeSpan.FromHours(8)), slice.Start);
        Assert.Equal(new DateTimeOffset(2026, 12, 24, 9, 5, 0, TimeSpan.FromHours(8)), slice.End);
        Assert.Equal(["a.png"], slice.NewAttachments);
    }

    [Fact]
    public void AppendedMessagesAreSlicedFromPreviousOffset()
    {
        var before = Bytes(Head);
        var after = Bytes(Head + Tail);
        using var dir = new TempDir();
        var oldPng = Path.Combine(dir.Path, "附件", "截图1.png");
        var newPng = Path.Combine(dir.Path, "附件", "截图2.png");

        var slice = WeChatInbox.Slice(after, before.Length, null, [oldPng], [oldPng, newPng], Utc8);

        Assert.False(slice.IsFull);
        Assert.Equal(2, slice.MessageCount);
        Assert.Equal(new DateTimeOffset(2026, 12, 24, 10, 30, 0, TimeSpan.FromHours(8)), slice.Start);
        Assert.Equal(new DateTimeOffset(2026, 12, 24, 11, 0, 0, TimeSpan.FromHours(8)), slice.End);
        Assert.Equal([newPng], slice.NewAttachments);
        Assert.True(slice.HasNews);
    }

    [Fact]
    public void UnchangedFileHasNoNews()
    {
        var md = Bytes(Head);
        var slice = WeChatInbox.Slice(md, md.Length, 2, ["a.png"], ["A.PNG"], Utc8);
        Assert.False(slice.IsFull);
        Assert.Equal(0, slice.MessageCount);
        Assert.Empty(slice.NewAttachments);
        Assert.False(slice.HasNews);
    }

    [Fact]
    public void ShrunkOrRewrittenFileFallsBackToFull()
    {
        var md = Bytes(Head);
        var slice = WeChatInbox.Slice(md, md.Length + 500, null, ["a.png"], ["a.png"], Utc8);
        Assert.True(slice.IsFull);
        Assert.Equal(2, slice.MessageCount);
        Assert.Equal(["a.png"], slice.NewAttachments);
    }

    [Fact]
    public void MessageCountSlicingSurvivesFrontMatterAndRedPacketEdits()
    {
        // 微信流合并时会改 md 前部：front matter 的 messages 位数变化、[微信红包] 行尾补实际金额。
        var before = Bytes(Head.Replace("title: \"测试群\"", "title: \"测试群\"\nmessages: 9", StringComparison.Ordinal));
        var edited = Head.Replace("title: \"测试群\"", "title: \"测试群\"\nmessages: 10\nchat: 测试群", StringComparison.Ordinal)
            .Replace("早上好", "早上好 [微信红包]（红包实际金额：¥1.00）", StringComparison.Ordinal);

        var noNews = WeChatInbox.Slice(Bytes(edited), before.Length, 2, [], [], Utc8);
        Assert.False(noNews.IsFull);
        Assert.Equal(0, noNews.MessageCount);
        Assert.False(noNews.HasNews);

        var withTail = WeChatInbox.Slice(Bytes(edited + Tail), before.Length, 2, [], [], Utc8);
        Assert.Equal(2, withTail.MessageCount);
        Assert.Equal(4, withTail.TotalMessages);
        Assert.Equal(new DateTimeOffset(2026, 12, 24, 10, 30, 0, TimeSpan.FromHours(8)), withTail.Start);
    }

    [Fact]
    public void FewerMessagesThanDeliveredFallsBackToFull()
    {
        var slice = WeChatInbox.Slice(Bytes(Head), 99999, 5, ["a.png"], ["a.png"], Utc8);
        Assert.True(slice.IsFull);
        Assert.Equal(2, slice.MessageCount);
    }

    [Fact]
    public void ByteOffsetInsideMultiByteCharFallsBackToFull()
    {
        var md = Bytes("没有消息头的普通笔记，中文内容");
        var slice = WeChatInbox.Slice(md, 1, null, [], [], Utc8); // 落在「没」的第 2 个字节
        Assert.True(slice.IsFull);
        Assert.False(WeChatInbox.Slice(md, 3, null, [], [], Utc8).IsFull);
    }

    [Fact]
    public void FormatRangeUsesChineseDates()
    {
        var z = TimeSpan.FromHours(8);
        Assert.Equal("2026年12月24日 09:00～10:30", WeChatInbox.FormatRange(new(2026, 12, 24, 9, 0, 0, z), new(2026, 12, 24, 10, 30, 0, z)));
        Assert.Equal("12月24日 09:00～12月25日 08:00", WeChatInbox.FormatRange(new(2026, 12, 24, 9, 0, 0, z), new(2026, 12, 25, 8, 0, 0, z)));
        Assert.Equal("2026年12月24日 09:00", WeChatInbox.FormatRange(new(2026, 12, 24, 9, 0, 0, z), null));
        Assert.Null(WeChatInbox.FormatRange(null, null));
    }
}

public sealed class WeChatFolderAndPromptTests
{
    private static WeChatChatFolder MakeChat(TempDir dir, string name, params string[] attachments)
    {
        var chatDir = Path.Combine(dir.Path, "微信流", name);
        Directory.CreateDirectory(Path.Combine(chatDir, "附件"));
        File.WriteAllText(Path.Combine(chatDir, name + ".md"), "**张三** · 2026-12-24 09:00\n\n你好\n");
        File.WriteAllText(Path.Combine(chatDir, "其他.md"), "x");
        foreach (var a in attachments)
        {
            File.WriteAllBytes(Path.Combine(chatDir, "附件", a), [1, 2, 3]);
        }
        File.WriteAllText(Path.Combine(chatDir, "desktop.ini"), "");
        return WeChatInbox.Describe(chatDir)!;
    }

    [Fact]
    public void DescribePrefersChatNamedMarkdownAndListsAttachments()
    {
        using var dir = new TempDir();
        var chat = MakeChat(dir, "项目 群", "图 1.png", "表.xlsx");

        Assert.Equal("项目 群", chat.Chat);
        Assert.EndsWith("项目 群.md", chat.MarkdownPath, StringComparison.Ordinal);
        Assert.Equal(3, chat.Attachments.Count); // 其他.md + 两个附件，不含 desktop.ini 与主 md
        Assert.DoesNotContain(chat.Attachments, a => a.EndsWith("desktop.ini", StringComparison.OrdinalIgnoreCase));

        var scanned = WeChatInbox.Scan(Path.Combine(dir.Path, "微信流"));
        Assert.Single(scanned);
        Assert.Empty(WeChatInbox.Scan(Path.Combine(dir.Path, "不存在")));
    }

    [Fact]
    public void ContinuationPromptOnlyTellsNewMaterial()
    {
        using var dir = new TempDir();
        var chat = MakeChat(dir, "测试群", "截图2.png");
        var z = TimeSpan.FromHours(8);
        var slice = new WeChatSlice(false, 100, 5, 3, new(2026, 12, 24, 10, 30, 0, z), new(2026, 12, 24, 11, 0, 0, z),
            [Path.Combine(chat.Directory, "附件", "截图2.png")]);

        var prompt = WeChatInbox.ContinuationPrompt("测试群", chat, slice, null, chat.Directory);

        Assert.Equal("测试群 有新材料：新增 3 条消息（2026年12月24日 10:30～11:00），在 `测试群.md` 末尾；新增附件：附件\\截图2.png。接着前面的处理，不用重读旧内容。", prompt);
    }

    [Fact]
    public void ContinuationPromptPrefersMetaCount()
    {
        using var dir = new TempDir();
        var chat = MakeChat(dir, "测试群");
        var slice = new WeChatSlice(false, 100, 1, 1, null, null, []);
        var meta = new WeChatMeta { MessageCount = 7 };

        var prompt = WeChatInbox.ContinuationPrompt("测试群", chat, slice, meta, chat.Directory);

        Assert.StartsWith("测试群 有新材料：新增 7 条消息，在 `测试群.md` 末尾。", prompt, StringComparison.Ordinal);
    }

    [Fact]
    public void FirstPromptHasSkillPrefixMarkdownAndAttachments()
    {
        using var dir = new TempDir();
        var chat = MakeChat(dir, "测试群", "a b.png");
        var slice = WeChatInbox.Slice(File.ReadAllBytes(chat.MarkdownPath), null, null, [], chat.Attachments);

        var prompt = WeChatInbox.FirstPrompt("测试群", chat, slice, new WeChatMeta { Senders = ["张三", "李四"] }, "meeting-notes", chat.Directory);

        Assert.StartsWith("请使用以下技能：meeting-notes。", prompt, StringComparison.Ordinal);
        Assert.Contains("请阅读微信流导出的聊天记录「测试群」（共 1 条消息，", prompt, StringComparison.Ordinal);
        Assert.Contains("`测试群.md`", prompt, StringComparison.Ordinal);
        Assert.Contains("`附件\\a b.png`", prompt, StringComparison.Ordinal);
        Assert.Contains("发言人：张三、李四", prompt, StringComparison.Ordinal);
    }

    [Fact]
    public void PathsOutsideWorkspaceStayAbsolute()
    {
        using var dir = new TempDir();
        var chat = MakeChat(dir, "测试群");
        var slice = new WeChatSlice(false, 1, 1, 1, null, null, []);
        var prompt = WeChatInbox.ContinuationPrompt("测试群", chat, slice, null, Path.Combine(dir.Path, "别处"));
        Assert.Contains(CodeSpanOf(chat.MarkdownPath), prompt, StringComparison.Ordinal);
    }

    private static string CodeSpanOf(string s) => Transcripts.Attachments.CodeSpan(s);
}

public sealed class InboxMaterialTests
{
    [Fact]
    public void TemporaryDetectionUsesGivenRoots()
    {
        using var dir = new TempDir();
        var temp = Path.Combine(dir.Path, "tmp");
        Assert.True(WeChatInbox.IsTemporary(Path.Combine(temp, "x", "a.md"), [temp]));
        Assert.False(WeChatInbox.IsTemporary(Path.Combine(dir.Path, "tmp2", "a.md"), [temp]));
        Assert.False(WeChatInbox.IsTemporary(Path.Combine(dir.Path, "微信流", "a.md"), [temp]));
    }

    [Fact]
    public void LongTermFilesStayInPlace()
    {
        using var dir = new TempDir();
        var chatDir = Path.Combine(dir.Path, "微信流", "测试群");
        Directory.CreateDirectory(chatDir);
        var md = Path.Combine(chatDir, "测试群.md");
        File.WriteAllText(md, "x");
        var inbox = Path.Combine(dir.Path, "inbox");

        var files = WeChatInbox.PrepareMaterials([md], "测试群", inbox, DateTimeOffset.Now, [Path.Combine(dir.Path, "tmp")]);

        Assert.Equal([md], files);
        Assert.False(Directory.Exists(inbox));
    }

    [Fact]
    public void TemporaryFilesAreCopiedKeepingStructure()
    {
        using var dir = new TempDir();
        var temp = Path.Combine(dir.Path, "tmp");
        var src = Path.Combine(temp, "wechatflow-1");
        Directory.CreateDirectory(Path.Combine(src, "附件"));
        var md = Path.Combine(src, "测试群.md");
        var png = Path.Combine(src, "附件", "图.png");
        File.WriteAllText(md, "x");
        File.WriteAllBytes(png, [1]);
        var inbox = Path.Combine(dir.Path, "inbox");

        var files = WeChatInbox.PrepareMaterials([md, png], "测试:群", inbox, new DateTimeOffset(2026, 12, 24, 9, 0, 0, TimeSpan.Zero), [temp]);

        Assert.All(files, f => Assert.StartsWith(inbox, f, StringComparison.OrdinalIgnoreCase));
        Assert.EndsWith(Path.Combine("测试_群", "测试群.md"), files[0], StringComparison.Ordinal);
        Assert.EndsWith(Path.Combine("附件", "图.png"), files[1], StringComparison.Ordinal);
        Assert.True(File.Exists(files[0]) && File.Exists(files[1]));
    }
}

public sealed class InboxArgsTests
{
    [Fact]
    public void ParsesMacCompatibleArguments()
    {
        Assert.True(InboxArgs.TryParse(
            ["--source", "wechatflow", "--chat", "项目 讨论群", "--agent", "claude", "--json", "--pick", "new", "--skill", "notes",
             "--meta", @"C:\tmp\meta 1.json", "--", @"C:\微信流\项目 讨论群\项目 讨论群.md", "--不是参数.png"],
            out var a, out var error), error);

        Assert.Equal("wechatflow", a.Source);
        Assert.Equal("项目 讨论群", a.Chat);
        Assert.Equal("claude", a.Agent);
        Assert.Equal("notes", a.Skill);
        Assert.Equal(@"C:\tmp\meta 1.json", a.MetaPath);
        Assert.True(a.Json);
        Assert.Equal([@"C:\微信流\项目 讨论群\项目 讨论群.md", "--不是参数.png"], a.Files);
    }

    [Fact]
    public void ChatDefaultsToMarkdownName()
    {
        Assert.True(InboxArgs.TryParse([@"D:\x\家人群.md", @"D:\x\a.png"], out var a, out _));
        Assert.Equal("家人群", a.Chat);
    }

    [Theory]
    [InlineData(new[] { "--chat", "群" }, "没有给要收件的文件")]
    [InlineData(new[] { "--chat", "--", "a.md" }, "--chat 缺少取值")]
    [InlineData(new[] { "--oops", "--", "a.md" }, "不认识的参数")]
    [InlineData(new[] { "--", "a.png" }, "缺少 --chat")]
    public void RejectsBadArguments(string[] args, string expected)
    {
        Assert.False(InboxArgs.TryParse(args, out _, out var error));
        Assert.Contains(expected, error, StringComparison.Ordinal);
    }

    [Fact]
    public void MetaAcceptsKnownFieldsAndIgnoresUnknown()
    {
        using var dir = new TempDir();
        var path = Path.Combine(dir.Path, "meta.json");
        File.WriteAllText(path, """{"chat":"测试群","timeRange":{"start":"2026-12-24T09:00:00+08:00","end":"2026-12-24T10:00:00+08:00"},"senders":["张三"],"messageCount":"12","extra":{"x":1}}""");

        var meta = WeChatMeta.TryLoad(path);

        Assert.NotNull(meta);
        Assert.Equal(12, meta.MessageCount);
        Assert.Equal("2026-12-24T09:00:00+08:00", meta.TimeRange?.Start);
        Assert.Equal(["张三"], meta.Senders);
        Assert.Null(WeChatMeta.TryLoad(Path.Combine(dir.Path, "无.json")));
        File.WriteAllText(path, "{坏");
        Assert.Null(WeChatMeta.TryLoad(path));
    }
}

public sealed class InboxPipeTests
{
    [Fact]
    public async Task RequestRoundTripsThroughNamedPipe()
    {
        var name = "haiyin-test-" + Guid.NewGuid().ToString("N");
        InboxRequest? received = null;
        using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(20));
        var server = InboxPipe.ServeAsync(name, r =>
        {
            received = r;
            return Task.FromResult(new InboxReply { Ok = true, Pending = true, Workspace = @"C:\微信流\项目 群" });
        }, cts.Token);

        var reply = await InboxPipe.SendAsync(name, new InboxRequest
        {
            Chat = "项目 群",
            Files = [@"C:\微信流\项目 群\项目 群.md", @"C:\微信流\项目 群\附件\图 1.png"],
            Meta = new WeChatMeta { MessageCount = 3 },
        }, TimeSpan.FromSeconds(5));

        Assert.NotNull(reply);
        Assert.True(reply.Ok && reply.Pending);
        Assert.Equal(@"C:\微信流\项目 群", reply.Workspace);
        Assert.Equal("项目 群", received?.Chat);
        Assert.Equal(2, received?.Files.Count);
        Assert.Equal(3, received?.Meta?.MessageCount);
        await cts.CancelAsync();
        await server;
    }

    [Fact]
    public async Task SendReturnsNullWhenNoServer()
    {
        var reply = await InboxPipe.SendAsync("haiyin-test-" + Guid.NewGuid().ToString("N"), new InboxRequest { Chat = "x" }, TimeSpan.FromMilliseconds(200));
        Assert.Null(reply);
    }

    [Fact]
    public async Task ClientExitsWithCode4BeforeCopyingWhenAppCannotStart()
    {
        using var db = new TestDb();
        using var dir = new TempDir();
        var temp = Path.Combine(dir.Path, "tmp");
        Directory.CreateDirectory(temp);
        var md = Path.Combine(temp, "测试群.md");
        File.WriteAllText(md, "x");

        var result = await InboxClient.RunAsync(
            new InboxArgs { Chat = "测试群", Files = [md] }, db.Paths, launchApp: () => false, tempRoots: [temp]);

        Assert.False(result.Ok);
        Assert.Equal(4, result.ExitCode);
        Assert.False(Directory.Exists(db.Paths.Inbox));
    }

    [Fact]
    public async Task ClientCopiesTemporaryFilesAndReturnsPending()
    {
        using var db = new TestDb();
        using var dir = new TempDir();
        var temp = Path.Combine(dir.Path, "tmp");
        Directory.CreateDirectory(temp);
        var md = Path.Combine(temp, "测试群.md");
        File.WriteAllText(md, "x");
        InboxRequest? received = null;
        using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(20));
        var server = InboxPipe.ServeAsync(db.Paths.InboxPipeName, r =>
        {
            received = r;
            return Task.FromResult(new InboxReply { Ok = true, Pending = true });
        }, cts.Token);

        var result = await InboxClient.RunAsync(new InboxArgs { Chat = "测试群", Agent = "claude", Files = [md] }, db.Paths, tempRoots: [temp]);

        Assert.True(result.Ok, result.Error);
        Assert.True(result.Pending);
        Assert.Equal(0, result.ExitCode);
        Assert.NotNull(result.InboxDir);
        Assert.StartsWith(db.Paths.Inbox, result.InboxDir, StringComparison.OrdinalIgnoreCase);
        Assert.Equal(result.InboxDir, result.Workspace);
        Assert.True(File.Exists(received!.Files[0]));
        await cts.CancelAsync();
        await server;
    }

    [Fact]
    public void JsonOutputKeepsMacFieldNames()
    {
        var json = InboxJson.Serialize(new InboxResult { Ok = true, Pending = true, Workspace = @"C:\微信流\群", ExitCode = 0 });
        foreach (var field in new[] { "\"ok\":true", "\"pending\":true", "\"skill\":null", "\"skillSource\":null", "\"inboxDir\":null", "\"memberId\":null", "\"sessionMode\":null", "\"warnings\":[]", "微信流" })
        {
            Assert.Contains(field, json, StringComparison.Ordinal);
        }
        Assert.DoesNotContain("exitCode", json, StringComparison.Ordinal);
    }
}

public sealed class WeChatMemoryTests
{
    [Fact]
    public void MemoryRoundTripsAndDropsUnknownReferences()
    {
        using var db = new TestDb();
        var store = new WeChatMemoryStore(db.Db);

        var saved = store.Upsert(new WeChatMemory { Chat = "测试群", SkillId = "不存在的技能", SessionId = "无", LastFileOffset = 1234, LastFiles = [@"C:\a.png", @"C:\b c.png"] });

        Assert.Null(saved.SkillId);
        Assert.Null(saved.SessionId);
        Assert.Equal(1234, saved.LastFileOffset);
        Assert.Equal([@"C:\a.png", @"C:\b c.png"], saved.LastFiles);

        new SkillStore(db.Db).Upsert(new SkillRecord { Id = "notes", Name = "纪要", Path = @"C:\skills\notes" });
        Assert.Null(saved.LastMessageCount);
        store.Upsert(saved with { SkillId = "notes", LastFileOffset = 2000, LastMessageCount = 12 });
        var again = store.Get("测试群")!;
        Assert.Equal("notes", again.SkillId);
        Assert.Equal(12, again.LastMessageCount);
        Assert.Equal(2000, again.LastFileOffset);
        Assert.Single(store.List());
        Assert.Null(store.Get("别的群"));
    }

    [Fact]
    public void SameChatSessionsMatchByNameDirectoryOrMemory()
    {
        var t0 = new DateTimeOffset(2026, 12, 24, 9, 0, 0, TimeSpan.Zero);
        Session S(string id, string cwd, string? chat, int minutes) => new()
        {
            Id = id, Tool = SessionTool.Claude, Cwd = cwd, WechatChatName = chat, UpdatedAt = t0.AddMinutes(minutes),
        };
        var sessions = new[]
        {
            S("by-name", @"D:\别处", "测试群", 1),
            S("by-dir", @"C:\微信流\测试群\", null, 5),
            S("by-memory", @"D:\x", null, 3),
            S("other", @"C:\微信流\别的群", "别的群", 9),
        };

        var list = WeChatInbox.SameChatSessions("测试群", @"C:\微信流\测试群", new WeChatMemory { Chat = "测试群", SessionId = "by-memory" }, sessions);

        Assert.Equal(["by-dir", "by-memory", "by-name"], list.Select(s => s.Id));
    }

    [Fact]
    public void DefaultSkillPrefersRequestThenMemory()
    {
        var memory = new WeChatMemory { Chat = "群", SkillId = "remembered" };
        bool Exists(string id) => id is "asked" or "remembered";

        Assert.Equal(("asked", "specified"), WeChatInbox.DefaultSkill("asked", memory, Exists));
        Assert.Equal(("remembered", "memory"), WeChatInbox.DefaultSkill("gone", memory, Exists));
        Assert.Equal(((string?)null, "auto"), WeChatInbox.DefaultSkill(null, null, Exists));
    }

    [Fact]
    public void InboxLogAppendsOneLinePerEntry()
    {
        using var dir = new TempDir();
        var path = Path.Combine(dir.Path, "inbox-log.jsonl");
        var entry = new InboxLog.Entry("wechatflow", "测试群", "claude", [@"C:\a.md"], DateTimeOffset.UnixEpoch, null, null, "auto", @"C:\微信流\测试群", "new", "s1");

        InboxLog.Append(path, entry);
        InboxLog.Append(path, entry with { SessionMode = "continue" });

        var lines = File.ReadAllLines(path);
        Assert.Equal(2, lines.Length);
        Assert.Contains("\"chat\":\"测试群\"", lines[0], StringComparison.Ordinal);
        Assert.Contains("\"sessionMode\":\"continue\"", lines[1], StringComparison.Ordinal);
    }
}
