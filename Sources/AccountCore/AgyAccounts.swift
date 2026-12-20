import Darwin
import Foundation

/// agy（Antigravity CLI）多账号隔离与钥匙串切换。
/// 新写入统一存 `haiyin.agy`，读取与删除时兼容旧 `desk.agy` / `clix.agy` 钥匙串条目，站长已有 Google 账号零重登。
public enum AgyAccounts {
  public static let reservedNames: Set<String> = ["default", "usage", "login", "logout", "help", "version", "update"]

  public static var profilesFile: URL { AccountPaths.agyDir.appendingPathComponent("profiles.json") }
  public static var lockFile: URL { AccountPaths.agyDir.appendingPathComponent("keychain.lock") }
  public static var leaseFile: URL { AccountPaths.agyDir.appendingPathComponent("keychain.lease") }
  public static var watchLogFile: URL { AccountPaths.agyDir.appendingPathComponent("watch.log") }
  public static var agyLogDir: URL { AccountPaths.home.appendingPathComponent(".gemini/antigravity-cli/log") }
  /// 新版登录各档案的 session 标记备份
  static var sessionsDir: URL { AccountPaths.agyDir.appendingPathComponent("sessions") }
  /// 查额度轮流切号时，临时备份切号前的 session 标记
  static var sessionFlagBackup: URL { AccountPaths.agyDir.appendingPathComponent("session-flag.backup") }

  public static func binary() throws -> String {
    try AccountBinary.require("agy", override: "HAIYIN_AGY", fallbackOverride: "CLIX_AGY")
  }

  public static func environment() -> [String: String] {
    AccountConfig.environment(proxy: AccountConfig.effectiveProxy())
  }
}

// MARK: - Token 与钥匙串

/// agy 登录在钥匙串里的两种存法（T48）：
/// - `legacy`：1.5.30 之前，`svce=gemini / acct=antigravity`
/// - `unified`：1.5.30 起的新登录（unified OAuth），`svce=gemini / acct=antigravity-unified`，
///   同时在 `~/.gemini/` 下放一个 `antigravity-unified-session` 标记（agy 自己叫 session flag）。
enum AgyLoginKind: String, Codable, Equatable, Sendable {
  case legacy
  case unified

  var keychainAccount: String {
    switch self {
    case .legacy: return AgyKeychain.legacyAccount
    case .unified: return AgyKeychain.unifiedAccount
    }
  }

  var other: AgyLoginKind { self == .unified ? .legacy : .unified }
}

struct AgyToken: Equatable {
  let raw: String
  let refreshToken: String
  let expiry: Date?

  init?(raw: String) {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    let prefix = "go-keyring-base64:"
    let jsonData: Data?
    if trimmed.hasPrefix(prefix) {
      jsonData = Data(base64Encoded: String(trimmed.dropFirst(prefix.count)))
    } else {
      jsonData = Data(trimmed.utf8)
    }
    guard let jsonData,
          let root = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
          let token = Self.tokenObject(in: root),
          let refresh = token["refresh_token"] as? String else { return nil }
    self.raw = trimmed
    self.refreshToken = refresh
    self.expiry = (token["expiry"] as? String).flatMap(Self.parseDate)
  }

  /// 旧条目是 `{"token":{refresh_token,expiry,…},"auth_method",…}`；新条目按 agy 1.5.30 的结构也是同一个外壳，
  /// 为防新版把 token 再包一层，也认 `unified.token` / `unified` / 顶层。
  static func tokenObject(in root: [String: Any]) -> [String: Any]? {
    let unified = root["unified"] as? [String: Any]
    let candidates: [[String: Any]?] = [root["token"] as? [String: Any], unified?["token"] as? [String: Any], unified, root]
    for case let candidate? in candidates {
      if let refresh = candidate["refresh_token"] as? String, !refresh.isEmpty { return candidate }
    }
    return nil
  }

  var fingerprint: String { String(accountSha256Hex(refreshToken).prefix(24)) }

  static func parseDate(_ text: String) -> Date? {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let d = f.date(from: text) { return d }
    f.formatOptions = [.withInternetDateTime]
    return f.date(from: text)
  }
}

