import Foundation

public struct InboxManifest: Codable {
  public let source, chat, receivedAt: String
  /// 调用方给的工具和技能（T59 起只当面板默认选中的参考，可缺）
  public let agent: String?
  public let skillHint: String?
  public let files: [String]
  // 待选期间保留原始元数据，续办时无需再读外部的临时文件。
  fileprivate let metaData: Data?
  public var meta: Meta? { metaData.flatMap { try? JSONDecoder().decode(Meta.self, from: $0) } }

  public var directory: URL {
    let first = files.first { $0.lowercased().hasSuffix(".md") } ?? files.first ?? ""
    return URL(fileURLWithPath: first).deletingLastPathComponent()
  }

  public struct Meta: Decodable {
    public struct Range: Decodable {
      public let start, end: String?
      public init(start: String? = nil, end: String? = nil) {
        self.start = start
        self.end = end
      }
    }
    public let timeRange: Range?
    public let chat: String?
    public let messageCount: Int?
    public let senders: [String]?
  }

  public func prompt(directory: String, skill: String?, card: HaiyinAction? = nil) -> String {
    let formatter = DateFormatter()
    formatter.dateFormat = "yyyy年M月d日 HH:mm"
    var details = [String]()
    let meta = self.meta
    let range = meta?.timeRange
    if let start = HaiyinTime.parse(range?.start) { details.append("从" + formatter.string(from: start)) }
    if let end = HaiyinTime.parse(range?.end) { details.append("至" + formatter.string(from: end)) }
    if let count = meta?.messageCount { details.append("\(count) 条消息") }
    if let senders = meta?.senders, !senders.isEmpty {
      details.append("发送人：" + senders.prefix(5).joined(separator: "、") + (senders.count > 5 ? "等" : ""))
    }
    let info = details.isEmpty ? "" : "（" + details.joined(separator: "，") + "）"
    let base = self.directory.path
    let prefix = base == "/" ? "/" : base + "/"
    let outside = files.filter { !$0.hasPrefix(prefix) && !$0.lowercased().hasSuffix(".md") }
    let extra = outside.isEmpty ? "" : "另有附件：" + outside.joined(separator: "、") + "。"
    let markdown = files.filter { $0.lowercased().hasSuffix(".md") }
      .map { $0.hasPrefix(prefix) ? String($0.dropFirst(prefix.count)) : $0 }
    let images = files.filter { ["png","jpg","jpeg","gif","webp","heic","bmp","tiff"].contains(($0 as NSString).pathExtension.lowercased()) }
    let list = markdown.isEmpty ? "" : "聊天 " + markdown.joined(separator: "、") + "、"
    let origin = source == "wechatflow" ? "微信流" : source
    // 目录名本身可能含反引号，外层使用更长的标记。
    var fence = "`"
    while directory.contains(fence) { fence += "`" }
    let padding = directory.hasSuffix("`") ? " " : ""
    let path = fence + padding + directory + padding + fence
    let materialLead = "这是从\(origin)转来的「\(chat)」聊天记录\(info)，材料在 \(path)。\(list)截图 \(images.count) 张。\(extra)"

    if let card {
      var parts: [String] = []
      if let skillPrefix = card.skillOpeningPrefix {
        parts.append(skillPrefix)
      }
      if let ctx = card.contextPrompt?.trimmingCharacters(in: .whitespacesAndNewlines), !ctx.isEmpty {
        parts.append(ctx)
      }
      parts.append(materialLead + "请按以上要求处理这些材料。")
      return parts.joined(separator: " ")
        .components(separatedBy: .newlines).joined(separator: " ")
    }

    let action = skill.map { "请使用 \($0) 技能处理这些材料" }
      ?? "请判断适用哪个已安装的技能并按它处理；没有合适的技能就先总结要点，再问我要做什么"
    return (materialLead + action + "。")
      .components(separatedBy: .newlines).joined(separator: " ")
  }
}

