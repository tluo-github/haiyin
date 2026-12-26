import AccountCore
import HaiyinCore
import Foundation

/// 技能页卡片分组概要（~/Documents/海印/config/cards/<分组名>/*.json）
struct ActionPackInfo: Identifiable, Hashable {
  var name: String
  var path: String
  var actionCount: Int
  var enabled: Bool
  var id: String { name }
}

/// 海印 全局配置（~/.haiyin/config.json），彻底脱离源码仓库路径。
struct HaiyinConfig: Codable, Equatable {
  var workspaces: [HaiyinProject] = []
  var enabledPacks: [String] = ["通用"]
  var defaultTool: String = "claude"
  var multiAgentCollab: Bool = false
  var chatRateLimitWindowSeconds: Int = 60
  var chatRateLimitMaxMessages: Int = 4
  var showUsageInSidebar: Bool = false
  var onlyShowConfiguredWorkspaces: Bool = true
  var onboardingCompleted: Bool = false
  /// 海印截图快捷键（`ctrl+cmd+a` 写法）；截图常驻进程读并监视这个字段，改了当场换键
  var shotHotkey: String = "ctrl+cmd+a"
  /// 站长在「海印助手」里手动移除的项目（只是不显示，项目文件一个不碰；设置里可恢复，12-14）
  var hiddenProjects: [String] = []
  /// 是否用 AI CLI hooks 实时判状态与绑分屏（默认开启；启动时自动补装缺的 hooks，T79）
  var useHooksForStatus: Bool = true
  /// 被用户隐藏的内置卡片 ID（如 `builtin/create-skill`，可隐藏不可删，随时可恢复）
  var hiddenBuiltinCards: [String] = []
  /// 会话页左栏常驻的工作区名（有过会话就记住，删工作区 / 隐藏 / 手动移出时去掉）
  var sidebarProjects: [String] = []
  /// 会话页左栏工作区手工顺序（空数组表示按显示名字母/拼音顺序）
  var sidebarOrder: [String] = []
  /// 「设置 → 权限」里停用的 AI 工具 id（claude / codex / agy / opencode）：全 App 不再出现，CLI 不查额度、不启动（T160）
  var disabledTools: [String] = []

  enum CodingKeys: String, CodingKey {
    case workspaces, enabledPacks, defaultTool, multiAgentCollab
    case chatRateLimitWindowSeconds, chatRateLimitMaxMessages
    case showUsageInSidebar, onlyShowConfiguredWorkspaces, onboardingCompleted
    case shotHotkey, hiddenProjects, useHooksForStatus, hiddenBuiltinCards
    case sidebarProjects, sidebarOrder, disabledTools
  }

  init(
    workspaces: [HaiyinProject] = [],
    enabledPacks: [String] = ["通用"],
    defaultTool: String = "claude",
    multiAgentCollab: Bool = false,
    chatRateLimitWindowSeconds: Int = 60,
    chatRateLimitMaxMessages: Int = 4,
    showUsageInSidebar: Bool = false,
    onlyShowConfiguredWorkspaces: Bool = true,
    onboardingCompleted: Bool = false
  ) {
    self.workspaces = workspaces
    self.enabledPacks = enabledPacks
    self.defaultTool = defaultTool
    self.multiAgentCollab = multiAgentCollab
    self.chatRateLimitWindowSeconds = max(1, chatRateLimitWindowSeconds)
    self.chatRateLimitMaxMessages = max(1, chatRateLimitMaxMessages)
    self.showUsageInSidebar = showUsageInSidebar
    self.onlyShowConfiguredWorkspaces = onlyShowConfiguredWorkspaces
    self.onboardingCompleted = onboardingCompleted
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    workspaces = (try? c.decode([HaiyinProject].self, forKey: .workspaces)) ?? []
    enabledPacks = (try? c.decode([String].self, forKey: .enabledPacks)) ?? ["通用"]
    defaultTool = (try? c.decode(String.self, forKey: .defaultTool)) ?? "claude"
    multiAgentCollab = (try? c.decode(Bool.self, forKey: .multiAgentCollab)) ?? false
    chatRateLimitWindowSeconds = max(1, (try? c.decode(Int.self, forKey: .chatRateLimitWindowSeconds)) ?? 60)
    chatRateLimitMaxMessages = max(1, (try? c.decode(Int.self, forKey: .chatRateLimitMaxMessages)) ?? 4)
    showUsageInSidebar = (try? c.decode(Bool.self, forKey: .showUsageInSidebar)) ?? false
    onlyShowConfiguredWorkspaces = (try? c.decode(Bool.self, forKey: .onlyShowConfiguredWorkspaces)) ?? true
    onboardingCompleted = (try? c.decode(Bool.self, forKey: .onboardingCompleted)) ?? false
    shotHotkey = (try? c.decode(String.self, forKey: .shotHotkey)) ?? "ctrl+cmd+a"
    hiddenProjects = (try? c.decode([String].self, forKey: .hiddenProjects)) ?? []
    useHooksForStatus = (try? c.decode(Bool.self, forKey: .useHooksForStatus)) ?? true
    hiddenBuiltinCards = (try? c.decode([String].self, forKey: .hiddenBuiltinCards)) ?? []
    sidebarProjects = (try? c.decode([String].self, forKey: .sidebarProjects)) ?? []
    sidebarOrder = (try? c.decode([String].self, forKey: .sidebarOrder)) ?? []
    disabledTools = (try? c.decode([String].self, forKey: .disabledTools)) ?? []
  }
}

