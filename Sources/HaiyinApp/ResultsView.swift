import HaiyinCore
import SwiftUI

// MARK: - 全景「成果」页（图表为主、少字、高颜值双主题工作量与 token 看板）

struct AssistantResultsView: View {
  var snapshot: ResultsSnapshot
  var isLoading: Bool
  var range: AssistantTimelineRange

  enum ProjectMetric: String, CaseIterable, Identifiable {
    case tokens
    case tasks
    case duration
    var id: String { rawValue }
    var title: String {
      switch self {
      case .tokens: "按 Token"
      case .tasks: "按任务"
      case .duration: "按耗时"
      }
    }
  }

  enum EntryFilter: String, CaseIterable, Identifiable {
    case all
    case tasks
    case overhead
    var id: String { rawValue }
    var title: String {
      switch self {
      case .all: "全部"
      case .tasks: "任务"
      case .overhead: "大脑与投产"
      }
    }
  }

  enum EntrySort: String, CaseIterable, Identifiable {
    case tokens
    case time
    case duration
    var id: String { rawValue }
    var title: String {
      switch self {
      case .tokens: "最费 Token"
      case .time: "完成时刻"
      case .duration: "耗时最长"
      }
    }
  }

  enum DailyDurationMode: String, CaseIterable, Identifiable {
    case total
    case average
    var id: String { rawValue }
    var title: String {
      switch self {
      case .total: "累计"
      case .average: "日均"
      }
    }
  }

  @State private var projectMetric: ProjectMetric = .tokens
  @State private var selectedProject: String? = nil
  @State private var hoveredProject: String? = nil
  @State private var entryFilter: EntryFilter = .all
  @State private var entrySort: EntrySort = .tokens
  @State private var dailyDurationMode: DailyDurationMode = .total

  private var filteredEntries: [WorkEntry] {
    var list = snapshot.entries
    if let p = selectedProject {
      list = list.filter { $0.project == p }
    }
    switch entryFilter {
    case .all: break
    case .tasks: list = list.filter { $0.category == .task }
    case .overhead: list = list.filter { $0.category != .task }
    }
    switch entrySort {
    case .tokens:
      list.sort { a, b in
        let ta = a.usage?.totalTokens ?? -1
        let tb = b.usage?.totalTokens ?? -1
        if ta != tb { return ta > tb }
        return a.date > b.date
      }
    case .time:
      list.sort { $0.date > $1.date }
    case .duration:
      list.sort { a, b in
        let da = a.durationSeconds ?? -1
        let db = b.durationSeconds ?? -1
        if da != db { return da > db }
        return (a.usage?.totalTokens ?? -1) > (b.usage?.totalTokens ?? -1)
      }
    }
    return list
  }

  private var maxEntryTokens: Int {
    filteredEntries.compactMap { $0.usage?.totalTokens }.max() ?? 1
  }

  var body: some View {
    Group {
      if isLoading && snapshot.isEmpty {
        VStack(spacing: 12) {
          ProgressView()
            .controlSize(.regular)
          Text("正在统计\(range.title)成果与本地会话 token…")
            .font(.callout)
            .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .wallpaperPageBackground()
      } else if snapshot.isEmpty {
        ContentUnavailableView(
          "\(range.title)还没有记录到工作成果",
          systemImage: "chart.bar.doc.horizontal",
          description: Text("当大脑合并工人任务、触发发版，或本机 AI 产生会话记录后，这里会自动以图表呈现工作量与 token 消耗。")
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .wallpaperPageBackground()
      } else {
        ScrollView {
          VStack(alignment: .leading, spacing: 14) {
            // 第一层：4 张大数字 KPI 卡（完成任务 / 涉及项目 / 累计耗时 / Token）
            kpiGrid

            // 第一点五层：多日趋势三连折线图（每日任务数量 / 每日任务耗时 / 每日 Token 消耗）
            if !range.isSingleDay(), !snapshot.dailyDurations.isEmpty {
              multiDayTrendsSection
            }

            // 第二层：左右双栏图表（按项目环形+条形图 / 按工具与角色构成）
            ViewThatFits(in: .horizontal) {
              HStack(alignment: .top, spacing: 14) {
                projectChartCard
                  .frame(maxWidth: .infinity)
                toolAndRoleCard
                  .frame(width: 400)
              }
              .frame(minWidth: 860)

              VStack(spacing: 14) {
                projectChartCard
                toolAndRoleCard
              }
            }

            // 第三层：任务耗时分析模块（按项目 / 按工具平均耗时 + 耗时分布与趋势）
            durationAnalysisSection

            // 第四层：任务与会话消耗排行（带内联条形图）
            entriesRankCard

            // 底部口径与数据来源脚注
            footnoteBar
          }
          .padding(.horizontal, 24)
          .padding(.vertical, 18)
          .frame(maxWidth: 1140, alignment: .leading)
          .frame(maxWidth: .infinity)
        }
        .wallpaperPageBackground()
      }
    }
    .onChange(of: snapshot.range) { _, _ in
      selectedProject = nil
      hoveredProject = nil
    }
  }

  // MARK: - 1. 顶部 4 张 KPI 数字卡（完成任务 / 涉及项目 / 累计耗时 / 消耗 Token）

  private var kpiGrid: some View {
    let cols = [
      GridItem(.flexible(), spacing: 12),
      GridItem(.flexible(), spacing: 12),
      GridItem(.flexible(), spacing: 12),
      GridItem(.flexible(), spacing: 12),
    ]
    let taskCount = snapshot.completedCards.isEmpty ? snapshot.completedTasks : snapshot.completedUniqueTaskCount
    let involvedProjectNames: [String] = {
      var seen = Set<String>()
      var names: [String] = []
      for c in snapshot.completedCards {
        if seen.insert(c.project).inserted { names.append(c.projectDisplayName) }
      }
      if names.isEmpty {
        names = snapshot.projects.map(\.displayName)
      }
      return names
    }()
    let involvedProjectColors: [Color] = {
      var seen = Set<String>()
      var list: [Color] = []
      for c in snapshot.completedCards {
        if seen.insert(c.project).inserted {
          list.append(c.projectColorName.map { Color.named($0) } ?? projectColor(c.projectColorIndex))
        }
      }
      if list.isEmpty {
        list = snapshot.projects.map { projectColor($0.colorIndex) }
      }
      return list
    }()

    return LazyVGrid(columns: cols, spacing: 12) {
      // 卡 1：完成任务（发版部署、返工与出动 AI 保留为副信息）
      kpiCard(
        title: "完成任务",
        icon: "checkmark.seal.fill",
        tint: DS.quotaNormal,
        value: "\(taskCount)",
        unit: "件"
      ) {
        HStack(spacing: 5) {
          if snapshot.deployCount > 0 {
            Text("发版 \(snapshot.deployCount) 次")
              .foregroundStyle(DS.roleQA)
            Text("·").foregroundStyle(.tertiary)
          }
          Text("出动 \(snapshot.activeAgentCount) 位 AI")
            .foregroundStyle(.secondary)
          if snapshot.totalReworkCount > 0 {
            Text("·").foregroundStyle(.tertiary)
            Text("返工 \(snapshot.totalReworkCount)")
              .foregroundStyle(.secondary)
          }
        }
        .font(.system(size: 11).monospacedDigit())
        .lineLimit(1)
        .truncationMode(.tail)
      }
      .help(completedSummaryTooltip)

      // 卡 2：涉及项目（项目色点 + 项目中文名列表）
      kpiCard(
        title: "涉及项目",
        icon: "square.stack.3d.up.fill",
        tint: DS.roleWorker,
        value: "\(snapshot.involvedProjectCount)",
        unit: "个"
      ) {
        if !involvedProjectNames.isEmpty {
          HStack(spacing: 6) {
            HStack(spacing: 3.5) {
              ForEach(Array(involvedProjectColors.prefix(5).enumerated()), id: \.offset) { _, color in
                Circle()
                  .fill(color)
                  .frame(width: 7, height: 7)
              }
            }
            Text(involvedProjectNames.prefix(4).joined(separator: " · "))
              .font(.system(size: 11))
              .foregroundStyle(.secondary)
              .lineLimit(1)
              .truncationMode(.tail)
          }
        } else {
          Text("\(range.title)暂无涉及项目")
            .font(.system(size: 11))
            .foregroundStyle(.tertiary)
        }
      }
      .help(involvedProjectsTooltip(names: involvedProjectNames))

      // 卡 3：累计耗时（原有均值、中位、环比与剔超 3h 保留为副信息）
      durationKpiCard

      // 卡 4：总消耗 Token（入/出比例条与明细）
      let hasToken = snapshot.totalUsage.totalTokens > 0
      kpiCard(
        title: "消耗 Token",
        icon: "flame.fill",
        tint: DS.roleAssistant,
        value: hasToken ? TokenFormat.compact(snapshot.totalUsage.totalTokens) : "—",
        unit: nil
      ) {
        if hasToken {
          let total = max(1, snapshot.totalUsage.totalTokens)
          let cacheTotal = snapshot.totalUsage.cacheReadTokens + snapshot.totalUsage.cacheWriteTokens
          let nonCache = snapshot.totalUsage.inputTokens + snapshot.totalUsage.outputTokens
          let nonCacheRatio = CGFloat(nonCache) / CGFloat(total)
          VStack(alignment: .leading, spacing: 4) {
            GeometryReader { geo in
              HStack(spacing: 1.5) {
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                  .fill(DS.roleAssistant)
                  .frame(width: max(3, geo.size.width * nonCacheRatio))
                if cacheTotal > 0 {
                  RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(DS.quotaTime.opacity(0.65))
                }
              }
            }
            .frame(height: 4)
            HStack(spacing: 5) {
              Text("入 \(TokenFormat.compact(snapshot.totalUsage.inputTokens))")
              Text("·").foregroundStyle(.tertiary)
              Text("出 \(TokenFormat.compact(snapshot.totalUsage.outputTokens))")
              if cacheTotal > 0 {
                Text("·").foregroundStyle(.tertiary)
                Text("缓 \(TokenFormat.compact(cacheTotal))")
              }
            }
            .font(.system(size: 10.5).monospacedDigit())
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.tail)
          }
        } else {
          Text("暂无本地 token 记录")
            .font(.system(size: 11))
            .foregroundStyle(.tertiary)
        }
      }
    }
  }

  private var completedSummaryTooltip: String {
    var lines = ["独立完成任务 \(snapshot.completedUniqueTaskCount) 件（原始合并 \(snapshot.completedTasks) 次）"]
    if snapshot.totalReworkCount > 0 {
      lines.append("含返工合并 \(snapshot.totalReworkCount) 次")
    }
    if snapshot.deployCount > 0 {
      let labels = snapshot.deployLabels.prefix(4).joined(separator: "、")
      lines.append("发版部署 \(snapshot.deployCount) 次" + (labels.isEmpty ? "" : "（\(labels)）"))
    }
    let toolParts = snapshot.tools.map { "\($0.tool.displayName) \($0.sessionCount)" }
    if toolParts.isEmpty {
      lines.append("出动 \(snapshot.activeAgentCount) 位 AI")
    } else {
      lines.append("出动 \(snapshot.activeAgentCount) 位 AI（\(toolParts.joined(separator: " · "))）")
    }
    return lines.joined(separator: "\n")
  }

  private func involvedProjectsTooltip(names: [String]) -> String {
    if names.isEmpty {
      return "\(range.title)暂无涉及项目"
    }
    var parts = ["共涉及 \(snapshot.involvedProjectCount) 个项目：\(names.joined(separator: "、"))"]
    if snapshot.deployCount > 0 {
      let deployProjs = snapshot.projects.filter { $0.deployCount > 0 }.map(\.displayName)
      if !deployProjs.isEmpty {
        parts.append("发版项目：\(deployProjs.joined(separator: "、"))")
      }
    }
    return parts.joined(separator: "\n")
  }

  private var durationKpiCard: some View {
    let summary = snapshot.durationSummary
    let hasValid = summary.validCount > 0 && summary.totalSeconds > 0

    return VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 7) {
        Image(systemName: "clock.fill")
          .font(.system(size: 11, weight: .semibold))
          .foregroundStyle(DS.quotaTime)
          .frame(width: 22, height: 22)
          .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(DS.quotaTime.opacity(0.13)))
        Text("累计耗时")
          .font(.system(size: 12, weight: .medium))
          .foregroundStyle(.secondary)
          .lineLimit(1)
        Spacer(minLength: 4)
        if summary.outlierCount > 0 {
          Text("剔 \(summary.outlierCount) 超3h")
            .font(.system(size: 9.5, weight: .medium).monospacedDigit())
            .foregroundStyle(.secondary)
            .padding(.horizontal, 5.5)
            .padding(.vertical, 1.5)
            .background(Capsule().fill(DS.subtleFill))
            .help("已剔除 \(summary.outlierCount) 项超过 3 小时的挂起/过夜任务，不计入累计与平均耗时")
        }
      }

