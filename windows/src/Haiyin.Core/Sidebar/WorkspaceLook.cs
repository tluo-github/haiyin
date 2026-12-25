using Haiyin.Core.Models;

namespace Haiyin.Core.Sidebar;

/// <summary>工作区可选图标（Segoe Fluent Icons 字形）。</summary>
public sealed record WorkspaceIcon(string Key, string Glyph, string Label);

/// <summary>工作区色标：中等明度，浅色暗夜底上都清楚。</summary>
public sealed record WorkspaceColor(string Key, string Hex, string Label);

/// <summary>工作区外观与命名、排序的纯逻辑（W08）。</summary>
public static class WorkspaceLook
{
    public const string DefaultGlyph = "\uE8D5";

    public static readonly IReadOnlyList<WorkspaceIcon> Icons =
    [
        new("folder", "\uE8D5", "文件夹"),
        new("code", "\uE943", "代码"),
        new("chat", "\uE8BD", "聊天"),
        new("document", "\uE8A5", "文档"),
        new("tool", "\uE90F", "工具"),
        new("star", "\uE734", "星标"),
        new("globe", "\uE774", "网站"),
        new("briefcase", "\uE821", "工作"),
        new("book", "\uE82D", "学习"),
        new("lightbulb", "\uEA80", "灵感"),
        new("photo", "\uE91B", "图片"),
        new("heart", "\uEB51", "生活"),
    ];

    public static readonly IReadOnlyList<WorkspaceColor> Colors =
    [
        new("blue", "#3B82F6", "蓝"),
        new("green", "#22A06B", "绿"),
        new("orange", "#E8871E", "橙"),
        new("red", "#E5484D", "红"),
        new("purple", "#8E6CE0", "紫"),
        new("teal", "#14A3A3", "青"),
        new("pink", "#D6589B", "粉"),
    ];

    /// <summary>图标键 → 字形；没设或不认识用默认文件夹。</summary>
    public static string GlyphOf(string? iconKey) =>
        Icons.FirstOrDefault(i => i.Key == iconKey)?.Glyph ?? DefaultGlyph;

    /// <summary>色标键 → 十六进制颜色；没设或不认识返回 null（用主题默认色）。</summary>
    public static string? HexOf(string? colorKey) =>
        Colors.FirstOrDefault(c => c.Key == colorKey)?.Hex;

    /// <summary>没设色标时按路径自动配色：同一路径每次都一样，不分大小写。</summary>
    public static string AutoColorKey(string path)
    {
        ArgumentNullException.ThrowIfNull(path);
        var hash = 2166136261u;
        foreach (var c in path.ToUpperInvariant())
        {
            hash = unchecked((hash ^ c) * 16777619u);
        }
        // 不自动配红色，免得看成出错
        var keys = Colors.Select(c => c.Key).Where(k => k != "red").ToList();
        return keys[(int)(hash % (uint)keys.Count)];
    }

    /// <summary>显示名：去首尾空白，留空回退文件夹名（再不行用完整路径）。</summary>
    public static string NameOrFolder(string? name, string path)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(path);
        var trimmed = name?.Trim();
        if (!string.IsNullOrEmpty(trimmed))
        {
            return trimmed;
        }
        var folder = Path.GetFileName(Path.TrimEndingDirectorySeparator(path));
        return string.IsNullOrEmpty(folder) ? path : folder;
    }

    /// <summary>
    /// 在给定的展示顺序里把某个工作区上移（<paramref name="delta"/> = -1）或下移（+1），返回新的 id 顺序；
    /// 已在边上或找不到时原样返回。
    /// </summary>
    public static IReadOnlyList<string> Move(IReadOnlyList<Workspace> ordered, string id, int delta)
    {
        ArgumentNullException.ThrowIfNull(ordered);
        var ids = ordered.Select(w => w.Id).ToList();
        var index = ids.IndexOf(id);
        var target = index + Math.Sign(delta);
        if (index < 0 || delta == 0 || target < 0 || target >= ids.Count)
        {
            return ids;
        }
        (ids[index], ids[target]) = (ids[target], ids[index]);
        return ids;
    }
}
