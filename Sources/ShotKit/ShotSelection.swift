import CoreGraphics

/// 选区始终用本屏原始像素表示，原点在左下角。只有绘制和鼠标命中时才用点。
struct ShotSelection {
  let extent: CGRect
  let scale: CGFloat
  var rect = CGRect.zero

  enum Drag {
    case draw
    case move
    case resize(CGPoint)
  }

  var points: CGRect { rect.applying(CGAffineTransform(scaleX: 1 / scale, y: 1 / scale)) }
  var crop: CGRect { CGRect(x: rect.minX, y: extent.height - rect.maxY, width: rect.width, height: rect.height) }

  func pixel(_ p: CGPoint) -> CGPoint {
    CGPoint(x: min(extent.width, max(0, (p.x * scale).rounded())),
            y: min(extent.height, max(0, (p.y * scale).rounded())))
  }

  // 0、0.5、1 分别代表该轴的起点、中点和终点。
  static let handles: [CGPoint] = [CGFloat(0), 0.5, 1].flatMap { x in
    [CGFloat(0), 0.5, 1].compactMap { y in
      x == 0.5 && y == 0.5 ? nil : CGPoint(x: x, y: y)
    }
  }

  func center(_ handle: CGPoint) -> CGPoint {
    let r = points
    return CGPoint(x: r.minX + handle.x * r.width, y: r.minY + handle.y * r.height)
  }

  func hit(_ point: CGPoint) -> Drag {
    guard !rect.isEmpty else { return .draw }
    func distance(_ handle: CGPoint) -> CGFloat {
      let p = center(handle)
      return hypot(p.x - point.x, p.y - point.y)
    }
    if let nearest = Self.handles.min(by: { distance($0) < distance($1) }), distance(nearest) <= 7 {
      return .resize(nearest)
    }
    return points.contains(point) ? .move : .draw
  }

  mutating func move(_ original: CGRect, dx: CGFloat, dy: CGFloat) {
    rect = original
    rect.origin.x = min(extent.width - rect.width, max(0, original.minX + dx))
    rect.origin.y = min(extent.height - rect.height, max(0, original.minY + dy))
  }

  mutating func adjust(_ drag: Drag, original: CGRect, start: CGPoint, end: CGPoint) {
    let dx = end.x - start.x, dy = end.y - start.y
    switch drag {
    case .draw:
      rect = CGRect(origin: start, size: CGSize(width: dx, height: dy)).standardized
    case .move:
      move(original, dx: dx, dy: dy)
    case .resize(let handle):
      // 保留按下时到圆心的偏移，避免刚拖动就跳一下。
      var left = original.minX, right = original.maxX
      var bottom = original.minY, top = original.maxY
      if handle.x == 0 { left = max(0, min(right - 1, left + dx)) }
      if handle.x == 1 { right = min(extent.width, max(left + 1, right + dx)) }
      if handle.y == 0 { bottom = max(0, min(top - 1, bottom + dy)) }
      if handle.y == 1 { top = min(extent.height, max(bottom + 1, top + dy)) }
      rect = CGRect(x: left, y: bottom, width: right - left, height: top - bottom)
    }
  }
}
