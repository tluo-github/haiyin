import Foundation
import HaiyinCore

/// `haiyin quota` 命令入口：
/// 只读知量实时额度文件 `~/Library/Application Support/Quotlet/live-quota.json`，
/// 不联网、不碰钥匙串、不写任何文件。
enum QuotaCommand {

  enum QuotaError: LocalizedError, Equatable {
    case fileNotFound(String)
    case readFailed(String)
    case invalidJSON(String)

    var errorDescription: String? {
      switch self {
      case .fileNotFound(let path):
        return "未找到知量实时额度文件：\(path)（请确认知量已运行）"
      case .readFailed(let detail):
        return "读取知量实时额度文件失败：\(detail)"
      case .invalidJSON(let detail):
        return "解析知量实时额度文件失败：\(detail)"
      }
    }
  }

  /// 文件超过 10 分钟未更新时显示过期提示
  private static let staleThresholdSeconds: TimeInterval = 10 * 60

  static var defaultFileURL: URL {
    FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library/Application Support/Quotlet/live-quota.json")
  }

  static func run(_ args: [String]) -> Int32 {
    var tools: [String] = []
    var jsonMode = false

    for arg in args {
      if arg == "--json" {
        jsonMode = true
      } else if arg.hasPrefix("-") {
        writeErr("未知选项：\(arg)\n用法：haiyin quota [claude|codex|agy ...] [--json]")
        return 1
      } else {
        let lower = arg.lowercased()
        if !tools.contains(lower) {
          tools.append(lower)
        }
      }
    }

    let fileURL = defaultFileURL
    guard FileManager.default.fileExists(atPath: fileURL.path) else {
      writeErr(QuotaError.fileNotFound(fileURL.path).localizedDescription)
      return 1
    }

    let data: Data
    do {
      data = try Data(contentsOf: fileURL)
    } catch {
      writeErr(QuotaError.readFailed(error.localizedDescription).localizedDescription)
      return 1
    }

    do {
      let output: String
      // 「设置 → 权限」里停用的工具不显示（T160）
      let disabled = HaiyinPaths.disabledTools()
      if jsonMode {
        output = try renderJSON(data: data, tools: tools, disabled: disabled)
      } else {
        output = try render(data: data, tools: tools, now: Date(), timeZone: .current, disabled: disabled)
      }
      print(output)
      return 0
    } catch {
      writeErr(error.localizedDescription)
      return 1
    }
  }

