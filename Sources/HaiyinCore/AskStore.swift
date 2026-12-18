import Foundation

/// 群记录只存引用。卡片从同一份本地文件读取最新状态。
public struct AskReference: Codable, Hashable, Sendable {
  public let id: String
  public let project: String
  public let isAnswer: Bool

  public var path: String { HaiyinPaths.projectDir(project) + "/asks/" + id + ".json" }

  public func watchLine(body: String) -> String {
    let answer = body.hasPrefix(answerPrefix) ? String(body.dropFirst(answerPrefix.count)) : body
    let flat = answer.split(whereSeparator: \.isNewline).joined(separator: " ")
    let summary = flat.count > 60 ? String(flat.prefix(60)) + "…" : flat
    return "拍板已答 \(id) \(project)：\(summary) → \(HaiyinPaths.pretty(path))"
  }

  var answerPrefix: String { "已定（\(id)）：" }
}

public struct HaiyinAsk: Codable, Identifiable, Equatable, Sendable {
  public enum Status: String, Codable, Sendable { case open, answered, closed }
  public let id: String
  public let project: String
  public let task: String?
  public let asker: String
  public let createdAt: String
  public let question: String
  public let options: [String]
  public let images: [String]
  public let multi: Bool
  public fileprivate(set) var status: Status = .open
  public fileprivate(set) var answer: String?
  public fileprivate(set) var resolvedAt: String?

  public init(id: String, project: String, task: String?, asker: String, createdAt: String,
              question: String, options: [String] = [], images: [String] = [], multi: Bool = false,
              status: Status = .open, answer: String? = nil, resolvedAt: String? = nil) {
    self.id = id
    self.project = project
    self.task = task
    self.asker = asker
    self.createdAt = createdAt
    self.question = question
    self.options = options
    self.images = images
    self.multi = multi
    self.status = status
    self.answer = answer
    self.resolvedAt = resolvedAt
  }

  var reference: AskReference { AskReference(id: id, project: project, isAnswer: false) }
  public var path: String { reference.path }
}

public enum AskStore {
  private static func valid(_ project: String) -> Bool {
    ChatStore.isProjectFolderName(project) && HaiyinPaths.sanitizeFileName(project) == project
  }

  private static func database() -> HaiyinDatabase? {
    guard let db = try? HaiyinDatabase.shared() else { return nil }
    if !db.isAsksMigrated() {
      db.migrateAsksIfNeeded(legacyAsks())
    }
    return db
  }

