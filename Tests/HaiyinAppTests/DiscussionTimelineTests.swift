import XCTest
@testable import HaiyinApp
@testable import HaiyinCore

final class DiscussionTimelineTests: XCTestCase {
  private func stamp(_ minute: Int) -> String { String(format: "2026-12-13T16:%02d:00+08:00", minute) }

  private func event(_ minute: Int, _ kind: String, _ task: String, _ agent: String) -> HaiyinEvent {
    HaiyinEvent(ts: stamp(minute), kind: kind, project: "测试", task: task, agent: agent, by: "大脑",
              text: "记录 \(minute)", line: minute, date: ISO.date(stamp(minute)))
  }

  private func item(_ i: Int, _ from: String, to: [String] = [], ok: Bool = true,
                    text: String = "内容", error: String? = nil) -> ChatStore.TimelineItem {
    .init(room: "测试", kind: .group,
          message: ChatMessage(seq: i, ts: stamp(i), from: from, to: to, text: text, delivered: ok, error: error))
  }

  func testDispatchReviewAndMerge() {
    let events = [event(1, "dispatch", "T55", "codex-t55"), event(2, "dispatch", "T55", "codex-t55"),
                  event(3, "dispatch", "T56", "agy-t56"), event(8, "merge", "T55", "codex-t55"),
                  event(9, "merge", "T56", "agy-t56"), event(10, "dispatch", "T57", "codex-t57")]
    let items = [item(4, "Codex · T55"), item(5, "站长"), item(6, "agy-t56"), item(7, "Claude · 验收 T55")]
    let nodes = DiscussionNode.build(items: items, events: events, members: [], project: "测试")
    XCTAssertEqual(nodes.map(\.lane), [1, 2, 1, 0, 2, 1, 1, 2, 1])
    XCTAssertEqual(nodes.first?.summary, "记录 2")
    XCTAssertEqual(nodes.first?.messageID, items.first?.id)
    XCTAssertEqual(nodes.first { $0.kind == .merge }?.status, "用时 7 分钟")
    XCTAssertEqual(nodes.first { $0.kind == .review }?.key, "T55")
    XCTAssertEqual(nodes.first { $0.kind == .human }?.tracks.count, 2)
  }

  func testReceiptAndRetry() {
    let items = [item(1, "大脑 · 测试", to: ["codex-t54"], ok: false),
                 item(2, "system", ok: false, text: "第 1 条未能全部投递", error: "codex-t54：对方正忙"),
                 item(3, "大脑 · 测试", to: ["codex-t54"]), item(4, "codex-t54")]
    let nodes = DiscussionNode.build(items: items, events: [], members: [], project: "测试")
    XCTAssertEqual(nodes.map(\.id), [items[0].id, items[2].id, items[3].id])
    XCTAssertEqual(nodes.first?.status, "没有送达：对方正忙")
    XCTAssertEqual(nodes.filter(\.failed).count, 1)
    XCTAssertEqual(nodes.map(\.lane), [1, 1, 1])
    XCTAssertEqual(nodes.last?.tracks.first?.start, false)
  }

  /// 本机有真实的 haiyin 项目群时：整群（170 多条）连同派活 / 合并事件算一遍时间线要够快，
  /// 未投递节点都带上原因；没有就跳过
  func testRealProjectGroupIfPresent() throws {
    let members = MemberStore.load()
    guard let thread = ChatStore.listThreads(members: members).first(where: { $0.project == "haiyin" }) else {
      throw XCTSkip("本机没有 haiyin 项目群")
    }
    let items = ChatStore.timeline(of: thread)
    let text = (try? String(contentsOfFile: AgentPaths.eventsFile, encoding: .utf8)) ?? ""
    let events = text.split(separator: "\n").enumerated().compactMap { i, line -> HaiyinEvent? in
      guard var e = try? JSONDecoder().decode(HaiyinEvent.self, from: Data(line.utf8)) else { return nil }
      e.line = i
      e.date = ISO.date(e.ts)
      return e
    }
    let start = Date()
    let nodes = DiscussionNode.build(items: items, events: events, members: members, project: "haiyin")
    let cost = Date().timeIntervalSince(start)
    print("真实项目群：\(items.count) 条消息、\(events.count) 条事件 → \(nodes.count) 个节点，用时 \(Int(cost * 1000)) 毫秒")
    XCTAssertGreaterThan(nodes.count, 0)
    XCTAssertLessThan(cost, 0.5)
    XCTAssertLessThanOrEqual(nodes.map { $0.tracks.count }.max() ?? 0, 5)
    for node in nodes where node.failed { XCTAssertTrue(node.status.hasPrefix("没有送达")) }
    // T57b 回归：真实项目群里绝不再把成员 ID agy-t57c 误截成 T57c 标签
    XCTAssertFalse(nodes.contains { $0.key == "T57c" }, "不应再把 agy-t57c 截成 T57c 标签")
  }