/// 钥匙串里当前的 agy 登录：哪一种存法 + 凭据
struct AgyLogin: Equatable {
  let kind: AgyLoginKind
  let token: AgyToken
}

enum AgyKeychain {
  static let service = "gemini"
  static let legacyAccount = "antigravity"
  static let unifiedAccount = "antigravity-unified"
  static let storeService = "haiyin.agy"
  static let fallbackStoreServices = ["desk.agy", "clix.agy"]

  /// 两种条目都在时以新版为准（agy 1.5.30 起登录只写新条目），新条目读不出 token 再退回旧条目。纯函数，便于单测。
  static func pick(unifiedRaw: String?, legacyRaw: String?) -> AgyLogin? {
    if let token = unifiedRaw.flatMap(AgyToken.init(raw:)) { return AgyLogin(kind: .unified, token: token) }
    if let token = legacyRaw.flatMap(AgyToken.init(raw:)) { return AgyLogin(kind: .legacy, token: token) }
    return nil
  }

  static func currentLogin() -> AgyLogin? {
    pick(
      unifiedRaw: AccountKeychain.read(service: service, account: unifiedAccount),
      legacyRaw: AccountKeychain.read(service: service, account: legacyAccount)
    )
  }

  static func current() -> AgyToken? { currentLogin()?.token }

  /// 切号：写进这种存法对应的条目，另一种条目删掉，避免 agy 读到别的账号。
  /// 新版登录还要把该档案保存的 session 标记放回 `~/.gemini/`；旧版登录则拿掉标记，让 agy 回到旧条目。
  static func write(_ raw: String, kind: AgyLoginKind, sessionFlag: URL?) throws {
    try AccountKeychain.write(service: service, account: kind.keychainAccount, value: raw)
    AccountKeychain.delete(service: service, account: kind.other.keychainAccount)
    switch kind {
    case .unified:
      if let sessionFlag, AgySessionFlag.exists(sessionFlag) {
        try AgySessionFlag.mirror(from: sessionFlag, to: AgySessionFlag.live)
      }
    case .legacy:
      AgySessionFlag.remove(AgySessionFlag.live)
    }
  }

  /// 新旧两种条目和 session 标记一起清（等同于 agy 自己退出登录）
  static func clear() {
    AccountKeychain.delete(service: service, account: unifiedAccount)
    AccountKeychain.delete(service: service, account: legacyAccount)
    AgySessionFlag.remove(AgySessionFlag.live)
  }

  /// 原样记下钥匙串两种条目 + session 标记，查额度轮流切号后再原样放回
  struct Snapshot {
    let unifiedRaw: String?
    let legacyRaw: String?
    let sessionFlagBackup: URL

    var login: AgyLogin? { AgyKeychain.pick(unifiedRaw: unifiedRaw, legacyRaw: legacyRaw) }
  }

  static func snapshot() throws -> Snapshot {
    let backup = AgyAccounts.sessionFlagBackup
    try AgySessionFlag.mirror(from: AgySessionFlag.live, to: backup)
    return Snapshot(
      unifiedRaw: AccountKeychain.read(service: service, account: unifiedAccount),
      legacyRaw: AccountKeychain.read(service: service, account: legacyAccount),
      sessionFlagBackup: backup
    )
  }

  static func restore(_ snapshot: Snapshot) {
    for (account, raw) in [(unifiedAccount, snapshot.unifiedRaw), (legacyAccount, snapshot.legacyRaw)] {
      if let raw, (try? AccountKeychain.write(service: service, account: account, value: raw)) != nil { continue }
      AccountKeychain.delete(service: service, account: account)
    }
    try? AgySessionFlag.mirror(from: snapshot.sessionFlagBackup, to: AgySessionFlag.live)
    AgySessionFlag.remove(snapshot.sessionFlagBackup)
  }
}

/// `~/.gemini/antigravity-unified-session`：agy 新版登录的 session 标记。内容不读不打印，只整份复制。
/// 每个新版登录的档案存一份在 `~/.haiyin/accounts/agy/sessions/<档案名>`，切号时放回。
enum AgySessionFlag {
  static let fileName = "antigravity-unified-session"

