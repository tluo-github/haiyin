import AccountCore
import AppKit
import HaiyinCore
import SwiftUI

/// 新建对话直聊页纯策略（零 GUI 依赖，便于单测）
enum NewChatCanvasPolicy {
  /// 底部输入框最大宽度，与单会话页阅读列保持一致
  static let composerMaxWidth: CGFloat = ChatLayout.readingMaxWidth
  /// 底部输入框左右水平边距，与单会话页阅读列保持一致
  static let composerHorizontalMargin: CGFloat = ChatLayout.readingHorizontalMargin

  /// 设了窗口背景图时隐藏居中海印图标与问候语（保留原图完整展示）；未设背景图时显示欢迎区
  static func shouldShowWelcomeGreeting(wallpaperActive: Bool, hasDraftOrAttachments: Bool) -> Bool {
    _ = hasDraftOrAttachments
    return !wallpaperActive
  }

  /// 优先用选定工作区名，空则取目录末段（家目录 `~` 时返回空串）
  static func resolvedProjectName(selectedProject: String?, directory: String) -> String {
    if let selected = selectedProject?.trimmingCharacters(in: .whitespacesAndNewlines), !selected.isEmpty {
      return selected
    }
    let trimmed = directory.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed != "~", trimmed != "~/" else { return "" }
    let expanded = (Paths.expand(trimmed) as NSString).standardizingPath
    let home = (Paths.home as NSString).standardizingPath
    guard !expanded.isEmpty, expanded != home, expanded != "/" else { return "" }
    let last = URL(fileURLWithPath: expanded).lastPathComponent
    return last == "/" ? "" : last
  }

  /// 复用 `ComposerImages.compose(text:attachments:)` 拼出开场提示词，全空返回 `nil`
  static func effectiveExtraPrompt(text: String, attachments: [String]) -> String? {
    let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
    let cleanAttachments = attachments
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
    let composed = ComposerImages.compose(text: trimmedText, attachments: cleanAttachments)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    return composed.isEmpty ? nil : composed
  }

  /// 目录存在且所选工具就绪即可提交（支持空白直接回车启动自由对话，也支持输入文字/附件开聊）
  static func canSubmit(toolInstalled: Bool, directory: String) -> Bool {
    guard toolInstalled else { return false }
    let trimmed = directory.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return false }
    let expanded = Paths.expand(trimmed)
    var isDir: ObjCBool = false
    return FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir) && isDir.boolValue
  }
}

/// Antigravity 风格新建对话直聊页：居中欢迎区（设背景图时隐藏保留原图）+ 底部一体化大圆角直发输入框
struct NewChatCanvasView: View {
  @Environment(Collab.self) private var collab
  @Environment(Haiyin.self) private var desk
  @Environment(\.colorScheme) private var colorScheme

  @AppStorage(Wallpaper.pathKey) private var wallpaperPath = ""
  @AppStorage(Wallpaper.strengthKey) private var wallpaperStrength = Wallpaper.defaultStrength

  var initialProject: String?
  var initialPath: String?
  var onOpenAdvanced: ((_ project: String?, _ path: String) -> Void)?

  @State private var configStore = ConfigStore.shared
  @State private var presetStore = PresetStore.shared
  @State private var aiChooser = AIModelChooserState()
  @State private var previewModelOverride = PreviewModelChooserOverride.shared
  @State private var cachedProfiles: [String: [Clix.Profile]] = [:]

  @State private var selectedProject: String? = nil
  @State private var directory: String = Paths.home
  @State private var selectedPresetId: String = ""
  @State private var draft: String = ""
  @State private var attachments: [String] = []
  @State private var composerHeight: CGFloat = ComposerTextView.minHeight
  @State private var dropTargeted = false

  init(
    initialProject: String? = nil,
    initialPath: String? = nil,
    onOpenAdvanced: ((_ project: String?, _ path: String) -> Void)? = nil
  ) {
    self.initialProject = initialProject
    self.initialPath = initialPath
    self.onOpenAdvanced = onOpenAdvanced
  }

  // MARK: - 计算属性

  private var wallpaperImage: NSImage? {
    guard Wallpaper.isRenderActive(wallpaperPath) else { return nil }
    return Wallpaper.loadImage(wallpaperPath)
  }

  private var isWallpaperShowing: Bool {
    wallpaperImage != nil
  }

  private var resolvedProjectName: String {
    NewChatCanvasPolicy.resolvedProjectName(selectedProject: selectedProject, directory: directory)
  }

  private var currentProjectForRoles: String? {
    resolvedProjectName.isEmpty ? nil : resolvedProjectName
  }

  private var availableRoles: [LaunchPreset] {
    presetStore.selectableRoles(forProject: currentProjectForRoles)
  }