  func testConcurrentTasksReuseLanes() {
    let events = (1...7).flatMap { i in
      [event(i, "dispatch", "T\(i)", "工人\(i)"), event(i + 10, "merge", "T\(i)", "工人\(i)")]
    }
    let nodes = DiscussionNode.build(items: [item(8, "站长")], events: events, members: [], project: "测试")
    XCTAssertEqual(nodes.first { $0.kind == .human }?.overflow, 2)
    XCTAssertLessThanOrEqual(nodes.map { $0.tracks.count }.max() ?? 0, 5)
  }

  func testCrossProjectThinTrackAndHumanMainline() {
    let cross = MemberRecord(id: "claude-wechatkb", name: "Claude · 微信流迁移", tool: .claude,
                             path: "/tmp/WeChatKB", project: "WeChatKB", role: .brain, updatedAt: stamp(1))
    let brain = MemberRecord(id: "claude-brain", name: "大脑 · 测试", tool: .claude,
                             path: "/tmp/test", project: "测试", role: .brain, updatedAt: stamp(1))
    let items = [
      item(1, "大脑 · 测试", to: ["Claude · 微信流迁移"], text: "请确认接口"),
      item(2, "站长", text: "按新方案来"),
      item(3, "Claude · 微信流迁移", to: ["大脑 · 测试"], text: "收到，已按约定改好")
    ]
    let nodes = DiscussionNode.build(items: items, events: [], members: [brain, cross], project: "测试")
    XCTAssertEqual(nodes.count, 3)
    XCTAssertEqual(nodes[0].key, "@Claude · 微信流迁移")
    XCTAssertEqual(nodes[0].tracks.first?.thin, true)
    XCTAssertEqual(nodes[0].tracks.first?.start, true)
    XCTAssertEqual(nodes[1].kind, DiscussionNode.Kind.human)
    XCTAssertEqual(nodes[1].lane, 0)
    XCTAssertEqual(nodes[2].tracks.first?.thin, true)
    XCTAssertEqual(nodes[2].tracks.first?.end, true)
  }

  func testLargeThreadPerformance() {
    var items: [ChatStore.TimelineItem] = []
    var events: [HaiyinEvent] = []
    for i in 1...200 {
      let minute = i % 60
      let hour = 10 + (i / 60)
      let ts = String(format: "2026-12-13T%02d:%02d:00+08:00", hour, minute)
      let task = "T\(10 + (i % 12))"
      let from = i % 3 == 0 ? "大脑 · 测试" : (i % 7 == 0 ? "站长" : "codex-\(task.lowercased())")
      let to = i % 3 == 0 ? ["codex-\(task.lowercased())"] : ["大脑 · 测试"]
      items.append(.init(room: "测试", kind: .group,
                         message: ChatMessage(seq: i, ts: ts, from: from, to: to, text: "\(task) 进展第 \(i) 条", delivered: i % 19 != 0, error: i % 19 == 0 ? "对方正忙" : nil)))
      if i % 10 == 1 {
        events.append(HaiyinEvent(ts: ts, kind: "dispatch", project: "测试", task: task, agent: "codex-\(task.lowercased())", by: "大脑", text: "派活 \(task)", line: i, date: ISO.date(ts)))
      } else if i % 10 == 9 {
        events.append(HaiyinEvent(ts: ts, kind: "merge", project: "测试", task: task, agent: "codex-\(task.lowercased())", by: "大脑", text: "合并 \(task)", line: i + 1000, date: ISO.date(ts)))
      }
    }
    let start = Date()
    let nodes = DiscussionNode.build(items: items, events: events, members: [], project: "测试")
    let cost = Date().timeIntervalSince(start)
    XCTAssertGreaterThanOrEqual(nodes.count, 200)
    XCTAssertLessThan(cost, 0.2)
    XCTAssertLessThanOrEqual(nodes.map { $0.tracks.count }.max() ?? 0, 5)
  }

