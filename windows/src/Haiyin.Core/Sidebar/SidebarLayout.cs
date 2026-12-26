using System.Text.Json;
using Haiyin.Core.Models;

namespace Haiyin.Core.Sidebar;

/// <summary>左栏顶部状态筛选（会话内局部生效，不持久化）。</summary>
public enum SidebarFilter
{
    All,
    Online,
    Waiting,
    Error,
}

/// <summary>左栏顶部状态汇总：在线（含等回复、出错）/ 等回复 / 出错。</summary>
public sealed record SidebarSummary(int Online, int Waiting, int Error);

/// <summary>左栏一组的实际展示：要显示的会话、还能「加载更多」的离线条数、是否折叠。</summary>
public sealed record SidebarGroupView(WorkspaceGroup Group, string Key, IReadOnlyList<Session> Visible, int RemainingOffline, bool Collapsed);

/// <summary>
/// 左栏展示规则（对齐 Mac 端）：
/// <list type="bullet">
/// <item>不筛选时每组默认只显在线会话，「加载更多」每次多展开 <see cref="OfflinePageSize"/> 条离线；折叠的组什么都不显示；</item>
/// <item>筛选时只留有匹配会话的组，组内只列匹配的会话（忽略折叠与分页，免得找不到）；</item>
/// <item>当前选中的会话即使排在分页之外也保持可见（折叠时除外）。</item>
/// </list>
/// </summary>
public static class SidebarLayout
{
    /// <summary>每个工作区默认展示的最近历史会话条数（小白打开就能直接看到最近会话，不必先点「加载更多」）。</summary>
    public const int DefaultOfflineVisible = 5;
    public const int OfflinePageSize = 5;

    /// <summary>「未归属工作区」组的折叠 / 分页键。</summary>
    public const string UnassignedKey = "__unassigned";

    public static string KeyOf(WorkspaceGroup group)
    {
        ArgumentNullException.ThrowIfNull(group);
        return group.Workspace?.Id ?? UnassignedKey;
    }

    public static SidebarSummary Summarize(IEnumerable<WorkspaceGroup> groups)
    {
        ArgumentNullException.ThrowIfNull(groups);
        var list = groups.ToList();
        return new SidebarSummary(list.Sum(g => g.OnlineCount), list.Sum(g => g.WaitingCount), list.Sum(g => g.ErrorCount));
    }

    public static bool Matches(Session session, SidebarFilter filter)
    {
        ArgumentNullException.ThrowIfNull(session);
        return filter switch
        {
            SidebarFilter.Online => session.IsOnline,
            SidebarFilter.Waiting => session.Status == SessionStatus.Waiting,
            SidebarFilter.Error => session.Status == SessionStatus.Error,
            _ => true,
        };
    }

    /// <summary>再点同一个筛选回到「全部」。</summary>
    public static SidebarFilter Toggle(SidebarFilter current, SidebarFilter clicked) =>
        current == clicked ? SidebarFilter.All : clicked;

    /// <param name="extraOffline">每组已额外展开的离线条数（键见 <see cref="KeyOf"/>）。</param>
    public static IReadOnlyList<SidebarGroupView> Arrange(
        IEnumerable<WorkspaceGroup> groups,
        SidebarFilter filter,
        IReadOnlySet<string> collapsed,
        IReadOnlyDictionary<string, int> extraOffline,
        string? selectedSessionId = null)
    {
        ArgumentNullException.ThrowIfNull(groups);
        ArgumentNullException.ThrowIfNull(collapsed);
        ArgumentNullException.ThrowIfNull(extraOffline);

        var result = new List<SidebarGroupView>();
        foreach (var group in groups)
        {
            var key = KeyOf(group);
            if (filter != SidebarFilter.All)
            {
                var matched = group.Sessions.Where(s => Matches(s, filter)).ToList();
                if (matched.Count > 0)
                {
                    result.Add(new SidebarGroupView(group, key, matched, 0, Collapsed: false));
                }
                continue;
            }

            if (collapsed.Contains(key))
            {
                result.Add(new SidebarGroupView(group, key, [], 0, Collapsed: true));
                continue;
            }

            var online = group.Sessions.Where(s => s.IsOnline).ToList();
            var offline = group.Sessions.Where(s => !s.IsOnline).ToList();
            var shown = Math.Clamp(DefaultOfflineVisible + extraOffline.GetValueOrDefault(key), 0, offline.Count);
            var visible = online.Concat(offline.Take(shown)).ToList();
            var remaining = offline.Count - shown;

            // 选中的离线会话在分页之外：额外带上它，剩余数相应减一。
            if (selectedSessionId is not null && offline.Skip(shown).FirstOrDefault(s => s.Id == selectedSessionId) is { } selected)
            {
                visible.Add(selected);
                remaining--;
            }
            result.Add(new SidebarGroupView(group, key, visible, remaining, Collapsed: false));
        }
        return result;
    }

    /// <summary>折叠集合的持久化格式：JSON 字符串数组。坏数据当作空集合。</summary>
    public static HashSet<string> ParseKeys(string? json)
    {
        if (string.IsNullOrWhiteSpace(json))
        {
            return new HashSet<string>(StringComparer.Ordinal);
        }
        try
        {
            var keys = JsonSerializer.Deserialize<string[]>(json) ?? [];
            return keys.Where(k => !string.IsNullOrWhiteSpace(k)).ToHashSet(StringComparer.Ordinal);
        }
        catch (JsonException)
        {
            return new HashSet<string>(StringComparer.Ordinal);
        }
    }

    public static string FormatKeys(IEnumerable<string> keys)
    {
        ArgumentNullException.ThrowIfNull(keys);
        return JsonSerializer.Serialize(keys.Distinct(StringComparer.Ordinal).Order(StringComparer.Ordinal).ToArray());
    }
}
