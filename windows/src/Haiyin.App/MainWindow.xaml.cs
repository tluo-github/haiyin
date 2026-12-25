using System.Globalization;
using Haiyin.App.Services;
using Haiyin.App.Views;
using Haiyin.Core.Sidebar;
using Haiyin.Core.Storage;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media.Animation;
using Windows.Graphics;

namespace Haiyin.App;

public sealed partial class MainWindow : Window
{
    private const int DefaultWidth = 1280;
    private const int DefaultHeight = 820;
    private const double RightPaneWidth = 280;

    public MainWindow()
    {
        InitializeComponent();

        ExtendsContentIntoTitleBar = true;
        SetTitleBar(AppTitleBar);
        AppWindow.TitleBar.PreferredHeightOption = TitleBarHeightOption.Tall;
        AppWindow.Title = "海印";
        AppWindow.SetIcon(Path.Combine(AppContext.BaseDirectory, "Assets", "haiyin.ico"));
        SizeAndCenter();

        ApplyAppearance(App.Services.Appearance);
        SetRightPaneOpen(App.Services.RightPaneOpen);
        RefreshSidebar();
        App.Services.Account.Changed += (_, _) => RefreshAccount();
        RefreshAccount();
        if (App.Services.Hosting is { } hosting)
        {
            // 托管会话状态在后台线程变化，切回 UI 线程刷新左栏；会话刚回复完顺手更新 token 统计。
            hosting.SessionChanged += (_, _) => DispatcherQueue.TryEnqueue(() =>
            {
                RefreshSidebar();
                App.Services.IndexTokensInBackground();
            });
        }

        var error = App.Services.StartupError;
        StartupInfoBar.Title = "本地数据不可用";
        StartupInfoBar.Message = error ?? "";
        StartupInfoBar.IsOpen = error is not null;

        ContentFrame.Navigate(typeof(WelcomePage));
    }

    /// <summary>切换主题：同时作用于内容区和标题栏按钮，Mica 跟随根元素主题。</summary>
    internal void ApplyAppearance(AppAppearance appearance)
    {
        RootGrid.RequestedTheme = appearance switch
        {
            AppAppearance.Light => ElementTheme.Light,
            AppAppearance.Dark => ElementTheme.Dark,
            _ => ElementTheme.Default,
        };
        AppWindow.TitleBar.PreferredTheme = appearance switch
        {
            AppAppearance.Light => TitleBarTheme.Light,
            AppAppearance.Dark => TitleBarTheme.Dark,
            _ => TitleBarTheme.UseDefaultAppMode,
        };
    }

    /// <summary>重新读取工作区与会话，刷新左栏。</summary>
    internal void RefreshSidebar()
    {
        var groups = App.Services.LoadSidebarGroups();
        GroupsList.ItemsSource = groups.Select(g => new SidebarGroupItem(g)).ToList();
        EmptyWorkspacesText.Visibility = groups.Count == 0 ? Visibility.Visible : Visibility.Collapsed;

        var online = WorkspaceGroups.TotalOnline(groups);
        TotalOnlineText.Text = string.Format(CultureInfo.CurrentCulture, "{0} 在线", online);
        TotalOnlinePill.Visibility = online > 0 ? Visibility.Visible : Visibility.Collapsed;
    }

    private void RefreshAccount()
    {
        var account = App.Services.Account;
        AccountButtonText.Text = account.IsSignedIn ? $"总持 · {account.Credential!.DisplayName}" : "总持账号（未登录）";
    }

    private void SizeAndCenter()
    {
        var scale = NativeMethods.GetDpiForWindow(WinRT.Interop.WindowNative.GetWindowHandle(this)) / 96.0;
        if (scale <= 0)
        {
            scale = 1;
        }
        var size = new SizeInt32((int)(DefaultWidth * scale), (int)(DefaultHeight * scale));

        var work = DisplayArea.GetFromWindowId(AppWindow.Id, DisplayAreaFallback.Primary).WorkArea;
        size.Width = Math.Min(size.Width, work.Width);
        size.Height = Math.Min(size.Height, work.Height);
        AppWindow.MoveAndResize(new RectInt32(
            work.X + ((work.Width - size.Width) / 2),
            work.Y + ((work.Height - size.Height) / 2),
            size.Width,
            size.Height));

        if (AppWindow.Presenter is OverlappedPresenter presenter)
        {
            presenter.PreferredMinimumWidth = (int)(960 * scale);
            presenter.PreferredMinimumHeight = (int)(600 * scale);
        }
    }