extension HaiyinConfig {
  func isToolDisabled(_ id: String) -> Bool { disabledTools.contains(id) }

  /// 开关某个工具（去重、保持顺序稳定）
  mutating func setTool(_ id: String, disabled: Bool) {
    disabledTools.removeAll { $0 == id }
    if disabled { disabledTools.append(id) }
    disabledTools.sort()
  }
}

extension HaiyinConfig {
  /// 项目的中文名：按工作区名字或文件夹名匹配（项目名一般就是仓库文件夹名），没设就是 nil
  func projectDisplayName(_ name: String) -> String? {
    guard !name.isEmpty else { return nil }
    for ws in workspaces {
      guard let zh = ws.displayName?.trimmingCharacters(in: .whitespacesAndNewlines), !zh.isEmpty else { continue }
      if ws.name == name || URL(fileURLWithPath: ws.fullPath).lastPathComponent == name { return zh }
    }
    return nil
  }

  /// 界面上显示的项目名：设了中文名就只显示中文名（如「海印」，站长 12-14 改定），没设就原样
  func projectLabel(_ name: String) -> String {
    projectDisplayName(name) ?? name
  }

  /// 带项目前缀的成员显示名（T107）：`<项目中文名> · <成员显示名>`。
  /// 项目中文名取工作区 `displayName`（没有就用项目名）；成员没有项目（nil / 空 / 「其他」/ 站长 / system）时不加前缀。
  func memberDisplayName(_ name: String, project: String?) -> String {
    let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
    let low = trimmedName.lowercased()
    guard !trimmedName.isEmpty,
          low != "system", low != "user", low != "站长",
          let rawProject = project?.trimmingCharacters(in: .whitespacesAndNewlines),
          !rawProject.isEmpty,
          rawProject != ChatStore.otherProjectName else {
      return name
    }
    let proj = projectLabel(rawProject)
    guard !proj.isEmpty else { return name }
    if trimmedName == proj || trimmedName.hasPrefix("\(proj) · ") {
      return trimmedName
    }
    return "\(proj) · \(trimmedName)"
  }
}

/// 视图里取项目显示名的捷径（读 ConfigStore，改了中文名界面跟着刷新）
enum ProjectLabel {
  static func text(_ name: String) -> String { ConfigStore.shared.config.projectLabel(name) }
}

/// 视图里取「项目 · 成员」统一显示名的捷径（读 ConfigStore，改了中文名界面跟着刷新）
enum MemberLabel {
  static func text(_ name: String, project: String?) -> String {
    ConfigStore.shared.config.memberDisplayName(name, project: project)
  }
}

/// 全局配置仓库：负责 `~/.haiyin/config.json` 与 `~/Documents/海印/config/cards/`，并一次性平滑迁入旧配置。
@Observable final class ConfigStore {
  static let shared = ConfigStore()
  static var filePath: String { HaiyinPaths.configFile }
  static var cardsDir: String { CardStore.effectiveCardsDir() }
  static var packsDir: String { cardsDir }

  var config: HaiyinConfig = HaiyinConfig()
  var packs: [ActionPackInfo] = []
  /// 隔离预览专用内存覆盖：设置后在 `reload()` 时自动保持该布局模式，绝不写盘污染 ~/.haiyin/config.json
  @ObservationIgnored var previewMultiAgentCollabOverride: Bool? = nil

  let firstLaunch = !FileManager.default.fileExists(atPath: ConfigStore.filePath)

  init() {
    ensureBootstrapped()
    reload()
  }

