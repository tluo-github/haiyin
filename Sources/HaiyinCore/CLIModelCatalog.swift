import Foundation

/// CLI 思考强度档位（按从低到高排序）
public enum CLIEffortLevel: String, CaseIterable, Codable, Equatable, Hashable, Sendable, Comparable {
  case low
  case medium
  case high
  case xhigh
  case max

  public var displayName: String {
    switch self {
    case .low: "Low"
    case .medium: "Medium"
    case .high: "High"
    case .xhigh: "XHigh"
    case .max: "Max"
    }
  }

  public var sortOrder: Int {
    switch self {
    case .low: 0
    case .medium: 1
    case .high: 2
    case .xhigh: 3
    case .max: 4
    }
  }

  public static func < (lhs: CLIEffortLevel, rhs: CLIEffortLevel) -> Bool {
    lhs.sortOrder < rhs.sortOrder
  }

  /// 不区分大小写解析标签或参数值（如 "High" / "xhigh" / "MAX"）
  public init?(label: String) {
    switch label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
    case "low": self = .low
    case "medium": self = .medium
    case "high": self = .high
    case "xhigh": self = .xhigh
    case "max": self = .max
    default: return nil
    }
  }
}

/// CLI 模型供应商分组（仅用于图标与展示）
public enum CLIModelProvider: String, Codable, Equatable, Hashable, Sendable {
  case gemini
  case orchestrator
  case claude
}

/// 单个模型变体（对应一组可选的 modelID + effort）
public struct CLIModelVariant: Codable, Equatable, Hashable, Sendable, Identifiable {
  public var effort: CLIEffortLevel?
  public var modelID: String
  public var displayName: String

  public var id: String {
    if let effort {
      return "\(modelID)|\(effort.rawValue)"
    }
    return modelID
  }

  public init(effort: CLIEffortLevel?, modelID: String, displayName: String) {
    self.effort = effort
    self.modelID = modelID
    self.displayName = displayName
  }
}

/// 同基名模型组（多档思考强度合并为一组，无强度后缀的模型保留为单变体组）
public struct CLIModelGroup: Codable, Equatable, Hashable, Sendable, Identifiable {
  public var id: String
  public var title: String
  public var provider: CLIModelProvider
  public var variants: [CLIModelVariant]
  public var defaultVariantIndex: Int

  public init(
    id: String,
    title: String,
    provider: CLIModelProvider,
    variants: [CLIModelVariant],
    defaultVariantIndex: Int = 0
  ) {
    self.id = id
    self.title = title
    self.provider = provider
    self.variants = variants
    if variants.isEmpty {
      self.defaultVariantIndex = 0
    } else {
      self.defaultVariantIndex = min(max(defaultVariantIndex, 0), variants.count - 1)
    }
  }

  public var hasMultipleEfforts: Bool {
    variants.count > 1
  }

  public var defaultVariant: CLIModelVariant? {
    guard !variants.isEmpty else { return nil }
    let idx = min(max(defaultVariantIndex, 0), variants.count - 1)
    return variants[idx]
  }
}

/// CLI（agy / Claude Code）模型目录、输出解析、本地缓存与本机刷新原语（零 GUI 依赖）
public enum CLIModelCatalog {
  public struct CacheRecord: Codable, Equatable, Sendable {
    public var agy: [CLIModelGroup]
    public var updatedAt: Date

    public init(agy: [CLIModelGroup], updatedAt: Date = Date()) {
      self.agy = agy
      self.updatedAt = updatedAt
    }
  }

  public struct RefreshError: LocalizedError, Sendable {
    public let message: String
    public var errorDescription: String? { message }

    public init(_ message: String) {
      self.message = message
    }
  }

  public static var defaultCachePath: String {
    HaiyinPaths.stateDir + "/cli-models-cache.json"
  }

  // MARK: - 内置默认目录（冷启动零等待、无网络兜底）

