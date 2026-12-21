import Darwin
import Foundation

/// MQ 高效阻塞等待器：
/// - 基于 `DispatchSource` 监听 Topic 目录与 `log.jsonl` 的文件系统变更，毫秒级唤醒；
/// - 命中 `urgent` 事件立即返回；纯 `normal` 事件等待短防抖窗口（默认 300ms）合并同批后返回（窗口内若来 `urgent` 立即提前结束）；
/// - 兼顾租约超时自动重领唤醒与可选进程存活巡检（发现在线成员进程异常退出时补发 `state: off`）。
public final class MQWaiter {
  private struct Watch {
    let device: Int32
    let inode: UInt64
    let source: DispatchSourceFileSystemObject
  }

  public let store: MQStore
  public let topic: String

  /// `wait` / `watch` 默认跳过的事件类型：`input`（站长直发给某成员的原文）归该成员 Stop 补推的消费者管
  public static let defaultSkipKinds: Set<MQEventKind> = [.input]

  private var watches: [String: Watch] = [:]
  private let wake = DispatchSemaphore(value: 0)
  private let queue = DispatchQueue(label: "local.luotao.haiyin.mq.waiter")

  public init(store: MQStore = .shared, topic: String = MQStore.defaultTopic) {
    self.store = store
    self.topic = topic
  }

  deinit {
    stopWatching()
  }

  public func stopWatching() {
    for watch in watches.values {
      watch.source.cancel()
    }
    watches.removeAll()
  }

  /// 刷新文件监听句柄：同时盯 Topic 目录、`log.jsonl` 与待发 `done` 暂存目录。
  private func refreshWatches() {
    let dir = store.topicDir(topic)
    let log = store.topicLogPath(topic)
    let pendingDir = store.pendingDoneDir(topic)
    try? HaiyinPaths.ensureDir(dir)
    try? HaiyinPaths.ensureDir(pendingDir)

    let desired = [dir, log, pendingDir]
    for path in desired {
      var info = stat()
      guard stat(path, &info) == 0 else {
        watches.removeValue(forKey: path)?.source.cancel()
        continue
      }
      if let old = watches[path], old.device == info.st_dev, old.inode == info.st_ino {
        continue
      }
      watches.removeValue(forKey: path)?.source.cancel()
      let fd = open(path, O_EVTONLY | O_CLOEXEC)
      guard fd >= 0 else { continue }
      guard fstat(fd, &info) == 0 else {
        close(fd)
        continue
      }
      let source = DispatchSource.makeFileSystemObjectSource(
        fileDescriptor: fd,
        eventMask: [.write, .extend, .delete, .rename, .revoke],
        queue: queue
      )
      source.setEventHandler { [wake] in wake.signal() }
      source.setCancelHandler { close(fd) }
      source.setRegistrationHandler { [wake] in wake.signal() }
      watches[path] = Watch(device: info.st_dev, inode: info.st_ino, source: source)
      source.activate()
    }
  }

  private func drainSignals() {
    while wake.wait(timeout: .now()) == .success {}
  }

