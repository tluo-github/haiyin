import Foundation

/// iTerm2 桥接：列出分屏、管理分屏与标签、向指定分屏投递单行消息。
/// 绝不读取屏幕文本，不使用 iTerm2 Python API；iTerm2 未运行时绝不自动拉起。
public enum ITermBridge {
  private static let rs = "\u{001E}"
  private static let us = "\u{001F}"

  /// 列出所有窗口、所有标签、所有分屏（window.tab.pane），不漏掉同标签的左右分屏。
  ///
  /// 必须用**一次** Apple 事件把每个分屏的 ID、tty、名字一起取回：以前逐个分屏 `repeat with s in sessions of t`
  /// 拿到的是「第几个窗口第几个分屏」的序号引用，每读一个属性都会按序号重新找一次；窗口顺序随焦点变化时，
  /// 同一个分屏的 ID 和 tty 会读自两个不同的分屏，成员登记就会被错误地「接班」到别的分屏上。
  /// 目录不再读 iTerm 的 session.path 变量（那又得逐个分屏读），改由调用方按 tty 从进程信息补。
  public static func listPanes(timeout: TimeInterval = 15) throws -> [ITermPane] {
    try tabLayout(timeout: timeout).filter { !$0.sessionId.isEmpty }
  }

  /// 双轨列出全部在线分屏：先拿后台 PTY 活跃会话，再按 iTerm2 是否运行决定是否追加 iTerm2 分屏。
  /// 当 iTerm2 未运行但有后台 PTY 会话时正常返回后台 PTY 列表，绝不抛 `itermNotRunning`；
  /// 当两者均为空时返回 `[]`。
  public static func listAllPanes(timeout: TimeInterval = 15) throws -> [ITermPane] {
    var panes = PtyHostClient.listIfRunning().map { $0.toITermPane() }
    if ProcessScanner.isITermRunning() {
      do {
        panes.append(contentsOf: try listPanes(timeout: timeout))
      } catch HaiyinError.itermNotRunning {
        // 竞态退出：保留已取得的后台 PTY 列表
      } catch {
        if panes.isEmpty { throw error }
      }
    }
    return panes
  }

  /// 双轨列出全部布局槽位（供 `TabManager.list()` 合并后台 PTY 与 iTerm2 窗口/标签结构）。
  static func allTabLayout(timeout: TimeInterval = 15) throws -> [ITermPane] {
    var panes = PtyHostClient.listIfRunning().map { $0.toITermPane() }
    if ProcessScanner.isITermRunning() {
      do {
        panes.append(contentsOf: try tabLayout(timeout: timeout))
      } catch HaiyinError.itermNotRunning {
        // 竞态退出：保留已取得的后台 PTY 列表
      } catch {
        if panes.isEmpty { throw error }
      }
    }
    return panes
  }

