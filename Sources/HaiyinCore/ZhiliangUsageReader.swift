import Foundation

/// 知量（Zhiliang）本地 `127.0.0.1:19836/v1/stats` API 返回的实时 Token 统计快照。
public struct ZhiliangAPIStats: Codable, Equatable, Sendable {
  public struct TokenSummary: Codable, Equatable, Sendable {
    public var input: Int
    public var output: Int
    public var cacheRead: Int
    public var cacheWrite: Int
    public var requests: Int
    public var total: Int

    public init(input: Int = 0, output: Int = 0, cacheRead: Int = 0, cacheWrite: Int = 0, requests: Int = 0, total: Int? = nil) {
      self.input = input
      self.output = output
      self.cacheRead = cacheRead
      self.cacheWrite = cacheWrite
      self.requests = requests
      self.total = total ?? (input + output + cacheRead + cacheWrite)
    }

    public var usage: SessionTokenUsage {
      SessionTokenUsage(
        inputTokens: input,
        outputTokens: output,
        cacheReadTokens: cacheRead,
        cacheWriteTokens: cacheWrite,
        turns: requests
      )
    }
  }

  public struct DailyItem: Codable, Equatable, Sendable {
    public var day: String
    public var input: Int
    public var output: Int
    public var cacheRead: Int
    public var cacheWrite: Int
    public var requests: Int
    public var total: Int

    public var usage: SessionTokenUsage {
      SessionTokenUsage(
        inputTokens: input,
        outputTokens: output,
        cacheReadTokens: cacheRead,
        cacheWriteTokens: cacheWrite,
        turns: requests
      )
    }
  }

  public struct SourceItem: Codable, Equatable, Sendable {
    public var source: String
    public var input: Int
    public var output: Int
    public var cacheRead: Int
    public var cacheWrite: Int
    public var requests: Int
    public var total: Int

    public var tool: AITool {
      switch source.lowercased() {
      case "claude": return .claude
      case "codex": return .codex
      case "gemini", "agy": return .agy
      case "opencode": return .opencode
      default: return .unknown
      }
    }

    public var usage: SessionTokenUsage {
      SessionTokenUsage(
        inputTokens: input,
        outputTokens: output,
        cacheReadTokens: cacheRead,
        cacheWriteTokens: cacheWrite,
        turns: requests
      )
    }
  }

  public struct ProjectItem: Codable, Equatable, Sendable {
    public var project: String
    public var input: Int
    public var output: Int
    public var cacheRead: Int
    public var cacheWrite: Int
    public var requests: Int
    public var total: Int

    public var usage: SessionTokenUsage {
      SessionTokenUsage(
        inputTokens: input,
        outputTokens: output,
        cacheReadTokens: cacheRead,
        cacheWriteTokens: cacheWrite,
        turns: requests
      )
    }
  }

  public struct SessionItem: Codable, Equatable, Sendable {
    public var id: String
    public var source: String
    public var isAntigravityCLI: Bool
    public var project: String
    public var cwd: String?
    public var title: String
    public var start: Double
    public var end: Double
    public var input: Int
    public var output: Int
    public var cacheRead: Int
    public var cacheWrite: Int
    public var requests: Int
    public var total: Int
    public var mainModel: String

    public var usage: SessionTokenUsage {
      SessionTokenUsage(
        inputTokens: input,
        outputTokens: output,
        cacheReadTokens: cacheRead,
        cacheWriteTokens: cacheWrite,
        turns: requests,
        model: mainModel
      )
    }
  }

  public var schema: Int
  public var generatedAt: Double
  public var since: String?
  public var until: String?
  public var total: TokenSummary
  public var daily: [DailyItem]
  public var bySource: [SourceItem]
  public var byProject: [ProjectItem]
  public var sessions: [SessionItem]

  public var isEmpty: Bool {
    total.total == 0 && daily.isEmpty && sessions.isEmpty
  }

