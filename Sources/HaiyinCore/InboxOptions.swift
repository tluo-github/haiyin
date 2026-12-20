import Foundation

public struct InboxOptions {
  public enum Pick { case never, new, always }
  // T59：默认弹面板。T71 起：面板最上面列微信流工作区已有会话（可选接续或开新会话），--pick new 命中群记忆可自动接续。
  public static let usage = "haiyin inbox --source <来源> --chat <群名或聊天人> [--agent <claude|codex|agy|opencode>] [--skill <id>] [--pick [new]] [--json] [--meta <manifest.json>] -- <文件1> [文件2 ...]"
  public static let agents = ["claude", "codex", "agy", "opencode"]
  public let source, chat: String
  public let agent, skill, meta: String?
  public let files: [String]
  public var pick: Pick = .never
  public var json = false

  public init(_ args: [String]) throws {
    var rest = args[...]
    var seen = Set<String>()
    var values = [String: String]()
    while let key = rest.first, key != "--" {
      rest.removeFirst()
      guard seen.insert(key).inserted else { throw HaiyinError.invalidArgument("重复参数：\(key)") }
      switch key {
      case "--json": json = true
      case "--pick":
        pick = .always
        if rest.first == "new" { pick = .new; rest.removeFirst() }
      case "--source", "--chat", "--agent", "--skill", "--meta":
        guard let value = rest.popFirst(), !value.hasPrefix("--"),
              !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
          throw HaiyinError.invalidArgument("\(key) 缺少值")
        }
        values[key] = value
      default: throw HaiyinError.invalidArgument("未知参数：\(key)\n\(Self.usage)")
      }
    }
    guard rest.popFirst() == "--", !rest.isEmpty,
          let source = values["--source"], let chat = values["--chat"],
          values["--agent"].map(Self.agents.contains) ?? true else {
      throw HaiyinError.invalidArgument("请检查来源、聊天名、工具和文件列表。用法：\(Self.usage)")
    }
    self.source = source
    self.chat = chat
    agent = values["--agent"]
    skill = values["--skill"]
    meta = values["--meta"]
    files = Array(rest)
  }
}

/// `haiyin _inbox-pick` 的参数（收件面板点「打开会话」后由 App 调用）：
/// `<编号> <技能，空串 = AI 自选> [--agent <工具>] [--account <档案名>] [--model <模型>] [--continue <成员ID>] [--conversation <会话ID>]`
public struct InboxPickArgs: Equatable {
  public static let flags = ["--agent", "--account", "--model", "--continue", "--conversation"]
  public let id: UUID
  /// 技能或卡片选择，空串 = AI 自选
  public let picked: String
  public let agent, account, model, previous, conversationId: String?

  public init(_ args: [String]) throws {
    guard args.count >= 2, args.count % 2 == 0, let id = UUID(uuidString: args[0]) else {
      throw HaiyinError.invalidArgument("缺少收件编号或选择")
    }
    var picks = [String: String]()
    for pair in stride(from: 2, to: args.count, by: 2) {
      guard Self.flags.contains(args[pair]) else {
        throw HaiyinError.invalidArgument("未知参数：\(args[pair])")
      }
      picks[args[pair]] = args[pair + 1]
    }
    if let agent = picks["--agent"], !InboxOptions.agents.contains(agent) {
      throw HaiyinError.invalidArgument("无法识别收件工具：\(agent)")
    }
    func value(_ key: String) -> String? {
      picks[key].flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
    }
    self.id = id
    picked = args[1]
    agent = picks["--agent"]
    account = value("--account")
    model = value("--model")
    previous = value("--continue")
    conversationId = value("--conversation")
  }

  /// 交给 `HaiyinCLI.launch` 的 values：成员 ID、标签名，有账号带 `--account`、有模型带 `--model`
  public static func launchValues(member: String, title: String, account: String?, model: String?) -> [String: String] {
    var values = ["--id": member, "--name": title.components(separatedBy: .newlines).joined(separator: " ")]
    if let account, !account.isEmpty { values["--account"] = account }
    if let model, !model.isEmpty { values["--model"] = model }
    return values
  }
}

public struct InboxResolver {
  public let skill: String?
  public let card: HaiyinAction?
  public let skillSource: String?
  public let workspace: String?
  public var warnings = [String]()
  public var pending: Bool { skillSource == nil }

  public init(continuing memory: InboxMemory?, workspace: String) {
    let remembered = memory?.skill ?? ""
    skill = remembered.isEmpty ? nil : remembered
    card = nil
    skillSource = memory != nil ? "memory" : "continue"
    self.workspace = workspace
  }

  public init(continuing memory: InboxMemory, session: InboxSession) {
    self.init(continuing: memory, workspace: session.workspace)
  }

