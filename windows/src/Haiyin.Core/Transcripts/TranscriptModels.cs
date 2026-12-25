namespace Haiyin.Core.Transcripts;

public enum TranscriptItemKind
{
    /// <summary>用户消息。</summary>
    User,
    /// <summary>AI 正式回复。</summary>
    Reply,
    /// <summary>工具调用（界面上折叠成一行摘要）。</summary>
    Tool,
    /// <summary>AI 询问（AskUserQuestion / ask_question），单独渲染成卡片。</summary>
    Question,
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
    /// <summary>工具调用的完整参数摘要（命令、文件路径等，可多行，展开时显示）。</summary>
    public string? Detail { get; init; }
    /// <summary>AI 给这次工具调用写的一句说明（如 Bash 的 description）。</summary>
    public string? Note { get; init; }
    /// <summary>工具调用的主要对象：命令、文件路径、搜索词或网址（原文，不截断）。</summary>
    public string? Target { get; init; }
    /// <summary>询问内容（仅 <see cref="TranscriptItemKind.Question"/>）。</summary>
    public AgentQuestionPrompt? Question { get; init; }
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
