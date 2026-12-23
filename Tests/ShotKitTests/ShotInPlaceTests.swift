import AppKit
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import ShotKit

final class ShotInPlaceTests: XCTestCase {
  // MARK: - 坐标换算

  func testVisionRectToPixelConvertsBottomLeftOriginToTopLeft() {
    let imageSize = CGSize(width: 1000, height: 500)
    // Vision 原点在左下角：x=0.1, y=0.7（距底 350）, w=0.4, h=0.2（顶在 0.9，即距顶 50）
    let box = CGRect(x: 0.1, y: 0.7, width: 0.4, height: 0.2)
    let px = ShotInPlace.visionRectToPixel(box, imageSize: imageSize)
    XCTAssertEqual(px.origin.x, 100, accuracy: 0.001)
    XCTAssertEqual(px.origin.y, 50, accuracy: 0.001)
    XCTAssertEqual(px.width, 400, accuracy: 0.001)
    XCTAssertEqual(px.height, 100, accuracy: 0.001)

    // 贴近图像边界的框应被裁切在 [0, size] 内
    let edge = ShotInPlace.visionRectToPixel(CGRect(x: -0.05, y: 0.0, width: 0.2, height: 0.1), imageSize: imageSize)
    XCTAssertEqual(edge.origin.x, 0, accuracy: 0.001)
    XCTAssertEqual(edge.maxY, 500, accuracy: 0.001)
  }

  // MARK: - 按列拆分

  func testSplitLineTokensSplitsWideColumnGapsAndNumericPrefix() {
    let tokens: [(text: String, rect: CGRect)] = [
      ("1.", CGRect(x: 40, y: 100, width: 22, height: 24)),
      ("Default", CGRect(x: 84, y: 100, width: 90, height: 24)),
      ("(recommended)", CGRect(x: 184, y: 100, width: 170, height: 24)),
      ("Opus", CGRect(x: 440, y: 100, width: 52, height: 24)),
      ("5.5", CGRect(x: 502, y: 100, width: 38, height: 24)),
      ("·", CGRect(x: 550, y: 100, width: 10, height: 24)),
      ("For", CGRect(x: 570, y: 100, width: 38, height: 24)),
      ("complex", CGRect(x: 618, y: 100, width: 90, height: 24)),
      ("work", CGRect(x: 718, y: 100, width: 52, height: 24)),
    ]

    let blocks = ShotInPlace.splitLineTokens(tokens)
    XCTAssertEqual(blocks.count, 3)
    XCTAssertEqual(blocks[0].text, "1.")
    XCTAssertEqual(blocks[1].text, "Default (recommended)")
    XCTAssertEqual(blocks[2].text, "Opus 5.5 · For complex work")
    XCTAssertEqual(blocks[1].rect.minX, 84, accuracy: 0.001)
    XCTAssertEqual(blocks[2].rect.minX, 440, accuracy: 0.001)
  }

  func testSplitLineTokensKeepsNormalSentenceTogether() {
    let tokens: [(text: String, rect: CGRect)] = [
      ("Your", CGRect(x: 20, y: 40, width: 48, height: 22)),
      ("pick", CGRect(x: 78, y: 40, width: 46, height: 22)),
      ("is", CGRect(x: 134, y: 40, width: 22, height: 22)),
      ("default", CGRect(x: 166, y: 40, width: 82, height: 22)),
    ]
    let blocks = ShotInPlace.splitLineTokens(tokens)
    XCTAssertEqual(blocks.count, 1)
    XCTAssertEqual(blocks[0].text, "Your pick is default")
  }

  // MARK: - 过滤不用译的块

