namespace Haiyin.Core;

/// <summary>
/// 海印全部本地路径：数据统一放在 <c>%USERPROFILE%\.haiyin\</c>，只留本机。
/// 其他代码一律从这里取路径，不自己拼。环境变量 <c>HAIYIN_BASE_DIR</c> 可覆写根目录（与 Mac 端同名，只给隔离自测用）。
/// </summary>
public sealed class HaiyinPaths
{
    public const string BaseDirEnvironmentVariable = "HAIYIN_BASE_DIR";
    public const string DefaultFolderName = ".haiyin";
    public const string DatabaseFileName = "haiyin.sqlite";

    public HaiyinPaths(string root)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(root);
        Root = Normalize(root);
    }

    /// <summary>按当前进程环境解析：设了 <c>HAIYIN_BASE_DIR</c> 用它，否则 <c>%USERPROFILE%\.haiyin</c>。</summary>
    public static HaiyinPaths Default => new(ResolveRoot(
        Environment.GetEnvironmentVariable(BaseDirEnvironmentVariable),
        Environment.GetFolderPath(Environment.SpecialFolder.UserProfile)));

    /// <summary>纯函数版解析，便于单测。</summary>
    public static string ResolveRoot(string? overrideDir, string userProfile)
    {
        if (!string.IsNullOrWhiteSpace(overrideDir))
        {
            return Normalize(overrideDir);
        }
        ArgumentException.ThrowIfNullOrWhiteSpace(userProfile);
        return Normalize(Path.Combine(userProfile, DefaultFolderName));
    }

    public string Root { get; }

    /// <summary>haiyin.exe 等随附可执行文件。</summary>
    public string Bin => Path.Combine(Root, "bin");
    /// <summary>hooks 调用的 <c>haiyin.exe</c>（App 启动时部署到这里）。</summary>
    public string CliExe => Path.Combine(Bin, "haiyin.exe");
    public string Hooks => Path.Combine(Root, "hooks");
    /// <summary>hooks 上报的会话状态。</summary>
    public string HooksState => Path.Combine(Hooks, "state");
    /// <summary>托管会话（ConPTY 窗格）登记。</summary>
    public string HooksPanes => Path.Combine(Hooks, "panes");
    public string Skills => Path.Combine(Root, "skills");
    public string Cards => Path.Combine(Root, "cards");
    /// <summary>通用守则 md（角色里只写文件名时从这里找）。</summary>
    public string Rules => Path.Combine(Root, "rules");
    /// <summary>带角色的会话启动时合成的附加提示词，每个会话一份。</summary>
    public string RolePrompts => Path.Combine(Root, "state", "roles");
    /// <summary>agy 单次会话的临时设置（目录免信任）。</summary>
    public string AgySettings => Path.Combine(Root, "state", "agy");
    public string Logs => Path.Combine(Root, "logs");
    /// <summary>对话里粘贴的截图（发给 CLI 读取的本机图片）。</summary>
    public string SendImages => Path.Combine(Root, "state", "sends", "images");
    public string Database => Path.Combine(Root, DatabaseFileName);

    /// <summary>临时目录交来的收件材料复制到这里（长期目录里的材料留原处）。</summary>
    public string Inbox => Path.Combine(Root, "inbox");

    /// <summary>每单收件追加一行（source、chat、files、meta、skill、workspace…）。</summary>
    public string InboxLog => Path.Combine(Root, "inbox-log.jsonl");

    /// <summary>本机收件命名管道名：按数据目录区分，测试用的临时数据目录互不干扰。</summary>
    public string InboxPipeName => "haiyin-inbox-" + RootHash;

    /// <summary>终端附着命名管道名（<c>haiyin attach</c> 连正在跑的托管会话）。</summary>
    public string PtyAttachPipeName => "haiyin-pty-attach-" + RootHash;

    /// <summary>「唤出已有窗口」事件名：再次启动海印时通知已在跑的那个，同样按数据目录区分。</summary>
    public string ShowWindowEventName => "haiyin-show-" + RootHash;

    private string RootHash =>
        Convert.ToHexString(System.Security.Cryptography.SHA256.HashData(
            System.Text.Encoding.UTF8.GetBytes(Root.ToUpperInvariant())))[..16].ToLowerInvariant();

    /// <summary>App 启动时写入自己的 exe 路径，CLI 据此在 App 没开时拉起它。</summary>
    public string AppPathFile => Path.Combine(Root, "state", "app-path.txt");

    /// <summary>需要预先建好的全部目录（含根目录）。</summary>
    public IReadOnlyList<string> Directories => [Root, Bin, Hooks, HooksState, HooksPanes, Skills, Cards, Logs];

    /// <summary>建好全部目录（已存在则跳过），返回自身便于链式调用。</summary>
    public HaiyinPaths EnsureCreated()
    {
        foreach (var dir in Directories)
        {
            Directory.CreateDirectory(dir);
        }
        return this;
    }

    private static string Normalize(string path)
    {
        var expanded = Environment.ExpandEnvironmentVariables(path.Trim());
        return Path.TrimEndingDirectorySeparator(Path.GetFullPath(expanded));
    }
}
