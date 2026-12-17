import Foundation

/// 会话页用户气泡里「海印转发的群/私聊消息」显示排版：
/// 只改界面展示，不动原始会话文件与投递格式。
enum DeliveredMessageFormat {
  struct Parsed: Equatable, Sendable {
    var label: String?
    var body: String
    var replyHint: String?
  }

  /// 触发按句断行的正文阈值（超过该字数且原本无换行时断行）
  static let sentenceBreakThreshold = 80

  private static let recognizedPrefixes = [
    "【AI 群",
    "【项目群",
    "【跨项目群",
    "【私聊",
  ]

  /// 识别并拆解海印转发的群/私聊消息；普通用户输入、开场白等返回 nil。
  static func parse(_ text: String) -> Parsed? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard recognizedPrefixes.contains(where: { trimmed.hasPrefix($0) }) else {
      return nil
    }
    let afterOpen = trimmed.index(after: trimmed.startIndex)
    guard let closeIdx = trimmed[afterOpen...].firstIndex(of: "】") else {
      return nil
    }

    let rawHeader = String(trimmed[afterOpen..<closeIdx])
    let formattedLabel = rawHeader
      .replacingOccurrences(of: "｜", with: " · ")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    let label: String? = formattedLabel.isEmpty ? nil : formattedLabel

    let senderFromHeader = extractSender(fromHeader: rawHeader)
    var rest = String(trimmed[trimmed.index(after: closeIdx)...])
      .trimmingCharacters(in: .whitespacesAndNewlines)

    // 拆出末尾的回复说明（短消息为「 ｜ 回复：…」，长消息为「。回复：…」）
    var replyHint: String?
    if let range = rest.range(of: " ｜ 回复：", options: .backwards) {
      let hintStart = rest.index(range.lowerBound, offsetBy: 3) // 跳过 " ｜ "
      replyHint = String(rest[hintStart...]).trimmingCharacters(in: .whitespacesAndNewlines)
      rest = String(rest[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
    } else if let range = rest.range(of: "｜回复：", options: .backwards) {
      let hintStart = rest.index(after: range.lowerBound) // 跳过 "｜"
      replyHint = String(rest[hintStart...]).trimmingCharacters(in: .whitespacesAndNewlines)
      rest = String(rest[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
    } else if let range = rest.range(of: "。回复：", options: .backwards) {
      // 长消息「…后回复。回复：…」保留正文末尾的句号
      let hintStart = rest.index(after: range.lowerBound)
      replyHint = String(rest[hintStart...]).trimmingCharacters(in: .whitespacesAndNewlines)
      rest = String(rest[..<hintStart]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // 去掉开头的「<发言人>：」（长消息形如「<发言人> 发来长消息，…」，不带冒号，保留原样）
    rest = stripLeadingSender(rest, expectedSender: senderFromHeader)
      .trimmingCharacters(in: .whitespacesAndNewlines)

    let body = breakSentences(rest)
    return Parsed(label: label, body: body, replyHint: replyHint)
  }

  /// 正文没有换行且超过 80 字时，在每个「。」后断行（末尾的不加）。
  static func breakSentences(_ text: String) -> String {
    guard text.count > sentenceBreakThreshold, !text.contains(where: \.isNewline) else {
      return text
    }
    var out = ""
    out.reserveCapacity(text.count + 8)
    var idx = text.startIndex
    while idx < text.endIndex {
      let ch = text[idx]
      out.append(ch)
      idx = text.index(after: idx)
      if ch == "。" {
        var next = idx
        while next < text.endIndex && (text[next] == " " || text[next] == "\t") {
          next = text.index(after: next)
        }
        if next < text.endIndex {
          out.append("\n")
          idx = next
        }
      }
    }
    return out
  }

  private static func extractSender(fromHeader header: String) -> String? {
    let parts = header.components(separatedBy: "｜")
    if let last = parts.last, last.hasSuffix(" @了你") {
      let name = String(last.dropLast(" @了你".count)).trimmingCharacters(in: .whitespaces)
      if !name.isEmpty { return name }
    }
    if let first = parts.first, first.hasPrefix("私聊·") {
      let name = String(first.dropFirst("私聊·".count)).trimmingCharacters(in: .whitespaces)
      if !name.isEmpty { return name }
    }
    return nil
  }

  private static func stripLeadingSender(_ text: String, expectedSender: String?) -> String {
    if let sender = expectedSender, !sender.isEmpty {
      let prefix = sender + "："
      if text.hasPrefix(prefix) {
        return String(text.dropFirst(prefix.count))
      }
      return text
    }
    guard let colonIdx = text.firstIndex(of: "：") else { return text }
    let candidate = String(text[..<colonIdx])
    guard !candidate.isEmpty, candidate.count <= 40 else { return text }
    let forbidden = CharacterSet(charactersIn: "\n\r。，、；！？/\\")
    if candidate.rangeOfCharacter(from: forbidden) != nil {
      return text
    }
    if candidate.contains("发来长消息") || candidate.contains("发来第") {
      return text
    }
    return String(text[text.index(after: colonIdx)...])
  }
}
