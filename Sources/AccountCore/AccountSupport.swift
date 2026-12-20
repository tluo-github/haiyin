import CryptoKit
import Darwin
import Foundation

// AccountCore 基础设施（吸收自 clix，统一收归 ~/.haiyin/accounts/）：
// - 新电脑默认代理关闭（off），严格惰性唤醒，单账号不启用时绝不碰钥匙串、不联网
// - 本机若已有 ~/.config/clix/ 老账号，首次访问时自动平滑迁入（含 Claude/Codex 钥匙串哈希条目与旧代理），免重登

public struct AccountError: LocalizedError, CustomStringConvertible {
  public let description: String
  public var errorDescription: String? { description }
  public init(_ message: String) { self.description = message }
}

func accountPrintErr(_ message: String) {
  FileHandle.standardError.write(Data((message + "\n").utf8))
}

let accountISOFormatter: ISO8601DateFormatter = {
  let f = ISO8601DateFormatter()
  f.formatOptions = [.withInternetDateTime]
  return f
}()

func accountSha256Hex(_ text: String) -> String {
  SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
}

// MARK: - 路径

public enum AccountPaths {
  public static var env: [String: String] { ProcessInfo.processInfo.environment }
  public static var home: URL { FileManager.default.homeDirectoryForCurrentUser }

  /// 账号模块根目录：默认 ~/.haiyin/accounts/，可用 HAIYIN_ACCOUNTS_HOME 覆盖（测试干净环境用）
  public static var rootDir: URL {
    if let dir = env["HAIYIN_ACCOUNTS_HOME"], !dir.isEmpty {
      return URL(fileURLWithPath: dir)
    }
    return home.appendingPathComponent(".haiyin/accounts")
  }

  public static var legacyClixDir: URL {
    home.appendingPathComponent(".config/clix")
  }

  public static var configFile: URL { rootDir.appendingPathComponent("config.json") }
  public static var agyDir: URL { rootDir.appendingPathComponent("agy") }
  public static var claudeDir: URL { rootDir.appendingPathComponent("claude") }
  public static var codexDir: URL { rootDir.appendingPathComponent("codex") }
  public static var migrationMarker: URL { rootDir.appendingPathComponent(".migrated-from-clix") }

  public static func ensure(_ dir: URL) throws {
    try FileManager.default.createDirectory(
      at: dir,
      withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700]
    )
  }
}

// MARK: - 代理配置（新机默认关闭 off，不再默认挂 7890）

public struct AccountConfig: Codable, Equatable, Sendable {
  /// 新电脑默认关闭代理（空字符串），跟随系统网络设置
  public var proxy: String = ""
  /// 本机 LM Studio 本地模型配置（默认关闭，仅访问本机 loopback）
  public var lmStudio: LMStudioConfig = LMStudioConfig()
  /// 自定义 OpenAI 兼容 API 供应商列表（密钥单独存钥匙串，不落盘）
  public var customAPIProviders: [CustomAPIProvider] = []
  /// 是否已初始化自定义供应商默认项（false 且列表为空时展示默认预置：通义千问、智谱、字节豆包）
  public var customAPIProvidersInitialized: Bool = false

  public init(
    proxy: String = "",
    lmStudio: LMStudioConfig = LMStudioConfig(),
    customAPIProviders: [CustomAPIProvider] = [],
    customAPIProvidersInitialized: Bool = false
  ) {
    self.proxy = proxy
    self.lmStudio = lmStudio
    self.customAPIProviders = customAPIProviders
    self.customAPIProvidersInitialized = customAPIProvidersInitialized
  }

  private enum CodingKeys: String, CodingKey {
    case proxy, lmStudio, customAPIProviders, customAPIProvidersInitialized
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.proxy = try container.decodeIfPresent(String.self, forKey: .proxy) ?? ""
    self.lmStudio = try container.decodeIfPresent(LMStudioConfig.self, forKey: .lmStudio) ?? LMStudioConfig()
    self.customAPIProviders = try container.decodeIfPresent([CustomAPIProvider].self, forKey: .customAPIProviders) ?? []
    self.customAPIProvidersInitialized = try container.decodeIfPresent(Bool.self, forKey: .customAPIProvidersInitialized) ?? false
  }

