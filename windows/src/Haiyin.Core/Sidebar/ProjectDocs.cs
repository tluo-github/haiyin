using System.Globalization;

namespace Haiyin.Core.Sidebar;

/// <summary>工作区目录里扫描出的项目文档与任务规格（只读）。</summary>
public sealed record ProjectDocsListing(IReadOnlyList<string> Docs, IReadOnlyList<string> TaskSpecs)
{
    public bool IsEmpty => Docs.Count == 0 && TaskSpecs.Count == 0;
    public int TotalCount => Docs.Count + TaskSpecs.Count;
    public IReadOnlyList<string> All => [.. Docs, .. TaskSpecs];
}

/// <summary>
/// 只读扫描工作区中的项目文档（根目录与 <c>docs/</c> 一层 <c>.md</c>）和任务规格（<c>docs/tasks/*.md</c>、<c>windows/tasks/*.md</c>），
/// 对齐 Mac 端 <c>ProjectDocs</c>：常用文档置顶，任务规格按编号倒序。
/// </summary>
public static class ProjectDocs
{
    private static readonly string[] PinnedOrder = ["README.md", "AGENTS.md", "CLAUDE.md", "TODO.md"];

    public static ProjectDocsListing Scan(string? rootDirectory)
    {
        if (string.IsNullOrWhiteSpace(rootDirectory) || !Directory.Exists(rootDirectory))
        {
            return new ProjectDocsListing([], []);
        }
        var root = Path.TrimEndingDirectorySeparator(Path.GetFullPath(rootDirectory));
        var docs = new List<(string Rel, string Full)>();

        foreach (var file in ListMarkdownFiles(root))
        {
            docs.Add((Path.GetFileName(file), file));
        }

        var docsDir = Path.Combine(root, "docs");
        foreach (var file in ListMarkdownFiles(docsDir))
        {
            docs.Add(("docs/" + Path.GetFileName(file), file));
        }

        docs.Sort((a, b) =>
        {
            var pa = PinnedRank(a.Rel);
            var pb = PinnedRank(b.Rel);
            return pa != pb ? pa.CompareTo(pb) : StringComparer.OrdinalIgnoreCase.Compare(a.Rel, b.Rel);
        });

        var specs = new List<string>();
        specs.AddRange(ListMarkdownFiles(Path.Combine(docsDir, "tasks")));
        specs.AddRange(ListMarkdownFiles(Path.Combine(root, "windows", "tasks")));
        specs.Sort(CompareTaskSpecs);

        return new ProjectDocsListing(docs.Select(d => d.Full).ToList(), specs);
    }

    public static string RelativePath(string path, string rootDirectory)
    {
        if (string.IsNullOrWhiteSpace(path))
        {
            return "";
        }
        if (string.IsNullOrWhiteSpace(rootDirectory))
        {
            return Path.GetFileName(path);
        }
        var root = Path.TrimEndingDirectorySeparator(Path.GetFullPath(rootDirectory));
        var full = Path.GetFullPath(path);
        if (full.StartsWith(root + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase))
        {
            return full[(root.Length + 1)..].Replace('\\', '/');
        }
        return Path.GetFileName(full);
    }

    /// <summary>任务规格编号倒序（T232 > T99 > W25 > Q3）；非编号文件名排在后面按字母正序。</summary>
    public static int CompareTaskSpecs(string leftPath, string rightPath)
    {
        var leftName = Path.GetFileName(leftPath);
        var rightName = Path.GetFileName(rightPath);
        var lk = ParseTaskKey(leftName);
        var rk = ParseTaskKey(rightName);
        if (lk is { } a && rk is { } b)
        {
            if (a.Number != b.Number)
            {
                return b.Number.CompareTo(a.Number);
            }
            if (a.Prefix != b.Prefix)
            {
                return a.Prefix.CompareTo(b.Prefix);
            }
            return StringComparer.OrdinalIgnoreCase.Compare(leftName, rightName);
        }
        if (lk is not null)
        {
            return -1;
        }
        if (rk is not null)
        {
            return 1;
        }
        return StringComparer.OrdinalIgnoreCase.Compare(leftName, rightName);
    }

    private static (char Prefix, int Number)? ParseTaskKey(string fileName)
    {
        var stem = Path.GetFileNameWithoutExtension(fileName);
        if (stem.Length < 2)
        {
            return null;
        }
        var prefix = char.ToUpperInvariant(stem[0]);
        if (prefix is not ('T' or 'W' or 'Q'))
        {
            return null;
        }
        var end = 1;
        while (end < stem.Length && char.IsAsciiDigit(stem[end]))
        {
            end++;
        }
        if (end == 1 || !int.TryParse(stem.AsSpan(1, end - 1), NumberStyles.None, CultureInfo.InvariantCulture, out var num))
        {
            return null;
        }
        return (prefix, num);
    }

    private static int PinnedRank(string rel)
    {
        for (var i = 0; i < PinnedOrder.Length; i++)
        {
            if (string.Equals(rel, PinnedOrder[i], StringComparison.OrdinalIgnoreCase))
            {
                return i;
            }
        }
        return PinnedOrder.Length;
    }

    private static List<string> ListMarkdownFiles(string directory)
    {
        if (!Directory.Exists(directory))
        {
            return [];
        }
        try
        {
            return new DirectoryInfo(directory)
                .EnumerateFiles("*.md", SearchOption.TopDirectoryOnly)
                .Where(f => !f.Name.StartsWith('.') && !f.Attributes.HasFlag(FileAttributes.Hidden))
                .Select(f => f.FullName)
                .ToList();
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            return [];
        }
    }
}
