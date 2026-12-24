import XCTest
import HaiyinCore
@testable import HaiyinApp

final class SessionSidebarTests: XCTestCase {
  private func row(_ id: String, _ state: AgentState, _ time: TimeInterval?,
                   project: String = "haiyin") -> AgentRow {
    AgentRow(id: id, tool: "codex", path: "", project: project,
             since: time.map { Date(timeIntervalSince1970: $0) }, state: state)
  }

  /// 模拟真实数据：started 与 modified 都是会话文件 mtime，只有 created 不变
  private func session(created: TimeInterval?, modified: TimeInterval) -> SessionRef {
    let mod = Date(timeIntervalSince1970: modified)
    return SessionRef(tool: "codex", id: UUID().uuidString, file: "",
                      started: mod, modified: mod,
                      created: created.map { Date(timeIntervalSince1970: $0) })
  }

  private func online(_ id: String, created: TimeInterval?, modified: TimeInterval,
                      project: String = "haiyin") -> AgentRow {
    var r = row(id, .working, modified, project: project)
    r.session = session(created: created, modified: modified)
    return r
  }

  func testOnlineByCreatedThenOfflineByActivityWithStableTies() {
    var oldOffline = row("离线", .missing, 1)
    oldOffline.session = session(created: 1, modified: 6)
    var statsOnly = row("统计开始", .idle, 50)
    statsOnly.session = session(created: nil, modified: 50)
    statsOnly.session?.stats = SessionStats(startedAt: Date(timeIntervalSince1970: 2))
    let rows = [row("未知时间", .missing, nil), oldOffline,
                online("工作中", created: 3, modified: 90),
                row("离线新", .missing, 7),
                online("同时间", created: 3, modified: 80),
                statsOnly, row("在线无会话", .idle, 99)]
    // 在线按创建时间倒序（缺则 stats.startedAt，同键按 id），离线按最后活动倒序，时间都缺的排最后
    XCTAssertEqual(rows.sorted(by: AgentRow.sidebarOrder).map(\.id),
                   ["同时间", "工作中", "统计开始", "在线无会话", "离线新", "离线", "未知时间"])
  }

  func testOnlineOrderStableWhenActivitySwaps() {
    // started / modified / since 都随新消息变，created 不变
    let a1 = online("A", created: 10, modified: 20), b1 = online("B", created: 5, modified: 30)
    XCTAssertEqual([b1, a1].sorted(by: AgentRow.sidebarOrder).map(\.id), ["A", "B"])
    let a2 = online("A", created: 10, modified: 40), b2 = online("B", created: 5, modified: 35)
    XCTAssertEqual([b2, a2].sorted(by: AgentRow.sidebarOrder).map(\.id), ["A", "B"])
    let a3 = online("A", created: 10, modified: 41), b3 = online("B", created: 5, modified: 60)
    XCTAssertEqual([a3, b3].sorted(by: AgentRow.sidebarOrder).map(\.id), ["A", "B"])
  }

  func testOnlineBrainFirst() {
    var brain = AgentRow(id: "大脑", tool: "claude", path: "", project: "haiyin",
                         since: Date(timeIntervalSince1970: 1), state: .idle)
    brain.conf = AgentConf(id: "大脑", tool: "claude", role: "brain", path: "")
    brain.session = session(created: 1, modified: 1)
    let worker = online("工人", created: 9, modified: 9)
    XCTAssertTrue(brain.isBrain)
    XCTAssertEqual([worker, brain].sorted(by: AgentRow.sidebarOrder).map(\.id), ["大脑", "工人"])
    brain.state = .missing
    XCTAssertEqual([brain, worker].sorted(by: AgentRow.sidebarOrder).map(\.id), ["工人", "大脑"])
  }