  /// 布局额外保留无标签的窗口、无分屏的标签（缺失的序号为 0）。
  static func tabLayout(timeout: TimeInterval = 15) throws -> [ITermPane] {
    guard ProcessScanner.isITermRunning() else {
      throw HaiyinError.itermNotRunning
    }
    let script = """
    set RS to (ASCII character 30)
    set US to (ASCII character 31)
    set out to ""
    tell application "iTerm2"
      set snap to {id of every window, title of every tab of every window, ¬
        {unique ID, tty, name} of every session of every tab of every window}
    end tell
    set windowIds to item 1 of snap
    set tabTitles to item 2 of snap
    set paneData to item 3 of snap
    set allIds to item 1 of paneData
    set allTtys to item 2 of paneData
    set allNames to item 3 of paneData
    repeat with wi from 1 to count of allIds
      set wIds to item wi of allIds
      set windowId to item wi of windowIds
      if (count of wIds) = 0 then
        set out to out & wi & US & 0 & US & 0 & US & US & US & US & windowId & US & RS
      end if
      repeat with ti from 1 to count of wIds
        set tIds to item ti of wIds
        set tabTitle to my escapeField(item ti of item wi of tabTitles, RS, US)
        if (count of tIds) = 0 then
          set out to out & wi & US & ti & US & 0 & US & US & US & US & windowId & US & tabTitle & RS
        end if
        repeat with si from 1 to count of tIds
          set sid to ""
          set stty to ""
          set sname to ""
          try
            set sid to (item si of tIds) as text
          end try
          try
            set stty to (item si of item ti of item wi of allTtys) as text
          end try
          try
            set sname to my escapeField(item si of item ti of item wi of allNames, RS, US)
          end try
          set out to out & wi & US & ti & US & si & US & sid & US & stty & US & sname & US & windowId & US & tabTitle & RS
        end repeat
      end repeat
    end repeat
    return out

    on escapeField(value, RS, US)
      if value is missing value then return ""
      set value to my replaceText(value as text, "%", "%25")
      set value to my replaceText(value, RS, "%1E")
      return my replaceText(value, US, "%1F")
    end escapeField

    on replaceText(value, oldText, newText)
      set AppleScript's text item delimiters to oldText
      set parts to text items of value
      set AppleScript's text item delimiters to newText
      set resultText to parts as text
      set AppleScript's text item delimiters to ""
      return resultText
    end replaceText
    """

    let raw = try runAppleScript(script, args: [], timeout: timeout)
    var panes: [ITermPane] = []
    for rec in raw.components(separatedBy: rs) where !rec.isEmpty {
      let cols = rec.components(separatedBy: us)
      guard cols.count == 8 else { continue }
      let wi = Int(cols[0].trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
      let ti = Int(cols[1].trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
      let si = Int(cols[2].trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
      let sid = cols[3].trimmingCharacters(in: .whitespacesAndNewlines)
      let tty = cols[4].trimmingCharacters(in: .whitespacesAndNewlines)
      var pane = ITermPane(window: wi, tab: ti, pane: si, sessionId: sid, tty: tty, path: "", name: unescapeField(cols[5]))
      pane.windowId = Int(cols[6])
      pane.tabTitle = unescapeField(cols[7])
      panes.append(pane)
    }
    // 目录按 tty 从进程信息补（只读内核进程表，一次扫完）
    let cwds = ProcessScanner.cwdByTTY(panes.map(\.tty))
    for i in panes.indices {
      panes[i].path = cwds[panes[i].tty] ?? ""
    }
    return panes
  }

  private static func unescapeField(_ value: String) -> String {
    value.replacingOccurrences(of: "%1F", with: us)
      .replacingOccurrences(of: "%1E", with: rs)
      .replacingOccurrences(of: "%25", with: "%")
  }

  /// 「打字 → 回车」之间等多久：基础 0.15 秒，每 200 字多等 0.1 秒，最多 1.5 秒。
  /// Codex 等 TUI 会把「短时间内一大串输入 + 紧跟的回车」当成粘贴，回车变成换行，所以字越多等越久。
  public static func enterDelay(forTextLength count: Int) -> TimeInterval {
    min(1.5, 0.15 + 0.1 * Double(max(0, count)) / 200.0)
  }

  /// 向指定分屏输入框投递严格单行文字并回车（换行符会被压平，防止 iTerm write text 提前触发回车）。
  /// 只负责打字和按回车；对方有没有真的收到，由调用方读会话文件确认（见 `DeliveryProbe`）。
  public static func sendLine(sessionId: String, text: String, timeout: TimeInterval = 15) throws {
    if PtyHostProtocol.isPtySessionId(sessionId) {
      try PtyHostClient.sendLine(sessionId: sessionId, text: text, timeout: timeout)
      return
    }
    guard ProcessScanner.isITermRunning() else {
      throw HaiyinError.itermNotRunning
    }
    let singleLine = text
      .replacingOccurrences(of: "\r\n", with: " ")
      .replacingOccurrences(of: "\n", with: " ")
      .replacingOccurrences(of: "\r", with: " ")
      .trimmingCharacters(in: .whitespaces)
    guard !singleLine.isEmpty else { return }

    // 先写入文本（不带自动换行），按字数等一会儿，再单独发送回车键，适配 Claude / agy / Codex TUI 输入框。
    // 等待时间以毫秒整数传给 AppleScript，避免小数点受系统区域格式影响。
    let delayMs = Int((enterDelay(forTextLength: singleLine.count) * 1000).rounded())
    let script = """
    on run argv
      set targetId to item 1 of argv
      set msgText to item 2 of argv
      set waitMs to (item 3 of argv) as integer
      tell application "iTerm2"
        repeat with w in windows
          repeat with t in tabs of w
            repeat with s in sessions of t
              if (unique ID of s) is targetId then
                tell s to write text msgText newline no
                delay (waitMs / 1000)
                tell s to write text ""
                return "ok"
              end if
            end repeat
          end repeat
        end repeat
      end tell
      return "missing"
    end run
    """

    let out = try runAppleScript(script, args: [sessionId, singleLine, String(delayMs)], timeout: timeout)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    if out != "ok" {
      throw HaiyinError.targetOffline(name: sessionId)
    }
  }

  /// 生成向指定分屏以终端括号粘贴（`ESC[200~`…`ESC[201~`，保留换行）写入正文、等待后按回车的 AppleScript（纯函数，方便单测）。
  public static func pasteTextScript() -> String {
    """
    on run argv
      set targetId to item 1 of argv
      set msgText to item 2 of argv
      set waitMs to (item 3 of argv) as integer
      tell application "iTerm2"
        repeat with w in windows
          repeat with t in tabs of w
            repeat with s in sessions of t
              if (unique ID of s) is targetId then
                tell s to write text ((ASCII character 27) & "[200~" & msgText & (ASCII character 27) & "[201~") newline no
                delay (waitMs / 1000)
                tell s to write text ""
                return "ok"
              end if
            end repeat
          end repeat
        end repeat
      end tell
      return "missing"
    end run
    """
  }

  /// 向指定分屏以终端括号粘贴（bracketed paste）写入多行或较长文本，保留换行，稍等后单独按回车。
  /// 只负责粘贴和按回车；对方有没有真的收到，由调用方读 hook / 会话文件确认。
  public static func pasteText(sessionId: String, text: String, timeout: TimeInterval = 15) throws {
    if PtyHostProtocol.isPtySessionId(sessionId) {
      try PtyHostClient.pasteText(sessionId: sessionId, text: text, timeout: timeout)
      return
    }
    guard ProcessScanner.isITermRunning() else {
      throw HaiyinError.itermNotRunning
    }
    let normalized = text
      .replacingOccurrences(of: "\r\n", with: "\n")
      .replacingOccurrences(of: "\r", with: "\n")
    guard !normalized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }

    // 粘贴块比单行输入多给 0.3 秒让 TUI 消化整段内容，再单独发回车提交。
    let delayMs = Int(((enterDelay(forTextLength: normalized.count) + 0.3) * 1000).rounded())
    let out = try runAppleScript(pasteTextScript(), args: [sessionId, normalized, String(delayMs)], timeout: timeout)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    if out != "ok" {
      throw HaiyinError.targetOffline(name: sessionId)
    }
  }

  /// 只补按一次回车（消息停在输入框时用），不打任何字
  public static func pressEnter(sessionId: String, timeout: TimeInterval = 15) throws {
    if PtyHostProtocol.isPtySessionId(sessionId) {
      try PtyHostClient.pressEnter(sessionId: sessionId, timeout: timeout)
      return
    }
    guard ProcessScanner.isITermRunning() else {
      throw HaiyinError.itermNotRunning
    }
    let script = """
    on run argv
      set targetId to item 1 of argv
      tell application "iTerm2"
        repeat with w in windows
          repeat with t in tabs of w
            repeat with s in sessions of t
              if (unique ID of s) is targetId then
                tell s to write text ""
                return "ok"
              end if
            end repeat
          end repeat
        end repeat
      end tell
      return "missing"
    end run
    """
    let out = try runAppleScript(script, args: [sessionId], timeout: timeout)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    if out != "ok" {
      throw HaiyinError.targetOffline(name: sessionId)
    }
  }

  /// 生成向指定分屏发送一次 Esc（ASCII 27，不换行）的 AppleScript（纯函数，方便单测）
  public static func pressEscapeScript() -> String {
    """
    on run argv
      set targetId to item 1 of argv
      tell application "iTerm2"
        repeat with w in windows
          repeat with t in tabs of w
            repeat with s in sessions of t
              if (unique ID of s) is targetId then
                tell s to write text (ASCII character 27) newline no
                return "ok"
              end if
            end repeat
          end repeat
        end repeat
      end tell
      return "missing"
    end run
    """
  }

  /// 只发一次 Esc 键（不换行），用于关掉 agy 等 TUI 启动时可能弹出的提示框
  public static func pressEscape(sessionId: String, timeout: TimeInterval = 15) throws {
    if PtyHostProtocol.isPtySessionId(sessionId) {
      try PtyHostClient.pressEscape(sessionId: sessionId, timeout: timeout)
      return
    }
    guard ProcessScanner.isITermRunning() else {
      throw HaiyinError.itermNotRunning
    }
    let out = try runAppleScript(pressEscapeScript(), args: [sessionId], timeout: timeout)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    if out != "ok" {
      throw HaiyinError.targetOffline(name: sessionId)
    }
  }

  /// 生成向指定分屏发送一次 Ctrl+C（ASCII 3，不换行）的 AppleScript（纯函数，方便单测）
  public static func pressCtrlCScript() -> String {
    """
    on run argv
      set targetId to item 1 of argv
      tell application "iTerm2"
        repeat with w in windows
          repeat with t in tabs of w
            repeat with s in sessions of t
              if (unique ID of s) is targetId then
                tell s to write text (ASCII character 3) newline no
                return "ok"
              end if
            end repeat
          end repeat
        end repeat
      end tell
      return "missing"
    end run
    """
  }

  /// 只发一次 Ctrl+C（`0x03`，不换行），用于清空 Claude Code 未输出被打断后退回输入框的残留内容
  public static func pressCtrlC(sessionId: String, timeout: TimeInterval = 15) throws {
    if PtyHostProtocol.isPtySessionId(sessionId) {
      try PtyHostClient.pressCtrlC(sessionId: sessionId, timeout: timeout)
      return
    }
    guard ProcessScanner.isITermRunning() else {
      throw HaiyinError.itermNotRunning
    }
    let out = try runAppleScript(pressCtrlCScript(), args: [sessionId], timeout: timeout)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    if out != "ok" {
      throw HaiyinError.targetOffline(name: sessionId)
    }
  }

  /// 切到指定分屏并把 iTerm2 拿到前台
  public static func focus(sessionId: String, timeout: TimeInterval = 15) throws {
    if PtyHostProtocol.isPtySessionId(sessionId) {
      throw HaiyinError.invalidArgument("后台 PTY 会话没有 iTerm2 窗口，无法切到前台")
    }
    try changeSession(sessionId: sessionId, timeout: timeout, action: """
                select t
                select s
                select w
                activate
    """)
  }

  /// 把标签标题压平为单行并去首尾空白（防止换行符破坏 AppleScript 或终端标题）。
  public static func normalizeTitle(_ raw: String?) -> String {
    guard let raw else { return "" }
    return raw
      .replacingOccurrences(of: "\r\n", with: " ")
      .replacingOccurrences(of: "\n", with: " ")
      .replacingOccurrences(of: "\r", with: " ")
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// 生成修改指定分屏名称的 AppleScript，成功时返回 `ok:<tty>`（供随后写 OSC 1）。
  /// iTerm2 `-[PTYSession setSessionSpecificProfileValues:]` 会在 Profile 的 Name 与目标值相同时直接跳过，
  /// 因此先置空再设为目标标题，确保触发 `profileNameDidChangeTo:` 刷新会话名。
  ///
  /// T111 真机查明：AppleScript `set name` 只改会话名（session-specific Profile 的 Name），**不会**打开
  /// 标题组件里的「会话名」；而 iTerm2 默认标题组件只有 Job，标签于是只显示进程名（agy / claude）。
  /// `name of session` 读回的也是合成后的显示标题，所以改完立刻读回仍是进程名。
  /// 真正让标签显示会话名的，是终端里收到 OSC 1（图标名）：iTerm2 会把它设为会话名并打开临时会话名组件
  /// （`PTYSession setUntrustedIconName:` → `enableSessionNameTitleComponentIfPossible`），见 `rename`。
  public static func renameScript() -> String {
    changeSessionScript(action: """
                set newTitle to item 2 of argv
                set name of s to ""
                set name of s to newTitle
                return "ok:" & (tty of s)
    """)
  }

  /// 修改指定分屏的标签标题：后台 PTY 走守护进程改名；iTerm2 先 AppleScript 设会话名，再往该分屏 tty 写一次 OSC 1。
  /// 写的是终端输出（转义序列，不显示字符），不是往 AI CLI 打字；AI CLI 看不到它。
  public static func rename(sessionId: String, title: String, timeout: TimeInterval = 15) throws {
    let clean = normalizeTitle(title)
    guard !clean.isEmpty else {
      throw HaiyinError.invalidArgument("请输入标签标题")
    }
    if PtyHostProtocol.isPtySessionId(sessionId) {
      try PtyHostClient.rename(sessionId: sessionId, title: clean, timeout: timeout)
      return
    }
    guard ProcessScanner.isITermRunning() else {
      throw HaiyinError.itermNotRunning
    }
    let out = try runAppleScript(renameScript(), args: [sessionId, clean], timeout: timeout)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    guard out.hasPrefix("ok") else {
      throw HaiyinError.invalidArgument("找不到在线分屏「\(sessionId)」")
    }
    let tty = out.hasPrefix("ok:") ? String(out.dropFirst(3)) : ""
    try writeIconTitle(clean, toTTY: tty)
  }

  /// OSC 1 设图标名（iTerm2 的标签标题）：`ESC ] 1 ; <标题> BEL`。
  /// 标题里的 C0/C1 控制字符与 DEL 一律剔除，防止提前结束序列或夹带别的转义；剔完为空返回 nil。
  public static func iconTitleSequence(_ title: String) -> String? {
    let payload = oscSafeTitle(title)
    guard !payload.isEmpty else { return nil }
    return "\u{1B}]1;\(payload)\u{07}"
  }

  /// 去掉 C0（0x00–0x1F）、DEL（0x7F）、C1（0x80–0x9F）控制字符，并压平换行、去首尾空白。
  public static func oscSafeTitle(_ title: String) -> String {
    let flat = normalizeTitle(title)
    var scalars = String.UnicodeScalarView()
    for s in flat.unicodeScalars where !(s.value < 0x20 || (0x7F...0x9F).contains(s.value)) {
      scalars.append(s)
    }
    return String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// 往分屏 tty 写一次 OSC 1。只接受 `/dev/tty*`；`O_NOCTTY` 不抢控制终端，`O_NONBLOCK` 防止流控时卡住。
  static func writeIconTitle(_ title: String, toTTY tty: String) throws {
    guard let seq = iconTitleSequence(title) else { return }
    let path = tty.trimmingCharacters(in: .whitespacesAndNewlines)
    guard path.hasPrefix("/dev/tty") else {
      throw HaiyinError.itermError("会话名已改，但拿不到分屏 tty，标签标题可能仍显示进程名")
    }
    let fd = open(path, O_WRONLY | O_NOCTTY | O_NONBLOCK)
    guard fd >= 0 else {
      throw HaiyinError.itermError("会话名已改，但打不开 \(path)（errno \(errno)），标签标题可能仍显示进程名")
    }
    defer { close(fd) }
    let bytes = Array(seq.utf8)
    let written = bytes.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    guard written == bytes.count else {
      throw HaiyinError.itermError("会话名已改，但写 \(path) 未完成（\(written)/\(bytes.count)），标签标题可能仍显示进程名")
    }
  }

  /// 只关闭匹配唯一 ID 的分屏；后台 PTY 走守护进程 stop，iTerm2 标签里还有其他分屏时保留标签。
  public static func closeSession(sessionId: String, timeout: TimeInterval = 15) throws {
    if PtyHostProtocol.isPtySessionId(sessionId) {
      try PtyHostClient.stop(sessionId: sessionId, timeout: timeout)
      return
    }
    try changeSession(sessionId: sessionId, timeout: timeout, action: "close s")
  }

  private static func changeSessionScript(action: String) -> String {
    """
    on run argv
      set targetId to item 1 of argv
      tell application "iTerm2"
        repeat with w in (get windows)
          if (count of tabs of w) > 0 then
            repeat with t in (get tabs of w)
              if (count of sessions of t) > 0 then
                repeat with s in (get sessions of t)
                  if (unique ID of s) is targetId then
                    \(action)
                    return "ok"
                  end if
                end repeat
              end if
            end repeat
          end if
        end repeat
      end tell
      return "missing"
    end run
    """
  }

  private static func changeSession(
    sessionId: String, args: [String] = [], timeout: TimeInterval, action: String
  ) throws {
    guard ProcessScanner.isITermRunning() else {
      throw HaiyinError.itermNotRunning
    }
    let script = changeSessionScript(action: action)
    let out = try runAppleScript(script, args: [sessionId] + args, timeout: timeout)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    if out != "ok" {
      throw HaiyinError.invalidArgument("找不到在线分屏「\(sessionId)」")
    }
  }

  /// 生成新开标签并可选设置会话名的 AppleScript（纯函数，方便单测）。
  /// `item 1 of argv` 为启动命令，`item 2 of argv` 为期望会话名（空串表示不改名）；不抢焦点。
  public static func openTabScript() -> String {
    """
    on run argv
      set launchCmd to item 1 of argv
      set sessionTitle to item 2 of argv
      tell application "iTerm2"
        if (count of windows) = 0 then
          set w to (create window with default profile command launchCmd)
          set targetSession to current session of w
        else
          tell current window
            set t to (create tab with default profile command launchCmd)
          end tell
          set targetSession to current session of t
        end if
        if sessionTitle is not "" then
          set name of targetSession to ""
          set name of targetSession to sessionTitle
        end if
        return (unique ID of targetSession) as text
      end tell
    end run
    """
  }

  /// 在 iTerm2 当前窗口新开一个标签（没有窗口就新开窗口），cd 到目录执行命令，返回新分屏的 unique ID。
  /// 传入非空 `title` 时，建完标签立即把会话名设为 `title`，并在启动脚本里关闭 zsh / Claude Code 的自动改标题。
  /// 和 App 一样走一次性临时脚本（执行时自删），避免长开场任务被终端截断；命令退出后留在该目录的交互式 zsh。
  /// 不抢焦点（不 activate），iTerm2 没开时直接报错、不自动拉起。
  public static func openTab(
    command: String,
    directory: String,
    title: String? = nil,
    timeout: TimeInterval = 20
  ) throws -> String {
    guard ProcessScanner.isITermRunning() else {
      throw HaiyinError.itermNotRunning
    }
    let cleanTitle = normalizeTitle(title)
    let scriptPath = try writeLaunchScript(command: command, directory: directory, title: cleanTitle.isEmpty ? nil : cleanTitle)
    let launchLine = "/bin/zsh -l " + HaiyinPaths.shellQuote(scriptPath)
    let out: String
    do {
      out = try runAppleScript(openTabScript(), args: [launchLine, cleanTitle], timeout: timeout)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    } catch {
      try? FileManager.default.removeItem(atPath: scriptPath)
      throw error
    }
    guard !out.isEmpty else {
      throw HaiyinError.itermError("新标签已开，但没拿到分屏 ID")
    }
    return out
  }

  /// 生成一次性启动脚本：cd 到目录 → 执行命令 → 落回交互式 zsh。
  /// 传入非空 `title` 时顺带导出 `DISABLE_AUTO_TITLE=true` 与 `CLAUDE_CODE_DISABLE_TERMINAL_TITLE=1`，
  /// 防止 shell 主题与 Claude Code 发 OSC 标题转义序列覆盖会话名；并由分屏自己发一次 OSC 1 把标签标题设为 `title`。
  public static func launchScriptBody(
    command: String,
    directory: String,
    title: String? = nil,
    scriptRemovesItself: Bool = true
  ) -> String {
    let q = HaiyinPaths.shellQuote
    var lines: [String] = ["#!/bin/zsh -l"]
    if scriptRemovesItself { lines.append("rm -f \"$0\"") }
    lines.append("export PATH=\"$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/opt/homebrew/opt/rustup/bin:$HOME/.cargo/bin:$PATH\"")
    if !normalizeTitle(title).isEmpty {
      lines.append("export DISABLE_AUTO_TITLE=true")
      lines.append("export CLAUDE_CODE_DISABLE_TERMINAL_TITLE=1")
      // T111：AppleScript set name 不会让 iTerm2 默认（只显示 Job）的标签显示会话名，
      // 由分屏自己发一次 OSC 1，iTerm2 才会打开会话名组件、把标签标题设为 title
      let safe = oscSafeTitle(title ?? "")
      if !safe.isEmpty { lines.append("printf '\\033]1;%s\\007' \(q(safe))") }
    }
    lines += [
      "if ! cd \(q(directory)); then",
      "  printf '工作目录不存在：%s\\n' \(q(directory))",
      "  exec /bin/zsh -l",
      "fi",
      "printf '\\033]1337;CurrentDir=%s\\007' \"$PWD\"",
    ]
    let cmd = command.trimmingCharacters(in: .whitespacesAndNewlines)
    if !cmd.isEmpty {
      lines.append("printf '\\033[2m→ %s\\033[0m\\n' \(q(HaiyinPaths.pretty(directory)))")
      lines.append(cmd)
    }
    lines.append("exec /bin/zsh -l")
    return lines.joined(separator: "\n") + "\n"
  }

  private static func writeLaunchScript(command: String, directory: String, title: String? = nil) throws -> String {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("desk-start-\(UUID().uuidString.lowercased()).zsh")
    let body = launchScriptBody(command: command, directory: directory, title: title)
    try body.write(to: url, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    return url.path
  }

  /// 解析当前进程所在分屏 ID：优先读海印后台 PTY 注入的 `HAIYIN_PANE_ID`，
  /// 再回退解析 `ITERM_SESSION_ID`（如 `w0t6p0:40A30EF6-...` → 取冒号后的 UUID）。
  public static func currentSessionIdFromEnv(_ env: [String: String] = ProcessInfo.processInfo.environment) -> String? {
    if let paneId = env["HAIYIN_PANE_ID"]?.trimmingCharacters(in: .whitespacesAndNewlines), !paneId.isEmpty {
      return paneId
    }
    guard let raw = env["ITERM_SESSION_ID"], !raw.isEmpty else { return nil }
    if let colon = raw.lastIndex(of: ":") {
      let id = String(raw[raw.index(after: colon)...]).trimmingCharacters(in: .whitespacesAndNewlines)
      return id.isEmpty ? nil : id
    }
    return raw.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  // MARK: - AppleScript 执行器

  private static func runAppleScript(_ source: String, args: [String], timeout: TimeInterval) throws -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    process.arguments = ["-"] + args

    let stdinPipe = Pipe()
    let stdoutPipe = Pipe()
    let stderrPipe = Pipe()
    process.standardInput = stdinPipe
    process.standardOutput = stdoutPipe
    process.standardError = stderrPipe

    do {
      try process.run()
    } catch {
      throw HaiyinError.itermError(error.localizedDescription)
    }

    stdinPipe.fileHandleForWriting.write(Data(source.utf8))
    try? stdinPipe.fileHandleForWriting.close()

    // 超时先礼后兵：先 SIGTERM，2 秒后还在就 SIGKILL，保证调用方一定能在超时后脱身（T14：say 必须限时退出）
    let timedOut = LockedBox(false)
    let pid = process.processIdentifier
    let timer = DispatchWorkItem {
      if process.isRunning {
        timedOut.set(true)
        process.terminate()
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
          if process.isRunning { kill(pid, SIGKILL) }
        }
      }
    }
    DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)

    let errBox = LockedBox(Data())
    let group = DispatchGroup()
    group.enter()
    DispatchQueue.global().async {
      errBox.set(stderrPipe.fileHandleForReading.readDataToEndOfFile())
      group.leave()
    }

    let outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
    group.wait()
    process.waitUntilExit()
    timer.cancel()

    if timedOut.get() {
      throw HaiyinError.itermError("读取 iTerm2 超时（\(Int(timeout)) 秒），请检查是否有未点击的自动化授权弹窗")
    }

    if process.terminationStatus != 0 {
      let errText = String(decoding: errBox.get(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
      if errText.contains("-1743") || errText.contains("Not authorized to send Apple events") {
        throw HaiyinError.itermError("没有控制 iTerm2 的权限，请到「系统设置 → 隐私与安全性 → 自动化」允许「海印」/ haiyin 控制 iTerm（\(errText)）")
      }
      throw HaiyinError.itermError(errText.isEmpty ? "osascript 退出码 \(process.terminationStatus)" : errText)
    }

    return String(decoding: outData, as: UTF8.self)
  }
}

private final class LockedBox<T>: @unchecked Sendable {
  private let lock = NSLock()
  private var value: T
  init(_ value: T) { self.value = value }
  func get() -> T { lock.withLock { value } }
  func set(_ newValue: T) { lock.withLock { value = newValue } }
}
