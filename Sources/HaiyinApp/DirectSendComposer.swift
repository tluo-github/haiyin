import AppKit
import HaiyinCore
import SwiftUI

/// T166：单会话页底栏输入框。App 自己不往终端打字，一律调 `haiyin send <成员ID> - --json`（正文走 stdin）。
enum DirectSendRunner {
  enum Outcome: Equatable {
    case delivered
    case queued
    case failed(String)
  }

  static var binary: String { Clix.binary ?? Paths.home + "/.haiyin/bin/haiyin" }

  /// 后台跑 `haiyin send`，不卡主线程
  static func send(memberId: String, text: String) async -> Outcome {
    await withCheckedContinuation { cont in
      DispatchQueue.global(qos: .userInitiated).async {
        cont.resume(returning: runSync(memberId: memberId, text: text))
      }
    }
  }

  static func runSync(memberId: String, text: String) -> Outcome {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: binary)
    p.arguments = ["send", memberId, "-", "--json"]
    let inPipe = Pipe()
    let outPipe = Pipe()
    let errPipe = Pipe()
    p.standardInput = inPipe
    p.standardOutput = outPipe
    p.standardError = errPipe
    do {
      try p.run()
    } catch {
      return .failed("启动 haiyin 失败：\(error.localizedDescription)")
    }
    inPipe.fileHandleForWriting.write(Data(text.utf8))
    try? inPipe.fileHandleForWriting.close()
    let out = outPipe.fileHandleForReading.readDataToEndOfFile()
    let err = errPipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return parse(status: p.terminationStatus, stdout: out, stderr: err)
  }

  static func parse(status: Int32, stdout: Data, stderr: Data) -> Outcome {
    guard status == 0 else {
      let msg = String(decoding: stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
      return .failed(msg.isEmpty ? "发送失败（退出码 \(status)）" : msg)
    }
    if let res = try? JSONDecoder().decode(HaiyinCoordinator.DirectSendOutcome.self, from: stdout),
       res.status == .queued {
      return .queued
    }
    return .delivered
  }
}

/// 截图预览：`compose=<文字>` 选项预填输入框（只在内存里，不落盘）
@MainActor
enum PreviewCompose {
  static var text: String?
  static let notification = Notification.Name("haiyin.previewCompose")
}

/// 多行输入框（原生 NSTextView）：回车发送、Shift+回车换行；输入法组字期间回车交给输入法、不发送。
struct ComposerTextView: NSViewRepresentable {
  @Binding var text: String
  @Binding var height: CGFloat
  var isEnabled: Bool
  var onSubmit: () -> Void

  static let font = NSFont.systemFont(ofSize: 13)
  static let maxLines: CGFloat = 6
  static let inset = NSSize(width: 0, height: 3)
  static var lineHeight: CGFloat { ceil(NSLayoutManager().defaultLineHeight(for: font)) }
  static var minHeight: CGFloat { lineHeight + inset.height * 2 }

  func makeCoordinator() -> Coordinator { Coordinator(self) }

  func makeNSView(context: Context) -> NSScrollView {
    let scroll = NSTextView.scrollableTextView()
    scroll.drawsBackground = false
    scroll.borderType = .noBorder
    scroll.hasVerticalScroller = true
    scroll.autohidesScrollers = true
    guard let tv = scroll.documentView as? NSTextView else { return scroll }
    tv.delegate = context.coordinator
    tv.isRichText = false
    tv.importsGraphics = false
    tv.allowsUndo = true
    tv.drawsBackground = false
    tv.font = Self.font
    tv.textColor = .labelColor
    tv.insertionPointColor = .labelColor
    tv.textContainerInset = Self.inset
    tv.textContainer?.lineFragmentPadding = 0
    tv.isAutomaticQuoteSubstitutionEnabled = false
    tv.isAutomaticDashSubstitutionEnabled = false
    tv.isAutomaticTextReplacementEnabled = false
    tv.isAutomaticSpellingCorrectionEnabled = false
    tv.string = text
    return scroll
  }

  func updateNSView(_ scroll: NSScrollView, context: Context) {
    context.coordinator.parent = self
    guard let tv = scroll.documentView as? NSTextView else { return }
    if tv.string != text && !tv.hasMarkedText() {
      tv.string = text
    }
    tv.isEditable = isEnabled
    tv.isSelectable = isEnabled
    tv.textColor = isEnabled ? .labelColor : .secondaryLabelColor
    context.coordinator.recalcHeight(tv)
  }

  final class Coordinator: NSObject, NSTextViewDelegate {
    var parent: ComposerTextView

    init(_ parent: ComposerTextView) { self.parent = parent }

    func textDidChange(_ notification: Notification) {
      guard let tv = notification.object as? NSTextView else { return }
      parent.text = tv.string
      recalcHeight(tv)
    }

    func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
      guard selector == #selector(NSResponder.insertNewline(_:)) else { return false }
      if textView.hasMarkedText() { return false }
      if NSApp.currentEvent?.modifierFlags.contains(.shift) == true {
        textView.insertNewlineIgnoringFieldEditor(nil)
        return true
      }
      parent.onSubmit()
      return true
    }

    func recalcHeight(_ tv: NSTextView) {
      guard let lm = tv.layoutManager, let tc = tv.textContainer else { return }
      lm.ensureLayout(for: tc)
      let used = lm.usedRect(for: tc).height + ComposerTextView.inset.height * 2
      let maxH = ComposerTextView.lineHeight * ComposerTextView.maxLines + ComposerTextView.inset.height * 2
      let h = min(max(ceil(used), ComposerTextView.minHeight), maxH)
      if abs(h - parent.height) > 0.5 {
        DispatchQueue.main.async { [parent] in parent.height = h }
      }
    }
  }
}
