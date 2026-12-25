using System.Buffers.Binary;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Haiyin.Core.Pty;

public enum PtyFrameType : byte
{
    /// <summary>原始终端字节：服务端→客户端是输出，客户端→服务端是键盘输入。</summary>
    Data = 0x01,
    /// <summary>客户端→服务端：窗口尺寸（<c>cols</c>、<c>rows</c> 各 2 字节大端）。</summary>
    Resize = 0x02,
    /// <summary>客户端→服务端：主动脱附（只断开，不停会话）。</summary>
    Detach = 0x03,
    /// <summary>服务端→客户端：会话已退出。</summary>
    Exit = 0x04,
}

public readonly record struct PtyFrame(PtyFrameType Type, byte[] Payload);

public sealed record PtyAttachRequest(string SessionId, int Cols, int Rows);

public sealed record PtyAttachReply(bool Ok, string? Error = null);

/// <summary>
/// 终端附着协议（W16，与 Mac 端 T225 同一套帧格式）：先一行 JSON 握手，成功后双向都是
/// <c>[type: 1 字节][length: uint32 大端][负载]</c>。
/// </summary>
public static class PtyAttachProtocol
{
    public const int HeaderSize = 5;
    /// <summary>单帧负载上限，防止坏数据让我们分配巨大内存。</summary>
    public const int MaxPayload = 1024 * 1024;
    private const int MaxLine = 4096;

    private static readonly JsonSerializerOptions Json = new(JsonSerializerDefaults.Web)
    {
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull,
        Encoder = System.Text.Encodings.Web.JavaScriptEncoder.UnsafeRelaxedJsonEscaping,
    };

    public static byte[] Encode(PtyFrameType type, ReadOnlySpan<byte> payload = default)
    {
        ArgumentOutOfRangeException.ThrowIfGreaterThan(payload.Length, MaxPayload);
        var frame = new byte[HeaderSize + payload.Length];
        frame[0] = (byte)type;
        BinaryPrimitives.WriteUInt32BigEndian(frame.AsSpan(1), (uint)payload.Length);
        payload.CopyTo(frame.AsSpan(HeaderSize));
        return frame;
    }

    public static byte[] EncodeResize(int cols, int rows)
    {
        Span<byte> payload = stackalloc byte[4];
        BinaryPrimitives.WriteInt16BigEndian(payload, ClampSize(cols));
        BinaryPrimitives.WriteInt16BigEndian(payload[2..], ClampSize(rows));
        return Encode(PtyFrameType.Resize, payload);
    }

    public static (short Cols, short Rows) DecodeResize(ReadOnlySpan<byte> payload)
    {
        if (payload.Length != 4)
        {
            throw new InvalidDataException("窗口尺寸帧长度不对");
        }
        return (ClampSize(BinaryPrimitives.ReadInt16BigEndian(payload)), ClampSize(BinaryPrimitives.ReadInt16BigEndian(payload[2..])));
    }

    public static short ClampSize(int value) => (short)Math.Clamp(value, 2, 1000);

    /// <summary>读一帧；对端在帧边界处断开返回 null，半帧断开或数据不合法抛异常。</summary>
    public static async Task<PtyFrame?> ReadFrameAsync(Stream stream, CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(stream);
        var header = new byte[HeaderSize];
        var read = await stream.ReadAtLeastAsync(header, HeaderSize, throwOnEndOfStream: false, cancellationToken).ConfigureAwait(false);
        if (read == 0)
        {
            return null;
        }
        if (read < HeaderSize)
        {
            throw new EndOfStreamException("终端附着连接中途断开");
        }
        var type = (PtyFrameType)header[0];
        var length = BinaryPrimitives.ReadUInt32BigEndian(header.AsSpan(1));
        if (type is < PtyFrameType.Data or > PtyFrameType.Exit || length > MaxPayload)
        {
            throw new InvalidDataException("终端附着数据不合法");
        }
        var payload = new byte[length];
        await stream.ReadExactlyAsync(payload, cancellationToken).ConfigureAwait(false);
        return new PtyFrame(type, payload);
    }

    public static async Task WriteLineAsync<T>(Stream stream, T message, CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(stream);
        await stream.WriteAsync(Encoding.UTF8.GetBytes(JsonSerializer.Serialize(message, Json) + "\n"), cancellationToken).ConfigureAwait(false);
        await stream.FlushAsync(cancellationToken).ConfigureAwait(false);
    }

    /// <summary>读握手的一行 JSON。逐字节读，避免把紧随其后的二进制帧一起吞掉。</summary>
    public static async Task<T?> ReadLineAsync<T>(Stream stream, CancellationToken cancellationToken = default)
        where T : class
    {
        ArgumentNullException.ThrowIfNull(stream);
        var line = new List<byte>(256);
        var one = new byte[1];
        while (await stream.ReadAsync(one, cancellationToken).ConfigureAwait(false) == 1)
        {
            if (one[0] == (byte)'\n')
            {
                return JsonSerializer.Deserialize<T>(line.ToArray(), Json);
            }
            line.Add(one[0]);
            if (line.Count > MaxLine)
            {
                throw new InvalidDataException("握手数据过长");
            }
        }
        return null;
    }
}
