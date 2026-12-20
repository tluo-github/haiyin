import AccountCore
import Foundation
import HaiyinCore
import SwiftUI

// 会话后面显示的剩余额度（v2.1 T4）。
// 只读两类本地文件，绝不联网、不碰钥匙串、不调用 haiyin：
//   1. Quotlet 写出的实时额度文件 `~/Library/Application Support/Quotlet/live-quota.json`（约定 B）；
//   2. 过期（超过 2 分钟）或没有时，退回 AccountCore 写的官方缓存 `~/.haiyin/accounts/usage-<工具>.json`（约定 A）。
// 两样都没有就不显示。认账号一律用登录邮箱，档案名只作参考。

// MARK: - 数据模型

/// 一个额度窗口（5 小时 / 本周 / 其他），一律是「已用」百分比
struct QuotaWindow: Hashable, Sendable {
  enum Kind: Int, Sendable { case fiveHour, week, other }

  var kind: Kind
  var name: String          // 原始 id，kind 为 other 时用来显示
  var group: String?        // agy 的模型分组名（如 Gemini Models）
  var usedPercent: Double
  var resetsAt: Date?
  var estimated: Bool

  static func kind(of id: String) -> Kind {
    let s = id.lowercased()
    if s.contains("week") || s.contains("seven") || s.contains("7d") { return .week }
    if s.contains("five") || s.contains("5h") || s.contains("session") { return .fiveHour }
    return .other
  }

  /// 窗口总时长（秒）：用于算时间已过竖线；未知窗口返回 nil（不画竖线）
  var windowDuration: TimeInterval? {
    switch kind {
    case .fiveHour: return 5 * 3600
    case .week: return 7 * 86_400
    case .other:
      let s = name.lowercased()
      if s.contains("daily") || s.contains("day") || s.contains("24h") { return 86_400 }
      return nil
    }
  }

  /// 界面展示用的窗口短标题
  var displayTitle: String {
    switch kind {
    case .fiveHour: return "5 小时"
    case .week: return "本周"
    case .other: return name
    }
  }

  /// 时间窗口已经过去的比例（0...1），缺重置时间或窗口总长时返回 nil
  func elapsedFraction(now: Date) -> Double? {
    guard let resetsAt, let duration = windowDuration, duration > 0 else { return nil }
    return min(1, max(0, 1 - resetsAt.timeIntervalSince(now) / duration))
  }
}

/// 额度用量等级（阈值对齐 Quotlet：<75% 绿、75%–89% 橙、≥90% 红）
enum QuotaLevel: Sendable {
  case normal, warning, critical

  init(percent: Double) {
    if percent >= 90 {
      self = .critical
    } else if percent >= 75 {
      self = .warning
    } else {
      self = .normal
    }
  }

  /// 分段进度条填充色
  var barColor: Color {
    switch self {
    case .normal: return DS.quotaNormal
    case .warning: return DS.quotaWarning
    case .critical: return DS.quotaCritical
    }
  }

  /// 百分比数值颜色：健康用主文字色，偏高/接近上限才点亮状态色
  var valueColor: Color {
    switch self {
    case .normal: return .primary
    case .warning: return DS.quotaWarning
    case .critical: return DS.quotaCritical
    }
  }
}

/// 某个账号当前能显示的额度（来源可能是 Quotlet 实时估算，也可能是官方缓存）
struct QuotaInfo: Hashable {
  enum Source: Hashable {
    case quotlet(generatedAt: Date)
    case official(observedAt: Date?)
  }

  var tool: String
  var email: String?
  var windows: [QuotaWindow]
  var source: Source
  /// 官方缓存遇到 429 冷却：这之前不会再去问（T1 的 cooldown_until）
  var pausedUntil: Date?
  /// 官方缓存标记这份数据是旧的（T1 的 stale）
  var stale: Bool = false

  /// 标签上显示哪个窗口：平时看 5 小时；本周快用完（≥90%）且比 5 小时更紧时改看本周
  var headline: QuotaWindow? {
    let five = windows.filter { $0.kind == .fiveHour }.max { $0.usedPercent < $1.usedPercent }
    let week = windows.filter { $0.kind == .week }.max { $0.usedPercent < $1.usedPercent }
    if let week, week.usedPercent >= 90, week.usedPercent > (five?.usedPercent ?? -1) { return week }
    if let five { return five }
    if let week { return week }
    return windows.max { $0.usedPercent < $1.usedPercent }
  }