  static var live: URL { AccountPaths.home.appendingPathComponent(".gemini").appendingPathComponent(fileName) }

  static func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

  static func remove(_ url: URL) {
    guard exists(url) else { return }
    try? FileManager.default.removeItem(at: url)
  }

  /// 让 `destination` 和 `source` 一模一样：source 在就整份复制（文件或目录都行），不在就把 destination 也拿掉。
  static func mirror(from source: URL, to destination: URL) throws {
    let fm = FileManager.default
    guard exists(source) else {
      remove(destination)
      return
    }
    try AccountPaths.ensure(destination.deletingLastPathComponent())
    let staging = destination.deletingLastPathComponent()
      .appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).tmp")
    do {
      try fm.copyItem(at: source, to: staging)
      if exists(destination) {
        _ = try fm.replaceItemAt(destination, withItemAt: staging)
      } else {
        try fm.moveItem(at: staging, to: destination)
      }
    } catch {
      try? fm.removeItem(at: staging)
      throw AccountError("复制 agy 登录标记失败（\(destination.path)）：\(error.localizedDescription)")
    }
  }
  /// 判断目标文件与备份内容是否完全一致（用于同号免重复覆写，减少对运行中 agy 的干扰）
  static func contentsEqual(_ a: URL, _ b: URL) -> Bool {
    let fm = FileManager.default
    guard fm.fileExists(atPath: a.path), fm.fileExists(atPath: b.path) else { return false }
    var aIsDir: ObjCBool = false
    var bIsDir: ObjCBool = false
    guard fm.fileExists(atPath: a.path, isDirectory: &aIsDir),
          fm.fileExists(atPath: b.path, isDirectory: &bIsDir),
          aIsDir.boolValue == bIsDir.boolValue else { return false }
    if !aIsDir.boolValue {
      return (try? Data(contentsOf: a)) == (try? Data(contentsOf: b))
    }
    guard let aNames = try? fm.contentsOfDirectory(atPath: a.path).sorted(),
          let bNames = try? fm.contentsOfDirectory(atPath: b.path).sorted(),
          aNames == bNames else { return false }
    return aNames.allSatisfy { name in
      contentsEqual(a.appendingPathComponent(name), b.appendingPathComponent(name))
    }
  }
}

enum AgyKeychainLock {
  /// 切号保护租约：覆盖 agy 冷启动 + 读钥匙串认证 + 实验开关刷新（3 秒超时），
  /// 避免连开不同账号时后一个进程提前覆写钥匙串和 session 标记。
  static let launchLease: TimeInterval = 6

  struct Lease: Equatable {
    var until: Date
    var owner: String?
  }

  static func parseLease(_ text: String) -> Lease {
    let lines = text.split(whereSeparator: \.isNewline).map {
      $0.trimmingCharacters(in: .whitespacesAndNewlines)
    }.filter { !$0.isEmpty }
    guard let first = lines.first, let value = Double(first) else {
      return Lease(until: .distantPast, owner: nil)
    }
    let owner = lines.count >= 2 && !lines[1].isEmpty ? lines[1] : nil
    return Lease(until: Date(timeIntervalSince1970: value), owner: owner)
  }

  static func formatLease(until: Date, owner: String?) -> String {
    let ts = String(until.timeIntervalSince1970)
    guard let owner = owner?.trimmingCharacters(in: .whitespacesAndNewlines), !owner.isEmpty else {
      return ts
    }
    return "\(ts)\n\(owner)"
  }

  /// 同账号连开无需互相死等租约；不同账号或排他操作（owner == nil）必须等上一个租约到期。
  static func shouldWait(lease: Lease, forOwner owner: String?, now: Date = Date()) -> Bool {
    guard lease.until > now else { return false }
    if let owner, !owner.isEmpty, lease.owner == owner {
      return false
    }
    return true
  }

