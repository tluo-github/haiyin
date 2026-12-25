using System.Text;
using System.Text.Json;
using Haiyin.Core.Hosting;
using Haiyin.Core.Markdown;
using Haiyin.Core.Models;
using Haiyin.Core.Transcripts;

namespace Haiyin.Core.Tests;

public class AttachmentsTests
{
    [Fact]
    public void BuildMessageAppendsLabeledBacktickedPaths()
    {
        var message = Attachments.BuildMessage("  帮我看看这些  ",
        [
            new Attachment(@"C:\Users\Some One\Docs\季度 报表.xlsx", AttachmentKind.File),
            new Attachment(@"D:\proj data", AttachmentKind.Folder),
            new Attachment(@"C:\shots\a.png", AttachmentKind.Image),
        ]);

        Assert.Equal(
            "帮我看看这些\n\n附件（本机路径，请直接读取或处理）：\n" +
            "- 文件：`C:\\Users\\Some One\\Docs\\季度 报表.xlsx`\n" +
            "- 文件夹：`D:\\proj data`\n" +
            "- 图片：`C:\\shots\\a.png`",
            message);
    }

    [Fact]
    public void BuildMessageWithoutTextOrAttachments()
    {
        Assert.Equal("只有正文", Attachments.BuildMessage(" 只有正文 ", []));
        Assert.StartsWith("附件（", Attachments.BuildMessage("", [new Attachment(@"C:\a.txt", AttachmentKind.File)]), StringComparison.Ordinal);
    }

    [Theory]
    [InlineData(@"C:\plain\a.txt", @"`C:\plain\a.txt`")]
    [InlineData(@"C:\we`ird\a.txt", @"`` C:\we`ird\a.txt ``")]
    [InlineData(@"C:\two``ticks", @"``` C:\two``ticks ```")]
    public void CodeSpanEscapesBackticks(string path, string expected)
    {
        Assert.Equal(expected, Attachments.CodeSpan(path));
    }

    [Fact]
    public void ClassifyDetectsFoldersAndImages()
    {
        using var dir = new TempDir();
        Assert.Equal(AttachmentKind.Folder, Attachments.Classify(dir.Path).Kind);
        Assert.Equal(AttachmentKind.Image, Attachments.Classify(Path.Combine(dir.Path, "x.JPG")).Kind);
        Assert.Equal(AttachmentKind.File, Attachments.Classify(Path.Combine(dir.Path, "x.pdf")).Kind);
        Assert.Equal("x.pdf", Attachments.Classify(Path.Combine(dir.Path, "x.pdf")).Name);
    }

    [Fact]
    public void ExtractImagePathsFindsQuotedAndBarePaths()
    {
        var text = "截图在 `C:\\Users\\Some One\\shot 1.png` 和 C:/tmp/b.JPG，另见 \"D:\\x\\c.webp\"。" +
                   "重复 C:\\tmp\\b.jpg 不算；文本 C:\\a\\readme.md 不算；https://x.com/a.png 不算。";

        Assert.Equal([@"C:\Users\Some One\shot 1.png", @"C:\tmp\b.JPG", @"D:\x\c.webp"], Attachments.ExtractImagePaths(text));
        Assert.Empty(Attachments.ExtractImagePaths(null));
    }

    [Fact]
    public void PastedImageFileNameIsTimestampedPng()
    {
        var name = Attachments.PastedImageFileName(new DateTimeOffset(2026, 12, 24, 9, 8, 7, TimeSpan.Zero));
        Assert.Matches(@"^\d{8}-\d{6}-[0-9a-f]{6}\.png$", name);
    }
}

public class AgentQuestionTests
{
    private static JsonElement Json(string json) => JsonDocument.Parse(json).RootElement.Clone();

    [Fact]
    public void ParsesClaudeQuestionsWithObjectOptionsAndRecommended()
    {
        var prompt = AgentQuestionParser.Parse("AskUserQuestion", "tu1", Json("""
            {"questions":[
              {"question":"用哪个数据库？","header":"DB","multiSelect":false,
               "options":[{"label":"(Recommended) SQLite","description":"本地文件"},{"label":"Postgres"}]},
              {"question":"要哪些功能？","multiSelect":true,"options":[{"label":"导出"},{"label":"同步"}]}
            ]}
            """))!;

        Assert.Equal("AskUserQuestion", prompt.ToolName);
        Assert.Equal("tu1", prompt.CallId);
        Assert.False(prompt.IsResolved);
        var q1 = prompt.Questions[0];
        Assert.Equal(["SQLite", "Postgres"], q1.Options);
        Assert.Equal(0, q1.RecommendedIndex);
        Assert.Equal("本地文件", q1.DescriptionAt(0));
        Assert.Null(q1.DescriptionAt(1));
        Assert.False(q1.IsMultiSelect);
        Assert.True(prompt.Questions[1].IsMultiSelect);
        Assert.Null(prompt.Questions[1].RecommendedIndex);
        Assert.Empty(prompt.Questions[1].OptionDescriptions);
    }

