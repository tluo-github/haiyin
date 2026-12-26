import AppKit
import AccountCore
import HaiyinCore
import Foundation
import UserNotifications

enum Pane: String, CaseIterable, Identifiable {
  case collab    // 会话总览（12-14 起「AI 讨论」的群聊也并在这里）
  case assistant // 全景（成果 / 完成时间线 / 协作时间线 / 脑图）
  case desk      // 动作工作台与运行队列
  case projects  // 工作区
  case accounts  // 账号与代理
  case settings  // 角色与设置

  var id: String { rawValue }
  var title: String {
    switch self {
    case .collab: "会话"
    case .assistant: "全景"
    case .desk: "技能"
    case .projects: "工作区"
    case .accounts: "账号与模型源"
    case .settings: "设置"
    }
  }
  var icon: String {
    switch self {
    case .collab: "text.bubble"
    case .assistant: "square.grid.2x2"
    case .desk: "puzzlepiece.extension"
    case .projects: "folder"
    case .accounts: "person.badge.key"
    case .settings: "gearshape"
    }
  }
}

enum WorkbenchSubTab: String, CaseIterable, Identifiable {
  case actions
  case queue
  var id: String { rawValue }
  var title: String {
    switch self {
    case .actions: "技能"
    case .queue: "运行队列"
    }
  }
}

/// 一次“运行”请求：拖进来的文件，或者点了某个动作
struct RunRequest: Identifiable {
  let id = UUID()
  var files: [String]
  var action: HaiyinAction?
}

/// 全局状态：动作、项目、任务队列
@Observable final class Haiyin {
  static let shared = Haiyin()

  var actions: [HaiyinAction] = []
  var skills: [SkillLinks.SkillLinkStatus] = []
  var projects: [HaiyinProject] = []
  var loadErrors: [String] = []
  var tasks: [TaskRecord] = [] // 新的在前
  var request: RunRequest?
  var newSessionTarget: HaiyinProject?
  var showOnboarding = false
  var pane: Pane = .collab
  var accountSource: ModelSource = .cli
  var workbenchTab: WorkbenchSubTab = .actions
  /// 「全景 → 脑图」里当前展开的项目集合（支持同时展开多个项目）
  var expandedBoardProjects: Set<String> = []
  /// 「全景 → 脑图」右侧信息栏聚焦的项目
  var focusedBoardProject: String? = nil
  /// 从时间线「到 AI 讨论里看」跳到指定项目群与消息
  struct ChatJumpRequest: Equatable {
    var id = UUID()
    var project: String
    var messageID: String?
  }
  var pendingChatJump: ChatJumpRequest? = nil
  /// 会话页右边正在看的群（nil = 看的是左栏选中的会话）。12-14 站长定：AI 讨论并进会话页
  var showingAsks = false
  /// 居中圆角设置浮窗显隐（所有设置入口统一弹浮窗，不再把主画布切走）
  var showSettingsModal = false
  /// 新建对话直聊页显隐（右侧悬浮圆角主画布渲染 NewChatCanvasView）
  var showingNewChat = false
  var newChatProject: String? = nil
  var newChatPath: String? = nil
  var chatThread: String? = UserDefaults.standard.string(forKey: "sessionChatThread") {
    didSet {
      showingAsks = false
      if chatThread != nil { showingNewChat = false }
      UserDefaults.standard.set(chatThread, forKey: "sessionChatThread")
    }
  }
  var settingsTab: SettingsSection = .general
  var selectedTask: UUID?

  @ObservationIgnored var openMain: (() -> Void)?
  @ObservationIgnored private var logs: [UUID: LiveLog] = [:]
  @ObservationIgnored private var procs: [UUID: Process] = [:]
  @ObservationIgnored private var cancelling: Set<UUID> = []
  @ObservationIgnored private var activity: NSObjectProtocol?

  var runningCount: Int { tasks.filter { $0.status == .running }.count }
  var activeCount: Int { tasks.filter { $0.status.isActive }.count }

  init() {
    reload()
    loadTasks()
    startRunSheetPreviewHook()
  }

  /// 隔离截图预览专用：`RunSheet` 打开时按它预选来源（平时恒为 nil）
  var previewRunSource: ModelSource?

