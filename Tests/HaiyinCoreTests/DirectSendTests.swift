import Foundation
import XCTest
@testable import HaiyinCore

/// T166：`haiyin send` 原文直投某个成员——空闲立即投递、忙时写 MQ input 事件入队、离线报错、大脑同样原文投递，
/// 且不写 AI 群与 chats。
final class DirectSendTests: XCTestCase {
  private var tempDir: URL!
  private var saved: [String: String?] = [:]
  private var store: MQStore!

  override func setUpWithError() throws {
    tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("HaiyinT166Tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    for key in ["HAIYIN_BASE_DIR", "HAIYIN_DOCS_DIR"] {
      saved[key] = ProcessInfo.processInfo.environment[key]
    }
    setenv("HAIYIN_BASE_DIR", tempDir.path + "/base", 1)
    setenv("HAIYIN_DOCS_DIR", tempDir.path + "/docs", 1)
    try XCTSkipUnless(HaiyinPaths.base.hasPrefix(tempDir.standardizedFileURL.path), "必须在临时目录隔离测试")
    store = MQStore(baseDir: tempDir.path + "/mq")
  }

  override func tearDownWithError() throws {
    for (key, value) in saved {
      if let value { setenv(key, value, 1) } else { unsetenv(key) }
    }
    if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
  }

  private func presence(
    id: String, tool: AITool = .claude, role: CollabRole = .worker,
    state: SessionState, paneId: String? = "PANE-1"
  ) -> AgentPresence {
    let pane = paneId.map { ITermPane(window: 1, tab: 1, pane: 1, sessionId: $0, tty: "", path: "/tmp/haiyin", name: "") }
    return AgentPresence(id: id, name: id, tool: tool, role: role, project: "haiyin", path: "/tmp/haiyin", pane: pane, state: state)
  }

  private func assertNoChatWritten(file: StaticString = #filePath, line: UInt = #line) {
    let groups = HaiyinPaths.base + "/groups"
    let items = (try? FileManager.default.contentsOfDirectory(atPath: groups)) ?? []
    XCTAssertTrue(items.isEmpty, "send 不应写 AI 群 / chats：\(items)", file: file, line: line)
  }

  // MARK: - idle 立即投递原文

  func testIdleDeliversRawTextImmediately() throws {
    var calls: [(String, String, String)] = []
    let body = "第一行\n第二行  保留缩进"
    let out = try HaiyinCoordinator.sendWithPresences(
      member: "claude-t1",
      body: "  " + body + "\n",
      presences: [presence(id: "claude-t1", state: .idle)],
      store: store,
      deliver: { target, pane, text, _ in
        calls.append((target.id, pane, text))
        return HaiyinCoordinator.DeliveryReport(target: target.name, delivered: true, state: target.state)
      }
    )
    XCTAssertEqual(out.status, .delivered)
    XCTAssertEqual(calls.count, 1)
    XCTAssertEqual(calls.first?.0, "claude-t1")
    XCTAssertEqual(calls.first?.1, "PANE-1")
    XCTAssertEqual(calls.first?.2, body, "原文照发：不加群前缀，只去掉首尾空白")
    XCTAssertTrue(store.readEvents(topic: MQStore.defaultTopic).isEmpty, "立即投递不入队")
    assertNoChatWritten()
  }

  func testDoneAlsoDeliversAndFailureThrows() throws {
    XCTAssertThrowsError(try HaiyinCoordinator.sendWithPresences(
      member: "claude-t1",
      body: "hi",
      presences: [presence(id: "claude-t1", state: .done)],
      store: store,
      deliver: { target, _, _, _ in
        HaiyinCoordinator.DeliveryReport(target: target.name, delivered: false, state: target.state, error: "消息停在输入框")
      }
    )) { err in
      XCTAssertTrue(err.localizedDescription.contains("消息停在输入框"))
    }
  }

  // MARK: - working / waiting 入队写 input 事件

  func testWorkingQueuesInputEvent() throws {
    var delivered = false
    let out = try HaiyinCoordinator.sendWithPresences(
      member: "claude-t1",
      body: "忙完看下日志",
      presences: [presence(id: "claude-t1", state: .working)],
      store: store,
      deliver: { t, _, _, _ in
        delivered = true
        return HaiyinCoordinator.DeliveryReport(target: t.name, delivered: true, state: t.state)
      }
    )
    XCTAssertFalse(delivered, "忙时不立即投递")
    XCTAssertEqual(out.status, .queued)
    XCTAssertTrue(out.message.contains("已排队，对方停下后送达"))
    let events = store.readEvents(topic: MQStore.defaultTopic)
    XCTAssertEqual(events.count, 1)
    let ev = try XCTUnwrap(events.first)
    XCTAssertEqual(ev.kind, .input)
    XCTAssertEqual(ev.to, ["claude-t1"])
    XCTAssertEqual(ev.from, "user")
    XCTAssertEqual(ev.summary, "忙完看下日志")
    XCTAssertNil(ev.file)
    XCTAssertEqual(out.mqSeq, ev.seq)
    assertNoChatWritten()
  }

