import Foundation

/// 海印本地数据库迁移包。运行态成员与会话路径不属于迁移数据。
public struct HaiyinExportBundle: Codable, Sendable {
  public var version: Int
  public var exportedAt: String
  public var appVersion: String?
  public var roles: [RoleRecord]
  public var events: [StoredHaiyinEvent]?
  public var skills: [SkillLinks.RegistryEntry]?
  public var asks: [HaiyinAsk]?
  public var chatRooms: [ChatMeta]?
  public var chatMessages: [StoredChatMessage]?

  public init(
    version: Int = 1,
    exportedAt: String,
    appVersion: String? = nil,
    roles: [RoleRecord],
    events: [StoredHaiyinEvent]?,
    skills: [SkillLinks.RegistryEntry]? = nil,
    asks: [HaiyinAsk]? = nil,
    chatRooms: [ChatMeta]? = nil,
    chatMessages: [StoredChatMessage]? = nil
  ) {
    self.version = version
    self.exportedAt = exportedAt
    self.appVersion = appVersion
    self.roles = roles
    self.events = events
    self.skills = skills
    self.asks = asks
    self.chatRooms = chatRooms
    self.chatMessages = chatMessages
  }
}

public struct ExportSummary: Equatable, Sendable {
  public let roleCount: Int
  public let eventCount: Int
  public let skillCount: Int
  public let askCount: Int
  public let chatRoomCount: Int
  public let chatMessageCount: Int

  public init(roleCount: Int, eventCount: Int, skillCount: Int = 0, askCount: Int = 0, chatRoomCount: Int = 0, chatMessageCount: Int = 0) {
    self.roleCount = roleCount
    self.eventCount = eventCount
    self.skillCount = skillCount
    self.askCount = askCount
    self.chatRoomCount = chatRoomCount
    self.chatMessageCount = chatMessageCount
  }
}

public struct ImportSummary: Equatable, Sendable {
  public let importedRoleCount: Int
  public let insertedEventCount: Int
  public let skillCount: Int
  public let askCount: Int
  public let chatRoomCount: Int
  public let chatMessageCount: Int

  public init(importedRoleCount: Int, insertedEventCount: Int, skillCount: Int = 0, askCount: Int = 0, chatRoomCount: Int = 0, chatMessageCount: Int = 0) {
    self.importedRoleCount = importedRoleCount
    self.insertedEventCount = insertedEventCount
    self.skillCount = skillCount
    self.askCount = askCount
    self.chatRoomCount = chatRoomCount
    self.chatMessageCount = chatMessageCount
  }
}

public enum DataTransferError: LocalizedError {
  case unsupportedVersion(Int)
  case invalidVersion(Int)

  public var errorDescription: String? {
    switch self {
    case .unsupportedVersion(let version): return "不支持的导出包版本：\(version)（当前支持版本 1）"
    case .invalidVersion(let version): return "无效的导出包版本：\(version)"
    }
  }
}

/// 导出、导入可跨设备迁移的 SQLite 角色配置、拍板事项、技能登记表与可选事件历史。
public enum DataTransfer {
  public static let currentVersion = 1

  @discardableResult
  public static func export(
    to filePath: String,
    rolesOnly: Bool = false,
    db: HaiyinDatabase? = nil
  ) throws -> ExportSummary {
    let database = try db ?? HaiyinDatabase.shared()
    if db == nil {
      SkillLinks.migrateLegacyRegistryIfNeeded(database: database)
    }
    let events = rolesOnly ? nil : database.loadEvents(migrateLegacyFile: false)
    let asks = rolesOnly ? nil : database.loadAsks()
    let skills = database.loadSkills()
    if !rolesOnly && db == nil { _ = ChatStore.listAllRooms() }
    let chatRooms = rolesOnly ? nil : database.loadChatRooms()
    let chatMessages = rolesOnly ? nil : database.loadAllStoredChatMessages()
    let bundle = HaiyinExportBundle(
      version: currentVersion,
      exportedAt: ISO8601DateFormatter().string(from: Date()),
      appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
      roles: database.loadRoles(),
      events: events,
      skills: skills,
      asks: asks,
      chatRooms: chatRooms,
      chatMessages: chatMessages
    )
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    let data = try encoder.encode(bundle)
    let url = URL(fileURLWithPath: HaiyinPaths.expand(filePath))
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: url, options: .atomic)
    return ExportSummary(roleCount: bundle.roles.count, eventCount: events?.count ?? 0,
                         skillCount: skills.count, askCount: asks?.count ?? 0,
                         chatRoomCount: chatRooms?.count ?? 0, chatMessageCount: chatMessages?.count ?? 0)
  }

  @discardableResult
  public static func `import`(
    from filePath: String,
    replaceRoles: Bool = false,
    db: HaiyinDatabase? = nil
  ) throws -> ImportSummary {
    let url = URL(fileURLWithPath: HaiyinPaths.expand(filePath))
    let data = try Data(contentsOf: url)
    let bundle = try JSONDecoder().decode(HaiyinExportBundle.self, from: data)
    guard bundle.version > 0 else { throw DataTransferError.invalidVersion(bundle.version) }
    guard bundle.version <= currentVersion else { throw DataTransferError.unsupportedVersion(bundle.version) }

    let database = try db ?? HaiyinDatabase.shared()
    let roleCount = try database.importRoles(bundle.roles, replaceNonBuiltin: replaceRoles)
    let eventCount = try bundle.events.map(database.importEvents) ?? 0
    let skillCount = try bundle.skills.map { try database.importSkills($0, replace: replaceRoles) } ?? 0
    let askCount = try bundle.asks.map { try database.importAsks($0, replace: replaceRoles) } ?? 0
    let chats = try database.importChats(rooms: bundle.chatRooms ?? [], messages: bundle.chatMessages ?? [], replace: false)
    return ImportSummary(importedRoleCount: roleCount, insertedEventCount: eventCount,
                         skillCount: skillCount, askCount: askCount,
                         chatRoomCount: chats.rooms, chatMessageCount: chats.messages)
  }
}
