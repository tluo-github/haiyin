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

/// `attach` 历史回放清洗工具：
/// 128KB 原始 ANSI 缓冲回放给新附着的终端（如 iTerm2）前，剥离会诱导终端向 stdin 发送自动应答的查询序列，
/// 防止应答转义串被透传回后台 AI CLI 变成误输入；同时完整保留着色 SGR、光标移动、清屏、切屏、括号粘贴与 UTF-8 文本。
public enum PtyAttachReplay {
  /// 会触发终端回报的 XTerm XTWINOPS `ESC [ <ps> t` 参数集合
  private static let windowReportParams: Set<Int> = [11, 13, 14, 15, 16, 18, 19, 20, 21]

  /// 剥离历史回放中的终端查询序列（按原始字节线性扫描，保留其余全部控制序列与 UTF-8 字节）。
  public static func stripTerminalQueries(_ data: Data) -> Data {
    guard !data.isEmpty else { return data }
    let bytes = [UInt8](data)
    let count = bytes.count
    var out: [UInt8] = []
    out.reserveCapacity(count)

    var i = 0
    while i < count {
      if bytes[i] == 0x1B, i + 1 < count {
        let next = bytes[i + 1]
        if next == UInt8(ascii: "[") {
          if let end = matchCSIQueryEnd(in: bytes, from: i) {
            i = end
            continue
          }
        } else if next == UInt8(ascii: "]") {
          if let end = matchOSCQueryEnd(in: bytes, from: i) {
            i = end
            continue
          }
        } else if next == UInt8(ascii: "P") {
          if let end = matchDCSQueryEnd(in: bytes, from: i) {
            i = end
            continue
          }
        }
      }
      out.append(bytes[i])
      i += 1
    }
    return Data(out)
  }

  /// 匹配会触发终端自动应答的 CSI 查询序列，命中返回闭合后的下标，否则返回 `nil`。
  private static func matchCSIQueryEnd(in bytes: [UInt8], from start: Int) -> Int? {
    let count = bytes.count
    let paramStart = start + 2
    var j = paramStart
    while j < count && (0x30...0x3F).contains(bytes[j]) { j += 1 }
    let paramEnd = j
    let interStart = j
    while j < count && (0x20...0x2F).contains(bytes[j]) { j += 1 }
    let interEnd = j
    guard j < count && (0x40...0x7E).contains(bytes[j]) else { return nil }

    let finalByte = bytes[j]
    let params = bytes[paramStart..<paramEnd]
    let inters = bytes[interStart..<interEnd]

    // 1. DSR / CPR：ESC [ [?] [0-9;]* n（如 5n / 6n / ?6n / ?996n）
    if finalByte == UInt8(ascii: "n"), inters.isEmpty,
       isDigitsAndSemicolons(params, allowedLeading: [UInt8(ascii: "?")]) {
      return j + 1
    }

    // 2. 主/次/三次 DA：ESC [ [?>=]? [0-9;]* c（如 c / 0c / >c / >0c / =c / ?c）
    if finalByte == UInt8(ascii: "c"), inters.isEmpty,
       isDigitsAndSemicolons(params, allowedLeading: [UInt8(ascii: "?"), UInt8(ascii: ">"), UInt8(ascii: "=")]) {
      return j + 1
    }

    // 3. DECRQM 模式状态查询：ESC [ [?] [0-9;]* $ p（如 ?2004$p / 4$p）
    if finalByte == UInt8(ascii: "p"),
       inters.count == 1, inters.first == UInt8(ascii: "$"),
       isDigitsAndSemicolons(params, allowedLeading: [UInt8(ascii: "?")]) {
      return j + 1
    }

    // 4. XTVERSION 终端版本查询：ESC [ > [0-9;]* q
    if finalByte == UInt8(ascii: "q"), inters.isEmpty,
       params.first == UInt8(ascii: ">"),
       isDigitsAndSemicolons(params.dropFirst(), allowedLeading: []) {
      return j + 1
    }

    // 5. Kitty 键盘协议查询：ESC [ ? u（保留普通光标恢复 ESC [ u）
    if finalByte == UInt8(ascii: "u"), inters.isEmpty,
       params.count == 1, params.first == UInt8(ascii: "?") {
      return j + 1
    }

    // 6. XTWINOPS 窗口汇报查询：ESC [ <ps>[;...] t（11/13/14/15/16/18/19/20/21t）
    if finalByte == UInt8(ascii: "t"), inters.isEmpty,
       !params.isEmpty,
       isDigitsAndSemicolons(params, allowedLeading: []),
       let ps = firstLeadingInt(in: params),
       windowReportParams.contains(ps) {
      return j + 1
    }

    return nil
  }

