import AccountCore
import HaiyinCore
import SwiftUI

extension Haiyin {
  enum AISession {
    case card(
      String,
      String,
      deferredAgyPrompt: String? = nil,
      openingDisplayText: String? = nil,
      openingAttachments: [String] = [],
      openingMatchText: String? = nil
    )
    /// 收件续办：收件编号、技能（空串 = AI 自选）、工具、账号档案名、模型（T158：本地模型 `lmstudio:<id>` / API 模型 id，CLI 为 nil）、
    /// 接续已有成员 ID（nil = 开新会话）、预期会话 ID（可选）
    case inbox(UUID, String, String, String?, model: String? = nil, continueMember: String? = nil, continueConversationId: String? = nil,
               (String?) -> Void)
  }

  func openAISession(_ session: AISession) {
    switch session {
    case let .card(command, directory, deferredAgyPrompt, openingDisplayText, openingAttachments, openingMatchText):
      let prompt = deferredAgyPrompt?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      let displayText = openingDisplayText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      let effectiveDisplay = !displayText.isEmpty ? displayText : prompt
      let effectiveMatch: String? = {
        let trimmed = openingMatchText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmed.isEmpty { return trimmed }
        return prompt.isEmpty ? nil : prompt
      }()
      let hasOpening = !effectiveDisplay.isEmpty || !openingAttachments.isEmpty || !prompt.isEmpty

      Task { @MainActor in
        guard let sessionId = try? await Terminal.openHostedPty(command, in: directory) else {
          return
        }
        await Collab.shared.refresh()
        let initialSelected = Collab.shared.focusLaunchedSession(paneSessionId: sessionId)
        let initialTarget = initialSelected ?? sessionId
        let openingId: UUID? = hasOpening
          ? PendingSendStore.shared.addOpening(
              memberId: initialTarget,
              displayText: effectiveDisplay,
              attachments: openingAttachments,
              matchText: effectiveMatch
            )
          : nil

        if !prompt.isEmpty {
          let outcome = await Task.detached(priority: .userInitiated) {
            AgyStartupDelivery.deliverOpeningTask(
              paneId: sessionId,
              openingTask: prompt,
              deadline: Date().addingTimeInterval(60)
            )
          }.value
          await Collab.shared.refresh()
          let resolvedId = Collab.shared.syncLaunchedSelectionIfUnchanged(
            paneSessionId: sessionId,
            initialSelected: initialSelected
          )
          let finalTarget = resolvedId ?? initialTarget
          if finalTarget != initialTarget {
            PendingSendStore.shared.migrate(from: initialTarget, to: finalTarget)
          }
          if let openingId {
            if outcome.delivered {
              PendingSendStore.shared.update(openingId, memberId: finalTarget, status: .delivered)
            } else {
              let reason = Terminal.agyDeliveryFailureMessage(for: outcome) ?? "开场消息未能自动送达"
              PendingSendStore.shared.update(openingId, memberId: finalTarget, status: .failed(reason))
            }
          }
          Terminal.presentAgyDeliveryFailureIfNeeded(outcome)
        } else {
          try? await Task.sleep(for: .milliseconds(1500))
          await Collab.shared.refresh()
          let resolvedId = Collab.shared.syncLaunchedSelectionIfUnchanged(
            paneSessionId: sessionId,
            initialSelected: initialSelected
          )
          let finalTarget = resolvedId ?? initialTarget
          if finalTarget != initialTarget {
            PendingSendStore.shared.migrate(from: initialTarget, to: finalTarget)
          }
          if let openingId {
            PendingSendStore.shared.update(openingId, memberId: finalTarget, status: .delivered)
          }
        }
      }
    case let .inbox(id, skill, agent, account, model, continueMember, continueConversationId, completion):
      // 续办参数随面板一起改（T59 加了 --agent / --account，T71 加了 --continue / --conversation，T158 加了 --model），优先用同一个 App 里的 haiyin
      let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/haiyin").path
      guard let cli = FileManager.default.isExecutableFile(atPath: bundled) ? bundled : Clix.binary else {
        completion("找不到海印命令行工具"); return
      }
      DispatchQueue.global(qos: .userInitiated).async {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: cli)
        var arguments = ["_inbox-pick", id.uuidString]
        if let continueMember, !continueMember.isEmpty {
          arguments += ["", "--continue", continueMember]
          if let continueConversationId, !continueConversationId.isEmpty {
            arguments += ["--conversation", continueConversationId]
          }
        } else {
          arguments += [skill, "--agent", agent]
          if let account, !account.isEmpty {
            arguments += ["--account", account]
          }
          if let model, !model.isEmpty {
            arguments += ["--model", model]
          }
        }
        process.arguments = arguments
        let pipe = Pipe()
        process.standardError = pipe
        process.standardOutput = FileHandle.nullDevice
        do {
          try process.run()
          let message = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
          process.waitUntilExit()
          DispatchQueue.main.async {
            completion(process.terminationStatus == 0 ? nil : (message.isEmpty ? "打开会话失败" : message))
          }
        } catch { DispatchQueue.main.async { completion(error.localizedDescription) } }
      }
    }
  }
}

@MainActor final class InboxPicker {
  static let shared = InboxPicker()
  private let store = InboxStore()
  private var queue = [InboxRequest]()
  private var window: NSWindow?
  private var runningAutomatic = false
  private var previewTimer: Timer?
  /// 当前面板的选 AI 状态（T158，预览指令 `local` / `api` / `cli` 用它切来源）
  private var chooser: AIModelChooserState?

  func restore() {
    if let cmdFile = ProcessInfo.processInfo.environment["HAIYIN_INBOX_PREVIEW_CMD"], !cmdFile.isEmpty {
      startPreview(commandFile: cmdFile)
      return
    }
    let files = (try? FileManager.default.contentsOfDirectory(at: store.state, includingPropertiesForKeys: nil)) ?? []
    for file in files where file.pathExtension == "accepted" {
      if let request = try? InboxRequest.read(file, stage: .accepted, in: store) { enqueue(request) }
    }
  }

