import Darwin
import Foundation

/// Claude Code 显式打断后的只读会话文件探查结果
public enum InterruptOutcome: String, Equatable, Sendable {
  /// 打断后会话文件里还没有新动静
  case unknown
  /// 有新的 AI 输出，但没有打断标记
  case output
  /// 出现了 `[Request interrupted by user` 打断标记
  case interrupted
}

/// 确认 Claude Code「打断」已生效的只读探针：
/// Claude Code 被 `Esc` 打断时不触发任何 hook，仅在会话文件里追加一条 `[Request interrupted by user]`。
/// 构造时记下文件末尾字节偏移 `baseline`，后续只读 `[baseline, length]` 新增字节，绝不读屏幕、绝不修改会话文件。
public struct ClaudeInterruptProbe: Sendable {
  // 标记必须是某个 text / content 字段值的开头；正文里引用它时引号会被转义成 \"，不会误命中
  private static let interruptedMarkers: [Data] = [
    Data(#""text":"[Request interrupted by user"#.utf8),
    Data(#""content":"[Request interrupted by user"#.utf8),
  ]
  private static let assistantMarker = Data(#""type":"assistant""#.utf8)

  public let sessionFile: String
  public let baseline: UInt64

  public init(sessionFile: String) {
    self.sessionFile = sessionFile
    self.baseline = HaiyinPaths.fileSize(of: sessionFile)
  }

  /// 检查自构造以来会话文件新增的字节。任何 I/O 异常静默返回 `.unknown`。
  public func check() -> InterruptOutcome {
    guard !sessionFile.isEmpty,
          let handle = FileHandle(forReadingAtPath: sessionFile) else {
      return .unknown
    }
    defer { try? handle.close() }

    guard let length = try? handle.seekToEnd(), length > baseline else {
      return .unknown
    }
    do {
      try handle.seek(toOffset: baseline)
      guard let added = try handle.readToEnd(), !added.isEmpty else {
        return .unknown
      }
      for marker in Self.interruptedMarkers {
        if added.range(of: marker) != nil {
          return .interrupted
        }
      }
      if added.range(of: Self.assistantMarker) != nil {
        return .output
      }
      return .unknown
    } catch {
      return .unknown
    }
  }
}

/// Claude Code 未输出即被 `Esc` 打断后，原消息会退回 CLI 输入框；
/// 本存储用轻量原子文件（默认 `~/.haiyin/state/pending-clear/<paneId>.json`）在 App 与 `haiyin send` CLI 间共享「下次投递前需先按 Ctrl+C 清行」标记。
public enum PendingLineClearStore {
  public static let defaultTTL: TimeInterval = 600 // 10 分钟
  public static var defaultDir: String { HaiyinPaths.pendingClearDir }

  public struct Entry: Codable, Equatable, Sendable {
    public var paneId: String
    public var createdAt: String
    public var createdAtEpoch: Double
    public var expiresAtEpoch: Double

    public init(paneId: String, createdAt: String, createdAtEpoch: Double, expiresAtEpoch: Double) {
      self.paneId = paneId
      self.createdAt = createdAt
      self.createdAtEpoch = createdAtEpoch
      self.expiresAtEpoch = expiresAtEpoch
    }
  }

  public static func filePath(for paneId: String, dir: String = defaultDir) -> String {
    dir + "/" + HaiyinPaths.sanitizeFileName(paneId) + ".json"
  }

  /// 为指定分屏写入带过期时间的待清行标记（原子替换，并顺带清理目录下已过期的旧标记）。
  public static func mark(
    paneId: String,
    ttl: TimeInterval = defaultTTL,
    dir: String = defaultDir,
    now: Date = Date()
  ) {
    let clean = paneId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !clean.isEmpty else { return }
    let nowEpoch = now.timeIntervalSince1970
    let entry = Entry(
      paneId: clean,
      createdAt: HaiyinTime.iso(now),
      createdAtEpoch: nowEpoch,
      expiresAtEpoch: nowEpoch + max(1, ttl)
    )
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    if let data = try? encoder.encode(entry) {
      try? HaiyinPaths.atomicWrite(data, to: filePath(for: clean, dir: dir))
    }
    pruneExpired(dir: dir, now: now)
  }

  /// 原子消费该分屏的待清行标记：存在且未过期返回 `true`，否则返回 `false`。
  /// 通过 POSIX `rename` 抢占临时文件，确保同一标记最多只被消费一次（即使并发调用）。
  @discardableResult
  public static func consume(
    paneId: String,
    dir: String = defaultDir,
    now: Date = Date()
  ) -> Bool {
    let clean = paneId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !clean.isEmpty else { return false }
    let path = filePath(for: clean, dir: dir)
    let claimingPath = path + ".consuming-\(UUID().uuidString.prefix(8))"
    guard rename(path, claimingPath) == 0 else {
      return false
    }
    defer { _ = unlink(claimingPath) }
    guard let data = FileManager.default.contents(atPath: claimingPath),
          let entry = try? JSONDecoder().decode(Entry.self, from: data) else {
      return false
    }
    return entry.expiresAtEpoch >= now.timeIntervalSince1970
  }

  /// 仅检查当前是否存在未过期的待清行标记（不消费，供单测验证）。
  public static func hasValidMark(
    paneId: String,
    dir: String = defaultDir,
    now: Date = Date()
  ) -> Bool {
    let clean = paneId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !clean.isEmpty else { return false }
    let path = filePath(for: clean, dir: dir)
    guard let data = FileManager.default.contents(atPath: path),
          let entry = try? JSONDecoder().decode(Entry.self, from: data) else {
      return false
    }
    return entry.expiresAtEpoch >= now.timeIntervalSince1970
  }

  /// 清除指定分屏的待清行标记。
  public static func clear(paneId: String, dir: String = defaultDir) {
    let clean = paneId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !clean.isEmpty else { return }
    _ = unlink(filePath(for: clean, dir: dir))
  }

  /// 清理目录下已过期的 `.json` 标记文件（静默忽略任何 I/O 异常）。
  public static func pruneExpired(dir: String = defaultDir, now: Date = Date()) {
    let fm = FileManager.default
    guard let names = try? fm.contentsOfDirectory(atPath: dir) else { return }
    let nowEpoch = now.timeIntervalSince1970
    let decoder = JSONDecoder()
    for name in names where name.hasSuffix(".json") && !name.hasPrefix(".") {
      let full = dir + "/" + name
      guard let data = fm.contents(atPath: full),
            let entry = try? decoder.decode(Entry.self, from: data) else {
        continue
      }
      if entry.expiresAtEpoch < nowEpoch {
        _ = unlink(full)
      }
    }
  }
}

/// Claude Code 显式打断后的 3 秒只读探查协调器：
/// - 仅在用户显式触发打断后的 3 秒窗口内每 250ms 探查一次 `ClaudeInterruptProbe`；
/// - 命中 `.interrupted`：立刻复位状态为 `idle`（不标清行）；
/// - 命中 `.output`：Claude 没被打断或已开始输出，立刻停止探查、不动状态；
/// - 满 3 秒仍为 `.unknown` 且状态仍卡在未更新的 `.working`：复位为 `idle`，同时写入 `pending-clear` 标记；
/// - 若 3 秒内有任何更新的合法 hook 事件，立刻停止探查、绝不覆写。
public final class ClaudeInterruptWatch: @unchecked Sendable {
  public static let shared = ClaudeInterruptWatch()

  public static let defaultWindowDuration: TimeInterval = 3.0
  public static let defaultPollInterval: TimeInterval = 0.25

  /// 单次探查结果（供单测精确断言）
  public enum Resolution: String, Equatable, Sendable {
    case cancelled
    case supersededByHook
    case outputDetected
    case interruptedReset
    case retractedResetAndMarkedClear
    case notWorking
  }

  /// 发 Esc 前预先捕获的探查上下文（确保 baseline 与 hook 基准时间戳早于 Esc 发出）
  public struct Prepared: Sendable {
    public let paneId: String
    public let sessionFile: String
    public let sessionId: String?
    public let cwd: String?
    public let probe: ClaudeInterruptProbe
    public let baselineHookEpoch: Double
    public let hadWorkingHook: Bool
    public let hooksDir: String
    public let pendingClearDir: String

    public init(
      paneId: String,
      sessionFile: String,
      sessionId: String?,
      cwd: String?,
      probe: ClaudeInterruptProbe,
      baselineHookEpoch: Double,
      hadWorkingHook: Bool,
      hooksDir: String,
      pendingClearDir: String
    ) {
      self.paneId = paneId
      self.sessionFile = sessionFile
      self.sessionId = sessionId
      self.cwd = cwd
      self.probe = probe
      self.baselineHookEpoch = baselineHookEpoch
      self.hadWorkingHook = hadWorkingHook
      self.hooksDir = hooksDir
      self.pendingClearDir = pendingClearDir
    }
  }

  private final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    func cancel() { lock.withLock { cancelled = true } }
    var isCancelled: Bool { lock.withLock { cancelled } }
  }

  private let lock = NSLock()
  private var activeByPane: [String: CancelFlag] = [:]
  private let queue = DispatchQueue(label: "haiyin.claude.interrupt.watch", attributes: .concurrent)

  public init() {}

  /// 在发送 `Esc` 之前调用：记录会话文件基准长度与当前分屏最新 hook 时间戳。
  public static func prepare(
    paneId: String,
    sessionFile: String,
    sessionId: String? = nil,
    cwd: String? = nil,
    hooksDir: String = HaiyinPaths.hooksDir,
    pendingClearDir: String = PendingLineClearStore.defaultDir
  ) -> Prepared {
    let probe = ClaudeInterruptProbe(sessionFile: sessionFile)
    let states = HookStore().loadStates(hooksDir: hooksDir)
    let latest = HookStore.matchRecord(
      paneId: paneId,
      tool: .claude,
      processStartDate: nil,
      boundSessionId: sessionId,
      in: states
    )
    return Prepared(
      paneId: paneId,
      sessionFile: sessionFile,
      sessionId: sessionId ?? latest?.sessionId,
      cwd: cwd ?? latest?.cwd,
      probe: probe,
      baselineHookEpoch: latest?.updatedAtEpoch ?? 0,
      hadWorkingHook: latest?.state == .working,
      hooksDir: hooksDir,
      pendingClearDir: pendingClearDir
    )
  }

  /// 在后台启动探查：对同一 `paneId` 自动取消前一次尚未结束的探查，绝不阻塞调用线程。
  public func start(
    _ prepared: Prepared,
    windowDuration: TimeInterval = defaultWindowDuration,
    pollInterval: TimeInterval = defaultPollInterval,
    onComplete: (@Sendable (Resolution) -> Void)? = nil
  ) {
    let flag = CancelFlag()
    lock.withLock {
      activeByPane[prepared.paneId]?.cancel()
      activeByPane[prepared.paneId] = flag
    }

    queue.async { [weak self] in
      let result = Self.runSync(
        prepared,
        windowDuration: windowDuration,
        pollInterval: pollInterval,
        isCancelled: { flag.isCancelled }
      )
      self?.lock.withLock {
        if self?.activeByPane[prepared.paneId] === flag {
          self?.activeByPane.removeValue(forKey: prepared.paneId)
        }
      }
      onComplete?(result)
    }
  }

  /// 取消指定分屏正在进行的探查
  public func cancel(paneId: String) {
    lock.withLock {
      activeByPane.removeValue(forKey: paneId)?.cancel()
    }
  }

  /// 同步执行一次完整的探查周期（便于单测注入短周期与时钟、零等待确定性测试）。
  @discardableResult
  public static func runSync(
    _ prepared: Prepared,
    windowDuration: TimeInterval = defaultWindowDuration,
    pollInterval: TimeInterval = defaultPollInterval,
    isCancelled: () -> Bool = { false },
    sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
    now: () -> Date = { Date() }
  ) -> Resolution {
    guard prepared.hadWorkingHook else {
      return .notWorking
    }
    let start = now()
    let deadline = start.addingTimeInterval(max(0, windowDuration))
    let step = max(0.01, pollInterval)

    while true {
      if isCancelled() { return .cancelled }

      if !isStillOriginalWorkingHook(prepared) {
        return .supersededByHook
      }

      switch prepared.probe.check() {
      case .interrupted:
        let reset = HookStore.recordUserInterruptReset(
          tool: .claude,
          paneId: prepared.paneId,
          sessionId: prepared.sessionId,
          cwd: prepared.cwd,
          transcriptPath: prepared.sessionFile,
          notAfterEpoch: prepared.baselineHookEpoch,
          hooksDir: prepared.hooksDir,
          now: now()
        )
        return reset != nil ? .interruptedReset : .supersededByHook

      case .output:
        return .outputDetected

      case .unknown:
        let remaining = deadline.timeIntervalSince(now())
        if remaining <= 0 {
          break
        }
        sleep(min(step, remaining))
        continue
      }
      break
    }

    if isCancelled() { return .cancelled }

    // 满 3 秒仍为 .unknown：仅当 hook 仍停留在未更新的 .working 时复位为 idle 并标待清行
    guard let _ = HookStore.recordUserInterruptReset(
      tool: .claude,
      paneId: prepared.paneId,
      sessionId: prepared.sessionId,
      cwd: prepared.cwd,
      transcriptPath: prepared.sessionFile,
      notAfterEpoch: prepared.baselineHookEpoch,
      hooksDir: prepared.hooksDir,
      now: now()
    ) else {
      return .supersededByHook
    }
    PendingLineClearStore.mark(
      paneId: prepared.paneId,
      dir: prepared.pendingClearDir,
      now: now()
    )
    return .retractedResetAndMarkedClear
  }

  private static func isStillOriginalWorkingHook(_ prepared: Prepared) -> Bool {
    let states = HookStore().loadStates(hooksDir: prepared.hooksDir)
    guard let latest = HookStore.matchRecord(
      paneId: prepared.paneId,
      tool: .claude,
      processStartDate: nil,
      boundSessionId: prepared.sessionId,
      in: states
    ) else {
      return false
    }
    return latest.state == .working && latest.updatedAtEpoch <= prepared.baselineHookEpoch
  }
}