  /// 隔离截图自测专用（仅设置了 HAIYIN_PREVIEW_CMD_FILE 时生效，平时零开销）：
  /// 命令带 `run-skill=<技能名或显示名>` 时弹出该技能的「开会话」面板，`run-source=local|api|cli` 预选来源。
  private func startRunSheetPreviewHook() {
    guard let file = ProcessInfo.processInfo.environment["HAIYIN_PREVIEW_CMD_FILE"], !file.isEmpty else { return }
    Task { @MainActor [weak self] in
      var last = ""
      while !Task.isCancelled {
        try? await Task.sleep(for: .milliseconds(300))
        guard let self, let raw = try? String(contentsOfFile: file, encoding: .utf8) else { continue }
        let cmd = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cmd != last else { continue }
        last = cmd
        let opts = cmd.split(separator: ":").map(String.init)
        guard let skillOpt = opts.first(where: { $0.hasPrefix("run-skill=") }) else { continue }
        let name = String(skillOpt.dropFirst("run-skill=".count))
        let sourceOpt = opts.first(where: { $0.hasPrefix("run-source=") }).map { String($0.dropFirst("run-source=".count)) }
        previewRunSource = sourceOpt.flatMap(ModelSource.init(rawValue:))
        guard let skill = skills.first(where: { $0.name == name || $0.displayName == name }) else { continue }
        let action = HaiyinAction.fromSkill(skill)
        if request?.action?.id != action.id { ask(action) }
      }
    }
  }

  // MARK: 配置（全部从 ~/.haiyin/config.json 与 ~/Documents/海印/config/ 读取）

  func reload() {
    let store = ConfigStore.shared
    store.reload()

    let enabledPackNames = store.packs.filter(\.enabled).map(\.name)
    let loaded = CardStore.loadAll(cardsDir: ConfigStore.cardsDir, enabledPacks: enabledPackNames)
    var list = loaded.cards

    // 内置卡片「做一个新技能」（分组「通用」，随 App 提供，不写进 config/cards/，可隐藏不可删）
    if store.config.enabledPacks.contains("通用"),
       !store.config.hiddenBuiltinCards.contains(HaiyinAction.builtinCreateSkillID) {
      if let idx = list.firstIndex(where: { $0.pack == "通用" }) {
        list.insert(HaiyinAction.builtinCreateSkillCard, at: idx)
      } else {
        list.append(HaiyinAction.builtinCreateSkillCard)
      }
    }

    // 全部已登记技能（含海印自带技能）：自带排前，其余按名称排序
    skills = SkillLinks.list().sorted { a, b in
      if a.isBundled != b.isBundled { return a.isBundled }
      return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
    }

    actions = list
    projects = store.config.workspaces
    loadErrors = loaded.errors
  }

  /// 查找所有在 `skills` 字段里正式引用了某个技能的卡片
  func cardsUsingSkill(_ skillName: String) -> [HaiyinAction] {
    actions.filter { $0.normalizedSkills.contains(skillName) }
  }

  // MARK: 技能与卡片维护

  /// 技能页「添加技能」：选一个含 SKILL.md 的文件夹，登记并软链到三家 AI
  @discardableResult
  func addSkillFromPanel() -> (notice: String?, error: String?) {
    let panel = NSOpenPanel()
    panel.allowsMultipleSelection = false
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.prompt = "添加技能"
    panel.message = "选择包含 SKILL.md 的技能项目文件夹（只建立软链接，原件留在原处）"
    NSApp.activate()
    guard panel.runModal() == .OK, let url = panel.url else { return (nil, nil) }
    do {
      let linked = try SkillLinks.link(sourcePath: url.path)
      reload()
      let label = linked.displayName ?? linked.name
      return ("已登记技能「\(label)」，并软链到各家 AI", nil)
    } catch {
      reload()
      return (nil, error.localizedDescription)
    }
  }

  /// 为「未找到」的技能重新指定项目文件夹，并同步更新两处软链接
  @discardableResult
  func relocateSkill(_ item: SkillLinks.SkillLinkStatus) -> (notice: String?, error: String?) {
    let panel = NSOpenPanel()
    panel.allowsMultipleSelection = false
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.prompt = "指定此位置"
    panel.message = "为技能「\(item.displayName ?? item.name)」重新选择包含 SKILL.md 的项目文件夹"
    NSApp.activate()
    guard panel.runModal() == .OK, let url = panel.url else { return (nil, nil) }
    do {
      let updated = try SkillLinks.relocate(name: item.name, to: url.path)
      reload()
      return ("已更新技能「\(updated.displayName ?? updated.name)」的位置：\(SkillLinks.prettyPath(updated.sourcePath))", nil)
    } catch {
      reload()
      return (nil, error.localizedDescription)
    }
  }

