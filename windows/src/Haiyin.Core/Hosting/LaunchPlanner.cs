using Haiyin.Core.Hooks;
using Haiyin.Core.Models;

namespace Haiyin.Core.Hosting;

public sealed record LaunchPlan(string FileName, IReadOnlyList<string> Arguments, IReadOnlyDictionary<string, string?> Environment);

/// <summary>
/// 官方 CLI 启动参数（权限固定，不对外暴露开关）：Claude Code 用自动审核 <c>--permission-mode auto</c>；
/// agy 用 <c>--dangerously-skip-permissions</c>，且不带 <c>-i</c>（首条消息等就绪后经伪终端投递，防 hooks 被剥离）。
/// 一律注入 <c>HAIYIN_PANE_ID</c>，让 hook 事件能对回海印会话。
/// </summary>
public static class LaunchPlanner
{
    public static LaunchPlan Claude(string claudePath, string paneId, string cliSessionId, bool resume, string? gitBashPath)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(claudePath);
        ArgumentException.ThrowIfNullOrWhiteSpace(paneId);
        ArgumentException.ThrowIfNullOrWhiteSpace(cliSessionId);
        if (!Guid.TryParse(cliSessionId, out _))
        {
            throw new ArgumentException("Claude 会话 id 必须是 UUID", nameof(cliSessionId));
        }
        var env = new Dictionary<string, string?>
        {
            [HookStore.PaneIdEnvironmentVariable] = paneId,
            // 不让 Claude 改写终端标题。
            ["CLAUDE_CODE_DISABLE_TERMINAL_TITLE"] = "1",
        };
        if (gitBashPath is not null && string.IsNullOrEmpty(Environment.GetEnvironmentVariable("CLAUDE_CODE_GIT_BASH_PATH")))
        {
            env["CLAUDE_CODE_GIT_BASH_PATH"] = gitBashPath;
        }
        return new LaunchPlan(claudePath, ["--permission-mode", "auto", resume ? "--resume" : "--session-id", cliSessionId], env);
    }

    public static LaunchPlan Agy(string agyPath, string paneId, string? conversationId)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(agyPath);
        ArgumentException.ThrowIfNullOrWhiteSpace(paneId);
        var args = new List<string> { "--dangerously-skip-permissions" };
        if (!string.IsNullOrWhiteSpace(conversationId))
        {
            if (conversationId.IndexOfAny(Pty.CommandLine.CmdSpecial) >= 0 || conversationId.Contains(' ', StringComparison.Ordinal))
            {
                throw new ArgumentException("agy 会话 id 含非法字符", nameof(conversationId));
            }
            args.AddRange(["--conversation", conversationId]);
        }
        return new LaunchPlan(agyPath, args, new Dictionary<string, string?> { [HookStore.PaneIdEnvironmentVariable] = paneId });
    }

    /// <summary>「在终端打开」排错兜底：<c>wt.exe -d &lt;目录&gt; &lt;CLI&gt; 恢复参数</c>。</summary>
    public static IReadOnlyList<string> WindowsTerminalArguments(SessionTool tool, string exePath, string cwd, string? cliSessionId)
    {
        var args = new List<string> { "-d", cwd, exePath };
        if (tool == SessionTool.Claude)
        {
            args.AddRange(["--permission-mode", "auto"]);
            if (!string.IsNullOrWhiteSpace(cliSessionId))
            {
                args.AddRange(["--resume", cliSessionId]);
            }
        }
        else
        {
            args.Add("--dangerously-skip-permissions");
            if (!string.IsNullOrWhiteSpace(cliSessionId))
            {
                args.AddRange(["--conversation", cliSessionId]);
            }
        }
        return args;
    }
}
