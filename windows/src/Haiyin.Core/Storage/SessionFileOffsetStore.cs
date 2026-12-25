using System.Text.Json;
using Haiyin.Core.Transcripts;

namespace Haiyin.Core.Storage;

/// <summary>某个会话文件的 token 索引进度：读到的字节偏移、当时的大小与修改时间、最后一条用量（续读去重用）。</summary>
public sealed record SessionFileOffset(string FilePath, long Offset, long FileSize, long MtimeTicks, TokenUsageParser.TokenTail? Tail, string? Project);

/// <summary><c>session_file_offsets</c> 表（W11）。</summary>
public sealed class SessionFileOffsetStore(HaiyinDb db, TimeProvider? clock = null)
{
    private readonly HaiyinDb _db = db ?? throw new ArgumentNullException(nameof(db));
    private readonly TimeProvider _clock = clock ?? TimeProvider.System;

    public SessionFileOffset? Get(string filePath)
    {
        using var connection = _db.OpenConnection();
        using var command = connection.Command(
            "SELECT file_path, offset, file_size, mtime_ticks, tail_json, project FROM session_file_offsets WHERE file_path = $f COLLATE NOCASE;",
            ("$f", filePath));
        using var reader = command.ExecuteReader();
        if (!reader.Read())
        {
            return null;
        }
        TokenUsageParser.TokenTail? tail = null;
        if (reader.GetStringOrNull(4) is { Length: > 0 } json)
        {
            try
            {
                tail = JsonSerializer.Deserialize<TokenUsageParser.TokenTail>(json);
            }
            catch (JsonException)
            {
                tail = null;
            }
        }
        return new SessionFileOffset(reader.GetString(0), reader.GetInt64(1), reader.GetInt64(2), reader.GetInt64(3), tail, reader.GetStringOrNull(5));
    }

    public void Save(SessionFileOffset offset)
    {
        ArgumentNullException.ThrowIfNull(offset);
        using var connection = _db.OpenConnection();
        connection.Execute(
            """
            INSERT INTO session_file_offsets (file_path, offset, file_size, mtime_ticks, tail_json, project, updated_at)
            VALUES ($f, $o, $s, $m, $t, $p, $u)
            ON CONFLICT(file_path) DO UPDATE SET offset = excluded.offset, file_size = excluded.file_size,
              mtime_ticks = excluded.mtime_ticks, tail_json = excluded.tail_json, project = excluded.project, updated_at = excluded.updated_at;
            """,
            ("$f", offset.FilePath), ("$o", offset.Offset), ("$s", offset.FileSize), ("$m", offset.MtimeTicks),
            ("$t", offset.Tail is null ? null : JsonSerializer.Serialize(offset.Tail)), ("$p", offset.Project),
            ("$u", SqliteExtensions.FormatTime(_clock.GetUtcNow())));
    }
}
