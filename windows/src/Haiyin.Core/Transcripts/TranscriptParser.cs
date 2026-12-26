using System.Globalization;
using System.Text.Json;
using System.Text.RegularExpressions;
using Haiyin.Core.Hooks;
using Haiyin.Core.Models;

namespace Haiyin.Core.Transcripts;

/// <summary>暂时找不到调用的工具结果。</summary>
public sealed record OrphanToolResult(ToolCallStatus Status, string? Content, bool IsError);

/// <summary>一条还在排队的消息。</summary>
public sealed record QueuedMessage(string Text, DateTimeOffset? Timestamp);

/// <summary>
/// 会话时间线增量解析（只读 JSONL，不碰终端输出）。逐行喂入，<see cref="Items"/> 为当前完整时间线：
/// <list type="bullet">
/// <item>Claude Code：type=user 的人类消息、type=assistant 的 text 块与 tool_use 块；tool_result 回填工具状态；跳过 isMeta / 侧链 / 系统标签。</item>
/// <item>agy：USER_INPUT（取 &lt;USER_REQUEST&gt; 内文）、PLANNER_RESPONSE 的 content 与 tool_calls；GENERIC 按顺序回填工具状态。</item>
/// </list>
/// </summary>
public sealed partial class TranscriptParser(SessionTool tool)
{
    /// <summary>Claude Code 写进用户消息的系统标签（以这些开头的不是用户手打的话）。</summary>
    private static readonly HashSet<string> ClaudeSystemTags = new(StringComparer.OrdinalIgnoreCase)
    {
        "task-notification", "command-name", "command-message", "command-args", "local-command-stdout",
        "local-command-stderr", "local-command-caveat", "system-reminder", "bash-input", "bash-stdout", "bash-stderr",
    };

    private readonly List<TranscriptItem> _items = [];
    private readonly Dictionary<string, int> _toolIndexById = new(StringComparer.Ordinal);
    private readonly Queue<int> _agyPendingTools = new();
    private readonly Dictionary<string, long> _turnOutput = new(StringComparer.Ordinal);
    private int _anonOutput;

    public SessionTool Tool { get; } = tool;

    public IReadOnlyList<TranscriptItem> Items => _items;

    private readonly List<QueuedMessage> _queue = [];

    /// <summary>
    /// AI 工作时发出、还没被它读到的消息（Claude 写成 queue-operation 记录；按先后）。
    /// 被读到后从这里消失，成为 <see cref="Items"/> 里的用户消息。
    /// </summary>
    public IReadOnlyList<QueuedMessage> Queued => _queue.FindAll(q => q.Text.Length > 0);

    /// <summary>
    /// 将 agy 忙时在内存里记下的待处理消息与已落盘时间线对账：
    /// 一旦对应文本作为新的 <c>USER_INPUT</c> 出现在时间线里（时间戳不早于发送前 5 秒，按先后一对一消费），
    /// 就从排队列表中摘除，避免重复显示或残留幽灵气泡。
    /// </summary>
    public static IReadOnlyList<QueuedMessage> UnmatchedPending(
        IReadOnlyList<QueuedMessage> pending,
        IReadOnlyList<TranscriptItem> items)
    {
        ArgumentNullException.ThrowIfNull(pending);
        ArgumentNullException.ThrowIfNull(items);
        if (pending.Count == 0)
        {
            return [];
        }
        var remaining = new List<QueuedMessage>(pending.Count);
        var searchFrom = 0;
        foreach (var q in pending)
        {
            var expected = q.Text.Trim();
            if (expected.Length == 0)
            {
                continue;
            }
            var cutoff = q.Timestamp is { } sent ? sent - TimeSpan.FromSeconds(5) : (DateTimeOffset?)null;
            var matched = -1;
            for (var i = searchFrom; i < items.Count; i++)
            {
                var item = items[i];
                if (item.Kind != TranscriptItemKind.User)
                {
                    continue;
                }
                if (cutoff is { } min && item.Timestamp is { } at && at < min)
                {
                    continue;
                }
                if (string.Equals(item.Text.Trim(), expected, StringComparison.Ordinal))
                {
                    matched = i;
                    break;
                }
            }
            if (matched >= 0)
            {
                searchFrom = matched + 1;
            }
            else
            {
                remaining.Add(q);
            }
        }
        return remaining;
    }

