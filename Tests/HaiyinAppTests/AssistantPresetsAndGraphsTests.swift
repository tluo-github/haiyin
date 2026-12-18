import HaiyinCore
import XCTest
@testable import HaiyinApp

final class AssistantPresetsAndGraphsTests: XCTestCase {

  // MARK: - 预设与守则：T68 撤除内置海印助手预设 + T75 去掉 COMMON.md，一角色一守则

  func testFreshInstallExcludesRemovedAssistantPreset() throws {
    let tmp = FileManager.default.temporaryDirectory
      .appendingPathComponent("desk-presets-fresh-\(UUID().uuidString)")
    let prevBase = ProcessInfo.processInfo.environment["HAIYIN_BASE_DIR"]
    let prevDocs = ProcessInfo.processInfo.environment["HAIYIN_DOCS_DIR"]
    setenv("HAIYIN_BASE_DIR", tmp.appendingPathComponent("base").path, 1)
    setenv("HAIYIN_DOCS_DIR", tmp.appendingPathComponent("docs").path, 1)
    HaiyinDatabase.resetConnections()
    RoleStore.resetCache()
    defer {
      HaiyinDatabase.resetConnections()
      RoleStore.resetCache()
      if let prevBase { setenv("HAIYIN_BASE_DIR", prevBase, 1) } else { unsetenv("HAIYIN_BASE_DIR") }
      if let prevDocs { setenv("HAIYIN_DOCS_DIR", prevDocs, 1) } else { unsetenv("HAIYIN_DOCS_DIR") }
      try? FileManager.default.removeItem(at: tmp)
    }
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    let db = try HaiyinDatabase.shared()
    let emptyPresetsFile = tmp.appendingPathComponent("presets.json").path

    let store = PresetStore(db: db, presetsFile: emptyPresetsFile)
    XCTAssertNil(store.presets.first { $0.id == "default-assistant" }, "新装不再包含内置海印助手预设")
    XCTAssertEqual(store.presets.map(\.id), ["brain", "worker"])
    XCTAssertEqual(store.preset(id: "brain")?.ruleFiles, ["BRAIN.md"], "调度大脑默认只附带 BRAIN.md")
    XCTAssertEqual(store.preset(id: "worker")?.ruleFiles, ["WORKER.md"], "开发工人默认只附带 WORKER.md")
    XCTAssertFalse(
      store.presets.contains { $0.ruleFiles.contains("COMMON.md") },
      "默认角色不应再附带 COMMON.md"
    )
    XCTAssertFalse(LaunchPreset.templates.contains { $0.id == "tpl-assistant" })
    XCTAssertFalse(
      LaunchPreset.templates.contains { $0.ruleFiles.contains("COMMON.md") },
      "内置角色模板不应再附带 COMMON.md"
    )

    // 验证按项目筛选角色：该项目专属置前 + 全局角色，排除其他项目专属，并按工具过滤
    _ = try store.upsert(LaunchPreset(
      id: "haiyin-ui",
      name: "海印界面专家",
      project: "haiyin",
      color: .purple,
      isBrain: false,
      tools: ["claude", "opencode"],
      sortOrder: 10
    ))
    _ = try store.upsert(LaunchPreset(
      id: "other-ops",
      name: "其他项目运维",
      project: "other-proj",
      color: .amber,
      isBrain: false,
      tools: ["claude"],
      sortOrder: 11
    ))
    let haiyinClaude = store.roles(forProject: "haiyin", tool: "claude")
    XCTAssertEqual(haiyinClaude.map(\.id), ["haiyin-ui", "brain", "worker"])
    let haiyinCodex = store.roles(forProject: "haiyin", tool: "codex")
    XCTAssertEqual(haiyinCodex.map(\.id), ["brain", "worker"])
    let haiyinOpenCode = store.roles(forProject: "haiyin", tool: "opencode")
    XCTAssertEqual(haiyinOpenCode.map(\.id), ["haiyin-ui", "brain", "worker"])

    // 一角色一守则的兜底映射也不含 COMMON.md
    XCTAssertEqual(RuleDoc.docs(for: .brain).map(\.id), ["BRAIN.md"])
    XCTAssertEqual(RuleDoc.docs(for: .worker).map(\.id), ["WORKER.md"])
    XCTAssertEqual(RuleDoc.docs(for: .qa).map(\.id), ["QA.md"])
    XCTAssertEqual(RuleDoc.docs(for: .none).map(\.id), [])
  }

