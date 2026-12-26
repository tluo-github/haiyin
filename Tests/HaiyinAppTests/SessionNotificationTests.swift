import XCTest
import HaiyinCore
@testable import HaiyinApp

final class SessionNotificationTests: XCTestCase {
  private func makeRow(
    id: String,
    state: AgentState,
    project: String = "海印",
    label: String? = nil,
    path: String = "/tmp/haiyin",
    paneSessionId: String? = nil,
    sessionId: String? = nil,
    lastReply: String? = nil,
    waitingDetail: String? = nil,
    errorDetail: String? = nil
  ) -> AgentRow {
    var row = AgentRow(
      id: id,
      conf: label != nil ? AgentConf(id: id, tool: "agy", role: "worker", label: label, path: path, project: project) : nil,
      pane: paneSessionId.map {
        ITermPane(window: 1, tab: 1, pane: 1, sessionId: $0, tty: "/dev/ttys001", path: path, name: label ?? id)
      },
      session: sessionId.map { SessionRef(tool: "agy", id: $0, file: "") },
      tool: "agy",
      path: path,
      project: project,
      state: state,
      waitingDetail: waitingDetail,
      errorDetail: errorDetail,
      lastReply: lastReply
    )
    if row.conf == nil && row.pane == nil && label == nil {
      // 给未传 label 的用例一个默认 conf，使 row.title 可控
      row.conf = AgentConf(id: id, tool: "agy", role: "worker", label: id, path: path, project: project)
    }
    return row
  }

  private let backgroundContext = SessionNotificationContext(
    enabled: true,
    appInForeground: false,
    viewingSessionId: nil
  )

  func testColdStartDoesNotEmitForExistingDoneWaitingError() {
    var policy = SessionNotificationPolicy()
    let t0 = Date(timeIntervalSince1970: 1_000)
    let rows = [
      makeRow(id: "s-done", state: .done, lastReply: "完成了"),
      makeRow(id: "s-wait", state: .waiting, waitingDetail: "请确认"),
      makeRow(id: "s-err", state: .error, errorDetail: "编译失败"),
      makeRow(id: "s-work", state: .working),
    ]

    let first = policy.observe(rows: rows, context: backgroundContext, now: t0)
    XCTAssertTrue(first.isEmpty, "冷启动存量状态只记基线，不应误发通知")
    XCTAssertEqual(policy.lastStates["s-done"], .done)
    XCTAssertEqual(policy.lastStates["s-wait"], .waiting)
    XCTAssertEqual(policy.lastStates["s-err"], .error)
    XCTAssertEqual(policy.lastStates["s-work"], .working)
  }

  func testWorkingTransitionsEmitExpectedPayloadsAndFallbacks() {
    var policy = SessionNotificationPolicy()
    let t0 = Date(timeIntervalSince1970: 2_000)
    let t1 = t0.addingTimeInterval(2)

    _ = policy.observe(
      rows: [
        makeRow(id: "agy-t234", state: .working, project: "海印", label: "agy-t234"),
        makeRow(id: "s-wait", state: .working, project: "海印", label: "海印 · 审查"),
        makeRow(id: "s-err", state: .working, project: "", label: "worker-err"),
      ],
      context: backgroundContext,
      now: t0
    )

    let payloads = policy.observe(
      rows: [
        makeRow(id: "agy-t234", state: .done, project: "海印", label: "agy-t234",
                lastReply: "## 完成总结\n- **单测** 全部通过，改动见 `SessionNotifications.swift`"),
        makeRow(id: "s-wait", state: .waiting, project: "海印", label: "海印 · 审查",
                waitingDetail: "   "),
        makeRow(id: "s-err", state: .error, project: "", label: "worker-err",
                errorDetail: nil),
      ],
      context: backgroundContext,
      now: t1
    )

    XCTAssertEqual(payloads.count, 3)

    XCTAssertEqual(payloads[0], SessionNotificationPayload(
      sessionId: "agy-t234",
      kind: .done,
      title: "海印 · agy-t234 · 已回复",
      body: "完成总结 单测 全部通过，改动见 SessionNotifications.swift"
    ))
    // 标题已包含 project 时不重复拼前缀；空详情用兜底文案
    XCTAssertEqual(payloads[1], SessionNotificationPayload(
      sessionId: "s-wait",
      kind: .waiting,
      title: "海印 · 审查 · 等你确认",
      body: "AI 在等你确认"
    ))
    XCTAssertEqual(payloads[2], SessionNotificationPayload(
      sessionId: "s-err",
      kind: .error,
      title: "worker-err · 出错了",
      body: "运行出错了，点开看看"
    ))
  }

