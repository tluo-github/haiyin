import Foundation

/// AI 步骤清单中单一步骤的状态
public enum AgentStepStatus: String, Codable, Hashable, Sendable {
  case done
  case inProgress = "in_progress"
  case pending
  case skipped
  case failed

  /// 兼容三家工具可能用到的不同状态英文名
  public static func parse(_ raw: String?) -> AgentStepStatus {
    guard let raw else { return .pending }
    switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
    case "done", "completed", "complete", "finished":
      return .done
    case "in_progress", "inprogress", "running", "active", "working":
      return .inProgress
    case "skipped", "skip", "cancelled", "canceled":
      return .skipped
    case "failed", "error":
      return .failed
    default:
      return .pending
    }
  }
}

/// AI 步骤清单中的单一步骤
public struct AgentStep: Codable, Hashable, Sendable {
  public var title: String
  public var status: AgentStepStatus

  public init(title: String, status: AgentStepStatus) {
    self.title = title
    self.status = status
  }
}

/// 单个会话最近一次的步骤清单（来自 agy `update_steps`、Claude Code 待办工具、Codex `update_plan`）
public struct AgentStepPlan: Codable, Hashable, Sendable {
  public var steps: [AgentStep]

  public init(steps: [AgentStep]) {
    self.steps = steps
  }

  /// 已完成步数（done 与 skipped 均计入已完成进度）
  public var completedCount: Int {
    steps.filter { $0.status == .done || $0.status == .skipped }.count
  }

  public var totalCount: Int { steps.count }

  /// 完成进度（0...1）
  public var progress: Double {
    guard totalCount > 0 else { return 0 }
    return Double(completedCount) / Double(totalCount)
  }

  /// 是否全部完成
  public var isAllCompleted: Bool {
    totalCount > 0 && completedCount == totalCount
  }

  /// 当前正在进行的步骤
  public var inProgressStep: AgentStep? {
    steps.first(where: { $0.status == .inProgress })
  }

  /// 列表行显示的当前步骤标题：优先进行中，其次全部完成显示「已完成」，再其次失败或下一条未开始
  public var activeStepTitle: String? {
    if let cur = inProgressStep { return cur.title }
    if isAllCompleted { return "已完成" }
    if let failed = steps.first(where: { $0.status == .failed }) { return failed.title }
    return steps.first(where: { $0.status == .pending })?.title
  }

  /// 会话列表行下方的简洁进度摘要，如「4/5 · 编译自测」或「5/5 · 已完成」
  public var summaryText: String {
    let ratio = "\(completedCount)/\(totalCount)"
    if let title = activeStepTitle, !title.isEmpty {
      return "\(ratio) · \(title)"
    }
    return ratio
  }
}

/// 只读解析三家 AI 会话文件中的步骤清单，并按「文件大小 + 修改时间」做内存缓存，不卡界面。
public enum SessionStepParser {
  private struct CacheEntry {
    var size: UInt64
    var mod: Date?
    var deepScanned: Bool
    var plan: AgentStepPlan?
  }

  private static let cacheLock = NSLock()
  nonisolated(unsafe) private static var cache: [String: CacheEntry] = [:]
  private static let maxCacheEntries = 512
  private static let fastTailBytes = 256 * 1024        // 默认先读尾部 256KB，绝大部分场景直接命中
  private static let fallbackMaxBytes = 32 * 1024 * 1024 // 深扫上限 32MB，按 1MB 块先做字节预筛
  private static let chunkBytes = 1024 * 1024

  private static let agyMarkers = [Data("update_steps".utf8)]
  private static let codexMarkers = [Data("update_plan".utf8), Data("plan_update".utf8)]
  private static let claudeMarkers = [
    Data("TodoWrite".utf8),
    Data("TaskCreate".utf8),
    Data("TaskUpdate".utf8),
  ]

  /// 清空解析缓存（测试或手动刷新用）
  public static func clearCache() {
    cacheLock.lock()
    cache.removeAll()
    cacheLock.unlock()
  }