  public static func installed(_ agent: String, env: [String: String] = ProcessInfo.processInfo.environment) -> [SkillLinks.SkillLinkStatus] {
    SkillLinks.list(env: env).filter { $0.skillFileExists && (agent == "claude" ? $0.claudeLinked : agent == "opencode" ? $0.openCodeLinked : $0.agentsLinked) }
  }

  /// 收件面板「开新会话」里可选的 AI 卡片列表（按启用分组加载，过滤出接受当前收件文件的 AI 卡片）
  public static func availableCards(
    for files: [String],
    memorySkill: String? = nil,
    cardsDir: String? = nil,
    enabledPacks: [String]? = CardStore.enabledPacksFromConfig(),
    env: [String: String] = ProcessInfo.processInfo.environment
  ) -> [HaiyinAction] {
    let all = CardStore.loadAll(cardsDir: cardsDir, enabledPacks: enabledPacks, env: env).cards
    return all.filter { card in
      guard card.isAI, !card.isBuiltin else { return false }
      if let mem = memorySkill, CardStore.inboxSelection(forCardID: card.id) == mem {
        return true
      }
      return card.matchesInboxFiles(files)
    }
  }

  public init(specified: String?, pick: InboxOptions.Pick, picked: String? = nil,
              memory: InboxMemory?, skills: [SkillLinks.SkillLinkStatus],
              cards: [HaiyinAction] = [], materialDirectory: String) throws {
    func findCard(_ rawSelection: String?) -> HaiyinAction? {
      guard let rawSelection, let cardID = CardStore.parseInboxCardID(rawSelection) else { return nil }
      return cards.first { $0.id == cardID }
    }
    func directory(_ raw: String) -> String? {
      let path = HaiyinPaths.expand(raw)
      var dir: ObjCBool = false
      guard path.hasPrefix("/"), FileManager.default.fileExists(atPath: path, isDirectory: &dir),
            dir.boolValue else { return nil }
      return (path as NSString).standardizingPath
    }

    let rememberedCard = findCard(memory?.skill)
    let rememberedSkill = skills.first { $0.name == memory?.skill }
    let hasRemembered = rememberedCard != nil || rememberedSkill != nil

    if let id = specified ?? picked {
      if id.isEmpty {
        skill = nil
        card = nil
        skillSource = specified != nil ? "specified" : "auto"
      } else if let matchedCard = findCard(id) {
        skill = CardStore.inboxSelection(forCardID: matchedCard.id)
        card = matchedCard
        skillSource = specified != nil ? "specified" : "picked"
      } else if CardStore.parseInboxCardID(id) != nil {
        throw HaiyinError.invalidArgument("找不到收件所选卡片「\(id)」")
      } else {
        guard skills.contains(where: { $0.name == id }) else {
          throw HaiyinError.invalidArgument("当前工具没有安装技能「\(id)」")
        }
        skill = id
        card = nil
        skillSource = specified != nil ? "specified" : "picked"
      }
    } else if pick == .always || (pick == .new && !hasRemembered) {
      skill = nil
      card = nil
      skillSource = nil
      workspace = nil
      return
    } else if let rememberedCard {
      skill = CardStore.inboxSelection(forCardID: rememberedCard.id)
      card = rememberedCard
      skillSource = "memory"
    } else {
      skill = rememberedSkill?.name
      card = nil
      skillSource = skill == nil ? "auto" : "memory"
      if memory?.skill.isEmpty == false && skill == nil { warnings.append("记住的技能或卡片已不可用，改由 AI 自选") }
    }

    if let chosenCard = card {
      // 卡片引用了技能但当前工具未软链时给提示，不阻断启动
      let installedNames = Set(skills.map(\.name))
      let missing = chosenCard.normalizedSkills.filter { !installedNames.contains($0) }
      if !missing.isEmpty {
        warnings.append("卡片引用的技能未在当前工具里安装：\(missing.joined(separator: "、"))")
      }
      // 卡片没写 cwd 或写 "~" 时，默认在收件材料目录启动，便于续办查找
      let rawCwd = chosenCard.cwd?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      if !rawCwd.isEmpty, rawCwd != "~", let path = directory(rawCwd) {
        workspace = path
      } else {
        workspace = materialDirectory
        if !rawCwd.isEmpty, rawCwd != "~" {
          warnings.append("卡片工作目录「\(rawCwd)」不可用，已改用 \(materialDirectory)")
        }
      }
      return
    }

    let selected = skill
    let declared = skills.first { $0.name == selected }?.workspace
    if let declared, let path = directory(declared) {
      workspace = path
    } else {
      workspace = materialDirectory
      if let declared { warnings.append("工作目录「\(declared)」不可用，已改用 \(materialDirectory)") }
    }
  }
}
