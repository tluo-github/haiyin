using Haiyin.Core.Models;

namespace Haiyin.Core.Hosting;

public enum SessionNotificationKind
{
    Done,
    Waiting,
    Error,
}

/// <summary>一条要发的桌面通知。</summary>
public sealed record SessionNotification(string SessionId, SessionNotificationKind Kind, string Title, string Body);

/// <summary>判定时的界面状态：开关、窗口是否在前台、正在看哪个会话。</summary>
public sealed record NotificationContext(bool Enabled, bool AppInForeground, string? ViewingSessionId);

/// <summary>
/// 后台状态桌面通知的判定（W12）：
/// <list type="bullet">
/// <item><c>working → done</c> 已回复；<c>* → waiting</c> 等你确认；<c>* → error</c> 出错了；其他跃迁不发；</item>
/// <item>开关关闭、或窗口在前台且正看着这个会话时不发；</item>
/// <item>按会话记住上一个状态，只在状态变化时判定；同一会话同一种通知 <see cref="Cooldown"/> 内不重复。</item>
/// </list>
/// 不是线程安全的，在 UI 线程调用。
/// </summary>
public sealed class SessionNotificationPolicy(TimeProvider? clock = null)
{
    public static readonly TimeSpan Cooldown = TimeSpan.FromSeconds(15);
    public const int BodyMaxChars = 80;

    private readonly TimeProvider _clock = clock ?? TimeProvider.System;
    private readonly Dictionary<string, string> _lastStatus = new(StringComparer.Ordinal);
    private readonly Dictionary<(string, SessionNotificationKind), DateTimeOffset> _lastSent = [];

    /// <summary>
    /// 观察一次会话状态；需要提醒时返回通知内容。<paramref name="detail"/> 是摘要来源（最新回复 / 等待详情 / 报错）。
    /// </summary>
    public SessionNotification? Observe(Session session, NotificationContext context, string? detail)
    {
        ArgumentNullException.ThrowIfNull(session);
        ArgumentNullException.ThrowIfNull(context);
        var previous = _lastStatus.GetValueOrDefault(session.Id);
        _lastStatus[session.Id] = session.Status;
        if (previous == session.Status)
        {
            return null;
        }
        SessionNotificationKind? kind = session.Status switch
        {
            SessionStatus.Done when previous == SessionStatus.Working => SessionNotificationKind.Done,
            SessionStatus.Waiting => SessionNotificationKind.Waiting,
            SessionStatus.Error => SessionNotificationKind.Error,
            _ => null,
        };
        if (kind is not { } k || !context.Enabled || (context.AppInForeground && context.ViewingSessionId == session.Id))
        {
            return null;
        }
        var now = _clock.GetUtcNow();
        if (_lastSent.TryGetValue((session.Id, k), out var last) && now - last < Cooldown)
        {
            return null;
        }
        _lastSent[(session.Id, k)] = now;

        var title = string.IsNullOrWhiteSpace(session.Title) ? "新对话" : session.Title.Trim();
        var (suffix, fallback) = k switch
        {
            SessionNotificationKind.Done => ("已回复", "AI 回复完了"),
            SessionNotificationKind.Waiting => ("等你确认", "AI 在等你确认"),
            _ => ("出错了", "运行出错了，点开看看"),
        };
        return new SessionNotification(session.Id, k, $"{title} · {suffix}", Summary(detail) ?? fallback);
    }

    /// <summary>摘要：压成一行、去掉 Markdown 常见符号，最多 <see cref="BodyMaxChars"/> 字。</summary>
    public static string? Summary(string? text)
    {
        if (string.IsNullOrWhiteSpace(text))
        {
            return null;
        }
        var flat = string.Join(' ', text.Split(['\r', '\n', '\t'], StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))
            .Replace("**", "", StringComparison.Ordinal)
            .Replace("`", "", StringComparison.Ordinal)
            .Replace("# ", "", StringComparison.Ordinal)
            .Trim();
        if (flat.Length <= BodyMaxChars)
        {
            return flat.Length == 0 ? null : flat;
        }
        var cut = BodyMaxChars - 1;
        if (char.IsHighSurrogate(flat[cut - 1]))
        {
            cut--;
        }
        return string.Concat(flat.AsSpan(0, cut), "…");
    }
}
