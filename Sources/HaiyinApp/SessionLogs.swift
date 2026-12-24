import AppKit
import HaiyinCore
import Foundation
import ImageIO

/// 会话时长与 Token 统计（agy / Claude Code / Codex / OpenCode 四种格式统一汇总）
struct SessionStats: Hashable {
  var startedAt: Date?
  var lastAt: Date?
  var contextTokens: Int = 0       // 最后一轮上下文窗口占用（输入 + 缓存读取/写入）
  var totalInputTokens: Int = 0    // 累计输入（含缓存，保留旧字段兼容）
  var totalOutputTokens: Int = 0   // 累计输出（保留旧字段兼容）
  var totalCacheRead: Int = 0      // 累计缓存命中（保留旧字段兼容）
  var totalTokensOverride: Int?    // Codex 直接给 total_tokens 时优先用
  var tokenUsage: SessionTokenUsage?  // 来自 HaiyinCore/TokenStats（SQLite 持久化 + 增量解析）或 OpenCode 本地库
  var reasoningIncludedInOutput: Bool = true  // Codex 的 output_tokens 已含 reasoning；OpenCode 分开计
  var model: String?

  var totalTokens: Int {
    if let u = tokenUsage {
      let sum = reasoningIncludedInOutput ? u.totalTokens : (u.totalTokens + u.reasoningTokens)
      if sum > 0 { return sum }
    }
    if let o = totalTokensOverride, o > 0 { return o }
    return totalInputTokens + totalOutputTokens
  }

  /// 是否有任意大于 0 的分项可供右栏明细块展示
  var hasTokenBreakdown: Bool {
    guard let u = tokenUsage else { return false }
    return u.inputTokens > 0
      || u.outputTokens > 0
      || u.cacheReadTokens > 0
      || u.cacheWriteTokens > 0
      || u.reasoningTokens > 0
  }

  var hasTokens: Bool { totalTokens > 0 || contextTokens > 0 }

  func duration(working: Bool, now: Date = Date()) -> TimeInterval? {
    guard let start = startedAt else { return nil }
    let end = working ? now : (lastAt ?? now)
    let diff = end.timeIntervalSince(start)
    return diff >= 0 ? diff : nil
  }

  static func formatTokens(_ n: Int) -> String {
    if n < 1_000 { return "\(n)" }
    if n < 100_000 { return String(format: "%.1fk", Double(n) / 1_000) }
    if n < 1_000_000 { return "\(n / 1_000)k" }
    return String(format: "%.2fM", Double(n) / 1_000_000)
  }

  static func formatDuration(_ s: TimeInterval) -> String {
    let n = max(0, Int(s))
    if n < 60 { return "\(n)s" }
    if n < 3600 { return "\(n / 60)m" }
    let h = n / 3600
    let m = (n % 3600) / 60
    return m > 0 ? "\(h)h \(m)m" : "\(h)h"
  }
}

/// 工具调用归一后的中文动作类别（三家 CLI 工具名统一映射）
enum ToolKind: String, Hashable, CaseIterable {
  case read
  case edit
  case create
  case run
  case search
  case steps
  case web
  case other

  /// 展开行里的动作类别名
  var label: String {
    switch self {
    case .read: "读取"
    case .edit: "修改"
    case .create: "新建"
    case .run: "运行"
    case .search: "搜索"
    case .steps: "步骤清单"
    case .web: "网页"
    case .other: "其他"
    }
  }

  /// 摘要行里的紧凑动词
  var shortLabel: String {
    switch self {
    case .read: "读"
    case .edit: "改"
    case .create: "新建"
    case .run: "运行"
    case .search: "搜索"
    case .steps: "步骤"
    case .web: "网页"
    case .other: "其他"
    }
  }

  /// 对应的 SF Symbol 图标名
  var symbol: String {
    switch self {
    case .read: "doc.text"
    case .edit: "pencil"
    case .create: "doc.badge.plus"
    case .run: "terminal"
    case .search: "magnifyingglass"
    case .steps: "checklist"
    case .web: "globe"
    case .other: "wrench"
    }
  }

  /// 连续 ≥ 2 次是否合并显示（仅读取与搜索合并，修改和运行不合并）
  var isMergeable: Bool { self == .read || self == .search }

  /// 三家工具名归一纯函数（覆盖 Claude Code / Codex / agy 真实会话与标准工具名）
  static func classify(tool: String, name: String) -> ToolKind {
    let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !lower.isEmpty else { return .other }

    switch lower {
    // 读取
    case "read", "read_file", "view_file", "view_file_outline", "view_code_item",
         "notebookread", "list_dir", "ls":
      return .read

    // 修改
    case "edit", "multiedit", "notebookedit",
         "edit_file", "replace_file_content", "multi_replace_file_content",
         "apply_patch", "replace_in_file":
      return .edit

    // 新建
    case "write", "write_file", "write_to_file", "create_file":
      return .create

    // 运行
    case "bash",
         "run_command", "command_status", "send_command_input",
         "exec", "exec_command", "shell", "shell_command", "local_shell_call", "js", "write_stdin":
      return .run

    // 搜索
    case "grep", "glob", "toolsearch",
         "grep_search", "find_by_name", "list_resources",
         "grep_files", "find_files", "search":
      return .search

    // 步骤清单
    case "todowrite", "taskcreate", "taskupdate", "tasklist", "taskget",
         "update_steps", "update_plan":
      return .steps

    // 网页
    case "websearch", "webfetch",
         "search_web", "read_url_content", "browser_subagent", "open_browser_url",
         "web_search", "web_search_call", "open_url":
      return .web

    default:
      if lower.hasPrefix("mcp_chrome_devtools_") || lower.contains("browser") {
        return .web
      }
      if lower.contains("search") && !lower.contains("web") {
        return .search
      }
      return .other
    }
  }
}

/// 修改/新建文件展开后展示的单行改动
struct DiffLine: Hashable, Identifiable {
  enum Kind: Hashable { case added, removed, context }
  var id: Int
  var kind: Kind
  var text: String
}

/// 工具调用执行结果状态（不存输出全文，只保留成败与退出码）
enum ToolStatus: Hashable {
  case pending
  case ok
  case failed(exitCode: Int?)

  var isFailed: Bool {
    if case .failed = self { return true }
    return false
  }
}

/// 从修改/新建参数里提取的增删行数与预览改动行（预览最多 40 行）
struct DiffStat: Hashable {
  static let maxLines = 40

  var added: Int
  var removed: Int
  var lines: [DiffLine]
  var overflow: Int

  static func from(tool: String, name: String, rawArgs: Any?) -> DiffStat? {
    let kind = ToolKind.classify(tool: tool, name: name)
    guard kind == .edit || kind == .create else { return nil }
    let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

    // 1. Codex apply_patch（可能是纯字符串或 JSON 里的 patch / input 字段）
    if lower == "apply_patch" {
      if let s = rawArgs as? String, !s.isEmpty {
        return fromApplyPatch(s)
      }
      if let dict = parseDict(rawArgs) {
        if let patch = (dict["patch"] as? String) ?? (dict["input"] as? String), !patch.isEmpty {
          return fromApplyPatch(patch)
        }
      }
      return nil
    }

    guard let dict = parseDict(rawArgs) else { return nil }

    // 2. 新建/整文件写入：Claude Write / agy write_file / write_to_file / Codex write_file
    if kind == .create {
      if let content = (dict["content"] as? String)
        ?? (dict["Content"] as? String)
        ?? (dict["CodeContent"] as? String) {
        return fromCreatedContent(content)
      }
      return nil
    }

    // 3. 多处修改：Claude MultiEdit / agy edit_file(Edits) / multi_replace_file_content(ReplacementChunks)
    if let edits = parseDictArray(dict["edits"] ?? dict["Edits"] ?? dict["ReplacementChunks"]), !edits.isEmpty {
      var pairs: [(String, String)] = []
      for item in edits {
        let old = (item["old_string"] as? String)
          ?? (item["Target"] as? String)
          ?? (item["TargetContent"] as? String)
          ?? ""
        let new = (item["new_string"] as? String)
          ?? (item["Replacement"] as? String)
          ?? (item["ReplacementContent"] as? String)
          ?? ""
        pairs.append((old, new))
      }
      return fromPairs(pairs)
    }

    // 4. 单处修改：Claude Edit / agy edit_file / replace_file_content
    if let old = (dict["old_string"] as? String)
      ?? (dict["Target"] as? String)
      ?? (dict["TargetContent"] as? String) {
      let new = (dict["new_string"] as? String)
        ?? (dict["Replacement"] as? String)
        ?? (dict["ReplacementContent"] as? String)
        ?? ""
      return fromOldNew(old: old, new: new)
    }

    // 5. NotebookEdit 等只给 new_source 的情况
    if let newSource = dict["new_source"] as? String {
      return fromCreatedContent(newSource)
    }

    return nil
  }

  /// 从 Codex apply_patch 文本中提取第一个被改/新建/删除的文件路径
  static func extractApplyPatchPath(_ rawArgs: Any?) -> String? {
    let patch: String?
    if let s = rawArgs as? String {
      patch = s
    } else if let d = parseDict(rawArgs) {
      patch = (d["patch"] as? String) ?? (d["input"] as? String)
    } else {
      patch = nil
    }
    guard let text = patch else { return nil }
    let prefixes = ["*** Update File: ", "*** Add File: ", "*** Delete File: "]
    for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
      let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
      for p in prefixes where line.hasPrefix(p) {
        let path = String(line.dropFirst(p.count)).trimmingCharacters(in: .whitespaces)
        if !path.isEmpty { return path }
      }
    }
    return nil
  }

  static func fromCreatedContent(_ content: String) -> DiffStat {
    let rows = splitLines(content)
    let limit = min(rows.count, maxLines)
    let diffLines = (0..<limit).map { DiffLine(id: $0, kind: .added, text: rows[$0]) }
    return DiffStat(
      added: rows.count,
      removed: 0,
      lines: diffLines,
      overflow: max(0, rows.count - maxLines)
    )
  }

  static func fromOldNew(old: String, new: String) -> DiffStat {
    fromPairs([(old, new)])
  }

  static func fromPairs(_ pairs: [(String, String)]) -> DiffStat {
    var totalAdded = 0
    var totalRemoved = 0
    var allLines: [(DiffLine.Kind, String)] = []

    for (old, new) in pairs {
      let part = computePairDiff(oldLines: splitLines(old), newLines: splitLines(new))
      totalAdded += part.added
      totalRemoved += part.removed
      allLines.append(contentsOf: part.lines)
    }

    let kept = allLines.prefix(maxLines).enumerated().map { idx, item in
      DiffLine(id: idx, kind: item.0, text: item.1)
    }
    return DiffStat(
      added: totalAdded,
      removed: totalRemoved,
      lines: kept,
      overflow: max(0, allLines.count - maxLines)
    )
  }

  static func fromApplyPatch(_ patch: String) -> DiffStat {
    var added = 0
    var removed = 0
    var collected: [(DiffLine.Kind, String)] = []
    var totalDisplayLines = 0

    for sub in patch.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false) {
      let line = String(sub)
      if line.hasPrefix("*** ") || line.hasPrefix("@@") { continue }
      if line.hasPrefix("+") && !line.hasPrefix("+++") {
        added += 1
        totalDisplayLines += 1
        if collected.count < maxLines {
          collected.append((.added, String(line.dropFirst())))
        }
      } else if line.hasPrefix("-") && !line.hasPrefix("---") {
        removed += 1
        totalDisplayLines += 1
        if collected.count < maxLines {
          collected.append((.removed, String(line.dropFirst())))
        }
      } else if line.hasPrefix(" ") {
        totalDisplayLines += 1
        if collected.count < maxLines {
          collected.append((.context, String(line.dropFirst())))
        }
      }
    }

    let kept = collected.enumerated().map { idx, item in
      DiffLine(id: idx, kind: item.0, text: item.1)
    }
    return DiffStat(
      added: added,
      removed: removed,
      lines: kept,
      overflow: max(0, totalDisplayLines - maxLines)
    )
  }

  private static func splitLines(_ text: String) -> [String] {
    guard !text.isEmpty else { return [] }
    let norm = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    var parts = norm.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    if parts.last == "" && norm.hasSuffix("\n") {
      parts.removeLast()
    }
    return parts
  }

  private static func computePairDiff(oldLines: [String], newLines: [String])
    -> (added: Int, removed: Int, lines: [(DiffLine.Kind, String)]) {
    // 先剥离公共前后缀，大幅缩小比对范围
    var prefix = 0
    let minLen = min(oldLines.count, newLines.count)
    while prefix < minLen && oldLines[prefix] == newLines[prefix] {
      prefix += 1
    }
    var suffix = 0
    while suffix < (minLen - prefix)
      && oldLines[oldLines.count - 1 - suffix] == newLines[newLines.count - 1 - suffix] {
      suffix += 1
    }

    let midOld = Array(oldLines[prefix..<(oldLines.count - suffix)])
    let midNew = Array(newLines[prefix..<(newLines.count - suffix)])
    if midOld.isEmpty && midNew.isEmpty {
      return (0, 0, [])
    }

    var rawOps: [(DiffLine.Kind, String)] = []
    if prefix > 0 {
      rawOps.append((.context, oldLines[prefix - 1]))
    }

    var added = 0
    var removed = 0
    let n = midOld.count
    let m = midNew.count

    if n * m <= 40_000 {
      // 小片段用 LCS 精确算出每行增删，改了哪几行一目了然
      var dp = Array(repeating: Array(repeating: 0, count: m + 1), count: n + 1)
      for i in stride(from: n - 1, through: 0, by: -1) {
        for j in stride(from: m - 1, through: 0, by: -1) {
          if midOld[i] == midNew[j] {
            dp[i][j] = dp[i + 1][j + 1] + 1
          } else {
            dp[i][j] = max(dp[i + 1][j], dp[i][j + 1])
          }
        }
      }
      var i = 0
      var j = 0
      while i < n || j < m {
        if i < n && j < m && midOld[i] == midNew[j] {
          rawOps.append((.context, midOld[i]))
          i += 1
          j += 1
        } else if j < m && (i == n || dp[i][j + 1] >= dp[i + 1][j]) {
          rawOps.append((.added, midNew[j]))
          added += 1
          j += 1
        } else {
          rawOps.append((.removed, midOld[i]))
          removed += 1
          i += 1
        }
      }
    } else {
      // 超大改动块退化为 O(N) 直接输出删/增，防止大会话卡顿
      removed = n
      added = m
      for line in midOld.prefix(maxLines) { rawOps.append((.removed, line)) }
      for line in midNew.prefix(maxLines) { rawOps.append((.added, line)) }
    }

    if suffix > 0 {
      rawOps.append((.context, oldLines[oldLines.count - suffix]))
    }

    // 仅保留紧邻增删行前后最多 1 行上下文，避免未改动代码挤占 diff 预览区
    var out: [(DiffLine.Kind, String)] = []
    var lastKept = -1
    for idx in rawOps.indices {
      let kind = rawOps[idx].0
      let nearChange: Bool = {
        if kind != .context { return true }
        if idx > 0 && rawOps[idx - 1].0 != .context { return true }
        if idx + 1 < rawOps.count && rawOps[idx + 1].0 != .context { return true }
        return false
      }()
      if nearChange {
        if lastKept >= 0 && idx > lastKept + 1 {
          out.append((.context, "…"))
        }
        out.append(rawOps[idx])
        lastKept = idx
      }
    }
    return (added, removed, out)
  }

  private static func parseDict(_ raw: Any?) -> [String: Any]? {
    if let d = raw as? [String: Any] { return d }
    if let str = raw as? String, let data = str.data(using: .utf8) {
      return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
    return nil
  }

  private static func parseDictArray(_ raw: Any?) -> [[String: Any]]? {
    if let arr = raw as? [[String: Any]] { return arr }
    if let str = raw as? String, let data = str.data(using: .utf8) {
      return (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]]
    }
    return nil
  }
}

