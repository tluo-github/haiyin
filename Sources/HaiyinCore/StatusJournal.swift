import Foundation

/// 日志保留筛选和显示需要的字段，重挂时不必再查询当事人的当前状态。
public struct StatusChange: Codable {
  public let id: String
  public let name: String
  public let role: CollabRole
  public let tool: AITool
  public let from: SessionState
  public let state: SessionState
  public let delivered: Bool
  public let waitingDetail: String?
  public let errorDetail: String?
  public let lastReply: String?
  public let time: Date

  public init(_ item: AgentPresence, from: SessionState) {
    id = item.id
    name = item.name
    role = item.role
    tool = item.tool
    self.from = from
    state = item.state
    delivered = item.delivered
    waitingDetail = item.waitingDetail
    errorDetail = item.errorDetail
    lastReply = item.lastReply.map { String($0.prefix(160)) }
    time = Date()
  }

  public init(
    id: String,
    name: String,
    role: CollabRole,
    tool: AITool,
    from: SessionState,
    state: SessionState,
    delivered: Bool = false,
    waitingDetail: String? = nil,
    errorDetail: String? = nil,
    lastReply: String? = nil,
    time: Date = Date()
  ) {
    self.id = id
    self.name = name
    self.role = role
    self.tool = tool
    self.from = from
    self.state = state
    self.delivered = delivered
    self.waitingDetail = waitingDetail
    self.errorDetail = errorDetail
    self.lastReply = lastReply.map { String($0.prefix(160)) }
    self.time = time
  }
}

enum StatusJournal {
  static var path: String { HaiyinPaths.base + "/status.jsonl" }

  private struct Snapshot: Codable {
    var time: Date
    var states: [String: SessionState]
    var offset: UInt64
  }

  /// App 和各个命令行可能同时完成扫描。锁住日志，按扫描开始时间丢弃迟到的旧结果。
  static func record(_ members: [AgentPresence], started: Date = Date()) throws {
    try HaiyinPaths.ensureDir(HaiyinPaths.base)
    let fd = open(path, O_CREAT | O_RDWR | O_APPEND | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw POSIXError(.EIO) }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? file.close() }
    guard flock(fd, LOCK_EX) == 0 else { throw POSIXError(.EIO) }
    let cache = path + ".snapshot"
    let decoder = JSONDecoder()
    var previous: Snapshot?
    if let data = FileManager.default.contents(atPath: cache) {
      previous = try decoder.decode(Snapshot.self, from: data)
    }
    let end = try file.seekToEnd()
    if let old = previous, old.offset <= end {
      guard started >= old.time else { return }
      // 上次写完日志、还没保存快照就退出了，先把这部分补进快照。
      if old.offset < end {
        try file.seek(toOffset: old.offset)
        let tail = try file.readToEnd() ?? Data()
        for line in tail.split(separator: 10) {
          let change = try decoder.decode(StatusChange.self, from: line)
          previous?.states[change.id] = change.state
        }
      }
    } else {
      previous = nil
    }

    var states = [String: SessionState]()
    for item in members { states[item.id] = item.state }
    if let previous {
      if previous.states == states && previous.offset == end { return }
      var lines = Data()
      for item in members {
        let old = previous.states[item.id] ?? .off
        guard old != item.state else { continue }
        lines.append(try JSONEncoder().encode(StatusChange(item, from: old)))
        lines.append(10)
      }
      if !lines.isEmpty { try file.write(contentsOf: lines) }
    }
    let snapshot = Snapshot(time: started, states: states, offset: try file.seekToEnd())
    try HaiyinPaths.atomicWrite(JSONEncoder().encode(snapshot), to: cache)
  }
}
