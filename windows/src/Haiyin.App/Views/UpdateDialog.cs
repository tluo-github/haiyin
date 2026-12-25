using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using Haiyin.App.Services;
using Haiyin.Core.Updates;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Haiyin.App.Views;

/// <summary>
/// 「检查更新」弹窗（W13）：只在用户点按钮时联网。检查中 → 已是最新 / 发现新版（版本 + 说明）→ 下载（进度、可取消）
/// → SHA-256 校验通过 → 有运行中的会话先提醒 → 结束会话、拉起安装程序（静默覆盖，装完自动重开），退出海印。
/// </summary>
internal sealed class UpdateDialog : IDisposable
{
    private readonly ContentDialog _dialog;
    private readonly StackPanel _body = new() { Spacing = 10, MinWidth = 420 };
    private readonly CancellationTokenSource _cts = new();
    private UpdateRelease? _release;
    private string? _installer;
    private Stage _stage = Stage.Checking;

    private enum Stage
    {
        Checking,
        Done,
        Found,
        Downloading,
        Verified,
    }

    private UpdateDialog(XamlRoot root, ElementTheme theme)
    {
        _dialog = new ContentDialog
        {
            XamlRoot = root,
            RequestedTheme = theme,
            Title = "检查更新",
            Content = new ScrollViewer { Content = _body, MaxHeight = 480, VerticalScrollBarVisibility = ScrollBarVisibility.Auto },
            CloseButtonText = "取消",
        };
        _dialog.PrimaryButtonClick += OnPrimaryClick;
        _dialog.Closed += (_, _) => _cts.Cancel();
        _dialog.Opened += async (_, _) => await CheckAsync();
    }

    public static async Task RunAsync(XamlRoot root, ElementTheme theme)
    {
        using var dialog = new UpdateDialog(root, theme);
        await Ui.ShowDialogAsync(dialog._dialog);
    }

    public void Dispose()
    {
        _cts.Cancel();
        _cts.Dispose();
    }

    private static AppUpdater CreateUpdater() =>
        // 跳转由 AppUpdater 自己跟随（要读 releases/latest 的 Location）；走系统 / 环境代理
        new(new SocketsHttpHandler { AllowAutoRedirect = false }, $"Haiyin-Windows/{AppInfo.Version}");

    private async Task CheckAsync()
    {
        Show(Stage.Checking, Busy("正在连接 GitHub 查最新版本…"));
        try
        {
            using var updater = CreateUpdater();
            var current = AppUpdater.ParseVersion(AppInfo.Version) ?? new Version(0, 0, 0);
            var result = await updater.CheckAsync(current, _cts.Token);
            if (result.Release is not { } release)
            {
                Show(Stage.Done, Text(result.Reason), Caption($"当前版本 {AppUpdater.FormatVersion(current)}"));
                return;
            }
            _release = release;
            var items = new List<UIElement>
            {
                new TextBlock { Text = $"发现新版本 {AppUpdater.FormatVersion(release.Version)}（当前 {AppUpdater.FormatVersion(current)}）", Style = Ui.Style("BodyStrongTextBlockStyle") },
                Caption($"{release.FileName} · 下载后会先做 SHA-256 校验，通过才安装"),
            };
            if (!string.IsNullOrWhiteSpace(release.Notes))
            {
                items.Add(MarkdownView.Render(release.Notes));
            }
            Show(Stage.Found, [.. items]);
        }
        catch (UpdateException ex)
        {
            Show(Stage.Done, Text(ex.Message));
        }
        catch (OperationCanceledException)
        {
            // 用户关了弹窗
        }
    }

    private async void OnPrimaryClick(ContentDialog sender, ContentDialogButtonClickEventArgs args)
    {
        args.Cancel = true; // 弹窗留着，换下一步的内容
        try
        {
            if (_stage == Stage.Found && _release is { } release)
            {
                await DownloadAsync(release);
            }
            else if (_stage == Stage.Verified && _installer is { } installer)
            {
                Install(installer);
            }
        }
#pragma warning disable CA1031 // async void：任何意外都显示在弹窗里
        catch (Exception ex)
#pragma warning restore CA1031
        {
            Show(Stage.Done, Text("更新没能完成：" + ex.Message));
        }
    }

    private async Task DownloadAsync(UpdateRelease release)
    {
        var bar = new ProgressBar { Minimum = 0, Maximum = 100, IsIndeterminate = true };
        var status = Caption("准备下载…");
        Show(Stage.Downloading, Text($"正在下载 {release.FileName}"), bar, status);
        var progress = new Progress<DownloadProgress>(p =>
        {
            if (p.Total is > 0 and var total)
            {
                bar.IsIndeterminate = false;
                bar.Value = p.Received * 100.0 / total;
                status.Text = string.Format(CultureInfo.CurrentCulture, "{0:0.0} / {1:0.0} MB", p.Received / 1048576.0, total / 1048576.0);
            }
            else
            {
                status.Text = string.Format(CultureInfo.CurrentCulture, "已下载 {0:0.0} MB", p.Received / 1048576.0);
            }
        });
        try
        {
            using var updater = CreateUpdater();
            _installer = await updater.DownloadAsync(release, Path.Combine(Path.GetTempPath(), "HaiyinUpdate"), progress, _cts.Token);
        }
        catch (UpdateException ex)
        {
            Show(Stage.Done, Text(ex.Message));
            return;
        }
        catch (OperationCanceledException)
        {
            return;
        }
        var running = App.Services.Hosting?.RunningCount() ?? 0;
        Show(Stage.Verified,
            Text("下载完成，SHA-256 校验通过。"),
            Text(running > 0
                ? $"安装前会结束正在运行的 {running} 个会话（之后发消息能恢复），海印会自动关闭并在装好后重新打开。"
                : "安装时海印会自动关闭，装好后重新打开。"));
    }

    private void Install(string installer)
    {
        try
        {
            App.Services.Hosting?.StopAll();
            var psi = new ProcessStartInfo(installer) { UseShellExecute = true };
            foreach (var arg in new[] { "/SILENT", "/SUPPRESSMSGBOXES", "/NORESTART", "/CLOSEAPPLICATIONS" })
            {
                psi.ArgumentList.Add(arg);
            }
            using var _ = Process.Start(psi);
        }
        catch (Win32Exception ex)
        {
            Show(Stage.Done, Text("没能启动安装程序：" + ex.Message), Caption(installer));
            return;
        }
        _dialog.Hide();
        App.MainWindow?.RemoveTrayIcon();
        Application.Current.Exit();
    }

    private void Show(Stage stage, params UIElement[] content)
    {
        _stage = stage;
        _body.Children.Clear();
        foreach (var item in content)
        {
            _body.Children.Add(item);
        }
        (_dialog.PrimaryButtonText, _dialog.CloseButtonText) = stage switch
        {
            Stage.Found => ("下载并安装", "暂不"),
            Stage.Downloading => ("", "取消下载"),
            Stage.Verified => ("立即安装", "稍后"),
            Stage.Checking => ("", "取消"),
            _ => ("", "关闭"),
        };
    }

    private static StackPanel Busy(string text)
    {
        var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10 };
        row.Children.Add(new ProgressRing { IsActive = true, Width = 18, Height = 18 });
        row.Children.Add(new TextBlock { Text = text, VerticalAlignment = VerticalAlignment.Center });
        return row;
    }

    private static TextBlock Text(string text) => new() { Text = text, TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true };

    private static TextBlock Caption(string text) => new() { Text = text, Style = Ui.Style("TertiaryCaptionStyle"), TextWrapping = TextWrapping.Wrap };
}
