import AccountCore
import AppKit
import HaiyinCore
import SwiftUI

/// 三页首次打开向导：
/// ① 环境检测（iTerm2、已装 AI CLI、haiyin）与 iTerm2 自动化授权测试
/// ② 选择使用场景（日常办公与通用助手 vs 软件开发与多 AI 协作）
/// ③ 添加常用工作区 + 可选创建一份极简「关于我.md」（不填也能直接开始）
struct OnboardingView: View {
  @Environment(Haiyin.self) private var desk
  @Environment(\.dismiss) private var dismiss

  enum UsageMode: String, CaseIterable {
    case office
    case devCollab
  }

  enum ITermAuthStatus: Equatable {
    case idle
    case checking
    case authorized(Int)
    case notRunning
    case denied(String)
    case failed(String)
  }

  @State private var step = 0 // 0, 1, 2
  @State private var itermInstalled = false
  @State private var installedTools: Set<String> = []
  @State private var haiyinCliReady = false
  @State private var zhiliangInstalled = false
  @State private var authStatus: ITermAuthStatus = .idle

  @State private var mode: UsageMode = .office
  @State private var workspaces: [HaiyinProject] = []
  @State private var aboutMeText: String = ""

  private let stepTitles = ["环境检测", "使用场景", "工作区与守则"]