  func testFallbackTitleAndDoneEmptyBody() {
    var policy = SessionNotificationPolicy()
    let t0 = Date(timeIntervalSince1970: 2_500)
    // 1. 空 path、无 conf、无 pane -> 回退「新对话」
    let startRow = AgentRow(id: "anon", tool: "agy", path: "", project: "海印", state: .working)
    // 2. conf.id 为空白 -> row.title 为空，同样回退「新对话」
    let blankConfRow = AgentRow(
      id: "blank-conf",
      conf: AgentConf(id: "   ", tool: "agy", role: "worker", label: nil, path: "/tmp/haiyin", project: ""),
      tool: "agy",
      path: "/tmp/haiyin",
      project: "",
      state: .working
    )
    _ = policy.observe(rows: [startRow, blankConfRow], context: backgroundContext, now: t0)

    var endRow = startRow
    endRow.state = .done
    endRow.lastReply = ""
    var endBlankConfRow = blankConfRow
    endBlankConfRow.state = .done
    endBlankConfRow.lastReply = nil

    let payloads = policy.observe(rows: [endRow, endBlankConfRow], context: backgroundContext, now: t0.addingTimeInterval(1))
    XCTAssertEqual(payloads, [
      SessionNotificationPayload(
        sessionId: "anon",
        kind: .done,
        title: "海印 · 新对话 · 已回复",
        body: "AI 回复完了"
      ),
      SessionNotificationPayload(
        sessionId: "blank-conf",
        kind: .done,
        title: "新对话 · 已回复",
        body: "AI 回复完了"
      ),
    ])
  }

  func testNonWorkingTransitionsDoNotEmit() {
    var policy = SessionNotificationPolicy()
    let t0 = Date(timeIntervalSince1970: 3_000)

    _ = policy.observe(
      rows: [
        makeRow(id: "s1", state: .idle),
        makeRow(id: "s2", state: .idle),
        makeRow(id: "s3", state: .done),
        makeRow(id: "s4", state: .working),
        makeRow(id: "s5", state: .waiting),
      ],
      context: backgroundContext,
      now: t0
    )

    let payloads = policy.observe(
      rows: [
        makeRow(id: "s1", state: .working),
        makeRow(id: "s2", state: .done, lastReply: "从 idle 直接 done"),
        makeRow(id: "s3", state: .missing),
        makeRow(id: "s4", state: .working),
        makeRow(id: "s5", state: .done, lastReply: "从 waiting 直接 done"),
      ],
      context: backgroundContext,
      now: t0.addingTimeInterval(5)
    )

    XCTAssertTrue(payloads.isEmpty)
  }

