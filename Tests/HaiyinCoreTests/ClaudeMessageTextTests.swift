import Foundation
import XCTest
@testable import HaiyinCore

final class ClaudeMessageTextTests: XCTestCase {
  private var tmp: URL!

  override func setUpWithError() throws {
    tmp = FileManager.default.temporaryDirectory
      .appendingPathComponent("claude-msg-text-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws {
    if let tmp { try? FileManager.default.removeItem(at: tmp) }
  }

  func testStripSingleAndMixedPastedContent() {
    let single = "<pasted_content id=\"cb19\">\n这是一段粘贴正文\n</pasted_content id=\"cb19\">"
    XCTAssertEqual(ClaudeMessageText.stripPastedContentTags(single), "这是一段粘贴正文")

    let withAroundInline = "请看这段：<pasted_content id=\"cb1\">\n正文 $1 \\n\n</pasted_content id=\"cb1\"> 帮我检查"
    XCTAssertEqual(ClaudeMessageText.stripPastedContentTags(withAroundInline), "请看这段：正文 $1 \\n 帮我检查")

    let withAroundLines = "开头手打\n<pasted_content id=\"cb2\">\n第一行\n第二行\n</pasted_content id=\"cb2\">\n结尾手打"
    XCTAssertEqual(ClaudeMessageText.stripPastedContentTags(withAroundLines), "开头手打\n第一行\n第二行\n结尾手打")
  }

  func testStripMultiplePastedSegmentsAndKeepOtherAngles() {
    let multi = """
      前文
      <pasted_content id="p1">
      <div class="box">a < b</div>
      </pasted_content id="p1">
      中间手打
      <pasted_content id="p2">
      第二段粘贴
      </pasted_content id="p2">
      后文
      """
    XCTAssertEqual(
      ClaudeMessageText.stripPastedContentTags(multi),
      "前文\n<div class=\"box\">a < b</div>\n中间手打\n第二段粘贴\n后文"
    )

    let untouched = "<pasted_content_other>保留原样</pasted_content_other>"
    XCTAssertEqual(ClaudeMessageText.stripPastedContentTags(untouched), untouched)

    let truncated = "<pasted_content id=\"cb9\">\n被截断的长正文…"
    XCTAssertEqual(ClaudeMessageText.stripPastedContentTags(truncated), "被截断的长正文…")
  }

  func testStartsWithKnownSystemTags() {
    for tag in ClaudeMessageText.knownSystemTags {
      XCTAssertTrue(ClaudeMessageText.startsWithSystemTag("<\(tag)>内容</\(tag)>"), "应识别 \(tag)")
      XCTAssertTrue(ClaudeMessageText.startsWithSystemTag("  <\(tag) id=\"1\">内容"), "应识别带属性的 \(tag)")
    }
    XCTAssertFalse(ClaudeMessageText.startsWithSystemTag("<div>hello</div>"))
    XCTAssertFalse(ClaudeMessageText.startsWithSystemTag("<= 100"))
    XCTAssertFalse(ClaudeMessageText.startsWithSystemTag("<command-name-extra>x</command-name-extra>"))
    XCTAssertFalse(ClaudeMessageText.startsWithSystemTag("普通消息 <task-notification>"))
  }

  func testHookParserAndStateRecordStripPastedContent() throws {
    let rawPrompt = "<pasted_content id=\"cb19\">\n修复列表刷新卡顿\n</pasted_content id=\"cb19\">"
    let payload: [String: Any] = [
      "hook_event_name": "UserPromptSubmit",
      "session_id": "claude-pasted-1",
      "prompt": rawPrompt,
    ]
    let data = try JSONSerialization.data(withJSONObject: payload)
    let record = try XCTUnwrap(HookParser.parse(tool: .claude, data: data))
    XCTAssertEqual(record.lastPrompt, "修复列表刷新卡顿")
    XCTAssertEqual(record.detail, "修复列表刷新卡顿")

    // 旧落盘快照解码时也自动去壳（含截断无闭标签场景）
    let legacyJSON = """
      {
        "tool": "claude",
        "sessionId": "claude-legacy-1",
        "event": "UserPromptSubmit",
        "state": "working",
        "detail": "<pasted_content id=\\"cb2\\">\\n历史截断正文…",
        "lastPrompt": "<pasted_content id=\\"cb2\\">\\n历史截断正文…",
        "updatedAt": "2026-12-23T05:00:00Z",
        "updatedAtEpoch": 1798002000
      }
      """
    let decoded = try JSONDecoder().decode(HookStateRecord.self, from: Data(legacyJSON.utf8))
    XCTAssertEqual(decoded.lastPrompt, "历史截断正文…")
    XCTAssertEqual(decoded.detail, "历史截断正文…")
  }

  func testSessionInspectorClaudeStopTailStripsPastedContentAndSkipsSystem() throws {
    let file = tmp.appendingPathComponent("claude.jsonl")
    let lines: [[String: Any]] = [
      [
        "type": "user",
        "origin": ["kind": "human"],
        "message": [
          "role": "user",
          "content": "<pasted_content id=\"cb19\">\n帮我整理测试清单\n</pasted_content id=\"cb19\">",
        ],
      ],
      [
        "type": "user",
        "message": [
          "role": "user",
          "content": "<task-notification><status>completed</status></task-notification>",
        ],
      ],
      [
        "type": "assistant",
        "message": [
          "role": "assistant",
          "content": [["type": "text", "text": "已整理好"]],
        ],
      ],
    ]
    let content = try lines.map {
      String(decoding: try JSONSerialization.data(withJSONObject: $0, options: .withoutEscapingSlashes), as: UTF8.self)
    }.joined(separator: "\n") + "\n"
    try Data(content.utf8).write(to: file)

    let info = SessionInspector.inspectStopTail(tool: .claude, transcriptPath: file.path)
    XCTAssertEqual(info.lastPrompt, "帮我整理测试清单")
    XCTAssertEqual(info.lastReply, "已整理好")
  }
}
