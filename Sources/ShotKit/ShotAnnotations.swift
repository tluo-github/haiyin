import AppKit

/// 标注用选区左下角为原点。预览和导出共用同一组图层，选框和工具栏留在外面。
@MainActor
final class ShotAnnotations {
  let layer = CALayer()
  private var mosaic: CGImage?
  private var stroke: CAShapeLayer?
  private var start = CGPoint.zero
  private var trail = CGMutablePath()
  private var current: ShotTool?
  private var editor: NSTextField?
  private var textOrigin = CGPoint.zero
  var drawing: Bool { current != nil }
  var editing: Bool { editor != nil }
  var hasMarks: Bool { layer.sublayers?.isEmpty == false }

  init() { layer.masksToBounds = true }

  func reset() {
    editor?.removeFromSuperview()
    editor = nil
    layer.sublayers = nil
    mosaic = nil
    current = nil
    stroke = nil
    trail = CGMutablePath()
  }

  func undo() {
    layer.sublayers?.last?.removeFromSuperlayer()
    if !hasMarks { mosaic = nil }
  }

  /// 切换原图/译文底图时清掉马赛克取色缓存，不影响已画出的马赛克图层。
  func invalidateMosaicCache() {
    mosaic = nil
  }

  func begin(_ tool: ShotTool, at point: CGPoint, style: ShotToolbar, selection: ShotSelection,
             image: CGImage, cropped: CGImage? = nil, view: NSView) {
    layer.frame = selection.points
    layer.contentsScale = selection.scale
    start = CGPoint(x: point.x - layer.frame.minX, y: point.y - layer.frame.minY)
    current = tool
    let color = ShotToolbar.colors[style.color]
    if tool == .text {
      let field = NSTextField()
      field.font = .systemFont(ofSize: [14, 20, 28][style.width], weight: .medium)
      field.textColor = color
      field.isBezeled = false
      field.drawsBackground = false
      field.usesSingleLineMode = true
      editor = field
      view.superview?.addSubview(field)
      extend(to: point)
      return
    }
    let shape = CAShapeLayer()
    shape.contentsScale = selection.scale
    shape.fillColor = nil
    shape.strokeColor = color.cgColor
    shape.lineWidth = [2, 4, 7][style.width]
    shape.lineCap = .round
    shape.lineJoin = .round
    if tool == .mosaic {
      // 每个选区只缩一次，沿笔迹露出缩小后按最近邻放大的色块。
      if mosaic == nil, let crop = cropped ?? image.cropping(to: selection.crop) {
        let w = max(1, Int(layer.bounds.width / 10)), h = max(1, Int(layer.bounds.height / 10))
        let context = Self.bitmap(w, h)
        context?.interpolationQuality = .high
        context?.draw(crop, in: CGRect(x: 0, y: 0, width: w, height: h))
        mosaic = context?.makeImage()
      }
      let tile = CALayer()
      tile.frame = layer.bounds
      tile.contents = mosaic
      tile.magnificationFilter = .nearest
      shape.frame = tile.bounds
      shape.lineWidth = [18, 32, 52][style.width]
      tile.mask = shape
      layer.addSublayer(tile)
    } else {
      shape.frame = layer.bounds
      if tool == .arrow {
        shape.fillColor = color.cgColor
        shape.strokeColor = nil
      }
      layer.addSublayer(shape)
    }
    stroke = shape
    trail = CGMutablePath()
    trail.move(to: start)
  }

  func extend(to point: CGPoint) {
    let end = CGPoint(x: point.x - layer.frame.minX, y: point.y - layer.frame.minY)
    let dx = end.x - start.x, dy = end.y - start.y
    let rect = CGRect(origin: start, size: CGSize(width: dx, height: dy)).standardized
    guard let current else { return }
    switch current {
    case .text:
      guard let editor else { return }
      let h = ceil((editor.font?.pointSize ?? 20) * 1.4)
      let w = min(layer.bounds.width, rect.width < 8 ? max(100, layer.bounds.width - start.x) : rect.width)
      let x = max(0, min(rect.minX, layer.bounds.width - w))
      let y = max(0, min(rect.maxY - h, layer.bounds.height - h))
      textOrigin = CGPoint(x: x, y: y)
      editor.frame = CGRect(x: layer.frame.minX + x, y: layer.frame.minY + y, width: w, height: h)
    case .rectangle: stroke?.path = CGPath(rect: rect, transform: nil)
    case .ellipse: stroke?.path = CGPath(ellipseIn: rect, transform: nil)
    case .pen, .mosaic:
      trail.addLine(to: end)
      stroke?.path = trail
    case .arrow:
      guard let stroke else { return }
      let length = hypot(dx, dy)
      let head = min(length * 0.55, stroke.lineWidth * 4)
      let half = stroke.lineWidth / 2
      var transform = CGAffineTransform(translationX: start.x, y: start.y).rotated(by: atan2(dy, dx))
      let path = CGMutablePath()
      let neck = length - head
      path.addLines(between: [CGPoint(x: 0, y: -half), CGPoint(x: neck, y: -half),
                              CGPoint(x: neck, y: -head/2), CGPoint(x: length, y: 0),
                              CGPoint(x: neck, y: head/2), CGPoint(x: neck, y: half), CGPoint(x: 0, y: half)])
      path.closeSubpath()
      stroke.path = path.copy(using: &transform)
    }
  }

  func end(at point: CGPoint) {
    extend(to: point)
    if let editor {
      editor.window?.makeFirstResponder(editor)
    } else if hypot(point.x - layer.frame.minX - start.x, point.y - layer.frame.minY - start.y) < 1,
              trail.boundingBox.width < 1, trail.boundingBox.height < 1 {
      undo()
    }
    current = nil
    stroke = nil
  }

  func commitText() {
    guard let editor else { return }
    let string = editor.currentEditor()?.string ?? editor.stringValue
    self.editor = nil
    editor.removeFromSuperview()
    guard !string.isEmpty else { return }
    let text = CATextLayer()
    text.contentsScale = layer.contentsScale
    // 拖出的输入框过窄时，尽量向两边扩展，避免提交后丢掉后半句。
    let font = editor.font ?? NSFont.systemFont(ofSize: 20)
    let required = ceil((string as NSString).size(withAttributes: [.font: font]).width) + 4
    let width = min(layer.bounds.width, max(editor.frame.width, required))
    let x = min(textOrigin.x, layer.bounds.width - width)
    text.frame = CGRect(x: x, y: textOrigin.y, width: width, height: editor.frame.height)
    text.string = string
    text.font = font
    text.fontSize = font.pointSize
    text.foregroundColor = editor.textColor?.cgColor
    layer.addSublayer(text)
  }

  private static func bitmap(_ width: Int, _ height: Int) -> CGContext? {
    CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
              space: CGColorSpace(name: CGColorSpace.sRGB)!,
              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
  }

  func composite(_ crop: CGImage) -> CGImage? {
    guard hasMarks else { return crop }
    guard let context = Self.bitmap(crop.width, crop.height) else { return nil }
    context.draw(crop, in: CGRect(x: 0, y: 0, width: crop.width, height: crop.height))
    context.scaleBy(x: layer.contentsScale, y: layer.contentsScale)
    context.interpolationQuality = .none
    layer.render(in: context)
    return context.makeImage()
  }
}
