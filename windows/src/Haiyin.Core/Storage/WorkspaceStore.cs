using Haiyin.Core.Models;
using Microsoft.Data.Sqlite;

namespace Haiyin.Core.Storage;

public sealed class WorkspaceStore(HaiyinDb db, TimeProvider? clock = null)
{
    private const string Columns = "id, name, path, icon, color, note, sort_order, hidden, updated_at, preferred_tool, last_tool";

    private readonly HaiyinDb _db = db ?? throw new ArgumentNullException(nameof(db));
    private readonly TimeProvider _clock = clock ?? TimeProvider.System;

    /// <summary>新增或按 id 覆盖，返回写入后的记录（<c>UpdatedAt</c> 已刷新）。路径重复（不分大小写）会抛 <see cref="SqliteException"/>。</summary>
    public Workspace Upsert(Workspace workspace)
    {
        ArgumentNullException.ThrowIfNull(workspace);
        var saved = workspace with { UpdatedAt = _clock.GetUtcNow() };
        using var connection = _db.OpenConnection();
        connection.Execute(
            $"""
            INSERT INTO workspaces ({Columns})
            VALUES ($id, $name, $path, $icon, $color, $note, $sort, $hidden, $updated, $preferred, $last)
            ON CONFLICT(id) DO UPDATE SET
              name = excluded.name, path = excluded.path, icon = excluded.icon, color = excluded.color,
              note = excluded.note, sort_order = excluded.sort_order, hidden = excluded.hidden,
              updated_at = excluded.updated_at, preferred_tool = excluded.preferred_tool, last_tool = excluded.last_tool;
            """,
            ("$id", saved.Id), ("$name", saved.Name), ("$path", saved.Path), ("$icon", saved.Icon),
            ("$color", saved.Color), ("$note", saved.Note), ("$sort", saved.SortOrder),
            ("$hidden", saved.Hidden ? 1 : 0), ("$updated", SqliteExtensions.FormatTime(saved.UpdatedAt)),
            ("$preferred", saved.PreferredTool?.ToWire()), ("$last", saved.LastTool?.ToWire()));
        return saved;
    }

    public Workspace? Get(string id) =>
        QuerySingle($"SELECT {Columns} FROM workspaces WHERE id = $v;", id);

    /// <summary>按目录查找（Windows 路径不分大小写）。</summary>
    public Workspace? GetByPath(string path) =>
        QuerySingle($"SELECT {Columns} FROM workspaces WHERE path = $v COLLATE NOCASE;", path);

    /// <summary>按 <c>sort_order</c>、名称排序。</summary>
    public IReadOnlyList<Workspace> List(bool includeHidden = false)
    {
        using var connection = _db.OpenConnection();
        using var command = connection.Command(
            $"SELECT {Columns} FROM workspaces WHERE $all = 1 OR hidden = 0 ORDER BY sort_order, name COLLATE NOCASE;",
            ("$all", includeHidden ? 1 : 0));
        return ReadAll(command);
    }

    /// <summary>按给定顺序重排（第一个 sort_order = 1，依次递增）；列表外的工作区不动。</summary>
    public void Reorder(IReadOnlyList<string> orderedIds)
    {
        ArgumentNullException.ThrowIfNull(orderedIds);
        using var connection = _db.OpenConnection();
        using var tx = connection.BeginTransaction();
        for (var i = 0; i < orderedIds.Count; i++)
        {
            connection.Execute("UPDATE workspaces SET sort_order = $sort WHERE id = $id;", ("$sort", i + 1), ("$id", orderedIds[i]));
        }
        tx.Commit();
    }

    /// <summary>恢复按名称排序：全部 sort_order 清零。</summary>
    public void ResetSortOrder()
    {
        using var connection = _db.OpenConnection();
        connection.Execute("UPDATE workspaces SET sort_order = 0;");
    }

    /// <summary>记下最近一次在这里新建会话用的工具；工作区不存在返回 false。</summary>
    public bool UpdateLastTool(string id, SessionTool tool)
    {
        using var connection = _db.OpenConnection();
        return connection.Execute("UPDATE workspaces SET last_tool = $tool WHERE id = $id;", ("$tool", tool.ToWire()), ("$id", id)) > 0;
    }

    /// <summary>删除工作区；其下会话的 <c>workspace_id</c> 置空（外键 ON DELETE SET NULL）。</summary>
    public bool Delete(string id)
    {
        using var connection = _db.OpenConnection();
        return connection.Execute("DELETE FROM workspaces WHERE id = $id;", ("$id", id)) > 0;
    }

    private Workspace? QuerySingle(string sql, string value)
    {
        using var connection = _db.OpenConnection();
        using var command = connection.Command(sql, ("$v", value));
        return ReadAll(command).FirstOrDefault();
    }

    private static List<Workspace> ReadAll(SqliteCommand command)
    {
        var list = new List<Workspace>();
        using var reader = command.ExecuteReader();
        while (reader.Read())
        {
            list.Add(new Workspace
            {
                Id = reader.GetString(0),
                Name = reader.GetString(1),
                Path = reader.GetString(2),
                Icon = reader.GetStringOrNull(3),
                Color = reader.GetStringOrNull(4),
                Note = reader.GetStringOrNull(5),
                SortOrder = reader.GetInt32(6),
                Hidden = reader.GetInt64(7) != 0,
                UpdatedAt = SqliteExtensions.ParseTime(reader.GetString(8)),
                PreferredTool = SessionTools.TryParse(reader.GetStringOrNull(9), out var preferred) ? preferred : null,
                LastTool = SessionTools.TryParse(reader.GetStringOrNull(10), out var last) ? last : null,
            });
        }
        return list;
    }
}