/// 展开列表中显示的一行：单条操作，或连续同类（读取/搜索）合并行
enum ToolDisplayRow: Hashable, Identifiable {
  case single(ToolStep)
  case group(id: Int, kind: ToolKind, steps: [ToolStep])

  var id: Int {
    switch self {
    case .single(let step): step.id
    case .group(let id, _, _): id
    }
  }
}

/// 会话处于 working 时，底栏状态行展示的当前活动摘要
struct WorkingActivity: Equatable {
  /// 最新一个未完成工具的说明（优先 note，无则取工具名）
  var toolLabel: String?
  /// 最新一个未完成工具的命令或目标（运行类带 `$ ` 前缀，读/改文件类为路径原文）
  var command: String? = nil
  /// 最新一个未完成工具的开始时间（用于第 1 行步骤计时）
  var stepStartedAt: Date? = nil
  /// 本轮开始时间（时间线最后一条用户消息的时间）
  var roundStartedAt: Date?
  /// 本轮累计输出 token 数（最后一条用户消息之后所有 AI 回复与工具调用的 output_tokens 之和）
  var roundOutputTokens: Int = 0
}

/// 单次工具调用的摘要（T135 改版：类别归一、相对路径、diff、结果状态）
struct ToolStep: Hashable, Identifiable {
  var id: Int
  var name: String
  var detail: String?
  var kind: ToolKind = .other
  var target: String? = nil
  var added: Int? = nil
  var removed: Int? = nil
  var diffLines: [DiffLine] = []
  var diffOverflow: Int = 0
  var status: ToolStatus = .pending
  var callId: String? = nil
  /// 工具附带的中文/简短说明（如 Claude Bash 的 input.description）
  var note: String? = nil
  /// 该次工具调用在会话日志中的开始时间（供运行中工具行计时）
  var startedAt: Date? = nil

  /// 计时展示格式
  enum ElapsedStyle: Equatable {
    /// `m:ss`，例如 `0:05`、`1:43`（默认）
    case colon
    /// 终端风格：不到 60 秒 `20s`，满 60 秒 `1m 2s`
    case units
  }

  /// 把已用秒数格式化为 `m:ss` 或 `1m 2s`（负数归零）
  static func formatElapsed(_ interval: TimeInterval, style: ElapsedStyle = .colon) -> String {
    let total = max(0, Int(interval))
    switch style {
    case .colon:
      return String(format: "%d:%02d", total / 60, total % 60)
    case .units:
      if total < 60 { return "\(total)s" }
      return "\(total / 60)m \(total % 60)s"
    }
  }

  /// 提取正在运行工具的第 2 行展示文本：运行类带 `$ ` 前缀，读/改文件类取目标路径原文
  private static func commandText(for step: ToolStep) -> String? {
    let trimmedTarget = step.target?.trimmingCharacters(in: .whitespacesAndNewlines)
    let trimmedDetail = step.detail?.trimmingCharacters(in: .whitespacesAndNewlines)
    let raw: String?
    if step.kind == .run {
      let candidates = [trimmedDetail, trimmedTarget].compactMap { $0 }.filter { !$0.isEmpty }
      raw = candidates.max(by: { $0.count < $1.count })
    } else if let t = trimmedTarget, !t.isEmpty {
      raw = t
    } else if let d = trimmedDetail, !d.isEmpty {
      raw = d
    } else {
      raw = nil
    }
    guard let raw else { return nil }
    if step.kind == .run {
      return raw.hasPrefix("$ ") ? raw : "$ \(raw)"
    }
    return raw
  }

  /// 从时间线里提取当前 working 状态要显示的「正在做什么」、具体命令、步骤开始时间、本轮开始时间与本轮输出 token
  static func workingActivity(from items: [TimelineItem]) -> WorkingActivity {
    var roundStartedAt: Date?
    var activeToolLabel: String?
    var activeCommand: String?
    var stepStartedAt: Date?
    var roundOutputTokens = 0

    // 倒序扫到最后一条用户消息为止：只看本轮未完成工具与本轮输出 token，避免捞到上一轮历史残留
    for item in items.reversed() {
      if item.role == .user {
        roundStartedAt = item.date
        break
      }
      if item.outputTokens > 0 {
        roundOutputTokens += item.outputTokens
      }
      if activeToolLabel == nil && item.role == .tools {
        if let pending = item.tools.last(where: { $0.status == .pending && !AgentQuestionParser.isQuestionToolName($0.name) }) {
          if let note = pending.note, !note.isEmpty {
            activeToolLabel = note
          } else if !pending.name.isEmpty {
            activeToolLabel = pending.name
          } else {
            activeToolLabel = pending.kind.label
          }
          activeCommand = commandText(for: pending)
          stepStartedAt = pending.startedAt
        }
      }
    }

    return WorkingActivity(
      toolLabel: activeToolLabel,
      command: activeCommand,
      stepStartedAt: stepStartedAt,
      roundStartedAt: roundStartedAt,
      roundOutputTokens: roundOutputTokens
    )
  }

  /// 把路径改成相对工作目录的路径；不在工作目录下则用 ~ 缩写
  static func relativePath(_ path: String, base: String) -> String {
    relativePath(path, bases: base.isEmpty ? [] : [base])
  }

  /// 支持多基准目录（例如 worktree 副本根与会话目录），优先匹配最长的目录前缀
  static func relativePath(_ path: String, bases: [String]) -> String {
    let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return trimmed }
    // 本身就是相对路径时直接返回
    guard trimmed.hasPrefix("/") || trimmed.hasPrefix("~/") || trimmed == "~" else {
      return trimmed
    }

    let expanded = URL(fileURLWithPath: Paths.expand(trimmed)).standardizedFileURL.path
    let normalizedPath = stripPrivatePrefix(expanded)

    let sortedBases = bases
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
      .map { stripPrivatePrefix(URL(fileURLWithPath: Paths.expand($0)).standardizedFileURL.path) }
      .sorted { $0.count > $1.count }

    for b in sortedBases {
      let cleanBase = b.hasSuffix("/") ? String(b.dropLast()) : b
      guard !cleanBase.isEmpty else { continue }
      if normalizedPath == cleanBase {
        return "."
      }
      let prefix = cleanBase + "/"
      if normalizedPath.hasPrefix(prefix) {
        return String(normalizedPath.dropFirst(prefix.count))
      }
    }
    return Paths.pretty(expanded)
  }

  private static func stripPrivatePrefix(_ path: String) -> String {
    for link in ["/private/tmp", "/private/var", "/private/etc"] {
      if path == link || path.hasPrefix(link + "/") {
        return String(path.dropFirst("/private".count))
      }
    }
    return path
  }

  /// 连续 ≥ 2 次的读取或搜索合成一行；修改、新建、运行等其他类别不合并
  static func groupConsecutive(_ steps: [ToolStep]) -> [ToolDisplayRow] {
    var result: [ToolDisplayRow] = []
    var i = 0
    while i < steps.count {
      let cur = steps[i]
      if cur.kind.isMergeable {
        var j = i + 1
        while j < steps.count && steps[j].kind == cur.kind {
          j += 1
        }
        if j - i >= 2 {
          result.append(.group(id: cur.id, kind: cur.kind, steps: Array(steps[i..<j])))
        } else {
          result.append(.single(cur))
        }
        i = j
      } else {
        result.append(.single(cur))
        i += 1
      }
    }
    return result
  }

  /// 汇总各类别数量与失败数（按固定语义顺序展示）
  static func summaryCounts(_ steps: [ToolStep]) -> (counts: [(kind: ToolKind, count: Int)], failed: Int) {
    var byKind: [ToolKind: Int] = [:]
    var failed = 0
    for step in steps {
      byKind[step.kind, default: 0] += 1
      if step.status.isFailed { failed += 1 }
    }
    let ordered: [(kind: ToolKind, count: Int)] = ToolKind.allCases.compactMap { k in
      guard let c = byKind[k], c > 0 else { return nil }
      return (k, c)
    }
    return (ordered, failed)
  }

  /// 摘要纯文本，例如「读 18 · 改 4 · 运行 9 · 搜索 3 · 失败 1」
  static func summaryText(_ steps: [ToolStep]) -> String {
    let info = summaryCounts(steps)
    var parts = info.counts.map { "\($0.kind.shortLabel) \($0.count)" }
    if info.failed > 0 { parts.append("失败 \(info.failed)") }
    return parts.joined(separator: " · ")
  }

  /// 从输出片段快速解析退出码（只扫描前 600 字符，避免长输出拖慢解析）
  static func parseExitCode(in text: String) -> Int? {
    guard !text.isEmpty else { return nil }
    let head = text.count > 600 ? String(text.prefix(600)) : text
    let markers = [
      "Command exited with code ",
      "Process exited with code ",
      "Exit code: ",
      "Exit code ",
      "\"exit_code\":",
      "\"exitCode\":"
    ]
    var firstZero: Int?
    for marker in markers {
      var searchStart = head.startIndex
      while let range = head.range(of: marker, range: searchStart..<head.endIndex) {
        var idx = range.upperBound
        while idx < head.endIndex && (head[idx] == " " || head[idx] == "\t") {
          idx = head.index(after: idx)
        }
        let digitStart = idx
        if idx < head.endIndex && head[idx] == "-" {
          idx = head.index(after: idx)
        }
        let numStart = idx
        while idx < head.endIndex && head[idx].isASCII && head[idx].isNumber {
          idx = head.index(after: idx)
        }
        if idx > numStart, let code = Int(head[digitStart..<idx]) {
          if code != 0 { return code }
          firstZero = 0
        }
        searchStart = range.upperBound
      }
    }
    return firstZero
  }

  /// 解析 Codex function_call_output / custom_tool_call_output 的执行状态
  static func parseCodexOutputStatus(_ output: Any?) -> ToolStatus {
    var snippets: [String] = []
    if let s = output as? String {
      snippets.append(s)
    } else if let arr = output as? [[String: Any]] {
      for item in arr {
        if let t = item["text"] as? String { snippets.append(t) }
      }
    }
    guard !snippets.isEmpty else { return .ok }

    var sawZero = false
    for raw in snippets {
      let head = raw.count > 1200 ? String(raw.prefix(1200)) : raw
      if let code = parseExitCode(in: head) {
        if code != 0 { return .failed(exitCode: code) }
        sawZero = true
      }
      if head.contains("\"status\":\"rejected\"")
        || head.contains("apply_patch verification failed")
        || head.hasPrefix("Error:")
        || head.hasPrefix("error:") {
        return .failed(exitCode: nil)
      }
    }
    return sawZero ? .ok : .ok
  }

  /// 解析 agy GENERIC 条目的执行状态（RUNNING 保持 pending；DONE 再检查命令退出码；其他视为失败）
  static func parseAgyGenericStatus(status: String?, content: String?) -> ToolStatus? {
    guard let status, !status.isEmpty else { return nil }
    switch status.uppercased() {
    case "RUNNING", "PENDING":
      return .pending
    case "DONE":
      if let content, let code = parseExitCode(in: content), code != 0 {
        return .failed(exitCode: code)
      }
      return .ok
    default:
      let code = content.flatMap { parseExitCode(in: $0) }
      return .failed(exitCode: code == 0 ? nil : code)
    }
  }
}

