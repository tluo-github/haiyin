import AppKit

enum ShotTool: Int, CaseIterable {
  case rectangle, ellipse, arrow, pen, mosaic, text
}

@MainActor
final class ShotToolbar {
  enum Action: Equatable {
    case tool(ShotTool), translate, recognize, undo, download, cancel, finish, width(Int), color(Int), padding
  }

  static let colors: [NSColor] = [
    NSColor(srgbRed: 0.98, green: 0.2, blue: 0.2, alpha: 1),
    .systemOrange, .systemYellow, .systemGreen, .systemBlue, .black, .white
  ]
  let layer = CALayer()
  var tool: ShotTool?
  var width = 1
  var color = 0
  var translated = false
  private var targets: [(CGRect, Action)] = []
  private let tip = CATextLayer()
  private let gray = NSColor(white: 0.34, alpha: 1)
  private let green = NSColor(srgbRed: 0.03, green: 0.76, blue: 0.38, alpha: 1)

  func hit(_ point: CGPoint) -> Action? {
    targets.first { $0.0.contains(point) }?.1
  }

  func hover(_ point: CGPoint) {
    let label: String
    switch hit(point) {
    case .translate: label = translated ? "显示原图" : "翻译"
    case .recognize: label = "识别文字"
    case .download: label = "下载"
    case .finish: label = "完成"
    default: tip.isHidden = true; return
    }
    tip.string = label
    tip.frame.origin.x = min(layer.bounds.width - tip.bounds.width, max(0, point.x - tip.bounds.width / 2))
    tip.isHidden = false
  }

  private func panel(_ rect: CGRect) {
    let box = CALayer()
    box.frame = rect
    box.backgroundColor = NSColor(white: 0.98, alpha: 0.97).cgColor
    box.cornerRadius = 7
    box.shadowOpacity = 0.22
    box.shadowRadius = 5
    box.shadowOffset = CGSize(width: 0, height: -2)
    layer.addSublayer(box)
  }

  private func shape(_ path: CGPath, _ color: NSColor, fill: Bool = false, width: CGFloat = 1.35) {
    let item = CAShapeLayer()
    item.path = path
    item.fillColor = fill ? color.cgColor : nil
    item.strokeColor = fill ? nil : color.cgColor
    item.lineWidth = width
    item.lineJoin = .round
    item.lineCap = .round
    layer.addSublayer(item)
  }

  private func divider(_ x: CGFloat, _ y: CGFloat, _ height: CGFloat) {
    shape(CGPath(rect: CGRect(x: x, y: y, width: 1, height: height), transform: nil),
          gray.withAlphaComponent(0.18), fill: true)
  }

  func layout(selection: CGRect, bounds: CGRect, scale: CGFloat, canUndo: Bool) {
    layer.sublayers = nil
    layer.frame = bounds
    targets.removeAll()
    guard !selection.isEmpty else { return }
    let actions = ShotTool.allCases.map(Action.tool) + [.translate, .recognize, .undo, .download, .cancel, .finish]
    let count = CGFloat(actions.count)
    let step = min(42, (bounds.width - 30) / count)
    let w = step * count + 30
    let x = min(bounds.width - w, max(0, selection.maxX - w))
    let y = selection.minY >= 54 ? selection.minY - 54 :
      (selection.maxY + 76 <= bounds.height ? selection.maxY + 30 : 8)
    let bar = CGRect(x: x, y: y, width: w, height: 42)
    panel(bar)
    divider(x + 10 + step * 6, y + 5, 32)
    divider(x + 20 + step * 8, y + 5, 32)
    for (i, action) in actions.enumerated() {
      let rect = CGRect(x: x + 5 + CGFloat(i) * step + (i >= 8 ? 20 : i >= 6 ? 10 : 0), y: y, width: step, height: 42)
      targets.append((rect, action))
      var ink = gray
      if let tool, action == .tool(tool) { ink = green }
      if action == .translate && translated { ink = green }
      if action == .undo && !canUndo { ink = gray.withAlphaComponent(0.35) }
      if action == .cancel { ink = Self.colors[0] }
      if action == .finish { ink = green }
      icon(action, at: CGPoint(x: rect.midX, y: rect.midY), ink: ink)
    }
    targets.append((bar, .padding))
    if let tool {
      let count = tool == .mosaic ? 3 : 10
      let width = CGFloat(count * 26 + 12)
      let left = min(bounds.width - width, max(0, targets[tool.rawValue].0.midX - width / 2))
      let bottom = y >= 44 ? y - 42 : y + 48
      let options = CGRect(x: left, y: bottom, width: width, height: 36)
      panel(options)
      if count > 3 { divider(left + 84, bottom + 7, 22) }
      for i in 0..<count {
        let cell = CGRect(x: left + 6 + CGFloat(i * 26), y: bottom, width: 26, height: 36)
        let action: Action = i < 3 ? .width(i) : .color(i - 3)
        targets.append((cell, action))
        let radius = CGFloat(i < 3 ? 2 + i * 2 : 8)
        let dot = cell.insetBy(dx: 13 - radius, dy: 18 - radius)
        shape(CGPath(ellipseIn: dot, transform: nil), i < 3 ? gray : Self.colors[i - 3], fill: true)
        if action == .width(self.width) || action == .color(color) {
          shape(CGPath(ellipseIn: cell.insetBy(dx: 2, dy: 7), transform: nil), green)
        }
      }
      targets.append((options, .padding))
    }
    tip.frame = CGRect(x: bar.maxX - 68, y: y >= 26 ? y - 24 : y + 44, width: 68, height: 20)
    tip.contentsScale = scale
    tip.string = "完成"
    tip.font = NSFont.systemFont(ofSize: 12)
    tip.fontSize = 12
    tip.alignmentMode = .center
    tip.cornerRadius = 4
    tip.backgroundColor = NSColor(white: 0.96, alpha: 1).cgColor
    tip.foregroundColor = gray.cgColor
    tip.isHidden = true
    layer.addSublayer(tip)
  }