  var body: some View {
    VStack(spacing: 0) {
      topHeader
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
        .background(DS.surface)

      Rectangle().fill(DS.divider).frame(height: 1)

      ScrollView {
        VStack(alignment: .leading, spacing: 18) {
          switch step {
          case 0: stepEnvironment
          case 1: stepScenario
          default: stepWorkspacesAndRule
          }
        }
        .padding(24)
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      .background(DS.canvas)

      Rectangle().fill(DS.divider).frame(height: 1)

      bottomBar
        .padding(.horizontal, 24)
        .padding(.vertical, 14)
        .background(DS.surface)
    }
    .frame(width: 680, height: 570)
    .onAppear {
      hydrateInitialState()
      detectEnvironment()
      if let raw = UserDefaults.standard.string(forKey: "onboardingStep"), let s = Int(raw), (0...2).contains(s) {
        step = s
      }
    }
  }

  // MARK: - 顶部步骤条

  private var topHeader: some View {
    HStack(spacing: 12) {
      IconTile(symbol: "brain.head.profile", color: .desk, size: 36)
      VStack(alignment: .leading, spacing: 2) {
        Text("欢迎使用海印")
          .font(.title3.weight(.semibold))
        Text("三步完成本机配置，所有数据只留在你的电脑上")
          .font(.caption)
          .foregroundStyle(.secondary)
      }

      Spacer()

      HStack(spacing: 6) {
        ForEach(0..<3, id: \.self) { idx in
          Button {
            withAnimation(.easeInOut(duration: 0.15)) { step = idx }
          } label: {
            HStack(spacing: 5) {
              Text("\(idx + 1)")
                .font(.system(size: 10.5, weight: .bold).monospacedDigit())
                .foregroundStyle(step == idx ? .white : (idx < step ? Color.green : .secondary))
                .frame(width: 18, height: 18)
                .background(
                  Circle().fill(
                    step == idx ? Color.desk : (idx < step ? Color.green.opacity(0.16) : DS.subtleFill)
                  )
                )
              Text(stepTitles[idx])
                .font(.caption.weight(step == idx ? .semibold : .regular))
                .foregroundStyle(step == idx ? .primary : .secondary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Capsule().fill(step == idx ? DS.selectedFill : Color.clear))
          }
          .buttonStyle(.plain)
        }
      }
    }
  }

  // MARK: - 第 1 页：环境检测与授权

  private var stepEnvironment: some View {
    VStack(alignment: .leading, spacing: 16) {
      HStack {
        VStack(alignment: .leading, spacing: 3) {
          Text("1. 检查本机环境")
            .font(.headline)
          Text("海印配合 iTerm2 与你本机已装的 AI 命令行使用；未安装的工具可自行去官网安装，App 不会改动它们的全局配置。")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        Spacer()
        Button {
          detectEnvironment()
        } label: {
          Label("重新检测", systemImage: "arrow.clockwise")
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
      }

      // 核心组件检测卡片
      VStack(spacing: 0) {
        envRow(
          icon: "terminal.fill",
          color: .green,
          name: "iTerm2",
          subtitle: "承载 AI 会话的终端窗口",
          installed: itermInstalled,
          badge: itermInstalled ? "已安装" : "未检测到",
          installURL: "https://iterm2.com/"
        )
        dividerInset
        envRow(
          icon: "sparkles",
          color: .orange,
          name: "Claude Code（claude）",
          subtitle: "Anthropic 官方终端 AI 助手",
          installed: installedTools.contains("claude"),
          badge: installedTools.contains("claude") ? "已安装" : "未安装",
          installURL: "https://docs.anthropic.com/en/docs/claude-code"
        )
        dividerInset
        envRow(
          icon: "wand.and.stars",
          color: .blue,
          name: "Antigravity CLI（agy）",
          subtitle: "Google Antigravity 命令行 AI 助手",
          installed: installedTools.contains("agy"),
          badge: installedTools.contains("agy") ? "已安装" : "未安装",
          installURL: nil
        )
        dividerInset
        envRow(
          icon: "chevron.left.forwardslash.chevron.right",
          color: .teal,
          name: "Codex CLI（codex）",
          subtitle: "OpenAI 终端 AI 助手",
          installed: installedTools.contains("codex"),
          badge: installedTools.contains("codex") ? "已安装" : "未安装",
          installURL: "https://github.com/openai/codex"
        )
        dividerInset
        envRow(
          icon: "wrench.and.screwdriver.fill",
          color: .desk,
          name: "内置命令行（haiyin）",
          subtitle: "统一管理 AI 群聊协作与多账号额度（已随 App 内置）",
          installed: haiyinCliReady,
          badge: haiyinCliReady ? "已就绪" : "将在启动时链接",
          installURL: nil
        )
        dividerInset
        envRow(
          icon: "gauge.with.dots.needle.67percent",
          color: .indigo,
          name: "知量（可选配套）",
          subtitle: "实时显示各家 AI 额度百分比，并汇总完整 Token 消耗（含 OpenCode）",
          installed: zhiliangInstalled,
          badge: zhiliangInstalled ? "已安装" : "可选下载",
          installURL: ZhiliangApp.downloadURL
        )
      }
      .surfaceCard(radius: 12)

      // iTerm2 自动化授权卡片
      VStack(alignment: .leading, spacing: 10) {
        HStack(spacing: 10) {
          IconTile(symbol: "hand.raised.fill", color: .indigo, size: 32)
          VStack(alignment: .leading, spacing: 2) {
            Text("控制 iTerm2 的自动化权限")
              .font(.callout.weight(.semibold))
            Text("用于列出已打开的 AI 分屏和一键切回终端；App 本身不会自动往终端打字。")
              .font(.caption)
              .foregroundStyle(.secondary)
          }
          Spacer()
          Button {
            testITermAuthorization()
          } label: {
            if authStatus == .checking {
              ProgressView().controlSize(.small)
            } else {
              Text("测试授权")
            }
          }
          .buttonStyle(.bordered)
          .controlSize(.small)
          .disabled(authStatus == .checking)
        }

        authStatusBanner
      }
      .padding(14)
      .surfaceCard(radius: 12)

      if installedTools.isEmpty {
        HStack(spacing: 8) {
          Image(systemName: "info.circle.fill").foregroundStyle(.orange)
          Text("目前还没检测到 claude / agy / codex，你依然可以先完成引导，装好任意一个后再点「新会话」即可使用。")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.orange.opacity(0.08)))
      }
    }
  }

  private var dividerInset: some View {
    Rectangle().fill(DS.divider).frame(height: 1).padding(.leading, 56)
  }

  private func envRow(
    icon: String,
    color: Color,
    name: String,
    subtitle: String,
    installed: Bool,
    badge: String,
    installURL: String?
  ) -> some View {
    HStack(spacing: 12) {
      IconTile(symbol: icon, color: installed ? color : .gray, size: 30)
      VStack(alignment: .leading, spacing: 2) {
        Text(name).font(.callout.weight(.medium))
        Text(subtitle).font(.caption).foregroundStyle(.secondary)
      }
      Spacer()
      HStack(spacing: 8) {
        if !installed, let urlStr = installURL, let url = URL(string: urlStr) {
          Button("官网说明") {
            NSWorkspace.shared.open(url)
          }
          .buttonStyle(.borderless)
          .font(.caption)
          .foregroundStyle(Color.accentColor)
        }
        HStack(spacing: 4) {
          Image(systemName: installed ? "checkmark.circle.fill" : "circle")
            .font(.system(size: 11))
          Text(badge)
            .font(.caption.weight(.medium))
        }
        .foregroundStyle(installed ? Color.green : .secondary)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Capsule().fill(installed ? Color.green.opacity(0.12) : DS.subtleFill))
      }
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 10)
  }

  @ViewBuilder
  private var authStatusBanner: some View {
    switch authStatus {
    case .idle:
      EmptyView()
    case .checking:
      HStack(spacing: 6) {
        ProgressView().controlSize(.small)
        Text("正在检测 iTerm2 连接状态…").font(.caption).foregroundStyle(.secondary)
      }
    case .authorized(let count):
      HStack(spacing: 6) {
        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        Text("已获授权，当前检测到 \(count) 个 iTerm2 分屏。").font(.caption).foregroundStyle(.green)
      }
    case .notRunning:
      HStack(spacing: 8) {
        Image(systemName: "info.circle.fill").foregroundStyle(.secondary)
        Text("iTerm2 当前未打开，需要启动 AI 会话时再打开即可。").font(.caption).foregroundStyle(.secondary)
        Spacer()
        if itermInstalled {
          Button("打开 iTerm2") {
            if let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.googlecode.iterm2") {
              NSWorkspace.shared.openApplication(at: u, configuration: NSWorkspace.OpenConfiguration())
            }
          }
          .buttonStyle(.bordered)
          .controlSize(.mini)
        }
      }
    case .denied(let msg):
      HStack(spacing: 8) {
        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        Text(msg).font(.caption).foregroundStyle(.orange)
        Spacer()
        Button("打开系统设置") {
          if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
            NSWorkspace.shared.open(u)
          }
        }
        .buttonStyle(.bordered)
        .controlSize(.mini)
      }
    case .failed(let msg):
      HStack(spacing: 6) {
        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        Text(msg).font(.caption).foregroundStyle(.secondary)
      }
    }
  }