  /// 匹配 OSC 颜色/剪贴板查询序列：ESC ] <num> ; [sub;] ? (BEL | ESC \)
  private static func matchOSCQueryEnd(in bytes: [UInt8], from start: Int) -> Int? {
    let count = bytes.count
    let bodyStart = start + 2
    var j = bodyStart
    let limit = min(count, bodyStart + 512)
    var bodyEnd: Int?
    var seqEnd: Int?

    while j < limit {
      let b = bytes[j]
      if b == 0x07 { // BEL
        bodyEnd = j
        seqEnd = j + 1
        break
      }
      if b == 0x1B {
        if j + 1 < count && bytes[j + 1] == UInt8(ascii: "\\") { // ST
          bodyEnd = j
          seqEnd = j + 2
        }
        break
      }
      if b == 0x0A || b == 0x0D { // 换行说明未闭合
        break
      }
      j += 1
    }
    guard let bodyEnd, let seqEnd, bodyEnd > bodyStart else { return nil }

    let body = bytes[bodyStart..<bodyEnd]
    // 解析起始 OSC 编号 <num>;
    guard let semi = body.firstIndex(of: UInt8(ascii: ";")) else { return nil }
    let numSlice = body[body.startIndex..<semi]
    guard !numSlice.isEmpty,
          let oscNum = parseExactDecimal(numSlice),
          oscNum >= 4 else { // 跳过 0/1/2 窗口与标签标题设置
      return nil
    }

    let restStart = body.index(after: semi)
    guard restStart < body.endIndex else { return nil }
    let rest = body[restStart..<body.endIndex]

    // 1) 单参数或多连续问号查询：OSC 10;? / OSC 11;? / OSC 10;?;?
    if isQuestionQueryList(rest) {
      return seqEnd
    }

    // 2) 带索引的颜色查询：OSC 4;<idx>;? / OSC 5;<idx>;?
    if let secondSemi = rest.firstIndex(of: UInt8(ascii: ";")) {
      let sub = rest[rest.startIndex..<secondSemi]
      let tailStart = rest.index(after: secondSemi)
      let tail = rest[tailStart..<rest.endIndex]
      if tail.count == 1 && tail.first == UInt8(ascii: "?") {
        // 数字索引（如 4;0;?）或剪贴板目标（OSC 52;c;?）
        if (!sub.isEmpty && parseExactDecimal(sub) != nil) || oscNum == 52 {
          return seqEnd
        }
      }
    }

    return nil
  }

  /// 匹配 DCS 查询序列：ESC P ($q | +q) ... ESC \
  private static func matchDCSQueryEnd(in bytes: [UInt8], from start: Int) -> Int? {
    let count = bytes.count
    guard start + 4 <= count else { return nil }
    let kind = bytes[start + 2]
    guard (kind == UInt8(ascii: "$") || kind == UInt8(ascii: "+")),
          bytes[start + 3] == UInt8(ascii: "q") else {
      return nil
    }
    var j = start + 4
    let limit = min(count, start + 1024)
    while j < limit {
      let b = bytes[j]
      if b == 0x1B {
        if j + 1 < count && bytes[j + 1] == UInt8(ascii: "\\") {
          return j + 2
        }
        return nil
      }
      if b == 0x0A || b == 0x0D {
        return nil
      }
      j += 1
    }
    return nil
  }

  private static func isDigitsAndSemicolons(_ slice: ArraySlice<UInt8>, allowedLeading: Set<UInt8>) -> Bool {
    var cur = slice
    if let first = cur.first, allowedLeading.contains(first) {
      cur = cur.dropFirst()
    }
    for b in cur {
      if !((0x30...0x39).contains(b) || b == UInt8(ascii: ";")) {
        return false
      }
    }
    return true
  }

  private static func firstLeadingInt(in slice: ArraySlice<UInt8>) -> Int? {
    let end = slice.firstIndex(of: UInt8(ascii: ";")) ?? slice.endIndex
    return parseExactDecimal(slice[slice.startIndex..<end])
  }

  private static func parseExactDecimal(_ slice: ArraySlice<UInt8>) -> Int? {
    guard !slice.isEmpty else { return nil }
    var value = 0
    for b in slice {
      guard (0x30...0x39).contains(b) else { return nil }
      let digit = Int(b - 0x30)
      if value > 1_000_000 { return nil }
      value = value * 10 + digit
    }
    return value
  }

  private static func isQuestionQueryList(_ slice: ArraySlice<UInt8>) -> Bool {
    guard !slice.isEmpty else { return false }
    var expectingQuestion = true
    for b in slice {
      if expectingQuestion {
        guard b == UInt8(ascii: "?") else { return false }
        expectingQuestion = false
      } else {
        guard b == UInt8(ascii: ";") else { return false }
        expectingQuestion = true
      }
    }
    return !expectingQuestion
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
  case pressCtrlC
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
