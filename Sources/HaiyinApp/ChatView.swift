import AppKit
import HaiyinCore
import SwiftUI

// 协作详情的「对话」：把会话文件（agy transcript / Claude / Codex 的 jsonl）画成与群聊统一视觉的聊天界面。
// 特点：柔和画布底色、居中 ~800pt 阅读列、用户发言靠右气泡、AI 回复左对齐圆角卡片（T20 角色配色头像 + 工具角标 + 名字 + 身份标签 + 时间戳）、
// Markdown 按块折叠、可展开工具调用、内嵌缩略图与底部状态栏与输入框（经 haiyin send 投递）。

struct ChatView: View {
  var row: AgentRow
  var items: [TimelineItem]
  /// 正在读取会话记录（切会话时）：中间显示大菊花
  var loading: Bool = false
  var hasEarlier: Bool
  var loadEarlier: () async -> Void
  /// T168：会话实时步骤清单，未全部完成时在底栏上方显示步骤条
  var steps: AgentStepPlan? = nil
  /// 底栏右侧展示的模型与额度（由 AgentDetail 从 stats / LiveQuota 传入）
  var modelName: String? = nil
  var quota: QuotaInfo? = nil
  /// 离线时「后台恢复」回调（与会话头共用同一套恢复逻辑）
  var onResume: (() -> Void)? = nil
  /// 离线可恢复会话在输入框直接发送消息时的回调（自动后台恢复并投递）
  var onResumeAndSend: ((String, [String]) -> Void)? = nil
  /// 点击「在终端打开」或「去 iTerm」的接管回调
  var onOpenInTerminal: (() -> Void)? = nil
  /// T224：按 Esc 尝试打断当前运行中会话（或先关预览栏），返回 true 表示已消费
  var onInterrupt: (() -> Bool)? = nil
  /// T224：刚发送过打断请求的轻量视觉反馈态
  var interruptSent: Bool = false
  @State private var loadingEarlier = false
  @State private var firstMessage = CGRect.zero
  @State private var firstRow = CGRect.zero
  @State private var viewportHeight: CGFloat = 0
  @State private var containerWidth: CGFloat = 0
  @State private var scrollPin = ChatScrollPinState()
  @State private var timelineWindow = ChatTimelineWindow()
  @State private var atTop = false
  @State private var settleTask: Task<Void, Never>?
  @State private var bottomScrollTask: Task<Void, Never>?
  @State private var tailRecheckTask: Task<Void, Never>?
  var onPreview: ((PreviewTarget) -> Void)? = nil

  /// T176：已回车、真实消息还没进会话文件的待送达消息
  private var pendingSends: [PendingSend] { PendingSendStore.shared.list(row.id) }

  private var visibleRange: Range<Int> {
    timelineWindow.sliceRange(totalCount: items.count)
  }

  private var visibleItems: ArraySlice<TimelineItem> {
    items[visibleRange]
  }

  private var hasMoreEarlier: Bool {
    hasEarlier || timelineWindow.hasHiddenLocalEarlier(totalCount: items.count)
  }

  // 首批不足一屏时没有滚动空间，等首次置底稳定后再补到可以滚动或已经到头。
  private var earlierRequest: Int? {
    guard scrollPin.initialSettled, atTop, hasMoreEarlier, !loading else { return nil }
    return scrollPin.pinnedToBottom ? visibleItems.first?.id : Int.max
  }

  private var baseDirs: [String] {
    var dirs: [String] = []
    if let f = row.session?.folder { dirs.append(f) }
    if !row.path.isEmpty { dirs.append(row.path) }
    return dirs
  }

  /// 这一轮最后一条 AI 回复：后面紧跟用户消息，或已是时间线最后一条
  private func isTurnEnd(at index: Int) -> Bool {
    guard items[index].role == .reply else { return false }
    let next = index + 1
    return next >= items.count || items[next].role == .user
  }

  private var readingWidth: CGFloat {
    ChatLayout.readingWidth(for: containerWidth)
  }

  /// 居中时间分隔：第一条有时间的消息、或与上一条带时间消息间隔 ≥ 5 分钟时显示
  private func timeSeparator(at index: Int) -> String? {
    guard let cur = items[index].date else { return nil }
    if index > 0 {
      for prevIdx in stride(from: index - 1, through: 0, by: -1) {
        if let prev = items[prevIdx].date {
          return cur.timeIntervalSince(prev) >= 300 ? ChatTime.long(cur) : nil
        }
      }
    }
    return ChatTime.long(cur)
  }

  /// 首次加载完成后，等富文本 / 缩略图高度稳定再放开「顶部自动补更早历史」
  private func bumpSettleTimer(proxy: ScrollViewProxy) {
    settleTask?.cancel()
    settleTask = Task { @MainActor in
      try? await Task.sleep(for: .milliseconds(280))
      guard !Task.isCancelled else { return }
      if scrollPin.pinnedToBottom,
         let m = scrollPin.lastMetrics,
         m.canScroll && m.distanceFromBottom > 4 {
        proxy.scrollTo("end", anchor: .bottom)
        try? await Task.sleep(for: .milliseconds(200))
        guard !Task.isCancelled else { return }
      }
      scrollPin.initialSettled = true
    }
  }

  /// 将置底滚动合并到下一微步执行一次，避免在 onScrollGeometryChange 回调内同步重入 proxy.scrollTo
  private func scheduleScrollToBottom(proxy: ScrollViewProxy) {
    guard bottomScrollTask == nil else { return }
    bottomScrollTask = Task { @MainActor in
      await Task.yield()
      bottomScrollTask = nil
      guard !Task.isCancelled, scrollPin.pinnedToBottom, !loadingEarlier else { return }
      proxy.scrollTo("end", anchor: .bottom)
    }
  }

  /// 末尾新消息插入或增长后做一次短延迟兜底复查：
  /// 若 ToolStepsView 折叠与长 LinkRichText 卡片排版叠加后仍离底 > 4pt，再补滚一次。
  private func scheduleTailScrollRecheck(proxy: ScrollViewProxy) {
    tailRecheckTask?.cancel()
    tailRecheckTask = Task { @MainActor in
      try? await Task.sleep(for: .milliseconds(160))
      guard !Task.isCancelled, scrollPin.pinnedToBottom, !loadingEarlier else { return }
      if let m = scrollPin.lastMetrics, m.canScroll && m.distanceFromBottom > 4 {
        proxy.scrollTo("end", anchor: .bottom)
      }
      tailRecheckTask = nil
    }
  }

  private func cancelBottomScroll() {
    bottomScrollTask?.cancel()
    bottomScrollTask = nil
    tailRecheckTask?.cancel()
    tailRecheckTask = nil
  }

  /// T236：对话区空态文案（仅离线且无记录文件时提示找不到文件，在线新会话显示温和引导）。
  static func emptyStateText(for row: AgentRow) -> String {
    if row.state == .missing && row.session == nil {
      return "没找到这个会话的记录文件"
    }
    return "对话内容会显示在这里。"
  }

  var body: some View {
    VStack(spacing: 0) {
      Group {
        if loading && items.isEmpty {
          VStack(spacing: 14) {
            ProgressView().controlSize(.large)
            Text("正在读取会话…")
              .font(.system(size: 13))
              .foregroundStyle(.secondary)
          }
          .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if items.isEmpty && pendingSends.isEmpty {
          ContentUnavailableView(Self.emptyStateText(for: row),
                                 systemImage: "bubble.left.and.bubble.right")
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
          // 数据就绪后再挂载 ScrollView，使 defaultScrollAnchor(.bottom, for: .initialOffset) 在首帧直接生效
          let range = visibleRange
          let slice = items[range]
          ScrollViewReader { proxy in
            ScrollView {
              VStack(alignment: .leading, spacing: 14) {
                ZStack {
                  if loadingEarlier {
                    ProgressView().controlSize(.small)
                  } else if !hasMoreEarlier {
                    Text("已经是最早的记录").font(.caption).foregroundStyle(.secondary)
                  }
                }
                .frame(height: 20).frame(maxWidth: .infinity)

                ForEach(Array(slice.enumerated()), id: \.element.id) { idx, item in
                  let fullIdx = range.lowerBound + idx
                  VStack(alignment: .leading, spacing: 14) {
                    if item.role != .tools && item.role != .thinking, let stamp = timeSeparator(at: fullIdx) {
                      TimeSeparator(text: stamp)
                    }
                    ChatMessage(
                      item: item,
                      row: row,
                      baseDirs: baseDirs,
                      readingWidth: readingWidth,
                      isTurnEnd: isTurnEnd(at: fullIdx),
                      onOpenInTerminal: onOpenInTerminal,
                      onPreview: onPreview
                    )
                    .background {
                      if idx == 0 {
                        Color.clear
                          .onGeometryChange(for: CGRect.self) { geometry in
                            geometry.frame(in: .scrollView)
                          } action: { frame in
                            firstMessage = frame
                          }
                      }
                    }
                  }
                  .id(item.id)
                  .background {
                    if idx == 0 {
                      Color.clear
                        .onGeometryChange(for: CGRect.self) { geometry in
                          geometry.frame(in: .scrollView)
                        } action: { frame in
                          firstRow = frame
                        }
                    }
                  }
                }
                ForEach(pendingSends) { send in
                  PendingUserBubble(send: send, memberState: row.state, baseDirs: baseDirs, readingWidth: readingWidth, onPreview: onPreview)
                }
                // 底部留白直接做进底锚点，确保 scrollTo("end", anchor: .bottom) 后精确贴齐内容底边
                Color.clear.frame(height: 14).id("end")
              }
              .frame(maxWidth: ChatLayout.readingMaxWidth, alignment: .leading)
              .padding(.horizontal, ChatLayout.readingHorizontalMargin)
              .padding(.top, 16)
              .frame(maxWidth: .infinity)
            }
            .environment(\.openURL, OpenURLAction { url in
              if let onPreview, let target = PreviewTarget.from(url: url, baseDirs: baseDirs) {
                onPreview(target)
                return .handled
              }
              return .systemAction
            })
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .onScrollPhaseChange { _, newPhase in
              let userDriven = newPhase == .interacting || newPhase == .tracking || newPhase == .decelerating
              scrollPin.updateScrollPhase(isUserDriven: userDriven)
              if !scrollPin.pinnedToBottom {
                settleTask?.cancel()
                cancelBottomScroll()
              }
            }
            .onScrollGeometryChange(for: ScrollViewportMetrics.self) { geometry in
              ScrollViewportMetrics(
                minY: geometry.visibleRect.minY,
                maxY: geometry.visibleRect.maxY,
                contentHeight: geometry.contentSize.height,
                viewportHeight: geometry.visibleRect.height
              )
            } action: { _, metrics in
              viewportHeight = metrics.viewportHeight
              atTop = metrics.isNearTop
              if scrollPin.updateGeometry(metrics, suppressAutoScroll: loadingEarlier) == .scrollToBottom {
                scheduleScrollToBottom(proxy: proxy)
                if !scrollPin.initialSettled {
                  bumpSettleTimer(proxy: proxy)
                }
              }
            }
            .task {
              proxy.scrollTo("end", anchor: .bottom)
              bumpSettleTimer(proxy: proxy)
            }
            .onDisappear {
              settleTask?.cancel()
              cancelBottomScroll()
            }
            .task(id: earlierRequest) {
              guard earlierRequest != nil else { return }
              if timelineWindow.expandLocalEarlier(totalCount: items.count) {
                return
              }
              guard hasEarlier else { return }
              loadingEarlier = true
              defer { loadingEarlier = false }
              await loadEarlier()
            }
            .onChange(of: items.first?.id) { old, new in
              // 磁盘补加载把更早记录插入头部，若新记录完全落在当前尾部窗口之外，则顺势扩展一页使其可见
              guard let old, let new, new < old, visibleItems.first?.id == old else { return }
              _ = timelineWindow.expandLocalEarlier(totalCount: items.count)
            }
            .onChange(of: visibleItems.first?.id) { old, new in
              guard let old, let new, new < old, atTop else { return }
              if scrollPin.pinnedToBottom {
                scheduleScrollToBottom(proxy: proxy)
                return
              }
              // 补齐历史后，第一条消息前的时间分隔可能消失。按原消息的实际位置留位。
              guard let index = items.firstIndex(where: { $0.id == old }) else { return }
              let frame = timeSeparator(at: index) == nil ? firstMessage : firstRow
              let space = viewportHeight - frame.height
              let anchor = UnitPoint(x: 0, y: abs(space) > 1 ? frame.minY / space : 0)
              DispatchQueue.main.async { proxy.scrollTo(old, anchor: anchor) }
            }
            .onChange(of: items.last) { old, new in
              guard new != nil else { return }
              if scrollPin.noteTailChange(isFirstContent: old == nil, loadingEarlier: loadingEarlier) {
                scheduleScrollToBottom(proxy: proxy)
                scheduleTailScrollRecheck(proxy: proxy)
              }
            }
            .onChange(of: pendingSends.map(\.id)) { old, new in
              // 自己刚发的：不管之前翻到哪，都回到底部并清除离底新消息提示
              guard let id = new.last, !old.contains(id) else { return }
              scrollPin.jumpToBottom()
              scheduleScrollToBottom(proxy: proxy)
              scheduleTailScrollRecheck(proxy: proxy)
            }
            .overlay(alignment: .bottomTrailing) {
              if scrollPin.hasUnreadTail && !scrollPin.pinnedToBottom {
                NewMessagesPillButton {
                  scrollPin.jumpToBottom()
                  scheduleScrollToBottom(proxy: proxy)
                  scheduleTailScrollRecheck(proxy: proxy)
                }
                .padding(.trailing, 18)
                .padding(.bottom, 12)
                .transition(.move(edge: .bottom).combined(with: .opacity))
              }
            }
            .animation(.easeInOut(duration: 0.16), value: scrollPin.hasUnreadTail && !scrollPin.pinnedToBottom)
            .task(id: items.count) {
              guard let file = ProcessInfo.processInfo.environment["HAIYIN_PREVIEW_CMD_FILE"], !file.isEmpty else { return }
              var last = ""
              while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard let raw = try? String(contentsOfFile: file, encoding: .utf8) else { continue }
                let cmd = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cmd.isEmpty, cmd != last else { continue }
                last = cmd
                let opts = cmd.split(separator: ":").map(String.init)
                if opts.contains("s-scroll=model") {
                  let target = items.last(where: { item in
                    item.models.contains(where: { $0.lowercased().hasSuffix(".glb") })
                      && item.models.contains(where: { $0.lowercased().hasSuffix(".blend") })
                  }) ?? items.last(where: { !$0.models.isEmpty })
                  if let target {
                    scrollPin.pinnedToBottom = false
                    settleTask?.cancel()
                    cancelBottomScroll()
                    if let targetIdx = items.lastIndex(where: { $0.id == target.id }), targetIdx < visibleRange.lowerBound {
                      timelineWindow.visibleLimit = max(timelineWindow.visibleLimit, items.count - targetIdx)
                      await Task.yield()
                    }
                    proxy.scrollTo(target.id, anchor: .bottom)
                  }
                }
              }
            }
          }
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)

      composerDock
    }
    // 设了背景图时对话区铺照片（只这一块）；没设就是原来的 DS.canvas
    .background(WallpaperChatBackdrop())
    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { containerWidth = $0 }
    .onChange(of: items.last, initial: true) {
      PendingSendStore.shared.reconcile(memberId: row.id, items: items)
    }
  }

  /// 是否处于活跃未解决的 AI 询问态（row.state == .waiting 且最新一条询问尚未回答）
  private var hasActiveQuestion: Bool {
    guard row.state == .waiting else { return false }
    guard let latest = items.last(where: { $0.role == .question }) else { return false }
    return latest.questionPrompt?.isResolved == false
  }

  /// 底部输入区：步骤清单条（如有）+ 运行中「正在」条（working 时）或启动中提示条 + 输入框与状态行
  @ViewBuilder
  private var composerDock: some View {
    let hasSteps = ChatStepsStrip.shouldShow(steps)
    let activeQuestion = hasActiveQuestion
    let showWorkingBar = row.state == .working && !activeQuestion
    let showStartingBar = !showWorkingBar && !activeQuestion && pendingSends.contains(where: { $0.status == .starting })
    if hasSteps, let steps {
      ChatStepsStrip(plan: steps)
        .frame(maxWidth: ChatLayout.readingMaxWidth)
        .padding(.horizontal, ChatLayout.readingHorizontalMargin)
        .padding(.bottom, 6)
        .padding(.top, 8)
        .frame(maxWidth: .infinity)
    }

    if showWorkingBar {
      let workingActivity = ToolStep.workingActivity(from: items)
      WorkingNowBar(
        activity: workingActivity,
        fallbackDetailLine: StatusFooterBar.detailLine(for: row),
        baseDirs: baseDirs,
        canInterrupt: EscapeInterruptPolicy.canInterrupt(row: row),
        interruptSent: interruptSent
      )
      .frame(maxWidth: ChatLayout.readingMaxWidth, alignment: .leading)
      .padding(.horizontal, ChatLayout.readingHorizontalMargin)
      .padding(.top, hasSteps ? 0 : 8)
      .padding(.bottom, 6)
      .frame(maxWidth: .infinity)
    } else if showStartingBar {
      StartingNowBar()
        .frame(maxWidth: ChatLayout.readingMaxWidth, alignment: .leading)
        .padding(.horizontal, ChatLayout.readingHorizontalMargin)
        .padding(.top, hasSteps ? 0 : 8)
        .padding(.bottom, 6)
        .frame(maxWidth: .infinity)
    }

    StatusFooterBar(
      row: row,
      modelName: modelName,
      quota: quota,
      hasActiveQuestion: activeQuestion,
      onResume: onResume,
      onResumeAndSend: onResumeAndSend,
      onOpenInTerminal: onOpenInTerminal,
      onInterrupt: onInterrupt
    )
    .id(row.id)
    .frame(maxWidth: ChatLayout.readingMaxWidth)
    .padding(.horizontal, ChatLayout.readingHorizontalMargin)
    .padding(.bottom, 10)
    .padding(.top, (showWorkingBar || showStartingBar) ? 0 : 8)
    .frame(maxWidth: .infinity)
  }
}

/// 离底有新消息时的右下角悬浮跳转胶囊（适配浅色/暗夜与背景图底板）
private struct NewMessagesPillButton: View {
  var action: () -> Void
  @State private var hover = false

