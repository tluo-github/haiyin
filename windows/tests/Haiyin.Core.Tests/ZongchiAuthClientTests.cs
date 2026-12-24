using System.Net;
using System.Text.Json;
using Haiyin.Core.Auth;

namespace Haiyin.Core.Tests;

public class ZongchiAuthClientTests
{
    private static ZongchiAuthClient Client(FakeHttpHandler handler, ITokenStore tokens) =>
        new(new HttpClient(handler), tokens, TestDevice.Name, TestDevice.MachineId);

    [Theory]
    [InlineData("0123456789abcdef0123456789abcdef")]
    [InlineData("quotlet:0123456789abcdef")]
    [InlineData("haiyin:bad id")]
    public void RejectsMachineIdWithoutHaiyinPrefix(string machineId)
    {
        Assert.Throws<ArgumentException>(() =>
            new ZongchiAuthClient(new HttpClient(), new InMemoryTokenStore(), TestDevice.Name, machineId));
    }

    [Fact]
    public async Task ExchangePostsPkceAndDeviceThenStoresCredential()
    {
        var handler = FakeHttpHandler.Json(HttpStatusCode.OK,
            """{"token":"device-token","user":{"id":"u1","email":"a@example.com","name":"阿海"}}""");
        var tokens = new InMemoryTokenStore();

        var credential = await Client(handler, tokens).ExchangeCodeAsync("https://app.quotlet.com/", "code-1", "verifier-1");

        var request = Assert.Single(handler.Requests);
        Assert.Equal(HttpMethod.Post, request.Method);
        Assert.Equal("https://app.quotlet.com/api/auth/exchange", request.Url.ToString());
        Assert.Null(request.Authorization);
        using var body = JsonDocument.Parse(request.Body!);
        var root = body.RootElement;
        Assert.Equal("code-1", root.GetProperty("code").GetString());
        Assert.Equal("verifier-1", root.GetProperty("code_verifier").GetString());
        Assert.Equal("zh", root.GetProperty("lang").GetString());
        Assert.Equal(TestDevice.Name, root.GetProperty("device").GetProperty("name").GetString());
        Assert.Equal(TestDevice.MachineId, root.GetProperty("device").GetProperty("machine_id").GetString());

        Assert.Equal("device-token", credential.Token);
        Assert.Equal("https://app.quotlet.com", credential.BaseUrl);
        Assert.Equal("阿海", credential.Name);
        Assert.Equal(credential, tokens.Current);
    }

    [Fact]
    public async Task ExchangeFailureThrowsAndStoresNothing()
    {
        var handler = FakeHttpHandler.Json(HttpStatusCode.BadRequest, """{"error":"invalid_code"}""");
        var tokens = new InMemoryTokenStore();

        var ex = await Assert.ThrowsAsync<ZongchiException>(() =>
            Client(handler, tokens).ExchangeCodeAsync("https://app.quotlet.com", "c", "v"));

        Assert.Equal(HttpStatusCode.BadRequest, ex.StatusCode);
        Assert.Contains("invalid_code", ex.Message, StringComparison.Ordinal);
        Assert.Null(tokens.Current);
    }

    [Fact]
    public async Task ExchangeWithoutTokenThrows()
    {
        var handler = FakeHttpHandler.Json(HttpStatusCode.OK, """{"user":{"id":"u1"}}""");
        var tokens = new InMemoryTokenStore();

        await Assert.ThrowsAsync<ZongchiException>(() =>
            Client(handler, tokens).ExchangeCodeAsync("https://app.quotlet.com", "c", "v"));
        Assert.Null(tokens.Current);
    }

    [Fact]
    public async Task ExchangeRejectsInsecureBaseUrlWithoutRequest()
    {
        var handler = FakeHttpHandler.Json(HttpStatusCode.OK, "{}");

        await Assert.ThrowsAsync<ArgumentException>(() =>
            Client(handler, new InMemoryTokenStore()).ExchangeCodeAsync("http://evil.example.com", "c", "v"));
        Assert.Empty(handler.Requests);
    }

    [Fact]
    public async Task GetMeWithoutCredentialSendsNothing()
    {
        var handler = FakeHttpHandler.Json(HttpStatusCode.OK, "{}");

        var status = await Client(handler, new InMemoryTokenStore()).GetMeAsync();

        Assert.Equal(ZongchiAccountState.NotSignedIn, status.State);
        Assert.Empty(handler.Requests);
    }

