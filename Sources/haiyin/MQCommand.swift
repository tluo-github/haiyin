import Darwin
import Foundation
import HaiyinCore

/// `haiyin mq` 命令入口：本地零丢事件消息队列（统一 `event` Topic，通吃 Claude Code / agy / Codex）。
enum MQCommand {

  static func run(_ args: [String]) -> Int32 {
    guard let sub = args.first else {
      if let text = HaiyinHelp.detail(for: "mq") { print(text) }
      return 0
    }
    let rest = Array(args.dropFirst())

    do {
      switch sub {
      case "pub":
        try handlePub(rest)
      case "live":
        try handleLive(rest)
      case "wait":
        try handleWait(rest)
      case "watch":
        try handleWatch(rest)
      case "pull":
        try handlePull(rest)
      case "ack":
        try handleAck(rest)
      case "status":
        try handleStatus(rest)
      default:
        writeErr("未知 mq 子命令：\(sub)\n运行 haiyin mq -h 查看用法。")
        return 1
      }
      return 0
    } catch let err as HaiyinError {
      writeErr(err.localizedDescription)
      return 1
    } catch let err as POSIXError where err.code == .EPIPE {
      return 0
    } catch {
      writeErr("mq \(sub) 失败：\(error.localizedDescription)")
      return 1
    }
  }

  // MARK: - pub

  private static func handlePub(_ args: [String]) throws {
    let parsed = try parseOptions(
      args,
      valueFlags: ["--topic", "--kind", "--to", "--priority", "--project", "--room", "--from", "--file", "--dedupe"],
      boolFlags: ["--json"]
    )
    let topic = parsed.values["--topic"] ?? MQStore.defaultTopic
    guard let rawKind = parsed.values["--kind"],
          let kind = MQEventKind(rawValue: rawKind.lowercased()) else {
      throw HaiyinError.invalidArgument("请用 --kind 指定事件类型（mention / state / ask / live / system / input）")
    }
    guard let rawTo = parsed.values["--to"] else {
      throw HaiyinError.invalidArgument("请用 --to 指定目标（逗号分隔，例如 --to role:brain,agy-haiyin-brain）")
    }
    let targets = splitCSV(rawTo)
    guard !targets.isEmpty else {
      throw HaiyinError.invalidArgument("--to 目标不能为空")
    }
    let priority: MQPriority
    if let rawPriority = parsed.values["--priority"] {
      guard let p = MQPriority(rawValue: rawPriority.lowercased()) else {
        throw HaiyinError.invalidArgument("--priority 仅支持 urgent 或 normal")
      }
      priority = p
    } else {
      priority = .normal
    }
    let summary = parsed.positionals.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    guard !summary.isEmpty else {
      throw HaiyinError.invalidArgument("请提供事件摘要\n用法：haiyin mq pub --kind <mention|state|ask|live|system|input> --to <目标,...> \"<摘要>\"")
    }

    let from = parsed.values["--from"]?.trimmingCharacters(in: .whitespacesAndNewlines)
    let effectiveFrom = (from?.isEmpty == false) ? from! : "haiyin"
    let file = parsed.values["--file"].map { HaiyinPaths.expand($0) }

    let event = try MQStore.shared.publish(
      topic: topic,
      eventInput: MQEventInput(
        kind: kind,
        priority: priority,
        from: effectiveFrom,
        to: targets,
        project: parsed.values["--project"],
        room: parsed.values["--room"],
        summary: summary,
        file: file,
        dedupeKey: parsed.values["--dedupe"]
      )
    )

    if parsed.flags.contains("--json") {
      try printPrettyJSON(event)
    } else {
      print("已发布 [\(event.topic) #\(event.seq) | \(event.kind.rawValue) | \(event.priority.rawValue)] -> \(event.to.joined(separator: ","))：\(event.summary)")
    }
  }

  // MARK: - live（工人一键开工报到，同步落盘 ~/.haiyin/mq/live/<memberId>.json）

