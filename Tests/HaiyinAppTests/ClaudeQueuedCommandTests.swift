import XCTest
@testable import HaiyinApp

final class ClaudeQueuedCommandTests: XCTestCase {
  private var tmp: URL!
  private var prevBase: String?
  private var file: URL { tmp.appendingPathComponent("session.jsonl") }
  private var session: SessionRef { SessionRef(tool: "claude", id: "测试", file: file.path) }

  override func setUpWithError() throws {
    tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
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

  private func queued(
    prompt: Any,
    commandMode: String = "prompt",
    originKind: String? = "human",
    inlinedImagePaths: [String]? = nil,
    timestamp: String = "2026-12-22T04:00:10.000Z"
  ) throws -> String {
    var att: [String: Any] = [
      "type": "queued_command",
      "commandMode": commandMode,
      "prompt": prompt,
      "timestamp": timestamp,
    ]
    if let originKind {
      att["origin"] = ["kind": originKind]
    }
    if let inlinedImagePaths {
      att["inlinedImagePaths"] = inlinedImagePaths
    }
    return try line([
      "type": "attachment",
      "timestamp": timestamp,
      "attachment": att,
    ])
  }

  private func user(_ text: String, timestamp: String = "2026-12-22T04:00:00.000Z") throws -> String {
    try line([
      "type": "user",
      "timestamp": timestamp,
      "message": ["role": "user", "content": text],
    ])
  }

  private func reply(_ text: String, timestamp: String = "2026-12-22T04:00:05.000Z") throws -> String {
    try line([
      "type": "assistant",
      "timestamp": timestamp,
      "message": ["role": "assistant", "content": [["type": "text", "text": text]]],
    ])
  }

  private func png(_ name: String) throws -> String {
    let url = tmp.appendingPathComponent(name)
    try Data(name.utf8).write(to: url)
    return url.path
  }

  private func parse(_ text: String) throws -> [TimelineItem] {
    try Data(text.utf8).write(to: file)
    return try SessionReader.page(session, baseDir: "").items
  }

  func testStringPromptProducesUserBubble() throws {
    let ts = "2026-12-22T04:00:10.000Z"
    let items = try parse(queued(prompt: "等一下，先把按钮居中", timestamp: ts))
    XCTAssertEqual(items.count, 1)
    XCTAssertEqual(items[0].role, .user)
    XCTAssertEqual(items[0].text, "等一下，先把按钮居中")
    XCTAssertEqual(items[0].images, [])
    XCTAssertEqual(items[0].date, ISO8601DateFormatter().date(from: "2026-12-22T04:00:10Z"))
  }

  func testArrayPromptWithBase64AndInlinedImagePath() throws {
    let path = try png("pasted-1.png")
    let prompt: [[String: Any]] = [
      ["type": "text", "text": "[Image #1] 是这样吗"],
      ["type": "image", "source": [
        "type": "base64",
        "media_type": "image/png",
        "data": Data("图一".utf8).base64EncodedString(),
      ]],
    ]
    let items = try parse(queued(prompt: prompt, inlinedImagePaths: [path]))
    XCTAssertEqual(items.count, 1)
    XCTAssertEqual(items[0].role, .user)
    XCTAssertEqual(items[0].text, "是这样吗")
    XCTAssertEqual(items[0].images, [path])
  }

  func testMissingInlinedImageFallsBackToBase64Cache() throws {
    let path2 = try png("pasted-2.png")
    let prompt: [[String: Any]] = [
      ["type": "text", "text": "[Image #1] [Image #2] 对比两张"],
      ["type": "image", "source": [
        "type": "base64",
        "media_type": "image/png",
        "data": Data("图一".utf8).base64EncodedString(),
      ]],
      ["type": "image", "source": [
        "type": "base64",
        "media_type": "image/png",
        "data": Data("图二".utf8).base64EncodedString(),
      ]],
    ]
    let items = try parse(queued(prompt: prompt, inlinedImagePaths: [tmp.path + "/missing.png", path2]))
    XCTAssertEqual(items.count, 1)
    XCTAssertEqual(items[0].text, "对比两张")
    XCTAssertEqual(items[0].images.count, 2)
    XCTAssertTrue(SessionImageCache.contains(items[0].images[0]))
    XCTAssertEqual(items[0].images[1], path2)
  }

  func testTaskNotificationAndNonHumanOriginSkipped() throws {
    let text = try queued(prompt: "后台任务完成", commandMode: "task-notification", originKind: "human")
      + queued(prompt: "系统插话", commandMode: "prompt", originKind: "system")
      + queued(prompt: "无来源插话", commandMode: "prompt", originKind: nil)
      + reply("正常回复")
    let items = try parse(text)
    XCTAssertEqual(items.map(\.role), [.reply])
    XCTAssertEqual(items.map(\.text), ["正常回复"])
  }

  func testOrderingBetweenAssistantMessages() throws {
    let text = try reply("第一段回复", timestamp: "2026-12-22T04:00:05.000Z")
      + queued(prompt: "中途插话", timestamp: "2026-12-22T04:00:10.000Z")
      + reply("收到插话后的回复", timestamp: "2026-12-22T04:00:15.000Z")
    let items = try parse(text)
    XCTAssertEqual(items.map(\.role), [.reply, .user, .reply])
    XCTAssertEqual(items.map(\.text), ["第一段回复", "中途插话", "收到插话后的回复"])
  }

  func testDeduplicatesFollowingUserMessageWithinFiveSeconds() throws {
    let text = try queued(prompt: "停一下", timestamp: "2026-12-22T04:00:10.000Z")
      + user("停一下", timestamp: "2026-12-22T04:00:14.000Z")
      + user("停一下", timestamp: "2026-12-22T04:00:15.000Z")
    let items = try parse(text)
    // 第一条普通 user 与插话重复被去重；第二条（插话已被消耗一次）保留
    XCTAssertEqual(items.map(\.role), [.user, .user])
    XCTAssertEqual(items.map(\.text), ["停一下", "停一下"])

    // 超过 5 秒的不去重
    let separate = try queued(prompt: "继续", timestamp: "2026-12-22T04:00:10.000Z")
      + user("继续", timestamp: "2026-12-22T04:00:16.000Z")
    let items2 = try parse(separate)
    XCTAssertEqual(items2.map(\.role), [.user, .user])
  }

  func testPlainMessageMentioningQueuedCommandNotSkipped() throws {
    let text = try user("帮我看下 \"queued_command\" 的解析逻辑")
      + reply("好的，我来查 \"queued_command\"")
    let items = try parse(text)
    XCTAssertEqual(items.map(\.role), [.user, .reply])
    XCTAssertEqual(items[0].text, "帮我看下 \"queued_command\" 的解析逻辑")
  }

  @MainActor
  func testPendingSendReconcilesWithQueuedCommandBubble() throws {
    let sentAt = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-22T04:00:09Z"))
    let items = try parse(queued(prompt: "立刻停一下", timestamp: "2026-12-22T04:00:10.000Z"))
    let store = PendingSendStore()
    let pending = PendingSend(memberId: "m1", text: "立刻停一下", sentAt: sentAt, status: .delivered)
    store.add(pending)
    XCTAssertEqual(store.reconcile(memberId: "m1", items: items, now: sentAt.addingTimeInterval(2)), [pending.id])
    XCTAssertTrue(store.list("m1").isEmpty)
  }
}
