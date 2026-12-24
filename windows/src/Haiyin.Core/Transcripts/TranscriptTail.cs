using System.Text;

namespace Haiyin.Core.Transcripts;

/// <summary>
/// 会话 JSONL 增量读取：记住已读字节偏移，只返回新增的完整行（末尾没换行的半行留到下次），
/// 兼容 CRLF / LF；文件被截短（重写）时从头再读。只读，共享打开不妨碍 CLI 写入。
/// </summary>
public sealed class TranscriptTail(string path)
{
    public string Path { get; } = path ?? throw new ArgumentNullException(nameof(path));

    public long Offset { get; private set; }

    /// <summary>文件被重写（变短）后为 true，调用方应清空已解析内容重新开始。</summary>
    public bool WasReset { get; private set; }

    public IReadOnlyList<string> ReadNewLines()
    {
        WasReset = false;
        if (!File.Exists(Path))
        {
            return [];
        }
        using var stream = new FileStream(Path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
        if (stream.Length < Offset)
        {
            Offset = 0;
            WasReset = true;
        }
        if (stream.Length == Offset)
        {
            return [];
        }

        stream.Seek(Offset, SeekOrigin.Begin);
        var buffer = new byte[stream.Length - Offset];
        var read = 0;
        while (read < buffer.Length)
        {
            var n = stream.Read(buffer, read, buffer.Length - read);
            if (n == 0)
            {
                break;
            }
            read += n;
        }

        var lastNewline = Array.LastIndexOf(buffer, (byte)'\n', read - 1);
        if (lastNewline < 0)
        {
            return [];
        }
        Offset += lastNewline + 1;
        return SplitLines(buffer.AsSpan(0, lastNewline + 1));
    }

    internal static List<string> SplitLines(ReadOnlySpan<byte> data)
    {
        var lines = new List<string>();
        while (!data.IsEmpty)
        {
            var nl = data.IndexOf((byte)'\n');
            var line = nl < 0 ? data : data[..nl];
            if (!line.IsEmpty && line[^1] == '\r')
            {
                line = line[..^1];
            }
            if (!line.IsEmpty)
            {
                lines.Add(Encoding.UTF8.GetString(line));
            }
            data = nl < 0 ? [] : data[(nl + 1)..];
        }
        return lines;
    }
}
