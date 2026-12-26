import AppKit
import XCTest
@testable import HaiyinApp

final class DSControlsTests: XCTestCase {
  func testButtonMetricsMatchMinimalSpecification() {
    let regular = DSControlMetrics.button(.regular)
    XCTAssertEqual(regular.height, 32)
    XCTAssertEqual(regular.fontSize, 12.5)
    XCTAssertEqual(regular.cornerRadius, 8)
    XCTAssertEqual(regular.horizontalPadding, 14)
    XCTAssertEqual(regular.iconOnlySize, 32)

    let compact = DSControlMetrics.button(.compact)
    XCTAssertEqual(compact.height, 28)
    XCTAssertEqual(compact.fontSize, 12)
    XCTAssertEqual(compact.cornerRadius, 7)
    XCTAssertEqual(compact.horizontalPadding, 10)
    XCTAssertEqual(compact.iconOnlySize, 28)

    // 两档严格递增且不倒挂
    XCTAssertGreaterThan(regular.height, compact.height)
    XCTAssertGreaterThan(regular.fontSize, compact.fontSize)
    XCTAssertGreaterThan(regular.cornerRadius, compact.cornerRadius)
    XCTAssertGreaterThan(regular.horizontalPadding, compact.horizontalPadding)
  }

  func testSegmentedControlMetricsKeepThumbInsideTrack() {
    let seg = DSControlMetrics.segmented
    XCTAssertEqual(seg.containerHeight, 30)
    XCTAssertEqual(seg.containerCornerRadius, 8)
    XCTAssertEqual(seg.containerInset, 3)
    XCTAssertEqual(seg.segmentCornerRadius, 6)
    XCTAssertEqual(seg.fontSize, 12)
    XCTAssertEqual(seg.segmentHeight, 24)

    // 滑块圆角与高度严格嵌套在底槽内
    XCTAssertLessThan(seg.segmentCornerRadius, seg.containerCornerRadius)
    XCTAssertEqual(seg.segmentHeight + seg.containerInset * 2, seg.containerHeight)
  }

  func testButtonVariantsAndSizesCoverage() {
    XCTAssertEqual(DSButtonVariant.allCases, [.primary, .secondary, .ghost])
    XCTAssertEqual(DSButtonSize.allCases, [.regular, .compact])
  }

  /// 解析 NSColor 在指定外观（浅色 / 暗夜）下的 sRGB 分量与相对亮度
  private func resolveSRGB(_ color: NSColor, appearanceName: NSAppearance.Name) -> (r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat, luminance: CGFloat) {
    let appearance = NSAppearance(named: appearanceName)!
    var resolved: NSColor?
    appearance.performAsCurrentDrawingAppearance {
      resolved = color.usingColorSpace(.sRGB)
    }
    let c = resolved ?? color.usingColorSpace(.sRGB) ?? .black
    let lum = 0.2126 * c.redComponent + 0.7152 * c.greenComponent + 0.0722 * c.blueComponent
    return (c.redComponent, c.greenComponent, c.blueComponent, c.alphaComponent, lum)
  }

  func testPrimaryActionSemanticColorsMaintainHighContrastInBothThemes() {
    // 浅色主题：深炭黑底 + 纯白字，hover 略提亮
    let lightBg = resolveSRGB(DS.primaryActionBgNS, appearanceName: .aqua)
    let lightHoverBg = resolveSRGB(DS.primaryActionHoverBgNS, appearanceName: .aqua)
    let lightFg = resolveSRGB(DS.primaryActionFgNS, appearanceName: .aqua)

    XCTAssertLessThan(lightBg.luminance, 0.15, "浅色主按钮底色应为深炭黑")
    XCTAssertGreaterThan(lightFg.luminance, 0.95, "浅色主按钮前景字应为纯白")
    XCTAssertGreaterThan(lightFg.luminance - lightBg.luminance, 0.8, "浅色主按钮必须保持高对比度")
    XCTAssertGreaterThan(lightHoverBg.luminance, lightBg.luminance, "浅色主按钮 hover 应轻微提亮")

    // 暗夜主题：纯白底 + 深炭黑字，hover 轻微柔和压暗
    let darkBg = resolveSRGB(DS.primaryActionBgNS, appearanceName: .darkAqua)
    let darkHoverBg = resolveSRGB(DS.primaryActionHoverBgNS, appearanceName: .darkAqua)
    let darkFg = resolveSRGB(DS.primaryActionFgNS, appearanceName: .darkAqua)

    XCTAssertGreaterThan(darkBg.luminance, 0.9, "暗夜主按钮底色应为亮白")
    XCTAssertLessThan(darkFg.luminance, 0.15, "暗夜主按钮前景字应为深炭黑")
    XCTAssertGreaterThan(darkBg.luminance - darkFg.luminance, 0.8, "暗夜主按钮必须保持高对比度")
    XCTAssertLessThan(darkHoverBg.luminance, darkBg.luminance, "暗夜主按钮 hover 应轻微压暗以形成反馈")

    // 统一中性选中描边在浅色/暗夜均有清晰可见的不透明度
    let lightStroke = resolveSRGB(DS.selectedStrokeNS, appearanceName: .aqua)
    let darkStroke = resolveSRGB(DS.selectedStrokeNS, appearanceName: .darkAqua)
    XCTAssertGreaterThan(lightStroke.a, 0.25)
    XCTAssertLessThan(lightStroke.luminance, 0.1)
    XCTAssertGreaterThan(darkStroke.a, 0.25)
    XCTAssertGreaterThan(darkStroke.luminance, 0.9)
  }
}
