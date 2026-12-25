using System.Globalization;
using System.Text;
using System.Text.Json;
using Haiyin.Core.Models;
using Haiyin.Core.Transcripts;

namespace Haiyin.Core.Tests;

/// <summary>W18：单会话概览（模型、上下文、Token 分项、起止时间、步骤）与「每轮最后一条回复」判定。</summary>
public class W18Tests
{
    private static string Assistant(string id, string request, long input, long output, long cacheRead = 0, long cacheWrite = 0,
        string model = "claude-a", string ts = "2026-12-25T02:00:00Z", bool sidechain = false, long thinking = 0) =>
        JsonSerializer.Serialize(new
        {
            type = "assistant",
            timestamp = ts,
            requestId = request,
            isSidechain = sidechain,
            message = new
            {
                id,
                model,
                usage = new
                {
                    input_tokens = input,
                    output_tokens = output,
                    cache_read_input_tokens = cacheRead,
                    cache_creation_input_tokens = cacheWrite,
                    output_tokens_details = new { thinking_tokens = thinking },
                },
            },
        }) + "\n";

    private static void Append(string file, string text) => File.AppendAllText(file, text, new UTF8Encoding(false));

    private static SessionStatsSnapshot Read(SessionTool tool, params string[] lines)
    {
        using var dir = new TempDir();
        var file = Path.Combine(dir.Path, "s.jsonl");
        Append(file, string.Concat(lines));
        return new SessionStatsReader().Read(file, tool)!;
    }

    [Fact]
    public void StreamedMessageIsCountedOnceByIdAndRequest()
    {
        var s = Read(SessionTool.Claude,
            Assistant("m1", "r1", 10, 5, 100, 20, thinking: 2),
            Assistant("m1", "r1", 10, 50, 100, 20, thinking: 30),
            Assistant("m1", "r2", 1, 2, 3, 4));

        Assert.Equal((11, 52, 103, 24, 30), (s.InputTokens, s.OutputTokens, s.CacheReadTokens, s.CacheWriteTokens, s.ReasoningTokens));
        Assert.Equal(11 + 52 + 103 + 24, s.TotalTokens);
    }

    [Fact]
    public void ContextAndModelComeFromLastNonZeroMainRound()
    {
        var s = Read(SessionTool.Claude,
            Assistant("m1", "r1", 10, 5, 1000, 0, "claude-old"),
            Assistant("m2", "r2", 3, 5, 90_000, 2_000, "claude-new"),
            Assistant("sub", "r3", 7, 5, 50, 0, "claude-sub", sidechain: true),
            Assistant("m3", "r4", 0, 9, model: "claude-new"),
            Assistant("m4", "r5", 0, 0, model: "<synthetic>"));

        Assert.Equal(92_003, s.ContextTokens);
        Assert.Equal("claude-new", s.Model);
        Assert.Equal(24, s.OutputTokens); // 子代理用量计入合计
    }

    [Fact]
    public void DurationUsesFirstAndLastActivityOrNowWhenWorking()
    {
        var s = Read(SessionTool.Claude,
            "{\"type\":\"user\",\"timestamp\":\"2026-12-25T01:00:00Z\"}\n", "坏行\n", Assistant("m1", "r1", 1, 1, ts: "2026-12-25T02:05:00Z"));
        var now = DateTimeOffset.Parse("2026-12-25T04:00:00Z", CultureInfo.InvariantCulture);

        Assert.Equal("1h 5m", SessionStatsSnapshot.FormatDuration(s.Duration(working: false, now)!.Value));
        Assert.Equal("3h", SessionStatsSnapshot.FormatDuration(s.Duration(working: true, now)!.Value));
        Assert.Equal("12m", SessionStatsSnapshot.FormatDuration(TimeSpan.FromSeconds(750)));
    }

