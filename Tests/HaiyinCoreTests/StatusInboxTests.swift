import Foundation
import XCTest
@testable import HaiyinCore

final class StatusInboxTests: XCTestCase {
  private var dir: URL!
  private var oldBase: String?

  override func setUpWithError() throws {
    oldBase = ProcessInfo.processInfo.environment["HAIYIN_BASE_DIR"]
    dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    setenv("HAIYIN_BASE_DIR", dir.path, 1)
    try XCTSkipUnless(HaiyinPaths.base == dir.standardizedFileURL.path)
  }

  override func tearDownWithError() throws {
    if let oldBase { setenv("HAIYIN_BASE_DIR", oldBase, 1) } else { unsetenv("HAIYIN_BASE_DIR") }
    try FileManager.default.removeItem(at: dir)
  }

  private func record(_ state: SessionState) throws {
    try StatusJournal.record([AgentPresence(id: "worker", name: "工人", tool: .codex,
      path: "", state: state, errorDetail: state == .error ? "额度已用完" : nil)])
  }

  private func inbox(_ reset: Bool = false) throws -> ChatInbox {
    try ChatInbox(memberID: "brain", memberNames: [], fromNow: reset)
  }

  private func read(_ box: ChatInbox) throws -> [StatusChange] {
    var result = [StatusChange]()
    try box.poll(onStatus: { result.append($0) }) { _ in XCTFail("多余消息") }
    return result
  }

  func testWakeOnAppendAndReplacement() throws {
    let box = try inbox()
    let monitor = InboxMonitor()
    let path = ChatStore.jsonlPath(room: "新群", kind: .group)
    for seq in 1...3 {
      monitor.refresh()
      while monitor.wait(seconds: 0.05) {}
      let line = #"{"seq":\#(seq),"ts":"2026-12-12","from":"工人","to":["brain"],"text":"新消息","delivered":true}"#
      if seq == 3 {
        try HaiyinPaths.atomicWrite(Data((line + "\n").utf8), to: path)
      } else {
        try HaiyinPaths.appendLine(line, to: path)
      }
      XCTAssertTrue(monitor.wait(seconds: 1))
      var messages = [Int]()
      try box.poll { messages.append($0.message.seq) }
      XCTAssertEqual(messages, [seq])
    }
  }

  func testRestartAndOverlap() throws {
    try record(.working)
    let first = try inbox()
    try record(.waiting)
    try record(.waiting)
    try record(.error)
    try record(.done)
    try record(.off)
    let events = try read(inbox())
    XCTAssertEqual(events.map(\.state), [.waiting, .error, .done, .off])
    XCTAssertEqual(events.first?.from, .working)
    XCTAssertEqual(events[1].errorDetail, "额度已用完")
    XCTAssertTrue(try read(first).isEmpty)
    XCTAssertTrue(try read(inbox()).isEmpty)
  }

  func testStatusNotificationAndFromNow() throws {
    try record(.working)
    try record(.done)
    XCTAssertTrue(try read(inbox()).isEmpty)
    try record(.working)
    let box = try inbox(true)
    XCTAssertTrue(try read(box).isEmpty)
    let monitor = InboxMonitor()
    monitor.refresh()
    while monitor.wait(seconds: 0.05) {}
    try record(.waiting)
    XCTAssertTrue(monitor.wait(seconds: 1))
    XCTAssertEqual(try read(box).map(\.state), [.waiting])
  }

  func testInterruptedStatusOutput() throws {
    let first = try inbox()
    try record(.working)
    try record(.waiting)
    try record(.done)
    XCTAssertThrowsError(try first.poll(onStatus: { change in
      if change.state == .done { throw POSIXError(.EPIPE) }
    }) { _ in })
    XCTAssertEqual(try read(inbox()).map(\.state), [.done])
  }
}