  private func icon(_ action: Action, at center: CGPoint, ink: NSColor) {
    let path = CGMutablePath()
    let box = CGRect(x: -8, y: -8, width: 16, height: 16)
    func line(_ points: (CGFloat, CGFloat)...) {
      path.addLines(between: points.map { CGPoint(x: $0.0, y: $0.1) })
    }
    switch action {
    case .tool(.rectangle): path.addRoundedRect(in: box, cornerWidth: 1, cornerHeight: 1)
    case .tool(.ellipse): path.addEllipse(in: box)
    case .tool(.arrow):
      line((-7,-7), (6,6), (-2,6))
      line((6,6), (6,-2))
    case .tool(.pen):
      line((-8,-8), (-7,-4), (5,8), (8,5), (-4,-7), (-8,-8))
      line((3,6), (6,3))
    case .tool(.mosaic):
      path.addRect(box)
      for i in 0..<25 where i.isMultiple(of: 2) {
        path.addRect(CGRect(x: (i % 5 - 2) * 2 - 1, y: (i / 5 - 2) * 2 - 1, width: 1, height: 1))
      }
    case .tool(.text):
      path.addRect(box)
      line((-4,4), (4,4))
      line((0,4), (0,-5))
    case .translate:
      path.addRect(CGRect(x: -9, y: -9, width: 10, height: 10))
      line((-1,1), (-1,9), (9,9), (9,-1), (1,-1))
      line((1,1), (4,7), (7,1))
      line((2,3), (6,3))
      line((-7,-2), (-1,-2))
      line((-4,-1), (-4,-2))
      line((-6,-3), (-2,-7))
      line((-2,-3), (-6,-7))
    case .recognize:
      for x: CGFloat in [-1, 1] {
        for y: CGFloat in [-1, 1] {
          line((4*x,8*y), (8*x,8*y), (8*x,4*y))
        }
      }
      line((-4,3), (4,3))
      line((-4,0), (4,0))
      line((-4,-3), (1,-3))
    case .download:
      line((-4,4), (-7,4), (-7,-8), (7,-8), (7,4), (4,4))
      line((0,9), (0,-3))
      line((-4,1), (0,-3), (4,1))
    case .undo:
      line((-3,8), (-7,4), (-3,0))
      line((-7,4), (2,4))
      path.addArc(center: CGPoint(x: 2, y: -1), radius: 5, startAngle: .pi/2, endAngle: -.pi/2, clockwise: true)
      path.addLine(to: CGPoint(x: -7, y: -6))
    case .cancel:
      line((-6,-6), (6,6))
      line((-6,6), (6,-6))
    case .finish: line((-7,0), (-2,-5), (7,6))
    default: return
    }
    var transform = CGAffineTransform(translationX: center.x, y: center.y)
    if let icon = path.copy(using: &transform) { shape(icon, ink) }
  }
}
