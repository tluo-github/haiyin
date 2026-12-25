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

/// <summary>账号与额度（W23）：Claude 主 / 副账号与 agy 的登录、退出、额度；登录与查询一律调官方命令。</summary>
#pragma warning disable CA1001 // _login 每次登录结束就释放
public sealed partial class AccountsPage : Page
{
    private static readonly TimeSpan Fresh = TimeSpan.FromSeconds(90);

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
        if (_refreshing)
        {
            return;
        }
        _refreshing = true;
        ShowRefreshing(true);
        try
        {
            await Services.RefreshAccountsAsync(() => _ui.TryEnqueue(Render));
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
        RefreshButton.IsEnabled = !on;
        RefreshRing.IsActive = on;
        RefreshRing.Visibility = on ? Visibility.Visible : Visibility.Collapsed;
        RefreshIcon.Visibility = on ? Visibility.Collapsed : Visibility.Visible;
    }

    private void Render()
    {
        if (Services.AccountsUpdatedAt is { } at)
        {
            UpdatedText.Text = $"{at.ToLocalTime():HH:mm} 更新。登录和额度都由官方命令行自己处理，海印不读取登录凭据。";
        }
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
                actions.Add(Chip("退出登录", "本机所有 Claude Code 都会退出这个账号", async () => await LogoutAsync(SessionTool.Claude)));
            }
            body.Children.Add(AccountRow(state, name is null ? "主账号" : name, isDefault && names.Count > 1, actions));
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
            TryDelete(name!);
            Services.ForgetAccount(name!);
            Notice(InfoBarSeverity.Warning, "没有添加副账号", "登录没有完成。");
        }
        else if (name is not null && state?.Email is { } email && OtherWithEmail(name, email) is { } other)
        {
            Notice(InfoBarSeverity.Warning, "登录的是同一个账号", $"它和「{other}」是同一个邮箱，额度也是同一份。要用别的账号，请先在浏览器里切换账号再点「重登」。");
        }
        else if (state?.LoggedIn == true)
        {
            Notice(InfoBarSeverity.Success, "已登录", state.Email ?? "");
        }
        Render();
    }

    private static string? OtherWithEmail(string name, string email) =>
        new string?[] { null }.Concat(Services.ClaudeAccounts.List()).Where(n => n != name)
            .Where(n => string.Equals(Services.AccountState(SessionTool.Claude, n)?.Email, email, StringComparison.OrdinalIgnoreCase))
            .Select(n => n ?? "主账号").FirstOrDefault();

    private async Task DeleteClaudeAsync(string name, string? email)
    {
        var running = Services.Sessions?.List().Count(s => s.Account == name && s.IsOnline) ?? 0;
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
        if (TryDelete(name))
        {
            Services.ForgetAccount(name);
        }
        Render();
    }

    private bool TryDelete(string name)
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

    // ---------------- agy ----------------

    private Border AgyCard()
    {
        var agy = Services.CliEnvironment.FindAgy();
        var state = Services.AccountState(SessionTool.Agy, null);
        var card = Card("\u2726", "ToolAgyTileStyle", "ToolAgyIconStyle", "agy（Antigravity CLI）", state?.LoggedIn == true ? 1 : 0, null);
        var body = (StackPanel)card.Child;
        if (agy is null)
        {
            body.Children.Add(NotInstalled("还没安装 agy。"));
            return card;
        }
        var loggedIn = state?.LoggedIn == true;
        var login = Chip(loggedIn ? "重登" : "去登录", "用官方命令登录 agy", async () =>
        {
            await LoginAsync("正在登录 agy", "请在打开的浏览器里完成登录。", agy, ["login"], null);
            await Services.RefreshAccountAsync(SessionTool.Agy, null);
            Render();
        });
        if (!loggedIn)
        {
            login.Style = Ui.Style("AccentButtonStyle");
        }
        var actions = new List<Button> { login };
        if (loggedIn)
        {
            actions.Add(Chip("退出登录", "本机所有 agy 都会退出这个账号", async () => await LogoutAsync(SessionTool.Agy)));
        }
        body.Children.Add(AccountRow(state, "主账号", false, actions));
        return card;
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

    private async Task LogoutAsync(SessionTool tool)
    {
        var claude = tool == SessionTool.Claude;
        var label = claude ? "Claude Code" : "agy";
        if (!await ConfirmAsync($"退出 {label} 的登录？", $"本机所有 {label} 都会退出这个账号，正在进行的会话会中断。会话记录不受影响。", "退出登录")
            || (claude ? Services.CliEnvironment.FindClaude() : Services.CliEnvironment.FindAgy()) is not { } file)
        {
            return;
        }
        await RunQuietAsync(file, claude ? ["auth", "logout"] : ["logout"], null);
        await Services.RefreshAccountAsync(tool, null);
        Render();
    }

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

    private static Border Card(string glyph, string tileStyle, string iconStyle, string title, int loggedIn, Button? action)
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

    private StackPanel AccountRow(AccountState? state, string tag, bool isDefault, IEnumerable<Button> actions)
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
            if (isDefault)
            {
                title.Children.Add(Pill("新会话默认", "OnlinePillBorderStyle", "OnlinePillTextStyle"));
            }
        }
        head.Children.Add(title);
        var buttons = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        foreach (var action in actions)
        {
            action.IsEnabled = _login is null;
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
