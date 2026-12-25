using System.Text.Json;
using Haiyin.Core.Storage;

namespace Haiyin.Core.WeChat;

/// <summary>群名记忆：按聊天名记住上次的技能、会话，以及已交给 AI 的 md 字节偏移与附件清单。</summary>
public sealed record WeChatMemory
{
    public required string Chat { get; init; }
    public string? SkillId { get; init; }
    public string? SessionId { get; init; }
    public long LastFileOffset { get; init; }
    /// <summary>已交付的消息条数（按微信流消息头计）；为 null 时只能退回字节偏移。</summary>
    public int? LastMessageCount { get; init; }
    public IReadOnlyList<string> LastFiles { get; init; } = [];
    public DateTimeOffset UpdatedAt { get; init; }
}

public sealed class WeChatMemoryStore(HaiyinDb db, TimeProvider? clock = null)
{
    private readonly HaiyinDb _db = db ?? throw new ArgumentNullException(nameof(db));
    private readonly TimeProvider _clock = clock ?? TimeProvider.System;

    public WeChatMemory? Get(string chat)
    {
        using var connection = _db.OpenConnection();
        using var cmd = connection.CreateCommand();
        cmd.CommandText = "SELECT chat_name, skill_id, session_id, last_file_offset, last_files_json, updated_at, last_message_count FROM wechat_memories WHERE chat_name = $chat";
        cmd.Parameters.AddWithValue("$chat", chat);
        using var r = cmd.ExecuteReader();
        return r.Read() ? Read(r) : null;
    }

    public IReadOnlyList<WeChatMemory> List()
    {
        using var connection = _db.OpenConnection();
        using var cmd = connection.CreateCommand();
        cmd.CommandText = "SELECT chat_name, skill_id, session_id, last_file_offset, last_files_json, updated_at, last_message_count FROM wechat_memories";
        using var r = cmd.ExecuteReader();
        var list = new List<WeChatMemory>();
        while (r.Read())
        {
            list.Add(Read(r));
        }
        return list;
    }

    /// <summary>写入记忆；技能 / 会话已被删掉时自动置空，不因外键失败。</summary>
    public WeChatMemory Upsert(WeChatMemory memory)
    {
        ArgumentNullException.ThrowIfNull(memory);
        var saved = memory with { UpdatedAt = _clock.GetUtcNow() };
        using var connection = _db.OpenConnection();
        connection.Execute(
            """
            INSERT INTO wechat_memories (chat_name, skill_id, session_id, last_file_offset, last_files_json, updated_at, last_message_count)
            VALUES ($chat,
                    (SELECT id FROM skills WHERE id = $skill),
                    (SELECT id FROM sessions WHERE id = $session),
                    $offset, $files, $updated, $count)
            ON CONFLICT(chat_name) DO UPDATE SET skill_id = excluded.skill_id, session_id = excluded.session_id,
              last_file_offset = excluded.last_file_offset, last_files_json = excluded.last_files_json, updated_at = excluded.updated_at,
              last_message_count = excluded.last_message_count;
            """,
            ("$chat", saved.Chat), ("$skill", (object?)saved.SkillId ?? DBNull.Value), ("$session", (object?)saved.SessionId ?? DBNull.Value),
            ("$offset", saved.LastFileOffset), ("$files", JsonSerializer.Serialize(saved.LastFiles)),
            ("$updated", SqliteExtensions.FormatTime(saved.UpdatedAt)), ("$count", saved.LastMessageCount));
        return Get(saved.Chat) ?? saved;
    }

    private static WeChatMemory Read(Microsoft.Data.Sqlite.SqliteDataReader r)
    {
        IReadOnlyList<string> files;
        try
        {
            files = JsonSerializer.Deserialize<List<string>>(r.GetString(4)) ?? [];
        }
        catch (JsonException)
        {
            files = [];
        }
        return new WeChatMemory
        {
            Chat = r.GetString(0),
            SkillId = r.IsDBNull(1) ? null : r.GetString(1),
            SessionId = r.IsDBNull(2) ? null : r.GetString(2),
            LastFileOffset = r.GetInt64(3),
            LastFiles = files,
            UpdatedAt = SqliteExtensions.ParseTime(r.GetString(5)),
            LastMessageCount = r.IsDBNull(6) ? null : r.GetInt32(6),
        };
    }
}

/// <summary>收件记录：每单追加一行到 <c>~/.haiyin/inbox-log.jsonl</c>（不往微信流文件夹里写东西）。</summary>
public static class InboxLog
{
    public sealed record Entry(
        string Source, string Chat, string? Agent, IReadOnlyList<string> Files, DateTimeOffset ReceivedAt,
        WeChatMeta? Meta, string? Skill, string? SkillSource, string? Workspace, string? SessionMode, string? SessionId);

    private static readonly object Gate = new();

    public static void Append(string path, Entry entry)
    {
        var line = InboxJson.Serialize(entry).Replace("\r", "", StringComparison.Ordinal).Replace("\n", " ", StringComparison.Ordinal);
        lock (Gate)
        {
            Directory.CreateDirectory(Path.GetDirectoryName(path)!);
            File.AppendAllText(path, line + "\n");
        }
    }
}