    [Fact]
    public void ParsesAgyQuestionsFromStringArgs()
    {
        var prompt = AgentQuestionParser.Parse("ask_question", "", Json("""
            {"questions":"[{\"question\":\"继续吗？\",\"options\":[\"是\",\"（Recommended） 否\"],\"is_multi_select\":true}]"}
            """))!;

        Assert.Null(prompt.CallId);
        Assert.Equal(["是", "否"], prompt.Questions[0].Options);
        Assert.Equal(1, prompt.Questions[0].RecommendedIndex);
        Assert.True(prompt.Questions[0].IsMultiSelect);
    }

    [Theory]
    [InlineData("Bash", """{"questions":[{"question":"x"}]}""")]
    [InlineData("AskUserQuestion", """{"questions":[]}""")]
    [InlineData("AskUserQuestion", """{"questions":[{"options":["a"]}]}""")]
    [InlineData("AskUserQuestion", """{}""")]
    public void NonQuestionsReturnNull(string tool, string args)
    {
        Assert.Null(AgentQuestionParser.Parse(tool, null, Json(args)));
    }

    [Theory]
    [InlineData(null, "User has answered your questions: \"用哪个数据库？\"=\"SQLite\".", false, "\"用哪个数据库？\"=\"SQLite\".")]
    [InlineData(null, """{"answers":{"用哪个？":"SQLite","功能":["导出","同步"]}}""", false, "功能：导出、同步；用哪个？：SQLite")]
    [InlineData(null, """{"answers":[{"question":"Q1","answer":"A"}]}""", false, "Q1：A")]
    [InlineData(null, "The user doesn't want to proceed with this tool use.", true, AgentQuestionParser.CanceledSummary)]
    [InlineData("SKIPPED", "", false, AgentQuestionParser.CanceledSummary)]
    [InlineData("DONE", "", false, "已完成作答")]
    [InlineData(null, "", true, AgentQuestionParser.CanceledSummary)]
    public void SummarizeResult(string? status, string content, bool isError, string expected)
    {
        Assert.Equal(expected, AgentQuestionParser.SummarizeResult(status, content, isError));
    }

    [Fact]
    public void FormatterListsChoicesAndNotesSkippingUnanswered()
    {
        var prompt = new AgentQuestionPrompt("AskUserQuestion", "tu1",
        [
            new AgentQuestionItem("用哪个数据库？", ["SQLite", "Postgres"], false, 0, []),
            new AgentQuestionItem("要哪些功能？", ["导出", "同步", "打印"], true, null, []),
            new AgentQuestionItem("没答的题", ["x"], false, null, []),
        ], false, null);

        var text = AgentQuestionFormatter.Format(prompt,
            new Dictionary<int, IReadOnlySet<int>> { [0] = new HashSet<int> { 0 }, [1] = new HashSet<int> { 2, 0, 9 } },
            new Dictionary<int, string> { [1] = "  打印先不急 " });

        Assert.Equal(
            "回答上述询问：\n\n1. **用哪个数据库？**\n- 选择：SQLite\n\n2. **要哪些功能？**\n- 选择：导出；打印\n- 补充：打印先不急",
            text);
        Assert.Equal("", AgentQuestionFormatter.Format(prompt, new Dictionary<int, IReadOnlySet<int>>(), new Dictionary<int, string>()));
    }