    [Fact]
    public void AgyUsageIsDeduplicatedByStep()
    {
        static string Step(int step, long input, long output) => JsonSerializer.Serialize(new
        {
            type = "PLANNER_RESPONSE", step_index = step, model = "gemini-x", input_tokens = input, output_tokens = output, cache_read_tokens = 40,
            created_at = "2026-12-25T02:00:00Z",
        }) + "\n";

        var s = Read(SessionTool.Agy, Step(1, 10, 1), Step(1, 10, 6), Step(2, 20, 3));

        Assert.Equal((30, 9, 80, 0), (s.InputTokens, s.OutputTokens, s.CacheReadTokens, s.CacheWriteTokens));
        Assert.Equal(60, s.ContextTokens);
        Assert.Equal("gemini-x", s.Model);
    }

    [Fact]
    public void UnchangedFileHitsCacheAndGrowthOnlyReadsNewBytes()
    {
        using var dir = new TempDir();
        var file = Path.Combine(dir.Path, "s.jsonl");
        // 超过一个读取块，且有一行比块还长
        Append(file, string.Concat(Enumerable.Range(0, 3000).Select(i => Assistant($"m{i}", "r", 1, 1))));
        Append(file, "{\"pad\":\"" + new string('x', 1_500_000) + "\"}\n");
        var reader = new SessionStatsReader();

        var first = reader.Read(file, SessionTool.Claude)!;
        var bytes = reader.BytesRead;
        Assert.Equal(3000, first.InputTokens);
        Assert.Equal(new FileInfo(file).Length, bytes);

        Assert.Same(first, reader.Read(file, SessionTool.Claude));
        Assert.Equal(bytes, reader.BytesRead);

        // 半行先不算，补全后计入，且只读新增部分
        var line = Assistant("new", "r", 5, 5);
        Append(file, line[..40]);
        Assert.Equal(3000, reader.Read(file, SessionTool.Claude)!.InputTokens);
        Append(file, line[40..]);
        Assert.Equal(3005, reader.Read(file, SessionTool.Claude)!.InputTokens);
        Assert.True(reader.BytesRead - bytes <= line.Length + 40);
    }

    [Fact]
    public void RewrittenFileIsReadFromScratch()
    {
        using var dir = new TempDir();
        var file = Path.Combine(dir.Path, "s.jsonl");
        Append(file, Assistant("m1", "r1", 7, 1) + Assistant("m2", "r1", 7, 1));
        var reader = new SessionStatsReader();
        Assert.Equal(14, reader.Read(file, SessionTool.Claude)!.InputTokens);

        File.WriteAllText(file, Assistant("m3", "r1", 9, 1));
        Assert.Equal(9, reader.Read(file, SessionTool.Claude)!.InputTokens);

        // 大小相同但内容改过
        File.WriteAllText(file, Assistant("m3", "r1", 8, 1));
        File.SetLastWriteTimeUtc(file, DateTime.UtcNow.AddMinutes(1));
        Assert.Equal(8, reader.Read(file, SessionTool.Claude)!.InputTokens);
        Assert.Null(reader.Read(Path.Combine(dir.Path, "none.jsonl"), SessionTool.Claude));
    }

    [Fact]
    public void StepsAreReadFromWholeFile()
    {
        var todo = JsonSerializer.Serialize(new
        {
            type = "assistant",
            message = new { content = new object[] { new { type = "tool_use", name = "TodoWrite", input = new { todos = new[] { new { content = "一", status = "completed" } } } } } },
        }) + "\n";

        Assert.Equal([new SessionStep("一", SessionStepStatus.Done)], Read(SessionTool.Claude, todo, Assistant("m", "r", 1, 1)).Steps!.Steps);
    }

    [Fact]
    public void OnlyLastReplyOfEachRoundIsMarked()
    {
        static TimelineBlock Block(TimelineBlockKind kind) => new(kind, [new TranscriptItem { Kind = TranscriptItemKind.Reply }]);
        TimelineBlock[] blocks =
        [
            Block(TimelineBlockKind.User), Block(TimelineBlockKind.Reply), Block(TimelineBlockKind.Tools), Block(TimelineBlockKind.Reply), Block(TimelineBlockKind.Tools),
            Block(TimelineBlockKind.User), Block(TimelineBlockKind.Reply), Block(TimelineBlockKind.Reply),
        ];

        Assert.Equal([3, 7], Enumerable.Range(0, blocks.Length).Where(i => TimelineBlocks.IsRoundLastReply(blocks, i)));
    }
}
