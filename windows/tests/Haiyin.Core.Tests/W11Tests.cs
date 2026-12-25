using System.Text;
using Haiyin.Core.Markdown;
using Haiyin.Core.Models;
using Haiyin.Core.Storage;
using Haiyin.Core.Transcripts;

namespace Haiyin.Core.Tests;

/// <summary>W11：尾部字节分页、token 偏移增量续读、长消息 / 代码块折叠、.md 路径识别。</summary>
public class W11Tests
{
    private static string Line(int i, int pad = 0) => $"{{\"n\":{i},\"pad\":\"{new string('x', pad)}\"}}";

    private static void Append(string file, string text) =>
        File.AppendAllText(file, text, new UTF8Encoding(false));

    // ---------------- TranscriptPager ----------------

    [Fact]
    public void FirstReadOnlyTakesTailPageAlignedToWholeLines()
    {
        using var dir = new TempDir();
        var file = Path.Combine(dir.Path, "s.jsonl");
        Append(file, string.Concat(Enumerable.Range(0, 100).Select(i => Line(i, 30) + "\n")));
        var pager = new TranscriptPager(file, pageSize: 500);

        var lines = pager.ReadNew();

        Assert.NotEmpty(lines);
        Assert.True(lines.Count < 100);
        Assert.Equal(Line(99, 30), lines[^1]);
        Assert.All(lines, l => Assert.StartsWith("{\"n\":", l, StringComparison.Ordinal)); // 没有半行
        Assert.True(pager.HasEarlier);
        Assert.Equal(new FileInfo(file).Length, pager.EndOffset);
        Assert.True(new FileInfo(file).Length - pager.StartOffset <= 500);
    }

    [Fact]
    public void ReadEarlierPagesBackUntilStartWithoutGapsOrDuplicates()
    {
        using var dir = new TempDir();
        var file = Path.Combine(dir.Path, "s.jsonl");
        Append(file, string.Concat(Enumerable.Range(0, 200).Select(i => Line(i, 20) + "\r\n")));
        var pager = new TranscriptPager(file, pageSize: 700);

        var all = new List<string>(pager.ReadNew());
        var pages = 0;
        while (pager.HasEarlier)
        {
            var page = pager.ReadEarlier();
            Assert.NotEmpty(page.Following);
            Assert.Equal(all[0], page.Following[0]); // 紧跟其后的就是已读的第一行
            all.InsertRange(0, page.Lines);
            pages++;
        }

        Assert.True(pages > 3);
        Assert.Equal(Enumerable.Range(0, 200).Select(i => Line(i, 20)), all);
        Assert.Empty(pager.ReadEarlier().Lines);
    }

    [Fact]
    public void IncrementalReadKeepsHalfLineAndResetsWhenFileShrinks()
    {
        using var dir = new TempDir();
        var file = Path.Combine(dir.Path, "s.jsonl");
        Append(file, Line(1) + "\n");
        var pager = new TranscriptPager(file);
        Assert.Single(pager.ReadNew());
        Assert.False(pager.HasEarlier);

        Append(file, Line(2) + "\n" + "{\"half\":");
        Assert.Equal([Line(2)], pager.ReadNew());
        Append(file, "1}\n");
        Assert.Equal(["{\"half\":1}"], pager.ReadNew());
        Assert.Empty(pager.ReadNew());

        File.WriteAllText(file, Line(9) + "\n");
        Assert.Equal([Line(9)], pager.ReadNew());
        Assert.True(pager.WasReset);
        Assert.False(pager.ReadNew().Count > 0 || pager.WasReset);
    }

    [Fact]
    public void LineLongerThanPageIsNeverSplit()
    {
        using var dir = new TempDir();
        var file = Path.Combine(dir.Path, "s.jsonl");
        Append(file, Line(1, 10) + "\n" + Line(2, 3000) + "\n" + Line(3, 2000) + "\n");
        var pager = new TranscriptPager(file, pageSize: 1000);

        var lines = pager.ReadNew();

        Assert.Equal([Line(3, 2000)], lines);
        var page = pager.ReadEarlier();
        Assert.Equal([Line(2, 3000)], page.Lines);
        Assert.Equal([Line(1, 10)], pager.ReadEarlier().Lines);
        Assert.False(pager.HasEarlier);
    }

