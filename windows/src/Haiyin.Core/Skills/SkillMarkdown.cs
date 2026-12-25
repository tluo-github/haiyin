using System.Text.RegularExpressions;

namespace Haiyin.Core.Skills;

/// <summary><c>SKILL.md</c> 的要点：frontmatter 里的 name / description / metadata.* 与正文。</summary>
public sealed record SkillInfo(
    string? Name,
    string? Description,
    string? Workspace,
    string? DisplayName,
    string Body,
    bool HasFrontmatter);

/// <summary>
/// 解析海印 / 各家通用的 <c>SKILL.md</c>（与 Mac 端 SkillLinks.parseFrontmatterField 口径一致）：
/// 只认文件开头的 <c>---</c> frontmatter；顶层字段支持引号与 <c>| &gt;</c> 多行块；<c>metadata.子键</c> 取缩进一级的子字段。
/// </summary>
public static partial class SkillMarkdown
{
    public const string FileName = "SKILL.md";

    public static SkillInfo? ParseFile(string path)
    {
        try
        {
            return File.Exists(path) ? Parse(File.ReadAllText(path)) : null;
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            return null;
        }
    }

    public static SkillInfo Parse(string text)
    {
        var lines = (text ?? "").TrimStart('\uFEFF').Replace("\r\n", "\n", StringComparison.Ordinal).Replace('\r', '\n').Split('\n');
        var start = 0;
        while (start < lines.Length && string.IsNullOrWhiteSpace(lines[start]))
        {
            start++;
        }
        if (start >= lines.Length || lines[start].Trim() != "---")
        {
            return new SkillInfo(null, null, null, null, string.Join("\n", lines).Trim(), false);
        }

        var end = start + 1;
        while (end < lines.Length && lines[end].Trim() is not ("---" or "..."))
        {
            end++;
        }
        var front = lines[(start + 1)..Math.Min(end, lines.Length)];
        var body = end < lines.Length ? string.Join("\n", lines[(end + 1)..]).Trim() : "";
        return new SkillInfo(
            TopLevel(front, "name"),
            TopLevel(front, "description"),
            Metadata(front, "workspace"),
            Metadata(front, "displayName"),
            body,
            true);
    }

    /// <summary>顶层字段（行首无缩进），支持 <c>| |- &gt; &gt;-</c> 等多行块标量。</summary>
    internal static string? TopLevel(string[] front, string key)
    {
        var prefix = key + ":";
        for (var i = 0; i < front.Length; i++)
        {
            if (!front[i].StartsWith(prefix, StringComparison.Ordinal))
            {
                continue;
            }
            var raw = front[i][prefix.Length..].Trim();
            if (raw is "|" or ">" or "|-" or ">-" or "|+" or ">+")
            {
                var joiner = raw.StartsWith('|') ? "\n" : " ";
                var block = new List<string>();
                for (var j = i + 1; j < front.Length; j++)
                {
                    var next = front[j];
                    if (next.Length > 0 && next[0] is not (' ' or '\t'))
                    {
                        break;
                    }
                    if (next.Trim().Length > 0)
                    {
                        block.Add(next.Trim());
                    }
                }
                var joined = string.Join(joiner, block).Trim();
                return joined.Length == 0 ? null : joined;
            }
            return Unquote(raw);
        }
        return null;
    }

    /// <summary><c>metadata:</c> 下第一层缩进的子字段。</summary>
    internal static string? Metadata(string[] front, string subKey)
    {
        var inMetadata = false;
        int? childIndent = null;
        foreach (var line in front)
        {
            var trimmed = line.Trim();
            if (trimmed.Length == 0 || trimmed.StartsWith('#'))
            {
                continue;
            }
            var indent = line.Length - line.TrimStart().Length;
            if (indent == 0)
            {
                inMetadata = trimmed == "metadata:" || trimmed.StartsWith("metadata: #", StringComparison.Ordinal);
                childIndent = null;
                continue;
            }
            if (!inMetadata)
            {
                continue;
            }
            childIndent ??= indent;
            if (indent == childIndent && trimmed.StartsWith(subKey + ":", StringComparison.Ordinal))
            {
                return Unquote(trimmed[(subKey.Length + 1)..].Trim());
            }
        }
        return null;
    }

    private static string? Unquote(string raw)
    {
        var value = raw;
        if (value.Length >= 2 && (value[0] == '"' && value[^1] == '"' || value[0] == '\'' && value[^1] == '\''))
        {
            var inner = value[1..^1];
            value = value[0] == '"' ? inner.Replace("\\\"", "\"", StringComparison.Ordinal) : inner.Replace("''", "'", StringComparison.Ordinal);
        }
        else
        {
            // 去掉行尾注释（前面有空白的 #）。
            var comment = TrailingCommentRegex().Match(value);
            if (comment.Success)
            {
                value = value[..comment.Index];
            }
        }
        value = value.Trim();
        return value.Length == 0 ? null : value;
    }

    /// <summary>技能 id：frontmatter 的 name，没有就用文件夹名；只留文件名安全的字符。</summary>
    public static string SkillId(SkillInfo? info, string folder)
    {
        var raw = info?.Name ?? Path.GetFileName(Path.TrimEndingDirectorySeparator(folder));
        var invalid = Path.GetInvalidFileNameChars();
        var id = new string(raw.Trim().Select(c => invalid.Contains(c) || char.IsWhiteSpace(c) ? '-' : c).ToArray()).Trim('-', '.');
        return id.Length == 0 ? "skill" : id;
    }

    [GeneratedRegex(@"\s+#.*$")]
    private static partial Regex TrailingCommentRegex();
}
