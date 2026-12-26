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

    // 左栏局部状态：筛选与「加载更多」只在本次运行有效；折叠与未读集合持久化到 settings。
    private SidebarFilter _filter = SidebarFilter.All;
    private readonly Dictionary<string, int> _extraOffline = new(StringComparer.Ordinal);
    private HashSet<string> _collapsed = new(StringComparer.Ordinal);
    private UnreadTracker _unread = new();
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
        _unread = new UnreadTracker(UnreadTracker.ParseIds(App.Services.Settings?.Get(SettingKeys.UnreadSessions)));
        ContentFrame.Navigated += OnContentNavigated;
        RootGrid.ActualThemeChanged += (_, _) => UpdateThemeIcon();
        RootGrid.Loaded += (_, _) => UpdateThemeIcon();
        RootGrid.PreviewKeyDown += (_, e) =>
        {
            if (e.Key == Windows.System.VirtualKey.Escape)
            {
                if (ImageLightbox.Visibility == Visibility.Visible)
                {
                    CloseImageLightbox();
                    e.Handled = true;
                }
                else if (MarkdownReaderOverlay.Visibility == Visibility.Visible)
                {
                    CloseMarkdownReader();
                    e.Handled = true;
                }
            }
        };
        RefreshSidebar();
        _unread.Seed(_groups.SelectMany(g => g.Sessions));
        ShowSessionPane(null);
        App.Services.EnvironmentChanged += (_, _) => DispatcherQueue.TryEnqueue(UpdateSettingsDot);
        UpdateSettingsDot();
        if (App.Services.Hosting is { } hosting)
        {
            // 托管会话状态在后台线程变化，切回 UI 线程刷新左栏并更新未读红点。
            hosting.SessionChanged += (_, id) => DispatcherQueue.TryEnqueue(() =>
            {
                ObserveUnread(id);
                RefreshSidebar();
                NotifyIfNeeded(id);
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
        Activated += (_, e) =>
        {
            _windowActive = e.WindowActivationState != WindowActivationState.Deactivated;
            if (_windowActive && _selectedSessionId is { } id && _unread.MarkRead(id))
            {
                SaveUnread();
                RenderSidebar();
            }
        };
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

    /// <summary>开机带 --minimized 启动时直接藏进托盘，不弹提示气泡、不抢前台焦点；托盘没挂上时返回 false 回退正常显示。</summary>
    internal bool StartHiddenInTray()
    {
        if (!_tray.IsVisible)
        {
            return false;
        }
        _windowActive = false;
        AppWindow.Hide();
        return true;
    }

    /// <summary>更新前直接结束进程时先摘掉图标，免得托盘里留个空壳。</summary>
    internal void RemoveTrayIcon() => _tray.Dispose();

    /// <summary>导入数据库后：外观按导入的设置、左栏与右栏重读（中栏留在设置页显示导入结果）。</summary>
    internal void AfterDataImported()
    {
        _collapsed = SidebarLayout.ParseKeys(App.Services.Settings?.Get(SettingKeys.SidebarCollapsedWorkspaces));
        _unread = new UnreadTracker(UnreadTracker.ParseIds(App.Services.Settings?.Get(SettingKeys.UnreadSessions)));
        _extraOffline.Clear();
        _filter = SidebarFilter.All;
        ApplyAppearance(App.Services.Appearance);
        SetRightPaneOpen(App.Services.RightPaneOpen);
        RefreshSidebar();
        _unread.Seed(_groups.SelectMany(g => g.Sessions));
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
        if (_unread.Prune(_groups.SelectMany(g => g.Sessions).Select(s => s.Id)))
        {
            SaveUnread();
        }
        var unreadIds = _unread.Snapshot();
        GroupsList.ItemsSource = views.Select(v => new SidebarGroupItem(v, _selectedSessionId, unreadIds)).ToList();
        EmptyWorkspacesText.Visibility = _groups.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
        FilterEmptyPanel.Visibility = _groups.Count > 0 && views.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
        FilterEmptyText.Text = _filter switch
        {
            SidebarFilter.Waiting => "没有等你回复的会话。",
            SidebarFilter.Error => "没有出错的会话。",
            _ => "没有在线的会话。",
        };

        SummaryPanel.Visibility = summary.Online + summary.Waiting + summary.Error > 0 ? Visibility.Visible : Visibility.Collapsed;
        MarkAllReadButton.Visibility = unreadIds.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
        var attention = Math.Max(summary.Waiting + summary.Error, unreadIds.Count);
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
        CloseMarkdownReader();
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
            if (selected is not null && _unread.MarkRead(selected))
            {
                SaveUnread();
            }
            RefreshSidebar();
        }
    }

    private void ObserveUnread(string sessionId)
    {
        if (App.Services.Sessions?.Get(sessionId) is not { } session)
        {
            return;
        }
        var minimized = AppWindow.Presenter is OverlappedPresenter { State: OverlappedPresenterState.Minimized };
        var active = _windowActive && !minimized && AppWindow.IsVisible;
        if (_unread.Observe(session, sessionId == _selectedSessionId, active))
        {
            SaveUnread();
        }
    }

    private void SaveUnread() =>
        App.Services.Settings?.Set(SettingKeys.UnreadSessions, UnreadTracker.FormatIds(_unread.Snapshot()));

    private void OnMarkAllReadClick(object sender, RoutedEventArgs e)
    {
        if (_unread.MarkAllRead())
        {
            SaveUnread();
            RenderSidebar();
        }
    }

    private string? _lastSessionId;

    /// <summary>图标栏高亮、标题栏页名；会话列表在会话页（含欢迎页与微信流目录）出现，其余页面占满。</summary>
    private void UpdateShell(Type page)
    {
        var chats = page == typeof(ChatPage) || page == typeof(WelcomePage) || page == typeof(WeChatPage);
        var settings = page == typeof(SettingsPage) || page == typeof(ToolsPage) || page == typeof(RolesPage) || page == typeof(WorkspacesPage);
        foreach (var (button, bar, on) in new[]
        {
            (RailChats, RailChatsBar, chats),
            (RailSkills, RailSkillsBar, page == typeof(SkillsPage)),
            (RailAccounts, RailAccountsBar, page == typeof(AccountsPage)),
            (RailSettings, RailSettingsBar, settings),
        })
        {
            button.Style = Ui.Style(on ? "RailButtonSelectedStyle" : "RailButtonStyle");
            bar.Visibility = on ? Visibility.Visible : Visibility.Collapsed;
        }
        PageTitleText.Text = page == typeof(WeChatPage) ? "微信流"
            : chats ? "会话"
            : page == typeof(SkillsPage) ? "技能与卡片"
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
        if (string.Equals(Path.TrimEndingDirectorySeparator(ws.Path), Path.TrimEndingDirectorySeparator(App.Services.WeChatRoot), StringComparison.OrdinalIgnoreCase))
        {
            menu.Items.Add(MenuItem("\uE8F2", "查看微信流聊天记录", () => Navigate(typeof(WeChatPage))));
        }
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
        if (_unread.IsUnread(session.Id))
        {
            menu.Items.Add(MenuItem("\uE73E", "标为已读", () =>
            {
                if (_unread.MarkRead(session.Id))
                {
                    SaveUnread();
                    RenderSidebar();
                }
            }));
        }
        menu.Items.Add(MenuItem("\uE8AC", "重命名标题", () => _ = RenameSessionAsync(session)));
        if (running)
        {
            menu.Items.Add(MenuItem("\uE756", "在终端打开", () => OpenSessionInTerminal(session)));
        }
        else
        {
            menu.Items.Add(MenuItem("\uE8A5", "打开会话", () => OpenSession(session.Id)));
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

    private async void OpenSessionInTerminal(Session session)
    {
        if (await SessionActions.OpenInTerminalAsync(session) is { } error)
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
    private bool _paneDetailsExpanded;

    /// <summary>右栏按小白常用度排布：顶部项目快捷行 → 项目文档 → 关联文件 → 步骤 → 默认折叠的会话详情（Token/目录/终端）。</summary>
    internal void ShowSessionPane(SessionPaneInfo? info)
    {
        RightPaneContent.Children.Clear();
        if (info is null)
        {
            RightPaneContent.Children.Add(PaneSection("当前会话", PaneCard(new TextBlock
            {
                Text = "选中一个会话后，这里显示项目文档、对话里用到的文件和会话详情。",
                Style = Ui.Style("TertiaryCaptionStyle"),
                TextWrapping = TextWrapping.Wrap,
            })));
            return;
        }
        var s = info.Session;

        // 顶部一行轻量化项目条：项目图标 + 名称 + 一键打开文件夹
        var projRow = new Grid { ColumnSpacing = 8 };
        projRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        projRow.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        projRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var icon = Ui.Icon(WorkspaceLook.GlyphOf(info.Workspace?.Icon), "WorkspaceIconDefaultStyle", 15);
        if (WorkspaceBrushes.For(info.Workspace) is { } brush)
        {
            icon.Foreground = brush;
        }
        projRow.Children.Add(icon);
        var projName = new TextBlock
        {
            Text = info.Workspace?.Name ?? WorkspaceLook.NameOrFolder(null, s.Cwd),
            Style = Ui.Style("BodyStrongTextBlockStyle"),
            TextTrimming = TextTrimming.CharacterEllipsis,
            VerticalAlignment = VerticalAlignment.Center,
        };
        Grid.SetColumn(projName, 1);
        projRow.Children.Add(projName);
        var openFolderBtn = new Button
        {
            Style = Ui.Style("IconButtonStyle"),
            Width = 28,
            Height = 28,
            Content = Ui.Icon("\uE838", "WorkspaceIconDefaultStyle", 13),
        };
        ToolTipService.SetToolTip(openFolderBtn, $"打开文件夹：{s.Cwd}");
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(openFolderBtn, "在资源管理器打开文件夹");
        openFolderBtn.Click += (_, _) => SessionActions.OpenInExplorer(s.Cwd);
        Grid.SetColumn(openFolderBtn, 2);
        projRow.Children.Add(openFolderBtn);
        RightPaneContent.Children.Add(PaneCard(projRow, padding: 10));

        // 项目文档放最前面，打开会话即可直接阅读 README / 文档
        var projectDocs = ProjectDocs.Scan(s.Cwd);
        if (!projectDocs.IsEmpty)
        {
            var docsPanel = new StackPanel { Spacing = 2 };
            const int docLimit = 8;
            foreach (var docPath in projectDocs.All.Take(docLimit))
            {
                docsPanel.Children.Add(ProjectDocRow(docPath, s.Cwd));
            }
            if (projectDocs.TotalCount > docLimit)
            {
                docsPanel.Children.Add(new TextBlock
                {
                    Text = string.Format(CultureInfo.CurrentCulture, "共 {0} 篇文档（仅展示前 {1} 篇）", projectDocs.TotalCount, docLimit),
                    Style = Ui.Style("TertiaryCaptionStyle"),
                    Margin = new Thickness(8, 4, 0, 0),
                });
            }
            RightPaneContent.Children.Add(PaneSection(
                string.Format(CultureInfo.CurrentCulture, "项目文档 · {0}", projectDocs.TotalCount),
                PaneCard(docsPanel, padding: 4)));
        }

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
        var working = info.Running && s.Status == SessionStatus.Working;
        if (info.Stats?.Steps is { } plan && SessionStepPlan.ShouldShow(plan, working))
        {
            var steps = new StackPanel { Spacing = 6 };
            foreach (var step in plan.Steps)
            {
                steps.Children.Add(StepRows.Row(step));
            }
            RightPaneContent.Children.Add(PaneSection($"步骤 · {plan.CompletedCount}/{plan.Steps.Count}", PaneCard(steps)));
        }

        // 会话详情（默认折叠，点开看路径、模型、Token 明细与终端入口）
        var detailsBody = new StackPanel
        {
            Spacing = 6,
            Margin = new Thickness(12, 0, 12, 12),
            Visibility = _paneDetailsExpanded ? Visibility.Visible : Visibility.Collapsed,
        };
        var (statusText, _) = ChatPage.StatusText(s.Status, info.Running);
        detailsBody.Children.Add(PaneRow("工具", s.Tool == SessionTool.Claude ? "Claude Code" : "agy"));
        var showAccount = s.Tool == SessionTool.Claude
            ? App.Services.ClaudeAccounts.List().Count > 0
            : App.Services.AgyAccounts.List().Count > 1;
        if (showAccount)
        {
            detailsBody.Children.Add(PaneRow("账号", App.Services.AccountLabel(s.Tool, s.Account)));
        }
        if (App.Services.Roles?.Get(s.RoleId) is { } role)
        {
            detailsBody.Children.Add(PaneRow("角色", role.Name));
        }
        if (info.Running)
        {
            detailsBody.Children.Add(PaneRow("状态", statusText));
        }
        if (info.Stats?.Model is { } model)
        {
            detailsBody.Children.Add(PaneRow("模型", model));
        }
        if (info.Stats?.Duration(working, DateTimeOffset.Now) is { } duration)
        {
            detailsBody.Children.Add(PaneRow("时长", SessionStatsSnapshot.FormatDuration(duration)));
        }
        detailsBody.Children.Add(PaneRow("消息", string.Format(CultureInfo.CurrentCulture, "{0} 条", info.Messages)));
        if (info.TurnOutputTokens > 0)
        {
            detailsBody.Children.Add(PaneRow("本轮输出", Tokens(info.TurnOutputTokens)));
        }
        if (info.Stats is { } stats)
        {
            if (stats.ContextTokens > 0)
            {
                detailsBody.Children.Add(PaneRow("上下文", Tokens(stats.ContextTokens)));
            }
            if (stats.TotalTokens > 0)
            {
                detailsBody.Children.Add(new Microsoft.UI.Xaml.Shapes.Rectangle { Height = 1, Style = Ui.Style("PaneDividerStyle") });
                detailsBody.Children.Add(PaneRow("Token", Tokens(stats.TotalTokens)));
                foreach (var (label, value) in new[]
                {
                    ("输入", stats.InputTokens), ("输出", stats.OutputTokens), ("缓存读", stats.CacheReadTokens), ("缓存写", stats.CacheWriteTokens),
                })
                {
                    if (value > 0)
                    {
                        detailsBody.Children.Add(PaneRow(label, string.Format(CultureInfo.CurrentCulture, "{0} · {1:0}%", Tokens(value), 100.0 * value / stats.TotalTokens)));
                    }
                }
                if (stats.ReasoningTokens > 0)
                {
                    detailsBody.Children.Add(PaneRow("推理", Tokens(stats.ReasoningTokens) + "（已含在输出里）"));
                }
            }
        }
        detailsBody.Children.Add(new Microsoft.UI.Xaml.Shapes.Rectangle { Height = 1, Style = Ui.Style("PaneDividerStyle"), Margin = new Thickness(0, 4, 0, 2) });
        detailsBody.Children.Add(new TextBlock { Text = s.Cwd, Style = Ui.Style("TertiaryCaptionStyle"), TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true });
        var dirActions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4, Margin = new Thickness(0, 2, 0, 0) };
        dirActions.Children.Add(Ui.SubtleButton("\uE838", "打开目录", "在资源管理器打开工作目录", (_, _) => SessionActions.OpenInExplorer(s.Cwd)));
        dirActions.Children.Add(Ui.SubtleButton("\uE756", "打开终端", "在 Windows Terminal 里打开这个目录", (_, _) =>
        {
            if (WorkspaceActions.OpenTerminal(s.Cwd) is { } error)
            {
                ShowSidebarError("没能打开终端", error);
            }
        }));
        detailsBody.Children.Add(dirActions);

        var detailsChevron = Ui.Icon(_paneDetailsExpanded ? "\uE70E" : "\uE70D", "WorkspaceIconDefaultStyle", 10);
        var detailsHeaderGrid = new Grid { ColumnSpacing = 8 };
        detailsHeaderGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        detailsHeaderGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var summaryHint = info.Stats?.Model is { } m ? $"会话详情 · {m}" : "会话详情";
        detailsHeaderGrid.Children.Add(new TextBlock
        {
            Text = summaryHint,
            Style = Ui.Style("SecondaryTextStyle"),
            FontSize = 12.5,
            TextTrimming = TextTrimming.CharacterEllipsis,
            VerticalAlignment = VerticalAlignment.Center,
        });
        Grid.SetColumn(detailsChevron, 1);
        detailsHeaderGrid.Children.Add(detailsChevron);
        var detailsToggle = new Button
        {
            Style = Ui.Style("SubtleButtonStyle"),
            HorizontalAlignment = HorizontalAlignment.Stretch,
            HorizontalContentAlignment = HorizontalAlignment.Stretch,
            Padding = new Thickness(12, 9, 12, 9),
            Content = detailsHeaderGrid,
        };
        detailsToggle.Click += (_, _) =>
        {
            _paneDetailsExpanded = !_paneDetailsExpanded;
            detailsBody.Visibility = _paneDetailsExpanded ? Visibility.Visible : Visibility.Collapsed;
            detailsChevron.Glyph = _paneDetailsExpanded ? "\uE70E" : "\uE70D";
        };
        var detailsContainer = new StackPanel();
        detailsContainer.Children.Add(detailsToggle);
        detailsContainer.Children.Add(detailsBody);
        RightPaneContent.Children.Add(PaneCard(detailsContainer, padding: 0));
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
        if (file.Kind == Haiyin.Core.Transcripts.SessionFileKind.File && MarkdownPreview.IsMarkdown(file.Path))
        {
            menu.Items.Add(MenuItem("\uE8A5", "在海印内阅读", () => _ = OpenMarkdownReaderAsync(file.Path)));
            if (Haiyin.Core.Setup.ZhiyueApp.IsInstalled())
            {
                menu.Items.Add(MenuItem("\uE8A7", "在指月打开", () => _ = MarkdownPreview.OpenInZhiyue(file.Path)));
            }
            menu.Items.Add(new MenuFlyoutSeparator());
        }
        menu.Items.Add(MenuItem("\uE838", "在资源管理器中定位", () => SessionActions.RevealInExplorer(file.Path)));
        menu.Items.Add(MenuItem("\uE8C8", "复制路径", () => Ui.CopyText(file.Path)));
        button.ContextFlyout = menu;
        return button;
    }

    /// <summary>项目文档一行：按设置直接在海印宽屏阅读或交给指月，右键可两选一 / 定位 / 复制路径。</summary>
    private Button ProjectDocRow(string path, string rootDir)
    {
        var rel = ProjectDocs.RelativePath(path, rootDir);
        var content = new Grid { ColumnSpacing = 8 };
        content.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        content.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        content.Children.Add(Ui.Icon("\uE8A5", "WorkspaceIconDefaultStyle", 14));
        var name = new TextBlock { Text = rel, FontSize = 12.5, TextTrimming = TextTrimming.CharacterEllipsis, VerticalAlignment = VerticalAlignment.Center };
        Grid.SetColumn(name, 1);
        content.Children.Add(name);
        var button = new Button
        {
            Style = Ui.Style("NavButtonStyle"),
            Padding = new Thickness(8, 5, 8, 5),
            Content = content,
            HorizontalContentAlignment = HorizontalAlignment.Stretch,
        };
        ToolTipService.SetToolTip(button, path);
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(button, rel);
        button.Click += async (_, _) => await MarkdownPreview.ShowAsync(RootGrid.XamlRoot, RootGrid.ActualTheme, path);
        var menu = new MenuFlyout();
        menu.Items.Add(MenuItem("\uE8A5", "在海印内阅读", () => _ = OpenMarkdownReaderAsync(path)));
        if (Haiyin.Core.Setup.ZhiyueApp.IsInstalled())
        {
            menu.Items.Add(MenuItem("\uE8A7", "在指月打开", () => _ = MarkdownPreview.OpenInZhiyue(path)));
        }
        menu.Items.Add(new MenuFlyoutSeparator());
        menu.Items.Add(MenuItem("\uE838", "在资源管理器中定位", () => SessionActions.RevealInExplorer(path)));
        menu.Items.Add(MenuItem("\uE8C8", "复制路径", () => Ui.CopyText(path)));
        button.ContextFlyout = menu;
        return button;
    }

    // ---------------- 右侧内嵌 Markdown 预览栏（对齐 Mac 端 FilePreviewPane，左边缘可自由拖拽调宽） ----------------

    private string? _mdCurrentPath;
    private readonly Stack<string> _mdHistory = new();
    private double? _mdPaneWidth;
    private bool _mdResizing;
    private double _mdResizeStartX;
    private double _mdResizeStartWidth;

    internal async Task OpenMarkdownReaderAsync(string path, bool pushHistory = true)
    {
        if (string.IsNullOrWhiteSpace(path))
        {
            return;
        }
        if (pushHistory && _mdCurrentPath is { } prev && !string.Equals(prev, path, StringComparison.OrdinalIgnoreCase))
        {
            _mdHistory.Push(prev);
        }
        _mdCurrentPath = path;
        var hasZhiyue = Haiyin.Core.Setup.ZhiyueApp.IsInstalled();
        MdTitleText.Text = Path.GetFileName(path);
        MdPathText.Text = path;
        MdBackButton.Visibility = _mdHistory.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
        MdOpenZhiyueButton.Visibility = hasZhiyue ? Visibility.Visible : Visibility.Collapsed;
        MdOpenDefaultButton.Visibility = hasZhiyue ? Visibility.Collapsed : Visibility.Visible;

        RightPane.Visibility = Visibility.Collapsed;
        MarkdownReaderOverlay.Visibility = Visibility.Visible;
        var maxWidth = MarkdownMaxWidth();
        var paneWidth = Math.Clamp(_mdPaneWidth ?? Math.Clamp(RootGrid.ActualWidth * 0.42, 460, 680), 320, maxWidth);
        RightColumn.Width = new GridLength(paneWidth);
        RightPaneToggleIcon.Glyph = "\uE89F";
        ToolTipService.SetToolTip(RightPaneToggle, "关闭文档预览");

        string text;
        try
        {
            text = await File.ReadAllTextAsync(path);
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            text = $"> 读不了这个文件：{ex.Message}";
        }
        var truncated = text.Length > MarkdownPreview.MaxChars;
        if (truncated)
        {
            text = text[..MarkdownPreview.MaxChars];
        }
        MdReaderContent.Children.Clear();
        MdReaderContent.Children.Add(MarkdownView.Render(text,
            baseDirectory: Path.GetDirectoryName(path),
            onOpenMarkdown: next => OpenMarkdownReaderAsync(next, pushHistory: true)));
        if (truncated)
        {
            MdReaderContent.Children.Add(new TextBlock
            {
                Text = "文档太长，只显示了前 20 万字；完整内容请点右上角在指月或默认程序查看。",
                Style = Ui.Style("TertiaryCaptionStyle"),
            });
        }
        MdReaderScroller.ChangeView(0, 0, null, disableAnimation: true);
    }

    private void CloseMarkdownReader()
    {
        if (MarkdownReaderOverlay.Visibility != Visibility.Visible)
        {
            return;
        }
        MarkdownReaderOverlay.Visibility = Visibility.Collapsed;
        _mdCurrentPath = null;
        _mdHistory.Clear();
        var hasPane = ContentFrame.CurrentSourcePageType == typeof(ChatPage);
        SetRightPaneOpen(hasPane && App.Services.RightPaneOpen);
    }

    private void OnMdCloseClick(object sender, RoutedEventArgs e) => CloseMarkdownReader();

    private void OnMdBackClick(object sender, RoutedEventArgs e)
    {
        if (_mdHistory.Count > 0)
        {
            _ = OpenMarkdownReaderAsync(_mdHistory.Pop(), pushHistory: false);
        }
    }

    private void OnMdOpenZhiyueClick(object sender, RoutedEventArgs e)
    {
        if (_mdCurrentPath is { } path && !MarkdownPreview.OpenInZhiyue(path))
        {
            ShowSidebarError("没能打开指月", path);
        }
    }

    private void OnMdOpenDefaultClick(object sender, RoutedEventArgs e)
    {
        if (_mdCurrentPath is { } path && !ImagePreview.OpenWithDefault(path))
        {
            ShowSidebarError("没能打开文件", path);
        }
    }

    private void OnMdRevealClick(object sender, RoutedEventArgs e)
    {
        if (_mdCurrentPath is { } path)
        {
            SessionActions.RevealInExplorer(path);
        }
    }

    private double MarkdownMaxWidth()
    {
        var leftFixed = 60 + ListColumn.ActualWidth;
        return Math.Max(380, RootGrid.ActualWidth - leftFixed - 260);
    }

    private void OnMdResizeEntered(object sender, PointerRoutedEventArgs e)
    {
        MdResizeIndicator.Opacity = 0.65;
    }

    private void OnMdResizeExited(object sender, PointerRoutedEventArgs e)
    {
        if (!_mdResizing)
        {
            MdResizeIndicator.Opacity = 0;
        }
    }

    private void OnMdResizePressed(object sender, PointerRoutedEventArgs e)
    {
        if (!e.GetCurrentPoint(RootGrid).Properties.IsLeftButtonPressed)
        {
            return;
        }
        _mdResizing = true;
        _mdResizeStartX = e.GetCurrentPoint(RootGrid).Position.X;
        _mdResizeStartWidth = RightColumn.Width.Value;
        MdResizeIndicator.Opacity = 0.9;
        MdResizeGrip.CapturePointer(e.Pointer);
        e.Handled = true;
    }

    private void OnMdResizeMoved(object sender, PointerRoutedEventArgs e)
    {
        if (!_mdResizing)
        {
            return;
        }
        var currentX = e.GetCurrentPoint(RootGrid).Position.X;
        // 往左拖（currentX 变小）→ 右侧 Markdown 预览变宽
        var delta = _mdResizeStartX - currentX;
        var next = Math.Clamp(_mdResizeStartWidth + delta, 320, MarkdownMaxWidth());
        _mdPaneWidth = next;
        RightColumn.Width = new GridLength(next);
        e.Handled = true;
    }

    private void OnMdResizeReleased(object sender, PointerRoutedEventArgs e)
    {
        if (_mdResizing)
        {
            _mdResizing = false;
            MdResizeGrip.ReleasePointerCapture(e.Pointer);
            MdResizeIndicator.Opacity = 0;
            e.Handled = true;
        }
    }

    // ---------------- 极简大图灯箱（无底部按钮，仅右上角单个 ×，留足留白不压标题栏） ----------------

    private string? _lightboxPath;
    private bool _lightboxDragging;
    private Windows.Foundation.Point _lightboxDragStart;
    private double _lightboxStartH;
    private double _lightboxStartV;

    internal async Task OpenImageLightboxAsync(string path)
    {
        if (string.IsNullOrWhiteSpace(path) || !File.Exists(path))
        {
            return;
        }
        _lightboxPath = path;
        LightboxImage.Source = null;
        var areaWidth = Math.Max(360, RootGrid.ActualWidth);
        var areaHeight = Math.Max(280, RootGrid.ActualHeight - 48);
        LightboxImage.MaxWidth = Math.Min(areaWidth * 0.76, Math.Max(320, areaWidth - 160));
        LightboxImage.MaxHeight = Math.Min(areaHeight * 0.78, Math.Max(240, areaHeight - 120));
        LightboxScroller.ChangeView(0, 0, 1.0f, disableAnimation: true);
        ImageLightbox.Visibility = Visibility.Visible;
        await ImagePreview.LoadAsync(LightboxImage, path, 0);
    }

    private void CloseImageLightbox()
    {
        ImageLightbox.Visibility = Visibility.Collapsed;
        LightboxImage.Source = null;
        _lightboxPath = null;
        _lightboxDragging = false;
    }

    private void OnLightboxCloseClick(object sender, RoutedEventArgs e) => CloseImageLightbox();

    private void OnLightboxBackdropPressed(object sender, PointerRoutedEventArgs e)
    {
        if (ReferenceEquals(e.OriginalSource, ImageLightbox))
        {
            CloseImageLightbox();
            e.Handled = true;
        }
    }

    private void OnLightboxWheelChanged(object sender, PointerRoutedEventArgs e)
    {
        var delta = e.GetCurrentPoint(LightboxScroller).Properties.MouseWheelDelta;
        if (delta != 0)
        {
            var next = Math.Clamp(LightboxScroller.ZoomFactor * (delta > 0 ? 1.15f : 1 / 1.15f), 0.5f, 5.0f);
            LightboxScroller.ChangeView(null, null, next);
            e.Handled = true;
        }
    }

    private void OnLightboxDoubleTapped(object sender, DoubleTappedRoutedEventArgs e)
    {
        LightboxScroller.ChangeView(0, 0, 1.0f);
        e.Handled = true;
    }

    private void OnLightboxImagePressed(object sender, PointerRoutedEventArgs e)
    {
        if (LightboxScroller.ZoomFactor > 1.01f && e.GetCurrentPoint(LightboxScroller).Properties.IsLeftButtonPressed)
        {
            _lightboxDragging = true;
            _lightboxDragStart = e.GetCurrentPoint(LightboxScroller).Position;
            _lightboxStartH = LightboxScroller.HorizontalOffset;
            _lightboxStartV = LightboxScroller.VerticalOffset;
            LightboxScroller.CapturePointer(e.Pointer);
            e.Handled = true;
        }
    }

    private void OnLightboxImageMoved(object sender, PointerRoutedEventArgs e)
    {
        if (!_lightboxDragging)
        {
            return;
        }
        var pos = e.GetCurrentPoint(LightboxScroller).Position;
        LightboxScroller.ChangeView(_lightboxStartH - (pos.X - _lightboxDragStart.X), _lightboxStartV - (pos.Y - _lightboxDragStart.Y), null, disableAnimation: true);
        e.Handled = true;
    }

    private void OnLightboxImageReleased(object sender, PointerRoutedEventArgs e)
    {
        if (_lightboxDragging)
        {
            _lightboxDragging = false;
            LightboxScroller.ReleasePointerCapture(e.Pointer);
        }
    }

    private void OnLightboxContextRequested(UIElement sender, ContextRequestedEventArgs args)
    {
        args.Handled = true;
        if (_lightboxPath is not { } path)
        {
            return;
        }
        var menu = new MenuFlyout();
        menu.Items.Add(MenuItem("\uE745", "还原缩放 (100%)", () => LightboxScroller.ChangeView(0, 0, 1.0f)));
        menu.Items.Add(MenuItem("\uE8A7", "用默认程序打开", () => _ = ImagePreview.OpenWithDefault(path)));
        menu.Items.Add(MenuItem("\uE838", "在资源管理器中定位", () => SessionActions.RevealInExplorer(path)));
        ShowFlyout(menu, sender, args);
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

    internal void OpenSession(string id)
    {
        CloseMarkdownReader();
        ContentFrame.Navigate(typeof(ChatPage), id, new SuppressNavigationTransitionInfo());
    }

    private void OnAccountsClick(object sender, RoutedEventArgs e) =>
        Navigate(typeof(AccountsPage));

    private void OnSkillsClick(object sender, RoutedEventArgs e) =>
        Navigate(typeof(SkillsPage));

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
        if (MarkdownReaderOverlay.Visibility == Visibility.Visible)
        {
            CloseMarkdownReader();
            return;
        }
        var open = RightPane.Visibility != Visibility.Visible;
        SetRightPaneOpen(open);
        App.Services.RightPaneOpen = open;
    }
}
