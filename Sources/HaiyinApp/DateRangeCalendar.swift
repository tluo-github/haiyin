import HaiyinCore
import Foundation
import SwiftUI

// MARK: - 日历区间选择纯函数与状态机（便于单测）

enum DateRangeQuickPreset: String, CaseIterable, Identifiable, Sendable {
  case dayBeforeYesterday
  case thisWeek
  case lastWeek
  case thisMonth
  case lastMonth

  var id: String { rawValue }

  var title: String {
    switch self {
    case .dayBeforeYesterday: "前天"
    case .thisWeek: "本周"
    case .lastWeek: "上周"
    case .thisMonth: "本月"
    case .lastMonth: "上月"
    }
  }

  /// 按周一为一周起点计算快捷预设的日期范围（含首尾两天），可选应用最大天数截断
  func range(
    now: Date = Date(),
    calendar: Calendar = .current,
    maxDays: Int? = nil
  ) -> AssistantTimelineRange {
    let today = calendar.startOfDay(for: now)
    let raw: AssistantTimelineRange
    switch self {
    case .dayBeforeYesterday:
      let d = calendar.date(byAdding: .day, value: -2, to: today) ?? today
      raw = .custom(start: d, end: d)

    case .thisWeek:
      let monday = DateRangeCalendarLogic.startOfWeekMonday(for: today, calendar: calendar)
      raw = .custom(start: monday, end: today)

    case .lastWeek:
      let thisMonday = DateRangeCalendarLogic.startOfWeekMonday(for: today, calendar: calendar)
      let lastMonday = calendar.date(byAdding: .day, value: -7, to: thisMonday) ?? thisMonday
      let lastSunday = calendar.date(byAdding: .day, value: 6, to: lastMonday) ?? lastMonday
      raw = .custom(start: lastMonday, end: lastSunday)

    case .thisMonth:
      let first = DateRangeCalendarLogic.startOfMonth(for: today, calendar: calendar)
      raw = .custom(start: first, end: today)

    case .lastMonth:
      let thisFirst = DateRangeCalendarLogic.startOfMonth(for: today, calendar: calendar)
      let lastMonthFirst = calendar.date(byAdding: .month, value: -1, to: thisFirst) ?? thisFirst
      let lastMonthEnd = calendar.date(byAdding: .day, value: -1, to: thisFirst) ?? lastMonthFirst
      raw = .custom(start: lastMonthFirst, end: lastMonthEnd)
    }

    if let limit = maxDays {
      return raw.clamped(maxDays: limit, calendar: calendar)
    }
    return raw
  }
}

enum DateRangeCalendarLogic {
  struct TapResult: Equatable, Sendable {
    var range: AssistantTimelineRange
    /// 第一次点后记录锚点；第二次组成区间后清空，供第三次点击重新开始选单日
    var nextAnchor: Date?
    /// 是否触发了 maxDays 截断（例如时间线页超过 31 天）
    var wasClamped: Bool
  }

  /// 点击日期状态机：
  /// - 未来日期忽略（返回 nil）
  /// - 第一次点（anchor == nil）：选中单日并记住 anchor，立即生效
  /// - 第二次点（anchor != nil）：自动排序成区间，清空 anchor；超过 maxDays 自动截成结束日往前 maxDays 天
  /// - 第三次点：因 anchor 已清空，重新开始选单日
  static func handleDayTap(
    _ day: Date,
    anchor: Date?,
    maxDays: Int? = nil,
    now: Date = Date(),
    calendar: Calendar = .current
  ) -> TapResult? {
    let todayStart = calendar.startOfDay(for: now)
    let clicked = calendar.startOfDay(for: day)
    guard clicked <= todayStart else { return nil }

    guard let rawAnchor = anchor else {
      return TapResult(
        range: .custom(start: clicked, end: clicked),
        nextAnchor: clicked,
        wasClamped: false
      )
    }

    let first = calendar.startOfDay(for: rawAnchor)
    let lo = min(first, clicked)
    let hi = max(first, clicked)
    let rawRange = AssistantTimelineRange.custom(start: lo, end: hi)

    if let limit = maxDays {
      let days = (calendar.dateComponents([.day], from: lo, to: hi).day ?? 0) + 1
      if days > limit {
        return TapResult(
          range: rawRange.clamped(maxDays: limit, calendar: calendar),
          nextAnchor: nil,
          wasClamped: true
        )
      }
    }

    return TapResult(
      range: rawRange,
      nextAnchor: nil,
      wasClamped: false
    )
  }

