using Haiyin.App.Services;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Haiyin.App.Views;

/// <summary>本机 .md 文档的应用内阅读弹窗（W11）：复用 <see cref="MarkdownView"/> 渲染，可滚动、可选中复制，跟随主题。</summary>
internal static class MarkdownPreview
{
    /// <summary>太大的文档只渲染前这么多字，避免卡界面。</summary>
    private const int MaxChars = 200_000;

    public static bool IsMarkdown(string path) =>
        Path.GetExtension(path) is { } ext && (ext.Equals(".md", StringComparison.OrdinalIgnoreCase) || ext.Equals(".markdown", StringComparison.OrdinalIgnoreCase));

    public static async Task ShowAsync(XamlRoot root, ElementTheme theme, string path)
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
        body.Children.Add(MarkdownView.Render(text));
        if (truncated)
        {
            body.Children.Add(new TextBlock { Text = "文档太长，只显示了前 20 万字；完整内容请用默认程序打开。", Style = Ui.Style("TertiaryCaptionStyle") });
        }
        var dialog = new ContentDialog
        {
            XamlRoot = root,
            RequestedTheme = theme,
            Title = Path.GetFileName(path),
            Content = new ScrollViewer { Content = body, MaxHeight = 580, Padding = new Thickness(0, 0, 14, 0) },
            PrimaryButtonText = "用默认程序打开",
            SecondaryButtonText = "在资源管理器定位",
            CloseButtonText = "关闭",
            DefaultButton = ContentDialogButton.Close,
        };
        dialog.Resources["ContentDialogMaxWidth"] = 900.0;
        switch (await Ui.ShowDialogAsync(dialog))
        {
            case ContentDialogResult.Primary:
                ImagePreview.OpenWithDefault(path);
                break;
            case ContentDialogResult.Secondary:
                SessionActions.RevealInExplorer(path);
                break;
        }
    }
}