  func testRuleStoreExcludesCommonAndKeepsThreeRoleRules() throws {
    let fm = FileManager.default
    let emptyDir = fm.temporaryDirectory.appendingPathComponent("desk-rules-empty-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: emptyDir) }
    try fm.createDirectory(at: emptyDir, withIntermediateDirectories: true)

    // 1. 干净新目录 + 非多 AI 协作模式：不补建 COMMON.md，列表也不兜底塞 COMMON.md
    let emptyStore = RuleStore(baseDir: emptyDir.path, multiAgentCollab: false)
    XCTAssertTrue(emptyStore.docs.isEmpty, "空目录不再兜底塞 COMMON.md")
    XCTAssertFalse(fm.fileExists(atPath: emptyDir.path + "/COMMON.md"), "启动守则库不应自动补建 COMMON.md")

    // 2. 即使守则目录留有历史 COMMON.md / README.md / ASSISTANT.md，扫描时全部跳过；
    //    自定义守则和子目录原样扫出
    try "# 旧共用守则\n".write(toFile: emptyDir.path + "/COMMON.md", atomically: true, encoding: .utf8)
    try "# 说明\n".write(toFile: emptyDir.path + "/README.md", atomically: true, encoding: .utf8)
    try "# 旧助手\n".write(toFile: emptyDir.path + "/ASSISTANT.md", atomically: true, encoding: .utf8)
    try "# 关于我\n".write(toFile: emptyDir.path + "/关于我.md", atomically: true, encoding: .utf8)
    let topicSub = emptyDir.appendingPathComponent("专题")
    try fm.createDirectory(at: topicSub, withIntermediateDirectories: true)
    try "# 对账口径\n".write(toFile: topicSub.path + "/对账口径.md", atomically: true, encoding: .utf8)

    emptyStore.reload()
    XCTAssertEqual(emptyStore.docs.map(\.id), ["专题/对账口径.md", "关于我.md"], "根目录 COMMON.md / README.md / ASSISTANT.md 都应跳过，自定义守则与子目录都应扫出")

    // 3. 多 AI 协作模式：BRAIN.md / WORKER.md 固定显示，QA.md 不存在时不显示，不含 COMMON.md
    let collabStore = RuleStore(baseDir: emptyDir.path, multiAgentCollab: true)
    XCTAssertEqual(
      collabStore.docs.map(\.id),
      ["BRAIN.md", "WORKER.md", "专题/对账口径.md", "关于我.md"],
      "QA.md 不存在时不应显示页签，只保留 BRAIN.md / WORKER.md 与自定义守则"
    )
    XCTAssertEqual(RuleDoc.builtInOrder, ["BRAIN.md", "WORKER.md", "QA.md"])
    XCTAssertEqual(RuleDoc.protectedIds, ["BRAIN.md", "WORKER.md"])

    // 4. 新建与删除自定义守则落在守则目录根下，路径指向 HaiyinPaths.rulesDir
    let created = try emptyStore.create(title: "报销规范")
    XCTAssertEqual(created.id, "报销规范.md")
    XCTAssertTrue(fm.fileExists(atPath: emptyDir.path + "/报销规范.md"))
    XCTAssertEqual(RuleDoc.brain.path, HaiyinPaths.ruleFile("BRAIN.md"))
    try emptyStore.delete(created)
    XCTAssertFalse(fm.fileExists(atPath: emptyDir.path + "/报销规范.md"))
  }

  func testRuleStoreProtectsBrainWorkerAndAllowsDeletingQA() throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("desk-rules-qa-del-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: dir) }
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)

    let brainPath = dir.path + "/BRAIN.md"
    let workerPath = dir.path + "/WORKER.md"
    let qaPath = dir.path + "/QA.md"
    try "# 大脑守则\n".write(toFile: brainPath, atomically: true, encoding: .utf8)
    try "# 工人守则\n".write(toFile: workerPath, atomically: true, encoding: .utf8)

    // 1. 协作模式、目录只有 BRAIN/WORKER 时，docs 不含 QA.md
    let store = RuleStore(baseDir: dir.path, multiAgentCollab: true)
    XCTAssertEqual(store.docs.map(\.id), ["BRAIN.md", "WORKER.md"])
    XCTAssertFalse(store.docs.contains(.qa))
    XCTAssertTrue(RuleDoc.brain.isProtected)
    XCTAssertTrue(RuleDoc.worker.isProtected)
    XCTAssertFalse(RuleDoc.qa.isProtected)
    XCTAssertTrue(RuleDoc.qa.isBuiltIn)

    // 2. 有 QA.md 时会按内置顺序显示，delete(.qa) 能删掉文件且删后 docs 不再包含它
    try "# 验收员守则\n".write(toFile: qaPath, atomically: true, encoding: .utf8)
    store.reload()
    XCTAssertEqual(store.docs.map(\.id), ["BRAIN.md", "WORKER.md", "QA.md"])

    try store.delete(.qa)
    XCTAssertFalse(fm.fileExists(atPath: qaPath), "QA.md 应能从磁盘删除")
    XCTAssertEqual(store.docs.map(\.id), ["BRAIN.md", "WORKER.md"], "删除 QA.md 后 docs 不应再包含它")

    // 3. BRAIN.md / WORKER.md 受保护，delete 不删文件
    try store.delete(.brain)
    try store.delete(.worker)
    XCTAssertTrue(fm.fileExists(atPath: brainPath), "BRAIN.md 受保护不应被删除")
    XCTAssertTrue(fm.fileExists(atPath: workerPath), "WORKER.md 受保护不应被删除")
    XCTAssertEqual(store.docs.map(\.id), ["BRAIN.md", "WORKER.md"])
  }

