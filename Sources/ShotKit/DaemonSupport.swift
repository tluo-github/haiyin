import Darwin
import Foundation

/// 海印截图常驻进程用到的路径：日志与状态都放 ~/.haiyin/logs/（系统内部数据，不进文稿）
public enum ShotDaemonPaths {
  public static var haiyinDir: String { NSHomeDirectory() + "/.haiyin" }
  public static var logsDir: String { haiyinDir + "/logs" }
  /// 每次按键的耗时、注册结果、出错都追加到这里（一行一条）
  public static var logFile: String { logsDir + "/shot.log" }
  /// 常驻进程自己写的状态（pid、快捷键是否注册成功、有没有屏幕录制权限），给 `haiyin shot status` 读
  public static var stateFile: String { logsDir + "/shot-state.json" }
  /// 海印全局配置，截图快捷键存在里面的 shotHotkey（App 写、常驻进程读并监视）
  public static var configFile: String { haiyinDir + "/config.json" }

  /// 把 /Users/xxx/... 显示成 ~/...
  public static func pretty(_ path: String) -> String {
    let home = NSHomeDirectory()
    return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
  }
}

/// 日志：`2026-12-13 10:00:00.123 内容`
public enum ShotDaemonLog {
  private static let formatter: DateFormatter = {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
    return f
  }()

  /// 计时行的固定写法，status 按它找最近几次耗时
  static let timingMarker = "出画面耗时 "

  public static func write(_ line: String) {
    let text = "\(formatter.string(from: Date())) \(line)\n"
    let data = Data(text.utf8)
    let fm = FileManager.default
    try? fm.createDirectory(atPath: ShotDaemonPaths.logsDir, withIntermediateDirectories: true)
    if let handle = FileHandle(forWritingAtPath: ShotDaemonPaths.logFile) {
      defer { try? handle.close() }
      _ = try? handle.seekToEnd()
      try? handle.write(contentsOf: data)
    } else {
      fm.createFile(atPath: ShotDaemonPaths.logFile, contents: data)
    }
  }

  /// 最近 n 次「按键 → 出画面」的毫秒数（新的在后）
  public static func recentTimings(_ n: Int) -> [Int] {
    guard let text = try? String(contentsOfFile: ShotDaemonPaths.logFile, encoding: .utf8) else { return [] }
    var result: [Int] = []
    for line in text.split(separator: "\n").reversed() {
      guard let r = line.range(of: timingMarker) else { continue }
      let digits = line[r.upperBound...].prefix { $0.isNumber }
      if let ms = Int(digits) { result.append(ms) }
      if result.count >= n { break }
    }
    return result.reversed()
  }
}

/// 常驻进程的状态快照（常驻进程写、status 读）
public struct ShotDaemonState: Codable {
  public var pid: Int32
  public var program: String
  public var startedAt: Date
  public var updatedAt: Date
  /// 快捷键是否注册成功；失败时 hotkeyStatus 是 Carbon 的错误码（-9878 = 被别的 App 占着）
  public var hotkeyRegistered: Bool
  public var hotkeyStatus: Int32
  /// 当前注册的组合键（`ctrl+cmd+a` 写法）；旧版状态文件没有这个字段
  public var hotkey: String?
  /// 常驻进程自己看到的屏幕录制权限（权限按进程算，终端里看到的不一定一样）
  public var screenCaptureAccess: Bool
  public var accessRequested: Bool?
  public static let requestAccess = Notification.Name("local.luotao.haiyin.shot.requestAccess")

  enum CodingKeys: String, CodingKey {
    case pid, program
    case startedAt = "started_at"
    case updatedAt = "updated_at"
    case hotkeyRegistered = "hotkey_registered"
    case hotkeyStatus = "hotkey_status"
    case hotkey
    case accessRequested = "access_requested"
    case screenCaptureAccess = "screen_capture_access"
  }

  public static func load() -> ShotDaemonState? {
    guard let data = FileManager.default.contents(atPath: ShotDaemonPaths.stateFile) else { return nil }
    let dec = JSONDecoder()
    dec.dateDecodingStrategy = .iso8601
    return try? dec.decode(ShotDaemonState.self, from: data)
  }

  public func save() {
    let enc = JSONEncoder()
    enc.dateEncodingStrategy = .iso8601
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    guard let data = try? enc.encode(self) else { return }
    try? FileManager.default.createDirectory(atPath: ShotDaemonPaths.logsDir, withIntermediateDirectories: true)
    try? data.write(to: URL(fileURLWithPath: ShotDaemonPaths.stateFile), options: .atomic)
  }

  /// 当前注册的组合键（没记录时当默认）
  public var hotkeySpec: ShotHotkeySpec {
    hotkey.flatMap { ShotHotkeySpec(string: $0) } ?? .default
  }

  /// 这个 pid 还活着、而且确实是 haiyin（防 pid 被别的程序复用）
  public static func isAlive(_ pid: Int32) -> Bool {
    guard pid > 0 else { return false }
    if kill(pid, 0) != 0 && errno != EPERM { return false }
    var buf = [CChar](repeating: 0, count: 4096)
    let n = proc_pidpath(pid, &buf, UInt32(buf.count))
    guard n > 0 else { return true }
    let path = String(decoding: buf.prefix(Int(n)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    return path.hasSuffix("/haiyin")
  }

  /// 正在跑的常驻进程（状态文件里的 pid 还活着才算）
  public static func running() -> ShotDaemonState? {
    guard let s = load(), isAlive(s.pid) else { return nil }
    return s
  }
}

/// Carbon 错误码翻成大白话
public func shotHotkeyStatusText(_ status: Int32, spec: ShotHotkeySpec = .default) -> String {
  switch status {
  case 0: return "注册成功"
  case -9878: return "注册失败：\(spec.display) 被别的 App 占着（错误码 -9878），先在那个 App（比如微信）里把这个快捷键让出来，或在海印设置里换一个；常驻进程每 5 秒自动重试，让出后不用重启"
  default: return "注册失败（错误码 \(status)）"
  }
}