  private var activePreset: LaunchPreset? {
    guard !selectedPresetId.isEmpty else { return nil }
    return availableRoles.first(where: { $0.id == selectedPresetId }) ?? presetStore.preset(id: selectedPresetId)
  }

  private var workspaceDisplayLabel: String {
    if !resolvedProjectName.isEmpty {
      return resolvedProjectName
    }
    let expanded = (Paths.expand(directory) as NSString).standardizingPath
    let home = (Paths.home as NSString).standardizingPath
    if expanded == home || expanded.isEmpty {
      return "主目录（~）"
    }
    return Paths.pretty(expanded)
  }

  private var canSubmitNow: Bool {
    NewChatCanvasPolicy.canSubmit(toolInstalled: aiChooser.canLaunch, directory: directory)
  }

  private var quickAICards: [HaiyinAction] {
    Array(desk.actions.filter(\.isAI).prefix(3))
  }

  private var composerFillColor: Color {
    guard isWallpaperShowing else { return DS.surface }
    let base = Wallpaper.cardOpacity(strength: wallpaperStrength, dark: colorScheme == .dark)
    return DS.surface.opacity(min(0.92, max(0.78, base + 0.22)))
  }

  private struct QuotaBadge {
    let text: String
    let tooltip: String
    let level: QuotaLevel

    var color: Color {
      switch level {
      case .critical: DS.quotaCritical
      case .warning: DS.quotaWarning
      case .normal: .secondary
      }
    }
  }

  private func profiles(for tool: String) -> [Clix.Profile] {
    if let live = collab.clixProfiles[tool], !live.isEmpty {
      return live
    }
    return cachedProfiles[tool] ?? []
  }

  private func defaultProfile(for tool: String) -> Clix.Profile? {
    if let live = collab.defaultAccount(for: tool) {
      return live
    }
    return Clix.defaultProfile(in: profiles(for: tool))
  }

  private var selectedAccountProfile: Clix.Profile? {
    guard aiChooser.source == .cli else { return nil }
    let list = profiles(for: aiChooser.tool)
    if aiChooser.account.isEmpty {
      return defaultProfile(for: aiChooser.tool)
    }
    return list.first(where: { $0.name == aiChooser.account }) ?? defaultProfile(for: aiChooser.tool)
  }

  private func quotaBadge(tool: String, profile: Clix.Profile?) -> QuotaBadge? {
    guard configStore.config.showUsageInSidebar,
          let profile,
          let accountTool = AccountTool(rawValue: tool) else { return nil }
    let cached = collab.cachedUsage[accountTool]?.accounts.first { $0.profile == profile.name }
    guard let info = LiveQuota.shared.info(tool: accountTool, profile: profile, fallback: cached) else { return nil }
    let primary = LiveQuota.primaryWindows(from: info.windows, tool: tool)
    let fiveHour = primary.first(where: { $0.kind == .fiveHour }) ?? primary.first
    guard let window = fiveHour else { return nil }
    let remaining = Int(min(max(100 - window.usedPercent, 0), 100).rounded())
    let prefix: String = switch window.kind {
    case .fiveHour: "5h"
    case .week: "周"
    case .other: window.name
    }
    let summary = LiveQuota.remainingSummary(info, now: LiveQuota.shared.checkedAt)
    return QuotaBadge(
      text: "\(prefix) \(remaining)%",
      tooltip: summary?.tooltip ?? info.tooltip,
      level: summary?.level ?? QuotaLevel(percent: window.usedPercent)
    )
  }

  // MARK: - 主视图

