using Haiyin.Core.Hosting;
using Haiyin.Core.Models;
using Haiyin.Core.Storage;
using Haiyin.Core.Transcripts;

namespace Haiyin.Core.Tests;

/// <summary>W15：Esc 打断策略、打断确认、贴底 / 离底状态机与防漏读。</summary>
public class W15Tests
{
    private static readonly DateTimeOffset Now = new(2026, 12, 25, 12, 0, 0, TimeSpan.Zero);
    private static readonly EscapeKeyContext Working = new() { Running = true, Status = SessionStatus.Working };

    [Fact]
    public void PlainEscapeInterruptsOnlyWorkingSession()
    {
        Assert.True(EscapeInterruptPolicy.ShouldInterrupt(Working, Now, null));
        Assert.False(EscapeInterruptPolicy.ShouldInterrupt(Working with { Running = false }, Now, null));
        foreach (var status in new[] { SessionStatus.Idle, SessionStatus.Waiting, SessionStatus.Done, SessionStatus.Error, SessionStatus.Offline, null })
        {
            Assert.False(EscapeInterruptPolicy.ShouldInterrupt(Working with { Status = status }, Now, null));
        }
    }

    [Fact]
    public void EscapeYieldsToOverlayImeModifiersAndRepeat()
    {
        Assert.False(EscapeInterruptPolicy.ShouldInterrupt(Working with { HasOverlay = true }, Now, null));
        Assert.False(EscapeInterruptPolicy.ShouldInterrupt(Working with { IsComposing = true }, Now, null));
        Assert.False(EscapeInterruptPolicy.ShouldInterrupt(Working with { HasModifiers = true }, Now, null));
        Assert.False(EscapeInterruptPolicy.ShouldInterrupt(Working with { IsRepeat = true }, Now, null));
    }

    [Theory]
    [InlineData(0, false)]
    [InlineData(299, false)]
    [InlineData(300, true)]
    [InlineData(5000, true)]
    public void EscapeIsThrottled(int elapsedMs, bool expected) =>
        Assert.Equal(expected, EscapeInterruptPolicy.ShouldInterrupt(Working, Now.AddMilliseconds(elapsedMs), Now));

    [Fact]
    public void ProbeSeesOnlyMarkersAppendedAfterInterrupt()
    {
        using var dir = new TempDir();
        var path = Path.Combine(dir.Path, "s.jsonl");
        const string marker = """{"type":"user","message":{"role":"user","content":[{"type":"text","text":"[Request interrupted by user]"}]}}""" + "\n";
        File.WriteAllText(path, marker);

        var probe = new InterruptProbe(path);
        Assert.Equal(InterruptOutcome.Unknown, probe.Check());
        // 正文里引用这句（引号被转义）不算
        File.AppendAllText(path, """{"type":"assistant","message":{"content":[{"type":"text","text":"看 \"text\":\"[Request interrupted by user]\""}]}}""" + "\n");
        Assert.Equal(InterruptOutcome.Output, probe.Check());
        File.AppendAllText(path, marker);
        Assert.Equal(InterruptOutcome.Interrupted, probe.Check());

        Assert.Equal(InterruptOutcome.Unknown, new InterruptProbe(Path.Combine(dir.Path, "没有.jsonl")).Check());
    }

    [Fact]
    public void SendEscapeIgnoresMissingAndOfflineSessions()
    {
        using var t = new TestDb();
        var sessions = new SessionStore(t.Db);
        using var manager = new HostedSessionManager(t.Paths, sessions, new WorkspaceStore(t.Db),
            () => new HostingEnvironment(t.Paths.Root, null, null, null));
        sessions.Upsert(new Session { Id = "off", Tool = SessionTool.Claude, Cwd = t.Paths.Root, Status = SessionStatus.Offline });

        Assert.False(manager.SendEscape("off"));
        Assert.False(manager.SendEscape("没有这个会话"));
    }

    [Fact]
    public void PinnedTimelineFollowsAndSurvivesHeightChanges()
    {
        var pin = new TimelinePinState();
        pin.OnScrolled(1000, 1000);
        Assert.True(pin.OnTailChanged(isMessage: true));
        // 内容变高（长回复）：偏移没动，仍算贴底
        pin.OnScrolled(1000, 1800);
        Assert.True(pin.Pinned);
        // 工具块折叠：内容变矮，偏移被夹到新的底部
        pin.OnScrolled(700, 700);
        Assert.True(pin.Pinned);
        Assert.False(pin.HasUnread);
    }

    [Fact]
    public void ScrollingUpUnpinsAndNewMessageRaisesUnreadUntilBottom()
    {
        var pin = new TimelinePinState();
        pin.OnScrolled(1000, 1000);
        pin.OnScrolled(960, 1000);
        Assert.True(pin.Pinned); // 阈值内的小幅滚动不算离底
        pin.OnScrolled(500, 1000);
        Assert.False(pin.Pinned);

        Assert.False(pin.OnTailChanged(isMessage: false));
        Assert.False(pin.HasUnread); // 只是工具步骤，不提示
        Assert.False(pin.OnTailChanged(isMessage: true));
        Assert.True(pin.HasUnread);

        pin.OnScrolled(800, 1400); // 往下滚但没到底
        Assert.True(pin.HasUnread);
        pin.OnScrolled(1390, 1400);
        Assert.True(pin.Pinned);
        Assert.False(pin.HasUnread);
    }

    [Fact]
    public void JumpClearsUnreadAndUserExpandDoesNotForceFollow()
    {
        var pin = new TimelinePinState();
        pin.OnScrolled(1000, 1000);
        pin.OnScrolled(100, 1000);
        pin.OnTailChanged(isMessage: true);
        pin.JumpToBottom();
        Assert.True(pin.Pinned);
        Assert.False(pin.HasUnread);

        pin.OnUserExpanded(1000, 1500);
        Assert.False(pin.Pinned);
    }

    /// <summary>半行留到下次：补全后即使修改时间没变也必须读出来（只认文件长度，不认时间）。</summary>
    [Fact]
    public void PagerNeverSkipsLinesCompletedWithinSameTimestamp()
    {
        using var dir = new TempDir();
        var path = Path.Combine(dir.Path, "s.jsonl");
        File.WriteAllText(path, "{\"a\":1}\n{\"b\":");
        var stamp = File.GetLastWriteTimeUtc(path);
        var pager = new TranscriptPager(path);
        Assert.Equal(["{\"a\":1}"], pager.ReadNew());
        Assert.Empty(pager.ReadNew());

        File.AppendAllText(path, "2}\n");
        File.SetLastWriteTimeUtc(path, stamp);
        Assert.Equal(["{\"b\":2}"], pager.ReadNew());
    }
}