  /// 单次扫描 events，按天汇总有完成任务（merge / deploy）的日期零点集合
  static func completedDays(
    from events: [HaiyinEvent],
    hiddenProjects: Set<String> = [],
    calendar: Calendar = .current
  ) -> Set<Date> {
    var days = Set<Date>()
    days.reserveCapacity(64)
    for e in events {
      guard e.kind == "merge" || e.kind == "deploy" else { continue }
      if let proj = e.project?.trimmingCharacters(in: .whitespacesAndNewlines),
         !proj.isEmpty,
         hiddenProjects.contains(proj) {
        continue
      }
      guard let date = e.date ?? HaiyinTime.parse(e.ts) else { continue }
      days.insert(calendar.startOfDay(for: date))
    }
    return days
  }

  /// 返回某日期所在周的周一零点（周一为一周起点）
  static func startOfWeekMonday(for date: Date, calendar: Calendar = .current) -> Date {
    let day = calendar.startOfDay(for: date)
    let weekday = calendar.component(.weekday, from: day) // 1=周日, 2=周一 ... 7=周六
    let daysFromMonday = (weekday + 5) % 7
    return calendar.date(byAdding: .day, value: -daysFromMonday, to: day) ?? day
  }

  /// 返回某日期所在月 1 号零点
  static func startOfMonth(for date: Date, calendar: Calendar = .current) -> Date {
    let comps = calendar.dateComponents([.year, .month], from: date)
    return calendar.date(from: comps).map { calendar.startOfDay(for: $0) } ?? calendar.startOfDay(for: date)
  }

  /// 翻月（offset = -1 上月，+1 下月）
  static func shiftMonth(_ month: Date, by offset: Int, calendar: Calendar = .current) -> Date {
    let base = startOfMonth(for: month, calendar: calendar)
    return calendar.date(byAdding: .month, value: offset, to: base).map { startOfMonth(for: $0, calendar: calendar) } ?? base
  }

  /// 能否向右翻到下个月（不允许翻进未来月份）
  static func canGoNextMonth(displayedMonth: Date, now: Date = Date(), calendar: Calendar = .current) -> Bool {
    let currentMonth = startOfMonth(for: now, calendar: calendar)
    let shown = startOfMonth(for: displayedMonth, calendar: calendar)
    return shown < currentMonth
  }

  /// 生成某个月的月历网格（周一开头，固定 42 格 = 6 行 × 7 列，保证翻月高度不抖动）
  static func monthGridDays(for month: Date, calendar: Calendar = .current) -> [Date?] {
    let firstDay = startOfMonth(for: month, calendar: calendar)
    let weekday = calendar.component(.weekday, from: firstDay)
    let leadingEmpty = (weekday + 5) % 7
    let count = calendar.range(of: .day, in: .month, for: firstDay)?.count ?? 30

    var cells: [Date?] = Array(repeating: nil, count: leadingEmpty)
    cells.reserveCapacity(42)
    for offset in 0..<count {
      let day = calendar.date(byAdding: .day, value: offset, to: firstDay)
      cells.append(day.map { calendar.startOfDay(for: $0) })
    }
    while cells.count < 42 {
      cells.append(nil)
    }
    return cells
  }

  /// 月份标题（如「2026 年 12 月」）
  static func monthTitle(for month: Date, calendar: Calendar = .current) -> String {
    let c = calendar.dateComponents([.year, .month], from: month)
    return "\(c.year ?? 0) 年 \(c.month ?? 0) 月"
  }
}

