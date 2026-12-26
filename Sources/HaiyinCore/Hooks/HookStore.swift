import Darwin
import Foundation

/// 统一 AI CLI hooks 本地存储与缓存读取：
/// - 写入：`~/.haiyin/hooks/state/<工具>-<会话ID>.json`（原子替换）与 `~/.haiyin/hooks/events-<年月日>.jsonl`（追加）
/// - 读取：按文件修改时间（mtime）缓存，避免 App 轮询卡顿
public final class HookStore: @unchecked Sendable {
  public static let shared = HookStore()
  /// 启动阶段未接入 hooks 前通过日志拦截到的致命错误事件名
  public static let startupErrorEvent = "StartupError"

  private let lock = NSLock()
  private var cache: [String: (mtime: Date, record: HookStateRecord)] = [:]

  public init() {}

  /// 构造单会话最新快照文件路径
  public static func stateFilePath(
    tool: AITool,
    sessionId: String,
    hooksDir: String = HaiyinPaths.hooksDir
  ) -> String {
    let safeId = HaiyinPaths.sanitizeFileName(sessionId)
    return hooksDir + "/state/\(tool.rawValue)-\(safeId).json"
  }

  /// 构造分屏主会话绑定文件路径（`<hooksDir>/panes/<paneId>.json`）
  public static func paneBindingFilePath(
    paneId: String,
    hooksDir: String = HaiyinPaths.hooksDir
  ) -> String {
    let safeId = HaiyinPaths.sanitizeFileName(paneId)
    return hooksDir + "/panes/\(safeId).json"
  }

  /// 构造当日事件日志文件路径（`events-YYYYMMDD.jsonl`）
  public static func eventsFilePath(
    date: Date = Date(),
    hooksDir: String = HaiyinPaths.hooksDir
  ) -> String {
    let fmt = DateFormatter()
    fmt.locale = Locale(identifier: "en_US_POSIX")
    fmt.timeZone = TimeZone.current
    fmt.dateFormat = "yyyyMMdd"
    return hooksDir + "/events-\(fmt.string(from: date)).jsonl"
  }

  /// 供 `haiyin hook <工具>` 调用：静默解析并落盘，任何异常一律吞掉，不向 stdout/stderr 输出任何字符。
  @discardableResult
  public static func ingest(
    tool: AITool,
    stdinData: Data,
    env: [String: String] = ProcessInfo.processInfo.environment,
    now: Date = Date(),
    hooksDir: String = HaiyinPaths.hooksDir
  ) -> HookStateRecord? {
    guard let parsed = HookParser.parse(tool: tool, data: stdinData, env: env, now: now) else {
      return nil
    }
    let statePath = stateFilePath(tool: tool, sessionId: parsed.sessionId, hooksDir: hooksDir)
    let previous: HookStateRecord? = {
      guard let data = FileManager.default.contents(atPath: statePath) else { return nil }
      return try? JSONDecoder().decode(HookStateRecord.self, from: data)
    }()
    var record = parsed.merging(previous: previous)

    if let paneId = record.paneId, !paneId.isEmpty {
      let accepted = updatePaneBinding(for: record, paneId: paneId, hooksDir: hooksDir)
      record.nested = accepted ? nil : true
    }

    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    if let encoded = try? encoder.encode(record) {
      try? HaiyinPaths.atomicWrite(encoded, to: statePath)
    }

    let eventLine = HookEventLine(from: record)
    if let lineData = try? encoder.encode(eventLine),
       let lineText = String(data: lineData, encoding: .utf8) {
      try? HaiyinPaths.appendLine(lineText, to: eventsFilePath(date: now, hooksDir: hooksDir))
    }

    return record
  }