  public static let defaultAgyGroups: [CLIModelGroup] = [
    makeAgyEffortGroup(
      id: "gemini-neon",
      title: "Gemini Neon",
      modelPrefix: "gemini-4-neon",
      provider: .gemini,
      efforts: [.low, .medium, .high, .xhigh],
      defaultEffort: .high
    ),
    makeAgyEffortGroup(
      id: "gemini-carbon",
      title: "Gemini Carbon",
      modelPrefix: "gemini-4-carbon",
      provider: .gemini,
      efforts: [.low, .medium, .high],
      defaultEffort: .high
    ),
    makeAgyEffortGroup(
      id: "gemini-helium",
      title: "Gemini Helium",
      modelPrefix: "gemini-4-helium",
      provider: .gemini,
      efforts: [.low, .medium, .high, .xhigh],
      defaultEffort: .high
    ),
    makeAgyEffortGroup(
      id: "gemini-hydrogen",
      title: "Gemini Hydrogen",
      modelPrefix: "gemini-4-hydrogen",
      provider: .gemini,
      efforts: [.low, .medium, .high, .xhigh],
      defaultEffort: .high
    ),
    CLIModelGroup(
      id: "orchestrator-neon",
      title: "Orchestrator (Neon)",
      provider: .orchestrator,
      variants: [
        CLIModelVariant(effort: nil, modelID: "gemini-pro-orchestrator-neon", displayName: "Orchestrator (Neon)")
      ],
      defaultVariantIndex: 0
    ),
    CLIModelGroup(
      id: "orchestrator-carbon",
      title: "Orchestrator (Carbon)",
      provider: .orchestrator,
      variants: [
        CLIModelVariant(effort: nil, modelID: "gemini-pro-orchestrator-carbon", displayName: "Orchestrator (Carbon)")
      ],
      defaultVariantIndex: 0
    ),
    makeAgyEffortGroup(
      id: "claude-opus-5-5",
      title: "Claude Opus 5.5",
      modelPrefix: "claude-opus-5-5",
      provider: .claude,
      efforts: [.low, .medium, .high],
      defaultEffort: .high
    ),
    makeAgyEffortGroup(
      id: "claude-sonnet-5-5",
      title: "Claude Sonnet 5.5",
      modelPrefix: "claude-sonnet-5-5",
      provider: .claude,
      efforts: [.low, .medium, .high],
      defaultEffort: .high
    ),
  ]

  public static let defaultClaudeGroups: [CLIModelGroup] = [
    makeClaudeEffortGroup(
      id: "claude-opus",
      title: "Opus",
      modelID: "opus",
      efforts: [.low, .medium, .high, .xhigh, .max],
      includeDefault: false,
      defaultEffort: .high
    ),
    makeClaudeEffortGroup(
      id: "claude-sonnet",
      title: "Sonnet",
      modelID: "sonnet",
      efforts: [.low, .medium, .high, .xhigh, .max],
      includeDefault: false,
      defaultEffort: .high
    ),
    makeClaudeEffortGroup(
      id: "claude-haiku",
      title: "Haiku",
      modelID: "haiku",
      efforts: [.low, .medium, .high],
      includeDefault: true,
      defaultEffort: nil
    ),
  ]

  private static func makeAgyEffortGroup(
    id: String,
    title: String,
    modelPrefix: String,
    provider: CLIModelProvider,
    efforts: [CLIEffortLevel],
    defaultEffort: CLIEffortLevel
  ) -> CLIModelGroup {
    let variants = efforts.map { level in
      CLIModelVariant(
        effort: level,
        modelID: "\(modelPrefix)-\(level.rawValue)",
        displayName: "\(title) (\(level.displayName))"
      )
    }
    let defaultIndex = efforts.firstIndex(of: defaultEffort) ?? max(0, efforts.count - 1)
    return CLIModelGroup(
      id: id,
      title: title,
      provider: provider,
      variants: variants,
      defaultVariantIndex: defaultIndex
    )
  }

  private static func makeClaudeEffortGroup(
    id: String,
    title: String,
    modelID: String,
    efforts: [CLIEffortLevel],
    includeDefault: Bool,
    defaultEffort: CLIEffortLevel?
  ) -> CLIModelGroup {
    var variants: [CLIModelVariant] = []
    if includeDefault {
      variants.append(CLIModelVariant(effort: nil, modelID: modelID, displayName: title))
    }
    variants += efforts.map { level in
      CLIModelVariant(effort: level, modelID: modelID, displayName: "\(title) (\(level.displayName))")
    }
    let defaultIndex: Int = {
      if let defaultEffort, let idx = variants.firstIndex(where: { $0.effort == defaultEffort }) {
        return idx
      }
      return 0
    }()
    return CLIModelGroup(
      id: id,
      title: title,
      provider: .claude,
      variants: variants,
      defaultVariantIndex: defaultIndex
    )
  }

  // MARK: - 工具目录读取