  /// 标签短文，如「5h 41%」「5h ≈41%」「周 62%」
  var label: String? {
    guard let w = headline else { return nil }
    let prefix: String = switch w.kind {
    case .fiveHour: "5h"
    case .week: "周"
    case .other: w.name
    }
    return "\(prefix) \(w.estimated ? "≈" : "")\(QuotaInfo.percent(w.usedPercent))%"
  }

  /// 0 = 正常，1 = 偏紧（≥90%），2 = 见底（≥97%）
  var level: Int {
    guard let p = headline?.usedPercent else { return 0 }
    if p >= 97 { return 2 }
    if p >= 90 { return 1 }
    return 0
  }

  /// 悬停说明（单行），如「5 小时已用 ≈41%，15:00 重置；本周已用 62%，12月15日 09:00 重置 · Quotlet 实时估算」
  var tooltip: String {
    // 每种窗口只说最紧的那个（agy 有多个模型分组时带上分组名）
    var picked: [QuotaWindow] = []
    for kind in [QuotaWindow.Kind.fiveHour, .week] {
      let same = windows.filter { $0.kind == kind }
      guard var w = same.max(by: { $0.usedPercent < $1.usedPercent }) else { continue }
      // 几个分组一样紧时，分组名没意义，不写
      if same.filter({ QuotaInfo.percent($0.usedPercent) == QuotaInfo.percent(w.usedPercent) }).count > 1 { w.group = nil }
      picked.append(w)
    }
    picked += windows.filter { $0.kind == .other }

    let parts = picked.map { w -> String in
      let title: String = switch w.kind {
      case .fiveHour: "5 小时"
      case .week: "本周"
      case .other: w.name
      }
      var s = "\(title)已用 \(w.estimated ? "≈" : "")\(QuotaInfo.percent(w.usedPercent))%"
      if let g = w.group, !g.isEmpty { s += "（\(g)）" }
      if let r = w.resetsAt { s += "，\(QuotaInfo.clock(r)) 重置" }
      return s
    }

    var tail: [String] = []
    switch source {
    case .quotlet:
      tail.append(windows.contains(where: \.estimated) ? "知量实时估算" : "知量")
    case .official(let at):
      tail.append(at.map { "官方数据，\(QuotaInfo.clock($0)) 获取" } ?? "官方数据")
    }
    if let until = pausedUntil, until > Date() {
      tail.append("额度暂停刷新到 \(QuotaInfo.clock(until))")
    } else if stale {
      tail.append("可能不是最新")
    }
    return parts.joined(separator: "；") + " · " + tail.joined(separator: " · ")
  }

  static func percent(_ p: Double) -> Int { Int(min(max(p, 0), 999).rounded()) }

  /// 今天只显示「15:00」，其他日子显示「12月15日 09:00」
  static func clock(_ date: Date) -> String {
    let rounded = roundedToMinute(date)
    let cal = Calendar.current
    let c = cal.dateComponents([.month, .day, .hour, .minute], from: rounded)
    let hm = String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
    if cal.isDateInToday(rounded) { return hm }
    return "\(c.month ?? 0)月\(c.day ?? 0)日 \(hm)"
  }

  /// 重置时刻紧凑写法（对齐 Quotlet）：今天「14:40」、明天「明天 03:00」、一周内「本周日 03:00」/「下周一 10:46」、更远「12月15日 10:46」
  static func resetClock(_ date: Date, now: Date = Date()) -> String {
    let rounded = roundedToMinute(date)
    let cal = Calendar.current
    let c = cal.dateComponents([.month, .day, .hour, .minute, .weekday], from: rounded)
    let hm = String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
    if cal.isDate(rounded, inSameDayAs: now) { return hm }
    if let tomorrow = cal.date(byAdding: .day, value: 1, to: now),
       cal.isDate(rounded, inSameDayAs: tomorrow) {
      return "明天 \(hm)"
    }
    let days = cal.dateComponents([.day], from: cal.startOfDay(for: now), to: cal.startOfDay(for: rounded)).day ?? 99
    if days > 0 && days < 7 {
      var mondayCal = cal
      mondayCal.firstWeekday = 2
      let week = mondayCal.isDate(rounded, equalTo: now, toGranularity: .weekOfYear) ? "本周" : "下周"
      let names = ["日", "一", "二", "三", "四", "五", "六"]
      let idx = max(0, min(6, (c.weekday ?? 1) - 1))
      return "\(week)\(names[idx]) \(hm)"
    }
    return "\(c.month ?? 0)月\(c.day ?? 0)日 \(hm)"
  }

