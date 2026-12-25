using Haiyin.App.Services;
using Haiyin.Core.Markdown;
using Haiyin.Core.Transcripts;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Documents;
using Microsoft.UI.Xaml.Shapes;
using Windows.UI.Text;

namespace Haiyin.App.Views;

/// <summary>
/// 把 <see cref="MarkdownParser"/> 的结果渲染成原生控件：标题、段落、列表、引用、分隔线、
/// 语法高亮代码块（等宽 + 一键复制反馈 + 横向滚动）、表格（按列均分、单元格换行不截断），
/// 以及可点击的网页链接与本机 <c>file://</c> / 相对路径文档链接。文字都可选中复制。
/// </summary>
internal static class MarkdownView
{
    private static readonly double[] HeadingSizes = [22, 19, 16.5, 15, 14, 14];

    /// <param name="onAccent">渲染在强调色背景上（用户气泡）时，文字改用对应前景色。</param>
    /// <param name="baseDirectory">解析相对链接（如 <c>docs/rules/WORKER.md</c>）用的基准目录。</param>
    /// <param name="onOpenMarkdown">点击 Markdown 链接时的自定义回调（阅读器内跳转用）；null 时走 <see cref="MarkdownPreview.ShowAsync"/>。</param>
    public static StackPanel Render(string markdown, bool onAccent = false, string? baseDirectory = null, Func<string, Task>? onOpenMarkdown = null)
    {
        var panel = new StackPanel { Spacing = 10 };
        var blocks = MarkdownParser.Parse(markdown);
        for (var i = 0; i < blocks.Count; i++)
        {
            panel.Children.Add(RenderBlock(blocks[i], onAccent, isFirst: i == 0, baseDirectory, onOpenMarkdown));
        }
        return panel;
    }

    private static UIElement RenderBlock(MdBlock block, bool onAccent, bool isFirst, string? baseDirectory, Func<string, Task>? onOpenMarkdown) => block switch
    {
        MdHeading h => Heading(h, onAccent, isFirst, baseDirectory, onOpenMarkdown),
        MdParagraph p => RichText(p.Inlines, onAccent, baseDirectory: baseDirectory, onOpenMarkdown: onOpenMarkdown),
        MdCodeBlock c => CodeBlock(c),
        MdList l => List(l, onAccent, baseDirectory, onOpenMarkdown),
        MdTable t => Table(t, baseDirectory, onOpenMarkdown),
        MdQuote q => Quote(q, onAccent, baseDirectory, onOpenMarkdown),
        MdRule => new Rectangle { Style = Ui.Style("MdRuleStyle"), Margin = new Thickness(0, 6, 0, 6) },
        _ => new TextBlock(),
    };

    private static RichTextBlock Heading(MdHeading h, bool onAccent, bool isFirst, string? baseDirectory, Func<string, Task>? onOpenMarkdown)
    {
        var rtb = RichText(h.Inlines, onAccent, HeadingSizes[Math.Clamp(h.Level, 1, 6) - 1], FontWeights.SemiBold,
            baseDirectory: baseDirectory, onOpenMarkdown: onOpenMarkdown);
        if (!isFirst)
        {
            rtb.Margin = new Thickness(0, h.Level <= 2 ? 10 : 6, 0, 0);
        }
        return rtb;
    }

    private static RichTextBlock RichText(IReadOnlyList<MdInline> inlines, bool onAccent = false, double? size = null,
        FontWeight? weight = null, TextAlignment align = TextAlignment.Left,
        string? baseDirectory = null, Func<string, Task>? onOpenMarkdown = null)
    {
        var paragraph = new Paragraph();
        AddInlines(paragraph.Inlines, inlines, baseDirectory, onOpenMarkdown);
        var rtb = new RichTextBlock
        {
            IsTextSelectionEnabled = true,
            TextWrapping = TextWrapping.Wrap,
            LineHeight = size is null ? 24 : 0,
            TextAlignment = align,
        };
        if (onAccent)
        {
            rtb.Style = Ui.Style("UserBubbleRichTextStyle");
        }
        if (size is { } s)
        {
            rtb.FontSize = s;
        }
        if (weight is { } w)
        {
            rtb.FontWeight = w;
        }
        rtb.Blocks.Add(paragraph);
        // 行内代码的淡底：按字符位置高亮（换行算 1 个字符）
        var ranges = new List<TextRange>();
        CodeRanges(inlines, 0, ranges);
        if (ranges.Count > 0)
        {
            var highlighter = new TextHighlighter { Background = Ui.InlineCodeBackground, Foreground = Ui.InlineCodeText };
            ranges.ForEach(highlighter.Ranges.Add);
            rtb.TextHighlighters.Add(highlighter);
        }
        return rtb;
    }

