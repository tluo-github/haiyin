import Foundation

// 三家额度汇总数据结构与采集器，保留原 `clix usage --json` 字段。

public enum AccountTool: String, CaseIterable, Codable, Hashable, Sendable {
  case claude, agy, codex
}

public struct AccountUsage: @unchecked Sendable {
  public var profile: String
  public var email: String?
  public var plan: String?
  public var observedAt: Date?
  public var usage: [String: Any]?
  public var error: String?
  public var lastSuccessAt: Date? { observedAt }
  public var stale: Bool { cooldownUntil != nil || (usage != nil && error != nil) }
  public internal(set) var cooldownUntil: Date?
  public var nextFetchAfter: Date {
    let nextAttempt = lastAttemptAt?.addingTimeInterval(AccountUsageCache.minimumInterval) ?? checkedAt ?? .distantPast
    return max(cooldownUntil ?? .distantPast, nextAttempt)
  }

  var checkedAt: Date?
  var lastAttemptAt: Date?
  var rateLimitCount = 0
  var rateLimit: AccountUsageRateLimit?

  public init(
    profile: String,
    email: String? = nil,
    plan: String? = nil,
    observedAt: Date? = nil,
    usage: [String: Any]? = nil,
    error: String? = nil
  ) {
    self.profile = profile
    self.email = email
    self.plan = plan
    self.observedAt = observedAt
    self.usage = usage
    self.error = error
  }

  public func json() -> [String: Any] {
    [
      "profile": profile,
      "email": email as Any? ?? NSNull(),
      "plan": plan as Any? ?? NSNull(),
      "observed_at": observedAt.map(accountISOFormatter.string(from:)) as Any? ?? NSNull(),
      "usage": usage as Any? ?? NSNull(),
      "error": error as Any? ?? NSNull(),
      "last_success_at": lastSuccessAt.map(accountISOFormatter.string(from:)) as Any? ?? NSNull(),
      "stale": stale,
      "cooldown_until": cooldownUntil.map(accountISOFormatter.string(from:)) as Any? ?? NSNull(),
      "next_fetch_after": accountISOFormatter.string(from: nextFetchAfter),
    ]
  }

  public init?(json: [String: Any]) {
    guard let profile = json["profile"] as? String else { return nil }
    self.init(
      profile: profile,
      email: json["email"] as? String,
      plan: json["plan"] as? String,
      observedAt: (json["observed_at"] as? String).flatMap(accountISOFormatter.date(from:)),
      usage: json["usage"] as? [String: Any],
      error: json["error"] as? String
    )
    cooldownUntil = (json["cooldown_until"] as? String).flatMap(accountISOFormatter.date(from:))
    let throttle = json["_throttle"] as? [String: Any]
    checkedAt = (throttle?["checked_at"] as? String).flatMap(accountISOFormatter.date(from:))
    lastAttemptAt = (throttle?["last_attempt_at"] as? String).flatMap(accountISOFormatter.date(from:))
    rateLimitCount = throttle?["rate_limit_count"] as? Int ?? 0
    // 对外 JSON 没有内部时间，仍能按约定 A 读回最早刷新时间。
    if throttle == nil, let next = (json["next_fetch_after"] as? String).flatMap(accountISOFormatter.date(from:)) {
      checkedAt = next
    }
  }

  /// 提取最核心的 5 小时 / 主窗口百分比（供 App 卡片与新建会话简洁展示）
  public func primarySummary(for tool: AccountTool) -> String? {
    guard let usage else { return nil }
    switch tool {
    case .claude:
      if let limits = usage["limits"] as? [[String: Any]],
         let session = limits.first(where: { ($0["kind"] as? String) == "session" }),
         let n = (session["percent"] as? NSNumber)?.doubleValue {
        return "已用 \(Int(round(n)))%"
      }
      if let five = usage["five_hour"] as? [String: Any],
         let n = (five["utilization"] as? NSNumber)?.doubleValue {
        return "已用 \(Int(round(n)))%"
      }
      return nil
    case .codex:
      if let rl = usage["rate_limit"] as? [String: Any],
         let w = rl["primary_window"] as? [String: Any],
         let n = (w["used_percent"] as? NSNumber)?.doubleValue {
        return "已用 \(Int(round(n)))%"
      }
      return nil
    case .agy:
      guard let response = usage["response"] as? String else { return nil }
      let lines = response.split(separator: "\n")
      for line in lines {
        let cols = line.split(separator: "\t").map(String.init)
        if cols.count >= 3 && cols[2].contains("%") {
          return "剩 \(cols[2])"
        }
      }
      return nil
    }
  }
}

