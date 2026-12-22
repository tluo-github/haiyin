import XCTest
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
}
