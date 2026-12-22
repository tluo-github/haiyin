import Foundation

/// 单次或单个会话在时间窗口内消耗的 token 汇总（只读本地会话文件，绝不联网，绝不估算）。
/// 与「知量」（Zhiliang）保持完全一致的统计口径：
/// `totalTokens = inputTokens + outputTokens + cacheReadTokens + cacheWriteTokens`（含缓存读写，Claude 自动合并 subagents）。
public struct SessionTokenUsage: Equatable, Hashable, Sendable {
  /// 新输入 token（不含缓存读写：Claude = input_tokens；Codex = max(0, input - cached)；agy = input_tokens）
  public var inputTokens: Int
  /// 输出 token（Claude / Codex / agy 均为 output_tokens，已包含各自思考/推理输出）
  public var outputTokens: Int
  /// 缓存读取 token（Claude = cache_read_input_tokens；Codex = cached_input_tokens；agy = cache_read_tokens）
  public var cacheReadTokens: Int
  /// 缓存写入 token（Claude = cache_creation_input_tokens；Codex = cache_write_input_tokens；agy = 0）
  public var cacheWriteTokens: Int
  /// Claude 5 分钟缓存写入拆分（`usage.cache_creation.ephemeral_5m_input_tokens`）
  public var cacheWrite5mTokens: Int
  /// Claude 1 小时缓存写入拆分（`usage.cache_creation.ephemeral_1h_input_tokens`）
  public var cacheWrite1hTokens: Int
  /// 推理 token（Codex `reasoning_output_tokens`；OpenCode `tokensReasoning`；Claude / agy 为 0）
  public var reasoningTokens: Int
  /// 统计到的响应轮次数
  public var turns: Int
  /// 最后出现的模型名（可选）
  public var model: String?

  public init(
    inputTokens: Int = 0,
    outputTokens: Int = 0,
    cacheReadTokens: Int = 0,
    cacheWriteTokens: Int = 0,
    cacheWrite5mTokens: Int = 0,
    cacheWrite1hTokens: Int = 0,
    reasoningTokens: Int = 0,
    turns: Int = 0,
    model: String? = nil
  ) {
    self.inputTokens = max(0, inputTokens)
    self.outputTokens = max(0, outputTokens)
    self.cacheReadTokens = max(0, cacheReadTokens)
    self.cacheWriteTokens = max(0, cacheWriteTokens)
    self.cacheWrite5mTokens = max(0, cacheWrite5mTokens)
    self.cacheWrite1hTokens = max(0, cacheWrite1hTokens)
    self.reasoningTokens = max(0, reasoningTokens)
    self.turns = max(0, turns)
    self.model = model
  }

  /// 主口径总 token（与知量一致）：输入 + 输出 + 缓存读取 + 缓存写入
  public var totalTokens: Int { inputTokens + outputTokens + cacheReadTokens + cacheWriteTokens }

  /// 兼容别名：含缓存的全部 token（与 totalTokens 一致）
  public var totalWithCache: Int { totalTokens }

  /// 不含缓存读取的 token（新输入 + 缓存写入 + 输出）
  public var nonCacheReadTokens: Int { inputTokens + cacheWriteTokens + outputTokens }

  public static let zero = SessionTokenUsage()

  public static func + (lhs: SessionTokenUsage, rhs: SessionTokenUsage) -> SessionTokenUsage {
    SessionTokenUsage(
      inputTokens: lhs.inputTokens + rhs.inputTokens,
      outputTokens: lhs.outputTokens + rhs.outputTokens,
      cacheReadTokens: lhs.cacheReadTokens + rhs.cacheReadTokens,
      cacheWriteTokens: lhs.cacheWriteTokens + rhs.cacheWriteTokens,
      cacheWrite5mTokens: lhs.cacheWrite5mTokens + rhs.cacheWrite5mTokens,
      cacheWrite1hTokens: lhs.cacheWrite1hTokens + rhs.cacheWrite1hTokens,
      reasoningTokens: lhs.reasoningTokens + rhs.reasoningTokens,
      turns: lhs.turns + rhs.turns,
      model: rhs.model ?? lhs.model
    )
  }
}

/// 三家 AI CLI（Claude Code / Codex / agy）本地会话文件只读 token 解析器，
/// 采用 memmem 字节级高速扫描 + SQLite (`session_files` / `session_daily_tokens`) 持久化缓存。
public enum TokenStats {

  private struct MemCacheKey: Hashable {
    var path: String
    var tool: AITool
    var size: UInt64
    var mtime: Int64
    var subagentSig: String
    var sinceSec: Int64
    var untilSec: Int64
  }

  private struct MemCacheBox {
    var value: SessionTokenUsage?
  }

  private static let cacheLock = NSLock()
  nonisolated(unsafe) private static var memCache: [MemCacheKey: MemCacheBox] = [:]

  /// 清空内存缓存（单测或手动强制刷新时调用）
  public static func clearCache() {
    cacheLock.lock()
    memCache.removeAll()
    cacheLock.unlock()
  }

