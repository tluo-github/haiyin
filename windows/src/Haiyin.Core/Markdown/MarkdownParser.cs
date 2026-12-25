using System.Globalization;
using System.Text;
using System.Text.RegularExpressions;

namespace Haiyin.Core.Markdown;

/// <summary>
/// 轻量 Markdown 解析（够 AI 回复用，非完整 CommonMark）：
/// 块级——代码围栏、ATX 标题、分隔线、引用、有序 / 无序列表（可嵌套）、GFM 表格、段落（单换行保留为换行）；
/// 行内——转义、行内代码、粗体、斜体、删除线、链接、自动链接与裸网址。
/// </summary>
public static partial class MarkdownParser
{
    public static IReadOnlyList<MdBlock> Parse(string? text)
    {
        var lines = (text ?? "").Replace("\r\n", "\n", StringComparison.Ordinal).Replace('\r', '\n')
            .Split('\n')
            .Select(ExpandTabs)
            .ToList();
        return ParseBlocks(lines);
    }

    private static List<MdBlock> ParseBlocks(List<string> lines)
    {
        var blocks = new List<MdBlock>();
        var paragraph = new List<string>();

        void Flush()
        {
            if (paragraph.Count > 0)
            {
                blocks.Add(new MdParagraph(ParseInlines(string.Join("\n", paragraph))));
                paragraph.Clear();
            }
        }

        var i = 0;
        while (i < lines.Count)
        {
            var line = lines[i];
            if (string.IsNullOrWhiteSpace(line))
            {
                Flush();
                i++;
                continue;
            }

            if (FenceRegex().Match(line) is { Success: true } fence)
            {
                Flush();
                blocks.Add(ParseFence(lines, ref i, fence));
                continue;
            }
            if (HeadingRegex().Match(line) is { Success: true } heading)
            {
                Flush();
                blocks.Add(new MdHeading(heading.Groups[1].Length, ParseInlines(heading.Groups[2].Value.Trim())));
                i++;
                continue;
            }
            if (RuleRegex().IsMatch(line))
            {
                Flush();
                blocks.Add(new MdRule());
                i++;
                continue;
            }
            if (QuoteRegex().IsMatch(line))
            {
                Flush();
                var quoted = new List<string>();
                while (i < lines.Count && QuoteRegex().Match(lines[i]) is { Success: true } q)
                {
                    quoted.Add(lines[i][q.Length..]);
                    i++;
                }
                blocks.Add(new MdQuote(ParseBlocks(quoted)));
                continue;
            }
            if (ListItemRegex().IsMatch(line))
            {
                Flush();
                blocks.Add(ParseList(lines, ref i));
                continue;
            }
            if (line.Contains('|', StringComparison.Ordinal) && i + 1 < lines.Count && DelimiterRowRegex().IsMatch(lines[i + 1]))
            {
                Flush();
                blocks.Add(ParseTable(lines, ref i));
                continue;
            }
            paragraph.Add(line.Trim());
            i++;
        }
        Flush();
        return blocks;
    }

    private static MdCodeBlock ParseFence(List<string> lines, ref int i, Match fence)
    {
        var indent = fence.Groups[1].Length;
        var marker = fence.Groups[2].Value;
        var language = fence.Groups[3].Value.Trim();
        var code = new List<string>();
        i++;
        while (i < lines.Count)
        {
            var trimmed = lines[i].TrimStart();
            if (lines[i].Length - trimmed.Length <= 3 && trimmed.StartsWith(marker, StringComparison.Ordinal) &&
                trimmed.TrimEnd().All(c => c == marker[0]))
            {
                i++;
                break;
            }
            code.Add(RemoveIndent(lines[i], indent));
            i++;
        }
        return new MdCodeBlock(language.Length == 0 ? null : language, string.Join("\n", code));
    }

