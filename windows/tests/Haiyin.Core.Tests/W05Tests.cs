using Haiyin.Core.Skills;
using Haiyin.Core.Storage;

namespace Haiyin.Core.Tests;

public class SkillMarkdownTests
{
    [Fact]
    public void ParsesChineseFrontmatterMetadataAndBody()
    {
        var info = SkillMarkdown.Parse("\uFEFF---\r\nname: wechat-ops\r\ndescription: \"排查司库系统报错：读微信群聊天记录\"\r\nmetadata:\r\n  workspace: D:\\工作\\司库  # 工作目录\r\n  displayName: '微信群排错'\r\n---\r\n# 用法\r\n先读聊天记录。\r\n");

        Assert.True(info.HasFrontmatter);
        Assert.Equal("wechat-ops", info.Name);
        Assert.Equal("排查司库系统报错：读微信群聊天记录", info.Description);
        Assert.Equal(@"D:\工作\司库", info.Workspace);
        Assert.Equal("微信群排错", info.DisplayName);
        Assert.Equal("# 用法\n先读聊天记录。", info.Body);
    }

    [Fact]
    public void BlockScalarsAndNestedKeysAreHandled()
    {
        var info = SkillMarkdown.Parse("---\ndescription: >-\n  第一行\n  第二行\nother:\n  name: 嵌套的不算\nname: top\n---\n正文");

        Assert.Equal("第一行 第二行", info.Description);
        Assert.Equal("top", info.Name);
        Assert.Null(info.Workspace);
    }

    [Fact]
    public void MissingFrontmatterOrFieldsAreNull()
    {
        var plain = SkillMarkdown.Parse("# 只是一篇说明\n没有 frontmatter");
        Assert.False(plain.HasFrontmatter);
        Assert.Null(plain.Name);
        Assert.Null(plain.Description);
        Assert.Contains("没有 frontmatter", plain.Body, StringComparison.Ordinal);

        var empty = SkillMarkdown.Parse("---\nname:\n---\n");
        Assert.True(empty.HasFrontmatter);
        Assert.Null(empty.Name);
    }

