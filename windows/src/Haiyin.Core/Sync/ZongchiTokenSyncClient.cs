using System.Globalization;
using System.Net;
using Haiyin.Core.Auth;
using Haiyin.Core.Storage;

namespace Haiyin.Core.Sync;

public enum TokenSyncState
{
    /// <summary>没登录，未发任何请求。</summary>
    NotSignedIn,
    /// <summary>同步成功（可能 0 行）。</summary>
    Synced,
    /// <summary>令牌失效（401），已清除本地凭据。</summary>
    SignedOut,
    /// <summary>网络不通，下次再试。</summary>
    Offline,
    /// <summary>服务端拒绝或出错，下次整批重发。</summary>
    Failed,
}

public sealed record TokenSyncResult(TokenSyncState State, int Count = 0, string? Message = null);

/// <summary>
/// 每日 Token 统计同步：增量读 <c>session_daily_tokens</c>，按 <c>PUT /api/ingest/daily</c> 批量上报（每批 ≤ 3000 行）。
/// 只上报项目短名与会话 id，绝不上传本机完整路径或聊天正文；未登录时不发任何请求。
/// 全部批次成功才推进游标，失败时下次整批重发（服务端按行覆盖，重发无害）。
/// </summary>
public sealed class ZongchiTokenSyncClient(
    HttpClient http,
    ITokenStore tokens,
    DailyTokenStore usage,
    SettingsStore settings,
    TimeProvider? clock = null)
{
    public const int MaxRowsPerRequest = 3000;

    private readonly HttpClient _http = http ?? throw new ArgumentNullException(nameof(http));
    private readonly ITokenStore _tokens = tokens ?? throw new ArgumentNullException(nameof(tokens));
    private readonly DailyTokenStore _usage = usage ?? throw new ArgumentNullException(nameof(usage));
    private readonly SettingsStore _settings = settings ?? throw new ArgumentNullException(nameof(settings));
    private readonly TimeProvider _clock = clock ?? TimeProvider.System;

    /// <summary>每批行数（单测可调小；线上固定为总持上限 3000）。</summary>
    internal int BatchSize { get; init; } = MaxRowsPerRequest;

    /// <summary>最近一次同步成功的时间（本机记录）。</summary>
    public DateTimeOffset? LastSyncedAt => ParseTime(_settings.Get(SettingKeys.ZongchiLastSyncAt));

    public async Task<TokenSyncResult> SyncDailyTokensAsync(CancellationToken cancellationToken = default)
    {
        var credential = _tokens.Load();
        if (credential is null)
        {
            return new TokenSyncResult(TokenSyncState.NotSignedIn);
        }

        var pending = _usage.ListUpdatedAfter(ParseTime(_settings.Get(SettingKeys.ZongchiSyncCursor)));
        var rows = pending.Select(ToIngestRow).OfType<DailyIngestRow>().ToList();
        var url = ZongchiEndpoint.Combine(credential.BaseUrl, "/api/ingest/daily");

        try
        {
            foreach (var batch in rows.Chunk(BatchSize))
            {
                using var request = ZongchiHttp.Request(HttpMethod.Put, url, credential.Token, new DailyIngestRequest(false, batch));
                using var response = await _http.SendAsync(request, cancellationToken).ConfigureAwait(false);
                if (response.IsSuccessStatusCode)
                {
                    continue;
                }
                var body = await ZongchiHttp.ReadBodyAsync(response, cancellationToken).ConfigureAwait(false);
                if (response.StatusCode == HttpStatusCode.Unauthorized || ZongchiHttp.IsAccountDisabled(response.StatusCode, body))
                {
                    _tokens.Clear();
                    return new TokenSyncResult(TokenSyncState.SignedOut, 0, "登录已失效，请重新登录。");
                }
                return new TokenSyncResult(TokenSyncState.Failed, 0, $"同步失败（{ZongchiHttp.Describe(response.StatusCode, body)}）");
            }
        }
        catch (Exception ex) when (ZongchiHttp.IsNetworkFailure(ex, cancellationToken))
        {
            return new TokenSyncResult(TokenSyncState.Offline, 0, "连不上总持，稍后自动重试。");
        }

        if (pending.Count > 0)
        {
            _settings.Set(SettingKeys.ZongchiSyncCursor, SqliteExtensions.FormatTime(pending.Max(p => p.UpdatedAt)));
        }
        _settings.Set(SettingKeys.ZongchiLastSyncAt, SqliteExtensions.FormatTime(_clock.GetUtcNow()));
        return new TokenSyncResult(TokenSyncState.Synced, rows.Count);
    }

    /// <summary>设备心跳（可选，尽力而为）：未登录不发请求，失败不报错。</summary>
    public async Task<bool> SendHeartbeatAsync(string appVersion, CancellationToken cancellationToken = default)
    {
        var credential = _tokens.Load();
        if (credential is null)
        {
            return false;
        }
        try
        {
            using var request = ZongchiHttp.Request(
                HttpMethod.Post,
                ZongchiEndpoint.Combine(credential.BaseUrl, "/api/ingest/heartbeat"),
                credential.Token,
                new HeartbeatRequest(appVersion));
            using var response = await _http.SendAsync(request, cancellationToken).ConfigureAwait(false);
            return response.IsSuccessStatusCode;
        }
        catch (Exception ex) when (ZongchiHttp.IsNetworkFailure(ex, cancellationToken))
        {
            return false;
        }
    }

    /// <summary>
    /// 把本地行转成上报行：source 中 agy 归为 gemini；project 只留短名；session_id 只取文件名。
    /// 来源不认识的行跳过。
    /// </summary>
    internal static DailyIngestRow? ToIngestRow(DailyTokenUsage usage)
    {
        var source = usage.Source.Trim().ToLowerInvariant() switch
        {
            "claude" => "claude",
            "agy" or "gemini" => "gemini",
            _ => null,
        };
        if (source is null)
        {
            return null;
        }
        return new DailyIngestRow(
            usage.Day,
            ProjectShortName(usage.Project),
            usage.Model,
            source,
            SessionIdFromFile(usage.SessionFile),
            usage.TokensIn,
            usage.TokensOut,
            usage.TokensCacheRead,
            usage.TokensCacheWrite,
            usage.Requests);
    }

    /// <summary>项目短名：路径只取最后一级目录名，空白记为 unknown。</summary>
    internal static string ProjectShortName(string? project)
    {
        var text = (project ?? "").Trim().TrimEnd('\\', '/');
        var cut = text.LastIndexOfAny(['\\', '/']);
        if (cut >= 0)
        {
            text = text[(cut + 1)..];
        }
        if (text.EndsWith(':'))
        {
            text = "";
        }
        return string.IsNullOrWhiteSpace(text) ? "unknown" : text;
    }

    /// <summary>会话 id：只取会话文件名（不含扩展名），不含任何目录。</summary>
    internal static string SessionIdFromFile(string sessionFile)
    {
        var name = sessionFile.Replace('/', '\\');
        var cut = name.LastIndexOf('\\');
        name = cut >= 0 ? name[(cut + 1)..] : name;
        var dot = name.LastIndexOf('.');
        return dot > 0 ? name[..dot] : name;
    }

    private static DateTimeOffset? ParseTime(string? value) =>
        DateTimeOffset.TryParse(value, CultureInfo.InvariantCulture, DateTimeStyles.RoundtripKind, out var parsed) ? parsed : null;
}