  func testPresetDecodesRuleFiles() throws {
    let rawJSON = """
    {
      "id": "custom-1",
      "name": "办公",
      "role": "worker",
      "ruleFiles": ["BRAIN.md", "关于我.md", "专题/对账.md", "~/Documents/外部.md"]
    }
    """
    let decoded = try JSONDecoder().decode(LaunchPreset.self, from: Data(rawJSON.utf8))
    XCTAssertEqual(decoded.ruleFiles, ["BRAIN.md", "关于我.md", "专题/对账.md", "~/Documents/外部.md"])
  }

  // MARK: - 跨项目时间线构建

  func testBuildMultiProjectTimeline() {
    let tz = TimeZone(secondsFromGMT: 8 * 3600)!
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = tz
    let now = cal.date(from: DateComponents(year: 2026, month: 12, day: 14, hour: 12, minute: 0))!

    func makeEvent(line: Int, ts: String, kind: String, project: String, task: String? = nil, agent: String? = nil, text: String) -> HaiyinEvent {
      var e = HaiyinEvent(ts: ts, kind: kind, project: project, task: task, agent: agent, by: "claude-haiyin", commit: nil, text: text)
      e.line = line
      e.date = ISO.date(ts)
      return e
    }

    let events: [HaiyinEvent] = [
      // 90 秒内重复 dispatch 应合并成一条，保留清晰摘要
      makeEvent(line: 1, ts: "2026-12-14T10:00:00+08:00", kind: "dispatch", project: "haiyin", task: "T56", agent: "agy-t56", text: "haiyin start 开工：raw"),
      makeEvent(line: 2, ts: "2026-12-14T10:00:15+08:00", kind: "dispatch", project: "haiyin", task: "T56", agent: "agy-t56", text: "T56 全景页面"),
      makeEvent(line: 3, ts: "2026-12-14T10:42:00+08:00", kind: "merge", project: "haiyin", task: "T56", agent: "agy-t56", text: "合并 T56"),
      makeEvent(line: 4, ts: "2026-12-14T10:45:00+08:00", kind: "deploy", project: "WeChatKB", task: nil, agent: nil, text: "微信流 v1.0.7"),
      makeEvent(line: 5, ts: "2026-12-13T16:00:00+08:00", kind: "wait_user", project: "quotlet", task: "T5", agent: "codex-t5", text: "等待确认配色"),
      // 10 天前的事件不应出现在近 7 天
      makeEvent(line: 6, ts: "2026-12-01T10:00:00+08:00", kind: "merge", project: "quotlet", task: "T1", agent: "codex-t1", text: "很早以前"),
    ]

    let todayData = AssistantTimelineData.build(events: events, range: .today, now: now, timeZone: tz)
    // 今天有：haiyin dispatch(合并后1) + merge(1)，WeChatKB deploy(1) = 3 条
    XCTAssertEqual(todayData.nodes.count, 3)
    let mergeNode = todayData.nodes.first { $0.kind == .merge }
    XCTAssertEqual(mergeNode?.status, "用时 42 分钟")
    let dispatchNode = todayData.nodes.first { $0.kind == .dispatch }
    XCTAssertEqual(dispatchNode?.summary, "T56 全景页面")
    XCTAssertEqual(Set(todayData.lanes.map(\.name)), Set(["haiyin", "WeChatKB"]))

    let weekData = AssistantTimelineData.build(events: events, range: .week, now: now, timeZone: tz)
    // 近 7 天比今天多 12-13 的 quotlet wait_user，跳过 12-01 的旧记录
    XCTAssertEqual(weekData.nodes.count, 4)
    XCTAssertTrue(weekData.nodes.contains { $0.kind == .waitUser && $0.project == "quotlet" })
    XCTAssertFalse(weekData.nodes.contains { $0.task == "T1" })

    let rows = AssistantTimelineData.buildSwimlaneRows(from: todayData.nodes, timeZone: tz)
    XCTAssertEqual(rows.count, 3)
  }

