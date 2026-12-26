using System.Text.Json;
using Haiyin.Core.Models;

namespace Haiyin.Core.Roles;

/// <summary>读 Mac 端导出的角色 JSON：<c>{"presets":[…]}</c>、角色数组或单个角色。</summary>
public static class RoleImport
{
    /// <summary>解析失败抛 <see cref="InvalidDataException"/>。</summary>
    public static IReadOnlyList<Role> Parse(string json)
    {
        try
        {
            using var doc = JsonDocument.Parse(json);
            var root = doc.RootElement;
            var items = root.ValueKind switch
            {
                JsonValueKind.Array => root.EnumerateArray().ToList(),
                JsonValueKind.Object when Array(root, "presets") is { } p => p,
                JsonValueKind.Object when Array(root, "roles") is { } r => r,
                JsonValueKind.Object => [root],
                _ => [],
            };
            var roles = items.Where(i => i.ValueKind == JsonValueKind.Object && Text(i, "id") is not null).Select(ToRole).ToList();
            return roles.Count > 0 ? roles : throw new InvalidDataException("文件里没有角色（每个角色至少要有 id）。");
        }
        catch (JsonException ex)
        {
            throw new InvalidDataException("不是有效的 JSON 文件：" + ex.Message, ex);
        }
    }

    private static Role ToRole(JsonElement o)
    {
        var id = RoleLook.SanitizeId(Text(o, "id"));
        var isBrain = o.TryGetProperty("isBrain", out var b) ? b.ValueKind == JsonValueKind.True : Text(o, "role") == "brain";
        return new Role
        {
            Id = id,
            Name = Text(o, "name") ?? id,
            Summary = Text(o, "summary") ?? "",
            Project = Text(o, "project"),
            Color = RoleLook.ColorOf(Text(o, "color") ?? (isBrain ? "rose" : "cyan")).Key,
            IsBrain = isBrain,
            RuleFiles = Strings(o, "ruleFiles") ?? [],
            Prompt = Text(o, "prompt") ?? "",
            Tools = Strings(o, "tools") is { Count: > 0 } tools ? tools : ["claude", "agy"],
            Enabled = !o.TryGetProperty("enabled", out var e) || e.ValueKind != JsonValueKind.False,
        };
    }

    private static string? Text(JsonElement o, string name) =>
        o.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.String && v.GetString()!.Trim() is { Length: > 0 } s ? s : null;

    private static List<JsonElement>? Array(JsonElement o, string name) =>
        o.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.Array ? v.EnumerateArray().ToList() : null;

    private static List<string>? Strings(JsonElement o, string name) =>
        Array(o, name)?.Where(v => v.ValueKind == JsonValueKind.String).Select(v => v.GetString()!.Trim()).Where(s => s.Length > 0).Distinct().ToList();
}