  func testProjectOrderAlphabeticalAndPinyin() {
    let names = [
      "zhiyue": "指月",
      "haiyin": "海印",
      "yunpan": "云盘",
      "zhiliang": "知量",
      "wechatkb": "微信流",
    ]
    let input = ["zhiyue", "wechatkb", "zhiliang", "haiyin", "yunpan"]
    // 拼音顺序：海印(haiyin) < 微信流(weixinliu) < 云盘(yunpan) < 知量(zhiliang) < 指月(zhiyue)
    XCTAssertEqual(
      CollabLiveView.projectOrder(input, manual: [], displayName: { names[$0] ?? $0 }),
      ["haiyin", "wechatkb", "yunpan", "zhiliang", "zhiyue"]
    )
    // 无中文名时按原名字母顺序（不区分大小写）
    XCTAssertEqual(
      CollabLiveView.projectOrder(["zeta", "Alpha", "beta"], manual: [], displayName: { $0 }),
      ["Alpha", "beta", "zeta"]
    )
  }

  func testProjectOrderManualPrecedenceAndFallback() {
    let names = [
      "haiyin": "海印",
      "wechatkb": "微信流",
      "zhiliang": "知量",
      "zhiyue": "指月",
      "yunpan": "云盘",
    ]
    let current = ["haiyin", "wechatkb", "zhiliang", "zhiyue", "yunpan"]
    // 手工列表优先，列表中不存在的名字（"deleted-proj"）被忽略，未在手工列表里的新工作区按拼音排在后面
    let ordered = CollabLiveView.projectOrder(
      current,
      manual: ["zhiyue", "deleted-proj", "haiyin"],
      displayName: { names[$0] ?? $0 }
    )
    XCTAssertEqual(ordered, ["zhiyue", "haiyin", "wechatkb", "yunpan", "zhiliang"])
  }

  func testHiddenProjectsExcludedEvenWithOnlineSessions() {
    let rows = [online("A", created: 1, modified: 2, project: "zaiyinwen-audio"),
                online("B", created: 1, modified: 2, project: "haiyin")]
    let visible = CollabLiveView.sidebarVisibleProjects(
      active: rows.map(\.project),
      remembered: ["zaiyinwen-audio", "zhiliang", "zaiyinwen-wangpan"],
      hidden: ["zaiyinwen-audio", "zaiyinwen-wangpan"]
    )
    XCTAssertEqual(visible.sorted(), ["haiyin", "zhiliang"])
  }

  func testIndependentPages() {
    var pages = SessionPages()
    let group = SessionPages.Group.project("海印")
    XCTAssertEqual(pages.limit(for: group, online: 0), 0)
    XCTAssertEqual(pages.limit(for: group, online: 2), 2)
    XCTAssertEqual(pages.limit(for: group, online: 7), 7)
    pages.loadMore(group)
    XCTAssertEqual(pages.limit(for: group, online: 2), 7)
    XCTAssertEqual(pages.limit(for: group, online: 7), 12)
    pages.loadMore(group)
    XCTAssertEqual(pages.limit(for: group, online: 2), 12)
    // 不同分组互不影响
    XCTAssertEqual(pages.limit(for: .project("知量"), online: 0), 0)
  }

  func testDefaultShowsOnlyOnlineAndLoadsMoreByFive() {
    var pages = SessionPages()
    let group = SessionPages.Group.project("海印")
    // 在线 2 条 + 离线 20 条：默认只显示 2 条在线，剩余 20 条
    let onlineRows = (1...2).map { online("on-\($0)", created: TimeInterval(200 - $0), modified: 200) }
    let offlineRows = (1...20).map { row("off-\($0)", .missing, TimeInterval(100 - $0)) }
    let rows = (onlineRows + offlineRows).sorted(by: AgentRow.sidebarOrder)

    let page1 = pages.slice(rows, group: group)
    XCTAssertEqual(page1.visible.map(\.id), ["on-1", "on-2"])
    XCTAssertEqual(page1.remaining, 20)

    // 加载更多一次：多显示 5 条离线 → 7 条，剩余 15 条
    pages.loadMore(group)
    let page2 = pages.slice(rows, group: group)
    XCTAssertEqual(page2.visible.count, 7)
    XCTAssertEqual(page2.visible.last?.id, "off-5")
    XCTAssertEqual(page2.remaining, 15)

    // 再加载更多一次：12 条，剩余 10 条
    pages.loadMore(group)
    let page3 = pages.slice(rows, group: group)
    XCTAssertEqual(page3.visible.count, 12)
    XCTAssertEqual(page3.visible.last?.id, "off-10")
    XCTAssertEqual(page3.remaining, 10)
  }

