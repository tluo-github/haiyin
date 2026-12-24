using System.Net;
using System.Text.Json;
using Haiyin.Core.Storage;
using Haiyin.Core.Sync;

namespace Haiyin.Core.Tests;

public class ZongchiTokenSyncClientTests
{
    private static readonly DateTimeOffset T0 = new(2026, 12, 24, 8, 0, 0, TimeSpan.Zero);

    private sealed class Fixture : IDisposable
    {
        private readonly TestDb _db = new();

        public Fixture(FakeHttpHandler handler, InMemoryTokenStore tokens, int batchSize = ZongchiTokenSyncClient.MaxRowsPerRequest)
        {
            Handler = handler;
            Tokens = tokens;
            Clock = new FakeClock(T0);
            Usage = new DailyTokenStore(_db.Db, Clock);
            Settings = new SettingsStore(_db.Db);
            Client = new ZongchiTokenSyncClient(new HttpClient(handler), tokens, Usage, Settings, Clock) { BatchSize = batchSize };
        }

        public FakeHttpHandler Handler { get; }
        public InMemoryTokenStore Tokens { get; }
        public FakeClock Clock { get; }
        public DailyTokenStore Usage { get; }
        public SettingsStore Settings { get; }
        public ZongchiTokenSyncClient Client { get; }

        public void Add(string file, string source = "claude", string project = @"D:\Code\haiyin", string model = "claude-opus-5-5", long tokensIn = 100)
        {
            Clock.Advance(TimeSpan.FromSeconds(1));
            Usage.Upsert(new DailyTokenUsage
            {
                SessionFile = file,
                Day = "2026-12-24",
                Project = project,
                Model = model,
                Source = source,
                TokensIn = tokensIn,
                TokensOut = 20,
                TokensCacheRead = 300,
                TokensCacheWrite = 4,
                Requests = 5,
            });
        }

        public void Dispose() => _db.Dispose();
    }

    private static FakeHttpHandler Ok() => FakeHttpHandler.Json(HttpStatusCode.OK, """{"ok":true,"count":1}""");

    private static JsonElement[] Rows(RecordedRequest request)
    {
        using var doc = JsonDocument.Parse(request.Body!);
        Assert.False(doc.RootElement.GetProperty("full").GetBoolean());
        return doc.RootElement.GetProperty("rows").EnumerateArray().Select(e => e.Clone()).ToArray();
    }

    [Fact]
    public async Task NotSignedInSendsNothing()
    {
        using var f = new Fixture(Ok(), new InMemoryTokenStore());
        f.Add(@"C:\Users\x\.claude\projects\p\aaa.jsonl");

        var result = await f.Client.SyncDailyTokensAsync();

        Assert.Equal(TokenSyncState.NotSignedIn, result.State);
        Assert.Empty(f.Handler.Requests);
        Assert.Null(f.Client.LastSyncedAt);
    }