  func accept(_ file: URL) -> Bool {
    guard file.pathExtension == "haiyinpick", file.deletingLastPathComponent().path == store.state.path else { return false }
    guard let request = try? InboxRequest.read(file, stage: .waiting, in: store),
          request.expires > Date(),
          (try? request.move(.waiting, to: .accepted, in: store)) != nil else { return true }
    enqueue(request)
    return true
  }

  private func enqueue(_ request: InboxRequest) {
    if !queue.contains(where: { $0.id == request.id }) { queue.append(request) }
    showNext()
  }

  private func showNext() {
    if let window { window.makeKeyAndOrderFront(nil); return }
    if runningAutomatic { return }
    guard let request = queue.first else { return }
    let manifest = request.manifest
    let memory = try? store.memory(manifest.source, manifest.chat)

    // T71：--pick new 命中群名记忆时自动处理（不弹面板）：有同聊天在线/可恢复会话直接接续，没有再按记忆开新会话；失败时退回弹面板。
    if request.isAutomatic {
      runningAutomatic = true
      if let memberId = request.automaticMember, !memberId.isEmpty {
        Haiyin.shared.openAISession(.inbox(request.id, "", "", nil, continueMember: memberId) { [weak self] error in
          guard let self else { return }
          self.runningAutomatic = false
          if let error {
            self.showPanel(for: request, memory: memory, initialFailure: error, forceNewSession: true)
          } else {
            self.finish()
          }
        })
        return
      }
      let agent = memory?.agent ?? manifest.agent ?? "claude"
      let account = memory?.account
      let model = agent == "opencode" ? memory?.model : nil
      let skill = memory?.skill ?? ""
      Haiyin.shared.openAISession(.inbox(request.id, skill, agent, account, model: model) { [weak self] error in
        guard let self else { return }
        self.runningAutomatic = false
        if let error {
          self.showPanel(for: request, memory: memory, initialFailure: error, forceNewSession: true)
        } else {
          self.finish()
        }
      })
      return
    }

    showPanel(for: request, memory: memory, initialFailure: nil, forceNewSession: false)
  }

  private func showPanel(
    for request: InboxRequest,
    memory: InboxMemory?,
    initialFailure: String?,
    forceNewSession: Bool,
    previewListing: InboxSessionListing? = nil,
    previewAccountEmails: [String: String]? = nil
  ) {
    let manifest = request.manifest
    let state = AIModelChooserState()
    chooser = state
    let view = InboxPickerView(
      aiChooser: state,
      request: request,
      manifest: manifest,
      directory: manifest.directory,
      memory: memory,
      initialFailure: initialFailure,
      forceNewSession: forceNewSession,
      previewListing: previewListing,
      previewAccountEmails: previewAccountEmails
    ) { self.finish() }
    let controller = NSHostingController(rootView: view.modifier(Themed()))
    controller.sizingOptions = .preferredContentSize
    let panel = NSWindow(contentViewController: controller)
    panel.title = "海印收件"
    panel.styleMask = [.titled]
    panel.isReleasedWhenClosed = false
    panel.center()
    window = panel
    NSApp.activate()
    panel.makeKeyAndOrderFront(nil)
  }

  private func finish() {
    guard !queue.isEmpty else {
      window?.close()
      window = nil
      return
    }
    let request = queue.removeFirst()
    try? FileManager.default.removeItem(at: request.url(.accepted, in: store))
    window?.close()
    window = nil
    chooser = nil
    showNext()
  }

