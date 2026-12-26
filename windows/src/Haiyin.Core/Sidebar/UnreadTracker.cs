using System.Text.Json;
using Haiyin.Core.Models;

namespace Haiyin.Core.Sidebar;

/// <summary>
/// 多会话未读追踪器：后台会话跃迁到「已回复 / 等你回复 / 出错」且用户没在前台看着它时标未读；
/// 点进会话、切回前台查看或手动「标为已读 / 全部已读」时清除。
/// </summary>
public sealed class UnreadTracker
{
    private readonly HashSet<string> _unread;
    private readonly Dictionary<string, string> _lastStatus = new(StringComparer.Ordinal);

    public UnreadTracker(IEnumerable<string>? initialUnread = null)
    {
        _unread = initialUnread is null
            ? new HashSet<string>(StringComparer.Ordinal)
            : initialUnread.Where(id => !string.IsNullOrWhiteSpace(id)).ToHashSet(StringComparer.Ordinal);
    }

    public int Count => _unread.Count;

    public bool IsUnread(string sessionId) => !string.IsNullOrWhiteSpace(sessionId) && _unread.Contains(sessionId);

    public IReadOnlySet<string> Snapshot() => _unread.ToHashSet(StringComparer.Ordinal);

    /// <summary>同步初始会话状态（启动加载列表时调用，不把历史已完成会话当成新未读）。</summary>
    public void Seed(IEnumerable<Session> sessions)
    {
        ArgumentNullException.ThrowIfNull(sessions);
        foreach (var s in sessions)
        {
            _lastStatus.TryAdd(s.Id, s.Status);
        }
    }

    /// <summary>观察一次会话变更；返回未读集合是否发生变化。</summary>
    public bool Observe(Session session, bool isSelected, bool windowActive)
    {
        ArgumentNullException.ThrowIfNull(session);
        var hadPrev = _lastStatus.TryGetValue(session.Id, out var prev);
        _lastStatus[session.Id] = session.Status;

        if (isSelected && windowActive)
        {
            return _unread.Remove(session.Id);
        }
        var becameNotifiable = session.Status is SessionStatus.Done or SessionStatus.Waiting or SessionStatus.Error
            && (!hadPrev || prev != session.Status);
        if (becameNotifiable)
        {
            return _unread.Add(session.Id);
        }
        return false;
    }

    public bool MarkRead(string? sessionId) =>
        !string.IsNullOrWhiteSpace(sessionId) && _unread.Remove(sessionId);

    public bool MarkAllRead()
    {
        if (_unread.Count == 0)
        {
            return false;
        }
        _unread.Clear();
        return true;
    }

    /// <summary>清理已不存在的会话 ID，避免持久化集合越积越大。</summary>
    public bool Prune(IEnumerable<string> existingSessionIds)
    {
        ArgumentNullException.ThrowIfNull(existingSessionIds);
        var valid = existingSessionIds.ToHashSet(StringComparer.Ordinal);
        return _unread.RemoveWhere(id => !valid.Contains(id)) > 0;
    }

    public static HashSet<string> ParseIds(string? json)
    {
        if (string.IsNullOrWhiteSpace(json))
        {
            return new HashSet<string>(StringComparer.Ordinal);
        }
        try
        {
            var ids = JsonSerializer.Deserialize<string[]>(json) ?? [];
            return ids.Where(id => !string.IsNullOrWhiteSpace(id)).ToHashSet(StringComparer.Ordinal);
        }
        catch (JsonException)
        {
            return new HashSet<string>(StringComparer.Ordinal);
        }
    }

    public static string FormatIds(IEnumerable<string> ids)
    {
        ArgumentNullException.ThrowIfNull(ids);
        return JsonSerializer.Serialize(ids.Distinct(StringComparer.Ordinal).Order(StringComparer.Ordinal).ToArray());
    }
}
