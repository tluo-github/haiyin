using Haiyin.Core.Models;
using Haiyin.Core.Storage;

namespace Haiyin.Core.Transcripts;

/// <summary>
/// 扫描本机 Claude Code 与 agy 会话 JSONL，把每日 token 用量写进 <c>session_daily_tokens</c>（供 W02 上报总持）。
/// 只读会话文件。W11 起按字节偏移增量续读：大小与修改时间都没变就跳过（重启后也成立，进度存在 <c>session_file_offsets</c>）；
/// 只是变长了就从上次的偏移读新增的整行，按 id 去重后把增量累加进库；文件变短或原地重写才整份重算。
/// </summary>
public sealed class TokenUsageIndexer(DailyTokenStore store, string userProfile, TimeZoneInfo? timeZone = null, SessionFileOffsetStore? offsets = null)
{
    private readonly DailyTokenStore _store = store ?? throw new ArgumentNullException(nameof(store));
    private readonly string _userProfile = userProfile ?? throw new ArgumentNullException(nameof(userProfile));
    private readonly TimeZoneInfo _timeZone = timeZone ?? TimeZoneInfo.Local;
    private readonly SessionFileOffsetStore? _offsets = offsets;
    private readonly Dictionary<string, SessionFileOffset> _memory = new(StringComparer.OrdinalIgnoreCase);
    private readonly Lock _gate = new();

    /// <summary>最近一次 <see cref="IndexFile"/> / <see cref="IndexChanged"/> 实际读取的字节数（测试与排查用）。</summary>
    public long LastBytesRead { get; private set; }

    public string ClaudeProjectsDir => Path.Combine(_userProfile, ".claude", "projects");

    public string AgyBrainDir => Path.Combine(_userProfile, ".gemini", "antigravity-cli", "brain");

    /// <summary>本机全部会话文件：Claude 为 projects 下所有 *.jsonl（含子代理）；agy 为每个会话的 transcript_full.jsonl（没有则 transcript.jsonl）。</summary>
    public IEnumerable<(string File, SessionTool Tool)> DiscoverFiles()
    {
        if (Directory.Exists(ClaudeProjectsDir))
        {
            foreach (var file in SafeEnumerate(ClaudeProjectsDir, "*.jsonl", SearchOption.AllDirectories))
            {
                yield return (file, SessionTool.Claude);
            }
        }
        if (Directory.Exists(AgyBrainDir))
        {
            foreach (var dir in SafeEnumerateDirectories(AgyBrainDir))
            {
                var logs = Path.Combine(dir, ".system_generated", "logs");
                var full = Path.Combine(logs, "transcript_full.jsonl");
                var plain = Path.Combine(logs, "transcript.jsonl");
                if (File.Exists(full))
                {
                    yield return (full, SessionTool.Agy);
                }
                else if (File.Exists(plain))
                {
                    yield return (plain, SessionTool.Agy);
                }
            }
        }
    }

    /// <summary>扫一遍，返回有改动的行数。可在后台线程调用；同一时间只跑一次。</summary>
    public int IndexChanged()
    {
        lock (_gate)
        {
            var changed = 0;
            foreach (var (file, tool) in DiscoverFiles())
            {
                changed += IndexFileLocked(file, tool);
            }
            return changed;
        }
    }

    /// <summary>只重算一个文件（会话刚结束一轮时用）。</summary>
    public int IndexFile(string file, SessionTool tool)
    {
        lock (_gate)
        {
            return IndexFileLocked(file, tool);
        }
    }

