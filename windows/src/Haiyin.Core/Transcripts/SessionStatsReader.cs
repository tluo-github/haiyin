using System.Globalization;
using System.Text.Json;
using Haiyin.Core.Hooks;
using Haiyin.Core.Models;

namespace Haiyin.Core.Transcripts;

/// <summary>单个会话的概览（W18）。</summary>
/// <param name="Model">最后一条 AI 回复用的模型。</param>
/// <param name="ContextTokens">最近一轮上下文占用（输入 + 缓存读 + 缓存写）。</param>
/// <param name="ReasoningTokens">推理 token，已包含在输出里，不重复计入合计。</param>
/// <param name="Steps">最近一次步骤计划（与对话区共用）。</param>
public sealed record SessionStatsSnapshot(
    string? Model,
    long ContextTokens,
    long InputTokens,
    long OutputTokens,
    long CacheReadTokens,
    long CacheWriteTokens,
    long ReasoningTokens,
    DateTimeOffset? StartedAt,
    DateTimeOffset? LastAt,
    SessionStepPlan? Steps)
{
    public long TotalTokens => InputTokens + OutputTokens + CacheReadTokens + CacheWriteTokens;

    /// <summary>会话时长：工作中算到现在，否则算到最后一次活动。</summary>
    public TimeSpan? Duration(bool working, DateTimeOffset now) =>
        StartedAt is { } start && (working ? now : LastAt ?? now) - start is var d && d >= TimeSpan.Zero ? d : null;

    /// <summary>时长文字：<c>45s</c>、<c>12m</c>、<c>3h 5m</c>（与 Mac 端一致）。</summary>
    public static string FormatDuration(TimeSpan duration)
    {
        var total = (long)Math.Max(0, duration.TotalSeconds);
        return total switch
        {
            < 60 => $"{total}s",
            < 3600 => $"{total / 60}m",
            _ => total % 3600 / 60 is > 0 and var m ? $"{total / 3600}h {m}m" : $"{total / 3600}h",
        };
    }
}

/// <summary>
/// 读整份会话文件得出 <see cref="SessionStatsSnapshot"/>。用量规则与 <see cref="TokenUsageIndexer"/> 共用 <see cref="TokenUsageParser"/>。
/// 大小与修改时间没变直接返回缓存；只是变长就从上次位置续读；变短或原地重写才整份重读。
/// 分块读、只读共享打开，线程安全；首次读大文件较慢，应放后台线程。
/// </summary>
public sealed class SessionStatsReader(int capacity = 8)
{
    private const int ChunkSize = 1024 * 1024;

    private readonly Dictionary<string, State> _states = new(StringComparer.OrdinalIgnoreCase);
    private readonly Lock _gate = new();
    private long _clock;

    /// <summary>累计实际读取的字节数（测试与排查用）。</summary>
    public long BytesRead { get; private set; }

    /// <summary>读取概览；文件不存在或暂时读不了返回 null。</summary>
    public SessionStatsSnapshot? Read(string path, SessionTool tool)
    {
        ArgumentNullException.ThrowIfNull(path);
        lock (_gate)
        {
            try
            {
                var info = new FileInfo(path);
                if (!info.Exists)
                {
                    return null;
                }
                var (length, mtime) = (info.Length, info.LastWriteTimeUtc.Ticks);
                if (!_states.TryGetValue(path, out var state) || state.Tool != tool || length < state.Size ||
                    (length == state.Size && mtime != state.Mtime))
                {
                    _states[path] = state = new State(tool);
                }
                state.LastUsed = ++_clock;
                if (state.Snapshot is null || length != state.Size)
                {
                    ReadLines(path, state);
                    (state.Size, state.Mtime) = (length, mtime);
                    state.Snapshot = state.Build();
                }
                if (_states.Count > capacity)
                {
                    _states.Remove(_states.MinBy(s => s.Value.LastUsed).Key);
                }
                return state.Snapshot;
            }
            catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
            {
                return null;
            }
        }
    }