public struct InboxMemory: Codable, Equatable {
  public let source, chat: String
  /// 空串 = 让 AI 自己选
  public var skill, updatedAt: String
  /// T59：上次在面板里选的工具和账号（账号是内部档案名；旧文件没有这两项）
  public var agent, account: String?
  /// T158：上次开新会话用的模型（`--model`）；本地模型带 `lmstudio:` 前缀，API 直接是模型 id，CLI 来源为 nil（旧文件没有这项）
  public var model: String?
  public var session: InboxSession?

  public init(source: String, chat: String, skill: String, agent: String? = nil, account: String? = nil, model: String? = nil) {
    self.source = source
    self.chat = chat
    self.skill = skill
    self.agent = agent
    self.account = account
    self.model = model
    updatedAt = ISO8601DateFormatter().string(from: Date())
  }
}

public struct InboxLogEntry: Codable, Equatable, Sendable {
  public let source, chat, receivedAt: String
  public let agent, account, member, workspace, sessionMode: String?
  public let files: [String]
  public let requestID: String?

  public init(
    source: String,
    chat: String,
    receivedAt: String,
    agent: String? = nil,
    account: String? = nil,
    member: String? = nil,
    workspace: String? = nil,
    sessionMode: String? = nil,
    files: [String] = [],
    requestID: String? = nil
  ) {
    self.source = source
    self.chat = chat
    self.receivedAt = receivedAt
    self.agent = agent
    self.account = account
    self.member = member
    self.workspace = workspace
    self.sessionMode = sessionMode
    self.files = files
    self.requestID = requestID
  }
}

public struct InboxStore {
  public let root, state, memoryFile, logFile: URL
  private let fm = FileManager.default

  public init(base: String = HaiyinPaths.base, documents: String = HaiyinPaths.documentsDir) {
    root = URL(fileURLWithPath: documents + "/inbox")
    state = URL(fileURLWithPath: base + "/state/inbox")
    logFile = URL(fileURLWithPath: base + "/inbox-log.jsonl")
    memoryFile = URL(fileURLWithPath: base + "/inbox-memory.json")
  }

  static func isTemporary(_ url: URL) -> Bool {
    let paths = [url.pathComponents, url.resolvingSymlinksInPath().pathComponents]
    let roots = [NSTemporaryDirectory(), ProcessInfo.processInfo.environment["TMPDIR"] ?? "",
                 "/var/folders", "/private/var/folders", "/tmp", "/private/tmp"]
    return roots.contains { root in
      guard root.hasPrefix("/") else { return false }
      let prefix = URL(fileURLWithPath: root).pathComponents
      return paths.contains { $0.starts(with: prefix) }
    }
  }

  public func receive(_ options: InboxOptions, now: Date = Date()) throws -> InboxManifest {
    try receive(options, now: now, isTemporary: Self.isTemporary)
  }

  func receive(_ options: InboxOptions, now: Date = Date(), isTemporary: (URL) -> Bool) throws -> InboxManifest {
    var metaData: Data?
    if let path = options.meta {
      guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
            (try? JSONDecoder().decode(InboxManifest.Meta.self, from: data)) != nil else {
        throw HaiyinError.invalidArgument("请检查 --meta 文件和元数据字段格式")
      }
      metaData = data
    }
    let urls = options.files.map { URL(fileURLWithPath: $0).standardizedFileURL }
    for url in urls {
      guard (try url.resourceValues(forKeys: [.isRegularFileKey])).isRegularFile == true else {
        throw HaiyinError.invalidArgument("只能接收普通文件：\(url.path)")
      }
    }
    var files = urls.map(\.path)
    let indices = urls.indices.filter { isTemporary(urls[$0]) }
    if !indices.isEmpty {
      let copies = try copyTemporary(indices.map { urls[$0] }, chat: options.chat, now: now)
      for (index, path) in zip(indices, copies) { files[index] = path }
    }
    return InboxManifest(source: options.source, chat: options.chat,
                         receivedAt: ISO8601DateFormatter().string(from: now), agent: options.agent,
                         skillHint: options.skill, files: files, metaData: metaData)
  }