  /// 补齐缺失或损坏的软链接
  @discardableResult
  func repairSkill(_ item: SkillLinks.SkillLinkStatus) -> (notice: String?, error: String?) {
    if item.isBundled {
      _ = SkillLinks.syncBundledSkills()
      reload()
      return ("已重新同步海印自带技能「\(item.displayName ?? item.name)」的软链接", nil)
    }
    do {
      let fixed = try SkillLinks.link(sourcePath: item.sourcePath, name: item.name)
      reload()
      return ("已补齐技能「\(fixed.displayName ?? fixed.name)」的软链接", nil)
    } catch {
      reload()
      return (nil, error.localizedDescription)
    }
  }

  /// 移除已登记技能（只撤软链和登记记录，绝不删项目文件夹）
  @discardableResult
  func unlinkSkill(_ item: SkillLinks.SkillLinkStatus) -> (notice: String?, error: String?) {
    guard !item.isBundled else {
      return (nil, "「\(item.displayName ?? item.name)」是海印自带技能，不能移除登记")
    }
    let alert = NSAlert()
    alert.messageText = "移除技能「\(item.displayName ?? item.name)」的登记？"
    alert.informativeText = "只撤销 ~/.agents/skills、~/.claude/skills 和 ~/.config/opencode/skills 里的软链接并移出登记表，项目文件夹 \(SkillLinks.prettyPath(item.sourcePath)) 保留不动。"
    alert.addButton(withTitle: "取消")
    alert.addButton(withTitle: "移除登记")
    alert.buttons[1].hasDestructiveAction = true
    guard alert.runModal() == .alertSecondButtonReturn else { return (nil, nil) }
    do {
      let res = try SkillLinks.unlink(name: item.name)
      reload()
      if res.skippedNotes.isEmpty {
        return ("已移除技能「\(item.displayName ?? item.name)」的登记（原件未动）", nil)
      }
      return ("已移除技能「\(item.displayName ?? item.name)」的登记（\(res.skippedNotes.joined(separator: "；"))）", nil)
    } catch {
      reload()
      return (nil, error.localizedDescription)
    }
  }

  /// 隐藏内置卡片（不删除，可在卡片区或设置里恢复）
  func hideBuiltinCard(_ action: HaiyinAction) {
    guard action.isBuiltin else { return }
    ConfigStore.shared.hideBuiltinCard(action.id)
    reload()
  }

  /// 把分组里的卡片 JSON 移进废纸篓（可在废纸篓恢复，不硬删）
  func trashCard(_ action: HaiyinAction) {
    guard !action.isBuiltin, let file = action.file, action.skillName == nil else { return }
    let alert = NSAlert()
    alert.messageText = "把「\(action.name)」移进废纸篓？"
    alert.informativeText = "移走的是这张卡片的配置文件 \(Paths.pretty(file))，可以在废纸篓里恢复。"
    alert.addButton(withTitle: "取消")
    alert.addButton(withTitle: "移进废纸篓")
    alert.buttons[1].hasDestructiveAction = true
    guard alert.runModal() == .alertSecondButtonReturn else { return }
    do {
      try FileManager.default.trashItem(at: URL(fileURLWithPath: file), resultingItemURL: nil)
    } catch {
      showError("没能移进废纸篓", error.localizedDescription)
    }
    reload()
  }

  private func showError(_ title: String, _ detail: String) {
    let a = NSAlert()
    a.messageText = title
    a.informativeText = detail
    a.runModal()
  }

  // MARK: 窗口

  func showMain() {
    let app: NSApplication? = NSApp
    if let open = openMain {
      open()
    } else if let w = app?.windows.first(where: { $0.identifier?.rawValue == "main" }) {
      w.makeKeyAndOrderFront(nil)
    }
    app?.activate()
  }

