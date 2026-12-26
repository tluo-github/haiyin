import HaiyinCore
import SwiftUI

// 会话页与「AI 讨论」群聊页共用的视觉组件与布局规范（T23）：
// 统一三栏居中尺寸、T20 角色配色头像 + 工具角标、圆角消息卡片、时间分隔与右侧信息栏基础元素。

enum ChatLayout {
  /// 左侧列表栏默认宽度（收窄到 ~240–250pt，让大屏阅读列视觉居中）
  static let sidebarMinWidth: CGFloat = 224
  static let sidebarIdealWidth: CGFloat = 248
  static let sidebarMaxWidth: CGFloat = 320
  /// 左侧会话行相对工作区标题的左缩进：让会话头像中心（缩进 + 行内 leading 8 + 头像半宽 10）
  /// 对齐到工作区图标中心（ProjectHeaderRow：leading 2 + chevron 12 + spacing 3 + 图标半宽 9 = 26pt）→ 26 - 18 = 8pt
  static let sidebarRowIndent: CGFloat = 8

  /// 中间对话阅读列左右各留 32pt 边距，自适应占满中间区域，上限 960pt
  static let readingHorizontalMargin: CGFloat = 32
  static let readingMaxWidthCap: CGFloat = 960
  static let readingMaxWidth: CGFloat = readingMaxWidthCap

  /// 按中间区域可用宽度计算阅读列实际宽度（减去左右各 32pt 边距，不超过上限）
  static func readingWidth(for availableWidth: CGFloat, cap: CGFloat = readingMaxWidthCap) -> CGFloat {
    guard availableWidth.isFinite, availableWidth > 0 else { return cap }
    let inner = max(0, availableWidth - readingHorizontalMargin * 2)
    return min(inner, cap)
  }

  /// 用户气泡最大宽度：阅读列的 85%
  static let userBubbleWidthRatio: CGFloat = 0.85
  static func userBubbleMaxWidth(for readingWidth: CGFloat) -> CGFloat {
    max(0, readingWidth * userBubbleWidthRatio)
  }

  /// 会话、群聊、作战地图共用的右侧信息栏宽度
  static let inspectorWidth: CGFloat = 300

  /// 成员信息卡沿用右侧信息栏宽度，切换内容时保持等宽
  static let memberCardWidth = inspectorWidth

  /// 统一消息正文字号与卡片圆角
  static let messageFontSize: CGFloat = 13.8
  static let cardCornerRadius: CGFloat = 12
  static let userBubbleCornerRadius: CGFloat = 14
}

/// 会话和群聊共用分栏。只保存手动拖出的宽度，窗口变窄时临时让出空间。
struct ChatPreviewLayout<Chat: View, Preview: View, Inspector: View>: View {
  let preview: PreviewTarget?
  let inspectorOpen: Bool
  var inspectorWidth: Binding<Double>? = nil
  var inspectorMin: CGFloat = 260
  @ViewBuilder let chat: () -> Chat
  @ViewBuilder let pane: (PreviewTarget) -> Preview
  @ViewBuilder let inspector: () -> Inspector

  @AppStorage("chatPreviewWidth") private var savedWidth: Double = 0
  @GestureState private var drag: CGFloat = 0
  @GestureState private var inspectorDrag: CGFloat = 0
  private let chatMin: CGFloat = 420
  private let previewMin: CGFloat = 380

