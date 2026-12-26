using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Windows.ApplicationModel.DataTransfer;

namespace Haiyin.App.Views;

/// <summary>代码里生成控件的小工具：样式一律取 App.xaml 里带 ThemeResource 的样式，保证双主题。</summary>
internal static class Ui
{
    public static Style Style(string key) => (Style)Application.Current.Resources[key];

    /// <summary>行内代码的字色与底色：Run 不能套样式，用两支共享画刷，切主题时改颜色。</summary>
    public static SolidColorBrush InlineCodeText { get; } = new();
    public static SolidColorBrush InlineCodeBackground { get; } = new();

    /// <summary>一行字里强调的蓝（Run 不能套样式）。</summary>
    public static SolidColorBrush LinkBrush { get; } = new();

    /// <summary>代码块语法高亮画刷（浅色 / 暗夜双主题同步更新）。</summary>
    public static SolidColorBrush CodeKeywordBrush { get; } = new();
    public static SolidColorBrush CodeStringBrush { get; } = new();
    public static SolidColorBrush CodeCommentBrush { get; } = new();
    public static SolidColorBrush CodeNumberBrush { get; } = new();

    /// <summary>角色色底白字的小标签，浅色暗夜都清楚。</summary>
    public static Border RolePill(string text, string colorKey) => new()
    {
        Background = Services.WorkspaceBrushes.ForRole(colorKey),
        CornerRadius = new CornerRadius(8),
        Padding = new Thickness(7, 1, 7, 2),
        VerticalAlignment = VerticalAlignment.Center,
        Child = new TextBlock { Text = text, FontSize = 11, Foreground = Services.WorkspaceBrushes.White, MaxLines = 1 },
    };

    public static void UpdateThemeBrushes(bool dark)
    {
        LinkBrush.Color = dark ? Windows.UI.Color.FromArgb(255, 88, 166, 255) : Windows.UI.Color.FromArgb(255, 16, 102, 204);
        // 柔和的灰蓝行内代码配色，浅色暗夜都不抢正文视线
        InlineCodeText.Color = dark ? Windows.UI.Color.FromArgb(255, 156, 207, 248) : Windows.UI.Color.FromArgb(255, 30, 78, 121);
        InlineCodeBackground.Color = dark ? Windows.UI.Color.FromArgb(255, 36, 45, 56) : Windows.UI.Color.FromArgb(255, 238, 242, 247);
        CodeKeywordBrush.Color = dark ? Windows.UI.Color.FromArgb(255, 198, 134, 255) : Windows.UI.Color.FromArgb(255, 137, 38, 168);
        CodeStringBrush.Color = dark ? Windows.UI.Color.FromArgb(255, 152, 195, 121) : Windows.UI.Color.FromArgb(255, 28, 125, 58);
        CodeCommentBrush.Color = dark ? Windows.UI.Color.FromArgb(255, 130, 140, 152) : Windows.UI.Color.FromArgb(255, 110, 119, 129);
        CodeNumberBrush.Color = dark ? Windows.UI.Color.FromArgb(255, 229, 172, 102) : Windows.UI.Color.FromArgb(255, 179, 89, 0);
    }

    public static FontFamily Mono => (FontFamily)Application.Current.Resources["MonoFontFamily"];

    public static TextBlock Text(string text, string? style = null, double? size = null)
    {
        var tb = new TextBlock { Text = text, TextWrapping = TextWrapping.Wrap };
        if (style is not null)
        {
            tb.Style = Style(style);
        }
        if (size is { } s)
        {
            tb.FontSize = s;
        }
        return tb;
    }

    public static FontIcon Icon(string glyph, string? style = null, double size = 14)
    {
        var icon = new FontIcon { Glyph = glyph, FontSize = size };
        if (style is not null)
        {
            icon.Style = Style(style);
        }
        return icon;
    }

    /// <summary>圆角方形图标块：淡底，图标自带颜色。</summary>
    public static Border IconTile(FontIcon icon, double size = 36)
    {
        icon.HorizontalAlignment = HorizontalAlignment.Center;
        icon.VerticalAlignment = VerticalAlignment.Center;
        return new Border { Style = Style("IconTileStyle"), Width = size, Height = size, VerticalAlignment = VerticalAlignment.Center, Child = icon };
    }

    public static Button SubtleButton(string glyph, string? label, string tooltip, RoutedEventHandler onClick)
    {
        var content = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
        content.Children.Add(Icon(glyph, size: 12));
        if (label is not null)
        {
            content.Children.Add(new TextBlock { Text = label, FontSize = 12 });
        }
        var button = new Button { Content = content, Style = Style("SubtleButtonStyle") };
        ToolTipService.SetToolTip(button, tooltip);
        button.Click += onClick;
        return button;
    }

    private static bool _dialogOpen;

    /// <summary>当前是否有对话框开着。</summary>
    public static bool IsDialogOpen => _dialogOpen;

    /// <summary>
    /// 弹出对话框：WinUI 同一时间只能开一个 ContentDialog，再开会抛异常并在 async void 里让 App 崩溃；
    /// 已有对话框开着时直接返回 None（相当于取消）。
    /// </summary>
    public static async Task<ContentDialogResult> ShowDialogAsync(ContentDialog dialog)
    {
        ArgumentNullException.ThrowIfNull(dialog);
        if (_dialogOpen)
        {
            return ContentDialogResult.None;
        }
        _dialogOpen = true;
        try
        {
            return await dialog.ShowAsync();
        }
        catch (Exception ex) when (ex is System.Runtime.InteropServices.COMException or ArgumentException)
        {
            // 窗口还没就绪（XamlRoot 无效）等情况：当作取消，不让 App 崩溃。
            return ContentDialogResult.None;
        }
        finally
        {
            _dialogOpen = false;
        }
    }

    public static void CopyText(string text)
    {
        var package = new DataPackage();
        package.SetText(text);
        Clipboard.SetContent(package);
    }

    /// <summary>带 1.5 秒「已复制」反馈的复制按钮（代码块与整条消息共用）。</summary>
    public static Button CopyButton(string label, string tooltip, Func<string> getText)
    {
        var icon = Icon("\uE8C8", size: 12);
        var text = new TextBlock { Text = label, FontSize = 12 };
        var content = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
        content.Children.Add(icon);
        content.Children.Add(text);
        var button = new Button { Content = content, Style = Style("SubtleButtonStyle") };
        ToolTipService.SetToolTip(button, tooltip);
        var generation = 0;
        button.Click += async (_, _) =>
        {
            CopyText(getText());
            var token = ++generation;
            icon.Glyph = "\uE73E";
            text.Text = "已复制";
            await Task.Delay(1500);
            if (token == generation)
            {
                icon.Glyph = "\uE8C8";
                text.Text = label;
            }
        };
        return button;
    }
}
