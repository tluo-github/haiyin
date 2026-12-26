import AccountCore
import HaiyinCore
import SwiftUI

/// 选动作 → 填参数 / 输 AI 提示词 → 看命令 → 运行
struct RunSheet: View {
  @Environment(Haiyin.self) private var desk
  @Environment(\.dismiss) private var dismiss
  let request: RunRequest

  @State private var files: [String] = []
  @State private var actionID: String?
  @State private var values: [String: String] = [:]

  // AI 快捷启动状态
  @State private var presetStore = PresetStore.shared
  @State private var aiChooser = AIModelChooserState()
  // MainView 的 sheet 没注入 Collab 环境，这里直接用单例给选 AI 组件
  private let collab = Collab.shared
  private var aiTool: String { aiChooser.tool }
  private var aiAccount: String { aiChooser.account }
  @State private var aiPrompt = ""
  @State private var aiContextPrompt = ""
  @State private var aiPresetID = ""
  @State private var showAIAdvanced = false
  @FocusState private var promptFocused: Bool

  private var candidates: [HaiyinAction] {
    files.isEmpty ? desk.actions : desk.actions.filter { $0.accepts(files) }
  }
  private var action: HaiyinAction? { desk.actions.first { $0.id == actionID } ?? request.action }

  private var inferredProject: String? {
    guard let rawCwd = action?.cwd?.trimmingCharacters(in: .whitespacesAndNewlines), !rawCwd.isEmpty else {
      return nil
    }
    let expanded = Paths.expand(rawCwd)
    if let ws = ConfigStore.shared.config.workspaces.first(where: { $0.fullPath == expanded }) {
      return ws.name
    }
    let last = URL(fileURLWithPath: expanded).lastPathComponent
    return last.isEmpty ? nil : last
  }

  private var activePreset: LaunchPreset? {
    guard !aiPresetID.isEmpty else { return nil }
    return presetStore.preset(id: aiPresetID)
  }

  private var availablePresets: [LaunchPreset] {
    presetStore.roles(forProject: inferredProject, tool: aiTool)
  }

  private var aiProblem: String? {
    guard action?.isAI == true, !aiChooser.canLaunch else { return nil }
    switch aiChooser.source {
    case .cli: return "可用的 AI 工具都已在「设置 → 权限」里停用"
    case .local: return aiChooser.lmProbing ? "正在读取本地模型…" : "还没有可用的本地模型"
    case .api: return aiChooser.loadingModels ? "正在读取 API 模型…" : "还没选 API 模型"
    }
  }