/// 会话时间线的一项：用户指令、思考过程、正式回复、一串工具调用（默认折叠、可展开）或 AI 询问卡片
struct TimelineItem: Identifiable, Hashable {
  enum Role { case user, thinking, reply, tools, question }
  var id: Int
  var role: Role
  var text: String
  var date: Date?
  var count = 1
  var tools: [ToolStep] = []
  var images: [String] = []
  var docs: [String] = []
  var models: [String] = []
  /// 该条目累计的 AI 输出 token 数（来自会话日志 output_tokens，供本轮统计）
  var outputTokens = 0
  /// 是否为当前时间线里最新的一组工具调用（供会话页 `.working` 时自动展开）
  var isLatestTools = false
  /// 是否为当前时间线里最新的一段思考过程（供 `.working` 或末尾展示时默认展开）
  var isLatestThinking = false
  /// 是否来自 Claude 中途插话（attachment/queued_command），用于同内容普通 user 去重
  var fromQueuedCommand = false
  /// 该条目在会话 JSONL 文件中的起始行字节偏移（OpenCode SQLite 为 nil），用于缓存裁剪时同步推进 Page.start
  var byteOffset: UInt64? = nil
  /// 当 `role == .question` 时携带的结构化询问卡片内容
  var questionPrompt: AgentQuestionPrompt? = nil
}

/// 会话中出现或产出的 Markdown 文档
struct SessionDoc: Identifiable, Hashable {
  enum Source: String, Hashable {
    case mentioned  // 对话里提到
    case tool       // 工具读取或写入
    case artifact   // 会话目录产出（如 walkthrough.md）

    var label: String {
      switch self {
      case .mentioned: "对话提及"
      case .tool: "读写"
      case .artifact: "会话产物"
      }
    }
  }

  var path: String
  var source: Source
  var modified: Date?
  var size: Int64?
  var id: String { path }

  var filename: String { URL(fileURLWithPath: path).lastPathComponent }

  func displayPath(relativeTo baseDir: String?) -> String {
    if let base = baseDir, !base.isEmpty {
      let normBase = base.hasSuffix("/") ? base : base + "/"
      if path.hasPrefix(normBase) {
        return String(path.dropFirst(normBase.count))
      }
    }
    return Paths.pretty(path)
  }

  var sizeText: String? {
    guard let s = size else { return nil }
    if s < 1024 { return "\(s) B" }
    if s < 1024 * 1024 { return String(format: "%.1f KB", Double(s) / 1024.0) }
    return String(format: "%.1f MB", Double(s) / (1024.0 * 1024.0))
  }
}

/// 读三种会话文件（只读），时间线按需分批读取
enum SessionReader {
  private static let imgExts: Set<String> = ["png", "jpg", "jpeg", "webp", "gif"]
  private static let mdExts: Set<String> = ["md", "markdown", "mdx"]
  private static let modelExts: Set<String> = ["glb", "blend"]

  struct Page {
    var start: UInt64
    var end: UInt64
    var items: [TimelineItem]

    mutating func prepend(_ earlier: Page) {
      // 旧消息向负数编号，当前屏幕里的消息 ID 始终不变。
      var prefix = earlier.items
      let first = (items.first?.id ?? 0) - prefix.count
      let hasToolsInCurrent = items.contains(where: { $0.role == .tools })
      for i in prefix.indices {
        prefix[i].id = first + i
        if hasToolsInCurrent { prefix[i].isLatestTools = false }
      }
      items.insert(contentsOf: prefix, at: 0)
      start = earlier.start
    }

    mutating func append(_ delta: Page) {
      // 解析时带上了旧末项，可能补全了它的文字或工具步骤。
      if !items.isEmpty { items.removeLast() }
      items.append(contentsOf: delta.items)
      for i in items.indices where items[i].isLatestTools {
        items[i].isLatestTools = false
      }
      if let lastTools = items.lastIndex(where: { $0.role == .tools }) {
        items[lastTools].isLatestTools = true
      }
      end = delta.end
    }

    /// 缓存时间线过长时只保留尾部最近一段，并把 `start` 同步推进到新首条消息的行首字节偏移，保证切回后仍可继续上翻。
    func trimmedToTail(maxItems: Int) -> Page {
      guard maxItems > 0, items.count > maxItems else { return self }
      let target = items.count - maxItems
      func isValidCut(_ idx: Int) -> Bool {
        guard idx > 0, idx < items.count,
              let off = items[idx].byteOffset,
              off > start, off <= end else { return false }
        // 不在同一行 JSONL 产出的多条消息中间切开，避免上翻时遗漏同行前半段
        return items[idx - 1].byteOffset != off
      }
      var cut: Int?
      for idx in target..<items.count where isValidCut(idx) {
        cut = idx
        break
      }
      if cut == nil {
        for idx in stride(from: target - 1, through: 1, by: -1) where isValidCut(idx) {
          cut = idx
          break
        }
      }
      guard let cut, let newStart = items[cut].byteOffset else { return self }
      return Page(start: newStart, end: end, items: Array(items[cut...]))
    }
  }

  /// 首屏和上翻共用一个左闭右开的字节区间。向前找到换行再解码，超长行也只解析一次。
  static func page(_ s: SessionRef, baseDir: String, before: UInt64? = nil,
                   bytes: UInt64 = 512 * 1024) throws -> Page {
    if OpenCodeSessionStore.parseRef(s.file) != nil {
      return readOpenCodePage(s, baseDir: baseDir)
    }
    let file = try FileHandle(forReadingFrom: URL(fileURLWithPath: s.file))
    defer { try? file.close() }
    let size = try file.seekToEnd()
    var end = before ?? size
    guard end <= size, bytes > 0 else { throw CocoaError(.fileReadUnknown) }
    var latestEnd: UInt64?
    repeat {
      var start = end > bytes ? end - bytes : 0
      while start > 0 {
        let count = min(start, 64 * 1024)
        try file.seek(toOffset: start - count)
        let probe = file.readData(ofLength: Int(count))
        start -= count
        if let newline = probe.lastIndex(of: 10) {
          start += UInt64(newline + 1)
          break
        }
      }
      let result = try read(file, session: s, baseDir: baseDir, start: start, end: end)
      // 有的块全是工具输出，继续往前找，避免空白页无法上翻。
      if start == 0 || !result.items.isEmpty {
        return Page(start: start, end: latestEnd ?? result.end, items: result.items)
      }
      latestEnd = latestEnd ?? result.end
      end = start
    } while true
  }

  /// 增量只读右端新增的字节，带上最后一项以延续同一段回复或工具调用。
  static func updates(_ s: SessionRef, baseDir: String, after offset: UInt64,
                      last: TimelineItem?) throws -> Page {
    if OpenCodeSessionStore.parseRef(s.file) != nil {
      return readOpenCodePage(s, baseDir: baseDir)
    }
    let file = try FileHandle(forReadingFrom: URL(fileURLWithPath: s.file))
    defer { try? file.close() }
    let size = try file.seekToEnd()
    if size < offset { return try page(s, baseDir: baseDir) }
    return try read(file, session: s, baseDir: baseDir, start: offset, end: size, last: last)
  }

  /// 从 OpenCode SQLite 读取完整会话并转成统一 TimelineItem 列表
  private static func readOpenCodePage(_ s: SessionRef, baseDir: String) -> Page {
    let messages = OpenCodeSessionStore.readMessages(ref: s.file)
    let meta = OpenCodeSessionStore.readMeta(ref: s.file)
    let docBases = [baseDir, s.folder].compactMap { $0 }.filter { !$0.isEmpty }
    var items: [TimelineItem] = []

    func pushTools(_ steps: [ToolStep], date: Date?) {
      guard !steps.isEmpty else { return }
      if let last = items.last, last.role == .tools {
        items[items.count - 1].tools.append(contentsOf: steps)
        items[items.count - 1].count = items[items.count - 1].tools.count
        items[items.count - 1].text = ToolStep.summaryText(items[items.count - 1].tools)
        if date != nil { items[items.count - 1].date = date }
      } else {
        items.append(TimelineItem(id: items.count, role: .tools, text: ToolStep.summaryText(steps), date: date, count: steps.count, tools: steps))
      }
    }

    var nextStepId = 0
    for msg in messages {
      switch msg.role {
      case .user:
        let imgs = extractImagePaths(in: msg.text)
        let docs = extractDocPaths(in: msg.text, baseDirs: docBases)
        let models = dedupExistingModels(extractModelPaths(in: msg.text, baseDirs: docBases))
        items.append(TimelineItem(id: items.count, role: .user, text: msg.text, date: msg.createdAt, images: imgs, docs: docs, models: models))
      case .assistant:
        if !msg.reasoning.isEmpty {
          let imgs = extractImagePaths(in: msg.reasoning)
          let docs = extractDocPaths(in: msg.reasoning, baseDirs: docBases)
          let models = dedupExistingModels(extractModelPaths(in: msg.reasoning, baseDirs: docBases))
          items.append(TimelineItem(id: items.count, role: .thinking, text: msg.reasoning, date: msg.createdAt, images: imgs, docs: docs, models: models))
        }
        if !msg.tools.isEmpty {
          let steps: [ToolStep] = msg.tools.map { tc in
            defer { nextStepId += 1 }
            let kind = ToolKind.classify(tool: "opencode", name: tc.name)
            let rawArgs: Any? = tc.inputJSON.flatMap { $0.data(using: .utf8) }.flatMap { try? JSONSerialization.jsonObject(with: $0) }
            let rawTarget = extractTarget(tool: "opencode", name: tc.name, kind: kind, rawArgs: rawArgs)
            let target = rawTarget.map { ToolStep.relativePath($0, bases: docBases) } ?? ""
            let detail = summarizeArgs(rawArgs) ?? ""
            let diff = DiffStat.from(tool: "opencode", name: tc.name, rawArgs: rawArgs)
            let status: ToolStatus = {
              switch tc.status.lowercased() {
              case "running", "pending":
                return .pending
              case "error", "failed":
                return .failed(exitCode: tc.errorText.flatMap { ToolStep.parseExitCode(in: $0) })
              default:
                if let err = tc.errorText, !err.isEmpty {
                  return .failed(exitCode: ToolStep.parseExitCode(in: err))
                }
                return .ok
              }
            }()
            return ToolStep(
              id: nextStepId,
              name: tc.name,
              detail: detail,
              kind: kind,
              target: target,
              added: diff?.added,
              removed: diff?.removed,
              diffLines: diff?.lines ?? [],
              diffOverflow: diff?.overflow ?? 0,
              status: status,
              callId: tc.id,
              note: extractNote(rawArgs: rawArgs),
              startedAt: msg.createdAt
            )
          }
          pushTools(steps, date: msg.createdAt)
        }
        if !msg.text.isEmpty {
          let imgs = extractImagePaths(in: msg.text)
          let docs = extractDocPaths(in: msg.text, baseDirs: docBases)
          let models = dedupExistingModels(extractModelPaths(in: msg.text, baseDirs: docBases))
          items.append(TimelineItem(id: items.count, role: .reply, text: msg.text, date: msg.createdAt, images: imgs, docs: docs, models: models))
        }
      }
    }

    if let lastTools = items.lastIndex(where: { $0.role == .tools }) {
      items[lastTools].isLatestTools = true
    }
    if let lastThinking = items.lastIndex(where: { $0.role == .thinking }) {
      items[lastThinking].isLatestThinking = true
    }
    let endStamp = UInt64(max(1, Int64((meta?.updatedAt?.timeIntervalSince1970 ?? 0) * 1000)))
    return Page(start: 0, end: endStamp, items: items)
  }