  /// 仅用于 T71 自测截图预览（通过环境变量 HAIYIN_INBOX_PREVIEW_CMD 触发，平时完全不运行）。
  private func startPreview(commandFile: String) {
    let now = Date()
    let chatDir = HaiyinPaths.wechatflowWorkspaceRoot() + "/产品研发群"
    let metaJSON = """
    {"chat":"产品研发群","messageCount":14,"timeRange":{"start":"2026-12-14T08:10:00Z","end":"2026-12-14T08:42:00Z"}}
    """
    let manifestJSON: [String: Any] = [
      "source": "wechatflow",
      "chat": "产品研发群",
      "receivedAt": HaiyinTime.nowISO(),
      "agent": "claude",
      "files": [
        chatDir + "/产品研发群.md",
        chatDir + "/attachments/架构草图.png",
        chatDir + "/attachments/报错截图.png",
      ],
      "metaData": Data(metaJSON.utf8).base64EncodedString(),
    ]
    guard let data = try? JSONSerialization.data(withJSONObject: manifestJSON),
          let manifest = try? JSONDecoder().decode(InboxManifest.self, from: data) else { return }

    let request = InboxRequest(manifest: manifest, expires: now.addingTimeInterval(3600))
    let listing = InboxSessionListing(
      sameChat: [
        InboxSessionCandidate(
          memberId: "claude-inbox-demo01",
          name: "微信·产品研发群",
          chatName: "产品研发群",
          tool: .claude,
          account: "main",
          workspace: chatDir,
          pane: "demo-pane-1",
          conversationId: "11111111-1111-1111-1111-111111111111",
          sessionFile: "/tmp/demo-claude.jsonl",
          online: true,
          state: .idle,
          lastUsedAt: now.addingTimeInterval(-12 * 60),
          isSameChat: true
        ),
        InboxSessionCandidate(
          memberId: "agy-inbox-demo02",
          name: "微信·产品研发群",
          chatName: "产品研发群",
          tool: .agy,
          account: "work",
          workspace: chatDir,
          pane: nil,
          conversationId: "22222222-2222-2222-2222-222222222222",
          sessionFile: "/tmp/demo-agy.jsonl",
          online: false,
          state: .off,
          lastUsedAt: now.addingTimeInterval(-3 * 3600),
          isSameChat: true
        ),
      ],
      others: [
        InboxSessionCandidate(
          memberId: "codex-inbox-demo03",
          name: "微信·客户反馈群",
          chatName: "客户反馈群",
          tool: .codex,
          account: "dev",
          workspace: HaiyinPaths.wechatflowWorkspaceRoot() + "/客户反馈群",
          pane: "demo-pane-3",
          conversationId: "33333333-3333-3333-3333-333333333333",
          sessionFile: "/tmp/demo-codex.jsonl",
          online: true,
          state: .working,
          lastUsedAt: now.addingTimeInterval(-26 * 3600),
          isSameChat: false
        ),
        InboxSessionCandidate(
          memberId: "claude-inbox-demo04",
          name: "微信·设计评审",
          chatName: "设计评审",
          tool: .claude,
          account: "main",
          workspace: HaiyinPaths.wechatflowWorkspaceRoot() + "/设计评审",
          pane: nil,
          conversationId: "44444444-4444-4444-4444-444444444444",
          sessionFile: "/tmp/demo-claude-2.jsonl",
          online: false,
          state: .off,
          lastUsedAt: now.addingTimeInterval(-50 * 3600),
          isSameChat: false
        ),
      ]
    )
    let emailMap = [
      "claude|main": "alice@example.com",
      "agy|work": "bob@example.com",
      "codex|dev": "dev@example.com",
    ]
    // 预览指令含 `new` 时开局就选「开新会话」，看得到选 AI 区
    let initialCmd = (try? String(contentsOfFile: commandFile, encoding: .utf8)) ?? ""
    let forceNew = initialCmd.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":").contains("new")
    showPanel(
      for: request,
      memory: nil,
      initialFailure: nil,
      forceNewSession: forceNew,
      previewListing: listing,
      previewAccountEmails: emailMap
    )
    var lastCmd = ""
    previewTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
      guard let raw = try? String(contentsOfFile: commandFile, encoding: .utf8) else { return }
      let cmd = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !cmd.isEmpty, cmd != lastCmd else { return }
      lastCmd = cmd
      // 可用「:」组合，如 `dark:local`（主题 + 选 AI 来源）
      Task { @MainActor in
        for part in cmd.split(separator: ":").map(String.init) {
          switch part {
          case "light":
            UserDefaults.standard.set(Theme.light.rawValue, forKey: Theme.key)
            Theme.apply(.light)
            self?.window?.makeKeyAndOrderFront(nil)
          case "dark":
            UserDefaults.standard.set(Theme.dark.rawValue, forKey: Theme.key)
            Theme.apply(.dark)
            self?.window?.makeKeyAndOrderFront(nil)
          case "cli", "local", "api":
            if let source = ModelSource(rawValue: part) { self?.chooser?.selectSource(source) }
          case "quit":
            NSApp.terminate(nil)
          default:
            break
          }
        }
      }
    }
  }
}


// MARK: - 用哪个 AI（T59）

/// 面板里的一行「工具 + 账号」，额度和「账号与模型源」页同一个来源（LiveQuota：知量实时文件 + 官方缓存），只读文件、不联网。
struct InboxAgentRow: Identifiable {
  let option: InboxAgentOption
  let title: String
  let windows: [QuotaWindow]
  let info: QuotaInfo?
  let error: String?
  var id: String { option.id }

  /// 数据是什么时候的：知量写文件的时间，或官方缓存取到的时间
  var updatedAt: Date? {
    switch info?.source {
    case let .quotlet(at): return at
    case let .official(at): return at
    case nil: return nil
    }
  }

  /// 用尽的窗口里最晚恢复的那个
  var recoverAt: Date? {
    windows.filter { $0.usedPercent >= InboxAgentOption.exhaustedPercent }.compactMap(\.resetsAt).max()
  }

  static let order: [AccountTool] = [.claude, .agy, .codex]

  /// 面板里列哪些工具：按 `order`，只要装了的，去掉「设置 → 权限」里停用的（T160）
  static func listedTools(installed: Set<AccountTool>, disabled: Set<String>) -> [AccountTool] {
    order.filter { installed.contains($0) && !disabled.contains($0.rawValue) }
  }

  /// 本机装了的工具各列出已存的账号档案；一个档案都没有的工具列一行「默认登录」
  @MainActor static func load() -> [InboxAgentRow] {
    let snapshot = AccountManager.listAll(checkKeychain: false)
    let usage = AccountManager.loadCachedUsage()
    let tools = listedTools(installed: Set(AccountManager.installedTools()),
                            disabled: Set(ConfigStore.shared.config.disabledTools))
    var rows = [InboxAgentRow]()
    for tool in tools {
      let saved: [AccountProfileInfo] = switch tool {
      case .claude: snapshot.claude
      case .agy: snapshot.agy
      case .codex: snapshot.codex
      }
      let profiles = AccountManager.withCachedIdentity(saved, usage: usage[tool], allowCachedEmail: true)
      if profiles.isEmpty {
        rows.append(InboxAgentRow(option: InboxAgentOption(agent: tool.rawValue, account: nil, usedPercents: [],
                                                           weekUsed: nil, failed: false),
                                  title: tool.rawValue + " · 默认登录", windows: [], info: nil, error: nil))
        continue
      }
      for profile in profiles {
        let cached = usage[tool]?.accounts.first { $0.profile == profile.name }
        let info = LiveQuota.shared.info(tool: tool, profile: profile, fallback: cached)
        let windows = info.map { LiveQuota.primaryWindows(from: $0.windows, tool: $0.tool) } ?? []
        let error = cached?.error.flatMap { $0.isEmpty ? nil : $0 }
        let option = InboxAgentOption(agent: tool.rawValue, account: profile.name, usedPercents: windows.map(\.usedPercent),
                                      weekUsed: windows.first { $0.kind == .week }?.usedPercent, failed: error != nil)
        rows.append(InboxAgentRow(option: option, title: tool.rawValue + " · " + profile.displayName(in: profiles),
                                  windows: windows, info: info, error: error))
      }
    }
    return rows
  }

