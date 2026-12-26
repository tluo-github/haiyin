using System.Text.Encodings.Web;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace Haiyin.Core.Setup;

/// <summary>
/// agy 第一次进一个文件夹会弹「Do you trust the contents of this project?」，后台没人点，首条消息会被这个弹窗吃掉。
/// 同 Mac 端：只读它的 <c>settings.json</c>，把已信任目录加上当前目录写成海印自己的临时文件，经官方 <c>--settings</c>
/// 传给这一次会话；不改 agy 的设置。
/// </summary>
public static class AgyWorkspaceTrust
{
    private static readonly JsonSerializerOptions Options = new() { Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping };

    public static string SettingsPath(string userProfile) => Path.Combine(userProfile, ".gemini", "antigravity-cli", "settings.json");

    /// <summary>本次会话用的设置 JSON；目录已信任返回 null。</summary>
    public static string? SessionSettings(string settingsPath, string directory)
    {
        var trusted = Trusted(settingsPath);
        var full = Path.TrimEndingDirectorySeparator(Path.GetFullPath(directory));
        if (trusted.Contains(full, StringComparer.OrdinalIgnoreCase))
        {
            return null;
        }
        // --settings 会整个覆盖这个键，原有的也要带上
        var list = new JsonArray([.. trusted.Append(full).Select(p => (JsonNode)p)]);
        return new JsonObject { ["trustedWorkspaces"] = list }.ToJsonString(Options);
    }

    private static List<string> Trusted(string path)
    {
        try
        {
            if (File.Exists(path) && JsonNode.Parse(File.ReadAllText(path)) is JsonObject root && root["trustedWorkspaces"] is JsonArray list)
            {
                return list.OfType<JsonValue>().Select(v => v.TryGetValue<string>(out var s) ? s : null).OfType<string>().ToList();
            }
        }
        catch (Exception ex) when (ex is JsonException or IOException or UnauthorizedAccessException)
        {
            // 读不到就只带当前目录
        }
        return [];
    }
}
