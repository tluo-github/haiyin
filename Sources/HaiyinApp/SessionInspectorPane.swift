import AppKit
import HaiyinCore
import SwiftUI

/// 「会话」页右侧可收起信息栏：
/// 集中承载会话概览（角色 / 工具 / 账号 / 副本分支 / 上下文 / 额度）、交付说明、文件列表（可定位）与截图缩略图，让顶栏保持极简清爽。
struct SessionInspectorPane: View {
  @Environment(Collab.self) private var collab
  var row: AgentRow
  var stats: SessionStats?
  var steps: AgentStepPlan? = nil
  var docs: [SessionDoc]
  var images: [String]
  var walkthrough: String?
  var walkthroughPath: String?
  var activePreviewPath: String?
  var onSelectPreview: (PreviewTarget) -> Void

  private enum AttachmentTab {
    case screenshots, files, projectDocs
  }

  @State private var configStore = ConfigStore.shared
  @State private var chosenTab: AttachmentTab?
  @State private var taskSpecsExpanded = false
  @State private var projectRoot: String = ""
  @State private var projectListing = ProjectDocs.Listing()
  @AppStorage("sessionPreviewAttachmentTab") private var previewAttachmentTab = ""

  private var multiCollab: Bool { configStore.config.multiAgentCollab }
  private var profile: Clix.Profile? { collab.accountProfile(for: row) }
  private var quota: QuotaInfo? { LiveQuota.shared.info(for: row, profile: profile) }
  private var collabRole: CollabRole { MemberVisual.collabRole(for: row, multiCollab: multiCollab) }
  // 附件会在后台加载，手动选择前按当前的截图数量决定默认项。
  private var selectedTab: AttachmentTab {
    if ProcessInfo.processInfo.environment["HAIYIN_PREVIEW_CMD_FILE"] != nil,
       !previewAttachmentTab.isEmpty {
      if previewAttachmentTab == "files" { return .files }
      if previewAttachmentTab == "screenshots" { return .screenshots }
      if previewAttachmentTab == "project-docs" { return .projectDocs }
    }
    return chosenTab ?? (images.isEmpty ? .files : .screenshots)
  }

  var body: some View {
    DiscussionTabs { tab in
      if tab == .files {
        attachmentSection.padding(12)
      } else {
        ScrollView {
          VStack(alignment: .leading, spacing: 16) {
            overviewSection
            if let steps, steps.totalCount > 0 {
              stepsSection(plan: steps)
            }
            if let walkthrough, !walkthrough.isEmpty, let wPath = walkthroughPath {
              walkthroughSection(text: walkthrough, path: wPath)
            }
          }
          .padding(12)
        }
      }
    }
    .onChange(of: row.session?.file ?? row.id) { chosenTab = nil }
    .task(id: row.path) {
      let path = row.path
      guard !path.isEmpty else {
        projectRoot = ""
        projectListing = ProjectDocs.Listing()
        return
      }
      let result = await Task.detached(priority: .utility) { () -> (String, ProjectDocs.Listing) in
        let root = ProjectDocs.resolveRepoRoot(for: path)
        return (root, ProjectDocs.scan(repoRoot: root))
      }.value
      guard !Task.isCancelled else { return }
      if projectRoot != result.0 {
        taskSpecsExpanded = false
      }
      projectRoot = result.0
      projectListing = result.1
    }
  }

  // MARK: - 1. 会话概览

