import AppKit
import QuartzCore

/// 从冻结底图取色，避免把选框和遮罩算进来。坐标与裁剪一致，从本屏左上角开始。
@MainActor
final class ShotMagnifier {
  let layer = CALayer()
  private let pixels = CALayer()
  private let colorValue = CATextLayer()
  private let coordinateLabel = CATextLayer()
  private let coordinate = CATextLayer()
  private let colorLabel = CATextLayer()
  private let hint = CATextLayer()
  private(set) var hex: String?
  private let zoom: CGFloat = 8
  private let sample = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                 space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)

  init() {
    layer.bounds = CGRect(x: 0, y: 0, width: 120, height: 188)
    layer.backgroundColor = NSColor(white: 0.98, alpha: 0.94).cgColor
    layer.cornerRadius = 7
    layer.masksToBounds = true
    let viewport = CALayer()
    viewport.frame = CGRect(x: 0, y: 68, width: 120, height: 120)
    viewport.masksToBounds = true
    layer.addSublayer(viewport)
    pixels.magnificationFilter = .nearest
    viewport.addSublayer(pixels)

    let cross = CGMutablePath()
    cross.addRect(CGRect(x: 59, y: 0, width: 2, height: 120))
    cross.addRect(CGRect(x: 0, y: 59, width: 120, height: 2))
    let line = CAShapeLayer()
    line.path = cross
    line.fillColor = NSColor(srgbRed: 0.25, green: 0.9, blue: 0.36, alpha: 1).cgColor
    viewport.addSublayer(line)
    coordinateLabel.frame = CGRect(x: 8, y: 43, width: 30, height: 17)
    coordinate.frame = CGRect(x: 35, y: 43, width: 77, height: 17)
    coordinate.alignmentMode = .right
    colorLabel.frame = CGRect(x: 8, y: 23, width: 30, height: 17)
    colorValue.frame = CGRect(x: 35, y: 23, width: 77, height: 17)
    colorValue.alignmentMode = .right
    hint.frame = CGRect(x: 8, y: 5, width: 106, height: 16)
    for item in [coordinateLabel, colorValue, coordinate, colorLabel, hint] {
      item.fontSize = item === hint ? 10 : 11
      item.font = NSFont.systemFont(ofSize: item.fontSize)
      item.foregroundColor = NSColor(white: item === hint ? 0.44 : 0.3, alpha: 1).cgColor
      layer.addSublayer(item)
    }
    coordinateLabel.string = "坐标"
    colorLabel.string = "色值"
    hint.string = "按 ⌘+C 复制色值"
  }

  func hide() {
    layer.isHidden = true
    pixels.contents = nil
    hex = nil
  }

  func show(image: CGImage, pointer: CGPoint, selection: ShotSelection, bounds: CGRect) {
    let x = min(image.width - 1, max(0, Int(pointer.x * selection.scale)))
    let y = min(image.height - 1, max(0, Int((bounds.height - pointer.y) * selection.scale)))
    let area = CGRect(x: x - 7, y: y - 7, width: 15, height: 15)
    let clipped = area.intersection(selection.extent)
    guard let tile = image.cropping(to: clipped), let sample, let data = sample.data else { hide(); return }
    // 屏幕外留空，十字线始终指着同一个源像素。
    pixels.frame = CGRect(x: (clipped.minX - area.minX) * zoom, y: (area.maxY - clipped.maxY) * zoom,
                          width: clipped.width * zoom, height: clipped.height * zoom)
    pixels.contents = tile
    sample.setBlendMode(.copy)
    sample.draw(tile, in: CGRect(x: clipped.minX - CGFloat(x), y: CGFloat(y + 1) - clipped.maxY,
                                 width: clipped.width, height: clipped.height))
    let bytes = data.assumingMemoryBound(to: UInt8.self)
    let r = bytes[0], g = bytes[1], b = bytes[2]
    let hex = String(format: "#%02X%02X%02X", r, g, b)
    self.hex = hex
    for item in [coordinateLabel, colorValue, coordinate, colorLabel, hint] { item.contentsScale = selection.scale }
    coordinate.string = "\(x), \(y)"
    colorValue.string = hex

    func offset(_ p: CGFloat, _ length: CGFloat, _ limit: CGFloat) -> CGFloat {
      let start = p + 18 + length <= limit ? p + 18 : p - 18 - length
      return max(0, min(start, limit - length)).rounded()
    }
    layer.frame.origin = CGPoint(x: offset(pointer.x, layer.bounds.width, bounds.width),
                                 y: bounds.height - layer.bounds.height - offset(bounds.height - pointer.y, layer.bounds.height, bounds.height))
    layer.isHidden = false
  }
}
