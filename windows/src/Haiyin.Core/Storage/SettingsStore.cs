using Haiyin.Core.Models;

namespace Haiyin.Core.Storage;

/// <summary>主题外观：跟随系统 / 浅色 / 暗夜。</summary>
public enum AppAppearance
{
    System,
    Light,
    Dark,
}

/// <summary>设置键名集中在这里，避免散落的魔法字符串。</summary>
public static class SettingKeys
{
    public const string Appearance = "appearance";
    public const string RightPaneOpen = "ui.right_pane_open";
    /// <summary>左栏折叠的工作区（JSON 字符串数组，见 <c>SidebarLayout.ParseKeys</c>）。</summary>
    public const string SidebarCollapsedWorkspaces = "sidebar.collapsed_workspaces";
    /// <summary>左栏未读会话 id（JSON 字符串数组，见 <c>UnreadTracker.ParseIds</c>）。</summary>
    public const string UnreadSessions = "sidebar.unread_sessions";
    /// <summary>是否已关闭首次打开引导向导（不再自动弹出）。</summary>
    public const string OnboardingDismissed = "onboarding.dismissed";
    /// <summary>Markdown 文件打开方式：in_app（海印内阅读，默认）或 zhiyue（优先用指月打开）。</summary>
    public const string MarkdownOpenMode = "markdown.open_mode";
    /// <summary>对话区背景图（本地路径，不复制原图）。</summary>
    public const string WallpaperPath = "wallpaper.path";
    /// <summary>背景图浓度 0.15～1.0，默认 0.85。</summary>
    public const string WallpaperOpacity = "wallpaper.opacity";
    /// <summary>后台完成 / 等确认 / 出错时发桌面通知（默认开）。</summary>
    public const string NotificationsEnabled = "notifications.enabled";
    /// <summary>是否已提示过「点 × 只是收进托盘」（只提示一次）。</summary>
    public const string TrayHintShown = "tray.hint_shown";
    /// <summary>新建对话的全局默认 AI 工具（claude / agy，没设为 Claude Code）。</summary>
    public const string DefaultTool = "chat.default_tool";
    /// <summary>新会话默认用的 Claude 副账号名（空 = 主账号）。</summary>
    public const string DefaultClaudeAccount = "accounts.claude_default";
    /// <summary>新会话默认用的 agy 账号名（空 = 用当前本机登录）。</summary>
    public const string DefaultAgyAccount = "accounts.agy_default";
    /// <summary>微信流根目录（默认「文档\微信流」）。</summary>
    public const string WeChatRoot = "wechat.root";
    /// <summary>旧版总持同步游标：功能已去掉，只用来在导出备份时清掉旧值。</summary>
    public const string ZongchiSyncCursor = "zongchi.sync_cursor";
    /// <summary>旧版总持同步时间：同上。</summary>
    public const string ZongchiLastSyncAt = "zongchi.last_sync_at";
}

/// <summary>简单键值设置（<c>settings</c> 表）。</summary>
public sealed class SettingsStore(HaiyinDb db)
{
    private readonly HaiyinDb _db = db ?? throw new ArgumentNullException(nameof(db));

    public string? Get(string key)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(key);
        using var connection = _db.OpenConnection();
        return connection.Scalar("SELECT value FROM settings WHERE key = $key;", ("$key", key)) as string;
    }

    public void Set(string key, string value)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(key);
        ArgumentNullException.ThrowIfNull(value);
        using var connection = _db.OpenConnection();
        connection.Execute(
            "INSERT INTO settings (key, value) VALUES ($key, $value) ON CONFLICT(key) DO UPDATE SET value = excluded.value;",
            ("$key", key), ("$value", value));
    }

    public bool Remove(string key)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(key);
        using var connection = _db.OpenConnection();
        return connection.Execute("DELETE FROM settings WHERE key = $key;", ("$key", key)) > 0;
    }

    public IReadOnlyDictionary<string, string> GetAll()
    {
        var result = new Dictionary<string, string>(StringComparer.Ordinal);
        using var connection = _db.OpenConnection();
        using var command = connection.Command("SELECT key, value FROM settings ORDER BY key;");
        using var reader = command.ExecuteReader();
        while (reader.Read())
        {
            result[reader.GetString(0)] = reader.GetString(1);
        }
        return result;
    }

    public bool GetBool(string key, bool fallback)
    {
        var value = Get(key);
        return value is null ? fallback : bool.TryParse(value, out var parsed) ? parsed : fallback;
    }

    public void SetBool(string key, bool value) => Set(key, value ? "true" : "false");

    public const double WallpaperOpacityMin = 0.15;
    public const double WallpaperOpacityMax = 1.0;
    public const double WallpaperOpacityDefault = 0.85;

    /// <summary>背景图路径；没设为 null。</summary>
    public string? GetWallpaperPath() => Get(SettingKeys.WallpaperPath) is { Length: > 0 } path ? path : null;

    /// <summary>设置背景图；传 null 或空清除。</summary>
    public void SetWallpaperPath(string? path)
    {
        if (string.IsNullOrWhiteSpace(path))
        {
            Remove(SettingKeys.WallpaperPath);
        }
        else
        {
            Set(SettingKeys.WallpaperPath, path.Trim());
        }
    }

    /// <summary>背景图浓度，钳在 0.15～1.0；没设或坏值为 0.85。</summary>
    public double GetWallpaperOpacity() =>
        double.TryParse(Get(SettingKeys.WallpaperOpacity), System.Globalization.NumberStyles.Float, System.Globalization.CultureInfo.InvariantCulture, out var v) && double.IsFinite(v)
            ? ClampOpacity(v)
            : WallpaperOpacityDefault;

    public void SetWallpaperOpacity(double value) =>
        Set(SettingKeys.WallpaperOpacity, ClampOpacity(double.IsFinite(value) ? value : WallpaperOpacityDefault).ToString("0.###", System.Globalization.CultureInfo.InvariantCulture));

    public static double ClampOpacity(double value) => Math.Clamp(value, WallpaperOpacityMin, WallpaperOpacityMax);

    public bool GetNotificationsEnabled() => GetBool(SettingKeys.NotificationsEnabled, fallback: true);

    public void SetNotificationsEnabled(bool enabled) => SetBool(SettingKeys.NotificationsEnabled, enabled);

    /// <summary>全局默认 AI 工具；没设或不认识时为 Claude Code。</summary>
    public SessionTool GetDefaultTool() => SessionTools.TryParse(Get(SettingKeys.DefaultTool), out var tool) ? tool : SessionTool.Claude;

    public void SetDefaultTool(SessionTool tool) => Set(SettingKeys.DefaultTool, tool.ToWire());

    /// <summary>读外观设置；没设或值不认识时为跟随系统。</summary>
    public AppAppearance GetAppearance() => Get(SettingKeys.Appearance)?.Trim().ToLowerInvariant() switch
    {
        "light" => AppAppearance.Light,
        "dark" => AppAppearance.Dark,
        _ => AppAppearance.System,
    };

    public void SetAppearance(AppAppearance appearance) => Set(SettingKeys.Appearance, appearance switch
    {
        AppAppearance.Light => "light",
        AppAppearance.Dark => "dark",
        _ => "system",
    });
}
