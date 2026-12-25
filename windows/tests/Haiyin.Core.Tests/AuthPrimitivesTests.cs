using System.Text;
using System.Web;
using Haiyin.Core.Auth;

namespace Haiyin.Core.Tests;

public class PkceHelperTests
{
    [Fact]
    public void ChallengeMatchesRfc7636AppendixBVector()
    {
        Assert.Equal(
            "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM",
            PkceHelper.ComputeCodeChallenge("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"));
    }

    [Fact]
    public void VerifierAndChallengeAre43CharBase64Url()
    {
        var verifier = PkceHelper.CreateCodeVerifier();
        var challenge = PkceHelper.ComputeCodeChallenge(verifier);

        Assert.Equal(43, verifier.Length);
        Assert.Equal(43, challenge.Length);
        Assert.Matches("^[A-Za-z0-9_-]{43}$", verifier);
        Assert.Matches("^[A-Za-z0-9_-]{43}$", challenge);
        Assert.NotEqual(verifier, PkceHelper.CreateCodeVerifier());
    }

    [Fact]
    public void StateIsValidAndRandom()
    {
        var state = PkceHelper.CreateState();

        Assert.True(PkceHelper.IsValidState(state));
        Assert.NotEqual(state, PkceHelper.CreateState());
    }

    [Theory]
    [InlineData("abcdefgh", true)]
    [InlineData("a_b-c_d-e", true)]
    [InlineData("short", false)]
    [InlineData("abc$defgh", false)]
    [InlineData("状态状态状态状态", false)]
    [InlineData(null, false)]
    public void IsValidStateFollowsServerRule(string? state, bool valid)
    {
        Assert.Equal(valid, PkceHelper.IsValidState(state));
    }

    [Fact]
    public void IsValidStateRejectsOver128Chars()
    {
        Assert.True(PkceHelper.IsValidState(new string('a', 128)));
        Assert.False(PkceHelper.IsValidState(new string('a', 129)));
    }

    [Fact]
    public void BuildLoginUrlCarriesAllParameters()
    {
        var url = PkceHelper.BuildLoginUrl("https://app.quotlet.com/", "state_123-abc", "challenge-xyz", new Uri("http://127.0.0.1:51234/callback"));

        Assert.Equal("https", url.Scheme);
        Assert.Equal("app.quotlet.com", url.Host);
        Assert.Equal("/login", url.AbsolutePath);
        var query = HttpUtility.ParseQueryString(url.Query);
        Assert.Equal("windows", query["client"]);
        Assert.Equal("state_123-abc", query["state"]);
        Assert.Equal("challenge-xyz", query["code_challenge"]);
        Assert.Equal("http://127.0.0.1:51234/callback", query["redirect_uri"]);
        Assert.Equal("zh", query["lang"]);
    }

    [Fact]
    public void BuildLoginUrlRejectsInvalidState()
    {
        Assert.Throws<ArgumentException>(() =>
            PkceHelper.BuildLoginUrl("https://app.quotlet.com", "bad", "c", new Uri("http://127.0.0.1:1/callback")));
    }
}

public class ZongchiEndpointTests
{
    [Theory]
    [InlineData(null, "https://app.quotlet.com")]
    [InlineData("  ", "https://app.quotlet.com")]
    [InlineData("https://app.quotlet.com/", "https://app.quotlet.com")]
    [InlineData(" https://zongchi.example.com/base/ ", "https://zongchi.example.com/base")]
    [InlineData("http://127.0.0.1:8787", "http://127.0.0.1:8787")]
    [InlineData("http://localhost:8787/", "http://localhost:8787")]
    public void AcceptsHttpsAndLoopbackHttp(string? input, string expected)
    {
        Assert.True(ZongchiEndpoint.TryNormalize(input, out var baseUrl, out var error));
        Assert.Equal(expected, baseUrl);
        Assert.Null(error);
    }

    [Theory]
    [InlineData("http://app.quotlet.com")]
    [InlineData("ftp://app.quotlet.com")]
    [InlineData("app.quotlet.com")]
    [InlineData("https://app.quotlet.com/?x=1")]
    [InlineData("https://user:pw@app.quotlet.com")]
    public void RejectsInsecureOrMalformed(string input)
    {
        Assert.False(ZongchiEndpoint.TryNormalize(input, out var baseUrl, out var error));
        Assert.Null(baseUrl);
        Assert.False(string.IsNullOrWhiteSpace(error));
    }

    [Fact]
    public void CombineJoinsWithSingleSlash()
    {
        Assert.Equal("https://a.com/api/me", ZongchiEndpoint.Combine("https://a.com/", "/api/me").ToString());
        Assert.Equal("https://a.com/base/api/me", ZongchiEndpoint.Combine("https://a.com/base", "api/me").ToString());
    }
}

public class MachineIdentityTests
{
    [Fact]
    public void ComputeIsPrefixedHashOfGuid()
    {
        var id = MachineIdentity.Compute("3f2504e0-4f89-11d3-9a0c-0305e82c3301", () => throw new InvalidOperationException());

        Assert.StartsWith("haiyin:", id, StringComparison.Ordinal);
        Assert.Matches("^haiyin:[0-9a-f]{32}$", id);
        Assert.True(MachineIdentity.IsValid(id));
        Assert.DoesNotContain("3f2504e0", id, StringComparison.Ordinal);
    }

    [Fact]
    public void ComputeIsDeterministicAndTrimmed()
    {
        Assert.Equal(
            MachineIdentity.Compute("guid-a", () => "x"),
            MachineIdentity.Compute("  guid-a ", () => "y"));
        Assert.NotEqual(
            MachineIdentity.Compute("guid-a", () => "x"),
            MachineIdentity.Compute("guid-b", () => "x"));
    }

