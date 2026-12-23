import HaiyinCore
import XCTest
@testable import HaiyinApp

final class GroupChatIndexTests: XCTestCase {
  private func makeMember(
    id: String,
    name: String,
    tool: AITool = .claude,
    role: CollabRole = .worker,
    project: String? = "haiyin"
  ) -> MemberRecord {
    MemberRecord(
      id: id,
      name: name,
      tool: tool,
      path: "/tmp/\(id)",
      project: project,
      role: role
    )
  }

  private func makeRow(
    id: String,
    title: String? = nil,
    tool: String = "claude",
    role: String? = nil,
    state: AgentState = .idle,
    project: String = "haiyin"
  ) -> AgentRow {
    let conf: AgentConf? = (title != nil || role != nil)
      ? AgentConf(id: id, tool: tool, role: role, label: title, path: "/tmp/\(id)", project: project)
      : nil
    return AgentRow(
      id: id,
      conf: conf,
      tool: tool,
      path: "/tmp/\(id)",
      project: project,
      state: state
    )
  }

  /// 验证字典索引匹配与原规则 100% 一致：
  /// 1) 登记成员按 name / id 精确对 collab.rows（先 id 后 title）
  /// 2) 登记成员离线时绝不做模糊匹配（不串到标题含子串的别人）
  /// 3) 未登记成员先大小写不敏感精确匹配，再模糊 contains 匹配
  /// 4) 站长 / user / system 行为一致
  func testMemberRowMatchingMatchesOriginalRules() {
    let regBrain = makeMember(id: "claude-haiyin-6", name: "大脑6", tool: .claude, role: .brain)
    let regByTitle = makeMember(id: "worker-title-id", name: "标题命中工人", tool: .agy, role: .worker)
    let regOffline = makeMember(id: "codex-off", name: "codex", tool: .codex, role: .worker)

    let rowBrain = makeRow(id: "claude-haiyin-6", title: "大脑6", tool: "claude", role: "brain", state: .working)
    let rowTitleFallback = makeRow(id: "other-pane-id", title: "标题命中工人", tool: "agy", role: "worker", state: .idle)
    // 故意放一个标题含 "codex" 的在线会话，验证已登记离线的 regOffline 绝不模糊匹配上来
    let rowCodexOther = makeRow(id: "codex-other", title: "codex · T99 其他人", tool: "codex", role: "worker", state: .working)
    let rowUnregisteredExact = makeRow(id: "temp-agy", title: "TempWorker", tool: "agy", role: "worker", state: .waiting)

    let index = GroupChatMemberIndex(
      registered: [regBrain, regByTitle, regOffline],
      agentRows: [rowBrain, rowTitleFallback, rowCodexOther, rowUnregisteredExact],
      multiAgentCollab: true,
      roles: RoleStore.builtinDefaults()
    )

    // 1. 登记名 / ID 精确匹配
    XCTAssertEqual(index.matchAgentRow("大脑6")?.id, "claude-haiyin-6")
    XCTAssertEqual(index.matchAgentRow("claude-haiyin-6")?.id, "claude-haiyin-6")
    XCTAssertTrue(index.isOnline("大脑6"))
    // id 不在线时回退精确匹配 title == m.name
    XCTAssertEqual(index.matchAgentRow("标题命中工人")?.id, "other-pane-id")
    XCTAssertEqual(index.matchAgentRow("worker-title-id")?.id, "other-pane-id")

    // 2. 登记但离线：不模糊匹配到 rowCodexOther
    XCTAssertNil(index.matchAgentRow("codex"))
    XCTAssertNil(index.matchAgentRow("codex-off"))
    XCTAssertFalse(index.isOnline("codex"))
    XCTAssertEqual(index.state(for: "codex"), .missing)

    // 3. 未登记成员：先大小写不敏感精确匹配，再模糊 contains 匹配
    XCTAssertEqual(index.matchAgentRow("tempworker")?.id, "temp-agy")
    XCTAssertEqual(index.matchAgentRow("TEMP-AGY")?.id, "temp-agy")
    XCTAssertEqual(index.matchAgentRow("T99")?.id, "codex-other")
    XCTAssertNil(index.matchAgentRow("nobody-here"))

    // 4. 站长与 system 无成员卡 ID，视觉固定
    XCTAssertNil(index.memberID(for: "站长"))
    XCTAssertNil(index.memberID(for: "user"))
    XCTAssertNil(index.memberID(for: "USER"))
    XCTAssertNil(index.memberID(for: "system"))
    XCTAssertNil(index.memberID(for: "System"))
    XCTAssertEqual(index.visual(for: "站长").symbol, "person.fill")
    XCTAssertEqual(index.visual(for: "user").symbol, "person.fill")

    // 已登记和未登记可识别成员正常返回 memberID
    XCTAssertEqual(index.memberID(for: "大脑6"), "claude-haiyin-6")
    XCTAssertEqual(index.memberID(for: "codex"), "codex-off")
    XCTAssertEqual(index.memberID(for: "tempworker"), "temp-agy")
    XCTAssertNil(index.memberID(for: "nobody-here"))
  }