    /// <summary>本轮（最近一条用户消息起）开始时间。</summary>
    public DateTimeOffset? TurnStartedAt { get; private set; }

    /// <summary>本轮已产生的输出 token（同一条流式消息按最大值计）。</summary>
    public long TurnOutputTokens => _turnOutput.Values.Sum();

    public void Reset()
    {
        _items.Clear();
        _toolIndexById.Clear();
        _agyPendingTools.Clear();
        _turnOutput.Clear();
        _queue.Clear();
        _orphanResults.Clear();
        TurnStartedAt = null;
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
        if (string.IsNullOrWhiteSpace(line))
        {
            return;
        }
        try
        {
            using var doc = JsonDocument.Parse(line);
            if (doc.RootElement.ValueKind != JsonValueKind.Object)
            {
                return;
            }
            if (Tool == SessionTool.Claude)
            {
                FeedClaude(doc.RootElement);
            }
            else
            {
                FeedAgy(doc.RootElement);
            }
        }
        catch (JsonException)
        {
            // 半截或坏行跳过。
        }
    }

    // ---------- Claude Code ----------

    private void FeedClaude(JsonElement o)
    {
        switch (HookParser.Str(o, "type"))
        {
            case "queue-operation":
                FeedClaudeQueue(o);
                return;
            case "attachment":
                FeedClaudeQueuedCommand(o);
                return;
        }
        if (!o.TryGetProperty("message", out var msg) || msg.ValueKind != JsonValueKind.Object ||
            IsTrue(o, "isMeta") || IsTrue(o, "isSidechain") ||
            // /compact 或自动压缩后写给 AI 的摘要，不是用户说的话
            IsTrue(o, "isCompactSummary"))
        {
            return;
        }
        var ts = Time(o, "timestamp");
        switch (HookParser.Str(o, "type"))
        {
            case "user":
                FeedClaudeUser(o, msg, ts);
                break;
            case "assistant":
                TrackOutput(HookParser.Str(msg, "id"), msg.TryGetProperty("usage", out var usage) ? usage : default);
                if (!msg.TryGetProperty("content", out var blocks) || blocks.ValueKind != JsonValueKind.Array)
                {
                    break;
                }
                foreach (var b in blocks.EnumerateArray())
                {
                    switch (HookParser.Str(b, "type"))
                    {
                        case "text":
                            var text = HookParser.NonEmpty(HookParser.Str(b, "text"));
                            if (text is not null)
                            {
                                _items.Add(new TranscriptItem { Kind = TranscriptItemKind.Reply, Text = text, Timestamp = ts });
                            }
                            break;
                        case "tool_use":
                            AddToolOrQuestion(HookParser.Str(b, "name") ?? "工具", HookParser.Str(b, "id"), HookParser.Obj(b, "input"), ts);
                            break;
                    }
                }
                break;
        }
    }

    /// <summary>
    /// 排队进出：enqueue / remove 带正文，dequeue 不带（取最早一条）。
    /// 后台任务通知也走这个队列，占位但不显示，免得 dequeue 时对错号。
    /// </summary>
    private void FeedClaudeQueue(JsonElement o)
    {
        var text = VisibleText(HookParser.Str(o, "content")) ?? "";
        switch (HookParser.Str(o, "operation"))
        {
            case "enqueue":
                _queue.Add(new QueuedMessage(text, Time(o, "timestamp")));
                break;
            case "dequeue" when _queue.Count > 0:
                _queue.RemoveAt(0);
                break;
            case "remove" when _queue.FindIndex(q => q.Text == text) is var index and >= 0:
                _queue.RemoveAt(index);
                break;
            case "popAll":
                _queue.Clear();
                break;
        }
    }

