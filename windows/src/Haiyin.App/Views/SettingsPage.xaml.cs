using System.Diagnostics;
using System.Security;
using Haiyin.App.Services;
using Haiyin.Core.Models;
using Haiyin.Core.Setup;
using Haiyin.Core.WeChat;
using Haiyin.Core.Storage;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Haiyin.App.Views;

public sealed partial class SettingsPage : Page
{
    private readonly StartupRegistration _startup = new();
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
        var zhiyuePath = ZhiyueApp.FindExecutable();
        MarkdownModeButtons.SelectedIndex = App.Services.PreferZhiyueForMarkdown ? 1 : 0;
        MarkdownModeButtons.IsEnabled = zhiyuePath is not null;
        MarkdownModeHint.Text = zhiyuePath is not null
            ? $"已检测到本机指月（{zhiyuePath}）。在海印内阅读器顶部也可随时一键切换到指月。"
            : "未检测到本机指月，默认在海印内宽屏阅读（支持代码高亮与相对链接跳转）。";
        DataNotice.IsOpen = false;
        AutoStartNotice.IsOpen = false;
        try
        {
            AutoStartSwitch.IsOn = _startup.IsEnabled();
        }
        catch (Exception ex) when (ex is SecurityException or UnauthorizedAccessException or IOException)
        {
            AutoStartNotice.Severity = InfoBarSeverity.Warning;
            AutoStartNotice.Title = "无法读取开机自启动状态";
            AutoStartNotice.Message = ex.Message;
            AutoStartNotice.IsOpen = true;
        }
        NotificationsSwitch.IsOn = App.Services.NotificationsEnabled;
        WallpaperOpacitySlider.Value = Math.Round(App.Services.WallpaperOpacity * 100);
        RefreshWallpaper();
        if (!App.Services.Notifications.IsAvailable)
        {
            NotificationsHint.Text += "（本机现在发不了系统通知：可能在「Windows 设置 → 通知」里关掉了，或当前是调试运行。）";
        }
        RefreshWeChatRoot();
        VersionText.Text = AboutView.VersionText;
        _loading = false;
    }

    /// <summary>内容列居中，最宽 800。</summary>
    private void OnScrollerSizeChanged(object sender, SizeChangedEventArgs e) => PageColumn.Width = Math.Min(800, e.NewSize.Width);

    /// <summary>图标栏切了主题时，单选框跟着变。</summary>
    internal void SyncAppearance(AppAppearance appearance) =>
        AppearanceButtons.SelectedIndex = appearance switch { AppAppearance.Light => 1, AppAppearance.Dark => 2, _ => 0 };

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

    private void OnAutoStartToggled(object sender, RoutedEventArgs e)
    {
        if (_loading)
        {
            return;
        }
        AutoStartNotice.IsOpen = false;
        var target = AutoStartSwitch.IsOn;
        try
        {
            var exe = Environment.ProcessPath;
            if (target && string.IsNullOrWhiteSpace(exe))
            {
                throw new InvalidOperationException("找不到当前程序路径，无法写入开机启动项。");
            }
            _startup.SetEnabled(target, exe ?? "");
        }
        catch (Exception ex) when (ex is SecurityException or UnauthorizedAccessException or IOException or InvalidOperationException or ArgumentException)
        {
            AutoStartNotice.Severity = InfoBarSeverity.Error;
            AutoStartNotice.Title = "没能修改开机自动启动";
            AutoStartNotice.Message = ex.Message;
            AutoStartNotice.IsOpen = true;
            _loading = true;
            AutoStartSwitch.IsOn = !target;
            _loading = false;
        }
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

    private void OnMarkdownModeChanged(object sender, SelectionChangedEventArgs e)
    {
        if (!_loading && MarkdownModeButtons.SelectedIndex >= 0)
        {
            App.Services.PreferZhiyueForMarkdown = MarkdownModeButtons.SelectedIndex == 1;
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