  private static func legacyAsks() -> [HaiyinAsk] {
    let fm = FileManager.default
    var roots = [HaiyinPaths.projectsDir]
    let env = ProcessInfo.processInfo.environment
    let isolated = env["HAIYIN_BASE_DIR"] != nil || env["HAIYIN_DOCS_DIR"] != nil
    if !isolated {
      roots.append(HaiyinPaths.expand("~/Documents/海印/projects"))
    }
    var asks: [HaiyinAsk] = []
    for root in Set(roots) {
      for name in (try? fm.contentsOfDirectory(atPath: root)) ?? [] where valid(name) {
        let dir = root + "/" + name + "/asks"
        for file in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] where file.hasSuffix(".json") {
          guard let data = fm.contents(atPath: dir + "/" + file),
                let ask = try? JSONDecoder().decode(HaiyinAsk.self, from: data),
                ask.project == name, file == ask.id + ".json" else { continue }
          asks.append(ask)
        }
      }
    }
    return asks
  }

  public static func list(project: String? = nil) -> [HaiyinAsk] {
    guard let db = database() else { return [] }
    return db.loadAsks(project: project)
  }

  public static func show(_ id: String) throws -> HaiyinAsk {
    guard let ask = database()?.loadAsk(id: id) else {
      throw HaiyinError.invalidArgument("找不到拍板事项 \(id)")
    }
    return ask
  }

  private static func save(_ ask: HaiyinAsk) throws {
    try databaseRequired().upsertAsk(ask)
  }

  private static func databaseRequired() throws -> HaiyinDatabase {
    guard let db = database() else { throw HaiyinError.invalidArgument("无法打开拍板数据库") }
    return db
  }

  public static func create(project: String, task: String? = nil, asker: String, question: String,
                            options: [String] = [], images: [String] = [], multi: Bool = false) throws -> HaiyinAsk {
    let text = question.trimmingCharacters(in: .whitespacesAndNewlines)
    guard valid(project), !text.isEmpty, !asker.isEmpty else {
      throw HaiyinError.invalidArgument("请检查项目名、提问人和问题")
    }
    let paths = try images.map { raw -> String in
      let path = URL(fileURLWithPath: HaiyinPaths.expand(raw)).standardizedFileURL.path
      guard FileManager.default.isReadableFile(atPath: path) else {
        throw HaiyinError.invalidArgument("无法读取配图：\(path)")
      }
      return path
    }
    let id = "Q" + String(Int(Date().timeIntervalSince1970 * 1000), radix: 36) + "-" + String(UUID().uuidString.prefix(6))
    let ask = HaiyinAsk(id: id, project: project, task: task, asker: asker,
                      createdAt: HaiyinTime.nowISO(), question: text, options: options, images: paths, multi: multi)
    let room = try ChatStore.ensureGlobalRoom()
    try save(ask)
    do {
      _ = try ChatStore.appendMessage(room: room.room, kind: .group, from: asker, to: [],
                                      body: "等你拍板（\(id)）：\(text)", delivered: true,
                                      project: project, ask: ask.reference)
    } catch {
      try? databaseRequired().deleteAsk(id: ask.id)
      throw error
    }
    return ask
  }

  /// 同一时刻只能有一处回答或关闭。回答复用群聊收件箱的书签，完全不调用终端投递。
  public static func resolve(_ id: String, text: String, closeOnly: Bool = false) throws -> HaiyinAsk {
    try HaiyinPaths.ensureDir(HaiyinPaths.base)
    let resolved: (ask: HaiyinAsk, answerText: String, roomName: String, ref: AskReference?) = try {
      let fd = open(HaiyinPaths.base + "/asks.lock", O_CREAT | O_RDWR, 0o600)
      guard fd >= 0 else { throw POSIXError(.EIO) }
      defer { close(fd) }
      guard flock(fd, LOCK_EX) == 0 else { throw POSIXError(.EIO) }
      let original = try show(id)
      guard original.status == .open else { throw HaiyinError.invalidArgument("这件事已经处理过了") }
      let answer = text.trimmingCharacters(in: .whitespacesAndNewlines)
      guard closeOnly || !answer.isEmpty else { throw HaiyinError.invalidArgument("请先选择或填写答案") }
      var ask = original
      ask.status = closeOnly ? .closed : .answered
      ask.answer = answer.isEmpty ? nil : answer
      ask.resolvedAt = HaiyinTime.nowISO()
      if closeOnly {
        try save(ask)
        return (ask, answer, "", nil)
      }
      let room = try ChatStore.ensureGlobalRoom()
      let ref = AskReference(id: id, project: ask.project, isAnswer: true)
      try save(ask)
      do {
        _ = try ChatStore.appendMessage(room: room.room, kind: .group, from: "站长", to: [ask.asker],
                                        body: ref.answerPrefix + answer, delivered: true,
                                        project: ask.project, inbox: [ask.asker], ask: ref)
      } catch {
        try save(original)
        throw error
      }
      return (ask, answer, room.room, ref)
    }()

    // 拍板答复落盘并释放锁后，立即向 event Topic 发布一条 kind: ask / urgent 事件
    if resolved.ask.status == .answered, let ref = resolved.ref {
      publishAnsweredToMQ(ask: resolved.ask, answer: resolved.answerText, room: resolved.roomName, ref: ref)
    }
    return resolved.ask
  }

  private static func publishAnsweredToMQ(ask: HaiyinAsk, answer: String, room: String, ref: AskReference) {
    let members = MemberStore.load()
    var targets: [String] = []
    func addTarget(_ value: String?) {
      guard let v = value?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty else { return }
      if !targets.contains(v) { targets.append(v) }
    }
    let lowAsker = ask.asker.lowercased()
    if let hit = members.first(where: { $0.id.lowercased() == lowAsker || $0.name.lowercased() == lowAsker }) {
      addTarget(hit.id)
      if hit.name != hit.id { addTarget(hit.name) }
    } else {
      addTarget(ask.asker)
    }
    addTarget("role:brain")
    addTarget("brain:\(ask.project)")

    var payload: [String: String] = [
      "askId": ask.id,
      "project": ask.project,
      "asker": ask.asker,
      "answer": String(answer.prefix(500)),
    ]
    if let task = ask.task, !task.isEmpty {
      payload["task"] = task
    }
    let summary = ref.watchLine(body: ref.answerPrefix + answer)
    let input = MQEventInput(
      kind: .ask,
      priority: .urgent,
      from: "站长",
      to: targets,
      project: ask.project,
      room: room,
      summary: summary,
      file: ask.path,
      payload: payload,
      dedupeKey: "ask:\(ask.project):\(ask.id):answered",
      ts: ask.resolvedAt ?? HaiyinTime.nowISO()
    )
    _ = try? MQStore.shared.publish(topic: MQStore.defaultTopic, eventInput: input)
  }
}