  /// 倒计时紧凑时长（对齐 Quotlet）：「2天22小时」「2小时58分」「24分钟」「不到1分钟」
  static func countdownDuration(_ seconds: TimeInterval) -> String {
    let total = Int(seconds.rounded())
    let days = total / 86_400
    let hours = (total % 86_400) / 3600
    let minutes = (total % 3600) / 60
    if days > 0 { return hours > 0 ? "\(days)天\(hours)小时" : "\(days)天" }
    if hours > 0 { return minutes > 0 ? "\(hours)小时\(minutes)分" : "\(hours)小时" }
    if minutes > 0 { return "\(minutes)分钟" }
    return "不到1分钟"
  }

  /// 服务器返回的重置时间常在整点前后抖动几百毫秒（如 02:59:59.7），四舍五入到整分钟避免来回跳
  private static func roundedToMinute(_ date: Date) -> Date {
    Date(timeIntervalSince1970: (date.timeIntervalSince1970 / 60).rounded() * 60)
  }
}

/// 从文件里解析出来的一个账号（Quotlet 与官方缓存共用）
private struct ParsedAccount: Sendable {
  var tool: String
  var email: String?
  var profile: String?
  var plan: String?
  var windows: [QuotaWindow]
  var observedAt: Date?
  var pausedUntil: Date?
  var stale: Bool
}

private struct QuotaFiles: Sendable {
  var quotletAt: Date?
  var quotlet: [ParsedAccount] = []
  var official: [ParsedAccount] = []
}

// MARK: - 读取与匹配

@MainActor @Observable final class LiveQuota {
  static let shared = LiveQuota()

  /// Quotlet 实时额度文件（约定 B）
  nonisolated static var quotletFile: String {
    FileManager.default.homeDirectoryForCurrentUser.path
      + "/Library/Application Support/Quotlet/live-quota.json"
  }

  /// Quotlet 文件超过这么久没更新就算过期
  nonisolated static let quotletMaxAge: TimeInterval = 120

  private var files = QuotaFiles()
  /// 每次读完都更新，让界面按「现在」重新判断过期与重置
  private(set) var checkedAt = Date()
  @ObservationIgnored private var running = false

  /// 每 10 秒读一次本地文件（只读，文件很小）；多个界面同时调用也只跑一个循环
  func loop() async {
    guard !running else { return }
    running = true
    defer { running = false }
    while !Task.isCancelled {
      let loaded = await Task.detached(priority: .utility) { LiveQuota.readFiles() }.value
      files = loaded
      checkedAt = Date()
      try? await Task.sleep(for: .seconds(10))
    }
  }

  /// 立刻在本线程读一次本地文件（收件面板打开时用，好按最新额度定默认选中；文件很小）
  func reloadNow() {
    files = LiveQuota.readFiles()
    checkedAt = Date()
  }

  /// 找某个会话对应账号的额度；找不到就返回 nil（界面不显示）
  func info(for row: AgentRow, profile: Clix.Profile?) -> QuotaInfo? {
    guard let profile else { return nil }
    return lookup(tool: row.tool, profileName: profile.name, loginEmail: profile.loginEmail, plan: profile.plan, fallback: nil)
  }

  /// 找「账号与额度」页某个账号的额度：优先 Quotlet 实时估算，其次页面刚刷回的 fallback，再退回磁盘官方缓存
  func info(tool: AccountTool, profile: AccountProfileInfo, fallback: AccountUsage?) -> QuotaInfo? {
    lookup(
      tool: tool.rawValue,
      profileName: profile.name,
      loginEmail: profile.loginEmail ?? fallback?.email,
      plan: profile.plan ?? fallback?.plan,
      fallback: fallback.map { (tool, $0) }
    )
  }

