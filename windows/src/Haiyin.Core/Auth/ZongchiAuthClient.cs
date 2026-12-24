using System.Net;
using System.Net.Http.Json;

namespace Haiyin.Core.Auth;

/// <summary>登录态检查的结果。</summary>
public enum ZongchiAccountState
{
    /// <summary>本机没有凭据（未发任何请求）。</summary>
    NotSignedIn,
    /// <summary>服务端确认有效。</summary>
    SignedIn,
    /// <summary>网络不通，凭据保留。</summary>
    Offline,
    /// <summary>令牌失效（401），已清除本地凭据。</summary>
    SignedOut,
    /// <summary>账号被停用（403 account_disabled），已清除本地凭据。</summary>
    AccountDisabled,
    /// <summary>服务端其他错误，凭据保留。</summary>
    Error,
}

public sealed record ZongchiAccountStatus(ZongchiAccountState State, ZongchiCredential? Credential, string? Message = null);

/// <summary>
/// 总持账号接口：<c>POST /api/auth/exchange</c>、<c>GET /api/me</c>、<c>POST /api/auth/logout</c>。
/// 只有 401 或 403 account_disabled 才清本地令牌；断网保留；退出登录无论网络如何都清。
/// </summary>
public sealed class ZongchiAuthClient
{
    private readonly HttpClient _http;
    private readonly ITokenStore _tokens;
    private readonly ZongchiDevice _device;
    private readonly TimeProvider _clock;

    public ZongchiAuthClient(HttpClient http, ITokenStore tokens, string deviceName, string machineId, TimeProvider? clock = null)
    {
        _http = http ?? throw new ArgumentNullException(nameof(http));
        _tokens = tokens ?? throw new ArgumentNullException(nameof(tokens));
        ArgumentException.ThrowIfNullOrWhiteSpace(deviceName);
        if (!MachineIdentity.IsValid(machineId) || !machineId.StartsWith(MachineIdentity.Prefix, StringComparison.Ordinal))
        {
            throw new ArgumentException("machine_id 必须带 haiyin: 前缀且符合 ^[\\w:-]{8,128}$", nameof(machineId));
        }
        _device = new ZongchiDevice(deviceName, machineId);
        _clock = clock ?? TimeProvider.System;
    }

    public string MachineId => _device.MachineId;

    public string DeviceName => _device.Name;

    /// <summary>用一次性 code 换设备令牌并加密保存。</summary>
    public async Task<ZongchiCredential> ExchangeCodeAsync(string baseUrl, string code, string codeVerifier, CancellationToken cancellationToken = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(code);
        ArgumentException.ThrowIfNullOrWhiteSpace(codeVerifier);
        if (!ZongchiEndpoint.TryNormalize(baseUrl, out var normalized, out var error))
        {
            throw new ArgumentException(error, nameof(baseUrl));
        }

        using var request = ZongchiHttp.Request(
            HttpMethod.Post,
            ZongchiEndpoint.Combine(normalized, "/api/auth/exchange"),
            token: null,
            new ExchangeRequest(code, codeVerifier, "zh", _device));
        using var response = await _http.SendAsync(request, cancellationToken).ConfigureAwait(false);
        if (!response.IsSuccessStatusCode)
        {
            var body = await ZongchiHttp.ReadBodyAsync(response, cancellationToken).ConfigureAwait(false);
            throw new ZongchiException($"登录失败（{ZongchiHttp.Describe(response.StatusCode, body)}）", response.StatusCode);
        }

        var payload = await response.Content.ReadFromJsonAsync<ExchangeResponse>(ZongchiHttp.Json, cancellationToken).ConfigureAwait(false);
        if (string.IsNullOrWhiteSpace(payload?.Token))
        {
            throw new ZongchiException("登录失败：服务端没有返回令牌");
        }

        var credential = new ZongchiCredential
        {
            Token = payload.Token,
            BaseUrl = normalized,
            UserId = payload.User?.Id,
            Email = payload.User?.Email,
            Name = payload.User?.Name,
            SignedInAt = _clock.GetUtcNow(),
        };
        _tokens.Save(credential);
        return credential;
    }

    /// <summary>校验登录态；未登录时不发请求。</summary>
    public async Task<ZongchiAccountStatus> GetMeAsync(CancellationToken cancellationToken = default)
    {
        var credential = _tokens.Load();
        if (credential is null)
        {
            return new ZongchiAccountStatus(ZongchiAccountState.NotSignedIn, null);
        }

        try
        {
            using var request = ZongchiHttp.Request(HttpMethod.Get, ZongchiEndpoint.Combine(credential.BaseUrl, "/api/me"), credential.Token);
            using var response = await _http.SendAsync(request, cancellationToken).ConfigureAwait(false);

            if (response.IsSuccessStatusCode)
            {
                var me = await response.Content.ReadFromJsonAsync<MeResponse>(ZongchiHttp.Json, cancellationToken).ConfigureAwait(false);
                var refreshed = Refresh(credential, me?.User);
                return new ZongchiAccountStatus(ZongchiAccountState.SignedIn, refreshed);
            }

            var body = await ZongchiHttp.ReadBodyAsync(response, cancellationToken).ConfigureAwait(false);
            if (response.StatusCode == HttpStatusCode.Unauthorized)
            {
                _tokens.Clear();
                return new ZongchiAccountStatus(ZongchiAccountState.SignedOut, null, "登录已失效，请重新登录。");
            }
            if (ZongchiHttp.IsAccountDisabled(response.StatusCode, body))
            {
                _tokens.Clear();
                return new ZongchiAccountStatus(ZongchiAccountState.AccountDisabled, null, "总持账号已被停用。");
            }
            return new ZongchiAccountStatus(ZongchiAccountState.Error, credential, ZongchiHttp.Describe(response.StatusCode, body));
        }
        catch (Exception ex) when (ZongchiHttp.IsNetworkFailure(ex, cancellationToken))
        {
            return new ZongchiAccountStatus(ZongchiAccountState.Offline, credential, "连不上总持，已保留登录状态。");
        }
    }

    /// <summary>吊销设备令牌；无论网络是否可达都清本地凭据。</summary>
    public async Task LogoutAsync(CancellationToken cancellationToken = default)
    {
        var credential = _tokens.Load();
        if (credential is null)
        {
            return;
        }
        try
        {
            using var request = ZongchiHttp.Request(HttpMethod.Post, ZongchiEndpoint.Combine(credential.BaseUrl, "/api/auth/logout"), credential.Token);
            using var response = await _http.SendAsync(request, cancellationToken).ConfigureAwait(false);
        }
        catch (Exception ex) when (ZongchiHttp.IsNetworkFailure(ex, cancellationToken) || ex is OperationCanceledException)
        {
            // 服务端吊销失败也照样退出：本地凭据一定清掉。
        }
        finally
        {
            _tokens.Clear();
        }
    }

    private ZongchiCredential Refresh(ZongchiCredential credential, ZongchiUser? user)
    {
        if (user is null)
        {
            return credential;
        }
        var refreshed = credential with
        {
            UserId = user.Id ?? credential.UserId,
            Email = user.Email ?? credential.Email,
            Name = user.Name ?? credential.Name,
        };
        if (refreshed != credential)
        {
            _tokens.Save(refreshed);
        }
        return refreshed;
    }
}
