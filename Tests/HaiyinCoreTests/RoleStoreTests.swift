import Foundation
import XCTest
@testable import HaiyinCore

/// T147：动态角色核心测试（SQLite `roles` 表、`presets.json` 首次迁移、项目筛选、自定义大脑路由与 `CollabRole` 自由结构体）。
/// 全程使用临时 `HAIYIN_BASE_DIR` / `HAIYIN_DOCS_DIR`，绝不碰真实 `~/.haiyin/haiyin.sqlite`。
final class RoleStoreTests: XCTestCase {
  private var tempDir: URL!
  private var savedEnv: [String: String?] = [:]
  private var baseDir: String { tempDir.path + "/base" }
  private var docsDir: String { tempDir.path + "/docs" }

  override func setUpWithError() throws {
    tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("HaiyinRoleStoreTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

    for key in ["HAIYIN_BASE_DIR", "HAIYIN_DOCS_DIR"] {
      savedEnv[key] = ProcessInfo.processInfo.environment[key]
    }
    setenv("HAIYIN_BASE_DIR", baseDir, 1)
    setenv("HAIYIN_DOCS_DIR", docsDir, 1)

    HaiyinDatabase.resetConnections()
    RoleStore.resetCache()

    try XCTSkipUnless(HaiyinPaths.base.hasPrefix(tempDir.standardizedFileURL.path), "必须隔离 HAIYIN_BASE_DIR")
    try XCTSkipUnless(HaiyinPaths.documentsDir.hasPrefix(tempDir.standardizedFileURL.path), "必须隔离 HAIYIN_DOCS_DIR")
  }

  override func tearDownWithError() throws {
    HaiyinDatabase.resetConnections()
    RoleStore.resetCache()
    for (key, value) in savedEnv {
      if let value { setenv(key, value, 1) } else { unsetenv(key) }
    }
    if let tempDir {
      try? FileManager.default.removeItem(at: tempDir)
    }
  }

  // MARK: - 1. 建表、Schema 版本与 CRUD

  func testDatabaseSchemaAndRoleCRUD() throws {
    let db = try HaiyinDatabase.shared()
    XCTAssertEqual(db.schemaVersionValue(), "6")

    // 首次读取自动写入内置 brain / worker
    let initial = RoleStore.list(db: db)
    XCTAssertEqual(initial.map(\.id), ["brain", "worker"])
    XCTAssertTrue(initial[0].isBrain)
    XCTAssertTrue(initial[0].isBuiltin)
    XCTAssertEqual(initial[0].color, "rose")
    XCTAssertEqual(initial[0].ruleFiles, ["BRAIN.md"])
    XCTAssertFalse(initial[1].isBrain)
    XCTAssertTrue(initial[1].isBuiltin)
    XCTAssertEqual(initial[1].color, "cyan")
    XCTAssertEqual(initial[1].ruleFiles, ["WORKER.md"])

    // 新增自定义角色
    let created = try RoleStore.upsert(RoleRecord(
      id: "Designer",
      name: "空间设计",
      summary: "负责佛堂与空间动线设计",
      project: "zaiyinwen-zhen",
      color: "purple",
      isBrain: false,
      ruleFiles: ["DESIGN.md", "关于我.md"],
      prompt: "以简洁庄严为第一原则。",
      tools: ["claude", "agy"],
      codexYolo: false,
      sortOrder: 10
    ), db: db)
    XCTAssertEqual(created.id, "designer")
    XCTAssertEqual(RoleStore.get(id: "DESIGNER", db: db)?.name, "空间设计")
    XCTAssertEqual(RoleStore.displayLabel(for: CollabRole("designer"), db: db), "空间设计")

    // 编辑内置角色允许，但禁止删除内置角色
    var editedBrain = try XCTUnwrap(RoleStore.get(id: "brain", db: db))
    editedBrain.name = "海印总控"
    _ = try RoleStore.upsert(editedBrain, db: db)
    XCTAssertEqual(RoleStore.get(id: "brain", db: db)?.name, "海印总控")
    XCTAssertEqual(RoleStore.get(id: "brain", db: db)?.isBuiltin, true)
    XCTAssertThrowsError(try RoleStore.delete(id: "brain", db: db))
    XCTAssertThrowsError(try RoleStore.delete(id: "worker", db: db))

    // 删除自定义角色成功
    try RoleStore.delete(id: "designer", db: db)
    XCTAssertNil(RoleStore.get(id: "designer", db: db))
    XCTAssertThrowsError(try RoleStore.delete(id: "designer", db: db))

    // 非法 ID 拒绝写入
    XCTAssertThrowsError(try RoleStore.upsert(RoleRecord(id: "bad role!", name: "非法"), db: db))
    XCTAssertThrowsError(try RoleStore.upsert(RoleRecord(id: "none", name: "空身份"), db: db))
  }

  // MARK: - 2. 首次从 presets.json 迁移（保留原文件）

  func testInitialMigrationFromLegacyPresetsJson() throws {
    let presetsPath = HaiyinPaths.presetsFile
    try HaiyinPaths.ensureDir(HaiyinPaths.configDir)
    let legacyJSON = """
    {
      "presets": [
        {
          "id": "default-brain",
          "name": "主控大脑",
          "summary": "定制大脑简介",
          "enabled": true,
          "role": "brain",
          "prompt": "优先检查队列。",
          "ruleFiles": ["BRAIN.md", "关于我.md"],
          "tools": ["claude", "agy"],
          "codexYolo": false,
          "isDefaultForRole": true
        },
        {
          "id": "default-worker",
          "name": "一线工人",
          "summary": "定制工人简介",
          "enabled": true,
          "role": "worker",
          "prompt": "只改范围内文件。",
          "ruleFiles": ["WORKER.md"],
          "tools": ["claude", "codex"],
          "codexYolo": true,
          "isDefaultForRole": true
        },
        {
          "id": "default-qa",
          "name": "验收员",
          "summary": "独立验收",
          "enabled": true,
          "role": "qa",
          "prompt": "",
          "ruleFiles": ["QA.md"],
          "tools": ["claude"],
          "codexYolo": false,
          "isDefaultForRole": true
        },
        {
          "id": "preset-deployment",
          "name": "发版投产",
          "summary": "签名公证出包",
          "enabled": true,
          "role": "worker",
          "prompt": "严格按发版单操作。",
          "ruleFiles": ["DEPLOY.md"],
          "tools": ["claude", "agy"],
          "codexYolo": false,
          "isDefaultForRole": false
        }
      ]
    }
    """
    let rawData = Data(legacyJSON.utf8)
    try rawData.write(to: URL(fileURLWithPath: presetsPath))

    let roles = RoleStore.list()
    XCTAssertEqual(roles.map(\.id), ["brain", "worker", "qa", "preset-deployment"])

    let brain = try XCTUnwrap(RoleStore.get(id: "brain"))
    XCTAssertEqual(brain.name, "主控大脑")
    XCTAssertEqual(brain.summary, "定制大脑简介")
    XCTAssertEqual(brain.prompt, "优先检查队列。")
    XCTAssertEqual(brain.ruleFiles, ["BRAIN.md", "关于我.md"])
    XCTAssertEqual(brain.tools, ["claude", "agy"])
    XCTAssertTrue(brain.isBrain)
    XCTAssertTrue(brain.isBuiltin)

    let worker = try XCTUnwrap(RoleStore.get(id: "worker"))
    XCTAssertEqual(worker.name, "一线工人")
    XCTAssertEqual(worker.prompt, "只改范围内文件。")
    XCTAssertTrue(worker.codexYolo)
    XCTAssertTrue(worker.isBuiltin)

    let deployer = try XCTUnwrap(RoleStore.get(id: "preset-deployment"))
    XCTAssertEqual(deployer.name, "发版投产")
    XCTAssertEqual(deployer.summary, "签名公证出包")
    XCTAssertEqual(deployer.prompt, "严格按发版单操作。")
    XCTAssertEqual(deployer.ruleFiles, ["DEPLOY.md"])
    XCTAssertEqual(deployer.tools, ["claude", "agy"])
    XCTAssertFalse(deployer.codexYolo)
    XCTAssertFalse(deployer.isBuiltin)

    // 原 presets.json 完好保留，不删除不改写
    XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: presetsPath)), rawData)

    // 开场白拼接检查
    let opening = RoleStore.defaultOpeningPrompt(for: CollabRole("preset-deployment"))
    XCTAssertTrue(opening.contains("DEPLOY.md"))
    XCTAssertTrue(opening.contains("严格按发版单操作。"))
  }

  // MARK: - 3. 按项目筛选（项目专属置前 + 全局）

  func testListFilteredByProjectPutsProjectRolesFirst() throws {
    _ = try RoleStore.upsert(RoleRecord(id: "zhen-brain", name: "震寺大脑", project: "zaiyinwen-zhen", color: "rose", isBrain: true, sortOrder: 2))
    _ = try RoleStore.upsert(RoleRecord(id: "designer", name: "空间设计", project: "zaiyinwen-zhen", color: "purple", isBrain: false, sortOrder: 3))
    _ = try RoleStore.upsert(RoleRecord(id: "haiyin-deploy", name: "海印投产", project: "haiyin", color: "emerald", isBrain: false, sortOrder: 4))

    let zhenList = RoleStore.list(project: "zaiyinwen-zhen")
    XCTAssertEqual(zhenList.map(\.id), ["zhen-brain", "designer", "brain", "worker"])

    let zhenOnly = RoleStore.list(project: "zaiyinwen-zhen", includeGlobal: false)
    XCTAssertEqual(zhenOnly.map(\.id), ["zhen-brain", "designer"])

    let all = RoleStore.list()
    XCTAssertEqual(all.count, 5)
  }

  // MARK: - 4. CollabRole 自由结构体编解码与数据库持久化

  func testCollabRoleNormalizationCodableAndMemberDBPersistence() throws {
    XCTAssertEqual(CollabRole("  Zhen-Brain \n").rawValue, "zhen-brain")
    XCTAssertEqual(CollabRole("   "), CollabRole.none)
    XCTAssertEqual(CollabRole(rawValue: ""), CollabRole.none)
    XCTAssertEqual(CollabRole(rawValue: "QA"), .qa)

    struct Wrapper: Codable, Equatable {
      var role: CollabRole
    }
    let encoded = try JSONEncoder().encode(Wrapper(role: CollabRole("3D_Dev")))
    let decoded = try JSONDecoder().decode(Wrapper.self, from: encoded)
    XCTAssertEqual(decoded.role.rawValue, "3d_dev")

    let missingDecoded = try JSONDecoder().decode(Wrapper.self, from: Data("{}".utf8))
    XCTAssertEqual(missingDecoded.role, .none)

    let nullDecoded = try JSONDecoder().decode(Wrapper.self, from: Data(#"{"role":null}"#.utf8))
    XCTAssertEqual(nullDecoded.role, .none)

    // 写入 SQLite members 表再读回，保留自定义角色 ID
    let member = MemberRecord(
      id: "agy-zhen-1",
      name: "震寺总控",
      tool: .agy,
      path: "/tmp/zaiyinwen-zhen",
      project: "zaiyinwen-zhen",
      role: CollabRole("zhen-brain")
    )
    try MemberStore.save([member])
    let loaded = MemberStore.load()
    XCTAssertEqual(loaded.count, 1)
    XCTAssertEqual(loaded[0].role, CollabRole("zhen-brain"))
  }

  // MARK: - 5. 自定义 isBrain 角色与任意 role:<id> MQ 路由

  func testCustomBrainRoleRoutingInMQAndCoordinator() throws {
    let customBrain = try RoleStore.upsert(RoleRecord(
      id: "zhen-brain",
      name: "震寺大脑",
      project: "zaiyinwen-zhen",
      color: "rose",
      isBrain: true,
      ruleFiles: ["BRAIN.md"]
    ))
    _ = try RoleStore.upsert(RoleRecord(
      id: "designer",
      name: "空间设计",
      project: "zaiyinwen-zhen",
      color: "purple",
      isBrain: false
    ))

    let zhenBrainRole = CollabRole("zhen-brain")
    let designerRole = CollabRole("designer")
    XCTAssertTrue(RoleStore.isBrain(zhenBrainRole))
    XCTAssertTrue(zhenBrainRole.isBrain)
    XCTAssertTrue(zhenBrainRole.isBrain(in: [customBrain]))
    XCTAssertFalse(RoleStore.isBrain(designerRole))
    XCTAssertFalse(designerRole.isBrain)

    let brainMember = MemberRecord(
      id: "agy-zhen-1",
      name: "震寺大脑",
      tool: .agy,
      sessionId: "pane-zb",
      path: "/tmp/zaiyinwen-zhen",
      project: "zaiyinwen-zhen",
      role: zhenBrainRole
    )
    let designerMember = MemberRecord(
      id: "claude-design-1",
      name: "空间设计员",
      tool: .claude,
      sessionId: "pane-ds",
      path: "/tmp/zaiyinwen-zhen",
      project: "zaiyinwen-zhen",
      role: designerRole
    )
    try MemberStore.save([brainMember, designerMember])

    // 1. MQHookBridge：自定义大脑不视为派活工人，设计师视为派活工人
    XCTAssertFalse(MQHookBridge.isDispatched(brainMember))
    XCTAssertTrue(MQHookBridge.isDispatched(designerMember))

    // 2. HaiyinCoordinator.inboxTargets：自定义大脑挂 role:brain 或 role:zhen-brain 均命中收件箱
    let brainPresence = AgentPresence(
      id: brainMember.id,
      name: brainMember.name,
      tool: brainMember.tool,
      role: brainMember.role,
      project: brainMember.project,
      path: brainMember.path,
      state: .idle
    )
    XCTAssertEqual(
      HaiyinCoordinator.inboxTargets([brainPresence], typeToBrain: false, watched: { ["role:brain"] }),
      ["震寺大脑"]
    )
    XCTAssertEqual(
      HaiyinCoordinator.inboxTargets([brainPresence], typeToBrain: false, watched: { ["role:zhen-brain"] }),
      ["震寺大脑"]
    )

    // 3. ChatStore 群聊 @自定义大脑 / @设计师 同步入 MQ，分别带 role:brain + role:zhen-brain 与 role:designer
    let mq = MQStore(baseDir: baseDir + "/mq")
    let (msg1, _) = try ChatStore.appendMessage(
      room: "ai",
      kind: .group,
      from: "claude-design-1",
      to: ["震寺大脑"],
      body: "汇报空间方案",
      delivered: true,
      project: "zaiyinwen-zhen",
      mentions: ["震寺大脑"]
    )
    XCTAssertEqual(msg1.seq, 1)

    let (msg2, _) = try ChatStore.appendMessage(
      room: "ai",
      kind: .group,
      from: "agy-zhen-1",
      to: ["空间设计员"],
      body: "请修改二层动线",
      delivered: true,
      project: "zaiyinwen-zhen",
      mentions: ["空间设计员"]
    )
    XCTAssertEqual(msg2.seq, 2)

    let brainEvents = try mq.claim(
      topic: MQStore.defaultTopic,
      consumerId: "brain-consumer",
      matchTargets: ["role:brain"]
    )
    XCTAssertEqual(brainEvents.count, 1)
    XCTAssertTrue(brainEvents[0].to.contains("role:brain"))
    XCTAssertTrue(brainEvents[0].to.contains("role:zhen-brain"))
    XCTAssertTrue(brainEvents[0].to.contains("brain:zaiyinwen-zhen"))

    let designerEvents = try mq.claim(
      topic: MQStore.defaultTopic,
      consumerId: "designer-consumer",
      matchTargets: ["role:designer"]
    )
    XCTAssertEqual(designerEvents.count, 1)
    XCTAssertTrue(designerEvents[0].to.contains("role:designer"))

    // 4. ack 后通过 role:brain 与 role:designer 自动同步群聊已读回执
    _ = try mq.ack(
      topic: MQStore.defaultTopic,
      consumerId: "brain-consumer",
      seqs: [brainEvents[0].seq],
      matchTargets: ["role:brain"]
    )
    _ = try mq.ack(
      topic: MQStore.defaultTopic,
      consumerId: "designer-consumer",
      seqs: [designerEvents[0].seq],
      matchTargets: ["role:designer"]
    )
    let receipts = ChatStore.readReceipts(room: "ai")
    XCTAssertTrue(receipts[1]?.contains("agy-zhen-1") == true)
    XCTAssertTrue(receipts[2]?.contains("claude-design-1") == true)
  }
}
