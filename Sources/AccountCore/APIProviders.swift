import Foundation

/// 内置常见 API 供应商定义（通过环境变量进程级注入给 OpenCode，不改 OpenCode 全局配置）。
public struct BuiltinAPIProvider: Identifiable, Hashable, Sendable {
  public let id: String
  public let name: String
  public let envVars: [String]
  public let placeholder: String

  public init(id: String, name: String, envVars: [String], placeholder: String) {
    self.id = id
    self.name = name
    self.envVars = envVars
    self.placeholder = placeholder
  }

  public static let all: [BuiltinAPIProvider] = [
    BuiltinAPIProvider(id: "deepseek", name: "DeepSeek", envVars: ["DEEPSEEK_API_KEY"], placeholder: "sk-..."),
    BuiltinAPIProvider(id: "openrouter", name: "OpenRouter", envVars: ["OPENROUTER_API_KEY"], placeholder: "sk-or-..."),
    BuiltinAPIProvider(id: "openai", name: "OpenAI", envVars: ["OPENAI_API_KEY"], placeholder: "sk-..."),
    BuiltinAPIProvider(id: "anthropic", name: "Anthropic", envVars: ["ANTHROPIC_API_KEY"], placeholder: "sk-ant-..."),
    BuiltinAPIProvider(
      id: "google",
      name: "Google Gemini",
      envVars: ["GOOGLE_GENERATIVE_AI_API_KEY", "GEMINI_API_KEY"],
      placeholder: "AIza..."
    ),
  ]

  public static func find(_ id: String) -> BuiltinAPIProvider? {
    let lower = id.lowercased()
    return all.first { $0.id == lower }
  }
}

/// 自定义 OpenAI 兼容 API 供应商（元数据存于 AccountConfig，密钥单独存 macOS 钥匙串）。
public struct CustomAPIProvider: Codable, Hashable, Identifiable, Sendable {
  public var id: String
  public var name: String
  public var baseURL: String
  public var models: [String]
  public var enabled: Bool = true

  public init(id: String, name: String, baseURL: String, models: [String], enabled: Bool = true) {
    self.id = id
    self.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
    self.baseURL = Self.normalizedBaseURL(baseURL)
    self.models = Self.normalizedModels(models)
    self.enabled = enabled
  }

  private enum CodingKeys: String, CodingKey {
    case id, name, baseURL, models, enabled
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    self.id = try c.decode(String.self, forKey: .id)
    self.name = try c.decode(String.self, forKey: .name)
    self.baseURL = Self.normalizedBaseURL(try c.decode(String.self, forKey: .baseURL))
    self.models = Self.normalizedModels(try c.decodeIfPresent([String].self, forKey: .models) ?? [])
    self.enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
  }

  public static func normalizedBaseURL(_ raw: String) -> String {
    var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    while trimmed.hasSuffix("/") { trimmed.removeLast() }
    return trimmed
  }

  public static func isValidBaseURL(_ raw: String) -> Bool {
    let normalized = normalizedBaseURL(raw)
    guard let url = URL(string: normalized),
          let scheme = url.scheme?.lowercased(),
          scheme == "http" || scheme == "https",
          let host = url.host, !host.isEmpty else { return false }
    return true
  }

  public static func normalizedModels(_ raw: [String]) -> [String] {
    var seen = Set<String>()
    var out: [String] = []
    for item in raw {
      let clean = item.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !clean.isEmpty, clean.first != "-",
            clean.allSatisfy({ $0.isLetter || $0.isNumber || "._-:@+/".contains($0) }),
            seen.insert(clean).inserted else { continue }
      out.append(clean)
    }
    return out
  }

  public static func parseModelList(_ text: String) -> [String] {
    let parts = text.components(separatedBy: CharacterSet(charactersIn: ",，\n\r"))
    return normalizedModels(parts)
  }

  /// 默认预置的国内常用 OpenAI 兼容供应商（通义千问、智谱 GLM、字节豆包），用户填好 Key 即可直接使用，也可随时编辑模型或删除。
  public static let defaultPresets: [CustomAPIProvider] = [
    CustomAPIProvider(
      id: "qwen",
      name: "通义千问（阿里百炼）",
      baseURL: "https://dashscope.aliyuncs.com/compatible-mode/v1",
      models: ["qwen3-coder-plus", "qwen-max", "qwen-plus"]
    ),
    CustomAPIProvider(
      id: "zhipu",
      name: "智谱 GLM",
      baseURL: "https://open.bigmodel.cn/api/paas/v4",
      models: ["glm-4.7", "glm-4.6", "glm-4.5-air"]
    ),
    CustomAPIProvider(
      id: "volcengine",
      name: "字节豆包（火山方舟）",
      baseURL: "https://ark.cn-beijing.volces.com/api/v3",
      models: ["doubao-seed-1-6-250615", "deepseek-v3-250324"]
    ),
  ]

  /// 为新自定义供应商生成合法且不与保留名冲突的 provider ID。
  public static func makeID(from name: String, existing: Set<String>) -> String {
    let reserved = Set(["lmstudio"] + BuiltinAPIProvider.all.map(\.id))
    let ascii = name.lowercased().map { ch -> Character in
      (ch.isASCII && (ch.isLetter || ch.isNumber)) ? ch : "-"
    }
    let collapsed = String(ascii)
      .split(separator: "-", omittingEmptySubsequences: true)
      .joined(separator: "-")
    let base = collapsed.isEmpty ? "custom" : (reserved.contains(collapsed) ? "custom-\(collapsed)" : collapsed)
    if !existing.contains(base) && !reserved.contains(base) { return base }
    var idx = 2
    while existing.contains("\(base)-\(idx)") || reserved.contains("\(base)-\(idx)") { idx += 1 }
    return "\(base)-\(idx)"
  }
}

/// API 密钥的 macOS 钥匙串读写（只在用户进入 API 管理或启动/刷新 API 模型时调用，绝不落盘）。
public enum APIKeyStore {
  public static let service = "local.luotao.haiyin.api"

  public static func saveKey(_ raw: String, for providerID: String) throws {
    let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard key.count >= 6, !key.contains(where: \.isWhitespace) else {
      throw AccountError("请输入完整的 API Key")
    }
    do {
      try AccountKeychain.write(service: service, account: providerID.lowercased(), value: key)
    } catch {
      throw AccountError("无法保存到钥匙串，请检查钥匙串访问权限")
    }
  }

  public static func readKey(for providerID: String) -> String? {
    AccountKeychain.read(service: service, account: providerID.lowercased())
  }

  public static func removeKey(for providerID: String) {
    AccountKeychain.delete(service: service, account: providerID.lowercased())
  }

  public static func hasKey(for providerID: String) -> Bool {
    guard let key = readKey(for: providerID) else { return false }
    return !key.isEmpty
  }

  public static func hasEnvKey(for provider: BuiltinAPIProvider, env: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
    provider.envVars.contains { name in
      if let v = env[name], !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
      return false
    }
  }
}
