using Haiyin.Core.Models;
using Haiyin.Core.Storage;
using Microsoft.Data.Sqlite;

namespace Haiyin.Core.Tests;

public class WorkspaceStoreTests
{
    private static readonly DateTimeOffset T0 = new(2026, 12, 24, 8, 0, 0, TimeSpan.Zero);

    private static Workspace Ws(string id, string name, string path, int sort = 0, bool hidden = false) =>
        new() { Id = id, Name = name, Path = path, SortOrder = sort, Hidden = hidden };

    [Fact]
    public void UpsertInsertsAndGetRoundTripsAllFields()
    {
        using var t = new TestDb();
        var store = new WorkspaceStore(t.Db, new FakeClock(T0));
        var ws = Ws("w1", "海印", @"D:\Code\haiyin", sort: 3) with { Icon = "folder", Color = "green", Note = "备注" };

        var saved = store.Upsert(ws);

        Assert.Equal(T0, saved.UpdatedAt);
        Assert.Equal(saved, store.Get("w1"));
    }

    [Fact]
    public void UpsertUpdatesExistingAndRefreshesTimestamp()
    {
        using var t = new TestDb();
        var clock = new FakeClock(T0);
        var store = new WorkspaceStore(t.Db, clock);
        store.Upsert(Ws("w1", "旧名", @"D:\a"));
        clock.Advance(TimeSpan.FromMinutes(5));

        store.Upsert(Ws("w1", "新名", @"D:\b", hidden: true));

        var got = store.Get("w1")!;
        Assert.Equal("新名", got.Name);
        Assert.Equal(@"D:\b", got.Path);
        Assert.True(got.Hidden);
        Assert.Equal(T0.AddMinutes(5), got.UpdatedAt);
        Assert.Single(store.List(includeHidden: true));
    }

    [Fact]
    public void GetByPathIsCaseInsensitiveAndPathIsUnique()
    {
        using var t = new TestDb();
        var store = new WorkspaceStore(t.Db);
        store.Upsert(Ws("w1", "海印", @"D:\Code\Haiyin"));

        Assert.Equal("w1", store.GetByPath(@"d:\code\haiyin")?.Id);
        Assert.Null(store.GetByPath(@"D:\Other"));
        Assert.Throws<SqliteException>(() => store.Upsert(Ws("w2", "重复", @"D:\CODE\HAIYIN")));
    }

    [Fact]
    public void ListSortsBySortOrderThenNameAndHidesHiddenByDefault()
    {
        using var t = new TestDb();
        var store = new WorkspaceStore(t.Db);
        store.Upsert(Ws("c", "Charlie", @"D:\c", sort: 1));
        store.Upsert(Ws("a", "alpha", @"D:\a", sort: 1));
        store.Upsert(Ws("z", "Zulu", @"D:\z", sort: 0));
        store.Upsert(Ws("h", "Hidden", @"D:\h", sort: 0, hidden: true));

        Assert.Equal(["z", "a", "c"], store.List().Select(w => w.Id));
        Assert.Equal(["h", "z", "a", "c"], store.List(includeHidden: true).Select(w => w.Id));
    }

    [Fact]
    public void DeleteRemovesWorkspaceAndDetachesItsSessions()
    {
        using var t = new TestDb();
        var workspaces = new WorkspaceStore(t.Db);
        var sessions = new SessionStore(t.Db);
        workspaces.Upsert(Ws("w1", "海印", @"D:\haiyin"));
        sessions.Upsert(new Session { Id = "s1", Tool = SessionTool.Claude, Cwd = @"D:\haiyin", WorkspaceId = "w1" });

        Assert.True(workspaces.Delete("w1"));
        Assert.False(workspaces.Delete("w1"));

        Assert.Null(workspaces.Get("w1"));
        Assert.Null(sessions.Get("s1")!.WorkspaceId);
    }
}

public class SessionStoreTests
{
    private static readonly DateTimeOffset T0 = new(2026, 12, 24, 8, 0, 0, TimeSpan.Zero);

