import AppKit
import CoreGraphics
import CoreText
import NaturalLanguage
import Vision

/// 识别出的文字块（rect 使用图像像素坐标，原点在左上角，x 向右，y 向下）。
public struct ShotTextBlock: Equatable, Sendable {
  public let text: String
  public let rect: CGRect

  public init(text: String, rect: CGRect) {
    self.text = text
    self.rect = rect
  }
}

/// 带译文的文字块（rect 使用图像像素坐标，原点在左上角）。
/// 若 translated 为空或与 original 相同，渲染器原样保留像素，但仍作为相邻块的避让边界。
public struct ShotTranslatedBlock: Equatable, Sendable {
  public let original: String
  public let translated: String
  public let rect: CGRect

  public init(original: String, translated: String, rect: CGRect) {
    self.original = original
    self.translated = translated
    self.rect = rect
  }
}

/// 原地翻译的坐标换算、按列拆分与过滤规则。
public enum ShotInPlace {
  /// 将 Vision 归一化坐标（原点左下角）换算为图像像素坐标（原点左上角）。
  public static func visionRectToPixel(_ box: CGRect, imageSize: CGSize) -> CGRect {
    guard imageSize.width > 0, imageSize.height > 0 else { return .zero }
    let raw = CGRect(
      x: box.minX * imageSize.width,
      y: (1 - box.maxY) * imageSize.height,
      width: box.width * imageSize.width,
      height: box.height * imageSize.height
    )
    let clamped = raw.intersection(CGRect(origin: .zero, size: imageSize))
    return clamped.isNull ? .zero : clamped
  }

  /// 轻量像素缓存，用于结合视觉墨迹投影精准拆列和贴合字形左右边界。
  struct InkMap {
    let width: Int
    let height: Int
    let bytes: [UInt8]

    init?(image: CGImage) {
      let w = image.width
      let h = image.height
      guard w > 0, h > 0 else { return nil }
      var data = [UInt8](repeating: 0, count: w * h * 4)
      guard let space = CGColorSpace(name: CGColorSpace.sRGB),
            let ctx = CGContext(
              data: &data, width: w, height: h,
              bitsPerComponent: 8, bytesPerRow: w * 4, space: space,
              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return nil }
      ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
      self.width = w
      self.height = h
      self.bytes = data
    }

    /// 计算水平矩形带内每一列是否有文字墨迹（相对于上下边缘局部背景）。
    func horizontalInkProfile(in rect: CGRect) -> (x0: Int, hasInk: [Bool])? {
      let x0 = max(0, Int(floor(rect.minX)))
      let x1 = min(width - 1, Int(ceil(rect.maxX)))
      let y0 = max(0, Int(floor(rect.minY)))
      let y1 = min(height - 1, Int(ceil(rect.maxY)))
      guard x1 > x0, y1 > y0 else { return nil }

      // 采样上下外沿作为该行的参考背景色
      let topY = max(0, y0 - 2)
      let botY = min(height - 1, y1 + 2)
      var bgR: [Int] = []
      var bgG: [Int] = []
      var bgB: [Int] = []
      let step = max(1, (x1 - x0) / 48)
      var sx = x0
      while sx <= x1 {
        for py in [topY, botY] {
          let i = (py * width + sx) * 4
          bgR.append(Int(bytes[i]))
          bgG.append(Int(bytes[i + 1]))
          bgB.append(Int(bytes[i + 2]))
        }
        sx += step
      }
      bgR.sort(); bgG.sort(); bgB.sort()
      let mid = bgR.count / 2
      let br = bgR[mid], bg = bgG[mid], bb = bgB[mid]

      let colCount = x1 - x0 + 1
      var hasInk = [Bool](repeating: false, count: colCount)
      // 去掉上下最外各 1px，避免扫到邻近行边缘
      let innerY0 = min(y1, y0 + 1)
      let innerY1 = max(innerY0, y1 - 1)
      for col in 0..<colCount {
        let px = x0 + col
        var maxDistSq = 0
        for py in innerY0...innerY1 {
          let i = (py * width + px) * 4
          let dr = Int(bytes[i]) - br
          let dg = Int(bytes[i + 1]) - bg
          let db = Int(bytes[i + 2]) - bb
          let distSq = dr * dr + dg * dg + db * db
          if distSq > maxDistSq { maxDistSq = distSq }
        }
        // 色差 > 28（28^2 = 784）视为前景墨迹
        if maxDistSq > 784 {
          hasInk[col] = true
        }
      }
      return (x0, hasInk)
    }

    /// 找出矩形内属于真实列间距的纯空白分割中心 x 坐标列表。
    /// 同时要求空白宽度 >= minGap 且显著大于该行普通单词间距，避免误拆正常句子。
    func columnGapCenters(in rect: CGRect, minGap: Int) -> [CGFloat] {
      guard let profile = horizontalInkProfile(in: rect) else { return [] }
      let flags = profile.hasInk
      let n = flags.count
      guard n > minGap else { return [] }

      // 找到有墨迹的起止范围，不把首尾空白当列间隙
      guard let firstInk = flags.firstIndex(of: true),
            let lastInk = flags.lastIndex(of: true),
            lastInk > firstInk else { return [] }

      var gaps: [(start: Int, length: Int)] = []
      var gapStart: Int?
      for i in firstInk...lastInk {
        if !flags[i] {
          if gapStart == nil { gapStart = i }
        } else if let s = gapStart {
          let len = i - s
          // 忽略字符内部笔画微缝（<= 4px），只统计词间及以上空白
          if len >= 5 {
            gaps.append((s, len))
          }
          gapStart = nil
        }
      }
      guard !gaps.isEmpty else { return [] }

      // 取较小的下半区词间距中位数作为「正常空格」基准
      let lengths = gaps.map(\.length).sorted()
      let normalWordGap = lengths[min(lengths.count - 1, lengths.count / 3)]
      let adaptiveThreshold = max(minGap, Int(ceil(Double(normalWordGap) * 1.85)))

      return gaps.compactMap { g in
        guard g.length >= adaptiveThreshold else { return nil }
        return CGFloat(profile.x0) + CGFloat(g.start) + CGFloat(g.length) * 0.5
      }
    }

