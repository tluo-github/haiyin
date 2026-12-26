using Haiyin.Core.Accounts;
using Haiyin.Core.Hosting;
using Haiyin.Core.Models;
using Haiyin.Core.Setup;
using Haiyin.Core.Skills;
using Haiyin.Core.Storage;

namespace Haiyin.Core.Tests;

/// <summary>W23：Claude 多账号与额度。</summary>
public class W23Tests
{
    private static readonly DateTimeOffset Now = new(2026, 12, 25, 18, 5, 0, TimeSpan.FromHours(8));

    [Fact]
    public void ParsesClaudeUsage()
    {
        const string output = """
            {"type":"result","result":"You are using a subscription\n\nCurrent session: 55% used · 4h 29m of 5h · resets Dec 25, 6:40pm (Asia/Shanghai)\nCurrent week (all models): 98% used · day 6 of 7 · resets Dec 27, 3am (Asia/Shanghai)\nCurrent week (Opus): 12.5% used\n"}
            """;
        var q = QuotaParser.Claude(QuotaParser.ClaudeResultText(output), Now);
        Assert.Equal(["5 小时", "本周", "本周 · Opus"], q.Select(x => x.Label));
        Assert.Equal([55, 98, 12.5], q.Select(x => x.UsedPercent));
        Assert.Equal(new DateTimeOffset(2026, 12, 25, 18, 40, 0, TimeSpan.FromHours(8)), q[0].ResetsAt);
        Assert.Equal(new DateTimeOffset(2026, 12, 27, 3, 0, 0, TimeSpan.FromHours(8)), q[1].ResetsAt);
        Assert.Null(q[2].ResetsAt);
        Assert.Equal(1 - (35 / 300.0), q[0].Elapsed(Now)!.Value, 3);
        Assert.Empty(QuotaParser.Claude("API Error", Now));
    }

    [Theory]
    [InlineData("Jan 1, 3am", 2027, 1, 1, 3)]
    [InlineData("Dec 26 at 6:00pm", 2026, 12, 26, 18)]
    [InlineData("3am", 2026, 12, 26, 3)]
    [InlineData("11pm", 2026, 12, 25, 23)]
    public void ResetTimeWithoutYearPicksNextOccurrence(string text, int y, int m, int d, int h) =>
        Assert.Equal(new DateTimeOffset(y, m, d, h, 0, 0, TimeSpan.FromHours(8)), QuotaParser.ParseReset(text, "Asia/Shanghai", Now));

    [Fact]
    public void ParsesAgyUsageAsUsedPercent()
    {
        const string json = """
            note
            {"command":{"data":{"groups":[{"name":"Gemini Models","buckets":[
              {"id":"gemini-weekly","window":"weekly","remaining_fraction":0.75,"reset_time":"2026-12-30T00:00:00Z"},
              {"id":"gemini-5h","window":"5h","remaining_fraction":1}]}]}}}
            """;
        var q = QuotaParser.Agy(json);
        Assert.Equal(["5 小时", "本周"], q.Select(x => x.Label));
        Assert.Equal([0, 25], q.Select(x => x.UsedPercent));
        Assert.All(q, x => Assert.Equal("Gemini Models", x.Group));
        Assert.Empty(QuotaParser.Agy("{}"));
        Assert.Equal("b@example.com", QuotaParser.AgyEmail("applyAuthResult: email=a@example.com, x\nauthenticated successfully as B@example.com\n"));
    }

    [Theory]
    [InlineData(35, "35分钟")]
    [InlineData(217, "3小时37分")]
    [InlineData(1920, "1天8小时")]
    [InlineData(-5, "0分钟")]
    public void FormatsRemaining(int minutes, string expected) => Assert.Equal(expected, QuotaWindow.FormatRemaining(TimeSpan.FromMinutes(minutes)));

    [Fact]
    public void AuthStatusCarriesEmailAndPlan()
    {
        var auth = CliEnvironmentService.ParseAuthStatus("""{"loggedIn":true,"authMethod":"claude.ai","email":"a@example.com","subscriptionType":"pro"}""")!;
        Assert.Equal(("a@example.com", "pro"), (auth.Email, auth.Plan));
    }

    [Fact]
    public void LaunchPlanCarriesAccountAndRole()
    {
        var id = Guid.NewGuid().ToString();
        var plan = LaunchPlanner.Claude("claude.exe", "p", id, resume: false, null, @"D:\acc", @"D:\r.md");
        Assert.Equal(@"D:\acc", plan.Environment["CLAUDE_CONFIG_DIR"]);
        Assert.Equal(["--permission-mode", "auto", "--session-id", id, "--append-system-prompt-file", @"D:\r.md"], plan.Arguments);
        Assert.False(LaunchPlanner.Claude("claude.exe", "p", id, false, null).Environment.ContainsKey("CLAUDE_CONFIG_DIR"));
    }

    [Fact]
    public void AccountSharesSessionsButNotLoginAndDeleteKeepsMainData()
    {
        using var dir = new TempDir();
        var profile = Directory.CreateDirectory(Path.Combine(dir.Path, "user")).FullName;
        var main = Path.Combine(profile, ".claude");
        var transcript = Path.Combine(main, "projects", "p", "a.jsonl");
        Directory.CreateDirectory(Path.GetDirectoryName(transcript)!);
        File.WriteAllText(transcript, "{}");
        File.WriteAllText(Path.Combine(main, "settings.json"), """{"hooks":{}}""");
        File.WriteAllText(Path.Combine(main, ".credentials.json"), "main-login");
        File.WriteAllText(Path.Combine(profile, ".claude.json"), """{"oauthAccount":{"x":1},"mcpServers":{"m":{}}}""");
        var accounts = new ClaudeAccounts(new HaiyinPaths(Path.Combine(dir.Path, "data")), profile);

        var name = accounts.Create();
        Assert.Equal("claude-2", name);
        Assert.Equal([name], accounts.List());
        var home = accounts.DirectoryOf(name);
        Assert.True(Junction.PointsTo(Path.Combine(home, "projects"), Path.Combine(main, "projects")));
        Assert.True(File.Exists(Path.Combine(home, "projects", "p", "a.jsonl")));
        Assert.False(File.Exists(Path.Combine(home, ".credentials.json")));
        var config = File.ReadAllText(accounts.ConfigPath(name));
        Assert.DoesNotContain("oauthAccount", config, StringComparison.Ordinal);
        Assert.Contains("mcpServers", config, StringComparison.Ordinal);

        File.WriteAllText(Path.Combine(main, "settings.json"), """{"hooks":{"a":1}}""");
        accounts.Prepare(name);
        Assert.Contains("\"a\"", File.ReadAllText(Path.Combine(home, "settings.json")), StringComparison.Ordinal);

        accounts.Delete(name);
        Assert.False(Directory.Exists(home));
        Assert.True(File.Exists(transcript));
        Assert.Throws<InvalidOperationException>(() => accounts.Prepare(name));
        Assert.Throws<ArgumentException>(() => accounts.DirectoryOf(@"..\x"));
    }

    [Fact]
    public void SessionKeepsRoleAndAccount()
    {
        using var t = new TestDb();
        var store = new SessionStore(t.Db);
        store.Upsert(new Session { Id = "s", Tool = SessionTool.Claude, Cwd = @"D:\", RoleId = "qa", Account = "claude-2" });
        Assert.Equal(("qa", "claude-2"), (store.Get("s")!.RoleId, store.Get("s")!.Account));
        Assert.True(store.UpdateAccount("s", null));
        Assert.Null(store.Get("s")!.Account);
    }
}
