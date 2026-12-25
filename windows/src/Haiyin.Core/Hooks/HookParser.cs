using System.Globalization;
using System.Text.Json;
using Haiyin.Core.Models;

namespace Haiyin.Core.Hooks;

/// <summary>
/// 把 Claude Code（蛇形字段）与 agy（驼峰字段）的 hook stdin JSON 统一成 <see cref="HookStateRecord"/>。
/// 规则与 Mac 端一致：AskUserQuestion / ask_question → waiting，Stop → done，SessionEnd → off。
/// 无效数据或无需改变状态的事件返回 null。
/// </summary>
public static class HookParser
{
    public const int MaxReplyLength = 500;
    public const int MaxPromptLength = 200;
    public const int MaxDetailLength = 200;

    public static HookStateRecord? Parse(SessionTool tool, ReadOnlySpan<byte> data, string? paneId, DateTimeOffset now)
    {
        if (data.IsEmpty)
        {
            return null;
        }
        try
        {
            using var doc = JsonDocument.Parse(data.ToArray());
            if (doc.RootElement.ValueKind != JsonValueKind.Object)
            {
                return null;
            }
            var pane = NonEmpty(paneId);
            return tool == SessionTool.Claude
                ? ParseClaude(doc.RootElement, pane, now)
                : ParseAgy(doc.RootElement, pane, now);
        }
        catch (JsonException)
        {
            return null;
        }
    }

    private static HookStateRecord? ParseClaude(JsonElement o, string? paneId, DateTimeOffset now)
    {
        var evt = Str(o, "hook_event_name");
        var sessionId = Str(o, "session_id");
        if (evt is null || sessionId is null)
        {
            return null;
        }
        var toolName = Str(o, "tool_name");
        var toolInput = Obj(o, "tool_input");
        var toolDetail = toolName is null ? null : ToolSummary.Summarize(toolName, toolInput);

        HookState state;
        string? detail = null, waiting = null, error = null, reply = null, prompt = null, source = null;
        switch (evt)
        {
            case "SessionStart":
                state = HookState.Idle;
                source = Str(o, "source");
                detail = source;
                break;
            case "UserPromptSubmit":
                state = HookState.Working;
                prompt = Truncate(Str(o, "prompt"), MaxPromptLength);
                detail = prompt;
                break;
            case "PreToolUse" when toolName == "AskUserQuestion":
                state = HookState.Waiting;
                waiting = Truncate(FirstQuestion(toolInput) ?? "等待回答询问", MaxDetailLength);
                detail = waiting;
                break;
            case "PreToolUse":
            case "PostToolUse":
                state = HookState.Working;
                detail = Truncate(toolDetail, MaxDetailLength);
                break;
            case "PermissionRequest":
                state = HookState.Waiting;
                waiting = Truncate(toolDetail ?? Str(o, "message") ?? toolName ?? "等待批准", MaxDetailLength);
                detail = waiting;
                break;
            case "Notification":
                if (!IsPermissionNotification(o))
                {
                    return null;
                }
                state = HookState.Waiting;
                waiting = Truncate(Str(o, "message") ?? Str(o, "title") ?? Str(o, "notification_type") ?? "等待批准", MaxDetailLength);
                detail = waiting;
                break;
            case "Stop":
                state = HookState.Done;
                reply = Truncate(Str(o, "last_assistant_message"), MaxReplyLength);
                break;
            case "StopFailure":
                state = HookState.Error;
                error = Truncate(ErrorText(o) ?? "会话停止异常", MaxDetailLength);
                detail = error;
                break;
            case "SessionEnd":
                state = HookState.Off;
                detail = Truncate(Str(o, "reason"), MaxDetailLength);
                break;
            default:
                return null;
        }

        return Build("claude", sessionId, Str(o, "transcript_path"), Str(o, "cwd"), paneId, evt, state,
            detail, waiting, error, reply, prompt, source, now);
    }