  func testAllOfflineShowsZeroInitiallyAndLoadsMoreByFive() {
    var pages = SessionPages()
    let group = SessionPages.Group.project("海印")
    // 全是离线 8 条：默认显示 0 条，剩余 8 条
    let rows = (1...8).map { row("off-\($0)", .missing, TimeInterval(100 - $0)) }
      .sorted(by: AgentRow.sidebarOrder)

    let page1 = pages.slice(rows, group: group)
    XCTAssertTrue(page1.visible.isEmpty)
    XCTAssertEqual(page1.remaining, 8)

    // 加载更多一次：显示 5 条，剩余 3 条
    pages.loadMore(group)
    let page2 = pages.slice(rows, group: group)
    XCTAssertEqual(page2.visible.map(\.id), ["off-1", "off-2", "off-3", "off-4", "off-5"])
    XCTAssertEqual(page2.remaining, 3)

    // 再加载更多一次：全部 8 条，剩余 0
    pages.loadMore(group)
    let page3 = pages.slice(rows, group: group)
    XCTAssertEqual(page3.visible.count, 8)
    XCTAssertEqual(page3.remaining, 0)
  }

  func testEmptyGroupShowsNothing() {
    let pages = SessionPages()
    let slice = pages.slice([], group: .project("海印"))
    XCTAssertTrue(slice.visible.isEmpty)
    XCTAssertEqual(slice.remaining, 0)
  }

  func testMoreThanFiveOnlineShowsAllOnlineWithoutOfflineBackfill() {
    var pages = SessionPages()
    let group = SessionPages.Group.project("海印")
    // 在线 7 条 + 离线 12 条：首屏 7 条全显示，离线一条不补，剩余 12 条
    let onlineRows = (1...7).map { online("on-\($0)", created: TimeInterval(200 - $0), modified: 200) }
    let offlineRows = (1...12).map { row("off-\($0)", .missing, TimeInterval(100 - $0)) }
    let rows = (onlineRows + offlineRows).sorted(by: AgentRow.sidebarOrder)

    let page1 = pages.slice(rows, group: group)
    XCTAssertEqual(page1.visible.count, 7)
    XCTAssertTrue(page1.visible.allSatisfy { $0.state != .missing })
    XCTAssertEqual(page1.remaining, 12)

    // 加载更多一次：再多显示 5 条离线 → 12 条，剩余 7 条
    pages.loadMore(group)
    let page2 = pages.slice(rows, group: group)
    XCTAssertEqual(page2.visible.count, 12)
    XCTAssertEqual(page2.visible.last?.id, "off-5")
    XCTAssertEqual(page2.remaining, 7)
  }

  // MARK: - T112 离线可移除、在线无移除 & 忽略旧配置 hiddenSessionKeys

  func testCanRemoveFromListOnlyForOfflineRegisteredRows() {
    let conf = AgentConf(id: "claude-haiyin", tool: "claude", role: "brain", path: "/tmp/haiyin")

    var offlineRegistered = row("claude-haiyin", .missing, 10)
    offlineRegistered.conf = conf
    XCTAssertTrue(offlineRegistered.canRemoveFromList)

    let offlineUnregistered = row("temp-shell", .missing, 10)
    XCTAssertFalse(offlineUnregistered.canRemoveFromList)

    let onlineStates: [AgentState] = [.working, .waiting, .done, .idle, .error, .unknown]
    for st in onlineStates {
      var onlineRegistered = row("claude-haiyin", st, 10)
      onlineRegistered.conf = conf
      XCTAssertFalse(onlineRegistered.canRemoveFromList, "在线已登记（\(st)）不应显示从列表移除")

      let onlineUnregistered = row("temp-worker", st, 10)
      XCTAssertFalse(onlineUnregistered.canRemoveFromList, "在线未登记（\(st)）不应显示从列表移除")
    }
  }