  /// 切换某个项目在「全景 → 脑图」中的展开状态（不影响其他已展开项目）
  func toggleBoardExpanded(_ project: String) {
    if expandedBoardProjects.contains(project) {
      expandedBoardProjects.remove(project)
      if focusedBoardProject == project {
        focusedBoardProject = expandedBoardProjects.sorted().first
      }
    } else {
      expandedBoardProjects.insert(project)
      focusedBoardProject = project
    }
  }

  /// 收起「全景 → 脑图」中所有已展开的项目
  func collapseAllBoards() {
    expandedBoardProjects.removeAll()
    focusedBoardProject = nil
  }

  /// 跳到「全景 → 脑图」并将指定项目加入展开集合且聚焦
  @MainActor
  func openBoard(project: String, pick: BoardPick? = nil) {
    if let pick {
      UserDefaults.standard.set(pick.raw, forKey: "boardPick")
      UserDefaults.standard.set(true, forKey: "boardInspectorVisible")
    }
    if ConfigStore.shared.config.multiAgentCollab {
      expandedBoardProjects.insert(project)
      focusedBoardProject = project
      UserDefaults.standard.set(AssistantTab.mindmap.rawValue, forKey: AssistantTab.storageKey)
      pane = .assistant
    } else {
      Collab.shared.focusProject(project)
      pane = .collab
    }
    showMain()
  }

  /// 从时间线「到 AI 讨论里看」跳到指定项目群，并定位高亮指定消息
  @MainActor
  func openDiscussion(project: String, messageID: String? = nil) {
    pendingChatJump = ChatJumpRequest(project: project, messageID: messageID)
    pane = .collab
    showMain()
  }

  func openAccounts(_ source: ModelSource) {
    accountSource = source
    openSettingsTab(.accounts)
  }

  /// 所有设置入口统一弹出居中圆角设置浮窗，不再切走主画布
  func openSettingsTab(_ tab: SettingsSection) {
    settingsTab = tab
    showSettingsModal = true
    showMain()
  }

  /// 关闭居中圆角设置浮窗
  func closeSettingsModal() {
    showSettingsModal = false
  }

  /// 切入主画布「新建对话」直聊页（支持预填工作区与目录）
  func openNewChatCanvas(project: String? = nil, path: String? = nil) {
    newChatProject = project
    newChatPath = path
    showingNewChat = true
    showingAsks = false
    chatThread = nil
    pane = .collab
    showMain()
  }

  /// 切到动作工作台的运行队列查看日志
  func openQueue(selecting taskId: UUID? = nil) {
    if let taskId { selectedTask = taskId }
    workbenchTab = .queue
    pane = .desk
    showMain()
  }

  /// 收到文件（拖进窗口、拖到 Dock 图标、拖拽区）：弹出选动作的面板
  func receive(_ paths: [String]) {
    guard !paths.isEmpty else { return }
    request = RunRequest(files: paths, action: nil)
    workbenchTab = .actions
    pane = .desk
    showMain()
  }

  func ask(_ action: HaiyinAction) {
    if !action.isAI && !action.needsFiles && !action.hasParams && action.confirm == nil {
      run(action, files: [], values: [:])
    } else {
      request = RunRequest(files: [], action: action)
      showMain()
    }
  }

  /// 从「工作区」页或菜单栏弹出三步新建会话弹窗
  func openNewSession(for workspace: HaiyinProject) {
    newSessionTarget = workspace
    showMain()
  }

  /// 从会话左栏或顶栏弹出居中新建会话弹窗，避免靠底部工作区用 popover 被屏幕裁切
  func openNewSession(project: String?, path: String) {
    let resolvedName = project?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    newSessionTarget = HaiyinProject(name: resolvedName, path: path)
    showMain()
  }

  /// 从「工作区」页弹出带提示词的 AI 快捷启动弹窗（保留给动作系统复用）
  func askProjectAI(_ project: HaiyinProject) {
    request = RunRequest(files: [], action: HaiyinAction.aiForProject(project))
    showMain()
  }

  // MARK: 运行