  var body: some View {
    Button(action: action) {
      HStack(spacing: 4) {
        Image(systemName: "arrow.down")
          .font(.system(size: 10.5, weight: .semibold))
        Text("新消息")
          .font(.system(size: 11.5, weight: .medium))
      }
      .foregroundStyle(hover ? Color.accentColor : Color.primary)
      .padding(.horizontal, 11)
      .padding(.vertical, 6)
      .background(Capsule().fill(DS.elevated))
      .overlay(
        Capsule()
          .strokeBorder(hover ? Color.accentColor.opacity(0.45) : DS.borderStrong, lineWidth: 0.85)
      )
      .shadow(color: DS.shadow, radius: 6, y: 2)
      .contentShape(Capsule())
    }
    .buttonStyle(.plain)
    .onHover { hover = $0 }
    .help("跳到最新消息")
  }
}

/// T176：待送达的用户气泡，样式同 `ChatMessage` 的用户气泡，下方带发送状态
private struct PendingUserBubble: View {
  var send: PendingSend
  var memberState: AgentState
  var baseDirs: [String]
  var readingWidth: CGFloat
  var onPreview: ((PreviewTarget) -> Void)?

  private var hasText: Bool { !send.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

  var body: some View {
    VStack(alignment: .trailing, spacing: 4) {
      VStack(alignment: .leading, spacing: 8) {
        if hasText {
          ChatMarkdown(
            text: send.text,
            baseDirs: baseDirs,
            onPreview: onPreview,
            fontSize: ChatLayout.messageFontSize,
            folded: ChatMarkdown.needsFold(send.text),
            fillWidth: false
          )
          .textSelection(.enabled)
        }
        if !send.attachments.isEmpty {
          ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
              ForEach(send.attachments, id: \.self) { p in
                Thumb(path: p, height: 96) {
                  if let onPreview {
                    onPreview(.image(p))
                  } else {
                    Terminal.open(p)
                  }
                }
                .frame(maxWidth: 160)
              }
            }
          }
        }
      }
      .padding(.horizontal, 14)
      .padding(.vertical, 10)
      .background(
        RoundedRectangle(cornerRadius: ChatLayout.userBubbleCornerRadius, style: .continuous)
          .fill(DS.userBubble)
      )
      .overlay(
        RoundedRectangle(cornerRadius: ChatLayout.userBubbleCornerRadius, style: .continuous)
          .strokeBorder(DS.border, lineWidth: 0.75)
      )
      .frame(maxWidth: ChatLayout.userBubbleMaxWidth(for: readingWidth), alignment: .trailing)

      statusLine
        .font(.system(size: 10.5))
        .padding(.trailing, 4)
    }
    .frame(maxWidth: .infinity, alignment: .trailing)
  }

  @ViewBuilder private var statusLine: some View {
    switch send.status {
    case .starting:
      HStack(spacing: 4) {
        ProgressView()
          .controlSize(.mini)
          .scaleEffect(0.6)
          .frame(width: 10, height: 10)
        Text("正在启动 AI · 就绪后马上送达")
          .foregroundStyle(.secondary)
      }
      .wallpaperPlate()
    case .sending:
      Text("发送中…").foregroundStyle(.tertiary).wallpaperPlate()
    case .delivered:
      EmptyView()
    case .queued:
      HStack(alignment: .firstTextBaseline, spacing: 8) {
        Label("已排队，停下后送达", systemImage: "clock").foregroundStyle(.secondary)
        if send.canSendNow(memberState: memberState) {
          Button("立即发送") { PendingSendStore.shared.sendNow(send.id, memberId: send.memberId) }
            .buttonStyle(.plain)
            .font(.caption)
            .foregroundStyle(Color.accentColor)
            .help("不等对方停下，直接投递到终端")
        }
      }
      .wallpaperPlate()
    case .failed(let msg):
      HStack(alignment: .firstTextBaseline, spacing: 8) {
        Text("发送失败：\(msg)")
          .foregroundStyle(DS.stateError)
          .lineLimit(3)
          .textSelection(.enabled)
        Button("重新编辑") { PendingSendStore.shared.requestEdit(send) }
          .buttonStyle(.plain)
          .foregroundStyle(Color.accentColor)
          .help("把文字和图片放回输入框")
      }
      .wallpaperPlate()
    }
  }
}

private struct ChatMessage: View {
  var item: TimelineItem
  var row: AgentRow
  var baseDirs: [String]
  var readingWidth: CGFloat
  /// 这一轮最后一条 AI 回复（后面紧跟用户消息或已是最后一条）：操作行常显
  var isTurnEnd = false
  var onOpenInTerminal: (() -> Void)? = nil
  var onPreview: ((PreviewTarget) -> Void)?
  @State private var expanded = false
  @State private var toolsExpanded = false
  @State private var replyHintExpanded = false
  @State private var hovering = false

  var body: some View {
    switch item.role {
    case .user:
      // 用户发言：靠右对齐气泡，最大宽度占阅读列的 85%
      VStack(alignment: .trailing, spacing: 4) {
        VStack(alignment: .leading, spacing: 8) {
          if !item.text.isEmpty {
            if let delivered = DeliveredMessageFormat.parse(item.text) {
              if let label = delivered.label {
                Text(label)
                  .font(.system(size: 11))
                  .foregroundStyle(.secondary)
                  .lineLimit(1)
                  .truncationMode(.tail)
              }
              if !delivered.body.isEmpty {
                content(delivered.body, fillWidth: false)
              }
              if let hint = delivered.replyHint {
                replyHintSection(hint)
              }
            } else {
              content(item.text, fillWidth: false)
            }
          }
          if !item.docs.isEmpty {
            inlineDocs(item.docs)
          }
          if !item.images.isEmpty {
            inlineImages(item.images)
          }
          if !item.models.isEmpty {
            inlineModels(item.models)
          }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
          RoundedRectangle(cornerRadius: ChatLayout.userBubbleCornerRadius, style: .continuous)
            .fill(DS.userBubble)
        )
        .overlay(
          RoundedRectangle(cornerRadius: ChatLayout.userBubbleCornerRadius, style: .continuous)
            .strokeBorder(DS.border, lineWidth: 0.75)
        )
        .frame(maxWidth: ChatLayout.userBubbleMaxWidth(for: readingWidth), alignment: .trailing)
        .contextMenu { copyMenu }

        if item.date != nil || !item.text.isEmpty {
          HStack(spacing: 8) {
            if !item.text.isEmpty {
              CopyMessageButton(text: item.text, visible: hovering)
            }
            if let d = item.date {
              Text(ChatTime.clock(d))
                .font(.system(size: 10.5).monospacedDigit())
                .foregroundStyle(.tertiary)
            }
          }
          .copyButtonPlate(spacing: 8, hasButton: !item.text.isEmpty, visible: hovering)
          .padding(.trailing, 4)
        }
      }
      .onHoverAlwaysOverlay { hovering = $0 }
      .frame(maxWidth: .infinity, alignment: .trailing)

    case .reply:
      // AI 回复：不要头像和名字，正文放在白色卡片里；
      // 复制 + 时间在卡片下方，悬停才出现，每轮最后一条常显
      VStack(alignment: .leading, spacing: 4) {
        VStack(alignment: .leading, spacing: 8) {
          if !item.text.isEmpty {
            content(item.text, fillWidth: true)
          }
          if !item.docs.isEmpty {
            inlineDocs(item.docs)
          }
          if !item.images.isEmpty {
            inlineImages(item.images)
          }
          if !item.models.isEmpty {
            inlineModels(item.models)
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .chatMessageCard()
        .contextMenu { copyMenu }

        if item.date != nil || !item.text.isEmpty {
          let shown = hovering || isTurnEnd
          HStack(spacing: 8) {
            if !item.text.isEmpty {
              CopyMessageButton(text: item.text, visible: shown, idleStyle: .secondary)
            }
            if let d = item.date {
              Text(ChatTime.clock(d))
                .font(.system(size: 10.5).monospacedDigit())
                .foregroundStyle(.tertiary)
                .opacity(shown ? 1 : 0)
                .animation(.easeInOut(duration: 0.12), value: shown)
            }
          }
          .wallpaperPlate(visible: shown)
          .padding(.leading, 2)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .onHoverAlwaysOverlay { hovering = $0 }

    case .thinking:
      ThinkingBlockView(
        item: item,
        baseDirs: baseDirs,
        onPreview: onPreview,
        isLive: row.state == .working && item.isLatestThinking
      )

    case .tools:
      ToolStepsView(
        item: item,
        baseDirs: baseDirs,
        onPreview: onPreview,
        isLive: row.state == .working && item.isLatestTools
      )

    case .question:
      if let prompt = item.questionPrompt {
        let canAnswerOnline = row.state != .missing && row.paneSessionId != nil && row.tool != "shell"
        AgentQuestionCard(
          prompt: prompt,
          date: item.date,
          isOnline: canAnswerOnline,
          onSubmit: { replyText in
            await DirectSendRunner.send(memberId: row.id, text: replyText, cancelPrompt: true)
          },
          onFocusTerminal: row.paneSessionId.map { paneId in
            {
              if let onOpenInTerminal {
                onOpenInTerminal()
              } else {
                Terminal.focus(session: paneId)
              }
            }
          }
        )
      }
    }
  }

  /// 右键菜单和复制按钮共用：复制整条 Markdown 原文
  private func copyText() {
    CopyMessageButton.copy(item.text)
  }

  @ViewBuilder private var copyMenu: some View {
    if !item.text.isEmpty {
      Button {
        copyText()
      } label: {
        Label("复制本条内容", systemImage: "doc.on.doc")
      }
    }
  }

  @ViewBuilder private func inlineDocs(_ paths: [String]) -> some View {
    ScrollView(.horizontal, showsIndicators: false) {
      HStack(spacing: 6) {
        ForEach(paths, id: \.self) { p in
          DocChip(path: p) {
            if let onPreview {
              onPreview(.markdown(p))
            } else {
              MarkRead.open(p)
            }
          }
        }
      }
    }
  }

  @ViewBuilder private func inlineImages(_ paths: [String]) -> some View {
    ScrollView(.horizontal, showsIndicators: false) {
      HStack(spacing: 8) {
        ForEach(paths, id: \.self) { p in
          Thumb(path: p, height: 96) {
            if let onPreview {
              onPreview(.image(p))
            } else {
              Terminal.open(p)
            }
          }
          .frame(maxWidth: 160)
        }
      }
    }
  }

  @ViewBuilder private func inlineModels(_ paths: [String]) -> some View {
    let glbs = paths.filter { ($0 as NSString).pathExtension.lowercased() == "glb" }
    let blends = paths.filter { ($0 as NSString).pathExtension.lowercased() == "blend" }
    if !blends.isEmpty {
      ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: 6) {
          ForEach(blends, id: \.self) { p in
            BlendChip(path: p)
          }
        }
      }
    }
    if !glbs.isEmpty {
      ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: 8) {
          ForEach(glbs, id: \.self) { p in
            GLBThumbView(path: p, height: 96) {
              if let onPreview {
                onPreview(.model(p))
              } else {
                BlenderApp.open(p, fallbackReveal: true)
              }
            }
          }
        }
      }
    }
  }