  /// 阻塞等待下一批匹配事件：
  /// - `timeoutSeconds` <= 0 表示永不超时（供 `mq watch` 循环使用）；
  /// - 命中 `urgent` 立刻返回；否则等待 `batchMs` 合并同批事件；
  /// - 超时返回空数组 `[]`。
  public func waitForEvents(
    consumerId: String,
    matchTargets: [String],
    limit: Int = 20,
    leaseSeconds: Int = MQStore.defaultLeaseSeconds,
    timeoutSeconds: TimeInterval = 1800,
    batchMs: Int = 300,
    livenessInterval: TimeInterval? = nil,
    livenessCheck: (() -> Void)? = nil,
    kinds: Set<MQEventKind>? = nil,
    skipKinds: Set<MQEventKind> = MQWaiter.defaultSkipKinds
  ) throws -> [MQEvent] {
    let startTime = Date()
    let overallDeadline: Date? = timeoutSeconds > 0 ? startTime.addingTimeInterval(timeoutSeconds) : nil
    var lastLiveness = startTime
    // 显式要领的类型不再跳过（如 --kind input）
    let effectiveSkip = skipKinds.subtracting(kinds ?? [])

    refreshWatches()

    while true {
      let now = Date()
      var claimed = try store.claim(
        topic: topic,
        consumerId: consumerId,
        matchTargets: matchTargets,
        kinds: kinds,
        skipKinds: effectiveSkip,
        limit: limit,
        leaseSeconds: leaseSeconds,
        now: now
      )

      if !claimed.isEmpty {
        let hasUrgent = claimed.contains { $0.priority == .urgent }
        if hasUrgent || batchMs <= 0 || claimed.count >= limit {
          return claimed
        }

        // 仅收到 normal 事件：进入短防抖合并窗口，若期间有 urgent 到达立即提前返回
        let batchDuration = TimeInterval(batchMs) / 1000.0
        var batchEnd = Date().addingTimeInterval(batchDuration)
        if let overallDeadline, overallDeadline < batchEnd {
          batchEnd = overallDeadline
        }

        while true {
          let remain = batchEnd.timeIntervalSinceNow
          if remain <= 0 { break }
          _ = wake.wait(timeout: .now() + remain)
          drainSignals()
          refreshWatches()

          let extraLimit = max(0, limit - claimed.count)
          if extraLimit == 0 { break }
          let more = try store.claim(
            topic: topic,
            consumerId: consumerId,
            matchTargets: matchTargets,
            kinds: kinds,
            skipKinds: effectiveSkip,
            limit: extraLimit,
            leaseSeconds: leaseSeconds,
            now: Date()
          )
          if !more.isEmpty {
            claimed.append(contentsOf: more)
            if more.contains(where: { $0.priority == .urgent }) || claimed.count >= limit {
              break
            }
          }
        }
        return claimed
      }

      // 若已超时直接返回空数组
      if let overallDeadline, Date() >= overallDeadline {
        return []
      }

      // 进程存活巡检（可选）
      if let interval = livenessInterval, interval > 0, let check = livenessCheck {
        if Date().timeIntervalSince(lastLiveness) >= interval {
          lastLiveness = Date()
          check()
          // 巡检可能刚刚补发了 state: off 事件，立刻回圈再 claim 一次
          continue
        }
      }

      // 计算下次唤醒上限：整体超时、最早 inflight 租约过期、最早待发 done 到期、下次存活巡检、兜底 1 秒
      var sleepSec: TimeInterval = 1.0
      if let overallDeadline {
        sleepSec = min(sleepSec, max(0.01, overallDeadline.timeIntervalSinceNow))
      }
      if let leaseExpiry = store.nextLeaseExpiry(topic: topic, consumerId: consumerId) {
        let untilExpiry = leaseExpiry.timeIntervalSinceNow
        if untilExpiry <= 0 {
          continue
        }
        sleepSec = min(sleepSec, max(0.01, untilExpiry))
      }
      if let pendingDue = store.nextPendingDoneDueDate(topic: topic) {
        let untilDue = pendingDue.timeIntervalSinceNow
        if untilDue <= 0 {
          continue
        }
        sleepSec = min(sleepSec, max(0.01, untilDue))
      }
      if let interval = livenessInterval, interval > 0, livenessCheck != nil {
        let untilLiveness = interval - Date().timeIntervalSince(lastLiveness)
        sleepSec = min(sleepSec, max(0.05, untilLiveness))
      }

      _ = wake.wait(timeout: .now() + sleepSec)
      drainSignals()
      refreshWatches()
    }
  }
}

/// 进程存活巡检器：对比已在线成员与内核 AI 进程表，发现无 `SessionEnd` 异常退出时补发 `state: off` 到 `event` Topic。
public final class MQLivenessMonitor {
  private struct ActiveMember {
    var id: String
    var name: String
    var project: String?
    var tool: AITool
    var role: CollabRole
    var dispatched: Bool
  }

  private let store: MQStore
  private let topic: String
  private let hooksDir: String
  private let membersProvider: () -> [MemberRecord]
  private let liveProcessesProvider: () -> [String: RunningProcess]
  private let hookStore = HookStore()

  private var activePanes: [String: ActiveMember] = [:]
  private var notifiedOfflinePanes: Set<String> = []

  public init(
    store: MQStore = .shared,
    topic: String = MQStore.defaultTopic,
    hooksDir: String = HaiyinPaths.hooksDir,
    membersProvider: @escaping () -> [MemberRecord] = { MemberStore.load() },
    liveProcessesProvider: @escaping () -> [String: RunningProcess] = { ProcessScanner.liveAIProcessesBySessionId() }
  ) {
    self.store = store
    self.topic = topic
    self.hooksDir = hooksDir
    self.membersProvider = membersProvider
    self.liveProcessesProvider = liveProcessesProvider
    seedActivePanes()
  }

