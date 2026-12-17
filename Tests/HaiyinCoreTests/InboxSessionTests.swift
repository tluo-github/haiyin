import XCTest
@testable import HaiyinCore

final class InboxSessionTests: XCTestCase {
  private let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("t71-\(UUID().uuidString)")
  private var store: InboxStore { InboxStore(base: tmp.path, documents: tmp.path) }

  override func setUpWithError() throws {
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws {
    try FileManager.default.removeItem(at: tmp)
  }

  // MARK: - 工作区路径前缀匹配

  func testWorkspacePrefixMatching() throws {
    let configFile = tmp.appendingPathComponent("config.json")
    let wechatRoot = tmp.appendingPathComponent("微信流").path
    let nestedRoot = tmp.appendingPathComponent("微信流/特例").path
    let codeRoot = tmp.appendingPathComponent("Code/haiyin").path
    let json: [String: Any] = [
      "workspaces": [
        ["name": "wechatflow", "path": wechatRoot + "/"],
        ["name": "wechatflow-special", "path": nestedRoot],
        ["name": "haiyin", "path": codeRoot],
      ]
    ]
    try JSONSerialization.data(withJSONObject: json).write(to: configFile)

    XCTAssertTrue(HaiyinPaths.isPath(wechatRoot, inside: wechatRoot))
    XCTAssertTrue(HaiyinPaths.isPath(wechatRoot + "/西瓜虫", inside: wechatRoot))
    XCTAssertFalse(HaiyinPaths.isPath(wechatRoot + "2/西瓜虫", inside: wechatRoot))

    XCTAssertEqual(HaiyinPaths.matchingWorkspaceName(for: wechatRoot, configFile: configFile.path), "wechatflow")
    XCTAssertEqual(HaiyinPaths.matchingWorkspaceName(for: wechatRoot + "/西瓜虫", configFile: configFile.path), "wechatflow")
    XCTAssertEqual(HaiyinPaths.matchingWorkspaceName(for: nestedRoot + "/子目录", configFile: configFile.path), "wechatflow-special")
    XCTAssertNil(HaiyinPaths.matchingWorkspaceName(for: wechatRoot + "2/西瓜虫", configFile: configFile.path))
    XCTAssertEqual(HaiyinPaths.wechatflowWorkspaceRoot(configFile: configFile.path), HaiyinPaths.normalizePath(wechatRoot))
  }

  // MARK: - 按聊天/工作区找已有会话

  func testFinderRanksSameChatAndExcludesBrokenOffline() throws {
    let wechatRoot = tmp.appendingPathComponent("微信流")
    let chatADir = wechatRoot.appendingPathComponent("西瓜虫")
    let chatBDir = wechatRoot.appendingPathComponent("产品群")
    let externalDir = tmp.appendingPathComponent("Code/haiyin")
    let skillDir = tmp.appendingPathComponent("SkillWorkspace")
    for dir in [chatADir, chatBDir, externalDir, skillDir] {
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    let cid1 = UUID().uuidString.lowercased()
    let cid2 = UUID().uuidString.lowercased()
    let cid3 = UUID().uuidString.lowercased()
    let cid4 = UUID().uuidString.lowercased()
    let file1 = tmp.appendingPathComponent("\(cid1).jsonl")
    let file2 = tmp.appendingPathComponent("\(cid2).jsonl")
    let file3 = tmp.appendingPathComponent("\(cid3).jsonl")
    let file4 = tmp.appendingPathComponent("\(cid4).jsonl")
    let oldMtime = HaiyinTime.parse("2026-12-14T00:30:00Z")!
    for f in [file1, file2, file3, file4] {
      try Data("{}".utf8).write(to: f)
      try FileManager.default.setAttributes([.modificationDate: oldMtime], ofItemAtPath: f.path)
    }

    let tOld = "2026-12-14T01:00:00Z"
    let tMid = "2026-12-14T03:00:00Z"
    let tNew = "2026-12-14T05:00:00Z"

    let pOnlineA = AgentPresence(
      id: "claude-inbox-a1",
      name: "微信·西瓜虫",
      tool: .claude,
      role: .none,
      account: "main",
      path: chatADir.path,
      pane: ITermPane(window: 1, tab: 1, pane: 1, sessionId: "pane-a1", tty: "/dev/ttys001", path: chatADir.path, name: "微信·西瓜虫"),
      pid: 1234,
      state: .idle,
      sessionFile: file1.path,
      conversationId: cid1
    )
    let pExternal = AgentPresence(
      id: "claude-desk",
      name: "海印大脑",
      tool: .claude,
      role: .brain,
      path: externalDir.path,
      pane: ITermPane(window: 1, tab: 2, pane: 1, sessionId: "pane-ext", tty: "/dev/ttys002", path: externalDir.path, name: "海印大脑"),
      pid: 5678,
      state: .idle,
      sessionFile: file4.path,
      conversationId: cid4
    )

    let mOfflineNewerA = MemberRecord(
      id: "agy-inbox-a2",
      name: "微信·西瓜虫",
      tool: .agy,
      sessionId: "pane-old",
      sessionFile: file2.path,
      conversationId: cid2,
      path: chatADir.path,
      project: "wechatflow",
      role: .none,
      account: "work",
      updatedAt: tNew
    )
    let mOfflineBroken = MemberRecord(
      id: "claude-inbox-broken",
      name: "微信·西瓜虫",
      tool: .claude,
      sessionId: "pane-broken",
      sessionFile: tmp.appendingPathComponent("missing.jsonl").path,
      conversationId: UUID().uuidString.lowercased(),
      path: chatADir.path,
      project: "wechatflow",
      role: .none,
      updatedAt: tNew
    )
    let mOtherChatB = MemberRecord(
      id: "codex-inbox-b1",
      name: "微信·产品群",
      tool: .codex,
      sessionId: "pane-b1",
      sessionFile: file3.path,
      conversationId: cid3,
      path: chatBDir.path,
      project: "wechatflow",
      role: .none,
      account: "dev",
      updatedAt: tMid
    )
    let mSkillMem = MemberRecord(
      id: "claude-inbox-skill",
      name: "微信·西瓜虫",
      tool: .claude,
      sessionId: "pane-skill",
      sessionFile: file4.path,
      conversationId: cid4,
      path: skillDir.path,
      role: .none,
      updatedAt: tOld
    )

    var memA = InboxMemory(source: "wechatflow", chat: "西瓜虫", skill: "", agent: "claude", account: "main")
    memA.session = InboxSession(
      member: mSkillMem.id,
      workspace: skillDir.path,
      pane: "pane-skill",
      conversationId: cid4,
      sessionFile: file4.path,
      usedAt: tOld
    )

    // 给 mOfflineNewerA 更晚的收件日志时间，验证排序以最近活跃时间为准
    let logs = [
      InboxLogEntry(source: "wechatflow", chat: "西瓜虫", receivedAt: "2026-12-14T09:00:00Z", member: mOfflineNewerA.id),
      InboxLogEntry(source: "wechatflow", chat: "西瓜虫", receivedAt: "2026-12-14T06:00:00Z", member: pOnlineA.id),
    ]

    let listing = InboxSessionFinder.list(
      source: "wechatflow",
      chat: "西瓜虫",
      materialDirectory: chatADir.path,
      presences: [pOnlineA, pExternal],
      members: [mOfflineNewerA, mOfflineBroken, mOtherChatB, mSkillMem],
      memories: [memA],
      logEntries: logs,
      wechatflowRoot: wechatRoot.path
    )

    // broken 会话和外部工作区 claude-desk 都被过滤；同聊天 3 条按最近活跃倒排
    XCTAssertEqual(listing.sameChat.map(\.memberId), [mOfflineNewerA.id, pOnlineA.id, mSkillMem.id])
    XCTAssertEqual(listing.defaultCandidate?.memberId, mOfflineNewerA.id)
    XCTAssertEqual(listing.others.map(\.memberId), [mOtherChatB.id])
    XCTAssertEqual(listing.others.first?.chatName, "产品群")

    // 从未处理过的新聊天：sameChat 为空，默认走「开新会话」（defaultCandidate == nil），但仍可展开其他会话
    let freshListing = InboxSessionFinder.list(
      source: "wechatflow",
      chat: "全新群聊",
      materialDirectory: wechatRoot.appendingPathComponent("全新群聊").path,
      presences: [pOnlineA, pExternal],
      members: [mOfflineNewerA, mOtherChatB],
      memories: [],
      logEntries: logs,
      wechatflowRoot: wechatRoot.path
    )
    XCTAssertTrue(freshListing.sameChat.isEmpty)
    XCTAssertNil(freshListing.defaultCandidate)
    XCTAssertEqual(freshListing.others.count, 3)
  }

  // MARK: - 在线投递 / 离线恢复路由判定

  func testRouteOnlineOfflineAndErrors() throws {
    let dir = tmp.appendingPathComponent("ws")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let cid = UUID().uuidString.lowercased()
    let sfile = tmp.appendingPathComponent("\(cid).jsonl")
    try Data("{}".utf8).write(to: sfile)

    let session = InboxSession(
      member: "claude-inbox-1",
      workspace: dir.path,
      pane: "pane-1",
      conversationId: cid,
      sessionFile: sfile.path
    )

    // 1. 在线且分屏/会话匹配 → .say
    let online = AgentPresence(
      id: "claude-inbox-1",
      name: "微信·群",
      tool: .claude,
      path: dir.path,
      pane: ITermPane(window: 1, tab: 1, pane: 1, sessionId: "pane-1", tty: "/dev/ttys001", path: dir.path, name: "微信·群"),
      pid: 1001,
      state: .idle,
      sessionFile: sfile.path,
      conversationId: cid
    )
    XCTAssertEqual(try session.route(agent: "claude", presences: [online]), .say("pane-1"))

    // 2. 在线但会话 ID 变了（用户执行过 /new）→ 拒绝并报错
    var swapped = online
    swapped.conversationId = UUID().uuidString.lowercased()
    XCTAssertThrowsError(try session.route(agent: "claude", presences: [swapped]))

    // 3. 已下线且文件/目录都在 → .resume
    XCTAssertEqual(try session.route(agent: "claude", presences: []), .resume(cid))

    // 4. 已在其他分屏打开同一个 conversationId → 报错避免冲突
    let otherPane = AgentPresence(
      id: "other-member",
      name: "别的分屏",
      tool: .claude,
      path: dir.path,
      pane: ITermPane(window: 1, tab: 2, pane: 1, sessionId: "pane-9", tty: "/dev/ttys009", path: dir.path, name: "别的分屏"),
      pid: 2002,
      state: .idle,
      sessionFile: sfile.path,
      conversationId: cid
    )
    XCTAssertThrowsError(try session.route(agent: "claude", presences: [otherPane]))

    // 5. 会话文件缺失 → 报错
    try FileManager.default.removeItem(at: sfile)
    XCTAssertThrowsError(try session.route(agent: "claude", presences: []))

    // 6. 恢复文件但目录被删 → 报错
    try Data("{}".utf8).write(to: sfile)
    try FileManager.default.removeItem(at: dir)
    XCTAssertThrowsError(try session.route(agent: "claude", presences: []))
  }

  func testResolveTargetFromOtherSessionWithoutMemory() throws {
    let dir = tmp.appendingPathComponent("微信流/设计评审")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let cid = UUID().uuidString.lowercased()
    let sfile = tmp.appendingPathComponent("\(cid).jsonl")
    try Data("{}".utf8).write(to: sfile)

    let record = MemberRecord(
      id: "codex-inbox-design",
      name: "微信·设计评审",
      tool: .codex,
      sessionId: "pane-design",
      sessionFile: sfile.path,
      conversationId: cid,
      path: dir.path,
      project: "wechatflow",
      role: .none,
      account: "dev"
    )
    let target = try InboxSessionTarget.resolve(
      memberId: record.id,
      expectedConversationId: cid,
      source: "wechatflow",
      chat: "临时新群",
      presences: [],
      members: [record],
      memories: []
    )
    XCTAssertEqual(target.memberId, "codex-inbox-design")
    XCTAssertEqual(target.name, "微信·设计评审")
    XCTAssertEqual(target.agent, "codex")
    XCTAssertEqual(target.account, "dev")
    XCTAssertEqual(target.workspace, HaiyinPaths.normalizePath(dir.path))
    XCTAssertEqual(try target.session.route(agent: target.agent, presences: []), .resume(cid))
  }

  // MARK: - 增量投递话术与历史文件比对

  func testIncrementalContinuationPromptWithMeta() throws {
    let dir = tmp.appendingPathComponent("微信流/西瓜虫")
    let att = dir.appendingPathComponent("attachments")
    try FileManager.default.createDirectory(at: att, withIntermediateDirectories: true)
    let md = dir.appendingPathComponent("西瓜虫.md")
    let oldImg = att.appendingPathComponent("旧图.png")
    let newImg = att.appendingPathComponent("新图.png")
    for f in [md, oldImg, newImg] { try Data().write(to: f) }

    let metaFile = tmp.appendingPathComponent("meta.json")
    try Data(
      #"{"chat":"西瓜虫","messageCount":6,"timeRange":{"start":"2026-12-14T14:10:00+08:00","end":"2026-12-14T14:35:00+08:00"}}"#.utf8
    ).write(to: metaFile)

    let opts = try InboxOptions([
      "--source", "wechatflow", "--chat", "西瓜虫", "--meta", metaFile.path,
      "--", md.path, oldImg.path, newImg.path,
    ])
    let manifest = try store.receive(opts, isTemporary: { _ in false })
    let tz = TimeZone(secondsFromGMT: 8 * 3600)!

    let prompt = manifest.continuationPrompt(
      previousFiles: [md.path, oldImg.path],
      targetWorkspace: dir.path,
      timeZone: tz
    )
    XCTAssertTrue(prompt.contains("西瓜虫 有新材料：新增 6 条消息（12月14日 14:10～14:35），在 `西瓜虫.md` 末尾；新增附件：attachments/新图.png。接着前面的处理，不用重读旧内容。"), prompt)
    XCTAssertFalse(prompt.contains("旧图.png"))

    // 跨工作区会话（如技能声明了别的 workspace）应输出绝对路径
    let crossPrompt = manifest.continuationPrompt(
      previousFiles: [md.path, oldImg.path],
      targetWorkspace: tmp.appendingPathComponent("other-ws").path,
      timeZone: tz
    )
    XCTAssertTrue(crossPrompt.contains(HaiyinPaths.normalizePath(md.path)), crossPrompt)
    XCTAssertTrue(crossPrompt.contains(HaiyinPaths.normalizePath(newImg.path)), crossPrompt)
  }

  func testIncrementalContinuationPromptWithoutMetaUsesPreviousLogFiles() throws {
    let dir = tmp.appendingPathComponent("微信流/产品群")
    let att = dir.appendingPathComponent("attachments")
    try FileManager.default.createDirectory(at: att, withIntermediateDirectories: true)
    let md = dir.appendingPathComponent("产品群.md")
    let img1 = att.appendingPathComponent("一.png")
    let img2 = att.appendingPathComponent("二.png")
    for f in [md, img1, img2] { try Data().write(to: f) }

    // 模拟第一笔收件日志
    let m1 = try store.receive(
      InboxOptions(["--source", "wechatflow", "--chat", "产品群", "--", md.path, img1.path]),
      isTemporary: { _ in false }
    )
    let req1 = UUID()
    try store.record(m1, choice: nil, requestID: req1)
    let choice1 = InboxResolver(continuing: nil, workspace: dir.path)
    try store.record(m1, choice: choice1, agent: "claude", account: "main", requestID: req1, member: "claude-inbox-p1", mode: "new")

    // 第二笔收件同时带上了旧附件 img1 和新附件 img2
    let m2 = try store.receive(
      InboxOptions(["--source", "wechatflow", "--chat", "产品群", "--", md.path, img1.path, img2.path]),
      isTemporary: { _ in false }
    )
    let req2 = UUID()
    try store.record(m2, choice: nil, requestID: req2)

    let prev = store.previousFiles(forMember: "claude-inbox-p1", source: "wechatflow", chat: "产品群", excluding: req2)
    XCTAssertEqual(prev, [md.path, img1.path])

    let prompt = m2.continuationPrompt(previousFiles: prev, targetWorkspace: dir.path)
    XCTAssertTrue(prompt.contains("新消息已追加在 `产品群.md` 末尾"), prompt)
    XCTAssertTrue(prompt.contains("新增附件：attachments/二.png"), prompt)
    XCTAssertFalse(prompt.contains("一.png"), prompt)
    XCTAssertTrue(prompt.hasSuffix("接着前面的处理，不用重读旧内容。"), prompt)
  }

  // MARK: - 恢复回执检测（Claude / Codex / agy，走 hooks 事件流）

  func testResumeReceiptForThreeTools() throws {
    let prompt = "西瓜虫 有新材料：新增 2 条消息。接着前面的处理，不用重读旧内容。"
    let hooksDir = tmp.appendingPathComponent("hooks", isDirectory: true).path
    let now = Date()

    // Claude（UserPromptSubmit）
    let claudeFile = tmp.appendingPathComponent("claude.jsonl").path
    let claudeReceipt = DeliveryProbe.ResumeReceipt(file: claudeFile, tool: .claude, hooksDir: hooksDir, now: now)
    XCTAssertFalse(claudeReceipt.received(prompt, now: now))
    let claudeEvent = try JSONSerialization.data(withJSONObject: [
      "hook_event_name": "UserPromptSubmit",
      "session_id": "claude-r1",
      "transcript_path": claudeFile,
      "prompt": prompt
    ])
    _ = HookStore.ingest(tool: .claude, stdinData: claudeEvent, env: [:], now: now, hooksDir: hooksDir)
    XCTAssertTrue(claudeReceipt.received(prompt, now: now))

    // Codex（UserPromptSubmit）
    let codexFile = tmp.appendingPathComponent("codex.jsonl").path
    let codexReceipt = DeliveryProbe.ResumeReceipt(file: codexFile, tool: .codex, hooksDir: hooksDir, now: now)
    XCTAssertFalse(codexReceipt.received(prompt, now: now))
    let codexEvent = try JSONSerialization.data(withJSONObject: [
      "hook_event_name": "UserPromptSubmit",
      "session_id": "codex-r1",
      "transcript_path": codexFile,
      "prompt": prompt
    ])
    _ = HookStore.ingest(tool: .codex, stdinData: codexEvent, env: [:], now: now, hooksDir: hooksDir)
    XCTAssertTrue(codexReceipt.received(prompt, now: now))

    // agy（PreInvocation，兼容 transcript.jsonl 与 transcript_full.jsonl 同目录）
    let agyDir = tmp.appendingPathComponent("brain/agy-r1/.system_generated/logs", isDirectory: true)
    let agyFile = agyDir.appendingPathComponent("transcript.jsonl").path
    let agyFull = agyDir.appendingPathComponent("transcript_full.jsonl").path
    let agyReceipt = DeliveryProbe.ResumeReceipt(file: agyFile, tool: .agy, hooksDir: hooksDir, now: now)
    XCTAssertFalse(agyReceipt.received(prompt, now: now))
    let agyEvent = try JSONSerialization.data(withJSONObject: [
      "hookEventName": "PreInvocation",
      "conversationId": "agy-r1",
      "transcriptPath": agyFull,
      "lastUserInput": prompt
    ])
    _ = HookStore.ingest(tool: .agy, stdinData: agyEvent, env: [:], now: now, hooksDir: hooksDir)
    XCTAssertTrue(agyReceipt.received(prompt, now: now))
  }
}