  /// 提取展示用的主窗口（5 小时 / 本周）；agy 优先取主力 Gemini 分组，避免未用的第三方 Claude/GPT 0% 误导
  static func primaryWindows(from windows: [QuotaWindow], tool: String) -> [QuotaWindow] {
    var pool = windows
    if tool == AccountTool.agy.rawValue {
      let native = windows.filter { w in
        let text = ((w.group ?? "") + " " + w.name).lowercased()
        return !text.contains("claude") && !text.contains("gpt") && !text.contains("3p")
      }
      if !native.isEmpty { pool = native }
    }
    var out: [QuotaWindow] = []
    for kind in [QuotaWindow.Kind.fiveHour, .week] {
      if let w = pool.filter({ $0.kind == kind }).max(by: { $0.usedPercent < $1.usedPercent }) {
        out.append(w)
      }
    }
    if out.isEmpty, let first = pool.first { out.append(first) }
    return out
  }

  /// 新建会话面板用的双窗口剩余摘要：取 5 小时与本周两个窗口（同类取已用最高，agy 优先取主力分组）。
  /// - 返回短文（如「剩 95%/21%」「剩 5h 95%」「剩 周 21%」）、悬停全文与紧张等级；两窗口都缺返回 nil。
  nonisolated static func remainingSummary(
    _ info: QuotaInfo,
    now: Date = Date()
  ) -> (text: String, tooltip: String, level: QuotaLevel)? {
    func pick(_ kind: QuotaWindow.Kind) -> QuotaWindow? {
      let same = info.windows.filter { $0.kind == kind }
      guard !same.isEmpty else { return nil }
      if info.tool == AccountTool.agy.rawValue {
        let native = same.filter { w in
          let text = ((w.group ?? "") + " " + w.name).lowercased()
          return !text.contains("claude") && !text.contains("gpt") && !text.contains("3p")
        }
        if !native.isEmpty {
          return native.max { $0.usedPercent < $1.usedPercent }
        }
      }
      return same.max { $0.usedPercent < $1.usedPercent }
    }

    let five = pick(.fiveHour)
    let week = pick(.week)
    guard five != nil || week != nil else { return nil }

    func remainingPercent(_ w: QuotaWindow) -> Int {
      Int(min(max(100 - w.usedPercent, 0), 100).rounded())
    }

    func resetLabel(_ date: Date) -> String {
      let rounded = Date(timeIntervalSince1970: (date.timeIntervalSince1970 / 60).rounded() * 60)
      let cal = Calendar.current
      let c = cal.dateComponents([.month, .day, .hour, .minute], from: rounded)
      let hm = String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
      if cal.isDate(rounded, inSameDayAs: now) { return hm }
      return String(format: "%02d-%02d %@", c.month ?? 0, c.day ?? 0, hm)
    }

    let fiveRem = five.map(remainingPercent)
    let weekRem = week.map(remainingPercent)

    let text: String
    switch (fiveRem, weekRem) {
    case let (f?, w?): text = "剩 \(f)%/\(w)%"
    case let (f?, nil): text = "剩 5h \(f)%"
    case let (nil, w?): text = "剩 周 \(w)%"
    case (nil, nil): return nil
    }

    var tipParts: [String] = []
    if let five, let f = fiveRem {
      if let r = five.resetsAt {
        tipParts.append("5 小时剩 \(f)%（\(resetLabel(r)) 重置）")
      } else {
        tipParts.append("5 小时剩 \(f)%")
      }
    }
    if let week, let w = weekRem {
      if let r = week.resetsAt {
        tipParts.append("本周剩 \(w)%（\(resetLabel(r)) 重置）")
      } else {
        tipParts.append("本周剩 \(w)%")
      }
    }

    let tooltip: String
    if tipParts.count == 2 {
      let sep = tipParts[0].hasSuffix("）") ? "· " : " · "
      tooltip = tipParts[0] + sep + tipParts[1]
    } else {
      tooltip = tipParts.first ?? ""
    }

    let minRem = [fiveRem, weekRem].compactMap { $0 }.min() ?? 100
    let level: QuotaLevel = minRem <= 10 ? .critical : (minRem <= 25 ? .warning : .normal)
    return (text, tooltip, level)
  }

