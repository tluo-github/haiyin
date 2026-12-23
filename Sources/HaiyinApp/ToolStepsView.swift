import AppKit
import HaiyinCore
import SwiftUI

/// 工具调用区配色（浅色 / 暗夜各一套自适应色，风格对齐 Theme.swift 的 DS）
enum ToolStepPalette {
  private static func adaptive(light: NSColor, dark: NSColor) -> Color {
    Color(nsColor: NSColor(name: nil) { appearance in
      appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
    })
  }

  private static func rgba(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: r / 255, green: g / 255, blue: b / 255, alpha: a)
  }

  // 8 个动作类别语义色
  static let read = adaptive(light: rgba(70, 108, 148), dark: rgba(132, 178, 224))
  static let edit = adaptive(light: rgba(24, 138, 80), dark: rgba(74, 210, 138))
  static let create = adaptive(light: rgba(18, 148, 102), dark: rgba(82, 220, 160))
  static let run = adaptive(light: rgba(196, 98, 14), dark: rgba(246, 166, 74))
  static let search = adaptive(light: rgba(120, 74, 198), dark: rgba(182, 146, 248))
  static let steps = adaptive(light: rgba(104, 112, 124), dark: rgba(158, 166, 178))
  static let web = adaptive(light: rgba(14, 132, 148), dark: rgba(72, 204, 222))
  static let other = adaptive(light: rgba(116, 122, 132), dark: rgba(154, 160, 170))

  // 成功 / 失败与 diff 配色
  static let success = adaptive(light: rgba(24, 138, 80), dark: rgba(74, 210, 138))
  static let failure = DS.stateError
  static let diffAddBg = adaptive(light: rgba(24, 156, 86, 0.10), dark: rgba(74, 210, 138, 0.14))
  static let diffDelBg = adaptive(light: rgba(220, 38, 38, 0.09), dark: rgba(248, 113, 113, 0.14))
  static let diffAddText = adaptive(light: rgba(18, 114, 62), dark: rgba(128, 232, 172))
  static let diffDelText = adaptive(light: rgba(186, 30, 30), dark: rgba(252, 154, 154))

  // 展开区柔底与极淡描边（用背景层次区分，不用粗框）
  static let panelBg = adaptive(light: rgba(255, 255, 255, 0.88), dark: rgba(29, 29, 34, 0.96))
  static let panelBorder = adaptive(light: rgba(0, 0, 0, 0.055), dark: rgba(255, 255, 255, 0.065))

  static func color(for kind: ToolKind) -> Color {
    switch kind {
    case .read: read
    case .edit: edit
    case .create: create
    case .run: run
    case .search: search
    case .steps: steps
    case .web: web
    case .other: other
    }
  }
}

/// 预览截图模式（仅在设置 HAIYIN_PREVIEW_TOOLS 环境变量时生效，正常运行时关闭）
private struct ToolPreviewMode {
  let expandLatest: Bool
  let expandAll: Bool
  let expandDiff: Bool

  static let current: ToolPreviewMode = {
    let raw = ProcessInfo.processInfo.environment["HAIYIN_PREVIEW_TOOLS"] ?? ""
    let tokens = Set(raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() })
    return ToolPreviewMode(
      expandLatest: tokens.contains("expanded") || tokens.contains("all"),
      expandAll: tokens.contains("all"),
      expandDiff: tokens.contains("diff")
    )
  }()
}

/// 会话页工具调用区：分类计数摘要胶囊 + 可展开的三段式操作列表（含同类合并、命令成败、diff 展开）
struct ToolStepsView: View {
  var item: TimelineItem
  var baseDirs: [String]
  var onPreview: ((PreviewTarget) -> Void)?
  var isLive: Bool

  @State private var userExpanded: Bool? = nil
  @State private var expandedGroups: Set<Int> = []
  @State private var expandedDiffs: Set<Int> = []
  @State private var previewDiffSeeded = false

  private var previewAutoExpand: Bool {
    let m = ToolPreviewMode.current
    return m.expandAll || (m.expandLatest && item.isLatestTools)
  }

