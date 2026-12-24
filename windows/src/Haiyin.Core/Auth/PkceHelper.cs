using System.Buffers.Text;
using System.Globalization;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;

namespace Haiyin.Core.Auth;

/// <summary>RFC 7636 PKCE：state、code_verifier、S256 code_challenge 与总持登录地址。</summary>
public static partial class PkceHelper
{
    /// <summary>32 字节随机数的 Base64Url（43 位），满足总持 <c>^[\w-]{8,128}$</c>。</summary>
    public static string CreateState() => Base64Url.EncodeToString(RandomNumberGenerator.GetBytes(32));

    /// <summary>32 字节随机数的 Base64Url（43 位）。</summary>
    public static string CreateCodeVerifier() => Base64Url.EncodeToString(RandomNumberGenerator.GetBytes(32));

    /// <summary><c>Base64Url(SHA256(ASCII(code_verifier)))</c>，固定 43 位。</summary>
    public static string ComputeCodeChallenge(string codeVerifier)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(codeVerifier);
        return Base64Url.EncodeToString(SHA256.HashData(Encoding.ASCII.GetBytes(codeVerifier)));
    }

    /// <summary>与总持服务端一致的 state 规则（JS 的 \w 只含 ASCII）。</summary>
    public static bool IsValidState(string? state) => state is not null && StateRegex().IsMatch(state);

    /// <summary><c>{base}/login?client=windows&amp;state=…&amp;code_challenge=…&amp;redirect_uri=…&amp;lang=zh</c></summary>
    public static Uri BuildLoginUrl(string baseUrl, string state, string codeChallenge, Uri redirectUri, string lang = "zh")
    {
        ArgumentNullException.ThrowIfNull(redirectUri);
        if (!IsValidState(state))
        {
            throw new ArgumentException("state 不符合 ^[\\w-]{8,128}$", nameof(state));
        }
        var query = string.Join('&',
            "client=windows",
            "state=" + Uri.EscapeDataString(state),
            "code_challenge=" + Uri.EscapeDataString(codeChallenge),
            "redirect_uri=" + Uri.EscapeDataString(redirectUri.ToString()),
            "lang=" + Uri.EscapeDataString(lang));
        return new Uri(string.Create(CultureInfo.InvariantCulture, $"{ZongchiEndpoint.Combine(baseUrl, "/login")}?{query}"));
    }

    [GeneratedRegex("^[A-Za-z0-9_-]{8,128}$")]
    private static partial Regex StateRegex();
}
