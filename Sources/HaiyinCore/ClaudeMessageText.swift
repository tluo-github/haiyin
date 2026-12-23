import Foundation

/// Claude Code 用户消息文本去壳与系统标签判定（HaiyinCore 与 HaiyinApp 共用）。
public enum ClaudeMessageText {
  /// 旧记录缺少 `origin` 时需要跳过的 Claude Code 系统标签名（小写）。
  public static let knownSystemTags: Set<String> = [
    "task-notification",
    "command-name",
    "command-message",
    "command-args",
    "local-command-stdout",
    "local-command-stderr",
    "local-command-caveat",
    "system-reminder",
    "bash-input",
    "bash-stdout",
    "bash-stderr",
  ]

  private static let pairedPastedRegex = try! NSRegularExpression(
    pattern: #"<pasted_content(?:\s[^>\n]*)?>\r?\n?([\s\S]*?)\r?\n?</pasted_content(?:\s[^>\n]*)?>"#
  )
  private static let strayOpenPastedRegex = try! NSRegularExpression(
    pattern: #"<pasted_content(?:\s[^>\n]*)?>\r?\n?"#
  )
  private static let strayClosePastedRegex = try! NSRegularExpression(
    pattern: #"\r?\n?</pasted_content(?:\s[^>\n]*)?>"#
  )

  /// 去掉 Claude Code 括号粘贴包裹的 `<pasted_content …>` / `</pasted_content …>` 标签，保留正文；
  /// 支持前后手打文字、多段粘贴与截断残壳，正文里其他 `<` 不动。
  public static func stripPastedContentTags(_ text: String) -> String {
    guard text.contains("pasted_content") else { return text }

    var result = replacePairedPastedTags(in: text)
    if result.contains("pasted_content") {
      result = removeMatches(of: strayOpenPastedRegex, in: result)
      result = removeMatches(of: strayClosePastedRegex, in: result)
    }
    return result
  }

  /// 判断文本（去除首尾空白后）是否以已知的 Claude Code 系统标签开头。
  public static func startsWithSystemTag(_ text: String) -> Bool {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.hasPrefix("<") else { return false }
    let afterOpen = trimmed.dropFirst()
    let tag = afterOpen.prefix { ch in
      ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-")
    }
    guard !tag.isEmpty else { return false }
    let rest = afterOpen.dropFirst(tag.count)
    guard let next = rest.first, next == ">" || next == "/" || next.isWhitespace else {
      return false
    }
    return knownSystemTags.contains(tag.lowercased())
  }

  private static func replacePairedPastedTags(in text: String) -> String {
    let ns = text as NSString
    let matches = pairedPastedRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
    guard !matches.isEmpty else { return text }
    var out = ""
    out.reserveCapacity(text.count)
    var cursor = 0
    for m in matches {
      if m.range.location > cursor {
        out += ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor))
      }
      let inner = m.range(at: 1)
      if inner.location != NSNotFound, inner.length > 0 {
        out += ns.substring(with: inner)
      }
      cursor = m.range.location + m.range.length
    }
    if cursor < ns.length {
      out += ns.substring(from: cursor)
    }
    return out
  }

  private static func removeMatches(of regex: NSRegularExpression, in text: String) -> String {
    let ns = text as NSString
    let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
    guard !matches.isEmpty else { return text }
    var out = ""
    out.reserveCapacity(text.count)
    var cursor = 0
    for m in matches {
      if m.range.location > cursor {
        out += ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor))
      }
      cursor = m.range.location + m.range.length
    }
    if cursor < ns.length {
      out += ns.substring(from: cursor)
    }
    return out
  }
}