  /// 只读会话文件并提取最近一次步骤清单；文件未变化直接命中缓存，没有清单返回 nil。
  /// - Parameter deepScan: 为 false 时仅扫描文件尾部 256KB（适合批量加载历史离线会话）；为 true 时尾部未命中会按字节块向前回溯。
  public static func plan(tool: AITool, file: String, deepScan: Bool = true) -> AgentStepPlan? {
    guard tool != .unknown, !file.isEmpty else { return nil }
    guard let attrs = try? FileManager.default.attributesOfItem(atPath: file) else { return nil }
    let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
    let mod = attrs[.modificationDate] as? Date
    guard size > 0 else { return nil }

    let key = tool.rawValue + "|" + file
    cacheLock.lock()
    if let hit = cache[key], hit.size == size, hit.mod == mod {
      if !deepScan || hit.deepScanned || hit.plan != nil {
        cacheLock.unlock()
        return hit.plan
      }
    }
    cacheLock.unlock()

    let computed = readPlan(tool: tool, file: file, size: size, deepScan: deepScan)
    let didDeep = deepScan || size <= UInt64(fastTailBytes)

    cacheLock.lock()
    if cache.count >= maxCacheEntries {
      cache.removeAll(keepingCapacity: true)
    }
    cache[key] = CacheEntry(size: size, mod: mod, deepScanned: didDeep, plan: computed)
    cacheLock.unlock()

    return computed
  }

  private static func readPlan(tool: AITool, file: String, size: UInt64, deepScan: Bool) -> AgentStepPlan? {
    let tailData = readTailData(of: file, bytes: fastTailBytes)
    guard !tailData.isEmpty else { return nil }

    switch tool {
    case .agy:
      if containsAny(agyMarkers, in: tailData),
         let p = parseAgy(lines: splitLines(tailData, dropFirst: size > UInt64(fastTailBytes))) {
        return p
      }
      guard deepScan, size > UInt64(fastTailBytes) else { return nil }
      return scanBackwards(file: file, size: size, markers: agyMarkers) { parseAgy(lines: $0) }

    case .codex:
      if containsAny(codexMarkers, in: tailData),
         let p = parseCodex(lines: splitLines(tailData, dropFirst: size > UInt64(fastTailBytes))) {
        return p
      }
      guard deepScan, size > UInt64(fastTailBytes) else { return nil }
      return scanBackwards(file: file, size: size, markers: codexMarkers) { parseCodex(lines: $0) }

    case .claude:
      let tailHasMarker = containsAny(claudeMarkers, in: tailData)
      if size <= UInt64(fastTailBytes) {
        guard tailHasMarker else { return nil }
        return parseClaude(lines: splitLines(tailData, dropFirst: false))
      }
      if tailHasMarker {
        let lines = splitLines(tailData, dropFirst: true)
        let hasTaskUpdateOnly = lines.contains { $0.contains("\"TaskUpdate\"") }
          && !lines.contains { $0.contains("\"TaskCreate\"") }
        if !hasTaskUpdateOnly, let p = parseClaude(lines: lines) {
          return p
        }
      }
      guard deepScan else { return nil }
      // 大文件深扫：先用字节快检确认文件中存在待办关键词，绝大多数无待办会话直接跳过解码
      guard fileContainsAnyMarker(file: file, size: size, markers: claudeMarkers) else { return nil }
      let full = HaiyinPaths.tailLines(of: file, bytes: min(Int(size), fallbackMaxBytes))
      return parseClaude(lines: full)

    case .opencode, .unknown:
      return nil
    }
  }

  private static func readTailData(of path: String, bytes: Int) -> Data {
    guard let handle = FileHandle(forReadingAtPath: path) else { return Data() }
    defer { try? handle.close() }
    let size = (try? handle.seekToEnd()) ?? 0
    let start = size > UInt64(bytes) ? size - UInt64(bytes) : 0
    try? handle.seek(toOffset: start)
    return (try? handle.readToEnd()) ?? Data()
  }

  private static func splitLines(_ data: Data, dropFirst: Bool) -> [String] {
    var lines = String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
    if dropFirst && !lines.isEmpty { lines.removeFirst() }
    return lines
  }

  private static func containsAny(_ markers: [Data], in data: Data) -> Bool {
    for marker in markers {
      if data.range(of: marker) != nil { return true }
    }
    return false
  }

  /// 从文件末尾往前按 1MB 分块扫描，只有块里出现关键词字节才解码 JSON，避免无清单大文件卡顿
  private static func scanBackwards(
    file: String,
    size: UInt64,
    markers: [Data],
    parse: ([String]) -> AgentStepPlan?
  ) -> AgentStepPlan? {
    guard let handle = FileHandle(forReadingAtPath: file) else { return nil }
    defer { try? handle.close() }

    let floorOffset: UInt64 = size > UInt64(fallbackMaxBytes) ? size - UInt64(fallbackMaxBytes) : 0
    var cursor = size > UInt64(fastTailBytes) ? size - UInt64(fastTailBytes) : 0
    let overlap: UInt64 = 64 * 1024 // 与后一块重叠 64KB，避免单条工具调用跨块被截断

    while cursor > floorOffset {
      let readStart = cursor > UInt64(chunkBytes) ? max(floorOffset, cursor - UInt64(chunkBytes)) : floorOffset
      let readEnd = min(size, cursor + overlap)
      try? handle.seek(toOffset: readStart)
      let length = Int(readEnd - readStart)
      let chunk = handle.readData(ofLength: length)
      if containsAny(markers, in: chunk) {
        let lines = splitLines(chunk, dropFirst: readStart > 0)
        if let plan = parse(lines) { return plan }
      }
      cursor = readStart
    }
    return nil
  }