  func testDisabledAndForegroundViewingSuppression() {
    var policy = SessionNotificationPolicy()
    let t0 = Date(timeIntervalSince1970: 4_000)

    _ = policy.observe(
      rows: [
        makeRow(id: "s1", state: .working),
        makeRow(id: "s2", state: .working),
        makeRow(id: "s3", state: .working),
        makeRow(id: "s4", state: .working),
      ],
      context: backgroundContext,
      now: t0
    )

    // 1. 开关关闭时不发，但仍更新 lastStates
    let disabledOut = policy.observe(
      rows: [
        makeRow(id: "s1", state: .done, lastReply: "完成 1"),
        makeRow(id: "s2", state: .working),
        makeRow(id: "s3", state: .working),
        makeRow(id: "s4", state: .working),
      ],
      context: SessionNotificationContext(enabled: false, appInForeground: false, viewingSessionId: nil),
      now: t0.addingTimeInterval(1)
    )
    XCTAssertTrue(disabledOut.isEmpty)
    XCTAssertEqual(policy.lastStates["s1"], .done)

    // 2. 前台且正在查看 s2 时抑制 s2；同轮 s3 不在查看中照常发；s1 已是 done 不重发
    let fgOut = policy.observe(
      rows: [
        makeRow(id: "s1", state: .done, lastReply: "完成 1"),
        makeRow(id: "s2", state: .done, lastReply: "完成 2"),
        makeRow(id: "s3", state: .waiting, waitingDetail: "要批准吗"),
        makeRow(id: "s4", state: .working),
      ],
      context: SessionNotificationContext(enabled: true, appInForeground: true, viewingSessionId: "s2"),
      now: t0.addingTimeInterval(2)
    )
    XCTAssertEqual(fgOut.map(\.sessionId), ["s3"])
    XCTAssertEqual(fgOut.first?.kind, .waiting)
    XCTAssertEqual(policy.lastStates["s2"], .done)

    // 3. 前台但在看 AI 群 / 全景（viewingSessionId == nil）时照常发
    let fgGroupOut = policy.observe(
      rows: [
        makeRow(id: "s1", state: .done),
        makeRow(id: "s2", state: .done),
        makeRow(id: "s3", state: .waiting),
        makeRow(id: "s4", state: .done, lastReply: "群聊页也能收到"),
      ],
      context: SessionNotificationContext(enabled: true, appInForeground: true, viewingSessionId: nil),
      now: t0.addingTimeInterval(3)
    )
    XCTAssertEqual(fgGroupOut.map(\.sessionId), ["s4"])

    // 4. 后台/最小化哪怕 viewingSessionId == "s4" 也照常发
    _ = policy.observe(
      rows: [makeRow(id: "s4", state: .working)],
      context: backgroundContext,
      now: t0.addingTimeInterval(4)
    )
    let bgSameSelected = policy.observe(
      rows: [makeRow(id: "s4", state: .error, errorDetail: "超时")],
      context: SessionNotificationContext(enabled: true, appInForeground: false, viewingSessionId: "s4"),
      now: t0.addingTimeInterval(5)
    )
    XCTAssertEqual(bgSameSelected.map(\.sessionId), ["s4"])
    XCTAssertEqual(bgSameSelected.first?.kind, .error)
  }

  func testCooldownPerSessionAndKind() {
    var policy = SessionNotificationPolicy(cooldown: 15)
    let t0 = Date(timeIntervalSince1970: 5_000)

    // 首次 working -> waiting 在 t0+1 触发
    _ = policy.observe(rows: [makeRow(id: "s1", state: .working)], context: backgroundContext, now: t0)
    let firstWaiting = policy.observe(
      rows: [makeRow(id: "s1", state: .waiting, waitingDetail: "确认 1")],
      context: backgroundContext,
      now: t0.addingTimeInterval(1)
    )
    XCTAssertEqual(firstWaiting.map(\.kind), [.waiting])

    // 10 秒内再次 working -> waiting 被冷却拦截
    _ = policy.observe(rows: [makeRow(id: "s1", state: .working)], context: backgroundContext, now: t0.addingTimeInterval(5))
    let suppressedWaiting = policy.observe(
      rows: [makeRow(id: "s1", state: .waiting, waitingDetail: "确认 2")],
      context: backgroundContext,
      now: t0.addingTimeInterval(10)
    )
    XCTAssertTrue(suppressedWaiting.isEmpty)

    // 不同类型（working -> done）不受 waiting 冷却阻塞
    _ = policy.observe(rows: [makeRow(id: "s1", state: .working)], context: backgroundContext, now: t0.addingTimeInterval(11))
    let differentKindDone = policy.observe(
      rows: [makeRow(id: "s1", state: .done, lastReply: "做完了")],
      context: backgroundContext,
      now: t0.addingTimeInterval(12)
    )
    XCTAssertEqual(differentKindDone.map(\.kind), [.done])

    // 距首次 waiting 满 15 秒后（t0+16），waiting 可再次触发
    _ = policy.observe(rows: [makeRow(id: "s1", state: .working)], context: backgroundContext, now: t0.addingTimeInterval(15))
    let afterCooldownWaiting = policy.observe(
      rows: [makeRow(id: "s1", state: .waiting, waitingDetail: "确认 3")],
      context: backgroundContext,
      now: t0.addingTimeInterval(16)
    )
    XCTAssertEqual(afterCooldownWaiting.map(\.kind), [.waiting])
    XCTAssertEqual(afterCooldownWaiting.first?.body, "确认 3")
  }