    private static MdList ParseList(List<string> lines, ref int i)
    {
        var first = ListItemRegex().Match(lines[i]);
        var baseIndent = first.Groups[1].Length;
        var ordered = char.IsDigit(first.Groups[2].Value[0]);
        var start = ordered ? int.Parse(first.Groups[2].Value.TrimEnd('.', ')'), CultureInfo.InvariantCulture) : 1;
        var items = new List<IReadOnlyList<MdBlock>>();

        while (i < lines.Count)
        {
            var m = ListItemRegex().Match(lines[i]);
            if (!m.Success || m.Groups[1].Length > baseIndent + 1 || m.Groups[1].Length < baseIndent ||
                char.IsDigit(m.Groups[2].Value[0]) != ordered)
            {
                break;
            }
            var contentIndent = m.Groups[1].Length + m.Groups[2].Length + Math.Clamp(m.Groups[3].Length, 1, 4);
            var itemLines = new List<string> { m.Groups[4].Value };
            i++;
            while (i < lines.Count)
            {
                var l = lines[i];
                if (string.IsNullOrWhiteSpace(l))
                {
                    var next = NextNonBlank(lines, i);
                    if (next < lines.Count && Indent(lines[next]) >= contentIndent)
                    {
                        itemLines.Add("");
                        i++;
                        continue;
                    }
                    break;
                }
                var indent = Indent(l);
                if (indent >= contentIndent)
                {
                    itemLines.Add(RemoveIndent(l, contentIndent));
                }
                else if (ListItemRegex().IsMatch(l))
                {
                    if (indent <= baseIndent + 1)
                    {
                        break;
                    }
                    // 缩进不足内容列但比本级深的子列表（如「1. 」下只缩进两格），按子列表收进来。
                    itemLines.Add(RemoveIndent(l, baseIndent + 2));
                }
                else if (FenceRegex().IsMatch(l) || HeadingRegex().IsMatch(l) || QuoteRegex().IsMatch(l) || RuleRegex().IsMatch(l))
                {
                    break;
                }
                else
                {
                    itemLines.Add(l.TrimStart());
                }
                i++;
            }
            items.Add(ParseBlocks(itemLines));

            // 松散列表：空行后紧跟同级条目则继续。
            var after = NextNonBlank(lines, i);
            if (after > i && after < lines.Count && ListItemRegex().Match(lines[after]) is { Success: true } sibling &&
                sibling.Groups[1].Length <= baseIndent + 1 && sibling.Groups[1].Length >= baseIndent &&
                char.IsDigit(sibling.Groups[2].Value[0]) == ordered)
            {
                i = after;
            }
        }
        return new MdList(ordered, start, items);
    }

    private static MdTable ParseTable(List<string> lines, ref int i)
    {
        var header = SplitRow(lines[i]);
        var aligns = SplitRow(lines[i + 1]).Select(cell =>
        {
            var c = cell.Trim();
            var left = c.StartsWith(':');
            var right = c.EndsWith(':');
            return left && right ? MdAlign.Center : right ? MdAlign.Right : left ? MdAlign.Left : MdAlign.None;
        }).ToList();
        i += 2;
        var rows = new List<IReadOnlyList<IReadOnlyList<MdInline>>>();
        while (i < lines.Count && !string.IsNullOrWhiteSpace(lines[i]) && lines[i].Contains('|', StringComparison.Ordinal))
        {
            var cells = SplitRow(lines[i]);
            rows.Add(Enumerable.Range(0, header.Count)
                .Select(c => (IReadOnlyList<MdInline>)ParseInlines(c < cells.Count ? cells[c].Trim() : ""))
                .ToList());
            i++;
        }
        while (aligns.Count < header.Count)
        {
            aligns.Add(MdAlign.None);
        }
        return new MdTable(header.Select(h => (IReadOnlyList<MdInline>)ParseInlines(h.Trim())).ToList(), aligns.Take(header.Count).ToList(), rows);
    }

    /// <summary>按未转义、不在行内代码里的 <c>|</c> 切单元格，去掉首尾竖线。</summary>
    internal static List<string> SplitRow(string line)
    {
        var s = line.Trim();
        if (s.StartsWith('|'))
        {
            s = s[1..];
        }
        if (s.EndsWith('|') && !s.EndsWith("\\|", StringComparison.Ordinal))
        {
            s = s[..^1];
        }
        var cells = new List<string>();
        var sb = new StringBuilder();
        var inCode = false;
        for (var k = 0; k < s.Length; k++)
        {
            var c = s[k];
            if (c == '\\' && k + 1 < s.Length && s[k + 1] == '|')
            {
                sb.Append('|');
                k++;
                continue;
            }
            if (c == '`')
            {
                inCode = !inCode;
            }
            if (c == '|' && !inCode)
            {
                cells.Add(sb.ToString());
                sb.Clear();
                continue;
            }
            sb.Append(c);
        }
        cells.Add(sb.ToString());
        return cells;
    }

    // ---------------- 行内 ----------------