  /// 按工具返回模型组列表：`agy` 优先本地缓存否则回退内置列表，`claude` 返回内置列表，其余返回空数组
  public static func groups(for tool: String, cachePath: String = defaultCachePath) -> [CLIModelGroup] {
    switch tool.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
    case "agy":
      if let cached = loadCache(from: cachePath), !cached.agy.isEmpty {
        return cached.agy
      }
      return defaultAgyGroups
    case "claude":
      return defaultClaudeGroups
    default:
      return []
    }
  }

  // MARK: - 强度后缀识别与展示文案

  /// 判断模型 ID 是否已自带强度后缀（如 `gemini-4-neon-high`），避免 `agy` 同时传 `--model` 和 `--effort` 冲突
  public static func hasEffortSuffix(_ modelID: String) -> Bool {
    inferredEffort(from: modelID) != nil
  }

  /// 从带强度后缀的模型 ID 提取对应档位（如 `gemini-4-neon-xhigh` -> `.xhigh`）
  public static func inferredEffort(from modelID: String) -> CLIEffortLevel? {
    let lower = modelID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !lower.isEmpty else { return nil }
    for level in CLIEffortLevel.allCases {
      if lower.hasSuffix("-\(level.rawValue)") {
        return level
      }
    }
    return nil
  }

  /// 给定工具、模型 ID 与思考强度，返回结构化展示部件 `(主标题, 强度展示名)`
  public static func displayParts(
    tool: String,
    modelID: String?,
    effort: String?,
    groups: [CLIModelGroup]? = nil
  ) -> (title: String, effortLabel: String?) {
    let mdl = modelID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let effRaw = effort?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let effLevel = CLIEffortLevel(label: effRaw)
    let explicitEffortLabel = effLevel?.displayName ?? (effRaw.isEmpty ? nil : effRaw)

    if mdl.isEmpty {
      if let label = explicitEffortLabel {
        return ("默认模型", label)
      }
      return ("默认模型", nil)
    }

    let catalog = groups ?? Self.groups(for: tool)
    for group in catalog {
      if let exact = group.variants.first(where: { variant in
        variant.modelID == mdl && (effLevel == nil || variant.effort == effLevel)
      }) {
        let label = exact.effort?.displayName ?? explicitEffortLabel
        return (group.title, label)
      }
      if let byModel = group.variants.first(where: { $0.modelID == mdl }) {
        let label = explicitEffortLabel ?? byModel.effort?.displayName
        return (group.title, label)
      }
    }

    let inferred = inferredEffort(from: mdl)?.displayName
    if let label = explicitEffortLabel, inferred == nil {
      return (mdl, label)
    }
    return (mdl, nil)
  }

  /// 给定工具、模型 ID 与思考强度，返回胶囊完整展示文案（如 `Gemini Neon · High`、`Orchestrator (Neon)`、`默认模型`）
  public static func displayLabel(
    tool: String,
    modelID: String?,
    effort: String?,
    groups: [CLIModelGroup]? = nil
  ) -> String {
    let parts = displayParts(tool: tool, modelID: modelID, effort: effort, groups: groups)
    if let eff = parts.effortLabel, !eff.isEmpty {
      return "\(parts.title) · \(eff)"
    }
    return parts.title
  }

  // MARK: - 解析 `agy models` 输出

  private static let ansiCSI = try! NSRegularExpression(pattern: "\u{001B}\\[[0-9;?]*[ -/]*[@-~]")
  private static let ansiOSC = try! NSRegularExpression(pattern: "\u{001B}\\][^\u{0007}\u{001B}]*(?:\u{0007}|\u{001B}\\\\)")
  private static let modelRowRegex = try! NSRegularExpression(pattern: "^([A-Za-z0-9][A-Za-z0-9._:/-]*)\\s+(.+)$")
  private static let trailingParenRegex = try! NSRegularExpression(pattern: "^(.+?)\\s*\\(([^()]+)\\)\\s*$")

  private static let headerKeywords: Set<String> = [
    "id", "model", "model_id", "model-id", "name", "models",
  ]

  /// 解析 `agy models` 标准输出：清洗终端 spinner / ANSI / `\r` 控制符，按基名合并思考强度并由低到高排序
  public static func parseAgyModelsOutput(_ raw: String) -> [CLIModelGroup] {
    let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n")
    let rawLines = normalized.components(separatedBy: "\n")

    struct GroupBucket {
      var id: String
      var title: String
      var provider: CLIModelProvider
      var variants: [CLIModelVariant]
    }

    var order: [String] = []
    var buckets: [String: GroupBucket] = [:]

    for rawLine in rawLines {
      // 处理终端 spinner 通过 `\r` 覆盖同一行的情况：取最后一个非空有效段
      let segments = rawLine.components(separatedBy: "\r")
      var cleanedLine = ""
      for seg in segments.reversed() {
        let stripped = stripTerminalArtifacts(seg)
        if !stripped.isEmpty {
          cleanedLine = stripped
          break
        }
      }
      guard !cleanedLine.isEmpty else { continue }

      guard let (modelID, displayName) = parseModelRow(cleanedLine) else { continue }

      let (baseTitle, effort) = splitDisplayNameAndEffort(displayName)
      let key = baseTitle.lowercased()
      let variant = CLIModelVariant(effort: effort, modelID: modelID, displayName: displayName)

      if var bucket = buckets[key] {
        if !bucket.variants.contains(where: { $0.modelID == variant.modelID && $0.effort == variant.effort }) {
          bucket.variants.append(variant)
          buckets[key] = bucket
        }
      } else {
        order.append(key)
        buckets[key] = GroupBucket(
          id: groupIdentifier(from: baseTitle),
          title: baseTitle,
          provider: inferProvider(title: baseTitle, modelID: modelID),
          variants: [variant]
        )
      }
    }

    return order.compactMap { key in
      guard var bucket = buckets[key], !bucket.variants.isEmpty else { return nil }
      bucket.variants.sort { lhs, rhs in
        switch (lhs.effort, rhs.effort) {
        case (nil, nil): return lhs.modelID < rhs.modelID
        case (nil, .some): return true
        case (.some, nil): return false
        case let (.some(a), .some(b)):
          if a != b { return a < b }
          return lhs.modelID < rhs.modelID
        }
      }
      let defaultIndex: Int = {
        if let highIdx = bucket.variants.firstIndex(where: { $0.effort == .high }) { return highIdx }
        if let medIdx = bucket.variants.firstIndex(where: { $0.effort == .medium }) { return medIdx }
        return 0
      }()
      return CLIModelGroup(
        id: bucket.id,
        title: bucket.title,
        provider: bucket.provider,
        variants: bucket.variants,
        defaultVariantIndex: defaultIndex
      )
    }
  }

  private static func stripTerminalArtifacts(_ line: String) -> String {
    let range = NSRange(line.startIndex..., in: line)
    let withoutOSC = ansiOSC.stringByReplacingMatches(in: line, range: range, withTemplate: "")
    let range2 = NSRange(withoutOSC.startIndex..., in: withoutOSC)
    let withoutCSI = ansiCSI.stringByReplacingMatches(in: withoutOSC, range: range2, withTemplate: "")

    // 过滤控制字符与终端 Braille spinner（U+2800...U+28FF）
    let filteredScalars = withoutCSI.unicodeScalars.filter { scalar in
      if scalar.value >= 0x2800 && scalar.value <= 0x28FF { return false }
      if scalar.value == 0x09 { return true }
      if scalar.value < 0x20 || scalar.value == 0x7F { return false }
      return true
    }
    return String(String.UnicodeScalarView(filteredScalars)).trimmingCharacters(in: .whitespaces)
  }

  private static func parseModelRow(_ line: String) -> (modelID: String, displayName: String)? {
    let range = NSRange(line.startIndex..., in: line)
    guard let match = modelRowRegex.firstMatch(in: line, range: range),
          let idRange = Range(match.range(at: 1), in: line),
          let nameRange = Range(match.range(at: 2), in: line) else {
      return nil
    }
    let modelID = String(line[idRange]).trimmingCharacters(in: .whitespaces)
    let displayName = String(line[nameRange]).trimmingCharacters(in: .whitespaces)
    guard modelID.count >= 2, !displayName.isEmpty else { return nil }
    let lowerID = modelID.lowercased()
    if headerKeywords.contains(lowerID) { return nil }
    if lowerID.hasPrefix("http://") || lowerID.hasPrefix("https://") { return nil }
    if modelID.hasSuffix(":") || modelID.hasSuffix(".") { return nil }
    if modelID.allSatisfy({ $0 == "-" || $0 == "=" || $0 == "_" }) { return nil }
    if displayName.allSatisfy({ $0 == "-" || $0 == "=" || $0 == "_" }) { return nil }
    // agy 模型 ID 含连字符或斜杠/下划线；排除普通英文句子误匹配
    guard modelID.contains("-") || modelID.contains("/") || modelID.contains("_") else {
      return nil
    }
    return (modelID, displayName)
  }

  private static func splitDisplayNameAndEffort(_ displayName: String) -> (baseTitle: String, effort: CLIEffortLevel?) {
    let range = NSRange(displayName.startIndex..., in: displayName)
    if let match = trailingParenRegex.firstMatch(in: displayName, range: range),
       let baseRange = Range(match.range(at: 1), in: displayName),
       let parenRange = Range(match.range(at: 2), in: displayName) {
      let inner = String(displayName[parenRange])
      if let effort = CLIEffortLevel(label: inner) {
        let base = String(displayName[baseRange]).trimmingCharacters(in: .whitespaces)
        if !base.isEmpty {
          return (base, effort)
        }
      }
    }
    return (displayName, nil)
  }

  private static func inferProvider(title: String, modelID: String) -> CLIModelProvider {
    let combined = "\(title) \(modelID)".lowercased()
    if combined.contains("orchestrator") { return .orchestrator }
    if combined.contains("claude") { return .claude }
    return .gemini
  }

  private static func groupIdentifier(from title: String) -> String {
    let lower = title.lowercased()
    let mapped = lower.map { ch -> Character in
      if ch.isASCII && (ch.isLetter || ch.isNumber) { return ch }
      return "-"
    }
    let collapsed = String(mapped)
      .split(separator: "-")
      .joined(separator: "-")
    return collapsed.isEmpty ? HaiyinPaths.sanitizeFileName(title) : collapsed
  }

  // MARK: - 本地缓存读写

  public static func loadCache(from path: String = defaultCachePath) -> CacheRecord? {
    guard let data = FileManager.default.contents(atPath: path) else { return nil }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return try? decoder.decode(CacheRecord.self, from: data)
  }

  public static func saveCache(_ record: CacheRecord, to path: String = defaultCachePath) throws {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    let data = try encoder.encode(record)
    try HaiyinPaths.atomicWrite(data, to: path)
  }

  // MARK: - 通过本机官方 CLI 刷新 `agy models`

  /// 调用本机 `agy models` 刷新模型目录并写入本地缓存；失败时抛错且不覆写旧缓存。
  /// 绝不直接发起 HTTP 请求，仅启动用户指定的本机官方 CLI 可执行文件。
  public static func refreshAgyModels(
    binary: String,
    environment: [String: String] = ProcessInfo.processInfo.environment,
    cachePath: String = defaultCachePath,
    timeout: TimeInterval = 15
  ) throws -> [CLIModelGroup] {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: binary)
    proc.arguments = ["models"]
    proc.environment = environment

    let outPipe = Pipe()
    let errPipe = Pipe()
    proc.standardInput = FileHandle.nullDevice
    proc.standardOutput = outPipe
    proc.standardError = errPipe

    do {
      try proc.run()
    } catch {
      throw RefreshError("无法启动 agy：\(error.localizedDescription)")
    }

    var outData = Data()
    var errData = Data()
    let ioGroup = DispatchGroup()
    ioGroup.enter()
    DispatchQueue.global(qos: .userInitiated).async {
      outData = outPipe.fileHandleForReading.readDataToEndOfFile()
      ioGroup.leave()
    }
    ioGroup.enter()
    DispatchQueue.global(qos: .userInitiated).async {
      errData = errPipe.fileHandleForReading.readDataToEndOfFile()
      ioGroup.leave()
    }

    let deadline = Date().addingTimeInterval(max(1, timeout))
    while proc.isRunning && Date() < deadline {
      Thread.sleep(forTimeInterval: 0.05)
    }
    if proc.isRunning {
      proc.terminate()
      Thread.sleep(forTimeInterval: 0.15)
      if proc.isRunning { kill(proc.processIdentifier, SIGKILL) }
      _ = ioGroup.wait(timeout: .now() + 1)
      throw RefreshError("读取 agy 模型列表超时，请检查代理或稍后重试")
    }
    _ = ioGroup.wait(timeout: .now() + 2)

    let stdoutText = String(decoding: outData, as: UTF8.self)
    let stderrText = String(decoding: errData, as: UTF8.self)

    var parsed = parseAgyModelsOutput(stdoutText)
    if parsed.isEmpty && !stderrText.isEmpty {
      parsed = parseAgyModelsOutput(stdoutText + "\n" + stderrText)
    }

    guard proc.terminationStatus == 0 || !parsed.isEmpty else {
      let detail = stripTerminalArtifacts(stderrText.isEmpty ? stdoutText : stderrText)
      let firstLine = detail.components(separatedBy: .newlines).first(where: { !$0.isEmpty }) ?? "退出码 \(proc.terminationStatus)"
      throw RefreshError("刷新 agy 模型失败：\(firstLine)")
    }
    guard !parsed.isEmpty else {
      throw RefreshError("未能从 agy models 输出中解析到模型列表")
    }

    try saveCache(CacheRecord(agy: parsed, updatedAt: Date()), to: cachePath)
    return parsed
  }
}