  private func copyTemporary(_ urls: [URL], chat: String, now: Date) throws -> [String] {
    let staging = root.appendingPathComponent(".incoming-" + UUID().uuidString)
    try fm.createDirectory(at: staging, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: staging) }
    var files = [String]()
    // 微信流把聊天和附件作为独立文件传入。按路径分量匹配，避免相似群名串目录。
    let roots = urls.filter { $0.pathExtension.lowercased() == "md" }
      .map { $0.deletingLastPathComponent().pathComponents }
      .sorted { $0.count < $1.count }
    for url in urls {
      let parent = url.deletingLastPathComponent().pathComponents
      let prefix: String
      if let root = roots.first(where: { parent.starts(with: $0) }), parent.count > root.count {
        prefix = parent.dropFirst(root.count).joined(separator: "/") + "/"
      } else {
        prefix = roots.isEmpty && parent.last == "attachments" ? "attachments/" : ""
      }
      if !prefix.isEmpty {
        try fm.createDirectory(at: staging.appendingPathComponent(prefix), withIntermediateDirectories: true)
      }
      let name = url.lastPathComponent
      var relative = prefix + name
      var number = 1
      while fm.fileExists(atPath: staging.appendingPathComponent(relative).path) {
        number += 1
        relative = prefix + "\(number)-" + name
      }
      try fm.copyItem(at: url, to: staging.appendingPathComponent(relative))
      files.append(relative)
    }
    let format = DateFormatter()
    format.locale = Locale(identifier: "en_US_POSIX")
    format.dateFormat = "yyyyMMdd-HHmmss"
    var safe = String(HaiyinPaths.sanitizeFileName(chat).prefix(200))
    while safe.utf8.count > 200 { safe.removeLast() }
    let stem = format.string(from: now) + "-" + safe
    var n = 1
    while true {
      let dest = root.appendingPathComponent(n == 1 ? stem : stem + "-\(n)")
      do {
        try fm.moveItem(at: staging, to: dest)
        return files.map { dest.appendingPathComponent($0).path }
      } catch CocoaError.fileWriteFileExists { n += 1 }
    }
  }

  public func memories() throws -> [InboxMemory] {
    guard fm.fileExists(atPath: memoryFile.path) else { return [] }
    return try JSONDecoder().decode([InboxMemory].self, from: Data(contentsOf: memoryFile))
  }

  public func memory(_ source: String, _ chat: String) throws -> InboxMemory? {
    try memories().first { $0.source == source && $0.chat == chat }
  }

  /// 面板、设置和会话观察者可能同时更新不同群，锁内重读再替换。
  public func update(_ row: InboxMemory, delete: Bool = false, learningFrom: URL? = nil, binding: Bool = false) throws {
    try fm.createDirectory(at: state, withIntermediateDirectories: true)
    let fd = open(state.appendingPathComponent("memory.lock").path, O_CREAT | O_RDWR, 0o600)
    guard fd >= 0 else { throw HaiyinError.invalidArgument("无法打开群记忆锁") }
    defer { close(fd) }
    guard flock(fd, LOCK_EX) == 0 else { throw HaiyinError.invalidArgument("无法锁定群记忆") }
    var rows = try memories()
    let matches: (InboxMemory) -> Bool = { $0.source == row.source && $0.chat == row.chat }
    var row = row
    if binding {
      guard var current = rows.first(where: matches), current.session?.member == row.session?.member,
            current.session?.pane == row.session?.pane, current.session?.conversationId == nil else { return }
      current.session = row.session
      row = current
    } else if let learningFrom {
      // 面板每次都会记下工具和账号（技能可能是空的「AI 自选」），只在技能还空着时补学到的技能。
      guard fm.fileExists(atPath: learningFrom.path), let current = rows.first(where: matches),
            current.skill.isEmpty, current.session?.member == row.session?.member else { return }
      row.session = current.session
    } else {
      // 手改或删除优先于较早会话的待学习记录。
      for file in try fm.contentsOfDirectory(at: state, includingPropertiesForKeys: nil) where file.pathExtension == "learn" {
        if let data = try? Data(contentsOf: file),
           let job = try? JSONDecoder().decode(InboxLearning.self, from: data), matches(job.row) {
          try fm.removeItem(at: file)
        }
      }
    }
    rows.removeAll(where: matches)
    if !delete { rows.insert(row, at: 0) }
    try JSONEncoder().encode(rows).write(to: memoryFile, options: .atomic)
  }

  /// agent / account：面板里实际选的工具和账号；待选时 agent 记调用方给的参考，account 为空。
  public func record(_ item: InboxManifest, choice: InboxResolver?, agent: String? = nil, account: String? = nil,
                     requestID: UUID? = nil, member: String? = nil, mode: String? = nil) throws {
    let meta = try item.metaData.map { try JSONSerialization.jsonObject(with: $0) } ?? [:]
    let agent = agent ?? item.agent
    var row: [String: Any] = ["source": item.source, "chat": item.chat, "agent": agent as Any,
      "account": account as Any, "receivedAt": item.receivedAt, "files": item.files, "meta": meta, "skill": choice?.skill as Any,
      "skillSource": choice?.skillSource as Any, "workspace": choice?.workspace as Any]
    if let member { row["member"] = member }
    if let mode { row["sessionMode"] = mode }
    if let requestID { row["requestID"] = requestID.uuidString }
    var data = try JSONSerialization.data(withJSONObject: row, options: [.withoutEscapingSlashes, .sortedKeys])
    data.append(10)
    try fm.createDirectory(at: state, withIntermediateDirectories: true)
    // 续办会原子替换日志，用独立锁串行处理追加和补写。
    let lock = open(state.appendingPathComponent("log.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    guard lock >= 0 else { throw POSIXError(.EIO) }
    defer { close(lock) }
    guard flock(lock, LOCK_EX) == 0 else { throw POSIXError(.EIO) }
    if let requestID, choice != nil {
      var log = try Data(contentsOf: logFile)
      for line in log.split(separator: 10).reversed() {
        guard let entry = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              entry["requestID"] as? String == requestID.uuidString else { continue }
        log.replaceSubrange(line.indices, with: data.dropLast())
        try log.write(to: logFile, options: .atomic)
        return
      }
      throw HaiyinError.invalidArgument("找不到待选收件记录")
    }
    let fd = open(logFile.path, O_CREAT | O_WRONLY | O_APPEND | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw POSIXError(.EIO) }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? file.close() }
    try file.write(contentsOf: data)
  }

  public func recent() -> [InboxManifest] {
    guard let data = try? Data(contentsOf: logFile, options: .mappedIfSafe) else { return [] }
    let decoder = JSONDecoder()
    return Array(data.split(separator: 10).reversed().lazy.compactMap { line -> InboxManifest? in
      guard let row = try? decoder.decode(InboxManifest.self, from: line),
            !row.files.isEmpty, row.files.allSatisfy({ $0.hasPrefix("/") }) else { return nil }
      return row
    }.prefix(10))
  }

  /// 倒序读取收件日志（新的在前），用于识别已有会话对应的聊天名和上次收到的文件清单。
  public func logEntries(limit: Int = 200) -> [InboxLogEntry] {
    guard let data = try? Data(contentsOf: logFile, options: .mappedIfSafe) else { return [] }
    let decoder = JSONDecoder()
    return Array(data.split(separator: 10).reversed().lazy.compactMap { line in
      try? decoder.decode(InboxLogEntry.self, from: line)
    }.prefix(limit))
  }

  /// 查某会话（或同一聊天）此前已投递过的文件清单，供增量话术比对新增附件（排除当前这笔待办请求本身）。
  public func previousFiles(forMember member: String, source: String, chat: String, excluding requestID: UUID? = nil) -> [String] {
    let excluded = requestID?.uuidString
    let entries = logEntries().filter { $0.requestID != excluded }
    let byMember = entries.filter { $0.member == member }
    let matched = !byMember.isEmpty
      ? byMember
      : entries.filter { $0.source == source && $0.chat == chat && $0.workspace != nil }
    var seen = Set<String>()
    var out = [String]()
    for entry in matched {
      for file in entry.files where seen.insert(file).inserted {
        out.append(file)
      }
    }
    return out
  }
}