    [Theory]
    [InlineData("my-skill", @"C:\x\folder", "my-skill")]
    [InlineData(null, @"C:\x\报表 助手\", "报表-助手")]
    [InlineData("a/b:c", @"C:\x\f", "a-b-c")]
    public void SkillIdFallsBackToFolderAndIsFileNameSafe(string? name, string folder, string expected)
    {
        var info = name is null ? null : new SkillInfo(name, null, null, null, "", true);
        Assert.Equal(expected, SkillMarkdown.SkillId(info, folder));
    }
}

public class ActionCardTests
{
    [Fact]
    public void ParsesAiCardIgnoringUnknownFields()
    {
        var card = CardLoader.Parse("""
            { "name": "报表汇总", "icon": "tablecells", "color": "green", "summary": "汇总",
              "skills": ["sheet-tool"], "accept": ["xlsx", "folder"], "ai": true, "defaultTool": "claude",
              "contextPrompt": "按规矩汇总。", "prompt": "处理 {name}", "quickPrompts": ["按月"], "pinned": true,
              "futureField": { "x": 1 }, // 注释也能读
            }
            """, "工作/report", "工作", @"C:\cards\工作\report.json")!;

        Assert.Equal("报表汇总", card.Name);
        Assert.Equal("工作", card.Group);
        Assert.Equal("工作/report", card.Id);
        Assert.Equal(["sheet-tool"], card.Skills);
        Assert.True(card.Pinned);
        Assert.True(card.NeedsFiles);
    }

    [Theory]
    [InlineData("""{ "name": "打开文件夹", "command": "open {dir}" }""")]
    [InlineData("""{ "name": "终端", "ai": true, "terminal": true }""")]
    [InlineData("""{ "ai": true }""")]
    [InlineData("not json")]
    public void SkipsTerminalCommandAndInvalidCards(string json)
    {
        Assert.Null(CardLoader.Parse(json, "x/y", "x", null));
    }

    [Fact]
    public void LoadDirectoryReadsPacksAndSkipsBadFiles()
    {
        using var dir = new TempDir();
        var pack = Directory.CreateDirectory(Path.Combine(dir.Path, "工作")).FullName;
        File.WriteAllText(Path.Combine(pack, "b.json"), """{ "name": "B", "ai": true }""");
        File.WriteAllText(Path.Combine(pack, "a.json"), """{ "name": "A", "ai": true, "group": "自定义组" }""");
        File.WriteAllText(Path.Combine(pack, "bad.json"), "{");
        File.WriteAllText(Path.Combine(pack, "cmd.json"), """{ "name": "命令", "command": "ls" }""");

        var cards = CardLoader.LoadDirectory(dir.Path);

        Assert.Equal(["A", "B"], cards.Select(c => c.Name));
        Assert.Equal("自定义组", cards[0].Group);
        Assert.Equal("工作", cards[1].Group);
        Assert.Equal("工作/a", cards[0].Id);
        Assert.Empty(CardLoader.LoadDirectory(Path.Combine(dir.Path, "missing")));
    }

    [Fact]
    public void BuiltinsAreAiCardsWithUniqueIds()
    {
        Assert.Equal(["文档总结", "表格整理", "文字润色", "双语翻译", "微信聊天整理"], CardLoader.Builtins.Select(c => c.Name));
        Assert.All(CardLoader.Builtins, c => Assert.True(c.IsBuiltin && c.Ai == true));
        Assert.Equal(CardLoader.Builtins.Count, CardLoader.Builtins.Select(c => c.Id).Distinct().Count());
    }

    [Fact]
    public void AcceptsChecksExtensionsFoldersAndWildcard()
    {
        using var dir = new TempDir();
        var card = new ActionCard { Name = "x", Ai = true, Accept = ["XLSX", ".csv", "folder"] };

        Assert.True(card.Accepts([@"C:\a\b.xlsx", @"C:\a\c.CSV", dir.Path]));
        Assert.False(card.Accepts([@"C:\a\b.pdf"]));
        Assert.False(card.Accepts([]));
        Assert.True((card with { Accept = ["*"] }).Accepts([@"C:\a\any.bin"]));
        Assert.False((card with { Accept = null }).Accepts([@"C:\a\b.xlsx"]));
    }
}

public class CardPromptTests
{
    private static readonly ActionCard Card = new()
    {
        Name = "汇总",
        Ai = true,
        Skills = ["sheet-tool", " sheet-tool ", "chart"],
        ContextPrompt = " 不要改原文件。 ",
    };

    [Fact]
    public void FillsFilePlaceholders()
    {
        var text = CardPrompt.Render(Card, "处理 {name}（{stem}）在 {dir}；全部：\n{files}；首个：{file}；未知 {other}",
            [@"D:\报表\一月 汇总.xlsx", @"D:\报表\二月.xlsx"]);

        Assert.Equal(
            "请使用以下技能：sheet-tool、chart。\n\n不要改原文件。\n\n" +
            "处理 一月 汇总.xlsx（一月 汇总）在 D:\\报表；全部：\nD:\\报表\\一月 汇总.xlsx\nD:\\报表\\二月.xlsx；首个：D:\\报表\\一月 汇总.xlsx；未知 {other}",
            text);
    }

    [Fact]
    public void AppendsFileListWhenNoPlaceholder()
    {
        var plain = Card with { Skills = null, ContextPrompt = null };

        Assert.Equal("看一下\n\n文件：\nC:\\a.pdf\nC:\\b.pdf", CardPrompt.Render(plain, "看一下", [@"C:\a.pdf", @"C:\b.pdf"]));
        Assert.Equal("总结这个文件：C:\\a.pdf", CardPrompt.Render(plain, "总结这个文件：", [@"C:\a.pdf"]));
        Assert.Equal("文件：\nC:\\a.pdf", CardPrompt.Render(plain, "  ", [@"C:\a.pdf"]));
        Assert.Equal("只有文字", CardPrompt.Render(plain, "只有文字", []));
        Assert.Equal("", CardPrompt.Render(plain, null, []));
    }

    [Fact]
    public void FolderAsFirstFileGivesItsName()
    {
        var text = CardPrompt.Render(Card with { Skills = null, ContextPrompt = null }, "整理 {name}", [@"D:\微信流\产品群\"]);
        Assert.Equal("整理 产品群", text);
    }
}

public class CardLaunchTests
{
    [Fact]
    public void WorkingDirectoryPriority()
    {
        using var dir = new TempDir();
        var chosen = Directory.CreateDirectory(Path.Combine(dir.Path, "chosen")).FullName;
        var cardCwd = Directory.CreateDirectory(Path.Combine(dir.Path, "profile", "work")).FullName;
        var fileDir = Directory.CreateDirectory(Path.Combine(dir.Path, "files")).FullName;
        var file = Path.Combine(fileDir, "a.xlsx");
        File.WriteAllText(file, "");
        var profile = Path.Combine(dir.Path, "profile");
        var card = new ActionCard { Name = "x", Ai = true, Cwd = "~/work" };

        Assert.Equal(chosen, CardLaunch.ResolveWorkingDirectory(card, [file], chosen, profile, "FALLBACK"));
        Assert.Equal(cardCwd, CardLaunch.ResolveWorkingDirectory(card, [file], null, profile, "FALLBACK"));
        Assert.Equal(fileDir, CardLaunch.ResolveWorkingDirectory(card with { Cwd = @"C:\missing\dir" }, [file], null, profile, "FALLBACK"));
        Assert.Equal(fileDir, CardLaunch.ResolveWorkingDirectory(card with { Cwd = null }, [fileDir], null, profile, "FALLBACK"));
        Assert.Equal("FALLBACK", CardLaunch.ResolveWorkingDirectory(card with { Cwd = null }, [], " ", profile, "FALLBACK"));
    }
}

public class JunctionTests
{
    [Fact]
    public void CreateDetectAndRemoveKeepsSourceFiles()
    {
        using var dir = new TempDir();
        var source = Directory.CreateDirectory(Path.Combine(dir.Path, "源 技能 & 100%")).FullName;
        File.WriteAllText(Path.Combine(source, "SKILL.md"), "原件");
        Directory.CreateDirectory(Path.Combine(source, "sub"));
        File.WriteAllText(Path.Combine(source, "sub", "deep.txt"), "深层");
        var link = Path.Combine(dir.Path, "links", "my-skill");

        Junction.Create(link, source + Path.DirectorySeparatorChar);

        Assert.True(Junction.IsLink(link));
        Assert.Equal(source, Junction.Target(link), ignoreCase: true);
        Assert.True(Junction.PointsTo(link, source));
        Assert.Equal("原件", File.ReadAllText(Path.Combine(link, "SKILL.md")));
        Assert.Equal("深层", File.ReadAllText(Path.Combine(link, "sub", "deep.txt")));

        Assert.True(Junction.Remove(link));

        Assert.False(Directory.Exists(link));
        Assert.Equal("原件", File.ReadAllText(Path.Combine(source, "SKILL.md")));
        Assert.Equal("深层", File.ReadAllText(Path.Combine(source, "sub", "deep.txt")));
    }

    [Fact]
    public void RemoveRefusesRealDirectoriesAndCreateRefusesOccupiedPaths()
    {
        using var dir = new TempDir();
        var real = Directory.CreateDirectory(Path.Combine(dir.Path, "real")).FullName;
        File.WriteAllText(Path.Combine(real, "keep.txt"), "x");

        Assert.False(Junction.IsLink(real));
        Assert.Null(Junction.Target(real));
        Assert.False(Junction.Remove(real));
        Assert.True(File.Exists(Path.Combine(real, "keep.txt")));
        Assert.Throws<IOException>(() => Junction.Create(real, dir.Path));
        Assert.Throws<DirectoryNotFoundException>(() => Junction.Create(Path.Combine(dir.Path, "l"), Path.Combine(dir.Path, "missing")));
        Assert.False(Directory.Exists(Path.Combine(dir.Path, "l")));
    }
}

public class SkillManagerTests
{
    private sealed class Fixture : IDisposable
    {
        private readonly TestDb _db = new();

        public Fixture()
        {
            Profile = Directory.CreateDirectory(Path.Combine(_db.Paths.Root, "profile")).FullName;
            Store = new SkillStore(_db.Db);
            Manager = new SkillManager(Store, SkillManager.DefaultTargets(Profile));
        }

        public string Profile { get; }
        public SkillStore Store { get; }
        public SkillManager Manager { get; }

        public string NewSkill(string folder, string? name, string description = "做报表")
        {
            var path = Directory.CreateDirectory(Path.Combine(_db.Paths.Root, "src", folder)).FullName;
            var front = name is null ? "" : $"name: {name}\n";
            File.WriteAllText(Path.Combine(path, "SKILL.md"), $"---\n{front}description: {description}\nmetadata:\n  displayName: 报表助手\n---\n正文");
            File.WriteAllText(Path.Combine(path, "tool.py"), "print(1)");
            return path;
        }

        public void Dispose() => _db.Dispose();
    }

    [Fact]
    public void RegisterLinksIntoClaudeAndAgentsSkillDirs()
    {
        using var f = new Fixture();
        var source = f.NewSkill("report skill", "report");

        var entry = f.Manager.Register(source);

        Assert.Equal("report", entry.Record.Id);
        Assert.Equal("报表助手", entry.Record.Name);
        Assert.Equal("做报表", entry.Record.Description);
        Assert.True(entry.SourceExists);
        Assert.All(entry.Links, l => Assert.Equal(SkillLinkState.Linked, l.State));
        Assert.Equal(Path.Combine(f.Profile, ".claude", "skills", "report"), entry.Links[0].LinkPath);
        Assert.Equal(Path.Combine(f.Profile, ".agents", "skills", "report"), entry.Links[1].LinkPath);
        Assert.True(File.Exists(Path.Combine(entry.Links[0].LinkPath, "tool.py")));

        // 重复登记幂等。
        Assert.All(f.Manager.Register(source).Links, l => Assert.Equal(SkillLinkState.Linked, l.State));
        Assert.Single(f.Store.List());
    }

    [Fact]
    public void ConflictingRealFolderIsReportedAndLeftAlone()
    {
        using var f = new Fixture();
        var occupied = Directory.CreateDirectory(Path.Combine(f.Profile, ".claude", "skills", "report")).FullName;
        File.WriteAllText(Path.Combine(occupied, "mine.md"), "用户自己的");

        var entry = f.Manager.Register(f.NewSkill("r", "report"));

        Assert.Equal(SkillLinkState.Conflict, entry.Links[0].State);
        Assert.Equal(SkillLinkState.Linked, entry.Links[1].State);
        Assert.Equal("用户自己的", File.ReadAllText(Path.Combine(occupied, "mine.md")));

        f.Manager.Unregister("report");
        Assert.Equal("用户自己的", File.ReadAllText(Path.Combine(occupied, "mine.md")));
    }

    [Fact]
    public void UnregisterRemovesOnlyLinksAndKeepsSource()
    {
        using var f = new Fixture();
        var source = f.NewSkill("r", null);
        var entry = f.Manager.Register(source);
        Assert.Equal("r", entry.Record.Id);

        f.Manager.Unregister("r");

        Assert.Empty(f.Store.List());
        Assert.All(entry.Links, l => Assert.False(Directory.Exists(l.LinkPath)));
        Assert.True(File.Exists(Path.Combine(source, "tool.py")));
        Assert.True(File.Exists(Path.Combine(source, "SKILL.md")));
    }

    [Fact]
    public void MissingSourceIsReportedNotCrashingAndRelinkRestores()
    {
        using var f = new Fixture();
        f.Store.Upsert(new SkillRecord { Id = "gone", Name = "已删", Path = @"C:\definitely\missing\skill" });

        var entry = f.Manager.List().Single();

        Assert.False(entry.SourceExists);
        Assert.Null(entry.Info);
        Assert.All(f.Manager.Link("gone").Links, l => Assert.Equal(SkillLinkState.Missing, l.State));

        var source = f.NewSkill("back", "back");
        var registered = f.Manager.Register(source);
        Junction.Remove(registered.Links[0].LinkPath);
        Assert.Equal(SkillLinkState.Missing, f.Manager.Describe(registered.Record).Links[0].State);
        Assert.Equal(SkillLinkState.Linked, f.Manager.Link("back").Links[0].State);
    }

    [Fact]
    public void RegisterRequiresSkillMdAndRejectsNameClash()
    {
        using var f = new Fixture();
        var empty = Directory.CreateDirectory(Path.Combine(f.Profile, "empty")).FullName;
        Assert.Throws<FileNotFoundException>(() => f.Manager.Register(empty));

        f.Manager.Register(f.NewSkill("one", "same"));
        var ex = Assert.Throws<InvalidOperationException>(() => f.Manager.Register(f.NewSkill("two", "same")));
        Assert.Contains("same", ex.Message, StringComparison.Ordinal);
    }
}
