using System.Globalization;
using System.Text;
using System.Text.Encodings.Web;
using System.Text.Json;
using Haiyin.Core.Models;

namespace Haiyin.Core.Hooks;

/// <summary>
/// hook 本地存储：
/// <list type="bullet">
/// <item>写：<c>hooks\state\&lt;工具&gt;-&lt;会话ID&gt;.json</c>（先写临时文件再替换）与 <c>hooks\events-YYYYMMDD.jsonl</c>（追加）。</item>
/// <item>读：全部会话的最新快照。</item>
/// </list>
/// 只读写本机文件，绝不联网。
/// </summary>
public static class HookStore
{
    /// <summary>海印托管 CLI 时注入的环境变量：值为海印会话 id，用于把 hook 事件对回海印会话。</summary>
    public const string PaneIdEnvironmentVariable = "HAIYIN_PANE_ID";

    internal static readonly JsonSerializerOptions Json = new(JsonSerializerDefaults.Web)
    {
        Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping,
        DefaultIgnoreCondition = System.Text.Json.Serialization.JsonIgnoreCondition.WhenWritingNull,
    };

    public static string StateFilePath(HaiyinPaths paths, string tool, string sessionId)
    {
        ArgumentNullException.ThrowIfNull(paths);
        return Path.Combine(paths.HooksState, $"{tool}-{SafeFileName(sessionId)}.json");
    }

    public static string EventsFilePath(HaiyinPaths paths, DateTimeOffset now)
    {
        ArgumentNullException.ThrowIfNull(paths);
        return Path.Combine(paths.Hooks, $"events-{now.ToLocalTime().ToString("yyyyMMdd", CultureInfo.InvariantCulture)}.jsonl");
    }

    /// <summary>
    /// 供 <c>haiyin hook &lt;工具&gt;</c> 调用：解析、与上一份快照合并、落盘并追加事件行。
    /// 无效输入返回 null；I/O 异常由调用方吞掉（hook 必须静默）。
    /// </summary>
    public static HookStateRecord? Ingest(HaiyinPaths paths, SessionTool tool, ReadOnlySpan<byte> stdin, string? paneId, DateTimeOffset now)
    {
        ArgumentNullException.ThrowIfNull(paths);
        var parsed = HookParser.Parse(tool, stdin, paneId, now);
        if (parsed is null)
        {
            return null;
        }

        Directory.CreateDirectory(paths.HooksState);
        var statePath = StateFilePath(paths, parsed.Tool, parsed.SessionId);
        var record = parsed.MergeWith(ReadState(statePath));
        WriteAtomic(statePath, JsonSerializer.SerializeToUtf8Bytes(record, Json));

        var line = JsonSerializer.Serialize(HookEventLine.From(record), Json) + "\n";
        AppendWithRetry(EventsFilePath(paths, now), Encoding.UTF8.GetBytes(line));
        return record;
    }

    public static HookStateRecord? ReadState(string path)
    {
        try
        {
            return File.Exists(path) ? JsonSerializer.Deserialize<HookStateRecord>(File.ReadAllBytes(path), Json) : null;
        }
        catch (Exception ex) when (ex is IOException or JsonException or UnauthorizedAccessException)
        {
            return null;
        }
    }

    /// <summary>全部会话的最新快照（读不了的文件跳过）。</summary>
    public static IReadOnlyList<HookStateRecord> LoadStates(HaiyinPaths paths)
    {
        ArgumentNullException.ThrowIfNull(paths);
        if (!Directory.Exists(paths.HooksState))
        {
            return [];
        }
        return Directory.EnumerateFiles(paths.HooksState, "*.json")
            .Select(ReadState)
            .OfType<HookStateRecord>()
            .ToList();
    }

    /// <summary>某个海印会话（按 paneId）最新的一份快照。</summary>
    public static HookStateRecord? LatestForPane(IEnumerable<HookStateRecord> records, string paneId) =>
        records.Where(r => string.Equals(r.PaneId, paneId, StringComparison.Ordinal))
            .MaxBy(r => r.UpdatedAtEpoch);

    internal static string SafeFileName(string raw)
    {
        var invalid = Path.GetInvalidFileNameChars();
        var s = new string(raw.Select(c => invalid.Contains(c) ? '_' : c).ToArray()).Trim().TrimEnd('.');
        return s.Length == 0 || s.All(c => c == '.') ? "_" : s.Length > 120 ? s[..120] : s;
    }

    /// <summary>写临时文件再替换；并发 hook 撞上读者占用时稍等重试。</summary>
    private static void WriteAtomic(string path, byte[] content)
    {
        var temp = $"{path}.{Environment.ProcessId}.tmp";
        File.WriteAllBytes(temp, content);
        for (var attempt = 0; ; attempt++)
        {
            try
            {
                File.Move(temp, path, overwrite: true);
                return;
            }
            catch (Exception ex) when ((ex is IOException or UnauthorizedAccessException) && attempt < 10)
            {
                Thread.Sleep(15);
            }
        }
    }

    private static void AppendWithRetry(string path, byte[] line)
    {
        for (var attempt = 0; ; attempt++)
        {
            try
            {
                using var stream = new FileStream(path, FileMode.Append, FileAccess.Write, FileShare.ReadWrite | FileShare.Delete);
                stream.Write(line);
                return;
            }
            catch (IOException) when (attempt < 10)
            {
                Thread.Sleep(15);
            }
        }
    }
}
