import Foundation
import HaiyinCore
import XCTest
@testable import HaiyinApp

final class MQMonitorTests: XCTestCase {
  private func makeTempStore() throws -> (store: MQStore, dir: URL) {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("haiyin-mq-monitor-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    addTeardownBlock {
      try? FileManager.default.removeItem(at: dir)
    }
    return (MQStore(baseDir: dir.path), dir)
  }

  func testAssistantTabOrderAndDefault() {
    let tabs = AssistantTab.allCases
    XCTAssertEqual(tabs, [.tasks, .results, .done, .collab, .mindmap, .mq])
    XCTAssertEqual(tabs.map(\.title), ["任务", "成果", "完成时间线", "协作时间线", "脑图", "消息队列"])
    XCTAssertEqual(AssistantTab(rawValue: "unknown") ?? .tasks, .tasks)
  }

  @MainActor
  func testInspectorCombinesTopicsAndKeepsSelection() throws {
    let (store, _) = try makeTempStore()
    XCTAssertEqual(InspectorTab.allCases.map(\.rawValue), ["成员", "文件", "事件"])
    XCTAssertEqual(MQFilterBar.compactKinds, [.all, .mention, .state, .ask])
    let model = MQInspectorModel()
    XCTAssertEqual(model.kind, .all)
    model.apply(.loadAll(store: store))
    XCTAssertEqual(model.stream?.recentEvents, [])

    try store.publish(eventInput: MQEventInput(
      kind: .mention, from: "a", to: ["b"], project: "one", summary: "第一条"
    ))
    let first = MQEventStream.loadAll(store: store)
    model.apply(first)
    let id = try XCTUnwrap(first.recentEvents.first?.id)
    model.kind = .mention
    model.expanded.insert(id)
    try store.publish(topic: "deploy", eventInput: MQEventInput(
      kind: .ask, from: "c", to: ["d"], project: "two", summary: "第二条"
    ))
    let merged = MQEventStream.loadAll(store: store)
    XCTAssertEqual(Set(merged.recentEvents.map(\.summary)), ["第一条", "第二条"])
    model.apply(merged)
    model.apply(merged)
    XCTAssertEqual(model.kind, .mention)
    XCTAssertEqual(model.expanded, [id])
    XCTAssertEqual(merged.filteredEvents(kind: model.kind, query: "").map(\.id), [id])
    XCTAssertEqual(MQEventStream.loadAll(store: store, limit: 1).recentEvents.count, 1)
    model.apply(MQEventStream(recentEvents: []))
    XCTAssertTrue(model.expanded.isEmpty)
  }

  func testTopicScanAndMultiTopicSwitch() throws {
    let (store, _) = try makeTempStore()
    let now = Date(timeIntervalSince1970: 1_765_000_000)

    try store.publish(topic: "event", eventInput: MQEventInput(
      kind: .mention,
      from: "agy-t95",
      to: ["claude-haiyin"],
      project: "haiyin",
      summary: "第一条事件"
    ))
    try store.publish(topic: "event", eventInput: MQEventInput(
      kind: .state,
      from: "codex-t96",
      to: ["role:brain"],
      project: "haiyin",
      summary: "第二条事件"
    ))
    try store.publish(topic: "deploy", eventInput: MQEventInput(
      kind: .system,
      from: "system",
      to: ["*"],
      summary: "发布队列通知"
    ))

    // 默认选中 event，且 event 排在第一位
    let defaultSnap = MQMonitorSnapshot.load(store: store, now: now)
    XCTAssertEqual(defaultSnap.selectedTopic, "event")
    XCTAssertEqual(defaultSnap.topics.map(\.name), ["event", "deploy"])
    XCTAssertEqual(defaultSnap.topics[0].totalEvents, 2)
    XCTAssertEqual(defaultSnap.topics[0].latestSeq, 2)
    XCTAssertNotNil(defaultSnap.topics[0].lastWriteDate)
    XCTAssertEqual(defaultSnap.topics[1].totalEvents, 1)
    XCTAssertEqual(defaultSnap.recentEvents.map(\.seq), [2, 1])

    // 切换到 deploy Topic
    let deploySnap = MQMonitorSnapshot.load(store: store, preferredTopic: "deploy", now: now)
    XCTAssertEqual(deploySnap.selectedTopic, "deploy")
    XCTAssertEqual(deploySnap.recentEvents.count, 1)
    XCTAssertEqual(deploySnap.recentEvents.first?.summary, "发布队列通知")
  }

