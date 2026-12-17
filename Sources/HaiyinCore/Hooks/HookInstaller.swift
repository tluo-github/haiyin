import Foundation

/// 单个配置文件的 hooks 安装状态
public struct HookTargetStatus: Codable, Hashable, Sendable {
  public var tool: AITool
  public var label: String
  public var path: String
  public var exists: Bool
  public var installed: Bool
  public var sharedWithPrimary: Bool
  public var hasBackup: Bool
  /// Codex 专用：hooks.json 已写入但同目录 config.toml 尚未记录全部对应条目的 trusted_hash
  public var needsTrustConfirm: Bool
  public var note: String?

  public init(
    tool: AITool,
    label: String,
    path: String,
    exists: Bool,
    installed: Bool,
    sharedWithPrimary: Bool = false,
    hasBackup: Bool = false,
    needsTrustConfirm: Bool = false,
    note: String? = nil
  ) {
    self.tool = tool
    self.label = label
    self.path = path
    self.exists = exists
    self.installed = installed
    self.sharedWithPrimary = sharedWithPrimary
    self.hasBackup = hasBackup
    self.needsTrustConfirm = needsTrustConfirm
    self.note = note
  }
}

/// 单次安装 / 卸载对一个配置文件的操作结果
public struct HookOperationItem: Codable, Hashable, Sendable {
  public var tool: AITool
  public var label: String
  public var path: String
  /// "installed" / "updated" / "unchanged" / "removed" / "skipped"
  public var action: String
  public var backedUp: Bool
  public var note: String?

  public init(
    tool: AITool,
    label: String,
    path: String,
    action: String,
    backedUp: Bool = false,
    note: String? = nil
  ) {
    self.tool = tool
    self.label = label
    self.path = path
    self.action = action
    self.backedUp = backedUp
    self.note = note
  }
}

/// `haiyin hook status` 汇总结构
public struct HookStatusSummary: Codable, Hashable, Sendable {
  public var hooksEnabled: Bool
  public var activeStateCount: Int
  public var targets: [HookTargetStatus]

  public init(hooksEnabled: Bool, activeStateCount: Int, targets: [HookTargetStatus]) {
    self.hooksEnabled = hooksEnabled
    self.activeStateCount = activeStateCount
    self.targets = targets
  }
}

/// 三家 AI CLI hooks 配置的安装、卸载与状态检查：
/// - 仅写入带 `# haiyin-hook` 标记且只调用 `haiyin hook <工具>` 的条目
/// - 合并写入，保留知量（Quotlet）、iTerm2 及用户的全部原有条目与顺序
/// - 首次改写前自动备份为 `<原文件>.haiyin-bak`
public enum HookInstaller {
  public static let marker = "# haiyin-hook"
  public static let backupSuffix = ".haiyin-bak"
  public static let agyHookKey = "haiyin"
  public static let openCodePluginDirName = "haiyin-hook"
  public static let openCodePluginEntryName = "server.js"

  public static let claudeEvents = [
    "SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse",
    "PermissionRequest", "Notification", "Stop", "StopFailure", "SessionEnd"
  ]

  public static let codexEvents = [
    "SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse",
    "PermissionRequest", "Stop", "SessionEnd"
  ]

  /// 这些事件在 Claude / Codex 中按常规带 `"matcher": ""`；其余事件（UserPromptSubmit / Stop / StopFailure）直接放 `hooks`
  private static let matcherEvents: Set<String> = [
    "SessionStart", "SessionEnd", "PreToolUse", "PostToolUse", "PermissionRequest", "Notification"
  ]

  /// 构造统一写入各家配置的命令字符串：`'<家目录>/.haiyin/bin/haiyin' hook <工具>   # haiyin-hook`
  public static func hookCommand(for tool: AITool, cliPath: String = HaiyinPaths.haiyinCLIPath) -> String {
    "\(HaiyinPaths.shellQuote(cliPath)) hook \(tool.rawValue)   \(marker)"
  }

  public struct TargetSpec: Hashable, Sendable {
    public var tool: AITool
    public var label: String
    public var path: String
    public var sharedWithPrimary: Bool
    public var primaryPath: String?
  }