  /// 只读统计单个会话文件在 `[since, until]` 窗口内的 token 消耗（含缓存读写与 Claude subagents，与知量一致）。
  /// 优先命中 SQLite 持久化缓存（`(mtime, size, subagent_sig)` 未变则零读盘）。
  public static func readUsage(
    file: String,
    tool: AITool,
    since: Date? = nil,
    until: Date? = nil,
    timeZone: TimeZone = .current
  ) -> SessionTokenUsage? {
    let stdPath = (HaiyinPaths.expand(file) as NSString).standardizingPath
    let fm = FileManager.default
    guard fm.fileExists(atPath: stdPath),
          let attrs = try? fm.attributesOfItem(atPath: stdPath) else {
      return nil
    }
    let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
    guard size > 0 else { return nil }
    let modDate = (attrs[.modificationDate] as? Date) ?? .distantPast

    let subagentFiles = (tool == .claude) ? claudeSubagentFiles(forMainFile: stdPath) : []
    var latestMod = modDate
    var sigParts: [String] = []
    if !subagentFiles.isEmpty {
      sigParts.reserveCapacity(subagentFiles.count)
      for sf in subagentFiles {
        if sf.mtime > latestMod { latestMod = sf.mtime }
        sigParts.append("\(sf.name):\(sf.size):\(Int64(sf.mtime.timeIntervalSince1970))")
      }
    }
    let subagentSig = sigParts.joined(separator: ",")

    if let since, latestMod < since {
      return nil
    }

    let mtimeSec = Int64(modDate.timeIntervalSince1970)
    let sinceSec = since.map { Int64($0.timeIntervalSince1970) } ?? -1
    let untilSec = until.map { Int64($0.timeIntervalSince1970) } ?? -1
    let memKey = MemCacheKey(
      path: stdPath, tool: tool, size: size, mtime: mtimeSec,
      subagentSig: subagentSig, sinceSec: sinceSec, untilSec: untilSec
    )

    cacheLock.lock()
    if let hit = memCache[memKey] {
      cacheLock.unlock()
      return hit.value
    }
    cacheLock.unlock()

    // 1. 确保该文件（含 Claude subagents）的全量 + 按天切片已同步到 SQLite
    let cached = ensureIndexedInSQLite(
      stdPath: stdPath,
      tool: tool,
      mtime: modDate.timeIntervalSince1970,
      size: size,
      subagentFiles: subagentFiles,
      subagentSig: subagentSig,
      timeZone: timeZone
    )

    let result: SessionTokenUsage?
    if since == nil && until == nil {
      if let cached, cached.hasUsage {
        result = SessionTokenUsage(
          inputTokens: cached.inputTokens,
          outputTokens: cached.outputTokens,
          cacheReadTokens: cached.cacheReadTokens,
          cacheWriteTokens: cached.cacheWriteTokens,
          cacheWrite5mTokens: cached.cacheWrite5mTokens,
          cacheWrite1hTokens: cached.cacheWrite1hTokens,
          reasoningTokens: cached.reasoningTokens,
          turns: cached.turns,
          model: cached.model
        )
      } else {
        result = nil
      }
    } else if isWholeDayWindow(since: since, until: until, timeZone: timeZone),
              let db = try? HaiyinDatabase.shared() {
      let sinceDay = since.map { HaiyinDatabase.dayString(for: $0, timeZone: timeZone) }
      let untilDay = until.map { HaiyinDatabase.dayString(for: $0, timeZone: timeZone) }
      let rows = db.loadSessionDailyTokens(path: stdPath, sinceDay: sinceDay, untilDay: untilDay)
      if rows.isEmpty {
        result = nil
      } else {
        var inp = 0, out = 0, cr = 0, cw = 0, turns = 0
        for r in rows {
          inp += r.inputTokens
          out += r.outputTokens
          cr += r.cacheReadTokens
          cw += r.cacheWriteTokens
          turns += r.turns
        }
        result = (inp + out + cr + cw > 0)
          ? SessionTokenUsage(
              inputTokens: inp, outputTokens: out,
              cacheReadTokens: cr, cacheWriteTokens: cw,
              turns: turns, model: cached?.model
            )
          : nil
      }
    } else {
      // 非整天精确时间窗口（如精确到小时/分钟的单测）：直接按精确时间戳解析
      result = parseWindowDirectly(
        stdPath: stdPath, tool: tool,
        subagentFiles: subagentFiles,
        since: since, until: until
      )
    }

    cacheLock.lock()
    if memCache.count > 1200 {
      memCache.removeAll(keepingCapacity: true)
    }
    memCache[memKey] = MemCacheBox(value: result)
    cacheLock.unlock()
    return result
  }

  /// 读取单个会话文件在 `[sinceDay, untilDay]` 内的按自然日切片 Token（走 SQLite 持久化缓存）。
  public static func readDailyUsage(
    file: String,
    tool: AITool,
    sinceDay: String? = nil,
    untilDay: String? = nil,
    timeZone: TimeZone = .current
  ) -> [SessionDailyTokenRow] {
    let stdPath = (HaiyinPaths.expand(file) as NSString).standardizingPath
    let fm = FileManager.default
    guard fm.fileExists(atPath: stdPath),
          let attrs = try? fm.attributesOfItem(atPath: stdPath) else {
      return []
    }
    let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
    guard size > 0 else { return [] }
    let modDate = (attrs[.modificationDate] as? Date) ?? .distantPast
    let subagentFiles = (tool == .claude) ? claudeSubagentFiles(forMainFile: stdPath) : []
    let subagentSig = subagentFiles.map { "\($0.name):\($0.size):\(Int64($0.mtime.timeIntervalSince1970))" }.joined(separator: ",")

    _ = ensureIndexedInSQLite(
      stdPath: stdPath,
      tool: tool,
      mtime: modDate.timeIntervalSince1970,
      size: size,
      subagentFiles: subagentFiles,
      subagentSig: subagentSig,
      timeZone: timeZone
    )
    guard let db = try? HaiyinDatabase.shared() else { return [] }
    return db.loadSessionDailyTokens(path: stdPath, sinceDay: sinceDay, untilDay: untilDay)
  }

  private struct SubagentFileMeta {
    var name: String
    var path: String
    var size: UInt64
    var mtime: Date
  }

  private static func claudeSubagentFiles(forMainFile stdPath: String) -> [SubagentFileMeta] {
    guard stdPath.hasSuffix(".jsonl") else { return [] }
    let sessionDir = String(stdPath.dropLast(6))
    let subDir = sessionDir + "/subagents"
    let fm = FileManager.default
    guard let names = try? fm.contentsOfDirectory(atPath: subDir), !names.isEmpty else { return [] }
    var out: [SubagentFileMeta] = []
    for name in names.sorted() where name.hasSuffix(".jsonl") {
      let full = subDir + "/" + name
      guard let attrs = try? fm.attributesOfItem(atPath: full),
            let size = (attrs[.size] as? NSNumber)?.uint64Value, size > 0,
            let mod = attrs[.modificationDate] as? Date else { continue }
      out.append(SubagentFileMeta(name: name, path: full, size: size, mtime: mod))
    }
    return out
  }

  private static func isWholeDayWindow(since: Date?, until: Date?, timeZone: TimeZone) -> Bool {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = timeZone
    if let since {
      let sod = cal.startOfDay(for: since)
      if abs(since.timeIntervalSince(sod)) > 1.0 { return false }
    }
    if let until {
      // ResultsAggregator 传 endDate.addingTimeInterval(-0.001)，即当日 23:59:59.999
      let next = until.addingTimeInterval(0.002)
      let nextSod = cal.startOfDay(for: next)
      if abs(next.timeIntervalSince(nextSod)) > 1.0 { return false }
    }
    return true
  }

