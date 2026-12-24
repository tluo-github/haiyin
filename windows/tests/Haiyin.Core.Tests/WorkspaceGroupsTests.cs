using Haiyin.Core.Models;
using Haiyin.Core.Sidebar;

namespace Haiyin.Core.Tests;

public class WorkspaceGroupsTests
{
    private static readonly DateTimeOffset T0 = new(2026, 12, 24, 8, 0, 0, TimeSpan.Zero);

    private static Workspace Ws(string id, string name, int sort = 0, bool hidden = false) =>
        new() { Id = id, Name = name, Path = @"D:\" + id, SortOrder = sort, Hidden = hidden };

    private static Session S(string id, string? ws, string status, int minutes) => new()
    {
        Id = id,
        Tool = SessionTool.Claude,
        Cwd = "C:\\",
        WorkspaceId = ws,
        Status = status,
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
    public void OnlineSessionsComeFirstThenMostRecent()
    {
        var groups = WorkspaceGroups.Build(
            [Ws("w", "W")],
            [
                S("offline-new", "w", SessionStatus.Offline, 30),
                S("online-old", "w", SessionStatus.Idle, 1),
                S("online-new", "w", SessionStatus.Working, 20),
            ]);

        Assert.Equal(["online-new", "online-old", "offline-new"], groups.Single().Sessions.Select(s => s.Id));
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
}
