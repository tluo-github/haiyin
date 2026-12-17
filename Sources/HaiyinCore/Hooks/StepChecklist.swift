import Foundation

/// 每个账号的规则文件和设置可能分别共享，逐个解析后再去重。
public struct StepChecklist {
  public static let flag = "CLAUDE_CODE_ENABLE_TODO_TOOLS"
  private let tool: AITool
  private let rules: Set<String>
  private let settings: Set<String>

  public init(tool: AITool, home: String = HaiyinPaths.home, base: String = HaiyinPaths.base) {
    self.tool = tool
    let targets = HookInstaller.discoverTargets(tools: [tool], homeDir: home, haiyinBaseDir: base, includeMissingTools: true)
    settings = tool == .claude ? Set(targets.map { HookInstaller.resolveTargetRealPath($0.path) }) : []
    rules = Set(targets.map {
      let dir = ($0.path as NSString).deletingLastPathComponent
      return HookInstaller.resolveTargetRealPath(dir + (tool == .claude ? "/CLAUDE.md" : "/AGENTS.md"))
    })
  }

  public static func supportsClaude(_ binary: String) -> Bool {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: binary), options: .alwaysMapped) else { return false }
    return data.range(of: Data(flag.utf8)) != nil
  }

  private var instruction: String {
    let steps = tool == .claude
      ? "TaskCreate 列出步骤（标题用中文），做的过程中用 TaskUpdate 更新状态（开始做标 in_progress，做完标 completed）"
      : "update_plan 列出步骤（标题用中文），做的过程中随时更新每步状态"
    return "多步骤的活（3 步及以上）开工前先用 \(steps)。海印会把它显示成进度条。"
  }

  private static let start = "<!-- haiyin:steps -->"
  private static let end = "<!-- /haiyin:steps -->"

  // 旧段只认对应工具的清单说明，保留同名的其他章节和后面的用户文字。
  private func blocks(_ text: String) -> [NSRange] {
    let keyword = tool == .claude ? "TaskCreate" : "update_plan"
    let marked = #"^<!-- haiyin:steps -->[ \t]*\r?\n(?:(?!<!-- haiyin:steps -->)[\s\S])*?^<!-- /haiyin:steps -->[ \t]*(?:\r?\n|$)"#
    let legacy = #"^# 步骤清单[ \t]*\r?\n(?:[ \t]*\r?\n)*多步骤的活[^\r\n]*"# + keyword + #"[^\r\n]*(?:\r?\n|$)"#
    let regex = try! NSRegularExpression(pattern: marked + "|" + legacy, options: .anchorsMatchLines)
    return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).map(\.range)
  }

  private func read(_ path: String) throws -> String {
    guard FileManager.default.fileExists(atPath: path) else { return "" }
    return try String(contentsOfFile: path, encoding: .utf8)
  }

  public var enabled: Bool {
    guard tool == .claude || tool == .codex else { return tool == .agy }
    return rules.allSatisfy { path in
      guard let text = try? read(path) else { return false }
      return !blocks(text).isEmpty
    } && settings.allSatisfy { path in
      let root = try? HookInstaller.loadJSONObjectOrEmpty(at: path)
      return (root?["env"] as? [String: Any])?[Self.flag] as? String == "1"
    }
  }

  @discardableResult
  public func setEnabled(_ on: Bool, claudeBinary: String? = nil) throws -> Int {
    guard tool == .claude || tool == .codex else { return 0 }
    if on && tool == .claude && !Self.supportsClaude(claudeBinary ?? "") {
      throw HaiyinError.invalidArgument("这个版本不支持")
    }
    guard rules.isDisjoint(with: settings) else {
      throw HaiyinError.invalidArgument("规则和设置指向同一个文件，请检查软链接")
    }
    var changes: [String: Data] = [:]
    for path in settings {
      var root = try HookInstaller.loadJSONObjectOrEmpty(at: path)
      guard root["env"] == nil || root["env"] is [String: Any] else {
        throw HaiyinError.invalidArgument("\(path) 里的 env 格式有误")
      }
      var env = root["env"] as? [String: Any] ?? [:]
      guard (env[Self.flag] as? String == "1") != on else { continue }
      env[Self.flag] = on ? "1" : nil
      root["env"] = env.isEmpty ? nil : env
      var data = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
      data.append(10)
      changes[path] = data
    }
    for path in rules {
      let old = try read(path)
      let ranges = blocks(old)
      guard on == ranges.isEmpty else { continue }
      let next = NSMutableString(string: old)
      if on {
        if !old.isEmpty && !old.hasSuffix("\n") { next.append("\n") }
        next.append("\(Self.start)\n# 步骤清单\n\n\(instruction)\n\(Self.end)\n")
      } else {
        for range in ranges.reversed() { next.deleteCharacters(in: range) }
      }
      changes[path] = Data((next as String).utf8)
    }
    // 全部校验、备份成功后才落盘。
    for path in changes.keys {
      guard !path.hasSuffix("/config.toml"), (try? FileManager.default.destinationOfSymbolicLink(atPath: path)) == nil else {
        throw HaiyinError.invalidArgument("请检查软链接：\(path)")
      }
      _ = try HookInstaller.backupOnceIfNeeded(at: path)
    }
    for (path, data) in changes { try HaiyinPaths.atomicWrite(data, to: path) }
    return changes.count
  }
}
