import XCTest
@testable import HaiyinApp

final class ClaudePastedContentTests: XCTestCase {
  private var tmp: URL!
  private var prevBase: String?
  private var file: URL { tmp.appendingPathComponent("session.jsonl") }
  private var session: SessionRef { SessionRef(tool: "claude", id: "测试", file: file.path) }

  override func setUpWithError() throws {
    tmp = FileManager.default.temporaryDirectory.appendingPathComponent("claude-pasted-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    prevBase = ProcessInfo.processInfo.environment["HAIYIN_BASE_DIR"]
    setenv("HAIYIN_BASE_DIR", tmp.appendingPathComponent("base").path, 1)
  }

  override func tearDownWithError() throws {
    if let prevBase { setenv("HAIYIN_BASE_DIR", prevBase, 1) } else { unsetenv("HAIYIN_BASE_DIR") }
    try FileManager.default.removeItem(at: tmp)
  }

  private func line(_ object: [String: Any]) throws -> String {
    String(decoding: try JSONSerialization.data(withJSONObject: object, options: .withoutEscapingSlashes), as: UTF8.self) + "\n"
  }

  private func user(
    _ content: Any,
    originKind: String? = nil,
    promptSource: String? = nil,
    timestamp: String = "2026-12-23T05:00:10.000Z"
  ) throws -> String {
    var obj: [String: Any] = [
      "type": "user",
      "timestamp": timestamp,
      "message": ["role": "user", "content": content],
    ]
    if let originKind { obj["origin"] = ["kind": originKind] }
    if let promptSource { obj["promptSource"] = promptSource }
    return try line(obj)
  }

  private func reply(_ text: String, timestamp: String = "2026-12-23T05:00:20.000Z") throws -> String {
    try line([
      "type": "assistant",
      "timestamp": timestamp,
      "message": ["role": "assistant", "content": [["type": "text", "text": text]]],
    ])
  }

  private func parse(_ text: String) throws -> [TimelineItem] {
    try Data(text.utf8).write(to: file)
    return try SessionReader.page(session, baseDir: tmp.path).items
  }

  func testPastedContentMessageDisplaysWithoutTags() throws {
    let raw = "<pasted_content id=\"cb19\">\n请核对今天的性能测试报告\n第二行明细\n</pasted_content id=\"cb19\">"
    let text = try user(raw, originKind: "human", promptSource: "queued") + reply("好的，马上核对")
    let items = try parse(text)
    XCTAssertEqual(items.map(\.role), [.user, .reply])
    XCTAssertEqual(items[0].text, "请核对今天的性能测试报告\n第二行明细")
    XCTAssertFalse(items[0].text.contains("pasted_content"))
  }

  func testMultiSegmentPastedWithTypedText() throws {
    let raw = """
      前面手打
      <pasted_content id="a1">
      第一段粘贴内容
      </pasted_content id="a1">
      中间补充
      <pasted_content id="b2">
      第二段粘贴内容
      </pasted_content id="b2">
      收尾
      """
    let items = try parse(try user(raw, originKind: "human"))
    XCTAssertEqual(items.count, 1)
    XCTAssertEqual(items[0].role, .user)
    XCTAssertEqual(items[0].text, "前面手打\n第一段粘贴内容\n中间补充\n第二段粘贴内容\n收尾")
  }

  func testHumanMessageStartingWithAngleBracketDisplays() throws {
    let html = "<div class=\"card\"><span>标题</span></div>"
    let pastedHtml = "<pasted_content id=\"h1\">\n<section>正文</section>\n</pasted_content id=\"h1\">"
    let humanTagDiscussion = "<task-notification>这是真人贴的示例</task-notification>"
    let legacyHtml = "<p>旧记录里的 HTML</p>"

    let text = try user(html, originKind: "human", timestamp: "2026-12-23T05:00:01.000Z")
      + user(pastedHtml, originKind: "human", timestamp: "2026-12-23T05:00:02.000Z")
      + user(humanTagDiscussion, originKind: "human", timestamp: "2026-12-23T05:00:03.000Z")
      + user(legacyHtml, originKind: nil, timestamp: "2026-12-23T05:00:04.000Z")
    let items = try parse(text)
    XCTAssertEqual(items.map(\.role), [.user, .user, .user, .user])
    XCTAssertEqual(items.map(\.text), [
      html,
      "<section>正文</section>",
      humanTagDiscussion,
      legacyHtml,
    ])
  }

  func testSystemTagsAndNonHumanOriginStillHidden() throws {
    let text = try user("<task-notification><status>completed</status></task-notification>")
      + user("<command-name>/compact</command-name>")
      + user("<command-message>compact</command-message>")
      + user("<command-args></command-args>")
      + user("<local-command-stdout>ok</local-command-stdout>")
      + user("<local-command-stderr>err</local-command-stderr>")
      + user("<local-command-caveat>note</local-command-caveat>")
      + user("<system-reminder>内部提示</system-reminder>")
      + user("<bash-input>ls</bash-input>")
      + user("<bash-stdout>a.txt</bash-stdout>")
      + user("<bash-stderr></bash-stderr>")
      + user("来自系统的消息", originKind: "system")
      + user("来自任务通知来源", originKind: "task-notification")
      + reply("只有回复可见")
    let items = try parse(text)
    XCTAssertEqual(items.map(\.role), [.reply])
    XCTAssertEqual(items.map(\.text), ["只有回复可见"])
  }

  func testSessionDocsIndexesPastedUserMessageAndSkipsSystemTag() throws {
    let userDoc = tmp.appendingPathComponent("plan.md")
    let sysDoc = tmp.appendingPathComponent("hidden.md")
    try Data("# plan".utf8).write(to: userDoc)
    try Data("# hidden".utf8).write(to: sysDoc)

    let text = try user("<pasted_content id=\"d1\">\n请看 \(userDoc.path)\n</pasted_content id=\"d1\">", originKind: "human")
      + user("<task-notification>读取 \(sysDoc.path)</task-notification>")
    let items = try parse(text)
    let docs = SessionReader.docs(session, baseDir: tmp.path, timeline: items)
    XCTAssertEqual(docs.map(\.path), [userDoc.path])
  }

  @MainActor
  func testPastedRealMessageReconcilesPendingSend() throws {
    let sentAt = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-23T05:00:08Z"))
    let body = "这是一段通过海印投递的长指令，\n用来核对带粘贴壳的真实消息能不能消掉待送达气泡。"
    let raw = "<pasted_content id=\"cb19\">\n\(body)\n</pasted_content id=\"cb19\">"
    let items = try parse(try user(raw, originKind: "human", promptSource: "queued", timestamp: "2026-12-23T05:00:10.000Z"))

    let store = PendingSendStore()
    let pending = PendingSend(memberId: "m1", text: body, sentAt: sentAt, status: .queued, mqSeq: 88)
    store.add(pending)

    let removed = store.reconcile(memberId: "m1", items: items, now: sentAt.addingTimeInterval(3))
    XCTAssertEqual(removed, [pending.id])
    XCTAssertTrue(store.list("m1").isEmpty)
  }
}
