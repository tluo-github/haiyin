import Foundation
import XCTest
@testable import HaiyinCore

final class SkillSystemTests: XCTestCase {
  private var tmp: URL!
  private var env: [String: String]!

  override func setUpWithError() throws {
    tmp = FileManager.default.temporaryDirectory.appendingPathComponent("desk-t83-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    env = [SkillLinks.homeOverrideEnvKey: tmp.path]
  }

  override func tearDownWithError() throws {
    HaiyinDatabase.resetConnections()
    if let tmp {
      try? FileManager.default.removeItem(at: tmp)
    }
  }

  /// 定位仓库根目录（从当前测试文件向上找 Resources/skills/haiyin-skill）
  private func repoRootURL() -> URL {
    URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent() // HaiyinCoreTests
      .deletingLastPathComponent() // Tests
      .deletingLastPathComponent() // repo root
  }

  // MARK: - 1. 说明文档与卡片解码代码字段 100% 一致（T83 需求 #9）

  func testCardFieldsDocMatchesActualCodingKeysAndExamplesDecode() throws {
    let docURL = repoRootURL().appendingPathComponent("Resources/skills/haiyin-skill/reference/card-fields.md")
    let content = try String(contentsOf: docURL, encoding: .utf8)

    // 按章节拆分：第一张表是顶层卡片字段，第二张表是 params 子字段
    let sections = content.components(separatedBy: "## 二、")
    XCTAssertEqual(sections.count, 2, "card-fields.md 应包含「一、卡片顶层字段一览」与「二、params 参数子字段一览」")

    let topPart = sections[0]
    let restParts = sections[1].components(separatedBy: "## 三、")
    XCTAssertEqual(restParts.count, 2, "card-fields.md 应包含「三、完整卡片样例」")
    let paramPart = restParts[0]
    let examplesPart = restParts[1]

    func extractFieldNames(from markdown: String) -> Set<String> {
      var keys = Set<String>()
      for rawLine in markdown.components(separatedBy: "\n") {
        let line = rawLine.trimmingCharacters(in: .whitespaces)
        guard line.hasPrefix("|") else { continue }
        let cols = line.split(separator: "|", omittingEmptySubsequences: false).map {
          $0.trimmingCharacters(in: .whitespaces)
        }
        guard cols.count >= 3 else { continue }
        let firstCell = cols[1]
        if firstCell.hasPrefix("`"), firstCell.hasSuffix("`"), firstCell.count >= 2 {
          let name = String(firstCell.dropFirst().dropLast())
          if !name.isEmpty { keys.insert(name) }
        }
      }
      return keys
    }

    let docTopKeys = extractFieldNames(from: topPart)
    let codeTopKeys = HaiyinAction.knownJSONKeys
    XCTAssertEqual(
      docTopKeys,
      codeTopKeys,
      "card-fields.md 顶层字段表与 HaiyinAction.CodingKeys 不一致！文档多出：\(docTopKeys.subtracting(codeTopKeys).sorted())，文档缺少：\(codeTopKeys.subtracting(docTopKeys).sorted())"
    )

    let docParamKeys = extractFieldNames(from: paramPart)
    let codeParamKeys = ActionParam.knownJSONKeys
    XCTAssertEqual(
      docParamKeys,
      codeParamKeys,
      "card-fields.md params 字段表与 ActionParam.CodingKeys 不一致！文档多出：\(docParamKeys.subtracting(codeParamKeys).sorted())，文档缺少：\(codeParamKeys.subtracting(docParamKeys).sorted())"
    )

    // 验证样例 JSON 代码块都能被真实 HaiyinAction 解码器解开
    let regex = try NSRegularExpression(pattern: "```json\\n([\\s\\S]*?)\\n```")
    let ns = examplesPart as NSString
    let matches = regex.matches(in: examplesPart, range: NSRange(location: 0, length: ns.length))
    XCTAssertGreaterThanOrEqual(matches.count, 2, "card-fields.md 应至少包含两份完整卡片样例")
    for m in matches {
      let jsonStr = ns.substring(with: m.range(at: 1))
      let card = try JSONDecoder().decode(HaiyinAction.self, from: Data(jsonStr.utf8))
      XCTAssertFalse(card.name.isEmpty)
    }
  }

  // MARK: - 2. 卡片正式引用技能与内置卡片不绑定 AI

  func testCardSkillsOpeningPrefixAndBuiltinCard() throws {
    let json = """
    {
      "name": "银行司库排错",
      "ai": true,
      "skills": ["bank-treasury-troubleshoot", "  extra-helper  ", "bank-treasury-troubleshoot"],
      "contextPrompt": "先看聊天记录里的报错码。"
    }
    """
    let card = try JSONDecoder().decode(HaiyinAction.self, from: Data(json.utf8))
    XCTAssertEqual(card.normalizedSkills, ["bank-treasury-troubleshoot", "extra-helper"])
    let prompt = card.renderPrompt(userPrompt: "查工行超时", files: ["/tmp/群聊.md"])
    XCTAssertTrue(prompt.hasPrefix("请使用以下技能：bank-treasury-troubleshoot、extra-helper。"))
    XCTAssertTrue(prompt.contains("先看聊天记录里的报错码。"))
    XCTAssertTrue(prompt.contains("查工行超时"))
    XCTAssertTrue(prompt.contains("/tmp/群聊.md"))

    // 不填 skills 的纯提示词卡片不加「请使用以下技能」
    let plainCard = HaiyinAction(name: "交给 AI 处理", ai: true, contextPrompt: "请直接帮我处理")
    XCTAssertNil(plainCard.skillOpeningPrefix)
    XCTAssertFalse(plainCard.renderPrompt(userPrompt: "总结要点", files: []).contains("请使用以下技能"))

    // 内置「做一个新技能」卡片不绑定哪家 AI，属于「通用」分组，引用 haiyin-skill
    let builtin = HaiyinAction.builtinCreateSkillCard
    XCTAssertTrue(builtin.isBuiltin)
    XCTAssertEqual(builtin.pack, "通用")
    XCTAssertEqual(builtin.group, "通用")
    XCTAssertNil(builtin.defaultTool)
    XCTAssertEqual(builtin.normalizedSkills, [BundledSkills.haiyinSkillName])
  }

  // MARK: - 3. 自带技能自动软链与 App 换位置自动修正

  func testBundledSkillSyncAndAppRelocationFix() throws {
    let appV1 = tmp.appendingPathComponent("AppV1/海印.app/Contents/Resources/skills/haiyin-skill")
    let appV2 = tmp.appendingPathComponent("AppV2/海印.app/Contents/Resources/skills/haiyin-skill")
    for dir in [appV1, appV2] {
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      try """
      ---
      name: haiyin-skill
      description: 编写海印技能与卡片
      metadata:
        displayName: 海印技能编写
      ---
      # 海印技能编写
      """.write(to: dir.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
    }

    var envV1 = env!
    envV1[BundledSkills.bundledDirOverrideEnvKey] = appV1.deletingLastPathComponent().path
    let first = SkillLinks.syncBundledSkills(env: envV1)
    XCTAssertEqual(first.count, 1)
    XCTAssertEqual(first[0].status, .ok)
    XCTAssertEqual(first[0].displayName, "海印技能编写")
    XCTAssertTrue(first[0].isBundled)
    XCTAssertEqual(
      try FileManager.default.destinationOfSymbolicLink(atPath: first[0].claudePath),
      appV1.standardizedFileURL.path
    )

    // 模拟 App 搬家到 AppV2（且删除旧 AppV1 变成断链），启动同步应自动修正两处软链与登记表
    try FileManager.default.removeItem(at: appV1)
    var envV2 = env!
    envV2[BundledSkills.bundledDirOverrideEnvKey] = appV2.deletingLastPathComponent().path
    let second = SkillLinks.syncBundledSkills(env: envV2)
    XCTAssertEqual(second.count, 1)
    XCTAssertEqual(second[0].status, .ok)
    XCTAssertEqual(second[0].sourcePath, appV2.standardizedFileURL.path)
    XCTAssertEqual(
      try FileManager.default.destinationOfSymbolicLink(atPath: second[0].agentsPath),
      appV2.standardizedFileURL.path
    )
    XCTAssertEqual(
      try FileManager.default.destinationOfSymbolicLink(atPath: second[0].claudePath),
      appV2.standardizedFileURL.path
    )
  }

  // MARK: - 4. 技能重新指定位置（relocate）与多行 YAML description

  func testRelocateBrokenSkillAndMultilineDescription() throws {
    let oldDir = tmp.appendingPathComponent("projects/old-treasury")
    let newDir = tmp.appendingPathComponent("projects/new-treasury")
    try FileManager.default.createDirectory(at: oldDir, withIntermediateDirectories: true)
    try """
    ---
    name: bank-treasury
    description: >
      银行司库排错技能，
      分析微信群聊天记录与报错截图。
    metadata:
      displayName: 银行司库排错
    ---
    # 步骤
    先读聊天记录。
    """.write(to: oldDir.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)

    let linked = try SkillLinks.link(sourcePath: oldDir.path, env: env)
    XCTAssertEqual(linked.status, .ok)
    XCTAssertEqual(linked.displayName, "银行司库排错")
    XCTAssertEqual(linked.descriptionText, "银行司库排错技能， 分析微信群聊天记录与报错截图。")

    // 隔离模式下，登记隔离目录之外的路径（例如真实仓库里的自带技能）不应被误缩成 ~/ 而读回断链
    let bundledSource = repoRootURL().appendingPathComponent("Resources/skills/haiyin-skill").path
    let bundledLinked = try SkillLinks.link(sourcePath: bundledSource, env: env)
    XCTAssertEqual(bundledLinked.status, .ok)
    XCTAssertEqual(SkillLinks.list(env: env).first(where: { $0.name == BundledSkills.haiyinSkillName })?.status, .ok)
    _ = try SkillLinks.unlink(name: BundledSkills.haiyinSkillName, env: env)

    // 移动文件夹模拟「未找到」
    try FileManager.default.moveItem(at: oldDir, to: newDir)
    let brokenList = SkillLinks.list(env: env)
    XCTAssertEqual(brokenList.first?.status, .broken)

    // 重新指定位置
    let fixed = try SkillLinks.relocate(name: "bank-treasury", to: newDir.path, env: env)
    XCTAssertEqual(fixed.status, .ok)
    XCTAssertEqual(fixed.sourcePath, newDir.standardizedFileURL.path)
    XCTAssertEqual(
      try FileManager.default.destinationOfSymbolicLink(atPath: fixed.claudePath),
      newDir.standardizedFileURL.path
    )
  }

  func testOpenCodeSkillLinkLifecycleAndConflictRollback() throws {
    let source = tmp.appendingPathComponent("skills/open-code-skill")
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
    try "---\nname: open-code-skill\ndescription: test\n---\n".write(to: source.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
    let linked = try SkillLinks.link(sourcePath: source.path, env: env)
    XCTAssertTrue(linked.openCodeLinked)
    XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: linked.openCodePath), source.standardizedFileURL.path)
    XCTAssertEqual(linked.status, .ok)

    try FileManager.default.removeItem(atPath: linked.openCodePath)
    XCTAssertEqual(SkillLinks.list(env: env).first?.status, .partial)
    let repaired = try SkillLinks.link(sourcePath: source.path, env: env)
    XCTAssertEqual(repaired.status, .ok)

    let moved = tmp.appendingPathComponent("skills/moved")
    try FileManager.default.moveItem(at: source, to: moved)
    let relocated = try SkillLinks.relocate(name: "open-code-skill", to: moved.path, env: env)
    XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: relocated.openCodePath), moved.standardizedFileURL.path)
    let removed = try SkillLinks.unlink(name: "open-code-skill", env: env)
    XCTAssertTrue(removed.removedOpenCodeLink)
    XCTAssertTrue(FileManager.default.fileExists(atPath: moved.path))