  private static func ensureIndexedInSQLite(
    stdPath: String,
    tool: AITool,
    mtime: Double,
    size: UInt64,
    subagentFiles: [SubagentFileMeta],
    subagentSig: String,
    timeZone: TimeZone
  ) -> CachedSessionFile? {
    let db = try? HaiyinDatabase.shared()
    let existing = db?.loadSessionFile(path: stdPath)

    if let existing,
       existing.tool == tool,
       abs(existing.mtime - mtime) < 0.001,
       existing.size == size,
       existing.subagentSig == subagentSig,
       existing.subagentSig != "__cwd_only__" {
      return existing
    }

    // 增量路径：文件只变长（size 变大或不变、未截断）且 subagent 未变、已有有效 parsedOffset，只读新增部分
    if let existing,
       existing.tool == tool,
       existing.subagentSig != "__cwd_only__",
       existing.subagentSig == subagentSig,
       existing.parsedOffset > 0,
       size >= existing.size,
       size >= existing.parsedOffset {
      if let incremental = updateIncrementallyInSQLite(
        existing: existing,
        stdPath: stdPath,
        tool: tool,
        mtime: mtime,
        size: size,
        db: db,
        timeZone: timeZone
      ) {
        return incremental
      }
    }

    guard let mainData = try? Data(contentsOf: URL(fileURLWithPath: stdPath), options: .mappedIfSafe) else {
      return nil
    }
    let committedMain = committedSlice(of: mainData)

    var allDaily: [String: SessionDailyTokenRow] = [:]
    var totalUsage: SessionTokenUsage? = nil
    var detectedCwd: String? = nil
    var mainLastDedupeKey: String? = nil

    func mergeParsed(_ parsed: ParsedSessionResult?, captureDedupeKey: Bool) {
      guard let parsed else { return }
      if detectedCwd == nil, let c = parsed.cwd { detectedCwd = c }
      if captureDedupeKey { mainLastDedupeKey = parsed.lastDedupeKey }
      if let u = parsed.total {
        totalUsage = (totalUsage ?? .zero) + u
      }
      for row in parsed.daily {
        if var cur = allDaily[row.day] {
          cur.inputTokens += row.inputTokens
          cur.outputTokens += row.outputTokens
          cur.cacheReadTokens += row.cacheReadTokens
          cur.cacheWriteTokens += row.cacheWriteTokens
          cur.turns += row.turns
          allDaily[row.day] = cur
        } else {
          allDaily[row.day] = row
        }
      }
    }

    switch tool {
    case .claude:
      mergeParsed(parseClaudeFull(data: committedMain.data, timeZone: timeZone), captureDedupeKey: true)
      for sf in subagentFiles {
        if let subData = try? Data(contentsOf: URL(fileURLWithPath: sf.path), options: .mappedIfSafe) {
          mergeParsed(parseClaudeFull(data: subData, timeZone: timeZone), captureDedupeKey: false)
        }
      }
    case .codex:
      mergeParsed(parseCodexFull(data: committedMain.data, timeZone: timeZone), captureDedupeKey: true)
    case .agy:
      mergeParsed(parseAgyFull(data: committedMain.data, timeZone: timeZone), captureDedupeKey: true)
    case .opencode, .unknown:
      break
    }

    let sortedDaily = allDaily.values.sorted { $0.day < $1.day }
    let record = CachedSessionFile(
      path: stdPath,
      tool: tool,
      mtime: mtime,
      size: size,
      subagentSig: subagentSig,
      cwd: detectedCwd,
      sessionId: nil,
      inputTokens: totalUsage?.inputTokens ?? 0,
      outputTokens: totalUsage?.outputTokens ?? 0,
      cacheReadTokens: totalUsage?.cacheReadTokens ?? 0,
      cacheWriteTokens: totalUsage?.cacheWriteTokens ?? 0,
      cacheWrite5mTokens: totalUsage?.cacheWrite5mTokens ?? 0,
      cacheWrite1hTokens: totalUsage?.cacheWrite1hTokens ?? 0,
      reasoningTokens: totalUsage?.reasoningTokens ?? 0,
      turns: totalUsage?.turns ?? 0,
      model: totalUsage?.model,
      hasUsage: (totalUsage?.totalTokens ?? 0) > 0,
      parsedOffset: UInt64(committedMain.committedBytes),
      lastDedupeKey: mainLastDedupeKey
    )
    db?.upsertSessionFile(record, daily: sortedDaily)
    return record
  }

  /// 从 `existing.parsedOffset` 往后读取新增字节并增量累加进 SQLite；遇到需要全量重算的异常情况返回 nil
  private static func updateIncrementallyInSQLite(
    existing: CachedSessionFile,
    stdPath: String,
    tool: AITool,
    mtime: Double,
    size: UInt64,
    db: HaiyinDatabase?,
    timeZone: TimeZone
  ) -> CachedSessionFile? {
    if size == existing.parsedOffset {
      var updated = existing
      updated.mtime = mtime
      updated.size = size
      db?.upsertSessionFileIncremental(updated, dailyDelta: [])
      return updated
    }

    guard let fh = FileHandle(forReadingAtPath: stdPath) else { return nil }
    defer { try? fh.close() }
    guard (try? fh.seek(toOffset: existing.parsedOffset)) != nil,
          let rawDelta = try? fh.readToEnd() else { return nil }

    let committed = committedSlice(of: rawDelta)
    let newOffset = existing.parsedOffset + UInt64(committed.committedBytes)

    // 新增部分全是未写完的半行：不推进 parsedOffset，直接返回现有累计
    if committed.committedBytes == 0 {
      return existing
    }

    var updated = existing
    updated.mtime = mtime
    updated.size = size
    updated.parsedOffset = newOffset

    let dailyDelta: [SessionDailyTokenRow]
    switch tool {
    case .claude:
      let parsed = parseClaudeCore(
        data: committed.data,
        since: nil,
        until: nil,
        timeZone: timeZone,
        collectDaily: true,
        skipDedupeKey: existing.lastDedupeKey
      )
      if updated.cwd == nil, let c = parsed.cwd { updated.cwd = c }
      if let u = parsed.total {
        updated.inputTokens += u.inputTokens
        updated.outputTokens += u.outputTokens
        updated.cacheReadTokens += u.cacheReadTokens
        updated.cacheWriteTokens += u.cacheWriteTokens
        updated.cacheWrite5mTokens += u.cacheWrite5mTokens
        updated.cacheWrite1hTokens += u.cacheWrite1hTokens
        updated.reasoningTokens += u.reasoningTokens
        updated.turns += u.turns
        if let m = u.model, !m.isEmpty { updated.model = m }
        if u.totalTokens > 0 { updated.hasUsage = true }
      }
      if let key = parsed.lastDedupeKey {
        updated.lastDedupeKey = key
      }
      dailyDelta = parsed.daily

    case .codex:
      let prevTotals: CodexRawTotals? = existing.hasUsage
        ? CodexRawTotals(
            inputAll: existing.inputTokens + existing.cacheReadTokens,
            cached: existing.cacheReadTokens,
            cacheWrite: existing.cacheWriteTokens,
            output: existing.outputTokens,
            reasoning: existing.reasoningTokens
          )
        : nil
      let parsed = parseCodexCore(
        data: committed.data,
        since: nil,
        until: nil,
        timeZone: timeZone,
        collectDaily: true,
        initialPrevSeen: prevTotals
      )
      // Codex 若发生计数器回退，退回全量重算保证准确
      if parsed.codexSawReset {
        return nil
      }
      if updated.cwd == nil, let c = parsed.cwd { updated.cwd = c }
      if let end = parsed.codexFinalTotals {
        updated.inputTokens = max(0, end.inputAll - end.cached)
        updated.cacheReadTokens = end.cached
        updated.cacheWriteTokens = end.cacheWrite
        updated.outputTokens = end.output
        updated.reasoningTokens = end.reasoning
        updated.turns += parsed.total?.turns ?? 0
        updated.hasUsage = (updated.inputTokens + updated.outputTokens + updated.cacheReadTokens + updated.cacheWriteTokens) > 0
      }
      if let m = parsed.lastModel, !m.isEmpty {
        updated.model = m
      }
      dailyDelta = parsed.daily

    case .agy:
      let parsed = parseAgyCore(
        data: committed.data,
        since: nil,
        until: nil,
        timeZone: timeZone,
        collectDaily: true,
        skipDedupeKey: existing.lastDedupeKey
      )
      if let u = parsed.total {
        updated.inputTokens += u.inputTokens
        updated.outputTokens += u.outputTokens
        updated.cacheReadTokens += u.cacheReadTokens
        updated.cacheWriteTokens += u.cacheWriteTokens
        updated.turns += u.turns
        if let m = u.model, !m.isEmpty { updated.model = m }
        if u.totalTokens > 0 { updated.hasUsage = true }
      }
      if let key = parsed.lastDedupeKey {
        updated.lastDedupeKey = key
      }
      dailyDelta = parsed.daily

    case .opencode, .unknown:
      return existing
    }

    db?.upsertSessionFileIncremental(updated, dailyDelta: dailyDelta)
    return updated
  }

