import AppKit
import QuartzCore

/// 冻结画面的全屏遮罩：无边框、盖在所有窗口（含菜单栏、全屏 App）之上。
/// 用不抢焦点的 NSPanel：不把别的 App 切到后台也能收回车 / Esc。
final class ShotOverlayPanel: NSPanel {
  let overlay = ShotOverlayView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { true }

  override func sendEvent(_ event: NSEvent) {
    if event.type == .leftMouseDown, event.clickCount == 2, firstResponder is NSTextView {
      overlay.mouseDown(with: event)
      return
    }
    if event.type == .keyDown, let editor = firstResponder as? NSTextView,
       !editor.hasMarkedText(), [36, 76, 53].contains(event.keyCode) {
      overlay.keyDown(with: event)
      return
    }
    super.sendEvent(event)
  }

  init() {
    super.init(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
               styleMask: [.borderless, .nonactivatingPanel],
               backing: .buffered, defer: false)
    // 文字输入框与承载图层的视图并列，交给系统处理中文输入法。
    let container = NSView(frame: overlay.frame)
    overlay.autoresizingMask = [.width, .height]
    container.addSubview(overlay)
    contentView = container
    acceptsMouseMovedEvents = true
    level = .screenSaver
    isOpaque = true
    backgroundColor = .black
    hasShadow = false
    isReleasedWhenClosed = false
    hidesOnDeactivate = false
    isMovable = false
    animationBehavior = .none
    collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
  }
}

/// 遮罩里的内容：底图是冻结的整屏画面，四周压暗，选区内恢复亮度并标出像素尺寸。
/// 全部用图层画（拖动时只改路径，不重画整张 Retina 大图）。
@MainActor
final class ShotOverlayView: NSView {
  enum Output { case clipboard, download, recognize, translate }
  var onFinish: ((CGImage, Output) -> Void)?
  var onCancel: (() -> Void)?

  var onClaim: (() -> Void)?
  var onClearOrCancel: (() -> Void)?
  var canHover: () -> Bool = { true }

  private var image: CGImage?
  private var windows: [CGRect] = []
  private var hover: CGRect?
  private var selection = ShotSelection(extent: .zero, scale: 1)
  private var gesture: (mode: ShotSelection.Drag, original: CGRect, start: CGPoint)?
  private var dragging = false
  private let toolbar = ShotToolbar()
  private let marks = ShotAnnotations()
  var canClaim: () -> Bool = { true }
  var locked: Bool { toolbar.tool != nil || marks.hasMarks }
  private let lens = ShotMagnifier()

  private let dimLayer = CAShapeLayer()
  private let borderLayer = CAShapeLayer()
  private let handleLayer = CAShapeLayer()
  private let saveError = CATextLayer()
  private let sizeLayer = CATextLayer()

  /// 微信绿 #07C160
  private static let accent = NSColor(srgbRed: 7 / 255, green: 193 / 255, blue: 96 / 255, alpha: 1)
  private static let sizeFont = NSFont.systemFont(ofSize: 13, weight: .bold)

