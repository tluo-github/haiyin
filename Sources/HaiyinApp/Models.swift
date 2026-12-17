import HaiyinCore
import Foundation
import SwiftUI

extension LaunchPreset {
  // 办公等预设也用工人身份，只有这几个协作预设需要自动开场。
  var defaultOpening: String? {
    switch (role, name) {
    case (.brain, "调度大脑"): return "请按 BRAIN.md 开场"
    case (.worker, "开发工人"): return "请按 WORKER.md 开场"
    default: return nil
    }
  }
}

enum SessionOpening {
  static func prompt(_ taskPrompt: String, files: [String], preset: LaunchPreset?) -> String? {
    let clean = taskPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
    if files.isEmpty { return clean.isEmpty ? preset?.defaultOpening : clean }
    let fileList = files.joined(separator: "\n")
    if clean.isEmpty { return "请处理以下文件：\n\(fileList)" }
    return "\(clean)\n\n相关文件：\n\(fileList)"
  }

}

// MARK: - 路径（全部收归本机 ~/.haiyin/，彻底脱离源码仓库）

enum Paths {
  static let home = HaiyinPaths.home
  static var root: String { HaiyinPaths.base }
  static var packsDir: String { ConfigStore.packsDir }
  static var actionsDir: String { ConfigStore.packsDir }
  static var projectsFile: String { ConfigStore.filePath }
  static let support = home + "/Library/Application Support/haiyin"
  static let logs = home + "/Library/Logs/haiyin"

  static func expand(_ p: String) -> String { HaiyinPaths.expand(p) }
  static func pretty(_ p: String) -> String { HaiyinPaths.pretty(p) }
}

/// shell 单引号转义：模板里的 {file}、参数值都经过它，文件名带空格、引号、全角符号都安全
func shq(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

/// 文件种类：文件夹是 "folder"，其余是小写扩展名
func fileKind(_ path: String) -> String { haiyinFileKind(path) }

// MARK: - 颜色

extension Color {
  static let zy = Color(red: 1, green: 0x24 / 255, blue: 0x42 / 255) // 品牌红 #FF2442（失败、警示色）
  static let desk = Color(red: 0x5B / 255, green: 0x5B / 255, blue: 0xF0 / 255) // 海印 主色：图标的靛蓝 #5B5BF0

  static func named(_ name: String?) -> Color {
    switch name {
    case "red": .zy
    case "orange": .orange
    case "yellow": .yellow
    case "green": .green
    case "mint": .mint
    case "teal": .teal
    case "cyan": .cyan
    case "blue": .blue
    case "indigo": .indigo
    case "purple": .purple
    case "pink": .pink
    case "brown": .brown
    default: .gray
    }
  }
}

// MARK: - 卡片 UI 扩展（数据模型与解码统一在 HaiyinCore.HaiyinAction）

extension HaiyinAction {
  var tint: Color { .named(color) }

  /// 为项目页「带提示词打开 AI」构造临时动作，复用工作台同一套 AI 快捷弹窗
  static func aiForProject(_ project: HaiyinProject) -> HaiyinAction {
    HaiyinAction(
      id: "project:\(project.path)",
      name: project.name,
      icon: project.icon ?? "sparkles",
      color: project.color ?? "indigo",
      summary: project.note ?? "在 \(project.path) 里打开 AI CLI 并发送提示词",
      cwd: project.path,
      ai: true,
      defaultTool: "agy",
      contextPrompt: "请先阅读本项目的文档（如 README.md / AGENTS.md / CLAUDE.md）了解目录与现成工具，再帮我处理下面的需求。",
      inputLabel: "要做什么",
      promptPlaceholder: "说一句要做什么，按回车立刻开干；留空则直接进入对话"
    )
  }
}

// MARK: - 项目（projects.json）

struct HaiyinProject: Codable, Hashable, Identifiable {
  var name: String
  var path: String
  var note: String?
  var icon: String?
  var color: String?
  var pinned: Bool?
  /// 中文名（可选，12-14 站长定）：设了以后会话、AI 讨论、海印助手全景与时间线一律只显示中文名
  var displayName: String? = nil
  var id: String { path }
  var fullPath: String { Paths.expand(path) }
}

struct GitInfo: Hashable {
  var branch: String
  var dirty: Int
  var lastCommit: Date?

  static func load(_ dir: String) -> GitInfo? {
    guard FileManager.default.fileExists(atPath: dir + "/.git") else { return nil }
    guard let status = run(["git", "-C", dir, "status", "--porcelain", "-b"]) else { return nil }
    let lines = status.split(separator: "\n", omittingEmptySubsequences: true)
    var branch = "?"
    if let head = lines.first, head.hasPrefix("## ") {
      let s = head.dropFirst(3)
      branch = String(s.components(separatedBy: "...").first ?? String(s))
      if branch.hasPrefix("No commits yet on ") { branch = String(branch.dropFirst(18)) }
    }
    var date: Date?
    if let ts = run(["git", "-C", dir, "log", "-1", "--format=%ct"]), let t = Double(ts.trimmingCharacters(in: .whitespacesAndNewlines)) {
      date = Date(timeIntervalSince1970: t)
    }
    return GitInfo(branch: branch, dirty: max(0, lines.count - 1), lastCommit: date)
  }

  private static func run(_ args: [String]) -> String? {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    p.arguments = args
    let out = Pipe()
    p.standardOutput = out
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return nil }
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return p.terminationStatus == 0 ? String(data: data, encoding: .utf8) : nil
  }
}