  // MARK: - 第 2 页：使用场景

  private var stepScenario: some View {
    VStack(alignment: .leading, spacing: 16) {
      VStack(alignment: .leading, spacing: 3) {
        Text("2. 你主要用海印做什么？")
          .font(.headline)
        Text("这只会决定默认展示哪些界面元素和初始角色，随时可以在「设置 → 通用」一键切换，不会删除任何文件。")
          .font(.caption)
          .foregroundStyle(.secondary)
      }

      VStack(spacing: 12) {
        scenarioCard(
          target: .office,
          icon: "briefcase.fill",
          color: .blue,
          title: "日常办公与通用助手",
          subtitle: "适合运营、司库运维、财务核对、写作汇报、会议纪要与资料整理",
          bullets: [
            "界面清爽极简，不显示大脑/工人、代码端口与开发任务看板",
            "新开 AI 会话默认「自由对话」，按需一键选用报表核对、公文汇报、会议纪要等角色",
            "保留 AI 群聊围观、工作台通用动作包（不限文件类型）与多账号额度管理",
          ]
        )

        scenarioCard(
          target: .devCollab,
          icon: "cpu.fill",
          color: .desk,
          title: "软件开发与多 AI 协作",
          subtitle: "适合多窗口并行编程、大脑调度多个工人、TODO 导线看板与工程流水线",
          bullets: [
            "开启「多 AI 协作模式」：显示大脑 / 工人协作身份、导线任务看板与开发端口",
            "保留并支持「调度大脑 / 开发工人 / 验收员」预设与 BRAIN.md / WORKER.md / QA.md 守则",
            "工作台启用全部已装动作包与并行任务队列",
          ]
        )
      }
    }
  }

