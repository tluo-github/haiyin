using Haiyin.Core.Models;
using Haiyin.Core.Sidebar;

namespace Haiyin.Core.Tests;

public class WorkspaceGroupsTests
{
    private static readonly DateTimeOffset T0 = new(2026, 12, 24, 8, 0, 0, TimeSpan.Zero);

    private static Workspace Ws(string id, string name, int sort = 0, bool hidden = false) =>
        new() { Id = id, Name = name, Path = @"D:\" + id, SortOrder = sort, Hidden = hidden };

    private static Session S(string id, string? ws, string status, int minutes, int createdMinutes = 0) => new()
    {
        Id = id,
        Tool = SessionTool.Claude,
        Cwd = "C:\\",
        WorkspaceId = ws,
        Status = status,
        CreatedAt = T0.AddMinutes(createdMinutes),
        UpdatedAt = T0.AddMinutes(minutes),
    };

    [Fact]
    public void GroupsFollowWorkspaceOrderAndSkipHidden()
    {
        var groups = WorkspaceGroups.Build(
            [Ws("b", "Beta", sort: 1), Ws("a", "Alpha", sort: 1), Ws("z", "Zeta", sort: 0), Ws("h", "Hidden", hidden: true)],
            [S("s1", "h", SessionStatus.Working, 0)]);

        Assert.Equal(["Zeta", "Alpha", "Beta"], groups.Select(g => g.Title));
        Assert.DoesNotContain(groups, g => g.Sessions.Any(s => s.Id == "s1"));
    }

    [Fact]
    public void OnlineByStartTimeThenOfflineByMostRecent()
    {
        var groups = WorkspaceGroups.Build(
            [Ws("w", "W")],
            [
                S("offline-old", "w", SessionStatus.Offline, 10),
                S("offline-new", "w", SessionStatus.Offline, 30),
                // 先开的会话刚有新消息（updated 更新），也不该跳到后开的会话前面
                S("online-old", "w", SessionStatus.Idle, 50, createdMinutes: 1),
                S("online-new", "w", SessionStatus.Working, 20, createdMinutes: 5),
            ]);

        Assert.Equal(["online-new", "online-old", "offline-new", "offline-old"], groups.Single().Sessions.Select(s => s.Id));
        Assert.Equal(2, groups.Single().OnlineCount);
        Assert.False(groups.Single().IsDimmed);
    }

    [Fact]
    public void WorkspaceWithoutOnlineSessionsIsDimmed()
    {
        var groups = WorkspaceGroups.Build(
            [Ws("empty", "Empty"), Ws("off", "Off")],
            [S("s", "off", SessionStatus.Offline, 0)]);

        Assert.All(groups, g => Assert.True(g.IsDimmed));
        Assert.Equal(0, WorkspaceGroups.TotalOnline(groups));
    }

    [Fact]
    public void OrphanAndUnassignedSessionsGoToTrailingGroup()
    {
        var groups = WorkspaceGroups.Build(
            [Ws("w", "W")],
            [S("free", null, SessionStatus.Waiting, 0), S("orphan", "deleted", SessionStatus.Offline, 5)]);

        var last = groups[^1];
        Assert.Null(last.Workspace);
        Assert.Equal(WorkspaceGroups.UnassignedTitle, last.Title);
        Assert.Equal(["free", "orphan"], last.Sessions.Select(s => s.Id));
        Assert.Equal(1, WorkspaceGroups.TotalOnline(groups));
    }

    [Fact]
    public void NoUnassignedGroupWhenEverySessionBelongs()
    {
        var groups = WorkspaceGroups.Build([Ws("w", "W")], [S("s", "w", SessionStatus.Idle, 0)]);

        Assert.Single(groups);
        Assert.Equal(1, WorkspaceGroups.TotalOnline(groups));
    }

    // ---------------- W07：状态汇总、筛选、折叠与离线分页 ----------------

    private static readonly HashSet<string> NoKeys = new(StringComparer.Ordinal);
    private static readonly Dictionary<string, int> NoExtra = new(StringComparer.Ordinal);

    private static IReadOnlyList<WorkspaceGroup> Sample() => WorkspaceGroups.Build(
        [Ws("a", "A", sort: 0), Ws("b", "B", sort: 1), Ws("c", "C", sort: 2)],
        [
            S("a-work", "a", SessionStatus.Working, 5, createdMinutes: 5),
            S("a-wait", "a", SessionStatus.Waiting, 4, createdMinutes: 4),
            .. Enumerable.Range(0, 12).Select(i => S($"a-off{i:00}", "a", SessionStatus.Offline, 100 - i)),
            S("b-err", "b", SessionStatus.Error, 3, createdMinutes: 3),
            S("b-off", "b", SessionStatus.Offline, 1),
            S("c-off", "c", SessionStatus.Offline, 2),
        ]);

    [Fact]
    public void SummaryCountsOnlineWaitingAndError()
    {
        var groups = Sample();

        Assert.Equal(new SidebarSummary(Online: 3, Waiting: 1, Error: 1), SidebarLayout.Summarize(groups));
        Assert.Equal(1, groups[0].WaitingCount);
        Assert.Equal(1, groups[1].ErrorCount);
    }

    [Fact]
    public void DefaultShowsOnlinePlusRecentOfflineWithLoadMoreRemaining()
    {
        var views = SidebarLayout.Arrange(Sample(), SidebarFilter.All, NoKeys, NoExtra);

        Assert.Equal(["a", "b", "c"], views.Select(v => v.Key));
        Assert.Equal(["a-work", "a-wait", "a-off00", "a-off01", "a-off02", "a-off03", "a-off04"], views[0].Visible.Select(s => s.Id));
        Assert.Equal(7, views[0].RemainingOffline);
        Assert.Equal(["b-err", "b-off"], views[1].Visible.Select(s => s.Id));
        Assert.Equal(["c-off"], views[2].Visible.Select(s => s.Id));
        Assert.Equal(0, views[2].RemainingOffline);
    }

    [Fact]
    public void LoadMoreRevealsFiveOfflineEachTimeInRecentOrder()
    {
        var extra = new Dictionary<string, int>(StringComparer.Ordinal) { ["a"] = SidebarLayout.OfflinePageSize };
        var first = SidebarLayout.Arrange(Sample(), SidebarFilter.All, NoKeys, extra)[0];
        Assert.Equal(["a-work", "a-wait", "a-off00", "a-off01", "a-off02", "a-off03", "a-off04", "a-off05", "a-off06", "a-off07", "a-off08", "a-off09"],
            first.Visible.Select(s => s.Id));
        Assert.Equal(2, first.RemainingOffline);

        extra["a"] = SidebarLayout.OfflinePageSize * 3; // 超过总数时封顶
        var all = SidebarLayout.Arrange(Sample(), SidebarFilter.All, NoKeys, extra)[0];
        Assert.Equal(14, all.Visible.Count);
        Assert.Equal(0, all.RemainingOffline);
    }

    [Fact]
    public void CollapsedGroupShowsNothing()
    {
        var collapsed = new HashSet<string>(StringComparer.Ordinal) { "a" };
        var view = SidebarLayout.Arrange(Sample(), SidebarFilter.All, collapsed, NoExtra)[0];

        Assert.True(view.Collapsed);
        Assert.Empty(view.Visible);
        Assert.Equal(0, view.RemainingOffline);
    }

    [Fact]
    public void FilterKeepsOnlyMatchingGroupsAndIgnoresCollapse()
    {
        var collapsed = new HashSet<string>(StringComparer.Ordinal) { "a", "b" };

        var waiting = SidebarLayout.Arrange(Sample(), SidebarFilter.Waiting, collapsed, NoExtra);
        Assert.Equal(["a"], waiting.Select(v => v.Key));
        Assert.Equal(["a-wait"], waiting[0].Visible.Select(s => s.Id));
        Assert.False(waiting[0].Collapsed);

        var error = SidebarLayout.Arrange(Sample(), SidebarFilter.Error, collapsed, NoExtra);
        Assert.Equal(["b-err"], error.SelectMany(v => v.Visible).Select(s => s.Id));

        var online = SidebarLayout.Arrange(Sample(), SidebarFilter.Online, collapsed, NoExtra);
        Assert.Equal(["a-work", "a-wait", "b-err"], online.SelectMany(v => v.Visible).Select(s => s.Id));
        Assert.All(online, v => Assert.Equal(0, v.RemainingOffline));

        var none = SidebarLayout.Arrange(
            WorkspaceGroups.Build([Ws("x", "X")], [S("x1", "x", SessionStatus.Offline, 0)]), SidebarFilter.Error, NoKeys, NoExtra);
        Assert.Empty(none);
    }

    [Fact]
    public void ClickingSameFilterAgainReturnsToAll()
    {
        Assert.Equal(SidebarFilter.Waiting, SidebarLayout.Toggle(SidebarFilter.All, SidebarFilter.Waiting));
        Assert.Equal(SidebarFilter.Error, SidebarLayout.Toggle(SidebarFilter.Waiting, SidebarFilter.Error));
        Assert.Equal(SidebarFilter.All, SidebarLayout.Toggle(SidebarFilter.Error, SidebarFilter.Error));
    }

    [Fact]
    public void SelectedOfflineSessionStaysVisibleBeyondPage()
    {
        var view = SidebarLayout.Arrange(Sample(), SidebarFilter.All, NoKeys, NoExtra, selectedSessionId: "a-off09")[0];

        Assert.Equal(["a-work", "a-wait", "a-off00", "a-off01", "a-off02", "a-off03", "a-off04", "a-off09"], view.Visible.Select(s => s.Id));
        Assert.Equal(6, view.RemainingOffline);
    }

    [Fact]
    public void UnassignedGroupHasStableKey()
    {
        var groups = WorkspaceGroups.Build([], [S("free", null, SessionStatus.Idle, 0)]);
        Assert.Equal(SidebarLayout.UnassignedKey, SidebarLayout.KeyOf(groups.Single()));
    }

    [Fact]
    public void CollapsedKeysRoundTripAndToleratesBadData()
    {
        var json = SidebarLayout.FormatKeys(["b", "a", "b"]);
        Assert.Equal("[\"a\",\"b\"]", json);
        Assert.Equal(["a", "b"], SidebarLayout.ParseKeys(json).Order(StringComparer.Ordinal));
        Assert.Empty(SidebarLayout.ParseKeys(null));
        Assert.Empty(SidebarLayout.ParseKeys("{坏数据"));
    }
}