  func runAI(_ a: HaiyinAction, files: [String], tool: String, account: String?,
             prompt: String, contextPrompt: String? = nil, preset: LaunchPreset?,
             model: String? = nil, effort: String? = nil, lmContext: Int? = nil, lmStudioConfig: LMStudioConfig? = nil) {
    let cwd = Paths.expand(a.cwd ?? "~")
    let groups: [[String]] = (a.perFile ?? false) && !files.isEmpty ? files.map { [$0] } : [files]
    let now = Date()

    for g in groups {
      let fullPrompt = a.renderPrompt(userPrompt: prompt, files: g, contextOverride: contextPrompt)
      let plan = Clix.promptLaunchPlan(tool: tool, account: account, prompt: fullPrompt, preset: preset, directory: cwd,
                                       model: model, effort: effort, lmContext: lmContext, lmStudioConfig: lmStudioConfig)
      Clix.prepareWorkspaceTrustBeforeLaunch(tool: tool, account: account, directory: cwd)
      let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
      let trimmedFullPrompt = fullPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
      let openingDisplayText: String? = {
        if !trimmedPrompt.isEmpty { return trimmedPrompt }
        if !g.isEmpty || !trimmedFullPrompt.isEmpty {
          let name = a.name.trimmingCharacters(in: .whitespacesAndNewlines)
          return name.isEmpty ? (trimmedFullPrompt.isEmpty ? nil : trimmedFullPrompt) : name
        }
        return nil
      }()
      openAISession(.card(
        plan.command,
        cwd,
        deferredAgyPrompt: plan.deferredAgyPrompt,
        openingDisplayText: openingDisplayText,
        openingAttachments: g,
        openingMatchText: trimmedFullPrompt.isEmpty ? nil : trimmedFullPrompt
      ))
      let snippet = trimmedPrompt
        .replacingOccurrences(of: "\n", with: " ")
      let baseTitle = title(a, g)
      let taskTitle: String = {
        guard !snippet.isEmpty else { return baseTitle }
        let clipped = snippet.count > 26 ? String(snippet.prefix(26)) + "…" : snippet
        return "\(baseTitle) · \(clipped)"
      }()
      var t = TaskRecord(actionID: a.id, title: taskTitle, icon: a.symbol, color: a.color,
                         command: plan.command, cwd: cwd, queue: a.queue ?? "default", terminal: true, files: g)
      t.status = .opened
      t.started = now
      t.finished = now
      tasks.insert(t, at: 0)
    }
    save()
  }

  func run(_ a: HaiyinAction, files: [String], values: [String: String]) {
    let cwd = Paths.expand(a.cwd ?? "~")
    let groups: [[String]] = (a.perFile ?? false) && !files.isEmpty ? files.map { [$0] } : [files]

    if a.quiet == true {
      for g in groups { Self.fireAndForget(a.render(files: g, values: values), cwd: cwd) }
      return
    }

    var firstID: UUID?
    for g in groups {
      let cmd = a.render(files: g, values: values)
      var t = TaskRecord(actionID: a.id, title: title(a, g), icon: a.symbol, color: a.color,
                         command: cmd, cwd: cwd, queue: a.queue ?? "default", terminal: a.terminal == true, files: g)
      if a.terminal == true {
        Terminal.run(cmd, in: cwd)
        t.status = .opened
        t.started = Date()
        t.finished = t.started
      }
      tasks.insert(t, at: 0)
      if firstID == nil { firstID = t.id }
    }
    save()
    schedule()
    if a.terminal != true {
      selectedTask = firstID
      workbenchTab = .queue
      pane = .desk
    }
  }

  private func title(_ a: HaiyinAction, _ files: [String]) -> String {
    guard let f = files.first else { return a.name }
    let name = URL(fileURLWithPath: f).lastPathComponent
    return files.count > 1 ? "\(a.name) · \(name) 等 \(files.count) 个" : "\(a.name) · \(name)"
  }

  /// 每个队列同一时间只跑一个；按加入顺序
  func schedule() {
    var busy = Set(tasks.filter { $0.status == .running }.map(\.queue))
    for t in tasks.reversed() where t.status == .pending && !busy.contains(t.queue) {
      busy.insert(t.queue)
      start(t.id)
    }
    updateActivity()
  }

  func log(for id: UUID) -> LiveLog {
    if let l = logs[id] { return l }
    let l = LiveLog()
    if let data = FileManager.default.contents(atPath: logURL(id).path) {
      l.append(data.count > 2_000_000 ? data.suffix(2_000_000) : data)
    } else if let t = tasks.first(where: { $0.id == id }), t.terminal {
      l.feed("这个动作在 iTerm 里运行，输出看 iTerm 那个标签页。\n\n$ cd \(t.cwd)\n$ \(t.command)\n")
    }
    logs[id] = l
    return l
  }