  func reload() {
    let fm = FileManager.default
    if let data = fm.contents(atPath: Self.filePath),
       let decoded = try? JSONDecoder().decode(HaiyinConfig.self, from: data) {
      config = decoded
    }
    if let raw = UserDefaults.standard.string(forKey: "previewMultiCollab") {
      config.multiAgentCollab = (raw.lowercased() == "yes" || raw == "1" || raw.lowercased() == "true")
    }
    if let override = previewMultiAgentCollabOverride {
      config.multiAgentCollab = override
    }
    reloadPacksList()
  }

  func save() {
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    guard let data = try? enc.encode(config) else { return }
    try? HaiyinPaths.atomicWrite(data, to: Self.filePath)
    reloadPacksList()
  }

  func reloadPacksList() {
    let fm = FileManager.default
    if NSClassFromString("XCTestCase") == nil {
      try? HaiyinPaths.ensureDir(Self.packsDir)
    }
    let names = ((try? fm.contentsOfDirectory(atPath: Self.packsDir)) ?? [])
      .filter { !$0.hasPrefix(".") }
      .filter { name in
        var isDir: ObjCBool = false
        return fm.fileExists(atPath: Self.packsDir + "/" + name, isDirectory: &isDir) && isDir.boolValue
      }
      .sorted { a, b in
        if a == "通用" { return true }
        if b == "通用" { return false }
        return a < b
      }

    packs = names.map { name in
      let dir = Self.packsDir + "/" + name
      let count = ((try? fm.contentsOfDirectory(atPath: dir)) ?? []).filter { $0.hasSuffix(".json") }.count
      return ActionPackInfo(
        name: name,
        path: dir,
        actionCount: count,
        enabled: config.enabledPacks.contains(name)
      )
    }
  }

  // MARK: - 工作区增删改

  func addWorkspace(_ project: HaiyinProject, showInSidebar: Bool = false) {
    let norm = Paths.expand(project.path)
    if let idx = config.workspaces.firstIndex(where: { Paths.expand($0.path) == norm }) {
      config.workspaces[idx] = project
    } else {
      config.workspaces.append(project)
    }
    if showInSidebar, !project.name.isEmpty {
      config.hiddenProjects.removeAll { $0 == project.name }
      if !config.sidebarProjects.contains(project.name) {
        config.sidebarProjects.append(project.name)
      }
    }
    save()
  }

  func updateWorkspace(at index: Int, _ project: HaiyinProject) {
    guard config.workspaces.indices.contains(index) else { return }
    config.workspaces[index] = project
    save()
  }

  func removeWorkspace(path: String) {
    let norm = Paths.expand(path)
    let removedNames = Set(config.workspaces.filter { Paths.expand($0.path) == norm }.map(\.name))
    config.workspaces.removeAll { Paths.expand($0.path) == norm }
    if !removedNames.isEmpty {
      config.sidebarProjects.removeAll { removedNames.contains($0) }
      config.sidebarOrder.removeAll { removedNames.contains($0) }
    }
    save()
  }

  /// 在会话页左栏隐藏工作区：只记名字、不再显示，不删文件、不关会话
  func hideProject(_ name: String) {
    guard !name.isEmpty else { return }
    var changed = false
    if !config.hiddenProjects.contains(name) {
      config.hiddenProjects.append(name)
      changed = true
    }
    let beforeProjects = config.sidebarProjects
    let beforeOrder = config.sidebarOrder
    config.sidebarProjects.removeAll { $0 == name }
    config.sidebarOrder.removeAll { $0 == name }
    if changed || config.sidebarProjects != beforeProjects || config.sidebarOrder != beforeOrder {
      save()
    }
  }

  /// 记录会话页左栏出现过会话的工作区（只追加新名字，有变化才保存）
  func rememberSidebarProjects(_ names: [String]) {
    let hidden = Set(config.hiddenProjects)
    var changed = false
    for name in names where !name.isEmpty && !hidden.contains(name) && !config.sidebarProjects.contains(name) {
      config.sidebarProjects.append(name)
      changed = true
    }
    if changed { save() }
  }

  /// 保存会话页左栏工作区的手工顺序（传空数组表示恢复字母顺序）
  func setSidebarOrder(_ order: [String]) {
    guard config.sidebarOrder != order else { return }
    config.sidebarOrder = order
    save()
  }

  /// 取消隐藏；已配置的工作区同时放回左栏常驻列表（没有会话也能看到）
  func unhideProject(_ name: String) {
    config.hiddenProjects.removeAll { $0 == name }
    if config.workspaces.contains(where: { $0.name == name }), !config.sidebarProjects.contains(name) {
      config.sidebarProjects.append(name)
    }
    save()
  }