  func testDecodeLegacyConfigIgnoresHiddenSessionKeys() throws {
    let legacyJSON = """
    {
      "defaultTool": "claude",
      "onlyShowConfiguredWorkspaces": false,
      "hiddenSessionKeys": ["LEGACY-PANE-1", "claude-haiyin"]
    }
    """
    let decoded = try JSONDecoder().decode(HaiyinConfig.self, from: Data(legacyJSON.utf8))
    XCTAssertEqual(decoded.defaultTool, "claude")
    XCTAssertFalse(decoded.onlyShowConfiguredWorkspaces)
    XCTAssertEqual(decoded.sidebarProjects, [])
    XCTAssertEqual(decoded.sidebarOrder, [])
  }

  func testSidebarConfigRoundTrip() throws {
    var cfg = HaiyinConfig()
    cfg.sidebarProjects = ["haiyin", "zhiliang"]
    cfg.sidebarOrder = ["zhiliang", "haiyin"]
    let data = try JSONEncoder().encode(cfg)
    let decoded = try JSONDecoder().decode(HaiyinConfig.self, from: data)
    XCTAssertEqual(decoded.sidebarProjects, ["haiyin", "zhiliang"])
    XCTAssertEqual(decoded.sidebarOrder, ["zhiliang", "haiyin"])
  }

  // MARK: - T212 / T214 工作区活跃胶囊、静止压淡与战时筛选

  func testProjectActivityBadgePriorityAndLabels() {
    // 优先级：error > waiting > online > nil
    let err = ProjectActivityBadge.make(
      errorCount: 2, waitingCount: 3, workingCount: 4, doneCount: 1, onlineCount: 10
    )
    XCTAssertEqual(err, ProjectActivityBadge(kind: .error, count: 2))
    XCTAssertEqual(err?.text, "2 出错")
    XCTAssertEqual(err?.color, AgentState.error.color)
    XCTAssertEqual(err?.isPulsing, false)

    let waiting = ProjectActivityBadge.make(
      errorCount: 0, waitingCount: 1, workingCount: 5, doneCount: 1, onlineCount: 7
    )
    XCTAssertEqual(waiting, ProjectActivityBadge(kind: .waiting, count: 1))
    XCTAssertEqual(waiting?.text, "1 等回复")
    XCTAssertEqual(waiting?.color, AgentState.waiting.color)
    XCTAssertEqual(waiting?.isPulsing, false)

    // 有在跑会话：文案「N 在线」，统一绿色并保留脉冲
    let workingOnline = ProjectActivityBadge.make(
      errorCount: 0, waitingCount: 0, workingCount: 2, doneCount: 1, onlineCount: 4
    )
    XCTAssertEqual(workingOnline, ProjectActivityBadge(kind: .online(hasWorking: true, hasDone: true), count: 4))
    XCTAssertEqual(workingOnline?.text, "4 在线")
    XCTAssertEqual(workingOnline?.color, AgentState.done.color)
    XCTAssertEqual(workingOnline?.isPulsing, true)

    // 无在跑、有 done：文案仍为「N 在线」，绿色静点（不随单轮结束消失）
    let doneOnline = ProjectActivityBadge.make(
      errorCount: 0, waitingCount: 0, workingCount: 0, doneCount: 2, onlineCount: 3
    )
    XCTAssertEqual(doneOnline, ProjectActivityBadge(kind: .online(hasWorking: false, hasDone: true), count: 3))
    XCTAssertEqual(doneOnline?.text, "3 在线")
    XCTAssertEqual(doneOnline?.color, AgentState.done.color)
    XCTAssertEqual(doneOnline?.isPulsing, false)

    // 纯 idle 在线：文案仍为「N 在线」，统一绿色静点
    let idleOnline = ProjectActivityBadge.make(
      errorCount: 0, waitingCount: 0, workingCount: 0, onlineCount: 2
    )
    XCTAssertEqual(idleOnline, ProjectActivityBadge(kind: .online(hasWorking: false, hasDone: false), count: 2))
    XCTAssertEqual(idleOnline?.text, "2 在线")
    XCTAssertEqual(idleOnline?.color, AgentState.done.color)
    XCTAssertEqual(idleOnline?.isPulsing, false)

    // 无在线会话返回 nil
    XCTAssertNil(ProjectActivityBadge.make(errorCount: 0, waitingCount: 0, workingCount: 0, onlineCount: 0))
  }