  func logURL(_ id: UUID) -> URL { URL(fileURLWithPath: Paths.logs + "/\(id.uuidString).log") }

  private func start(_ id: UUID) {
    guard let i = tasks.firstIndex(where: { $0.id == id }) else { return }
    let t = tasks[i]
    let fm = FileManager.default
    let log = log(for: id)
    log.reset()
    try? fm.createDirectory(atPath: Paths.logs, withIntermediateDirectories: true)
    fm.createFile(atPath: logURL(id).path, contents: nil)
    let sink = LogSink(url: logURL(id))
    let header = "$ cd \(t.cwd)\n$ \(t.command)\n\n"
    sink.write(Data(header.utf8))
    log.feed(header)

    guard fm.fileExists(atPath: t.cwd) else {
      let msg = "工作目录不存在：\(t.cwd)\n"
      sink.write(Data(msg.utf8)); sink.close(); log.feed(msg)
      tasks[i].status = .failed
      tasks[i].started = Date(); tasks[i].finished = Date()
      save()
      return
    }

    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/zsh")
    p.arguments = ["-lc", t.command]
    p.currentDirectoryURL = URL(fileURLWithPath: t.cwd)
    var env = ProcessInfo.processInfo.environment
    env["PATH"] = "\(Paths.home)/.local/bin:/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
    env["PYTHONUNBUFFERED"] = "1"
    p.environment = env
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    p.standardInput = FileHandle.nullDevice
    pipe.fileHandleForReading.readabilityHandler = { h in
      let d = h.availableData
      if d.isEmpty { h.readabilityHandler = nil; return }
      DispatchQueue.main.async {
        sink.write(d)
        log.append(d)
      }
    }
    p.terminationHandler = { [weak self] pr in
      let code = pr.terminationStatus
      DispatchQueue.main.async { self?.finished(id, code: code, sink: sink) }
    }
    do {
      try p.run()
      procs[id] = p
      tasks[i].status = .running
      tasks[i].started = Date()
    } catch {
      let msg = "启动失败：\(error.localizedDescription)\n"
      sink.write(Data(msg.utf8)); sink.close(); log.feed(msg)
      tasks[i].status = .failed
      tasks[i].started = Date(); tasks[i].finished = Date()
    }
    save()
  }

  private func finished(_ id: UUID, code: Int32, sink: LogSink) {
    procs[id] = nil
    let wasCancelled = cancelling.remove(id) != nil
    // 管道里可能还有最后一点输出没读完，稍等再关日志文件
    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { sink.close() }
    guard let i = tasks.firstIndex(where: { $0.id == id }) else { schedule(); return }
    tasks[i].exitCode = code
    tasks[i].finished = Date()
    tasks[i].status = wasCancelled ? .cancelled : (code == 0 ? .succeeded : .failed)
    let end = wasCancelled ? "\n— 已取消 —\n" : code == 0 ? "\n— 完成（\(formatDuration(tasks[i].duration ?? 0))）—\n" : "\n— 失败，退出码 \(code) —\n"
    log(for: id).feed(end)
    sink.write(Data(end.utf8))
    save()
    if !wasCancelled { notify(tasks[i]) }
    schedule()
  }

  func cancel(_ id: UUID) {
    guard let i = tasks.firstIndex(where: { $0.id == id }) else { return }
    switch tasks[i].status {
    case .pending:
      tasks[i].status = .cancelled
      tasks[i].finished = Date()
      save()
    case .running:
      if let p = procs[id] {
        cancelling.insert(id)
        Self.killTree(p.processIdentifier)
      }
    default: break
    }
  }

  func rerun(_ id: UUID) {
    guard let old = tasks.first(where: { $0.id == id }) else { return }
    var t = old
    t.id = UUID()
    t.status = .pending
    t.exitCode = nil
    t.created = Date()
    t.started = nil
    t.finished = nil
    if t.terminal {
      Terminal.run(t.command, in: t.cwd)
      t.status = .opened
      t.started = Date()
      t.finished = t.started
    }
    tasks.insert(t, at: 0)
    selectedTask = t.id
    save()
    schedule()
  }

