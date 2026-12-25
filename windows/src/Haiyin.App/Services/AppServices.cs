using System.Collections.Concurrent;
using Haiyin.Core;
using Haiyin.Core.Accounts;
using Haiyin.Core.Hosting;
using Haiyin.Core.Models;
using Haiyin.Core.Setup;
using Haiyin.Core.Sidebar;
using Haiyin.Core.Skills;
using Haiyin.Core.Storage;
using Haiyin.Core.Transcripts;
using Haiyin.Core.WeChat;

namespace Haiyin.App.Services;

/// <summary>App 级共享服务：数据目录、数据库与各 Store、CLI 环境、托管会话。数据库打不开时 App 照常启动并提示原因。</summary>
internal sealed class AppServices : IDisposable
{
    private AppServices(HaiyinPaths paths, HaiyinDb? db, string? startupError)
    {
        Paths = paths;
        Db = db;
        StartupError = startupError;
        UserProfile = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        CliEnvironment = new CliEnvironmentService(UserProfile);
        ClaudeAccounts = new ClaudeAccounts(paths, UserProfile);
        AgyAccounts = new AgyAccounts(paths, UserProfile, new WindowsCredentialStore());
        if (db is not null)
        {
            Settings = new SettingsStore(db);
            Workspaces = new WorkspaceStore(db);
            Sessions = new SessionStore(db);
            Roles = new RoleStore(db);
            // 保留 daily_tokens 表结构兼容旧库导出/导入，不再启后台定时扫描 JSONL 降耗
            DailyTokens = new DailyTokenStore(db);
            Hosting = new HostedSessionManager(paths, Sessions, Workspaces, CurrentHostingEnvironment, agyAccounts: AgyAccounts);
            ConsolidateWeChatWorkspaces();
        }
    }

    public HaiyinPaths Paths { get; }
    public string UserProfile { get; }
    public HaiyinDb? Db { get; }
    public SettingsStore? Settings { get; }
    public WorkspaceStore? Workspaces { get; }
    public SessionStore? Sessions { get; }
    public DailyTokenStore? DailyTokens { get; }
    public RoleStore? Roles { get; }
    public ClaudeAccounts ClaudeAccounts { get; }
    public AgyAccounts AgyAccounts { get; }

    // ---------------- 账号与额度 ----------------

    private readonly ConcurrentDictionary<string, AccountState> _accountStates = new(StringComparer.Ordinal);

    /// <summary>最近一次全部刷新额度的时间（只留在内存里）。</summary>
    public DateTimeOffset? AccountsUpdatedAt { get; private set; }

    /// <summary>新会话默认用的 Claude 账号；null 为主账号（副账号被删也回到主账号）。</summary>
    public string? DefaultClaudeAccount
    {
        get => Settings?.Get(SettingKeys.DefaultClaudeAccount) is { Length: > 0 } name && ClaudeAccounts.Exists(name) ? name : null;
        set => Settings?.Set(SettingKeys.DefaultClaudeAccount, value ?? "");
    }

    /// <summary>新会话默认用的 agy 账号；null 为当前本机登录（账号被删也回到 null）。</summary>
    public string? DefaultAgyAccount
    {
        get => Settings?.Get(SettingKeys.DefaultAgyAccount) is { Length: > 0 } name && AgyAccounts.Exists(name) ? name : null;
        set => Settings?.Set(SettingKeys.DefaultAgyAccount, value ?? "");
    }

    public string? DefaultAccountFor(SessionTool tool) => tool == SessionTool.Claude ? DefaultClaudeAccount : DefaultAgyAccount;

    public AccountState? AccountState(SessionTool tool, string? name) => _accountStates.GetValueOrDefault(tool.ToWire() + ":" + name);

    public void SetAccountState(SessionTool tool, string? name, AccountState state) =>
        _accountStates[tool.ToWire() + ":" + name] = state;

    /// <summary>账号显示名：Claude 查到过邮箱带邮箱，agy 优先显示邮箱。</summary>
    public string AccountLabel(SessionTool tool, string? name)
    {
        if (tool == SessionTool.Claude)
        {
            return ClaudeAccountLabel(name);
        }
        if (name is null)
        {
            if (AgyAccounts.CurrentProfileName() is { } current)
            {
                return AgyAccountLabel(current);
            }
            return "当前登录";
        }
        return AgyAccountLabel(name);
    }