    [Fact]
    public void EarlierPageToolResultsResolveWithFollowingLines()
    {
        using var dir = new TempDir();
        var file = Path.Combine(dir.Path, "s.jsonl");
        var use = """{"type":"assistant","timestamp":"2026-12-25T01:00:00Z","message":{"role":"assistant","content":[{"type":"tool_use","id":"t1","name":"Read","input":{"file_path":"C:\\a.txt"}}]}}""";
        var result = """{"type":"user","timestamp":"2026-12-25T01:00:01Z","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":"ok"}]}}""";
        var filler = string.Concat(Enumerable.Range(0, 30).Select(i => """{"type":"system","n":""" + i + "}\n"));
        Append(file, use + "\n" + result + "\n" + filler);
        var pager = new TranscriptPager(file, pageSize: 400);
        pager.ReadNew();
        while (pager.HasEarlier)
        {
            var page = pager.ReadEarlier();
            if (!page.Lines.Contains(use))
            {
                continue;
            }
            var parser = new TranscriptParser(SessionTool.Claude);
            parser.Feed(page.Lines);
            var count = parser.Items.Count;
            parser.Feed(page.Following);
            var tool = parser.Items.Take(count).Single(i => i.Kind == TranscriptItemKind.Tool);
            Assert.Equal(ToolCallStatus.Ok, tool.ToolStatus);
            return;
        }
        Assert.Fail("没读到工具调用那一页");
    }

    // ---------------- token 偏移增量续读 ----------------

    private static string Usage(string id, string rid, int output, string ts = "2026-12-25T06:00:00Z") =>
        $"{{\"type\":\"assistant\",\"requestId\":\"{rid}\",\"cwd\":\"D:\\\\p\",\"timestamp\":\"{ts}\",\"message\":{{\"id\":\"{id}\",\"model\":\"m\",\"usage\":{{\"input_tokens\":5,\"output_tokens\":{output}}}}}}}\n";

    [Fact]
    public void IncrementalIndexReadsOnlyNewBytesAndDedupesStreamingAcrossReads()
    {
        using var t = new TestDb();
        var store = new DailyTokenStore(t.Db);
        var offsets = new SessionFileOffsetStore(t.Db);
        var profile = Path.Combine(t.Paths.Root, "profile");
        var file = Path.Combine(profile, ".claude", "projects", "p", "s.jsonl");
        Directory.CreateDirectory(Path.GetDirectoryName(file)!);
        Append(file, Usage("m1", "r1", 10) + Usage("m2", "r2", 3));
        var indexer = new TokenUsageIndexer(store, profile, TimeZoneInfo.Utc, offsets);

        indexer.IndexChanged();
        var row = store.ListForFile(file).Single();
        Assert.Equal((13L, 10L, 2L), (row.TokensOut, row.TokensIn, row.Requests));

        // m2 流式续写（同 id 更大的值）+ 新消息 m3：只读新增字节，m2 只计差值
        var before = new FileInfo(file).Length;
        Append(file, Usage("m2", "r2", 8) + Usage("m3", "r3", 1));
        File.SetLastWriteTimeUtc(file, DateTime.UtcNow.AddSeconds(5));
        indexer.ResetCounters();
        indexer.IndexChanged();
        Assert.Equal(new FileInfo(file).Length - before, indexer.LastBytesRead);
        row = store.ListForFile(file).Single();
        Assert.Equal((10L + 8 + 1, 15L, 3L), (row.TokensOut, row.TokensIn, row.Requests));
        Assert.Equal(@"D:\p", row.Project);

        // 没变：一个字节都不读
        indexer.ResetCounters();
        indexer.IndexChanged();
        Assert.Equal(0, indexer.LastBytesRead);

        // 重启（新 indexer、同一个库）也不重扫
        var restarted = new TokenUsageIndexer(store, profile, TimeZoneInfo.Utc, offsets);
        restarted.IndexChanged();
        Assert.Equal(0, restarted.LastBytesRead);

        // 末尾半行先不算，补齐后再算
        Append(file, Usage("m4", "r4", 100)[..20]);
        File.SetLastWriteTimeUtc(file, DateTime.UtcNow.AddSeconds(10));
        restarted.IndexChanged();
        Assert.Equal(19L, store.ListForFile(file).Single().TokensOut);
        Append(file, Usage("m4", "r4", 100)[20..]);
        File.SetLastWriteTimeUtc(file, DateTime.UtcNow.AddSeconds(15));
        restarted.IndexChanged();
        Assert.Equal(119L, store.ListForFile(file).Single().TokensOut);
        Assert.Equal(4L, store.ListForFile(file).Single().Requests);
    }

    [Fact]
    public void ShrunkFileFallsBackToFullRecount()
    {
        using var t = new TestDb();
        var store = new DailyTokenStore(t.Db);
        var profile = Path.Combine(t.Paths.Root, "profile");
        var file = Path.Combine(profile, ".claude", "projects", "p", "s.jsonl");
        Directory.CreateDirectory(Path.GetDirectoryName(file)!);
        Append(file, Usage("m1", "r1", 10) + Usage("m2", "r2", 3));
        var indexer = new TokenUsageIndexer(store, profile, TimeZoneInfo.Utc, new SessionFileOffsetStore(t.Db));
        indexer.IndexChanged();

        File.WriteAllText(file, Usage("x", "y", 4));
        indexer.IndexChanged();

        var row = store.ListForFile(file).Single();
        Assert.Equal((4L, 1L), (row.TokensOut, row.Requests));
    }