    [Fact]
    public void TranscriptKeepsQuestionsOutOfToolsAndResolvesThem()
    {
        var parser = new TranscriptParser(SessionTool.Claude);
        parser.Feed(
        [
            """{"type":"user","timestamp":"2026-12-24T06:00:00Z","message":{"content":"选个方案"}}""",
            """{"type":"assistant","message":{"id":"m1","usage":{"output_tokens":5},"content":[{"type":"tool_use","id":"q1","name":"AskUserQuestion","input":{"questions":[{"question":"A 还是 B？","options":[{"label":"A"},{"label":"B"}]}]}}]}}""",
            """{"type":"assistant","message":{"id":"m1","usage":{"output_tokens":40},"content":[{"type":"tool_use","id":"t1","name":"Bash","input":{"command":"dotnet test --filter X","description":"跑测试"}}]}}""",
        ]);

        var question = parser.Items[1];
        Assert.Equal(TranscriptItemKind.Question, question.Kind);
        Assert.False(question.Question!.IsResolved);
        Assert.Equal(TranscriptItemKind.Tool, parser.Items[2].Kind);
        Assert.Equal("命令：dotnet test --filter X\n说明：跑测试", parser.Items[2].Detail);
        Assert.Equal(40, parser.TurnOutputTokens);
        Assert.Equal(new DateTimeOffset(2026, 12, 24, 6, 0, 0, TimeSpan.Zero), parser.TurnStartedAt);

        parser.Feed("""{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"q1","content":[{"type":"text","text":"User has answered your questions: A"}]}]}}""");
        Assert.True(parser.Items[1].Question!.IsResolved);
        Assert.Equal("A", parser.Items[1].Question!.AnswerSummary);

        parser.Feed("""{"type":"assistant","message":{"id":"m2","usage":{"output_tokens":7},"content":[{"type":"text","text":"好"}]}}""");
        Assert.Equal(47, parser.TurnOutputTokens);
        parser.Feed("""{"type":"user","message":{"content":"下一轮"}}""");
        Assert.Equal(0, parser.TurnOutputTokens);
    }

    [Fact]
    public void CanceledQuestionPicksUpAnswerDeliveredFromHaiyin()
    {
        var parser = new TranscriptParser(SessionTool.Claude);
        parser.Feed(
        [
            """{"type":"assistant","message":{"id":"m1","content":[{"type":"tool_use","id":"q1","name":"AskUserQuestion","input":{"questions":[{"question":"A 还是 B？","options":[{"label":"A"},{"label":"B"}]}]}}]}}""",
            """{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"q1","is_error":true,"content":"The user doesn't want to proceed with this tool use."}]}}""",
            """{"type":"user","message":{"content":[{"type":"text","text":"[Request interrupted by user for tool use]"}]}}""",
        ]);
        Assert.Equal(AgentQuestionParser.CanceledSummary, parser.Items[0].Question!.AnswerSummary);
        Assert.Single(parser.Items);

        parser.Feed("""{"type":"user","message":{"content":"<pasted_content id=\"x\">\n回答上述询问：\n\n1. **A 还是 B？**\n- 选择：A\n- 补充：先做 A\n</pasted_content id=\"x\">"}}""");

        Assert.Equal("已在海印作答：选择：A；补充：先做 A", parser.Items[0].Question!.AnswerSummary);
        Assert.Equal(TranscriptItemKind.User, parser.Items[1].Kind);
        Assert.StartsWith("回答上述询问：", parser.Items[1].Text, StringComparison.Ordinal);
    }

    [Fact]
    public void AgyQuestionResolvesFromGeneric()
    {
        var parser = new TranscriptParser(SessionTool.Agy);
        parser.Feed(
        [
            """{"type":"PLANNER_RESPONSE","step_index":3,"output_tokens":12,"tool_calls":[{"name":"ask_question","id":"c1","args":{"questions":[{"question":"继续？","options":["是","否"]}]}}]}""",
            """{"type":"GENERIC","status":"RUNNING"}""",
        ]);
        Assert.False(parser.Items[0].Question!.IsResolved);
        Assert.Equal(12, parser.TurnOutputTokens);

        parser.Feed("""{"type":"GENERIC","status":"CANCELED","content":"user canceled"}""");
        Assert.True(parser.Items[0].Question!.IsResolved);
        Assert.Equal(AgentQuestionParser.CanceledSummary, parser.Items[0].Question!.AnswerSummary);
    }
}

public class TimelineBlocksTests
{
    private static TranscriptItem Tool(string name, ToolCallStatus status = ToolCallStatus.Ok) =>
        new() { Kind = TranscriptItemKind.Tool, ToolName = name, Text = name, ToolStatus = status };

    [Fact]
    public void GroupsConsecutiveToolsBetweenMessages()
    {
        var items = new[]
        {
            new TranscriptItem { Kind = TranscriptItemKind.User, Text = "u" },
            Tool("Read"), Tool("Edit"), Tool("Bash", ToolCallStatus.Failed),
            new TranscriptItem { Kind = TranscriptItemKind.Reply, Text = "r" },
            new TranscriptItem { Kind = TranscriptItemKind.Question, Text = "q" },
            Tool("Grep"),
        };

        var blocks = TimelineBlocks.Build(items);

        Assert.Equal(
            [TimelineBlockKind.User, TimelineBlockKind.Tools, TimelineBlockKind.Reply, TimelineBlockKind.Question, TimelineBlockKind.Tools],
            blocks.Select(b => b.Kind));
        Assert.Equal(3, blocks[1].Items.Count);
        Assert.Equal("读 1 · 改 1 · 命令 1 · 失败 1", TimelineBlocks.Summary(blocks[1].Items));
        Assert.True(blocks[1].SameAs(TimelineBlocks.Build(items)[1]));
        Assert.False(blocks[1].SameAs(blocks[4]));
    }