    public string ClaudeAccountLabel(string? name) =>
        (name is null ? "主账号" : name) + (AccountState(SessionTool.Claude, name)?.Email is { } email ? $"（{email}）" : "");

    public string AgyAccountLabel(string name)
    {
        var profile = AgyAccounts.Get(name);
        if (profile is null)
        {
            return name + "（已删除）";
        }
        var email = AccountState(SessionTool.Agy, name)?.Email ?? profile.Email;
        return email is not null ? $"{email}（{name}）" : name;
    }

    public void ForgetAccount(SessionTool tool, string name) => _accountStates.TryRemove(tool.ToWire() + ":" + name, out _);

    public async Task RefreshAccountAsync(SessionTool tool, string? name, CancellationToken ct = default)
    {
        var state = tool == SessionTool.Claude
            ? CliEnvironment.FindClaude() is { } claude ? await AccountProbe.ClaudeAsync(claude, ClaudeAccounts, name, ct).ConfigureAwait(false) : null
            : CliEnvironment.FindAgy() is { } agy ? await AccountProbe.AgyAsync(agy, ct).ConfigureAwait(false) : null;
        if (state is not null)
        {
            _accountStates[tool.ToWire() + ":" + name] = state;
        }
    }

    /// <summary>串行查全部 agy 账号的额度，每查完一个回调一次；查完清理已删账号的缓存。</summary>
    public async Task RefreshAgyAccountsAsync(Action onEach, CancellationToken ct = default)
    {
        if (CliEnvironment.FindAgy() is not { } agy)
        {
            return;
        }
        var states = await AccountProbe.AgyAllAsync(agy, AgyAccounts, state =>
        {
            if (state.Name is not null)
            {
                _accountStates[SessionTool.Agy.ToWire() + ":" + state.Name] = state;
            }
            onEach();
        }, ct).ConfigureAwait(false);
        var valid = states.Where(s => s.Name is not null).Select(s => SessionTool.Agy.ToWire() + ":" + s.Name).ToHashSet(StringComparer.Ordinal);
        foreach (var key in _accountStates.Keys.Where(k => k.StartsWith(SessionTool.Agy.ToWire() + ":", StringComparison.Ordinal) && !valid.Contains(k)).ToList())
        {
            _accountStates.TryRemove(key, out _);
        }
    }

    /// <summary>并行刷新全部 Claude 账号与串行刷新全部 agy 账号；每查完一个回调一次（后台线程）。</summary>
    public async Task RefreshAccountsAsync(Action onEach, CancellationToken ct = default)
    {
        async Task OneClaude(string? name)
        {
            await RefreshAccountAsync(SessionTool.Claude, name, ct).ConfigureAwait(false);
            onEach();
        }
        var tasks = ClaudeAccounts.List().Select(OneClaude).ToList();
        tasks.Add(OneClaude(null));
        tasks.Add(RefreshAgyAccountsAsync(onEach, ct));
        await Task.WhenAll(tasks).ConfigureAwait(false);
        AccountsUpdatedAt = DateTimeOffset.Now;
    }

    /// <summary>启动时后台检查 agy 的崩溃恢复标记：上次切号或查额度中断时自动恢复原账号。</summary>
    public async Task RecoverPendingAgyAsync()
    {
        try
        {
            await AgyAccounts.RecoverPendingAsync().ConfigureAwait(false);
        }
#pragma warning disable CA1031 // 启动恢复失败不影响 App 正常运行
        catch (Exception ex)
#pragma warning restore CA1031
        {
            System.Diagnostics.Debug.WriteLine($"agy 崩溃恢复失败：{ex.GetType().Name}");
        }
    }

    /// <summary>桌面通知（W12）；App 启动时注册。</summary>
    public NotificationService Notifications { get; } = new();

    /// <summary>对话区背景图路径（没设为 null；文件可能已被删）。</summary>
    public string? WallpaperPath => Settings?.GetWallpaperPath();

    /// <summary>背景图浓度 0.15～1.0。</summary>
    public double WallpaperOpacity => Settings?.GetWallpaperOpacity() ?? SettingsStore.WallpaperOpacityDefault;

