import AppKit
import SwiftUI

/// 会话消息的「复制」小按钮：点一下复制整条 Markdown 原文，图标变对勾约 1.2 秒后复原。
/// 显隐由调用方传 `visible` 控制，只改透明度、不改布局。
/// AI 回复里放在正文下方那行（行本身垫 `wallpaperPlate`）；`plated` 让按钮自带底板；用户气泡里由所在那行的 plate 托住（见 `copyButtonPlate`）。
struct CopyMessageButton: View {
  var text: String
  var visible: Bool
  /// 鼠标没停在按钮上时的图标颜色
  var idleStyle: HierarchicalShapeStyle = .tertiary
  /// 设了背景图时自己垫一块底板，随按钮一起显隐
  var plated = false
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
        .foregroundStyle(hovering ? .secondary : idleStyle)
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
    .background {
      if plated { Color.clear.wallpaperPlate() }
    }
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
  /// 用户气泡下「按钮 + 时间」那行的 plate：平时只垫文字，按钮出现时才延伸到左侧按钮下面；行本身的布局宽度不变。
  /// `spacing` 是按钮和旁边文字的间距。
  func copyButtonPlate(spacing: CGFloat, hasButton: Bool, visible: Bool) -> some View {
    let inset = hasButton && !visible ? CopyMessageButton.width + spacing : 0
    return padding(.leading, -inset)
      .wallpaperPlate()
      .padding(.leading, inset)
      .animation(.easeInOut(duration: 0.12), value: visible)
  }
}
