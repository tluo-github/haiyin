using Microsoft.Data.Sqlite;

namespace Haiyin.Core.Storage;

/// <summary>某会话文件某天某模型的 token 用量（<c>session_daily_tokens</c> 一行）。</summary>
public sealed record DailyTokenUsage
{
    /// <summary>会话 JSONL 的本机路径（只留本地，绝不上传）。</summary>
    public required string SessionFile { get; init; }
    /// <summary>本机时区日期 <c>yyyy-MM-dd</c>。</summary>
    public required string Day { get; init; }
    public string Project { get; init; } = "";
    public string Model { get; init; } = "";
    /// <summary><c>claude</c> 或 <c>agy</c>。</summary>
    public required string Source { get; init; }
    public long TokensIn { get; init; }
    public long TokensOut { get; init; }
    public long TokensCacheRead { get; init; }
    public long TokensCacheWrite { get; init; }
    public long Requests { get; init; }
    /// <summary>由 Store 写入时自动刷新，作为同步游标。</summary>
    public DateTimeOffset UpdatedAt { get; init; }
}

public sealed class DailyTokenStore(HaiyinDb db, TimeProvider? clock = null)
{
    private const string Columns =
        "session_file, day, project, model, source, tokens_in, tokens_out, tokens_cache_read, tokens_cache_write, requests, updated_at";

    private readonly HaiyinDb _db = db ?? throw new ArgumentNullException(nameof(db));
    private readonly TimeProvider _clock = clock ?? TimeProvider.System;

    /// <summary>按 (会话文件, 日期, 模型) 覆盖写入，刷新 <c>updated_at</c>。</summary>
    public DailyTokenUsage Upsert(DailyTokenUsage usage)
    {
        ArgumentNullException.ThrowIfNull(usage);
        var saved = usage with { UpdatedAt = _clock.GetUtcNow() };
        using var connection = _db.OpenConnection();
        connection.Execute(
            $"""
            INSERT INTO session_daily_tokens ({Columns})
            VALUES ($file, $day, $project, $model, $source, $in, $out, $cr, $cw, $req, $updated)
            ON CONFLICT(session_file, day, model) DO UPDATE SET
              project = excluded.project, source = excluded.source, tokens_in = excluded.tokens_in,
              tokens_out = excluded.tokens_out, tokens_cache_read = excluded.tokens_cache_read,
              tokens_cache_write = excluded.tokens_cache_write, requests = excluded.requests,
              updated_at = excluded.updated_at;
            """,
            ("$file", saved.SessionFile), ("$day", saved.Day), ("$project", saved.Project), ("$model", saved.Model),
            ("$source", saved.Source), ("$in", saved.TokensIn), ("$out", saved.TokensOut),
            ("$cr", saved.TokensCacheRead), ("$cw", saved.TokensCacheWrite), ("$req", saved.Requests),
            ("$updated", SqliteExtensions.FormatTime(saved.UpdatedAt)));
        return saved;
    }

    /// <summary>
    /// 用一个会话文件重新算出的全部行替换它在库里的行：数值没变的行不动（不刷新 updated_at，避免重复上报），
    /// 变了或新增的行写入，库里多出来的行删除。返回写入 + 删除的行数。
    /// </summary>
    public int ReplaceForFile(string sessionFile, IReadOnlyCollection<DailyTokenUsage> rows)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(sessionFile);
        ArgumentNullException.ThrowIfNull(rows);
        var existing = ListForFile(sessionFile).ToDictionary(r => (r.Day, r.Model));
        var changed = 0;
        var keep = new HashSet<(string Day, string Model)>();
        foreach (var row in rows.Select(r => r with { SessionFile = sessionFile }))
        {
            keep.Add((row.Day, row.Model));
            if (existing.TryGetValue((row.Day, row.Model), out var old) && SameValues(old, row))
            {
                continue;
            }
            Upsert(row);
            changed++;
        }
        using var connection = _db.OpenConnection();
        foreach (var stale in existing.Keys.Where(k => !keep.Contains(k)))
        {
            changed += connection.Execute(
                "DELETE FROM session_daily_tokens WHERE session_file = $file AND day = $day AND model = $model;",
                ("$file", sessionFile), ("$day", stale.Day), ("$model", stale.Model));
        }
        return changed;
    }

    public IReadOnlyList<DailyTokenUsage> ListForFile(string sessionFile)
    {
        using var connection = _db.OpenConnection();
        using var command = connection.Command(
            $"SELECT {Columns} FROM session_daily_tokens WHERE session_file = $file ORDER BY day, model;",
            ("$file", sessionFile));
        return ReadAll(command);
    }

    private static bool SameValues(DailyTokenUsage a, DailyTokenUsage b) =>
        a.Project == b.Project && a.Source == b.Source && a.TokensIn == b.TokensIn && a.TokensOut == b.TokensOut &&
        a.TokensCacheRead == b.TokensCacheRead && a.TokensCacheWrite == b.TokensCacheWrite && a.Requests == b.Requests;

    /// <summary>游标之后（不含）更新过的行，按更新时间升序；游标为空返回全部。</summary>
    public IReadOnlyList<DailyTokenUsage> ListUpdatedAfter(DateTimeOffset? cursor)
    {
        using var connection = _db.OpenConnection();
        using var command = connection.Command(
            $"""
            SELECT {Columns} FROM session_daily_tokens
            WHERE $cursor IS NULL OR updated_at > $cursor
            ORDER BY updated_at, session_file, day, model;
            """,
            ("$cursor", cursor is { } c ? SqliteExtensions.FormatTime(c) : null));
        return ReadAll(command);
    }

    private static List<DailyTokenUsage> ReadAll(SqliteCommand command)
    {
        var list = new List<DailyTokenUsage>();
        using var reader = command.ExecuteReader();
        while (reader.Read())
        {
            list.Add(new DailyTokenUsage
            {
                SessionFile = reader.GetString(0),
                Day = reader.GetString(1),
                Project = reader.GetString(2),
                Model = reader.GetString(3),
                Source = reader.GetString(4),
                TokensIn = reader.GetInt64(5),
                TokensOut = reader.GetInt64(6),
                TokensCacheRead = reader.GetInt64(7),
                TokensCacheWrite = reader.GetInt64(8),
                Requests = reader.GetInt64(9),
                UpdatedAt = SqliteExtensions.ParseTime(reader.GetString(10)),
            });
        }
        return list;
    }
}
