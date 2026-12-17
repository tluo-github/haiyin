import HaiyinCore
import XCTest

final class StepChecklistTests: XCTestCase {
  private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  private var home: String { root.path }
  private var base: String { home + "/.haiyin" }

  override func tearDownWithError() throws {
    if FileManager.default.fileExists(atPath: home) { try FileManager.default.removeItem(at: root) }
  }

  private func write(_ text: String, _ path: String) throws {
    try HaiyinPaths.atomicWrite(Data(text.utf8), to: path)
  }

  func testClaudeSharedFilesAndBackup() throws {
    let settings = home + "/.claude/settings.json"
    let rules = home + "/.claude/CLAUDE.md"
    let original = #"{"env":{"OTHER":"keep"},"hooks":{}}"#
    try write(original, settings)
    try write("我的规则\n", rules)
    for dir in [base + "/accounts/claude/test", home + "/.config/clix/claude/test"] {
      try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
      for file in [settings, rules] {
        try FileManager.default.createSymbolicLink(atPath: dir + "/" + (file as NSString).lastPathComponent, withDestinationPath: file)
      }
    }
    let checklist = StepChecklist(tool: .claude, home: home, base: base)
    let binary = home + "/claude"
    try write("旧版", binary)
    XCTAssertThrowsError(try checklist.setEnabled(true, claudeBinary: binary))
    XCTAssertFalse(FileManager.default.fileExists(atPath: settings + HookInstaller.backupSuffix))
    try write("\0" + StepChecklist.flag, binary)
    XCTAssertEqual(try checklist.setEnabled(true, claudeBinary: binary), 2)
    XCTAssertTrue(checklist.enabled)
    XCTAssertEqual(try checklist.setEnabled(true, claudeBinary: binary), 0)
    XCTAssertTrue(try String(contentsOfFile: rules, encoding: .utf8).contains("TaskUpdate"))
    XCTAssertFalse(try String(contentsOfFile: settings, encoding: .utf8).contains("CLAUDE_CODE_ENABLE_TASKS"))
    XCTAssertEqual(try checklist.setEnabled(false), 2)
    XCTAssertFalse(checklist.enabled)
    XCTAssertEqual(try String(contentsOfFile: rules, encoding: .utf8), "我的规则\n")
    let json = try String(contentsOfFile: settings, encoding: .utf8)
    XCTAssertTrue(json.contains("OTHER") && json.contains("hooks") && !json.contains(StepChecklist.flag))
    XCTAssertEqual(try String(contentsOfFile: settings + HookInstaller.backupSuffix, encoding: .utf8), original)
    XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: base + "/accounts/claude/test/CLAUDE.md"), rules)
  }

  func testCodexLegacyAndMarkedBlock() throws {
    let file = home + "/.codex/AGENTS.md"
    let prefix = "# 语言\n中文\n\n"
    let suffix = "\n# 本机\n保留\n"
    let legacy = "# 步骤清单\n\n多步骤的活（3 步及以上）开工前先用 update_plan 列出步骤（标题用中文），做的过程中随时更新每步状态。海印会把它显示成进度条。\n"
    try write(prefix + legacy + suffix, file)
    let checklist = StepChecklist(tool: .codex, home: home, base: base)
    XCTAssertTrue(checklist.enabled)
    XCTAssertEqual(try checklist.setEnabled(true), 0)
    try checklist.setEnabled(false)
    XCTAssertEqual(try String(contentsOfFile: file, encoding: .utf8), prefix + suffix)
    try checklist.setEnabled(true)
    XCTAssertTrue(try String(contentsOfFile: file, encoding: .utf8).contains("<!-- haiyin:steps -->\n" + legacy + "<!-- /haiyin:steps -->"))
    try checklist.setEnabled(false)
    XCTAssertEqual(try String(contentsOfFile: file, encoding: .utf8), prefix + suffix)
  }

  func testClaudeLegacyWithSharedSettingsAndSeparateRules() throws {
    let settings = home + "/.claude/settings.json"
    let file = home + "/.claude/CLAUDE.md"
    let account = base + "/accounts/claude/second"
    let binary = home + "/claude"
    try write(StepChecklist.flag, binary)
    try write(#"{"env":{"CLAUDE_CODE_ENABLE_TODO_TOOLS":"1"}}"#, settings)
    try write("# 步骤清单\n\n多步骤的活（3 步及以上）开工前先用 TaskCreate 列出步骤，做的过程中用 TaskUpdate 更新状态。\n", file)
    try write("# 步骤清单\n我的笔记\n", account + "/CLAUDE.md")
    try FileManager.default.createSymbolicLink(atPath: account + "/settings.json", withDestinationPath: settings)
    let checklist = StepChecklist(tool: .claude, home: home, base: base)
    XCTAssertFalse(checklist.enabled)
    XCTAssertEqual(try checklist.setEnabled(true, claudeBinary: binary), 1)
    XCTAssertTrue(checklist.enabled)
    XCTAssertEqual(try checklist.setEnabled(false), 3)
    XCTAssertEqual(try String(contentsOfFile: file, encoding: .utf8), "")
    XCTAssertEqual(try String(contentsOfFile: account + "/CLAUDE.md", encoding: .utf8), "# 步骤清单\n我的笔记\n")
  }

  func testTrustRequiresHashInEveryManagedSection() throws {
    let file = home + "/.codex/hooks.json"
    let config = home + "/.codex/config.toml"
    try write(##"{"hooks":{"Stop":[{"hooks":[{"command":"other"},{"command":"# haiyin-hook"},{"command":"# haiyin-hook"}]}]}}"##, file)
    let path = HookInstaller.resolveTargetRealPath(file)
    let partial = """
    [hooks.state."\(path):stop:0:1"]
    trusted_hash = "sha256:one"
    [hooks.state."\(path):stop:0:2"]
    # trusted_hash = "sha256:comment"
    trusted_hash = ""
    [other]
    trusted_hash = "sha256:wrong"
    """
    try write(partial, config)
    XCTAssertTrue(HookInstaller.codexNeedsTrustConfirmation(hooksFilePath: file))
    let full = partial.replacingOccurrences(of: " = \"\"", with: " = \"sha256:two\"")
    try write(full, config)
    XCTAssertFalse(HookInstaller.codexNeedsTrustConfirmation(hooksFilePath: file))
    XCTAssertEqual(try String(contentsOfFile: config, encoding: .utf8), full)
  }
}
