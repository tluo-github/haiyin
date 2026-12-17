import XCTest
@testable import HaiyinCore

/// T59：收件面板「用哪个 AI」的默认选中、旧参数兼容、记忆与收件记录新字段
final class InboxAgentChoiceTests: XCTestCase {
  private let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  private var store: InboxStore { InboxStore(base: tmp.path, documents: tmp.path) }

  override func setUpWithError() throws {
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws { try FileManager.default.removeItem(at: tmp) }

  private func option(_ agent: String, _ account: String?, five: Double? = nil, week: Double? = nil,
                      failed: Bool = false) -> InboxAgentOption {
    InboxAgentOption(agent: agent, account: account, usedPercents: [five, week].compactMap { $0 },
                     weekUsed: week, failed: failed)
  }

  /// agy 三个号，一个本周 100%，一个 97%，一个 0%；claude 用了 29%
  private var options: [InboxAgentOption] {
    [option("claude", "default", five: 14, week: 29),
     option("agy", "alice", five: 0, week: 100),
     option("agy", "bob", five: 0, week: 97),
     option("agy", "carol", five: 0, week: 0),
     option("codex", "default", five: 20, week: 49)]
  }

  private func memory(_ agent: String?, _ account: String?) -> InboxMemory {
    InboxMemory(source: "wechatflow", chat: "西瓜虫", skill: "", agent: agent, account: account)
  }

  func testExhaustedThresholdAndErrors() {
    XCTAssertTrue(option("agy", "a", five: 95, week: 10).exhausted)
    XCTAssertFalse(option("agy", "a", five: 94.9, week: 10).exhausted)
    XCTAssertFalse(option("agy", "a", failed: true).exhausted, "报错没数据只算额度未知，不算用尽")
    XCTAssertNil(option("agy", "a", failed: true).weekLeft)
    XCTAssertTrue(option("agy", "a", week: 96, failed: true).exhausted, "有数据且 ≥95% 才算用尽")
    XCTAssertFalse(option("agy", "a", five: 1, week: 1, failed: true).exhausted, "有数据时以数据为准")
    XCTAssertFalse(option("agy", "a").exhausted)
    XCTAssertNil(option("agy", "a").weekLeft)
    XCTAssertEqual(option("agy", "a", five: 30).weekLeft, 70, "没有本周窗口时按最紧的窗口算")
  }

  func testMemoryHit() {
    let pick = InboxAgentOption.defaultChoice(options, memory: memory("claude", "default"), preferred: "agy")
    XCTAssertEqual(pick?.id, "claude|default")
  }

  func testMemoryAccountExhaustedFallsBackToMostLeft() {
    let pick = InboxAgentOption.defaultChoice(options, memory: memory("agy", "alice"), preferred: "agy")
    XCTAssertEqual(pick?.id, "agy|carol")
    // 记住的账号已删掉：同样按剩余最多选
    XCTAssertEqual(InboxAgentOption.defaultChoice(options, memory: memory("agy", "gone"), preferred: nil)?.id, "agy|carol")
  }

  func testNoMemoryMostLeftAndTieByPreferredAgent() {
    XCTAssertEqual(InboxAgentOption.defaultChoice(options, memory: nil, preferred: nil)?.id, "agy|carol")
    // 旧记忆没有 agent / account：当没有记忆
    XCTAssertEqual(InboxAgentOption.defaultChoice(options, memory: memory(nil, nil), preferred: nil)?.id, "agy|carol")
    let tie = [option("claude", "default", week: 10), option("codex", "default", week: 10.2),
               option("agy", "x", week: 10)]
    XCTAssertEqual(InboxAgentOption.defaultChoice(tie, memory: nil, preferred: "agy")?.id, "agy|x")
    XCTAssertEqual(InboxAgentOption.defaultChoice(tie, memory: nil, preferred: nil)?.id, "claude|default")
  }

  func testNoQuotaData() {
    let unknown = [option("claude", "default"), option("agy", "a"), option("agy", "b")]
    XCTAssertEqual(InboxAgentOption.defaultChoice(unknown, memory: nil, preferred: "agy")?.id, "agy|a")
    XCTAssertEqual(InboxAgentOption.defaultChoice(unknown, memory: nil, preferred: nil)?.id, "claude|default")
    // 记忆命中但没额度数据：不算用尽，照选
    XCTAssertEqual(InboxAgentOption.defaultChoice(unknown, memory: memory("agy", "b"), preferred: nil)?.id, "agy|b")
    // 有数据的优先于没数据的；全用尽也给一个
    XCTAssertEqual(InboxAgentOption.defaultChoice(unknown + [option("codex", nil, week: 90)], memory: nil,
                                                  preferred: "claude")?.id, "codex|")
    // 查询出错的号排在有数据的后面，但比用尽的优先
    let failed = [option("agy", "a", failed: true), option("agy", "b", week: 80), option("agy", "c", week: 100)]
    XCTAssertEqual(InboxAgentOption.defaultChoice(failed, memory: nil, preferred: "agy")?.id, "agy|b")
    XCTAssertEqual(InboxAgentOption.defaultChoice([failed[0], failed[2]], memory: nil, preferred: "agy")?.id, "agy|a")
    let dead = [option("agy", "a", week: 100), option("claude", "default", five: 99)]
    XCTAssertEqual(InboxAgentOption.defaultChoice(dead, memory: nil, preferred: "claude")?.id, "claude|default")
    XCTAssertNil(InboxAgentOption.defaultChoice([], memory: nil, preferred: "agy"))
  }

  func testLegacyAndNewArguments() throws {
    let base = ["--source", "wechatflow", "--chat", "群"]
    // 旧版微信流：--agent + --pick / --pick new 照收
    for extra in [["--agent", "agy", "--pick"], ["--agent", "claude", "--pick", "new"], ["--agent", "codex"]] {
      let options = try InboxOptions(base + extra + ["--json", "--", "/a.md"])
      XCTAssertEqual(options.agent, extra[1])
    }
    // 新版：--agent 可以不给
    let bare = try InboxOptions(base + ["--", "/a.md"])
    XCTAssertNil(bare.agent)
    XCTAssertThrowsError(try InboxOptions(base + ["--agent", "gpt", "--", "/a.md"]))
    XCTAssertThrowsError(try InboxOptions(["--chat", "群", "--", "/a.md"]))
  }

  func testMemoryFieldsAndOldFile() throws {
    // 旧文件没有 agent / account
    try Data(#"[{"source":"a","chat":"b","skill":"demo","updatedAt":"old"}]"#.utf8).write(to: store.memoryFile)
    let old = try XCTUnwrap(store.memory("a", "b"))
    XCTAssertNil(old.agent)
    XCTAssertNil(old.account)
    XCTAssertEqual(old.skill, "demo")
    let row = InboxMemory(source: "a", chat: "b", skill: "", agent: "agy", account: "carol")
    try store.update(row)
    XCTAssertEqual(try store.memory("a", "b"), row)
    let text = String(decoding: try Data(contentsOf: store.memoryFile), as: UTF8.self)
    XCTAssertTrue(text.contains("\"account\":\"carol\""))
    // Claude 学到的技能补进「AI 自选」那条，保留工具和账号
    var learned = row
    learned.skill = "demo"
    try InboxLearning(member: "m", pane: "p", row: learned).save(in: store)
    try store.update(learned, learningFrom: store.state.appendingPathComponent("m.learn"))
    XCTAssertEqual(try store.memory("a", "b")?.skill, "demo")
    XCTAssertEqual(try store.memory("a", "b")?.account, "carol")
    // 已有具体技能时不被学到的覆盖
    var other = learned
    other.skill = "other"
    try InboxLearning(member: "n", pane: "p", row: other).save(in: store)
    try store.update(other, learningFrom: store.state.appendingPathComponent("n.learn"))
    XCTAssertEqual(try store.memory("a", "b")?.skill, "demo")
  }

  func testLogRecordsAgentAndAccount() throws {
    let md = tmp.appendingPathComponent("聊天.md")
    try Data().write(to: md)
    let options = try InboxOptions(["--source", "test", "--chat", "群", "--agent", "claude", "--skill", "demo", "--", md.path])
    let manifest = try store.receive(options, isTemporary: { _ in false })
    XCTAssertEqual(manifest.skillHint, "demo")
    let request = InboxRequest(manifest: manifest, expires: Date().addingTimeInterval(5))
    try request.save(in: store)
    // 不给 --agent 的也能落待选记录
    let bare = try store.receive(InboxOptions(["--source", "test", "--chat", "群", "--", md.path]), isTemporary: { _ in false })
    try store.record(bare, choice: nil)
    let choice = try InboxResolver(specified: nil, pick: .never, picked: "", memory: nil, skills: [],
                                   materialDirectory: tmp.path)
    try store.record(manifest, choice: choice, agent: "agy", account: "carol", requestID: request.id)
    let rows = try Data(contentsOf: store.logFile).split(separator: 10).map {
      try XCTUnwrap(JSONSerialization.jsonObject(with: $0) as? [String: Any])
    }
    XCTAssertEqual(rows.count, 2)
    XCTAssertEqual(rows[0]["agent"] as? String, "agy")
    XCTAssertEqual(rows[0]["account"] as? String, "carol")
    XCTAssertTrue(rows[1]["agent"] is NSNull)
    XCTAssertTrue(rows[1]["account"] is NSNull)
    // 旧日志行没有 account、新行 agent 为空，「最近收件」都照常读
    var log = try Data(contentsOf: store.logFile)
    log.append(Data(#"{"source":"old","chat":"旧","agent":"claude","receivedAt":"2026-12-13T10:00:00Z","files":["/x/旧.md"]}"#.utf8))
    log.append(10)
    try log.write(to: store.logFile)
    XCTAssertEqual(store.recent().map(\.chat), ["旧", "群", "群"])
    XCTAssertEqual(store.recent().first?.agent, "claude")
  }
}