  private func lookup(
    tool: String,
    profileName: String,
    loginEmail: String?,
    plan: String?,
    fallback: (AccountTool, AccountUsage)?
  ) -> QuotaInfo? {
    let now = checkedAt
    let email = loginEmail.flatMap(LiveQuota.normalized)
    let official = files.official.first {
      $0.tool == tool && $0.profile == profileName && (email == nil || $0.email.flatMap(LiveQuota.normalized) == email)
    }

    // 1. Quotlet 实时额度（2 分钟内写过才算数）
    if let at = files.quotletAt, now.timeIntervalSince(at) <= LiveQuota.quotletMaxAge {
      let matches = files.quotlet.filter { a in
        guard a.tool == tool else { return false }
        if let plan, let candidatePlan = a.plan,
           candidatePlan.caseInsensitiveCompare(plan) != .orderedSame { return false }
        if let email, let mail = a.email.flatMap(LiveQuota.normalized) { return mail == email }
        return email == nil && a.profile == profileName
      }
      let samePlan = matches.filter {
        guard let plan else { return false }
        return $0.plan?.caseInsensitiveCompare(plan) == .orderedSame
      }
      let hit = matches.first { $0.profile == profileName }
        ?? (samePlan.count == 1 ? samePlan.first : nil)
        ?? (matches.count == 1 ? matches.first : nil)
      if let hit {
        let windows = LiveQuota.live(hit.windows, now: now)
        if !windows.isEmpty {
          return QuotaInfo(tool: tool, email: hit.email, windows: windows, source: .quotlet(generatedAt: at))
        }
      }
    }

    // 2. 退回调用方刚刷回的内存数据（例如用户在「账号与额度」页刚点完刷新）
    if let (fallbackTool, accountUsage) = fallback, let rawUsage = accountUsage.usage {
      let parsed = LiveQuota.officialWindows(tool: fallbackTool, usage: rawUsage, observedAt: accountUsage.observedAt)
      let windows = LiveQuota.live(parsed, now: now)
      if !windows.isEmpty {
        return QuotaInfo(
          tool: tool,
          email: accountUsage.email,
          windows: windows,
          source: .official(observedAt: accountUsage.observedAt),
          pausedUntil: accountUsage.cooldownUntil,
          stale: accountUsage.stale
        )
      }
    }

    // 3. 退回磁盘上的官方缓存（只读文件，不联网）
    guard let official else { return nil }
    let windows = LiveQuota.live(official.windows, now: now)
    guard !windows.isEmpty else { return nil }
    return QuotaInfo(
      tool: tool,
      email: official.email,
      windows: windows,
      source: .official(observedAt: official.observedAt),
      pausedUntil: official.pausedUntil,
      stale: official.stale
    )
  }

  /// 去掉已经过了重置时间的窗口（那份百分比已经作废）
  private static func live(_ windows: [QuotaWindow], now: Date) -> [QuotaWindow] {
    windows.filter { w in
      guard let r = w.resetsAt else { return true }
      return r > now
    }
  }

  nonisolated private static func normalized(_ email: String) -> String? {
    let s = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return s.isEmpty ? nil : s
  }

  // MARK: 读文件（后台线程）