  static func withLock<T>(forOwner owner: String? = nil, _ body: () throws -> T) throws -> T {
    try AccountPaths.ensure(AccountPaths.agyDir)
    let fd = open(AgyAccounts.lockFile.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw AccountError("无法打开锁文件 \(AgyAccounts.lockFile.path)") }
    defer { close(fd) }
    var warned = false
    let started = Date()
    while true {
      flock(fd, LOCK_EX)
      if !shouldWait(lease: currentLease(), forOwner: owner) { break }
      flock(fd, LOCK_UN)
      if !warned, Date().timeIntervalSince(started) > 0.5 {
        accountPrintErr("haiyin: 等待另一个账号操作完成…")
        warned = true
      }
      usleep(100_000)
    }
    defer { flock(fd, LOCK_UN) }
    return try body()
  }

  static func setLease(_ seconds: TimeInterval, owner: String? = nil) {
    let until = Date().addingTimeInterval(seconds)
    let payload = formatLease(until: until, owner: owner)
    try? Data(payload.utf8).write(to: AgyAccounts.leaseFile, options: .atomic)
  }

  private static func currentLease() -> Lease {
    guard let text = try? String(contentsOf: AgyAccounts.leaseFile, encoding: .utf8) else {
      return Lease(until: .distantPast, owner: nil)
    }
    return parseLease(text)
  }
}

// MARK: - 档案元数据与仓库

public struct AgyProfile: Codable, Equatable, Sendable {
  public var name: String
  public var email: String?
  public var fingerprint: String
  public var savedAt: Date
  public var updatedAt: Date
  /// 存的是哪种登录（T48）。老档案没有这一项，按旧版 `antigravity` 条目处理。
  var login: AgyLoginKind? = nil

  var loginKind: AgyLoginKind { login ?? .legacy }
}

public struct AgyProfileStore: Codable, Equatable, Sendable {
  public var profiles: [AgyProfile] = []

  public static func load(from url: URL = AgyAccounts.profilesFile) -> AgyProfileStore {
    AccountMigration.migrateFromLegacyClixIfNeeded()
    guard let data = try? Data(contentsOf: url) else { return AgyProfileStore() }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return (try? decoder.decode(AgyProfileStore.self, from: data)) ?? AgyProfileStore()
  }

  public func save(to url: URL = AgyAccounts.profilesFile) throws {
    try AccountPaths.ensure(url.deletingLastPathComponent())
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    try encoder.encode(self).write(to: url, options: .atomic)
  }

  public func profile(named name: String) -> AgyProfile? { profiles.first { $0.name == name } }
  public func profile(fingerprint: String) -> AgyProfile? { profiles.first { $0.fingerprint == fingerprint } }
  public func profile(email: String) -> AgyProfile? {
    profiles.first { $0.email?.caseInsensitiveCompare(email) == .orderedSame }
  }

  mutating func upsert(_ profile: AgyProfile) {
    if let i = profiles.firstIndex(where: { $0.name == profile.name }) {
      profiles[i] = profile
    } else {
      profiles.append(profile)
    }
  }

  mutating func remove(named name: String) {
    profiles.removeAll { $0.name == name }
  }

  func newName() -> String {
    var name = AccountProfileName.random()
    while profile(named: name) != nil { name = AccountProfileName.random() }
    return name
  }
}

enum AgyVault {
  /// 优先读 `haiyin.agy`，找不到自动兼容读旧 `desk.agy` / `clix.agy`（站长老账号零重登）
  static func token(for name: String) -> AgyToken? {
    for service in [AgyKeychain.storeService] + AgyKeychain.fallbackStoreServices {
      if let raw = AccountKeychain.read(service: service, account: name),
         let tok = AgyToken(raw: raw) {
        return tok
      }
    }
    return nil
  }

