using System.Globalization;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.RegularExpressions;

namespace Haiyin.Core.WeChat;

/// <summary>微信流一个聊天的导出文件夹：<c>&lt;根目录&gt;\&lt;聊天名&gt;\&lt;聊天名&gt;.md</c> + 附件。</summary>
public sealed record WeChatChatFolder(string Chat, string Directory, string MarkdownPath, IReadOnlyList<string> Attachments, long MarkdownBytes, DateTime LastWriteUtc)
{
    /// <summary>交给 AI 的全部文件：md 在前，附件在后。</summary>
    public IReadOnlyList<string> AllFiles => [MarkdownPath, .. Attachments];
}

/// <summary>微信流 <c>--meta</c>：<c>{"chat","timeRange":{"start","end"},"senders":[],"messageCount"}</c>，字段都可缺。</summary>
public sealed record WeChatMeta
{
    public string? Chat { get; init; }
    public WeChatTimeRange? TimeRange { get; init; }
    public IReadOnlyList<string>? Senders { get; init; }
    public int? MessageCount { get; init; }

    private static readonly JsonSerializerOptions Json = new(JsonSerializerDefaults.Web) { NumberHandling = JsonNumberHandling.AllowReadingFromString };

    public static WeChatMeta? TryLoad(string? path)
    {
        if (string.IsNullOrWhiteSpace(path) || !File.Exists(path))
        {
            return null;
        }
        try
        {
            return JsonSerializer.Deserialize<WeChatMeta>(File.ReadAllText(path), Json);
        }
        catch (Exception ex) when (ex is JsonException or IOException)
        {
            return null;
        }
    }
}

public sealed record WeChatTimeRange(string? Start, string? End);

/// <summary>本次相对上次的增量。</summary>
public sealed record WeChatSlice(
    bool IsFull,
    long NewOffset,
    int TotalMessages,
    int MessageCount,
    DateTimeOffset? Start,
    DateTimeOffset? End,
    IReadOnlyList<string> NewAttachments)
{
    public bool HasNews => MessageCount > 0 || NewAttachments.Count > 0;
}

/// <summary>
/// 微信流收件（对齐 Mac 端 T52 / T54 / T59 / T71）：扫描聊天文件夹、计算增量、拼开场 / 续聊话术、
/// 判断材料要不要复制（只有临时目录里的才复制，长期目录里的留在原处）。
/// </summary>
public static partial class WeChatInbox
{
    public const string FolderName = "微信流";