    [Theory]
    [InlineData("Read", ToolKind.Read)]
    [InlineData("view_file", ToolKind.Read)]
    [InlineData("Write", ToolKind.Write)]
    [InlineData("MultiEdit", ToolKind.Edit)]
    [InlineData("run_command", ToolKind.Command)]
    [InlineData("WebFetch", ToolKind.Search)]
    [InlineData("TodoWrite", ToolKind.Other)]
    public void ClassifiesToolNames(string name, ToolKind kind)
    {
        Assert.Equal(kind, TimelineBlocks.Classify(name));
    }
}

public class PromptCancellerTests
{
    private static readonly PromptCancelOptions Options =
        new(6, TimeSpan.FromMilliseconds(350), TimeSpan.FromSeconds(4), TimeSpan.FromMilliseconds(300));

    private static (FakeClock Clock, Func<TimeSpan, Task> Delay) Time()
    {
        var clock = new FakeClock(new DateTimeOffset(2026, 12, 24, 8, 0, 0, TimeSpan.Zero));
        return (clock, ts =>
        {
            clock.Advance(ts);
            return Task.CompletedTask;
        });
    }

    [Fact]
    public async Task StopsPressingOnceDismissedAfterSeveralEscapes()
    {
        var (clock, delay) = Time();
        var escapes = 0;
        // 模拟 agy 多题：第 3 下 Esc 后 0.2 秒 hooks 才报告弹窗关闭。
        DateTimeOffset? closedAt = null;
        void Esc()
        {
            if (++escapes == 3)
            {
                closedAt = clock.GetUtcNow().AddMilliseconds(200);
            }
        }

        var ok = await PromptCanceller.CancelAsync(Esc, () => closedAt is { } t && clock.GetUtcNow() >= t, Options, clock, delay);

        Assert.True(ok);
        Assert.Equal(3, escapes);
    }

    [Fact]
    public async Task TimesOutWithoutSignalAndNeverExceedsMaxEscapes()
    {
        var (clock, delay) = Time();
        var start = clock.GetUtcNow();
        var escapes = 0;

        var ok = await PromptCanceller.CancelAsync(() => escapes++, () => false, Options, clock, delay);

        Assert.False(ok);
        Assert.Equal(6, escapes);
        Assert.Equal(TimeSpan.FromSeconds(4), clock.GetUtcNow() - start);
    }

    [Fact]
    public async Task SignalAfterLastEscapeWithinTimeoutStillSucceeds()
    {
        var (clock, delay) = Time();
        var start = clock.GetUtcNow();
        var escapes = 0;

        var ok = await PromptCanceller.CancelAsync(() => escapes++, () => clock.GetUtcNow() - start >= TimeSpan.FromSeconds(3), Options, clock, delay);

        Assert.True(ok);
        Assert.Equal(6, escapes);
    }

    [Fact]
    public void ClaudePressesAtMostTwiceToAvoidRewindMenu()
    {
        Assert.Equal(2, PromptCancelOptions.Claude.MaxEscapes);
        Assert.True(PromptCancelOptions.Claude.EscapeInterval >= TimeSpan.FromSeconds(1));
        Assert.Equal(6, PromptCancelOptions.Agy.MaxEscapes);
    }
}

public class MarkdownParserTests
{
    /// <summary>把解析结果压成紧凑文本，便于断言结构。</summary>
    private static string Dump(IEnumerable<MdBlock> blocks) => string.Join("\n", blocks.Select(Dump));

    private static string Dump(MdBlock block) => block switch
    {
        MdHeading h => $"H{h.Level}({Dump(h.Inlines)})",
        MdParagraph p => $"P({Dump(p.Inlines)})",
        MdCodeBlock c => $"CODE[{c.Language}]({c.Code})",
        MdList l => $"{(l.Ordered ? $"OL{l.Start}" : "UL")}[{string.Join(" | ", l.Items.Select(i => string.Join(" ", i.Select(Dump))))}]",
        MdTable t => $"TABLE[{string.Join(",", t.Header.Select(Dump))}][{string.Join(",", t.Aligns)}]" +
                     string.Concat(t.Rows.Select(r => $"[{string.Join(",", r.Select(Dump))}]")),
        MdQuote q => $"QUOTE({Dump(q.Blocks)})",
        MdRule => "HR",
        _ => "?",
    };