  /// 档案名做文件名前已经过 `AccountProfileName.validate`；这里再兜底一次，不让 `/`、`..` 跑出目录
  static func sessionFlag(for name: String) -> URL {
    let safe = name.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "..", with: "_")
    return AgyAccounts.sessionsDir.appendingPathComponent(safe)
  }

  static func save(name: String, login: AgyLogin, email: String?, store: inout AgyProfileStore) throws {
    try AccountKeychain.write(service: AgyKeychain.storeService, account: name, value: login.token.raw)
    syncSessionFlag(name: name, kind: login.kind)
    let now = Date()
    let previous = store.profile(named: name)
    store.upsert(AgyProfile(
      name: name,
      email: email?.lowercased() ?? previous?.email,
      fingerprint: login.token.fingerprint,
      savedAt: previous?.savedAt ?? now,
      updatedAt: now,
      login: login.kind
    ))
    try store.save()
  }

  /// 新版登录：把 `~/.gemini/antigravity-unified-session` 复制一份给这个档案（agy 稍后才写标记时，下次同步会补上）；
  /// 旧版登录：用不着标记，删掉这个档案的旧备份。
  static func syncSessionFlag(name: String, kind: AgyLoginKind) {
    let saved = sessionFlag(for: name)
    switch kind {
    case .unified:
      if AgySessionFlag.exists(AgySessionFlag.live) { try? AgySessionFlag.mirror(from: AgySessionFlag.live, to: saved) }
    case .legacy:
      AgySessionFlag.remove(saved)
    }
  }

  static func remove(name: String, store: inout AgyProfileStore) throws {
    for service in [AgyKeychain.storeService] + AgyKeychain.fallbackStoreServices {
      AccountKeychain.delete(service: service, account: name)
    }
    AgySessionFlag.remove(sessionFlag(for: name))
    store.remove(named: name)
    try store.save()
  }

  /// 把钥匙串里当前登录（agy 刷新过的 token）写回对应档案
  static func writeLogin(for profile: AgyProfile, token: AgyToken) throws {
    try AgyKeychain.write(token.raw, kind: profile.loginKind, sessionFlag: sessionFlag(for: profile.name))
  }

  /// 当前钥匙串和 session 标记已经就是目标档案，跳过无意义的重复覆写，避免干扰同号已启动的 agy。
  static func isAlreadyActive(profile: AgyProfile, token: AgyToken, current: AgyLogin?) -> Bool {
    guard let current, current.kind == profile.loginKind, current.token.raw == token.raw else {
      return false
    }
    switch profile.loginKind {
    case .legacy:
      return !AgySessionFlag.exists(AgySessionFlag.live)
    case .unified:
      let saved = sessionFlag(for: profile.name)
      guard AgySessionFlag.exists(saved) else { return true }
      return AgySessionFlag.contentsEqual(AgySessionFlag.live, saved)
    }
  }

  @discardableResult
  static func syncBack(current: AgyLogin? = AgyKeychain.currentLogin(), store: inout AgyProfileStore) -> String? {
    guard let current, let profile = store.profile(fingerprint: current.token.fingerprint) else { return nil }
    if current.kind == .unified { syncSessionFlag(name: profile.name, kind: .unified) }
    let saved = token(for: profile.name)
    let kindChanged = profile.loginKind != current.kind
    guard saved?.raw != current.token.raw || kindChanged,
          kindChanged || (current.token.expiry ?? .distantPast) >= (saved?.expiry ?? .distantPast) else { return nil }
    try? save(name: profile.name, login: current, email: profile.email, store: &store)
    return profile.name
  }
}

// MARK: - 日志解析

enum AgyLog {
  static func authenticatedEmail(in text: String) -> String? {
    var found: String?
    for marker in ["applyAuthResult: email=", "authenticated successfully as "] {
      var searchRange = text.startIndex..<text.endIndex
      while let range = text.range(of: marker, range: searchRange) {
        let tail = text[range.upperBound...]
        let end = tail.firstIndex { $0 == "," || $0.isWhitespace } ?? tail.endIndex
        let email = String(tail[..<end]).lowercased()
        if email.contains("@") { found = email }
        searchRange = end..<text.endIndex
      }
      if found != nil { return found }
    }
    return found
  }

  static func interactiveLoginEmail(in text: String) -> String? {
    guard text.contains("interactive auth completed") || text.contains("consumerOAuth: authenticated successfully") else {
      return nil
    }
    var found: String?
    let marker = "consumerOAuth: authenticated successfully as "
    var searchRange = text.startIndex..<text.endIndex
    while let range = text.range(of: marker, range: searchRange) {
      let tail = text[range.upperBound...]
      let end = tail.firstIndex { $0 == "," || $0.isWhitespace } ?? tail.endIndex
      found = String(tail[..<end]).lowercased()
      searchRange = end..<text.endIndex
    }
    return found
  }
}

// MARK: - 命令实现

