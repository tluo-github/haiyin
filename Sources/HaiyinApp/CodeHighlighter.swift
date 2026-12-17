import AppKit
import Foundation
import SwiftUI

/// 轻量代码语法着色：正则实现、零第三方依赖。
/// 覆盖 swift / bash / json / python / markdown 的关键字、字符串、注释、数字；浅色暗色颜色定义在 `DS`。
enum CodeHighlighter {
  enum Language: Equatable {
    case swift
    case bash
    case json
    case python
    case markdown
    case javascript
    case html
    case css
    case rust
    case go
    case plain

    init(raw: String) {
      switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
      case "swift": self = .swift
      case "bash", "sh", "zsh", "shell": self = .bash
      case "json", "jsonc": self = .json
      case "python", "py": self = .python
      case "markdown", "md": self = .markdown
      case "js", "javascript", "ts", "typescript", "jsx", "tsx", "mjs", "cjs": self = .javascript
      case "html", "htm", "xml", "svg": self = .html
      case "css", "scss", "less": self = .css
      case "rs", "rust": self = .rust
      case "go", "golang": self = .go
      default: self = .plain
      }
    }
  }

  enum TokenKind: Equatable {
    case plain
    case keyword
    case string
    case comment
    case number
  }

  struct Token: Equatable {
    var kind: TokenKind
    var range: Range<String.Index>
  }

  private struct Rule {
    var regex: NSRegularExpression
    var kindByGroup: [(Int, TokenKind)]
  }

  private static let maxHighlightChars = 50_000

  private final class HighlightBox {
    let value: AttributedString
    init(_ value: AttributedString) { self.value = value }
  }

  private final class HighlightCache: @unchecked Sendable {
    private let cache: NSCache<NSString, HighlightBox> = {
      let c = NSCache<NSString, HighlightBox>()
      c.countLimit = 400
      return c
    }()

    func get(_ key: String) -> AttributedString? {
      cache.object(forKey: key as NSString)?.value
    }

    func set(_ value: AttributedString, for key: String) {
      cache.setObject(HighlightBox(value), forKey: key as NSString)
    }
  }

  private static let cache = HighlightCache()

  private static let swiftRule: Rule = makeRule([
    (#"/\*[\s\S]*?\*/|//[^\n]*"#, .comment),
    (##""""[\s\S]*?"""|"(?:\\.|[^"\\\n])*""##, .string),
    (#"\b(?:import|struct|class|enum|protocol|extension|func|var|let|if|else|guard|switch|case|default|for|while|repeat|in|return|break|continue|throw|throws|rethrows|try|catch|do|defer|async|await|actor|nonisolated|isolated|private|fileprivate|internal|public|open|static|final|override|mutating|weak|unowned|lazy|some|any|where|as|is|nil|true|false|self|Self|super|init|deinit|typealias|associatedtype|inout)\b|@[A-Za-z_][A-Za-z0-9_]*"#, .keyword),
    (#"\b(?:0x[0-9a-fA-F_]+|0b[01_]+|0o[0-7_]+|\d[\d_]*(?:\.\d[\d_]*)?(?:[eE][+-]?\d[\d_]*)?)\b"#, .number),
  ])

  private static let bashRule: Rule = makeRule([
    (#"(?m)(?:^|(?<=\s))#[^\n]*"#, .comment),
    (#""(?:\\.|[^"\\])*"|'[^']*'"#, .string),
    (#"\b(?:if|then|else|elif|fi|for|in|do|done|while|until|case|esac|function|return|exit|local|export|readonly|unset|shift|break|continue|true|false|echo|printf|cd|pwd|ls|grep|sed|awk|find|xargs|sudo|set|trap|source)\b"#, .keyword),
    (#"\b\d+(?:\.\d+)?\b"#, .number),
  ])

  private static let jsonRule: Rule = makeRule([
    (#"/\*[\s\S]*?\*/|//[^\n]*"#, .comment),
    (#""(?:\\.|[^"\\\n])*""#, .string),
    (#"\b(?:true|false|null)\b"#, .keyword),
    (#"(?<![A-Za-z0-9_])-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?\b"#, .number),
  ])

  private static let pythonRule: Rule = makeRule([
    (#"#[^\n]*"#, .comment),
    (##""""[\s\S]*?"""|'''[\s\S]*?'''|[rRbBfFuU]{0,2}"(?:\\.|[^"\\\n])*"|[rRbBfFuU]{0,2}'(?:\\.|[^'\\\n])*'"##, .string),
    (#"\b(?:def|class|return|if|elif|else|for|while|break|continue|pass|import|from|as|try|except|finally|raise|with|yield|lambda|async|await|and|or|not|in|is|None|True|False|global|nonlocal|del|assert|match|case)\b|@[A-Za-z_][A-Za-z0-9_]*"#, .keyword),
    (#"\b(?:0x[0-9a-fA-F_]+|0b[01_]+|0o[0-7_]+|\d[\d_]*(?:\.\d[\d_]*)?(?:[eE][+-]?\d[\d_]*)?)\b"#, .number),
  ])

  private static let markdownRule: Rule = makeRule([
    (#"<!--[\s\S]*?-->|(?m)^>[^\n]*"#, .comment),
    (#"`[^`\n]+`"#, .string),
    (#"(?m)^#{1,6}\s+[^\n]*|\*\*[^*\n]+\*\*"#, .keyword),
    (#"(?m)^\s*\d+\."#, .number),
  ])

  private static let javascriptRule: Rule = makeRule([
    (#"/\*[\s\S]*?\*/|//[^\n]*"#, .comment),
    (#"`(?:\\.|[^`\\])*`|"(?:\\.|[^"\\\n])*"|'(?:\\.|[^'\\\n])*'"#, .string),
    (#"\b(?:async|await|break|case|catch|class|const|continue|debugger|default|delete|do|else|enum|export|extends|false|finally|for|from|function|if|implements|import|in|instanceof|interface|let|new|null|of|package|private|protected|public|return|static|super|switch|this|throw|true|try|type|typeof|undefined|var|void|while|with|yield)\b"#, .keyword),
    (#"\b(?:0x[0-9a-fA-F_]+|\d[\d_]*(?:\.\d[\d_]*)?(?:[eE][+-]?\d[\d_]*)?)\b"#, .number),
  ])

  private static let htmlRule: Rule = makeRule([
    (#"<!--[\s\S]*?-->"#, .comment),
    (#""(?:\\.|[^"\\\n])*"|'(?:\\.|[^'\\\n])*'"#, .string),
    (#"</?[A-Za-z][A-Za-z0-9:-]*|/?>|<!DOCTYPE\b"#, .keyword),
    (#"\b\d+(?:\.\d+)?(?:px|rem|em|%)?\b"#, .number),
  ])

  private static let cssRule: Rule = makeRule([
    (#"/\*[\s\S]*?\*/"#, .comment),
    (#""(?:\\.|[^"\\\n])*"|'(?:\\.|[^'\\\n])*'"#, .string),
    (#"@[a-zA-Z-]+|#[0-9a-fA-F]{3,8}\b|\b(?:var|rgb|rgba|hsl|calc|flex|grid|block|none|auto|solid|important)\b"#, .keyword),
    (#"\b\d+(?:\.\d+)?(?:px|rem|em|vh|vw|%|s|ms|deg)?\b"#, .number),
  ])

  private static let rustRule: Rule = makeRule([
    (#"/\*[\s\S]*?\*/|//[^\n]*"#, .comment),
    (#""(?:\\.|[^"\\\n])*""#, .string),
    (#"\b(?:as|async|await|break|const|continue|crate|dyn|else|enum|extern|false|fn|for|if|impl|in|let|loop|match|mod|move|mut|pub|ref|return|self|Self|static|struct|super|trait|true|type|unsafe|use|where|while)\b"#, .keyword),
    (#"\b(?:0x[0-9a-fA-F_]+|\d[\d_]*(?:\.\d[\d_]*)?)\b"#, .number),
  ])

  private static let goRule: Rule = makeRule([
    (#"/\*[\s\S]*?\*/|//[^\n]*"#, .comment),
    (#"`[^`]*`|"(?:\\.|[^"\\\n])*""#, .string),
    (#"\b(?:break|case|chan|const|continue|default|defer|else|fallthrough|for|func|go|goto|if|import|interface|map|package|range|return|select|struct|switch|type|var|nil|true|false)\b"#, .keyword),
    (#"\b(?:0x[0-9a-fA-F_]+|\d[\d_]*(?:\.\d[\d_]*)?)\b"#, .number),
  ])

  private static func makeRule(_ patterns: [(String, TokenKind)]) -> Rule {
    let joined = patterns.map { "(\($0.0))" }.joined(separator: "|")
    let regex = try! NSRegularExpression(pattern: joined, options: [])
    let groups = patterns.enumerated().map { ($0.offset + 1, $0.element.1) }
    return Rule(regex: regex, kindByGroup: groups)
  }

  private static func rule(for language: Language) -> Rule? {
    switch language {
    case .swift: swiftRule
    case .bash: bashRule
    case .json: jsonRule
    case .python: pythonRule
    case .markdown: markdownRule
    case .javascript: javascriptRule
    case .html: htmlRule
    case .css: cssRule
    case .rust: rustRule
    case .go: goRule
    case .plain: nil
    }
  }

  /// 对代码文本进行轻量词法切分，返回非重叠的着色 Token（不含 plain）
  static func tokenize(_ code: String, language: String) -> [Token] {
    let lang = Language(raw: language)
    guard !code.isEmpty, code.count <= maxHighlightChars, let rule = rule(for: lang) else {
      return []
    }
    let nsRange = NSRange(code.startIndex..<code.endIndex, in: code)
    let matches = rule.regex.matches(in: code, options: [], range: nsRange)
    var tokens: [Token] = []
    tokens.reserveCapacity(matches.count)
    for match in matches {
      guard let range = Range(match.range, in: code) else { continue }
      var kind: TokenKind = .plain
      for (groupIndex, groupKind) in rule.kindByGroup {
        if match.range(at: groupIndex).location != NSNotFound {
          kind = groupKind
          break
        }
      }
      if kind != .plain {
        tokens.append(Token(kind: kind, range: range))
      }
    }
    return tokens
  }

  /// 返回带语法着色的 `AttributedString`（动态 `NSColor` 自动适配浅色与暗夜）
  static func highlight(_ code: String, language: String) -> AttributedString {
    let lang = Language(raw: language)
    let key = "\(lang)|\0|\(code)"
    if let cached = cache.get(key) { return cached }

    var attributed = AttributedString(code)
    attributed.foregroundColor = Color(nsColor: DS.codeText)

    let tokens = tokenize(code, language: language)
    for token in tokens {
      guard let attrRange = Range(token.range, in: attributed) else { continue }
      attributed[attrRange].foregroundColor = color(for: token.kind)
    }

    cache.set(attributed, for: key)
    return attributed
  }

  private static func color(for kind: TokenKind) -> Color {
    switch kind {
    case .plain: Color(nsColor: DS.codeText)
    case .keyword: Color(nsColor: DS.syntaxKeyword)
    case .string: Color(nsColor: DS.syntaxString)
    case .comment: Color(nsColor: DS.syntaxComment)
    case .number: Color(nsColor: DS.syntaxNumber)
    }
  }
}
