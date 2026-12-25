import Darwin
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
  case attach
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
  public var columns: UInt16?
  public var rows: UInt16?

  public init(
    action: PtyHostAction,
    sessionId: String? = nil,
    command: String? = nil,
    directory: String? = nil,
    title: String? = nil,
    text: String? = nil,
    maxBytes: Int? = nil,
    columns: UInt16? = nil,
    rows: UInt16? = nil
  ) {
    self.action = action
    self.sessionId = sessionId
    self.command = command
    self.directory = directory
    self.title = title
    self.text = text
    self.maxBytes = maxBytes
    self.columns = columns
    self.rows = rows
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

/// 全双工 `attach` 二进制帧协议（零第三方依赖）：
/// 帧头固定 5 字节：`[type: UInt8][length: UInt32 big-endian]` + `length` 字节负载。
public struct PtyAttachFrame: Equatable, Sendable {
  public enum Kind: UInt8, Equatable, Sendable {
    /// Server ↔ Client：原始终端字节（Server→Client 为 PTY 输出；Client→Server 为用户键盘输入）
    case data = 0x01
    /// Client → Server：窗口尺寸变更（4 字节：UInt16 cols + UInt16 rows big-endian）
    case resize = 0x02
    /// Client → Server：客户端主动脱附（仅断开本连接，绝不停止后台 PtySession）
    case detach = 0x03
    /// Server → Client：会话已退出（EOF，负载可选 4 字节 big-endian exitStatus）
    case exit = 0x04
  }

  public enum DecodeError: Error, Equatable, LocalizedError {
    case unknownFrameType(UInt8)
    case payloadTooLarge(UInt32)
    case truncatedFrame
    case ioFailed(Int32)

    public var errorDescription: String? {
      switch self {
      case let .unknownFrameType(raw):
        return "未知的 attach 帧类型：0x\(String(format: "%02x", raw))"
      case let .payloadTooLarge(len):
        return "attach 帧负载超过上限：\(len) 字节"
      case .truncatedFrame:
        return "attach 帧在读取过程中意外截断"
      case let .ioFailed(code):
        return "attach 帧读写失败（errno \(code)：\(String(cString: strerror(code)))）"
      }
    }
  }

  public static let headerSize = 5
  public static let maxPayloadLength: UInt32 = 16 * 1024 * 1024

  public var kind: Kind
  public var payload: Data

  public init(kind: Kind, payload: Data = Data()) {
    self.kind = kind
    self.payload = payload
  }

  public static func data(_ bytes: Data) -> PtyAttachFrame {
    PtyAttachFrame(kind: .data, payload: bytes)
  }

  public static func resize(columns: UInt16, rows: UInt16) -> PtyAttachFrame {
    var colsBE = columns.bigEndian
    var rowsBE = rows.bigEndian
    var body = Data(capacity: 4)
    withUnsafeBytes(of: &colsBE) { body.append(contentsOf: $0) }
    withUnsafeBytes(of: &rowsBE) { body.append(contentsOf: $0) }
    return PtyAttachFrame(kind: .resize, payload: body)
  }

  public static func detach() -> PtyAttachFrame {
    PtyAttachFrame(kind: .detach, payload: Data())
  }

  public static func exit(status: Int32? = nil) -> PtyAttachFrame {
    guard let status else {
      return PtyAttachFrame(kind: .exit, payload: Data())
    }
    var rawBE = UInt32(bitPattern: status).bigEndian
    var body = Data(capacity: 4)
    withUnsafeBytes(of: &rawBE) { body.append(contentsOf: $0) }
    return PtyAttachFrame(kind: .exit, payload: body)
  }

  /// 解析 `.resize` 帧中的 `(columns, rows)`
  public var resizeDimensions: (columns: UInt16, rows: UInt16)? {
    guard kind == .resize, payload.count == 4 else { return nil }
    let bytes = [UInt8](payload)
    let cols = (UInt16(bytes[0]) << 8) | UInt16(bytes[1])
    let rows = (UInt16(bytes[2]) << 8) | UInt16(bytes[3])
    return (cols, rows)
  }

  /// 解析 `.exit` 帧中可选的 4 字节 `exitStatus`
  public var exitStatus: Int32? {
    guard kind == .exit, payload.count == 4 else { return nil }
    let bytes = [UInt8](payload)
    let raw = (UInt32(bytes[0]) << 24)
      | (UInt32(bytes[1]) << 16)
      | (UInt32(bytes[2]) << 8)
      | UInt32(bytes[3])
    return Int32(bitPattern: raw)
  }

  /// 编码为 `[type: UInt8][length: UInt32 big-endian][payload]`
  public func encode() -> Data {
    var out = Data(capacity: Self.headerSize + payload.count)
    out.append(kind.rawValue)
    var lenBE = UInt32(payload.count).bigEndian
    withUnsafeBytes(of: &lenBE) { out.append(contentsOf: $0) }
    if !payload.isEmpty {
      out.append(payload)
    }
    return out
  }

  /// 从字节缓冲头部尝试解码一帧：字节不足返回 `nil`，非法类型或超长负载抛错。
  public static func decode(from buffer: Data) throws -> (frame: PtyAttachFrame, consumed: Int)? {
    guard buffer.count >= headerSize else { return nil }
    let start = buffer.startIndex
    let rawType = buffer[start]
    guard let kind = Kind(rawValue: rawType) else {
      throw DecodeError.unknownFrameType(rawType)
    }
    let length: UInt32 = (UInt32(buffer[start + 1]) << 24)
      | (UInt32(buffer[start + 2]) << 16)
      | (UInt32(buffer[start + 3]) << 8)
      | UInt32(buffer[start + 4])
    guard length <= maxPayloadLength else {
      throw DecodeError.payloadTooLarge(length)
    }
    let total = headerSize + Int(length)
    guard buffer.count >= total else { return nil }
    let payload: Data = length == 0
      ? Data()
      : Data(buffer[(start + headerSize)..<(start + total)])
    return (PtyAttachFrame(kind: kind, payload: payload), total)
  }

  /// 将单帧完整写入文件描述符
  @discardableResult
  public static func write(_ frame: PtyAttachFrame, to fd: Int32) -> Bool {
    PtyHostServer.writeAll(frame.encode(), to: fd)
  }

  /// 从文件描述符阻塞读取一整帧；对端在帧边界正常 EOF 返回 `nil`。
  public static func read(from fd: Int32) throws -> PtyAttachFrame? {
    var header = [UInt8](repeating: 0, count: headerSize)
    let headerRead = try readExact(into: &header, count: headerSize, from: fd, allowEOFAtStart: true)
    guard headerRead else { return nil }

    let rawType = header[0]
    guard let kind = Kind(rawValue: rawType) else {
      throw DecodeError.unknownFrameType(rawType)
    }
    let length: UInt32 = (UInt32(header[1]) << 24)
      | (UInt32(header[2]) << 16)
      | (UInt32(header[3]) << 8)
      | UInt32(header[4])
    guard length <= maxPayloadLength else {
      throw DecodeError.payloadTooLarge(length)
    }
    if length == 0 {
      return PtyAttachFrame(kind: kind, payload: Data())
    }
    var payload = [UInt8](repeating: 0, count: Int(length))
    let payloadRead = try readExact(into: &payload, count: Int(length), from: fd, allowEOFAtStart: false)
    guard payloadRead else {
      throw DecodeError.truncatedFrame
    }
    return PtyAttachFrame(kind: kind, payload: Data(payload))
  }

  private static func readExact(
    into buffer: inout [UInt8],
    count: Int,
    from fd: Int32,
    allowEOFAtStart: Bool
  ) throws -> Bool {
    var offset = 0
    return try buffer.withUnsafeMutableBytes { rawBuf in
      guard let base = rawBuf.baseAddress else { return false }
      while offset < count {
        let n = Darwin.read(fd, base.advanced(by: offset), count - offset)
        if n > 0 {
          offset += n
          continue
        }
        if n == 0 {
          if offset == 0 && allowEOFAtStart {
            return false
          }
          throw DecodeError.truncatedFrame
        }
        let err = errno
        if err == EINTR {
          continue
        }
        throw DecodeError.ioFailed(err)
      }
      return true
    }
  }
}