  func testQuietWorkspaceDimmingOnlyWhenNoOnlineSessions() {
    // 无在线会话（含纯离线工作区）才压淡
    XCTAssertTrue(ProjectActivityBadge.isQuietWorkspace(onlineCount: 0))
    // 哪怕只有 1 条 done 或 idle 的在线会话也不压淡
    let doneOnly = [row("done-1", .done, 10)]
    let idleOnly = [row("idle-1", .idle, 10)]
    let offlineOnly = [row("off-1", .missing, 10)]
    XCTAssertFalse(ProjectActivityBadge.isQuietWorkspace(onlineCount: doneOnly.filter { $0.state != .missing }.count))
    XCTAssertFalse(ProjectActivityBadge.isQuietWorkspace(onlineCount: idleOnly.filter { $0.state != .missing }.count))
    XCTAssertTrue(ProjectActivityBadge.isQuietWorkspace(onlineCount: offlineOnly.filter { $0.state != .missing }.count))
  }

  func testFilterSidebarProjectsKeepsFixedOrderAndFiltersByState() {
    // 固定工作区顺序故意与活跃状态交错，验证筛选后严格保持相对顺序不重排
    let fixedOrder = ["alpha", "beta", "gamma", "delta", "epsilon", "zeta", "eta"]
    let groups: [String: [AgentRow]] = [
      "alpha": [row("a-off", .missing, 1, project: "alpha")],
      "beta": [row("b-work", .working, 2, project: "beta"), row("b-idle", .idle, 1, project: "beta")],
      "gamma": [row("g-wait", .waiting, 3, project: "gamma")],
      "delta": [row("d-done", .done, 4, project: "delta")],
      "epsilon": [row("e-err", .error, 5, project: "epsilon"), row("e-work", .working, 4, project: "epsilon")],
      "zeta": [row("z-idle", .idle, 6, project: "zeta")],
      "eta": [row("h-off", .missing, 7, project: "eta")],
    ]

    XCTAssertEqual(
      CollabView.filterSidebarProjects(fixedOrder, groups: groups, filter: .all),
      fixedOrder
    )
    // .online 保留全部含在线会话的工作区（working/waiting/done/error/idle），排除纯离线 alpha / eta，顺序不变
    XCTAssertEqual(
      CollabView.filterSidebarProjects(fixedOrder, groups: groups, filter: .online),
      ["beta", "gamma", "delta", "epsilon", "zeta"]
    )
    XCTAssertEqual(
      CollabView.filterSidebarProjects(fixedOrder, groups: groups, filter: .waiting),
      ["gamma"]
    )
    XCTAssertEqual(
      CollabView.filterSidebarProjects(fixedOrder, groups: groups, filter: .error),
      ["epsilon"]
    )

    // 非工作区其他会话同步支持 .online / .waiting / .error 筛选
    let miscRows = [
      row("m-off", .missing, 1, project: ""),
      row("m-idle", .idle, 2, project: ""),
      row("m-work", .working, 3, project: ""),
      row("m-wait", .waiting, 4, project: ""),
      row("m-err", .error, 5, project: ""),
    ]
    XCTAssertEqual(
      CollabView.filterMiscRows(miscRows, filter: .all).map(\.id),
      ["m-off", "m-idle", "m-work", "m-wait", "m-err"]
    )
    XCTAssertEqual(
      CollabView.filterMiscRows(miscRows, filter: .online).map(\.id),
      ["m-idle", "m-work", "m-wait", "m-err"]
    )
    XCTAssertEqual(
      CollabView.filterMiscRows(miscRows, filter: .waiting).map(\.id),
      ["m-wait"]
    )
    XCTAssertEqual(
      CollabView.filterMiscRows(miscRows, filter: .error).map(\.id),
      ["m-err"]
    )

    // 计数归零时返回空数组（触发空态与返回全部按钮）
    let offlineOnlyGroups: [String: [AgentRow]] = [
      "alpha": [row("a-off", .missing, 1, project: "alpha")],
      "eta": [row("h-off", .missing, 7, project: "eta")],
    ]
    XCTAssertEqual(
      CollabView.filterSidebarProjects(fixedOrder, groups: offlineOnlyGroups, filter: .online),
      []
    )
    let noErrorsGroups = groups.filter { $0.key != "epsilon" }
    XCTAssertEqual(
      CollabView.filterSidebarProjects(fixedOrder, groups: noErrorsGroups, filter: .error),
      []
    )
  }