  func testLiveRecordsEnrichedWithMemberHints() throws {
    let (store, _) = try makeTempStore()
    let now = Date(timeIntervalSince1970: 1_765_000_500)

    try store.saveLiveRecord(MQLiveRecord(
      memberId: "agy-t95",
      paneId: "pane-1",
      tool: "agy",
      project: "haiyin",
      detail: "正在实现全景页消息队列选项卡",
      state: .working,
      updatedAtEpoch: now.timeIntervalSince1970 - 30
    ))
    try store.saveLiveRecord(MQLiveRecord(
      memberId: "codex-t94",
      paneId: nil,
      tool: nil,
      project: nil,
      detail: "已提交 MQ live 快照",
      state: .done,
      updatedAtEpoch: now.timeIntervalSince1970 - 120
    ))

    let hints: [String: MQMemberHint] = [
      "agy-t95": MQMemberHint(id: "agy-t95", displayName: "海印前端工人", project: "haiyin", tool: "agy", isOnline: true),
      "codex-t94": MQMemberHint(id: "codex-t94", displayName: "MQ 内核工人", project: "haiyin", tool: "codex", isOnline: false),
    ]

    let snap = MQMonitorSnapshot.load(store: store, memberHints: hints, now: now)
    XCTAssertEqual(snap.liveItems.count, 2)
    XCTAssertEqual(snap.liveItems[0].memberId, "agy-t95")
    XCTAssertEqual(snap.liveItems[0].displayName, "海印前端工人")
    XCTAssertEqual(snap.liveItems[0].tool, "agy")
    XCTAssertTrue(snap.liveItems[0].isOnlineProcess)

    // 缺省的 project/tool 应自动从成员提示补齐
    XCTAssertEqual(snap.liveItems[1].memberId, "codex-t94")
    XCTAssertEqual(snap.liveItems[1].displayName, "MQ 内核工人")
    XCTAssertEqual(snap.liveItems[1].project, "haiyin")
    XCTAssertEqual(snap.liveItems[1].tool, "codex")
    XCTAssertEqual(snap.liveItems[1].state, .done)
  }

  func testConsumerProgressAndClearDeadLetters() throws {
    let (store, _) = try makeTempStore()
    let now = Date(timeIntervalSince1970: 1_765_001_000)

    let ev1 = try store.publish(eventInput: MQEventInput(
      kind: .mention,
      from: "agy-t95",
      to: ["claude-haiyin"],
      summary: "任务 1 完成"
    ))
    let ev2 = try store.publish(eventInput: MQEventInput(
      kind: .ask,
      priority: .urgent,
      from: "agy-t95",
      to: ["claude-haiyin", "worker-a"],
      summary: "需要拍板确认"
    ))
    _ = try store.publish(eventInput: MQEventInput(
      kind: .state,
      from: "codex-t94",
      to: ["claude-haiyin", "worker-a"],
      summary: "测试通过"
    ))

    // 消费者 brain：领取 ev1 并 ack，领取 ev2 后保持 inflight
    let brainClaimed = try store.claim(
      consumerId: "brain",
      matchTargets: ["claude-haiyin"],
      limit: 2,
      leaseSeconds: 180,
      now: now
    )
    XCTAssertEqual(brainClaimed.map(\.seq), [ev1.seq, ev2.seq])
    _ = try store.ack(consumerId: "brain", seqs: [ev1.seq], now: now)

    // 消费者 worker-a：领取 ev2 并连续推送失败进入死信
    let workerClaimed = try store.claim(
      consumerId: "worker-a",
      matchTargets: ["worker-a"],
      limit: 1,
      leaseSeconds: 180,
      now: now
    )
    XCTAssertEqual(workerClaimed.map(\.seq), [ev2.seq])
    let moved = try store.recordPushFailure(
      consumerId: "worker-a",
      seq: ev2.seq,
      reason: "iTerm 分屏已关闭",
      maxRetries: 1,
      now: now
    )
    XCTAssertTrue(moved)

    let snap = MQMonitorSnapshot.load(store: store, now: now)
    XCTAssertEqual(snap.consumers.count, 2)
    XCTAssertEqual(snap.totalDeadLetters, 1)

    let brainRow = try XCTUnwrap(snap.consumers.first(where: { $0.consumerId == "brain" }))
    XCTAssertEqual(brainRow.committedSeq, 1)
    XCTAssertEqual(brainRow.inflightCount, 1)
    XCTAssertEqual(brainRow.unreadCount, 1)
    XCTAssertEqual(brainRow.deadLetterCount, 0)

    let workerRow = try XCTUnwrap(snap.consumers.first(where: { $0.consumerId == "worker-a" }))
    XCTAssertEqual(workerRow.deadLetterCount, 1)
    XCTAssertEqual(workerRow.deadLetters.first?.reason, "iTerm 分屏已关闭")

    // 清空死信后立即刷新，死信归零且 Topic 历史日志不受影响
    let (cleared, refreshed) = try MQMonitorSnapshot.clearDeadLettersAndReload(
      store: store,
      topic: "event",
      consumerId: "worker-a",
      now: now
    )
    XCTAssertEqual(cleared, 1)
    XCTAssertEqual(refreshed.totalDeadLetters, 0)
    XCTAssertEqual(refreshed.recentEvents.count, 3)

    // hasSameData 在仅时间戳变化时返回 true，避免无意义刷新
    var laterSnap = refreshed
    laterSnap.capturedAt = now.addingTimeInterval(3)
    XCTAssertTrue(refreshed.hasSameData(as: laterSnap))
  }

