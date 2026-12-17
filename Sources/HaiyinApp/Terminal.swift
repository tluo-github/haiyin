import AppKit
import HaiyinCore

/// 在 iTerm 里开一个新标签页（iTerm 没开就开一个窗口），cd 到目录再执行命令。
/// 通过临时脚本 + `create tab ... command` 直接启动，避免 `write text` 在 zsh 尚未初始化完时
/// 出现开头重复回显、多行长 prompt 被 PTY 1024 字节截断乱码的问题；命令结束后自动 `exec /bin/zsh -l` 留在当前目录。
enum Terminal {
  static func run(_ command: String, in dir: String) {
    let cmd = command.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let launchCmd = makeLaunchScript(command: cmd, dir: dir) else {
      runViaWriteText(command: cmd, dir: dir)
      return
    }
    let script = """
    set wasRunning to application "iTerm" is running
    tell application "iTerm"
      activate
      if wasRunning and (count of windows) > 0 then
        tell current window
          create tab with default profile command \(appleString(launchCmd))
        end tell
      else
        if not wasRunning then delay 1
        if (count of windows) = 0 then
          create window with default profile command \(appleString(launchCmd))
        else
          tell current window
            create tab with default profile command \(appleString(launchCmd))
          end tell
        end if
      end if
    end tell
    """
    osascript(script, failure: "没能在 iTerm 里打开")
  }

  /// 生成一次性启动脚本（执行时自删），返回交给 iTerm `command` 的启动行
  private static func makeLaunchScript(command: String, dir: String) -> String? {
    let fileURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("haiyin-launch-\(UUID().uuidString.lowercased()).zsh")
    var lines: [String] = [
      "#!/bin/zsh -l",
      "rm -f \"$0\"",
      "export PATH=\"$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/opt/homebrew/opt/rustup/bin:$HOME/.cargo/bin:$PATH\"",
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
      return "/bin/zsh -l \(shq(fileURL.path))"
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

  /// 后台跑一段 AppleScript；失败时弹窗说明（多半是「自动化」授权没给）
  static func osascript(_ script: String, failure: String) {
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
      DispatchQueue.main.async {
        let a = NSAlert()
        a.messageText = failure
        a.informativeText = msg + "\n\n第一次用时 macOS 会问是否允许“海印”控制 iTerm，要点允许；点错了到 系统设置 → 隐私与安全性 → 自动化 里打开。"
        a.runModal()
      }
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
