using System.Net;
using System.Security.Cryptography;
using System.Text;
using Haiyin.Core.Updates;

namespace Haiyin.Core.Tests;

/// <summary>W13：检查更新与 SHA-256 强制校验（假 HTTP，不真实联网）。</summary>
public class W13Tests
{
    private sealed class FakeHandler : HttpMessageHandler
    {
        public Dictionary<string, Func<HttpResponseMessage>> Routes { get; } = new(StringComparer.Ordinal);
        public List<string> Requested { get; } = [];

        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            cancellationToken.ThrowIfCancellationRequested();
            var url = request.RequestUri!.ToString();
            Requested.Add(url);
            return Task.FromResult(Routes.TryGetValue(url, out var make) ? make() : new HttpResponseMessage(HttpStatusCode.NotFound));
        }
    }

    private static HttpResponseMessage Redirect(string to) => new(HttpStatusCode.Found) { Headers = { Location = new Uri(to) } };

    private static HttpResponseMessage Ok(byte[] body) => new(HttpStatusCode.OK) { Content = new ByteArrayContent(body) };

    private static string Sha(byte[] data) => Convert.ToHexString(SHA256.HashData(data)).ToLowerInvariant();

    private const string Repo = "https://github.com/tluo-github/haiyin";

    private static (FakeHandler Handler, byte[] Setup) Release(string tag, string setupName, Func<byte[], string>? shaOf = null)
    {
        var setup = Encoding.UTF8.GetBytes("pretend installer " + tag);
        var h = new FakeHandler();
        h.Routes[$"{Repo}/releases/latest"] = () => Redirect($"{Repo}/releases/tag/{tag}");
        var sums = $"{(shaOf ?? Sha)(setup)}  {setupName}\n{new string('a', 64)}  haiyin-mac.dmg\n";
        h.Routes[$"{Repo}/releases/download/{tag}/SHA256SUMS.txt"] = () => Redirect("https://objects.example/sums");
        h.Routes["https://objects.example/sums"] = () => Ok(Encoding.UTF8.GetBytes(sums));
        h.Routes[$"{Repo}/releases/download/{tag}/{setupName}"] = () => Redirect("https://objects.example/setup");
        h.Routes["https://objects.example/setup"] = () => Ok(setup);
        h.Routes[$"https://api.github.com/repos/tluo-github/haiyin/releases/tags/{tag}"] = () => Ok(Encoding.UTF8.GetBytes("""{"body":"修了通知跳转"}"""));
        return (h, setup);
    }

    [Theory]
    [InlineData("v1.2.3", 1, 2, 3)]
    [InlineData("1.2", 1, 2, 0)]
    [InlineData("v0.2.0-beta", 0, 2, 0)]
    public void ParsesVersionsWithPrefixAndSuffix(string text, int major, int minor, int build)
    {
        Assert.Equal(new Version(major, minor, build), AppUpdater.ParseVersion(text));
        Assert.Null(AppUpdater.ParseVersion("latest"));
        Assert.True(AppUpdater.ParseVersion("v0.10.0") > AppUpdater.ParseVersion("v0.9.9"));
    }

    [Fact]
    public void ExtractsTagFromRedirectAndSetupVersionFromFileName()
    {
        Assert.Equal("v0.2.0", AppUpdater.TagFromLocation(new Uri($"{Repo}/releases/tag/v0.2.0")));
        Assert.Null(AppUpdater.TagFromLocation(new Uri($"{Repo}/releases")));
        Assert.Null(AppUpdater.TagFromLocation(null));
        Assert.Equal(new Version(0, 3, 1), AppUpdater.VersionFromSetupName("haiyin-0.3.1-win-x64-setup.exe"));
        Assert.Null(AppUpdater.VersionFromSetupName("haiyin-0.3.1.dmg"));
    }

    [Fact]
    public void ParsesChecksumFileSkippingBadLines()
    {
        var sha = new string('B', 64);
        var list = AppUpdater.ParseChecksums($"{sha}  haiyin-0.2.0-win-x64-setup.exe\r\n坏行\n{new string('c', 64)} *other.bin\n");
        Assert.Equal([(sha.ToLowerInvariant(), "haiyin-0.2.0-win-x64-setup.exe"), (new string('c', 64), "other.bin")], list);
    }

    [Fact]
    public async Task FindsNewerWindowsReleaseWithNotes()
    {
        var (h, setup) = Release("v0.2.0", "haiyin-0.2.0-win-x64-setup.exe");
        using var updater = new AppUpdater(h, "Haiyin-Test/1");

        var result = await updater.CheckAsync(new Version(0, 1, 0));

        Assert.True(result.HasUpdate);
        Assert.Equal(new Version(0, 2, 0), result.Release!.Version);
        Assert.Equal(Sha(setup), result.Release.Sha256);
        Assert.Equal("修了通知跳转", result.Release.Notes);
    }

    [Fact]
    public async Task SameOrOlderVersionOrNoWindowsPackageIsUpToDate()
    {
        var (same, _) = Release("v0.1.0", "haiyin-0.1.0-win-x64-setup.exe");
        using (var updater = new AppUpdater(same, "t"))
        {
            var r = await updater.CheckAsync(new Version(0, 1, 0));
            Assert.False(r.HasUpdate);
            Assert.Contains("已是最新", r.Reason, StringComparison.Ordinal);
        }

        // 最新发布是 Mac 版（版本号更大），但没有 Windows 安装包
        var (mac, _) = Release("v1.6.0", "haiyin-1.6.0-mac.dmg");
        using (var updater = new AppUpdater(mac, "t"))
        {
            var r = await updater.CheckAsync(new Version(0, 1, 0));
            Assert.False(r.HasUpdate);
            Assert.Contains("没有 Windows 安装包", r.Reason, StringComparison.Ordinal);
        }

        var none = new FakeHandler();
        using (var updater = new AppUpdater(none, "t"))
        {
            Assert.False((await updater.CheckAsync(new Version(0, 1, 0))).HasUpdate);
        }
    }

    [Fact]
    public async Task NetworkFailureBecomesFriendlyError()
    {
        var h = new FakeHandler();
        h.Routes[$"{Repo}/releases/latest"] = () => throw new HttpRequestException("无法连接");
        using var updater = new AppUpdater(h, "t");
        var ex = await Assert.ThrowsAsync<UpdateException>(() => updater.CheckAsync(new Version(0, 1, 0)));
        Assert.Contains("连不上 GitHub", ex.Message, StringComparison.Ordinal);
    }

    [Fact]
    public async Task DownloadVerifiesShaAndReportsProgress()
    {
        using var dir = new TempDir();
        var (h, setup) = Release("v0.2.0", "haiyin-0.2.0-win-x64-setup.exe");
        using var updater = new AppUpdater(h, "t");
        var release = (await updater.CheckAsync(new Version(0, 1, 0))).Release!;
        var reports = new List<DownloadProgress>();

        var path = await updater.DownloadAsync(release, dir.Path, new SyncProgress<DownloadProgress>(reports.Add));

        Assert.Equal(setup, await File.ReadAllBytesAsync(path));
        Assert.Equal(setup.Length, reports[^1].Received);
        Assert.Empty(Directory.GetFiles(dir.Path, "*.part"));
    }

    [Fact]
    public async Task TamperedInstallerIsRejectedAndDeleted()
    {
        using var dir = new TempDir();
        var (h, _) = Release("v0.2.0", "haiyin-0.2.0-win-x64-setup.exe", shaOf: _ => new string('0', 64));
        using var updater = new AppUpdater(h, "t");
        var release = (await updater.CheckAsync(new Version(0, 1, 0))).Release!;

        var ex = await Assert.ThrowsAsync<UpdateException>(() => updater.DownloadAsync(release, dir.Path));

        Assert.Contains("校验失败", ex.Message, StringComparison.Ordinal);
        Assert.Empty(Directory.GetFiles(dir.Path));
        await Assert.ThrowsAsync<UpdateException>(() => updater.DownloadAsync(release with { Sha256 = "坏的" }, dir.Path));
    }

    [Fact]
    public async Task DownloadCanBeCancelledAndLeavesNothing()
    {
        using var dir = new TempDir();
        var (h, _) = Release("v0.2.0", "haiyin-0.2.0-win-x64-setup.exe");
        using var updater = new AppUpdater(h, "t");
        var release = (await updater.CheckAsync(new Version(0, 1, 0))).Release!;
        using var cts = new CancellationTokenSource();
        await cts.CancelAsync();

        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => updater.DownloadAsync(release, dir.Path, null, cts.Token));
        Assert.Empty(Directory.GetFiles(dir.Path));
    }

    /// <summary>同步回调的 IProgress（Progress&lt;T&gt; 会投递到线程池，断言会抢跑）。</summary>
    private sealed class SyncProgress<T>(Action<T> report) : IProgress<T>
    {
        public void Report(T value) => report(value);
    }
}