  /// T57b：以 members.json 登记的任务号为准，绝不从成员 ID 末尾乱截字母（如 agy-t57c 不能变 T57c），截不出来就不显示标签
  func testMemberRegisteredTaskNoFalseSuffix() {
    let brain = MemberRecord(id: "claude-haiyin", name: "claude-haiyin", tool: .claude,
                             path: "/tmp/haiyin", project: "haiyin", role: .brain, updatedAt: stamp(1))
    let workerT57 = MemberRecord(id: "agy-t57c", name: "agy · T57（Neon High）", tool: .agy,
                                 path: "/Users/test/Documents/海印/worktrees/haiyin/T57-agy",
                                 project: "haiyin", role: .worker, updatedAt: stamp(1))
    let workerNoTask = MemberRecord(id: "agy-t99z", name: "agy · 临时调试", tool: .agy,
                                    path: "/tmp/haiyin",
                                    project: "haiyin", role: .worker, updatedAt: stamp(1))

    let events = [
      HaiyinEvent(ts: stamp(1), kind: "dispatch", project: "haiyin", task: "T57", agent: "agy-t57c", by: "claude-haiyin", text: "派活 T57", line: 1, date: ISO.date(stamp(1))),
      HaiyinEvent(ts: stamp(8), kind: "merge", project: "haiyin", task: "T57", agent: "agy-t57c", by: "claude-haiyin", commit: "8fd1ca3", text: "合并 T57", line: 2, date: ISO.date(stamp(8)))
    ]
    let items: [ChatStore.TimelineItem] = [
      .init(room: "haiyin", kind: .group,
            message: ChatMessage(seq: 1, ts: stamp(8), from: "claude-haiyin", to: ["agy · T57（Neon High）"], text: "收到，已合并装机", delivered: true)),
      .init(room: "haiyin", kind: .group,
            message: ChatMessage(seq: 2, ts: stamp(10), from: "claude-haiyin", to: ["agy · 临时调试"], text: "帮忙看下日志", delivered: true))
    ]

    let nodes = DiscussionNode.build(items: items, events: events, members: [brain, workerT57, workerNoTask], project: "haiyin")
    // 合并同秒发给 agy-t57c 的消息必须归 T57，绝不是 T57c
    let afterMerge = nodes.first { $0.messageSeq == 1 }
    XCTAssertEqual(afterMerge?.key, "T57")
    XCTAssertEqual(afterMerge?.tool, .agy)

    // 没有登记任务号的 agy-t99z，不从 id 截成 T99z，归为 @成员（界面不显示任务号胶囊）
    let noTaskNode = nodes.first { $0.messageSeq == 2 }
    XCTAssertEqual(noTaskNode?.key, "@agy · 临时调试")
    XCTAssertEqual(noTaskNode?.waitingReply, true)
    XCTAssertEqual(noTaskNode?.tool, .agy)

    // 合并节点带用时胶囊与 commit
    let mergeNode = nodes.first { $0.kind == .merge }
    XCTAssertEqual(mergeNode?.durationText, "用时 7 分钟")
    XCTAssertEqual(mergeNode?.commit, "8fd1ca3")
    XCTAssertEqual(mergeNode?.mergesToMain, true)
  }
}
