using System.ComponentModel;
using System.Globalization;
using Haiyin.App.Services;
using Haiyin.Core.Accounts;
using Haiyin.Core.Models;
using Haiyin.Core.Setup;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Haiyin.App.Views;

/// <summary>账号与额度（W23 / W24）：Claude 与 agy 多账号的登录、退出、额度与默认账号。</summary>
#pragma warning disable CA1001 // _login 每次登录结束就释放
public sealed partial class AccountsPage : Page
{
    private static readonly TimeSpan Fresh = TimeSpan.FromSeconds(90);
    private const string AgyRunningNotice = "有 agy 会话正在运行：添加、重登或查全部额度时，正在运行的会话不受影响，新开的会话要等几秒。";

    private readonly DispatcherQueue _ui = DispatcherQueue.GetForCurrentThread();
    private readonly DispatcherTimer _clock = new() { Interval = TimeSpan.FromSeconds(30) };
    private CancellationTokenSource? _login;
    private bool _refreshing;

    private static AppServices Services => App.Services;

    public AccountsPage()
    {
        InitializeComponent();
        NoticeBar.IsOpen = false;
        _clock.Tick += (_, _) => Render();
        Loaded += async (_, _) =>
        {
            _clock.Start();
            Render();
            if (Services.AccountsUpdatedAt is not { } at || DateTimeOffset.Now - at > Fresh)
            {
                await RefreshAsync();
            }
        };
        Unloaded += (_, _) =>
        {
            _clock.Stop();
            _login?.Cancel();
        };
    }

    /// <summary>内容列居中，最宽 1130。</summary>
    private void OnScrollerSizeChanged(object sender, SizeChangedEventArgs e) => PageColumn.Width = Math.Min(1130, e.NewSize.Width);

    private async void OnRefreshClick(object sender, RoutedEventArgs e) => await RefreshAsync();

    private async Task RefreshAsync()
    {
        if (_refreshing || _login is not null)
        {
            return;
        }
        _refreshing = true;
        ShowRefreshing(true);
        Render();
        try
        {
            await Services.RefreshAccountsAsync(() => _ui.TryEnqueue(Render));
        }
        catch (Exception ex) when (ex is InvalidOperationException or IOException or Win32Exception)
        {
            Notice(InfoBarSeverity.Warning, "刷新额度未完全完成", ex.Message);
        }
        finally
        {
            _refreshing = false;
            ShowRefreshing(false);
            Render();
        }
    }

    private void ShowRefreshing(bool on)
    {
        RefreshButton.IsEnabled = !on && _login is null;
        RefreshRing.IsActive = on;
        RefreshRing.Visibility = on ? Visibility.Visible : Visibility.Collapsed;
        RefreshIcon.Visibility = on ? Visibility.Collapsed : Visibility.Visible;
    }

    private void Render()
    {
        if (Services.AccountsUpdatedAt is { } at)
        {
            UpdatedText.Text = $"{at.ToLocalTime():HH:mm} 更新。额度由官方命令行查询；Claude 不读凭据，agy 切号仅在本机 Windows 凭据管理器里切换条目。";
        }
        RefreshButton.IsEnabled = !_refreshing && _login is null;
        Cards.Children.Clear();
        Cards.Children.Add(ClaudeCard());
        Cards.Children.Add(AgyCard());
    }

    // ---------------- Claude ----------------