  var body: some View {
    ZStack {
      backdropLayer
        .ignoresSafeArea()

      VStack(spacing: 0) {
        Spacer(minLength: 24)

        if NewChatCanvasPolicy.shouldShowWelcomeGreeting(
          wallpaperActive: isWallpaperShowing,
          hasDraftOrAttachments: !draft.isEmpty || !attachments.isEmpty
        ) {
          welcomeSection
            .padding(.horizontal, 28)
        }

        Spacer(minLength: 20)

        composerCard
          .frame(maxWidth: NewChatCanvasPolicy.composerMaxWidth)
          .padding(.horizontal, NewChatCanvasPolicy.composerHorizontalMargin)
          .padding(.bottom, 26)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    .onAppear { setupInitialState() }
    .onChange(of: initialPath) { _, _ in applyInitialTarget() }
    .onChange(of: initialProject) { _, _ in applyInitialTarget() }
    .onChange(of: collab.clixProfiles) { _, updated in
      if !updated.isEmpty { cachedProfiles = updated }
      if aiChooser.source == .cli && aiChooser.account.isEmpty {
        restoreAccountForCurrentTool()
      }
    }
    .onChange(of: previewModelOverride.tool) { _, _ in applyPreviewModelOverrideIfNeeded() }
    .onChange(of: previewModelOverride.model) { _, _ in applyPreviewModelOverrideIfNeeded() }
    .onChange(of: previewModelOverride.effort) { _, _ in applyPreviewModelOverrideIfNeeded() }
    .task { await LiveQuota.shared.loop() }
  }

  @ViewBuilder
  private var backdropLayer: some View {
    if let img = wallpaperImage {
      WallpaperIdleView(image: img, ambient: Wallpaper.ambientImage(wallpaperPath))
    } else {
      DS.readingPane
    }
  }

  // MARK: - 居中欢迎区

  private var welcomeSection: some View {
    VStack(spacing: 14) {
      appIconView

      VStack(spacing: 6) {
        Text("欢迎回来，想从哪里开始？")
          .font(.system(size: 24, weight: .medium))
          .foregroundStyle(.primary)
          .multilineTextAlignment(.center)

        Text("数据只留在本地 · 选好工具与工作区回车即开聊")
          .font(.callout)
          .foregroundStyle(.secondary)
          .multilineTextAlignment(.center)
      }

      if !quickAICards.isEmpty {
        HStack(spacing: 8) {
          ForEach(quickAICards) { card in
            Button {
              desk.ask(card)
            } label: {
              HStack(spacing: 6) {
                Image(systemName: card.icon ?? "sparkles")
                  .font(.system(size: 11.5, weight: .medium))
                  .foregroundStyle(card.tint)
                Text(card.name)
                  .font(.caption.weight(.medium))
                  .foregroundStyle(.primary)
                  .lineLimit(1)
              }
              .padding(.horizontal, 12)
              .padding(.vertical, 6.5)
              .background(Capsule().fill(DS.surface))
              .overlay(Capsule().strokeBorder(DS.border, lineWidth: 0.75))
              .shadow(color: DS.shadow, radius: 3, y: 1)
            }
            .buttonStyle(.plain)
            .help(card.summary ?? card.name)
          }
        }
        .padding(.top, 4)
      }
    }
    .frame(maxWidth: 640)
  }

  /// 正式 .app 包直接使用应用图标；裸二进制预览运行时回退读取本地 AppIcon.icns，避免显示系统默认通用图标
  private static func resolvedAppIcon() -> NSImage? {
    if Bundle.main.bundleURL.pathExtension == "app",
       let icon = (NSApp as NSApplication?)?.applicationIconImage {
      return icon
    }
    let candidates = [
      FileManager.default.currentDirectoryPath + "/app/AppIcon.icns",
      "/Applications/海印.app/Contents/Resources/AppIcon.icns",
    ]
    for path in candidates where FileManager.default.fileExists(atPath: path) {
      if let img = NSImage(contentsOfFile: path) {
        return img
      }
    }
    return (NSApp as NSApplication?)?.applicationIconImage
  }

  @ViewBuilder
  private var appIconView: some View {
    if let icon = Self.resolvedAppIcon() {
      Image(nsImage: icon)
        .resizable()
        .interpolation(.high)
        .frame(width: 64, height: 64)
        .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
        .overlay(
          RoundedRectangle(cornerRadius: 15, style: .continuous)
            .strokeBorder(DS.border, lineWidth: 0.75)
        )
        .shadow(color: DS.shadow, radius: 4, y: 1.5)
    } else {
      IconTile(symbol: "sparkles", color: .desk, size: 64, solid: true)
        .shadow(color: DS.shadow, radius: 4, y: 1.5)
    }
  }

  // MARK: - 底部一体化大圆角直发输入框

  private var composerCard: some View {
    let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
    return VStack(spacing: 0) {
      topContextStrip

      Rectangle()
        .fill(DS.divider)
        .frame(height: 1)

      VStack(alignment: .leading, spacing: 8) {
        if !attachments.isEmpty {
          attachmentStrip
        }
        editorArea
      }
      .padding(.horizontal, 14)
      .padding(.top, 10)
      .padding(.bottom, 6)

      bottomToolbar
        .padding(.horizontal, 12)
        .padding(.bottom, 10)
        .padding(.top, 2)
    }
    .background(shape.fill(composerFillColor))
    .clipShape(shape)
    .overlay(
      shape.strokeBorder(
        dropTargeted ? Color.accentColor : DS.border,
        lineWidth: dropTargeted ? 1.5 : 1
      )
    )
    .shadow(color: DS.shadow, radius: 14, y: 5)
    .dropDestination(for: URL.self) { urls, _ in
      let paths = urls.filter(\.isFileURL).map(\.path)
      guard !paths.isEmpty else { return false }
      addDroppedOrPickedPaths(paths)
      return true
    } isTargeted: { targeted in
      dropTargeted = targeted
    }
    .animation(.easeOut(duration: 0.14), value: dropTargeted)
  }

  // MARK: - 顶部轻条（工作区 / 角色 / 更多选项…）

  private var topContextStrip: some View {
    HStack(spacing: 10) {
      workspaceMenu
      roleMenu

      Spacer(minLength: 8)

      if configStore.config.multiAgentCollab, let onOpenAdvanced {
        Button {
          onOpenAdvanced(resolvedProjectName.isEmpty ? nil : resolvedProjectName, directory)
        } label: {
          HStack(spacing: 4) {
            Image(systemName: "slider.horizontal.3")
              .font(.system(size: 10.5))
            Text("更多选项…")
              .font(.caption)
          }
          .foregroundStyle(.secondary)
          .padding(.horizontal, 8)
          .padding(.vertical, 4)
          .background(Capsule().fill(DS.hoverFill))
        }
        .buttonStyle(.plain)
        .help("打开高级新建面板（建 Git worktree 副本、开发端口、自定义守则等）")
      }
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 8)
    .background(DS.subtleFill)
  }

  private var workspaceMenu: some View {
    let expandedCurrent = (Paths.expand(directory) as NSString).standardizingPath
    let homePath = (Paths.home as NSString).standardizingPath

    return Menu {
      if !configStore.config.workspaces.isEmpty {
        ForEach(configStore.config.workspaces) { ws in
          let wsPath = (ws.fullPath as NSString).standardizingPath
          let active = expandedCurrent == wsPath
          Button {
            selectWorkspace(project: ws.name, path: ws.fullPath)
          } label: {
            if active {
              Label(ws.displayName ?? ws.name, systemImage: "checkmark")
            } else {
              Text(ws.displayName ?? ws.name)
            }
          }
        }
        Divider()
      }

      Button {
        selectWorkspace(project: nil, path: Paths.home)
      } label: {
        if expandedCurrent == homePath {
          Label("主目录（~）", systemImage: "checkmark")
        } else {
          Text("主目录（~）")
        }
      }

      Button("选择文件夹…") {
        if let picked = chooseFiles(directories: true, files: false, multiple: false)?.first {
          let matched = configStore.config.workspaces.first {
            ($0.fullPath as NSString).standardizingPath == (picked as NSString).standardizingPath
          }
          selectWorkspace(project: matched?.name, path: picked)
        }
      }
    } label: {
      HStack(spacing: 5) {
        Image(systemName: "folder")
          .font(.system(size: 11, weight: .medium))
          .foregroundStyle(.secondary)
        Text(workspaceDisplayLabel)
          .font(.caption.weight(.medium))
          .foregroundStyle(.primary)
          .lineLimit(1)
          .truncationMode(.middle)
        Image(systemName: "chevron.up.chevron.down")
          .font(.system(size: 8.5, weight: .semibold))
          .foregroundStyle(.tertiary)
      }
      .padding(.horizontal, 8)
      .padding(.vertical, 4)
      .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(DS.surface.opacity(0.75)))
      .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(DS.border, lineWidth: 0.75))
    }
    .menuStyle(.borderlessButton)
    .menuIndicator(.hidden)
    .fixedSize()
    .help(Paths.pretty(directory))
  }