    let conflict = tmp.appendingPathComponent(".config/opencode/skills/conflicted")
    try FileManager.default.createDirectory(at: conflict, withIntermediateDirectories: true)
    XCTAssertThrowsError(try SkillLinks.link(sourcePath: moved.path, name: "conflicted", env: env))
    XCTAssertFalse(FileManager.default.fileExists(atPath: SkillLinks.agentsSkillsDir(env: env) + "/conflicted"))
  }

  // MARK: - 5. guide 全文与 check 校验（全对、错技能引用、未知字段、扩展名带点等）

  func testSkillGuideAndCheck() throws {
    // guide 能读出完整三份文档
    var guideEnv = env!
    guideEnv[BundledSkills.bundledDirOverrideEnvKey] = repoRootURL().appendingPathComponent("Resources/skills").path
    let guide = try BundledSkills.loadGuideText(env: guideEnv)
    XCTAssertTrue(guide.contains("SKILL.md"))
    XCTAssertTrue(guide.contains("reference/skill-md.md"))
    XCTAssertTrue(guide.contains("reference/card-fields.md"))
    XCTAssertTrue(guide.contains("银行司库排错"))

    // 建一个合法技能并登记
    let skillDir = tmp.appendingPathComponent("Documents/bank-treasury-troubleshoot")
    try FileManager.default.createDirectory(at: skillDir, withIntermediateDirectories: true)
    try """
    ---
    name: bank-treasury-troubleshoot
    description: 银行司库系统报错排查，分析微信群聊天记录。
    ---
    # 银行司库排错
    1. 读取聊天记录
    2. 给出结论和回复草稿
    """.write(to: skillDir.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
    _ = try SkillLinks.link(sourcePath: skillDir.path, env: env)

    // 建一张合法卡片引用该技能
    let packDir = URL(fileURLWithPath: CardStore.effectiveCardsDir(env: env)).appendingPathComponent("司库运维")
    try FileManager.default.createDirectory(at: packDir, withIntermediateDirectories: true)
    let goodCard = packDir.appendingPathComponent("10-treasury.json")
    try """
    {
      "name": "银行司库排错",
      "group": "司库运维",
      "color": "teal",
      "skills": ["bank-treasury-troubleshoot"],
      "accept": ["md", "png"],
      "filesOptional": true,
      "ai": true,
      "contextPrompt": "先看报错码"
    }
    """.write(to: goodCard, atomically: true, encoding: .utf8)

    let passReport = SkillChecker.check(env: env)
    XCTAssertTrue(passReport.ok, "预期全部通过，但发现问题：\(passReport.issues)")
    XCTAssertTrue(passReport.summary.contains("全部通过"))
    XCTAssertEqual(passReport.checkedSkills, 1)
    XCTAssertEqual(passReport.checkedCards, 1)

    // 写一张有多种错误的卡片：未知字段 skill、引用不存在的技能、accept 带点号、无效 defaultTool
    let badCard = packDir.appendingPathComponent("20-bad.json")
    try """
    {
      "name": "坏卡片",
      "ai": true,
      "skill": "typo",
      "skills": ["nonexistent-skill"],
      "accept": [".md"],
      "defaultTool": "gpt4"
    }
    """.write(to: badCard, atomically: true, encoding: .utf8)

    let failReport = SkillChecker.check(env: env)
    XCTAssertFalse(failReport.ok)
    let messages = failReport.issues.map(\.message).joined(separator: "\n")
    XCTAssertTrue(messages.contains("skill"))
    XCTAssertTrue(messages.contains("nonexistent-skill"))
    XCTAssertTrue(messages.contains(".md"))
    XCTAssertTrue(messages.contains("gpt4"))
  }

  // MARK: - 6. 收件面板支持卡片和技能、记忆与开场白

  func testInboxSupportsCardsAndSkills() throws {
    let skillDir = tmp.appendingPathComponent("Documents/bank-treasury-troubleshoot")
    try FileManager.default.createDirectory(at: skillDir, withIntermediateDirectories: true)
    try """
    ---
    name: bank-treasury-troubleshoot
    description: 排查司库系统报错
    ---
    # 步骤
    查报错码
    """.write(to: skillDir.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
    let linked = try SkillLinks.link(sourcePath: skillDir.path, env: env)

    let cardsRoot = CardStore.effectiveCardsDir(env: env)
    let packDir = URL(fileURLWithPath: cardsRoot).appendingPathComponent("司库运维")
    try FileManager.default.createDirectory(at: packDir, withIntermediateDirectories: true)
    try """
    {
      "name": "银行司库排错",
      "skills": ["bank-treasury-troubleshoot"],
      "accept": ["md", "png"],
      "cwd": "~",
      "ai": true,
      "contextPrompt": "优先查交易流水号和报错码。"
    }
    """.write(to: packDir.appendingPathComponent("10-treasury.json"), atomically: true, encoding: .utf8)
    try """
    {
      "name": "音频剪辑点",
      "accept": ["wav", "mp3"],
      "ai": true
    }
    """.write(to: packDir.appendingPathComponent("20-audio.json"), atomically: true, encoding: .utf8)

    let materialDir = tmp.appendingPathComponent("inbox-chat")
    try FileManager.default.createDirectory(at: materialDir, withIntermediateDirectories: true)
    let chatMD = materialDir.appendingPathComponent("司库群.md")
    try Data("测试聊天".utf8).write(to: chatMD)

    // 1. 列表过滤：.md 聊天记录应列出「银行司库排错」，不列只接受音频的「音频剪辑点」
    let avail = InboxResolver.availableCards(for: [chatMD.path], cardsDir: cardsRoot, enabledPacks: nil, env: env)
    XCTAssertEqual(avail.map(\.name), ["银行司库排错"])

    // 2. 选中卡片开会话：带上 skills 开场白与 contextPrompt，工作目录用材料目录
    let cardSel = CardStore.inboxSelection(forCardID: avail[0].id)
    let choiceCard = try InboxResolver(
      specified: nil,
      pick: .never,
      picked: cardSel,
      memory: nil,
      skills: [linked],
      cards: avail,
      materialDirectory: materialDir.path
    )
    XCTAssertEqual(choiceCard.skill, cardSel)
    XCTAssertEqual(choiceCard.card?.id, avail[0].id)
    XCTAssertEqual(choiceCard.workspace, materialDir.path)

    let store = InboxStore(base: tmp.path, documents: tmp.path)
    let manifest = try store.receive(
      InboxOptions(["--source", "wechatflow", "--chat", "司库群", "--agent", "claude", "--", chatMD.path]),
      isTemporary: { _ in false }
    )
    let cardPrompt = manifest.prompt(directory: materialDir.path, skill: choiceCard.skill, card: choiceCard.card)
    XCTAssertTrue(cardPrompt.contains("请使用以下技能：bank-treasury-troubleshoot。"))
    XCTAssertTrue(cardPrompt.contains("优先查交易流水号和报错码。"))
    XCTAssertTrue(cardPrompt.contains("司库群"))

    // 3. 群名记忆记住卡片后，--pick new 自动命中记忆
    let memory = InboxMemory(source: "wechatflow", chat: "司库群", skill: cardSel, agent: "claude")
    let remembered = try InboxResolver(
      specified: nil,
      pick: .new,
      picked: nil,
      memory: memory,
      skills: [linked],
      cards: avail,
      materialDirectory: materialDir.path
    )
    XCTAssertFalse(remembered.pending)
    XCTAssertEqual(remembered.skillSource, "memory")
    XCTAssertEqual(remembered.card?.id, avail[0].id)

    // 4. --skill <名字> 照旧认技能名
    let bySkill = try InboxResolver(
      specified: "bank-treasury-troubleshoot",
      pick: .never,
      picked: nil,
      memory: nil,
      skills: [linked],
      cards: avail,
      materialDirectory: materialDir.path
    )
    XCTAssertEqual(bySkill.skill, "bank-treasury-troubleshoot")
    XCTAssertNil(bySkill.card)
    let skillPrompt = manifest.prompt(directory: materialDir.path, skill: bySkill.skill, card: bySkill.card)
    XCTAssertTrue(skillPrompt.contains("请使用 bank-treasury-troubleshoot 技能处理这些材料"))
  }

  // MARK: - 7. SQLite skills 表持久化与旧 skills.json 首次一次性迁移（T154）

  func testSQLitePersistenceAndOneTimeLegacyJSONMigration() throws {
    // 1. 准备旧 ~/Documents/海印/config/skills.json（位于隔离目录内）
    let legacySkillDir = tmp.appendingPathComponent("Code/legacy-skill")
    try FileManager.default.createDirectory(at: legacySkillDir, withIntermediateDirectories: true)
    try "---\nname: legacy-skill\ndescription: 旧技能\n---\n"
      .write(to: legacySkillDir.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)

    let legacyPath = SkillLinks.registryFilePath(env: env)
    let legacyJSON = """
    {
      "version": 1,
      "skills": [
        {
          "name": "legacy-skill",
          "sourcePath": "~/Code/legacy-skill",
          "installedAt": "2026-12-01T08:00:00+08:00"
        }
      ]
    }
    """
    try HaiyinPaths.atomicWrite(Data(legacyJSON.utf8), to: legacyPath)

    // 2. 首次读取自动迁移至隔离 SQLite skills 表，原文件保持不动
    let migratedList = SkillLinks.list(env: env)
    XCTAssertEqual(migratedList.map(\.name), ["legacy-skill"])
    XCTAssertEqual(migratedList[0].sourcePath, legacySkillDir.standardizedFileURL.path)
    XCTAssertEqual(migratedList[0].installedAt, "2026-12-01T08:00:00+08:00")
    XCTAssertTrue(FileManager.default.fileExists(atPath: legacyPath), "迁移后旧 skills.json 应保留不删")

    let db = try HaiyinDatabase.open(path: SkillLinks.databasePath(env: env))
    XCTAssertEqual(db.schemaVersionValue(), HaiyinDatabase.currentSchemaVersion)
    XCTAssertTrue(db.isSkillsMigrated())
    XCTAssertEqual(db.skillCount(), 1)
    XCTAssertEqual(db.loadSkills().first?.sourcePath, "~/Code/legacy-skill")

    // 3. 新增技能写入 SQLite（不写旧 JSON），并测试重新连接后持久存在
    let newSkillDir = tmp.appendingPathComponent("Code/new-skill")
    try FileManager.default.createDirectory(at: newSkillDir, withIntermediateDirectories: true)
    try "---\nname: new-skill\ndescription: 新技能\n---\n"
      .write(to: newSkillDir.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
    let linked = try SkillLinks.link(sourcePath: newSkillDir.path, env: env)
    XCTAssertEqual(linked.status, .ok)
    XCTAssertEqual(db.skillCount(), 2)
    XCTAssertEqual(db.loadSkills().map(\.name), ["legacy-skill", "new-skill"])

    // 关闭缓存重开 SQLite，确认持久落盘
    HaiyinDatabase.resetConnections()
    let reopened = try HaiyinDatabase.open(path: SkillLinks.databasePath(env: env))
    XCTAssertEqual(reopened.loadSkills().map(\.sourcePath), ["~/Code/legacy-skill", "~/Code/new-skill"])

    // 4. 卸载所有技能后，即使旧 skills.json 仍存在，也不会再次迁移复活（只迁一次）
    _ = try SkillLinks.unlink(name: "legacy-skill", env: env)
    _ = try SkillLinks.unlink(name: "new-skill", env: env)
    XCTAssertEqual(reopened.skillCount(), 0)
    XCTAssertTrue(SkillLinks.list(env: env).isEmpty, "只迁一次，不应从旧 skills.json 复活已卸载技能")
  }
}
