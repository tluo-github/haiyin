import AccountCore
import HaiyinCore
import Foundation

/// 海印 统一命令行引擎：
/// - 协作与群聊线（HaiyinCore）：who / group / say / read / log / focus / watch
/// - 多账号、额度与代理线（AccountCore，吸收自 clix）：claude / codex / agy / account / usage / proxy
enum HaiyinCLI {

  static func run(_ rawArgs: [String]) -> Int32 {
    let args = Array(rawArgs.dropFirst())
    if let intercepted = HaiyinHelp.intercept(args) {
      switch intercepted {
      case .print(let text):
        print(text)
        return 0
      case .unknownCommand(let cmd):
        printErr("未知命令：\(cmd)\n运行 haiyin -h 查看全部命令。")
        return 1
      }
    }

    let cmd = args[0]
    let rest = Array(args.dropFirst())

    do {
      switch cmd {
      case "who":
        try handleWho(rest)
      case "group":
        try handleGroup(rest)
      case "ask":
        try handleAsk(rest)
      case "say":
        try handleSay(rest)
      case "send":
        try handleSend(rest)
      case "read":
        try handleRead(rest)
      case "log":
        try handleLog(rest)
      case "focus":
        try handleFocus(rest)
      case "tab":
        try handleTab(rest)
      case "host":
        return HostCommand.run(rest)
      case "member":
        try handleMember(rest)
      case "role":
        try handleRole(rest)
      case "db":
        try handleDb(rest)
      case "watch":
        try handleWatch(rest)
      case "mq":
        return MQCommand.run(rest)
      case "skill":
        return try handleSkill(rest)
      case "hook":
        return HookCommand.run(rest)
      case "inbox", "_inbox-pick":
        return InboxCommand.run(rest, resume: cmd == "_inbox-pick")
      case "start":
        try handleStart(rest)
      case "worktree", "wt":
        try handleWorktree(rest)
      // 多账号启动与管理（AccountCore）
      case "claude":
        try ClaudeAccounts.launch(rest)
      case "codex":
        try CodexAccounts.launch(rest)
      case "agy":
        try AgyAccounts.launch(rest)
      case "account":
        try handleAccount(rest)
      case "usage":
        try handleUsage(rest)
      case "quota":
        return QuotaCommand.run(rest)
      case "serve":
        return ServeCommand.run(rest)
      case "proxy":
        try handleProxy(rest)
      // 海印截图：常驻进程 / 开机自启走 ShotCommand，--app / --screen / --sim 转给 ShotAICommand
      case "shot":
        return ShotCommand.run(rest)
      case "_agy-watch-save":
        return AgyAccounts.watchSave(rest)
      default:
        printErr("未知命令：\(cmd)\n运行 haiyin -h 查看全部命令。")
        return 1
      }
      return 0
    } catch let err as AccountError {
      printErr("haiyin: \(err.description)")
      return 1
    } catch let err as HaiyinError {
      printErr(err.localizedDescription)
      switch err {
      case .itermNotRunning: return 4
      case .targetWaiting: return 5
      case .waitTimeout: return 6
      case .rateLimitReached: return 2
      default: return 1
      }
    } catch {
      printErr("执行失败：\(error.localizedDescription)")
      return 1
    }
  }

  // MARK: - who

  private static func handleDb(_ args: [String]) throws {
    guard let action = args.first else {
      throw HaiyinError.invalidArgument(HaiyinHelp.detail(for: "db") ?? "haiyin db <export|import>")
    }
    let options = Array(args.dropFirst())
    let paths = options.filter { !$0.hasPrefix("--") }
    guard paths.count == 1 else {
      throw HaiyinError.invalidArgument(HaiyinHelp.detail(for: "db", subcommand: action) ?? HaiyinHelp.detail(for: "db") ?? "")
    }
    switch action {
    case "export":
      guard options.allSatisfy({ $0 == paths[0] || $0 == "--roles-only" }) else {
        throw HaiyinError.invalidArgument(HaiyinHelp.detail(for: "db", subcommand: "export") ?? "")
      }
      let summary = try DataTransfer.export(to: paths[0], rolesOnly: options.contains("--roles-only"))
      print("已导出 \(summary.roleCount) 个角色、\(summary.eventCount) 条事件：\(paths[0])")
    case "import":
      guard options.allSatisfy({ $0 == paths[0] || $0 == "--replace" }) else {
        throw HaiyinError.invalidArgument(HaiyinHelp.detail(for: "db", subcommand: "import") ?? "")
      }
      let summary = try DataTransfer.import(from: paths[0], replaceRoles: options.contains("--replace"))
      print("已导入 \(summary.importedRoleCount) 个角色、\(summary.insertedEventCount) 条新事件。")
    default:
      throw HaiyinError.invalidArgument(HaiyinHelp.detail(for: "db") ?? "haiyin db <export|import>")
    }
  }

  private static func handleWho(_ args: [String]) throws {
    let jsonMode = args.contains("--json")
    let onlineOnly = args.contains("--online")
    let list = try HaiyinCoordinator.who(includeOfflineMembers: !onlineOnly)

    if jsonMode {
      try printJSON(list)
      return
    }

    if list.isEmpty {
      print("当前没有发现任何 AI 分屏或已登记成员。")
      return
    }

    let accounts = AccountManager.listAll()
    let usage = AccountManager.loadCachedUsage()
    let profiles = Dictionary(uniqueKeysWithValues: AccountTool.allCases.map { tool in
      (tool, AccountManager.withCachedIdentity(accounts.profiles(for: tool), usage: usage[tool], allowCachedEmail: true))
    })
    for item in list {
      let coord = item.pane?.coordinate ?? "off"
      let tool = item.tool.rawValue
      let legacyName = item.account.map { "\(item.id) · \($0)" }
      let name = item.name == legacyName ? item.id : item.name
      let stateTag = item.delivered ? "\(item.state.label) · 已交付" : item.state.label
      let path = item.path.isEmpty ? "-" : HaiyinPaths.pretty(item.path)
      var extras: [String] = []
      if item.role != .none { extras.append("身份:\(item.role.label)（\(item.role.rawValue)）") }
      if tool == "codex", LMStudioConfig.parseModelID(item.model) != nil {
        extras.append("账号:LM Studio（本地）")
      } else if let accountTool = AccountTool(rawValue: tool) {
        let choices = profiles[accountTool] ?? []
        let profile = AccountManager.sessionProfile(
          tool: accountTool, account: item.account, paths: [item.sessionFile, item.path].compactMap { $0 },
          profiles: choices, currentAgy: usage[.agy]?.keychainProfile
        )
        let name = profile?.displayName(in: choices) ?? "未登录"
        extras.append("账号:\(name)")
      }
      if let m = item.model, !m.isEmpty { extras.append("模型:\(m)") }
      if item.unrecognized { extras.append("未接入") }
      if let wd = item.waitingDetail, item.state == .waiting { extras.append("等批准:\(wd)") }
      if let ed = item.errorDetail, item.state == .error { extras.append("报错:\(ed)") }
      if !item.groups.isEmpty { extras.append("群:\(item.groups.joined(separator: ","))") }
      let suffix = extras.isEmpty ? "" : " | " + extras.joined(separator: " · ")
      print("\(coord) | \(item.id)（\(name)） | \(tool) | \(stateTag) | \(path)\(suffix)")
    }
  }

  // MARK: - group

  private static func handleGroup(_ args: [String]) throws {
    guard let sub = args.first else {
      throw HaiyinError.invalidArgument("用法：haiyin group <list|delete|export> ...")
    }
    let rest = Array(args.dropFirst())
    let jsonMode = rest.contains("--json")

    switch sub {
    case "list":
      let rooms = ChatStore.listAllRooms()
      if jsonMode {
        try printJSON(rooms)
        return
      }
      let threads = ChatStore.listThreads(rooms: rooms)
      if threads.isEmpty {
        print("还没有群聊记录。")
        return
      }
      for t in threads {
        let kindLabel: String = t.isGlobal ? "AI 群" : (t.isWechatflow ? "微信流" : "归档")
        let last = t.lastMessage.map { "\($0.from): \($0.text)" } ?? "（暂无发言）"
        let legacy = t.legacyRooms.isEmpty ? "" : "（含旧私聊 \(t.legacyRooms.count) 段）"
        print("[\(kindLabel)] \(t.title)\(legacy) | \(t.messageCount) 条 | 成员: \(projectMemberNames(thread: t).joined(separator: "、")) | \(last)")
      }

    case "delete", "rm":
      // T20：删群＝把这个群的全部记录（含并进来的旧私聊）挪进 ~/Documents/海印/.trash/<日期时间>-<群名>/，不硬删
      let parsed = parseOptions(rest, valueFlags: [], boolFlags: ["--json"])
      guard let name = parsed.positionals.first else {
        throw HaiyinError.invalidArgument("用法：haiyin group delete <群名|项目名>")
      }
      guard let thread = ChatStore.findThread(name) else {
        throw HaiyinError.roomNotFound(name)
      }
      let result = try ChatStore.trashThread(thread)
      if jsonMode {
        try printJSON(result)
      } else {
        print("已把群「\(result.title)」移到回收站：\(result.trashDir)")
        print("挪走了 \(result.moved.count) 项（相对 \(HaiyinPaths.documentsDir)/）：")
        for rel in result.moved { print("  - \(rel)") }
        print("要找回：把回收站里的这些按原相对路径挪回 \(HaiyinPaths.documentsDir)/ 即可。")
      }

    case "export":
      let usage = "用法：haiyin group export [群名|项目名|私聊房间名] [--to <目录>] [--json]"
      let parsed = parseOptions(rest, valueFlags: ["--to"], boolFlags: ["--json"])
      let directory = parsed.values["--to"]
      guard parsed.positionals.count <= 1,
            directory.map({ !$0.isEmpty && !$0.hasPrefix("--") }) ?? true else {
        throw HaiyinError.invalidArgument(usage)
      }
      let name = parsed.positionals.first ?? ChatStore.globalRoomName
      guard !name.isEmpty, !name.hasPrefix("--") else {
        throw HaiyinError.invalidArgument(usage)
      }
      let result = try ChatStore.exportMarkdown(name, outputDirectory: directory)
      if parsed.flags.contains("--json") {
        try printJSON(result)
      } else {
        print("已导出 \(result.messageCount) 条消息到 \(result.path)")
      }

    case "pause", "resume", "close":
      throw HaiyinError.invalidArgument("群聊已取消暂停/结束，不再提供 haiyin group \(sub)")

    case "new":
      throw HaiyinError.invalidArgument("已改为全局 AI 群，不再新建群；直接用 haiyin say [@成员] \"<内容>\" 发言即可")

    default:
      throw HaiyinError.invalidArgument("未知 group 子命令：\(sub)（可选 list / delete / export）")
    }
  }

  // MARK: - say

