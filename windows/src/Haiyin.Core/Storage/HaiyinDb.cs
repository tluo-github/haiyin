using System.Globalization;
using Microsoft.Data.Sqlite;

namespace Haiyin.Core.Storage;

/// <summary>
/// 本地 SQLite 底座：WAL 模式、每个连接开外键约束、<c>meta</c> 表记结构版本并按序迁移（幂等）。
/// 每次操作开一个短连接（连接池复用），可多线程使用。
/// </summary>
public sealed class HaiyinDb : IDisposable
{
    public const string SchemaVersionKey = "schema_version";

    private readonly string _connectionString;

    private HaiyinDb(string filePath)
    {
        FilePath = filePath;
        _connectionString = new SqliteConnectionStringBuilder
        {
            DataSource = filePath,
            Mode = SqliteOpenMode.ReadWriteCreate,
            ForeignKeys = true,
            Pooling = true,
            DefaultTimeout = 30,
        }.ToString();
    }

    public string FilePath { get; }

    /// <summary>本程序认识的最新结构版本。</summary>
    public static int LatestSchemaVersion => HaiyinSchema.LatestVersion;

    /// <summary>在海印数据目录下打开（必要时创建）数据库。</summary>
    public static HaiyinDb Open(HaiyinPaths paths)
    {
        ArgumentNullException.ThrowIfNull(paths);
        paths.EnsureCreated();
        return Open(paths.Database);
    }

    /// <summary>打开（必要时创建）指定文件的数据库并迁移到最新结构。</summary>
    public static HaiyinDb Open(string filePath)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(filePath);
        var fullPath = Path.GetFullPath(filePath);
        var dir = Path.GetDirectoryName(fullPath);
        if (!string.IsNullOrEmpty(dir))
        {
            Directory.CreateDirectory(dir);
        }

        var db = new HaiyinDb(fullPath);
        try
        {
            db.Migrate();
            return db;
        }
        catch
        {
            db.Dispose();
            throw;
        }
    }

    public SqliteConnection OpenConnection()
    {
        var connection = new SqliteConnection(_connectionString);
        connection.Open();
        return connection;
    }

    /// <summary>当前日志模式（正常应为 <c>wal</c>）。</summary>
    public string JournalMode
    {
        get
        {
            using var connection = OpenConnection();
            return Convert.ToString(connection.Scalar("PRAGMA journal_mode;"), CultureInfo.InvariantCulture) ?? "";
        }
    }

    /// <summary>当前连接上外键约束是否开启。</summary>
    public bool ForeignKeysEnabled
    {
        get
        {
            using var connection = OpenConnection();
            return Convert.ToInt64(connection.Scalar("PRAGMA foreign_keys;"), CultureInfo.InvariantCulture) == 1;
        }
    }

    /// <summary>数据库里记录的结构版本。</summary>
    public int SchemaVersion
    {
        get
        {
            using var connection = OpenConnection();
            return ReadSchemaVersion(connection);
        }
    }

    /// <summary>把（被整库覆盖后的）当前库迁移到最新结构；结构比本程序新会抛异常。</summary>
    public void MigrateToLatest() => Migrate();

    private void Migrate()
    {
        using var connection = OpenConnection();
        // journal_mode 不能在事务里改；WAL 设置会持久写进数据库文件。
        connection.Execute("PRAGMA journal_mode=WAL;");
        connection.Execute("CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);");

        var current = ReadSchemaVersion(connection);
        if (current > LatestSchemaVersion)
        {
            throw new InvalidOperationException(
                $"数据库结构版本 {current} 高于本程序支持的 {LatestSchemaVersion}，请升级海印后再打开。");
        }

        foreach (var migration in HaiyinSchema.Migrations.Where(m => m.Version > current).OrderBy(m => m.Version))
        {
            using var transaction = connection.BeginTransaction();
            connection.Execute(migration.Sql);
            connection.Execute(
                "INSERT INTO meta (key, value) VALUES ($key, $value) ON CONFLICT(key) DO UPDATE SET value = excluded.value;",
                ("$key", SchemaVersionKey),
                ("$value", migration.Version.ToString(CultureInfo.InvariantCulture)));
            transaction.Commit();
        }
    }

    private static int ReadSchemaVersion(SqliteConnection connection)
    {
        var value = connection.Scalar("SELECT value FROM meta WHERE key = $key;", ("$key", SchemaVersionKey)) as string;
        return int.TryParse(value, NumberStyles.Integer, CultureInfo.InvariantCulture, out var version) ? version : 0;
    }

    /// <summary>清掉本库的池化连接，释放文件句柄。</summary>
    public void Dispose()
    {
        using var connection = new SqliteConnection(_connectionString);
        SqliteConnection.ClearPool(connection);
    }
}
