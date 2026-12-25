using System.Globalization;
using System.Text.Json;
using Haiyin.Core.Hooks;
using Haiyin.Core.Models;

namespace Haiyin.Core.Transcripts;

/// <summary>
/// 会话 JSONL 的 token 用量按「本机日期 + 模型」汇总，口径与 Mac 端 / 知量一致：
/// <list type="bullet">
/// <item>Claude：<c>message.usage</c>，按 <c>message.id|requestId</c> 去重（同一条流式消息多行取各项最大值），跳过 <c>&lt;synthetic&gt;</c> 等占位模型；</item>
/// <item>agy：行内 <c>input_tokens / output_tokens / cache_read_tokens</c>，按 <c>step_index</c> 去重，缓存写入记 0。</item>
/// </list>
/// </summary>
public static class TokenUsageParser
{
    public sealed record Result(IReadOnlyList<DailyModelUsage> Daily, string? Cwd);

    /// <summary>
    /// 增量续读的结果：<see cref="Daily"/> 只是这批新行带来的增量（跨批次续写的同一条消息只计差值、不重复计请求数）；
    /// <see cref="Tail"/> 是读到的最后一条带 id 的用量，下次续读时传回来用于去重。
    /// </summary>
    public sealed record IncrementalResult(IReadOnlyList<DailyModelUsage> Daily, string? Cwd, TokenTail? Tail);

    /// <summary>上一批最后一条用量（流式消息可能跨两次读取）。</summary>
    public sealed record TokenTail(string Key, long In, long Out, long CacheRead, long CacheWrite, DateTimeOffset? Ts, string Model);

    internal sealed class Entry
    {
        public long In;
        public long Out;
        public long CacheRead;
        public long CacheWrite;
        /// <summary>推理 token（已含在 <see cref="Out"/> 里），只供单会话概览展示。</summary>
        public long Reasoning;
        public DateTimeOffset? Ts;
        public string Model = "";

        /// <summary>同一条流式消息的多行取各项最大值。</summary>
        public void Merge(Entry other)
        {
            In = Math.Max(In, other.In);
            Out = Math.Max(Out, other.Out);
            CacheRead = Math.Max(CacheRead, other.CacheRead);
            CacheWrite = Math.Max(CacheWrite, other.CacheWrite);
            Reasoning = Math.Max(Reasoning, other.Reasoning);
            Ts ??= other.Ts;
            if (other.Model.Length > 0)
            {
                Model = other.Model;
            }
        }
    }

    public static Result Parse(SessionTool tool, IEnumerable<string> lines, TimeZoneInfo timeZone)
    {
        var r = ParseIncremental(tool, lines, timeZone, null);
        return new Result(r.Daily, r.Cwd);
    }

    /// <summary>
    /// 从上次读到的位置继续解析：同一 <c>message.id|requestId</c>（agy 为 <c>step_index</c>）的多行取各项最大值；
    /// 若第一条又是上一批最后那条消息（<paramref name="previous"/>），只把超出部分算进增量。
    /// </summary>
    public static IncrementalResult ParseIncremental(SessionTool tool, IEnumerable<string> lines, TimeZoneInfo timeZone, TokenTail? previous)
    {
        ArgumentNullException.ThrowIfNull(lines);
        ArgumentNullException.ThrowIfNull(timeZone);
        var entries = new Dictionary<string, Entry>(StringComparer.Ordinal);
        Entry? carried = null;
        if (previous is not null)
        {
            carried = new Entry
            {
                In = previous.In, Out = previous.Out, CacheRead = previous.CacheRead, CacheWrite = previous.CacheWrite,
                Ts = previous.Ts, Model = previous.Model,
            };
            entries[previous.Key] = carried;
        }
        var anon = 0;
        string? cwd = null;
        string? lastKey = previous?.Key;

        foreach (var line in lines)
        {
            if (!line.Contains("tokens", StringComparison.Ordinal) && (cwd is not null || !line.Contains("\"cwd\"", StringComparison.Ordinal)))
            {
                continue;
            }
            try
            {
                using var doc = JsonDocument.Parse(line);
                var o = doc.RootElement;
                if (o.ValueKind != JsonValueKind.Object)
                {
                    continue;
                }
                cwd ??= HookParser.Str(o, "cwd") ?? HookParser.Str(o, "workspace");
                var parsed = ParseLine(tool, o);
                if (parsed is not { } p)
                {
                    continue;
                }
                var key = p.Key ?? $"_anon_{++anon}";
                if (p.Key is not null)
                {
                    lastKey = p.Key;
                }
                if (!entries.TryGetValue(key, out var e))
                {
                    entries[key] = e = new Entry();
                }
                e.Merge(p.Entry);
            }
            catch (JsonException)
            {
            }
        }

        // 增量：上一批的那条只计差值、不计请求数；其余整条计入
        var contributions = new List<(Entry E, long In, long Out, long CacheRead, long CacheWrite, int Requests)>();
        foreach (var (key, e) in entries)
        {
            if (previous is not null && key == previous.Key)
            {
                var d = (e, e.In - previous.In, e.Out - previous.Out, e.CacheRead - previous.CacheRead, e.CacheWrite - previous.CacheWrite, 0);
                if (d.Item2 != 0 || d.Item3 != 0 || d.Item4 != 0 || d.Item5 != 0)
                {
                    contributions.Add(d);
                }
                continue;
            }
            contributions.Add((e, e.In, e.Out, e.CacheRead, e.CacheWrite, 1));
        }

        var daily = contributions
            .Where(c => c.E.Ts is not null)
            .GroupBy(c => (Day: TimeZoneInfo.ConvertTime(c.E.Ts!.Value, timeZone).ToString("yyyy-MM-dd", CultureInfo.InvariantCulture), c.E.Model))
            .Select(g => new DailyModelUsage(g.Key.Day, g.Key.Model,
                g.Sum(c => c.In), g.Sum(c => c.Out), g.Sum(c => c.CacheRead), g.Sum(c => c.CacheWrite), g.Sum(c => c.Requests)))
            .OrderBy(d => d.Day, StringComparer.Ordinal)
            .ThenBy(d => d.Model, StringComparer.Ordinal)
            .ToList();

        TokenTail? tail = previous;
        if (lastKey is not null && entries.TryGetValue(lastKey, out var last))
        {
            tail = new TokenTail(lastKey, last.In, last.Out, last.CacheRead, last.CacheWrite, last.Ts, last.Model);
        }
        return new IncrementalResult(daily, cwd, tail);
    }

