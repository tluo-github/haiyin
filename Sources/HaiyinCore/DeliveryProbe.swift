import Foundation

/// 投递确认（T80 起完全基于 AI CLI hooks 事件流 `~/.haiyin/hooks/events-*.jsonl`，不再扫描或比对会话文件大小）：
/// - Claude / Codex：`UserPromptSubmit` 事件带 `lastPrompt`（源自 `prompt` 原文）
/// - agy：`PreInvocation` 事件带 `lastPrompt`（源自 `lastUserInput` 原文）
/// 发送前记下当前事件日志末尾偏移量，回车后增量检查发送之后新到达的 hook 事件。
public struct DeliveryProbe {
  enum Outcome {
    /// 收到对方的提示词提交 hook 事件且原文匹配指纹
    case found
    /// 收到该分屏的其他新 hook 事件（对方正忙于别的步骤），不应补按回车
    case changed
    /// 尚未收到该分屏的任何新 hook 事件
    case unchanged
  }

  private let paneId: String
  private let tool: AITool
  private let hooksDir: String
  private let startDate: Date
  private var offsets: [String: UInt64] = [:]

  public init(paneId: String, tool: AITool, hooksDir: String = HaiyinPaths.hooksDir, now: Date = Date()) {
    self.paneId = paneId
    self.tool = tool
    self.hooksDir = hooksDir
    self.startDate = now
    let todayPath = HookStore.eventsFilePath(date: now, hooksDir: hooksDir)
    offsets[todayPath] = Self.completeLineEndOffset(of: todayPath)
  }

  /// 普通 shell 或缺少分屏 ID 时无法通过 hook 核对
  public var canVerify: Bool { tool != .unknown && tool != .opencode && !paneId.isEmpty }

  /// 生成核对用的「指纹」：去掉所有空白后取前 40 个字（200 字截断内足够唯一识别）
  public static func fingerprint(of line: String) -> String {
    String(normalize(line).prefix(40))
  }

  /// 判断某条 hook 事件是否属于「对方已接收用户提示词」事件
  static func isPromptSubmitEvent(tool: AITool, event: String) -> Bool {
    switch tool {
    case .claude, .codex:
      return event == "UserPromptSubmit"
    case .agy:
      return event == "PreInvocation"
    case .opencode, .unknown:
      return false
    }
  }

  mutating func check(fingerprint: String, now: Date = Date()) -> Outcome {
    let needle = Self.normalize(fingerprint)
    guard canVerify, !needle.isEmpty else { return .unchanged }
    var changed = false

    for path in Self.eventFilesToScan(since: startDate, now: now, hooksDir: hooksDir) {
      let from = offsets[path] ?? 0
      let (lines, newOffset) = Self.readNewLines(of: path, from: from)
      offsets[path] = newOffset
      for line in lines {
        guard line.nested != true, line.paneId == paneId, line.tool == tool else { continue }
        if Self.isPromptSubmitEvent(tool: line.tool, event: line.event),
           let prompt = line.lastPrompt,
           Self.normalize(prompt).contains(needle) {
          return .found
        }
        changed = true
      }
    }
    return changed ? .changed : .unchanged
  }

  // MARK: - 通用事件增量读取辅助

  static func normalize(_ s: String) -> String {
    String(s.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) })
  }

  static func eventFilesToScan(since startDate: Date, now: Date, hooksDir: String) -> [String] {
    let startPath = HookStore.eventsFilePath(date: startDate, hooksDir: hooksDir)
    let nowPath = HookStore.eventsFilePath(date: now, hooksDir: hooksDir)
    return startPath == nowPath ? [startPath] : [startPath, nowPath]
  }

  static func completeLineEndOffset(of path: String) -> UInt64 {
    guard let handle = FileHandle(forReadingAtPath: path) else { return 0 }
    defer { try? handle.close() }
    guard var end = try? handle.seekToEnd(), end > 0 else { return 0 }
    while end > 0 {
      let start = end > 4096 ? end - 4096 : 0
      do {
        try handle.seek(toOffset: start)
        if let data = try handle.read(upToCount: Int(end - start)),
           let nl = data.lastIndex(of: UInt8(ascii: "\n")) {
          return start + UInt64(nl + 1)
        }
      } catch {
        return 0
      }
      end = start
    }
    return 0
  }

  static func readNewLines(of path: String, from offset: UInt64) -> ([HookEventLine], UInt64) {
    guard let handle = FileHandle(forReadingAtPath: path) else { return ([], offset) }
    defer { try? handle.close() }
    guard let size = try? handle.seekToEnd() else { return ([], offset) }
    let start = size < offset ? 0 : offset
    guard size > start else { return ([], start) }
    let length = Int(min(size - start, 8 * 1024 * 1024))
    do {
      try handle.seek(toOffset: start)
      guard let data = try handle.read(upToCount: length),
            let lastNewline = data.lastIndex(of: UInt8(ascii: "\n")) else {
        return ([], start)
      }
      let decoder = JSONDecoder()
      var out: [HookEventLine] = []
      for raw in data[..<lastNewline].split(separator: UInt8(ascii: "\n")) {
        if let decoded = try? decoder.decode(HookEventLine.self, from: Data(raw)) {
          out.append(decoded)
        }
      }
      return (out, start + UInt64(lastNewline + 1))
    } catch {
      return ([], start)
    }
  }
}

extension DeliveryProbe {
  /// 恢复旧会话时的投递回执：同样通过 hooks 事件流确认新启动的会话收到了这条提示词。
  public final class ResumeReceipt {
    private let file: String
    private let tool: AITool
    private let hooksDir: String
    private let startDate: Date
    private var offsets: [String: UInt64] = [:]

    public init(file: String, tool: AITool, hooksDir: String = HaiyinPaths.hooksDir, now: Date = Date()) {
      self.file = (HaiyinPaths.expand(file) as NSString).standardizingPath
      self.tool = tool
      self.hooksDir = hooksDir
      self.startDate = now
      let todayPath = HookStore.eventsFilePath(date: now, hooksDir: hooksDir)
      offsets[todayPath] = DeliveryProbe.completeLineEndOffset(of: todayPath)
    }

    public func received(_ prompt: String, now: Date = Date()) -> Bool {
      let needle = DeliveryProbe.fingerprint(of: prompt)
      guard !needle.isEmpty else { return false }

      for path in DeliveryProbe.eventFilesToScan(since: startDate, now: now, hooksDir: hooksDir) {
        let from = offsets[path] ?? 0
        let (lines, newOffset) = DeliveryProbe.readNewLines(of: path, from: from)
        offsets[path] = newOffset
        for line in lines {
          guard line.nested != true,
                line.tool == tool,
                DeliveryProbe.isPromptSubmitEvent(tool: line.tool, event: line.event),
                let lp = line.lastPrompt,
                DeliveryProbe.normalize(lp).contains(needle) else { continue }
          if let tp = line.transcriptPath, !tp.isEmpty, !matchesFile(tp) {
            continue
          }
          return true
        }
      }
      return false
    }

    /// 兼容 agy 的 transcript.jsonl 与 transcript_full.jsonl（位于同一会话日志目录）
    private func matchesFile(_ eventTranscript: String) -> Bool {
      let norm = (HaiyinPaths.expand(eventTranscript) as NSString).standardizingPath
      if norm == file { return true }
      if tool == .agy {
        let dirA = (norm as NSString).deletingLastPathComponent
        let dirB = (file as NSString).deletingLastPathComponent
        if !dirA.isEmpty && dirA == dirB { return true }
      }
      return false
    }
  }
}
