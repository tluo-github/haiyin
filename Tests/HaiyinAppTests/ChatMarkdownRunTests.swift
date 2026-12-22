import AppKit
import SwiftUI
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

  func testTableColumnPlanTwoColumnsLongTextFillsWidthAndWrapsLastColumn() {
    let plan = ChatMarkdown.tableColumnPlan(naturalWidths: [64, 920], availableWidth: 600)
    XCTAssertFalse(plan.needsHorizontalScroll)
    XCTAssertEqual(plan.widths.count, 2)
    // 第一列按自然宽单行显示，第二列吃掉剩余空间并换行
    XCTAssertEqual(plan.widths[0], 64, accuracy: 0.01)
    XCTAssertEqual(plan.widths[1], 536, accuracy: 0.01)
    XCTAssertEqual(plan.totalWidth, 600, accuracy: 0.01)
  }

  func testTableColumnPlanShortTableScalesToFillWidth() {
    let plan = ChatMarkdown.tableColumnPlan(naturalWidths: [60, 140], availableWidth: 600)
    XCTAssertFalse(plan.needsHorizontalScroll)
    XCTAssertEqual(plan.widths[0], 180, accuracy: 0.01)
    XCTAssertEqual(plan.widths[1], 420, accuracy: 0.01)
    XCTAssertEqual(plan.totalWidth, 600, accuracy: 0.01)
  }

  func testTableColumnPlanThreeColumnsMultipleLongColumnsDistributeRemaining() {
    let plan = ChatMarkdown.tableColumnPlan(naturalWidths: [70, 400, 450], availableWidth: 600)
    XCTAssertFalse(plan.needsHorizontalScroll)
    XCTAssertEqual(plan.widths[0], 70, accuracy: 0.01)
    XCTAssertEqual(plan.widths[1], 265, accuracy: 0.01)
    XCTAssertEqual(plan.widths[2], 265, accuracy: 0.01)
    XCTAssertEqual(plan.totalWidth, 600, accuracy: 0.01)
  }

  func testTableColumnPlanManyColumnsFallbackToHorizontalScroll() {
    // 6 列每列内容都超过 80pt，总最小宽 = 480pt
    let natural: [CGFloat] = [110, 120, 130, 110, 120, 500]
    // 可用宽度 460 < 480：退回横向滚动，超长列按上限封顶仍可换行
    let narrow = ChatMarkdown.tableColumnPlan(naturalWidths: natural, availableWidth: 460)
    XCTAssertTrue(narrow.needsHorizontalScroll)
    XCTAssertEqual(narrow.widths, [110, 120, 130, 110, 120, ChatMarkdown.tableMaxScrollColumnWidth])

    // 可用宽度 520 >= 480：放得下，不横向滚动，撑满 520 且每列 >= 80pt
    let wide = ChatMarkdown.tableColumnPlan(naturalWidths: natural, availableWidth: 520)
    XCTAssertFalse(wide.needsHorizontalScroll)
    XCTAssertEqual(wide.totalWidth, 520, accuracy: 0.01)
    XCTAssertTrue(wide.widths.allSatisfy { $0 >= ChatMarkdown.tableMinColumnWidth - 0.01 })
  }

  func testTableSwiftUIRenderingWrapsAndScrollsOnlyWhenNeeded() {
    let twoColShort = """
    | 平台 | 状态 |
    | --- | --- |
    | macOS | 已完成 |
    """
    let twoColLong = """
    | 平台 | 状态 |
    | --- | --- |
    | macOS | 已下 65 MB / 约 120 MB，正在校验签名与公证票据并准备写入本地安装目录，完成后会自动刷新版本状态与日志摘要 |
    """
    let sixColWide = """
    | 构建平台 | 目标架构 | 安装包大小 | 签名校验 | 公证状态 | 发布渠道说明 |
    | --- | --- | --- | --- | --- | --- |
    | macOS 15 | arm64 通用 | 128.4 MB | 开发者证书通过 | 苹果公证已盖章 | GitHub Release 正式版自动分发 |
    """

    func host(_ md: String, width: CGFloat) -> NSHostingView<AnyView> {
      let view = AnyView(
        ChatMarkdown(text: md, fontSize: 14.5, fillWidth: true)
          .frame(width: width, alignment: .leading)
      )
      let hv = NSHostingView(rootView: view)
      hv.frame = CGRect(x: 0, y: 0, width: width, height: 800)
      hv.layoutSubtreeIfNeeded()
      return hv
    }

    func hasScrollView(_ view: NSView) -> Bool {
      if view is NSScrollView { return true }
      return view.subviews.contains(where: hasScrollView)
    }

    // 2 列短表 vs 2 列长表：都不走横向滚动，且长表因多行换行高度明显更高
    let shortHost = host(twoColShort, width: 520)
    let longHost = host(twoColLong, width: 520)
    XCTAssertFalse(hasScrollView(shortHost))
    XCTAssertFalse(hasScrollView(longHost))
    XCTAssertEqual(shortHost.fittingSize.width, 520, accuracy: 2)
    XCTAssertEqual(longHost.fittingSize.width, 520, accuracy: 2)
    XCTAssertGreaterThan(longHost.fittingSize.height, shortHost.fittingSize.height + 16)

    // 6 列宽表在 400pt 窄宽下（480 > 400）自动退回横向滚动
    let sixNarrowHost = host(sixColWide, width: 400)
    XCTAssertTrue(hasScrollView(sixNarrowHost))

    // 6 列宽表在 640pt 宽下（480 <= 640）不横向滚动，直接撑满 640pt
    let sixWideHost = host(sixColWide, width: 640)
    XCTAssertFalse(hasScrollView(sixWideHost))
    XCTAssertEqual(sixWideHost.fittingSize.width, 640, accuracy: 2)
  }

  func testInlineCodePillsWrappedInIndentedBulletExcludeIndentAndTrailingBlank() {
    let attr = ChatMarkdown.runAttributed(
      [.bullet(1, "下载地址为 `release-assets.githubusercontent.com/haiyin/pkg` 请校验")],
      fontSize: 14.5
    )
    let ts = NSTextStorage(attributedString: attr)
    let lm = NSLayoutManager()
    let containerWidth: CGFloat = 290
    let tc = NSTextContainer(size: NSSize(width: containerWidth, height: .greatestFiniteMagnitude))
    tc.lineFragmentPadding = 3
    lm.addTextContainer(tc)
    ts.addLayoutManager(lm)
    lm.ensureLayout(for: tc)

    let ns = ts.string as NSString
    let codeRange = ns.range(of: "release-assets.githubusercontent.com/haiyin/pkg")
    XCTAssertNotEqual(codeRange.location, NSNotFound)
    let glyphRange = lm.glyphRange(forCharacterRange: codeRange, actualCharacterRange: nil)
    let font = ts.attribute(.font, at: codeRange.location, effectiveRange: nil) as? NSFont
    let capHeight = font.map { ceil($0.ascender - $0.descender) + 3 }
    let style = ts.attribute(.paragraphStyle, at: codeRange.location, effectiveRange: nil) as! NSParagraphStyle

    let pills = ChatMarkdown.inlineCodePillRects(
      layoutManager: lm,
      textContainer: tc,
      textStorage: ts,
      glyphRange: glyphRange,
      origin: .zero,
      capHeight: capHeight
    )

    // 确认发生了跨行，且每行各画一块
    XCTAssertGreaterThanOrEqual(pills.count, 2)
    // 第一行不能延伸到容器右边界（前面放不下完整单词，在 release- 后断行，右边还有大片空白）
    XCTAssertLessThan(pills[0].maxX, containerWidth - 20)
    // 第二行起点必须在列表折行缩进 headIndent 处，不能把行首缩进区包进来
    XCTAssertGreaterThanOrEqual(pills[1].minX, style.headIndent - 0.5)
    // 每块高度都贴合字高（不被行距拉高）
    for pill in pills {
      XCTAssertGreaterThanOrEqual(pill.height, 12)
      if let capHeight {
        XCTAssertLessThanOrEqual(pill.height, capHeight + 0.5)
      }
    }
  }

  func testInlineCodePillSingleLineMatchesEnclosingRect() {
    let attr = ChatMarkdown.runAttributed([.para("看看 `short-code` 效果")], fontSize: 14.5)
    let ts = NSTextStorage(attributedString: attr)
    let lm = NSLayoutManager()
    let tc = NSTextContainer(size: NSSize(width: CGFloat(500), height: .greatestFiniteMagnitude))
    tc.lineFragmentPadding = 3
    lm.addTextContainer(tc)
    ts.addLayoutManager(lm)
    lm.ensureLayout(for: tc)

    let ns = ts.string as NSString
    let codeRange = ns.range(of: "short-code")
    let glyphRange = lm.glyphRange(forCharacterRange: codeRange, actualCharacterRange: nil)
    let font = ts.attribute(.font, at: codeRange.location, effectiveRange: nil) as? NSFont
    let capHeight = font.map { ceil($0.ascender - $0.descender) + 3 }

    let pills = ChatMarkdown.inlineCodePillRects(
      layoutManager: lm,
      textContainer: tc,
      textStorage: ts,
      glyphRange: glyphRange,
      origin: .zero,
      capHeight: capHeight
    )

    var legacy: [NSRect] = []
    lm.enumerateEnclosingRects(
      forGlyphRange: glyphRange,
      withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0),
      in: tc
    ) { rect, _ in
      let h = capHeight.map { min(rect.height, $0) } ?? rect.height
      legacy.append(NSRect(x: rect.minX - 2.5, y: rect.minY + 0.5, width: rect.width + 5, height: max(12, h)))
    }

    XCTAssertEqual(pills.count, 1)
    XCTAssertEqual(legacy.count, 1)
    XCTAssertEqual(pills[0].minX, legacy[0].minX, accuracy: 0.01)
    XCTAssertEqual(pills[0].minY, legacy[0].minY, accuracy: 0.01)
    XCTAssertEqual(pills[0].width, legacy[0].width, accuracy: 0.01)
    XCTAssertEqual(pills[0].height, legacy[0].height, accuracy: 0.01)
  }

  func testInlineCodePillsTrimTrailingSpaceBeforeWrap() {
    let attr = ChatMarkdown.runAttributed(
      [.bullet(0, "运行 `swift test --filter ChatMarkdownRunTests --disable-sandbox` 查看结果")],
      fontSize: 14.5
    )
    let ts = NSTextStorage(attributedString: attr)
    let lm = NSLayoutManager()
    let containerWidth: CGFloat = 260
    let tc = NSTextContainer(size: NSSize(width: containerWidth, height: .greatestFiniteMagnitude))
    tc.lineFragmentPadding = 3
    lm.addTextContainer(tc)
    ts.addLayoutManager(lm)
    lm.ensureLayout(for: tc)

    let ns = ts.string as NSString
    let codeRange = ns.range(of: "swift test --filter ChatMarkdownRunTests --disable-sandbox")
    let glyphRange = lm.glyphRange(forCharacterRange: codeRange, actualCharacterRange: nil)
    let font = ts.attribute(.font, at: codeRange.location, effectiveRange: nil) as? NSFont
    let capHeight = font.map { ceil($0.ascender - $0.descender) + 3 }
    let style = ts.attribute(.paragraphStyle, at: codeRange.location, effectiveRange: nil) as! NSParagraphStyle

    let pills = ChatMarkdown.inlineCodePillRects(
      layoutManager: lm,
      textContainer: tc,
      textStorage: ts,
      glyphRange: glyphRange,
      origin: .zero,
      capHeight: capHeight
    )

    XCTAssertGreaterThanOrEqual(pills.count, 2)
    // 后续行的药丸都不应吃进列表缩进区
    for pill in pills.dropFirst() {
      XCTAssertGreaterThanOrEqual(pill.minX, style.headIndent - 0.5)
    }
    // 确认每行药丸宽度与去掉末尾空白后的 boundingRect 一致
    var expectedCount = 0
    lm.enumerateLineFragments(forGlyphRange: glyphRange) { _, _, _, lineRange, _ in
      var seg = NSIntersectionRange(lineRange, glyphRange)
      while seg.length > 0 {
        let idx = lm.characterIndexForGlyph(at: NSMaxRange(seg) - 1)
        if let scalar = UnicodeScalar(ns.character(at: idx)), CharacterSet.whitespacesAndNewlines.contains(scalar) {
          seg.length -= 1
        } else {
          break
        }
      }
      if seg.length > 0 {
        let r = lm.boundingRect(forGlyphRange: seg, in: tc)
        XCTAssertEqual(pills[expectedCount].width, r.width + 5, accuracy: 0.01)
        expectedCount += 1
      }
    }
    XCTAssertEqual(pills.count, expectedCount)
  }
}