    [Fact]
    public async Task UploadsMappedRowsWithoutLocalPaths()
    {
        using var f = new Fixture(Ok(), InMemoryTokenStore.SignedIn());
        f.Add(@"C:\Users\someone\.claude\projects\D--Code-haiyin\f179b46d-7866-486c-9cb7-aa27f476350e.jsonl");
        f.Add(@"C:\Users\someone\.gemini\tmp\abc\chat-42.json", source: "agy", project: @"D:\Code\zhiliang\", model: "gemini-4");

        var result = await f.Client.SyncDailyTokensAsync();

        Assert.Equal(TokenSyncState.Synced, result.State);
        Assert.Equal(2, result.Count);
        var request = Assert.Single(f.Handler.Requests);
        Assert.Equal(HttpMethod.Put, request.Method);
        Assert.Equal("https://app.quotlet.com/api/ingest/daily", request.Url.ToString());
        Assert.Equal("Bearer tok-secret-123", request.Authorization);
        Assert.DoesNotContain("someone", request.Body!, StringComparison.Ordinal);
        Assert.DoesNotContain(@"\\", request.Body!, StringComparison.Ordinal);
        Assert.DoesNotContain("D:", request.Body!, StringComparison.Ordinal);

        var rows = Rows(request);
        Assert.Equal("haiyin", rows[0].GetProperty("project").GetString());
        Assert.Equal("claude", rows[0].GetProperty("source").GetString());
        Assert.Equal("f179b46d-7866-486c-9cb7-aa27f476350e", rows[0].GetProperty("session_id").GetString());
        Assert.Equal("2026-12-24", rows[0].GetProperty("day").GetString());
        Assert.Equal(100, rows[0].GetProperty("tokens_in").GetInt64());
        Assert.Equal(20, rows[0].GetProperty("tokens_out").GetInt64());
        Assert.Equal(300, rows[0].GetProperty("tokens_cache_read").GetInt64());
        Assert.Equal(4, rows[0].GetProperty("tokens_cache_write").GetInt64());
        Assert.Equal(5, rows[0].GetProperty("requests").GetInt64());
        Assert.Equal("zhiliang", rows[1].GetProperty("project").GetString());
        Assert.Equal("gemini", rows[1].GetProperty("source").GetString());
        Assert.Equal("chat-42", rows[1].GetProperty("session_id").GetString());
        Assert.Equal(T0.AddSeconds(2), f.Client.LastSyncedAt);
    }

    [Fact]
    public async Task SecondSyncIsIncremental()
    {
        using var f = new Fixture(Ok(), InMemoryTokenStore.SignedIn());
        f.Add(@"C:\s\a.jsonl");
        await f.Client.SyncDailyTokensAsync();

        var nothing = await f.Client.SyncDailyTokensAsync();
        Assert.Equal(TokenSyncState.Synced, nothing.State);
        Assert.Equal(0, nothing.Count);
        Assert.Single(f.Handler.Requests);

        f.Add(@"C:\s\b.jsonl");
        f.Add(@"C:\s\a.jsonl", tokensIn: 999);
        var next = await f.Client.SyncDailyTokensAsync();

        Assert.Equal(2, next.Count);
        var rows = Rows(f.Handler.Requests[^1]);
        Assert.Equal(["b", "a"], rows.Select(r => r.GetProperty("session_id").GetString()));
        Assert.Equal(999, rows[1].GetProperty("tokens_in").GetInt64());
    }

    [Fact]
    public async Task SplitsIntoBatches()
    {
        using var f = new Fixture(Ok(), InMemoryTokenStore.SignedIn(), batchSize: 2);
        for (var i = 0; i < 5; i++)
        {
            f.Add($@"C:\s\{i}.jsonl");
        }

        var result = await f.Client.SyncDailyTokensAsync();

        Assert.Equal(5, result.Count);
        Assert.Equal([2, 2, 1], f.Handler.Requests.Select(r => Rows(r).Length));
        Assert.Equal(3000, ZongchiTokenSyncClient.MaxRowsPerRequest);
    }

    [Fact]
    public async Task ServerErrorKeepsCursorSoNextSyncResends()
    {
        var fail = true;
        var handler = new FakeHttpHandler(_ => fail
            ? FakeHttpHandler.Reply(HttpStatusCode.InternalServerError, """{"error":"db_down"}""")
            : FakeHttpHandler.Reply(HttpStatusCode.OK, """{"ok":true}"""));
        using var f = new Fixture(handler, InMemoryTokenStore.SignedIn());
        f.Add(@"C:\s\a.jsonl");

        var failed = await f.Client.SyncDailyTokensAsync();
        Assert.Equal(TokenSyncState.Failed, failed.State);
        Assert.Contains("db_down", failed.Message, StringComparison.Ordinal);
        Assert.NotNull(f.Tokens.Current);
        Assert.Null(f.Client.LastSyncedAt);

        fail = false;
        var retried = await f.Client.SyncDailyTokensAsync();
        Assert.Equal(1, retried.Count);
        Assert.Equal(2, f.Handler.Requests.Count);
    }

    [Fact]
    public async Task UnauthorizedClearsCredential()
    {
        using var f = new Fixture(FakeHttpHandler.Json(HttpStatusCode.Unauthorized, "{}"), InMemoryTokenStore.SignedIn());
        f.Add(@"C:\s\a.jsonl");

        var result = await f.Client.SyncDailyTokensAsync();

        Assert.Equal(TokenSyncState.SignedOut, result.State);
        Assert.Null(f.Tokens.Current);
    }

    [Fact]
    public async Task OfflineKeepsCredentialAndCursor()
    {
        using var f = new Fixture(FakeHttpHandler.Offline(), InMemoryTokenStore.SignedIn());
        f.Add(@"C:\s\a.jsonl");

        var result = await f.Client.SyncDailyTokensAsync();

        Assert.Equal(TokenSyncState.Offline, result.State);
        Assert.NotNull(f.Tokens.Current);
        Assert.Null(f.Settings.Get(SettingKeys.ZongchiSyncCursor));
    }

    [Fact]
    public async Task UnknownSourceRowsAreSkipped()
    {
        using var f = new Fixture(Ok(), InMemoryTokenStore.SignedIn());
        f.Add(@"C:\s\a.jsonl", source: "codex");
        f.Add(@"C:\s\b.jsonl");

        var result = await f.Client.SyncDailyTokensAsync();

        Assert.Equal(1, result.Count);
        Assert.Equal("b", Rows(f.Handler.Requests.Single()).Single().GetProperty("session_id").GetString());
    }

    [Fact]
    public async Task HeartbeatOnlyWhenSignedIn()
    {
        using var anonymous = new Fixture(Ok(), new InMemoryTokenStore());
        Assert.False(await anonymous.Client.SendHeartbeatAsync("0.1.0"));
        Assert.Empty(anonymous.Handler.Requests);

        using var signedIn = new Fixture(Ok(), InMemoryTokenStore.SignedIn());
        Assert.True(await signedIn.Client.SendHeartbeatAsync("0.1.0"));
        var request = Assert.Single(signedIn.Handler.Requests);
        Assert.Equal("https://app.quotlet.com/api/ingest/heartbeat", request.Url.ToString());
        Assert.Equal("""{"app_version":"0.1.0"}""", request.Body);

        using var offline = new Fixture(FakeHttpHandler.Offline(), InMemoryTokenStore.SignedIn());
        Assert.False(await offline.Client.SendHeartbeatAsync("0.1.0"));
    }

    [Theory]
    [InlineData(@"D:\Code\haiyin", "haiyin")]
    [InlineData(@"D:\Code\haiyin\", "haiyin")]
    [InlineData("/home/a/proj/", "proj")]
    [InlineData("haiyin", "haiyin")]
    [InlineData(@"C:\", "unknown")]
    [InlineData("", "unknown")]
    [InlineData(null, "unknown")]
    public void ProjectShortNameKeepsOnlyLastSegment(string? project, string expected)
    {
        Assert.Equal(expected, ZongchiTokenSyncClient.ProjectShortName(project));
    }

    [Theory]
    [InlineData(@"C:\Users\x\.claude\projects\p\abc-123.jsonl", "abc-123")]
    [InlineData("/tmp/x/chat.json", "chat")]
    [InlineData("plain", "plain")]
    public void SessionIdIsBareFileName(string file, string expected)
    {
        Assert.Equal(expected, ZongchiTokenSyncClient.SessionIdFromFile(file));
    }
}
