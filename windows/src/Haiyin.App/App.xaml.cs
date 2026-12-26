using Haiyin.App.Services;
using Microsoft.UI.Xaml;

namespace Haiyin.App;

#pragma warning disable CA1001 // 见 _inboxCts 注释
public partial class App : Application
#pragma warning restore CA1001
{
    private MainWindow? _window;

    public App()
    {
        InitializeComponent();
    }

    internal static AppServices Services { get; private set; } = null!;

    internal static MainWindow? MainWindow => (Current as App)?._window;

    // App 与进程同寿，令牌在窗口关闭时取消即可，不单独释放。
#pragma warning disable CA2213
    private readonly CancellationTokenSource _inboxCts = new();
#pragma warning restore CA2213

    /// <summary>
    /// 微信流收件：登记自己的 exe 路径（CLI 据此在 App 没开时拉起它），并在本机命名管道上接单；
    /// 收到就回执 pending，转到 UI 线程弹收件窗。
    /// </summary>
    private void StartInboxServer()
    {
        var paths = Services.Paths;
        try
        {
            Directory.CreateDirectory(Path.GetDirectoryName(paths.AppPathFile)!);
            File.WriteAllText(paths.AppPathFile, Environment.ProcessPath ?? "");
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            System.Diagnostics.Debug.WriteLine($"登记 App 路径失败：{ex.Message}");
        }
        var queue = Microsoft.UI.Dispatching.DispatcherQueue.GetForCurrentThread();
        _window!.Closed += (_, _) => _inboxCts.Cancel();
        _ = Task.Run(async () =>
        {
            try
            {
                await Haiyin.Core.WeChat.InboxPipe.ServeAsync(paths.InboxPipeName, request =>
                {
                    if (Services.Inbox is null)
                    {
                        return Task.FromResult(new Haiyin.Core.WeChat.InboxReply { Ok = false, Error = "海印本地数据不可用" });
                    }
                    var folder = InboxService.FolderOf(request);
                    if (folder is null)
                    {
                        return Task.FromResult(new Haiyin.Core.WeChat.InboxReply { Ok = false, Error = "没找到聊天记录 .md" });
                    }
                    queue.TryEnqueue(() => MainWindow?.HandleInbox(request));
                    return Task.FromResult(new Haiyin.Core.WeChat.InboxReply { Ok = true, Pending = true, Workspace = folder.Directory });
                }, _inboxCts.Token).ConfigureAwait(false);
            }
            catch (IOException ex)
            {
                // 另一个海印已在接单（管道被占用）。
                System.Diagnostics.Debug.WriteLine($"收件管道不可用：{ex.Message}");
            }
        });
    }

    // 与进程同寿：句柄在，别的海印就知道已有一个在跑
#pragma warning disable CA2213
    private EventWaitHandle? _showWindow;
#pragma warning restore CA2213

    /// <summary>已有海印在跑（可能收在托盘里）：让它把窗口唤出来，自己退出。两个同时跑会互相把会话标成离线。</summary>
    private bool HandOverToRunningInstance()
    {
        _showWindow = new EventWaitHandle(false, EventResetMode.AutoReset, Haiyin.Core.HaiyinPaths.Default.ShowWindowEventName, out var first);
        if (first)
        {
            return false;
        }
        _ = NativeMethods.AllowSetForegroundWindow(-1);
        _showWindow.Set();
        return true;
    }

    private void ListenForShowRequests()
    {
        var queue = Microsoft.UI.Dispatching.DispatcherQueue.GetForCurrentThread();
        var signal = _showWindow!;
        new Thread(() =>
        {
            while (signal.WaitOne())
            {
                queue.TryEnqueue(() => MainWindow?.BringToFront());
            }
        }) { IsBackground = true, Name = "haiyin-show" }.Start();
    }

    protected override void OnLaunched(LaunchActivatedEventArgs args)
    {
        // 由安装程序拉起时先重开一次；要在占用单实例标记之前
        if (RedirectionGuard.RelaunchIfNeeded(Haiyin.Core.HaiyinPaths.Default) || HandOverToRunningInstance())
        {
            Environment.Exit(0);
            return;
        }
        Services = AppServices.Create();
        // 通知要在窗口激活前注册；点击通知（App 在跑时）切回 UI 线程打开对应会话
        Services.Notifications.Register();
        var queueForNotifications = Microsoft.UI.Dispatching.DispatcherQueue.GetForCurrentThread();
        Services.Notifications.Invoked += (_, id) => queueForNotifications.TryEnqueue(() => MainWindow?.OpenFromNotification(id));
        var startMinimized = Haiyin.Core.Setup.StartupRegistration.IsMinimizedLaunch(Environment.GetCommandLineArgs().Skip(1));
        var launchSession = Haiyin.App.Services.NotificationService.SessionFromLaunch();
        _window = new MainWindow();
        _window.Closed += (_, _) => Services.Dispose();
        if (startMinimized && launchSession is null && _window.StartHiddenInTray())
        {
            // 开机自启动静默收进右下角托盘：不弹首次气泡、不抢前台焦点
        }
        else
        {
            _window.Activate();
        }
        ListenForShowRequests();
        // 被点击通知拉起：直接打开那个会话
        if (launchSession is not null)
        {
            _window.OpenFromNotification(launchSession);
        }
        StartInboxServer();
        _ = Task.Run(async () =>
        {
            try
            {
                Services.DeployCli();
                // 旧版给 agy 写的 hook 命令在 cmd 里跑不起来，已接入的自动换成新写法
                Haiyin.Core.Hooks.HookInstaller.RepairAgy(
                    Haiyin.Core.Hooks.HookInstaller.AgyHooksPath(Services.UserProfile), Services.Paths.CliExe);
            }
#pragma warning disable CA1031 // 部署失败不影响启动，下次再试
            catch (Exception ex)
#pragma warning restore CA1031
            {
                System.Diagnostics.Debug.WriteLine($"haiyin.exe 部署或 agy hook 修正失败：{ex.GetType().Name}");
            }
            await Services.RecoverPendingAgyAsync().ConfigureAwait(false);
            return await Services.RefreshEnvironmentAsync().ConfigureAwait(false);
        });
    }
}