  /// 发现三家需要管理的配置文件路径（含主配置、海印多账号目录 `~/.haiyin/accounts/`、旧 `~/.config/clix/` 目录）
  public static func discoverTargets(
    tools: [AITool]? = nil,
    homeDir: String = HaiyinPaths.home,
    haiyinBaseDir: String = HaiyinPaths.base,
    includeMissingTools: Bool = false
  ) -> [TargetSpec] {
    let want: [AITool] = (tools?.isEmpty == false) ? tools! : [.claude, .codex, .agy, .opencode]
    let fm = FileManager.default
    var out: [TargetSpec] = []

    func isToolPresent(_ tool: AITool) -> Bool {
      if includeMissingTools { return true }
      switch tool {
      case .claude:
        return fm.fileExists(atPath: homeDir + "/.claude") || findBinary("claude", homeDir: homeDir) != nil
      case .codex:
        return fm.fileExists(atPath: homeDir + "/.codex") || findBinary("codex", homeDir: homeDir) != nil
      case .agy:
        return fm.fileExists(atPath: homeDir + "/.gemini") || findBinary("agy", homeDir: homeDir) != nil
      case .opencode:
        return fm.fileExists(atPath: homeDir + "/.config/opencode")
          || fm.isExecutableFile(atPath: homeDir + "/.opencode/bin/opencode")
          || findBinary("opencode", homeDir: homeDir) != nil
      case .unknown:
        return false
      }
    }

    func collectProfileFiles(tool: AITool, fileName: String, primaryPath: String, rootDirs: [(root: String, sourceTag: String)]) {
      var seenRealPaths = Set<String>([resolveTargetRealPath(primaryPath)])
      var seenPaths = Set<String>([primaryPath])

      for (root, sourceTag) in rootDirs {
        guard let names = try? fm.contentsOfDirectory(atPath: root) else { continue }
        for name in names.sorted() where !name.hasPrefix(".") {
          let dir = root + "/" + name
          var isDir: ObjCBool = false
          guard fm.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue else { continue }
          let file = dir + "/" + fileName
          guard seenPaths.insert(file).inserted else { continue }
          let real = resolveTargetRealPath(file)
          let duplicate = !seenRealPaths.insert(real).inserted
          out.append(TargetSpec(
            tool: tool,
            label: "\(tool.displayName)（\(sourceTag) \(name)）",
            path: file,
            sharedWithPrimary: duplicate,
            primaryPath: duplicate ? real : nil
          ))
        }
      }
    }

    for tool in want where isToolPresent(tool) {
      switch tool {
      case .claude:
        let primary = homeDir + "/.claude/settings.json"
        out.append(TargetSpec(tool: .claude, label: "Claude（主账号）", path: primary, sharedWithPrimary: false, primaryPath: nil))
        collectProfileFiles(
          tool: .claude,
          fileName: "settings.json",
          primaryPath: primary,
          rootDirs: [
            (haiyinBaseDir + "/accounts/claude", "账号"),
            (homeDir + "/.config/clix/claude", "clix")
          ]
        )

      case .codex:
        let primary = homeDir + "/.codex/hooks.json"
        out.append(TargetSpec(tool: .codex, label: "Codex（主账号）", path: primary, sharedWithPrimary: false, primaryPath: nil))
        collectProfileFiles(
          tool: .codex,
          fileName: "hooks.json",
          primaryPath: primary,
          rootDirs: [
            (haiyinBaseDir + "/accounts/codex", "账号"),
            (homeDir + "/.config/clix/codex", "clix")
          ]
        )

      case .agy:
        let primary = homeDir + "/.gemini/config/hooks.json"
        out.append(TargetSpec(tool: .agy, label: "agy（全局）", path: primary, sharedWithPrimary: false, primaryPath: nil))

      case .opencode:
        let primary = homeDir + "/.config/opencode/plugins/\(openCodePluginDirName)/\(openCodePluginEntryName)"
        out.append(TargetSpec(tool: .opencode, label: "OpenCode（全局插件）", path: primary, sharedWithPrimary: false, primaryPath: nil))

      case .unknown:
        break
      }
    }

    return out
  }

  // MARK: - 批量安装 / 卸载 / 状态

