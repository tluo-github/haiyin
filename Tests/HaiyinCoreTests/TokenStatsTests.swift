import HaiyinCore
import Foundation
import XCTest

final class TokenStatsTests: XCTestCase {

  func testParseClaudeDeduplicatesMessageIdAndSeparatesCacheRead() {
    let lines = [
      // 同一 message.id 出现两次（多 content block），不能重复累加
      #"{"timestamp":"2026-12-14T02:00:00Z","message":{"id":"msg_1","model":"claude-opus-4-6","usage":{"input_tokens":10,"cache_creation_input_tokens":1000,"cache_read_input_tokens":5000,"output_tokens":200}}}"#,
      #"{"timestamp":"2026-12-14T02:00:01Z","message":{"id":"msg_1","model":"claude-opus-4-6","usage":{"input_tokens":10,"cache_creation_input_tokens":1000,"cache_read_input_tokens":5000,"output_tokens":200}}}"#,
      // 第二条新消息
      #"{"timestamp":"2026-12-14T03:00:00Z","message":{"id":"msg_2","model":"claude-opus-4-6","usage":{"input_tokens":5,"cache_creation_input_tokens":400,"cache_read_input_tokens":8000,"output_tokens":300}}}"#,
    ].joined(separator: "\n")

    let usage = TokenStats.parseClaude(data: Data(lines.utf8))
    XCTAssertNotNil(usage)
    XCTAssertEqual(usage?.inputTokens, 15)        // 10 + 5
    XCTAssertEqual(usage?.cacheWriteTokens, 1400) // 1000 + 400
    XCTAssertEqual(usage?.outputTokens, 500)      // 200 + 300
    XCTAssertEqual(usage?.cacheReadTokens, 13000) // 5000 + 8000
    XCTAssertEqual(usage?.totalTokens, 14915)     // 对齐知量：四项总和（含缓存读写）
    XCTAssertEqual(usage?.turns, 2)
    XCTAssertEqual(usage?.model, "claude-opus-4-6")

    // 按时间过滤只取 msg_2
    let since = HaiyinTime.parse("2026-12-14T02:30:00Z")
    let filtered = TokenStats.parseClaude(data: Data(lines.utf8), since: since)
    XCTAssertEqual(filtered?.inputTokens, 5)
    XCTAssertEqual(filtered?.cacheWriteTokens, 400)
    XCTAssertEqual(filtered?.outputTokens, 300)
    XCTAssertEqual(filtered?.cacheReadTokens, 8000)
    XCTAssertEqual(filtered?.totalTokens, 8705)
    XCTAssertEqual(filtered?.turns, 1)
  }

  func testParseCodexSubtractsCachedAndComputesWindowDelta() {
    let lines = [
      #"{"timestamp":"2026-12-13T23:00:00Z","type":"turn_context","payload":{"model":"gpt-5.3-codex"}}"#,
      // 昨天的基线
      #"{"timestamp":"2026-12-13T23:10:00Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":10000,"cached_input_tokens":6000,"output_tokens":500},"last_token_usage":{"input_tokens":10000,"cached_input_tokens":6000,"output_tokens":500}}}}"#,
      // 今天新增一轮
      #"{"timestamp":"2026-12-14T02:10:00Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":30000,"cached_input_tokens":20000,"output_tokens":1500},"last_token_usage":{"input_tokens":20000,"cached_input_tokens":14000,"output_tokens":1000}}}}"#,
      // 重复上报同一累计值，应被忽略
      #"{"timestamp":"2026-12-14T02:10:01Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":30000,"cached_input_tokens":20000,"output_tokens":1500},"last_token_usage":{"input_tokens":20000,"cached_input_tokens":14000,"output_tokens":1000}}}}"#,
    ].joined(separator: "\n")

    // 全量统计
    let all = TokenStats.parseCodex(data: Data(lines.utf8))
    XCTAssertEqual(all?.inputTokens, 10000)      // 30000 - 20000
    XCTAssertEqual(all?.outputTokens, 1500)
    XCTAssertEqual(all?.cacheReadTokens, 20000)
    XCTAssertEqual(all?.model, "gpt-5.3-codex")

    // 仅统计 12-14 当天增量
    let since = HaiyinTime.parse("2026-12-14T00:00:00Z")
    let today = TokenStats.parseCodex(data: Data(lines.utf8), since: since)
    XCTAssertEqual(today?.inputTokens, 6000)     // (30000-10000) - (20000-6000) = 20000 - 14000
    XCTAssertEqual(today?.outputTokens, 1000)    // 1500 - 500
    XCTAssertEqual(today?.cacheReadTokens, 14000)
    XCTAssertEqual(today?.turns, 1)
  }

