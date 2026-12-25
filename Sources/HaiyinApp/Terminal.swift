import AppKit
import HaiyinCore

/// 在 iTerm 里开一个新标签页（iTerm 没开就开一个窗口），cd 到目录再执行命令。
/// 通过临时脚本 + `create tab ... command` 直接启动，避免 `write text` 在 zsh 尚未初始化完时
/// 出现开头重复回显、多行长 prompt 被 PTY 1024 字节截断乱码的问题；命令结束后自动 `exec /bin/zsh -l` 留在当前目录。
enum Terminal {
  enum ExternalTerminalKind: Equatable {
    case iterm
    case terminalApp
  }

  enum LaunchError: LocalizedError {
    case osascriptFailed(String)
    case missingSessionId

    var errorDescription: String? {
      switch self {
      case let .osascriptFailed(msg):
        return msg.isEmpty ? "没能在 iTerm 里打开" : msg
      case .missingSessionId:
        return "新标签已开，但没拿到分屏 ID"
      }
    }
  }

  /// 检测本机是否安装 iTerm2
  static func isITermInstalled() -> Bool {
    NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.googlecode.iterm2") != nil
  }

  /// 根据是否安装 iTerm2 决定外部终端目标（纯函数，便于单测）
  static func externalTerminalTarget(itermInstalled: Bool) -> ExternalTerminalKind {
    itermInstalled ? .iterm : .terminalApp
  }

