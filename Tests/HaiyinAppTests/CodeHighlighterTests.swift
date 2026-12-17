import XCTest
@testable import HaiyinApp

final class CodeHighlighterTests: XCTestCase {
  private func tokenTexts(_ code: String, language: String, kind: CodeHighlighter.TokenKind) -> [String] {
    CodeHighlighter.tokenize(code, language: language)
      .filter { $0.kind == kind }
      .map { String(code[$0.range]) }
  }

  func testSwiftTokens() {
    let code = """
    // 单行注释
    struct Demo {
      let count = 42
      let name = "hello // not comment"
      /* 块注释 */
      func run() async -> Bool { return true }
    }
    """
    let keywords = tokenTexts(code, language: "swift", kind: .keyword)
    let strings = tokenTexts(code, language: "swift", kind: .string)
    let comments = tokenTexts(code, language: "swift", kind: .comment)
    let numbers = tokenTexts(code, language: "swift", kind: .number)

    XCTAssertTrue(keywords.contains("struct"))
    XCTAssertTrue(keywords.contains("let"))
    XCTAssertTrue(keywords.contains("func"))
    XCTAssertTrue(keywords.contains("async"))
    XCTAssertTrue(keywords.contains("return"))
    XCTAssertTrue(keywords.contains("true"))
    XCTAssertEqual(strings, ["\"hello // not comment\""])
    XCTAssertEqual(comments, ["// 单行注释", "/* 块注释 */"])
    XCTAssertEqual(numbers, ["42"])
  }

  func testBashTokens() {
    let code = """
    # 部署脚本
    export PORT=8080
    if [ -n "$PORT" ]; then
      echo "running # ok"
    fi
    """
    let keywords = tokenTexts(code, language: "bash", kind: .keyword)
    let strings = tokenTexts(code, language: "sh", kind: .string)
    let comments = tokenTexts(code, language: "zsh", kind: .comment)
    let numbers = tokenTexts(code, language: "bash", kind: .number)

    XCTAssertTrue(keywords.contains("export"))
    XCTAssertTrue(keywords.contains("if"))
    XCTAssertTrue(keywords.contains("then"))
    XCTAssertTrue(keywords.contains("echo"))
    XCTAssertTrue(keywords.contains("fi"))
    XCTAssertTrue(strings.contains("\"running # ok\""))
    XCTAssertEqual(comments, ["# 部署脚本"])
    XCTAssertEqual(numbers, ["8080"])
  }

  func testJSONTokens() {
    let code = """
    {
      "name": "haiyin",
      "width": 960,
      "enabled": true,
      "extra": null
    }
    """
    let keywords = tokenTexts(code, language: "json", kind: .keyword)
    let strings = tokenTexts(code, language: "json", kind: .string)
    let numbers = tokenTexts(code, language: "json", kind: .number)

    XCTAssertEqual(keywords, ["true", "null"])
    XCTAssertTrue(strings.contains("\"haiyin\""))
    XCTAssertEqual(numbers, ["960"])
  }

  func testPythonTokens() {
    let code = """
    # 计算示例
    def add(a, b=3.14):
        msg = "sum # ok"
        return a + b if True else None
    """
    let keywords = tokenTexts(code, language: "python", kind: .keyword)
    let strings = tokenTexts(code, language: "py", kind: .string)
    let comments = tokenTexts(code, language: "python", kind: .comment)
    let numbers = tokenTexts(code, language: "python", kind: .number)

    XCTAssertTrue(keywords.contains("def"))
    XCTAssertTrue(keywords.contains("return"))
    XCTAssertTrue(keywords.contains("True"))
    XCTAssertTrue(keywords.contains("None"))
    XCTAssertEqual(strings, ["\"sum # ok\""])
    XCTAssertEqual(comments, ["# 计算示例"])
    XCTAssertEqual(numbers, ["3.14"])
  }

  func testMarkdownTokens() {
    let code = """
    # 标题
    > 引用说明
    1. 第一项使用 `ChatMarkdown` 渲染 **重点**
    <!-- 注释 -->
    """
    let keywords = tokenTexts(code, language: "markdown", kind: .keyword)
    let strings = tokenTexts(code, language: "md", kind: .string)
    let comments = tokenTexts(code, language: "markdown", kind: .comment)
    let numbers = tokenTexts(code, language: "markdown", kind: .number)

    XCTAssertTrue(keywords.contains("# 标题"))
    XCTAssertTrue(keywords.contains("**重点**"))
    XCTAssertEqual(strings, ["`ChatMarkdown`"])
    XCTAssertTrue(comments.contains("> 引用说明"))
    XCTAssertTrue(comments.contains("<!-- 注释 -->"))
    XCTAssertEqual(numbers, ["1."])
  }

  func testHighlightPreservesTextAndHandlesUnknownLanguage() {
    let code = "plain text 123"
    let plain = CodeHighlighter.highlight(code, language: "unknown")
    XCTAssertEqual(String(plain.characters), code)
    XCTAssertTrue(CodeHighlighter.tokenize(code, language: "unknown").isEmpty)

    let swiftCode = "let x = 1 // ok"
    let highlighted = CodeHighlighter.highlight(swiftCode, language: "swift")
    XCTAssertEqual(String(highlighted.characters), swiftCode)
    XCTAssertGreaterThan(highlighted.runs.count, 1)
  }
}
