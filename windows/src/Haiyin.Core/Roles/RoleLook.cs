using System.Text;

namespace Haiyin.Core.Roles;

public sealed record RoleColor(string Key, string Hex, string Label);

/// <summary>角色的颜色、英文 ID 规则与常用模板。</summary>
public static class RoleLook
{
    public static readonly IReadOnlyList<RoleColor> Colors =
    [
        new("rose", "#D6246E", "玫红"),
        new("cyan", "#0D9488", "青绿"),
        new("indigo", "#5046D0", "靛蓝"),
        new("amber", "#B45F06", "琥珀"),
        new("emerald", "#15803D", "翠绿"),
        new("purple", "#7E22CE", "紫罗兰"),
        new("slate", "#475569", "石板灰"),
    ];

    public static RoleColor ColorOf(string? key) =>
        Colors.FirstOrDefault(c => string.Equals(c.Key, key?.Trim(), StringComparison.OrdinalIgnoreCase)) ?? Colors[1];

    /// <summary>合法 ID：小写字母、数字、<c>_</c>、<c>-</c>，且不是 <c>none</c>（与 Mac 端相同）。</summary>
    public static bool IsValidId(string? id) =>
        !string.IsNullOrEmpty(id) && id != "none" && id.All(c => c is >= 'a' and <= 'z' or >= '0' and <= '9' or '_' or '-');

    /// <summary>清洗成合法 ID；清完为空返回 <c>role</c>。</summary>
    public static string SanitizeId(string? raw)
    {
        var sb = new StringBuilder();
        foreach (var c in (raw ?? "").Trim().ToLowerInvariant())
        {
            if (c is >= 'a' and <= 'z' or >= '0' and <= '9' or '_' or '-')
            {
                sb.Append(c);
            }
            else if (sb.Length > 0 && sb[^1] != '-')
            {
                sb.Append('-');
            }
        }
        var id = sb.ToString().Trim('-', '_');
        return IsValidId(id) ? id : "role";
    }

    public static string UniqueId(string? raw, IEnumerable<string> taken)
    {
        var used = taken.ToHashSet(StringComparer.OrdinalIgnoreCase);
        var id = SanitizeId(raw);
        if (!used.Contains(id))
        {
            return id;
        }
        var n = 2;
        while (used.Contains($"{id}-{n}"))
        {
            n++;
        }
        return $"{id}-{n}";
    }

    /// <summary>「新建」菜单里的模板（与 Mac 端同一套）。</summary>
    public static readonly IReadOnlyList<Models.Role> Templates =
    [
        new() { Id = "brain", Name = "调度大脑", Summary = "项目总控角色，附带大脑守则 BRAIN.md。", Color = "rose", IsBrain = true, RuleFiles = ["BRAIN.md"] },
        new() { Id = "worker", Name = "开发工人", Summary = "代码开发与任务执行，附带工人守则 WORKER.md。", Color = "cyan", RuleFiles = ["WORKER.md"] },
        new() { Id = "report-check", Name = "报表核对", Summary = "核对资金头寸、台账差异与统计口径，先给结论再列差异表。", Color = "emerald", Prompt = "你是严谨的报表核对助手。先给总体结论与差异汇总表，再逐条指出具体行列与原因；金额核对保留原始精度，不编造缺失数据。" },
        new() { Id = "ops-duty", Name = "运维值班", Summary = "日志排障、变更单复核与告警分析，改操作前必须确认。", Color = "amber", Prompt = "你是运维值班助手。排查问题先给根因判断和最小验证命令；涉及生产变更或删除操作必须先说明影响面并等我确认。" },
        new() { Id = "writing", Name = "公文与汇报", Summary = "起草工作汇报、邮件与制度说明，结构清晰、结论先行。", Color = "indigo", Prompt = "帮我整理和起草中文汇报或说明：结论先行、分点清晰、语言克制专业，去掉空话套话。" },
        new() { Id = "meeting", Name = "会议纪要", Summary = "把原始记录整理成结论、待办事项与负责人清单。", Color = "purple", Prompt = "帮我将会议记录整理为：1) 核心结论 2) 待办事项（含负责人与时间节点） 3) 待确认风险。" },
        new() { Id = "research", Name = "资料调研", Summary = "阅读多份文档并提炼对比结论与关键引用。", Color = "slate", Prompt = "帮我梳理并对比多份资料：先用表格总结核心异同，所有结论标出对应出处文件或章节。" },
    ];
}
