import AppKit
import HaiyinCore
import ShotKit
import UserNotifications

enum AccessState {
  case checking, granted, request, denied, unavailable, stopped

  var needsAttention: Bool { self == .request || self == .denied || self == .stopped }
}

struct ToolAccess {
  let tool: AITool
  var path: String?
  var version: String?
  var installed = 0
  var total = 0
  var needsTrust = false
  var supportsSteps = true
  var steps = false

  var needsAttention: Bool {
    let stepsAttention = tool != .agy && tool != .opencode && supportsSteps && !steps
    return path != nil && (version == nil || installed < total || needsTrust || stepsAttention)
  }

  // 登录 shell 只取 PATH。版本命令直接启动，避免拼接用户路径。
  private static func output(_ file: String, _ args: [String], path: String? = nil) -> String? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: file)
    process.arguments = args
    if let path { process.environment = ProcessInfo.processInfo.environment.merging(["PATH": path]) { _, new in new } }
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    process.standardInput = FileHandle.nullDevice
    let done = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in done.signal() }
    do { try process.run() } catch { return nil }
    guard done.wait(timeout: .now() + 4) == .success else {
      if process.isRunning { process.terminate() }
      return nil
    }
    // shell 插件可能留下继承管道的子进程，没有输出时也不能无限等待。
    var output = pollfd(fd: pipe.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
    guard process.terminationStatus == 0, poll(&output, 1, 0) > 0 else { return nil }
    let result = String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    return result.isEmpty ? nil : result
  }

  static func scan() -> [ToolAccess] {
    let env = ProcessInfo.processInfo.environment
    let shell = env["SHELL"] ?? "/bin/zsh"
    let path = output(shell, ["-lic", "/usr/bin/printenv PATH"])?.components(separatedBy: "\n").last ?? env["PATH"] ?? ""
    let tools: [AITool] = [.claude, .codex, .agy, .opencode]
    let targets = HookInstaller.status(tools: tools).targets
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    return tools.map { tool in
      var item = ToolAccess(tool: tool)
      var paths = path.split(separator: ":").map { String($0) + "/" + tool.rawValue }
      if tool == .opencode {
        paths.append(home + "/.opencode/bin/opencode")
      }
      guard let file = paths.first(where: FileManager.default.isExecutableFile(atPath:)) else { return item }
      item.path = file
      item.version = output(file, ["--version"], path: path)?.components(separatedBy: "\n").first
      let accounts = targets.filter { $0.tool == tool }
      item.total = accounts.count
      item.installed = accounts.filter(\.installed).count
      item.needsTrust = accounts.contains(where: \.needsTrustConfirm)
      switch tool {
      case .claude:
        item.supportsSteps = StepChecklist.supportsClaude(file)
        item.steps = StepChecklist(tool: tool).enabled
      case .codex:
        item.supportsSteps = true
        item.steps = StepChecklist(tool: tool).enabled
      case .agy:
        item.supportsSteps = true
        item.steps = true
      case .opencode, .unknown:
        item.supportsSteps = false
        item.steps = false
      }
      return item
    }
  }
}

@MainActor @Observable
final class PermissionModel {
  static let shared = PermissionModel()
  var automation = AccessState.checking
  var recording = AccessState.checking
  var notifications = AccessState.checking
  var cliLink: CLILink.Status?
  var tools: [ToolAccess] = []
  var busy = false
  var message: String?

  /// 是否需要在左栏「设置」亮红点（纯静态函数，明确不包含可选的 iTerm2 自动化权限）
  nonisolated static func shouldShowAttention(
    recording: AccessState,
    notifications: AccessState,
    cliLinkNeedsAttention: Bool,
    activeToolNeedsAttention: Bool,
    hooksDisabledWithTools: Bool
  ) -> Bool {
    [recording, notifications].contains(where: \.needsAttention)
      || cliLinkNeedsAttention
      || activeToolNeedsAttention
      || hooksDisabledWithTools
  }

  var needsAttention: Bool {
    // 「停用」的 AI 工具不算缺项（T160）；iTerm2 自动化权限已降级为可选，不亮红点（T222）
    let disabled = Set(ConfigStore.shared.config.disabledTools)
    let active = tools.filter { !disabled.contains($0.tool.rawValue) }
    return Self.shouldShowAttention(
      recording: recording,
      notifications: notifications,
      cliLinkNeedsAttention: cliLink?.needsAttention ?? false,
      activeToolNeedsAttention: active.contains(where: \.needsAttention),
      hooksDisabledWithTools: !ConfigStore.shared.config.useHooksForStatus && active.contains { $0.path != nil }
    )
  }

