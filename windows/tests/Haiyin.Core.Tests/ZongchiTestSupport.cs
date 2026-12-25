using System.Net;
using System.Text;
using Haiyin.Core.Auth;

namespace Haiyin.Core.Tests;

/// <summary>记录收到的请求，按脚本回应；不碰真实网络。</summary>
internal sealed class FakeHttpHandler(Func<HttpRequestMessage, HttpResponseMessage> respond) : HttpMessageHandler
{
    public List<RecordedRequest> Requests { get; } = [];

    public static FakeHttpHandler Json(HttpStatusCode status, string json) =>
        new(_ => Reply(status, json));

    public static FakeHttpHandler Offline() =>
        new(_ => throw new HttpRequestException("网络不可达"));

    public static HttpResponseMessage Reply(HttpStatusCode status, string json) =>
        new(status) { Content = new StringContent(json, Encoding.UTF8, "application/json") };

    protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
    {
        var body = request.Content is null ? null : await request.Content.ReadAsStringAsync(cancellationToken);
        Requests.Add(new RecordedRequest(request.Method, request.RequestUri!, request.Headers.Authorization?.ToString(), body));
        return respond(request);
    }
}

internal sealed record RecordedRequest(HttpMethod Method, Uri Url, string? Authorization, string? Body);

internal sealed class InMemoryTokenStore : ITokenStore
{
    public ZongchiCredential? Current { get; set; }

    public int Saves { get; private set; }

    public ZongchiCredential? Load() => Current;

    public void Save(ZongchiCredential credential)
    {
        Current = credential;
        Saves++;
    }

    public void Clear() => Current = null;

    public static InMemoryTokenStore SignedIn(string baseUrl = "https://app.quotlet.com") => new()
    {
        Current = new ZongchiCredential { Token = "tok-secret-123", BaseUrl = baseUrl, UserId = "u1", Email = "user@example.com", Name = "测试" },
    };
}

internal static class TestDevice
{
    public const string MachineId = "haiyin:0123456789abcdef0123456789abcdef";
    public const string Name = "海印 · TEST-PC";
}
