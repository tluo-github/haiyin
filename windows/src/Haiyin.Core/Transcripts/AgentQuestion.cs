using System.Text;
using System.Text.Json;
using Haiyin.Core.Hooks;

namespace Haiyin.Core.Transcripts;

/// <summary>询问里的一道题。</summary>
public sealed record AgentQuestionItem(
    string Question,
    IReadOnlyList<string> Options,
    bool IsMultiSelect,
    int? RecommendedIndex,
    IReadOnlyList<string?> OptionDescriptions)
{
    public string? DescriptionAt(int index) =>
        index >= 0 && index < OptionDescriptions.Count ? OptionDescriptions[index] : null;
}

/// <summary>一次 <c>AskUserQuestion</c>（Claude）/ <c>ask_question</c>（agy）询问；拿到结果后 <see cref="IsResolved"/> 为 true。</summary>
public sealed record AgentQuestionPrompt(
    string ToolName,
    string? CallId,
    IReadOnlyList<AgentQuestionItem> Questions,
    bool IsResolved,
    string? AnswerSummary);

/// <summary>询问解析（对齐 Mac 端 T211）：题目、选项（剥离 <c>(Recommended)</c> 标推荐）、单选 / 多选、结果摘要。</summary>
public static class AgentQuestionParser
{
    private static readonly string[] RecommendedPrefixes = ["(recommended)", "（recommended）"];
    private static readonly string[] CanceledStatuses = ["CANCELED", "CANCELLED", "SKIPPED", "REJECTED", "ABORTED"];
    private static readonly string[] CanceledMarkers =
    [
        "cancel", "declined", "dismissed", "skipped", "user rejected", "interrupted", "aborted",
        "didn't answer", "did not answer", "no answer", "doesn't want to proceed", "取消", "跳过",
    ];

    private static readonly string[] AnswerValueKeys = ["answer", "answers", "selected", "response", "value"];
    private static readonly string[] AnswerListKeys = ["answers", "responses", "results"];
    private static readonly string[] SingleAnswerKeys = ["answer", "selected", "response"];

    public const string CanceledSummary = "已在终端取消或跳过";

    public static bool IsQuestionToolName(string? name) =>
        name?.Trim() is "ask_question" or "AskUserQuestion";

    public static (string Text, bool IsRecommended) StripRecommendedPrefix(string raw)
    {
        var trimmed = (raw ?? "").Trim();
        foreach (var prefix in RecommendedPrefixes)
        {
            if (trimmed.StartsWith(prefix, StringComparison.OrdinalIgnoreCase))
            {
                var rest = trimmed[prefix.Length..].Trim();
                return (rest.Length == 0 ? trimmed : rest, true);
            }
        }
        return (trimmed, false);
    }

    /// <summary>不是询问工具或没有有效题目时返回 null。参数可以是对象，也可以是 JSON 字符串。</summary>
    public static AgentQuestionPrompt? Parse(string toolName, string? callId, JsonElement? args)
    {
        if (!IsQuestionToolName(toolName) || args is not { ValueKind: JsonValueKind.Object } a)
        {
            return null;
        }
        var questions = ArrayOf(a, "questions");
        if (questions is null)
        {
            return null;
        }

        var items = new List<AgentQuestionItem>();
        foreach (var q in questions.Value.EnumerateArray())
        {
            if (q.ValueKind != JsonValueKind.Object)
            {
                continue;
            }
            var text = HookParser.Str(q, "question") ?? HookParser.Str(q, "title") ?? HookParser.Str(q, "header");
            if (text is null)
            {
                continue;
            }
            var multi = Bool(q, "is_multi_select") ?? Bool(q, "multiSelect") ?? Bool(q, "isMultiSelect") ?? false;
            var options = new List<string>();
            var descriptions = new List<string?>();
            int? recommended = null;
            if (ArrayOf(q, "options") is { } rawOptions)
            {
                foreach (var opt in rawOptions.EnumerateArray())
                {
                    string? label = null, description = null;
                    if (opt.ValueKind == JsonValueKind.String)
                    {
                        label = opt.GetString();
                    }
                    else if (opt.ValueKind == JsonValueKind.Object)
                    {
                        label = HookParser.Str(opt, "label") ?? HookParser.Str(opt, "text") ?? HookParser.Str(opt, "title");
                        description = HookParser.Str(opt, "description");
                    }
                    if (label is null)
                    {
                        continue;
                    }
                    var (clean, isRecommended) = StripRecommendedPrefix(label);
                    if (clean.Length == 0)
                    {
                        continue;
                    }
                    if (isRecommended && recommended is null)
                    {
                        recommended = options.Count;
                    }
                    options.Add(clean);
                    descriptions.Add(description);
                }
            }
            items.Add(new AgentQuestionItem(text, options, multi, recommended,
                descriptions.Any(d => d is not null) ? descriptions : []));
        }
        return items.Count == 0
            ? null
            : new AgentQuestionPrompt(toolName.Trim(), string.IsNullOrEmpty(callId) ? null : callId, items, false, null);
    }