  var body: some View {
    GeometryReader { geo in
      let splitMin = chatMin + 1 + previewMin
      let inspectorLimit = max(inspectorMin, geo.size.width - 1 - (preview == nil ? chatMin : splitMin))
      let base = min(inspectorLimit, max(inspectorMin, inspectorWidth?.wrappedValue ?? ChatLayout.inspectorWidth))
      let inspectorSpace = inspectorWidth == nil ? ChatLayout.inspectorWidth + 1
        : min(inspectorLimit, max(inspectorMin, base - inspectorDrag)) + 1
      let showInspector = inspectorOpen && (preview == nil || geo.size.width >= splitMin + inspectorSpace)
      let available = geo.size.width - (showInspector ? inspectorSpace : 0)
      let stacked = preview != nil && available < splitMin
      let layout = stacked ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
      let contentWidth = available - 1
      let limit = max(previewMin, contentWidth - chatMin)
      let initial = savedWidth > 0 ? CGFloat(savedWidth) : contentWidth / 2
      let width = min(limit, max(previewMin, initial))
      HStack(spacing: 0) {
        layout {
          chat()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
          if let preview {
            if stacked {
              Rectangle().fill(DS.divider).frame(height: 1)
            } else {
              divider(width: width, limit: limit)
                .zIndex(1)
            }
            pane(preview)
              .frame(width: stacked ? available : min(limit, max(previewMin, width - drag)),
                     height: stacked ? (geo.size.height - 1) / 2 : nil)
              .clipped()
          }
        }
        .frame(width: available, height: geo.size.height)

        if showInspector {
          if let inspectorWidth {
            resizeHandle
              .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .updating($inspectorDrag) { value, offset, _ in offset = value.translation.width }
                .onEnded { value in
                  inspectorWidth.wrappedValue = min(inspectorLimit, max(inspectorMin, base - value.translation.width))
                })
              .frame(width: 1).zIndex(1)
          } else {
            Rectangle().fill(DS.divider).frame(width: 1)
          }
          inspector()
            .frame(width: inspectorSpace - 1)
            .frame(maxHeight: .infinity)
        }
      }
    }
  }

  private var resizeHandle: some View {
    Rectangle().fill(DS.divider)
      .frame(width: 1)
      .padding(.horizontal, 4)
      .contentShape(Rectangle())
      .onHover { inside in
        if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
      }
  }

  private func divider(width: CGFloat, limit: CGFloat) -> some View {
    resizeHandle
      .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
        .updating($drag) { value, offset, _ in offset = value.translation.width }
        .onEnded { value in
          savedWidth = Double(min(limit, max(previewMin, width - value.translation.width)))
        })
      .frame(width: 1)
  }
}

// MARK: - T20 角色配色头像与标签（会话左栏 / 顶栏 / 对话卡片 / 群聊 / 右侧栏 100% 统一）

struct MemberVisual {
  var symbol: String
  var tint: Color
  /// 头像右下角的工具小图标（nil 不画）
  var badge: String? = nil
  var badgeHelp: String? = nil

  /// 工具对应的 SF Symbol（Claude / agy / Codex）
  static func toolSymbol(_ tool: String) -> String? {
    switch tool.lowercased() {
    case "claude": "brain.head.profile"
    case "agy": "sparkles"
    case "codex": "chevron.left.forwardslash.chevron.right"
    case "opencode": "terminal"
    default: nil
    }
  }

  /// 工具展示名称
  static func toolName(_ tool: String) -> String? {
    switch tool.lowercased() {
    case "claude": "Claude"
    case "agy": "agy"
    case "codex": "Codex"
    case "opencode": "OpenCode"
    default: nil
    }
  }

  /// 没有身份时按工具上色；认不出的工具用中性灰
  static func toolTint(_ tool: String) -> Color {
    switch tool.lowercased() {
    case "claude": DS.toolClaude
    case "codex": DS.toolCodex
    case "opencode": Color.accentColor
    case "agy": DS.toolAgy
    default: DS.roleNone
    }
  }

  /// 角色语义色（优先读 RoleStore / PresetStore 自定义颜色，映射到双主题自适应色盘）
  static func roleTint(_ role: CollabRole) -> Color {
    if role == .none { return DS.roleNone }
    if let preset = PresetStore.shared.preset(id: role.rawValue) {
      return preset.tint
    }
    if let record = RoleStore.get(id: role.rawValue),
       let parsed = RoleColor(rawValue: RoleColor.normalize(record.color)) {
      return parsed.tint
    }
    switch role {
    case .brain: return DS.roleBrain
    case .worker: return DS.roleWorker
    case .qa: return DS.roleQA
    default: return RoleStore.isBrain(role) ? DS.roleBrain : DS.roleWorker
    }
  }

  /// 角色中文标签（优先读 RoleStore / PresetStore 自定义名称）
  static func roleLabel(_ role: CollabRole) -> String? {
    guard role != .none else { return nil }
    if let name = PresetStore.shared.preset(id: role.rawValue)?.name, !name.isEmpty {
      return name
    }
    return RoleStore.displayLabel(for: role)
  }

