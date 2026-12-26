namespace Haiyin.Core.Models;

/// <summary>
/// 角色：新建会话时附带的守则文件与开场提示词。字段与 Mac 端 <c>roles</c> 表一致，JSON 可互相导入。
/// </summary>
public sealed record Role
{
    public required string Id { get; init; }
    public required string Name { get; init; }
    public string Summary { get; init; } = "";
    /// <summary>所属项目（工作区文件夹名）；null 表示全局。</summary>
    public string? Project { get; init; }
    /// <summary>头像颜色键，见 <see cref="Roles.RoleLook"/>。</summary>
    public string Color { get; init; } = "cyan";
    /// <summary>调度大脑：在线会话在左栏所属工作区里置顶。</summary>
    public bool IsBrain { get; init; }
    public IReadOnlyList<string> RuleFiles { get; init; } = [];
    public string Prompt { get; init; } = "";
    /// <summary>适用工具（<c>claude</c> / <c>agy</c>；导入来的其他工具名原样保留）。</summary>
    public IReadOnlyList<string> Tools { get; init; } = ["claude", "agy"];
    public bool Enabled { get; init; } = true;
    public int SortOrder { get; init; }
    public DateTimeOffset UpdatedAt { get; init; }

    public bool Supports(SessionTool tool) => Tools.Contains(tool.ToWire(), StringComparer.OrdinalIgnoreCase);

    /// <summary>角色是否属于这个工作目录（按文件夹名比，不分大小写）；全局角色返回 false。</summary>
    public bool BelongsTo(string? directory) =>
        Project is not null && !string.IsNullOrWhiteSpace(directory)
        && string.Equals(Project, Path.GetFileName(Path.TrimEndingDirectorySeparator(directory)), StringComparison.OrdinalIgnoreCase);
}
