using Haiyin.Core.Models;
using Haiyin.Core.Sidebar;
using Haiyin.Core.Storage;
using Microsoft.Data.Sqlite;

namespace Haiyin.Core.Tests;

/// <summary>W08：工作区设置（v3 迁移、默认 / 最近工具、重排、外观与命名）。</summary>
public class W08Tests
{
    private static readonly DateTimeOffset T0 = new(2026, 12, 25, 8, 0, 0, TimeSpan.Zero);

    private static Workspace Ws(string id, string name, int sort = 0, bool hidden = false) =>
        new() { Id = id, Name = name, Path = @"D:\" + id, SortOrder = sort, Hidden = hidden };

    [Fact]
    public void V2DatabaseUpgradesToV3AndKeepsWorkspaces()
    {
        using var dir = new TempDir();
        var file = Path.Combine(dir.Path, "old.sqlite");
        using (var connection = new SqliteConnection(new SqliteConnectionStringBuilder { DataSource = file, Pooling = false }.ToString()))
        {
            connection.Open();
            connection.Execute("CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);");
            foreach (var m in HaiyinSchema.Migrations.Where(m => m.Version <= 2))
            {
                connection.Execute(m.Sql);
            }
            connection.Execute("INSERT INTO meta (key, value) VALUES ('schema_version', '2');");
            connection.Execute("INSERT INTO workspaces (id, name, path, updated_at) VALUES ('w', '旧', 'D:\\old', '2026-12-01T00:00:00.0000000+00:00');");
        }

        using var db = HaiyinDb.Open(file);

        Assert.Equal(HaiyinDb.LatestSchemaVersion, db.SchemaVersion);
        var ws = new WorkspaceStore(db).Get("w")!;
        Assert.Equal("旧", ws.Name);
        Assert.Null(ws.PreferredTool);
        Assert.Null(ws.LastTool);
    }

    [Fact]
    public void PreferredAndLastToolRoundTripAndSuggestPreferredFirst()
    {
        using var t = new TestDb();
        var store = new WorkspaceStore(t.Db, new FakeClock(T0));
        store.Upsert(Ws("w", "W") with { Icon = "code", Color = "teal", Note = "备注", PreferredTool = SessionTool.Agy });

        Assert.True(store.UpdateLastTool("w", SessionTool.Claude));
        Assert.False(store.UpdateLastTool("missing", SessionTool.Claude));

        var got = store.Get("w")!;
        Assert.Equal(SessionTool.Agy, got.PreferredTool);
        Assert.Equal(SessionTool.Claude, got.LastTool);
        Assert.Equal(SessionTool.Agy, got.SuggestedTool);
        Assert.Equal(SessionTool.Claude, (got with { PreferredTool = null }).SuggestedTool);

        // 编辑保存（Upsert 整条）不丢最近工具
        store.Upsert(got with { Name = "中文名", PreferredTool = null });
        Assert.Equal(SessionTool.Claude, store.Get("w")!.LastTool);
        Assert.Null(store.Get("w")!.PreferredTool);
    }

    [Fact]
    public void ReorderAndResetSortOrder()
    {
        using var t = new TestDb();
        var store = new WorkspaceStore(t.Db);
        foreach (var w in new[] { Ws("a", "甲"), Ws("b", "乙"), Ws("c", "丙"), Ws("h", "藏", hidden: true) })
        {
            store.Upsert(w);
        }

        store.Reorder(["c", "a", "b"]);
        Assert.Equal(["c", "a", "b"], store.List().Select(w => w.Id));
        Assert.Equal(0, store.Get("h")!.SortOrder);

        var moved = WorkspaceLook.Move(WorkspaceGroups.Sort(store.List()), "b", -1);
        Assert.Equal(["c", "b", "a"], moved);
        store.Reorder(moved);
        Assert.Equal(["c", "b", "a"], store.List().Select(w => w.Id));

        store.ResetSortOrder();
        Assert.All(store.List(includeHidden: true), w => Assert.Equal(0, w.SortOrder));
    }

    [Fact]
    public void HideRestoreAndDeleteKeepsSessionsUnbound()
    {
        using var t = new TestDb();
        using var dir = new TempDir();
        var store = new WorkspaceStore(t.Db);
        var sessions = new SessionStore(t.Db);
        var ws = store.Upsert(new Workspace { Id = "w", Name = "W", Path = dir.Path });
        sessions.Upsert(new Session { Id = "s", Tool = SessionTool.Claude, WorkspaceId = "w", Cwd = dir.Path });

        store.Upsert(ws with { Hidden = true });
        Assert.Empty(store.List());
        store.Upsert(store.Get("w")! with { Hidden = false });
        Assert.Single(store.List());

        Assert.True(store.Delete("w"));
        Assert.Null(sessions.Get("s")!.WorkspaceId);
        Assert.True(Directory.Exists(dir.Path));
    }

    [Fact]
    public void SortIsManualOrderThenNameThenId()
    {
        var sorted = WorkspaceGroups.Sort([Ws("z", "B", sort: 0), Ws("y", "A", sort: 0), Ws("x", "C", sort: -1), Ws("w", "A", sort: 0)]);
        Assert.Equal(["x", "w", "y", "z"], sorted.Select(w => w.Id));
    }

    [Theory]
    [InlineData(-1, new[] { "b", "a", "c" })]
    [InlineData(1, new[] { "a", "c", "b" })]
    public void MoveSwapsWithNeighbour(int delta, string[] expected)
    {
        Assert.Equal(expected, WorkspaceLook.Move([Ws("a", "A"), Ws("b", "B"), Ws("c", "C")], "b", delta));
    }

    [Fact]
    public void MoveAtEdgeOrUnknownKeepsOrder()
    {
        Workspace[] list = [Ws("a", "A"), Ws("b", "B")];
        Assert.Equal(["a", "b"], WorkspaceLook.Move(list, "a", -1));
        Assert.Equal(["a", "b"], WorkspaceLook.Move(list, "b", 1));
        Assert.Equal(["a", "b"], WorkspaceLook.Move(list, "x", 1));
    }

    [Theory]
    [InlineData("  海印  ", @"D:\Code\haiyin", "海印")]
    [InlineData("", @"D:\Code\haiyin\", "haiyin")]
    [InlineData(null, @"D:\", @"D:\")]
    public void NameFallsBackToFolder(string? name, string path, string expected)
    {
        Assert.Equal(expected, WorkspaceLook.NameOrFolder(name, path));
    }

    [Fact]
    public void LookFallsBackForUnknownKeys()
    {
        Assert.Equal("\uE943", WorkspaceLook.GlyphOf("code"));
        Assert.Equal(WorkspaceLook.DefaultGlyph, WorkspaceLook.GlyphOf(null));
        Assert.Equal(WorkspaceLook.DefaultGlyph, WorkspaceLook.GlyphOf("不存在"));
        Assert.Equal("#14A3A3", WorkspaceLook.HexOf("teal"));
        Assert.Null(WorkspaceLook.HexOf(null));
        Assert.Equal(WorkspaceLook.Icons.Count, WorkspaceLook.Icons.Select(i => i.Key).Distinct().Count());
    }
}