  /// 按协作角色 + 工具生成统一视觉配置
  static func forRole(_ role: CollabRole, tool: String) -> MemberVisual {
    let badge = toolSymbol(tool)
    let help = toolName(tool)
    let tint = roleTint(role)
    switch role {
    case .brain:
      return MemberVisual(symbol: "brain", tint: tint, badge: badge, badgeHelp: help)
    case .worker:
      return MemberVisual(symbol: "hammer.fill", tint: tint, badge: badge, badgeHelp: help)
    case .qa:
      return MemberVisual(symbol: role.icon, tint: tint, badge: badge, badgeHelp: help)
    case .none:
      // 普通会话（无协作身份）：按工具上色直接画工具图标，不重复挂右下角小图标（12-14 起不再一律灰）
      return MemberVisual(symbol: badge ?? "terminal", tint: toolTint(tool), badgeHelp: help)
    default:
      let isBrain = PresetStore.shared.preset(id: role.rawValue)?.isBrain ?? RoleStore.isBrain(role)
      let sym = isBrain ? "brain" : role.icon
      return MemberVisual(symbol: sym, tint: tint, badge: badge, badgeHelp: help)
    }
  }

  /// 判断一个会话行的协作角色（多 AI 协作模式关闭或未设置角色时视为 .none）
  static func collabRole(for row: AgentRow, multiCollab: Bool) -> CollabRole {
    guard multiCollab, let r = row.conf?.role, !r.isEmpty else { return .none }
    return CollabRole(rawValue: r) ?? .none
  }

  /// 为会话页的 AgentRow 生成统一 T20 头像视觉
  static func forAgentRow(_ row: AgentRow, multiCollab: Bool) -> MemberVisual {
    forRole(collabRole(for: row, multiCollab: multiCollab), tool: row.tool)
  }
}

/// 统一成员头像：角色色圆角方底 + 角色图标 + 右下角工具小角标
struct MemberAvatar: View {
  var visual: MemberVisual
  var size: CGFloat

  var body: some View {
    IconTile(symbol: visual.symbol, color: visual.tint, size: size)
      .overlay(alignment: .bottomTrailing) {
        if let badge = visual.badge {
          let d = max(12, size * 0.50)
          Circle()
            .fill(DS.elevated)
            .frame(width: d, height: d)
            .overlay(
              Image(systemName: badge)
                .font(.system(size: d * 0.56, weight: .bold))
                .foregroundStyle(.secondary)
            )
            .overlay(Circle().strokeBorder(DS.borderStrong, lineWidth: 0.75))
            .offset(x: d * 0.26, y: d * 0.26)
        }
      }
      .help(visual.badgeHelp ?? "")
  }
}

/// 角色小标签：极淡低饱和轻胶囊（不与左栏行标题和状态点抢眼）
struct RoleTag: View {
  var label: String
  var tint: Color

  var body: some View {
    Text(label)
      .font(.system(size: 9.5, weight: .medium))
      .foregroundStyle(tint.opacity(0.85))
      .padding(.horizontal, 5)
      .padding(.vertical, 1)
      .background(Capsule().fill(tint.opacity(0.08)))
      .overlay(Capsule().strokeBorder(tint.opacity(0.22), lineWidth: 0.6))
  }
}

/// 群聊消息里的所属项目小标签（支持工作区语义色，双主题自适应）
struct ProjectTag: View {
  var label: String
  var tint: Color? = nil

  var body: some View {
    Text(label)
      .font(.system(size: 10, weight: .medium))
      .foregroundStyle(tint ?? Color.secondary)
      .lineLimit(1)
      .padding(.horizontal, 6)
      .padding(.vertical, 1)
      .background(Capsule().fill(tint.map { $0.opacity(0.12) } ?? DS.subtleFill))
      .overlay(Capsule().strokeBorder(tint.map { $0.opacity(0.32) } ?? DS.borderStrong, lineWidth: 0.75))
      .help("所属项目：\(label)")
  }
}

/// 状态：小圆点 + 英文状态（橙 working / 蓝 waiting / 红 error / 绿 done / 灰 idle、off）
struct StateIndicator: View {
  var state: AgentState
  var detail: String? = nil

  var body: some View {
    HStack(spacing: 4) {
      if state == .working {
        ProgressView().controlSize(.mini).scaleEffect(0.65)
      } else {
        Circle()
          .fill(state.color)
          .frame(width: 6, height: 6)
      }
      Text(state.label)
        .font(.system(size: 10.5, weight: state == .error || state == .waiting || state == .working ? .semibold : .regular))
        .foregroundStyle(state == .idle || state == .missing || state == .unknown ? Color.secondary : state.color)
      if let detail, !detail.isEmpty {
        Text("· \(detail)")
          .font(.system(size: 10))
          .foregroundStyle(state.color)
          .lineLimit(1)
          .truncationMode(.tail)
      }
    }
  }
}

