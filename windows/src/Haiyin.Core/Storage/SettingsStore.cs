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
    /// <summary>总持服务地址（空则用默认线上地址）。</summary>
    public const string ZongchiBaseUrl = "zongchi.base_url";
    /// <summary>后台完成 / 等确认 / 出错时发桌面通知（默认开）。</summary>
    public const string NotificationsEnabled = "notifications.enabled";
    /// <summary>新建对话的全局默认 AI 工具（claude / agy，没设为 Claude Code）。</summary>
    public const string DefaultTool = "chat.default_tool";
    /// <summary>微信流根目录（默认「文档\微信流」）。</summary>
    public const string WeChatRoot = "wechat.root";
    /// <summary>每日 Token 同步游标：已上报行的最大 updated_at。</summary>
    public const string ZongchiSyncCursor = "zongchi.sync_cursor";
    /// <summary>最近一次同步成功的时间。</summary>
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
