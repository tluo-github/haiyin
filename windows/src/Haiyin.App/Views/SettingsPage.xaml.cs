using System.Diagnostics;
using Haiyin.App.Services;
using Haiyin.Core.Auth;
using Haiyin.Core.Models;
using Haiyin.Core.WeChat;
using Haiyin.Core.Storage;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Haiyin.App.Views;

public sealed partial class SettingsPage : Page
{
    private bool _loading = true;

    public SettingsPage()
    {
        InitializeComponent();
        AppearanceButtons.SelectedIndex = App.Services.Appearance switch
        {
            AppAppearance.Light => 1,
            AppAppearance.Dark => 2,
            _ => 0,
        };
        DataDirText.Text = App.Services.Paths.Root;
        DefaultToolButtons.SelectedIndex = App.Services.DefaultTool == SessionTool.Agy ? 1 : 0;
        DataNotice.IsOpen = false;
        NotificationsSwitch.IsOn = App.Services.NotificationsEnabled;
        WallpaperOpacitySlider.Value = Math.Round(App.Services.WallpaperOpacity * 100);
        RefreshWallpaper();
        if (!App.Services.Notifications.IsAvailable)
        {
            NotificationsHint.Text += "（本机现在发不了系统通知：可能在「Windows 设置 → 通知」里关掉了，或当前是调试运行。）";
        }
        RefreshWeChatRoot();
        VersionText.Text = AboutView.VersionText;
        BaseUrlBox.Text = Account.BaseUrl == ZongchiEndpoint.DefaultBaseUrl ? "" : Account.BaseUrl;
        _loading = false;

        Loaded += (_, _) =>
        {
            Account.Changed += OnAccountChanged;
            RefreshAccount();
        };
        Unloaded += (_, _) => Account.Changed -= OnAccountChanged;
    }

    private static AccountService Account => App.Services.Account;

    private void OnAccountChanged(object? sender, EventArgs e) => RefreshAccount();

    private void RefreshAccount()
    {
        var account = Account;
        var signedIn = account.IsSignedIn;
        SignedOutPanel.Visibility = !signedIn && !account.IsLoggingIn ? Visibility.Visible : Visibility.Collapsed;
        LoggingInPanel.Visibility = account.IsLoggingIn ? Visibility.Visible : Visibility.Collapsed;
        SignedInPanel.Visibility = signedIn ? Visibility.Visible : Visibility.Collapsed;

        if (account.Credential is { } credential)
        {
            AccountNameText.Text = credential.DisplayName;
            AccountPicture.DisplayName = credential.DisplayName;
            AccountEmailText.Text = credential.Email ?? "";
            DeviceNameText.Text = account.DeviceName;
            ServerText.Text = credential.BaseUrl;
            LastSyncText.Text = account.LastSyncText;
        }
        SyncButton.IsEnabled = !account.IsSyncing;
        SyncProgress.IsActive = account.IsSyncing;

        var message = account.StatusMessage;
        AccountStatusText.Text = message ?? "";
        AccountErrorText.Text = message ?? "";
        AccountStatusText.Visibility = message is not null && !account.StatusIsError ? Visibility.Visible : Visibility.Collapsed;
        AccountErrorText.Visibility = message is not null && account.StatusIsError ? Visibility.Visible : Visibility.Collapsed;

        BaseUrlBox.IsEnabled = !signedIn && !account.IsLoggingIn;
        SaveBaseUrlButton.IsEnabled = BaseUrlBox.IsEnabled;
        BaseUrlHint.Text = signedIn
            ? "已登录时不能修改服务地址，请先退出登录。"
            : "默认连接总持线上服务。只在本机联调时改成 http://127.0.0.1:端口；留空恢复默认。";
    }

    private void OnOpenToolsClick(object sender, RoutedEventArgs e) => Frame.Navigate(typeof(ToolsPage));

    private async void OnLoginClick(object sender, RoutedEventArgs e) => await Account.LoginAsync();

    private void OnCancelLoginClick(object sender, RoutedEventArgs e) => Account.CancelLogin();

    private async void OnLogoutClick(object sender, RoutedEventArgs e) => await Account.LogoutAsync();

    private async void OnSyncClick(object sender, RoutedEventArgs e) => await Account.SyncNowAsync();

