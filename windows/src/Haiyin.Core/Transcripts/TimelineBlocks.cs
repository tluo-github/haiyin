namespace Haiyin.Core.Transcripts;

public enum TimelineBlockKind
{
    User,
    Reply,
    /// <summary>连续的工具调用，界面上折叠成一个胶囊。</summary>
    Tools,
    Question,
}

public enum ToolKind
{
    Read,
    Write,
    Edit,
    Command,
    Search,
    Other,
}

/// <summary>对话页的一块：一条消息、一组连续工具调用或一张询问卡片。</summary>
public sealed record TimelineBlock(TimelineBlockKind Kind, IReadOnlyList<TranscriptItem> Items)
{
    public TranscriptItem First => Items[0];

    /// <summary>内容相同（含工具状态）的块视为相同，界面据此决定要不要重建。</summary>
    public bool SameAs(TimelineBlock? other) =>
        other is not null && other.Kind == Kind && other.Items.Count == Items.Count && other.Items.SequenceEqual(Items);
}

public static class TimelineBlocks
{
    public static IReadOnlyList<TimelineBlock> Build(IReadOnlyList<TranscriptItem> items)
    {
        ArgumentNullException.ThrowIfNull(items);
        var blocks = new List<TimelineBlock>();
        List<TranscriptItem>? tools = null;
        foreach (var item in items)
        {
            if (item.Kind == TranscriptItemKind.Tool)
            {
                tools ??= [];
                tools.Add(item);
                continue;
            }
            if (tools is not null)
            {
                blocks.Add(new TimelineBlock(TimelineBlockKind.Tools, tools));
                tools = null;
            }
            blocks.Add(new TimelineBlock(item.Kind switch
            {
                TranscriptItemKind.User => TimelineBlockKind.User,
                TranscriptItemKind.Question => TimelineBlockKind.Question,
                _ => TimelineBlockKind.Reply,
            }, [item]));
        }
        if (tools is not null)
        {
            blocks.Add(new TimelineBlock(TimelineBlockKind.Tools, tools));
        }
        return blocks;
    }

    /// <summary>是不是一轮（两条用户消息之间）里的最后一条回复。</summary>
    public static bool IsRoundLastReply(IReadOnlyList<TimelineBlock> blocks, int index)
    {
        ArgumentNullException.ThrowIfNull(blocks);
        if (blocks[index].Kind != TimelineBlockKind.Reply)
        {
            return false;
        }
        for (var i = index + 1; i < blocks.Count; i++)
        {
            if (blocks[i].Kind is TimelineBlockKind.Reply or TimelineBlockKind.User)
            {
                return blocks[i].Kind == TimelineBlockKind.User;
            }
        }
        return true;
    }

    public static ToolKind Classify(string? toolName) => (toolName ?? "").Trim() switch
    {
        "Read" or "NotebookRead" or "view_file" or "read_file" or "list_dir" or "LS" => ToolKind.Read,
        "Write" or "write_to_file" or "write_file" or "create_file" => ToolKind.Write,
        "Edit" or "MultiEdit" or "NotebookEdit" or "replace_file_content" or "multi_replace_file_content" or "edit_file" => ToolKind.Edit,
        "Bash" or "PowerShell" or "run_command" or "BashOutput" or "KillShell" => ToolKind.Command,
        "Grep" or "Glob" or "WebSearch" or "WebFetch" or "grep_search" or "find_by_name" or "search_web" or "read_url_content" => ToolKind.Search,
        _ => ToolKind.Other,
    };

    public static string KindLabel(ToolKind kind) => kind switch
    {
        ToolKind.Read => "读",
        ToolKind.Write => "写",
        ToolKind.Edit => "改",
        ToolKind.Command => "运行",
        ToolKind.Search => "搜索",
        _ => "其他",
    };

    /// <summary>胶囊摘要，如「读 2 · 改 1 · 运行 3 · 失败 1」；界面要把失败单独标红时不含失败数。</summary>
    public static string Summary(IReadOnlyList<TranscriptItem> tools, bool withFailed = true)
    {
        ArgumentNullException.ThrowIfNull(tools);
        var parts = tools
            .GroupBy(t => Classify(t.ToolName))
            .OrderBy(g => g.Key)
            .Select(g => $"{KindLabel(g.Key)} {g.Count()}")
            .ToList();
        var failed = tools.Count(t => t.ToolStatus == ToolCallStatus.Failed);
        if (withFailed && failed > 0)
        {
            parts.Add($"失败 {failed}");
        }
        return string.Join(" · ", parts);
    }
}
