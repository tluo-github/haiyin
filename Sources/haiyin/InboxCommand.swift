import AccountCore
import HaiyinCore
import Foundation

final class InboxCommand {
  private let store = InboxStore()
  private let deadline: TimeInterval

  private init(timeout: TimeInterval) {
    deadline = ProcessInfo.processInfo.systemUptime + timeout - 0.5
  }
  private let lock = NSLock()
  private var ready = false

  func remaining() throws -> TimeInterval {
    let seconds = deadline - ProcessInfo.processInfo.systemUptime
    guard seconds > 0.1 else { throw HaiyinError.invalidArgument("收件超时，请查看海印最近收件") }
    return seconds
  }

  private static func failure(_ reason: String, json: Bool, code: Int32 = 1) -> Int32 {
    let message = "收件失败：" + reason
    if json {
      let result: [String: Any] = ["ok": false, "pending": false, "error": message, "warnings": [String]()]
      if var data = try? JSONSerialization.data(withJSONObject: result) {
        data.append(10)
        FileHandle.standardOutput.write(data)
      }
    }
    FileHandle.standardError.write(Data((message + "\n").utf8))
    return code
  }

  static func run(_ args: [String], resume: Bool) -> Int32 {
    let json = !resume && args.prefix(while: { $0 != "--" }).contains("--json")
    do {
      return try execute(args, resume: resume, json: json)
    } catch HaiyinError.itermNotRunning {
      return failure("iTerm2 未就绪，请检查安装和自动化授权后重试", json: json, code: 4)
    } catch let error as AccountError {
      return failure(error.description, json: json)
    } catch {
      return failure(error.localizedDescription, json: json)
    }
  }

