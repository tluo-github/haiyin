using System.Text.Json.Serialization;
using Haiyin.Core.Models;

namespace Haiyin.Core.Hooks;

/// <summary>hook 判出的会话状态（与 Mac 端同名同义）。</summary>
[JsonConverter(typeof(JsonStringEnumConverter<HookState>))]
public enum HookState
{
    [JsonStringEnumMemberName("idle")]
    Idle,
    [JsonStringEnumMemberName("working")]
    Working,
    [JsonStringEnumMemberName("waiting")]
    Waiting,
    [JsonStringEnumMemberName("done")]
    Done,
    [JsonStringEnumMemberName("error")]
    Error,
    [JsonStringEnumMemberName("off")]
    Off,
}

public static class HookStates
{
    /// <summary>映射到 <see cref="SessionStatus"/>（<c>off</c> → 离线）。</summary>
    public static string ToSessionStatus(this HookState state) => state switch
    {
        HookState.Idle => SessionStatus.Idle,
        HookState.Working => SessionStatus.Working,
        HookState.Waiting => SessionStatus.Waiting,
        HookState.Done => SessionStatus.Done,
        HookState.Error => SessionStatus.Error,
        _ => SessionStatus.Offline,
    };
}

/// <summary>
/// 单个会话的最新 hook 快照：<c>%USERPROFILE%\.haiyin\hooks\state\&lt;工具&gt;-&lt;会话ID&gt;.json</c>。
/// <see cref="PaneId"/> 来自海印托管进程注入的环境变量 <c>HAIYIN_PANE_ID</c>（即海印会话 id）。
/// </summary>
public sealed record HookStateRecord
{
    public required string Tool { get; init; }
    public required string SessionId { get; init; }
    public string? TranscriptPath { get; init; }
    public string? Cwd { get; init; }
    public string? PaneId { get; init; }
    public required string Event { get; init; }
    public HookState State { get; init; }
    public string? Detail { get; init; }
    public string? WaitingDetail { get; init; }
    public string? ErrorDetail { get; init; }
    /// <summary>AI 最后一句回复（截 500 字）。</summary>
    public string? LastReply { get; init; }
    /// <summary>最近一条用户指令（截 200 字）。</summary>
    public string? LastPrompt { get; init; }
    public string? SessionSource { get; init; }
    public double? StartedAtEpoch { get; init; }
    public required string UpdatedAt { get; init; }
    public double UpdatedAtEpoch { get; init; }

    /// <summary>与同一会话上一份快照合并：补齐缺失元信息、保留最近指令和上一句回复；SessionStart 视为新会话。</summary>
    public HookStateRecord MergeWith(HookStateRecord? previous)
    {
        if (previous is null)
        {
            return this with { StartedAtEpoch = StartedAtEpoch ?? UpdatedAtEpoch };
        }
        var merged = this with
        {
            TranscriptPath = TranscriptPath ?? previous.TranscriptPath,
            Cwd = Cwd ?? previous.Cwd,
            PaneId = PaneId ?? previous.PaneId,
        };
        if (Event == "SessionStart")
        {
            return merged with { StartedAtEpoch = StartedAtEpoch ?? UpdatedAtEpoch };
        }
        return merged with
        {
            SessionSource = SessionSource ?? previous.SessionSource,
            StartedAtEpoch = StartedAtEpoch ?? previous.StartedAtEpoch ?? previous.UpdatedAtEpoch,
            LastPrompt = LastPrompt ?? previous.LastPrompt,
            LastReply = Event == "UserPromptSubmit" ? LastReply : LastReply ?? previous.LastReply,
            WaitingDetail = State == HookState.Waiting ? WaitingDetail : null,
            ErrorDetail = State == HookState.Error ? ErrorDetail : null,
        };
    }
}

/// <summary>追加到 <c>hooks\events-YYYYMMDD.jsonl</c> 的单行事件。</summary>
public sealed record HookEventLine(
    string Ts,
    string Tool,
    string SessionId,
    string? TranscriptPath,
    string? PaneId,
    string? Cwd,
    string Event,
    HookState State,
    string? Detail,
    string? LastPrompt,
    string? LastReply,
    string? SessionSource)
{
    public static HookEventLine From(HookStateRecord r)
    {
        ArgumentNullException.ThrowIfNull(r);
        return new(r.UpdatedAt, r.Tool, r.SessionId, r.TranscriptPath, r.PaneId, r.Cwd, r.Event, r.State,
            r.Detail ?? r.WaitingDetail ?? r.ErrorDetail, r.LastPrompt, r.LastReply, r.SessionSource);
    }
}
