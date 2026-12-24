using System.Net;
using System.Net.Http.Headers;
using System.Net.Http.Json;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Haiyin.Core.Auth;

/// <summary>总持接口出错（HTTP 非 2xx 或返回内容不对）。消息可直接展示给用户，绝不含令牌。</summary>
public sealed class ZongchiException : Exception
{
    public ZongchiException()
    {
    }

    public ZongchiException(string message)
        : base(message)
    {
    }

    public ZongchiException(string message, Exception innerException)
        : base(message, innerException)
    {
    }

    public ZongchiException(string message, HttpStatusCode statusCode)
        : base(message)
    {
        StatusCode = statusCode;
    }

    public HttpStatusCode? StatusCode { get; }
}

public sealed record ZongchiUser(string? Id, string? Email, string? Name);

internal sealed record ZongchiDevice(string Name, string MachineId);

internal sealed record ExchangeRequest(string Code, string CodeVerifier, string Lang, ZongchiDevice Device);

internal sealed record ExchangeResponse(string? Token, ZongchiUser? User);

internal sealed record MeResponse(ZongchiUser? User);

internal sealed record DailyIngestRequest(bool Full, IReadOnlyList<DailyIngestRow> Rows);

internal sealed record DailyIngestRow(
    string Day,
    string Project,
    string Model,
    string Source,
    string SessionId,
    long TokensIn,
    long TokensOut,
    long TokensCacheRead,
    long TokensCacheWrite,
    long Requests);

internal sealed record HeartbeatRequest(string AppVersion);

/// <summary>总持接口的公共 HTTP 细节：snake_case JSON、Bearer 头、错误信息提取。</summary>
internal static class ZongchiHttp
{
    public static readonly JsonSerializerOptions Json = new(JsonSerializerDefaults.Web)
    {
        PropertyNamingPolicy = JsonNamingPolicy.SnakeCaseLower,
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull,
    };

    public static HttpRequestMessage Request<T>(HttpMethod method, Uri url, string? token, T body)
    {
        var request = Request(method, url, token);
        request.Content = JsonContent.Create(body, options: Json);
        return request;
    }

    public static HttpRequestMessage Request(HttpMethod method, Uri url, string? token)
    {
        var request = new HttpRequestMessage(method, url);
        request.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        if (!string.IsNullOrEmpty(token))
        {
            request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
        }
        return request;
    }

    /// <summary>网络层失败（断网、DNS、超时）——这时要保留本地凭据。</summary>
    public static bool IsNetworkFailure(Exception ex, CancellationToken cancellationToken) =>
        ex is HttpRequestException || (ex is TaskCanceledException && !cancellationToken.IsCancellationRequested);

    /// <summary>读响应体（最多 4KB），用于判断 account_disabled 与拼错误信息。</summary>
    public static async Task<string> ReadBodyAsync(HttpResponseMessage response, CancellationToken cancellationToken)
    {
        var text = await response.Content.ReadAsStringAsync(cancellationToken).ConfigureAwait(false);
        return text.Length > 4096 ? text[..4096] : text;
    }

    public static bool IsAccountDisabled(HttpStatusCode status, string body) =>
        status == HttpStatusCode.Forbidden && body.Contains("account_disabled", StringComparison.OrdinalIgnoreCase);

    /// <summary>从 <c>{"error": "...", "message": "..."}</c> 里取可读信息。</summary>
    public static string Describe(HttpStatusCode status, string body)
    {
        string? detail = null;
        try
        {
            using var doc = JsonDocument.Parse(body);
            if (doc.RootElement.ValueKind == JsonValueKind.Object)
            {
                foreach (var name in new[] { "message", "error" })
                {
                    if (doc.RootElement.TryGetProperty(name, out var value) && value.ValueKind == JsonValueKind.String)
                    {
                        detail = value.GetString();
                        break;
                    }
                }
            }
        }
        catch (JsonException)
        {
        }
        return string.IsNullOrWhiteSpace(detail) ? $"HTTP {(int)status}" : $"HTTP {(int)status}：{detail}";
    }
}
