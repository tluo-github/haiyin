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

  /// 验证空路径工作区绝不会误匹配任何会话（回归：normPath 为空时 "" + "/" 恒匹配前缀的缺陷）
  func testEmptyPathWorkspaceNeverMatchesAnySession() {
    let workspaces = [
      HaiyinProject(name: "broken-empty", path: "", note: nil, icon: nil, color: nil, pinned: false),
      HaiyinProject(name: "broken-space", path: "   ", note: nil, icon: nil, color: nil, pinned: false),
      HaiyinProject(name: "haiyin", path: "~/Code/haiyin", note: nil, icon: nil, color: nil, pinned: false),
    ]
    let prepared = PreparedWorkspaces(workspaces: workspaces)
    // 不在任何合法工作区下的路径必须返回 nil，不能被空路径工作区吸走
    XCTAssertNil(prepared.autoProject(path: "/tmp/unrelated-session", knownDesc: [], onlyConfiguredWorkspaces: true))
    XCTAssertNil(prepared.autoProject(path: "~/Desktop/notes", knownDesc: [], onlyConfiguredWorkspaces: true))
    XCTAssertNil(prepared.autoProject(path: "", knownDesc: [], onlyConfiguredWorkspaces: true))
    // 合法工作区仍正常匹配
    XCTAssertEqual(prepared.autoProject(path: "~/Code/haiyin/Sources", knownDesc: [], onlyConfiguredWorkspaces: true), "haiyin")

    let conf = AgentConf(id: "misc-1", tool: "claude", role: "worker", path: "/tmp/unrelated-session")
    XCTAssertNotEqual(prepared.projectName(of: conf, among: [conf]), "broken-empty")
    XCTAssertNotEqual(prepared.projectName(of: conf, among: [conf]), "broken-space")
  }

  /// 验证群聊刷新指纹：
  /// 1) 只写库的新消息、改消息内容（含等长）、改群 meta、关闭拍板、成员等长改动（不改 updatedAt）都会触发指纹变化；
  /// 2) 写 events 表和写 mq 日志均不触发指纹变化。
  func testChatsSignatureTracksDbOnlyMutationsAndIgnoresEventsAndMQ() throws {
    let tmpDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("haiyin-t204-sig-\(UUID().uuidString)")
      .path
    try FileManager.default.createDirectory(atPath: tmpDir, withIntermediateDirectories: true)
    let prevBase = ProcessInfo.processInfo.environment["HAIYIN_BASE_DIR"]
    setenv("HAIYIN_BASE_DIR", tmpDir, 1)
    HaiyinDatabase.resetConnections()
    defer {
      HaiyinDatabase.resetConnections()
      if let prevBase {
        setenv("HAIYIN_BASE_DIR", prevBase, 1)
      } else {
        unsetenv("HAIYIN_BASE_DIR")
      }
      try? FileManager.default.removeItem(atPath: tmpDir)
    }

    // 准备真实运行态已存在的 mq 目录，避免首次 mkdir 修改 tmpDir 根目录 mtime
    let mqDir = tmpDir + "/mq"
    try FileManager.default.createDirectory(atPath: mqDir, withIntermediateDirectories: true)
    let db = try HaiyinDatabase.shared()
    let sig0 = ChatThreadsModel.computeChatsSignature()

    // 1. 只写库的新群与新消息
    let meta = ChatMeta(
      room: "ai",
      kind: .group,
      topic: "AI 群",
      creator: "brain",
      members: ["brain"],
      workspace: nil,
      project: nil,
      memberProjects: nil,
      createdAt: "2026-12-23T13:00:00+08:00",
      updatedAt: "2026-12-23T13:00:00+08:00"
    )
    try db.upsertChatRoom(meta)
    let sigAfterRoom = ChatThreadsModel.computeChatsSignature()
    XCTAssertNotEqual(sigAfterRoom, sig0)

    var msg = ChatMessage(
      seq: 1,
      ts: "2026-12-23T13:01:00+08:00",
      from: "agy-t204",
      to: ["brain"],
      text: "hello-aaaa",
      file: nil,
      delivered: false,
      error: nil,
      project: "haiyin",
      inbox: nil,
      mentions: ["brain"]
    )
    try db.insertChatMessage(room: "ai", kind: .group, message: msg)
    let sigAfterInsert = ChatThreadsModel.computeChatsSignature()
    XCTAssertNotEqual(sigAfterInsert, sigAfterRoom)

    // 2. 只写库 UPDATE chat_messages（等长文本替换 + 改 delivered）
    msg.text = "hello-bbbb"
    msg.delivered = true
    try db.updateChatMessage(room: "ai", kind: .group, message: msg)
    let sigAfterUpdate = ChatThreadsModel.computeChatsSignature()
    XCTAssertNotEqual(sigAfterUpdate, sigAfterInsert)

    // 3. 只写库新增拍板并关闭拍板（对应 AskStore.resolve(closeOnly: true)）
    let askOpen = HaiyinAsk(
      id: "ask-1",
      project: "haiyin",
      task: "T204",
      asker: "brain",
      createdAt: "2026-12-23T13:02:00+08:00",
      question: "确认方案？",
      options: ["A", "B"],
      images: [],
      multi: false,
      status: .open,
      answer: nil,
      resolvedAt: nil
    )
    try db.upsertAsk(askOpen)
    let sigAfterAskOpen = ChatThreadsModel.computeChatsSignature()
    XCTAssertNotEqual(sigAfterAskOpen, sigAfterUpdate)

    let askClosed = HaiyinAsk(
      id: "ask-1",
      project: "haiyin",
      task: "T204",
      asker: "brain",
      createdAt: "2026-12-23T13:02:00+08:00",
      question: "确认方案？",
      options: ["A", "B"],
      images: [],
      multi: false,
      status: .closed,
      answer: nil,
      resolvedAt: "2026-12-23T13:03:00+08:00"
    )
    try db.upsertAsk(askClosed)
    let sigAfterAskClose = ChatThreadsModel.computeChatsSignature()
    XCTAssertNotEqual(sigAfterAskClose, sigAfterAskOpen)

    // 4. 成员等长改动（T203 -> T204）且 updatedAt 故意不变，指纹也必须变
    let fixedTime = "2026-12-23T13:04:00+08:00"
    let m1 = MemberRecord(
      id: "worker-1",
      name: "工人1",
      tool: .agy,
      path: "/tmp/w1",
      project: "haiyin",
      task: "T203",
      role: .worker,
      updatedAt: fixedTime
    )
    try db.saveMembers([m1])
    let sigMember1 = ChatThreadsModel.computeChatsSignature()
    let memStamp1 = db.membersChangeStamp()

    var m2 = m1
    m2.task = "T204" // 与 T203 等长，updatedAt 不变
    try db.saveMembers([m2])
    let sigMember2 = ChatThreadsModel.computeChatsSignature()
    let memStamp2 = db.membersChangeStamp()
    let dbStampAfterMember2 = db.chatsChangeStamp()
    XCTAssertNotEqual(memStamp2, memStamp1)
    XCTAssertNotEqual(sigMember2, sigMember1)

    // 5. 写 events 表（全库 changeStamp 会变，但群聊指纹必须不变）
    let dbStampBeforeEvent = db.changeStamp()
    _ = try db.appendEvent(HaiyinEventRecord(
      ts: "2026-12-23T13:05:00+08:00",
      kind: "note",
      project: "haiyin",
      task: "T204",
      agent: "worker-1",
      text: "无关事件"
    ))
    XCTAssertNotEqual(db.changeStamp(), dbStampBeforeEvent)
    let sigAfterEvent = ChatThreadsModel.computeChatsSignature()
    XCTAssertEqual(sigAfterEvent, sigMember2)

    // 6. 写 MQ 日志，群聊指纹与库指纹均必须不变
    let mq = MQStore(baseDir: mqDir)
    _ = try mq.publish(
      topic: MQStore.defaultTopic,
      eventInput: MQEventInput(
        kind: .mention,
        from: "worker-1",
        to: ["brain"],
        project: "haiyin",
        room: "ai",
        summary: "测试 MQ 事件"
      )
    )
    let sigAfterMQ = ChatThreadsModel.computeChatsSignature()
    XCTAssertEqual(sigAfterMQ, sigMember2)
    XCTAssertEqual(db.chatsChangeStamp(), dbStampAfterMember2)
  }

  /// 验证在线会话步骤深扫节流：
  /// 节流期内尾部快扫未命中时沿用旧步骤展示，但不推进 confirmedMod；
  /// 文件之后不再变化，满 30 秒仍会补一次深扫并拿到最新步骤。
  func testStepScanThrottleDefersDeepScanUntilIntervalExpires() {
    let oldPlan = AgentStepPlan(steps: [
      AgentStep(title: "步骤一", status: .done),
      AgentStep(title: "步骤二", status: .inProgress),
    ])
    let finishedPlan = AgentStepPlan(steps: [
      AgentStep(title: "步骤一", status: .done),
      AgentStep(title: "步骤二", status: .done),
    ])
    let mod1 = Date(timeIntervalSince1970: 1000)
    let mod2 = Date(timeIntervalSince1970: 1010)
    let mod3 = Date(timeIntervalSince1970: 1045)

    var fastCalls = 0
    var deepCalls = 0

    // 1. t=0 首次加载：触发深扫，拿到旧步骤并确认 mod1
    let r1 = CollabLoader.resolveStepScan(
      currentMod: mod1,
      cached: nil,
      lastDeepScanAt: nil,
      now: 0,
      fastScan: { fastCalls += 1; return nil },
      deepScan: { deepCalls += 1; return oldPlan }
    )
    XCTAssertEqual(deepCalls, 1)
    XCTAssertEqual(fastCalls, 0)
    XCTAssertEqual(r1.entry.plan, oldPlan)
    XCTAssertEqual(r1.entry.confirmedMod, mod1)
    XCTAssertEqual(r1.lastDeepScanAt, 0)

    // 2. t=10 文件更新到 mod2（尾部只有 TaskUpdate，快扫返回 nil），未满 30s：
    //    沿用旧步骤，不触发深扫，且 confirmedMod 保持 mod1 不推进到 mod2
    let r2 = CollabLoader.resolveStepScan(
      currentMod: mod2,
      cached: r1.entry,
      lastDeepScanAt: r1.lastDeepScanAt,
      now: 10,
      fastScan: { fastCalls += 1; return nil },
      deepScan: { deepCalls += 1; return finishedPlan }
    )
    XCTAssertEqual(fastCalls, 1)
    XCTAssertEqual(deepCalls, 1)
    XCTAssertEqual(r2.entry.plan, oldPlan)
    XCTAssertEqual(r2.entry.confirmedMod, mod1)
    XCTAssertEqual(r2.lastDeepScanAt, 0)

    // 3. t=20 文件不再变化（仍为 mod2），仍在节流期内：继续沿用旧步骤，仍不推进 confirmedMod
    let r3 = CollabLoader.resolveStepScan(
      currentMod: mod2,
      cached: r2.entry,
      lastDeepScanAt: r2.lastDeepScanAt,
      now: 20,
      fastScan: { fastCalls += 1; return nil },
      deepScan: { deepCalls += 1; return finishedPlan }
    )
    XCTAssertEqual(fastCalls, 2)
    XCTAssertEqual(deepCalls, 1)
    XCTAssertEqual(r3.entry.plan, oldPlan)
    XCTAssertEqual(r3.entry.confirmedMod, mod1)

    // 4. t=30 文件仍为 mod2，满 30s：自动补一次深扫，拿到完成态新步骤并推进 confirmedMod 到 mod2
    let r4 = CollabLoader.resolveStepScan(
      currentMod: mod2,
      cached: r3.entry,
      lastDeepScanAt: r3.lastDeepScanAt,
      now: 30,
      fastScan: { fastCalls += 1; return nil },
      deepScan: { deepCalls += 1; return finishedPlan }
    )
    XCTAssertEqual(fastCalls, 3)
    XCTAssertEqual(deepCalls, 2)
    XCTAssertEqual(r4.entry.plan, finishedPlan)
    XCTAssertEqual(r4.entry.confirmedMod, mod2)
    XCTAssertEqual(r4.lastDeepScanAt, 30)

    // 5. t=35 文件仍为 mod2：confirmedMod 已匹配，直接命中缓存，零快扫零深扫
    let r5 = CollabLoader.resolveStepScan(
      currentMod: mod2,
      cached: r4.entry,
      lastDeepScanAt: r4.lastDeepScanAt,
      now: 35,
      fastScan: { fastCalls += 1; return nil },
      deepScan: { deepCalls += 1; return nil }
    )
    XCTAssertEqual(fastCalls, 3)
    XCTAssertEqual(deepCalls, 2)
    XCTAssertEqual(r5.entry.plan, finishedPlan)

    // 6. t=40 新写入 mod3 且快扫直接命中：立刻更新并推进 confirmedMod，不触发深扫
    let r6 = CollabLoader.resolveStepScan(
      currentMod: mod3,
      cached: r5.entry,
      lastDeepScanAt: r5.lastDeepScanAt,
      now: 40,
      fastScan: { fastCalls += 1; return oldPlan },
      deepScan: { deepCalls += 1; return nil }
    )
    XCTAssertEqual(fastCalls, 4)
    XCTAssertEqual(deepCalls, 2)
    XCTAssertEqual(r6.entry.plan, oldPlan)
    XCTAssertEqual(r6.entry.confirmedMod, mod3)
    XCTAssertEqual(r6.lastDeepScanAt, 30)
  }

  /// 验证 Claude 已有增量状态（preferIncremental == true）时：
  /// 每次文件更新直接走增量，不再受 30 秒节流限制，即使结果变为 nil（例如 /clear）也立即确认并推进 confirmedMod。
  func testStepScanPreferIncrementalSkipsThrottle() {
    let plan1 = AgentStepPlan(steps: [
      AgentStep(title: "第一步", status: .inProgress),
      AgentStep(title: "第二步", status: .pending),
    ])
    let plan2 = AgentStepPlan(steps: [
      AgentStep(title: "第一步", status: .done),
      AgentStep(title: "第二步", status: .inProgress),
    ])
    let mod1 = Date(timeIntervalSince1970: 2000)
    let mod2 = Date(timeIntervalSince1970: 2005)
    let mod3 = Date(timeIntervalSince1970: 2010)

    var fastCalls = 0
    var deepCalls = 0

    // 1. t=0 首次深扫建立增量状态
    let r1 = CollabLoader.resolveStepScan(
      currentMod: mod1,
      cached: nil,
      lastDeepScanAt: nil,
      now: 0,
      preferIncremental: false,
      fastScan: { fastCalls += 1; return nil },
      deepScan: { deepCalls += 1; return plan1 }
    )
    XCTAssertEqual(deepCalls, 1)
    XCTAssertEqual(r1.entry.plan, plan1)

    // 2. t=5（未满 30s）已有增量状态：直接走增量（deepScan），不走 fastScan，立刻拿到 plan2 并推进 confirmedMod
    let r2 = CollabLoader.resolveStepScan(
      currentMod: mod2,
      cached: r1.entry,
      lastDeepScanAt: r1.lastDeepScanAt,
      now: 5,
      preferIncremental: true,
      fastScan: { fastCalls += 1; return nil },
      deepScan: { deepCalls += 1; return plan2 }
    )
    XCTAssertEqual(fastCalls, 0)
    XCTAssertEqual(deepCalls, 2)
    XCTAssertEqual(r2.entry.plan, plan2)
    XCTAssertEqual(r2.entry.confirmedMod, mod2)

    // 3. t=10 收到 /clear 增量返回 nil：立即清空并推进 confirmedMod，不残留旧步骤 30 秒
    let r3 = CollabLoader.resolveStepScan(
      currentMod: mod3,
      cached: r2.entry,
      lastDeepScanAt: r2.lastDeepScanAt,
      now: 10,
      preferIncremental: true,
      fastScan: { fastCalls += 1; return nil },
      deepScan: { deepCalls += 1; return nil }
    )
    XCTAssertEqual(fastCalls, 0)
    XCTAssertEqual(deepCalls, 3)
    XCTAssertNil(r3.entry.plan)
    XCTAssertEqual(r3.entry.confirmedMod, mod3)

    // 4. t=12 文件未再变化：命中 confirmedMod 缓存，零扫描
    let r4 = CollabLoader.resolveStepScan(
      currentMod: mod3,
      cached: r3.entry,
      lastDeepScanAt: r3.lastDeepScanAt,
      now: 12,
      preferIncremental: true,
      fastScan: { fastCalls += 1; return nil },
      deepScan: { deepCalls += 1; return plan1 }
    )
    XCTAssertEqual(fastCalls, 0)
    XCTAssertEqual(deepCalls, 3)
    XCTAssertNil(r4.entry.plan)
  }
}
