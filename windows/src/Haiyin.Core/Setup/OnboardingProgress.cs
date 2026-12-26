namespace Haiyin.Core.Setup;

/// <summary>引导向导里的单步状态。</summary>
public sealed record OnboardingStep(int Number, string Title, string Detail, bool Done);

/// <summary>首次启动引导向导状态计算（纯逻辑，便于单测）。</summary>
public static class OnboardingProgress
{
    public static bool IsReady(CliEnvironmentReport report)
    {
        ArgumentNullException.ThrowIfNull(report);
        return report.ClaudeReady || report.AgyReady;
    }

    /// <summary>尚未配好任意一个工具且用户未选择「稍后再说」时，在首次打开欢迎页弹出向导。</summary>
    public static bool ShouldShowOnLaunch(CliEnvironmentReport? report, bool dismissed) =>
        report is not null && !dismissed && !IsReady(report);

    /// <summary>按当前环境生成三步清单：1) 安装工具，2) 官方登录，3) 接入状态 hooks。</summary>
    public static IReadOnlyList<OnboardingStep> Steps(CliEnvironmentReport report)
    {
        ArgumentNullException.ThrowIfNull(report);
        var claudeInstalled = report.Claude.Installed && report.GitBashPath is not null;
        var anyInstalled = claudeInstalled || report.Agy.Installed;
        var installDetail = anyInstalled
            ? string.Join("、", new[]
            {
                claudeInstalled ? "Claude Code" : null,
                report.Agy.Installed ? "agy" : null,
            }.OfType<string>()) + " 已就位"
            : report.Claude.Installed && report.GitBashPath is null
                ? "已装 Claude Code，还缺 Git Bash（可在「权限与工具」一键安装）"
                : "Claude Code 或 agy 任选其一即可，全程图形界面一键安装";

        var claudeLoggedIn = report.Claude.Installed && report.ClaudeAuth?.LoggedIn == true;
        var anyLoggedIn = claudeLoggedIn || report.Agy.Installed;
        var loginDetail = claudeLoggedIn
            ? "Claude Code 已完成官方订阅登录"
            : report.Agy.Installed
                ? "agy 登录可在「账号与额度」里打开浏览器完成"
                : "用你自己的官方订阅在浏览器里完成登录，海印不注册新账号";

        var anyHooks = (claudeInstalled && report.ClaudeHooks.Installed) || (report.Agy.Installed && report.AgyHooks.Installed);
        var hooksDetail = anyHooks
            ? "已接入状态 hooks，海印可实时感知 AI 工作中 / 等回复 / 完成"
            : "只合并写入带 # haiyin-hook 标记的条目，用来感知会话状态，随时可一键移除";

        return
        [
            new OnboardingStep(1, "安装 AI 工具", installDetail, anyInstalled),
            new OnboardingStep(2, "完成官方登录", loginDetail, anyLoggedIn),
            new OnboardingStep(3, "接入状态 hooks", hooksDetail, anyHooks),
        ];
    }
}