      HStack(alignment: .center, spacing: 8) {
        Text(hasValid ? TokenFormat.durationPrecise(summary.totalSeconds) : "—")
          .font(.system(size: 27, weight: .bold, design: .rounded).monospacedDigit())
          .foregroundStyle(hasValid ? .primary : .tertiary)
          .lineLimit(1)
          .minimumScaleFactor(0.75)

        changeBadge(
          percent: summary.changePercent,
          previousAverage: summary.previousAverageSeconds,
          compact: false
        )
      }

      Group {
        if hasValid {
          Text("均 \(TokenFormat.durationPrecise(summary.averageSeconds)) · 中位 \(TokenFormat.durationPrecise(summary.medianSeconds))")
            .font(.system(size: 10.5).monospacedDigit())
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.tail)
        } else if summary.outlierCount > 0 {
          Text("\(summary.outlierCount) 项均超 3h 未入均")
            .font(.system(size: 11).monospacedDigit())
            .foregroundStyle(.tertiary)
            .lineLimit(1)
        } else {
          Text("\(range.title)暂无含耗时正式任务")
            .font(.system(size: 11))
            .foregroundStyle(.tertiary)
            .lineLimit(1)
        }
      }
      .frame(minHeight: 20, alignment: .bottomLeading)
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 14)
    .frame(maxWidth: .infinity, alignment: .leading)
    .surfaceCard(radius: 14)
    .help(durationSummaryTooltip)
  }

  private var durationSummaryTooltip: String {
    let s = snapshot.durationSummary
    var lines = ["统计口径：仅正式开发任务（派活 → 合并），超 3 小时异常值不入均"]
    if s.validCount > 0 {
      lines.append("有效任务 \(s.validCount) 件 · 平均 \(TokenFormat.durationPrecise(s.averageSeconds)) · 中位 \(TokenFormat.durationPrecise(s.medianSeconds))")
      lines.append("最快 \(TokenFormat.durationPrecise(s.minSeconds)) · 最慢 \(TokenFormat.durationPrecise(s.maxSeconds))")
    }
    if s.outlierCount > 0 {
      lines.append("已剔除 \(s.outlierCount) 项超 3 小时异常任务")
    }
    if let compareLabel = range.compareLabel {
      if let prev = s.previousAverageSeconds, let pct = s.changePercent {
        let dir = abs(pct) < 0.5 ? "基本持平" : (pct > 0 ? "变慢 \(Int(round(abs(pct))))%" : "变快 \(Int(round(abs(pct))))%")
        lines.append("环比\(compareLabel)（\(s.previousValidCount) 件，均值 \(TokenFormat.durationPrecise(prev))）：\(dir)")
      } else {
        lines.append("环比\(compareLabel)：上期无有效样本")
      }
    }
    return lines.joined(separator: "\n")
  }

  /// 环比胶囊：变慢用红/橙 ↑，变快用绿 ↓，持平或无上期用柔和灰；「全部」范围不显示对比
  @ViewBuilder
  private func changeBadge(
    percent: Double?,
    previousAverage: TimeInterval?,
    compact: Bool
  ) -> some View {
    if let compareLabel = range.compareLabel {
      let text = TokenFormat.changePercent(percent)
      let style: (fg: Color, bg: Color, tip: String) = {
        if let pct = percent {
          let rounded = Int(round(abs(pct)))
          if rounded == 0 {
            return (.secondary, DS.subtleFill, "较\(compareLabel)平均 \(TokenFormat.durationPrecise(previousAverage)) 基本持平")
          } else if pct > 0 {
            let c = pct >= 15 ? DS.quotaCritical : DS.quotaWarning
            return (c, c.opacity(0.13), "较\(compareLabel)平均 \(TokenFormat.durationPrecise(previousAverage)) 变慢 \(rounded)%")
          } else {
            return (DS.quotaNormal, DS.quotaNormal.opacity(0.13), "较\(compareLabel)平均 \(TokenFormat.durationPrecise(previousAverage)) 变快 \(rounded)%")
          }
        } else {
          return (.secondary, DS.subtleFill, "\(compareLabel)无有效正式任务样本，暂无环比")
        }
      }()

      Text(text)
        .font(.system(size: compact ? 10 : 11, weight: .semibold).monospacedDigit())
        .foregroundStyle(style.fg)
        .padding(.horizontal, compact ? 5.5 : 7)
        .padding(.vertical, compact ? 1.5 : 2.5)
        .background(Capsule().fill(style.bg))
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
        .help(style.tip)
    }
  }

  private func kpiCard<Footer: View>(
    title: String,
    icon: String,
    tint: Color,
    value: String,
    unit: String?,
    @ViewBuilder footer: () -> Footer
  ) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 7) {
        Image(systemName: icon)
          .font(.system(size: 11, weight: .semibold))
          .foregroundStyle(tint)
          .frame(width: 22, height: 22)
          .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(tint.opacity(0.13)))
        Text(title)
          .font(.system(size: 12, weight: .medium))
          .foregroundStyle(.secondary)
        Spacer(minLength: 4)
      }

      HStack(alignment: .firstTextBaseline, spacing: 4) {
        Text(value)
          .font(.system(size: 27, weight: .bold, design: .rounded).monospacedDigit())
          .foregroundStyle(.primary)
          .lineLimit(1)
          .minimumScaleFactor(0.8)
        if let unit {
          Text(unit)
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(.secondary)
        }
      }

      footer()
        .frame(minHeight: 20, alignment: .bottomLeading)
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 14)
    .frame(maxWidth: .infinity, alignment: .leading)
    .surfaceCard(radius: 14)
  }

  // MARK: - 1.5. 多日趋势三连折线图（每日任务数量 / 每日任务耗时 / 每日 Token 消耗）

  private var multiDayTrendsSection: some View {
    let pts = snapshot.dailyDurations
    let totalTasks = pts.reduce(0) { $0 + $1.taskCount }
    let avgTasks = pts.isEmpty ? nil : Double(totalTasks) / Double(pts.count)

    let totalDur = pts.reduce(0.0) { $0 + $1.totalDurationSeconds }
    let avgDailyTotalDur = pts.isEmpty ? nil : totalDur / Double(pts.count)
    let overallTaskAvgDur = snapshot.durationSummary.averageSeconds

    let totalTok = pts.reduce(0) { $0 + $1.totalTokens }
    let avgTok = pts.isEmpty ? nil : Double(totalTok) / Double(pts.count)

    let taskItems = pts.map { pt in
      DailyLinePoint(
        id: pt.id,
        label: pt.label,
        value: Double(pt.taskCount),
        hasValue: true,
        valueLabel: pt.taskCount > 0 ? "\(pt.taskCount) 件" : "0 件",
        subLabel: pt.deployCount > 0 ? "发版 \(pt.deployCount)" : nil,
        tooltip: pt.deployCount > 0
          ? "\(pt.id)：完成 \(pt.taskCount) 件任务 · 发版 \(pt.deployCount) 次"
          : "\(pt.id)：完成 \(pt.taskCount) 件任务"
      )
    }

    let isAvgMode = (dailyDurationMode == .average)
    let durationItems = pts.map { pt in
      let metricVal = isAvgMode ? (pt.averageSeconds ?? 0) : pt.totalDurationSeconds
      let valLabel: String = {
        if isAvgMode {
          return pt.averageSeconds.map { TokenFormat.durationPrecise($0) } ?? "—"
        }
        return pt.totalDurationSeconds > 0 ? TokenFormat.durationPrecise(pt.totalDurationSeconds) : "0"
      }()
      let subLabel: String? = {
        guard pt.validCount > 0 else { return nil }
        if isAvgMode {
          return "共 \(TokenFormat.durationPrecise(pt.totalDurationSeconds)) · \(pt.validCount)件"
        }
        if let avg = pt.averageSeconds {
          return "均 \(TokenFormat.durationPrecise(avg)) · \(pt.validCount)件"
        }
        return "\(pt.validCount)件"
      }()
      return DailyLinePoint(
        id: pt.id,
        label: pt.label,
        value: metricVal,
        hasValue: metricVal > 0,
        valueLabel: valLabel,
        subLabel: subLabel,
        tooltip: {
          if pt.validCount == 0 {
            return pt.outlierCount > 0
              ? "\(pt.id)：无入均耗时（另有 \(pt.outlierCount) 项超 3h）"
              : "\(pt.id)：无有效耗时任务"
          }
          var s = "\(pt.id)：累计 \(TokenFormat.durationPrecise(pt.totalDurationSeconds)) · 日均 \(TokenFormat.durationPrecise(pt.averageSeconds)) · 中位 \(TokenFormat.durationPrecise(pt.medianSeconds))（\(pt.validCount) 件）"
          if pt.outlierCount > 0 { s += " · 剔除 \(pt.outlierCount) 超3h" }
          return s
        }()
      )
    }

    let tokenItems = pts.map { pt in
      DailyLinePoint(
        id: pt.id,
        label: pt.label,
        value: Double(pt.totalTokens),
        hasValue: pt.totalTokens > 0,
        valueLabel: pt.totalTokens > 0 ? TokenFormat.compact(pt.totalTokens) : "0",
        subLabel: pt.tokenUsage.turns > 0 ? "\(pt.tokenUsage.turns)轮" : nil,
        tooltip: {
          let u = pt.tokenUsage
          if u.totalTokens == 0 { return "\(pt.id)：无 Token 消耗记录" }
          var parts = ["\(pt.id)：合计 \(TokenFormat.exact(u.totalTokens))"]
          parts.append("输入 \(TokenFormat.exact(u.inputTokens)) · 输出 \(TokenFormat.exact(u.outputTokens))")
          if u.cacheReadTokens > 0 || u.cacheWriteTokens > 0 {
            parts.append("缓存读 \(TokenFormat.exact(u.cacheReadTokens)) · 缓存写 \(TokenFormat.exact(u.cacheWriteTokens))")
          }
          return parts.joined(separator: "\n")
        }()
      )
    }

    let taskCard = DailyMetricLineCard(
      title: "每日任务数量",
      icon: "checkmark.circle.fill",
      tint: DS.quotaNormal,
      summaryBadge: "共 \(totalTasks) 件",
      averageLabel: avgTasks.map { String(format: "日均 %.1f 件", $0) },
      averageValue: avgTasks,
      points: taskItems
    )
    let durCard = DailyMetricLineCard(
      title: "每日任务耗时",
      icon: "clock.fill",
      tint: DS.quotaTime,
      summaryBadge: isAvgMode
        ? (overallTaskAvgDur.map { "均 \(TokenFormat.durationPrecise($0))" } ?? "—")
        : (totalDur > 0 ? "共 \(TokenFormat.durationPrecise(totalDur))" : "—"),
      averageLabel: isAvgMode
        ? (overallTaskAvgDur.map { "区间单任务均 \(TokenFormat.durationPrecise($0))" })
        : ((avgDailyTotalDur ?? 0) > 0 ? "日均累计 \(TokenFormat.durationPrecise(avgDailyTotalDur))" : nil),
      averageValue: isAvgMode ? overallTaskAvgDur : ((avgDailyTotalDur ?? 0) > 0 ? avgDailyTotalDur : nil),
      points: durationItems,
      modeToggle: (
        options: DailyDurationMode.allCases.map(\.title),
        selectedIndex: dailyDurationMode == .total ? 0 : 1,
        onSelect: { idx in
          withAnimation(.easeInOut(duration: 0.14)) {
            dailyDurationMode = idx == 0 ? .total : .average
          }
        }
      )
    )
    let tokCard = DailyMetricLineCard(
      title: "每日 Token 消耗",
      icon: "flame.fill",
      tint: DS.roleAssistant,
      summaryBadge: totalTok > 0 ? "共 \(TokenFormat.compact(totalTok))" : "—",
      averageLabel: (avgTok ?? 0) > 0 ? "日均 \(TokenFormat.compact(Int((avgTok ?? 0).rounded())))" : nil,
      averageValue: (avgTok ?? 0) > 0 ? avgTok : nil,
      points: tokenItems
    )

    return ViewThatFits(in: .horizontal) {
      HStack(alignment: .top, spacing: 12) {
        taskCard.frame(maxWidth: .infinity)
        durCard.frame(maxWidth: .infinity)
        tokCard.frame(maxWidth: .infinity)
      }
      .frame(minWidth: 920)

      VStack(spacing: 12) {
        HStack(alignment: .top, spacing: 12) {
          taskCard.frame(maxWidth: .infinity)
          durCard.frame(maxWidth: .infinity)
        }
        tokCard
      }
    }
  }

  // MARK: - 2. 左侧主图卡：按项目环形图 + 横向对比条

  private func metricNumericValue(for p: ProjectResult) -> Double {
    switch projectMetric {
    case .tokens: return Double(p.usage.totalTokens)
    case .tasks: return Double(p.taskCount)
    case .duration: return p.totalDurationSeconds
    }
  }

  private func percentDouble(_ part: Double, of total: Double) -> String {
    guard total > 0, part > 0 else { return "0%" }
    let pct = part / total * 100.0
    if pct < 1 { return "<1%" }
    return "\(Int(round(pct)))%"
  }

  private var projectChartCard: some View {
    let metricTotal: Double = snapshot.projects.reduce(0) { $0 + metricNumericValue(for: $1) }
    let orderedProjects: [ProjectResult] = snapshot.projects.sorted { a, b in
      switch projectMetric {
      case .tokens:
        if a.usage.totalTokens != b.usage.totalTokens { return a.usage.totalTokens > b.usage.totalTokens }
        return a.taskCount > b.taskCount
      case .tasks:
        if a.taskCount != b.taskCount { return a.taskCount > b.taskCount }
        return a.usage.totalTokens > b.usage.totalTokens
      case .duration:
        if a.totalDurationSeconds != b.totalDurationSeconds { return a.totalDurationSeconds > b.totalDurationSeconds }
        return a.taskCount > b.taskCount
      }
    }
    let maxVal: Double = max(1, orderedProjects.map { metricNumericValue(for: $0) }.max() ?? 1)
    let activeHighlight = hoveredProject ?? selectedProject

    return VStack(alignment: .leading, spacing: 14) {
      // 卡片顶栏
      HStack(spacing: 8) {
        Image(systemName: "chart.pie.fill")
          .font(.system(size: 12, weight: .semibold))
          .foregroundStyle(DS.roleAssistant)
        Text("按项目成果")
          .font(.system(size: 13.5, weight: .semibold))
          .foregroundStyle(.primary)

        if let sel = selectedProject,
           let proj = snapshot.projects.first(where: { $0.project == sel }) {
          Button {
            withAnimation(.easeInOut(duration: 0.14)) { selectedProject = nil }
          } label: {
            HStack(spacing: 4) {
              Circle().fill(projectColor(proj.colorIndex)).frame(width: 6, height: 6)
              Text(proj.displayName)
              Image(systemName: "xmark").font(.system(size: 8.5, weight: .bold))
            }
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(projectColor(proj.colorIndex))
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(Capsule().fill(projectColor(proj.colorIndex).opacity(0.13)))
          }
          .buttonStyle(.plain)
          .help("点击取消按项目筛选")
        }

        Spacer(minLength: 8)

        Picker("维度", selection: $projectMetric) {
          ForEach(ProjectMetric.allCases) { m in
            Text(m.title).tag(m)
          }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .controlSize(.small)
        .frame(width: 204)
      }

      // 环形图 + 项目横条并排
      HStack(alignment: .center, spacing: 22) {
        projectDonut(
          projects: orderedProjects,
          total: metricTotal,
          highlightId: activeHighlight
        )
        .frame(width: 162, height: 162)

        VStack(alignment: .leading, spacing: 10) {
          ForEach(orderedProjects) { p in
            projectBarRow(
              project: p,
              maxVal: maxVal,
              totalVal: metricTotal,
              isSelected: selectedProject == p.project,
              isDimmed: activeHighlight != nil && activeHighlight != p.project
            )
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      .padding(.top, 2)
    }
    .padding(18)
    .surfaceCard(radius: 14)
  }

  private func projectDonut(
    projects: [ProjectResult],
    total: Double,
    highlightId: String?
  ) -> some View {
    let segments: [(project: ProjectResult, start: Double, end: Double)] = {
      guard total > 0 else { return [] }
      let nonZero = projects.filter { metricNumericValue(for: $0) > 0 }
      let gap: Double = nonZero.count > 1 ? 0.012 : 0
      var cursor = 0.0
      var out: [(ProjectResult, Double, Double)] = []
      for p in nonZero {
        let val = metricNumericValue(for: p)
        let frac = val / total
        let s = cursor + gap / 2
        let e = max(s + 0.004, cursor + frac - gap / 2)
        out.append((p, s, min(1.0, e)))
        cursor += frac
      }
      return out
    }()

    let focused = highlightId.flatMap { id in projects.first { $0.project == id } }

    return ZStack {
      // 底槽圆环
      Circle()
        .stroke(DS.quotaTrack, lineWidth: 20)

      // 分段弧线
      ForEach(segments, id: \.project.id) { seg in
        let isHit = highlightId == seg.project.project
        let isDim = highlightId != nil && !isHit
        let color = projectColor(seg.project.colorIndex)
        Circle()
          .trim(from: seg.start, to: seg.end)
          .stroke(color, style: StrokeStyle(lineWidth: isHit ? 23 : 20, lineCap: .butt))
          .rotationEffect(.degrees(-90))
          .opacity(isDim ? 0.32 : 1.0)
          .animation(.easeOut(duration: 0.18), value: highlightId)
      }

      // 中心指标展示（悬停/选中时动态显示该项目）
      VStack(spacing: 2) {
        if let f = focused {
          let val = metricNumericValue(for: f)
          Text(f.displayName)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(projectColor(f.colorIndex))
            .lineLimit(1)
          Group {
            switch projectMetric {
            case .tokens:
              Text(f.hasKnownToken ? TokenFormat.compact(f.usage.totalTokens) : "—")
            case .tasks:
              Text("\(f.taskCount) 件")
            case .duration:
              Text(f.totalDurationSeconds > 0 ? TokenFormat.durationPrecise(f.totalDurationSeconds) : "—")
            }
          }
          .font(.system(size: 18, weight: .bold, design: .rounded).monospacedDigit())
          .foregroundStyle(.primary)
          .lineLimit(1)
          .minimumScaleFactor(0.75)
          Text(percentDouble(val, of: total))
            .font(.system(size: 10.5, weight: .medium).monospacedDigit())
            .foregroundStyle(.secondary)
        } else {
          Text({
            switch projectMetric {
            case .tokens: return "总 Token"
            case .tasks: return "总完成"
            case .duration: return "总耗时"
            }
          }())
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(.secondary)
          Group {
            switch projectMetric {
            case .tokens:
              Text(total > 0 ? TokenFormat.compact(Int(total)) : "—")
            case .tasks:
              Text("\(Int(total)) 件")
            case .duration:
              Text(total > 0 ? TokenFormat.durationPrecise(total) : "—")
            }
          }
          .font(.system(size: 20, weight: .bold, design: .rounded).monospacedDigit())
          .foregroundStyle(.primary)
          .lineLimit(1)
          .minimumScaleFactor(0.72)
          Text("\(projects.count) 个项目")
            .font(.system(size: 10))
            .foregroundStyle(.tertiary)
        }
      }
      .frame(width: 98)
    }
    .padding(11)
  }

  private func projectBarRow(
    project p: ProjectResult,
    maxVal: Double,
    totalVal: Double,
    isSelected: Bool,
    isDimmed: Bool
  ) -> some View {
    let color = projectColor(p.colorIndex)
    let val = metricNumericValue(for: p)
    let ratio = maxVal > 0 ? CGFloat(val / maxVal) : 0

    return Button {
      withAnimation(.easeInOut(duration: 0.14)) {
        selectedProject = (selectedProject == p.project) ? nil : p.project
      }
    } label: {
      VStack(alignment: .leading, spacing: 5) {
        HStack(spacing: 6) {
          Circle()
            .fill(color)
            .frame(width: 8, height: 8)
          Text(p.displayName)
            .font(.system(size: 12.5, weight: .semibold))
            .foregroundStyle(.primary)
            .lineLimit(1)

          // 任务数胶囊
          if p.taskCount > 0 {
            Text("\(p.taskCount) 件")
              .font(.system(size: 10, weight: .medium).monospacedDigit())
              .foregroundStyle(.secondary)
              .padding(.horizontal, 5.5)
              .padding(.vertical, 1)
              .background(Capsule().fill(DS.subtleFill))
          }
          // 发版小标
          if p.deployCount > 0 {
            HStack(spacing: 2) {
              Image(systemName: "shippingbox.fill")
                .font(.system(size: 8.5))
              Text("\(p.deployCount)")
                .font(.system(size: 9.5, weight: .semibold).monospacedDigit())
            }
            .foregroundStyle(DS.roleQA)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Capsule().fill(DS.roleQA.opacity(0.13)))
          }

          Spacer(minLength: 6)

          switch projectMetric {
          case .tokens:
            Text(p.hasKnownToken ? TokenFormat.compact(p.usage.totalTokens) : "—")
              .font(.system(size: 12.5, weight: .semibold, design: .rounded).monospacedDigit())
              .foregroundStyle(p.hasKnownToken ? .primary : .tertiary)
            Text(p.hasKnownToken ? TokenFormat.percent(p.usage.totalTokens, of: Int(totalVal)) : "")
              .font(.system(size: 10.5).monospacedDigit())
              .foregroundStyle(.tertiary)
              .frame(width: 32, alignment: .trailing)
          case .tasks:
            Text("\(p.taskCount) 件")
              .font(.system(size: 12.5, weight: .semibold, design: .rounded).monospacedDigit())
              .foregroundStyle(.primary)
            Text(TokenFormat.percent(p.taskCount, of: Int(totalVal)))
              .font(.system(size: 10.5).monospacedDigit())
              .foregroundStyle(.tertiary)
              .frame(width: 32, alignment: .trailing)
          case .duration:
            let hasDur = p.totalDurationSeconds > 0
            Text(hasDur ? TokenFormat.durationPrecise(p.totalDurationSeconds) : "—")
              .font(.system(size: 12.5, weight: .semibold, design: .rounded).monospacedDigit())
              .foregroundStyle(hasDur ? .primary : .tertiary)
            Text(hasDur ? percentDouble(p.totalDurationSeconds, of: totalVal) : "")
              .font(.system(size: 10.5).monospacedDigit())
              .foregroundStyle(.tertiary)
              .frame(width: 32, alignment: .trailing)
          }
        }

        // 横向占比条
        GeometryReader { geo in
          ZStack(alignment: .leading) {
            Capsule().fill(DS.quotaTrack)
            if val > 0 {
              Capsule()
                .fill(LinearGradient(
                  colors: [color.opacity(0.82), color],
                  startPoint: .leading,
                  endPoint: .trailing
                ))
                .frame(width: max(6, geo.size.width * ratio))
            }
          }
        }
        .frame(height: 6.5)
      }
      .padding(.horizontal, 9)
      .padding(.vertical, 6)
      .background(
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .fill(isSelected ? color.opacity(0.09) : Color.clear)
      )
      .overlay(
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .strokeBorder(isSelected ? color.opacity(0.35) : Color.clear, lineWidth: 1)
      )
      .opacity(isDimmed ? 0.45 : 1.0)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { inside in
      hoveredProject = inside ? p.project : (hoveredProject == p.project ? nil : hoveredProject)
    }
    .help(projectTooltip(p))
  }

  private func projectTooltip(_ p: ProjectResult) -> String {
    var parts = ["\(p.displayName)：完成 \(p.taskCount) 件任务"]
    if p.deployCount > 0 { parts.append("发版 \(p.deployCount) 次") }
    if p.validDurationTaskCount > 0 {
      parts.append("有效耗时 \(p.validDurationTaskCount) 件 · 总计 \(TokenFormat.durationPrecise(p.totalDurationSeconds)) · 平均 \(TokenFormat.durationPrecise(p.averageDurationSeconds))")
    }
    if p.hasKnownToken {
      parts.append("输入 \(TokenFormat.exact(p.usage.inputTokens)) · 输出 \(TokenFormat.exact(p.usage.outputTokens))")
      if p.usage.cacheReadTokens > 0 {
        parts.append("缓存读取 \(TokenFormat.compact(p.usage.cacheReadTokens))")
      }
    } else {
      parts.append("暂无本地 token 记录")
    }
    if p.missingEntryCount > 0 {
      parts.append("另有 \(p.missingEntryCount) 条未找到本地记录")
    }
    parts.append("点击筛选该项目明细")
    return parts.joined(separator: " ｜ ")
  }

  // MARK: - 3. 右侧图卡：按工具 + 按角色（+ 多账号）构成

  private var toolAndRoleCard: some View {
    let toolTotal = snapshot.tools.reduce(0) { $0 + $1.usage.totalTokens }
    let roleTotal = snapshot.roles.reduce(0) { $0 + $1.usage.totalTokens }

    return VStack(alignment: .leading, spacing: 14) {
      // 上半：按工具分布
      HStack(spacing: 7) {
        Image(systemName: "slider.horizontal.3")
          .font(.system(size: 12, weight: .semibold))
          .foregroundStyle(DS.roleWorker)
        Text("按工具分布")
          .font(.system(size: 13.5, weight: .semibold))
          .foregroundStyle(.primary)
        Spacer()
        Text("输入 + 输出")
          .font(.system(size: 10.5))
          .foregroundStyle(.tertiary)
      }

      // 工具分段堆叠条
      segmentedBar(
        items: snapshot.tools.map { ($0.id, toolColor($0.tool), $0.usage.totalTokens) },
        total: toolTotal,
        height: 11
      )

      VStack(spacing: 8) {
        ForEach(snapshot.tools) { t in
          let color = toolColor(t.tool)
          HStack(spacing: 9) {
            ZStack {
              RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(color.opacity(0.14))
              Image(systemName: MemberVisual.toolSymbol(t.tool.rawValue) ?? "terminal")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(color)
            }
            .frame(width: 24, height: 24)

            VStack(alignment: .leading, spacing: 1) {
              HStack(spacing: 5) {
                Text(t.tool.displayName)
                  .font(.system(size: 12.5, weight: .semibold))
                  .foregroundStyle(.primary)
                Text("\(t.sessionCount) 会话")
                  .font(.system(size: 10.5).monospacedDigit())
                  .foregroundStyle(.secondary)
                if t.taskCount > 0 {
                  Text("· \(t.taskCount) 任务")
                    .font(.system(size: 10.5).monospacedDigit())
                    .foregroundStyle(.tertiary)
                }
              }
              if t.hasKnownToken && t.usage.cacheReadTokens > 0 {
                Text("缓存读取 \(TokenFormat.compact(t.usage.cacheReadTokens))")
                  .font(.system(size: 10).monospacedDigit())
                  .foregroundStyle(.tertiary)
              } else if !t.hasKnownToken {
                Text("未读到本地 token 记录")
                  .font(.system(size: 10))
                  .foregroundStyle(.tertiary)
              }
            }

            Spacer(minLength: 4)

            VStack(alignment: .trailing, spacing: 1) {
              Text(t.hasKnownToken ? TokenFormat.compact(t.usage.totalTokens) : "—")
                .font(.system(size: 13, weight: .bold, design: .rounded).monospacedDigit())
                .foregroundStyle(t.hasKnownToken ? .primary : .tertiary)
              if t.hasKnownToken && toolTotal > 0 {
                Text(TokenFormat.percent(t.usage.totalTokens, of: toolTotal))
                  .font(.system(size: 10).monospacedDigit())
                  .foregroundStyle(.secondary)
              }
            }
          }
          .help(toolTooltip(t))
        }
      }

      if !snapshot.roles.isEmpty {
        Rectangle().fill(DS.divider).frame(height: 1)

        // 下半：按角色投入构成（工人开发 / 大脑调度 / 投产发版 / 验收）
        HStack(spacing: 6) {
          Text("角色投入")
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.secondary)
          Spacer()
        }

        segmentedBar(
          items: snapshot.roles.map { ($0.id, categoryColor($0.category), $0.usage.totalTokens) },
          total: roleTotal,
          height: 8
        )

        let roleCols = [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)]
        LazyVGrid(columns: roleCols, spacing: 7) {
          ForEach(snapshot.roles) { r in
            HStack(spacing: 6) {
              Circle()
                .fill(categoryColor(r.category))
                .frame(width: 7, height: 7)
              Text(r.label)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
              Spacer(minLength: 2)
              Text(r.usage.totalTokens > 0 ? TokenFormat.compact(r.usage.totalTokens) : "\(r.count) 项")
                .font(.system(size: 11.5, weight: .semibold, design: .rounded).monospacedDigit())
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(DS.subtleFill))
          }
        }
      }

      // 如果有记录到多账号，底部轻巧展示账号用量
      if snapshot.accounts.count >= 2 {
        Rectangle().fill(DS.divider).frame(height: 1)
        VStack(alignment: .leading, spacing: 5) {
          Text("多账号用量")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
          ForEach(snapshot.accounts.prefix(4)) { acc in
            HStack(spacing: 6) {
              Circle()
                .fill(toolColor(acc.tool))
                .frame(width: 6, height: 6)
              Text(acc.account)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
              Spacer()
              Text(TokenFormat.compact(acc.usage.totalTokens))
                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                .foregroundStyle(.primary)
            }
          }
        }
      }
    }
    .padding(18)
    .surfaceCard(radius: 14)
  }

  private func segmentedBar(
    items: [(id: String, color: Color, value: Int)],
    total: Int,
    height: CGFloat
  ) -> some View {
    GeometryReader { geo in
      let valid = items.filter { $0.value > 0 }
      if total <= 0 || valid.isEmpty {
        Capsule().fill(DS.quotaTrack)
      } else {
        let gap: CGFloat = valid.count > 1 ? 2.5 : 0
        let usable = max(0, geo.size.width - gap * CGFloat(valid.count - 1))
        HStack(spacing: gap) {
          ForEach(valid, id: \.id) { seg in
            let w = max(4, usable * CGFloat(seg.value) / CGFloat(total))
            RoundedRectangle(cornerRadius: height / 2, style: .continuous)
              .fill(seg.color)
              .frame(width: w)
          }
        }
      }
    }
    .frame(height: height)
  }

  private func toolTooltip(_ t: ToolResult) -> String {
    if t.hasKnownToken {
      return "\(t.tool.displayName)：输入 \(TokenFormat.exact(t.usage.inputTokens)) · 输出 \(TokenFormat.exact(t.usage.outputTokens)) · 缓存读取 \(TokenFormat.compact(t.usage.cacheReadTokens))"
    }
    return "\(t.tool.displayName)：共 \(t.sessionCount) 个会话，但未能从本地文件读到 token 统计"
  }

  // MARK: - 3.5. 任务耗时分析模块（按项目 / 按工具平均耗时 + 分布与趋势）

  private var durationAnalysisSection: some View {
    VStack(alignment: .leading, spacing: 14) {
      // 上排：按项目平均耗时（左） + 按工具平均耗时（右）
      ViewThatFits(in: .horizontal) {
        HStack(alignment: .top, spacing: 14) {
          projectDurationCard
            .frame(maxWidth: .infinity)
          toolDurationCard
            .frame(width: 400)
        }
        .frame(minWidth: 860)

        VStack(spacing: 14) {
          projectDurationCard
          toolDurationCard
        }
      }

      // 下排：5 档耗时区间分布柱图（单日与多日统一展示）
      durationDistributionCard
    }
  }

  private var projectDurationCard: some View {
    let items = snapshot.projectDurations
    let maxAvg = max(1.0, items.map(\.averageSeconds).max() ?? 1.0)
    let activeHighlight = hoveredProject ?? selectedProject
    let headerRightLabel = range.compareLabel.map { "均值 / 中位 · 较\($0)" } ?? "均值 / 中位"

    return VStack(alignment: .leading, spacing: 12) {
      HStack(spacing: 7) {
        Image(systemName: "timer")
          .font(.system(size: 12, weight: .semibold))
          .foregroundStyle(DS.quotaTime)
        Text("按项目平均耗时")
          .font(.system(size: 13.5, weight: .semibold))
          .foregroundStyle(.primary)

        if let sel = selectedProject,
           let proj = snapshot.projects.first(where: { $0.project == sel }) {
          Button {
            withAnimation(.easeInOut(duration: 0.14)) { selectedProject = nil }
          } label: {
            HStack(spacing: 4) {
              Circle().fill(projectColor(proj.colorIndex)).frame(width: 6, height: 6)
              Text(proj.displayName)
              Image(systemName: "xmark").font(.system(size: 8.5, weight: .bold))
            }
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(projectColor(proj.colorIndex))
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(Capsule().fill(projectColor(proj.colorIndex).opacity(0.13)))
          }
          .buttonStyle(.plain)
          .help("点击取消按项目筛选")
        }

        Spacer(minLength: 6)

        Text(headerRightLabel)
          .font(.system(size: 10.5))
          .foregroundStyle(.tertiary)
      }

      if items.isEmpty {
        Text("\(range.title)暂无有效任务耗时（需同时有派活与合并记录，且不超过 3 小时）")
          .font(.callout)
          .foregroundStyle(.tertiary)
          .frame(maxWidth: .infinity, alignment: .center)
          .padding(.vertical, 22)
      } else {
        VStack(alignment: .leading, spacing: 8) {
          ForEach(items) { item in
            let color = projectColor(item.colorIndex)
            let ratio = CGFloat(item.averageSeconds / maxAvg)
            let isSelected = selectedProject == item.project
            let isDimmed = activeHighlight != nil && activeHighlight != item.project

            Button {
              withAnimation(.easeInOut(duration: 0.14)) {
                selectedProject = (selectedProject == item.project) ? nil : item.project
              }
            } label: {
              VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                  Circle()
                    .fill(color)
                    .frame(width: 8, height: 8)
                  Text(item.displayName)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                  Text("\(item.validCount) 件")
                    .font(.system(size: 10, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5.5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(DS.subtleFill))
                  if item.outlierCount > 0 {
                    Text("剔\(item.outlierCount)")
                      .font(.system(size: 9.5, weight: .medium).monospacedDigit())
                      .foregroundStyle(.secondary)
                      .padding(.horizontal, 4.5)
                      .padding(.vertical, 1)
                      .background(Capsule().fill(DS.subtleFill))
                  }

                  Spacer(minLength: 6)

                  changeBadge(
                    percent: item.changePercent,
                    previousAverage: item.previousAverageSeconds,
                    compact: true
                  )

                  Text(TokenFormat.durationPrecise(item.averageSeconds))
                    .font(.system(size: 12.5, weight: .bold, design: .rounded).monospacedDigit())
                    .foregroundStyle(.primary)
                    .frame(minWidth: 48, alignment: .trailing)

                  Text("中位 \(TokenFormat.durationPrecise(item.medianSeconds))")
                    .font(.system(size: 10.5).monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .frame(minWidth: 66, alignment: .trailing)
                }

                GeometryReader { geo in
                  ZStack(alignment: .leading) {
                    Capsule().fill(DS.quotaTrack)
                    Capsule()
                      .fill(LinearGradient(
                        colors: [color.opacity(0.78), color],
                        startPoint: .leading,
                        endPoint: .trailing
                      ))
                      .frame(width: max(6, geo.size.width * ratio))
                  }
                }
                .frame(height: 6)
              }
              .padding(.horizontal, 9)
              .padding(.vertical, 6)
              .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                  .fill(isSelected ? color.opacity(0.09) : Color.clear)
              )
              .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                  .strokeBorder(isSelected ? color.opacity(0.35) : Color.clear, lineWidth: 1)
              )
              .opacity(isDimmed ? 0.45 : 1.0)
              .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { inside in
              hoveredProject = inside ? item.project : (hoveredProject == item.project ? nil : hoveredProject)
            }
            .help(projectDurationTooltip(item))
          }
        }
      }
    }
    .padding(18)
    .surfaceCard(radius: 14)
  }

  private func projectDurationTooltip(_ item: ProjectDurationResult) -> String {
    var parts = [
      "\(item.displayName)：有效任务 \(item.validCount) 件",
      "平均 \(TokenFormat.durationPrecise(item.averageSeconds)) · 中位 \(TokenFormat.durationPrecise(item.medianSeconds)) · 总耗时 \(TokenFormat.durationPrecise(item.totalSeconds))",
    ]
    if item.outlierCount > 0 {
      parts.append("已剔除 \(item.outlierCount) 项超 3 小时异常任务")
    }
    if let compareLabel = range.compareLabel {
      if let prev = item.previousAverageSeconds, let pct = item.changePercent {
        parts.append("环比\(compareLabel)（均 \(TokenFormat.durationPrecise(prev))）：\(TokenFormat.changePercent(pct))")
      } else {
        parts.append("\(compareLabel)无有效样本")
      }
    }
    parts.append("点击联动筛选该项目明细")
    return parts.joined(separator: " ｜ ")
  }

  private var toolDurationCard: some View {
    let items = snapshot.toolDurations
    let maxAvg = max(1.0, items.map(\.averageSeconds).max() ?? 1.0)
    let compareHeader = range.compareLabel.map { "较\($0)" }

    return VStack(alignment: .leading, spacing: 12) {
      HStack(spacing: 7) {
        Image(systemName: "gauge.with.dots.needle.67percent")
          .font(.system(size: 12, weight: .semibold))
          .foregroundStyle(DS.roleWorker)
        Text("按工具平均耗时")
          .font(.system(size: 13.5, weight: .semibold))
          .foregroundStyle(.primary)
        Spacer(minLength: 6)
        if let compareHeader {
          Text(compareHeader)
            .font(.system(size: 10.5))
            .foregroundStyle(.tertiary)
        }
      }

      if items.isEmpty {
        Text("暂无可对比的工具任务耗时")
          .font(.callout)
          .foregroundStyle(.tertiary)
          .frame(maxWidth: .infinity, alignment: .center)
          .padding(.vertical, 22)
      } else {
        VStack(spacing: 11) {
          ForEach(items) { item in
            let color = toolColor(item.tool)
            let ratio = CGFloat(item.averageSeconds / maxAvg)

            VStack(alignment: .leading, spacing: 6) {
              HStack(spacing: 9) {
                ZStack {
                  RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(color.opacity(0.14))
                  Image(systemName: MemberVisual.toolSymbol(item.tool.rawValue) ?? "terminal")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(color)
                }
                .frame(width: 24, height: 24)

                VStack(alignment: .leading, spacing: 1) {
                  HStack(spacing: 5) {
                    Text(item.tool.displayName)
                      .font(.system(size: 12.5, weight: .semibold))
                      .foregroundStyle(.primary)
                    Text("\(item.validCount) 任务")
                      .font(.system(size: 10.5).monospacedDigit())
                      .foregroundStyle(.secondary)
                  }
                  Text("中位 \(TokenFormat.durationPrecise(item.medianSeconds))")
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundStyle(.tertiary)
                }

                Spacer(minLength: 4)

                changeBadge(
                  percent: item.changePercent,
                  previousAverage: item.previousAverageSeconds,
                  compact: true
                )

                Text(TokenFormat.durationPrecise(item.averageSeconds))
                  .font(.system(size: 13, weight: .bold, design: .rounded).monospacedDigit())
                  .foregroundStyle(.primary)
                  .frame(minWidth: 48, alignment: .trailing)
              }

              GeometryReader { geo in
                ZStack(alignment: .leading) {
                  Capsule().fill(DS.quotaTrack)
                  Capsule()
                    .fill(LinearGradient(
                      colors: [color.opacity(0.75), color],
                      startPoint: .leading,
                      endPoint: .trailing
                    ))
                    .frame(width: max(6, geo.size.width * ratio))
                }
              }
              .frame(height: 6)
            }
            .help(toolDurationTooltip(item))
          }
        }
      }
    }
    .padding(18)
    .surfaceCard(radius: 14)
  }

  private func toolDurationTooltip(_ item: ToolDurationResult) -> String {
    var parts = [
      "\(item.tool.displayName)：有效任务 \(item.validCount) 件",
      "平均 \(TokenFormat.durationPrecise(item.averageSeconds)) · 中位 \(TokenFormat.durationPrecise(item.medianSeconds))",
    ]
    if item.outlierCount > 0 {
      parts.append("已剔除 \(item.outlierCount) 项超 3 小时异常任务")
    }
    if let compareLabel = range.compareLabel {
      if let prev = item.previousAverageSeconds, let pct = item.changePercent {
        parts.append("环比\(compareLabel)（均 \(TokenFormat.durationPrecise(prev))）：\(TokenFormat.changePercent(pct))")
      } else {
        parts.append("\(compareLabel)无有效样本")
      }
    }
    return parts.joined(separator: " ｜ ")
  }

  private var durationDistributionCard: some View {
    let summary = snapshot.durationSummary

    return VStack(alignment: .leading, spacing: 14) {
      HStack(spacing: 7) {
        Image(systemName: "chart.bar.fill")
          .font(.system(size: 12, weight: .semibold))
          .foregroundStyle(DS.quotaTime)
        Text("耗时分布（5 档区间）")
          .font(.system(size: 13.5, weight: .semibold))
          .foregroundStyle(.primary)

        if summary.validCount > 0 {
          Text("\(summary.validCount) 件入均")
            .font(.system(size: 10.5, weight: .medium).monospacedDigit())
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(Capsule().fill(DS.subtleFill))
        }

        if summary.outlierCount > 0 {
          Text("已剔除 \(summary.outlierCount) 项超 3h")
            .font(.system(size: 10, weight: .medium).monospacedDigit())
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(Capsule().fill(DS.subtleFill))
            .overlay(Capsule().strokeBorder(DS.border, lineWidth: 0.5))
        }

        Spacer(minLength: 8)

        Text("仅统计正式任务（派活 → 合并）")
          .font(.system(size: 10.5))
          .foregroundStyle(.tertiary)
      }

      if summary.validCount == 0 {
        Text("\(range.title)暂无可统计耗时的正式任务")
          .font(.callout)
          .foregroundStyle(.tertiary)
          .frame(maxWidth: .infinity, alignment: .center)
          .padding(.vertical, 20)
      } else {
        bucketBarChart(buckets: snapshot.durationBuckets, total: summary.validCount)
      }
    }
    .padding(18)
    .surfaceCard(radius: 14)
  }

  /// 今天视图：5 档耗时分桶竖柱图
  private func bucketBarChart(buckets: [DurationBucket], total: Int) -> some View {
    let maxCount = max(1, buckets.map(\.count).max() ?? 1)

    return HStack(alignment: .bottom, spacing: 14) {
      ForEach(buckets) { b in
        let color = bucketColor(b.kind)
        let ratio = CGFloat(b.count) / CGFloat(maxCount)

        VStack(spacing: 6) {
          // 顶数字 + 占比
          VStack(spacing: 1) {
            Text(b.count > 0 ? "\(b.count) 件" : "0")
              .font(.system(size: 12, weight: b.count > 0 ? .bold : .regular, design: .rounded).monospacedDigit())
              .foregroundStyle(b.count > 0 ? .primary : .tertiary)
            Text(b.count > 0 ? TokenFormat.percent(b.count, of: total) : "")
              .font(.system(size: 10).monospacedDigit())
              .foregroundStyle(.secondary)
              .frame(height: 12)
          }

          // 柱体容器
          GeometryReader { geo in
            ZStack(alignment: .bottom) {
              RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(DS.quotaTrack.opacity(0.55))
              if b.count > 0 {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                  .fill(LinearGradient(
                    colors: [color.opacity(0.75), color],
                    startPoint: .bottom,
                    endPoint: .top
                  ))
                  .frame(height: max(10, geo.size.height * ratio))
              }
            }
          }
          .frame(maxWidth: 68)
          .frame(height: 92)

          // 底部档位名
          Text(b.kind.label)
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(b.count > 0 ? .primary : .secondary)
        }
        .frame(maxWidth: .infinity)
        .help("\(b.kind.label)：\(b.count) 件任务（占 \(TokenFormat.percent(b.count, of: total))）")
      }
    }
    .padding(.top, 4)
  }

  /// 近 7 天视图：7 天每日平均耗时柱线结合趋势图
  private func dailyTrendChart(
    points: [DailyDurationPoint],
    overallAverage: TimeInterval?
  ) -> some View {
    let maxVal = max(
      60.0,
      max(points.compactMap(\.averageSeconds).max() ?? 0, overallAverage ?? 0) * 1.18
    )

    return VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 6) {
        Text("每日平均耗时")
          .font(.system(size: 11.5, weight: .semibold))
          .foregroundStyle(.secondary)
        Spacer()
        if let avg = overallAverage {
          HStack(spacing: 4) {
            Rectangle()
              .fill(DS.quotaTime.opacity(0.65))
              .frame(width: 12, height: 1.5)
            Text("\(range == .week ? "7 日均" : "区间均") \(TokenFormat.durationPrecise(avg))")
              .font(.system(size: 10.5).monospacedDigit())
              .foregroundStyle(.secondary)
          }
        }
      }

      // 柱 + 折线 + 均值基准虚线
      GeometryReader { geo in
        let plotTop: CGFloat = 20
        let plotBottom: CGFloat = 4
        let plotHeight = max(24, geo.size.height - plotTop - plotBottom)
        let count = max(1, points.count)
        let colW = geo.size.width / CGFloat(count)

        ZStack(alignment: .topLeading) {
          // 顶部与中部淡参考网格线
          ForEach([0.0, 0.5, 1.0], id: \.self) { frac in
            let y = plotTop + plotHeight * CGFloat(frac)
            Path { p in
              p.move(to: CGPoint(x: 0, y: y))
              p.addLine(to: CGPoint(x: geo.size.width, y: y))
            }
            .stroke(DS.divider, lineWidth: 0.7)
          }

          // 7 日均值虚线
          if let avg = overallAverage {
            let avgY = plotTop + plotHeight * CGFloat(1.0 - min(1.0, avg / maxVal))
            Path { p in
              p.move(to: CGPoint(x: 0, y: avgY))
              p.addLine(to: CGPoint(x: geo.size.width, y: avgY))
            }
            .stroke(DS.quotaTime.opacity(0.55), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
          }

          // 每日柱体
          ForEach(Array(points.enumerated()), id: \.element.id) { idx, pt in
            let centerX = colW * (CGFloat(idx) + 0.5)
            let barW = min(28, max(12, colW * 0.42))
            let isToday = idx == points.count - 1
            if let avg = pt.averageSeconds {
              let h = max(6, plotHeight * CGFloat(min(1.0, avg / maxVal)))
              let topY = plotTop + plotHeight - h
              RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(isToday ? DS.quotaTime.opacity(0.28) : DS.quotaTime.opacity(0.16))
                .frame(width: barW, height: h)
                .position(x: centerX, y: topY + h / 2)
            }
          }

          // 折线（连接有有效样本的日期）
          Path { p in
            var started = false
            for (idx, pt) in points.enumerated() {
              guard let avg = pt.averageSeconds else { continue }
              let x = colW * (CGFloat(idx) + 0.5)
              let y = plotTop + plotHeight * CGFloat(1.0 - min(1.0, avg / maxVal))
              if !started {
                p.move(to: CGPoint(x: x, y: y))
                started = true
              } else {
                p.addLine(to: CGPoint(x: x, y: y))
              }
            }
          }
          .stroke(DS.quotaTime, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))

          // 节点圆点 + 数值标签
          ForEach(Array(points.enumerated()), id: \.element.id) { idx, pt in
            let x = colW * (CGFloat(idx) + 0.5)
            let isToday = idx == points.count - 1
            if let avg = pt.averageSeconds {
              let y = plotTop + plotHeight * CGFloat(1.0 - min(1.0, avg / maxVal))
              Circle()
                .fill(DS.surface)
                .frame(width: 9, height: 9)
                .overlay(
                  Circle().stroke(DS.quotaTime, lineWidth: isToday ? 2.5 : 2)
                )
                .position(x: x, y: y)

              Text(TokenFormat.durationPrecise(avg))
                .font(.system(size: 9.5, weight: isToday ? .bold : .semibold).monospacedDigit())
                .foregroundStyle(isToday ? .primary : .secondary)
                .lineLimit(1)
                .position(x: x, y: max(8, y - 12))
            } else {
              Text("—")
                .font(.system(size: 10).monospacedDigit())
                .foregroundStyle(.tertiary)
                .position(x: x, y: plotTop + plotHeight - 6)
            }
          }
        }
      }
      .frame(height: 112)

      // 底部日期与件数行
      HStack(spacing: 0) {
        ForEach(Array(points.enumerated()), id: \.element.id) { idx, pt in
          let isToday = idx == points.count - 1
          VStack(spacing: 1) {
            Text(pt.label)
              .font(.system(size: 10.5, weight: isToday ? .semibold : .regular).monospacedDigit())
              .foregroundStyle(isToday ? .primary : .secondary)
            Text(pt.validCount > 0 ? "\(pt.validCount) 件" : "无")
              .font(.system(size: 9.5).monospacedDigit())
              .foregroundStyle(.tertiary)
          }
          .frame(maxWidth: .infinity)
          .help(dailyPointTooltip(pt))
        }
      }
    }
  }

  private func dailyPointTooltip(_ pt: DailyDurationPoint) -> String {
    if pt.validCount == 0 {
      if pt.outlierCount > 0 {
        return "\(pt.id)：无入均任务（另有 \(pt.outlierCount) 项超 3 小时异常任务）"
      }
      return "\(pt.id)：无有效正式任务"
    }
    var s = "\(pt.id)：\(pt.validCount) 件任务 · 平均 \(TokenFormat.durationPrecise(pt.averageSeconds)) · 中位 \(TokenFormat.durationPrecise(pt.medianSeconds))"
    if pt.outlierCount > 0 {
      s += " · 已剔除 \(pt.outlierCount) 项超 3h"
    }
    return s
  }

  /// 近 7 天右侧：5 档分桶紧凑横向摘要
  private func bucketCompactSummary(buckets: [DurationBucket], total: Int) -> some View {
    let maxCount = max(1, buckets.map(\.count).max() ?? 1)

    return VStack(alignment: .leading, spacing: 9) {
      HStack {
        Text("耗时区间分布")
          .font(.system(size: 11.5, weight: .semibold))
          .foregroundStyle(.secondary)
        Spacer()
        Text("共 \(total) 件")
          .font(.system(size: 10.5).monospacedDigit())
          .foregroundStyle(.tertiary)
      }

      VStack(spacing: 9) {
        ForEach(buckets) { b in
          let color = bucketColor(b.kind)
          let ratio = CGFloat(b.count) / CGFloat(maxCount)

          HStack(spacing: 8) {
            Circle()
              .fill(color)
              .frame(width: 7, height: 7)
            Text(b.kind.label)
              .font(.system(size: 11.5, weight: .medium))
              .foregroundStyle(b.count > 0 ? .primary : .secondary)
              .frame(width: 50, alignment: .leading)

            GeometryReader { geo in
              ZStack(alignment: .leading) {
                Capsule().fill(DS.quotaTrack)
                if b.count > 0 {
                  Capsule()
                    .fill(LinearGradient(
                      colors: [color.opacity(0.78), color],
                      startPoint: .leading,
                      endPoint: .trailing
                    ))
                    .frame(width: max(5, geo.size.width * ratio))
                }
              }
            }
            .frame(height: 6.5)

            Text(b.count > 0 ? "\(b.count) 件" : "0")
              .font(.system(size: 11, weight: b.count > 0 ? .semibold : .regular).monospacedDigit())
              .foregroundStyle(b.count > 0 ? .primary : .tertiary)
              .frame(width: 34, alignment: .trailing)

            Text(b.count > 0 ? TokenFormat.percent(b.count, of: total) : "")
              .font(.system(size: 10).monospacedDigit())
              .foregroundStyle(.tertiary)
              .frame(width: 30, alignment: .trailing)
          }
          .help("\(b.kind.label)：\(b.count) 件任务（占 \(TokenFormat.percent(b.count, of: total))）")
        }
      }
    }
  }

  private func bucketColor(_ kind: DurationBucket.Kind) -> Color {
    switch kind {
    case .under5m: DS.quotaNormal
    case .m5to15: DS.roleWorker
    case .m15to30: DS.quotaTime
    case .m30to60: DS.quotaWarning
    case .over60m: DS.quotaCritical
    }
  }

  // MARK: - 4. 底部整宽卡：任务与会话消耗排行

  private var entriesRankCard: some View {
    let rows = filteredEntries
    let maxTok = max(1, maxEntryTokens)

    return VStack(alignment: .leading, spacing: 12) {
      // 顶栏：标题 + 筛选 + 排序
      HStack(spacing: 10) {
        HStack(spacing: 7) {
          Image(systemName: "list.bullet.rectangle.portrait.fill")
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(DS.quotaTime)
          Text("任务与会话消耗")
            .font(.system(size: 13.5, weight: .semibold))
            .foregroundStyle(.primary)
          Text("\(rows.count)")
            .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(Capsule().fill(DS.subtleFill))
        }

        // 分类小胶囊
        HStack(spacing: 4) {
          ForEach(EntryFilter.allCases) { f in
            let active = entryFilter == f
            Button {
              withAnimation(.easeInOut(duration: 0.12)) { entryFilter = f }
            } label: {
              Text(f.title)
                .font(.system(size: 11, weight: active ? .semibold : .regular))
                .foregroundStyle(active ? .primary : .secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3.5)
                .background(
                  Capsule().fill(active ? DS.selectedFill : Color.clear)
                )
            }
            .buttonStyle(.plain)
          }
        }

        Spacer(minLength: 8)

        // 排序切换
        Picker("排序", selection: $entrySort) {
          ForEach(EntrySort.allCases) { s in
            Text(s.title).tag(s)
          }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .controlSize(.small)
        .frame(width: 224)
      }

      Rectangle().fill(DS.divider).frame(height: 1)

      if rows.isEmpty {
        Text("当前筛选条件下没有记录")
          .font(.callout)
          .foregroundStyle(.tertiary)
          .frame(maxWidth: .infinity, alignment: .center)
          .padding(.vertical, 24)
      } else {
        LazyVStack(spacing: 2) {
          ForEach(rows) { entry in
            WorkEntryRowView(
              entry: entry,
              range: range,
              maxTokens: maxTok,
              projColor: projectColor(entry.projectColorIndex),
              barColor: entry.category == .task ? projectColor(entry.projectColorIndex) : categoryColor(entry.category),
              visual: avatarVisual(for: entry),
              tooltip: entryTooltip(entry)
            )
          }
        }
      }
    }
    .padding(18)
    .surfaceCard(radius: 14)
  }

  private func avatarVisual(for entry: WorkEntry) -> MemberVisual {
    switch entry.category {
    case .brain:
      return MemberVisual.forRole(.brain, tool: entry.tool.rawValue)
    case .deploy:
      return MemberVisual(
        symbol: "shippingbox.fill",
        tint: DS.roleQA,
        badge: MemberVisual.toolSymbol(entry.tool.rawValue),
        badgeHelp: entry.tool.displayName
      )
    case .qa:
      return MemberVisual.forRole(.qa, tool: entry.tool.rawValue)
    case .task:
      return MemberVisual.forRole(entry.role == .none ? .worker : entry.role, tool: entry.tool.rawValue)
    }
  }

  private func entryTooltip(_ entry: WorkEntry) -> String {
    var parts = ["\(entry.projectDisplayName) · \(entry.title)"]
    if let u = entry.usage {
      parts.append("合计 \(TokenFormat.exact(u.totalTokens))（输入 \(TokenFormat.exact(u.inputTokens)) · 输出 \(TokenFormat.exact(u.outputTokens))）")
      if u.cacheReadTokens > 0 || u.cacheWriteTokens > 0 {
        parts.append("缓存读取 \(TokenFormat.exact(u.cacheReadTokens)) · 缓存写入 \(TokenFormat.exact(u.cacheWriteTokens))")
      }
      if u.turns > 0 {
        parts.append("\(u.turns) 轮响应")
      }
      if let m = u.model, !m.isEmpty {
        parts.append("模型 \(m)")
      }
    } else if let note = entry.tokenNote, !note.isEmpty {
      parts.append(note)
    } else {
      parts.append("未找到对应本地会话的 token 记录")
    }
    if entry.isDurationOutlier, let dur = TokenFormat.duration(entry.durationSeconds) {
      parts.append("耗时 \(dur)（超过 3 小时，未计入平均与中位耗时）")
    }
    return parts.joined(separator: "\n")
  }

  // MARK: - 5. 底部口径与数据来源脚注

  private var footnoteBar: some View {
    HStack(spacing: 8) {
      Image(systemName: "info.circle")
        .font(.system(size: 11))
        .foregroundStyle(.tertiary)
      Group {
        let cacheSum = snapshot.totalUsage.cacheReadTokens + snapshot.totalUsage.cacheWriteTokens
        if snapshot.usesZhiliangTokens {
          Text("口径：Token 直接来自知量（含缓存读写 \(TokenFormat.compact(cacheSum))，与知量统计完全一致）· 耗时仅统计正式任务（超 3h 不入均）· 只读本地")
        } else if cacheSum > 0 {
          Text("口径：Token 含缓存读写（\(TokenFormat.compact(cacheSum))）与 Claude 子代理（与知量一致）· 耗时仅统计正式任务（超 3h 不入均）· 只读本地")
        } else {
          Text("口径：Token 含缓存读写与 Claude 子代理（与知量一致）· 耗时仅统计正式任务（超 3h 不入均）· 只读本地")
        }
      }
      .font(.system(size: 11))
      .foregroundStyle(.secondary)

      Spacer(minLength: 8)

      if !snapshot.usesZhiliangTokens {
        let zlInstalled = ZhiliangApp.installed
        Button {
          if zlInstalled {
            ZhiliangApp.launch()
          } else {
            ZhiliangApp.openDownloadPage()
          }
        } label: {
          HStack(spacing: 4) {
            Image(systemName: zlInstalled ? "play.circle" : "arrow.down.circle")
              .font(.system(size: 10.5))
            Text(zlInstalled ? "打开知量同步完整统计" : "下载知量查看实时额度与完整统计")
              .font(.system(size: 11, weight: .medium))
          }
          .foregroundStyle(Color.accentColor)
        }
        .buttonStyle(.plain)
        .help(zlInstalled ? "启动本机知量，实时汇总 Claude / Codex / agy / OpenCode Token" : "前往 GitHub 下载知量（\(ZhiliangApp.downloadURL)）")
      } else if !snapshot.unavailableTools.isEmpty {
        let names = snapshot.unavailableTools.map(\.displayName).joined(separator: "、")
        Text("\(names) 未读到本地 token 记录（已标「—」，不估算）")
          .font(.system(size: 11))
          .foregroundStyle(DS.roleQA)
      } else if snapshot.missingTokenEntries > 0 {
        Text("\(snapshot.missingTokenEntries) 项未找到本地记录（已标「—」，不估算）")
          .font(.system(size: 11))
          .foregroundStyle(DS.roleQA)
      }
    }
    .padding(.horizontal, 6)
    .padding(.top, 2)
  }

  // MARK: - 配色映射（完全对齐完成时间线和海印主题色盘）

  private func projectColor(_ index: Int) -> Color {
    AssistantTimelineData.laneColor(index, isGlobal: false)
  }

  private func toolColor(_ tool: AITool) -> Color {
    MemberVisual.toolTint(tool.rawValue)
  }

  private func categoryColor(_ cat: WorkEntry.Category) -> Color {
    switch cat {
    case .task: DS.roleWorker
    case .brain: DS.roleBrain
    case .deploy: DS.roleQA
    case .qa: DS.roleAssistant
    }
  }
}

