using System.ComponentModel;
using System.Globalization;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using Haiyin.Core.Skills;

namespace Haiyin.Core.Accounts;

/// <summary>
/// Claude Code 副账号：每个账号一个独立配置目录 <c>~/.haiyin/accounts/claude/&lt;名字&gt;</c>，用官方环境变量
/// <c>CLAUDE_CONFIG_DIR</c> 指过去，登录由官方 CLI 自己写在里面；海印不读、不复制任何凭据。
/// 会话记录、技能等目录用联接指向主账号的 <c>~/.claude</c>，换账号能接着聊；设置与 CLAUDE.md 每次启动前从主账号同步。
/// </summary>
public sealed class ClaudeAccounts(HaiyinPaths paths, string userProfile)
{
    public const string ConfigDirVariable = "CLAUDE_CONFIG_DIR";

    private static readonly string[] SharedDirectories =
        ["projects", "skills", "plugins", "agents", "commands", "rules", "output-styles", "file-history", "tasks"];
    private static readonly string[] SyncedFiles = ["settings.json", "CLAUDE.md", "keybindings.json"];
    private static readonly JsonSerializerOptions Indented = new() { WriteIndented = true };

    private readonly string _root = Path.Combine((paths ?? throw new ArgumentNullException(nameof(paths))).Root, "accounts", "claude");
    private readonly string _main = Path.Combine(userProfile, ".claude");
    private readonly string _mainConfig = Path.Combine(userProfile, ".claude.json");

    public static bool IsValidName(string? name) =>
        !string.IsNullOrEmpty(name) && name.Length <= 32 && name.All(c => c is >= 'a' and <= 'z' or >= '0' and <= '9' or '-' or '_');

    public string DirectoryOf(string name) =>
        IsValidName(name) ? Path.Combine(_root, name) : throw new ArgumentException($"账号名不合法：{name}", nameof(name));

    /// <summary>这个账号的 <c>.claude.json</c>；主账号（null）在用户目录下。</summary>
    public string ConfigPath(string? name) => name is null ? _mainConfig : Path.Combine(DirectoryOf(name), ".claude.json");

    public bool Exists(string name) => IsValidName(name) && Directory.Exists(DirectoryOf(name));

    public IReadOnlyList<string> List() =>
        Directory.Exists(_root)
            ? new DirectoryInfo(_root).GetDirectories().Select(d => d.Name).Where(IsValidName).Order(StringComparer.Ordinal).ToList()
            : [];

    /// <summary>启动官方 CLI 时要带的环境变量；主账号为空。</summary>
    public IReadOnlyDictionary<string, string?> EnvironmentFor(string? name) =>
        name is null ? new Dictionary<string, string?>() : new Dictionary<string, string?> { [ConfigDirVariable] = DirectoryOf(name) };

    /// <summary>建一个空账号目录（还没登录），返回名字。</summary>
    public string Create()
    {
        var n = 2;
        while (Directory.Exists(Path.Combine(_root, "claude-" + n.ToString(CultureInfo.InvariantCulture))))
        {
            n++;
        }
        var name = "claude-" + n.ToString(CultureInfo.InvariantCulture);
        Directory.CreateDirectory(DirectoryOf(name));
        // 首次引导已在主账号做过；后台启动没人能点，带过来免得卡住。MCP 服务沿用主账号的。
        var config = new JsonObject { ["hasCompletedOnboarding"] = true };
        if (LoadObject(_mainConfig) is { } main)
        {
            foreach (var key in new[] { "lastOnboardingVersion", "theme", "mcpServers" })
            {
                if (main[key] is { } value)
                {
                    config[key] = value.DeepClone();
                }
            }
        }
        File.WriteAllText(ConfigPath(name), config.ToJsonString(Indented), new UTF8Encoding(false));
        Prepare(name);
        return name;
    }

    /// <summary>启动前把共享目录与设置对齐到主账号。副账号里已有的同名内容先移到 <c>backups</c>，不删。</summary>
    public void Prepare(string name)
    {
        var dir = DirectoryOf(name);
        if (!Directory.Exists(dir))
        {
            throw new InvalidOperationException("这个会话用的 Claude 账号已经删掉了，请在会话的「⋯」菜单里换一个账号。");
        }
        // 主账号还没聊过时也先建好，否则会话记录会落在副账号里
        Directory.CreateDirectory(Path.Combine(_main, "projects"));
        foreach (var shared in SharedDirectories)
        {
            var target = Path.Combine(_main, shared);
            var link = Path.Combine(dir, shared);
            if (!Directory.Exists(target) || Junction.PointsTo(link, target))
            {
                continue;
            }
            if (!Junction.Remove(link) && Directory.Exists(link))
            {
                Directory.Move(link, BackupPath(dir, shared));
            }
            try
            {
                Junction.Create(link, target);
            }
            catch (Win32Exception ex)
            {
                throw new InvalidOperationException($"没能把账号目录里的 {shared} 接到主账号：{ex.Message}", ex);
            }
        }
        foreach (var file in SyncedFiles)
        {
            var source = Path.Combine(_main, file);
            var copy = Path.Combine(dir, file);
            if (!File.Exists(source) || (File.Exists(copy) && File.ReadAllBytes(source).AsSpan().SequenceEqual(File.ReadAllBytes(copy))))
            {
                continue;
            }
            if (File.Exists(copy))
            {
                Directory.CreateDirectory(Path.Combine(dir, "backups"));
                File.Copy(copy, Path.Combine(dir, "backups", file + ".last"), overwrite: true);
            }
            File.Copy(source, copy, overwrite: true);
        }
    }

    /// <summary>
    /// 删除账号目录。先逐个摘掉联接并确认一个不剩，再删目录本身，保证不会顺着联接删到主账号的会话记录。
    /// 登录请先用官方命令退出。
    /// </summary>
    public void Delete(string name)
    {
        var dir = new DirectoryInfo(DirectoryOf(name));
        if (!dir.Exists)
        {
            return;
        }
        if (Junction.IsLink(dir.FullName))
        {
            throw new InvalidOperationException("账号目录本身是个链接，为安全起见没有删除：" + dir.FullName);
        }
        foreach (var child in dir.GetDirectories())
        {
            _ = Junction.Remove(child.FullName);
        }
        var options = new EnumerationOptions { RecurseSubdirectories = true, AttributesToSkip = 0, IgnoreInaccessible = false };
        // 只读检查：还剩任何一个链接就停手
        if (dir.EnumerateFileSystemInfos("*", options).Any(i => i.Attributes.HasFlag(FileAttributes.ReparsePoint)))
        {
            throw new InvalidOperationException("账号目录里还有没摘掉的链接，为安全起见没有删除：" + dir.FullName);
        }
        dir.Delete(recursive: true);
    }

    private static string BackupPath(string dir, string name)
    {
        var backups = Path.Combine(dir, "backups");
        Directory.CreateDirectory(backups);
        return Path.Combine(backups, $"{name}-{DateTime.Now:yyyyMMdd-HHmmss-fff}");
    }

    private static JsonObject? LoadObject(string path)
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