  override init(frame: NSRect) {
    super.init(frame: frame)
    // 先给图层再开 wantsLayer：自己全权管图层（layer-hosting），AppKit 不会去重画、清掉底图
    let root = CALayer()
    root.contentsGravity = .resize
    root.backgroundColor = NSColor.black.cgColor
    layer = root
    wantsLayer = true

    dimLayer.fillRule = .evenOdd
    dimLayer.fillColor = NSColor(white: 0, alpha: 0.45).cgColor
    borderLayer.fillColor = nil
    borderLayer.strokeColor = Self.accent.cgColor
    // 微信照片中线宽约 5.7，框宽约 760，选区宽 925 个原始像素，按两倍屏换算。
    borderLayer.lineWidth = 3.5
    // 四角和四边中点的小圆点（和微信一样）
    handleLayer.fillColor = Self.accent.cgColor
    // 尺寸：白字带阴影、不带底色，贴在选框左上角外面（微信样式）
    sizeLayer.fontSize = Self.sizeFont.pointSize
    sizeLayer.font = Self.sizeFont
    sizeLayer.foregroundColor = NSColor.white.cgColor
    sizeLayer.alignmentMode = .left
    sizeLayer.shadowColor = NSColor.black.cgColor
    sizeLayer.shadowOpacity = 0.8
    sizeLayer.shadowRadius = 2
    sizeLayer.shadowOffset = .zero
    for l in [dimLayer, borderLayer, handleLayer, sizeLayer] as [CALayer] {
      l.actions = ["position": NSNull(), "bounds": NSNull(), "path": NSNull(), "contents": NSNull(),
                   "string": NSNull(), "hidden": NSNull(), "frame": NSNull()]
      root.addSublayer(l)
    }
    root.insertSublayer(marks.layer, below: borderLayer)
    root.addSublayer(toolbar.layer)
    root.addSublayer(lens.layer)
    root.addSublayer(saveError)
    addTrackingArea(NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeAlways, .mouseMoved,
                                                          .mouseEnteredAndExited], owner: self))
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("不支持") }

  override var acceptsFirstResponder: Bool { true }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  /// 换一张冻结画面，清空选区
  func reset(image: CGImage, scale: CGFloat, windows: [CGRect]) {
    self.image = image
    self.windows = windows
    selection = ShotSelection(extent: CGRect(x: 0, y: 0, width: image.width, height: image.height), scale: scale)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    layer?.contents = image
    for l in [dimLayer, borderLayer, handleLayer, sizeLayer] as [CALayer] {
      l.frame = bounds
      l.contentsScale = scale
    }
    clearSelection()
    CATransaction.commit()
  }

  func clear() {
    clearSelection()
    windows = []
    image = nil
    layer?.contents = nil
  }

  func showSaveError(_ error: Error) {
    saveError.frame = CGRect(x: bounds.midX - 240, y: bounds.midY - 30, width: 480, height: 60)
    saveError.contentsScale = selection.scale
    saveError.backgroundColor = NSColor(white: 0.1, alpha: 0.92).cgColor
    saveError.foregroundColor = NSColor.white.cgColor
    saveError.fontSize = 14
    saveError.alignmentMode = .center
    saveError.cornerRadius = 8
    saveError.isWrapped = true
    saveError.string = "未能保存截图，可重试或按回车复制\n" + error.localizedDescription
    saveError.isHidden = false
  }

  func clearSelection() {
    saveError.isHidden = true
    if marks.editing { window?.makeFirstResponder(self) }
    marks.reset()
    toolbar.tool = nil
    toolbar.width = 1
    toolbar.color = 0
    gesture = nil
    dragging = false
    selection.rect = .zero
    hover = nil
    updateLayers()
  }

  override func resetCursorRects() { addCursorRect(bounds, cursor: .arrow) }

  private func point(_ event: NSEvent) -> CGPoint { convert(event.locationInWindow, from: nil) }

  func refreshHover() {
    guard let window else { return }
    updateHover(convert(window.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil))
  }

  private func updateHover(_ p: CGPoint) {
    guard gesture == nil else { return }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }
    toolbar.hover(p)
    let active = canHover() && bounds.contains(p)
    let next = active ? windows.first { NSMouseInRect(p, $0, false) } : nil
    if next != hover {
      hover = next
      updateLayers()
    }
    if active, let image {
      lens.show(image: image, pointer: p, selection: selection, bounds: bounds)
      if window?.isVisible == true, window?.isKeyWindow == false { window?.makeKey() }
    } else {
      lens.hide()
    }
  }

  override func mouseEntered(with event: NSEvent) { updateHover(point(event)) }
  override func mouseExited(with event: NSEvent) { updateHover(CGPoint(x: -1, y: -1)) }
  override func mouseMoved(with event: NSEvent) { updateHover(point(event)) }

  private func commitText() {
    guard marks.editing else { return }
    marks.commitText()
    window?.makeFirstResponder(self)
  }

  private func apply(_ action: ShotToolbar.Action) {
    switch action {
    case .tool(let tool): toolbar.tool = toolbar.tool == tool ? nil : tool
    case .width(let index): toolbar.width = index
    case .color(let index): toolbar.color = index
    case .translate: finish(.translate); return
    case .recognize: finish(.recognize); return
    case .download: finish(.download); return
    case .undo: marks.undo()
    case .cancel: onCancel?(); return
    case .finish: finish(); return
    case .padding: return
    }
    updateLayers()
  }

  override func mouseDown(with event: NSEvent) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }
    let p = point(event)
    saveError.isHidden = true
    if selection.rect.isEmpty && !canClaim() { return }
    commitText()
    if let action = toolbar.hit(p) { apply(action); return }
    if event.clickCount == 2 && selection.points.contains(p) { finish(); return }
    if locked {
      guard let tool = toolbar.tool, selection.points.contains(p), let image else { return }
      marks.begin(tool, at: p, style: toolbar, selection: selection, image: image, view: self)
      return
    }
    updateHover(p)
    onClaim?()
    gesture = (selection.hit(p), selection.rect, selection.pixel(p))
    dragging = false
  }

  override func mouseDragged(with event: NSEvent) {
    if marks.drawing {
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      marks.extend(to: point(event))
      CATransaction.commit()
      return
    }
    guard let gesture else { return }
    let p = point(event)
    let end = selection.pixel(p)
    if case .draw = gesture.mode, !dragging,
       hypot(end.x - gesture.start.x, end.y - gesture.start.y) < 2 * selection.scale { return }
    dragging = true
    hover = nil
    selection.adjust(gesture.mode, original: gesture.original, start: gesture.start, end: end)
    updateLayers(pointer: p)
  }

  override func mouseUp(with event: NSEvent) {
    if marks.drawing {
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      marks.end(at: point(event))
      updateLayers()
      CATransaction.commit()
      return
    }
    guard let gesture else { return }
    if dragging {
      mouseDragged(with: event)
    } else if case .draw = gesture.mode {
      if let target = hover ?? windows.first(where: { NSMouseInRect(point(event), $0, false) }) {
        selection.adjust(.draw, original: .zero, start: selection.pixel(target.origin),
                         end: selection.pixel(CGPoint(x: target.maxX, y: target.maxY)))
      } else {
        selection.rect = .zero
      }
    }
    self.gesture = nil
    dragging = false
    hover = nil
    if selection.rect.isEmpty { onClearOrCancel?() } else { updateLayers() }
  }

  override func rightMouseDown(with event: NSEvent) { onClearOrCancel?() }

  private func copyColor(_ event: NSEvent) -> Bool {
    guard event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command,
          event.charactersIgnoringModifiers?.lowercased() == "c", let hex = lens.hex else { return false }
    NSPasteboard.general.clearContents()
    return NSPasteboard.general.setString(hex, forType: .string)
  }

  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    copyColor(event) || super.performKeyEquivalent(with: event)
  }

  override func keyDown(with event: NSEvent) {
    if copyColor(event) { return }
    switch event.keyCode {
    case 53: onCancel?()
    case 36, 76: finish()
    case 123...126:
      guard !locked, gesture == nil, !selection.rect.isEmpty else { return }
      let dx = event.keyCode == 123 ? -1 : event.keyCode == 124 ? 1 : 0
      let dy = event.keyCode == 125 ? -1 : event.keyCode == 126 ? 1 : 0
      selection.move(selection.rect, dx: CGFloat(dx), dy: CGFloat(dy))
      updateLayers()
    default: super.keyDown(with: event)
    }
  }

  override func cancelOperation(_ sender: Any?) { onCancel?() }

  private func finish(_ output: Output = .clipboard) {
    guard !selection.rect.isEmpty, let cropped = image?.cropping(to: selection.crop) else { return }
    commitText()
    if let result = marks.composite(cropped) { onFinish?(result, output) }
  }

  private func updateLayers(pointer: CGPoint? = nil) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }

    let dim = CGMutablePath()
    dim.addRect(bounds)
    if let pointer, let image {
      lens.show(image: image, pointer: pointer, selection: selection, bounds: bounds)
    } else {
      lens.hide()
    }
    let r = hover ?? selection.points
    toolbar.layout(selection: dragging || hover != nil ? .zero : selection.points,
                   bounds: bounds, scale: selection.scale, canUndo: marks.hasMarks)
    if !r.isEmpty { dim.addRect(r) }
    dimLayer.path = dim
    borderLayer.isHidden = r.isEmpty
    handleLayer.isHidden = r.isEmpty || hover != nil
    sizeLayer.isHidden = r.isEmpty
    guard !r.isEmpty else { return }
    let half = borderLayer.lineWidth / 2
    let border = r.insetBy(dx: -half, dy: -half).intersection(bounds.insetBy(dx: half, dy: half))
    borderLayer.path = CGPath(rect: border.isEmpty ? r : border, transform: nil)

    let dots = CGMutablePath()
    for handle in ShotSelection.handles {
      let p = selection.center(handle)
      dots.addEllipse(in: CGRect(x: p.x - 4, y: p.y - 4, width: 8, height: 8))
    }
    handleLayer.path = dots

    let text = "\(Int((r.width * selection.scale).rounded())) x \(Int((r.height * selection.scale).rounded()))"
    sizeLayer.string = text
    let w = ceil((text as NSString).size(withAttributes: [.font: Self.sizeFont]).width) + 4
    let h: CGFloat = 18
    // 放选框左上角外侧，贴着屏幕顶时挪进框里
    var y = r.maxY + 5
    if y + h > bounds.maxY { y = r.maxY - h - 5 }
    let x = min(max(r.minX, bounds.minX + 2), bounds.maxX - w)
    sizeLayer.frame = NSRect(x: x, y: y, width: w, height: h)
  }
}