    private static int CodeRanges(IReadOnlyList<MdInline> inlines, int at, List<TextRange> ranges)
    {
        foreach (var inline in inlines)
        {
            switch (inline)
            {
                case MdText t:
                    at += t.Text.Length;
                    break;
                case MdCode c:
                    ranges.Add(new TextRange { StartIndex = at, Length = c.Code.Length });
                    at += c.Code.Length;
                    break;
                case MdBold b:
                    at = CodeRanges(b.Children, at, ranges);
                    break;
                case MdItalic i:
                    at = CodeRanges(i.Children, at, ranges);
                    break;
                case MdStrike s:
                    at = CodeRanges(s.Children, at, ranges);
                    break;
                case MdLink l:
                    at = CodeRanges(l.Children, at, ranges);
                    break;
                case MdLineBreak:
                    at++;
                    break;
            }
        }
        return at;
    }

    private static void AddInlines(InlineCollection target, IReadOnlyList<MdInline> inlines, string? baseDirectory, Func<string, Task>? onOpenMarkdown)
    {
        foreach (var inline in inlines)
        {
            switch (inline)
            {
                case MdText t:
                    target.Add(new Run { Text = t.Text });
                    break;
                case MdCode c:
                    target.Add(new Run { Text = c.Code, FontFamily = Ui.Mono, Foreground = Ui.InlineCodeText });
                    break;
                case MdBold b:
                    var bold = new Bold();
                    AddInlines(bold.Inlines, b.Children, baseDirectory, onOpenMarkdown);
                    target.Add(bold);
                    break;
                case MdItalic i:
                    var italic = new Italic();
                    AddInlines(italic.Inlines, i.Children, baseDirectory, onOpenMarkdown);
                    target.Add(italic);
                    break;
                case MdStrike s:
                    var strike = new Span { TextDecorations = TextDecorations.Strikethrough };
                    AddInlines(strike.Inlines, s.Children, baseDirectory, onOpenMarkdown);
                    target.Add(strike);
                    break;
                case MdLink l when Uri.TryCreate(l.Url, UriKind.Absolute, out var uri) && (uri.Scheme == Uri.UriSchemeHttp || uri.Scheme == Uri.UriSchemeHttps):
                    var webLink = new Hyperlink { NavigateUri = uri, Foreground = Ui.LinkBrush, UnderlineStyle = UnderlineStyle.None };
                    AddInlines(webLink.Inlines, l.Children, baseDirectory, onOpenMarkdown);
                    target.Add(webLink);
                    break;
                case MdLink l when ResolveLocalPath(l.Url, baseDirectory) is { } localPath:
                    var fileLink = new Hyperlink { Foreground = Ui.LinkBrush, UnderlineStyle = UnderlineStyle.None };
                    AddInlines(fileLink.Inlines, l.Children, baseDirectory, onOpenMarkdown);
                    fileLink.Click += async (_, _) => await OpenLocalTargetAsync(localPath, onOpenMarkdown);
                    target.Add(fileLink);
                    break;
                case MdLink l:
                    var plain = new Span { Foreground = Ui.LinkBrush };
                    AddInlines(plain.Inlines, l.Children, baseDirectory, onOpenMarkdown);
                    target.Add(plain);
                    break;
                case MdLineBreak:
                    target.Add(new LineBreak());
                    break;
            }
        }
    }

