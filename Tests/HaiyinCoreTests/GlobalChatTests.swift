import Foundation
import XCTest
@testable import HaiyinCore

/// T102 专项测试：全局唯一 AI 群、project 标签、旧群重定向与只读归档、微信流独立、
/// MQ mention / 收件箱 / 已读回执 / 拍板卡走全局群，以及关标签自动删临时工人登记。
final class GlobalChatTests: XCTestCase {
  private var tempDir: URL!
  private var saved: [String: String?] = [:]
  private var base: String { tempDir.path + "/base" }
  private var docs: String { tempDir.path + "/docs" }

  override func setUpWithError() throws {
    tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("HaiyinT102Tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    for key in ["HAIYIN_BASE_DIR", "HAIYIN_DOCS_DIR"] {
      saved[key] = ProcessInfo.processInfo.environment[key]
    }
    setenv("HAIYIN_BASE_DIR", base, 1)
    setenv("HAIYIN_DOCS_DIR", docs, 1)
    try XCTSkipUnless(HaiyinPaths.base.hasPrefix(tempDir.standardizedFileURL.path), "必须在临时目录隔离测试")
    try XCTSkipUnless(HaiyinPaths.documentsDir.hasPrefix(tempDir.standardizedFileURL.path), "文稿目录必须在临时目录隔离")
    try HaiyinPaths.ensureDir(base)
    try Data(#"{"workspaces":[{"name":"haiyin"},{"name":"zhiyue"},{"name":"wechatflow"}]}"#.utf8)
      .write(to: URL(fileURLWithPath: base + "/config.json"))
  }

  override func tearDownWithError() throws {
    for (key, value) in saved {
      if let value { setenv(key, value, 1) } else { unsetenv(key) }
    }
    if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
  }

  private func makePresence(
    id: String, name: String? = nil, tool: AITool = .agy, role: CollabRole = .worker,
    project: String? = nil, task: String? = nil, paneId: String? = nil
  ) -> AgentPresence {
    let pane = paneId.map { ITermPane(window: 1, tab: 1, pane: 1, sessionId: $0, tty: "", path: "/tmp/\(project ?? "p")", name: "") }
    return AgentPresence(
      id: id,
      name: name ?? id,
      tool: tool,
      role: role,
      project: project,
      task: task,
      path: "/tmp/\(project ?? "p")",
      pane: pane,
      state: pane == nil ? .off : .idle
    )
  }

  // MARK: - 1. say 默认进全局群并带 project，站长可为空

  func testSayDefaultsToGlobalRoomWithSenderProject() throws {
    let brain = MemberRecord(id: "claude-haiyin", name: "claude-haiyin", tool: .claude, sessionId: "P-BRAIN", path: "/tmp/haiyin", project: "haiyin", role: .brain)
    let worker = MemberRecord(id: "agy-t102", name: "agy-t102", tool: .agy, sessionId: "P-W1", path: "/tmp/zhiyue", project: "zhiyue", task: "T102", role: .worker)
    try MemberStore.save([brain, worker])

    let presences = [
      makePresence(id: "claude-haiyin", tool: .claude, role: .brain, project: "haiyin", paneId: "P-BRAIN"),
      makePresence(id: "agy-t102", tool: .agy, role: .worker, project: "zhiyue", task: "T102", paneId: "P-W1"),
    ]

    // 不写群名 → 落全局 AI 群（groups/ai/），消息带发言人项目 zhiyue
    let outcome = try HaiyinCoordinator.sayWithPresences(
      target: nil,
      mentions: ["claude-haiyin"],
      body: "汇报进展",
      explicitFrom: "agy-t102",
      presences: presences,
      watchedInboxes: { ["claude-haiyin", "role:brain"] },
      deliver: { targets, _, _, _ in
        targets.map { HaiyinCoordinator.DeliveryReport(target: $0.name, delivered: false, state: $0.state, inbox: true) }
      }
    )

    XCTAssertEqual(outcome.room, ChatStore.globalRoomName)
    XCTAssertNil(outcome.redirectNote)
    XCTAssertEqual(outcome.message.project, "zhiyue")
    XCTAssertTrue(FileManager.default.fileExists(atPath: docs + "/groups/ai/chat.jsonl"))

    // 简写 say <成员> "…" → 落全局 AI 群并 @ 对方
    let shorthand = try HaiyinCoordinator.sayWithPresences(
      target: "agy-t102",
      mentions: [],
      body: "请补充单测",
      explicitFrom: "claude-haiyin",
      presences: presences,
      watchedInboxes: { [] },
      deliver: { targets, _, _, _ in
        targets.map { HaiyinCoordinator.DeliveryReport(target: $0.name, delivered: true, state: $0.state) }
      }
    )
    XCTAssertEqual(shorthand.room, ChatStore.globalRoomName)
    XCTAssertNil(shorthand.redirectNote)
    XCTAssertEqual(shorthand.message.project, "haiyin")
    XCTAssertEqual(shorthand.message.mentions, ["agy-t102"])

    // 站长发言 project 可为空
    let userMsg = try HaiyinCoordinator.sayWithPresences(
      target: nil,
      mentions: [],
      body: "全员同步一下",
      explicitFrom: "user",
      presences: presences,
      watchedInboxes: { [] }
    )
    XCTAssertEqual(userMsg.room, ChatStore.globalRoomName)
    XCTAssertNil(userMsg.message.project)
  }

  // MARK: - 2. 旧群名写法落到全局群并给提示，旧群文件不被改写

  func testSayWithLegacyGroupNameRedirectsToGlobalAndKeepsOldLogUntouched() throws {
    let oldRoom = try ChatStore.ensureProjectRoom(project: "haiyin")
    _ = try ChatStore.appendMessage(room: oldRoom.room, kind: .group, from: "claude-haiyin", to: [], body: "历史消息", delivered: true)
    let oldLogPath = ChatStore.jsonlPath(room: oldRoom.room, kind: .group)
    let oldBefore = try Data(contentsOf: URL(fileURLWithPath: oldLogPath))

    let brain = makePresence(id: "claude-haiyin", tool: .claude, role: .brain, project: "haiyin", paneId: "P-BRAIN")
    let worker = makePresence(id: "agy-t102", tool: .agy, role: .worker, project: "zhiyue", task: "T102", paneId: "P-W1")

    let redirected = try HaiyinCoordinator.sayWithPresences(
      target: "haiyin",
      mentions: ["claude-haiyin"],
      body: "用旧群名发的消息",
      explicitFrom: "agy-t102",
      presences: [brain, worker],
      watchedInboxes: { ["claude-haiyin"] },
      deliver: { targets, _, _, _ in
        targets.map { HaiyinCoordinator.DeliveryReport(target: $0.name, delivered: false, state: $0.state, inbox: true) }
      }
    )

    XCTAssertEqual(redirected.room, ChatStore.globalRoomName)
    XCTAssertNotNil(redirected.redirectNote)
    XCTAssertTrue(redirected.redirectNote?.contains("haiyin") == true)
    XCTAssertEqual(redirected.message.project, "zhiyue")
    XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: oldLogPath)), oldBefore, "旧项目群只读归档，绝不能再写入")

    // listThreads 中全局群排最前、旧项目群标为归档
    let threads = ChatStore.listThreads()
    XCTAssertEqual(threads.first?.isGlobal, true)
    XCTAssertEqual(threads.first?.title, ChatStore.globalRoomTitle)
    let archived = try XCTUnwrap(threads.first { $0.project == "haiyin" })
    XCTAssertTrue(archived.isArchived)
  }

  // MARK: - 3. 微信流独立保留，不受全局群影响

  func testWechatflowRemainsIndependent() throws {
    let wfMember = makePresence(id: "claude-inbox-abc", name: "微信·产品群", tool: .claude, role: .none, project: "wechatflow", paneId: "P-WF")

    let explicitWF = try HaiyinCoordinator.sayWithPresences(
      target: "wechatflow",
      mentions: ["claude-inbox-abc"],
      body: "整理新聊天记录",
      explicitFrom: "user",
      presences: [wfMember],
      watchedInboxes: { [] },
      deliver: { targets, _, _, _ in
        targets.map { HaiyinCoordinator.DeliveryReport(target: $0.name, delivered: true, state: $0.state) }
      }
    )
    XCTAssertEqual(explicitWF.room, "wechatflow")
    XCTAssertNil(explicitWF.redirectNote)
    XCTAssertTrue(FileManager.default.fileExists(atPath: docs + "/projects/wechatflow/chats/chat.jsonl"))
    XCTAssertFalse(FileManager.default.fileExists(atPath: docs + "/groups/ai/chat.jsonl"))

    // 省略群名发给微信流成员也留在微信流群
    let implicitWF = try HaiyinCoordinator.sayWithPresences(
      target: nil,
      mentions: ["claude-inbox-abc"],
      body: "续办第二批附件",
      explicitFrom: "user",
      presences: [wfMember],
      watchedInboxes: { [] },
      deliver: { targets, _, _, _ in
        targets.map { HaiyinCoordinator.DeliveryReport(target: $0.name, delivered: true, state: $0.state) }
      }
    )
    XCTAssertEqual(implicitWF.room, "wechatflow")

    let threads = ChatStore.listThreads()
    let wfThread = try XCTUnwrap(threads.first { $0.isWechatflow })
    XCTAssertFalse(wfThread.isArchived)
    XCTAssertEqual(wfThread.messageCount, 2)
  }

  // MARK: - 4. inbox / 已读回执 / MQ mention / 拍板卡走全局群且按发言人项目路由

  func testInboxReadReceiptsMQMentionAndAskUseGlobalRoom() throws {
    let brain = MemberRecord(id: "claude-haiyin", name: "claude-haiyin", tool: .claude, sessionId: "P-B", path: "/tmp/haiyin", project: "haiyin", role: .brain)
    let worker = MemberRecord(id: "agy-zhiyue", name: "agy-zhiyue", tool: .agy, sessionId: "P-W", path: "/tmp/zhiyue", project: "zhiyue", task: "T9", role: .worker)
    try MemberStore.save([brain, worker])

    let inbox = try ChatInbox(memberID: brain.id, memberNames: [brain.name])

    let presences = [
      makePresence(id: brain.id, tool: .claude, role: .brain, project: "haiyin", paneId: "P-B"),
      makePresence(id: worker.id, tool: .agy, role: .worker, project: "zhiyue", task: "T9", paneId: "P-W"),
    ]

    let outcome = try HaiyinCoordinator.sayWithPresences(
      target: nil,
      mentions: [brain.id],
      body: "知月任务完成",
      explicitFrom: worker.id,
      presences: presences,
      watchedInboxes: { [brain.id, "role:brain"] },
      deliver: { targets, _, _, _ in
        targets.map { HaiyinCoordinator.DeliveryReport(target: $0.name, delivered: false, state: $0.state, inbox: true) }
      }
    )
    XCTAssertEqual(outcome.room, ChatStore.globalRoomName)

    // MQ mention 事件落在全局群 ai，但路由目标仍按发言人项目算出 brain:zhiyue
    let claimed = try MQStore.shared.claim(
      topic: MQStore.defaultTopic,
      consumerId: "brain",
      matchTargets: [brain.id, "role:brain"]
    )
    XCTAssertEqual(claimed.count, 1)
    XCTAssertEqual(claimed[0].room, ChatStore.globalRoomName)
    XCTAssertEqual(claimed[0].project, "zhiyue")
    XCTAssertTrue(claimed[0].to.contains("brain:zhiyue"))
    XCTAssertTrue(claimed[0].to.contains("role:brain"))

    // watch --inbox 能从全局群收到该消息
    var inboxItems: [ChatInbox.Item] = []
    try inbox.poll { inboxItems.append($0) }
    XCTAssertEqual(inboxItems.count, 1)
    XCTAssertEqual(inboxItems[0].room, ChatStore.globalRoomName)
    XCTAssertEqual(inboxItems[0].message.project, "zhiyue")

    // T100 已读回执：ack 后全局群消息对大脑标已读、清掉 inbox
    _ = try MQStore.shared.ack(topic: MQStore.defaultTopic, consumerId: "brain", seqs: [claimed[0].seq])
    XCTAssertTrue(ChatStore.isMessageRead(room: ChatStore.globalRoomName, kind: .group, seq: outcome.message.seq, by: brain.id))
    let reloaded = ChatStore.readMessages(room: ChatStore.globalRoomName, kind: .group).first { $0.seq == outcome.message.seq }
    XCTAssertNil(reloaded?.inbox)

    // 拍板问题卡与答复也进全局群并带 project
    let ask = try AskStore.create(project: "zhiyue", task: "T9", asker: brain.id, question: "是否发版？", options: ["发", "缓"])
    _ = try AskStore.resolve(ask.id, text: "发")
    let allGlobal = ChatStore.readMessages(room: ChatStore.globalRoomName, kind: .group)
    let askMsgs = allGlobal.filter { $0.ask?.id == ask.id }
    XCTAssertEqual(askMsgs.count, 2)
    XCTAssertEqual(askMsgs.map(\.project), ["zhiyue", "zhiyue"])
  }

  // MARK: - 5. tab close --forget 删非大脑成员登记，绝不删大脑

  func testForgetClosedPaneDeletesNonBrainOnly() throws {
    let brain = MemberRecord(id: "claude-haiyin", name: "claude-haiyin", tool: .claude, sessionId: "P-BRAIN", path: "/tmp/haiyin", project: "haiyin", role: .brain)
    let taskWorker = MemberRecord(id: "agy-t102", name: "agy-t102", tool: .agy, sessionId: "P-TEMP", path: "/tmp/wt/T102", project: "haiyin", task: "T102", role: .worker)
    let manualWorker = MemberRecord(id: "codex-long", name: "codex-long", tool: .codex, sessionId: "P-MANUAL", path: "/tmp/haiyin", project: "haiyin", task: nil, role: .worker)
    let deployer = MemberRecord(id: "claude-deploy", name: "投产员", tool: .claude, sessionId: "P-DEPLOY", path: "/tmp/haiyin", project: "haiyin", task: "T99", role: .none)
    let qa = MemberRecord(id: "codex-qa", name: "验收员", tool: .codex, sessionId: "P-QA", path: "/tmp/haiyin", project: "haiyin", task: "T102", role: .qa)
    try MemberStore.save([brain, taskWorker, manualWorker, deployer, qa])

    // 显式 --forget 走 forgetClosedPane：绝不删大脑，也绝不误删其他分屏的成员
    XCTAssertEqual(try MemberStore.forgetClosedPane("P-BRAIN"), [])
    XCTAssertEqual(try MemberStore.forgetClosedPane("P-UNKNOWN"), [])

    // 非大脑成员（含带任务号工人、投产员、验收员、无任务号工人）在传 --forget 时均按原分屏删除
    XCTAssertEqual(try MemberStore.forgetClosedPane("P-TEMP"), ["agy-t102"])
    XCTAssertEqual(try MemberStore.forgetClosedPane("P-DEPLOY"), ["claude-deploy"])
    let afterForget = Set(try MemberStore.loadChecked().map(\.id))
    XCTAssertEqual(afterForget, ["claude-haiyin", "codex-long", "codex-qa"])
  }
}