    private Border ClaudeCard()
    {
        var installed = Services.CliEnvironment.FindClaude() is not null;
        var names = new List<string?> { null };
        names.AddRange(Services.ClaudeAccounts.List());
        var states = names.Select(n => (Name: n, State: Services.AccountState(SessionTool.Claude, n))).ToList();

        var add = Chip("+ 添加副账号", "再登录一个 Claude 账号，会话记录和技能与主账号共用", async () => await AddClaudeAsync());
        add.IsEnabled = installed && _login is null;
        var card = Card("\u2733", "ToolClaudeTileStyle", "ToolClaudeIconStyle", "Claude Code", states.Count(s => s.State?.LoggedIn == true), add);
        var body = (StackPanel)card.Child;
        if (!installed)
        {
            body.Children.Add(NotInstalled("还没安装 Claude Code。"));
            return card;
        }
        foreach (var (name, state) in states)
        {
            if (name is not null)
            {
                body.Children.Add(new Microsoft.UI.Xaml.Shapes.Rectangle { Height = 1, Style = Ui.Style("PaneDividerStyle") });
            }
            var isDefault = Services.DefaultClaudeAccount == name;
            var actions = new List<Button>();
            if (names.Count > 1 && !isDefault && state?.LoggedIn == true)
            {
                actions.Add(Chip("设为默认", "新建会话默认用这个账号", () =>
                {
                    Services.DefaultClaudeAccount = name;
                    Render();
                }));
            }
            var loggedIn = state?.LoggedIn == true;
            var login = Chip(loggedIn ? "重登" : "去登录", loggedIn ? "用官方命令重新登录这个账号" : "打开浏览器登录", async () => await LoginClaudeAsync(name, isNew: false));
            if (!loggedIn)
            {
                login.Style = Ui.Style("AccentButtonStyle");
            }
            actions.Add(login);
            if (name is not null)
            {
                var delete = Ui.SubtleButton("\uE74D", null, "删除这个副账号", async (_, _) => await DeleteClaudeAsync(name, state?.Email));
                Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(delete, "删除副账号 " + name);
                actions.Add(delete);
            }
            else if (loggedIn)
            {
                actions.Add(Chip("退出登录", "本机所有 Claude Code 都会退出这个账号", async () => await LogoutClaudeAsync()));
            }
            body.Children.Add(AccountRow(state, name is null ? "主账号" : name, isCurrent: false, isDefault: isDefault && names.Count > 1, actions));
        }
        return card;
    }

    private async Task AddClaudeAsync()
    {
        try
        {
            var name = Services.ClaudeAccounts.Create();
            await LoginClaudeAsync(name, isNew: true);
        }
        catch (Exception ex) when (ex is InvalidOperationException or IOException or UnauthorizedAccessException)
        {
            Notice(InfoBarSeverity.Error, "没能添加副账号", ex.Message);
        }
    }

    private async Task LoginClaudeAsync(string? name, bool isNew)
    {
        if (Services.CliEnvironment.FindClaude() is not { } claude)
        {
            return;
        }
        await LoginAsync(isNew ? "正在登录新的 Claude 账号" : "正在登录 Claude",
            "请在打开的浏览器里完成登录。要登另一个账号，先在浏览器里切换到那个账号，或用无痕窗口打开登录页。",
            claude, ["auth", "login", "--claudeai"], Services.ClaudeAccounts.EnvironmentFor(name));
        await Services.RefreshAccountAsync(SessionTool.Claude, name);
        var state = Services.AccountState(SessionTool.Claude, name);
        if (isNew && state?.LoggedIn != true)
        {
            // 没登成的新账号不留空壳
            TryDeleteClaude(name!);
            Services.ForgetAccount(SessionTool.Claude, name!);
            Notice(InfoBarSeverity.Warning, "没有添加副账号", "登录没有完成。");
        }
        else if (name is not null && state?.Email is { } email && OtherClaudeWithEmail(name, email) is { } other)
        {
            Notice(InfoBarSeverity.Warning, "登录的是同一个账号", $"它和「{other}」是同一个邮箱，额度也是同一份。要用别的账号，请先在浏览器里切换账号再点「重登」。");
        }
        else if (state?.LoggedIn == true)
        {
            Notice(InfoBarSeverity.Success, "已登录", state.Email ?? "");
        }
        Render();
    }

    private static string? OtherClaudeWithEmail(string name, string email) =>
        new string?[] { null }.Concat(Services.ClaudeAccounts.List()).Where(n => n != name)
            .Where(n => string.Equals(Services.AccountState(SessionTool.Claude, n)?.Email, email, StringComparison.OrdinalIgnoreCase))
            .Select(n => n ?? "主账号").FirstOrDefault();