extension AgyAccounts {
  public static func listProfiles(checkKeychain: Bool = false) -> (profiles: [AccountProfileInfo], currentKeychainName: String?, hasUnsavedLogin: Bool) {
    var store = AgyProfileStore.load()
    let current = checkKeychain ? AgyKeychain.currentLogin() : nil
    if let current {
      AgyVault.syncBack(current: current, store: &store)
    }
    let currentName = current.flatMap { store.profile(fingerprint: $0.token.fingerprint)?.name }
    let unsaved = current != nil && currentName == nil
    return (profileInfos(in: store, currentName: currentName), currentName, unsaved)
  }

  private static func profileInfos(in store: AgyProfileStore, currentName: String?) -> [AccountProfileInfo] {
    store.profiles.map { p in
      AccountProfileInfo(
        tool: .agy,
        name: p.name,
        email: p.email,
        isDefault: false,
        isCurrent: p.name == currentName,
        updatedAt: p.updatedAt
      )
    }
  }

  static func selectionProfiles(in store: AgyProfileStore = .load()) -> [AccountProfileInfo] {
    AccountManager.withCachedIdentity(profileInfos(in: store, currentName: nil), usage: AccountUsageCache.load(.agy))
  }

  public static func launch(_ args: [String]) throws -> Never {
    AccountMigration.migrateFromLegacyClixIfNeeded()
    let agy = try binary()
    let env = environment()
    var store = AgyProfileStore.load()
    guard let matched = try AccountManager.launchProfile(args.first, tool: .agy, profiles: selectionProfiles(in: store)) else {
      let launchArgs = WorkspaceTrust.agyLaunchArgs(args, profile: nil, env: env)
      accountExecProgram(agy, name: "agy", launchArgs, env: env)
    }
    let name = matched.name
    guard let token = AgyVault.token(for: name) else {
      throw AccountError("\(matched.loginEmail ?? "未登录") 的登录凭据不可用，请用 haiyin account add agy 重新登录")
    }
    try AgyKeychainLock.withLock(forOwner: name) {
      let current = AgyKeychain.currentLogin()
      AgyVault.syncBack(current: current, store: &store)
      let latest = AgyVault.token(for: name) ?? token
      let profile = store.profile(named: name) ?? AgyProfile(
        name: name, email: nil, fingerprint: latest.fingerprint, savedAt: Date(), updatedAt: Date()
      )
      if !AgyVault.isAlreadyActive(profile: profile, token: latest, current: current) {
        try AgyVault.writeLogin(for: profile, token: latest)
      }
      AgyKeychainLock.setLease(AgyKeychainLock.launchLease, owner: name)
    }
    let launchArgs = WorkspaceTrust.agyLaunchArgs(Array(args.dropFirst()), profile: name, env: env)
    accountExecProgram(agy, name: "agy", launchArgs, env: env)
  }

  /// 支持精确档案名，也兼容老配置里的简称（如 ali → alice、rob → robert、dev → developer）
  public static func resolveProfile(_ raw: String, in store: AgyProfileStore? = nil) -> AgyProfile? {
    let s = store ?? AgyProfileStore.load()
    guard let match = try? AccountProfileInfo.find(raw, in: selectionProfiles(in: s), allowAgyShorthand: true) else { return nil }
    return s.profile(named: match.name)
  }

  public static func add(_ requested: String?, rest: [String]) throws -> Never {
    AccountMigration.migrateFromLegacyClixIfNeeded()
    if let requested { try AccountProfileName.validate(requested, reserved: reservedNames) }
    let agy = try binary()
    let env = environment()
    let launchedAt = Date()
    let name = try AgyKeychainLock.withLock {
      var store = AgyProfileStore.load()
      let name = requested ?? store.newName()
      if store.profile(named: name) != nil {
        throw AccountError("agy 档案已存在，可用 haiyin agy <邮箱或档案名> 启动")
      }
      if let current = AgyKeychain.currentLogin() {
        if store.profile(fingerprint: current.token.fingerprint) == nil {
          accountPrintErr("haiyin: 钥匙串里当前的 agy 登录还没保存，先备份…")
          let probe = AgyUsageCollector.probeCurrent(agy: agy, env: env)
          if probe.email.flatMap(store.profile(email:)) == nil {
            try AgyVault.save(name: store.newName(), login: current, email: probe.email, store: &store)
            accountPrintErr("haiyin: 已备份当前登录（\(probe.email ?? "未能识别邮箱")）")
          }
        } else {
          AgyVault.syncBack(current: current, store: &store)
        }
      }
      AgyKeychain.clear()
      AgyKeychainLock.setLease(AgyKeychainLock.launchLease)
      return name
    }
    spawnWatcher(name: name, launchedAt: launchedAt, replace: false)
    accountPrintErr("haiyin: 请在浏览器里登录要添加的 Google 账号。登录完成后会自动保存。")
    accountPrintErr("haiyin: 如果没有自动保存，退出前可在另一个终端执行 haiyin account save agy \(name)")
    accountExecProgram(agy, name: "agy", rest, env: env)
  }

