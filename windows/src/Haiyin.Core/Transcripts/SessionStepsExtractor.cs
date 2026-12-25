using System.Text.Json;
using Haiyin.Core.Hooks;
using Haiyin.Core.Models;

namespace Haiyin.Core.Transcripts;

public enum SessionStepStatus
{
    Pending,
    InProgress,
    Done,
    Skipped,
    Failed,
}

public sealed record SessionStep(string Title, SessionStepStatus Status);

/// <summary>会话最近一次的步骤计划。</summary>
public sealed record SessionStepPlan(IReadOnlyList<SessionStep> Steps)
{
    /// <summary>已完成（跳过的也算）。</summary>
    public int CompletedCount => Steps.Count(s => s.Status is SessionStepStatus.Done or SessionStepStatus.Skipped);

    public int InProgressCount => Steps.Count(s => s.Status == SessionStepStatus.InProgress);

    public bool IsAllCompleted => Steps.Count > 0 && CompletedCount == Steps.Count;

    /// <summary>当前步骤名：进行中 → 下一条待办 → 失败的。</summary>
    public string? CurrentTitle =>
        (Steps.FirstOrDefault(s => s.Status == SessionStepStatus.InProgress)
         ?? Steps.FirstOrDefault(s => s.Status == SessionStepStatus.Pending)
         ?? Steps.FirstOrDefault(s => s.Status == SessionStepStatus.Failed))?.Title;

    /// <summary>如「3/5 步骤完成 · 1 进行中」。</summary>
    public string Summary => $"{CompletedCount}/{Steps.Count} 步骤完成" + (InProgressCount > 0 ? $" · {InProgressCount} 进行中" : "");

    /// <summary>有步骤且没全部完成，或会话还在工作，才显示。</summary>
    public static bool ShouldShow(SessionStepPlan? plan, bool working) =>
        plan is { Steps.Count: > 0 } && (!plan.IsAllCompleted || working);

    public bool Equals(SessionStepPlan? other) => other is not null && Steps.SequenceEqual(other.Steps);

    public override int GetHashCode() => Steps.Aggregate(0, HashCode.Combine);
}

/// <summary>
/// 会话 JSONL 的步骤计划（W17，规则与 Mac 端 <c>SessionStepParser</c> 一致），按行顺序喂入，可增量续算：
/// <list type="bullet">
/// <item>Claude：<c>TodoWrite</c> 整份替换；新版 Claude Code 用 <c>TaskCreate</c> / <c>TaskUpdate</c> 逐条增改；</item>
/// <item>agy：<c>update_steps</c> 整份替换。</item>
/// </list>
/// </summary>
public sealed class SessionStepsExtractor(SessionTool tool)
{
    private static readonly string[] TitleKeys = ["content", "title", "subject", "step"];

    private readonly List<(string Id, SessionStep Step)> _tasks = [];
    private int _nextTask = 1;

    /// <summary>最近一次完整计划；没有为 null。</summary>
    public SessionStepPlan? Plan { get; private set; }

    public static bool IsStepTool(string? name) => name is "TodoWrite" or "TaskCreate" or "TaskUpdate" or "update_steps";

    public void Reset()
    {
        _tasks.Clear();
        _nextTask = 1;
        Plan = null;
    }

    public void Feed(IEnumerable<string> lines)
    {
        ArgumentNullException.ThrowIfNull(lines);
        foreach (var line in lines)
        {
            Feed(line);
        }
    }

    public void Feed(string line)
    {
        ArgumentNullException.ThrowIfNull(line);
        if (!MayContainSteps(line))
        {
            return;
        }
        try
        {
            using var doc = JsonDocument.Parse(line);
            Feed(doc.RootElement);
        }
        catch (JsonException)
        {
            // 半截或坏行跳过。
        }
    }

    private bool MayContainSteps(string line) => tool == SessionTool.Claude
        ? line.Contains("TodoWrite", StringComparison.Ordinal) || line.Contains("TaskCreate", StringComparison.Ordinal)
          || line.Contains("TaskUpdate", StringComparison.Ordinal) || line.Contains("/clear", StringComparison.Ordinal)
        : line.Contains("update_steps", StringComparison.Ordinal);

    /// <summary>喂入一行已解析的 JSON。</summary>
    public void Feed(JsonElement o)
    {
        if (o.ValueKind != JsonValueKind.Object)
        {
            return;
        }
        if (tool == SessionTool.Claude)
        {
            FeedClaude(o);
        }
        else
        {
            FeedAgy(o);
        }
    }

    private void FeedClaude(JsonElement o)
    {
        // 子代理有自己的清单，不能盖掉主会话的
        if (IsTrue(o, "isMeta") || IsTrue(o, "isSidechain") || HookParser.Obj(o, "message") is not { } msg ||
            !msg.TryGetProperty("content", out var content))
        {
            return;
        }
        var type = HookParser.Str(o, "type");
        if (type == "user")
        {
            if (IsClear(content))
            {
                Reset();
            }
            return;
        }
        if (type != "assistant" || content.ValueKind != JsonValueKind.Array)
        {
            return;
        }
        foreach (var block in content.EnumerateArray())
        {
            if (HookParser.Str(block, "type") != "tool_use" || HookParser.Obj(block, "input") is not { } input)
            {
                continue;
            }
            switch (HookParser.Str(block, "name"))
            {
                case "TodoWrite":
                    if (ParseSteps(input, "todos", "steps") is { } todos)
                    {
                        Plan = todos.Count == 0 ? null : new SessionStepPlan(todos);
                    }
                    break;
                case "TaskCreate":
                    CreateTask(input);
                    break;
                case "TaskUpdate":
                    UpdateTask(input);
                    break;
            }
        }
    }