// MARK: - 聊天时间与分隔

/// 聊天里的时间写法：今天只写时分，昨天写「昨天」，更早写月日
enum ChatTime {
  static func short(_ d: Date) -> String {
    let cal = Calendar.current
    if cal.isDateInToday(d) { return d.formatted(date: .omitted, time: .shortened) }
    if cal.isDateInYesterday(d) { return "昨天" }
    return d.formatted(.dateTime.month(.defaultDigits).day())
  }

  static func long(_ d: Date) -> String {
    let cal = Calendar.current
    let time = d.formatted(date: .omitted, time: .shortened)
    if cal.isDateInToday(d) { return time }
    if cal.isDateInYesterday(d) { return "昨天 " + time }
    return d.formatted(.dateTime.month(.defaultDigits).day()) + " " + time
  }

  static func clock(_ d: Date) -> String {
    d.formatted(date: .omitted, time: .shortened)
  }
}

/// 居中时间分隔（第一条或与上一条间隔 ≥ 5 分钟显示）
struct TimeSeparator: View {
  var text: String

  var body: some View {
    HStack {
      Spacer()
      Text(text)
        .font(.system(size: 10.5).monospacedDigit())
        .foregroundStyle(.tertiary)
        .wallpaperPlate()
        .padding(.horizontal, 8)
        .padding(.vertical, 2)
      Spacer()
    }
    .padding(.top, 2)
  }
}

// MARK: - 统一消息卡片底板

struct ChatMessageCardModifier: ViewModifier {
  var highlighted: Bool = false

  func body(content: Content) -> some View {
    content
      .padding(.horizontal, 14)
      .padding(.vertical, 11)
      // 设了背景图时是卡片那一档材质
      .wallpaperGlass(.card, solid: DS.surface,
                      in: RoundedRectangle(cornerRadius: ChatLayout.cardCornerRadius, style: .continuous))
      .overlay(
        RoundedRectangle(cornerRadius: ChatLayout.cardCornerRadius, style: .continuous)
          .strokeBorder(highlighted ? Color.accentColor.opacity(0.65) : DS.border, lineWidth: highlighted ? 1.5 : 1)
      )
      .shadow(color: DS.shadow, radius: 3, y: 1)
  }
}

extension View {
  /// 会话与群聊消息共用的圆角消息卡片
  func chatMessageCard(highlighted: Bool = false) -> some View {
    modifier(ChatMessageCardModifier(highlighted: highlighted))
  }
}

// MARK: - 右侧信息栏统一控件

/// 顶栏右上角：一键收起/展开右侧信息栏按钮
struct InspectorToggleButton: View {
  @Binding var isOpen: Bool
  @State private var hover = false

  var body: some View {
    Button {
      withAnimation(.easeInOut(duration: 0.16)) { isOpen.toggle() }
    } label: {
      Image(systemName: "sidebar.right")
        .font(.system(size: 12.5, weight: .medium))
        .foregroundStyle(isOpen ? Color.accentColor : (hover ? .primary : .secondary))
        .frame(width: 26, height: 26)
        .background(
          RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(isOpen ? Color.accentColor.opacity(0.11) : (hover ? DS.hoverFill : Color.clear))
        )
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { hover = $0 }
    .instantTooltip(isOpen ? "收起右侧信息栏" : "展开右侧信息栏", placement: .bottomTrailing)
  }
}

/// 右侧信息栏小节标题（带可选计数）
struct InspectorSectionHeader: View {
  var title: String
  var count: Int? = nil

  var body: some View {
    HStack(spacing: 6) {
      Text(title)
        .font(.system(size: 11.5, weight: .semibold))
        .foregroundStyle(.secondary)
      if let count {
        Text("\(count)")
          .font(.system(size: 10.5, weight: .medium).monospacedDigit())
          .foregroundStyle(.tertiary)
          .padding(.horizontal, 5)
          .padding(.vertical, 0.5)
          .background(Capsule().fill(DS.subtleFill))
      }
      Spacer(minLength: 4)
    }
  }
}

/// 右侧信息栏键值对行（紧凑对齐）
struct InspectorInfoRow<Value: View>: View {
  var label: String
  @ViewBuilder var value: () -> Value

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 8) {
      Text(label)
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .frame(width: 48, alignment: .leading)
      value()
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
  }
}