    [Fact]
    public void UpsertInsertsWithDefaultsAndRoundTrips()
    {
        using var t = new TestDb();
        var store = new SessionStore(t.Db, new FakeClock(T0));

        var saved = store.Upsert(new Session { Id = "s1", Tool = SessionTool.Agy, Cwd = @"C:\work" });

        Assert.Equal("", saved.Title);
        Assert.Equal(SessionStatus.Offline, saved.Status);
        Assert.False(saved.IsOnline);
        Assert.Equal(SessionTool.Agy, saved.Tool);
        Assert.Equal(T0, saved.CreatedAt);
        Assert.Equal(T0, saved.UpdatedAt);
        Assert.Equal(saved, store.Get("s1"));
    }

    [Fact]
    public void UpsertUpdateKeepsCreatedAtAndRefreshesUpdatedAt()
    {
        using var t = new TestDb();
        var clock = new FakeClock(T0);
        var store = new SessionStore(t.Db, clock);
        var first = store.Upsert(new Session { Id = "s1", Tool = SessionTool.Claude, Cwd = @"C:\a" });
        clock.Advance(TimeSpan.FromHours(1));

        var second = store.Upsert(first with
        {
            Title = "重构登录",
            Cwd = @"C:\b",
            CliSessionId = "cli-123",
            TranscriptPath = @"C:\t.jsonl",
            Status = SessionStatus.Working,
            WechatChatName = "产品群",
            CreatedAt = T0.AddYears(-1),
        });

        Assert.Equal(T0, second.CreatedAt);
        Assert.Equal(T0.AddHours(1), second.UpdatedAt);
        Assert.Equal("重构登录", second.Title);
        Assert.Equal(@"C:\b", second.Cwd);
        Assert.Equal("cli-123", second.CliSessionId);
        Assert.Equal(@"C:\t.jsonl", second.TranscriptPath);
        Assert.Equal("产品群", second.WechatChatName);
        Assert.True(second.IsOnline);
    }

    [Fact]
    public void UpdateStatusChangesOnlyStatusAndTimestamp()
    {
        using var t = new TestDb();
        var clock = new FakeClock(T0);
        var store = new SessionStore(t.Db, clock);
        store.Upsert(new Session { Id = "s1", Title = "标题", Tool = SessionTool.Claude, Cwd = @"C:\a" });
        clock.Advance(TimeSpan.FromSeconds(30));

        Assert.True(store.UpdateStatus("s1", SessionStatus.Waiting));
        Assert.False(store.UpdateStatus("missing", SessionStatus.Idle));

        var got = store.Get("s1")!;
        Assert.Equal(SessionStatus.Waiting, got.Status);
        Assert.Equal("标题", got.Title);
        Assert.Equal(T0.AddSeconds(30), got.UpdatedAt);
    }

    [Fact]
    public void ListOrdersByMostRecentAndFiltersByWorkspace()
    {
        using var t = new TestDb();
        var clock = new FakeClock(T0);
        new WorkspaceStore(t.Db).Upsert(new Workspace { Id = "w1", Name = "w", Path = @"D:\w" });
        var store = new SessionStore(t.Db, clock);
        store.Upsert(new Session { Id = "old", Tool = SessionTool.Claude, Cwd = "C:\\", WorkspaceId = "w1" });
        clock.Advance(TimeSpan.FromMinutes(1));
        store.Upsert(new Session { Id = "free", Tool = SessionTool.Agy, Cwd = "C:\\" });
        clock.Advance(TimeSpan.FromMinutes(1));
        store.Upsert(new Session { Id = "new", Tool = SessionTool.Claude, Cwd = "C:\\", WorkspaceId = "w1" });

        Assert.Equal(["new", "free", "old"], store.List().Select(s => s.Id));
        Assert.Equal(["new", "old"], store.ListByWorkspace("w1").Select(s => s.Id));
    }

