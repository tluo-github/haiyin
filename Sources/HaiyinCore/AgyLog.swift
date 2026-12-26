import Foundation

/// 读取 agy 启动日志（glog 格式）判就绪与送达的纯函数集合（只读，不写不删不移动）。
public enum AgyLog {
  /// 默认 agy 日志目录
  public static var defaultLogDir: String {
    NSHomeDirectory() + "/.gemini/antigravity-cli/log"
  }

  /// 日志文件名前后缀
  public static let filePrefix = "cli-"
  public static let fileSuffix = ".log"
  /// 匹配 pid 时最多扫描文件前多少行
  public static let pidScanLineLimit = 40
  /// 日志修改时间相对进程启动时间的提前容差（秒）
  public static let mtimeTolerance: TimeInterval = 2.0
  /// 文本匹配比对的前缀字符数
  public static let matchPrefixLength = 60

  // MARK: - 匹配标记常量（agy 升级改措辞时只改这里）

  /// 对应进程 pid 行标记：`Starting language server process with pid <pid>`
  public static let pidMarkerPrefix = "Starting language server process with pid "
  /// 就绪行标记：`experiment_manager.go:93] Experiments refreshed after login`
  public static let readyMarker = "Experiments refreshed after login"
  /// 送达行标记：`input_loop.go:145] HandleUserInput called with text: "<原文>"`
  public static let userInputMarker = "HandleUserInput called with text: \""
  /// 当前流式会话行标记：`Streaming conversation <id>`
  public static let streamingConversationMarker = "Streaming conversation "
  /// 新建会话行标记：`Created conversation <id> (backend=...)`
  public static let createdConversationMarker = "Created conversation "
  /// 账号不具备 Antigravity 资格行标记：`Account ineligible: <reason>`
  public static let accountIneligibleMarker = "Account ineligible:"
  /// 资格校验失败行标记：`Eligibility check failed: <reason>`
  public static let eligibilityFailedMarker = "Eligibility check failed:"

  private struct LogPathCacheKey: Hashable {
    let dir: String
    let pid: Int32
  }

  private struct LogPathCacheEntry {
    let path: String
    let startDate: Date?
  }

  private final class LogPathCache: @unchecked Sendable {
    static let shared = LogPathCache()
    private let lock = NSLock()
    private var entries: [LogPathCacheKey: LogPathCacheEntry] = [:]
    private let maxEntries = 256

    func get(dir: String, pid: Int32, startDate: Date?) -> String? {
      let key = LogPathCacheKey(dir: dir, pid: pid)
      lock.lock()
      defer { lock.unlock() }
      guard let entry = entries[key] else { return nil }
      if let a = entry.startDate, let b = startDate, abs(a.timeIntervalSince(b)) > mtimeTolerance {
        entries.removeValue(forKey: key)
        return nil
      }
      return entry.path
    }

    func set(dir: String, pid: Int32, startDate: Date?, path: String) {
      let key = LogPathCacheKey(dir: dir, pid: pid)
      lock.lock()
      defer { lock.unlock() }
      if entries.count >= maxEntries, entries[key] == nil {
        entries.removeAll(keepingCapacity: true)
      }
      entries[key] = LogPathCacheEntry(path: path, startDate: startDate)
    }

    func remove(dir: String, pid: Int32) {
      let key = LogPathCacheKey(dir: dir, pid: pid)
      lock.lock()
      defer { lock.unlock() }
      entries.removeValue(forKey: key)
    }

    func clear() {
      lock.lock()
      defer { lock.unlock() }
      entries.removeAll()
    }
  }

  /// 清空 `pid -> logPath` 轻量缓存（测试用）
  public static func clearLogPathCache() {
    LogPathCache.shared.clear()
  }

