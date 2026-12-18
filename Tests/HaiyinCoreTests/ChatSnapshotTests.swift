import Foundation
import XCTest
@testable import HaiyinCore

/// T26：群聊页一次读盘的快照，结果必须和「先列群、再逐群读时间线」完全一样
final class ChatSnapshotTests: XCTestCase {
  private var tempDir: URL!
  private var oldBase: String?

  override func setUpWithError() throws {
    tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("HaiyinCoreChatTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    oldBase = ProcessInfo.processInfo.environment["HAIYIN_BASE_DIR"]
    setenv("HAIYIN_BASE_DIR", tempDir.path, 1)
  }

  override func tearDownWithError() throws {
    if let oldBase { setenv("HAIYIN_BASE_DIR", oldBase, 1) } else { unsetenv("HAIYIN_BASE_DIR") }
    if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
  }

  func testSnapshotMatchesListThreadsAndTimeline() throws {
    XCTAssertTrue(HaiyinPaths.base.hasPrefix(tempDir.path), "必须在临时目录里测，不碰真实 ~/.haiyin")
    // 旧私聊归档需在首次读取前存在，覆盖一次性自动迁移。
    let archive = HaiyinPaths.projectDMArchiveDir("proj")
    let meta = ChatMeta(
      room: "旧私聊", kind: .dm, topic: "a ↔ b", creator: "a", members: ["a", "b"], workspace: "proj"
    )
    try HaiyinPaths.atomicWrite(JSONEncoder().encode(meta), to: archive + "/旧私聊/meta.json")
    let dmMsg = ChatMessage(seq: 1, ts: HaiyinTime.nowISO(), from: "a", to: ["b"], text: "旧话", delivered: true)
    try HaiyinPaths.appendLine(String(decoding: JSONEncoder().encode(dmMsg), as: UTF8.self), to: archive + "/旧私聊.jsonl")
    // 旧磁盘群与长文正文应在首次访问时一并迁入 SQLite。
    let legacyDir = HaiyinPaths.crossGroupDir("磁盘旧群")
    let legacyMeta = ChatMeta(room: "磁盘旧群", kind: .group, topic: "旧格式", creator: "a", members: ["a"])
    try HaiyinPaths.atomicWrite(JSONEncoder().encode(legacyMeta), to: legacyDir + "/meta.json")
    let legacyBody = String(repeating: "旧群长文\n", count: 50)
    try HaiyinPaths.atomicWrite(Data(legacyBody.utf8), to: legacyDir + "/1.md")
    let legacyMessage = ChatMessage(seq: 1, from: "a", text: "旧群长文…", file: "groups/磁盘旧群/1.md")
    try HaiyinPaths.appendLine(String(decoding: JSONEncoder().encode(legacyMessage), as: UTF8.self), to: legacyDir + "/chat.jsonl")
    // 跨项目群：一条短消息 + 一条落盘长文
    _ = try ChatStore.createRoom(room: "测试群", kind: .group, topic: "话题", creator: "user", members: ["a", "b"])
    _ = try ChatStore.appendMessage(room: "测试群", kind: .group, from: "a", to: ["b"], body: "你好", delivered: true)
    let long = String(repeating: "长文第一行\n", count: 40)
    let appended = try ChatStore.appendMessage(room: "测试群", kind: .group, from: "b", to: [], body: long, delivered: true)
    XCTAssertNotNil(appended.message.file, "超长或多行正文应落盘到 .md")
    let snap = ChatStore.loadSnapshot(members: [])
    let expectedThreads = ChatStore.listThreads(members: [])
    XCTAssertEqual(snap.threads, expectedThreads)
    XCTAssertEqual(snap.threads.count, 3)
    for t in expectedThreads {
      XCTAssertEqual(snap.timelines[t.id], ChatStore.timeline(of: t), "群 \(t.id) 的时间线应一致")
    }
    let group = try XCTUnwrap(snap.threads.first { $0.id == "group|测试群" })
    XCTAssertEqual(snap.timelines[group.id]?.count, group.messageCount)
    XCTAssertEqual(ChatStore.timeline(of: group, limit: 1).count, 1, "limit 参数保持原样")
    XCTAssertEqual(ChatStore.fullText(of: legacyMessage), legacyBody)
  }
}