  /// 登录新 agy 账号或重新登录已有档案（profileName 为 nil 时走添加流程）
  public static func login(_ profileName: String?, rest: [String]) throws -> Never {
    let trimmed = profileName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if trimmed.isEmpty || trimmed == "default" {
      try add(nil, rest: rest)
    }
    AccountMigration.migrateFromLegacyClixIfNeeded()
    let agy = try binary()
    let env = environment()
    let launchedAt = Date()
    let targetName: String = try AgyKeychainLock.withLock {
      var store = AgyProfileStore.load()
      guard let matched = resolveProfile(trimmed, in: store) else {
        throw AccountError("找不到指定的 agy 账号档案：\(trimmed)")
      }
      if let current = AgyKeychain.currentLogin() {
        AgyVault.syncBack(current: current, store: &store)
      }
      AgyKeychain.clear()
      AgyKeychainLock.setLease(AgyKeychainLock.launchLease)
      return matched.name
    }
    spawnWatcher(name: targetName, launchedAt: launchedAt, replace: true)
    accountPrintErr("haiyin: 正在重新登录 agy 账号（\(targetName)），请在浏览器里完成授权，完成后会自动更新凭据。")
    accountExecProgram(agy, name: "agy", rest, env: env)
  }

  public static func save(name: String, force: Bool) throws -> String? {
    AccountMigration.migrateFromLegacyClixIfNeeded()
    try AccountProfileName.validate(name, reserved: reservedNames)
    let agy = try binary()
    var store = AgyProfileStore.load()
    if store.profile(named: name) != nil, !force {
      throw AccountError("\(name) 已存在，覆盖请加 --force")
    }
    var detectedEmail: String?
    try AgyKeychainLock.withLock {
      guard let login = AgyKeychain.currentLogin() else {
        throw AccountError("钥匙串里没有 agy 的登录信息，请先在 agy 里登录")
      }
      if let other = store.profile(fingerprint: login.token.fingerprint), other.name != name {
        throw AccountError("这个登录已经保存为 \(other.name)\(other.email.map { "（\($0)）" } ?? "")")
      }
      accountPrintErr("haiyin: 正在识别账号邮箱…")
      let probe = AgyUsageCollector.probeCurrent(agy: agy, env: environment())
      if let email = probe.email, let other = store.profile(email: email), other.name != name {
        throw AccountError("\(email) 已经保存为 \(other.name)")
      }
      try AgyVault.save(name: name, login: login, email: probe.email, store: &store)
      detectedEmail = probe.email
    }
    return detectedEmail
  }

  /// 钥匙串里当前有没有 agy 登录（新旧两种条目任一可解析）
  public static func isMainLoggedIn() -> Bool { AgyKeychain.currentLogin() != nil }

  /// 退出 agy 当前登录：先把钥匙串里的最新凭据同步回已保存的档案（不丢附加账号），再清新旧两种条目与 session 标记，
  /// 等同于 `agy logout`。已保存的档案保留，之后 `haiyin agy <账号>` 启动会自动切回。
  public static func logoutMain() throws {
    AccountMigration.migrateFromLegacyClixIfNeeded()
    try AgyKeychainLock.withLock {
      var store = AgyProfileStore.load()
      if let current = AgyKeychain.currentLogin() {
        AgyVault.syncBack(current: current, store: &store)
      }
      AgyKeychain.clear()
    }
  }

