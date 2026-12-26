using Haiyin.Core.Storage;
using Microsoft.Data.Sqlite;

namespace Haiyin.Core.Tests;

public class HaiyinDbTests
{
    private static readonly string[] ExpectedTables =
        ["meta", "roles", "session_daily_tokens", "session_file_offsets", "sessions", "settings", "skills", "wechat_memories", "workspaces"];

    [Fact]
    public void OpenCreatesDatabaseInWalModeWithForeignKeys()
    {
        using var t = new TestDb();

        Assert.True(File.Exists(t.Paths.Database));
        Assert.Equal("wal", t.Db.JournalMode);
        Assert.True(t.Db.ForeignKeysEnabled);
    }

    [Fact]
    public void OpenCreatesAllFirstVersionTables()
    {
        using var t = new TestDb();

        Assert.Equal(ExpectedTables, ListTables(t.Db));
        Assert.Equal(HaiyinDb.LatestSchemaVersion, t.Db.SchemaVersion);
        Assert.Equal(5, HaiyinDb.LatestSchemaVersion);
    }

    [Fact]
    public void SessionDailyTokensHasSyncColumns()
    {
        using var t = new TestDb();
        using var connection = t.Db.OpenConnection();
        using var command = connection.CreateCommand();
        command.CommandText = "SELECT name FROM pragma_table_info('session_daily_tokens') ORDER BY cid;";
        var columns = new List<string>();
        using (var reader = command.ExecuteReader())
        {
            while (reader.Read())
            {
                columns.Add(reader.GetString(0));
            }
        }

        Assert.Equal(
            ["session_file", "day", "project", "model", "source", "tokens_in", "tokens_out",
             "tokens_cache_read", "tokens_cache_write", "requests", "updated_at"],
            columns);
    }

    [Fact]
    public void ReopeningIsIdempotentAndKeepsData()
    {
        using var dir = new TempDir();
        var paths = new HaiyinPaths(dir.Path);

        using (var first = HaiyinDb.Open(paths))
        {
            new SettingsStore(first).Set("k", "v");
        }

        using var second = HaiyinDb.Open(paths);
        using var third = HaiyinDb.Open(paths.Database);

        Assert.Equal("v", new SettingsStore(third).Get("k"));
        Assert.Equal(HaiyinDb.LatestSchemaVersion, third.SchemaVersion);
        Assert.Equal(ExpectedTables, ListTables(third));
        Assert.Equal("wal", third.JournalMode);
    }

    [Fact]
    public void OpenRefusesNewerSchemaVersion()
    {
        using var dir = new TempDir();
        var file = Path.Combine(dir.Path, "haiyin.sqlite");
        using (var db = HaiyinDb.Open(file))
        using (var connection = db.OpenConnection())
        using (var command = connection.CreateCommand())
        {
            command.CommandText = "UPDATE meta SET value = '999' WHERE key = 'schema_version';";
            command.ExecuteNonQuery();
        }

        var ex = Assert.Throws<InvalidOperationException>(() => HaiyinDb.Open(file));
        Assert.Contains("999", ex.Message, StringComparison.Ordinal);
    }

    [Fact]
    public void ForeignKeysAreEnforced()
    {
        using var t = new TestDb();
        using var connection = t.Db.OpenConnection();
        using var command = connection.CreateCommand();
        command.CommandText =
            "INSERT INTO sessions (id, tool, workspace_id, cwd, created_at, updated_at) VALUES ('s', 'claude', 'missing', 'C:\\', 'x', 'x');";

        var ex = Assert.Throws<SqliteException>(() => command.ExecuteNonQuery());
        Assert.Contains("FOREIGN KEY", ex.Message, StringComparison.OrdinalIgnoreCase);
    }

    [Fact]
    public void ToolColumnOnlyAcceptsClaudeOrAgy()
    {
        using var t = new TestDb();
        using var connection = t.Db.OpenConnection();
        using var command = connection.CreateCommand();
        command.CommandText =
            "INSERT INTO sessions (id, tool, cwd, created_at, updated_at) VALUES ('s', 'codex', 'C:\\', 'x', 'x');";

        Assert.Throws<SqliteException>(() => command.ExecuteNonQuery());
    }

    [Fact]
    public void DisposeReleasesFileSoDirectoryCanBeDeleted()
    {
        var dir = Path.Combine(Path.GetTempPath(), "haiyin-tests", Guid.NewGuid().ToString("N"));
        using (var db = HaiyinDb.Open(new HaiyinPaths(dir)))
        {
            new SettingsStore(db).Set("k", "v");
        }

        Directory.Delete(dir, recursive: true);

        Assert.False(Directory.Exists(dir));
    }

    private static List<string> ListTables(HaiyinDb db)
    {
        using var connection = db.OpenConnection();
        using var command = connection.CreateCommand();
        command.CommandText = "SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name;";
        var tables = new List<string>();
        using var reader = command.ExecuteReader();
        while (reader.Read())
        {
            tables.Add(reader.GetString(0));
        }
        return tables;
    }
}