  func remove(_ id: UUID) {
    guard let t = tasks.first(where: { $0.id == id }), !t.status.isActive else { return }
    tasks.removeAll { $0.id == id }
    logs[id] = nil
    try? FileManager.default.removeItem(at: logURL(id))
    if selectedTask == id { selectedTask = nil }
    save()
  }

  func clearFinished() {
    for t in tasks where !t.status.isActive { remove(t.id) }
  }

  /// 先收集全部子孙进程再从下往上发 SIGTERM（先杀父进程的话，子进程会被 launchd 收养，就找不到了）
  static func killTree(_ pid: pid_t) {
    for c in children(of: pid) { killTree(c) }
    kill(pid, SIGTERM)
  }

  private static func children(of pid: pid_t) -> [pid_t] {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
    p.arguments = ["-P", String(pid)]
    let out = Pipe()
    p.standardOutput = out
    p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return [] }
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap { pid_t($0) }
  }

  static func fireAndForget(_ command: String, cwd: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/zsh")
    p.arguments = ["-lc", command]
    p.currentDirectoryURL = URL(fileURLWithPath: FileManager.default.fileExists(atPath: cwd) ? cwd : Paths.home)
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    try? p.run()
  }

  // MARK: 退出、睡眠、通知

  /// 有任务在跑时不让 Mac 空闲睡眠（合盖还是会睡）
  private func updateActivity() {
    if runningCount > 0, activity == nil {
      activity = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled, .suddenTerminationDisabled],
                                                        reason: "海印有任务在运行")
    } else if runningCount == 0, let a = activity {
      ProcessInfo.processInfo.endActivity(a)
      activity = nil
    }
  }

  func confirmQuit() -> Bool {
    let n = runningCount
    guard n > 0 else { return true }
    let alert = NSAlert()
    alert.messageText = "还有 \(n) 个任务在运行"
    alert.informativeText = "退出会中止这些任务（排队中的下次打开会标成“已中断”，可以重跑）。"
    alert.addButton(withTitle: "取消")
    alert.addButton(withTitle: "中止并退出")
    alert.buttons[1].hasDestructiveAction = true
    guard alert.runModal() == .alertSecondButtonReturn else { return false }
    for (_, p) in procs { Self.killTree(p.processIdentifier) }
    return true
  }

  func requestNotifications() {
    guard Bundle.main.bundleIdentifier != nil else { return }
    UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
  }

  private func notify(_ t: TaskRecord) {
    guard Bundle.main.bundleIdentifier != nil else { return }
    let c = UNMutableNotificationContent()
    c.title = t.status == .succeeded ? "完成" : "失败"
    c.body = t.title + (t.duration.map { "（\(formatDuration($0))）" } ?? "")
    c.sound = .default
    c.userInfo = ["task": t.id.uuidString]
    UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: t.id.uuidString, content: c, trigger: nil))
  }

  // MARK: 保存

  private var tasksFile: URL { URL(fileURLWithPath: Paths.support + "/tasks.json") }

  private func save() {
    try? FileManager.default.createDirectory(atPath: Paths.support, withIntermediateDirectories: true)
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted]
    enc.dateEncodingStrategy = .iso8601
    if let data = try? enc.encode(Array(tasks.prefix(300))) { try? data.write(to: tasksFile, options: .atomic) }
  }

  private func loadTasks() {
    guard let data = try? Data(contentsOf: tasksFile) else { return }
    let dec = JSONDecoder()
    dec.dateDecodingStrategy = .iso8601
    guard var list = try? dec.decode([TaskRecord].self, from: data) else { return }
    for i in list.indices where list[i].status.isActive {
      list[i].status = .interrupted
      list[i].finished = list[i].finished ?? Date()
    }
    tasks = list
  }
}

/// 日志文件：只在主线程写；关掉以后再来的数据直接丢掉（避免写已关闭的文件崩溃）
final class LogSink {
  private let handle: FileHandle?
  private var closed = false
  init(url: URL) { handle = try? FileHandle(forWritingTo: url) }
  func write(_ d: Data) {
    guard !closed else { return }
    try? handle?.write(contentsOf: d)
  }
  func close() {
    guard !closed else { return }
    closed = true
    try? handle?.close()
  }
}
