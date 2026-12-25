using Haiyin.App.Services;
using Haiyin.App.Views;
using Haiyin.Core.Models;
using Haiyin.Core.Sidebar;
using Haiyin.Core.Storage;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Animation;
using Microsoft.UI.Xaml.Navigation;
using Windows.Graphics;

namespace Haiyin.App;

public sealed partial class MainWindow : Window
{
    private const int DefaultWidth = 1280;
    private const int DefaultHeight = 820;
    private const double RightPaneWidth = 280;

    // 左栏局部状态：筛选与「加载更多」只在本次运行有效；折叠集合持久化到 settings。
    private SidebarFilter _filter = SidebarFilter.All;
    private readonly Dictionary<string, int> _extraOffline = new(StringComparer.Ordinal);
    private HashSet<string> _collapsed = new(StringComparer.Ordinal);
    private string? _selectedSessionId;
    private IReadOnlyList<WorkspaceGroup> _groups = [];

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
        _collapsed = SidebarLayout.ParseKeys(App.Services.Settings?.Get(SettingKeys.SidebarCollapsedWorkspaces));
        ContentFrame.Navigated += OnContentNavigated;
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
        _groups = App.Services.LoadSidebarGroups();
        RenderSidebar();
    }

    /// <summary>按当前筛选 / 折叠 / 分页 / 选中重画左栏（不重新读库）。</summary>
    private void RenderSidebar()
    {
        var summary = SidebarLayout.Summarize(_groups);
        // 计数归零的筛选自动回到「全部」，免得卡在空列表里
        if (_filter == SidebarFilter.Online && summary.Online == 0 ||
            _filter == SidebarFilter.Waiting && summary.Waiting == 0 ||
            _filter == SidebarFilter.Error && summary.Error == 0)
        {
            _filter = SidebarFilter.All;
        }

        var views = SidebarLayout.Arrange(_groups, _filter, _collapsed, _extraOffline, _selectedSessionId);
        GroupsList.ItemsSource = views.Select(v => new SidebarGroupItem(v, _selectedSessionId)).ToList();
        EmptyWorkspacesText.Visibility = _groups.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
        FilterEmptyPanel.Visibility = _groups.Count > 0 && views.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
        FilterEmptyText.Text = _filter switch
        {
            SidebarFilter.Waiting => "没有等你回复的会话。",
            SidebarFilter.Error => "没有出错的会话。",
            _ => "没有在线的会话。",
        };

        SummaryPanel.Visibility = summary.Online + summary.Waiting + summary.Error > 0 ? Visibility.Visible : Visibility.Collapsed;
        SetPill(OnlineFilterButton, OnlineSummaryText, summary.Online, "在线", SidebarFilter.Online);
        SetPill(WaitingFilterButton, WaitingSummaryText, summary.Waiting, "等回复", SidebarFilter.Waiting);
        SetPill(ErrorFilterButton, ErrorSummaryText, summary.Error, "出错", SidebarFilter.Error);
        WorkspacesHeader.Text = _filter == SidebarFilter.All ? "工作区" : "工作区 · 已筛选";
    }

    private void SetPill(Button button, TextBlock text, int count, string label, SidebarFilter filter)
    {
        button.Visibility = count > 0 ? Visibility.Visible : Visibility.Collapsed;
        text.Text = SidebarGroupItem.Count(count, label);
        // 筛选中：选中的胶囊醒目，其余压淡
        button.Opacity = _filter == SidebarFilter.All || _filter == filter ? 1.0 : 0.45;
    }

    private void ApplyFilter(SidebarFilter clicked)
    {
        _filter = SidebarLayout.Toggle(_filter, clicked);
        RenderSidebar();
    }

    private void OnFilterOnlineClick(object sender, RoutedEventArgs e) => ApplyFilter(SidebarFilter.Online);

    private void OnFilterWaitingClick(object sender, RoutedEventArgs e) => ApplyFilter(SidebarFilter.Waiting);

    private void OnFilterErrorClick(object sender, RoutedEventArgs e) => ApplyFilter(SidebarFilter.Error);

    private void OnShowAllClick(object sender, RoutedEventArgs e)
    {
        _filter = SidebarFilter.All;
        RenderSidebar();
    }

    /// <summary>中栏切页时同步左栏选中（含新建会话、收件打开、技能卡片启动等外部入口）。</summary>
    private void OnContentNavigated(object sender, NavigationEventArgs e)
    {
        var selected = e.SourcePageType == typeof(ChatPage) ? e.Parameter as string : null;
        if (selected != _selectedSessionId)
        {
            _selectedSessionId = selected;
            RefreshSidebar();
        }
    }

    // ---------------- 工作区分组 ----------------

    private WorkspaceGroup? GroupByKey(object? tag) =>
        tag is string key ? _groups.FirstOrDefault(g => SidebarLayout.KeyOf(g) == key) : null;

    private void OnGroupToggleClick(object sender, RoutedEventArgs e)
    {
        if (sender is not FrameworkElement { Tag: string key })
        {
            return;
        }
        if (_filter != SidebarFilter.All)
        {
            // 筛选时不折叠（筛选结果总是展开），点标题回到全部
            _filter = SidebarFilter.All;
        }
        else if (!_collapsed.Remove(key))
        {
            _collapsed.Add(key);
        }
        App.Services.Settings?.Set(SettingKeys.SidebarCollapsedWorkspaces, SidebarLayout.FormatKeys(_collapsed));
        RenderSidebar();
    }

    private void OnLoadMoreClick(object sender, RoutedEventArgs e)
    {
        if (sender is FrameworkElement { Tag: string key })
        {
            _extraOffline[key] = _extraOffline.GetValueOrDefault(key) + SidebarLayout.OfflinePageSize;
            RenderSidebar();
        }
    }

    private void OnGroupNewChatClick(object sender, RoutedEventArgs e)
    {
        if (GroupByKey((sender as FrameworkElement)?.Tag)?.Workspace is { } ws)
        {
            OpenNewChat(ws.Id);
        }
    }

    private void OnGroupContextRequested(UIElement sender, ContextRequestedEventArgs args)
    {
        args.Handled = true;
        if (GroupByKey((sender as FrameworkElement)?.Tag)?.Workspace is not { } ws)
        {
            return;
        }
        var visible = WorkspaceActions.VisibleOrdered();
        var index = visible.ToList().FindIndex(w => w.Id == ws.Id);
        var menu = new MenuFlyout();
        menu.Items.Add(MenuItem("\uE710", "新建会话", () => OpenNewChat(ws.Id)));
        menu.Items.Add(MenuItem("\uE838", "在资源管理器打开", () => SessionActions.OpenInExplorer(ws.Path)));
        menu.Items.Add(MenuItem("\uE70F", "编辑…", () => _ = EditWorkspaceAsync(ws)));
        menu.Items.Add(new MenuFlyoutSeparator());
        var up = MenuItem("\uE70E", "上移", () => MoveWorkspace(ws, -1));
        up.IsEnabled = index > 0;
        menu.Items.Add(up);
        var down = MenuItem("\uE70D", "下移", () => MoveWorkspace(ws, 1));
        down.IsEnabled = index >= 0 && index < visible.Count - 1;
        menu.Items.Add(down);
        menu.Items.Add(new MenuFlyoutSeparator());
        menu.Items.Add(MenuItem("\uED1A", "从左栏隐藏", () =>
        {
            WorkspaceActions.SetHidden(ws, hidden: true);
            RefreshSidebar();
            ReloadWorkspacesPage();
        }));
        ShowFlyout(menu, sender, args);
    }

    private void MoveWorkspace(Haiyin.Core.Models.Workspace ws, int delta)
    {
        WorkspaceActions.Move(ws, delta);
        RefreshSidebar();
        ReloadWorkspacesPage();
    }

    private async Task EditWorkspaceAsync(Haiyin.Core.Models.Workspace ws)
    {
        if (await WorkspaceActions.EditAsync(RootGrid.XamlRoot, RootGrid.ActualTheme, ws))
        {
            RefreshSidebar();
            ReloadWorkspacesPage();
        }
    }

    /// <summary>工作区页开着时，左栏改了顺序 / 隐藏 / 编辑要同步过去。</summary>
    private void ReloadWorkspacesPage()
    {
        if (ContentFrame.Content is WorkspacesPage page)
        {
            page.Refresh();
        }
    }

    // ---------------- 会话行 ----------------

    private Session? SessionById(object? tag) =>
        tag is string id ? _groups.SelectMany(g => g.Sessions).FirstOrDefault(s => s.Id == id) : null;

    private async void OnSessionCloseClick(object sender, RoutedEventArgs e)
    {
        if (SessionById((sender as FrameworkElement)?.Tag) is { } session)
        {
            await CloseSessionAsync(session);
        }
    }

    /// <summary>结束后台进程、保留离线历史；AI 在忙时先确认。</summary>
    private async Task CloseSessionAsync(Session session)
    {
        if (!await SessionActions.ConfirmStopIfBusyAsync(RootGrid.XamlRoot, RootGrid.ActualTheme, session))
        {
            return;
        }
        App.Services.Hosting?.Stop(session.Id);
        RefreshSidebar();
    }

    private void OnSessionContextRequested(UIElement sender, ContextRequestedEventArgs args)
    {
        args.Handled = true;
        if (SessionById((sender as FrameworkElement)?.Tag) is not { } session)
        {
            return;
        }
        var running = App.Services.Hosting?.IsRunning(session.Id) == true;
        var menu = new MenuFlyout();
        menu.Items.Add(MenuItem("\uE8AC", "重命名标题", () => _ = RenameSessionAsync(session)));
        if (running)
        {
            menu.Items.Add(MenuItem("\uE756", "在终端打开", () => _ = OpenSessionInTerminalAsync(session)));
        }
        else
        {
            menu.Items.Add(MenuItem("\uE768", "恢复并进入会话", () => ResumeSession(session)));
        }
        menu.Items.Add(MenuItem("\uE838", "在资源管理器打开目录", () => SessionActions.OpenInExplorer(session.Cwd)));
        menu.Items.Add(new MenuFlyoutSeparator());
        if (running)
        {
            menu.Items.Add(MenuItem("\uE711", "关闭会话", () => _ = CloseSessionAsync(session)));
        }
        else
        {
            menu.Items.Add(MenuItem("\uE74D", "从列表移除", () => RemoveSession(session)));
        }
        ShowFlyout(menu, sender, args);
    }

    private void ResumeSession(Session session)
    {
        try
        {
            App.Services.Hosting?.Resume(session.Id);
        }
        catch (Exception ex) when (ex is InvalidOperationException or IOException or System.ComponentModel.Win32Exception or ArgumentException)
        {
            ShowSidebarError("没能恢复会话", ex.Message);
        }
        OpenSession(session.Id);
        RefreshSidebar();
    }

    private void ShowSidebarError(string title, string message)
    {
        StartupInfoBar.Severity = InfoBarSeverity.Error;
        StartupInfoBar.Title = title;
        StartupInfoBar.Message = message;
        StartupInfoBar.IsOpen = true;
    }

    private async Task RenameSessionAsync(Session session)
    {
        var current = string.IsNullOrWhiteSpace(session.Title) ? "" : session.Title;
        if (await SessionActions.AskTitleAsync(RootGrid.XamlRoot, RootGrid.ActualTheme, current) is { } title)
        {
            App.Services.Hosting?.Rename(session.Id, title);
            RefreshSidebar();
        }
    }

    private async Task OpenSessionInTerminalAsync(Session session)
    {
        if (!await SessionActions.ConfirmStopIfBusyAsync(RootGrid.XamlRoot, RootGrid.ActualTheme, session))
        {
            return;
        }
        if (SessionActions.OpenInTerminal(session) is { } error)
        {
            ShowSidebarError(error.Title, error.Message);
        }
        RefreshSidebar();
    }

    /// <summary>只删会话记录，不动 CLI 的会话文件；正在看的会话被移除就回欢迎页。</summary>
    private void RemoveSession(Session session)
    {
        if (App.Services.Hosting?.Remove(session.Id) != true)
        {
            return;
        }
        if (_selectedSessionId == session.Id)
        {
            ContentFrame.Navigate(typeof(WelcomePage), null, new SuppressNavigationTransitionInfo());
        }
        RefreshSidebar();
    }

    // ---------------- 悬停与菜单小工具 ----------------

    /// <summary>悬停行：显示行内按钮（×/+），把被它盖住的元素（工具名 / 状态胶囊）藏起来。</summary>
    private void OnRowPointerEntered(object sender, PointerRoutedEventArgs e) => SetHover(sender, true);

    private void OnRowPointerExited(object sender, PointerRoutedEventArgs e) => SetHover(sender, false);

    private static void SetHover(object sender, bool hover)
    {
        if (sender is not Panel row)
        {
            return;
        }
        var action = row.Children.OfType<Button>().FirstOrDefault(b => b.Name == "HoverAction");
        if (action is null)
        {
            return;
        }
        var show = hover && action.IsEnabled;
        action.Visibility = show ? Visibility.Visible : Visibility.Collapsed;
        if (FindNamed(row, "HoverHide") is { } hidden)
        {
            hidden.Opacity = show ? 0 : 1;
        }
    }

    private static FrameworkElement? FindNamed(DependencyObject root, string name)
    {
        var count = VisualTreeHelper.GetChildrenCount(root);
        for (var i = 0; i < count; i++)
        {
            var child = VisualTreeHelper.GetChild(root, i);
            if (child is FrameworkElement { Name: var n } fe && n == name)
            {
                return fe;
            }
            if (child is not ItemsControl && FindNamed(child, name) is { } found)
            {
                return found;
            }
        }
        return null;
    }

    private static MenuFlyoutItem MenuItem(string glyph, string text, Action onClick)
    {
        var item = new MenuFlyoutItem { Text = text, Icon = new FontIcon { Glyph = glyph } };
        item.Click += (_, _) => onClick();
        return item;
    }

    private static void ShowFlyout(MenuFlyout menu, UIElement target, ContextRequestedEventArgs args)
    {
        if (args.TryGetPosition(target, out var point))
        {
            menu.ShowAt(target, point);
        }
        else
        {
            menu.ShowAt((FrameworkElement)target);
        }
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

    /// <summary>打开新建会话页；带工作区 id 时预填目录与该工作区的默认 / 上次工具（左栏 +、工作区页「新建会话」）。</summary>
    internal void OpenNewChat(string? presetWorkspaceId = null) => Navigate(typeof(NewChatPage), presetWorkspaceId);

    private void OnNewChatClick(object sender, RoutedEventArgs e) => OpenNewChat();

    private void OnSessionClick(object sender, RoutedEventArgs e)
    {
        if (sender is FrameworkElement { Tag: string id })
        {
            OpenSession(id);
        }
    }

    internal void OpenSession(string id) =>
        ContentFrame.Navigate(typeof(ChatPage), id, new SuppressNavigationTransitionInfo());

    private void OnWorkspacesClick(object sender, RoutedEventArgs e) =>
        Navigate(typeof(WorkspacesPage));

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
