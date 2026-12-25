using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using Haiyin.Core.Auth;
using Haiyin.Core.Storage;
using Haiyin.Core.Sync;
using Microsoft.UI.Dispatching;

namespace Haiyin.App.Services;

/// <summary>
/// 总持账号的界面状态：登录 / 退出、启动时校验、定时增量同步 Token。
/// 只在 UI 线程上调用；未登录时不发任何网络请求。
/// </summary>
internal sealed class AccountService : IDisposable
{
    private static readonly TimeSpan SyncInterval = TimeSpan.FromMinutes(30);

    private readonly ITokenStore _tokens;
    private readonly SettingsStore? _settings;
    private readonly ZongchiAuthClient _auth;
    private readonly ZongchiLoginFlow _loginFlow;
    private readonly ZongchiTokenSyncClient? _sync;
    private readonly DispatcherQueueTimer _timer;
    private CancellationTokenSource? _loginCts;

    public AccountService(HttpClient http, ITokenStore tokens, string machineId, SettingsStore? settings, DailyTokenStore? usage)
    {
        _tokens = tokens;
        _settings = settings;
        _auth = new ZongchiAuthClient(http, tokens, MachineIdentity.DeviceName(Environment.MachineName), machineId);
        _loginFlow = new ZongchiLoginFlow(_auth, OpenBrowser);
        _sync = settings is not null && usage is not null ? new ZongchiTokenSyncClient(http, tokens, usage, settings) : null;

        _timer = DispatcherQueue.GetForCurrentThread().CreateTimer();
        _timer.Interval = SyncInterval;
        _timer.Tick += (_, _) => _ = SyncCoreAsync(silent: true);
    }

    public event EventHandler? Changed;

    public ZongchiCredential? Credential { get; private set; }
    public bool IsSignedIn => Credential is not null;
    public bool IsLoggingIn { get; private set; }
    public bool IsSyncing { get; private set; }
    public string? StatusMessage { get; private set; }
    public bool StatusIsError { get; private set; }
    public string DeviceName => _auth.DeviceName;
    public DateTimeOffset? LastSyncedAt => _sync?.LastSyncedAt;

    /// <summary>当前使用的服务地址（登录后以凭据里的地址为准）。</summary>
    public string BaseUrl =>
        Credential?.BaseUrl ??
        (ZongchiEndpoint.TryNormalize(_settings?.Get(SettingKeys.ZongchiBaseUrl), out var url, out _) ? url : ZongchiEndpoint.DefaultBaseUrl);

    public string LastSyncText => LastSyncedAt is { } t
        ? t.ToLocalTime().ToString("yyyy-MM-dd HH:mm", CultureInfo.CurrentCulture)
        : "尚未同步";

    /// <summary>启动：读本地凭据；已登录则后台校验并同步一次。</summary>
    public void Start()
    {
        Credential = _tokens.Load();
        Raise();
        if (IsSignedIn)
        {
            _timer.Start();
            _ = VerifyAndSyncAsync();
        }
    }

    public bool TrySetBaseUrl(string input, out string? error)
    {
        if (IsSignedIn)
        {
            error = "请先退出登录再修改服务地址。";
            return false;
        }
        if (_settings is null)
        {
            error = "本地数据库不可用，无法保存。";
            return false;
        }
        if (!ZongchiEndpoint.TryNormalize(input, out var url, out error))
        {
            return false;
        }
        if (url == ZongchiEndpoint.DefaultBaseUrl)
        {
            _settings.Remove(SettingKeys.ZongchiBaseUrl);
        }
        else
        {
            _settings.Set(SettingKeys.ZongchiBaseUrl, url);
        }
        Raise();
        return true;
    }