    private async Task DeleteClaudeAsync(string name, string? email)
    {
        var running = Services.Sessions?.List().Count(s => s.Tool == SessionTool.Claude && s.Account == name && s.IsOnline) ?? 0;
        if (running > 0)
        {
            Notice(InfoBarSeverity.Warning, "还不能删除", $"有 {running} 个会话正在用这个账号，请先结束它们，或在会话的「⋯」菜单里换账号。");
            return;
        }
        if (!await ConfirmAsync($"删除副账号「{email ?? name}」？", "会退出这个账号的登录并删掉它的配置目录。会话记录与主账号共用，不会丢；用过它的会话要换个账号才能继续。", "删除"))
        {
            return;
        }
        if (Services.CliEnvironment.FindClaude() is { } claude)
        {
            await RunQuietAsync(claude, ["auth", "logout"], Services.ClaudeAccounts.EnvironmentFor(name));
        }
        if (TryDeleteClaude(name))
        {
            Services.ForgetAccount(SessionTool.Claude, name);
        }
        Render();
    }

    private bool TryDeleteClaude(string name)
    {
        try
        {
            Services.ClaudeAccounts.Delete(name);
            return true;
        }
        catch (Exception ex) when (ex is InvalidOperationException or IOException or UnauthorizedAccessException)
        {
            Notice(InfoBarSeverity.Error, "账号目录没删干净", ex.Message);
            return false;
        }
    }

    private async Task LogoutClaudeAsync()
    {
        if (!await ConfirmAsync("退出 Claude Code 的登录？", "本机所有 Claude Code 都会退出这个账号，正在进行的会话会中断。会话记录不受影响。", "退出登录")
            || Services.CliEnvironment.FindClaude() is not { } file)
        {
            return;
        }
        await RunQuietAsync(file, ["auth", "logout"], null);
        await Services.RefreshAccountAsync(SessionTool.Claude, null);
        Render();
    }

    // ---------------- agy ----------------

    private Border AgyCard()
    {
        var agy = Services.CliEnvironment.FindAgy();
        var profiles = Services.AgyAccounts.List();
        AgyLogin? currentLogin = null;
        try
        {
            currentLogin = Services.AgyAccounts.CurrentLogin();
        }
        catch (Win32Exception)
        {
            // 读凭据管理器失败时按无当前登录展示，不让页面崩
        }
        var currentName = currentLogin is null
            ? null
            : profiles.FirstOrDefault(p => p.Fingerprint == currentLogin.Token.Fingerprint)?.Name;

        var headActions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        if (agy is not null)
        {
            var add = Chip("+ 添加副账号", "登录并保存另一个 agy 账号（仅在本机凭据管理器里切换）", async () => await LoginAgyAsync(replaceName: null));
            add.IsEnabled = _login is null && !_refreshing;
            headActions.Children.Add(add);
            if (currentLogin is not null)
            {
                var logout = Chip("退出登录", "只清除本机当前 agy 登录，已保存的账号保留", async () => await LogoutAgyAsync());
                logout.IsEnabled = _login is null && !_refreshing;
                headActions.Children.Add(logout);
            }
        }

        var card = Card("\u2726", "ToolAgyTileStyle", "ToolAgyIconStyle", "agy（Antigravity CLI）", profiles.Count, headActions.Children.Count > 0 ? headActions : null);
        var body = (StackPanel)card.Child;
        if (agy is null)
        {
            body.Children.Add(NotInstalled("还没安装 agy。"));
            return card;
        }
        if (Services.Hosting?.RunningCount(SessionTool.Agy) > 0)
        {
            body.Children.Add(new InfoBar
            {
                Severity = InfoBarSeverity.Informational,
                IsOpen = true,
                IsClosable = false,
                Message = AgyRunningNotice,
            });
        }
        if (profiles.Count == 0)
        {
            var login = Chip("去登录", "打开浏览器登录 agy", async () => await LoginAgyAsync(replaceName: null));
            login.Style = Ui.Style("AccentButtonStyle");
            login.IsEnabled = _login is null && !_refreshing;
            var emptyState = _refreshing && Services.AccountsUpdatedAt is null
                ? null
                : new AccountState(null, false, null, null, [], null);
            body.Children.Add(AccountRow(emptyState, "agy", isCurrent: false, isDefault: false, [login]));
            return card;
        }

        for (var i = 0; i < profiles.Count; i++)
        {
            if (i > 0)
            {
                body.Children.Add(new Microsoft.UI.Xaml.Shapes.Rectangle { Height = 1, Style = Ui.Style("PaneDividerStyle") });
            }
            var profile = profiles[i];
            var cached = Services.AccountState(SessionTool.Agy, profile.Name);
            var display = cached ?? new AccountState(profile.Name, true, profile.Email, null, [], null);
            var isCurrent = profile.Name == currentName;
            var isDefault = profiles.Count > 1 && Services.DefaultAgyAccount == profile.Name;
            var actions = new List<Button>();
            if (profiles.Count > 1 && !isDefault)
            {
                actions.Add(Chip("设为默认", "新建 agy 会话默认用这个账号", () =>
                {
                    Services.DefaultAgyAccount = profile.Name;
                    Render();
                }));
            }
            actions.Add(Chip("重登", "重新登录并更新这个账号的凭据", async () => await LoginAgyAsync(replaceName: profile.Name)));
            var delete = Ui.SubtleButton("\uE74D", null, "删除这个 agy 账号", async (_, _) => await DeleteAgyAsync(profile, isCurrent));
            Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(delete, "删除 agy 账号 " + profile.Name);
            actions.Add(delete);
            body.Children.Add(AccountRow(display, profile.Name, isCurrent, isDefault, actions, disableActions: _login is not null || _refreshing));
        }
        return card;
    }