  // MARK: - T216 在线会话关闭策略（SessionClosePolicy）

  private func onlinePaneRow(
    id: String = "worker-1",
    state: AgentState,
    role: String? = "worker",
    unrecognized: Bool = false,
    sessionId: String? = "PANE-001"
  ) -> AgentRow {
    var r = AgentRow(
      id: id,
      tool: "codex",
      path: "/tmp/demo",
      project: "haiyin",
      state: state,
      unrecognized: unrecognized
    )
    if let role {
      r.conf = AgentConf(id: id, tool: "codex", role: role, path: "/tmp/demo", project: "haiyin")
    }
    if let sessionId {
      r.pane = ITermPane(
        window: 1, tab: 1, pane: 1,
        sessionId: sessionId,
        tty: "/dev/ttys010",
        path: "/tmp/demo",
        name: id
      )
    }
    return r
  }

  func testSessionClosePolicyOfflineCannotClose() {
    let offline = onlinePaneRow(id: "off-1", state: .missing, sessionId: nil)
    XCTAssertFalse(SessionClosePolicy.canClose(offline))
    XCTAssertNil(SessionClosePolicy.confirmation(for: offline))

    // 即使 state 非 missing，无有效 paneSessionId 也不可关闭
    let emptySid = onlinePaneRow(id: "empty-sid", state: .idle, sessionId: "")
    XCTAssertFalse(SessionClosePolicy.canClose(emptySid))
    XCTAssertNil(SessionClosePolicy.confirmation(for: emptySid))
  }

  func testSessionClosePolicyDirectCloseForDoneIdleErrorNonBrain() {
    for st in [AgentState.done, .idle, .error] {
      let r = onlinePaneRow(id: "w-\(st.rawValue)", state: st, role: "worker", unrecognized: false)
      XCTAssertTrue(SessionClosePolicy.canClose(r), "\(st) 在线非大脑应可关闭")
      XCTAssertNil(SessionClosePolicy.confirmation(for: r), "\(st) 在线非大脑且已接入应免确认直接关闭")
    }
  }

  func testSessionClosePolicyRequiresConfirmationForBrainWorkingWaitingUnrecognized() {
    // 1. 调度大脑：即使处于 done / idle / error 也必须弹确认框
    for st in [AgentState.done, .idle, .error, .working, .waiting] {
      let brain = onlinePaneRow(id: "brain-1", state: st, role: "brain")
      XCTAssertTrue(SessionClosePolicy.canClose(brain))
      let confirm = SessionClosePolicy.confirmation(for: brain)
      XCTAssertNotNil(confirm, "大脑分屏（\(st)）必须弹确认框")
      XCTAssertTrue(confirm?.message.contains("大脑") == true)
      XCTAssertTrue(confirm?.message.contains("保留历史") == true)
    }

    // 2. working 必弹确认框
    let working = onlinePaneRow(id: "w-work", state: .working, role: "worker")
    let workingConfirm = SessionClosePolicy.confirmation(for: working)
    XCTAssertNotNil(workingConfirm)
    XCTAssertTrue(workingConfirm?.message.contains("运行") == true)

    // 3. waiting 必弹确认框
    let waiting = onlinePaneRow(id: "w-wait", state: .waiting, role: "worker")
    let waitingConfirm = SessionClosePolicy.confirmation(for: waiting)
    XCTAssertNotNil(waitingConfirm)
    XCTAssertTrue(waitingConfirm?.message.contains("等待") == true)

    // 4. 未接入 hooks 必弹确认框（即使 state 为 idle/done）
    let unhooked = onlinePaneRow(id: "w-unhooked", state: .idle, role: "worker", unrecognized: true)
    let unhookedConfirm = SessionClosePolicy.confirmation(for: unhooked)
    XCTAssertNotNil(unhookedConfirm)
    XCTAssertTrue(unhookedConfirm?.message.contains("hooks") == true)
  }
}