  /// 记录启动阶段尚未接入 hooks 时即发生的致命错误（如 agy 资格校验失败 `Account ineligible`）：
  /// 写入一条与该分屏绑定的 `.error` 快照并同步更新事件日志，使 `who`/App 立即显示错误态并可联动 MQ 告警。
  @discardableResult
  public static func recordStartupError(
    tool: AITool,
    paneId: String,
    cwd: String? = nil,
    errorDetail: String,
    hooksDir: String = HaiyinPaths.hooksDir,
    now: Date = Date()
  ) -> HookStateRecord? {
    let trimmedPane = paneId.trimmingCharacters(in: .whitespacesAndNewlines)
    let trimmedError = errorDetail.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedPane.isEmpty, !trimmedError.isEmpty else { return nil }

    let sessionId = "startup-\(HaiyinPaths.sanitizeFileName(trimmedPane))"
    let epoch = now.timeIntervalSince1970
    let cleanCwd = cwd?.trimmingCharacters(in: .whitespacesAndNewlines)
    var record = HookStateRecord(
      tool: tool,
      sessionId: sessionId,
      transcriptPath: nil,
      cwd: (cleanCwd?.isEmpty == false) ? cleanCwd : nil,
      paneId: trimmedPane,
      event: startupErrorEvent,
      state: .error,
      detail: trimmedError,
      waitingDetail: nil,
      errorDetail: trimmedError,
      lastReply: nil,
      lastPrompt: nil,
      sessionSource: nil,
      startedAtEpoch: epoch,
      nested: nil,
      updatedAt: HaiyinTime.iso(now),
      updatedAtEpoch: epoch
    )

    let accepted = updatePaneBinding(for: record, paneId: trimmedPane, hooksDir: hooksDir)
    record.nested = accepted ? nil : true

    let statePath = stateFilePath(tool: tool, sessionId: sessionId, hooksDir: hooksDir)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    if let encoded = try? encoder.encode(record) {
      try? HaiyinPaths.atomicWrite(encoded, to: statePath)
      HookStore.shared.invalidateCache(forPath: statePath)
    }

    let eventLine = HookEventLine(from: record)
    if let lineData = try? encoder.encode(eventLine),
       let lineText = String(data: lineData, encoding: .utf8) {
      try? HaiyinPaths.appendLine(lineText, to: eventsFilePath(date: now, hooksDir: hooksDir))
    }

    return record
  }

