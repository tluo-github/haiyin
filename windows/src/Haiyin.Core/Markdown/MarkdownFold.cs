namespace Haiyin.Core.Markdown;

/// <summary>折叠判定结果：<see cref="Preview"/> 是折叠时显示的内容；<see cref="Chars"/> / <see cref="Lines"/> 是全文规模。</summary>
public sealed record FoldResult(bool Folded, string Preview, int Chars, int Lines);

/// <summary>
/// 长消息与长代码块折叠（W11，阈值对齐 Mac 端）：
/// <list type="bullet">
/// <item>消息超过 <see cref="MessageMaxChars"/> 字或 <see cref="MessageMaxLines"/> 行默认折叠，预览不超过这两个限度；
/// 截断点落在代码块里时退到代码块开始之前（代码块之前没内容就补上收尾围栏），不切开代理对；</item>
/// <item>代码块超过 <see cref="CodeMaxLines"/> 行默认只显示前 <see cref="CodePreviewLines"/> 行。</item>
/// </list>
/// </summary>
public static class MarkdownFold
{
    public const int MessageMaxChars = 1400;
    public const int MessageMaxLines = 24;
    public const int CodeMaxLines = 18;
    public const int CodePreviewLines = 14;

    public static FoldResult Message(string? text)
    {
        var body = (text ?? "").Replace("\r\n", "\n", StringComparison.Ordinal);
        var lines = body.Split('\n');
        var chars = body.Length;
        if (chars <= MessageMaxChars && lines.Length <= MessageMaxLines)
        {
            return new FoldResult(false, body, chars, lines.Length);
        }

        // 先按行、再按字数取预览
        var kept = new List<string>();
        var used = 0;
        foreach (var line in lines.Take(MessageMaxLines))
        {
            var room = MessageMaxChars - used;
            if (room <= 0)
            {
                break;
            }
            if (line.Length + 1 > room)
            {
                // 已有至少一行内容时直接停在整行边界，避免把 Markdown 链接 [xxx](file:///...) 从中间截断露源码
                if (kept.Count == 0)
                {
                    kept.Add(SafeCut(line, room));
                }
                break;
            }
            kept.Add(line);
            used += line.Length + 1;
        }

        // 截断点在未闭合的代码块里：退到围栏之前；围栏前没东西就补收尾
        var openFence = -1;
        string? fenceMark = null;
        for (var i = 0; i < kept.Count; i++)
        {
            var trimmed = kept[i].TrimStart();
            if (fenceMark is null && (trimmed.StartsWith("```", StringComparison.Ordinal) || trimmed.StartsWith("~~~", StringComparison.Ordinal)))
            {
                fenceMark = trimmed[..3];
                openFence = i;
            }
            else if (fenceMark is not null && trimmed.StartsWith(fenceMark, StringComparison.Ordinal))
            {
                fenceMark = null;
                openFence = -1;
            }
        }
        if (fenceMark is not null)
        {
            if (kept.Take(openFence).Any(l => !string.IsNullOrWhiteSpace(l)))
            {
                kept.RemoveRange(openFence, kept.Count - openFence);
            }
            else
            {
                kept.Add(fenceMark);
            }
        }
        return new FoldResult(true, string.Join('\n', kept).TrimEnd(), chars, lines.Length);
    }

    public static FoldResult Code(string? code)
    {
        var body = (code ?? "").Replace("\r\n", "\n", StringComparison.Ordinal).TrimEnd('\n');
        var lines = body.Split('\n');
        return lines.Length <= CodeMaxLines
            ? new FoldResult(false, body, body.Length, lines.Length)
            : new FoldResult(true, string.Join('\n', lines.Take(CodePreviewLines)), body.Length, lines.Length);
    }

    /// <summary>截到 <paramref name="max"/> 个字符以内，不把代理对切成两半。</summary>
    internal static string SafeCut(string text, int max)
    {
        if (text.Length <= max)
        {
            return text;
        }
        var cut = Math.Max(0, max);
        if (cut > 0 && char.IsHighSurrogate(text[cut - 1]))
        {
            cut--;
        }
        return text[..cut];
    }
}