  public static func load() -> AccountConfig {
    AccountMigration.migrateFromLegacyClixIfNeeded()
    guard let data = try? Data(contentsOf: AccountPaths.configFile),
          let config = try? JSONDecoder().decode(AccountConfig.self, from: data) else {
      return AccountConfig()
    }
    return config
  }

  public func save() throws {
    try AccountPaths.ensure(AccountPaths.rootDir)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    try encoder.encode(self).write(to: AccountPaths.configFile, options: .atomic)
  }

  /// 生效的代理：HAIYIN_PROXY / CLIX_PROXY 环境变量优先（设为空字符串即关闭），否则读配置
  public static func effectiveProxy(
    env: [String: String] = ProcessInfo.processInfo.environment,
    config: AccountConfig = .load()
  ) -> String {
    if let override = env["HAIYIN_PROXY"] { return override.trimmingCharacters(in: .whitespaces) }
    if let override = env["CLIX_PROXY"] { return override.trimmingCharacters(in: .whitespaces) }
    return config.proxy.trimmingCharacters(in: .whitespaces)
  }

  public static func isValidProxy(_ value: String) -> Bool {
    guard let url = URL(string: value), let scheme = url.scheme?.lowercased(),
          ["http", "https", "socks5", "socks5h"].contains(scheme), url.host != nil else { return false }
    return true
  }

  /// 给子进程注入代理环境变量，并确保 localhost / 127.0.0.1 / ::1 不走代理
  public static func environment(
    base: [String: String] = ProcessInfo.processInfo.environment,
    proxy: String
  ) -> [String: String] {
    var env = base
    guard !proxy.isEmpty else { return env }
    for key in ["http_proxy", "https_proxy", "all_proxy", "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY"] {
      env[key] = proxy
    }
    var noProxy = (env["NO_PROXY"] ?? env["no_proxy"] ?? "")
      .split(separator: ",")
      .map { $0.trimmingCharacters(in: .whitespaces) }
      .filter { !$0.isEmpty }
    for host in ["localhost", "127.0.0.1", "::1"] where !noProxy.contains(host) {
      noProxy.append(host)
    }
    env["NO_PROXY"] = noProxy.joined(separator: ",")
    env["no_proxy"] = env["NO_PROXY"]
    return env
  }
}

// MARK: - 一次性平滑迁移（从 ~/.config/clix/ 迁入 ~/.haiyin/accounts/，不删旧目录、免重登）

public enum AccountMigration {
  private static let legacyDefaultProxy = "http://127.0.0.1:7890"
  private static let lock = NSLock()
  private static var checkedInProcess = false

