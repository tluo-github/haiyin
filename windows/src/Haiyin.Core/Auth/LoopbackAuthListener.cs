using System.Net;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;
using System.Web;

namespace Haiyin.Core.Auth;

/// <summary>
/// 一次性本机回环监听：<c>http://127.0.0.1:&lt;随机端口&gt;/callback</c>，接收总持登录后的 302 回跳。
/// 用 TcpListener 绑端口 0（系统分配空闲端口，免管理员、免 URL ACL）；每个连接并发处理，
/// 浏览器的空闲预连接不会卡住真正的回调；state 不符的请求回 400 后继续等待。
/// </summary>
public sealed class LoopbackAuthListener : IDisposable
{
    private const int MaxRequestBytes = 16 * 1024;
    private static readonly TimeSpan PerConnectionTimeout = TimeSpan.FromSeconds(10);

    private readonly TcpListener _listener;

    private LoopbackAuthListener(TcpListener listener)
    {
        _listener = listener;
    }

    public static LoopbackAuthListener Start()
    {
        var listener = new TcpListener(IPAddress.Loopback, 0);
        listener.Start();
        return new LoopbackAuthListener(listener);
    }

    public int Port => ((IPEndPoint)_listener.LocalEndpoint).Port;

    public Uri RedirectUri => new($"http://127.0.0.1:{Port}/callback");

    /// <summary>等待带正确 state 的回调并返回 code；超时抛 <see cref="TimeoutException"/>，服务端回报错误抛 <see cref="ZongchiException"/>。</summary>
    public async Task<string> WaitForCodeAsync(string expectedState, TimeSpan timeout, CancellationToken cancellationToken = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(expectedState);
        using var cts = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
        cts.CancelAfter(timeout);
        var result = new TaskCompletionSource<string>(TaskCreationOptions.RunContinuationsAsynchronously);
        var handlers = new List<Task>();
        var acceptLoop = AcceptLoopAsync(expectedState, result, handlers, cts.Token);

        try
        {
            return await result.Task.WaitAsync(cts.Token).ConfigureAwait(false);
        }
        catch (OperationCanceledException) when (!cancellationToken.IsCancellationRequested)
        {
            throw new TimeoutException("等待浏览器登录超时，请重试。");
        }
        finally
        {
            await cts.CancelAsync().ConfigureAwait(false);
            // 接受循环退出后 handlers 不再变化，再等所有连接收尾。
            await acceptLoop.ConfigureAwait(false);
            await Task.WhenAll(handlers).ConfigureAwait(false);
        }
    }

    private async Task AcceptLoopAsync(string expectedState, TaskCompletionSource<string> result, List<Task> handlers, CancellationToken token)
    {
        while (!token.IsCancellationRequested)
        {
            TcpClient client;
            try
            {
                client = await _listener.AcceptTcpClientAsync(token).ConfigureAwait(false);
            }
            catch (Exception ex) when (ex is OperationCanceledException or SocketException or ObjectDisposedException)
            {
                return;
            }
            handlers.Add(HandleClientAsync(client, expectedState, result, token));
        }
    }

    private static async Task HandleClientAsync(TcpClient client, string expectedState, TaskCompletionSource<string> result, CancellationToken token)
    {
        using (client)
        {
            try
            {
                using var timeout = CancellationTokenSource.CreateLinkedTokenSource(token);
                timeout.CancelAfter(PerConnectionTimeout);
                var stream = client.GetStream();
                var target = await ReadRequestTargetAsync(stream, timeout.Token).ConfigureAwait(false);
                var outcome = Evaluate(target, expectedState);
                await WriteResponseAsync(stream, outcome.Status, outcome.Page, timeout.Token).ConfigureAwait(false);
                if (outcome.Code is not null)
                {
                    result.TrySetResult(outcome.Code);
                }
                else if (outcome.Error is not null)
                {
                    result.TrySetException(new ZongchiException(outcome.Error));
                }
            }
            catch (Exception ex) when (ex is OperationCanceledException or IOException or SocketException or ObjectDisposedException)
            {
                // 单个连接出错不影响继续等待。
            }
        }
    }

    internal sealed record Outcome(int Status, string Page, string? Code = null, string? Error = null);