    [Fact]
    public async Task GetMeOkUsesBearerAndCredentialBaseUrlAndRefreshesProfile()
    {
        var handler = FakeHttpHandler.Json(HttpStatusCode.OK,
            """{"user":{"id":"u1","email":"user@example.com","name":"新昵称"},"device":{"id":"d1"}}""");
        var tokens = InMemoryTokenStore.SignedIn("http://127.0.0.1:8787");

        var status = await Client(handler, tokens).GetMeAsync();

        var request = Assert.Single(handler.Requests);
        Assert.Equal("http://127.0.0.1:8787/api/me", request.Url.ToString());
        Assert.Equal("Bearer tok-secret-123", request.Authorization);
        Assert.Equal(ZongchiAccountState.SignedIn, status.State);
        Assert.Equal("新昵称", status.Credential!.Name);
        Assert.Equal("新昵称", tokens.Current!.Name);
    }

    [Fact]
    public async Task GetMe401ClearsCredential()
    {
        var tokens = InMemoryTokenStore.SignedIn();

        var status = await Client(FakeHttpHandler.Json(HttpStatusCode.Unauthorized, """{"error":"unauthorized"}"""), tokens).GetMeAsync();

        Assert.Equal(ZongchiAccountState.SignedOut, status.State);
        Assert.Null(tokens.Current);
    }

    [Fact]
    public async Task GetMe403AccountDisabledClearsCredential()
    {
        var tokens = InMemoryTokenStore.SignedIn();

        var status = await Client(FakeHttpHandler.Json(HttpStatusCode.Forbidden, """{"error":"account_disabled"}"""), tokens).GetMeAsync();

        Assert.Equal(ZongchiAccountState.AccountDisabled, status.State);
        Assert.Null(tokens.Current);
    }

    [Theory]
    [InlineData(HttpStatusCode.Forbidden, """{"error":"forbidden"}""")]
    [InlineData(HttpStatusCode.InternalServerError, "oops")]
    [InlineData(HttpStatusCode.BadGateway, "")]
    public async Task GetMeOtherErrorsKeepCredential(HttpStatusCode code, string body)
    {
        var tokens = InMemoryTokenStore.SignedIn();

        var status = await Client(FakeHttpHandler.Json(code, body), tokens).GetMeAsync();

        Assert.Equal(ZongchiAccountState.Error, status.State);
        Assert.NotNull(tokens.Current);
    }

    [Fact]
    public async Task GetMeOfflineKeepsCredential()
    {
        var tokens = InMemoryTokenStore.SignedIn();

        var status = await Client(FakeHttpHandler.Offline(), tokens).GetMeAsync();

        Assert.Equal(ZongchiAccountState.Offline, status.State);
        Assert.Equal(tokens.Current, status.Credential);
        Assert.NotNull(tokens.Current);
    }

    [Fact]
    public async Task LogoutRevokesWithBearerAndClears()
    {
        var handler = FakeHttpHandler.Json(HttpStatusCode.OK, """{"ok":true}""");
        var tokens = InMemoryTokenStore.SignedIn();

        await Client(handler, tokens).LogoutAsync();

        var request = Assert.Single(handler.Requests);
        Assert.Equal(HttpMethod.Post, request.Method);
        Assert.Equal("https://app.quotlet.com/api/auth/logout", request.Url.ToString());
        Assert.Equal("Bearer tok-secret-123", request.Authorization);
        Assert.Null(tokens.Current);
    }

    [Fact]
    public async Task LogoutClearsEvenWhenOfflineOrServerErrors()
    {
        var offline = InMemoryTokenStore.SignedIn();
        await Client(FakeHttpHandler.Offline(), offline).LogoutAsync();
        Assert.Null(offline.Current);

        var failing = InMemoryTokenStore.SignedIn();
        await Client(FakeHttpHandler.Json(HttpStatusCode.InternalServerError, ""), failing).LogoutAsync();
        Assert.Null(failing.Current);
    }

    [Fact]
    public async Task LogoutWithoutCredentialSendsNothing()
    {
        var handler = FakeHttpHandler.Json(HttpStatusCode.OK, "{}");

        await Client(handler, new InMemoryTokenStore()).LogoutAsync();

        Assert.Empty(handler.Requests);
    }
}
