import Foundation

/// 本机 LM Studio 本地模型配置（只访问本机 loopback，绝不连外网）。
public struct LMStudioConfig: Codable, Hashable, Sendable {
  public static let defaultBaseURL = "http://127.0.0.1:1234"
  /// 在账号选择器中代表「本地 LM Studio」的保留键名
  public static let accountSelector = "lmstudio"
  /// 在 `--model` / `MemberRecord.model` 中标识 LM Studio 本地模型的前缀
  public static let modelPrefix = "lmstudio:"

  public var enabled: Bool = false
  public var baseURL: String = defaultBaseURL
  public var defaultModel: String = ""
  /// 推荐上下文长度（默认 32768，避免 8K 爆上下文）
  public var preferredContextLength: Int = 32768

  public init(
    enabled: Bool = false,
    baseURL: String = defaultBaseURL,
    defaultModel: String = "",
    preferredContextLength: Int = 32768
  ) {
    self.enabled = enabled
    self.baseURL = Self.normalizedBaseURL(baseURL)
    self.defaultModel = defaultModel.trimmingCharacters(in: .whitespacesAndNewlines)
    self.preferredContextLength = max(4096, preferredContextLength)
  }

  private enum CodingKeys: String, CodingKey {
    case enabled, baseURL, defaultModel, preferredContextLength
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    self.enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
    let rawURL = try c.decodeIfPresent(String.self, forKey: .baseURL) ?? Self.defaultBaseURL
    self.baseURL = Self.normalizedBaseURL(rawURL)
    self.defaultModel = (try c.decodeIfPresent(String.self, forKey: .defaultModel) ?? "")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    self.preferredContextLength = max(4096, try c.decodeIfPresent(Int.self, forKey: .preferredContextLength) ?? 32768)
  }

  /// 从本机地址提取端口（未显式指定时默认 1234）
  public static func port(from raw: String) -> Int {
    let normalized = normalizedBaseURL(raw)
    if let url = URL(string: normalized), let port = url.port, (1...65535).contains(port) {
      return port
    }
    return 1234
  }

  /// 标准化地址：去掉末尾 `/` 与 `/v1`，空串回退到默认 `http://127.0.0.1:1234`
  public static func normalizedBaseURL(_ raw: String) -> String {
    var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return defaultBaseURL }
    while trimmed.hasSuffix("/") { trimmed.removeLast() }
    if trimmed.lowercased().hasSuffix("/v1") {
      trimmed.removeLast(3)
      while trimmed.hasSuffix("/") { trimmed.removeLast() }
    }
    return trimmed.isEmpty ? defaultBaseURL : trimmed
  }

  /// 严格校验本机回环地址，防止误填公网地址违背「App 不连外网」红线
  public static func isValidLocalURL(_ raw: String) -> Bool {
    let normalized = normalizedBaseURL(raw)
    guard let url = URL(string: normalized),
          let scheme = url.scheme?.lowercased(),
          scheme == "http" || scheme == "https",
          let host = url.host?.lowercased() else { return false }
    return host == "127.0.0.1" || host == "localhost" || host == "::1"
  }

  /// 是否使用了非默认的地址/端口（默认 127.0.0.1:1234 或 localhost:1234）
  public static func isDefaultEndpoint(_ raw: String) -> Bool {
    let normalized = normalizedBaseURL(raw).lowercased()
    return normalized == "http://127.0.0.1:1234" || normalized == "http://localhost:1234"
  }

  /// 从 `lmstudio:<model>` 解析真实模型 ID；不是该前缀返回 nil
  public static func parseModelID(_ raw: String?) -> String? {
    guard let raw else { return nil }
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.lowercased().hasPrefix(modelPrefix) else { return nil }
    let modelID = String(trimmed.dropFirst(modelPrefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
    return modelID.isEmpty ? nil : modelID
  }

  /// 为模型 ID 加上 `lmstudio:` 前缀（已有前缀则保持不变）
  public static func prefixedModel(_ modelID: String) -> String {
    let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return "" }
    if let existing = parseModelID(trimmed) {
      return modelPrefix + existing
    }
    return modelPrefix + trimmed
  }
}