  func testEventStreamLimitKindAndSearchFilter() throws {
    let (store, _) = try makeTempStore()
    let now = Date(timeIntervalSince1970: 1_765_002_000)

    // 写入 105 条事件验证只展示最近 100 条且倒序
    for i in 1...101 {
      try store.publish(eventInput: MQEventInput(
        kind: .system,
        from: "sys",
        to: ["*"],
        summary: "心跳 \(i)"
      ))
    }
    try store.publish(eventInput: MQEventInput(
      kind: .mention,
      from: "agy-t95",
      to: ["claude-haiyin"],
      project: "haiyin",
      room: "haiyin",
      summary: "提交了监控页代码",
      file: "/tmp/report-t95.md",
      payload: ["branch": "agy/T95", "commit": "abc1234"],
      dedupeKey: "mention-t95-1"
    ))
    try store.publish(eventInput: MQEventInput(
      kind: .ask,
      priority: .urgent,
      from: "codex-t98",
      to: ["role:brain"],
      project: "zhiliang",
      summary: "是否启用新配色"
    ))
    try store.publish(eventInput: MQEventInput(
      kind: .live,
      from: "agy-t95",
      to: ["role:brain"],
      project: "haiyin",
      summary: "agy-t95 已开工报到"
    ))
    try store.publish(eventInput: MQEventInput(
      kind: .state,
      from: "worker-b",
      to: ["brain:haiyin"],
      summary: "构建完成"
    ))

    let snap = MQMonitorSnapshot.load(store: store, eventLimit: 100, now: now)
    XCTAssertEqual(MQEventStream.loadAll(store: store).recentEvents, snap.recentEvents)
    XCTAssertEqual(snap.recentEvents.count, 100)
    XCTAssertEqual(snap.recentEvents.first?.seq, 105)
    XCTAssertEqual(snap.recentEvents.last?.seq, 6)

    // kind 筛选
    XCTAssertEqual(snap.filteredEvents(kind: .mention, query: "").map(\.seq), [102])
    XCTAssertEqual(snap.filteredEvents(kind: .ask, query: "").map(\.seq), [103])
    XCTAssertEqual(snap.filteredEvents(kind: .live, query: "").map(\.seq), [104])
    XCTAssertEqual(snap.filteredEvents(kind: .state, query: "").map(\.seq), [105])

    // 关键词匹配：payload / dedupeKey / file / #seq / project / 大小写无关
    XCTAssertEqual(snap.filteredEvents(kind: .all, query: "abc1234").map(\.seq), [102])
    XCTAssertEqual(snap.filteredEvents(kind: .all, query: "MENTION-T95-1").map(\.seq), [102])
    XCTAssertEqual(snap.filteredEvents(kind: .all, query: "report-t95.md").map(\.seq), [102])
    XCTAssertEqual(snap.filteredEvents(kind: .all, query: "#103").map(\.seq), [103])
    XCTAssertEqual(snap.filteredEvents(kind: .all, query: "zhiliang").map(\.seq), [103])
    XCTAssertTrue(snap.filteredEvents(kind: .ask, query: "abc1234").isEmpty)
  }