  private static func handleLive(_ args: [String]) throws {
    let parsed = try parseOptions(
      args,
      valueFlags: ["--member", "--project", "--detail", "--state", "--tool"],
      boolFlags: ["--json"]
    )
    let now = Date()
    let env = ProcessInfo.processInfo.environment
    let cwd = FileManager.default.currentDirectoryPath
    let members = MemberStore.load()
    let envPaneId = ITermBridge.currentSessionIdFromEnv(env)

    let explicitMember = parsed.values["--member"]?.trimmingCharacters(in: .whitespacesAndNewlines)
    let matchedMember: MemberRecord?
    let memberId: String

    if let explicit = explicitMember, !explicit.isEmpty {
      let low = explicit.lowercased()
      matchedMember = members.first(where: { $0.id.lowercased() == low || $0.name.lowercased() == low })
      memberId = matchedMember?.id ?? explicit
    } else if let sid = envPaneId, !sid.isEmpty,
              let byPane = members.first(where: { $0.sessionId == sid }) {
      matchedMember = byPane
      memberId = byPane.id
    } else if let byCwd = matchMemberByCwd(cwd: cwd, envPaneId: envPaneId, members: members) {
      matchedMember = byCwd
      memberId = byCwd.id
    } else {
      matchedMember = nil
      let folder = URL(fileURLWithPath: cwd).lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
      memberId = folder.isEmpty ? "unknown" : folder
    }

    let paneId = envPaneId ?? matchedMember?.sessionId

    var procTool: String?
    var processStartEpoch: Double?
    if let sid = paneId, !sid.isEmpty {
      let liveProcs = ProcessScanner.liveAIProcessesBySessionId()
      if let proc = liveProcs[sid] {
        if proc.tool != .unknown {
          procTool = proc.tool.rawValue
        }
        processStartEpoch = ProcessScanner.startDate(pid: proc.pid)?.timeIntervalSince1970
      }
    }

    let explicitTool = parsed.values["--tool"]?.trimmingCharacters(in: .whitespacesAndNewlines)
    let tool: String? = {
      if let t = explicitTool, !t.isEmpty { return t }
      if let t = procTool, !t.isEmpty { return t }
      if let mTool = matchedMember?.tool, mTool != .unknown { return mTool.rawValue }
      return nil
    }()

    let explicitProject = parsed.values["--project"]?.trimmingCharacters(in: .whitespacesAndNewlines)
    let project: String? = {
      if let p = explicitProject, !p.isEmpty { return p }
      if let p = matchedMember?.project, !p.isEmpty { return p }
      let inferred = MemberStore.inferProjectName(path: cwd)
      return inferred.isEmpty ? nil : inferred
    }()

    let rawDetail = parsed.values["--detail"] ?? (parsed.positionals.isEmpty ? nil : parsed.positionals.joined(separator: " "))
    let detail: String? = rawDetail.flatMap { s in
      let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
      return trimmed.isEmpty ? nil : trimmed
    }

    let explicitState: SessionState?
    if let rawState = parsed.values["--state"]?.trimmingCharacters(in: .whitespacesAndNewlines), !rawState.isEmpty {
      guard let st = SessionState(rawValue: rawState.lowercased()) else {
        throw HaiyinError.invalidArgument("--state 无效：\(rawState)（支持 working / done / waiting / error / idle）")
      }
      explicitState = st
    } else {
      explicitState = nil
    }

    var targets = ["role:brain"]
    if let proj = project, !proj.isEmpty {
      targets.append("brain:\(proj)")
    }

    let ts = HaiyinTime.iso(now)
    let epoch = now.timeIntervalSince1970

    var payload: [String: String] = [
      "memberId": memberId,
      "source": "mq-live",
      "updatedAtEpoch": String(epoch),
    ]
    if let paneId, !paneId.isEmpty { payload["paneId"] = paneId }
    if let tool, !tool.isEmpty { payload["tool"] = tool }
    if let project, !project.isEmpty { payload["project"] = project }
    if let detail, !detail.isEmpty { payload["detail"] = detail }
    if let explicitState { payload["state"] = explicitState.rawValue }
    if let processStartEpoch { payload["processStartEpoch"] = String(processStartEpoch) }

    let summary = detail.map { "\(memberId) 已开工报到：\($0)" } ?? "\(memberId) 已开工报到"

    let event = try MQStore.shared.publish(
      topic: MQStore.defaultTopic,
      eventInput: MQEventInput(
        kind: .live,
        priority: .normal,
        from: memberId,
        to: targets,
        project: project,
        summary: summary,
        payload: payload,
        ts: ts
      )
    )

    let record = MQLiveRecord(
      memberId: memberId,
      paneId: paneId,
      tool: tool,
      project: project,
      detail: detail,
      state: explicitState,
      ts: ts,
      updatedAtEpoch: epoch,
      processStartEpoch: processStartEpoch
    )

    if parsed.flags.contains("--json") {
      struct LivePayload: Codable {
        var event: MQEvent
        var live: MQLiveRecord
      }
      try printPrettyJSON(LivePayload(event: event, live: record))
    } else {
      print("已报到 [\(event.topic) #\(event.seq) | live] \(record.memberId) -> \(event.to.joined(separator: ","))：\(event.summary)")
    }
  }