  private var isExpanded: Bool {
    if let userExpanded { return userExpanded }
    return isLive || previewAutoExpand
  }

  var displayRows: [ToolDisplayRow] {
    ToolStep.groupConsecutive(item.tools)
  }

  private var summary: (counts: [(kind: ToolKind, count: Int)], failed: Int) {
    ToolStep.summaryCounts(item.tools)
  }

  private var hasPending: Bool {
    isLive && item.tools.contains(where: { $0.status == .pending })
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      summaryCapsule

      if isExpanded && !item.tools.isEmpty {
        expandedPanel
      }
    }
    .onAppear {
      seedPreviewDiffIfNeeded()
    }
    .onChange(of: item.tools.count) { _, _ in
      seedPreviewDiffIfNeeded()
    }
  }

  private func seedPreviewDiffIfNeeded() {
    guard ToolPreviewMode.current.expandDiff, !previewDiffSeeded, isExpanded else { return }
    if let firstDiff = item.tools.first(where: { !$0.diffLines.isEmpty }) {
      expandedDiffs.insert(firstDiff.id)
      previewDiffSeeded = true
    }
  }

  // MARK: - 摘要胶囊

  private var summaryCapsule: some View {
    Button {
      withAnimation(.easeInOut(duration: 0.16)) {
        userExpanded = !isExpanded
      }
    } label: {
      HStack(spacing: 6) {
        if hasPending {
          ProgressView()
            .controlSize(.mini)
            .scaleEffect(0.75)
            .frame(width: 12, height: 12)
        } else if summary.failed > 0 {
          Image(systemName: "exclamationmark.triangle.fill")
            .font(.system(size: 10.5))
            .foregroundStyle(ToolStepPalette.failure)
        } else {
          Image(systemName: "wrench.and.screwdriver")
            .font(.system(size: 10.5))
            .foregroundStyle(.secondary)
        }

        HStack(spacing: 5) {
          ForEach(Array(summary.counts.enumerated()), id: \.offset) { idx, entry in
            if idx > 0 {
              Text("·")
                .foregroundStyle(.quaternary)
            }
            Text("\(entry.kind.shortLabel) \(entry.count)")
              .monospacedDigit()
              .foregroundStyle(.secondary)
          }

          if summary.failed > 0 {
            if !summary.counts.isEmpty {
              Text("·")
                .foregroundStyle(.quaternary)
            }
            Text("失败 \(summary.failed)")
              .fontWeight(.medium)
              .monospacedDigit()
              .foregroundStyle(ToolStepPalette.failure)
          }
        }

        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
          .font(.system(size: 9.5, weight: .semibold))
          .foregroundStyle(.tertiary)
      }
      .font(.system(size: 11.5, weight: .medium))
      .padding(.horizontal, 11)
      .padding(.vertical, 5)
      .background(Capsule().fill(DS.surface))
      .overlay(Capsule().strokeBorder(ToolStepPalette.panelBorder, lineWidth: 0.75))
      .contentShape(Capsule())
    }
    .buttonStyle(.plain)
  }

  // MARK: - 展开区

  private var expandedPanel: some View {
    VStack(alignment: .leading, spacing: 2) {
      ForEach(displayRows) { row in
        switch row {
        case .single(let step):
          singleStepRow(step)
        case .group(let id, let kind, let steps):
          groupedRow(id: id, kind: kind, steps: steps)
        }
      }
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 9)
    .background(
      RoundedRectangle(cornerRadius: 10, style: .continuous)
        .fill(ToolStepPalette.panelBg)
    )
    .overlay(
      RoundedRectangle(cornerRadius: 10, style: .continuous)
        .strokeBorder(ToolStepPalette.panelBorder, lineWidth: 0.75)
    )
  }

  // MARK: - 连续同类合并行（读取 / 搜索）

  @ViewBuilder
  private func groupedRow(id: Int, kind: ToolKind, steps: [ToolStep]) -> some View {
    let isOpen = expandedGroups.contains(id)
    let failedCount = steps.filter { $0.status.isFailed }.count
    let iconColor = failedCount > 0 ? ToolStepPalette.failure : ToolStepPalette.color(for: kind)

    VStack(alignment: .leading, spacing: 3) {
      Button {
        withAnimation(.easeInOut(duration: 0.14)) {
          if isOpen { expandedGroups.remove(id) } else { expandedGroups.insert(id) }
        }
      } label: {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
          Image(systemName: kind.symbol)
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(iconColor)
            .frame(width: 15, alignment: .center)

          Text(groupHeading(kind: kind, count: steps.count))
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.primary)
            .fixedSize()

          let preview = groupPreviewNames(kind: kind, steps: steps)
          if !preview.isEmpty {
            Text("· \(preview)")
              .font(.system(size: 11.5))
              .foregroundStyle(.secondary)
              .lineLimit(1)
              .truncationMode(.tail)
          }

          Spacer(minLength: 8)

          if failedCount > 0 {
            Text("失败 \(failedCount)")
              .font(.system(size: 11, weight: .medium))
              .monospacedDigit()
              .foregroundStyle(ToolStepPalette.failure)
          }

          Image(systemName: isOpen ? "chevron.down" : "chevron.right")
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)

      if isOpen {
        VStack(alignment: .leading, spacing: 2) {
          ForEach(steps) { step in
            singleStepRow(step, compactLabel: true)
          }
        }
        .padding(.leading, 14)
        .overlay(alignment: .leading) {
          Rectangle()
            .fill(DS.divider)
            .frame(width: 1)
            .padding(.leading, 6)
            .padding(.vertical, 3)
        }
      }
    }
  }

  private func groupHeading(kind: ToolKind, count: Int) -> String {
    switch kind {
    case .read: "读取 \(count) 个文件"
    case .search: "搜索 \(count) 次"
    default: "\(kind.label) \(count) 次"
    }
  }

  private func groupPreviewNames(kind: ToolKind, steps: [ToolStep]) -> String {
    var names: [String] = []
    for step in steps {
      let raw = step.target ?? step.detail ?? ""
      guard !raw.isEmpty else { continue }
      let label: String
      if kind == .read {
        let rel = ToolStep.relativePath(raw, bases: baseDirs)
        label = (rel as NSString).lastPathComponent
      } else {
        label = raw.count > 26 ? String(raw.prefix(26)) + "…" : raw
      }
      if !label.isEmpty { names.append(label) }
    }
    guard !names.isEmpty else { return "" }
    let head = names.prefix(3).joined(separator: "、")
    return names.count > 3 ? head + "…" : head
  }

  // MARK: - 单条三段式操作行

  @ViewBuilder
  private func singleStepRow(_ step: ToolStep, compactLabel: Bool = false) -> some View {
    let isFailed = step.status.isFailed
    let iconColor = isFailed ? ToolStepPalette.failure : ToolStepPalette.color(for: step.kind)
    let hasDiff = !step.diffLines.isEmpty
    let fullText = fullExpandableText(for: step)
    let hasDetail = !hasDiff && fullText != nil
    let expandable = hasDiff || hasDetail
    let isOpen = expandedDiffs.contains(step.id)

    VStack(alignment: .leading, spacing: 4) {
      HStack(alignment: .firstTextBaseline, spacing: 8) {
        // 1. 图标
        Image(systemName: step.kind.symbol)
          .font(.system(size: 11.5, weight: .medium))
          .foregroundStyle(iconColor)
          .frame(width: 15, alignment: .center)

        // 2. 类别名（小号次要色）
        if !compactLabel {
          Text(step.kind.label)
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(isFailed ? ToolStepPalette.failure.opacity(0.85) : .secondary)
            .frame(minWidth: 28, alignment: .leading)
            .fixedSize()
        }

        // 3. 对象
        stepObjectView(step)

        Spacer(minLength: 8)

        // 行尾：diff 统计 / 运行状态 / 失败标记 / 展开箭头
        stepTrailingView(step, expandable: expandable, isOpen: isOpen)
      }
      .padding(.vertical, 3.5)
      .contentShape(Rectangle())
      .onTapGesture {
        guard expandable else { return }
        withAnimation(.easeInOut(duration: 0.14)) {
          if isOpen { expandedDiffs.remove(step.id) } else { expandedDiffs.insert(step.id) }
        }
      }

      if hasDiff && isOpen {
        diffPreviewBlock(lines: step.diffLines, overflow: step.diffOverflow)
          .padding(.leading, 23)
          .padding(.bottom, 4)
      } else if let text = fullText, hasDetail && isOpen {
        detailPreviewBlock(text: text, monospaced: step.kind == .run)
          .padding(.leading, 23)
          .padding(.bottom, 4)
      }
    }
  }

  /// 长命令或长参数单行放不下时，返回完整文本供点击展开查看；主行已展示说明时，命令/参数原文一律可展开
  private func fullExpandableText(for step: ToolStep) -> String? {
    let candidates = [step.target, step.detail]
      .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
    let longest = candidates.max(by: { $0.count < $1.count })
    if let note = step.note, !note.isEmpty {
      guard let raw = longest, raw != note else { return nil }
      return raw
    }
    guard step.kind != .read && step.kind != .edit && step.kind != .create else { return nil }
    guard let longest else { return nil }
    let threshold = step.kind == .run ? 36 : 48
    guard longest.count > threshold || longest.contains("\n") else { return nil }
    return longest
  }

  @ViewBuilder
  private func stepObjectView(_ step: ToolStep) -> some View {
    if let note = step.note, !note.isEmpty {
      let tooltip = step.target ?? step.detail ?? note
      Text(note)
        .font(.system(size: 12))
        .foregroundStyle(.primary)
        .lineLimit(1)
        .truncationMode(.tail)
        .help(tooltip)
    } else {
      switch step.kind {
      case .read, .edit, .create:
        if let raw = step.target ?? step.detail, !raw.isEmpty {
          PathTargetLabel(rawPath: raw, baseDirs: baseDirs, onOpen: { openFile(raw) })
        } else {
          Text(step.name)
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }

      case .run:
        let cmd = step.target ?? step.detail ?? step.name
        HStack(spacing: 4) {
          Text("$")
            .foregroundStyle(.tertiary)
          Text(cmd)
            .foregroundStyle(.primary)
            .lineLimit(1)
            .truncationMode(.tail)
            .textSelection(.enabled)
        }
        .font(.system(size: 11.5, design: .monospaced))
        .help(cmd)

      case .search, .web, .steps, .other:
        let text = step.target ?? step.detail ?? step.name
        Text(text)
          .font(.system(size: 12))
          .foregroundStyle(step.kind == .steps || step.kind == .other ? .secondary : .primary)
          .lineLimit(1)
          .truncationMode(.tail)
          .help(text)
      }
    }
  }

  @ViewBuilder
  private func stepTrailingView(_ step: ToolStep, expandable: Bool, isOpen: Bool) -> some View {
    HStack(spacing: 6) {
      // 修改 / 新建：+N −M
      if step.kind == .edit || step.kind == .create,
         step.added != nil || step.removed != nil {
        HStack(spacing: 4) {
          if let a = step.added, a > 0 {
            Text("+\(a)")
              .foregroundStyle(ToolStepPalette.success)
          }
          if let r = step.removed, r > 0 {
            Text("−\(r)")
              .foregroundStyle(ToolStepPalette.failure)
          }
          if (step.added ?? 0) == 0 && (step.removed ?? 0) == 0 {
            Text("+0")
              .foregroundStyle(.tertiary)
          }
        }
        .font(.system(size: 11, weight: .semibold, design: .monospaced))
        .monospacedDigit()
      }

      // 运行命令：✓ / ✗ 退出码 N / 转圈
      if step.kind == .run {
        switch step.status {
        case .ok:
          Image(systemName: "checkmark")
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(ToolStepPalette.success)
        case .failed(let code):
          HStack(spacing: 3) {
            Image(systemName: "xmark")
              .font(.system(size: 10, weight: .bold))
            if let code {
              Text("退出码 \(code)")
                .font(.system(size: 11, weight: .medium))
                .monospacedDigit()
            }
          }
          .foregroundStyle(ToolStepPalette.failure)
        case .pending:
          if isLive {
            ProgressView()
              .controlSize(.mini)
              .scaleEffect(0.72)
              .frame(width: 12, height: 12)
          }
        }
      } else if case .failed(let code) = step.status {
        // 非运行类失败也明确标红 ✗
        HStack(spacing: 3) {
          Image(systemName: "xmark")
            .font(.system(size: 10, weight: .bold))
          if let code {
            Text("退出码 \(code)")
              .font(.system(size: 11, weight: .medium))
              .monospacedDigit()
          }
        }
        .foregroundStyle(ToolStepPalette.failure)
      }

      if isLive, step.status == .pending, let startedAt = step.startedAt {
        ElapsedTimerText(since: startedAt)
          .font(.system(size: 11))
          .foregroundStyle(.secondary)
      }

      if expandable {
        Image(systemName: isOpen ? "chevron.down" : "chevron.right")
          .font(.system(size: 9, weight: .semibold))
          .foregroundStyle(.tertiary)
      }
    }
    .fixedSize()
  }

  // MARK: - 完整命令/参数展开区

  private func detailPreviewBlock(text: String, monospaced: Bool) -> some View {
    HStack(alignment: .top, spacing: 8) {
      Text(text)
        .font(monospaced ? .system(size: 11, design: .monospaced) : .system(size: 11.5))
        .foregroundStyle(.primary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .textSelection(.enabled)

      Button {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
      } label: {
        Image(systemName: "doc.on.doc")
          .font(.system(size: 10.5))
          .foregroundStyle(.secondary)
          .padding(4)
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .help("复制完整内容")
    }
    .padding(.horizontal, 10)
    .padding(.vertical, 7)
    .background(
      RoundedRectangle(cornerRadius: 7, style: .continuous)
        .fill(DS.codeBg)
    )
    .overlay(
      RoundedRectangle(cornerRadius: 7, style: .continuous)
        .strokeBorder(ToolStepPalette.panelBorder, lineWidth: 0.75)
    )
  }

  // MARK: - 改动行红绿展开区

  private func diffPreviewBlock(lines: [DiffLine], overflow: Int) -> some View {
    VStack(alignment: .leading, spacing: 0) {
      ForEach(lines) { line in
        HStack(alignment: .top, spacing: 6) {
          Text(diffMarker(line.kind))
            .foregroundStyle(diffTextColor(line.kind))
            .frame(width: 10, alignment: .center)
          Text(line.text.isEmpty ? " " : line.text)
            .foregroundStyle(diffTextColor(line.kind))
            .frame(maxWidth: .infinity, alignment: .leading)
            .lineLimit(2)
            .truncationMode(.tail)
        }
        .font(.system(size: 11, design: .monospaced))
        .padding(.horizontal, 8)
        .padding(.vertical, 1.5)
        .background(diffRowBg(line.kind))
      }

      if overflow > 0 {
        Text("还有 \(overflow) 行")
          .font(.system(size: 10.5))
          .monospacedDigit()
          .foregroundStyle(.tertiary)
          .padding(.horizontal, 8)
          .padding(.vertical, 4)
      }
    }
    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
    .background(
      RoundedRectangle(cornerRadius: 7, style: .continuous)
        .fill(DS.codeBg)
    )
    .overlay(
      RoundedRectangle(cornerRadius: 7, style: .continuous)
        .strokeBorder(ToolStepPalette.panelBorder, lineWidth: 0.75)
    )
    .textSelection(.enabled)
  }

  private func diffMarker(_ kind: DiffLine.Kind) -> String {
    switch kind {
    case .added: "+"
    case .removed: "−"
    case .context: " "
    }
  }

  private func diffTextColor(_ kind: DiffLine.Kind) -> Color {
    switch kind {
    case .added: ToolStepPalette.diffAddText
    case .removed: ToolStepPalette.diffDelText
    case .context: .secondary
    }
  }

  private func diffRowBg(_ kind: DiffLine.Kind) -> Color {
    switch kind {
    case .added: ToolStepPalette.diffAddBg
    case .removed: ToolStepPalette.diffDelBg
    case .context: .clear
    }
  }

  // MARK: - 文件点击动作（.md -> markdown 预览，图片 -> image 预览，.glb -> 模型预览，.blend -> Blender，其余 -> 访达显示）

  private func openFile(_ rawPath: String) {
    guard let absPath = resolveExistingFile(rawPath) else { return }
    let ext = (absPath as NSString).pathExtension.lowercased()
    let mdExts: Set<String> = ["md", "markdown", "mdx"]
    let imgExts: Set<String> = ["png", "jpg", "jpeg", "webp", "gif", "heic"]

    if mdExts.contains(ext) {
      if let onPreview {
        onPreview(.markdown(absPath))
      } else {
        MarkRead.open(absPath)
      }
    } else if imgExts.contains(ext) {
      if let onPreview {
        onPreview(.image(absPath))
      } else {
        Terminal.open(absPath)
      }
    } else if ext == "glb" {
      if let onPreview {
        onPreview(.model(absPath))
      } else {
        BlenderApp.open(absPath, fallbackReveal: true)
      }
    } else if ext == "blend" {
      BlenderApp.open(absPath, fallbackReveal: true)
    } else {
      NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: absPath)])
    }
  }

  private func resolveExistingFile(_ raw: String) -> String? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    let fm = FileManager.default
    var candidates: [String] = []
    if trimmed.hasPrefix("/") || trimmed.hasPrefix("~") {
      candidates.append(Paths.expand(trimmed))
    } else {
      for dir in baseDirs where !dir.isEmpty {
        candidates.append((dir as NSString).appendingPathComponent(trimmed))
      }
    }
    for cand in candidates {
      let std = HistoryPaths.resolve(URL(fileURLWithPath: cand).standardizedFileURL.path)
      if fm.fileExists(atPath: std) { return std }
    }
    return nil
  }
}

