using System.ComponentModel;
using System.Diagnostics;
using Haiyin.App.Views;
using Haiyin.Core.Hosting;
using Haiyin.Core.Models;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Haiyin.App.Services;

/// <summary>对话页与左栏共用的会话操作：结束前确认、在终端打开、在资源管理器打开、改名。</summary>
internal static class SessionActions
{
    /// <summary>AI 还在处理（working / waiting）时结束进程会中断这一轮，先确认；不忙直接返回 true。</summary>
    public static async Task<bool> ConfirmStopIfBusyAsync(XamlRoot root, ElementTheme theme, Session? session)
    {
        if (session?.Status is not (SessionStatus.Working or SessionStatus.Waiting) || App.Services.Hosting?.IsRunning(session.Id) != true)
        {
            return true;
        }
        var confirm = new ContentDialog
        {
            XamlRoot = root,
            RequestedTheme = theme,
            Title = "AI 还在处理中",
            Content = "现在结束会中断这一轮任务（之后发消息能恢复会话，但这一轮不会接着做）。确定结束吗？",
            PrimaryButtonText = "结束",
            CloseButtonText = "再等等",
            DefaultButton = ContentDialogButton.Close,
        };
        return await Ui.ShowDialogAsync(confirm) == ContentDialogResult.Primary;
    }

    private static readonly Haiyin.Core.Pty.AttachLaunchCoalescer AttachCoalescer = new();

    /// <summary>
    /// 在终端打开：把 Windows Terminal 接到后台正在跑的同一个会话上，不结束、不重启；关掉终端会话照常运行。
    /// 已有活跃附着时直接聚焦已有终端窗口不重复开标签；短时间内连点自动防抖。成功返回 null，失败返回（标题, 说明）。
    /// </summary>
    public static async Task<(string Title, string Message)?> OpenInTerminalAsync(Session session)
    {
        ArgumentNullException.ThrowIfNull(session);
        if (App.Services.Hosting is not { } hosting)
        {
            return ("没能打开终端", "托管服务不可用");
        }
        var decision = AttachCoalescer.TryBegin(session.Id, hosting.HasActiveAttachClient(session.Id));
        if (decision == Haiyin.Core.Pty.AttachLaunchDecision.IgnoreDuplicate)
        {
            return null;
        }
        if (decision == Haiyin.Core.Pty.AttachLaunchDecision.FocusExisting)
        {
            _ = NativeMethods.TryFocusTerminalWindow(session.Title);
            return null;
        }

        var launched = false;
        try
        {
            var paths = App.Services.Paths;
            var cli = File.Exists(paths.CliExe) ? paths.CliExe : Path.Combine(AppServices.BundledCliDir, "haiyin.exe");
            if (!File.Exists(cli))
            {
                return ("没能打开终端", "缺少 haiyin.exe，请重新安装海印。");
            }
            try
            {
                if (!hosting.IsRunning(session.Id))
                {
                    await Task.Run(() => hosting.Resume(session.Id)).ConfigureAwait(false);
                }
            }
            catch (Exception ex) when (ex is InvalidOperationException or IOException or Win32Exception or ArgumentException)
            {
                return ("没能恢复会话", ex.Message);
            }

            var cwd = Directory.Exists(session.Cwd) ? session.Cwd : null;
            try
            {
                var psi = new ProcessStartInfo("wt.exe") { UseShellExecute = false };
                foreach (var arg in LaunchPlanner.TerminalAttachArguments(cli, session.Id, paths.PtyAttachPipeName, session.Title, cwd))
                {
                    psi.ArgumentList.Add(arg);
                }
                using var _ = Process.Start(psi);
                launched = true;
                return null;
            }
            catch (Win32Exception)
            {
                // 没装 Windows Terminal：下面直接开一个控制台窗口
            }
            try
            {
                var psi = new ProcessStartInfo(cli) { UseShellExecute = true };
                foreach (var arg in LaunchPlanner.AttachArguments(session.Id, paths.PtyAttachPipeName))
                {
                    psi.ArgumentList.Add(arg);
                }
                using var _ = Process.Start(psi);
                launched = true;
                return null;
            }
            catch (Win32Exception ex)
            {
                return ("没能打开终端", ex.Message);
            }
        }
        finally
        {
            AttachCoalescer.Complete(session.Id, launched);
        }
    }

    /// <summary>在资源管理器里打开目录；目录不存在返回 false。</summary>
    public static bool OpenInExplorer(string? dir)
    {
        if (string.IsNullOrWhiteSpace(dir) || !Directory.Exists(dir))
        {
            return false;
        }
        try
        {
            using var _ = Process.Start(new ProcessStartInfo("explorer.exe") { ArgumentList = { dir }, UseShellExecute = false });
            return true;
        }
        catch (Win32Exception)
        {
            return false;
        }
    }

    /// <summary>在资源管理器里定位到文件（选中它）。</summary>
    public static void RevealInExplorer(string path)
    {
        if (!File.Exists(path) && !Directory.Exists(path))
        {
            return;
        }
        try
        {
            using var _ = Process.Start(new ProcessStartInfo("explorer.exe") { ArgumentList = { "/select," + path }, UseShellExecute = false });
        }
        catch (Win32Exception)
        {
            // 打不开就算了
        }
    }

    /// <summary>弹改名框；确定且标题非空时返回新标题。</summary>
    public static async Task<string?> AskTitleAsync(XamlRoot root, ElementTheme theme, string current)
    {
        var box = new TextBox { Text = current, PlaceholderText = "会话标题", MaxLength = 80 };
        box.Loaded += (_, _) => { box.Focus(FocusState.Programmatic); box.SelectAll(); };
        var dialog = new ContentDialog
        {
            XamlRoot = root,
            RequestedTheme = theme,
            Title = "重命名会话",
            Content = box,
            PrimaryButtonText = "保存",
            CloseButtonText = "取消",
            DefaultButton = ContentDialogButton.Primary,
        };
        if (await Ui.ShowDialogAsync(dialog) != ContentDialogResult.Primary)
        {
            return null;
        }
        var title = box.Text.Trim();
        return title.Length == 0 ? null : title;
    }
}
