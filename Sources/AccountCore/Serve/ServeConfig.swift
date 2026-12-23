import Foundation
import Security

/// 本机翻译服务（`haiyin serve`）支持的两家 CLI 后端。
public enum ServeBackendKind: String, Codable, CaseIterable, Sendable, Equatable {
  case claude
  case agy

  public var displayName: String {
    switch self {
    case .claude: return "Claude"
    case .agy: return "agy"
    }
  }

  public var other: ServeBackendKind {
    self == .claude ? .agy : .claude
  }
}

/// `~/.haiyin/serve.json` 持久化结构（接口约定不可随意改动）。
public struct ServeConfig: Codable, Equatable, Sendable {
  public static let defaultPort = 19837
  public static let defaultBackend: ServeBackendKind = .claude

  public var backend: ServeBackendKind
  public var key: String
  public var port: Int

  public init(
    backend: ServeBackendKind = Self.defaultBackend,
    key: String,
    port: Int = Self.defaultPort
  ) {
    self.backend = backend
    self.key = key
    self.port = port
  }

  /// 生成 `hy-<32 位随机小写十六进制>` 格式的 API Key。
  public static func generateKey() -> String {
    var bytes = [UInt8](repeating: 0, count: 16)
    let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
    if status != errSecSuccess {
      // 极低概率退化：用 SystemRandomNumberGenerator 补齐随机字节
      var rng = SystemRandomNumberGenerator()
      for i in bytes.indices {
        bytes[i] = UInt8.random(in: 0...255, using: &rng)
      }
    }
    return "hy-" + bytes.map { String(format: "%02x", $0) }.joined()
  }

  public static func makeDefault() -> ServeConfig {
    ServeConfig(backend: defaultBackend, key: generateKey(), port: defaultPort)
  }
}

/// `haiyin serve` 相关路径（默认全部在 `~/.haiyin/` 下）。
public enum ServePaths {
  public static var env: [String: String] { ProcessInfo.processInfo.environment }

  public static var baseDir: URL {
    if let dir = env["HAIYIN_BASE_DIR"], !dir.isEmpty {
      return URL(fileURLWithPath: dir)
    }
    return AccountPaths.home.appendingPathComponent(".haiyin")
  }

  /// 配置文件：`~/.haiyin/serve.json`（可用 `HAIYIN_SERVE_CONFIG` 覆盖，便于测试）
  public static var configFile: URL {
    if let path = env["HAIYIN_SERVE_CONFIG"], !path.isEmpty {
      return URL(fileURLWithPath: path)
    }
    return baseDir.appendingPathComponent("serve.json")
  }

  public static var serveDir: URL { baseDir.appendingPathComponent("serve") }
  /// claude 专用空工作目录：`~/.haiyin/serve/claude/`
  public static var claudeWorkDir: URL { serveDir.appendingPathComponent("claude") }
  /// agy 专用空工作目录：`~/.haiyin/serve/agy/`
  public static var agyWorkDir: URL { serveDir.appendingPathComponent("agy") }
  public static var logsDir: URL { baseDir.appendingPathComponent("logs") }
}

/// 读写 `~/.haiyin/serve.json`：原子写入、权限固定 `0600`，并支持每次请求热重载。
public final class ServeConfigStore: @unchecked Sendable {
  public let fileURL: URL
  private let lock = NSLock()
  private var cachedConfig: ServeConfig?
  private var cachedMtime: Date?
  private var cachedSize: UInt64?

  public init(fileURL: URL = ServePaths.configFile) {
    self.fileURL = fileURL
  }

  public static func load(from url: URL = ServePaths.configFile) throws -> ServeConfig {
    let data = try Data(contentsOf: url)
    let config = try JSONDecoder().decode(ServeConfig.self, from: data)
    guard !config.key.isEmpty, (1...65535).contains(config.port) else {
      throw AccountError("serve.json 配置字段无效（key 为空或端口超出范围）")
    }
    return config
  }

  /// 文件不存在时生成默认配置并保存；已存在则直接读取。
  @discardableResult
  public static func ensureExists(at url: URL = ServePaths.configFile) throws -> ServeConfig {
    if FileManager.default.fileExists(atPath: url.path) {
      return try load(from: url)
    }
    let fresh = ServeConfig.makeDefault()
    try save(fresh, to: url)
    return fresh
  }

  /// 原子写入 `serve.json` 且任何时刻权限均为 `0600`（不先落盘宽权限文件）。
  public static func save(_ config: ServeConfig, to url: URL = ServePaths.configFile) throws {
    let dir = url.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    var data = try encoder.encode(config)
    data.append(0x0A) // 末尾换行

    let tmpName = ".\(url.lastPathComponent).tmp-\(UUID().uuidString)"
    let tmpURL = dir.appendingPathComponent(tmpName)
    let fd = open(tmpURL.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
    guard fd >= 0 else {
      throw AccountError("无法创建临时配置文件：\(String(cString: strerror(errno)))")
    }

    var writtenOk = false
    defer {
      if !writtenOk {
        unlink(tmpURL.path)
      }
    }

    // 显式 fchmod 避免受进程 umask 意外影响
    _ = fchmod(fd, 0o600)

    let writeResult: Int32 = data.withUnsafeBytes { raw in
      guard let base = raw.baseAddress else { return 0 }
      var offset = 0
      while offset < raw.count {
        let n = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
        if n < 0 {
          if errno == EINTR { continue }
          return errno
        }
        offset += n
      }
      return 0
    }

    let syncErrno: Int32 = fsync(fd) == 0 ? 0 : errno
    close(fd)

    if writeResult != 0 {
      throw AccountError("写入 serve.json 失败：\(String(cString: strerror(writeResult)))")
    }
    if syncErrno != 0 && syncErrno != EINVAL {
      throw AccountError("同步 serve.json 失败：\(String(cString: strerror(syncErrno)))")
    }

    if rename(tmpURL.path, url.path) != 0 {
      throw AccountError("替换 serve.json 失败：\(String(cString: strerror(errno)))")
    }
    writtenOk = true
  }

  /// 每次请求调用：检查文件 mtime / 大小是否变化，变化时热重载；读取失败保留上次有效配置。
  public func current() -> ServeConfig {
    lock.lock()
    defer { lock.unlock() }

    if let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path) {
      let mtime = attrs[.modificationDate] as? Date
      let size = (attrs[.size] as? NSNumber)?.uint64Value
      if let cached = cachedConfig, cachedMtime == mtime, cachedSize == size {
        return cached
      }
      if let reloaded = try? Self.load(from: fileURL) {
        cachedConfig = reloaded
        cachedMtime = mtime
        cachedSize = size
        return reloaded
      }
    }
    if let cached = cachedConfig {
      return cached
    }
    let fallback = (try? Self.ensureExists(at: fileURL)) ?? ServeConfig.makeDefault()
    cachedConfig = fallback
    if let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path) {
      cachedMtime = attrs[.modificationDate] as? Date
      cachedSize = (attrs[.size] as? NSNumber)?.uint64Value
    }
    return fallback
  }

  public func prime(_ config: ServeConfig) {
    lock.lock()
    defer { lock.unlock() }
    cachedConfig = config
    if let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path) {
      cachedMtime = attrs[.modificationDate] as? Date
      cachedSize = (attrs[.size] as? NSNumber)?.uint64Value
    }
  }
}
