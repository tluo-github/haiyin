using Haiyin.Core.Models;
using Haiyin.Core.Storage;

namespace Haiyin.Core.Transcripts;

/// <summary>
/// 扫描本机 Claude Code 与 agy 会话 JSONL，把每日 token 用量写进 <c>session_daily_tokens</c>（供 W02 上报总持）。
/// 只读会话文件；按（大小, 修改时间）跳过没变的文件；某文件变了就整份重算并只写有变化的行。
/// </summary>
public sealed class TokenUsageIndexer(DailyTokenStore store, string userProfile, TimeZoneInfo? timeZone = null)
{
    private readonly DailyTokenStore _store = store ?? throw new ArgumentNullException(nameof(store));
    private readonly string _userProfile = userProfile ?? throw new ArgumentNullException(nameof(userProfile));
    private readonly TimeZoneInfo _timeZone = timeZone ?? TimeZoneInfo.Local;
    private readonly Dictionary<string, (long Length, DateTime Modified)> _seen = new(StringComparer.OrdinalIgnoreCase);
    private readonly Lock _gate = new();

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
        var stamp = (info.Length, info.LastWriteTimeUtc);
        if (_seen.TryGetValue(file, out var last) && last == stamp)
        {
            return 0;
        }

        IReadOnlyList<string> lines;
        try
        {
            lines = new TranscriptTail(file).ReadNewLines();
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            return 0;
        }
        var result = TokenUsageParser.Parse(tool, lines, _timeZone);
        var rows = result.Daily.Select(d => new DailyTokenUsage
        {
            SessionFile = file,
            Day = d.Day,
            Project = result.Cwd ?? "",
            Model = d.Model,
            Source = tool.ToWire(),
            TokensIn = d.TokensIn,
            TokensOut = d.TokensOut,
            TokensCacheRead = d.TokensCacheRead,
            TokensCacheWrite = d.TokensCacheWrite,
            Requests = d.Requests,
        }).ToList();
        var changed = _store.ReplaceForFile(file, rows);
        _seen[file] = stamp;
        return changed;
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