  /// 工具|档案名 → 显示名（优先邮箱），供「交给谁」里的已有会话行展示账号。
  @MainActor static func accountDisplayMap() -> [String: String] {
    let snapshot = AccountManager.listAll(checkKeychain: false)
    let usage = AccountManager.loadCachedUsage()
    var map = [String: String]()
    for tool in order {
      let saved: [AccountProfileInfo] = switch tool {
      case .claude: snapshot.claude
      case .agy: snapshot.agy
      case .codex: snapshot.codex
      }
      let profiles = AccountManager.withCachedIdentity(saved, usage: usage[tool], allowCachedEmail: true)
      for profile in profiles {
        map["\(tool.rawValue)|\(profile.name)"] = profile.displayName(in: profiles)
      }
    }
    return map
  }
}

private enum DeliveryTarget: Hashable {
  case existing(String)
  case newSession
}

private struct InboxPickerView: View {
  /// T158：选 AI 区与新建会话共用 `AIModelChooser`（CLI 账号 / 本地模型 / API）
  let aiChooser: AIModelChooserState
  let request: InboxRequest
  let manifest: InboxManifest
  let directory: URL
  let memory: InboxMemory?
  let initialFailure: String?
  let forceNewSession: Bool
  let previewListing: InboxSessionListing?
  let previewAccountEmails: [String: String]?
  let finish: () -> Void

  @State private var listing = InboxSessionListing(sameChat: [], others: [])
  @State private var target: DeliveryTarget = .newSession
  @State private var userPickedTarget = false
  @State private var showOtherSessions = false
  @State private var loadingSessions = false
  @State private var accountEmails = [String: String]()

  @State private var agents = [InboxAgentRow]()
  @State private var cards = [HaiyinAction]()
  @State private var skillsByAgent = [String: [SkillLinks.SkillLinkStatus]]()
  @State private var selection = ""
  @State private var busy = false
  @State private var failure: String?

  /// 收件面板是独立窗口，没注入 Collab 环境，直接用单例给选 AI 组件
  private let collab = Collab.shared
  private static let prefsScope = "inbox"

