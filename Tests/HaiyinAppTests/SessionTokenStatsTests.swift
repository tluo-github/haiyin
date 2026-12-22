import Foundation
import HaiyinCore
import SQLite3
import XCTest
@testable import HaiyinApp

final class SessionTokenStatsTests: XCTestCase {
  private var priorBaseDir: String?
  private var tempDir: URL!

  override func setUpWithError() throws {
    priorBaseDir = ProcessInfo.processInfo.environment["HAIYIN_BASE_DIR"]
    tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("session-token-stats-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    HaiyinDatabase.resetConnections()
    TokenStats.clearCache()
    setenv("HAIYIN_BASE_DIR", tempDir.path, 1)
  }

  override func tearDownWithError() throws {
    HaiyinDatabase.resetConnections()
    TokenStats.clearCache()
    if let priorBaseDir {
      setenv("HAIYIN_BASE_DIR", priorBaseDir, 1)
    } else {
      unsetenv("HAIYIN_BASE_DIR")
    }
    if let tempDir {
      try? FileManager.default.removeItem(at: tempDir)
    }
  }

  private func writeFile(_ name: String, content: String) throws -> URL {
    let url = tempDir.appendingPathComponent(name)
    try Data(content.utf8).write(to: url)
    return url
  }

  private func makeRef(tool: String, url: URL) -> SessionRef {
    SessionRef(
      tool: tool,
      id: url.deletingPathExtension().lastPathComponent,
      file: url.path,
      folder: nil,
      prompt: nil,
      started: nil,
      clearedAt: nil,
      modified: nil,
      created: nil
    )
  }

  // MARK: - 1. Claude：message.id + requestId 去重 + cache_creation 5m/1h 拆分 + SessionReader.stats 贯通

  func testClaudeBreakdownAndCacheCreationSplit() throws {
    let lines = [
      #"{"type":"user","timestamp":"2026-12-22T01:00:00Z","message":{"role":"user","content":"hi"}}"#,
      // 同一个 message.id + requestId 拆成两行，必须只计一次
      #"{"type":"assistant","requestId":"req_1","timestamp":"2026-12-22T01:00:05Z","message":{"id":"msg_dup_1","model":"claude-opus-4-6","usage":{"input_tokens":120,"output_tokens":350,"cache_read_input_tokens":10000,"cache_creation_input_tokens":2500,"cache_creation":{"ephemeral_5m_input_tokens":500,"ephemeral_1h_input_tokens":2000}}}}"#,
      #"{"type":"assistant","requestId":"req_1","timestamp":"2026-12-22T01:00:06Z","message":{"id":"msg_dup_1","model":"claude-opus-4-6","usage":{"input_tokens":120,"output_tokens":350,"cache_read_input_tokens":10000,"cache_creation_input_tokens":2500,"cache_creation":{"ephemeral_5m_input_tokens":500,"ephemeral_1h_input_tokens":2000}}}}"#,
      // 另一轮不同 message.id，正常累加
      #"{"type":"assistant","requestId":"req_2","timestamp":"2026-12-22T01:01:00Z","message":{"id":"msg_2","model":"claude-opus-4-6","usage":{"input_tokens":80,"output_tokens":150,"cache_read_input_tokens":12000,"cache_creation_input_tokens":1000,"cache_creation":{"ephemeral_5m_input_tokens":1000,"ephemeral_1h_input_tokens":0}}}}"#,
    ]
    let url = try writeFile("claude.jsonl", content: lines.joined(separator: "\n") + "\n")
    let usage = try XCTUnwrap(TokenStats.readUsage(file: url.path, tool: .claude))

    XCTAssertEqual(usage.model, "claude-opus-4-6")
    XCTAssertEqual(usage.inputTokens, 200)
    XCTAssertEqual(usage.outputTokens, 500)
    XCTAssertEqual(usage.cacheReadTokens, 22_000)
    XCTAssertEqual(usage.cacheWriteTokens, 3_500)
    XCTAssertEqual(usage.cacheWrite5mTokens, 1_500)
    XCTAssertEqual(usage.cacheWrite1hTokens, 2_000)
    XCTAssertEqual(usage.reasoningTokens, 0)
    XCTAssertEqual(usage.turns, 2)
    XCTAssertEqual(usage.totalTokens, 26_200)

    // 验证 SessionReader.stats 复用 TokenStats.readUsage 且「共」取同一总数
    let st = SessionReader.stats(makeRef(tool: "claude", url: url))
    XCTAssertEqual(st.tokenUsage, usage)
    XCTAssertEqual(st.totalTokens, usage.totalTokens)
    XCTAssertEqual(st.contextTokens, 13_080)
    XCTAssertTrue(st.hasTokenBreakdown)
  }

  // MARK: - 2. Claude：增量追加 + 跨边界去重 + 按天切片一致 + 半行保护

  func testClaudeIncrementalCrossBoundaryDedupAndDailyConsistency() throws {
    let tz = TimeZone(secondsFromGMT: 8 * 3600)!
    let part1 = [
      #"{"type":"assistant","requestId":"req_1","timestamp":"2026-12-21T15:50:00Z","message":{"id":"m1","model":"claude-sonnet-4-6","usage":{"input_tokens":100,"output_tokens":200,"cache_read_input_tokens":1000,"cache_creation_input_tokens":500,"cache_creation":{"ephemeral_5m_input_tokens":500,"ephemeral_1h_input_tokens":0}}}}"#,
      #"{"type":"assistant","requestId":"req_1","timestamp":"2026-12-21T15:50:01Z","message":{"id":"m1","model":"claude-sonnet-4-6","usage":{"input_tokens":100,"output_tokens":200,"cache_read_input_tokens":1000,"cache_creation_input_tokens":500,"cache_creation":{"ephemeral_5m_input_tokens":500,"ephemeral_1h_input_tokens":0}}}}"#,
    ].joined(separator: "\n") + "\n"

    let part2 = [
      // 跨边界重复出现同一条 m1|req_1，增量解析必须借助 last_dedupe_key 跳过
      #"{"type":"assistant","requestId":"req_1","timestamp":"2026-12-21T15:50:02Z","message":{"id":"m1","model":"claude-sonnet-4-6","usage":{"input_tokens":100,"output_tokens":200,"cache_read_input_tokens":1000,"cache_creation_input_tokens":500,"cache_creation":{"ephemeral_5m_input_tokens":500,"ephemeral_1h_input_tokens":0}}}}"#,
      // 当天第二轮
      #"{"type":"assistant","requestId":"req_2","timestamp":"2026-12-21T15:55:00Z","message":{"id":"m2","model":"claude-sonnet-4-6","usage":{"input_tokens":50,"output_tokens":120,"cache_read_input_tokens":2000,"cache_creation_input_tokens":300,"cache_creation":{"ephemeral_5m_input_tokens":0,"ephemeral_1h_input_tokens":300}}}}"#,
      // 跨天第三轮（东八区 2026-12-22）
      #"{"type":"assistant","requestId":"req_3","timestamp":"2026-12-21T16:10:00Z","message":{"id":"m3","model":"claude-sonnet-4-6","usage":{"input_tokens":40,"output_tokens":80,"cache_read_input_tokens":3000,"cache_creation_input_tokens":200,"cache_creation":{"ephemeral_5m_input_tokens":200,"ephemeral_1h_input_tokens":0}}}}"#,
    ].joined(separator: "\n") + "\n"

    let incURL = try writeFile("claude-inc.jsonl", content: part1)
    let first = try XCTUnwrap(TokenStats.readUsage(file: incURL.path, tool: .claude, timeZone: tz))
    XCTAssertEqual(first.totalTokens, 1_800)
    XCTAssertEqual(first.turns, 1)

    let db = try HaiyinDatabase.shared()
    let cached1 = try XCTUnwrap(db.loadSessionFile(path: incURL.path))
    XCTAssertEqual(cached1.parsedOffset, UInt64(part1.utf8.count))
    XCTAssertEqual(cached1.lastDedupeKey, "m1|req_1")

    // 先写半行不完整 JSON：不能推进 parsed_offset，也不破坏已有统计
    let partialPrefix = #"{"type":"assistant","requestId":"req_1","timestamp":"2026-12-21T15:50:02Z","message":{"id":"m1""#
    let fh1 = try FileHandle(forWritingTo: incURL)
    try fh1.seekToEnd()
    try fh1.write(contentsOf: Data(partialPrefix.utf8))
    try fh1.close()

    let mid = try XCTUnwrap(TokenStats.readUsage(file: incURL.path, tool: .claude, timeZone: tz))
    XCTAssertEqual(mid, first)
    XCTAssertEqual(db.loadSessionFile(path: incURL.path)?.parsedOffset, UInt64(part1.utf8.count))

    // 补齐 part2 剩余字节
    let fh2 = try FileHandle(forWritingTo: incURL)
    try fh2.seekToEnd()
    try fh2.write(contentsOf: Data(String(part2.dropFirst(partialPrefix.count)).utf8))
    try fh2.close()

    let afterAppend = try XCTUnwrap(TokenStats.readUsage(file: incURL.path, tool: .claude, timeZone: tz))
    let dailyAppend = TokenStats.readDailyUsage(file: incURL.path, tool: .claude, timeZone: tz)
    XCTAssertEqual(db.loadSessionFile(path: incURL.path)?.parsedOffset, UInt64((part1 + part2).utf8.count))
    XCTAssertEqual(db.loadSessionFile(path: incURL.path)?.lastDedupeKey, "m3|req_3")

    // 对比一次性全量读取：总计、各分项、按天切片必须完全一致
    let fullURL = try writeFile("claude-full.jsonl", content: part1 + part2)
    let oneShot = try XCTUnwrap(TokenStats.readUsage(file: fullURL.path, tool: .claude, timeZone: tz))
    let dailyFull = TokenStats.readDailyUsage(file: fullURL.path, tool: .claude, timeZone: tz)

    XCTAssertEqual(afterAppend, oneShot)
    XCTAssertEqual(dailyAppend, dailyFull)
    XCTAssertEqual(afterAppend.inputTokens, 190)
    XCTAssertEqual(afterAppend.outputTokens, 400)
    XCTAssertEqual(afterAppend.cacheReadTokens, 6_000)
    XCTAssertEqual(afterAppend.cacheWriteTokens, 1_000)
    XCTAssertEqual(afterAppend.cacheWrite5mTokens, 700)
    XCTAssertEqual(afterAppend.cacheWrite1hTokens, 300)
    XCTAssertEqual(afterAppend.turns, 3)
    XCTAssertEqual(dailyAppend.count, 2)
  }

  // MARK: - 3. Codex：reasoning_output_tokens 与增量追加

  func testCodexBreakdownWithReasoningAndIncremental() throws {
    let tz = TimeZone(secondsFromGMT: 8 * 3600)!
    let part1 = [
      #"{"timestamp":"2026-12-22T02:00:00Z","type":"session_meta","payload":{"timestamp":"2026-12-22T02:00:00Z","cwd":"/tmp/demo"}}"#,
      #"{"timestamp":"2026-12-22T02:00:01Z","type":"turn_context","payload":{"model":"gpt-5.3-codex"}}"#,
      #"{"timestamp":"2026-12-22T02:00:10Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":10000,"cached_input_tokens":4000,"output_tokens":300,"reasoning_output_tokens":100,"total_tokens":10300},"last_token_usage":{"input_tokens":10000,"cached_input_tokens":4000,"output_tokens":300,"reasoning_output_tokens":100,"total_tokens":10300}}}}"#,
    ].joined(separator: "\n") + "\n"

    let part2 = [
      // 跨边界重复上报相同 total_token_usage，应被跳过
      #"{"timestamp":"2026-12-22T02:00:11Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":10000,"cached_input_tokens":4000,"output_tokens":300,"reasoning_output_tokens":100,"total_tokens":10300},"last_token_usage":{"input_tokens":10000,"cached_input_tokens":4000,"output_tokens":300,"reasoning_output_tokens":100,"total_tokens":10300}}}}"#,
      // 新增一轮
      #"{"timestamp":"2026-12-22T02:01:00Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":50000,"cached_input_tokens":42000,"output_tokens":1200,"reasoning_output_tokens":450,"total_tokens":51200},"last_token_usage":{"input_tokens":40000,"cached_input_tokens":38000,"output_tokens":900,"reasoning_output_tokens":350,"total_tokens":40900}}}}"#,
    ].joined(separator: "\n") + "\n"

    let incURL = try writeFile("codex-inc.jsonl", content: part1)
    let first = try XCTUnwrap(TokenStats.readUsage(file: incURL.path, tool: .codex, timeZone: tz))
    XCTAssertEqual(first.inputTokens, 6_000)
    XCTAssertEqual(first.cacheReadTokens, 4_000)
    XCTAssertEqual(first.outputTokens, 300)
    XCTAssertEqual(first.reasoningTokens, 100)
    XCTAssertEqual(first.totalTokens, 10_300)
    XCTAssertEqual(first.turns, 1)

    let fh = try FileHandle(forWritingTo: incURL)
    try fh.seekToEnd()
    try fh.write(contentsOf: Data(part2.utf8))
    try fh.close()

    let afterAppend = try XCTUnwrap(TokenStats.readUsage(file: incURL.path, tool: .codex, timeZone: tz))
    let dailyAppend = TokenStats.readDailyUsage(file: incURL.path, tool: .codex, timeZone: tz)

    let fullURL = try writeFile("codex-full.jsonl", content: part1 + part2)
    let oneShot = try XCTUnwrap(TokenStats.readUsage(file: fullURL.path, tool: .codex, timeZone: tz))
    let dailyFull = TokenStats.readDailyUsage(file: fullURL.path, tool: .codex, timeZone: tz)

    XCTAssertEqual(afterAppend, oneShot)
    XCTAssertEqual(dailyAppend, dailyFull)
    XCTAssertEqual(afterAppend.inputTokens, 8_000)
    XCTAssertEqual(afterAppend.cacheReadTokens, 42_000)
    XCTAssertEqual(afterAppend.outputTokens, 1_200)
    XCTAssertEqual(afterAppend.reasoningTokens, 450)
    XCTAssertEqual(afterAppend.totalTokens, 51_200)
    XCTAssertEqual(afterAppend.turns, 2)
  }

  // MARK: - 4. agy：输入、缓存读、输出 + 跨边界 step_index 去重与增量追加

  func testAgyBreakdownAndIncremental() throws {
    let tz = TimeZone(secondsFromGMT: 8 * 3600)!
    let part1 = [
      #"{"type":"USER_INPUT","created_at":"2026-12-22T03:00:00Z","content":"hello"}"#,
      #"{"step_index":1,"type":"PLANNER_RESPONSE","created_at":"2026-12-22T03:00:05Z","model":"gemini-4-neon-high","input_tokens":12000,"cache_read_tokens":0,"output_tokens":250}"#,
    ].joined(separator: "\n") + "\n"

    let part2 = [
      // 跨边界同一 step_index 不重复计入
      #"{"step_index":1,"type":"PLANNER_RESPONSE","created_at":"2026-12-22T03:00:05Z","model":"gemini-4-neon-high","input_tokens":12000,"cache_read_tokens":0,"output_tokens":250}"#,
      #"{"step_index":2,"type":"PLANNER_RESPONSE","created_at":"2026-12-22T03:00:12Z","model":"gemini-4-neon-high","input_tokens":3000,"cache_read_tokens":11500,"output_tokens":450}"#,
    ].joined(separator: "\n") + "\n"

    let incURL = try writeFile("agy-inc.jsonl", content: part1)
    let first = try XCTUnwrap(TokenStats.readUsage(file: incURL.path, tool: .agy, timeZone: tz))
    XCTAssertEqual(first.totalTokens, 12_250)

    let fh = try FileHandle(forWritingTo: incURL)
    try fh.seekToEnd()
    try fh.write(contentsOf: Data(part2.utf8))
    try fh.close()

    let afterAppend = try XCTUnwrap(TokenStats.readUsage(file: incURL.path, tool: .agy, timeZone: tz))
    let dailyAppend = TokenStats.readDailyUsage(file: incURL.path, tool: .agy, timeZone: tz)

    let fullURL = try writeFile("agy-full.jsonl", content: part1 + part2)
    let oneShot = try XCTUnwrap(TokenStats.readUsage(file: fullURL.path, tool: .agy, timeZone: tz))
    let dailyFull = TokenStats.readDailyUsage(file: fullURL.path, tool: .agy, timeZone: tz)

    XCTAssertEqual(afterAppend, oneShot)
    XCTAssertEqual(dailyAppend, dailyFull)
    XCTAssertEqual(afterAppend.inputTokens, 15_000)
    XCTAssertEqual(afterAppend.cacheReadTokens, 11_500)
    XCTAssertEqual(afterAppend.outputTokens, 700)
    XCTAssertEqual(afterAppend.cacheWriteTokens, 0)
    XCTAssertEqual(afterAppend.reasoningTokens, 0)
    XCTAssertEqual(afterAppend.totalTokens, 27_200)
    XCTAssertEqual(afterAppend.turns, 2)
  }

  // MARK: - 5. 文件截断与 subagent 变更触发从头重算

  func testTruncateAndSubagentChangeTriggerFullRecalc() throws {
    let lines = [
      #"{"type":"assistant","requestId":"r1","timestamp":"2026-12-22T04:00:00Z","message":{"id":"m1","model":"claude-opus-4-6","usage":{"input_tokens":100,"output_tokens":200,"cache_read_input_tokens":5000,"cache_creation_input_tokens":800,"cache_creation":{"ephemeral_5m_input_tokens":800,"ephemeral_1h_input_tokens":0}}}}"#,
      #"{"type":"assistant","requestId":"r2","timestamp":"2026-12-22T04:01:00Z","message":{"id":"m2","model":"claude-opus-4-6","usage":{"input_tokens":200,"output_tokens":300,"cache_read_input_tokens":6000,"cache_creation_input_tokens":400,"cache_creation":{"ephemeral_5m_input_tokens":0,"ephemeral_1h_input_tokens":400}}}}"#,
    ].joined(separator: "\n") + "\n"

    let url = try writeFile("trunc.jsonl", content: lines)
    let before = try XCTUnwrap(TokenStats.readUsage(file: url.path, tool: .claude))
    XCTAssertEqual(before.totalTokens, 13_000)

    // 截断变小后重算，不残留旧值
    let smaller = #"{"type":"assistant","requestId":"r_new","timestamp":"2026-12-22T05:00:00Z","message":{"id":"m_new","model":"claude-opus-4-6","usage":{"input_tokens":10,"output_tokens":20,"cache_read_input_tokens":0,"cache_creation_input_tokens":0}}}"# + "\n"
    let fh = try FileHandle(forWritingTo: url)
    try fh.truncate(atOffset: 0)
    try fh.write(contentsOf: Data(smaller.utf8))
    try fh.close()

    let afterTrunc = try XCTUnwrap(TokenStats.readUsage(file: url.path, tool: .claude))
    XCTAssertEqual(afterTrunc.inputTokens, 10)
    XCTAssertEqual(afterTrunc.outputTokens, 20)
    XCTAssertEqual(afterTrunc.cacheReadTokens, 0)
    XCTAssertEqual(afterTrunc.cacheWriteTokens, 0)
    XCTAssertEqual(afterTrunc.cacheWrite5mTokens, 0)
    XCTAssertEqual(afterTrunc.cacheWrite1hTokens, 0)
    XCTAssertEqual(afterTrunc.totalTokens, 30)
    XCTAssertEqual(afterTrunc.turns, 1)

    // 新增 subagent 文件：subagent_sig 变化，触发全量重算并计入子会话
    let subDir = tempDir.appendingPathComponent("trunc/subagents", isDirectory: true)
    try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
    let subFile = subDir.appendingPathComponent("sub1.jsonl")
    try Data((#"{"type":"assistant","requestId":"rs1","timestamp":"2026-12-22T05:05:00Z","message":{"id":"ms1","model":"claude-opus-4-6","usage":{"input_tokens":50,"output_tokens":100,"cache_read_input_tokens":500,"cache_creation_input_tokens":100,"cache_creation":{"ephemeral_5m_input_tokens":100,"ephemeral_1h_input_tokens":0}}}}"# + "\n").utf8)
      .write(to: subFile)

    let withSub = try XCTUnwrap(TokenStats.readUsage(file: url.path, tool: .claude))
    XCTAssertEqual(withSub.totalTokens, 30 + 750)
    XCTAssertEqual(withSub.cacheWrite5mTokens, 100)
    XCTAssertEqual(withSub.turns, 2)
  }

  // MARK: - 6. 超过 8MB 大文件全量统计 + v5 老库平滑升级到 v6

  func testLargeFileOver8MBAndV5Migration() throws {
    // 1. > 8MB 文件首尾全量计入
    let largeURL = tempDir.appendingPathComponent("large.jsonl")
    FileManager.default.createFile(atPath: largeURL.path, contents: nil)
    let fh = try FileHandle(forWritingTo: largeURL)
    for i in 1...5 {
      let line = "{\"type\":\"assistant\",\"requestId\":\"rh\(i)\",\"timestamp\":\"2026-12-22T06:00:0\(i)Z\",\"message\":{\"id\":\"head_\(i)\",\"model\":\"claude-opus-4-6\",\"usage\":{\"input_tokens\":10,\"output_tokens\":20,\"cache_read_input_tokens\":100,\"cache_creation_input_tokens\":50,\"cache_creation\":{\"ephemeral_5m_input_tokens\":50,\"ephemeral_1h_input_tokens\":0}}}}\n"
      try fh.write(contentsOf: Data(line.utf8))
    }
    let padding = String(repeating: "x", count: 50_000)
    let filler = Data("{\"type\":\"user\",\"timestamp\":\"2026-12-22T06:10:00Z\",\"message\":{\"role\":\"user\",\"content\":\"\(padding)\"}}\n".utf8)
    for _ in 0..<180 {
      try fh.write(contentsOf: filler)
    }
    for i in 1...5 {
      let line = "{\"type\":\"assistant\",\"requestId\":\"rt\(i)\",\"timestamp\":\"2026-12-22T06:20:0\(i)Z\",\"message\":{\"id\":\"tail_\(i)\",\"model\":\"claude-opus-4-6\",\"usage\":{\"input_tokens\":10,\"output_tokens\":20,\"cache_read_input_tokens\":100,\"cache_creation_input_tokens\":50,\"cache_creation\":{\"ephemeral_5m_input_tokens\":0,\"ephemeral_1h_input_tokens\":50}}}}\n"
      try fh.write(contentsOf: Data(line.utf8))
    }
    try fh.close()

    let fileSize = ((try FileManager.default.attributesOfItem(atPath: largeURL.path)[.size]) as? NSNumber)?.intValue ?? 0
    XCTAssertGreaterThan(fileSize, 8 * 1024 * 1024)

    let largeUsage = try XCTUnwrap(TokenStats.readUsage(file: largeURL.path, tool: .claude))
    XCTAssertEqual(largeUsage.inputTokens, 100)
    XCTAssertEqual(largeUsage.outputTokens, 200)
    XCTAssertEqual(largeUsage.cacheReadTokens, 1_000)
    XCTAssertEqual(largeUsage.cacheWriteTokens, 500)
    XCTAssertEqual(largeUsage.cacheWrite5mTokens, 250)
    XCTAssertEqual(largeUsage.cacheWrite1hTokens, 250)
    XCTAssertEqual(largeUsage.totalTokens, 1_800)

    // 2. 验证 v5 老库自动迁移补列且失效旧缓存重算
    HaiyinDatabase.resetConnections()
    TokenStats.clearCache()
    let v5Dir = tempDir.appendingPathComponent("v5-base", isDirectory: true)
    try FileManager.default.createDirectory(at: v5Dir, withIntermediateDirectories: true)
    let dbPath = v5Dir.appendingPathComponent("haiyin.sqlite").path
    let sessionFile = v5Dir.appendingPathComponent("old.jsonl")
    try Data((#"{"type":"assistant","requestId":"r1","timestamp":"2026-12-22T07:00:00Z","message":{"id":"old_1","model":"claude-opus-4-6","usage":{"input_tokens":30,"output_tokens":70,"cache_read_input_tokens":900,"cache_creation_input_tokens":400,"cache_creation":{"ephemeral_5m_input_tokens":100,"ephemeral_1h_input_tokens":300}}}}"# + "\n").utf8)
      .write(to: sessionFile)
    let attrs = try FileManager.default.attributesOfItem(atPath: sessionFile.path)
    let mtime = ((attrs[.modificationDate] as? Date) ?? Date()).timeIntervalSince1970
    let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0

    var rawDB: OpaquePointer?
    XCTAssertEqual(sqlite3_open(dbPath, &rawDB), SQLITE_OK)
    let createV5SQL = """
      CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
      INSERT INTO meta(key, value) VALUES('schema_version', '5');
      CREATE TABLE session_files (
        path TEXT PRIMARY KEY, tool TEXT NOT NULL, mtime REAL NOT NULL, size INTEGER NOT NULL,
        subagent_sig TEXT NOT NULL DEFAULT '', cwd TEXT, session_id TEXT,
        input_tokens INTEGER NOT NULL DEFAULT 0, output_tokens INTEGER NOT NULL DEFAULT 0,
        cache_read_tokens INTEGER NOT NULL DEFAULT 0, cache_write_tokens INTEGER NOT NULL DEFAULT 0,
        turns INTEGER NOT NULL DEFAULT 0, model TEXT, has_usage INTEGER NOT NULL DEFAULT 0
      );
      INSERT INTO session_files(path, tool, mtime, size, subagent_sig, input_tokens, output_tokens, cache_read_tokens, cache_write_tokens, turns, has_usage)
      VALUES('\(sessionFile.path)', 'claude', \(mtime), \(size), '', 30, 70, 900, 400, 1, 1);
      """
    XCTAssertEqual(sqlite3_exec(rawDB, createV5SQL, nil, nil, nil), SQLITE_OK)
    sqlite3_close(rawDB)

    setenv("HAIYIN_BASE_DIR", v5Dir.path, 1)
    let upgraded = try XCTUnwrap(TokenStats.readUsage(file: sessionFile.path, tool: .claude))
    XCTAssertEqual(upgraded.cacheWrite5mTokens, 100)
    XCTAssertEqual(upgraded.cacheWrite1hTokens, 300)
    XCTAssertEqual(try HaiyinDatabase.shared().schemaVersionValue(), "6")
  }
}
