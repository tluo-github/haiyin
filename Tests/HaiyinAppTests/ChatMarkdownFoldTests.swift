import XCTest
@testable import HaiyinApp

final class ChatMarkdownFoldTests: XCTestCase {
  func testCharThreshold() {
    XCTAssertFalse(ChatMarkdown.needsFold(String(repeating: "字", count: 1500)))
    XCTAssertFalse(ChatMarkdown.needsFold(String(repeating: "字", count: 2000)))
    XCTAssertTrue(ChatMarkdown.needsFold(String(repeating: "字", count: 2001)))
    XCTAssertEqual(ChatMarkdown.previewChars, 1400)
    XCTAssertEqual(ChatMarkdown.previewLines, 24)
  }

  func testLineThreshold() {
    let lines30 = Array(repeating: "短行内容", count: 30).joined(separator: "\n")
    let lines80 = Array(repeating: "短行内容", count: 80).joined(separator: "\n")
    let lines81 = Array(repeating: "短行内容", count: 81).joined(separator: "\n")

    XCTAssertFalse(ChatMarkdown.needsFold(lines30))
    XCTAssertFalse(ChatMarkdown.needsFold(lines80))
    XCTAssertTrue(ChatMarkdown.needsFold(lines81))
  }

  func testCodeBlockFoldThreshold() {
    let lines25 = (1...25).map { "let line\($0) = \($0)" }.joined(separator: "\n")
    let lines26 = (1...26).map { "let line\($0) = \($0)" }.joined(separator: "\n")

    XCTAssertEqual(ChatMarkdown.codeLineCount(""), 0)
    XCTAssertEqual(ChatMarkdown.codeLineCount("single"), 1)
    XCTAssertEqual(ChatMarkdown.codeLineCount(lines25), 25)
    XCTAssertEqual(ChatMarkdown.codeLineCount(lines26), 26)

    XCTAssertFalse(ChatMarkdown.needsCodeFold(""))
    XCTAssertFalse(ChatMarkdown.needsCodeFold(lines25))
    XCTAssertTrue(ChatMarkdown.needsCodeFold(lines26))
  }

  func testCodeBlockFoldPreview() {
    let lines30 = (1...30).map { "line-\($0)" }.joined(separator: "\n")
    let preview = ChatMarkdown.foldedCodePreview(lines30)
    let previewLines = preview.components(separatedBy: "\n")

    XCTAssertEqual(previewLines.count, ChatMarkdown.codeFoldPreviewLines)
    XCTAssertEqual(previewLines.first, "line-1")
    XCTAssertEqual(previewLines.last, "line-12")
  }

  func testReadingWidthAdaptiveAndUserBubbleRatio() {
    XCTAssertEqual(ChatLayout.readingMaxWidthCap, 900)
    // 可用宽度不足上限时：可用宽度减去左右各 32pt
    XCTAssertEqual(ChatLayout.readingWidth(for: 700), 636)
    XCTAssertEqual(ChatLayout.readingWidth(for: 900), 836)
    // 可用宽度超过上限时：受 900 上限约束
    XCTAssertEqual(ChatLayout.readingWidth(for: 1400), 900)
    // 用户气泡最大宽度为阅读列的 85%
    XCTAssertEqual(ChatLayout.userBubbleMaxWidth(for: 900), 765, accuracy: 0.01)
    XCTAssertEqual(ChatLayout.userBubbleMaxWidth(for: 736), 625.6, accuracy: 0.01)
  }
}
