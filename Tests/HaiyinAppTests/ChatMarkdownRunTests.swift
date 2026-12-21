import AppKit
import XCTest
@testable import HaiyinApp

@MainActor
final class ChatMarkdownRunTests: XCTestCase {
  typealias Block = ChatMarkdown.Block

  func testParagraphListHeadingJoinIntoOneRun() {
    let blocks: [Block] = [
      .heading(2, "标题"), .para("第一段"), .bullet(0, "项一"), .numbered(1, "1", "子项"), .heading(3, "小节"), .para("第二段"),
    ]
    XCTAssertEqual(ChatMarkdown.textRuns(blocks), [.text(blocks)])
  }

  func testBreakingBlocksSplitRuns() {
    let blocks: [Block] = [
      .para("开头"), .bullet(0, "项"),
      .code("swift", "let a = 1"),
      .heading(1, "标题"),
      .quote("引用"),
      .para("中间"),
      .table(["a"], [["1"]]),
      .rule,
      .para("结尾"),
    ]
    XCTAssertEqual(ChatMarkdown.textRuns(blocks), [
      .text([.para("开头"), .bullet(0, "项")]),
      .block(.code("swift", "let a = 1")),
      .text([.heading(1, "标题")]),
      .block(.quote("引用")),
      .text([.para("中间")]),
      .block(.table(["a"], [["1"]])),
      .block(.rule),
      .text([.para("结尾")]),
    ])
  }

  func testEmptyAndOnlyBreakingBlocks() {
    XCTAssertEqual(ChatMarkdown.textRuns([]), [])
    XCTAssertEqual(ChatMarkdown.textRuns([.rule, .code("", "x")]), [.block(.rule), .block(.code("", "x"))])
  }

  func testRunAttributedPlainTextOrderAndMarkers() {
    let blocks: [Block] = [
      .heading(2, "**标题**"),
      .para("第一行 `code`\n第二行 [链接](https://example.com)"),
      .bullet(0, "项一"),
      .bullet(1, "嵌套"),
      .numbered(0, "10", "编号"),
    ]
    let s = ChatMarkdown.runAttributed(blocks, fontSize: 14.5)
    XCTAssertEqual(s.string, "标题\n第一行 code\n第二行 链接\n•\t项一\n◦\t嵌套\n10.\t编号")
  }

  func testRunAttributedSpacingAndIndent() {
    let blocks: [Block] = [.heading(1, "标题"), .para("段\n软换行"), .bullet(0, "项一"), .bullet(1, "嵌套")]
    let s = ChatMarkdown.runAttributed(blocks, fontSize: 14.5)
    let ns = s.string as NSString
    func style(_ text: String) -> NSParagraphStyle {
      s.attribute(.paragraphStyle, at: ns.range(of: text).location, effectiveRange: nil) as! NSParagraphStyle
    }
    // 标题后：4pt 文字到线 + 1pt 线 + 4pt
    XCTAssertEqual(style("段").paragraphSpacingBefore, 9)
    // 段落内软换行只有行距，没有块间距
    XCTAssertEqual(style("软换行").paragraphSpacingBefore, 0)
    XCTAssertEqual(style("软换行").lineSpacing, ChatMarkdown.bodyLineSpacing(for: 14.5))
    XCTAssertEqual(style("项一").paragraphSpacingBefore, 8)
    XCTAssertEqual(style("嵌套").paragraphSpacingBefore, 3)
    // 嵌套列表首行缩进 16pt，折行与正文对齐
    XCTAssertEqual(style("嵌套").firstLineHeadIndent, 16)
    XCTAssertGreaterThan(style("嵌套").headIndent, 16 + ChatMarkdown.listMarkerGap)
    XCTAssertEqual(style("嵌套").tabStops.first?.location, style("嵌套").headIndent)
    // 块分隔换行带标记，段落内软换行不带
    let blockBreak = NSAttributedString.Key("HaiyinMarkdownBlockBreak")
    XCTAssertNotNil(s.attribute(blockBreak, at: ns.range(of: "标题").length, effectiveRange: nil))
    XCTAssertNil(s.attribute(blockBreak, at: ns.range(of: "段\n").location + 1, effectiveRange: nil))
    // h1 / h2 标题带分隔线标记
    XCTAssertNotNil(s.attribute(NSAttributedString.Key("HaiyinMarkdownHeadingRule"), at: 0, effectiveRange: nil))
  }
}