  /// 切出可安全提交的完整字节段：
  /// - 以 `\n` 结尾：整段提交；
  /// - 末尾无 `\n` 但尾部本身是完整合法 JSON 行：整段提交（兼容无尾换行的测试夹具或已结束文件）；
  /// - 末尾无 `\n` 且尾部是残缺 JSON（文件正在写入半行）：退回到最后一个 `\n`（含），半行留给下次增量读。
  private static func committedSlice(of data: Data) -> (data: Data, committedBytes: Int) {
    guard !data.isEmpty else { return (data, 0) }
    if data.last == 0x0A {
      return (data, data.count)
    }
    let lastNL = data.lastIndex(of: 0x0A)
    let tailStart = lastNL.map { data.index(after: $0) } ?? data.startIndex
    let tail = data[tailStart..<data.endIndex]
    if isCompleteJSONLine(tail) {
      return (data, data.count)
    }
    if let nl = lastNL {
      let len = data.distance(from: data.startIndex, to: nl) + 1
      return (data[data.startIndex...nl], len)
    }
    return (Data(), 0)
  }

  private static func isCompleteJSONLine(_ slice: Data.SubSequence) -> Bool {
    guard !slice.isEmpty else { return false }
    let trimmed = slice.last == 0x0D ? slice.dropLast() : slice
    guard !trimmed.isEmpty else { return false }
    return (try? JSONSerialization.jsonObject(with: Data(trimmed))) != nil
  }