    private void SetRightPaneOpen(bool open)
    {
        RightPane.Visibility = open ? Visibility.Visible : Visibility.Collapsed;
        RightColumn.Width = new GridLength(open ? RightPaneWidth : 0);
        RightPaneToggleIcon.Glyph = open ? "\uE89F" : "\uE8A0";
        ToolTipService.SetToolTip(RightPaneToggle, open ? "收起右栏" : "展开右栏");
    }

    private void Navigate(Type page, object? parameter = null)
    {
        if (ContentFrame.CurrentSourcePageType == page && parameter is null)
        {
            return;
        }
        ContentFrame.Navigate(page, parameter, new SuppressNavigationTransitionInfo());
    }

    internal void OpenNewChat() => Navigate(typeof(NewChatPage));

    private void OnNewChatClick(object sender, RoutedEventArgs e) => OpenNewChat();

    private void OnSessionClick(object sender, RoutedEventArgs e)
    {
        if (sender is FrameworkElement { Tag: string id })
        {
            ContentFrame.Navigate(typeof(ChatPage), id, new SuppressNavigationTransitionInfo());
        }
    }

    private void OnSkillsClick(object sender, RoutedEventArgs e) =>
        Navigate(typeof(SkillsPage));

    private void OnWechatClick(object sender, RoutedEventArgs e) =>
        Navigate(typeof(WeChatPage));

    /// <summary>
    /// 外部（haiyin.exe inbox）交来一单：把窗口提到前台、切到微信流页、弹收件窗。
    /// 其他对话框开着时先等它关掉，不丢单。
    /// </summary>
    internal async void HandleInbox(Haiyin.Core.WeChat.InboxRequest request)
    {
        try
        {
            BringToFront();
            var folder = InboxService.FolderOf(request);
            if (ContentFrame.Content is not WeChatPage)
            {
                ContentFrame.Navigate(typeof(WeChatPage), null, new SuppressNavigationTransitionInfo());
            }
            if (folder is null || ContentFrame.Content is not WeChatPage page)
            {
                return;
            }
            // 刚被拉起时页面还没挂到可视树上（XamlRoot 为空），此时弹窗会抛 E_INVALIDARG 让 App 崩溃。
            for (var i = 0; i < 100 && (page.XamlRoot is null || !page.IsLoaded); i++)
            {
                await Task.Delay(100);
            }
            for (var i = 0; i < 600 && Ui.IsDialogOpen; i++)
            {
                await Task.Delay(500);
            }
            if (page.XamlRoot is null)
            {
                return;
            }
            page.Reload();
            await page.OpenAsync(request.Chat, folder, request);
        }
#pragma warning disable CA1031 // async void 里的异常会直接让 App 崩溃；收件失败时微信流页仍能手动处理
        catch (Exception ex)
#pragma warning restore CA1031
        {
            System.Diagnostics.Debug.WriteLine($"收件窗打开失败：{ex}");
        }
    }

    private void BringToFront()
    {
        if (AppWindow.Presenter is OverlappedPresenter { State: OverlappedPresenterState.Minimized } presenter)
        {
            presenter.Restore();
        }
        Activate();
        var hwnd = WinRT.Interop.WindowNative.GetWindowHandle(this);
        _ = NativeMethods.SetForegroundWindow(hwnd);
    }

    private void OnAccountClick(object sender, RoutedEventArgs e) =>
        Navigate(typeof(SettingsPage));

    private void OnSettingsClick(object sender, RoutedEventArgs e) =>
        Navigate(typeof(SettingsPage));

    private void OnToggleRightPaneClick(object sender, RoutedEventArgs e)
    {
        var open = RightPane.Visibility != Visibility.Visible;
        SetRightPaneOpen(open);
        App.Services.RightPaneOpen = open;
    }
}
