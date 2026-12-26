@testable import HaiyinApp
import HaiyinCore
import XCTest

@MainActor
final class PendingSendsTests: XCTestCase {
  private let t0 = Date(timeIntervalSince1970: 1_766_300_000)
  private let member = "m1"

  private func user(_ id: Int, _ text: String, _ offset: TimeInterval) -> TimelineItem {
    TimelineItem(id: id, role: .user, text: text, date: t0.addingTimeInterval(offset))
  }

  private func send(_ text: String, at offset: TimeInterval = 0, images: [String] = [],
                    status: PendingSend.Status = .sending) -> PendingSend {
    PendingSend(memberId: member, text: text, attachments: images,
                sentAt: t0.addingTimeInterval(offset), status: status)
  }

  func testMatchesTextPrefixIgnoringWhitespace() {
    let store = PendingSendStore()
    let head = String(repeating: "字", count: 40)
    let s = send("\(head.prefix(20))\n \(head.suffix(20))尾巴不同也算")
    store.add(s)
    XCTAssertEqual(store.reconcile(memberId: member, items: [user(1, "无关", 1)], now: t0), [])
    XCTAssertEqual(store.reconcile(memberId: member, items: [user(1, "无关", 1), user(2, "前缀 " + head, 2)], now: t0), [s.id])
    XCTAssertTrue(store.list(member).isEmpty)
  }

  func testEarlierMessageDoesNotMatch() {
    let store = PendingSendStore()
    let s = send("继续")
    store.add(s)
    XCTAssertEqual(store.reconcile(memberId: member, items: [user(1, "继续", -6)], now: t0), [])
    XCTAssertEqual(store.reconcile(memberId: member, items: [user(1, "继续", -6), user(2, "继续", -4)], now: t0), [s.id])
  }

  func testImageOnlyMatchesFirstUserMessage() {
    let store = PendingSendStore()
    let s = send(" ", images: ["/a/1.png"])
    let failed = send("", images: ["/a/2.png"], status: .failed("离线"))
    store.add(s)
    store.add(failed)
    let reply = TimelineItem(id: 1, role: .reply, text: "回复", date: t0.addingTimeInterval(1))
    XCTAssertEqual(store.reconcile(memberId: member, items: [reply], now: t0), [])
    let items = [reply, user(2, "[Image #1]", 2), user(3, "别的", 3)]
    XCTAssertEqual(store.reconcile(memberId: member, items: items, now: t0), [s.id])
    XCTAssertEqual(store.list(member), [failed])
  }

  func testDeliveredExpiresAfter60Seconds() {
    let store = PendingSendStore()
    let s = send("/compact")
    store.add(s)
    store.update(s.id, memberId: member, status: .delivered, now: t0.addingTimeInterval(10))
    XCTAssertEqual(store.reconcile(memberId: member, items: [], now: t0.addingTimeInterval(69)), [])
    XCTAssertEqual(store.reconcile(memberId: member, items: [], now: t0.addingTimeInterval(70)), [s.id])
  }

  func testSlashClearDeliveredExpiresAfter60SecondsEvenWhenNewMessagesArrive() {
    let store = PendingSendStore()
    let clearSend = send("/clear")
    store.add(clearSend)
    store.update(clearSend.id, memberId: member, status: .delivered, now: t0.addingTimeInterval(2))

    let nextMsg = user(1, "新会话的第一条任务", 5)
    XCTAssertEqual(store.reconcile(memberId: member, items: [nextMsg], now: t0.addingTimeInterval(61)), [])
    XCTAssertEqual(store.list(member).map(\.status), [.delivered])
    XCTAssertEqual(store.reconcile(memberId: member, items: [nextMsg], now: t0.addingTimeInterval(62)), [clearSend.id])
    XCTAssertTrue(store.list(member).isEmpty)
  }

  func testQueuedNeverExpires() {
    let store = PendingSendStore()
    let s = send("排队的", status: .queued)
    store.add(s)
    XCTAssertEqual(store.reconcile(memberId: member, items: [], now: t0.addingTimeInterval(3600)), [])
    XCTAssertEqual(store.reconcile(memberId: member, items: [user(9, "排队的", 3600)], now: t0.addingTimeInterval(3601)), [s.id])
  }