/// 仅包住计时文字本身的每秒刷新视图，避免触发父视图与整条时间线重算
struct ElapsedTimerText: View {
  var since: Date
  var prefix: String = ""
  var style: ToolStep.ElapsedStyle = .colon

  var body: some View {
    TimelineView(.periodic(from: .now, by: 1)) { ctx in
      Text(prefix + ToolStep.formatElapsed(ctx.date.timeIntervalSince(since), style: style))
        .monospacedDigit()
    }
  }
}

/// 路径显示标签：目录部分淡色，文件名正常色，点文件名预览或访达定位
private struct PathTargetLabel: View {
  var rawPath: String
  var baseDirs: [String]
  var onOpen: () -> Void
  @State private var hovering = false

  private var split: (dir: String, file: String) {
    let display = ToolStep.relativePath(rawPath, bases: baseDirs)
    guard let slash = display.lastIndex(of: "/") else {
      return ("", display)
    }
    let next = display.index(after: slash)
    let file = String(display[next...])
    if file.isEmpty {
      return ("", display)
    }
    return (String(display[..<next]), file)
  }

  var body: some View {
    let parts = split
    HStack(spacing: 0) {
      if !parts.dir.isEmpty {
        Text(parts.dir)
          .font(.system(size: 12))
          .foregroundStyle(.tertiary)
          .lineLimit(1)
          .truncationMode(.head)
      }
      Button(action: onOpen) {
        Text(parts.file)
          .font(.system(size: 12, weight: .medium))
          .foregroundStyle(.primary)
          .underline(hovering)
          .lineLimit(1)
          .truncationMode(.middle)
      }
      .buttonStyle(.plain)
      .onHover { over in
        guard hovering != over else { return }
        hovering = over
        if over {
          NSCursor.pointingHand.push()
        } else {
          NSCursor.pop()
        }
      }
      .onDisappear {
        if hovering {
          hovering = false
          NSCursor.pop()
        }
      }
    }
    .help(ToolStep.relativePath(rawPath, bases: baseDirs))
  }
}
