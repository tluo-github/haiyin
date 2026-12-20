import Foundation

struct AccountUsageRateLimit {
  static let backoff: [TimeInterval] = [300, 600, 1_200, 2_400, 3_600]
  let retryAfter: Date?

  init(_ header: String?, now: Date = Date()) {
    retryAfter = header.flatMap { Self.parseRetryAfter($0, now: now) }
  }

  private static func parseRetryAfter(_ header: String, now: Date) -> Date? {
    let value = header.trimmingCharacters(in: .whitespacesAndNewlines)
    if let seconds = Int(value), seconds >= 0 {
      return now.addingTimeInterval(TimeInterval(seconds))
    }
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    for format in ["EEE, dd MMM yyyy HH:mm:ss zzz", "EEEE, dd-MMM-yy HH:mm:ss zzz", "EEE MMM d HH:mm:ss yyyy"] {
      formatter.dateFormat = format
      if let date = formatter.date(from: value) { return date }
    }
    return nil
  }
}

enum AccountUsageCache {
  static let minimumInterval: TimeInterval = 60

  private static func file(_ tool: AccountTool) -> URL {
    AccountPaths.rootDir.appendingPathComponent("usage-\(tool.rawValue).json")
  }

  static func load(_ tool: AccountTool) -> ToolUsageReport? {
    guard let data = try? Data(contentsOf: file(tool)),
          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
    return ToolUsageReport(json: object)
  }

  /// 退出登录后把这个号从额度缓存里拿掉，左栏 / 设置不再显示旧额度和旧邮箱
  static func removeAccount(_ profile: String, tool: AccountTool) {
    guard var report = load(tool), report.accounts.contains(where: { $0.profile == profile }) else { return }
    report.accounts.removeAll { $0.profile == profile }
    try? save(report, tool: tool)
  }

  static func save(_ report: ToolUsageReport, tool: AccountTool) throws {
    var json = report.json(tool: tool)
    json["accounts"] = report.accounts.map { account in
      var item = account.json()
      var throttle: [String: Any] = ["rate_limit_count": account.rateLimitCount]
      throttle["checked_at"] = account.checkedAt.map(accountISOFormatter.string(from:))
      throttle["last_attempt_at"] = account.lastAttemptAt.map(accountISOFormatter.string(from:))
      item["_throttle"] = throttle
      return item
    }
    let data = try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
    try data.write(to: file(tool), options: .atomic)
  }

  static func report(
    _ tool: AccountTool,
    maxAge: TimeInterval,
    profiles: () -> [String],
    collect: ([String], AccountUsageAttempts) throws -> ToolUsageReport
  ) throws -> ToolUsageReport {
    let lock = AccountPaths.rootDir.appendingPathComponent("usage-\(tool.rawValue).lock")
    return try AccountFileLock.withLock(lock) {
      var seen = Set<String>()
      let names = profiles().filter { seen.insert($0).inserted }
      let cached = load(tool)
      let now = Date()
      var accounts = Dictionary((cached?.accounts ?? []).map { ($0.profile, $0) }, uniquingKeysWith: { first, _ in first })
      let pending = names.filter { name in
        guard let account = accounts[name] else { return true }
        if now < account.nextFetchAfter { return false }
        guard maxAge > 0, let checkedAt = account.checkedAt else { return true }
        return now.timeIntervalSince(checkedAt) >= max(maxAge, minimumInterval)
      }
      var report = ToolUsageReport(generatedAt: cached?.generatedAt ?? now, keychainProfile: cached?.keychainProfile,
                                   accounts: names.compactMap { accounts[$0] })
      if !pending.isEmpty {
        let attempts = AccountUsageAttempts(tool: tool, snapshot: report)
        let fresh: ToolUsageReport
        if ProcessInfo.processInfo.environment["HAIYIN_USAGE_FAKE_STATUS"] == "429" {
          fresh = ToolUsageReport(keychainProfile: report.keychainProfile, accounts: try pending.map { name in
            try attempts.start(name)
            var account = AccountUsage(profile: name, error: "请求太频繁（HTTP 429），稍后再试")
            account.rateLimit = AccountUsageRateLimit(ProcessInfo.processInfo.environment["HAIYIN_USAGE_FAKE_RETRY_AFTER"])
            return account
          })
        } else {
          fresh = try collect(pending, attempts)
        }
        for account in fresh.accounts {
          accounts[account.profile] = updated(account, previous: accounts[account.profile],
                                              attemptedAt: attempts.lastAttempt(for: account.profile))
        }
        report = ToolUsageReport(generatedAt: fresh.generatedAt, keychainProfile: fresh.keychainProfile,
                                 accounts: names.compactMap { accounts[$0] })
      }
      if !pending.isEmpty || cached?.accounts.map(\.profile) != names {
        try save(report, tool: tool)
      }
      return report
    }
  }

  private static func updated(_ item: AccountUsage, previous: AccountUsage?, attemptedAt: Date?) -> AccountUsage {
    var result = item
    result.checkedAt = Date()
    result.lastAttemptAt = attemptedAt ?? previous?.lastAttemptAt
    if item.usage == nil {
      let sameAccount = item.email == nil || previous?.email == nil || item.email == previous?.email
      let old = sameAccount ? previous : nil
      result.usage = old?.usage
      result.observedAt = old?.observedAt
      result.email = old?.email ?? item.email
      result.plan = old?.plan ?? item.plan
      let backoff = AccountUsageRateLimit.backoff
      result.rateLimitCount = min(max(old?.rateLimitCount ?? 0, 0), backoff.count)
      if let rateLimit = item.rateLimit {
        result.rateLimitCount = min(result.rateLimitCount + 1, backoff.count)
        let delay = backoff[result.rateLimitCount - 1]
        let until = rateLimit.retryAfter ?? Date().addingTimeInterval(delay)
        result.cooldownUntil = roundUpToSecond(until)
      }
    }
    return result
  }

  static func roundUpToSecond(_ date: Date) -> Date {
    Date(timeIntervalSince1970: ceil(date.timeIntervalSince1970))
  }
}

// 工具级文件锁由调用方持有。这里再保护同一进程中并发写入的档案。
final class AccountUsageAttempts: @unchecked Sendable {
  private let tool: AccountTool
  private let lock = NSLock()
  private var snapshot: ToolUsageReport

  init(tool: AccountTool, snapshot: ToolUsageReport) {
    self.tool = tool
    self.snapshot = snapshot
  }

  func start(_ profile: String) throws {
    lock.lock()
    defer { lock.unlock() }
    let index = snapshot.accounts.firstIndex { $0.profile == profile }
    let attemptedAt = AccountUsageCache.roundUpToSecond(Date())
    if let index {
      snapshot.accounts[index].lastAttemptAt = attemptedAt
    } else {
      var account = AccountUsage(profile: profile)
      account.lastAttemptAt = attemptedAt
      snapshot.accounts.append(account)
    }
    // 先落盘再联网，进程中途退出时，下一次调用仍会遵守最短间隔。
    try AccountUsageCache.save(snapshot, tool: tool)
  }

  func lastAttempt(for profile: String) -> Date? {
    lock.lock()
    defer { lock.unlock() }
    return snapshot.accounts.first { $0.profile == profile }?.lastAttemptAt
  }

  func logNetwork(_ profile: String) {
    if ProcessInfo.processInfo.environment["HAIYIN_USAGE_DEBUG"] == "1" {
      accountPrintErr("haiyin: 联网查询额度 \(tool.rawValue)/\(profile)")
    }
  }
}
