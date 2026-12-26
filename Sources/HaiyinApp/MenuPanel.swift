import AppKit
import HaiyinCore
import SwiftUI

/// 菜单栏图标点开的面板：顶部状态 → 等你拍板 → 在线会话（最多 8 条）→ 工作区 → 底部一行操作
struct MenuPanel: View {
  @Environment(Haiyin.self) private var desk
  @Environment(Collab.self) private var collab
  @Environment(\.openWindow) private var openWindow
  @State private var configStore = ConfigStore.shared

  private var chats: ChatThreadsModel { ChatThreadsModel.shared }
  private var multiCollab: Bool { configStore.config.multiAgentCollab }
  private var pendingAsks: [HaiyinAsk] { chats.pendingAsks }

  /// 在线会话：只列 working / waiting / error，排序沿用 AgentRow.sidebarOrder
  private var onlineRows: [AgentRow] {
    collab.rows
      .filter { $0.state == .working || $0.state == .waiting || $0.state == .error }
      .sorted(by: AgentRow.sidebarOrder)
  }

  private var workingCount: Int { onlineRows.filter { $0.state == .working }.count }
  private var waitingCount: Int { onlineRows.filter { $0.state == .waiting }.count }
  private var errorCount: Int { onlineRows.filter { $0.state == .error }.count }

  private var statusSummary: String {
    var parts: [String] = []
    if workingCount > 0 { parts.append("\(workingCount) working") }
    if waitingCount > 0 { parts.append("\(waitingCount) waiting") }
    if errorCount > 0 { parts.append("\(errorCount) error") }
    if !pendingAsks.isEmpty { parts.append("\(pendingAsks.count) 等你拍板") }
    return parts.isEmpty ? "没有在跑的 AI" : parts.joined(separator: " · ")
  }

  private var statusDotColor: Color {
    if errorCount > 0 { return AgentState.error.color }
    if workingCount > 0 { return AgentState.working.color }
    if waitingCount > 0 { return AgentState.waiting.color }
    if !pendingAsks.isEmpty { return Color.accentColor }
    return Color.secondary.opacity(0.45)
  }

  /// 工作区顺序与会话页左栏一致：sidebarProjects 去掉 hiddenProjects，再按 projectOrder 排序
  private var orderedWorkspaces: [(name: String, project: HaiyinProject)] {
    let cfg = configStore.config
    let hidden = Set(cfg.hiddenProjects)
    let rawNames = cfg.sidebarProjects.filter { !hidden.contains($0) }
    let baseNames = rawNames.isEmpty
      ? cfg.workspaces.map(\.name).filter { !hidden.contains($0) }
      : rawNames
    let ordered = CollabLiveView.projectOrder(
      Array(Set(baseNames)),
      manual: cfg.sidebarOrder,
      displayName: { cfg.projectLabel($0) }
    )
    return ordered.map { name in
      if let ws = cfg.workspaces.first(where: {
        $0.name == name || URL(fileURLWithPath: $0.fullPath).lastPathComponent == name
      }) {
        return (name, ws)
      }
      return (name, HaiyinProject(name: name, path: collab.projectDirectory(for: name)))
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 11) {
      headerSection

      if !pendingAsks.isEmpty {
        divider
        asksSection
      }

      if !onlineRows.isEmpty {
        divider
        onlineSessionsSection
      }

      let workspaces = orderedWorkspaces
      if !workspaces.isEmpty {
        divider
        workspacesSection(workspaces)
      }

      divider
      footerSection
    }
    .padding(14)
    .frame(width: 340)
    .background(DS.surface)
    .onAppear {
      // 主窗口关着时面板打开也要主动拉一次最新状态与拍板
      Task {
        async let r1: () = collab.refresh()
        async let r2: () = ChatThreadsModel.shared.refresh(force: true)
        _ = await (r1, r2)
      }
    }
  }

  // MARK: - 1. 顶部状态

