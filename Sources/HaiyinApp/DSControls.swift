import SwiftUI

// MARK: - 统一极简基础控件规范（T239：Antigravity / Linear 黑白极简风）

/// 按钮视觉变体：
/// - `primary`：黑白极简反色主按钮（浅色深炭黑底白字，暗夜纯白底深炭黑字）
/// - `secondary`：扁平细边框次按钮（DS.surface 底 + DS.border 1px 描边，无硬阴影）
/// - `ghost`：轻交互无框按钮（hover 显 DS.hoverFill）
enum DSButtonVariant: String, CaseIterable, Equatable, Hashable {
  case primary
  case secondary
  case ghost
}

/// 按钮规范两档尺寸：
/// - `regular`：弹窗主操作与页面主动作（高 32pt、字号 12.5pt、圆角 8pt、水平内边距 14pt）
/// - `compact`：卡片内操作与工具栏（高 28pt、字号 12pt、圆角 7pt、水平内边距 10pt）
enum DSButtonSize: String, CaseIterable, Equatable, Hashable {
  case regular
  case compact
}

/// 基础控件纯尺寸策略（零 GUI 依赖，供视图与单测共用）
struct DSControlMetrics: Equatable {
  var height: CGFloat
  var fontSize: CGFloat
  var cornerRadius: CGFloat
  var horizontalPadding: CGFloat
  var iconOnlySize: CGFloat

  static func button(_ size: DSButtonSize) -> DSControlMetrics {
    switch size {
    case .regular:
      return DSControlMetrics(
        height: 32,
        fontSize: 12.5,
        cornerRadius: 8,
        horizontalPadding: 14,
        iconOnlySize: 32
      )
    case .compact:
      return DSControlMetrics(
        height: 28,
        fontSize: 12,
        cornerRadius: 7,
        horizontalPadding: 10,
        iconOnlySize: 28
      )
    }
  }

  /// 分段控件尺寸策略
  struct Segmented: Equatable {
    var containerHeight: CGFloat = 30
    var containerCornerRadius: CGFloat = 8
    var containerInset: CGFloat = 3
    var segmentCornerRadius: CGFloat = 6
    var fontSize: CGFloat = 12
    var compactHorizontalPadding: CGFloat = 11

    var segmentHeight: CGFloat {
      containerHeight - containerInset * 2
    }
  }

  static let segmented = Segmented()
}

/// 统一黑白极简按钮样式，替代原生 `.bordered` / `.borderedProminent`
struct DSButtonStyle: ButtonStyle {
  var variant: DSButtonVariant
  var size: DSButtonSize
  var iconOnly: Bool
  var fullWidth: Bool

  init(
    _ variant: DSButtonVariant = .secondary,
    size: DSButtonSize = .regular,
    iconOnly: Bool = false,
    fullWidth: Bool = false
  ) {
    self.variant = variant
    self.size = size
    self.iconOnly = iconOnly
    self.fullWidth = fullWidth
  }

  func makeBody(configuration: Configuration) -> some View {
    DSButtonBody(
      configuration: configuration,
      variant: variant,
      size: size,
      iconOnly: iconOnly,
      fullWidth: fullWidth
    )
  }
}

private struct DSButtonBody: View {
  let configuration: ButtonStyle.Configuration
  let variant: DSButtonVariant
  let size: DSButtonSize
  let iconOnly: Bool
  let fullWidth: Bool

  @Environment(\.isEnabled) private var isEnabled
  @State private var hovering = false

  private var metrics: DSControlMetrics {
    DSControlMetrics.button(size)
  }

  private var shape: RoundedRectangle {
    RoundedRectangle(cornerRadius: metrics.cornerRadius, style: .continuous)
  }

  private var backgroundColor: Color {
    let active = isEnabled && (hovering || configuration.isPressed)
    switch variant {
    case .primary:
      return active ? DS.primaryActionHoverBg : DS.primaryActionBg
    case .secondary:
      return active ? DS.hoverFill : DS.surface
    case .ghost:
      return active ? DS.hoverFill : .clear
    }
  }

