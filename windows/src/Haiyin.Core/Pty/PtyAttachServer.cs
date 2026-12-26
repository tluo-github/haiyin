using System.IO.Pipes;
using System.Text.Json;
using System.Threading.Channels;

namespace Haiyin.Core.Pty;

/// <summary>
/// 终端附着服务（W16）：<c>haiyin.exe attach</c> 经本机命名管道连上正在跑的 <see cref="ConPtySession"/>，看实时画面并直接操作。
/// 只限当前用户；可同时附着多个。客户端断开（含直接关掉终端标签）只取消订阅，绝不结束会话。
/// </summary>
public sealed class PtyAttachServer : IDisposable
{
    /// <summary>客户端收得太慢（比如终端窗口被冻结）时最多替它攒这么多，超过就断开它，不拖累会话。</summary>
    private const int MaxBacklog = 8 * 1024 * 1024;
    private const int PipeBuffer = 64 * 1024;

    private readonly string _pipeName;
    private readonly Func<string, ConPtySession?> _resolve;
    private readonly CancellationTokenSource _cts = new();
    private readonly Lock _clientsLock = new();
    private readonly Dictionary<string, int> _activeClients = new(StringComparer.Ordinal);
    private int _disposed;

    public PtyAttachServer(string pipeName, Func<string, ConPtySession?> resolve)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(pipeName);
        _pipeName = pipeName;
        _resolve = resolve ?? throw new ArgumentNullException(nameof(resolve));
        _ = Task.Run(() => AcceptAsync(_cts.Token));
    }

    /// <summary>指定会话当前有多少个活跃的外部终端附着连接。</summary>
    public int ActiveClientCount(string sessionId)
    {
        if (string.IsNullOrWhiteSpace(sessionId))
        {
            return 0;
        }
        lock (_clientsLock)
        {
            return _activeClients.GetValueOrDefault(sessionId);
        }
    }

    /// <summary>指定会话当前是否已有外部终端附着。</summary>
    public bool HasActiveClient(string sessionId) => ActiveClientCount(sessionId) > 0;

    private async Task AcceptAsync(CancellationToken cancellationToken)
    {
        while (!cancellationToken.IsCancellationRequested)
        {
            NamedPipeServerStream? pipe = null;
            try
            {
                pipe = new NamedPipeServerStream(_pipeName, PipeDirection.InOut, NamedPipeServerStream.MaxAllowedServerInstances,
                    PipeTransmissionMode.Byte, PipeOptions.Asynchronous | PipeOptions.CurrentUserOnly, PipeBuffer, PipeBuffer);
                await pipe.WaitForConnectionAsync(cancellationToken).ConfigureAwait(false);
                var connected = pipe;
                pipe = null;
                _ = Task.Run(() => ServeAsync(connected, cancellationToken), CancellationToken.None);
            }
            catch (OperationCanceledException)
            {
                return;
            }
            catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
            {
                // 对方刚连上就断开，或管道名被占用：稍后再试
                await Task.Delay(500, CancellationToken.None).ConfigureAwait(false);
            }
            finally
            {
                if (pipe is not null)
                {
                    await pipe.DisposeAsync().ConfigureAwait(false);
                }
            }
        }
    }

    private async Task ServeAsync(NamedPipeServerStream pipe, CancellationToken shutdown)
    {
        await using var _ = pipe.ConfigureAwait(false);
        using var cts = CancellationTokenSource.CreateLinkedTokenSource(shutdown);
        try
        {
            PtyAttachRequest? request;
            using (var handshake = CancellationTokenSource.CreateLinkedTokenSource(shutdown))
            {
                handshake.CancelAfter(TimeSpan.FromSeconds(10));
                request = await PtyAttachProtocol.ReadLineAsync<PtyAttachRequest>(pipe, handshake.Token).ConfigureAwait(false);
            }
            if (request is null)
            {
                return;
            }
            var session = string.IsNullOrWhiteSpace(request.SessionId) ? null : _resolve(request.SessionId);
            if (session is null || session.HasExited)
            {
                await PtyAttachProtocol.WriteLineAsync(pipe, new PtyAttachReply(false, "会话不存在或已经结束"), cts.Token).ConfigureAwait(false);
                return;
            }
            await PtyAttachProtocol.WriteLineAsync(pipe, new PtyAttachReply(true), cts.Token).ConfigureAwait(false);
            var sessionId = request.SessionId!;
            IncrementActive(sessionId);
            try
            {
                await StreamAsync(pipe, session, request, cts).ConfigureAwait(false);
            }
            finally
            {
                DecrementActive(sessionId);
            }
        }
        catch (Exception ex) when (ex is IOException or OperationCanceledException or InvalidDataException or JsonException or InvalidOperationException)
        {
            // 客户端走了、发来坏数据或海印在退出：只断开这个客户端
        }
    }

    private static async Task StreamAsync(NamedPipeServerStream pipe, ConPtySession session, PtyAttachRequest request, CancellationTokenSource cts)
    {
        var queue = Channel.CreateUnbounded<ReadOnlyMemory<byte>>(new UnboundedChannelOptions { SingleReader = true });
        long backlog = 0;
        // 回调在会话的读线程上：只入队，绝不在这里写管道
        var (subscription, snapshot) = session.SubscribeOutput(chunk =>
        {
            if (Interlocked.Add(ref backlog, chunk.Length) > MaxBacklog)
            {
                queue.Writer.TryComplete(new IOException("终端接收太慢"));
                return;
            }
            queue.Writer.TryWrite(chunk);
        });
        using var __ = subscription;

        async Task PumpAsync()
        {
            await pipe.WriteAsync(PtyAttachProtocol.Encode(PtyFrameType.Data, snapshot), cts.Token).ConfigureAwait(false);
            await foreach (var chunk in queue.Reader.ReadAllAsync(cts.Token).ConfigureAwait(false))
            {
                Interlocked.Add(ref backlog, -chunk.Length);
                await pipe.WriteAsync(PtyAttachProtocol.Encode(PtyFrameType.Data, chunk.Span), cts.Token).ConfigureAwait(false);
            }
            await pipe.WriteAsync(PtyAttachProtocol.Encode(PtyFrameType.Exit), cts.Token).ConfigureAwait(false);
            await pipe.FlushAsync(cts.Token).ConfigureAwait(false);
        }

        async Task ReceiveAsync()
        {
            await session.RepaintAsync(PtyAttachProtocol.ClampSize(request.Cols), PtyAttachProtocol.ClampSize(request.Rows)).ConfigureAwait(false);
            while (await PtyAttachProtocol.ReadFrameAsync(pipe, cts.Token).ConfigureAwait(false) is { } frame)
            {
                switch (frame.Type)
                {
                    case PtyFrameType.Data:
                        session.WriteRaw(frame.Payload);
                        break;
                    case PtyFrameType.Resize:
                        var (cols, rows) = PtyAttachProtocol.DecodeResize(frame.Payload);
                        session.Resize(cols, rows);
                        break;
                    case PtyFrameType.Detach:
                        return;
                }
            }
        }

        async Task CompleteOnExitAsync()
        {
            await session.Exited.WaitAsync(cts.Token).ConfigureAwait(false);
            // 进程退出后伪终端里可能还有最后一段输出
            await Task.Delay(300, cts.Token).ConfigureAwait(false);
            queue.Writer.TryComplete();
        }

        var pump = PumpAsync();
        var receive = ReceiveAsync();
        var exit = CompleteOnExitAsync();
        var first = await Task.WhenAny(pump, receive).ConfigureAwait(false);
        if (first == receive && session.HasExited)
        {
            // 会话已结束导致写入失败：让退出通知发完
            await Task.WhenAny(pump, Task.Delay(TimeSpan.FromSeconds(2), cts.Token)).ConfigureAwait(false);
        }
        await cts.CancelAsync().ConfigureAwait(false);
        await Task.WhenAll(pump, receive, exit).ConfigureAwait(false);
    }

    private void IncrementActive(string sessionId)
    {
        lock (_clientsLock)
        {
            _activeClients[sessionId] = _activeClients.GetValueOrDefault(sessionId) + 1;
        }
    }

    private void DecrementActive(string sessionId)
    {
        lock (_clientsLock)
        {
            if (!_activeClients.TryGetValue(sessionId, out var count))
            {
                return;
            }
            if (count <= 1)
            {
                _activeClients.Remove(sessionId);
            }
            else
            {
                _activeClients[sessionId] = count - 1;
            }
        }
    }

    public void Dispose()
    {
        if (Interlocked.Exchange(ref _disposed, 1) != 0)
        {
            return;
        }
        _cts.Cancel();
        _cts.Dispose();
    }
}