  private static func read(_ file: FileHandle, session: SessionRef, baseDir: String,
                           start: UInt64, end: UInt64, last: TimelineItem? = nil) throws -> Page {
    try file.seek(toOffset: start)
    let data = file.readData(ofLength: Int(end - start))
    guard data.count == end - start else { throw CocoaError(.fileReadUnknown) }
    var length = data.count
    if !data.isEmpty, data.last != 10 {
      // 允许没有末尾换行的完整记录，写到一半的 JSON 留到下次再读。
      let tail = data.lastIndex(of: 10).map { $0 + 1 } ?? 0
      if FileTail.json(String(decoding: data[tail...], as: UTF8.self)) == nil { length = tail }
    }
    var offsetLines: [(offset: UInt64, text: String)] = []
    var cursor = 0
    while cursor < length {
      let lineEnd = data[cursor..<length].firstIndex(of: 10) ?? length
      if lineEnd > cursor {
        let line = String(decoding: data[cursor..<lineEnd], as: UTF8.self)
        offsetLines.append((start + UInt64(cursor), line))
      }
      cursor = lineEnd + 1
    }
    let items = parse(session, baseDir: baseDir, lines: offsetLines, last: last)
    return Page(start: start, end: start + UInt64(length), items: items)
  }

  private static func parse(_ s: SessionRef, baseDir: String, lines: [(offset: UInt64, text: String)],
                            last: TimelineItem?) -> [TimelineItem] {
    enum PendingAgyRef {
      case activeTool(Int)
      case flushedTool(itemIdx: Int, stepIdx: Int)
      case question(itemIdx: Int)
    }

    var items = last.map { [$0] } ?? []
    var toolSteps: [ToolStep] = []
    var toolDate: Date?
    var toolOffset: UInt64?
    var toolOutputTokens = 0
    var orphanOutputTokens = 0
    var pendingAgyRefs: [PendingAgyRef] = []
    var activeCallIndex: [String: Int] = [:]
    var questionCallIndex: [String: Int] = [:]
    if last?.role == .tools {
      let previous = items.removeLast()
      toolSteps = previous.tools
      toolDate = previous.date
      toolOffset = previous.byteOffset
      toolOutputTokens = previous.outputTokens
      for (idx, st) in toolSteps.enumerated() {
        if let cid = st.callId, !cid.isEmpty { activeCallIndex[cid] = idx }
      }
      if s.tool == "agy" {
        // 增量读取时，尾部尚未收到结果的步骤可继续与新增 GENERIC 顺序对应
        var idx = toolSteps.count - 1
        var pending: [PendingAgyRef] = []
        while idx >= 0 && toolSteps[idx].status == .pending {
          pending.append(.activeTool(idx))
          idx -= 1
        }
        pendingAgyRefs = pending.reversed()
      }
    } else if last?.role == .question, let qPrompt = last?.questionPrompt {
      if s.tool == "agy" && !qPrompt.isResolved {
        pendingAgyRefs.append(.question(itemIdx: 0))
      }
      if let cid = qPrompt.callId, !cid.isEmpty {
        questionCallIndex[cid] = 0
      }
    }
    let baseDirs = [baseDir, s.folder].compactMap { $0 }.filter { !$0.isEmpty }

    func flushTools() {
      guard !toolSteps.isEmpty else { return }
      let summary = ToolStep.summaryText(toolSteps)
      let tokens = toolOutputTokens + orphanOutputTokens
      let newItemIdx = items.count
      items.append(TimelineItem(
        id: (last?.id ?? 0) + items.count,
        role: .tools,
        text: summary,
        date: toolDate,
        count: toolSteps.count,
        tools: toolSteps,
        outputTokens: tokens,
        byteOffset: toolOffset
      ))
      pendingAgyRefs = pendingAgyRefs.map { ref in
        if case .activeTool(let stepIdx) = ref {
          return .flushedTool(itemIdx: newItemIdx, stepIdx: stepIdx)
        }
        return ref
      }
      toolSteps = []
      toolDate = nil
      toolOffset = nil
      toolOutputTokens = 0
      orphanOutputTokens = 0
      activeCallIndex = [:]
    }

    func attachOrphanOutputTokens(_ tokens: Int) {
      guard tokens > 0 else { return }
      if !toolSteps.isEmpty {
        toolOutputTokens += tokens
      } else if let idx = items.indices.last, items[idx].role != .user {
        items[idx].outputTokens += tokens
      } else {
        orphanOutputTokens += tokens
      }
    }

    var currentLineOffset: UInt64?

    @discardableResult
    func add(_ role: TimelineItem.Role, _ text: String, _ date: Date?, images: [String] = [],
             fromQueuedCommand: Bool = false, outputTokens: Int = 0) -> Bool {
      let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
      let imgs = dedupExistingImages(images)
      let docs = dedupExistingDocs(extractDocPaths(in: t, baseDirs: baseDirs))
      let models = dedupExistingModels(extractModelPaths(in: t, baseDirs: baseDirs))
      guard !t.isEmpty || !imgs.isEmpty || !docs.isEmpty || !models.isEmpty else { return false }
      flushTools()
      if role == .user {
        orphanOutputTokens = 0
      }
      let addedTokens = role == .user ? 0 : (max(0, outputTokens) + orphanOutputTokens)
      if role != .user {
        orphanOutputTokens = 0
      }
      if role == .reply, let last = items.last, last.role == .reply {
        if !t.isEmpty {
          items[items.count - 1].text = last.text.isEmpty ? t : last.text + "\n\n" + t
        }
        if !imgs.isEmpty {
          var merged = last.images
          for p in imgs where !merged.contains(p) { merged.append(p) }
          items[items.count - 1].images = merged
        }
        if !docs.isEmpty {
          var merged = last.docs
          for p in docs where !merged.contains(p) { merged.append(p) }
          items[items.count - 1].docs = merged
        }
        if !models.isEmpty {
          var merged = last.models
          for p in models where !merged.contains(p) { merged.append(p) }
          items[items.count - 1].models = merged
        }
        if addedTokens > 0 {
          items[items.count - 1].outputTokens += addedTokens
        }
      } else {
        items.append(TimelineItem(
          id: (last?.id ?? 0) + items.count,
          role: role,
          text: t,
          date: date,
          images: imgs,
          docs: docs,
          models: models,
          outputTokens: addedTokens,
          fromQueuedCommand: fromQueuedCommand,
          byteOffset: currentLineOffset
        ))
      }
      return true
    }

    /// 附属记录的第 i 段对应消息里第 i 张图：原图还在就换掉那张缓存图，不在就留着缓存图
    func attachImageSources(_ sources: [String]) {
      guard !sources.isEmpty, let idx = items.lastIndex(where: { $0.role == .user }) else { return }
      let merged = mergeImageSources(text: items[idx].text, images: items[idx].images, sources: sources)
      guard merged.attached else { return }
      items[idx].images = merged.images
      items[idx].text = merged.text
    }

    /// 同一条插话如果之后又以普通 type:user 出现，按正文 + 时间 5 秒内去重，只留一条
    func consumeDuplicateQueuedCommand(text: String, images: [String], date: Date?) -> Bool {
      guard let date else { return false }
      for idx in stride(from: items.count - 1, through: 0, by: -1) {
        let item = items[idx]
        guard item.role == .user, item.fromQueuedCommand, let prevDate = item.date else { continue }
        guard abs(date.timeIntervalSince(prevDate)) <= 5 else { continue }
        if item.text == text, (!text.isEmpty || (!images.isEmpty && !item.images.isEmpty)) {
          items[idx].fromQueuedCommand = false
          return true
        }
      }
      return false
    }

    func tool(_ name: String, rawArgs: Any?, _ date: Date?, callId: String? = nil, initialStatus: ToolStatus = .pending) -> Int {
      let kind = ToolKind.classify(tool: s.tool, name: name)
      let target = extractTarget(tool: s.tool, name: name, kind: kind, rawArgs: rawArgs)
      let note = extractNote(rawArgs: rawArgs)
      let shortDetail: String?
      if let target {
        shortDetail = target.count > 120 ? String(target.prefix(120)) + "…" : target
      } else {
        let detailRaw = summarizeArgs(rawArgs)
        let cleanDetail = detailRaw?.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\n", with: " ")
        shortDetail = cleanDetail.flatMap { $0.isEmpty ? nil : ($0.count > 120 ? String($0.prefix(120)) + "…" : $0) }
      }
      let diff = (kind == .edit || kind == .create) ? DiffStat.from(tool: s.tool, name: name, rawArgs: rawArgs) : nil

      let index = toolSteps.count
      toolSteps.append(ToolStep(
        id: index,
        name: name,
        detail: shortDetail,
        kind: kind,
        target: target,
        added: diff?.added,
        removed: diff?.removed,
        diffLines: diff?.lines ?? [],
        diffOverflow: diff?.overflow ?? 0,
        status: initialStatus,
        callId: callId,
        note: note,
        startedAt: date
      ))
      if let callId, !callId.isEmpty { activeCallIndex[callId] = index }
      if toolDate == nil { toolDate = date }
      if toolOffset == nil { toolOffset = currentLineOffset }
      return index
    }

    func updateToolStatus(callId: String, status: ToolStatus) {
      guard !callId.isEmpty else { return }
      if let idx = activeCallIndex[callId], idx < toolSteps.count {
        toolSteps[idx].status = status
        return
      }
      // 跨 reply/文本后的延迟结果，倒序找最近一组 .tools 回填
      for itemIdx in stride(from: items.count - 1, through: 0, by: -1) where items[itemIdx].role == .tools {
        if let stepIdx = items[itemIdx].tools.lastIndex(where: { $0.callId == callId }) {
          items[itemIdx].tools[stepIdx].status = status
          items[itemIdx].text = ToolStep.summaryText(items[itemIdx].tools)
          return
        }
      }
    }

    func appendQuestion(_ prompt: AgentQuestionPrompt, date: Date?, outputTokens: Int = 0) -> Int {
      flushTools()
      let addedTokens = max(0, outputTokens) + orphanOutputTokens
      orphanOutputTokens = 0
      let idx = items.count
      let summary = prompt.questions.first?.question ?? "AI 询问"
      items.append(TimelineItem(
        id: (last?.id ?? 0) + items.count,
        role: .question,
        text: summary,
        date: date,
        outputTokens: addedTokens,
        byteOffset: currentLineOffset,
        questionPrompt: prompt
      ))
      if let cid = prompt.callId, !cid.isEmpty {
        questionCallIndex[cid] = idx
      }
      return idx
    }

    func resolveQuestion(at itemIdx: Int, status: String?, content: Any?, isError: Bool) {
      guard itemIdx >= 0, itemIdx < items.count, var prompt = items[itemIdx].questionPrompt else { return }
      prompt.isResolved = true
      prompt.answerSummary = AgentQuestionParser.summarizeResult(status: status, content: content, isError: isError)
      items[itemIdx].questionPrompt = prompt
    }

    func resolveQuestion(callId: String, content: Any?, isError: Bool) -> Bool {
      guard !callId.isEmpty else { return false }
      if let idx = questionCallIndex[callId], idx < items.count, items[idx].role == .question {
        resolveQuestion(at: idx, status: nil, content: content, isError: isError)
        return true
      }
      for idx in stride(from: items.count - 1, through: 0, by: -1) where items[idx].role == .question {
        if items[idx].questionPrompt?.callId == callId {
          resolveQuestion(at: idx, status: nil, content: content, isError: isError)
          return true
        }
      }
      return false
    }

    switch s.tool {
    case "agy":
      for (offset, line) in lines {
        currentLineOffset = offset
        guard let o = FileTail.json(line) else { continue }
        switch o["type"] as? String {
        case "USER_INPUT":
          let date = ISO.date(o["created_at"] as? String)
          let raw = (o["content"] as? String) ?? ""
          let req = agyRequest(raw)
          let imgs = extractImagePaths(in: raw)
          add(.user, req, date, images: imgs)
        case "PLANNER_RESPONSE":
          let date = ISO.date(o["created_at"] as? String)
          let c = (o["content"] as? String) ?? ""
          let imgs = extractImagePaths(in: c)
          var pendingOut = agyOutputTokens(in: o)
          if !c.isEmpty || !imgs.isEmpty {
            if add(.reply, c, date, images: imgs, outputTokens: pendingOut) {
              pendingOut = 0
            }
          }
          for t in (o["tool_calls"] as? [[String: Any]]) ?? [] {
            let name = (t["name"] as? String) ?? "工具"
            let rawArgs = t["args"] ?? t["arguments"] ?? t["input"]
            let callId = t["id"] as? String
            if let qPrompt = AgentQuestionParser.parse(toolName: name, callId: callId, rawArgs: rawArgs) {
              let qIdx = appendQuestion(qPrompt, date: date, outputTokens: pendingOut)
              pendingOut = 0
              pendingAgyRefs.append(.question(itemIdx: qIdx))
            } else {
              let idx = tool(name, rawArgs: rawArgs, date, callId: callId)
              pendingAgyRefs.append(.activeTool(idx))
              if pendingOut > 0 {
                toolOutputTokens += pendingOut
                pendingOut = 0
              }
            }
          }
          if pendingOut > 0 {
            attachOrphanOutputTokens(pendingOut)
          }
        case "GENERIC":
          guard !pendingAgyRefs.isEmpty else { break }
          let statusStr = o["status"] as? String
          let content = o["content"]
          switch pendingAgyRefs[0] {
          case .question(let itemIdx):
            let upper = statusStr?.uppercased() ?? ""
            if upper == "RUNNING" || upper == "PENDING" {
              break
            }
            pendingAgyRefs.removeFirst()
            resolveQuestion(at: itemIdx, status: statusStr, content: content, isError: upper == "ERROR")
          case .activeTool(let idx):
            pendingAgyRefs.removeFirst()
            if idx < toolSteps.count,
               let st = ToolStep.parseAgyGenericStatus(
                status: statusStr,
                content: content as? String
               ) {
              toolSteps[idx].status = st
            }
          case .flushedTool(let itemIdx, let stepIdx):
            pendingAgyRefs.removeFirst()
            if itemIdx < items.count, stepIdx < items[itemIdx].tools.count,
               let st = ToolStep.parseAgyGenericStatus(
                status: statusStr,
                content: content as? String
               ) {
              items[itemIdx].tools[stepIdx].status = st
              items[itemIdx].text = ToolStep.summaryText(items[itemIdx].tools)
            }
          }
        default:
          break
        }
      }

    case "codex":
      for (offset, line) in lines {
        currentLineOffset = offset
        guard let o = FileTail.json(line), (o["type"] as? String) == "response_item",
              let p = o["payload"] as? [String: Any] else { continue }
        switch p["type"] as? String {
        case "message":
          let date = ISO.date(o["timestamp"] as? String)
          let text = ((p["content"] as? [[String: Any]]) ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
          switch p["role"] as? String {
          case "user":
            if !text.hasPrefix("<") && !text.hasPrefix("# AGENTS.md") {
              add(.user, text, date, images: extractImagePaths(in: text))
            }
          case "assistant":
            if !text.hasPrefix("{\"risk_level\"") {
              add(.reply, text, date, images: extractImagePaths(in: text))
            }
          default: break
          }
        case "function_call", "custom_tool_call", "local_shell_call":
          let date = ISO.date(o["timestamp"] as? String)
          let name = (p["name"] as? String) ?? (p["type"] as? String) ?? "工具"
          let rawArgs = p["arguments"] ?? p["action"] ?? p["input"]
          let callId = p["call_id"] as? String
          _ = tool(name, rawArgs: rawArgs, date, callId: callId)
        case "function_call_output", "custom_tool_call_output":
          if let callId = p["call_id"] as? String {
            let st = ToolStep.parseCodexOutputStatus(p["output"])
            updateToolStatus(callId: callId, status: st)
          }
        case "web_search_call":
          let date = ISO.date(o["timestamp"] as? String)
          let rawArgs = p["action"]
          let done = (p["status"] as? String)?.lowercased() == "completed"
          _ = tool("web_search_call", rawArgs: rawArgs, date, callId: p["id"] as? String, initialStatus: done ? .ok : .pending)
        default: break
        }
      }

    default: // Claude Code
      for (offset, line) in lines {
        currentLineOffset = offset
        if line.contains("\"queued_command\""),
           let o = FileTail.json(line),
           (o["type"] as? String) == "attachment" {
          if let q = queuedCommandMessage(o) {
            add(.user, q.text, q.date, images: q.images, fromQueuedCommand: true)
          }
          continue
        }
        guard line.contains("\"message\""), let o = FileTail.json(line),
              let msg = o["message"] as? [String: Any] else { continue }
        if (o["isMeta"] as? Bool) == true {
          // 图片附属记录：原图路径并进上一条用户消息，其余 isMeta 一律跳过
          if (o["type"] as? String) == "user" { attachImageSources(imageSources(msg["content"])) }
          continue
        }
        switch o["type"] as? String {
        case "user":
          // 含 tool_result 的 user 消息不显示气泡，但提取工具执行状态回填给对应调用
          if let arr = msg["content"] as? [[String: Any]],
             arr.contains(where: { ($0["type"] as? String) == "tool_result" }) {
            for item in arr where (item["type"] as? String) == "tool_result" {
              guard let useId = item["tool_use_id"] as? String else { continue }
              let isError = (item["is_error"] as? Bool) == true
              if resolveQuestion(callId: useId, content: item["content"], isError: isError) {
                continue
              }
              if isError {
                let code = extractClaudeErrorExitCode(item["content"])
                updateToolStatus(callId: useId, status: .failed(exitCode: code))
              } else {
                updateToolStatus(callId: useId, status: .ok)
              }
            }
            continue
          }
          let originKind = ((o["origin"] as? [String: Any])?["kind"] as? String)
            ?? ((msg["origin"] as? [String: Any])?["kind"] as? String)
          let parsed = userMessage(msg["content"], originKind: originKind)
          if parsed.text != nil || !parsed.images.isEmpty {
            let date = ISO.date(o["timestamp"] as? String)
            let text = (parsed.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if consumeDuplicateQueuedCommand(text: text, images: parsed.images, date: date) {
              continue
            }
            add(.user, text, date, images: parsed.images)
          }
        case "assistant":
          let blocks = (msg["content"] as? [[String: Any]]) ?? []
          var cachedDate: Date??
          func lineDate() -> Date? {
            if let d = cachedDate { return d }
            let d = ISO.date(o["timestamp"] as? String)
            cachedDate = d
            return d
          }
          var pendingOut = claudeOutputTokens(in: msg)
          for b in blocks {
            switch b["type"] as? String {
            case "text":
              let t = (b["text"] as? String) ?? ""
              if add(.reply, t, lineDate(), images: extractImagePaths(in: t), outputTokens: pendingOut) {
                pendingOut = 0
              }
            case "tool_use":
              let name = (b["name"] as? String) ?? "工具"
              let callId = b["id"] as? String
              if let qPrompt = AgentQuestionParser.parse(toolName: name, callId: callId, rawArgs: b["input"]) {
                _ = appendQuestion(qPrompt, date: lineDate(), outputTokens: pendingOut)
                pendingOut = 0
              } else {
                _ = tool(name, rawArgs: b["input"], lineDate(), callId: callId)
                if pendingOut > 0 {
                  toolOutputTokens += pendingOut
                  pendingOut = 0
                }
              }
            default: break
            }
          }
          if pendingOut > 0 {
            attachOrphanOutputTokens(pendingOut)
          }
        default: break
        }
      }
    }
    flushTools()
    for i in items.indices where items[i].isLatestTools {
      items[i].isLatestTools = false
    }
    if let lastTools = items.lastIndex(where: { $0.role == .tools }) {
      items[lastTools].isLatestTools = true
    }
    return items
  }

  /// 从工具参数字典（或 JSON 字符串）提取 `description` 字段作为中文/简短说明（去首尾空白、截断 80 字）
  private static func extractNote(rawArgs: Any?) -> String? {
    var dict = rawArgs as? [String: Any]
    if dict == nil, let str = rawArgs as? String, let data = str.data(using: .utf8) {
      dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
    guard let d = dict, let raw = d["description"] as? String else { return nil }
    return cleanSingleLine(raw, limit: 80)
  }

  /// 从 Claude tool_result 的 content 里快速提取错误退出码（不保存全文）
  private static func extractClaudeErrorExitCode(_ content: Any?) -> Int? {
    if let s = content as? String {
      let code = ToolStep.parseExitCode(in: s)
      return code == 0 ? nil : code
    }
    if let arr = content as? [[String: Any]] {
      for item in arr {
        if let t = item["text"] as? String, let code = ToolStep.parseExitCode(in: t), code != 0 {
          return code
        }
      }
    }
    return nil
  }

  /// 按类别从原始工具参数中提取主对象（路径保持原始形式，命令单行规整，步骤清单做精炼摘要）
  private static func extractTarget(tool: String, name: String, kind: ToolKind, rawArgs: Any?) -> String? {
    let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

    // Codex apply_patch 的目标文件路径藏在 patch 头部
    if lower == "apply_patch", let patchPath = DiffStat.extractApplyPatchPath(rawArgs) {
      return patchPath
    }

    var dict = rawArgs as? [String: Any]
    if dict == nil, let str = rawArgs as? String {
      if let data = str.data(using: .utf8),
         let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
        dict = obj
      } else {
        // Codex exec(custom_tool_call) 的 input 常见 JS 封装：提取其中的 cmd:"..."
        if kind == .run, let cmd = extractInlineCodexCmd(str) {
          return cleanSingleLine(cmd, limit: 240)
        }
        return cleanSingleLine(str, limit: 240)
      }
    }
    guard let d = dict else { return nil }

    switch kind {
    case .read, .edit, .create:
      for k in ["Path", "file_path", "path", "TargetFile", "AbsolutePath", "notebook_path", "DirectoryPath"] {
        if let v = nonEmptyString(d[k]) { return v }
      }

    case .run:
      for k in ["CommandLine", "command", "cmd"] {
        if let v = nonEmptyString(d[k]) { return cleanSingleLine(v, limit: 240) }
        if let arr = d[k] as? [String], !arr.isEmpty {
          return cleanSingleLine(arr.joined(separator: " "), limit: 240)
        }
      }
      if let v = nonEmptyString(d["toolSummary"] ?? d["description"] ?? d["chars"] ?? d["Input"]) {
        return cleanSingleLine(v, limit: 240)
      }

    case .search:
      let pattern = nonEmptyString(d["pattern"] ?? d["Pattern"] ?? d["Query"] ?? d["query"] ?? d["glob"])
      let scope = nonEmptyString(d["path"] ?? d["SearchPath"] ?? d["SearchDirectory"])
      if let pattern {
        if let scope, !scope.isEmpty {
          return cleanSingleLine("\(pattern) · \(scope)", limit: 180)
        }
        return cleanSingleLine(pattern, limit: 180)
      }
      if let scope { return scope }

    case .web:
      for k in ["url", "Url", "URL", "query", "Query"] {
        if let v = nonEmptyString(d[k]) { return cleanSingleLine(v, limit: 200) }
      }

    case .steps:
      if let stepsSummary = summarizeStepsArg(d) { return stepsSummary }
      for k in ["subject", "description", "title", "status"] {
        if let v = nonEmptyString(d[k]) { return cleanSingleLine(v, limit: 120) }
      }

    case .other:
      for k in ["toolSummary", "description", "Role", "skill", "Action", "Prompt", "Recipient", "subject", "query"] {
        if let v = nonEmptyString(d[k]) { return cleanSingleLine(v, limit: 160) }
      }
    }

    return summarizeArgs(d).flatMap { cleanSingleLine($0, limit: 180) }
  }

  private static func nonEmptyString(_ val: Any?) -> String? {
    guard let s = val as? String else { return nil }
    let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
    return t.isEmpty ? nil : t
  }

  private static func cleanSingleLine(_ s: String, limit: Int) -> String? {
    let one = s
      .replacingOccurrences(of: "\r\n", with: " ")
      .replacingOccurrences(of: "\n", with: " ")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    guard !one.isEmpty else { return nil }
    return one.count > limit ? String(one.prefix(limit)) + "…" : one
  }

  /// Codex custom_tool_call `exec` 的 JS 脚本里常包着 `exec_command({cmd:"..."})` 或反引号 `cmd:\`...\``
  private static func extractInlineCodexCmd(_ raw: String) -> String? {
    let openers: [(String, Character)] = [
      ("cmd:\"", "\""), ("cmd: \"", "\""),
      ("cmd:`", "`"), ("cmd: `", "`"),
      ("cmd:'", "'"), ("cmd: '", "'")
    ]
    for (marker, quote) in openers {
      guard let range = raw.range(of: marker) else { continue }
      var out = ""
      var idx = range.upperBound
      var escaped = false
      while idx < raw.endIndex && out.count < 240 {
        let ch = raw[idx]
        if escaped {
          out.append(ch == "n" ? " " : ch)
          escaped = false
        } else if ch == "\\" {
          escaped = true
        } else if ch == quote {
          break
        } else {
          out.append(ch)
        }
        idx = raw.index(after: idx)
      }
      if !out.isEmpty { return out }
    }
    return nil
  }

  private static func summarizeStepsArg(_ dict: [String: Any]) -> String? {
    let list = (dict["steps"] as? [[String: Any]])
      ?? (dict["todos"] as? [[String: Any]])
      ?? (dict["plan"] as? [[String: Any]])
    guard let items = list, !items.isEmpty else { return nil }
    let done = items.filter {
      let st = ($0["status"] as? String)?.lowercased() ?? ""
      return st == "done" || st == "completed"
    }.count
    if let active = items.first(where: { ($0["status"] as? String)?.lowercased() == "in_progress" }),
       let title = nonEmptyString(active["title"] ?? active["content"] ?? active["step"]) {
      return "\(done)/\(items.count) · \(title)"
    }
    return "共 \(items.count) 项（已完成 \(done)）"
  }

  /// 从工具参数对象（或 JSON 字符串）里挑出最关键的一行（命令 / 文件路径 / 查询）
  private static func summarizeArgs(_ raw: Any?) -> String? {
    var dict = raw as? [String: Any]
    if dict == nil, let str = raw as? String, let data = str.data(using: .utf8) {
      dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
      if dict == nil { return str }
    }
    guard let d = dict else { return nil }
    let preferredKeys = [
      "CommandLine", "command", "cmd",
      "Path", "file_path", "path", "TargetFile", "AbsolutePath", "SearchPath",
      "pattern", "Query", "query", "url", "description", "toolSummary", "Prompt"
    ]
    for k in preferredKeys {
      if let v = d[k] as? String, !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        return Paths.pretty(v)
      }
      if let arr = d[k] as? [String], !arr.isEmpty {
        return arr.joined(separator: " ")
      }
    }
    for (_, v) in d {
      if let s = v as? String, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        return Paths.pretty(s)
      }
    }
    return nil
  }