    private int IndexFileLocked(string file, SessionTool tool)
    {
        FileInfo info;
        try
        {
            info = new FileInfo(file);
            if (!info.Exists)
            {
                return 0;
            }
        }
        catch (IOException)
        {
            return 0;
        }
        var length = info.Length;
        var mtime = info.LastWriteTimeUtc.Ticks;
        var previous = LoadOffset(file);
        if (previous is not null && previous.FileSize == length && previous.MtimeTicks == mtime)
        {
            return 0;
        }
        // 只是变长了：从上次偏移续读；变短或同样大小却改过（原地重写）就整份重算
        var incremental = previous is not null && length > previous.FileSize && previous.Offset <= length;
        var start = incremental ? previous!.Offset : 0;

        IReadOnlyList<string> lines;
        long consumed;
        try
        {
            (lines, consumed) = ReadLines(file, start);
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            return 0;
        }
        LastBytesRead += consumed;

        var result = TokenUsageParser.ParseIncremental(tool, lines, _timeZone, incremental ? previous!.Tail : null);
        var project = (incremental ? previous!.Project : null) ?? result.Cwd ?? "";
        var rows = new Dictionary<(string Day, string Model), DailyTokenUsage>();
        if (incremental)
        {
            foreach (var row in _store.ListForFile(file))
            {
                rows[(row.Day, row.Model)] = row;
            }
        }
        foreach (var d in result.Daily)
        {
            var key = (d.Day, d.Model);
            var baseRow = rows.TryGetValue(key, out var old) ? old : new DailyTokenUsage
            {
                SessionFile = file,
                Day = d.Day,
                Model = d.Model,
                Source = tool.ToWire(),
            };
            rows[key] = baseRow with
            {
                Project = project,
                TokensIn = baseRow.TokensIn + d.TokensIn,
                TokensOut = baseRow.TokensOut + d.TokensOut,
                TokensCacheRead = baseRow.TokensCacheRead + d.TokensCacheRead,
                TokensCacheWrite = baseRow.TokensCacheWrite + d.TokensCacheWrite,
                Requests = baseRow.Requests + d.Requests,
            };
        }
        var changed = incremental && result.Daily.Count == 0 ? 0 : _store.ReplaceForFile(file, rows.Values.ToList());
        SaveOffset(new SessionFileOffset(file, start + consumed, length, mtime, result.Tail, project.Length == 0 ? null : project));
        return changed;
    }

    /// <summary>读本轮测量前先清零。</summary>
    public void ResetCounters() => LastBytesRead = 0;

    private SessionFileOffset? LoadOffset(string file)
    {
        if (_memory.TryGetValue(file, out var cached))
        {
            return cached;
        }
        var stored = _offsets?.Get(file);
        if (stored is not null)
        {
            _memory[file] = stored;
        }
        return stored;
    }

    private void SaveOffset(SessionFileOffset offset)
    {
        _memory[offset.FilePath] = offset;
        _offsets?.Save(offset);
    }

    /// <summary>从 <paramref name="start"/> 读到最后一个完整换行；返回行与消耗的字节数（末尾半行不算）。</summary>
    private static (IReadOnlyList<string> Lines, long Consumed) ReadLines(string file, long start)
    {
        using var stream = new FileStream(file, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
        if (start >= stream.Length)
        {
            return ([], 0);
        }
        stream.Seek(start, SeekOrigin.Begin);
        var buffer = new byte[stream.Length - start];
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
        var lastNewline = read == 0 ? -1 : Array.LastIndexOf(buffer, (byte)'\n', read - 1);
        return lastNewline < 0 ? ([], 0) : (TranscriptTail.SplitLines(buffer.AsSpan(0, lastNewline + 1)), lastNewline + 1);
    }

    private static List<string> SafeEnumerate(string dir, string pattern, SearchOption option)
    {
        try
        {
            return Directory.EnumerateFiles(dir, pattern, new EnumerationOptions
            {
                RecurseSubdirectories = option == SearchOption.AllDirectories,
                IgnoreInaccessible = true,
            }).ToList();
        }
        catch (IOException)
        {
            return [];
        }
    }

    private static List<string> SafeEnumerateDirectories(string dir)
    {
        try
        {
            return Directory.EnumerateDirectories(dir, "*", new EnumerationOptions { IgnoreInaccessible = true }).ToList();
        }
        catch (IOException)
        {
            return [];
        }
    }
}
