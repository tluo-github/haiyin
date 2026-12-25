using Haiyin.Core.Models;

namespace Haiyin.Core.Sidebar;

/// <summary>左栏一组：一个工作区及其会话。<see cref="Workspace"/> 为空表示「未归属工作区」。</summary>
public sealed record WorkspaceGroup(Workspace? Workspace, string Title, IReadOnlyList<Session> Sessions)
{
    public int OnlineCount => Sessions.Count(s => s.IsOnline);

    public int WaitingCount => Sessions.Count(s => s.Status == SessionStatus.Waiting);

    public int ErrorCount => Sessions.Count(s => s.Status == SessionStatus.Error);

    /// <summary>没有在线会话的工作区在左栏压淡。</summary>
    public bool IsDimmed => OnlineCount == 0;
}

public static class WorkspaceGroups
{
    public const string UnassignedTitle = "未归属工作区";

    /// <summary>
    /// 按工作区分组：隐藏的工作区不出现；组按工作区自身顺序（sort_order、名称）；
    /// 组内在线会话在前（按开始时间倒序，启动后顺序稳定，不随新消息跳动），离线会话按最近更新倒序；找不到工作区的会话归入末尾「未归属工作区」（没有就不出这一组）。
    /// </summary>
    public static IReadOnlyList<WorkspaceGroup> Build(IEnumerable<Workspace> workspaces, IEnumerable<Session> sessions, IReadOnlySet<string>? brainRoles = null)
    {
        ArgumentNullException.ThrowIfNull(workspaces);
        ArgumentNullException.ThrowIfNull(sessions);

        var allWorkspaces = workspaces.ToList();
        var known = allWorkspaces.Select(w => w.Id).ToHashSet(StringComparer.Ordinal);
        var visible = Sort(allWorkspaces.Where(w => !w.Hidden));

        var byWorkspace = sessions.ToLookup(s => s.WorkspaceId is { } id && known.Contains(id) ? id : null);

        var groups = visible
            .Select(w => new WorkspaceGroup(w, w.Name, Order(byWorkspace[w.Id], brainRoles)))
            .ToList();

        var unassigned = Order(byWorkspace[null], brainRoles);
        if (unassigned.Count > 0)
        {
            groups.Add(new WorkspaceGroup(null, UnassignedTitle, unassigned));
        }
        return groups;
    }

    /// <summary>工作区的唯一展示顺序：sort_order，再按名称（当前文化，中文按拼音）。左栏、工作区页、上移下移都用它。</summary>
    public static List<Workspace> Sort(IEnumerable<Workspace> workspaces) => workspaces
        .OrderBy(w => w.SortOrder)
        .ThenBy(w => w.Name, StringComparer.CurrentCultureIgnoreCase)
        .ThenBy(w => w.Id, StringComparer.Ordinal)
        .ToList();

    /// <summary>全部可见分组里的在线会话总数（左栏顶部「X 在线」胶囊）。</summary>
    public static int TotalOnline(IEnumerable<WorkspaceGroup> groups) =>
        groups?.Sum(g => g.OnlineCount) ?? 0;

    private static List<Session> Order(IEnumerable<Session> sessions, IReadOnlySet<string>? brainRoles) => sessions
        .OrderByDescending(s => s.IsOnline)
        // 在线的调度大脑置顶
        .ThenByDescending(s => s.IsOnline && s.RoleId is { } role && brainRoles?.Contains(role) == true)
        .ThenByDescending(s => s.IsOnline ? s.CreatedAt : s.UpdatedAt)
        .ThenBy(s => s.Id, StringComparer.Ordinal)
        .ToList();
}
