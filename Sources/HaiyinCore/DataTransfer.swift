import Foundation

/// 海印本地数据库迁移包。运行态成员与会话路径不属于迁移数据。
public struct HaiyinExportBundle: Codable, Sendable {
  public var version: Int
  public var exportedAt: String
  public var appVersion: String?
  public var roles: [RoleRecord]
  public var events: [StoredHaiyinEvent]?

  public init(
    version: Int = 1,
    exportedAt: String,
    appVersion: String? = nil,
    roles: [RoleRecord],
    events: [StoredHaiyinEvent]?
  ) {
    self.version = version
    self.exportedAt = exportedAt
    self.appVersion = appVersion
    self.roles = roles
    self.events = events
  }
}

public struct ExportSummary: Equatable, Sendable {
  public let roleCount: Int
  public let eventCount: Int
}

public struct ImportSummary: Equatable, Sendable {
  public let importedRoleCount: Int
  public let insertedEventCount: Int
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

/// 导出、导入可跨设备迁移的 SQLite 角色配置与可选事件历史。
public enum DataTransfer {
  public static let currentVersion = 1

  @discardableResult
  public static func export(
    to filePath: String,
    rolesOnly: Bool = false,
    db: HaiyinDatabase? = nil
  ) throws -> ExportSummary {
    let database = try db ?? HaiyinDatabase.shared()
    let events = rolesOnly ? nil : database.loadEvents(migrateLegacyFile: false)
    let bundle = HaiyinExportBundle(
      version: currentVersion,
      exportedAt: ISO8601DateFormatter().string(from: Date()),
      appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
      roles: database.loadRoles(),
      events: events
    )
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    let data = try encoder.encode(bundle)
    let url = URL(fileURLWithPath: HaiyinPaths.expand(filePath))
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: url, options: .atomic)
    return ExportSummary(roleCount: bundle.roles.count, eventCount: events?.count ?? 0)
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
    return ImportSummary(importedRoleCount: roleCount, insertedEventCount: eventCount)
  }
}