  /// 仅当本机存在旧 ~/.config/clix 且使用默认 accounts 目录、尚未迁移过时执行一次。
  /// 若设置了 HAIYIN_ACCOUNTS_HOME（干净测试环境），跳过迁移，确保零污染。
  public static func migrateFromLegacyClixIfNeeded() {
    lock.lock()
    defer { lock.unlock() }
    if checkedInProcess { return }
    checkedInProcess = true

    if let custom = AccountPaths.env["HAIYIN_ACCOUNTS_HOME"], !custom.isEmpty { return }
    let fm = FileManager.default
    let legacy = AccountPaths.legacyClixDir
    guard fm.fileExists(atPath: legacy.path),
          !fm.fileExists(atPath: AccountPaths.migrationMarker.path) else { return }

    do {
      try AccountPaths.ensure(AccountPaths.rootDir)

      // 1. 迁移代理配置（若旧 clix 没有 config.json 说明站长用的是旧默认 7890，一并保留）
      if !fm.fileExists(atPath: AccountPaths.configFile.path) {
        let oldCfg = legacy.appendingPathComponent("config.json")
        if let data = try? Data(contentsOf: oldCfg),
           let decoded = try? JSONDecoder().decode(AccountConfig.self, from: data) {
          try decoded.save()
        } else {
          try AccountConfig(proxy: legacyDefaultProxy).save()
        }
      }

      // 2. 迁移 agy 元数据（钥匙串沿用兼容服务名 clix.agy，无需挪动 token）
      let oldAgyProfiles = legacy.appendingPathComponent("agy/profiles.json")
      let newAgyProfiles = AccountPaths.agyDir.appendingPathComponent("profiles.json")
      if fm.fileExists(atPath: oldAgyProfiles.path) && !fm.fileExists(atPath: newAgyProfiles.path) {
        try AccountPaths.ensure(AccountPaths.agyDir)
        try fm.copyItem(at: oldAgyProfiles, to: newAgyProfiles)
      }

      // 3. 迁移 Claude 多账号档案（只拷非符号链接的独立文件，并复制对应目录哈希的钥匙串凭据）
      let oldClaudeDir = legacy.appendingPathComponent("claude")
      if let names = try? fm.contentsOfDirectory(atPath: oldClaudeDir.path) {
        for name in names where AccountProfileName.isValid(name) {
          let src = oldClaudeDir.appendingPathComponent(name)
          guard AccountProfileLinks.isDirectory(src) else { continue }
          let dst = AccountPaths.claudeDir.appendingPathComponent(name)
          if !fm.fileExists(atPath: dst.path) {
            try copyStandaloneFiles(from: src, to: dst, skipSymlinks: true)
            _ = try? AccountProfileLinks.sync(main: ClaudeAccounts.mainHome, profile: dst, skip: ClaudeAccounts.perProfileEntries)
          }
          // 复制旧路径哈希对应的钥匙串凭据到新路径哈希名下，免重新登录
          let oldService = ClaudeAccounts.keychainService(configDir: src.path)
          let newService = ClaudeAccounts.keychainService(configDir: dst.path)
          if AccountKeychain.read(service: newService, account: nil) == nil,
             let raw = AccountKeychain.read(service: oldService, account: nil) {
            let user = NSUserName()
            try? AccountKeychain.write(service: newService, account: user.isEmpty ? "claude" : user, value: raw)
          }
        }
      }

      // 4. 迁移 Codex 多账号档案（复制独立 auth.json 等，重建共享链接，并复制 keyring 条目）
      let oldCodexDir = legacy.appendingPathComponent("codex")
      if let names = try? fm.contentsOfDirectory(atPath: oldCodexDir.path) {
        for name in names where AccountProfileName.isValid(name) {
          let src = oldCodexDir.appendingPathComponent(name)
          guard AccountProfileLinks.isDirectory(src) else { continue }
          let dst = AccountPaths.codexDir.appendingPathComponent(name)
          if !fm.fileExists(atPath: dst.path) {
            try copyStandaloneFiles(from: src, to: dst, skipSymlinks: true)
            _ = try? AccountProfileLinks.sync(main: CodexAccounts.mainHome, profile: dst, skip: CodexAccounts.perProfileEntries)
          }
          let oldAcc = CodexAccounts.keychainAccount(codexHome: src)
          let newAcc = CodexAccounts.keychainAccount(codexHome: dst)
          if AccountKeychain.read(service: CodexAccounts.keychainService, account: newAcc) == nil,
             let raw = AccountKeychain.read(service: CodexAccounts.keychainService, account: oldAcc) {
            try? AccountKeychain.write(service: CodexAccounts.keychainService, account: newAcc, value: raw)
          }
        }
      }

      try Data("migrated \(accountISOFormatter.string(from: Date()))\n".utf8)
        .write(to: AccountPaths.migrationMarker, options: .atomic)
    } catch {
      // 迁移失败不阻塞主流程
    }
  }

