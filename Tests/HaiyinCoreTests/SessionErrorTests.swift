import Foundation
import XCTest
@testable import HaiyinCore

final class SessionErrorTests: XCTestCase {

  private var tempDir: URL!

  override func setUpWithError() throws {
    tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("HaiyinCoreTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws {
    if let tempDir {
      try? FileManager.default.removeItem(at: tempDir)
    }
  }

  private func writeJSONL(_ name: String, lines: [String]) throws -> String {
    let url = tempDir.appendingPathComponent(name)
    let text = lines.joined(separator: "\n") + "\n"
    try text.write(to: url, atomically: true, encoding: .utf8)
    return url.path
  }

  private func appendJSONL(_ path: String, lines: [String]) throws {
    let text = lines.joined(separator: "\n") + "\n"
    let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
    defer { try? handle.close() }
    try handle.seekToEnd()
    try handle.write(contentsOf: Data(text.utf8))
  }

  // MARK: - 1. 错误文案提炼

  func testSummarizeErrorDetailCategories() {
    XCTAssertEqual(
      SessionInspector.summarizeErrorDetail(
        code: "usage_limit_exceeded",
        message: "You’ve hit your usage limit. Upgrade to Pro, or try again at 9:45 PM."
      ),
      "额度已用完（9:45 PM 恢复）"
    )
    XCTAssertEqual(
      SessionInspector.summarizeErrorDetail(
        code: "rate_limit",
        message: "You've hit your limit · resets 8:10pm (Asia/Shanghai)"
      ),
      "额度已用完（8:10pm 恢复）"
    )
    XCTAssertEqual(
      SessionInspector.summarizeErrorDetail(
        code: "rate_limit",
        message: "You've hit your limit · resets Dec 6 at 3am (Asia/Shanghai)"
      ),
      "额度已用完（Dec 6 at 3am 恢复）"
    )
    XCTAssertEqual(
      SessionInspector.summarizeErrorDetail(
        code: nil,
        message: "transport error (ResourceExhausted, HTTP 429): Individual quota reached. Resets in 3h47m42s."
      ),
      "额度已用完（约 3 小时 47 分后恢复）"
    )
    XCTAssertEqual(
      SessionInspector.summarizeErrorDetail(code: "RESOURCE_EXHAUSTED", message: "HTTP 429 quota exceeded"),
      "额度已用完"
    )
    XCTAssertEqual(
      SessionInspector.summarizeErrorDetail(code: "authentication_failed", message: "Not logged in · Please run /login"),
      "登录失效，请重新登录"
    )
    XCTAssertEqual(
      SessionInspector.summarizeErrorDetail(code: "server_error", message: "read ECONNRESET"),
      "网络/连接错误"
    )
    XCTAssertEqual(
      SessionInspector.summarizeErrorDetail(code: nil, message: "API error (attempt 2): write: broken pipe"),
      "网络/连接错误"
    )
    XCTAssertEqual(
      SessionInspector.summarizeErrorDetail(code: nil, message: "stream reading error: unexpected EOF"),
      "网络/连接错误"
    )
    XCTAssertEqual(
      SessionInspector.summarizeErrorDetail(code: nil, message: "prompt is too long: maximum context window exceeded"),
      "上下文超出上限"
    )
    XCTAssertEqual(
      SessionInspector.summarizeErrorDetail(code: "server_error", message: "HTTP 503 No capacity available"),
      "服务暂时不可用"
    )
    XCTAssertEqual(
      SessionInspector.summarizeErrorDetail(code: nil, message: "something unexpected happened"),
      "API 报错"
    )
  }

  // MARK: - 2. Stop 时读 Codex transcriptPath 尾部报错判定与恢复

  func testCodexStopTailErrorAndRecovery() throws {
    let path = try writeJSONL("codex-usage-limit.jsonl", lines: [
      #"{"timestamp":"2026-12-11T10:27:02.000Z","type":"session_meta","payload":{"id":"codex-s1","cwd":"/tmp/demo"}}"#,
      #"{"timestamp":"2026-12-11T10:27:03.000Z","type":"event_msg","payload":{"type":"task_started","turn_id":"t1"}}"#,
      #"{"timestamp":"2026-12-11T10:27:04.000Z","type":"event_msg","payload":{"type":"user_message","message":"请做 T25"}}"#,
      #"{"timestamp":"2026-12-11T10:27:10.000Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"t1","last_agent_message":null,"error":{"message":"You’ve hit your usage limit. Upgrade to Pro, or try again at 9:45 PM.","codex_error_info":"usage_limit_exceeded"}}}"#
    ])

    let errTail = SessionInspector.inspectStopTail(tool: .codex, transcriptPath: path)
    XCTAssertEqual(errTail.errorDetail, "额度已用完（9:45 PM 恢复）")
    XCTAssertEqual(errTail.lastPrompt, "请做 T25")

    // 重试类 stream_error(will_retry=true) 不算报错；致命 error(will_retry=false) 判网络错误
    try appendJSONL(path, lines: [
      #"{"timestamp":"2026-12-11T10:30:00.000Z","type":"event_msg","payload":{"type":"task_started","turn_id":"t2"}}"#,
      #"{"timestamp":"2026-12-11T10:30:05.000Z","type":"event_msg","payload":{"type":"stream_error","message":"TLS handshake timeout","will_retry":true}}"#
    ])
    XCTAssertNil(SessionInspector.inspectStopTail(tool: .codex, transcriptPath: path).errorDetail)

    try appendJSONL(path, lines: [
      #"{"timestamp":"2026-12-11T10:30:10.000Z","type":"event_msg","payload":{"type":"error","message":"connection dropped: unexpected EOF","will_retry":false}}"#
    ])
    XCTAssertEqual(SessionInspector.inspectStopTail(tool: .codex, transcriptPath: path).errorDetail, "网络/连接错误")

    // 正常完成后清掉旧错误并摘出回复
    try appendJSONL(path, lines: [
      #"{"timestamp":"2026-12-11T10:32:00.000Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"t2","last_agent_message":"已完成"}}"#
    ])
    let doneTail = SessionInspector.inspectStopTail(tool: .codex, transcriptPath: path)
    XCTAssertNil(doneTail.errorDetail)
    XCTAssertEqual(doneTail.lastReply, "已完成")
  }

  func testCodexTurnAbortedWithoutErrorClearsError() throws {
    let path = try writeJSONL("codex-aborted.jsonl", lines: [
      #"{"timestamp":"2026-12-11T10:27:03.000Z","type":"event_msg","payload":{"type":"task_started","turn_id":"t1"}}"#,
      #"{"timestamp":"2026-12-11T10:27:05.000Z","type":"event_msg","payload":{"type":"turn_aborted","reason":"interrupted"}}"#
    ])
    XCTAssertNil(SessionInspector.inspectStopTail(tool: .codex, transcriptPath: path).errorDetail)
  }

  // MARK: - 3. Stop 时读 agy transcriptPath 尾部报错判定与恢复

  func testAgyStopTailErrorAndRecovery() throws {
    let path = try writeJSONL("agy-transcript.jsonl", lines: [
      #"{"source":"USER","type":"USER_INPUT","status":"DONE","content":"检查代码"}"#,
      #"{"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[{"name":"edit_file","args":{"Path":"/tmp/a.swift"}}]}"#,
      #"{"source":"MODEL","type":"GENERIC","status":"ERROR","error":"no edits were applied: target not found"}"#
    ])

    // GENERIC status=ERROR 属于普通工具调用失败，不误判成会话报错
    XCTAssertNil(SessionInspector.inspectStopTail(tool: .agy, transcriptPath: path).errorDetail)

    // ERROR_MESSAGE（网络断开）→ 识别网络错误
    try appendJSONL(path, lines: [
      #"{"source":"SYSTEM","type":"ERROR_MESSAGE","status":"DONE","error":"API error (attempt 1): Post \"https://example.com\": write: broken pipe"}"#
    ])
    XCTAssertEqual(SessionInspector.inspectStopTail(tool: .agy, transcriptPath: path).errorDetail, "网络/连接错误")

    // PLANNER_RESPONSE status=ERROR（额度 429）→ 识别额度已用完
    try appendJSONL(path, lines: [
      #"{"source":"USER","type":"USER_INPUT","status":"DONE","content":"继续"}"#,
      #"{"source":"MODEL","type":"PLANNER_RESPONSE","status":"ERROR","error":"HTTP 429 RESOURCE_EXHAUSTED: quota exceeded"}"#
    ])
    XCTAssertEqual(SessionInspector.inspectStopTail(tool: .agy, transcriptPath: path).errorDetail, "额度已用完")

    // 后续正常回复清掉旧错误并摘出回复
    try appendJSONL(path, lines: [
      #"{"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"已修复并验证通过。"}"#
    ])
    let doneTail = SessionInspector.inspectStopTail(tool: .agy, transcriptPath: path)
    XCTAssertNil(doneTail.errorDetail)
    XCTAssertEqual(doneTail.lastReply, "已修复并验证通过。")
  }

  // MARK: - 4. tab close 允许关闭已 error 的分屏

  func testTabCloseAllowsErrorWithoutForce() throws {
    XCTAssertNoThrow(
      try TabManager.validateClose(ownsPane: false, brain: false, state: .error, force: false)
    )
    XCTAssertNoThrow(
      try TabManager.validateClose(ownsPane: false, brain: false, state: .done, force: false)
    )
    XCTAssertThrowsError(
      try TabManager.validateClose(ownsPane: false, brain: false, state: .working, force: false)
    )
    XCTAssertThrowsError(
      try TabManager.validateClose(ownsPane: false, brain: false, state: .waiting, force: false)
    )
  }

  /// 12-14：开在主仓库目录里的验收员被老大脑记录误当成大脑，关不掉
  func testTabCloseBrainProtectionSkipsRegisteredNonBrainPane() {
    var oldBrain = MemberRecord(id: "claude-brain", name: "老大脑", tool: .claude, path: "/repo", role: .brain)
    oldBrain.sessionId = "OLD"
    let qa = MemberRecord(id: "claude-qa", name: "验收", tool: .claude, path: "/repo", role: .qa)
    XCTAssertFalse(TabManager.isProtectedBrain(oldBrain, paneSessionId: "QA", paneMember: qa,
                                               tool: .claude, cwd: "/repo", liveIds: ["QA"]))
    XCTAssertTrue(TabManager.isProtectedBrain(oldBrain, paneSessionId: "NEW", paneMember: nil,
                                              tool: .claude, cwd: "/repo", liveIds: ["NEW"]))
    XCTAssertTrue(TabManager.isProtectedBrain(oldBrain, paneSessionId: "OLD", paneMember: qa,
                                              tool: .claude, cwd: "/repo", liveIds: ["OLD"]))
  }

  // MARK: - 5. JSON 只增不删兼容

  func testPresenceAndInspectionJSONCompatibility() throws {
    let legacyJSON = #"{"id":"w1","name":"codex-demo","tool":"codex","role":"worker","path":"/tmp/demo","state":"done","delivered":false,"unrecognized":false,"groups":[]}"#
    let decodedLegacy = try JSONDecoder().decode(AgentPresence.self, from: Data(legacyJSON.utf8))
    XCTAssertEqual(decodedLegacy.state, .done)
    XCTAssertNil(decodedLegacy.errorDetail)

    let errPresence = AgentPresence(
      id: "w2",
      name: "codex-t25",
      tool: .codex,
      role: .worker,
      path: "/tmp/demo",
      state: .error,
      errorDetail: "额度已用完（9:45 PM 恢复）"
    )
    let encoded = try JSONEncoder().encode(errPresence)
    let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    XCTAssertEqual(obj["state"] as? String, "error")
    XCTAssertEqual(obj["errorDetail"] as? String, "额度已用完（9:45 PM 恢复）")
    let roundtrip = try JSONDecoder().decode(AgentPresence.self, from: encoded)
    XCTAssertEqual(roundtrip.state, .error)
    XCTAssertEqual(roundtrip.errorDetail, "额度已用完（9:45 PM 恢复）")
  }
}
