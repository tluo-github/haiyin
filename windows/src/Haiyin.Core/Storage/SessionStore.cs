using Haiyin.Core.Models;
using Microsoft.Data.Sqlite;

namespace Haiyin.Core.Storage;

public sealed class SessionStore(HaiyinDb db, TimeProvider? clock = null)
{
    private const string Columns =
        "id, title, tool, workspace_id, cwd, cli_session_id, transcript_path, status, wechat_chat_name, created_at, updated_at, role_id, account";

    private readonly HaiyinDb _db = db ?? throw new ArgumentNullException(nameof(db));
    private readonly TimeProvider _clock = clock ?? TimeProvider.System;

    /// <summary>新增或按 id 覆盖；<c>CreatedAt</c> 只在首次写入时记录，之后保持不变。</summary>
    public Session Upsert(Session session)
    {
        ArgumentNullException.ThrowIfNull(session);
        var now = _clock.GetUtcNow();
        using var connection = _db.OpenConnection();
        connection.Execute(
            $"""
            INSERT INTO sessions ({Columns})
            VALUES ($id, $title, $tool, $ws, $cwd, $cli, $transcript, $status, $wechat, $now, $now, $role, $account)
            ON CONFLICT(id) DO UPDATE SET
              title = excluded.title, tool = excluded.tool, workspace_id = excluded.workspace_id,
              cwd = excluded.cwd, cli_session_id = excluded.cli_session_id,
              transcript_path = excluded.transcript_path, status = excluded.status,
              wechat_chat_name = excluded.wechat_chat_name, role_id = excluded.role_id,
              account = excluded.account, updated_at = excluded.updated_at;
            """,
            ("$id", session.Id), ("$title", session.Title), ("$tool", session.Tool.ToWire()),
            ("$ws", session.WorkspaceId), ("$cwd", session.Cwd), ("$cli", session.CliSessionId),
            ("$transcript", session.TranscriptPath), ("$status", session.Status),
            ("$wechat", session.WechatChatName), ("$role", session.RoleId), ("$account", session.Account), ("$now", SqliteExtensions.FormatTime(now)));
        return Get(session.Id) ?? throw new InvalidOperationException($"会话写入后读不到：{session.Id}");
    }

    /// <summary>只改状态并刷新 <c>updated_at</c>；会话不存在返回 false。</summary>
    public bool UpdateStatus(string id, string status)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(status);
        using var connection = _db.OpenConnection();
        return connection.Execute(
            "UPDATE sessions SET status = $status, updated_at = $now WHERE id = $id;",
            ("$status", status), ("$now", SqliteExtensions.FormatTime(_clock.GetUtcNow())), ("$id", id)) > 0;
    }

    /// <summary>改标题（左栏重命名）；不刷新 <c>updated_at</c>，免得离线列表顺序跳动。会话不存在返回 false。</summary>
    public bool UpdateTitle(string id, string title)
    {
        ArgumentNullException.ThrowIfNull(title);
        using var connection = _db.OpenConnection();
        return connection.Execute("UPDATE sessions SET title = $title WHERE id = $id;", ("$title", title.Trim()), ("$id", id)) > 0;
    }

    /// <summary>改归属工作区（微信流收口）；不刷新 <c>updated_at</c>。会话不存在返回 false。</summary>
    public bool UpdateWorkspace(string id, string? workspaceId)
    {
        using var connection = _db.OpenConnection();
        return connection.Execute("UPDATE sessions SET workspace_id = $ws WHERE id = $id;", ("$ws", workspaceId), ("$id", id)) > 0;
    }

    /// <summary>换 Claude 账号（null = 主账号）；不刷新 <c>updated_at</c>。会话不存在返回 false。</summary>
    public bool UpdateAccount(string id, string? account)
    {
        using var connection = _db.OpenConnection();
        return connection.Execute("UPDATE sessions SET account = $account WHERE id = $id;", ("$account", account), ("$id", id)) > 0;
    }

    public Session? Get(string id)
    {
        using var connection = _db.OpenConnection();
        using var command = connection.Command($"SELECT {Columns} FROM sessions WHERE id = $id;", ("$id", id));
        return ReadAll(command).FirstOrDefault();
    }

    /// <summary>全部会话，最近更新的在前。</summary>
    public IReadOnlyList<Session> List()
    {
        using var connection = _db.OpenConnection();
        using var command = connection.Command($"SELECT {Columns} FROM sessions ORDER BY updated_at DESC, id;");
        return ReadAll(command);
    }

    /// <summary>某工作区下的会话，最近更新的在前。</summary>
    public IReadOnlyList<Session> ListByWorkspace(string workspaceId)
    {
        using var connection = _db.OpenConnection();
        using var command = connection.Command(
            $"SELECT {Columns} FROM sessions WHERE workspace_id = $ws ORDER BY updated_at DESC, id;",
            ("$ws", workspaceId));
        return ReadAll(command);
    }

    public bool Delete(string id)
    {
        using var connection = _db.OpenConnection();
        return connection.Execute("DELETE FROM sessions WHERE id = $id;", ("$id", id)) > 0;
    }

    private static List<Session> ReadAll(SqliteCommand command)
    {
        var list = new List<Session>();
        using var reader = command.ExecuteReader();
        while (reader.Read())
        {
            list.Add(new Session
            {
                Id = reader.GetString(0),
                Title = reader.GetString(1),
                Tool = SessionTools.Parse(reader.GetString(2)),
                WorkspaceId = reader.GetStringOrNull(3),
                Cwd = reader.GetString(4),
                CliSessionId = reader.GetStringOrNull(5),
                TranscriptPath = reader.GetStringOrNull(6),
                Status = reader.GetString(7),
                WechatChatName = reader.GetStringOrNull(8),
                CreatedAt = SqliteExtensions.ParseTime(reader.GetString(9)),
                UpdatedAt = SqliteExtensions.ParseTime(reader.GetString(10)),
                RoleId = reader.GetStringOrNull(11),
                Account = reader.GetStringOrNull(12),
            });
        }
        return list;
    }
}
