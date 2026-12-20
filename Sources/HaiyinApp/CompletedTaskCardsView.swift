import HaiyinCore
import SwiftUI

// MARK: - 全景「任务」页（铺满宽度、放大任务卡片、按天吸顶分组、滚底自动分页）

struct CompletedTasksPage: View {
  var cards: [CompletedTaskCard]
  var isLoading: Bool
  var range: AssistantTimelineRange

  @State private var selectedProject: String? = nil
  @State private var sort: CompletedTaskSort = .completedAt
  @State private var visibleLimit: Int = CompletedTasksQuery.pageSize
  @State private var activeDetailCard: CompletedTaskCard? = nil

  private let gridColumns: [GridItem] = [
    GridItem(.adaptive(minimum: 360), spacing: 14, alignment: .top),
  ]

  private var projectFilters: [CompletedProjectFilterItem] {
    CompletedTasksQuery.projectFilters(for: cards)
  }

  private var filteredCards: [CompletedTaskCard] {
    CompletedTasksQuery.filteredAndSorted(cards, project: selectedProject, sort: sort)
  }

  private var pageResult: (items: [CompletedTaskCard], remaining: Int, hasMore: Bool) {
    CompletedTasksQuery.paginate(filteredCards, limit: visibleLimit)
  }

  private var dayGroups: [CompletedTaskDayGroup] {
    guard sort == .completedAt else { return [] }
    let counts = CompletedTasksQuery.dayCounts(for: filteredCards)
    return CompletedTasksQuery.groupByDay(pageResult.items, totalCountsByDay: counts)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      // 顶部单行筛选条：项目胶囊（横向滚动）+ 排序切换
      filterHeaderBar
      Rectangle().fill(DS.divider).frame(height: 1)

      // 主内容区：铺满宽度，左右各 20pt 边距
      Group {
        if isLoading && cards.isEmpty {
          VStack(spacing: 10) {
            ProgressView()
              .controlSize(.regular)
            Text("正在加载\(range.title)已完成任务…")
              .font(.callout)
              .foregroundStyle(.secondary)
          }
          .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if filteredCards.isEmpty {
          ContentUnavailableView(
            cards.isEmpty ? "\(range.title)还没有已完成任务" : "当前项目筛选下没有已完成任务",
            systemImage: "checkmark.rectangle.stack",
            description: Text(cards.isEmpty
              ? "当大脑合并工人任务或触发发版后，这里会按完成时间倒序以紧凑卡片展示。"
              : "可切换到「全部」项目或放宽右上角时间范围查看。")
          )
          .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
          ScrollView {
            Group {
              if sort == .completedAt {
                LazyVStack(alignment: .leading, spacing: 14, pinnedViews: [.sectionHeaders]) {
                  ForEach(dayGroups) { group in
                    Section {
                      LazyVGrid(columns: gridColumns, spacing: 14) {
                        ForEach(group.cards) { card in
                          cardTile(card)
                        }
                      }
                    } header: {
                      daySectionHeader(group)
                    }
                  }
                  if pageResult.hasMore {
                    loadMoreSentinel
                  }
                }
              } else {
                LazyVStack(alignment: .leading, spacing: 14) {
                  LazyVGrid(columns: gridColumns, spacing: 14) {
                    ForEach(pageResult.items) { card in
                      cardTile(card)
                    }
                  }
                  if pageResult.hasMore {
                    loadMoreSentinel
                  }
                }
                .padding(.top, 12)
              }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 16)
          }
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .wallpaperPageBackground()
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .wallpaperPageBackground()
    .onChange(of: range) { _, _ in
      selectedProject = nil
      visibleLimit = CompletedTasksQuery.pageSize
    }
    .onChange(of: selectedProject) { _, _ in
      visibleLimit = CompletedTasksQuery.pageSize
    }
    .onChange(of: sort) { _, _ in
      visibleLimit = CompletedTasksQuery.pageSize
    }
    .onChange(of: cards.map(\.project)) { _, newProjects in
      if let sel = selectedProject, !newProjects.contains(sel) {
        selectedProject = nil
        visibleLimit = CompletedTasksQuery.pageSize
      }
    }
    .sheet(item: $activeDetailCard) { card in
      CompletedTaskDetailSheet(card: card, range: range)
    }
  }

  private var filterHeaderBar: some View {
    HStack(spacing: 10) {
      if !projectFilters.isEmpty {
        ScrollView(.horizontal, showsIndicators: false) {
          HStack(spacing: 6) {
            ForEach(projectFilters) { item in
              filterPill(item)
            }
          }
          .padding(.vertical, 1)
        }
      } else {
        Text("已完成任务")
          .font(.system(size: 12, weight: .semibold))
          .foregroundStyle(.secondary)
        Spacer(minLength: 8)
      }

      if isLoading && !cards.isEmpty {
        ProgressView()
          .controlSize(.mini)
          .help("正在后台更新\(range.title)任务数据…")
      }

      Picker("排序", selection: $sort) {
        ForEach(CompletedTaskSort.allCases) { s in
          Text(s.title).tag(s)
        }
      }
      .pickerStyle(.segmented)
      .labelsHidden()
      .controlSize(.small)
      .frame(width: 224)
      .fixedSize()
    }
    .padding(.horizontal, 20)
    .padding(.vertical, 7)
    .wallpaperSurfaceBackground()
  }

  private func daySectionHeader(_ group: CompletedTaskDayGroup) -> some View {
    HStack(spacing: 6) {
      Text(group.headerTitle)
        .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
        .foregroundStyle(.secondary)
      Spacer(minLength: 0)
    }
    .padding(.top, 8)
    .padding(.bottom, 4)
    .frame(maxWidth: .infinity, alignment: .leading)
    .wallpaperPageBackground()
  }

  private var loadMoreSentinel: some View {
    HStack(spacing: 6) {
      ProgressView()
        .controlSize(.mini)
      Text("正在加载更多（还有 \(pageResult.remaining) 项）…")
        .font(.system(size: 11).monospacedDigit())
        .foregroundStyle(.tertiary)
    }
    .frame(maxWidth: .infinity)
    .padding(.vertical, 10)
    .id("load-more-\(pageResult.items.count)")
    .onAppear {
      if pageResult.hasMore {
        visibleLimit += CompletedTasksQuery.pageSize
      }
    }
  }

  private func cardTile(_ card: CompletedTaskCard) -> some View {
    CompletedTaskCardTile(card: card) {
      activeDetailCard = card
    }
  }

  private func filterPill(_ item: CompletedProjectFilterItem) -> some View {
    let active = selectedProject == item.project
    let tint: Color = {
      if let name = item.colorName { return Color.named(name) }
      if let idx = item.colorIndex { return AssistantTimelineData.laneColor(idx, isGlobal: false) }
      return DS.roleAssistant
    }()

    return Button {
      withAnimation(.easeInOut(duration: 0.14)) {
        selectedProject = item.project
      }
    } label: {
      HStack(spacing: 5) {
        if item.project != nil {
          Circle()
            .fill(tint)
            .frame(width: 6.5, height: 6.5)
        }
        Text(item.displayName)
          .font(.system(size: 11.5, weight: active ? .semibold : .medium))
          .foregroundStyle(active ? .primary : .secondary)
          .lineLimit(1)
        Text("\(item.count)")
          .font(.system(size: 10, weight: .semibold).monospacedDigit())
          .foregroundStyle(active ? tint : .secondary)
          .padding(.horizontal, 5)
          .padding(.vertical, 1)
          .background(Capsule().fill(active ? tint.opacity(0.14) : DS.subtleFill))
      }
      .padding(.horizontal, 9)
      .padding(.vertical, 4)
      .background(
        Capsule().fill(active ? DS.selectedFill : DS.subtleFill.opacity(0.65))
      )
      .overlay(
        Capsule().strokeBorder(active ? tint.opacity(0.4) : DS.border, lineWidth: active ? 1 : 0.6)
      )
    }
    .buttonStyle(.plain)
  }
}

// MARK: - 单张已完成任务卡片（顶行元信息 + 2 行标题 + 底行执行信息）

private struct CompletedTaskCardTile: View {
  var card: CompletedTaskCard
  var onTap: () -> Void
  @State private var isHovered = false

  private var projectTint: Color {
    if let name = card.projectColorName {
      return Color.named(name)
    }
    return AssistantTimelineData.laneColor(card.projectColorIndex, isGlobal: false)
  }

  private var toolTint: Color {
    MemberVisual.toolTint(card.tool.rawValue)
  }

  private var completedTimeText: String {
    CompletedTasksQuery.completedTimeText(card.completedAt)
  }

  private var durationText: String {
    TokenFormat.duration(card.durationSeconds) ?? "—"
  }

  private var tokenText: String {
    if let u = card.usage, u.totalTokens > 0 {
      return TokenFormat.compact(u.totalTokens)
    }
    return "—"
  }

  private var executorSummary: String {
    if card.participants.count > 1 {
      return "\(card.agentDisplayName) 等\(card.participants.count)人"
    }
    return card.agentDisplayName
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      // 第 1 行：项目色点 + 工作区中文名 + 任务编号 + 发版/返工小标签 + 右侧完成时间
      HStack(spacing: 6) {
        Circle()
          .fill(projectTint)
          .frame(width: 7.5, height: 7.5)

        Text(card.projectDisplayName)
          .font(.system(size: 12, weight: .medium))
          .foregroundStyle(.secondary)
          .lineLimit(1)
          .truncationMode(.tail)

        if let code = card.taskCode, !code.isEmpty {
          Text(code)
            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(DS.subtleFill))
            .fixedSize()
        }

        if card.isDeploy {
          Text("发版")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(DS.roleQA)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(Capsule().fill(DS.roleQA.opacity(0.14)))
            .fixedSize()
        }

        if card.reworkCount > 0 {
          Text("返工 \(card.reworkCount)")
            .font(.system(size: 11, weight: .semibold).monospacedDigit())
            .foregroundStyle(DS.quotaWarning)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(Capsule().fill(DS.quotaWarning.opacity(0.14)))
            .fixedSize()
            .help("共合并 \(card.mergeCount) 次（含 \(card.reworkCount) 次返工）")
        }

        Spacer(minLength: 4)

        Text(completedTimeText)
          .font(.system(size: 12).monospacedDigit())
          .foregroundStyle(.secondary)
          .fixedSize()
      }

      // 第 2 行：任务名，允许 2 行，悬停显示全文
      Text(card.title)
        .font(.system(size: 15, weight: .semibold))
        .foregroundStyle(.primary)
        .lineLimit(2)
        .truncationMode(.tail)
        .frame(maxWidth: .infinity, alignment: .leading)
        .help(card.title)

      // 第 3 行：工具小图标 + 执行人、耗时、Token，全部次要色一行排开
      HStack(spacing: 6) {
        Image(systemName: MemberVisual.toolSymbol(card.tool.rawValue) ?? "terminal")
          .font(.system(size: 11.5, weight: .semibold))
          .foregroundStyle(toolTint)

        Text(executorSummary)
          .font(.system(size: 12))
          .foregroundStyle(.secondary)
          .lineLimit(1)
          .truncationMode(.tail)

        Spacer(minLength: 4)

        Text(durationText)
          .font(.system(size: 12).monospacedDigit())
          .foregroundStyle(card.durationSeconds != nil ? .secondary : .tertiary)
          .fixedSize()

        Text("·")
          .font(.system(size: 11.5))
          .foregroundStyle(.tertiary)

        HStack(spacing: 3) {
          Image(systemName: "flame")
            .font(.system(size: 10.5))
            .foregroundStyle(card.usage != nil ? DS.roleAssistant.opacity(0.85) : .secondary.opacity(0.45))
          Text(tokenText)
            .font(.system(size: 12).monospacedDigit())
            .foregroundStyle(card.usage != nil ? .secondary : .tertiary)
        }
        .fixedSize()
        .help(card.tokenNote ?? (card.usage.map { u in
          var parts = ["合计 \(TokenFormat.exact(u.totalTokens))（输入 \(TokenFormat.exact(u.inputTokens)) · 输出 \(TokenFormat.exact(u.outputTokens))"]
          if u.cacheReadTokens > 0 { parts.append("缓存读 \(TokenFormat.exact(u.cacheReadTokens))") }
          if u.cacheWriteTokens > 0 { parts.append("缓存写 \(TokenFormat.exact(u.cacheWriteTokens))") }
          return parts.joined(separator: " · ") + "）"
        } ?? "暂无本地 token 记录"))
      }
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 12)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(
      RoundedRectangle(cornerRadius: 12, style: .continuous)
        .fill(isHovered ? DS.hoverFill : DS.surface)
    )
    .overlay(
      RoundedRectangle(cornerRadius: 12, style: .continuous)
        .strokeBorder(isHovered ? projectTint.opacity(0.45) : DS.border, lineWidth: isHovered ? 1 : 0.75)
    )
    .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    .onHover { isHovered = $0 }
    .onTapGesture { onTap() }
  }
}

// MARK: - 卡片完整详情弹窗

private struct CompletedTaskDetailSheet: View {
  var card: CompletedTaskCard
  var range: AssistantTimelineRange
  @Environment(\.dismiss) private var dismiss

