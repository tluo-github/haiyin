using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.RegularExpressions;

namespace Haiyin.Core.Skills;

/// <summary>
/// 快捷卡片（兼容 Mac 端 <c>HaiyinAction</c> JSON，未知字段忽略）。Windows 版只用 AI 对话型卡片：
/// 点开填一句话 / 拖文件，拼好开场白后在海印无黑框会话里启动处理。
/// </summary>
public sealed record ActionCard
{
    // ---- JSON 字段 ----
    public required string Name { get; init; }
    public string? Group { get; init; }
    public string? Icon { get; init; }
    public string? Color { get; init; }
    public string? Summary { get; init; }
    /// <summary>正式引用的技能名，开场白会加「请使用以下技能：…」。</summary>
    public IReadOnlyList<string>? Skills { get; init; }
    /// <summary>接受的文件：小写扩展名、<c>folder</c>、<c>*</c>；不写表示不需要文件。</summary>
    public IReadOnlyList<string>? Accept { get; init; }
    public bool? FilesOptional { get; init; }
    public string? Cwd { get; init; }
    public bool? Ai { get; init; }
    public bool? Terminal { get; init; }
    public string? Command { get; init; }
    public string? DefaultTool { get; init; }
    public string? ContextPrompt { get; init; }
    public string? InputLabel { get; init; }
    public string? Prompt { get; init; }
    public string? PromptPlaceholder { get; init; }
    public IReadOnlyList<string>? QuickPrompts { get; init; }
    public bool? Pinned { get; init; }

    // ---- 加载时填 ----
    [JsonIgnore]
    public string Id { get; init; } = "";
    [JsonIgnore]
    public string? Pack { get; init; }
    [JsonIgnore]
    public string? File { get; init; }
    [JsonIgnore]
    public bool IsBuiltin { get; init; }
    /// <summary>由技能直接生成的临时卡片对应的技能 id。</summary>
    [JsonIgnore]
    public string? SkillId { get; init; }

    public bool NeedsFiles => Accept is { Count: > 0 } && FilesOptional != true;

    public bool AcceptsAnyFile => Accept is { Count: > 0 };

    /// <summary>「请使用以下技能：a、b。」</summary>
    public string? SkillOpeningPrefix
    {
        get
        {
            var list = (Skills ?? []).Select(s => s.Trim()).Where(s => s.Length > 0).Distinct().ToList();
            return list.Count == 0 ? null : $"请使用以下技能：{string.Join("、", list)}。";
        }
    }

    /// <summary>这批文件是否都符合 <see cref="Accept"/>（<c>*</c> 表示任意）。</summary>
    public bool Accepts(IReadOnlyList<string> files)
    {
        ArgumentNullException.ThrowIfNull(files);
        if (Accept is not { Count: > 0 } accept || files.Count == 0)
        {
            return false;
        }
        if (accept.Contains("*"))
        {
            return true;
        }
        var allowed = accept.Select(a => a.Trim().TrimStart('.').ToLowerInvariant()).ToHashSet();
        return files.All(f => allowed.Contains(FileKind(f)));
    }

    public static string FileKind(string path) =>
        Directory.Exists(path) ? "folder" : Path.GetExtension(path).TrimStart('.').ToLowerInvariant();
}