    [Fact]
    public void IncrementalParserMatchesFullParse()
    {
        var lines = new[]
        {
            Usage("a", "1", 1), Usage("a", "1", 5), Usage("b", "2", 2, "2026-12-26T01:00:00Z"), Usage("b", "2", 7, "2026-12-26T01:00:00Z"), Usage("c", "3", 3),
        }.Select(l => l.TrimEnd('\n')).ToList();
        var full = TokenUsageParser.Parse(SessionTool.Claude, lines, TimeZoneInfo.Utc).Daily;

        for (var split = 0; split <= lines.Count; split++)
        {
            var first = TokenUsageParser.ParseIncremental(SessionTool.Claude, lines.Take(split), TimeZoneInfo.Utc, null);
            var second = TokenUsageParser.ParseIncremental(SessionTool.Claude, lines.Skip(split), TimeZoneInfo.Utc, first.Tail);
            var merged = first.Daily.Concat(second.Daily)
                .GroupBy(d => (d.Day, d.Model))
                .Select(g => new DailyModelUsage(g.Key.Day, g.Key.Model, g.Sum(d => d.TokensIn), g.Sum(d => d.TokensOut), 0, 0, g.Sum(d => d.Requests)))
                .OrderBy(d => d.Day, StringComparer.Ordinal).ToList();
            Assert.Equal(full.Select(d => (d.Day, d.TokensIn, d.TokensOut, d.Requests)), merged.Select(d => (d.Day, d.TokensIn, d.TokensOut, d.Requests)));
        }
    }

    // ---------------- 折叠 ----------------

    [Fact]
    public void ShortMessageIsNotFolded()
    {
        var r = MarkdownFold.Message("短消息\n第二行");
        Assert.False(r.Folded);
        Assert.Equal(2, r.Lines);
    }

    [Fact]
    public void LongMessageFoldsByLinesOrChars()
    {
        var manyLines = string.Join('\n', Enumerable.Range(1, 40).Select(i => $"第 {i} 行"));
        var byLines = MarkdownFold.Message(manyLines);
        Assert.True(byLines.Folded);
        Assert.Equal(40, byLines.Lines);
        Assert.Equal(MarkdownFold.MessageMaxLines, byLines.Preview.Split('\n').Length);

        var longText = new string('字', 3000);
        var byChars = MarkdownFold.Message(longText);
        Assert.True(byChars.Folded);
        Assert.Equal(3000, byChars.Chars);
        Assert.True(byChars.Preview.Length <= MarkdownFold.MessageMaxChars);
    }

    [Fact]
    public void FoldNeverCutsInsideCodeFenceOrSurrogatePair()
    {
        var text = "说明文字\n```cs\n" + string.Join('\n', Enumerable.Range(0, 40).Select(i => $"var x{i} = {i};")) + "\n```\n结尾";
        var r = MarkdownFold.Message(text);
        Assert.True(r.Folded);
        Assert.Equal("说明文字", r.Preview);

        var codeFirst = "```\n" + string.Join('\n', Enumerable.Range(0, 40).Select(i => $"line {i}")) + "\n```";
        var c = MarkdownFold.Message(codeFirst);
        Assert.EndsWith("\n```", c.Preview, StringComparison.Ordinal);
        Assert.Equal(2, c.Preview.Split('\n').Count(l => l == "```"));

        var emoji = new string('a', MarkdownFold.MessageMaxChars - 2) + "😀😀😀";
        var e = MarkdownFold.Message(emoji);
        Assert.False(char.IsHighSurrogate(e.Preview[^1]));
    }

    [Fact]
    public void LongCodeBlockShowsFirstFourteenLines()
    {
        Assert.False(MarkdownFold.Code(string.Join('\n', Enumerable.Range(0, 18))).Folded);
        var r = MarkdownFold.Code(string.Join('\n', Enumerable.Range(0, 30)) + "\n");
        Assert.True(r.Folded);
        Assert.Equal(30, r.Lines);
        Assert.Equal(MarkdownFold.CodePreviewLines, r.Preview.Split('\n').Length);
    }

    // ---------------- .md 路径 ----------------

    [Fact]
    public void ExtractsAbsoluteAndBacktickRelativeMarkdownPaths()
    {
        var existing = new HashSet<string>(StringComparer.OrdinalIgnoreCase) { @"D:\Code\haiyin\docs\设计.md", @"C:\notes\a b.md", @"D:\Code\haiyin\README.md" };
        var text = "见 `docs/设计.md` 和 \"C:\\notes\\a b.md\"，还有 D:\\Code\\haiyin\\README.md。不存在的 `x.md`、图片 `a.png`、`docs/设计.md` 重复";

        var paths = Attachments.ExtractMarkdownPaths(text, @"D:\Code\haiyin", existing.Contains);

        Assert.Equal([@"D:\Code\haiyin\docs\设计.md", @"C:\notes\a b.md", @"D:\Code\haiyin\README.md"], paths);
        Assert.Empty(Attachments.ExtractMarkdownPaths("`docs/设计.md`", null, existing.Contains));
    }
}