  /// 隐藏内置卡片（不删除，随时可恢复）
  func hideBuiltinCard(_ id: String) {
    guard !id.isEmpty, !config.hiddenBuiltinCards.contains(id) else { return }
    config.hiddenBuiltinCards.append(id)
    save()
  }

  func restoreAllHiddenBuiltinCards() {
    guard !config.hiddenBuiltinCards.isEmpty else { return }
    config.hiddenBuiltinCards.removeAll()
    save()
  }

  // MARK: - 动作包管理（不设任何动作与文件类型限制）

  func setPack(_ name: String, enabled: Bool) {
    if enabled {
      if !config.enabledPacks.contains(name) { config.enabledPacks.append(name) }
    } else {
      config.enabledPacks.removeAll { $0 == name }
    }
    save()
  }

  @discardableResult
  func createPack(named rawName: String) throws -> String {
    let name = HaiyinPaths.sanitizeFileName(rawName)
    let dir = Self.packsDir + "/" + name
    try HaiyinPaths.ensureDir(dir)
    if !config.enabledPacks.contains(name) {
      config.enabledPacks.append(name)
    }
    save()
    return dir
  }

  func importActionJSON(from filePath: String, intoPack packName: String) throws {
    let dir = Self.packsDir + "/" + HaiyinPaths.sanitizeFileName(packName)
    try HaiyinPaths.ensureDir(dir)
    let src = URL(fileURLWithPath: filePath)
    let data = try Data(contentsOf: src)
    // 校验合法动作 JSON
    _ = try JSONDecoder().decode(HaiyinAction.self, from: data)
    let dst = URL(fileURLWithPath: dir).appendingPathComponent(src.lastPathComponent)
    try data.write(to: dst, options: .atomic)
    if !config.enabledPacks.contains(packName) {
      config.enabledPacks.append(packName)
    }
    save()
  }

  // MARK: - 首次引导与默认配置

  private func ensureBootstrapped() {
    let fm = FileManager.default
    // 单测与隔离预览绝不碰真实目录
    if NSClassFromString("XCTestCase") != nil
      || ProcessInfo.processInfo.environment["HAIYIN_PREVIEW_CMD_FILE"] != nil {
      return
    }
    try? HaiyinPaths.ensureDir(Self.cardsDir)
    ensureGeneralPackSeeded()
    RuleTemplates.ensureDefaults()

    guard !fm.fileExists(atPath: Self.filePath) else { return }

    let hasCollab = fm.fileExists(atPath: HaiyinPaths.membersFile)
      || ((try? HaiyinDatabase.shared().hasAnyMembers()) == true)
      || fm.fileExists(atPath: HaiyinPaths.ruleFile("BRAIN.md"))

    let installed = AccountManager.installedTools().map(\.rawValue)
    let defaultTool = installed.first ?? "claude"

    let initial = HaiyinConfig(
      workspaces: [],
      enabledPacks: ["通用"],
      defaultTool: defaultTool,
      multiAgentCollab: hasCollab,
      showUsageInSidebar: false,
      onboardingCompleted: hasCollab
    )

    config = initial
    save()
  }

  /// 「通用」动作包：不加任何限制（接受任意文件或直接打开，用户可随时自由增删改）
  private func ensureGeneralPackSeeded() {
    let fm = FileManager.default
    let dir = Self.packsDir + "/通用"
    guard !fm.fileExists(atPath: dir) else { return }
    try? HaiyinPaths.ensureDir(dir)

    let sample = """
    {
      "name": "交给 AI 处理",
      "group": "通用",
      "icon": "sparkles",
      "color": "indigo",
      "summary": "拖入任意文件或文件夹，直接说一句要做什么，立即启动 AI 处理（不限文件类型）",
      "accept": ["*"],
      "filesOptional": true,
      "cwd": "~",
      "command": "",
      "ai": true,
      "inputLabel": "想让 AI 做什么",
      "promptPlaceholder": "输入一句话，例如「帮我核对这份表格」或「总结关键结论」，按回车立刻开始",
      "quickPrompts": [
        "帮我梳理这份文件的核心要点",
        "检查其中的数据异常或遗漏项",
        "整理成一页简洁的中文汇报"
      ]
    }
    """
    try? Data(sample.utf8).write(to: URL(fileURLWithPath: dir + "/10-ai-anything.json"), options: .atomic)
  }
}