    private void CreateTask(JsonElement input)
    {
        if ((Title(input) ?? HookParser.NonEmpty(HookParser.Str(input, "description"))) is not { } title)
        {
            return;
        }
        // 编号由 Claude Code 从 1 顺序分配，调用参数里没有
        var id = Id(input, "id", "taskId") ?? _nextTask.ToString(System.Globalization.CultureInfo.InvariantCulture);
        _nextTask = int.TryParse(id, out var n) && n >= _nextTask ? n + 1 : _nextTask + 1;
        var step = new SessionStep(title, ParseStatus(HookParser.Str(input, "status")));
        var index = _tasks.FindIndex(t => t.Id == id);
        if (index >= 0)
        {
            _tasks[index] = (id, step);
        }
        else
        {
            _tasks.Add((id, step));
        }
        PublishTasks();
    }

    private void UpdateTask(JsonElement input)
    {
        var id = Id(input, "taskId", "id");
        var index = _tasks.FindIndex(t => t.Id == id);
        if (index < 0)
        {
            return;
        }
        var status = HookParser.Str(input, "status")?.Trim();
        if (string.Equals(status, "deleted", StringComparison.OrdinalIgnoreCase))
        {
            _tasks.RemoveAt(index);
        }
        else
        {
            var step = _tasks[index].Step;
            _tasks[index] = (_tasks[index].Id, new SessionStep(
                Title(input) ?? step.Title, string.IsNullOrEmpty(status) ? step.Status : ParseStatus(status)));
        }
        PublishTasks();
    }

    private void PublishTasks() => Plan = _tasks.Count == 0 ? null : new SessionStepPlan(_tasks.Select(t => t.Step).ToList());

    private void FeedAgy(JsonElement o)
    {
        if (!o.TryGetProperty("tool_calls", out var calls) || calls.ValueKind != JsonValueKind.Array)
        {
            return;
        }
        foreach (var call in calls.EnumerateArray())
        {
            if (HookParser.Str(call, "name") != "update_steps")
            {
                continue;
            }
            foreach (var key in new[] { "args", "arguments", "input" })
            {
                if (call.TryGetProperty(key, out var raw) && AsJson(raw) is { ValueKind: JsonValueKind.Object } args &&
                    ParseSteps(args, "steps") is { Count: > 0 } steps)
                {
                    Plan = new SessionStepPlan(steps);
                    break;
                }
            }
        }
    }

    private static List<SessionStep>? ParseSteps(JsonElement input, params string[] keys)
    {
        foreach (var key in keys)
        {
            if (input.TryGetProperty(key, out var raw) && AsJson(raw) is { ValueKind: JsonValueKind.Array } array)
            {
                return array.EnumerateArray()
                    .Where(e => e.ValueKind == JsonValueKind.Object)
                    .Select(e => (Title: Title(e), Status: ParseStatus(HookParser.Str(e, "status"))))
                    .Where(s => s.Title is not null)
                    .Select(s => new SessionStep(s.Title!, s.Status))
                    .ToList();
            }
        }
        return null;
    }

    /// <summary>参数有时是 JSON 字符串，先还原成对象 / 数组。</summary>
    private static JsonElement? AsJson(JsonElement raw)
    {
        if (raw.ValueKind != JsonValueKind.String)
        {
            return raw;
        }
        try
        {
            using var doc = JsonDocument.Parse(raw.GetString()!);
            return doc.RootElement.Clone();
        }
        catch (JsonException)
        {
            return null;
        }
    }

    private static string? Title(JsonElement o) =>
        TitleKeys.Select(k => HookParser.NonEmpty(HookParser.Str(o, k))).FirstOrDefault(v => v is not null);

    private static string? Id(JsonElement o, params string[] keys)
    {
        foreach (var key in keys)
        {
            if (o.TryGetProperty(key, out var v) && v.ValueKind is JsonValueKind.String or JsonValueKind.Number && v.ToString().Trim() is { Length: > 0 } id)
            {
                return id;
            }
        }
        return null;
    }

    private static bool IsClear(JsonElement content)
    {
        var text = content.ValueKind switch
        {
            JsonValueKind.String => content.GetString()!,
            JsonValueKind.Array => string.Join("\n", content.EnumerateArray()
                .Where(b => HookParser.Str(b, "type") == "text").Select(b => HookParser.Str(b, "text"))),
            _ => "",
        };
        text = text.Trim();
        return text == "/clear" || text.StartsWith("/clear ", StringComparison.Ordinal)
            || (TranscriptParser.StartsWithSystemTag(text) && text.Contains("<command-name>/clear</command-name>", StringComparison.Ordinal));
    }

    private static bool IsTrue(JsonElement o, string name) => o.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.True;

    private static SessionStepStatus ParseStatus(string? raw) => raw?.Trim().ToLowerInvariant() switch
    {
        "done" or "completed" or "complete" or "finished" => SessionStepStatus.Done,
        "in_progress" or "inprogress" or "running" or "active" or "working" => SessionStepStatus.InProgress,
        "skipped" or "skip" or "cancelled" or "canceled" => SessionStepStatus.Skipped,
        "failed" or "error" => SessionStepStatus.Failed,
        _ => SessionStepStatus.Pending,
    };
}