    /// 将矩形的左右边界收紧到真实墨迹范围（保留原上下边界）。
    func tightenHorizontalBounds(_ rect: CGRect) -> CGRect {
      guard let profile = horizontalInkProfile(in: rect) else { return rect }
      guard let firstInk = profile.hasInk.firstIndex(of: true),
            let lastInk = profile.hasInk.lastIndex(of: true),
            lastInk >= firstInk else { return rect }
      let left = CGFloat(profile.x0 + firstInk)
      let right = CGFloat(profile.x0 + lastInk + 1)
      return CGRect(x: left, y: rect.minY, width: max(1, right - left), height: rect.height)
    }
  }

  /// 从单条 Vision 候选文本中提取块；若同一行内有明显列间距，则按列拆开。
  static func extractBlocks(
    from candidate: VNRecognizedText,
    observationBox: CGRect,
    imageSize: CGSize,
    inkMap: InkMap? = nil
  ) -> [ShotTextBlock] {
    let string = candidate.string
    let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return [] }

    let fallbackRect = visionRectToPixel(observationBox, imageSize: imageSize)
    guard !fallbackRect.isEmpty else { return [] }

    let tokenRanges = splitTokenRanges(in: string)
    guard tokenRanges.count > 1 else {
      let tightened = inkMap?.tightenHorizontalBounds(fallbackRect) ?? fallbackRect
      return [ShotTextBlock(text: trimmed, rect: tightened)]
    }

    var tokens: [(text: String, rect: CGRect)] = []
    tokens.reserveCapacity(tokenRanges.count)
    for range in tokenRanges {
      let word = String(string[range])
      guard let box = try? candidate.boundingBox(for: range)?.boundingBox else {
        let tightened = inkMap?.tightenHorizontalBounds(fallbackRect) ?? fallbackRect
        return [ShotTextBlock(text: trimmed, rect: tightened)]
      }
      let rect = visionRectToPixel(box, imageSize: imageSize)
      guard !rect.isEmpty else { continue }
      tokens.append((word, rect))
    }

    guard !tokens.isEmpty else {
      let tightened = inkMap?.tightenHorizontalBounds(fallbackRect) ?? fallbackRect
      return [ShotTextBlock(text: trimmed, rect: tightened)]
    }

