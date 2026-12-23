import HaiyinCore
import Foundation

/// `haiyin hook` 命令入口：
/// - `haiyin hook <claude|codex|agy>`：由 AI CLI 的 hook 调起，读 stdin JSON，落盘 `~/.haiyin/hooks/`，不输出任何字符、出错也静默 exit 0、绝不联网
/// - `haiyin hook install [claude|codex|agy] [--json]`：合并写入各家配置（带 `# haiyin-hook` 标记，不动他人条目，首次改写前自动备份）
/// - `haiyin hook uninstall [claude|codex|agy] [--json]`：只移除带 `# haiyin-hook` 标记的条目
/// - `haiyin hook status [claude|codex|agy] [--json]`：查看三家安装状态与活跃 hook 快照数
enum HookCommand {

  static func run(_ args: [String]) -> Int32 {
    guard let sub = args.first else {
      if let text = HaiyinHelp.detail(for: "hook") { print(text) }
      return 0
    }

    // 高频静默入口：AI CLI 每次事件都会调用，必须零输出、零报错、极速退出
    // 本机翻译常驻进程带 HAIYIN_SERVE=1，直接忽略，避免被当成普通会话写入 ~/.haiyin/hooks/
    switch sub.lowercased() {
    case "claude":
      if ProcessInfo.processInfo.environment["HAIYIN_SERVE"] == "1" { return 0 }
      return ingestQuietly(.claude)
    case "codex":
      if ProcessInfo.processInfo.environment["HAIYIN_SERVE"] == "1" { return 0 }
      return ingestQuietly(.codex)
    case "agy":
      if ProcessInfo.processInfo.environment["HAIYIN_SERVE"] == "1" { return 0 }
      return ingestQuietly(.agy)
    case "opencode":
      if ProcessInfo.processInfo.environment["HAIYIN_SERVE"] == "1" { return 0 }
      return ingestQuietly(.opencode)
    default:
      break
    }

    let rest = Array(args.dropFirst())
    let jsonMode = rest.contains("--json")
    let rawTools = rest.filter { !$0.hasPrefix("-") }
    var tools: [AITool] = []
    for raw in rawTools {
      guard let t = AITool(rawValue: raw.lowercased()), t != .unknown else {
        writeErr("不支持的工具名：\(raw)（可选 claude / codex / agy / opencode）")
        return 1
      }
      if !tools.contains(t) { tools.append(t) }
    }
    let toolFilter: [AITool]? = tools.isEmpty ? nil : tools

    do {
      switch sub {
      case "install":
        let items = try HookInstaller.install(tools: toolFilter)
        if jsonMode {
          try writeJSON(items)
        } else {
          printOperations(items, verb: "安装")
        }
        return 0

      case "uninstall":
        let items = try HookInstaller.uninstall(tools: toolFilter)
        if jsonMode {
          try writeJSON(items)
        } else {
          printOperations(items, verb: "卸载")
        }
        return 0

      case "status":
        let summary = HookInstaller.status(tools: toolFilter)
        if jsonMode {
          try writeJSON(summary)
        } else {
          printStatus(summary)
        }
        return 0

      default:
        writeErr("未知 hook 子命令：\(sub)\n运行 haiyin hook -h 查看用法。")
        return 1
      }
    } catch {
      writeErr("hook \(sub) 失败：\(error.localizedDescription)")
      return 1
    }
  }

  /// 铁律：不联网、stdout/stderr 一字不吐、任何异常静默 exit 0
  private static func ingestQuietly(_ tool: AITool) -> Int32 {
    let data = FileHandle.standardInput.readDataToEndOfFile()
    let env = ProcessInfo.processInfo.environment
    let now = Date()
    let prevState = MQHookBridge.readPreviousState(tool: tool, stdinData: data, env: env, now: now)
    if let record = HookStore.ingest(tool: tool, stdinData: data, env: env, now: now) {
      _ = MQHookBridge.handleIngestedHook(
        record: record,
        previousState: prevState,
        now: now
      )
    }
    return 0
  }

  private static func printOperations(_ items: [HookOperationItem], verb: String) {
    if items.isEmpty {
      print("没有发现需要\(verb)的 AI CLI 配置目录。")
      return
    }
    var hasCodexTrustNote = false
    for item in items {
      let tag: String = {
        switch item.action {
        case "installed": "已安装"
        case "updated": "已更新"
        case "unchanged": "已是最新"
        case "removed": "已卸载"
        case "skipped": "已跳过"
        default: item.action
        }
      }()
      let bak = item.backedUp ? "（已备份 .haiyin-bak）" : ""
      let note = item.note.map { " — \($0)" } ?? ""
      print("  [\(tag)] \(item.label)：\(HaiyinPaths.pretty(item.path))\(bak)\(note)")
      if item.tool == .codex && (item.action == "installed" || item.action == "updated") {
        hasCodexTrustNote = true
      }
    }
    if hasCodexTrustNote {
      print("\n提示：Codex 启用了 hook 信任机制。下次启动 Codex 时，请在「Hooks need review」提示中选择「Trust all and continue」（或在会话内输入 /hooks 确认一次）即可生效。")
    }
  }

  private static func printStatus(_ summary: HookStatusSummary) {
    print("hooks 判状态开关：\(summary.hooksEnabled ? "开启" : "关闭")")
    print("当前活跃 hook 快照：\(summary.activeStateCount) 个（\(HaiyinPaths.pretty(HaiyinPaths.hooksStateDir))）")
    if summary.targets.isEmpty {
      print("未检测到已安装的 Claude / Codex / agy / OpenCode 配置目录。")
      return
    }
    for t in summary.targets {
      let state = t.installed ? "✓ 已安装" : "✗ 未安装"
      let bak = t.hasBackup ? " · 有备份" : ""
      let note = t.note.map { " · \($0)" } ?? ""
      print("  \(state) | \(t.label) | \(HaiyinPaths.pretty(t.path))\(bak)\(note)")
    }
  }

  private static func writeJSON<T: Encodable>(_ value: T) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    let data = try encoder.encode(value)
    if let text = String(data: data, encoding: .utf8) {
      print(text)
    }
  }

  private static func writeErr(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
  }
}
