using System.Globalization;
using System.Text;
using System.Text.RegularExpressions;

namespace Haiyin.Core.Transcripts;

public enum AttachmentKind
{
    File,
    Folder,
    Image,
}

public sealed record Attachment(string Path, AttachmentKind Kind)
{
    public string Name => System.IO.Path.GetFileName(System.IO.Path.TrimEndingDirectorySeparator(Path)) is { Length: > 0 } n ? n : Path;
}

/// <summary>
/// 拖入的文件 / 文件夹与粘贴的截图：发送时把完整本机路径清楚地拼进提示词，交给本机 CLI 直接读写
/// （海印不解析文档内容）。路径用反引号包住，带空格也不会被拆开；路径本身含反引号时自动加长包围符。
/// </summary>
public static partial class Attachments
{
    public static readonly IReadOnlySet<string> ImageExtensions =
        new HashSet<string>(StringComparer.OrdinalIgnoreCase) { ".png", ".jpg", ".jpeg", ".gif", ".webp", ".bmp" };

    public static Attachment Classify(string path)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(path);
        if (Directory.Exists(path))
        {
            return new Attachment(path, AttachmentKind.Folder);
        }
        return new Attachment(path, ImageExtensions.Contains(Path.GetExtension(path)) ? AttachmentKind.Image : AttachmentKind.File);
    }

    private const string SectionHeader = "附件（本机路径，请直接读取或处理）：";

    /// <summary>
    /// <see cref="BuildMessage"/> 的逆操作，给界面显示用：拆成正文与附件路径。
    /// 末尾不是完整的附件清单（用户自己写了类似的话）时原样返回。
    /// </summary>
    public static (string Body, IReadOnlyList<Attachment> Files) SplitMessage(string text)
    {
        ArgumentNullException.ThrowIfNull(text);
        var at = text.LastIndexOf(SectionHeader, StringComparison.Ordinal);
        if (at < 0)
        {
            return (text, []);
        }
        var files = new List<Attachment>();
        foreach (var line in text[(at + SectionHeader.Length)..].Split('\n', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))
        {
            var m = SectionLineRegex().Match(line);
            if (!m.Success)
            {
                return (text, []);
            }
            files.Add(new Attachment(m.Groups["path"].Value.Trim(), m.Groups["kind"].Value switch
            {
                "文件夹" => AttachmentKind.Folder,
                "图片" => AttachmentKind.Image,
                _ => AttachmentKind.File,
            }));
        }
        return files.Count == 0 ? (text, []) : (text[..at].TrimEnd(), files);
    }

    [GeneratedRegex(@"^- (?<kind>文件夹|图片|文件)：(?<fence>`+)(?<path>.+?)\k<fence>$")]
    private static partial Regex SectionLineRegex();

    /// <summary>把附件拼到消息后面；没有附件时原样返回正文。</summary>
    public static string BuildMessage(string text, IReadOnlyList<Attachment> attachments)
    {
        ArgumentNullException.ThrowIfNull(attachments);
        var body = (text ?? "").Trim();
        if (attachments.Count == 0)
        {
            return body;
        }
        var sb = new StringBuilder();
        if (body.Length > 0)
        {
            sb.Append(body).Append("\n\n");
        }
        sb.Append(SectionHeader);
        foreach (var a in attachments)
        {
            var label = a.Kind switch
            {
                AttachmentKind.Folder => "文件夹",
                AttachmentKind.Image => "图片",
                _ => "文件",
            };
            sb.Append("\n- ").Append(label).Append('：').Append(CodeSpan(a.Path));
        }
        return sb.ToString();
    }

    /// <summary>Markdown 行内代码：包围符比路径里最长的连续反引号多一个。</summary>
    public static string CodeSpan(string text)
    {
        ArgumentNullException.ThrowIfNull(text);
        var longest = 0;
        var run = 0;
        foreach (var c in text)
        {
            run = c == '`' ? run + 1 : 0;
            longest = Math.Max(longest, run);
        }
        var fence = new string('`', longest + 1);
        var pad = longest > 0 || text.StartsWith('`') || text.EndsWith('`') ? " " : "";
        return fence + pad + text + pad + fence;
    }

    /// <summary>截图保存的文件名：<c>yyyyMMdd-HHmmss-随机.png</c>。</summary>
    public static string PastedImageFileName(DateTimeOffset now) =>
        $"{now.ToLocalTime().ToString("yyyyMMdd-HHmmss", CultureInfo.InvariantCulture)}-{Guid.NewGuid().ToString("N")[..6]}.png";

    /// <summary>从消息正文里找出本机图片路径（Windows 盘符路径，可在反引号、引号或括号里），按出现顺序去重。</summary>
    public static IReadOnlyList<string> ExtractImagePaths(string? text)
    {
        if (string.IsNullOrEmpty(text))
        {
            return [];
        }
        var result = new List<string>();
        foreach (Match m in ImagePathRegex().Matches(text))
        {
            var path = m.Groups["path"].Value.Trim().TrimEnd('.', ',', '，', '。', ';', '；', ')', '）');
            if (!ImageExtensions.Contains(Path.GetExtension(path)))
            {
                continue;
            }
            path = path.Replace('/', '\\');
            if (!result.Contains(path, StringComparer.OrdinalIgnoreCase))
            {
                result.Add(path);
            }
        }
        return result;
    }

    /// <summary>
    /// 从消息正文里找出提到的 Markdown 文档（W11 应用内预览）：盘符绝对路径，或反引号里的相对路径（如 <c>`docs/设计.md`</c>）。
    /// 相对路径按 <paramref name="cwd"/> 解析；只返回本机存在的文件（<paramref name="exists"/> 可替换以便单测），按出现顺序去重。
    /// </summary>
    public static IReadOnlyList<string> ExtractMarkdownPaths(string? text, string? cwd, Func<string, bool>? exists = null)
    {
        if (string.IsNullOrEmpty(text))
        {
            return [];
        }
        exists ??= File.Exists;
        var result = new List<string>();
        foreach (Match m in MarkdownPathRegex().Matches(text))
        {
            var raw = m.Groups["path"].Value.Trim().TrimEnd('.', ',', '，', '。', ';', '；', ')', '）').Replace('/', '\\');
            string? full;
            try
            {
                full = Path.IsPathRooted(raw) ? Path.GetFullPath(raw)
                    : string.IsNullOrWhiteSpace(cwd) ? null
                    : Path.GetFullPath(Path.Combine(cwd, raw));
            }
            catch (Exception ex) when (ex is ArgumentException or NotSupportedException or PathTooLongException)
            {
                full = null;
            }
            if (full is not null && exists(full) && !result.Contains(full, StringComparer.OrdinalIgnoreCase))
            {
                result.Add(full);
            }
        }
        return result;
    }

    // 盘符路径（引号 / 反引号里可含空格，裸路径到空白为止）；或反引号里的相对路径
    [GeneratedRegex("""(?:[`"'](?<path>(?<![A-Za-z])[A-Za-z]:[\\/][^`"'\r\n]+?\.(?:md|markdown))[`"'])|(?:`(?<path>[^`\s:*?"<>|]+?\.(?:md|markdown))`)|(?<path>(?<![A-Za-z])[A-Za-z]:[\\/][^\s`"'<>|*?]+?\.(?:md|markdown))(?=$|[\s)）,，。;；`"'])""", RegexOptions.IgnoreCase)]
    private static partial Regex MarkdownPathRegex();

    // 盘符路径：引号 / 反引号包住的可以含空格；裸路径到空白或引号为止。
    [GeneratedRegex("""(?:[`"'](?<path>(?<![A-Za-z])[A-Za-z]:[\\/][^`"'\r\n]+?\.(?:png|jpe?g|gif|webp|bmp))[`"'])|(?<path>(?<![A-Za-z])[A-Za-z]:[\\/][^\s`"'<>|*?]+?\.(?:png|jpe?g|gif|webp|bmp))(?=$|[\s)）,，。;；`"'])""", RegexOptions.IgnoreCase)]
    private static partial Regex ImagePathRegex();
}
