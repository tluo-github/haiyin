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

/// 只读解析三家 AI 会话文件中的步骤清单，并按文件元信息做内存缓存，不卡界面。
public enum SessionStepParser {
  /// Claude 会话步骤解析的可续算状态（按行顺序喂入，支持增量续算）
  public struct ClaudeStepState: Equatable, Sendable {
    private struct TaskItem: Equatable, Sendable {
      var id: String
      var step: AgentStep
    }

    private var tasks: [TaskItem] = []
    private var nextTaskNum: Int = 1
    public private(set) var latestPlan: AgentStepPlan?

    public init() {}

    /// 喂入单行（不含换行符）并更新步骤状态
    public mutating func feed(line: String) {
      let hasTool = line.contains("TodoWrite") || line.contains("TaskCreate") || line.contains("TaskUpdate")
      let hasClear = line.contains("/clear")
      guard hasTool || hasClear else { return }
      guard let obj = SessionStepParser.decodeJSONObject(line),
            let type = obj["type"] as? String else { return }
      if (obj["isMeta"] as? Bool) == true { return }

      // 用户输入 /clear 时清空旧会话清单
      if type == "user", let msg = obj["message"] as? [String: Any] {
        if SessionStepParser.isClaudeClearCommand(msg["content"]) {
          latestPlan = nil
          tasks.removeAll()
          nextTaskNum = 1
        }
        return
      }

      guard type == "assistant",
            let msg = obj["message"] as? [String: Any],
            let blocks = msg["content"] as? [[String: Any]] else { return }

      for block in blocks where (block["type"] as? String) == "tool_use" {
        guard let name = block["name"] as? String,
              let input = SessionStepParser.coerceObject(block["input"]) else { continue }

        switch name {
        case "TodoWrite":
          if let steps = SessionStepParser.parseStepArray(input["todos"] ?? input["steps"], titleKeys: ["content", "title", "subject", "step"]) {
            latestPlan = steps.isEmpty ? nil : AgentStepPlan(steps: steps)
          }

        case "TaskCreate":
          let title = SessionStepParser.firstNonEmptyString(in: input, keys: ["subject", "title", "content", "description"])
          guard let title else { continue }
          let explicitId = SessionStepParser.stringValue(input["id"] ?? input["taskId"])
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
            tasks.append(TaskItem(id: id, step: AgentStep(title: title, status: status)))
          }
          latestPlan = tasks.isEmpty ? nil : AgentStepPlan(steps: tasks.map(\.step))

        case "TaskUpdate":
          guard let id = SessionStepParser.stringValue(input["taskId"] ?? input["id"]) else { continue }
          let rawStatus = (input["status"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
          if rawStatus == "deleted" || rawStatus == "delete" {
            tasks.removeAll { $0.id == id }
          } else if let idx = tasks.firstIndex(where: { $0.id == id }) {
            if let st = rawStatus, !st.isEmpty {
              tasks[idx].step.status = AgentStepStatus.parse(st)
            }
            if let newTitle = SessionStepParser.firstNonEmptyString(in: input, keys: ["subject", "title", "content"]) {
              tasks[idx].step.title = newTitle
            }
          }
          latestPlan = tasks.isEmpty ? nil : AgentStepPlan(steps: tasks.map(\.step))

        default:
          break
        }
      }
    }

    /// 批量喂入多行
    public mutating func feed(lines: [String]) {
      for line in lines {
        feed(line: line)
      }
    }
  }

  private struct FileStamp: Equatable {
    var size: UInt64
    var inode: UInt64
    var device: Int32
    var mtimeSec: Int
    var mtimeNsec: Int

    init(_ st: Darwin.stat) {
      self.size = st.st_size > 0 ? UInt64(st.st_size) : 0
      self.inode = st.st_ino
      self.device = st.st_dev
      self.mtimeSec = st.st_mtimespec.tv_sec
      self.mtimeNsec = st.st_mtimespec.tv_nsec
    }
  }

  private struct ClaudeIncrementalState {
    var inode: UInt64
    var device: Int32
    var consumedOffset: UInt64
    var state: ClaudeStepState
  }

  private struct CacheEntry {
    var stamp: FileStamp
    var deepScanned: Bool
    var plan: AgentStepPlan?
    var claudeState: ClaudeIncrementalState?
  }

  private final class FileLockEntry {
    let lock = NSLock()
    var refCount = 0
  }

