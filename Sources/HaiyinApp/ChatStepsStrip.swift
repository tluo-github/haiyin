import HaiyinCore
import SwiftUI

/// T168：单会话页底栏正上方的步骤条（同终端输入框上方的步骤清单）。
/// 折叠时一行：进度小圆环 +「2/5」+ 当前步骤；展开时列出全部步骤（✓ 划线 / ■ 加粗 / □）。
struct ChatStepsStrip: View {
  var plan: AgentStepPlan
  @AppStorage("chatStepsStripExpanded") private var expanded = true

  /// 有步骤且没全部完成才显示（会话 done 也照样显示）
  static func shouldShow(_ plan: AgentStepPlan?) -> Bool {
    guard let plan else { return false }
    return plan.totalCount > 0 && !plan.isAllCompleted
  }

  /// 折叠行的当前步骤：优先进行中，其次第一条待办，再其次第一条失败
  static func headline(_ plan: AgentStepPlan) -> String? {
    if let cur = plan.inProgressStep { return cur.title }
    if let next = plan.steps.first(where: { $0.status == .pending }) { return next.title }
    return plan.steps.first(where: { $0.status == .failed })?.title
  }

  private var inProgressCount: Int {
    plan.steps.filter { $0.status == .inProgress }.count
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      header
      if expanded {
        Rectangle().fill(DS.divider).frame(height: 1)
          .padding(.top, 8)
          .padding(.bottom, 6)
        if plan.steps.count > 7 {
          ScrollView { rows }
            .frame(maxHeight: 200)
        } else {
          rows
        }
      }
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 8)
    .wallpaperGlass(.card, solid: DS.elevated, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
    .overlay(
      RoundedRectangle(cornerRadius: 13, style: .continuous)
        .strokeBorder(DS.borderStrong, lineWidth: 1)
    )
    .shadow(color: DS.shadow, radius: 8, y: 2)
  }

  private var header: some View {
    Button {
      withAnimation(.easeOut(duration: 0.16)) { expanded.toggle() }
    } label: {
      HStack(spacing: 8) {
        StepProgressRing(progress: plan.progress)
          .frame(width: 14, height: 14)
        Text("\(plan.completedCount)/\(plan.totalCount)")
          .font(.system(size: 12, weight: .semibold).monospacedDigit())
          .foregroundStyle(DS.stepBlue)
        if expanded {
          Text(expandedSummary)
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .lineLimit(1)
        } else if let title = Self.headline(plan) {
          Text(title)
            .font(.system(size: 12, weight: plan.inProgressStep != nil ? .medium : .regular))
            .foregroundStyle(plan.inProgressStep != nil ? .primary : .secondary)
            .lineLimit(1)
            .truncationMode(.tail)
        }
        Spacer(minLength: 6)
        Image(systemName: "chevron.up")
          .font(.system(size: 10, weight: .semibold))
          .foregroundStyle(.secondary)
          .rotationEffect(.degrees(expanded ? 180 : 0))
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .help(expanded ? "收起步骤清单" : "展开步骤清单")
  }

  private var expandedSummary: String {
    var s = "步完成"
    if inProgressCount > 0 { s += " · \(inProgressCount) 进行中" }
    return s
  }

  private var rows: some View {
    VStack(alignment: .leading, spacing: 3) {
      ForEach(Array(plan.steps.enumerated()), id: \.offset) { _, step in
        HStack(alignment: .firstTextBaseline, spacing: 8) {
          glyph(step.status)
            .frame(width: 14, alignment: .center)
          Text(step.title)
            .font(.system(size: 12, weight: step.status == .inProgress ? .semibold : .regular))
            .foregroundStyle(textColor(step.status))
            .strikethrough(step.status == .done || step.status == .skipped)
            .fixedSize(horizontal: false, vertical: true)
          Spacer(minLength: 0)
        }
        .padding(.vertical, 1.5)
      }
    }
  }

  @ViewBuilder
  private func glyph(_ status: AgentStepStatus) -> some View {
    switch status {
    case .done:
      Image(systemName: "checkmark")
        .font(.system(size: 10.5, weight: .bold))
        .foregroundStyle(DS.stepDone)
    case .inProgress:
      Image(systemName: "square.fill")
        .font(.system(size: 10.5, weight: .bold))
        .foregroundStyle(DS.stepBlue)
    case .pending:
      Image(systemName: "square")
        .font(.system(size: 10.5, weight: .regular))
        .foregroundStyle(.tertiary)
    case .skipped:
      Text("–")
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(.tertiary)
    case .failed:
      Text("✕")
        .font(.system(size: 10.5, weight: .bold))
        .foregroundStyle(DS.stateError)
    }
  }

  private func textColor(_ status: AgentStepStatus) -> Color {
    switch status {
    case .inProgress: .primary
    case .done: .secondary
    case .pending: .primary.opacity(0.8)
    case .skipped: .secondary.opacity(0.65)
    case .failed: DS.stateError
    }
  }
}

/// 折叠行左侧的进度小圆环
private struct StepProgressRing: View {
  var progress: Double

  var body: some View {
    ZStack {
      Circle().stroke(DS.stepTrack, lineWidth: 2.2)
      Circle()
        .trim(from: 0, to: CGFloat(min(1, max(0, progress))))
        .stroke(DS.stepBlue, style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
        .rotationEffect(.degrees(-90))
    }
  }
}