  private var overviewSection: some View {
    VStack(alignment: .leading, spacing: 8) {
      InspectorSectionHeader(title: "会话概览")

      VStack(alignment: .leading, spacing: 8) {
        // 角色（协作模式支持直接切换）
        if multiCollab {
          let roleOptions = PresetStore.shared.selectableRoles(forProject: row.project.isEmpty ? nil : row.project)
          InspectorInfoRow(label: "角色") {
            Menu {
              ForEach(roleOptions) { item in
                let targetRole = CollabRole(item.id)
                Button {
                  collab.setRole(row, to: targetRole)
                } label: {
                  if collabRole == targetRole {
                    Label(item.name, systemImage: "checkmark")
                  } else {
                    Text(item.project.map { "\(item.name)（\($0)）" } ?? item.name)
                  }
                }
              }
              Divider()
              Button {
                collab.setRole(row, to: .none)
              } label: {
                if collabRole == .none {
                  Label("普通（无角色）", systemImage: "checkmark")
                } else {
                  Text("普通（无角色）")
                }
              }
            } label: {
              HStack(spacing: 3) {
                Text(MemberVisual.roleLabel(collabRole) ?? "普通")
                Image(systemName: "chevron.down")
                  .font(.system(size: 7.5, weight: .bold))
              }
              .font(.system(size: 10.5, weight: .semibold))
              .foregroundStyle(MemberVisual.roleTint(collabRole))
              .padding(.horizontal, 7)
              .padding(.vertical, 2)
              .background(Capsule().fill(MemberVisual.roleTint(collabRole).opacity(0.13)))
              .contentShape(Capsule())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("点击切换协作身份")
          }
        }

        // 工具
        InspectorInfoRow(label: "工具") {
          HStack(spacing: 5) {
            if let sym = MemberVisual.toolSymbol(row.tool) {
              Image(systemName: sym)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.secondary)
            }
            Text(MemberVisual.toolName(row.tool) ?? row.tool)
              .font(.system(size: 11.5, weight: .medium))
              .foregroundStyle(.primary)
          }
        }

        // 账号（登录邮箱；OpenCode 走本地/API 模型，不展示云端登录态）
        if row.tool != "shell" && row.tool != "opencode" {
          let profiles = collab.clixProfiles[row.tool] ?? []
          let displayName = profile?.displayName(in: profiles) ?? "未登录"
          InspectorInfoRow(label: "账号") {
            Text(displayName)
              .font(.system(size: 11))
              .foregroundStyle(.primary)
              .lineLimit(1)
              .truncationMode(.middle)
              .help(profile.map { "\(displayName)\n内部档案：\($0.name)" } ?? displayName)
          }
        }

        // 副本分支或工作目录
        if let wt = row.worktree {
          InspectorInfoRow(label: "副本") {
            Button {
              Terminal.open(wt.worktreeRoot)
            } label: {
              HStack(spacing: 3.5) {
                Image(systemName: "arrow.triangle.branch")
                  .font(.system(size: 9.5, weight: .semibold))
                Text(wt.branch ?? wt.task ?? "worktree")
                  .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                  .lineLimit(1)
                  .truncationMode(.middle)
              }
              .foregroundStyle(Color.accentColor)
            }
            .buttonStyle(.plain)
            .help("在访达打开副本目录：\(Paths.pretty(wt.worktreeRoot))")
          }
        }

        if !row.path.isEmpty {
          InspectorInfoRow(label: "目录") {
            Button {
              Terminal.open(row.path)
            } label: {
              Text(Paths.pretty(row.path))
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.head)
            }
            .buttonStyle(.plain)
            .help("在访达打开：\(Paths.pretty(row.path))")
          }
        }

        // 分屏与端口
        if row.pane != nil || (multiCollab && row.conf?.port != nil) {
          InspectorInfoRow(label: "分屏") {
            HStack(spacing: 5) {
              if let p = row.pane {
                Text(p.pane > 1 || p.window > 1 ? p.coordinate : "标签 \(p.tab)")
                  .font(.system(size: 11).monospacedDigit())
                  .foregroundStyle(.primary)
              }
              if multiCollab, let port = row.conf?.port {
                Text(":\(port)")
                  .font(.system(size: 10.5, design: .monospaced))
                  .foregroundStyle(.secondary)
              }
            }
          }
        }

        // 时长与上下文
        if let st = stats {
          if let dur = st.duration(working: row.state == .working) {
            InspectorInfoRow(label: "时长") {
              Text(SessionStats.formatDuration(dur))
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.primary)
            }
          }
          if st.hasTokens {
            InspectorInfoRow(label: "上下文") {
              HStack(spacing: 5) {
                if st.contextTokens > 0 {
                  Text(SessionStats.formatTokens(st.contextTokens))
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(.primary)
                }
                if st.totalTokens > 0 {
                  Text("共 \(SessionStats.formatTokens(st.totalTokens))")
                    .font(.system(size: 10.5).monospacedDigit())
                    .foregroundStyle(.secondary)
                }
              }
              .help(tokenTooltip(st))
            }
          }
          if let model = st.model, !model.isEmpty {
            InspectorInfoRow(label: "模型") {
              Text(model)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            }
          }
        }

        // 额度卡片内嵌展示（有数据时显示）
        if let quota {
          Rectangle().fill(DS.divider).frame(height: 1).padding(.vertical, 2)
          quotaBlock(quota)
        }

        // Token 分项明细（有任意大于 0 的分项时显示）
        if let st = stats, st.hasTokenBreakdown {
          Rectangle().fill(DS.divider).frame(height: 1).padding(.vertical, 2)
          tokenBlock(st)
        }
      }
      .padding(11)
      .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(DS.surface))
      .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(DS.border, lineWidth: 1))
    }
  }

  private func quotaBlock(_ info: QuotaInfo) -> some View {
    let picked = LiveQuota.primaryWindows(from: info.windows, tool: info.tool)
    let now = LiveQuota.shared.checkedAt
    return VStack(alignment: .leading, spacing: 8) {
      HStack {
        Text("额度")
          .font(.system(size: 11, weight: .medium))
          .foregroundStyle(.secondary)
        Spacer()
        if let label = info.label {
          QuotaTag(info: info, compact: true)
            .help(info.tooltip)
            .accessibilityLabel(label)
        }
      }

      VStack(alignment: .leading, spacing: 10) {
        ForEach(Array(picked.enumerated()), id: \.offset) { _, w in
          QuotaBar(window: w, now: now, barHeight: 5)
        }
      }
    }
    .help(info.tooltip)
  }

  private struct TokenBreakdownRow: Identifiable {
    var id: String { label }
    var label: String
    var value: Int
    var help: String?
  }

  private func tokenRows(for st: SessionStats) -> [TokenBreakdownRow] {
    guard let u = st.tokenUsage else { return [] }
    var rows: [TokenBreakdownRow] = []
    if u.inputTokens > 0 {
      rows.append(TokenBreakdownRow(label: "输入", value: u.inputTokens, help: nil))
    }
    if u.outputTokens > 0 {
      rows.append(TokenBreakdownRow(label: "输出", value: u.outputTokens, help: nil))
    }
    if u.cacheReadTokens > 0 {
      rows.append(TokenBreakdownRow(label: "缓存读", value: u.cacheReadTokens, help: nil))
    }
    if u.cacheWriteTokens > 0 {
      rows.append(TokenBreakdownRow(label: "缓存写", value: u.cacheWriteTokens, help: cacheWriteTooltip(u)))
    }
    if u.reasoningTokens > 0 {
      rows.append(TokenBreakdownRow(label: "推理", value: u.reasoningTokens, help: nil))
    }
    return rows
  }

  private func cacheWriteTooltip(_ u: SessionTokenUsage) -> String? {
    guard u.cacheWrite5mTokens > 0 || u.cacheWrite1hTokens > 0 else { return nil }
    return "5 分钟：\(SessionStats.formatTokens(u.cacheWrite5mTokens))\n1 小时：\(SessionStats.formatTokens(u.cacheWrite1hTokens))"
  }

  private func formatPercent(_ value: Int, total: Int) -> String? {
    guard total > 0, value > 0 else { return nil }
    let pct = Double(value) * 100.0 / Double(total)
    if pct < 0.5 { return "<1%" }
    return "\(Int(pct.rounded()))%"
  }

  private func tokenBlock(_ st: SessionStats) -> some View {
    let rows = tokenRows(for: st)
    let total = st.totalTokens
    return VStack(alignment: .leading, spacing: 6) {
      HStack(alignment: .firstTextBaseline) {
        Text("Token")
          .font(.system(size: 11, weight: .medium))
          .foregroundStyle(.secondary)
        Spacer(minLength: 4)
        Text(SessionStats.formatTokens(total))
          .font(.system(size: 11, weight: .semibold).monospacedDigit())
          .foregroundStyle(.primary)
      }

      VStack(alignment: .leading, spacing: 5) {
        ForEach(rows) { item in
          let rowView = HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(item.label)
              .font(.system(size: 11))
              .foregroundStyle(.secondary)
            Spacer(minLength: 4)
            HStack(spacing: 3) {
              Text(SessionStats.formatTokens(item.value))
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .foregroundStyle(.primary)
              if let pct = formatPercent(item.value, total: total) {
                Text("· \(pct)")
                  .font(.system(size: 10.5).monospacedDigit())
                  .foregroundStyle(.secondary)
              }
            }
          }
          .contentShape(Rectangle())

          if let tip = item.help {
            rowView.help(tip)
          } else {
            rowView
          }
        }
      }
    }
  }

  private func tokenTooltip(_ st: SessionStats) -> String {
    var lines: [String] = []
    if let m = st.model { lines.append("模型：\(m)") }
    if st.contextTokens > 0 { lines.append("当前上下文：\(SessionStats.formatTokens(st.contextTokens)) tokens") }
    if let u = st.tokenUsage {
      if u.inputTokens > 0 { lines.append("输入：\(SessionStats.formatTokens(u.inputTokens)) tokens") }
      if u.outputTokens > 0 { lines.append("输出：\(SessionStats.formatTokens(u.outputTokens)) tokens") }
      if u.cacheReadTokens > 0 { lines.append("缓存读：\(SessionStats.formatTokens(u.cacheReadTokens)) tokens") }
      if u.cacheWriteTokens > 0 {
        var line = "缓存写：\(SessionStats.formatTokens(u.cacheWriteTokens)) tokens"
        var parts: [String] = []
        if u.cacheWrite5mTokens > 0 { parts.append("5 分钟 \(SessionStats.formatTokens(u.cacheWrite5mTokens))") }
        if u.cacheWrite1hTokens > 0 { parts.append("1 小时 \(SessionStats.formatTokens(u.cacheWrite1hTokens))") }
        if !parts.isEmpty { line += "（\(parts.joined(separator: " / "))）" }
        lines.append(line)
      }
      if u.reasoningTokens > 0 { lines.append("推理：\(SessionStats.formatTokens(u.reasoningTokens)) tokens") }
    } else {
      if st.totalInputTokens > 0 { lines.append("累计输入：\(SessionStats.formatTokens(st.totalInputTokens)) tokens") }
      if st.totalCacheRead > 0 { lines.append("缓存命中：\(SessionStats.formatTokens(st.totalCacheRead)) tokens") }
      if st.totalOutputTokens > 0 { lines.append("累计输出：\(SessionStats.formatTokens(st.totalOutputTokens)) tokens") }
    }
    if st.totalTokens > 0 { lines.append("累计总计：\(SessionStats.formatTokens(st.totalTokens)) tokens") }
    return lines.joined(separator: "\n")
  }

  // MARK: - 2. 步骤进度（T72：列出全部步骤 ✓ / ● / ○）

  private func stepsSection(plan: AgentStepPlan) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(alignment: .center, spacing: 6) {
        InspectorSectionHeader(title: "步骤进度")
        Spacer(minLength: 4)
        Text("\(plan.completedCount)/\(plan.totalCount)")
          .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
          .foregroundStyle(DS.stepBlue)
          .padding(.horizontal, 6)
          .padding(.vertical, 1.5)
          .background(Capsule().fill(DS.stepBlue.opacity(0.12)))
      }

      VStack(alignment: .leading, spacing: 8) {
        StepProgressBar(progress: plan.progress, height: 3.5)

        if plan.steps.count > 7 {
          ScrollView {
            stepRows(plan.steps)
          }
          .frame(maxHeight: 205)
        } else {
          stepRows(plan.steps)
        }
      }
      .padding(10)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(DS.surface))
      .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(DS.border, lineWidth: 1))
    }
  }

  private func stepRows(_ steps: [AgentStep]) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      ForEach(Array(steps.enumerated()), id: \.offset) { _, step in
        HStack(alignment: .firstTextBaseline, spacing: 7) {
          stepGlyph(step.status)
            .frame(width: 13, alignment: .center)

          Text(step.title)
            .font(.system(size: 11.5, weight: step.status == .inProgress ? .semibold : .regular))
            .foregroundStyle(stepTextColor(step.status))
            .strikethrough(step.status == .skipped)
            .fixedSize(horizontal: false, vertical: true)

          Spacer(minLength: 0)
        }
        .padding(.horizontal, 5)
        .padding(.vertical, step.status == .inProgress ? 3.5 : 2)
        .background(
          RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(step.status == .inProgress ? DS.stepBlue.opacity(0.09) : Color.clear)
        )
      }
    }
  }

  @ViewBuilder
  private func stepGlyph(_ status: AgentStepStatus) -> some View {
    switch status {
    case .done:
      Text("✓")
        .font(.system(size: 11, weight: .bold))
        .foregroundStyle(DS.stepDone)
    case .inProgress:
      Text("●")
        .font(.system(size: 9, weight: .bold))
        .foregroundStyle(DS.stepBlue)
    case .pending:
      Text("○")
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

  private func stepTextColor(_ status: AgentStepStatus) -> Color {
    switch status {
    case .inProgress: .primary
    case .done: .secondary
    case .pending, .skipped: .secondary.opacity(0.65)
    case .failed: DS.stateError
    }
  }

  // MARK: - 3. 交付说明

  private func walkthroughSection(text: String, path: String) -> some View {
    let summary = ChatMarkdown.plainPreview(text)
    let selected = activePreviewPath == path
    return VStack(alignment: .leading, spacing: 7) {
      InspectorSectionHeader(title: "交付说明")

      Button {
        onSelectPreview(.markdown(path))
      } label: {
        VStack(alignment: .leading, spacing: 6) {
          HStack(spacing: 6) {
            Image(systemName: "checkmark.seal.fill")
              .font(.system(size: 12))
              .foregroundStyle(.green)
            Text("walkthrough.md")
              .font(.system(size: 12, weight: .semibold))
              .foregroundStyle(.primary)
              .lineLimit(1)
            Spacer(minLength: 4)
            Image(systemName: "arrow.up.right")
              .font(.system(size: 10, weight: .semibold))
              .foregroundStyle(.tertiary)
          }
          if !summary.isEmpty {
            Text(summary)
              .font(.system(size: 11))
              .foregroundStyle(.secondary)
              .lineLimit(3)
              .multilineTextAlignment(.leading)
          }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(selected ? DS.selectedFill : DS.surface))
        .overlay(
          RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(selected ? Color.accentColor.opacity(0.55) : DS.border, lineWidth: 1)
        )
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .help("点击预览完整交付说明")
      .contextMenu {
        Button(MarkRead.installed ? "在指月中打开" : "用默认应用打开") { MarkRead.open(path) }
        Button("在访达中显示") { Terminal.reveal(path) }
      }
    }
  }

  // MARK: - 3. 截图与文件

  private var attachmentSection: some View {
    VStack(alignment: .leading, spacing: 8) {
      Picker("会话附件", selection: Binding(get: { selectedTab }, set: { chosenTab = $0 })) {
        Text("截图 \(images.count)").tag(AttachmentTab.screenshots)
        Text("文件 \(docs.count)").tag(AttachmentTab.files)
        Text("项目文档 \(projectListing.totalCount)").tag(AttachmentTab.projectDocs)
      }
      .pickerStyle(.segmented)
      .labelsHidden()

      ScrollView {
        Group {
          switch selectedTab {
          case .screenshots: imagesContent
          case .files: docsContent
          case .projectDocs: projectDocsContent
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      .id(selectedTab)
      .frame(maxHeight: .infinity)
    }
  }

  @ViewBuilder
  private var docsContent: some View {
    if docs.isEmpty {
      Text("暂无关联 Markdown 文件")
        .font(.system(size: 11))
        .foregroundStyle(.tertiary)
        .padding(.horizontal, 4)
    } else {
      LazyVStack(spacing: 4) {
        ForEach(docs) { doc in
          InspectorDocRow(
            doc: doc,
            baseDir: row.path,
            selected: activePreviewPath == doc.path,
            onPreview: { onSelectPreview(.markdown(doc.path)) },
            onReveal: { Terminal.reveal(doc.path) }
          )
        }
      }
    }
  }

  @ViewBuilder
  private var projectDocsContent: some View {
    if projectListing.isEmpty {
      Text("这个工作区没有 Markdown 文档")
        .font(.system(size: 11))
        .foregroundStyle(.tertiary)
        .padding(.horizontal, 4)
    } else {
      ProjectDocsGroupsView(
        listing: projectListing,
        repoRoot: projectRoot.isEmpty ? row.path : projectRoot,
        activePath: activePreviewPath,
        taskSpecsExpanded: $taskSpecsExpanded,
        onSelect: { onSelectPreview(.markdown($0)) },
        onReveal: { Terminal.reveal($0) }
      )
    }
  }

  @ViewBuilder
  private var imagesContent: some View {
    if images.isEmpty {
      Text("暂无截图")
        .font(.system(size: 11))
        .foregroundStyle(.tertiary)
        .padding(.horizontal, 4)
    } else {
      LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
        ForEach(images, id: \.self) { path in
          Thumb(path: path, height: 74) {
            onSelectPreview(.image(path))
          }
          .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
              .strokeBorder(activePreviewPath == path ? Color.accentColor : Color.clear, lineWidth: 1.5)
          )
          .contextMenu {
            Button("查看大图预览") { onSelectPreview(.image(path)) }
            Button("在访达中显示") { Terminal.reveal(path) }
            Button("拷贝路径") {
              NSPasteboard.general.clearContents()
              NSPasteboard.general.setString(path, forType: .string)
            }
          }
        }
      }
    }
  }
}

private struct InspectorDocRow: View {
  var doc: SessionDoc
  var baseDir: String
  var selected: Bool
  var onPreview: () -> Void
  var onReveal: () -> Void
  @State private var hover = false

  var body: some View {
    HStack(alignment: .center, spacing: 7) {
      Button(action: onPreview) {
        HStack(alignment: .center, spacing: 7) {
          Image(systemName: "doc.richtext")
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(selected ? Color.accentColor : (doc.source == .artifact ? .purple : .secondary))
            .frame(width: 15)

          VStack(alignment: .leading, spacing: 1.5) {
            Text(doc.filename)
              .font(.system(size: 11.5, weight: selected ? .semibold : .medium))
              .foregroundStyle(.primary)
              .lineLimit(1)
              .truncationMode(.middle)
            HStack(spacing: 4) {
              Text(doc.displayPath(relativeTo: baseDir))
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .truncationMode(.head)
              if let m = doc.modified {
                Text("· " + relativeTime(m))
                  .font(.system(size: 9.5))
                  .foregroundStyle(.tertiary)
                  .lineLimit(1)
              }
            }
          }
          Spacer(minLength: 2)
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)

      if hover || selected {
        Button(action: onReveal) {
          Image(systemName: "folder")
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(.secondary)
            .frame(width: 20, height: 20)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("在访达定位：\(Paths.pretty(doc.path))")
      }
    }
    .padding(.horizontal, 8)
    .padding(.vertical, 6)
    .background(
      RoundedRectangle(cornerRadius: 8, style: .continuous)
        .fill(selected ? DS.selectedFill : (hover ? DS.hoverFill : DS.surface))
    )
    .overlay(
      RoundedRectangle(cornerRadius: 8, style: .continuous)
        .strokeBorder(selected ? Color.accentColor.opacity(0.45) : DS.border, lineWidth: 0.75)
    )
    .onHover { hover = $0 }
    .help("\(doc.source.label) · 点击预览：\(Paths.pretty(doc.path))")
    .contextMenu {
      Button("预览文档") { onPreview() }
      Button(MarkRead.installed ? "在指月中打开" : "用默认应用打开") { MarkRead.open(doc.path) }
      Button("在访达中定位") { onReveal() }
      Button("拷贝路径") {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(doc.path, forType: .string)
      }
    }
  }
}

/// 细蓝色步骤进度条（会话列表行与右侧信息栏共用，浅色/暗夜语义色随主题切换）
struct StepProgressBar: View {
  var progress: Double
  var height: CGFloat = 2.5

  private var clamped: CGFloat {
    CGFloat(min(1, max(0, progress)))
  }

  var body: some View {
    GeometryReader { geo in
      ZStack(alignment: .leading) {
        Capsule()
          .fill(DS.stepTrack)
        if clamped > 0 {
          Capsule()
            .fill(DS.stepBlue)
            .frame(width: max(height, geo.size.width * clamped))
        }
      }
    }
    .frame(height: height)
  }
}