  nonisolated private static let iterm = "com.googlecode.iterm2"

  // 海印启动的 osascript 由海印承担自动化授权。独立终端启动的命令另算。
  nonisolated private static func checkAutomation(ask: Bool) -> AccessState {
    let target = NSAppleEventDescriptor(bundleIdentifier: iterm)
    switch AEDeterminePermissionToAutomateTarget(target.aeDesc, typeWildCard, typeWildCard, ask) {
    case noErr: return .granted
    case OSStatus(errAEEventNotPermitted): return .denied
    case OSStatus(procNotFound): return .stopped
    default: return .request
    }
  }

  private func updateSystems() async {
    if NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.iterm) == nil {
      automation = .unavailable
    } else {
      automation = await Task.detached { Self.checkAutomation(ask: false) }.value
    }
    recording = await Task.detached {
      guard let state = ShotDaemonState.running() else { return AccessState.stopped }
      return state.screenCaptureAccess ? .granted : (state.accessRequested == true ? .denied : .request)
    }.value
    guard Bundle.main.bundleIdentifier != nil else { notifications = .unavailable; return }
    switch await UNUserNotificationCenter.current().notificationSettings().authorizationStatus {
    case .notDetermined: notifications = .request
    case .denied: notifications = .denied
    default: notifications = .granted
    }
  }

  func refresh(change: (@Sendable () throws -> Void)? = nil) {
    // 截图预览只读扫描（不执行改动），好截到工具行
    let preview = ProcessInfo.processInfo.environment["HAIYIN_PREVIEW_CMD_FILE"] != nil
    guard !busy, ProcessInfo.processInfo.environment["HAIYIN_BASE_DIR"] == nil,
          !preview || change == nil,
          NSClassFromString("XCTestCase") == nil else { return }
    busy = true
    if change != nil { message = nil }
    Task {
      defer { busy = false }
      if let change {
        do { try await Task.detached(operation: change).value }
        catch { message = error.localizedDescription }
      }
      async let scan = Task.detached(priority: .utility) { ToolAccess.scan() }.value
      async let linkStatus = Task.detached(priority: .utility) { CLILink.status() }.value
      await updateSystems()
      tools = await scan
      cliLink = await linkStatus
    }
  }

  func repairCLILink() {
    refresh {
      switch CLILink.ensure() {
      case .ok:
        break
      case .regularFile:
        throw CLILinkRepairError("~/.haiyin/bin/haiyin 是普通文件而非软链，为避免误删未自动覆盖，请手动移走后再点「修复」。")
      case .skippedNoBundledBinary:
        throw CLILinkRepairError("当前运行环境未包含 Contents/MacOS/haiyin，无法自动建立软链。")
      case .failed(let reason):
        throw CLILinkRepairError("重建 ~/.haiyin/bin/haiyin 软链失败：\(reason)")
      case .missing, .broken, .wrongTarget:
        throw CLILinkRepairError("未能修复 ~/.haiyin/bin/haiyin 软链。")
      }
    }
  }

  func requestAutomation() {
    Task {
      do {
        if automation == .stopped, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.iterm) {
          _ = try await NSWorkspace.shared.openApplication(at: url, configuration: .init())
        }
        automation = await Task.detached { Self.checkAutomation(ask: true) }.value
      } catch { message = error.localizedDescription }
    }
  }

  func requestRecording() {
    DistributedNotificationCenter.default().postNotificationName(ShotDaemonState.requestAccess, object: nil, userInfo: nil, deliverImmediately: true)
    recording = .checking
    Task {
      try? await Task.sleep(for: .seconds(1))
      await updateSystems()
      if recording == .request {
        message = "截图助手还没有回应。请按一次截图快捷键申请权限。"
      }
    }
  }

  func requestNotifications() {
    Task {
      do {
        _ = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
        await updateSystems()
      } catch { message = error.localizedDescription }
    }
  }
}

private struct CLILinkRepairError: LocalizedError {
  let message: String
  init(_ message: String) { self.message = message }
  var errorDescription: String? { message }
}