  @ViewBuilder private func replyHintSection(_ hint: String) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      Button {
        withAnimation(.easeInOut(duration: 0.16)) { replyHintExpanded.toggle() }
      } label: {
        HStack(spacing: 3) {
          Text("回复说明")
          Image(systemName: replyHintExpanded ? "chevron.down" : "chevron.right")
            .font(.system(size: 8.5, weight: .semibold))
        }
        .font(.system(size: 11))
        .foregroundStyle(.tertiary)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)

      if replyHintExpanded {
        Text(hint)
          .font(.system(size: 11, design: .monospaced))
          .foregroundStyle(.secondary)
          .textSelection(.enabled)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
  }

  @ViewBuilder private func content(_ text: String, fillWidth: Bool) -> some View {
    let isLong = ChatMarkdown.needsFold(text)
    VStack(alignment: .leading, spacing: 7) {
      ChatMarkdown(
        text: text,
        baseDirs: baseDirs,
        onPreview: onPreview,
        fontSize: ChatLayout.messageFontSize,
        folded: isLong && !expanded,
        fillWidth: fillWidth
      )
      .textSelection(.enabled)

      if isLong {
        Button {
          withAnimation(.easeInOut(duration: 0.16)) { expanded.toggle() }
        } label: {
          HStack(spacing: 3) {
            Text(expanded ? "收起" : "展开全文（\(text.count) 字）")
            Image(systemName: expanded ? "chevron.up" : "chevron.down")
              .font(.system(size: 9, weight: .semibold))
          }
          .font(.caption.weight(.medium))
          .foregroundStyle(Color.accentColor)
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
      }
    }
  }
}

/// 思考过程排版增强器：给推理模型输出的纯文本自动补齐代码块围栏、小节标题与文件名/路径/API 标识符着色，提升人类阅读体验（纯函数、不丢内容）
enum ThinkingFormatter {
  private static let fileTokenRegex = try! NSRegularExpression(
    pattern: #"(?<![A-Za-z0-9_/`.-])([A-Za-z0-9_-]+\.(?:json|js|mjs|cjs|ts|tsx|jsx|html|htm|css|scss|md|swift|py|rs|go|sh|zsh|toml|yaml|yml|xml|sql|db|txt|env))(?![A-Za-z0-9_/`.-])"#
  )
  private static let pathTokenRegex = try! NSRegularExpression(
    pattern: #"(?<![A-Za-z0-9_`:])((?:~/|\{[A-Za-z0-9_]+\}/|/(?:Users|tmp|var|etc|v\d)/)[A-Za-z0-9_./{}-]+)"#
  )
  private static let dottedCodeRegex = try! NSRegularExpression(
    pattern: #"(?<![A-Za-z0-9_/`.-])([a-z][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*){2,}(?:\(\))?)(?![A-Za-z0-9_/`.-])"#
  )
  private static let sectionHeaderRegex = try! NSRegularExpression(
    pattern: #"^([A-Za-z0-9_\u4e00-\u9fa5][A-Za-z0-9_\s./()\-,\u4e00-\u9fa5]{1,56}):$"#
  )

  static func beautify(_ raw: String) -> String {
    let lines = raw.components(separatedBy: "\n")
    var out: [String] = []
    var inFence = false
    var i = 0

    while i < lines.count {
      let line = lines[i]
      let trimmed = line.trimmingCharacters(in: .whitespaces)

      if trimmed.hasPrefix("```") {
        inFence.toggle()
        out.append(line)
        i += 1
        continue
      }
      if inFence {
        out.append(line)
        i += 1
        continue
      }

      // 1. 识别未加围栏的裸代码块（常见于推理模型直接贴出的 JS/HTML/CSS/Swift 片段）
      if let lang = detectUnfencedCodeStart(trimmed),
         let blockEnd = scanUnfencedCodeBlock(lines: lines, start: i) {
        out.append("```\(lang)")
        for j in i...blockEnd { out.append(lines[j]) }
        out.append("```")
        i = blockEnd + 1
        continue
      }

      // 2. 独立小节引导行（如 "Plan:", "Text extraction:", "manifest.json (MV3, side panel):"）
      let prevBlank = i == 0 || lines[i - 1].trimmingCharacters(in: .whitespaces).isEmpty
      if prevBlank, !trimmed.isEmpty, !trimmed.hasPrefix("#"), !trimmed.hasPrefix("- "), !trimmed.hasPrefix("* "),
         !trimmed.contains("http://"), !trimmed.contains("https://") {
        let range = NSRange(trimmed.startIndex..., in: trimmed)
        if sectionHeaderRegex.firstMatch(in: trimmed, range: range) != nil,
           trimmed.split(separator: " ").count <= 7 {
          out.append("#### " + highlightInlineTokens(trimmed))
          i += 1
          continue
        }
      }

      // 3. 普通段落 / 列表项：对未包裹反引号的文件名、路径、多段 API 标识做行内代码着色
      out.append(highlightInlineTokens(line))
      i += 1
    }

    return out.joined(separator: "\n")
  }

  private static func detectUnfencedCodeStart(_ trimmed: String) -> String? {
    if trimmed.hasPrefix("async function ") || trimmed.hasPrefix("function ")
        || (trimmed.hasPrefix("const ") && (trimmed.contains("=>") || trimmed.hasSuffix("{")))
        || (trimmed.hasPrefix("export ") && trimmed.contains("{")) {
      return "js"
    }
    if trimmed.hasPrefix("<!DOCTYPE") || trimmed.hasPrefix("<html") || trimmed.hasPrefix("<style") || trimmed.hasPrefix("<script") {
      return "html"
    }
    if (trimmed.hasPrefix("body {") || trimmed.hasPrefix(":root {") || trimmed.hasPrefix("@media ")) && trimmed.hasSuffix("{") {
      return "css"
    }
    if (trimmed.hasPrefix("func ") || trimmed.hasPrefix("struct ") || trimmed.hasPrefix("enum ")) && trimmed.hasSuffix("{") {
      return "swift"
    }
    return nil
  }

  private static func scanUnfencedCodeBlock(lines: [String], start: Int) -> Int? {
    var depth = braceDelta(lines[start])
    var end = start
    var j = start + 1
    let limit = min(lines.count, start + 80)
    while j < limit {
      let raw = lines[j]
      let t = raw.trimmingCharacters(in: .whitespaces)
      if depth <= 0 && t.isEmpty { break }
      depth += braceDelta(raw)
      end = j
      if depth <= 0 && (t == "}" || t == "};" || t == "});" || t.hasPrefix("</")) {
        break
      }
      j += 1
    }
    return end > start ? end : nil
  }

  private static func braceDelta(_ line: String) -> Int {
    var delta = 0
    for ch in line {
      if ch == "{" { delta += 1 }
      else if ch == "}" { delta -= 1 }
    }
    return delta
  }

  /// 仅在反引号之外高亮文件名、路径与多段点号标识符
  private static func highlightInlineTokens(_ line: String) -> String {
    guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { return line }
    let segments = line.split(separator: "`", omittingEmptySubsequences: false)
    var rebuilt = ""
    for (idx, seg) in segments.enumerated() {
      if idx > 0 { rebuilt.append("`") }
      if idx % 2 == 1 {
        // 已在反引号内部，原样保留
        rebuilt.append(contentsOf: seg)
      } else {
        var s = String(seg)
        s = wrapMatches(in: s, regex: pathTokenRegex)
        s = wrapMatchesOutsideBackticks(in: s, regex: dottedCodeRegex)
        s = wrapMatchesOutsideBackticks(in: s, regex: fileTokenRegex)
        rebuilt.append(s)
      }
    }
    return rebuilt
  }

  private static func wrapMatchesOutsideBackticks(in text: String, regex: NSRegularExpression) -> String {
    let segs = text.split(separator: "`", omittingEmptySubsequences: false)
    var out = ""
    for (idx, seg) in segs.enumerated() {
      if idx > 0 { out.append("`") }
      if idx % 2 == 1 {
        out.append(contentsOf: seg)
      } else {
        out.append(wrapMatches(in: String(seg), regex: regex))
      }
    }
    return out
  }

  private static func wrapMatches(in text: String, regex: NSRegularExpression) -> String {
    let ns = text as NSString
    let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
    guard !matches.isEmpty else { return text }
    var out = text
    for m in matches.reversed() {
      guard m.numberOfRanges > 1, let r = Range(m.range(at: 1), in: out) else { continue }
      let token = String(out[r])
      if token.contains("://") { continue }
      out.replaceSubrange(r, with: "`\(token)`")
    }
    return out
  }
}

/// 思考过程专属卡片：清爽亮底 + 左侧彩色引导条 + 排版与语法高亮，方便人类快速扫读
private struct ThinkingBlockView: View {
  var item: TimelineItem
  var baseDirs: [String]
  var onPreview: ((PreviewTarget) -> Void)?
  var isLive: Bool

  @State private var userExpanded: Bool?
  @State private var fullExpanded = false

  /// 最新一段默认展开，历史思考默认收起成清爽摘要条，点击即展开
  private var isExpanded: Bool {
    userExpanded ?? item.isLatestThinking
  }

  private var charCountLabel: String {
    let n = item.text.count
    if n < 1_000 { return "\(n) 字" }
    return String(format: "%.1fk 字", Double(n) / 1_000.0)
  }

  private var previewLine: String {
    for raw in item.text.split(whereSeparator: \.isNewline) {
      let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      if !trimmed.isEmpty {
        return trimmed.count > 90 ? String(trimmed.prefix(90)) + "…" : trimmed
      }
    }
    return ""
  }

