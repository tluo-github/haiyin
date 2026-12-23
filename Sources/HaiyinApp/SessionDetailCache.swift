import Foundation
import HaiyinCore

/// 单会话详情的内存缓存快照：保留聊天时间线与最近一次算出的附属信息。
struct SessionDetailSnapshot {
  var timeline: SessionReader.Page
  var images: [String] = []
  var docs: [SessionDoc] = []
  var walkthrough: String? = nil
  var stats: SessionStats? = nil
  var steps: AgentStepPlan? = nil
  var lastLoadedMtime: Date? = nil
  /// 上次完整算完附属信息对应的文件 mtime（用于切回时判断是否仍需补算附属信息）
  var extrasMtime: Date? = nil
  var hasLoadedExtras: Bool = false
}

/// 附属信息增量补丁：每项算完立刻各自补到界面和缓存。
enum SessionExtrasPatch {
  case walkthrough(String?)
  case stats(SessionStats)
  case steps(AgentStepPlan?)
  case images([String])
  case docs([SessionDoc])
}

/// 内存里保留最近看过的会话详情（按会话文件路径隔离、LRU 淘汰，默认上限 6）。
@MainActor
final class SessionDetailCache {
  static let shared = SessionDetailCache()
  nonisolated static let defaultCapacity = 6
  nonisolated static let defaultMaxTimelineItems = 200

  let capacity: Int
  let maxTimelineItems: Int

  private var entries: [String: SessionDetailSnapshot] = [:]
  /// 最近使用顺序：头部最旧，尾部最新
  private var order: [String] = []

  init(capacity: Int = defaultCapacity, maxTimelineItems: Int = defaultMaxTimelineItems) {
    self.capacity = max(1, capacity)
    self.maxTimelineItems = max(1, maxTimelineItems)
  }

  /// 查看缓存但不改 LRU 顺序（用于 View.init 零副作用恢复首帧）
  func peek(_ file: String) -> SessionDetailSnapshot? {
    entries[file]
  }

  /// 读取缓存并提升为最近使用
  func get(_ file: String) -> SessionDetailSnapshot? {
    guard let snap = entries[file] else { return nil }
    touch(file)
    return snap
  }

  /// 写入完整快照（超长时自动裁剪头部并同步推进 Page.start）
  func store(_ snapshot: SessionDetailSnapshot, for file: String) {
    var trimmed = snapshot
    trimmed.timeline = trimmed.timeline.trimmedToTail(maxItems: maxTimelineItems)
    entries[file] = trimmed
    touch(file)
    evictIfNeeded()
  }

  /// 更新聊天时间线（保留该会话已缓存的附属信息，切回/刷新时不闪空）
  func updateTimeline(_ page: SessionReader.Page, mtime: Date?, for file: String) {
    let trimmed = page.trimmedToTail(maxItems: maxTimelineItems)
    if var existing = entries[file] {
      existing.timeline = trimmed
      existing.lastLoadedMtime = mtime
      entries[file] = existing
    } else {
      entries[file] = SessionDetailSnapshot(timeline: trimmed, lastLoadedMtime: mtime)
    }
    touch(file)
    evictIfNeeded()
  }

  /// 单项附属信息算完后回写缓存（按 file 隔离；不改变 LRU 顺序，避免后台旧任务挤掉当前会话）
  func applyExtrasPatch(_ patch: SessionExtrasPatch, for file: String) {
    guard var existing = entries[file] else { return }
    switch patch {
    case .walkthrough(let value): existing.walkthrough = value
    case .stats(let value): existing.stats = value
    case .steps(let value): existing.steps = value
    case .images(let value): existing.images = value
    case .docs(let value): existing.docs = value
    }
    entries[file] = existing
  }

  /// 标记该会话一整轮附属信息已完成，记录对应文件 mtime
  func markExtrasLoaded(mtime: Date?, for file: String) {
    guard var existing = entries[file] else { return }
    existing.extrasMtime = mtime
    existing.hasLoadedExtras = true
    entries[file] = existing
  }

  func remove(_ file: String) {
    entries.removeValue(forKey: file)
    order.removeAll { $0 == file }
  }

  func removeAll() {
    entries.removeAll()
    order.removeAll()
  }

  var count: Int { entries.count }
  var keysInLRUOrder: [String] { order }

  private func touch(_ file: String) {
    order.removeAll { $0 == file }
    order.append(file)
  }

  private func evictIfNeeded() {
    while order.count > capacity {
      let oldest = order.removeFirst()
      entries.removeValue(forKey: oldest)
    }
  }
}