  // MARK: - 侧栏顺序与时间线缩放 / 紧凑卡片

  func testPaneOrderStartsWithCollabThenPanoramaDesk() {
    let prefix = Array(Pane.allCases.prefix(3))
    XCTAssertEqual(prefix, [.collab, .assistant, .desk], "侧栏前三项应依次为会话、全景、技能")
    XCTAssertEqual(Pane.assistant.title, "全景")
    XCTAssertEqual(Pane.desk.title, "技能")
  }

  func testTimelineZoomFitAndManualPanning() {
    let vp = CGSize(width: 1200, height: 600)

    let small = AssistantTimelineZoom.layout(
      laneCount: 3, rowCount: 5, dayDividerCount: 0, viewport: vp, mode: .fit, manualScale: 1.0
    )
    XCTAssertEqual(small.fitScale, 1.0, accuracy: 0.001)
    XCTAssertEqual(small.scale, 1.0, accuracy: 0.001)
    XCTAssertFalse(small.canPan)

    let todayFull = AssistantTimelineZoom.layout(
      laneCount: 4, rowCount: 26, dayDividerCount: 0, viewport: vp, mode: .fit, manualScale: 1.0
    )
    XCTAssertLessThan(todayFull.fitScale, 1.0)
    XCTAssertGreaterThan(todayFull.fitScale, 0.35)
    XCTAssertLessThanOrEqual(todayFull.scaledHeight, vp.height)
    XCTAssertLessThanOrEqual(todayFull.scaledWidth, vp.width)
    XCTAssertLessThanOrEqual(todayFull.laneWidth, AssistantTimelineZoom.maxLaneWidth, "列宽应有上限，避免拉成细长条")
    XCTAssertFalse(todayFull.canPan)

    let wideFewLanes = AssistantTimelineZoom.layout(
      laneCount: 3, rowCount: 10, dayDividerCount: 0, viewport: CGSize(width: 1700, height: 800), mode: .fit, manualScale: 1.0
    )
    XCTAssertEqual(wideFewLanes.laneWidth, AssistantTimelineZoom.maxLaneWidth, accuracy: 0.001)
    XCTAssertLessThan(wideFewLanes.scaledWidth, 1700)

    let manyLanes = AssistantTimelineZoom.layout(
      laneCount: 8, rowCount: 8, dayDividerCount: 0, viewport: vp, mode: .fit, manualScale: 1.0
    )
    XCTAssertLessThanOrEqual(manyLanes.scaledWidth, vp.width)
    XCTAssertLessThanOrEqual(manyLanes.scaledHeight, vp.height)

    let zoomed = AssistantTimelineZoom.layout(
      laneCount: 4, rowCount: 26, dayDividerCount: 0, viewport: vp, mode: .manual, manualScale: 1.35
    )
    XCTAssertEqual(zoomed.scale, 1.35, accuracy: 0.001)
    XCTAssertGreaterThan(zoomed.scaledWidth, vp.width)
    XCTAssertGreaterThan(zoomed.scaledHeight, vp.height)
    XCTAssertTrue(zoomed.canPan)

    XCTAssertGreaterThan(AssistantTimelineZoom.stepUp(from: 0.75), 0.75)
    XCTAssertLessThan(AssistantTimelineZoom.stepDown(from: 0.75), 0.75)
    XCTAssertEqual(AssistantTimelineZoom.clamp(99), AssistantTimelineZoom.maxScale)
    XCTAssertEqual(AssistantTimelineZoom.clamp(0.01), AssistantTimelineZoom.minScale)
  }

