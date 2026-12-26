using System.Text;

namespace Haiyin.Core.Hosting;

/// <summary>
/// 读取 agy 自己的启动日志（<c>~/.gemini/antigravity-cli/log/cli-*.log</c>，glog 格式）：
/// <list type="bullet">
/// <item>启动就绪判别（agy 收到首条消息前不发 SessionStart hook）；</item>
/// <item>/clear / /new / /reset 后提取最新会话 ID（<c>Streaming conversation</c> / <c>Created conversation</c>）。</item>
/// </list>
/// 全程只读、共享打开，绝不写日志也不碰终端屏幕。
/// </summary>
public static class AgyStartupLog
{
    public const string PidMarkerPrefix = "process with pid ";
    public const string ReadyMarker = "Experiments refreshed after login";
    public const string UserInputMarker = "HandleUserInput called with text: \"";
    public const string StreamingConversationMarker = "Streaming conversation ";
    public const string CreatedConversationMarker = "Created conversation ";
    public const int DefaultTailBytes = 64 * 1024;
    private const int PidScanLineLimit = 40;

    public static string DirectoryFor(string userProfile) => Path.Combine(userProfile, ".gemini", "antigravity-cli", "log");

    /// <summary>按 pid 找到该 agy 进程对应的 <c>cli-*.log</c>；找不到返回 null。</summary>
    public static string? FindLogFile(string logDirectory, int processId, DateTime startedUtc)
    {
        if (string.IsNullOrWhiteSpace(logDirectory) || !Directory.Exists(logDirectory))
        {
            return null;
        }
        var cutoff = startedUtc.AddSeconds(-5);
        try
        {
            foreach (var file in new DirectoryInfo(logDirectory).EnumerateFiles("cli-*.log")
                         .Where(f => f.CreationTimeUtc >= cutoff || f.LastWriteTimeUtc >= cutoff)
                         .OrderByDescending(f => f.LastWriteTimeUtc)
                         .ThenByDescending(f => f.CreationTimeUtc))
            {
                var head = ReadHeadLines(file.FullName, PidScanLineLimit);
                if (head is not null && ContainsExactPidMarker(head, processId))
                {
                    return file.FullName;
                }
            }
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            // 正在写或被清理，下次轮询再看
        }
        return null;
    }

    /// <summary>以共享只读方式读取日志文件末尾最多 <paramref name="maxBytes"/> 字节；读不到返回 null。</summary>
    public static string? ReadTail(string path, int maxBytes = DefaultTailBytes)
    {
        if (string.IsNullOrWhiteSpace(path) || maxBytes <= 0 || !File.Exists(path))
        {
            return null;
        }
        try
        {
            using var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
            if (stream.Length == 0)
            {
                return "";
            }
            var count = (int)Math.Min(stream.Length, maxBytes);
            stream.Seek(stream.Length - count, SeekOrigin.Begin);
            var buffer = new byte[count];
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
            return Encoding.UTF8.GetString(buffer, 0, read);
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            return null;
        }
    }

    /// <summary>
    /// 从日志文本中提取最新会话 ID：优先取最后一条 <c>Streaming conversation &lt;id&gt;</c>，
    /// 无则回退最后一条 <c>Created conversation &lt;id&gt;</c>（自动去掉尾部括号及附加信息，忽略用户输入行）。
    /// </summary>
    public static string? LatestConversationId(string? logText)
    {
        if (string.IsNullOrEmpty(logText))
        {
            return null;
        }
        string? lastStreaming = null;
        string? lastCreated = null;
        foreach (var rawLine in logText.Split(['\r', '\n'], StringSplitOptions.RemoveEmptyEntries))
        {
            if (rawLine.Contains(UserInputMarker, StringComparison.Ordinal))
            {
                continue;
            }
            if (ExtractConversationId(rawLine, StreamingConversationMarker) is { } streaming)
            {
                lastStreaming = streaming;
            }
            else if (ExtractConversationId(rawLine, CreatedConversationMarker) is { } created)
            {
                lastCreated = created;
            }
        }
        return lastStreaming ?? lastCreated;
    }

    /// <summary>取出日志里全部 <c>HandleUserInput called with text: "..."</c> 反转义后的原文（对齐 Mac AgyLog.receivedInputs）。</summary>
    public static IReadOnlyList<string> ReceivedInputs(string? logText)
    {
        if (string.IsNullOrEmpty(logText))
        {
            return [];
        }
        var results = new List<string>();
        foreach (var line in logText.Split(['\r', '\n'], StringSplitOptions.RemoveEmptyEntries))
        {
            var idx = line.IndexOf(UserInputMarker, StringComparison.Ordinal);
            if (idx < 0)
            {
                continue;
            }
            results.Add(UnescapeGoQuoted(line.AsSpan(idx + UserInputMarker.Length)));
        }
        return results;
    }

