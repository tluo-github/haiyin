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
    public static LaunchPlan Claude(string claudePath, string paneId, string cliSessionId, bool resume, string? gitBashPath,
        string? configDir = null, string? systemPromptFile = null, string? model = null)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(claudePath);
        ArgumentException.ThrowIfNullOrWhiteSpace(paneId);
        ArgumentException.ThrowIfNullOrWhiteSpace(cliSessionId);
        if (!Guid.TryParse(cliSessionId, out _))
        {
            throw new ArgumentException("Claude 会话 id 必须是 UUID", nameof(cliSessionId));
        }
        var validatedModel = ValidateModel(model);
        var env = new Dictionary<string, string?>
        {
            [HookStore.PaneIdEnvironmentVariable] = paneId,
            // 不让 Claude 改写终端标题。
            ["CLAUDE_CODE_DISABLE_TERMINAL_TITLE"] = "1",
            // 追加 TaskCreate / TaskUpdate 等步骤工具，海印据此显示步骤条。不能改用 --tools：那是白名单，会清空 Bash / Read / Edit 等内置工具。
            ["CLAUDE_CODE_ENABLE_TODO_TOOLS"] = "1",
        };
        if (gitBashPath is not null && string.IsNullOrEmpty(Environment.GetEnvironmentVariable("CLAUDE_CODE_GIT_BASH_PATH")))
        {
            env["CLAUDE_CODE_GIT_BASH_PATH"] = gitBashPath;
        }
        if (configDir is not null)
        {
            env[Accounts.ClaudeAccounts.ConfigDirVariable] = configDir;
        }
        var args = new List<string> { "--permission-mode", "auto", resume ? "--resume" : "--session-id", cliSessionId };
        if (validatedModel is not null)
        {
            args.AddRange(["--model", validatedModel]);
        }
        if (systemPromptFile is not null)
        {
            args.AddRange(["--append-system-prompt-file", systemPromptFile]);
        }
        return new LaunchPlan(claudePath, args, env);
    }

    public static LaunchPlan Agy(string agyPath, string paneId, string? conversationId, string? settingsFile = null, bool noServer = false, string? model = null)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(agyPath);
        ArgumentException.ThrowIfNullOrWhiteSpace(paneId);
        var validatedModel = ValidateModel(model);
        var args = new List<string> { "--dangerously-skip-permissions" };
        if (noServer)
        {
            // 带账号启动时不连共享 server，免得连上用别的账号跑着的实例
            args.Add("--no-server");
        }
        if (validatedModel is not null)
        {
            args.AddRange(["--model", validatedModel]);
        }
        if (!string.IsNullOrWhiteSpace(conversationId))
        {
            if (conversationId.IndexOfAny(Pty.CommandLine.CmdSpecial) >= 0 || conversationId.Contains(' ', StringComparison.Ordinal))
            {
                throw new ArgumentException("agy 会话 id 含非法字符", nameof(conversationId));
            }
            args.AddRange(["--conversation", conversationId]);
        }
        if (settingsFile is not null)
        {
            args.AddRange(["--settings", settingsFile]);
        }
        return new LaunchPlan(agyPath, args, new Dictionary<string, string?> { [HookStore.PaneIdEnvironmentVariable] = paneId });
    }

    /// <summary>校验可选模型名：留空返回 null（沿用 CLI 默认）；非空不允许空白、控制字符或 cmd 特殊符号。</summary>
    internal static string? ValidateModel(string? model)
    {
        if (string.IsNullOrWhiteSpace(model))
        {
            return null;
        }
        var trimmed = model.Trim();
        if (trimmed.Any(c => char.IsWhiteSpace(c) || char.IsControl(c)) || trimmed.IndexOfAny(Pty.CommandLine.CmdSpecial) >= 0)
        {
            throw new ArgumentException("模型名含非法空格或特殊字符。", nameof(model));
        }
        return trimmed;
    }

    /// <summary>「在终端打开」：<c>wt.exe new-tab --title &lt;会话名&gt; -d &lt;目录&gt; haiyin.exe attach &lt;会话 id&gt;</c>，附着到后台正在跑的会话。</summary>
    /// <param name="cwd">标签页起始目录；目录已不存在时传 null。</param>
    public static IReadOnlyList<string> TerminalAttachArguments(string cliExe, string sessionId, string pipeName, string? title, string? cwd)
    {
        var name = Pty.ConPtySession.OneLine(title ?? "").Trim().TrimStart('-').Trim();
        var args = new List<string> { "new-tab", "--title", EscapeForTerminal(name.Length == 0 ? "海印会话" : name), "--suppressApplicationTitle" };
        if (cwd is not null)
        {
            args.AddRange(["-d", EscapeForTerminal(cwd)]);
        }
        args.Add(EscapeForTerminal(cliExe));
        args.AddRange(AttachArguments(sessionId, pipeName));
        return args;
    }

    /// <summary><c>haiyin.exe</c> 的附着参数。管道名显式传：新标签页不一定继承海印的环境变量。</summary>
    public static IReadOnlyList<string> AttachArguments(string sessionId, string pipeName) => ["attach", sessionId, "--pipe", pipeName];

    /// <summary>Windows Terminal 把参数里的分号当命令分隔符，要写成 <c>\;</c>。</summary>
    private static string EscapeForTerminal(string value) => value.Replace(";", "\\;", StringComparison.Ordinal);
}