  /// 验证成员排序顺序与原规则一致：大脑永远第一，其余按 error > waiting > working > done > idle > unknown > missing，同状态按名字
  func testSortedMembersPreservesExactOrder() {
    let members = [
      makeMember(id: "brain-b", name: "大脑B", role: .brain),
      makeMember(id: "brain-a", name: "大脑A", role: .brain),
      makeMember(id: "w-err", name: "工人Err", role: .worker),
      makeMember(id: "w-wait", name: "工人Wait", role: .worker),
      makeMember(id: "w-work-b", name: "工人WorkB", role: .worker),
      makeMember(id: "w-work-a", name: "工人WorkA", role: .worker),
      makeMember(id: "w-done", name: "工人Done", role: .worker),
      makeMember(id: "w-idle", name: "工人Idle", role: .worker),
      makeMember(id: "w-off", name: "工人Off", role: .worker),
    ]
    let rows = [
      makeRow(id: "brain-b", title: "大脑B", role: "brain", state: .idle),
      makeRow(id: "brain-a", title: "大脑A", role: "brain", state: .missing),
      makeRow(id: "w-err", title: "工人Err", role: "worker", state: .error),
      makeRow(id: "w-wait", title: "工人Wait", role: "worker", state: .waiting),
      makeRow(id: "w-work-b", title: "工人WorkB", role: "worker", state: .working),
      makeRow(id: "w-work-a", title: "工人WorkA", role: "worker", state: .working),
      makeRow(id: "w-done", title: "工人Done", role: "worker", state: .done),
      makeRow(id: "w-idle", title: "工人Idle", role: "worker", state: .idle),
    ]

    let index = GroupChatMemberIndex(
      registered: members,
      agentRows: rows,
      multiAgentCollab: true,
      roles: RoleStore.builtinDefaults()
    )

    let input = ["工人Off", "工人Idle", "工人WorkB", "大脑A", "工人Done", "工人Wait", "工人Err", "大脑B", "工人WorkA"]
    let sorted = index.sortedMembers(input)
    XCTAssertEqual(
      sorted,
      ["大脑B", "大脑A", "工人Err", "工人Wait", "工人WorkA", "工人WorkB", "工人Done", "工人Idle", "工人Off"]
    )

    // 顶部筛选成员下拉：大脑优先 + localizedStandardCompare
    let available = index.sortedAvailableMembers(["工人WorkB", "大脑B", "工人WorkA", "大脑A"])
    XCTAssertEqual(available, ["大脑A", "大脑B", "工人WorkA", "工人WorkB"])

    // 关闭多 AI 协作模式时不再把大脑置顶
    let noCollabIndex = GroupChatMemberIndex(
      registered: members,
      agentRows: rows,
      multiAgentCollab: false,
      roles: RoleStore.builtinDefaults()
    )
    XCTAssertEqual(noCollabIndex.role(for: "大脑B"), .none)
    XCTAssertEqual(noCollabIndex.sortedMembers(["大脑B", "工人Err"]), ["工人Err", "大脑B"])
  }