    /// <summary>背景图或浓度变了（对话页、欢迎页实时刷新）。</summary>
    public event EventHandler? WallpaperChanged;

    public void SetWallpaper(string? path)
    {
        Settings?.SetWallpaperPath(path);
        WallpaperChanged?.Invoke(this, EventArgs.Empty);
    }

    public void SetWallpaperOpacity(double opacity)
    {
        Settings?.SetWallpaperOpacity(opacity);
        WallpaperChanged?.Invoke(this, EventArgs.Empty);
    }

    public bool NotificationsEnabled
    {
        get => Settings?.GetNotificationsEnabled() ?? true;
        set => Settings?.SetNotificationsEnabled(value);
    }

    /// <summary>点击 .md 文档时是否优先交给指月打开（未装指月时自动回退海印内阅读）。</summary>
    public bool PreferZhiyueForMarkdown
    {
        get => string.Equals(Settings?.Get(SettingKeys.MarkdownOpenMode), ZhiyueApp.OpenModeZhiyue, StringComparison.OrdinalIgnoreCase)
            && ZhiyueApp.IsInstalled();
        set => Settings?.Set(SettingKeys.MarkdownOpenMode, value ? ZhiyueApp.OpenModeZhiyue : ZhiyueApp.OpenModeInApp);
    }
    public CliEnvironmentService CliEnvironment { get; }
    public HostedSessionManager? Hosting { get; }

    /// <summary>单会话概览（模型、上下文、Token 分项、步骤），按文件大小与修改时间缓存。</summary>
    public SessionStatsReader SessionStats { get; } = new();
    public string? StartupError { get; }

    /// <summary>最近一次环境检测结果（未检测过为 null）。</summary>
    public CliEnvironmentReport? LastEnvironment { get; private set; }

    /// <summary>环境检测结果更新（可能在后台线程触发）。</summary>
    public event EventHandler? EnvironmentChanged;

    public static AppServices Create()
    {
        var paths = HaiyinPaths.Default;
        try
        {
            return new AppServices(paths, HaiyinDb.Open(paths), null);
        }
#pragma warning disable CA1031 // 启动失败要降级运行并展示原因，不能直接崩
        catch (Exception ex)
#pragma warning restore CA1031
        {
            return new AppServices(paths, null, $"本地数据库打开失败：{ex.Message}");
        }
    }

    public AppAppearance Appearance
    {
        get => Settings?.GetAppearance() ?? AppAppearance.System;
        set => Settings?.SetAppearance(value);
    }

    /// <summary>新建对话的全局默认 AI 工具（工作区没设默认、也没用过时用它）。</summary>
    public SessionTool DefaultTool
    {
        get => Settings?.GetDefaultTool() ?? SessionTool.Claude;
        set => Settings?.SetDefaultTool(value);
    }

    public bool RightPaneOpen
    {
        get => Settings?.GetBool(SettingKeys.RightPaneOpen, fallback: true) ?? true;
        set => Settings?.SetBool(SettingKeys.RightPaneOpen, value);
    }

    /// <summary>App 自带的 haiyin.exe 所在目录（编译 / 安装时放在 App 旁边的 cli\）。</summary>
    public static string BundledCliDir => Path.Combine(AppContext.BaseDirectory, "cli");

    /// <summary>把随 App 打包的 haiyin.exe 部署到数据目录的 bin\（hooks 固定调用这里）。</summary>
    public CliDeployer.Result DeployCli() => CliDeployer.Deploy(BundledCliDir, Paths.Bin);

    public async Task<CliEnvironmentReport> RefreshEnvironmentAsync()
    {
        var report = await CliEnvironment.CheckAsync().ConfigureAwait(false);
        LastEnvironment = report;
        EnvironmentChanged?.Invoke(this, EventArgs.Empty);
        return report;
    }