// MARK: - 长文正文缓存与加载菊花（T26）

/// 长消息正文（群文件夹里的 `<seq>.md`）的进程内缓存：按「路径 + 修改时间 + 大小」认文件，
/// 没变就直接用上次读到的正文，不在每次刷新、每次重绘时重新读盘。线程安全，只在后台线程调用。
final class ChatBodyCache: @unchecked Sendable {
  static let shared = ChatBodyCache()

  private let lock = NSLock()
  private var store: [String: (stamp: String, text: String)] = [:]

  /// 等价于 `ChatStore.fullText(of:)`，只是正文文件没变时不再读盘
  func fullText(of message: ChatMessage) -> String {
    guard let rel = message.file, !rel.isEmpty else { return message.text }
    let path = Self.absolutePath(rel)
    guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else { return message.text }
    let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
    let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
    let stamp = "\(mtime)|\(size)"
    lock.lock()
    if let hit = store[path], hit.stamp == stamp {
      lock.unlock()
      return hit.text
    }
    lock.unlock()
    guard let body = try? String(contentsOfFile: path, encoding: .utf8), !body.isEmpty else { return message.text }
    lock.lock()
    store[path] = (stamp, body)
    lock.unlock()
    return body
  }

  /// 新旧两种写法都认（T47：新的相对文稿目录，旧的相对 ~/.haiyin/，迁移后经软链接也能打开）
  static func absolutePath(_ rel: String) -> String {
    ChatStore.bodyFilePath(rel)
  }
}

/// 居中加载菊花：群聊首次打开 / 切群时显示，确认真为空才换成空态（不再先闪「没有记录」）
struct ChatLoadingView: View {
  var text = "正在加载记录…"

  var body: some View {
    VStack(spacing: 10) {
      ProgressView()
        .controlSize(.regular)
      Text(text)
        .font(.system(size: 12))
        .foregroundStyle(.secondary)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }
}

// MARK: - 会话与群聊共用的滚动置底状态机（T91）

/// 从 SwiftUI ScrollGeometry 提取的视口几何快照，便于做纯逻辑判断与单元测试。
struct ScrollViewportMetrics: Equatable {
  var minY: CGFloat = 0
  var maxY: CGFloat = 0
  var contentHeight: CGFloat = 0
  var viewportHeight: CGFloat = 0

  var distanceFromBottom: CGFloat { max(0, contentHeight - maxY) }
  var isNearBottom: Bool { contentHeight <= viewportHeight + 24 || distanceFromBottom <= 36 }
  var isNearTop: Bool { minY <= 16 }
  var canScroll: Bool { contentHeight > viewportHeight + 8 }
}

/// 区分「内容/高度异步定型导致离底」与「用户主动往上翻看历史」：
/// - 打开长会话或群聊时默认贴底（`pinnedToBottom = true`），在 LazyVStack 分步量出真实高度时持续追底；
/// - 用户一旦向上滚离底部，立刻交出控制权（`pinnedToBottom = false`），后续来新消息绝不把用户拽下去；
/// - 用户滑回最底部后自动恢复贴底，新消息继续跟滚。
struct ChatScrollPinState: Equatable {
  enum GeometryAction: Equatable {
    case none
    case scrollToBottom
  }

  var pinnedToBottom: Bool = true
  var initialSettled: Bool = false
  var userInteracting: Bool = false
  var lastMetrics: ScrollViewportMetrics? = nil
  /// 离底状态下末尾来了新消息（非历史补加载），用于显示右下角「↓ 新消息」浮标
  var hasUnreadTail: Bool = false

  mutating func resetForNewConversation() {
    pinnedToBottom = true
    initialSettled = false
    userInteracting = false
    lastMetrics = nil
    hasUnreadTail = false
  }

  /// 点击跳转历史消息或加载更早记录时，主动解除贴底，避免把视图拉回底部
  mutating func detachForManualNavigation() {
    pinnedToBottom = false
    initialSettled = true
  }