  private static func matchMemberByCwd(cwd: String, envPaneId: String?, members: [MemberRecord]) -> MemberRecord? {
    let normCwd = WorktreeManager.normalize(cwd)
    let direct = members.filter { !$0.path.isEmpty && WorktreeManager.normalize($0.path) == normCwd }
    if direct.count == 1 { return direct.first }
    if direct.count > 1 {
      if let sid = envPaneId, let hit = direct.first(where: { $0.sessionId == sid }) {
        return hit
      }
      return direct.first(where: { $0.autoNamed != true }) ?? direct.first
    }
    if let repo = WorktreeManager.resolveMainRepo(for: cwd) {
      let root = WorktreeManager.normalize(repo.worktreeRoot)
      let byRoot = members.filter { !$0.path.isEmpty && WorktreeManager.normalize($0.path) == root }
      if byRoot.count == 1 { return byRoot.first }
    }
    return nil
  }

  // MARK: - wait（命中即输出并 exit 0，通吃 agy / Codex / Claude 后台唤醒）

  private static func handleWait(_ args: [String]) throws {
    let parsed = try parseOptions(
      args,
      valueFlags: ["--for", "--consumer", "--topic", "--timeout", "--batch-ms", "--lease", "--interval", "--kind"],
      boolFlags: ["--auto-ack", "--from-now", "--json"]
    )
    let targets = try requireForTargets(parsed.values["--for"])
    let topic = parsed.values["--topic"] ?? MQStore.defaultTopic
    let consumerId = resolveConsumerId(explicit: parsed.values["--consumer"], targets: targets)
    let timeout = try parseInt(parsed.values["--timeout"], flag: "--timeout", default: 1800, min: 1)
    let batchMs = try parseInt(parsed.values["--batch-ms"], flag: "--batch-ms", default: 300, min: 0)
    let lease = try parseInt(parsed.values["--lease"], flag: "--lease", default: MQStore.defaultLeaseSeconds, min: 1)
    let intervalOpt: Int? = try parsed.values["--interval"].map { try parseInt($0, flag: "--interval", default: 45, min: 0) }
    let autoAck = parsed.flags.contains("--auto-ack")
    let fromNow = parsed.flags.contains("--from-now")
    let jsonMode = parsed.flags.contains("--json")
    let (kinds, skipKinds) = try parseKinds(parsed.values["--kind"])

    if fromNow {
      _ = try MQStore.shared.seekToLatest(topic: topic, consumerId: consumerId)
    }

    let livenessInterval: TimeInterval? = intervalOpt.flatMap { $0 > 0 ? TimeInterval($0) : nil }
    let livenessMonitor = livenessInterval != nil ? MQLivenessMonitor(store: .shared, topic: topic) : nil

    let waiter = MQWaiter(store: .shared, topic: topic)
    let events = try waiter.waitForEvents(
      consumerId: consumerId,
      matchTargets: targets,
      limit: 20,
      leaseSeconds: lease,
      timeoutSeconds: TimeInterval(timeout),
      batchMs: batchMs,
      livenessInterval: livenessInterval,
      livenessCheck: livenessMonitor.map { monitor in { _ = monitor.checkOnce() } },
      kinds: kinds,
      skipKinds: skipKinds
    )

    if events.isEmpty {
      if jsonMode {
        struct TimeoutPayload: Codable {
          var event = "timeout"
          var topic: String
          var consumerId: String
          var timeoutSeconds: Int
        }
        try printCompactJSONLine(TimeoutPayload(topic: topic, consumerId: consumerId, timeoutSeconds: timeout))
      } else {
        print("等待超时（已等 \(timeout) 秒，暂无新事件）")
      }
      try flushStdout()
      return
    }

    for ev in events {
      try emitEventLine(ev, jsonMode: jsonMode)
    }
    try flushStdout()

    if autoAck {
      _ = try MQStore.shared.ack(
        topic: topic,
        consumerId: consumerId,
        seqs: events.map(\.seq),
        matchTargets: targets
      )
    }
  }

