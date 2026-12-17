import Foundation
import SwiftUI

// 任务来源：项目根目录的 TODO.md。认带「条目 / 编号」「状态」两列的 markdown 表格，
// 每张表按它上面的 ## 标题分组；每条的正文是以「### <编号>」开头的那一节。以后加别的来源，另写一个 parse 就行。

enum TodoColumn: Int, CaseIterable, Identifiable {
  case active, review, ready, waiting, paused, done
  var id: Int { rawValue }
  var title: String {
    switch self {
    case .active: "进行中"
    case .review: "待验收"
    case .ready: "可开工"
    case .waiting: "等前置"
    case .paused: "暂停"
    case .done: "已完成"
    }
  }
  var color: Color {
    switch self {
    case .active: .orange
    case .review: .blue
    case .ready: .green
    case .waiting: .orange
    case .paused: .gray
    case .done: .secondary
    }
  }
}

struct TodoItem: Identifiable, Hashable {
  var id: String          // T59、V2-1
  var order: String
  var title: String
  var detail: String
  var owner: String
  var status: String
  var column: TodoColumn
  var section: String
  /// 「依赖」列里的任务编号（如 T26、T29；「T14 ✓」也认成 T14）
  var deps: [String] = []
  /// 「副本 / 分支」列原文（去掉反引号），成员副本已删时信息卡拿它兜底
  var workplace: String = ""

  /// 节点卡片用的短标题：取条目开头加粗或前 20 字
  var shortTitle: String {
    // 标题太短（如「小毛病」）时拼上说明，凑够一眼能懂的 20 字
    let t = title.count <= 5 && !detail.isEmpty ? title + "：" + detail : title
    return t.count > 20 ? String(t.prefix(20)) + "…" : t
  }

  /// 信息卡用的一句话要点：取说明的第一句，最多 60 字
  var gist: String {
    var s = detail.trimmingCharacters(in: .whitespaces)
    // 去掉开头的来历括号，如「（站长 12-11 定）：」
    if s.hasPrefix("（") || s.hasPrefix("("), let close = s.firstIndex(where: { $0 == "）" || $0 == ")" }) {
      s = String(s[s.index(after: close)...]).trimmingCharacters(in: CharacterSet(charactersIn: "：: "))
    }
    if let r = s.range(of: #"[。；;！!]|①"#, options: .regularExpression), r.lowerBound > s.startIndex {
      s = String(s[..<r.lowerBound])
    }
    s = s.trimmingCharacters(in: CharacterSet(charactersIn: "（(：: "))
    return s.count > 60 ? String(s.prefix(60)) + "…" : s
  }
}

struct TodoBoard: Hashable {
  var project: String
  var file: String
  var sections: [String]
  var items: [TodoItem]
  var text: String

  /// TODO 里「### T59……」那一节
  func body(for id: String) -> String? {
    let lines = text.components(separatedBy: "\n")
    let pattern = "^###\\s+" + NSRegularExpression.escapedPattern(for: id) + "(?![0-9A-Za-z])"
    guard let start = lines.firstIndex(where: { $0.range(of: pattern, options: .regularExpression) != nil }) else { return nil }
    var end = start + 1
    while end < lines.count, !lines[end].hasPrefix("## "), !lines[end].hasPrefix("### ") { end += 1 }
    return lines[start..<end].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
  }

  static func strip(_ s: String) -> String {
    s.replacingOccurrences(of: "**", with: "")
      .replacingOccurrences(of: "~~", with: "")
      .replacingOccurrences(of: "`", with: "")
      .trimmingCharacters(in: .whitespaces)
  }

  static func cells(_ line: String) -> [String] {
    var t = line.trimmingCharacters(in: .whitespaces)
    if t.hasPrefix("|") { t.removeFirst() }
    if t.hasSuffix("|") { t.removeLast() }
    // 单元格里转义的「\|」（如 `<claude\|codex>`）不算分列
    let guardMark = "\u{1F}"
    return t.replacingOccurrences(of: "\\|", with: guardMark)
      .components(separatedBy: "|")
      .map { $0.replacingOccurrences(of: guardMark, with: "|").trimmingCharacters(in: .whitespaces) }
  }