  private var foregroundColor: Color {
    switch variant {
    case .primary:
      return DS.primaryActionFg
    case .secondary:
      return .primary
    case .ghost:
      return (isEnabled && (hovering || configuration.isPressed)) ? .primary : .secondary
    }
  }

  private var borderColor: Color {
    switch variant {
    case .primary, .ghost:
      return .clear
    case .secondary:
      return (isEnabled && (hovering || configuration.isPressed)) ? DS.borderStrong : DS.border
    }
  }

  var body: some View {
    configuration.label
      .font(.system(size: metrics.fontSize, weight: variant == .primary ? .semibold : .medium))
      .foregroundStyle(foregroundColor)
      .lineLimit(1)
      .padding(.horizontal, iconOnly ? 0 : metrics.horizontalPadding)
      .frame(
        minWidth: iconOnly ? metrics.iconOnlySize : nil,
        maxWidth: iconOnly ? metrics.iconOnlySize : (fullWidth ? .infinity : nil),
        minHeight: iconOnly ? metrics.iconOnlySize : metrics.height,
        maxHeight: iconOnly ? metrics.iconOnlySize : metrics.height
      )
      .background(shape.fill(backgroundColor))
      .overlay(shape.strokeBorder(borderColor, lineWidth: variant == .secondary ? 1 : 0))
      .contentShape(shape)
      .opacity(isEnabled ? (configuration.isPressed ? 0.88 : 1) : 0.45)
      .animation(.easeOut(duration: 0.12), value: hovering)
      .animation(.easeOut(duration: 0.08), value: configuration.isPressed)
      .onHover { hovering = $0 }
  }
}

extension ButtonStyle where Self == DSButtonStyle {
  static func ds(
    _ variant: DSButtonVariant = .secondary,
    size: DSButtonSize = .regular,
    iconOnly: Bool = false,
    fullWidth: Bool = false
  ) -> DSButtonStyle {
    DSButtonStyle(variant, size: size, iconOnly: iconOnly, fullWidth: fullWidth)
  }
}

/// 统一极简分段控件，替代原生 `.pickerStyle(.segmented)`
struct DSSegmentedControl<Option: Hashable & Identifiable>: View {
  let options: [Option]
  @Binding var selection: Option
  var fillWidth: Bool = false
  let label: (Option) -> String

  @State private var hoveredID: Option.ID?

  private let metrics = DSControlMetrics.segmented

  var body: some View {
    let outerShape = RoundedRectangle(cornerRadius: metrics.containerCornerRadius, style: .continuous)
    let thumbShape = RoundedRectangle(cornerRadius: metrics.segmentCornerRadius, style: .continuous)

    HStack(spacing: 2) {
      ForEach(options) { option in
        let isSelected = selection == option
        let isHovered = hoveredID == option.id
        Button {
          if selection != option {
            withAnimation(.easeInOut(duration: 0.15)) {
              selection = option
            }
          }
        } label: {
          Text(label(option))
            .font(.system(size: metrics.fontSize, weight: isSelected ? .semibold : .medium))
            .foregroundStyle(isSelected ? .primary : (isHovered ? .primary : .secondary))
            .lineLimit(1)
            .padding(.horizontal, fillWidth ? 8 : metrics.compactHorizontalPadding)
            .frame(maxWidth: fillWidth ? .infinity : nil, maxHeight: .infinity)
            .background {
              if isSelected {
                thumbShape
                  .fill(DS.surface)
                  .overlay(thumbShape.strokeBorder(DS.border, lineWidth: 0.75))
                  .shadow(color: DS.shadow, radius: 2, y: 0.5)
              } else if isHovered {
                thumbShape
                  .fill(DS.hoverFill)
              }
            }
            .contentShape(thumbShape)
        }
        .buttonStyle(.plain)
        .onHover { inside in
          hoveredID = inside ? option.id : (hoveredID == option.id ? nil : hoveredID)
        }
      }
    }
    .padding(metrics.containerInset)
    .frame(height: metrics.containerHeight)
    .frame(maxWidth: fillWidth ? .infinity : nil)
    .background(outerShape.fill(DS.subtleFill))
    .overlay(outerShape.strokeBorder(DS.border.opacity(0.6), lineWidth: 0.5))
  }
}