  // MARK: - watch（流式不退出版本，供 Claude Code Monitor 使用）

  private static func handleWatch(_ args: [String]) throws {
    let parsed = try parseOptions(
      args,
      valueFlags: ["--for", "--consumer", "--topic", "--batch-ms", "--lease", "--interval", "--kind"],
      boolFlags: ["--auto-ack", "--from-now", "--json"]
    )
    let targets = try requireForTargets(parsed.values["--for"])
    let topic = parsed.values["--topic"] ?? MQStore.defaultTopic
    let consumerId = resolveConsumerId(explicit: parsed.values["--consumer"], targets: targets)
    let batchMs = try parseInt(parsed.values["--batch-ms"], flag: "--batch-ms", default: 300, min: 0)
    let lease = try parseInt(parsed.values["--lease"], flag: "--lease", default: MQStore.defaultLeaseSeconds, min: 1)
    let interval = try parseInt(parsed.values["--interval"], flag: "--interval", default: 45, min: 0)
    let autoAck = parsed.flags.contains("--auto-ack")
    let fromNow = parsed.flags.contains("--from-now")
    let jsonMode = parsed.flags.contains("--json")
    let (kinds, skipKinds) = try parseKinds(parsed.values["--kind"])

    if fromNow {
      _ = try MQStore.shared.seekToLatest(topic: topic, consumerId: consumerId)
    }

    let livenessInterval: TimeInterval? = interval > 0 ? TimeInterval(interval) : nil
    let livenessMonitor = livenessInterval != nil ? MQLivenessMonitor(store: .shared, topic: topic) : nil
    let waiter = MQWaiter(store: .shared, topic: topic)

    while true {
      let events = try waiter.waitForEvents(
        consumerId: consumerId,
        matchTargets: targets,
        limit: 20,
        leaseSeconds: lease,
        timeoutSeconds: 0,
        batchMs: batchMs,
        livenessInterval: livenessInterval,
        livenessCheck: livenessMonitor.map { monitor in { _ = monitor.checkOnce() } },
        kinds: kinds,
        skipKinds: skipKinds
      )
      guard !events.isEmpty else { continue }
      for ev in events {
        try emitEventLine(ev, jsonMode: jsonMode)
      }
      try flushStdout()
      if autoAck {
        _ = try MQStore.shared.ack(
          topic: topic,
          consumerId: consumerId,
          seqs: events.map(\.seq),
          matchTargets: targets
        )
      }
    }
  }

  // MARK: - pull（非阻塞一次性拉取）

  private static func handlePull(_ args: [String]) throws {
    let parsed = try parseOptions(
      args,
      valueFlags: ["--for", "--consumer", "--topic", "--limit", "--lease"],
      boolFlags: ["--json"]
    )
    let targets = try requireForTargets(parsed.values["--for"])
    let topic = parsed.values["--topic"] ?? MQStore.defaultTopic
    let consumerId = resolveConsumerId(explicit: parsed.values["--consumer"], targets: targets)
    let limit = try parseInt(parsed.values["--limit"], flag: "--limit", default: 20, min: 1)
    let lease = try parseInt(parsed.values["--lease"], flag: "--lease", default: MQStore.defaultLeaseSeconds, min: 1)

    let events = try MQStore.shared.claim(
      topic: topic,
      consumerId: consumerId,
      matchTargets: targets,
      limit: limit,
      leaseSeconds: lease
    )

    if parsed.flags.contains("--json") {
      try printPrettyJSON(events)
      return
    }
    if events.isEmpty {
      print("暂无待处理事件。")
      return
    }
    for ev in events {
      print(formatEventLine(ev))
    }
  }

