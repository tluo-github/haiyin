using System.Net;
using System.Net.Sockets;
using System.Text.Json;
using System.Web;
using Haiyin.Core.Auth;

namespace Haiyin.Core.Tests;

public class LoopbackAuthListenerTests
{
    private const string State = "expected_state-123";

    /// <summary>测试只连本机回环，显式不走代理。</summary>
    private static HttpClient Browser() => new(new HttpClientHandler { UseProxy = false, AllowAutoRedirect = false });

    [Fact]
    public void EvaluateAcceptsMatchingStateAndCode()
    {
        var outcome = LoopbackAuthListener.Evaluate($"/callback?code=abc%2B1&state={State}", State);

        Assert.Equal(200, outcome.Status);
        Assert.Equal("abc+1", outcome.Code);
        Assert.Contains("登录成功", outcome.Page, StringComparison.Ordinal);
        Assert.Contains("可关闭此标签页返回海印", outcome.Page, StringComparison.Ordinal);
    }

    [Theory]
    [InlineData("/callback?code=abc&state=wrong-state")]
    [InlineData("/callback?code=abc")]
    [InlineData("/callback?state=" + State)]
    [InlineData(null)]
    public void EvaluateRejectsBadCallbacksWithoutFailingTheWait(string? target)
    {
        var outcome = LoopbackAuthListener.Evaluate(target, State);

        Assert.Equal(400, outcome.Status);
        Assert.Null(outcome.Code);
        Assert.Null(outcome.Error);
    }

    [Fact]
    public void EvaluateReportsServerErrorOnlyWithMatchingState()
    {
        var outcome = LoopbackAuthListener.Evaluate($"/callback?error=access_denied&state={State}", State);
        Assert.Equal(400, outcome.Status);
        Assert.Contains("access_denied", outcome.Error, StringComparison.Ordinal);

        var forged = LoopbackAuthListener.Evaluate("/callback?error=access_denied&state=other-state", State);
        Assert.Null(forged.Error);
    }

    [Fact]
    public void EvaluateReturns404ForOtherPaths()
    {
        Assert.Equal(404, LoopbackAuthListener.Evaluate("/favicon.ico", State).Status);
    }

    [Fact]
    public void RedirectUriUsesLoopbackAndAssignedPort()
    {
        using var listener = LoopbackAuthListener.Start();

        Assert.True(listener.Port > 0);
        Assert.Equal($"http://127.0.0.1:{listener.Port}/callback", listener.RedirectUri.ToString());
    }

    [Fact]
    public async Task ReturnsCodeAfterIgnoringForgedAndIdleRequests()
    {
        using var listener = LoopbackAuthListener.Start();
        var wait = listener.WaitForCodeAsync(State, TimeSpan.FromSeconds(10));
        using var browser = Browser();

        // 浏览器常见的空闲预连接：只连不发，不能卡住后面的真回调。
        using var idle = new TcpClient();
        await idle.ConnectAsync(IPAddress.Loopback, listener.Port);

        using var favicon = await browser.GetAsync(new Uri($"http://127.0.0.1:{listener.Port}/favicon.ico"));
        Assert.Equal(HttpStatusCode.NotFound, favicon.StatusCode);
        using var forged = await browser.GetAsync(new Uri(listener.RedirectUri + "?code=evil&state=forged-state"));
        Assert.Equal(HttpStatusCode.BadRequest, forged.StatusCode);
        Assert.False(wait.IsCompleted);

        using var real = await browser.GetAsync(new Uri(listener.RedirectUri + $"?code=real-code&state={State}"));
        Assert.Equal(HttpStatusCode.OK, real.StatusCode);
        Assert.Contains("登录成功", await real.Content.ReadAsStringAsync(), StringComparison.Ordinal);
        Assert.Equal("text/html", real.Content.Headers.ContentType?.MediaType);

        Assert.Equal("real-code", await wait.WaitAsync(TimeSpan.FromSeconds(5)));
    }

    [Fact]
    public async Task ServerReportedErrorFailsTheWait()
    {
        using var listener = LoopbackAuthListener.Start();
        var wait = listener.WaitForCodeAsync(State, TimeSpan.FromSeconds(10));
        using var browser = Browser();

        using var response = await browser.GetAsync(new Uri(listener.RedirectUri + $"?error=access_denied&state={State}"));

        var ex = await Assert.ThrowsAsync<ZongchiException>(() => wait.WaitAsync(TimeSpan.FromSeconds(5)));
        Assert.Contains("access_denied", ex.Message, StringComparison.Ordinal);
    }

    [Fact]
    public async Task TimesOut()
    {
        using var listener = LoopbackAuthListener.Start();

        await Assert.ThrowsAsync<TimeoutException>(() => listener.WaitForCodeAsync(State, TimeSpan.FromMilliseconds(200)));
    }

    [Fact]
    public async Task CancellationIsNotReportedAsTimeout()
    {
        using var listener = LoopbackAuthListener.Start();
        using var cts = new CancellationTokenSource(TimeSpan.FromMilliseconds(200));

        await Assert.ThrowsAnyAsync<OperationCanceledException>(() =>
            listener.WaitForCodeAsync(State, TimeSpan.FromSeconds(30), cts.Token));
    }
}

public class ZongchiLoginFlowTests
{
    [Fact]
    public async Task FullLoginRoundTripWithPkceVerification()
    {
        string? challengeInUrl = null;
        var handler = new FakeHttpHandler(_ => FakeHttpHandler.Reply(HttpStatusCode.OK,
            """{"token":"device-token","user":{"id":"u1","email":"a@example.com","name":"阿海"}}"""));
        var tokens = new InMemoryTokenStore();
        var client = new ZongchiAuthClient(new HttpClient(handler), tokens, TestDevice.Name, TestDevice.MachineId);
        using var browser = new HttpClient(new HttpClientHandler { UseProxy = false });

        var flow = new ZongchiLoginFlow(client, url =>
        {
            // 模拟浏览器：用户登录后总持 302 回本机回调。
            var query = HttpUtility.ParseQueryString(url.Query);
            Assert.Equal("windows", query["client"]);
            challengeInUrl = query["code_challenge"];
            var callback = new Uri($"{query["redirect_uri"]}?code=one-time-code&state={query["state"]}");
            _ = Task.Run(async () => (await browser.GetAsync(callback)).Dispose());
            return true;
        });

        var credential = await flow.LoginAsync("https://app.quotlet.com", TimeSpan.FromSeconds(10));

        Assert.Equal("device-token", credential.Token);
        Assert.Equal(credential, tokens.Current);
        using var body = JsonDocument.Parse(handler.Requests.Single().Body!);
        Assert.Equal("one-time-code", body.RootElement.GetProperty("code").GetString());
        var verifier = body.RootElement.GetProperty("code_verifier").GetString()!;
        Assert.Equal(challengeInUrl, PkceHelper.ComputeCodeChallenge(verifier));
    }

    [Fact]
    public async Task FailsWhenBrowserCannotOpen()
    {
        var handler = FakeHttpHandler.Json(HttpStatusCode.OK, "{}");
        var client = new ZongchiAuthClient(new HttpClient(handler), new InMemoryTokenStore(), TestDevice.Name, TestDevice.MachineId);

        await Assert.ThrowsAsync<ZongchiException>(() =>
            new ZongchiLoginFlow(client, _ => false).LoginAsync("https://app.quotlet.com", TimeSpan.FromSeconds(5)));
        Assert.Empty(handler.Requests);
    }
}