    /// <summary>判断收到的输入与投递原文是否匹配（去空白后比前 60 字符）。</summary>
    public static bool InputMatches(string received, string sent)
    {
        var a = received.Trim();
        var b = sent.Trim();
        if (a.Length == 0 || b.Length == 0)
        {
            return false;
        }
        var len = Math.Min(60, Math.Min(a.Length, b.Length));
        return a.AsSpan(0, len).SequenceEqual(b.AsSpan(0, len));
    }

    private static string UnescapeGoQuoted(ReadOnlySpan<char> slice)
    {
        var sb = new StringBuilder(slice.Length);
        for (var i = 0; i < slice.Length; i++)
        {
            var ch = slice[i];
            if (ch == '"')
            {
                break;
            }
            if (ch != '\\')
            {
                sb.Append(ch);
                continue;
            }
            if (++i >= slice.Length)
            {
                break;
            }
            switch (slice[i])
            {
                case 'n': sb.Append('\n'); break;
                case 'r': sb.Append('\r'); break;
                case 't': sb.Append('\t'); break;
                case '\\': sb.Append('\\'); break;
                case '"': sb.Append('"'); break;
                case 'u' when i + 4 < slice.Length
                    && int.TryParse(slice.Slice(i + 1, 4), System.Globalization.NumberStyles.HexNumber, System.Globalization.CultureInfo.InvariantCulture, out var u16):
                    sb.Append((char)u16);
                    i += 4;
                    break;
                default:
                    sb.Append(slice[i]);
                    break;
            }
        }
        return sb.ToString();
    }

    public static bool IsReady(string logDirectory, int processId, DateTime startedUtc)
    {
        var path = FindLogFile(logDirectory, processId, startedUtc);
        if (path is null)
        {
            return false;
        }
        return ReadTail(path, 256 * 1024) is { } text && HasReadyMarker(text);
    }

    internal static bool IsReadyLog(string text, int processId) =>
        ContainsExactPidMarker(text.Split(['\r', '\n'], StringSplitOptions.RemoveEmptyEntries), processId)
        && HasReadyMarker(text);

    private static bool HasReadyMarker(string text)
    {
        foreach (var line in text.Split(['\r', '\n'], StringSplitOptions.RemoveEmptyEntries))
        {
            if (!line.Contains(UserInputMarker, StringComparison.Ordinal)
                && line.Contains(ReadyMarker, StringComparison.Ordinal))
            {
                return true;
            }
        }
        return false;
    }

    private static string? ExtractConversationId(string line, string marker)
    {
        var index = line.IndexOf(marker, StringComparison.Ordinal);
        if (index < 0)
        {
            return null;
        }
        var rest = line.AsSpan(index + marker.Length);
        var paren = rest.IndexOf('(');
        if (paren >= 0)
        {
            rest = rest[..paren];
        }
        rest = rest.Trim();
        if (rest.IsEmpty)
        {
            return null;
        }
        var end = 0;
        while (end < rest.Length && !char.IsWhiteSpace(rest[end]))
        {
            end++;
        }
        return end == 0 ? null : rest[..end].ToString();
    }

    private static List<string>? ReadHeadLines(string path, int maxLines)
    {
        try
        {
            using var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
            using var reader = new StreamReader(stream, Encoding.UTF8);
            var lines = new List<string>(maxLines);
            while (lines.Count < maxLines && reader.ReadLine() is { } line)
            {
                lines.Add(line);
            }
            return lines;
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            return null;
        }
    }

    /// <summary>精确匹配 pid 数字边界，避免 pid 123 误命中 pid 1234。</summary>
    private static bool ContainsExactPidMarker(IEnumerable<string> lines, int processId)
    {
        var needle = PidMarkerPrefix + processId.ToString(System.Globalization.CultureInfo.InvariantCulture);
        foreach (var line in lines)
        {
            var start = 0;
            while (start < line.Length)
            {
                var idx = line.IndexOf(needle, start, StringComparison.Ordinal);
                if (idx < 0)
                {
                    break;
                }
                var after = idx + needle.Length;
                if (after >= line.Length || !char.IsAsciiDigit(line[after]))
                {
                    return true;
                }
                start = after;
            }
        }
        return false;
    }
}