public struct ToolUsageReport: @unchecked Sendable {
  public var generatedAt: Date
  public var keychainProfile: String?
  public var accounts: [AccountUsage]

  public init(generatedAt: Date = Date(), keychainProfile: String? = nil, accounts: [AccountUsage]) {
    self.generatedAt = generatedAt
    self.keychainProfile = keychainProfile
    self.accounts = accounts
  }

  public func json(tool: AccountTool) -> [String: Any] {
    var out: [String: Any] = [
      "generated_at": accountISOFormatter.string(from: generatedAt),
      "accounts": accounts.map { $0.json() },
    ]
    if tool == .agy {
      out["keychain_profile"] = keychainProfile as Any? ?? NSNull()
    }
    return out
  }

  public init?(json: [String: Any]) {
    guard let generated = (json["generated_at"] as? String).flatMap(accountISOFormatter.date(from:)),
          let accounts = json["accounts"] as? [[String: Any]] else { return nil }
    self.init(
      generatedAt: generated,
      keychainProfile: json["keychain_profile"] as? String,
      accounts: accounts.compactMap { json in
        guard var account = AccountUsage(json: json) else { return nil }
        if json["next_fetch_after"] == nil {
          // 旧缓存只有报告级时间，先沿用它保护升级前刚查过的账号。
          account.checkedAt = generated
          account.lastAttemptAt = generated
          if account.error?.contains("HTTP 429") == true {
            account.rateLimitCount = 1
            account.cooldownUntil = generated.addingTimeInterval(AccountUsageRateLimit.backoff[0])
          }
        }
        return account
      }
    )
  }
}

public enum AccountUsageOutput {
  public static let clixCompatVersion = 1

  public static func json(_ reports: [(AccountTool, ToolUsageReport)], generatedAt: Date = Date()) -> [String: Any] {
    var root: [String: Any] = [
      "clix_version": clixCompatVersion,
      "usage_schema": 2,
      "haiyin": true,
      "generated_at": accountISOFormatter.string(from: generatedAt),
    ]
    for (tool, report) in reports {
      root[tool.rawValue] = report.json(tool: tool)
    }
    return root
  }
}

enum AccountUsageHTTP {
  static func collect(_ names: [String], fetch: (String) throws -> AccountUsage) throws -> ToolUsageReport {
    var accounts = [Result<AccountUsage, Error>?](repeating: nil, count: names.count)
    let lock = NSLock()
    DispatchQueue.concurrentPerform(iterations: names.count) { index in
      let result = Result { try fetch(names[index]) }
      lock.lock()
      accounts[index] = result
      lock.unlock()
    }
    return ToolUsageReport(accounts: try accounts.compactMap { try $0?.get() })
  }

  static func send(_ req: URLRequest, profile: String, attempts: AccountUsageAttempts) throws
    -> (Data?, Int, String?, AccountUsageRateLimit?) {
    let proxy = AccountConfig.effectiveProxy()
    let config = AccountUsage.configuration(proxy: proxy)
    var (data, response, error) = try request(req, configuration: config, profile: profile, attempts: attempts)
    if error != nil, response?.statusCode != 429, config.connectionProxyDictionary != nil {
      (data, response, error) = try request(req, configuration: AccountUsage.configuration(proxy: ""), profile: profile, attempts: attempts)
    }
    let code = response?.statusCode ?? 0
    if code == 429 { return (data, code, nil, AccountUsageRateLimit(response?.value(forHTTPHeaderField: "Retry-After"))) }
    if let error { return (nil, 0, error.localizedDescription, nil) }
    return (data, code, nil, nil)
  }