  /// 点击「↓ 新消息」或自己刚发新消息时，恢复贴底并清零未读提示
  mutating func jumpToBottom() {
    pinnedToBottom = true
    hasUnreadTail = false
  }

  /// 同步用户的手动滚动阶段（拖拽、触控板/滚轮滑动、惯性滑行）
  mutating func updateScrollPhase(isUserDriven: Bool) {
    userInteracting = isUserDriven
    if isUserDriven, let m = lastMetrics {
      if m.isNearBottom {
        pinnedToBottom = true
        hasUnreadTail = false
      } else {
        pinnedToBottom = false
        initialSettled = true
      }
    }
  }

  /// 每次 ScrollGeometry 变化时更新贴底状态，并返回是否需要补一次置底滚动
  mutating func updateGeometry(_ metrics: ScrollViewportMetrics, suppressAutoScroll: Bool = false) -> GeometryAction {
    let prev = lastMetrics
    lastMetrics = metrics

    if userInteracting {
      if metrics.isNearBottom {
        pinnedToBottom = true
        hasUnreadTail = false
      } else {
        pinnedToBottom = false
        initialSettled = true
      }
      return .none
    }

    let sizeChanged: Bool = {
      guard let prev else { return true }
      return abs(metrics.contentHeight - prev.contentHeight) > 1
        || abs(metrics.viewportHeight - prev.viewportHeight) > 1
    }()
    // 只有上一帧本身稳态贴底（非折叠越界钳制、非追底途中）且本帧尺寸未变时，minY 突然减小才视为无 scrollPhase 的滚轮/键盘上翻
    let scrolledUpManually: Bool = {
      guard let prev, !sizeChanged else { return false }
      guard prev.isNearBottom, prev.maxY <= prev.contentHeight + 1 else { return false }
      return metrics.minY < prev.minY - 2
    }()

    if scrolledUpManually && !metrics.isNearBottom {
      pinnedToBottom = false
      initialSettled = true
      return .none
    }

    if metrics.isNearBottom {
      if !pinnedToBottom && !sizeChanged {
        pinnedToBottom = true
      }
      if pinnedToBottom || !metrics.canScroll {
        hasUnreadTail = false
      }
      if pinnedToBottom && !suppressAutoScroll && metrics.canScroll && metrics.distanceFromBottom > 4 {
        return .scrollToBottom
      }
      return .none
    }

    // 当前不在底部且不是用户往上滚：处于贴底态时说明内容高度异步增长或布局修正，立刻追底
    if pinnedToBottom && !suppressAutoScroll {
      return .scrollToBottom
    }
    return .none
  }

  /// 新消息到来或末条消息增长时是否应该跟着滚到底
  func shouldScrollOnTailChange(isFirstContent: Bool, loadingEarlier: Bool) -> Bool {
    if loadingEarlier { return false }
    return isFirstContent || pinnedToBottom
  }

  /// 处理末尾消息新增或增长：贴底态（或首屏内容）返回 true 追底并清未读；离底态返回 false 并点亮 `hasUnreadTail`
  mutating func noteTailChange(isFirstContent: Bool, loadingEarlier: Bool) -> Bool {
    if loadingEarlier { return false }
    if isFirstContent || pinnedToBottom {
      hasUnreadTail = false
      return true
    }
    hasUnreadTail = true
    return false
  }
}

/// 单会话非懒加载 VStack 的尾部渲染窗口：默认只渲染尾部最近若干条，上翻到顶时先扩展本地窗口，再触发磁盘分页。
struct ChatTimelineWindow: Equatable {
  static let defaultPageSize = 60

  var visibleLimit: Int = defaultPageSize

  func sliceRange(totalCount: Int) -> Range<Int> {
    guard totalCount > 0 else { return 0..<0 }
    let limit = max(0, visibleLimit)
    return max(0, totalCount - limit)..<totalCount
  }

  func hasHiddenLocalEarlier(totalCount: Int) -> Bool {
    totalCount > visibleLimit
  }

  /// 若本地还有未展示的更早消息，则增加 `visibleLimit`（上限 `totalCount`）并返回 `true`；否则返回 `false` 交由磁盘加载。
  mutating func expandLocalEarlier(totalCount: Int, step: Int = defaultPageSize) -> Bool {
    guard hasHiddenLocalEarlier(totalCount: totalCount) else { return false }
    visibleLimit = min(totalCount, visibleLimit + max(1, step))
    return true
  }
}
