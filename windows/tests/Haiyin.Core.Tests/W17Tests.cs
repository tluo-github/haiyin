using System.Globalization;
using System.Text.Json;
using Haiyin.Core.Models;
using Haiyin.Core.Transcripts;

namespace Haiyin.Core.Tests;

/// <summary>W17：「正在做什么」提取与步骤清单解析。</summary>
public class W17Tests
{
    private const string Cwd = @"D:\work\demo";

    private static string User(string text, string ts = "2026-12-25T02:00:00Z") =>
        JsonSerializer.Serialize(new { type = "user", timestamp = ts, message = new { role = "user", content = text } });

    private static string ToolUse(string id, string name, object input, long output = 0, string ts = "2026-12-25T02:00:05Z", string? msgId = null, bool sidechain = false) =>
        JsonSerializer.Serialize(new
        {
            type = "assistant",
            timestamp = ts,
            isSidechain = sidechain,
            requestId = "r-" + (msgId ?? id),
            message = new
            {
                id = msgId ?? "m-" + id,
                model = "claude-test",
                content = new object[] { new { type = "tool_use", id, name, input } },
                usage = new { input_tokens = 1, output_tokens = output },
            },
        });

    private static string Result(string id) => JsonSerializer.Serialize(new
    {
        type = "user",
        timestamp = "2026-12-25T02:00:09Z",
        message = new { role = "user", content = new object[] { new { type = "tool_result", tool_use_id = id, content = "ok" } } },
    });

    private static WorkingActivity Activity(string? hookDetail, params string[] lines)
    {
        var parser = new TranscriptParser(SessionTool.Claude);
        parser.Feed(lines);
        return WorkingActivityExtractor.Extract(parser.Items, parser.TurnStartedAt, parser.TurnOutputTokens, hookDetail, Cwd);
    }

    private static SessionStepPlan? Steps(SessionTool tool, params string[] lines)
    {
        var steps = new SessionStepsExtractor(tool);
        steps.Feed(lines);
        return steps.Plan;
    }

    // ---------------- 正在做什么 ----------------

    [Fact]
    public void RunningCommandUsesDescriptionCommandAndStartTime()
    {
        var a = Activity("忽略", User("跑测试"), ToolUse("t1", "Bash", new { command = "dotnet test", description = "运行单元测试" }));

        Assert.Equal("运行单元测试", a.ToolLabel);
        Assert.Equal("$ dotnet test", a.Command);
        Assert.Equal(DateTimeOffset.Parse("2026-12-25T02:00:05Z", CultureInfo.InvariantCulture), a.StepStartedAt);
        Assert.Equal(DateTimeOffset.Parse("2026-12-25T02:00:00Z", CultureInfo.InvariantCulture), a.RoundStartedAt);
    }

    [Fact]
    public void RunningReadShowsRelativePath()
    {
        var a = Activity(null, User("看看"), ToolUse("t1", "Read", new { file_path = @"D:\work\demo\src\a.cs" }));

        Assert.Equal("读取文件", a.ToolLabel);
        Assert.Equal(@"src\a.cs", a.Command);
    }

    [Fact]
    public void LatestUnfinishedToolWinsAndFinishedOnesAreSkipped()
    {
        var a = Activity(null, User("看看"),
            ToolUse("t1", "Bash", new { command = "one" }), ToolUse("t2", "Bash", new { command = "two" }), Result("t2"));

        Assert.Equal("$ one", a.Command);
    }

    [Fact]
    public void WithoutRunningToolFallsBackToHookDetailThenThinking()
    {
        string[] lines = [User("看看"), ToolUse("t1", "Bash", new { command = "one" }), Result("t1")];

        Assert.Equal("Bash：two", Activity("Bash：two", lines).ToolLabel);
        var idle = Activity(" ", lines);
        Assert.Equal(WorkingActivityExtractor.Thinking, idle.ToolLabel);
        Assert.Null(idle.Command);
        Assert.Null(idle.StepStartedAt);
    }

    [Fact]
    public void UnfinishedToolFromPreviousRoundIsIgnored()
    {
        var a = Activity(null, User("第一轮"), ToolUse("t1", "Bash", new { command = "old" }), User("第二轮", "2026-12-25T03:00:00Z"));

        Assert.Equal(WorkingActivityExtractor.Thinking, a.ToolLabel);
        Assert.Equal(DateTimeOffset.Parse("2026-12-25T03:00:00Z", CultureInfo.InvariantCulture), a.RoundStartedAt);
    }

    [Fact]
    public void RoundTokensSumThisRoundAndDeduplicateStreamedMessage()
    {
        var a = Activity(null,
            User("第一轮"), ToolUse("t0", "Bash", new { command = "x" }, 999),
            User("第二轮"),
            ToolUse("t1", "Bash", new { command = "a" }, 100, msgId: "same"),
            ToolUse("t2", "Bash", new { command = "b" }, 120, msgId: "same"),
            ToolUse("t3", "Bash", new { command = "c" }, 30));

        Assert.Equal(150, a.RoundOutputTokens);
    }