/// 单会话附属信息调度器：
/// 1. 同一会话同时最多只有一轮附属信息在算；计算期间收到新变化时合并成一次待补，算完后再补跑一次；
/// 2. 切换会话或取消时递增 generation，前一个会话晚到的任何结果全部丢弃，不会污染后一个会话。
@MainActor
final class SessionExtrasScheduler {
  struct Request {
    let session: SessionRef
    let baseDir: String
    let mtime: Date?
    let timelineItems: [TimelineItem]
  }

  typealias Deliver = @MainActor (SessionExtrasPatch) -> Void
  typealias Runner = (Request, @escaping Deliver) async -> Void

  private(set) var activeFile: String?
  private(set) var generation: UInt64 = 0
  private(set) var isRunning = false
  private var pending: Request?
  private var currentTask: Task<Void, Never>?
  private var onPatch: (@MainActor (String, SessionExtrasPatch) -> Void)?
  private var onComplete: (@MainActor (String, Date?) -> Void)?
  private let runner: Runner

  init(runner: @escaping Runner = SessionExtrasScheduler.defaultRunner) {
    self.runner = runner
  }

  func configure(
    onPatch: @escaping @MainActor (String, SessionExtrasPatch) -> Void,
    onComplete: (@MainActor (String, Date?) -> Void)? = nil
  ) {
    self.onPatch = onPatch
    self.onComplete = onComplete
  }

  /// 切换到目标会话：取消旧任务、递增 generation，丢弃所有晚到结果，并返回本轮激活令牌供退出清理比对
  @discardableResult
  func activate(file: String?) -> UInt64 {
    activeFile = file
    generation &+= 1
    pending = nil
    isRunning = false
    currentTask?.cancel()
    currentTask = nil
    return generation
  }

  /// 仅当当前仍处于指定激活令牌时才取消（避免旧 `.task` 退出 `defer` 误杀新会话的调度器）
  func cancel(generation token: UInt64) {
    guard generation == token else { return }
    cancel()
  }

  /// 停止并丢弃所有进行中与晚到的回调
  func cancel() {
    activeFile = nil
    generation &+= 1
    pending = nil
    isRunning = false
    currentTask?.cancel()
    currentTask = nil
  }

  /// 触发当前活跃会话的附属信息计算；若已在算则只记最新一笔，算完后再补一次
  func schedule(_ request: Request) {
    guard request.session.file == activeFile else { return }
    if isRunning {
      pending = request
      return
    }
    start(request)
  }

  private func start(_ request: Request) {
    isRunning = true
    pending = nil
    let expectedGen = generation
    let expectedFile = request.session.file
    let run = runner

    currentTask = Task { @MainActor [weak self] in
      await run(request) { [weak self] patch in
        guard let self,
              self.generation == expectedGen,
              self.activeFile == expectedFile else { return }
        self.onPatch?(expectedFile, patch)
      }
      guard let self,
            self.generation == expectedGen,
            self.activeFile == expectedFile else { return }
      self.onComplete?(expectedFile, request.mtime)
      self.isRunning = false
      self.currentTask = nil
      if let next = self.pending, next.session.file == expectedFile {
        self.pending = nil
        self.start(next)
      }
    }
  }

  /// 默认附属信息计算：walkthrough / stats / steps / (images → docs) 各自独立后台跑，算完立刻补上。
  /// images 与 docs 共用 SessionPathIndex，放同一子任务串行避免并发重复扫整份大文件。
  nonisolated static func defaultRunner(_ request: Request, deliver: @escaping Deliver) async {
    let session = request.session
    let baseDir = request.baseDir
    let items = request.timelineItems

    await withTaskGroup(of: Void.self) { group in
      group.addTask(priority: .utility) {
        guard !Task.isCancelled else { return }
        let value = SessionReader.walkthrough(session)
        guard !Task.isCancelled else { return }
        await deliver(.walkthrough(value))
      }

      group.addTask(priority: .utility) {
        guard !Task.isCancelled else { return }
        let value = SessionReader.stats(session)
        guard !Task.isCancelled else { return }
        await deliver(.stats(value))
      }

      group.addTask(priority: .utility) {
        guard !Task.isCancelled else { return }
        let stepTool = AITool(rawValue: session.tool) ?? .unknown
        let value = SessionStepParser.plan(tool: stepTool, file: session.file)
        guard !Task.isCancelled else { return }
        await deliver(.steps(value))
      }

      group.addTask(priority: .utility) {
        guard !Task.isCancelled else { return }
        let imgs = SessionReader.images(session, timeline: items)
        guard !Task.isCancelled else { return }
        await deliver(.images(imgs))

        let mdDocs = SessionReader.docs(session, baseDir: baseDir, timeline: items)
        guard !Task.isCancelled else { return }
        await deliver(.docs(mdDocs))
      }
    }
  }
}
