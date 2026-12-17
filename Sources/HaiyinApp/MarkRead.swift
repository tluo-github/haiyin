import AppKit
import HaiyinCore
import SwiftUI
import WebKit

// Markdown 内嵌预览统一使用海印内置 ChatMarkdown（零外部 App 依赖）；
// 外部打开时若本机装了指月（Zhiyue.app）优先用指月打开，否则用系统默认应用。

enum MarkRead {
  static var installedAppPath: String? {
    let candidates = [
      "/Applications/Zhiyue.app",
      "/Applications/指月.app",
      Paths.home + "/Applications/Zhiyue.app",
      Paths.home + "/Applications/指月.app",
      "/Applications/MarkRead.app"
    ]
    return candidates.first { FileManager.default.fileExists(atPath: $0) }
  }

  /// 不再依赖外部指月网页资源，海印内嵌 Markdown 预览统一走内置 ChatMarkdown
  static var webDir: URL? { nil }

  static var installed: Bool { installedAppPath != nil }

  static func open(_ path: String) {
    let resolved = HistoryPaths.resolve(path)
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    if let app = installedAppPath {
      p.arguments = ["-a", app, resolved]
    } else {
      p.arguments = [resolved]
    }
    try? p.run()
  }
}

/// 配套应用「知量」检测与引导（只读本地路径与运行进程，不联网；仅在用户主动点「去下载」时打开浏览器）
enum ZhiliangApp {
  static let downloadURL = "https://github.com/tluo-github/zhiliang"

  static var installedAppPath: String? {
    let candidates = [
      "/Applications/Zhiliang.app",
      "/Applications/知量.app",
      Paths.home + "/Applications/Zhiliang.app",
      Paths.home + "/Applications/知量.app",
      "/Applications/Quotlet.app"
    ]
    return candidates.first { FileManager.default.fileExists(atPath: $0) }
  }

  static var installed: Bool { installedAppPath != nil }

  static var isRunning: Bool {
    NSWorkspace.shared.runningApplications.contains { app in
      let bid = (app.bundleIdentifier ?? "").lowercased()
      let name = (app.localizedName ?? "").lowercased()
      let path = (app.bundleURL?.lastPathComponent ?? "").lowercased()
      return bid.contains("zhiliang") || bid.contains("quotlet")
        || name == "知量" || name == "zhiliang" || name == "quotlet"
        || path == "zhiliang.app" || path == "知量.app" || path == "quotlet.app"
    }
  }

  static func launch() {
    guard let path = installedAppPath else {
      openDownloadPage()
      return
    }
    NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: path), configuration: .init())
  }

  static func openDownloadPage() {
    if let url = URL(string: downloadURL) {
      NSWorkspace.shared.open(url)
    }
  }
}

struct MarkdownView: NSViewRepresentable {
  var text: String
  var file: String
  var theme: String
  var openRelative: (String) -> Void

  func makeCoordinator() -> Coordinator { Coordinator() }

  func makeNSView(context: Context) -> WKWebView {
    let config = WKWebViewConfiguration()
    config.userContentController.add(context.coordinator, name: "markread")
    let web = WKWebView(frame: .zero, configuration: config)
    web.navigationDelegate = context.coordinator
    web.setValue(false, forKey: "drawsBackground")
    context.coordinator.web = web
    if let dir = MarkRead.webDir {
      // 读权限放到根目录：文档里的相对路径图片（file://）才显示得出来
      web.loadFileURL(dir.appendingPathComponent("index.html"), allowingReadAccessTo: URL(fileURLWithPath: "/"))
    }
    return web
  }

  func updateNSView(_ web: WKWebView, context: Context) {
    let c = context.coordinator
    c.openRelative = openRelative
    guard c.shownText != text || c.shownFile != file || c.shownTheme != theme else { return }
    let sameFile = c.shownFile == file
    c.shownText = text
    c.shownFile = file
    c.shownTheme = theme
    let base = URL(fileURLWithPath: file).deletingLastPathComponent().absoluteString
    let payload: [String: Any] = ["markdown": text, "theme": theme, "fontSize": 14, "pageWidth": 0,
                                  "showFrontMatter": false, "locale": "zh-CN", "preserveScroll": sameFile]
    guard let data = try? JSONSerialization.data(withJSONObject: payload),
          let json = String(data: data, encoding: .utf8),
          let baseJSON = String(data: (try? JSONEncoder().encode(base)) ?? Data(), encoding: .utf8) else { return }
    c.run("window.__MARKREAD_LOCAL_BASE__ = \(baseJSON); window.MarkRead && window.MarkRead.render(\(json));")
  }

  final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    weak var web: WKWebView?
    var ready = false
    var pending: String?
    var shownText: String?
    var shownFile: String?
    var shownTheme: String?
    var openRelative: ((String) -> Void)?

    func run(_ js: String) {
      if ready { web?.evaluateJavaScript(js) } else { pending = js }
    }

    func userContentController(_ uc: WKUserContentController, didReceive message: WKScriptMessage) {
      guard let m = message.body as? [String: Any], let type = m["type"] as? String else { return }
      switch type {
      case "ready":
        ready = true
        if let js = pending { pending = nil; web?.evaluateJavaScript(js) }
      case "openExternal":
        if let s = m["url"] as? String, let u = URL(string: s) { NSWorkspace.shared.open(u) }
      case "openRelativeMarkdown":
        if let p = m["path"] as? String { openRelative?(p) }
      case "copyText":
        if let t = m["text"] as? String {
          NSPasteboard.general.clearContents()
          NSPasteboard.general.setString(t, forType: .string)
        }
      default: break
      }
    }

    /// 只让它加载 MarkRead 的页面本身，别的链接交给系统打开
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
      if action.navigationType == .other || action.request.url?.lastPathComponent == "index.html" {
        decisionHandler(.allow)
        return
      }
      if let u = action.request.url { NSWorkspace.shared.open(u) }
      decisionHandler(.cancel)
    }
  }
}
