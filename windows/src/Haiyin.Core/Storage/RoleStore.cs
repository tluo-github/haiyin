using System.Text.Json;
using Haiyin.Core.Models;
using Haiyin.Core.Roles;
using Microsoft.Data.Sqlite;

namespace Haiyin.Core.Storage;

public sealed class RoleStore(HaiyinDb db, TimeProvider? clock = null)
{
    private const string Columns = "id, name, summary, project, color, is_brain, rule_files_json, prompt, tools_json, enabled, sort_order, updated_at";

    private readonly HaiyinDb _db = db ?? throw new ArgumentNullException(nameof(db));
    private readonly TimeProvider _clock = clock ?? TimeProvider.System;

    /// <summary>新增或按 id 覆盖；ID 不合法抛 <see cref="ArgumentException"/>。</summary>
    public Role Upsert(Role role)
    {
        ArgumentNullException.ThrowIfNull(role);
        if (!RoleLook.IsValidId(role.Id))
        {
            throw new ArgumentException("英文 ID 只能用小写字母、数字、_ 和 -", nameof(role));
        }
        var saved = role with { UpdatedAt = _clock.GetUtcNow() };
        using var connection = _db.OpenConnection();
        connection.Execute(
            $"""
            INSERT INTO roles ({Columns})
            VALUES ($id, $name, $summary, $project, $color, $brain, $rules, $prompt, $tools, $enabled, $sort, $updated)
            ON CONFLICT(id) DO UPDATE SET
              name = excluded.name, summary = excluded.summary, project = excluded.project, color = excluded.color,
              is_brain = excluded.is_brain, rule_files_json = excluded.rule_files_json, prompt = excluded.prompt,
              tools_json = excluded.tools_json, enabled = excluded.enabled, sort_order = excluded.sort_order, updated_at = excluded.updated_at;
            """,
            ("$id", saved.Id), ("$name", saved.Name), ("$summary", saved.Summary), ("$project", saved.Project), ("$color", saved.Color),
            ("$brain", saved.IsBrain ? 1 : 0), ("$rules", JsonSerializer.Serialize(saved.RuleFiles)), ("$prompt", saved.Prompt),
            ("$tools", JsonSerializer.Serialize(saved.Tools)), ("$enabled", saved.Enabled ? 1 : 0), ("$sort", saved.SortOrder),
            ("$updated", SqliteExtensions.FormatTime(saved.UpdatedAt)));
        return saved;
    }

    /// <summary>加一个新角色：ID 撞了自动加序号，排在最后。</summary>
    public Role Add(Role role)
    {
        ArgumentNullException.ThrowIfNull(role);
        var all = List();
        return Upsert(role with
        {
            Id = RoleLook.UniqueId(role.Id, all.Select(r => r.Id)),
            SortOrder = all.Count == 0 ? 0 : all.Max(r => r.SortOrder) + 1,
        });
    }

    public Role? Get(string? id)
    {
        if (string.IsNullOrEmpty(id))
        {
            return null;
        }
        using var connection = _db.OpenConnection();
        using var command = connection.Command($"SELECT {Columns} FROM roles WHERE id = $id;", ("$id", id));
        return ReadAll(command).FirstOrDefault();
    }

    public IReadOnlyList<Role> List()
    {
        using var connection = _db.OpenConnection();
        using var command = connection.Command($"SELECT {Columns} FROM roles ORDER BY sort_order, id;");
        return ReadAll(command);
    }

    /// <summary>新建会话可选的角色：已启用、适用这个工具、属于这个目录或全局；项目专属的在前。</summary>
    public IReadOnlyList<Role> ListFor(SessionTool tool, string? directory) =>
        List().Where(r => r.Enabled && r.Supports(tool) && (r.Project is null || r.BelongsTo(directory)))
            .OrderBy(r => r.Project is null ? 1 : 0).ToList();

    /// <summary>改英文 ID，用过它的会话一起改。新 ID 不合法抛 <see cref="ArgumentException"/>。</summary>
    public void Rename(string id, string newId)
    {
        if (!RoleLook.IsValidId(newId))
        {
            throw new ArgumentException("英文 ID 只能用小写字母、数字、_ 和 -", nameof(newId));
        }
        using var connection = _db.OpenConnection();
        connection.Execute("""
            BEGIN IMMEDIATE;
            UPDATE roles SET id = $new WHERE id = $old;
            UPDATE sessions SET role_id = $new WHERE role_id = $old;
            COMMIT;
            """, ("$new", newId), ("$old", id));
    }

    public bool Delete(string id)
    {
        using var connection = _db.OpenConnection();
        return connection.Execute("DELETE FROM roles WHERE id = $id;", ("$id", id)) > 0;
    }

    private static List<Role> ReadAll(SqliteCommand command)
    {
        var list = new List<Role>();
        using var reader = command.ExecuteReader();
        while (reader.Read())
        {
            list.Add(new Role
            {
                Id = reader.GetString(0),
                Name = reader.GetString(1),
                Summary = reader.GetString(2),
                Project = reader.GetStringOrNull(3),
                Color = reader.GetString(4),
                IsBrain = reader.GetInt64(5) != 0,
                RuleFiles = Strings(reader.GetString(6)),
                Prompt = reader.GetString(7),
                Tools = Strings(reader.GetString(8)),
                Enabled = reader.GetInt64(9) != 0,
                SortOrder = reader.GetInt32(10),
                UpdatedAt = SqliteExtensions.ParseTime(reader.GetString(11)),
            });
        }
        return list;
    }

    private static string[] Strings(string json)
    {
        try
        {
            return JsonSerializer.Deserialize<string[]>(json) ?? [];
        }
        catch (JsonException)
        {
            return [];
        }
    }
}