  /// Claude Code 里用户真正打的字与图片（跳过工具结果、非 human origin 和已知系统包装）
  static func userText(_ content: Any?, originKind: String? = nil) -> String? {
    userMessage(content, originKind: originKind).text
  }

  /// isMeta 附属记录里的原图路径，每段文字形如「[Image: source: /绝对路径]」；别的格式返回空
  private static func imageSources(_ content: Any?) -> [String] {
    let texts: [String]
    if let s = content as? String {
      texts = [s]
    } else {
      texts = ((content as? [[String: Any]]) ?? []).compactMap { $0["text"] as? String }
    }
    let prefix = "[Image: source: "
    return texts.compactMap { raw in
      let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard t.hasPrefix(prefix + "/"), t.hasSuffix("]") else { return nil }
      return String(t.dropFirst(prefix.count).dropLast())
    }
  }

  /// 去掉「[Image #N]」占位及其后的一个空格
  private static func stripImagePlaceholders(_ text: String) -> String {
    text.replacingOccurrences(of: #"\[Image #\d+\] ?"#, with: "", options: .regularExpression)
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// 按顺序用本地原图路径替换对应的 base64 缓存图（原图不存在就留缓存图，已存在则去重）
  private static func mergeImageSources(
    text: String, images: [String], sources: [String]
  ) -> (text: String, images: [String], attached: Bool) {
    var images = images
    let cached = images.filter(SessionImageCache.contains)
    var attached = false
    for (i, source) in sources.enumerated() {
      guard let path = dedupExistingImages([source]).first else { continue }
      attached = true
      let slot = i < cached.count ? images.firstIndex(of: cached[i]) : nil
      if images.contains(path) {
        if let slot { images.remove(at: slot) }
      } else if let slot {
        images[slot] = path
      } else {
        images.append(path)
      }
    }
    guard attached else { return (text, images, false) }
    return (stripImagePlaceholders(text), images, true)
  }

  /// 解析 Claude 中途插话（attachment/queued_command），仅保留人工 prompt
  private static func queuedCommandMessage(_ o: [String: Any]) -> (text: String, images: [String], date: Date?)? {
    guard (o["type"] as? String) == "attachment",
          let att = o["attachment"] as? [String: Any],
          (att["type"] as? String) == "queued_command",
          (att["commandMode"] as? String) == "prompt",
          let origin = att["origin"] as? [String: Any],
          (origin["kind"] as? String) == "human" else { return nil }
    let parsed = userMessage(att["prompt"], originKind: "human")
    var text = parsed.text ?? ""
    var images = dedupExistingImages(parsed.images)
    if let inlined = att["inlinedImagePaths"] as? [String], !inlined.isEmpty {
      let merged = mergeImageSources(text: text, images: images, sources: inlined)
      if merged.attached {
        text = merged.text
        images = merged.images
      }
    }
    guard !text.isEmpty || !images.isEmpty else { return nil }
    let date = ISO.date((o["timestamp"] as? String) ?? (att["timestamp"] as? String))
    return (text, images, date)
  }

  private static func userMessage(_ content: Any?, originKind: String? = nil) -> (text: String?, images: [String]) {
    if let originKind, !originKind.isEmpty, originKind != "human" {
      return (nil, [])
    }
    var text: String?
    var hasImageBlock = false
    var imgs: [String] = []
    if let s = content as? String {
      text = s
    } else if let arr = content as? [[String: Any]] {
      if arr.contains(where: { ($0["type"] as? String) == "tool_result" }) { return (nil, []) }
      text = arr.compactMap { ($0["type"] as? String) == "text" ? $0["text"] as? String : nil }.joined(separator: "\n")
      for item in arr where (item["type"] as? String) == "image" {
        guard let src = item["source"] as? [String: Any] else { continue }
        if let p = src["path"] as? String {
          imgs.append(p)
          hasImageBlock = true
        } else if (src["type"] as? String) == "base64", let data = src["data"] as? String,
                  let p = SessionImageCache.path(base64: data, mediaType: src["media_type"] as? String) {
          imgs.append(p)
          hasImageBlock = true
        }
      }
    }
    let unwrapped = text.map(ClaudeMessageText.stripPastedContentTags)
    let trimmed = unwrapped?.trimmingCharacters(in: .whitespacesAndNewlines)
    if originKind != "human", let trimmed, ClaudeMessageText.startsWithSystemTag(trimmed) {
      return (nil, [])
    }
    if let t = unwrapped {
      imgs.append(contentsOf: extractImagePaths(in: t))
    }
    let clean: String? = {
      guard let t = trimmed, !t.isEmpty else { return nil }
      guard hasImageBlock else { return t }
      let stripped = stripImagePlaceholders(t)
      return stripped.isEmpty ? nil : stripped
    }()
    return (clean, imgs)
  }

  /// 从文本中提取本机图片路径（任意绝对路径，如 /Users、/private/tmp、/tmp、/var/folders，以及 ~/）；是否存在由调用方过滤
  private static func extractImagePaths(in text: String) -> [String] {
    SessionPaths.absolute(in: text, kind: .image)
  }

  /// 从文本中提取本机 Markdown 文档路径：
  /// 任意绝对路径、~/... 路径、以及相对于项目目录/会话目录的路径（如 design/audio/sansa-reference.md）
  private static func extractDocPaths(in text: String, baseDirs: [String]) -> [String] {
    guard text.localizedCaseInsensitiveContains(".md") else { return [] }
    var out = SessionPaths.absolute(in: text, kind: .doc)
    for raw in SessionPaths.relative(in: text, kind: .doc) {
      if let p = SessionPaths.resolveRelative(raw, baseDirs: baseDirs) { out.append(p) }
    }
    return out
  }

  /// 从文本中提取本机 3D 模型路径（.glb / .blend）：支持绝对路径、~/ 路径、以及相对项目/会话目录路径
  static func extractModelPaths(in text: String, baseDirs: [String]) -> [String] {
    guard text.localizedCaseInsensitiveContains(".glb")
       || text.localizedCaseInsensitiveContains(".blend") else { return [] }
    var out = SessionPaths.absolute(in: text, kind: .model)
    for raw in SessionPaths.relative(in: text, kind: .model) {
      if let p = SessionPaths.resolveRelative(raw, baseDirs: baseDirs) { out.append(p) }
    }
    return out
  }

  private static func dedupExistingModels(_ paths: [String]) -> [String] {
    var seen: [String] = []
    let fm = FileManager.default
    for raw in paths {
      let p = SessionPaths.normalize(raw)
      var isDir: ObjCBool = false
      guard !seen.contains(p),
            modelExts.contains((p as NSString).pathExtension.lowercased()),
            fm.fileExists(atPath: p, isDirectory: &isDir),
            !isDir.boolValue else { continue }
      seen.append(p)
    }
    return seen
  }

  private static func dedupExistingDocs(_ paths: [String]) -> [String] {
    var seen: [String] = []
    let fm = FileManager.default
    for raw in paths {
      let p = SessionPaths.normalize(raw)
      var isDir: ObjCBool = false
      guard !seen.contains(p),
            mdExts.contains((p as NSString).pathExtension.lowercased()),
            fm.fileExists(atPath: p, isDirectory: &isDir),
            !isDir.boolValue else { continue }
      seen.append(p)
    }
    return seen
  }

  /// 汇总整个会话涉及的全部 Markdown 文件：对话提及（最新在前）+ 会话目录产物 + 工具读写
  static func docs(_ s: SessionRef, baseDir: String?, timeline: [TimelineItem], limit: Int = 100) -> [SessionDoc] {
    // 时间线按需分批加载；这里再用全文件增量索引补齐开场消息与工具读写过的文件（T30）
    let index = SessionPathIndex.shared.snapshot(for: s)
    let baseDirs = SessionPaths.uniq([baseDir, s.folder].compactMap { $0 } + index.cwds)
    var ordered: [(path: String, source: SessionDoc.Source)] = []
    var seen = Set<String>()
    let fm = FileManager.default

    func append(_ rawPath: String, source: SessionDoc.Source) {
      let p = SessionPaths.normalize(rawPath)
      var isDir: ObjCBool = false
      guard !seen.contains(p),
            mdExts.contains((p as NSString).pathExtension.lowercased()),
            fm.fileExists(atPath: p, isDirectory: &isDir),
            !isDir.boolValue else { return }
      seen.insert(p)
      ordered.append((p, source))
    }

    // 1. 对话中提及的文档（倒序，最近提到的排最前）
    for item in timeline.reversed() {
      for p in item.docs {
        append(p, source: .mentioned)
      }
    }
    for hit in index.hits.reversed() where hit.kind == .doc && !hit.fromTool {
      if let p = SessionPaths.resolve(hit.raw, baseDirs: baseDirs) { append(p, source: .mentioned) }
    }

    // 2. agy 会话目录里的 Markdown 产物（walkthrough.md、implementation_plan.md、scratch/*.md 等）
    if let folder = s.folder {
      var artifacts: [(String, Date)] = []
      if let top = try? fm.contentsOfDirectory(atPath: folder) {
        for name in top where mdExts.contains((name as NSString).pathExtension.lowercased()) {
          let p = folder + "/" + name
          artifacts.append((p, FileTail.modified(p) ?? .distantPast))
        }
      }
      let scratchDir = folder + "/scratch"
      if let e = fm.enumerator(atPath: scratchDir) {
        while let rel = e.nextObject() as? String {
          guard mdExts.contains((rel as NSString).pathExtension.lowercased()) else { continue }
          let p = scratchDir + "/" + rel
          artifacts.append((p, FileTail.modified(p) ?? .distantPast))
        }
      }
      for (p, _) in artifacts.sorted(by: { $0.1 > $1.1 }) {
        append(p, source: .artifact)
      }
    }

    // 3. 工具调用读写过的 Markdown 文件（Claude 的 Read / Write / Edit、Codex 的 apply_patch / shell、agy 的工具参数，倒序）
    for hit in index.hits.reversed() where hit.kind == .doc && hit.fromTool {
      if let p = SessionPaths.resolve(hit.raw, baseDirs: baseDirs) { append(p, source: .tool) }
    }

    let built: [SessionDoc] = ordered.map { entry in
      let attrs = try? fm.attributesOfItem(atPath: entry.path)
      return SessionDoc(
        path: entry.path,
        source: entry.source,
        modified: attrs?[.modificationDate] as? Date,
        size: (attrs?[.size] as? NSNumber)?.int64Value
      )
    }
    // 按文件自身修改时间倒序排列，最新修改的文档始终排最前
    let sorted = built.sorted { a, b in
      let ta = a.modified ?? .distantPast
      let tb = b.modified ?? .distantPast
      if ta != tb { return ta > tb }
      return a.filename.localizedStandardCompare(b.filename) == .orderedAscending
    }
    return Array(sorted.prefix(limit))
  }

  private static func dedupExistingImages(_ paths: [String]) -> [String] {
    var seen: [String] = []
    let fm = FileManager.default
    for raw in paths {
      let p = SessionPaths.normalize(raw)
      guard !seen.contains(p),
            imgExts.contains((p as NSString).pathExtension.lowercased()),
            fm.fileExists(atPath: p) else { continue }
      seen.append(p)
    }
    return seen
  }

  /// agy 的 USER_INPUT 外面包着 <USER_REQUEST> 和一堆元数据，只取用户说的话
  static func agyRequest(_ c: String) -> String {
    guard let a = c.range(of: "<USER_REQUEST>"), let b = c.range(of: "</USER_REQUEST>", range: a.upperBound..<c.endIndex) else { return c }
    return String(c[a.upperBound..<b.lowerBound])
  }

  /// 会话里的截图：agy 的 scratch/、logs/media/、user_uploaded，加上对话正文与工具调用里出现的本地图片
  /// （含 /private/tmp、/tmp、/var/folders 等临时目录，全文件增量扫描），新的在前
  static func images(_ s: SessionRef, timeline: [TimelineItem] = [], limit: Int = 80) -> [String] {
    var found: [(String, Date)] = []
    var seen = Set<String>()
    let index = SessionPathIndex.shared.snapshot(for: s)
    let baseDirs = SessionPaths.uniq([s.folder].compactMap { $0 } + index.cwds)

    func collect(_ raw: String) {
      let p = SessionPaths.normalize(raw)
      guard !seen.contains(p),
            imgExts.contains((p as NSString).pathExtension.lowercased()),
            FileManager.default.fileExists(atPath: p) else { return }
      seen.insert(p)
      found.append((p, FileTail.modified(p) ?? .distantPast))
    }

    if let folder = s.folder {
      for dir in [folder + "/scratch", folder + "/.system_generated/logs/media", folder + "/.user_uploaded"] {
        guard let e = FileManager.default.enumerator(atPath: dir) else { continue }
        while let rel = e.nextObject() as? String {
          collect(dir + "/" + rel)
        }
      }
    }
    for item in timeline {
      for p in item.images {
        collect(p)
      }
    }
    for hit in index.hits where hit.kind == .image {
      if let p = SessionPaths.resolve(hit.raw, baseDirs: baseDirs) { collect(p) }
    }
    return found.sorted { $0.1 > $1.1 }.prefix(limit).map(\.0)
  }

  static func walkthrough(_ s: SessionRef) -> String? {
    guard let f = s.folder else { return nil }
    return try? String(contentsOfFile: f + "/walkthrough.md", encoding: .utf8)
  }

  /// 从 agy 记录字典提取 `output_tokens`（与 `stats()` 共用）
  private static func agyOutputTokens(in object: [String: Any]) -> Int {
    max(0, (object["output_tokens"] as? Int) ?? 0)
  }

  /// 从 Claude `message` 字典提取 `usage.output_tokens`（与 `stats()` 共用）
  private static func claudeOutputTokens(in message: [String: Any]) -> Int {
    guard let u = message["usage"] as? [String: Any] else { return 0 }
    return max(0, (u["output_tokens"] as? Int) ?? 0)
  }

  /// 统计会话的时长、当前上下文与全量分项 token 消耗（仅在后台调用；分项与总数复用 `TokenStats.readUsage` + SQLite 增量缓存）
  static func stats(_ s: SessionRef) -> SessionStats {
    var st = SessionStats()

    func recordDate(_ d: Date?) {
      guard let d else { return }
      if st.startedAt == nil || d < st.startedAt! { st.startedAt = d }
      if st.lastAt == nil || d > st.lastAt! { st.lastAt = d }
    }

    switch s.tool {
    case "opencode":
      st.reasoningIncludedInOutput = false
      if let meta = OpenCodeSessionStore.readMeta(ref: s.file) {
        recordDate(meta.createdAt)
        recordDate(meta.updatedAt)
        if let m = meta.model, !m.isEmpty { st.model = m }
        st.totalInputTokens = meta.tokensInput + meta.tokensCacheRead + meta.tokensCacheWrite
        st.totalOutputTokens = meta.tokensOutput + meta.tokensReasoning
        st.totalCacheRead = meta.tokensCacheRead
        let usage = SessionTokenUsage(
          inputTokens: meta.tokensInput,
          outputTokens: meta.tokensOutput,
          cacheReadTokens: meta.tokensCacheRead,
          cacheWriteTokens: meta.tokensCacheWrite,
          reasoningTokens: meta.tokensReasoning,
          model: meta.model
        )
        if usage.totalTokens + usage.reasoningTokens > 0 {
          st.tokenUsage = usage
        }
      }

    case "agy":
      for line in FileTail.lines(s.file, bytes: 8_000_000) {
        guard let o = FileTail.json(line) else { continue }
        recordDate(ISO.date(o["created_at"] as? String))
        if let m = o["model"] as? String, !m.isEmpty { st.model = m }
        let inp = (o["input_tokens"] as? Int) ?? 0
        let cache = (o["cache_read_tokens"] as? Int) ?? 0
        let out = agyOutputTokens(in: o)
        if inp > 0 || cache > 0 || out > 0 {
          st.totalInputTokens += inp + cache
          st.totalCacheRead += cache
          st.totalOutputTokens += out
          st.contextTokens = inp + cache
        }
      }
      if let usage = TokenStats.readUsage(file: s.file, tool: .agy) {
        st.tokenUsage = usage
        if st.model == nil, let m = usage.model, !m.isEmpty { st.model = m }
      }

    case "codex":
      // 首行通常含会话创建时间
      if let first = FileTail.firstLine(s.file), let o = FileTail.json(first) {
        recordDate(ISO.date(o["timestamp"] as? String))
        if let payload = o["payload"] as? [String: Any] {
          recordDate(ISO.date(payload["timestamp"] as? String))
          if let m = payload["model"] as? String, !m.isEmpty { st.model = m }
        }
      }
      for line in FileTail.lines(s.file, bytes: 3_000_000) {
        guard line.contains("timestamp") || line.contains("token_count"),
              let o = FileTail.json(line) else { continue }
        recordDate(ISO.date(o["timestamp"] as? String))
        if let p = o["payload"] as? [String: Any], (p["type"] as? String) == "token_count",
           let info = p["info"] as? [String: Any] {
          if let tot = info["total_token_usage"] as? [String: Any] {
            let inp = (tot["input_tokens"] as? Int) ?? 0
            let cached = (tot["cached_input_tokens"] as? Int) ?? 0
            let out = (tot["output_tokens"] as? Int) ?? 0
            let total = (tot["total_tokens"] as? Int) ?? (inp + out)
            st.totalInputTokens = inp
            st.totalCacheRead = cached
            st.totalOutputTokens = out
            st.totalTokensOverride = total
          }
          if let last = info["last_token_usage"] as? [String: Any] {
            let ctx = (last["total_tokens"] as? Int) ?? (last["input_tokens"] as? Int) ?? 0
            if ctx > 0 { st.contextTokens = ctx }
          }
        }
      }
      if let usage = TokenStats.readUsage(file: s.file, tool: .codex) {
        st.tokenUsage = usage
        if st.model == nil, let m = usage.model, !m.isEmpty { st.model = m }
      }

    default: // Claude Code
      // 从文件头部找最早 timestamp（前几行可能是 file-history-snapshot，扫前 64KB）
      for line in FileTail.headLines(s.file, bytes: 65_536) {
        guard line.contains("\"timestamp\""), let o = FileTail.json(line) else { continue }
        if let d = ISO.date(o["timestamp"] as? String) {
          recordDate(d)
          break
        }
      }
      for line in FileTail.lines(s.file, bytes: 4_000_000) {
        guard line.contains("\"timestamp\"") || line.contains("\"usage\""),
              let o = FileTail.json(line) else { continue }
        recordDate(ISO.date(o["timestamp"] as? String))
        guard let msg = o["message"] as? [String: Any] else { continue }
        if let m = msg["model"] as? String, !m.isEmpty { st.model = m }
        if let u = msg["usage"] as? [String: Any] {
          let inp = (u["input_tokens"] as? Int) ?? 0
          let cacheRead = (u["cache_read_input_tokens"] as? Int) ?? 0
          let cacheCreate = (u["cache_creation_input_tokens"] as? Int) ?? 0
          let out = claudeOutputTokens(in: msg)
          let turnIn = inp + cacheRead + cacheCreate
          if turnIn > 0 || out > 0 {
            st.totalInputTokens += turnIn
            st.totalCacheRead += cacheRead
            st.totalOutputTokens += out
            if turnIn > 0 { st.contextTokens = turnIn }
          }
        }
      }
      if let usage = TokenStats.readUsage(file: s.file, tool: .claude) {
        st.tokenUsage = usage
        if st.model == nil, let m = usage.model, !m.isEmpty { st.model = m }
      }
    }

    if st.startedAt == nil { st.startedAt = s.started }
    if st.lastAt == nil { st.lastAt = s.modified }
    return st
  }
}

/// 会话里本机文件路径的识别（T30）：不再只认 /Users，任意真实存在的本机绝对路径都算
/// （/Users、/private/tmp、/tmp、/var/folders、/Volumes …），外加 ~/ 与相对项目目录的路径；最终一律以「文件真实存在」为准
enum SessionPaths {
  enum Kind { case image, doc, model }

  static let imageExts = "png|jpg|jpeg|webp|gif"
  static let docExts = "md|markdown|mdx"
  static let modelExts = "glb|blend"

  /// 路径里不会出现的字符：空白、引号、括号、Markdown 记号、反斜杠，以及中文标点
  private static let stopChars = #"\s`"'<>()\[\]{}#*|\\，。；：、！？（）「」【】《》"#

  /// 绝对路径：前面不能紧挨字母数字或路径字符（避免把相对路径的后半截当成绝对路径），
  /// 惰性匹配到第一个合法扩展名为止；扩展名后面不能再跟字母数字或「.字母」（排除 a.md.bak 之类）
  private static func absRegex(_ exts: String) -> NSRegularExpression? {
    try? NSRegularExpression(
      pattern: #"(?<![A-Za-z0-9_.~/\\-])(?:~/|/)[^"# + stopChars + #"]*?\.(?:"# + exts + #")(?![A-Za-z0-9_-]|\.[A-Za-z0-9])"#,
      options: [.caseInsensitive]
    )
  }

  /// 反引号里整段是路径时允许带空格（如 `/Users/me/Desktop/截屏 2026-12-11 下午3.png`）
  private static func quotedRegex(_ exts: String) -> NSRegularExpression? {
    try? NSRegularExpression(
      pattern: #"(?<=`)(?:~/|/)[^`\n]*? [^`\n]*?\.(?:"# + exts + #")(?=`)"#,
      options: [.caseInsensitive]
    )
  }

  private static func relRegex(_ exts: String) -> NSRegularExpression? {
    try? NSRegularExpression(
      pattern: #"(?<![A-Za-z0-9_/.~:-])(?:[A-Za-z0-9._\p{Han}-]+/)*[A-Za-z0-9._\p{Han}-]+\.(?:"# + exts + #")(?![A-Za-z0-9_])"#,
      options: [.caseInsensitive]
    )
  }

  private static let absImage = absRegex(imageExts)
  private static let absDoc = absRegex(docExts)
  private static let absModel = absRegex(modelExts)
  private static let quotedImage = quotedRegex(imageExts)
  private static let quotedDoc = quotedRegex(docExts)
  private static let quotedModel = quotedRegex(modelExts)
  private static let relImage = relRegex(imageExts)
  private static let relDoc = relRegex(docExts)
  private static let relModel = relRegex(modelExts)

  private static func matches(_ re: NSRegularExpression?, in text: String) -> [String] {
    guard let re else { return [] }
    let ns = text as NSString
    return re.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range) }
  }

