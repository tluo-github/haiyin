import Foundation
import XCTest
@testable import HaiyinCore

final class ChatInboxTests: XCTestCase {
  private var tempDir: URL!
  private var oldBase: String?

  override func setUpWithError() throws {
    tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("HaiyinCoreInboxTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    oldBase = ProcessInfo.processInfo.environment["HAIYIN_BASE_DIR"]
    setenv("HAIYIN_BASE_DIR", tempDir.path, 1)
    try XCTSkipUnless(HaiyinPaths.base == tempDir.standardizedFileURL.path, "收件箱测试需要隔离的临时目录")
  }

  override func tearDownWithError() throws {
    if let oldBase { setenv("HAIYIN_BASE_DIR", oldBase, 1) } else { unsetenv("HAIYIN_BASE_DIR") }
    try FileManager.default.removeItem(at: tempDir)
  }

  func testRestartCatchesUpOnceAndKeepsWatching() throws {
    try append("旧消息一")
    try append("旧消息二")
    let first = try inbox()
    XCTAssertTrue(try items(in: first).isEmpty)

    try append("监听中的消息")
    XCTAssertEqual(try items(in: first).map(\.message.text), ["监听中的消息"])

    let longText = "停挂时的群聊长文\n正文第二行"
    try append("不是发给大脑的", to: ["另一个人"])
    try append("大脑自己发的", from: "大脑")
    try append("系统通知", from: "system")
    try append("停挂时的群消息", to: ["brain"])
    try append(longText, room: "第二测试群", kind: .group)

    let restarted = try inbox()
    let caughtUp = try items(in: restarted)
    XCTAssertEqual(caughtUp.count, 2)
    XCTAssertEqual(caughtUp.first { $0.room == "测试群" }?.message.text, "停挂时的群消息")
    let second = try XCTUnwrap(caughtUp.first { $0.room == "第二测试群" })
    XCTAssertEqual(try String(contentsOfFile: second.bodyPath, encoding: .utf8), longText)
    XCTAssertTrue(try items(in: first).isEmpty, "重挂前后的两个监听进程共用游标")
    XCTAssertTrue(try items(in: inbox()).isEmpty, "补报过的消息重启后不会再报")

    try append("重启后的实时消息")
    XCTAssertEqual(try items(in: restarted).map(\.message.text), ["重启后的实时消息"])
  }

  func testFromNowSkipsBacklogAndPersistsNewPositionForThisMember() throws {
    _ = try inbox()
    let other = try ChatInbox(memberID: "other", memberNames: [])
    try append("停挂时发来的消息", to: ["brain", "other"])

    let reset = try inbox(fromNow: true)
    XCTAssertTrue(try items(in: reset).isEmpty)
    XCTAssertTrue(try items(in: inbox()).isEmpty)
    XCTAssertEqual(try items(in: other).map(\.message.text), ["停挂时发来的消息"])

    try append("跳过历史后的新消息")
    XCTAssertEqual(try items(in: reset).map(\.message.text), ["跳过历史后的新消息"])
  }

  func testRestartReadsReplacementRoomFromBeginning() throws {
    try append("旧群")
    _ = try inbox()
    let path = ChatStore.jsonlPath(room: "测试群", kind: .group)
    let oldSize = HaiyinPaths.fileSize(of: path)
    try FileManager.default.moveItem(atPath: path, toPath: tempDir.appendingPathComponent("旧群.jsonl").path)

    let text = String(repeating: "同名新群", count: 30)
    try append(text)
    XCTAssertGreaterThan(HaiyinPaths.fileSize(of: path), oldSize)
    XCTAssertEqual(try items(in: inbox()).map(\.message.text), [text])
  }

  func testFailedOutputLeavesMessageForNextWatch() throws {
    enum OutputError: Error { case interrupted }
    let first = try inbox()
    try append("输出成功")
    try append("输出中断")
    try append("排在后面")

    XCTAssertThrowsError(try first.poll { item in
      if item.message.text == "输出中断" { throw OutputError.interrupted }
    })
    XCTAssertEqual(try items(in: inbox()).map(\.message.text), ["输出中断", "排在后面"])
  }

  func testIncompleteLineCanBeReadAfterRestart() throws {
    try append("旧消息")
    let path = ChatStore.jsonlPath(room: "测试群", kind: .group)
    let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
    defer { try? handle.close() }
    try handle.seekToEnd()
    let line = #"{"seq":2,"ts":"2026-12-12T10:30:00+08:00","from":"工人","to":["大脑"],"text":"刚写完","delivered":true}"#
    try handle.write(contentsOf: Data(line.utf8))
    XCTAssertTrue(try items(in: inbox()).isEmpty)

    try handle.write(contentsOf: Data("\n".utf8))
    XCTAssertEqual(try items(in: inbox()).map(\.message.text), ["刚写完"])
  }

  private func inbox(fromNow: Bool = false) throws -> ChatInbox {
    try ChatInbox(memberID: "brain", memberNames: ["大脑"], fromNow: fromNow)
  }

  private func items(in inbox: ChatInbox) throws -> [ChatInbox.Item] {
    var seen: [ChatInbox.Item] = []
    try inbox.poll { seen.append($0) }
    return seen
  }

  private func append(
    _ text: String, from: String = "工人", to: [String] = ["大脑"],
    room: String = "测试群", kind: ChatKind = .group
  ) throws {
    _ = try ChatStore.appendMessage(room: room, kind: kind, from: from, to: to, body: text, delivered: true)
  }
}
