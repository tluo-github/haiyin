using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.Text;
using Haiyin.Core.Hooks;
using Haiyin.Core.Models;
using Haiyin.Core.Pty;
using Haiyin.Core.Setup;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Haiyin.App.Views;

/// <summary>「设置 → 权限与工具」：检测 / 安装 / 官方登录 / 接入 hooks，过程写进日志区。</summary>
public sealed partial class ToolsPage : Page
{
    private readonly DispatcherQueue _ui = DispatcherQueue.GetForCurrentThread();
    private bool _busy;

    public ToolsPage()
    {
        InitializeComponent();
        Loaded += async (_, _) =>
        {
            if (App.Services.LastEnvironment is { } report)
            {
                Render(report);
            }
            await RefreshAsync();
        };
    }

    /// <summary>内容列居中，最宽 800。</summary>
    private void OnScrollerSizeChanged(object sender, SizeChangedEventArgs e) => PageColumn.Width = Math.Min(800, e.NewSize.Width);

    private static Services.AppServices Services => App.Services;

    private async Task RefreshAsync()
    {
        CheckingBar.IsOpen = true;
        SetButtonsEnabled(false);
        try
        {
            Render(await Services.RefreshEnvironmentAsync());
        }
        finally
        {
            CheckingBar.IsOpen = false;
            SetButtonsEnabled(!_busy);
        }
    }

    private void Render(CliEnvironmentReport r)
    {
        ClaudeRows.Children.Clear();
        ClaudeRows.Children.Add(StatusRow.Create(r.Claude.Installed, "程序",
            r.Claude.Installed ? $"{r.Claude.Version ?? "版本未知"} · {r.Claude.Path}" : "未安装"));
        ClaudeRows.Children.Add(StatusRow.Create(r.GitBashPath is not null, "Git Bash",
            r.GitBashPath ?? "未安装（Claude Code 在 Windows 上需要 Git for Windows）"));
        ClaudeRows.Children.Add(StatusRow.Create(r.Claude.Installed ? r.ClaudeAuth?.LoggedIn : null, "官方登录",
            !r.Claude.Installed ? "安装后再登录"
            : r.ClaudeAuth is null ? "无法读取登录状态"
            : r.ClaudeAuth.LoggedIn ? $"已登录（{AuthMethodText(r.ClaudeAuth.AuthMethod)}）" : "未登录"));
        ClaudeRows.Children.Add(StatusRow.Create(r.ClaudeHooks.Installed, "状态 hooks",
            (r.ClaudeHooks.Installed ? "已接入 · " : "未接入 · ") + r.ClaudeHooks.Path));

        AgyRows.Children.Clear();
        AgyRows.Children.Add(StatusRow.Create(r.Agy.Installed, "程序",
            r.Agy.Installed ? $"{r.Agy.Version ?? "版本未知"} · {r.Agy.Path}" : "未安装（随 Google Antigravity 一起安装）"));
        AgyRows.Children.Add(StatusRow.Create(r.Agy.Installed ? r.AgyHooks.Installed : null, "状态 hooks",
            (r.AgyHooks.Installed ? "已接入 · " : "未接入 · ") + r.AgyHooks.Path));

        InstallClaudeButton.Visibility = r.Claude.Installed ? Visibility.Collapsed : Visibility.Visible;
        InstallGitButton.Visibility = r.GitBashPath is null ? Visibility.Visible : Visibility.Collapsed;
        LoginClaudeButton.Visibility = r.Claude.Installed && r.ClaudeAuth?.LoggedIn != true ? Visibility.Visible : Visibility.Collapsed;
        ClaudeHooksButton.Content = r.ClaudeHooks.Installed ? "移除 hooks" : "接入 hooks";
        ClaudeHooksButton.Tag = r.ClaudeHooks.Installed;
        DownloadAgyButton.Visibility = r.Agy.Installed ? Visibility.Collapsed : Visibility.Visible;
        // agy 没装时不凭空创建它的配置；已接入的仍允许移除。
        AgyHooksButton.Visibility = r.Agy.Installed || r.AgyHooks.Installed ? Visibility.Visible : Visibility.Collapsed;
        AgyHooksButton.Content = r.AgyHooks.Installed ? "移除 hooks" : "接入 hooks";
        AgyHooksButton.Tag = r.AgyHooks.Installed;
    }

    private static string AuthMethodText(string? method) => method switch
    {
        "claude.ai" => "Claude 订阅",
        null or "" => "未知方式",
        _ => method,
    };

    private void OnRefreshClick(object sender, RoutedEventArgs e) => _ = RefreshAsync();

    private void OnInstallClaudeClick(object sender, RoutedEventArgs e) =>
        _ = RunInstallerAsync("Claude Code", ToolInstallCommands.Claude);

    private void OnInstallGitClick(object sender, RoutedEventArgs e) =>
        _ = RunInstallerAsync("Git for Windows", ToolInstallCommands.Git);

    private void OnDownloadAgyClick(object sender, RoutedEventArgs e)
    {
        using var _ = Process.Start(new ProcessStartInfo(ToolInstallCommands.AgyDownloadUrl) { UseShellExecute = true });
        Log($"已在浏览器打开 agy 官方下载页：{ToolInstallCommands.AgyDownloadUrl}，安装后点「重新检测」。");
    }

