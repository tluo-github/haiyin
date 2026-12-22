import Foundation
import XCTest
@testable import HaiyinCore

final class MQTests: XCTestCase {
  private var tempRoot: URL!
  private var savedEnv: [String: String] = [:]

  override func setUpWithError() throws {
    tempRoot = FileManager.default.temporaryDirectory
      .appendingPathComponent("haiyin-mq-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)

    let envOverrides: [String: String] = [
      "HAIYIN_BASE_DIR": tempRoot.appendingPathComponent(".haiyin").path,
      "HAIYIN_DOCS_DIR": tempRoot.appendingPathComponent("Documents/海印").path,
      "HAIYIN_WORKTREES_ROOT": tempRoot.appendingPathComponent("Documents/海印/worktrees").path,
    ]
    for (k, v) in envOverrides {
      if let old = ProcessInfo.processInfo.environment[k] {
        savedEnv[k] = old
      }
      setenv(k, v, 1)
    }
    try XCTSkipUnless(HaiyinPaths.base.contains(tempRoot.lastPathComponent), "MQ 测试必须使用独立临时目录")
  }

  override func tearDownWithError() throws {
    for key in ["HAIYIN_BASE_DIR", "HAIYIN_DOCS_DIR", "HAIYIN_WORKTREES_ROOT"] {
      if let old = savedEnv[key] {
        setenv(key, old, 1)
      } else {
        unsetenv(key)
      }
    }
    if let tempRoot {
      try? FileManager.default.removeItem(at: tempRoot)
    }
  }

  // MARK: - 1. 多线程并发发布 100 条事件：seq 严格 1..100、零丢失、零损坏 JSON

  func testConcurrentPublish100EventsStrictMonotonicSeq() throws {
    let store = MQStore(baseDir: tempRoot.appendingPathComponent("mq-concurrent").path)
    let count = 100
    let group = DispatchGroup()
    let lock = NSLock()
    var errors: [Error] = []
    var publishedSeqs: [UInt64] = []

    for i in 0..<count {
      group.enter()
      DispatchQueue.global(qos: .userInitiated).async {
        defer { group.leave() }
        do {
          let ev = try store.publish(
            topic: "event",
            eventInput: MQEventInput(
              kind: .system,
              priority: .normal,
              from: "worker-\(i)",
              to: ["role:brain"],
              summary: "并发事件 #\(i)"
            )
          )
          lock.lock()
          publishedSeqs.append(ev.seq)
          lock.unlock()
        } catch {
          lock.lock()
          errors.append(error)
          lock.unlock()
        }
      }
    }

    XCTAssertEqual(group.wait(timeout: .now() + 30), .success, "并发发布超时")
    XCTAssertTrue(errors.isEmpty, "并发发布不应报错：\(errors)")

    // 校验返回值 seq 严格连续 1..100
    XCTAssertEqual(publishedSeqs.sorted(), Array(UInt64(1)...UInt64(count)))

    // 逐行校验磁盘 log.jsonl 每一行都是完整合法 JSON，零损坏、零丢失
    let raw = try String(contentsOfFile: store.topicLogPath("event"), encoding: .utf8)
    let lines = raw.split(separator: "\n", omittingEmptySubsequences: true)
    XCTAssertEqual(lines.count, count)
    let decoder = JSONDecoder()
    var diskSeqs: [UInt64] = []
    for line in lines {
      let ev = try decoder.decode(MQEvent.self, from: Data(line.utf8))
      diskSeqs.append(ev.seq)
      XCTAssertEqual(ev.id, MQEvent.makeId(topic: "event", seq: ev.seq))
    }
    XCTAssertEqual(diskSeqs, Array(UInt64(1)...UInt64(count)))
  }

  // MARK: - 2. 半行尾部容错 & dedupeKey 幂等去重

  func testIncompleteTrailingLineIgnoredAndDedupeKeyIdempotent() throws {
    let store = MQStore(baseDir: tempRoot.appendingPathComponent("mq-dedupe").path)

    let first = try store.publish(eventInput: MQEventInput(
      kind: .mention,
      priority: .urgent,
      from: "worker-a",
      to: ["role:brain"],
      summary: "第一次发布",
      dedupeKey: "chat:haiyin:1"
    ))
    let dup = try store.publish(eventInput: MQEventInput(
      kind: .mention,
      priority: .urgent,
      from: "worker-a",
      to: ["role:brain"],
      summary: "重复发布（应幂等）",
      dedupeKey: "chat:haiyin:1"
    ))
    XCTAssertEqual(first.seq, 1)
    XCTAssertEqual(dup.seq, first.seq)
    XCTAssertEqual(dup.summary, "第一次发布")
    XCTAssertEqual(store.readEvents().count, 1)

    // 不同的 dedupeKey 绝不误吞
    let second = try store.publish(eventInput: MQEventInput(
      kind: .mention,
      priority: .urgent,
      from: "worker-a",
      to: ["role:brain"],
      summary: "新事件",
      dedupeKey: "chat:haiyin:2"
    ))
    XCTAssertEqual(second.seq, 2)

    // 模拟崩溃残留未写完的半行（无换行符）
    let logPath = store.topicLogPath("event")
    let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: logPath))
    try handle.seekToEnd()
    try handle.write(contentsOf: Data(#"{"seq":999,"broken":tru"#.utf8))
    try handle.close()

    // 读取安全忽略半行
    XCTAssertEqual(store.readEvents().map(\.seq), [1, 2])

    // 后续再 publish 自动换行落盘，不污染新事件
    let third = try store.publish(eventInput: MQEventInput(
      kind: .system,
      from: "system",
      to: ["role:brain"],
      summary: "恢复后的新事件"
    ))
    XCTAssertEqual(third.seq, 3)
    XCTAssertEqual(store.readEvents().map(\.seq), [1, 2, 3])
  }

  // MARK: - 3. 跨群 @ 路由：zhiyue / WeChatKB / 跨项目群统一进 event Topic，一条不漏

  func testCrossGroupMentionRoutingZeroLoss() throws {
    let brain = MemberRecord(
      id: "agy-haiyin-brain",
      name: "agy-haiyin-brain",
      tool: .agy,
      sessionId: "PANE-BRAIN",
      path: "/tmp/haiyin",
      project: "haiyin",
      role: .brain
    )
    let worker = MemberRecord(
      id: "codex-worker",
      name: "codex-worker",
      tool: .codex,
      sessionId: "PANE-W1",
      path: "/tmp/zhiyue",
      project: "zhiyue",
      role: .worker
    )
    try MemberStore.save([brain, worker])

    let zhiyue = try ChatStore.ensureProjectRoom(project: "zhiyue")
    let wechatKB = try ChatStore.ensureProjectRoom(project: "WeChatKB")
    let cross = try ChatStore.createRoom(
      room: "跨项目同步",
      kind: .group,
      topic: "全站同步",
      creator: "codex-worker",
      members: ["agy-haiyin-brain"]
    )

    let longBody = "第一行汇报\n第二行详细内容\n" + String(repeating: "细节", count: 160)
    let (m1, abs1) = try ChatStore.appendMessage(
      room: zhiyue.room, kind: .group, from: "codex-worker",
      to: ["agy-haiyin-brain"], body: "知阅有进展", delivered: false,
      mentions: ["agy-haiyin-brain"]
    )
    let (m2, abs2) = try ChatStore.appendMessage(
      room: wechatKB.room, kind: .group, from: "codex-worker",
      to: ["agy-haiyin-brain"], body: longBody, delivered: false,
      mentions: ["agy-haiyin-brain"]
    )
    let (m3, _) = try ChatStore.appendMessage(
      room: cross.room, kind: .group, from: "codex-worker",
      to: ["agy-haiyin-brain"], body: "跨群 @ 大脑", delivered: false,
      mentions: ["agy-haiyin-brain"]
    )
    XCTAssertNil(abs1)
    XCTAssertNotNil(abs2)

    // 大脑只用 --for agy-haiyin-brain,role:brain 消费 event Topic，三个群一条都不漏
    let claimed = try MQStore.shared.claim(
      topic: MQStore.defaultTopic,
      consumerId: "brain",
      matchTargets: ["agy-haiyin-brain", "role:brain"]
    )
    XCTAssertEqual(claimed.count, 3)
    XCTAssertEqual(claimed.map(\.kind), [.mention, .mention, .mention])
    XCTAssertEqual(claimed.map(\.priority), [.urgent, .urgent, .urgent])
    XCTAssertEqual(claimed.map(\.room), [zhiyue.room, wechatKB.room, cross.room])
    XCTAssertEqual(claimed[0].dedupeKey, "chat:\(zhiyue.room):\(m1.seq)")
    XCTAssertEqual(claimed[1].dedupeKey, "chat:\(wechatKB.room):\(m2.seq)")
    XCTAssertEqual(claimed[2].dedupeKey, "chat:\(cross.room):\(m3.seq)")
    XCTAssertEqual(claimed[1].file, abs2)

    // 验证大脑角色附加路由标签 role:brain 与 brain:<project>
    XCTAssertTrue(claimed[0].to.contains("agy-haiyin-brain"))
    XCTAssertTrue(claimed[0].to.contains("role:brain"))
    XCTAssertTrue(claimed[0].to.contains("brain:zhiyue"))
    XCTAssertTrue(claimed[1].to.contains("brain:WeChatKB"))
  }

  // MARK: - 4. 未 ack 模拟崩溃 / 换大脑：租约过期自动重领，ack 后不再重复

  func testLeaseExpiryRedeliveryAndBrainHandoverNeverDropsToDeadLetter() throws {
    let store = MQStore(baseDir: tempRoot.appendingPathComponent("mq-lease").path)
    let t0 = Date(timeIntervalSince1970: 1_765_100_000)

    _ = try store.publish(eventInput: MQEventInput(
      kind: .mention, priority: .urgent, from: "w1", to: ["role:brain"], summary: "重要汇报 1"
    ))
    _ = try store.publish(eventInput: MQEventInput(
      kind: .ask, priority: .urgent, from: "站长", to: ["role:brain"], summary: "站长拍板 2"
    ))

    // 上一任大脑领走消息，但未 ack 就崩溃/额度用尽
    let firstBatch = try store.claim(
      consumerId: "brain",
      matchTargets: ["role:brain"],
      leaseSeconds: 60,
      now: t0
    )
    XCTAssertEqual(firstBatch.map(\.seq), [1, 2])
    let stateAfterClaim = try store.loadConsumer(consumerId: "brain")
    XCTAssertEqual(stateAfterClaim.committedSeq, 0)
    XCTAssertEqual(stateAfterClaim.inflight.count, 2)

    // 租约未过期时，不会重复领到
    let midBatch = try store.claim(
      consumerId: "brain",
      matchTargets: ["role:brain"],
      leaseSeconds: 60,
      now: t0.addingTimeInterval(30)
    )
    XCTAssertTrue(midBatch.isEmpty)

    // 模拟反复 12 次大脑超时未 ack（验证普通大脑租约重领绝不误进死信）
    var currentTime = t0
    for attempt in 2...13 {
      currentTime = currentTime.addingTimeInterval(61)
      let redelivered = try store.claim(
        consumerId: "brain",
        matchTargets: ["role:brain"],
        leaseSeconds: 60,
        now: currentTime
      )
      XCTAssertEqual(redelivered.map(\.seq), [1, 2], "第 \(attempt) 次重领应完整拿到未 ack 事件")
      let st = try store.loadConsumer(consumerId: "brain")
      XCTAssertTrue(st.deadLetters.isEmpty, "普通大脑超时重领不应进死信")
      XCTAssertEqual(st.inflightEntry(for: 1)?.deliveryCount, attempt)
    }

    // 下一任大脑处理完并显式 ack
    let ackRes = try store.ack(consumerId: "brain", seqs: [1, 2], now: currentTime.addingTimeInterval(5))
    XCTAssertEqual(ackRes.acked, [1, 2])
    XCTAssertEqual(ackRes.state.committedSeq, 2)
    XCTAssertTrue(ackRes.state.inflight.isEmpty)

    // ack 后即使租约时间过了，也不再重复投递
    let afterAck = try store.claim(
      consumerId: "brain",
      matchTargets: ["role:brain"],
      leaseSeconds: 60,
      now: currentTime.addingTimeInterval(300)
    )
    XCTAssertTrue(afterAck.isEmpty)
  }

  // MARK: - 5. 乱序 ack 与连续 committedSeq 压缩推进（含无关事件安全跳过）

  func testOutOfOrderAckAndCommittedSeqCompression() throws {
    let store = MQStore(baseDir: tempRoot.appendingPathComponent("mq-compress").path)

    // 1:无关, 2:命中, 3:无关, 4:命中, 5:无关, 6:命中
    _ = try store.publish(eventInput: MQEventInput(kind: .mention, from: "a", to: ["other"], summary: "e1"))
    _ = try store.publish(eventInput: MQEventInput(kind: .mention, from: "a", to: ["brain"], summary: "e2"))
    _ = try store.publish(eventInput: MQEventInput(kind: .mention, from: "a", to: ["other"], summary: "e3"))
    _ = try store.publish(eventInput: MQEventInput(kind: .mention, from: "a", to: ["brain"], summary: "e4"))
    _ = try store.publish(eventInput: MQEventInput(kind: .mention, from: "a", to: ["other"], summary: "e5"))
    _ = try store.publish(eventInput: MQEventInput(kind: .mention, from: "a", to: ["brain"], summary: "e6"))

    let claimed = try store.claim(consumerId: "brain", matchTargets: ["brain"], limit: 10)
    XCTAssertEqual(claimed.map(\.seq), [2, 4, 6])

    // 仅跳过前置无关的 1；2 未确认，committedSeq 必须停在 1，绝不跨过 2
    var state = try store.loadConsumer(consumerId: "brain")
    XCTAssertEqual(state.committedSeq, 1)

    // 先 ack 6（乱序）：committedSeq 仍停在 1
    state = try store.ack(consumerId: "brain", seqs: [6]).state
    XCTAssertEqual(state.committedSeq, 1)
    XCTAssertEqual(state.ackedSeqs, [6])

    // 再 ack 4（乱序）：2 仍未确认，committedSeq 仍停在 1
    state = try store.ack(consumerId: "brain", seqs: [4]).state
    XCTAssertEqual(state.committedSeq, 1)
    XCTAssertEqual(state.ackedSeqs, [4, 6])

    // 最后 ack 2：连续压缩 2(acked) + 3(skipped) + 4(acked) + 5(skipped) + 6(acked) -> committedSeq = 6
    state = try store.ack(consumerId: "brain", seqs: [2]).state
    XCTAssertEqual(state.committedSeq, 6)
    XCTAssertTrue(state.ackedSeqs.isEmpty)
    XCTAssertTrue(state.skippedSeqs.isEmpty)
    XCTAssertTrue(state.inflight.isEmpty)

    // 验证 status 统计准确
    let st = store.status(consumerId: "brain")
    XCTAssertEqual(st.totalEvents, 6)
    XCTAssertEqual(st.latestSeq, 6)
    XCTAssertEqual(st.consumers.first?.committedSeq, 6)
    XCTAssertEqual(st.consumers.first?.unreadCount, 0)
    XCTAssertEqual(st.consumers.first?.inflightCount, 0)
  }

  // MARK: - 6. 重启不跳过积压 & 显式 --from-now 才跳过

  func testRestartDoesNotSkipBacklogUnlessFromNow() throws {
    let store = MQStore(baseDir: tempRoot.appendingPathComponent("mq-backlog").path)
    _ = try store.publish(eventInput: MQEventInput(kind: .system, from: "s", to: ["brain"], summary: "积压 1"))
    _ = try store.publish(eventInput: MQEventInput(kind: .system, from: "s", to: ["brain"], summary: "积压 2"))

    // 新建消费者默认从 1 开始，绝不跳过积压
    let normal = try store.claim(consumerId: "brain-default", matchTargets: ["brain"])
    XCTAssertEqual(normal.map(\.seq), [1, 2])

    // 显式 seekToLatest（对应 --from-now）才跳过历史
    _ = try store.seekToLatest(consumerId: "brain-from-now")
    XCTAssertTrue(try store.claim(consumerId: "brain-from-now", matchTargets: ["brain"]).isEmpty)

    _ = try store.publish(eventInput: MQEventInput(kind: .system, from: "s", to: ["brain"], summary: "新消息 3"))
    let fresh = try store.claim(consumerId: "brain-from-now", matchTargets: ["brain"])
    XCTAssertEqual(fresh.map(\.seq), [3])
  }

  // MARK: - 7. 拍板答复 & Hook 状态变化 & 工人空闲自动补推 + 死信端到端测试

  func testAskAnswerAndHookStateAndWorkerAutoPush() throws {
    let worker = MemberRecord(
      id: "codex-t92",
      name: "codex-t92",
      tool: .codex,
      sessionId: "PANE-WORKER",
      path: "/tmp/haiyin",
      project: "haiyin",
      role: .worker
    )
    let brain = MemberRecord(
      id: "agy-haiyin-brain",
      name: "agy-haiyin-brain",
      tool: .agy,
      sessionId: "PANE-BRAIN",
      path: "/tmp/haiyin",
      project: "haiyin",
      role: .brain
    )
    try MemberStore.save([brain, worker])

    // 7a. 站长答复拍板自动发布 kind: ask / urgent 事件
    let ask = try AskStore.create(project: "haiyin", task: "T92", asker: "agy-haiyin-brain", question: "采用哪个方案？", options: ["方案 A", "方案 B"])
    _ = try AskStore.resolve(ask.id, text: "方案 B")

    let askEvents = try MQStore.shared.claim(consumerId: "brain-ask", matchTargets: ["role:brain"])
    XCTAssertEqual(askEvents.count, 1)
    let askEv = try XCTUnwrap(askEvents.first)
    XCTAssertEqual(askEv.kind, .ask)
    XCTAssertEqual(askEv.priority, .urgent)
    XCTAssertEqual(askEv.dedupeKey, "ask:haiyin:\(ask.id):answered")
    XCTAssertTrue(askEv.to.contains("agy-haiyin-brain"))
    XCTAssertTrue(askEv.to.contains("role:brain"))
    XCTAssertTrue(askEv.to.contains("brain:haiyin"))
    XCTAssertEqual(askEv.file, ask.path)
    _ = try MQStore.shared.ack(consumerId: "brain-ask", seqs: [askEv.seq])

    // 7b. Hook 状态变化（Stop -> done 走 90 秒降噪暂存、满窗发布；PermissionRequest -> waiting urgent、StopFailure -> error urgent 立即推）
    let now = Date(timeIntervalSince1970: 1_765_150_000)
    let stopRec = HookStateRecord(
      tool: .codex, sessionId: "s1", cwd: "/tmp/haiyin", paneId: "PANE-WORKER",
      event: "Stop", state: .done, lastReply: "完成了", updatedAt: HaiyinTime.iso(now), updatedAtEpoch: now.timeIntervalSince1970
    )
    let r1 = MQHookBridge.handleIngestedHook(record: stopRec, previousState: .working, store: .shared, members: [brain, worker], now: now)
    XCTAssertNil(r1.publishedStateEvent, "Stop -> done 不应立即推，应进入 90 秒降噪暂存")
    XCTAssertTrue(r1.pendingDoneStaged)
    let flushedDone = try MQStore.shared.flushDuePendingDone(now: now.addingTimeInterval(90), members: [brain, worker])
    XCTAssertEqual(flushedDone.count, 1)
    XCTAssertEqual(flushedDone.first?.kind, .state)
    XCTAssertEqual(flushedDone.first?.priority, .normal)
    XCTAssertEqual(flushedDone.first?.payload?["agentId"], "codex-t92")
    XCTAssertEqual(flushedDone.first?.payload?["state"], "done")
    XCTAssertTrue(flushedDone.first?.to.contains("brain:haiyin") == true)

    // 同状态重复 Stop（done -> done）不重复刷屏也不重复暂存
    let rDup = MQHookBridge.handleIngestedHook(record: stopRec, previousState: .done, store: .shared, members: [brain, worker], now: now)
    XCTAssertNil(rDup.publishedStateEvent)
    XCTAssertFalse(rDup.pendingDoneStaged)

    // waiting 标 urgent 并立即推送
    let waitRec = HookStateRecord(
      tool: .claude, sessionId: "s1", cwd: "/tmp/haiyin", paneId: "PANE-WORKER",
      event: "PermissionRequest", state: .waiting, waitingDetail: "Bash: rm -rf", updatedAt: HaiyinTime.iso(now), updatedAtEpoch: now.timeIntervalSince1970
    )
    let rWait = MQHookBridge.handleIngestedHook(record: waitRec, previousState: .working, store: .shared, members: [brain, worker], now: now)
    XCTAssertEqual(rWait.publishedStateEvent?.priority, .urgent)
    XCTAssertEqual(rWait.publishedStateEvent?.payload?["waitingDetail"], "Bash: rm -rf")

    // error 即使原状态也是 error 仍要立即报 urgent
    let errRec = HookStateRecord(
      tool: .claude, sessionId: "s1", cwd: "/tmp/haiyin", paneId: "PANE-WORKER",
      event: "StopFailure", state: .error, errorDetail: "rate limit", updatedAt: HaiyinTime.iso(now), updatedAtEpoch: now.timeIntervalSince1970
    )
    let rErr = MQHookBridge.handleIngestedHook(record: errRec, previousState: .error, store: .shared, members: [brain, worker], now: now)
    XCTAssertEqual(rErr.publishedStateEvent?.priority, .urgent)
    XCTAssertEqual(rErr.publishedStateEvent?.payload?["errorDetail"], "rate limit")

    // 7c. 非大脑成员 Stop 空闲自动补推未 ack mention，成功立刻 ack
    let room = try ChatStore.ensureProjectRoom(project: "haiyin")
    _ = try ChatStore.appendMessage(
      room: room.room, kind: .group, from: "agy-haiyin-brain",
      to: ["codex-t92"], body: "请顺便检查下日志", delivered: false,
      mentions: ["codex-t92"]
    )
    var pushedLines: [(String, String)] = []
    let rPush = MQHookBridge.handleIngestedHook(
      record: stopRec,
      previousState: .working,
      store: .shared,
      members: [brain, worker],
      deliverLine: { paneId, line in
        pushedLines.append((paneId, line))
      }
    )
    XCTAssertEqual(rPush.autoPushedSeqs.count, 1)
    XCTAssertEqual(pushedLines.count, 1)
    XCTAssertEqual(pushedLines.first?.0, "PANE-WORKER")
    XCTAssertTrue(pushedLines.first?.1.contains("请顺便检查下日志") == true)

    // 再次 Stop 不重复补推
    let rPushAgain = MQHookBridge.handleIngestedHook(
      record: stopRec,
      previousState: .working,
      store: .shared,
      members: [brain, worker],
      deliverLine: { paneId, line in
        pushedLines.append((paneId, line))
      }
    )
    XCTAssertTrue(rPushAgain.autoPushedSeqs.isEmpty)
    XCTAssertEqual(pushedLines.count, 1)

    // 7d. 自动推终端连续失败 10 次移入死信
    enum MockPushError: Error { case paneUnreachable }
    _ = try ChatStore.appendMessage(
      room: room.room, kind: .group, from: "agy-haiyin-brain",
      to: ["codex-t92"], body: "不可达测试消息", delivered: false,
      mentions: ["codex-t92"]
    )
    for _ in 0..<MQStore.defaultMaxPushRetries {
      let res = MQHookBridge.handleIngestedHook(
        record: stopRec,
        previousState: .working,
        store: .shared,
        members: [brain, worker],
        deliverLine: { _, _ in throw MockPushError.paneUnreachable }
      )
      XCTAssertEqual(res.failedPushSeqs.count, 1)
    }
    let workerStatus = MQStore.shared.status(consumerId: "codex-t92")
    XCTAssertEqual(workerStatus.consumers.first?.deadLetterCount, 1)
  }

  // MARK: - 7e. T166：Stop 时补推 haiyin send 排队的 input 原文（大脑与工人都补推，按 seq，ack 后不重复）

  func testStopFlushesQueuedInputsForBrainAndWorker() throws {
    let worker = MemberRecord(id: "claude-t166", name: "claude-t166", tool: .claude, sessionId: "PANE-W", path: "/tmp/haiyin", project: "haiyin", role: .worker)
    let brain = MemberRecord(id: "claude-brain", name: "claude-brain", tool: .claude, sessionId: "PANE-B", path: "/tmp/haiyin", project: "haiyin", role: .brain)
    let members = [brain, worker]
    let store = MQStore(baseDir: tempRoot.appendingPathComponent("mq-input").path)
    let now = Date()

    func queue(_ to: AgentPresence, _ text: String) throws {
      _ = try HaiyinCoordinator.sendWithPresences(member: to.id, body: text, presences: [to], store: store, now: now)
    }
    func presence(_ m: MemberRecord) -> AgentPresence {
      AgentPresence(
        id: m.id, name: m.name, tool: m.tool, role: m.role, project: m.project, path: m.path,
        pane: ITermPane(window: 1, tab: 1, pane: 1, sessionId: m.sessionId ?? "", tty: "", path: m.path, name: ""),
        state: .working
      )
    }
    let longText = "多行第一段\n第二段\n" + String(repeating: "长", count: 600)
    try queue(presence(worker), "第一条原文")
    try queue(presence(brain), "给大脑的话")
    try queue(presence(worker), longText)
    // 顺带一条 mention：input 先推，mention 后推
    _ = try store.publish(eventInput: MQEventInput(kind: .mention, from: "claude-brain", to: ["claude-t166"], summary: "群里 @ 你"))

    func stop(_ pane: String) -> HookStateRecord {
      HookStateRecord(
        tool: .claude, sessionId: "s-\(pane)", cwd: "/tmp/haiyin", paneId: pane,
        event: "Stop", state: .done, updatedAt: HaiyinTime.iso(now), updatedAtEpoch: now.timeIntervalSince1970
      )
    }

    var pasted: [(String, String)] = []
    var lines: [(String, String)] = []
    let rw = MQHookBridge.handleIngestedHook(
      record: stop("PANE-W"), previousState: .working, store: store, members: members, now: now,
      deliverLine: { lines.append(($0, $1)) },
      deliverText: { pasted.append(($0, $1)) }
    )
    XCTAssertEqual(pasted.count, 1, "多条 input 一次补推")
    XCTAssertEqual(pasted.first?.0, "PANE-W")
    XCTAssertEqual(pasted.first?.1, "第一条原文\n\n" + longText, "原文、按 seq 顺序拼接")
    XCTAssertEqual(lines.count, 1, "input 之后照旧补推 mention")
    XCTAssertTrue(lines.first?.1.contains("群里 @ 你") == true)
    XCTAssertEqual(rw.autoPushedSeqs.count, 3)

    // 大脑：input 也补推（mention 规则不变：大脑不补推 mention）
    let rb = MQHookBridge.handleIngestedHook(
      record: stop("PANE-B"), previousState: .working, store: store, members: members, now: now,
      deliverLine: { lines.append(($0, $1)) },
      deliverText: { pasted.append(($0, $1)) }
    )
    XCTAssertEqual(pasted.count, 2)
    XCTAssertEqual(pasted.last?.0, "PANE-B")
    XCTAssertEqual(pasted.last?.1, "给大脑的话")
    XCTAssertEqual(rb.autoPushedSeqs.count, 1)
    XCTAssertEqual(lines.count, 1)

    // ack 后再 Stop 不重复
    _ = MQHookBridge.handleIngestedHook(
      record: stop("PANE-W"), previousState: .working, store: store, members: members, now: now,
      deliverLine: { lines.append(($0, $1)) },
      deliverText: { pasted.append(($0, $1)) }
    )
    _ = MQHookBridge.handleIngestedHook(
      record: stop("PANE-B"), previousState: .working, store: store, members: members, now: now,
      deliverLine: { lines.append(($0, $1)) },
      deliverText: { pasted.append(($0, $1)) }
    )
    XCTAssertEqual(pasted.count, 2)
    XCTAssertEqual(lines.count, 1)
  }

  // MARK: - 7e2. T181：工人挂着监听时 Stop 不补推 mention、直接 ack；input 照旧补推

  func testStopAcksMentionsWithoutTypingWhenWorkerIsWatching() throws {
    let worker = MemberRecord(id: "claude-t181", name: "工人", tool: .claude, sessionId: "PANE-W", path: "/tmp/haiyin", project: "haiyin", role: .worker)
    let store = MQStore(baseDir: tempRoot.appendingPathComponent("mq-watch").path)
    let now = Date()
    func mention(_ text: String) throws {
      _ = try store.publish(eventInput: MQEventInput(kind: .mention, from: "claude-brain", to: ["claude-t181"], summary: text))
    }
    var lines: [String] = []
    var pasted: [String] = []
    func stop(watched: Set<String>) -> MQHookBridge.Result {
      MQHookBridge.handleIngestedHook(
        record: HookStateRecord(
          tool: .claude, sessionId: "s-w", cwd: "/tmp/haiyin", paneId: "PANE-W",
          event: "Stop", state: .done, updatedAt: HaiyinTime.iso(now), updatedAtEpoch: now.timeIntervalSince1970
        ),
        previousState: .working, store: store, members: [worker], now: now,
        watched: { watched },
        deliverLine: { lines.append($1) },
        deliverText: { pasted.append($1) }
      )
    }

    // 超过一批（50 条）也要一次清空
    for i in 1...60 { try mention("旧消息 \(i)") }
    _ = try store.publish(eventInput: MQEventInput(kind: .input, from: "user", to: ["claude-t181"], summary: "站长原话"))
    let r = stop(watched: ["claude-t181"])
    XCTAssertTrue(lines.isEmpty, "监听中不打字")
    XCTAssertEqual(pasted.count, 1, "input 照旧补推")
    XCTAssertEqual(r.autoPushedSeqs.count, 1)
    XCTAssertTrue(r.failedPushSeqs.isEmpty)

    // 监听停了也不重复补推旧消息；监听自己的消费组不受影响
    _ = stop(watched: [])
    XCTAssertTrue(lines.isEmpty)
    let viaWatch = try store.claim(consumerId: "claude-t181-mq", matchTargets: ["claude-t181"], kinds: [.mention], limit: 100)
    XCTAssertEqual(viaWatch.count, 60)

    // 按显示名监听同样算
    try mention("按名字监听")
    _ = stop(watched: ["工人"])
    XCTAssertTrue(lines.isEmpty)

    // 没挂监听（或挂的是别人）照旧补推
    try mention("新消息")
    _ = stop(watched: ["claude-other"])
    XCTAssertEqual(lines.count, 1)
    XCTAssertTrue(lines.first?.contains("新消息") == true)
  }

  // MARK: - 7f. T166：大脑 wait/watch 默认跳过 input 且不卡提交进度；input 仍归成员 Stop 补推

  func testBrainWaitSkipsInputWithoutStallingAndStopStillFlushes() throws {
    let brain = MemberRecord(id: "claude-brain", name: "claude-brain", tool: .claude, sessionId: "PANE-B", path: "/tmp/haiyin", project: "haiyin", role: .brain)
    let store = MQStore(baseDir: tempRoot.appendingPathComponent("mq-input-wait").path)
    _ = try store.publish(eventInput: MQEventInput(kind: .input, from: "user", to: ["claude-brain"], summary: "直发"))
    _ = try store.publish(eventInput: MQEventInput(kind: .mention, from: "w1", to: ["claude-brain"], summary: "@大脑"))
    let waiter = MQWaiter(store: store, topic: MQStore.defaultTopic)
    let targets = ["claude-brain", "role:brain"]

    let batch = try waiter.waitForEvents(consumerId: "brain", matchTargets: targets, timeoutSeconds: 1, batchMs: 0)
    XCTAssertEqual(batch.map(\.kind), [.mention])
    _ = try store.ack(consumerId: "brain", seqs: batch.map(\.seq))
    let st = store.status(consumerId: "brain").consumers.first
    XCTAssertEqual(st?.committedSeq, 2, "input 被跳过，提交前缀推进到末尾")
    XCTAssertEqual(st?.inflightCount, 0)
    let empty = try waiter.waitForEvents(consumerId: "brain", matchTargets: targets, timeoutSeconds: 0.3, batchMs: 0)
    XCTAssertTrue(empty.isEmpty)

    // 显式 --kind input 能领到（另一个消费者）
    let explicit = try waiter.waitForEvents(consumerId: "brain-input", matchTargets: targets, timeoutSeconds: 1, batchMs: 0, kinds: [.input])
    XCTAssertEqual(explicit.map(\.summary), ["直发"])

    // Stop 补推（consumer = 成员 ID）仍能领到这条 input
    let now = Date()
    var pasted: [String] = []
    let rec = HookStateRecord(
      tool: .claude, sessionId: "s-b", cwd: "/tmp/haiyin", paneId: "PANE-B",
      event: "Stop", state: .done, updatedAt: HaiyinTime.iso(now), updatedAtEpoch: now.timeIntervalSince1970
    )
    let r = MQHookBridge.handleIngestedHook(
      record: rec, previousState: .working, store: store, members: [brain], now: now,
      deliverLine: { _, _ in }, deliverText: { _, text in pasted.append(text) }
    )
    XCTAssertEqual(pasted, ["直发"])
    XCTAssertEqual(r.autoPushedSeqs, [1])
  }

  // MARK: - 8. MQWaiter 毫秒级唤醒、防抖合并与进程存活巡检

  func testMQWaiterUrgentWakeupNormalBatchAndLivenessMonitor() throws {
    let store = MQStore(baseDir: tempRoot.appendingPathComponent("mq-waiter").path)
    let waiter = MQWaiter(store: store, topic: "event")

    // 8a. urgent 事件毫秒级唤醒（不卡等 10 秒超时）
    DispatchQueue.global().asyncAfter(deadline: .now() + 0.12) {
      _ = try? store.publish(eventInput: MQEventInput(
        kind: .mention, priority: .urgent, from: "w1", to: ["brain"], summary: "急事唤醒"
      ))
    }
    let start = Date()
    let urgentBatch = try waiter.waitForEvents(
      consumerId: "brain",
      matchTargets: ["brain"],
      timeoutSeconds: 10,
      batchMs: 300
    )
    let elapsed = Date().timeIntervalSince(start)
    XCTAssertEqual(urgentBatch.map(\.summary), ["急事唤醒"])
    XCTAssertLessThan(elapsed, 2.0, "urgent 事件应在毫秒级唤醒，实际耗时 \(elapsed) 秒")
    _ = try store.ack(consumerId: "brain", seqs: urgentBatch.map(\.seq))

    // 8b. normal 事件短防抖窗口合并同批
    DispatchQueue.global().asyncAfter(deadline: .now() + 0.08) {
      _ = try? store.publish(eventInput: MQEventInput(
        kind: .state, priority: .normal, from: "w1", to: ["brain"], summary: "普通1"
      ))
    }
    DispatchQueue.global().asyncAfter(deadline: .now() + 0.14) {
      _ = try? store.publish(eventInput: MQEventInput(
        kind: .state, priority: .normal, from: "w2", to: ["brain"], summary: "普通2"
      ))
    }
    let normalBatch = try waiter.waitForEvents(
      consumerId: "brain",
      matchTargets: ["brain"],
      timeoutSeconds: 5,
      batchMs: 250
    )
    XCTAssertEqual(normalBatch.map(\.summary), ["普通1", "普通2"])
    _ = try store.ack(consumerId: "brain", seqs: normalBatch.map(\.seq))

    // 8c. MQLivenessMonitor 进程异常退出补发 state: off
    let worker = MemberRecord(
      id: "agy-w1", name: "agy-w1", tool: .agy,
      sessionId: "PANE-LIVE", path: "/tmp/haiyin", project: "haiyin", role: .worker
    )
    let fakeProc = RunningProcess(
      pid: 99999, ppid: 1, ttyDev: 1, executablePath: "/usr/local/bin/agy",
      commandLine: "agy", cwd: "/tmp/haiyin", tool: .agy, itermSessionId: "PANE-LIVE"
    )
    var alive = true
    let monitor = MQLivenessMonitor(
      store: store,
      topic: "event",
      hooksDir: tempRoot.appendingPathComponent("empty-hooks").path,
      membersProvider: { [worker] },
      liveProcessesProvider: { alive ? ["PANE-LIVE": fakeProc] : [:] }
    )
    XCTAssertTrue(monitor.checkOnce().isEmpty)

    // 模拟进程消失且未发 SessionEnd
    alive = false
    let dropped = monitor.checkOnce()
    XCTAssertEqual(dropped.count, 1)
    XCTAssertEqual(dropped.first?.kind, .state)
    XCTAssertEqual(dropped.first?.payload?["agentId"], "agy-w1")
    XCTAssertEqual(dropped.first?.payload?["state"], "off")
    XCTAssertTrue(dropped.first?.to.contains("brain:haiyin") == true)
    // 再次巡检不重复补发
    XCTAssertTrue(monitor.checkOnce().isEmpty)
  }

  // MARK: - 9. ProcessScanner 识别 mq wait / mq watch 收件箱目标

  func testProcessScannerRecognizesMQWaitAndWatchTargets() {
    let waitArgs = ["/Users/test/.haiyin/bin/haiyin", "mq", "wait", "--for", "agy-haiyin-brain,role:brain", "--consumer", "brain"]
    let watchArgs = ["haiyin", "mq", "watch", "--topic", "event", "--for", "brain:haiyin", "--json"]
    let pubArgs = ["haiyin", "mq", "pub", "--kind", "mention", "--to", "role:brain", "hi"]

    XCTAssertEqual(ProcessScanner.watchedMQTargets(arguments: waitArgs), ["agy-haiyin-brain", "role:brain"])
    XCTAssertEqual(ProcessScanner.watchedMQTargets(arguments: watchArgs), ["brain:haiyin"])
    XCTAssertEqual(ProcessScanner.watchedMQTargets(arguments: pubArgs), [])

    let brain = AgentPresence(id: "agy-haiyin-brain", name: "大脑", tool: .agy, role: .brain, project: "haiyin", path: "/tmp/haiyin", state: .idle)
    XCTAssertEqual(HaiyinCoordinator.inboxTargets([brain], typeToBrain: false) { ["role:brain"] }, ["大脑"])
    XCTAssertEqual(HaiyinCoordinator.inboxTargets([brain], typeToBrain: false) { ["brain:haiyin"] }, ["大脑"])
  }

  // MARK: - 10. T94：live 报到快照原子落盘、加载、清理与 clearDeadLetters

  func testLiveRecordPublishLoadClearAndClearDeadLetters() throws {
    let store = MQStore(baseDir: tempRoot.appendingPathComponent("mq-t94-live").path)
    let now = Date(timeIntervalSince1970: 1_765_200_100)

    let ev = try store.publish(
      topic: MQStore.defaultTopic,
      eventInput: MQEventInput(
        kind: .live,
        priority: .normal,
        from: "agy-t94",
        to: ["role:brain", "brain:haiyin"],
        project: "haiyin",
        summary: "agy-t94 已开工报到：实现 T94",
        payload: [
          "memberId": "agy-t94",
          "paneId": "PANE-T94",
          "tool": "agy",
          "project": "haiyin",
          "detail": "实现 T94",
          "source": "mq-live",
          "updatedAtEpoch": String(now.timeIntervalSince1970),
          "processStartEpoch": String(now.timeIntervalSince1970 - 10),
        ],
        ts: HaiyinTime.iso(now)
      )
    )
    XCTAssertEqual(ev.kind, .live)

    let snapPath = store.liveRecordPath(memberId: "agy-t94")
    XCTAssertTrue(FileManager.default.fileExists(atPath: snapPath), "发布 live 事件应原子落盘快照")
    let loaded = store.loadLiveRecords()
    XCTAssertEqual(loaded.count, 1)
    let rec = try XCTUnwrap(loaded.first)
    XCTAssertEqual(rec.memberId, "agy-t94")
    XCTAssertEqual(rec.paneId, "PANE-T94")
    XCTAssertEqual(rec.tool, "agy")
    XCTAssertEqual(rec.project, "haiyin")
    XCTAssertEqual(rec.detail, "实现 T94")
    XCTAssertEqual(rec.effectiveState, .working)
    XCTAssertEqual(rec.updatedAtEpoch, now.timeIntervalSince1970, accuracy: 0.01)
    XCTAssertEqual(rec.processStartEpoch ?? 0, now.timeIntervalSince1970 - 10, accuracy: 0.01)

    try store.clearLiveRecord(memberId: "agy-t94")
    XCTAssertTrue(store.loadLiveRecords().isEmpty)
    // 重复清理不存在的快照不报错
    try store.clearLiveRecord(memberId: "agy-t94")

    // clearDeadLetters：单消费者清空 & 全 topic 清空（不误伤其他 topic）
    _ = try store.publish(topic: "event", eventInput: MQEventInput(kind: .mention, from: "b", to: ["c1", "c2"], summary: "m1"))
    _ = try store.publish(topic: "other", eventInput: MQEventInput(kind: .mention, from: "b", to: ["c3"], summary: "m2"))
    XCTAssertTrue(try store.recordPushFailure(topic: "event", consumerId: "c1", seq: 1, reason: "err1", maxRetries: 1, now: now))
    XCTAssertTrue(try store.recordPushFailure(topic: "event", consumerId: "c2", seq: 1, reason: "err2", maxRetries: 1, now: now))
    XCTAssertTrue(try store.recordPushFailure(topic: "other", consumerId: "c3", seq: 1, reason: "err3", maxRetries: 1, now: now))

    XCTAssertEqual(try store.loadConsumer(topic: "event", consumerId: "c1").deadLetters.count, 1)
    XCTAssertEqual(try store.loadConsumer(topic: "event", consumerId: "c2").deadLetters.count, 1)
    XCTAssertEqual(try store.loadConsumer(topic: "other", consumerId: "c3").deadLetters.count, 1)

    // 先只清空 c1
    let clearedOne = try store.clearDeadLetters(topic: "event", consumerId: "c1", now: now)
    XCTAssertEqual(clearedOne, 1)
    XCTAssertTrue(try store.loadConsumer(topic: "event", consumerId: "c1").deadLetters.isEmpty)
    XCTAssertEqual(try store.loadConsumer(topic: "event", consumerId: "c2").deadLetters.count, 1)

    // 再清空 event 下全部消费者（consumerId == nil）
    let clearedAll = try store.clearDeadLetters(topic: "event", consumerId: nil, now: now)
    XCTAssertEqual(clearedAll, 1)
    XCTAssertTrue(try store.loadConsumer(topic: "event", consumerId: "c2").deadLetters.isEmpty)
    // other Topic 不受影响
    XCTAssertEqual(try store.loadConsumer(topic: "other", consumerId: "c3").deadLetters.count, 1)
  }

  // MARK: - 11. T94：HaiyinCoordinator 与 quickPresenceSnapshot 的 hooks > live > unhooked 优先级

  func testCoordinatorPresencePriorityHooksOverLiveOverUnhookedAndExpiry() throws {
    let procStart = Date(timeIntervalSince1970: 1_765_201_000)
    let member = MemberRecord(
      id: "agy-t94",
      name: "agy-t94",
      tool: .agy,
      sessionId: "PANE-AGY-94",
      path: "/tmp/haiyin",
      project: "haiyin",
      role: .worker
    )
    let proc = RunningProcess(
      pid: 42424, ppid: 1, ttyDev: 1,
      executablePath: "/usr/local/bin/agy",
      commandLine: "agy",
      cwd: "/tmp/haiyin",
      tool: .agy,
      itermSessionId: "PANE-AGY-94"
    )

    // 1) 无 hook 但有当前进程启动后的 live 报到 -> working + stateSource == "mq-live" + unrecognized == false
    let freshLive = MQLiveRecord(
      memberId: "agy-t94",
      paneId: "PANE-AGY-94",
      tool: "agy",
      project: "haiyin",
      detail: "编写 T94 单测",
      ts: HaiyinTime.iso(procStart.addingTimeInterval(3)),
      updatedAtEpoch: procStart.addingTimeInterval(3).timeIntervalSince1970,
      processStartEpoch: procStart.timeIntervalSince1970
    )
    let snapLive = HaiyinCoordinator.quickPresenceSnapshot(
      includeOfflineMembers: false,
      members: [member],
      hookRecords: [],
      liveProcesses: ["PANE-AGY-94": proc],
      liveRecords: [freshLive],
      processStartDate: { _ in procStart }
    )
    XCTAssertEqual(snapLive.count, 1)
    XCTAssertEqual(snapLive.first?.state, .working)
    XCTAssertEqual(snapLive.first?.stateSource, "mq-live")
    XCTAssertEqual(snapLive.first?.unrecognized, false)
    XCTAssertEqual(snapLive.first?.waitingDetail, "编写 T94 单测")

    // 1b) live 报到带显式 state == .done 时切为 .done
    var doneLive = freshLive
    doneLive.state = .done
    let resolvedDone = HaiyinCoordinator.resolveOnlineState(
      memberId: "agy-t94",
      paneId: "PANE-AGY-94",
      tool: .agy,
      processStartDate: procStart,
      hookRecords: [],
      liveRecords: [doneLive]
    )
    XCTAssertEqual(resolvedDone.inspection.state, .done)
    XCTAssertEqual(resolvedDone.stateSource, "mq-live")
    XCTAssertFalse(resolvedDone.inspection.unrecognized)

    // 2) 过期 live 记录（早于 procStart - 5s）-> 忽略，不串旧状态，退回 unhooked
    let staleLive = MQLiveRecord(
      memberId: "agy-t94",
      paneId: "PANE-AGY-94",
      tool: "agy",
      project: "haiyin",
      detail: "上一轮旧任务",
      ts: HaiyinTime.iso(procStart.addingTimeInterval(-10)),
      updatedAtEpoch: procStart.addingTimeInterval(-10).timeIntervalSince1970
    )
    let snapStale = HaiyinCoordinator.quickPresenceSnapshot(
      includeOfflineMembers: false,
      members: [member],
      hookRecords: [],
      liveProcesses: ["PANE-AGY-94": proc],
      liveRecords: [staleLive],
      processStartDate: { _ in procStart }
    )
    XCTAssertEqual(snapStale.count, 1)
    XCTAssertEqual(snapStale.first?.state, .idle)
    XCTAssertEqual(snapStale.first?.stateSource, "unhooked")
    XCTAssertEqual(snapStale.first?.unrecognized, true)

    // 2b) 5 秒时钟容错内（procStart - 3s）仍视为有效报到
    let withinToleranceLive = MQLiveRecord(
      memberId: "agy-t94",
      paneId: "PANE-AGY-94",
      tool: "agy",
      project: "haiyin",
      detail: "容错内报到",
      ts: HaiyinTime.iso(procStart.addingTimeInterval(-3)),
      updatedAtEpoch: procStart.addingTimeInterval(-3).timeIntervalSince1970
    )
    let resolvedTol = HaiyinCoordinator.resolveOnlineState(
      memberId: "agy-t94",
      paneId: "PANE-AGY-94",
      tool: .agy,
      processStartDate: procStart,
      hookRecords: [],
      liveRecords: [withinToleranceLive]
    )
    XCTAssertEqual(resolvedTol.stateSource, "mq-live")
    XCTAssertEqual(resolvedTol.inspection.state, .working)
    XCTAssertFalse(resolvedTol.inspection.unrecognized)

    // 3) 同时存在有效 hook 与 live 记录 -> 以 hook 为准（hooks 优先）
    let hookRec = HookStateRecord(
      tool: .agy,
      sessionId: "sess-94",
      cwd: "/tmp/haiyin",
      paneId: "PANE-AGY-94",
      event: "Stop",
      state: .done,
      lastReply: "已完工",
      updatedAt: HaiyinTime.iso(procStart.addingTimeInterval(2)),
      updatedAtEpoch: procStart.addingTimeInterval(2).timeIntervalSince1970
    )
    let snapBoth = HaiyinCoordinator.quickPresenceSnapshot(
      includeOfflineMembers: false,
      members: [member],
      hookRecords: [hookRec],
      liveProcesses: ["PANE-AGY-94": proc],
      liveRecords: [freshLive],
      processStartDate: { _ in procStart }
    )
    XCTAssertEqual(snapBoth.count, 1)
    XCTAssertEqual(snapBoth.first?.state, .done)
    XCTAssertEqual(snapBoth.first?.stateSource, "hook")
    XCTAssertEqual(snapBoth.first?.unrecognized, false)
  }

  // MARK: - 12. T94：MQHookBridge 大脑自身 state 事件不发往 role:brain / brain:<project>

  func testHookBridgeSuppressesBrainOwnStateEventToAvoidSelfWakeLoop() throws {
    let store = MQStore(baseDir: tempRoot.appendingPathComponent("mq-t94-brain").path)
    let now = Date()
    let brain = MemberRecord(
      id: "claude-haiyin",
      name: "claude-haiyin",
      tool: .claude,
      sessionId: "PANE-BRAIN-94",
      path: "/tmp/haiyin",
      project: "haiyin",
      role: .brain
    )
    let stopRec = HookStateRecord(
      tool: .claude,
      sessionId: "brain-s1",
      cwd: "/tmp/haiyin",
      paneId: "PANE-BRAIN-94",
      event: "Stop",
      state: .done,
      lastReply: "已派活",
      updatedAt: HaiyinTime.iso(now),
      updatedAtEpoch: now.timeIntervalSince1970
    )
    let res = MQHookBridge.handleIngestedHook(
      record: stopRec,
      previousState: .working,
      store: store,
      members: [brain]
    )
    XCTAssertNil(res.publishedStateEvent, "大脑自己的 Stop/state 事件不应发往 role:brain / brain:<project>")
    XCTAssertTrue(store.readEvents().isEmpty)
  }

  // MARK: - 13. T99：removeConsumer 删 json 与 lock、不存在不报错、不影响其他消费组

  func testRemoveConsumerDeletesJsonAndLockAndLeavesOthersUntouched() throws {
    let store = MQStore(baseDir: tempRoot.appendingPathComponent("mq-t99-remove").path)
    let fm = FileManager.default

    _ = try store.publish(eventInput: MQEventInput(
      kind: .mention, priority: .urgent, from: "claude-haiyin", to: ["agy-t99", "agy-other", "role:brain"], summary: "派活"
    ))
    _ = try store.claim(consumerId: "agy-t99", matchTargets: ["agy-t99"])
    _ = try store.claim(consumerId: "agy-other", matchTargets: ["agy-other"])
    _ = try store.claim(consumerId: "brain", matchTargets: ["role:brain"])
    try store.saveConsumer(MQConsumerState(consumerId: "agy-t99", topic: "custom", committedSeq: 1))

    let targetJson = store.consumerStatePath(consumerId: "agy-t99")
    let targetLock = store.consumerLockPath(consumerId: "agy-t99")
    let otherJson = store.consumerStatePath(consumerId: "agy-other")
    let otherLock = store.consumerLockPath(consumerId: "agy-other")
    let brainJson = store.consumerStatePath(consumerId: "brain")
    let brainLock = store.consumerLockPath(consumerId: "brain")
    let customJson = store.consumerStatePath(topic: "custom", consumerId: "agy-t99")
    let customLock = store.consumerLockPath(topic: "custom", consumerId: "agy-t99")

    XCTAssertTrue(fm.fileExists(atPath: targetJson))
    XCTAssertTrue(fm.fileExists(atPath: targetLock))

    try store.removeConsumer(consumerId: "agy-t99")

    XCTAssertFalse(fm.fileExists(atPath: targetJson), "删除后 .json 应不存在")
    XCTAssertFalse(fm.fileExists(atPath: targetLock), "删除后 .lock 应不存在")
    XCTAssertTrue(fm.fileExists(atPath: otherJson), "不应影响其他成员消费组 .json")
    XCTAssertTrue(fm.fileExists(atPath: otherLock), "不应影响其他成员消费组 .lock")
    XCTAssertTrue(fm.fileExists(atPath: brainJson), "不应影响 brain 消费组 .json")
    XCTAssertTrue(fm.fileExists(atPath: brainLock), "不应影响 brain 消费组 .lock")
    XCTAssertTrue(fm.fileExists(atPath: customJson), "不应影响其他 topic 同名消费组 .json")
    XCTAssertTrue(fm.fileExists(atPath: customLock), "不应影响其他 topic 同名消费组 .lock")
    XCTAssertEqual(store.status().consumers.map(\.consumerId), ["agy-other", "brain"])

    // 重复删除与删除不存在的消费组不报错，也不应凭空建出 .lock
    XCTAssertNoThrow(try store.removeConsumer(consumerId: "agy-t99"))
    XCTAssertNoThrow(try store.removeConsumer(consumerId: "never-existed"))
    XCTAssertNoThrow(try store.removeConsumer(consumerId: "   "))
    XCTAssertFalse(fm.fileExists(atPath: store.consumerLockPath(consumerId: "never-existed")))

    // 仅残留 .lock 时也能清掉
    let orphanLock = store.consumerLockPath(consumerId: "orphan-lock")
    fm.createFile(atPath: orphanLock, contents: Data())
    XCTAssertTrue(fm.fileExists(atPath: orphanLock))
    try store.removeConsumer(consumerId: "orphan-lock")
    XCTAssertFalse(fm.fileExists(atPath: orphanLock))
  }

  // MARK: - 14. T99：tab close 关后清理（清成员消费组与 live、保留 brain 等角色组、失败只打提示不抛错）

  func testTabCloseCleanupRemovesMemberConsumerAndLivePreservesBrainAndHandlesFailure() throws {
    let store = MQStore(baseDir: tempRoot.appendingPathComponent("mq-t99-close").path)
    let fm = FileManager.default

    // 准备：工人 agy-t99、其他工人 agy-t95、大脑成员 claude-haiyin、以及角色消费组 brain / role:brain
    try store.saveConsumer(MQConsumerState(consumerId: "agy-t99", committedSeq: 5))
    try store.saveLiveRecord(MQLiveRecord(memberId: "agy-t99", paneId: "PANE-99", tool: "agy", project: "haiyin"))

    try store.saveConsumer(MQConsumerState(consumerId: "agy-t95", committedSeq: 8))
    try store.saveLiveRecord(MQLiveRecord(memberId: "agy-t95", paneId: "PANE-95", tool: "agy", project: "haiyin"))

    try store.saveConsumer(MQConsumerState(consumerId: "claude-haiyin", committedSeq: 12))
    try store.saveLiveRecord(MQLiveRecord(memberId: "claude-haiyin", paneId: "PANE-BRAIN", tool: "claude", project: "haiyin"))

    try store.saveConsumer(MQConsumerState(consumerId: "brain", committedSeq: 20))
    try store.saveConsumer(MQConsumerState(consumerId: "role:brain", committedSeq: 20))

    // 1) 关闭工人 agy-t99：清掉 agy-t99 的消费组（json+lock）和 live 快照，保留 brain 与 agy-t95
    var warnings: [String] = []
    TabManager.cleanupClosedMemberMQ(memberIds: ["agy-t99"], store: store) { warnings.append($0) }

    XCTAssertTrue(warnings.isEmpty)
    XCTAssertFalse(fm.fileExists(atPath: store.consumerStatePath(consumerId: "agy-t99")))
    XCTAssertFalse(fm.fileExists(atPath: store.consumerLockPath(consumerId: "agy-t99")))
    XCTAssertFalse(fm.fileExists(atPath: store.liveRecordPath(memberId: "agy-t99")))

    XCTAssertTrue(fm.fileExists(atPath: store.consumerStatePath(consumerId: "agy-t95")))
    XCTAssertTrue(fm.fileExists(atPath: store.liveRecordPath(memberId: "agy-t95")))
    XCTAssertTrue(fm.fileExists(atPath: store.consumerStatePath(consumerId: "brain")))
    XCTAssertTrue(fm.fileExists(atPath: store.consumerLockPath(consumerId: "brain")))
    XCTAssertTrue(fm.fileExists(atPath: store.consumerStatePath(consumerId: "role:brain")))

    // 2) 被关的是大脑成员（或误传入 brain / role:brain 等角色名）：绝不删 brain / role:brain 角色消费组
    TabManager.cleanupClosedMemberMQ(
      memberIds: ["claude-haiyin", "brain", "role:brain", "brain:haiyin", "worker", "qa"],
      store: store
    ) { warnings.append($0) }

    XCTAssertTrue(warnings.isEmpty)
    XCTAssertFalse(fm.fileExists(atPath: store.consumerStatePath(consumerId: "claude-haiyin")))
    XCTAssertFalse(fm.fileExists(atPath: store.liveRecordPath(memberId: "claude-haiyin")))
    XCTAssertTrue(fm.fileExists(atPath: store.consumerStatePath(consumerId: "brain")), "绝不能删 brain 角色消费组")
    XCTAssertTrue(fm.fileExists(atPath: store.consumerLockPath(consumerId: "brain")), "绝不能删 brain 锁文件")
    XCTAssertTrue(fm.fileExists(atPath: store.consumerStatePath(consumerId: "role:brain")), "绝不能删 role:brain 角色消费组")

    // 3) 删除失败时只回调提示，不抛错、不影响后续清理与关标签结果
    try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: store.consumersDir)
    defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: store.consumersDir) }

    var failWarnings: [String] = []
    TabManager.cleanupClosedMemberMQ(memberIds: ["agy-t95"], store: store) { failWarnings.append($0) }

    XCTAssertEqual(failWarnings.count, 1, "消费组删除失败应只输出一行提示")
    XCTAssertTrue(failWarnings[0].contains("agy-t95"))
    XCTAssertFalse(fm.fileExists(atPath: store.liveRecordPath(memberId: "agy-t95")), "消费组删失败不应阻断 live 快照清理")
  }

  // MARK: - 15. T100：ack mention 后群消息对该成员标已读、对他人不变（含角色映射与 chat.jsonl 只增不改）

  func testAckMentionSyncsChatReadOnlyForMatchingConsumerMember() throws {
    let brainA = MemberRecord(
      id: "claude-haiyin",
      name: "大脑甲",
      tool: .claude,
      sessionId: "PANE-BRAIN-A",
      path: "/tmp/haiyin",
      project: "haiyin",
      role: .brain
    )
    let brainB = MemberRecord(
      id: "agy-zhiyue-brain",
      name: "大脑乙",
      tool: .agy,
      sessionId: "PANE-BRAIN-B",
      path: "/tmp/zhiyue",
      project: "zhiyue",
      role: .brain
    )
    let worker = MemberRecord(
      id: "agy-t100",
      name: "工人T100",
      tool: .agy,
      sessionId: "PANE-W100",
      path: "/tmp/haiyin",
      project: "haiyin",
      role: .worker
    )
    try MemberStore.save([brainA, brainB, worker])

    let room = try ChatStore.ensureProjectRoom(project: "haiyin")
    let (msg1, _) = try ChatStore.appendMessage(
      room: room.room,
      kind: .group,
      from: worker.name,
      to: [brainA.name, brainB.name],
      body: "请两位大脑复核 T100",
      delivered: true,
      inbox: [brainA.name, brainB.name],
      mentions: [brainA.name, brainB.name]
    )
    let rawBefore = try String(contentsOfFile: ChatStore.jsonlPath(room: room.room, kind: .group), encoding: .utf8)

    // 1) 大脑甲以 --for claude-haiyin,role:brain 领取并 ack（不传 matchTargets，验证从 consumer 状态还原 --for）
    let claimedA = try MQStore.shared.claim(
      consumerId: "brain-a",
      matchTargets: ["claude-haiyin", "role:brain"]
    )
    XCTAssertEqual(claimedA.count, 1)
    _ = try MQStore.shared.ack(consumerId: "brain-a", seqs: [claimedA[0].seq])

    // 群消息对大脑甲已读（从 inbox 移除），大脑乙仍留在 inbox 不变
    let afterA = ChatStore.readMessages(room: room.room, kind: .group).first { $0.seq == msg1.seq }
    XCTAssertEqual(afterA?.inbox, [brainB.name])
    XCTAssertTrue(ChatStore.isMessageRead(room: room.room, kind: .group, seq: msg1.seq, by: brainA.id))
    XCTAssertTrue(ChatStore.isMessageRead(room: room.room, kind: .group, seq: msg1.seq, by: brainA.name))
    XCTAssertFalse(ChatStore.isMessageRead(room: room.room, kind: .group, seq: msg1.seq, by: brainB.id))
    XCTAssertFalse(ChatStore.isMessageRead(room: room.room, kind: .group, seq: msg1.seq, by: brainB.name))

    // chat.jsonl 原文件只增不改
    let rawAfter = try String(contentsOfFile: ChatStore.jsonlPath(room: room.room, kind: .group), encoding: .utf8)
    XCTAssertEqual(rawAfter, rawBefore, "标已读不应改写只增不改的 chat.jsonl")

    // 2) 大脑乙仅按角色 brain:zhiyue 领取并 ack -> 仅清大脑乙，inbox 彻底清空
    let claimedB = try MQStore.shared.claim(
      consumerId: "brain-zhiyue",
      matchTargets: ["brain:zhiyue"]
    )
    XCTAssertEqual(claimedB.count, 1)
    _ = try MQStore.shared.ack(consumerId: "brain-zhiyue", seqs: [claimedB[0].seq])

    let afterB = ChatStore.readMessages(room: room.room, kind: .group).first { $0.seq == msg1.seq }
    XCTAssertNil(afterB?.inbox, "所有 inbox 收件人 ack 后 inbox 应清空为 nil")
    XCTAssertTrue(ChatStore.isMessageRead(room: room.room, kind: .group, seq: msg1.seq, by: brainB.name))

    // 3) 换大脑场景：消息只 @ 大脑甲，大脑乙通过 role:brain 接班 ack -> 也能帮大脑甲清掉 inbox，不影响工人
    let (msg2, _) = try ChatStore.appendMessage(
      room: room.room,
      kind: .group,
      from: "user",
      to: [brainA.name, worker.name],
      body: "交接测试",
      delivered: true,
      inbox: [brainA.name],
      mentions: [brainA.name, worker.name]
    )
    let handoverClaim = try MQStore.shared.claim(
      consumerId: "brain-handover",
      matchTargets: ["agy-zhiyue-brain", "role:brain"]
    )
    let ev2 = try XCTUnwrap(handoverClaim.first { $0.payload?["seq"] == String(msg2.seq) })
    _ = try MQStore.shared.ack(consumerId: "brain-handover", seqs: [ev2.seq])

    let afterHandover = ChatStore.readMessages(room: room.room, kind: .group).first { $0.seq == msg2.seq }
    XCTAssertNil(afterHandover?.inbox)
    XCTAssertFalse(ChatStore.isMessageRead(room: room.room, kind: .group, seq: msg2.seq, by: worker.name))
  }

  // MARK: - 16. T100：done 90 秒降噪（回 working 不推、满 90 秒推一条、前后 mention 不推、error/waiting/off 立即推、working 不推）

  func testDoneDebounce90sWorkingCancellationMentionSuppressionAndUrgentImmediate() throws {
    let store = MQStore(baseDir: tempRoot.appendingPathComponent("mq-t100-debounce").path)
    let brain = MemberRecord(
      id: "claude-haiyin",
      name: "claude-haiyin",
      tool: .claude,
      sessionId: "PANE-BRAIN-100",
      path: "/tmp/haiyin",
      project: "haiyin",
      role: .brain
    )
    let worker = MemberRecord(
      id: "agy-t100",
      name: "agy-t100",
      tool: .agy,
      sessionId: "PANE-AGY-100",
      path: "/tmp/haiyin",
      project: "haiyin",
      role: .worker
    )
    let peerWorker = MemberRecord(
      id: "codex-peer",
      name: "codex-peer",
      tool: .codex,
      sessionId: "PANE-PEER-100",
      path: "/tmp/haiyin",
      project: "haiyin",
      role: .worker
    )
    let members = [brain, worker, peerWorker]
    try MemberStore.save(members)

    let t0 = Date(timeIntervalSince1970: 1_765_300_000)

    func makeHook(event: String, state: SessionState, at date: Date, err: String? = nil, wait: String? = nil) -> HookStateRecord {
      HookStateRecord(
        tool: .agy,
        sessionId: "sess-100",
        cwd: "/tmp/haiyin",
        paneId: "PANE-AGY-100",
        event: event,
        state: state,
        waitingDetail: wait,
        errorDetail: err,
        updatedAt: HaiyinTime.iso(date),
        updatedAtEpoch: date.timeIntervalSince1970
      )
    }

    // 1) working 状态本身绝不推送
    let resWork0 = MQHookBridge.handleIngestedHook(
      record: makeHook(event: "PreToolUse", state: .working, at: t0),
      previousState: .idle,
      store: store,
      members: members,
      now: t0
    )
    XCTAssertNil(resWork0.publishedStateEvent)
    XCTAssertFalse(resWork0.pendingDoneStaged)
    XCTAssertTrue(store.readEvents().isEmpty)

    // 2) done 后 90 秒内（第 30 秒）回到 working -> 该条 done 不推，mq status 计数为 0
    let resDone1 = MQHookBridge.handleIngestedHook(
      record: makeHook(event: "Stop", state: .done, at: t0.addingTimeInterval(10)),
      previousState: .working,
      store: store,
      members: members,
      now: t0.addingTimeInterval(10)
    )
    XCTAssertNil(resDone1.publishedStateEvent)
    XCTAssertTrue(resDone1.pendingDoneStaged)
    XCTAssertTrue(try store.claim(consumerId: "brain", matchTargets: ["role:brain"], now: t0.addingTimeInterval(35)).isEmpty)
    XCTAssertEqual(store.status(consumerId: "brain", now: t0.addingTimeInterval(35)).totalEvents, 0)

    let resBackToWork = MQHookBridge.handleIngestedHook(
      record: makeHook(event: "PreInvocation", state: .working, at: t0.addingTimeInterval(40)),
      previousState: .done,
      store: store,
      members: members,
      now: t0.addingTimeInterval(40)
    )
    XCTAssertNil(resBackToWork.publishedStateEvent)
    XCTAssertTrue(store.loadPendingDone().isEmpty, "90 秒内回到 working 应取消待发 done")
    // 即使过了原定 90 秒到期点，也不再推送
    XCTAssertTrue(try store.claim(consumerId: "brain", matchTargets: ["role:brain"], now: t0.addingTimeInterval(150)).isEmpty)
    XCTAssertEqual(store.status(consumerId: "brain", now: t0.addingTimeInterval(150)).totalEvents, 0)

    // 3) 停满 90 秒仍是 done -> 推且仅推一条（不重复），且满窗前不推
    let tDone2 = t0.addingTimeInterval(200)
    let resDone2 = MQHookBridge.handleIngestedHook(
      record: makeHook(event: "Stop", state: .done, at: tDone2),
      previousState: .working,
      store: store,
      members: members,
      now: tDone2
    )
    XCTAssertTrue(resDone2.pendingDoneStaged)
    XCTAssertTrue(try store.claim(consumerId: "brain", matchTargets: ["role:brain"], now: tDone2.addingTimeInterval(89)).isEmpty)

    let matured = try store.claim(consumerId: "brain", matchTargets: ["role:brain"], now: tDone2.addingTimeInterval(90))
    XCTAssertEqual(matured.count, 1)
    XCTAssertEqual(matured.first?.kind, .state)
    XCTAssertEqual(matured.first?.payload?["state"], "done")
    _ = try store.ack(consumerId: "brain", seqs: matured.map(\.seq), now: tDone2.addingTimeInterval(91))

    // 后续再次 claim 不重复推，status 计数准确
    XCTAssertTrue(try store.claim(consumerId: "brain", matchTargets: ["role:brain"], now: tDone2.addingTimeInterval(120)).isEmpty)
    let stAfterDone = store.status(consumerId: "brain", now: tDone2.addingTimeInterval(120))
    XCTAssertEqual(stAfterDone.totalEvents, 1)
    XCTAssertEqual(stAfterDone.consumers.first?.unreadCount, 0)

    // 4) 停下前 90 秒内已经给大脑发过 mention（汇报）-> 这次 done 不推
    let tMentionBefore = t0.addingTimeInterval(400)
    let mentionBefore = try store.publish(eventInput: MQEventInput(
      kind: .mention,
      priority: .urgent,
      from: worker.id,
      to: ["claude-haiyin", "role:brain"],
      summary: "T100 汇报已完成",
      ts: HaiyinTime.iso(tMentionBefore)
    ))
    let resDoneAfterMention = MQHookBridge.handleIngestedHook(
      record: makeHook(event: "Stop", state: .done, at: tMentionBefore.addingTimeInterval(20)),
      previousState: .working,
      store: store,
      members: members,
      now: tMentionBefore.addingTimeInterval(20)
    )
    XCTAssertNil(resDoneAfterMention.publishedStateEvent)
    XCTAssertFalse(resDoneAfterMention.pendingDoneStaged, "停下前 90 秒内已给大脑发过 mention 应直接压制 done")
    let claimedMentionOnly = try store.claim(consumerId: "brain", matchTargets: ["role:brain"], now: tMentionBefore.addingTimeInterval(200))
    XCTAssertEqual(claimedMentionOnly.map(\.seq), [mentionBefore.seq])
    _ = try store.ack(consumerId: "brain", seqs: [mentionBefore.seq], now: tMentionBefore.addingTimeInterval(201))

    // 5) 停下后 90 秒内给大脑发了 mention（汇报）-> 取消待发 done，不再推
    let tDoneBeforeMention = t0.addingTimeInterval(700)
    let resDone3 = MQHookBridge.handleIngestedHook(
      record: makeHook(event: "Stop", state: .done, at: tDoneBeforeMention),
      previousState: .working,
      store: store,
      members: members,
      now: tDoneBeforeMention
    )
    XCTAssertTrue(resDone3.pendingDoneStaged)
    let mentionAfter = try store.publish(eventInput: MQEventInput(
      kind: .mention,
      priority: .urgent,
      from: worker.id,
      to: ["claude-haiyin", "role:brain"],
      summary: "补发汇报",
      ts: HaiyinTime.iso(tDoneBeforeMention.addingTimeInterval(45))
    ))
    XCTAssertTrue(store.loadPendingDone().isEmpty, "停下后 90 秒内发给大脑的 mention 应取消待发 done")
    let claimedAfterMention = try store.claim(consumerId: "brain", matchTargets: ["role:brain"], now: tDoneBeforeMention.addingTimeInterval(120))
    XCTAssertEqual(claimedAfterMention.map(\.seq), [mentionAfter.seq])
    _ = try store.ack(consumerId: "brain", seqs: [mentionAfter.seq], now: tDoneBeforeMention.addingTimeInterval(121))

    // 6) 发给其他工人（非大脑）的 mention 不压制 done
    let tPeerMention = t0.addingTimeInterval(1000)
    _ = try store.publish(eventInput: MQEventInput(
      kind: .mention,
      priority: .urgent,
      from: worker.id,
      to: [peerWorker.id],
      summary: "问同伴一个问题",
      ts: HaiyinTime.iso(tPeerMention)
    ))
    let resDoneWithPeerMention = MQHookBridge.handleIngestedHook(
      record: makeHook(event: "Stop", state: .done, at: tPeerMention.addingTimeInterval(10)),
      previousState: .working,
      store: store,
      members: members,
      now: tPeerMention.addingTimeInterval(10)
    )
    XCTAssertTrue(resDoneWithPeerMention.pendingDoneStaged, "发给非大脑的 mention 不应压制 done")
    let claimedPeerDone = try store.claim(consumerId: "brain", matchTargets: ["role:brain"], now: tPeerMention.addingTimeInterval(100))
    XCTAssertEqual(claimedPeerDone.count, 1)
    XCTAssertEqual(claimedPeerDone.first?.payload?["state"], "done")
    _ = try store.ack(consumerId: "brain", seqs: claimedPeerDone.map(\.seq), now: tPeerMention.addingTimeInterval(101))

    // 7) error / waiting / off 照旧立即推送（并取消尚未到期的 done）
    let tUrgent = t0.addingTimeInterval(1300)
    _ = MQHookBridge.handleIngestedHook(
      record: makeHook(event: "Stop", state: .done, at: tUrgent),
      previousState: .working,
      store: store,
      members: members,
      now: tUrgent
    )
    XCTAssertEqual(store.loadPendingDone().count, 1)

    let rWait = MQHookBridge.handleIngestedHook(
      record: makeHook(event: "PermissionRequest", state: .waiting, at: tUrgent.addingTimeInterval(5), wait: "需要批准"),
      previousState: .done,
      store: store,
      members: members,
      now: tUrgent.addingTimeInterval(5)
    )
    XCTAssertEqual(rWait.publishedStateEvent?.payload?["state"], "waiting")
    XCTAssertEqual(rWait.publishedStateEvent?.priority, .urgent)
    XCTAssertTrue(store.loadPendingDone().isEmpty, "进入 waiting 应取消旧的待发 done")

    let rErr = MQHookBridge.handleIngestedHook(
      record: makeHook(event: "StopFailure", state: .error, at: tUrgent.addingTimeInterval(10), err: "额度用尽"),
      previousState: .waiting,
      store: store,
      members: members,
      now: tUrgent.addingTimeInterval(10)
    )
    XCTAssertEqual(rErr.publishedStateEvent?.payload?["state"], "error")
    XCTAssertEqual(rErr.publishedStateEvent?.priority, .urgent)

    let rOff = MQHookBridge.handleIngestedHook(
      record: makeHook(event: "SessionEnd", state: .off, at: tUrgent.addingTimeInterval(15)),
      previousState: .error,
      store: store,
      members: members,
      now: tUrgent.addingTimeInterval(15)
    )
    XCTAssertEqual(rOff.publishedStateEvent?.payload?["state"], "off")

    let immediateClaim = try store.claim(consumerId: "brain", matchTargets: ["role:brain"], now: tUrgent.addingTimeInterval(16))
    XCTAssertEqual(immediateClaim.compactMap { $0.payload?["state"] }, ["waiting", "error", "off"])
    _ = try store.ack(consumerId: "brain", seqs: immediateClaim.map(\.seq), now: tUrgent.addingTimeInterval(17))
  }

  // MARK: - 17. T100：MQWaiter 精准按 pending-done 到期点唤醒并交付

  func testMQWaiterWakesUpWhenPendingDoneMatures() throws {
    let store = MQStore(baseDir: tempRoot.appendingPathComponent("mq-t100-waiter-done").path)
    let waiter = MQWaiter(store: store, topic: "event")
    let now = Date()

    let worker = MemberRecord(
      id: "agy-wait-100",
      name: "agy-wait-100",
      tool: .agy,
      sessionId: "PANE-WAIT-100",
      path: "/tmp/haiyin",
      project: "haiyin",
      role: .worker
    )
    let stopRec = HookStateRecord(
      tool: .agy,
      sessionId: "sess-w-100",
      cwd: "/tmp/haiyin",
      paneId: "PANE-WAIT-100",
      event: "Stop",
      state: .done,
      updatedAt: HaiyinTime.iso(now),
      updatedAtEpoch: now.timeIntervalSince1970
    )
    let staged = MQHookBridge.handleIngestedHook(
      record: stopRec,
      previousState: .working,
      store: store,
      members: [worker],
      now: now,
      doneDebounceSeconds: 0.25
    )
    XCTAssertTrue(staged.pendingDoneStaged)

    let start = Date()
    let events = try waiter.waitForEvents(
      consumerId: "brain",
      matchTargets: ["role:brain"],
      timeoutSeconds: 5,
      batchMs: 50
    )
    let elapsed = Date().timeIntervalSince(start)
    XCTAssertEqual(events.count, 1)
    XCTAssertEqual(events.first?.payload?["state"], "done")
    XCTAssertGreaterThanOrEqual(elapsed, 0.2)
    XCTAssertLessThan(elapsed, 2.5)
  }

  // MARK: - 18. T106：state 事件只推派活的非大脑成员（含投产员），手开/收件/未登记/大脑均不推

  func testHookBridgeStateEventsOnlyForDispatchedMembers() throws {
    let store = MQStore(baseDir: tempRoot.appendingPathComponent("mq-t106-hook").path)
    let now = Date(timeIntervalSince1970: 1_765_400_000)

    let worker = MemberRecord(
      id: "agy-t106",
      name: "agy-t106",
      tool: .agy,
      sessionId: "PANE-W106",
      path: "/tmp/haiyin-w106",
      project: "haiyin",
      role: .worker
    )
    let deployer = MemberRecord(
      id: "claude-deploy",
      name: "投产员",
      tool: .claude,
      sessionId: "PANE-DEPLOY",
      conversationId: "conv-deploy",
      path: "/tmp/haiyin-deploy",
      project: "haiyin",
      role: .none,
      autoNamed: false
    )
    let autoMember = MemberRecord(
      id: "claude-manual",
      name: "claude-manual",
      tool: .claude,
      sessionId: "PANE-AUTO",
      conversationId: "conv-auto",
      path: "/tmp/haiyin-auto",
      project: "haiyin",
      role: .none,
      autoNamed: true
    )
    let inboxMember = MemberRecord(
      id: "codex-inbox-haiyin",
      name: "codex-inbox-haiyin",
      tool: .codex,
      sessionId: "PANE-INBOX",
      path: "/tmp/haiyin-inbox",
      project: "haiyin",
      role: .none
    )
    let brain = MemberRecord(
      id: "claude-haiyin",
      name: "claude-haiyin",
      tool: .claude,
      sessionId: "PANE-BRAIN-106",
      path: "/tmp/haiyin-brain",
      project: "haiyin",
      role: .brain
    )
    let members = [worker, deployer, autoMember, inboxMember, brain]

    // isDispatched 规则校验
    XCTAssertTrue(MQHookBridge.isDispatched(worker))
    XCTAssertTrue(MQHookBridge.isDispatched(deployer))
    XCTAssertFalse(MQHookBridge.isDispatched(autoMember))
    XCTAssertFalse(MQHookBridge.isDispatched(inboxMember))
    XCTAssertFalse(MQHookBridge.isDispatched(brain))

    // resolveAgent 覆盖：paneId / conversationId / cwd 三处命中与兜底分支
    let byConvDeploy = HookStateRecord(
      tool: .claude, sessionId: "conv-deploy", cwd: "/tmp/other", paneId: nil,
      event: "Stop", state: .done, updatedAt: HaiyinTime.iso(now), updatedAtEpoch: now.timeIntervalSince1970
    )
    XCTAssertTrue(MQHookBridge.resolveAgent(record: byConvDeploy, members: members).dispatched)

    let byConvAuto = HookStateRecord(
      tool: .claude, sessionId: "conv-auto", cwd: "/tmp/other", paneId: nil,
      event: "Stop", state: .done, updatedAt: HaiyinTime.iso(now), updatedAtEpoch: now.timeIntervalSince1970
    )
    XCTAssertFalse(MQHookBridge.resolveAgent(record: byConvAuto, members: members).dispatched)

    let byCwdAuto = HookStateRecord(
      tool: .claude, sessionId: "unknown-conv", cwd: "/tmp/haiyin-auto", paneId: nil,
      event: "Stop", state: .done, updatedAt: HaiyinTime.iso(now), updatedAtEpoch: now.timeIntervalSince1970
    )
    XCTAssertFalse(MQHookBridge.resolveAgent(record: byCwdAuto, members: members).dispatched)

    let byCwdDeploy = HookStateRecord(
      tool: .claude, sessionId: "unknown-conv", cwd: "/tmp/haiyin-deploy", paneId: nil,
      event: "Stop", state: .done, updatedAt: HaiyinTime.iso(now), updatedAtEpoch: now.timeIntervalSince1970
    )
    XCTAssertTrue(MQHookBridge.resolveAgent(record: byCwdDeploy, members: members).dispatched)

    let fallbackPaneRec = HookStateRecord(
      tool: .claude, sessionId: "unreg-s1", cwd: "/tmp/unregistered", paneId: "PANE-UNREG",
      event: "PermissionRequest", state: .waiting, waitingDetail: "Bash",
      updatedAt: HaiyinTime.iso(now), updatedAtEpoch: now.timeIntervalSince1970
    )
    XCTAssertFalse(MQHookBridge.resolveAgent(record: fallbackPaneRec, members: members).dispatched)

    let fallbackToolRec = HookStateRecord(
      tool: .codex, sessionId: "unreg-s2", cwd: "/tmp/unregistered", paneId: nil,
      event: "StopFailure", state: .error, errorDetail: "boom",
      updatedAt: HaiyinTime.iso(now), updatedAtEpoch: now.timeIntervalSince1970
    )
    XCTAssertFalse(MQHookBridge.resolveAgent(record: fallbackToolRec, members: members).dispatched)

    // 允许发布：worker 与投产员（waiting / error / off / done）
    let workerWait = MQHookBridge.handleIngestedHook(
      record: HookStateRecord(
        tool: .agy, sessionId: "s-w106", cwd: "/tmp/haiyin-w106", paneId: "PANE-W106",
        event: "PermissionRequest", state: .waiting, waitingDetail: "需要批准",
        updatedAt: HaiyinTime.iso(now), updatedAtEpoch: now.timeIntervalSince1970
      ),
      previousState: .working,
      store: store,
      members: members,
      now: now
    )
    XCTAssertEqual(workerWait.publishedStateEvent?.payload?["agentId"], "agy-t106")
    XCTAssertEqual(workerWait.publishedStateEvent?.payload?["state"], "waiting")

    let deployDone = MQHookBridge.handleIngestedHook(
      record: HookStateRecord(
        tool: .claude, sessionId: "conv-deploy", cwd: "/tmp/haiyin-deploy", paneId: "PANE-DEPLOY",
        event: "Stop", state: .done,
        updatedAt: HaiyinTime.iso(now), updatedAtEpoch: now.timeIntervalSince1970
      ),
      previousState: .working,
      store: store,
      members: members,
      now: now,
      doneDebounceSeconds: 0
    )
    XCTAssertEqual(deployDone.publishedStateEvent?.payload?["agentId"], "claude-deploy")
    XCTAssertEqual(deployDone.publishedStateEvent?.payload?["state"], "done")

    // 不允许发布：autoNamed / inbox 前缀 / 查不到成员（pane 与 tool 兜底）/ brain
    let blockedCases: [(String, HookStateRecord)] = [
      ("autoNamed-done", HookStateRecord(
        tool: .claude, sessionId: "conv-auto", cwd: "/tmp/haiyin-auto", paneId: "PANE-AUTO",
        event: "Stop", state: .done, updatedAt: HaiyinTime.iso(now), updatedAtEpoch: now.timeIntervalSince1970
      )),
      ("autoNamed-waiting", HookStateRecord(
        tool: .claude, sessionId: "conv-auto", cwd: "/tmp/haiyin-auto", paneId: "PANE-AUTO",
        event: "PermissionRequest", state: .waiting, waitingDetail: "Edit",
        updatedAt: HaiyinTime.iso(now), updatedAtEpoch: now.timeIntervalSince1970
      )),
      ("autoNamed-error", HookStateRecord(
        tool: .claude, sessionId: "conv-auto", cwd: "/tmp/haiyin-auto", paneId: "PANE-AUTO",
        event: "StopFailure", state: .error, errorDetail: "err",
        updatedAt: HaiyinTime.iso(now), updatedAtEpoch: now.timeIntervalSince1970
      )),
      ("autoNamed-off", HookStateRecord(
        tool: .claude, sessionId: "conv-auto", cwd: "/tmp/haiyin-auto", paneId: "PANE-AUTO",
        event: "SessionEnd", state: .off, updatedAt: HaiyinTime.iso(now), updatedAtEpoch: now.timeIntervalSince1970
      )),
      ("inbox-waiting", HookStateRecord(
        tool: .codex, sessionId: "s-inbox", cwd: "/tmp/haiyin-inbox", paneId: "PANE-INBOX",
        event: "PermissionRequest", state: .waiting, waitingDetail: "cmd",
        updatedAt: HaiyinTime.iso(now), updatedAtEpoch: now.timeIntervalSince1970
      )),
      ("inbox-done", HookStateRecord(
        tool: .codex, sessionId: "s-inbox", cwd: "/tmp/haiyin-inbox", paneId: "PANE-INBOX",
        event: "Stop", state: .done, updatedAt: HaiyinTime.iso(now), updatedAtEpoch: now.timeIntervalSince1970
      )),
      ("fallback-pane", fallbackPaneRec),
      ("fallback-tool", fallbackToolRec),
      ("brain-error", HookStateRecord(
        tool: .claude, sessionId: "s-brain", cwd: "/tmp/haiyin-brain", paneId: "PANE-BRAIN-106",
        event: "StopFailure", state: .error, errorDetail: "err",
        updatedAt: HaiyinTime.iso(now), updatedAtEpoch: now.timeIntervalSince1970
      )),
    ]

    for (label, rec) in blockedCases {
      let res = MQHookBridge.handleIngestedHook(
        record: rec,
        previousState: .working,
        store: store,
        members: members,
        now: now
      )
      XCTAssertNil(res.publishedStateEvent, "\(label) 不应发布 state 事件")
      XCTAssertFalse(res.pendingDoneStaged, "\(label) 不应暂存 pending done")
    }

    let events = store.readEvents()
    XCTAssertEqual(events.count, 2)
    XCTAssertEqual(events.compactMap { $0.payload?["agentId"] }, ["agy-t106", "claude-deploy"])
  }

  func testLivenessMonitorStateOffOnlyForDispatchedMembers() throws {
    let store = MQStore(baseDir: tempRoot.appendingPathComponent("mq-t106-liveness").path)
    let hooksDir = tempRoot.appendingPathComponent("hooks-t106").path
    try FileManager.default.createDirectory(atPath: hooksDir, withIntermediateDirectories: true)
    let now = Date(timeIntervalSince1970: 1_765_401_000)

    let worker = MemberRecord(
      id: "agy-t106",
      name: "agy-t106",
      tool: .agy,
      sessionId: "PANE-L-WORKER",
      path: "/tmp/haiyin",
      project: "haiyin",
      role: .worker
    )
    let deployer = MemberRecord(
      id: "claude-deploy",
      name: "claude-deploy",
      tool: .claude,
      sessionId: "PANE-L-DEPLOY",
      path: "/tmp/haiyin",
      project: "haiyin",
      role: .none
    )
    let autoMember = MemberRecord(
      id: "claude-manual",
      name: "claude-manual",
      tool: .claude,
      sessionId: "PANE-L-AUTO",
      path: "/tmp/haiyin",
      project: "haiyin",
      role: .none,
      autoNamed: true
    )
    let inboxMember = MemberRecord(
      id: "claude-inbox-1",
      name: "claude-inbox-1",
      tool: .claude,
      sessionId: "PANE-L-INBOX",
      path: "/tmp/haiyin",
      project: "haiyin",
      role: .none
    )
    let brain = MemberRecord(
      id: "claude-haiyin",
      name: "claude-haiyin",
      tool: .claude,
      sessionId: "PANE-L-BRAIN",
      path: "/tmp/haiyin",
      project: "haiyin",
      role: .brain
    )
    let members = [worker, deployer, autoMember, inboxMember, brain]

    // 额外写入一条未登记成员（查不到 members）的活跃 hook 快照
    let unregHook = HookStateRecord(
      tool: .claude,
      sessionId: "unreg-live-sess",
      cwd: "/tmp/unregistered",
      paneId: "PANE-L-UNREG",
      event: "PreToolUse",
      state: .working,
      updatedAt: HaiyinTime.iso(now),
      updatedAtEpoch: now.timeIntervalSince1970
    )
    let unregPath = HookStore.stateFilePath(tool: .claude, sessionId: "unreg-live-sess", hooksDir: hooksDir)
    let unregURL = URL(fileURLWithPath: unregPath)
    try FileManager.default.createDirectory(at: unregURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    let encoded = try JSONEncoder().encode(unregHook)
    try encoded.write(to: unregURL)

    func proc(pane: String, tool: AITool, pid: Int32) -> RunningProcess {
      RunningProcess(
        pid: pid, ppid: 1, ttyDev: 1, executablePath: "/usr/local/bin/\(tool.rawValue)",
        commandLine: tool.rawValue, cwd: "/tmp/haiyin", tool: tool, itermSessionId: pane
      )
    }

    var liveMap: [String: RunningProcess] = [
      "PANE-L-WORKER": proc(pane: "PANE-L-WORKER", tool: .agy, pid: 1001),
      "PANE-L-DEPLOY": proc(pane: "PANE-L-DEPLOY", tool: .claude, pid: 1002),
      "PANE-L-AUTO": proc(pane: "PANE-L-AUTO", tool: .claude, pid: 1003),
      "PANE-L-INBOX": proc(pane: "PANE-L-INBOX", tool: .claude, pid: 1004),
      "PANE-L-BRAIN": proc(pane: "PANE-L-BRAIN", tool: .claude, pid: 1005),
      "PANE-L-UNREG": proc(pane: "PANE-L-UNREG", tool: .claude, pid: 1006),
    ]

    let monitor = MQLivenessMonitor(
      store: store,
      topic: "event",
      hooksDir: hooksDir,
      membersProvider: { members },
      liveProcessesProvider: { liveMap }
    )
    XCTAssertTrue(monitor.checkOnce(now: now).isEmpty)

    // 全部进程异常退出（无 SessionEnd）
    liveMap = [:]
    let dropped = monitor.checkOnce(now: now.addingTimeInterval(30))
    let agentIds = Set(dropped.compactMap { $0.payload?["agentId"] })
    XCTAssertEqual(dropped.count, 2, "仅 worker 与投产员应补发 state: off")
    XCTAssertEqual(agentIds, ["agy-t106", "claude-deploy"])
    XCTAssertTrue(dropped.allSatisfy { $0.kind == .state && $0.payload?["state"] == "off" })
    XCTAssertEqual(store.readEvents().count, 2)
  }
}
