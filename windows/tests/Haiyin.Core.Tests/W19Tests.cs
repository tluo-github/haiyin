using System.Text.Json;
using Haiyin.Core.Models;
using Haiyin.Core.Transcripts;

namespace Haiyin.Core.Tests;

/// <summary>W19：排队消息、附件清单拆分、步骤文字。</summary>
public class W19Tests
{
    private static string Queue(string operation, string? content = null) => content is null
        ? JsonSerializer.Serialize(new { type = "queue-operation", operation, timestamp = "2026-12-25T08:37:01Z" })
        : JsonSerializer.Serialize(new { type = "queue-operation", operation, timestamp = "2026-12-25T08:37:01Z", content });

    private static string Command(string prompt, string mode = "prompt", string origin = "human") => JsonSerializer.Serialize(new
    {
        type = "attachment",
        timestamp = "2026-12-25T08:37:01Z",
        attachment = new { type = "queued_command", prompt, commandMode = mode, origin = new { kind = origin } },
    });

    private static string User(string text) => JsonSerializer.Serialize(new
    {
        type = "user",
        timestamp = "2026-12-25T08:30:00Z",
        message = new { role = "user", content = text },
    });

    [Fact]
    public void AbsorbedMessageLeavesQueueAndJoinsTimelineWithoutNewTurn()
    {
        const string wrapped = "<pasted_content id=\"1\">\n改一下颜色\n</pasted_content id=\"1\">";
        var p = new TranscriptParser(SessionTool.Claude);
        p.Feed(User("开始"));
        p.Feed(Queue("enqueue", wrapped));
        Assert.Equal("改一下颜色", Assert.Single(p.Queued).Text);
        Assert.Single(p.Items);

        p.Feed(Queue("remove", wrapped));
        p.Feed(Command(wrapped));
        Assert.Empty(p.Queued);
        Assert.Equal(["开始", "改一下颜色"], p.Items.Select(i => i.Text));
        Assert.Equal(DateTimeOffset.Parse("2026-12-25T08:30:00Z", System.Globalization.CultureInfo.InvariantCulture), p.TurnStartedAt);
    }

    [Fact]
    public void TaskNotificationsHoldTheirPlaceButStayHidden()
    {
        const string note = "<task-notification>\n后台任务完成\n</task-notification>";
        var p = new TranscriptParser(SessionTool.Claude);
        p.Feed([Queue("enqueue", note), Queue("enqueue", "第二条")]);
        Assert.Equal("第二条", Assert.Single(p.Queued).Text);
        p.Feed(Queue("dequeue"));
        Assert.Single(p.Queued);
        p.Feed(Queue("dequeue"));
        Assert.Empty(p.Queued);
        p.Feed(Queue("dequeue"));
        p.Feed([Command(note, "task-notification", "task-notification"), Command("别的会话发来的", origin: "peer")]);
        Assert.Empty(p.Items);
    }

    [Fact]
    public void ToolResultSeveralPagesLaterStillResolvesTheCall()
    {
        var call = JsonSerializer.Serialize(new
        {
            type = "assistant",
            message = new { id = "m", content = new[] { new { type = "tool_use", id = "t1", name = "Read", input = new { file_path = "a.png" } } } },
        });
        var result = JsonSerializer.Serialize(new
        {
            type = "user",
            message = new { content = new[] { new { type = "tool_result", tool_use_id = "t1", content = "ok" } } },
        });
        var later = new TranscriptParser(SessionTool.Claude);
        later.Feed(result);
        var earlier = new TranscriptParser(SessionTool.Claude);
        earlier.Feed(call);
        Assert.Equal(ToolCallStatus.Pending, earlier.Items[0].ToolStatus);
        earlier.ResolveFrom(later.OrphanResults);
        Assert.Equal(ToolCallStatus.Ok, earlier.Items[0].ToolStatus);
    }

    [Fact]
    public void AutoColorIsStableAndIgnoresCase() =>
        Assert.Equal(Haiyin.Core.Sidebar.WorkspaceLook.AutoColorKey(@"D:\Code\haiyin"), Haiyin.Core.Sidebar.WorkspaceLook.AutoColorKey(@"d:\code\HAIYIN"));

    [Fact]
    public void SplitMessageRoundTripsBuildMessage()
    {
        Attachment[] files = [new(@"C:\a b\图.png", AttachmentKind.Image), new(@"C:\x`y", AttachmentKind.Folder), new(@"C:\n.txt", AttachmentKind.File)];
        var (body, parsed) = Attachments.SplitMessage(Attachments.BuildMessage("看看", files));
        Assert.Equal("看看", body);
        Assert.Equal(files, parsed);
        Assert.Equal("", Attachments.SplitMessage(Attachments.BuildMessage("", files)).Body);
    }

    [Theory]
    [InlineData("普通消息")]
    [InlineData("附件（本机路径，请直接读取或处理）：")]
    [InlineData("附件（本机路径，请直接读取或处理）：\n- 图片：`C:\\a.png`\n后面还有话")]
    public void SplitMessageKeepsTextThatIsNotAnAttachmentList(string text)
    {
        var (body, files) = Attachments.SplitMessage(text);
        Assert.Equal(text, body);
        Assert.Empty(files);
    }

    [Theory]
    [InlineData("Read", @"D:\a\b.cs", null, "读取 b.cs", null)]
    [InlineData("Bash", "ls -la", "列出文件", "列出文件", "ls -la")]
    [InlineData("Bash", "ls -la", null, "执行命令", "ls -la")]
    [InlineData("Grep", "foo", null, "搜索 foo", null)]
    [InlineData("Custom", null, null, "Custom：x", null)]
    public void StepTextDoesNotRepeatItself(string tool, string? target, string? note, string title, string? detail)
    {
        var item = new TranscriptItem { Kind = TranscriptItemKind.Tool, Text = tool + "：x", ToolName = tool, Target = target, Note = note };
        Assert.Equal(new ToolStepText(title, detail), ToolStepText.For(item));
    }
}
