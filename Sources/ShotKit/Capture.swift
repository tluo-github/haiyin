import CoreGraphics
import Foundation
import ScreenCaptureKit

public enum Capture {
  public enum Target {
    case window(app: String, title: String?)
    case screen(Int)
  }

  private struct Failure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
  }

  private static let permission = "请去 系统设置 → 隐私与安全性 → 屏幕与系统录音 给 海印 打开。"

  /// 裁剪坐标从窗口或屏幕左上角起算，单位是点。返回原始分辨率的图像。
  public static func image(of target: Target, crop: CGRect? = nil) async throws -> CGImage {
    guard CGPreflightScreenCaptureAccess() else {
      throw Failure("没有屏幕录制权限。\(permission)")
    }
    let content: SCShareableContent
    do {
      content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
    } catch {
      throw Failure("无法读取窗口列表。\(permission)（\(error.localizedDescription)）")
    }

    let filter = try makeFilter(target, content)
    let config = SCStreamConfiguration()
    let size = filter.contentRect.size
    let scale = CGFloat(filter.pointPixelScale)
    config.width = Int((size.width * scale).rounded())
    config.height = Int((size.height * scale).rounded())
    config.ignoreShadowsSingleWindow = true
    config.showsCursor = false

    let image: CGImage
    do {
      image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    } catch {
      throw Failure("截图失败。\(permission)（\(error.localizedDescription)）")
    }
    // 先查整张图，避免把合法的黑色选区误当成权限故障。
    guard CGPreflightScreenCaptureAccess(), hasVisiblePixels(image) else {
      throw Failure("截图全黑、透明或无法读取。\(permission)")
    }
    guard let crop else { return image }
    let pixels = crop.applying(CGAffineTransform(scaleX: scale, y: scale)).integral
    guard CGRect(origin: .zero, size: size).contains(crop),
          let result = image.cropping(to: pixels) else {
      throw Failure("裁剪范围超出截图尺寸（\(size.width) × \(size.height) 点）。")
    }
    return result
  }

  private static func makeFilter(_ target: Target, _ content: SCShareableContent) throws -> SCContentFilter {
    let windows = content.windows.filter { $0.windowLayer == 0 && $0.isOnScreen }
    let terminals = content.applications.filter {
      $0.bundleIdentifier == "com.googlecode.iterm2" || ["iTerm", "iTerm2"].contains($0.applicationName)
    }
    let excluded = Set(terminals.map(\.processID))
    switch target {
    case let .window(app, title):
      let matches = windows.filter { window in
        guard let owner = window.owningApplication, !excluded.contains(owner.processID) else { return false }
        let match = owner.applicationName.caseInsensitiveCompare(app) == .orderedSame
          || (app == "海印" && owner.bundleIdentifier == "local.luotao.haiyin")
          || (app == "Simulator" && owner.bundleIdentifier == "com.apple.iphonesimulator")
        return match && (title.map { window.title?.localizedCaseInsensitiveContains($0) == true } ?? true)
      }
      // 用系统从前到后的窗口编号定顺序，避免依赖 ScreenCaptureKit 的枚举顺序。
      let order = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
      for info in order {
        guard let id = info[kCGWindowNumber as String] as? CGWindowID else { continue }
        if let window = matches.first(where: { $0.windowID == id }) {
          return SCContentFilter(desktopIndependentWindow: window)
        }
      }
      throw Failure("找不到「\(app)」符合条件的可见窗口，请检查应用和标题。若只能看到壁纸，\(permission)")
    case let .screen(number):
      let main = CGMainDisplayID()
      let displays = content.displays.sorted {
        ($0.displayID == main ? 0 : $0.displayID) < ($1.displayID == main ? 0 : $1.displayID)
      }
      guard number > 0, number <= displays.count else {
        throw Failure("没有第 \(number) 块屏幕，当前共 \(displays.count) 块。")
      }
      let display = displays[number - 1]
      guard windows.contains(where: {
        guard let owner = $0.owningApplication else { return false }
        return !excluded.contains(owner.processID) && $0.frame.intersects(display.frame)
      }) else {
        throw Failure("屏幕上没有可截图的窗口，可能只有壁纸。\(permission)")
      }
      return SCContentFilter(display: display, excludingApplications: terminals, exceptingWindows: [])
    }
  }

  private static func hasVisiblePixels(_ image: CGImage) -> Bool {
    guard let context = CGContext(data: nil, width: image.width, height: image.height,
      bitsPerComponent: 8, bytesPerRow: image.width, space: CGColorSpaceCreateDeviceGray(),
      bitmapInfo: CGImageAlphaInfo.none.rawValue), let data = context.data else { return false }
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    return UnsafeRawBufferPointer(start: data, count: image.width * image.height).contains { $0 != 0 }
  }
}
