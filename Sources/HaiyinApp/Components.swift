import AppKit
import SwiftUI

/// 图标容器：柔和淡底 + 彩图标
struct IconTile: View {
  var symbol: String
  var color: Color
  var size: CGFloat = 32
  var solid: Bool = false

  var body: some View {
    RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
      .fill(solid ? AnyShapeStyle(color.gradient) : AnyShapeStyle(color.opacity(0.13)))
      .frame(width: size, height: size)
      .overlay(
        Image(systemName: symbol)
          .font(.system(size: size * 0.45, weight: .semibold))
          .foregroundStyle(solid ? .white : color)
      )
      .overlay(
        RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
          .strokeBorder(solid ? Color.clear : color.opacity(0.18), lineWidth: 0.75)
      )
  }
}

/// 极简表面卡片（工作台、看板、项目页使用）
struct SurfaceCardModifier: ViewModifier {
  var radius: CGFloat = 10
  var hovered: Bool = false
  var selected: Bool = false
  var accentBorder: Color? = nil

  func body(content: Content) -> some View {
    content
      .background(
        RoundedRectangle(cornerRadius: radius, style: .continuous)
          .fill(DS.surface)
      )
      .overlay(
        RoundedRectangle(cornerRadius: radius, style: .continuous)
          .strokeBorder(borderColor, lineWidth: selected ? 1.5 : 1)
      )
      .shadow(color: DS.shadow, radius: hovered ? 5 : 2, y: hovered ? 2 : 1)
  }

  private var borderColor: Color {
    if selected { return Color.accentColor.opacity(0.7) }
    if let c = accentBorder { return c }
    return hovered ? DS.borderStrong : DS.border
  }
}

extension View {
  func surfaceCard(radius: CGFloat = 10, hovered: Bool = false, selected: Bool = false, accentBorder: Color? = nil) -> some View {
    modifier(SurfaceCardModifier(radius: radius, hovered: hovered, selected: selected, accentBorder: accentBorder))
  }
}

/// 轻量下划线 Tab 栏（用于详情页的 对话 / 截图 / 交付说明，左对齐且宽度贴合文字）
struct MinimalTabBar<T: Hashable & Identifiable>: View {
  var items: [T]
  @Binding var selection: T
  var label: (T) -> String

  var body: some View {
    HStack(spacing: 20) {
      ForEach(items) { item in
        let active = item == selection
        Button {
          withAnimation(.easeInOut(duration: 0.14)) { selection = item }
        } label: {
          Text(label(item))
            .font(.callout.weight(active ? .semibold : .regular))
            .foregroundStyle(active ? .primary : .secondary)
            .padding(.top, 2)
            .padding(.bottom, 8)
            .overlay(alignment: .bottom) {
              if active {
                Capsule()
                  .fill(Color.primary)
                  .frame(height: 2)
              }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
      }
      Spacer()
    }
    .padding(.horizontal, 20)
    .overlay(alignment: .bottom) {
      Rectangle().fill(DS.divider).frame(height: 1)
    }
  }
}

struct Chip: View {
  var text: String
  var tint: Color? = nil

  var body: some View {
    Text(text)
      .font(.system(size: 10.5, weight: .medium))
      .padding(.horizontal, 6.5)
      .padding(.vertical, 2)
      .background(Capsule().fill(tint?.opacity(0.12) ?? DS.subtleFill))
      .foregroundStyle(tint ?? .secondary)
  }
}

struct StatusIcon: View {
  var status: TaskStatus
  var body: some View {
    Group {
      if status == .running {
        ProgressView().controlSize(.small)
      } else {
        Image(systemName: status.icon).foregroundStyle(status.tint)
      }
    }
    .frame(width: 18, height: 18)
  }
}

/// 虚线拖拽区；点一下弹出选文件窗口
struct DropZone: View {
  var height: CGFloat = 124
  var compact = false
  var onFiles: ([String]) -> Void
  @State private var targeted = false
  @State private var hover = false

  var body: some View {
    VStack(spacing: compact ? 5 : 7) {
      Image(systemName: targeted ? "tray.and.arrow.down.fill" : "arrow.down.doc")
        .font(.system(size: compact ? 22 : 26, weight: .light))
        .foregroundStyle(targeted ? Color.accentColor : .secondary)
      Text(targeted ? "松开以导入" : "把文件拖到这里")
        .font(compact ? .callout.weight(.medium) : .headline)
      Text(compact ? "或点击选择文件" : "支持任意文件或文件夹，也可直接拖到 Dock 图标 · 点击选择")
        .font(compact ? .caption2 : .caption)
        .foregroundStyle(.secondary)
    }
    .frame(maxWidth: .infinity, minHeight: height)
    .background(
      RoundedRectangle(cornerRadius: 12, style: .continuous)
        .fill(targeted ? Color.accentColor.opacity(0.06) : DS.surface)
    )
    .overlay(
      RoundedRectangle(cornerRadius: 12, style: .continuous)
        .strokeBorder(style: StrokeStyle(lineWidth: targeted ? 1.5 : 1, dash: [5, 4]))
        .foregroundStyle(targeted ? Color.accentColor : (hover ? DS.borderStrong : DS.border))
    )
    .contentShape(Rectangle())
    .onHover { hover = $0 }
    .onTapGesture {
      if let f = chooseFiles(directories: true) { onFiles(f) }
    }
    .dropDestination(for: URL.self) { urls, _ in
      let f = urls.filter(\.isFileURL).map(\.path)
      guard !f.isEmpty else { return false }
      onFiles(f)
      return true
    } isTargeted: { targeted = $0 }
    .animation(.easeOut(duration: 0.15), value: targeted)
  }
}

func chooseFiles(directories: Bool, files: Bool = true, multiple: Bool = true) -> [String]? {
  let p = NSOpenPanel()
  p.allowsMultipleSelection = multiple
  p.canChooseDirectories = directories
  p.canChooseFiles = files
  p.directoryURL = URL(fileURLWithPath: Paths.expand("~/Downloads"))
  NSApp.activate()
  return p.runModal() == .OK ? p.urls.map(\.path) : nil
}

/// 文件图标 + 名字 + 所在目录
struct FileRow: View {
  var path: String
  var onRemove: (() -> Void)?

  var body: some View {
    HStack(spacing: 8) {
      Image(nsImage: NSWorkspace.shared.icon(forFile: path))
        .resizable()
        .frame(width: 18, height: 18)
      Text(URL(fileURLWithPath: path).lastPathComponent)
        .font(.callout)
        .lineLimit(1)
        .truncationMode(.middle)
      Text(Paths.pretty(URL(fileURLWithPath: path).deletingLastPathComponent().path))
        .font(.caption)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .truncationMode(.head)
      Spacer(minLength: 0)
      if let onRemove {
        Button(action: onRemove) { Image(systemName: "xmark.circle.fill") }
          .buttonStyle(.plain)
          .foregroundStyle(.tertiary)
      }
    }
  }
}

/// 等宽、可选中的命令框
struct CodeBox: View {
  var text: String
  var body: some View {
    Text(text)
      .font(.system(size: 11.5, design: .monospaced))
      .textSelection(.enabled)
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(10)
      .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.codeBg))
      .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.border, lineWidth: 1))
  }
}

