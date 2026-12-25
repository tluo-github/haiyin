using Haiyin.Core.Models;
using Haiyin.Core.Transcripts;

namespace Haiyin.App.Services;

/// <summary>右栏要展示的当前会话信息（对话页汇报给主窗口）。</summary>
internal sealed record SessionPaneInfo(
    Session Session,
    bool Running,
    Workspace? Workspace,
    int Messages,
    long TurnOutputTokens,
    long TotalInputTokens,
    long TotalOutputTokens,
    IReadOnlyList<SessionFile> Files);
