import AppKit
import SwiftUI

/// 会话消息的「复制」小按钮：点一下复制整条 Markdown 原文，图标变对勾约 1.2 秒后复原。
/// 显隐由调用方传 `visible` 控制，只改透明度、不改布局。
/// 自己不垫底板，设了背景图时由所在那行的 plate 托住（见 `copyButtonPlate`）。
struct CopyMessageButton: View {
  var text: String
  var visible: Bool
  static let width: CGFloat = 20
  @State private var copied = false
  @State private var hovering = false
  @State private var resetTask: Task<Void, Never>?

  private var shown: Bool { visible || copied }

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
        .font(.system(size: 10.5))
        .foregroundStyle(hovering ? .secondary : .tertiary)
        .frame(width: Self.width, height: 18)
        .background(
          RoundedRectangle(cornerRadius: 5, style: .continuous)
            .fill(hovering ? DS.subtleFill : .clear)
        )
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .help(copied ? "已复制" : "复制本条内容")
    .onHoverAlways { hovering = $0 }
    // 上下各收 2pt，免得 18pt 高的按钮把所在那行撑高
    .padding(.vertical, -2)
    .opacity(shown ? 1 : 0)
    .allowsHitTesting(shown)
    .animation(.easeInOut(duration: 0.12), value: shown)
    .onDisappear { resetTask?.cancel() }
  }

  static func copy(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
  }
}

extension View {
  /// 名字 / 时间那行的 plate：平时只垫文字，按钮出现时才延伸到按钮下面；行本身的布局宽度不变。
  /// `edge` 是按钮在行内的哪一侧，`spacing` 是按钮和旁边文字的间距。
  func copyButtonPlate(_ edge: Edge.Set, spacing: CGFloat, hasButton: Bool, visible: Bool) -> some View {
    let inset = hasButton && !visible ? CopyMessageButton.width + spacing : 0
    return padding(edge, -inset)
      .wallpaperPlate()
      .padding(edge, inset)
      .animation(.easeInOut(duration: 0.12), value: visible)
  }
}