    private static HookStateRecord? ParseAgy(JsonElement o, string? paneId, DateTimeOffset now)
    {
        var evt = Str(o, "hookEventName");
        var sessionId = Str(o, "conversationId");
        if (evt is null || sessionId is null)
        {
            return null;
        }
        var cwd = Str(o, "cwd");
        if (cwd is null && o.TryGetProperty("workspacePaths", out var ws) && ws.ValueKind == JsonValueKind.Array)
        {
            cwd = ws.EnumerateArray().Select(e => e.ValueKind == JsonValueKind.String ? NonEmpty(e.GetString()) : null).FirstOrDefault(s => s is not null);
        }
        var lastPrompt = Truncate(Str(o, "lastUserInput"), MaxPromptLength);
        var toolCall = Obj(o, "toolCall");
        string? toolName = null;
        JsonElement? toolArgs = null;
        if (toolCall is { } tc)
        {
            toolName = Str(tc, "name");
            toolArgs = Obj(tc, "args");
        }
        var toolDetail = toolName is null ? null : ToolSummary.Summarize(toolName, toolArgs);

        HookState state;
        string? detail = null, waiting = null, error = null, reply = null, source = null;
        switch (evt)
        {
            case "SessionStart":
                state = HookState.Idle;
                source = Str(o, "source");
                break;
            case "PreInvocation":
            case "PostInvocation":
                state = HookState.Working;
                detail = Truncate(toolDetail ?? lastPrompt, MaxDetailLength);
                break;
            case "PreToolUse" when toolName == "ask_question":
                state = HookState.Waiting;
                waiting = Truncate(FirstQuestion(toolArgs) ?? "等待回答询问", MaxDetailLength);
                detail = waiting;
                break;
            case "PreToolUse":
            case "PostToolUse":
                state = HookState.Working;
                detail = Truncate(toolDetail, MaxDetailLength);
                break;
            case "Stop":
                var reason = Str(o, "terminationReason")?.ToUpperInvariant();
                var err = ErrorText(o);
                if (reason == "ERROR" || err is not null)
                {
                    state = HookState.Error;
                    error = Truncate(err ?? "执行出错", MaxDetailLength);
                    detail = error;
                }
                else if (reason == "USER_CANCELED")
                {
                    state = HookState.Idle;
                    detail = "已取消";
                }
                else
                {
                    state = HookState.Done;
                    reply = Truncate(Str(o, "lastAssistantMessage") ?? Str(o, "last_assistant_message"), MaxReplyLength);
                }
                break;
            default:
                return null;
        }

        return Build("agy", sessionId, Str(o, "transcriptPath"), cwd, paneId, evt, state,
            detail, waiting, error, reply, evt == "SessionStart" ? null : lastPrompt, source, now);
    }

    private static HookStateRecord Build(string tool, string sessionId, string? transcript, string? cwd, string? paneId,
        string evt, HookState state, string? detail, string? waiting, string? error, string? reply, string? prompt,
        string? source, DateTimeOffset now)
    {
        var epoch = now.ToUnixTimeMilliseconds() / 1000.0;
        return new HookStateRecord
        {
            Tool = tool,
            SessionId = sessionId,
            TranscriptPath = transcript,
            Cwd = cwd,
            PaneId = paneId,
            Event = evt,
            State = state,
            Detail = detail,
            WaitingDetail = waiting,
            ErrorDetail = error,
            LastReply = reply,
            LastPrompt = prompt,
            SessionSource = source,
            StartedAtEpoch = evt == "SessionStart" ? epoch : null,
            UpdatedAt = now.ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ss.fffZ", CultureInfo.InvariantCulture),
            UpdatedAtEpoch = epoch,
        };
    }

    /// <summary>Claude 的 Notification 只有「等批准 / 确认」类才算 waiting，避免把 idle_prompt 误判。</summary>
    private static bool IsPermissionNotification(JsonElement o)
    {
        var type = Str(o, "notification_type") ?? Str(o, "type");
        if (type is not null)
        {
            var low = type.ToLowerInvariant();
            return low is "permission_prompt" or "elicitation_dialog" ||
                   low.Contains("permission", StringComparison.Ordinal) ||
                   low.Contains("approv", StringComparison.Ordinal);
        }
        var text = $"{Str(o, "title")} {Str(o, "message")}".ToLowerInvariant();
        return text.Contains("permission", StringComparison.Ordinal) || text.Contains("approv", StringComparison.Ordinal) ||
               text.Contains("批准", StringComparison.Ordinal) || text.Contains("允许", StringComparison.Ordinal);
    }

    /// <summary>从 AskUserQuestion / ask_question 参数里取第一个问题（压平换行）。</summary>
    internal static string? FirstQuestion(JsonElement? args)
    {
        if (args is not { } a || a.ValueKind != JsonValueKind.Object || !a.TryGetProperty("questions", out var questions))
        {
            return null;
        }
        if (questions.ValueKind == JsonValueKind.String)
        {
            try
            {
                using var inner = JsonDocument.Parse(questions.GetString() ?? "");
                return FirstQuestionOf(inner.RootElement);
            }
            catch (JsonException)
            {
                return null;
            }
        }
        return FirstQuestionOf(questions);
    }

    private static string? FirstQuestionOf(JsonElement list)
    {
        if (list.ValueKind != JsonValueKind.Array)
        {
            return null;
        }
        foreach (var entry in list.EnumerateArray())
        {
            var candidate = entry.ValueKind switch
            {
                JsonValueKind.Object => Str(entry, "question") ?? Str(entry, "title") ?? Str(entry, "header"),
                JsonValueKind.String => NonEmpty(entry.GetString()),
                _ => null,
            };
            var flat = NonEmpty(candidate?.Replace("\r\n", " ", StringComparison.Ordinal).Replace('\n', ' ').Replace('\r', ' '));
            if (flat is not null)
            {
                return flat;
            }
        }
        return null;
    }

