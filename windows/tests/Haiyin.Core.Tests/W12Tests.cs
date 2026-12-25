using Haiyin.Core.Hosting;
using Haiyin.Core.Models;
using Haiyin.Core.Storage;

namespace Haiyin.Core.Tests;

/// <summary>W12：后台状态桌面通知判定与开关。</summary>
public class W12Tests
{
    private static readonly NotificationContext Background = new(Enabled: true, AppInForeground: false, ViewingSessionId: null);

    private static Session S(string status, string id = "s1", string title = "修登录") =>
        new() { Id = id, Title = title, Tool = SessionTool.Claude, Cwd = @"C:\", Status = status };

    [Fact]
    public void WorkingToDoneNotifiesWithReplySummary()
    {
        var policy = new SessionNotificationPolicy(new FakeClock(DateTimeOffset.UnixEpoch));
        Assert.Null(policy.Observe(S(SessionStatus.Idle), Background, null));
        Assert.Null(policy.Observe(S(SessionStatus.Working), Background, null));

        var n = policy.Observe(S(SessionStatus.Done), Background, "**改好了**：\n登录页的 `token` 过期问题已修复。");

        Assert.NotNull(n);
        Assert.Equal(SessionNotificationKind.Done, n.Kind);
        Assert.Equal("修登录 · 已回复", n.Title);
        Assert.Equal("改好了： 登录页的 token 过期问题已修复。", n.Body);
    }

    [Fact]
    public void IdleToDoneDoesNotNotifyButWaitingAndErrorAlwaysDo()
    {
        var policy = new SessionNotificationPolicy(new FakeClock(DateTimeOffset.UnixEpoch));
        policy.Observe(S(SessionStatus.Idle), Background, null);
        Assert.Null(policy.Observe(S(SessionStatus.Done), Background, "x"));

        var waiting = policy.Observe(S(SessionStatus.Waiting, title: ""), Background, null);
        Assert.Equal(("新对话 · 等你确认", "AI 在等你确认"), (waiting!.Title, waiting.Body));
        var error = policy.Observe(S(SessionStatus.Error), Background, null);
        Assert.Equal(SessionNotificationKind.Error, error!.Kind);
        Assert.Equal("运行出错了，点开看看", error.Body);
    }

    [Fact]
    public void SameStatusAgainIsNotRepeatedAndCooldownBlocksFlapping()
    {
        var clock = new FakeClock(DateTimeOffset.UnixEpoch);
        var policy = new SessionNotificationPolicy(clock);
        Assert.NotNull(policy.Observe(S(SessionStatus.Waiting), Background, null));
        Assert.Null(policy.Observe(S(SessionStatus.Waiting), Background, null));

        policy.Observe(S(SessionStatus.Working), Background, null);
        Assert.Null(policy.Observe(S(SessionStatus.Waiting), Background, null)); // 冷却期内来回跳不再弹
        policy.Observe(S(SessionStatus.Working), Background, null);
        clock.Advance(SessionNotificationPolicy.Cooldown);
        Assert.NotNull(policy.Observe(S(SessionStatus.Waiting), Background, null));
    }

    [Fact]
    public void ForegroundViewingSameSessionOrDisabledSuppresses()
    {
        var policy = new SessionNotificationPolicy(new FakeClock(DateTimeOffset.UnixEpoch));
        policy.Observe(S(SessionStatus.Working), Background, null);
        Assert.Null(policy.Observe(S(SessionStatus.Done), new NotificationContext(true, AppInForeground: true, ViewingSessionId: "s1"), "x"));

        // 前台但在看别的会话：照样提醒
        policy.Observe(S(SessionStatus.Working, id: "s2"), Background, null);
        Assert.NotNull(policy.Observe(S(SessionStatus.Done, id: "s2"), new NotificationContext(true, true, "s1"), "x"));

        policy.Observe(S(SessionStatus.Working, id: "s3"), Background, null);
        Assert.Null(policy.Observe(S(SessionStatus.Error, id: "s3"), Background with { Enabled = false }, null));
    }

    [Fact]
    public void SummaryIsSingleLineAndTruncated()
    {
        Assert.Null(SessionNotificationPolicy.Summary("  \n "));
        var s = SessionNotificationPolicy.Summary(new string('长', 200))!;
        Assert.Equal(SessionNotificationPolicy.BodyMaxChars, s.Length);
        Assert.EndsWith("…", s, StringComparison.Ordinal);
    }

    [Fact]
    public void NotificationsSwitchDefaultsOn()
    {
        using var t = new TestDb();
        var settings = new SettingsStore(t.Db);
        Assert.True(settings.GetNotificationsEnabled());
        settings.SetNotificationsEnabled(false);
        Assert.False(settings.GetNotificationsEnabled());
    }
}
