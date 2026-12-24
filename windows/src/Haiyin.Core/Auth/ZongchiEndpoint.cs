using System.Diagnostics.CodeAnalysis;

namespace Haiyin.Core.Auth;

/// <summary>总持服务地址：默认线上地址；只允许 https，或本机回环的 http（本地联调用）。</summary>
public static class ZongchiEndpoint
{
    public const string DefaultBaseUrl = "https://app.quotlet.com";

    /// <summary>校验并规范化服务地址（空白视为默认地址，去掉末尾斜杠）。</summary>
    public static bool TryNormalize(string? input, [NotNullWhen(true)] out string? baseUrl, [NotNullWhen(false)] out string? error)
    {
        var text = input?.Trim();
        if (string.IsNullOrEmpty(text))
        {
            baseUrl = DefaultBaseUrl;
            error = null;
            return true;
        }

        baseUrl = null;
        if (!Uri.TryCreate(text, UriKind.Absolute, out var uri))
        {
            error = "服务地址格式不对，应形如 https://app.quotlet.com";
            return false;
        }
        var secure = uri.Scheme == Uri.UriSchemeHttps;
        var localHttp = uri.Scheme == Uri.UriSchemeHttp && uri.IsLoopback;
        if (!secure && !localHttp)
        {
            error = "只支持 https 地址（本机联调可用 http://127.0.0.1）";
            return false;
        }
        if (!string.IsNullOrEmpty(uri.Query) || !string.IsNullOrEmpty(uri.Fragment) || !string.IsNullOrEmpty(uri.UserInfo))
        {
            error = "服务地址不能带账号、查询参数或 # 片段";
            return false;
        }

        baseUrl = uri.GetLeftPart(UriPartial.Path).TrimEnd('/');
        error = null;
        return true;
    }

    /// <summary>拼接接口地址，如 <c>Combine(base, "/api/me")</c>。</summary>
    public static Uri Combine(string baseUrl, string path)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(baseUrl);
        ArgumentException.ThrowIfNullOrWhiteSpace(path);
        return new Uri(baseUrl.TrimEnd('/') + "/" + path.TrimStart('/'));
    }
}