  @discardableResult
  public static func install(
    tools: [AITool]? = nil,
    cliPath: String = HaiyinPaths.haiyinCLIPath,
    homeDir: String = HaiyinPaths.home,
    haiyinBaseDir: String = HaiyinPaths.base,
    includeMissingTools: Bool = false
  ) throws -> [HookOperationItem] {
    let explicit = tools?.isEmpty == false
    let targets = discoverTargets(
      tools: tools,
      homeDir: homeDir,
      haiyinBaseDir: haiyinBaseDir,
      includeMissingTools: includeMissingTools || explicit
    )
    var results: [HookOperationItem] = []
    for target in targets {
      if target.sharedWithPrimary {
        results.append(HookOperationItem(
          tool: target.tool,
          label: target.label,
          path: target.path,
          action: "skipped",
          backedUp: false,
          note: "软链接共享主账号配置"
        ))
        continue
      }
      let item: HookOperationItem
      switch target.tool {
      case .claude, .codex:
        item = try installClaudeOrCodexFile(at: target.path, tool: target.tool, label: target.label, cliPath: cliPath)
      case .agy:
        item = try installAgyFile(at: target.path, label: target.label, cliPath: cliPath)
      case .opencode:
        item = try installOpenCodePlugin(at: target.path, label: target.label, cliPath: cliPath)
      case .unknown:
        continue
      }
      results.append(item)
    }
    return results
  }

  /// App 启动时自动补装缺少的 hooks（只给已安装的工具补装，静默处理异常）
  @discardableResult
  public static func installMissingIfNeeded(
    cliPath: String = HaiyinPaths.haiyinCLIPath,
    homeDir: String = HaiyinPaths.home,
    haiyinBaseDir: String = HaiyinPaths.base
  ) -> [HookOperationItem] {
    (try? install(
      tools: nil,
      cliPath: cliPath,
      homeDir: homeDir,
      haiyinBaseDir: haiyinBaseDir,
      includeMissingTools: false
    )) ?? []
  }

  @discardableResult
  public static func uninstall(
    tools: [AITool]? = nil,
    homeDir: String = HaiyinPaths.home,
    haiyinBaseDir: String = HaiyinPaths.base
  ) throws -> [HookOperationItem] {
    let targets = discoverTargets(
      tools: tools,
      homeDir: homeDir,
      haiyinBaseDir: haiyinBaseDir,
      includeMissingTools: tools?.isEmpty == false
    )
    var results: [HookOperationItem] = []
    for target in targets {
      if target.sharedWithPrimary {
        results.append(HookOperationItem(
          tool: target.tool,
          label: target.label,
          path: target.path,
          action: "skipped",
          backedUp: false,
          note: "软链接共享主账号配置"
        ))
        continue
      }
      let item: HookOperationItem
      switch target.tool {
      case .claude, .codex:
        item = try uninstallClaudeOrCodexFile(at: target.path, tool: target.tool, label: target.label)
      case .agy:
        item = try uninstallAgyFile(at: target.path, label: target.label)
      case .opencode:
        item = try uninstallOpenCodePlugin(at: target.path, label: target.label)
      case .unknown:
        continue
      }
      results.append(item)
    }
    return results
  }

  public static func status(
    tools: [AITool]? = nil,
    homeDir: String = HaiyinPaths.home,
    haiyinBaseDir: String = HaiyinPaths.base
  ) -> HookStatusSummary {
    let fm = FileManager.default
    let targets = discoverTargets(
      tools: tools,
      homeDir: homeDir,
      haiyinBaseDir: haiyinBaseDir,
      includeMissingTools: tools?.isEmpty == false
    )
    var statuses: [HookTargetStatus] = []
    for target in targets {
      let checkPath = resolveTargetRealPath(target.sharedWithPrimary ? (target.primaryPath ?? target.path) : target.path)
      let exists = fm.fileExists(atPath: checkPath)
      let hasBackup = fm.fileExists(atPath: checkPath + backupSuffix)
      let installed: Bool
      var needsTrust = false
      var note: String? = target.sharedWithPrimary ? "与已有配置指向同一真实文件" : nil

      switch target.tool {
      case .claude, .codex:
        installed = isInstalledInClaudeOrCodex(at: checkPath, tool: target.tool)
        if target.tool == .codex && installed {
          needsTrust = codexNeedsTrustConfirmation(hooksFilePath: target.path)
          if needsTrust {
            let trustHint = "需在 Codex 启动提示中选 Trust all and continue（或输入 /hooks）确认一次"
            note = note.map { "\($0)；\(trustHint)" } ?? trustHint
          }
        }
      case .agy:
        installed = isInstalledInAgy(at: checkPath)
      case .opencode:
        installed = isInstalledInOpenCode(at: checkPath)
      case .unknown:
        installed = false
      }

      statuses.append(HookTargetStatus(
        tool: target.tool,
        label: target.label,
        path: target.path,
        exists: exists,
        installed: installed,
        sharedWithPrimary: target.sharedWithPrimary,
        hasBackup: hasBackup,
        needsTrustConfirm: needsTrust,
        note: note
      ))
    }

    let hooksDir = haiyinBaseDir + "/hooks"
    let activeCount = HookStore.shared.loadStates(hooksDir: hooksDir).count
    let enabled = HaiyinPaths.useHooksForStatus(configFile: haiyinBaseDir + "/config.json")
    return HookStatusSummary(hooksEnabled: enabled, activeStateCount: activeCount, targets: statuses)
  }

