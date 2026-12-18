import Foundation
import XCTest
@testable import HaiyinCore

final class CollabRoleTests: XCTestCase {
  func testNewRoles() {
    XCTAssertEqual(CollabRole(rawValue: "qa"), .qa)
    XCTAssertEqual(CollabRole(rawValue: "Zhen-Brain")?.rawValue, "zhen-brain")
    XCTAssertEqual(CollabRole(rawValue: "   "), CollabRole.none)
  }

  private var before: String?
  private var dir: URL!
  private var file: URL { dir.appendingPathComponent("members.json") }

  override func setUpWithError() throws {
    before = ProcessInfo.processInfo.environment["HAIYIN_BASE_DIR"]
    dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    setenv("HAIYIN_BASE_DIR", dir.path, 1)
    guard HaiyinPaths.base == dir.standardizedFileURL.path else { throw HaiyinError.invalidArgument("未隔离成员目录") }
  }

  override func tearDownWithError() throws {
    if let before { setenv("HAIYIN_BASE_DIR", before, 1) } else { unsetenv("HAIYIN_BASE_DIR") }
    try FileManager.default.removeItem(at: dir)
  }

  private func checkBackup(_ original: Data) throws {
    let copies = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
      .filter { $0.lastPathComponent.hasPrefix("members.json.bad-") }
    XCTAssertEqual(copies.count, 1)
    XCTAssertEqual(try Data(contentsOf: XCTUnwrap(copies.first)), original)
  }

  func testCustomAndMissingRoles() throws {
    let data = Data("""
    {"members":[
      {"id":"a","name":"甲","tool":"claude","path":"/a","role":"future","updatedAt":"1"},
      {"id":"b","name":"乙","tool":"codex","path":"/b","updatedAt":"2"},
      {"id":"c","name":"丙","tool":"agy","path":"/c","role":null,"updatedAt":"3"}
    ]}
    """.utf8)
    try data.write(to: file)
    XCTAssertEqual(try MemberStore.loadChecked().map(\.role), [CollabRole("future"), .none, .none])
    XCTAssertEqual(try Data(contentsOf: file), data)
  }

  func testSkipBadMemberAndKeepNeighbors() throws {
    let data = Data("""
    {"members":[
      {"id":"a","name":"甲","tool":"claude","path":"/a","role":"brain","updatedAt":"1"},
      {"id":42},
      {"id":"c","name":"丙","tool":"agy","path":"/c","role":"qa","updatedAt":"3"}
    ]}
    """.utf8)
    try data.write(to: file)
    XCTAssertEqual(MemberStore.load().map(\.id), ["a", "c"])
    XCTAssertThrowsError(try MemberStore.loadForTab())
    try MemberStore.update { $0[1].role = .worker }
    XCTAssertEqual(try MemberStore.loadChecked().map(\.role), [.brain, .worker])
    try checkBackup(data)
  }

  func testBrokenFileCannotBeOverwritten() throws {
    let data = Data(#"{"members":[{"id":"broken""#.utf8)
    try data.write(to: file)
    XCTAssertTrue(MemberStore.load().isEmpty)
    try checkBackup(data)
    XCTAssertThrowsError(try MemberStore.loadChecked())
    XCTAssertThrowsError(try MemberStore.bind(sessionId: "demo", tool: .codex, path: "/tmp"))
    XCTAssertThrowsError(try MemberStore.update { _ in XCTFail("损坏时不得进入更新闭包") })
    XCTAssertThrowsError(try MemberStore.save([]))
    XCTAssertEqual(try Data(contentsOf: file), data)
    try checkBackup(data)
    try Data(#"{"members":[]}"#.utf8).write(to: file)
    try MemberStore.save([MemberRecord(id: "a", name: "甲", tool: .codex, path: "/a")])
    XCTAssertEqual(MemberStore.load().map(\.id), ["a"])
  }

  func testAllBadRowsAreNotAnEmptyList() throws {
    let data = Data(#"{"members":[null,{"id":1}]}"#.utf8)
    try data.write(to: file)
    XCTAssertThrowsError(try MemberStore.save([]))
    XCTAssertEqual(try Data(contentsOf: file), data)
    try checkBackup(data)
  }

  func testOldMembersAndNewRolesRoundTrip() throws {
    let old = """
    {"members":[
      {"id":"a","name":"甲","tool":"claude","path":"/a","role":"brain","updatedAt":"2026-12-13"},
      {"id":"b","name":"乙","tool":"codex","path":"/b","role":"worker","updatedAt":"2026-12-13"},
      {"id":"c","name":"丙","tool":"agy","path":"/c","role":"none","updatedAt":"2026-12-13"}
    ]}
    """
    try Data(old.utf8).write(to: file)
    var members = MemberStore.load()
    XCTAssertEqual(members.map(\.role), [.brain, .worker, .none])
    members.append(MemberRecord(id: "d", name: "丁", tool: .codex, path: "/b", role: .qa))
    try MemberStore.save(members)
    XCTAssertEqual(MemberStore.load(), members)
    XCTAssertEqual(try MemberStore.loadChecked().map(\.role), [.brain, .worker, .none, .qa])
    // 彻底走 SQLite 后，旧 members.json 保留为历史快照不再改写
    let legacy = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: [[String: Any]]]
    XCTAssertEqual(legacy?["members"]?.compactMap { $0["role"] as? String }, ["brain", "worker", "none"])
  }
}
