import HaiyinCore
import Foundation
import SwiftUI

extension Notification.Name {
  static let panoramaReload = Notification.Name("PanoramaReload")
}

/// 「全景」页的 6 个平级视图（T74 + T95 + T114）：任务（默认）/ 成果 / 完成时间线 / 协作时间线 / 脑图 / 消息队列
enum AssistantTab: String, CaseIterable, Identifiable {
  case tasks
  case results
  case done
  case collab
  case mindmap
  case mq

  static let storageKey = "panoramaTab"

  var id: String { rawValue }

  var title: String {
    switch self {
    case .tasks: "任务"
    case .results: "成果"
    case .done: "完成时间线"
    case .collab: "协作时间线"
    case .mindmap: "脑图"
    case .mq: "消息队列"
    }
  }

  var help: String {
    switch self {
    case .tasks: "按时间倒序一屏浏览已完成任务与发版卡片，支持今天 / 昨天 / 近 7 天 / 全部与自定义区间"
    case .results: "选定时间范围内完成的任务与三家本地 token 消耗"
    case .done: "选定时间范围内各项目什么时候完成了哪些任务（最多 31 天）"
    case .collab: "AI 之间派活、汇报、追问、未送达的往来记录（最多 31 天）"
    case .mindmap: "各项目进行中 / 待验收，点项目可同时展开多个项目的任务脑图"
    case .mq: "本地 MQ 队列积压、AI live 报到、消费者进度、清空死信与最近事件流"
    }
  }

  /// 「全部」只在任务页、成果页可选
  var allowsAll: Bool {
    self == .tasks || self == .results
  }

  /// 完成时间线与协作时间线最多 31 天，其余页不限
  var maxRangeDays: Int? {
    (self == .done || self == .collab) ? AssistantTimelineRange.timelineMaxDays : nil
  }
}

/// 全景进程内会话状态：本次运行期间切去会话/设置再切回全景时保留时间范围，重启 App 仍默认回到「今天」。
@MainActor @Observable
final class PanoramaSessionState {
  static let shared = PanoramaSessionState()
  var range: AssistantTimelineRange = .today
  let resultsStore = ResultsStore()
  private init() {}
}

/// 「全景」页：任务（默认）/ 成果 / 完成时间线 / 协作时间线 / 脑图 / 消息队列
struct AssistantView: View {
  @Environment(Haiyin.self) private var desk
  @Environment(Collab.self) private var collab
  @Environment(\.colorScheme) private var scheme
  @AppStorage(AssistantTab.storageKey) private var rawTab = AssistantTab.tasks.rawValue
  @State private var sessionState = PanoramaSessionState.shared
  @State private var showDateCalendar = false
  @State private var completedDaysCache: Set<Date> = []
  @State private var completedDaysSig = ""
  @State private var configStore = ConfigStore.shared
  private var resultsStore: ResultsStore { sessionState.resultsStore }
  @State private var mqModel = MQMonitorModel()
  @State private var projectDiscussions: [String: [DiscussionNode]] = [:]
  @State private var discussionsSig = ""
  @State private var cachedDoneTimeline = AssistantTimelineData(lanes: [], nodes: [], counts: [:], failedCount: 0)
  @State private var cachedCollabTimeline = AssistantTimelineData(lanes: [], nodes: [], counts: [:], failedCount: 0)

  private var tab: AssistantTab {
    AssistantTab(rawValue: rawTab) ?? .tasks
  }

  private var tabBinding: Binding<AssistantTab> {
    Binding(
      get: { AssistantTab(rawValue: rawTab) ?? .tasks },
      set: { next in
        rawTab = next.rawValue
        applyTabConstraints(for: next)
      }
    )
  }

  /// 现在是否停在「协作时间线」（只有这时才去读各项目群的讨论记录）
  private var showingCollabTimeline: Bool { tab == .collab }

  private var timelineRange: AssistantTimelineRange {
    sessionState.range.normalized(allowsAll: tab.allowsAll, maxDays: tab.maxRangeDays)
  }

  private var timelineRangeBinding: Binding<AssistantTimelineRange> {
    Binding(
      get: { timelineRange },
      set: { next in
        sessionState.range = next.normalized(allowsAll: tab.allowsAll, maxDays: tab.maxRangeDays)
      }
    )
  }