  // MARK: - 单文件合并写入与卸载（可供单测直接操作临时文件）

  public static func installClaudeOrCodexFile(
    at path: String,
    tool: AITool,
    label: String? = nil,
    cliPath: String = HaiyinPaths.haiyinCLIPath
  ) throws -> HookOperationItem {
    let realPath = resolveTargetRealPath(path)
    let events = (tool == .codex) ? codexEvents : claudeEvents
    let cmd = hookCommand(for: tool, cliPath: cliPath)
    let displayLabel = label ?? tool.displayName

    var root = try loadJSONObjectOrEmpty(at: realPath)
    var hooks = (root["hooks"] as? [String: Any]) ?? [:]
    var changed = false
    var hadExistingManaged = false

    for event in events {
      var groups = (hooks[event] as? [[String: Any]]) ?? []
      var foundManaged = false
      var updatedEvent = false

      for gi in groups.indices {
        guard var handlers = groups[gi]["hooks"] as? [[String: Any]] else { continue }
        for hi in handlers.indices {
          if let existingCmd = handlers[hi]["command"] as? String, existingCmd.contains(marker) {
            hadExistingManaged = true
            foundManaged = true
            if existingCmd != cmd || (handlers[hi]["type"] as? String) != "command" {
              handlers[hi]["type"] = "command"
              handlers[hi]["command"] = cmd
              groups[gi]["hooks"] = handlers
              updatedEvent = true
            }
          }
        }
      }

      if !foundManaged {
        var newGroup: [String: Any] = [
          "hooks": [
            ["type": "command", "command": cmd]
          ]
        ]
        if matcherEvents.contains(event) {
          newGroup["matcher"] = ""
        }
        // 追加到末尾，不改变前面已有条目（如知量、iTerm2）的顺序和 Codex trust 索引
        groups.append(newGroup)
        updatedEvent = true
      }

      if updatedEvent {
        hooks[event] = groups
        changed = true
      }
    }

    guard changed else {
      return HookOperationItem(tool: tool, label: displayLabel, path: realPath, action: "unchanged", backedUp: false)
    }

    let backedUp = try backupOnceIfNeeded(at: realPath)
    root["hooks"] = hooks
    try writeJSONObject(root, to: realPath)

    let note: String? = (tool == .codex && codexNeedsTrustConfirmation(hooksFilePath: realPath))
      ? "Codex 首次启动时请在提示里选 Trust all and continue（或输入 /hooks）确认一次"
      : nil
    return HookOperationItem(
      tool: tool,
      label: displayLabel,
      path: realPath,
      action: hadExistingManaged ? "updated" : "installed",
      backedUp: backedUp,
      note: note
    )
  }

  public static func uninstallClaudeOrCodexFile(
    at path: String,
    tool: AITool,
    label: String? = nil
  ) throws -> HookOperationItem {
    let realPath = resolveTargetRealPath(path)
    let displayLabel = label ?? tool.displayName
    guard FileManager.default.fileExists(atPath: realPath) else {
      return HookOperationItem(tool: tool, label: displayLabel, path: realPath, action: "unchanged", backedUp: false)
    }
    var root = try loadJSONObjectOrEmpty(at: realPath)
    guard var hooks = root["hooks"] as? [String: Any] else {
      return HookOperationItem(tool: tool, label: displayLabel, path: realPath, action: "unchanged", backedUp: false)
    }

    var changed = false
    for (event, rawValue) in hooks {
      guard let groups = rawValue as? [[String: Any]] else { continue }
      var keptGroups: [[String: Any]] = []
      var eventChanged = false

      for var group in groups {
        guard let handlers = group["hooks"] as? [[String: Any]] else {
          keptGroups.append(group)
          continue
        }
        let filtered = handlers.filter { h in
          guard let cmd = h["command"] as? String else { return true }
          return !cmd.contains(marker)
        }
        if filtered.count != handlers.count {
          eventChanged = true
        }
        if !filtered.isEmpty {
          group["hooks"] = filtered
          keptGroups.append(group)
        }
      }

      if eventChanged {
        changed = true
        if keptGroups.isEmpty {
          hooks.removeValue(forKey: event)
        } else {
          hooks[event] = keptGroups
        }
      }
    }

    guard changed else {
      return HookOperationItem(tool: tool, label: displayLabel, path: realPath, action: "unchanged", backedUp: false)
    }

    let backedUp = try backupOnceIfNeeded(at: realPath)
    root["hooks"] = hooks
    try writeJSONObject(root, to: realPath)
    return HookOperationItem(tool: tool, label: displayLabel, path: realPath, action: "removed", backedUp: backedUp)
  }

