using Haiyin.Core.Models;
using Haiyin.Core.Storage;
using Microsoft.Data.Sqlite;

namespace Haiyin.Core.Tests;

/// <summary>W10：数据库导出 / 导入与全局默认工具。</summary>
public class W10Tests
{
    private static readonly DateTimeOffset T0 = new(2026, 12, 25, 8, 0, 0, TimeSpan.Zero);

    private static void Seed(HaiyinDb db, string tag)
    {
        new WorkspaceStore(db).Upsert(new Workspace { Id = "w-" + tag, Name = "工作区" + tag, Path = @"D:\" + tag, PreferredTool = SessionTool.Agy });
        new SessionStore(db).Upsert(new Session { Id = "s-" + tag, Title = "会话" + tag, Tool = SessionTool.Claude, WorkspaceId = "w-" + tag, Cwd = @"D:\" + tag, Status = SessionStatus.Working });
        new SkillStore(db).Upsert(new SkillRecord { Id = "k-" + tag, Name = "技能" + tag, Path = @"D:\skills\" + tag });
        var settings = new SettingsStore(db);
        settings.Set(SettingKeys.Appearance, "dark");
        settings.Set(SettingKeys.ZongchiSyncCursor, "2026-12-25T00:00:00Z");
        settings.Set(SettingKeys.ZongchiLastSyncAt, "2026-12-25T00:00:00Z");
    }

    [Fact]
    public void ExportIsCleanSingleFileWithoutMachineStateAndOnlineStatus()
    {
        using var t = new TestDb();
        using var dir = new TempDir();
        Seed(t.Db, "A");
        var file = Path.Combine(dir.Path, "备份", "haiyin-备份.sqlite");

        DatabaseBackup.Export(t.Db, file);

        Assert.True(File.Exists(file));
        Assert.False(File.Exists(file + "-wal"));
        Assert.False(File.Exists(file + ".tmp"));
        Assert.Equal(HaiyinDb.LatestSchemaVersion, DatabaseBackup.Validate(file));
        using var exported = HaiyinDb.Open(file);
        Assert.Equal(SessionStatus.Offline, new SessionStore(exported).Get("s-A")!.Status);
        var settings = new SettingsStore(exported);
        Assert.Equal("dark", settings.Get(SettingKeys.Appearance));
        Assert.Null(settings.Get(SettingKeys.ZongchiSyncCursor));
        Assert.Null(settings.Get(SettingKeys.ZongchiLastSyncAt));
        // 原库不受影响
        Assert.Equal(SessionStatus.Working, new SessionStore(t.Db).Get("s-A")!.Status);
        Assert.Throws<ArgumentException>(() => DatabaseBackup.Export(t.Db, t.Db.FilePath));
    }

    [Fact]
    public void ImportReplacesDataKeepsBakAndResetsSessionsOffline()
    {
        using var source = new TestDb();
        using var target = new TestDb();
        using var dir = new TempDir();
        Seed(source.Db, "A");
        Seed(target.Db, "B");
        var file = Path.Combine(dir.Path, "a.sqlite");
        DatabaseBackup.Export(source.Db, file);
        new SessionStore(target.Db).UpdateStatus("s-B", SessionStatus.Waiting);

        var result = DatabaseBackup.Import(target.Db, file, T0);

        Assert.Equal((1, 1, 1), (result.Workspaces, result.Sessions, result.Skills));
        Assert.Equal(HaiyinDb.LatestSchemaVersion, result.SourceVersion);
        Assert.Equal("工作区A", new WorkspaceStore(target.Db).Get("w-A")!.Name);
        Assert.Equal(SessionTool.Agy, new WorkspaceStore(target.Db).Get("w-A")!.PreferredTool);
        Assert.Null(new WorkspaceStore(target.Db).Get("w-B"));
        Assert.All(new SessionStore(target.Db).List(), s => Assert.Equal(SessionStatus.Offline, s.Status));
        Assert.NotNull(new SkillStore(target.Db).Get("k-A"));
        Assert.Equal("wal", target.Db.JournalMode);

        // 导入前的库完整备份在 .bak 里
        Assert.True(File.Exists(result.BackupPath));
        Assert.Contains("导入前-", result.BackupPath, StringComparison.Ordinal);
        using var bak = HaiyinDb.Open(result.BackupPath);
        Assert.Equal("工作区B", new WorkspaceStore(bak).Get("w-B")!.Name);
        Assert.Equal(SessionStatus.Waiting, new SessionStore(bak).Get("s-B")!.Status);
    }

    [Fact]
    public void ImportUpgradesOlderBackup()
    {
        using var target = new TestDb();
        using var dir = new TempDir();
        var file = Path.Combine(dir.Path, "v2.sqlite");
        using (var c = new SqliteConnection(new SqliteConnectionStringBuilder { DataSource = file, Pooling = false }.ToString()))
        {
            c.Open();
            c.Execute("CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);");
            foreach (var m in HaiyinSchema.Migrations.Where(m => m.Version <= 2))
            {
                c.Execute(m.Sql);
            }
            c.Execute("INSERT INTO meta (key, value) VALUES ('schema_version', '2');");
            c.Execute("INSERT INTO workspaces (id, name, path, updated_at) VALUES ('old', '旧工作区', 'D:\\old', '2026-12-01T00:00:00.0000000+00:00');");
        }

        var result = DatabaseBackup.Import(target.Db, file, T0);

        Assert.Equal(2, result.SourceVersion);
        Assert.Equal(HaiyinDb.LatestSchemaVersion, target.Db.SchemaVersion);
        Assert.Null(new WorkspaceStore(target.Db).Get("old")!.PreferredTool);
    }

    [Fact]
    public void ValidateRejectsNonHaiyinAndNewerFiles()
    {
        using var dir = new TempDir();
        var text = Path.Combine(dir.Path, "note.sqlite");
        File.WriteAllText(text, "不是数据库");
        Assert.Throws<InvalidDataException>(() => DatabaseBackup.Validate(text));
        Assert.Throws<InvalidDataException>(() => DatabaseBackup.Validate(Path.Combine(dir.Path, "missing.sqlite")));

        var other = Path.Combine(dir.Path, "other.sqlite");
        using (var c = new SqliteConnection(new SqliteConnectionStringBuilder { DataSource = other, Pooling = false }.ToString()))
        {
            c.Open();
            c.Execute("CREATE TABLE notes (id INTEGER);");
        }
        Assert.Contains("不是海印", Assert.Throws<InvalidDataException>(() => DatabaseBackup.Validate(other)).Message, StringComparison.Ordinal);

        using var t = new TestDb();
        var newer = Path.Combine(dir.Path, "newer.sqlite");
        DatabaseBackup.Export(t.Db, newer);
        using (var c = new SqliteConnection(new SqliteConnectionStringBuilder { DataSource = newer, Pooling = false }.ToString()))
        {
            c.Open();
            c.Execute("UPDATE meta SET value = '99' WHERE key = 'schema_version';");
        }
        Assert.Contains("升级海印", Assert.Throws<InvalidDataException>(() => DatabaseBackup.Validate(newer)).Message, StringComparison.Ordinal);

        // 校验失败时当前库原封不动
        Seed(t.Db, "C");
        Assert.Throws<InvalidDataException>(() => DatabaseBackup.Import(t.Db, newer, T0));
        Assert.NotNull(new WorkspaceStore(t.Db).Get("w-C"));
    }

    [Fact]
    public void DefaultToolFallsBackToClaude()
    {
        using var t = new TestDb();
        var settings = new SettingsStore(t.Db);
        Assert.Equal(SessionTool.Claude, settings.GetDefaultTool());
        settings.SetDefaultTool(SessionTool.Agy);
        Assert.Equal(SessionTool.Agy, settings.GetDefaultTool());
        settings.Set(SettingKeys.DefaultTool, "codex");
        Assert.Equal(SessionTool.Claude, settings.GetDefaultTool());
    }
}