  func testQueuedKeepsMqSeq() throws {
    let store = PendingSendStore()
    let s = send("排队的")
    store.add(s)
    let json = Data(#"{"target":"m1","name":"m1","status":"queued","state":"working","mqSeq":42}"#.utf8)
    XCTAssertEqual(DirectSendRunner.parse(status: 0, stdout: json, stderr: Data()), .queued(seq: 42))
    store.update(s.id, memberId: member, status: .queued, mqSeq: 42)
    store.update(s.id, memberId: member, status: .sending)
    XCTAssertEqual(store.list(member).first?.mqSeq, 42)
  }

  func testCanSendNow() {
    var s = send("排队的", status: .queued)
    XCTAssertFalse(s.canSendNow(memberState: .working), "没有序号不给按钮")
    s.mqSeq = 42
    XCTAssertTrue(s.canSendNow(memberState: .working))
    XCTAssertTrue(s.canSendNow(memberState: .idle))
    XCTAssertFalse(s.canSendNow(memberState: .waiting), "等批准时不给按钮")
    s.status = .sending
    XCTAssertFalse(s.canSendNow(memberState: .working))
  }

  func testForceArguments() {
    XCTAssertEqual(DirectSendRunner.arguments(memberId: "m1", force: false, dropQueuedSeq: 42), ["send", "m1", "-", "--json"])
    XCTAssertEqual(DirectSendRunner.arguments(memberId: "m1", force: true, dropQueuedSeq: 42),
                   ["send", "m1", "-", "--json", "--now", "--drop-queued", "42"])
  }

  func testRepeatedTextNeedsItsOwnMessage() {
    let store = PendingSendStore()
    let a = send("继续")
    store.add(a)
    XCTAssertEqual(store.reconcile(memberId: member, items: [user(1, "继续", 1)], now: t0), [a.id])
    let b = send("继续", at: 3)
    store.add(b)
    XCTAssertEqual(store.reconcile(memberId: member, items: [user(1, "继续", 1)], now: t0), [])
    XCTAssertEqual(store.reconcile(memberId: member, items: [user(1, "继续", 1), user(2, "继续", 4)], now: t0), [b.id])
  }

  func testRequestEditMovesFailedOutOfList() {
    let store = PendingSendStore()
    let s = send("重来", images: ["/a/1.png"], status: .failed("离线"))
    store.add(s)
    store.requestEdit(s)
    XCTAssertTrue(store.list(member).isEmpty)
    XCTAssertEqual(store.takeEditRequest(member), s)
    XCTAssertNil(store.takeEditRequest(member))
  }

  func testMatchHandlesWrappedPastedContentText() {
    let store = PendingSendStore()
    let s = send("第一行内容\n第二行内容", status: .queued)
    store.add(s)
    let wrapped = user(1, "<pasted_content id=\"cb1\">\n第一行内容\n第二行内容\n</pasted_content id=\"cb1\">", 2)
    XCTAssertEqual(store.reconcile(memberId: member, items: [wrapped], now: t0.addingTimeInterval(3)), [s.id])
    XCTAssertTrue(store.list(member).isEmpty)
  }

  func testQueuedSendBecomesDeliveredAndExpiresWhenMQEventSettled() throws {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("pending-mq-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }

    let mq = MQStore(baseDir: tmp.path)
    let ev = try mq.publish(eventInput: MQEventInput(
      kind: .input,
      from: "user",
      to: [member],
      summary: "排队的指令"
    ))
    let store = PendingSendStore(
      isQueuedSettled: { m, seq in PendingSendStore.isMQSeqSettled(memberId: m, seq: seq, store: mq) },
      queuedPollInterval: 60
    )

    var s = send("排队的指令", status: .queued)
    s.mqSeq = ev.seq
    store.add(s)

    // 尚未补推/销掉：保持 .queued 且不超时
    XCTAssertFalse(PendingSendStore.isMQSeqSettled(memberId: member, seq: ev.seq, store: mq))
    XCTAssertEqual(store.reconcile(memberId: member, items: [], now: t0.addingTimeInterval(120)), [])
    XCTAssertEqual(store.list(member).first?.status, .queued)

    // 模拟 MQ 补推后 ack 该事件
    _ = try mq.ack(consumerId: member, seqs: [ev.seq], matchTargets: [member])
    XCTAssertTrue(PendingSendStore.isMQSeqSettled(memberId: member, seq: ev.seq, store: mq))

    // reconcile 发现 MQ 已完结 → 转为 .delivered，走 60 秒兜底移除
    let settledAt = t0.addingTimeInterval(130)
    XCTAssertEqual(store.reconcile(memberId: member, items: [], now: settledAt), [])
    XCTAssertEqual(store.list(member).first?.status, .delivered)
    XCTAssertEqual(store.reconcile(memberId: member, items: [], now: settledAt.addingTimeInterval(59)), [])
    XCTAssertEqual(store.reconcile(memberId: member, items: [], now: settledAt.addingTimeInterval(60)), [s.id])
    XCTAssertTrue(store.list(member).isEmpty)
  }

  func testQueuedWatcherPromotesToDeliveredAutomatically() async throws {
    final class Flag: @unchecked Sendable {
      var settled = false
    }
    let flag = Flag()
    let store = PendingSendStore(
      isQueuedSettled: { _, _ in flag.settled },
      queuedPollInterval: 0.03
    )
    let s = send("等补推的指令")
    store.add(s)
    store.update(s.id, memberId: member, status: .queued, mqSeq: 9)
    XCTAssertEqual(store.list(member).first?.status, .queued)

    flag.settled = true
    try await Task.sleep(for: .milliseconds(120))
    XCTAssertEqual(store.list(member).first?.status, .delivered)
    store.remove(s.id, memberId: member)
  }

  // MARK: - T232：重置斜杠命令送达后立即移除气泡并触发界面刷新

  func testResetSlashCommandsRemoveBubbleImmediatelyAndTriggerRefreshOnDelivered() async {
    for cmd in ["/clear", "/new", "/reset"] {
      var refreshCalls = 0
      let store = PendingSendStore(
        sendHandler: { _, _, _, _ in .delivered },
        onResetDelivered: { refreshCalls += 1 }
      )
      store.submit(memberId: member, text: cmd, attachments: [])
      await store.waitForSendTasks(memberId: member)

      XCTAssertTrue(store.list(member).isEmpty, "\(cmd) 送达后应立即移除待送达气泡，不滞留 60 秒")
      XCTAssertEqual(refreshCalls, 1, "\(cmd) 送达后应立即触发一次界面刷新")
    }
  }

  func testNonResetCommandsAndFailedOrQueuedResetDoNotRemoveBubbleOrRefresh() async {
    var refreshCalls = 0
    let deliveredStore = PendingSendStore(
      sendHandler: { _, _, _, _ in .delivered },
      onResetDelivered: { refreshCalls += 1 }
    )
    deliveredStore.submit(memberId: member, text: "/compact", attachments: [])
    deliveredStore.submit(memberId: member, text: "普通消息", attachments: [])
    await deliveredStore.waitForSendTasks(memberId: member)

    XCTAssertEqual(deliveredStore.list(member).count, 2, "非重置命令送达后应继续保留气泡走 60 秒兜底")
    XCTAssertEqual(deliveredStore.list(member).map(\.status), [.delivered, .delivered])
    XCTAssertEqual(refreshCalls, 0)

    let failedStore = PendingSendStore(
      sendHandler: { _, _, _, _ in .failed("投递失败") },
      onResetDelivered: { refreshCalls += 1 }
    )
    failedStore.submit(memberId: member, text: "/clear", attachments: [])
    await failedStore.waitForSendTasks(memberId: member)

    XCTAssertEqual(failedStore.list(member).map(\.status), [.failed("投递失败")])
    XCTAssertEqual(refreshCalls, 0)

    let queuedStore = PendingSendStore(
      isQueuedSettled: { _, _ in false },
      queuedPollInterval: 60,
      sendHandler: { _, _, _, _ in .queued(seq: 77) },
      onResetDelivered: { refreshCalls += 1 }
    )
    queuedStore.submit(memberId: member, text: "/clear", attachments: [])
    await queuedStore.waitForSendTasks(memberId: member)

    XCTAssertEqual(queuedStore.list(member).map(\.status), [.queued])
    XCTAssertEqual(refreshCalls, 0)
    if let id = queuedStore.list(member).first?.id {
      queuedStore.remove(id, memberId: member)
    }
  }

  // MARK: - T237：启动中开场气泡、模板 matchText 去重、状态转换与成员 ID 迁移

  func testAddOpeningCreatesStartingBubble() {
    let store = PendingSendStore()
    let id = store.addOpening(
      memberId: member,
      displayText: "帮我核对这份表格",
      attachments: ["/tmp/report.xlsx"],
      matchText: "请读取技能模板并处理文件 /tmp/report.xlsx\n用户需求：帮我核对这份表格",
      now: t0
    )

    let list = store.list(member)
    XCTAssertEqual(list.count, 1)
    XCTAssertEqual(list.first?.id, id)
    XCTAssertEqual(list.first?.memberId, member)
    XCTAssertEqual(list.first?.text, "帮我核对这份表格")
    XCTAssertEqual(list.first?.attachments, ["/tmp/report.xlsx"])
    XCTAssertEqual(list.first?.matchText, "请读取技能模板并处理文件 /tmp/report.xlsx\n用户需求：帮我核对这份表格")
    XCTAssertEqual(list.first?.status, .starting)
    // 启动中不走 60 秒送达超时
    XCTAssertEqual(store.reconcile(memberId: member, items: [], now: t0.addingTimeInterval(120)), [])
    XCTAssertEqual(store.list(member).count, 1)
  }

  func testMatchTemplateOpeningByMatchTextWithoutDoubleConsuming() {
    let store = PendingSendStore()
    let templatePrefix = "请按技能「文档核对」处理以下文件并输出结构化审阅结论，先列出所有关键差异与遗漏项"
    let firstId = store.addOpening(
      memberId: member,
      displayText: "帮我检查一下",
      matchText: "\(templatePrefix)\n文件：/tmp/a.md",
      now: t0
    )

    let unrelated = user(1, "无关历史消息", 1)
    XCTAssertEqual(store.reconcile(memberId: member, items: [unrelated], now: t0.addingTimeInterval(2)), [])

    // 真实 JSONL 写入的是完整技能模板（不包含简短展示文案本身），仍能靠 matchText 精准匹配并替换 .starting 气泡
    let realTemplateMsg = user(2, "\(templatePrefix)\n文件：/tmp/a.md\n补充要求：按条目输出", 3)
    XCTAssertEqual(store.reconcile(memberId: member, items: [unrelated, realTemplateMsg], now: t0.addingTimeInterval(4)), [firstId])
    XCTAssertTrue(store.list(member).isEmpty)

    // 同一模板消息已被消费，后续新加一条相同模板的开场气泡不应误消费前一条真实消息
    let secondId = store.addOpening(
      memberId: member,
      displayText: "再检查一遍",
      matchText: "\(templatePrefix)\n文件：/tmp/a.md",
      now: t0.addingTimeInterval(5)
    )
    XCTAssertEqual(store.reconcile(memberId: member, items: [unrelated, realTemplateMsg], now: t0.addingTimeInterval(6)), [])
    XCTAssertEqual(store.list(member).map(\.id), [secondId])

    let secondRealMsg = user(3, "\(templatePrefix)\n文件：/tmp/a.md\n第二轮", 7)
    XCTAssertEqual(store.reconcile(memberId: member, items: [unrelated, realTemplateMsg, secondRealMsg], now: t0.addingTimeInterval(8)), [secondId])
    XCTAssertTrue(store.list(member).isEmpty)
  }

  func testStartingTransitionsToDeliveredAndFailed() {
    let store = PendingSendStore()

    let okId = store.addOpening(memberId: member, displayText: "第一条开场任务", now: t0)
    store.update(okId, memberId: member, status: .delivered, now: t0.addingTimeInterval(5))
    XCTAssertEqual(store.list(member).first?.status, .delivered)
    XCTAssertEqual(store.reconcile(memberId: member, items: [], now: t0.addingTimeInterval(64)), [])
    XCTAssertEqual(store.reconcile(memberId: member, items: [], now: t0.addingTimeInterval(65)), [okId])
    XCTAssertTrue(store.list(member).isEmpty)

    let failId = store.addOpening(memberId: member, displayText: "第二条开场任务", now: t0.addingTimeInterval(70))
    store.update(failId, memberId: member, status: .failed("等待 agy 启动就绪超时"), now: t0.addingTimeInterval(75))
    XCTAssertEqual(store.list(member).first?.status, .failed("等待 agy 启动就绪超时"))
    // 失败气泡不会因超时消失
    XCTAssertEqual(store.reconcile(memberId: member, items: [], now: t0.addingTimeInterval(300)), [])
    XCTAssertEqual(store.list(member).map(\.id), [failId])
  }

  func testMigrateMovesStartingOpeningToNewMemberId() {
    let store = PendingSendStore()
    let tempPaneId = "pane-temp-1"
    let formalMemberId = "agy9"

    let openingId = store.addOpening(
      memberId: tempPaneId,
      displayText: "梳理项目结构",
      matchText: "请先阅读守则，再梳理项目结构",
      now: t0
    )

    // 同 ID 或不存在的旧 ID 迁移应无操作
    store.migrate(from: tempPaneId, to: tempPaneId)
    store.migrate(from: "non-existent", to: formalMemberId)
    XCTAssertEqual(store.list(tempPaneId).map(\.id), [openingId])
    XCTAssertTrue(store.list(formalMemberId).isEmpty)

    // 迁移至正式成员 ID 并同步更新 send.memberId
    store.migrate(from: tempPaneId, to: formalMemberId)
    XCTAssertTrue(store.list(tempPaneId).isEmpty)
    XCTAssertEqual(store.list(formalMemberId).count, 1)
    XCTAssertEqual(store.list(formalMemberId).first?.id, openingId)
    XCTAssertEqual(store.list(formalMemberId).first?.memberId, formalMemberId)
    XCTAssertEqual(store.list(formalMemberId).first?.status, .starting)

    // 迁移后在新 ID 上状态更新与 reconcile 均生效
    store.update(openingId, memberId: formalMemberId, status: .delivered, now: t0.addingTimeInterval(3))
    XCTAssertEqual(store.list(formalMemberId).first?.status, .delivered)
    let matched = user(1, "请先阅读守则，再梳理项目结构", 4)
    XCTAssertEqual(store.reconcile(memberId: formalMemberId, items: [matched], now: t0.addingTimeInterval(5)), [openingId])
    XCTAssertTrue(store.list(formalMemberId).isEmpty)
  }
}
