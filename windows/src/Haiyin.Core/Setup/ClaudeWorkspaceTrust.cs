using System.Text;
using System.Text.Encodings.Web;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace Haiyin.Core.Setup;

/// <summary>
/// 站长授权特例（2026-12-24，同 Mac）：海印托管启动 Claude Code 前，
/// 只把 <c>~/.claude.json</c> 里 <c>projects["&lt;工作目录&gt;"].hasTrustDialogAccepted</c> 置为 true，
/// 其他键值原样保留；已信任则不写。否则后台托管时「Trust this folder?」默认选「No, exit」会让会话直接退出。
/// </summary>
public static class ClaudeWorkspaceTrust
{
    private static readonly JsonSerializerOptions WriteOptions = new()
    {
        WriteIndented = true,
        Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping,
    };

    public static string ConfigPath(string userProfile) => Path.Combine(userProfile, ".claude.json");

    /// <summary>Claude 在 Windows 上的项目键：正斜杠、去掉末尾斜杠（盘符根保留 <c>D:/</c>）。</summary>
    public static string ProjectKey(string directory)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(directory);
        var full = Path.GetFullPath(directory).Replace('\\', '/');
        var trimmed = full.TrimEnd('/');
        return trimmed.EndsWith(':') ? trimmed + "/" : trimmed;
    }

    public static bool IsTrusted(string configPath, string directory)
    {
        var root = TryLoad(configPath);
        return root?["projects"]?[ProjectKey(directory)]?["hasTrustDialogAccepted"] is JsonValue v &&
               v.TryGetValue<bool>(out var trusted) && trusted;
    }

    /// <summary>确保已信任；返回是否写了文件。配置文件存在但不是合法 JSON 时报错，不覆盖。</summary>
    public static bool EnsureTrusted(string configPath, string directory)
    {
        var key = ProjectKey(directory);
        JsonObject root;
        if (File.Exists(configPath))
        {
            root = JsonNode.Parse(File.ReadAllText(configPath, Encoding.UTF8)) as JsonObject
                ?? throw new InvalidDataException($"{configPath} 不是 JSON 对象，已跳过写入。");
        }
        else
        {
            root = new JsonObject();
        }

        var projects = root["projects"] switch
        {
            JsonObject p => p,
            null => (JsonObject)(root["projects"] = new JsonObject()),
            _ => throw new InvalidDataException($"{configPath} 里的 projects 格式异常，已跳过写入。"),
        };
        var entry = projects[key] switch
        {
            JsonObject e => e,
            null => (JsonObject)(projects[key] = new JsonObject()),
            _ => throw new InvalidDataException($"{configPath} 里的 projects[\"{key}\"] 格式异常，已跳过写入。"),
        };
        if (entry["hasTrustDialogAccepted"] is JsonValue v && v.TryGetValue<bool>(out var already) && already)
        {
            return false;
        }

        entry["hasTrustDialogAccepted"] = true;
        var temp = configPath + ".haiyin-tmp";
        File.WriteAllText(temp, root.ToJsonString(WriteOptions), new UTF8Encoding(false));
        File.Move(temp, configPath, overwrite: true);
        return true;
    }

    private static JsonObject? TryLoad(string path)
    {
        try
        {
            return File.Exists(path) ? JsonNode.Parse(File.ReadAllText(path, Encoding.UTF8)) as JsonObject : null;
        }
        catch (Exception ex) when (ex is JsonException or IOException)
        {
            return null;
        }
    }
}