  private static func quickCheck(_ text: String, kind: Kind) -> Bool {
    switch kind {
    case .doc: text.localizedCaseInsensitiveContains(".md")
    case .image: text.contains(".")
    case .model: text.localizedCaseInsensitiveContains(".glb") || text.localizedCaseInsensitiveContains(".blend")
    }
  }

  /// 文本里的绝对路径与 ~/ 路径（未过滤是否存在）
  static func absolute(in text: String, kind: Kind) -> [String] {
    guard text.contains("/"), quickCheck(text, kind: kind) else { return [] }
    let primary: NSRegularExpression?
    let quoted: NSRegularExpression?
    switch kind {
    case .image: primary = absImage; quoted = quotedImage
    case .doc: primary = absDoc; quoted = quotedDoc
    case .model: primary = absModel; quoted = quotedModel
    }
    var out = matches(primary, in: text)
    if text.contains("`") { out += matches(quoted, in: text) }
    return out
  }

  /// 文本里形如 docs/a.md、TODO.md、assets/novice.glb 的相对路径（未解析）
  static func relative(in text: String, kind: Kind) -> [String] {
    guard quickCheck(text, kind: kind) else { return [] }
    switch kind {
    case .image: return matches(relImage, in: text)
    case .doc: return matches(relDoc, in: text)
    case .model: return matches(relModel, in: text)
    }
  }

