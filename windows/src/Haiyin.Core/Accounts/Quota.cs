using System.Globalization;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace Haiyin.Core.Accounts;

/// <summary>一条额度：已用百分比、重置时间与窗口长度。</summary>
/// <param name="Group">模型分组（agy 分 Gemini 与 Claude / GPT 两组）；Claude 为空。</param>
public sealed record QuotaWindow(string Group, string Label, double UsedPercent, DateTimeOffset? ResetsAt, TimeSpan? Length)
{
    /// <summary>窗口已经过去的比例（0～1），用来和已用百分比对照；不知道重置时间为 null。</summary>
    public double? Elapsed(DateTimeOffset now) =>
        ResetsAt is { } reset && Length is { } length ? Math.Clamp(1 - ((reset - now) / length), 0, 1) : null;

    /// <summary>「35分钟」「3小时37分」「1天8小时」。</summary>
    public static string FormatRemaining(TimeSpan left)
    {
        var minutes = (int)Math.Ceiling(Math.Max(0, left.TotalMinutes));
        var (days, hours) = (minutes / 1440, minutes % 1440 / 60);
        return days > 0 ? $"{days}天{hours}小时" : hours > 0 ? $"{hours}小时{minutes % 60}分" : $"{minutes}分钟";
    }
}

/// <summary>解析官方命令自己报的额度：<c>claude -p "/usage"</c> 与 <c>agy usage --json</c>。海印不读 token、不联网。</summary>
public static partial class QuotaParser
{
    private static readonly TimeSpan FiveHours = TimeSpan.FromHours(5);
    private static readonly TimeSpan Week = TimeSpan.FromDays(7);

    /// <summary><c>Current session: 55% used · 4h 29m of 5h · resets Dec 25, 6:40pm (Asia/Shanghai)</c>。认不出返回空。</summary>
    public static IReadOnlyList<QuotaWindow> Claude(string text, DateTimeOffset now)
    {
        var list = new List<QuotaWindow>();
        foreach (Match m in ClaudeLine().Matches(text ?? ""))
        {
            var name = m.Groups["name"].Value.Trim();
            var session = name.Equals("session", StringComparison.OrdinalIgnoreCase);
            var scope = m.Groups["scope"].Value.Trim();
            var label = session ? "5 小时" : scope.Length == 0 || scope.Equals("all models", StringComparison.OrdinalIgnoreCase) ? "本周" : $"本周 · {scope}";
            var used = double.Parse(m.Groups["pct"].Value, CultureInfo.InvariantCulture);
            list.Add(new QuotaWindow("", label, used, ParseReset(m.Groups["reset"].Value, m.Groups["tz"].Value, now), session ? FiveHours : Week));
        }
        return list;
    }

    /// <summary><c>claude -p --output-format json</c> 输出里的 <c>result</c> 文本；不是 JSON 时原样返回。</summary>
    public static string ClaudeResultText(string output)
    {
        using var doc = FirstObject(output);
        return doc?.RootElement.TryGetProperty("result", out var r) == true && r.ValueKind == JsonValueKind.String ? r.GetString()! : output;
    }

    /// <summary><c>agy usage --json</c> 的 <c>command.data.groups[].buckets[]</c>（给的是剩余比例，这里换成已用）。</summary>
    public static IReadOnlyList<QuotaWindow> Agy(string output)
    {
        using var doc = FirstObject(output);
        if (doc is null || !Try(doc.RootElement, "command", out var command) || !Try(command, "data", out var data)
            || !Try(data, "groups", out var groups) || groups.ValueKind != JsonValueKind.Array)
        {
            return [];
        }
        var list = new List<QuotaWindow>();
        foreach (var group in groups.EnumerateArray())
        {
            if (!Try(group, "buckets", out var buckets) || buckets.ValueKind != JsonValueKind.Array)
            {
                continue;
            }
            var name = Try(group, "name", out var n) ? n.GetString() ?? "" : "";
            foreach (var bucket in buckets.EnumerateArray())
            {
                if (!Try(bucket, "remaining_fraction", out var left) || left.ValueKind != JsonValueKind.Number)
                {
                    continue;
                }
                var window = Try(bucket, "window", out var w) ? w.GetString() : null;
                DateTimeOffset? reset = Try(bucket, "reset_time", out var t) && t.ValueKind == JsonValueKind.String
                    && DateTimeOffset.TryParse(t.GetString(), CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal, out var at) && at.Year > 2000 ? at : null;
                list.Add(new QuotaWindow(name, window == "5h" ? "5 小时" : window == "weekly" ? "本周" : window ?? "额度",
                    Math.Round((1 - left.GetDouble()) * 100), reset, window == "5h" ? FiveHours : window == "weekly" ? Week : null));
            }
        }
        // 每组都是「5 小时」在前
        return list.GroupBy(q => q.Group).SelectMany(g => g.OrderBy(q => q.Length ?? TimeSpan.MaxValue)).ToList();
    }