  private func scenarioCard(
    target: UsageMode,
    icon: String,
    color: Color,
    title: String,
    subtitle: String,
    bullets: [String]
  ) -> some View {
    let selected = mode == target
    return Button {
      withAnimation(.easeInOut(duration: 0.14)) { mode = target }
    } label: {
      HStack(alignment: .top, spacing: 14) {
        IconTile(symbol: icon, color: color, size: 40)
        VStack(alignment: .leading, spacing: 6) {
          HStack(spacing: 8) {
            Text(title)
              .font(.callout.weight(.semibold))
              .foregroundStyle(.primary)
            Spacer()
            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
              .font(.system(size: 18))
              .foregroundStyle(selected ? color : Color.secondary.opacity(0.45))
          }
          Text(subtitle)
            .font(.caption)
            .foregroundStyle(.secondary)
          VStack(alignment: .leading, spacing: 4) {
            ForEach(bullets, id: \.self) { b in
              HStack(alignment: .top, spacing: 6) {
                Circle().fill(color.opacity(0.75)).frame(width: 4.5, height: 4.5).padding(.top, 5)
                Text(b)
                  .font(.caption)
                  .foregroundStyle(.secondary)
                  .fixedSize(horizontal: false, vertical: true)
              }
            }
          }
          .padding(.top, 2)
        }
      }
      .padding(16)
      .frame(maxWidth: .infinity, alignment: .leading)
      .surfaceCard(radius: 12, selected: selected)
      .overlay(
        RoundedRectangle(cornerRadius: 12, style: .continuous)
          .strokeBorder(selected ? color.opacity(0.7) : Color.clear, lineWidth: 1.5)
      )
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
  }

  // MARK: - 第 3 页：工作区与可选「关于我.md」

  private var stepWorkspacesAndRule: some View {
    VStack(alignment: .leading, spacing: 18) {
      VStack(alignment: .leading, spacing: 3) {
        Text("3. 你的常用文件放在哪？")
          .font(.headline)
        Text("添加 1～3 个常用文件夹（任意目录都行，不要求是代码仓库），以后点一下就能在那个文件夹里开 AI 会话。")
          .font(.caption)
          .foregroundStyle(.secondary)
      }

      VStack(alignment: .leading, spacing: 10) {
        HStack {
          Text("已选工作区（\(workspaces.count)）")
            .font(.callout.weight(.semibold))
          Spacer()
          Button {
            addFolder()
          } label: {
            Label("添加文件夹…", systemImage: "folder.badge.plus")
          }
          .buttonStyle(.bordered)
          .controlSize(.small)
        }

        if workspaces.isEmpty {
          HStack(spacing: 8) {
            Text("常用快捷添加：").font(.caption).foregroundStyle(.secondary)
            quickDirChip(name: "桌面", path: "~/Desktop")
            quickDirChip(name: "文稿", path: "~/Documents")
            quickDirChip(name: "下载", path: "~/Downloads")
            Spacer()
          }
          .padding(.vertical, 6)
        } else {
          ScrollView {
            VStack(spacing: 6) {
              ForEach(workspaces) { ws in
                HStack(spacing: 10) {
                  IconTile(symbol: ws.icon ?? "folder.fill", color: .named(ws.color ?? "blue"), size: 26)
                  VStack(alignment: .leading, spacing: 1) {
                    Text(ws.name).font(.callout.weight(.medium))
                    Text(ws.path).font(.caption2).foregroundStyle(.secondary)
                  }
                  Spacer()
                  Button {
                    workspaces.removeAll { $0.path == ws.path }
                  } label: {
                    Image(systemName: "xmark.circle.fill")
                      .foregroundStyle(.secondary)
                  }
                  .buttonStyle(.plain)
                  .help("从列表移除（不删硬盘文件）")
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.subtleFill))
              }
            }
          }
          .frame(maxHeight: 165)
        }
      }
      .padding(14)
      .surfaceCard(radius: 12)

      // 可选：建一份极简「关于我.md」
      VStack(alignment: .leading, spacing: 8) {
        HStack {
          Text("关于我.md（可选，不填也能直接开干）")
            .font(.callout.weight(.semibold))
          Spacer()
          Text("存至 \(HaiyinPaths.pretty(HaiyinPaths.ruleFile("关于我.md")))")
            .font(.caption2)
            .foregroundStyle(.tertiary)
        }
        Text("可以写 2～3 句你的工作背景、回复偏好或数据安全红线；之后随时在新建会话或角色预设里按需勾选。")
          .font(.caption)
          .foregroundStyle(.secondary)

        TextField(
          "例：我是银行司库运维人员，回答请先给结论再给明细；客户真实姓名和账号绝不贴给 AI。",
          text: $aboutMeText,
          axis: .vertical
        )
        .textFieldStyle(.plain)
        .font(.callout)
        .lineLimit(3...5)
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.canvas))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.border, lineWidth: 1))
      }
      .padding(14)
      .surfaceCard(radius: 12)
    }
  }

  private func quickDirChip(name: String, path: String) -> some View {
    let expanded = HaiyinPaths.expand(path)
    let exists = FileManager.default.fileExists(atPath: expanded)
    return Button {
      guard exists else { return }
      if !workspaces.contains(where: { HaiyinPaths.expand($0.path) == expanded }) {
        workspaces.append(HaiyinProject(name: name, path: path, note: nil, icon: "folder.fill", color: "blue", pinned: false))
      }
    } label: {
      Label(name, systemImage: "plus")
        .font(.caption)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(Capsule().fill(DS.subtleFill))
        .overlay(Capsule().strokeBorder(DS.border, lineWidth: 0.75))
    }
    .buttonStyle(.plain)
    .disabled(!exists)
    .opacity(exists ? 1 : 0.45)
  }

  // MARK: - 底部按钮栏

  private var bottomBar: some View {
    HStack {
      Button("跳过引导") {
        ConfigStore.shared.config.onboardingCompleted = true
        ConfigStore.shared.save()
        dismiss()
      }
      .buttonStyle(.plain)
      .font(.callout)
      .foregroundStyle(.secondary)

      Spacer()

      if step > 0 {
        Button("上一步") {
          withAnimation(.easeInOut(duration: 0.15)) { step -= 1 }
        }
        .buttonStyle(.bordered)
      }

      if step < 2 {
        Button("下一步") {
          withAnimation(.easeInOut(duration: 0.15)) { step += 1 }
        }
        .buttonStyle(.borderedProminent)
        .keyboardShortcut(.defaultAction)
      } else {
        Button("完成并开始使用") {
          finishOnboarding()
        }
        .buttonStyle(.borderedProminent)
        .keyboardShortcut(.defaultAction)
      }
    }
  }

  // MARK: - 逻辑方法

  private func hydrateInitialState() {
    let cfg = ConfigStore.shared.config
    mode = cfg.multiAgentCollab ? .devCollab : .office
    workspaces = cfg.workspaces
    let aboutDoc = RuleDoc(id: "关于我.md")
    let snap = RuleDoc.load(aboutDoc)
    if snap.exists {
      aboutMeText = snap.text
    }
  }

  private func detectEnvironment() {
    let fm = FileManager.default
    itermInstalled =
      NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.googlecode.iterm2") != nil
      || fm.fileExists(atPath: "/Applications/iTerm.app")
      || fm.fileExists(atPath: HaiyinPaths.expand("~/Applications/iTerm.app"))

    installedTools = Set(AccountManager.installedTools().map(\.rawValue))
    haiyinCliReady = fm.isExecutableFile(atPath: HaiyinPaths.base + "/bin/haiyin")
    zhiliangInstalled = ZhiliangApp.installed
  }

  private func testITermAuthorization() {
    authStatus = .checking
    Task.detached(priority: .userInitiated) {
      let result: ITermAuthStatus
      do {
        let panes = try ITermBridge.listPanes(timeout: 8)
        result = .authorized(panes.count)
      } catch let err as HaiyinError {
        switch err {
        case .itermNotRunning:
          result = .notRunning
        case .itermError(let msg):
          if msg.contains("权限") || msg.contains("-1743") || msg.contains("Not authorized") {
            result = .denied("还没有授予控制 iTerm2 的权限，请点右侧在系统设置里勾选「海印」。")
          } else {
            result = .failed(msg)
          }
        default:
          result = .failed(err.localizedDescription)
        }
      } catch {
        result = .failed(error.localizedDescription)
      }
      await MainActor.run {
        authStatus = result
      }
    }
  }

  private func addFolder() {
    guard let chosen = chooseFiles(directories: true, files: false, multiple: true) else { return }
    let palette = ["blue", "teal", "indigo", "orange", "purple", "green", "pink"]
    for dir in chosen {
      let pretty = HaiyinPaths.pretty(dir)
      if workspaces.contains(where: { HaiyinPaths.expand($0.path) == dir }) { continue }
      let name = URL(fileURLWithPath: dir).lastPathComponent
      let isGit = FileManager.default.fileExists(atPath: dir + "/.git")
      workspaces.append(
        HaiyinProject(
          name: name,
          path: pretty,
          note: nil,
          icon: isGit ? "chevron.left.forwardslash.chevron.right" : "folder.fill",
          color: palette[workspaces.count % palette.count],
          pinned: false
        )
      )
    }
  }

  private func finishOnboarding() {
    let store = ConfigStore.shared
    store.config.workspaces = workspaces
    store.config.multiAgentCollab = (mode == .devCollab)
    store.config.onboardingCompleted = true

    if mode == .office {
      // 办公模式：至少确保「通用」动作包启用（不删其他已有包，若只有默认包就只开通用）
      if !store.config.enabledPacks.contains("通用") {
        store.config.enabledPacks.append("通用")
      }
      // 如果是全新用户（尚未自定义预设），把 3 个办公模板加入预设库，且不删除已有预设
      let presetStore = PresetStore.shared
      let hasOfficePreset = presetStore.presets.contains {
        ["报表核对", "公文与汇报", "会议纪要"].contains($0.name)
      }
      if !hasOfficePreset {
        for tpl in LaunchPreset.templates where ["tpl-report-check", "tpl-writing", "tpl-meeting"].contains(tpl.id) {
          presetStore.presets.append(
            LaunchPreset(
              id: UUID().uuidString.lowercased(),
              name: tpl.name,
              summary: tpl.summary,
              enabled: true,
              role: tpl.role,
              prompt: tpl.prompt,
              ruleFiles: tpl.ruleFiles,
              tools: ["claude", "agy", "codex"],
              codexYolo: tpl.codexYolo,
              isDefaultForRole: false
            )
          )
        }
        presetStore.save()
      }
    } else {
      // 开发与多 AI 协作模式：启用所有已发现动作包
      for pack in store.packs where !store.config.enabledPacks.contains(pack.name) {
        store.config.enabledPacks.append(pack.name)
      }
    }

    // 如有填写「关于我.md」，保存到 ~/Documents/海印/config/rules/关于我.md
    let trimmedAbout = aboutMeText.trimmingCharacters(in: .whitespacesAndNewlines)
    if !trimmedAbout.isEmpty {
      let doc = RuleDoc(id: "关于我.md")
      let content = trimmedAbout.hasPrefix("#") ? trimmedAbout : "# 关于我\n\n\(trimmedAbout)\n"
      try? RuleDoc.save(content, to: doc)
      RuleStore.shared.reload()
    }

    store.save()
    desk.reload()
    dismiss()
  }
}