    public static IReadOnlyList<MdInline> ParseInlines(string text)
    {
        var result = new List<MdInline>();
        var sb = new StringBuilder();

        void FlushText()
        {
            if (sb.Length > 0)
            {
                result.Add(new MdText(sb.ToString()));
                sb.Clear();
            }
        }

        var i = 0;
        while (i < text.Length)
        {
            var c = text[i];
            if (c == '\\' && i + 1 < text.Length && IsAsciiPunctuation(text[i + 1]))
            {
                sb.Append(text[i + 1]);
                i += 2;
                continue;
            }
            if (c == '\n')
            {
                FlushText();
                result.Add(new MdLineBreak());
                i++;
                continue;
            }
            if (c == '`')
            {
                var run = RunLength(text, i, '`');
                var close = FindBacktickClose(text, i + run, run);
                if (close >= 0)
                {
                    FlushText();
                    var code = text[(i + run)..close];
                    if (code.Length > 2 && code.StartsWith(' ') && code.EndsWith(' '))
                    {
                        code = code[1..^1];
                    }
                    result.Add(new MdCode(code.Replace('\n', ' ')));
                    i = close + run;
                    continue;
                }
                sb.Append(text, i, run);
                i += run;
                continue;
            }
            if (TryDelimited(text, i, "**", out var inner, out var next) || TryDelimited(text, i, "__", out inner, out next, wordBoundary: true))
            {
                FlushText();
                result.Add(new MdBold(ParseInlines(inner)));
                i = next;
                continue;
            }
            if (TryDelimited(text, i, "~~", out inner, out next))
            {
                FlushText();
                result.Add(new MdStrike(ParseInlines(inner)));
                i = next;
                continue;
            }
            if (TryDelimited(text, i, "*", out inner, out next) || TryDelimited(text, i, "_", out inner, out next, wordBoundary: true))
            {
                FlushText();
                result.Add(new MdItalic(ParseInlines(inner)));
                i = next;
                continue;
            }
            if (c == '[' && TryLink(text, i, out var label, out var url, out next))
            {
                FlushText();
                result.Add(new MdLink(ParseInlines(label), url));
                i = next;
                continue;
            }
            if (c == '<' && AutolinkRegex().Match(text, i) is { Success: true } auto && auto.Index == i)
            {
                FlushText();
                result.Add(new MdLink([new MdText(auto.Groups[1].Value)], auto.Groups[1].Value));
                i += auto.Length;
                continue;
            }
            if ((c == 'h' || c == 'H') && (i == 0 || !char.IsAsciiLetterOrDigit(text[i - 1])) &&
                BareUrlRegex().Match(text, i) is { Success: true } bare && bare.Index == i)
            {
                var u = bare.Value.TrimEnd('.', ',', ';', ':', '!', '?', '。', '，', '；', '：', '！', '？');
                FlushText();
                result.Add(new MdLink([new MdText(u)], u));
                i += u.Length;
                continue;
            }
            sb.Append(c);
            i++;
        }
        FlushText();
        return result;
    }

    /// <summary>成对定界符：开头后不能是空白，结尾前不能是空白；<paramref name="wordBoundary"/> 时两侧不能贴着字母数字（避免 snake_case 被当斜体）。</summary>
    private static bool TryDelimited(string text, int start, string delim, out string inner, out int next, bool wordBoundary = false)
    {
        inner = "";
        next = start;
        if (string.CompareOrdinal(text, start, delim, 0, delim.Length) != 0)
        {
            return false;
        }
        var open = start + delim.Length;
        if (open >= text.Length || char.IsWhiteSpace(text[open]) || (delim.Length == 1 && text[open] == delim[0]))
        {
            return false;
        }
        if (wordBoundary && start > 0 && char.IsLetterOrDigit(text[start - 1]))
        {
            return false;
        }
        var k = open;
        while (k < text.Length)
        {
            if (text[k] == '`')
            {
                var run = RunLength(text, k, '`');
                var close = FindBacktickClose(text, k + run, run);
                k = close >= 0 ? close + run : k + run;
                continue;
            }
            if (string.CompareOrdinal(text, k, delim, 0, delim.Length) == 0 && !char.IsWhiteSpace(text[k - 1]) && k > open)
            {
                // 「***x***」：粗体取连续定界符里最靠后的两个，里面剩下的交给斜体。
                while (delim.Length == 2 && k + 2 < text.Length && text[k + 2] == delim[0])
                {
                    k++;
                }
                var after = k + delim.Length;
                var doubled = delim.Length == 1 && after < text.Length && text[after] == delim[0];
                var boundaryOk = !wordBoundary || after >= text.Length || !char.IsLetterOrDigit(text[after]);
                if (!doubled && boundaryOk)
                {
                    inner = text[open..k];
                    next = after;
                    return true;
                }
                if (doubled)
                {
                    k += 2;
                    continue;
                }
            }
            if (text[k] == '\n' && k + 1 < text.Length && text[k + 1] == '\n')
            {
                return false;
            }
            k++;
        }
        return false;
    }

