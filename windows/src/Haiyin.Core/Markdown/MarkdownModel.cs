namespace Haiyin.Core.Markdown;

public abstract record MdBlock;

public sealed record MdHeading(int Level, IReadOnlyList<MdInline> Inlines) : MdBlock;

public sealed record MdParagraph(IReadOnlyList<MdInline> Inlines) : MdBlock;

public sealed record MdCodeBlock(string? Language, string Code) : MdBlock;

public sealed record MdList(bool Ordered, int Start, IReadOnlyList<IReadOnlyList<MdBlock>> Items) : MdBlock;

public enum MdAlign
{
    None,
    Left,
    Center,
    Right,
}

public sealed record MdTable(
    IReadOnlyList<IReadOnlyList<MdInline>> Header,
    IReadOnlyList<MdAlign> Aligns,
    IReadOnlyList<IReadOnlyList<IReadOnlyList<MdInline>>> Rows) : MdBlock;

public sealed record MdQuote(IReadOnlyList<MdBlock> Blocks) : MdBlock;

public sealed record MdRule : MdBlock;

public abstract record MdInline;

public sealed record MdText(string Text) : MdInline;

public sealed record MdCode(string Code) : MdInline;

public sealed record MdBold(IReadOnlyList<MdInline> Children) : MdInline;

public sealed record MdItalic(IReadOnlyList<MdInline> Children) : MdInline;

public sealed record MdStrike(IReadOnlyList<MdInline> Children) : MdInline;

public sealed record MdLink(IReadOnlyList<MdInline> Children, string Url) : MdInline;

public sealed record MdLineBreak : MdInline;
