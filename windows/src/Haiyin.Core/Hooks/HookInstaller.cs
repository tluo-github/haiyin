using System.Text;
using System.Text.Encodings.Web;
using System.Text.Json;
using System.Text.Json.Nodes;
using Haiyin.Core.Models;

namespace Haiyin.Core.Hooks;

/// <summary>对一个配置文件做安装 / 卸载的结果。</summary>
public enum HookAction
{
    Installed,
    Updated,
    Unchanged,
    Removed,
}

public sealed record HookOperationResult(SessionTool Tool, string Path, HookAction Action, bool BackedUp);

public sealed record HookTargetStatus(SessionTool Tool, string Path, bool FileExists, bool Installed, bool HasBackup);

/// <summary>
/// 各家 AI CLI hooks 配置的零破坏接入：
/// <list type="bullet">
/// <item>只写带 <c># haiyin-hook</c> 标记、且只调用 <c>haiyin.exe hook &lt;工具&gt;</c> 的条目，追加在已有条目之后；</item>
/// <item>首次改写前备份为 <c>&lt;原文件&gt;.haiyin-bak</c>；卸载只删带标记的条目，其他人的配置原样保留；</item>
/// <item>原文件不是合法 JSON 时报错，绝不覆盖。</item>
/// </list>
/// Windows 版 Claude Code 用 Git Bash 执行 hook 命令，所以命令用 bash 单引号包路径、<c>#</c> 之后是注释；
/// agy 用 <c>cmd /c</c> 执行，单引号无效、双引号会被它转义坏，所以用反斜杠路径 + <c>^</c> 转义（标记成为多余参数，CLI 会忽略）。
/// </summary>
public static class HookInstaller
{
    public const string Marker = "# haiyin-hook";
    public const string BackupSuffix = ".haiyin-bak";
    public const string AgyHookKey = "haiyin";

    private static readonly string[] AgyFlatEvents = ["SessionStart", "PreInvocation", "PostInvocation", "Stop"];
    private static readonly string[] AgyGroupedEvents = ["PreToolUse", "PostToolUse"];

    public static readonly IReadOnlyList<string> ClaudeEvents =
    [
        "SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse",
        "PermissionRequest", "Notification", "Stop", "StopFailure", "SessionEnd",
    ];

    /// <summary>这些事件在 Claude 配置里按惯例带 <c>"matcher": ""</c>。</summary>
    private static readonly HashSet<string> MatcherEvents =
        ["SessionStart", "SessionEnd", "PreToolUse", "PostToolUse", "PermissionRequest", "Notification"];

    private static readonly JsonSerializerOptions WriteOptions = new()
    {
        WriteIndented = true,
        Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping,
    };

    private static readonly JsonDocumentOptions ReadOptions = new()
    {
        CommentHandling = JsonCommentHandling.Skip,
        AllowTrailingCommas = true,
    };

    public static string ClaudeSettingsPath(string userProfile) => Path.Combine(userProfile, ".claude", "settings.json");

    public static string AgyHooksPath(string userProfile) => Path.Combine(userProfile, ".gemini", "config", "hooks.json");

    public static string TargetPath(SessionTool tool, string userProfile) =>
        tool == SessionTool.Claude ? ClaudeSettingsPath(userProfile) : AgyHooksPath(userProfile);

