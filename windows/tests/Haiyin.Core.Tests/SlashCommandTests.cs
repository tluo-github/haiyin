using Haiyin.Core.Hosting;
using Haiyin.Core.Models;
using Haiyin.Core.Transcripts;

namespace Haiyin.Core.Tests;

public class SlashCommandTests
{
    [Theory]
    [InlineData("/clear", "clear")]
    [InlineData("  /CLEAR  ", "clear")]
    [InlineData("/new", "new")]
    [InlineData("  /compact\n", "compact")]
    [InlineData("/compact 保留关键决定", "compact")]
    [InlineData("/plugin:review", "plugin:review")]
    [InlineData("/add-dir /tmp/work", "add-dir")]
    public void RecognizesSingleLineCommands(string text, string name) => Assert.Equal(name, PromptInput.SlashCommandName(text));

    [Theory]
    [InlineData(null)]
    [InlineData("")]
    [InlineData("/")]
    [InlineData("/ clear")]
    [InlineData("// 注释")]
    [InlineData("/clear\n第二行")]
    [InlineData("/clear\r\n\r\nC:\\img\\1.png")]
    [InlineData("/c/Users/test/1.png")]
    [InlineData("请帮我执行 /clear")]
    public void OtherTextIsNotACommand(string? text) => Assert.False(PromptInput.IsSlashCommand(text));

    [Fact]
    public void CompactSummaryIsNotShownAsUserMessage()
    {
        var parser = new TranscriptParser(SessionTool.Claude);
        parser.Feed("""{"type":"user","isCompactSummary":true,"isVisibleInTranscriptOnly":true,"message":{"role":"user","content":"This session is being continued"}}""");
        parser.Feed("""{"type":"user","message":{"role":"user","content":"继续"}}""");
        Assert.Equal("继续", Assert.Single(parser.Items).Text);
    }

    [Fact]
    public void WorkingBarKeepsLongCommandOnOneLine()
    {
        var command = "$ cat > a.cs <<'E'\r\n  using X;\n\nE\n" + string.Join('\n', Enumerable.Repeat("echo ok", 200));
        var line = WorkingActivityExtractor.OneLine(command);
        Assert.StartsWith("$ cat > a.cs <<'E' using X; E echo ok", line, StringComparison.Ordinal);
        Assert.DoesNotContain('\n', line);
        Assert.Equal(301, line.Length);
        Assert.Equal(21, WorkingActivityExtractor.Tip(command)!.Split('\n').Length);
        Assert.Equal("a\nb", WorkingActivityExtractor.Tip("a\r\nb"));
        Assert.Null(WorkingActivityExtractor.Tip(null));
    }

    private static List<string> Record(string text)
    {
        var log = new List<string>();
        PromptInput.Send(text, log.Add, d => log.Add($"等 {d.TotalMilliseconds}"));
        return log;
    }

    [Theory]
    [InlineData("/clear")]
    [InlineData("/new")]
    [InlineData("/compact")]
    public void CommandIsTypedThenEnteredOnceWithoutPaste(string text)
    {
        Assert.Equal([text, "等 200", "\r"], Record(text + "\n"));
        Assert.False(PromptInput.ShouldConfirmSubmit(text));
    }

    [Theory]
    [InlineData("你好")]
    [InlineData("/c/Users/test/1.png")]
    [InlineData("/clear\n第二行")]
    public void OrdinaryMessageStillUsesBracketedPaste(string text)
    {
        var sent = Assert.Single(Record(text));
        Assert.StartsWith("\u001b[200~", sent, StringComparison.Ordinal);
        Assert.EndsWith("\u001b[201~\r", sent, StringComparison.Ordinal);
        Assert.True(PromptInput.ShouldConfirmSubmit(text));
    }
}
