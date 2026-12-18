import Foundation
import Darwin
import HaiyinCore
import XCTest

final class DataTransferTests: XCTestCase {
  private var directory: URL!
  private var originalBaseDirectory: String?

  override func setUpWithError() throws {
    directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("haiyin-data-transfer-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    originalBaseDirectory = getenv("HAIYIN_BASE_DIR").map { String(cString: $0) }
    setenv("HAIYIN_BASE_DIR", directory.appendingPathComponent(".haiyin", isDirectory: true).path, 1)
  }

  override func tearDownWithError() throws {
    HaiyinDatabase.resetConnections()
    if let originalBaseDirectory {
      setenv("HAIYIN_BASE_DIR", originalBaseDirectory, 1)
    } else {
      unsetenv("HAIYIN_BASE_DIR")
    }
    if let directory { try? FileManager.default.removeItem(at: directory) }
  }

  private func database(_ name: String) throws -> HaiyinDatabase {
    try HaiyinDatabase.open(path: directory.appendingPathComponent("\(name).sqlite").path)
  }

  private func role(_ id: String, builtin: Bool = false) -> RoleRecord {
    RoleRecord(id: id, name: "角色 \(id)", summary: "简介 \(id)", isBuiltin: builtin)
  }

  private func skill(_ name: String, path: String? = nil, installedAt: String = "2026-12-01T10:00:00Z") -> SkillLinks.RegistryEntry {
    SkillLinks.RegistryEntry(name: name, sourcePath: path ?? "~/Code/\(name)", installedAt: installedAt)
  }

  private func ask(_ id: String, question: String? = nil) -> HaiyinAsk {
    HaiyinAsk(id: id, project: "demo", task: "T155", asker: "大脑",
              createdAt: "2026-12-18T10:00:00Z", question: question ?? "问题 \(id)",
              options: ["甲", "乙"], images: [], multi: false)
  }

  private func seed(
    _ db: HaiyinDatabase,
    roles: [RoleRecord],
    events: [HaiyinEventRecord] = [],
    skills: [SkillLinks.RegistryEntry] = []
  ) throws {
    for role in roles { try db.upsertRole(role) }
    for event in events { try db.appendEvent(event) }
    for entry in skills { try db.upsertSkill(entry) }
  }

  func testExportThenImportIntoEmptyDatabase() throws {
    let source = try database("source")
    try seed(source, roles: [role("brain", builtin: true), role("worker", builtin: true), role("qa")], events: [
      HaiyinEventRecord(ts: "2026-12-01T10:00:00Z", kind: "dispatch", project: "demo", task: "T149", agent: "worker", text: "开始")
    ], skills: [
      skill("haiyin-skill", path: "~/Code/haiyin/Resources/skills/haiyin-skill"),
      skill("deployment", path: "~/Code/deployment"),
    ])
    let file = directory.appendingPathComponent("backup.json").path
    let exported = try DataTransfer.export(to: file, db: source)
    XCTAssertEqual(exported.roleCount, 3)
    XCTAssertEqual(exported.eventCount, 1)
    XCTAssertEqual(exported.skillCount, 2)

    let target = try database("target")
    let imported = try DataTransfer.import(from: file, db: target)
    XCTAssertEqual(imported.importedRoleCount, 3)
    XCTAssertEqual(imported.insertedEventCount, 1)
    XCTAssertEqual(imported.skillCount, 2)
    XCTAssertEqual(Set(target.loadRoles().map(\.id)), ["brain", "worker", "qa"])
    XCTAssertEqual(target.loadEvents().map(\.text), ["开始"])
    XCTAssertEqual(target.loadSkills().map(\.name), ["deployment", "haiyin-skill"])
    XCTAssertEqual(target.loadSkills().first(where: { $0.name == "deployment" })?.sourcePath, "~/Code/deployment")
  }

  func testChatAndLongBodyExportImportWithoutMarkdownCache() throws {
    let source = try database("chat-source")
    let meta = ChatMeta(room: "长文群", kind: .group, topic: "迁移", creator: "user", members: ["user"])
    let body = String(repeating: "完整正文内容\n", count: 60)
    let message = ChatMessage(seq: 1, from: "user", text: "完整正文内容…", file: "groups/长文群/1.md")
    try source.upsertChatRoom(meta)
    try source.insertChatMessage(room: meta.room, kind: meta.kind, message: message, bodyText: body)
    let file = directory.appendingPathComponent("chat-bundle.json").path
    let exported = try DataTransfer.export(to: file, db: source)
    XCTAssertEqual(exported.chatRoomCount, 1)
    XCTAssertEqual(exported.chatMessageCount, 1)

    // fullText 走当前 shared 数据库；导入目标目录没有任何 .md 缓存文件。
    HaiyinDatabase.resetConnections()
    let targetBase = directory.appendingPathComponent("target-base").path
    setenv("HAIYIN_BASE_DIR", targetBase, 1)
    let target = try HaiyinDatabase.shared()
    let imported = try DataTransfer.import(from: file, db: target)
    XCTAssertEqual(imported.chatRoomCount, 1)
    XCTAssertEqual(imported.chatMessageCount, 1)
    XCTAssertFalse(FileManager.default.fileExists(atPath: targetBase + "/groups/长文群/1.md"))
    XCTAssertEqual(ChatStore.fullText(of: message), body)
    XCTAssertEqual(try DataTransfer.import(from: file, db: target).chatMessageCount, 1)
    XCTAssertEqual(target.loadAllStoredChatMessages().count, 1, "重复导入不应产生重复消息")
  }

  func testAsksExportImportMergeAndReplace() throws {
    let source = try database("ask-source")
    try source.upsertAsk(ask("Q1"))
    try source.upsertAsk(ask("Q2"))
    let file = directory.appendingPathComponent("asks.json").path
    let exported = try DataTransfer.export(to: file, db: source)
    XCTAssertEqual(exported.askCount, 2)

    let bundle = try JSONDecoder().decode(HaiyinExportBundle.self, from: Data(contentsOf: URL(fileURLWithPath: file)))
    XCTAssertEqual(bundle.asks?.count, 2)

    let target = try database("ask-target")
    try target.upsertAsk(ask("Qlocal"))
    XCTAssertEqual(try DataTransfer.import(from: file, db: target).askCount, 2)
    XCTAssertEqual(Set(target.loadAsks().map(\.id)), ["Q1", "Q2", "Qlocal"])

    XCTAssertEqual(try DataTransfer.import(from: file, replaceRoles: true, db: target).askCount, 2)
    XCTAssertEqual(Set(target.loadAsks().map(\.id)), ["Q1", "Q2"])
  }

  func testRolesOnlyExportOmitsEvents() throws {
    let source = try database("source")
    try seed(source, roles: [role("qa")], events: [HaiyinEventRecord(kind: "done", text: "完成")])
    try source.upsertAsk(ask("Q1"))
    let file = directory.appendingPathComponent("roles.json").path
    let summary = try DataTransfer.export(to: file, rolesOnly: true, db: source)
    XCTAssertEqual(summary.roleCount, 1)
    XCTAssertEqual(summary.eventCount, 0)
    let bundle = try JSONDecoder().decode(HaiyinExportBundle.self, from: Data(contentsOf: URL(fileURLWithPath: file)))
    XCTAssertNil(bundle.events)
    XCTAssertNil(bundle.asks)
    XCTAssertNil(bundle.chatRooms)
    XCTAssertNil(bundle.chatMessages)
  }

  func testMergeImportKeepsLocalRolesAndUpdatesMatchingID() throws {
    let source = try database("source")
    try seed(source, roles: [RoleRecord(id: "shared", name: "新名称"), role("incoming")])
    let file = directory.appendingPathComponent("merge.json").path
    try DataTransfer.export(to: file, rolesOnly: true, db: source)

    let target = try database("target")
    try seed(target, roles: [role("shared"), role("local")])
    let summary = try DataTransfer.import(from: file, db: target)
    XCTAssertEqual(summary.importedRoleCount, 2)
    XCTAssertEqual(Set(target.loadRoles().map(\.id)), ["shared", "incoming", "local"])
    XCTAssertEqual(target.loadRole(id: "shared")?.name, "新名称")
  }

  func testReplaceRemovesOnlyNonBuiltinRoles() throws {
    let source = try database("source")
    try seed(source, roles: [role("brain"), role("worker"), role("incoming")])
    let file = directory.appendingPathComponent("replace.json").path
    try DataTransfer.export(to: file, rolesOnly: true, db: source)

    let target = try database("target")
    try seed(target, roles: [role("brain", builtin: true), role("worker", builtin: true), role("old")])
    _ = try DataTransfer.import(from: file, replaceRoles: true, db: target)
    XCTAssertEqual(Set(target.loadRoles().map(\.id)), ["brain", "worker", "incoming"])
    XCTAssertTrue(target.loadRole(id: "brain")?.isBuiltin == true)
    XCTAssertTrue(target.loadRole(id: "worker")?.isBuiltin == true)
  }

  func testEventImportIsIdempotent() throws {
    let source = try database("source")
    try seed(source, roles: [role("qa")], events: [
      HaiyinEventRecord(ts: "2026-12-02T10:00:00Z", kind: "done", project: "demo", task: "T149", agent: "qa", text: "完成")
    ])
    let file = directory.appendingPathComponent("events.json").path
    try DataTransfer.export(to: file, db: source)

    let target = try database("target")
    XCTAssertEqual(try DataTransfer.import(from: file, db: target).insertedEventCount, 1)
    XCTAssertEqual(try DataTransfer.import(from: file, db: target).insertedEventCount, 0)
    XCTAssertEqual(target.loadEvents().count, 1)
  }

  func testInvalidAndFutureVersionAreRejected() throws {
    let target = try database("target")
    let badJSON = directory.appendingPathComponent("bad.json")
    try Data("{oops".utf8).write(to: badJSON)
    XCTAssertThrowsError(try DataTransfer.import(from: badJSON.path, db: target))

    let future = directory.appendingPathComponent("future.json")
    let bundle = HaiyinExportBundle(version: 99, exportedAt: "2026-12-18T00:00:00Z", roles: [], events: nil)
    try JSONEncoder().encode(bundle).write(to: future)
    XCTAssertThrowsError(try DataTransfer.import(from: future.path, db: target)) { error in
      XCTAssertTrue(error.localizedDescription.contains("不支持的导出包版本"))
    }
  }

  func testSkillsMergeAndReplaceImport() throws {
    let source = try database("source-skills")
    try seed(source, roles: [role("qa")], skills: [
      skill("shared-skill", path: "~/Code/new-shared", installedAt: "2026-12-18T10:00:00Z"),
      skill("incoming-skill", path: "~/Code/incoming"),
    ])
    let file = directory.appendingPathComponent("skills-bundle.json").path
    let exported = try DataTransfer.export(to: file, db: source)
    XCTAssertEqual(exported.skillCount, 2)

    // 合并模式：保留本机独有技能，更新同名技能
    let mergeTarget = try database("merge-target")
    try seed(mergeTarget, roles: [], skills: [
      skill("shared-skill", path: "~/Code/old-shared", installedAt: "2026-11-01T00:00:00Z"),
      skill("local-only", path: "~/Code/local-only"),
    ])
    let mergeSummary = try DataTransfer.import(from: file, replaceRoles: false, db: mergeTarget)
    XCTAssertEqual(mergeSummary.skillCount, 2)
    XCTAssertEqual(Set(mergeTarget.loadSkills().map(\.name)), ["shared-skill", "incoming-skill", "local-only"])
    XCTAssertEqual(mergeTarget.loadSkills().first(where: { $0.name == "shared-skill" })?.sourcePath, "~/Code/new-shared")

    // 覆盖模式：清除导入包中没有的本机技能
    let replaceTarget = try database("replace-target")
    try seed(replaceTarget, roles: [], skills: [
      skill("shared-skill", path: "~/Code/old-shared"),
      skill("local-only", path: "~/Code/local-only"),
    ])
    let replaceSummary = try DataTransfer.import(from: file, replaceRoles: true, db: replaceTarget)
    XCTAssertEqual(replaceSummary.skillCount, 2)
    XCTAssertEqual(Set(replaceTarget.loadSkills().map(\.name)), ["shared-skill", "incoming-skill"])
    XCTAssertEqual(replaceTarget.loadSkills().first(where: { $0.name == "shared-skill" })?.sourcePath, "~/Code/new-shared")
  }

  func testLegacyV1BundleWithoutSkillsImportsCleanlyAndPreservesLocalSkills() throws {
    let legacyJSON = """
    {
      "version": 1,
      "exportedAt": "2026-12-10T00:00:00Z",
      "roles": [
        {
          "id": "qa",
          "name": "验收员",
          "summary": "独立验收",
          "color": "cyan",
          "isBrain": false,
          "ruleFiles": ["QA.md"],
          "prompt": "",
          "tools": ["claude"],
          "codexYolo": true,
          "enabled": true,
          "isBuiltin": false,
          "sortOrder": 10,
          "updatedAt": "2026-12-10T00:00:00Z"
        }
      ],
      "events": null
    }
    """
    let file = directory.appendingPathComponent("legacy-v1.json").path
    try Data(legacyJSON.utf8).write(to: URL(fileURLWithPath: file))

    let target = try database("legacy-target")
    try seed(target, roles: [], skills: [skill("local-keep", path: "~/Code/local-keep")])
    let summary = try DataTransfer.import(from: file, replaceRoles: true, db: target)
    XCTAssertEqual(summary.importedRoleCount, 1)
    XCTAssertEqual(summary.insertedEventCount, 0)
    XCTAssertEqual(summary.skillCount, 0)
    XCTAssertEqual(target.loadSkills().map(\.name), ["local-keep"], "旧 v1 包不含 skills 字段时不应清空本机已有技能")
  }
}