/// <summary>卡片启动时的工作目录：手动选的 → 卡片 cwd（支持 ~ 与 %变量%）→ 第一个文件所在目录 → 兜底目录。</summary>
public static class CardLaunch
{
    public static string ResolveWorkingDirectory(ActionCard card, IReadOnlyList<string> files, string? chosen, string userProfile, string fallback)
    {
        ArgumentNullException.ThrowIfNull(card);
        ArgumentNullException.ThrowIfNull(files);
        if (!string.IsNullOrWhiteSpace(chosen) && Directory.Exists(chosen))
        {
            return Path.GetFullPath(chosen);
        }
        if (!string.IsNullOrWhiteSpace(card.Cwd))
        {
            var expanded = Environment.ExpandEnvironmentVariables(card.Cwd.Trim());
            if (expanded == "~" || expanded.StartsWith("~/", StringComparison.Ordinal) || expanded.StartsWith(@"~\", StringComparison.Ordinal))
            {
                expanded = Path.Combine(userProfile, expanded.Length > 2 ? expanded[2..] : "");
            }
            if (Directory.Exists(expanded))
            {
                return Path.GetFullPath(expanded);
            }
        }
        if (files.Count > 0)
        {
            var first = files[0];
            if (Directory.Exists(first))
            {
                return Path.GetFullPath(first);
            }
            if (Path.GetDirectoryName(Path.GetFullPath(first)) is { } parent && Directory.Exists(parent))
            {
                return parent;
            }
        }
        return fallback;
    }
}

/// <summary>卡片开场白拼装（与 Mac 端 HaiyinAction.renderPrompt 一致）。</summary>
public static partial class CardPrompt
{
    /// <summary>
    /// 依次拼：技能前缀、预埋上下文、用户输入（<c>{file} {files} {name} {stem} {dir}</c> 换成本次文件）、
    /// 用户输入没用占位符时再附上文件清单。
    /// </summary>
    public static string Render(ActionCard card, string? userPrompt, IReadOnlyList<string> files)
    {
        ArgumentNullException.ThrowIfNull(card);
        ArgumentNullException.ThrowIfNull(files);
        var context = (card.ContextPrompt ?? "").Trim();
        var raw = (userPrompt ?? "").Trim();
        var hasPlaceholder = PlaceholderRegex().IsMatch(raw);

        var userText = raw;
        if (hasPlaceholder)
        {
            var vars = new Dictionary<string, string> { ["files"] = string.Join("\n", files) };
            if (files.Count > 0)
            {
                var first = Path.TrimEndingDirectorySeparator(files[0]);
                vars["file"] = files[0];
                vars["dir"] = Path.GetDirectoryName(first) ?? "";
                vars["name"] = Path.GetFileName(first);
                vars["stem"] = Path.GetFileNameWithoutExtension(first);
            }
            userText = PlaceholderRegex().Replace(raw, m => vars.TryGetValue(m.Groups[1].Value, out var v) ? v : m.Value).Trim();
        }

        var segments = new List<string>();
        if (card.SkillOpeningPrefix is { } prefix)
        {
            segments.Add(prefix);
        }
        if (context.Length > 0)
        {
            segments.Add(context);
        }
        var fileList = string.Join("\n", files);
        if (userText.Length > 0)
        {
            if (files.Count > 0 && !hasPlaceholder)
            {
                segments.Add(files.Count == 1 && (userText.EndsWith('：') || userText.EndsWith(':'))
                    ? userText + fileList
                    : userText + "\n\n文件：\n" + fileList);
            }
            else
            {
                segments.Add(userText);
            }
        }
        else if (files.Count > 0 && !hasPlaceholder)
        {
            segments.Add("文件：\n" + fileList);
        }
        return string.Join("\n\n", segments);
    }

    [GeneratedRegex(@"\{(files|file|dir|name|stem)\}")]
    private static partial Regex PlaceholderRegex();
}

/// <summary>
/// 卡片加载：<c>%USERPROFILE%\.haiyin\cards\&lt;分组&gt;\*.json</c>（分组 = 文件夹名，id = 分组/文件名）。
/// 坏 JSON 跳过；Mac 专属的终端命令卡片（非 <c>ai: true</c>，或 <c>terminal: true</c>）跳过。
/// </summary>
public static class CardLoader
{
    private static readonly JsonSerializerOptions Json = new(JsonSerializerDefaults.Web)
    {
        ReadCommentHandling = JsonCommentHandling.Skip,
        AllowTrailingCommas = true,
    };

    public static ActionCard? Parse(string json, string id, string? pack, string? file)
    {
        try
        {
            var card = JsonSerializer.Deserialize<ActionCard>(json, Json);
            if (card is null || string.IsNullOrWhiteSpace(card.Name) || card.Ai != true || card.Terminal == true)
            {
                return null;
            }
            return card with { Id = id, Pack = pack, File = file, Group = card.Group ?? pack };
        }
        catch (JsonException)
        {
            return null;
        }
    }

    public static IReadOnlyList<ActionCard> LoadDirectory(string cardsRoot)
    {
        if (!Directory.Exists(cardsRoot))
        {
            return [];
        }
        var cards = new List<ActionCard>();
        foreach (var dir in Directory.EnumerateDirectories(cardsRoot).Order(StringComparer.OrdinalIgnoreCase))
        {
            var pack = Path.GetFileName(dir);
            foreach (var file in Directory.EnumerateFiles(dir, "*.json").Order(StringComparer.OrdinalIgnoreCase))
            {
                string text;
                try
                {
                    text = System.IO.File.ReadAllText(file);
                }
                catch (IOException)
                {
                    continue;
                }
                if (Parse(text, $"{pack}/{Path.GetFileNameWithoutExtension(file)}", pack, file) is { } card)
                {
                    cards.Add(card);
                }
            }
        }
        return cards;
    }

    /// <summary>由已登记技能生成的临时卡片（点技能直接开会话用，同 Mac 端 fromSkill）。</summary>
    public static ActionCard FromSkill(SkillEntry skill)
    {
        ArgumentNullException.ThrowIfNull(skill);
        return new ActionCard
        {
            Id = $"skill/{skill.Record.Id}",
            Name = skill.Record.Name,
            Group = "技能",
            Icon = "\uE90F",
            Summary = string.IsNullOrWhiteSpace(skill.Record.Description) ? $"原件位置：{skill.Record.Path}" : skill.Record.Description,
            Skills = [skill.Record.Id],
            Accept = ["*"],
            FilesOptional = true,
            Cwd = skill.Workspace ?? skill.Record.Path,
            Ai = true,
            ContextPrompt = "技能说明在本目录 SKILL.md，请按它帮我处理下面的需求。",
            InputLabel = "要做什么（可不填，直接开始）",
            PromptPlaceholder = "说一句要做什么",
            SkillId = skill.Record.Id,
        };
    }

    /// <summary>随 App 内置的高频中文卡片。</summary>
    public static IReadOnlyList<ActionCard> Builtins { get; } =
    [
        new()
        {
            Id = "builtin/doc-summary", IsBuiltin = true, Ai = true, Pack = "常用", Group = "常用",
            Name = "文档总结", Icon = "\uE8A5", Color = "blue",
            Summary = "拖入 PDF、Word、PPT 或文本，提炼要点、结论与待办",
            Accept = ["pdf", "doc", "docx", "ppt", "pptx", "txt", "md", "rtf"],
            ContextPrompt = "请阅读下面的文档，用中文输出：一段话概要、5 条以内要点、结论与待办事项；引用原文时注明位置。",
            InputLabel = "还有什么要求（可不填）",
            PromptPlaceholder = "例如：重点看风险部分",
            QuickPrompts = ["列出所有截止日期和负责人", "写成一页汇报提纲", "提炼成 3 句话"],
        },
        new()
        {
            Id = "builtin/sheet-tidy", IsBuiltin = true, Ai = true, Pack = "常用", Group = "常用",
            Name = "表格整理", Icon = "\uE80A", Color = "green",
            Summary = "拖入 Excel / CSV，清洗、汇总或转换格式，结果另存新文件",
            Accept = ["xlsx", "xls", "csv", "tsv"],
            ContextPrompt = "请处理下面的表格文件：先说明表结构和发现的问题，再按我的要求整理；不要改原文件，结果另存为新文件并告诉我路径。",
            InputLabel = "想怎么整理",
            PromptPlaceholder = "例如：按部门汇总金额，去掉重复行",
            QuickPrompts = ["去重并按日期排序", "按类别做透视汇总", "检查有没有异常值"],
        },
        new()
        {
            Id = "builtin/polish", IsBuiltin = true, Ai = true, Pack = "常用", Group = "常用",
            Name = "文字润色", Icon = "\uE70F", Color = "purple",
            Summary = "粘贴一段文字或拖入文档，改得更通顺、专业，保留原意",
            Accept = ["txt", "md", "doc", "docx"], FilesOptional = true,
            ContextPrompt = "请润色下面的中文文字：保留原意和关键信息，让表达更通顺、准确、专业；先给出修改后的全文，再列出主要改动。不要改动文件本身。",
            InputLabel = "要润色的文字（或拖入文件）",
            PromptPlaceholder = "把文字粘贴到这里",
            QuickPrompts = ["改得更正式", "改得更口语、亲切", "压缩到一半篇幅"],
        },
        new()
        {
            Id = "builtin/translate", IsBuiltin = true, Ai = true, Pack = "常用", Group = "常用",
            Name = "双语翻译", Icon = "\uF2B7", Color = "teal",
            Summary = "中英互译，保留格式与专业术语，可整篇文档翻译",
            Accept = ["txt", "md", "doc", "docx", "pdf"], FilesOptional = true,
            ContextPrompt = "请做中英互译：中文译成英文、英文译成中文；保留原有格式、数字和专有名词，术语前后一致。整篇文档请另存译文文件并告诉我路径。",
            InputLabel = "要翻译的文字（或拖入文件）",
            PromptPlaceholder = "把文字粘贴到这里",
            QuickPrompts = ["输出中英对照", "按商务邮件语气翻译"],
        },
        new()
        {
            Id = "builtin/wechat-tidy", IsBuiltin = true, Ai = true, Pack = "常用", Group = "常用",
            Name = "微信聊天整理", Icon = "\uE8BD", Color = "green",
            Summary = "拖入微信聊天导出文件或文件夹，梳理事项、结论与待办",
            Accept = ["*"],
            ContextPrompt = "下面是微信聊天记录导出。请按时间梳理：讨论了哪些事项、各自结论、谁负责什么待办（含截止时间）、还有哪些悬而未决的问题。",
            InputLabel = "还有什么要求（可不填）",
            PromptPlaceholder = "例如：只看和报价相关的内容",
            QuickPrompts = ["只列待办和负责人", "写成会议纪要"],
        },
    ];
}