  private static func parseWindowDirectly(
    stdPath: String,
    tool: AITool,
    subagentFiles: [SubagentFileMeta],
    since: Date?,
    until: Date?
  ) -> SessionTokenUsage? {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: stdPath), options: .mappedIfSafe) else {
      return nil
    }
    switch tool {
    case .claude:
      var acc = parseClaude(data: data, since: since, until: until)
      for sf in subagentFiles {
        if let subData = try? Data(contentsOf: URL(fileURLWithPath: sf.path), options: .mappedIfSafe),
           let subU = parseClaude(data: subData, since: since, until: until) {
          acc = (acc ?? .zero) + subU
        }
      }
      return acc
    case .codex:
      return parseCodex(data: data, since: since, until: until)
    case .agy:
      return parseAgy(data: data, since: since, until: until)
    case .opencode, .unknown:
      return nil
    }
  }

  private struct CodexRawTotals: Equatable {
    var inputAll: Int
    var cached: Int
    var cacheWrite: Int
    var output: Int
    var reasoning: Int
  }

  private struct ParsedSessionResult {
    var total: SessionTokenUsage?
    var daily: [SessionDailyTokenRow]
    var cwd: String?
    var lastDedupeKey: String? = nil
    var lastModel: String? = nil
    var codexFinalTotals: CodexRawTotals? = nil
    var codexSawReset: Bool = false
  }

  // MARK: - 1. Claude Code（.jsonl，memmem 字节级高速扫描）

  private static let nUsage = Array("\"usage\"".utf8)
  private static let nTokenCount = Array("\"token_count\"".utf8)
  private static let nTurnContext = Array("\"turn_context\"".utf8)
  private static let nSessionMeta = Array("\"session_meta\"".utf8)
  private static let nInputTokens = Array("\"input_tokens\"".utf8)
  private static let nOutputTokens = Array("\"output_tokens\"".utf8)

  /// 解析 Claude Code 会话 JSONL（按 `message.id + requestId` 去重，口径与知量一致）：
  /// - `inputTokens` = `input_tokens`
  /// - `cacheWriteTokens` = `cache_creation_input_tokens`
  /// - `cacheReadTokens` = `cache_read_input_tokens`
  /// - `outputTokens` = `output_tokens`
  /// - `totalTokens` = 四项之和
  public static func parseClaude(data: Data, since: Date? = nil, until: Date? = nil) -> SessionTokenUsage? {
    parseClaudeCore(data: data, since: since, until: until, timeZone: .current, collectDaily: false).total
  }

  private static func parseClaudeFull(data: Data, timeZone: TimeZone) -> ParsedSessionResult {
    parseClaudeCore(data: data, since: nil, until: nil, timeZone: timeZone, collectDaily: true)
  }

  private static func parseClaudeCore(
    data: Data,
    since: Date?,
    until: Date?,
    timeZone: TimeZone,
    collectDaily: Bool,
    skipDedupeKey: String? = nil
  ) -> ParsedSessionResult {
    struct Entry {
      var input: Int
      var output: Int
      var cacheRead: Int
      var cacheWrite: Int
      var cacheWrite5m: Int
      var cacheWrite1h: Int
      var ts: Date?
    }
    var byKey: [String: Entry] = [:]
    var anonIndex = 0
    var lastModel: String?
    var firstCwd: String?
    var lastDedupeKey: String?
    var foundAny = false

    forEachLineRaw(in: data) { ptr, len in
      guard memContains(ptr, len, nUsage) else { return }
      let lineData = Data(bytes: ptr, count: len)
      guard let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else { return }
      if firstCwd == nil, let c = obj["cwd"] as? String, !c.isEmpty {
        firstCwd = c
      }
      let ts = HaiyinTime.parse(obj["timestamp"] as? String)
      if since != nil || until != nil, let ts {
        if let since, ts < since { return }
        if let until, ts > until { return }
      }
      guard let msg = obj["message"] as? [String: Any],
            let usage = msg["usage"] as? [String: Any] else { return }
      if let m = msg["model"] as? String, m.hasPrefix("<") { return }

      let rawIn = intValue(usage["input_tokens"])
      let rawCacheWrite = intValue(usage["cache_creation_input_tokens"])
      let cacheRead = intValue(usage["cache_read_input_tokens"])
      let rawOut = intValue(usage["output_tokens"])
      var cw5m = 0
      var cw1h = 0
      if let cc = usage["cache_creation"] as? [String: Any] {
        cw5m = intValue(cc["ephemeral_5m_input_tokens"])
        cw1h = intValue(cc["ephemeral_1h_input_tokens"])
      }
      let cacheWrite = rawCacheWrite > 0 ? rawCacheWrite : (cw5m + cw1h)
      guard rawIn > 0 || cacheWrite > 0 || cacheRead > 0 || rawOut > 0 else { return }

      if let m = msg["model"] as? String, !m.isEmpty {
        lastModel = m
      }
      let mid = msg["id"] as? String ?? ""
      let rid = obj["requestId"] as? String ?? ""
      let key: String
      if !mid.isEmpty {
        key = rid.isEmpty ? mid : "\(mid)|\(rid)"
        // 增量跨边界去重：与上次提交的最后一条 key 相同则跳过
        if let skip = skipDedupeKey, key == skip {
          lastDedupeKey = key
          return
        }
        lastDedupeKey = key
      } else {
        anonIndex += 1
        key = "_anon_\(anonIndex)"
      }

      foundAny = true
      if let prev = byKey[key] {
        byKey[key] = Entry(
          input: max(prev.input, rawIn),
          output: max(prev.output, rawOut),
          cacheRead: max(prev.cacheRead, cacheRead),
          cacheWrite: max(prev.cacheWrite, cacheWrite),
          cacheWrite5m: max(prev.cacheWrite5m, cw5m),
          cacheWrite1h: max(prev.cacheWrite1h, cw1h),
          ts: maxDate(prev.ts, ts)
        )
      } else {
        byKey[key] = Entry(
          input: rawIn,
          output: rawOut,
          cacheRead: cacheRead,
          cacheWrite: cacheWrite,
          cacheWrite5m: cw5m,
          cacheWrite1h: cw1h,
          ts: ts
        )
      }
    }

    guard foundAny else {
      return ParsedSessionResult(total: nil, daily: [], cwd: firstCwd, lastDedupeKey: lastDedupeKey, lastModel: lastModel)
    }
    var totalIn = 0, totalOut = 0, totalCR = 0, totalCW = 0, totalCW5m = 0, totalCW1h = 0
    var dailyMap: [String: SessionDailyTokenRow] = [:]
    for item in byKey.values {
      totalIn += item.input
      totalOut += item.output
      totalCR += item.cacheRead
      totalCW += item.cacheWrite
      totalCW5m += item.cacheWrite5m
      totalCW1h += item.cacheWrite1h
      if collectDaily, let ts = item.ts {
        let day = HaiyinDatabase.dayString(for: ts, timeZone: timeZone)
        var row = dailyMap[day] ?? SessionDailyTokenRow(day: day)
        row.inputTokens += item.input
        row.outputTokens += item.output
        row.cacheReadTokens += item.cacheRead
        row.cacheWriteTokens += item.cacheWrite
        row.turns += 1
        dailyMap[day] = row
      }
    }
    let total = SessionTokenUsage(
      inputTokens: totalIn,
      outputTokens: totalOut,
      cacheReadTokens: totalCR,
      cacheWriteTokens: totalCW,
      cacheWrite5mTokens: totalCW5m,
      cacheWrite1hTokens: totalCW1h,
      turns: byKey.count,
      model: lastModel
    )
    return ParsedSessionResult(total: total, daily: Array(dailyMap.values), cwd: firstCwd, lastDedupeKey: lastDedupeKey, lastModel: lastModel)
  }

  // MARK: - 2. Codex（rollout-*.jsonl）

  /// 解析 Codex rollout JSONL（口径与知量 `CodexLogs.parse` 一致）：
  /// - 识别 `payload.type == "token_count"` 事件，用 `total_token_usage` 跳过连续重复上报；
  /// - 新输入 = `max(0, input_tokens - cached_input_tokens)`，`cacheRead` = `cached_input_tokens`，`cacheWrite` = `cache_write_input_tokens`，`output` = `output_tokens`；
  /// - `totalTokens` = 四项之和。
  public static func parseCodex(data: Data, since: Date? = nil, until: Date? = nil) -> SessionTokenUsage? {
    parseCodexCore(data: data, since: since, until: until, timeZone: .current, collectDaily: false).total
  }

  private static func parseCodexFull(data: Data, timeZone: TimeZone) -> ParsedSessionResult {
    parseCodexCore(data: data, since: nil, until: nil, timeZone: timeZone, collectDaily: true)
  }

  private static func parseCodexCore(
    data: Data,
    since: Date?,
    until: Date?,
    timeZone: TimeZone,
    collectDaily: Bool,
    initialPrevSeen: CodexRawTotals? = nil
  ) -> ParsedSessionResult {
    var beforeBaseline: CodexRawTotals? = initialPrevSeen
    var lastInWindow: CodexRawTotals?
    var prevSeen: CodexRawTotals? = initialPrevSeen
    var deltaIn = 0
    var deltaOut = 0
    var deltaCache = 0
    var deltaCacheWrite = 0
    var deltaReasoning = 0
    var turnsInWindow = 0
    var sawReset = false
    var lastModel: String?
    var firstCwd: String?
    var dailyMap: [String: SessionDailyTokenRow] = [:]

    forEachLineRaw(in: data) { ptr, len in
      let headLen = min(len, 240)
      let isToken = memContains(ptr, headLen, nTokenCount) || memContains(ptr, len, nTokenCount)
      let isTurnCtx = !isToken && memContains(ptr, headLen, nTurnContext)
      let isMeta = !isToken && !isTurnCtx && firstCwd == nil && memContains(ptr, headLen, nSessionMeta)
      guard isToken || isTurnCtx || isMeta else { return }

      let lineData = Data(bytes: ptr, count: len)
      guard let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
            let payload = obj["payload"] as? [String: Any] else { return }

      if isMeta {
        if let c = payload["cwd"] as? String, !c.isEmpty { firstCwd = c }
        return
      }
      if isTurnCtx {
        if let m = payload["model"] as? String, !m.isEmpty { lastModel = m }
        return
      }

      guard (payload["type"] as? String) == "token_count",
            let info = payload["info"] as? [String: Any],
            let totalObj = info["total_token_usage"] as? [String: Any] else { return }

      let totals = CodexRawTotals(
        inputAll: intValue(totalObj["input_tokens"]),
        cached: intValue(totalObj["cached_input_tokens"]),
        cacheWrite: intValue(totalObj["cache_write_input_tokens"]),
        output: intValue(totalObj["output_tokens"]),
        reasoning: intValue(totalObj["reasoning_output_tokens"])
      )
      guard totals.inputAll > 0 || totals.output > 0 else { return }

      let ts = HaiyinTime.parse(obj["timestamp"] as? String)
      if let since, let ts, ts < since {
        beforeBaseline = totals
        prevSeen = totals
        return
      }
      if let until, let ts, ts > until {
        return
      }

      if let prev = prevSeen, prev == totals {
        return
      }
      if let prev = prevSeen, totals.inputAll < prev.inputAll || totals.output < prev.output {
        sawReset = true
      }

      var stepFreshIn = 0
      var stepCache = 0
      var stepCacheWrite = 0
      var stepOut = 0
      var stepReasoning = 0
      if let lastObj = info["last_token_usage"] as? [String: Any] {
        let li = intValue(lastObj["input_tokens"])
        let lc = intValue(lastObj["cached_input_tokens"])
        let lcw = intValue(lastObj["cache_write_input_tokens"])
        let lo = intValue(lastObj["output_tokens"])
        let lr = intValue(lastObj["reasoning_output_tokens"])
        stepFreshIn = max(0, li - lc)
        stepCache = lc
        stepCacheWrite = lcw
        stepOut = lo
        stepReasoning = lr
      } else if let prev = prevSeen, totals.inputAll >= prev.inputAll {
        let di = totals.inputAll - prev.inputAll
        let dc = max(0, totals.cached - prev.cached)
        stepFreshIn = max(0, di - dc)
        stepCache = dc
        stepCacheWrite = max(0, totals.cacheWrite - prev.cacheWrite)
        stepOut = max(0, totals.output - prev.output)
        stepReasoning = max(0, totals.reasoning - prev.reasoning)
      } else {
        stepFreshIn = max(0, totals.inputAll - totals.cached)
        stepCache = totals.cached
        stepCacheWrite = totals.cacheWrite
        stepOut = totals.output
        stepReasoning = totals.reasoning
      }

      deltaIn += stepFreshIn
      deltaCache += stepCache
      deltaCacheWrite += stepCacheWrite
      deltaOut += stepOut
      deltaReasoning += stepReasoning

      if collectDaily, let ts {
        let day = HaiyinDatabase.dayString(for: ts, timeZone: timeZone)
        var row = dailyMap[day] ?? SessionDailyTokenRow(day: day)
        row.inputTokens += stepFreshIn
        row.outputTokens += stepOut
        row.cacheReadTokens += stepCache
        row.cacheWriteTokens += stepCacheWrite
        row.turns += 1
        dailyMap[day] = row
      }

      lastInWindow = totals
      prevSeen = totals
      turnsInWindow += 1
    }

    guard let end = lastInWindow else {
      return ParsedSessionResult(
        total: nil,
        daily: [],
        cwd: firstCwd,
        lastModel: lastModel,
        codexFinalTotals: nil,
        codexSawReset: sawReset
      )
    }
    let total: SessionTokenUsage
    if !sawReset {
      let base = beforeBaseline ?? CodexRawTotals(inputAll: 0, cached: 0, cacheWrite: 0, output: 0, reasoning: 0)
      let diffAllIn = max(0, end.inputAll - base.inputAll)
      let diffCached = max(0, end.cached - base.cached)
      let diffFresh = max(0, diffAllIn - diffCached)
      let diffCW = max(0, end.cacheWrite - base.cacheWrite)
      let diffOut = max(0, end.output - base.output)
      let diffReasoning = max(0, end.reasoning - base.reasoning)
      total = SessionTokenUsage(
        inputTokens: diffFresh,
        outputTokens: diffOut,
        cacheReadTokens: diffCached,
        cacheWriteTokens: diffCW,
        reasoningTokens: diffReasoning,
        turns: turnsInWindow,
        model: lastModel
      )
    } else {
      total = SessionTokenUsage(
        inputTokens: deltaIn,
        outputTokens: deltaOut,
        cacheReadTokens: deltaCache,
        cacheWriteTokens: deltaCacheWrite,
        reasoningTokens: deltaReasoning,
        turns: turnsInWindow,
        model: lastModel
      )
    }
    return ParsedSessionResult(
      total: total,
      daily: Array(dailyMap.values),
      cwd: firstCwd,
      lastModel: lastModel,
      codexFinalTotals: end,
      codexSawReset: sawReset
    )
  }

  // MARK: - 3. agy（transcript.jsonl）

  /// 解析 agy 会话 transcript.jsonl（按 `step_index` 去重，口径与知量 `GeminiLogs.parse` 一致）：
  /// - `input_tokens`、`output_tokens`、`cache_read_tokens` 三项求和为 `totalTokens`。
  public static func parseAgy(data: Data, since: Date? = nil, until: Date? = nil) -> SessionTokenUsage? {
    parseAgyCore(data: data, since: since, until: until, timeZone: .current, collectDaily: false).total
  }

  private static func parseAgyFull(data: Data, timeZone: TimeZone) -> ParsedSessionResult {
    parseAgyCore(data: data, since: nil, until: nil, timeZone: timeZone, collectDaily: true)
  }

  private static func parseAgyCore(
    data: Data,
    since: Date?,
    until: Date?,
    timeZone: TimeZone,
    collectDaily: Bool,
    skipDedupeKey: String? = nil
  ) -> ParsedSessionResult {
    struct StepItem {
      var input: Int
      var output: Int
      var cacheRead: Int
      var ts: Date?
    }
    var byStep: [String: StepItem] = [:]
    var anonIndex = 0
    var lastModel: String?
    var lastDedupeKey: String?
    var foundAny = false

    forEachLineRaw(in: data) { ptr, len in
      guard memContains(ptr, len, nInputTokens) || memContains(ptr, len, nOutputTokens) else { return }
      let lineData = Data(bytes: ptr, count: len)
      guard let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else { return }

      guard obj["input_tokens"] != nil || obj["output_tokens"] != nil else { return }

      let ts = HaiyinTime.parse(obj["created_at"] as? String ?? obj["timestamp"] as? String)
      if since != nil || until != nil, let ts {
        if let since, ts < since { return }
        if let until, ts > until { return }
      }

      let rawIn = intValue(obj["input_tokens"])
      let rawOut = intValue(obj["output_tokens"])
      let cacheRead = intValue(obj["cache_read_tokens"])
      guard rawIn > 0 || rawOut > 0 || cacheRead > 0 else { return }

      if let m = obj["model"] as? String, !m.isEmpty {
        lastModel = m
      }
      let key: String
      if let step = obj["step_index"] as? Int {
        key = "step_\(step)"
        if let skip = skipDedupeKey, key == skip {
          lastDedupeKey = key
          return
        }
        lastDedupeKey = key
      } else {
        anonIndex += 1
        key = "_anon_\(anonIndex)"
      }
      foundAny = true
      byStep[key] = StepItem(input: rawIn, output: rawOut, cacheRead: cacheRead, ts: ts)
    }

    guard foundAny else {
      return ParsedSessionResult(total: nil, daily: [], cwd: nil, lastDedupeKey: lastDedupeKey, lastModel: lastModel)
    }
    var totalIn = 0, totalOut = 0, totalCR = 0
    var dailyMap: [String: SessionDailyTokenRow] = [:]
    for item in byStep.values {
      totalIn += item.input
      totalOut += item.output
      totalCR += item.cacheRead
      if collectDaily, let ts = item.ts {
        let day = HaiyinDatabase.dayString(for: ts, timeZone: timeZone)
        var row = dailyMap[day] ?? SessionDailyTokenRow(day: day)
        row.inputTokens += item.input
        row.outputTokens += item.output
        row.cacheReadTokens += item.cacheRead
        row.turns += 1
        dailyMap[day] = row
      }
    }
    let total = SessionTokenUsage(
      inputTokens: totalIn,
      outputTokens: totalOut,
      cacheReadTokens: totalCR,
      cacheWriteTokens: 0,
      turns: byStep.count,
      model: lastModel
    )
    return ParsedSessionResult(total: total, daily: Array(dailyMap.values), cwd: nil, lastDedupeKey: lastDedupeKey, lastModel: lastModel)
  }

  // MARK: - 字节级扫描工具（零拷贝 memchr + memmem）

  private static func forEachLineRaw(in data: Data, _ body: (UnsafeRawPointer, Int) -> Void) {
    data.withUnsafeBytes { raw in
      guard let base = raw.baseAddress else { return }
      let n = raw.count
      var off = 0
      while off < n {
        let p = base + off
        let rem = n - off
        let len: Int
        if let nl = memchr(p, 0x0A, rem) {
          len = UnsafeRawPointer(nl) - p
        } else {
          len = rem
        }
        if len > 0 {
          body(p, len)
        }
        off += len + 1
      }
    }
  }

  private static func memContains(_ ptr: UnsafeRawPointer, _ len: Int, _ needle: [UInt8]) -> Bool {
    guard len >= needle.count else { return false }
    return needle.withUnsafeBytes { n in
      memmem(ptr, len, n.baseAddress, n.count) != nil
    }
  }

  private static func maxDate(_ a: Date?, _ b: Date?) -> Date? {
    switch (a, b) {
    case let (x?, y?): return max(x, y)
    case let (x?, nil): return x
    case let (nil, y?): return y
    case (nil, nil): return nil
    }
  }

  private static func intValue(_ raw: Any?) -> Int {
    if let n = raw as? Int { return n }
    if let n = raw as? NSNumber { return n.intValue }
    if let s = raw as? String, let n = Int(s) { return n }
    return 0
  }
}