  private var headerSection: some View {
    HStack(spacing: 10) {
      Image(nsImage: Self.appIconImage)
        .resizable()
        .interpolation(.high)
        .frame(width: 30, height: 30)
      VStack(alignment: .leading, spacing: 1.5) {
        Text("海印")
          .font(.callout.weight(.semibold))
          .foregroundStyle(.primary)
        HStack(spacing: 5) {
          Circle()
            .fill(statusDotColor)
            .frame(width: 6, height: 6)
          Text(statusSummary)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.tail)
        }
      }
      Spacer(minLength: 0)
    }
  }

  // MARK: - 2. 等你拍板

  private var asksSection: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 5) {
        Image(systemName: "questionmark.bubble.fill")
          .font(.system(size: 11, weight: .semibold))
          .foregroundStyle(Color.accentColor)
        Text("等你拍板")
          .font(.caption.weight(.semibold))
          .foregroundStyle(.secondary)
        Text("\(pendingAsks.count)")
          .font(.system(size: 10, weight: .semibold).monospacedDigit())
          .foregroundStyle(Color.accentColor)
          .padding(.horizontal, 5.5)
          .padding(.vertical, 1)
          .background(Color.accentColor.opacity(0.13), in: Capsule())
        Spacer()
      }

      VStack(spacing: 3) {
        ForEach(pendingAsks) { ask in
          MenuAskRow(ask: ask) {
            desk.pane = .collab
            desk.showingNewChat = false
            desk.chatThread = nil
            desk.showingAsks = true
            open()
          }
        }
      }
    }
  }

  // MARK: - 3. 在线会话（最多 8 条）

  private var onlineSessionsSection: some View {
    let visible = Array(onlineRows.prefix(8))
    let total = onlineRows.count
    return VStack(alignment: .leading, spacing: 6) {
      HStack {
        Text("在线会话")
          .font(.caption.weight(.semibold))
          .foregroundStyle(.secondary)
        Spacer()
      }

      VStack(spacing: 3) {
        ForEach(visible) { row in
          MenuSessionRow(row: row, multiCollab: multiCollab) {
            desk.pane = .collab
            desk.showingNewChat = false
            desk.chatThread = nil
            desk.showingAsks = false
            collab.selected = row.id
            collab.sessionMemberCard = false
            open()
          }
        }

        if total > 8 {
          Button {
            desk.pane = .collab
            desk.showingNewChat = false
            desk.chatThread = nil
            desk.showingAsks = false
            open()
          } label: {
            HStack(spacing: 4) {
              Text("全部 \(total) 个")
                .font(.caption.weight(.medium))
                .foregroundStyle(Color.accentColor)
              Image(systemName: "chevron.right")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(Color.accentColor.opacity(0.8))
              Spacer()
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
        }
      }
    }
  }

  // MARK: - 4. 工作区

  private func workspacesSection(_ items: [(name: String, project: HaiyinProject)]) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      Text("工作区")
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)

      VStack(spacing: 6) {
        ForEach(items, id: \.name) { item in
          HStack(spacing: 7) {
            Image(systemName: item.project.icon ?? "folder.fill")
              .font(.system(size: 11.5, weight: .medium))
              .foregroundStyle(Color.named(item.project.color ?? "indigo"))
              .frame(width: 16, alignment: .center)
            Text(configStore.config.projectLabel(item.name))
              .font(.callout)
              .foregroundStyle(.primary)
              .lineLimit(1)
              .truncationMode(.tail)
            Spacer(minLength: 6)
            WorkspaceButtons(workspace: item.project, compact: true)
          }
        }
      }
    }
  }

  // MARK: - 5. 底部一行

  private var footerSection: some View {
    HStack(spacing: 10) {
      Button {
        let p = collab.focusedProject ?? collab.projects.first
        let dir = p.map { collab.projectDirectory(for: $0) }
          ?? configStore.config.workspaces.first?.fullPath
          ?? Paths.home
        desk.pane = .collab
        desk.openNewSession(project: p, path: dir)
        open()
      } label: {
        Label("新建 AI 会话", systemImage: "square.and.pencil")
      }
      .foregroundStyle(.primary)

      Button("打开海印") { open() }
        .foregroundStyle(.secondary)

      Spacer(minLength: 4)

      Button {
        openWindow(id: "drop")
        NSApp.activate()
      } label: {
        Image(systemName: "tray.and.arrow.down")
          .font(.system(size: 12))
          .frame(width: 22, height: 20)
          .contentShape(Rectangle())
      }
      .foregroundStyle(.secondary)
      .help("呼出拖拽区")

      Button("退出") { NSApp.terminate(nil) }
        .foregroundStyle(.secondary)
    }
    .buttonStyle(.borderless)
    .font(.caption)
  }

  private var divider: some View {
    Rectangle().fill(DS.divider).frame(height: 1)
  }

  private func open() {
    openWindow(id: "main")
    NSApp.activate()
  }

  /// App 图标：正式 .app 包直接读 NSApp.applicationIconImage；直接跑 swift build 产物时兜底读 app/icon_1024.png
  private static let appIconImage: NSImage = {
    if Bundle.main.bundlePath.hasSuffix(".app"), let icon = NSApp.applicationIconImage {
      return icon
    }
    let cwd = FileManager.default.currentDirectoryPath
    let candidates = [
      cwd + "/app/icon_1024.png",
      cwd + "/app/AppIcon.icns",
    ]
    for path in candidates {
      if let img = NSImage(contentsOfFile: path) {
        return img
      }
    }
    return NSApp.applicationIconImage ?? NSImage()
  }()
}