  func testTimelineMergesProjectDiscussionsAndFailedDeliveries() {
    let tz = TimeZone(secondsFromGMT: 8 * 3600)!
    let now = ISO.date("2026-12-14T12:30:00+08:00")!
    let report = DiscussionNode(
      id: "m-1",
      date: ISO.date("2026-12-14T11:51:00+08:00")!,
      kind: .report,
      key: "T57b",
      title: "agy · T57b 汇报",
      summary: "做完了，分支是 agy/T57b，提交 11a2d22",
      status: "已送达",
      messageID: "msg-101",
      failed: false
    )
    let failedSend = DiscussionNode(
      id: "m-2",
      date: ISO.date("2026-12-14T11:40:00+08:00")!,
      kind: .send,
      key: "T56c",
      title: "发给 agy · T56c",
      summary: "补充一条：把 mac-setup 过滤掉",
      status: "没有送达：对方正忙 (working)，未投递",
      messageID: "msg-102",
      failed: true
    )

    let data = AssistantTimelineData.build(
      events: [],
      projectDiscussions: ["haiyin": [report, failedSend]],
      range: .today,
      allowedProjects: ["haiyin"],
      hiddenProjects: [],
      now: now,
      timeZone: tz
    )

    XCTAssertEqual(data.nodes.count, 2)
    XCTAssertEqual(data.counts[.report], 1)
    XCTAssertEqual(data.counts[.message], 1)
    XCTAssertEqual(data.failedCount, 1)
    XCTAssertEqual(data.nodes.last?.messageID, "msg-101")
    XCTAssertEqual(data.nodes.first?.failed, true)
  }

  func testTimelineCompactTitleAndDurationFormatting() {
    let now = Date()
    let merge = AssistantTimelineNode(
      id: "m1", date: now, hasClockTime: true, kind: .merge,
      project: "haiyin", isGlobalProject: false, lane: 0, task: "T55",
      title: "codex-t55 合并", summary: "合并 T55", status: "用时 17 分钟", commit: "bf05037"
    )
    XCTAssertEqual(AssistantTimelineZoom.compactTitle(for: merge), "codex-t55 合并")
    XCTAssertEqual(AssistantTimelineZoom.compactDuration(from: "用时 17 分钟"), "17分")
    XCTAssertEqual(AssistantTimelineZoom.compactDuration(from: "用时不到 1 分钟"), "<1分")
    XCTAssertEqual(AssistantTimelineZoom.compactDuration(from: "用时 1 小时 5 分"), "1h5分")
    XCTAssertNil(AssistantTimelineZoom.compactDuration(from: "站长复核"))
  }