    /// <summary>从上次位置读到最后一个完整换行，逐行喂入；末尾半行留到下次。</summary>
    private void ReadLines(string path, State state)
    {
        using var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
        stream.Seek(state.Offset, SeekOrigin.Begin);
        var buffer = new byte[(int)Math.Clamp(stream.Length - state.Offset, 1, ChunkSize)];
        var filled = 0;
        while (true)
        {
            if (filled == buffer.Length)
            {
                // 单行比缓冲区还长
                Array.Resize(ref buffer, buffer.Length * 2);
            }
            var n = stream.Read(buffer, filled, buffer.Length - filled);
            if (n == 0)
            {
                return;
            }
            BytesRead += n;
            filled += n;
            var start = 0;
            int nl;
            while ((nl = Array.IndexOf(buffer, (byte)'\n', start, filled - start)) >= 0)
            {
                state.Feed(buffer.AsMemory(start, nl - start));
                start = nl + 1;
            }
            state.Offset += start;
            filled -= start;
            Buffer.BlockCopy(buffer, start, buffer, 0, filled);
        }
    }

    private sealed class State(SessionTool tool)
    {
        private readonly Dictionary<string, TokenUsageParser.Entry> _entries = new(StringComparer.Ordinal);
        private readonly SessionStepsExtractor _steps = new(tool);
        private int _anon;
        private string? _model;
        private TokenUsageParser.Entry? _context;
        private DateTimeOffset? _started;
        private DateTimeOffset? _last;

        public SessionTool Tool { get; } = tool;
        public long Size;
        public long Mtime;
        public long Offset;
        public long LastUsed;
        public SessionStatsSnapshot? Snapshot;

        public void Feed(ReadOnlyMemory<byte> line)
        {
            if (line.Span.Trim(" \r\t"u8).IsEmpty)
            {
                return;
            }
            try
            {
                using var doc = JsonDocument.Parse(line);
                if (doc.RootElement.ValueKind == JsonValueKind.Object)
                {
                    Feed(doc.RootElement);
                }
            }
            catch (JsonException)
            {
                // 坏行跳过。
            }
        }

        private void Feed(JsonElement o)
        {
            if (Time(o) is { } ts)
            {
                _started = _started is { } s && s <= ts ? s : ts;
                _last = _last is { } l && l >= ts ? l : ts;
            }
            _steps.Feed(o);
            if (TokenUsageParser.ParseLine(Tool, o) is not { } parsed)
            {
                return;
            }
            var key = parsed.Key ?? $"_anon_{++_anon}";
            if (!_entries.TryGetValue(key, out var entry))
            {
                _entries[key] = entry = new TokenUsageParser.Entry();
            }
            entry.Merge(parsed.Entry);
            // 子代理有自己的上下文和模型，只计入用量
            if (o.TryGetProperty("isSidechain", out var side) && side.ValueKind == JsonValueKind.True)
            {
                return;
            }
            if (parsed.Entry.Model.Length > 0)
            {
                _model = parsed.Entry.Model;
            }
            if (entry.In + entry.CacheRead + entry.CacheWrite > 0)
            {
                _context = entry;
            }
        }

        public SessionStatsSnapshot Build()
        {
            long input = 0, output = 0, cacheRead = 0, cacheWrite = 0, reasoning = 0;
            foreach (var e in _entries.Values)
            {
                input += e.In;
                output += e.Out;
                cacheRead += e.CacheRead;
                cacheWrite += e.CacheWrite;
                reasoning += e.Reasoning;
            }
            return new SessionStatsSnapshot(
                _model, _context is { } c ? c.In + c.CacheRead + c.CacheWrite : 0,
                input, output, cacheRead, cacheWrite, reasoning, _started, _last, _steps.Plan);
        }

        private static DateTimeOffset? Time(JsonElement o) =>
            DateTimeOffset.TryParse(HookParser.Str(o, "timestamp") ?? HookParser.Str(o, "created_at"),
                CultureInfo.InvariantCulture, DateTimeStyles.RoundtripKind, out var t) ? t : null;
    }
}