  func testBacklogCleanupPlanClassification() {
    func row(_ id: String, unread: Int) -> MQConsumerRow {
      MQConsumerRow(
        consumerId: id,
        displayName: id,
        topic: "event",
        committedSeq: 0,
        unreadCount: unread,
        inflightCount: 0,
        expiredInflightCount: 0,
        deadLetterCount: 0,
        deadLetters: [],
        updatedAtEpoch: 0
      )
    }

    let consumers: [MQConsumerRow] = [
      row("deploy-zhiyue", unread: 40),       // 已登记但离线 → 删除
      row("codex-ghost", unread: 15),         // 查不到登记 → 删除
      row("unregistered-pane", unread: 7),    // 未登记（即便 hint 标在线）→ 删除
      row("brain", unread: 12),               // 角色消费组 → 推进
      row("worker", unread: 3),               // 角色消费组 → 推进
      row("qa", unread: 2),                   // 角色消费组 → 推进
      row("role:brain", unread: 5),           // 角色消费组 → 推进
      row("brain:haiyin", unread: 4),         // 角色消费组 → 推进
      row("role:qa", unread: 0),              // 角色消费组无未读 → 跳过
      row("claude-haiyin", unread: 20),       // 在线大脑个人组 → 推进
      row("claude-zhiliang", unread: 9),      // 离线大脑个人组 → 推进
      row("claude-clean-brain", unread: 0),   // 大脑个人组无未读 → 跳过
      row("agy-t115", unread: 6),             // 在线工人 → 跳过
      row("qa-verifier", unread: 2),          // 在线验收员 → 跳过
    ]

    let members: [MemberRecord] = [
      MemberRecord(id: "deploy-zhiyue", name: "投产", tool: .codex, path: "/tmp/a", role: .worker),
      MemberRecord(id: "claude-haiyin", name: "海印大脑", tool: .claude, path: "/tmp/b", role: .brain),
      MemberRecord(id: "claude-zhiliang", name: "知量大脑", tool: .claude, path: "/tmp/c", role: .brain),
      MemberRecord(id: "claude-clean-brain", name: "空闲大脑", tool: .claude, path: "/tmp/d", role: .brain),
      MemberRecord(id: "agy-t115", name: "T115工人", tool: .agy, path: "/tmp/e", role: .worker),
      MemberRecord(id: "qa-verifier", name: "验收员", tool: .codex, path: "/tmp/f", role: .qa),
    ]

    let hints: [String: MQMemberHint] = [
      "deploy-zhiyue": MQMemberHint(id: "deploy-zhiyue", displayName: "投产", isOnline: false),
      "unregistered-pane": MQMemberHint(id: "unregistered-pane", displayName: "临时分屏", isOnline: true),
      "claude-haiyin": MQMemberHint(id: "claude-haiyin", displayName: "海印大脑", isOnline: true),
      "claude-zhiliang": MQMemberHint(id: "claude-zhiliang", displayName: "知量大脑", isOnline: false),
      "agy-t115": MQMemberHint(id: "agy-t115", displayName: "T115工人", isOnline: true),
      "qa-verifier": MQMemberHint(id: "qa-verifier", displayName: "验收员", isOnline: true),
    ]

    let plan = MQMonitorSnapshot.backlogCleanupPlan(
      consumers: consumers,
      memberHints: hints,
      members: members
    )

    XCTAssertEqual(
      plan.remove.map(\.consumerId),
      ["deploy-zhiyue", "codex-ghost", "unregistered-pane"]
    )
    XCTAssertEqual(
      plan.seekToLatest.map(\.consumerId),
      ["brain", "worker", "qa", "role:brain", "brain:haiyin", "claude-haiyin", "claude-zhiliang"]
    )
    XCTAssertEqual(
      plan.skip.map(\.consumerId),
      ["role:qa", "claude-clean-brain", "agy-t115", "qa-verifier"]
    )
    XCTAssertEqual(plan.cleanableUnreadCount, 40 + 15 + 7 + 12 + 3 + 2 + 5 + 4 + 20 + 9)
  }

