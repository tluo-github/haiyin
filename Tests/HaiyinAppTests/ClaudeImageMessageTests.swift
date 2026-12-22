import XCTest
@testable import HaiyinApp

final class ClaudeImageMessageTests: XCTestCase {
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
  private func user(_ text: String, images: [String] = []) throws -> String {
    let blocks: [[String: Any]] = [["type": "text", "text": text]] + images.map {
      ["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": Data($0.utf8).base64EncodedString()]]
    }
    return try line(["type": "user", "message": ["role": "user", "content": blocks]])
  }
  private func sources(_ paths: [String]) throws -> String {
    try line(["type": "user", "isMeta": true, "turnCompanion": true, "message": [
      "role": "user", "content": paths.map { ["type": "text", "text": "[Image: source: \($0)]"] },
    ]])
  }
  private func reply() throws -> String {
    try line(["type": "assistant", "message": ["role": "assistant", "content": [["type": "text", "text": "收到"]]]])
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

  func testAttachedSourceReplacesCache() throws {
    let path = try png("a.png")
    let items = try parse(user("[Image #1] 文字", images: ["图一"]) + sources([path]) + reply())
    XCTAssertEqual(items.map(\.role), [.user, .reply])
    XCTAssertEqual(items[0].text, "文字")
    XCTAssertEqual(items[0].images, [path])
  }

  func testBase64FallsBackToCache() throws {
    let text = try user("[Image #1] 文字", images: ["图一"]) + reply()
    let items = try parse(text)
    XCTAssertEqual(items[0].text, "文字")
    XCTAssertEqual(items[0].images.count, 1)
    let cached = try XCTUnwrap(items[0].images.first)
    XCTAssertTrue(SessionImageCache.contains(cached))
    XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: cached)), Data("图一".utf8))
    XCTAssertEqual(try parse(text)[0].images, [cached])
  }

  /// 两张图只剩第二张原图：第一张留缓存，第二张换原图，顺序不变
  func testMissingSourceKeepsItsCache() throws {
    let path = try png("b.png")
    let items = try parse(user("[Image #1] [Image #2] 对比", images: ["图一", "图二"])
      + sources([tmp.path + "/没有.png", path]) + reply())
    XCTAssertEqual(items[0].text, "对比")
    XCTAssertEqual(items[0].images.count, 2)
    XCTAssertTrue(SessionImageCache.contains(items[0].images[0]))
    XCTAssertEqual(items[0].images[1], path)
  }

  /// 附属记录在下一次增量里才读到，也并进已显示的那条
  func testSourceArrivesInLaterUpdate() throws {
    let path = try png("c.png")
    let first = try user("[Image #1]", images: ["图一"])
    try Data(first.utf8).write(to: file)
    var page = try SessionReader.page(session, baseDir: "")
    XCTAssertEqual(page.items[0].text, "")
    try Data((first + sources([path]) + reply()).utf8).write(to: file)
    page.append(try SessionReader.updates(session, baseDir: "", after: page.end, last: page.items.last))
    XCTAssertEqual(page.items.map(\.role), [.user, .reply])
    XCTAssertEqual(page.items[0].images, [path])
  }

  func testPlaceholderWithoutImageAndOtherMetaUntouched() throws {
    let meta = try line(["type": "user", "isMeta": true, "message": ["role": "user", "content": "别的附属内容"]])
    let items = try parse(user("[Image #1] 文字") + meta + reply())
    XCTAssertEqual(items.map(\.text), ["[Image #1] 文字", "收到"])
    XCTAssertEqual(items[0].images, [])
  }
}
