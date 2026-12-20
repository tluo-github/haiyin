import XCTest
@testable import HaiyinCore

final class InboxTests: XCTestCase {
  private let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  private var store: InboxStore { InboxStore(base: tmp.path, documents: tmp.path) }
  private let args = ["--source","test","--chat","群/一","--agent","claude"]

  override func setUpWithError() throws {
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws { try FileManager.default.removeItem(at: tmp) }

  func testArguments() throws {
    let options = try InboxOptions(args + ["--pick","new","--skill","demo","--json","--","--pick","a '  （）.md"])
    XCTAssertEqual(options.pick, .new)
    XCTAssertEqual(options.files, ["--pick","a '  （）.md"])
    XCTAssertTrue(options.json)
    XCTAssertEqual(options.skill, "demo")
    XCTAssertEqual(try InboxOptions(args + ["--pick","--","x"]).pick, .always)
    XCTAssertEqual(try InboxOptions(args + ["--","x"]).pick, .never)
    for suffix in [["--"], ["--pick","never","--","x"], ["--agent","agy","--","x"], ["--meta","--","x"], ["x"]] {
      XCTAssertThrowsError(try InboxOptions(args + suffix))
    }
  }

  /// T158：`_inbox-pick … --agent opencode --model lmstudio:<id>` 解析通过，launch 的 values 带 `--model`
  func testPickArgumentsWithModel() throws {
    let id = UUID()
    let pick = try InboxPickArgs([id.uuidString, "", "--agent", "opencode", "--model", "lmstudio:qwen3-8b", "--account", ""])
    XCTAssertEqual(pick.id, id)
    XCTAssertEqual(pick.picked, "")
    XCTAssertEqual(pick.agent, "opencode")
    XCTAssertEqual(pick.model, "lmstudio:qwen3-8b")
    XCTAssertNil(pick.account)
    XCTAssertNil(pick.previous)
    let values = InboxPickArgs.launchValues(member: "opencode-inbox-1", title: "微信·群\n一", account: pick.account, model: pick.model)
    XCTAssertEqual(values, ["--id": "opencode-inbox-1", "--name": "微信·群 一", "--model": "lmstudio:qwen3-8b"])

    let cont = try InboxPickArgs([id.uuidString, "", "--continue", "claude-inbox-x", "--conversation", "c1"])
    XCTAssertEqual(cont.previous, "claude-inbox-x")
    XCTAssertEqual(cont.conversationId, "c1")
    XCTAssertNil(cont.model)
    XCTAssertEqual(InboxPickArgs.launchValues(member: "m", title: "t", account: "main", model: nil),
                   ["--id": "m", "--name": "t", "--account": "main"])
    for bad in [[id.uuidString], ["x", ""], [id.uuidString, "", "--agent", "gpt"], [id.uuidString, "", "--foo", "1"],
                [id.uuidString, "", "--model"]] {
      XCTAssertThrowsError(try InboxPickArgs(bad))
    }
    XCTAssertNoThrow(try InboxOptions(["--source", "s", "--chat", "c", "--agent", "opencode", "--", "x"]))
  }

  /// T158：记忆多了 model 字段，旧文件没有这项也能读
  func testMemoryModelBackwardCompatible() throws {
    let old = #"[{"source":"s","chat":"c","skill":"","updatedAt":"2026-12-01T00:00:00Z","agent":"claude","account":"main"}]"#
    let rows = try JSONDecoder().decode([InboxMemory].self, from: Data(old.utf8))
    XCTAssertNil(rows.first?.model)
    let row = InboxMemory(source: "s", chat: "c", skill: "", agent: "opencode", model: "lmstudio:qwen3-8b")
    let back = try JSONDecoder().decode(InboxMemory.self, from: JSONEncoder().encode(row))
    XCTAssertEqual(back.model, "lmstudio:qwen3-8b")
  }

  func testSelectionAndWorkspace() throws {
    let file = tmp.appendingPathComponent("SKILL.md")
    try "---\nname: demo\nmetadata:\n  workspace: '\(tmp.path)' # 路径\n---".write(to: file, atomically: true, encoding: .utf8)
    let item = try SkillLinks.link(sourcePath: tmp.path, env: ["HAIYIN_SKILL_HOME": tmp.path])
    XCTAssertEqual(item.workspace, tmp.path)
    let memory = InboxMemory(source: "test", chat: "群", skill: "demo")
    func resolve(_ pick: InboxOptions.Pick, _ specified: String? = nil, picked: String? = nil,
                 row: InboxMemory? = nil) throws -> InboxResolver {
      try InboxResolver(specified: specified, pick: pick, picked: picked, memory: row, skills: [item], materialDirectory: tmp.deletingLastPathComponent().path)
    }
    XCTAssertEqual(try resolve(.always, "demo").skillSource, "specified")
    XCTAssertThrowsError(try resolve(.never, "missing"))
    XCTAssertTrue(try resolve(.always, row: memory).pending)
    XCTAssertTrue(try resolve(.new).pending)
    XCTAssertEqual(try resolve(.new, row: memory).skillSource, "memory")
    XCTAssertEqual(try resolve(.never, row: memory).workspace, tmp.path)
    XCTAssertEqual(try resolve(.never, picked: "demo").skillSource, "picked")
    XCTAssertEqual(try resolve(.never, picked: "", row: memory).skillSource, "auto")
    XCTAssertEqual(try resolve(.never).workspace, tmp.deletingLastPathComponent().path)
    try "---\nother:\n  workspace: /wrong\n---\nmetadata:\n  workspace: /wrong".write(to: file, atomically: true, encoding: .utf8)
    XCTAssertNil(item.workspace)
    XCTAssertEqual(try resolve(.never, row: memory).workspace, tmp.deletingLastPathComponent().path)
    try "---\nmetadata:\n  workspace: ~/\(UUID())\n---".write(to: file, atomically: true, encoding: .utf8)
    let result = try resolve(.never, row: memory)
    XCTAssertEqual(result.workspace, tmp.deletingLastPathComponent().path)
    XCTAssertEqual(result.warnings.count, 1)
  }

  func testManifestAndCollisions() throws {
    let meta = tmp.appendingPathComponent("extra.json")
    try Data(#"{"timeRange":{"start":"2026-12-13T08:30:00Z"},"senders":["甲"],"messageCount":3,"other":{"a":true},"source":"wrong"}"#.utf8).write(to: meta)
    try FileManager.default.createDirectory(at: tmp.appendingPathComponent("attachments"), withIntermediateDirectories: true)
    let files = ["a '  （）.md","attachments/a.png","manifest.json"]
    for name in files { try Data("假数据".utf8).write(to: tmp.appendingPathComponent(name)) }
    let options = try InboxOptions(args + ["--meta",meta.path,"--"] + files.map { tmp.appendingPathComponent($0).path })
    let now = Date()
    let manifest = try store.receive(options, now: now)
    let dir = manifest.directory
    XCTAssertNotEqual(try store.receive(options, now: now).directory, dir)
    XCTAssertTrue(dir.lastPathComponent.hasSuffix("-群-一"))
    XCTAssertEqual(manifest.files, files.map { dir.appendingPathComponent($0).path })
    XCTAssertEqual(manifest.source, "test")
    XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("manifest.json")), Data("假数据".utf8))
    let choice = try InboxResolver(specified: nil, pick: .never, memory: nil, skills: [], materialDirectory: dir.path)
    try store.record(manifest, choice: choice)
    let json = try Data(contentsOf: store.logFile)
    XCTAssertEqual(json.filter { $0 == 10 }.count, 1)
    XCTAssertFalse(String(decoding: json, as: UTF8.self).contains("假数据"))
    let dict = try XCTUnwrap(JSONSerialization.jsonObject(with: json) as? [String: Any])
    XCTAssertEqual(dict["source"] as? String, "test")
    XCTAssertEqual(dict["chat"] as? String, "群/一")
    XCTAssertEqual(dict["agent"] as? String, "claude")
    XCTAssertEqual(dict["receivedAt"] as? String, ISO8601DateFormatter().string(from: now))
    XCTAssertEqual(dict["files"] as? [String], manifest.files)
    XCTAssertEqual(dict["workspace"] as? String, dir.path)
    XCTAssertEqual(dict["skillSource"] as? String, "auto")
    XCTAssertTrue(dict["skill"] is NSNull)
    XCTAssertNotNil((dict["meta"] as? [String: Any])?["other"])
    let prompt = manifest.prompt(directory: dir.path, skill: nil)
    for expected in ["甲","3 条消息","截图 1 张","2026年",files[0],"先总结"] { XCTAssertTrue(prompt.contains(expected)) }
    XCTAssertFalse(prompt.contains("假数据"))
    try FileManager.default.removeItem(at: tmp.appendingPathComponent(files[0]))
    XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent(files[0])), Data("假数据".utf8))
    XCTAssertThrowsError(try store.receive(options))
    XCTAssertEqual(store.recent().map(\.directory.path), [dir.path])
  }

  func testRequestAndMemory() throws {
    try Data(#"[{"source":"a","chat":"b","skill":"old","workspace":"/ignored","updatedAt":"old"}]"#.utf8).write(to: store.memoryFile)
    XCTAssertEqual(try store.memory("a", "b")?.skill, "old")
    let md = tmp.appendingPathComponent("聊天.md")
    try Data().write(to: md)
    let manifest = try store.receive(InboxOptions(args + ["--", md.path]), isTemporary: { _ in false })
    let request = InboxRequest(manifest: manifest, expires: Date().addingTimeInterval(5))
    try request.save(in: store)
    try request.move(.waiting, to: .accepted, in: store)
    XCTAssertThrowsError(try request.move(.waiting, to: .accepted, in: store))
    let accepted = try InboxRequest.read(request.url(.accepted, in: store), stage: .accepted, in: store)
    XCTAssertEqual(accepted.id, request.id)
    XCTAssertEqual(accepted.manifest.files, [md.path])
    let row = InboxMemory(source: "a", chat: "b", skill: "demo")
    try store.update(row)
    XCTAssertFalse(String(decoding: try Data(contentsOf: store.memoryFile), as: UTF8.self).contains("workspace"))
    XCTAssertNil(try store.memory("other", "b"))
    XCTAssertEqual(try store.memory("a","b"), row)
    let pending = InboxLearning(member: "claude-inbox-test", pane: "模拟分屏", row: row)
    try pending.save(in: store)
    try store.update(row, delete: true)
    try store.update(row, learningFrom: store.state.appendingPathComponent("claude-inbox-test.learn"))
    XCTAssertTrue(try store.memories().isEmpty)
  }

  func testPermanentAndMixedFiles() throws {
    for root in ["/tmp", "/private/tmp", "/var/folders", "/private/var/folders", NSTemporaryDirectory()] {
      XCTAssertTrue(InboxStore.isTemporary(URL(fileURLWithPath: root + "/a.md")), root)
    }
    for path in ["/tmp2/a.md", "/var/folders2/a.md", "/Users/test/Documents/微信流/a.md"] {
      XCTAssertFalse(InboxStore.isTemporary(URL(fileURLWithPath: path)))
    }
    let md = tmp.appendingPathComponent("材料/聊天.MD")
    try FileManager.default.createDirectory(at: md.deletingLastPathComponent(), withIntermediateDirectories: true)
    let image = tmp.appendingPathComponent("附件/图.png")
    try FileManager.default.createDirectory(at: image.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data().write(to: md)
    try Data().write(to: image)
    let options = try InboxOptions(args + ["--", image.path, md.path])
    let item = try store.receive(options, isTemporary: { _ in false })
    XCTAssertEqual(item.directory.path, md.deletingLastPathComponent().path)
    XCTAssertEqual(item.files, options.files)
    XCTAssertFalse(FileManager.default.fileExists(atPath: store.root.path))
    XCTAssertFalse(FileManager.default.fileExists(atPath: item.directory.appendingPathComponent("manifest.json").path))
    let mixed = try store.receive(options, isTemporary: { $0.path == image.path })
    XCTAssertEqual(mixed.files.last, md.path)
    XCTAssertTrue(mixed.files[0].hasPrefix(store.root.path + "/"))
    XCTAssertTrue(mixed.prompt(directory: mixed.directory.path, skill: nil).contains(mixed.files[0]))
    try store.record(item, choice: nil)
    try store.record(mixed, choice: nil)
    XCTAssertEqual(store.recent().map(\.files), [mixed.files, item.files])
  }

  func testClaudeSkill() {
    let event = #"{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Skill","input":{"skill":"demo"}}]}}"#
    let input = "无关行\n" + event + "\n" + event.replacingOccurrences(of: "demo", with: "other")
    XCTAssertEqual(InboxLearning.firstSkill(Data(input.utf8)), "demo")
  }
}

extension InboxTests {
  func testRelativeArchiveAndOtherSubdirectories() throws {
    let root = tmp.appendingPathComponent("群")
    let files = ["聊天.md", "archives/聊天记录.zip", "资料/第 1 天/聊天记录.zip"]
    for name in files {
      let url = root.appendingPathComponent(name)
      try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      let content = name == "聊天.md" ? "[聊天记录.zip](archives/聊天记录.zip)" : name
      try Data(content.utf8).write(to: url)
    }
    let other = tmp.appendingPathComponent("群二/archives/另一个.zip")
    try FileManager.default.createDirectory(at: other.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data().write(to: other)
    let paths = files.map { root.appendingPathComponent($0).path } + [other.path]
    let manifest = try store.receive(InboxOptions(args + ["--"] + paths))
    let dir = manifest.directory
    XCTAssertEqual(manifest.files, (files + ["另一个.zip"]).map { dir.appendingPathComponent($0).path })
    for name in files.dropFirst() {
      XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent(name)), Data(name.utf8))
    }
  }

  func testPromptSeparatesDirectoryFromFileList() throws {
    let md = tmp.appendingPathComponent("聊天.md")
    try Data().write(to: md)
    let manifest = try store.receive(InboxOptions(args + ["--", md.path]))
    let dir = manifest.directory
    let prompt = manifest.prompt(directory: dir.path, skill: nil)
    XCTAssertTrue(prompt.contains("材料在 `\(dir.path)`。聊天 聊天.md"))
    let special = manifest.prompt(directory: "/测试 群`一", skill: "demo")
    XCTAssertTrue(special.contains("``/测试 群`一``。聊天"))
  }

  func testPermanentMaterialsWithTemporaryMetaBeforePick() throws {
    let folder = tmp.appendingPathComponent("微信流/合并群")
    let attachments = folder.appendingPathComponent("attachments")
    try FileManager.default.createDirectory(at: attachments, withIntermediateDirectories: true)
    let md = folder.appendingPathComponent("聊天.md")
    let image = attachments.appendingPathComponent("本次.png")
    for file in [md, image, attachments.appendingPathComponent("以前.jpg")] { try Data().write(to: file) }
    let meta = tmp.appendingPathComponent("meta.json")
    try Data(#"{"messageCount":7,"extra":"保留"}"#.utf8).write(to: meta)
    XCTAssertTrue(InboxStore.isTemporary(meta))
    let options = try InboxOptions(args + ["--pick", "--meta", meta.path, "--", md.path, image.path])
    // 在隔离的测试目录里只把模拟知识库当作长期路径。
    let item = try store.receive(options) { !$0.pathComponents.starts(with: folder.pathComponents) }
    XCTAssertEqual(item.files, [md.path, image.path])
    XCTAssertEqual(item.directory.path, folder.path)
    XCTAssertFalse(FileManager.default.fileExists(atPath: store.root.path))
    let request = InboxRequest(manifest: item, expires: Date().addingTimeInterval(10))
    try request.save(in: store)
    try request.move(.waiting, to: .accepted, in: store)
    try FileManager.default.removeItem(at: meta)
    func rows() throws -> [[String: Any]] {
      try Data(contentsOf: store.logFile).split(separator: 10).map {
        try XCTUnwrap(JSONSerialization.jsonObject(with: $0) as? [String: Any])
      }
    }
    let pending = try rows()
    XCTAssertEqual(pending.count, 1)
    XCTAssertTrue(pending.first?["workspace"] is NSNull)
    XCTAssertEqual((pending.first?["meta"] as? [String: Any])?["extra"] as? String, "保留")
    let restored = try InboxRequest.read(request.url(.accepted, in: store), stage: .accepted, in: store)
    XCTAssertEqual(restored.manifest.meta?.messageCount, 7)
    XCTAssertTrue(restored.manifest.prompt(directory: folder.path, skill: nil).contains("截图 1 张"))
    // 同一群同一秒交两次，续办只更新自己的那一行。
    let other = InboxRequest(manifest: item, expires: request.expires)
    try other.save(in: store)
    let choice = try InboxResolver(specified: nil, pick: .never, picked: "", memory: nil,
                                   skills: [], materialDirectory: folder.path)
    try store.record(restored.manifest, choice: choice, requestID: restored.id)
    let completed = try rows()
    XCTAssertEqual(completed.count, 2)
    XCTAssertEqual(completed.first?["workspace"] as? String, folder.path)
    XCTAssertEqual(completed.first?["skillSource"] as? String, "auto")
    XCTAssertEqual((completed.first?["meta"] as? [String: Any])?["extra"] as? String, "保留")
    XCTAssertTrue(completed.last?["skillSource"] is NSNull)
  }

  func testWeChatFlowArgumentsAndPendingCopy() throws {
    let export = tmp.appendingPathComponent("export/测试群")
    let names = ["聊天.md", "attachments/a.png", "attachments/图 片/原图/a.png"]
    let paths = names.map { export.appendingPathComponent($0) }
    for (name, file) in zip(names, paths) {
      try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data(name.utf8).write(to: file)
    }
    let meta = export.appendingPathComponent("meta.json")
    try Data(#"{"chat":"测试群","messageCount":3,"senders":["乙","甲"],"timeRange":{"start":"2026-09-05T08:05:00+08:00","end":"2026-09-05T08:06:00+08:00"}}"#.utf8).write(to: meta)
    let argv = ["inbox", "--source", "wechatflow", "--chat", "测试群", "--agent", "claude",
                "--pick", "new", "--json", "--meta", meta.path, "--"] + paths.map(\.path)
    let options = try InboxOptions(Array(argv.dropFirst()))
    XCTAssertEqual(options.pick, .new)
    XCTAssertTrue(options.json)
    XCTAssertEqual(options.source, "wechatflow")
    XCTAssertEqual(try InboxOptions(argv.dropFirst().filter { $0 != "new" }).pick, .always)
    let received = try store.receive(options)
    let directory = received.directory
    let request = InboxRequest(manifest: received, expires: Date().addingTimeInterval(10))
    try request.save(in: store)
    let choice = try InboxResolver(specified: options.skill, pick: options.pick, memory: nil, skills: [], materialDirectory: tmp.deletingLastPathComponent().path)
    XCTAssertTrue(choice.pending)
    XCTAssertNil(choice.skillSource)
    try FileManager.default.removeItem(at: export)
    let manifest = try InboxRequest.read(request.url(.waiting, in: store), stage: .waiting, in: store).manifest
    XCTAssertEqual(manifest.files, names.map { directory.appendingPathComponent($0).path })
    XCTAssertEqual(manifest.meta?.messageCount, 3)
    XCTAssertEqual(manifest.meta?.senders, ["乙", "甲"])
    for name in names {
      XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent(name)), Data(name.utf8))
    }
  }
}