  private var projectTint: Color {
    if let name = card.projectColorName {
      return Color.named(name)
    }
    return AssistantTimelineData.laneColor(card.projectColorIndex, isGlobal: false)
  }

  private var toolTint: Color {
    MemberVisual.toolTint(card.tool.rawValue)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      // 顶部标题栏
      HStack(spacing: 8) {
        HStack(spacing: 5) {
          Image(systemName: card.projectIcon)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(projectTint)
          Text(card.projectDisplayName)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(projectTint)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Capsule().fill(projectTint.opacity(0.13)))

        if card.isDeploy {
          HStack(spacing: 3) {
            Image(systemName: "shippingbox.fill").font(.system(size: 9.5))
            Text("发版").font(.system(size: 11, weight: .semibold))
          }
          .foregroundStyle(DS.roleQA)
          .padding(.horizontal, 7)
          .padding(.vertical, 3)
          .background(Capsule().fill(DS.roleQA.opacity(0.14)))
        }

        if let code = card.taskCode, !code.isEmpty {
          Text(code)
            .font(.system(size: 11, weight: .bold, design: .monospaced))
            .foregroundStyle(.primary)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Capsule().fill(DS.subtleFill))
        }

        if card.reworkCount > 0 {
          Text("共 \(card.mergeCount) 次合并（返工 \(card.reworkCount) 次）")
            .font(.system(size: 10.5, weight: .medium).monospacedDigit())
            .foregroundStyle(DS.quotaWarning)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Capsule().fill(DS.quotaWarning.opacity(0.14)))
        }

