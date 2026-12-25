using Haiyin.Core.Transcripts;

namespace Haiyin.App.Services;

/// <summary>按会话保存还没发出去的输入与附件（只在内存里，海印退出即丢；发送成功后清空）。</summary>
internal static class DraftStore
{
    private sealed record Draft(string Text, IReadOnlyList<Attachment> Attachments);

    private static readonly Dictionary<string, Draft> Drafts = new(StringComparer.Ordinal);

    public static void Save(string sessionId, string text, IReadOnlyList<Attachment> attachments)
    {
        if (string.IsNullOrEmpty(sessionId))
        {
            return;
        }
        if (string.IsNullOrEmpty(text) && attachments.Count == 0)
        {
            Drafts.Remove(sessionId);
            return;
        }
        Drafts[sessionId] = new Draft(text, attachments.ToList());
    }

    public static (string Text, IReadOnlyList<Attachment> Attachments)? Load(string sessionId) =>
        Drafts.TryGetValue(sessionId, out var d) ? (d.Text, d.Attachments) : null;

    public static void Clear(string sessionId) => Drafts.Remove(sessionId);

    public static void ClearAll() => Drafts.Clear();
}
