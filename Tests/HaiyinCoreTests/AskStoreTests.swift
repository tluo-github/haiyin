import Foundation
import XCTest
@testable import HaiyinCore

final class AskStoreTests: XCTestCase {
  private var root: URL!
  private var saved: [String: String] = [:]

  override func setUpWithError() throws {
    root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    for key in ["HAIYIN_BASE_DIR", "HAIYIN_DOCS_DIR"] {
      saved[key] = ProcessInfo.processInfo.environment[key]
      setenv(key, root.appendingPathComponent(key).path, 1)
    }
    try XCTSkipUnless(HaiyinPaths.documentsDir.contains(root.lastPathComponent))
  }

  override func tearDownWithError() throws {
    for key in ["HAIYIN_BASE_DIR", "HAIYIN_DOCS_DIR"] {
      if let value = saved[key] { setenv(key, value, 1) } else { unsetenv(key) }
    }
    try FileManager.default.removeItem(at: root)
  }

  func testAnswerAndWatch() throws {
    let image = root.appendingPathComponent("图 1.png")
    try Data().write(to: image)
    let ask = try AskStore.create(project: "demo", task: "T1", asker: "大脑", question: "怎么选？",
                                  options: ["甲", "乙"], images: [image.path], multi: true)
    XCTAssertEqual(try AskStore.show(ask.id), ask)
    XCTAssertEqual(ask.path, HaiyinPaths.projectsDir + "/demo/asks/" + ask.id + ".json")
    let inbox = try ChatInbox(memberID: "brain", memberNames: ["大脑"])
    let other = try ChatInbox(memberID: "other", memberNames: ["旁人"])
    let log = ChatStore.jsonlPath(room: ChatStore.globalRoomName, kind: .group)
    let before = try Data(contentsOf: URL(fileURLWithPath: log))
    XCTAssertThrowsError(try AskStore.resolve(ask.id, text: "  "))
    let result = try AskStore.resolve(ask.id, text: "甲、乙\n明天发")
    XCTAssertEqual(result.status, .answered)
    XCTAssertEqual(try AskStore.show(ask.id).answer, "甲、乙\n明天发")
    XCTAssertThrowsError(try AskStore.resolve(ask.id, text: "改答"))
    XCTAssertTrue(try Data(contentsOf: URL(fileURLWithPath: log)).starts(with: before))
    let messages = ChatStore.readMessages(room: ChatStore.globalRoomName, kind: .group)
    XCTAssertEqual(messages.map(\.from), ["大脑", "站长"])
    XCTAssertEqual(messages.map(\.project), ["demo", "demo"])
    XCTAssertEqual(messages.first?.ask?.id, ask.id)
    var lines: [String] = []
    try inbox.poll { item in
      let ref = try XCTUnwrap(item.message.ask)
      XCTAssertTrue(ref.isAnswer)
      lines.append(ref.watchLine(body: ChatStore.fullText(of: item.message)))
    }
    XCTAssertEqual(lines, ["拍板已答 \(ask.id) demo：甲、乙 明天发 → \(HaiyinPaths.pretty(ask.path))"])
    try inbox.poll { _ in XCTFail("重复通知") }
    try other.poll { _ in XCTFail("错发给旁人") }
  }

  func testAcrossProjectsAndClose() throws {
    XCTAssertThrowsError(try AskStore.create(project: "../dm", asker: "脑", question: "问题"))
    let first = try AskStore.create(project: "甲", asker: "脑", question: "问题一")
    let second = try AskStore.create(project: "乙", asker: "脑", question: "问题二")
    XCTAssertEqual(AskStore.list().count, 2)
    XCTAssertEqual(AskStore.list(project: "乙"), [second])
    let closed = try AskStore.resolve(first.id, text: "口头确定", closeOnly: true)
    XCTAssertEqual(closed.status, .closed)
    XCTAssertEqual(closed.answer, "口头确定")
    XCTAssertEqual(AskStore.list().filter { $0.status == .open }, [second])
    XCTAssertEqual(ChatStore.readMessages(room: ChatStore.globalRoomName, kind: .group).filter { $0.project == "甲" }.count, 1)
    XCTAssertEqual(ChatStore.readMessages(room: ChatStore.globalRoomName, kind: .group).filter { $0.project == "乙" }.count, 1)
    XCTAssertThrowsError(try AskStore.resolve(first.id, text: "再答"))
  }

  func testConcurrentAnswers() throws {
    let ask = try AskStore.create(project: "demo", asker: "脑", question: "选哪个")
    DispatchQueue.concurrentPerform(iterations: 2) { index in
      _ = try? AskStore.resolve(ask.id, text: String(index))
    }
    XCTAssertEqual(ChatStore.readMessages(room: ChatStore.globalRoomName, kind: .group).filter { $0.from == "站长" }.count, 1)
  }

  func testSQLitePersistenceAndLegacyJSONMigration() throws {
    let legacy = HaiyinAsk(id: "Qlegacy", project: "demo", task: "T1", asker: "大脑",
                           createdAt: "2026-12-01T10:00:00Z", question: "旧问题？",
                           options: ["甲", "乙"], images: ["/tmp/a.png"], multi: true)
    let legacyDir = URL(fileURLWithPath: HaiyinPaths.projectsDir).appendingPathComponent("demo/asks")
    try FileManager.default.createDirectory(at: legacyDir, withIntermediateDirectories: true)
    try JSONEncoder().encode(legacy).write(to: legacyDir.appendingPathComponent("Qlegacy.json"))

    XCTAssertEqual(AskStore.list(project: "demo"), [legacy])
    let db = try HaiyinDatabase.shared()
    XCTAssertTrue(db.isAsksMigrated())
    XCTAssertEqual(db.askCount(), 1)

    let current = try AskStore.create(project: "demo", asker: "站长", question: "新问题")
    HaiyinDatabase.resetConnections()
    XCTAssertEqual(try HaiyinDatabase.shared().loadAsk(id: current.id), current)
    XCTAssertEqual(AskStore.list(project: "demo").count, 2)
  }
}