  private static let cacheLock = NSLock()
  nonisolated(unsafe) private static var cache: [String: CacheEntry] = [:]
  nonisolated(unsafe) private static var cacheEpoch: UInt64 = 0
  nonisolated(unsafe) private static var fileLocks: [String: FileLockEntry] = [:]
  private static let maxCacheEntries = 512
  private static let fastTailBytes = 256 * 1024        // 默认先读尾部 256KB，绝大部分场景直接命中
  private static let fallbackMaxBytes = 32 * 1024 * 1024 // 深扫上限 32MB，按 1MB 块先做字节预筛
  private static let chunkBytes = 1024 * 1024
  private static let newlineByte: UInt8 = 0x0A

  /// 仅供单测覆盖：Claude 单次深扫/增量上限（默认 32MB）
  nonisolated(unsafe) static var claudeFallbackMaxBytes: Int = fallbackMaxBytes
  /// 仅供单测注入：观察 Claude 读取文件时的每次实际读取字节数
  nonisolated(unsafe) static var claudeBytesReadObserver: ((String, Int) -> Void)?

  private static let agyMarkers = [Data("update_steps".utf8)]
  private static let codexMarkers = [Data("update_plan".utf8), Data("plan_update".utf8)]
  private static let claudeMarkers = [
    Data("TodoWrite".utf8),
    Data("TaskCreate".utf8),
    Data("TaskUpdate".utf8),
  ]
  private static let claudeScanMarkers = [
    Data("TodoWrite".utf8),
    Data("TaskCreate".utf8),
    Data("TaskUpdate".utf8),
    Data("/clear".utf8),
  ]

  /// 清空解析缓存（测试或手动刷新用）
  public static func clearCache() {
    cacheLock.lock()
    cache.removeAll()
    cacheEpoch &+= 1
    cacheLock.unlock()
  }

  /// 查询指定会话文件当前是否已有可用的增量解析状态（目前仅 Claude 支持增量）
  public static func hasIncrementalState(tool: AITool, file: String) -> Bool {
    guard tool == .claude, !file.isEmpty else { return false }
    let key = tool.rawValue + "|" + file
    cacheLock.lock()
    let has = cache[key]?.claudeState != nil
    cacheLock.unlock()
    return has
  }

  private static func fileStamp(atPath path: String) -> FileStamp? {
    var st = Darwin.stat()
    guard stat(path, &st) == 0 else { return nil }
    return FileStamp(st)
  }

  private static func fileStamp(fd: Int32) -> FileStamp? {
    var st = Darwin.stat()
    guard fstat(fd, &st) == 0 else { return nil }
    return FileStamp(st)
  }

  /// 按文件路径串行化增量读盘与状态更新；全局 cacheLock 仅短暂持有，不挡其他文件或缓存命中
  private static func withFileLock<T>(for key: String, body: () -> T) -> T {
    cacheLock.lock()
    let entry: FileLockEntry
    if let existing = fileLocks[key] {
      entry = existing
    } else {
      entry = FileLockEntry()
      fileLocks[key] = entry
    }
    entry.refCount += 1
    cacheLock.unlock()

    entry.lock.lock()
    defer {
      entry.lock.unlock()
      cacheLock.lock()
      entry.refCount -= 1
      if entry.refCount == 0, fileLocks[key] === entry {
        fileLocks.removeValue(forKey: key)
      }
      cacheLock.unlock()
    }
    return body()
  }

  /// 只读会话文件并提取最近一次步骤清单；文件未变化直接命中缓存，没有清单返回 nil。
  /// - Parameter deepScan: 为 false 时仅扫描文件尾部 256KB（适合批量加载历史离线会话）；为 true 时尾部未命中会按字节块向前回溯。Claude 首次深扫后记住字节偏移与状态，后续只增量解析新增完整行。
  public static func plan(tool: AITool, file: String, deepScan: Bool = true) -> AgentStepPlan? {
    guard tool != .unknown, !file.isEmpty else { return nil }
    let key = tool.rawValue + "|" + file
    guard let stamp = fileStamp(atPath: file), stamp.size > 0 else {
      cacheLock.lock()
      cache.removeValue(forKey: key)
      cacheLock.unlock()
      return nil
    }

    if tool == .claude {
      return planClaude(file: file, key: key, initialStamp: stamp, deepScan: deepScan)
    }

    cacheLock.lock()
    if let hit = cache[key], hit.stamp == stamp {
      if !deepScan || hit.deepScanned || hit.plan != nil {
        cacheLock.unlock()
        return hit.plan
      }
    }
    let epoch = cacheEpoch
    cacheLock.unlock()

    let computed = readPlan(tool: tool, file: file, size: stamp.size, deepScan: deepScan)
    let didDeep = deepScan || stamp.size <= UInt64(fastTailBytes)

    cacheLock.lock()
    if cacheEpoch == epoch {
      if cache[key] == nil, cache.count >= maxCacheEntries {
        cache.removeAll(keepingCapacity: true)
      }
      cache[key] = CacheEntry(stamp: stamp, deepScanned: didDeep, plan: computed, claudeState: nil)
    }
    cacheLock.unlock()

    return computed
  }