    // Vision 中英混合模式下 boundingBox(for:) 常按字符数等距切分、吞掉大列间距；
    // 结合真实像素墨迹投影找出视觉列断点，再按列拆分并贴紧字形左右边界。
    let minVisualGap = max(22, Int((fallbackRect.height * 0.88).rounded()))
    let visualSplits = inkMap?.columnGapCenters(in: fallbackRect, minGap: minVisualGap) ?? []
    let blocks = splitLineTokens(tokens, visualSplitXs: visualSplits)
    guard let inkMap else { return blocks }
    return blocks.map { block in
      ShotTextBlock(text: block.text, rect: inkMap.tightenHorizontalBounds(block.rect))
    }
  }

  /// 按水平空隙或视觉列断点把同一行的词片段拆成多个列块（纯函数，便于单测）。
  public static func splitLineTokens(
    _ tokens: [(text: String, rect: CGRect)],
    visualSplitXs: [CGFloat] = []
  ) -> [ShotTextBlock] {
    guard !tokens.isEmpty else { return [] }
    let sorted = tokens.sorted { $0.rect.minX < $1.rect.minX }
    var groups: [[(text: String, rect: CGRect)]] = [[sorted[0]]]

    for i in 1..<sorted.count {
      let prev = sorted[i - 1]
      let next = sorted[i]
      let currentGroup = groups[groups.count - 1]
      let rowHeight = max(prev.rect.height, next.rect.height, 1)
      let gap = next.rect.minX - prev.rect.maxX

      let prevChars = max(1, prev.text.count)
      let nextChars = max(1, next.text.count)
      let avgCharWidth = (prev.rect.width / CGFloat(prevChars) + next.rect.width / CGFloat(nextChars)) * 0.5

      // 1. 像素投影检测到的真实大空白列断点落在 prev.midX 与 next.midX 之间
      let crossedVisualGap = visualSplitXs.contains { splitX in
        splitX > prev.rect.midX && splitX < next.rect.midX
      }

      // 2. token 框本身有明显列间距
      let columnThreshold = max(rowHeight * 0.95, avgCharWidth * 1.85)

      // 3. 行首独立图标/序号/方向键前缀（如 "1."、"•"、"↑/↓"、"T/↓"）与后续正文拆开，原样保留前缀像素
      let currentText = currentGroup.map(\.text).joined(separator: " ")
      let isLeadingNonTranslatable = groups.count == 1
        && currentGroup.count <= 2
        && isNonTranslatableMarker(currentText)
        && !isNonTranslatableMarker(next.text)

      let shouldSplit = crossedVisualGap || gap >= columnThreshold || isLeadingNonTranslatable
      if shouldSplit {
        groups.append([next])
      } else {
        groups[groups.count - 1].append(next)
      }
    }

    return groups.compactMap { group -> ShotTextBlock? in
      let text = joinTokens(group.map(\.text)).trimmingCharacters(in: .whitespacesAndNewlines)
      guard !text.isEmpty else { return nil }
      let unionRect = group.reduce(group[0].rect) { $0.union($1.rect) }
      return ShotTextBlock(text: text, rect: unionRect)
    }
  }

  /// 将文本块按阅读顺序（从上到下、同行从左到右）排序。
  public static func sortBlocks(_ blocks: [ShotTextBlock]) -> [ShotTextBlock] {
    blocks.sorted { a, b in
      let sameLineTolerance = min(a.rect.height, b.rect.height) * 0.5
      if abs(a.rect.midY - b.rect.midY) <= sameLineTolerance {
        return a.rect.minX < b.rect.minX
      }
      return a.rect.midY < b.rect.midY
    }
  }

  /// 判断一个文本块是否需要翻译：
  /// - 空文本或没有字母（纯数字、符号、序号）→ false
  /// - 已经是目标语言 → false
  public static func needsTranslation(_ text: String, target: Locale.Language) -> Bool {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return false }
    guard containsLetter(trimmed) else { return false }
    if isIconOrArrowMarker(trimmed) { return false }

    let targetCode = target.languageCode?.identifier ?? ""
    if targetCode == "zh" {
      // 目标是中文：如果块里没有任何非汉字字母（全是汉字/数字/符号），已经是目标语言
      return containsNonCJKLetter(trimmed)
    }
    if targetCode == "en" {
      // 目标是英文：如果块里没有任何非拉丁字母（全是拉丁字母/数字/符号），已经是目标语言
      return containsNonLatinLetter(trimmed)
    }
    if let dominant = NLLanguageRecognizer.dominantLanguage(for: trimmed) {
      let sourceCode = Locale.Language(identifier: dominant.rawValue).languageCode?.identifier
      if sourceCode == targetCode { return false }
    }
    return true
  }

  /// 判断译文是否与原文等价（相同则跳过重绘，原样保留像素）。
  public static func isUnchanged(original: String, translated: String) -> Bool {
    let a = original.trimmingCharacters(in: .whitespacesAndNewlines)
    let b = translated.trimmingCharacters(in: .whitespacesAndNewlines)
    return b.isEmpty || a == b
  }

  /// 根据全部块决定整图翻译语言对（复用 ShotOCR.languages）。
  public static func languages(for blocks: [ShotTextBlock]) -> (source: Locale.Language, target: Locale.Language) {
    let joined = blocks.map(\.text).joined(separator: "\n")
    return ShotOCR.languages(joined)
  }

  private static func splitTokenRanges(in string: String) -> [Range<String.Index>] {
    var result: [Range<String.Index>] = []
    var start: String.Index?
    var index = string.startIndex
    let separators: Set<Character> = ["·", "•", "・"]
    while index < string.endIndex {
      let ch = string[index]
      if ch.isWhitespace {
        if let s = start {
          result.append(s..<index)
          start = nil
        }
      } else if separators.contains(ch) {
        if let s = start {
          result.append(s..<index)
          start = nil
        }
        let next = string.index(after: index)
        result.append(index..<next)
      } else if start == nil {
        start = index
      }
      index = string.index(after: index)
    }
    if let s = start {
      result.append(s..<string.endIndex)
    }
    return result
  }

  /// 识别独立图标、列表符号或方向键组合（包括 OCR 把 ↑ 误识为 T/个 的 "T/↓" 等短组合）。
  static func isIconOrArrowMarker(_ text: String) -> Bool {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return false }
    if !containsLetter(trimmed) { return true }
    let arrows: Set<Character> = ["↑", "↓", "←", "→", "▲", "▼", "◀", "▶", "▸"]
    if trimmed.count <= 4, trimmed.contains(where: { arrows.contains($0) }) {
      return true
    }
    return false
  }

  private static func isNonTranslatableMarker(_ text: String) -> Bool {
    !containsLetter(text) || isIconOrArrowMarker(text)
  }

  private static func joinTokens(_ words: [String]) -> String {
    guard !words.isEmpty else { return "" }
    return words.joined(separator: " ")
  }

  static func containsLetter(_ text: String) -> Bool {
    text.unicodeScalars.contains { CharacterSet.letters.contains($0) }
  }

  private static func isCJKScalar(_ scalar: UnicodeScalar) -> Bool {
    let v = scalar.value
    return (0x4E00...0x9FFF).contains(v)
      || (0x3400...0x4DBF).contains(v)
      || (0xF900...0xFAFF).contains(v)
      || (0x20000...0x2A6DF).contains(v)
  }

  private static func isLatinLetter(_ scalar: UnicodeScalar) -> Bool {
    let v = scalar.value
    if (0x0041...0x005A).contains(v) || (0x0061...0x007A).contains(v) { return true }
    if (0x00C0...0x024F).contains(v) && CharacterSet.letters.contains(scalar) { return true }
    return false
  }

  private static func containsNonCJKLetter(_ text: String) -> Bool {
    text.unicodeScalars.contains { CharacterSet.letters.contains($0) && !isCJKScalar($0) }
  }

  private static func containsNonLatinLetter(_ text: String) -> Bool {
    text.unicodeScalars.contains { CharacterSet.letters.contains($0) && !isLatinLetter($0) }
  }
}

/// 纯函数原地翻译渲染器：擦除原文背景，按原字色/字重/统一字号重绘译文。
public enum ShotInPlaceRenderer {
  /// 单块文字排版结果（公开结构便于单元测试验证放不下时的处理顺序）。
  public struct TextLayout: Equatable, Sendable {
    public let lines: [String]
    public let fontSize: CGFloat
    public let drawWidth: CGFloat
    public let truncated: Bool

    public init(lines: [String], fontSize: CGFloat, drawWidth: CGFloat, truncated: Bool) {
      self.lines = lines
      self.fontSize = fontSize
      self.drawWidth = drawWidth
      self.truncated = truncated
    }
  }

  /// RGBA 像素（0...255）。
  struct RGB: Equatable {
    var r: CGFloat
    var g: CGFloat
    var b: CGFloat

    static let black = RGB(r: 0, g: 0, b: 0)
    static let white = RGB(r: 255, g: 255, b: 255)

    func distance(to other: RGB) -> CGFloat {
      let dr = r - other.r
      let dg = g - other.g
      let db = b - other.b
      return sqrt(dr * dr + dg * dg + db * db)
    }

    func maxChannelDiff(to other: RGB) -> CGFloat {
      max(abs(r - other.r), max(abs(g - other.g), abs(b - other.b)))
    }

    var luminance: CGFloat { 0.299 * r + 0.587 * g + 0.114 * b }

    func lerp(to other: RGB, t: CGFloat) -> RGB {
      let u = min(1, max(0, t))
      return RGB(
        r: r + (other.r - r) * u,
        g: g + (other.g - g) * u,
        b: b + (other.b - b) * u
      )
    }