    /// <summary>解析 <c>file:///D:/path#L10</c> 或相对工作目录的本机文件路径；无法解析返回 null。</summary>
    internal static string? ResolveLocalPath(string? rawUrl, string? baseDirectory)
    {
        if (string.IsNullOrWhiteSpace(rawUrl))
        {
            return null;
        }
        var trimmed = rawUrl.Trim();
        var hash = trimmed.IndexOf('#', StringComparison.Ordinal);
        if (hash >= 0)
        {
            trimmed = trimmed[..hash];
        }
        if (trimmed.Length == 0)
        {
            return null;
        }
        if (Uri.TryCreate(trimmed, UriKind.Absolute, out var uri))
        {
            if (uri.IsFile)
            {
                return uri.LocalPath;
            }
            return null;
        }
        if (System.IO.Path.IsPathFullyQualified(trimmed))
        {
            return trimmed;
        }
        if (!string.IsNullOrWhiteSpace(baseDirectory))
        {
            try
            {
                return System.IO.Path.GetFullPath(System.IO.Path.Combine(baseDirectory, trimmed.Replace('/', System.IO.Path.DirectorySeparatorChar)));
            }
            catch (Exception ex) when (ex is ArgumentException or NotSupportedException or PathTooLongException)
            {
                return null;
            }
        }
        return null;
    }

    private static async Task OpenLocalTargetAsync(string path, Func<string, Task>? onOpenMarkdown)
    {
        if (Directory.Exists(path))
        {
            SessionActions.OpenInExplorer(path);
            return;
        }
        if (!File.Exists(path))
        {
            return;
        }
        var window = App.MainWindow;
        var root = window?.Content?.XamlRoot;
        var theme = (window?.Content as FrameworkElement)?.ActualTheme ?? ElementTheme.Default;
        if (MarkdownPreview.IsMarkdown(path))
        {
            if (onOpenMarkdown is not null)
            {
                await onOpenMarkdown(path);
            }
            else if (root is not null)
            {
                await MarkdownPreview.ShowAsync(root, theme, path);
            }
            return;
        }
        if (Attachments.Classify(path).Kind == AttachmentKind.Image && root is not null)
        {
            await ImagePreview.ShowAsync(root, theme, path);
            return;
        }
        if (!ImagePreview.OpenWithDefault(path))
        {
            SessionActions.RevealInExplorer(path);
        }
    }