/// 悬停气泡弹出方向
enum TooltipPlacement {
  case trailing        // 左侧图标轨向右弹出
  case bottomTrailing  // 右上角按钮向左下方弹出，防止超出右边界
  case bottom          // 正下方居中弹出
  case top             // 正上方居中弹出
}

/// 全 App 统一的悬停文字提示：支持即时弹出（delay = 0）或悬停停留后再显示。
private struct InstantTooltipModifier: ViewModifier {
  let text: String
  let placement: TooltipPlacement
  let delay: TimeInterval
  @State private var showing = false
  @State private var hoverTask: Task<Void, Never>?

  func body(content: Content) -> some View {
    content
      .simultaneousGesture(
        TapGesture().onEnded {
          cancelTooltip()
        }
      )
      .onHoverAlways(onMouseDown: { cancelTooltip() }) { inside in
        hoverTask?.cancel()
        hoverTask = nil
        if inside {
          if delay <= 0 {
            showing = true
          } else {
            let ms = Int((delay * 1000).rounded())
            hoverTask = Task {
              try? await Task.sleep(for: .milliseconds(ms))
              if !Task.isCancelled {
                await MainActor.run { showing = true }
              }
            }
          }
        } else {
          showing = false
        }
      }
      .onDisappear { cancelTooltip() }
      .overlay(alignment: overlayAlignment) {
        if showing && !text.isEmpty {
          // 样式对齐 ChatGPT 桌面版：13pt 常规字、约 28pt 高、9pt 圆角、细描边 + 柔和阴影
          Text(text)
            .font(.system(size: 13, weight: .regular))
            .foregroundStyle(.primary)
            .fixedSize()
            .padding(.horizontal, 11)
            .frame(height: 28)
            .background(
              RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(DS.elevated)
                .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
            )
            .overlay(
              RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(DS.border, lineWidth: 0.75)
            )
            .offset(x: offsetX, y: offsetY)
            .allowsHitTesting(false)
            .transition(.opacity)
        }
      }
      .zIndex(showing ? 200 : 0)
      .animation(.easeOut(duration: 0.14), value: showing)
  }

  private func cancelTooltip() {
    hoverTask?.cancel()
    hoverTask = nil
    showing = false
  }

  private var overlayAlignment: Alignment {
    switch placement {
    case .trailing: .leading
    case .bottomTrailing: .bottomTrailing
    case .bottom: .bottom
    case .top: .top
    }
  }

