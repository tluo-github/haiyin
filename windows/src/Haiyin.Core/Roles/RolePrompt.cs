using System.Text;
using Haiyin.Core.Models;

namespace Haiyin.Core.Roles;

/// <summary>
/// 把角色变成启动时交给 AI 的内容。Claude 合成一个文件，用官方 <c>--append-system-prompt-file</c> 附加；
/// agy 没有对应参数，拼进开场消息让它自己读守则文件。
/// </summary>
public static class RolePrompt
{
    /// <summary>
    /// 守则文件的实际路径：绝对路径与 <c>~</c> 原样用；相对名先找工作目录的 <c>docs\rules\</c>，再找 <c>~/.haiyin/rules/</c>。
    /// 找不到返回 null。
    /// </summary>
    public static string? ResolveRule(string rule, string? cwd, string rulesDir, string userProfile)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(rule);
        var name = rule.Trim().Replace('/', '\\');
        if (name.StartsWith("~\\", StringComparison.Ordinal))
        {
            name = Path.Combine(userProfile, name[2..]);
        }
        if (Path.IsPathFullyQualified(name))
        {
            return File.Exists(name) ? name : null;
        }
        var candidates = new List<string>();
        if (!string.IsNullOrWhiteSpace(cwd))
        {
            candidates.Add(Path.Combine(cwd, "docs", "rules", name));
        }
        candidates.Add(Path.Combine(rulesDir, name));
        return candidates.FirstOrDefault(File.Exists);
    }

    /// <summary>角色里找不到的守则文件。</summary>
    public static IReadOnlyList<string> MissingRules(Role role, string? cwd, string rulesDir, string userProfile)
    {
        ArgumentNullException.ThrowIfNull(role);
        return role.RuleFiles.Where(r => ResolveRule(r, cwd, rulesDir, userProfile) is null).ToList();
    }

    /// <summary>Claude 的附加系统提示词：各守则全文 + 角色提示词；都没有返回 null。</summary>
    public static string? SystemPrompt(Role role, string? cwd, string rulesDir, string userProfile)
    {
        ArgumentNullException.ThrowIfNull(role);
        var parts = role.RuleFiles
            .Select(r => ResolveRule(r, cwd, rulesDir, userProfile))
            .OfType<string>()
            .Select(p => File.ReadAllText(p, Encoding.UTF8).Trim())
            .Append(role.Prompt.Trim())
            .Where(t => t.Length > 0)
            .ToList();
        return parts.Count == 0 ? null : string.Join("\n\n", parts) + "\n";
    }

    /// <summary>agy 的开场消息：先读守则，再是角色提示词与用户第一句话；角色为空时原样返回。</summary>
    public static string? OpeningMessage(Role role, string? message, string? cwd, string rulesDir, string userProfile)
    {
        ArgumentNullException.ThrowIfNull(role);
        var rules = role.RuleFiles.Select(r => ResolveRule(r, cwd, rulesDir, userProfile)).OfType<string>().ToList();
        var text = string.Join("\n\n", new[] { role.Prompt.Trim(), message?.Trim() ?? "" }.Where(t => t.Length > 0));
        if (rules.Count == 0)
        {
            return text.Length == 0 ? null : text;
        }
        var read = $"请先阅读 {string.Join(" 和 ", rules)} 并严格遵守其中的全部守则";
        return text.Length == 0 ? read + "，读完回复「已读守则，待命中」。" : $"{read}。\n\n{text}";
    }

    /// <summary>设置页里的启动内容预览。</summary>
    public static string Preview(Role role, SessionTool tool, string rulesDir, string userProfile)
    {
        ArgumentNullException.ThrowIfNull(role);
        if (role.RuleFiles.Count == 0 && string.IsNullOrWhiteSpace(role.Prompt))
        {
            return "（没有守则也没有提示词，直接空白启动）";
        }
        // 相对名要到开会话时才知道落在哪个项目，预览里显示原名
        string Shown(string rule) => ResolveRule(rule, null, rulesDir, userProfile) ?? rule;
        if (tool == SessionTool.Claude)
        {
            var parts = role.RuleFiles.Select(r => $"【自动附带 {Shown(r)} 全文】").Append(role.Prompt.Trim()).Where(t => t.Length > 0);
            return string.Join("\n\n", parts) + "\n\n（作为附加系统提示词，不占对话）";
        }
        var opening = role.RuleFiles.Count == 0
            ? role.Prompt.Trim()
            : $"请先阅读 {string.Join(" 和 ", role.RuleFiles.Select(Shown))} 并严格遵守其中的全部守则。\n\n{role.Prompt.Trim()}".TrimEnd();
        return opening + "\n\n（拼在第一句话前面发出）";
    }
}