    /// <summary>
    /// 添加或重登 agy 账号：持锁 → 收录并同步当前 → 快照与崩溃保护 → 只删本机条目 → 跑 agy login → 查邮箱 → 收录；
    /// 取消、失败、超时、登录的是已有账号时放回快照并照实提示。
    /// </summary>
    private async Task LoginAgyAsync(string? replaceName)
    {
        if (_login is not null || _refreshing || Services.CliEnvironment.FindAgy() is not { } agy)
        {
            return;
        }
        var replaceProfile = replaceName is null ? null : Services.AgyAccounts.Get(replaceName);
        var runningHint = Services.Hosting?.RunningCount(SessionTool.Agy) > 0
            ? " 正在运行的会话不受影响，新开的会话要等几秒。"
            : "";
        var hint = "请在打开的浏览器里完成 Google 登录。" + runningHint;

        using var cancel = _login = new CancellationTokenSource();
        LoginTitle.Text = replaceProfile is null ? "正在添加 agy 账号" : $"正在重新登录 {replaceProfile.Email ?? replaceProfile.Name}";
        LoginText.Text = "正在等待账号切换锁…";
        LoginCard.Visibility = Visibility.Visible;
        Render();

        AgyAccounts.SwitchLock? switchLock = null;
        AgySnapshot? snapshot = null;
        var completedOrRestored = false;
        try
        {
            switchLock = await Services.AgyAccounts.AcquireLockAsync(forOwner: null, ct: cancel.Token);

            // 切走前先确保当前本机登录已收录并同步最新 token
            string? originalName = null;
            if (Services.AgyAccounts.CurrentLogin() is { } current)
            {
                if (Services.AgyAccounts.FindByFingerprint(current.Token.Fingerprint) is { } existing)
                {
                    Services.AgyAccounts.SyncCurrent();
                    originalName = existing.Name;
                }
                else
                {
                    LoginText.Text = "正在备份当前 agy 登录…";
                    var preProbe = await AccountProbe.AgyAsync(agy, cancel.Token);
                    var adopted = Services.AgyAccounts.Adopt(preProbe.Email);
                    originalName = adopted?.Name;
                    if (adopted is not null)
                    {
                        Services.SetAccountState(SessionTool.Agy, adopted.Name, preProbe with { Name = adopted.Name, Email = preProbe.Email ?? adopted.Email });
                    }
                }
            }

            snapshot = Services.AgyAccounts.Snapshot();
            if (originalName is not null)
            {
                Services.AgyAccounts.SetPendingRestore(originalName);
            }
            // 只清本机条目与标记，绝不跑 agy logout（避免服务端吊销 token）
            Services.AgyAccounts.Clear();

            LoginText.Text = hint;
            var exited = await CliLogin.RunAsync(agy, ["login"], Services.UserProfile, null,
                line => _ui.TryEnqueue(() => LoginText.Text = hint + "\n" + line), cancel.Token);
            if (!exited)
            {
                Services.AgyAccounts.Restore(snapshot);
                completedOrRestored = true;
                Notice(InfoBarSeverity.Warning, cancel.IsCancellationRequested ? "已取消登录" : "登录超时", "已恢复原来的 agy 登录。");
                return;
            }

            var newLogin = Services.AgyAccounts.CurrentLogin();
            if (newLogin is null)
            {
                Services.AgyAccounts.Restore(snapshot);
                completedOrRestored = true;
                Notice(InfoBarSeverity.Warning, "没有检测到新的 agy 登录", "已恢复原来的登录。");
                return;
            }

            LoginText.Text = "登录已完成，正在识别账号邮箱与额度…";
            var probe = await AccountProbe.AgyAsync(agy, cancel.Token);
            var existingMatch = Services.AgyAccounts.FindByFingerprint(newLogin.Token.Fingerprint)
                ?? (probe.Email is not null ? Services.AgyAccounts.FindByEmail(probe.Email) : null);

            if (replaceName is null)
            {
                if (existingMatch is not null)
                {
                    Services.AgyAccounts.Restore(snapshot);
                    completedOrRestored = true;
                    Notice(InfoBarSeverity.Warning, "登录的是已有账号",
                        $"账号「{existingMatch.Email ?? existingMatch.Name}」已经在列表里了，已恢复之前的登录。要添加另一个账号，请先在浏览器里切换 Google 账号再试。");
                    return;
                }
                var saved = Services.AgyAccounts.Adopt(probe.Email);
                completedOrRestored = true;
                if (saved is not null)
                {
                    Services.SetAccountState(SessionTool.Agy, saved.Name, probe with { Name = saved.Name, Email = probe.Email ?? saved.Email });
                    Notice(InfoBarSeverity.Success, "已添加 agy 账号", saved.Email ?? saved.Name);
                }
            }
            else
            {
                if (existingMatch is not null && existingMatch.Name != replaceName)
                {
                    Services.AgyAccounts.Restore(snapshot);
                    completedOrRestored = true;
                    Notice(InfoBarSeverity.Warning, "登录的是已有账号",
                        $"你登录的是列表里已有的「{existingMatch.Email ?? existingMatch.Name}」，不是要重登的账号，已恢复之前的登录。");
                    return;
                }
                var saved = Services.AgyAccounts.Adopt(probe.Email, targetName: replaceName);
                completedOrRestored = true;
                if (saved is not null)
                {
                    Services.SetAccountState(SessionTool.Agy, saved.Name, probe with { Name = saved.Name, Email = probe.Email ?? saved.Email });
                    Notice(InfoBarSeverity.Success, "已重新登录", saved.Email ?? saved.Name);
                }
            }
        }
        catch (OperationCanceledException)
        {
            if (snapshot is not null && !completedOrRestored)
            {
                Services.AgyAccounts.Restore(snapshot);
                completedOrRestored = true;
            }
            Notice(InfoBarSeverity.Informational, "已取消登录", "已恢复原来的 agy 登录。");
        }
        catch (Exception ex) when (ex is Win32Exception or InvalidOperationException or IOException)
        {
            if (snapshot is not null && !completedOrRestored)
            {
                Services.AgyAccounts.Restore(snapshot);
                completedOrRestored = true;
            }
            Notice(InfoBarSeverity.Error, "agy 登录失败", ex.Message + (snapshot is not null ? "（已恢复原来的登录）" : ""));
        }
        finally
        {
            if (snapshot is not null && !completedOrRestored)
            {
                try
                {
                    Services.AgyAccounts.Restore(snapshot);
                }
                catch (Exception ex) when (ex is Win32Exception or IOException)
                {
                    // 尽力恢复，避免掩盖退出清理
                }
            }
            if (switchLock is not null)
            {
                Services.AgyAccounts.ClearPendingRestore();
                switchLock.Dispose();
            }
            _login = null;
            LoginCard.Visibility = Visibility.Collapsed;
            Render();
        }
    }