  private static func copyStandaloneFiles(from src: URL, to dst: URL, skipSymlinks: Bool) throws {
    let fm = FileManager.default
    try AccountPaths.ensure(dst)
    for name in (try? fm.contentsOfDirectory(atPath: src.path)) ?? [] {
      let item = src.appendingPathComponent(name)
      if skipSymlinks && AccountProfileLinks.isSymlink(item) { continue }
      // 跳过运行期 socket / lock / 临时目录
      if ["app-server-control", "app-server-daemon", "ipc", "tmp", ".tmp"].contains(name) { continue }
      let target = dst.appendingPathComponent(name)
      if !fm.fileExists(atPath: target.path) {
        try? fm.copyItem(at: item, to: target)
      }
    }
  }
}

// MARK: - 子进程与 exec

struct AccountProcResult {
  var status: Int32
  var stdout: Data
  var stderr: Data
  var timedOut = false
  var stdoutText: String { String(decoding: stdout, as: UTF8.self) }
  var stderrText: String { String(decoding: stderr, as: UTF8.self) }
}

@discardableResult
func accountRunProcess(
  _ path: String,
  _ args: [String],
  stdin: Data? = nil,
  env: [String: String]? = nil,
  timeout: TimeInterval = 30
) -> AccountProcResult {
  let proc = Process()
  proc.executableURL = URL(fileURLWithPath: path)
  proc.arguments = args
  if let env { proc.environment = env }
  let outPipe = Pipe(), errPipe = Pipe()
  proc.standardOutput = outPipe
  proc.standardError = errPipe
  let inPipe = stdin.map { _ in Pipe() }
  proc.standardInput = inPipe ?? FileHandle.nullDevice
  do {
    try proc.run()
  } catch {
    return AccountProcResult(status: -1, stdout: Data(), stderr: Data("\(error)".utf8))
  }
  if let inPipe, let stdin {
    inPipe.fileHandleForWriting.write(stdin)
    try? inPipe.fileHandleForWriting.close()
  }
  var out = Data(), err = Data()
  let group = DispatchGroup()
  group.enter()
  DispatchQueue.global().async { out = outPipe.fileHandleForReading.readDataToEndOfFile(); group.leave() }
  group.enter()
  DispatchQueue.global().async { err = errPipe.fileHandleForReading.readDataToEndOfFile(); group.leave() }
  let done = DispatchSemaphore(value: 0)
  proc.terminationHandler = { _ in done.signal() }
  var timedOut = false
  if done.wait(timeout: .now() + timeout) == .timedOut {
    timedOut = true
    proc.terminate()
    _ = done.wait(timeout: .now() + 1)
  }
  _ = group.wait(timeout: .now() + 2)
  return AccountProcResult(status: proc.terminationStatus, stdout: out, stderr: err, timedOut: timedOut)
}

func accountExecProgram(_ path: String, name: String, _ args: [String], env: [String: String]) -> Never {
  let argv: [UnsafeMutablePointer<CChar>?] = ([name] + args).map { strdup($0) } + [nil]
  let envp: [UnsafeMutablePointer<CChar>?] = env.map { strdup("\($0.key)=\($0.value)") } + [nil]
  execve(path, argv, envp)
  accountPrintErr("haiyin: 无法启动 \(path)：\(String(cString: strerror(errno)))")
  exit(127)
}

// MARK: - 钥匙串（通过 /usr/bin/security，ACL 与原生 CLI 一致，不弹多余授权框）

enum AccountKeychain {
  private static let tool = "/usr/bin/security"

  static func read(service: String, account: String?) -> String? {
    var args = ["find-generic-password", "-s", service]
    if let account { args += ["-a", account] }
    let r = accountRunProcess(tool, args + ["-w"], timeout: 10)
    guard r.status == 0 else { return nil }
    let value = r.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
    return value.isEmpty ? nil : value
  }

  static func write(service: String, account: String, value: String) throws {
    guard isSafe(service), isSafe(account), isSafe(value) else {
      throw AccountError("钥匙串写入内容含有不支持的字符")
    }
    let command = "add-generic-password -U -s '\(service)' -a '\(account)' -w '\(value)'\n"
    let r = accountRunProcess(tool, ["-i"], stdin: Data(command.utf8), timeout: 10)
    guard r.status == 0, read(service: service, account: account) == value else {
      throw AccountError("写入钥匙串失败（\(service)/\(account)）：\(String(decoding: r.stderr, as: UTF8.self))")
    }
  }