    private static string Dump(IEnumerable<MdInline> inlines) => string.Concat(inlines.Select(i => i switch
    {
        MdText t => t.Text,
        MdCode c => $"`{c.Code}`",
        MdBold b => $"<b>{Dump(b.Children)}</b>",
        MdItalic it => $"<i>{Dump(it.Children)}</i>",
        MdStrike s => $"<s>{Dump(s.Children)}</s>",
        MdLink l => $"<a {l.Url}>{Dump(l.Children)}</a>",
        MdLineBreak => "<br>",
        _ => "?",
    }));

    [Fact]
    public void HeadingsParagraphsAndInlines()
    {
        var md = "# 标题 #\n\n这是 **粗体**、*斜体*、~~删掉~~、`code` 和 [链接](https://a.com \"t\")。\n第二行 ***都有***\n\n## 二级";

        Assert.Equal(
            "H1(标题)\nP(这是 <b>粗体</b>、<i>斜体</i>、<s>删掉</s>、`code` 和 <a https://a.com>链接</a>。<br>第二行 <b><i>都有</i></b>)\nH2(二级)",
            Dump(MarkdownParser.Parse(md)));
    }

    [Fact]
    public void SnakeCaseAndStarsInCodeAreNotEmphasis()
    {
        Assert.Equal("P(用 snake_case_name 和 `a*b*c` 以及 2 * 3 * 4)",
            Dump(MarkdownParser.Parse("用 snake_case_name 和 `a*b*c` 以及 2 * 3 * 4")));
    }

    [Fact]
    public void EscapesAutolinksAndBareUrls()
    {
        Assert.Equal("P(*不斜* <a https://x.com/a?b=1>https://x.com/a?b=1</a>。<a http://y.cn>http://y.cn</a>)",
            Dump(MarkdownParser.Parse(@"\*不斜\* https://x.com/a?b=1。<http://y.cn>")));
        // 两个反斜杠转义的是反斜杠本身，后面的星号仍是斜体。
        Assert.Equal(@"P(\<i>斜</i>)", Dump(MarkdownParser.Parse(@"\\*斜*")));
    }

    [Fact]
    public void FencedCodeKeepsContentVerbatim()
    {
        var md = "前\n```csharp\nvar a = **b**;\n  缩进\n```\n后\n~~~\nno lang\n~~~";

        Assert.Equal("P(前)\nCODE[csharp](var a = **b**;\n  缩进)\nP(后)\nCODE[](no lang)", Dump(MarkdownParser.Parse(md)));
    }

    [Fact]
    public void ListsNestedAndOrdered()
    {
        var md = "- 一\n- 二\n  - 二.1\n  - 二.2\n- 三 **粗**\n\n3. 甲\n4. 乙\n   接续行\n";

        Assert.Equal(
            "UL[P(一) | P(二) UL[P(二.1) | P(二.2)] | P(三 <b>粗</b>)]\nOL3[P(甲) | P(乙<br>接续行)]",
            Dump(MarkdownParser.Parse(md)));
    }

    [Fact]
    public void LooseListWithBlankLinesStaysOneList()
    {
        Assert.Equal("OL1[P(a) | P(b) | P(c)]", Dump(MarkdownParser.Parse("1. a\n\n2. b\n\n3. c")));
    }

    [Fact]
    public void TablesWithAlignmentEscapedPipesAndShortRows()
    {
        var md = "| 名称 | 数量 | 说明 |\n|:---|---:|:-:|\n| a\\|b | 1 | `x|y` |\n| 只有一格 |\n\n下文";

        Assert.Equal(
            "TABLE[名称,数量,说明][Left,Right,Center][a|b,1,`x|y`][只有一格,,]\nP(下文)",
            Dump(MarkdownParser.Parse(md)));
    }

    [Fact]
    public void QuotesRulesAndCrLf()
    {
        Assert.Equal("QUOTE(P(引用 <b>粗</b><br>第二行))\nHR\nP(尾)",
            Dump(MarkdownParser.Parse("> 引用 **粗**\r\n> 第二行\r\n\r\n---\r\n尾")));
    }

    [Fact]
    public void UnclosedMarkersStayLiteral()
    {
        Assert.Equal("P(**没闭合 和 `也没 和 [x](没)", Dump(MarkdownParser.Parse("**没闭合 和 `也没 和 [x](没")).Replace("<a 没>x</a>", "[x](没)", StringComparison.Ordinal));
        Assert.Empty(MarkdownParser.Parse(""));
        Assert.Empty(MarkdownParser.Parse(null));
    }
}
