import Foundation

/// 后台 PTY 托管协议：统一 `pty-` 会话标识、JSON-Line IPC 模型与 ANSI/OSC 控制序列清理。
public enum PtyHostProtocol {
  public static let sessionIdPrefix = "pty-"

  /// 判断是否为后台 PTY 托管会话 ID（`pty-` 前缀且后跟非空标识）
  public static func isPtySessionId(_ id: String) -> Bool {
    guard id.hasPrefix(sessionIdPrefix) else { return false }
    let suffix = id.dropFirst(sessionIdPrefix.count)
    return !suffix.isEmpty
  }

  /// 生成新的后台 PTY 会话 ID（`pty-<8位小写十六进制>`）
  public static func makeSessionId() -> String {
    let hex = String(format: "%08x", UInt32.random(in: 0...UInt32.max))
    return sessionIdPrefix + hex
  }

  /// 剥离终端输出的 ANSI CSI / OSC / DCS / 单字节转义与冗余控制字符（保留 `\n` 与 `\t`）。
  public static func stripANSI(_ input: String) -> String {
    stripANSIWithRemainder(input).cleaned
  }

  /// 流式剥离 ANSI/OSC 序列，并将末尾可能尚未接收完整的 ESC 残片留到下一次拼接（防止跨 chunk 泄漏半截控制序列）。
  static func stripANSIWithRemainder(_ input: String) -> (cleaned: String, remainder: String) {
    let bytes = Array(input.utf8)
    let count = bytes.count
    var out: [UInt8] = []
    out.reserveCapacity(count)

    var i = 0
    while i < count {
      let b = bytes[i]
      if b == 0x1B { // ESC
        guard i + 1 < count else {
          return (String(decoding: out, as: UTF8.self), String(decoding: bytes[i...], as: UTF8.self))
        }
        let next = bytes[i + 1]
        if next == UInt8(ascii: "[") {
          // CSI: ESC [ [0x30-0x3F]* [0x20-0x2F]* [0x40-0x7E]
          var j = i + 2
          while j < count && (0x30...0x3F).contains(bytes[j]) { j += 1 }
          while j < count && (0x20...0x2F).contains(bytes[j]) { j += 1 }
          if j < count && (0x40...0x7E).contains(bytes[j]) {
            i = j + 1
            continue
          }
          if j == count && (count - i) <= 64 {
            return (String(decoding: out, as: UTF8.self), String(decoding: bytes[i...], as: UTF8.self))
          }
          i += 2
          continue
        } else if next == UInt8(ascii: "]") {
          // OSC: ESC ] ... (BEL 0x07 | ST ESC \)
          var j = i + 2
          var closed = false
          while j < count {
            if bytes[j] == 0x07 {
              i = j + 1
              closed = true
              break
            }
            if bytes[j] == 0x1B && j + 1 < count && bytes[j + 1] == UInt8(ascii: "\\") {
              i = j + 2
              closed = true
              break
            }
            j += 1
          }
          if closed { continue }
          if (count - i) <= 256 {
            return (String(decoding: out, as: UTF8.self), String(decoding: bytes[i...], as: UTF8.self))
          }
          i += 2
          continue
        } else if next == UInt8(ascii: "P") || next == UInt8(ascii: "^") || next == UInt8(ascii: "_") {
          // DCS / PM / APC: ESC <P|^|_> ... ST (ESC \)
          var j = i + 2
          var closed = false
          while j < count {
            if bytes[j] == 0x1B && j + 1 < count && bytes[j + 1] == UInt8(ascii: "\\") {
              i = j + 2
              closed = true
              break
            }
            j += 1
          }
          if closed { continue }
          if (count - i) <= 256 {
            return (String(decoding: out, as: UTF8.self), String(decoding: bytes[i...], as: UTF8.self))
          }
          i += 2
          continue
        } else if next == UInt8(ascii: "(") || next == UInt8(ascii: ")") || next == UInt8(ascii: "*") || next == UInt8(ascii: "+") {
          // 字符集切换：ESC ( X 等三字节序列
          if i + 2 < count {
            i += 3
            continue
          }
          return (String(decoding: out, as: UTF8.self), String(decoding: bytes[i...], as: UTF8.self))
        } else {
          // 其他两字节 ESC 序列（如 ESC = / ESC > / ESC M 等）
          i += 2
          continue
        }
      }

      if b == 0x0D { // \r：遇 \r\n 折叠成 \n，单独 \r 丢弃
        i += 1
        continue
      }
      if b == 0x0A || b == 0x09 { // 保留 \n 与 \t
        out.append(b)
        i += 1
        continue
      }
      if b < 0x20 || b == 0x7F { // 剔除其余 C0 与 DEL
        i += 1
        continue
      }
      out.append(b)
      i += 1
    }

    return (String(decoding: out, as: UTF8.self), "")
  }
}