/// 在本地会话目录中按工作区/任务兜底反查会话文件（覆盖合并后已从成员表清理掉的工人，如 `tab close --forget`）。
public enum SessionFileLocator {

  public struct DiscoveredSession: Hashable, Sendable {
    public var tool: AITool
    public var file: String
    public var cwd: String
    public var modifiedAt: Date
  }

  /// 为已知成员记录解析真实存在的本地会话文件（优先从 hooks 记录拿 `transcriptPath`）。
  /// 传入预加载的 `hookStates` 可避免在循环里反复扫描 `~/.haiyin/hooks/state/`。
  public static func resolveFile(
    for member: MemberRecord,
    hookStates preloadedHooks: [HookStateRecord]? = nil
  ) -> String? {
    let fm = FileManager.default
    let hookStates = preloadedHooks ?? HookStore.shared.loadStates()
    if let conv = member.conversationId, !conv.isEmpty,
       let rec = hookStates.first(where: { $0.sessionId == conv && (member.tool == .unknown || $0.tool == member.tool) }),
       let tp = rec.transcriptPath, !tp.isEmpty {
      let expanded = (HaiyinPaths.expand(tp) as NSString).standardizingPath
      if fm.fileExists(atPath: expanded) { return expanded }
    }
    if let sid = member.sessionId, !sid.isEmpty,
       let rec = HookStore.matchRecord(paneId: sid, tool: member.tool, processStartDate: nil, in: hookStates),
       let tp = rec.transcriptPath, !tp.isEmpty {
      let expanded = (HaiyinPaths.expand(tp) as NSString).standardizingPath
      if fm.fileExists(atPath: expanded) { return expanded }
    }
    if let raw = member.sessionFile, !raw.isEmpty {
      let expanded = (HaiyinPaths.expand(raw) as NSString).standardizingPath
      if fm.fileExists(atPath: expanded) {
        return expanded
      }
    }
    if let conv = member.conversationId, !conv.isEmpty {
      switch member.tool {
      case .claude:
        let dirName = member.path.replacingOccurrences(of: #"[^A-Za-z0-9]"#, with: "-", options: .regularExpression)
        let direct = HaiyinPaths.claudeProjectsDir + "/" + dirName + "/" + conv + ".jsonl"
        if fm.fileExists(atPath: direct) { return direct }
        for root in allClaudeProjectRoots() {
          if let dirs = try? fm.contentsOfDirectory(atPath: root) {
            for dir in dirs {
              let f = root + "/" + dir + "/" + conv + ".jsonl"
              if fm.fileExists(atPath: f) { return f }
            }
          }
        }
      case .agy:
        for root in allAgyBrainRoots() {
          let full = root + "/" + conv + "/.system_generated/logs/transcript_full.jsonl"
          if fm.fileExists(atPath: full) { return full }
          let f = root + "/" + conv + "/.system_generated/logs/transcript.jsonl"
          if fm.fileExists(atPath: f) { return f }
        }
      case .codex:
        for dir in recentCodexDayDirs(days: 14) {
          if let names = try? fm.contentsOfDirectory(atPath: dir) {
            for name in names where name.hasPrefix("rollout-") && name.hasSuffix("-\(conv).jsonl") {
              let full = dir + "/" + name
              if !CodexRollout.isSubagent(full) { return full }
            }
          }
        }
      case .opencode, .unknown:
        break
      }
    }
    return nil
  }

  /// 扫描指定时间窗口内修改过的三家主会话文件及其 `cwd`，优先命中 SQLite 缓存的 `cwd` 避免重复读盘。
  public static func discoverRecentSessions(since: Date, daysBack: Int = 8) -> [DiscoveredSession] {
    let db = try? HaiyinDatabase.shared()
    let cachedMap = db?.loadSessionFiles(modifiedSince: since.timeIntervalSince1970 - 60) ?? [:]
    var result: [DiscoveredSession] = []
    result.append(contentsOf: discoverCodexSessions(since: since, daysBack: daysBack, cached: cachedMap, db: db))
    result.append(contentsOf: discoverClaudeSessions(since: since, cached: cachedMap, db: db))
    result.append(contentsOf: discoverAgySessions(since: since))
    return result
  }

  /// 尝试按 `(project, task, tool)` 在发现列表里匹配 worktree 会话（如 `.../worktrees/<project>/<task>-<tool>`）
  public static func matchWorktreeSession(
    project: String,
    task: String,
    toolHint: AITool?,
    in discovered: [DiscoveredSession]
  ) -> DiscoveredSession? {
    let projLow = project.lowercased()
    let taskLow = task.lowercased()
    let toolRaw = toolHint?.rawValue.lowercased()
    let candidates = discovered.filter { item in
      if let toolHint, toolHint != .unknown, item.tool != toolHint { return false }
      let cwdLow = item.cwd.lowercased()
      let lastComp = URL(fileURLWithPath: item.cwd).lastPathComponent.lowercased()
      if cwdLow.contains("/\(projLow)/") {
        if let tr = toolRaw, lastComp == "\(taskLow)-\(tr)" { return true }
        if lastComp == taskLow || lastComp.hasPrefix("\(taskLow)-") { return true }
      }
      return false
    }
    return candidates.max { $0.modifiedAt < $1.modifiedAt }
  }

  // MARK: - 扫描三家近期会话（结合 SQLite cwd 缓存）

  private static func discoverCodexSessions(
    since: Date,
    daysBack: Int,
    cached: [String: CachedSessionFile],
    db: HaiyinDatabase?
  ) -> [DiscoveredSession] {
    let fm = FileManager.default
    var found: [DiscoveredSession] = []
    for dir in recentCodexDayDirs(days: max(2, daysBack)) {
      guard let names = try? fm.contentsOfDirectory(atPath: dir) else { continue }
      for name in names where name.hasPrefix("rollout-") && name.hasSuffix(".jsonl") {
        let full = (dir + "/" + name as NSString).standardizingPath
        guard let attrs = try? fm.attributesOfItem(atPath: full),
              let mod = attrs[.modificationDate] as? Date, mod >= since else { continue }
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        if let hit = cached[full], let cwd = hit.cwd, !cwd.isEmpty {
          found.append(DiscoveredSession(tool: .codex, file: full, cwd: cwd, modifiedAt: mod))
          continue
        }
        guard let meta = CodexRollout.meta(of: full), !meta.isSubagent, let cwd = meta.cwd, !cwd.isEmpty else { continue }
        db?.upsertSessionCwd(path: full, tool: .codex, mtime: mod.timeIntervalSince1970, size: size, cwd: cwd)
        found.append(DiscoveredSession(tool: .codex, file: full, cwd: cwd, modifiedAt: mod))
      }
    }
    return found
  }

  private static func discoverClaudeSessions(
    since: Date,
    cached: [String: CachedSessionFile],
    db: HaiyinDatabase?
  ) -> [DiscoveredSession] {
    let fm = FileManager.default
    var found: [DiscoveredSession] = []
    for root in allClaudeProjectRoots() {
      guard let dirs = try? fm.contentsOfDirectory(atPath: root) else { continue }
      for dir in dirs where !dir.hasPrefix(".") {
        let dirPath = root + "/" + dir
        guard let names = try? fm.contentsOfDirectory(atPath: dirPath) else { continue }
        for name in names where name.hasSuffix(".jsonl") {
          let full = (dirPath + "/" + name as NSString).standardizingPath
          guard let attrs = try? fm.attributesOfItem(atPath: full),
                let mod = attrs[.modificationDate] as? Date, mod >= since else { continue }
          let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
          if let hit = cached[full], let cwd = hit.cwd, !cwd.isEmpty {
            found.append(DiscoveredSession(tool: .claude, file: full, cwd: cwd, modifiedAt: mod))
            continue
          }
          if let cwd = extractClaudeCwd(file: full) {
            db?.upsertSessionCwd(path: full, tool: .claude, mtime: mod.timeIntervalSince1970, size: size, cwd: cwd)
            found.append(DiscoveredSession(tool: .claude, file: full, cwd: cwd, modifiedAt: mod))
          }
        }
      }
    }
    return found
  }

  private static func discoverAgySessions(since: Date) -> [DiscoveredSession] {
    let fm = FileManager.default
    var found: [DiscoveredSession] = []
    for historyPath in allAgyHistoryFiles() {
      guard let data = fm.contents(atPath: historyPath),
            let text = String(data: data, encoding: .utf8) else { continue }
      let rootDir = URL(fileURLWithPath: historyPath).deletingLastPathComponent().path
      let brainDir = rootDir + "/brain"
      var convToCwd: [String: String] = [:]
      for line in text.split(separator: "\n") {
        guard let d = line.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let conv = obj["conversation_id"] as? String ?? obj["conversationId"] as? String,
              let cwd = obj["workspace"] as? String ?? obj["cwd"] as? String,
              !conv.isEmpty, !cwd.isEmpty else { continue }
        convToCwd[conv] = cwd
      }
      for (conv, cwd) in convToCwd {
        let full = (brainDir + "/" + conv + "/.system_generated/logs/transcript.jsonl" as NSString).standardizingPath
        guard let mod = HaiyinPaths.modifiedDate(of: full), mod >= since else { continue }
        found.append(DiscoveredSession(tool: .agy, file: full, cwd: cwd, modifiedAt: mod))
      }
    }
    return found
  }

  private static func extractClaudeCwd(file: String) -> String? {
    guard let handle = FileHandle(forReadingAtPath: file) else { return nil }
    defer { try? handle.close() }
    let data = (try? handle.read(upToCount: 64 * 1024)) ?? Data()
    let text = String(decoding: data, as: UTF8.self)
    for line in text.split(separator: "\n").prefix(20) {
      guard line.contains("\"cwd\""),
            let d = line.data(using: .utf8),
            let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
            let cwd = obj["cwd"] as? String, !cwd.isEmpty else { continue }
      return cwd
    }
    return nil
  }

  // MARK: - 根目录集合（主账号 + ~/.haiyin/accounts/<tool>/*）

  private static func allClaudeProjectRoots() -> [String] {
    var roots = [HaiyinPaths.claudeProjectsDir]
    let accDir = HaiyinPaths.base + "/accounts/claude"
    if let names = try? FileManager.default.contentsOfDirectory(atPath: accDir) {
      for name in names where !name.hasPrefix(".") {
        let candidate = accDir + "/" + name + "/projects"
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: candidate, isDirectory: &isDir), isDir.boolValue {
          roots.append(candidate)
        }
      }
    }
    return roots
  }