    public async Task LoginAsync()
    {
        if (IsLoggingIn || IsSignedIn)
        {
            return;
        }
        _loginCts = new CancellationTokenSource();
        IsLoggingIn = true;
        // 「登录中」面板自带说明，这里清掉旧提示，避免同一句话出现两遍。
        StatusMessage = null;
        Raise();
        try
        {
            Credential = await _loginFlow.LoginAsync(BaseUrl, cancellationToken: _loginCts.Token);
            SetStatus($"登录成功：{Credential.DisplayName}", error: false);
            _timer.Start();
            IsLoggingIn = false;
            await SyncCoreAsync(silent: true);
            _ = _sync?.SendHeartbeatAsync(AppInfo.Version);
        }
        catch (OperationCanceledException)
        {
            SetStatus("已取消登录。", error: false);
        }
        catch (Exception ex) when (ex is TimeoutException or ZongchiException or HttpRequestException or ArgumentException)
        {
            SetStatus(ex is HttpRequestException ? "连不上总持，请检查网络后重试。" : ex.Message, error: true);
        }
        finally
        {
            IsLoggingIn = false;
            _loginCts.Dispose();
            _loginCts = null;
            Raise();
        }
    }

    public void CancelLogin() => _loginCts?.Cancel();

    public async Task LogoutAsync()
    {
        _timer.Stop();
        await _auth.LogoutAsync();
        Credential = null;
        SetStatus("已退出登录，海印回到完全离线运行。", error: false);
    }

    public Task SyncNowAsync() => SyncCoreAsync(silent: false);

    private async Task VerifyAndSyncAsync()
    {
        try
        {
            var status = await _auth.GetMeAsync();
            switch (status.State)
            {
                case ZongchiAccountState.SignedIn:
                    Credential = status.Credential;
                    Raise();
                    await SyncCoreAsync(silent: true);
                    _ = _sync?.SendHeartbeatAsync(AppInfo.Version);
                    break;
                case ZongchiAccountState.SignedOut:
                case ZongchiAccountState.AccountDisabled:
                    SignedOutByServer(status.Message);
                    break;
                default:
                    // 断网或服务端临时错误：保留登录状态，等下次定时同步。
                    break;
            }
        }
#pragma warning disable CA1031 // 后台校验失败不能影响界面
        catch (Exception ex)
#pragma warning restore CA1031
        {
            Debug.WriteLine($"总持登录态校验失败：{ex.GetType().Name}");
        }
    }

    private async Task SyncCoreAsync(bool silent)
    {
        if (!IsSignedIn || IsSyncing)
        {
            return;
        }
        if (_sync is null)
        {
            SetStatus("本地数据库不可用，无法同步。", error: true);
            return;
        }

        IsSyncing = true;
        Raise();
        try
        {
            var result = await _sync.SyncDailyTokensAsync();
            switch (result.State)
            {
                case TokenSyncState.Synced:
                    if (!silent || result.Count > 0)
                    {
                        SetStatus(result.Count > 0 ? $"已同步 {result.Count} 条 Token 统计。" : "已是最新，没有需要同步的统计。", error: false);
                    }
                    break;
                case TokenSyncState.SignedOut:
                    SignedOutByServer(result.Message);
                    break;
                case TokenSyncState.NotSignedIn:
                    Credential = null;
                    break;
                default:
                    if (!silent)
                    {
                        SetStatus(result.Message ?? "同步失败。", error: true);
                    }
                    break;
            }
        }
#pragma warning disable CA1031 // 同步失败只提示，不崩
        catch (Exception ex)
#pragma warning restore CA1031
        {
            if (!silent)
            {
                SetStatus($"同步失败：{ex.Message}", error: true);
            }
        }
        finally
        {
            IsSyncing = false;
            Raise();
        }
    }

    private void SignedOutByServer(string? message)
    {
        _timer.Stop();
        Credential = null;
        SetStatus(message ?? "登录已失效，请重新登录。", error: true);
    }

    private void SetStatus(string message, bool error)
    {
        StatusMessage = message;
        StatusIsError = error;
        Raise();
    }

    private void Raise() => Changed?.Invoke(this, EventArgs.Empty);

    private static bool OpenBrowser(Uri url)
    {
        try
        {
            using var process = Process.Start(new ProcessStartInfo(url.AbsoluteUri) { UseShellExecute = true });
            return true;
        }
        catch (Win32Exception)
        {
            return false;
        }
    }

    public void Dispose()
    {
        _timer.Stop();
        _loginCts?.Cancel();
    }
}