/// 单个后台 PTY 会话的元信息快照
public struct PtySessionInfo: Codable, Hashable, Sendable {
  public var sessionId: String
  public var pid: Int32
  public var pgid: Int32
  public var tty: String
  public var cwd: String
  public var title: String
  public var startedAt: String
  public var alive: Bool

  public init(
    sessionId: String,
    pid: Int32,
    pgid: Int32,
    tty: String,
    cwd: String,
    title: String,
    startedAt: String = HaiyinTime.nowISO(),
    alive: Bool = true
  ) {
    self.sessionId = sessionId
    self.pid = pid
    self.pgid = pgid
    self.tty = tty
    self.cwd = cwd
    self.title = title
    self.startedAt = startedAt
    self.alive = alive
  }

  /// 转为统一分屏模型（供 `HaiyinCoordinator` / `TabManager` 与 iTerm2 分屏同轨处理）
  public func toITermPane() -> ITermPane {
    ITermPane(
      window: 0,
      tab: 0,
      pane: 0,
      sessionId: sessionId,
      tty: tty,
      path: cwd,
      name: title
    )
  }
}

/// 守护进程 JSON-Line IPC 动作类型
public enum PtyHostAction: String, Codable, Sendable {
  case ping
  case list
  case start
  case sendLine
  case pasteText
  case pressEnter
  case pressEscape
  case rename
  case stop
  case tail
  case shutdown
}

/// 客户端 → 服务端单行 JSON 请求
public struct PtyHostRequest: Codable, Sendable {
  public var action: PtyHostAction
  public var sessionId: String?
  public var command: String?
  public var directory: String?
  public var title: String?
  public var text: String?
  public var maxBytes: Int?

  public init(
    action: PtyHostAction,
    sessionId: String? = nil,
    command: String? = nil,
    directory: String? = nil,
    title: String? = nil,
    text: String? = nil,
    maxBytes: Int? = nil
  ) {
    self.action = action
    self.sessionId = sessionId
    self.command = command
    self.directory = directory
    self.title = title
    self.text = text
    self.maxBytes = maxBytes
  }
}

/// 服务端 → 客户端单行 JSON 响应
public struct PtyHostResponse: Codable, Sendable {
  public var ok: Bool
  public var error: String?
  public var notFound: Bool?
  public var pid: Int32?
  public var session: PtySessionInfo?
  public var sessions: [PtySessionInfo]?
  public var output: String?

  public init(
    ok: Bool,
    error: String? = nil,
    notFound: Bool? = nil,
    pid: Int32? = nil,
    session: PtySessionInfo? = nil,
    sessions: [PtySessionInfo]? = nil,
    output: String? = nil
  ) {
    self.ok = ok
    self.error = error
    self.notFound = notFound
    self.pid = pid
    self.session = session
    self.sessions = sessions
    self.output = output
  }

  public static func failure(_ message: String, notFound: Bool = false) -> PtyHostResponse {
    PtyHostResponse(ok: false, error: message, notFound: notFound ? true : nil)
  }
}