  func testNeedsTranslationFiltersSymbolsNumbersAndTargetLanguage() {
    let zh = Locale.Language(identifier: "zh-Hans")
    let en = Locale.Language(identifier: "en")

    // 无字母：纯数字、符号、序号均不译
    XCTAssertFalse(ShotInPlace.needsTranslation("", target: zh))
    XCTAssertFalse(ShotInPlace.needsTranslation("   ", target: zh))
    XCTAssertFalse(ShotInPlace.needsTranslation("1.", target: zh))
    XCTAssertFalse(ShotInPlace.needsTranslation("2026-12-23", target: zh))
    XCTAssertFalse(ShotInPlace.needsTranslation("↑/↓", target: zh))
    XCTAssertFalse(ShotInPlace.needsTranslation("T/↓", target: zh))
    XCTAssertFalse(ShotInPlace.needsTranslation("←/→", target: zh))
    XCTAssertFalse(ShotInPlace.needsTranslation("> ✓ •", target: zh))

    // 目标中文：纯中文不译，英文和混合文本需要译
    XCTAssertFalse(ShotInPlace.needsTranslation("选择模型", target: zh))
    XCTAssertFalse(ShotInPlace.needsTranslation("版本 2.0", target: zh))
    XCTAssertTrue(ShotInPlace.needsTranslation("Select model", target: zh))
    XCTAssertTrue(ShotInPlace.needsTranslation("Opus 5.5 · 适用", target: zh))

    // 目标英文：纯英文不译，含中文需要译
    XCTAssertFalse(ShotInPlace.needsTranslation("Opus 5.5", target: en))
    XCTAssertFalse(ShotInPlace.needsTranslation("Select model", target: en))
    XCTAssertTrue(ShotInPlace.needsTranslation("选择模型", target: en))
    XCTAssertTrue(ShotInPlace.needsTranslation("使用 /fast 开启快速模式", target: en))

    // 译文与原文一致：原样保留
    XCTAssertTrue(ShotInPlace.isUnchanged(original: "Opus 5.5", translated: "Opus 5.5"))
    XCTAssertTrue(ShotInPlace.isUnchanged(original: "Opus 5.5", translated: "  Opus 5.5  "))
    XCTAssertFalse(ShotInPlace.isUnchanged(original: "Select model", translated: "选择模型"))
  }

  // MARK: - 返回数组解析

  func testParseTranslatedArrayHandlesPlainAndCodeFence() throws {
    let plain = #"["选择模型","默认（推荐）"]"#
    XCTAssertEqual(try ShotTranslator.parseTranslatedArray(plain, expectedCount: 2), ["选择模型", "默认（推荐）"])

    let fenced = """
    ```json
    ["选择模型", "默认（推荐）"]
    ```
    """
    XCTAssertEqual(try ShotTranslator.parseTranslatedArray(fenced, expectedCount: 2), ["选择模型", "默认（推荐）"])

    let bareFence = """
    ```
    ["唯一一句"]
    ```
    """
    XCTAssertEqual(try ShotTranslator.parseTranslatedArray(bareFence, expectedCount: 1), ["唯一一句"])
  }