    /// <summary>
    /// Claude：<c>'C:/Users/me/.haiyin/bin/haiyin.exe' hook claude   # haiyin-hook</c>；
    /// agy：<c>C:\Users\me\.haiyin\bin\haiyin.exe hook agy   # haiyin-hook</c>。
    /// </summary>
    public static string HookCommand(SessionTool tool, string cliPath)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(cliPath);
        return tool == SessionTool.Claude
            ? BashCommand(tool, cliPath)
            : $"{CmdEscape(cliPath.Replace('/', '\\'))} hook {tool.ToWire()}   {Marker}";
    }

    private static string CmdEscape(string path)
    {
        var sb = new StringBuilder(path.Length);
        foreach (var c in path)
        {
            if (" &()^,;=!'`~+{}[]".Contains(c, StringComparison.Ordinal))
            {
                sb.Append('^');
            }
            sb.Append(c);
        }
        return sb.ToString();
    }

    /// <summary>
    /// 1.6.0 及以前给 agy 写的是 bash 写法，在 cmd 里一条都跑不起来。只在已接入、且命令正是「同一个 haiyin.exe 的旧写法」时换成新写法；
    /// 没接入、已是新写法、指向别的 haiyin.exe 都不动。返回是否改了。
    /// </summary>
    public static bool RepairAgy(string path, string cliPath)
    {
        if (!File.Exists(path) || Load(path)[AgyHookKey] is not JsonObject existing
            || !JsonNode.DeepEquals(existing, AgySpec(BashCommand(SessionTool.Agy, cliPath))))
        {
            return false;
        }
        InstallAgy(path, cliPath);
        return true;
    }

    private static string BashCommand(SessionTool tool, string cliPath)
    {
        var bashPath = cliPath.Replace('\\', '/');
        return $"'{bashPath.Replace("'", "'\\''", StringComparison.Ordinal)}' hook {tool.ToWire()}   {Marker}";
    }

    public static HookOperationResult Install(SessionTool tool, string configPath, string cliPath) =>
        tool == SessionTool.Claude ? InstallClaude(configPath, cliPath) : InstallAgy(configPath, cliPath);

    public static HookOperationResult Uninstall(SessionTool tool, string configPath) =>
        tool == SessionTool.Claude ? UninstallClaude(configPath) : UninstallAgy(configPath);

    public static HookTargetStatus Status(SessionTool tool, string configPath)
    {
        var exists = File.Exists(configPath);
        bool installed;
        try
        {
            installed = exists && (tool == SessionTool.Claude ? IsInstalledClaude(Load(configPath)) : IsInstalledAgy(Load(configPath)));
        }
        catch (Exception ex) when (ex is JsonException or IOException or InvalidDataException)
        {
            installed = false;
        }
        return new HookTargetStatus(tool, configPath, exists, installed, File.Exists(configPath + BackupSuffix));
    }

    // ---------- Claude Code：settings.json 的 hooks.<事件>[].hooks[] ----------

    public static HookOperationResult InstallClaude(string path, string cliPath)
    {
        var command = HookCommand(SessionTool.Claude, cliPath);
        var root = Load(path);
        var hooks = ChildOrNew(root, "hooks", path, () => new JsonObject());
        var changed = false;
        var hadManaged = false;

        foreach (var evt in ClaudeEvents)
        {
            var groups = ChildOrNew(hooks, evt, path, () => new JsonArray());
            var found = false;
            foreach (var handler in Handlers(groups))
            {
                if (!IsManaged(handler))
                {
                    continue;
                }
                hadManaged = true;
                found = true;
                if (handler["command"]?.GetValue<string>() != command || handler["type"]?.GetValue<string>() != "command")
                {
                    handler["type"] = "command";
                    handler["command"] = command;
                    changed = true;
                }
            }
            if (!found)
            {
                var group = new JsonObject();
                if (MatcherEvents.Contains(evt))
                {
                    group["matcher"] = "";
                }
                group["hooks"] = new JsonArray(new JsonObject { ["type"] = "command", ["command"] = command });
                // 追加到末尾，不改变已有条目的顺序。
                groups.Add(group);
                changed = true;
            }
        }

        if (!changed)
        {
            return new HookOperationResult(SessionTool.Claude, path, HookAction.Unchanged, false);
        }
        var backedUp = BackupOnce(path);
        Save(path, root);
        return new HookOperationResult(SessionTool.Claude, path, hadManaged ? HookAction.Updated : HookAction.Installed, backedUp);
    }

    public static HookOperationResult UninstallClaude(string path)
    {
        if (!File.Exists(path))
        {
            return new HookOperationResult(SessionTool.Claude, path, HookAction.Unchanged, false);
        }
        var root = Load(path);
        if (root["hooks"] is not JsonObject hooks)
        {
            return new HookOperationResult(SessionTool.Claude, path, HookAction.Unchanged, false);
        }

        var changed = false;
        foreach (var evt in hooks.Select(p => p.Key).ToList())
        {
            if (hooks[evt] is not JsonArray groups)
            {
                continue;
            }
            var eventChanged = RemoveManagedFromGroups(groups);
            if (eventChanged)
            {
                changed = true;
                if (groups.Count == 0)
                {
                    hooks.Remove(evt);
                }
            }
        }

        if (!changed)
        {
            return new HookOperationResult(SessionTool.Claude, path, HookAction.Unchanged, false);
        }
        var backedUp = BackupOnce(path);
        Save(path, root);
        return new HookOperationResult(SessionTool.Claude, path, HookAction.Removed, backedUp);
    }

    internal static bool IsInstalledClaude(JsonObject root) =>
        root["hooks"] is JsonObject hooks &&
        ClaudeEvents.All(evt => hooks[evt] is JsonArray groups && Handlers(groups).Any(IsManaged));

    // ---------- agy：hooks.json 里独占一个 "haiyin" 键 ----------

    private static JsonObject AgySpec(string command)
    {
        JsonObject Handler() => new() { ["type"] = "command", ["command"] = command, ["timeout"] = 5 };
        JsonArray Flat() => new(Handler());
        JsonArray Grouped() => new(new JsonObject { ["matcher"] = "", ["hooks"] = new JsonArray(Handler()) });
        return new JsonObject
        {
            ["SessionStart"] = Flat(),
            ["PreInvocation"] = Flat(),
            ["PreToolUse"] = Grouped(),
            ["PostToolUse"] = Grouped(),
            ["PostInvocation"] = Flat(),
            ["Stop"] = Flat(),
        };
    }

    public static HookOperationResult InstallAgy(string path, string cliPath)
    {
        var desired = AgySpec(HookCommand(SessionTool.Agy, cliPath));
        var root = Load(path);
        var hadExisting = root.ContainsKey(AgyHookKey);
        if (root[AgyHookKey] is JsonObject existing && JsonNode.DeepEquals(existing, desired))
        {
            return new HookOperationResult(SessionTool.Agy, path, HookAction.Unchanged, false);
        }
        root[AgyHookKey] = desired;
        var backedUp = BackupOnce(path);
        Save(path, root);
        return new HookOperationResult(SessionTool.Agy, path, hadExisting ? HookAction.Updated : HookAction.Installed, backedUp);
    }

    public static HookOperationResult UninstallAgy(string path)
    {
        if (!File.Exists(path))
        {
            return new HookOperationResult(SessionTool.Agy, path, HookAction.Unchanged, false);
        }
        var root = Load(path);
        var changed = root.Remove(AgyHookKey);

        // 兜底：用户把带标记的条目挪进了别的 hook 名，只清带标记的子项。
        foreach (var name in root.Select(p => p.Key).ToList())
        {
            if (root[name] is not JsonObject spec)
            {
                continue;
            }
            var specChanged = false;
            foreach (var evt in spec.Select(p => p.Key).ToList())
            {
                if (spec[evt] is not JsonArray entries)
                {
                    continue;
                }
                var before = entries.Count;
                var entryChanged = RemoveManagedFromGroups(entries);
                for (var i = entries.Count - 1; i >= 0; i--)
                {
                    if (entries[i] is JsonObject flat && flat["hooks"] is null && IsManaged(flat))
                    {
                        entries.RemoveAt(i);
                    }
                }
                if (entryChanged || entries.Count != before)
                {
                    specChanged = true;
                    if (entries.Count == 0)
                    {
                        spec.Remove(evt);
                    }
                }
            }
            if (specChanged)
            {
                changed = true;
                if (spec.Count == 0)
                {
                    root.Remove(name);
                }
            }
        }

        if (!changed)
        {
            return new HookOperationResult(SessionTool.Agy, path, HookAction.Unchanged, false);
        }
        var backedUp = BackupOnce(path);
        Save(path, root);
        return new HookOperationResult(SessionTool.Agy, path, HookAction.Removed, backedUp);
    }

    internal static bool IsInstalledAgy(JsonObject root)
    {
        if (root[AgyHookKey] is not JsonObject spec)
        {
            return false;
        }
        var flat = AgyFlatEvents
            .All(evt => spec[evt] is JsonArray list && list.OfType<JsonObject>().Any(IsManaged));
        var grouped = AgyGroupedEvents
            .All(evt => spec[evt] is JsonArray groups && Handlers(groups).Any(IsManaged));
        return flat && grouped;
    }

    // ---------- 公共 ----------

    /// <summary>取子节点，不存在就新建并挂上；存在但类型不对则报错（不覆盖用户内容）。</summary>
    private static T ChildOrNew<T>(JsonObject parent, string key, string path, Func<T> create)
        where T : JsonNode
    {
        switch (parent[key])
        {
            case T existing:
                return existing;
            case null:
                var created = create();
                parent[key] = created;
                return created;
            default:
                throw new InvalidDataException($"{path} 里的 \"{key}\" 格式不对，已跳过以免破坏原配置。");
        }
    }

    private static List<JsonObject> Handlers(JsonArray groups) =>
        groups.OfType<JsonObject>()
            .SelectMany(g => g["hooks"] is JsonArray hs ? hs.OfType<JsonObject>() : [])
            .ToList();

    private static bool IsManaged(JsonObject handler) =>
        handler["command"] is JsonValue v && v.TryGetValue<string>(out var cmd) && cmd.Contains(Marker, StringComparison.Ordinal);

    /// <summary>从各组的 hooks[] 里删掉带标记的 handler；组被删空则整组移除。返回是否有改动。</summary>
    private static bool RemoveManagedFromGroups(JsonArray groups)
    {
        var changed = false;
        for (var gi = groups.Count - 1; gi >= 0; gi--)
        {
            if (groups[gi] is not JsonObject group || group["hooks"] is not JsonArray handlers)
            {
                continue;
            }
            for (var hi = handlers.Count - 1; hi >= 0; hi--)
            {
                if (handlers[hi] is JsonObject h && IsManaged(h))
                {
                    handlers.RemoveAt(hi);
                    changed = true;
                }
            }
            if (handlers.Count == 0)
            {
                groups.RemoveAt(gi);
            }
        }
        return changed;
    }

    /// <summary>读配置；文件不存在或为空视为空对象；不是 JSON 对象则抛错（绝不覆盖用户文件）。</summary>
    internal static JsonObject Load(string path)
    {
        if (!File.Exists(path))
        {
            return new JsonObject();
        }
        var text = File.ReadAllText(path, Encoding.UTF8);
        if (string.IsNullOrWhiteSpace(text))
        {
            return new JsonObject();
        }
        var node = JsonNode.Parse(text, documentOptions: ReadOptions);
        return node as JsonObject ?? throw new InvalidDataException($"{path} 不是 JSON 对象，已跳过以免破坏原配置。");
    }

    private static void Save(string path, JsonObject root)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        var temp = path + ".haiyin-tmp";
        File.WriteAllText(temp, root.ToJsonString(WriteOptions) + Environment.NewLine, new UTF8Encoding(false));
        File.Move(temp, path, overwrite: true);
    }

    /// <summary>首次改写前备份原文件（已有备份或原文件不存在则不动）。</summary>
    private static bool BackupOnce(string path)
    {
        var backup = path + BackupSuffix;
        if (!File.Exists(path) || File.Exists(backup))
        {
            return false;
        }
        File.Copy(path, backup);
        return true;
    }
}