  private var hasContext: Bool {
    !aiContextPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  private var sheetHeight: CGFloat {
    guard let a = action, a.isAI else { return 560 }
    // 选 AI 组件比原来一行的工具账号条高：CLI 多出工具胶囊、账号胶囊与模型强度行，本地模型 / API 多出模型行
    let chooserExtra: CGFloat = aiChooser.source == .cli ? (aiChooser.supportsCLIModelPicker ? 96 : 60) : 20
    if showAIAdvanced { return 610 + chooserExtra }
    let base: CGFloat = (!files.isEmpty || a.supportsFiles) ? 465 : 395
    return base + chooserExtra
  }

  private var problem: String? {
    guard let a = action else { return "选一个动作" }
    if a.needsFiles && files.isEmpty { return "还没选文件" }
    if a.supportsFiles && !files.isEmpty && !a.accepts(files) {
      return "这个动作不接受这些文件（只接受 \(a.tags.joined(separator: "、"))）"
    }
    if let aiProblem { return aiProblem }
    if !a.isAI {
      for p in a.params ?? [] where p.required == true && (values[p.key] ?? "").trimmingCharacters(in: .whitespaces).isEmpty {
        return "“\(p.label)”还没填"
      }
    }
    return nil
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      header
        .padding(20)
        .background(DS.surface)

      Rectangle().fill(DS.divider).frame(height: 1)

      ScrollView {
        VStack(alignment: .leading, spacing: 16) {
          if !files.isEmpty || action?.supportsFiles == true { filesSection }
          if request.action == nil && !files.isEmpty { actionsSection }
          if let a = action {
            if a.isAI {
              aiPromptSection(a)
              aiToolbarSection(a)
              aiAdvancedSection(a)
            } else {
              if a.hasParams { paramsSection(a) }
              previewSection(a)
            }
          }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      .background(DS.canvas)

      Rectangle().fill(DS.divider).frame(height: 1)

      HStack {
        if let p = problem {
          Label(p, systemImage: "info.circle").font(.caption).foregroundStyle(.secondary)
        } else if let c = action?.confirm {
          Label(c, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange)
        } else if action?.isAI == true {
          Text("按回车 ↩ 或 ⌘↩ 立即启动 AI 处理").font(.caption).foregroundStyle(.secondary)
        }
        Spacer()
        Button("取消") { dismiss() }
          .buttonStyle(DSButtonStyle(.secondary, size: .regular))
          .keyboardShortcut(.cancelAction)
        if action?.isAI == true {
          Button("开始处理") { run() }
            .buttonStyle(DSButtonStyle(.primary, size: .regular))
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(problem != nil)
        } else {
          Button(action?.isTerminal == true ? "在 iTerm 打开" : "运行") { run() }
            .buttonStyle(DSButtonStyle(.primary, size: .regular))
            .keyboardShortcut(.defaultAction)
            .disabled(problem != nil)
        }
      }
      .padding(.horizontal, 20)
      .padding(.vertical, 14)
      .background(DS.surface)
    }
    .frame(width: 640, height: sheetHeight)
    .animation(.easeInOut(duration: 0.16), value: showAIAdvanced)
    .onAppear {
      presetStore.reload()
      files = request.files
      if let a = request.action { select(a) } else if let first = candidates.first { select(first) }
    }
  }

  private var header: some View {
    HStack(spacing: 12) {
      if let a = action {
        IconTile(symbol: a.symbol, color: a.tint, size: 36)
        VStack(alignment: .leading, spacing: 3) {
          HStack(spacing: 8) {
            Text(a.name).font(.title3.weight(.semibold))
            if a.isAI {
              Chip(text: Paths.pretty(Paths.expand(a.cwd ?? "~")), tint: a.tint)
            }
            ForEach(a.normalizedSkills, id: \.self) { skill in
              Chip(text: skill, tint: .teal)
            }
          }
          if let s = a.summary { Text(s).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
        }
      } else {
        IconTile(symbol: "tray.and.arrow.down", color: .accentColor, size: 36)
        Text("拿这些文件做什么？").font(.title3.weight(.semibold))
      }
      Spacer()
    }
  }

  private var filesSection: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Text("文件").font(.callout.weight(.semibold))
        Text("\(files.count) 个").font(.caption).foregroundStyle(.secondary)
        Spacer()
        Button(files.isEmpty ? "选择文件…" : "再加…") {
          let wantsDirs = action?.accept?.contains(where: { $0 == "folder" || $0 == "*" }) ?? true
          if let f = chooseFiles(directories: wantsDirs) {
            files.append(contentsOf: f.filter { !files.contains($0) })
            if request.action == nil, let a = action, !a.accepts(files), let c = candidates.first { select(c) }
          }
        }
        .buttonStyle(DSButtonStyle(.secondary, size: .compact))
      }
      if files.isEmpty {
        if action?.filesOptional == true {
          Text("可选：点右边选择任意文件或文件夹，不选也可以直接输入说明让 AI 处理")
            .font(.caption).foregroundStyle(.secondary)
        } else {
          Text("这个动作需要文件：\(action?.tags.joined(separator: "、") ?? "")")
            .font(.caption).foregroundStyle(.secondary)
        }
      } else {
        VStack(alignment: .leading, spacing: 7) {
          ForEach(files, id: \.self) { f in
            FileRow(path: f) { files.removeAll { $0 == f } }
          }
        }
        .padding(11)
        .surfaceCard(radius: 9)
      }
    }
  }

  private var actionsSection: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("动作").font(.callout.weight(.semibold))
      if candidates.isEmpty {
        Text("没有动作能处理这些文件。可以在 \(Paths.pretty(ConfigStore.cardsDir))/ 里添加支持任意文件（accept: [\"*\"]）的卡片。")
          .font(.caption).foregroundStyle(.secondary)
      }
      VStack(spacing: 6) {
        ForEach(candidates) { a in
          let on = actionID == a.id
          Button { select(a) } label: {
            HStack(spacing: 10) {
              Image(systemName: on ? "largecircle.fill.circle" : "circle")
                .foregroundStyle(on ? Color.accentColor : .secondary)
              IconTile(symbol: a.symbol, color: a.tint, size: 24)
              VStack(alignment: .leading, spacing: 1) {
                Text(a.name).font(.callout.weight(.medium)).foregroundStyle(.primary)
                if let s = a.summary { Text(s).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
              }
              Spacer()
              if a.isAI {
                Chip(text: "AI", tint: a.tint)
              } else if a.terminal == true {
                Chip(text: "iTerm")
              }
            }
            .padding(.vertical, 8)
            .padding(.horizontal, 11)
            .surfaceCard(radius: 9, selected: on)
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
        }
      }
    }
  }