// MARK: - 自绘双主题月历弹窗（左侧快捷 + 右侧周一开头月历网格）

struct DateRangeCalendarPopover: View {
  @Binding var range: AssistantTimelineRange
  var completedDays: Set<Date>
  var maxDays: Int? = nil
  var onClose: () -> Void

  @Environment(\.colorScheme) private var scheme
  @State private var displayedMonth: Date
  @State private var anchorDay: Date? = nil
  @State private var hoveredDay: Date? = nil
  @State private var hoveredPreset: DateRangeQuickPreset? = nil
  @State private var wasClampedNotice = false

  private let calendar = Calendar.current
  private let weekdayHeaders = ["一", "二", "三", "四", "五", "六", "日"]

  init(
    range: Binding<AssistantTimelineRange>,
    completedDays: Set<Date>,
    maxDays: Int? = nil,
    onClose: @escaping () -> Void
  ) {
    self._range = range
    self.completedDays = completedDays
    self.maxDays = maxDays
    self.onClose = onClose
    let initialDate = range.wrappedValue.dayBounds()?.end ?? Date()
    self._displayedMonth = State(initialValue: DateRangeCalendarLogic.startOfMonth(for: initialDate))
  }

  private var todayStart: Date {
    calendar.startOfDay(for: Date())
  }

  private var selectedBounds: (start: Date, end: Date)? {
    range.dayBounds(now: todayStart, calendar: calendar)
  }

  private var accentColor: Color {
    DS.stepBlue
  }

  private var bandFill: Color {
    accentColor.opacity(scheme == .dark ? 0.24 : 0.13)
  }

  private var gridCells: [Date?] {
    DateRangeCalendarLogic.monthGridDays(for: displayedMonth, calendar: calendar)
  }

  private var canStepNextMonth: Bool {
    DateRangeCalendarLogic.canGoNextMonth(displayedMonth: displayedMonth, now: todayStart, calendar: calendar)
  }

  var body: some View {
    HStack(spacing: 0) {
      presetSidebar
      Rectangle().fill(DS.divider).frame(width: 1)
      calendarPanel
    }
    .background(DS.elevated)
    .frame(width: 364)
  }

  // MARK: 左侧快捷栏