  private var roleMenu: some View {
    Menu {
      Button {
        selectedPresetId = ""
      } label: {
        if selectedPresetId.isEmpty {
          Label("自由对话", systemImage: "checkmark")
        } else {
          Text("自由对话")
        }
      }

      if !availableRoles.isEmpty {
        Divider()
        ForEach(availableRoles) { preset in
          let title = preset.project != nil ? "\(preset.name)（专属）" : preset.name
          Button {
            selectedPresetId = preset.id
          } label: {
            if selectedPresetId == preset.id {
              Label(title, systemImage: "checkmark")
            } else {
              Text(title)
            }
          }
        }
      }
    } label: {
      HStack(spacing: 5) {
        Image(systemName: activePreset?.roleIcon ?? "bubble.left")
          .font(.system(size: 11, weight: .medium))
          .foregroundStyle(activePreset?.tint ?? .secondary)
        Text(activePreset?.name ?? "自由对话")
          .font(.caption.weight(.medium))
          .foregroundStyle(.primary)
          .lineLimit(1)
        Image(systemName: "chevron.up.chevron.down")
          .font(.system(size: 8.5, weight: .semibold))
          .foregroundStyle(.tertiary)
      }
      .padding(.horizontal, 8)
      .padding(.vertical, 4)
      .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(DS.surface.opacity(0.75)))
      .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(DS.border, lineWidth: 0.75))
    }
    .menuStyle(.borderlessButton)
    .menuIndicator(.hidden)
    .fixedSize()
    .help(activePreset?.summary.isEmpty == false ? (activePreset?.summary ?? "") : "选择开场角色与附带守则")
  }

  // MARK: - 附件条与多行输入区

  private var attachmentStrip: some View {
    ScrollView(.horizontal, showsIndicators: false) {
      HStack(spacing: 8) {
        ForEach(attachments, id: \.self) { path in
          if ComposerImages.isImagePath(path) {
            Thumb(path: path, height: 52)
              .frame(minWidth: 52, maxWidth: 104)
              .fixedSize(horizontal: true, vertical: false)
              .overlay(alignment: .topTrailing) {
                removeAttachmentButton(path: path)
                  .padding(3)
              }
          } else {
            HStack(spacing: 6) {
              Image(nsImage: NSWorkspace.shared.icon(forFile: path))
                .resizable()
                .frame(width: 16, height: 16)
              Text(URL(fileURLWithPath: path).lastPathComponent)
                .font(.caption)
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 160, alignment: .leading)
              removeAttachmentButton(path: path)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.subtleFill))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.border, lineWidth: 0.75))
            .help(Paths.pretty(path))
          }
        }
      }
      .padding(.vertical, 2)
    }
  }

  private func removeAttachmentButton(path: String) -> some View {
    Button {
      attachments.removeAll { $0 == path }
    } label: {
      Image(systemName: "xmark.circle.fill")
        .font(.system(size: 14))
        .symbolRenderingMode(.palette)
        .foregroundStyle(Color.white, Color.black.opacity(0.62))
    }
    .buttonStyle(.plain)
    .help("移除附件")
  }

  private var editorArea: some View {
    ZStack(alignment: .topLeading) {
      ComposerTextView(
        text: $draft,
        height: $composerHeight,
        isEnabled: true,
        onSubmit: submit,
        onAttach: addAttachments
      )
      .frame(height: max(composerHeight, ComposerTextView.minHeight + 6))

      if draft.isEmpty && attachments.isEmpty {
        Text("随时提问，粘贴截图或拖入文件，回车直接开启新会话…")
          .font(.system(size: 13))
          .foregroundStyle(.tertiary)
          .padding(.top, ComposerTextView.inset.height)
          .lineLimit(1)
          .allowsHitTesting(false)
      }
    }
  }

  // MARK: - 底部工具栏（+ 附件 / AI 工具与账号 / 模型 / 额度 / 发送 ↑）

  private var bottomToolbar: some View {
    HStack(spacing: 8) {
      Button {
        if let picked = chooseFiles(directories: true, files: true, multiple: true), !picked.isEmpty {
          addDroppedOrPickedPaths(picked)
        }
      } label: {
        Image(systemName: "plus")
          .font(.system(size: 12.5, weight: .semibold))
          .foregroundStyle(.secondary)
          .frame(width: 26, height: 26)
          .background(Circle().fill(DS.subtleFill))
      }
      .buttonStyle(.plain)
      .help("添加文件或图片作为开场附件")

      toolAccountMenu

      if aiChooser.supportsCLIModelPicker {
        CLIModelPickerButton(state: aiChooser, compact: true, arrowEdge: .top, previewTag: "chat")
      } else if aiChooser.source == .local || aiChooser.source == .api {
        modelPickerMenu
      }

      Spacer(minLength: 8)

      if aiChooser.source == .cli, let badge = quotaBadge(tool: aiChooser.tool, profile: selectedAccountProfile) {
        Text(badge.text)
          .font(.caption.weight(.medium).monospacedDigit())
          .foregroundStyle(badge.color)
          .padding(.horizontal, 7)
          .padding(.vertical, 3)
          .background(Capsule().fill(DS.subtleFill))
          .help(badge.tooltip)
      }

      Button(action: submit) {
        Image(systemName: "arrow.up")
          .font(.system(size: 12, weight: .bold))
          .frame(width: 28, height: 28)
          .background(Circle().fill(canSubmitNow ? DS.primaryActionBg : DS.subtleFill))
          .foregroundStyle(canSubmitNow ? DS.primaryActionFg : Color.secondary)
      }
      .buttonStyle(.plain)
      .disabled(!canSubmitNow)
      .help("开启新会话（回车），Shift+回车换行")
    }
  }

  private var toolAccountMenuLabel: String {
    switch aiChooser.source {
    case .cli:
      let toolName = shortToolName(aiChooser.tool)
      let list = profiles(for: aiChooser.tool)
      if let profile = selectedAccountProfile {
        let name = profile.displayName(in: list)
        if !name.isEmpty {
          return "\(toolName) · \(name)"
        }
      }
      return toolName
    case .local:
      return "LM Studio"
    case .api:
      return "OpenCode API"
    }
  }

  private var toolAccountMenuIcon: String {
    switch aiChooser.source {
    case .cli:
      return LaunchPreset.cliTools.first(where: { $0.id == aiChooser.tool })?.icon ?? "sparkles"
    case .local:
      return ModelSource.local.icon
    case .api:
      return ModelSource.api.icon
    }
  }

  private var toolAccountMenu: some View {
    let cliTools = AIModelChooser.installedTools
    let sources = ModelSource.available
    let showLocal = sources.contains(.local) && aiChooser.openCodeInstalled && aiChooser.lmConfig.enabled
    let showAPI = sources.contains(.api) && aiChooser.openCodeInstalled

    return Menu {
      ForEach(cliTools, id: \.id) { item in
        let list = profiles(for: item.id)
        let currentAcc = defaultProfile(for: item.id)
        let merged = AIModelChooser.mergedCurrentProfile(in: list, current: currentAcc)
        let showSeparateCurrent = !list.contains(where: \.isDefault) && merged == nil

        Section(shortToolName(item.id)) {
          if list.isEmpty {
            let selected = aiChooser.source == .cli && aiChooser.tool == item.id
            Button {
              selectCLIToolAndAccount(tool: item.id, account: "")
            } label: {
              menuItemLabel(title: shortToolName(item.id), selected: selected)
            }
          } else {
            if showSeparateCurrent {
              let base = currentAcc.map { "\($0.displayName(in: list))（当前）" } ?? "默认账号"
              let title = formattedAccountTitle(base: base, tool: item.id, profile: currentAcc)
              let selected = aiChooser.source == .cli && aiChooser.tool == item.id && aiChooser.account.isEmpty
              Button {
                selectCLIToolAndAccount(tool: item.id, account: "")
              } label: {
                menuItemLabel(title: title, selected: selected)
              }
            }

            ForEach(list) { profile in
              let isMergedCurrent = merged?.id == profile.id
              let base = isMergedCurrent
                ? "\(profile.displayName(in: list))（当前）"
                : profile.displayName(in: list)
              let title = formattedAccountTitle(base: base, tool: item.id, profile: profile)
              let accountKey = profile.isDefault ? "" : profile.name
              let selected = aiChooser.source == .cli && aiChooser.tool == item.id && aiChooser.account == accountKey
              Button {
                selectCLIToolAndAccount(tool: item.id, account: accountKey)
              } label: {
                menuItemLabel(title: title, selected: selected)
              }
            }
          }
        }
      }

      if showLocal || showAPI {
        Divider()
        if showLocal {
          Button {
            selectNonCLISource(.local)
          } label: {
            menuItemLabel(title: "LM Studio（本地模型）", selected: aiChooser.source == .local)
          }
        }
        if showAPI {
          Button {
            selectNonCLISource(.api)
          } label: {
            menuItemLabel(title: "OpenCode（API）", selected: aiChooser.source == .api)
          }
        }
      }
    } label: {
      HStack(spacing: 5) {
        Image(systemName: toolAccountMenuIcon)
          .font(.system(size: 11, weight: .semibold))
          .foregroundStyle(toolTint)
        Text(toolAccountMenuLabel)
          .font(.caption.weight(.medium))
          .foregroundStyle(.primary)
          .lineLimit(1)
        Image(systemName: "chevron.up.chevron.down")
          .font(.system(size: 8.5, weight: .semibold))
          .foregroundStyle(.tertiary)
      }
      .padding(.horizontal, 9)
      .padding(.vertical, 5)
      .background(Capsule().fill(DS.subtleFill))
    }
    .menuStyle(.borderlessButton)
    .menuIndicator(.hidden)
    .fixedSize()
  }

  @ViewBuilder
  private var modelPickerMenu: some View {
    switch aiChooser.source {
    case .local:
      Menu {
        if aiChooser.lmModels.isEmpty {
          Text(aiChooser.lmProbing ? "正在读取本地模型…" : "未检测到可用模型")
        } else {
          ForEach(aiChooser.lmModels, id: \.self) { model in
            Button {
              aiChooser.lmModel = model
            } label: {
              menuItemLabel(title: model, selected: aiChooser.effectiveLMStudioModel == model)
            }
          }
        }
        Divider()
        Button("刷新模型列表") {
          aiChooser.probeLMStudioModels()
        }
      } label: {
        modelChipLabel(
          text: aiChooser.effectiveLMStudioModel.isEmpty
            ? (aiChooser.lmProbing ? "读取中…" : "选择本地模型")
            : aiChooser.effectiveLMStudioModel
        )
      }
      .menuStyle(.borderlessButton)
      .menuIndicator(.hidden)
      .fixedSize()

    case .api:
      Menu {
        if aiChooser.apiModels.isEmpty {
          Text(aiChooser.loadingModels ? "正在读取 API 模型…" : (aiChooser.modelError ?? "暂无可用模型"))
        } else {
          ForEach(aiChooser.apiModels, id: \.self) { model in
            Button {
              aiChooser.apiModel = model
            } label: {
              menuItemLabel(title: model, selected: aiChooser.apiModel == model)
            }
          }
        }
        Divider()
        Button("刷新模型列表") {
          aiChooser.refreshAPIModels()
        }
      } label: {
        modelChipLabel(
          text: aiChooser.apiModel.isEmpty
            ? (aiChooser.loadingModels ? "读取中…" : "选择模型")
            : aiChooser.apiModel
        )
      }
      .menuStyle(.borderlessButton)
      .menuIndicator(.hidden)
      .fixedSize()

    case .cli:
      EmptyView()
    }
  }

  private func modelChipLabel(text: String) -> some View {
    HStack(spacing: 4) {
      Image(systemName: "cpu")
        .font(.system(size: 10.5))
        .foregroundStyle(.secondary)
      Text(text)
        .font(.caption)
        .foregroundStyle(.primary)
        .lineLimit(1)
        .truncationMode(.middle)
        .frame(maxWidth: 180, alignment: .leading)
      Image(systemName: "chevron.up.chevron.down")
        .font(.system(size: 8.5, weight: .semibold))
        .foregroundStyle(.tertiary)
    }
    .padding(.horizontal, 8)
    .padding(.vertical, 5)
    .background(Capsule().fill(DS.subtleFill))
  }

  @ViewBuilder
  private func menuItemLabel(title: String, selected: Bool) -> some View {
    if selected {
      Label(title, systemImage: "checkmark")
    } else {
      Text(title)
    }
  }

  private func formattedAccountTitle(base: String, tool: String, profile: Clix.Profile?) -> String {
    guard let badge = quotaBadge(tool: tool, profile: profile) else { return base }
    return "\(base) · \(badge.text)"
  }

  private var toolTint: Color {
    switch aiChooser.source {
    case .local, .api:
      return .accentColor
    case .cli:
      switch aiChooser.tool {
      case "claude": return DS.toolClaude
      case "agy": return DS.toolAgy
      case "codex": return DS.toolCodex
      default: return .accentColor
      }
    }
  }

  private func shortToolName(_ id: String) -> String {
    switch id {
    case "claude": "Claude"
    case "agy": "agy"
    case "codex": "Codex"
    default: id
    }
  }

  // MARK: - 状态管理与提交流程

  private func scopeKey() -> String {
    "quicklaunch:\(Paths.pretty(Paths.expand(directory)))"
  }

  private func setupInitialState() {
    LiveQuota.shared.reloadNow()
    presetStore.reload()
    aiChooser.lmConfig = AccountManager.lmStudioConfig()
    aiChooser.openCodeInstalled = ModelRunner.openCode != nil
    cachedProfiles = collab.clixProfiles.isEmpty ? Clix.loadProfiles() : collab.clixProfiles
    applyInitialTarget()
  }

  private func applyInitialTarget() {
    let trimmedPath = initialPath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let trimmedProject = initialProject?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

    if !trimmedPath.isEmpty {
      directory = Paths.expand(trimmedPath)
      if !trimmedProject.isEmpty {
        selectedProject = trimmedProject
      } else {
        let norm = (directory as NSString).standardizingPath
        selectedProject = configStore.config.workspaces.first {
          ($0.fullPath as NSString).standardizingPath == norm
        }?.name
      }
    } else if !trimmedProject.isEmpty,
              let ws = configStore.config.workspaces.first(where: { $0.name == trimmedProject }) {
      selectedProject = ws.name
      directory = ws.fullPath
    } else if let first = configStore.config.workspaces.first {
      selectedProject = first.name
      directory = first.fullPath
    } else {
      selectedProject = nil
      directory = Paths.home
    }

    restorePrefsForScope()
  }

  private func selectWorkspace(project: String?, path: String) {
    selectedProject = project
    directory = Paths.expand(path)
    restorePrefsForScope()
  }

  private func restorePrefsForScope() {
    let sc = scopeKey()
    aiChooser.scope = sc
    aiChooser.previousCLI = nil

    let installed = AIModelChooser.installedTools
    let savedTool = AILaunchPrefs.preferredTool(scope: sc, fallback: configStore.config.defaultTool)
    let resolvedTool = installed.contains(where: { $0.id == savedTool })
      ? savedTool
      : (installed.first?.id ?? "claude")

    let savedSource = AILaunchPrefs.preferredSource(scope: sc)
    let available = ModelSource.available
    if savedSource == .local, available.contains(.local), aiChooser.openCodeInstalled, aiChooser.lmConfig.enabled {
      aiChooser.source = .local
      aiChooser.tool = "opencode"
      aiChooser.account = ""
      aiChooser.lmModel = AILaunchPrefs.preferredLMStudioModel(scope: sc)
      aiChooser.probeLMStudioModels()
    } else if savedSource == .api, available.contains(.api), aiChooser.openCodeInstalled {
      aiChooser.source = .api
      aiChooser.tool = "opencode"
      aiChooser.account = ""
      let savedAPI = AILaunchPrefs.preferredAPIModel(scope: sc)
      if !savedAPI.isEmpty { aiChooser.apiModel = savedAPI }
      if aiChooser.apiModels.isEmpty { aiChooser.refreshAPIModels() }
    } else {
      aiChooser.source = .cli
      aiChooser.tool = resolvedTool
      restoreAccountForCurrentTool()
      aiChooser.restoreCLIModel()
    }

    applyPreviewModelOverrideIfNeeded()

    let savedPreset = AILaunchPrefs.preferredPresetID(scope: sc)
    if let matched = availableRoles.first(where: { $0.id == savedPreset }) {
      selectedPresetId = matched.id
    } else {
      selectedPresetId = ""
    }
  }

  private func restoreAccountForCurrentTool() {
    aiChooser.restoreAccount(
      profiles: profiles(for: aiChooser.tool),
      current: defaultProfile(for: aiChooser.tool)
    )
  }

  private func selectCLIToolAndAccount(tool: String, account: String) {
    aiChooser.source = .cli
    aiChooser.tool = tool
    aiChooser.account = account
    aiChooser.previousCLI = nil
    aiChooser.restoreCLIModel()
    if let preset = activePreset, !preset.supports(tool: tool) {
      selectedPresetId = ""
    }
  }

  /// 隔离截图预览专用：在内存中覆盖工具/模型/强度展示，绝不改写 UserDefaults
  private func applyPreviewModelOverrideIfNeeded() {
    guard ProcessInfo.processInfo.environment["HAIYIN_PREVIEW_CMD_FILE"] != nil else { return }
    if let t = previewModelOverride.tool, !t.isEmpty {
      aiChooser.source = .cli
      aiChooser.tool = t
      restoreAccountForCurrentTool()
      aiChooser.restoreCLIModel()
    }
    if let m = previewModelOverride.model {
      aiChooser.cliModel = m
    }
    if let e = previewModelOverride.effort {
      aiChooser.cliEffort = e
    }
  }

  private func selectNonCLISource(_ next: ModelSource) {
    aiChooser.scope = scopeKey()
    aiChooser.selectSource(next)
  }

  private func addAttachments(_ paths: [String]) {
    for p in paths where !attachments.contains(p) {
      attachments.append(p)
    }
  }

  private func addDroppedOrPickedPaths(_ paths: [String]) {
    let materialized = paths.map { path -> String in
      guard ComposerImages.isImagePath(path) else { return path }
      return ComposerImages.materialize(paths: [path]).first ?? path
    }
    addAttachments(materialized)
  }

  private func submit() {
    guard canSubmitNow else { return }

    let expandedDir = Paths.expand(directory.trimmingCharacters(in: .whitespacesAndNewlines))
    let projectName = resolvedProjectName
    let projectArg = projectName.isEmpty ? nil : projectName
    let preset = activePreset
    let role: AgentRole = preset.map { CollabRole(rawValue: $0.id) ?? $0.role } ?? .none
    let register = NewSessionSheet.defaultRegister(for: preset)
    let resolvedLabel = NewSessionSheet.resolvedRegisterLabel(
      register: register,
      customLabel: "",
      tool: aiChooser.tool,
      preset: preset
    )

    let sc = scopeKey()
    AILaunchPrefs.saveSource(scope: sc, source: aiChooser.source, apiModel: aiChooser.apiModel)
    switch aiChooser.source {
    case .cli:
      AILaunchPrefs.save(scope: sc, tool: aiChooser.tool, account: aiChooser.account, presetID: selectedPresetId)
      AILaunchPrefs.saveCLIModel(scope: sc, tool: aiChooser.tool, model: aiChooser.cliModel, effort: aiChooser.cliEffort)
    case .local:
      AILaunchPrefs.savePresetID(scope: sc, presetID: selectedPresetId)
      if !aiChooser.effectiveLMStudioModel.isEmpty {
        AILaunchPrefs.saveLMStudioModel(scope: sc, model: aiChooser.effectiveLMStudioModel)
      }
    case .api:
      AILaunchPrefs.savePresetID(scope: sc, presetID: selectedPresetId)
    }

    let extraPrompt = NewChatCanvasPolicy.effectiveExtraPrompt(text: draft, attachments: attachments)
      ?? preset?.defaultOpening
    let accountArg = (aiChooser.source == .cli && !aiChooser.account.isEmpty) ? aiChooser.account : nil

    collab.launchCLI(
      tool: aiChooser.tool,
      role: role,
      path: expandedDir,
      project: projectArg,
      label: resolvedLabel,
      account: accountArg,
      model: aiChooser.selectedModel,
      effort: aiChooser.selectedEffort,
      lmContext: aiChooser.lmContext,
      register: register,
      preset: preset,
      extraPrompt: extraPrompt,
      useDefaultPreset: false
    )

    draft = ""
    attachments = []
    composerHeight = ComposerTextView.minHeight
  }
}
