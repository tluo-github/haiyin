import Foundation

/// 本地模型（LM Studio）与 API 模型统一通过 OpenCode 运行。
/// 进程级注入临时配置与环境变量，不改写用户全局 OpenCode 配置文件；API 密钥存 macOS 钥匙串。
public enum ModelRunner {
  public static var openCode: String? {
    if let path = AccountBinary.find("opencode", override: "HAIYIN_OPENCODE") { return path }
    let path = AccountPaths.home.appendingPathComponent(".opencode/bin/opencode").path
    return FileManager.default.isExecutableFile(atPath: path) ? path : nil
  }

  public static func validModel(_ id: String) -> Bool {
    let segments = id.split(separator: "/", omittingEmptySubsequences: false)
    return segments.count >= 2 && segments.allSatisfy { part in
      !part.isEmpty && part.first != "-" && part.allSatisfy { $0.isLetter || $0.isNumber || "._-:@+".contains($0) }
    }
  }

  /// 构造自定义 OpenAI 兼容供应商的进程级 `OPENCODE_CONFIG_CONTENT` JSON（不设 enabled_providers，以免屏蔽内置与 /connect 供应商）。
  public static func customProvidersConfigJSON(_ entries: [(provider: CustomAPIProvider, apiKey: String)]) throws -> String {
    var providerMap: [String: Any] = [:]
    for (provider, apiKey) in entries {
      let cleanURL = CustomAPIProvider.normalizedBaseURL(provider.baseURL)
      guard CustomAPIProvider.isValidBaseURL(cleanURL), !provider.models.isEmpty else { continue }
      var modelsMap: [String: Any] = [:]
      for m in provider.models {
        modelsMap[m] = ["name": m]
      }
      var options: [String: Any] = ["baseURL": cleanURL]
      if !apiKey.isEmpty {
        options["apiKey"] = apiKey
      }
      providerMap[provider.id] = [
        "npm": "@ai-sdk/openai-compatible",
        "name": provider.name,
        "options": options,
        "models": modelsMap,
      ]
    }
    let payload: [String: Any] = ["provider": providerMap]
    let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
    return String(decoding: data, as: UTF8.self)
  }

  /// 构造供 `OPENCODE_CONFIG_CONTENT` 使用的进程级 LM Studio 配置 JSON（仅限本机回环地址）。
  public static func lmStudioConfigJSON(baseURL: String, model: String, context: Int?) throws -> String {
    let normalized = LMStudioConfig.normalizedBaseURL(baseURL)
    guard LMStudioConfig.isValidLocalURL(normalized) else {
      throw AccountError("LM Studio 地址仅允许本机回环地址（如 http://127.0.0.1:1234）")
    }
    let cleanModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
    guard LMStudioClient.isChatModelID(cleanModel) else {
      throw AccountError("本地模型标识无效")
    }
    var modelEntry: [String: Any] = ["name": cleanModel]
    if let context, context > 0 {
      let outputLimit = min(8192, max(2048, context / 4))
      modelEntry["limit"] = ["context": context, "output": outputLimit]
    }
    let payload: [String: Any] = [
      "enabled_providers": ["lmstudio"],
      "provider": [
        "lmstudio": [
          "npm": "@ai-sdk/openai-compatible",
          "name": "LM Studio",
          "options": ["baseURL": "\(normalized)/v1"],
          "models": [cleanModel: modelEntry],
        ]
      ],
    ]
    let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
    return String(decoding: data, as: UTF8.self)
  }

  /// 按需将海印钥匙串中保存的内置供应商密钥注入环境变量（不覆盖终端已显式设置的环境变量）。
  static func injectBuiltinKey(
    for provider: BuiltinAPIProvider,
    into env: inout [String: String],
    keyReader: (String) -> String? = APIKeyStore.readKey
  ) {
    if APIKeyStore.hasEnvKey(for: provider, env: env) { return }
    guard let key = keyReader(provider.id), !key.isEmpty else { return }
    for envVar in provider.envVars {
      env[envVar] = key
    }
  }