    private static bool TryLink(string text, int start, out string label, out string url, out int next)
    {
        label = url = "";
        next = start;
        var depth = 0;
        var k = start;
        for (; k < text.Length; k++)
        {
            if (text[k] == '[')
            {
                depth++;
            }
            else if (text[k] == ']' && --depth == 0)
            {
                break;
            }
        }
        if (k >= text.Length || k + 1 >= text.Length || text[k + 1] != '(')
        {
            return false;
        }
        var close = text.IndexOf(')', k + 2);
        if (close < 0)
        {
            return false;
        }
        var target = text[(k + 2)..close].Trim();
        if (target.StartsWith('<') && target.EndsWith('>'))
        {
            target = target[1..^1];
        }
        var space = target.IndexOf(' ', StringComparison.Ordinal);
        if (space > 0)
        {
            target = target[..space];
        }
        if (target.Length == 0)
        {
            return false;
        }
        label = text[(start + 1)..k];
        url = target;
        next = close + 1;
        return true;
    }

    private static bool IsAsciiPunctuation(char c) => c < 128 && char.IsPunctuation(c) || c is '`' or '*' or '_' or '~' or '|' or '<' or '>' or '#' or '+' or '=' or '^' or '$';

    private static int RunLength(string text, int start, char c)
    {
        var k = start;
        while (k < text.Length && text[k] == c)
        {
            k++;
        }
        return k - start;
    }

    private static int FindBacktickClose(string text, int from, int run)
    {
        var k = from;
        while (k < text.Length)
        {
            if (text[k] == '`')
            {
                var r = RunLength(text, k, '`');
                if (r == run)
                {
                    return k;
                }
                k += r;
                continue;
            }
            k++;
        }
        return -1;
    }

    private static int NextNonBlank(List<string> lines, int from)
    {
        var k = from;
        while (k < lines.Count && string.IsNullOrWhiteSpace(lines[k]))
        {
            k++;
        }
        return k;
    }

    private static int Indent(string line) => line.Length - line.TrimStart(' ').Length;

    private static string RemoveIndent(string line, int count)
    {
        var remove = Math.Min(count, Indent(line));
        return line[remove..];
    }

    private static string ExpandTabs(string line)
    {
        if (!line.Contains('\t', StringComparison.Ordinal))
        {
            return line;
        }
        var lead = 0;
        var sb = new StringBuilder();
        foreach (var c in line)
        {
            if (lead >= 0 && c == '\t')
            {
                sb.Append(' ', 4 - (sb.Length % 4));
                continue;
            }
            if (c != ' ')
            {
                lead = -1;
            }
            sb.Append(c);
        }
        return sb.ToString();
    }

    [GeneratedRegex(@"^( {0,3})(`{3,}|~{3,})\s*([^`\s]*)")]
    private static partial Regex FenceRegex();

    [GeneratedRegex(@"^ {0,3}(#{1,6})(?:\s+(.*?))?(?:\s+#+)?\s*$")]
    private static partial Regex HeadingRegex();

    [GeneratedRegex(@"^ {0,3}([-*_])(?:\s*\1){2,}\s*$")]
    private static partial Regex RuleRegex();

    [GeneratedRegex(@"^ {0,3}> ?")]
    private static partial Regex QuoteRegex();

    [GeneratedRegex(@"^( *)([-*+]|\d{1,9}[.)])( +|$)(.*)$")]
    private static partial Regex ListItemRegex();

    [GeneratedRegex(@"^\s*\|?\s*:?-+:?\s*(\|\s*:?-+:?\s*)*\|?\s*$")]
    private static partial Regex DelimiterRowRegex();

    [GeneratedRegex(@"<(https?://[^\s<>]+)>")]
    private static partial Regex AutolinkRegex();

    [GeneratedRegex(@"https?://[^\s<>()（）\[\]""'`]+", RegexOptions.IgnoreCase)]
    private static partial Regex BareUrlRegex();
}