  private var accentColor: Color {
    .indigo
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      // 顶栏：淡彩清爽条，点击整行折叠/展开
      HStack(spacing: 7) {
        if isLive {
          ProgressView()
            .controlSize(.mini)
            .scaleEffect(0.72)
            .frame(width: 13, height: 13)
        } else {
          Image(systemName: "sparkles")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(accentColor)
            .frame(width: 13, height: 13)
        }

        Text(isLive ? "正在思考" : "思考过程")
          .font(.system(size: 11.5, weight: .semibold))
          .foregroundStyle(accentColor)

        Text(charCountLabel)
          .font(.system(size: 10.5, weight: .medium).monospacedDigit())
          .foregroundStyle(accentColor.opacity(0.85))
          .padding(.horizontal, 6)
          .padding(.vertical, 1.5)
          .background(accentColor.opacity(0.1), in: Capsule())

        if let d = item.date {
          Text(ChatTime.clock(d))
            .font(.system(size: 10.5).monospacedDigit())
            .foregroundStyle(.secondary)
        }

        if !isExpanded && !previewLine.isEmpty {
          Text(previewLine)
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.tail)
        }

        Spacer(minLength: 6)

        Button {
          NSPasteboard.general.clearContents()
          NSPasteboard.general.setString(item.text, forType: .string)
        } label: {
          Image(systemName: "doc.on.doc")
            .font(.system(size: 10.5))
            .foregroundStyle(.secondary)
            .padding(3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("复制思考内容")

        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
          .font(.system(size: 9.5, weight: .semibold))
          .foregroundStyle(.secondary)
      }
      .padding(.horizontal, 12)
      .padding(.vertical, 8)
      .background(accentColor.opacity(0.06))
      .contentShape(Rectangle())
      .onTapGesture {
        withAnimation(.easeInOut(duration: 0.16)) {
          userExpanded = !isExpanded
        }
      }

      if isExpanded {
        Rectangle()
          .fill(accentColor.opacity(0.14))
          .frame(height: 0.5)

        let formatted = ThinkingFormatter.beautify(item.text)
        let isLong = ChatMarkdown.needsFold(formatted)
        VStack(alignment: .leading, spacing: 8) {
          ChatMarkdown(
            text: formatted,
            baseDirs: baseDirs,
            onPreview: onPreview,
            fontSize: ChatLayout.messageFontSize,
            folded: isLong && !fullExpanded,
            fillWidth: true
          )
          .textSelection(.enabled)

          if isLong {
            Button {
              withAnimation(.easeInOut(duration: 0.16)) { fullExpanded.toggle() }
            } label: {
              HStack(spacing: 3) {
                Text(fullExpanded ? "收起长文" : "展开全部思考（\(charCountLabel)）")
                Image(systemName: fullExpanded ? "chevron.up" : "chevron.down")
                  .font(.system(size: 9, weight: .semibold))
              }
              .font(.caption.weight(.medium))
              .foregroundStyle(accentColor)
              .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
          }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .wallpaperGlass(.card, solid: DS.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    .overlay(
      RoundedRectangle(cornerRadius: 10, style: .continuous)
        .strokeBorder(accentColor.opacity(0.22), lineWidth: 0.85)
    )
  }
}

/// ChatMarkdown 的进程内解析缓存（T26）：按正文原文做键，NSCache 自带线程安全和内存紧张时自动清理，
/// 后台线程预解析、主线程重绘共用同一份结果。正文变了键就变，不会取到旧结果。
private final class ChatMarkdownCache: @unchecked Sendable {
  private final class BlocksBox { let value: [ChatMarkdown.Block]; init(_ v: [ChatMarkdown.Block]) { value = v } }
  private final class InlineBox { let value: AttributedString; init(_ v: AttributedString) { value = v } }
  private let blockCache: NSCache<NSString, BlocksBox> = {
    let c = NSCache<NSString, BlocksBox>()
    c.countLimit = 600
    return c
  }()
  private let inlineCache: NSCache<NSString, InlineBox> = {
    let c = NSCache<NSString, InlineBox>()
    c.countLimit = 4000
    return c
  }()

  func blocks(_ text: String) -> [ChatMarkdown.Block]? { blockCache.object(forKey: text as NSString)?.value }
  func setBlocks(_ blocks: [ChatMarkdown.Block], for text: String) {
    blockCache.setObject(BlocksBox(blocks), forKey: text as NSString)
  }
  func inline(_ text: String, bold: Bool) -> AttributedString? {
    inlineCache.object(forKey: ((bold ? "1|" : "0|") + text) as NSString)?.value
  }
  func setInline(_ value: AttributedString, for text: String, bold: Bool) {
    inlineCache.setObject(InlineBox(value), forKey: ((bold ? "1|" : "0|") + text) as NSString)
  }
}

private let markdownCache = ChatMarkdownCache()

/// 够聊天用的 Markdown：标题、列表、引用、代码块、表格按块画；行内只认 `代码`、**粗体**、~~删除线~~、[链接](地址) 和裸网址
/// （T19⑥ / T15：单个 _ * ~ 一律原样显示，路径和文件名如 `~/.haiyin`、`_ollama` 不会被当成斜体或删除线）。
/// 连续的标题 / 段落 / 列表合成一个原生 NSTextView（LinkRichText，T171），能跨段落拖选复制；链接悬停变小手、行内代码圆角底照旧。
struct ChatMarkdown: View {
  var text: String
  var baseDirs: [String] = []
  var onPreview: ((PreviewTarget) -> Void)? = nil
  /// 正文字号（群聊气泡里略小一点）
  var fontSize: CGFloat = 14.5
  var folded = false
  /// 是否撑满父容器宽度（AI 回复卡片 / 群聊卡片传 true；用户气泡传 false 保持短文本紧凑）
  var fillWidth = false
  @Environment(\.colorScheme) private var colorScheme

  private nonisolated static let foldThresholdChars = 2000
  private nonisolated static let foldThresholdLines = 80
  nonisolated static let previewChars = 1400
  nonisolated static let previewLines = 24
  nonisolated static let codeFoldThresholdLines = 25
  nonisolated static let codeFoldPreviewLines = 12

  nonisolated static func needsFold(_ text: String) -> Bool {
    text.count > foldThresholdChars || text.lazy.filter(\.isNewline).prefix(foldThresholdLines).count == foldThresholdLines
  }

  /// 计算代码块行数（空文本按 0 行计）
  nonisolated static func codeLineCount(_ code: String) -> Int {
    guard !code.isEmpty else { return 0 }
    return code.reduce(1) { $1 == "\n" ? $0 + 1 : $0 }
  }

  /// 代码块超过 25 行时默认折叠
  nonisolated static func needsCodeFold(_ code: String) -> Bool {
    codeLineCount(code) > codeFoldThresholdLines
  }

  /// 折叠状态下展示的代码前 12 行
  nonisolated static func foldedCodePreview(_ code: String) -> String {
    let lines = code.split(separator: "\n", maxSplits: codeFoldPreviewLines, omittingEmptySubsequences: false)
    return lines.prefix(codeFoldPreviewLines).joined(separator: "\n")
  }

  /// 正文行距：约 1.45 倍视觉行高（SwiftUI 与 NSTextView 共用）
  nonisolated static func bodyLineSpacing(for fontSize: CGFloat) -> CGFloat {
    max(5, (fontSize * 0.43).rounded())
  }

  enum Block: Hashable {
    case heading(Int, String), bullet(Int, String), numbered(Int, String, String), quote(String), code(String, String), para(String), rule
    case table([String], [[String]])

    var isListItem: Bool {
      switch self {
      case .bullet, .numbered: true
      default: false
      }
    }

    var isHeading: Bool {
      if case .heading = self { return true }
      return false
    }

    var size: (lines: Int, characters: Int) {
      switch self {
      case .heading(_, let text), .bullet(_, let text), .numbered(_, _, let text):
        return (1, text.count)
      case .quote(let text), .para(let text):
        return (text.filter(\.isNewline).count + 1, text.count)
      case .code(_, let text):
        return (text.filter(\.isNewline).count + 3, text.count)
      case .table(let header, let rows):
        let characters = (header + rows.flatMap { $0 }).reduce(0) { $0 + $1.count }
        return (rows.count + 2, characters)
      case .rule:
        return (1, 3)
      }
    }
  }

  /// 带缓存的块解析（T26）：同一段正文只解析一次，界面每次重绘直接取结果，不在主线程反复解析长文
  private nonisolated static func parseBlocks(_ text: String) -> [Block] {
    if let hit = markdownCache.blocks(text) { return hit }
    let parsed = parseBlocksUncached(text)
    markdownCache.setBlocks(parsed, for: text)
    return parsed
  }

  private nonisolated static func parseBlocksUncached(_ text: String) -> [Block] {
    var out: [Block] = []
    var para: [String] = []
    var code: [String]?
    var codeLang = ""
    func flush() {
      if !para.isEmpty { out.append(.para(para.joined(separator: "\n"))); para = [] }
    }
    let lines = text
      .replacingOccurrences(of: "\r\n", with: "\n")
      .replacingOccurrences(of: "\r", with: "\n")
      .components(separatedBy: "\n")
    var i = 0
    while i < lines.count {
      let raw = lines[i]
      let line = raw.trimmingCharacters(in: .whitespaces)
      i += 1
      if line.hasPrefix("```") || line.hasPrefix("~~~") {
        if let c = code {
          out.append(.code(codeLang, c.joined(separator: "\n")))
          code = nil
          codeLang = ""
        } else {
          flush()
          code = []
          codeLang = String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces)
        }
        continue
      }
      if code != nil { code!.append(raw); continue }
      if line.isEmpty { flush(); continue }
      // 表格：| 表头 | 下一行是 |---|---|
      if line.hasPrefix("|"), i < lines.count, Self.isTableSeparator(lines[i]) {
        flush()
        let header = Self.tableCells(line)
        var rows: [[String]] = []
        i += 1
        while i < lines.count {
          let l = lines[i].trimmingCharacters(in: .whitespaces)
          guard l.hasPrefix("|") else { break }
          rows.append(Self.tableCells(l))
          i += 1
        }
        out.append(.table(header, rows))
        continue
      }
      if line == "---" || line == "***" || line == "___" { flush(); out.append(.rule); continue }
      if let m = line.firstMatch(of: #/^(#{1,6})\s+(.*)$/#) { flush(); out.append(.heading(m.1.count, String(m.2))); continue }
      if let m = line.firstMatch(of: #/^[-*+]\s+(.*)$/#) {
        flush()
        let spaces = raw.prefix(while: { $0 == " " || $0 == "\t" }).reduce(0) { $0 + ($1 == "\t" ? 2 : 1) }
        out.append(.bullet(spaces / 2, String(m.1)))
        continue
      }
      if let m = line.firstMatch(of: #/^(\d+)[.)]\s+(.*)$/#) {
        flush()
        let spaces = raw.prefix(while: { $0 == " " || $0 == "\t" }).reduce(0) { $0 + ($1 == "\t" ? 2 : 1) }
        out.append(.numbered(spaces / 2, String(m.1), String(m.2)))
        continue
      }
      if line.hasPrefix(">") {
        flush()
        var quoteLines = [String(line.dropFirst()).trimmingCharacters(in: .whitespaces)]
        while i < lines.count {
          let next = lines[i].trimmingCharacters(in: .whitespaces)
          guard next.hasPrefix(">") else { break }
          quoteLines.append(String(next.dropFirst()).trimmingCharacters(in: .whitespaces))
          i += 1
        }
        out.append(.quote(quoteLines.joined(separator: "\n")))
        continue
      }
      para.append(raw)
    }
    if let c = code { out.append(.code(codeLang, c.joined(separator: "\n"))) }
    flush()
    return out
  }

  /// 左栏只显示第一行有效文字，先解析完整正文，再按显示字符截短。
  nonisolated static func plainPreview(_ text: String) -> String {
    for block in parseBlocks(text) {
      let plain: String
      switch block {
      case .heading(_, let title):
        let content = title.replacingOccurrences(of: #"\s+#+\s*$"#, with: "", options: .regularExpression)
        plain = String(inlineAttributed(content).characters)
      case .bullet(_, let item), .numbered(_, _, let item):
        let content = item.replacingOccurrences(of: #"^\[[ xX]\]\s+"#, with: "", options: .regularExpression)
        plain = String(inlineAttributed(content).characters)
      case .quote(let content), .para(let content):
        plain = String(inlineAttributed(content).characters)
      case .code(_, let code):
        plain = code
      case .table(let header, _):
        plain = header.map { String(inlineAttributed($0).characters) }.joined(separator: " ")
      case .rule:
        continue
      }
      if let line = plain.split(whereSeparator: \.isNewline)
        .lazy.map({ $0.trimmingCharacters(in: .whitespaces) }).first(where: { !$0.isEmpty }) {
        return line.count > 120 ? String(line.prefix(120)) + "…" : line
      }
    }
    return ""
  }

  /// 先按正文解析出完整的块，再选折叠内容。
  /// 首块太长时，代码和表格取完整的行，段落在行内样式解析后限制显示行数。
  private var visibleBlocks: [Block] {
    let parsed = Self.parseBlocks(text)
    guard folded, let first = parsed.first else { return parsed }
    var lines = 0
    var characters = 0
    var preview: [Block] = []
    for block in parsed {
      let size = block.size
      guard lines + size.lines <= Self.previewLines, characters + size.characters <= Self.previewChars else { break }
      preview.append(block)
      lines += size.lines
      characters += size.characters
    }
    if !preview.isEmpty { return preview }
    switch first {
    case .code(let language, let code):
      let lines = code.split(separator: "\n", maxSplits: Self.previewLines - 2, omittingEmptySubsequences: false)
      return [.code(language, lines.prefix(Self.previewLines - 2).joined(separator: "\n"))]
    case .table(let header, let rows):
      return [.table(header, Array(rows.prefix(Self.previewLines - 2)))]
    default:
      return [first]
    }
  }

  private nonisolated static func isTableSeparator(_ raw: String) -> Bool {
    let l = raw.trimmingCharacters(in: .whitespaces)
    guard l.contains("-"), l.contains("|") || l.hasPrefix("-") || l.hasPrefix(":") else { return false }
    return l.allSatisfy { $0 == "|" || $0 == "-" || $0 == ":" || $0 == " " }
  }

  private nonisolated static func tableCells(_ line: String) -> [String] {
    var l = line.trimmingCharacters(in: .whitespaces)
    if l.hasPrefix("|") { l.removeFirst() }
    if l.hasSuffix("|") && !l.hasSuffix("\\|") { l.removeLast() }
    // 认 \| 转义（单元格里要写竖线时）
    let placeholder = "\u{1F}"
    return l.replacingOccurrences(of: "\\|", with: placeholder)
      .components(separatedBy: "|")
      .map { $0.replacingOccurrences(of: placeholder, with: "|").trimmingCharacters(in: .whitespaces) }
  }

  /// 相邻两块之间的竖向间距（标题下分隔线另算，见 `headingRuleExtra`）
  nonisolated static func blockGap(previous: Block, current: Block) -> CGFloat {
    if current.isHeading { return 10 }
    if previous.isHeading { return 4 }
    if current.isListItem && previous.isListItem { return 3 }
    return 8
  }

  /// h1 / h2 标题下方：文字与分隔线间 4pt + 1pt 线（再往下的 4pt 由 blockGap 给）
  nonisolated static let headingRuleExtra: CGFloat = 5

  /// 渲染分段（T171）：连续的标题 / 段落 / 列表项合成一个文字段，用一个 NSTextView 画，能跨段拖选；
  /// 引用、代码、表格、分隔线单独画，选择在这里断开。
  enum Segment: Equatable {
    case text([Block])
    case block(Block)
  }

  nonisolated static func isRunBlock(_ block: Block) -> Bool {
    switch block {
    case .heading, .para, .bullet, .numbered: true
    default: false
    }
  }

  nonisolated static func textRuns(_ blocks: [Block]) -> [Segment] {
    var out: [Segment] = []
    var run: [Block] = []
    for block in blocks {
      if isRunBlock(block) {
        run.append(block)
      } else {
        if !run.isEmpty { out.append(.text(run)); run = [] }
        out.append(.block(block))
      }
    }
    if !run.isEmpty { out.append(.text(run)) }
    return out
  }

  /// 每个分段连同它顶部的间距（前一块是 h1 / h2 标题时加上分隔线占的高度已算在文字段视图里）
  private static func spacedSegments(_ blocks: [Block]) -> [(segment: Segment, top: CGFloat)] {
    var out: [(Segment, CGFloat)] = []
    var previous: Block?
    for segment in textRuns(blocks) {
      let first: Block
      let last: Block
      switch segment {
      case .text(let run): first = run[0]; last = run[run.count - 1]
      case .block(let block): first = block; last = block
      }
      out.append((segment, previous.map { blockGap(previous: $0, current: first) } ?? 0))
      previous = last
    }
    return out
  }

  var body: some View {
    let segments = Self.spacedSegments(visibleBlocks)
    VStack(alignment: .leading, spacing: 0) {
      ForEach(Array(segments.enumerated()), id: \.offset) { _, item in
        segmentView(item.segment)
          .padding(.top, item.top)
      }
    }
    .frame(maxWidth: fillWidth ? .infinity : nil, alignment: .leading)
    .font(.system(size: fontSize))
    .foregroundStyle(Color(nsColor: DS.markdownBody))
    .lineSpacing(Self.bodyLineSpacing(for: fontSize))
    .tint(Color.accentColor)
    .fixedSize(horizontal: false, vertical: true)
  }

  @ViewBuilder private func segmentView(_ segment: Segment) -> some View {
    switch segment {
    case .block(let block):
      blockView(block)
    case .text(let run):
      if run.count == 1, case .para(let s) = run[0] {
        // 单独一段：照旧走 Text / LinkRichText（用户气泡多是这种，省一个 NSTextView）
        inline(s)
      } else {
        runText(run)
      }
    }
  }

  /// 整个文字段一个 NSTextView：行距、段距、列表悬挂缩进、标题分隔线都在属性串和绘制里复现
  private func runText(_ run: [Block]) -> some View {
    let hasRule = run.contains { if case .heading(let level, _) = $0 { return level <= 2 }; return false }
    var trailing: CGFloat = 0
    if case .heading(let level, _) = run[run.count - 1], level <= 2 { trailing = Self.headingRuleExtra }
    return LinkRichText(
      content: Self.runAttributed(run, fontSize: fontSize),
      minHeight: fontSize + 4,
      trailingSpace: trailing,
      fillsWidth: fillWidth || hasRule,
      colorScheme: colorScheme,
      baseDirs: baseDirs,
      onPreview: onPreview,
      maxLines: folded ? Self.previewLines : nil
    )
    // NSTextView 文字左右各有 3pt 行片段内边距，往外让 3pt，正文左缘和代码块、表格对齐
    .padding(.horizontal, -LinkRichText.lineFragmentPadding)
  }

  /// 列表项缩进：每层 16pt，标记与正文间 7pt（与原 HStack 一致）
  nonisolated static let listIndentStep: CGFloat = 16
  nonisolated static let listMarkerGap: CGFloat = 7

  nonisolated static func listMarker(_ block: Block) -> (marker: String, indent: Int)? {
    switch block {
    case .bullet(let indent, _): (indent > 0 ? "◦" : "•", indent)
    case .numbered(let indent, let n, _): (n + ".", indent)
    default: nil
    }
  }

  /// 把一个文字段拼成一个属性串：块之间用带 `.markdownBlockBreak` 标记的换行隔开，
  /// 块间距放进下一块首段的 paragraphSpacingBefore（块尾行的行距由 LinkNSTextView 的排版委托去掉）。
  static func runAttributed(_ run: [Block], fontSize: CGFloat) -> NSAttributedString {
    let out = NSMutableAttributedString()
    let lineSpacing = bodyLineSpacing(for: fontSize)
    var previous: Block?
    for block in run {
      let para = NSMutableParagraphStyle()
      para.lineSpacing = lineSpacing
      var spacingBefore: CGFloat = 0
      if let previous {
        spacingBefore = blockGap(previous: previous, current: block)
        if case .heading(let level, _) = previous, level <= 2 { spacingBefore += headingRuleExtra }
        // 块分隔换行沿用上一块的段落样式，不影响上一块的排版
        let prevStyle = out.attribute(.paragraphStyle, at: out.length - 1, effectiveRange: nil) ?? para
        out.append(NSAttributedString(string: "\n", attributes: [
          .markdownBlockBreak: true,
          .paragraphStyle: prevStyle,
          .font: NSFont.systemFont(ofSize: fontSize),
        ]))
      }
      let piece: NSMutableAttributedString
      switch block {
      case .heading(let level, let s):
        let increment: CGFloat = [6, 3.5, 1.5, 0.5, 0, 0][max(0, min(5, level - 1))]
        piece = nsInline(inlineAttributed(s), fontSize: fontSize + increment, bold: true, textColor: DS.markdownStrong, paragraph: para)
        if level <= 2 {
          piece.addAttribute(.markdownHeadingRule, value: true, range: NSRange(location: 0, length: piece.length))
        }
      case .para(let s):
        piece = nsInline(inlineAttributed(s), fontSize: fontSize, bold: false, textColor: DS.markdownBody, paragraph: para)
      case .bullet(_, let s), .numbered(_, _, let s):
        let (marker, indent) = listMarker(block) ?? ("•", 0)
        let markerFont = NSFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .regular)
        let markerWidth = ceil((marker as NSString).size(withAttributes: [.font: markerFont]).width)
        let lead = CGFloat(indent) * listIndentStep
        let textStart = lead + markerWidth + listMarkerGap
        para.firstLineHeadIndent = lead
        para.headIndent = textStart
        para.tabStops = [NSTextTab(textAlignment: .left, location: textStart)]
        piece = NSMutableAttributedString(string: marker + "\t", attributes: [
          .font: markerFont,
          .foregroundColor: DS.markdownSecondary,
          .paragraphStyle: para,
        ])
        piece.append(nsInline(inlineAttributed(s), fontSize: fontSize, bold: false, textColor: DS.markdownBody, paragraph: para))
      default:
        continue
      }
      // 块间距只给块的第一段（段落内的软换行之间仍只有行距）
      if spacingBefore > 0, piece.length > 0 {
        let first = (piece.string as NSString).paragraphRange(for: NSRange(location: 0, length: 0))
        let style = (para.mutableCopy() as? NSMutableParagraphStyle) ?? para
        style.paragraphSpacingBefore = spacingBefore
        piece.addAttribute(.paragraphStyle, value: style, range: first)
      }
      out.append(piece)
      previous = block
    }
    return out
  }

  /// 行内解析结果 → NSAttributedString（粗体 semibold、行内代码等宽小 1pt 带圆角底、删除线、链接）
  static func nsInline(
    _ attributed: AttributedString, fontSize: CGFloat, bold: Bool, textColor: NSColor, paragraph: NSParagraphStyle
  ) -> NSMutableAttributedString {
    let baseFont = NSFont.systemFont(ofSize: fontSize, weight: bold ? .semibold : .regular)
    let strongFont = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
    let codeSize = max(10, fontSize - 1)
    let out = NSMutableAttributedString()
    for run in attributed.runs {
      let piece = String(attributed[run.range].characters)
      var attrs: [NSAttributedString.Key: Any] = [
        .font: baseFont,
        .foregroundColor: textColor,
        .paragraphStyle: paragraph,
      ]
      if let intent = run.inlinePresentationIntent {
        let isStrong = intent.contains(.stronglyEmphasized) || bold
        if intent.contains(.strikethrough) {
          attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
        }
        if intent.contains(.code) {
          attrs[.font] = NSFont.monospacedSystemFont(ofSize: codeSize, weight: isStrong ? .semibold : .regular)
          attrs[.foregroundColor] = DS.inlineCodeText
          attrs[.inlineCodeBackground] = DS.inlineCodeBg
        } else {
          if isStrong {
            attrs[.foregroundColor] = DS.markdownStrong
            attrs[.font] = strongFont
          }
          if intent.contains(.emphasized) {
            let current = (attrs[.font] as? NSFont) ?? baseFont
            let desc = current.fontDescriptor.withSymbolicTraits(.italic)
            attrs[.font] = NSFont(descriptor: desc, size: fontSize) ?? current
          }
        }
      }
      if let link = run.link {
        attrs[.link] = link
        attrs[.foregroundColor] = NSColor.controlAccentColor
        attrs[.cursor] = NSCursor.pointingHand
        attrs[.underlineStyle] = 0
      }
      out.append(NSAttributedString(string: piece, attributes: attrs))
    }
    return out
  }

  @ViewBuilder private func blockView(_ block: Block) -> some View {
    switch block {
    case .heading, .bullet, .numbered, .para:
      runText([block])
    case .quote(let s):
      inline(s, secondary: true)
        .frame(maxWidth: fillWidth ? .infinity : nil, alignment: .leading)
        .padding(.vertical, 7)
        .padding(.leading, 13)
        .padding(.trailing, 10)
        .background(
          RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(DS.quoteBg)
        )
        .overlay(alignment: .leading) {
          UnevenRoundedRectangle(
            topLeadingRadius: 6,
            bottomLeadingRadius: 6,
            bottomTrailingRadius: 0,
            topTrailingRadius: 0,
            style: .continuous
          )
          .fill(Color.accentColor.opacity(0.45))
          .frame(width: 3)
        }
    case .code(let lang, let s):
      ChatCodeBlock(lang: lang, code: s, fontSize: max(11.5, fontSize - 1.5))
    case .rule:
      Rectangle().fill(DS.divider).frame(height: 1).padding(.vertical, 4)
    case .table(let header, let rows):
      table(header: header, rows: rows)
    }
  }

  /// 表格列宽分配结果（纯计算，便于单测验证）
  struct TableColumnPlan: Equatable {
    let widths: [CGFloat]
    let needsHorizontalScroll: Bool
    var totalWidth: CGFloat { widths.reduce(0, +) }
  }

  /// 表格每列最小宽度（列很多时，总最小宽度超过可用宽度才退回横向滚动）
  nonisolated static let tableMinColumnWidth: CGFloat = 80
  /// 横向滚动模式下单列最大宽度（避免单列过宽要拖很久，超长仍换行不截断）
  nonisolated static let tableMaxScrollColumnWidth: CGFloat = 360
  /// 空列保底宽度
  nonisolated static let tableMinEmptyColumnWidth: CGFloat = 24

  /// 表格能放下的最小总宽度：短列取自身自然宽，长列至少保留 80pt
  nonisolated static func tableMinWidth(naturalWidths: [CGFloat]) -> CGFloat {
    naturalWidths.reduce(0) { $0 + min(max($1, tableMinEmptyColumnWidth), tableMinColumnWidth) }
  }

  /// 按各列单行自然宽度与可用宽度分配列宽：
  /// 1. 总最小宽度 > 可用宽度：退回横向滚动（超长列封顶后照常换行）；
  /// 2. 总自然宽度 <= 可用宽度：按自然宽度比例撑满可用宽度，全部单行显示；
  /// 3. 总自然宽度 > 可用宽度：短列保持自然宽单行，最宽列（或多列都宽时较宽的几列）吃掉剩余空间并换行。
  nonisolated static func tableColumnPlan(naturalWidths: [CGFloat], availableWidth: CGFloat) -> TableColumnPlan {
    guard !naturalWidths.isEmpty else {
      return TableColumnPlan(widths: [], needsHorizontalScroll: false)
    }
    let clean = naturalWidths.map { max($0, tableMinEmptyColumnWidth) }
    guard availableWidth.isFinite, availableWidth > 0 else {
      return TableColumnPlan(widths: clean, needsHorizontalScroll: false)
    }
    if tableMinWidth(naturalWidths: clean) > availableWidth {
      let widths = clean.map { min($0, tableMaxScrollColumnWidth) }
      return TableColumnPlan(widths: widths, needsHorizontalScroll: true)
    }
    let sum = clean.reduce(0, +)
    if sum <= availableWidth {
      let scale = availableWidth / sum
      return TableColumnPlan(widths: clean.map { $0 * scale }, needsHorizontalScroll: false)
    }
    // 渐进降顶（water-filling）：短列保留自然宽单行，其余宽列均匀分摊剩余空间并换行
    let sorted = clean.sorted()
    var remaining = availableWidth
    var remainingCount = clean.count
    var cap = sorted.last ?? availableWidth
    for w in sorted {
      let share = remaining / CGFloat(remainingCount)
      if w <= share {
        remaining -= w
        remainingCount -= 1
      } else {
        cap = share
        break
      }
    }
    return TableColumnPlan(widths: clean.map { min($0, cap) }, needsHorizontalScroll: false)
  }

  @ViewBuilder
  private func table(header: [String], rows: [[String]]) -> some View {
    let cols = max(header.count, rows.map(\.count).max() ?? 0)
    if cols > 0 {
      ViewThatFits(in: .horizontal) {
        tableBody(header: header, rows: rows, cols: cols, mode: .fit)
        ScrollView(.horizontal, showsIndicators: true) {
          tableBody(header: header, rows: rows, cols: cols, mode: .scrollable)
        }
      }
      .padding(.vertical, 4)
    }
  }

  private func tableBody(header: [String], rows: [[String]], cols: Int, mode: ChatMarkdownTableLayout.Mode) -> some View {
    let totalRows = 1 + rows.count
    let dividerCount = max(0, totalRows - 1)
    return ChatMarkdownTableLayout(columns: cols, rowCount: totalRows, mode: mode) {
      // 行背景（底层）
      ForEach(0..<totalRows, id: \.self) { r in
        let bg: Color = r == 0 ? DS.tableHeaderBg : ((r - 1) % 2 == 1 ? DS.tableStripeBg : .clear)
        Rectangle().fill(bg).allowsHitTesting(false)
      }
      // 行间分隔线（中层）
      ForEach(0..<dividerCount, id: \.self) { _ in
        Rectangle().fill(DS.divider).allowsHitTesting(false)
      }
      // 表头单元格
      ForEach(0..<cols, id: \.self) { c in
        tableCell(c < header.count ? header[c] : "", bold: true)
      }
      // 数据行单元格
      ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
        ForEach(0..<cols, id: \.self) { c in
          tableCell(c < row.count ? row[c] : "", bold: false)
        }
      }
    }
    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.border, lineWidth: 1))
  }

  private func tableCell(_ s: String, bold: Bool) -> some View {
    let styled = styledInlineAttributed(Self.inlineAttributed(s, bold: bold), fontSize: fontSize, baseBold: bold)
    return Text(styled)
      .font(.system(size: fontSize, weight: bold ? .semibold : .regular))
      .foregroundStyle(Color(nsColor: bold ? DS.markdownStrong : DS.markdownBody))
      .lineSpacing(Self.bodyLineSpacing(for: fontSize))
      .tint(Color.accentColor)
      .multilineTextAlignment(.leading)
      .fixedSize(horizontal: false, vertical: true)
      .textSelection(.enabled)
      .padding(.horizontal, 10)
      .padding(.vertical, 7)
  }

  /// 给 SwiftUI Text 渲染的 AttributedString 统一套用字号与字重（中文粗体用 semibold、行内代码等宽小 1pt）
  private func styledInlineAttributed(_ parsed: AttributedString, fontSize: CGFloat, baseBold: Bool) -> AttributedString {
    var out = parsed
    let codeSize = max(10, fontSize - 1)
    for run in out.runs {
      guard let intent = run.inlinePresentationIntent else { continue }
      let isStrong = intent.contains(.stronglyEmphasized) || baseBold
      if intent.contains(.code) {
        out[run.range].font = .system(size: codeSize, weight: isStrong ? .semibold : .regular, design: .monospaced)
        out[run.range].foregroundColor = Color(nsColor: DS.inlineCodeText)
        out[run.range].backgroundColor = Color(nsColor: DS.inlineCodeBg)
        var rest = intent
        rest.remove(.code)
        rest.remove(.stronglyEmphasized)
        out[run.range].inlinePresentationIntent = rest.isEmpty ? nil : rest
      } else if isStrong {
        out[run.range].font = .system(size: fontSize, weight: .semibold)
        var rest = intent
        rest.remove(.stronglyEmphasized)
        out[run.range].inlinePresentationIntent = rest.isEmpty ? nil : rest
      }
    }
    return out
  }

  /// 含链接或行内代码的块用原生 NSTextView（LinkRichText）：链接悬停变小手、行内代码绘制圆角浅底，普通文字照常可选复制
  @ViewBuilder
  private func inline(_ s: String, fontSize size: CGFloat? = nil, bold: Bool = false, secondary: Bool = false) -> some View {
    let parsed = Self.inlineAttributed(s)
    let maxLines = folded ? Self.previewLines : nil
    let size = size ?? fontSize
    let textColor = bold ? DS.markdownStrong : (secondary ? DS.markdownSecondary : DS.markdownBody)
    let needsRichText = parsed.runs.contains {
      $0.link != nil || ($0.inlinePresentationIntent?.contains(.code) ?? false)
    }
    if needsRichText {
      LinkRichText(
        content: Self.nsInline(parsed, fontSize: size, bold: bold, textColor: textColor, paragraph: Self.bodyParagraph(size)),
        minHeight: size + 4,
        colorScheme: colorScheme,
        baseDirs: baseDirs,
        onPreview: onPreview,
        maxLines: maxLines
      )
      // NSTextView 没有 SwiftUI 的首行基线，用文字排版的基线对齐列表标记。
      .alignmentGuide(.firstTextBaseline) { _ in
        NSLayoutManager().defaultBaselineOffset(for: .systemFont(ofSize: size, weight: bold ? .semibold : .regular))
      }
    } else {
      Text(styledInlineAttributed(parsed, fontSize: size, baseBold: bold))
        .font(.system(size: size, weight: bold ? .semibold : .regular))
        .foregroundStyle(Color(nsColor: textColor))
        .lineLimit(maxLines)
        .textSelection(.enabled)
    }
  }

  private static func bodyParagraph(_ size: CGFloat) -> NSParagraphStyle {
    let para = NSMutableParagraphStyle()
    para.lineSpacing = bodyLineSpacing(for: size)
    return para
  }

  /// 行内 Markdown → AttributedString。只认：`代码`、**粗体**、~~删除线~~、[文字](链接)、http(s) 裸网址、反斜杠转义。
  /// 单个 _ * ~ 原样保留（不做斜体），这样路径、文件名、变量名都能原样显示。
  /// 带缓存的行内解析（T26）：重绘时同一句话不再逐字重扫
  nonisolated static func inlineAttributed(_ s: String, bold baseBold: Bool = false) -> AttributedString {
    if let hit = markdownCache.inline(s, bold: baseBold) { return hit }
    let parsed = inlineAttributedUncached(s, bold: baseBold)
    markdownCache.setInline(parsed, for: s, bold: baseBold)
    return parsed
  }

  private nonisolated static func inlineAttributedUncached(_ s: String, bold baseBold: Bool) -> AttributedString {
    var out = AttributedString()
    var buf = ""
    var bold = false
    var strike = false
    let chars = Array(s)
    var i = 0

    func intent(code: Bool = false) -> InlinePresentationIntent {
      var it: InlinePresentationIntent = []
      if bold || baseBold { it.insert(.stronglyEmphasized) }
      if strike { it.insert(.strikethrough) }
      if code { it.insert(.code) }
      return it
    }
    func flush() {
      guard !buf.isEmpty else { return }
      var a = AttributedString(buf)
      let it = intent()
      if !it.isEmpty { a.inlinePresentationIntent = it }
      if it.contains(.stronglyEmphasized) { a.foregroundColor = Color(nsColor: DS.markdownStrong) }
      out += a
      buf = ""
    }
    func hasClosing(_ marker: [Character], from start: Int) -> Bool {
      guard start < chars.count, !chars[start].isWhitespace else { return false }
      var j = start + 1
      while j + marker.count <= chars.count {
        if Array(chars[j..<(j + marker.count)]) == marker, !chars[j - 1].isWhitespace { return true }
        j += 1
      }
      return false
    }
    func makeURL(_ raw: String) -> URL? {
      let t = raw.trimmingCharacters(in: .whitespaces)
      guard !t.isEmpty else { return nil }
      if let u = URL(string: t) { return u }
      if let enc = t.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed) { return URL(string: enc) }
      return nil
    }
    let escapable: Set<Character> = ["\\", "`", "*", "_", "~", "[", "]", "(", ")", "#", "|", "<", ">"]
    let urlStops: Set<Character> = ["）", "，", "。", "、", "；", "：", "」", "』", "》", "】", ")", "]", ">", "\"", "'", "`", "|"]

    while i < chars.count {
      let c = chars[i]
      // 反斜杠转义
      if c == "\\", i + 1 < chars.count, escapable.contains(chars[i + 1]) {
        buf.append(chars[i + 1]); i += 2; continue
      }
      // 行内代码：`...` 或 ``...``
      if c == "`" {
        var n = 0
        while i + n < chars.count && chars[i + n] == "`" { n += 1 }
        let fence = Array(repeating: Character("`"), count: n)
        var j = i + n
        var found = -1
        while j + n <= chars.count {
          if Array(chars[j..<(j + n)]) == fence && (j + n == chars.count || chars[j + n] != "`") { found = j; break }
          j += 1
        }
        if found > i + n {
          flush()
          var codeText = String(chars[(i + n)..<found])
          if codeText.count > 2, codeText.hasPrefix(" "), codeText.hasSuffix(" ") {
            codeText = String(codeText.dropFirst().dropLast())
          }
          var a = AttributedString(codeText)
          a.inlinePresentationIntent = intent(code: true)
          a.foregroundColor = Color(nsColor: DS.inlineCodeText)
          a.backgroundColor = Color(nsColor: DS.inlineCodeBg)
          out += a
          i = found + n
          continue
        }
        buf.append(contentsOf: String(fence)); i += n; continue
      }
      // **粗体**
      if c == "*", i + 1 < chars.count, chars[i + 1] == "*" {
        if bold { flush(); bold = false; i += 2; continue }
        if hasClosing(["*", "*"], from: i + 2) { flush(); bold = true; i += 2; continue }
      }
      // ~~删除线~~
      if c == "~", i + 1 < chars.count, chars[i + 1] == "~" {
        if strike { flush(); strike = false; i += 2; continue }
        if hasClosing(["~", "~"], from: i + 2) { flush(); strike = true; i += 2; continue }
      }
      // [文字](链接)
      if c == "[" {
        if let close = chars[(i + 1)...].firstIndex(of: "]"), close + 1 < chars.count, chars[close + 1] == "(",
           let paren = chars[(close + 2)...].firstIndex(of: ")"), close > i + 1 {
          let label = String(chars[(i + 1)..<close])
          let target = String(chars[(close + 2)..<paren])
          if let url = makeURL(target) {
            flush()
            var a = AttributedString(label)
            a.link = url
            let it = intent()
            if !it.isEmpty { a.inlinePresentationIntent = it }
            out += a
            i = paren + 1
            continue
          }
        }
      }
      // 裸网址
      if c == "h", (i == 0 || !(chars[i - 1].isLetter || chars[i - 1].isNumber)) {
        let rest = String(chars[i..<min(chars.count, i + 8)])
        if rest.hasPrefix("https://") || rest.hasPrefix("http://") {
          var j = i
          while j < chars.count && !chars[j].isWhitespace && !urlStops.contains(chars[j]) { j += 1 }
          while j > i, [".", ",", "!", "?", ";", ":"].contains(chars[j - 1]) { j -= 1 }
          let raw = String(chars[i..<j])
          if let url = makeURL(raw), raw.count > 8 {
            flush()
            var a = AttributedString(raw)
            a.link = url
            out += a
            i = j
            continue
          }
        }
      }
      buf.append(c)
      i += 1
    }
    flush()
    return out
  }
}

private extension NSAttributedString.Key {
  static let inlineCodeBackground = NSAttributedString.Key("HaiyinInlineCodeBackground")
  /// 文字段里块与块之间的分隔换行：这一行末尾不加行距，块间距交给下一块的 paragraphSpacingBefore
  static let markdownBlockBreak = NSAttributedString.Key("HaiyinMarkdownBlockBreak")
  /// h1 / h2 标题文字：在其末行下方 4pt 画 1pt 分隔线
  static let markdownHeadingRule = NSAttributedString.Key("HaiyinMarkdownHeadingRule")
}

extension ChatMarkdown {
  /// 逐行计算行内代码药丸的绘制矩形：按每行片段求 glyph 交集，裁掉行尾空白/换行后只包住有字的那段，
  /// 避免 `enumerateEnclosingRects` 跨行时延伸到行尾或吃进列表缩进区。
  static func inlineCodePillRects(
    layoutManager lm: NSLayoutManager,
    textContainer tc: NSTextContainer,
    textStorage ts: NSTextStorage,
    glyphRange: NSRange,
    origin: NSPoint,
    capHeight: CGFloat?
  ) -> [NSRect] {
    let visible = lm.glyphRange(for: tc)
    let clipped = NSIntersectionRange(glyphRange, visible)
    guard clipped.length > 0 else { return [] }
    let s = ts.string as NSString
    var pills: [NSRect] = []
    lm.enumerateLineFragments(forGlyphRange: clipped) { _, _, lineContainer, lineGlyphRange, _ in
      guard lineContainer === tc else { return }
      var seg = NSIntersectionRange(lineGlyphRange, clipped)
      while seg.length > 0 {
        let lastGlyph = NSMaxRange(seg) - 1
        let charIdx = lm.characterIndexForGlyph(at: lastGlyph)
        guard charIdx < s.length else { break }
        let ch = s.character(at: charIdx)
        if let scalar = UnicodeScalar(ch), CharacterSet.whitespacesAndNewlines.contains(scalar) {
          seg.length -= 1
        } else {
          break
        }
      }
      guard seg.length > 0 else { return }
      let rect = lm.boundingRect(forGlyphRange: seg, in: tc)
      guard rect.width > 0 else { return }
      let h = capHeight.map { min(rect.height, $0) } ?? rect.height
      pills.append(NSRect(
        x: rect.minX + origin.x - 2.5,
        y: rect.minY + origin.y + 0.5,
        width: rect.width + 5,
        height: max(12, h)
      ))
    }
    return pills
  }
}

/// 原生只读 NSTextView 封装：链接悬停精确显示小手指针（NSCursor.pointingHand）、行内代码圆角浅底，普通文字仍可自由划选。
/// T171 起直接接收拼好的 NSAttributedString：单块（引用、含链接 / 行内代码的段落）和整个文字段共用。
private struct LinkRichText: NSViewRepresentable {
  static let lineFragmentPadding: CGFloat = 3

  var content: NSAttributedString
  var minHeight: CGFloat
  /// 文字下方额外留白（文字段以 h1 / h2 标题收尾时给分隔线留位置）
  var trailingSpace: CGFloat = 0
  /// 宽度撑满提议宽度（含 h1 / h2 分隔线或卡片要撑满时）
  var fillsWidth = false
  var colorScheme: ColorScheme
  var baseDirs: [String]
  var onPreview: ((PreviewTarget) -> Void)?
  var maxLines: Int?

  func makeCoordinator() -> Coordinator { Coordinator() }

  func makeNSView(context: Context) -> LinkNSTextView {
    let tv = LinkNSTextView()
    tv.isEditable = false
    tv.isSelectable = true
    tv.drawsBackground = false
    tv.isVerticallyResizable = false
    tv.isHorizontallyResizable = false
    tv.textContainerInset = .zero
    tv.textContainer?.lineFragmentPadding = Self.lineFragmentPadding
    tv.textContainer?.widthTracksTextView = false
    tv.linkTextAttributes = [
      .foregroundColor: NSColor.controlAccentColor,
      .cursor: NSCursor.pointingHand,
      .underlineStyle: 0,
    ]
    tv.delegate = context.coordinator
    tv.layoutManager?.delegate = context.coordinator
    return tv
  }

  /// 将最新富文本内容与截断行数同步到 NSTextView，仅在有变化时写入并通知尺寸与光标区失效
  @discardableResult
  private func applyContent(to tv: LinkNSTextView) -> Bool {
    var changed = false
    let targetMaxLines = maxLines ?? 0
    let targetLineBreak: NSLineBreakMode = maxLines == nil ? .byWordWrapping : .byTruncatingTail
    if let tc = tv.textContainer {
      if tc.maximumNumberOfLines != targetMaxLines {
        tc.maximumNumberOfLines = targetMaxLines
        changed = true
      }
      if tc.lineBreakMode != targetLineBreak {
        tc.lineBreakMode = targetLineBreak
        changed = true
      }
    }
    if tv.attributedString() != content {
      tv.textStorage?.setAttributedString(content)
      changed = true
    }
    if changed {
      tv.invalidateIntrinsicContentSize()
      tv.window?.invalidateCursorRects(for: tv)
    }
    return changed
  }

  func updateNSView(_ tv: LinkNSTextView, context: Context) {
    context.coordinator.baseDirs = baseDirs
    context.coordinator.onPreview = onPreview
    _ = applyContent(to: tv)
    tv.needsDisplay = true
  }

  func sizeThatFits(_ proposal: ProposedViewSize, nsView tv: LinkNSTextView, context: Context) -> CGSize? {
    _ = applyContent(to: tv)
    guard let tc = tv.textContainer, let lm = tv.layoutManager else { return nil }
    let fallbackWidth = ChatLayout.readingMaxWidth
    let proposedWidth = proposal.width ?? fallbackWidth
    let maxW = proposedWidth.isFinite ? max(1, proposedWidth) : fallbackWidth
    tc.containerSize = NSSize(width: maxW, height: .greatestFiniteMagnitude)
    lm.ensureLayout(for: tc)
    let rect = lm.usedRect(for: tc)
    let width = fillsWidth ? maxW : min(maxW, ceil(rect.width) + 4)
    return CGSize(width: width, height: max(ceil(rect.height), minHeight) + trailingSpace)
  }

  final class Coordinator: NSObject, NSTextViewDelegate, NSLayoutManagerDelegate {
    var baseDirs: [String] = []
    var onPreview: ((PreviewTarget) -> Void)?

    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
      let url: URL? = (link as? URL) ?? (link as? String).flatMap(URL.init(string:))
      guard let url else { return false }
      if let onPreview, let target = PreviewTarget.from(url: url, baseDirs: baseDirs) {
        onPreview(target)
        return true
      }
      if url.isFileURL {
        let resolved = HistoryPaths.resolve(url.path)
        NSWorkspace.shared.open(URL(fileURLWithPath: resolved))
      } else {
        NSWorkspace.shared.open(url)
      }
      return true
    }

    /// 块尾行不加行距（和 SwiftUI Text 一样），块与块的距离全由 paragraphSpacingBefore 决定；其余行照段落样式的行距
    func layoutManager(
      _ layoutManager: NSLayoutManager, lineSpacingAfterGlyphAt glyphIndex: Int, withProposedLineFragmentRect rect: NSRect
    ) -> CGFloat {
      guard let ts = layoutManager.textStorage, ts.length > 0 else { return 0 }
      let s = ts.string as NSString
      let c = min(layoutManager.characterIndexForGlyph(at: glyphIndex), ts.length - 1)
      var end = c
      if s.character(at: c) != 10 {
        end = c + 1
        while end < s.length, s.character(at: end) == 32 || s.character(at: end) == 9 { end += 1 }
      }
      if end >= s.length { return 0 }
      if s.character(at: end) == 10, ts.attribute(.markdownBlockBreak, at: end, effectiveRange: nil) != nil { return 0 }
      return (ts.attribute(.paragraphStyle, at: c, effectiveRange: nil) as? NSParagraphStyle)?.lineSpacing ?? 0
    }
  }
}

/// 确保 NSTextView 在悬停链接上精准切出小手光标，并在文字底层绘制行内代码的圆角浅底
private final class LinkNSTextView: NSTextView {
  override func draw(_ dirtyRect: NSRect) {
    drawInlineCodePills()
    drawHeadingRules()
    super.draw(dirtyRect)
  }

