using Haiyin.Core.Models;
using Haiyin.Core.Storage;

namespace Haiyin.Core.WeChat;

/// <summary>
/// 微信流工作区收口：工作目录在微信流根目录（含其下各聊天子目录）里的会话，统一归到一个名为「微信流」、
/// 路径指向根目录的工作区，不再给每个群各建一个工作区。会话自己的 <c>cwd</c> 不变（CLI 仍在聊天目录里跑）。
/// </summary>
public static class WeChatWorkspace
{
    public const string Name = WeChatInbox.FolderName;

    /// <summary><paramref name="path"/> 是否就是 <paramref name="root"/> 或在它下面（不分大小写）。</summary>
    public static bool IsWithin(string path, string? root)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(path);
        if (string.IsNullOrWhiteSpace(root))
        {
            return false;
        }
        var p = Normalize(path);
        var r = Normalize(root);
        return p.Equals(r, StringComparison.OrdinalIgnoreCase) ||
               p.StartsWith(r + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase);
    }

    /// <summary>会话工作目录应归属的工作区路径：在微信流根下就是根目录，否则是它自己。</summary>
    public static string WorkspacePathFor(string cwd, string? root) =>
        IsWithin(cwd, root) ? Normalize(root!) : Normalize(cwd);

    /// <summary>取（没有就建）指向某个目录的工作区；微信流根目录建出来叫「微信流」。</summary>
    public static Workspace EnsureFor(WorkspaceStore workspaces, string cwd, string? root)
    {
        ArgumentNullException.ThrowIfNull(workspaces);
        var path = WorkspacePathFor(cwd, root);
        if (workspaces.GetByPath(path) is { } existing)
        {
            return existing;
        }
        var isWeChat = IsWithin(cwd, root);
        return workspaces.Upsert(new Workspace
        {
            Id = Workspace.NewId(),
            Name = isWeChat ? Name : Path.GetFileName(path) is { Length: > 0 } name ? name : path,
            Path = path,
        });
    }

    /// <summary>
    /// 存量归并（幂等）：把指向微信流子目录的旧工作区里的会话、以及未归属但工作目录在微信流根下的会话，
    /// 挪进统一的「微信流」工作区，再删掉已空的子工作区。返回挪动的会话数。
    /// </summary>
    public static int Consolidate(WorkspaceStore workspaces, SessionStore sessions, string? root)
    {
        ArgumentNullException.ThrowIfNull(workspaces);
        ArgumentNullException.ThrowIfNull(sessions);
        if (string.IsNullOrWhiteSpace(root))
        {
            return 0;
        }
        var rootPath = Normalize(root);
        var children = workspaces.List(includeHidden: true)
            .Where(w => IsWithin(w.Path, rootPath) && !Normalize(w.Path).Equals(rootPath, StringComparison.OrdinalIgnoreCase))
            .ToList();
        var known = workspaces.List(includeHidden: true).Select(w => w.Id).ToHashSet(StringComparer.Ordinal);
        var strays = sessions.List()
            .Where(s => (s.WorkspaceId is null || !known.Contains(s.WorkspaceId)) && IsWithin(s.Cwd, rootPath))
            .ToList();
        if (children.Count == 0 && strays.Count == 0)
        {
            return 0;
        }

        var target = EnsureFor(workspaces, rootPath, rootPath);
        var moved = 0;
        foreach (var child in children)
        {
            foreach (var s in sessions.ListByWorkspace(child.Id))
            {
                moved += sessions.UpdateWorkspace(s.Id, target.Id) ? 1 : 0;
            }
            workspaces.Delete(child.Id);
        }
        foreach (var s in strays)
        {
            moved += sessions.UpdateWorkspace(s.Id, target.Id) ? 1 : 0;
        }
        return moved;
    }

    private static string Normalize(string path) => Path.TrimEndingDirectorySeparator(Path.GetFullPath(path));
}
