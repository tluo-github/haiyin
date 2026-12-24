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

    private sealed class Entry
    {
        public long In;
        public long Out;
        public long CacheRead;
        public long CacheWrite;
        public DateTimeOffset? Ts;
        public string Model = "";
    }

    public static Result Parse(SessionTool tool, IEnumerable<string> lines, TimeZoneInfo timeZone)
    {
        ArgumentNullException.ThrowIfNull(lines);
        ArgumentNullException.ThrowIfNull(timeZone);
        var entries = new Dictionary<string, Entry>(StringComparer.Ordinal);
        var anon = 0;
        string? cwd = null;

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
                var parsed = tool == SessionTool.Claude ? ParseClaudeLine(o) : ParseAgyLine(o);
                if (parsed is not { } p)
                {
                    continue;
                }
                var key = p.Key ?? $"_anon_{++anon}";
                if (!entries.TryGetValue(key, out var e))
                {
                    entries[key] = e = new Entry();
                }
                e.In = Math.Max(e.In, p.Entry.In);
                e.Out = Math.Max(e.Out, p.Entry.Out);
                e.CacheRead = Math.Max(e.CacheRead, p.Entry.CacheRead);
                e.CacheWrite = Math.Max(e.CacheWrite, p.Entry.CacheWrite);
                e.Ts ??= p.Entry.Ts;
                if (p.Entry.Model.Length > 0)
                {
                    e.Model = p.Entry.Model;
                }
            }
            catch (JsonException)
            {
            }
        }

        var daily = entries.Values
            .Where(e => e.Ts is not null)
            .GroupBy(e => (Day: TimeZoneInfo.ConvertTime(e.Ts!.Value, timeZone).ToString("yyyy-MM-dd", CultureInfo.InvariantCulture), e.Model))
            .Select(g => new DailyModelUsage(g.Key.Day, g.Key.Model,
                g.Sum(e => e.In), g.Sum(e => e.Out), g.Sum(e => e.CacheRead), g.Sum(e => e.CacheWrite), g.Count()))
            .OrderBy(d => d.Day, StringComparer.Ordinal)
            .ThenBy(d => d.Model, StringComparer.Ordinal)
            .ToList();
        return new Result(daily, cwd);
    }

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
