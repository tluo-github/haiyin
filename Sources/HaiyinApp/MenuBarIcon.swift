import AppKit

/// 菜单栏单色模板图标（18pt 高，纯矢量绘制圆角四角星，支持空闲/干活/待拍板叠加）
enum MenuBarIcon {
  static let canvasSize = NSSize(width: 18, height: 18)

  private static let outerRadius: CGFloat = 7.75
  private static let fillTipRadius: CGFloat = 1.25
  private static let strokeTipRadius: CGFloat = 1.15
  private static let shoulderAngleRad: CGFloat = 14 * .pi / 180
  private static let handleFactor: CGFloat = 0.56
  private static let strokeWidth: CGFloat = 1.35

  /// 生成 18×18pt 单色模板 NSImage
  /// - Parameters:
  ///   - filled: false 为空闲空心描边星，true 为有 AI 干活时的实心星
  ///   - badge: true 时在右上角叠加小实心圆点（有待答拍板）
  static func image(filled: Bool, badge: Bool) -> NSImage {
    let img = NSImage(size: canvasSize, flipped: false) { rect in
      draw(in: rect, filled: filled, badge: badge)
      return true
    }
    img.isTemplate = true
    return img
  }

  private static func draw(in rect: NSRect, filled: Bool, badge: Bool) {
    let scale = min(rect.width, rect.height) / canvasSize.height
    let cx = rect.midX
    let cy = rect.midY

    let outer = (filled ? outerRadius : (outerRadius - strokeWidth / 2)) * scale
    let tip = (filled ? fillTipRadius : strokeTipRadius) * scale

    let star = roundedFourPointStarPath(
      center: NSPoint(x: cx, y: cy),
      outerRadius: outer,
      tipRadius: tip,
      shoulderAngle: shoulderAngleRad,
      handleFactor: handleFactor
    )

    NSColor.black.set()
    if filled {
      star.fill()
    } else {
      star.lineWidth = strokeWidth * scale
      star.lineJoinStyle = .round
      star.lineCapStyle = .round
      star.stroke()
    }

    if badge {
      let dotRadius = 1.95 * scale
      let dotCenter = NSPoint(x: cx + 6.0 * scale, y: cy + 6.0 * scale)
      let dotRect = NSRect(
        x: dotCenter.x - dotRadius,
        y: dotCenter.y - dotRadius,
        width: dotRadius * 2,
        height: dotRadius * 2
      )
      NSBezierPath(ovalIn: dotRect).fill()
    }
  }

  /// 四象限完全对称、各圆头与内凹星腰 G1 平滑相切的圆角四角星路径
  private static func roundedFourPointStarPath(
    center c: NSPoint,
    outerRadius r: CGFloat,
    tipRadius t: CGFloat,
    shoulderAngle theta: CGFloat,
    handleFactor: CGFloat
  ) -> NSBezierPath {
    let cosT = cos(theta)
    let sinT = sin(theta)
    let deg = theta * 180 / .pi
    let handle = r * handleFactor

    // 围绕原点顺时针旋转 k 次 90°：(x, y) -> (y, -x)
    func pt(_ x: CGFloat, _ y: CGFloat, rot k: Int) -> NSPoint {
      var rx = x
      var ry = y
      for _ in 0..<k {
        let nx = ry
        let ny = -rx
        rx = nx
        ry = ny
      }
      return NSPoint(x: c.x + rx, y: c.y + ry)
    }

    // 第一象限基准坐标（正上圆头右切点 → 正右圆头上切点）
    let p0x = t * cosT
    let p0y = (r - t) + t * sinT
    let c1x = p0x + handle * sinT
    let c1y = p0y - handle * cosT

    let p3x = (r - t) + t * sinT
    let p3y = t * cosT
    let c2x = p3x - handle * cosT
    let c2y = p3y + handle * sinT

    let path = NSBezierPath()
    path.move(to: pt(-p0x, p0y, rot: 0))

    for q in 0..<4 {
      let baseAngle = 90.0 - Double(q) * 90.0
      let startAngle = CGFloat(baseAngle + 90.0 - Double(deg))
      let endAngle = CGFloat(baseAngle - 90.0 + Double(deg))

      path.appendArc(
        withCenter: pt(0, r - t, rot: q),
        radius: t,
        startAngle: startAngle,
        endAngle: endAngle,
        clockwise: true
      )

      path.curve(
        to: pt(p3x, p3y, rot: q),
        controlPoint1: pt(c1x, c1y, rot: q),
        controlPoint2: pt(c2x, c2y, rot: q)
      )
    }

    path.close()
    return path
  }
}