  /// h1 / h2 标题末行下方 4pt 画 1pt 分隔线，横跨整个文字区宽度
  private func drawHeadingRules() {
    guard let ts = textStorage, let lm = layoutManager, let tc = textContainer, ts.length > 0 else { return }
    let origin = textContainerOrigin
    let padding = tc.lineFragmentPadding
    ts.enumerateAttribute(.markdownHeadingRule, in: NSRange(location: 0, length: ts.length), options: []) { val, range, _ in
      guard val != nil else { return }
      let glyphRange = lm.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
      guard glyphRange.length > 0, NSMaxRange(glyphRange) <= lm.numberOfGlyphs else { return }
      // 被折叠截断、没排出来的标题不画
      let lastGlyph = NSMaxRange(glyphRange) - 1
      guard lastGlyph < NSMaxRange(lm.glyphRange(for: tc)) else { return }
      let line = lm.lineFragmentRect(forGlyphAt: lastGlyph, effectiveRange: nil)
      let rule = NSRect(
        x: origin.x + padding,
        y: origin.y + line.maxY + 4,
        width: max(0, bounds.width - origin.x - padding * 2),
        height: 1
      )
      NSColor(DS.divider).setFill()
      rule.fill(using: .sourceOver)
    }
  }

  private func drawInlineCodePills() {
    guard let ts = textStorage, let lm = layoutManager, let tc = textContainer, ts.length > 0 else { return }
    let origin = textContainerOrigin
    NSGraphicsContext.saveGraphicsState()
    ts.enumerateAttribute(.inlineCodeBackground, in: NSRange(location: 0, length: ts.length), options: []) { val, range, _ in
      guard let color = val as? NSColor else { return }
      let glyphRange = lm.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
      guard glyphRange.length > 0 else { return }
      let font = ts.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont
      let capHeight = font.map { ceil($0.ascender - $0.descender) + 3 }
      color.setFill()
      for pill in ChatMarkdown.inlineCodePillRects(
        layoutManager: lm,
        textContainer: tc,
        textStorage: ts,
        glyphRange: glyphRange,
        origin: origin,
        capHeight: capHeight
      ) {
        NSBezierPath(roundedRect: pill, xRadius: 4, yRadius: 4).fill()
      }
    }
    NSGraphicsContext.restoreGraphicsState()
  }

