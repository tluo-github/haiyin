using System.Globalization;
using System.Text.Json;
using System.Text.RegularExpressions;
using Haiyin.Core.Hooks;
using Haiyin.Core.Models;

namespace Haiyin.Core.Transcripts;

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

    public SessionTool Tool { get; } = tool;

    public IReadOnlyList<TranscriptItem> Items => _items;

    public void Reset()
    {
        _items.Clear();
        _toolIndexById.Clear();
        _agyPendingTools.Clear();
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
        if (!o.TryGetProperty("message", out var msg) || msg.ValueKind != JsonValueKind.Object ||
            IsTrue(o, "isMeta") || IsTrue(o, "isSidechain"))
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
                            AddTool(HookParser.Str(b, "name") ?? "工具", HookParser.Str(b, "id"), HookParser.Obj(b, "input"), ts);
                            break;
                    }
                }
                break;
        }
    }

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
                SetToolStatus(id, failed ? ToolCallStatus.Failed : ToolCallStatus.Ok);
            }
            return;
        }

        var origin = HookParser.Obj(o, "origin") is { } oo ? HookParser.Str(oo, "kind")
            : HookParser.Obj(msg, "origin") is { } mo ? HookParser.Str(mo, "kind") : null;
        if (origin is not null && origin != "human")
        {
            return;
        }

        var text = content.ValueKind switch
        {
            JsonValueKind.String => content.GetString(),
            JsonValueKind.Array => string.Join("\n", content.EnumerateArray()
                .Where(b => HookParser.Str(b, "type") == "text")
                .Select(b => HookParser.Str(b, "text"))
                .OfType<string>()),
            _ => null,
        };
        text = HookParser.NonEmpty(StripPastedContent(text ?? ""));
        if (text is null || StartsWithSystemTag(text))
        {
            return;
        }
        _items.Add(new TranscriptItem { Kind = TranscriptItemKind.User, Text = text, Timestamp = ts });
    }

    // ---------- agy ----------

    private void FeedAgy(JsonElement o)
    {
        var ts = Time(o, "created_at") ?? Time(o, "timestamp");
        switch (HookParser.Str(o, "type"))
        {
            case "USER_INPUT":
                var request = HookParser.NonEmpty(AgyRequest(HookParser.Str(o, "content") ?? ""));
                if (request is not null)
                {
                    _items.Add(new TranscriptItem { Kind = TranscriptItemKind.User, Text = request, Timestamp = ts });
                }
                break;
            case "PLANNER_RESPONSE":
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
                        AddTool(HookParser.Str(call, "name") ?? "工具", HookParser.Str(call, "id"), args, ts);
                        _agyPendingTools.Enqueue(_items.Count - 1);
                    }
                }
                break;
            case "GENERIC":
                var status = HookParser.Str(o, "status")?.ToUpperInvariant();
                if (status is "RUNNING" or "PENDING" || !_agyPendingTools.TryDequeue(out var index))
                {
                    break;
                }
                _items[index] = _items[index] with { ToolStatus = status == "ERROR" ? ToolCallStatus.Failed : ToolCallStatus.Ok };
                break;
        }
    }

    // ---------- 公共 ----------

    private void AddTool(string name, string? callId, JsonElement? input, DateTimeOffset? ts)
    {
        _items.Add(new TranscriptItem
        {
            Kind = TranscriptItemKind.Tool,
            Text = ToolSummary.Summarize(name, input),
            ToolName = name,
            ToolCallId = callId,
            Timestamp = ts,
        });
        if (callId is not null)
        {
            _toolIndexById[callId] = _items.Count - 1;
        }
    }

    private void SetToolStatus(string? callId, ToolCallStatus status)
    {
        if (callId is not null && _toolIndexById.TryGetValue(callId, out var index))
        {
            _items[index] = _items[index] with { ToolStatus = status };
        }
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
