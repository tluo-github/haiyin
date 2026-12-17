import AppKit
import UniformTypeIdentifiers

@MainActor
enum ShotDownload {
  private static let lastDirectory = URL(fileURLWithPath: ShotDaemonPaths.haiyinDir)
    .appendingPathComponent("shot-save-directory")
  private static let expandedInitKey = "HaiyinShotSavePanelExpandedInitialized"

  static func makePanel(now: Date = Date()) -> NSSavePanel {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd_HHmmss"
    // 存储框跟微信一样用展开版（左侧收藏栏、文件浏览、搜索、新建文件夹）。
    // 只写常驻进程自己的偏好：第一次强制展开，之后用户自己折叠就照用户的选择。
    let defaults = UserDefaults.standard
    let firstTime = !defaults.bool(forKey: expandedInitKey)
    if firstTime {
      defaults.set(true, forKey: "NSNavPanelExpandedStateForSaveMode")
      defaults.set(true, forKey: expandedInitKey)
    }
    let panel = NSSavePanel()
    if firstTime {
      // 第一次给个跟微信差不多的尺寸，之后系统会记住用户拖出来的大小。
      panel.setContentSize(NSSize(width: 820, height: 520))
    }
    panel.allowedContentTypes = [.png]
    panel.allowsOtherFileTypes = false
    panel.canCreateDirectories = true
    panel.isExtensionHidden = false
    // 系统会选中文件名主体，保留扩展名，并在同名时询问是否替换。
    panel.nameFieldStringValue = "海印截图_" + formatter.string(from: now) + ".png"
    if let path = try? String(contentsOf: lastDirectory, encoding: .utf8),
       FileManager.default.isReadableFile(atPath: path),
       (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
      panel.directoryURL = URL(fileURLWithPath: path, isDirectory: true)
    } else {
      panel.directoryURL = .downloadsDirectory
    }
    return panel
  }

  static func save(_ image: CGImage, to file: URL) throws {
    guard let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
      throw CocoaError(.fileWriteUnknown)
    }
    try png.write(to: file, options: .atomic)
    do {
      try file.deletingLastPathComponent().path.write(to: lastDirectory, atomically: true, encoding: .utf8)
    } catch {
      ShotDaemonLog.write("未能记住截图保存目录，" + error.localizedDescription)
    }
  }
}
