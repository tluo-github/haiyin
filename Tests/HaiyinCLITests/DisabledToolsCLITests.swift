import Foundation
import HaiyinCore
import XCTest
@testable import haiyin

/// T160：CLI 读 config.json 的 disabledTools，quota 跳过、start 报错。
final class DisabledToolsCLITests: XCTestCase {
  private var file: String!

  override func setUpWithError() throws {
    file = FileManager.default.temporaryDirectory.appendingPathComponent("T160-config-\(UUID().uuidString).json").path
  }

  override func tearDownWithError() throws {
    try? FileManager.default.removeItem(atPath: file)
  }

  func testReadDisabledToolsFromConfig() throws {
    XCTAssertEqual(HaiyinPaths.disabledTools(configFile: file), [], "没有文件时为空")
    try Data(#"{"defaultTool":"claude"}"#.utf8).write(to: URL(fileURLWithPath: file))
    XCTAssertEqual(HaiyinPaths.disabledTools(configFile: file), [], "旧文件没有字段时为空")
    try Data(#"{"disabledTools":["codex","opencode"]}"#.utf8).write(to: URL(fileURLWithPath: file))
    XCTAssertEqual(HaiyinPaths.disabledTools(configFile: file), ["codex", "opencode"])
  }

  func testStartRejectsDisabledTool() {
    XCTAssertThrowsError(try HaiyinCLI.ensureToolEnabled("codex", disabled: ["codex"])) { error in
      XCTAssertTrue(error.localizedDescription.contains("该工具已在设置里停用"), error.localizedDescription)
    }
    XCTAssertNoThrow(try HaiyinCLI.ensureToolEnabled("claude", disabled: ["codex"]))
  }

  private let sample = """
  {"generated_at":"2026-12-20T10:00:00+08:00","accounts":[
    {"tool":"claude","email":"a@example.com","windows":[]},
    {"tool":"codex","email":"a@example.com","windows":[]},
    {"tool":"agy","email":"b@example.com","windows":[]}
  ]}
  """

  func testQuotaSkipsDisabledTools() throws {
    let now = ISO8601DateFormatter().date(from: "2026-12-20T02:01:00Z")!
    let text = try QuotaCommand.render(data: Data(sample.utf8), tools: [], now: now,
                                       timeZone: TimeZone(identifier: "Asia/Shanghai")!, disabled: ["codex"])
    XCTAssertFalse(text.contains("codex"))
    XCTAssertTrue(text.contains("claude"))
    XCTAssertTrue(text.contains("agy"))

    let json = try QuotaCommand.renderJSON(data: Data(sample.utf8), tools: [], disabled: ["codex"])
    let items = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]])
    XCTAssertEqual(items.compactMap { $0["tool"] as? String }, ["claude", "agy"])
  }
}