  override func resetCursorRects() {
    super.resetCursorRects()
    guard let ts = textStorage, let lm = layoutManager, let tc = textContainer else { return }
    ts.enumerateAttribute(.link, in: NSRange(location: 0, length: ts.length)) { val, range, _ in
      guard val != nil else { return }
      let glyphRange = lm.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
      lm.enumerateEnclosingRects(forGlyphRange: glyphRange, withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: tc) { rect, _ in
        self.addCursorRect(rect, cursor: .pointingHand)
      }
    }
  }
}

/// 消息中提取出来的 Markdown 文档快捷预览芯片（悬停变小手，点开右侧 MarkRead 预览）
private struct DocChip: View {
  var path: String
  var onTap: () -> Void
  @State private var hover = false

  var body: some View {
    Button(action: onTap) {
      HStack(spacing: 5) {
        Image(systemName: "doc.richtext")
          .font(.system(size: 11, weight: .medium))
          .foregroundStyle(Color.accentColor)
        Text(URL(fileURLWithPath: path).lastPathComponent)
          .font(.system(size: 11.5, weight: .medium))
          .foregroundStyle(.primary)
          .lineLimit(1)
        Image(systemName: "sidebar.right")
          .font(.system(size: 10))
          .foregroundStyle(.tertiary)
      }
      .padding(.horizontal, 9)
      .padding(.vertical, 5)
      .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(hover ? DS.selectedFill : DS.subtleFill))
      .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(hover ? DS.borderStrong : DS.border, lineWidth: 0.75))
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { on in
      hover = on
      if on { NSCursor.pointingHand.push() } else { NSCursor.pop() }
    }
    .help("点击在右侧 MarkRead 预览：" + Paths.pretty(path))
  }
}

/// Markdown 表格布局：
/// - `.fit`：按各列自然宽度与可用宽度分配列宽（撑满正文宽度、长文字多行换行不截断）；
///   当 `proposal.width == nil`（供 `ViewThatFits(in: .horizontal)` 探测）时，报告表格最小宽度。
/// - `.scrollable`：列多到放不下时退回的横向滚动布局（单列封顶后照常换行不截断）。
private struct ChatMarkdownTableLayout: Layout {
  enum Mode { case fit, scrollable }