    [Theory]
    [InlineData(-5, "0s")]
    [InlineData(20, "20s")]
    [InlineData(62, "1m 2s")]
    [InlineData(3720, "1h 2m")]
    public void ElapsedIsFormatted(int seconds, string expected) =>
        Assert.Equal(expected, WorkingActivityExtractor.FormatElapsed(TimeSpan.FromSeconds(seconds)));

    [Theory]
    [InlineData(950, "950")]
    [InlineData(92_345, "92.3k")]
    [InlineData(99_999, "99.9k")]
    [InlineData(120_400, "120k")]
    [InlineData(1_250_000, "1.25M")]
    public void TokensAreFormatted(long tokens, string expected) =>
        Assert.Equal(expected, WorkingActivityExtractor.FormatTokens(tokens));

    [Theory]
    [InlineData(@"D:\work\demo\a.cs", "a.cs")]
    [InlineData("d:/work/demo/sub/a.cs", @"sub\a.cs")]
    [InlineData(@"D:\work\demo2\a.cs", @"D:\work\demo2\a.cs")]
    [InlineData(@"C:\home\x\a.cs", @"~\x\a.cs")]
    public void PathsAreShortened(string path, string expected) =>
        Assert.Equal(expected, WorkingActivityExtractor.ShortPath(path, Cwd, @"C:\home"));

    // ---------------- 步骤清单 ----------------

    [Fact]
    public void TodoWriteLatestPlanWins()
    {
        var plan = Steps(SessionTool.Claude,
            ToolUse("t1", "TodoWrite", new { todos = new[] { new { content = "旧", status = "pending" } } }),
            ToolUse("t2", "TodoWrite", new
            {
                todos = new[]
                {
                    new { content = "读代码", status = "completed" },
                    new { content = "改代码", status = "in_progress" },
                    new { content = "跑测试", status = "pending" },
                },
            }));

        Assert.Equal(["读代码", "改代码", "跑测试"], plan!.Steps.Select(s => s.Title));
        Assert.Equal("1/3 步骤完成 · 1 进行中", plan.Summary);
        Assert.Equal("改代码", plan.CurrentTitle);
    }

    [Fact]
    public void TaskCreateAndUpdateBuildPlan()
    {
        var plan = Steps(SessionTool.Claude,
            ToolUse("t1", "TaskCreate", new { subject = "读代码", description = "细节" }),
            ToolUse("t2", "TaskCreate", new { subject = "改代码" }),
            ToolUse("t3", "TaskCreate", new { subject = "多余" }),
            ToolUse("t4", "TaskUpdate", new { taskId = "1", status = "completed" }),
            ToolUse("t5", "TaskUpdate", new { taskId = "2", status = "in_progress" }),
            ToolUse("t6", "TaskUpdate", new { taskId = "3", status = "deleted" }));

        Assert.Equal([new SessionStep("读代码", SessionStepStatus.Done), new SessionStep("改代码", SessionStepStatus.InProgress)], plan!.Steps);
    }

    [Fact]
    public void SubagentStepsAreIgnoredAndClearResets()
    {
        var todo = new { todos = new[] { new { content = "主", status = "pending" } } };
        var side = new { todos = new[] { new { content = "子", status = "pending" } } };

        Assert.Equal("主", Steps(SessionTool.Claude, ToolUse("t1", "TodoWrite", todo), ToolUse("t2", "TodoWrite", side, sidechain: true))!.Steps[0].Title);
        Assert.Null(Steps(SessionTool.Claude, ToolUse("t1", "TodoWrite", todo), User("<command-name>/clear</command-name>")));
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void AgyUpdateStepsAcceptsObjectOrStringArgs(bool asString)
    {
        var args = new { steps = new[] { new { title = "一", status = "done" }, new { title = "二", status = "in_progress" }, new { title = "三", status = "pending" } } };
        var line = JsonSerializer.Serialize(new
        {
            type = "PLANNER_RESPONSE",
            tool_calls = new[] { new { name = "update_steps", args = asString ? (object)JsonSerializer.Serialize(args) : args } },
        });

        var plan = Steps(SessionTool.Agy, line, "{坏行 update_steps");

        Assert.Equal([SessionStepStatus.Done, SessionStepStatus.InProgress, SessionStepStatus.Pending], plan!.Steps.Select(s => s.Status));
    }

    [Fact]
    public void FinishedPlanHidesOnceNotWorking()
    {
        var open = new SessionStepPlan([new("一", SessionStepStatus.Done), new("二", SessionStepStatus.Pending)]);
        var done = new SessionStepPlan([new("一", SessionStepStatus.Done), new("二", SessionStepStatus.Skipped)]);

        Assert.True(SessionStepPlan.ShouldShow(open, working: false));
        Assert.True(SessionStepPlan.ShouldShow(done, working: true));
        Assert.False(SessionStepPlan.ShouldShow(done, working: false));
        Assert.False(SessionStepPlan.ShouldShow(null, working: true));
        Assert.False(SessionStepPlan.ShouldShow(new SessionStepPlan([]), working: true));
    }
}