// MARK: - 独立任务/会话排行行（本地化 hover 状态，避免滑过时触发整页重绘）

private struct WorkEntryRowView: View {
  var entry: WorkEntry
  var range: AssistantTimelineRange
  var maxTokens: Int
  var projColor: Color
  var barColor: Color
  var visual: MemberVisual
  var tooltip: String

  @State private var isHovered = false

  private var ratio: CGFloat {
    guard let u = entry.usage, maxTokens > 0 else { return 0 }
    return CGFloat(u.totalTokens) / CGFloat(maxTokens)
  }

  var body: some View {
    HStack(spacing: 11) {
      RoundedRectangle(cornerRadius: 2, style: .continuous)
        .fill(projColor)
        .frame(width: 3, height: 30)

      MemberAvatar(visual: visual, size: 28)

      VStack(alignment: .leading, spacing: 3) {
        HStack(spacing: 6) {
          if let code = entry.taskCode, !code.isEmpty {
            let tagTint: Color = {
              switch entry.category {
              case .task: return projColor
              case .brain: return DS.roleBrain
              case .deploy: return DS.roleQA
              case .qa: return DS.roleAssistant
              }
            }()
            Text(code)
              .font(.system(size: 10.5, weight: .bold, design: .monospaced))
              .foregroundStyle(tagTint)
              .padding(.horizontal, 6)
              .padding(.vertical, 1.5)
              .background(Capsule().fill(tagTint.opacity(0.13)))
          }

          Text(entry.title)
            .font(.system(size: 12.8, weight: .medium))
            .foregroundStyle(.primary)
            .lineLimit(1)
            .truncationMode(.tail)
        }

        HStack(spacing: 6) {
          Text(entry.projectDisplayName)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(projColor)
          Text("·").foregroundStyle(.tertiary)
          Text(entry.agentDisplayName)
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .lineLimit(1)
          if let dur = TokenFormat.duration(entry.durationSeconds) {
            Text("·").foregroundStyle(.tertiary)
            HStack(spacing: 2.5) {
              Image(systemName: "clock")
                .font(.system(size: 9.5))
              Text(dur)
            }
            .font(.system(size: 10.5).monospacedDigit())
            .foregroundStyle(.secondary)
            if entry.isDurationOutlier {
              Text("未入均")
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Capsule().fill(DS.subtleFill))
                .overlay(Capsule().strokeBorder(DS.border, lineWidth: 0.5))
                .help("耗时超过 3 小时，视为挂起或过夜异常值，不计入平均与中位耗时")
            }
          }
          Text("·").foregroundStyle(.tertiary)
          Text(TokenFormat.timeLabel(entry.date, range: range))
            .font(.system(size: 10.5).monospacedDigit())
            .foregroundStyle(.tertiary)
        }
      }

      Spacer(minLength: 12)

      GeometryReader { geo in
        ZStack(alignment: .leading) {
          Capsule().fill(DS.quotaTrack)
          if let u = entry.usage, u.totalTokens > 0 {
            Capsule()
              .fill(LinearGradient(
                colors: [barColor.opacity(0.75), barColor],
                startPoint: .leading,
                endPoint: .trailing
              ))
              .frame(width: max(5, geo.size.width * ratio))
          }
        }
      }
      .frame(width: 116, height: 6)

      Group {
        if let u = entry.usage {
          VStack(alignment: .trailing, spacing: 1) {
            Text(TokenFormat.compact(u.totalTokens))
              .font(.system(size: 13, weight: .bold, design: .rounded).monospacedDigit())
              .foregroundStyle(.primary)
            let nonCache = u.inputTokens + u.outputTokens
            if u.cacheReadTokens > 0 && nonCache > 0 {
              Text("新 \(TokenFormat.compact(nonCache))")
                .font(.system(size: 9.5).monospacedDigit())
                .foregroundStyle(.tertiary)
            }
          }
        } else if entry.countedInBrain {
          Text("计入大脑")
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(DS.roleBrain)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(DS.roleBrain.opacity(0.12)))
        } else {
          Text("—")
            .font(.system(size: 13, weight: .semibold).monospacedDigit())
            .foregroundStyle(.tertiary)
        }
      }
      .frame(width: 72, alignment: .trailing)
    }
    .padding(.horizontal, 10)
    .padding(.vertical, 7)
    .background(
      RoundedRectangle(cornerRadius: 9, style: .continuous)
        .fill(isHovered ? DS.hoverFill : Color.clear)
    )
    .contentShape(Rectangle())
    .onHover { isHovered = $0 }
    .help(tooltip)
  }
}

