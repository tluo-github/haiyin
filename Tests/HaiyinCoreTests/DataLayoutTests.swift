import Foundation
import XCTest
@testable import HaiyinCore

/// 数据目录布局测试：群归属判断、建群落点、dm-archive 只读归档、聊天记录历史旧路径映射、书签按 inode 续读、技能登记表。
/// 全部在临时目录里做，绝不碰真实目录。
final class DataLayoutTests: XCTestCase {
  private var tempDir: URL!
  private var saved: [String: String?] = [:]
  private var base: String { tempDir.path + "/base" }
  private var docs: String { tempDir.path + "/docs" }

  override func setUpWithError() throws {
    tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("HaiyinCoreLayoutTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    for key in ["HAIYIN_BASE_DIR", "HAIYIN_DOCS_DIR"] { saved[key] = ProcessInfo.processInfo.environment[key] }
    setenv("HAIYIN_BASE_DIR", base, 1)
    setenv("HAIYIN_DOCS_DIR", docs, 1)
    try XCTSkipUnless(HaiyinPaths.base.hasPrefix(tempDir.standardizedFileURL.path), "必须在临时目录里测")
    try XCTSkipUnless(HaiyinPaths.documentsDir.hasPrefix(tempDir.standardizedFileURL.path), "文稿目录也必须在临时目录")
    try HaiyinPaths.ensureDir(base)
    try Data(#"{"workspaces":[{"name":"haiyin"},{"name":"quotlet"}]}"#.utf8)
      .write(to: URL(fileURLWithPath: base + "/config.json"))
  }

  override func tearDownWithError() throws {
    HaiyinDatabase.resetConnections()
    for (key, value) in saved {
      if let value { setenv(key, value, 1) } else { unsetenv(key) }
    }
    if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
  }

  // MARK: - 群归属与落点

  func testGroupHomeRules() {
    let known: Set<String> = ["haiyin", "quotlet"]
    XCTAssertEqual(ChatStore.groupHome(room: "haiyin", project: nil, knownProjects: known), docs + "/projects/haiyin/chats",
                   "群名就是项目名 → projects/<项目>/chats")
    XCTAssertEqual(ChatStore.groupHome(room: "随便", project: "新项目", knownProjects: known), docs + "/projects/新项目/chats",
                   "meta 标着项目 → projects/<项目>/chats")
    XCTAssertEqual(ChatStore.groupHome(room: "通用化讨论", project: nil, knownProjects: known), docs + "/groups/通用化讨论",
                   "其余 → 跨项目群")
    XCTAssertEqual(ChatStore.groupHome(room: "其他", project: "其他", knownProjects: known), docs + "/groups/其他",
                   "「其他」不是真项目，放 groups/")
    XCTAssertEqual(ChatStore.groupHome(room: "dm", project: "dm", knownProjects: ["dm"]), docs + "/groups/dm",
                   "项目名撞上固定目录 → groups/")
    XCTAssertEqual(HaiyinPaths.crossGroupDir(".."), docs + "/groups/_..", "点开头的群名不会跑出 groups/")
  }

  func testCreateRoomLandsInNewLayoutAndBlocksNewDM() throws {
    // 旧私聊归档 projects/<项目>/chats/dm-archive/：T156 起只在首次迁移进 haiyin.sqlite 时读入，必须在第一次碰 ChatStore 前写好
    let archive = HaiyinPaths.projectDMArchiveDir("新项目")
    let oldMeta = ChatMeta(room: "新项目-a-b", kind: .dm, topic: "a ↔ b", creator: "a", members: ["a", "b"], workspace: "新项目")
    try HaiyinPaths.atomicWrite(JSONEncoder().encode(oldMeta), to: archive + "/新项目-a-b/meta.json")
    let oldMsg = ChatMessage(seq: 1, ts: "2026-12-10T10:00:00+08:00", from: "a", to: ["b"], text: "归档旧私聊", delivered: true)
    try HaiyinPaths.appendLine(String(decoding: JSONEncoder().encode(oldMsg), as: UTF8.self), to: archive + "/新项目-a-b.jsonl")

    // 项目群：没登记进 members / config 的项目也按提示进 projects/<项目>/chats/
    let project = try ChatStore.ensureProjectRoom(project: "新项目")
    XCTAssertEqual(project.project, "新项目")
    XCTAssertTrue(FileManager.default.fileExists(atPath: docs + "/projects/新项目/chats/meta.json"))
    let msg = try ChatStore.appendMessage(room: "新项目", kind: .group, from: "a", to: [], body: "第一行\n第二行", delivered: true)
    XCTAssertTrue(FileManager.default.fileExists(atPath: docs + "/projects/新项目/chats/chat.jsonl"))
    XCTAssertEqual(msg.message.file, "projects/新项目/chats/1.md", "长文路径相对文稿目录")
    XCTAssertEqual(ChatStore.fullText(of: msg.message), "第一行\n第二行")

    // 跨项目群 → groups/<群名>/
    _ = try ChatStore.createRoom(room: "通用 讨论's", kind: .group, topic: "t", creator: "a", members: ["b"])
    _ = try ChatStore.appendMessage(room: "通用 讨论's", kind: .group, from: "a", to: ["b"], body: "你好", delivered: true)
    XCTAssertTrue(FileManager.default.fileExists(atPath: docs + "/groups/通用 讨论's/chat.jsonl"))

    // 禁止新建点对点私聊或继续往旧私聊追加消息
    XCTAssertThrowsError(try ChatStore.createRoom(room: "私聊", kind: .dm, topic: "a ↔ b", creator: "a", members: ["b"]))
    XCTAssertThrowsError(try ChatStore.appendMessage(room: "私聊", kind: .dm, from: "a", to: ["b"], body: "悄悄话", delivered: true))

    // 旧私聊归档只读加载并并入项目时间线（归档在首次迁移进 SQLite 前已写好）
    let rooms = ChatStore.listAllRooms().map(\.meta.room).sorted()
    XCTAssertEqual(rooms, ["新项目", "新项目-a-b", "通用 讨论's"].sorted())
    XCTAssertEqual(Set(ChatStore.roomLogFiles().map(\.room)), ["新项目", "通用 讨论's"], "只读归档私聊不进活跃收件箱监听")
    let projThread = try XCTUnwrap(ChatStore.projectThread(project: "新项目"))
    XCTAssertEqual(projThread.legacyRooms.map(\.room), ["新项目-a-b"])
    XCTAssertEqual(ChatStore.timeline(of: projThread).map { ChatStore.fullText(of: $0.message) }, ["归档旧私聊", "第一行\n第二行"])

    // 删群：整个群文件夹挪进 .trash/，路径相对文稿目录
    let thread = try XCTUnwrap(ChatStore.findThread("通用 讨论's"))
    let trashed = try ChatStore.trashThread(thread)
    XCTAssertEqual(trashed.moved, ["groups/通用 讨论's"])
    XCTAssertTrue(trashed.trashDir.hasPrefix(docs + "/.trash/"))
    XCTAssertFalse(FileManager.default.fileExists(atPath: docs + "/groups/通用 讨论's"))
  }

  func testBodyFilePathKnowsOldAndNewWriting() throws {
    let former = ["agent", "desk"].joined(separator: "-")
    // 当前写法：相对文稿目录 projects/<项目>/chats/N.md
    try write("新", to: docs + "/projects/haiyin/chats/7.md")
    XCTAssertEqual(ChatStore.bodyFilePath("projects/haiyin/chats/7.md"), docs + "/projects/haiyin/chats/7.md")
    // 改名前项目名写法：projects/<旧名>/chats/N.md → projects/haiyin/chats/N.md
    XCTAssertEqual(ChatStore.bodyFilePath("projects/\(former)/chats/7.md"), docs + "/projects/haiyin/chats/7.md")
    // 目录整理前写法：<旧名>/chats/N.md 与 chats/<旧名>/N.md → projects/haiyin/chats/N.md
    XCTAssertEqual(ChatStore.bodyFilePath("\(former)/chats/7.md"), docs + "/projects/haiyin/chats/7.md")
    XCTAssertEqual(ChatStore.bodyFilePath("chats/\(former)/7.md"), docs + "/projects/haiyin/chats/7.md")
    try write("跨", to: docs + "/groups/通用化讨论/2.md")
    XCTAssertEqual(ChatStore.bodyFilePath("chats/通用化讨论/2.md"), docs + "/groups/通用化讨论/2.md")
    try write("私", to: docs + "/projects/haiyin/chats/dm-archive/房间/3.md")
    XCTAssertEqual(ChatStore.bodyFilePath("dm/房间/3.md"), docs + "/projects/haiyin/chats/dm-archive/房间/3.md")
    XCTAssertEqual(ChatStore.bodyFilePath("chats/dm/房间/3.md"), docs + "/projects/haiyin/chats/dm-archive/房间/3.md")
    // 绝对路径不存在时原样返回
    XCTAssertEqual(ChatStore.bodyFilePath("/x/y.md"), "/x/y.md")
  }

  // MARK: - 书签按 device + inode 续读（保留的通用健壮性）

  func testInboxBookmarkResumesByDeviceAndInodeAfterRename() throws {
    _ = try ChatStore.ensureProjectRoom(project: "haiyin")
    _ = try ChatStore.appendMessage(room: "haiyin", kind: .group, from: "a", to: ["brain"], body: "历史消息", delivered: true)
    let groupLog = docs + "/projects/haiyin/chats/chat.jsonl"
    var info = stat()
    XCTAssertEqual(stat(groupLog, &info), 0)

    // 模拟文件换了路径（书签仍记着旧路径，但 device + inode + birthtime 一致）
    let cursor = ChatInbox.cursorPath(key: "brain")
    let bookmark: [String: Any] = [
      docs + "/改过名.jsonl": [
        "device": Int(info.st_dev),
        "inode": Int(info.st_ino),
        "createdAt": Double(info.st_birthtimespec.tv_sec) + Double(info.st_birthtimespec.tv_nsec) / 1e9,
        "offset": Int(info.st_size),
      ]
    ]
    try HaiyinPaths.atomicWrite(JSONSerialization.data(withJSONObject: bookmark), to: cursor)

    _ = try ChatStore.appendMessage(room: "haiyin", kind: .group, from: "a", to: ["brain"], body: "新消息", delivered: true)
    let inbox = try ChatInbox(memberID: "brain", memberNames: [])
    var seen: [String] = []
    try inbox.poll { seen.append($0.message.text) }
    try inbox.poll { seen.append($0.message.text) }
    XCTAssertEqual(seen, ["新消息"], "文件改名后仍按 device+inode 续读，不重报历史消息")
  }

  // MARK: - 聊天记录里写死的旧路径映射

  func testHistoryPathsResolveMapsLegacyPathsToNewLocation() throws {
    let former = ["agent", "desk"].joined(separator: "-")
    // 仅在新位置放文件，验证聊天记录里可能出现的各类旧路径都能映射到新位置
    try write("w", to: docs + "/config/rules/WORKER.md")
    try write("me", to: docs + "/config/rules/关于我.md")
    try write("sk", to: docs + "/config/cards/通用/10.json")
    try write("reg", to: docs + "/config/skills.json")
    try write("pr", to: docs + "/config/presets.json")
    try write("s1", to: docs + "/projects/haiyin/shots/T78/a.png")
    try write("s2", to: docs + "/projects/haiyin/shots/T27/b.png")
    try write("s3", to: docs + "/projects/quotlet/shots/T5/c.png")
    try write("s4", to: docs + "/projects/misc/shots/m.png")
    try write("dm", to: docs + "/projects/haiyin/chats/dm-archive/room-a-b/1.md")

    let resolve: (String) -> String = { p in
      HistoryPaths.resolve(p, baseDir: self.base, documentsDir: self.docs)
    }

    XCTAssertEqual(resolve(base + "/WORKER.md"), docs + "/config/rules/WORKER.md")
    XCTAssertEqual(resolve(base + "/rules/关于我.md"), docs + "/config/rules/关于我.md")
    XCTAssertEqual(resolve(base + "/skills/通用/10.json"), docs + "/config/cards/通用/10.json")
    XCTAssertEqual(resolve(base + "/skill-links.json"), docs + "/config/skills.json")
    XCTAssertEqual(resolve(base + "/presets.json"), docs + "/config/presets.json")
    XCTAssertEqual(resolve(docs + "/projects/\(former)/shots/T78/a.png"), docs + "/projects/haiyin/shots/T78/a.png")
    XCTAssertEqual(resolve(docs + "/\(former)/shots/T78/a.png"), docs + "/projects/haiyin/shots/T78/a.png")
    XCTAssertEqual(resolve(docs + "/shots/\(former)/T78/a.png"), docs + "/projects/haiyin/shots/T78/a.png")
    XCTAssertEqual(resolve(docs + "/shots/T27/b.png"), docs + "/projects/haiyin/shots/T27/b.png")
    XCTAssertEqual(resolve(docs + "/shots/quotlet/T5/c.png"), docs + "/projects/quotlet/shots/T5/c.png")
    XCTAssertEqual(resolve(docs + "/shots/misc/m.png"), docs + "/projects/misc/shots/m.png")
    XCTAssertEqual(resolve(docs + "/dm/room-a-b/1.md"), docs + "/projects/haiyin/chats/dm-archive/room-a-b/1.md")

    // 原路径真实存在时，原样返回原路径
    try write("real-old", to: base + "/BRAIN.md")
    XCTAssertEqual(resolve(base + "/BRAIN.md"), base + "/BRAIN.md")

    // 两边都不存在时，原样返回
    let missing = docs + "/no-such-project/shots/missing.png"
    XCTAssertEqual(resolve(missing), missing)
  }

  func testSkillRegistryTildeStorageAndMissingProjectShowsNotFound() throws {
    let fakeHome = tempDir.path + "/fake-home"
    let skillDir = fakeHome + "/Code/my-skill"
    try write("---\nname: my-skill\n---\n", to: skillDir + "/SKILL.md")
    let env = [SkillLinks.homeOverrideEnvKey: fakeHome]

    let linked = try SkillLinks.link(sourcePath: skillDir, env: env)
    XCTAssertEqual(linked.status, .ok)
    // 落盘到隔离 SQLite skills 表且路径以 ~/ 开头，不再写入旧 config/skills.json
    let dbPath = SkillLinks.databasePath(env: env)
    XCTAssertEqual(dbPath, URL(fileURLWithPath: fakeHome).standardizedFileURL.path + "/.haiyin/haiyin.sqlite")
    XCTAssertFalse(FileManager.default.fileExists(atPath: SkillLinks.registryFilePath(env: env)))
    let db = try HaiyinDatabase.open(path: dbPath)
    let stored = db.loadSkills()
    XCTAssertEqual(stored.count, 1)
    XCTAssertEqual(stored[0].name, "my-skill")
    XCTAssertEqual(stored[0].sourcePath, "~/Code/my-skill", "应存成 ~/ 开头路径：\(stored[0].sourcePath)")

    // 读回时自动展开为完整路径
    let listed = SkillLinks.list(env: env)
    XCTAssertEqual(listed.count, 1)
    XCTAssertEqual(listed[0].sourcePath, URL(fileURLWithPath: skillDir).standardizedFileURL.path)

    // 模拟新 Mac 上该项目不存在：显示「未找到」、不报错、不删登记
    try FileManager.default.removeItem(atPath: skillDir)
    let missingList = SkillLinks.list(env: env)
    XCTAssertEqual(missingList.count, 1, "不删登记")
    XCTAssertEqual(missingList[0].status, .broken)
    XCTAssertEqual(missingList[0].status.label, "未找到")
    XCTAssertEqual(db.loadSkills().map(\.name), ["my-skill"], "SQLite 登记表原样保留")
  }

  private func write(_ text: String, to path: String) throws {
    try HaiyinPaths.atomicWrite(Data(text.utf8), to: path)
  }

  private func read(_ path: String) throws -> String {
    try String(contentsOfFile: path, encoding: .utf8)
  }
}
