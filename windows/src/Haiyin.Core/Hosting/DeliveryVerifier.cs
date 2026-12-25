using System.Text;
using Haiyin.Core.Hooks;
using Haiyin.Core.Models;

namespace Haiyin.Core.Hosting;

/// <summary>单次投递的回执状态。</summary>
public enum DeliveryStatus
{
    Sending,
    Confirmed,
    Unconfirmed,
}

/// <summary>正在等待回执确认的用户发送记录。</summary>
public sealed record PendingSend(string Id, string Text, DateTimeOffset SentAt, DeliveryStatus Status);

/// <summary>单次轮询检查 hooks 的结果。</summary>
public enum DeliveryProbeOutcome
{
    Pending,
    Confirmed,
    ActivityObserved,
}

/// <summary>
/// 投递回执确认（对齐 Mac <c>DeliveryProbe</c> / <c>PendingSends</c>）：
/// 用去空白前 40 字指纹核对 hooks 的 <c>UserPromptSubmit</c> / <c>PreInvocation</c> 事件，
/// 或核对 agy 日志的 <c>HandleUserInput</c> 行，确认 AI 确实收到了消息；未收到时在安全窗口内补一次回车。
/// </summary>
public static class DeliveryVerifier
{
    public const int FingerprintLength = 40;

    /// <summary>去掉全部空白后取前 40 字符作为匹配指纹。</summary>
    public static string Fingerprint(string? text)
    {
        if (string.IsNullOrWhiteSpace(text))
        {
            return "";
        }
        var sb = new StringBuilder(Math.Min(FingerprintLength, text.Length));
        foreach (var ch in text)
        {
            if (!char.IsWhiteSpace(ch))
            {
                sb.Append(ch);
                if (sb.Length >= FingerprintLength)
                {
                    break;
                }
            }
        }
        return sb.ToString();
    }

    /// <summary>核对 hooks 状态快照里是否已收到本轮投递回执。</summary>
    public static DeliveryProbeOutcome CheckHooks(
        IEnumerable<HookStateRecord> records,
        SessionTool tool,
        string paneId,
        double sentEpoch,
        string fingerprint)
    {
        ArgumentNullException.ThrowIfNull(records);
        var activity = false;
        foreach (var r in records)
        {
            if (r.PaneId != paneId || r.UpdatedAtEpoch < sentEpoch - 0.5)
            {
                continue;
            }
            var isSubmit = tool == SessionTool.Claude
                ? r.Event == "UserPromptSubmit"
                : r.Event is "PreInvocation" or "UserPromptSubmit";
            if (isSubmit)
            {
                if (string.IsNullOrEmpty(fingerprint) || string.IsNullOrWhiteSpace(r.LastPrompt))
                {
                    return DeliveryProbeOutcome.Confirmed;
                }
                if (Normalize(r.LastPrompt).Contains(fingerprint, StringComparison.Ordinal))
                {
                    return DeliveryProbeOutcome.Confirmed;
                }
            }
            if (r.Event is "PreToolUse" or "PostToolUse" or "Stop" or "Notification")
            {
                activity = true;
            }
        }
        return activity ? DeliveryProbeOutcome.ActivityObserved : DeliveryProbeOutcome.Pending;
    }

    /// <summary>核对 agy 日志尾部是否已记录本次发送的 <c>HandleUserInput</c>。</summary>
    public static bool CheckAgyLog(string? logTail, string sentText)
    {
        if (string.IsNullOrEmpty(logTail) || string.IsNullOrWhiteSpace(sentText))
        {
            return false;
        }
        foreach (var received in AgyStartupLog.ReceivedInputs(logTail))
        {
            if (AgyStartupLog.InputMatches(received, sentText))
            {
                return true;
            }
        }
        return false;
    }

    private static string Normalize(string text)
    {
        var sb = new StringBuilder(text.Length);
        foreach (var ch in text)
        {
            if (!char.IsWhiteSpace(ch))
            {
                sb.Append(ch);
            }
        }
        return sb.ToString();
    }
}
