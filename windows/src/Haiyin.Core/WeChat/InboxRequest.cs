using System.Text.Json;
using System.Text.Json.Serialization;

namespace Haiyin.Core.WeChat;

/// <summary>一单收件（CLI → App 经命名管道传递）。文件已是最终路径（临时目录里的已复制）。</summary>
public sealed record InboxRequest
{
    public string Source { get; init; } = "wechatflow";
    public required string Chat { get; init; }
    /// <summary>默认选中的工具（只作参考，收件窗里可改）。</summary>
    public string? Agent { get; init; }
    /// <summary>默认选中的技能 id。</summary>
    public string? Skill { get; init; }
    public WeChatMeta? Meta { get; init; }
    public IReadOnlyList<string> Files { get; init; } = [];
    /// <summary>临时文件复制到的收件目录（没复制为 null）。</summary>
    public string? InboxDir { get; init; }
    public DateTimeOffset ReceivedAt { get; init; }
}

/// <summary>App 回执。</summary>
public sealed record InboxReply
{
    public bool Ok { get; init; }
    public bool Pending { get; init; }
    public string? Error { get; init; }
    public string? Workspace { get; init; }
    public IReadOnlyList<string> Warnings { get; init; } = [];
}

/// <summary>
/// <c>haiyin inbox</c> 参数（与 Mac 端 T52/T59 约定一致）：
/// <c>--source &lt;id&gt; --chat "&lt;群名&gt;" [--agent claude|agy] [--skill &lt;id&gt;] [--meta &lt;json&gt;] [--json] [--pick [new]] -- &lt;文件...&gt;</c>。
/// <c>--pick</c> 照收不报错（已无作用）；不带 <c>--chat</c> 时取第一个 .md 的文件名。
/// </summary>
public sealed record InboxArgs
{
    public string Source { get; init; } = "wechatflow";
    public string? Chat { get; init; }
    public string? Agent { get; init; }
    public string? Skill { get; init; }
    public string? MetaPath { get; init; }
    public bool Json { get; init; }
    public IReadOnlyList<string> Files { get; init; } = [];

    public static bool TryParse(IReadOnlyList<string> args, out InboxArgs result, out string? error)
    {
        ArgumentNullException.ThrowIfNull(args);
        result = new InboxArgs();
        error = null;
        var files = new List<string>();
        var onlyFiles = false;
        for (var i = 0; i < args.Count; i++)
        {
            var a = args[i];
            if (onlyFiles || !a.StartsWith("--", StringComparison.Ordinal))
            {
                files.Add(a);
                continue;
            }
            string? Value()
            {
                if (i + 1 >= args.Count || args[i + 1].StartsWith("--", StringComparison.Ordinal))
                {
                    return null;
                }
                return args[++i];
            }
            switch (a)
            {
                case "--":
                    onlyFiles = true;
                    break;
                case "--json":
                    result = result with { Json = true };
                    break;
                case "--pick":
                    if (i + 1 < args.Count && args[i + 1] == "new")
                    {
                        i++;
                    }
                    break;
                case "--source" or "--chat" or "--agent" or "--skill" or "--meta":
                    var v = Value();
                    if (v is null)
                    {
                        error = $"{a} 缺少取值";
                        return false;
                    }
                    result = a switch
                    {
                        "--source" => result with { Source = v },
                        "--chat" => result with { Chat = v },
                        "--agent" => result with { Agent = v },
                        "--skill" => result with { Skill = v },
                        _ => result with { MetaPath = v },
                    };
                    break;
                default:
                    error = $"不认识的参数：{a}";
                    return false;
            }
        }
        if (files.Count == 0)
        {
            error = "没有给要收件的文件（在 -- 后面列出聊天 .md 与附件）";
            return false;
        }
        var chat = string.IsNullOrWhiteSpace(result.Chat)
            ? files.FirstOrDefault(f => f.EndsWith(".md", StringComparison.OrdinalIgnoreCase)) is { } md ? Path.GetFileNameWithoutExtension(md) : null
            : result.Chat.Trim();
        if (string.IsNullOrWhiteSpace(chat))
        {
            error = "缺少 --chat（群名或聊天人）";
            return false;
        }
        result = result with { Chat = chat, Files = files };
        return true;
    }
}

public static class InboxJson
{
    public static readonly JsonSerializerOptions Options = new(JsonSerializerDefaults.Web)
    {
        DefaultIgnoreCondition = JsonIgnoreCondition.Never,
        Encoder = System.Text.Encodings.Web.JavaScriptEncoder.UnsafeRelaxedJsonEscaping,
    };

    public static string Serialize<T>(T value) => JsonSerializer.Serialize(value, Options);

    public static T? Deserialize<T>(string json) => JsonSerializer.Deserialize<T>(json, Options);
}
