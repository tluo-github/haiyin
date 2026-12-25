using System.Globalization;
using Haiyin.Core.WeChat;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Navigation;
using Microsoft.UI.Xaml.Shapes;
using Windows.ApplicationModel.DataTransfer;

namespace Haiyin.App.Views;

/// <summary>微信流页：列出根目录里的聊天（有新内容标红点），点一下或拖入文件夹弹收件窗。</summary>
public sealed partial class WeChatPage : Page
{
    public WeChatPage()
    {
        InitializeComponent();
    }

    /// <summary>内容列居中，最宽 1130。</summary>
    private void OnScrollerSizeChanged(object sender, SizeChangedEventArgs e) => PageColumn.Width = Math.Min(1130, e.NewSize.Width);

    protected override void OnNavigatedTo(NavigationEventArgs e)
    {
        base.OnNavigatedTo(e);
        Reload();
    }

    internal void Reload()
    {
        var service = App.Services.Inbox;
        ChatList.Children.Clear();
        if (service is null)
        {
            ShowNotice(InfoBarSeverity.Error, "本地数据不可用，无法使用微信流收件。");
            return;
        }
        RootText.Text = service.Root;
        var chats = service.ListChats();
        EmptyPanel.Visibility = chats.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
        foreach (var (folder, memory, slice) in chats)
        {
            ChatList.Children.Add(ChatRow(folder, memory, slice));
        }
    }

    private Button ChatRow(WeChatChatFolder folder, WeChatMemory? memory, WeChatSlice slice)
    {
        var hasNews = memory is not null && slice.HasNews;
        var grid = new Grid { ColumnSpacing = 12 };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var icon = new Grid();
        icon.Children.Add(Ui.Icon("\uE8BD", size: 20));
        if (hasNews)
        {
            icon.Children.Add(new Ellipse
            {
                Width = 9,
                Height = 9,
                Fill = (Microsoft.UI.Xaml.Media.Brush)Application.Current.Resources["SystemFillColorCriticalBrush"],
                HorizontalAlignment = HorizontalAlignment.Right,
                VerticalAlignment = VerticalAlignment.Top,
                Margin = new Thickness(0, -3, -4, 0),
            });
        }
        grid.Children.Add(icon);

        var text = new StackPanel { Spacing = 2 };
        var name = new TextBlock { Text = folder.Chat, FontWeight = FontWeights.SemiBold, TextTrimming = TextTrimming.CharacterEllipsis };
        text.Children.Add(name);
        text.Children.Add(Ui.Text(Describe(folder, memory, slice), hasNews ? "SecondaryTextStyle" : "TertiaryCaptionStyle"));
        Grid.SetColumn(text, 1);
        grid.Children.Add(text);

        var when = Ui.Text(folder.LastWriteUtc.ToLocalTime().ToString("MM-dd HH:mm", CultureInfo.InvariantCulture), "TertiaryCaptionStyle");
        when.VerticalAlignment = VerticalAlignment.Center;
        Grid.SetColumn(when, 2);
        grid.Children.Add(when);

        var button = new Button
        {
            Content = grid,
            HorizontalAlignment = HorizontalAlignment.Stretch,
            HorizontalContentAlignment = HorizontalAlignment.Stretch,
            Padding = new Thickness(14, 10, 14, 10),
            Style = Ui.Style("CardTileButtonStyle"),
        };
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(button, "微信流聊天 " + folder.Chat);
        button.Click += async (_, _) => await OpenAsync(folder.Chat, folder, null);
        return button;
    }

    private static string Describe(WeChatChatFolder folder, WeChatMemory? memory, WeChatSlice slice)
    {
        if (memory is null)
        {
            var parts = new List<string> { "还没交给 AI" };
            if (slice.MessageCount > 0)
            {
                parts.Add($"{slice.MessageCount} 条消息");
            }
            if (folder.Attachments.Count > 0)
            {
                parts.Add($"{folder.Attachments.Count} 个附件");
            }
            return string.Join(" · ", parts);
        }
        if (!slice.HasNews)
        {
            return "已交给 AI，没有新内容";
        }
        var news = new List<string>();
        if (slice.IsFull)
        {
            news.Add("聊天记录被重新导出");
        }
        else if (slice.MessageCount > 0)
        {
            news.Add($"新增 {slice.MessageCount} 条消息");
        }
        if (slice.NewAttachments.Count > 0)
        {
            news.Add($"{slice.NewAttachments.Count} 个新附件");
        }
        return string.Join(" · ", news) + "，点一下接着处理";
    }

    /// <summary>弹收件窗；交出去后跳到会话页。</summary>
    internal async Task OpenAsync(string chat, WeChatChatFolder folder, InboxRequest? request)
    {
        var service = App.Services.Inbox;
        if (service is null)
        {
            return;
        }
        var context = service.Prepare(chat, folder, request);
        var sessionId = await InboxDialog.ShowAsync(XamlRoot, ActualTheme, service, context);
        if (sessionId is not null)
        {
            App.MainWindow?.RefreshSidebar();
            Frame.Navigate(typeof(ChatPage), sessionId);
        }
        else
        {
            Reload();
        }
    }

    private void OnRefreshClick(object sender, RoutedEventArgs e) => Reload();

    private void OnOpenRootClick(object sender, RoutedEventArgs e)
    {
        var root = App.Services.Inbox?.Root;
        if (root is null)
        {
            return;
        }
        try
        {
            Directory.CreateDirectory(root);
            using var _ = System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo("explorer.exe", $"\"{root}\"") { UseShellExecute = true });
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or System.ComponentModel.Win32Exception)
        {
            ShowNotice(InfoBarSeverity.Error, "打不开目录：" + ex.Message);
        }
    }

    private async void OnChangeRootClick(object sender, RoutedEventArgs e)
    {
        var service = App.Services.Inbox;
        if (service is null)
        {
            return;
        }
        try
        {
            var folder = await Pickers.PickFolderAsync();
            if (folder is not null)
            {
                service.Root = folder;
                Reload();
            }
        }
        catch (InvalidOperationException ex)
        {
            ShowNotice(InfoBarSeverity.Error, ex.Message);
        }
    }

    private void OnDragOver(object sender, DragEventArgs e)
    {
        if (e.DataView.Contains(StandardDataFormats.StorageItems))
        {
            e.AcceptedOperation = DataPackageOperation.Copy;
            e.DragUIOverride.Caption = "交给海印整理";
        }
    }

    private async void OnDrop(object sender, DragEventArgs e)
    {
        if (!e.DataView.Contains(StandardDataFormats.StorageItems))
        {
            return;
        }
        var deferral = e.GetDeferral();
        List<string> paths;
        try
        {
            paths = (await e.DataView.GetStorageItemsAsync()).Select(i => i.Path).Where(p => !string.IsNullOrEmpty(p)).ToList();
        }
        finally
        {
            deferral.Complete();
        }
        var dir = paths.FirstOrDefault(Directory.Exists) ?? WeChatInbox.ChatDirectoryOf(paths);
        var folder = dir is null ? null : WeChatInbox.Describe(dir);
        if (folder is null)
        {
            ShowNotice(InfoBarSeverity.Warning, "没找到聊天记录：请拖入微信流的聊天文件夹（里面有「聊天名.md」）。");
            return;
        }
        await OpenAsync(folder.Chat, folder, null);
    }

    private void ShowNotice(InfoBarSeverity severity, string message)
    {
        NoticeBar.Severity = severity;
        NoticeBar.Message = message;
        NoticeBar.IsOpen = true;
    }
}