  nonisolated private static func readFiles() -> QuotaFiles {
    var out = QuotaFiles()
    // 「设置 → 权限」里停用的工具不显示额度（知量文件和官方缓存都跳过）
    let disabled = HaiyinPaths.disabledTools()

    if let root = readJSON(quotletFile) {
      out.quotletAt = date(root["generated_at"])
      for item in (root["accounts"] as? [[String: Any]]) ?? [] {
        guard let tool = item["tool"] as? String, !disabled.contains(tool) else { continue }
        let windows: [QuotaWindow] = ((item["windows"] as? [[String: Any]]) ?? []).compactMap { w in
          guard let id = w["id"] as? String, let used = number(w["used_percent"]) else { return nil }
          return QuotaWindow(
            kind: QuotaWindow.kind(of: id),
            name: id,
            group: w["group"] as? String,
            usedPercent: used,
            resetsAt: date(w["resets_at"]),
            estimated: (w["estimated"] as? Bool) ?? false
          )
        }
        out.quotlet.append(ParsedAccount(
          tool: tool,
          email: item["email"] as? String,
          profile: item["profile"] as? String,
          plan: item["plan"] as? String,
          windows: windows,
          observedAt: out.quotletAt,
          pausedUntil: nil,
          stale: false
        ))
      }
    }

    for tool in AccountTool.allCases where !disabled.contains(tool.rawValue) {
      let path = AccountPaths.rootDir.appendingPathComponent("usage-\(tool.rawValue).json").path
      guard let root = readJSON(path) else { continue }
      for item in (root["accounts"] as? [[String: Any]]) ?? [] {
        guard let profile = item["profile"] as? String else { continue }
        let observed = date(item["last_success_at"]) ?? date(item["observed_at"])
        let usage = item["usage"] as? [String: Any]
        out.official.append(ParsedAccount(
          tool: tool.rawValue,
          email: item["email"] as? String,
          profile: profile,
          plan: item["plan"] as? String,
          windows: usage.map { officialWindows(tool: tool, usage: $0, observedAt: observed) } ?? [],
          observedAt: observed,
          pausedUntil: date(item["cooldown_until"]),
          stale: (item["stale"] as? Bool) ?? false
        ))
      }
    }
    return out
  }

  /// 把三家官方原始额度换算成统一的「已用」窗口
  nonisolated private static func officialWindows(tool: AccountTool, usage: [String: Any], observedAt: Date?) -> [QuotaWindow] {
    switch tool {
    case .claude:
      var out: [QuotaWindow] = []
      for (key, kind) in [("five_hour", QuotaWindow.Kind.fiveHour), ("seven_day", .week)] {
        guard let w = usage[key] as? [String: Any],
              let used = number(w["utilization_precise"]) ?? number(w["utilization"]) else { continue }
        out.append(QuotaWindow(kind: kind, name: key, usedPercent: used, resetsAt: date(w["resets_at"]), estimated: false))
      }
      if out.isEmpty, let limits = usage["limits"] as? [[String: Any]] {
        for l in limits {
          let k = (l["kind"] as? String) ?? ""
          let kind: QuotaWindow.Kind = k == "session" ? .fiveHour : (k == "weekly_all" ? .week : .other)
          guard kind != .other, let used = number(l["percent_precise"]) ?? number(l["percent"]) else { continue }
          out.append(QuotaWindow(kind: kind, name: k, usedPercent: used, resetsAt: date(l["resets_at"]), estimated: false))
        }
      }
      return out

    case .codex:
      guard let rl = usage["rate_limit"] as? [String: Any] else { return [] }
      var out: [QuotaWindow] = []
      for (key, fallback) in [("primary_window", QuotaWindow.Kind.fiveHour), ("secondary_window", .week)] {
        guard let w = rl[key] as? [String: Any], let used = number(w["used_percent"]) else { continue }
        let seconds = number(w["limit_window_seconds"]) ?? 0
        let kind: QuotaWindow.Kind = seconds >= 86_400 ? .week : (seconds > 0 ? .fiveHour : fallback)
        var reset: Date?
        if let epoch = number(w["reset_at"]), epoch > 0 {
          reset = Date(timeIntervalSince1970: epoch)
        } else if let after = number(w["reset_after_seconds"]), let observedAt {
          reset = observedAt.addingTimeInterval(after)
        }
        out.append(QuotaWindow(kind: kind, name: key, usedPercent: used, resetsAt: reset, estimated: false))
      }
      return out

    case .agy:
      // agy 原始数据是「剩余」，这里换算成「已用」
      var out: [QuotaWindow] = []
      let groups = ((usage["command"] as? [String: Any])?["data"] as? [String: Any])?["groups"] as? [[String: Any]] ?? []
      for g in groups {
        let groupName = g["name"] as? String
        for b in (g["buckets"] as? [[String: Any]]) ?? [] {
          if (b["disabled"] as? Bool) == true { continue }
          guard let remaining = number(b["remaining_fraction"]) else { continue }
          let id = (b["window"] as? String) ?? (b["id"] as? String) ?? ""
          out.append(QuotaWindow(
            kind: QuotaWindow.kind(of: id),
            name: id,
            group: groupName,
            usedPercent: (1 - remaining) * 100,
            resetsAt: date(b["reset_time"]),
            estimated: false
          ))
        }
      }
      if out.isEmpty, let response = usage["response"] as? String {
        // 兜底：解析文字表格「分组\t窗口名\t剩余%\t重置时间」
        for line in response.split(separator: "\n") {
          let cols = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
          guard cols.count >= 3, cols[2].hasSuffix("%"),
                let remaining = Double(cols[2].dropLast()) else { continue }
          let name = cols[1].lowercased()
          let kind: QuotaWindow.Kind = name.contains("week") ? .week : (name.contains("five") ? .fiveHour : .other)
          out.append(QuotaWindow(
            kind: kind,
            name: cols[1],
            group: cols[0],
            usedPercent: 100 - remaining,
            resetsAt: cols.count >= 4 ? date(cols[3]) : nil,
            estimated: false
          ))
        }
      }
      return out
    }
  }