  private static func fileContainsAnyMarker(file: String, size: UInt64, markers: [Data]) -> Bool {
    guard let handle = FileHandle(forReadingAtPath: file) else { return false }
    defer { try? handle.close() }
    let start: UInt64 = size > UInt64(fallbackMaxBytes) ? size - UInt64(fallbackMaxBytes) : 0
    var cursor = start
    while cursor < size {
      try? handle.seek(toOffset: cursor)
      let chunk = handle.readData(ofLength: chunkBytes)
      if chunk.isEmpty { break }
      if containsAny(markers, in: chunk) { return true }
      cursor += UInt64(chunk.count)
    }
    return false
  }

  // MARK: - 1. agy（transcript.jsonl 的 tool_calls -> update_steps）

  /// 从 agy 的 transcript.jsonl 行数组提取最近一次 `update_steps`
  public static func parseAgy(lines: [String]) -> AgentStepPlan? {
    for line in lines.reversed() {
      guard line.contains("update_steps") else { continue }
      guard let obj = decodeJSONObject(line),
            let calls = obj["tool_calls"] as? [[String: Any]] else { continue }
      for call in calls.reversed() {
        guard (call["name"] as? String) == "update_steps" else { continue }
        let rawArgs = call["args"] ?? call["arguments"] ?? call["input"]
        guard let args = coerceObject(rawArgs) else { continue }
        if let steps = parseStepArray(args["steps"], titleKeys: ["title", "content", "step", "subject"]),
           !steps.isEmpty {
          return AgentStepPlan(steps: steps)
        }
      }
    }
    return nil
  }

  // MARK: - 2. Codex（rollout-*.jsonl 的 update_plan / plan_update）

  /// 从 Codex 的 rollout-*.jsonl 行数组提取最近一次 `update_plan` 或 `plan_update`
  public static func parseCodex(lines: [String]) -> AgentStepPlan? {
    for line in lines.reversed() {
      guard line.contains("update_plan") || line.contains("plan_update") else { continue }
      guard let obj = decodeJSONObject(line),
            let type = obj["type"] as? String,
            let payload = obj["payload"] as? [String: Any] else { continue }

      if type == "response_item",
         let ptype = payload["type"] as? String,
         (ptype == "function_call" || ptype == "custom_tool_call"),
         (payload["name"] as? String) == "update_plan" {
        let rawArgs = payload["arguments"] ?? payload["input"]
        if let args = coerceObject(rawArgs),
           let steps = parseStepArray(args["plan"] ?? args["steps"], titleKeys: ["step", "title", "content"]),
           !steps.isEmpty {
          return AgentStepPlan(steps: steps)
        }
      } else if type == "event_msg",
                (payload["type"] as? String) == "plan_update" {
        if let steps = parseStepArray(payload["plan"] ?? payload["steps"], titleKeys: ["step", "title", "content"]),
           !steps.isEmpty {
          return AgentStepPlan(steps: steps)
        }
      }
    }
    return nil
  }

  // MARK: - 3. Claude Code（TodoWrite 以及 TaskCreate / TaskUpdate）