    var cgColor: CGColor {
      CGColor(
        colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
        components: [r / 255, g / 255, b / 255, 1]
      )!
    }
  }

  /// 读取图像像素的轻量封装（原点左上角，y 向下）。
  private struct PixelBuffer {
    let width: Int
    let height: Int
    let bytes: [UInt8]

    init?(image: CGImage) {
      let w = image.width
      let h = image.height
      guard w > 0, h > 0 else { return nil }
      var data = [UInt8](repeating: 0, count: w * h * 4)
      guard let space = CGColorSpace(name: CGColorSpace.sRGB),
            let ctx = CGContext(
              data: &data,
              width: w,
              height: h,
              bitsPerComponent: 8,
              bytesPerRow: w * 4,
              space: space,
              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return nil }
      ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
      self.width = w
      self.height = h
      self.bytes = data
    }

    func pixel(x: Int, y: Int) -> RGB {
      let cx = min(max(0, x), width - 1)
      let cy = min(max(0, y), height - 1)
      let i = (cy * width + cx) * 4
      let a = CGFloat(bytes[i + 3])
      if a > 0 && a < 255 {
        let scale = 255 / a
        return RGB(
          r: min(255, CGFloat(bytes[i]) * scale),
          g: min(255, CGFloat(bytes[i + 1]) * scale),
          b: min(255, CGFloat(bytes[i + 2]) * scale)
        )
      }
      return RGB(r: CGFloat(bytes[i]), g: CGFloat(bytes[i + 1]), b: CGFloat(bytes[i + 2]))
    }
  }

  /// 将译文按原位置、原字色、原字重渲染回选区图像（输入输出均使用像素坐标）。
  public static func render(image: CGImage, blocks: [ShotTranslatedBlock]) -> CGImage {
    let width = image.width
    let height = image.height
    guard width > 0, height > 0, !blocks.isEmpty else { return image }

    // 过滤出实际需要擦除重绘的块索引，所有块都保留用于右侧碰撞检测
    let drawableIndices = blocks.indices.filter { idx in
      let b = blocks[idx]
      return !b.rect.isEmpty && !ShotInPlace.isUnchanged(original: b.original, translated: b.translated)
    }
    guard !drawableIndices.isEmpty else { return image }
    guard let pixels = PixelBuffer(image: image) else { return image }

    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    guard let context = CGContext(
      data: nil,
      width: width,
      height: height,
      bitsPerComponent: 8,
      bytesPerRow: 0,
      space: space,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { return image }

    let fullRect = CGRect(x: 0, y: 0, width: width, height: height)
    context.draw(image, in: fullRect)

    // 计算统一字号（按同列、行高相近归组）
    let unifiedFontSizes = computeUnifiedFontSizes(blocks: blocks, drawableIndices: drawableIndices)

    // 先采样所有待绘块的背景、前景色与字重（基于原图采样，不受其他块擦除影响）
    struct PreparedBlock {
      let index: Int
      let block: ShotTranslatedBlock
      let eraseRect: CGRect
      let background: BackgroundSample
      let foreground: RGB
      let isBold: Bool
      let fontSize: CGFloat
    }

    var prepared: [PreparedBlock] = []
    prepared.reserveCapacity(drawableIndices.count)
    for idx in drawableIndices {
      let block = blocks[idx]
      let eraseRect = computeEraseRect(for: idx, blocks: blocks, imageWidth: width, imageHeight: height)
      let bg = sampleBackground(in: pixels, eraseRect: eraseRect)
      let fgAndWeight = sampleForegroundAndWeight(in: pixels, textRect: block.rect, background: bg)
      let fontSize = unifiedFontSizes[idx] ?? estimateFontSize(for: block.original, rectHeight: block.rect.height)
      prepared.append(PreparedBlock(
        index: idx,
        block: block,
        eraseRect: eraseRect,
        background: bg,
        foreground: fgAndWeight.color,
        isBold: fgAndWeight.isBold,
        fontSize: fontSize
      ))
    }

    // 第一遍：统一擦除原文背景（避免后擦除的块盖住前一块向右借位画出的文字）
    for item in prepared {
      fillBackground(item.background, eraseRect: item.eraseRect, pixels: pixels, in: context, imageHeight: height)
    }

    // 第二遍：按排版结果绘制译文
    for item in prepared {
      let maxRight = availableRightEdge(for: item.index, blocks: blocks, imageWidth: CGFloat(width))
      let maxWidth = max(item.block.rect.width, maxRight - item.block.rect.minX)
      let weight: NSFont.Weight = item.isBold ? .semibold : .regular
      let layout = layoutText(
        item.block.translated,
        baseFontSize: item.fontSize,
        weight: weight,
        blockWidth: item.block.rect.width,
        maxAvailableWidth: maxWidth
      )
      drawLayout(
        layout,
        original: item.block.original,
        in: item.block.rect,
        weight: weight,
        color: item.foreground.cgColor,
        context: context,
        imageHeight: CGFloat(height)
      )
    }

    return context.makeImage() ?? image
  }

  // MARK: - 字号推算、同列统一与垂直视觉中心

  private static let descenderCharacters: Set<Character> = [
    "g", "j", "p", "q", "y", "(", ")", "[", "]", "{", "}", ",", ";", "_", "/", "|", "Q",
    "（", "）", "【", "】", "「", "」", "《", "》", "，", "；", "、"
  ]
  private static let ascenderCharacters: Set<Character> = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZbdfhklt0123456789!?")

  private struct TextVerticalMetrics {
    let hasCJK: Bool
    let hasDescender: Bool
    let hasAscender: Bool
  }

  private static func verticalMetrics(for text: String) -> TextVerticalMetrics {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    let hasCJK = trimmed.unicodeScalars.contains { scalar in
      let v = scalar.value
      return (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v)
    }
    let hasDescender = trimmed.contains(where: { descenderCharacters.contains($0) })
    let hasAscender = trimmed.contains(where: { ascenderCharacters.contains($0) })
    return TextVerticalMetrics(hasCJK: hasCJK, hasDescender: hasDescender, hasAscender: hasAscender)
  }

  /// 根据原文字符形态补偿 Vision 紧贴框高度（不含下沉字母的纯英文行框高会比完整行高矮约 22%）。
  static func effectiveLineHeight(for text: String, rectHeight: CGFloat) -> CGFloat {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return rectHeight }
    let m = verticalMetrics(for: trimmed)
    if m.hasCJK { return rectHeight }
    if !m.hasDescender {
      return m.hasAscender ? rectHeight / 0.78 : rectHeight / 0.62
    }
    return rectHeight
  }