/// 探测本机 LM Studio 服务的结果
public struct LMStudioProbeResult: Equatable, Sendable {
  public var reachable: Bool
  public var models: [String]
  public var error: String?
  /// 缺键表示接口未报告状态，空数组表示未加载，nil 元素表示该实例未报告长度。
  public var loadedContexts: [String: [Int?]] = [:]

  public func contextLength(for model: String) -> Int? {
    // 同一模型有多个实例时按最小可用值限制，避免超出任一实例的窗口。
    guard let lengths = loadedContexts[model], !lengths.contains(nil) else { return nil }
    return lengths.compactMap { $0 }.min()
  }

  public func loadStatus(for model: String) -> String? {
    guard let lengths = loadedContexts[model] else { return nil }
    if lengths.isEmpty { return "未加载" }
    let sizes = lengths.map { length -> String in
      guard let length else { return "长度未知" }
      return length % 1024 == 0 ? "\(length / 1024)K" : "\(length)"
    }
    return "已加载 · " + sizes.joined(separator: " / ")
  }

  public init(reachable: Bool, models: [String] = [], error: String? = nil) {
    self.reachable = reachable
    self.models = models
    self.error = error
  }
}

/// 本机 LM Studio 模型列表查询器（仅限 loopback，禁用一切代理）
public enum LMStudioClient {
  public static func isChatModelID(_ id: String) -> Bool {
    let tokens = id.lowercased().split { !$0.isLetter && !$0.isNumber }
    return !tokens.isEmpty && !tokens.contains { token in
      token == "embed" || token == "embeddings" || token == "reranker" ||
        ["embedding", "dflash", "draft"].contains { prefix in
          token.hasPrefix(prefix) && token.dropFirst(prefix.count).allSatisfy(\.isNumber)
        }
    }
  }

  public static func parseModelsJSON(_ data: Data) throws -> [String] {
    try parseProbe(data).models
  }

  static func parseProbe(_ data: Data) throws -> LMStudioProbeResult {
    guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
          let list = (obj["models"] ?? obj["data"]) as? [[String: Any]] else {
      throw AccountError("LM Studio 返回的模型列表格式异常")
    }
    let native = obj["models"] != nil
    var result = LMStudioProbeResult(reachable: true)
    var ids = Set<String>()
    for item in list {
      let type = (item["type"] as? String)?.lowercased()
      guard type == "llm" || (!native && type == nil),
            let raw = item[native ? "key" : "id"] as? String else { continue }
      let id = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard isChatModelID(id) else { continue }
      ids.insert(id)
      if let instances = item["loaded_instances"] as? [[String: Any]] {
        result.loadedContexts[id, default: []] += instances.map { instance -> Int? in
          guard let config = instance["config"] as? [String: Any],
                let length = config["context_length"] as? Int, length > 0 else { return nil }
          return length
        }
      }
    }
    result.models = ids.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    return result
  }