    /// <summary>排队消息在一轮中途被 AI 读到：补成用户消息，但不算新的一轮。</summary>
    private void FeedClaudeQueuedCommand(JsonElement o)
    {
        if (IsTrue(o, "isSidechain") || HookParser.Obj(o, "attachment") is not { } a ||
            HookParser.Str(a, "type") != "queued_command" || HookParser.Str(a, "commandMode") != "prompt" ||
            (HookParser.Obj(a, "origin") is { } origin && HookParser.Str(origin, "kind") != "human") ||
            !a.TryGetProperty("prompt", out var prompt) || VisibleText(ContentText(prompt)) is not { } text)
        {
            return;
        }
        _items.Add(new TranscriptItem { Kind = TranscriptItemKind.User, Text = text, Timestamp = Time(o, "timestamp") });
    }

    /// <summary>用户实际打的话：去掉粘贴包裹标签；空白或系统标签开头的返回 null。</summary>
    private static string? VisibleText(string? raw) =>
        HookParser.NonEmpty(StripPastedContent(raw ?? "")) is { } text && !StartsWithSystemTag(text) ? text : null;

    private static string? ContentText(JsonElement content) => content.ValueKind switch
    {
        JsonValueKind.String => content.GetString(),
        JsonValueKind.Array => string.Join("\n", content.EnumerateArray()
            .Where(b => HookParser.Str(b, "type") == "text")
            .Select(b => HookParser.Str(b, "text"))
            .OfType<string>()),
        _ => null,
    };

    private void FeedClaudeUser(JsonElement o, JsonElement msg, DateTimeOffset? ts)
    {
        if (!msg.TryGetProperty("content", out var content))
        {
            return;
        }
        if (content.ValueKind == JsonValueKind.Array && content.EnumerateArray().Any(b => HookParser.Str(b, "type") == "tool_result"))
        {
            foreach (var b in content.EnumerateArray().Where(b => HookParser.Str(b, "type") == "tool_result"))
            {
                var id = HookParser.Str(b, "tool_use_id");
                var failed = b.TryGetProperty("is_error", out var e) && e.ValueKind == JsonValueKind.True;
                SetToolStatus(id, failed ? ToolCallStatus.Failed : ToolCallStatus.Ok, null, ResultText(b), failed);
            }
            return;
        }

        var origin = HookParser.Obj(o, "origin") is { } oo ? HookParser.Str(oo, "kind")
            : HookParser.Obj(msg, "origin") is { } mo ? HookParser.Str(mo, "kind") : null;
        if (origin is not null && origin != "human")
        {
            return;
        }

        if (VisibleText(ContentText(content)) is { } text)
        {
            AddUser(text, ts);
        }
    }

    // ---------- agy ----------

    private void FeedAgy(JsonElement o)
    {
        var ts = Time(o, "created_at") ?? Time(o, "timestamp");
        var type = HookParser.Str(o, "type");
        switch (type)
        {
            case "USER_INPUT":
                ResolveLeftoverAgyTools();
                var request = HookParser.NonEmpty(AgyRequest(HookParser.Str(o, "content") ?? ""));
                if (request is not null)
                {
                    AddUser(request, ts);
                }
                break;
            case "PLANNER_RESPONSE":
                // 进入新一轮规划回复时，之前未收到显式 GENERIC 回执的工具调用均已结束
                ResolveLeftoverAgyTools();
                TrackOutput(o.TryGetProperty("step_index", out var step) ? $"step_{step.GetRawText()}" : null, o);
                var reply = HookParser.Str(o, "content");
                if (reply is not null)
                {
                    _items.Add(new TranscriptItem { Kind = TranscriptItemKind.Reply, Text = reply, Timestamp = ts });
                }
                if (o.TryGetProperty("tool_calls", out var calls) && calls.ValueKind == JsonValueKind.Array)
                {
                    foreach (var call in calls.EnumerateArray())
                    {
                        var args = HookParser.Obj(call, "args") ?? HookParser.Obj(call, "arguments") ?? HookParser.Obj(call, "input");
                        AddToolOrQuestion(HookParser.Str(call, "name") ?? "工具", HookParser.Str(call, "id"), args, ts);
                        _agyPendingTools.Enqueue(_items.Count - 1);
                    }
                }
                break;
            case "GENERIC":
                CompleteOneAgyTool(o);
                break;
            default:
                // agy 部分工具记录不走 GENERIC，只要带完成/错误状态同样回填
                if (type is not ("CHECKPOINT" or "EPHEMERAL_MESSAGE") && HookParser.Str(o, "status") is not null)
                {
                    CompleteOneAgyTool(o);
                }
                break;
        }
    }

