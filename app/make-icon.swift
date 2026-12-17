// 海印 App 图标：深靛蓝圆角方块，中间一个白色终端提示符「>」加橙色光标「_」。
// 只留两个元素，Dock 那么小也看得清：工人和大脑都开在 iTerm 里，这里看着它们。
// 用法：swift app/make-icon.swift app/icon_1024.png，然后运行 app/make-icns.sh 生成 AppIcon.icns
import AppKit

let out = CommandLine.arguments[1]
let N: CGFloat = 1024
let cs = CGColorSpace(name: CGColorSpace.sRGB)!
let ctx = CGContext(data: nil, width: Int(N), height: Int(N), bitsPerComponent: 8, bytesPerRow: 0, space: cs,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
func rgb(_ h: UInt32, _ a: CGFloat = 1) -> CGColor {
  CGColor(srgbRed: CGFloat((h >> 16) & 255) / 255, green: CGFloat((h >> 8) & 255) / 255, blue: CGFloat(h & 255) / 255, alpha: a)
}

// 底：824×824 圆角 185，四周留透明边（CG 坐标 y 向上，投影向下是负数）
let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
let tilePath = CGPath(roundedRect: tile, cornerWidth: 185, cornerHeight: 185, transform: nil)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 28, color: rgb(0x000000, 0.25))
ctx.addPath(tilePath)
ctx.setFillColor(rgb(0x1E1B4B))
ctx.fillPath()
ctx.restoreGState()

// 上浅下深的靛蓝
ctx.saveGState()
ctx.addPath(tilePath)
ctx.clip()
let bg = CGGradient(colorsSpace: cs, colors: [rgb(0x312E81), rgb(0x1E1B4B)] as CFArray, locations: [0, 1])!
ctx.drawLinearGradient(bg, start: CGPoint(x: tile.midX, y: tile.maxY), end: CGPoint(x: tile.midX, y: tile.minY), options: [])
ctx.restoreGState()

// 白色「>」
ctx.setStrokeColor(rgb(0xFFFFFF))
ctx.setLineWidth(70)
ctx.setLineCap(.round)
ctx.setLineJoin(.round)
ctx.move(to: CGPoint(x: 290, y: 650))
ctx.addLine(to: CGPoint(x: 470, y: 512))
ctx.addLine(to: CGPoint(x: 290, y: 374))
ctx.strokePath()

// 橙色光标「_」
ctx.setFillColor(rgb(0xF97316))
ctx.fill(CGRect(x: 530, y: 340, width: 220, height: 70))

let rep = NSBitmapImageRep(cgImage: ctx.makeImage()!)
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
print("写好 \(out)")
