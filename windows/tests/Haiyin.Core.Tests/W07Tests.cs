using Haiyin.Core.Hosting;
using Haiyin.Core.Models;
using Haiyin.Core.Storage;
using Haiyin.Core.WeChat;

namespace Haiyin.Core.Tests;

/// <summary>W07：微信流工作区收口、会话改名与移除。</summary>
public class W07Tests
{
    private static readonly DateTimeOffset T0 = new(2026, 12, 25, 8, 0, 0, TimeSpan.Zero);

    [Theory]
    [InlineData(@"D:\Docs\微信流", true)]
    [InlineData(@"D:\Docs\微信流\", true)]
    [InlineData(@"d:\docs\微信流\群A", true)]
    [InlineData(@"D:\Docs\微信流\群A\子目录", true)]
    [InlineData(@"D:\Docs\微信流备份", false)]
    [InlineData(@"D:\Docs", false)]
    public void WithinWeChatRootIgnoresCaseAndSiblingPrefix(string path, bool expected)
    {
        Assert.Equal(expected, WeChatWorkspace.IsWithin(path, @"D:\Docs\微信流"));
        Assert.False(WeChatWorkspace.IsWithin(path, null));
    }

    [Fact]
    public void StartNewInWeChatChatFoldersSharesOneWorkspace()
    {
        using var t = new TestDb();
        using var dir = new TempDir();
        var root = Directory.CreateDirectory(Path.Combine(dir.Path, "微信流")).FullName;
        var chatA = Directory.CreateDirectory(Path.Combine(root, "群A")).FullName;
        var chatB = Directory.CreateDirectory(Path.Combine(root, "群B")).FullName;
        var other = Directory.CreateDirectory(Path.Combine(dir.Path, "项目")).FullName;
        var sessions = new SessionStore(t.Db);
        var workspaces = new WorkspaceStore(t.Db);
        using var manager = new HostedSessionManager(t.Paths, sessions, workspaces,
            () => new HostingEnvironment(dir.Path, null, null, null, root));

        // 没装 CLI 会在启动这一步失败，但工作区与会话记录已经建好
        foreach (var cwd in new[] { chatA, chatB, other })
        {
            Assert.Throws<InvalidOperationException>(() => manager.StartNew(SessionTool.Claude, cwd, null));
        }

        var all = workspaces.List(includeHidden: true);
        Assert.Equal(2, all.Count);
        var wechat = workspaces.GetByPath(root)!;
        Assert.Equal(WeChatWorkspace.Name, wechat.Name);
        var inWeChat = sessions.ListByWorkspace(wechat.Id);
        Assert.Equal([chatA, chatB], inWeChat.Select(s => s.Cwd).Order(StringComparer.Ordinal));
        Assert.Equal("项目", workspaces.GetByPath(other)!.Name);
    }

    [Fact]
    public void ConsolidateMovesLegacyChatWorkspacesAndIsIdempotent()
    {
        using var t = new TestDb();
        var root = @"D:\Docs\微信流";
        var clock = new FakeClock(T0);
        var workspaces = new WorkspaceStore(t.Db);
        var sessions = new SessionStore(t.Db, clock);
        workspaces.Upsert(new Workspace { Id = "wa", Name = "群A", Path = root + @"\群A" });
        workspaces.Upsert(new Workspace { Id = "wb", Name = "群B", Path = root + @"\群B", Hidden = true });
        workspaces.Upsert(new Workspace { Id = "wp", Name = "项目", Path = @"D:\Code\项目" });
        sessions.Upsert(new Session { Id = "a1", Tool = SessionTool.Claude, WorkspaceId = "wa", Cwd = root + @"\群A", WechatChatName = "群A" });
        sessions.Upsert(new Session { Id = "b1", Tool = SessionTool.Agy, WorkspaceId = "wb", Cwd = root + @"\群B" });
        sessions.Upsert(new Session { Id = "stray", Tool = SessionTool.Claude, WorkspaceId = null, Cwd = root + @"\群C" });
        sessions.Upsert(new Session { Id = "p1", Tool = SessionTool.Claude, WorkspaceId = "wp", Cwd = @"D:\Code\项目" });
        var updatedBefore = sessions.Get("a1")!.UpdatedAt;
        clock.Advance(TimeSpan.FromHours(1));

        Assert.Equal(3, WeChatWorkspace.Consolidate(workspaces, sessions, root));

        var wechat = workspaces.GetByPath(root)!;
        Assert.Equal(WeChatWorkspace.Name, wechat.Name);
        Assert.Equal(["a1", "b1", "stray"], sessions.ListByWorkspace(wechat.Id).Select(s => s.Id).Order(StringComparer.Ordinal));
        Assert.Null(workspaces.Get("wa"));
        Assert.Null(workspaces.Get("wb"));
        Assert.Equal("wp", sessions.Get("p1")!.WorkspaceId);
        Assert.Equal(root + @"\群A", sessions.Get("a1")!.Cwd);
        Assert.Equal(updatedBefore, sessions.Get("a1")!.UpdatedAt); // 归并不打乱离线顺序

        Assert.Equal(0, WeChatWorkspace.Consolidate(workspaces, sessions, root));
        Assert.Equal(2, workspaces.List(includeHidden: true).Count);
    }

    [Fact]
    public void ConsolidateWithNothingToMoveCreatesNoWorkspace()
    {
        using var t = new TestDb();
        var workspaces = new WorkspaceStore(t.Db);

        Assert.Equal(0, WeChatWorkspace.Consolidate(workspaces, new SessionStore(t.Db), @"D:\Docs\微信流"));
        Assert.Equal(0, WeChatWorkspace.Consolidate(workspaces, new SessionStore(t.Db), null));
        Assert.Empty(workspaces.List(includeHidden: true));
    }

    [Fact]
    public void RenameKeepsOrderAndRemoveOnlyDeletesOfflineRecord()
    {
        using var t = new TestDb();
        using var dir = new TempDir();
        var clock = new FakeClock(T0);
        var sessions = new SessionStore(t.Db, clock);
        var transcript = Path.Combine(dir.Path, "s.jsonl");
        File.WriteAllText(transcript, "{}");
        sessions.Upsert(new Session { Id = "off", Title = "旧标题", Tool = SessionTool.Claude, Cwd = dir.Path, TranscriptPath = transcript });
        using var manager = new HostedSessionManager(t.Paths, sessions, new WorkspaceStore(t.Db),
            () => new HostingEnvironment(dir.Path, null, null, null));
        var changed = new List<string>();
        manager.SessionChanged += (_, id) => changed.Add(id);
        var before = sessions.Get("off")!.UpdatedAt;
        clock.Advance(TimeSpan.FromMinutes(10));

        Assert.True(manager.Rename("off", "  新标题\n第二行 "));
        Assert.Equal("新标题 第二行", sessions.Get("off")!.Title);
        Assert.Equal(before, sessions.Get("off")!.UpdatedAt);
        Assert.False(manager.Rename("off", "   "));
        Assert.False(manager.Rename("missing", "x"));

        Assert.True(manager.Remove("off"));
        Assert.Null(sessions.Get("off"));
        Assert.True(File.Exists(transcript)); // 只删记录，不删会话文件
        Assert.False(manager.Remove("off"));
        Assert.Equal(["off", "off"], changed);
    }

    [Fact]
    public void RemoveRefusesOnlineSession()
    {
        using var t = new TestDb();
        using var dir = new TempDir();
        var sessions = new SessionStore(t.Db);
        using var manager = new HostedSessionManager(t.Paths, sessions, new WorkspaceStore(t.Db),
            () => new HostingEnvironment(dir.Path, null, null, null));
        // 管理器启动后才写入的在线记录（模拟正在跑的会话）
        sessions.Upsert(new Session { Id = "on", Tool = SessionTool.Claude, Cwd = dir.Path, Status = SessionStatus.Working });

        Assert.False(manager.Remove("on"));
        Assert.NotNull(sessions.Get("on"));
    }
}
