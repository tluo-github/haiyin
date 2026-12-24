namespace Haiyin.Core.Transcripts;

public enum TranscriptItemKind
{
    /// <summary>用户消息。</summary>
    User,
    /// <summary>AI 正式回复。</summary>
    Reply,
    /// <summary>工具调用（界面上折叠成一行摘要）。</summary>
    Tool,
}

public enum ToolCallStatus
{
    Pending,
    Ok,
    Failed,
}

/// <summary>会话时间线上的一条。</summary>
public sealed record TranscriptItem
{
    public required TranscriptItemKind Kind { get; init; }
    public string Text { get; init; } = "";
    public DateTimeOffset? Timestamp { get; init; }
    /// <summary>工具名（仅 <see cref="TranscriptItemKind.Tool"/>）。</summary>
    public string? ToolName { get; init; }
    /// <summary>工具调用 id，用来回填执行结果。</summary>
    public string? ToolCallId { get; init; }
    public ToolCallStatus ToolStatus { get; init; } = ToolCallStatus.Pending;
}

/// <summary>某天某模型的 token 用量汇总。</summary>
public sealed record DailyModelUsage(
    string Day,
    string Model,
    long TokensIn,
    long TokensOut,
    long TokensCacheRead,
    long TokensCacheWrite,
    long Requests);
