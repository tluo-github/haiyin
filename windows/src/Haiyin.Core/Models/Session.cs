using System.Diagnostics.CodeAnalysis;

namespace Haiyin.Core.Models;

/// <summary>托管的官方 CLI（Codex 已停用，不接）。</summary>
public enum SessionTool
{
    Claude,
    Agy,
}

public static class SessionTools
{
    public static string ToWire(this SessionTool tool) => tool switch
    {
        SessionTool.Claude => "claude",
        SessionTool.Agy => "agy",
        _ => throw new ArgumentOutOfRangeException(nameof(tool), tool, null),
    };

    public static bool TryParse([NotNullWhen(true)] string? value, out SessionTool tool)
    {
        switch (value?.Trim().ToLowerInvariant())
        {
            case "claude":
                tool = SessionTool.Claude;
                return true;
            case "agy":
                tool = SessionTool.Agy;
                return true;
            default:
                tool = default;
                return false;
        }
    }

    public static SessionTool Parse(string value) =>
        TryParse(value, out var tool) ? tool : throw new FormatException($"未知的 CLI 工具：{value}");
}

/// <summary>会话状态（只由 hooks 上报与托管进程存活驱动）。除 <see cref="Offline"/> 外都算在线。</summary>
public static class SessionStatus
{
    public const string Offline = "offline";
    public const string Idle = "idle";
    public const string Working = "working";
    public const string Waiting = "waiting";
    public const string Done = "done";
    public const string Error = "error";

    public static bool IsOnline(string? status) =>
        !string.IsNullOrWhiteSpace(status) && !string.Equals(status, Offline, StringComparison.OrdinalIgnoreCase);
}

/// <summary>一次对话会话。</summary>
public sealed record Session
{
    public required string Id { get; init; }
    public string Title { get; init; } = "";
    public required SessionTool Tool { get; init; }
    public string? WorkspaceId { get; init; }
    public required string Cwd { get; init; }
    public string? CliSessionId { get; init; }
    public string? TranscriptPath { get; init; }
    public string Status { get; init; } = SessionStatus.Offline;
    public string? WechatChatName { get; init; }
    /// <summary>新建时选的角色；没选为 null（自由对话）。</summary>
    public string? RoleId { get; init; }
    /// <summary>用的 Claude 副账号名；null 为主账号。</summary>
    public string? Account { get; init; }
    /// <summary>首次写入时由 Store 填写，之后不变。</summary>
    public DateTimeOffset CreatedAt { get; init; }
    /// <summary>由 Store 写入时自动刷新。</summary>
    public DateTimeOffset UpdatedAt { get; init; }

    public bool IsOnline => SessionStatus.IsOnline(Status);

    public static string NewId() => Guid.NewGuid().ToString("N");
}