// MARK: - 通用多日指标折线图卡片（柱 + 折线 + 日均虚线 + 自适应横轴标签）

private struct DailyLinePoint: Identifiable {
  var id: String
  var label: String
  var value: Double
  var hasValue: Bool
  var valueLabel: String
  var subLabel: String?
  var tooltip: String
}

private struct DailyMetricLineCard: View {
  var title: String
  var icon: String
  var tint: Color
  var summaryBadge: String
  var averageLabel: String?
  var averageValue: Double?
  var points: [DailyLinePoint]
  var modeToggle: (options: [String], selectedIndex: Int, onSelect: (Int) -> Void)? = nil

  @State private var hoveredIndex: Int? = nil

  private var maxValue: Double {
    let peak = max(points.map(\.value).max() ?? 0, averageValue ?? 0)
    return max(1.0, peak * 1.22)
  }

  /// 天数较多时自动稀疏横轴文字，避免 14~31 天重叠
  private func shouldShowAxisLabel(at idx: Int) -> Bool {
    let n = points.count
    if n <= 8 { return true }
    if idx == 0 || idx == n - 1 { return true }
    let step = n <= 15 ? 2 : (n <= 24 ? 4 : 5)
    return idx % step == 0
  }

  private var hoveredPoint: DailyLinePoint? {
    guard let idx = hoveredIndex, points.indices.contains(idx) else { return nil }
    return points[idx]
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 6) {
        Image(systemName: icon)
          .font(.system(size: 11, weight: .semibold))
          .foregroundStyle(tint)
          .frame(width: 22, height: 22)
          .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(tint.opacity(0.13)))
        Text(title)
          .font(.system(size: 13, weight: .semibold))
          .foregroundStyle(.primary)
          .lineLimit(1)
        Spacer(minLength: 4)
        if let toggle = modeToggle {
          HStack(spacing: 2) {
            ForEach(Array(toggle.options.enumerated()), id: \.offset) { idx, label in
              let active = idx == toggle.selectedIndex
              Button {
                toggle.onSelect(idx)
              } label: {
                Text(label)
                  .font(.system(size: 10, weight: active ? .semibold : .regular))
                  .foregroundStyle(active ? tint : .secondary)
                  .padding(.horizontal, 6)
                  .padding(.vertical, 2)
                  .background(Capsule().fill(active ? tint.opacity(0.14) : Color.clear))
              }
              .buttonStyle(.plain)
            }
          }
          .padding(1.5)
          .background(Capsule().fill(DS.subtleFill))
        }
        Text(summaryBadge)
          .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
          .foregroundStyle(tint)
          .padding(.horizontal, 6.5)
          .padding(.vertical, 2)
          .background(Capsule().fill(tint.opacity(0.12)))
      }

      // 第二行：悬停时即时显示选中日期与数值，未悬停显示日均基准
      HStack(spacing: 6) {
        if let hp = hoveredPoint {
          HStack(spacing: 5) {
            Circle()
              .fill(tint)
              .frame(width: 6, height: 6)
            Text(hp.id)
              .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
              .foregroundStyle(.primary)
            Text(hp.valueLabel)
              .font(.system(size: 11, weight: .bold, design: .rounded).monospacedDigit())
              .foregroundStyle(tint)
            if let sub = hp.subLabel {
              Text("· \(sub)")
                .font(.system(size: 10).monospacedDigit())
                .foregroundStyle(.secondary)
            }
          }
          .padding(.horizontal, 7)
          .padding(.vertical, 2)
          .background(Capsule().fill(tint.opacity(0.11)))
        } else if let avgText = averageLabel {
          HStack(spacing: 4) {
            Rectangle()
              .fill(tint.opacity(0.6))
              .frame(width: 10, height: 1.5)
            Text(avgText)
              .font(.system(size: 10).monospacedDigit())
              .foregroundStyle(.secondary)
          }
        }
        Spacer(minLength: 0)
      }
      .frame(height: 20)

      GeometryReader { geo in
        let plotTop: CGFloat = 22
        let plotBottom: CGFloat = 4
        let plotHeight = max(24, geo.size.height - plotTop - plotBottom)
        let count = max(1, points.count)
        let colW = geo.size.width / CGFloat(count)
        let maxV = maxValue

        ZStack(alignment: .topLeading) {
          ForEach([0.0, 0.5, 1.0], id: \.self) { frac in
            let y = plotTop + plotHeight * CGFloat(frac)
            Path { p in
              p.move(to: CGPoint(x: 0, y: y))
              p.addLine(to: CGPoint(x: geo.size.width, y: y))
            }
            .stroke(DS.divider, lineWidth: 0.65)
          }

          if let avg = averageValue, avg > 0 {
            let avgY = plotTop + plotHeight * CGFloat(1.0 - min(1.0, avg / maxV))
            Path { p in
              p.move(to: CGPoint(x: 0, y: avgY))
              p.addLine(to: CGPoint(x: geo.size.width, y: avgY))
            }
            .stroke(tint.opacity(0.45), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
          }

          // 悬停竖直引导虚线
          if let hIdx = hoveredIndex, points.indices.contains(hIdx) {
            let hx = colW * (CGFloat(hIdx) + 0.5)
            Path { p in
              p.move(to: CGPoint(x: hx, y: plotTop - 4))
              p.addLine(to: CGPoint(x: hx, y: plotTop + plotHeight))
            }
            .stroke(tint.opacity(0.45), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
          }

          ForEach(Array(points.enumerated()), id: \.element.id) { idx, pt in
            let centerX = colW * (CGFloat(idx) + 0.5)
            let barW = min(22, max(4, colW * 0.42))
            let isLast = idx == points.count - 1
            let isHov = hoveredIndex == idx
            if pt.value > 0 {
              let h = max(4, plotHeight * CGFloat(min(1.0, pt.value / maxV)))
              let topY = plotTop + plotHeight - h
              RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(isHov ? tint.opacity(0.42) : (isLast ? tint.opacity(0.24) : tint.opacity(0.14)))
                .frame(width: barW, height: h)
                .position(x: centerX, y: topY + h / 2)
            }
          }

          Path { p in
            for (idx, pt) in points.enumerated() {
              let x = colW * (CGFloat(idx) + 0.5)
              let y = plotTop + plotHeight * CGFloat(1.0 - min(1.0, pt.value / maxV))
              if idx == 0 {
                p.move(to: CGPoint(x: x, y: y))
              } else {
                p.addLine(to: CGPoint(x: x, y: y))
              }
            }
          }
          .stroke(tint, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))

          ForEach(Array(points.enumerated()), id: \.element.id) { idx, pt in
            let x = colW * (CGFloat(idx) + 0.5)
            let y = plotTop + plotHeight * CGFloat(1.0 - min(1.0, pt.value / maxV))
            let isLast = idx == points.count - 1
            let isHov = hoveredIndex == idx
            let dotSize: CGFloat = isHov ? 10 : (points.count <= 14 ? 7.5 : 5)

            Circle()
              .fill(isHov ? tint : (pt.value > 0 ? DS.surface : DS.subtleFill))
              .frame(width: dotSize, height: dotSize)
              .overlay(
                Circle().stroke(isHov ? DS.surface : tint.opacity(pt.value > 0 ? 1 : 0.4), lineWidth: isHov ? 2 : (isLast ? 2.2 : 1.6))
              )
              .position(x: x, y: y)
              .allowsHitTesting(false)
          }

          // 悬停即时气泡：直接显示当天日期和数值，不遮挡且自动夹紧左右边界
          if let hIdx = hoveredIndex, points.indices.contains(hIdx) {
            let pt = points[hIdx]
            let rawX = colW * (CGFloat(hIdx) + 0.5)
            let clampedX = min(max(rawX, 54), max(54, geo.size.width - 54))
            let y = plotTop + plotHeight * CGFloat(1.0 - min(1.0, pt.value / maxV))
            let bubbleY = max(10, y - 16)

            HStack(spacing: 4) {
              Text(pt.label)
                .font(.system(size: 9.5, weight: .medium).monospacedDigit())
                .foregroundStyle(.secondary)
              Text(pt.valueLabel)
                .font(.system(size: 10, weight: .bold, design: .rounded).monospacedDigit())
                .foregroundStyle(.primary)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(
              RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(DS.surface)
                .shadow(color: DS.shadow, radius: 4, y: 1)
            )
            .overlay(
              RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(tint.opacity(0.45), lineWidth: 0.8)
            )
            .fixedSize()
            .position(x: clampedX, y: bubbleY)
            .allowsHitTesting(false)
          }
        }
        .frame(width: geo.size.width, height: geo.size.height)
        .contentShape(Rectangle())
        .onContinuousHover { phase in
          switch phase {
          case .active(let location):
            guard colW > 0, !points.isEmpty else { return }
            let idx = max(0, min(points.count - 1, Int(location.x / colW)))
            if hoveredIndex != idx {
              hoveredIndex = idx
            }
          case .ended:
            hoveredIndex = nil
          }
        }
      }
      .frame(height: 112)

      HStack(spacing: 0) {
        ForEach(Array(points.enumerated()), id: \.element.id) { idx, pt in
          let isLast = idx == points.count - 1
          let isHov = hoveredIndex == idx
          Text((isHov || shouldShowAxisLabel(at: idx)) ? pt.label : "")
            .font(.system(size: 9.5, weight: (isHov || isLast) ? .semibold : .regular).monospacedDigit())
            .foregroundStyle(isHov ? tint : (isLast ? .primary : .secondary))
            .lineLimit(1)
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
            .onHover { inside in
              if inside {
                hoveredIndex = idx
              } else if hoveredIndex == idx {
                hoveredIndex = nil
              }
            }
            .help(pt.tooltip)
        }
      }
    }
    .padding(16)
    .surfaceCard(radius: 14)
  }
}
