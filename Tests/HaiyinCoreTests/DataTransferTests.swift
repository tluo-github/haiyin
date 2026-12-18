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

  private func seed(_ db: HaiyinDatabase, roles: [RoleRecord], events: [HaiyinEventRecord] = []) throws {
    for role in roles { try db.upsertRole(role) }
    for event in events { try db.appendEvent(event) }
  }

  func testExportThenImportIntoEmptyDatabase() throws {
    let source = try database("source")
    try seed(source, roles: [role("brain", builtin: true), role("worker", builtin: true), role("qa")], events: [
      HaiyinEventRecord(ts: "2026-12-01T10:00:00Z", kind: "dispatch", project: "demo", task: "T149", agent: "worker", text: "开始")
    ])
    let file = directory.appendingPathComponent("backup.json").path
    let exported = try DataTransfer.export(to: file, db: source)
    XCTAssertEqual(exported.roleCount, 3)
    XCTAssertEqual(exported.eventCount, 1)

    let target = try database("target")
    let imported = try DataTransfer.import(from: file, db: target)
    XCTAssertEqual(imported.importedRoleCount, 3)
    XCTAssertEqual(imported.insertedEventCount, 1)
    XCTAssertEqual(Set(target.loadRoles().map(\.id)), ["brain", "worker", "qa"])
    XCTAssertEqual(target.loadEvents().map(\.text), ["开始"])
  }

  func testRolesOnlyExportOmitsEvents() throws {
    let source = try database("source")
    try seed(source, roles: [role("qa")], events: [HaiyinEventRecord(kind: "done", text: "完成")])
    let file = directory.appendingPathComponent("roles.json").path
    let summary = try DataTransfer.export(to: file, rolesOnly: true, db: source)
    XCTAssertEqual(summary.roleCount, 1)
    XCTAssertEqual(summary.eventCount, 0)
    let bundle = try JSONDecoder().decode(HaiyinExportBundle.self, from: Data(contentsOf: URL(fileURLWithPath: file)))
    XCTAssertNil(bundle.events)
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
}