  /// 将 `live-quota.json` 原始字节渲染为紧凑纯文本（一个账号一行）
  static func render(
    data: Data,
    tools: [String],
    now: Date,
    timeZone: TimeZone,
    disabled: Set<String> = []
  ) throws -> String {
    let root = try parseRootObject(data)

    guard
      let generatedRaw = root["generated_at"] as? String,
      let generatedAt = parseISO8601(generatedRaw)
    else {
      throw QuotaError.invalidJSON("缺少或无法解析 generated_at 时间")
    }

    guard let rawAccounts = root["accounts"] as? [[String: Any]] else {
      throw QuotaError.invalidJSON("缺少 accounts 数组")
    }

    let toolSet = Set(tools.map { $0.lowercased() })
    var accounts: [ParsedAccount] = []
    for raw in rawAccounts {
      let tool = (raw["tool"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      if !toolSet.isEmpty, !toolSet.contains(tool.lowercased()) {
        continue
      }
      if disabled.contains(tool.lowercased()) { continue }
      let email = (raw["email"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let profile = (raw["profile"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let displayAccount = !email.isEmpty ? email : (!profile.isEmpty ? profile : "-")

      var windows: [ParsedWindow] = []
      if let rawWindows = raw["windows"] as? [[String: Any]] {
        for rawWin in rawWindows {
          guard
            let id = rawWin["id"] as? String,
            let usedPercent = parseNumber(rawWin["used_percent"])
          else {
            continue
          }
          let resetsAt = (rawWin["resets_at"] as? String).flatMap(parseISO8601)
          windows.append(ParsedWindow(id: id, usedPercent: usedPercent, resetsAt: resetsAt))
        }
      }

      accounts.append(ParsedAccount(tool: tool, displayAccount: displayAccount, windows: windows))
    }

    let timeOnly = makeFormatter("HH:mm", timeZone: timeZone)
    let dateTime = makeFormatter("MM-dd HH:mm", timeZone: timeZone)

    let ageSeconds = now.timeIntervalSince(generatedAt)
    let ageMinutes = max(0, Int(ageSeconds / 60))
    let relativeText = ageMinutes == 0 ? "刚刚" : "\(ageMinutes) 分钟前"

    var lines: [String] = []
    lines.append("知量 \(timeOnly.string(from: generatedAt)) 更新（\(relativeText)）")

    if ageSeconds > staleThresholdSeconds {
      lines.append("已过期 \(ageMinutes) 分钟，可用 haiyin usage <工具> --refresh")
    }

    if accounts.isEmpty {
      lines.append("（无匹配账号）")
      return lines.joined(separator: "\n")
    }

    let toolWidth = accounts.map(\.tool.count).max() ?? 0
    let accountWidth = accounts.map(\.displayAccount.count).max() ?? 0

    for account in accounts {
      let toolPadding = String(repeating: " ", count: max(1, toolWidth - account.tool.count + 1))
      let toolCol = account.tool + toolPadding

      var windowParts: [String] = []
      var hasFiveHourHigh = false
      var hasSevenDayHigh = false

      for win in account.windows {
        let pct = Int(win.usedPercent.rounded())
        let label: String
        let resetText: String?
        switch win.id {
        case "five_hour":
          label = "5h"
          resetText = win.resetsAt.map { timeOnly.string(from: $0) }
          if pct >= 90 { hasFiveHourHigh = true }
        case "seven_day":
          label = "周"
          resetText = win.resetsAt.map { dateTime.string(from: $0) }
          if pct >= 90 { hasSevenDayHigh = true }
        default:
          label = win.id
          resetText = win.resetsAt.map { dateTime.string(from: $0) }
        }
        if let resetText {
          windowParts.append("\(label) \(pct)% \(resetText)")
        } else {
          windowParts.append("\(label) \(pct)%")
        }
      }

      var tags: [String] = []
      if hasFiveHourHigh { tags.append("不派") }
      if hasSevenDayHigh { tags.append("见底") }

      if windowParts.isEmpty {
        lines.append("\(toolCol)\(account.displayAccount)")
      } else {
        let accountPadding = String(
          repeating: " ",
          count: max(2, accountWidth - account.displayAccount.count + 2)
        )
        let windowsText = windowParts.joined(separator: " | ")
        let tagSuffix = tags.isEmpty ? "" : " " + tags.joined(separator: " ")
        lines.append("\(toolCol)\(account.displayAccount)\(accountPadding)\(windowsText)\(tagSuffix)")
      }
    }

    return lines.joined(separator: "\n")
  }

  /// `--json`：原样输出过滤后的 accounts 数组，不做标记
  static func renderJSON(data: Data, tools: [String], disabled: Set<String> = []) throws -> String {
    let root = try parseRootObject(data)
    guard let rawAccounts = root["accounts"] as? [[String: Any]] else {
      throw QuotaError.invalidJSON("缺少 accounts 数组")
    }
    let toolSet = Set(tools.map { $0.lowercased() })
    let filtered: [[String: Any]]
    if toolSet.isEmpty {
      filtered = rawAccounts
    } else {
      filtered = rawAccounts.filter { item in
        guard let tool = item["tool"] as? String else { return false }
        return toolSet.contains(tool.lowercased())
      }
    }
    let visible = filtered.filter { item in
      guard let tool = item["tool"] as? String else { return true }
      return !disabled.contains(tool.lowercased())
    }
    let outData = try JSONSerialization.data(
      withJSONObject: visible,
      options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    )
    return String(decoding: outData, as: UTF8.self)
  }

  // MARK: - 内部解析与工具

  private struct ParsedWindow {
    let id: String
    let usedPercent: Double
    let resetsAt: Date?
  }

  private struct ParsedAccount {
    let tool: String
    let displayAccount: String
    let windows: [ParsedWindow]
  }

  private static func parseRootObject(_ data: Data) throws -> [String: Any] {
    let obj: Any
    do {
      obj = try JSONSerialization.jsonObject(with: data)
    } catch {
      throw QuotaError.invalidJSON(error.localizedDescription)
    }
    guard let dict = obj as? [String: Any] else {
      throw QuotaError.invalidJSON("顶层结构不是 JSON 对象")
    }
    return dict
  }

  private static func parseNumber(_ value: Any?) -> Double? {
    guard let n = value as? NSNumber else { return nil }
    if CFGetTypeID(n) == CFBooleanGetTypeID() { return nil }
    return n.doubleValue
  }

  private static func parseISO8601(_ raw: String) -> Date? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    let withFraction = ISO8601DateFormatter()
    withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let date = withFraction.date(from: trimmed) { return date }
    let standard = ISO8601DateFormatter()
    standard.formatOptions = [.withInternetDateTime]
    return standard.date(from: trimmed)
  }

  private static func makeFormatter(_ format: String, timeZone: TimeZone) -> DateFormatter {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = timeZone
    formatter.dateFormat = format
    return formatter
  }

  private static func writeErr(_ message: String) {
    if let data = "\(message)\n".data(using: .utf8) {
      FileHandle.standardError.write(data)
    }
  }
}