    /// <summary>一行里的用量与去重键；没有用量返回 null。</summary>
    internal static (string? Key, Entry Entry)? ParseLine(SessionTool tool, JsonElement o) =>
        tool == SessionTool.Claude ? ParseClaudeLine(o) : ParseAgyLine(o);

    private static (string? Key, Entry Entry)? ParseClaudeLine(JsonElement o)
    {
        if (!o.TryGetProperty("message", out var msg) || msg.ValueKind != JsonValueKind.Object ||
            !msg.TryGetProperty("usage", out var usage) || usage.ValueKind != JsonValueKind.Object)
        {
            return null;
        }
        var model = HookParser.Str(msg, "model") ?? "";
        if (model.StartsWith('<'))
        {
            return null;
        }
        var e = new Entry
        {
            In = Num(usage, "input_tokens"),
            Out = Num(usage, "output_tokens"),
            CacheRead = Num(usage, "cache_read_input_tokens"),
            CacheWrite = Num(usage, "cache_creation_input_tokens"),
            Ts = Time(o, "timestamp"),
            Model = model,
        };
        if (usage.TryGetProperty("output_tokens_details", out var details) && details.ValueKind == JsonValueKind.Object)
        {
            e.Reasoning = Num(details, "thinking_tokens");
        }
        if (e.CacheWrite == 0 && usage.TryGetProperty("cache_creation", out var cc) && cc.ValueKind == JsonValueKind.Object)
        {
            e.CacheWrite = Num(cc, "ephemeral_5m_input_tokens") + Num(cc, "ephemeral_1h_input_tokens");
        }
        if (e.In == 0 && e.Out == 0 && e.CacheRead == 0 && e.CacheWrite == 0)
        {
            return null;
        }
        var id = HookParser.Str(msg, "id");
        var rid = HookParser.Str(o, "requestId");
        var key = id is null ? null : rid is null ? id : $"{id}|{rid}";
        return (key, e);
    }

    private static (string? Key, Entry Entry)? ParseAgyLine(JsonElement o)
    {
        if (!o.TryGetProperty("input_tokens", out _) && !o.TryGetProperty("output_tokens", out _))
        {
            return null;
        }
        var e = new Entry
        {
            In = Num(o, "input_tokens"),
            Out = Num(o, "output_tokens"),
            CacheRead = Num(o, "cache_read_tokens"),
            Ts = Time(o, "created_at") ?? Time(o, "timestamp"),
            Model = HookParser.Str(o, "model") ?? "",
        };
        if (e.In == 0 && e.Out == 0 && e.CacheRead == 0)
        {
            return null;
        }
        var key = o.TryGetProperty("step_index", out var step) && step.ValueKind == JsonValueKind.Number
            ? $"step_{step.GetRawText()}"
            : null;
        return (key, e);
    }

    private static long Num(JsonElement o, string name) =>
        o.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.Number && v.TryGetInt64(out var n) && n > 0 ? n : 0;

    private static DateTimeOffset? Time(JsonElement o, string name) =>
        DateTimeOffset.TryParse(HookParser.Str(o, name), CultureInfo.InvariantCulture, DateTimeStyles.RoundtripKind, out var t) ? t : null;
}