  let columns: Int
  let rowCount: Int
  let mode: Mode
  private let dividerHeight: CGFloat = 1

  struct Cache {
    var naturalWidths: [CGFloat] = []
  }

  private var dividerCount: Int { max(0, rowCount - 1) }
  private var cellStart: Int { rowCount + dividerCount }
  private var expectedSubviewCount: Int { cellStart + rowCount * columns }

  func makeCache(subviews: Subviews) -> Cache {
    Cache(naturalWidths: measureNaturalWidths(subviews: subviews))
  }

  func updateCache(_ cache: inout Cache, subviews: Subviews) {
    cache.naturalWidths = measureNaturalWidths(subviews: subviews)
  }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
    guard columns > 0, rowCount > 0, subviews.count >= expectedSubviewCount else { return .zero }
    let natural = cache.naturalWidths.count == columns ? cache.naturalWidths : measureNaturalWidths(subviews: subviews)
    let colWidths = resolvedColumnWidths(natural: natural, proposedWidth: proposal.width)
    let rowHeights = measureRowHeights(subviews: subviews, colWidths: colWidths)
    let totalWidth = colWidths.reduce(0, +)
    let totalHeight = rowHeights.reduce(0, +) + CGFloat(dividerCount) * dividerHeight
    return CGSize(width: totalWidth, height: totalHeight)
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
    guard columns > 0, rowCount > 0, subviews.count >= expectedSubviewCount else { return }
    let natural = cache.naturalWidths.count == columns ? cache.naturalWidths : measureNaturalWidths(subviews: subviews)
    let colWidths = resolvedColumnWidths(natural: natural, proposedWidth: bounds.width)
    let rowHeights = measureRowHeights(subviews: subviews, colWidths: colWidths)
    let totalWidth = colWidths.reduce(0, +)

    var colX: [CGFloat] = []
    colX.reserveCapacity(columns)
    var x: CGFloat = 0
    for w in colWidths {
      colX.append(x)
      x += w
    }

    var y = bounds.minY
    for r in 0..<rowCount {
      let rh = rowHeights[r]
      subviews[r].place(
        at: CGPoint(x: bounds.minX, y: y),
        anchor: .topLeading,
        proposal: ProposedViewSize(width: totalWidth, height: rh)
      )
      for c in 0..<columns {
        let idx = cellStart + r * columns + c
        subviews[idx].place(
          at: CGPoint(x: bounds.minX + colX[c], y: y),
          anchor: .topLeading,
          proposal: ProposedViewSize(width: colWidths[c], height: nil)
        )
      }
      y += rh
      if r < dividerCount {
        subviews[rowCount + r].place(
          at: CGPoint(x: bounds.minX, y: y),
          anchor: .topLeading,
          proposal: ProposedViewSize(width: totalWidth, height: dividerHeight)
        )
        y += dividerHeight
      }
    }
  }

  private func measureNaturalWidths(subviews: Subviews) -> [CGFloat] {
    guard columns > 0, rowCount > 0, subviews.count >= expectedSubviewCount else { return [] }
    var widths = Array(repeating: ChatMarkdown.tableMinEmptyColumnWidth, count: columns)
    for r in 0..<rowCount {
      for c in 0..<columns {
        let size = subviews[cellStart + r * columns + c].sizeThatFits(.unspecified)
        // 向上取整并留 1pt 安全余量，防止浮点误差导致单行短列意外折行
        widths[c] = max(widths[c], ceil(size.width) + 1)
      }
    }
    return widths
  }

  private func resolvedColumnWidths(natural: [CGFloat], proposedWidth: CGFloat?) -> [CGFloat] {
    switch mode {
    case .scrollable:
      return natural.map { min($0, ChatMarkdown.tableMaxScrollColumnWidth) }
    case .fit:
      guard let width = proposedWidth, width.isFinite, width > 0 else {
        // ViewThatFits(in: .horizontal) 探测理想宽度时返回表格最小宽度
        let minWidth = ChatMarkdown.tableMinWidth(naturalWidths: natural)
        return ChatMarkdown.tableColumnPlan(naturalWidths: natural, availableWidth: minWidth).widths
      }
      return ChatMarkdown.tableColumnPlan(naturalWidths: natural, availableWidth: width).widths
    }
  }

  private func measureRowHeights(subviews: Subviews, colWidths: [CGFloat]) -> [CGFloat] {
    var heights = Array(repeating: CGFloat(0), count: rowCount)
    for r in 0..<rowCount {
      var maxH: CGFloat = 0
      for c in 0..<columns {
        let h = subviews[cellStart + r * columns + c]
          .sizeThatFits(ProposedViewSize(width: colWidths[c], height: nil))
          .height
        maxH = max(maxH, ceil(h))
      }
      heights[r] = maxH
    }
    return heights
  }
}

private struct ChatCodeBlock: View {
  var lang: String
  var code: String
  var fontSize: CGFloat = 13
  @State private var copied = false
  @State private var expanded = false
  @State private var copyHover = false

  private var totalLines: Int { ChatMarkdown.codeLineCount(code) }
  private var canFold: Bool { ChatMarkdown.needsCodeFold(code) }
  private var displayedCode: String {
    (canFold && !expanded) ? ChatMarkdown.foldedCodePreview(code) : code
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 8) {
        Spacer(minLength: 0)
        if !lang.isEmpty {
          Text(lang)
            .font(.system(size: 11, weight: .medium, design: .monospaced))
            .foregroundStyle(Color(nsColor: DS.markdownSecondary))
        }
        copyButton
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 5)
      .background(DS.codeHeaderBg)
      .overlay(alignment: .bottom) { Rectangle().fill(DS.divider).frame(height: 1) }

      ScrollView(.horizontal, showsIndicators: false) {
        Text(CodeHighlighter.highlight(displayedCode, language: lang))
          .font(.system(size: fontSize, design: .monospaced))
          .lineSpacing(3.5)
          .textSelection(.enabled)
          .padding(.horizontal, 12)
          .padding(.vertical, 10)
          .frame(maxWidth: .infinity, alignment: .leading)
      }

      if canFold {
        Button {
          withAnimation(.easeInOut(duration: 0.16)) { expanded.toggle() }
        } label: {
          HStack(spacing: 4) {
            Text(expanded ? "收起代码" : "展开全部 \(totalLines) 行")
            Image(systemName: expanded ? "chevron.up" : "chevron.down")
              .font(.system(size: 9, weight: .semibold))
          }
          .font(.system(size: 11.5, weight: .medium))
          .foregroundStyle(Color.accentColor)
          .frame(maxWidth: .infinity)
          .padding(.vertical, 6)
          .background(DS.codeHeaderBg.opacity(0.65))
          .overlay(alignment: .top) { Rectangle().fill(DS.divider).frame(height: 1) }
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(DS.codeBg)
    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.border, lineWidth: 1))
  }

  private var copyButton: some View {
    Button {
      NSPasteboard.general.clearContents()
      NSPasteboard.general.setString(code, forType: .string)
      copied = true
      DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
    } label: {
      HStack(spacing: 3) {
        Image(systemName: copied ? "checkmark" : "doc.on.doc")
          .font(.system(size: 10.5))
        Text(copied ? "已复制" : "复制")
          .font(.system(size: 11, weight: .medium))
      }
      .foregroundStyle(copied ? Color.accentColor : Color(nsColor: DS.markdownSecondary))
      .padding(.horizontal, 6)
      .padding(.vertical, 2)
      .background(
        RoundedRectangle(cornerRadius: 5, style: .continuous)
          .fill(copyHover ? DS.hoverFill : Color.clear)
      )
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { copyHover = $0 }
    .help("复制代码")
  }
}

/// T191 / T192：会话运行中在输入框正上方显示的「正在做什么」状态条（最多两行 + 右端本轮计时/token）。
private struct WorkingNowBar: View {
  var activity: WorkingActivity
  var fallbackDetailLine: String? = nil
  var baseDirs: [String] = []
  var canInterrupt: Bool = false
  var interruptSent: Bool = false

  /// 文案优先级：当前工具名 → 状态详情 → 兜底「思考中…」
  static func resolveLabel(activeToolLabel: String?, detailLine: String?) -> String {
    if let l = activeToolLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !l.isEmpty {
      return l
    }
    if let d = detailLine?.trimmingCharacters(in: .whitespacesAndNewlines), !d.isEmpty {
      return d
    }
    return "思考中…"
  }

  private var label: String {
    Self.resolveLabel(activeToolLabel: activity.toolLabel, detailLine: fallbackDetailLine)
  }

  /// 第 1 行计时优先取当前进行中工具的开始时间，没有则退回本轮开始时间
  private var stepTimerDate: Date? {
    activity.stepStartedAt ?? activity.roundStartedAt
  }

  /// 第 2 行展示文本：路径类做相对/波浪号精简，命令原文保持不变
  private var displayCommand: String? {
    guard let raw = activity.command?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
      return nil
    }
    if !raw.hasPrefix("$ ") && (raw.hasPrefix("/") || raw.hasPrefix("~/")) {
      return ToolStep.relativePath(raw, bases: baseDirs)
    }
    return raw
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 3) {
      HStack(alignment: .center, spacing: 7) {
        ProgressView()
          .controlSize(.small)
          .tint(AgentState.working.color)
          .frame(width: 16, height: 16)

        Text(label)
          .font(.system(size: 13, weight: .medium))
          .foregroundStyle(.primary)
          .lineLimit(1)
          .truncationMode(.tail)
          .help(label)

        if let stepTimerDate {
          ElapsedTimerText(since: stepTimerDate, prefix: "· ", style: .units)
            .font(.system(size: 12).monospacedDigit())
            .foregroundStyle(.secondary)
            .fixedSize()
        }

        Spacer(minLength: 8)

        if activity.roundStartedAt != nil || activity.roundOutputTokens > 0 {
          HStack(spacing: 4) {
            if let roundStartedAt = activity.roundStartedAt {
              ElapsedTimerText(since: roundStartedAt, prefix: "本轮 ")
            }
            if activity.roundStartedAt != nil && activity.roundOutputTokens > 0 {
              Text("·")
            }
            if activity.roundOutputTokens > 0 {
              Text("↓ \(SessionStats.formatTokens(activity.roundOutputTokens)) tokens")
            }
          }
          .font(.system(size: 11).monospacedDigit())
          .foregroundStyle(.secondary)
          .fixedSize()
        }

        if canInterrupt {
          Text(interruptSent ? "已发送打断…" : "Esc 打断")
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(interruptSent ? Color.accentColor : .secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
              Capsule()
                .fill(interruptSent ? Color.accentColor.opacity(0.12) : DS.subtleFill)
            )
            .overlay(
              Capsule()
                .strokeBorder(interruptSent ? Color.accentColor.opacity(0.28) : DS.border, lineWidth: 0.75)
            )
            .fixedSize()
            .help("按 Esc 打断当前操作")
        }
      }

      if let displayCommand, let fullCommand = activity.command {
        Text(displayCommand)
          .font(.system(size: 11.5, design: .monospaced))
          .foregroundStyle(.secondary)
          .lineLimit(2)
          .truncationMode(.tail)
          .fixedSize(horizontal: false, vertical: true)
          .padding(.leading, 23)
          .help(fullCommand)
      }
    }
    .wallpaperPlate()
    .padding(.horizontal, 10)
    .padding(.vertical, 6)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(
      RoundedRectangle(cornerRadius: 9, style: .continuous)
        .fill(AgentState.working.color.opacity(0.08))
    )
  }
}