  public static func installAgyFile(
    at path: String,
    label: String? = nil,
    cliPath: String = HaiyinPaths.haiyinCLIPath
  ) throws -> HookOperationItem {
    let realPath = resolveTargetRealPath(path)
    let displayLabel = label ?? "agy（全局）"
    let cmd = hookCommand(for: .agy, cliPath: cliPath)
    let handler: [String: Any] = ["type": "command", "command": cmd, "timeout": 5]
    let desiredSpec: [String: Any] = [
      "SessionStart": [handler],
      "PreInvocation": [handler],
      "PreToolUse": [["matcher": "", "hooks": [handler]]],
      "PostToolUse": [["matcher": "", "hooks": [handler]]],
      "PostInvocation": [handler],
      "Stop": [handler]
    ]

    var root = try loadJSONObjectOrEmpty(at: realPath)
    let hadExisting = root[agyHookKey] != nil
    if let existing = root[agyHookKey] as? [String: Any],
       jsonEqual(existing, desiredSpec) {
      return HookOperationItem(tool: .agy, label: displayLabel, path: realPath, action: "unchanged", backedUp: false)
    }

    let backedUp = try backupOnceIfNeeded(at: realPath)
    root[agyHookKey] = desiredSpec
    try writeJSONObject(root, to: realPath)
    return HookOperationItem(
      tool: .agy,
      label: displayLabel,
      path: realPath,
      action: hadExisting ? "updated" : "installed",
      backedUp: backedUp
    )
  }

  public static func uninstallAgyFile(
    at path: String,
    label: String? = nil
  ) throws -> HookOperationItem {
    let realPath = resolveTargetRealPath(path)
    let displayLabel = label ?? "agy（全局）"
    guard FileManager.default.fileExists(atPath: realPath) else {
      return HookOperationItem(tool: .agy, label: displayLabel, path: realPath, action: "unchanged", backedUp: false)
    }
    var root = try loadJSONObjectOrEmpty(at: realPath)
    var changed = false

    if root.removeValue(forKey: agyHookKey) != nil {
      changed = true
    }

    // 兜底：若用户把带标记的条目挪到其他自定义 hook 名里，只清理带标记的子项，不动其他条目
    for (hookName, rawSpec) in root {
      guard var spec = rawSpec as? [String: Any] else { continue }
      var specChanged = false
      for (event, rawArr) in spec {
        guard let arr = rawArr as? [[String: Any]] else { continue }
        var kept: [[String: Any]] = []
        for var entry in arr {
          if let sub = entry["hooks"] as? [[String: Any]] {
            let filtered = sub.filter { !(($0["command"] as? String)?.contains(marker) == true) }
            if filtered.count != sub.count { specChanged = true }
            if !filtered.isEmpty {
              entry["hooks"] = filtered
              kept.append(entry)
            }
          } else if let cmd = entry["command"] as? String, cmd.contains(marker) {
            specChanged = true
          } else {
            kept.append(entry)
          }
        }
        if specChanged {
          if kept.isEmpty { spec.removeValue(forKey: event) } else { spec[event] = kept }
        }
      }
      if specChanged {
        changed = true
        if spec.isEmpty { root.removeValue(forKey: hookName) } else { root[hookName] = spec }
      }
    }

    guard changed else {
      return HookOperationItem(tool: .agy, label: displayLabel, path: realPath, action: "unchanged", backedUp: false)
    }

    let backedUp = try backupOnceIfNeeded(at: realPath)
    try writeJSONObject(root, to: realPath)
    return HookOperationItem(tool: .agy, label: displayLabel, path: realPath, action: "removed", backedUp: backedUp)
  }