    /// <summary>某个工具要在海印里对话还缺什么（null 表示可以开始；还没检测过也返回 null）。</summary>
    /// <param name="claudeAccount">Claude 副账号有自己的登录，不看主账号登没登录。</param>
    public string? MissingFor(SessionTool tool, string? claudeAccount = null)
    {
        var r = LastEnvironment;
        if (r is null)
        {
            return null;
        }
        var missing = new List<string>();
        if (tool == SessionTool.Claude)
        {
            if (!r.Claude.Installed) missing.Add("安装 Claude Code");
            if (r.GitBashPath is null) missing.Add("安装 Git（含 Git Bash）");
            if (claudeAccount is null && r.Claude.Installed && r.ClaudeAuth?.LoggedIn != true) missing.Add("完成官方登录");
            if (claudeAccount is not null && AccountState(SessionTool.Claude, claudeAccount) is { LoggedIn: false, Error: null }) missing.Add("到「账号与额度」登录这个副账号");
            if (!r.ClaudeHooks.Installed) missing.Add("接入状态 hooks");
        }
        else
        {
            if (!r.Agy.Installed) missing.Add("安装 agy");
            if (!r.AgyHooks.Installed) missing.Add("接入状态 hooks");
        }
        return missing.Count == 0 ? null : "还需要：" + string.Join("、", missing);
    }

    /// <summary>左栏「设置」红点：一个能用的 AI 工具都没有，或已装的 CLI 没接入状态 hooks（还没检测过不提示）。</summary>
    public bool NeedsSetupAttention
    {
        get
        {
            if (LastEnvironment is not { } r)
            {
                return false;
            }
            var noneReady = MissingFor(SessionTool.Claude) is not null && MissingFor(SessionTool.Agy) is not null;
            var hooksMissing = (r.Claude.Installed && !r.ClaudeHooks.Installed) || (r.Agy.Installed && !r.AgyHooks.Installed);
            return noneReady || hooksMissing;
        }
    }

    /// <summary>技能登记与分发（数据库打不开时为 null）。</summary>
    public SkillManager? Skills => _skills ??= Db is null ? null : new SkillManager(new SkillStore(Db), SkillManager.DefaultTargets(UserProfile));

    private SkillManager? _skills;

    /// <summary>内置卡片 + 本地卡片（<c>~/.haiyin/cards/&lt;分组&gt;/*.json</c>）。</summary>
    public IReadOnlyList<ActionCard> LoadLocalCards() => CardLoader.LoadDirectory(Paths.Cards);

    private InboxService? _inbox;

    /// <summary>微信流收件（数据库不可用时为 null）。</summary>
    public InboxService? Inbox => _inbox ??= Db is null ? null : new InboxService(this, Db);

    /// <summary>左栏分组（隐藏工作区也要传进去，才能把它们的会话正确排除）。</summary>
    public IReadOnlyList<WorkspaceGroup> LoadSidebarGroups()
    {
        if (Workspaces is null || Sessions is null)
        {
            return [];
        }
        IReadOnlyList<Workspace> workspaces = Workspaces.List(includeHidden: true);
        var brains = Roles?.List().Where(r => r.IsBrain).Select(r => r.Id).ToHashSet(StringComparer.Ordinal);
        return WorkspaceGroups.Build(workspaces, Sessions.List(), brains);
    }

    private HostingEnvironment CurrentHostingEnvironment() =>
        new(UserProfile, CliEnvironment.FindClaude(), CliEnvironment.FindAgy(), CliEnvironment.FindGitBash(), WeChatRoot);

    /// <summary>微信流根目录（设置里可改，默认「文档\微信流」）。</summary>
    public string WeChatRoot =>
        Settings?.Get(SettingKeys.WeChatRoot) is { Length: > 0 } root ? root : WeChatInbox.DefaultRoot;

    /// <summary>把旧版本给每个微信群各建的工作区归并进统一的「微信流」工作区（幂等，失败不影响启动）。</summary>
    public void ConsolidateWeChatWorkspaces()
    {
        if (Workspaces is null || Sessions is null)
        {
            return;
        }
        try
        {
            WeChatWorkspace.Consolidate(Workspaces, Sessions, WeChatRoot);
        }
        catch (Exception ex) when (ex is Microsoft.Data.Sqlite.SqliteException or IOException or ArgumentException or NotSupportedException)
        {
            System.Diagnostics.Debug.WriteLine($"微信流工作区归并失败：{ex.GetType().Name}");
        }
    }

    public void Dispose()
    {
        Notifications.Dispose();
        Hosting?.Dispose();
        Db?.Dispose();
    }
}