    /// <summary>从 agy GENERIC 或 Claude tool_result 提取简洁结果；取消 / 跳过返回固定说明。</summary>
    public static string SummarizeResult(string? status, string? content, bool isError)
    {
        var upper = status?.Trim().ToUpperInvariant() ?? "";
        var text = (content ?? "").Trim();
        if (IsCanceledOrSkipped(upper, text, isError))
        {
            return CanceledSummary;
        }
        if (ExtractStructuredAnswers(text) is { } structured)
        {
            return TruncateSingleLine(structured, 220);
        }
        if (text.Length > 0)
        {
            const string claudePrefix = "User has answered your questions:";
            var cleaned = text.StartsWith(claudePrefix, StringComparison.Ordinal) ? text[claudePrefix.Length..].Trim() : text;
            if (cleaned.Length > 0)
            {
                return TruncateSingleLine(cleaned, 220);
            }
        }
        return isError ? CanceledSummary : "已完成作答";
    }

    private static bool IsCanceledOrSkipped(string status, string text, bool isError)
    {
        if (CanceledStatuses.Contains(status))
        {
            return true;
        }
        var low = text.ToLowerInvariant();
        if (CanceledMarkers.Any(m => low.Contains(m, StringComparison.Ordinal)))
        {
            return ExtractStructuredAnswers(text) is null;
        }
        return isError && text.Length == 0;
    }

    private static string? ExtractStructuredAnswers(string raw)
    {
        if (!raw.StartsWith('{'))
        {
            return null;
        }
        try
        {
            using var doc = JsonDocument.Parse(raw);
            var o = doc.RootElement;
            if (o.ValueKind != JsonValueKind.Object)
            {
                return null;
            }
            if (o.TryGetProperty("answers", out var map) && map.ValueKind == JsonValueKind.Object)
            {
                var pairs = map.EnumerateObject()
                    .OrderBy(p => p.Name, StringComparer.Ordinal)
                    .Select(p => (p.Name, Value: AnswerValue(p.Value)))
                    .Where(p => p.Value.Length > 0)
                    .Select(p => $"{p.Name}：{p.Value}")
                    .ToList();
                if (pairs.Count > 0)
                {
                    return string.Join("；", pairs);
                }
            }
            foreach (var key in AnswerListKeys)
            {
                if (!o.TryGetProperty(key, out var arr) || arr.ValueKind != JsonValueKind.Array)
                {
                    continue;
                }
                var parts = new List<string>();
                foreach (var e in arr.EnumerateArray())
                {
                    if (e.ValueKind == JsonValueKind.String && HookParser.NonEmpty(e.GetString()) is { } s)
                    {
                        parts.Add(s);
                    }
                    else if (e.ValueKind == JsonValueKind.Object)
                    {
                        JsonElement v = default;
                        var found = AnswerValueKeys.Any(k => e.TryGetProperty(k, out v));
                        var value = found ? AnswerValue(v) : "";
                        if (value.Length == 0)
                        {
                            continue;
                        }
                        parts.Add(HookParser.Str(e, "question") is { } q ? $"{q}：{value}" : value);
                    }
                }
                if (parts.Count > 0)
                {
                    return string.Join("；", parts);
                }
            }
            foreach (var key in SingleAnswerKeys)
            {
                if (o.TryGetProperty(key, out var v) && AnswerValue(v) is { Length: > 0 } value)
                {
                    return value;
                }
            }
        }
        catch (JsonException)
        {
        }
        return null;
    }

