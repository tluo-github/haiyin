using System.Globalization;

namespace Haiyin.Core.Transcripts;

/// <summary>会话工作中时「正在做什么」的内容。</summary>
public sealed record WorkingActivity(
    string ToolLabel,
    string? Command,
    DateTimeOffset? StepStartedAt,
    DateTimeOffset? RoundStartedAt,
    long RoundOutputTokens);

/// <summary>
/// 从会话时间线与 hook 详情提取「正在做什么」（W17，对齐 Mac 端 <c>WorkingNowBar</c>）。只读已解析的内容，不碰终端屏幕。
/// 只看最近一条用户消息之后的工具，避免捞到上一轮的残留。
/// </summary>
public static class WorkingActivityExtractor
{
    public const string Thinking = "思考中…";

    /// <param name="hookDetail">正在执行的工具详情（只应传 PreToolUse 的；没有传 null）。</param>
    public static WorkingActivity Extract(
        IReadOnlyList<TranscriptItem> items, DateTimeOffset? roundStartedAt, long roundOutputTokens, string? hookDetail, string? cwd)
    {
        ArgumentNullException.ThrowIfNull(items);
        TranscriptItem? tool = null;
        for (var i = items.Count - 1; i >= 0 && items[i].Kind != TranscriptItemKind.User; i--)
        {
            if (items[i] is { Kind: TranscriptItemKind.Tool, ToolStatus: ToolCallStatus.Pending })
            {
                tool = items[i];
                break;
            }
        }
        if (tool is null)
        {
            return new WorkingActivity(
                string.IsNullOrWhiteSpace(hookDetail) ? Thinking : hookDetail.Trim(), null, null, roundStartedAt, roundOutputTokens);
        }
        return new WorkingActivity(Label(tool), CommandText(tool, cwd), tool.Timestamp, roundStartedAt, roundOutputTokens);
    }

    /// <summary>优先用 AI 自己写的说明，其次按工具类别给中文动作，认不出的显示工具名。</summary>
    private static string Label(TranscriptItem tool) =>
        !string.IsNullOrWhiteSpace(tool.Note) ? tool.Note.Trim() : TimelineBlocks.Classify(tool.ToolName) switch
        {
            ToolKind.Read => "读取文件",
            ToolKind.Write => "写入文件",
            ToolKind.Edit => "修改文件",
            ToolKind.Command => "执行命令",
            ToolKind.Search => "搜索",
            _ => tool.ToolName is "Task" or "Agent" ? "运行子代理"
                : SessionStepsExtractor.IsStepTool(tool.ToolName) ? "更新步骤清单"
                : tool.ToolName ?? "执行工具",
        };

    private static string? CommandText(TranscriptItem tool, string? cwd)
    {
        if (string.IsNullOrWhiteSpace(tool.Target))
        {
            return null;
        }
        var target = tool.Target.Trim();
        return TimelineBlocks.Classify(tool.ToolName) switch
        {
            ToolKind.Command => "$ " + target,
            ToolKind.Read or ToolKind.Write or ToolKind.Edit => ShortPath(target, cwd),
            _ => target,
        };
    }

    /// <summary>工作目录下的路径显示成相对路径；用户目录下的用 ~ 缩写；其余原样。</summary>
    public static string ShortPath(string path, string? cwd, string? home = null)
    {
        ArgumentNullException.ThrowIfNull(path);
        home ??= Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        return Under(path, cwd) ?? (Under(path, home) is { } rest ? "~\\" + rest : path);
    }

    private static string? Under(string path, string? root)
    {
        if (string.IsNullOrWhiteSpace(root))
        {
            return null;
        }
        var prefix = root.Replace('/', '\\').TrimEnd('\\') + "\\";
        var normalized = path.Replace('/', '\\');
        return normalized.Length > prefix.Length && normalized.StartsWith(prefix, StringComparison.OrdinalIgnoreCase)
            ? normalized[prefix.Length..]
            : null;
    }

    /// <summary>用时：不到一分钟 <c>20s</c>，一小时内 <c>1m 2s</c>，再长 <c>1h 2m</c>；负数归零。</summary>
    public static string FormatElapsed(TimeSpan elapsed)
    {
        var total = (long)Math.Max(0, elapsed.TotalSeconds);
        return total switch
        {
            < 60 => $"{total}s",
            < 3600 => $"{total / 60}m {total % 60}s",
            _ => $"{total / 3600}h {total % 3600 / 60}m",
        };
    }

    /// <summary>token 数：<c>950</c>、<c>92.3k</c>、<c>120k</c>、<c>1.25M</c>（与 Mac 端一致）。</summary>
    public static string FormatTokens(long n) => n switch
    {
        < 1_000 => n.ToString(CultureInfo.InvariantCulture),
        < 100_000 => (Math.Floor(n / 100.0) / 10).ToString("0.0", CultureInfo.InvariantCulture) + "k",
        < 1_000_000 => $"{n / 1_000}k",
        _ => (n / 1_000_000.0).ToString("0.00", CultureInfo.InvariantCulture) + "M",
    };
}