  private static func allCodexSessionRoots() -> [String] {
    var roots = [HaiyinPaths.codexSessionsDir]
    let accDir = HaiyinPaths.base + "/accounts/codex"
    if let names = try? FileManager.default.contentsOfDirectory(atPath: accDir) {
      for name in names where !name.hasPrefix(".") {
        let candidate = accDir + "/" + name + "/sessions"
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: candidate, isDirectory: &isDir), isDir.boolValue {
          roots.append(candidate)
        }
      }
    }
    return roots
  }

  private static func recentCodexDayDirs(days: Int) -> [String] {
    let cal = Calendar.current
    var dirs: [String] = []
    for root in allCodexSessionRoots() {
      for back in 0..<days {
        guard let day = cal.date(byAdding: .day, value: -back, to: Date()) else { continue }
        let c = cal.dateComponents([.year, .month, .day], from: day)
        guard let y = c.year, let m = c.month, let d = c.day else { continue }
        let dir = String(format: "%@/%04d/%02d/%02d", root, y, m, d)
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue {
          dirs.append(dir)
        }
      }
    }
    return dirs
  }

  private static func allAgyBrainRoots() -> [String] {
    var roots = [HaiyinPaths.agyBrainDir]
    let accDir = HaiyinPaths.base + "/accounts/agy"
    if let names = try? FileManager.default.contentsOfDirectory(atPath: accDir) {
      for name in names where !name.hasPrefix(".") {
        let candidate = accDir + "/" + name + "/brain"
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: candidate, isDirectory: &isDir), isDir.boolValue {
          roots.append(candidate)
        }
      }
    }
    return roots
  }

  private static func allAgyHistoryFiles() -> [String] {
    var files = [HaiyinPaths.agyHistoryFile]
    let accDir = HaiyinPaths.base + "/accounts/agy"
    if let names = try? FileManager.default.contentsOfDirectory(atPath: accDir) {
      for name in names where !name.hasPrefix(".") {
        let candidate = accDir + "/" + name + "/history.jsonl"
        if FileManager.default.fileExists(atPath: candidate) {
          files.append(candidate)
        }
      }
    }
    return files
  }
}