  /// CLI 来源下当前工具 + 账号胶囊对应的额度行；本地模型 / API 为 nil
  private var chosen: InboxAgentRow? {
    guard aiChooser.source == .cli else { return nil }
    let rows = agents.filter { $0.option.agent == aiChooser.tool }
    if !aiChooser.account.isEmpty { return rows.first { $0.option.account == aiChooser.account } }
    // 空串 = 当前登录（isDefault 档案或「（当前）」胶囊）
    let current = collab.defaultAccount(for: aiChooser.tool)?.name
    return rows.first { current != nil && $0.option.account == current } ?? rows.first { $0.option.account == nil }
  }
  private var skills: [SkillLinks.SkillLinkStatus] { skillsByAgent[aiChooser.tool] ?? [] }
  private var selectedCandidate: InboxSessionCandidate? {
    guard case let .existing(id) = target else { return nil }
    return listing.all.first { $0.memberId == id }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      headerSection

      // T71：最上面「交给谁」—— 列出微信流工作区里已有会话（同聊天排前并默认选最近那个）+ 折叠「其他会话」+「开新会话」
      targetSection

      if let candidate = selectedCandidate {
        existingSummaryCard(candidate)
      } else {
        newSessionSections
      }

      if let failure {
        VStack(alignment: .leading, spacing: 8) {
          Text(failure)
            .foregroundStyle(DS.stateError)
            .font(.callout)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
          Button("复制材料路径") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(directory.path, forType: .string)
          }
          .controlSize(.small)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DS.stateError.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
      }

      footerSection
    }
    .disabled(busy)
    .padding(22)
    .frame(width: 560)
    .background(DS.canvas)
    .onAppear(perform: load)
    .task { await LiveQuota.shared.loop() }
  }

  // MARK: - 顶部标题

  private var headerSection: some View {
    HStack(spacing: 12) {
      Image(systemName: "tray.and.arrow.down.fill")
        .font(.title)
        .foregroundStyle(Color.accentColor)
      VStack(alignment: .leading, spacing: 3) {
        Text(manifest.chat)
          .font(.title2.bold())
          .lineLimit(1)
        Text(headerSubtitle)
          .font(.callout)
          .foregroundStyle(.secondary)
          .lineLimit(1)
      }
      Spacer()
      Button("查看材料") { NSWorkspace.shared.open(directory) }
    }
  }

  private var headerSubtitle: String {
    let origin = manifest.source == "wechatflow" ? "微信流" : manifest.source
    var parts = [origin, "\(manifest.files.count) 个文件"]
    if let count = manifest.meta?.messageCount {
      parts.append("新增 \(count) 条消息")
    }
    return parts.joined(separator: "  ·  ")
  }

  // MARK: - 「交给谁」已有会话 + 开新会话

  private var targetSection: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 8) {
        Text("交给谁").font(.headline)
        if loadingSessions {
          ProgressView().controlSize(.mini)
        }
        Spacer()
        if !listing.isEmpty {
          Text("微信流工作区共 \(listing.all.count) 个会话")
            .font(.caption)
            .foregroundStyle(.tertiary)
        }
      }

      ScrollView {
        VStack(spacing: 6) {
          // 1. 同聊天已有会话（按最近活跃时间倒排）
          ForEach(Array(listing.sameChat.enumerated()), id: \.element.id) { index, item in
            candidateRow(item, highlightLatest: index == 0)
          }

          // 2. 其他聊天的会话（默认折叠）
          if !listing.others.isEmpty {
            Button {
              withAnimation(.easeInOut(duration: 0.16)) {
                showOtherSessions.toggle()
              }
            } label: {
              HStack(spacing: 6) {
                Image(systemName: showOtherSessions ? "chevron.down" : "chevron.right")
                  .font(.caption.weight(.semibold))
                  .foregroundStyle(.secondary)
                  .frame(width: 12)
                Text("其他会话（\(listing.others.count)）")
                  .font(.callout.weight(.medium))
                  .foregroundStyle(.secondary)
                Spacer()
              }
              .padding(.horizontal, 10)
              .padding(.vertical, 6)
              .background(DS.subtleFill, in: RoundedRectangle(cornerRadius: 8))
              .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if showOtherSessions {
              ForEach(listing.others) { item in
                candidateRow(item, highlightLatest: false)
              }
            }
          }

          // 3. 最后一项：开新会话
          newSessionTargetRow
        }
      }
      .frame(maxHeight: targetListMaxHeight)
    }
  }

  private var targetListMaxHeight: CGFloat {
    let visibleCount = listing.sameChat.count + (showOtherSessions ? listing.others.count : 0) + 1
    let extra = listing.others.isEmpty ? 0 : 34
    return min(240, CGFloat(visibleCount) * 66 + CGFloat(extra))
  }

  private func candidateRow(_ item: InboxSessionCandidate, highlightLatest: Bool) -> some View {
    let selected = target == .existing(item.memberId)
    return Button {
      userPickedTarget = true
      target = .existing(item.memberId)
    } label: {
      HStack(spacing: 10) {
        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
          .foregroundStyle(selected ? Color.accentColor : Color.secondary)
          .font(.title3)

        VStack(alignment: .leading, spacing: 4) {
          HStack(spacing: 6) {
            Text(item.chatName)
              .font(.body.weight(.semibold))
              .lineLimit(1)
            toolBadge(item.tool)
            if highlightLatest {
              Text("最近")
                .font(.caption2.weight(.medium))
                .foregroundStyle(Color.accentColor)
                .padding(.horizontal, 6)
                .padding(.vertical, 1.5)
                .background(Color.accentColor.opacity(0.12), in: Capsule())
            }
          }
          Text(candidateMetaLine(item))
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
        }

        Spacer(minLength: 8)
        statusBadge(item)
      }
      .padding(.horizontal, 12)
      .padding(.vertical, 9)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(
        selected ? Color.accentColor.opacity(0.1) : DS.surface,
        in: RoundedRectangle(cornerRadius: 10)
      )
      .overlay(
        RoundedRectangle(cornerRadius: 10)
          .strokeBorder(selected ? Color.accentColor.opacity(0.45) : DS.border, lineWidth: 1)
      )
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
  }

  private var newSessionTargetRow: some View {
    let selected = target == .newSession
    return Button {
      userPickedTarget = true
      target = .newSession
    } label: {
      HStack(spacing: 10) {
        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
          .foregroundStyle(selected ? Color.accentColor : Color.secondary)
          .font(.title3)
        VStack(alignment: .leading, spacing: 2) {
          Text("开新会话")
            .font(.body.weight(.semibold))
          Text("选技能和 AI（CLI 账号 / 本地模型 / API），在新标签开始处理")
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
        Spacer()
        Image(systemName: "plus.circle")
          .foregroundStyle(.secondary)
      }
      .padding(.horizontal, 12)
      .padding(.vertical, 9)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(
        selected ? Color.accentColor.opacity(0.1) : DS.surface,
        in: RoundedRectangle(cornerRadius: 10)
      )
      .overlay(
        RoundedRectangle(cornerRadius: 10)
          .strokeBorder(selected ? Color.accentColor.opacity(0.45) : DS.border, lineWidth: 1)
      )
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
  }

  private func toolBadge(_ tool: AITool) -> some View {
    let color: Color = switch tool {
    case .claude: DS.toolClaude
    case .codex: DS.toolCodex
    case .agy: DS.toolAgy
    case .opencode: Color.accentColor
    case .unknown: DS.roleNone
    }
    return Text(toolDisplayName(tool))
      .font(.caption2.weight(.semibold))
      .foregroundStyle(color)
      .padding(.horizontal, 6)
      .padding(.vertical, 1.5)
      .background(color.opacity(0.13), in: Capsule())
  }

  private func statusBadge(_ item: InboxSessionCandidate) -> some View {
    let (label, color): (String, Color) = {
      if !item.online { return ("已下线", .secondary) }
      switch item.state {
      case .working, .waiting:
        return ("在线 · 忙碌", DS.quotaWarning)
      case .error:
        return ("在线 · 异常", DS.stateError)
      case .done, .idle, .off:
        return ("在线", DS.quotaNormal)
      }
    }()
    return HStack(spacing: 4) {
      Circle()
        .fill(color)
        .frame(width: 6, height: 6)
      Text(label)
        .font(.caption.weight(.medium))
        .foregroundStyle(color)
    }
    .padding(.horizontal, 8)
    .padding(.vertical, 3)
    .background(color.opacity(item.online ? 0.12 : 0.1), in: Capsule())
    .fixedSize()
  }

  private func existingSummaryCard(_ candidate: InboxSessionCandidate) -> some View {
    let blockedOnline = candidate.online && (
      candidate.state == .waiting || (candidate.state == .working && candidate.tool != .claude)
    )
    let iconName = !candidate.online
      ? "arrow.clockwise.circle.fill"
      : (blockedOnline ? "exclamationmark.triangle.fill" : "paperplane.fill")
    let iconColor: Color = blockedOnline ? DS.quotaWarning : Color.accentColor
    return VStack(alignment: .leading, spacing: 6) {
      HStack(alignment: .top, spacing: 8) {
        Image(systemName: iconName)
          .foregroundStyle(iconColor)
          .padding(.top, 1)
        Text(existingSummaryText(candidate))
          .font(.callout)
          .foregroundStyle(.primary)
          .fixedSize(horizontal: false, vertical: true)
      }
      Text("工作目录：\(HaiyinPaths.pretty(candidate.workspace))")
        .font(.caption)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .truncationMode(.middle)
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 10)
    .frame(maxWidth: .infinity, alignment: .leading)
    .surfaceCard(radius: 10)
  }

  private func existingSummaryText(_ candidate: InboxSessionCandidate) -> String {
    let name = toolDisplayName(candidate.tool)
    guard candidate.online else {
      return "会在原目录恢复这个 \(name) 会话，再只投递这次新增的消息和附件。"
    }
    if candidate.state == .waiting {
      return "\(name) 正在等批准，请先去终端处理后再投递。"
    }
    if candidate.tool == .claude {
      if candidate.state == .working {
        return "Claude 正忙，投递后会自动排队等待，不会重复发送。"
      }
      return "直接把这次新增材料投递到在线 Claude 会话（正忙时也支持自动排队，不会重复发送）。"
    }
    if candidate.state == .working {
      return "\(name) 正忙，请等当前轮停下或打断后再投递。"
    }
    return "直接把这次新增材料投递到在线 \(name) 会话（空闲时直接投递，正忙时需等当前轮停下或打断后再投递）。"
  }

  // MARK: - 「开新会话」卡片与技能（卡片在前、技能在后）+ 工具账号区

  private var newSessionSections: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("选择处理方式").font(.headline)
      ScrollView {
        VStack(alignment: .leading, spacing: 6) {
          skillRow("", title: "让 AI 自己选", subtitle: "没有合适的卡片或技能时，先总结要点再询问你。")

          if !cards.isEmpty {
            inboxSectionHeader("卡片", count: cards.count)
            ForEach(cards) { card in
              let cardSelection = CardStore.inboxSelection(forCardID: card.id)
              let subtitle = card.summary
                ?? card.contextPrompt
                ?? (card.pack.map { "分组：\($0)" } ?? "快捷卡片")
              skillRow(
                cardSelection,
                title: card.name,
                subtitle: subtitle,
                badges: card.normalizedSkills,
                badgeTint: .teal,
                leadingTag: card.pack
              )
            }
          }

          if !skills.isEmpty {
            inboxSectionHeader("技能", count: skills.count)
            ForEach(skills) { item in
              let title = item.displayName.map { "\($0)（\(item.name)）" } ?? item.name
              skillRow(
                item.name,
                title: title,
                subtitle: item.descriptionText ?? item.workspace ?? SkillLinks.prettyPath(item.sourcePath),
                badges: item.isBundled ? ["自带"] : [],
                badgeTint: .indigo
              )
            }
          }
        }
      }
      .frame(height: min(240, CGFloat(1 + cards.count + skills.count) * 70 + (cards.isEmpty ? 0 : 24) + (skills.isEmpty ? 0 : 24)))

      // T59：工具 + 账号放在技能下面；T158 起与新建会话共用 `AIModelChooser`（多了本地模型 / API 来源）
      VStack(alignment: .leading, spacing: 8) {
        AIModelChooser(state: aiChooser, disabled: busy) { source in
          Haiyin.shared.openAccounts(source)
        } onToolChanged: { tool in
          // 切工具时选这个工具下剩余最多的账号（不看记忆）；切回 CLI 时组件随后会还原离开前的账号
          guard aiChooser.source == .cli,
                let pick = InboxAgentOption.defaultChoice(agents.map(\.option).filter { $0.agent == tool }, memory: nil, preferred: tool)
          else { return }
          aiChooser.account = chipName(pick)
        }
        .environment(collab)
        if aiChooser.source == .cli {
          if agents.isEmpty {
            Text("没找到已安装的 AI 工具").font(.callout).foregroundStyle(.secondary)
          } else {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
              if let chosen {
                Text(detail(chosen)).font(.caption.monospacedDigit()).lineLimit(1).truncationMode(.tail)
                  .foregroundStyle(chosen.option.exhausted ? DS.quotaCritical : .secondary)
                  .help(chosen.info?.tooltip ?? chosen.error ?? "")
              }
              Spacer(minLength: 8)
              if let updated = agents.compactMap(\.updatedAt).max() {
                Text("额度更新于 " + Self.ago(updated, now: LiveQuota.shared.checkedAt))
                  .font(.caption).foregroundStyle(.tertiary).fixedSize()
                  .help("和「账号与模型源」页同一份本地数据，这里不联网刷新；要刷新请去「账号与模型源」页")
              }
            }
          }
        }
      }
      .onChange(of: aiChooser.tool) { _, _ in validateSelection() }
      .onChange(of: collab.clixProfiles[aiChooser.tool] ?? []) { _, _ in
        // 档案读回来之后把账号对回胶囊名（isDefault 档案的胶囊名是空串）
        if let chosen { aiChooser.account = chipName(chosen.option) }
      }
      .padding(.horizontal, 12).padding(.vertical, 10)
      .surfaceCard(radius: 10)
    }
  }

  // MARK: - 底部操作栏

  private var footerSection: some View {
    HStack {
      if selectedCandidate != nil {
        Text("只发本次新增消息和附件，不让 AI 重读旧内容。")
          .font(.caption)
          .foregroundStyle(.secondary)
      } else if aiChooser.source == .cli, chosen?.option.exhausted == true {
        Label("这个账号额度已用尽，会话可能一开就报错", systemImage: "exclamationmark.triangle.fill")
          .font(.caption).foregroundStyle(DS.quotaCritical)
      } else {
        Text(aiChooser.source == .cli ? "海印会记住这个聊天选的 AI、账号和技能。" : "海印会记住这个聊天选的 AI、模型和技能。")
          .font(.caption).foregroundStyle(.secondary)
      }
      Spacer()
      Button("取消", action: finish).keyboardShortcut(.cancelAction)
      Button(primaryButtonTitle, action: submit)
        .keyboardShortcut(.defaultAction)
        .disabled(isPrimaryDisabled)
    }
  }

  private var primaryButtonTitle: String {
    if let candidate = selectedCandidate {
      if busy { return candidate.online ? "正在投递…" : "正在恢复并投递…" }
      return candidate.online ? "投递到这个会话" : "恢复并投递"
    }
    return busy ? "正在打开…" : (failure == nil ? "打开会话" : "重试")
  }

  private var isPrimaryDisabled: Bool {
    if selectedCandidate != nil { return false }
    // 本地模型没就绪 / API 没选模型时禁用（与新建会话一致）；CLI 要求工具在本机装了
    guard aiChooser.canLaunch else { return true }
    return aiChooser.source == .cli && !agents.contains { $0.option.agent == aiChooser.tool }
  }

  private func submit() {
    guard previewListing == nil else { return }
    failure = nil
    if let candidate = selectedCandidate {
      busy = true
      Haiyin.shared.openAISession(
        .inbox(
          request.id,
          "",
          candidate.tool.rawValue,
          candidate.account,
          continueMember: candidate.memberId,
          continueConversationId: candidate.conversationId
        ) { error in
          busy = false
          if let error {
            failure = error
            // 恢复或投递失败时自动切回「开新会话」，让用户可直接改开新会话重试
            userPickedTarget = true
            target = .newSession
          } else {
            finish()
          }
        }
      )
      return
    }
    guard !isPrimaryDisabled else { return }
    let account = aiChooser.source == .cli
      ? (chosen?.option.account ?? (aiChooser.account.isEmpty ? nil : aiChooser.account))
      : nil
    if aiChooser.source == .local {
      AILaunchPrefs.saveLMStudioModel(scope: Self.prefsScope, model: aiChooser.effectiveLMStudioModel)
    }
    busy = true
    Haiyin.shared.openAISession(.inbox(request.id, selection, aiChooser.tool, account, model: aiChooser.selectedModel) { error in
      busy = false
      failure = error
      if error == nil { finish() }
    })
  }

  // MARK: - 加载数据

  private func load() {
    failure = initialFailure
    LiveQuota.shared.reloadNow()
    agents = InboxAgentRow.load()
    accountEmails = previewAccountEmails ?? InboxAgentRow.accountDisplayMap()
    for tool in InboxAgentRow.order.map(\.rawValue) + ["opencode"] { skillsByAgent[tool] = InboxResolver.installed(tool) }
    cards = InboxResolver.availableCards(for: manifest.files, memorySkill: memory?.skill)
    setupChooser()
    let validSelections = Set(skills.map(\.name))
      .union(cards.map { CardStore.inboxSelection(forCardID: $0.id) })
    selection = [manifest.skillHint, memory?.skill].compactMap { $0 }.first { validSelections.contains($0) } ?? ""

    if let previewListing {
      listing = previewListing
      applyDefaultTarget(from: previewListing)
      return
    }

    // 先用内存里已有快照立即渲染，避免面板闪空
    let store = InboxStore()
    let initialMembers = MemberStore.load()
    let initialMemories = (try? store.memories()) ?? []
    let initialLogs = store.logEntries()
    let cachedListing = InboxSessionFinder.list(
      source: manifest.source,
      chat: manifest.chat,
      materialDirectory: directory.path,
      presences: Collab.shared.data.presences,
      members: initialMembers,
      memories: initialMemories,
      logEntries: initialLogs
    )
    listing = cachedListing
    applyDefaultTarget(from: cachedListing)

    // 后台刷新一次实时在线状态与会话绑定
    loadingSessions = true
    let source = manifest.source
    let chat = manifest.chat
    let matDir = directory.path
    DispatchQueue.global(qos: .userInitiated).async {
      let presences = (try? HaiyinCoordinator.who(includeOfflineMembers: true, paneTimeout: 3)) ?? []
      let members = (try? MemberStore.loadChecked()) ?? MemberStore.load()
      store.bindSessions(members)
      let memories = (try? store.memories()) ?? []
      let logs = store.logEntries()
      let fresh = InboxSessionFinder.list(
        source: source,
        chat: chat,
        materialDirectory: matDir,
        presences: presences,
        members: members,
        memories: memories,
        logEntries: logs
      )
      DispatchQueue.main.async {
        loadingSessions = false
        listing = fresh
        if !userPickedTarget {
          applyDefaultTarget(from: fresh)
        } else if case let .existing(id) = target, !fresh.all.contains(where: { $0.memberId == id }) {
          target = .newSession
        }
      }
    }
  }

  private func applyDefaultTarget(from list: InboxSessionListing) {
    if forceNewSession {
      target = .newSession
    } else if let best = list.defaultCandidate {
      target = .existing(best.memberId)
    } else {
      target = .newSession
    }
  }

  /// 选 AI 初值：CLI 按额度 + 本聊天记忆选工具和账号；记忆是 opencode 时再切到本地模型 / API 并恢复模型
  private func setupChooser() {
    aiChooser.scope = Self.prefsScope
    aiChooser.lmConfig = AccountManager.lmStudioConfig()
    aiChooser.openCodeInstalled = ModelRunner.openCode != nil
    aiChooser.source = .cli
    aiChooser.previousCLI = nil
    let pick = InboxAgentOption.defaultChoice(agents.map(\.option), memory: memory, preferred: manifest.agent)
    aiChooser.tool = pick?.agent ?? AIModelChooser.installedTools.first?.id ?? "claude"
    aiChooser.account = pick.map(chipName) ?? ""
    if memory?.agent == "opencode" {
      let rememberedModel = memory?.model ?? ""
      if let id = LMStudioConfig.parseModelID(rememberedModel) {
        aiChooser.selectSource(.local)
        aiChooser.lmModel = id
      } else {
        if !rememberedModel.isEmpty { aiChooser.apiModel = rememberedModel }
        aiChooser.selectSource(.api)
      }
    }
  }

  /// 额度行的档案名 → `AIModelChooser` 账号胶囊名（isDefault 档案、没有档案的「默认登录」都是空串）
  private func chipName(_ option: InboxAgentOption) -> String {
    guard let account = option.account else { return "" }
    let profile = (collab.clixProfiles[option.agent] ?? []).first { $0.name == account }
    return profile?.isDefault == true ? "" : account
  }

  /// 换工具后技能列表跟着变，选中的技能不在新列表里就改回「让 AI 自己选」（卡片不受影响）
  private func validateSelection() {
    if !selection.isEmpty,
       CardStore.parseInboxCardID(selection) == nil,
       !skills.contains(where: { $0.name == selection }) {
      selection = ""
    }
  }

  // MARK: - 格式化辅助

  private func toolDisplayName(_ tool: AITool) -> String {
    switch tool {
    case .claude: "Claude"
    case .codex: "Codex"
    case .agy: "agy"
    case .opencode: "OpenCode"
    case .unknown: "AI"
    }
  }

  private func candidateMetaLine(_ item: InboxSessionCandidate) -> String {
    let accountText: String = {
      guard let acc = item.account, !acc.isEmpty else { return "默认登录" }
      return accountEmails["\(item.tool.rawValue)|\(acc)"] ?? acc
    }()
    let timeText = item.lastUsedAt.map { Self.activeTimeText($0, now: Date()) } ?? "未知时间"
    return "\(accountText)  ·  \(timeText)"
  }

  private static func activeTimeText(_ date: Date, now: Date) -> String {
    let seconds = now.timeIntervalSince(date)
    if seconds >= 0, seconds < 60 { return "刚刚" }
    if seconds >= 0, seconds < 3600 { return "\(Int(seconds / 60)) 分钟前" }
    let cal = Calendar.current
    let hm = DateFormatter()
    hm.locale = Locale(identifier: "zh_CN")
    hm.dateFormat = "HH:mm"
    if cal.isDateInToday(date) {
      return "今天 " + hm.string(from: date)
    }
    if cal.isDateInYesterday(date) {
      return "昨天 " + hm.string(from: date)
    }
    let md = DateFormatter()
    md.locale = Locale(identifier: "zh_CN")
    md.dateFormat = "M月d日 HH:mm"
    return md.string(from: date)
  }

  /// 「5 小时 14% · 14:10 重置　本周 29% · 本周日 03:00 重置」；用尽时把恢复时间放最前
  private func detail(_ item: InboxAgentRow) -> String {
    let now = LiveQuota.shared.checkedAt
    let usage = item.windows.map { w -> String in
      var text = "\(w.displayTitle) \(w.estimated ? "≈" : "")\(QuotaInfo.percent(w.usedPercent))%"
      if let reset = w.resetsAt { text += " · " + QuotaInfo.resetClock(reset, now: now) + " 重置" }
      return text
    }.joined(separator: "　")
    if item.option.exhausted {
      var head = "额度用尽"
      if let at = item.recoverAt, at > now { head += " · " + QuotaInfo.countdownDuration(at.timeIntervalSince(now)) + "后恢复" }
      return head + "　" + usage
    }
    if usage.isEmpty { return item.option.failed ? "额度未知（查询出错）" : "额度未知" }
    return usage
  }

  static func ago(_ date: Date, now: Date) -> String {
    let minutes = Int(max(0, now.timeIntervalSince(date)) / 60)
    if minutes < 1 { return "刚刚" }
    if minutes < 60 { return "\(minutes) 分钟前" }
    if minutes < 48 * 60 { return "\(minutes / 60) 小时前" }
    return "\(minutes / 1440) 天前"
  }

  private func inboxSectionHeader(_ title: String, count: Int) -> some View {
    HStack(spacing: 6) {
      Text(title)
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)
      Text("\(count)")
        .font(.caption2.monospacedDigit())
        .foregroundStyle(.tertiary)
    }
    .padding(.top, 4)
    .padding(.horizontal, 4)
  }

  private func skillRow(
    _ id: String,
    title: String,
    subtitle: String,
    badges: [String] = [],
    badgeTint: Color = .teal,
    leadingTag: String? = nil
  ) -> some View {
    Button { selection = id } label: {
      HStack(spacing: 12) {
        Image(systemName: selection == id ? "checkmark.circle.fill" : "circle")
          .foregroundStyle(selection == id ? Color.accentColor : Color.secondary).font(.title3)
        VStack(alignment: .leading, spacing: 4) {
          HStack(spacing: 6) {
            Text(title).font(.body.weight(.semibold)).lineLimit(1)
            if let leadingTag, !leadingTag.isEmpty {
              Chip(text: leadingTag)
            }
            ForEach(badges, id: \.self) { badge in
              Chip(text: badge, tint: badgeTint)
            }
          }
          Text(subtitle).font(.callout).foregroundStyle(.secondary).lineLimit(2)
        }
        Spacer()
      }
      .padding(12).frame(maxWidth: .infinity, alignment: .leading)
      .background(selection == id ? Color.accentColor.opacity(0.1) : DS.surface, in: RoundedRectangle(cornerRadius: 10))
      .contentShape(Rectangle())
    }.buttonStyle(.plain)
  }
}