  private static func request(
    _ req: URLRequest, configuration: URLSessionConfiguration, profile: String, attempts: AccountUsageAttempts
  ) throws -> (Data?, HTTPURLResponse?, Error?) {
    let session = URLSession(configuration: configuration)
    defer { session.finishTasksAndInvalidate() }
    let done = DispatchSemaphore(value: 0)
    var result: (Data?, URLResponse?, Error?) = (nil, nil, nil)
    let task = session.dataTask(with: req) { data, response, error in
      result = (data, response, error)
      done.signal()
    }
    try attempts.start(profile)
    attempts.logNetwork(profile)
    task.resume()
    done.wait()
    return (result.0, result.1 as? HTTPURLResponse, result.2)
  }
}

extension AccountUsage {
  /// 构造带代理设置的 URLSessionConfiguration（支持 http/https/socks；proxy 为空时走系统网络设置）
  public static func configuration(proxy: String) -> URLSessionConfiguration {
    let cfg = URLSessionConfiguration.ephemeral
    cfg.timeoutIntervalForRequest = 20
    let trimmed = proxy.trimmingCharacters(in: .whitespacesAndNewlines)
    if let url = URL(string: trimmed), let host = url.host, let scheme = url.scheme?.lowercased() {
      let port = url.port ?? (scheme.hasPrefix("socks") ? 1080 : 8080)
      if scheme.hasPrefix("socks") {
        cfg.connectionProxyDictionary = [
          kCFNetworkProxiesSOCKSEnable as String: 1,
          kCFNetworkProxiesSOCKSProxy as String: host,
          kCFNetworkProxiesSOCKSPort as String: port,
        ]
      } else {
        cfg.connectionProxyDictionary = [
          kCFNetworkProxiesHTTPEnable as String: 1,
          kCFNetworkProxiesHTTPProxy as String: host,
          kCFNetworkProxiesHTTPPort as String: port,
          kCFNetworkProxiesHTTPSEnable as String: 1,
          kCFNetworkProxiesHTTPSProxy as String: host,
          kCFNetworkProxiesHTTPSPort as String: port,
        ]
      }
    }
    return cfg
  }
}

// MARK: - Claude 凭据与额度

struct ClaudeCredentials {
  let accessToken: String
  let expiresAt: Date?
  let subscriptionType: String?

  init?(json data: Data) {
    guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let o = root["claudeAiOauth"] as? [String: Any],
          let token = o["accessToken"] as? String, !token.isEmpty else { return nil }
    accessToken = token
    expiresAt = (o["expiresAt"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) }
    subscriptionType = o["subscriptionType"] as? String
  }

  static func load(profile: String) -> ClaudeCredentials? {
    if let value = AccountKeychain.read(service: ClaudeAccounts.keychainService(profile: profile), account: nil),
       let c = ClaudeCredentials(json: Data(value.utf8)) {
      return c
    }
    return loadFile(profile: profile)
  }

  static func loadFile(profile: String) -> ClaudeCredentials? {
    let dir = profile == ClaudeAccounts.defaultProfile ? ClaudeAccounts.mainHome : ClaudeAccounts.profileDir(profile)
    if let data = try? Data(contentsOf: dir.appendingPathComponent(".credentials.json")) {
      return ClaudeCredentials(json: data)
    }
    return nil
  }
}

public enum ClaudeUsageCollector {
  static let endpoint = URL(string: "https://api.anthropic.com/api/oauth/usage")!

  /// 主账号退出登录后不再查（不报「没有找到登录凭据」刷屏）
  public static func profiles() -> [String] {
    (ClaudeAccounts.isMainLoggedIn() ? [ClaudeAccounts.defaultProfile] : []) + ClaudeAccounts.profileNames()
  }