  static func delete(service: String, account: String?) {
    var args = ["delete-generic-password", "-s", service]
    if let account { args += ["-a", account] }
    accountRunProcess(tool, args, timeout: 10)
  }

  static func isSafe(_ text: String) -> Bool {
    !text.isEmpty && !text.contains { $0 == "'" || $0.isNewline }
  }
}

// MARK: - 文件锁与程序查找

enum AccountFileLock {
  static func withLock<T>(_ url: URL, _ body: () throws -> T) throws -> T {
    try AccountPaths.ensure(url.deletingLastPathComponent())
    let fd = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw AccountError("无法打开锁文件 \(url.path)") }
    defer { close(fd) }
    flock(fd, LOCK_EX)
    defer { flock(fd, LOCK_UN) }
    return try body()
  }
}

public enum AccountBinary {
  public static func find(
    _ name: String,
    override: String,
    fallbackOverride: String? = nil,
    env: [String: String] = ProcessInfo.processInfo.environment
  ) -> String? {
    let fm = FileManager.default
    if let path = env[override], !path.isEmpty {
      return fm.isExecutableFile(atPath: path) ? path : nil
    }
    if let fb = fallbackOverride, let path = env[fb], !path.isEmpty {
      return fm.isExecutableFile(atPath: path) ? path : nil
    }
    let selfPath = (Bundle.main.executablePath as NSString?)?.resolvingSymlinksInPath
    var dirs = (env["PATH"] ?? "").split(separator: ":").map(String.init)
    dirs += [AccountPaths.home.appendingPathComponent(".local/bin").path, "/opt/homebrew/bin", "/usr/local/bin"]
    for dir in dirs {
      let candidate = (dir as NSString).appendingPathComponent(name)
      guard fm.isExecutableFile(atPath: candidate) else { continue }
      if let selfPath, (candidate as NSString).resolvingSymlinksInPath == selfPath { continue }
      return candidate
    }
    return nil
  }

  public static func require(_ name: String, override: String, fallbackOverride: String? = nil) throws -> String {
    guard let path = find(name, override: override, fallbackOverride: fallbackOverride) else {
      throw AccountError("找不到 \(name)，请先安装它（或用环境变量 \(override) 指定路径）")
    }
    return path
  }
}

public enum AccountProfileName {
  static func random() -> String {
    "a-" + UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(12)
  }

  /// 创建新目录时独占地占用档案名，避免并行添加落到同一个目录。
  static func createDirectory(in parent: URL, tool: AccountTool, requested: String?, reserved: Set<String>) throws -> String {
    if let requested { try validate(requested, reserved: reserved) }
    try AccountPaths.ensure(parent)
    while true {
      let name = requested ?? random()
      let path = parent.appendingPathComponent(name).path
      if mkdir(path, 0o700) == 0 { return name }
      let code = errno
      guard code == EEXIST else {
        throw AccountError("无法创建 \(tool.rawValue) 账号档案：\(String(cString: strerror(code)))")
      }
      if requested != nil {
        throw AccountError("\(tool.rawValue) 档案已存在，可用 haiyin \(tool.rawValue) <邮箱或档案名> 启动")
      }
    }
  }

  public static func isValid(_ name: String) -> Bool {
    guard let first = name.first, first.isASCII, first.isLetter || first.isNumber,
          (1...32).contains(name.count) else { return false }
    return name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == ".") }
  }

  public static func validate(_ name: String, reserved: Set<String>) throws {
    guard isValid(name) else {
      throw AccountError("档案名只能用字母、数字、-、_、.，以字母或数字开头，最长 32 个字符：\(name)")
    }
    guard !reserved.contains(name.lowercased()) else {
      throw AccountError("\(name) 是保留名（会和原程序的子命令混淆），请换一个")
    }
  }
}

// MARK: - 档案共享链接（Claude / Codex 共用）

enum AccountProfileLinks {
  struct Result: Equatable {
    var linked: [String] = []
    var adopted: [String] = []
    var backedUp: [String] = []
  }