  // MARK: - 状态检测辅助

  public static func isInstalledInClaudeOrCodex(at path: String, tool: AITool) -> Bool {
    guard let root = try? loadJSONObjectOrEmpty(at: path),
          let hooks = root["hooks"] as? [String: Any] else { return false }
    let required = (tool == .codex) ? codexEvents : claudeEvents
    for event in required {
      guard let groups = hooks[event] as? [[String: Any]] else { return false }
      let found = groups.contains { group in
        guard let handlers = group["hooks"] as? [[String: Any]] else { return false }
        return handlers.contains { ($0["command"] as? String)?.contains(marker) == true }
      }
      if !found { return false }
    }
    return true
  }

  public static func isInstalledInAgy(at path: String) -> Bool {
    guard let root = try? loadJSONObjectOrEmpty(at: path),
          let spec = root[agyHookKey] as? [String: Any] else { return false }
    let flatEvents = ["SessionStart", "PreInvocation", "PostInvocation", "Stop"]
    for event in flatEvents {
      guard let list = spec[event] as? [[String: Any]],
            list.contains(where: { ($0["command"] as? String)?.contains(marker) == true }) else {
        return false
      }
    }
    let groupedEvents = ["PreToolUse", "PostToolUse"]
    for event in groupedEvents {
      guard let groups = spec[event] as? [[String: Any]],
            groups.contains(where: { group in
              guard let handlers = group["hooks"] as? [[String: Any]] else { return false }
              return handlers.contains { ($0["command"] as? String)?.contains(marker) == true }
            }) else {
        return false
      }
    }
    return true
  }

  /// 生成 OpenCode v2 零依赖本地插件（`~/.config/opencode/plugins/haiyin-hook/server.js`），不改动 `opencode.json`
  public static func openCodePluginScript(cliPath: String = HaiyinPaths.haiyinCLIPath) -> String {
    let encodedCLI: String = {
      guard let data = try? JSONSerialization.data(withJSONObject: [cliPath]),
            let raw = String(data: data, encoding: .utf8),
            raw.count >= 2 else {
        return "\"\(cliPath)\""
      }
      return String(raw.dropFirst().dropLast())
    }()
    return """
    // \(marker)
    // 由海印自动生成的 OpenCode v2 状态上报插件，卸载 hooks 时会自动移除本目录。
    import { spawn } from "node:child_process";

    const CLI = \(encodedCLI);
    const EVENTS = [
      "session.created",
      "session.status",
      "session.idle",
      "permission.asked",
      "permission.replied",
      "form.created",
      "form.replied",
      "form.cancelled"
    ];

    function emit(payload) {
      if (!process.env.ITERM_SESSION_ID) return;
      try {
        const child = spawn(CLI, ["hook", "opencode"], {
          stdio: ["pipe", "ignore", "ignore"],
          env: process.env
        });
        child.on("error", () => {});
        child.stdin?.on("error", () => {});
        child.stdin?.end(JSON.stringify(payload) + "\\n");
      } catch {}
    }

    export default {
      id: "\(openCodePluginDirName)",
      async setup(ctx) {
        const cwd = (ctx && ctx.location && ctx.location.directory) || process.cwd();
        let sessionId = "opencode-" + process.pid;
        emit({ event: "session.ready", session_id: sessionId, cwd });

        const ac = new AbortController();
        const disposers = [() => ac.abort()];

        if (ctx && ctx.event && typeof ctx.event.subscribe === "function") {
          void (async () => {
            try {
              const stream = ctx.event.subscribe({ types: EVENTS, signal: ac.signal });
              for await (const ev of stream) {
                if (!ev || typeof ev.type !== "string") continue;
                const data = ev.data || ev.properties || {};
                const sid = data.sessionID || data.sessionId || sessionId;
                if (typeof sid === "string" && sid) sessionId = sid;
                emit({ event: ev.type, session_id: sessionId, cwd, data });
              }
            } catch {}
          })();
        }

        if (ctx && ctx.tool && typeof ctx.tool.hook === "function") {
          for (const [hookName, eventName] of [["execute.before", "tool.before"], ["execute.after", "tool.after"]]) {
            try {
              const handle = await ctx.tool.hook(hookName, (e) => {
                const sid = (e && (e.sessionID || e.sessionId)) || sessionId;
                if (typeof sid === "string" && sid) sessionId = sid;
                const toolName = (e && (e.tool || (e.info && e.info.id))) || "";
                const toolInput = (e && (e.input || e.args)) || undefined;
                emit({ event: eventName, session_id: sessionId, cwd, tool_name: toolName, tool_input: toolInput });
              });
              if (handle && typeof handle.dispose === "function") {
                disposers.push(() => { try { handle.dispose(); } catch {} });
              }
            } catch {}
          }
        }

        return () => {
          for (const fn of disposers) {
            try { fn(); } catch {}
          }
        };
      }
    };
    """ + "\n"
  }

