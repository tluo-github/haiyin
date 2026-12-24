using System.Text;
using Haiyin.Core.Models;

namespace Haiyin.Core.Transcripts;

/// <summary>定位会话 JSONL：优先用 hook 给出的 transcript_path，没有时按 Claude Code 的目录规则推算。</summary>
public static class TranscriptLocator
{
    /// <summary>Claude Code：<c>~/.claude/projects/&lt;工作目录里非字母数字都换成 -&gt;/&lt;会话 id&gt;.jsonl</c>。</summary>
    public static string ClaudeTranscriptPath(string userProfile, string cwd, string sessionId)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(userProfile);
        ArgumentException.ThrowIfNullOrWhiteSpace(cwd);
        ArgumentException.ThrowIfNullOrWhiteSpace(sessionId);
        var sb = new StringBuilder(cwd.Length);
        foreach (var c in Path.TrimEndingDirectorySeparator(cwd))
        {
            sb.Append(char.IsAsciiLetterOrDigit(c) ? c : '-');
        }
        return Path.Combine(userProfile, ".claude", "projects", sb.ToString(), sessionId + ".jsonl");
    }

    public static string? Resolve(Session session, string userProfile)
    {
        ArgumentNullException.ThrowIfNull(session);
        if (!string.IsNullOrWhiteSpace(session.TranscriptPath))
        {
            return session.TranscriptPath;
        }
        return session.Tool == SessionTool.Claude && !string.IsNullOrWhiteSpace(session.CliSessionId)
            ? ClaudeTranscriptPath(userProfile, session.Cwd, session.CliSessionId)
            : null;
    }
}
