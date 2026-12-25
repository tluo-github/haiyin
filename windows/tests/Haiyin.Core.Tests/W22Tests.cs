using Haiyin.Core.Hosting;
using Haiyin.Core.Models;
using Haiyin.Core.Roles;
using Haiyin.Core.Sidebar;
using Haiyin.Core.Storage;

namespace Haiyin.Core.Tests;

/// <summary>W22：角色。</summary>
public class W22Tests
{
    [Theory]
    [InlineData("QA Lead!", "qa-lead")]
    [InlineData("  报表 核对 ", "role")]
    [InlineData("none", "role")]
    [InlineData("a__b-", "a__b")]
    public void SanitizeIdKeepsOnlySafeCharacters(string raw, string expected) => Assert.Equal(expected, RoleLook.SanitizeId(raw));

    [Fact]
    public void StoreRoundTripsAndFiltersByToolAndProject()
    {
        using var t = new TestDb();
        var store = new RoleStore(t.Db);
        var a = store.Add(new Role { Id = "qa", Name = "验收", RuleFiles = ["QA.md"], Prompt = "只验不改", IsBrain = true, Color = "rose" });
        var b = store.Add(new Role { Id = "qa", Name = "项目验收", Project = "Demo", Tools = ["claude"] });
        store.Add(new Role { Id = "off", Name = "停用", Enabled = false });

        Assert.Equal("qa-2", b.Id);
        var read = store.Get("qa")!;
        Assert.Equal(["QA.md"], read.RuleFiles);
        Assert.True(read.IsBrain);
        Assert.Equal(a.UpdatedAt.ToUnixTimeSeconds(), read.UpdatedAt.ToUnixTimeSeconds());
        Assert.Equal(["qa-2", "qa"], store.ListFor(SessionTool.Claude, @"D:\x\demo\").Select(r => r.Id));
        Assert.Equal(["qa"], store.ListFor(SessionTool.Agy, @"D:\x\demo").Select(r => r.Id));
        Assert.Equal(["qa"], store.ListFor(SessionTool.Claude, @"D:\x\other").Select(r => r.Id));
        Assert.Throws<ArgumentException>(() => store.Upsert(new Role { Id = "Bad Id", Name = "x" }));
        Assert.True(store.Delete("qa"));
        Assert.Null(store.Get("qa"));
    }

    [Fact]
    public void PromptsPreferProjectRulesAndFallBackToShared()
    {
        using var dir = new TempDir();
        var cwd = Directory.CreateDirectory(Path.Combine(dir.Path, "proj")).FullName;
        var project = Directory.CreateDirectory(Path.Combine(cwd, "docs", "rules")).FullName;
        var shared = Directory.CreateDirectory(Path.Combine(dir.Path, "rules")).FullName;
        File.WriteAllText(Path.Combine(project, "A.md"), "项目 A\n");
        File.WriteAllText(Path.Combine(shared, "A.md"), "通用 A");
        File.WriteAllText(Path.Combine(shared, "B.md"), "通用 B");
        var role = new Role { Id = "r", Name = "r", RuleFiles = ["A.md", "B.md"], Prompt = " 简短回答 " };

        Assert.Equal("项目 A\n\n通用 B\n\n简短回答\n", RolePrompt.SystemPrompt(role, cwd, shared, dir.Path));
        Assert.Equal($"请先阅读 {project}\\A.md 和 {shared}\\B.md 并严格遵守其中的全部守则。\n\n简短回答\n\n你好",
            RolePrompt.OpeningMessage(role, "你好", cwd, shared, dir.Path));
        Assert.EndsWith("待命中」。", RolePrompt.OpeningMessage(role with { Prompt = "" }, null, cwd, shared, dir.Path), StringComparison.Ordinal);
        Assert.Equal(["C.md"], RolePrompt.MissingRules(role with { RuleFiles = ["A.md", "C.md"] }, cwd, shared, dir.Path));
        var empty = new Role { Id = "e", Name = "e" };
        Assert.Null(RolePrompt.SystemPrompt(empty, cwd, shared, dir.Path));
        Assert.Equal("你好", RolePrompt.OpeningMessage(empty, "你好", cwd, shared, dir.Path));
        Assert.Null(RolePrompt.OpeningMessage(empty, null, cwd, shared, dir.Path));
    }

    [Fact]
    public void ImportReadsMacFormats()
    {
        var wrapped = RoleImport.Parse("""{"presets":[{"id":"Default QA","name":"验收员","role":"qa","ruleFiles":["QA.md"],"tools":["claude","codex"]},{"id":"b","role":"brain"}]}""");
        Assert.Equal(["default-qa", "b"], wrapped.Select(r => r.Id));
        Assert.Equal(["claude", "codex"], wrapped[0].Tools);
        Assert.True(wrapped[1].IsBrain);
        Assert.Equal("rose", wrapped[1].Color);
        Assert.Single(RoleImport.Parse("""[{"id":"x","enabled":false}]"""), r => !r.Enabled);
        Assert.Throws<InvalidDataException>(() => RoleImport.Parse("""{"a":1}"""));
        Assert.Throws<InvalidDataException>(() => RoleImport.Parse("not json"));
    }

    [Fact]
    public void StartNewRejectsRoleWithMissingRulesBeforeCreatingSession()
    {
        using var t = new TestDb();
        using var dir = new TempDir();
        var sessions = new SessionStore(t.Db);
        using var manager = new HostedSessionManager(t.Paths, sessions, new WorkspaceStore(t.Db), () => new HostingEnvironment(dir.Path, null, null, null));
        var ex = Assert.Throws<InvalidOperationException>(() =>
            manager.StartNew(SessionTool.Claude, dir.Path, null, role: new Role { Id = "r", Name = "甲", RuleFiles = ["没有.md"] }));
        Assert.Contains("没有.md", ex.Message, StringComparison.Ordinal);
        Assert.Empty(sessions.List());
    }

    [Fact]
    public void AgyTrustIsPassedForThisSessionOnly()
    {
        using var dir = new TempDir();
        var settings = Path.Combine(dir.Path, "settings.json");
        File.WriteAllText(settings, """{"trustedWorkspaces":["D:\\a"],"other":1}""");
        var before = File.ReadAllText(settings);
        Assert.Null(Haiyin.Core.Setup.AgyWorkspaceTrust.SessionSettings(settings, @"d:\A\"));
        Assert.Equal("""{"trustedWorkspaces":["D:\\a","D:\\新 项目"]}""", Haiyin.Core.Setup.AgyWorkspaceTrust.SessionSettings(settings, @"D:\新 项目"));
        Assert.Equal(before, File.ReadAllText(settings));
        Assert.Equal("""{"trustedWorkspaces":["D:\\b"]}""", Haiyin.Core.Setup.AgyWorkspaceTrust.SessionSettings(Path.Combine(dir.Path, "none.json"), @"D:\b"));
        Assert.Equal(["--dangerously-skip-permissions", "--settings", @"D:\s.json"], LaunchPlanner.Agy("agy.exe", "p", null, @"D:\s.json").Arguments);
    }

    [Fact]
    public void OnlineBrainSessionsSortFirst()
    {
        var ws = new Workspace { Id = "w", Name = "w", Path = @"D:\w" };
        Session S(string id, string status, string? role, int minute) => new()
        {
            Id = id, Tool = SessionTool.Claude, Cwd = ws.Path, WorkspaceId = "w", Status = status, RoleId = role,
            CreatedAt = DateTimeOffset.UnixEpoch.AddMinutes(minute), UpdatedAt = DateTimeOffset.UnixEpoch.AddMinutes(minute),
        };
        var groups = WorkspaceGroups.Build([ws],
            [S("new", SessionStatus.Idle, null, 9), S("brain", SessionStatus.Idle, "b", 1), S("offBrain", SessionStatus.Offline, "b", 2), S("off", SessionStatus.Offline, null, 3)],
            new HashSet<string> { "b" });
        Assert.Equal(["brain", "new", "off", "offBrain"], groups[0].Sessions.Select(s => s.Id));
    }
}
