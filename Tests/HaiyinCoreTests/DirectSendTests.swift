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

  // MARK: - T227：PendingLineClearStore 与投递前自动 Ctrl+C 清行保护

  func testPendingLineClearStoreSingleConsumeAndExpiration() throws {
    let clearDir = tempDir.appendingPathComponent("pending-clear-store").path
    let t0 = Date(timeIntervalSince1970: 1_765_500_000)

    XCTAssertFalse(PendingLineClearStore.hasValidMark(paneId: "pty-c1", dir: clearDir, now: t0))
    XCTAssertFalse(PendingLineClearStore.consume(paneId: "pty-c1", dir: clearDir, now: t0))

    PendingLineClearStore.mark(paneId: "pty-c1", ttl: 600, dir: clearDir, now: t0)
    XCTAssertTrue(PendingLineClearStore.hasValidMark(paneId: "pty-c1", dir: clearDir, now: t0.addingTimeInterval(100)))
    XCTAssertTrue(PendingLineClearStore.consume(paneId: "pty-c1", dir: clearDir, now: t0.addingTimeInterval(100)), "首次消费应返回 true")
    XCTAssertFalse(PendingLineClearStore.consume(paneId: "pty-c1", dir: clearDir, now: t0.addingTimeInterval(101)), "同一标记只能消费一次")

    // 过期标记不应触发清行，并在下次写入时自动清理
    PendingLineClearStore.mark(paneId: "pty-expired", ttl: 10, dir: clearDir, now: t0)
    XCTAssertFalse(PendingLineClearStore.hasValidMark(paneId: "pty-expired", dir: clearDir, now: t0.addingTimeInterval(11)))
    XCTAssertFalse(PendingLineClearStore.consume(paneId: "pty-expired", dir: clearDir, now: t0.addingTimeInterval(11)))

    PendingLineClearStore.mark(paneId: "pty-old", ttl: 10, dir: clearDir, now: t0)
    PendingLineClearStore.mark(paneId: "pty-fresh", ttl: 600, dir: clearDir, now: t0.addingTimeInterval(30))
    XCTAssertFalse(FileManager.default.fileExists(atPath: PendingLineClearStore.filePath(for: "pty-old", dir: clearDir)))
    XCTAssertTrue(FileManager.default.fileExists(atPath: PendingLineClearStore.filePath(for: "pty-fresh", dir: clearDir)))
  }

  func testDirectSendClearsPendingLineBeforeDeliveryOnceAndIgnoresLegacyHostFailure() throws {
    let clearDir = tempDir.appendingPathComponent("pending-clear-send").path
    let t0 = Date(timeIntervalSince1970: 1_765_501_000)

    // 1. 命中 pending-clear：先发 Ctrl+C，再投递正文，且仅消费一次
    PendingLineClearStore.mark(paneId: "PANE-CLAUDE", ttl: 600, dir: clearDir, now: t0)
    var events: [String] = []

    let out1 = try HaiyinCoordinator.sendWithPresences(
      member: "claude-t1",
      body: "新消息 1",
      presences: [presence(id: "claude-t1", tool: .claude, state: .idle, paneId: "PANE-CLAUDE")],
      store: store,
      pendingClearDir: clearDir,
      now: t0.addingTimeInterval(5),
      pressCtrlC: { paneId, _ in
        XCTAssertEqual(paneId, "PANE-CLAUDE")
        events.append("ctrlC")
      },
      deliver: { target, paneId, text, _ in
        XCTAssertEqual(paneId, "PANE-CLAUDE")
        XCTAssertEqual(text, "新消息 1")
        events.append("deliver")
        return HaiyinCoordinator.DeliveryReport(target: target.name, delivered: true, state: target.state)
      }
    )
    XCTAssertEqual(out1.status, .delivered)
    XCTAssertEqual(events, ["ctrlC", "deliver"], "必须先按 Ctrl+C 清行再投递正文")

    // 第二次发送：标记已消费，不再按 Ctrl+C
    events.removeAll()
    let out2 = try HaiyinCoordinator.sendWithPresences(
      member: "claude-t1",
      body: "新消息 2",
      presences: [presence(id: "claude-t1", tool: .claude, state: .idle, paneId: "PANE-CLAUDE")],
      store: store,
      pendingClearDir: clearDir,
      now: t0.addingTimeInterval(10),
      pressCtrlC: { _, _ in events.append("ctrlC") },
      deliver: { target, _, _, _ in
        events.append("deliver")
        return HaiyinCoordinator.DeliveryReport(target: target.name, delivered: true, state: target.state)
      }
    )
    XCTAssertEqual(out2.status, .delivered)
    XCTAssertEqual(events, ["deliver"], "标记只消费一次，后续发送不应重复发 Ctrl+C")

    // 2. 忙时入队不消耗标记
    PendingLineClearStore.mark(paneId: "PANE-CLAUDE", ttl: 600, dir: clearDir, now: t0)
    let queued = try HaiyinCoordinator.sendWithPresences(
      member: "claude-t1",
      body: "先排队",
      presences: [presence(id: "claude-t1", tool: .claude, state: .working, paneId: "PANE-CLAUDE")],
      store: store,
      pendingClearDir: clearDir,
      now: t0.addingTimeInterval(1),
      pressCtrlC: { _, _ in XCTFail("排队时不应发送 Ctrl+C") }
    )
    XCTAssertEqual(queued.status, .queued)
    XCTAssertTrue(PendingLineClearStore.hasValidMark(paneId: "PANE-CLAUDE", dir: clearDir, now: t0.addingTimeInterval(2)))

    // 3. 旧版 haiyin host 不认识 pressCtrlC 抛错时，静默忽略并正常投递，绝不阻断发送
    var deliveredAfterLegacyErr = false
    let out3 = try HaiyinCoordinator.sendWithPresences(
      member: "claude-t1",
      body: "兼容旧版守护进程",
      presences: [presence(id: "claude-t1", tool: .claude, state: .idle, paneId: "PANE-CLAUDE")],
      store: store,
      pendingClearDir: clearDir,
      now: t0.addingTimeInterval(3),
      pressCtrlC: { _, _ in
        throw HaiyinError.itermError("请求 JSON 解析失败：Cannot initialize PtyHostAction from invalid String value pressCtrlC")
      },
      deliver: { target, _, _, _ in
        deliveredAfterLegacyErr = true
        return HaiyinCoordinator.DeliveryReport(target: target.name, delivered: true, state: target.state)
      }
    )
    XCTAssertEqual(out3.status, .delivered)
    XCTAssertTrue(deliveredAfterLegacyErr)

    // 4. iTerm2 Ctrl+C AppleScript 模板检查
    let ctrlCScript = ITermBridge.pressCtrlCScript()
    XCTAssertTrue(ctrlCScript.contains("ASCII character 3"))
    XCTAssertTrue(ctrlCScript.contains("newline no"))
  }

  // MARK: - T230：agy 斜杠命令分流跳过 AgyStartupDelivery，走 sendLine + confirmSlashDelivery 短等待

  func testAgySlashCommandsBypassAgyStartupDeliveryAndUseSendLine() throws {
    let hooksDir = tempDir.appendingPathComponent("hooks-agy-slash-bypass").path
    let clearDir = tempDir.appendingPathComponent("clear-agy-slash-bypass").path
    let target = presence(id: "agy-t230", tool: .agy, state: .idle, paneId: "PANE-AGY-SLASH")

    for cmd in ["/clear", "/new", "/compact", "/compact 保留关键决定", "/model"] {
      var agyDeliverCalls = 0
      var pasteCalls = 0
      var sentLines: [(String, String)] = []

      let report = HaiyinCoordinator.deliverDirect(
        target: target,
        paneId: "PANE-AGY-SLASH",
        text: cmd,
        deadline: Date().addingTimeInterval(15),
        hooksDir: hooksDir,
        pendingClearDir: clearDir,
        agyDeliver: { _, _, _, _ in
          agyDeliverCalls += 1
          return HaiyinCoordinator.DeliveryReport(target: target.name, delivered: true, state: target.state)
        },
        sendLine: { paneId, text, _ in
          sentLines.append((paneId, text))
        },
        pasteText: { _, _, _ in
          pasteCalls += 1
        },
        slashWaitLimit: 0.05,
        slashPollInterval: 0.01
      )

      XCTAssertEqual(agyDeliverCalls, 0, "\(cmd) 不应走 AgyStartupDelivery.deliverOpeningTask")
      XCTAssertEqual(pasteCalls, 0, "\(cmd) 应走 sendLine 而非 pasteText")
      XCTAssertEqual(sentLines.count, 1, "\(cmd) 应恰好调用一次 sendLine")
      XCTAssertEqual(sentLines.first?.0, "PANE-AGY-SLASH")
      XCTAssertEqual(sentLines.first?.1, cmd)
      XCTAssertTrue(report.delivered, "\(cmd) 应按已投递返回")
      XCTAssertNil(report.error)
      XCTAssertEqual(report.note, "斜杠命令不触发提交事件，已按回车，未核对")
    }
  }

  func testAgyNormalTextMultilineAndFilePathStillUseAgyStartupDelivery() throws {
    let hooksDir = tempDir.appendingPathComponent("hooks-agy-normal").path
    let clearDir = tempDir.appendingPathComponent("clear-agy-normal").path
    let target = presence(id: "agy-t230", tool: .agy, state: .idle, paneId: "PANE-AGY-NORMAL")

    let cases = [
      "普通消息请继续",
      "第一行\n第二行",
      "/clear\n第二行",
      "/Users/foo/a.png",
      "/clear\n\n/Users/foo/a.png"
    ]

    for body in cases {
      var agyDelivered: [String] = []
      var sendLineCalls = 0
      var pasteCalls = 0

      let report = HaiyinCoordinator.deliverDirect(
        target: target,
        paneId: "PANE-AGY-NORMAL",
        text: body,
        deadline: Date().addingTimeInterval(15),
        hooksDir: hooksDir,
        pendingClearDir: clearDir,
        agyDeliver: { t, paneId, text, _ in
          XCTAssertEqual(paneId, "PANE-AGY-NORMAL")
          agyDelivered.append(text)
          return HaiyinCoordinator.DeliveryReport(target: t.name, delivered: true, state: t.state)
        },
        sendLine: { _, _, _ in sendLineCalls += 1 },
        pasteText: { _, _, _ in pasteCalls += 1 }
      )

      XCTAssertTrue(report.delivered)
      XCTAssertEqual(agyDelivered, [body], "非斜杠命令「\(body)」仍应走 AgyStartupDelivery")
      XCTAssertEqual(sendLineCalls, 0)
      XCTAssertEqual(pasteCalls, 0)
    }
  }

  func testAgyClearConfirmsImmediatelyOnSamePaneSessionStartWithoutNote() throws {
    let hooksDir = tempDir.appendingPathComponent("hooks-agy-clear-confirm").path
    let clearDir = tempDir.appendingPathComponent("clear-agy-clear-confirm").path
    let target = presence(id: "agy-t230", tool: .agy, state: .idle, paneId: "PANE-AGY-CLEAR")
    let env = ["ITERM_SESSION_ID": "w0t0p0:PANE-AGY-CLEAR"]
    let otherEnv = ["ITERM_SESSION_ID": "w0t0p0:PANE-OTHER"]

    var agyDeliverCalls = 0
    var sentText: String?
    let started = Date()

    let report = HaiyinCoordinator.deliverDirect(
      target: target,
      paneId: "PANE-AGY-CLEAR",
      text: "/clear",
      deadline: Date().addingTimeInterval(15),
      hooksDir: hooksDir,
      pendingClearDir: clearDir,
      agyDeliver: { _, _, _, _ in
        agyDeliverCalls += 1
        return HaiyinCoordinator.DeliveryReport(target: target.name, delivered: false, state: target.state, error: "不应调用")
      },
      sendLine: { paneId, text, _ in
        XCTAssertEqual(paneId, "PANE-AGY-CLEAR")
        sentText = text
        // 先写一条其他分屏的 SessionStart（不应误判），再写同分屏 SessionStart
        let other = try JSONSerialization.data(withJSONObject: [
          "hookEventName": "SessionStart",
          "conversationId": "conv-other"
        ])
        _ = HookStore.ingest(tool: .agy, stdinData: other, env: otherEnv, now: Date(), hooksDir: hooksDir)

        let same = try JSONSerialization.data(withJSONObject: [
          "hookEventName": "SessionStart",
          "conversationId": "conv-agy-new"
        ])
        _ = HookStore.ingest(tool: .agy, stdinData: same, env: env, now: Date(), hooksDir: hooksDir)
      }
    )

    let elapsed = Date().timeIntervalSince(started)
    XCTAssertEqual(agyDeliverCalls, 0)
    XCTAssertEqual(sentText, "/clear")
    XCTAssertTrue(report.delivered)
    XCTAssertNil(report.error)
    XCTAssertNil(report.note, "收到同分屏 SessionStart 应直接确认，无未核对提示")
    XCTAssertLessThan(elapsed, 1.0, "收到同分屏 SessionStart 应立刻返回")
  }

  func testAgyClearUsesShortWaitLimitAndReturnsDeliveredWithoutErrorWhenSilent() throws {
    XCTAssertEqual(HaiyinCoordinator.slashWaitLimit(for: .agy), 2.5)
    XCTAssertEqual(HaiyinCoordinator.slashWaitLimit(for: .claude), 12)
    XCTAssertEqual(HaiyinCoordinator.slashWaitLimit(for: .codex), 12)

    let hooksDir = tempDir.appendingPathComponent("hooks-agy-clear-silent").path
    let clearDir = tempDir.appendingPathComponent("clear-agy-clear-silent").path
    let target = presence(id: "agy-t230", tool: .agy, state: .idle, paneId: "PANE-AGY-SILENT")

    var agyDeliverCalls = 0
    var sendLineCalls = 0
    let started = Date()

    // 不传 slashWaitLimit，验证默认使用 agy 短等待上限（2.5 秒）而非 12 秒，且绝不报失败、不补回车
    let report = HaiyinCoordinator.deliverDirect(
      target: target,
      paneId: "PANE-AGY-SILENT",
      text: "/clear",
      deadline: Date().addingTimeInterval(20),
      hooksDir: hooksDir,
      pendingClearDir: clearDir,
      agyDeliver: { _, _, _, _ in
        agyDeliverCalls += 1
        return HaiyinCoordinator.DeliveryReport(target: target.name, delivered: false, state: target.state, error: "不应调用")
      },
      sendLine: { paneId, text, _ in
        XCTAssertEqual(paneId, "PANE-AGY-SILENT")
        XCTAssertEqual(text, "/clear")
        sendLineCalls += 1
      }
    )

    let elapsed = Date().timeIntervalSince(started)
    XCTAssertEqual(agyDeliverCalls, 0)
    XCTAssertEqual(sendLineCalls, 1)
    XCTAssertTrue(report.delivered, "短等待超时后仍应按已投递返回，不挂红气泡")
    XCTAssertNil(report.error)
    XCTAssertEqual(report.note, "斜杠命令不触发提交事件，已按回车，未核对")
    XCTAssertGreaterThanOrEqual(elapsed, 2.3, "应按默认 2.5 秒上限等待")
    XCTAssertLessThan(elapsed, 5.0, "不应干等 Claude/Codex 的 12 秒上限")
  }

  // MARK: - T232：AgyLog 会话提取、尾部读取与 agy /clear 日志确认 + HookStore 换绑

  func testAgyLogLatestConversationIdAndReadLogTail() throws {
    // 1. Streaming 优先于 Created，且取最后一条；自动去除尾部空白与括号附加信息
    let log1 = """
    I1225 18:00:01.000 100 chat.go:10] Created conversation conv-old-1 (backend=cascade)
    I1225 18:00:01.100 100 chat.go:20] Streaming conversation conv-old-1
    I1225 18:01:02.000 100 input_loop.go:145] HandleUserInput called with text: "Streaming conversation fake-from-user"
    I1225 18:02:03.000 100 chat.go:10] Created conversation conv-new-2 (backend=cascade)
    I1225 18:02:03.200 100 chat.go:20] Streaming conversation conv-new-2   \r
    """
    XCTAssertEqual(AgyLog.latestConversationId(logText: log1), "conv-new-2")

    // 2. 无 Streaming 时回退取最后一条 Created，并去掉括号与多余空白
    let log2 = """
    I1225 18:00:01.000 100 chat.go:10] Created conversation conv-a (backend=cascade)
    I1225 18:00:02.000 100 chat.go:10] Created conversation conv-b(backend=cascade)
    """
    XCTAssertEqual(AgyLog.latestConversationId(logText: log2), "conv-b")

    // 3. 空 ID 或纯括号不误认
    XCTAssertNil(AgyLog.latestConversationId(logText: "Streaming conversation   \nCreated conversation (backend=cascade)"))

    // 4. readLogTail：超大日志只读末尾、支持宽容 UTF-8 解码、空文件与不存在文件处理
    let missingPath = tempDir.appendingPathComponent("missing.log").path
    XCTAssertNil(AgyLog.readLogTail(at: missingPath))

    let emptyPath = tempDir.appendingPathComponent("empty.log").path
    FileManager.default.createFile(atPath: emptyPath, contents: Data())
    XCTAssertEqual(AgyLog.readLogTail(at: emptyPath), "")
    XCTAssertNil(AgyLog.readLogTail(at: emptyPath, maxBytes: 0))

    let largePath = tempDir.appendingPathComponent("large.log").path
    var data = Data(repeating: UInt8(ascii: "A"), count: 4096)
    // 夹杂一段非合法 UTF-8 字节验证宽容解码
    data.append(contentsOf: [0xFF, 0xFE, 0x0A])
    data.append(Data("I1225 18:05:00.000 100 chat.go:20] Streaming conversation conv-tail-999\n".utf8))
    try data.write(to: URL(fileURLWithPath: largePath))

    let tail = try XCTUnwrap(AgyLog.readLogTail(at: largePath, maxBytes: 256))
    XCTAssertLessThanOrEqual(tail.utf8.count, 300)
    XCTAssertEqual(AgyLog.latestConversationId(logText: tail), "conv-tail-999")

    // 5. DeliveryProbe.isResetSlashCommand
    for cmd in ["/clear", " /CLEAR ", "/new", "/reset"] {
      XCTAssertTrue(DeliveryProbe.isResetSlashCommand(cmd), "\(cmd) 应判为重置斜杠命令")
    }
    for nonReset in ["/compact", "/model", "/clear\n第二行", "/Users/a/b.png", "clear"] {
      XCTAssertFalse(DeliveryProbe.isResetSlashCommand(nonReset), "\(nonReset) 不应判为重置斜杠命令")
    }
  }

  func testAgyClearConfirmsViaLogTailAndRebindsHookStoreImmediately() throws {
    let hooksDir = tempDir.appendingPathComponent("hooks-agy-clear-log").path
    let clearDir = tempDir.appendingPathComponent("clear-agy-clear-log").path
    let logPath = tempDir.appendingPathComponent("cli-20261225.log").path
    let paneId = "PANE-AGY-LOG-CLEAR"
    let oldConvId = "11111111-1111-1111-1111-111111111111"
    let newConvId = "22222222-2222-2222-2222-222222222222"
    let oldBrainFile = tempDir.path + "/custom-agy/brain/\(oldConvId)/.system_generated/logs/transcript_full.jsonl"

    // 模拟旧会话已在 HookStore 落盘且绑定到该分屏（含旧 lastPrompt / lastReply）
    let env = ["HAIYIN_PANE_ID": paneId]
    let oldPre = try JSONSerialization.data(withJSONObject: [
      "hookEventName": "PreInvocation",
      "conversationId": oldConvId,
      "transcriptPath": oldBrainFile,
      "cwd": "/tmp/haiyin",
      "lastUserInput": "旧任务指令"
    ])
    _ = HookStore.ingest(tool: .agy, stdinData: oldPre, env: env, now: Date().addingTimeInterval(-10), hooksDir: hooksDir)
    let oldStop = try JSONSerialization.data(withJSONObject: [
      "hookEventName": "Stop",
      "conversationId": oldConvId,
      "transcriptPath": oldBrainFile,
      "cwd": "/tmp/haiyin",
      "lastAssistantMessage": "旧回复内容"
    ])
    _ = HookStore.ingest(tool: .agy, stdinData: oldStop, env: env, now: Date().addingTimeInterval(-5), hooksDir: hooksDir)

    // 发送前 agy 日志停留在旧会话
    try """
    I1225 18:00:01.000 100 chat.go:10] Created conversation \(oldConvId) (backend=cascade)
    I1225 18:00:01.050 100 chat.go:20] Streaming conversation \(oldConvId)
    """.write(toFile: logPath, atomically: true, encoding: .utf8)

    var target = presence(id: "agy-t232", tool: .agy, state: .done, paneId: paneId)
    target.conversationId = oldConvId
    target.sessionFile = oldBrainFile

    let started = Date()
    let report = HaiyinCoordinator.deliverDirect(
      target: target,
      paneId: paneId,
      text: "/clear",
      deadline: Date().addingTimeInterval(15),
      hooksDir: hooksDir,
      pendingClearDir: clearDir,
      sendLine: { _, _, _ in
        // 模拟 agy 后台立刻切新会话写日志（但不触发 SessionStart hook）
        let appended = """
        \nI1225 18:03:00.000 100 chat.go:5] Starting new conversation
        I1225 18:03:00.050 100 chat.go:10] Created conversation \(newConvId) (backend=cascade)
        I1225 18:03:00.080 100 chat.go:20] Streaming conversation \(newConvId)
        """
        if let handle = FileHandle(forWritingAtPath: logPath) {
          defer { try? handle.close() }
          _ = try? handle.seekToEnd()
          handle.write(Data(appended.utf8))
        }
      },
      findAgyLog: { _, _ in logPath }
    )

    let elapsed = Date().timeIntervalSince(started)
    XCTAssertTrue(report.delivered)
    XCTAssertNil(report.error)
    XCTAssertNil(report.note, "日志确认新会话后应直接确认，无未核对提示")
    XCTAssertEqual(report.state, .idle)
    XCTAssertLessThan(elapsed, 1.0, "日志出现新会话 ID 后应立刻返回")

    // 校验 HookStore 状态快照与 PaneBinding 均已换绑到新会话
    let states = HookStore().loadStates(hooksDir: hooksDir)
    let matched = try XCTUnwrap(HookStore.matchRecord(paneId: paneId, tool: .agy, processStartDate: nil, in: states))
    XCTAssertEqual(matched.sessionId, newConvId)
    XCTAssertEqual(matched.event, "SessionStart")
    XCTAssertEqual(matched.sessionSource, "clear")
    XCTAssertEqual(matched.state, .idle)
    XCTAssertEqual(matched.cwd, "/tmp/haiyin")
    XCTAssertNil(matched.lastPrompt)
    XCTAssertNil(matched.lastReply)
    XCTAssertEqual(
      matched.transcriptPath,
      tempDir.path + "/custom-agy/brain/\(newConvId)/.system_generated/logs/transcript_full.jsonl",
      "应沿用旧 sessionFile 的 brain 根目录构造新会话路径"
    )

    let bindingPath = HookStore.paneBindingFilePath(paneId: paneId, hooksDir: hooksDir)
    let bindingData = try XCTUnwrap(FileManager.default.contents(atPath: bindingPath))
    let binding = try JSONDecoder().decode(HookPaneSessionPolicy.PaneBinding.self, from: bindingData)
    XCTAssertEqual(binding.sessionId, newConvId)
    XCTAssertEqual(binding.state, .idle)
    XCTAssertEqual(binding.tool, .agy)
  }

  func testAgyResetFallsBackToDefaultBrainRootAndDegradesWhenNoNewConversationInLog() throws {
    let hooksDir = tempDir.appendingPathComponent("hooks-agy-reset-default").path
    let clearDir = tempDir.appendingPathComponent("clear-agy-reset-default").path
    let logPath = tempDir.appendingPathComponent("cli-default-root.log").path
    let paneId = "PANE-AGY-RESET-DEF"
    let oldConvId = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
    let newConvId = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"

    try "I1225 18:00:01.000 100 chat.go:20] Streaming conversation \(oldConvId)\n"
      .write(toFile: logPath, atomically: true, encoding: .utf8)

    let target = presence(id: "agy-t232-def", tool: .agy, state: .idle, paneId: paneId)

    // 场景 1：日志未变化 → 平滑降级，不写新 SessionStart、不报错
    let degraded = HaiyinCoordinator.deliverDirect(
      target: target,
      paneId: paneId,
      text: "/reset",
      deadline: Date().addingTimeInterval(15),
      hooksDir: hooksDir,
      pendingClearDir: clearDir,
      sendLine: { _, _, _ in },
      findAgyLog: { _, _ in logPath },
      slashWaitLimit: 0.08,
      slashPollInterval: 0.02
    )
    XCTAssertTrue(degraded.delivered)
    XCTAssertNil(degraded.error)
    XCTAssertEqual(degraded.note, "斜杠命令不触发提交事件，已按回车，未核对")
    XCTAssertTrue(HookStore().loadStates(hooksDir: hooksDir).isEmpty)

    // 场景 2：无 sessionFile 时 /new 确认新会话应回退到默认 ~/.gemini/antigravity-cli/brain/<id>/...
    let confirmed = HaiyinCoordinator.deliverDirect(
      target: target,
      paneId: paneId,
      text: "/new",
      deadline: Date().addingTimeInterval(15),
      hooksDir: hooksDir,
      pendingClearDir: clearDir,
      sendLine: { _, _, _ in
        let line = "I1225 18:04:00.000 100 chat.go:20] Streaming conversation \(newConvId)\n"
        if let handle = FileHandle(forWritingAtPath: logPath) {
          defer { try? handle.close() }
          _ = try? handle.seekToEnd()
          handle.write(Data(line.utf8))
        }
      },
      findAgyLog: { _, _ in logPath },
      slashWaitLimit: 1.0,
      slashPollInterval: 0.02
    )
    XCTAssertTrue(confirmed.delivered)
    XCTAssertNil(confirmed.note)
    XCTAssertEqual(confirmed.state, .idle)

    let states = HookStore().loadStates(hooksDir: hooksDir)
    let rec = try XCTUnwrap(HookStore.matchRecord(paneId: paneId, tool: .agy, processStartDate: nil, in: states))
    XCTAssertEqual(rec.sessionId, newConvId)
    XCTAssertEqual(
      rec.transcriptPath,
      NSHomeDirectory() + "/.gemini/antigravity-cli/brain/\(newConvId)/.system_generated/logs/transcript_full.jsonl"
    )
  }
}