  /// 统一成一个可比对的绝对路径：解 % 编码、展开 ~、去掉 ./ ..，/tmp、/var 统一成 /private 下的真实位置（避免同一文件出现两次）
  static func normalize(_ raw: String) -> String {
    let decoded = raw.removingPercentEncoding ?? raw
    var p = URL(fileURLWithPath: Paths.expand(decoded)).standardizedFileURL.path
    for link in ["/tmp", "/var", "/etc"] where p == link || p.hasPrefix(link + "/") {
      p = "/private" + p
    }
    return HistoryPaths.resolve(p)
  }

  static func isAbsolute(_ raw: String) -> Bool { raw.hasPrefix("/") || raw.hasPrefix("~/") }

  /// 相对路径依次拼到各个基准目录下，第一个真实存在的文件为准
  static func resolveRelative(_ raw: String, baseDirs: [String]) -> String? {
    let fm = FileManager.default
    for dir in baseDirs {
      let cand = URL(fileURLWithPath: dir).appendingPathComponent(raw).standardizedFileURL.path
      var isDir: ObjCBool = false
      if fm.fileExists(atPath: cand, isDirectory: &isDir), !isDir.boolValue { return cand }
    }
    return nil
  }

  /// 绝对路径原样返回（存在与否由调用方判断），相对路径解析成存在的绝对路径
  static func resolve(_ raw: String, baseDirs: [String]) -> String? {
    isAbsolute(raw) ? raw : resolveRelative(raw, baseDirs: baseDirs)
  }

