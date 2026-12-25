namespace Haiyin.Core.Transcripts;

/// <summary>向前翻一页的结果：<see cref="Lines"/> 是新读到的更早的行；<see cref="Following"/> 是紧接其后的一段已读行，
/// 只用来回填更早那页里工具调用的结果状态（调用在前一页、结果在后一页），不重复显示。</summary>
public sealed record TranscriptPage(IReadOnlyList<string> Lines, IReadOnlyList<string> Following);

/// <summary>
/// 会话 JSONL 尾部字节分页（W11，对齐 Mac 端 <c>SessionReader.page</c>）：
/// <list type="bullet">
/// <item>首次只读文件末尾最近 <see cref="PageSize"/> 字节，从完整换行处开始解析，超长会话也能秒开；</item>
/// <item>之后从 <see cref="EndOffset"/> 往后增量读新行（末尾半行留到下次）；文件变短视为重写，自动重置；</item>
/// <item>「加载更早记录」时从 <see cref="StartOffset"/> 往前再读一页，同样对齐到整行。</item>
/// </list>
/// 只读、共享打开，不妨碍 CLI 写入。
/// </summary>
public sealed class TranscriptPager(string path, int pageSize = TranscriptPager.DefaultPageSize)
{
    public const int DefaultPageSize = 512 * 1024;

    public string Path { get; } = path ?? throw new ArgumentNullException(nameof(path));

    public int PageSize { get; } = pageSize > 0 ? pageSize : throw new ArgumentOutOfRangeException(nameof(pageSize));

    /// <summary>已读区间起点（含）。大于 0 表示前面还有更早的记录。</summary>
    public long StartOffset { get; private set; }

    /// <summary>已读区间终点（不含），总在整行之后。</summary>
    public long EndOffset { get; private set; }

    /// <summary>还没读过任何内容。</summary>
    public bool IsFresh { get; private set; } = true;

    /// <summary>最近一次 <see cref="ReadNew"/> 发现文件被重写（变短），调用方应丢掉已解析内容，用这次返回的行重新开始。</summary>
    public bool WasReset { get; private set; }

    public bool HasEarlier => StartOffset > 0;

    /// <summary>
    /// 读新内容：第一次调用读尾部一页，之后只读追加的整行。文件变短时 <see cref="WasReset"/> 为 true 并重新读尾部一页。
    /// </summary>
    public IReadOnlyList<string> ReadNew()
    {
        WasReset = false;
        if (!File.Exists(Path))
        {
            return [];
        }
        using var stream = Open();
        var length = stream.Length;
        if (!IsFresh && length < EndOffset)
        {
            WasReset = true;
            IsFresh = true;
        }
        if (IsFresh)
        {
            IsFresh = false;
            return ReadTail(stream, length);
        }
        if (length == EndOffset)
        {
            return [];
        }
        var data = ReadRange(stream, EndOffset, length);
        var lastNewline = Array.LastIndexOf(data, (byte)'\n');
        if (lastNewline < 0)
        {
            return [];
        }
        EndOffset += lastNewline + 1;
        return TranscriptTail.SplitLines(data.AsSpan(0, lastNewline + 1));
    }

    /// <summary>往前多读一页（对齐到整行）；已经到文件开头返回空。</summary>
    public TranscriptPage ReadEarlier()
    {
        if (StartOffset <= 0 || !File.Exists(Path))
        {
            return new TranscriptPage([], []);
        }
        using var stream = Open();
        var oldStart = StartOffset;
        var newStart = AlignedStart(stream, Math.Max(0, oldStart - PageSize), oldStart);
        var lines = TranscriptTail.SplitLines(ReadRange(stream, newStart, oldStart));
        // 紧跟其后的一页已读内容，只用来回填工具结果
        var followingEnd = Math.Min(EndOffset, oldStart + PageSize);
        var following = ReadRange(stream, oldStart, followingEnd);
        var lastNewline = Array.LastIndexOf(following, (byte)'\n');
        StartOffset = newStart;
        return new TranscriptPage(lines, lastNewline < 0 ? [] : TranscriptTail.SplitLines(following.AsSpan(0, lastNewline + 1)));
    }

    private List<string> ReadTail(FileStream stream, long length)
    {
        var start = AlignedStart(stream, Math.Max(0, length - PageSize), length);
        var data = ReadRange(stream, start, length);
        var lastNewline = Array.LastIndexOf(data, (byte)'\n');
        StartOffset = start;
        if (lastNewline < 0)
        {
            EndOffset = start;
            return [];
        }
        EndOffset = start + lastNewline + 1;
        return TranscriptTail.SplitLines(data.AsSpan(0, lastNewline + 1));
    }

    /// <summary>
    /// 从 <paramref name="candidate"/> 起找到下一行的行首（<paramref name="candidate"/> 为 0 时就是 0）；
    /// 若到 <paramref name="limit"/> 之前都没有换行（单行比一页还长），就继续往前找，保证不从半行开始。
    /// </summary>
    private long AlignedStart(FileStream stream, long candidate, long limit)
    {
        if (candidate <= 0)
        {
            return 0;
        }
        // 前一个字节就是换行：candidate 本身就是行首
        var probe = ReadRange(stream, candidate - 1, limit);
        var nl = Array.IndexOf(probe, (byte)'\n');
        if (nl >= 0 && candidate + nl < limit)
        {
            return candidate + nl;
        }
        // 没有换行，或唯一的换行就是区间最后一个字节：这一段属于一条长行，往前找到这条长行的行首
        var end = candidate - 1;
        while (end > 0)
        {
            var from = Math.Max(0, end - PageSize);
            var chunk = ReadRange(stream, from, end);
            var last = Array.LastIndexOf(chunk, (byte)'\n');
            if (last >= 0)
            {
                return from + last + 1;
            }
            end = from;
        }
        return 0;
    }

    private FileStream Open() => new(Path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);

    private static byte[] ReadRange(FileStream stream, long start, long end)
    {
        var count = (int)Math.Max(0, end - start);
        var buffer = new byte[count];
        stream.Seek(start, SeekOrigin.Begin);
        var read = 0;
        while (read < count)
        {
            var n = stream.Read(buffer, read, count - read);
            if (n == 0)
            {
                break;
            }
            read += n;
        }
        return read == count ? buffer : buffer[..read];
    }
}
