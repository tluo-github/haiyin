using System.Text.RegularExpressions;

namespace Haiyin.Core.Transcripts;

public enum SessionFileKind
{
    File,
    Folder,
    Image,
}

/// <summary>会话关联的一个本机文件：<see cref="Written"/> 表示 AI 写过或改过，<see cref="Attached"/> 表示用户拖入 / 粘贴的附件。</summary>
public sealed record SessionFile(string Path, SessionFileKind Kind, bool Written, bool Attached)
{
    public string Name => System.IO.Path.GetFileName(System.IO.Path.TrimEndingDirectorySeparator(Path)) is { Length: > 0 } n ? n : Path;
}

/// <summary>
/// 从会话时间线提取关联文件（W09 右栏）：AI 读 / 写 / 改过的文件与目录、用户附件与消息里的图片路径。
/// 相对路径按会话工作目录解析，正反斜杠统一，按最近出现排在前面去重，只留本机存在的。
/// </summary>
public static partial class SessionFilesExtractor
{
    public const int DefaultLimit = 60;

    private static readonly string[] PathLabels = ["文件：", "路径：", "目录："];

    public static IReadOnlyList<SessionFile> Extract(
        IReadOnlyList<TranscriptItem> items,
        string cwd,
        Func<string, bool>? fileExists = null,
        Func<string, bool>? directoryExists = null,
        int limit = DefaultLimit)
    {
        ArgumentNullException.ThrowIfNull(items);
        fileExists ??= File.Exists;
        directoryExists ??= Directory.Exists;

        // 倒序扫描：最近出现的排前面；同一路径后面又写过就标记 Written
        var order = new List<string>();
        var found = new Dictionary<string, SessionFile>(StringComparer.OrdinalIgnoreCase);

        void Add(string raw, bool written, bool attached)
        {
            if (Resolve(raw, cwd) is not { } path)
            {
                return;
            }
            var isDir = directoryExists(path);
            if (!isDir && !fileExists(path))
            {
                return;
            }
            if (found.TryGetValue(path, out var existing))
            {
                found[path] = existing with { Written = existing.Written || written, Attached = existing.Attached || attached };
                return;
            }
            var kind = isDir ? SessionFileKind.Folder
                : Attachments.ImageExtensions.Contains(System.IO.Path.GetExtension(path)) ? SessionFileKind.Image
                : SessionFileKind.File;
            found[path] = new SessionFile(path, kind, written, attached);
            order.Add(path);
        }

        for (var i = items.Count - 1; i >= 0; i--)
        {
            var item = items[i];
            switch (item.Kind)
            {
                case TranscriptItemKind.Tool when item.Detail is { } detail:
                {
                    var kind = TimelineBlocks.Classify(item.ToolName);
                    if (kind is not (ToolKind.Read or ToolKind.Write or ToolKind.Edit))
                    {
                        break;
                    }
                    foreach (var line in detail.Split('\n'))
                    {
                        foreach (var label in PathLabels)
                        {
                            if (line.StartsWith(label, StringComparison.Ordinal))
                            {
                                Add(line[label.Length..], kind is ToolKind.Write or ToolKind.Edit, attached: false);
                            }
                        }
                    }
                    break;
                }
                case TranscriptItemKind.User:
                {
                    foreach (Match m in AttachmentLineRegex().Matches(item.Text))
                    {
                        Add(m.Groups["path"].Value, written: false, attached: true);
                    }
                    foreach (var image in Attachments.ExtractImagePaths(item.Text))
                    {
                        Add(image, written: false, attached: true);
                    }
                    break;
                }
            }
        }
        return order.Take(limit).Select(p => found[p]).ToList();
    }

    /// <summary>规范化路径：去引号空白、统一反斜杠、相对路径按工作目录解析；通配符或非法路径返回 null。</summary>
    internal static string? Resolve(string raw, string cwd)
    {
        var text = raw.Trim().Trim('`', '"', '\'').Trim();
        if (text.Length == 0 || text.IndexOfAny(['*', '?', '<', '>', '|']) >= 0)
        {
            return null;
        }
        text = text.Replace('/', '\\');
        try
        {
            var full = System.IO.Path.IsPathRooted(text) ? System.IO.Path.GetFullPath(text)
                : string.IsNullOrWhiteSpace(cwd) ? null
                : System.IO.Path.GetFullPath(System.IO.Path.Combine(cwd, text));
            return full is null ? null : System.IO.Path.TrimEndingDirectorySeparator(full);
        }
        catch (Exception ex) when (ex is ArgumentException or NotSupportedException or PathTooLongException)
        {
            return null;
        }
    }

    // BuildMessage 拼的附件行：「- 文件：`路径`」，包围符可能是多个反引号
    [GeneratedRegex("""^- (?:文件|文件夹|图片)：(?<fence>`+) ?(?<path>.+?) ?\k<fence>\s*$""", RegexOptions.Multiline)]
    private static partial Regex AttachmentLineRegex();
}

/// <summary>
/// 长会话尾部窗口（对齐 Mac 端 T219）：首次只渲染最近 <see cref="PageSize"/> 块；起点锚定后新块只在尾部追加，
/// 「加载更早记录」每次向上多展开一页。
/// </summary>
public static class TimelineWindow
{
    public const int PageSize = 60;

    /// <summary>首次（或块数变得比起点还少时）的起点。</summary>
    public static int InitialStart(int total, int pageSize = PageSize) => Math.Max(0, total - pageSize);

    /// <summary>沿用已有起点；块数缩到起点之前（会话被重置等）就重新取尾部。</summary>
    public static int Keep(int currentStart, int total, int pageSize = PageSize) =>
        currentStart <= total ? currentStart : InitialStart(total, pageSize);

    /// <summary>向上多展开一页后的起点。</summary>
    public static int LoadEarlier(int currentStart, int pageSize = PageSize) => Math.Max(0, currentStart - pageSize);
}