        Spacer()

        Button {
          dismiss()
        } label: {
          Image(systemName: "xmark")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
            .frame(width: 24, height: 24)
            .background(Circle().fill(DS.subtleFill))
        }
        .buttonStyle(.plain)
        .keyboardShortcut(.cancelAction)
      }
      .padding(.horizontal, 20)
      .padding(.vertical, 14)

      Rectangle().fill(DS.divider).frame(height: 1)

      ScrollView {
        VStack(alignment: .leading, spacing: 16) {
          // 完整标题与来源
          VStack(alignment: .leading, spacing: 5) {
            Text(card.title)
              .font(.system(size: 16, weight: .bold))
              .foregroundStyle(.primary)
              .textSelection(.enabled)
            Text("标题来源：\(card.titleSource.label) · 范围：\(range.title)")
              .font(.system(size: 11))
              .foregroundStyle(.tertiary)
          }

          // 关键指标 2x2 网格
          let cols = [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)]
          LazyVGrid(columns: cols, spacing: 10) {
            detailStatBox(
              title: "开始 → 完成",
              value: CompletedTasksQuery.timeRangeText(startedAt: card.startedAt, completedAt: card.completedAt, range: range),
              sub: "起：\(CompletedTasksQuery.fullDateTime(card.startedAt)) ｜ 止：\(CompletedTasksQuery.fullDateTime(card.completedAt))"
            )
            detailStatBox(
              title: "累计耗时",
              value: TokenFormat.durationPrecise(card.durationSeconds),
              sub: card.isDurationOutlier
                ? "超过 3 小时异常值（不入平均耗时）"
                : (card.startedAt == nil ? "缺少可信派活时间，不猜测耗时" : "按可信派活至完成统计")
            )
            detailStatBox(
              title: "工具与执行人",
              value: "\(card.tool.displayName) · \(card.agentDisplayName)",
              sub: executorDetailSub
            )
            detailStatBox(
              title: "单任务 Token",
              value: card.usage.map { TokenFormat.compact($0.totalTokens) } ?? "—",
              sub: tokenDetailSub
            )
          }

          // 历次完成记录
          VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
              Text(card.isDeploy ? "发版记录" : "完成与合并记录")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.primary)
              Text("\(card.records.count) 条")
                .font(.system(size: 10.5).monospacedDigit())
                .foregroundStyle(.secondary)
            }

            VStack(spacing: 8) {
              ForEach(Array(card.records.enumerated()), id: \.element.id) { idx, rec in
                recordRow(rec, index: idx + 1)
              }
            }
          }
        }
        .padding(20)
      }
    }
    .frame(width: 560, height: 480)
    .background(DS.surface)
  }

  private var executorDetailSub: String {
    var parts: [String] = []
    if card.role != .none { parts.append("角色：\(card.role.label)") }
    if card.isDeletedMember { parts.append("历史成员（已移除登记）") }
    if card.participants.count > 1 {
      parts.append("参与：\(card.participants.joined(separator: "、"))")
    }
    return parts.isEmpty ? "成员 ID：\(card.agentId)" : parts.joined(separator: " · ")
  }

  private var tokenDetailSub: String {
    if let u = card.usage {
      var parts = ["入 \(TokenFormat.exact(u.inputTokens)) · 出 \(TokenFormat.exact(u.outputTokens))"]
      if u.cacheReadTokens > 0 { parts.append("缓 \(TokenFormat.compact(u.cacheReadTokens))") }
      if u.turns > 0 { parts.append("\(u.turns) 轮") }
      if let m = u.model, !m.isEmpty { parts.append(m) }
      return parts.joined(separator: " · ")
    }
    return card.tokenNote ?? "暂无本地 token 记录"
  }

  private func detailStatBox(title: String, value: String, sub: String) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(title)
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(.secondary)
      Text(value)
        .font(.system(size: 14, weight: .bold, design: .rounded).monospacedDigit())
        .foregroundStyle(.primary)
        .lineLimit(2)
        .textSelection(.enabled)
      Text(sub)
        .font(.system(size: 10.5))
        .foregroundStyle(.tertiary)
        .lineLimit(2)
    }
    .padding(11)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(DS.canvas))
    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(DS.border, lineWidth: 0.75))
  }

  private func recordRow(_ rec: CompletedTaskEventRecord, index: Int) -> some View {
    VStack(alignment: .leading, spacing: 5) {
      HStack(spacing: 6) {
        Text("#\(index)")
          .font(.system(size: 10, weight: .bold, design: .monospaced))
          .foregroundStyle(.secondary)
          .padding(.horizontal, 5)
          .padding(.vertical, 1)
          .background(Capsule().fill(DS.subtleFill))

        Text(rec.kind == "deploy" ? "发版" : "合并")
          .font(.system(size: 10.5, weight: .semibold))
          .foregroundStyle(rec.kind == "deploy" ? DS.roleQA : DS.quotaNormal)

        Text(CompletedTasksQuery.fullDateTime(rec.date))
          .font(.system(size: 11).monospacedDigit())
          .foregroundStyle(.secondary)

        if let dur = TokenFormat.duration(rec.durationSeconds) {
          Text("· 耗时 \(dur)")
            .font(.system(size: 10.5).monospacedDigit())
            .foregroundStyle(.secondary)
        }

        Spacer()

        if let commit = rec.commit, !commit.isEmpty {
          Text(String(commit.prefix(8)))
            .font(.system(size: 10, design: .monospaced))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(RoundedRectangle(cornerRadius: 4).fill(DS.subtleFill))
        }
      }

      HStack(spacing: 6) {
        Image(systemName: MemberVisual.toolSymbol(rec.tool.rawValue) ?? "terminal")
          .font(.system(size: 10))
          .foregroundStyle(toolTint)
        Text("\(rec.tool.displayName) · \(rec.agentDisplayName)")
          .font(.system(size: 11, weight: .medium))
          .foregroundStyle(.primary)
        if let by = rec.by, !by.isEmpty {
          Text("· 操作：\(by)")
            .font(.system(size: 10.5))
            .foregroundStyle(.tertiary)
        }
      }

      if !rec.rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        Text(rec.rawText)
          .font(.system(size: 11.5))
          .foregroundStyle(.secondary)
          .textSelection(.enabled)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .padding(10)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(DS.canvas))
    .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(DS.border, lineWidth: 0.75))
  }
}