  nonisolated private static func readJSON(_ path: String) -> [String: Any]? {
    guard let data = FileManager.default.contents(atPath: path), !data.isEmpty else { return nil }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
  }

  nonisolated private static func number(_ v: Any?) -> Double? {
    // 注意：JSON 的 0 / 1 在 Swift 里也能 `is Bool`，必须按 CFBoolean 类型区分真正的 true / false
    if let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { return n.doubleValue }
    if let s = v as? String { return Double(s) }
    return nil
  }

  /// 兼容「2026-12-11T12:00:00+08:00」「…Z」和带 6 位小数秒的写法
  nonisolated private static func date(_ v: Any?) -> Date? {
    guard let raw = v as? String, !raw.isEmpty else { return nil }
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime]
    if let d = f.date(from: raw) { return d }
    let trimmed = raw.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression)
    return f.date(from: trimmed)
  }
}

// MARK: - 分段额度条（T35，对齐 Quotlet 样式）

/// Quotlet 风格分段圆角短横条 + 时间已过竖线 + 剩余时间倒计时。
/// 零依赖纯 SwiftUI 绘制，供会话右栏「会话概览」与「账号与额度」页共用。
struct QuotaBar: View {
  var title: String
  var usedPercent: Double
  var resetsAt: Date? = nil
  var windowDuration: TimeInterval? = nil
  var estimated: Bool = false
  var now: Date = Date()
  var barHeight: CGFloat = 5

  init(
    title: String,
    usedPercent: Double,
    resetsAt: Date? = nil,
    windowDuration: TimeInterval? = nil,
    estimated: Bool = false,
    now: Date = Date(),
    barHeight: CGFloat = 5
  ) {
    self.title = title
    self.usedPercent = usedPercent
    self.resetsAt = resetsAt
    self.windowDuration = windowDuration
    self.estimated = estimated
    self.now = now
    self.barHeight = barHeight
  }

  init(
    window: QuotaWindow,
    title: String? = nil,
    now: Date = Date(),
    barHeight: CGFloat = 5
  ) {
    self.title = title ?? window.displayTitle
    self.usedPercent = window.usedPercent
    self.resetsAt = window.resetsAt
    self.windowDuration = window.windowDuration
    self.estimated = window.estimated
    self.now = now
    self.barHeight = barHeight
  }

  private var clampedPercent: Double { min(max(usedPercent, 0), 100) }
  private var level: QuotaLevel { QuotaLevel(percent: clampedPercent) }

  private var elapsed: Double? {
    guard let resetsAt, let windowDuration, windowDuration > 0 else { return nil }
    return min(1, max(0, 1 - resetsAt.timeIntervalSince(now) / windowDuration))
  }

  private var visibleMarker: Double? {
    guard let m = elapsed, m > 0.01, m < 0.99 else { return nil }
    return m
  }