    [Theory]
    [InlineData(null)]
    [InlineData("")]
    [InlineData("   ")]
    public void ComputeFallsBackWhenGuidMissing(string? machineGuid)
    {
        var id = MachineIdentity.Compute(machineGuid, () => "fallback-seed");

        Assert.Equal(MachineIdentity.Compute("fallback-seed", () => "unused"), id);
        Assert.True(MachineIdentity.IsValid(id));
    }

    [Fact]
    public void FallbackSeedIsPersistedAndStable()
    {
        using var dir = new TempDir();
        var file = Path.Combine(dir.Path, "sub", "machine-id");

        var first = MachineIdentity.LoadOrCreateFallbackSeed(file);
        var second = MachineIdentity.LoadOrCreateFallbackSeed(file);

        Assert.True(Guid.TryParse(first, out _));
        Assert.Equal(first, second);
    }

    [Fact]
    public void CorruptFallbackSeedIsRewritten()
    {
        using var dir = new TempDir();
        var file = Path.Combine(dir.Path, "machine-id");
        File.WriteAllText(file, "not-a-guid");

        var seed = MachineIdentity.LoadOrCreateFallbackSeed(file);

        Assert.True(Guid.TryParse(seed, out _));
        Assert.Equal(seed, File.ReadAllText(file));
    }

    [Fact]
    public void ForThisMachineIsValidAndStable()
    {
        using var dir = new TempDir();
        var paths = new HaiyinPaths(dir.Path);

        var id = MachineIdentity.ForThisMachine(paths);

        Assert.True(MachineIdentity.IsValid(id));
        Assert.StartsWith(MachineIdentity.Prefix, id, StringComparison.Ordinal);
        Assert.Equal(id, MachineIdentity.ForThisMachine(paths));
    }

    [Theory]
    [InlineData("haiyin:abcdef12", true)]
    [InlineData("haiyin:ab", true)]
    [InlineData("haiyin", false)]
    [InlineData("haiyin:abc def", false)]
    [InlineData(null, false)]
    public void IsValidFollowsServerRule(string? id, bool valid)
    {
        Assert.Equal(valid, MachineIdentity.IsValid(id));
    }

    [Fact]
    public void DeviceNameUsesMachineName()
    {
        Assert.Equal("海印 · DESKTOP-1", MachineIdentity.DeviceName("DESKTOP-1"));
        Assert.Equal("海印 · Windows", MachineIdentity.DeviceName(" "));
    }
}

public class DpapiTokenStoreTests
{
    private static ZongchiCredential Sample() => new()
    {
        Token = "tok-very-secret-9f8e7d",
        BaseUrl = "https://app.quotlet.com",
        UserId = "u-1",
        Email = "someone@example.com",
        Name = "测试用户",
        SignedInAt = new DateTimeOffset(2026, 12, 24, 8, 0, 0, TimeSpan.Zero),
    };

    [Fact]
    public void LoadReturnsNullWhenMissing()
    {
        using var dir = new TempDir();

        Assert.Null(new DpapiTokenStore(new HaiyinPaths(dir.Path)).Load());
    }

    [Fact]
    public void SaveThenLoadRoundTrips()
    {
        using var dir = new TempDir();
        var store = new DpapiTokenStore(new HaiyinPaths(dir.Path));

        store.Save(Sample());

        Assert.Equal(Path.Combine(dir.Path, "auth.dat"), store.FilePath);
        Assert.Equal(Sample(), store.Load());
        Assert.Equal(Sample(), new DpapiTokenStore(store.FilePath).Load());
    }

    [Fact]
    public void FileContainsNoPlaintextTokenOrEmail()
    {
        using var dir = new TempDir();
        var store = new DpapiTokenStore(new HaiyinPaths(dir.Path));

        store.Save(Sample());
        var bytes = File.ReadAllBytes(store.FilePath);

        foreach (var secret in new[] { "tok-very-secret-9f8e7d", "someone@example.com" })
        {
            Assert.Equal(-1, bytes.AsSpan().IndexOf(Encoding.UTF8.GetBytes(secret)));
            Assert.Equal(-1, bytes.AsSpan().IndexOf(Encoding.Unicode.GetBytes(secret)));
        }
        Assert.False(File.Exists(store.FilePath + ".tmp"));
    }

    [Fact]
    public void ClearDeletesFileAndIsIdempotent()
    {
        using var dir = new TempDir();
        var store = new DpapiTokenStore(new HaiyinPaths(dir.Path));
        store.Save(Sample());

        store.Clear();
        store.Clear();

        Assert.False(File.Exists(store.FilePath));
        Assert.Null(store.Load());
    }

    [Fact]
    public void CorruptFileLoadsAsSignedOut()
    {
        using var dir = new TempDir();
        var store = new DpapiTokenStore(new HaiyinPaths(dir.Path));
        File.WriteAllBytes(store.FilePath, [1, 2, 3, 4]);

        Assert.Null(store.Load());
    }

    [Fact]
    public void ToStringNeverRevealsToken()
    {
        var text = Sample().ToString();

        Assert.DoesNotContain("tok-very-secret", text, StringComparison.Ordinal);
        Assert.Contains("***", text, StringComparison.Ordinal);
    }

    [Fact]
    public void DisplayNamePrefersNameThenEmail()
    {
        Assert.Equal("测试用户", Sample().DisplayName);
        Assert.Equal("someone@example.com", (Sample() with { Name = null }).DisplayName);
        Assert.Equal("已登录", (Sample() with { Name = " ", Email = null }).DisplayName);
    }
}
