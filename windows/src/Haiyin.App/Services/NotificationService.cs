using Haiyin.Core.Hosting;
using Microsoft.Windows.AppNotifications;
using Microsoft.Windows.AppNotifications.Builder;

namespace Haiyin.App.Services;

/// <summary>
/// Windows 原生桌面通知（W12，Windows App SDK <c>AppNotificationManager</c>，不引第三方包）。
/// 注册或发送失败（如调试环境、系统关了通知）一律静默降级，不弹错不崩溃。
/// 点击通知把会话 id 交给 <see cref="Invoked"/>（可能在后台线程触发）。
/// </summary>
internal sealed class NotificationService : IDisposable
{
    private const string SessionArgument = "sessionId";
    private bool _registered;

    /// <summary>用户点了某条通知（参数为海印会话 id）。</summary>
    public event EventHandler<string>? Invoked;

    public bool IsAvailable => _registered;

    /// <summary>App 启动时调用一次（要在主窗口激活前，点击通知拉起 App 时才能接到参数）。</summary>
    public void Register()
    {
        try
        {
            AppNotificationManager.Default.NotificationInvoked += OnInvoked;
            var icon = new Uri(Path.Combine(AppContext.BaseDirectory, "Assets", "haiyin-256.png"));
            AppNotificationManager.Default.Register("海印", icon);
            _registered = true;
        }
#pragma warning disable CA1031 // 通知是锦上添花：任何注册失败都只降级
        catch (Exception ex)
#pragma warning restore CA1031
        {
            _registered = false;
            System.Diagnostics.Debug.WriteLine($"桌面通知不可用：{ex.GetType().Name} {ex.Message}");
        }
    }

    public void Show(SessionNotification notification)
    {
        ArgumentNullException.ThrowIfNull(notification);
        if (!_registered)
        {
            return;
        }
        try
        {
            var toast = new AppNotificationBuilder()
                .AddArgument(SessionArgument, notification.SessionId)
                .AddText(notification.Title)
                .AddText(notification.Body)
                .BuildNotification();
            AppNotificationManager.Default.Show(toast);
        }
#pragma warning disable CA1031 // 发送失败只跳过
        catch (Exception ex)
#pragma warning restore CA1031
        {
            System.Diagnostics.Debug.WriteLine($"桌面通知发送失败：{ex.GetType().Name}");
        }
    }

    /// <summary>App 是被点击通知拉起的：取出会话 id。</summary>
    public static string? SessionFromLaunch()
    {
        try
        {
            var args = Microsoft.Windows.AppLifecycle.AppInstance.GetCurrent().GetActivatedEventArgs();
            return args.Kind == Microsoft.Windows.AppLifecycle.ExtendedActivationKind.AppNotification &&
                   args.Data is AppNotificationActivatedEventArgs n &&
                   n.Arguments.TryGetValue(SessionArgument, out var id) ? id : null;
        }
#pragma warning disable CA1031
        catch (Exception)
#pragma warning restore CA1031
        {
            return null;
        }
    }

    private void OnInvoked(AppNotificationManager sender, AppNotificationActivatedEventArgs args)
    {
        if (args.Arguments.TryGetValue(SessionArgument, out var id) && !string.IsNullOrEmpty(id))
        {
            Invoked?.Invoke(this, id);
        }
    }

    public void Dispose()
    {
        if (!_registered)
        {
            return;
        }
        try
        {
            AppNotificationManager.Default.NotificationInvoked -= OnInvoked;
            AppNotificationManager.Default.Unregister();
        }
#pragma warning disable CA1031
        catch (Exception)
#pragma warning restore CA1031
        {
        }
        _registered = false;
    }
}