    private static string? ErrorText(JsonElement o)
    {
        foreach (var key in new[] { "error_message", "error", "message", "reason", "stop_reason" })
        {
            if (!o.TryGetProperty(key, out var v))
            {
                continue;
            }
            if (v.ValueKind == JsonValueKind.String && NonEmpty(v.GetString()) is { } s)
            {
                return s;
            }
            if (v.ValueKind == JsonValueKind.Object)
            {
                var inner = Str(v, "message") ?? Str(v, "error") ?? Str(v, "detail") ?? Str(v, "code");
                if (inner is not null)
                {
                    return inner;
                }
            }
        }
        return null;
    }

    internal static string? Str(JsonElement o, string name) =>
        o.ValueKind == JsonValueKind.Object && o.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.String
            ? NonEmpty(v.GetString())
            : null;

    /// <summary>取对象字段；字段是 JSON 字符串形式的对象时也解开。</summary>
    internal static JsonElement? Obj(JsonElement o, string name)
    {
        if (o.ValueKind != JsonValueKind.Object || !o.TryGetProperty(name, out var v))
        {
            return null;
        }
        if (v.ValueKind == JsonValueKind.Object)
        {
            return v;
        }
        if (v.ValueKind == JsonValueKind.String)
        {
            try
            {
                using var doc = JsonDocument.Parse(v.GetString() ?? "");
                return doc.RootElement.ValueKind == JsonValueKind.Object ? doc.RootElement.Clone() : null;
            }
            catch (JsonException)
            {
                return null;
            }
        }
        return null;
    }

    internal static string? NonEmpty(string? s) => string.IsNullOrWhiteSpace(s) ? null : s.Trim();

    internal static string? Truncate(string? s, int max)
    {
        var clean = NonEmpty(s);
        if (clean is null || max <= 0)
        {
            return null;
        }
        return clean.Length <= max ? clean : string.Concat(clean.AsSpan(0, max), "…");
    }
}

/// <summary>工具调用一句话摘要（如「Bash：dotnet test」「Edit：src/a.cs」）。</summary>
public static class ToolSummary
{
    private static readonly (string Key, string Label)[] DetailKeys =
    [
        ("command", "命令"), ("CommandLine", "命令"), ("file_path", "文件"), ("filePath", "文件"), ("path", "路径"), ("Path", "文件"),
        ("AbsolutePath", "文件"), ("TargetFile", "文件"), ("DirectoryPath", "目录"), ("pattern", "匹配"), ("Query", "搜索"),
        ("query", "搜索"), ("url", "网址"), ("Url", "网址"), ("description", "说明"),
    ];

    /// <summary>展开时显示的完整参数（不截断，每项一行）。</summary>
    public static string? Details(JsonElement? input)
    {
        if (input is not { ValueKind: JsonValueKind.Object } i)
        {
            return null;
        }
        var lines = DetailKeys
            .Select(k => (k.Label, Value: HookParser.Str(i, k.Key)))
            .Where(p => p.Value is not null)
            .Select(p => $"{p.Label}：{p.Value}")
            .Distinct()
            .ToList();
        return lines.Count == 0 ? null : string.Join("\n", lines);
    }

    /// <summary>AI 写的一句说明（Claude 的 description、agy 的 toolSummary / Description）。</summary>
    public static string? Note(JsonElement? input) => First(input, "description", "toolSummary", "Description");

    /// <summary>工具的主要对象：命令、文件路径、搜索词或网址。</summary>
    public static string? Target(JsonElement? input) => First(input,
        "command", "CommandLine", "pattern", "Query", "query", "file_path", "filePath", "notebook_path", "path", "Path", "AbsolutePath",
        "TargetFile", "DirectoryPath", "url", "Url");

    private static string? First(JsonElement? input, params string[] keys) => input is { ValueKind: JsonValueKind.Object } i
        ? keys.Select(k => HookParser.NonEmpty(HookParser.Str(i, k))).FirstOrDefault(v => v is not null)
        : null;

    public static string Summarize(string toolName, JsonElement? input)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(toolName);
        string? arg = null;
        if (input is { ValueKind: JsonValueKind.Object } i)
        {
            foreach (var key in new[] { "command", "file_path", "path", "filePath", "pattern", "url", "query", "description", "prompt", "Path", "AbsolutePath", "CommandLine", "Query", "Url" })
            {
                arg = HookParser.Str(i, key);
                if (arg is not null)
                {
                    break;
                }
            }
        }
        if (arg is null)
        {
            return toolName;
        }
        var flat = arg.Replace("\r\n", " ", StringComparison.Ordinal).Replace('\n', ' ');
        return $"{toolName}：{HookParser.Truncate(flat, 120)}";
    }
}
