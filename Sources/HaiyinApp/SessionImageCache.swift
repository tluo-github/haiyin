import CryptoKit
import Foundation

/// 会话文件里内嵌的 base64 图片，解码落到本地缓存供缩略图和大图查看器使用（在后台解析时调用）
enum SessionImageCache {
  static var dir: String { Paths.root + "/state/session-images" }

  static func contains(_ path: String) -> Bool { path.hasPrefix(dir + "/") }

  /// 按 base64 内容的 SHA1 命名；已有缓存直接返回，不重复解码。格式不支持、解码或写入失败返回 nil
  static func path(base64: String, mediaType: String?) -> String? {
    guard let ext = fileExtension(mediaType) else { return nil }
    let sha1 = Insecure.SHA1.hash(data: Data(base64.utf8)).map { String(format: "%02x", $0) }.joined()
    let path = "\(dir)/\(sha1).\(ext)"
    let fm = FileManager.default
    if fm.fileExists(atPath: path) { return path }
    guard let data = Data(base64Encoded: base64, options: .ignoreUnknownCharacters), !data.isEmpty else { return nil }
    do {
      try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
      try data.write(to: URL(fileURLWithPath: path), options: .atomic)
      return path
    } catch {
      return nil
    }
  }

  static func fileExtension(_ mediaType: String?) -> String? {
    switch mediaType?.lowercased() {
    case "image/jpeg", "image/jpg": "jpg"
    case "image/png": "png"
    case "image/gif": "gif"
    case "image/webp": "webp"
    default: nil
    }
  }
}