  /// 从 Claude Code 会话 jsonl 行数组提取最新待办步骤清单
  public static func parseClaude(lines: [String]) -> AgentStepPlan? {
    var latestPlan: AgentStepPlan?
    var tasks: [(id: String, step: AgentStep)] = []
    var nextTaskNum = 1

    for line in lines {
      let hasTool = line.contains("TodoWrite") || line.contains("TaskCreate") || line.contains("TaskUpdate")
      let hasClear = line.contains("/clear")
      guard hasTool || hasClear else { continue }
      guard let obj = decodeJSONObject(line),
            let type = obj["type"] as? String else { continue }
      if (obj["isMeta"] as? Bool) == true { continue }

      // 用户输入 /clear 时清空旧会话清单
      if type == "user", let msg = obj["message"] as? [String: Any] {
        if isClaudeClearCommand(msg["content"]) {
          latestPlan = nil
          tasks.removeAll()
          nextTaskNum = 1
        }
        continue
      }

      guard type == "assistant",
            let msg = obj["message"] as? [String: Any],
            let blocks = msg["content"] as? [[String: Any]] else { continue }

      for block in blocks where (block["type"] as? String) == "tool_use" {
        guard let name = block["name"] as? String,
              let input = coerceObject(block["input"]) else { continue }

        switch name {
        case "TodoWrite":
          if let steps = parseStepArray(input["todos"] ?? input["steps"], titleKeys: ["content", "title", "subject", "step"]) {
            latestPlan = steps.isEmpty ? nil : AgentStepPlan(steps: steps)
          }

        case "TaskCreate":
          let title = firstNonEmptyString(in: input, keys: ["subject", "title", "content", "description"])
          guard let title else { continue }
          let explicitId = stringValue(input["id"] ?? input["taskId"])
          let id = explicitId ?? String(nextTaskNum)
          if let n = Int(id), n >= nextTaskNum {
            nextTaskNum = n + 1
          } else {
            nextTaskNum += 1
          }
          let status = AgentStepStatus.parse(input["status"] as? String)
          if let idx = tasks.firstIndex(where: { $0.id == id }) {
            tasks[idx].step = AgentStep(title: title, status: status)
          } else {
            tasks.append((id: id, step: AgentStep(title: title, status: status)))
          }
          latestPlan = tasks.isEmpty ? nil : AgentStepPlan(steps: tasks.map(\.step))

        case "TaskUpdate":
          guard let id = stringValue(input["taskId"] ?? input["id"]) else { continue }
          let rawStatus = (input["status"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
          if rawStatus == "deleted" || rawStatus == "delete" {
            tasks.removeAll { $0.id == id }
          } else if let idx = tasks.firstIndex(where: { $0.id == id }) {
            if let st = rawStatus, !st.isEmpty {
              tasks[idx].step.status = AgentStepStatus.parse(st)
            }
            if let newTitle = firstNonEmptyString(in: input, keys: ["subject", "title", "content"]) {
              tasks[idx].step.title = newTitle
            }
          }
          latestPlan = tasks.isEmpty ? nil : AgentStepPlan(steps: tasks.map(\.step))

        default:
          break
        }
      }
    }

    return latestPlan
  }

  // MARK: - JSON 解析小工具

  private static func decodeJSONObject(_ line: String) -> [String: Any]? {
    guard let data = line.data(using: .utf8) else { return nil }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
  }

  private static func coerceObject(_ raw: Any?) -> [String: Any]? {
    if let dict = raw as? [String: Any] { return dict }
    if let str = raw as? String, let data = str.data(using: .utf8) {
      return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
    return nil
  }

  private static func parseStepArray(_ raw: Any?, titleKeys: [String]) -> [AgentStep]? {
    let arr: [[String: Any]]?
    if let direct = raw as? [[String: Any]] {
      arr = direct
    } else if let str = raw as? String, let data = str.data(using: .utf8) {
      arr = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]]
    } else {
      arr = nil
    }
    guard let items = arr else { return nil }

    var steps: [AgentStep] = []
    steps.reserveCapacity(items.count)
    for item in items {
      guard let title = firstNonEmptyString(in: item, keys: titleKeys) else { continue }
      let status = AgentStepStatus.parse(item["status"] as? String)
      steps.append(AgentStep(title: title, status: status))
    }
    return steps
  }

  private static func firstNonEmptyString(in dict: [String: Any], keys: [String]) -> String? {
    for key in keys {
      if let s = dict[key] as? String {
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
      }
    }
    return nil
  }

  private static func stringValue(_ raw: Any?) -> String? {
    if let s = raw as? String {
      let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
      return trimmed.isEmpty ? nil : trimmed
    }
    if let n = raw as? Int { return String(n) }
    if let n = raw as? NSNumber { return n.stringValue }
    return nil
  }

  private static func isClaudeClearCommand(_ content: Any?) -> Bool {
    if let str = content as? String {
      let clean = str.trimmingCharacters(in: .whitespacesAndNewlines)
      return clean == "/clear" || clean.hasPrefix("/clear ")
    }
    if let blocks = content as? [[String: Any]] {
      let texts = blocks.compactMap { b -> String? in
        guard (b["type"] as? String) == "text", let t = b["text"] as? String else { return nil }
        let clean = t.trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.isEmpty ? nil : clean
      }
      if !texts.isEmpty {
        let joined = texts.joined(separator: "\n")
        return joined == "/clear" || joined.hasPrefix("/clear ")
      }
    }
    return false
  }
}