  private var presetSidebar: some View {
    VStack(alignment: .leading, spacing: 4) {
      Text("快捷范围")
        .font(.system(size: 10.5, weight: .semibold))
        .foregroundStyle(.tertiary)
        .padding(.horizontal, 8)
        .padding(.bottom, 4)

      ForEach(DateRangeQuickPreset.allCases) { preset in
        let presetRange = preset.range(now: todayStart, calendar: calendar, maxDays: maxDays)
        let active = (range == presetRange)
        let hovered = (hoveredPreset == preset)

        Button {
          range = presetRange
          anchorDay = nil
          wasClampedNotice = false
          onClose()
        } label: {
          HStack(spacing: 6) {
            Text(preset.title)
              .font(.system(size: 12, weight: active ? .semibold : .medium))
              .foregroundStyle(active ? accentColor : .primary)
            Spacer(minLength: 0)
            if active {
              Circle()
                .fill(accentColor)
                .frame(width: 5, height: 5)
            }
          }
          .padding(.horizontal, 8)
          .padding(.vertical, 6)
          .frame(maxWidth: .infinity, alignment: .leading)
          .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
              .fill(active ? accentColor.opacity(scheme == .dark ? 0.2 : 0.12) : (hovered ? DS.hoverFill : Color.clear))
          )
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in
          hoveredPreset = inside ? preset : (hoveredPreset == preset ? nil : hoveredPreset)
        }
      }

      Spacer(minLength: 8)
    }
    .padding(.horizontal, 8)
    .padding(.vertical, 12)
    .frame(width: 92, alignment: .topLeading)
    .background(DS.listBg)
  }

  // MARK: 右侧月历面板

  private var calendarPanel: some View {
    VStack(spacing: 0) {
      // 月份导航栏
      HStack(spacing: 6) {
        navButton(symbol: "chevron.left", disabled: false, help: "上个月") {
          displayedMonth = DateRangeCalendarLogic.shiftMonth(displayedMonth, by: -1, calendar: calendar)
        }

        Spacer(minLength: 4)

        Button {
          displayedMonth = DateRangeCalendarLogic.startOfMonth(for: todayStart, calendar: calendar)
        } label: {
          Text(DateRangeCalendarLogic.monthTitle(for: displayedMonth, calendar: calendar))
            .font(.system(size: 13, weight: .semibold).monospacedDigit())
            .foregroundStyle(.primary)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.clear))
        }
        .buttonStyle(.plain)
        .help("回到本月")

        Spacer(minLength: 4)

        navButton(symbol: "chevron.right", disabled: !canStepNextMonth, help: "下个月") {
          displayedMonth = DateRangeCalendarLogic.shiftMonth(displayedMonth, by: 1, calendar: calendar)
        }
      }
      .padding(.horizontal, 12)
      .padding(.top, 11)
      .padding(.bottom, 8)

      // 星期表头（周一开头）
      HStack(spacing: 0) {
        ForEach(weekdayHeaders, id: \.self) { label in
          Text(label)
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
        }
      }
      .padding(.horizontal, 10)
      .padding(.bottom, 4)

      // 6 行 × 7 列月历网格
      VStack(spacing: 3) {
        ForEach(0..<6, id: \.self) { row in
          HStack(spacing: 0) {
            ForEach(0..<7, id: \.self) { col in
              let idx = row * 7 + col
              if let day = gridCells[idx] {
                dayCell(day, col: col)
              } else {
                Color.clear
                  .frame(maxWidth: .infinity)
                  .frame(height: 32)
              }
            }
          }
        }
      }
      .padding(.horizontal, 10)
      .padding(.bottom, 9)

      Rectangle().fill(DS.divider).frame(height: 1)

      // 底部状态提示行
      footerBar
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
    .frame(maxWidth: .infinity)
  }

  private func navButton(symbol: String, disabled: Bool, help: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Image(systemName: symbol)
        .font(.system(size: 11, weight: .semibold))
        .foregroundStyle(disabled ? .tertiary : .secondary)
        .frame(width: 24, height: 24)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(DS.subtleFill))
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .disabled(disabled)
    .help(help)
  }

  private func dayCell(_ day: Date, col: Int) -> some View {
    let isFuture = day > todayStart
    let isToday = calendar.isDate(day, inSameDayAs: todayStart)
    let hasCompleted = !isFuture && completedDays.contains(day)
    let dayNumber = calendar.component(.day, from: day)

    let bounds = selectedBounds
    let isStart = bounds.map { calendar.isDate(day, inSameDayAs: $0.start) } ?? false
    let isEnd = bounds.map { calendar.isDate(day, inSameDayAs: $0.end) } ?? false
    let isEndpoint = isStart || isEnd
    let isMultiDay = bounds.map { !calendar.isDate($0.start, inSameDayAs: $0.end) } ?? false
    let isMiddle = bounds.map { day > $0.start && day < $0.end } ?? false
    let isHovered = !isFuture && hoveredDay.map { calendar.isDate(day, inSameDayAs: $0) } == true

    let textColor: Color = {
      if isFuture { return .secondary.opacity(0.35) }
      if isEndpoint { return .white }
      if isToday { return accentColor }
      return .primary
    }()

    let dotColor: Color = isEndpoint ? Color.white.opacity(0.92) : accentColor.opacity(0.85)

    return Button {
      guard let result = DateRangeCalendarLogic.handleDayTap(
        day,
        anchor: anchorDay,
        maxDays: maxDays,
        now: todayStart,
        calendar: calendar
      ) else { return }
      range = result.range
      anchorDay = result.nextAnchor
      wasClampedNotice = result.wasClamped
    } label: {
      ZStack {
        // 区间连贯浅色带
        if isMultiDay && (isMiddle || isStart || isEnd) {
          GeometryReader { geo in
            let w = geo.size.width
            let h: CGFloat = 26
            let y = (geo.size.height - h) / 2
            if isMiddle {
              UnevenRoundedRectangle(
                topLeadingRadius: col == 0 ? 6 : 0,
                bottomLeadingRadius: col == 0 ? 6 : 0,
                bottomTrailingRadius: col == 6 ? 6 : 0,
                topTrailingRadius: col == 6 ? 6 : 0,
                style: .continuous
              )
              .fill(bandFill)
              .frame(width: w, height: h)
              .offset(y: y)
            } else if isStart && col < 6 {
              Rectangle()
                .fill(bandFill)
                .frame(width: w / 2, height: h)
                .offset(x: w / 2, y: y)
            } else if isEnd && col > 0 {
              Rectangle()
                .fill(bandFill)
                .frame(width: w / 2, height: h)
                .offset(x: 0, y: y)
            }
          }
          .allowsHitTesting(false)
        }

        // 悬停底圈
        if isHovered && !isEndpoint {
          RoundedRectangle(cornerRadius: 7, style: .continuous)
            .fill(DS.hoverFill)
            .frame(width: 28, height: 26)
        }

        // 端点实心高亮 / 今天外圈
        if isEndpoint {
          RoundedRectangle(cornerRadius: 7, style: .continuous)
            .fill(accentColor)
            .frame(width: 28, height: 26)
        } else if isToday {
          RoundedRectangle(cornerRadius: 7, style: .continuous)
            .strokeBorder(accentColor.opacity(0.85), lineWidth: 1.25)
            .frame(width: 28, height: 26)
        }

        // 日期数字 + 完成任务小圆点
        VStack(spacing: 1.5) {
          Text("\(dayNumber)")
            .font(.system(size: 11.5, weight: (isEndpoint || isToday) ? .semibold : .regular).monospacedDigit())
            .foregroundStyle(textColor)
          Circle()
            .fill(hasCompleted ? dotColor : Color.clear)
            .frame(width: 3.5, height: 3.5)
        }
      }
      .frame(maxWidth: .infinity)
      .frame(height: 32)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .disabled(isFuture)
    .onHover { inside in
      guard !isFuture else { return }
      hoveredDay = inside ? day : (hoveredDay.map { calendar.isDate(day, inSameDayAs: $0) } == true ? nil : hoveredDay)
    }
  }

  private var footerBar: some View {
    HStack(spacing: 6) {
      if wasClampedNotice, let limit = maxDays {
        Image(systemName: "info.circle.fill")
          .font(.system(size: 10))
          .foregroundStyle(DS.quotaWarning)
        Text("时间线最多 \(limit) 天，已截取最近 \(limit) 天")
          .font(.system(size: 10.5, weight: .medium))
          .foregroundStyle(DS.quotaWarning)
          .lineLimit(1)
      } else if anchorDay != nil {
        Text("再点一天组成区间")
          .font(.system(size: 10.5))
          .foregroundStyle(accentColor)
          .lineLimit(1)
      } else if let limit = maxDays {
        Text("时间线最多查看 \(limit) 天")
          .font(.system(size: 10.5))
          .foregroundStyle(.tertiary)
          .lineLimit(1)
      } else {
        Text(selectionSummaryText)
          .font(.system(size: 10.5).monospacedDigit())
          .foregroundStyle(.secondary)
          .lineLimit(1)
      }

      Spacer(minLength: 4)

      if !wasClampedNotice {
        HStack(spacing: 4) {
          Circle()
            .fill(accentColor.opacity(0.85))
            .frame(width: 4, height: 4)
          Text("有完成")
            .font(.system(size: 10))
            .foregroundStyle(.tertiary)
        }
        .fixedSize()
      }
    }
  }

  private var selectionSummaryText: String {
    if range == .all { return "当前：全部记录" }
    let title = range.title(now: todayStart, calendar: calendar)
    if let days = range.dayCount(now: todayStart, calendar: calendar), days > 1 {
      return "\(title) · 共 \(days) 天"
    }
    return "已选：\(title)"
  }
}
