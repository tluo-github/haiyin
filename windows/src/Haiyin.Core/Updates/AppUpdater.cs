using System.Globalization;
using System.Net;
using System.Security.Cryptography;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace Haiyin.Core.Updates;

/// <summary>
/// 应用内「检查更新」（W13，对齐 Mac 端：不建更新服务器、只在用户手动点时联网）：
/// <list type="bullet">
/// <item>请求 <c>releases/latest</c>，从 302 跳转地址取 tag（不走 API，不受限流）；</item>
/// <item>下载该 tag 的 <c>SHA256SUMS.txt</c>，找 <c>*-win-x64-setup.exe</c> 那一行，版本取自文件名；最新发布里没有 Windows 包就算已是最新；</item>
/// <item>可选拉 Release API 补更新说明，失败不影响；</item>
/// <item>下载安装包时流式算 SHA-256，与清单不一致、缺校验行或下载失败一律删掉临时文件并报错。</item>
/// </list>
/// 跳转由本类手动跟随（最多 5 跳），注入的 <see cref="HttpMessageHandler"/> 应关闭自动跳转，便于单测且读得到 Location。
/// </summary>
public sealed partial class AppUpdater : IDisposable
{
    public const string DefaultRepository = "tluo-github/haiyin";
    public const string ChecksumFileName = "SHA256SUMS.txt";
    private const int MaxRedirects = 5;

    private readonly HttpClient _http;
    private readonly string _repository;

    public AppUpdater(HttpMessageHandler handler, string userAgent, string repository = DefaultRepository)
    {
        ArgumentNullException.ThrowIfNull(handler);
        _repository = repository;
        _http = new HttpClient(handler, disposeHandler: false) { Timeout = TimeSpan.FromSeconds(30) };
        _http.DefaultRequestHeaders.UserAgent.ParseAdd(userAgent);
    }

    public Uri LatestUrl => new($"https://github.com/{_repository}/releases/latest");

    public Uri DownloadUrl(string tag, string fileName) =>
        new($"https://github.com/{_repository}/releases/download/{Uri.EscapeDataString(tag)}/{Uri.EscapeDataString(fileName)}");

    public async Task<UpdateCheckResult> CheckAsync(Version current, CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(current);
        string tag;
        try
        {
            using var request = new HttpRequestMessage(HttpMethod.Get, LatestUrl);
            using var response = await _http.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, cancellationToken).ConfigureAwait(false);
            if (response.StatusCode == HttpStatusCode.NotFound)
            {
                return new UpdateCheckResult(current, null, "还没有发布任何版本。");
            }
            tag = TagFromLocation(response.Headers.Location)
                ?? throw new UpdateException($"没能从 GitHub 读到最新版本（HTTP {(int)response.StatusCode}）。");
        }
        catch (HttpRequestException ex)
        {
            throw new UpdateException("连不上 GitHub，请检查网络或代理后再试：" + ex.Message, ex);
        }
        catch (TaskCanceledException ex) when (!cancellationToken.IsCancellationRequested)
        {
            throw new UpdateException("连接 GitHub 超时，请稍后再试。", ex);
        }