  public static func openCodeModels() throws -> [String] {
    guard let path = openCode else { throw AccountError("未安装 OpenCode") }
    var env = AccountConfig.environment(proxy: AccountConfig.effectiveProxy())

    // 注入海印里已保存的内置供应商 Key
    for provider in BuiltinAPIProvider.all {
      injectBuiltinKey(for: provider, into: &env)
    }

    // 注入海印里已启用且有 Key 的自定义供应商
    let customProviders = AccountManager.customAPIProviders().filter(\.enabled)
    var customEntries: [(CustomAPIProvider, String)] = []
    var fallbackCustomModels: [String] = []
    for p in customProviders {
      if let key = APIKeyStore.readKey(for: p.id), !key.isEmpty {
        customEntries.append((p, key))
        fallbackCustomModels += p.models.map { "\(p.id)/\($0)" }
      }
    }
    if !customEntries.isEmpty, let configJSON = try? customProvidersConfigJSON(customEntries) {
      env["OPENCODE_CONFIG_CONTENT"] = configJSON
    }

    let result = accountRunProcess(path, ["models", "--standalone"], env: env, timeout: 20)
    guard result.status == 0 else {
      if !fallbackCustomModels.isEmpty {
        return Set(fallbackCustomModels.filter { validModel($0) }).sorted()
      }
      throw AccountError("读取失败，请检查 OpenCode 连接")
    }
    var models = Set(result.stdoutText.split(whereSeparator: \.isNewline).map(String.init).filter {
      validModel($0) && !$0.hasPrefix("lmstudio/") && LMStudioClient.isChatModelID($0)
    })
    for m in fallbackCustomModels where validModel(m) {
      models.insert(m)
    }
    return models.sorted()
  }

  /// `haiyin account model <lmstudio|api> <model> [context] [opencode args...]`
  public static func launch(_ args: [String]) throws -> Never {
    guard args.count >= 2 else { throw AccountError("缺少模型来源或模型 ID") }
    guard let path = openCode else { throw AccountError("未安装 OpenCode，请先执行 brew install anomalyco/tap/opencode-v2") }

    let source = args[0].lowercased()
    let model = args[1].trimmingCharacters(in: .whitespacesAndNewlines)
    var rest = Array(args.dropFirst(2))
    var env = ProcessInfo.processInfo.environment

    switch source {
    case "lmstudio":
      let cfg = AccountManager.lmStudioConfig()
      guard LMStudioConfig.isValidLocalURL(cfg.baseURL), LMStudioClient.isChatModelID(model) else {
        throw AccountError("本地地址或模型无效")
      }
      var context: Int? = nil
      if let first = rest.first, let parsed = Int(first), parsed >= 0 {
        rest.removeFirst()
        context = parsed > 0 ? parsed : nil
      }
      let effectiveContext = context ?? cfg.preferredContextLength
      for name in ["NO_PROXY", "no_proxy"] { env[name] = "127.0.0.1,localhost,::1" }
      env["OPENCODE_CONFIG_CONTENT"] = try lmStudioConfigJSON(
        baseURL: cfg.baseURL,
        model: model,
        context: effectiveContext
      )
      accountExecProgram(path, name: "opencode", ["mini", "--standalone", "--model", "lmstudio/\(model)"] + rest, env: env)

    case "api":
      guard validModel(model), !model.hasPrefix("lmstudio/") else {
        throw AccountError("API 模型标识无效（应为 供应商/模型 格式）")
      }
      env = AccountConfig.environment(base: env, proxy: AccountConfig.effectiveProxy())
      let providerID = String(model.prefix(while: { $0 != "/" })).lowercased()

      if let builtin = BuiltinAPIProvider.find(providerID) {
        injectBuiltinKey(for: builtin, into: &env)
      } else if let custom = AccountManager.customAPIProviders().first(where: { $0.id.lowercased() == providerID }) {
        guard let key = APIKeyStore.readKey(for: custom.id), !key.isEmpty else {
          throw AccountError("请先在海印「账号与模型源 → API」为「\(custom.name)」保存 API Key")
        }
        env["OPENCODE_CONFIG_CONTENT"] = try customProvidersConfigJSON([(custom, key)])
      }

      accountExecProgram(path, name: "opencode", ["mini", "--standalone", "--model", model] + rest, env: env)

    default:
      throw AccountError("不支持的模型来源：\(source)（可选 lmstudio / api）")
    }
  }
}