    private void OnSaveBaseUrlClick(object sender, RoutedEventArgs e)
    {
        var ok = Account.TrySetBaseUrl(BaseUrlBox.Text, out var error);
        BaseUrlError.Text = error ?? "";
        BaseUrlError.Visibility = ok ? Visibility.Collapsed : Visibility.Visible;
        if (ok)
        {
            BaseUrlBox.Text = Account.BaseUrl == ZongchiEndpoint.DefaultBaseUrl ? "" : Account.BaseUrl;
        }
    }

    private void OnAppearanceChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_loading)
        {
            return;
        }
        var appearance = AppearanceButtons.SelectedIndex switch
        {
            1 => AppAppearance.Light,
            2 => AppAppearance.Dark,
            _ => AppAppearance.System,
        };
        App.Services.Appearance = appearance;
        App.MainWindow?.ApplyAppearance(appearance);
    }

    private void OnOpenDataDirClick(object sender, RoutedEventArgs e)
    {
        var dir = App.Services.Paths.Root;
        Directory.CreateDirectory(dir);
        using var _ = Process.Start(new ProcessStartInfo("explorer.exe") { ArgumentList = { dir }, UseShellExecute = false });
    }

    private async void OnAboutClick(object sender, RoutedEventArgs e)
    {
        var dialog = new ContentDialog
        {
            XamlRoot = XamlRoot,
            RequestedTheme = ActualTheme,
            Content = new AboutView(),
            PrimaryButtonText = "检查更新",
            CloseButtonText = "关闭",
            DefaultButton = ContentDialogButton.Close,
        };
        // 同一时间只能开一个弹窗：关掉「关于」再开「检查更新」
        if (await Ui.ShowDialogAsync(dialog) == ContentDialogResult.Primary)
        {
            await UpdateDialog.RunAsync(XamlRoot, ActualTheme);
        }
    }

    private async void OnCheckUpdateClick(object sender, RoutedEventArgs e) =>
        await UpdateDialog.RunAsync(XamlRoot, ActualTheme);

    // ---------------- 对话区背景图 ----------------

    private void RefreshWallpaper()
    {
        var path = App.Services.WallpaperPath;
        var exists = path is not null && File.Exists(path);
        ClearWallpaperButton.IsEnabled = path is not null;
        WallpaperOpacitySlider.IsEnabled = exists;
        WallpaperNameText.Text = path is null ? "未设置（默认画布）"
            : exists ? Path.GetFileName(path)
            : $"原图片已不存在：{path}（已回退默认画布）";
        WallpaperPlaceholder.Visibility = exists ? Visibility.Collapsed : Visibility.Visible;
        WallpaperPreview.Source = null;
        if (exists)
        {
            _ = ImagePreview.LoadAsync(WallpaperPreview, path!, 180);
        }
    }

    private async void OnPickWallpaperClick(object sender, RoutedEventArgs e)
    {
        try
        {
            if (await Pickers.PickFileAsync(".png", ".jpg", ".jpeg", ".webp", ".bmp") is { } path)
            {
                App.Services.SetWallpaper(path);
                RefreshWallpaper();
            }
        }
        catch (InvalidOperationException ex)
        {
            ShowDataNotice(InfoBarSeverity.Error, "没打开选择框", ex.Message);
        }
    }

    private void OnClearWallpaperClick(object sender, RoutedEventArgs e)
    {
        App.Services.SetWallpaper(null);
        RefreshWallpaper();
    }

    private void OnWallpaperOpacityChanged(object sender, Microsoft.UI.Xaml.Controls.Primitives.RangeBaseValueChangedEventArgs e)
    {
        if (!_loading)
        {
            App.Services.SetWallpaperOpacity(e.NewValue / 100.0); // 拖动实时生效
        }
        WallpaperPreview.Opacity = e.NewValue / 100.0;
    }

    private void OnNotificationsToggled(object sender, RoutedEventArgs e)
    {
        if (!_loading)
        {
            App.Services.NotificationsEnabled = NotificationsSwitch.IsOn;
        }
    }

    // ---------------- 新建对话默认工具 ----------------

    private void OnDefaultToolChanged(object sender, SelectionChangedEventArgs e)
    {
        if (!_loading && DefaultToolButtons.SelectedIndex >= 0)
        {
            App.Services.DefaultTool = DefaultToolButtons.SelectedIndex == 1 ? SessionTool.Agy : SessionTool.Claude;
        }
    }

    // ---------------- 微信流根目录 ----------------

    private void RefreshWeChatRoot()
    {
        WeChatRootText.Text = App.Services.WeChatRoot;
        ResetWeChatRootButton.IsEnabled = !string.Equals(App.Services.WeChatRoot, WeChatInbox.DefaultRoot, StringComparison.OrdinalIgnoreCase);
    }

    private async void OnChangeWeChatRootClick(object sender, RoutedEventArgs e)
    {
        try
        {
            if (await Pickers.PickFolderAsync() is { } folder && App.Services.Inbox is { } inbox)
            {
                inbox.Root = folder; // 同时归并该目录下的旧工作区
                RefreshWeChatRoot();
                App.MainWindow?.RefreshSidebar();
                ShowDataNotice(InfoBarSeverity.Success, "微信流根目录已更新", "收件页与工作区归属立即按新目录生效。");
            }
        }
        catch (InvalidOperationException ex)
        {
            ShowDataNotice(InfoBarSeverity.Error, "没打开选择框", ex.Message);
        }
    }

    private void OnResetWeChatRootClick(object sender, RoutedEventArgs e)
    {
        App.Services.Settings?.Remove(SettingKeys.WeChatRoot);
        App.Services.ConsolidateWeChatWorkspaces();
        RefreshWeChatRoot();
        App.MainWindow?.RefreshSidebar();
        ShowDataNotice(InfoBarSeverity.Success, "已恢复默认微信流根目录", WeChatInbox.DefaultRoot);
    }

    // ---------------- 备份与迁移 ----------------

    private async void OnExportClick(object sender, RoutedEventArgs e)
    {
        if (App.Services.Db is not { } db)
        {
            ShowDataNotice(InfoBarSeverity.Error, "本地数据库不可用", App.Services.StartupError ?? "");
            return;
        }
        try
        {
            var name = $"海印备份-{DateTime.Now:yyyyMMdd-HHmmss}";
            if (await Pickers.PickSaveFileAsync(name, "海印备份", ".sqlite") is not { } path)
            {
                return;
            }
            await Task.Run(() => DatabaseBackup.Export(db, path));
            ShowDataNotice(InfoBarSeverity.Success, "已导出", path);
        }
        catch (Exception ex) when (ex is InvalidOperationException or IOException or UnauthorizedAccessException or ArgumentException or Microsoft.Data.Sqlite.SqliteException)
        {
            ShowDataNotice(InfoBarSeverity.Error, "导出失败", ex.Message);
        }
    }

    private async void OnImportClick(object sender, RoutedEventArgs e)
    {
        if (App.Services.Db is not { } db)
        {
            ShowDataNotice(InfoBarSeverity.Error, "本地数据库不可用", App.Services.StartupError ?? "");
            return;
        }
        try
        {
            if (await Pickers.PickFileAsync(".sqlite", ".db", ".bak") is not { } path)
            {
                return;
            }
            DatabaseBackup.Validate(path);
            var running = App.Services.Hosting?.RunningCount() ?? 0;
            var confirm = new ContentDialog
            {
                XamlRoot = XamlRoot,
                RequestedTheme = ActualTheme,
                Title = "导入这个备份？",
                Content = "导入会替换当前全部工作区、会话记录、技能登记和设置；当前数据会先自动备份到数据目录里的 .bak 文件。"
                    + (running > 0 ? $"\n\n正在运行的 {running} 个会话会被结束（之后发消息可以恢复）。" : ""),
                PrimaryButtonText = "导入",
                CloseButtonText = "取消",
                DefaultButton = ContentDialogButton.Close,
            };
            if (await Ui.ShowDialogAsync(confirm) != ContentDialogResult.Primary)
            {
                return;
            }
            App.Services.Hosting?.StopAll();
            var result = await Task.Run(() => DatabaseBackup.Import(db, path, DateTimeOffset.Now));
            DraftStore.ClearAll();
            App.MainWindow?.AfterDataImported();
            ShowDataNotice(InfoBarSeverity.Success, "已导入",
                $"{result.Workspaces} 个工作区、{result.Sessions} 个会话、{result.Skills} 个技能。导入前的数据备份在：{result.BackupPath}");
        }
        catch (Exception ex) when (ex is InvalidOperationException or InvalidDataException or IOException or UnauthorizedAccessException or Microsoft.Data.Sqlite.SqliteException)
        {
            ShowDataNotice(InfoBarSeverity.Error, "导入失败", ex.Message);
        }
    }

    private void ShowDataNotice(InfoBarSeverity severity, string title, string message)
    {
        DataNotice.Severity = severity;
        DataNotice.Title = title;
        DataNotice.Message = message;
        DataNotice.IsOpen = true;
    }
}