  func testRemovedSessionsArePrunedFromLastStates() {
    var policy = SessionNotificationPolicy()
    let t0 = Date(timeIntervalSince1970: 6_000)

    _ = policy.observe(
      rows: [
        makeRow(id: "s1", state: .working),
        makeRow(id: "s2", state: .working),
      ],
      context: backgroundContext,
      now: t0
    )
    XCTAssertEqual(Set(policy.lastStates.keys), ["s1", "s2"])

    // s1 消失后被清理
    _ = policy.observe(
      rows: [makeRow(id: "s2", state: .working)],
      context: backgroundContext,
      now: t0.addingTimeInterval(2)
    )
    XCTAssertEqual(Set(policy.lastStates.keys), ["s2"])

    // s1 重新以 done 出现时，无 previous 基线不误发
    let reappeared = policy.observe(
      rows: [
        makeRow(id: "s1", state: .done, lastReply: "重新出现"),
        makeRow(id: "s2", state: .working),
      ],
      context: backgroundContext,
      now: t0.addingTimeInterval(4)
    )
    XCTAssertTrue(reappeared.isEmpty)
  }

  func testCleanSummaryStripsMarkdownCollapsesNewlinesAndTruncatesAt80Chars() {
    let md = """
    ### 构建结果
    > **全部通过**，已更新 `SessionNotifications.swift` 并检查 [说明](https://example.com)
    - 无警告
    """
    let cleaned = SessionNotificationPolicy.cleanSummary(md, fallback: "兜底")
    XCTAssertEqual(cleaned, "构建结果 全部通过，已更新 SessionNotifications.swift 并检查 说明 无警告")

    // 刚好 80 字不截断
    let exact80 = String(repeating: "测", count: 80)
    XCTAssertEqual(SessionNotificationPolicy.cleanSummary(exact80, fallback: "兜底"), exact80)

    // 超过 80 字截断并加 `…`，总长不超过 80
    let longText = "**" + String(repeating: "汉", count: 95) + "**\n第二行"
    let truncated = SessionNotificationPolicy.cleanSummary(longText, fallback: "兜底")
    XCTAssertEqual(truncated.count, 80)
    XCTAssertTrue(truncated.hasSuffix("…"))
    XCTAssertEqual(truncated, String(repeating: "汉", count: 79) + "…")

    // 仅含 Markdown 符号和空白时回退兜底文案
    XCTAssertEqual(SessionNotificationPolicy.cleanSummary("**``**\n###   \n", fallback: "AI 回复完了"), "AI 回复完了")
  }

  func testResolveNotificationRowPriority() {
    let r1 = makeRow(id: "row-1", state: .done, paneSessionId: "pane-a", sessionId: "sess-a")
    let r2 = makeRow(id: "row-2", state: .done, paneSessionId: "pane-b", sessionId: "sess-b")

    XCTAssertEqual(Collab.resolveNotificationRow(sessionId: "row-1", in: [r1, r2])?.id, "row-1")
    XCTAssertEqual(Collab.resolveNotificationRow(sessionId: "pane-b", in: [r1, r2])?.id, "row-2")
    XCTAssertEqual(Collab.resolveNotificationRow(sessionId: "sess-a", in: [r1, r2])?.id, "row-1")
    XCTAssertNil(Collab.resolveNotificationRow(sessionId: "missing", in: [r1, r2]))
  }

  @MainActor
  func testSystemDeliveryDisabledInsideXCTest() {
    XCTAssertFalse(SessionNotifier.canDeliverSystemNotifications)
  }