    private async Task LogoutAgyAsync()
    {
        if (_login is not null || _refreshing)
        {
            return;
        }
        if (!await ConfirmAsync("退出本机当前的 agy 登录？",
            "只清除本机当前登录，海印里已保存的账号都会保留，之后新建会话或切换账号时会自动切回。", "退出登录"))
        {
            return;
        }
        try
        {
            using var _ = await Services.AgyAccounts.AcquireLockAsync(forOwner: null);
            Services.AgyAccounts.Clear();
            Notice(InfoBarSeverity.Informational, "已退出当前 agy 登录", "已保存的账号副本保留在海印里。");
        }
        catch (Exception ex) when (ex is InvalidOperationException or IOException or Win32Exception)
        {
            Notice(InfoBarSeverity.Error, "退出 agy 登录失败", ex.Message);
        }
        Render();
    }

    private async Task DeleteAgyAsync(AgyProfile profile, bool isCurrent)
    {
        if (_login is not null || _refreshing)
        {
            return;
        }
        var extra = isCurrent ? "它正是当前登录，删除后也会清除本机当前登录。" : "正在运行的会话不受影响。";
        if (!await ConfirmAsync($"删除 agy 账号「{profile.Email ?? profile.Name}」？",
            $"会删除海印保存的这份登录副本。{extra}会话记录不会丢。", "删除"))
        {
            return;
        }
        try
        {
            using var _ = await Services.AgyAccounts.AcquireLockAsync(forOwner: null);
            Services.AgyAccounts.Remove(profile.Name);
            Services.ForgetAccount(SessionTool.Agy, profile.Name);
        }
        catch (Exception ex) when (ex is InvalidOperationException or IOException or Win32Exception)
        {
            Notice(InfoBarSeverity.Error, "没能删除 agy 账号", ex.Message);
        }
        Render();
    }