  func testWaitingQueuesLongBodyToFile() throws {
    let body = "标题\n" + String(repeating: "长", count: 800)
    let out = try HaiyinCoordinator.sendWithPresences(
      member: "claude-t1",
      body: body,
      presences: [presence(id: "claude-t1", state: .waiting)],
      store: store
    )
    XCTAssertEqual(out.status, .queued)
    let ev = try XCTUnwrap(store.readEvents(topic: MQStore.defaultTopic).first)
    let file = try XCTUnwrap(ev.file)
    XCTAssertEqual(try String(contentsOfFile: file, encoding: .utf8), body)
    XCTAssertEqual(HaiyinCoordinator.inputText(of: ev), body)
    XCTAssertTrue(ev.summary.hasPrefix("标题"))
  }

  // MARK: - T179 强制投递

  private func forceSend(state: SessionState, dropQueuedSeq: UInt64? = nil, delivered: Bool = true,
                         onDeliver: @escaping () -> Void = {}) throws -> HaiyinCoordinator.DirectSendOutcome {
    try HaiyinCoordinator.sendWithPresences(
      member: "claude-t1", body: "继续", presences: [presence(id: "claude-t1", state: state)],
      force: true, dropQueuedSeq: dropQueuedSeq, store: store,
      deliver: { t, _, _, _ in
        onDeliver()
        return HaiyinCoordinator.DeliveryReport(
          target: t.name, delivered: delivered, state: t.state, error: delivered ? nil : "消息停在输入框")
      }
    )
  }

  private func enqueue() throws -> UInt64 {
    let out = try HaiyinCoordinator.sendWithPresences(
      member: "claude-t1", body: "继续", presences: [presence(id: "claude-t1", state: .working)], store: store)
    return try XCTUnwrap(out.mqSeq)
  }

  private func claimInputs() throws -> [UInt64] {
    try store.claim(consumerId: "claude-t1", matchTargets: ["claude-t1"], kinds: [.input]).map(\.seq)
  }

  func testForceDeliversWhenWorkingOrWaiting() throws {
    for state in [SessionState.working, .waiting] {
      var calls = 0
      let out = try forceSend(state: state) { calls += 1 }
      XCTAssertEqual(out.status, .delivered)
      XCTAssertEqual(calls, 1)
    }
    XCTAssertTrue(store.readEvents(topic: MQStore.defaultTopic).isEmpty, "强制投递不入队")
  }

  func testForceDropsOnlyThatQueuedInput() throws {
    let seq = try enqueue()
    let other = try enqueue()
    XCTAssertEqual(try forceSend(state: .working, dropQueuedSeq: seq).status, .delivered)
    XCTAssertEqual(try claimInputs(), [other], "已强制发出的不再补推，其他排队的照常")
  }

  func testForceFailureKeepsQueuedInput() throws {
    let seq = try enqueue()
    XCTAssertThrowsError(try forceSend(state: .working, dropQueuedSeq: seq, delivered: false))
    XCTAssertEqual(try claimInputs(), [seq])
  }

  func testForceStillThrowsWhenOffline() throws {
    XCTAssertThrowsError(try forceSend(state: .off))
  }

  // MARK: - 离线报错

  func testOfflineOrNoPaneThrows() throws {
    for p in [presence(id: "claude-t1", state: .off, paneId: nil), presence(id: "claude-t1", state: .idle, paneId: nil)] {
      XCTAssertThrowsError(try HaiyinCoordinator.sendWithPresences(
        member: "claude-t1", body: "hi", presences: [p], store: store,
        deliver: { t, _, _, _ in HaiyinCoordinator.DeliveryReport(target: t.name, delivered: true, state: t.state) }
      )) { err in
        XCTAssertTrue(err.localizedDescription.contains("对方已离线"), err.localizedDescription)
      }
    }
    XCTAssertThrowsError(try HaiyinCoordinator.sendWithPresences(
      member: "nobody", body: "hi", presences: [], store: store
    ))
    XCTAssertThrowsError(try HaiyinCoordinator.sendWithPresences(
      member: "claude-t1", body: "  \n ", presences: [presence(id: "claude-t1", state: .idle)], store: store
    ))
    XCTAssertTrue(store.readEvents(topic: MQStore.defaultTopic).isEmpty)
  }

  // MARK: - 大脑同样原文投递

  func testBrainGetsRawTextNotInbox() throws {
    var got: String?
    let out = try HaiyinCoordinator.sendWithPresences(
      member: "@claude-brain",
      body: "站长：先合 T165",
      presences: [presence(id: "claude-brain", role: .brain, state: .idle, paneId: "PANE-B")],
      store: store,
      deliver: { t, pane, text, _ in
        XCTAssertEqual(pane, "PANE-B")
        got = text
        return HaiyinCoordinator.DeliveryReport(target: t.name, delivered: true, state: t.state)
      }
    )
    XCTAssertEqual(out.status, .delivered)
    XCTAssertEqual(got, "站长：先合 T165")
    assertNoChatWritten()
  }

  // MARK: - T211：--cancel-prompt 方案 B 取消询问弹窗后投递

