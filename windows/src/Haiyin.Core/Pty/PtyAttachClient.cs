using System.IO.Pipes;
using System.Text.Json;

namespace Haiyin.Core.Pty;

/// <summary>附着客户端的连接与收发（<c>haiyin.exe attach</c> 用；控制台模式切换在 CLI 里）。</summary>
public sealed class PtyAttachClient : IDisposable
{
    private readonly NamedPipeClientStream _pipe;
    private readonly SemaphoreSlim _write = new(1, 1);

    private PtyAttachClient(NamedPipeClientStream pipe) => _pipe = pipe;

    /// <summary>连接并握手；失败抛 <see cref="InvalidOperationException"/>，消息可直接给用户看。</summary>
    public static async Task<PtyAttachClient> ConnectAsync(string pipeName, string sessionId, int cols, int rows, TimeSpan timeout, CancellationToken cancellationToken = default)
    {
        var pipe = new NamedPipeClientStream(".", pipeName, PipeDirection.InOut, PipeOptions.Asynchronous | PipeOptions.CurrentUserOnly);
        try
        {
            using var cts = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
            cts.CancelAfter(timeout);
            await pipe.ConnectAsync(cts.Token).ConfigureAwait(false);
            await PtyAttachProtocol.WriteLineAsync(pipe, new PtyAttachRequest(sessionId, cols, rows), cts.Token).ConfigureAwait(false);
            var reply = await PtyAttachProtocol.ReadLineAsync<PtyAttachReply>(pipe, cts.Token).ConfigureAwait(false);
            if (reply is not { Ok: true })
            {
                throw new InvalidOperationException(reply?.Error ?? "海印没有回应");
            }
            return new PtyAttachClient(pipe);
        }
        catch (Exception ex)
        {
            await pipe.DisposeAsync().ConfigureAwait(false);
            if (ex is OperationCanceledException && !cancellationToken.IsCancellationRequested)
            {
                throw new InvalidOperationException("连不上海印：请确认海印正在运行", ex);
            }
            if (ex is IOException or UnauthorizedAccessException or JsonException or InvalidDataException)
            {
                throw new InvalidOperationException("连不上海印：" + ex.Message, ex);
            }
            throw;
        }
    }

    /// <summary>读下一帧；海印退出或断开时返回 null。</summary>
    public async Task<PtyFrame?> ReadAsync(CancellationToken cancellationToken = default)
    {
        try
        {
            return await PtyAttachProtocol.ReadFrameAsync(_pipe, cancellationToken).ConfigureAwait(false);
        }
        catch (IOException)
        {
            return null;
        }
    }

    public Task SendInputAsync(ReadOnlyMemory<byte> data) => SendAsync(PtyAttachProtocol.Encode(PtyFrameType.Data, data.Span));

    public Task ResizeAsync(int cols, int rows) => SendAsync(PtyAttachProtocol.EncodeResize(cols, rows));

    public Task DetachAsync() => SendAsync(PtyAttachProtocol.Encode(PtyFrameType.Detach));

    private async Task SendAsync(byte[] frame)
    {
        await _write.WaitAsync().ConfigureAwait(false);
        try
        {
            await _pipe.WriteAsync(frame).ConfigureAwait(false);
        }
        finally
        {
            _write.Release();
        }
    }

    public void Dispose()
    {
        _pipe.Dispose();
        _write.Dispose();
    }
}