  func testTimelineMergeAndDispatchUseTaskNameWithFallback() {
    let tz = TimeZone(secondsFromGMT: 8 * 3600)!
    let now = ISO.date("2026-12-16T15:00:00+08:00")!

    func makeEvent(
      line: Int,
      ts: String,
      kind: String,
      project: String = "haiyin",
      task: String?,
      agent: String?,
      text: String
    ) -> HaiyinEvent {
      var e = HaiyinEvent(
        ts: ts,
        kind: kind,
        project: project,
        task: task,
        agent: agent,
        by: "claude-haiyin",
        commit: nil,
        text: text
      )
      e.line = line
      e.date = ISO.date(ts)
      return e
    }

    let events: [HaiyinEvent] = [
      // 1. 合并文本带重复编号 → 主标题去编号取任务名，副标题为「agy-t123 合并」
      makeEvent(line: 1, ts: "2026-12-16T10:00:00+08:00", kind: "merge", task: "T123", agent: "agy-t123", text: "T123 QA.md 可删、守则默认预览"),
      // 2. 合并文本带「合并」和紧凑中点编号 → 同样去重
      makeEvent(line: 2, ts: "2026-12-16T10:10:00+08:00", kind: "merge", task: "T123a", agent: "codex-t123a", text: "合并 T123a·修复导出路径"),
      // 3. 合并文本为空 → 取看板标题
      makeEvent(line: 3, ts: "2026-12-16T10:20:00+08:00", kind: "merge", task: "T124", agent: "agy-t124", text: ""),
      // 4. 合并文本只有「合并 T125」占位词，看板也无标题 → 退回旧写法「agy-t125 合并」
      makeEvent(line: 4, ts: "2026-12-16T10:30:00+08:00", kind: "merge", task: "T125", agent: "agy-t125", text: "合并 T125"),
      // 5. 派活文本是自动开场白 → 跳过开场白，回退取看板标题，副标题为「派给 agy-t126」
      makeEvent(line: 5, ts: "2026-12-16T10:40:00+08:00", kind: "dispatch", task: "T126", agent: "agy-t126", text: "你是 T126 工人（大脑 claude-haiyin）。先读 WORKER.md"),
      // 6. 派活文本与看板都无任务名 → 退回「派给 codex-t127」
      makeEvent(line: 6, ts: "2026-12-16T10:50:00+08:00", kind: "dispatch", task: "T127", agent: "codex-t127", text: ""),
      // 7. 派活文本直接含编号+任务名 → 主标题取去编号后的任务名
      makeEvent(line: 7, ts: "2026-12-16T11:00:00+08:00", kind: "dispatch", task: "T137", agent: "agy-t137", text: "T137 全景任务卡片放大"),
    ]

    let boardTitles: [String: String] = [
      "haiyin|T124": "看板补齐的任务标题",
      "haiyin|T126": "派活看板任务标题",
    ]

    let data = AssistantTimelineData.build(
      events: events,
      range: .today,
      allowedProjects: ["haiyin"],
      now: now,
      timeZone: tz,
      taskTitleLookup: { taskId, project in
        boardTitles["\(project)|\(taskId)"]
      }
    )

    let byTask = Dictionary(uniqueKeysWithValues: data.nodes.compactMap { n in
      n.task.map { ($0, n) }
    })

    // 1) 合并节点主标题是任务名，编号去重
    let n123 = try! XCTUnwrap(byTask["T123"])
    XCTAssertEqual(n123.taskName, "QA.md 可删、守则默认预览")
    XCTAssertEqual(AssistantTimelineZoom.compactTitle(for: n123), "QA.md 可删、守则默认预览")
    XCTAssertEqual(n123.actorLine, "agy-t123 合并")

    let n123a = try! XCTUnwrap(byTask["T123a"])
    XCTAssertEqual(n123a.taskName, "修复导出路径")
    XCTAssertEqual(AssistantTimelineZoom.compactTitle(for: n123a), "修复导出路径")
    XCTAssertEqual(n123a.actorLine, "codex-t123a 合并")

    // 2) 合并文本为空时取看板标题
    let n124 = try! XCTUnwrap(byTask["T124"])
    XCTAssertEqual(n124.taskName, "看板补齐的任务标题")
    XCTAssertEqual(AssistantTimelineZoom.compactTitle(for: n124), "看板补齐的任务标题")
    XCTAssertEqual(n124.actorLine, "agy-t124 合并")

    // 3) 两者都没有时退回旧写法
    let n125 = try! XCTUnwrap(byTask["T125"])
    XCTAssertNil(n125.taskName)
    XCTAssertEqual(AssistantTimelineZoom.compactTitle(for: n125), "agy-t125 合并")
    XCTAssertEqual(n125.actorLine, "agy-t125 合并")

    // 4) 派活节点同理
    let n126 = try! XCTUnwrap(byTask["T126"])
    XCTAssertEqual(n126.taskName, "派活看板任务标题")
    XCTAssertEqual(AssistantTimelineZoom.compactTitle(for: n126), "派活看板任务标题")
    XCTAssertEqual(n126.actorLine, "派给 agy-t126")

    let n127 = try! XCTUnwrap(byTask["T127"])
    XCTAssertNil(n127.taskName)
    XCTAssertEqual(AssistantTimelineZoom.compactTitle(for: n127), "派给 codex-t127")
    XCTAssertEqual(n127.actorLine, "派给 codex-t127")

    let n137 = try! XCTUnwrap(byTask["T137"])
    XCTAssertEqual(n137.taskName, "全景任务卡片放大")
    XCTAssertEqual(AssistantTimelineZoom.compactTitle(for: n137), "全景任务卡片放大")
    XCTAssertEqual(n137.actorLine, "派给 agy-t137")
  }