    [Fact]
    public void DeleteRemovesSession()
    {
        using var t = new TestDb();
        var store = new SessionStore(t.Db);
        store.Upsert(new Session { Id = "s1", Tool = SessionTool.Claude, Cwd = "C:\\" });

        Assert.True(store.Delete("s1"));
        Assert.False(store.Delete("s1"));
        Assert.Null(store.Get("s1"));
    }

    [Theory]
    [InlineData("claude", SessionTool.Claude)]
    [InlineData(" AGY ", SessionTool.Agy)]
    public void SessionToolsParseAcceptsKnownTools(string wire, SessionTool expected)
    {
        Assert.True(SessionTools.TryParse(wire, out var tool));
        Assert.Equal(expected, tool);
        Assert.Equal(expected, SessionTools.Parse(tool.ToWire()));
    }

    [Theory]
    [InlineData(null)]
    [InlineData("codex")]
    [InlineData("")]
    public void SessionToolsParseRejectsUnknownTools(string? wire)
    {
        Assert.False(SessionTools.TryParse(wire, out _));
    }

    [Theory]
    [InlineData(SessionStatus.Idle, true)]
    [InlineData(SessionStatus.Working, true)]
    [InlineData(SessionStatus.Waiting, true)]
    [InlineData(SessionStatus.Offline, false)]
    [InlineData("OFFLINE", false)]
    [InlineData("", false)]
    [InlineData(null, false)]
    public void IsOnlineTreatsEverythingButOfflineAsOnline(string? status, bool online)
    {
        Assert.Equal(online, SessionStatus.IsOnline(status));
    }
}

public class SettingsStoreTests
{
    [Fact]
    public void SetGetOverwriteRemoveAndGetAll()
    {
        using var t = new TestDb();
        var store = new SettingsStore(t.Db);

        Assert.Null(store.Get("a"));
        store.Set("b", "2");
        store.Set("a", "1");
        store.Set("a", "一");

        Assert.Equal("一", store.Get("a"));
        Assert.Equal(new Dictionary<string, string> { ["a"] = "一", ["b"] = "2" }, store.GetAll());
        Assert.True(store.Remove("a"));
        Assert.False(store.Remove("a"));
        Assert.Null(store.Get("a"));
    }

    [Fact]
    public void BoolHelpersFallBackOnMissingOrInvalid()
    {
        using var t = new TestDb();
        var store = new SettingsStore(t.Db);

        Assert.True(store.GetBool(SettingKeys.RightPaneOpen, fallback: true));
        store.SetBool(SettingKeys.RightPaneOpen, false);
        Assert.False(store.GetBool(SettingKeys.RightPaneOpen, fallback: true));
        store.Set(SettingKeys.RightPaneOpen, "garbage");
        Assert.True(store.GetBool(SettingKeys.RightPaneOpen, fallback: true));
    }

    [Theory]
    [InlineData(AppAppearance.System, "system")]
    [InlineData(AppAppearance.Light, "light")]
    [InlineData(AppAppearance.Dark, "dark")]
    public void AppearanceRoundTrips(AppAppearance appearance, string stored)
    {
        using var t = new TestDb();
        var store = new SettingsStore(t.Db);

        store.SetAppearance(appearance);

        Assert.Equal(stored, store.Get(SettingKeys.Appearance));
        Assert.Equal(appearance, store.GetAppearance());
    }

    [Fact]
    public void AppearanceDefaultsToSystemWhenMissingOrUnknown()
    {
        using var t = new TestDb();
        var store = new SettingsStore(t.Db);

        Assert.Equal(AppAppearance.System, store.GetAppearance());
        store.Set(SettingKeys.Appearance, "sepia");
        Assert.Equal(AppAppearance.System, store.GetAppearance());
    }

    [Fact]
    public void RejectsBlankKey()
    {
        using var t = new TestDb();
        var store = new SettingsStore(t.Db);

        Assert.ThrowsAny<ArgumentException>(() => store.Set(" ", "v"));
    }
}