  /// 在 `dir` 里找修改时间不早于 `startDate - 2s` 的 `cli-*.log`，
  /// 读前 40 行，匹配 `Starting language server process with pid <pid>`。找不到返回 nil。
  public static func findLog(
    pid: Int32,
    startDate: Date,
    dir: String = defaultLogDir
  ) -> String? {
    let dirURL = URL(fileURLWithPath: dir, isDirectory: true)
    let keys: Set<URLResourceKey> = [.contentModificationDateKey, .isRegularFileKey]
    guard let entries = try? FileManager.default.contentsOfDirectory(
      at: dirURL,
      includingPropertiesForKeys: Array(keys),
      options: [.skipsHiddenFiles]
    ) else {
      return nil
    }

    let minMtime = startDate.addingTimeInterval(-mtimeTolerance)
    let candidates: [(url: URL, mtime: Date)] = entries.compactMap { url in
      let name = url.lastPathComponent
      guard name.hasPrefix(filePrefix), name.hasSuffix(fileSuffix) else { return nil }
      guard let values = try? url.resourceValues(forKeys: keys),
            values.isRegularFile == true,
            let mtime = values.contentModificationDate,
            mtime >= minMtime else {
        return nil
      }
      return (url, mtime)
    }.sorted { $0.mtime > $1.mtime }

    let needle = pidMarkerPrefix + "\(pid)"
    for candidate in candidates {
      guard let head = readFirstLines(at: candidate.url.path, maxLines: pidScanLineLimit) else {
        continue
      }
      if containsExactPidMarker(needle, in: head) {
        return (dir as NSString).appendingPathComponent(candidate.url.lastPathComponent)
      }
    }
    return nil
  }

  /// 日志中是否已出现就绪标记行（忽略用户输入行里可能出现的偶发文字）
  public static func isReady(logText: String) -> Bool {
    var ready = false
    logText.enumerateLines { line, stop in
      if !line.contains(userInputMarker), line.contains(readyMarker) {
        ready = true
        stop = true
      }
    }
    return ready
  }