    // ---------------- 共用 ----------------

    private async Task LoginAsync(string title, string hint, string file, string[] args, IReadOnlyDictionary<string, string?>? env)
    {
        if (_login is not null)
        {
            return;
        }
        using var cancel = _login = new CancellationTokenSource();
        LoginTitle.Text = title;
        LoginText.Text = hint;
        LoginCard.Visibility = Visibility.Visible;
        Render();
        try
        {
            // 官方命令给的提示（如没能自动打开浏览器时的链接）照样显示
            await CliLogin.RunAsync(file, args, Services.UserProfile, env, line => _ui.TryEnqueue(() => LoginText.Text = hint + "\n" + line), cancel.Token);
        }
        catch (Win32Exception ex)
        {
            Notice(InfoBarSeverity.Error, "没能打开登录", ex.Message);
        }
        finally
        {
            _login = null;
            LoginCard.Visibility = Visibility.Collapsed;
        }
    }

    private void OnCancelLoginClick(object sender, RoutedEventArgs e) => _login?.Cancel();

    private async Task RunQuietAsync(string file, string[] args, IReadOnlyDictionary<string, string?>? env)
    {
        try
        {
            var result = await ProcessRunner.RunAsync(file, args, TimeSpan.FromSeconds(30), environment: env);
            if (result.TimedOut || result.ExitCode != 0)
            {
                Notice(InfoBarSeverity.Warning, "官方命令没有正常结束", result.Output.Trim());
            }
        }
        catch (Win32Exception ex)
        {
            Notice(InfoBarSeverity.Error, "没能运行官方命令", ex.Message);
        }
    }

    private async Task<bool> ConfirmAsync(string title, string text, string action) =>
        await Ui.ShowDialogAsync(new ContentDialog
        {
            XamlRoot = XamlRoot,
            RequestedTheme = ActualTheme,
            Title = title,
            Content = new TextBlock { Text = text, TextWrapping = TextWrapping.Wrap },
            PrimaryButtonText = action,
            CloseButtonText = "取消",
            DefaultButton = ContentDialogButton.Close,
        }) == ContentDialogResult.Primary;

