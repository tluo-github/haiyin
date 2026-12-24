using System.IO.Pipes;
using System.Text;

namespace Haiyin.Core.WeChat;

/// <summary>
/// 本机收件通道：CLI 用命名管道把 <see cref="InboxRequest"/> 交给运行中的 App，App 立即回执。
/// 只限当前用户（<see cref="PipeOptions.CurrentUserOnly"/>），一问一答各一行 JSON。
/// </summary>
public static class InboxPipe
{
    /// <summary>连上 App 的收件管道；连不上（App 没开）返回 null。</summary>
    public static async Task<NamedPipeClientStream?> ConnectAsync(string pipeName, TimeSpan timeout, CancellationToken cancellationToken = default)
    {
        var client = new NamedPipeClientStream(".", pipeName, PipeDirection.InOut, PipeOptions.Asynchronous | PipeOptions.CurrentUserOnly);
        try
        {
            await client.ConnectAsync(timeout, cancellationToken).ConfigureAwait(false);
            return client;
        }
        catch (Exception ex) when (ex is TimeoutException or IOException)
        {
            await client.DisposeAsync().ConfigureAwait(false);
            return null;
        }
    }

    /// <summary>在已连上的管道上发一单并等回执。</summary>
    public static async Task<InboxReply> ExchangeAsync(Stream pipe, InboxRequest request, CancellationToken cancellationToken = default)
    {
        using var writer = new StreamWriter(pipe, new UTF8Encoding(false), leaveOpen: true) { AutoFlush = true };
        using var reader = new StreamReader(pipe, Encoding.UTF8, false, leaveOpen: true);
        await writer.WriteLineAsync(InboxJson.Serialize(request).AsMemory(), cancellationToken).ConfigureAwait(false);
        var line = await reader.ReadLineAsync(cancellationToken).ConfigureAwait(false);
        return (line is null ? null : InboxJson.Deserialize<InboxReply>(line)) ?? new InboxReply { Ok = false, Error = "海印没有回执" };
    }

    /// <summary>发一单并等回执；连不上返回 null。</summary>
    public static async Task<InboxReply?> SendAsync(string pipeName, InboxRequest request, TimeSpan connectTimeout, CancellationToken cancellationToken = default)
    {
        await using var client = await ConnectAsync(pipeName, connectTimeout, cancellationToken).ConfigureAwait(false);
        return client is null ? null : await ExchangeAsync(client, request, cancellationToken).ConfigureAwait(false);
    }

    /// <summary>App 侧：循环接单，每单交给 <paramref name="handler"/>，把它的回执写回。</summary>
    public static async Task ServeAsync(string pipeName, Func<InboxRequest, Task<InboxReply>> handler, CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(handler);
        while (!cancellationToken.IsCancellationRequested)
        {
            using var server = new NamedPipeServerStream(pipeName, PipeDirection.InOut, 1, PipeTransmissionMode.Byte,
                PipeOptions.Asynchronous | PipeOptions.CurrentUserOnly);
            try
            {
                await server.WaitForConnectionAsync(cancellationToken).ConfigureAwait(false);
            }
            catch (OperationCanceledException)
            {
                return;
            }
            try
            {
                using var reader = new StreamReader(server, Encoding.UTF8, false, leaveOpen: true);
                using var writer = new StreamWriter(server, new UTF8Encoding(false), leaveOpen: true) { AutoFlush = true };
                var line = await reader.ReadLineAsync(cancellationToken).ConfigureAwait(false);
                InboxReply reply;
                try
                {
                    var request = line is null ? null : InboxJson.Deserialize<InboxRequest>(line);
                    reply = request is null ? new InboxReply { Ok = false, Error = "收件请求为空" } : await handler(request).ConfigureAwait(false);
                }
                catch (Exception ex) when (ex is System.Text.Json.JsonException or InvalidOperationException or ArgumentException)
                {
                    reply = new InboxReply { Ok = false, Error = ex.Message };
                }
                await writer.WriteLineAsync(InboxJson.Serialize(reply).AsMemory(), cancellationToken).ConfigureAwait(false);
            }
            catch (IOException)
            {
                // 对方中途断开：等下一单。
            }
            catch (OperationCanceledException)
            {
                return;
            }
        }
    }
}