  private static let assignRegex = try? NSRegularExpression(
    pattern: #"(?:^|[\s;&|(])([A-Za-z_][A-Za-z0-9_]*)=(["']?)((?:~|/|\$)[^\s;&|"'`)]*)\2"#
  )

  /// 工具命令里常见「SP=/private/tmp/…; cat > $SP/report.md」「S=$SP/shots; screencapture … $S/a.png」：
  /// 同一条命令里先赋值、后引用的 shell 变量（含 $HOME）按出现顺序展开，展开后的文本再做路径识别；认不出的变量原样保留
  static func expandShellVars(_ text: String) -> String {
    guard text.contains("$") else { return text }
    var vars: [(String, String)] = [("HOME", NSHomeDirectory())]
    func substitute(_ str: String) -> String {
      var out = str
      for (name, value) in vars.reversed() {  // 后赋值的优先，长名字不会被短名字误伤（${} 与单词边界）
        out = out.replacingOccurrences(of: "${\(name)}", with: value)
        if let re = try? NSRegularExpression(pattern: "\\$" + name + "(?![A-Za-z0-9_])") {
          out = re.stringByReplacingMatches(
            in: out, range: NSRange(location: 0, length: (out as NSString).length),
            withTemplate: NSRegularExpression.escapedTemplate(for: value))
        }
      }
      return out
    }
    if let re = assignRegex {
      let ns = text as NSString
      for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
        let name = ns.substring(with: m.range(at: 1))
        let value = substitute(ns.substring(with: m.range(at: 3)))
        guard value.hasPrefix("/") || value.hasPrefix("~/") else { continue }
        vars.removeAll { $0.0 == name }
        vars.append((name, value))
      }
    }
    return substitute(text)
  }

  static func uniq(_ dirs: [String]) -> [String] {
    var out: [String] = []
    for d in dirs where !d.isEmpty && !out.contains(d) { out.append(d) }
    return out
  }
}

/// 整个会话文件里出现过的图片与 Markdown 路径（T30）。
/// 时间线首屏只读一批，开场消息和早先的截图可能还没加载；
/// 这里按文件只读一遍全文，之后只读新追加的部分（按字节偏移增量），只看用户消息、AI 回复与工具调用参数，跳过工具结果（体积大、噪音多）。
final class SessionPathIndex: @unchecked Sendable {
  static let shared = SessionPathIndex()

  struct Hit: Hashable {
    var raw: String
    var kind: SessionPaths.Kind
    var fromTool: Bool
  }

  struct Snapshot {
    var hits: [Hit] = []
    var cwds: [String] = []
  }

  private struct Entry {
    var offset: UInt64 = 0
    var hits: [Hit] = []
    var seen = Set<Hit>()
    var cwds: [String] = []

    mutating func add(_ raw: String, _ kind: SessionPaths.Kind, tool: Bool) {
      let h = Hit(raw: raw, kind: kind, fromTool: tool)
      if seen.insert(h).inserted { hits.append(h) }
    }

    mutating func scan(_ text: String, tool: Bool, kinds: [SessionPaths.Kind] = [.image, .doc]) {
      guard text.contains(".") else { return }
      let text = tool ? SessionPaths.expandShellVars(text) : text
      for k in kinds {
        for p in SessionPaths.absolute(in: text, kind: k) { add(p, k, tool: tool) }
        for p in SessionPaths.relative(in: text, kind: k) { add(p, k, tool: tool) }
      }
    }

    mutating func addCwd(_ any: Any?) {
      guard let c = any as? String, c.hasPrefix("/"), !cwds.contains(c), cwds.count < 8 else { return }
      cwds.append(c)
    }
  }

  private let lock = NSLock()
  private var entries: [String: Entry] = [:]

  func snapshot(for s: SessionRef) -> Snapshot {
    lock.lock()
    var e = entries[s.file] ?? Entry()
    lock.unlock()

    let size = ((try? FileManager.default.attributesOfItem(atPath: s.file))?[.size] as? NSNumber)?.uint64Value ?? 0
    if size < e.offset { e = Entry() }  // 文件被重写或截短：从头再来
    if size > e.offset, let h = FileHandle(forReadingAtPath: s.file) {
      defer { try? h.close() }
      if (try? h.seek(toOffset: e.offset)) != nil, let data = try? h.readToEnd(),
         let nl = data.lastIndex(of: 0x0A) {
        // 只处理完整的行；最后半行留到下次文件写完再读
        let chunk = data[data.startIndex...nl]
        let text = String(decoding: chunk, as: UTF8.self)
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
          Self.ingest(String(line), tool: s.tool, into: &e)
        }
        e.offset += UInt64(data.distance(from: data.startIndex, to: nl) + 1)
      }
    }

    lock.lock()
    if (entries[s.file]?.offset ?? 0) <= e.offset { entries[s.file] = e }
    lock.unlock()
    return Snapshot(hits: e.hits, cwds: e.cwds)
  }

  /// 工具参数里所有字符串（file_path、command、patch 正文……），Codex 的 arguments 是 JSON 字符串，先解开
  private static func strings(in any: Any?) -> [String] {
    switch any {
    case let s as String:
      if s.hasPrefix("{"), let data = s.data(using: .utf8),
         let obj = try? JSONSerialization.jsonObject(with: data) {
        return strings(in: obj)
      }
      return [s]
    case let arr as [Any]:
      return arr.flatMap { strings(in: $0) }
    case let dict as [String: Any]:
      return dict.values.flatMap { strings(in: $0) }
    default:
      return []
    }
  }

  private static func ingest(_ line: String, tool: String, into e: inout Entry) {
    switch tool {
    case "agy":
      guard line.contains("USER_INPUT") || line.contains("PLANNER_RESPONSE"),
            let o = FileTail.json(line) else { return }
      switch o["type"] as? String {
      case "USER_INPUT":
        let raw = (o["content"] as? String) ?? ""
        e.scan(raw, tool: false, kinds: [.image])
        e.scan(SessionReader.agyRequest(raw), tool: false, kinds: [.doc])
      case "PLANNER_RESPONSE":
        e.scan((o["content"] as? String) ?? "", tool: false)
        for t in (o["tool_calls"] as? [[String: Any]]) ?? [] {
          for str in strings(in: t["args"] ?? t["arguments"] ?? t["input"]) { e.scan(str, tool: true) }
        }
      default: break
      }

    case "codex":
      if line.contains("\"turn_context\"") || line.contains("\"session_meta\"") {
        if let o = FileTail.json(line), let p = o["payload"] as? [String: Any] { e.addCwd(p["cwd"]) }
        return
      }
      guard line.contains("\"response_item\""),
            !line.contains("\"type\":\"function_call_output\""),
            !line.contains("\"type\":\"custom_tool_call_output\""),
            !line.contains("\"type\":\"reasoning\""),
            let o = FileTail.json(line), let p = o["payload"] as? [String: Any] else { return }
      switch p["type"] as? String {
      case "message":
        let text = ((p["content"] as? [[String: Any]]) ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
        switch p["role"] as? String {
        case "user":
          if !text.hasPrefix("<") && !text.hasPrefix("# AGENTS.md") { e.scan(text, tool: false) }
        case "assistant":
          e.scan(text, tool: false)
        default: break
        }
      case "function_call", "custom_tool_call", "local_shell_call":
        for str in strings(in: p["arguments"] ?? p["action"] ?? p["input"]) { e.scan(str, tool: true) }
      default: break
      }

    default: // Claude Code
      // 工具结果（含整张图片的 base64、整份文件内容）直接跳过，不解析
      guard line.contains("\"message\""), !line.contains("\"type\":\"tool_result\""),
            let o = FileTail.json(line), (o["isMeta"] as? Bool) != true,
            let msg = o["message"] as? [String: Any] else { return }
      e.addCwd(o["cwd"])
      switch o["type"] as? String {
      case "user":
        let originKind = ((o["origin"] as? [String: Any])?["kind"] as? String)
          ?? ((msg["origin"] as? [String: Any])?["kind"] as? String)
        if let originKind, !originKind.isEmpty, originKind != "human" { break }
        let isHuman = (originKind == "human")
        if let str = msg["content"] as? String {
          let clean = ClaudeMessageText.stripPastedContentTags(str)
          if isHuman || !ClaudeMessageText.startsWithSystemTag(clean) { e.scan(clean, tool: false) }
        } else if let arr = msg["content"] as? [[String: Any]] {
          for b in arr {
            switch b["type"] as? String {
            case "text":
              if let t = b["text"] as? String {
                let clean = ClaudeMessageText.stripPastedContentTags(t)
                if isHuman || !ClaudeMessageText.startsWithSystemTag(clean) { e.scan(clean, tool: false) }
              }
            case "image":
              if let src = b["source"] as? [String: Any], let p = src["path"] as? String {
                e.add(p, .image, tool: false)
              }
            default: break
            }
          }
        }
      case "assistant":
        for b in (msg["content"] as? [[String: Any]]) ?? [] {
          switch b["type"] as? String {
          case "text":
            e.scan((b["text"] as? String) ?? "", tool: false)
          case "tool_use":
            for str in strings(in: b["input"]) { e.scan(str, tool: true) }
          default: break
          }
        }
      default: break
      }
    }
  }
}

/// 截图缩略图：ImageIO 直接出小图，不把整张大 PNG 解码进内存
enum Thumbs {
  nonisolated(unsafe) private static let cache = NSCache<NSString, NSImage>()

  static func cached(_ path: String) -> NSImage? { cache.object(forKey: path as NSString) }

  static func make(_ path: String, size: Int = 420) -> NSImage? {
    let resolved = HistoryPaths.resolve(path)
    let key = "\(resolved)#\(size)" as NSString
    if let i = cache.object(forKey: key) { return i }
    guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: resolved) as CFURL, nil) else { return nil }
    let opts: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: size,
    ]
    guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
    let img = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    cache.setObject(img, forKey: key)
    return img
  }
}