/// T237：新会话带开场白启动中，在输入框正上方显示的轻量启动状态条（样式与 `WorkingNowBar` 对齐）
private struct StartingNowBar: View {
  var body: some View {
    HStack(alignment: .center, spacing: 7) {
      ProgressView()
        .controlSize(.small)
        .tint(AgentState.working.color)
        .frame(width: 16, height: 16)

      Text("正在启动 AI，就绪后自动送达…")
        .font(.system(size: 13, weight: .medium))
        .foregroundStyle(.primary)
        .lineLimit(1)
        .truncationMode(.tail)

      Spacer(minLength: 8)
    }
    .wallpaperPlate()
    .padding(.horizontal, 10)
    .padding(.vertical, 6)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(
      RoundedRectangle(cornerRadius: 9, style: .continuous)
        .fill(AgentState.working.color.opacity(0.08))
    )
  }
}

/// 按会话在内存里保留输入框草稿（文字 + 附件路径），切走会话再切回来不丢，App 重启不保留。
@MainActor
final class ComposerDraftStore {
  struct Draft: Equatable {
    var text: String
    var attachments: [String]
  }

  static let shared = ComposerDraftStore()

  private var drafts: [String: Draft] = [:]

  init() {}

  func load(_ memberId: String) -> Draft {
    drafts[memberId] ?? Draft(text: "", attachments: [])
  }

  func save(_ memberId: String, text: String, attachments: [String]) {
    if text.isEmpty && attachments.isEmpty {
      drafts.removeValue(forKey: memberId)
    } else {
      drafts[memberId] = Draft(text: text, attachments: attachments)
    }
  }

  func clear(_ memberId: String) {
    drafts.removeValue(forKey: memberId)
  }
}

/// 底栏：多行输入框（回车经 `haiyin send` 原文投递，离线可恢复会话直发自动后台恢复）+ 框下方单行状态与模型/额度信息。
struct StatusFooterBar: View {
  var row: AgentRow
  var modelName: String? = nil
  var quota: QuotaInfo? = nil
  var hasActiveQuestion: Bool = false
  var onResume: (() -> Void)? = nil
  var onResumeAndSend: ((String, [String]) -> Void)? = nil
  var onOpenInTerminal: (() -> Void)? = nil
  var onInterrupt: (() -> Bool)? = nil

  /// T236：底栏左侧状态模型，仅在 `waiting` / `error` 时渲染中文提示；其余状态静默隐藏。
  struct FooterLeftStatus: Equatable {
    enum Kind: Equatable {
      case waiting
      case error
    }

    var kind: Kind
    var label: String
    var detail: String?
    var showTerminalAction: Bool
  }

  static func leftStatus(for row: AgentRow, hasActiveQuestion: Bool) -> FooterLeftStatus? {
    switch row.state {
    case .error:
      let rawError = row.errorDetail?.trimmingCharacters(in: .whitespacesAndNewlines)
      let label = (rawError?.isEmpty == false) ? rawError! : "运行出错"
      let detail: String? = row.paneSessionId == nil
        ? "切回终端查看报错，或重发消息恢复"
        : nil
      return FooterLeftStatus(
        kind: .error,
        label: label,
        detail: detail,
        showTerminalAction: row.paneSessionId != nil
      )
    case .waiting:
      let label = hasActiveQuestion ? "等你回答" : "等你批准"
      let rawDetail = row.waitingDetail?.trimmingCharacters(in: .whitespacesAndNewlines)
      let detail = (rawDetail?.isEmpty == false) ? rawDetail : nil
      return FooterLeftStatus(
        kind: .waiting,
        label: label,
        detail: detail,
        showTerminalAction: row.paneSessionId != nil
      )
    case .idle, .done, .working, .unknown, .missing:
      return nil
    }
  }

  @State private var draft: String
  @State private var attachments: [String]
  @State private var composerHeight = ComposerTextView.minHeight
  @State private var terminalHover = false

  init(
    row: AgentRow,
    modelName: String? = nil,
    quota: QuotaInfo? = nil,
    hasActiveQuestion: Bool = false,
    onResume: (() -> Void)? = nil,
    onResumeAndSend: ((String, [String]) -> Void)? = nil,
    onOpenInTerminal: (() -> Void)? = nil,
    onInterrupt: (() -> Bool)? = nil
  ) {
    self.row = row
    self.modelName = modelName
    self.quota = quota
    self.hasActiveQuestion = hasActiveQuestion
    self.onResume = onResume
    self.onResumeAndSend = onResumeAndSend
    self.onOpenInTerminal = onOpenInTerminal
    self.onInterrupt = onInterrupt
    let saved = ComposerDraftStore.shared.load(row.id)
    _draft = State(initialValue: saved.text)
    _attachments = State(initialValue: saved.attachments)
  }

  var body: some View {
    let leftStatus = Self.leftStatus(for: row, hasActiveQuestion: hasActiveQuestion)
    VStack(alignment: .leading, spacing: 6) {
      VStack(alignment: .leading, spacing: 8) {
        if !attachments.isEmpty {
          attachmentStrip
        }
        composerRow
      }
      .padding(.horizontal, 12)
      .padding(.vertical, 8)
      .wallpaperGlass(.card, solid: DS.elevated, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
      .overlay(
        RoundedRectangle(cornerRadius: 13, style: .continuous)
          .strokeBorder(row.state == .error || row.state == .waiting || row.state == .done ? row.state.color.opacity(row.state == .error ? 0.55 : 0.45) : DS.borderStrong, lineWidth: 1)
      )
      .shadow(color: DS.shadow, radius: 8, y: 2)

      if leftStatus != nil || hasTrailingMeta {
        footerInfoRow(leftStatus: leftStatus)
      }
    }
    .onAppear {
      let saved = ComposerDraftStore.shared.load(row.id)
      if draft.isEmpty && !saved.text.isEmpty { draft = saved.text }
      if attachments.isEmpty && !saved.attachments.isEmpty { attachments = saved.attachments }
      if let t = PreviewCompose.text { draft = t }
      if attachments.isEmpty { attachments = PreviewCompose.attachments }
    }
    .onChange(of: draft) { _, newValue in
      ComposerDraftStore.shared.save(row.id, text: newValue, attachments: attachments)
    }
    .onChange(of: attachments) { _, newValue in
      ComposerDraftStore.shared.save(row.id, text: draft, attachments: newValue)
    }
    .onReceive(NotificationCenter.default.publisher(for: PreviewCompose.notification)) { _ in
      if let t = PreviewCompose.text { draft = t }
    }
    .onChange(of: PendingSendStore.shared.editRequests[row.id], initial: true) { _, request in
      guard request != nil, let send = PendingSendStore.shared.takeEditRequest(row.id) else { return }
      // 输入框里已有新内容时接在后面，不覆盖
      draft = [send.text, draft].filter { !$0.isEmpty }.joined(separator: "\n")
      addAttachments(send.attachments)
    }
  }

  /// 输入框下方单行 11pt 信息栏：左侧仅在报错/等确认时显示中文提示，右侧展示模型 · 5h 额度；两侧都空时整行收起
  private func footerInfoRow(leftStatus: FooterLeftStatus?) -> some View {
    HStack(alignment: .center, spacing: 12) {
      if let status = leftStatus {
        let accent: Color = status.kind == .error ? DS.stateError : AgentState.waiting.color
        HStack(alignment: .center, spacing: 5) {
          Circle()
            .fill(accent)
            .frame(width: 6, height: 6)

          Text(status.label)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(accent)
            .fixedSize()

          if status.showTerminalAction, let id = row.paneSessionId {
            Text("·")
              .font(.system(size: 11))
              .foregroundStyle(.tertiary)
              .fixedSize()
            Button {
              if row.isHostedPty {
                onOpenInTerminal?()
              } else {
                Terminal.focus(session: id)
              }
            } label: {
              Text(terminalActionLabel)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(accent)
                .underline(terminalHover)
            }
            .buttonStyle(.plain)
            .fixedSize()
            .onHover { terminalHover = $0 }
          }

          if let detail = status.detail, !detail.isEmpty {
            Text("· \(detail)")
              .font(.system(size: 11))
              .foregroundStyle(.secondary)
              .lineLimit(1)
              .truncationMode(.tail)
              .help(detail)
          }
        }
        .wallpaperPlate()
      }

      Spacer(minLength: 10)

      if hasTrailingMeta {
        HStack(spacing: 4) {
          if let model = trimmedModel {
            Text(model)
              .font(.system(size: 11))
              .foregroundStyle(.secondary)
              .lineLimit(1)
              .truncationMode(.middle)
          }
          if trimmedModel != nil, quota?.label != nil {
            Text("·")
              .font(.system(size: 11))
              .foregroundStyle(.tertiary)
          }
          if let quota, let qLabel = quota.label {
            Text(qLabel)
              .font(.system(size: 11).monospacedDigit())
              .foregroundStyle(quotaColor(quota.level))
              .help(quota.tooltip)
          }
        }
        .fixedSize()
        .wallpaperPlate()
      }
    }
    .padding(.horizontal, 8)
    .padding(.top, 1)
  }

  private var trimmedModel: String? {
    guard let m = modelName?.trimmingCharacters(in: .whitespacesAndNewlines), !m.isEmpty else { return nil }
    return m
  }

  private var hasTrailingMeta: Bool {
    trimmedModel != nil || quota?.label != nil
  }

  private func quotaColor(_ level: Int) -> Color {
    switch level {
    case 2: .red
    case 1: .orange
    default: .secondary
    }
  }

  private var composerRow: some View {
    HStack(alignment: .bottom, spacing: 8) {
      ZStack(alignment: .topLeading) {
        ComposerTextView(
          text: $draft,
          height: $composerHeight,
          isEnabled: canCompose,
          onSubmit: submit,
          onAttach: addAttachments,
          onEscape: { onInterrupt?() ?? false }
        )
        .frame(height: composerHeight)
        if draft.isEmpty && attachments.isEmpty {
          Text(placeholder)
            .font(.system(size: 13))
            .foregroundStyle(.tertiary)
            .padding(.top, ComposerTextView.inset.height)
            .lineLimit(1)
            .allowsHitTesting(false)
        }
      }
      .padding(.horizontal, 2)
      .padding(.vertical, 2)
      .opacity(canCompose ? 1 : 0.6)

      Button(action: submit) {
        Image(systemName: "arrow.up")
          .font(.system(size: 12, weight: .bold))
          .frame(width: 28, height: 28)
          .background(Circle().fill(canSubmit ? Color.accentColor : DS.subtleFill))
          .foregroundStyle(canSubmit ? Color.white : Color.secondary)
      }
      .buttonStyle(.plain)
      .disabled(!canSubmit)
      .help("发送（回车），Shift+回车换行")
    }
  }

  /// 附件缩略图条：⌘V 粘贴 / 拖入的图片，右上角 × 删除
  private var attachmentStrip: some View {
    ScrollView(.horizontal, showsIndicators: false) {
      HStack(spacing: 8) {
        ForEach(attachments, id: \.self) { path in
          Thumb(path: path, height: 56)
            .frame(minWidth: 56, maxWidth: 112)
            .fixedSize(horizontal: true, vertical: false)
            .overlay(alignment: .topTrailing) {
              Button {
                attachments.removeAll { $0 == path }
              } label: {
                Image(systemName: "xmark.circle.fill")
                  .font(.system(size: 15))
                  .symbolRenderingMode(.palette)
                  .foregroundStyle(Color.white, Color.black.opacity(0.6))
              }
              .buttonStyle(.plain)
              .padding(3)
              .help("移除这张图")
            }
        }
      }
      .padding(.top, 2)
    }
    .frame(height: 60)
  }

  private func addAttachments(_ paths: [String]) {
    for p in paths where !attachments.contains(p) {
      attachments.append(p)
    }
  }

  /// 在线非 shell 会话可发；离线但有历史会话文件且非 Codex 工人也可直接输入发送（自动后台恢复）
  static func canCompose(row: AgentRow) -> Bool {
    guard row.tool != "shell" else { return false }
    if row.state != .missing && row.paneSessionId != nil {
      return true
    }
    return row.state == .missing && row.session != nil && !row.isCodexWorker
  }

  private var isOfflineResumable: Bool {
    row.state == .missing && row.session != nil && !row.isCodexWorker && row.tool != "shell"
  }

  private var terminalActionLabel: String {
    if row.isHostedPty { return "在终端打开" }
    return row.state == .waiting ? (hasActiveQuestion ? "去 iTerm 作答" : "去 iTerm 批准") : "去 iTerm 处理"
  }

  private var canCompose: Bool {
    Self.canCompose(row: row)
  }

  private var canSubmit: Bool {
    canCompose && (!attachments.isEmpty || !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
  }

  private var placeholder: String {
    if isOfflineResumable { return "未运行 · 直接发消息会自动在后台恢复会话" }
    if row.state == .missing { return "对方已离线，无法发送" }
    if row.paneSessionId == nil { return "没有活跃终端，无法发送" }
    if row.tool == "shell" { return "普通终端不支持直接发送，请去终端" }
    if hasActiveQuestion {
      return row.isHostedPty
        ? "AI 正在等待回答上方询问（可直接点选提交，或点「在终端打开」作答）"
        : "AI 正在等待回答上方询问（可直接点选提交，或点「去 iTerm」作答）"
    }
    switch row.state {
    case .working: return "发消息给 \(row.title)（对方正忙，会排队，停下后送达）"
    case .waiting:
      return row.isHostedPty
        ? "发消息给 \(row.title)（对方在等批准，会排队；批准请点「在终端打开」）"
        : "发消息给 \(row.title)（对方在等批准，会排队；批准请去 iTerm）"
    default: return "发消息给 \(row.title)，回车发送，Shift+回车换行"
    }
  }

  private func submit() {
    guard canSubmit else { return }
    let text = draft
    let files = attachments
    draft = ""
    attachments = []
    ComposerDraftStore.shared.clear(row.id)
    if isOfflineResumable {
      onResumeAndSend?(text, files)
    } else {
      PendingSendStore.shared.submit(memberId: row.id, text: text, attachments: files)
    }
  }

  static func detailLine(for row: AgentRow) -> String? {
    if row.state == .missing { return nil }
    if row.state == .error {
      return row.isHostedPty
        ? "可点「在终端打开」查看报错，切换账号或重新发消息后自动恢复"
        : "请切到 iTerm 查看报错，切换账号或重新发消息后自动恢复"
    }
    if row.state == .waiting, let wd = row.waitingDetail, !wd.isEmpty { return wd }
    if row.unrecognized { return row.unrecognizedHint }
    return row.lastLine
  }
}