  func testProjectVisibilityFiltersWorkspaceOnlineAndHidden() {
    let ws: Set<String> = ["haiyin", "WeChatKB"]
    let online: Set<String> = ["temp-online"]
    let hidden: Set<String> = ["WeChatKB", "temp-online"]

    XCTAssertTrue(
      AssistantProjectFilter.isVisible(project: "haiyin", workspaceNames: ws, onlineProjects: online, hiddenProjects: hidden),
      "工作区内且未移除的项目应显示"
    )
    XCTAssertFalse(
      AssistantProjectFilter.isVisible(project: "mac-setup", workspaceNames: ws, onlineProjects: online, hiddenProjects: hidden),
      "从工作区删掉且无在线成员的项目不显示"
    )
    XCTAssertTrue(
      AssistantProjectFilter.isVisible(project: "live-only", workspaceNames: ws, onlineProjects: ["live-only"], hiddenProjects: hidden),
      "不在工作区但此刻有在线成员的项目应显示"
    )
    XCTAssertFalse(
      AssistantProjectFilter.isVisible(project: "WeChatKB", workspaceNames: ws, onlineProjects: online, hiddenProjects: hidden),
      "手动移除的工作区项目应跳过"
    )
    XCTAssertFalse(
      AssistantProjectFilter.isVisible(project: "temp-online", workspaceNames: ws, onlineProjects: online, hiddenProjects: hidden),
      "手动移除的在线项目也应跳过"
    )
  }

  func testTimelineSkipsHiddenAndNonWorkspaceOfflineProjects() {
    let tz = TimeZone(secondsFromGMT: 8 * 3600)!
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = tz
    let now = cal.date(from: DateComponents(year: 2026, month: 12, day: 14, hour: 12, minute: 0))!

    func makeEvent(line: Int, ts: String, kind: String, project: String, text: String) -> HaiyinEvent {
      var e = HaiyinEvent(ts: ts, kind: kind, project: project, task: nil, agent: nil, by: "claude-haiyin", commit: nil, text: text)
      e.line = line
      e.date = ISO.date(ts)
      return e
    }

    let events: [HaiyinEvent] = [
      makeEvent(line: 1, ts: "2026-12-14T10:00:00+08:00", kind: "merge", project: "haiyin", text: "合并 T56c"),
      makeEvent(line: 2, ts: "2026-12-14T10:10:00+08:00", kind: "merge", project: "mac-setup", text: "旧项目"),
      makeEvent(line: 3, ts: "2026-12-14T10:20:00+08:00", kind: "deploy", project: "WeChatKB", text: "微信流发版"),
    ]

    let data = AssistantTimelineData.build(
      events: events,
      range: .today,
      allowedProjects: ["haiyin", "WeChatKB"],
      hiddenProjects: ["WeChatKB"],
      now: now,
      timeZone: tz
    )

    let laneNames = Set(data.lanes.map(\.name))
    XCTAssertEqual(laneNames, Set(["haiyin"]))
    XCTAssertEqual(data.nodes.count, 1, "只保留 haiyin 的事件，跳过 mac-setup 与 WeChatKB")
  }

  func testHaiyinConfigHiddenProjectsDecodeAndRoundTrip() throws {
    let legacy = Data("{\"defaultTool\":\"claude\"}".utf8)
    let decodedLegacy = try JSONDecoder().decode(HaiyinConfig.self, from: legacy)
    XCTAssertTrue(decodedLegacy.hiddenProjects.isEmpty, "旧配置无 hiddenProjects 时默认空")

    var cfg = HaiyinConfig()
    cfg.hiddenProjects = ["mac-setup", "old-demo"]
    let encoded = try JSONEncoder().encode(cfg)
    let roundTripped = try JSONDecoder().decode(HaiyinConfig.self, from: encoded)
    XCTAssertEqual(roundTripped.hiddenProjects, ["mac-setup", "old-demo"])
  }
}