  // MARK: - AI 快捷启动区（核心输入 → 工具与账号 → 折叠的上下文与命令预览）

  private func aiPromptSection(_ a: HaiyinAction) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Text(a.inputLabel ?? "发给 AI 的话").font(.callout.weight(.semibold))
        Spacer()
        if !aiPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
          Button("清空") {
            aiPrompt = ""
            promptFocused = true
          }
          .buttonStyle(.plain)
          .font(.caption)
          .foregroundStyle(.secondary)
        } else {
          Text("⌥↩ 换行 · ↩ 直接开干").font(.caption2).foregroundStyle(.tertiary)
        }
      }

      TextField(
        a.promptPlaceholder ?? "输入你想让 AI 做的事，按回车立即开始处理",
        text: $aiPrompt,
        axis: .vertical
      )
      .textFieldStyle(.plain)
      .font(.system(size: 14))
      .lineLimit(2...5)
      .focused($promptFocused)
      .onSubmit {
        if problem == nil { run() }
      }
      .padding(.horizontal, 12)
      .padding(.vertical, 10)
      .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(DS.surface))
      .overlay(
        RoundedRectangle(cornerRadius: 10, style: .continuous)
          .strokeBorder(promptFocused ? Color.accentColor.opacity(0.7) : DS.borderStrong, lineWidth: promptFocused ? 1.5 : 1)
      )

      if let quick = a.quickPrompts, !quick.isEmpty {
        FlowLayout(spacing: 6) {
          ForEach(quick, id: \.self) { phrase in
            Button {
              aiPrompt = phrase
              promptFocused = true
            } label: {
              Text(phrase)
                .font(.caption)
                .foregroundStyle(.primary)
                .padding(.horizontal, 10)
                .padding(.vertical, 4.5)
                .background(Capsule().fill(DS.subtleFill))
                .overlay(Capsule().strokeBorder(DS.border, lineWidth: 0.75))
            }
            .buttonStyle(.plain)
          }
        }
      }

      if !files.isEmpty {
        Label(
          a.perFile == true && files.count > 1
            ? "将为 \(files.count) 个文件分别打开一个 iTerm 标签，自动带上对应文件路径"
            : "已选的 \(files.count) 个文件路径会自动附给 AI，不补字也能直接回车开始",
          systemImage: "paperclip"
        )
        .font(.caption2)
        .foregroundStyle(.secondary)
      }
    }
  }

  private func aiToolbarSection(_ a: HaiyinAction) -> some View {
    AIModelChooser(state: aiChooser) { selectedSource in
      dismiss()
      desk.openAccounts(selectedSource)
    } onToolChanged: { selectedTool in
      if let cur = activePreset, !cur.supports(tool: selectedTool) {
        aiPresetID = ""
      }
    }
    .environment(collab)
    .padding(.horizontal, 12)
    .padding(.vertical, 10)
    .surfaceCard(radius: 10)
    .onChange(of: collab.clixProfiles[aiTool] ?? []) { _, profiles in
      // 档案读回来之后再按偏好对一次账号（与新建会话一致）
      if aiChooser.source == .cli && aiAccount.isEmpty && !profiles.isEmpty && !profiles.contains(where: \.isDefault) {
        aiChooser.restoreAccount(in: collab)
      }
    }
  }

  private func aiAdvancedSection(_ a: HaiyinAction) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      Button {
        showAIAdvanced.toggle()
      } label: {
        HStack(spacing: 6) {
          Image(systemName: hasContext ? "doc.text.fill" : "slider.horizontal.3")
            .font(.caption)
            .foregroundStyle(hasContext ? a.tint : .secondary)
          Text(aiAdvancedSummary)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
          Spacer()
          HStack(spacing: 3) {
            Text(showAIAdvanced ? "收起" : "上下文与命令")
            Image(systemName: showAIAdvanced ? "chevron.up" : "chevron.down")
          }
          .font(.caption)
          .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.subtleFill))
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)

      if showAIAdvanced {
        VStack(alignment: .leading, spacing: 14) {
          // 预埋上下文
          VStack(alignment: .leading, spacing: 5) {
            HStack {
              Text("预埋上下文提示词").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
              Spacer()
              if hasContext {
                Button("临时清空") { aiContextPrompt = "" }
                  .buttonStyle(.plain)
                  .font(.caption2)
                  .foregroundStyle(.secondary)
              } else if let orig = a.contextPrompt, !orig.isEmpty {
                Button("恢复默认") { aiContextPrompt = orig }
                  .buttonStyle(.plain)
                  .font(.caption2)
                  .foregroundStyle(Color.accentColor)
              }
            }
            TextField("自动附在你的输入前面，让 AI 先读项目文档再用工具（可留空）", text: $aiContextPrompt, axis: .vertical)
              .textFieldStyle(.plain)
              .font(.caption)
              .lineLimit(2...4)
              .padding(8)
              .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.surface))
              .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.border, lineWidth: 1))
          }

          // 角色 / 守则
          HStack(spacing: 10) {
            Text("附带角色/守则").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Picker("", selection: $aiPresetID) {
              Text("不附带（推荐，只发业务提示词）").tag("")
              if !availablePresets.isEmpty {
                Divider()
                ForEach(availablePresets) { p in
                  Text(p.project.map { "\(p.name)（\($0)专属）" } ?? p.name).tag(p.id)
                }
              }
            }
            .labelsHidden()
            .frame(maxWidth: 250)
            Spacer()
            Button("管理角色…") { dismiss(); desk.openSettingsTab(.presets) }
              .buttonStyle(.plain)
              .font(.caption)
              .foregroundStyle(Color.accentColor)
          }

          previewSection(a)
        }
        .padding(12)
        .surfaceCard(radius: 10)
      }
    }
  }

  private var aiAdvancedSummary: String {
    var pieces: [String] = []
    if let skills = action?.normalizedSkills, !skills.isEmpty {
      pieces.append("使用技能：\(skills.joined(separator: "、"))")
    }
    if hasContext {
      pieces.append("已预埋上下文")
    } else {
      pieces.append("无预埋上下文")
    }
    if let p = activePreset {
      pieces.append("角色：\(p.name)")
    } else {
      pieces.append("不附带角色守则")
    }
    return pieces.joined(separator: " · ")
  }

  private func paramsSection(_ a: HaiyinAction) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      Text("参数").font(.callout.weight(.semibold))
      VStack(alignment: .leading, spacing: 12) {
        ForEach(a.params ?? []) { p in
          VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 2) {
              Text(p.label)
              if p.required == true { Text("*").foregroundStyle(Color.accentColor) }
            }
            .font(.caption.weight(.medium))
            TextField(p.placeholder ?? "", text: Binding(get: { values[p.key] ?? "" }, set: { values[p.key] = $0 }))
              .textFieldStyle(.roundedBorder)
            if let h = p.help { Text(h).font(.caption2).foregroundStyle(.secondary) }
          }
        }
      }
      .padding(14)
      .surfaceCard(radius: 10)
    }
  }

  private func previewSection(_ a: HaiyinAction) -> some View {
    let groups: [[String]] = (a.perFile ?? false) && !files.isEmpty ? files.map { [$0] } : [files]
    let cmds: [String] = groups.prefix(3).map { g in
      if a.isAI {
        let fullPrompt = a.renderPrompt(userPrompt: aiPrompt, files: g, contextOverride: aiContextPrompt)
        return Clix.promptLaunchCommand(
          tool: aiTool,
          account: aiAccount.isEmpty ? nil : aiAccount,
          prompt: fullPrompt,
          preset: activePreset,
          directory: Paths.expand(a.cwd ?? "~"),
          model: aiChooser.selectedModel,
          effort: aiChooser.selectedEffort,
          lmContext: aiChooser.lmContext,
          lmStudioConfig: aiChooser.launchLMStudioConfig
        )
      }
      return a.render(files: g, values: values)
    }
    let more = groups.count > 3 ? "\n…（共 \(groups.count) 个任务）" : ""
    let place = a.isTerminal ? "在 iTerm 新标签页里" : a.quiet == true ? "直接在后台" : "队列「\(a.queue ?? "default")」"
    return VStack(alignment: .leading, spacing: 6) {
      HStack {
        Text("将要执行").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
        Text("\(place) · \(Paths.pretty(Paths.expand(a.cwd ?? "~")))").font(.caption2).foregroundStyle(.tertiary)
      }
      CodeBox(text: cmds.joined(separator: "\n") + more)
    }
  }

  private func select(_ a: HaiyinAction) {
    actionID = a.id
    var v: [String: String] = [:]
    for p in a.params ?? [] { v[p.key] = values[p.key] ?? p.defaultValue ?? "" }
    values = v

    if a.isAI {
      // 先按 CLI 恢复上次的工具与账号，再按技能 / 卡片记住的来源切过去（切回 CLI 时还能还原）
      let installed = AIModelChooser.installedTools
      let preferred = AILaunchPrefs.preferredTool(scope: a.id, fallback: a.defaultTool ?? ConfigStore.shared.config.defaultTool)
      aiChooser.scope = a.id
      aiChooser.lmConfig = AccountManager.lmStudioConfig()
      aiChooser.openCodeInstalled = ModelRunner.openCode != nil
      aiChooser.source = .cli
      aiChooser.previousCLI = nil
      aiChooser.tool = installed.contains(where: { $0.id == preferred }) ? preferred : (installed.first?.id ?? "claude")
      aiChooser.restoreAccount(in: collab)
      aiChooser.restoreCLIModel(scope: a.id)
      let savedSource = desk.previewRunSource ?? AILaunchPrefs.preferredSource(scope: a.id)
      if savedSource == .api {
        let savedAPIModel = AILaunchPrefs.preferredAPIModel(scope: a.id)
        if !savedAPIModel.isEmpty { aiChooser.apiModel = savedAPIModel }
      }
      aiChooser.selectSource(savedSource)
      let savedPreset = AILaunchPrefs.preferredPresetID(scope: a.id)
      if let p = presetStore.preset(id: savedPreset), p.enabled && p.supports(tool: aiTool) {
        aiPresetID = p.id
      } else {
        aiPresetID = ""
      }
      aiContextPrompt = a.contextPrompt ?? ""
      aiPrompt = a.prompt ?? ""
      showAIAdvanced = false
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
        promptFocused = true
      }
    }
  }

  private func run() {
    guard let a = action, problem == nil else { return }
    if a.isAI {
      if aiChooser.source == .cli {
        AILaunchPrefs.save(scope: a.id, tool: aiTool, account: aiAccount, presetID: aiPresetID)
        AILaunchPrefs.saveCLIModel(scope: a.id, tool: aiTool, model: aiChooser.cliModel, effort: aiChooser.cliEffort)
      } else {
        AILaunchPrefs.savePresetID(scope: a.id, presetID: aiPresetID)
      }
      AILaunchPrefs.saveSource(scope: a.id, source: aiChooser.source, apiModel: aiChooser.apiModel)
      if aiChooser.source == .local, !aiChooser.effectiveLMStudioModel.isEmpty {
        AILaunchPrefs.saveLMStudioModel(scope: a.id, model: aiChooser.effectiveLMStudioModel)
      }
      desk.runAI(
        a,
        files: files,
        tool: aiTool,
        account: aiAccount.isEmpty ? nil : aiAccount,
        prompt: aiPrompt,
        contextPrompt: aiContextPrompt,
        preset: activePreset,
        model: aiChooser.selectedModel,
        effort: aiChooser.selectedEffort,
        lmContext: aiChooser.lmContext,
        lmStudioConfig: aiChooser.launchLMStudioConfig
      )
    } else {
      desk.run(a, files: files, values: values)
    }
    dismiss()
  }
}

/// 轻量自动换行布局，用于展示快捷提示词胶囊与守则/角色胶囊
struct FlowLayout: Layout {
  var spacing: CGFloat = 6

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let maxWidth = proposal.width ?? .infinity
    var x: CGFloat = 0
    var y: CGFloat = 0
    var rowHeight: CGFloat = 0
    for v in subviews {
      let sz = v.sizeThatFits(.unspecified)
      if x > 0 && x + sz.width > maxWidth {
        x = 0
        y += rowHeight + spacing
        rowHeight = 0
      }
      rowHeight = max(rowHeight, sz.height)
      x += sz.width + spacing
    }
    return CGSize(width: proposal.width ?? x, height: y + rowHeight)
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    var x = bounds.minX
    var y = bounds.minY
    var rowHeight: CGFloat = 0
    for v in subviews {
      let sz = v.sizeThatFits(.unspecified)
      if x > bounds.minX && x + sz.width > bounds.maxX {
        x = bounds.minX
        y += rowHeight + spacing
        rowHeight = 0
      }
      v.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(sz))
      rowHeight = max(rowHeight, sz.height)
      x += sz.width + spacing
    }
  }
}