  // MARK: - ack

  private static func handleAck(_ args: [String]) throws {
    let parsed = try parseOptions(
      args,
      valueFlags: ["--consumer", "--topic"],
      boolFlags: ["--all-inflight", "--json"]
    )
    guard let consumerId = parsed.values["--consumer"]?.trimmingCharacters(in: .whitespacesAndNewlines),
          !consumerId.isEmpty else {
      throw HaiyinError.invalidArgument("请用 --consumer 指定消费组 ID")
    }
    let topic = parsed.values["--topic"] ?? MQStore.defaultTopic
    let allInflight = parsed.flags.contains("--all-inflight")

    var seqs: [UInt64] = []
    for tok in parsed.positionals {
      for piece in tok.split(separator: ",") {
        let s = piece.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { continue }
        guard let num = UInt64(s), num > 0 else {
          throw HaiyinError.invalidArgument("无效的事件序号：\(s)")
        }
        seqs.append(num)
      }
    }
    guard allInflight || !seqs.isEmpty else {
      throw HaiyinError.invalidArgument("请提供要确认的 seq，或传 --all-inflight")
    }

    let result = try MQStore.shared.ack(
      topic: topic,
      consumerId: consumerId,
      seqs: seqs,
      allInflight: allInflight
    )

    if parsed.flags.contains("--json") {
      struct AckPayload: Codable {
        var consumerId: String
        var topic: String
        var acked: [UInt64]
        var committedSeq: UInt64
        var inflightCount: Int
      }
      try printPrettyJSON(AckPayload(
        consumerId: consumerId,
        topic: topic,
        acked: result.acked,
        committedSeq: result.state.committedSeq,
        inflightCount: result.state.inflight.count
      ))
    } else {
      let list = result.acked.isEmpty ? "无" : result.acked.map(String.init).joined(separator: ", ")
      print("已确认 \(result.acked.count) 条事件（seq: \(list)），committedSeq = \(result.state.committedSeq)，剩余 inflight = \(result.state.inflight.count)")
    }
  }

  // MARK: - status

  private static func handleStatus(_ args: [String]) throws {
    let parsed = try parseOptions(
      args,
      valueFlags: ["--topic", "--consumer"],
      boolFlags: ["--json"]
    )
    let topic = parsed.values["--topic"] ?? MQStore.defaultTopic
    _ = try? MQStore.shared.flushDuePendingDone(topic: topic)
    let status = MQStore.shared.status(topic: topic, consumerId: parsed.values["--consumer"])

    if parsed.flags.contains("--json") {
      try printPrettyJSON(status)
      return
    }
    print("Topic: \(status.topic) | 总事件: \(status.totalEvents) | 最新 seq: \(status.latestSeq)")
    if status.consumers.isEmpty {
      print("  （暂无消费者记录）")
      return
    }
    for c in status.consumers {
      let exp = c.expiredInflightCount > 0 ? "（含 \(c.expiredInflightCount) 条已到期）" : ""
      print("  消费者 \(c.consumerId) | committedSeq: \(c.committedSeq) | 未读: \(c.unreadCount) | inflight: \(c.inflightCount)\(exp) | 死信: \(c.deadLetterCount)")
    }
  }

  // MARK: - 输出与参数解析工具

  private static func emitEventLine(_ event: MQEvent, jsonMode: Bool) throws {
    if jsonMode {
      try printCompactJSONLine(event)
    } else {
      print(formatEventLine(event))
    }
  }