    private static string AnswerValue(JsonElement v) => v.ValueKind switch
    {
        JsonValueKind.String => v.GetString()?.Trim() ?? "",
        JsonValueKind.Array => string.Join("、", v.EnumerateArray()
            .Where(e => e.ValueKind == JsonValueKind.String)
            .Select(e => e.GetString()!.Trim())
            .Where(s => s.Length > 0)),
        _ => "",
    };

    private static JsonElement? ArrayOf(JsonElement o, string name)
    {
        if (!o.TryGetProperty(name, out var v))
        {
            return null;
        }
        if (v.ValueKind == JsonValueKind.Array)
        {
            return v.GetArrayLength() > 0 ? v : null;
        }
        if (v.ValueKind == JsonValueKind.String)
        {
            try
            {
                using var doc = JsonDocument.Parse(v.GetString() ?? "");
                return doc.RootElement.ValueKind == JsonValueKind.Array && doc.RootElement.GetArrayLength() > 0
                    ? doc.RootElement.Clone()
                    : null;
            }
            catch (JsonException)
            {
                return null;
            }
        }
        return null;
    }

    private static bool? Bool(JsonElement o, string name) =>
        o.TryGetProperty(name, out var v) && v.ValueKind is JsonValueKind.True or JsonValueKind.False ? v.GetBoolean() : null;

    private static string TruncateSingleLine(string s, int limit)
    {
        var flat = s.Replace("\r\n", " ", StringComparison.Ordinal).Replace('\n', ' ').Replace('\r', ' ').Trim();
        return flat.Length <= limit ? flat : string.Concat(flat.AsSpan(0, limit), "…");
    }
}

/// <summary>把卡片里的点选与补充说明整理成清晰的 Markdown 回复（纯函数，同 Mac 端）。</summary>
public static class AgentQuestionFormatter
{
    public static string Format(
        AgentQuestionPrompt prompt,
        IReadOnlyDictionary<int, IReadOnlySet<int>> selections,
        IReadOnlyDictionary<int, string> customTexts)
    {
        ArgumentNullException.ThrowIfNull(prompt);
        ArgumentNullException.ThrowIfNull(selections);
        ArgumentNullException.ThrowIfNull(customTexts);
        var sections = new List<string>();
        for (var i = 0; i < prompt.Questions.Count; i++)
        {
            var item = prompt.Questions[i];
            var picked = (selections.TryGetValue(i, out var set) ? set : new HashSet<int>())
                .Where(x => x >= 0 && x < item.Options.Count)
                .Order()
                .Select(x => item.Options[x])
                .ToList();
            var custom = (customTexts.TryGetValue(i, out var c) ? c : "").Trim();
            if (picked.Count == 0 && custom.Length == 0)
            {
                continue;
            }
            var sb = new StringBuilder();
            sb.Append(i + 1).Append(". **").Append(item.Question).Append("**");
            if (picked.Count > 0)
            {
                sb.Append("\n- 选择：").Append(string.Join("；", picked));
            }
            if (custom.Length > 0)
            {
                sb.Append("\n- 补充：").Append(custom);
            }
            sections.Add(sb.ToString());
        }
        return sections.Count == 0 ? "" : "回答上述询问：\n\n" + string.Join("\n\n", sections);
    }
}