  /// 在后台 PTY 守护进程中无窗口启动会话，返回新的 `pty-...` 会话 ID。
  static func openHostedPty(
    _ command: String,
    in dir: String,
    title: String? = nil,
    showAlertOnFailure: Bool = true
  ) async throws -> String {
    let cmd = command.trimmingCharacters(in: .whitespacesAndNewlines)
    let cleanTitle = ITermBridge.normalizeTitle(title)
    let resolvedTitle: String? = cleanTitle.isEmpty ? nil : cleanTitle
    do {
      let session = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<PtySessionInfo, Error>) in
        DispatchQueue.global(qos: .userInitiated).async {
          do {
            let info = try PtyHostClient.start(
              command: cmd,
              directory: dir,
              title: resolvedTitle
            )
            continuation.resume(returning: info)
          } catch {
            continuation.resume(throwing: error)
          }
        }
      }
      guard !session.sessionId.isEmpty else {
        throw LaunchError.missingSessionId
      }
      return session.sessionId
    } catch {
      if showAlertOnFailure {
        presentSimpleFailure(title: "没能在后台启动会话", detail: error.localizedDescription)
      }
      throw error
    }
  }

  /// 拼装无损附着到后台 PTY 会话的 Shell 命令（使用 `shq` 单引号转义，纯函数便于单测）。
  static func attachCommand(sessionId: String, binaryPath: String? = nil) -> String {
    let bin = (binaryPath?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
      ?? PtyHostClient.resolveHaiyinExecutable()
      ?? HaiyinPaths.haiyinCLIPath
    return "\(shq(bin)) host attach \(shq(sessionId))"
  }

  /// 在外部终端（优先 iTerm2，未装退回 Terminal.app）中无损附着到活跃的后台 PTY 会话；
  /// 关闭该终端标签或按 `Ctrl+]` 仅脱附视图，绝不结束后台会话。
  static func attachInExternalTerminal(sessionId: String, title: String? = nil, in dir: String? = nil) {
    let trimmed = sessionId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    let resolvedDir: String
    if let dir, !dir.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      let expanded = Paths.expand(dir)
      var isDir: ObjCBool = false
      if FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir), isDir.boolValue {
        resolvedDir = expanded
      } else {
        resolvedDir = HaiyinPaths.home
      }
    } else {
      resolvedDir = HaiyinPaths.home
    }
    let command = attachCommand(sessionId: trimmed)
    openInExternalTerminal(command, in: resolvedDir, title: title)
  }

  /// 在外部可见终端打开并激活会话：优先 iTerm2，未装则退回系统自带 Terminal.app。
  static func openInExternalTerminal(_ command: String, in dir: String, title: String? = nil) {
    switch externalTerminalTarget(itermInstalled: isITermInstalled()) {
    case .iterm:
      run(command, in: dir, title: title)
    case .terminalApp:
      let cmd = command.trimmingCharacters(in: .whitespacesAndNewlines)
      let cleanTitle = ITermBridge.normalizeTitle(title)
      let launchCmd: String
      if let created = makeLaunchScript(command: cmd, dir: dir, title: cleanTitle.isEmpty ? nil : cleanTitle) {
        launchCmd = created.launchCmd
      } else {
        launchCmd = cmd.isEmpty ? "cd \(shq(dir))" : "cd \(shq(dir)) && \(cmd)"
      }
      let script = """
      tell application "Terminal"
        activate
        do script \(appleString(launchCmd))
      end tell
      """
      osascript(script, failure: "没能在终端里打开", includeITermHint: false)
    }
  }

  /// 向在线会话（后台 PTY 或 iTerm2 分屏）发送 Esc 打断当前操作（异步执行，不阻塞主线程）
  static func interruptSession(sessionId: String) {
    interruptSession(
      sessionId: sessionId,
      tool: nil,
      sessionFile: nil,
      conversationId: nil,
      cwd: nil
    )
  }

  /// 向在线会话（后台 PTY 或 iTerm2 分屏）发送 Esc 打断当前操作；
  /// 若为 Claude Code 会话，发 Esc 前记录会话文件基线与 hook 基准时间戳，发出后在后台启动 3 秒只读探查，
  /// 修复 Claude Code 被 Esc 打断不触发 hook 卡在 working 及未输出撤回输入框导致下次拼接的问题。
  static func interruptSession(
    sessionId: String,
    tool: String?,
    sessionFile: String?,
    conversationId: String? = nil,
    cwd: String? = nil
  ) {
    guard !sessionId.isEmpty else { return }
    let normalizedTool = tool?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let trimmedFile = sessionFile?.trimmingCharacters(in: .whitespacesAndNewlines)
    let trimmedConversationId = conversationId?.trimmingCharacters(in: .whitespacesAndNewlines)
    let trimmedCwd = cwd?.trimmingCharacters(in: .whitespacesAndNewlines)

    DispatchQueue.global(qos: .userInitiated).async {
      let preparedWatch: ClaudeInterruptWatch.Prepared?
      if normalizedTool == "claude" {
        let resolvedFile: String? = {
          if let f = trimmedFile, !f.isEmpty { return f }
          let states = HookStore().loadStates()
          return HookStore.matchRecord(
            paneId: sessionId,
            tool: .claude,
            processStartDate: nil,
            boundSessionId: (trimmedConversationId?.isEmpty == false) ? trimmedConversationId : nil,
            in: states
          )?.transcriptPath
        }()
        if let file = resolvedFile, !file.isEmpty {
          preparedWatch = ClaudeInterruptWatch.prepare(
            paneId: sessionId,
            sessionFile: file,
            sessionId: (trimmedConversationId?.isEmpty == false) ? trimmedConversationId : nil,
            cwd: (trimmedCwd?.isEmpty == false) ? trimmedCwd : nil
          )
        } else {
          preparedWatch = nil
        }
      } else {
        preparedWatch = nil
      }

      do {
        try ITermBridge.pressEscape(sessionId: sessionId)
      } catch {
        return
      }

      if let preparedWatch {
        ClaudeInterruptWatch.shared.start(preparedWatch)
      }
    }
  }

  /// 向后台 PTY 会话发送 Esc 打断当前操作（兼容入口，转发至 `interruptSession`）
  static func interruptPty(sessionId: String) {
    interruptSession(sessionId: sessionId)
  }

  /// 读取后台 PTY 会话最近输出（已剥离 ANSI/OSC，排错查看用）
  static func tailPtyOutput(sessionId: String) async throws -> String {
    try await withCheckedThrowingContinuation { continuation in
      DispatchQueue.global(qos: .userInitiated).async {
        do {
          let output = try PtyHostClient.tail(sessionId: sessionId)
          continuation.resume(returning: output)
        } catch {
          continuation.resume(throwing: error)
        }
      }
    }
  }

  static func run(_ command: String, in dir: String, title: String? = nil) {
    let cmd = command.trimmingCharacters(in: .whitespacesAndNewlines)
    let cleanTitle = ITermBridge.normalizeTitle(title)
    guard let created = makeLaunchScript(command: cmd, dir: dir, title: cleanTitle.isEmpty ? nil : cleanTitle) else {
      runViaWriteText(command: cmd, dir: dir)
      return
    }
    let script = """
    set wasRunning to application "iTerm" is running
    tell application "iTerm"
      activate
      if wasRunning and (count of windows) > 0 then
        tell current window
          create tab with default profile command \(appleString(created.launchCmd))
        end tell
      else
        if not wasRunning then delay 1
        if (count of windows) = 0 then
          create window with default profile command \(appleString(created.launchCmd))
        else
          tell current window
            create tab with default profile command \(appleString(created.launchCmd))
          end tell
        end if
      end if
    end tell
    """
    osascript(script, failure: "没能在 iTerm 里打开")
  }

  /// 在 iTerm 里新开一个标签页（未运行 iTerm 时自动拉起），可选设置会话名，并在后台队列跑完 AppleScript 后返回新分屏的 `unique ID`。
  /// 默认 `activate: false` 静默后台开标签，不抢占前台焦点；失败时默认弹窗提示用户检查 iTerm 自动化权限，并把错误抛给调用方。
  static func openTab(
    _ command: String,
    in dir: String,
    title: String? = nil,
    activate: Bool = false,
    showAlertOnFailure: Bool = true
  ) async throws -> String {
    let cmd = command.trimmingCharacters(in: .whitespacesAndNewlines)
    let cleanTitle = ITermBridge.normalizeTitle(title)
    let created = makeLaunchScript(command: cmd, dir: dir, title: cleanTitle.isEmpty ? nil : cleanTitle)
    let script: String
    if let created {
      script = openTabAppleScript(
        launchCommand: created.launchCmd,
        title: cleanTitle.isEmpty ? nil : cleanTitle,
        activate: activate
      )
    } else {
      let text = cmd.isEmpty ? "cd \(shq(dir))" : "cd \(shq(dir)) && \(cmd)"
      script = openTabWriteTextAppleScript(
        text: text,
        title: cleanTitle.isEmpty ? nil : cleanTitle,
        activate: activate
      )
    }

    do {
      if !activate && !ProcessScanner.isITermRunning() {
        await launchITermSilentlyIfNeeded()
      }
      let raw = try await runOsascriptReturningStdout(script)
      let sessionId = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !sessionId.isEmpty else {
        throw LaunchError.missingSessionId
      }
      return sessionId
    } catch {
      if let fileURL = created?.fileURL {
        try? FileManager.default.removeItem(at: fileURL)
      }
      if showAlertOnFailure {
        presentAppleScriptFailure(title: "没能在 iTerm 里打开", detail: error.localizedDescription)
      }
      throw error
    }
  }

  /// 后台静默拉起 iTerm2 并轮询等待进程就绪（最长约 5 秒，每 0.15 秒检查一次），避免冷启动时抢占前台焦点。
  private static func launchITermSilentlyIfNeeded() async {
    guard !ProcessScanner.isITermRunning() else { return }
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      DispatchQueue.global(qos: .userInitiated).async {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = ["-g", "-b", "com.googlecode.iterm2"]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do {
          try p.run()
          p.waitUntilExit()
        } catch {}
        continuation.resume()
      }
    }
    let deadline = Date().addingTimeInterval(5)
    while !ProcessScanner.isITermRunning(), Date() < deadline {
      try? await Task.sleep(for: .milliseconds(150))
    }
  }

  /// 生成新开标签并返回 `unique ID of targetSession` 的 AppleScript（纯函数，默认不调用 `activate`，保留未运行 iTerm 时 `delay 1`）。
  static func openTabAppleScript(launchCommand: String, title: String?, activate: Bool = false) -> String {
    let cleanTitle = ITermBridge.normalizeTitle(title)
    var lines = [
      "set wasRunning to application \"iTerm\" is running",
      "tell application \"iTerm\"",
    ]
    if activate {
      lines.append("  activate")
    }
    lines += [
      "  if wasRunning and (count of windows) > 0 then",
      "    tell current window",
      "      set t to (create tab with default profile command \(appleString(launchCommand)))",
      "    end tell",
      "    set targetSession to current session of t",
      "  else",
      "    if not wasRunning then delay 1",
      "    if (count of windows) = 0 then",
      "      set w to (create window with default profile command \(appleString(launchCommand)))",
      "      set targetSession to current session of w",
      "    else",
      "      tell current window",
      "        set t to (create tab with default profile command \(appleString(launchCommand)))",
      "      end tell",
      "      set targetSession to current session of t",
      "    end if",
      "  end if",
    ]
    if !cleanTitle.isEmpty {
      lines += [
        "  set name of targetSession to \"\"",
        "  set name of targetSession to \(appleString(cleanTitle))",
      ]
    }
    lines += [
      "  return (unique ID of targetSession) as text",
      "end tell",
    ]
    return lines.joined(separator: "\n")
  }

  static func openTabWriteTextAppleScript(text: String, title: String?, activate: Bool = false) -> String {
    let cleanTitle = ITermBridge.normalizeTitle(title)
    var lines = [
      "set wasRunning to application \"iTerm\" is running",
      "tell application \"iTerm\"",
    ]
    if activate {
      lines.append("  activate")
    }
    lines += [
      "  if wasRunning and (count of windows) > 0 then",
      "    tell current window",
      "      set t to (create tab with default profile)",
      "    end tell",
      "    set targetSession to current session of t",
      "  else",
      "    if not wasRunning then delay 1",
      "    if (count of windows) = 0 then",
      "      set w to (create window with default profile)",
      "      set targetSession to current session of w",
      "    else",
      "      tell current window",
      "        set t to (create tab with default profile)",
      "      end tell",
      "      set targetSession to current session of t",
      "    end if",
      "  end if",
      "  tell targetSession to write text \(appleString(text))",
    ]
    if !cleanTitle.isEmpty {
      lines += [
        "  set name of targetSession to \"\"",
        "  set name of targetSession to \(appleString(cleanTitle))",
      ]
    }
    lines += [
      "  return (unique ID of targetSession) as text",
      "end tell",
    ]
    return lines.joined(separator: "\n")
  }

  /// 生成一次性启动脚本（执行时自删），返回交给 iTerm `command` 的启动行与临时文件地址
  private static func makeLaunchScript(command: String, dir: String, title: String? = nil) -> (launchCmd: String, fileURL: URL)? {
    let fileURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("haiyin-launch-\(UUID().uuidString.lowercased()).zsh")
    var lines: [String] = [
      "#!/bin/zsh -l",
      "rm -f \"$0\"",
      "export PATH=\"$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/opt/homebrew/opt/rustup/bin:$HOME/.cargo/bin:$PATH\"",
    ]
    if !ITermBridge.normalizeTitle(title).isEmpty {
      lines.append("export DISABLE_AUTO_TITLE=true")
      lines.append("export CLAUDE_CODE_DISABLE_TERMINAL_TITLE=1")
      let safeTitle = ITermBridge.oscSafeTitle(title ?? "")
      if !safeTitle.isEmpty {
        lines.append("printf '\\033]1;%s\\007' \(shq(safeTitle))")
      }
    }
    lines += [
      "if ! cd \(shq(dir)); then",
      "  printf '工作目录不存在：%s\\n' \(shq(dir))",
      "  exec /bin/zsh -l",
      "fi",
      // 主动上报当前目录给 iTerm2，确保状态栏和 HaiyinCore 立刻识别 session.path
      "printf '\\033]1337;CurrentDir=%s\\007' \"$PWD\"",
    ]
    if !command.isEmpty {
      lines.append("printf '\\033[2m→ %s\\033[0m\\n' \(shq(Paths.pretty(dir)))")
      lines.append(command)
    }
    // 命令退出或 Ctrl+C 后平滑落回当前目录的交互式 zsh，不关标签页
    lines.append("exec /bin/zsh -l")
    let body = lines.joined(separator: "\n") + "\n"
    do {
      try body.write(to: fileURL, atomically: true, encoding: .utf8)
      try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fileURL.path)
      return ("/bin/zsh -l \(shq(fileURL.path))", fileURL)
    } catch {
      return nil
    }
  }

  /// 写临时脚本失败时的兜底方案
  private static func runViaWriteText(command: String, dir: String) {
    let text = command.isEmpty ? "cd \(shq(dir))" : "cd \(shq(dir)) && \(command)"
    let script = """
    set wasRunning to application "iTerm" is running
    tell application "iTerm"
      activate
      if wasRunning and (count of windows) > 0 then
        tell current window
          create tab with default profile
          tell current session to write text \(appleString(text))
        end tell
      else
        if not wasRunning then delay 1
        if (count of windows) = 0 then create window with default profile
        tell current session of current window to write text \(appleString(text))
      end if
    end tell
    """
    osascript(script, failure: "没能在 iTerm 里打开")
  }

  /// 切到 iTerm 里某个会话所在的分屏：直接走 HaiyinCore.ITermBridge
  static func focus(session id: String) {
    DispatchQueue.global(qos: .userInitiated).async {
      do {
        try ITermBridge.focus(sessionId: id)
      } catch {
        DispatchQueue.main.async {
          let a = NSAlert()
          a.messageText = "没能切到这个分屏"
          a.informativeText = error.localizedDescription
          a.runModal()
        }
      }
    }
  }

  /// 在后台队列跑 AppleScript 并返回 stdout；绝不阻塞主线程。
  private static func runOsascriptReturningStdout(_ script: String) async throws -> String {
    try await withCheckedThrowingContinuation { continuation in
      DispatchQueue.global(qos: .userInitiated).async {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", script]
        let out = Pipe()
        let err = Pipe()
        p.standardOutput = out
        p.standardError = err
        do {
          try p.run()
        } catch {
          continuation.resume(throwing: LaunchError.osascriptFailed(error.localizedDescription))
          return
        }

        var errData = Data()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
          errData = err.fileHandleForReading.readDataToEndOfFile()
          group.leave()
        }
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        group.wait()
        p.waitUntilExit()

        guard p.terminationStatus == 0 else {
          let msg = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
          continuation.resume(throwing: LaunchError.osascriptFailed(msg))
          return
        }
        continuation.resume(returning: String(decoding: outData, as: UTF8.self))
      }
    }
  }

  private static func presentSimpleFailure(title: String, detail: String) {
    DispatchQueue.main.async {
      let a = NSAlert()
      a.alertStyle = .warning
      a.messageText = title
      a.informativeText = detail
      a.runModal()
    }
  }

  private static func presentAppleScriptFailure(title: String, detail: String, includeITermHint: Bool = true) {
    DispatchQueue.main.async {
      let a = NSAlert()
      a.messageText = title
      if includeITermHint {
        a.informativeText = detail + "\n\n第一次用时 macOS 会问是否允许“海印”控制 iTerm，要点允许；点错了到 系统设置 → 隐私与安全性 → 自动化 里打开。"
      } else {
        a.informativeText = detail
      }
      a.runModal()
    }
  }

  /// 根据 `AgyStartupDelivery.Outcome` 判定是否需要向用户提示以及提示正文（纯函数，方便单测）。
  static func agyDeliveryFailureMessage(for outcome: AgyStartupDelivery.Outcome) -> String? {
    let warning = outcome.warning?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if !warning.isEmpty {
      return warning
    }
    guard !outcome.delivered else { return nil }
    return "agy 会话已打开，但开场消息未能自动送达，请切到对应 iTerm 分屏查看或手动重发。"
  }

  /// agy 开场白延后投递失败或产生警告时，在主线程弹窗明确告知（不附带 AppleScript 自动化权限说明）。
  static func presentAgyDeliveryFailureIfNeeded(_ outcome: AgyStartupDelivery.Outcome) {
    guard let detail = agyDeliveryFailureMessage(for: outcome) else { return }
    DispatchQueue.main.async {
      let a = NSAlert()
      a.alertStyle = .warning
      a.messageText = "开场消息未能自动送达 agy"
      a.informativeText = detail
      a.runModal()
    }
  }

  /// 后台跑一段 AppleScript；失败时弹窗说明（多半是「自动化」授权没给）
  static func osascript(_ script: String, failure: String, includeITermHint: Bool = true) {
    DispatchQueue.global(qos: .userInitiated).async {
      let p = Process()
      p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
      p.arguments = ["-e", script]
      let err = Pipe()
      p.standardError = err
      p.standardOutput = FileHandle.nullDevice
      do { try p.run() } catch { return }
      let data = err.fileHandleForReading.readDataToEndOfFile()
      p.waitUntilExit()
      guard p.terminationStatus != 0 else { return }
      let msg = String(decoding: data, as: UTF8.self)
      presentAppleScriptFailure(title: failure, detail: msg, includeITermHint: includeITermHint)
    }
  }

  private static func appleString(_ s: String) -> String {
    "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
  }

  static func reveal(_ path: String) {
    let resolved = HistoryPaths.resolve(path)
    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: resolved)])
  }

  static func open(_ path: String) {
    let resolved = HistoryPaths.resolve(path)
    NSWorkspace.shared.open(URL(fileURLWithPath: resolved))
  }
}