  private static func execute(_ args: [String], resume: Bool, json: Bool) throws -> Int32 {
    if !resume && (args == ["--help"] || args == ["-h"]) {
      if let text = HaiyinHelp.detail(for: "inbox") { print(text) }
      return 0
    }
    // 外部收件仍限时 10 秒。面板续办（含在线等待或离线恢复）单独留足时间。
    let timeout: TimeInterval = resume ? max(HaiyinCoordinator.sayTimeLimit + 10, 45) : 10
    let command = InboxCommand(timeout: timeout)
    // 文件系统或系统授权挂起时也必须及时还给调用方控制权。
    let watchdog = DispatchWorkItem {
      let code: Int32 = command.lock.withLock { command.ready ? 1 : 4 }
      _exit(failure("收件超时，请检查 iTerm2 和最近收件记录", json: json, code: code))
    }
    DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog)
    defer { watchdog.cancel() }
    if resume {
      // _inbox-pick <编号> <技能，空串 = AI 自选> [--agent <工具>] [--account <档案名>] [--continue <成员ID>] [--conversation <会话ID>]
      guard args.count >= 2, args.count % 2 == 0, let id = UUID(uuidString: args[0]) else {
        throw HaiyinError.invalidArgument("缺少收件编号或选择")
      }
      var picks = [String: String]()
      for pair in stride(from: 2, to: args.count, by: 2) {
        guard ["--agent", "--account", "--continue", "--conversation"].contains(args[pair]) else {
          throw HaiyinError.invalidArgument("未知参数：\(args[pair])")
        }
        picks[args[pair]] = args[pair + 1]
      }
      if let agent = picks["--agent"], !InboxOptions.agents.contains(agent) {
        throw HaiyinError.invalidArgument("无法识别收件工具：\(agent)")
      }
      let file = command.store.state.appendingPathComponent(id.uuidString + ".accepted")
      let request = try InboxRequest.read(file, stage: .accepted, in: command.store)
      try request.move(.accepted, to: .running, in: command.store)
      do {
        try command.ensureITerm()
        try command.process(
          request.manifest,
          requestID: request.id,
          picked: args[1],
          previous: picks["--continue"].flatMap { $0.isEmpty ? nil : $0 },
          conversationId: picks["--conversation"].flatMap { $0.isEmpty ? nil : $0 },
          agent: picks["--agent"],
          account: picks["--account"].flatMap { $0.isEmpty ? nil : $0 },
          json: true
        )
        try? FileManager.default.removeItem(at: request.url(.running, in: command.store))
      } catch {
        try? request.move(.running, to: .accepted, in: command.store)
        throw error
      }
    } else {
      let options = try InboxOptions(args)
      try command.ensureITerm()
      let manifest = try command.store.receive(options)
      let presences = (try? HaiyinCoordinator.who(includeOfflineMembers: true, paneTimeout: min(2.5, try command.remaining()))) ?? []
      let members = (try? MemberStore.loadChecked()) ?? []
      command.store.bindSessions(members)
      let memories = (try? command.store.memories()) ?? []
      let logs = command.store.logEntries()
      let listing = InboxSessionFinder.list(
        source: options.source,
        chat: options.chat,
        materialDirectory: manifest.directory.path,
        presences: presences,
        members: members,
        memories: memories,
        logEntries: logs
      )
      let memory = memories.first { $0.source == options.source && $0.chat == options.chat }
      let defaultCandidate = listing.defaultCandidate
      let automatic = options.pick == .new && options.skill == nil && memory != nil
      let automaticMember = automatic ? defaultCandidate?.memberId : nil
      try command.handoff(manifest, automatic: automatic, automaticMember: automaticMember)
      command.printPending(manifest, defaultMember: defaultCandidate?.memberId, json: options.json)
    }
    return 0
  }

  private func open(_ args: [String]) throws {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    p.arguments = args
    p.standardOutput = FileHandle.nullDevice
    try p.run()
    p.waitUntilExit()
    guard p.terminationStatus == 0 else { throw HaiyinError.invalidArgument("无法打开应用，请检查安装位置") }
  }

  private func ensureITerm() throws {
    if !ProcessScanner.isITermRunning() {
      do { try open(["-g", "-b", "com.googlecode.iterm2"]) }
      catch { throw HaiyinError.itermNotRunning }
    }
    let until = min(deadline - 1, ProcessInfo.processInfo.systemUptime + 5)
    repeat {
      if ProcessScanner.isITermRunning(), (try? ITermBridge.listPanes(timeout: 1)) != nil {
        lock.withLock { ready = true }
        return
      }
      Thread.sleep(forTimeInterval: 0.15)
    } while ProcessInfo.processInfo.systemUptime < until
    throw HaiyinError.itermNotRunning
  }

  private func handoff(_ manifest: InboxManifest, automatic: Bool, automaticMember: String?) throws {
    let request = InboxRequest(
      manifest: manifest,
      expires: Date().addingTimeInterval(try remaining()),
      automatic: automatic,
      automaticMember: automaticMember
    )
    try request.save(in: store)
    let waiting = request.url(.waiting, in: store)
    defer { try? FileManager.default.removeItem(at: waiting) }
    let bundle = Bundle.main.executableURL?.resolvingSymlinksInPath().deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
    let app = bundle.flatMap { $0.pathExtension == "app" ? $0.path : nil } ?? "/Applications/海印.app"
    try open(["-a", app, waiting.path])
    while Date() < request.expires {
      // App 原子移走请求即为回执。即便用户立即取消或确认，也不会错过回执。
      if !FileManager.default.fileExists(atPath: waiting.path) { return }
      Thread.sleep(forTimeInterval: 0.04)
    }
    do { try FileManager.default.removeItem(at: waiting) }
    catch CocoaError.fileNoSuchFile { return }
    throw HaiyinError.invalidArgument("海印未及时确认收件，请检查应用版本")
  }

  private func printPending(_ manifest: InboxManifest, defaultMember: String?, json: Bool) {
    let directory = manifest.directory.path
    if json {
      let result: [String: Any] = ["ok": true, "pending": true, "agent": manifest.agent as Any, "account": NSNull(),
        "skill": NSNull(), "skillSource": NSNull(), "workspace": NSNull(), "inboxDir": directory,
        "member": NSNull(), "memberId": defaultMember as Any, "sessionMode": defaultMember == nil ? "new" : "continue",
        "warnings": [String]()]
      if let data = try? JSONSerialization.data(withJSONObject: result, options: [.sortedKeys, .withoutEscapingSlashes]) {
        print(String(decoding: data, as: UTF8.self))
      }
    } else {
      print("已收件，海印正在处理")
      print(directory)
    }
  }

  private func process(_ manifest: InboxManifest, requestID: UUID, picked: String,
                       previous: String?, conversationId: String?, agent pickedAgent: String?, account pickedAccount: String?, json: Bool) throws {
    let directory = manifest.directory
    let source = manifest.source
    let chat = manifest.chat
    let mode = previous == nil ? "new" : "continue"
    var warnings = [String]()
    let choice: InboxResolver
    var row: InboxMemory
    var session: InboxSession

    if let previous {
      let presences = try HaiyinCoordinator.who(includeOfflineMembers: true)
      let members = try MemberStore.loadChecked()
      store.bindSessions(members)
      let memories = try store.memories()
      var target = try InboxSessionTarget.resolve(
        memberId: previous,
        expectedConversationId: conversationId,
        source: source,
        chat: chat,
        presences: presences,
        members: members,
        memories: memories
      )
      guard let tool = AccountTool(rawValue: target.agent), let ai = AITool(rawValue: target.agent) else {
        throw HaiyinError.invalidArgument("无法识别已有会话的工具：\(target.agent)")
      }
      let chatMemory = memories.first { $0.source == source && $0.chat == chat }
      choice = InboxResolver(continuing: chatMemory, workspace: target.workspace)
      let previousFiles = store.previousFiles(forMember: target.memberId, source: source, chat: chat, excluding: requestID)
      let prompt = manifest.continuationPrompt(previousFiles: previousFiles, targetWorkspace: target.workspace)
      switch try target.session.route(agent: target.agent, presences: presences) {
      case .say:
        let outcome = try HaiyinCoordinator.say(target: nil, mentions: [target.memberId], body: prompt,
                                              explicitFrom: "user", inboxSession: target.session)
        guard let report = outcome.deliveries.first, report.delivered || report.queued else {
          throw HaiyinError.invalidArgument(outcome.deliveries.first?.error ?? "未确认送达，请先查看原会话")
        }
      case .resume:
        guard let file = target.session.sessionFile else {
          throw HaiyinError.invalidArgument("找不到上次的会话文件，请开个新会话")
        }
        let receipt = DeliveryProbe.ResumeReceipt(file: file, tool: ai)
        target.session.pane = try launch(manifest, tool: tool, account: target.account, workspace: target.workspace,
                                         member: target.memberId, prompt: prompt, restoring: target.session,
                                         titleOverride: target.name)
        let until = Date().addingTimeInterval(min(25, try remaining()))
        while !receipt.received(prompt) {
          guard Date() < until else {
            throw HaiyinError.invalidArgument("未能确认原会话恢复并收到材料，请先查看新标签，避免重复发送")
          }
          Thread.sleep(forTimeInterval: 0.25)
        }
      }
      target.session.usedAt = HaiyinTime.nowISO()
      if var existingMemory = chatMemory {
        existingMemory.agent = target.agent
        existingMemory.account = target.account
        if existingMemory.skill.isEmpty, let skill = target.rememberedSkill {
          existingMemory.skill = skill
        }
        existingMemory.updatedAt = target.session.usedAt
        row = existingMemory
      } else {
        row = InboxMemory(
          source: source,
          chat: chat,
          skill: target.rememberedSkill ?? "",
          agent: target.agent,
          account: target.account
        )
        row.updatedAt = target.session.usedAt
      }
      session = target.session
    } else {
      let agent = pickedAgent ?? manifest.agent ?? "claude"
      let allCards = CardStore.loadAll(enabledPacks: nil).cards
      choice = try InboxResolver(specified: nil, pick: .never, picked: picked,
        memory: store.memory(source, chat), skills: InboxResolver.installed(agent),
        cards: allCards, materialDirectory: directory.path)
      warnings = choice.warnings
      guard let workspace = choice.workspace, let tool = AccountTool(rawValue: agent) else {
        throw HaiyinError.invalidArgument("无法识别收件工具或工作目录")
      }
      let member = agent + "-inbox-" + UUID().uuidString.prefix(12).lowercased()
      let pane = try launch(manifest, tool: tool, account: pickedAccount, workspace: workspace, member: member,
                            prompt: manifest.prompt(directory: directory.path, skill: choice.skill, card: choice.card))
      session = InboxSession(member: member, workspace: workspace, pane: pane)
      row = InboxMemory(source: source, chat: chat, skill: choice.skill ?? "", agent: agent, account: pickedAccount)
    }

    row.session = session
    do {
      try store.update(row)
      if previous == nil, row.agent == "claude", choice.skill == nil {
        try InboxLearning(member: session.member, pane: session.pane, row: row).save(in: store)
      }
    } catch { warnings.append("已投递，但未能保存群名记忆") }
    do {
      try store.record(manifest, choice: choice, agent: row.agent, account: row.account,
                       requestID: requestID, member: session.member, mode: mode)
    } catch { warnings.append("已投递，但未能更新收件记录") }
    do { try ITermBridge.focus(sessionId: session.pane, timeout: min(2, try remaining())) }
    catch { warnings.append("已投递，未能切到前台") }
    if json {
      let result: [String: Any] = ["ok": true, "pending": false, "agent": row.agent as Any, "account": row.account as Any,
        "skill": choice.skill as Any, "skillSource": choice.skillSource as Any, "workspace": choice.workspace as Any,
        "inboxDir": directory.path, "member": session.member, "memberId": session.member, "sessionMode": mode, "warnings": warnings]
      print(String(decoding: try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self))
    }
  }

  private func launch(_ manifest: InboxManifest, tool: AccountTool, account: String?, workspace: String,
                      member: String, prompt: String, restoring: InboxSession? = nil, titleOverride: String? = nil) throws -> String {
    let defaultTitle = (manifest.source == "wechatflow" ? "微信" : manifest.source) + "·" + manifest.chat.prefix(20)
    let rawTitle = (titleOverride?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false) ? titleOverride! : defaultTitle
    var values = ["--id": member, "--name": rawTitle.components(separatedBy: .newlines).joined(separator: " ")]
    if let account { values["--account"] = account }
    let result = try HaiyinCLI.launch(tool: tool, projectArg: workspace, role: .none, values: values,
                                    openingTask: prompt, restoring: restoring, inboxTimeout: remaining)
    guard let pane = result.sessionId else { throw HaiyinError.invalidArgument("没有打开会话分屏") }
    return pane
  }
}