  public static func report(maxAge: TimeInterval) throws -> ToolUsageReport {
    try AccountUsageCache.report(.claude, maxAge: maxAge, profiles: profiles) { names, attempts in
      try AccountUsageHTTP.collect(names) { try fetch(profile: $0, attempts: attempts) }
    }
  }

  static func fetch(profile: String, attempts: AccountUsageAttempts) throws -> AccountUsage {
    let email = ClaudeAccounts.email(profile: profile)
    guard let cred = ClaudeCredentials.load(profile: profile) else {
      if email != nil {
        return AccountUsage(
          profile: profile,
          email: email,
          error: "已登录但读不到钥匙串条目 \(ClaudeAccounts.keychainService(profile: profile))"
        )
      }
      let hint = profile == ClaudeAccounts.defaultProfile ? "请运行 claude 登录" : "请运行 haiyin claude \(profile) 登录"
      return AccountUsage(profile: profile, email: email, error: "没有找到登录凭据，\(hint)")
    }
    var req = URLRequest(url: endpoint)
    req.setValue("Bearer \(cred.accessToken)", forHTTPHeaderField: "Authorization")
    req.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
    req.setValue("application/json", forHTTPHeaderField: "Accept")
    req.timeoutInterval = 20

    let (data, code, networkError, rateLimit) = try AccountUsageHTTP.send(req, profile: profile, attempts: attempts)
    var item = AccountUsage(profile: profile, email: email, plan: cred.subscriptionType)
    if let networkError {
      item.error = "网络错误：\(networkError)"
      return item
    }
    switch code {
    case 200:
      guard let data, let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        item.error = "接口返回的数据无法解析"
        return item
      }
      item.usage = object
      item.observedAt = Date()
    case 401:
      let hint = profile == ClaudeAccounts.defaultProfile ? "在 Claude Code 里" : "用 haiyin claude \(profile) 打开并"
      item.error = "登录凭据已过期：\(hint)随便发一句话即可刷新"
    case 403: item.error = "Anthropic 拒绝访问（HTTP 403），可能需要代理（haiyin proxy set ...）"
    case 429:
      item.error = "请求太频繁（HTTP 429），稍后再试"
      item.rateLimit = rateLimit
    default: item.error = "Anthropic 接口返回 HTTP \(code)"
    }
    return item
  }

  public static func describe(_ usage: [String: Any]?) -> [String] {
    guard let usage else { return [] }
    func pct(_ v: Any?) -> String {
      guard let n = (v as? NSNumber)?.doubleValue else { return "?" }
      return String(format: "%.0f%%", n)
    }
    func reset(_ v: Any?) -> String {
      guard let s = v as? String, let d = parseDate(s) else { return "" }
      let f = DateFormatter()
      f.dateFormat = "MM-dd HH:mm"
      return "  重置 \(f.string(from: d))"
    }
    var lines: [String] = []
    if let limits = usage["limits"] as? [[String: Any]], !limits.isEmpty {
      for l in limits {
        let kind = l["kind"] as? String ?? "?"
        let scope = l["scope"] as? [String: Any]
        let scopeName = ((scope?["model"] as? [String: Any])?["display_name"] as? String)
          ?? ((scope?["surface"] as? [String: Any])?["display_name"] as? String)
        let title: String
        switch kind {
        case "session": title = "5 小时"
        case "weekly_all": title = "本周 · 所有模型"
        case "weekly_scoped": title = "本周 · \(scopeName ?? "指定范围")"
        default: title = scopeName.map { "\(kind) · \($0)" } ?? kind
        }
        lines.append("\(title)：\(pct(l["percent"]))\(reset(l["resets_at"]))")
      }
    } else {
      for (key, title) in [("five_hour", "5 小时"), ("seven_day", "本周 · 所有模型"),
                           ("seven_day_opus", "本周 · Opus"), ("seven_day_sonnet", "本周 · Sonnet")] {
        guard let w = usage[key] as? [String: Any], w["utilization"] != nil else { continue }
        lines.append("\(title)：\(pct(w["utilization"]))\(reset(w["resets_at"]))")
      }
    }
    return lines
  }

  private static func parseDate(_ text: String) -> Date? {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let d = f.date(from: text) { return d }
    f.formatOptions = [.withInternetDateTime]
    return f.date(from: text)
  }
}