  func testCleanupBacklogAndReloadEndToEnd() throws {
    let (store, _) = try makeTempStore()
    let now = Date(timeIntervalSince1970: 1_765_003_000)

    for i in 1...3 {
      try store.publish(eventInput: MQEventInput(
        kind: .mention,
        from: "sender",
        to: ["*"],
        summary: "测试消息 \(i)"
      ))
    }

    // 预置 4 个消费组状态：离线、角色组、大脑个人组、在线工人
    try store.saveConsumer(MQConsumerState(consumerId: "deploy-zhiyue", topic: "event", committedSeq: 0))
    try store.saveConsumer(MQConsumerState(consumerId: "brain", topic: "event", committedSeq: 1))
    try store.saveConsumer(MQConsumerState(consumerId: "claude-haiyin", topic: "event", committedSeq: 0))
    try store.saveConsumer(MQConsumerState(consumerId: "agy-t115", topic: "event", committedSeq: 0))

    let members: [MemberRecord] = [
      MemberRecord(id: "deploy-zhiyue", name: "投产", tool: .codex, path: "/tmp/a", role: .worker),
      MemberRecord(id: "claude-haiyin", name: "海印大脑", tool: .claude, path: "/tmp/b", role: .brain),
      MemberRecord(id: "agy-t115", name: "T115工人", tool: .agy, path: "/tmp/c", role: .worker),
    ]
    let hints: [String: MQMemberHint] = [
      "deploy-zhiyue": MQMemberHint(id: "deploy-zhiyue", displayName: "投产", isOnline: false),
      "claude-haiyin": MQMemberHint(id: "claude-haiyin", displayName: "海印大脑", isOnline: true),
      "agy-t115": MQMemberHint(id: "agy-t115", displayName: "T115工人", isOnline: true),
    ]

    let before = MQMonitorSnapshot.load(store: store, memberHints: hints, members: members, now: now)
    XCTAssertEqual(before.backlogPlan.cleanableUnreadCount, 8) // 3 + 2 + 3，不含 agy-t115 的 3

    let (removed, sought, refreshed) = try MQMonitorSnapshot.cleanupBacklogAndReload(
      store: store,
      topic: "event",
      memberHints: hints,
      members: members,
      now: now
    )

    XCTAssertEqual(removed, 1)
    XCTAssertEqual(sought, 2)
    XCTAssertFalse(FileManager.default.fileExists(atPath: store.consumerStatePath(topic: "event", consumerId: "deploy-zhiyue")))
    XCTAssertNil(refreshed.consumers.first(where: { $0.consumerId == "deploy-zhiyue" }))

    let brainRow = try XCTUnwrap(refreshed.consumers.first(where: { $0.consumerId == "brain" }))
    XCTAssertEqual(brainRow.committedSeq, 3)
    XCTAssertEqual(brainRow.unreadCount, 0)

    let brainPersonalRow = try XCTUnwrap(refreshed.consumers.first(where: { $0.consumerId == "claude-haiyin" }))
    XCTAssertEqual(brainPersonalRow.committedSeq, 3)
    XCTAssertEqual(brainPersonalRow.unreadCount, 0)

    let workerRow = try XCTUnwrap(refreshed.consumers.first(where: { $0.consumerId == "agy-t115" }))
    XCTAssertEqual(workerRow.committedSeq, 0)
    XCTAssertEqual(workerRow.unreadCount, 3)

    XCTAssertEqual(refreshed.backlogPlan.cleanableUnreadCount, 0)
    XCTAssertEqual(refreshed.recentEvents.count, 3)
  }
}
