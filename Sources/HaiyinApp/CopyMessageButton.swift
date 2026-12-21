import AppKit
import SwiftUI

/// 会话消息常驻的「复制」小按钮：点一下复制整条 Markdown 原文，图标变对勾约 1.2 秒后复原。
/// 设了背景图时自带一块 plate 底。
struct CopyMessageButton: View {
  var text: String
  @State private var copied = false
  @State private var resetTask: Task<Void, Never>?

  var body: some View {
    Button {
      CopyMessageButton.copy(text)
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
    .onDisappear { resetTask?.cancel() }
  }

  static func copy(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
  }
}
