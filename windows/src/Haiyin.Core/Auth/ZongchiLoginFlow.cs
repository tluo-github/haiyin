namespace Haiyin.Core.Auth;

/// <summary>
/// 完整登录流程：生成 PKCE → 起回环监听 → 打开系统浏览器 → 等回调 → 换令牌。
/// </summary>
public sealed class ZongchiLoginFlow(ZongchiAuthClient client, Func<Uri, bool> openBrowser)
{
    public static readonly TimeSpan DefaultTimeout = TimeSpan.FromMinutes(5);

    private readonly ZongchiAuthClient _client = client ?? throw new ArgumentNullException(nameof(client));
    private readonly Func<Uri, bool> _openBrowser = openBrowser ?? throw new ArgumentNullException(nameof(openBrowser));

    /// <summary>打开浏览器后回调（可用于界面上展示「复制登录链接」）。</summary>
    public event EventHandler<Uri>? BrowserOpened;

    public async Task<ZongchiCredential> LoginAsync(string baseUrl, TimeSpan? timeout = null, CancellationToken cancellationToken = default)
    {
        if (!ZongchiEndpoint.TryNormalize(baseUrl, out var normalized, out var error))
        {
            throw new ArgumentException(error, nameof(baseUrl));
        }

        var state = PkceHelper.CreateState();
        var verifier = PkceHelper.CreateCodeVerifier();
        var challenge = PkceHelper.ComputeCodeChallenge(verifier);

        using var listener = LoopbackAuthListener.Start();
        var loginUrl = PkceHelper.BuildLoginUrl(normalized, state, challenge, listener.RedirectUri);
        if (!_openBrowser(loginUrl))
        {
            throw new ZongchiException("没能打开浏览器，请检查默认浏览器设置。");
        }
        BrowserOpened?.Invoke(this, loginUrl);

        var code = await listener.WaitForCodeAsync(state, timeout ?? DefaultTimeout, cancellationToken).ConfigureAwait(false);
        return await _client.ExchangeCodeAsync(normalized, code, verifier, cancellationToken).ConfigureAwait(false);
    }
}