    private static Border Card(string glyph, string tileStyle, string iconStyle, string title, int loggedIn, FrameworkElement? action)
    {
        var head = new Grid { ColumnSpacing = 12 };
        head.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        head.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        head.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var tile = Ui.IconTile(Ui.Icon(glyph, iconStyle, 17), 34);
        tile.Style = Ui.Style(tileStyle);
        head.Children.Add(tile);
        var name = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 12, VerticalAlignment = VerticalAlignment.Center };
        name.Children.Add(new TextBlock { Text = title, FontSize = 15, FontWeight = FontWeights.SemiBold });
        if (loggedIn > 0)
        {
            name.Children.Add(new TextBlock { Text = string.Format(CultureInfo.CurrentCulture, "{0} 个已登录", loggedIn), Style = Ui.Style("TertiaryCaptionStyle"), VerticalAlignment = VerticalAlignment.Center });
        }
        Grid.SetColumn(name, 1);
        head.Children.Add(name);
        if (action is not null)
        {
            Grid.SetColumn(action, 2);
            head.Children.Add(action);
        }
        var body = new StackPanel { Spacing = 16 };
        body.Children.Add(head);
        return new Border { Style = Ui.Style("WorkspaceCardStyle"), Padding = new Thickness(22, 18, 22, 20), Child = body };
    }

    private StackPanel AccountRow(AccountState? state, string tag, bool isCurrent, bool isDefault, IEnumerable<Button> actions, bool? disableActions = null)
    {
        var row = new StackPanel { Spacing = 12 };
        var head = new Grid { ColumnSpacing = 12 };
        head.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        head.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var title = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, VerticalAlignment = VerticalAlignment.Center };
        var loggedIn = state?.LoggedIn == true;
        title.Children.Add(new TextBlock
        {
            Text = loggedIn ? state!.Email ?? "已登录" : state is null ? "正在查询…" : tag + "（未登录）",
            FontSize = 14.5,
            FontWeight = FontWeights.SemiBold,
            IsTextSelectionEnabled = true,
            Opacity = loggedIn ? 1 : 0.6,
            VerticalAlignment = VerticalAlignment.Center,
        });
        if (loggedIn)
        {
            title.Children.Add(Pill(tag, "NeutralPillBorderStyle", "NeutralPillTextStyle"));
            if (state!.Plan is { } plan)
            {
                title.Children.Add(Pill(plan, "PlanPillBorderStyle", "PlanPillTextStyle"));
            }
            if (isCurrent)
            {
                title.Children.Add(Pill("当前登录", "PlanPillBorderStyle", "PlanPillTextStyle"));
            }
            if (isDefault)
            {
                title.Children.Add(Pill("新会话默认", "OnlinePillBorderStyle", "OnlinePillTextStyle"));
            }
        }
        head.Children.Add(title);
        var buttons = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        var disabled = disableActions ?? _login is not null;
        foreach (var action in actions)
        {
            action.IsEnabled = !disabled;
            buttons.Children.Add(action);
        }
        Grid.SetColumn(buttons, 1);
        head.Children.Add(buttons);
        row.Children.Add(head);

        foreach (var group in state?.Quota.GroupBy(q => q.Group) ?? [])
        {
            if (group.Key.Length > 0)
            {
                row.Children.Add(new TextBlock { Text = group.Key, Style = Ui.Style("SectionHeaderTextStyle") });
            }
            var items = group.ToList();
            var grid = new Grid { ColumnSpacing = 22, RowSpacing = 14 };
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            for (var i = 0; i < items.Count; i++)
            {
                if (i % 2 == 0)
                {
                    grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
                }
                var bar = QuotaBar.Create(items[i], DateTimeOffset.Now);
                Grid.SetRow(bar, i / 2);
                Grid.SetColumn(bar, i % 2);
                grid.Children.Add(bar);
            }
            row.Children.Add(grid);
        }
        if (state?.Error is { } error)
        {
            row.Children.Add(Ui.Text(error, "TertiaryCaptionStyle"));
        }
        return row;
    }

    private static Border Pill(string text, string border, string style) =>
        new() { Style = Ui.Style(border), Child = new TextBlock { Text = text, Style = Ui.Style(style) } };

    private static Button Chip(string text, string tooltip, Action onClick)
    {
        var button = new Button { Content = text, Style = Ui.Style("ChipButtonStyle"), VerticalAlignment = VerticalAlignment.Center };
        ToolTipService.SetToolTip(button, tooltip);
        button.Click += (_, _) => onClick();
        return button;
    }

    private StackPanel NotInstalled(string text)
    {
        var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 12 };
        row.Children.Add(new TextBlock { Text = text, Style = Ui.Style("SecondaryTextStyle"), VerticalAlignment = VerticalAlignment.Center });
        row.Children.Add(Chip("去安装", "打开「权限与工具」", () => Frame.Navigate(typeof(ToolsPage))));
        return row;
    }

    private void Notice(InfoBarSeverity severity, string title, string message)
    {
        NoticeBar.Severity = severity;
        NoticeBar.Title = title;
        NoticeBar.Message = message;
        NoticeBar.IsOpen = true;
    }
}
