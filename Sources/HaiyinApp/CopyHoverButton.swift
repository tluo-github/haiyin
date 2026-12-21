import AppKit
import SwiftUI

/// 会话消息悬停时出现的「复制」小按钮：点一下复制整条 Markdown 原文，图标变对勾约 1.2 秒后复原。
/// 显隐由调用方传 `visible` 控制，只改透明度、不改布局高度；设了背景图时自带一块 plate 底（随按钮一起隐藏）。
struct CopyHoverButton: View {
  var text: String
  var visible: Bool
  @State private var copied = false
  @State private var resetTask: Task<Void, Never>?

  var body: some View {
    Button {
      CopyHoverButton.copy(text)
      copied = true
      resetTask?.cancel()
      resetTask = Task { @MainActor in
        try? await Task.sleep(for: .milliseconds(1200))
        guard !Task.isCancelled else { return }
        copied = false
      }
    } label: {
      Image(systemName: copied ? "checkmark" : "doc.on.doc")
        .font(.system(size: 11.5, weight: .medium))
        .foregroundStyle(.secondary)
        .frame(width: 16, height: 14)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .help(copied ? "已复制" : "复制本条内容")
    .wallpaperPlate()
    .opacity(visible || copied ? 1 : 0)
    .allowsHitTesting(visible || copied)
    .animation(.easeInOut(duration: 0.12), value: visible)
    .onDisappear { resetTask?.cancel() }
  }

  static func copy(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
  }
}
