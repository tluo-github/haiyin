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
    /// <summary>默认 AI 工具；null 表示跟随全局。</summary>
    public SessionTool? PreferredTool { get; init; }
    /// <summary>最近一次在这里新建会话用的工具（由 Store 单独记录）。</summary>
    public SessionTool? LastTool { get; init; }

    /// <summary>新建会话默认选中的工具：设了默认就用默认，否则用上次用的。</summary>
    public SessionTool? SuggestedTool => PreferredTool ?? LastTool;
    /// <summary>由 Store 写入时自动刷新。</summary>
    public DateTimeOffset UpdatedAt { get; init; }

    public static string NewId() => Guid.NewGuid().ToString("N");
}