  @discardableResult
  static func sync(main: URL, profile: URL, skip: Set<String>, now: Date = Date()) throws -> Result {
    let fm = FileManager.default
    try AccountPaths.ensure(profile)
    var result = Result()
    let stamp: String = {
      let f = DateFormatter()
      f.dateFormat = "yyyyMMdd-HHmmss"
      return f.string(from: now)
    }()
    let backups = profile.appendingPathComponent("backups")

    func backup(_ item: URL) throws {
      try AccountPaths.ensure(backups)
      let dest = backups.appendingPathComponent("\(item.lastPathComponent).\(stamp)")
      if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
      try fm.moveItem(at: item, to: dest)
      result.backedUp.append(item.lastPathComponent)
    }

    for name in (try? fm.contentsOfDirectory(atPath: profile.path)) ?? [] where !skip.contains(name) {
      let item = profile.appendingPathComponent(name)
      if isSymlink(item) {
        let dest = try? fm.destinationOfSymbolicLink(atPath: item.path)
        if dest != main.appendingPathComponent(name).path || !fm.fileExists(atPath: main.appendingPathComponent(name).path) {
          try fm.removeItem(at: item)
        }
        continue
      }
      let target = main.appendingPathComponent(name)
      if !fm.fileExists(atPath: target.path) && !isSymlink(target) {
        try AccountPaths.ensure(main)
        try fm.moveItem(at: item, to: target)
        result.adopted.append(name)
        continue
      }
      let itemIsDir = isDirectory(item), targetIsDir = isDirectory(target)
      if itemIsDir && targetIsDir {
        try mergeDirectory(item, into: target)
        if ((try? fm.contentsOfDirectory(atPath: item.path)) ?? []).isEmpty {
          try fm.removeItem(at: item)
          result.adopted.append(name)
        } else {
          try backup(item)
        }
      } else if !itemIsDir && !targetIsDir, modified(item) > modified(target) {
        try AccountPaths.ensure(backups)
        let dest = backups.appendingPathComponent("\(name).main.\(stamp)")
        if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
        try fm.copyItem(at: target, to: dest)
        try Data(contentsOf: item).write(to: target, options: .atomic)
        try fm.removeItem(at: item)
        result.adopted.append(name)
      } else {
        try backup(item)
      }
    }

    for name in (try? fm.contentsOfDirectory(atPath: main.path)) ?? [] where !skip.contains(name) {
      let link = profile.appendingPathComponent(name)
      if isSymlink(link) || fm.fileExists(atPath: link.path) { continue }
      try fm.createSymbolicLink(at: link, withDestinationURL: main.appendingPathComponent(name))
      result.linked.append(name)
    }
    return result
  }

  static func mergeDirectory(_ source: URL, into target: URL) throws {
    let fm = FileManager.default
    for name in (try? fm.contentsOfDirectory(atPath: source.path)) ?? [] {
      let from = source.appendingPathComponent(name), to = target.appendingPathComponent(name)
      if !fm.fileExists(atPath: to.path) && !isSymlink(to) {
        try fm.moveItem(at: from, to: to)
      } else if isDirectory(from) && isDirectory(to) && !isSymlink(from) {
        try mergeDirectory(from, into: to)
        if ((try? fm.contentsOfDirectory(atPath: from.path)) ?? []).isEmpty {
          try fm.removeItem(at: from)
        }
      }
    }
  }

  static func isSymlink(_ url: URL) -> Bool {
    (try? FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType) == .typeSymbolicLink
  }

  static func isDirectory(_ url: URL) -> Bool {
    var isDir: ObjCBool = false
    return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
  }

  static func modified(_ url: URL) -> Date {
    ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date) ?? .distantPast
  }

  static func removeProfileDir(_ dir: URL) throws {
    let fm = FileManager.default
    for item in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] {
      let url = dir.appendingPathComponent(item)
      if isSymlink(url) { try fm.removeItem(at: url) }
    }
    try fm.removeItem(at: dir)
  }
}