  public static func remove(_ name: String) throws {
    AccountMigration.migrateFromLegacyClixIfNeeded()
    var store = AgyProfileStore.load()
    guard store.profile(named: name) != nil else {
      throw AccountError("没有名为 \(name) 的 agy 档案")
    }
    try AgyVault.remove(name: name, store: &store)
  }

  public static func watchSave(_ args: [String]) -> Int32 {
    setsid()
    signal(SIGHUP, SIG_IGN)
    signal(SIGINT, SIG_IGN)
    guard args.count >= 2, let ts = Double(args[1]) else { return 2 }
    let name = args[0]
    let launchedAt = Date(timeIntervalSince1970: ts)
    let replace = args.dropFirst(2).contains("--replace")
    let deadline = launchedAt.addingTimeInterval(15 * 60)
    guard let agy = try? binary() else { watchLog("\(name): 找不到 agy"); return 1 }
    let env = environment()
    watchLog("\(name): 等待浏览器登录\(replace ? "（重登覆盖）" : "")")

    while Date() < deadline {
      sleep(2)
      var store = AgyProfileStore.load()
      if !replace, store.profile(named: name) != nil { watchLog("\(name): 已存在，结束"); return 0 }
      guard let current = AgyKeychain.currentLogin() else { continue }
      if !replace, store.profile(fingerprint: current.token.fingerprint) != nil { continue }
      if replace, let existing = store.profile(named: name), existing.fingerprint == current.token.fingerprint { continue }
      let loginEmail = interactiveLoginEmail(since: launchedAt)
      let saved: Bool = (try? AgyKeychainLock.withLock { () -> Bool in
        guard let login = AgyKeychain.currentLogin(), login == current else { return false }
        let probe = AgyUsageCollector.probeCurrent(agy: agy, env: env)
        guard let email = probe.email else { return false }
        if let loginEmail, loginEmail != email { return false }
        if !replace, let other = store.profile(email: email) {
          watchLog("\(name): \(email) 已保存为 \(other.name)，不重复保存")
          return true
        }
        try AgyVault.save(name: name, login: login, email: email, store: &store)
        watchLog("\(name): 已保存 \(email)（\(login.kind == .unified ? "新版登录" : "旧版登录")）")
        return true
      }) ?? false
      if saved { return 0 }
    }
    watchLog("\(name): 15 分钟内未检测到登录，放弃")
    return 1
  }

  private static func spawnWatcher(name: String, launchedAt: Date, replace: Bool) {
    guard let selfPath = Bundle.main.executablePath else { return }
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: selfPath)
    var watchArgs = ["_agy-watch-save", name, String(launchedAt.timeIntervalSince1970)]
    if replace { watchArgs.append("--replace") }
    proc.arguments = watchArgs
    proc.environment = ProcessInfo.processInfo.environment
    proc.standardInput = FileHandle.nullDevice
    proc.standardOutput = FileHandle.nullDevice
    proc.standardError = FileHandle.nullDevice
    try? proc.run()
  }

  private static func watchLog(_ message: String) {
    let line = "\(accountISOFormatter.string(from: Date())) \(message)\n"
    if let handle = try? FileHandle(forWritingTo: watchLogFile) {
      handle.seekToEndOfFile()
      handle.write(Data(line.utf8))
      try? handle.close()
    } else {
      try? Data(line.utf8).write(to: watchLogFile)
    }
  }

  private static func interactiveLoginEmail(since launchedAt: Date) -> String? {
    let keys: Set<URLResourceKey> = [.creationDateKey]
    guard let files = try? FileManager.default.contentsOfDirectory(
      at: agyLogDir,
      includingPropertiesForKeys: Array(keys)
    ) else { return nil }
    for file in files where file.lastPathComponent.hasPrefix("cli-") && file.pathExtension == "log" {
      guard let values = try? file.resourceValues(forKeys: keys),
            let created = values.creationDate, created >= launchedAt.addingTimeInterval(-2),
            let text = try? String(contentsOf: file, encoding: .utf8),
            let email = AgyLog.interactiveLoginEmail(in: text) else { continue }
      return email
    }
    return nil
  }
}