  /// 解析 agy 启动日志中的致命错误（如 `Account ineligible:`、`Eligibility check failed:`）：
  /// - 忽略 `HandleUserInput` 行里可能出现的引文，避免对话正文误报；
  /// - 若在该报错行之后日志中出现了正常会话标记（`Created conversation ` 或 `Streaming conversation `），
  ///   视作已在终端恢复、清除旧报错返回 nil；
  /// - 返回带中文前缀的清晰报错文案。
  public static func fatalStartupError(logText: String) -> String? {
    var lastError: String?
    logText.enumerateLines { line, _ in
      guard !line.contains(userInputMarker) else { return }
      if let range = line.range(of: accountIneligibleMarker) {
        let reason = line[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        lastError = reason.isEmpty ? "账号不可用" : "账号不可用：\(reason)"
      } else if let range = line.range(of: eligibilityFailedMarker) {
        let reason = line[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        lastError = reason.isEmpty ? "账号资格校验失败" : "账号资格校验失败：\(reason)"
      } else if extractConversationId(after: createdConversationMarker, in: line) != nil
        || extractConversationId(after: streamingConversationMarker, in: line) != nil {
        lastError = nil
      }
    }
    return lastError
  }

  /// 按进程查 agy 启动致命错误（使用轻量线程安全缓存记录 `pid -> logPath`，只读单文件，避免巡检反复扫目录）。
  public static func fatalStartupError(
    pid: Int32,
    startDate: Date?,
    dir: String = defaultLogDir
  ) -> String? {
    if let cachedPath = LogPathCache.shared.get(dir: dir, pid: pid, startDate: startDate) {
      if let content = readLog(at: cachedPath) {
        return fatalStartupError(logText: content)
      }
      LogPathCache.shared.remove(dir: dir, pid: pid)
    }

    let searchStart = startDate ?? Date(timeIntervalSince1970: 0)
    guard let logPath = findLog(pid: pid, startDate: searchStart, dir: dir) else {
      return nil
    }
    LogPathCache.shared.set(dir: dir, pid: pid, startDate: startDate, path: logPath)
    guard let content = readLog(at: logPath) else { return nil }
    return fatalStartupError(logText: content)
  }

  /// 取出日志中所有 `HandleUserInput called with text: "…"` 引号里的原文（按 Go `%q` 反转义）
  public static func receivedInputs(logText: String) -> [String] {
    var results: [String] = []
    logText.enumerateLines { line, _ in
      guard let range = line.range(of: userInputMarker) else { return }
      results.append(parseGoQuoted(from: line[range.upperBound...]))
    }
    return results
  }

  /// 判断收到的输入与投递的原文是否匹配：双方去首尾空白后比前 60 个字符（不足 60 比全文）
  public static func matches(received: String, sent: String) -> Bool {
    let lhs = received.trimmingCharacters(in: .whitespacesAndNewlines)
    let rhs = sent.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !lhs.isEmpty, !rhs.isEmpty else { return false }
    return lhs.prefix(matchPrefixLength) == rhs.prefix(matchPrefixLength)
  }

  /// 从日志文本中提取当前最新会话 ID：优先取最后一条 `Streaming conversation <id>`，
  /// 若无则取最后一条 `Created conversation <id>`（自动去掉尾部空白及括号后附加信息）。
  public static func latestConversationId(logText: String) -> String? {
    var lastStreaming: String?
    var lastCreated: String?
    logText.enumerateLines { line, _ in
      guard !line.contains(userInputMarker) else { return }
      if let id = extractConversationId(after: streamingConversationMarker, in: line) {
        lastStreaming = id
      } else if let id = extractConversationId(after: createdConversationMarker, in: line) {
        lastCreated = id
      }
    }
    return lastStreaming ?? lastCreated
  }

  /// 以宽容 UTF-8 解码读取日志文件全文（避免局部异常字节导致整份日志不可读）
  public static func readLog(at path: String) -> String? {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
    return String(decoding: data, as: UTF8.self)
  }

  /// 只读日志文件末尾最多 `maxBytes` 字节（宽容 UTF-8 解码，避免长会话日志爆内存）
  public static func readLogTail(at path: String, maxBytes: Int = 64 * 1024) -> String? {
    guard maxBytes > 0, let handle = FileHandle(forReadingAtPath: path) else { return nil }
    defer { try? handle.close() }
    guard let fileSize = try? handle.seekToEnd() else { return nil }
    if fileSize == 0 { return "" }
    let count = min(fileSize, UInt64(maxBytes))
    let offset = fileSize - count
    do {
      try handle.seek(toOffset: offset)
      guard let data = try handle.read(upToCount: Int(count)) else { return nil }
      return String(decoding: data, as: UTF8.self)
    } catch {
      return nil
    }
  }

  // MARK: - 内部实现

  private static func extractConversationId(after marker: String, in line: String) -> String? {
    guard let range = line.range(of: marker) else { return nil }
    var rest = line[range.upperBound...]
    if let paren = rest.firstIndex(of: "(") {
      rest = rest[..<paren]
    }
    let trimmed = rest.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    let token = trimmed.prefix(while: { !$0.isWhitespace })
    return token.isEmpty ? nil : String(token)
  }

  private static func readFirstLines(at path: String, maxLines: Int) -> [String]? {
    guard maxLines > 0, let handle = FileHandle(forReadingAtPath: path) else { return nil }
    defer { try? handle.close() }

    let chunkSize = 8192
    let maxBytes = 256 * 1024
    var buffer = Data()
    var newlineCount = 0

    while buffer.count < maxBytes && newlineCount < maxLines {
      guard let chunk = try? handle.read(upToCount: chunkSize), !chunk.isEmpty else {
        break
      }
      newlineCount += chunk.reduce(0) { $0 + ($1 == 0x0A ? 1 : 0) }
      buffer.append(chunk)
    }

    let text = String(decoding: buffer, as: UTF8.self)
    var lines: [String] = []
    lines.reserveCapacity(maxLines)
    text.enumerateLines { line, stop in
      lines.append(line)
      if lines.count >= maxLines {
        stop = true
      }
    }
    return lines
  }

  /// 精确匹配 `pid <N>`，避免 `pid 123` 误命中 `pid 1234`
  private static func containsExactPidMarker(_ needle: String, in lines: [String]) -> Bool {
    for line in lines {
      var searchStart = line.startIndex
      while let range = line.range(of: needle, range: searchStart..<line.endIndex) {
        let after = range.upperBound
        if after == line.endIndex || !line[after].isASCII || !line[after].isNumber {
          return true
        }
        searchStart = after
      }
    }
    return false
  }

  /// 解析 Go `%q`（双引号字符串字面量）的内容，输入从开引号后第一个字符开始，遇到未转义的 `"` 结束。
  /// 若超长行被日志截断未闭合，返回已解析出的部分；末尾只剩半个转义符时丢弃该残缺转义。
  private static func parseGoQuoted(from slice: Substring) -> String {
    let bytes = Array(slice.utf8)
    var out: [UInt8] = []
    out.reserveCapacity(bytes.count)
    var i = 0

    while i < bytes.count {
      let b = bytes[i]
      if b == 0x22 { // '"'
        break
      }
      if b != 0x5C { // '\'
        out.append(b)
        i += 1
        continue
      }

      i += 1
      guard i < bytes.count else { break }
      let esc = bytes[i]
      switch esc {
      case 0x6E: // n
        out.append(0x0A)
        i += 1
      case 0x72: // r
        out.append(0x0D)
        i += 1
      case 0x74: // t
        out.append(0x09)
        i += 1
      case 0x61: // a
        out.append(0x07)
        i += 1
      case 0x62: // b
        out.append(0x08)
        i += 1
      case 0x66: // f
        out.append(0x0C)
        i += 1
      case 0x76: // v
        out.append(0x0B)
        i += 1
      case 0x5C: // \
        out.append(0x5C)
        i += 1
      case 0x22: // "
        out.append(0x22)
        i += 1
      case 0x78: // \xHH
        guard i + 2 < bytes.count else { return String(decoding: out, as: UTF8.self) }
        guard let v = parseHex(bytes, start: i + 1, count: 2) else {
          out.append(esc)
          i += 1
          continue
        }
        out.append(UInt8(v))
        i += 3
      case 0x75: // \uHHHH
        guard i + 4 < bytes.count else { return String(decoding: out, as: UTF8.self) }
        guard let v = parseHex(bytes, start: i + 1, count: 4),
              let scalar = UnicodeScalar(v) else {
          out.append(esc)
          i += 1
          continue
        }
        out.append(contentsOf: scalar.utf8)
        i += 5
      case 0x55: // \UHHHHHHHH
        guard i + 8 < bytes.count else { return String(decoding: out, as: UTF8.self) }
        guard let v = parseHex(bytes, start: i + 1, count: 8),
              let scalar = UnicodeScalar(v) else {
          out.append(esc)
          i += 1
          continue
        }
        out.append(contentsOf: scalar.utf8)
        i += 9
      case 0x30...0x37: // \OOO（三位八进制）
        guard i + 2 < bytes.count else { return String(decoding: out, as: UTF8.self) }
        guard let d1 = octalDigit(bytes[i]),
              let d2 = octalDigit(bytes[i + 1]),
              let d3 = octalDigit(bytes[i + 2]) else {
          out.append(esc)
          i += 1
          continue
        }
        let v = (d1 << 6) | (d2 << 3) | d3
        out.append(UInt8(truncatingIfNeeded: v))
        i += 3
      default:
        out.append(esc)
        i += 1
      }
    }
    return String(decoding: out, as: UTF8.self)
  }

  private static func hexDigit(_ b: UInt8) -> UInt32? {
    switch b {
    case 0x30...0x39: return UInt32(b - 0x30)
    case 0x41...0x46: return UInt32(b - 0x41 + 10)
    case 0x61...0x66: return UInt32(b - 0x61 + 10)
    default: return nil
    }
  }

  private static func parseHex(_ bytes: [UInt8], start: Int, count: Int) -> UInt32? {
    var value: UInt32 = 0
    for idx in start..<(start + count) {
      guard let d = hexDigit(bytes[idx]) else { return nil }
      value = (value << 4) | d
    }
    return value
  }

  private static func octalDigit(_ b: UInt8) -> UInt32? {
    guard b >= 0x30 && b <= 0x37 else { return nil }
    return UInt32(b - 0x30)
  }
}