  public func matchSession(conversationId: String?, sessionFile: String?) -> SessionItem? {
    guard !sessions.isEmpty else { return nil }
    var candidates: [String] = []
    if let cid = conversationId, !cid.isEmpty { candidates.append(cid) }
    if let sf = sessionFile, !sf.isEmpty {
      if let oc = OpenCodeSessionStore.parseRef(sf) {
        candidates.append(oc.sessionId)
      }
      let url = URL(fileURLWithPath: sf)
      let base = url.deletingPathExtension().lastPathComponent
      candidates.append(base)
      let comps = url.pathComponents
      if let idx = comps.firstIndex(of: "brain"), idx + 1 < comps.count {
        candidates.append(comps[idx + 1])
      }
      if base.hasPrefix("rollout-"), base.count > 36 {
        candidates.append(String(base.suffix(36)))
      }
    }
    guard !candidates.isEmpty else { return nil }
    let set = Set(candidates)
    return sessions.first { set.contains($0.id) }
  }
}

/// 通过本机回环 HTTP API（`http://127.0.0.1:19836/v1/stats`）实时读取知量 Token 统计（零 JSON 文件、不连公网）。
public enum ZhiliangUsageReader {
  public static let defaultPort: UInt16 = 19836

  private static let session: URLSession = {
    let cfg = URLSessionConfiguration.ephemeral
    cfg.timeoutIntervalForRequest = 1.2
    cfg.timeoutIntervalForResource = 1.5
    cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
    cfg.waitsForConnectivity = false
    return URLSession(configuration: cfg)
  }()

  private struct CacheEntry {
    var key: String
    var fetchedAt: Date
    var value: ZhiliangAPIStats
  }

  private static let lock = NSLock()
  nonisolated(unsafe) private static var cache: [String: CacheEntry] = [:]

  public static func clearCache() {
    lock.lock()
    cache.removeAll()
    lock.unlock()
  }

  /// 同步请求本机回环 `http://127.0.0.1:19836/v1/stats`（调用方在后台线程调用）。
  /// 单测隔离环境下返回 `nil`，避免依赖宿主机是否启动知量。
  public static func fetchStats(
    sinceDay: String?,
    untilDay: String?,
    port: UInt16 = defaultPort,
    allowInTests: Bool = false
  ) -> ZhiliangAPIStats? {
    if !allowInTests {
      if ProcessInfo.processInfo.environment["HAIYIN_BASE_DIR"] != nil
        || NSClassFromString("XCTestCase") != nil {
        return nil
      }
    }

    let key = "\(port)|\(sinceDay ?? "")|\(untilDay ?? "")"
    lock.lock()
    if let hit = cache[key], Date().timeIntervalSince(hit.fetchedAt) < 2.0 {
      lock.unlock()
      return hit.value
    }
    lock.unlock()

    var comps = URLComponents()
    comps.scheme = "http"
    comps.host = "127.0.0.1"
    comps.port = Int(port)
    comps.path = "/v1/stats"
    var items: [URLQueryItem] = []
    if let s = sinceDay, !s.isEmpty { items.append(URLQueryItem(name: "since", value: s)) }
    if let u = untilDay, !u.isEmpty { items.append(URLQueryItem(name: "until", value: u)) }
    if !items.isEmpty { comps.queryItems = items }
    guard let url = comps.url else { return nil }

    var fetched: ZhiliangAPIStats?
    let sem = DispatchSemaphore(value: 0)
    let task = session.dataTask(with: url) { data, response, _ in
      defer { sem.signal() }
      guard let http = response as? HTTPURLResponse, http.statusCode == 200,
            let data, !data.isEmpty,
            let decoded = try? JSONDecoder().decode(ZhiliangAPIStats.self, from: data) else {
        return
      }
      fetched = decoded
    }
    task.resume()
    _ = sem.wait(timeout: .now() + 1.5)

    if let fetched {
      lock.lock()
      if cache.count > 16 { cache.removeAll() }
      cache[key] = CacheEntry(key: key, fetchedAt: Date(), value: fetched)
      lock.unlock()
    }
    return fetched
  }
}