    public static string DefaultRoot => Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.MyDocuments), FolderName);

    /// <summary>扫描根目录下每个含 .md 的子文件夹（优先 <c>&lt;文件夹名&gt;.md</c>），最近更新的在前。</summary>
    public static IReadOnlyList<WeChatChatFolder> Scan(string root)
    {
        if (!System.IO.Directory.Exists(root))
        {
            return [];
        }
        var result = new List<WeChatChatFolder>();
        foreach (var dir in System.IO.Directory.EnumerateDirectories(root))
        {
            if (Describe(dir) is { } folder)
            {
                result.Add(folder);
            }
        }
        return result.OrderByDescending(f => f.LastWriteUtc).ToList();
    }

    /// <summary>描述一个聊天文件夹；没有 .md 返回 null。</summary>
    public static WeChatChatFolder? Describe(string dir)
    {
        if (!System.IO.Directory.Exists(dir))
        {
            return null;
        }
        var name = Path.GetFileName(Path.TrimEndingDirectorySeparator(dir));
        var preferred = Path.Combine(dir, name + ".md");
        var md = File.Exists(preferred)
            ? preferred
            : System.IO.Directory.EnumerateFiles(dir, "*.md").Order(StringComparer.OrdinalIgnoreCase).FirstOrDefault();
        if (md is null)
        {
            return null;
        }
        var attachments = System.IO.Directory.EnumerateFiles(dir, "*", SearchOption.AllDirectories)
            .Where(f => !string.Equals(f, md, StringComparison.OrdinalIgnoreCase) && !IsHidden(f))
            .Order(StringComparer.OrdinalIgnoreCase)
            .ToList();
        var info = new FileInfo(md);
        var lastWrite = attachments.Select(File.GetLastWriteTimeUtc).Append(info.LastWriteTimeUtc).Max();
        return new WeChatChatFolder(Path.GetFileNameWithoutExtension(md), dir, md, attachments, info.Length, lastWrite);
    }

    /// <summary>由交来的一批文件推出聊天文件夹（取第一个 .md 所在目录）。</summary>
    public static string? ChatDirectoryOf(IEnumerable<string> files) =>
        files.FirstOrDefault(f => f.EndsWith(".md", StringComparison.OrdinalIgnoreCase)) is { } md ? Path.GetDirectoryName(Path.GetFullPath(md)) : null;

    private static bool IsHidden(string path)
    {
        var name = Path.GetFileName(path);
        return name.StartsWith('.') || name.Equals("desktop.ini", StringComparison.OrdinalIgnoreCase) || name.Equals("Thumbs.db", StringComparison.OrdinalIgnoreCase);
    }

    // ---------------- 增量切片 ----------------

    /// <summary>
    /// 纯函数：算本次相对上次交付的增量。
    /// 主要按「已交付消息条数」切：微信流每次合并会改 md 前部（front matter 的 exported / messages、
    /// 补红包实际金额），字节偏移不可靠；消息头 <c>**发送人** · yyyy-MM-dd HH:mm</c> 的条数只随新消息增长。
    /// 没有消息头（不是微信流格式）时才退回字节偏移，且偏移落在 UTF-8 字符中间时按全量处理。
    /// 没有记忆、消息条数变少、文件变短（被重写）都回退为全量。
    /// </summary>
    public static WeChatSlice Slice(byte[] markdown, long? previousOffset, int? previousMessageCount, IReadOnlyCollection<string> previousFiles, IReadOnlyList<string> currentAttachments, TimeZoneInfo? timeZone = null)
    {
        ArgumentNullException.ThrowIfNull(markdown);
        ArgumentNullException.ThrowIfNull(previousFiles);
        ArgumentNullException.ThrowIfNull(currentAttachments);
        var zone = timeZone ?? TimeZoneInfo.Local;
        var all = MessageHeaderRegex().Matches(Encoding.UTF8.GetString(markdown)).ToList();

        bool full;
        IEnumerable<Match> fresh;
        if (previousMessageCount is { } count && all.Count > 0)
        {
            full = count > all.Count;
            fresh = full ? all : all.Skip(count);
        }
        else if (previousOffset is { } offset && offset >= 0 && offset <= markdown.Length
                 && (offset == markdown.Length || (markdown[offset] & 0xC0) != 0x80))
        {
            full = false;
            fresh = MessageHeaderRegex().Matches(Encoding.UTF8.GetString(markdown, (int)offset, markdown.Length - (int)offset));
        }
        else
        {
            full = true;
            fresh = all;
        }

        var times = new List<DateTimeOffset>();
        var newCount = 0;
        foreach (var m in fresh)
        {
            newCount++;
            if (DateTime.TryParseExact(m.Groups["time"].Value, "yyyy-MM-dd HH:mm", CultureInfo.InvariantCulture, DateTimeStyles.None, out var local))
            {
                times.Add(new DateTimeOffset(local, zone.GetUtcOffset(local)));
            }
        }

        var known = full ? new HashSet<string>(StringComparer.OrdinalIgnoreCase) : previousFiles.Select(Normalize).ToHashSet(StringComparer.OrdinalIgnoreCase);
        var newAttachments = currentAttachments.Where(a => !known.Contains(Normalize(a))).ToList();
        return new WeChatSlice(full, markdown.Length, all.Count, newCount, times.Count > 0 ? times.Min() : null, times.Count > 0 ? times.Max() : null, newAttachments);
    }

    private static string Normalize(string path) => Path.TrimEndingDirectorySeparator(Path.GetFullPath(path));

    // ---------------- 话术 ----------------

    /// <summary>开新会话的开场消息：聊天记录 md + 附件清单（+ 技能前缀、meta 摘要）。</summary>
    public static string FirstPrompt(string chat, WeChatChatFolder folder, WeChatSlice slice, WeChatMeta? meta, string? skillId, string? workspace)
    {
        ArgumentNullException.ThrowIfNull(folder);
        ArgumentNullException.ThrowIfNull(slice);
        var parts = new List<string>();
        if (!string.IsNullOrWhiteSpace(skillId))
        {
            parts.Add($"请使用以下技能：{skillId}。");
        }
        var count = meta?.MessageCount ?? slice.MessageCount;
        var range = FormatRange(Parse(meta?.TimeRange?.Start) ?? slice.Start, Parse(meta?.TimeRange?.End) ?? slice.End);
        var summary = count > 0 ? $"（共 {count} 条消息{(range is null ? "" : "，" + range)}）" : "";
        parts.Add($"请阅读微信流导出的聊天记录「{chat}」{summary}：{Fence(Display(folder.MarkdownPath, workspace))}");
        if (folder.Attachments.Count > 0)
        {
            parts.Add("附件：" + string.Join("、", folder.Attachments.Select(a => Fence(Display(a, workspace)))));
        }
        if (meta?.Senders is { Count: > 0 } senders)
        {
            parts.Add("发言人：" + string.Join("、", senders));
        }
        return string.Join("\n\n", parts);
    }

    /// <summary>续聊话术（同 Mac 端 T71）：只告知新增消息段与新增附件，不让 AI 重读旧内容。</summary>
    public static string ContinuationPrompt(string chat, WeChatChatFolder folder, WeChatSlice slice, WeChatMeta? meta, string? workspace)
    {
        ArgumentNullException.ThrowIfNull(folder);
        ArgumentNullException.ThrowIfNull(slice);
        var md = Fence(Display(folder.MarkdownPath, workspace));
        var count = meta?.MessageCount ?? (slice.MessageCount > 0 ? slice.MessageCount : (int?)null);
        var range = FormatRange(Parse(meta?.TimeRange?.Start) ?? slice.Start, Parse(meta?.TimeRange?.End) ?? slice.End);

        var clauses = new List<string>();
        if (count is { } n)
        {
            clauses.Add($"新增 {n} 条消息{(range is null ? "" : $"（{range}）")}，在 {md} 末尾");
        }
        else if (range is not null)
        {
            clauses.Add($"新增消息（{range}），在 {md} 末尾");
        }
        else if (!slice.IsFull)
        {
            clauses.Add($"新消息已追加在 {md} 末尾");
        }
        if (slice.NewAttachments.Count > 0)
        {
            clauses.Add("新增附件：" + string.Join("、", slice.NewAttachments.Select(a => Display(a, workspace))));
        }
        var detail = string.Join("；", clauses);
        return detail.Length == 0
            ? $"{chat} 有新材料。接着前面的处理，不用重读旧内容。"
            : $"{chat} 有新材料：{detail}。接着前面的处理，不用重读旧内容。";
    }

    /// <summary>时间段：同一天「2026年12月24日 09:00～10:30」，同一年「12月24日 09:00～12月25日 08:00」。</summary>
    public static string? FormatRange(DateTimeOffset? start, DateTimeOffset? end)
    {
        if (start is null && end is null)
        {
            return null;
        }
        var s = (start ?? end)!.Value;
        var e = (end ?? start)!.Value;
        var full = new CultureInfo("zh-CN");
        string F(DateTimeOffset t, string fmt) => t.ToString(fmt, full);
        if (s == e)
        {
            return F(s, "yyyy年M月d日 HH:mm");
        }
        if (s.Date == e.Date)
        {
            return $"{F(s, "yyyy年M月d日 HH:mm")}～{F(e, "HH:mm")}";
        }
        return s.Year == e.Year
            ? $"{F(s, "M月d日 HH:mm")}～{F(e, "M月d日 HH:mm")}"
            : $"{F(s, "yyyy年M月d日 HH:mm")}～{F(e, "yyyy年M月d日 HH:mm")}";
    }

    private static DateTimeOffset? Parse(string? iso) =>
        DateTimeOffset.TryParse(iso, CultureInfo.InvariantCulture, DateTimeStyles.AssumeLocal, out var t) ? t : null;

    /// <summary>在工作目录内的路径显示为相对路径，否则显示完整路径。</summary>
    private static string Display(string path, string? workspace)
    {
        var full = Path.GetFullPath(path);
        if (!string.IsNullOrEmpty(workspace))
        {
            var root = Path.TrimEndingDirectorySeparator(Path.GetFullPath(workspace)) + Path.DirectorySeparatorChar;
            if (full.StartsWith(root, StringComparison.OrdinalIgnoreCase))
            {
                return full[root.Length..];
            }
        }
        return full;
    }

    private static string Fence(string text) => Transcripts.Attachments.CodeSpan(text);

    // ---------------- 交给谁 ----------------

    /// <summary>
    /// 同一聊天的已有会话（记过聊天名、工作目录就是聊天文件夹、或是群名记忆里的会话），最近活跃的在前。
    /// </summary>
    public static IReadOnlyList<Models.Session> SameChatSessions(string chat, string? chatDirectory, WeChatMemory? memory, IEnumerable<Models.Session> sessions)
    {
        ArgumentNullException.ThrowIfNull(sessions);
        var dir = string.IsNullOrEmpty(chatDirectory) ? null : Normalize(chatDirectory);
        return sessions
            .Where(s => string.Equals(s.WechatChatName, chat, StringComparison.Ordinal)
                || (dir is not null && string.Equals(Normalize(s.Cwd), dir, StringComparison.OrdinalIgnoreCase))
                || (memory?.SessionId is { } id && s.Id == id))
            .OrderByDescending(s => s.UpdatedAt)
            .ToList();
    }

    /// <summary>默认技能与来源：请求指定（specified）→ 群名记忆（memory）→ 交给 AI 自己选（auto）。</summary>
    public static (string? Skill, string Source) DefaultSkill(string? requested, WeChatMemory? memory, Func<string, bool> exists)
    {
        ArgumentNullException.ThrowIfNull(exists);
        if (!string.IsNullOrWhiteSpace(requested) && exists(requested))
        {
            return (requested, "specified");
        }
        if (memory?.SkillId is { } remembered && exists(remembered))
        {
            return (remembered, "memory");
        }
        return (null, "auto");
    }

    // ---------------- 材料：临时目录复制，长期目录留原处 ----------------

    /// <summary>是否在系统临时目录下（%TEMP%、%TMP%、Windows\Temp、LocalAppData\Temp）。</summary>
    public static bool IsTemporary(string path, IEnumerable<string>? tempRoots = null)
    {
        var full = Normalize(path) + Path.DirectorySeparatorChar;
        var roots = tempRoots ?? DefaultTempRoots();
        return roots.Where(r => !string.IsNullOrWhiteSpace(r))
            .Select(r => Normalize(r) + Path.DirectorySeparatorChar)
            .Any(r => full.StartsWith(r, StringComparison.OrdinalIgnoreCase));
    }

    public static IEnumerable<string> DefaultTempRoots() =>
    [
        Path.GetTempPath(),
        Environment.GetEnvironmentVariable("TEMP") ?? "",
        Environment.GetEnvironmentVariable("TMP") ?? "",
        Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), "Temp"),
        Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Temp"),
    ];

    /// <summary>
    /// 临时目录里的文件复制到 <c>inboxRoot\&lt;时间&gt;-&lt;聊天名&gt;\</c>（保持相对结构），其余原样返回。
    /// 返回实际交给 AI 的路径。
    /// </summary>
    public static IReadOnlyList<string> PrepareMaterials(IReadOnlyList<string> files, string chat, string inboxRoot, DateTimeOffset now, IEnumerable<string>? tempRoots = null)
    {
        ArgumentNullException.ThrowIfNull(files);
        var roots = (tempRoots ?? DefaultTempRoots()).ToList();
        if (!files.Any(f => IsTemporary(f, roots)))
        {
            return files.Select(Path.GetFullPath).ToList();
        }
        var target = Path.Combine(inboxRoot, $"{now.ToLocalTime().ToString("yyyyMMdd-HHmmss", CultureInfo.InvariantCulture)}-{SafeName(chat)}");
        var baseDir = ChatDirectoryOf(files) ?? Path.GetDirectoryName(Path.GetFullPath(files[0]))!;
        var result = new List<string>();
        foreach (var file in files)
        {
            var full = Path.GetFullPath(file);
            if (!IsTemporary(full, roots))
            {
                result.Add(full);
                continue;
            }
            var relative = full.StartsWith(Path.TrimEndingDirectorySeparator(baseDir) + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase)
                ? Path.GetRelativePath(baseDir, full)
                : Path.GetFileName(full);
            var dest = Path.Combine(target, relative);
            if (System.IO.Directory.Exists(full))
            {
                CopyDirectory(full, dest);
            }
            else
            {
                System.IO.Directory.CreateDirectory(Path.GetDirectoryName(dest)!);
                File.Copy(full, dest, overwrite: true);
            }
            result.Add(dest);
        }
        return result;
    }

    private static void CopyDirectory(string source, string dest)
    {
        foreach (var file in System.IO.Directory.EnumerateFiles(source, "*", SearchOption.AllDirectories))
        {
            var target = Path.Combine(dest, Path.GetRelativePath(source, file));
            System.IO.Directory.CreateDirectory(Path.GetDirectoryName(target)!);
            File.Copy(file, target, overwrite: true);
        }
    }

    public static string SafeName(string name)
    {
        var invalid = Path.GetInvalidFileNameChars();
        var s = new string((name ?? "").Select(c => invalid.Contains(c) ? '_' : c).ToArray()).Trim().Trim('.');
        return s.Length == 0 ? "聊天" : s.Length > 60 ? s[..60] : s;
    }

    [GeneratedRegex(@"^\*\*(?<sender>.+?)\*\* · (?<time>\d{4}-\d{2}-\d{2} \d{2}:\d{2})\s*$", RegexOptions.Multiline)]
    private static partial Regex MessageHeaderRegex();
}