    private void CompleteOneAgyTool(JsonElement o)
    {
        var status = HookParser.Str(o, "status")?.ToUpperInvariant();
        if (status is "RUNNING" or "PENDING" or null || !_agyPendingTools.TryDequeue(out var index))
        {
            return;
        }
        var isError = status is "ERROR" or "FAILED" or "CANCELLED";
        Resolve(index, isError ? ToolCallStatus.Failed : ToolCallStatus.Ok, status,
            HookParser.Str(o, "content") ?? (o.TryGetProperty("content", out var c) ? c.GetRawText() : null), isError);
    }

    private void ResolveLeftoverAgyTools()
    {
        while (_agyPendingTools.TryDequeue(out var index))
        {
            if (index >= 0 && index < _items.Count && _items[index].Kind == TranscriptItemKind.Tool && _items[index].ToolStatus == ToolCallStatus.Pending)
            {
                Resolve(index, ToolCallStatus.Ok, null, null, false);
            }
        }
    }

    // ---------- 公共 ----------

    /// <summary>海印询问卡片投递的回答以这句开头（见 <see cref="AgentQuestionFormatter"/>）。</summary>
    internal const string AnswerPrefix = "回答上述询问：";

    private void AddUser(string text, DateTimeOffset? ts)
    {
        // Claude 在用户按 Esc 中断时写的系统标记，不是用户说的话。
        if (text.StartsWith("[Request interrupted by user", StringComparison.Ordinal))
        {
            return;
        }
        // 方案 B：询问先在终端被取消，紧接着投递的回答回填到那张卡片上。
        if (text.StartsWith(AnswerPrefix, StringComparison.Ordinal) &&
            _items.FindLastIndex(i => i.Kind == TranscriptItemKind.Question) is var qi and >= 0 &&
            _items[qi].Question is { IsResolved: true, AnswerSummary: AgentQuestionParser.CanceledSummary } canceled)
        {
            _items[qi] = _items[qi] with { Question = canceled with { AnswerSummary = "已在海印作答：" + SummarizeAnswer(text) } };
        }
        _items.Add(new TranscriptItem { Kind = TranscriptItemKind.User, Text = text, Timestamp = ts });
        _turnOutput.Clear();
        TurnStartedAt = ts;
    }

    /// <summary>询问工具单独成一条 Question，不混进普通工具。</summary>
    private void AddToolOrQuestion(string name, string? callId, JsonElement? input, DateTimeOffset? ts)
    {
        var question = AgentQuestionParser.Parse(name, callId, input);
        _items.Add(question is not null
            ? new TranscriptItem
            {
                Kind = TranscriptItemKind.Question,
                Text = question.Questions[0].Question,
                ToolName = name,
                ToolCallId = callId,
                Timestamp = ts,
                Question = question,
            }
            : new TranscriptItem
            {
                Kind = TranscriptItemKind.Tool,
                Text = ToolSummary.Summarize(name, input),
                Detail = ToolSummary.Details(input),
                Note = ToolSummary.Note(input),
                Target = ToolSummary.Target(input),
                ToolName = name,
                ToolCallId = callId,
                Timestamp = ts,
            });
        if (callId is not null)
        {
            _toolIndexById[callId] = _items.Count - 1;
        }
    }

    private void SetToolStatus(string? callId, ToolCallStatus status, string? resultStatus, string? content, bool isError)
    {
        if (callId is null)
        {
            return;
        }
        if (_toolIndexById.TryGetValue(callId, out var index))
        {
            Resolve(index, status, resultStatus, content, isError);
        }
        else
        {
            _orphanResults[callId] = new OrphanToolResult(status, content is { Length: > 4000 } ? content[..4000] : content, isError);
        }
    }

    private readonly Dictionary<string, OrphanToolResult> _orphanResults = new(StringComparer.Ordinal);

    /// <summary>只见到结果、没见到调用的工具（调用在文件更早的位置，还没读到）。</summary>
    public IReadOnlyDictionary<string, OrphanToolResult> OrphanResults => _orphanResults;

