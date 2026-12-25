using System.Globalization;
using Haiyin.Core.Sidebar;
using Microsoft.UI.Xaml.Media;
using Windows.UI;

namespace Haiyin.App.Services;

/// <summary>工作区色标画刷：中等明度的固定色，浅色暗夜底上都清楚；没设色标返回 null（用主题默认色）。</summary>
internal static class WorkspaceBrushes
{
    private static readonly Dictionary<string, SolidColorBrush> Cache = new(StringComparer.Ordinal);

    /// <summary>工作区图标的颜色：自己设的优先，没设的按路径自动配一个；不是工作区返回 null。</summary>
    public static SolidColorBrush? For(Haiyin.Core.Models.Workspace? workspace) =>
        workspace is null ? null : For(workspace.Color) ?? For(WorkspaceLook.AutoColorKey(workspace.Path));

    public static SolidColorBrush? For(string? colorKey)
    {
        if (WorkspaceLook.HexOf(colorKey) is not { } hex)
        {
            return null;
        }
        if (!Cache.TryGetValue(hex, out var brush))
        {
            var rgb = uint.Parse(hex.AsSpan(1), NumberStyles.HexNumber, CultureInfo.InvariantCulture);
            brush = new SolidColorBrush(Color.FromArgb(0xFF, (byte)(rgb >> 16), (byte)(rgb >> 8), (byte)rgb));
            Cache[hex] = brush;
        }
        return brush;
    }
}