        string sums;
        try
        {
            sums = await GetStringFollowingRedirectsAsync(DownloadUrl(tag, ChecksumFileName), cancellationToken).ConfigureAwait(false);
        }
        catch (UpdateException ex) when (ex.InnerException is null && ex.Message.Contains("404", StringComparison.Ordinal))
        {
            return new UpdateCheckResult(current, null, $"最新发布 {tag} 没有校验清单，暂不提供 Windows 更新。");
        }
        var entry = ParseChecksums(sums).FirstOrDefault(e => SetupNameRegex().IsMatch(e.FileName));
        if (entry.FileName is null)
        {
            return new UpdateCheckResult(current, null, $"最新发布 {tag} 里没有 Windows 安装包。");
        }
        var version = VersionFromSetupName(entry.FileName) ?? ParseVersion(tag)
            ?? throw new UpdateException($"看不懂安装包的版本号：{entry.FileName}");
        if (version <= Normalize(current))
        {
            return new UpdateCheckResult(current, null, $"已是最新版本（{FormatVersion(current)}）。");
        }
        var notes = await TryGetNotesAsync(tag, cancellationToken).ConfigureAwait(false);
        return new UpdateCheckResult(current, new UpdateRelease(tag, version, entry.FileName, entry.Sha256, DownloadUrl(tag, entry.FileName), notes), "发现新版本");
    }

    /// <summary>下载到 <paramref name="directory"/> 并强制校验 SHA-256；通过返回本地路径，否则删除临时文件并抛 <see cref="UpdateException"/>。</summary>
    public async Task<string> DownloadAsync(UpdateRelease release, string directory, IProgress<DownloadProgress>? progress = null, CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(release);
        if (!Sha256Regex().IsMatch(release.Sha256))
        {
            throw new UpdateException("校验清单里的 SHA-256 格式不对，拒绝安装。");
        }
        Directory.CreateDirectory(directory);
        var target = Path.Combine(directory, Path.GetFileName(release.FileName));
        var partial = target + ".part";
        try
        {
            using var response = await SendFollowingRedirectsAsync(release.DownloadUrl, cancellationToken).ConfigureAwait(false);
            var total = response.Content.Headers.ContentLength;
            using var hash = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
            await using (var input = await response.Content.ReadAsStreamAsync(cancellationToken).ConfigureAwait(false))
            await using (var output = new FileStream(partial, FileMode.Create, FileAccess.Write, FileShare.None, 81920, useAsync: true))
            {
                var buffer = new byte[81920];
                long received = 0;
                int n;
                while ((n = await input.ReadAsync(buffer, cancellationToken).ConfigureAwait(false)) > 0)
                {
                    hash.AppendData(buffer, 0, n);
                    await output.WriteAsync(buffer.AsMemory(0, n), cancellationToken).ConfigureAwait(false);
                    received += n;
                    progress?.Report(new DownloadProgress(received, total));
                }
            }
            var actual = Convert.ToHexString(hash.GetHashAndReset()).ToLowerInvariant();
            if (!string.Equals(actual, release.Sha256, StringComparison.OrdinalIgnoreCase))
            {
                throw new UpdateException($"安装包校验失败（SHA-256 不一致），已删除，没有安装。\n期望 {release.Sha256}\n实际 {actual}");
            }
            File.Move(partial, target, overwrite: true);
            return target;
        }
        catch (HttpRequestException ex)
        {
            throw new UpdateException("下载失败：" + ex.Message, ex);
        }
        finally
        {
            TryDelete(partial);
        }
    }

    // ---------------- 纯函数 ----------------

    /// <summary>从 <c>…/releases/tag/v1.2.3</c> 取出 tag。</summary>
    public static string? TagFromLocation(Uri? location)
    {
        if (location is null)
        {
            return null;
        }
        var m = TagRegex().Match(location.OriginalString);
        return m.Success ? Uri.UnescapeDataString(m.Groups["tag"].Value) : null;
    }

    /// <summary>解析 <c>&lt;64 位小写 sha256&gt;  &lt;文件名&gt;</c>（兼容 <c>*文件名</c> 二进制标记），坏行跳过。</summary>
    public static IReadOnlyList<(string Sha256, string FileName)> ParseChecksums(string? text)
    {
        var result = new List<(string, string)>();
        foreach (var raw in (text ?? "").Split('\n'))
        {
            var m = ChecksumLineRegex().Match(raw.Trim());
            if (m.Success)
            {
                result.Add((m.Groups["sha"].Value.ToLowerInvariant(), m.Groups["file"].Value.Trim()));
            }
        }
        return result;
    }

    /// <summary>「v1.2.3」「1.2」「1.2.3-beta」→ 版本号（只取数字部分，补齐三段）。</summary>
    public static Version? ParseVersion(string? text)
    {
        var m = VersionRegex().Match(text ?? "");
        if (!m.Success)
        {
            return null;
        }
        var parts = m.Groups["v"].Value.Split('.').Select(p => int.Parse(p, CultureInfo.InvariantCulture)).ToList();
        while (parts.Count < 3)
        {
            parts.Add(0);
        }
        return new Version(parts[0], parts[1], parts[2]);
    }

    public static Version? VersionFromSetupName(string fileName)
    {
        var m = SetupNameRegex().Match(fileName);
        return m.Success ? ParseVersion(m.Groups["ver"].Value) : null;
    }

    public static string FormatVersion(Version v) => Normalize(v).ToString(3);

    private static Version Normalize(Version v) => new(v.Major, Math.Max(0, v.Minor), Math.Max(0, v.Build));

    // ---------------- 网络 ----------------

    private async Task<HttpResponseMessage> SendFollowingRedirectsAsync(Uri url, CancellationToken cancellationToken)
    {
        var current = url;
        for (var hop = 0; hop <= MaxRedirects; hop++)
        {
            using var request = new HttpRequestMessage(HttpMethod.Get, current);
            var response = await _http.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, cancellationToken).ConfigureAwait(false);
            if ((int)response.StatusCode is >= 300 and < 400 && response.Headers.Location is { } location)
            {
                current = location.IsAbsoluteUri ? location : new Uri(current, location);
                response.Dispose();
                continue;
            }
            if (!response.IsSuccessStatusCode)
            {
                var code = (int)response.StatusCode;
                response.Dispose();
                throw new UpdateException($"下载失败（HTTP {code}）：{url}");
            }
            return response;
        }
        throw new UpdateException("下载地址跳转次数太多。");
    }

    private async Task<string> GetStringFollowingRedirectsAsync(Uri url, CancellationToken cancellationToken)
    {
        try
        {
            using var response = await SendFollowingRedirectsAsync(url, cancellationToken).ConfigureAwait(false);
            return await response.Content.ReadAsStringAsync(cancellationToken).ConfigureAwait(false);
        }
        catch (HttpRequestException ex)
        {
            throw new UpdateException("下载校验清单失败：" + ex.Message, ex);
        }
    }

    /// <summary>补更新说明（Release API，可能被限流）；任何失败都返回 null。</summary>
    private async Task<string?> TryGetNotesAsync(string tag, CancellationToken cancellationToken)
    {
        try
        {
            var url = new Uri($"https://api.github.com/repos/{_repository}/releases/tags/{Uri.EscapeDataString(tag)}");
            using var response = await SendFollowingRedirectsAsync(url, cancellationToken).ConfigureAwait(false);
            await using var stream = await response.Content.ReadAsStreamAsync(cancellationToken).ConfigureAwait(false);
            using var doc = await JsonDocument.ParseAsync(stream, cancellationToken: cancellationToken).ConfigureAwait(false);
            return doc.RootElement.TryGetProperty("body", out var body) && body.ValueKind == JsonValueKind.String ? body.GetString() : null;
        }
#pragma warning disable CA1031 // 更新说明可有可无
        catch (Exception ex) when (ex is not OperationCanceledException || !cancellationToken.IsCancellationRequested)
#pragma warning restore CA1031
        {
            return null;
        }
    }

    private static void TryDelete(string path)
    {
        try
        {
            File.Delete(path);
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
        }
    }

    public void Dispose() => _http.Dispose();

    [GeneratedRegex(@"/releases/tag/(?<tag>[^/?#]+)")]
    private static partial Regex TagRegex();

    [GeneratedRegex(@"^(?<sha>[0-9a-fA-F]{64})\s+\*?(?<file>\S.*)$")]
    private static partial Regex ChecksumLineRegex();

    [GeneratedRegex(@"^[0-9a-f]{64}$", RegexOptions.IgnoreCase)]
    private static partial Regex Sha256Regex();

    [GeneratedRegex(@"(?<v>\d+(?:\.\d+){0,2})")]
    private static partial Regex VersionRegex();

    [GeneratedRegex(@"-(?<ver>\d+(?:\.\d+){1,2})-win-x64-setup\.exe$", RegexOptions.IgnoreCase)]
    private static partial Regex SetupNameRegex();
}