  private var offsetX: CGFloat {
    switch placement {
    case .trailing: 40   // 36pt 图标宽 + 4pt 间距，紧贴图标右侧
    case .bottomTrailing, .bottom, .top: 0
    }
  }

  private var offsetY: CGFloat {
    switch placement {
    case .trailing: 0
    case .bottomTrailing, .bottom: 33
    case .top: -33
    }
  }
}

/// 鼠标进出感知：和 SwiftUI 的 onHover 不同，海印 不在前台（比如焦点在 iTerm）时也照样触发。
/// 只挂跟踪区域、不拦截点击；悬停期间在本 App 内按下鼠标会回调 onMouseDown。
private struct HoverTrackingView: NSViewRepresentable {
  let onHover: (Bool) -> Void
  let onMouseDown: (() -> Void)?

  func makeNSView(context: Context) -> HoverTrackingNSView {
    let v = HoverTrackingNSView()
    v.onHover = onHover
    v.onMouseDown = onMouseDown
    return v
  }

  func updateNSView(_ v: HoverTrackingNSView, context: Context) {
    v.onHover = onHover
    v.onMouseDown = onMouseDown
  }

  static func dismantleNSView(_ v: HoverTrackingNSView, coordinator: ()) {
    v.stop()
  }
}

final class HoverTrackingNSView: NSView {
  var onHover: ((Bool) -> Void)?
  var onMouseDown: (() -> Void)?
  private var area: NSTrackingArea?
  private var monitor: Any?
  private var inside = false

  // 不参与点击命中，点击照常落到下面的按钮上
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let area { removeTrackingArea(area) }
    let a = NSTrackingArea(
      rect: .zero,
      options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
      owner: self,
      userInfo: nil
    )
    addTrackingArea(a)
    area = a
  }

  override func mouseEntered(with event: NSEvent) { setInside(true) }
  override func mouseExited(with event: NSEvent) { setInside(false) }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window == nil { stop() }
  }

  func stop() {
    removeMonitor()
    if inside {
      inside = false
      onHover?(false)
    }
  }

  private func setInside(_ value: Bool) {
    guard value != inside else { return }
    inside = value
    onHover?(value)
    if value {
      if onMouseDown != nil && monitor == nil {
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
          self?.onMouseDown?()
          return event
        }
      }
    } else {
      removeMonitor()
    }
  }

  private func removeMonitor() {
    if let monitor { NSEvent.removeMonitor(monitor) }
    monitor = nil
  }
}

extension View {
  /// 和 onHover 一样，但 App 不在前台时也能感知鼠标进出
  func onHoverAlways(onMouseDown: (() -> Void)? = nil, perform action: @escaping (Bool) -> Void) -> some View {
    background(HoverTrackingView(onHover: action, onMouseDown: onMouseDown))
  }

  /// 同 onHoverAlways，但跟踪视图盖在内容之上：内容里有 NSTextView 等 AppKit 子视图时用这个。不拦截点击、拖选和光标
  func onHoverAlwaysOverlay(perform action: @escaping (Bool) -> Void) -> some View {
    overlay(HoverTrackingView(onHover: action, onMouseDown: nil).allowsHitTesting(false))
  }
}

extension View {
  /// 鼠标悬停弹出中文文字说明气泡（delay = 0 为即时，传正数如 1.2 为停留 1.2 秒未点击再显示）
  func instantTooltip(_ text: String, placement: TooltipPlacement = .bottomTrailing, delay: TimeInterval = 0) -> some View {
    modifier(InstantTooltipModifier(text: text, placement: placement, delay: delay))
  }
}

/// 「工具 Claude / agy / Codex 分段 + 账号下拉」一行（T59 抽出来，「交给 AI 处理」和收件面板共用）。
/// 账号下拉的菜单项由调用方给，每项用 `.tag(账号标识)`；showsAccount 为 false 时只显示工具分段。
struct ToolAccountBar<Accounts: View>: View {
  let tools: [(id: String, name: String)]
  @Binding var tool: String
  @Binding var account: String
  var showsAccount = true
  @ViewBuilder var accounts: () -> Accounts

  var body: some View {
    HStack(spacing: 12) {
      HStack(spacing: 6) {
        Text("工具").font(.caption.weight(.medium)).foregroundStyle(.secondary)
        Picker("", selection: $tool) {
          ForEach(tools, id: \.id) { Text($0.name).tag($0.id) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .frame(width: 210)
      }

      if showsAccount {
        HStack(spacing: 6) {
          Text("账号").font(.caption.weight(.medium)).foregroundStyle(.secondary)
          Picker("", selection: $account, content: accounts)
            .labelsHidden()
            .frame(maxWidth: .infinity, alignment: .leading)
        }
      } else {
        Spacer()
      }
    }
  }
}