// MARK: - 任务

enum TaskStatus: String, Codable {
  case pending, running, succeeded, failed, cancelled, interrupted, opened

  var label: String {
    switch self {
    case .pending: "排队中"
    case .running: "运行中"
    case .succeeded: "完成"
    case .failed: "失败"
    case .cancelled: "已取消"
    case .interrupted: "已中断"
    case .opened: "已在 iTerm 打开"
    }
  }
  var icon: String {
    switch self {
    case .pending: "clock"
    case .running: "play.circle"
    case .succeeded: "checkmark.circle.fill"
    case .failed: "xmark.octagon.fill"
    case .cancelled: "stop.circle"
    case .interrupted: "exclamationmark.triangle.fill"
    case .opened: "terminal.fill"
    }
  }
  var tint: Color {
    switch self {
    case .pending: .secondary
    case .running: .blue
    case .succeeded: .green
    case .failed: .zy
    case .cancelled: .secondary
    case .interrupted: .orange
    case .opened: .purple
    }
  }
  var isActive: Bool { self == .pending || self == .running }
}

struct TaskRecord: Codable, Hashable, Identifiable {
  var id = UUID()
  var actionID: String
  var title: String
  var icon: String
  var color: String?
  var command: String
  var cwd: String
  var queue: String
  var terminal: Bool = false
  var files: [String]
  var status: TaskStatus = .pending
  var exitCode: Int32?
  var created = Date()
  var started: Date?
  var finished: Date?

  var duration: TimeInterval? {
    guard let s = started else { return nil }
    return (finished ?? Date()).timeIntervalSince(s)
  }

  var subtitle: String {
    var parts = [status.label]
    if let d = duration, !terminal { parts.append(formatDuration(d)) }
    parts.append(relativeTime(finished ?? started ?? created))
    return parts.joined(separator: " · ")
  }
}

func formatDuration(_ t: TimeInterval) -> String {
  let s = Int(t.rounded())
  if s < 60 { return "\(s) 秒" }
  if s < 3600 { return "\(s / 60) 分 \(s % 60) 秒" }
  return "\(s / 3600) 小时 \(s % 3600 / 60) 分"
}

func relativeTime(_ d: Date) -> String {
  let f = RelativeDateTimeFormatter()
  f.locale = Locale(identifier: "zh_CN")
  f.unitsStyle = .short
  return f.localizedString(for: d, relativeTo: Date())
}

// MARK: - 实时日志

/// 任务输出：按行保存；\r（进度条）覆盖当前行，只在下一个字符到来时才清掉，所以进度一直看得见
@Observable final class LiveLog {
  var lines: [String] = []
  var current = ""
  @ObservationIgnored private var pending = Data()
  @ObservationIgnored private var carriage = false

  var lastLine: String { current.isEmpty ? (lines.last(where: { !$0.isEmpty }) ?? "") : current }

  func reset() {
    lines = []
    current = ""
    pending = Data()
    carriage = false
  }

  func append(_ data: Data) {
    pending.append(data)
    // UTF-8 多字节字符可能被切在两块中间：末尾最多留 3 个字节等下一块
    var text: String?
    for cut in 0...min(3, pending.count) {
      if let s = String(data: pending.prefix(pending.count - cut), encoding: .utf8) {
        text = s
        pending = Data(pending.suffix(cut))
        break
      }
    }
    if text == nil {
      text = String(decoding: pending, as: UTF8.self)
      pending = Data()
    }
    feed(text!)
  }

  func feed(_ s: String) {
    var ls = lines
    var cur = current
    for ch in s {
      switch ch {
      case "\n", "\r\n":
        ls.append(cur)
        cur = ""
        carriage = false
      case "\r":
        carriage = true
      default:
        if carriage { cur = ""; carriage = false }
        cur.append(ch)
      }
    }
    if ls.count > 6000 { ls.removeFirst(ls.count - 5000) }
    lines = ls
    current = cur
  }
}