  private static func planClaude(file: String, key: String, initialStamp: FileStamp, deepScan: Bool) -> AgentStepPlan? {
    cacheLock.lock()
    if let hit = cache[key], hit.stamp == initialStamp {
      if !deepScan || hit.claudeState != nil {
        let plan = hit.plan
        cacheLock.unlock()
        return plan
      }
    }
    cacheLock.unlock()

    return withFileLock(for: key) {
      guard let stamp = fileStamp(atPath: file), stamp.size > 0 else {
        cacheLock.lock()
        cache.removeValue(forKey: key)
        cacheLock.unlock()
        return nil
      }

      cacheLock.lock()
      let epoch = cacheEpoch
      let existing = cache[key]
      if let hit = existing, hit.stamp == stamp {
        if !deepScan || hit.claudeState != nil {
          let plan = hit.plan
          cacheLock.unlock()
          return plan
        }
      }
      let existingInc = existing?.claudeState
      cacheLock.unlock()

      // 尚未建立增量状态且调用方只要尾部快扫（大文件离线加载等），沿用 256KB 快扫不建增量状态
      if existingInc == nil && !deepScan && stamp.size > UInt64(fastTailBytes) {
        let fastPlan = readClaudeFastTail(file: file, size: stamp.size)
        cacheLock.lock()
        if cacheEpoch == epoch {
          if cache[key] == nil, cache.count >= maxCacheEntries {
            cache.removeAll(keepingCapacity: true)
          }
          cache[key] = CacheEntry(stamp: stamp, deepScanned: false, plan: fastPlan, claudeState: nil)
        }
        cacheLock.unlock()
        return fastPlan
      }

      guard let result = readClaudeIncremental(file: file, existing: existingInc) else {
        cacheLock.lock()
        if cacheEpoch == epoch {
          cache.removeValue(forKey: key)
        }
        cacheLock.unlock()
        return nil
      }

      cacheLock.lock()
      if cacheEpoch == epoch {
        if cache[key] == nil, cache.count >= maxCacheEntries {
          cache.removeAll(keepingCapacity: true)
        }
        cache[key] = CacheEntry(
          stamp: result.stamp,
          deepScanned: true,
          plan: result.plan,
          claudeState: result.incremental
        )
      }
      cacheLock.unlock()
      return result.plan
    }
  }

  private struct ClaudeIncrementalResult {
    var stamp: FileStamp
    var plan: AgentStepPlan?
    var incremental: ClaudeIncrementalState
  }

  private static func readClaudeFastTail(file: String, size: UInt64) -> AgentStepPlan? {
    let tailData = readTailData(of: file, bytes: fastTailBytes)
    guard !tailData.isEmpty, containsAny(claudeMarkers, in: tailData) else { return nil }
    let lines = splitLines(tailData, dropFirst: size > UInt64(fastTailBytes))
    let hasTaskUpdateOnly = lines.contains { $0.contains("\"TaskUpdate\"") }
      && !lines.contains { $0.contains("\"TaskCreate\"") }
    if hasTaskUpdateOnly { return nil }
    return parseClaude(lines: lines)
  }