  /// 计算译文垂直居中的目标中心 y（图像像素坐标，左上原点）：
  /// - 原文含中文：直接用整框中心 `rect.midY`；
  /// - 原文不含中文且含下沉字母（g/j/p/q/y/括号等）：Vision 框底部多出约 18% 下沉段，改用大写字母高度段（顶部 82%）的中心 `rect.minY + rect.height * 0.41`；
  /// - 原文不含中文且无下沉字母：框本身即大写字母高度段，直接用 `rect.midY`。
  public static func visualCenterY(for original: String, rect: CGRect) -> CGFloat {
    let trimmed = original.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return rect.midY }
    let m = verticalMetrics(for: trimmed)
    if !m.hasCJK && m.hasDescender {
      return rect.minY + rect.height * 0.41
    }
    return rect.midY
  }

  static func estimateFontSize(for text: String, rectHeight: CGFloat) -> CGFloat {
    let normalized = effectiveLineHeight(for: text, rectHeight: rectHeight)
    return max(10, normalized * 0.85)
  }

  /// 同列且行高相近的块统一为同一字号；若同行两块行高相近也保持一致，避免忽大忽小。
  static func computeUnifiedFontSizes(
    blocks: [ShotTranslatedBlock],
    drawableIndices: [Int]
  ) -> [Int: CGFloat] {
    guard !drawableIndices.isEmpty else { return [:] }
    let effectiveHeights = drawableIndices.map { idx in
      effectiveLineHeight(for: blocks[idx].original, rectHeight: blocks[idx].rect.height)
    }
    // 使用并查集将「同列且行高相近」或「同行且行高相近」的块合并为同字号组
    let count = drawableIndices.count
    var parent = Array(0..<count)
    func find(_ x: Int) -> Int {
      var cur = x
      while parent[cur] != cur {
        parent[cur] = parent[parent[cur]]
        cur = parent[cur]
      }
      return cur
    }
    func unite(_ a: Int, _ b: Int) {
      let ra = find(a), rb = find(b)
      if ra != rb { parent[ra] = rb }
    }

    for i in 0..<count {
      let bi = blocks[drawableIndices[i]].rect
      let hi = effectiveHeights[i]
      for j in (i + 1)..<count {
        let bj = blocks[drawableIndices[j]].rect
        let hj = effectiveHeights[j]
        let minH = min(hi, hj)
        let maxH = max(hi, hj)
        guard minH > 0, maxH / minH <= 1.25 else { continue }
        let sameColumn = abs(bi.minX - bj.minX) <= maxH * 1.4
        let sameRow = abs(bi.midY - bj.midY) <= maxH * 0.6
        if sameColumn || sameRow {
          unite(i, j)
        }
      }
    }

    var groups: [Int: [Int]] = [:]
    for i in 0..<count {
      groups[find(i), default: []].append(i)
    }

    var result: [Int: CGFloat] = [:]
    for members in groups.values {
      let heights = members.map { effectiveHeights[$0] }.sorted()
      let medianHeight = heights[heights.count / 2]
      let unified = max(10, medianHeight * 0.85)
      for m in members {
        result[drawableIndices[m]] = unified
      }
    }
    return result
  }

  // MARK: - 放不下时的排版顺序

  /// 计算当前块向右最多可延伸到的 x 坐标（不压到右侧块和选区右边缘）。
  public static func availableRightEdge(
    for index: Int,
    blocks: [ShotTranslatedBlock],
    imageWidth: CGFloat
  ) -> CGFloat {
    let block = blocks[index].rect
    let edgeMargin: CGFloat = max(4, min(10, block.height * 0.25))
    var limit = max(block.maxX, imageWidth - edgeMargin)
    let gap = max(6, block.height * 0.4)

    for (otherIndex, other) in blocks.enumerated() where otherIndex != index {
      let r = other.rect
      guard !r.isEmpty else { continue }
      let verticalOverlap = min(block.maxY, r.maxY) - max(block.minY, r.minY)
      guard verticalOverlap > min(block.height, r.height) * 0.25 else { continue }
      if r.minX >= block.maxX - 2 {
        limit = min(limit, max(block.maxX, r.minX - gap))
      }
    }
    return limit
  }

  /// 按规格顺序排版：
  /// 1. 原字号先往右借空白（在 maxAvailableWidth 内单行放下）
  /// 2. 缩小字号（最多缩到 70%）单行放下
  /// 3. 70% 字号折成两行
  /// 4. 两行仍放不下时第二行末尾截断加省略号
  public static func layoutText(
    _ text: String,
    baseFontSize: CGFloat,
    weight: NSFont.Weight = .regular,
    blockWidth: CGFloat,
    maxAvailableWidth: CGFloat
  ) -> TextLayout {
    let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
    let allowedWidth = max(blockWidth, maxAvailableWidth, 1)
    guard !clean.isEmpty else {
      return TextLayout(lines: [""], fontSize: baseFontSize, drawWidth: allowedWidth, truncated: false)
    }

    // 1. 原字号（可往右借空白，上限 allowedWidth）
    let baseWidth = measureWidth(clean, fontSize: baseFontSize, weight: weight)
    if baseWidth <= allowedWidth + 0.5 {
      return TextLayout(
        lines: [clean],
        fontSize: baseFontSize,
        drawWidth: max(blockWidth, ceil(baseWidth)),
        truncated: false
      )
    }

    // 2. 缩小字号，最多缩到 70%
    let minFontSize = max(8, baseFontSize * 0.7)
    let ratio = allowedWidth / max(baseWidth, 1)
    if ratio >= 0.7 {
      var shrunkSize = max(minFontSize, baseFontSize * ratio)
      while shrunkSize > minFontSize, measureWidth(clean, fontSize: shrunkSize, weight: weight) > allowedWidth + 0.5 {
        shrunkSize = max(minFontSize, shrunkSize - 0.5)
      }
      let shrunkWidth = measureWidth(clean, fontSize: shrunkSize, weight: weight)
      if shrunkWidth <= allowedWidth + 0.5 {
        return TextLayout(
          lines: [clean],
          fontSize: shrunkSize,
          drawWidth: allowedWidth,
          truncated: false
        )
      }
    }

    // 3. 70% 字号折成两行
    let wrapped = wrapIntoTwoLines(clean, fontSize: minFontSize, weight: weight, maxWidth: allowedWidth)
    if !wrapped.truncated {
      return TextLayout(
        lines: wrapped.lines,
        fontSize: minFontSize,
        drawWidth: allowedWidth,
        truncated: false
      )
    }

    // 4. 截断加省略号
    return TextLayout(
      lines: wrapped.lines,
      fontSize: minFontSize,
      drawWidth: allowedWidth,
      truncated: true
    )
  }

  private static func systemFont(size: CGFloat, weight: NSFont.Weight) -> NSFont {
    NSFont.systemFont(ofSize: size, weight: weight)
  }

  private static func measureWidth(_ text: String, fontSize: CGFloat, weight: NSFont.Weight) -> CGFloat {
    let font = systemFont(size: fontSize, weight: weight)
    let attr = NSAttributedString(string: text, attributes: [.font: font])
    let line = CTLineCreateWithAttributedString(attr)
    return CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
  }

  private static func wrapIntoTwoLines(
    _ text: String,
    fontSize: CGFloat,
    weight: NSFont.Weight,
    maxWidth: CGFloat
  ) -> (lines: [String], truncated: Bool) {
    let font = systemFont(size: fontSize, weight: weight)
    let attr = NSAttributedString(string: text, attributes: [.font: font])
    let typesetter = CTTypesetterCreateWithAttributedString(attr)
    let totalUTF16 = (text as NSString).length

    let firstLen = CTTypesetterSuggestLineBreak(typesetter, 0, Double(maxWidth))
    let safeFirstLen = max(1, min(firstLen, totalUTF16))
    let ns = text as NSString
    let line1 = ns.substring(with: NSRange(location: 0, length: safeFirstLen))
      .trimmingCharacters(in: .whitespaces)
    if safeFirstLen >= totalUTF16 {
      return ([line1], false)
    }

    let remainingRange = NSRange(location: safeFirstLen, length: totalUTF16 - safeFirstLen)
    let rest = ns.substring(with: remainingRange).trimmingCharacters(in: .whitespaces)
    if rest.isEmpty {
      return ([line1], false)
    }

    if measureWidth(rest, fontSize: fontSize, weight: weight) <= maxWidth + 0.5 {
      return ([line1, rest], false)
    }

    // 第二行仍然放不下：从后往前截断并加省略号
    let truncatedLine2 = truncateWithEllipsis(rest, fontSize: fontSize, weight: weight, maxWidth: maxWidth)
    return ([line1, truncatedLine2], true)
  }

  private static func truncateWithEllipsis(
    _ text: String,
    fontSize: CGFloat,
    weight: NSFont.Weight,
    maxWidth: CGFloat
  ) -> String {
    let ellipsis = "…"
    let chars = Array(text)
    var low = 0
    var high = chars.count
    while low < high {
      let mid = (low + high + 1) / 2
      let candidate = String(chars.prefix(mid)).trimmingCharacters(in: .whitespaces) + ellipsis
      if measureWidth(candidate, fontSize: fontSize, weight: weight) <= maxWidth + 0.5 {
        low = mid
      } else {
        high = mid - 1
      }
    }
    guard low > 0 else { return ellipsis }
    return String(chars.prefix(low)).trimmingCharacters(in: .whitespaces) + ellipsis
  }

  // MARK: - 擦除区域、背景采样与填充

  private struct BackgroundSample {
    let isSolid: Bool
    let solidColor: RGB
    let topColor: RGB
    let bottomColor: RGB
  }

  /// 计算擦除矩形：比原文框略微外扩以盖干净抗锯齿边缘，但避开相邻块的文字区域。
  private static func computeEraseRect(
    for index: Int,
    blocks: [ShotTranslatedBlock],
    imageWidth: Int,
    imageHeight: Int
  ) -> CGRect {
    let r = blocks[index].rect
    let padX = max(2, min(4, r.height * 0.12))
    let padY = max(2, min(4, r.height * 0.12))

    var minX = max(0, floor(r.minX - padX))
    var maxX = min(CGFloat(imageWidth), ceil(r.maxX + padX))
    var minY = max(0, floor(r.minY - padY))
    var maxY = min(CGFloat(imageHeight), ceil(r.maxY + padY))

    for (otherIndex, other) in blocks.enumerated() where otherIndex != index {
      let o = other.rect
      guard !o.isEmpty else { continue }
      let vOverlap = min(maxY, o.maxY) - max(minY, o.minY)
      if vOverlap > 0 {
        if o.maxX <= r.minX + 1 {
          minX = max(minX, min(r.minX, ceil(o.maxX + 1)))
        } else if o.minX >= r.maxX - 1 {
          maxX = min(maxX, max(r.maxX, floor(o.minX - 1)))
        }
      }
      let hOverlap = min(maxX, o.maxX) - max(minX, o.minX)
      if hOverlap > 0 {
        if o.maxY <= r.minY + 1 {
          minY = max(minY, min(r.minY, ceil(o.maxY + 1)))
        } else if o.minY >= r.maxY - 1 {
          maxY = min(maxY, max(r.maxY, floor(o.minY - 1)))
        }
      }
    }

    return CGRect(x: minX, y: minY, width: max(1, maxX - minX), height: max(1, maxY - minY))
  }

  private static func sampleBackground(in pixels: PixelBuffer, eraseRect: CGRect) -> BackgroundSample {
    let x0 = max(0, Int(eraseRect.minX))
    let x1 = min(pixels.width - 1, Int(eraseRect.maxX))
    let y0 = max(0, Int(eraseRect.minY))
    let y1 = min(pixels.height - 1, Int(eraseRect.maxY))

    let topY = max(0, y0 - 2)
    let bottomY = min(pixels.height - 1, y1 + 2)
    let leftX = max(0, x0 - 2)
    let rightX = min(pixels.width - 1, x1 + 2)

    var topSamples: [RGB] = []
    var bottomSamples: [RGB] = []
    var leftSamples: [RGB] = []
    var rightSamples: [RGB] = []

    let xStep = max(1, (x1 - x0) / 60)
    var x = x0
    while x <= x1 {
      topSamples.append(pixels.pixel(x: x, y: topY))
      if topY > 0 { topSamples.append(pixels.pixel(x: x, y: topY - 1)) }
      bottomSamples.append(pixels.pixel(x: x, y: bottomY))
      if bottomY + 1 < pixels.height { bottomSamples.append(pixels.pixel(x: x, y: bottomY + 1)) }
      x += xStep
    }

    let yStep = max(1, (y1 - y0) / 24)
    var y = y0
    while y <= y1 {
      leftSamples.append(pixels.pixel(x: leftX, y: y))
      rightSamples.append(pixels.pixel(x: rightX, y: y))
      y += yStep
    }

    let allSamples = topSamples + bottomSamples + leftSamples + rightSamples
    let solid = medianColor(allSamples)
    let topColor = medianColor(topSamples.isEmpty ? allSamples : topSamples)
    let bottomColor = medianColor(bottomSamples.isEmpty ? allSamples : bottomSamples)
    let leftColor = medianColor(leftSamples.isEmpty ? allSamples : leftSamples)
    let rightColor = medianColor(rightSamples.isEmpty ? allSamples : rightSamples)

    let edgeDiff = max(
      topColor.maxChannelDiff(to: bottomColor),
      leftColor.maxChannelDiff(to: rightColor),
      topColor.maxChannelDiff(to: solid),
      bottomColor.maxChannelDiff(to: solid)
    )
    let spread = interquartileSpread(allSamples, around: solid)
    let isSolid = edgeDiff <= 4 && spread <= 5

    return BackgroundSample(
      isSolid: isSolid,
      solidColor: solid,
      topColor: topColor,
      bottomColor: bottomColor
    )
  }

  private static func fillBackground(
    _ bg: BackgroundSample,
    eraseRect: CGRect,
    pixels: PixelBuffer,
    in context: CGContext,
    imageHeight: Int
  ) {
    let cgRect = CGRect(
      x: eraseRect.minX,
      y: CGFloat(imageHeight) - eraseRect.maxY,
      width: eraseRect.width,
      height: eraseRect.height
    )
    if bg.isSolid {
      context.setFillColor(bg.solidColor.cgColor)
      context.fill(cgRect)
      return
    }

    // 渐变或有纹理背景：逐列按上下边缘颜色线性插值，并过滤掉碰到邻近文字的离群像素
    let w = max(1, Int(ceil(eraseRect.width)))
    let h = max(1, Int(ceil(eraseRect.height)))
    let x0 = max(0, Int(floor(eraseRect.minX)))
    let y0 = max(0, Int(floor(eraseRect.minY)))
    let topY = max(0, y0 - 2)
    let bottomY = min(pixels.height - 1, y0 + h + 1)

    var colTop = [RGB](repeating: bg.topColor, count: w)
    var colBottom = [RGB](repeating: bg.bottomColor, count: w)

    for col in 0..<w {
      let px = min(pixels.width - 1, x0 + col)
      let tSample = medianWindow(in: pixels, centerX: px, y: topY, radius: 4)
      let bSample = medianWindow(in: pixels, centerX: px, y: bottomY, radius: 4)
      // 若外缘采样明显偏离整条边的主色（说明撞到了上下行的字），退回整条边的主色
      colTop[col] = tSample.distance(to: bg.topColor) <= 45 ? tSample : bg.topColor
      colBottom[col] = bSample.distance(to: bg.bottomColor) <= 45 ? bSample : bg.bottomColor
    }

    var patch = [UInt8](repeating: 255, count: w * h * 4)
    for row in 0..<h {
      let t = h > 1 ? CGFloat(row) / CGFloat(h - 1) : 0.5
      for col in 0..<w {
        let c = colTop[col].lerp(to: colBottom[col], t: t)
        let idx = (row * w + col) * 4
        patch[idx] = UInt8(min(255, max(0, Int(c.r.rounded()))))
        patch[idx + 1] = UInt8(min(255, max(0, Int(c.g.rounded()))))
        patch[idx + 2] = UInt8(min(255, max(0, Int(c.b.rounded()))))
        patch[idx + 3] = 255
      }
    }

    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    if let patchCtx = CGContext(
      data: &patch,
      width: w,
      height: h,
      bitsPerComponent: 8,
      bytesPerRow: w * 4,
      space: space,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ), let patchImage = patchCtx.makeImage() {
      context.draw(patchImage, in: cgRect)
    } else {
      context.setFillColor(bg.solidColor.cgColor)
      context.fill(cgRect)
    }
  }

  // MARK: - 前景色与字重采样

  private static func sampleForegroundAndWeight(
    in pixels: PixelBuffer,
    textRect: CGRect,
    background: BackgroundSample
  ) -> (color: RGB, isBold: Bool) {
    let x0 = max(0, Int(floor(textRect.minX)))
    let x1 = min(pixels.width - 1, Int(ceil(textRect.maxX)))
    let y0 = max(0, Int(floor(textRect.minY)))
    let y1 = min(pixels.height - 1, Int(ceil(textRect.maxY)))
    guard x1 >= x0, y1 >= y0 else {
      let fallback: RGB = background.solidColor.luminance < 128 ? .white : .black
      return (fallback, false)
    }

    let h = max(1, y1 - y0 + 1)
    let w = max(1, x1 - x0 + 1)

    // 计算每个像素与该行背景色的距离
    var diffs = [CGFloat](repeating: 0, count: w * h)
    var maxDiff: CGFloat = 0
    var candidates: [(diff: CGFloat, rgb: RGB)] = []
    candidates.reserveCapacity(w * h / 4)

    for row in 0..<h {
      let t = h > 1 ? CGFloat(row) / CGFloat(h - 1) : 0.5
      let rowBg = background.isSolid ? background.solidColor : background.topColor.lerp(to: background.bottomColor, t: t)
      let py = y0 + row
      for col in 0..<w {
        let rgb = pixels.pixel(x: x0 + col, y: py)
        let d = rgb.distance(to: rowBg)
        diffs[row * w + col] = d
        if d > maxDiff { maxDiff = d }
        if d > 18 {
          candidates.append((d, rgb))
        }
      }
    }

    guard maxDiff > 18, !candidates.isEmpty else {
      let fallback: RGB = background.solidColor.luminance < 128 ? .white : .black
      return (fallback, false)
    }

    // 取与背景差别最大的前 30% 核心笔画像素（避开抗锯齿半透明边缘），求中位主色
    candidates.sort { $0.diff > $1.diff }
    let coreCount = max(1, Int(ceil(Double(candidates.count) * 0.30)))
    let coreColors = candidates.prefix(coreCount).map(\.rgb)
    let fgColor = medianColor(coreColors)

    // 字重检测：统计强笔画像素的水平游程中位宽度占行高的比例
    let strokeThreshold = max(24, maxDiff * 0.52)
    var runs: [Int] = []
    for row in 0..<h {
      var run = 0
      for col in 0..<w {
        if diffs[row * w + col] >= strokeThreshold {
          run += 1
        } else if run > 0 {
          runs.append(run)
          run = 0
        }
      }
      if run > 0 { runs.append(run) }
    }

    let isBold: Bool
    if runs.count >= 6 {
      runs.sort()
      // 取较细的竖笔（第 35 百分位，避开横线长游程干扰）与行高之比
      let stemWidth = CGFloat(runs[Int(Double(runs.count) * 0.35)])
      let stemRatio = stemWidth / max(1, textRect.height)
      // 同时看较粗像素总体密度，双条件避免细小字误判
      let fgPixelCount = diffs.reduce(0) { $0 + ($1 >= strokeThreshold ? 1 : 0) }
      let density = CGFloat(fgPixelCount) / CGFloat(max(1, w * h))
      isBold = stemRatio >= 0.105 && density >= 0.14
    } else {
      isBold = false
    }

    return (fgColor, isBold)
  }

  // MARK: - CoreText 绘制

  private static func drawLayout(
    _ layout: TextLayout,
    original: String,
    in rect: CGRect,
    weight: NSFont.Weight,
    color: CGColor,
    context: CGContext,
    imageHeight: CGFloat
  ) {
    guard !layout.lines.isEmpty else { return }
    let font = systemFont(size: layout.fontSize, weight: weight)
    let attrs: [NSAttributedString.Key: Any] = [
      .font: font,
      .foregroundColor: color,
    ]
    let ctLines = layout.lines.map { CTLineCreateWithAttributedString(NSAttributedString(string: $0, attributes: attrs)) }

    context.saveGState()
    context.setShouldAntialias(true)
    context.setShouldSmoothFonts(true)
    context.textMatrix = .identity

    // 原文视觉中心在 CoreGraphics 左下原点坐标系下的 y（含下沉字母的英文行按大写字母高度段居中）
    let targetCenterY = visualCenterY(for: original, rect: rect)
    let cgCenterY = imageHeight - targetCenterY
    let ascent = CTFontGetAscent(font as CTFont)
    let descent = CTFontGetDescent(font as CTFont)
    let lineHeight = ascent + descent

    if ctLines.count == 1 {
      // 按实际字形墨迹盒中心对齐到 targetCenterY，左边缘与原文对齐
      let glyphBounds = CTLineGetBoundsWithOptions(ctLines[0], .useGlyphPathBounds)
      let visualMidOffset = glyphBounds.isEmpty ? (ascent - descent) * 0.5 : glyphBounds.midY
      let baselineY = cgCenterY - visualMidOffset
      context.textPosition = CGPoint(x: rect.minX, y: baselineY)
      CTLineDraw(ctLines[0], context)
    } else {
      let leading = max(1, layout.fontSize * 0.12)
      let totalHeight = lineHeight * CGFloat(ctLines.count) + leading * CGFloat(ctLines.count - 1)
      var topY = cgCenterY + totalHeight * 0.5
      for line in ctLines {
        let baselineY = topY - ascent
        context.textPosition = CGPoint(x: rect.minX, y: baselineY)
        CTLineDraw(line, context)
        topY -= (lineHeight + leading)
      }
    }

    context.restoreGState()
  }

  // MARK: - 颜色统计辅助

  private static func medianColor(_ samples: [RGB]) -> RGB {
    guard !samples.isEmpty else { return .black }
    let rs = samples.map(\.r).sorted()
    let gs = samples.map(\.g).sorted()
    let bs = samples.map(\.b).sorted()
    let mid = samples.count / 2
    return RGB(r: rs[mid], g: gs[mid], b: bs[mid])
  }

  private static func interquartileSpread(_ samples: [RGB], around center: RGB) -> CGFloat {
    guard samples.count >= 4 else { return 0 }
    let distances = samples.map { $0.distance(to: center) }.sorted()
    return distances[Int(Double(distances.count) * 0.75)]
  }

  private static func medianWindow(in pixels: PixelBuffer, centerX: Int, y: Int, radius: Int) -> RGB {
    var samples: [RGB] = []
    samples.reserveCapacity(radius * 2 + 1)
    for dx in -radius...radius {
      samples.append(pixels.pixel(x: centerX + dx, y: y))
    }
    return medianColor(samples)
  }
}