/// 面板「等你拍板」单行摘要
private struct MenuAskRow: View {
  var ask: HaiyinAsk
  var action: () -> Void
  @State private var hover = false

  private var summary: String {
    ask.question
      .components(separatedBy: .newlines)
      .map { $0.trimmingCharacters(in: .whitespaces) }
      .filter { !$0.isEmpty }
      .joined(separator: " ")
  }

  var body: some View {
    Button(action: action) {
      HStack(spacing: 7) {
        Circle()
          .fill(Color.accentColor)
          .frame(width: 5, height: 5)
        Text(summary)
          .font(.callout)
          .foregroundStyle(.primary)
          .lineLimit(1)
          .truncationMode(.tail)
        Spacer(minLength: 4)
        Image(systemName: "chevron.right")
          .font(.system(size: 9.5, weight: .semibold))
          .foregroundStyle(.tertiary)
      }
      .padding(.horizontal, 7)
      .padding(.vertical, 5)
      .background(
        RoundedRectangle(cornerRadius: 7, style: .continuous)
          .fill(hover ? DS.selectedFill : DS.subtleFill)
      )
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { hover = $0 }
  }
}

/// 面板「在线会话」单行：头像、会话标题、状态胶囊，以及可选步骤清单细进度条
private struct MenuSessionRow: View {
  var row: AgentRow
  var multiCollab: Bool
  var action: () -> Void
  @State private var hover = false

  var body: some View {
    let visual = MemberVisual.forAgentRow(row, multiCollab: multiCollab)
    Button(action: action) {
      VStack(alignment: .leading, spacing: 5) {
        HStack(spacing: 8) {
          MemberAvatar(visual: visual, size: 22)
          Text(row.title)
            .font(.callout)
            .foregroundStyle(.primary)
            .lineLimit(1)
            .truncationMode(.tail)
          Spacer(minLength: 4)
          statePill
            .fixedSize()
        }

        if let plan = row.session?.steps, plan.totalCount > 0 {
          StepProgressBar(progress: plan.progress, height: 2.5)
            .padding(.top, 2)
            .help("步骤进度 \(plan.summaryText)")
        }
      }
      .padding(.horizontal, 6)
      .padding(.vertical, 5)
      .background(
        RoundedRectangle(cornerRadius: 7, style: .continuous)
          .fill(hover ? DS.hoverFill : Color.clear)
      )
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { hover = $0 }
  }

  @ViewBuilder
  private var statePill: some View {
    switch row.state {
    case .working:
      HStack(spacing: 4) {
        ProgressView().controlSize(.mini).scaleEffect(0.68)
        Text("working")
          .font(.system(size: 10.5, weight: .medium))
          .foregroundStyle(AgentState.working.color)
      }
      .padding(.horizontal, 6)
      .padding(.vertical, 1.5)
      .background(Capsule().fill(AgentState.working.color.opacity(0.11)))
    case .waiting:
      HStack(spacing: 4) {
        Circle().fill(AgentState.waiting.color).frame(width: 5.5, height: 5.5)
        Text("waiting")
          .font(.system(size: 10.5, weight: .semibold))
          .foregroundStyle(AgentState.waiting.color)
      }
      .padding(.horizontal, 6)
      .padding(.vertical, 1.5)
      .background(Capsule().fill(AgentState.waiting.color.opacity(0.13)))
    case .error:
      HStack(spacing: 4) {
        Circle().fill(AgentState.error.color).frame(width: 5.5, height: 5.5)
        Text("error")
          .font(.system(size: 10.5, weight: .semibold))
          .foregroundStyle(AgentState.error.color)
      }
      .padding(.horizontal, 6)
      .padding(.vertical, 1.5)
      .background(Capsule().fill(AgentState.error.color.opacity(0.14)))
    default:
      EmptyView()
    }
  }
}

/// 悬浮拖拽区
struct DropPanel: View {
  @Environment(Haiyin.self) private var desk
  @Environment(\.dismissWindow) private var dismissWindow

  var body: some View {
    ZStack(alignment: .topTrailing) {
      DropZone(height: 116, compact: true) { desk.receive($0) }
        .padding(10)
      Button { dismissWindow(id: "drop") } label: {
        Image(systemName: "xmark.circle.fill").font(.system(size: 14))
      }
      .buttonStyle(.plain)
      .foregroundStyle(.secondary)
      .padding(16)
      .help("关掉拖拽区")
    }
    .frame(width: 230)
    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(DS.border, lineWidth: 1))
  }
}
