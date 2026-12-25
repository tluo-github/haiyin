namespace Haiyin.Core.Transcripts;

/// <summary>展开步骤后的一行：动词 + 对象（命令 / 文件名）+ 淡色目录；连续读取的多个文件合成一行。</summary>
public sealed record ToolRow(ToolKind Kind, string Verb, string Text, string? Folder, ToolCallStatus Status, string Tip)
{
    public static IReadOnlyList<ToolRow> Build(IReadOnlyList<TranscriptItem> tools)
    {
        ArgumentNullException.ThrowIfNull(tools);
        var rows = new List<ToolRow>();
        for (var i = 0; i < tools.Count; i++)
        {
            var end = i;
            while (end < tools.Count && IsMergeableRead(tools[end]))
            {
                end++;
            }
            if (end - i < 2)
            {
                rows.Add(For(tools[i]));
                continue;
            }
            var files = tools.Skip(i).Take(end - i).ToList();
            rows.Add(new ToolRow(ToolKind.Read, $"读取 {files.Count} 个文件", string.Join("、", files.Select(f => FileName(f.Target!.Trim()))), null,
                ToolCallStatus.Ok, string.Join('\n', files.Select(f => f.Target!.Trim()))));
            i = end - 1;
        }
        return rows;
    }

    public static ToolRow For(TranscriptItem tool)
    {
        ArgumentNullException.ThrowIfNull(tool);
        var kind = TimelineBlocks.Classify(tool.ToolName);
        var note = string.IsNullOrWhiteSpace(tool.Note) ? null : tool.Note.Trim();
        var target = string.IsNullOrWhiteSpace(tool.Target) ? null : tool.Target.Trim();
        var tip = tool.Detail ?? tool.Text;
        if (note is not null && !tip.Contains(note, StringComparison.Ordinal))
        {
            tip = note + "\n" + tip;
        }
        var verb = kind switch
        {
            ToolKind.Read => "读取",
            ToolKind.Write => "写入",
            ToolKind.Edit => "修改",
            ToolKind.Search => "搜索",
            ToolKind.Command => "运行",
            _ => "",
        };
        return target is null || kind == ToolKind.Other
            ? new ToolRow(kind, "", OneLine(note ?? tool.Text), null, tool.ToolStatus, tip)
            : kind switch
            {
                ToolKind.Command => new ToolRow(kind, verb, "$ " + OneLine(target), null, tool.ToolStatus, tip),
                ToolKind.Search => new ToolRow(kind, verb, OneLine(target), null, tool.ToolStatus, tip),
                _ => new ToolRow(kind, verb, FileName(target), FolderOf(target), tool.ToolStatus, tip),
            };
    }

    private static bool IsMergeableRead(TranscriptItem t) =>
        t.ToolStatus == ToolCallStatus.Ok && !string.IsNullOrWhiteSpace(t.Target) && TimelineBlocks.Classify(t.ToolName) == ToolKind.Read;

    private static string OneLine(string text) => text.ReplaceLineEndings(" ").Trim();

    private static string FileName(string path) =>
        path.TrimEnd('/', '\\') is { Length: > 0 } p && p[(p.LastIndexOfAny(['/', '\\']) + 1)..] is { Length: > 0 } name ? name : path;

    private static string? FolderOf(string path)
    {
        var p = path.TrimEnd('/', '\\');
        var cut = p.LastIndexOfAny(['/', '\\']);
        return cut > 0 ? p[..(cut + 1)] : null;
    }
}
