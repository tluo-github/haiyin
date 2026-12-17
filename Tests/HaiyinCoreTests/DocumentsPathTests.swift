import XCTest
@testable import HaiyinCore

/// 文稿目录与路径规范测试
final class DocumentsPathTests: XCTestCase {
  func testDocumentsDirUsesChineseName() {
    XCTAssertEqual(HaiyinPaths.documentsDir, HaiyinPaths.home + "/Documents/海印")
    XCTAssertFalse(HaiyinPaths.documentsDir.contains(" "), "中文文件夹名不带空格")
    XCTAssertEqual(HaiyinPaths.chatsExportDir, HaiyinPaths.home + "/Documents/海印/chats-export")
  }

  func testDefaultWorktreesDir() throws {
    if let v = ProcessInfo.processInfo.environment["HAIYIN_WORKTREES_ROOT"], !v.isEmpty {
      throw XCTSkip("设了 HAIYIN_WORKTREES_ROOT，跳过默认路径检查")
    }
    XCTAssertEqual(HaiyinPaths.worktreesDir, HaiyinPaths.home + "/Documents/海印/worktrees")
    XCTAssertEqual(HaiyinPaths.worktreeRoots, [HaiyinPaths.worktreesDir])
  }

  func testInferProjectNameFromWorktreesRoot() {
    let wt = HaiyinPaths.worktreesDir + "/某项目/T99-codex"
    XCTAssertEqual(MemberStore.inferProjectName(path: wt), "某项目")
  }

  func testAssistantDirReservedAndNotTreatedAsProject() throws {
    let before = ProcessInfo.processInfo.environment["HAIYIN_DOCS_DIR"]
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("haiyin-assistant-\(UUID().uuidString)")
    defer {
      if let before { setenv("HAIYIN_DOCS_DIR", before, 1) } else { unsetenv("HAIYIN_DOCS_DIR") }
      try? FileManager.default.removeItem(at: tmp)
    }
    setenv("HAIYIN_DOCS_DIR", tmp.path, 1)

    let root = tmp.standardizedFileURL.path
    XCTAssertEqual(HaiyinPaths.configDir, root + "/config")
    XCTAssertEqual(HaiyinPaths.rulesDir, root + "/config/rules")
    XCTAssertEqual(HaiyinPaths.cardsDir, root + "/config/cards")
    XCTAssertEqual(HaiyinPaths.skillRegistryFile, root + "/config/skills.json")
    XCTAssertEqual(HaiyinPaths.presetsFile, root + "/config/presets.json")
    XCTAssertEqual(HaiyinPaths.projectsDir, root + "/projects")
    XCTAssertEqual(HaiyinPaths.projectDir("haiyin"), root + "/projects/haiyin")
    XCTAssertEqual(HaiyinPaths.shotsDir(project: "haiyin", task: "T81"), root + "/projects/haiyin/shots/T81")
    XCTAssertEqual(HaiyinPaths.releasesFile(project: "haiyin"), root + "/projects/haiyin/releases.md")
    XCTAssertEqual(HaiyinPaths.ruleFile("BRAIN.md"), root + "/config/rules/BRAIN.md")

    for reserved in ["config", "projects", "groups", "worktrees", "dm", "shots", "misc", "global", "海印助手"] {
      XCTAssertFalse(HaiyinPaths.isUsableProjectName(reserved), "\(reserved) 是保留名，不能当项目名")
    }
    XCTAssertEqual(MemberStore.inferProjectName(path: HaiyinPaths.configDir), "", "config 目录不推断成项目名")
    XCTAssertEqual(MemberStore.inferProjectName(path: HaiyinPaths.rulesDir), "", "rules 目录不推断成项目名")
    XCTAssertEqual(MemberStore.inferProjectName(path: HaiyinPaths.projectsDir), "", "projects 根目录不推断成项目名")
    XCTAssertEqual(MemberStore.inferProjectName(path: HaiyinPaths.projectDir("haiyin") + "/shots/T81"), "haiyin")
  }

  func testRuleTemplatesEnsureDefaultsDoesNotCreateCommon() throws {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("haiyin-rules-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tmp) }
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)

    let created = RuleTemplates.ensureDefaults(in: tmp.path)
    XCTAssertTrue(created.isEmpty, "不再自动补建 COMMON.md 或 ASSISTANT.md")
    XCTAssertFalse(FileManager.default.fileExists(atPath: tmp.path + "/COMMON.md"))
    XCTAssertFalse(FileManager.default.fileExists(atPath: tmp.path + "/ASSISTANT.md"))

    // 用户已有的角色守则文件一字不改
    let customBrain = "# 自定义大脑守则\n保留不动\n"
    try customBrain.write(toFile: tmp.path + "/BRAIN.md", atomically: true, encoding: .utf8)

    let second = RuleTemplates.ensureDefaults(in: tmp.path)
    XCTAssertTrue(second.isEmpty, "再次检查也不补建任何文件")
    XCTAssertFalse(FileManager.default.fileExists(atPath: tmp.path + "/COMMON.md"))
    XCTAssertEqual(try String(contentsOfFile: tmp.path + "/BRAIN.md", encoding: .utf8), customBrain)
  }
}
