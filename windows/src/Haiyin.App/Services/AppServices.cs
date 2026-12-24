using Haiyin.Core;
using Haiyin.Core.Models;
using Haiyin.Core.Sidebar;
using Haiyin.Core.Storage;

namespace Haiyin.App.Services;

/// <summary>App 级共享服务：数据目录、数据库与各 Store。数据库打不开时 App 照常启动并提示原因。</summary>
internal sealed class AppServices : IDisposable
{
    private AppServices(HaiyinPaths paths, HaiyinDb? db, string? startupError)
    {
        Paths = paths;
        Db = db;
        StartupError = startupError;
        if (db is not null)
        {
            Settings = new SettingsStore(db);
            Workspaces = new WorkspaceStore(db);
            Sessions = new SessionStore(db);
        }
    }

    public HaiyinPaths Paths { get; }
    public HaiyinDb? Db { get; }
    public SettingsStore? Settings { get; }
    public WorkspaceStore? Workspaces { get; }
    public SessionStore? Sessions { get; }
    public string? StartupError { get; }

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

    public bool RightPaneOpen
    {
        get => Settings?.GetBool(SettingKeys.RightPaneOpen, fallback: true) ?? true;
        set => Settings?.SetBool(SettingKeys.RightPaneOpen, value);
    }

    /// <summary>左栏分组（隐藏工作区也要传进去，才能把它们的会话正确排除）。</summary>
    public IReadOnlyList<WorkspaceGroup> LoadSidebarGroups()
    {
        if (Workspaces is null || Sessions is null)
        {
            return [];
        }
        IReadOnlyList<Workspace> workspaces = Workspaces.List(includeHidden: true);
        return WorkspaceGroups.Build(workspaces, Sessions.List());
    }

    public void Dispose() => Db?.Dispose();
}
