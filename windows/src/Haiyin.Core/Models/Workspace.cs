namespace Haiyin.Core.Models;

/// <summary>工作区：一个本机项目目录。</summary>
public sealed record Workspace
{
    public required string Id { get; init; }
    public required string Name { get; init; }
    public required string Path { get; init; }
    public string? Icon { get; init; }
    public string? Color { get; init; }
    public string? Note { get; init; }
    public int SortOrder { get; init; }
    public bool Hidden { get; init; }
    /// <summary>由 Store 写入时自动刷新。</summary>
    public DateTimeOffset UpdatedAt { get; init; }

    public static string NewId() => Guid.NewGuid().ToString("N");
}