    private static Border CodeBlock(MdCodeBlock code)
    {
        var grid = new Grid();
        grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });

        var header = new Grid { Padding = new Thickness(14, 6, 8, 6) };
        var lang = Ui.Text(string.IsNullOrWhiteSpace(code.Language) ? "代码" : code.Language, "TertiaryCaptionStyle");
        lang.VerticalAlignment = VerticalAlignment.Center;
        header.Children.Add(lang);
        var copy = Ui.CopyButton("复制", "复制代码", () => code.Code);
        copy.HorizontalAlignment = HorizontalAlignment.Right;
        header.Children.Add(copy);
        grid.Children.Add(header);

        var divider = new Rectangle { Height = 1, Style = Ui.Style("PaneDividerStyle") };
        Grid.SetRow(divider, 1);
        grid.Children.Add(divider);

        // 超过 18 行默认只显示前 14 行；复制按钮总是复制全文；支持按语言轻量语法着色
        var fold = MarkdownFold.Code(code.Code);
        var codeView = new RichTextBlock
        {
            FontFamily = Ui.Mono,
            FontSize = 13,
            LineHeight = 20,
            IsTextSelectionEnabled = true,
            TextWrapping = TextWrapping.NoWrap,
        };
        RenderHighlightedCode(codeView, fold.Preview, code.Language);

        var scroller = new ScrollViewer
        {
            Content = codeView,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Auto,
            VerticalScrollBarVisibility = ScrollBarVisibility.Disabled,
            HorizontalScrollMode = ScrollMode.Auto,
            VerticalScrollMode = ScrollMode.Disabled,
            Padding = new Thickness(14, 10, 14, 12),
        };
        Grid.SetRow(scroller, 2);
        grid.Children.Add(scroller);
        if (fold.Folded)
        {
            grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            var expanded = false;
            var toggle = new HyperlinkButton { Padding = new Thickness(14, 0, 14, 8), FontSize = 12.5 };
            void Update()
            {
                RenderHighlightedCode(codeView, expanded ? code.Code.TrimEnd('\n') : fold.Preview, code.Language);
                toggle.Content = expanded ? "收起代码" : $"展开全部代码（共 {fold.Lines} 行）";
            }
            toggle.Click += (_, _) =>
            {
                expanded = !expanded;
                Update();
            };
            Update();
            Grid.SetRow(toggle, 3);
            grid.Children.Add(toggle);
        }
        return new Border { Style = Ui.Style("MdCodeBorderStyle"), Child = grid };
    }

    private static void RenderHighlightedCode(RichTextBlock target, string source, string? language)
    {
        target.Blocks.Clear();
        var paragraph = new Paragraph();
        foreach (var span in CodeHighlighter.Highlight(source, language))
        {
            var run = new Run { Text = source.Substring(span.Start, span.Length) };
            var brush = span.Kind switch
            {
                CodeTokenKind.Keyword => Ui.CodeKeywordBrush,
                CodeTokenKind.StringLiteral => Ui.CodeStringBrush,
                CodeTokenKind.Comment => Ui.CodeCommentBrush,
                CodeTokenKind.Number => Ui.CodeNumberBrush,
                _ => null,
            };
            if (brush is not null)
            {
                run.Foreground = brush;
            }
            paragraph.Inlines.Add(run);
        }
        target.Blocks.Add(paragraph);
    }

    private static StackPanel List(MdList list, bool onAccent, string? baseDirectory, Func<string, Task>? onOpenMarkdown)
    {
        var panel = new StackPanel { Spacing = 7 };
        for (var n = 0; n < list.Items.Count; n++)
        {
            var row = new Grid { ColumnSpacing = 8 };
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(list.Ordered ? 26 : 18) });
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            var marker = new TextBlock
            {
                Text = list.Ordered ? $"{list.Start + n}." : "•",
                HorizontalAlignment = HorizontalAlignment.Right,
                LineHeight = 24,
                Opacity = onAccent ? 0.9 : 0.65,
            };
            if (onAccent)
            {
                marker.Style = Ui.Style("UserBubbleTextStyle");
            }
            row.Children.Add(marker);
            var content = new StackPanel { Spacing = 6 };
            var itemBlocks = list.Items[n];
            for (var bi = 0; bi < itemBlocks.Count; bi++)
            {
                content.Children.Add(RenderBlock(itemBlocks[bi], onAccent, isFirst: bi == 0, baseDirectory, onOpenMarkdown));
            }
            Grid.SetColumn(content, 1);
            row.Children.Add(content);
            panel.Children.Add(row);
        }
        return panel;
    }

    private static Border Table(MdTable table, string? baseDirectory, Func<string, Task>? onOpenMarkdown)
    {
        var grid = new Grid();
        for (var c = 0; c < table.Header.Count; c++)
        {
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        }
        for (var r = 0; r <= table.Rows.Count; r++)
        {
            grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        }

        void Cell(int row, int col, IReadOnlyList<MdInline> inlines, bool header)
        {
            var align = table.Aligns[col] switch
            {
                MdAlign.Center => TextAlignment.Center,
                MdAlign.Right => TextAlignment.Right,
                _ => TextAlignment.Left,
            };
            var cell = new Border
            {
                Style = Ui.Style(header ? "MdTableHeaderCellStyle" : "MdTableCellStyle"),
                Child = RichText(inlines, weight: header ? FontWeights.SemiBold : null, align: align,
                    baseDirectory: baseDirectory, onOpenMarkdown: onOpenMarkdown),
            };
            Grid.SetRow(cell, row);
            Grid.SetColumn(cell, col);
            grid.Children.Add(cell);
        }

        for (var c = 0; c < table.Header.Count; c++)
        {
            Cell(0, c, table.Header[c], header: true);
        }
        for (var r = 0; r < table.Rows.Count; r++)
        {
            for (var c = 0; c < table.Header.Count; c++)
            {
                Cell(r + 1, c, table.Rows[r][c], header: false);
            }
        }
        return new Border { Style = Ui.Style("MdTableBorderStyle"), Child = grid };
    }

    private static Border Quote(MdQuote quote, bool onAccent, string? baseDirectory, Func<string, Task>? onOpenMarkdown)
    {
        var panel = new StackPanel { Spacing = 8 };
        for (var i = 0; i < quote.Blocks.Count; i++)
        {
            panel.Children.Add(RenderBlock(quote.Blocks[i], onAccent, isFirst: i == 0, baseDirectory, onOpenMarkdown));
        }
        return new Border { Style = Ui.Style("MdQuoteStyle"), Child = panel, Opacity = 0.85 };
    }
}