  private func applyTabConstraints(for targetTab: AssistantTab) {
    let adjusted = sessionState.range.normalized(allowsAll: targetTab.allowsAll, maxDays: targetTab.maxRangeDays)
    if adjusted != sessionState.range {
      sessionState.range = adjusted
    }
  }

  private func refreshCompletedDaysIfNeeded() {
    let hidden = configStore.config.hiddenProjects
    let sig = "\(collab.data.events.count)|\(collab.data.events.last?.ts ?? "")|\(hidden.joined(separator: ","))"
    guard sig != completedDaysSig else { return }
    completedDaysSig = sig
    completedDaysCache = DateRangeCalendarLogic.completedDays(
      from: collab.data.events,
      hiddenProjects: Set(hidden)
    )
  }

  private var visibleTimelineProjects: [String] {
    let wsNames = Set(configStore.config.workspaces.map(\.name))
    let onlineNames = Set(
      collab.rows
        .filter { $0.state != .missing }
        .map(\.project)
        .filter { !$0.isEmpty }
    )
    let hidden = Set(configStore.config.hiddenProjects)
    return wsNames.union(onlineNames)
      .filter { HaiyinPaths.isUsableProjectName($0) && !hidden.contains($0) }
      .sorted()
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      // 6 标签切换栏：任务（默认）/ 成果 / 完成时间线 / 协作时间线 / 脑图 / 消息队列
      tabBar
      Rectangle().fill(DS.divider).frame(height: 1)

      // 主内容区
      Group {
        switch tab {
        case .tasks:
          CompletedTasksPage(
            cards: resultsStore.snapshot.completedCards,
            isLoading: resultsStore.isLoading,
            range: timelineRange
          )
        case .results:
          AssistantResultsView(
            snapshot: resultsStore.snapshot,
            isLoading: resultsStore.isLoading,
            range: timelineRange
          )
        case .done:
          AssistantTimelineView(data: cachedDoneTimeline, range: timelineRange, completedOnly: true)
            .id("done-timeline")
        case .collab:
          AssistantTimelineView(data: cachedCollabTimeline, range: timelineRange)
            .id("collab-timeline")
        case .mindmap:
          // 点项目节点在它右边原地展开完整脑图（支持同时展开多个项目）
          AssistantPanoramaView()
        case .mq:
          MQMonitorView(model: mqModel)
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .wallpaperPageBackground()
    .onAppear {
      applyTabConstraints(for: tab)
    }
    .onChange(of: rawTab) { _, _ in
      applyTabConstraints(for: tab)
    }
    .onChange(of: showDateCalendar) { _, opened in
      if opened { refreshCompletedDaysIfNeeded() }
    }
    .onReceive(NotificationCenter.default.publisher(for: .panoramaReload)) { _ in
      if tab == .tasks || tab == .results {
        resultsStore.loadIfNeeded(
          events: collab.data.events,
          config: configStore.config,
          range: timelineRange,
          laneColorMap: [:],
          allowedProjects: Set(visibleTimelineProjects),
          force: true
        )
      }
      if showingCollabTimeline {
        Task { await reloadProjectDiscussions(force: true) }
      }
      if tab == .mq {
        mqModel.refresh(
          memberHints: MQMonitorModel.runtimeMemberHints(from: collab.rows),
          showSpinner: true
        )
      }
    }
    .task {
      while !Task.isCancelled {
        try? await Task.sleep(for: .milliseconds(1500))
        if showingCollabTimeline {
          await reloadProjectDiscussions(force: false)
        }
      }
    }
    .task(id: "\(tab.rawValue)|\(visibleTimelineProjects.joined(separator: ","))") {
      guard showingCollabTimeline else { return }
      await reloadProjectDiscussions(force: true)
    }
    .task(id: "timeline|\(tab.rawValue)|\(timelineRange.cacheKey)|\(collab.data.events.count)|\(collab.data.events.last?.ts ?? "")|\(discussionsSig)|\(configStore.config.hiddenProjects.joined(separator: ","))") {
      guard tab == .done || tab == .collab else { return }
      let eventsCopy = collab.data.events
      let discussionsCopy = projectDiscussions
      let rangeCopy = timelineRange
      let allowed = Set(visibleTimelineProjects)
      let hidden = Set(configStore.config.hiddenProjects)
      let isDone = (tab == .done)
      let built = await Task.detached(priority: .userInitiated) {
        if isDone {
          return AssistantTimelineData.build(
            events: eventsCopy,
            range: rangeCopy,
            allowedProjects: allowed,
            hiddenProjects: hidden
          ).onlyCompleted()
        } else {
          return AssistantTimelineData.build(
            events: eventsCopy,
            projectDiscussions: discussionsCopy,
            range: rangeCopy,
            allowedProjects: allowed,
            hiddenProjects: hidden
          )
        }
      }.value
      guard !Task.isCancelled else { return }
      if isDone {
        cachedDoneTimeline = built
      } else {
        cachedCollabTimeline = built
      }
    }
    .task(id: "results|\(tab.rawValue)|\(timelineRange.cacheKey)|\(collab.data.events.count)|\(configStore.config.hiddenProjects.joined(separator: ","))") {
      guard tab == .tasks || tab == .results else { return }
      resultsStore.loadIfNeeded(
        events: collab.data.events,
        config: configStore.config,
        range: timelineRange,
        laneColorMap: [:],
        allowedProjects: Set(visibleTimelineProjects)
      )
    }
  }

  /// 在后台读取各可见项目群的讨论记录（汇报 / 追问 / 未送达），供「协作时间线」泳道融合展示
  private func reloadProjectDiscussions(force: Bool) async {
    let projects = visibleTimelineProjects
    let eventsSnapshot = collab.data.events
    let sig = await Task.detached(priority: .utility) { () -> String in
      let fm = FileManager.default
      var parts = ["ev:\(eventsSnapshot.count)"]
      let globalPath = ChatStore.jsonlPath(room: ChatStore.globalRoomName, kind: .group)
      if let attrs = try? fm.attributesOfItem(atPath: globalPath) {
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        parts.append("global:\(size):\(Int(mtime))")
      } else {
        parts.append("global:none")
      }
      for proj in projects {
        let path = ChatStore.jsonlPath(room: proj, kind: .group)
        if let attrs = try? fm.attributesOfItem(atPath: path) {
          let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
          let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
          parts.append("\(proj):\(size):\(Int(mtime))")
        } else {
          parts.append("\(proj):none")
        }
      }
      return parts.joined(separator: "|")
    }.value

    if !force && sig == discussionsSig { return }
    let built = await Task.detached(priority: .userInitiated) { () -> [String: [DiscussionNode]] in
      let members = MemberStore.load()
      var result: [String: [DiscussionNode]] = [:]
      for proj in projects {
        let items = ChatStore.projectTimeline(project: proj)
        guard !items.isEmpty else { continue }
        let nodes = DiscussionNode.build(items: items, events: eventsSnapshot, members: members, project: proj)
        if !nodes.isEmpty { result[proj] = nodes }
      }
      return result
    }.value

    guard !Task.isCancelled else { return }
    discussionsSig = sig
    if built != projectDiscussions {
      projectDiscussions = built
    }
  }

  // MARK: - 5 标签栏（成果 / 完成时间线 / 协作时间线 / 脑图 / 消息队列）

  private var tabBar: some View {
    HStack(spacing: 0) {
      HStack(spacing: 22) {
        ForEach(AssistantTab.allCases) { item in
          let active = item == tab

          Button {
            withAnimation(.easeInOut(duration: 0.14)) {
              // 已在「脑图」里展开项目时再点「脑图」= 全部收起
              if item == .mindmap && tab == .mindmap { desk.collapseAllBoards() }
              tabBinding.wrappedValue = item
            }
          } label: {
            Text(item.title)
              .font(.callout.weight(active ? .semibold : .regular))
              .foregroundStyle(active ? .primary : .secondary)
              .padding(.top, 10)
              .padding(.bottom, 9)
              .overlay(alignment: .bottom) {
                if active {
                  Capsule()
                    .fill(DS.roleAssistant)
                    .frame(height: 2.5)
                }
              }
              .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .help(item.help)
        }
      }

      Spacer(minLength: 12)

      // 右侧范围切换与刷新按钮（任务 / 成果页提供「全部」范围，时间线页最多 31 天）
      switch tab {
      case .tasks, .results:
        HStack(spacing: 8) {
          rangePicker(includeAll: true)
          refreshResultsButton
        }
      case .done, .collab:
        rangePicker(includeAll: false)
      case .mindmap:
        EmptyView()
      case .mq:
        MQMonitorToolbarControls(model: mqModel) {
          mqModel.refresh(
            memberHints: MQMonitorModel.runtimeMemberHints(from: collab.rows),
            showSpinner: true
          )
        }
      }
    }
    .padding(.horizontal, 20)
    .wallpaperSurfaceBackground()
  }

  private var refreshResultsButton: some View {
    Button {
      resultsStore.loadIfNeeded(
        events: collab.data.events,
        config: configStore.config,
        range: timelineRange,
        laneColorMap: [:],
        allowedProjects: Set(visibleTimelineProjects),
        force: true
      )
    } label: {
      Image(systemName: "arrow.clockwise")
        .font(.system(size: 11, weight: .medium))
    }
    .buttonStyle(.bordered)
    .controlSize(.small)
    .disabled(resultsStore.isLoading)
    .help("重新统计本地会话 token")
  }

  private func rangePicker(includeAll: Bool) -> some View {
    let options = AssistantTimelineRange.quickOptions(allowsAll: includeAll)
    let current = timelineRange
    let isCustom = current.isCustom

    return HStack(spacing: 2) {
      ForEach(options) { opt in
        let active = (current == opt)
        Button {
          withAnimation(.easeInOut(duration: 0.14)) {
            sessionState.range = opt
            showDateCalendar = false
          }
        } label: {
          Text(opt.title)
            .font(.system(size: 11.5, weight: active ? .semibold : .medium))
            .foregroundStyle(active ? .primary : .secondary)
            .padding(.horizontal, 9)
            .frame(height: 22)
            .background(
              RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                .fill(active ? DS.surface : Color.clear)
                .shadow(color: active ? DS.shadow : .clear, radius: 1.5, y: 0.5)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
      }

      Rectangle()
        .fill(DS.divider)
        .frame(width: 1, height: 13)
        .padding(.horizontal, 2)

      Button {
        refreshCompletedDaysIfNeeded()
        showDateCalendar.toggle()
      } label: {
        HStack(spacing: 4) {
          Image(systemName: "calendar")
            .font(.system(size: 11, weight: isCustom ? .semibold : .medium))
          if isCustom {
            Text(current.title)
              .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
              .lineLimit(1)
          }
        }
        .foregroundStyle(isCustom || showDateCalendar ? DS.stepBlue : .secondary)
        .padding(.horizontal, isCustom ? 8 : 7)
        .frame(height: 22)
        .background(
          RoundedRectangle(cornerRadius: 5.5, style: .continuous)
            .fill(
              isCustom
                ? DS.stepBlue.opacity(scheme == .dark ? 0.22 : 0.13)
                : (showDateCalendar ? DS.surface : Color.clear)
            )
        )
        .overlay(
          RoundedRectangle(cornerRadius: 5.5, style: .continuous)
            .strokeBorder(
              isCustom ? DS.stepBlue.opacity(scheme == .dark ? 0.5 : 0.35) : Color.clear,
              lineWidth: 0.8
            )
        )
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .help(isCustom ? "自定义时间范围：\(current.title)（点击修改）" : "按日历选择任意日期或区间")
      .popover(isPresented: $showDateCalendar, arrowEdge: .bottom) {
        DateRangeCalendarPopover(
          range: timelineRangeBinding,
          completedDays: completedDaysCache,
          maxDays: tab.maxRangeDays,
          onClose: { showDateCalendar = false }
        )
      }
    }
    .padding(2)
    .background(RoundedRectangle(cornerRadius: 7.5, style: .continuous).fill(DS.subtleFill))
    .overlay(RoundedRectangle(cornerRadius: 7.5, style: .continuous).strokeBorder(DS.border, lineWidth: 0.6))
    .fixedSize()
  }
}
