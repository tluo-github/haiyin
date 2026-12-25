using Haiyin.App.Services;
using Haiyin.Core.Setup;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Haiyin.App.Views;

/// <summary>
/// 本机 .md 文档阅读入口：
/// <list type="bullet">
/// <item>默认在海印中栏展开宽屏阅读面板（支持返回、相对链接跳转、一键在指月打开），不再用局促弹窗挡住整个窗口；</item>
/// <item>若用户在「设置 → 通用」选择了「优先用指月打开」且本机已装指月，则直接交给 <c>Zhiyue.exe</c> 打开。</item>
/// </list>
/// </summary>
internal static class MarkdownPreview
{
    /// <summary>太大的文档只渲染前这么多字，避免卡界面。</summary>
    internal const int MaxChars = 200_000;

    public static bool IsMarkdown(string path) =>
        Path.GetExtension(path) is { } ext && (ext.Equals(".md", StringComparison.OrdinalIgnoreCase) || ext.Equals(".markdown", StringComparison.OrdinalIgnoreCase));

    /// <summary>按用户偏好打开 Markdown 文档：可强制指定在海印内打开或在指月打开。</summary>
    public static Task ShowAsync(XamlRoot root, ElementTheme theme, string path, bool? forceInApp = null)
    {
        if (forceInApp != true && App.Services.PreferZhiyueForMarkdown && ZhiyueApp.Open(path))
        {
            return Task.CompletedTask;
        }
        if (App.MainWindow is { } window)
        {
            return window.OpenMarkdownReaderAsync(path);
        }
        return ShowFallbackDialogAsync(root, theme, path);
    }

    public static bool OpenInZhiyue(string path) => ZhiyueApp.Open(path);

    private static async Task ShowFallbackDialogAsync(XamlRoot root, ElementTheme theme, string path)
    {
        string text;
        try
        {
            text = await File.ReadAllTextAsync(path);
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            text = $"> 读不了这个文件：{ex.Message}";
        }
        var truncated = text.Length > MaxChars;
        if (truncated)
        {
            text = text[..MaxChars];
        }
        var body = new StackPanel { Spacing = 10 };
        body.Children.Add(new TextBlock { Text = path, Style = Ui.Style("TertiaryCaptionStyle"), IsTextSelectionEnabled = true, TextWrapping = TextWrapping.Wrap });
        body.Children.Add(MarkdownView.Render(text, baseDirectory: Path.GetDirectoryName(path)));
        if (truncated)
        {
            body.Children.Add(new TextBlock { Text = "文档太长，只显示了前 20 万字；完整内容请用默认程序打开。", Style = Ui.Style("TertiaryCaptionStyle") });
        }
        var hasZhiyue = ZhiyueApp.IsInstalled();
        var dialog = new ContentDialog
        {
            XamlRoot = root,
            RequestedTheme = theme,
            Title = Path.GetFileName(path),
            Content = new ScrollViewer { Content = body, MaxHeight = 620, Padding = new Thickness(0, 0, 14, 0) },
            PrimaryButtonText = hasZhiyue ? "在指月打开" : "用默认程序打开",
            SecondaryButtonText = "在资源管理器定位",
            CloseButtonText = "关闭",
            DefaultButton = ContentDialogButton.Close,
        };
        dialog.Resources["ContentDialogMaxWidth"] = 920.0;
        switch (await Ui.ShowDialogAsync(dialog))
        {
            case ContentDialogResult.Primary:
                if (!hasZhiyue || !ZhiyueApp.Open(path))
                {
                    ImagePreview.OpenWithDefault(path);
                }
                break;
            case ContentDialogResult.Secondary:
                SessionActions.RevealInExplorer(path);
                break;
        }
    }
}