  private static func handleAsk(_ args: [String]) throws {
    let usage = "用法：haiyin ask --project <项目> [--task Tx] [--option 选项]… [--image 路径]… [--multi] 问题，或 ask list / show / close"
    var values: [String: [String]] = [:]
    var flags = Set<String>()
    var words: [String] = []
    var it = args.makeIterator()
    while let arg = it.next() {
      switch arg {
      case "--project", "--task", "--option", "--image", "--note", "--from":
        guard let next = it.next(), !next.hasPrefix("--"),
              !next.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
          throw HaiyinError.invalidArgument("\(arg) 后缺少内容")
        }
        values[arg, default: []].append(next)
      case "--json", "--multi", "--open": flags.insert(arg)
      case "--": words.append(contentsOf: Array(it)); break
      default:
        guard !arg.hasPrefix("--") else { throw HaiyinError.invalidArgument(usage) }
        words.append(arg)
      }
      if arg == "--" { break }
    }
    let project = values["--project"]?.last
    let json = flags.contains("--json")
    func summary(_ ask: HaiyinAsk) -> String {
      let state = ask.status == .open ? "待定" : (ask.status == .answered ? "已定" : "已关闭")
      return "\(ask.id)  \(ask.project) \(ask.task ?? "")  \(state)  \(ask.question)"
    }
    if words == ["list"] {
      let list = AskStore.list(project: project).filter { !flags.contains("--open") || $0.status == .open }
      if json { try printJSON(list) } else { for item in list { print(summary(item)) } }
      return
    }
    if words.first == "show" || words.first == "close" {
      guard words.count == 2 else { throw HaiyinError.invalidArgument(usage) }
      let ask = words[0] == "show" ? try AskStore.show(words[1]) :
        try AskStore.resolve(words[1], text: values["--note"]?.last ?? "", closeOnly: true)
      if json { try printJSON(ask); return }
      print(summary(ask))
      print("\(ask.asker) · \(ask.createdAt)")
      if !ask.options.isEmpty { print((ask.multi ? "多选：" : "单选：") + ask.options.joined(separator: " / ")) }
      for path in ask.images { print(path) }
      if let note = ask.answer { print(note) }
      if let time = ask.resolvedAt { print(time) }
      print(ask.path)
      return
    }
    guard let project, words.count == 1 else { throw HaiyinError.invalidArgument(usage) }
    let members = MemberStore.load()
    let current = ITermBridge.currentSessionIdFromEnv().flatMap { sid in members.first { $0.sessionId == sid } }
    let brains = members.filter { $0.project == project && RoleStore.isBrain($0.role) }
    let asker = values["--from"]?.last ?? current?.name ?? (brains.count == 1 ? brains[0].name : nil)
    guard let asker else { throw HaiyinError.invalidArgument("无法确定提问人，请用 --from 指定大脑名字") }
    let ask = try AskStore.create(project: project, task: values["--task"]?.last, asker: asker,
                                  question: words[0], options: values["--option"] ?? [],
                                  images: values["--image"] ?? [], multi: flags.contains("--multi"))
    if json { try printJSON(ask) } else { print(ask.id) }
  }

  private static func handleSay(_ args: [String]) throws {
    let parsed = parseOptions(
      args,
      valueFlags: ["--from", "--wait-timeout", "--file"],
      boolFlags: ["--new", "--json", "--type"]
    )
    let usage = "用法：haiyin say [@成员 …] \"<内容>\"（或 say <成员> \"<内容>\"；正文也可 --file <md文件> 或 - 从标准输入读）"

    // 拆出：可选目标（成员或群名）、紧跟的 @成员、剩下的是正文。
    // 不写群名且不 @ 任何人（单句正文、--file 或 -）直接发进全局 AI 群存档。
    var rest = parsed.positionals[...]
    var target: String?
    var mentions: [String] = []
    let hasFile = parsed.values["--file"] != nil
    func isMentionToken(_ s: String) -> Bool {
      s.hasPrefix("@") && s.count > 1 && !s.contains(where: { $0.isWhitespace })
    }
    if let first = rest.first, !isMentionToken(first), first != "-" {
      // 只有一个词且没给 --file：直接当发进全局 AI 群的纯正文（存档）
      if hasFile || rest.count >= 2 {
        target = first
        rest = rest.dropFirst()
      }
    }
    while let tok = rest.first, isMentionToken(tok) {
      for piece in tok.split(separator: ",") {
        let name = piece.hasPrefix("@") ? String(piece.dropFirst()) : String(piece)
        if !name.isEmpty { mentions.append(name) }
      }
      rest = rest.dropFirst()
    }

    let body: String
    if let filePath = parsed.values["--file"] {
      let expanded = HaiyinPaths.expand(filePath)
      body = try String(contentsOfFile: expanded, encoding: .utf8)
    } else if Array(rest) == ["-"] {
      let data = FileHandle.standardInput.readDataToEndOfFile()
      body = String(decoding: data, as: UTF8.self)
    } else {
      body = rest.joined(separator: " ")
    }
    guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw HaiyinError.invalidArgument("请提供发言内容（多行长文用 --file <md文件>，或用 - 从标准输入读）\n" + usage)
    }

    let timeout = parsed.values["--wait-timeout"].flatMap(Int.init) ?? 10
    let outcome = try HaiyinCoordinator.say(
      target: target,
      mentions: mentions,
      body: body,
      resetBeforeSend: parsed.flags.contains("--new"),
      explicitFrom: parsed.values["--from"],
      waitTimeoutSeconds: timeout,
      typeToBrain: parsed.flags.contains("--type")
    )

    if parsed.flags.contains("--json") {
      if let note = outcome.redirectNote { printErr(note) }
      try printJSON(outcome)
    } else {
      if let note = outcome.redirectNote { print(note) }
      printOutcome(outcome, created: false)
    }
    // 有对象没投递成功（停在输入框、离线、等批准、已排队未确认等）：退出码 3，方便调用方发现；
    // 发给大脑的「已存，待大脑读取」不算失败
    if outcome.deliveries.contains(where: \.isFailure) {
      exit(3)
    }
  }

  // MARK: - send（T166：原文直投某一个成员，对方忙时入队）

  private static func handleSend(_ args: [String]) throws {
    let parsed = parseOptions(args, valueFlags: ["--file", "--drop-queued"], boolFlags: ["--json", "--now", "--cancel-prompt"])
    let usage = "用法：haiyin send <成员> \"<内容>\"（正文也可 --file <文件> 或 - 从标准输入读；--now 不看状态立即投递，可配 --drop-queued <seq>；--cancel-prompt 先按 Esc 取消终端询问弹窗再投递；--json 输出结果）"
    let force = parsed.flags.contains("--now")
    let cancelPrompt = parsed.flags.contains("--cancel-prompt")
    var dropQueuedSeq: UInt64?
    if let raw = parsed.values["--drop-queued"] {
      guard force, let seq = UInt64(raw) else {
        throw HaiyinError.invalidArgument("--drop-queued 要配合 --now，值为排队时返回的 mqSeq\n" + usage)
      }
      dropQueuedSeq = seq
    }
    var rest = parsed.positionals[...]
    guard let member = rest.first, member != "-" else {
      throw HaiyinError.invalidArgument("请指定成员\n" + usage)
    }
    rest = rest.dropFirst()

    let body: String
    if let filePath = parsed.values["--file"] {
      body = try String(contentsOfFile: HaiyinPaths.expand(filePath), encoding: .utf8)
    } else if Array(rest) == ["-"] {
      body = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
    } else {
      body = rest.joined(separator: " ")
    }
    guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw HaiyinError.invalidArgument("请提供发送内容\n" + usage)
    }

    let outcome = try HaiyinCoordinator.send(
      member: member,
      body: body,
      force: force,
      dropQueuedSeq: dropQueuedSeq,
      cancelPrompt: cancelPrompt
    )
    if parsed.flags.contains("--json") {
      try printJSON(outcome)
    } else {
      print(outcome.message)
    }
  }

  // MARK: - read

  private static func handleRead(_ args: [String]) throws {
    let parsed = parseOptions(
      args,
      valueFlags: ["--project", "--member", "--archive"],
      boolFlags: ["--json"]
    )
    let usage = "用法：haiyin read [条数|ai|微信流|项目名|成员] [条数] [--project <项目>] [--member <成员>] [--archive <旧群名>] [--json]"

    var pos = parsed.positionals
    var target: String?
    var limit = 20
    if let first = pos.first, let n = Int(first) {
      limit = n
      pos.removeFirst()
    } else if let first = pos.first {
      target = first
      pos.removeFirst()
      if let second = pos.first {
        guard let n = Int(second) else {
          throw HaiyinError.invalidArgument(usage)
        }
        limit = n
        pos.removeFirst()
      }
    }
    guard pos.isEmpty, limit >= 0 else {
      throw HaiyinError.invalidArgument(limit < 0 ? "条数必须是 0 或正整数" : usage)
    }

    var projectFilter = parsed.values["--project"]?.trimmingCharacters(in: .whitespacesAndNewlines)
    if projectFilter?.isEmpty == true { projectFilter = nil }
    var memberQuery = parsed.values["--member"]?.trimmingCharacters(in: .whitespacesAndNewlines)
    if memberQuery?.isEmpty == true { memberQuery = nil }
    let archiveTarget = parsed.values["--archive"]?.trimmingCharacters(in: .whitespacesAndNewlines)

    let threads = ChatStore.listThreads()
    let registeredMembers = MemberStore.load()
    var thread: ChatStore.ChatThread?
    var memberFilter: Set<String>?
    var archiveFallbackHint: String?

    func resolveMemberAliases(_ q: String) -> Set<String> {
      let clean = q.hasPrefix("@") ? String(q.dropFirst()) : q
      let low = clean.lowercased()
      if let m = registeredMembers.first(where: { $0.id.lowercased() == low || $0.name.lowercased() == low }) {
        return [m.id, m.name]
      }
      if let presences = try? HaiyinCoordinator.who(includeOfflineMembers: true),
         let hit = HaiyinCoordinator.matchPresence(query: clean, in: presences) {
        return [hit.id, hit.name]
      }
      return [clean]
    }

    func globalThreadOrEmpty() -> ChatStore.ChatThread {
      if let existing = threads.first(where: \.isGlobal) { return existing }
      let meta = ChatStore.loadMeta(room: ChatStore.globalRoomName, kind: .group) ?? ChatMeta(
        room: ChatStore.globalRoomName, kind: .group, topic: "全局 AI 群", creator: "system", members: []
      )
      return ChatStore.ChatThread(
        id: "group|" + ChatStore.globalRoomName,
        title: ChatStore.globalRoomTitle,
        project: nil,
        meta: meta,
        legacyRooms: [],
        messageCount: 0,
        lastMessage: nil
      )
    }

    if let arch = archiveTarget, !arch.isEmpty {
      if let hit = ChatStore.findThread(arch, in: threads) {
        thread = hit
      } else if let dm = ChatStore.loadMeta(room: arch, kind: .dm) {
        thread = ChatStore.ChatThread(
          id: "dm|" + dm.room, title: dm.topic, project: nil, meta: dm, legacyRooms: [],
          messageCount: 0, lastMessage: nil
        )
      } else {
        throw HaiyinError.roomNotFound(arch)
      }
    } else if let t = target {
      if ChatStore.isGlobalRoomAlias(t) {
        thread = globalThreadOrEmpty()
      } else if ChatStore.isWechatflowRoom(t) {
        if let wf = threads.first(where: \.isWechatflow) {
          thread = wf
        } else {
          throw HaiyinError.roomNotFound(t)
        }
      } else if ChatStore.knownProjects(members: registeredMembers).contains(t) {
        // 项目名：优先查全局 AI 群中带该项目标签的消息；若全局群里尚无该项目消息但有同名归档群，则只读展示归档群
        let global = globalThreadOrEmpty()
        let hasGlobalMatches = ChatStore.timeline(of: global).contains {
          $0.message.project?.lowercased() == t.lowercased()
        }
        if !hasGlobalMatches, let archived = threads.first(where: { $0.isArchived && $0.project == t && $0.messageCount > 0 }) {
          thread = archived
        } else {
          thread = global
          projectFilter = t
          if threads.contains(where: { $0.isArchived && $0.project == t }) {
            archiveFallbackHint = "查看历史归档旧群请用：haiyin read --archive \(HaiyinPaths.shellQuote(t))"
          }
        }
      } else if let dm = ChatStore.loadMeta(room: t, kind: .dm) {
        thread = ChatStore.ChatThread(
          id: "dm|" + dm.room, title: dm.topic, project: nil, meta: dm, legacyRooms: [],
          messageCount: 0, lastMessage: nil
        )
      } else if let archived = threads.first(where: { $0.isArchived && ($0.meta?.room == t || $0.title == t) }) {
        thread = archived
      } else {
        // 当作成员查询，在全局 AI 群里筛选与该成员有关的发言
        let clean = t.hasPrefix("@") ? String(t.dropFirst()) : t
        let aliases = resolveMemberAliases(clean)
        let matchedKnownMember = registeredMembers.contains {
          let l = clean.lowercased()
          return $0.id.lowercased() == l || $0.name.lowercased() == l
        } || aliases.count > 1
        if matchedKnownMember || t.hasPrefix("@") {
          thread = globalThreadOrEmpty()
          memberFilter = aliases
          memberQuery = clean
        } else {
          throw HaiyinError.roomNotFound(t)
        }
      }
    } else {
      // 不写群名：默认读全局 AI 群
      thread = globalThreadOrEmpty()
    }

    if let mq = memberQuery, memberFilter == nil {
      memberFilter = resolveMemberAliases(mq)
    }

    guard let thread else {
      throw HaiyinError.roomNotFound(target ?? ChatStore.globalRoomName)
    }

    var items = ChatStore.timeline(of: thread)
    if let proj = projectFilter {
      let lowProj = proj.lowercased()
      items = items.filter { $0.message.project?.lowercased() == lowProj }
    }
    if let names = memberFilter {
      let lowerNames = Set(names.map { $0.lowercased() })
      items = items.filter { item in
        let m = item.message
        if lowerNames.contains(m.from.lowercased()) { return true }
        if m.to.contains(where: { lowerNames.contains($0.lowercased()) }) { return true }
        if (m.mentions ?? []).contains(where: { lowerNames.contains($0.lowercased()) }) { return true }
        return false
      }
    }
    if limit > 0, items.count > limit { items = Array(items.suffix(limit)) }

    let headerMeta = thread.meta ?? ChatMeta(
      room: thread.title, kind: .group, topic: "\(thread.title)", creator: "system",
      members: [], workspace: thread.project, project: thread.project
    )
    if parsed.flags.contains("--json") {
      struct ReadPayload: Codable {
        var meta: ChatMeta
        var messages: [ChatMessage]
        /// 每条消息来自哪个文件（归档项目群可能并入旧私聊，seq 只在各自文件里唯一）
        var sources: [String]
      }
      let expanded = items.map { item -> ChatMessage in
        var copy = item.message
        copy.text = ChatStore.fullText(of: item.message)
        return copy
      }
      try printJSON(ReadPayload(
        meta: headerMeta,
        messages: expanded,
        sources: items.map { $0.isLegacy ? "dm:" + $0.room : $0.room }
      ))
      return
    }

    let kindLabel: String = {
      if thread.isGlobal { return "AI 群" }
      if thread.isWechatflow { return "微信流" }
      if headerMeta.kind == .dm { return "归档私聊" }
      return "归档群"
    }()
    let members = projectMemberNames(thread: thread)
    var info: [String] = []
    if !members.isEmpty { info.append("成员：\(members.joined(separator: "、"))") }
    if !thread.legacyRooms.isEmpty { info.append("并入旧私聊 \(thread.legacyRooms.count) 段") }
    let infoText = info.isEmpty ? "" : "（\(info.joined(separator: "｜"))）"
    var filters: [String] = []
    if let proj = projectFilter { filters.append("项目:\(proj)") }
    if let mq = memberQuery { filters.append("成员:\(mq)") }
    let filterText = filters.isEmpty ? "" : " · 筛选 " + filters.joined(separator: "、")
    print("[\(kindLabel)] \(thread.title)\(infoText)\(filterText)")
    if items.isEmpty {
      print("（暂无消息）")
      if let hint = archiveFallbackHint { print("提示：\(hint)") }
      return
    }
    for item in items {
      let m = item.message
      let full = ChatStore.fullText(of: m)
      var mark = m.delivered ? "" : " [未投递:\(m.error ?? "失败")]"
      if let inbox = m.inbox, !inbox.isEmpty {
        mark += " [已存，待大脑读取:\(inbox.joined(separator: "、"))]"
      }
      let at = ChatStore.mentionedNames(of: m, kind: item.kind, members: headerMeta.members)
      let atText = m.from == "system" || at.isEmpty ? "" : " " + at.map { "@" + $0 }.joined(separator: " ")
      let projTag = m.project.flatMap { $0.isEmpty ? nil : "[\($0)] " } ?? ""
      let seq = item.isLegacy ? "#旧\(m.seq)" : "#\(m.seq)"
      print("\(seq) [\(m.ts)] \(projTag)\(m.from)\(atText)\(mark)：\(full)")
    }
  }

  /// 群成员名单：全局群取所有非微信流正式成员 + 群记录成员；项目群取所属项目正式成员 + 群记录成员
  private static func projectMemberNames(thread: ChatStore.ChatThread) -> [String] {
    var names: [String] = []
    if thread.isGlobal {
      for m in MemberStore.load() where !m.isAutoOnly && !(m.project.map(ChatStore.isWechatflowRoom) == true) && !names.contains(m.name) {
        names.append(m.name)
      }
    } else if let p = thread.project {
      for m in MemberStore.load() where !m.isAutoOnly && m.project == p && !names.contains(m.name) {
        names.append(m.name)
      }
    }
    for n in thread.meta?.members ?? [] where n != "system" && !names.contains(n) {
      names.append(n)
    }
    return names
  }

  // MARK: - log

  private static func handleLog(_ args: [String]) throws {
    let parsed = parseOptions(
      args,
      valueFlags: ["--project", "--task", "--agent", "--commit", "--by"],
      boolFlags: ["--json"]
    )
    guard parsed.positionals.count >= 2 else {
      throw HaiyinError.invalidArgument("用法：haiyin log <类型> \"<说明>\" [--project <项目>] [--task <编号>] [--agent <成员>] [--commit <提交>]")
    }
    let kind = parsed.positionals[0]
    let text = parsed.positionals.dropFirst().joined(separator: " ")
    let event = try HaiyinCoordinator.logEvent(
      kind: kind,
      text: text,
      project: parsed.values["--project"],
      task: parsed.values["--task"],
      agent: parsed.values["--agent"],
      commit: parsed.values["--commit"],
      explicitBy: parsed.values["--by"]
    )
    if parsed.flags.contains("--json") {
      try printJSON(event)
    } else {
      print("已记录事件 [\(event.kind)] \(event.text ?? "")")
    }
  }

  // MARK: - member（维护成员登记，取代手改 members.json）

  private static func parseRole(_ value: String) throws -> CollabRole {
    let clean = RoleStore.normalizeId(value)
    if clean == CollabRole.none.rawValue {
      return .none
    }
    guard RoleStore.isValidRoleId(clean) else {
      throw HaiyinError.invalidArgument("--role「\(value)」不合法：只允许小写字母、数字、下划线或连字符（如 brain、worker、zhen-brain 或 none）")
    }
    return CollabRole(clean)
  }

  private static func handleMember(_ args: [String]) throws {
    let usage = """
    用法：
      haiyin member set <成员或分屏ID> [--name <显示名>] [--id <新ID>] [--role <角色ID|none>] [--project <项目>] [--task <任务号>] [--account <账号>] [--json]
      haiyin member forget <成员> [--json]
    """
    guard let sub = args.first else { throw HaiyinError.invalidArgument(usage) }
    let parsed = parseOptions(
      Array(args.dropFirst()),
      valueFlags: ["--name", "--id", "--role", "--project", "--task", "--account"],
      boolFlags: ["--json"]
    )
    guard let query = parsed.positionals.first else { throw HaiyinError.invalidArgument(usage) }

    switch sub {
    case "set":
      let role = try parsed.values["--role"].map(parseRole)
      let rec = try HaiyinCoordinator.setMember(
        query: query,
        changes: .init(
          name: parsed.values["--name"],
          id: parsed.values["--id"],
          role: role,
          project: parsed.values["--project"],
          task: parsed.values["--task"],
          account: parsed.values["--account"]
        )
      )
      if parsed.flags.contains("--json") {
        try printJSON(rec)
      } else {
        var parts = ["ID \(rec.id)", "名字 \(rec.name)", "工具 \(rec.tool.rawValue)", "身份 \(rec.role.rawValue)"]
        if let p = rec.project { parts.append("项目 \(p)") }
        if let t = rec.task { parts.append("任务 \(t)") }
        if let a = rec.account { parts.append("账号 \(a)") }
        print("已更新登记：" + parts.joined(separator: "，"))
      }
    case "forget", "rm", "remove":
      let rec = try HaiyinCoordinator.forgetMember(query: query)
      if parsed.flags.contains("--json") {
        try printJSON(rec)
      } else {
        print("已删除登记：\(rec.id)（\(rec.name)）。分屏没动；它还开着的话，下次 who 会重新自动起名登记。")
      }
    default:
      throw HaiyinError.invalidArgument(usage)
    }
  }

  // MARK: - role（动态协作角色管理，持久化于 SQLite roles 表）

  private static var roleUsage: String {
    HaiyinHelp.detail(for: "role") ?? ""
  }

  private static func handleRole(_ args: [String]) throws {
    guard let sub = args.first else {
      throw HaiyinError.invalidArgument(roleUsage)
    }
    let rest = Array(args.dropFirst())

    switch sub {
    case "list", "ls":
      let parsed = try parseRoleOptions(
        rest,
        singleFlags: ["--project"],
        multiFlags: [],
        boolFlags: ["--json"]
      )
      let project = parsed.single["--project"]
      let roles = RoleStore.list(project: project)
      if parsed.flags.contains("--json") {
        try printJSON(roles)
        return
      }
      if roles.isEmpty {
        print("当前没有已登记角色。")
        return
      }
      for r in roles {
        let scope = r.project ?? "全局"
        let brainTag = r.isBrain ? "大脑" : "普通"
        let builtinTag = r.isBuiltin ? " · 内置" : ""
        let rules = r.ruleFiles.isEmpty ? "无守则" : "守则:" + r.ruleFiles.joined(separator: ",")
        let disabledTag = r.enabled ? "" : " [已停用]"
        print("\(r.id)\t\(r.name)\t[\(scope) · \(brainTag) · \(r.color)\(builtinTag)]\(disabledTag)\t\(rules)")
      }

    case "add":
      let parsed = try parseRoleOptions(
        rest,
        singleFlags: ["--name", "--summary", "--project", "--color", "--prompt", "--tools"],
        multiFlags: ["--rule"],
        boolFlags: ["--brain", "--codex-yolo", "--no-codex-yolo", "--json"]
      )
      guard let rawId = parsed.positionals.first else {
        throw HaiyinError.invalidArgument(HaiyinHelp.detail(for: "role", subcommand: "add") ?? roleUsage)
      }
      let cleanId = RoleStore.normalizeId(rawId)
      guard RoleStore.isValidRoleId(cleanId) else {
        throw HaiyinError.invalidArgument("角色 ID「\(rawId)」不合法：只允许小写字母、数字、下划线或连字符，且不能为 none")
      }
      if RoleStore.get(id: cleanId) != nil {
        throw HaiyinError.invalidArgument("角色「\(cleanId)」已存在，请改用 haiyin role edit \(cleanId)")
      }
      guard let name = parsed.single["--name"]?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else {
        throw HaiyinError.invalidArgument("缺少必填参数 --name <中文名>")
      }
      let color: String
      if let rawColor = parsed.single["--color"] {
        guard RoleColor.isValid(rawColor) else {
          let allowed = RoleColor.allCases.map(\.rawValue).joined(separator: "、")
          throw HaiyinError.invalidArgument("不支持的颜色「\(rawColor)」，可选：\(allowed)")
        }
        color = RoleColor.normalize(rawColor)
      } else {
        color = parsed.flags.contains("--brain") ? RoleColor.rose.rawValue : RoleColor.defaultColor.rawValue
      }
      let tools: [String] = {
        guard let raw = parsed.single["--tools"] else { return RoleRecord.defaultTools }
        let items = raw.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        return items.isEmpty ? RoleRecord.defaultTools : items
      }()
      let isBrain = parsed.flags.contains("--brain")
      let codexYolo: Bool = {
        if parsed.flags.contains("--codex-yolo") { return true }
        if parsed.flags.contains("--no-codex-yolo") { return false }
        return !isBrain
      }()
      let nextOrder = (RoleStore.list().map(\.sortOrder).max() ?? -1) + 1
      let rec = try RoleStore.upsert(RoleRecord(
        id: cleanId,
        name: name,
        summary: parsed.single["--summary"] ?? "",
        project: parsed.single["--project"],
        color: color,
        isBrain: isBrain,
        ruleFiles: parsed.multi["--rule"] ?? [],
        prompt: parsed.single["--prompt"] ?? "",
        tools: tools,
        codexYolo: codexYolo,
        enabled: true,
        isBuiltin: false,
        sortOrder: nextOrder
      ))
      if parsed.flags.contains("--json") {
        try printJSON(rec)
      } else {
        let scope = rec.project ?? "全局"
        print("已新增角色：\(rec.id)（\(rec.name)，\(scope)，\(rec.isBrain ? "大脑" : "普通")，\(rec.color)）")
      }

    case "edit":
      let parsed = try parseRoleOptions(
        rest,
        singleFlags: ["--name", "--summary", "--project", "--color", "--prompt", "--tools"],
        multiFlags: ["--rule"],
        boolFlags: ["--brain", "--no-brain", "--clear-rules", "--codex-yolo", "--no-codex-yolo", "--enable", "--disable", "--json"]
      )
      guard let rawId = parsed.positionals.first else {
        throw HaiyinError.invalidArgument(HaiyinHelp.detail(for: "role", subcommand: "edit") ?? roleUsage)
      }
      let cleanId = RoleStore.normalizeId(rawId)
      guard var rec = RoleStore.get(id: cleanId) else {
        throw HaiyinError.invalidArgument("找不到角色「\(cleanId)」，可用 haiyin role list 查看")
      }
      if parsed.flags.contains("--brain") && parsed.flags.contains("--no-brain") {
        throw HaiyinError.invalidArgument("--brain 与 --no-brain 不能同时使用")
      }
      if let name = parsed.single["--name"] {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw HaiyinError.invalidArgument("--name 不能为空") }
        rec.name = trimmed
      }
      if let summary = parsed.single["--summary"] {
        rec.summary = summary
      }
      if let proj = parsed.single["--project"] {
        let trimmed = proj.trimmingCharacters(in: .whitespacesAndNewlines)
        rec.project = (trimmed.isEmpty || trimmed.lowercased() == "global") ? nil : trimmed
      }
      if let rawColor = parsed.single["--color"] {
        guard RoleColor.isValid(rawColor) else {
          let allowed = RoleColor.allCases.map(\.rawValue).joined(separator: "、")
          throw HaiyinError.invalidArgument("不支持的颜色「\(rawColor)」，可选：\(allowed)")
        }
        rec.color = RoleColor.normalize(rawColor)
      }
      if parsed.flags.contains("--brain") { rec.isBrain = true }
      if parsed.flags.contains("--no-brain") { rec.isBrain = false }
      if parsed.flags.contains("--clear-rules") {
        rec.ruleFiles = []
      } else if let rules = parsed.multi["--rule"] {
        rec.ruleFiles = rules
      }
      if let prompt = parsed.single["--prompt"] {
        rec.prompt = prompt
      }
      if let rawTools = parsed.single["--tools"] {
        let items = rawTools.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        if !items.isEmpty { rec.tools = items }
      }
      if parsed.flags.contains("--codex-yolo") { rec.codexYolo = true }
      if parsed.flags.contains("--no-codex-yolo") { rec.codexYolo = false }
      if parsed.flags.contains("--enable") { rec.enabled = true }
      if parsed.flags.contains("--disable") { rec.enabled = false }

      let saved = try RoleStore.upsert(rec)
      if parsed.flags.contains("--json") {
        try printJSON(saved)
      } else {
        let scope = saved.project ?? "全局"
        print("已更新角色：\(saved.id)（\(saved.name)，\(scope)，\(saved.isBrain ? "大脑" : "普通")，\(saved.color)）")
      }

    case "rm", "delete", "remove":
      let parsed = try parseRoleOptions(
        rest,
        singleFlags: [],
        multiFlags: [],
        boolFlags: ["--json"]
      )
      guard let rawId = parsed.positionals.first else {
        throw HaiyinError.invalidArgument(HaiyinHelp.detail(for: "role", subcommand: "rm") ?? roleUsage)
      }
      let cleanId = RoleStore.normalizeId(rawId)
      try RoleStore.delete(id: cleanId)
      if parsed.flags.contains("--json") {
        struct RoleDeleteResult: Codable {
          var deleted: String
        }
        try printJSON(RoleDeleteResult(deleted: cleanId))
      } else {
        print("已删除角色：\(cleanId)")
      }

    default:
      throw HaiyinError.invalidArgument(roleUsage)
    }
  }

  private struct ParsedRoleArgs {
    var positionals: [String] = []
    var single: [String: String] = [:]
    var multi: [String: [String]] = [:]
    var flags: Set<String> = []
  }

  private static func parseRoleOptions(
    _ args: [String],
    singleFlags: Set<String>,
    multiFlags: Set<String>,
    boolFlags: Set<String>
  ) throws -> ParsedRoleArgs {
    var out = ParsedRoleArgs()
    var i = 0
    while i < args.count {
      let a = args[i]
      if a == "--" {
        out.positionals.append(contentsOf: args[(i + 1)...])
        break
      }
      if singleFlags.contains(a) {
        guard i + 1 < args.count else { throw HaiyinError.invalidArgument("\(a) 后面要跟一个值") }
        out.single[a] = args[i + 1]
        i += 2
        continue
      }
      if multiFlags.contains(a) {
        guard i + 1 < args.count else { throw HaiyinError.invalidArgument("\(a) 后面要跟一个值") }
        out.multi[a, default: []].append(args[i + 1])
        i += 2
        continue
      }
      if boolFlags.contains(a) {
        out.flags.insert(a)
        i += 1
        continue
      }
      if a.hasPrefix("--") {
        throw HaiyinError.invalidArgument("未知选项：\(a)")
      }
      out.positionals.append(a)
      i += 1
    }
    return out
  }

  // MARK: - start（大脑一条命令开工人：定位仓库 → 建/复用副本 → 后台 PTY 或 iTerm 启动 → 登记成员）

  private static var startUsage: String {
    HaiyinHelp.detail(for: "start") ?? ""
  }

  struct StartResult: Codable {
    var id: String
    var name: String
    var tool: String
    var role: String
    var project: String
    var task: String?
    var model: String?
    var effort: String? = nil
    var path: String
    var branch: String?
    var worktreeAction: String?
    var worktreeSummary: String?
    var sessionId: String?
    var hostMode: String = "pty"
    var command: String
    var dryRun: Bool
    var warning: String? = nil
  }

  /// 「设置 → 权限」里停用的工具不让 `haiyin start` 启动（T160）
  static func ensureToolEnabled(_ tool: String, disabled: Set<String> = HaiyinPaths.disabledTools()) throws {
    guard disabled.contains(tool) else { return }
    throw HaiyinError.invalidArgument("\(tool) 该工具已在设置里停用（海印「设置 → 权限」重新打开后再启动）")
  }

  private static func handleStart(_ args: [String]) throws {
    let valueFlags: Set<String> = ["--project", "--task", "--account", "--model", "--effort", "--role", "--name", "--id"]
    if args.contains("--yolo") {
      // 站长 12-12 定：工人一律用各家默认权限，不开免批准模式（AI 开出来的 AI，危险操作照样要问人）
      throw HaiyinError.invalidArgument("--yolo 已取消（站长 12-12 定）：工人一律用固定的自动审核模式（不用人点批准），去掉 --yolo 重发即可")
    }
    let boolFlags: Set<String> = ["--dry-run", "--json", "--iterm"]
    var values: [String: String] = [:]
    var flags: Set<String> = []
    var positionals: [String] = []
    var i = 0
    while i < args.count {
      let a = args[i]
      if a == "--" {
        positionals.append(contentsOf: args[(i + 1)...])
        break
      }
      if valueFlags.contains(a) {
        guard i + 1 < args.count else { throw HaiyinError.invalidArgument("\(a) 后面要跟一个值\n\(startUsage)") }
        values[a] = args[i + 1]
        i += 2
        continue
      }
      if boolFlags.contains(a) {
        flags.insert(a)
        i += 1
        continue
      }
      if a.hasPrefix("--") {
        throw HaiyinError.invalidArgument("未知选项：\(a)（开场任务以 - 开头时请放在 -- 后面）\n\(startUsage)")
      }
      positionals.append(a)
      i += 1
    }

    guard let rawTool = positionals.first,
          let tool = AITool(rawValue: rawTool.lowercased()),
          tool != .unknown else {
      throw HaiyinError.invalidArgument("请指定 AI 工具：claude、codex、agy 或 opencode\n\(startUsage)")
    }
    try ensureToolEnabled(tool.rawValue)
    let role = try values["--role"].map(parseRole) ?? .worker
    let rawProject = values["--project"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    guard !rawProject.isEmpty else {
      throw HaiyinError.invalidArgument("请用 --project 指定项目（已配置的工作区名或本地路径）\n\(startUsage)")
    }
    let projectArg = rawProject
    let openingTask = positionals.dropFirst().joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    let dryRun = flags.contains("--dry-run")
    let jsonMode = flags.contains("--json")
    let preferITerm = flags.contains("--iterm")

    let effectiveOpening: String = {
      if !openingTask.isEmpty { return openingTask }
      return RoleStore.defaultOpeningPrompt(for: role)
    }()
    let result = try launch(tool: tool, projectArg: projectArg, role: role, values: values,
                            openingTask: effectiveOpening, dryRun: dryRun, preferITerm: preferITerm)
    if dryRun {
      if jsonMode {
        try printJSON(result)
      } else {
        print(preferITerm
          ? "（试运行，没开窗口、没建副本、没改 members.json）"
          : "（试运行，没开后台 PTY、没建副本、没改 members.json）")
        printStartSummary(result, preferITerm: preferITerm)
        if preferITerm {
          print("  启动脚本：")
          for line in ITermBridge.launchScriptBody(command: result.command, directory: result.path, title: result.name, scriptRemovesItself: false)
            .split(separator: "\n", omittingEmptySubsequences: false) {
            print("    " + line)
          }
        }
      }
      return
    }

    if jsonMode {
      try printJSON(result)
    } else {
      printStartSummary(result, preferITerm: preferITerm)
      print(result.id)
    }
  }

  /// start 保留工作区与副本解析；收件已选好实际目录，并与复制、唤起共用时限。
  static func launch(tool: AccountTool, projectArg: String, role: CollabRole, values: [String: String],
                     openingTask: String, dryRun: Bool = false, restoring: InboxSession? = nil,
                     inboxTimeout: (() throws -> TimeInterval)? = nil, preferITerm: Bool = false) throws -> StartResult {
    try launch(tool: AITool(rawValue: tool.rawValue) ?? .unknown, projectArg: projectArg, role: role, values: values,
               openingTask: openingTask, dryRun: dryRun, restoring: restoring, inboxTimeout: inboxTimeout,
               preferITerm: preferITerm)
  }

  static func launch(tool: AITool, projectArg: String, role: CollabRole, values: [String: String],
                     openingTask: String, dryRun: Bool = false, restoring: InboxSession? = nil,
                     inboxTimeout: (() throws -> TimeInterval)? = nil, preferITerm: Bool = false) throws -> StartResult {
    // 1. 定位项目目录与主仓库
    let target: StartTarget = try {
      if inboxTimeout != nil {
        return StartTarget(path: projectArg, workspaceName: workspaceName(forPath: projectArg))
      }
      return try resolveStartProject(projectArg)
    }()
    let repo = inboxTimeout == nil ? WorktreeManager.resolveMainRepo(for: target.path) : nil
    let projectName: String = {
      if let n = target.workspaceName { return n }
      if let repo { return workspaceName(forPath: repo.mainRoot) ?? repo.project }
      let folder = URL(fileURLWithPath: target.path).lastPathComponent
      return HaiyinPaths.isUsableProjectName(folder) ? folder : ""
    }()

    // 2. 账号先在本机核对一遍，免得开了标签才报错
    let accountArg = values["--account"]?.trimmingCharacters(in: .whitespacesAndNewlines)
    if let accountTool = AccountTool(rawValue: tool.rawValue),
       let acc = accountArg, !acc.isEmpty {
      let snap = AccountManager.listAll(checkKeychain: false)
      let profiles = AccountManager.withCachedIdentity(
        snap.profiles(for: accountTool), usage: AccountManager.loadCachedUsage()[accountTool], allowCachedEmail: true
      )
      guard try AccountProfileInfo.find(acc, in: profiles, allowAgyShorthand: accountTool == .agy) != nil else {
        throw HaiyinError.invalidArgument("找不到 \(tool.rawValue) 账号「\(acc)」，可用 haiyin account list 查看")
      }
    }
    if !dryRun {
      switch tool {
      case .claude: _ = try ClaudeAccounts.binary()
      case .codex: _ = try CodexAccounts.binary()
      case .agy: _ = try AgyAccounts.binary()
      case .opencode:
        guard ModelRunner.openCode != nil else {
          throw HaiyinError.invalidArgument("未安装 OpenCode，请先执行 brew install anomalyco/tap/opencode-v2")
        }
      case .unknown:
        throw HaiyinError.invalidArgument("不支持的工具：\(tool.rawValue)")
      }
    }

    // 3. 有任务号就建 / 复用副本，否则在主文件夹（或普通文件夹）干活
    var workDir = repo?.mainRoot ?? target.path
    var branch = repo?.isLinkedWorktree == false ? repo?.branch : nil
    var plan: WorktreePlan?
    var task: String?
    if let rawTask = values["--task"] {
      let cleanTask = try WorktreeManager.validateTask(rawTask)
      task = cleanTask
      guard let repo else {
        throw HaiyinError.invalidArgument("\(HaiyinPaths.pretty(target.path)) 不是 git 仓库，不能按任务开副本；去掉 --task 就在这个文件夹里干活")
      }
      let p = dryRun
        ? try WorktreeManager.planWorktree(repoPath: repo.mainRoot, project: projectName, task: cleanTask, tool: tool.rawValue)
        : try WorktreeManager.ensureWorktree(repoPath: repo.mainRoot, project: projectName, task: cleanTask, tool: tool.rawValue)
      plan = p
      workDir = p.path
      branch = p.branch
    } else if repo == nil {
      workDir = target.path
    }

    // 4. 备好启动参数（命令走 haiyin <工具>：切号、代理、T12 免信任弹窗都在里面）
    // 副本的 git 记录在主仓库 .git 里，Codex 沙盒默认只能写副本 → 把主仓库 .git 加成可写，git 合并/提交不再弹框
    let gitDir = plan != nil ? repo.map { $0.mainRoot + "/.git" } : nil
    let modelArg = values["--model"]?.trimmingCharacters(in: .whitespacesAndNewlines)
    let rawEffort = values["--effort"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let effortArg: String? = rawEffort.isEmpty ? nil : rawEffort
    let lmCfg = AccountManager.lmStudioConfig()
    let isOpenCodeLocal = tool == .opencode && accountArg?.lowercased() == LMStudioConfig.accountSelector
    let model: String? = {
      if let m = modelArg, !m.isEmpty {
        return isOpenCodeLocal ? LMStudioConfig.prefixedModel(m) : m
      }
      if isOpenCodeLocal, !lmCfg.defaultModel.isEmpty {
        return LMStudioConfig.prefixedModel(lmCfg.defaultModel)
      }
      return nil
    }()
    var lmContext: Int?
    if tool == .opencode, let id = LMStudioConfig.parseModelID(model) {
      guard LMStudioClient.isChatModelID(id) else {
        throw HaiyinError.invalidArgument("请选择 LM Studio 对话模型")
      }
      // CLI 启动为同步入口，仅在明确指定本地模型时读取运行中的实例。
      if !dryRun {
        let done = DispatchSemaphore(value: 0)
        Task.detached {
          let probe = await LMStudioClient.fetchModels(baseURL: lmCfg.baseURL, timeout: 1.5)
          lmContext = probe.contextLength(for: id)
          done.signal()
        }
        done.wait()
      }
    }
    // 5. 成员 ID / 显示名，再拼启动命令
    let existing = try MemberStore.loadChecked()
    let explicitId = values["--id"]?.trimmingCharacters(in: .whitespacesAndNewlines)
    let explicitName = values["--name"]?.trimmingCharacters(in: .whitespacesAndNewlines)
    // 在线分屏：同工具同角色同目录的旧登记只有已下线才沿用 ID，避免抢走在线大脑的登记（T165）
    // 双轨扫描后台 PTY 与 iTerm2，避免 iTerm2 未开时漏掉后台 PTY 在线检查
    let livePanes: Set<String>? = dryRun ? nil : (try? ITermBridge.listAllPanes(timeout: 5)).map { Set($0.map(\.sessionId)) }
    func pickId(_ list: [MemberRecord], ownSession: String? = nil) -> String {
      if let explicitId, !explicitId.isEmpty { return explicitId }
      let rawStem = task ?? projectName
      let stem = rawStem.lowercased()
        .components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: "-")
      let base = stem.isEmpty ? tool.rawValue : "\(tool.rawValue)-\(stem)"
      return MemberStore.startMemberId(
        base: base, tool: tool, role: role, path: workDir,
        existing: list, ownSession: ownSession, livePanes: livePanes
      )
    }

    let initialId = pickId(existing)
    let command = WorkerLaunch.startCommand(
      executable: currentExecutablePath(), tool: tool,
      account: accountArg, model: model, effort: effortArg, gitDir: gitDir, openingTask: openingTask,
      resumeID: restoring?.conversationId, lmContext: lmContext,
      memberId: RoleStore.isBrain(role) ? nil : initialId
    )

    var result = StartResult(
      id: initialId,
      name: "",
      tool: tool.rawValue,
      role: role.rawValue,
      project: projectName,
      task: task,
      model: model,
      effort: effortArg,
      path: workDir,
      branch: branch,
      worktreeAction: plan?.action.rawValue,
      worktreeSummary: plan?.summary,
      sessionId: nil,
      hostMode: preferITerm ? "iterm" : "pty",
      command: command,
      dryRun: dryRun
    )
    result.name = (explicitName?.isEmpty == false) ? explicitName! : result.id

    if dryRun { return result }

    // 6. 默认走后台 PTY 无窗口托管，传 --iterm 时在 iTerm2 新标签里启动并设会话名，拿到分屏/会话 ID
    let initialTitle = ITermBridge.normalizeTitle(result.name)
    let launchTimeout = try inboxTimeout?() ?? 20
    let sessionId: String
    if preferITerm {
      sessionId = try ITermBridge.openTab(
        command: command,
        directory: workDir,
        title: initialTitle,
        timeout: launchTimeout
      )
    } else {
      sessionId = try PtyHostClient.start(
        command: command,
        directory: workDir,
        title: initialTitle.isEmpty ? nil : initialTitle,
        timeout: launchTimeout
      ).sessionId
    }
    result.sessionId = sessionId

    // 7. 合并登记进 members.json（先读最新、只改这一条）
    try MemberStore.update { list in
      // 新分屏可能已被 App 刷新时自动起名登记过：把那条自动登记并进来
      list.removeAll { $0.sessionId == sessionId && $0.autoNamed == true && $0.id != explicitId }
      let id = pickId(list, ownSession: sessionId)
      result.id = id
      if explicitName?.isEmpty != false { result.name = id }
      let idx = list.firstIndex(where: { $0.id == id })
        ?? list.firstIndex(where: { $0.sessionId == sessionId })
      var record = idx.map { list[$0] } ?? MemberRecord(id: id, name: result.name, tool: AITool(rawValue: tool.rawValue) ?? .unknown, path: workDir)
      record.id = id
      record.name = result.name
      record.tool = AITool(rawValue: tool.rawValue) ?? .unknown
      record.sessionId = sessionId
      // 恢复时沿用原会话，新开时等 who 重新认。
      record.sessionFile = restoring?.sessionFile
      record.conversationId = restoring?.conversationId
      record.path = workDir
      record.project = projectName.isEmpty ? nil : projectName
      if let task { record.task = task }
      record.role = role
      record.account = (accountArg?.isEmpty == false) ? accountArg : nil
      record.model = model
      record.autoNamed = nil
      record.updatedAt = HaiyinTime.nowISO()
      if let idx { list[idx] = record } else { list.append(record) }
    }

    // 并发避重导致成员 ID 变更且未显式给 --name 时，补同步一次 iTerm2 会话名
    let finalTitle = ITermBridge.normalizeTitle(result.name)
    if !finalTitle.isEmpty, finalTitle != initialTitle {
      let renameTimeout = (try? inboxTimeout?()).map { max(1.0, min(5.0, $0)) } ?? 5.0
      try? ITermBridge.rename(sessionId: sessionId, title: finalTitle, timeout: renameTimeout)
    }

    // 8. 传了任务号就记一笔派活事件（看板与侧栏据此显示任务）
    if let task {
      let summary = openingTask.isEmpty ? "haiyin start 开工" : "haiyin start 开工：" + String(openingTask.prefix(80))
      _ = try? HaiyinCoordinator.logEvent(kind: "dispatch", text: summary, project: projectName, task: task, agent: result.id)
    }

    // 9. agy 不走命令行 -i（避免首条消息早于实验开关刷新导致 hooks 被剥离）：
    // 读 agy 日志判就绪与送达，并在 agy 启动就绪及投递开场白后复设会话名（防 agy 的标题转义序列覆盖）；
    // 一旦检测到启动致命错误（如账号资格校验失败），立刻中止投递、记录错误快照并发布高优 MQ 告警。
    if tool == .agy {
      var agyFatalError: String?
      if !openingTask.isEmpty {
        let budget = (try? inboxTimeout?()) ?? 60
        let outcome = AgyStartupDelivery.deliverOpeningTask(
          paneId: sessionId,
          memberId: result.id,
          sessionTitle: finalTitle,
          openingTask: openingTask,
          deadline: Date().addingTimeInterval(max(6, budget))
        )
        if let fatal = outcome.fatalError {
          agyFatalError = fatal
          result.warning = fatal
        } else if let warning = outcome.warning {
          result.warning = warning
        }
      } else {
        let budget = (try? inboxTimeout?()).map { min(6.0, $0) } ?? 6.0
        if budget > 0.5 {
          agyFatalError = AgyStartupDelivery.applyTitleAfterStartup(
            paneId: sessionId,
            sessionTitle: finalTitle.isEmpty ? nil : finalTitle,
            deadline: Date().addingTimeInterval(budget)
          )
          if let fatal = agyFatalError {
            result.warning = fatal
          }
        }
      }
      if let fatal = agyFatalError,
         let record = HookStore.recordStartupError(
           tool: .agy,
           paneId: sessionId,
           cwd: workDir,
           errorDetail: fatal
         ) {
        _ = MQHookBridge.handleIngestedHook(record: record, previousState: nil)
      }
    }

    return result
  }

  static func formatStartSummaryLines(_ r: StartResult, preferITerm: Bool? = nil) -> [String] {
    var lines: [String] = []
    lines.append("  成员：\(r.id)（\(r.name)） · \(r.tool) · 身份 \(r.role)")
    if !r.project.isEmpty || r.task != nil {
      let projText = r.project.isEmpty ? "（跨项目）" : r.project
      lines.append("  项目：\(projText)\(r.task.map { " · 任务 \($0)" } ?? "")")
    }
    if let m = r.model { lines.append("  模型：\(m)") }
    if let e = r.effort { lines.append("  思考强度：\(e)") }
    lines.append("  目录：\(HaiyinPaths.pretty(r.path))\(r.branch.map { " · 分支 \($0)" } ?? "")")
    if let s = r.worktreeSummary { lines.append("  副本：\(s)") }
    if let sid = r.sessionId {
      if PtyHostProtocol.isPtySessionId(sid) {
        lines.append("  后台托管：\(sid)")
      } else {
        lines.append("  分屏：\(sid)")
      }
    } else if let preferITerm {
      lines.append("  启动方式：\(preferITerm ? "iTerm2 新标签（--iterm）" : "后台 PTY 托管")")
    }
    lines.append("  命令：\(r.command)")
    if let w = r.warning, !w.isEmpty { lines.append("  提示：\(w)") }
    return lines
  }

  private static func printStartSummary(_ r: StartResult, preferITerm: Bool? = nil) {
    for line in formatStartSummaryLines(r, preferITerm: preferITerm) {
      print(line)
    }
  }

  /// 当前 haiyin 的绝对路径（优先用 ~/.haiyin/bin/haiyin 软链，指向同一个文件时）
  private static func currentExecutablePath() -> String {
    let selfPath = Bundle.main.executablePath ?? CommandLine.arguments[0]
    let resolvedSelf = (selfPath as NSString).resolvingSymlinksInPath
    let link = HaiyinPaths.haiyinCLIPath
    if FileManager.default.fileExists(atPath: link),
       (link as NSString).resolvingSymlinksInPath == resolvedSelf {
      return link
    }
    return selfPath
  }

  private struct StartTarget {
    var path: String
    var workspaceName: String?
  }

  private struct ConfigWorkspaces: Decodable {
    struct WS: Decodable { var name: String; var path: String }
    var workspaces: [WS]?
  }

  private static func configuredWorkspaces() -> [(name: String, path: String)] {
    guard let data = FileManager.default.contents(atPath: HaiyinPaths.configFile),
          let cfg = try? JSONDecoder().decode(ConfigWorkspaces.self, from: data) else { return [] }
    return (cfg.workspaces ?? []).map { ($0.name, HaiyinPaths.expand($0.path)) }
  }

  private static func workspaceName(forPath path: String) -> String? {
    HaiyinPaths.matchingWorkspaceName(for: path)
      ?? HaiyinPaths.matchingWorkspaceName(for: WorktreeManager.normalize(path))
  }

  /// `--project`：先认 config.json 里的工作区名（不分大小写），再当本地路径
  private static func resolveStartProject(_ raw: String) throws -> StartTarget {
    let list = configuredWorkspaces()
    if let hit = list.first(where: { $0.name == raw }) ?? list.first(where: { $0.name.lowercased() == raw.lowercased() }) {
      guard FileManager.default.fileExists(atPath: hit.path) else {
        throw HaiyinError.invalidArgument("工作区「\(hit.name)」的文件夹不存在：\(HaiyinPaths.pretty(hit.path))")
      }
      return StartTarget(path: hit.path, workspaceName: hit.name)
    }
    var path = HaiyinPaths.expand(raw)
    if !path.hasPrefix("/") {
      path = FileManager.default.currentDirectoryPath + "/" + path
    }
    path = (path as NSString).standardizingPath
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else {
      let names = list.map(\.name).joined(separator: "、")
      throw HaiyinError.invalidArgument("找不到项目「\(raw)」：既不是已配置的工作区名，也不是存在的文件夹\(names.isEmpty ? "" : "（已配置：\(names)）")")
    }
    let root = WorktreeManager.resolveMainRepo(for: path)?.mainRoot
    return StartTarget(path: path, workspaceName: workspaceName(forPath: root ?? path))
  }

  // MARK: - worktree（看 / 建 / 删副本，和 App、start 共用同一套逻辑）

  private static var worktreeUsage: String {
    HaiyinHelp.detail(for: "worktree") ?? ""
  }

  private static func handleWorktree(_ args: [String]) throws {
    guard let sub = args.first else {
      print(worktreeUsage)
      return
    }
    let parsed = parseOptions(Array(args.dropFirst()), valueFlags: ["--project", "--task"], boolFlags: ["--json", "--force", "--dry-run"])
    let jsonMode = parsed.flags.contains("--json")
    let base: String = try {
      if let p = parsed.values["--project"] { return try resolveStartProject(p).path }
      return FileManager.default.currentDirectoryPath
    }()
    guard let repo = WorktreeManager.resolveMainRepo(for: base) else {
      throw HaiyinError.invalidArgument("\(HaiyinPaths.pretty(base)) 不在 git 仓库里")
    }
    let projectName = workspaceName(forPath: repo.mainRoot) ?? repo.project

    switch sub {
    case "list", "ls":
      let items = try WorktreeManager.listWorktrees(repoPath: repo.mainRoot)
      if jsonMode {
        try printJSON(items)
        return
      }
      print("\(projectName)（\(HaiyinPaths.pretty(repo.mainRoot))，主分支 \(items.first?.baseBranch ?? "-")）")
      for w in items {
        var tags: [String] = []
        if w.isMain { tags.append("主文件夹") }
        if !w.exists { tags.append("目录不见了") }
        if w.merged { tags.append("已合并") }
        if w.hasOwnCommits == false { tags.append("还没提交过") }
        tags.append(w.dirtyCount > 0 ? "\(w.dirtyCount) 处改动" : "干净")
        if w.locked { tags.append("已锁") }
        print("  \(w.label) | \(HaiyinPaths.pretty(w.path)) | \(tags.joined(separator: " · "))")
      }
    case "ensure", "add":
      guard let rawTool = parsed.positionals.first, let tool = AccountTool(rawValue: rawTool.lowercased()) else {
        throw HaiyinError.invalidArgument(worktreeUsage)
      }
      guard let task = parsed.values["--task"] else { throw HaiyinError.invalidArgument(worktreeUsage) }
      let plan = parsed.flags.contains("--dry-run")
        ? try WorktreeManager.planWorktree(repoPath: repo.mainRoot, project: projectName, task: task, tool: tool.rawValue)
        : try WorktreeManager.ensureWorktree(repoPath: repo.mainRoot, project: projectName, task: task, tool: tool.rawValue)
      if jsonMode { try printJSON(plan) } else { print(plan.summary) }
    case "rm", "remove":
      guard let target = parsed.positionals.first else { throw HaiyinError.invalidArgument(worktreeUsage) }
      var path = HaiyinPaths.expand(target)
      if !path.hasPrefix("/") { path = FileManager.default.currentDirectoryPath + "/" + path }
      try WorktreeManager.removeWorktree(repoPath: repo.mainRoot, worktreePath: path, force: parsed.flags.contains("--force"))
      if jsonMode {
        try printJSON(["removed": path])
      } else {
        print("已删除副本 \(HaiyinPaths.pretty(path))（分支保留未动）")
      }
    default:
      throw HaiyinError.invalidArgument(worktreeUsage)
    }
  }

  // MARK: - iTerm2 标签与分屏

  private static var tabHelp: String {
    HaiyinHelp.detail(for: "tab") ?? ""
  }

  static func formatTabListLine(_ pane: TabManager.TabPane) -> String {
    let isHostedPty = pane.sessionId.map(PtyHostProtocol.isPtySessionId) ?? false
    if isHostedPty {
      let title = pane.tabTitle.isEmpty ? pane.name : pane.tabTitle
      let member = pane.member.map { "\($0.name)（\($0.id)）" } ?? "未绑定"
      let cwd = pane.cwd.isEmpty ? "未知目录" : pane.cwd
      return "pty  \(pane.sessionId ?? "未知分屏")  \(title)  \(cwd)  \(member)  \(pane.state?.rawValue ?? "未知状态")"
    }
    guard let tab = pane.tab else {
      return "窗口 \(pane.window)（无标签）"
    }
    guard let index = pane.pane else {
      return "\(pane.window).\(tab)  \(pane.tabTitle)（无分屏）"
    }
    let member = pane.member.map { "\($0.name)（\($0.id)）" } ?? "未绑定"
    let cwd = pane.cwd.isEmpty ? "未知目录" : pane.cwd
    return "\(pane.window).\(tab).\(index)  \(pane.sessionId ?? "未知分屏")  \(pane.tabTitle)  \(cwd)  \(member)  \(pane.state?.rawValue ?? "未知状态")"
  }

  static func hostedPtyFocusMessage(name: String, sessionId: String) -> String {
    "该会话在后台 PTY 运行（\(name)，\(sessionId)），请在海印单会话页查看或点『在终端打开』"
  }

  private static func handleTab(_ args: [String]) throws {
    if args.isEmpty {
      print(tabHelp)
      return
    }
    switch args[0] {
    case "list" where args.count == 1 || args == ["list", "--json"]:
      let panes = try TabManager.list()
      if args.count == 2 {
        try printJSON(panes)
      } else if panes.isEmpty {
        print("当前没有在线的后台 PTY 或 iTerm2 分屏。")
      } else {
        for pane in panes {
          print(formatTabListLine(pane))
        }
      }
    case "close" where args.count >= 2 && !args[1].hasPrefix("--"):
      let flags = args.dropFirst(2)
      guard Set(flags).count == flags.count, flags.allSatisfy({ $0 == "--force" || $0 == "--forget" }) else {
        throw HaiyinError.invalidArgument(tabHelp)
      }
      let forgotten = try TabManager.close(args[1], force: flags.contains("--force"), forget: flags.contains("--forget"))
      print("已关闭「\(args[1])」的分屏。")
      if !forgotten.isEmpty { print("已删除成员登记：\(forgotten.joined(separator: "、"))") }
    case "focus" where args.count == 2 && !args[1].hasPrefix("--"):
      let pane = try TabManager.focus(args[1])
      print("已切到 \(pane.coordinate)。")
    case "rename" where args.count == 3 && !args[1].hasPrefix("--"):
      try TabManager.rename(args[1], title: args[2])
      print("已将「\(args[1])」的分屏改名为「\(args[2])」。")
    default:
      throw HaiyinError.invalidArgument("用法\n\(tabHelp)")
    }
  }

  private static func handleFocus(_ args: [String]) throws {
    guard let query = args.first else {
      throw HaiyinError.invalidArgument("用法：haiyin focus <成员名或分屏ID>")
    }
    let list = try HaiyinCoordinator.who(includeOfflineMembers: false)
    guard let hit = HaiyinCoordinator.matchPresence(query: query, in: list), let pane = hit.pane else {
      throw HaiyinError.targetNotFound(query)
    }
    if pane.isHostedPty {
      print(hostedPtyFocusMessage(name: hit.name, sessionId: pane.sessionId))
      return
    }
    try ITermBridge.focus(sessionId: pane.sessionId)
    print("已切到 \(hit.name)（\(pane.coordinate)）。")
  }

  // MARK: - watch（监听收件箱与 hooks 事件流，给大脑 Claude 的 Monitor 盯进度用）

  private static func handleWatch(_ args: [String]) throws {
    let parsed = parseOptions(args, valueFlags: ["--interval", "--agents", "--inbox"], boolFlags: ["--all", "--json", "--verbose", "--from-now", "--once"])
    let interval = max(2, parsed.values["--interval"].flatMap(Int.init) ?? 45)
    let watchAll = parsed.flags.contains("--all")
    let jsonMode = parsed.flags.contains("--json")
    let verbose = parsed.flags.contains("--verbose")
    let fromNow = parsed.flags.contains("--from-now")
    let once = parsed.flags.contains("--once")
    var emitted = false
    let explicitAgents: Set<String>? = parsed.values["--agents"].map { raw in
      Set(raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
    }

    let timeFmt = DateFormatter()
    timeFmt.dateFormat = "HH:mm"

    // --inbox <成员>：监听聊天记录与 hooks 事件流，有新消息发给这位成员或工人状态变化时立刻输出一行
    let inbox: ChatInbox?
    var hookCursorFile: String? = nil
    if let who = parsed.values["--inbox"]?.trimmingCharacters(in: .whitespaces), !who.isEmpty {
      var names: Set<String> = [who]
      var memberID = who
      let members = MemberStore.load()
      if let hit = members.first(where: { $0.id == who }) ?? members.first(where: { $0.name == who }) {
        memberID = hit.id
        names.insert(hit.name)
      } else if let all = try? HaiyinCoordinator.who(includeOfflineMembers: true),
                let hit = all.first(where: { $0.id == who || $0.name == who }) {
        memberID = hit.id
        names.insert(hit.id)
        names.insert(hit.name)
      }
      inbox = try ChatInbox(memberID: memberID, memberNames: names, fromNow: fromNow)
      hookCursorFile = HaiyinPaths.stateDir + "/.hooks-watch-cursor-\(HaiyinPaths.sanitizeFileName(memberID)).json"
    } else {
      inbox = nil
    }

    let hookWatcher = HookEventWatcher(
      cursorFile: hookCursorFile,
      fromNow: inbox == nil ? true : fromNow
    )

    func reportStatus(_ t: StatusChange) throws {
      if let explicit = explicitAgents {
        guard explicit.contains(t.id) || explicit.contains(t.name) else { return }
      } else if !watchAll && (RoleStore.isBrain(t.role) || t.tool == .unknown) {
        return
      }
      let old = t.from
      let cur = t.state
      let isStop = (cur == .done || cur == .waiting || cur == .error || cur == .idle || cur == .off)
      guard verbose || isStop else { return }

      if jsonMode {
        struct WatchEvent: Codable {
          var ts: String
          var agent: String
          var name: String
          var from: String
          var to: String
          var delivered: Bool
          var waitingDetail: String?
          var errorDetail: String?
          var last: String?
        }
        let ev = WatchEvent(
          ts: HaiyinTime.iso(t.time),
          agent: t.id,
          name: t.name,
          from: old.label,
          to: cur.label,
          delivered: t.delivered,
          waitingDetail: cur == .waiting ? t.waitingDetail : nil,
          errorDetail: cur == .error ? t.errorDetail : nil,
          last: t.lastReply.map { String($0.prefix(160)) }
        )
        print(String(decoding: try JSONEncoder().encode(ev), as: UTF8.self))
      } else {
        let hhmm = timeFmt.string(from: t.time)
        let extra: String
        if cur == .error, let ed = t.errorDetail, !ed.isEmpty {
          extra = " · 报错:\(ed)"
        } else if t.delivered {
          extra = " · 已交付"
        } else if cur == .waiting, let wd = t.waitingDetail, !wd.isEmpty {
          extra = " · 等批准:\(wd)"
        } else {
          extra = ""
        }
        print("\(hhmm) \(t.id): \(old.label) -> \(cur.label)\(extra)")
      }
      guard fflush(stdout) == 0, ferror(stdout) == 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
      }
      emitted = true
    }

    func flushInbox() throws {
      try inbox?.poll(onStatus: { _ in }) { item in
        if let ref = item.message.ask, ref.isAnswer {
          let body = ChatStore.fullText(of: item.message)
          if jsonMode {
            let event = ["event": "askAnswered", "ts": item.message.ts, "id": ref.id,
                         "project": ref.project, "text": body, "body": ref.path]
            print(String(decoding: try JSONEncoder().encode(event), as: UTF8.self))
          } else {
            print(ref.watchLine(body: body))
          }
        } else if jsonMode {
          struct InboxEvent: Codable {
            var ts: String
            var event = "inbox"
            var room: String
            var kind: ChatKind
            var seq: Int
            var from: String
            var text: String
            var body: String
          }
          let ev = InboxEvent(
            ts: HaiyinTime.nowISO(),
            room: item.room,
            kind: item.kind,
            seq: item.message.seq,
            from: item.message.from,
            text: String(ChatStore.fullText(of: item.message).prefix(160)),
            body: item.bodyPath
          )
          print(String(decoding: try JSONEncoder().encode(ev), as: UTF8.self))
        } else {
          let flat = ChatStore.fullText(of: item.message)
            .split(whereSeparator: \.isNewline).joined(separator: " ")
          let preview = flat.count > 60 ? String(flat.prefix(60)) + "…" : flat
          let kindText = item.kind == .group ? "群聊" : "私聊"
          print("\(timeFmt.string(from: Date())) 新\(kindText) \(item.room) 第 \(item.message.seq) 条 来自 \(item.message.from)：\(preview) → \(HaiyinPaths.pretty(item.bodyPath))")
        }
        guard fflush(stdout) == 0, ferror(stdout) == 0 else {
          throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        emitted = true
      }
    }

    // 统一由文件监听驱动：收件箱消息 + ~/.haiyin/hooks/events-*.jsonl 新增行，毫秒级唤醒，不再轮询会话文件；
    // 每隔 interval 秒仅做一次轻量进程存活检查（发现无 SessionEnd 的强退/关分屏时补报 -> off）。
    try HaiyinPaths.ensureDir(HaiyinPaths.hooksDir)
    let monitor = InboxMonitor()
    monitor.refresh()
    try flushInbox()
    if once && emitted { return }
    try hookWatcher.poll(onChange: reportStatus)
    if once && emitted { return }

    var lastLivenessCheck = Date()
    var lastError: String?
    while true {
      let elapsed = Date().timeIntervalSince(lastLivenessCheck)
      let waitSec = max(1.0, TimeInterval(interval) - elapsed)
      monitor.wait(seconds: waitSec)
      monitor.refresh()
      try flushInbox()
      if once && emitted { return }
      try hookWatcher.poll(onChange: reportStatus)
      if once && emitted { return }

      if Date().timeIntervalSince(lastLivenessCheck) >= TimeInterval(interval) {
        lastLivenessCheck = Date()
        do {
          let panes = try ITermBridge.listPanes(timeout: 5)
          if lastError != nil {
            print("recovered")
            fflush(stdout)
            lastError = nil
          }
          let scan = ProcessScanner.aiProcessesByPane(panes)
          if scan.consistent {
            try hookWatcher.checkOfflineDrops(
              livePaneIds: Set(panes.map(\.sessionId)),
              liveProcessesByPane: scan.byPane,
              reverifyProcessAlive: { paneId in
                // 避免 AppleScript / 进程表瞬时抖动导致活着的 AI 进程被误报 working -> off：
                // 隔 0.4 秒直接按内核进程表 ITERM_SESSION_ID 复核一次。
                Thread.sleep(forTimeInterval: 0.4)
                return ProcessScanner.liveAIProcessesBySessionId()[paneId] != nil
              },
              onChange: reportStatus
            )
          }
          if once && emitted { return }
        } catch HaiyinError.itermNotRunning {
          if lastError != "iterm-not-running" {
            print("iterm-not-running")
            fflush(stdout)
            lastError = "iterm-not-running"
          }
        } catch {
          // stdout 管道断开等致命错误直接抛给外层退出
          if let posix = error as? POSIXError, posix.code == .EPIPE { throw error }
          let msg = error.localizedDescription
          if lastError != msg {
            print("error: \(msg)")
            fflush(stdout)
            lastError = msg
          }
        }
      }
    }
  }

  // MARK: - skill（装到各家 AI 的 Skill 软链接管理、编写说明与校验）

  private static func handleSkill(_ args: [String]) throws -> Int32 {
    guard let sub = args.first else {
      throw HaiyinError.invalidArgument("用法：haiyin skill <list|link|unlink|guide|check> ...")
    }
    let rest = Array(args.dropFirst())

    switch sub {
    case "list", "ls":
      let jsonMode = rest.contains("--json")
      let items = SkillLinks.list()
      if jsonMode {
        let data = try JSONEncoder().encode(items)
        var rows = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] ?? []
        for i in rows.indices {
          rows[i]["workspace"] = items[i].workspace as Any
          rows[i]["displayName"] = items[i].displayName as Any
          rows[i]["description"] = items[i].descriptionText as Any
          rows[i]["bundled"] = items[i].isBundled
        }
        print(String(decoding: try JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys]), as: UTF8.self))
        return 0
      }
      if items.isEmpty {
        print("还没有通过海印登记任何 AI 技能。")
        print("用法：haiyin skill link <含 SKILL.md 的文件夹> [--name <名字>]")
        return 0
      }
      for item in items {
        let statusTag: String
        switch item.status {
        case .ok: statusTag = "正常"
        case .broken: statusTag = "未找到（目录不存在）"
        case .partial: statusTag = "链接不完整"
        case .missingSkillFile: statusTag = "缺少 SKILL.md"
        }
        let agentsMark = item.agentsLinked ? "✓" : "✗"
        let claudeMark = item.claudeLinked ? "✓" : "✗"
        let openCodeMark = item.openCodeLinked ? "✓" : "✗"
        let sourceMark = item.sourceExists ? (item.skillFileExists ? "✓" : "缺 SKILL.md") : "✗ 未找到"
        let sourceDisplay = SkillLinks.prettyPath(item.sourcePath)
        let title = item.displayName.map { "\($0) (\(item.name))" } ?? item.name
        let bundledTag = item.isBundled ? " [自带]" : ""
        print("\(title)\(bundledTag) | \(statusTag) | 原件: \(sourceDisplay) [\(sourceMark)] | ~/.agents/skills: \(agentsMark) | ~/.claude/skills: \(claudeMark) | ~/.config/opencode/skills: \(openCodeMark)")
        if let issue = item.agentsIssue {
          print("  ⚠︎ ~/.agents/skills/\(item.name)：\(issue)")
        }
        if let issue = item.claudeIssue {
          print("  ⚠︎ ~/.claude/skills/\(item.name)：\(issue)")
        }
        if let issue = item.openCodeIssue { print("  ⚠︎ ~/.config/opencode/skills/\(item.name)：\(issue)") }
      }
      return 0

    case "link":
      var jsonMode = false
      var explicitName: String?
      var positionals: [String] = []
      var i = 0
      while i < rest.count {
        let arg = rest[i]
        if arg == "--json" {
          jsonMode = true
          i += 1
        } else if arg == "--name" {
          guard i + 1 < rest.count else {
            throw HaiyinError.invalidArgument("--name 后面需要提供 Skill 名字")
          }
          explicitName = rest[i + 1]
          i += 2
        } else if arg == "--" {
          positionals.append(contentsOf: rest[(i + 1)...])
          break
        } else if arg.hasPrefix("-") {
          throw HaiyinError.invalidArgument("未知选项：\(arg)\n用法：haiyin skill link <含 SKILL.md 的文件夹> [--name <名字>] [--json]")
        } else {
          positionals.append(arg)
          i += 1
        }
      }
      guard positionals.count == 1 else {
        throw HaiyinError.invalidArgument("用法：haiyin skill link <含 SKILL.md 的文件夹> [--name <名字>] [--json]")
      }
      let result = try SkillLinks.link(sourcePath: positionals[0], name: explicitName)
      if jsonMode {
        try printJSON(result)
      } else {
        print("已安装 Skill「\(result.name)」到各家 AI：")
        print("  原件：\(SkillLinks.prettyPath(result.sourcePath))")
        print("  ✓ \(SkillLinks.prettyPath(result.agentsPath))")
        print("  ✓ \(SkillLinks.prettyPath(result.claudePath))")
        print("  ✓ \(SkillLinks.prettyPath(result.openCodePath))")
      }
      return 0

    case "unlink":
      var jsonMode = false
      var positionals: [String] = []
      for arg in rest {
        if arg == "--json" {
          jsonMode = true
        } else if arg.hasPrefix("-") {
          throw HaiyinError.invalidArgument("未知选项：\(arg)\n用法：haiyin skill unlink <名字> [--json]")
        } else {
          positionals.append(arg)
        }
      }
      guard positionals.count == 1 else {
        throw HaiyinError.invalidArgument("用法：haiyin skill unlink <名字> [--json]")
      }
      let result = try SkillLinks.unlink(name: positionals[0])
      if jsonMode {
        try printJSON(result)
      } else {
        var removed: [String] = []
        if result.removedAgentsLink { removed.append("~/.agents/skills/\(result.name)") }
        if result.removedClaudeLink { removed.append("~/.claude/skills/\(result.name)") }
        if result.removedOpenCodeLink { removed.append("~/.config/opencode/skills/\(result.name)") }
        let removedText = removed.isEmpty ? "（两处软链接原本就不存在）" : "（已删软链：\(removed.joined(separator: "、"))）"
        print("已卸载 Skill「\(result.name)」\(removedText)")
        print("  原件保留未动：\(SkillLinks.prettyPath(result.sourcePath))")
        for note in result.skippedNotes {
          print("  ⚠︎ \(note)")
        }
      }
      return 0

    case "guide":
      guard rest.isEmpty else {
        throw HaiyinError.invalidArgument("未知参数：\(rest.joined(separator: " "))\n用法：haiyin skill guide")
      }
      print(try BundledSkills.loadGuideText())
      return 0

    case "check":
      var jsonMode = false
      var targets: [String] = []
      var i = 0
      while i < rest.count {
        let arg = rest[i]
        if arg == "--json" {
          jsonMode = true
          i += 1
        } else if arg == "--" {
          targets.append(contentsOf: rest[(i + 1)...])
          break
        } else if arg.hasPrefix("-") {
          throw HaiyinError.invalidArgument("未知选项：\(arg)\n用法：haiyin skill check [路径…] [--json]")
        } else {
          targets.append(arg)
          i += 1
        }
      }
      let report = SkillChecker.check(paths: targets)
      if jsonMode {
        try printJSON(report)
      } else if report.ok {
        print("全部通过（检查了 \(report.checkedSkills) 个技能、\(report.checkedCards) 张卡片）")
      } else {
        print("发现 \(report.issues.count) 个问题（检查了 \(report.checkedSkills) 个技能、\(report.checkedCards) 张卡片）：")
        for (idx, issue) in report.issues.enumerated() {
          print("\(idx + 1). [\(issue.file)] \(issue.message)")
          print("   怎么改：\(issue.suggestion)")
        }
      }
      return report.ok ? 0 : 1

    default:
      throw HaiyinError.invalidArgument("未知 skill 子命令：\(sub)（可选 list / link / unlink / guide / check）")
    }
  }

  // MARK: - account（多账号管理：list / add / rm / save）

  private static func handleAccount(_ args: [String]) throws {
    guard let sub = args.first else {
      throw AccountError("用法：haiyin account <list|login|add|rm|save> ...")
    }
    let rest = Array(args.dropFirst())
    let jsonMode = rest.contains("--json")

    switch sub {
    case "model":
      try ModelRunner.launch(rest)
    case "list", "ls":
      let noKeychain = rest.contains("--no-keychain")
      let snap = AccountManager.listAll(checkKeychain: !noKeychain)
      if jsonMode {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(snap)
        print(String(decoding: data, as: UTF8.self))
        return
      }
      let usage = AccountManager.loadCachedUsage()
      for tool in [AccountTool.claude, .codex, .agy] {
        if tool != .claude { print("") }
        let profiles = AccountManager.withCachedIdentity(
          snap.profiles(for: tool), usage: usage[tool], allowCachedEmail: noKeychain
        )
        printAccountToolSection(tool, items: profiles)
        if tool == .agy && !noKeychain {
          if let current = profiles.first(where: \.isCurrent) {
            print("  钥匙串当前：\(current.displayName(in: profiles))（标 *）")
          } else if snap.agyHasUnsavedLogin {
            print("  钥匙串当前：未保存的登录（可用 haiyin account save agy 名字 保存）")
          } else {
            print("  钥匙串当前：未登录")
          }
        }
      }
      print("\n代理（agy、codex 和额度查询）：\(snap.proxy.isEmpty ? "关闭" : snap.proxy)\(snap.proxyFromEnv ? "（来自环境变量）" : "")")
      if snap.lmStudio.enabled {
        let modelNote = snap.lmStudio.defaultModel.isEmpty ? "" : " · 默认模型 \(snap.lmStudio.defaultModel)"
        print("本地模型（LM Studio）：已启用（\(snap.lmStudio.baseURL)\(modelNote)）")
      }

    case "login":
      guard let rawTool = rest.first, let tool = AccountTool(rawValue: rawTool) else {
        throw AccountError("用法：haiyin account login <claude|codex|agy> [档案名] [额外参数...]")
      }
      let params = rest.dropFirst()
      let name = params.first.flatMap { $0.hasPrefix("-") ? nil : $0 }
      let extra = Array(params.dropFirst(name != nil || params.first == "--" ? 1 : 0))
      switch tool {
      case .claude: try ClaudeAccounts.login(name, rest: extra)
      case .codex: try CodexAccounts.login(name, rest: extra)
      case .agy: try AgyAccounts.login(name, rest: extra)
      }

    case "add":
      guard let rawTool = rest.first, let tool = AccountTool(rawValue: rawTool) else {
        throw AccountError("用法：haiyin account add <claude|codex|agy> [档案名] [额外参数...]")
      }
      let params = rest.dropFirst()
      let name = params.first.flatMap { $0.hasPrefix("-") ? nil : $0 }
      let extra = Array(params.dropFirst(name != nil || params.first == "--" ? 1 : 0))
      switch tool {
      case .claude: try ClaudeAccounts.add(name, rest: extra)
      case .codex: try CodexAccounts.add(name, rest: extra)
      case .agy: try AgyAccounts.add(name, rest: extra)
      }

    case "rm", "remove":
      guard rest.count >= 2, let tool = AccountTool(rawValue: rest[0]) else {
        throw AccountError("用法：haiyin account rm <claude|codex|agy> <邮箱或档案名>")
      }
      let (profile, displayName) = try AccountManager.profileForRemoval(rest[1], tool: tool)
      switch tool {
      case .claude:
        try ClaudeAccounts.remove(profile.name)
      case .codex:
        try CodexAccounts.remove(profile.name)
      case .agy:
        try AgyAccounts.remove(profile.name)
      }
      print("已删除 \(tool.rawValue) 账号档案「\(displayName)」。")

    case "save":
      guard rest.first == "agy" else {
        throw AccountError("用法：haiyin account save agy <名字> [--force]（claude 和 codex 档案用 account add）")
      }
      let saveArgs = Array(rest.dropFirst())
      let force = saveArgs.contains("--force")
      guard let name = saveArgs.first(where: { !$0.hasPrefix("-") }) else {
        throw AccountError("用法：haiyin account save agy <名字> [--force]")
      }
      let email = try AgyAccounts.save(name: name, force: force)
      print("已保存 agy 账号「\(email ?? "未能识别邮箱")」。")

    default:
      throw AccountError("未知 account 子命令：\(sub)（可选 list / login / add / rm / save）")
    }
  }

  private static func printAccountToolSection(_ tool: AccountTool, items: [AccountProfileInfo]) {
    print(tool.rawValue)
    let dateFormat = DateFormatter()
    dateFormat.dateFormat = "MM-dd HH:mm"
    for item in items {
      let mark = tool == .agy && item.isCurrent ? "*" : " "
      let primary = item.isDefault ? "（主账号）" : ""
      let updated = item.updatedAt.map { "  凭据更新 \(dateFormat.string(from: $0))" } ?? ""
      print("  \(mark) \(item.displayName(in: items))\(primary)\(updated)")
    }
    if items.isEmpty || (items.count == 1 && items[0].isDefault) {
      print("  （用 haiyin account add \(tool.rawValue) 添加账号）")
    }
  }

  // MARK: - usage（三家额度汇总，保留 clix / Quotlet 使用的旧字段）

  private static func handleUsage(_ args: [String]) throws {
    var selected: [AccountTool] = []
    var jsonMode = false
    var maxAge: TimeInterval = 90
    var i = 0
    while i < args.count {
      let arg = args[i]
      switch arg {
      case "--json": jsonMode = true
      case "--refresh": maxAge = 0
      case "--max-age":
        guard i + 1 < args.count, let v = Double(args[i + 1]), v >= 0 else {
          throw AccountError("--max-age 后面需要秒数")
        }
        maxAge = max(60, v)
        i += 1
      default:
        guard let tool = AccountTool(rawValue: arg) else {
          throw AccountError("用法：haiyin usage [claude|codex|agy] [--json] [--refresh] [--max-age 秒]")
        }
        if !selected.contains(tool) { selected.append(tool) }
      }
      i += 1
    }
    // 「设置 → 权限」里停用的工具不查（T160）
    let disabled = HaiyinPaths.disabledTools()
    for tool in selected where disabled.contains(tool.rawValue) {
      FileHandle.standardError.write(Data("haiyin: \(tool.rawValue) 已在设置里停用，跳过\n".utf8))
    }
    let tools = (selected.isEmpty ? AccountTool.allCases : selected).filter { !disabled.contains($0.rawValue) }
    let reports = tools.isEmpty ? [] : try AccountManager.fetchUsage(tools: tools, maxAge: maxAge)

    if jsonMode {
      let data = try JSONSerialization.data(
        withJSONObject: AccountUsageOutput.json(reports),
        options: [.prettyPrinted, .sortedKeys]
      )
      print(String(decoding: data, as: UTF8.self))
      return
    }

    let f = DateFormatter()
    f.dateFormat = "HH:mm:ss"
    for (index, (tool, report)) in reports.enumerated() {
      if index > 0 { print("") }
      print(tool.rawValue)
      if report.accounts.isEmpty {
        print("  （还没有档案）")
        continue
      }
      let profiles = report.accounts.map { account in
        var profile = AccountProfileInfo(tool: tool, name: account.profile, email: account.email)
        profile.plan = account.plan
        return profile
      }
      for (a, profile) in zip(report.accounts, profiles) {
        let mark = tool == .agy && a.profile == report.keychainProfile ? "*" : " "
        let when = a.observedAt.map { "（\(f.string(from: $0)) 更新）" } ?? ""
        let name = profile.displayName(in: profiles)
        let plan = name == profile.loginEmail ? (a.plan.map { " · \($0)" } ?? "") : ""
        print("  \(mark) \(name)\(plan)  \(when)")
        let lines: [String]
        switch tool {
        case .claude: lines = ClaudeUsageCollector.describe(a.usage)
        case .agy: lines = AgyUsageCollector.describe(a.usage)
        case .codex: lines = CodexUsageCollector.describe(a.usage)
        }
        for line in lines { print("      \(line)") }
        if let error = a.error { print("      ⚠︎ \(error)") }
      }
    }
  }

  // MARK: - proxy（新电脑默认关闭 off）

  private static func handleProxy(_ args: [String]) throws {
    let jsonMode = args.contains("--json")
    let sub = args.first(where: { !$0.hasPrefix("-") })

    switch sub {
    case nil, "status":
      let env = ProcessInfo.processInfo.environment
      let effective = AccountConfig.effectiveProxy(env: env)
      let fromEnv = env["HAIYIN_PROXY"] != nil || env["CLIX_PROXY"] != nil
      if jsonMode {
        struct ProxyStatus: Codable {
          var proxy: String
          var enabled: Bool
          var fromEnv: Bool
        }
        try printJSON(ProxyStatus(proxy: effective, enabled: !effective.isEmpty, fromEnv: fromEnv))
      } else {
        print("代理：\(effective.isEmpty ? "关闭" : effective)")
        if fromEnv { print("（来自环境变量 HAIYIN_PROXY / CLIX_PROXY）") }
      }
    case "set":
      let positional = args.filter { !$0.hasPrefix("-") }
      guard positional.count >= 2 else {
        throw AccountError("用法：haiyin proxy set http://主机:端口（支持 http/https/socks5）")
      }
      try AccountManager.setProxy(positional[1])
      print("代理已设为 \(positional[1])")
    case "off":
      try AccountManager.turnOffProxy()
      print("代理已关闭（跟随系统网络设置）")
    default:
      throw AccountError("用法：haiyin proxy [status | set 地址 | off] [--json]")
    }
  }

  // MARK: - 通用输出与参数解析

  private struct ParsedArgs {
    var positionals: [String] = []
    var values: [String: String] = [:]
    var flags: Set<String> = []
  }

  private static func parseOptions(_ args: [String], valueFlags: Set<String>, boolFlags: Set<String>) -> ParsedArgs {
    var out = ParsedArgs()
    var i = 0
    while i < args.count {
      let a = args[i]
      if a == "--" {
        out.positionals.append(contentsOf: args[(i + 1)...])
        break
      }
      if valueFlags.contains(a), i + 1 < args.count {
        out.values[a] = args[i + 1]
        i += 2
        continue
      }
      if boolFlags.contains(a) {
        out.flags.insert(a)
        i += 1
        continue
      }
      out.positionals.append(a)
      i += 1
    }
    return out
  }

  private static func printOutcome(_ outcome: HaiyinCoordinator.SayOutcome, created: Bool) {
    let verb = created ? "已创建并记录邀请" : "已记录"
    let headerTag: String
    if outcome.kind == .group {
      if ChatStore.isGlobalRoom(outcome.room) {
        let proj = outcome.message.project.flatMap { $0.isEmpty ? nil : "·\($0)" } ?? ""
        headerTag = "AI 群\(proj)"
      } else if ChatStore.isWechatflowRoom(outcome.room) {
        headerTag = "微信流"
      } else {
        let isProject = !created && ChatStore.loadMeta(room: outcome.room, kind: .group)?.isProjectGroup == true
        headerTag = "\(isProject ? "项目群" : "跨项目群")·\(outcome.room)"
      }
    } else {
      headerTag = "私聊·\(outcome.room)"
    }
    let mentions = outcome.message.mentions ?? []
    let atText = created ? "" : (mentions.isEmpty ? "（没 @ 任何人，只存档）" : "，@" + mentions.joined(separator: " @"))
    print("\(verb) [\(headerTag)] 第 \(outcome.message.seq) 条\(atText)")
    if let file = outcome.message.file {
      print("  长文已存：\((ChatStore.bodyFilePath(file) as NSString).abbreviatingWithTildeInPath)")
    }
    for d in outcome.deliveries {
      let note = d.note.map { "（\($0)）" } ?? ""
      if d.delivered {
        print("  ✓ 已投递 → \(d.target)\(note)")
      } else if d.inbox {
        print("  📥 已存，待大脑读取 → \(d.target)\(note)")
      } else if d.queued {
        print("  ⏳ 已入队，待对方空闲自动投递 → \(d.target)：\(d.error ?? d.state.label)\(note)")
      } else {
        print("  ✗ 投递失败 → \(d.target)：\(d.error ?? d.state.label)\(note)")
      }
    }
  }

  private static func printJSON<T: Encodable>(_ value: T) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    let data = try encoder.encode(value)
    if let str = String(data: data, encoding: .utf8) {
      print(str)
    }
  }

  private static func printErr(_ msg: String) {
    FileHandle.standardError.write(Data((msg + "\n").utf8))
  }
}

@main
enum HaiyinMain {
  static func main() {
    exit(HaiyinCLI.run(CommandLine.arguments))
  }
}