  private var barTooltip: String? {
    guard let m = elapsed else { return nil }
    return "竖线：时间已过 \(Int((m * 100).rounded()))%"
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      HStack(alignment: .firstTextBaseline, spacing: 6) {
        Text(title)
          .font(.system(size: 11))
          .foregroundStyle(.secondary)
          .lineLimit(1)
        Spacer(minLength: 4)
        Text("\(estimated ? "≈" : "")\(QuotaInfo.percent(usedPercent))%")
          .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
          .foregroundStyle(clampedPercent <= 0 ? .secondary : level.valueColor)
      }

      SegmentedBar(
        fraction: clampedPercent / 100.0,
        marker: visibleMarker,
        color: level.barColor,
        height: barHeight
      )
      .help(barTooltip ?? "")

      if let resetsAt {
        let remaining = resetsAt.timeIntervalSince(now)
        if remaining > 0 {
          HStack(alignment: .firstTextBaseline, spacing: 0) {
            Text("还有 ")
              .font(.system(size: 10.5))
              .foregroundStyle(.secondary)
            Text(QuotaInfo.countdownDuration(remaining))
              .font(.system(size: 11, weight: .semibold).monospacedDigit())
              .foregroundStyle(DS.quotaTime)
            Text(" · \(QuotaInfo.resetClock(resetsAt, now: now))")
              .font(.system(size: 10.5).monospacedDigit())
              .foregroundStyle(.secondary)
          }
          .lineLimit(1)
          .minimumScaleFactor(0.88)
          .help("\(QuotaInfo.clock(resetsAt)) 重置")
        } else {
          Text("已到重置时间，等待刷新")
            .font(.system(size: 10.5))
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
      }
    }
  }

  /// 20 段圆角短横条 + 时间已过竖线刻度（样式与算法对齐 Quotlet UsageBar）
  private struct SegmentedBar: View {
    @Environment(\.colorScheme) private var colorScheme
    let fraction: Double
    let marker: Double?
    let color: Color
    let height: CGFloat

    private static let segmentCount = 20

    private var filledCount: Int {
      guard fraction > 0 else { return 0 }
      let count = (min(fraction, 1) * Double(Self.segmentCount)).rounded()
      return max(1, Int(count))
    }

    var body: some View {
      GeometryReader { g in
        let w = g.size.width
        ZStack(alignment: .leading) {
          Canvas { context, size in
            // 引用 colorScheme 确保主题切换时 Canvas 立即重绘动态色
            _ = colorScheme
            let count = Self.segmentCount
            let gap = min(2, size.width / CGFloat(count * 2))
            let segW = max(1, (size.width - gap * CGFloat(count - 1)) / CGFloat(count))
            let filled = filledCount

            for i in 0..<count {
              let x = CGFloat(i) * (segW + gap)
              let rect = CGRect(x: x, y: 0, width: segW, height: size.height)
              let radius = min(rect.width, rect.height) / 2
              let path = Path(roundedRect: rect, cornerRadius: radius)
              context.fill(path, with: .color(i < filled ? color : DS.quotaTrack))
            }
          }
          .frame(height: height)

          if let m = marker {
            Rectangle()
              .fill(DS.quotaMarker)
              .frame(width: 1, height: height + 6)
              .offset(x: min(max(0, w - 1), max(0, m * w - 0.5)))
          }
        }
        .frame(height: g.size.height)
      }
      // 固定保留竖线上下留白，双列并排时左右两条进度条中轴线严丝合缝对齐
      .frame(height: height + 6)
    }
  }
}

// MARK: - 小标签

/// 会话后面的额度小标签，如「5h 41%」；超过 90% 变橙、见底变红
struct QuotaTag: View {
  var info: QuotaInfo
  var compact = false

  private var tint: Color {
    switch info.level {
    case 2: .red
    case 1: .orange
    default: .secondary
    }
  }

  var body: some View {
    if let label = info.label {
      HStack(spacing: 3) {
        if !compact {
          Image(systemName: "gauge.with.needle")
            .font(.system(size: 9, weight: .medium))
        }
        Text(label)
          .font(.system(size: compact ? 10 : 10.5, weight: .medium).monospacedDigit())
          .lineLimit(1)
      }
      .foregroundStyle(tint)
      .padding(.horizontal, compact ? 4.5 : 6)
      .padding(.vertical, compact ? 0.5 : 1.5)
      .background(
        Capsule().fill(info.level > 0 ? tint.opacity(0.13) : DS.subtleFill)
      )
      .fixedSize()
    }
  }
}
