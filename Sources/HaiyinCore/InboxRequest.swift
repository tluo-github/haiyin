import Foundation

/// 请求文件只在本机状态目录流转。移动成功的一方拥有这一次请求。
public struct InboxRequest: Codable, Identifiable {
  public let id: UUID
  public let manifest: InboxManifest
  public let expires: Date
  /// T71：群名记忆自动处理（不弹面板）；为 true 时若 automaticMember 有值则先接续该会话，否则直接按记忆开新会话。
  public let automatic: Bool?
  public let automaticMember: String?
  public init(manifest: InboxManifest, expires: Date, automatic: Bool = false, automaticMember: String? = nil) {
    self.automatic = automatic ? true : nil
    self.automaticMember = automaticMember
    id = UUID()
    self.manifest = manifest
    self.expires = expires
  }
  public var isAutomatic: Bool { automatic == true || automaticMember != nil }

  public enum Stage: String { case waiting = "haiyinpick", accepted, running }

  public func url(_ stage: Stage, in store: InboxStore) -> URL {
    store.state.appendingPathComponent(id.uuidString).appendingPathExtension(stage.rawValue)
  }

  public func save(in store: InboxStore) throws {
    // 面板可能立即续办，发布待选请求之前先把元数据写入日志。
    try store.record(manifest, choice: nil, requestID: id)
    try JSONEncoder().encode(self).write(to: url(.waiting, in: store), options: .atomic)
  }

  public static func read(_ file: URL, stage: Stage, in store: InboxStore) throws -> Self {
    guard file.standardizedFileURL.deletingLastPathComponent().path == store.state.standardizedFileURL.path,
          file.pathExtension == stage.rawValue,
          UUID(uuidString: file.deletingPathExtension().lastPathComponent) != nil,
          (try file.resourceValues(forKeys: [.isRegularFileKey])).isRegularFile == true else {
      throw HaiyinError.invalidArgument("无效的收件请求")
    }
    let request = try JSONDecoder().decode(Self.self, from: Data(contentsOf: file))
    guard request.url(stage, in: store).path == file.path, !request.manifest.files.isEmpty,
          request.manifest.files.allSatisfy({ $0.hasPrefix("/") }) else {
      throw HaiyinError.invalidArgument("收件请求路径不符")
    }
    return request
  }

  public func move(_ from: Stage, to: Stage, in store: InboxStore) throws {
    try FileManager.default.moveItem(at: url(from, in: store), to: url(to, in: store))
  }
}

/// 只跟踪没有明确选择的 Claude 新会话。记录分屏，避免重用成员名时串群。
public struct InboxLearning: Codable {
  let member, pane: String
  let row: InboxMemory
  let created: Date
  public init(member: String, pane: String, row: InboxMemory) {
    self.member = member
    self.pane = pane
    self.row = row
    created = Date()
  }

  public func save(in store: InboxStore) throws {
    try FileManager.default.createDirectory(at: store.state, withIntermediateDirectories: true)
    try JSONEncoder().encode(self).write(to: store.state.appendingPathComponent(member + ".learn"), options: .atomic)
  }

  static func firstSkill(_ data: Data) -> String? {
    for line in data.split(separator: 10) {
      guard let event = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
            event["type"] as? String == "assistant",
            let message = event["message"] as? [String: Any],
            let blocks = message["content"] as? [[String: Any]] else { continue }
      for block in blocks where block["type"] as? String == "tool_use" && block["name"] as? String == "Skill" {
        if let input = block["input"] as? [String: Any], let skill = input["skill"] as? String { return skill }
      }
    }
    return nil
  }

  public static func refresh(_ members: [MemberRecord], store: InboxStore = InboxStore(),
                             changed: (String) -> Bool) {
    let fm = FileManager.default
    let files = (try? fm.contentsOfDirectory(at: store.state, includingPropertiesForKeys: nil)) ?? []
    for file in files where file.pathExtension == "learn" {
      guard let data = try? Data(contentsOf: file), let job = try? JSONDecoder().decode(Self.self, from: data) else { continue }
      if Date().timeIntervalSince(job.created) > 86400 { try? fm.removeItem(at: file); continue }
      guard let member = members.first(where: { $0.id == job.member && $0.sessionId == job.pane && $0.tool == .claude }),
            let path = member.sessionFile, changed(path), let handle = FileHandle(forReadingAtPath: path) else { continue }
      defer { try? handle.close() }
      guard let bytes = try? handle.read(upToCount: 2_097_152), let skill = firstSkill(bytes) else { continue }
      if InboxResolver.installed("claude").contains(where: { $0.name == skill }) {
        var row = job.row
        row.skill = skill
        row.updatedAt = HaiyinTime.nowISO()
        try? store.update(row, learningFrom: file)
      }
      try? fm.removeItem(at: file)
    }
  }
}
