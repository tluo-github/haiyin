using System.Globalization;
using Haiyin.Core.Models;
using Microsoft.Data.Sqlite;

namespace Haiyin.Core.Storage;

/// <summary>导入结果：导入前的备份文件、导入库原来的结构版本与各表条数。</summary>
public sealed record DatabaseImportResult(string BackupPath, int SourceVersion, int Workspaces, int Sessions, int Skills);

/// <summary>
/// 数据库导出 / 导入（W10，跨机迁移与备份）：
/// <list type="bullet">
/// <item>导出用 SQLite Online Backup 生成干净单文件，只含数据库；DPAPI 凭据文件、hooks 状态等本机运行态不在库里，天然不带；
/// 库里与本机绑定的同步游标一并清掉，会话一律标为离线；</item>
/// <item>导入前校验是不是海印的库、结构版本是否不高于本程序，先把当前库备份成 <c>.bak</c>，
/// 再用 Online Backup 整库覆盖、迁移到最新结构，并把会话状态重置为离线。</item>
/// </list>
/// </summary>
public static class DatabaseBackup
{
    /// <summary>与本机绑定、不随备份走的设置键。</summary>
    public static readonly IReadOnlyList<string> MachineBoundSettings = [SettingKeys.ZongchiSyncCursor, SettingKeys.ZongchiLastSyncAt];

    private static readonly string[] RequiredTables = ["meta", "workspaces", "sessions", "skills", "settings"];

    /// <summary>导出到 <paramref name="targetPath"/>（已存在会被覆盖）。</summary>
    public static void Export(HaiyinDb db, string targetPath)
    {
        ArgumentNullException.ThrowIfNull(db);
        ArgumentException.ThrowIfNullOrWhiteSpace(targetPath);
        var full = Path.GetFullPath(targetPath);
        if (string.Equals(full, db.FilePath, StringComparison.OrdinalIgnoreCase))
        {
            throw new ArgumentException("不能导出到正在使用的数据库文件本身。", nameof(targetPath));
        }
        Directory.CreateDirectory(Path.GetDirectoryName(full)!);
        var temp = full + ".tmp";
        File.Delete(temp);
        using (var source = db.OpenConnection())
        using (var target = OpenFile(temp, SqliteOpenMode.ReadWriteCreate))
        {
            source.BackupDatabase(target);
            target.Execute("UPDATE sessions SET status = $offline;", ("$offline", SessionStatus.Offline));
            foreach (var key in MachineBoundSettings)
            {
                target.Execute("DELETE FROM settings WHERE key = $key;", ("$key", key));
            }
            // 单文件：从 WAL 切回 DELETE 模式，别人拿到只有一个 .sqlite
            target.Execute("PRAGMA journal_mode=DELETE;");
            target.Execute("VACUUM;");
        }
        File.Move(temp, full, overwrite: true);
    }

    /// <summary>校验备份文件：是海印的库、结构版本不高于本程序。返回它的结构版本；不合格抛 <see cref="InvalidDataException"/>。</summary>
    public static int Validate(string sourcePath)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(sourcePath);
        if (!File.Exists(sourcePath))
        {
            throw new InvalidDataException("备份文件不存在：" + sourcePath);
        }
        try
        {
            using var connection = OpenFile(sourcePath, SqliteOpenMode.ReadOnly);
            var tables = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            using (var command = connection.Command("SELECT name FROM sqlite_master WHERE type = 'table';"))
            using (var reader = command.ExecuteReader())
            {
                while (reader.Read())
                {
                    tables.Add(reader.GetString(0));
                }
            }
            var missing = RequiredTables.Where(t => !tables.Contains(t)).ToList();
            if (missing.Count > 0)
            {
                throw new InvalidDataException("这不是海印的数据库备份（缺少表：" + string.Join("、", missing) + "）。");
            }
            var value = connection.Scalar("SELECT value FROM meta WHERE key = $key;", ("$key", HaiyinDb.SchemaVersionKey)) as string;
            if (!int.TryParse(value, NumberStyles.Integer, CultureInfo.InvariantCulture, out var version) || version < 1)
            {
                throw new InvalidDataException("备份里没有有效的结构版本，无法导入。");
            }
            if (version > HaiyinDb.LatestSchemaVersion)
            {
                throw new InvalidDataException($"备份来自更新版本的海印（结构版本 {version}，本程序支持到 {HaiyinDb.LatestSchemaVersion}），请先升级海印再导入。");
            }
            return version;
        }
        catch (SqliteException ex)
        {
            throw new InvalidDataException("文件不是有效的 SQLite 数据库：" + ex.Message, ex);
        }
    }

    /// <summary>
    /// 导入：校验 → 当前库备份为 <c>haiyin.sqlite.导入前-时间.bak</c> → 整库覆盖 → 迁移到最新结构 → 会话全部离线。
    /// 调用方要先结束所有托管会话，导入后刷新界面。
    /// </summary>
    public static DatabaseImportResult Import(HaiyinDb db, string sourcePath, DateTimeOffset now)
    {
        ArgumentNullException.ThrowIfNull(db);
        var sourceVersion = Validate(sourcePath);
        if (string.Equals(Path.GetFullPath(sourcePath), db.FilePath, StringComparison.OrdinalIgnoreCase))
        {
            throw new InvalidDataException("选中的就是当前正在使用的数据库，不用导入。");
        }

        var backupPath = $"{db.FilePath}.导入前-{now.ToLocalTime().ToString("yyyyMMdd-HHmmss", CultureInfo.InvariantCulture)}.bak";
        using (var live = db.OpenConnection())
        {
            using (var backup = OpenFile(backupPath, SqliteOpenMode.ReadWriteCreate))
            {
                live.BackupDatabase(backup);
                backup.Execute("PRAGMA journal_mode=DELETE;");
            }
            using var source = OpenFile(sourcePath, SqliteOpenMode.ReadOnly);
            source.BackupDatabase(live);
            live.Execute("PRAGMA journal_mode=WAL;");
        }
        SqliteConnection.ClearAllPools();
        db.MigrateToLatest();
        using var connection = db.OpenConnection();
        connection.Execute("UPDATE sessions SET status = $offline;", ("$offline", SessionStatus.Offline));
        return new DatabaseImportResult(
            backupPath,
            sourceVersion,
            Count(connection, "workspaces"),
            Count(connection, "sessions"),
            Count(connection, "skills"));
    }

    private static int Count(SqliteConnection connection, string table) =>
        Convert.ToInt32(connection.Scalar($"SELECT COUNT(*) FROM {table};"), CultureInfo.InvariantCulture);

    private static SqliteConnection OpenFile(string path, SqliteOpenMode mode)
    {
        var connection = new SqliteConnection(new SqliteConnectionStringBuilder
        {
            DataSource = path,
            Mode = mode,
            Pooling = false,
        }.ToString());
        connection.Open();
        return connection;
    }
}