    /// <summary>用后面各页见过的结果回填本页的工具状态：结果可能隔好几页（一张截图就能超过一页）。</summary>
    public void ResolveFrom(IReadOnlyDictionary<string, OrphanToolResult> results)
    {
        ArgumentNullException.ThrowIfNull(results);
        foreach (var (id, index) in _toolIndexById)
        {
            if (results.TryGetValue(id, out var r))
            {
                Resolve(index, r.Status, null, r.Content, r.IsError);
            }
        }
    }

    /// <summary>回填工具状态；询问则标为已答并写结果摘要。</summary>
    private void Resolve(int index, ToolCallStatus status, string? resultStatus, string? content, bool isError)
    {
        var item = _items[index];
        _items[index] = item.Question is { } q
            ? item with
            {
                ToolStatus = status,
                Question = q with { IsResolved = true, AnswerSummary = AgentQuestionParser.SummarizeResult(resultStatus, content, isError) },
            }
            : item with { ToolStatus = status };
    }

    private void TrackOutput(string? key, JsonElement usage)
    {
        if (usage.ValueKind != JsonValueKind.Object || !usage.TryGetProperty("output_tokens", out var v) ||
            v.ValueKind != JsonValueKind.Number || !v.TryGetInt64(out var tokens) || tokens <= 0)
        {
            return;
        }
        key ??= $"_anon_{++_anonOutput}";
        _turnOutput[key] = Math.Max(_turnOutput.GetValueOrDefault(key), tokens);
    }

    /// <summary>tool_result 的正文：字符串或 [{type:text,text}] 数组。</summary>
    private static string? ResultText(JsonElement block)
    {
        if (!block.TryGetProperty("content", out var c))
        {
            return null;
        }
        return c.ValueKind switch
        {
            JsonValueKind.String => c.GetString(),
            JsonValueKind.Array => string.Join("\n", c.EnumerateArray().Select(e => HookParser.Str(e, "text")).OfType<string>()),
            _ => c.GetRawText(),
        };
    }

    /// <summary>把格式化的回答压成一行：只留每题的「选择 / 补充」内容。</summary>
    internal static string SummarizeAnswer(string text)
    {
        var parts = text[AnswerPrefix.Length..]
            .Split('\n', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries)
            .Where(l => l.StartsWith("- ", StringComparison.Ordinal))
            .Select(l => l[2..].Replace("**", "", StringComparison.Ordinal))
            .ToList();
        var flat = parts.Count > 0 ? string.Join("；", parts) : text[AnswerPrefix.Length..].Trim();
        return flat.Length <= 220 ? flat : string.Concat(flat.AsSpan(0, 220), "…");
    }

    internal static string AgyRequest(string content)
    {
        var start = content.IndexOf("<USER_REQUEST>", StringComparison.Ordinal);
        if (start < 0)
        {
            return content;
        }
        start += "<USER_REQUEST>".Length;
        var end = content.IndexOf("</USER_REQUEST>", start, StringComparison.Ordinal);
        return end < 0 ? content : content[start..end];
    }

    internal static bool StartsWithSystemTag(string text)
    {
        var m = SystemTagRegex().Match(text.TrimStart());
        return m.Success && ClaudeSystemTags.Contains(m.Groups[1].Value);
    }

    /// <summary>去掉 Claude Code 括号粘贴包裹的 <c>&lt;pasted_content …&gt;</c> 标签，保留正文。</summary>
    internal static string StripPastedContent(string text) =>
        text.Contains("pasted_content", StringComparison.Ordinal) ? PastedTagRegex().Replace(text, "") : text;

    private static bool IsTrue(JsonElement o, string name) =>
        o.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.True;

    private static DateTimeOffset? Time(JsonElement o, string name) =>
        DateTimeOffset.TryParse(HookParser.Str(o, name), CultureInfo.InvariantCulture, DateTimeStyles.RoundtripKind, out var t) ? t : null;

    [GeneratedRegex(@"^<([A-Za-z0-9-]+)[\s>/]")]
    private static partial Regex SystemTagRegex();

    [GeneratedRegex(@"\r?\n?</?pasted_content(?:\s[^>\n]*)?>\r?\n?")]
    private static partial Regex PastedTagRegex();
}