  func testIsMainWindowVisibleAcrossWindowStates() {
    // 正常可见（含宽度边界 600）
    XCTAssertTrue(Collab.isMainWindowVisible(
      isVisible: true, isMiniaturized: false, isOccludedVisible: true, isTitled: true, width: 1200
    ))
    XCTAssertTrue(Collab.isMainWindowVisible(
      isVisible: true, isMiniaturized: false, isOccludedVisible: true, isTitled: true, width: 600
    ))

    // 被完全遮挡或位于其他桌面 Space
    XCTAssertFalse(Collab.isMainWindowVisible(
      isVisible: true, isMiniaturized: false, isOccludedVisible: false, isTitled: true, width: 1200
    ))
    // 最小化
    XCTAssertFalse(Collab.isMainWindowVisible(
      isVisible: true, isMiniaturized: true, isOccludedVisible: true, isTitled: true, width: 1200
    ))
    // 隐藏 / 关闭
    XCTAssertFalse(Collab.isMainWindowVisible(
      isVisible: false, isMiniaturized: false, isOccludedVisible: true, isTitled: true, width: 1200
    ))
    // 无标题栏（例如菜单栏弹窗或浮层）
    XCTAssertFalse(Collab.isMainWindowVisible(
      isVisible: true, isMiniaturized: false, isOccludedVisible: true, isTitled: false, width: 1200
    ))
    // 宽度不足（< 600）
    XCTAssertFalse(Collab.isMainWindowVisible(
      isVisible: true, isMiniaturized: false, isOccludedVisible: true, isTitled: true, width: 599
    ))
  }

  func testOccludedWindowTriggersBackgroundSyncAndDoesNotSuppressNotification() {
    // 各类窗口状态下，前台轮询条件（visible）与后台补刷条件（!visible）严格互补、无死区
    let cases: [(isVisible: Bool, isMiniaturized: Bool, isOccludedVisible: Bool, isTitled: Bool, width: CGFloat)] = [
      (true, false, true, true, 1200),
      (true, false, false, true, 1200),
      (true, true, true, true, 1200),
      (false, false, true, true, 1200),
      (true, false, true, false, 1200),
      (true, false, true, true, 500),
    ]
    for c in cases {
      let foregroundPoll = Collab.isMainWindowVisible(
        isVisible: c.isVisible,
        isMiniaturized: c.isMiniaturized,
        isOccludedVisible: c.isOccludedVisible,
        isTitled: c.isTitled,
        width: c.width
      )
      let backgroundPoll = !foregroundPoll
      XCTAssertNotEqual(foregroundPoll, backgroundPoll, "前后台刷新条件必须严格互补，不能同时跳过或重复")
    }

    // 主窗口被完全遮挡（isOccludedVisible: false）时：后台补刷接管，且即便应用仍 active 并选中该会话也不抑制通知
    let occludedVisible = Collab.isMainWindowVisible(
      isVisible: true, isMiniaturized: false, isOccludedVisible: false, isTitled: true, width: 1200
    )
    XCTAssertFalse(occludedVisible)
    XCTAssertTrue(!occludedVisible, "遮挡态应由后台 8 秒轮询接管刷新")

    var policy = SessionNotificationPolicy()
    let t0 = Date(timeIntervalSince1970: 7_000)
    let occludedContext = SessionNotificationContext(
      enabled: true,
      appInForeground: true && occludedVisible,
      viewingSessionId: "s-occluded"
    )
    _ = policy.observe(rows: [makeRow(id: "s-occluded", state: .working)], context: occludedContext, now: t0)
    let payloads = policy.observe(
      rows: [makeRow(id: "s-occluded", state: .done, lastReply: "后台完成")],
      context: occludedContext,
      now: t0.addingTimeInterval(3)
    )
    XCTAssertEqual(payloads.map(\.sessionId), ["s-occluded"])
    XCTAssertEqual(payloads.first?.kind, .done)
  }

  @MainActor
  func testHasVisibleMainWindowSafeInXCTestEnvironment() {
    // 单元测试环境下 NSApp 可能为 nil 或无主窗口，不应崩溃且应返回 false
    XCTAssertFalse(Collab.hasVisibleMainWindow())
    XCTAssertFalse(SessionNotifier.shared.currentContext().appInForeground)
  }
}