    private void OnClaudeHooksClick(object sender, RoutedEventArgs e) =>
        ToggleHooks(SessionTool.Claude, ClaudeHooksButton.Tag is true);

    private void OnAgyHooksClick(object sender, RoutedEventArgs e) =>
        ToggleHooks(SessionTool.Agy, AgyHooksButton.Tag is true);

    private void ToggleHooks(SessionTool tool, bool installed)
    {
        var path = HookInstaller.TargetPath(tool, Services.UserProfile);
        try
        {
            if (installed)
            {
                var result = HookInstaller.Uninstall(tool, path);
                Log($"{tool.ToWire()} hooks：{ActionText(result.Action)} · {path}");
            }
            else
            {
                var deploy = Services.DeployCli();
                if (!File.Exists(Services.Paths.CliExe))
                {
                    Log($"没有找到 haiyin.exe（{Services.Paths.CliExe}），无法接入 hooks。");
                    return;
                }
                Log($"haiyin.exe 已就位：{Services.Paths.CliExe}（更新 {deploy.Copied} 个文件）");
                var result = HookInstaller.Install(tool, path, Services.Paths.CliExe);
                Log($"{tool.ToWire()} hooks：{ActionText(result.Action)} · {path}{(result.BackedUp ? "（已备份原文件为 .haiyin-bak）" : "")}");
            }
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or InvalidDataException or System.Text.Json.JsonException)
        {
            Log($"操作失败：{ex.Message}");
        }
        _ = RefreshAsync();
    }

    private static string ActionText(HookAction action) => action switch
    {
        HookAction.Installed => "已接入",
        HookAction.Updated => "已更新",
        HookAction.Removed => "已移除",
        _ => "无变化",
    };

    private async Task RunInstallerAsync(string name, (string File, string[] Args, string Display) command)
    {
        if (_busy)
        {
            return;
        }
        _busy = true;
        SetButtonsEnabled(false);
        Log($"开始安装 {name}：{command.Display}");
        try
        {
            var result = await ProcessRunner.RunAsync(command.File, command.Args, TimeSpan.FromMinutes(20), line => _ui.TryEnqueue(() => Log(line)));
            Log(result.TimedOut ? $"{name} 安装超时。" : result.ExitCode == 0 ? $"{name} 安装完成。" : $"{name} 安装失败（退出码 {result.ExitCode}）。");
        }
        catch (Win32Exception ex)
        {
            Log($"无法运行安装命令：{ex.Message}");
        }
        finally
        {
            _busy = false;
        }
        await RefreshAsync();
    }

    /// <summary>在后台伪终端里跑官方 <c>claude auth login --claudeai</c>：它会自动打开浏览器完成订阅登录，海印只转述输出、不碰凭据。</summary>
    private async void OnLoginClaudeClick(object sender, RoutedEventArgs e)
    {
        var claude = Services.CliEnvironment.FindClaude();
        if (claude is null || _busy)
        {
            return;
        }
        _busy = true;
        SetButtonsEnabled(false);
        Log("正在打开 Claude 官方登录（浏览器里完成订阅登录后会自动回来）…");
        try
        {
            using var pty = ConPtySession.Start(new ConPtyStartInfo
            {
                FileName = claude,
                Arguments = ["auth", "login", "--claudeai"],
                WorkingDirectory = Services.UserProfile,
            });
            var decoder = Encoding.UTF8.GetDecoder();
            var pending = new StringBuilder();
            pty.OutputReceived += (_, chunk) =>
            {
                lock (pending)
                {
                    var chars = new char[decoder.GetCharCount(chunk.Span, flush: false)];
                    decoder.GetChars(chunk.Span, chars, flush: false);
                    pending.Append(chars);
                    var text = pending.ToString();
                    var cut = text.LastIndexOfAny(['\n', '\r']);
                    if (cut < 0)
                    {
                        return;
                    }
                    pending.Remove(0, cut + 1);
                    foreach (var line in Ansi.Strip(text[..cut]).Split('\n').Select(l => l.Trim()).Where(l => l.Length > 0))
                    {
                        _ui.TryEnqueue(() => Log(line));
                    }
                }
            };
            var completed = await Task.WhenAny(pty.Exited, Task.Delay(TimeSpan.FromMinutes(10)));
            Log(completed == pty.Exited ? "登录流程结束。" : "登录等待超时，已停止。");
        }
        catch (Win32Exception ex)
        {
            Log($"无法启动登录：{ex.Message}");
        }
        finally
        {
            _busy = false;
        }
        await RefreshAsync();
    }

    private void SetButtonsEnabled(bool enabled)
    {
        foreach (var b in new[] { InstallClaudeButton, InstallGitButton, LoginClaudeButton, ClaudeHooksButton, DownloadAgyButton, AgyHooksButton })
        {
            b.IsEnabled = enabled;
        }
    }

    private void Log(string line)
    {
        var stamp = DateTime.Now.ToString("HH:mm:ss", CultureInfo.CurrentCulture);
        LogBox.Text += $"[{stamp}] {line}{Environment.NewLine}";
        LogBox.SelectionStart = LogBox.Text.Length;
    }
}