  /// 一格文字里出现的全部任务编号（按出现顺序去重）：「T26、T29」「T14 ✓」「M1～M6」
  static func taskIDs(in text: String) -> [String] {
    guard let re = try? NSRegularExpression(pattern: #"(?<![A-Za-z0-9])([A-Z]+\d*-?\d+[a-z]?)(?![A-Za-z0-9])"#) else { return [] }
    let ns = text as NSString
    var out: [String] = []
    for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
      let id = ns.substring(with: m.range(at: 1))
      if !out.contains(id) { out.append(id) }
    }
    return out
  }

  static func parse(project: String, file: String, text: String) -> TodoBoard {
    var sections: [String] = []
    var items: [TodoItem] = []
    var heading = ""
    var cols: [String: Int]?
    let lines = text.components(separatedBy: "\n")
    var i = 0
    while i < lines.count {
      let line = lines[i]
      if line.hasPrefix("## ") { heading = String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces) }
      guard line.trimmingCharacters(in: .whitespaces).hasPrefix("|") else { cols = nil; i += 1; continue }
      if cols == nil {
        // 表头：要有「条目」或「编号」，以及「状态」
        let h = cells(line)
        if let item = h.firstIndex(of: "条目") ?? h.firstIndex(of: "编号"), let status = h.firstIndex(of: "状态") {
          var m = ["条目": item, "状态": status, "#列数": h.count]
          for k in ["顺序", "内容", "谁做", "负责", "依赖", "副本 / 分支", "副本/分支"] { if let x = h.firstIndex(of: k) { m[k] = x } }
          cols = m
          if !sections.contains(heading) { sections.append(heading) }
          i += 2 // 跳过 | --- | 分隔行
          continue
        }
        i += 1
        continue
      }
      let c = cells(line)
      // 正文里没转义的「|」会让这一行多出几格：多出来的都算进「内容」列，后面的列整体往后挪
      let extra = max(0, c.count - (cols!["#列数"] ?? c.count))
      let contentCol = cols!["内容"]
      func cell(_ k: String) -> String {
        guard var idx = cols![k] else { return "" }
        if extra > 0, let cc = contentCol {
          if k == "内容" { return c[cc...min(cc + extra, c.count - 1)].joined(separator: "|") }
          if idx > cc { idx += extra }
        }
        return idx < c.count ? c[idx] : ""
      }
      let rawItem = cell("条目")
      let plainItem = strip(rawItem)
      guard let r = plainItem.range(of: #"[A-Za-z]+\d*-?\d+[a-z]?"#, options: .regularExpression) else { i += 1; continue }
      let id = String(plainItem[r])
      let status = strip(cell("状态"))
      let content = cell("内容")
      var title = strip(content), detail = ""
      // 只认开头的加粗当标题（正文中间的加粗是强调，不是标题）
      if let b = content.range(of: #"^\s*\*\*[^*]+\*\*"#, options: .regularExpression) {
        title = strip(String(content[b]))
        detail = strip(String(content[b.upperBound...])).trimmingCharacters(in: CharacterSet(charactersIn: "：: "))
      } else if let colon = title.firstIndex(of: "：") {
        detail = String(title[title.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
        title = String(title[..<colon])
      }
      let done = rawItem.contains("~~") || rawItem.contains("✅") || status.contains("✅")
        || status.range(of: "已合并|已上线|已完成|已部署|^并入", options: .regularExpression) != nil
      let column: TodoColumn
      if done { column = .done }
      else if status.range(of: "暂停|暂缓|废弃|不做|搁置", options: .regularExpression) != nil || plainItem.contains("暂停") { column = .paused }
      else if status.range(of: "待验收|验收中|等验收|待合并|等站长|待站长", options: .regularExpression) != nil { column = .review }
      else if status.range(of: "进行中|在做|开发中", options: .regularExpression) != nil { column = .active }
      else if status.range(of: "可开工|随时", options: .regularExpression) != nil { column = .ready }
      else { column = .waiting }
      let owner = strip(cell("谁做")).isEmpty ? strip(cell("负责")) : strip(cell("谁做"))
      let deps = taskIDs(in: strip(cell("依赖"))).filter { $0 != id }
      let place = strip(cell("副本 / 分支")).isEmpty ? strip(cell("副本/分支")) : strip(cell("副本 / 分支"))
      items.append(TodoItem(id: id, order: strip(cell("顺序")), title: title, detail: detail,
                            owner: owner, status: status, column: column, section: heading,
                            deps: deps, workplace: place == "—" ? "" : place))
      i += 1
    }
    return TodoBoard(project: project, file: file, sections: sections, items: items, text: text)
  }
}
