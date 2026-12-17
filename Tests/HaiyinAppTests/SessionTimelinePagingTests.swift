import XCTest
@testable import HaiyinApp

final class SessionTimelinePagingTests: XCTestCase {
  private let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  private var session: SessionRef { SessionRef(tool: "claude", id: "测试", file: url.path) }
  override func tearDownWithError() throws { try? FileManager.default.removeItem(at: url) }

  private func write(_ text: String) throws { try Data(text.utf8).write(to: url) }
  private func user(_ t: String) -> String { "{\"type\":\"user\",\"message\":{\"content\":\"\(t)\"}}\n" }

  func testPages() throws {
    let expected = (0..<380).map { "消息\($0)你好" }
    try write(expected.map(user).joined())
    var p = try SessionReader.page(session, baseDir: "", bytes: 135)
    let last = p.items.last
    while p.start > 0 {
      let prev = try SessionReader.page(session, baseDir: "", before: p.start, bytes: 135)
      XCTAssertEqual(prev.end, p.start)
      p.prepend(prev)
    }
    XCTAssertEqual(p.items.last, last)
    XCTAssertEqual(p.items.map(\.text), expected)
    XCTAssertEqual(Set(p.items.map(\.id)).count, expected.count)
    XCTAssertEqual(try SessionReader.page(session, baseDir: "").items.count, 380)
  }

  func testHugeAndInvisibleLines() throws {
    let text = String(repeating: "好", count: 200000)
    try write(user("开头") + user(text) + String(repeating: "{}\n", count: 90))
    var p = try SessionReader.page(session, baseDir: "", bytes: 9)
    XCTAssertEqual(p.items.first?.text, text)
    p.prepend(try SessionReader.page(session, baseDir: "", before: p.start, bytes: 1))
    XCTAssertEqual(p.items.first?.text, "开头")
    XCTAssertEqual(p.end, UInt64(try Data(contentsOf: url).count))
  }

  func testAppendWhilePaging() throws {
    let a = user("一") + user("二")
    try write(a + "{\"type\"")
    var p = try SessionReader.page(session, baseDir: "", bytes: 12)
    XCTAssertEqual(p.end, UInt64(a.utf8.count))
    try write(a + user("三").dropLast())
    let delta = try SessionReader.updates(session, baseDir: "", after: p.end, last: p.items.last)
    p.prepend(try SessionReader.page(session, baseDir: "", before: p.start))
    p.append(delta)
    XCTAssertEqual(p.items.map(\.text), ["一","二","三"])
    XCTAssertEqual(p.items.map(\.id), [-1,0,1])
    try write(user("新文件"))
    let fresh = try SessionReader.updates(session, baseDir: "", after: p.end, last: p.items.last)
    XCTAssertEqual(fresh.items.map(\.text), ["新文件"])
  }

  func testCodexAndAgy() throws {
    for (tool,line) in [
      ("codex", #"{"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"text":"你好"}]}}"#),
      ("agy", #"{"type":"PLANNER_RESPONSE","content":"你好"}"#)
    ] {
      var s = session
      s.tool = tool
      try write(line + "\n")
      var p = try SessionReader.page(s, baseDir: "")
      try write(line + "\n" + line + "\n")
      p.append(try SessionReader.updates(s, baseDir: "", after: p.end, last: p.items.last))
      XCTAssertEqual(p.items.map(\.text), ["你好\n\n你好"])
    }
  }
}
