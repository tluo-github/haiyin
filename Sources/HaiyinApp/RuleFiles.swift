import HaiyinCore
import Foundation

/// 动态守则文档：解除 v1 写死 3 个文件的限制。
/// - T81 起守则属于用户配置数据，统一存放在 `~/Documents/海印/config/rules/`（`HaiyinPaths.rulesDir`）：
///   内置 `BRAIN.md`、`WORKER.md`、`QA.md` 放在根下，用户新建的自定义 `.md` 同在其下（支持子目录），
///   也可在角色预设里直接引用本地工作区里现成的 `.md` 文件。
struct RuleDoc: Identifiable, Hashable, Codable {
  /// 规范引用标识：位于 `~/Documents/海印/config/rules/` 内时为相对路径（如 "BRAIN.md"、"关于我.md"、"专题/对账口径.md"）；
  /// 外部文件为绝对/波浪号路径（如 "~/Documents/司库日常/对账口径.md"）。
  var id: String

  static let brain = RuleDoc(id: "BRAIN.md")
  static let worker = RuleDoc(id: "WORKER.md")
  static let qa = RuleDoc(id: "QA.md")

  static let builtInOrder: [String] = ["BRAIN.md", "WORKER.md", "QA.md"]
  static let protectedIds: [String] = ["BRAIN.md", "WORKER.md"]

  /// 把守则引用归一到 `~/Documents/海印/config/rules/` 下的相对路径
  static func normalizeId(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    let expanded = Paths.expand(trimmed)
    let rulesPrefix = HaiyinPaths.rulesDir + "/"
    if expanded.hasPrefix(rulesPrefix) {
      return String(expanded.dropFirst(rulesPrefix.count))
    }
    return trimmed
  }

  var isBuiltIn: Bool {
    Self.builtInOrder.contains(id)
  }

  var isProtected: Bool {
    Self.protectedIds.contains(id)
  }

  var isExternal: Bool {
    id.hasPrefix("/") || id.hasPrefix("~")
  }

  var fileName: String {
    URL(fileURLWithPath: path).lastPathComponent
  }

  var title: String {
    switch id {
    case "BRAIN.md": return "大脑守则"
    case "WORKER.md": return "工人守则"
    case "QA.md": return "验收员守则"
    default:
      return URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
    }
  }

  var icon: String {
    switch id {
    case "BRAIN.md": return "brain.head.profile"
    case "WORKER.md": return "hammer"
    case "QA.md": return "checkmark.seal"
    default: return isExternal ? "link" : "doc.plaintext"
    }
  }

  var summary: String {
    switch id {
    case "BRAIN.md": return "新建大脑会话时自动注入"
    case "WORKER.md": return "新建工人会话时自动注入"
    case "QA.md": return "验收员会话开场守则，只验不改并出具验收单"
    default:
      return isExternal
        ? "引用本地外部 Markdown 文件（只读挂载）"
        : "自定义守则 / 背景资料（保存在 \(Paths.pretty(AgentPaths.rulesDir))/）"
    }
  }

  /// 磁盘上的绝对路径（唯一数据源）
  var path: String {
    path(in: AgentPaths.rulesDir)
  }

  func path(in rulesDir: String) -> String {
    if isExternal {
      return Paths.expand(id)
    }
    let clean = id.hasPrefix("/") ? String(id.dropFirst()) : id
    return rulesDir + "/" + clean
  }

  /// 给 shell / 提示语用的简洁路径
  var tildePath: String {
    Paths.pretty(path)
  }

  static func docs(for role: AgentRole) -> [RuleDoc] {
    switch role {
    case .brain: [.brain]
    case .worker: [.worker]
    case .qa: [.qa]
    case .none: []
    default:
      (RoleStore.get(id: role.rawValue)?.ruleFiles ?? []).map { RuleDoc(id: RuleDoc.normalizeId($0)) }
    }
  }

  struct Snapshot: Equatable {
    var text: String
    var exists: Bool
    var modifiedAt: Date?
  }

  static func load(_ doc: RuleDoc) -> Snapshot {
    let fm = FileManager.default
    guard fm.fileExists(atPath: doc.path) else {
      return Snapshot(text: "", exists: false, modifiedAt: nil)
    }
    let text = (try? String(contentsOfFile: doc.path, encoding: .utf8)) ?? ""
    let attrs = try? fm.attributesOfItem(atPath: doc.path)
    let mod = attrs?[.modificationDate] as? Date
    return Snapshot(text: text, exists: true, modifiedAt: mod)
  }