  func testCancelPromptStopsEscapingOnceDismissedAndDeliversRawReply() throws {
    var escCalls = 0
    var deliveredText: String?
    var deliveredState: SessionState?
    let reply = "回答上述询问：\n\n1. **选哪个方案？**\n- 选择：方案 B"

    let out = try HaiyinCoordinator.sendWithPresences(
      member: "agy-t211",
      body: reply,
      presences: [presence(id: "agy-t211", tool: .agy, state: .waiting, paneId: "PANE-ASK")],
      cancelPrompt: true,
      store: store,
      pressEscape: { paneId, _ in
        XCTAssertEqual(paneId, "PANE-ASK")
        escCalls += 1
      },
      waitPromptDismissed: { _, _, _ in
        // 模拟多题询问：前 2 下 Esc 只是 Skip，第 3 下才真正退出弹窗
        escCalls >= 3
      },
      deliver: { target, paneId, text, _ in
        XCTAssertEqual(paneId, "PANE-ASK")
        deliveredState = target.state
        deliveredText = text
        return HaiyinCoordinator.DeliveryReport(target: target.name, delivered: true, state: target.state)
      }
    )

    XCTAssertEqual(out.status, .delivered)
    XCTAssertEqual(escCalls, 3, "收到取消信号后必须立即停止按 Esc")
    XCTAssertEqual(deliveredText, reply)
    XCTAssertEqual(deliveredState, .idle, "取消后应以非 waiting 态投递")
    XCTAssertTrue(store.readEvents(topic: MQStore.defaultTopic).isEmpty, "--cancel-prompt 直接执行不入排队")
    assertNoChatWritten()
  }

  func testCancelPromptTimeoutThrowsClearErrorAndNeverBlindsSends() throws {
    var escCalls = 0
    var deliverCalls = 0

    XCTAssertThrowsError(try HaiyinCoordinator.cancelPromptAndDeliver(
      target: presence(id: "agy-t211", tool: .agy, state: .waiting, paneId: "PANE-STUCK"),
      paneId: "PANE-STUCK",
      text: "我的回答",
      store: store,
      maxEscapes: 6,
      escapeInterval: 0.01,
      cancelTimeout: 0.2,
      postCancelDelay: 0,
      sleep: { _ in },
      pressEscape: { _, _ in escCalls += 1 },
      waitPromptDismissed: { _, _, _ in false },
      deliver: { target, _, _, _ in
        deliverCalls += 1
        return HaiyinCoordinator.DeliveryReport(target: target.name, delivered: true, state: target.state)
      }
    )) { err in
      XCTAssertTrue(
        err.localizedDescription.contains("未能取消终端里的询问弹窗，请点「去 iTerm」直接作答"),
        err.localizedDescription
      )
    }

    XCTAssertEqual(escCalls, 6, "最多尝试按 Esc 6 次")
    XCTAssertEqual(deliverCalls, 0, "取消失败绝不能盲发文本破坏终端状态")
  }

  func testCancelPromptDetectsHookPostToolUseSignalFromEventsLog() throws {
    let hooksDir = tempDir.appendingPathComponent("hooks-cancel").path
    let now = Date()
    let env = ["ITERM_SESSION_ID": "w0t0p0:PANE-HOOK-ASK"]

    // 先写入 PreToolUse(ask_question) 进入 waiting 态
    let pre = try JSONSerialization.data(withJSONObject: [
      "hookEventName": "PreToolUse",
      "conversationId": "conv-cancel-1",
      "toolCall": ["name": "ask_question", "args": ["questions": [["question": "继续吗？", "options": ["是"]]]]]
    ])
    _ = HookStore.ingest(tool: .agy, stdinData: pre, env: env, now: now, hooksDir: hooksDir)

    var escCalls = 0
    var deliveredText: String?
    let out = try HaiyinCoordinator.cancelPromptAndDeliver(
      target: presence(id: "agy-t211", tool: .agy, state: .waiting, paneId: "PANE-HOOK-ASK"),
      paneId: "PANE-HOOK-ASK",
      text: "回答：继续",
      store: store,
      hooksDir: hooksDir,
      now: now,
      maxEscapes: 6,
      escapeInterval: 0.05,
      cancelTimeout: 1.0,
      postCancelDelay: 0,
      sleep: { _ in },
      pressEscape: { _, _ in
        escCalls += 1
        if escCalls == 2 {
          // 第 2 次 Esc 触发 agy PostToolUse，标示询问弹窗已关闭
          let post = try JSONSerialization.data(withJSONObject: [
            "hookEventName": "PostToolUse",
            "conversationId": "conv-cancel-1",
            "toolCall": ["name": "ask_question", "args": [:]]
          ])
          _ = HookStore.ingest(tool: .agy, stdinData: post, env: env, now: now.addingTimeInterval(1), hooksDir: hooksDir)
        }
      },
      deliver: { target, _, text, _ in
        deliveredText = text
        return HaiyinCoordinator.DeliveryReport(target: target.name, delivered: true, state: target.state)
      }
    )

    XCTAssertEqual(out.status, .delivered)
    XCTAssertEqual(escCalls, 2)
    XCTAssertEqual(deliveredText, "回答：继续")
  }
}
