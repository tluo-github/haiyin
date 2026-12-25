using Haiyin.Core.Markdown;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Documents;
using Microsoft.UI.Xaml.Shapes;
using Windows.UI.Text;

namespace Haiyin.App.Views;

/// <summary>
/// 把 <see cref="MarkdownParser"/> 的结果渲染成原生控件：标题、段落、列表、引用、分隔线、
/// 代码块（等宽 + 一键复制 + 横向滚动）、表格（按列均分、单元格换行不截断）。文字都可选中复制。
/// </summary>
internal static class MarkdownView
{
    private static readonly double[] HeadingSizes = [22, 19, 17, 15, 14, 14];

    /// <param name="onAccent">渲染在强调色背景上（用户气泡）时，文字改用对应前景色。</param>
    public static StackPanel Render(string markdown, bool onAccent = false)
    {
        var panel = new StackPanel { Spacing = 10 };
        foreach (var block in MarkdownParser.Parse(markdown))
        {
            panel.Children.Add(RenderBlock(block, onAccent));
        }
        return panel;
    }

    private static UIElement RenderBlock(MdBlock block, bool onAccent) => block switch
    {
        MdHeading h => RichText(h.Inlines, onAccent, HeadingSizes[Math.Clamp(h.Level, 1, 6) - 1], FontWeights.SemiBold),
        MdParagraph p => RichText(p.Inlines, onAccent),
        MdCodeBlock c => CodeBlock(c),
        MdList l => List(l, onAccent),
        MdTable t => Table(t),
        MdQuote q => Quote(q, onAccent),
        MdRule => new Rectangle { Style = Ui.Style("MdRuleStyle"), Margin = new Thickness(0, 4, 0, 4) },
        _ => new TextBlock(),
    };

    private static RichTextBlock RichText(IReadOnlyList<MdInline> inlines, bool onAccent = false, double? size = null, FontWeight? weight = null, TextAlignment align = TextAlignment.Left)
    {
        var paragraph = new Paragraph();
        AddInlines(paragraph.Inlines, inlines);
        var rtb = new RichTextBlock
        {
            IsTextSelectionEnabled = true,
            TextWrapping = TextWrapping.Wrap,
            LineHeight = size is null ? 22 : 0,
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

    private static void AddInlines(InlineCollection target, IReadOnlyList<MdInline> inlines)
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
                    AddInlines(bold.Inlines, b.Children);
                    target.Add(bold);
                    break;
                case MdItalic i:
                    var italic = new Italic();
                    AddInlines(italic.Inlines, i.Children);
                    target.Add(italic);
                    break;
                case MdStrike s:
                    var strike = new Span { TextDecorations = TextDecorations.Strikethrough };
                    AddInlines(strike.Inlines, s.Children);
                    target.Add(strike);
                    break;
                case MdLink l when Uri.TryCreate(l.Url, UriKind.Absolute, out var uri) && (uri.Scheme == Uri.UriSchemeHttp || uri.Scheme == Uri.UriSchemeHttps):
                    var link = new Hyperlink { NavigateUri = uri };
                    AddInlines(link.Inlines, l.Children);
                    target.Add(link);
                    break;
                case MdLink l:
                    var plain = new Underline();
                    AddInlines(plain.Inlines, l.Children);
                    target.Add(plain);
                    break;
                case MdLineBreak:
                    target.Add(new LineBreak());
                    break;
            }
        }
    }

    private static Border CodeBlock(MdCodeBlock code)
    {
        var grid = new Grid { RowSpacing = 2, Padding = new Thickness(12, 6, 6, 10) };
        grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });

        var header = new Grid();
        header.Children.Add(Ui.Text(code.Language ?? "代码", "TertiaryCaptionStyle"));
        var copy = Ui.SubtleButton("\uE8C8", "复制", "复制代码", (_, _) => Ui.CopyText(code.Code));
        copy.HorizontalAlignment = HorizontalAlignment.Right;
        header.Children.Add(copy);
        grid.Children.Add(header);

        // 超过 18 行默认只显示前 14 行；复制按钮总是复制全文
        var fold = MarkdownFold.Code(code.Code);
        var text = new TextBlock
        {
            Text = fold.Preview,
            FontFamily = Ui.Mono,
            FontSize = 13,
            IsTextSelectionEnabled = true,
            TextWrapping = TextWrapping.NoWrap,
        };
        var scroller = new ScrollViewer
        {
            Content = text,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Auto,
            VerticalScrollBarVisibility = ScrollBarVisibility.Disabled,
            HorizontalScrollMode = ScrollMode.Auto,
            VerticalScrollMode = ScrollMode.Disabled,
            Padding = new Thickness(0, 0, 6, 6),
        };
        Grid.SetRow(scroller, 1);
        grid.Children.Add(scroller);
        if (fold.Folded)
        {
            grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            var expanded = false;
            var toggle = new HyperlinkButton { Padding = new Thickness(0, 2, 0, 0), FontSize = 12.5 };
            void Update()
            {
                text.Text = expanded ? code.Code.TrimEnd('\n') : fold.Preview;
                toggle.Content = expanded ? "收起代码" : $"展开全部代码（共 {fold.Lines} 行）";
            }
            toggle.Click += (_, _) =>
            {
                expanded = !expanded;
                Update();
            };
            Update();
            Grid.SetRow(toggle, 2);
            grid.Children.Add(toggle);
        }
        return new Border { Style = Ui.Style("MdCodeBorderStyle"), Child = grid };
    }

    private static StackPanel List(MdList list, bool onAccent)
    {
        var panel = new StackPanel { Spacing = 6 };
        for (var n = 0; n < list.Items.Count; n++)
        {
            var row = new Grid { ColumnSpacing = 6 };
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(list.Ordered ? 26 : 16) });
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            var marker = new TextBlock
            {
                Text = list.Ordered ? $"{list.Start + n}." : "•",
                HorizontalAlignment = HorizontalAlignment.Right,
                LineHeight = 22,
            };
            if (onAccent)
            {
                marker.Style = Ui.Style("UserBubbleTextStyle");
            }
            row.Children.Add(marker);
            var content = new StackPanel { Spacing = 6 };
            foreach (var block in list.Items[n])
            {
                content.Children.Add(RenderBlock(block, onAccent));
            }
            Grid.SetColumn(content, 1);
            row.Children.Add(content);
            panel.Children.Add(row);
        }
        return panel;
    }

    private static Border Table(MdTable table)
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
                Child = RichText(inlines, weight: header ? FontWeights.SemiBold : null, align: align),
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

    private static Border Quote(MdQuote quote, bool onAccent)
    {
        var panel = new StackPanel { Spacing = 8 };
        foreach (var block in quote.Blocks)
        {
            panel.Children.Add(RenderBlock(block, onAccent));
        }
        return new Border { Style = Ui.Style("MdQuoteStyle"), Child = panel, Opacity = 0.85 };
    }
}