    /// <summary>从 agy 自己的日志里取当前登录邮箱（同 Mac 端），没有返回 null。</summary>
    public static string? AgyEmail(string log) =>
        AgyEmailLine().Matches(log ?? "").LastOrDefault() is { } m ? m.Groups[1].Value.ToLowerInvariant() : null;

    /// <summary>「Dec 25, 6:40pm」「Dec 27, 3am」「6:40pm」+ 时区；不带年份，取离现在最近的将来。</summary>
    internal static DateTimeOffset? ParseReset(string text, string zone, DateTimeOffset now)
    {
        TimeZoneInfo tz;
        try
        {
            tz = string.IsNullOrWhiteSpace(zone) ? TimeZoneInfo.Local : TimeZoneInfo.FindSystemTimeZoneById(zone.Trim());
        }
        catch (Exception ex) when (ex is TimeZoneNotFoundException or InvalidTimeZoneException)
        {
            tz = TimeZoneInfo.Local;
        }
        var local = TimeZoneInfo.ConvertTime(now, tz);
        var value = text.Trim().Replace(" at ", ", ", StringComparison.OrdinalIgnoreCase).ToUpperInvariant();
        if (DateTime.TryParseExact(value, ["h:mmtt", "htt"], CultureInfo.InvariantCulture, DateTimeStyles.None, out var time))
        {
            var today = local.Date + time.TimeOfDay;
            return At(today < local.DateTime ? today.AddDays(1) : today);
        }
        foreach (var year in new[] { local.Year, local.Year + 1 })
        {
            if (DateTime.TryParseExact($"{year} {value}", ["yyyy MMM d, h:mmtt", "yyyy MMM d, htt"], CultureInfo.InvariantCulture, DateTimeStyles.None, out var date)
                && date >= local.DateTime.AddDays(-1))
            {
                return At(date);
            }
        }
        return null;

        DateTimeOffset At(DateTime d) => new(d, tz.GetUtcOffset(d));
    }

    private static bool Try(JsonElement o, string name, out JsonElement value)
    {
        value = default;
        return o.ValueKind == JsonValueKind.Object && o.TryGetProperty(name, out value);
    }

    private static JsonDocument? FirstObject(string? output)
    {
        var start = output?.IndexOf('{', StringComparison.Ordinal) ?? -1;
        var end = output?.LastIndexOf('}') ?? -1;
        if (start < 0 || end <= start)
        {
            return null;
        }
        try
        {
            return JsonDocument.Parse(output![start..(end + 1)]);
        }
        catch (JsonException)
        {
            return null;
        }
    }

    [GeneratedRegex(@"^\s*Current (?<name>session|week)(?:\s*\((?<scope>[^)]*)\))?:\s*(?<pct>\d+(?:\.\d+)?)% used(?:.*?resets (?<reset>[^(\r\n]+?)\s*(?:\((?<tz>[^)]*)\))?)?\s*$", RegexOptions.Multiline | RegexOptions.IgnoreCase)]
    private static partial Regex ClaudeLine();

    [GeneratedRegex(@"(?:applyAuthResult: email=|authenticated successfully as )([^\s,]+@[^\s,]+)")]
    private static partial Regex AgyEmailLine();
}