  func testParseTranslatedArrayRejectsWrongLengthAndInvalidJSON() {
    XCTAssertThrowsError(try ShotTranslator.parseTranslatedArray(#"["只有一条"]"#, expectedCount: 2)) { err in
      XCTAssertTrue(err is ShotTranslationError)
    }
    XCTAssertThrowsError(try ShotTranslator.parseTranslatedArray("不是 JSON", expectedCount: 1)) { err in
      XCTAssertTrue(err is ShotTranslationError)
    }
    XCTAssertThrowsError(try ShotTranslator.parseTranslatedArray(#"{"a":"b"}"#, expectedCount: 1)) { err in
      XCTAssertTrue(err is ShotTranslationError)
    }
  }

  // MARK: - 放不下时的处理顺序

  func testLayoutTextFollowsBorrowShrinkWrapTruncateOrder() {
    let baseSize: CGFloat = 20

    // 1. 先往右借空白：原字号就能在 maxAvailableWidth 内单行放下
    let borrowed = ShotInPlaceRenderer.layoutText(
      "适用于复杂工作和日常任务",
      baseFontSize: baseSize,
      blockWidth: 120,
      maxAvailableWidth: 320
    )
    XCTAssertEqual(borrowed.lines.count, 1)
    XCTAssertEqual(borrowed.fontSize, baseSize, accuracy: 0.01)
    XCTAssertFalse(borrowed.truncated)
    XCTAssertGreaterThan(borrowed.drawWidth, 120)

    // 2. 借不到足够空白时先缩小字号（不低于 70%），仍单行不截断
    let shrunk = ShotInPlaceRenderer.layoutText(
      "适用于复杂工作和日常任务",
      baseFontSize: baseSize,
      blockWidth: 185,
      maxAvailableWidth: 185
    )
    XCTAssertEqual(shrunk.lines.count, 1)
    XCTAssertLessThan(shrunk.fontSize, baseSize)
    XCTAssertGreaterThanOrEqual(shrunk.fontSize, baseSize * 0.7 - 0.01)
    XCTAssertFalse(shrunk.truncated)

    // 3. 缩到 70% 仍放不下则折成两行
    let wrapped = ShotInPlaceRenderer.layoutText(
      "适用于非常复杂的大型软件工程项目和日常协作任务",
      baseFontSize: baseSize,
      blockWidth: 170,
      maxAvailableWidth: 170
    )
    XCTAssertEqual(wrapped.lines.count, 2)
    XCTAssertEqual(wrapped.fontSize, baseSize * 0.7, accuracy: 0.01)
    XCTAssertFalse(wrapped.truncated)

    // 4. 折成两行仍然放不下，最后才截断加省略号
    let truncated = ShotInPlaceRenderer.layoutText(
      "这是一段特别特别特别长、即使缩到七成字号并折成两行也完全无法完整显示的超长测试文本内容",
      baseFontSize: baseSize,
      blockWidth: 110,
      maxAvailableWidth: 110
    )
    XCTAssertEqual(truncated.lines.count, 2)
    XCTAssertEqual(truncated.fontSize, baseSize * 0.7, accuracy: 0.01)
    XCTAssertTrue(truncated.truncated)
    XCTAssertTrue(truncated.lines[1].hasSuffix("…"))
  }

  func testAvailableRightEdgeRespectsRightNeighborAndImageEdge() {
    let blocks = [
      ShotTranslatedBlock(original: "Left", translated: "左列", rect: CGRect(x: 40, y: 100, width: 100, height: 24)),
      ShotTranslatedBlock(original: "Right", translated: "右列", rect: CGRect(x: 260, y: 100, width: 120, height: 24)),
      ShotTranslatedBlock(original: "Solo", translated: "独行", rect: CGRect(x: 40, y: 160, width: 100, height: 24)),
    ]
    let leftLimit = ShotInPlaceRenderer.availableRightEdge(for: 0, blocks: blocks, imageWidth: 500)
    XCTAssertLessThan(leftLimit, 260)
    XCTAssertGreaterThan(leftLimit, 240)

    let soloLimit = ShotInPlaceRenderer.availableRightEdge(for: 2, blocks: blocks, imageWidth: 500)
    XCTAssertGreaterThan(soloLimit, 480)
    XCTAssertLessThan(soloLimit, 500)
  }

  // MARK: - 垂直视觉中心对齐（含下沉字母英文行 vs 同行保留英文）

  func testVisualCenterYAlignsDescenderEnglishWithSameLineLatin() throws {
    // 含下沉字母的英文框底部多出约 18% 下沉段，大写高度段中心应上移到顶部 41% 处；
    // 无下沉字母的英文框与中文框保持整框中心。
    let descRect = CGRect(x: 500, y: 180, width: 400, height: 30)
    XCTAssertEqual(
      ShotInPlaceRenderer.visualCenterY(for: "For complex work and everyday tasks", rect: descRect),
      180 + 30 * 0.41,
      accuracy: 0.01
    )
    XCTAssertEqual(
      ShotInPlaceRenderer.visualCenterY(for: "Haiku 5.5", rect: CGRect(x: 140, y: 180, width: 120, height: 24)),
      180 + 24 * 0.5,
      accuracy: 0.01
    )
    XCTAssertEqual(
      ShotInPlaceRenderer.visualCenterY(for: "工作区偏好设置", rect: descRect),
      descRect.midY,
      accuracy: 0.01
    )

    // 真实渲染同一行：左侧保留无下沉字母的 "Haiku 5.5"，右侧含下沉字母英文译成中文，测量墨迹视觉中心差 <= 2px
    let width = 900
    let height = 100
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = try XCTUnwrap(CGContext(
      data: nil, width: width, height: height,
      bitsPerComponent: 8, bytesPerRow: 0, space: space,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    ctx.setFillColor(CGColor(colorSpace: space, components: [0.15, 0.15, 0.18, 1])!)
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

    let font = NSFont.monospacedSystemFont(ofSize: 26, weight: .regular)
    let ink = NSColor(srgbRed: 0.85, green: 0.85, blue: 0.90, alpha: 1)
    let baselineY: CGFloat = 38 // CG 坐标下两段同行基线一致
    func drawLine(_ s: String, x: CGFloat) -> CGRect {
      let attr = NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: ink])
      let line = CTLineCreateWithAttributedString(attr)
      let gb = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
      ctx.saveGState()
      ctx.textMatrix = .identity
      ctx.textPosition = CGPoint(x: x, y: baselineY)
      CTLineDraw(line, ctx)
      ctx.restoreGState()
      // 转左上原点像素框（模拟 Vision 紧贴字形框）
      let top = CGFloat(height) - (baselineY + gb.maxY)
      return CGRect(x: x + gb.minX, y: top, width: gb.width, height: gb.height)
    }

    let leftRect = drawLine("Haiku 5.5", x: 60)
    let rightRect = drawLine("For complex work and everyday tasks", x: 260)
    let srcImage = try XCTUnwrap(ctx.makeImage())

    let rendered = ShotInPlaceRenderer.render(image: srcImage, blocks: [
      ShotTranslatedBlock(original: "Haiku 5.5", translated: "Haiku 5.5", rect: leftRect),
      ShotTranslatedBlock(
        original: "For complex work and everyday tasks",
        translated: "适用于复杂工作和日常任务",
        rect: rightRect
      ),
    ])

    let leftCenter = try XCTUnwrap(Self.measureInkCenterY(in: rendered, xRange: 55..<210, yRange: 10..<90))
    let rightCenter = try XCTUnwrap(Self.measureInkCenterY(in: rendered, xRange: 255..<640, yRange: 10..<90))
    XCTAssertLessThanOrEqual(abs(leftCenter - rightCenter), 2.0,
                             "译文视觉中心(\(rightCenter))与同行保留英文(\(leftCenter))偏差超过 2 像素")
  }

  // MARK: - serve.json 缺失及出错退回系统翻译

  func testTranslateFallsBackToSystemWhenServeConfigMissing() async throws {
    actor Counter {
      var called = false
      func mark() { called = true }
    }
    let counter = Counter()
    let missingPath = NSTemporaryDirectory() + "haiyin-nonexistent-\(UUID().uuidString).json"
    let result = try await ShotTranslator.translate(
      texts: ["Select model", "More models"],
      source: Locale.Language(identifier: "en"),
      target: Locale.Language(identifier: "zh-Hans"),
      serveConfigPath: missingPath,
      transport: { _ in
        XCTFail("缺少 serve.json 时不应发起本机 HTTP 请求")
        throw CancellationError()
      },
      systemFallback: { texts, _, _ in
        await counter.mark()
        return texts.map { "译:\($0)" }
      }
    )
    let fallbackCalled = await counter.called
    XCTAssertTrue(fallbackCalled)
    XCTAssertEqual(result.translations, ["译:Select model", "译:More models"])
    XCTAssertEqual(result.sourceLabel, "系统翻译")
  }

  func testTranslateUsesServeAndFallsBackWithReasonOnError() async throws {
    let tempFile = NSTemporaryDirectory() + "haiyin-serve-test-\(UUID().uuidString).json"
    defer { try? FileManager.default.removeItem(atPath: tempFile) }
    // 新版无 key 的 serve.json 可正常读取，且请求不带 Authorization 头
    let configJSON = #"{"backend":"claude","enabled":true,"port":19837}"#
    try Data(configJSON.utf8).write(to: URL(fileURLWithPath: tempFile))

    // 兼容旧版带 key 的 serve.json
    let legacyFile = NSTemporaryDirectory() + "haiyin-serve-legacy-\(UUID().uuidString).json"
    defer { try? FileManager.default.removeItem(atPath: legacyFile) }
    try Data(#"{"backend":"agy","key":"hy-0123456789abcdef0123456789abcdef","port":19837}"#.utf8)
      .write(to: URL(fileURLWithPath: legacyFile))
    let legacyCfg = try XCTUnwrap(ShotServeConfig.load(from: legacyFile))
    XCTAssertEqual(legacyCfg.backend, "agy")
    XCTAssertEqual(legacyCfg.port, 19837)

    // 正常返回
    let okResult = try await ShotTranslator.translate(
      texts: ["Select model"],
      source: Locale.Language(identifier: "en"),
      target: Locale.Language(identifier: "zh-Hans"),
      serveConfigPath: tempFile,
      transport: { request in
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"), "免 Key 后截图翻译不应发送 Authorization 头")
        let body = #"{"choices":[{"message":{"content":"```json\n[\"选择模型\"]\n```"}}]}"#
        let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        return (Data(body.utf8), resp)
      },
      systemFallback: { _, _, _ in
        XCTFail("本机服务成功时不应退回系统翻译")
        return []
      }
    )
    XCTAssertEqual(okResult.translations, ["选择模型"])
    XCTAssertEqual(okResult.sourceLabel, "Claude")

    // 429 额度用完 → 退回系统翻译并带 error.message
    let quotaResult = try await ShotTranslator.translate(
      texts: ["Select model"],
      source: Locale.Language(identifier: "en"),
      target: Locale.Language(identifier: "zh-Hans"),
      serveConfigPath: tempFile,
      transport: { request in
        let body = #"{"error":{"message":"Claude 额度已用完","type":"rate_limit","code":"quota_exceeded"}}"#
        let resp = HTTPURLResponse(url: request.url!, statusCode: 429, httpVersion: nil, headerFields: nil)!
        return (Data(body.utf8), resp)
      },
      systemFallback: { _, _, _ in ["选择模型"] }
    )
    XCTAssertEqual(quotaResult.translations, ["选择模型"])
    XCTAssertEqual(quotaResult.sourceLabel, "系统翻译 · Claude 额度已用完")

    // 服务中途断连 → 退回系统翻译并明确提示中断
    let lostResult = try await ShotTranslator.translate(
      texts: ["Select model"],
      source: Locale.Language(identifier: "en"),
      target: Locale.Language(identifier: "zh-Hans"),
      serveConfigPath: tempFile,
      transport: { _ in
        throw URLError(.networkConnectionLost)
      },
      systemFallback: { _, _, _ in ["选择模型"] }
    )
    XCTAssertEqual(lostResult.translations, ["选择模型"])
    XCTAssertEqual(lostResult.sourceLabel, "系统翻译 · 本机翻译服务中断")
  }

  // MARK: - 效果图渲染测试（仅设 HAIYIN_T201_RENDER=1 时执行）

  func testRenderPreviewImagesWhenEnabled() throws {
    guard ProcessInfo.processInfo.environment["HAIYIN_T201_RENDER"] == "1" else {
      throw XCTSkip("未设置 HAIYIN_T201_RENDER=1，跳过效果图渲染")
    }

    let shotsDir = URL(fileURLWithPath: NSHomeDirectory() + "/.haiyin/projects/haiyin/shots/T201")
    try FileManager.default.createDirectory(at: shotsDir, withIntermediateDirectories: true)

    // 1. 暗色效果图：读取 原图.png，真实跑 Vision 识别，用写死对照表渲染
    let darkInputURL = shotsDir.appendingPathComponent("原图.png")
    let darkImage = try loadPNG(from: darkInputURL)
    let darkBlocks = try ShotOCR.readBlocks(darkImage)
    let darkPair = ShotInPlace.languages(for: darkBlocks)

    let darkTranslatedBlocks = darkBlocks.map { block -> ShotTranslatedBlock in
      guard ShotInPlace.needsTranslation(block.text, target: darkPair.target) else {
        return ShotTranslatedBlock(original: block.text, translated: block.text, rect: block.rect)
      }
      let translated = Self.translateDarkSample(block.text)
      return ShotTranslatedBlock(original: block.text, translated: translated, rect: block.rect)
    }

    let darkOutput = ShotInPlaceRenderer.render(image: darkImage, blocks: darkTranslatedBlocks)
    try savePNG(darkOutput, to: shotsDir.appendingPathComponent("原地翻译-暗色.png"))

    // 2. 浅色效果图：用代码画白底黑字、带一行彩色字和两列文字的图，真跑 Vision 再渲染
    let lightImage = try Self.makeLightSampleImage()
    let lightBlocks = try ShotOCR.readBlocks(lightImage)
    let lightPair = ShotInPlace.languages(for: lightBlocks)

    let lightTranslatedBlocks = lightBlocks.map { block -> ShotTranslatedBlock in
      guard ShotInPlace.needsTranslation(block.text, target: lightPair.target) else {
        return ShotTranslatedBlock(original: block.text, translated: block.text, rect: block.rect)
      }
      let translated = Self.translateLightSample(block.text)
      return ShotTranslatedBlock(original: block.text, translated: translated, rect: block.rect)
    }

    let lightOutput = ShotInPlaceRenderer.render(image: lightImage, blocks: lightTranslatedBlocks)
    try savePNG(lightOutput, to: shotsDir.appendingPathComponent("原地翻译-浅色.png"))
  }

  // MARK: - 效果图辅助

  private static func normalizeForLookup(_ text: String) -> String {
    text
      .replacingOccurrences(of: "（", with: "(")
      .replacingOccurrences(of: "）", with: ")")
      .replacingOccurrences(of: "•", with: "·")
      .replacingOccurrences(of: "・", with: "·")
      .replacingOccurrences(of: ",", with: ", ")
      .components(separatedBy: .whitespacesAndNewlines)
      .filter { !$0.isEmpty }
      .joined(separator: " ")
      .replacingOccurrences(of: " (", with: " (")
      .replacingOccurrences(of: " .", with: ".")
      .replacingOccurrences(of: " ,", with: ",")
  }

  private static func translateDarkSample(_ text: String) -> String {
    let table: [(String, String)] = [
      ("Select model", "选择模型"),
      ("Your pick is the default for new sessions. For other models, use --model.",
       "您的选择是新建会话的默认模型。如需其他模型，请使用 --model。"),
      ("Default (recommended)", "默认（推荐）"),
      ("Opus 5.5 · For complex work and everyday tasks", "Opus 5.5 · 适用于复杂工作和日常任务"),
      ("Opus 5.5", "Opus 5.5"),
      ("Opus 5.6", "Opus 5.6"),
      ("Sonnet 5.5", "Sonnet 5.5"),
      ("Sonnet 5.6", "Sonnet 5.6"),
      ("Fable 5.2", "Fable 5.2"),
      ("Haiku 5.5", "Haiku 5.5"),
      ("For complex work and everyday tasks", "适用于复杂工作和日常任务"),
      ("Most efficient for simpler tasks", "最适合简单任务"),
      ("For your toughest challenges", "应对最严峻的挑战"),
      ("Fastest for quick answers", "最快用于快速回答"),
      ("More models", "更多模型"),
      ("High effort ←/→ to adjust", "高思考力度 ←/→ 调整"),
      ("High effort", "高思考力度"),
      ("to adjust", "调整"),
      ("Use /fast to turn on fast mode (Opus 5.5).", "使用 /fast 开启快速模式（Opus 5.5）。"),
      ("to navigate · s to use this session only · enter to save · esc to cancel",
       "导航 · s 仅用于本次会话 · enter 保存 · esc 取消"),
      ("to navigate", "导航"),
      ("s to use this session only", "s 仅用于本次会话"),
      ("enter to save", "enter 保存"),
      ("esc to cancel", "esc 取消"),
    ]
    let normalized = normalizeForLookup(text)
    for (k, v) in table where normalized.caseInsensitiveCompare(k) == .orderedSame {
      return v
    }
    var result = normalized
    for (k, v) in table.sorted(by: { $0.0.count > $1.0.count }) {
      if let range = result.range(of: k, options: .caseInsensitive) {
        result.replaceSubrange(range, with: v)
      }
    }
    return result
  }

  private static func translateLightSample(_ text: String) -> String {
    let table: [(String, String)] = [
      ("Workspace Preferences", "工作区偏好设置"),
      ("All changes are saved locally on this Mac.", "所有更改都会保存在本机。"),
      ("Active sync enabled", "实时同步已启用"),
      ("Auto Save", "自动保存"),
      ("Save files automatically after editing", "编辑后自动保存文件"),
      ("Smart Format", "智能格式化"),
      ("Format code on save using project rules", "保存时按项目规则格式化代码"),
      ("Quick Search", "快速搜索"),
      ("Jump to any file or symbol instantly", "立即跳转到任意文件或符号"),
      ("Tip: Press Cmd+K to open the command palette.", "提示：按 Cmd+K 打开命令面板。"),
    ]
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    for (k, v) in table where trimmed.caseInsensitiveCompare(k) == .orderedSame {
      return v
    }
    var result = trimmed
    for (k, v) in table.sorted(by: { $0.0.count > $1.0.count }) {
      if let range = result.range(of: k, options: .caseInsensitive) {
        result.replaceSubrange(range, with: v)
      }
    }
    return result
  }

  private static func makeLightSampleImage() throws -> CGImage {
    let width = 1120
    let height = 560
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    guard let ctx = CGContext(
      data: nil, width: width, height: height,
      bitsPerComponent: 8, bytesPerRow: 0, space: space,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
      throw NSError(domain: "ShotInPlaceTests", code: 1)
    }

    // 柔和白底
    ctx.setFillColor(CGColor(colorSpace: space, components: [0.985, 0.988, 0.992, 1])!)
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

    // 淡灰分割线
    ctx.setFillColor(CGColor(colorSpace: space, components: [0.89, 0.90, 0.92, 1])!)
    ctx.fill(CGRect(x: 56, y: CGFloat(height) - 188, width: CGFloat(width - 112), height: 2))

    func draw(_ text: String, x: CGFloat, topY: CGFloat, size: CGFloat, weight: NSFont.Weight, color: NSColor) {
      let font = NSFont.systemFont(ofSize: size, weight: weight)
      let attr = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
      let line = CTLineCreateWithAttributedString(attr)
      let ascent = CTFontGetAscent(font as CTFont)
      ctx.saveGState()
      ctx.setShouldAntialias(true)
      ctx.textMatrix = .identity
      ctx.textPosition = CGPoint(x: x, y: CGFloat(height) - topY - ascent)
      CTLineDraw(line, ctx)
      ctx.restoreGState()
    }

    let ink = NSColor(srgbRed: 0.11, green: 0.12, blue: 0.15, alpha: 1)
    let subInk = NSColor(srgbRed: 0.36, green: 0.39, blue: 0.44, alpha: 1)
    let blueAccent = NSColor(srgbRed: 0.08, green: 0.45, blue: 0.88, alpha: 1)
    let greenAccent = NSColor(srgbRed: 0.06, green: 0.62, blue: 0.34, alpha: 1)

    draw("Workspace Preferences", x: 56, topY: 44, size: 32, weight: .bold, color: ink)
    draw("All changes are saved locally on this Mac.", x: 56, topY: 96, size: 22, weight: .regular, color: subInk)
    draw("Active sync enabled", x: 56, topY: 140, size: 22, weight: .semibold, color: greenAccent)

    let rows: [(String, String, String, NSColor)] = [
      ("1.", "Auto Save", "Save files automatically after editing", ink),
      ("2.", "Smart Format", "Format code on save using project rules", blueAccent),
      ("3.", "Quick Search", "Jump to any file or symbol instantly", ink),
    ]
    for (i, row) in rows.enumerated() {
      let y = CGFloat(220 + i * 68)
      draw(row.0, x: 56, topY: y, size: 24, weight: .regular, color: subInk)
      draw(row.1, x: 112, topY: y, size: 24, weight: .semibold, color: row.3)
      draw(row.2, x: 420, topY: y, size: 24, weight: .regular, color: subInk)
    }

    draw("Tip: Press Cmd+K to open the command palette.", x: 56, topY: 468, size: 21, weight: .regular, color: subInk)

    guard let image = ctx.makeImage() else {
      throw NSError(domain: "ShotInPlaceTests", code: 2)
    }
    return image
  }

  private static func measureInkCenterY(in image: CGImage, xRange: Range<Int>, yRange: Range<Int>) -> CGFloat? {
    let w = image.width, h = image.height
    var data = [UInt8](repeating: 0, count: w * h * 4)
    guard let space = CGColorSpace(name: CGColorSpace.sRGB),
          let ctx = CGContext(
            data: &data, width: w, height: h,
            bitsPerComponent: 8, bytesPerRow: w * 4, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
          ) else { return nil }
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    let bgR = Int(data[0]), bgG = Int(data[1]), bgB = Int(data[2])
    var minY = h, maxY = -1
    for y in max(0, yRange.lowerBound)..<min(h, yRange.upperBound) {
      for x in max(0, xRange.lowerBound)..<min(w, xRange.upperBound) {
        let i = (y * w + x) * 4
        let dr = Int(data[i]) - bgR
        let dg = Int(data[i + 1]) - bgG
        let db = Int(data[i + 2]) - bgB
        if dr * dr + dg * dg + db * db > 900 {
          if y < minY { minY = y }
          if y > maxY { maxY = y }
        }
      }
    }
    guard maxY >= minY else { return nil }
    return (CGFloat(minY) + CGFloat(maxY)) * 0.5
  }

  private func loadPNG(from url: URL) throws -> CGImage {
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
      throw NSError(domain: "ShotInPlaceTests", code: 3, userInfo: [NSLocalizedDescriptionKey: "无法读取 \(url.path)"])
    }
    return image
  }

  private func savePNG(_ image: CGImage, to url: URL) throws {
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
      throw NSError(domain: "ShotInPlaceTests", code: 4, userInfo: [NSLocalizedDescriptionKey: "无法写入 \(url.path)"])
    }
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else {
      throw NSError(domain: "ShotInPlaceTests", code: 5, userInfo: [NSLocalizedDescriptionKey: "保存 PNG 失败"])
    }
  }
}