// MARK: - Codex 凭据与额度

struct CodexCredentials: Equatable {
  let authMode: String?
  let accessToken: String?
  let apiKey: String?
  let accountId: String?
  let email: String?
  let plan: String?

  init?(json data: Data) {
    guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
    let authMode = root["auth_mode"] as? String
    let apiKey = (root["OPENAI_API_KEY"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    let tokens = root["tokens"] as? [String: Any]
    let accessToken = (tokens?["access_token"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    guard accessToken != nil || apiKey != nil else { return nil }

    let claims = (tokens?["id_token"] as? String).flatMap(Self.jwtPayload)
    let authClaims = claims?["https://api.openai.com/auth"] as? [String: Any]
    let accountId = (tokens?["account_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
      ?? (authClaims?["chatgpt_account_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    let email = (claims?["email"] as? String).flatMap { $0.isEmpty ? nil : $0.lowercased() }
    let plan = (authClaims?["chatgpt_plan_type"] as? String).flatMap { $0.isEmpty ? nil : $0 }

    self.authMode = authMode
    self.accessToken = accessToken
    self.apiKey = apiKey
    self.accountId = accountId
    self.email = email
    self.plan = plan
  }

  static func jwtPayload(_ jwt: String) -> [String: Any]? {
    let parts = jwt.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count >= 2 else { return nil }
    var base64 = String(parts[1])
      .replacingOccurrences(of: "-", with: "+")
      .replacingOccurrences(of: "_", with: "/")
    let remainder = base64.count % 4
    if remainder != 0 { base64 += String(repeating: "=", count: 4 - remainder) }
    guard let data = Data(base64Encoded: base64),
          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
    return object
  }

  static func load(profile: String, allowKeychain: Bool = true) -> CodexCredentials? {
    let dir = CodexAccounts.homeDir(profile: profile)
    if let data = try? Data(contentsOf: dir.appendingPathComponent("auth.json")),
       let c = CodexCredentials(json: data) {
      return c
    }
    if allowKeychain,
       let value = AccountKeychain.read(service: CodexAccounts.keychainService, account: CodexAccounts.keychainAccount(codexHome: dir)),
       let c = CodexCredentials(json: Data(value.utf8)) {
      return c
    }
    return nil
  }
}

public enum CodexUsageCollector {
  static let endpoint = URL(string: "https://chatgpt.com/backend-api/wham/usage")!

  /// 主账号退出登录后不再查（不报「没有找到登录凭据」刷屏）
  public static func profiles() -> [String] {
    (CodexAccounts.isMainLoggedIn() ? [CodexAccounts.defaultProfile] : []) + CodexAccounts.profileNames()
  }

  public static func report(maxAge: TimeInterval) throws -> ToolUsageReport {
    try AccountUsageCache.report(.codex, maxAge: maxAge, profiles: profiles) { names, attempts in
      try AccountUsageHTTP.collect(names) { try fetch(profile: $0, attempts: attempts) }
    }
  }

  static func fetch(profile: String, attempts: AccountUsageAttempts) throws -> AccountUsage {
    guard let cred = CodexCredentials.load(profile: profile, allowKeychain: true) else {
      let hint = profile == CodexAccounts.defaultProfile ? "请运行 codex login 登录" : "请运行 haiyin codex \(profile) login 登录"
      return AccountUsage(profile: profile, error: "没有找到登录凭据，\(hint)")
    }
    guard let accessToken = cred.accessToken else {
      return AccountUsage(profile: profile, email: cred.email, plan: cred.plan,
                          error: "当前是 API Key 登录，仅 ChatGPT 订阅账号有额度信息")
    }
    var req = URLRequest(url: endpoint)
    req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
    req.setValue("application/json", forHTTPHeaderField: "Accept")
    req.setValue("codex-cli", forHTTPHeaderField: "User-Agent")
    if let accountId = cred.accountId {
      req.setValue(accountId, forHTTPHeaderField: "ChatGPT-Account-Id")
    }
    req.timeoutInterval = 20

    let (data, code, networkError, rateLimit) = try AccountUsageHTTP.send(req, profile: profile, attempts: attempts)
    var item = AccountUsage(profile: profile, email: cred.email, plan: cred.plan)
    if let networkError {
      item.error = "网络错误：\(networkError)"
      return item
    }
    switch code {
    case 200:
      guard let data, let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        item.error = "接口返回的数据无法解析"
        return item
      }
      if let email = object["email"] as? String, !email.isEmpty { item.email = email.lowercased() }
      if let plan = object["plan_type"] as? String, !plan.isEmpty { item.plan = plan }
      item.usage = object
      item.observedAt = Date()
    case 401:
      let hint = profile == CodexAccounts.defaultProfile ? "在 Codex 里" : "用 haiyin codex \(profile) 打开并"
      item.error = "登录凭据已过期：\(hint)随便发一句话或重新 login 即可刷新"
    case 403: item.error = "OpenAI 拒绝访问（HTTP 403），可能需要代理（haiyin proxy set ...）"
    case 429:
      item.error = "请求太频繁（HTTP 429），稍后再试"
      item.rateLimit = rateLimit
    default: item.error = "OpenAI 接口返回 HTTP \(code)"
    }
    return item
  }

  public static func describe(_ usage: [String: Any]?) -> [String] {
    guard let usage else { return [] }
    let f = DateFormatter()
    f.dateFormat = "MM-dd HH:mm"

    func windowTitle(_ window: [String: Any], fallback: String) -> String {
      guard let secs = (window["limit_window_seconds"] as? NSNumber)?.intValue, secs > 0 else { return fallback }
      switch secs {
      case 18_000: return "5 小时"
      case 604_800: return "本周"
      case 86_400: return "24 小时"
      default:
        if secs % 86_400 == 0 { return "\(secs / 86_400) 天" }
        if secs % 3_600 == 0 { return "\(secs / 3_600) 小时" }
        if secs % 60 == 0 { return "\(secs / 60) 分钟" }
        return "\(secs) 秒"
      }
    }

    func formatWindows(of rateLimit: [String: Any]?, prefix: String = "") -> [String] {
      guard let rateLimit else { return [] }
      var out: [String] = []
      for (key, fallback) in [("primary_window", "5 小时"), ("secondary_window", "本周")] {
        guard let w = rateLimit[key] as? [String: Any],
              let pct = (w["used_percent"] as? NSNumber)?.doubleValue else { continue }
        let title = prefix + windowTitle(w, fallback: fallback)
        let reset: String
        if let ts = (w["reset_at"] as? NSNumber)?.doubleValue, ts > 0 {
          reset = "  重置 \(f.string(from: Date(timeIntervalSince1970: ts)))"
        } else {
          reset = ""
        }
        out.append("\(title)：\(String(format: "%.0f%%", pct))\(reset)")
      }
      return out
    }

    var lines = formatWindows(of: usage["rate_limit"] as? [String: Any])
    lines += formatWindows(of: usage["code_review_rate_limit"] as? [String: Any], prefix: "代码审查 · ")
    if let additional = usage["additional_rate_limits"] as? [[String: Any]] {
      for entry in additional {
        let name = (entry["limit_name"] as? String) ?? (entry["metered_feature"] as? String) ?? "附加"
        lines += formatWindows(of: entry["rate_limit"] as? [String: Any], prefix: "\(name) · ")
      }
    }
    return lines
  }
}

// MARK: - agy 额度采集

final class AgyUsageRun {
  struct Result {
    var email: String?
    var usage: [String: Any]?
    var error: String?
    var rateLimit: AccountUsageRateLimit?
  }

  let logURL: URL
  private let proc = Process()
  private let outPipe = Pipe()
  private let errPipe = Pipe()
  private var output = Data()
  private var diagnostics = Data()
  private let readGroup = DispatchGroup()
  private let exited = DispatchSemaphore(value: 0)
  private(set) var launchError: String?

  init(agy: String, env: [String: String]) {
    logURL = FileManager.default.temporaryDirectory.appendingPathComponent("haiyin-agy-usage-\(UUID().uuidString).log")
    proc.executableURL = URL(fileURLWithPath: agy)
    proc.arguments = ["--log-file", logURL.path, "usage", "--json"]
    proc.environment = env
    proc.standardInput = FileHandle.nullDevice
    proc.standardOutput = outPipe
    proc.standardError = errPipe
    proc.terminationHandler = { [exited] _ in exited.signal() }
    do {
      try proc.run()
      readGroup.enter()
      DispatchQueue.global().async { [self] in
        output = outPipe.fileHandleForReading.readDataToEndOfFile()
        readGroup.leave()
      }
      readGroup.enter()
      DispatchQueue.global().async { [self] in
        diagnostics = errPipe.fileHandleForReading.readDataToEndOfFile()
        readGroup.leave()
      }
    } catch {
      launchError = "启动 agy 失败：\(error)"
      exited.signal()
    }
  }

  private var logText: String { (try? String(contentsOf: logURL, encoding: .utf8)) ?? "" }

  func waitForAuth(timeout: TimeInterval) {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      if launchError != nil || !proc.isRunning { return }
      if logText.contains("applyAuthResult:") { return }
      usleep(100_000)
    }
  }

  func finish(timeout: TimeInterval) -> Result {
    defer { try? FileManager.default.removeItem(at: logURL) }
    if let launchError { return Result(error: launchError) }
    if exited.wait(timeout: .now() + timeout) == .timedOut {
      proc.terminate()
      _ = exited.wait(timeout: .now() + 1)
      let log = logText
      return Result(email: AgyLog.authenticatedEmail(in: log), error: "agy usage 超时", rateLimit: Self.rateLimit(in: log))
    }
    let log = logText
    let email = AgyLog.authenticatedEmail(in: log)
    guard readGroup.wait(timeout: .now() + 2) == .success else {
      return Result(email: email, error: "读取 agy usage 输出超时", rateLimit: Self.rateLimit(in: log))
    }
    let object = try? JSONSerialization.jsonObject(with: output) as? [String: Any]
    let text = String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    if proc.terminationStatus == 0, let object, let response = object["response"] as? String,
       response.contains("\t"), Self.rateLimit(in: text) == nil {
      return Result(email: email, usage: object)
    }
    let details = [text, String(decoding: diagnostics, as: UTF8.self), log].joined(separator: "\n")
    if let rateLimit = Self.rateLimit(in: details) {
      return Result(email: email, error: "请求太频繁（HTTP 429），稍后再试", rateLimit: rateLimit)
    }
    guard proc.terminationStatus == 0, let object else {
      return Result(email: email, error: text.isEmpty ? "agy usage 退出码 \(proc.terminationStatus)" : String(text.prefix(300)))
    }
    return Result(email: email, usage: object)
  }

  static func rateLimit(in text: String) -> AccountUsageRateLimit? {
    let status = #"(?i)\b(?:(?:http(?:/\d(?:\.\d)?)?|status(?:[ _-]?code)?|code)["']?\s*[:=]?\s*["']?429\b|(?:429\s+)?too many requests\b|resource_exhausted\b)"#
    guard text.range(of: status, options: .regularExpression) != nil else { return nil }
    let header = #"(?i)\bretry-after["']?\s*[:=]\s*\[?\s*["']?([^"'\]\r\n}]+)"#
    let expression = try? NSRegularExpression(pattern: header)
    let match = expression?.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))
    let value = match.flatMap { Range($0.range(at: 1), in: text) }.map { String(text[$0]) }
    return AccountUsageRateLimit(value)
  }
}

public enum AgyUsageCollector {
  public static func report(maxAge: TimeInterval) throws -> ToolUsageReport {
    var store = AgyProfileStore()
    return try AccountUsageCache.report(.agy, maxAge: maxAge, profiles: {
      store = AgyProfileStore.load()
      return store.profiles.map(\.name)
    }) { names, attempts in
      let agy: String
      do {
        agy = try AgyAccounts.binary()
      } catch {
        let accounts = names.map { AccountUsage(profile: $0, email: store.profile(named: $0)?.email, error: error.localizedDescription) }
        return ToolUsageReport(accounts: accounts)
      }
      return try collect(names: Set(names), store: &store, agy: agy, env: AgyAccounts.environment(), attempts: attempts)
    }
  }

  static func collect(
    names: Set<String>, store: inout AgyProfileStore, agy: String, env: [String: String], attempts: AccountUsageAttempts
  ) throws -> ToolUsageReport {
    var runs: [(AgyProfile, AgyUsageRun)] = []
    var missing: [AccountUsage] = []
    var keychainProfile: String?

    try AgyKeychainLock.withLock {
      // 新旧两种条目 + session 标记原样记下，查完再原样放回（T48）
      let original = try AgyKeychain.snapshot()
      if let login = original.login {
        AgyVault.syncBack(current: login, store: &store)
        keychainProfile = store.profile(fingerprint: login.token.fingerprint)?.name
      }
      defer { AgyKeychain.restore(original) }
      for profile in store.profiles where names.contains(profile.name) {
        guard let saved = AgyVault.token(for: profile.name) else {
          missing.append(AccountUsage(
            profile: profile.name,
            email: profile.email,
            error: "钥匙串里缺少这个账号的 token，请用 haiyin account add agy \(profile.name) 重新登录"
          ))
          continue
        }
        do {
          try AgyVault.writeLogin(for: profile, token: saved)
        } catch {
          missing.append(AccountUsage(profile: profile.name, email: profile.email, error: "\(error)"))
          continue
        }
        try attempts.start(profile.name)
        let run = AgyUsageRun(agy: agy, env: env)
        if run.launchError == nil { attempts.logNetwork(profile.name) }
        run.waitForAuth(timeout: 20)
        if let current = AgyKeychain.currentLogin(), current.token.fingerprint == profile.fingerprint, current.token.raw != saved.raw {
          AgyVault.syncBack(current: current, store: &store)
        }
        runs.append((profile, run))
      }
    }

    var accounts: [AccountUsage] = []
    for (profile, run) in runs {
      let result = run.finish(timeout: 40)
      var item = AccountUsage(
        profile: profile.name,
        email: result.email ?? profile.email,
        observedAt: result.usage == nil ? nil : Date(),
        usage: result.usage,
        error: result.error
      )
      if let got = result.email {
        if let expected = profile.email, expected != got {
          item = AccountUsage(
            profile: profile.name,
            email: expected,
            error: "读到的账号是 \(got)，与档案 \(expected) 不符，已忽略本次结果"
          )
        } else if profile.email == nil, var p = store.profile(named: profile.name) {
          p.email = got
          store.upsert(p)
          try? store.save()
        }
      }
      item.rateLimit = result.rateLimit
      accounts.append(item)
    }
    accounts += missing
    let order = store.profiles.map(\.name)
    accounts.sort { (order.firstIndex(of: $0.profile) ?? .max) < (order.firstIndex(of: $1.profile) ?? .max) }
    return ToolUsageReport(keychainProfile: keychainProfile, accounts: accounts)
  }

  static func probeCurrent(agy: String, env: [String: String]) -> (email: String?, usage: [String: Any]?, error: String?) {
    let result = AgyUsageRun(agy: agy, env: env).finish(timeout: 40)
    return (result.email, result.usage, result.error)
  }

  public static func describe(_ usage: [String: Any]?) -> [String] {
    guard let response = usage?["response"] as? String else { return [] }
    return response.split(separator: "\n").compactMap { line in
      let cols = line.split(separator: "\t").map(String.init)
      guard cols.count >= 3 else { return nil }
      let reset = cols.count >= 4 && !cols[3].hasPrefix("1970") ? "  重置 \(cols[3])" : ""
      return "\(cols[0]) · \(cols[1])：\(cols[2])\(reset)"
    }
  }
}