  private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
      completionHandler(nil)
    }
  }

  /// 异步查询本机 LM Studio 可用模型（只连 127.0.0.1 / localhost / ::1，绝不走代理）
  public static func fetchModels(
    baseURL: String = LMStudioConfig.defaultBaseURL,
    timeout: TimeInterval = 2.5
  ) async -> LMStudioProbeResult {
    let normalized = LMStudioConfig.normalizedBaseURL(baseURL)
    guard LMStudioConfig.isValidLocalURL(normalized),
          let url = URL(string: normalized) else {
      return LMStudioProbeResult(
        reachable: false,
        error: "LM Studio 地址仅允许本机回环地址（如 http://127.0.0.1:1234）"
      )
    }

    let config = URLSessionConfiguration.ephemeral
    config.connectionProxyDictionary = [:]
    config.timeoutIntervalForRequest = timeout
    config.timeoutIntervalForResource = timeout
    config.requestCachePolicy = .reloadIgnoringLocalCacheData
    let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
    defer { session.invalidateAndCancel() }

    for path in ["api/v1/models", "v1/models"] {
      var request = URLRequest(url: url.appendingPathComponent(path))
      request.setValue("application/json", forHTTPHeaderField: "Accept")
      do {
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
          if [404, 405, 501].contains(http.statusCode) && path.hasPrefix("api/") { continue }
          return LMStudioProbeResult(reachable: false, error: "LM Studio 返回状态码 \(http.statusCode)")
        }
        if let probe = try? parseProbe(data) { return probe }
      } catch {
        return LMStudioProbeResult(reachable: false, error: "未检测到本机 LM Studio 服务，请检查地址或启动服务")
      }
    }
    return LMStudioProbeResult(reachable: false, error: "LM Studio 返回的模型列表格式异常")
  }

  /// 定位本机 `lms` 命令行工具（优先 ~/.lmstudio/bin/lms，其次 PATH）
  public static func findLMSBinary() -> String? {
    let fm = FileManager.default
    let homeBin = AccountPaths.home.appendingPathComponent(".lmstudio/bin/lms").path
    if fm.isExecutableFile(atPath: homeBin) {
      return homeBin
    }
    return AccountBinary.find("lms", override: "HAIYIN_LMS", fallbackOverride: "")
  }

  /// 本机是否安装了 LM Studio.app
  public static func isAppInstalled() -> Bool {
    let fm = FileManager.default
    let candidates = [
      "/Applications/LM Studio.app",
      AccountPaths.home.appendingPathComponent("Applications/LM Studio.app").path,
    ]
    return candidates.contains { fm.fileExists(atPath: $0) }
  }

  /// 一键启动本机 LM Studio Local Server（通过本机 `lms server start`）
  public static func startLocalServer(baseURL: String = LMStudioConfig.defaultBaseURL) -> Result<String, AccountError> {
    guard let lms = findLMSBinary() else {
      return .failure(AccountError("未找到本机 lms 命令（~/.lmstudio/bin/lms），请先打开 LM Studio → Model Server 开启服务"))
    }
    let port = LMStudioConfig.port(from: baseURL)
    let res = accountRunProcess(lms, ["server", "start", "--port", String(port)], timeout: 20)
    let combined = [res.stdoutText, String(decoding: res.stderr, as: UTF8.self)]
      .joined(separator: "\n")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    if res.status == 0 || combined.lowercased().contains("already running") {
      return .success("已启动 LM Studio 本地服务（端口 \(port)）")
    }
    let detail = combined.isEmpty ? "退出码 \(res.status)" : combined
    return .failure(AccountError("启动 LM Studio 服务失败：\(detail)"))
  }

  /// 一键按指定上下文长度重新加载模型（先卸载旧实例再以 `-c <length> -y` 加载）
  public static func reloadModelWithContext(
    modelID: String,
    contextLength: Int,
    baseURL: String = LMStudioConfig.defaultBaseURL
  ) -> Result<String, AccountError> {
    let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      return .failure(AccountError("请先选择一个本地模型"))
    }
    let clamped = max(4096, contextLength)
    guard let lms = findLMSBinary() else {
      return .failure(AccountError("未找到本机 lms 命令（~/.lmstudio/bin/lms），请在 LM Studio → Library 点击模型齿轮手动设置 Context Length"))
    }
    // 若模型已加载先卸载，忽略未加载时的非零退出码
    _ = accountRunProcess(lms, ["unload", trimmed], timeout: 20)
    let res = accountRunProcess(lms, ["load", trimmed, "-c", String(clamped), "-y"], timeout: 120)
    let combined = [res.stdoutText, String(decoding: res.stderr, as: UTF8.self)]
      .joined(separator: "\n")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    if res.status == 0 {
      return .success("已按 \(clamped / 1024)K 上下文加载 \(trimmed)")
    }
    let detail = combined.isEmpty ? "退出码 \(res.status)" : combined
    return .failure(AccountError("重新加载模型失败：\(detail)"))
  }
}