    /// <summary>根据请求行的 target（如 <c>/callback?code=..&amp;state=..</c>）决定响应。</summary>
    internal static Outcome Evaluate(string? target, string expectedState)
    {
        if (target is null)
        {
            return new Outcome(400, Page("请求无效", "请回到海印重新登录。", ok: false));
        }
        var question = target.IndexOf('?', StringComparison.Ordinal);
        var path = question >= 0 ? target[..question] : target;
        if (!string.Equals(path, "/callback", StringComparison.Ordinal))
        {
            return new Outcome(404, Page("未找到", "这里只接收海印登录回调。", ok: false));
        }

        var query = HttpUtility.ParseQueryString(question >= 0 ? target[(question + 1)..] : "");
        if (!StateMatches(query["state"], expectedState))
        {
            return new Outcome(400, Page("登录请求已失效", "请回到海印重新点「登录总持账号」。", ok: false));
        }
        var error = query["error"];
        if (!string.IsNullOrWhiteSpace(error))
        {
            return new Outcome(400, Page("登录未完成", "请回到海印重试。", ok: false), Error: $"登录未完成：{error}");
        }
        var code = query["code"];
        if (string.IsNullOrWhiteSpace(code))
        {
            return new Outcome(400, Page("缺少登录凭证", "请回到海印重新登录。", ok: false));
        }
        return new Outcome(200, Page("登录成功", "可关闭此标签页返回海印。", ok: true), Code: code);
    }

    private static bool StateMatches(string? actual, string expected) =>
        actual is not null &&
        CryptographicOperations.FixedTimeEquals(Encoding.UTF8.GetBytes(actual), Encoding.UTF8.GetBytes(expected));

    /// <summary>读到请求头结束，返回 GET 请求行里的 target；不是 GET 返回 null。</summary>
    private static async Task<string?> ReadRequestTargetAsync(NetworkStream stream, CancellationToken token)
    {
        var buffer = new byte[MaxRequestBytes];
        var length = 0;
        while (length < buffer.Length)
        {
            var read = await stream.ReadAsync(buffer.AsMemory(length), token).ConfigureAwait(false);
            if (read == 0)
            {
                break;
            }
            length += read;
            if (buffer.AsSpan(0, length).IndexOf("\r\n\r\n"u8) >= 0)
            {
                break;
            }
        }

        var text = Encoding.ASCII.GetString(buffer, 0, length);
        var lineEnd = text.IndexOf("\r\n", StringComparison.Ordinal);
        var requestLine = lineEnd >= 0 ? text[..lineEnd] : text;
        var parts = requestLine.Split(' ');
        return parts.Length == 3 && parts[0] == "GET" ? parts[1] : null;
    }

    private static async Task WriteResponseAsync(NetworkStream stream, int status, string html, CancellationToken token)
    {
        var body = Encoding.UTF8.GetBytes(html);
        var reason = status switch { 200 => "OK", 404 => "Not Found", _ => "Bad Request" };
        var head = Encoding.ASCII.GetBytes(
            $"HTTP/1.1 {status} {reason}\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {body.Length}\r\n" +
            "Cache-Control: no-store\r\nConnection: close\r\n\r\n");
        await stream.WriteAsync(head, token).ConfigureAwait(false);
        await stream.WriteAsync(body, token).ConfigureAwait(false);
        await stream.FlushAsync(token).ConfigureAwait(false);
    }

    private static string Page(string title, string message, bool ok)
    {
        var t = WebUtility.HtmlEncode(title);
        var m = WebUtility.HtmlEncode(message);
        var mark = ok ? "✓" : "!";
        var accent = ok ? "#0f7b0f" : "#c42b1c";
        return $$"""
            <!doctype html>
            <html lang="zh-CN"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
            <title>海印 · {{t}}</title>
            <style>
            :root{color-scheme:light dark;--bg:#f3f3f3;--card:#fff;--fg:#1a1a1a;--sub:#616161}
            @media (prefers-color-scheme:dark){:root{--bg:#202020;--card:#2b2b2b;--fg:#fff;--sub:#c5c5c5} }
            body{margin:0;min-height:100vh;display:grid;place-items:center;background:var(--bg);color:var(--fg);
            font-family:"Microsoft YaHei UI","Segoe UI",sans-serif}
            .card{background:var(--card);border-radius:12px;padding:40px 48px;text-align:center;box-shadow:0 8px 32px rgba(0,0,0,.08)}
            .mark{width:48px;height:48px;border-radius:50%;margin:0 auto 16px;display:grid;place-items:center;
            color:#fff;background:{{accent}};font-size:26px}
            h1{font-size:22px;margin:0 0 8px}p{margin:0;color:var(--sub)}
            </style></head>
            <body><div class="card"><div class="mark">{{mark}}</div><h1>{{t}}</h1><p>{{m}}</p></div></body></html>
            """;
    }

    public void Dispose() => _listener.Stop();
}