  /// 写入 OpenCode 插件文件（独立目录，不动用户 opencode.json 与其他插件）
  public static func installOpenCodePlugin(
    at path: String,
    label: String? = nil,
    cliPath: String = HaiyinPaths.haiyinCLIPath
  ) throws -> HookOperationItem {
    let realPath = resolveTargetRealPath(path)
    let displayLabel = label ?? "OpenCode"
    let desired = openCodePluginScript(cliPath: cliPath)
    let fm = FileManager.default
    let existing = try? String(contentsOfFile: realPath, encoding: .utf8)
    if existing == desired {
      return HookOperationItem(tool: .opencode, label: displayLabel, path: path, action: "unchanged", backedUp: false)
    }
    let hadExisting = existing != nil
    let backedUp = (hadExisting && existing?.contains(marker) == false) ? try backupOnceIfNeeded(at: realPath) : false
    let dir = URL(fileURLWithPath: realPath).deletingLastPathComponent().path
    try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
    try HaiyinPaths.atomicWrite(Data(desired.utf8), to: realPath)
    return HookOperationItem(
      tool: .opencode,
      label: displayLabel,
      path: path,
      action: hadExisting ? "updated" : "installed",
      backedUp: backedUp
    )
  }

  /// 卸载 OpenCode 插件（仅当包含 `# haiyin-hook` 标记时删除，并清理空目录）
  public static func uninstallOpenCodePlugin(
    at path: String,
    label: String? = nil
  ) throws -> HookOperationItem {
    let realPath = resolveTargetRealPath(path)
    let displayLabel = label ?? "OpenCode"
    let fm = FileManager.default
    guard fm.fileExists(atPath: realPath),
          let text = try? String(contentsOfFile: realPath, encoding: .utf8),
          text.contains(marker) else {
      return HookOperationItem(tool: .opencode, label: displayLabel, path: path, action: "unchanged", backedUp: false)
    }
    try fm.removeItem(atPath: realPath)
    let parentDir = URL(fileURLWithPath: realPath).deletingLastPathComponent().path
    if URL(fileURLWithPath: parentDir).lastPathComponent == openCodePluginDirName,
       let remain = try? fm.contentsOfDirectory(atPath: parentDir),
       remain.isEmpty {
      try? fm.removeItem(atPath: parentDir)
    }
    return HookOperationItem(tool: .opencode, label: displayLabel, path: path, action: "removed", backedUp: false)
  }