  func testParseAgySumsFreshInputAndOutputAndDeduplicatesStep() {
    let lines = [
      #"{"step_index":1,"type":"PLANNER_RESPONSE","created_at":"2026-12-14T08:07:42Z","model":"gemini-4-neon-high","input_tokens":16000,"cache_read_tokens":0,"output_tokens":200}"#,
      #"{"step_index":1,"type":"PLANNER_RESPONSE","created_at":"2026-12-14T08:07:42Z","model":"gemini-4-neon-high","input_tokens":16000,"cache_read_tokens":0,"output_tokens":200}"#,
      #"{"step_index":5,"type":"PLANNER_RESPONSE","created_at":"2026-12-14T08:08:00Z","model":"gemini-4-neon-high","input_tokens":5000,"cache_read_tokens":16000,"output_tokens":350}"#,
    ].joined(separator: "\n")

    let usage = TokenStats.parseAgy(data: Data(lines.utf8))
    XCTAssertEqual(usage?.inputTokens, 21000)
    XCTAssertEqual(usage?.outputTokens, 550)
    XCTAssertEqual(usage?.cacheReadTokens, 16000)
    XCTAssertEqual(usage?.totalTokens, 37550)     // 对齐知量：含缓存读取
    XCTAssertEqual(usage?.turns, 2)
    XCTAssertEqual(usage?.model, "gemini-4-neon-high")
  }

  func testSQLiteCacheAndClaudeSubagentsAndDailySlices() throws {
    let before = ProcessInfo.processInfo.environment["HAIYIN_BASE_DIR"]
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("sqlite-tok-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    setenv("HAIYIN_BASE_DIR", tmp.path, 1)
    defer {
      HaiyinDatabase.resetConnections()
      if let before { setenv("HAIYIN_BASE_DIR", before, 1) } else { unsetenv("HAIYIN_BASE_DIR") }
      try? FileManager.default.removeItem(at: tmp)
    }

    // 1. 验证 events.jsonl 自动迁移 + SQLite 追加
    let legacyEvents = tmp.appendingPathComponent("events.jsonl")
    try #"{"ts":"2026-12-14T10:00:00+08:00","kind":"merge","project":"haiyin","task":"T1","text":"旧事件"}"#
      .appending("\n")
      .write(to: legacyEvents, atomically: true, encoding: .utf8)
    let db = try HaiyinDatabase.shared()
    let migrated = db.loadEvents()
    XCTAssertEqual(migrated.count, 1)
    XCTAssertEqual(migrated.first?.task, "T1")
    try db.appendEvent(HaiyinEventRecord(ts: "2026-12-15T10:00:00+08:00", kind: "merge", project: "haiyin", task: "T2", text: "新事件"))
    XCTAssertEqual(db.loadEvents().map(\.task), ["T1", "T2"])

    // 2. 验证 Claude subagents 合并 + 按自然日切片落库
    let mainFile = tmp.appendingPathComponent("sess1.jsonl")
    let subDir = tmp.appendingPathComponent("sess1/subagents")
    try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
    let subFile = subDir.appendingPathComponent("sub1.jsonl")

    try [
      #"{"timestamp":"2026-12-14T02:00:00Z","message":{"id":"m1","model":"claude-opus-4-6","usage":{"input_tokens":100,"cache_creation_input_tokens":200,"cache_read_input_tokens":3000,"output_tokens":50}}}"#,
      #"{"timestamp":"2026-12-15T02:00:00Z","message":{"id":"m2","model":"claude-opus-4-6","usage":{"input_tokens":200,"cache_creation_input_tokens":0,"cache_read_input_tokens":4000,"output_tokens":100}}}"#,
    ].joined(separator: "\n").write(to: mainFile, atomically: true, encoding: .utf8)

    try #"{"timestamp":"2026-12-14T03:00:00Z","message":{"id":"s1","model":"claude-opus-4-6","usage":{"input_tokens":50,"cache_creation_input_tokens":100,"cache_read_input_tokens":1000,"output_tokens":25}}}"#
      .write(to: subFile, atomically: true, encoding: .utf8)

    let tz = TimeZone(secondsFromGMT: 8 * 3600)!
    TokenStats.clearCache()
    let full = TokenStats.readUsage(file: mainFile.path, tool: .claude, timeZone: tz)
    // 主(3350 + 4300) + 子(1175) = 8825
    XCTAssertEqual(full?.totalTokens, 8825)
    XCTAssertEqual(full?.turns, 3)

    let daily = TokenStats.readDailyUsage(file: mainFile.path, tool: .claude, sinceDay: "2026-12-14", untilDay: "2026-12-15", timeZone: tz)
    XCTAssertEqual(daily.count, 2)
    XCTAssertEqual(daily[0].day, "2026-12-14")
    XCTAssertEqual(daily[0].totalTokens, 4525) // 3350 + 1175
    XCTAssertEqual(daily[1].day, "2026-12-15")
    XCTAssertEqual(daily[1].totalTokens, 4300)
  }

  func testMissingOrEmptyDataReturnsNilWithoutGuessing() {
    XCTAssertNil(TokenStats.parseClaude(data: Data(#"{"type":"user","content":"hello"}"#.utf8)))
    XCTAssertNil(TokenStats.parseCodex(data: Data(#"{"type":"session_meta","payload":{"id":"x"}}"#.utf8)))
    XCTAssertNil(TokenStats.parseAgy(data: Data(#"{"type":"USER_INPUT","content":"token test"}"#.utf8)))
    XCTAssertNil(TokenStats.readUsage(file: "/tmp/non-existent-session-file-t67.jsonl", tool: .claude))
  }
}