  /// 验证成员筛选别名集合与原规则一致
  func testMemberAliases() {
    let reg = makeMember(id: "Claude-Brain-1", name: "海印大脑", role: .brain)
    let index = GroupChatMemberIndex(
      registered: [reg],
      agentRows: [],
      multiAgentCollab: true,
      roles: RoleStore.builtinDefaults()
    )
    XCTAssertEqual(index.memberAliases(for: "海印大脑"), ["claude-brain-1", "海印大脑"])
    XCTAssertEqual(index.memberAliases(for: "CLAUDE-BRAIN-1"), ["claude-brain-1", "海印大脑"])
    XCTAssertEqual(index.memberAliases(for: "UnknownUser"), ["unknownuser"])
  }

  /// 验证预计算键的 AgentRow.sortedForSidebar 与 AgentRow.sidebarOrder 结果完全一致
  func testSortedForSidebarMatchesSidebarOrder() {
    var brainOnline = makeRow(id: "brain-1", title: "大脑", role: "brain", state: .idle)
    brainOnline.since = Date(timeIntervalSince1970: 10)
    brainOnline.roleIsBrain = true

    var customBrain = makeRow(id: "lead-1", title: "总控", role: "lead", state: .working)
    customBrain.since = Date(timeIntervalSince1970: 5)
    customBrain.roleIsBrain = true

    var workerOnline = makeRow(id: "worker-1", title: "工人", role: "worker", state: .working)
    workerOnline.since = Date(timeIntervalSince1970: 100)
    workerOnline.roleIsBrain = false

    var offlineBrain = makeRow(id: "brain-off", title: "离线大脑", role: "brain", state: .missing)
    offlineBrain.since = Date(timeIntervalSince1970: 200)
    offlineBrain.roleIsBrain = true

    var offlineWorker = makeRow(id: "worker-off", title: "离线工人", role: "worker", state: .missing)
    offlineWorker.since = Date(timeIntervalSince1970: 300)
    offlineWorker.roleIsBrain = false

    let rows = [offlineBrain, workerOnline, offlineWorker, customBrain, brainOnline]
    let expected = rows.sorted(by: AgentRow.sidebarOrder).map(\.id)
    let actual = AgentRow.sortedForSidebar(rows, roles: RoleStore.builtinDefaults()).map(\.id)
    XCTAssertEqual(actual, expected)
  }

  /// 验证预规范化工作区 PreparedWorkspaces 归组结果与直接调用完全一致（最长前缀优先、子目录、保留目录排除）
  func testPreparedWorkspacesProjectGrouping() {
    let workspaces = [
      HaiyinProject(name: "docs", path: "~/Documents", note: nil, icon: nil, color: nil, pinned: false),
      HaiyinProject(name: "wechatflow", path: "~/Documents/微信流", note: nil, icon: nil, color: nil, pinned: false),
      HaiyinProject(name: "haiyin", path: "~/Code/haiyin", note: nil, icon: nil, color: nil, pinned: false),
    ]
    let prepared = PreparedWorkspaces(workspaces: workspaces)
    let confSub = AgentConf(id: "wf-1", tool: "claude", role: "worker", path: "~/Documents/微信流/子群")
    let confSibling = AgentConf(id: "hy-2", tool: "codex", role: "worker", path: "~/Code/haiyin-T204")
    let confReserved = AgentConf(id: "cfg-1", tool: "claude", role: "worker", path: HaiyinPaths.configDir)

    // 最长路径前缀优先：~/Documents/微信流/子群 归到 wechatflow 而非 docs
    XCTAssertEqual(prepared.projectName(of: confSub, among: [confSub]), "wechatflow")
    XCTAssertEqual(projectName(of: confSub, among: [confSub], workspaces: workspaces), "wechatflow")
    // 兄弟目录前缀 haiyin-T204 归到 haiyin
    XCTAssertEqual(prepared.projectName(of: confSibling, among: [confSibling]), "haiyin")
    XCTAssertEqual(autoProject(path: confSibling.path, known: [], onlyConfiguredWorkspaces: true, workspaces: workspaces), "haiyin")
    // 保留目录不当作项目
    XCTAssertEqual(prepared.projectName(of: confReserved, among: [confReserved]), "")
  }
}