  /// 增量或首次扫描 Claude 会话文件：
  /// - 已有状态且 inode/device 匹配、文件未变短、新增不超过 32MB 时，只读 `[consumedOffset, size)`；
  /// - 否则丢弃旧状态，从 `max(0, size - 32MB)` 完整扫一次；
  /// - 若增量读盘中途遇到截断/读取失败，丢掉旧状态并完整重扫一次。
  private static func readClaudeIncremental(
    file: String,
    existing: ClaudeIncrementalState?,
    allowRetry: Bool = true
  ) -> ClaudeIncrementalResult? {
    guard let handle = FileHandle(forReadingAtPath: file) else { return nil }
    defer { try? handle.close() }
    guard let stamp = fileStamp(fd: handle.fileDescriptor), stamp.size > 0 else { return nil }

    let maxBytes = UInt64(max(1, claudeFallbackMaxBytes))
    let canResume: Bool
    if let inc = existing,
       inc.inode == stamp.inode,
       inc.device == stamp.device,
       stamp.size >= inc.consumedOffset,
       (stamp.size - inc.consumedOffset) <= maxBytes {
      canResume = true
    } else {
      canResume = false
    }

    let readStart: UInt64
    let dropFirstLine: Bool
    var state: ClaudeStepState
    if canResume, let inc = existing {
      readStart = inc.consumedOffset
      dropFirstLine = false
      state = inc.state
    } else {
      readStart = stamp.size > maxBytes ? stamp.size - maxBytes : 0
      dropFirstLine = readStart > 0
      state = ClaudeStepState()
    }

    let readEnd = stamp.size
    if readStart < readEnd {
      do {
        try handle.seek(toOffset: readStart)
      } catch {
        if canResume && allowRetry {
          return readClaudeIncremental(file: file, existing: nil, allowRetry: false)
        }
        return nil
      }
    }

    var cursor = readStart
    var consumedOffset = readStart
    var needDropFirst = dropFirstLine
    var carry = Data()

    while cursor < readEnd {
      let toRead = Int(min(UInt64(chunkBytes), readEnd - cursor))
      let chunk: Data
      do {
        chunk = try handle.read(upToCount: toRead) ?? Data()
      } catch {
        if canResume && allowRetry {
          return readClaudeIncremental(file: file, existing: nil, allowRetry: false)
        }
        return nil
      }
      if chunk.isEmpty {
        // 读盘中途文件被截断：丢掉旧状态重新完整扫一次
        if allowRetry {
          return readClaudeIncremental(file: file, existing: nil, allowRetry: false)
        }
        return nil
      }
      claudeBytesReadObserver?(file, chunk.count)
      let chunkStartOffset = cursor
      cursor += UInt64(chunk.count)

      guard let firstNL = chunk.firstIndex(of: newlineByte),
            let lastNL = chunk.lastIndex(of: newlineByte) else {
        // 整块没有换行符，全部留在半行缓冲中，不推进 consumedOffset
        if !needDropFirst {
          carry.append(chunk)
        }
        continue
      }

      // 1. 处理跨越上一块 carry 到第一个换行符的首行
      if needDropFirst {
        carry.removeAll(keepingCapacity: true)
        needDropFirst = false
      } else {
        let headSlice = chunk[chunk.startIndex..<firstNL]
        if carry.isEmpty {
          processClaudeLineSlice(headSlice, state: &state)
        } else {
          carry.append(headSlice)
          processClaudeLineSlice(carry, state: &state)
          carry.removeAll(keepingCapacity: true)
        }
      }

      // 2. 处理 firstNL 与 lastNL 之间的若干完整行（字节级预筛，无关键词直接跳过）
      if firstNL < lastNL {
        let middleStart = chunk.index(after: firstNL)
        if middleStart < lastNL {
          processClaudeMiddleLines(chunk[middleStart..<lastNL], state: &state)
        }
      }

      // 3. lastNL 之后的未换行残留留到下次（半行不消费、不切断多字节字符）
      let trailingStart = chunk.index(after: lastNL)
      if trailingStart < chunk.endIndex {
        carry = Data(chunk[trailingStart..<chunk.endIndex])
      } else {
        carry.removeAll(keepingCapacity: true)
      }

      consumedOffset = chunkStartOffset + UInt64(lastNL - chunk.startIndex + 1)
    }

    // 若末尾无换行符但恰好已是一行完整 JSON，仅用临时副本预读以与完整解析一致；
    // 持久化状态与 consumedOffset 仍严格停在最后一个换行符之后，留待下次完整消费。
    var effectivePlan = state.latestPlan
    if !carry.isEmpty, !needDropFirst, containsAny(claudeScanMarkers, in: carry) {
      var previewState = state
      previewState.feed(line: String(decoding: carry, as: UTF8.self))
      effectivePlan = previewState.latestPlan
    }

    let incremental = ClaudeIncrementalState(
      inode: stamp.inode,
      device: stamp.device,
      consumedOffset: consumedOffset,
      state: state
    )
    return ClaudeIncrementalResult(stamp: stamp, plan: effectivePlan, incremental: incremental)
  }

  private static func processClaudeLineSlice(_ slice: Data, state: inout ClaudeStepState) {
    guard !slice.isEmpty, containsAny(claudeScanMarkers, in: slice) else { return }
    state.feed(line: String(decoding: slice, as: UTF8.self))
  }

  private static func processClaudeMiddleLines(_ slice: Data, state: inout ClaudeStepState) {
    guard !slice.isEmpty, containsAny(claudeScanMarkers, in: slice) else { return }
    var lineStart = slice.startIndex
    let end = slice.endIndex
    while lineStart < end {
      let lineEnd = slice[lineStart..<end].firstIndex(of: newlineByte) ?? end
      if lineEnd > lineStart {
        processClaudeLineSlice(slice[lineStart..<lineEnd], state: &state)
      }
      if lineEnd < end {
        lineStart = slice.index(after: lineEnd)
      } else {
        break
      }
    }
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

    case .claude, .opencode, .unknown:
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
    var state = ClaudeStepState()
    state.feed(lines: lines)
    return state.latestPlan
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
