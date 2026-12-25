using Microsoft.Data.Sqlite;

namespace Haiyin.Core.Storage;

/// <summary>已登记技能（<c>skills</c> 表一行）。<see cref="Path"/> 是技能源文件夹。</summary>
public sealed record SkillRecord
{
    public required string Id { get; init; }
    public required string Name { get; init; }
    public required string Path { get; init; }
    public string Description { get; init; } = "";
    public bool Enabled { get; init; } = true;
    public DateTimeOffset UpdatedAt { get; init; }
}

public sealed class SkillStore(HaiyinDb db, TimeProvider? clock = null)
{
    private const string Columns = "id, name, path, description, enabled, updated_at";

    private readonly HaiyinDb _db = db ?? throw new ArgumentNullException(nameof(db));
    private readonly TimeProvider _clock = clock ?? TimeProvider.System;

    public SkillRecord Upsert(SkillRecord skill)
    {
        ArgumentNullException.ThrowIfNull(skill);
        var saved = skill with { UpdatedAt = _clock.GetUtcNow() };
        using var connection = _db.OpenConnection();
        connection.Execute(
            $"""
            INSERT INTO skills ({Columns}) VALUES ($id, $name, $path, $desc, $enabled, $updated)
            ON CONFLICT(id) DO UPDATE SET name = excluded.name, path = excluded.path, description = excluded.description,
              enabled = excluded.enabled, updated_at = excluded.updated_at;
            """,
            ("$id", saved.Id), ("$name", saved.Name), ("$path", saved.Path), ("$desc", saved.Description),
            ("$enabled", saved.Enabled ? 1 : 0), ("$updated", SqliteExtensions.FormatTime(saved.UpdatedAt)));
        return saved;
    }

    public SkillRecord? Get(string id)
    {
        using var connection = _db.OpenConnection();
        using var command = connection.Command($"SELECT {Columns} FROM skills WHERE id = $id;", ("$id", id));
        return ReadAll(command).FirstOrDefault();
    }

    public IReadOnlyList<SkillRecord> List()
    {
        using var connection = _db.OpenConnection();
        using var command = connection.Command($"SELECT {Columns} FROM skills ORDER BY name COLLATE NOCASE, id;");
        return ReadAll(command);
    }

    public bool Delete(string id)
    {
        using var connection = _db.OpenConnection();
        return connection.Execute("DELETE FROM skills WHERE id = $id;", ("$id", id)) > 0;
    }

    private static List<SkillRecord> ReadAll(SqliteCommand command)
    {
        var list = new List<SkillRecord>();
        using var reader = command.ExecuteReader();
        while (reader.Read())
        {
            list.Add(new SkillRecord
            {
                Id = reader.GetString(0),
                Name = reader.GetString(1),
                Path = reader.GetString(2),
                Description = reader.GetString(3),
                Enabled = reader.GetInt64(4) != 0,
                UpdatedAt = SqliteExtensions.ParseTime(reader.GetString(5)),
            });
        }
        return list;
    }
}
