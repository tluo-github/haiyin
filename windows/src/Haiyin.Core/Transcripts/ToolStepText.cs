namespace Haiyin.Core.Transcripts;

/// <summary>步骤列表里一步的文字：标题说清在做什么，第二行只放命令之类的细节（没有就为 null），两行不重复。</summary>
public sealed record ToolStepText(string Title, string? Detail)
{
    public static ToolStepText For(TranscriptItem tool)
    {
        ArgumentNullException.ThrowIfNull(tool);
        var note = string.IsNullOrWhiteSpace(tool.Note) ? null : tool.Note.Trim();
        var target = string.IsNullOrWhiteSpace(tool.Target) ? null : tool.Target.Trim();
        if (target is null)
        {
            return new ToolStepText(note ?? tool.Text, null);
        }
        return TimelineBlocks.Classify(tool.ToolName) switch
        {
            ToolKind.Read => new ToolStepText(note ?? "读取 " + FileName(target), null),
            ToolKind.Write => new ToolStepText(note ?? "写入 " + FileName(target), null),
            ToolKind.Edit => new ToolStepText(note ?? "修改 " + FileName(target), null),
            ToolKind.Search => new ToolStepText(note ?? "搜索 " + target, null),
            ToolKind.Command => new ToolStepText(note ?? "执行命令", target),
            _ => new ToolStepText(note ?? tool.Text, null),
        };
    }

    private static string FileName(string path) =>
        path.TrimEnd('/', '\\') is { Length: > 0 } p && p[(p.LastIndexOfAny(['/', '\\']) + 1)..] is { Length: > 0 } name ? name : path;
}