  public static func isInstalledInOpenCode(at path: String) -> Bool {
    guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return false }
    return text.contains(marker) && text.contains("hook") && text.contains("opencode")
  }

  /// 只读检查 Codex 同目录 `config.toml` 里是否已信任我们写入的 hooks 条目（绝不修改 config.toml）
  public static func codexNeedsTrustConfirmation(hooksFilePath: String) -> Bool {
    guard let root = try? loadJSONObjectOrEmpty(at: hooksFilePath),
          let hooks = root["hooks"] as? [String: Any] else { return false }
    let dir = URL(fileURLWithPath: hooksFilePath).deletingLastPathComponent().path
    let configTomlPath = dir + "/config.toml"
    let tomlText = (try? String(contentsOfFile: configTomlPath, encoding: .utf8)) ?? ""
    let canonicalHooks = URL(fileURLWithPath: hooksFilePath).resolvingSymlinksInPath().standardizedFileURL.path

    var managedKeys: [String] = []
    for (event, rawVal) in hooks {
      guard let groups = rawVal as? [[String: Any]] else { continue }
      let snakeEvent = camelToSnake(event)
      for (gi, group) in groups.enumerated() {
        guard let handlers = group["hooks"] as? [[String: Any]] else { continue }
        for (hi, h) in handlers.enumerated() {
          if let cmd = h["command"] as? String, cmd.contains(marker) {
            managedKeys.append("\(canonicalHooks):\(snakeEvent):\(gi):\(hi)")
          }
        }
      }
    }
    guard !managedKeys.isEmpty else { return false }
    var pending = Set(managedKeys.map { "[hooks.state.\"\($0)\"]" })
    var section = ""
    for raw in tomlText.split(whereSeparator: \.isNewline) {
      let line = raw.trimmingCharacters(in: .whitespaces)
      if line.hasPrefix("[") {
        section = line.lastIndex(of: "]").map { String(line[...$0]) } ?? ""
      } else if pending.contains(section),
                line.range(of: #"^trusted_hash\s*=\s*(?:"[^"\s]+"|'[^'\s]+')\s*(?:#.*)?$"#, options: .regularExpression) != nil {
        pending.remove(section)
      }
    }
    return !pending.isEmpty
  }

  // MARK: - 内部文件读写与辅助

  static func loadJSONObjectOrEmpty(at path: String) throws -> [String: Any] {
    let fm = FileManager.default
    guard fm.fileExists(atPath: path) else { return [:] }
    let data = try Data(contentsOf: URL(fileURLWithPath: path))
    guard !data.isEmpty else { return [:] }
    guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      throw HaiyinError.invalidArgument("配置文件格式不是 JSON 对象：\(HaiyinPaths.pretty(path))")
    }
    return obj
  }

  private static func writeJSONObject(_ obj: [String: Any], to path: String) throws {
    guard !path.hasSuffix("/config.toml") else {
      throw HaiyinError.invalidArgument("不能把 hooks 写到 config.toml，请检查软链接")
    }
    let data = try JSONSerialization.data(
      withJSONObject: obj,
      options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    )
    var payload = data
    payload.append(UInt8(ascii: "\n"))
    try HaiyinPaths.atomicWrite(payload, to: path)
  }

  /// 解析软链接到真实目标路径：如果路径本身是软链（包括指向尚未创建的新文件），一路展开到真实文件，
  /// 保证改写和备份始终落在真实文件上，绝不用临时文件改名破坏软链。
  public static func resolveTargetRealPath(_ path: String) -> String {
    let fm = FileManager.default
    var current = URL(fileURLWithPath: path).standardizedFileURL
    var visited = Set<String>()
    while visited.insert(current.path).inserted {
      guard let attrs = try? fm.attributesOfItem(atPath: current.path),
            (attrs[.type] as? FileAttributeType) == .typeSymbolicLink,
            let dest = try? fm.destinationOfSymbolicLink(atPath: current.path) else {
        break
      }
      if dest.hasPrefix("/") {
        current = URL(fileURLWithPath: dest).standardizedFileURL
      } else {
        current = current.deletingLastPathComponent().appendingPathComponent(dest).standardizedFileURL
      }
    }
    return current.resolvingSymlinksInPath().standardizedFileURL.path
  }

  /// 首次改动原文件前备份一份 `.haiyin-bak`（已有备份时不覆盖，保留最原始配置）
  static func backupOnceIfNeeded(at path: String) throws -> Bool {
    let fm = FileManager.default
    let backupPath = path + backupSuffix
    guard fm.fileExists(atPath: path), !fm.fileExists(atPath: backupPath) else {
      return false
    }
    try fm.copyItem(atPath: path, toPath: backupPath)
    return true
  }

  private static func findBinary(_ name: String, homeDir: String) -> String? {
    let fm = FileManager.default
    let candidates = [
      homeDir + "/.local/bin/" + name,
      "/opt/homebrew/bin/" + name,
      "/usr/local/bin/" + name,
      "/usr/bin/" + name
    ]
    return candidates.first { fm.isExecutableFile(atPath: $0) }
  }

  private static func jsonEqual(_ lhs: [String: Any], _ rhs: [String: Any]) -> Bool {
    guard let a = try? JSONSerialization.data(withJSONObject: lhs, options: [.sortedKeys]),
          let b = try? JSONSerialization.data(withJSONObject: rhs, options: [.sortedKeys]) else {
      return false
    }
    return a == b
  }

  private static func camelToSnake(_ raw: String) -> String {
    var out = ""
    for (idx, ch) in raw.enumerated() {
      if ch.isUppercase {
        if idx > 0 { out.append("_") }
        out.append(ch.lowercased())
      } else {
        out.append(ch)
      }
    }
    return out
  }
}