  static func save(_ text: String, to doc: RuleDoc, in rulesDir: String = AgentPaths.rulesDir) throws {
    let url = URL(fileURLWithPath: doc.path(in: rulesDir))
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url, options: .atomic)
  }
}

/// 动态守则文档库：扫描 `~/Documents/海印/config/rules/`（含子目录）下的全部 `.md`。
@Observable final class RuleStore {
  static let shared = RuleStore()
  static var rulesDir: String { AgentPaths.rulesDir }

  private let customRulesDir: String?
  private let customMultiAgentCollab: Bool?
  private var activeRulesDir: String { customRulesDir ?? AgentPaths.rulesDir }
  private var isMultiAgentCollab: Bool { customMultiAgentCollab ?? ConfigStore.shared.config.multiAgentCollab }

  var docs: [RuleDoc] = []

  init(baseDir: String? = nil, multiAgentCollab: Bool? = nil) {
    self.customRulesDir = baseDir
    self.customMultiAgentCollab = multiAgentCollab
    RuleTemplates.ensureDefaults(in: baseDir ?? AgentPaths.rulesDir)
    reload()
  }

  func reload() {
    let fm = FileManager.default
    var found: [RuleDoc] = []
    var seen = Set<String>()

    func appendUnique(_ doc: RuleDoc) {
      guard !seen.contains(doc.id) else { return }
      seen.insert(doc.id)
      found.append(doc)
    }

    // 1. 内置角色守则：BRAIN.md / WORKER.md 在文件存在或多 AI 协作模式下固定排在最前面；QA.md 仅在文件存在时显示
    let hasAnyProtected = RuleDoc.protectedIds.contains { fm.fileExists(atPath: activeRulesDir + "/" + $0) }
    for name in RuleDoc.builtInOrder {
      if RuleDoc.protectedIds.contains(name) {
        if hasAnyProtected || isMultiAgentCollab {
          appendUnique(RuleDoc(id: name))
        }
      } else if fm.fileExists(atPath: activeRulesDir + "/" + name) {
        appendUnique(RuleDoc(id: name))
      }
    }

    // 2. 扫描守则目录及其子目录下的其他 .md（跳过隐藏项，以及根目录的 README.md / ASSISTANT.md / COMMON.md）
    var discovered: [String] = []
    func scan(dir: String, prefix: String) {
      guard let items = try? fm.contentsOfDirectory(atPath: dir) else { return }
      for name in items.sorted() {
        if name.hasPrefix(".") { continue }
        let full = dir + "/" + name
        let rel = prefix.isEmpty ? name : (prefix + "/" + name)
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: full, isDirectory: &isDir) else { continue }
        if isDir.boolValue {
          scan(dir: full, prefix: rel)
        } else if name.lowercased().hasSuffix(".md") {
          let lower = name.lowercased()
          if prefix.isEmpty && (lower == "readme.md" || lower == "assistant.md" || lower == "common.md") {
            continue
          }
          discovered.append(rel)
        }
      }
    }
    scan(dir: activeRulesDir, prefix: "")
    for rel in discovered.sorted() {
      appendUnique(RuleDoc(id: rel))
    }

    docs = found
  }

  /// 在 `~/Documents/海印/config/rules/` 下新建自定义守则文档
  @discardableResult
  func create(title rawTitle: String, initialContent: String = "") throws -> RuleDoc {
    let clean = HaiyinPaths.sanitizeFileName(rawTitle)
    let fileName = clean.lowercased().hasSuffix(".md") ? clean : "\(clean).md"
    let doc = RuleDoc(id: fileName)
    let body = initialContent.isEmpty ? "# \(doc.title)\n\n" : initialContent
    try RuleDoc.save(body, to: doc, in: activeRulesDir)
    reload()
    return doc
  }

  /// 删除守则文件（保护根目录 BRAIN.md / WORKER.md 及外部引用不被误删）
  func delete(_ doc: RuleDoc) throws {
    guard !doc.isProtected && !doc.isExternal else { return }
    let fm = FileManager.default
    let targetPath = doc.path(in: activeRulesDir)
    if fm.fileExists(atPath: targetPath) {
      try fm.removeItem(atPath: targetPath)
    }
    reload()
  }
}