  private func seedActivePanes() {
    let members = membersProvider()
    let live = liveProcessesProvider()
    let hooks = hookStore.loadStates(hooksDir: hooksDir)

    for rec in hooks where rec.state != .off {
      guard let paneId = rec.paneId, !paneId.isEmpty else { continue }
      guard live[paneId] != nil else { continue }
      let m = resolveMember(paneId: paneId, tool: rec.tool, cwd: rec.cwd, members: members)
      activePanes[paneId] = m
    }
    for m in members where m.tool != .unknown {
      guard let paneId = m.sessionId, !paneId.isEmpty, live[paneId] != nil else { continue }
      activePanes[paneId] = ActiveMember(
        id: m.id,
        name: m.name,
        project: m.project,
        tool: m.tool,
        role: m.role,
        dispatched: MQHookBridge.isDispatched(m)
      )
    }
  }

  /// 执行一次轻量巡检，返回本次新补发的 `state: off` 事件列表。
  @discardableResult
  public func checkOnce(now: Date = Date()) -> [MQEvent] {
    let members = membersProvider()
    let live = liveProcessesProvider()
    let hooks = hookStore.loadStates(hooksDir: hooksDir)

    // 先把当前活跃成员纳入观察表
    for rec in hooks where rec.state != .off {
      guard let paneId = rec.paneId, !paneId.isEmpty, live[paneId] != nil else { continue }
      activePanes[paneId] = resolveMember(paneId: paneId, tool: rec.tool, cwd: rec.cwd, members: members)
      notifiedOfflinePanes.remove(paneId)
    }
    for m in members where m.tool != .unknown {
      guard let paneId = m.sessionId, !paneId.isEmpty, live[paneId] != nil else { continue }
      activePanes[paneId] = ActiveMember(
        id: m.id,
        name: m.name,
        project: m.project,
        tool: m.tool,
        role: m.role,
        dispatched: MQHookBridge.isDispatched(m)
      )
      notifiedOfflinePanes.remove(paneId)
    }

    // 已经通过 hook 上报 SessionEnd(off) 的分屏直接移出观察表
    let latestHookByPane = Dictionary(grouping: hooks.compactMap { rec -> (String, HookStateRecord)? in
      guard let pid = rec.paneId, !pid.isEmpty else { return nil }
      return (pid, rec)
    }, by: \.0).compactMapValues { list in
      list.max(by: { $0.1.updatedAtEpoch < $1.1.updatedAtEpoch })?.1
    }

    var published: [MQEvent] = []
    var toRemove: [String] = []

    for (paneId, member) in activePanes {
      if live[paneId] != nil { continue }
      toRemove.append(paneId)
      if !member.dispatched { continue }
      if latestHookByPane[paneId]?.state == .off { continue }
      guard notifiedOfflinePanes.insert(paneId).inserted else { continue }

      var targets = ["role:brain"]
      if let proj = member.project, !proj.isEmpty {
        targets.append("brain:\(proj)")
      }
      var payload: [String: String] = [
        "agentId": member.id,
        "agentName": member.name,
        "tool": member.tool.rawValue,
        "state": SessionState.off.rawValue,
        "paneId": paneId,
        "source": "liveness",
      ]
      if let proj = member.project, !proj.isEmpty {
        payload["project"] = proj
      }

      let input = MQEventInput(
        kind: .state,
        priority: .normal,
        from: member.id,
        to: targets,
        project: member.project,
        summary: "\(member.id) 进程已退出（off）",
        payload: payload,
        dedupeKey: "liveness-off:\(member.id):\(paneId):\(Int(now.timeIntervalSince1970 / 60))",
        ts: HaiyinTime.iso(now)
      )
      if let ev = try? store.publish(topic: topic, eventInput: input) {
        published.append(ev)
      }
    }

    for paneId in toRemove {
      activePanes.removeValue(forKey: paneId)
    }
    return published
  }

  private func resolveMember(paneId: String, tool: AITool, cwd: String?, members: [MemberRecord]) -> ActiveMember {
    if let hit = members.first(where: { $0.sessionId == paneId }) {
      return ActiveMember(
        id: hit.id,
        name: hit.name,
        project: hit.project,
        tool: tool == .unknown ? hit.tool : tool,
        role: hit.role,
        dispatched: MQHookBridge.isDispatched(hit)
      )
    }
    let fallbackId = "pane-\(paneId.prefix(8).lowercased())"
    let project = cwd.flatMap { $0.isEmpty ? nil : MemberStore.inferProjectName(path: $0) }
    return ActiveMember(
      id: fallbackId,
      name: fallbackId,
      project: (project?.isEmpty == false) ? project : nil,
      tool: tool,
      role: .none,
      dispatched: false
    )
  }
}
