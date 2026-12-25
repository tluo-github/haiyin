using Haiyin.App.Services;
using Haiyin.App.Views;
using System.Globalization;
using Haiyin.Core.Models;
using Haiyin.Core.Sidebar;
using Haiyin.Core.Storage;
using Haiyin.Core.Transcripts;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Animation;
using Microsoft.UI.Xaml.Navigation;
using Windows.Graphics;

namespace Haiyin.App;

#pragma warning disable CA1001 // _tray 在窗口 Closed 时释放
public sealed partial class MainWindow : Window
#pragma warning restore CA1001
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
        AppWindow.SetIcon(Path.Combine(AppContext.BaseDirectory, "Assets", "haiyin-tray.ico"));
        SizeAndCenter();

        ApplyAppearance(App.Services.Appearance);
        SetRightPaneOpen(App.Services.RightPaneOpen);
        _collapsed = SidebarLayout.ParseKeys(App.Services.Settings?.Get(SettingKeys.SidebarCollapsedWorkspaces));
        ContentFrame.Navigated += OnContentNavigated;
        RootGrid.ActualThemeChanged += (_, _) => UpdateThemeIcon();
        RootGrid.Loaded += (_, _) => UpdateThemeIcon();
        RefreshSidebar();
        ShowSessionPane(null);
        App.Services.EnvironmentChanged += (_, _) => DispatcherQueue.TryEnqueue(UpdateSettingsDot);
        UpdateSettingsDot();
        if (App.Services.Hosting is { } hosting)
        {
            // 托管会话状态在后台线程变化，切回 UI 线程刷新左栏；会话刚回复完顺手更新 token 统计。
            hosting.SessionChanged += (_, id) => DispatcherQueue.TryEnqueue(() =>
            {
                RefreshSidebar();
                NotifyIfNeeded(id);
                App.Services.IndexTokensInBackground();
            });
        }

        var error = App.Services.StartupError;
        StartupInfoBar.Title = "本地数据不可用";
        StartupInfoBar.Message = error ?? "";
        StartupInfoBar.IsOpen = error is not null;
        // 提示条关着时不占位（否则外边距会在对话区背景图顶上留一条缝）
        StartupInfoBar.Visibility = error is not null ? Visibility.Visible : Visibility.Collapsed;
        StartupInfoBar.Closed += (_, _) => StartupInfoBar.Visibility = Visibility.Collapsed;

        ContentFrame.Navigate(typeof(WelcomePage));
        AppWindow.Closing += OnAppWindowClosing;
        _tray = new TrayIcon(
            WinRT.Interop.WindowNative.GetWindowHandle(this),
            Path.Combine(AppContext.BaseDirectory, "Assets", "haiyin-tray.ico"),
            open: () => DispatcherQueue.TryEnqueue(BringToFront),
            exit: () => DispatcherQueue.TryEnqueue(() => _ = ExitAsync()),
            endSession: () => _exiting = true);
        Closed += (_, _) => _tray.Dispose();
        Activated += (_, e) => _windowActive = e.WindowActivationState != WindowActivationState.Deactivated;
    }

    private readonly TrayIcon _tray;
    private bool _exiting;
    private bool _windowActive = true;
    private readonly Haiyin.Core.Hosting.SessionNotificationPolicy _notificationPolicy = new();

    /// <summary>后台完成 / 等确认 / 出错时发桌面通知（窗口在前台且正看着这个会话时不发）。</summary>
    private void NotifyIfNeeded(string sessionId)
    {
        if (App.Services.Sessions?.Get(sessionId) is not { } session)
        {
            return;
        }
        var minimized = AppWindow.Presenter is OverlappedPresenter { State: OverlappedPresenterState.Minimized };
        var context = new Haiyin.Core.Hosting.NotificationContext(App.Services.NotificationsEnabled, _windowActive && !minimized && AppWindow.IsVisible, _selectedSessionId);
        var hook = session.Status is SessionStatus.Done or SessionStatus.Waiting or SessionStatus.Error ? App.Services.Hosting?.LatestHook(sessionId) : null;
        var detail = session.Status switch
        {
            SessionStatus.Done => hook?.LastReply,
            SessionStatus.Waiting => hook?.WaitingDetail ?? hook?.Detail,
            SessionStatus.Error => hook?.ErrorDetail ?? hook?.Detail,
            _ => null,
        };
        if (_notificationPolicy.Observe(session, context, detail) is { } notification)
        {
            App.Services.Notifications.Show(notification);
        }
    }

    /// <summary>点了桌面通知：窗口提到前台并打开那个会话。</summary>
    internal void OpenFromNotification(string sessionId)
    {
        BringToFront();
        if (App.Services.Sessions?.Get(sessionId) is not null)
        {
            OpenSession(sessionId);
        }
    }

    /// <summary>点 × 只收进右下角托盘，会话照常在后台跑；真正退出走托盘菜单。托盘图标没挂上时才直接退出。</summary>
    private void OnAppWindowClosing(AppWindow sender, AppWindowClosingEventArgs args)
    {
        if (_exiting)
        {
            return;
        }
        args.Cancel = true;
        if (!_tray.IsVisible)
        {
            _ = ExitAsync();
            return;
        }
        AppWindow.Hide();
        if (App.Services.Settings is { } settings && !settings.GetBool(SettingKeys.TrayHintShown, fallback: false))
        {
            settings.SetBool(SettingKeys.TrayHintShown, true);
            _tray.ShowHint("海印还在后台运行", "点右下角的海印图标可以重新打开；要退出，请右键图标选「退出海印」。");
        }
    }

    /// <summary>退出海印：还有 AI 在处理（working / waiting）时先确认，退出会结束这些会话。</summary>
    private async Task ExitAsync()
    {
        var busy = App.Services.Hosting?.BusyCount() ?? 0;
        if (busy > 0)
        {
            BringToFront();
            if (Ui.IsDialogOpen)
            {
                return;
            }
            var confirm = new ContentDialog
            {
                XamlRoot = RootGrid.XamlRoot,
                RequestedTheme = RootGrid.ActualTheme,
                Title = "还有 AI 在处理",
                Content = $"当前还有 {busy} 个 AI 会话正在处理，退出会结束它们（之后发消息能恢复会话，但这一轮不会接着做）。确定退出吗？",
                PrimaryButtonText = "退出",
                CloseButtonText = "再等等",
                DefaultButton = ContentDialogButton.Close,
            };
            if (await Ui.ShowDialogAsync(confirm) != ContentDialogResult.Primary)
            {
                return;
            }
        }
        _exiting = true;
        Close();
    }

    /// <summary>更新前直接结束进程时先摘掉图标，免得托盘里留个空壳。</summary>
    internal void RemoveTrayIcon() => _tray.Dispose();

    /// <summary>导入数据库后：外观按导入的设置、左栏与右栏重读（中栏留在设置页显示导入结果）。</summary>
    internal void AfterDataImported()
    {
        _collapsed = SidebarLayout.ParseKeys(App.Services.Settings?.Get(SettingKeys.SidebarCollapsedWorkspaces));
        _extraOffline.Clear();
        _filter = SidebarFilter.All;
        ApplyAppearance(App.Services.Appearance);
        SetRightPaneOpen(App.Services.RightPaneOpen);
        RefreshSidebar();
        ShowSessionPane(null);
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
        var attention = summary.Waiting + summary.Error;
        RailBadge.Visibility = attention > 0 ? Visibility.Visible : Visibility.Collapsed;
        RailBadgeText.Text = attention.ToString(CultureInfo.CurrentCulture);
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
        _lastSessionId = selected ?? _lastSessionId;
        UpdateShell(e.SourcePageType);
        if (selected is null)
        {
            ShowSessionPane(null);
        }
        if (selected != _selectedSessionId)
        {
            _selectedSessionId = selected;
            RefreshSidebar();
        }
    }

    private string? _lastSessionId;

    /// <summary>图标栏高亮、标题栏页名；会话列表与右栏只在会话页（含欢迎页）出现，其余页面占满。</summary>
    private void UpdateShell(Type page)
    {
        var chats = page == typeof(ChatPage) || page == typeof(WelcomePage);
        foreach (var (button, on) in new[]
        {
            (RailChats, chats), (RailSkills, page == typeof(SkillsPage)), (RailWorkspaces, page == typeof(WorkspacesPage)),
            (RailWechat, page == typeof(WeChatPage)), (RailSettings, page == typeof(SettingsPage) || page == typeof(ToolsPage) || page == typeof(RolesPage)),
            (RailAccounts, page == typeof(AccountsPage)),
        })
        {
            button.Style = Ui.Style(on ? "RailButtonSelectedStyle" : "RailButtonStyle");
        }
        PageTitleText.Text = chats ? "会话"
            : page == typeof(SkillsPage) ? "技能与卡片"
            : page == typeof(WorkspacesPage) ? "工作区"
            : page == typeof(WeChatPage) ? "微信流"
            : page == typeof(AccountsPage) ? "账号与额度" : "设置";
        ListPane.Visibility = chats ? Visibility.Visible : Visibility.Collapsed;
        ListColumn.Width = new GridLength(chats ? ListPaneWidth : 0);
        var hasPane = page == typeof(ChatPage);
        RightPaneToggle.Visibility = hasPane ? Visibility.Visible : Visibility.Collapsed;
        SetRightPaneOpen(hasPane && App.Services.RightPaneOpen);
    }

    private const double ListPaneWidth = 290;

    /// <summary>回到会话页：优先打开上次看的会话。</summary>
    private void OnChatsClick(object sender, RoutedEventArgs e)
    {
        if (ContentFrame.CurrentSourcePageType == typeof(ChatPage))
        {
            return;
        }
        if (_lastSessionId is { } id && App.Services.Sessions?.Get(id) is not null)
        {
            OpenSession(id);
        }
        else
        {
            Navigate(typeof(WelcomePage));
        }
    }

    private void OnThemeClick(object sender, RoutedEventArgs e)
    {
        var next = RootGrid.ActualTheme == ElementTheme.Dark ? AppAppearance.Light : AppAppearance.Dark;
        App.Services.Appearance = next;
        ApplyAppearance(next);
        (ContentFrame.Content as SettingsPage)?.SyncAppearance(next);
    }

    private void UpdateThemeIcon()
    {
        var dark = RootGrid.ActualTheme == ElementTheme.Dark;
        Ui.UpdateThemeBrushes(dark);
        RailThemeIcon.Glyph = dark ? "\uE706" : "\uE708";
        ToolTipService.SetToolTip(RailTheme, dark ? "切到浅色" : "切到暗夜");
    }

    private async void OnAddWorkspaceClick(object sender, RoutedEventArgs e)
    {
        try
        {
            if (await Pickers.PickFolderAsync() is { } folder && WorkspaceActions.Add(folder, out _) is not null)
            {
                RefreshSidebar();
            }
        }
        catch (InvalidOperationException ex)
        {
            ShowSidebarError("没打开选择框", ex.Message);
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
            menu.Items.Add(MenuItem("\uE756", "在终端打开", () => OpenSessionInTerminal(session)));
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
        StartupInfoBar.Visibility = Visibility.Visible;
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

    private void OpenSessionInTerminal(Session session)
    {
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

    private void UpdateSettingsDot() =>
        SettingsDot.Visibility = App.Services.NeedsSetupAttention ? Visibility.Visible : Visibility.Collapsed;

    // ---------------- 右栏：当前会话 ----------------

    private const int PaneFileLimit = 30;

    /// <summary>右栏显示当前会话的工作目录、概览与关联文件；null 显示空态。</summary>
    internal void ShowSessionPane(SessionPaneInfo? info)
    {
        RightPaneContent.Children.Clear();
        if (info is null)
        {
            RightPaneContent.Children.Add(PaneSection("当前会话", PaneCard(new TextBlock
            {
                Text = "选中一个会话后，这里显示它的工作目录、运行概览和对话里用到的文件。",
                Style = Ui.Style("TertiaryCaptionStyle"),
                TextWrapping = TextWrapping.Wrap,
            })));
            return;
        }
        var s = info.Session;

        // 工作目录
        var dir = new StackPanel { Spacing = 6 };
        var head = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        var icon = Ui.Icon(WorkspaceLook.GlyphOf(info.Workspace?.Icon), "WorkspaceIconDefaultStyle", 16);
        if (WorkspaceBrushes.For(info.Workspace) is { } brush)
        {
            icon.Foreground = brush;
        }
        head.Children.Add(icon);
        head.Children.Add(new TextBlock
        {
            Text = info.Workspace?.Name ?? WorkspaceLook.NameOrFolder(null, s.Cwd),
            Style = Ui.Style("BodyStrongTextBlockStyle"),
            TextTrimming = TextTrimming.CharacterEllipsis,
        });
        dir.Children.Add(head);
        dir.Children.Add(new TextBlock { Text = s.Cwd, Style = Ui.Style("TertiaryCaptionStyle"), TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true });
        var dirActions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
        dirActions.Children.Add(Ui.SubtleButton("\uE838", "资源管理器", "在资源管理器打开工作目录", (_, _) => SessionActions.OpenInExplorer(s.Cwd)));
        dirActions.Children.Add(Ui.SubtleButton("\uE756", "终端", "在 Windows Terminal 里打开这个目录（不影响后台会话）", (_, _) =>
        {
            if (WorkspaceActions.OpenTerminal(s.Cwd) is { } error)
            {
                ShowSidebarError("没能打开终端", error);
            }
        }));
        dir.Children.Add(dirActions);
        RightPaneContent.Children.Add(PaneSection("工作目录", PaneCard(dir)));

        // 会话概览
        var overview = new StackPanel { Spacing = 6 };
        var (statusText, _) = ChatPage.StatusText(s.Status, info.Running);
        overview.Children.Add(PaneRow("工具", s.Tool == SessionTool.Claude ? "Claude Code" : "agy"));
        if (s.Tool == SessionTool.Claude && App.Services.ClaudeAccounts.List().Count > 0)
        {
            overview.Children.Add(PaneRow("账号", App.Services.ClaudeAccountLabel(s.Account)));
        }
        if (App.Services.Roles?.Get(s.RoleId) is { } role)
        {
            overview.Children.Add(PaneRow("角色", role.Name));
        }
        overview.Children.Add(PaneRow("状态", statusText));
        if (info.Stats?.Model is { } model)
        {
            overview.Children.Add(PaneRow("模型", model));
        }
        var working = info.Running && s.Status == SessionStatus.Working;
        if (info.Stats?.Duration(working, DateTimeOffset.Now) is { } duration)
        {
            overview.Children.Add(PaneRow("时长", SessionStatsSnapshot.FormatDuration(duration)));
        }
        overview.Children.Add(PaneRow("消息", string.Format(CultureInfo.CurrentCulture, "{0} 条", info.Messages)));
        if (info.TurnOutputTokens > 0)
        {
            overview.Children.Add(PaneRow("本轮输出", Tokens(info.TurnOutputTokens)));
        }
        if (info.Stats is { } stats)
        {
            if (stats.ContextTokens > 0)
            {
                overview.Children.Add(PaneRow("上下文", Tokens(stats.ContextTokens)));
            }
            if (stats.TotalTokens > 0)
            {
                overview.Children.Add(new Microsoft.UI.Xaml.Shapes.Rectangle { Height = 1, Style = Ui.Style("PaneDividerStyle") });
                overview.Children.Add(PaneRow("Token", Tokens(stats.TotalTokens)));
                foreach (var (label, value) in new[]
                {
                    ("输入", stats.InputTokens), ("输出", stats.OutputTokens), ("缓存读", stats.CacheReadTokens), ("缓存写", stats.CacheWriteTokens),
                })
                {
                    if (value > 0)
                    {
                        overview.Children.Add(PaneRow(label, string.Format(CultureInfo.CurrentCulture, "{0} · {1:0}%", Tokens(value), 100.0 * value / stats.TotalTokens)));
                    }
                }
                if (stats.ReasoningTokens > 0)
                {
                    overview.Children.Add(PaneRow("推理", Tokens(stats.ReasoningTokens) + "（已含在输出里）"));
                }
            }
        }
        RightPaneContent.Children.Add(PaneSection("会话概览", PaneCard(overview)));

        // 关联文件
        var files = new StackPanel { Spacing = 2 };
        if (info.Files.Count == 0)
        {
            files.Children.Add(new TextBlock
            {
                Text = "对话里读写过的文件、拖进来的文件和图片会列在这里。",
                Style = Ui.Style("TertiaryCaptionStyle"),
                TextWrapping = TextWrapping.Wrap,
            });
        }
        foreach (var file in info.Files.Take(PaneFileLimit))
        {
            files.Children.Add(FileRow(file));
        }
        if (info.Files.Count > PaneFileLimit)
        {
            files.Children.Add(new TextBlock
            {
                Text = string.Format(CultureInfo.CurrentCulture, "还有 {0} 个更早的文件未列出", info.Files.Count - PaneFileLimit),
                Style = Ui.Style("TertiaryCaptionStyle"),
                Margin = new Thickness(8, 4, 0, 0),
            });
        }
        var title = info.Files.Count == 0 ? "关联文件" : string.Format(CultureInfo.CurrentCulture, "关联文件 · {0}", info.Files.Count);
        RightPaneContent.Children.Add(PaneSection(title, PaneCard(files, padding: info.Files.Count == 0 ? 12 : 4)));

        // 步骤清单（与对话区同一份数据、同样的显隐规则）
        if (info.Stats?.Steps is { } plan && SessionStepPlan.ShouldShow(plan, working))
        {
            var steps = new StackPanel { Spacing = 6 };
            foreach (var step in plan.Steps)
            {
                steps.Children.Add(StepRows.Row(step));
            }
            RightPaneContent.Children.Add(PaneSection($"步骤 · {plan.CompletedCount}/{plan.Steps.Count}", PaneCard(steps)));
        }
    }

    private static string Tokens(long n) => WorkingActivityExtractor.FormatTokens(n);

    private static StackPanel PaneSection(string title, UIElement body)
    {
        var section = new StackPanel { Spacing = 8 };
        section.Children.Add(new TextBlock { Text = title, Style = Ui.Style("SectionHeaderTextStyle") });
        section.Children.Add(body);
        return section;
    }

    private static Border PaneCard(UIElement child, double padding = 12) => new()
    {
        Style = Ui.Style("WorkspaceCardStyle"),
        Padding = new Thickness(padding),
        Child = child,
    };

    private static Grid PaneRow(string label, string value)
    {
        var row = new Grid { ColumnSpacing = 10 };
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(56) });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        row.Children.Add(new TextBlock { Text = label, Style = Ui.Style("SecondaryTextStyle"), FontSize = 12.5, VerticalAlignment = VerticalAlignment.Top });
        var text = new TextBlock { Text = value, FontSize = 12.5, TextWrapping = TextWrapping.Wrap, TextAlignment = TextAlignment.Right };
        Grid.SetColumn(text, 1);
        row.Children.Add(text);
        return row;
    }

    /// <summary>关联文件一行：图片点开预览，文件用默认程序打开，文件夹在资源管理器打开；右键可在资源管理器里定位。</summary>
    private Button FileRow(Haiyin.Core.Transcripts.SessionFile file)
    {
        var glyph = file.Kind switch
        {
            Haiyin.Core.Transcripts.SessionFileKind.Folder => "\uE8B7",
            Haiyin.Core.Transcripts.SessionFileKind.Image => "\uEB9F",
            _ => "\uE8A5",
        };
        var content = new Grid { ColumnSpacing = 8 };
        content.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        content.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        content.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        content.Children.Add(Ui.Icon(glyph, "WorkspaceIconDefaultStyle", 14));
        var name = new TextBlock { Text = file.Name, FontSize = 13, TextTrimming = TextTrimming.CharacterEllipsis, VerticalAlignment = VerticalAlignment.Center };
        Grid.SetColumn(name, 1);
        content.Children.Add(name);
        var tag = file.Written ? "改过" : file.Attached ? "附件" : null;
        if (tag is not null)
        {
            var badge = new TextBlock { Text = tag, Style = Ui.Style("TertiaryCaptionStyle"), VerticalAlignment = VerticalAlignment.Center };
            Grid.SetColumn(badge, 2);
            content.Children.Add(badge);
        }
        var button = new Button
        {
            Style = Ui.Style("NavButtonStyle"),
            Padding = new Thickness(8, 5, 8, 5),
            Content = content,
            HorizontalContentAlignment = HorizontalAlignment.Stretch,
        };
        ToolTipService.SetToolTip(button, file.Path);
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(button, file.Name);
        button.Click += async (_, _) =>
        {
            switch (file.Kind)
            {
                case Haiyin.Core.Transcripts.SessionFileKind.Image:
                    await ImagePreview.ShowAsync(RootGrid.XamlRoot, RootGrid.ActualTheme, file.Path);
                    break;
                case Haiyin.Core.Transcripts.SessionFileKind.Folder:
                    SessionActions.OpenInExplorer(file.Path);
                    break;
                case Haiyin.Core.Transcripts.SessionFileKind.File when MarkdownPreview.IsMarkdown(file.Path):
                    await MarkdownPreview.ShowAsync(RootGrid.XamlRoot, RootGrid.ActualTheme, file.Path);
                    break;
                default:
                    if (!ImagePreview.OpenWithDefault(file.Path))
                    {
                        ShowSidebarError("没能打开文件", file.Path);
                    }
                    break;
            }
        };
        var menu = new MenuFlyout();
        menu.Items.Add(MenuItem("\uE838", "在资源管理器中定位", () => SessionActions.RevealInExplorer(file.Path)));
        menu.Items.Add(MenuItem("\uE8C8", "复制路径", () => Ui.CopyText(file.Path)));
        button.ContextFlyout = menu;
        return button;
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

    /// <summary>弹出新建对话；带工作区 id 时预填目录与该工作区的默认 / 上次工具（左栏 +、工作区页「新建会话」）。不打断当前页面。</summary>
    internal async void OpenNewChat(string? presetWorkspaceId = null)
    {
        try
        {
            var preset = presetWorkspaceId is null ? null : App.Services.Workspaces?.Get(presetWorkspaceId);
            var (sessionId, wantTools) = await NewChatDialog.ShowAsync(RootGrid.XamlRoot, RootGrid.ActualTheme, preset);
            if (sessionId is not null)
            {
                RefreshSidebar();
                OpenSession(sessionId);
            }
            else if (wantTools)
            {
                Navigate(typeof(ToolsPage));
            }
        }
#pragma warning disable CA1031 // async void：弹窗出错只记录，不能让 App 崩
        catch (Exception ex)
#pragma warning restore CA1031
        {
            System.Diagnostics.Debug.WriteLine($"新建对话弹窗失败：{ex}");
        }
    }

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

    private void OnAccountsClick(object sender, RoutedEventArgs e) =>
        Navigate(typeof(AccountsPage));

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

    internal void BringToFront()
    {
        AppWindow.Show();
        if (AppWindow.Presenter is OverlappedPresenter { State: OverlappedPresenterState.Minimized } presenter)
        {
            presenter.Restore();
        }
        Activate();
        var hwnd = WinRT.Interop.WindowNative.GetWindowHandle(this);
        _ = NativeMethods.SetForegroundWindow(hwnd);
    }

    private void OnSettingsClick(object sender, RoutedEventArgs e) =>
        Navigate(typeof(SettingsPage));

    private void OnToggleRightPaneClick(object sender, RoutedEventArgs e)
    {
        var open = RightPane.Visibility != Visibility.Visible;
        SetRightPaneOpen(open);
        App.Services.RightPaneOpen = open;
    }
}
