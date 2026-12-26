using System.Text;

namespace Haiyin.Core.Roles;

/// <summary>内置守则模板：一键生成到 <c>~/.haiyin/rules/</c> 并挂到当前角色，绝不覆盖用户已有同名文件。</summary>
public sealed record RuleTemplate(string FileName, string Title, string Summary, string Content);

public static class RuleTemplates
{
    public static IReadOnlyList<RuleTemplate> All { get; } =
    [
        new(
            "engineering-rules.md",
            "通用工程守则",
            "小步改动、改动前先读代码、改完跑单测并汇报结果",
            """
            # 通用工程守则

            - 动手前先读相关源码与测试，不凭空假设接口。
            - 只改任务范围内的文件，保持改动精简、风格与周边一致。
            - 改完必须跑编译与相关单测，确保零错误零警告；未测项照实说明。
            - 不擅自提交或推送代码，不安装未确认的新依赖。
            """),
        new(
            "review-rules.md",
            "代码审查守则",
            "优先查边界、并发、安全与回归风险，给可落地的最小修复建议",
            """
            # 代码审查守则

            - 优先指出功能缺陷、边界条件、资源泄漏、并发竞争与安全隐患。
            - 按严重程度（阻塞 / 建议 / 细节）分条列出，精确到文件路径与行号。
            - 尽量给出可直接落地的修复方案，不纠结无关代码风格。
            """),
        new(
            "writing-rules.md",
            "中文写作润色守则",
            "自然直白、保留原意、去 AI 腔与空泛套话",
            """
            # 中文写作润色守则

            - 忠实保留原文观点与事实，不编造数据或案例。
            - 语言精炼自然，去掉「总而言之」「值得注意的是」等模板套话。
            - 优先用短句和清晰小标题，方便快速扫读。
            """),
        new(
            "readonly-audit.md",
            "只读排查守则",
            "只读源码与日志定位根因，未经明确同意不改文件不执行写命令",
            """
            # 只读排查守则

            - 本会话仅做问题排查与方案分析，未经明确确认不得修改任何文件或运行有副作用的命令。
            - 给出结论时必须附上对应文件路径、关键代码位置与推理链路。
            """),
    ];

    /// <summary>在 <paramref name="rulesDir"/> 中确保模板文件存在（已有同名文件绝不覆盖），返回完整路径。</summary>
    public static string EnsureFile(string rulesDir, RuleTemplate template)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(rulesDir);
        ArgumentNullException.ThrowIfNull(template);
        Directory.CreateDirectory(rulesDir);
        var path = Path.Combine(rulesDir, template.FileName);
        if (!File.Exists(path))
        {
            File.WriteAllText(path, template.Content.TrimEnd() + "\n", new UTF8Encoding(encoderShouldEmitUTF8Identifier: false));
        }
        return path;
    }
}