  private static func formatEventLine(_ event: MQEvent) -> String {
    let timePart: String = {
      if let d = HaiyinTime.parse(event.ts) {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm:ss"
        return fmt.string(from: d)
      }
      return event.ts
    }()
    let prioTag = event.priority == .urgent ? "!" : ""
    let loc = [event.project, event.room].compactMap { $0 }.filter { !$0.isEmpty }
    let locText = loc.isEmpty ? "" : " (\(loc.joined(separator: "/")))"
    let fileText = event.file.map { " -> \(HaiyinPaths.pretty($0))" } ?? ""
    return "\(timePart) [#\(event.seq) \(event.kind.rawValue)\(prioTag)] \(event.from) -> \(event.to.joined(separator: ","))\(locText)：\(event.summary)\(fileText)"
  }

  private static func requireForTargets(_ raw: String?) throws -> [String] {
    guard let raw else {
      throw HaiyinError.invalidArgument("请用 --for 指定订阅目标（逗号分隔，例如 --for agy-haiyin-brain,role:brain）")
    }
    let list = splitCSV(raw)
    guard !list.isEmpty else {
      throw HaiyinError.invalidArgument("--for 订阅目标不能为空")
    }
    return list
  }

  private static func resolveConsumerId(explicit: String?, targets: [String]) -> String {
    if let cid = explicit?.trimmingCharacters(in: .whitespacesAndNewlines), !cid.isEmpty {
      return cid
    }
    let first = targets.first ?? "default"
    return HaiyinPaths.sanitizeFileName(first)
  }

  /// `--kind a,b`：显式列出才领取、不跳过别的；不给时领全部类型，但跳过 `input`（归成员 Stop 补推的消费者管）
  static func parseKinds(_ raw: String?) throws -> (kinds: Set<MQEventKind>?, skipKinds: Set<MQEventKind>) {
    guard let raw, !raw.trimmingCharacters(in: .whitespaces).isEmpty else { return (nil, MQWaiter.defaultSkipKinds) }
    var out: Set<MQEventKind> = []
    for item in splitCSV(raw) {
      guard let k = MQEventKind(rawValue: item.lowercased()) else {
        throw HaiyinError.invalidArgument("未知事件类型：\(item)（可选 \(MQEventKind.allCases.map(\.rawValue).joined(separator: " / "))）")
      }
      out.insert(k)
    }
    return (out, [])
  }

  private static func splitCSV(_ raw: String) -> [String] {
    raw.split(separator: ",")
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
  }

  private static func parseInt(_ raw: String?, flag: String, default fallback: Int, min minValue: Int) throws -> Int {
    guard let raw else { return fallback }
    guard let parsed = Int(raw), parsed >= minValue else {
      throw HaiyinError.invalidArgument("\(flag) 需要不小于 \(minValue) 的整数，收到：\(raw)")
    }
    return parsed
  }

  private struct ParsedOptions {
    var positionals: [String] = []
    var values: [String: String] = [:]
    var flags: Set<String> = []
  }

  private static func parseOptions(
    _ args: [String],
    valueFlags: Set<String>,
    boolFlags: Set<String>
  ) throws -> ParsedOptions {
    var out = ParsedOptions()
    var i = 0
    while i < args.count {
      let a = args[i]
      if a == "--" {
        out.positionals.append(contentsOf: args[(i + 1)...])
        break
      }
      if valueFlags.contains(a) {
        guard i + 1 < args.count else {
          throw HaiyinError.invalidArgument("\(a) 后面缺少参数值")
        }
        out.values[a] = args[i + 1]
        i += 2
        continue
      }
      if boolFlags.contains(a) {
        out.flags.insert(a)
        i += 1
        continue
      }
      if a.hasPrefix("--") {
        throw HaiyinError.invalidArgument("未知选项：\(a)")
      }
      out.positionals.append(a)
      i += 1
    }
    return out
  }

  private static func printPrettyJSON<T: Encodable>(_ value: T) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    let data = try encoder.encode(value)
    print(String(decoding: data, as: UTF8.self))
  }

  private static func printCompactJSONLine<T: Encodable>(_ value: T) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    let data = try encoder.encode(value)
    print(String(decoding: data, as: UTF8.self))
  }

  private static func flushStdout() throws {
    guard fflush(stdout) == 0, ferror(stdout) == 0 else {
      throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
  }

  private static func writeErr(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
  }
}