  /// 仅在用户显式按 Esc / 点「打断」并由只读中断探查确认中断或未输出撤回时调用：
  /// 仅当该会话/分屏在磁盘上的最新 hook 状态仍停留在 `.working`，且未被比基准时刻更新的新一轮 hook 覆盖时，
  /// 原子写入一条 `event: "UserInterruptReset"`、`state: .idle` 的快照并同步更新分屏绑定与当日事件日志。
  @discardableResult
  public static func recordUserInterruptReset(
    tool: AITool,
    paneId: String,
    sessionId: String? = nil,
    cwd: String? = nil,
    transcriptPath: String? = nil,
    notAfterEpoch: Double? = nil,
    hooksDir: String = HaiyinPaths.hooksDir,
    now: Date = Date()
  ) -> HookStateRecord? {
    let trimmedPane = paneId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedPane.isEmpty else { return nil }

    let panesDir = hooksDir + "/panes"
    try? FileManager.default.createDirectory(atPath: panesDir, withIntermediateDirectories: true)
    let lockPath = panesDir + "/.lock"
    let fd = open(lockPath, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
    if fd >= 0 {
      flock(fd, LOCK_EX)
    }
    defer {
      if fd >= 0 {
        flock(fd, LOCK_UN)
        close(fd)
      }
    }

    // 直接从磁盘读取最新状态快照，不依赖内存缓存，避免并发竞态
    let states = HookStore().loadStates(hooksDir: hooksDir)
    let trimmedSessionId = sessionId?.trimmingCharacters(in: .whitespacesAndNewlines)
    let boundId = (trimmedSessionId?.isEmpty == false) ? trimmedSessionId : nil
    let matched: HookStateRecord? = {
      if let hit = matchRecord(
        paneId: trimmedPane,
        tool: tool,
        processStartDate: nil,
        boundSessionId: boundId,
        in: states
      ) {
        return hit
      }
      if let sid = boundId {
        let statePath = stateFilePath(tool: tool, sessionId: sid, hooksDir: hooksDir)
        if let data = FileManager.default.contents(atPath: statePath),
           let decoded = try? JSONDecoder().decode(HookStateRecord.self, from: data),
           decoded.nested != true,
           decoded.paneId == nil || decoded.paneId == trimmedPane {
          return decoded
        }
      }
      return nil
    }()

    guard let latest = matched else { return nil }
    // 只有当前仍卡在 working 才允许复位，绝不覆盖 done / idle / waiting / error / off
    guard latest.state == .working else { return nil }
    // 若已有比基准时刻更新的合法 hook 事件（例如新一轮 UserPromptSubmit / PreToolUse），绝不覆盖
    if let maxEpoch = notAfterEpoch, latest.updatedAtEpoch > maxEpoch {
      return nil
    }
    let nowEpoch = now.timeIntervalSince1970
    if notAfterEpoch == nil, latest.updatedAtEpoch > nowEpoch {
      return nil
    }

    let resolvedEpoch = max(nowEpoch, latest.updatedAtEpoch + 0.001)
    let resolvedDate = Date(timeIntervalSince1970: resolvedEpoch)
    let cleanCwd = cwd?.trimmingCharacters(in: .whitespacesAndNewlines)
    let cleanTranscript = transcriptPath?.trimmingCharacters(in: .whitespacesAndNewlines)

    let rawReset = HookStateRecord(
      tool: latest.tool,
      sessionId: latest.sessionId,
      transcriptPath: (cleanTranscript?.isEmpty == false) ? cleanTranscript : latest.transcriptPath,
      cwd: (cleanCwd?.isEmpty == false) ? cleanCwd : latest.cwd,
      paneId: latest.paneId ?? trimmedPane,
      event: "UserInterruptReset",
      state: .idle,
      detail: "已打断",
      updatedAt: HaiyinTime.iso(resolvedDate),
      updatedAtEpoch: resolvedEpoch
    )
    var record = rawReset.merging(previous: latest)
    // 保留非 nested 标记，同步更新分屏主会话绑定状态为 idle
    record.nested = nil
    updatePaneBindingLocked(for: record, paneId: trimmedPane, hooksDir: hooksDir)

    let statePath = stateFilePath(tool: record.tool, sessionId: record.sessionId, hooksDir: hooksDir)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    if let encoded = try? encoder.encode(record) {
      try? HaiyinPaths.atomicWrite(encoded, to: statePath)
      HookStore.shared.invalidateCache(forPath: statePath)
    }

    let eventLine = HookEventLine(from: record)
    if let lineData = try? encoder.encode(eventLine),
       let lineText = String(data: lineData, encoding: .utf8) {
      try? HaiyinPaths.appendLine(lineText, to: eventsFilePath(date: resolvedDate, hooksDir: hooksDir))
    }

    return record
  }

  /// 在文件锁保护下判断并更新分屏当前绑定的主会话；任何 I/O 异常静默降级为放行，绝不阻塞或抛错。
  private static func updatePaneBinding(
    for record: HookStateRecord,
    paneId: String,
    hooksDir: String
  ) -> Bool {
    let panesDir = hooksDir + "/panes"
    try? FileManager.default.createDirectory(atPath: panesDir, withIntermediateDirectories: true)
    let lockPath = panesDir + "/.lock"
    let fd = open(lockPath, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
    if fd >= 0 {
      flock(fd, LOCK_EX)
    }
    defer {
      if fd >= 0 {
        flock(fd, LOCK_UN)
        close(fd)
      }
    }
    return updatePaneBindingLocked(for: record, paneId: paneId, hooksDir: hooksDir)
  }

  @discardableResult
  private static func updatePaneBindingLocked(
    for record: HookStateRecord,
    paneId: String,
    hooksDir: String
  ) -> Bool {
    let bindingPath = paneBindingFilePath(paneId: paneId, hooksDir: hooksDir)
    let existing: HookPaneSessionPolicy.PaneBinding? = {
      guard let data = FileManager.default.contents(atPath: bindingPath) else { return nil }
      return try? JSONDecoder().decode(HookPaneSessionPolicy.PaneBinding.self, from: data)
    }()

    let decision = HookPaneSessionPolicy.evaluate(
      binding: existing,
      tool: record.tool,
      sessionId: record.sessionId,
      event: record.event,
      state: record.state,
      sessionSource: record.sessionSource,
      updatedAtEpoch: record.updatedAtEpoch
    )

    if let updated = decision.updatedBinding {
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
      if let data = try? encoder.encode(updated) {
        try? HaiyinPaths.atomicWrite(data, to: bindingPath)
      }
    }
    return decision.accepted
  }

  /// 读取全部会话的 hook 最新快照（按文件修改时间缓存）
  public func loadStates(hooksDir: String = HaiyinPaths.hooksDir) -> [HookStateRecord] {
    let stateDir = hooksDir + "/state"
    let fm = FileManager.default
    guard let names = try? fm.contentsOfDirectory(atPath: stateDir) else {
      lock.lock()
      cache = cache.filter { !$0.key.hasPrefix(stateDir + "/") }
      lock.unlock()
      return []
    }

    let decoder = JSONDecoder()
    var livePaths = Set<String>()
    var results: [HookStateRecord] = []

    for name in names where name.hasSuffix(".json") && !name.hasPrefix(".") {
      let full = stateDir + "/" + name
      livePaths.insert(full)
      guard let mtime = HaiyinPaths.modifiedDate(of: full) else { continue }

      lock.lock()
      let cached = cache[full]
      lock.unlock()

      if let cached, cached.mtime == mtime {
        results.append(cached.record)
        continue
      }

      guard let data = fm.contents(atPath: full),
            let decoded = try? decoder.decode(HookStateRecord.self, from: data) else {
        continue
      }
      lock.lock()
      cache[full] = (mtime, decoded)
      lock.unlock()
      results.append(decoded)
    }

    lock.lock()
    for key in Array(cache.keys) where key.hasPrefix(stateDir + "/") && !livePaths.contains(key) {
      cache.removeValue(forKey: key)
    }
    lock.unlock()

    return results
  }

  /// 清空内存缓存（测试用）
  public func clearCache() {
    lock.lock()
    cache.removeAll()
    lock.unlock()
  }

  /// 使单条快照路径的内存缓存失效，避免同一秒内连续覆写导致 mtime 缓存滞后
  func invalidateCache(forPath path: String) {
    lock.lock()
    cache.removeValue(forKey: path)
    lock.unlock()
  }

  /// 按分屏 UUID 精确匹配有效的最新 hook 记录：
  /// - 仅匹配相同分屏 UUID、工具一致、且非内层套开（`nested != true`）的记录
  /// - 若 hook 记录时间早于进程启动时间（留 2 秒容差，避免同秒微秒取整误判），视为过时，返回 nil
  /// - 若已绑定外层会话（`boundSessionId`）仍在 `.working`，同分屏未显式换绑的其他 sessionId 视为干扰，不覆盖外层
  /// - 同一分屏合法换会话（如 `/clear`、`/new`、`/resume`）时取最新一条
  public static func matchRecord(
    paneId: String,
    tool: AITool,
    processStartDate: Date?,
    boundSessionId: String? = nil,
    in records: [HookStateRecord]
  ) -> HookStateRecord? {
    guard !paneId.isEmpty else { return nil }
    var candidates: [HookStateRecord] = []
    for rec in records {
      guard rec.paneId == paneId else { continue }
      guard rec.nested != true else { continue }
      if tool != .unknown && rec.tool != tool { continue }
      if let start = processStartDate, rec.updatedDate < start.addingTimeInterval(-2) { continue }
      candidates.append(rec)
    }
    guard !candidates.isEmpty else { return nil }

    if let boundId = boundSessionId, !boundId.isEmpty,
       let bound = candidates.first(where: { $0.sessionId == boundId }),
       bound.state == .working {
      let explicitNewer = candidates.filter { rec in
        rec.sessionId != boundId
          && rec.updatedAtEpoch > bound.updatedAtEpoch
          && HookPaneSessionPolicy.isExplicitRebind(event: "SessionStart", sessionSource: rec.sessionSource)
      }.max(by: { $0.updatedAtEpoch < $1.updatedAtEpoch })
      return explicitNewer ?? bound
    }

    // 兜底（未标 nested 的旧快照或直接构造的记录）：若某会话正在 working 且更早启动，
    // 另一条在它之后才启动且不是 clear/resume/compact 的同分屏会话不应抢占外层状态
    let sorted = candidates.sorted { $0.updatedAtEpoch > $1.updatedAtEpoch }
    if let working = sorted.first(where: { $0.state == .working }),
       let latest = sorted.first,
       latest.sessionId != working.sessionId {
      let workingStart = working.startedAtEpoch ?? working.updatedAtEpoch
      let latestStart = latest.startedAtEpoch ?? latest.updatedAtEpoch
      let isExplicit = HookPaneSessionPolicy.isExplicitRebind(event: "SessionStart", sessionSource: latest.sessionSource)
      if latestStart > workingStart && !isExplicit {
        return working
      }
    }

    return sorted.first
  }

  /// 分屏未扫到进程（`pid == nil`）时，检查该分屏近期是否刚通过 hook 上报了 `.error`：
  /// 仅当最新有效记录本身就是 `.error` 且在 `maxAge` 内（默认 5 分钟）才返回，避免把刚报出的额度用尽等错误盖成 `.off`。
  public static func recentErrorRecord(
    paneId: String,
    tool: AITool,
    boundSessionId: String? = nil,
    in records: [HookStateRecord],
    now: Date = Date(),
    maxAge: TimeInterval = 300
  ) -> HookStateRecord? {
    guard let latest = matchRecord(
      paneId: paneId,
      tool: tool,
      processStartDate: nil,
      boundSessionId: boundSessionId,
      in: records
    ) else { return nil }
    guard latest.state == .error else { return nil }
    guard abs(now.timeIntervalSince(latest.updatedDate)) <= maxAge else { return nil }
    return latest
  }
}
