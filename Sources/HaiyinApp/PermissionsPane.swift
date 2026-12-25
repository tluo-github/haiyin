import AccountCore
import HaiyinCore
import SwiftUI

struct PermissionsPane: View {
  @State private var model = PermissionModel.shared
  @State private var store = ConfigStore.shared
  @State private var accountSnap: AccountListSnapshot?
  @State private var lmProbe: LMStudioProbeResult?
  @State private var zhiliangInstalled = ZhiliangApp.installed
  @State private var zhiliangRunning = ZhiliangApp.isRunning

  private var disabledTools: Set<String> { Set(store.config.disabledTools) }

  /// 缺 hooks 的工具（停用的不算）
  private var missingHookTools: [AITool] {
    model.tools.filter { $0.path != nil && $0.installed < $0.total && !disabledTools.contains($0.tool.rawValue) }.map(\.tool)
  }

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 18) {
        systemSection
        toolsSection
        accountShortcutSection
      }
      .padding(22)
    }
    .onAppear {
      model.refresh()
      refreshAccountOverview()
    }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
      model.refresh()
      refreshAccountOverview()
    }
  }

  // MARK: - 1. 系统权限

  private var systemSection: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Label("系统权限", systemImage: "checkmark.shield").font(.headline)
        Spacer()
        if model.busy { ProgressView().controlSize(.small) }
        Button("刷新") {
          model.refresh()
          refreshAccountOverview()
        }
        .disabled(model.busy)
      }
      if let message = model.message {
        Text(message)
          .font(.callout)
          .foregroundStyle(.orange)
          .textSelection(.enabled)
      }
      VStack(spacing: 0) {
        systemRow("自动化 · 控制 iTerm2", "可选 · 仅在使用 iTerm2 标签或『去 iTerm』时需要（默认后台 PTY 无需此项）", model.automation,
                  "Privacy_Automation", optional: true, model.requestAutomation)
        Divider()
        systemRow("屏幕录制", "海印截图（Control + Command + A）", model.recording,
                  "Privacy_ScreenCapture", model.requestRecording)
        Divider()
        systemRow("通知", "工人做完、出错时提醒", model.notifications,
                  "notifications", model.requestNotifications)
      }
      .padding(.horizontal, 14)
      .surfaceCard(radius: 12)
    }
  }

  // MARK: - 2. AI 工具接入（统一单卡紧凑布局）

  private var toolsSection: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 10) {
        Label("AI 工具接入", systemImage: "terminal").font(.headline)
        Spacer()
        if !missingHookTools.isEmpty {
          Button("补装 hooks") {
            let targets = missingHookTools
            model.refresh { try HookInstaller.install(tools: targets) }
          }
          .controlSize(.small)
          .disabled(model.busy)
        }
        Toggle("用 hooks 判状态", isOn: Binding(
          get: { store.config.useHooksForStatus },
          set: { value in
            store.config.useHooksForStatus = value
            store.save()
            if value {
              let installed = model.tools.filter { $0.path != nil && !disabledTools.contains($0.tool.rawValue) }.map(\.tool)
              if !installed.isEmpty { model.refresh { try HookInstaller.install(tools: installed) } }
            }
          }
        ))
        .toggleStyle(.switch)
        .controlSize(.small)
        .disabled(model.busy)
        .help("打开时给已安装的工具补装 hooks，关闭后保留配置。")
      }

      VStack(spacing: 0) {
        cliLinkRow
        ForEach(model.tools, id: \.tool) { item in
          Divider()
          toolRow(item)
        }
      }
      .padding(.horizontal, 14)
      .surfaceCard(radius: 12)
      .disabled(model.busy)

      Text("hooks 仅写入带 # haiyin-hook 标记的条目（OpenCode 为独立插件目录），不改动其他设置；开启步骤清单后新会话显示多阶段进度。")
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 4)
    }
  }

  private var cliLinkRow: some View {
    let info: (detail: String, status: String, ok: Bool?, canRepair: Bool) = {
      switch model.cliLink {
      case nil:
        return ("供各家 AI 工具 hooks 调用", "检测中", nil, false)
      case .ok(let target):
        return (HaiyinPaths.pretty(target), "正常", true, false)
      case .missing:
        return ("未找到软链，hooks 将无法执行", "缺失", false, true)
      case .broken(let dest):
        return ("软链已失效（原指向 \(HaiyinPaths.pretty(dest))）", "失效", false, true)
      case .wrongTarget(let current, _):
        return ("指向其他位置（\(HaiyinPaths.pretty(current))）", "需更新", false, true)
      case .regularFile:
        return ("该路径是普通文件而非软链，请手动移走后再修复", "非软链", false, true)
      case .skippedNoBundledBinary:
        return ("当前运行环境不含内置 haiyin", "不适用", nil, false)
      case .failed(let reason):
        return (reason, "异常", false, true)
      }
    }()

    return HStack(spacing: 10) {
      Image(systemName: "link")
        .font(.caption)
        .foregroundStyle(info.ok == false ? .orange : .secondary)
      Text("海印命令行 ~/.haiyin/bin/haiyin")
        .font(.subheadline.weight(.medium))
      Text("·")
        .foregroundStyle(.tertiary)
      Text(info.detail)
        .font(.caption)
        .foregroundStyle(info.ok == false ? .orange : .secondary)
        .lineLimit(1)
        .truncationMode(.middle)
      Spacer(minLength: 8)
      statusPill(info.status, ok: info.ok)
      if info.canRepair {
        Button("修复") { model.repairCLILink() }
          .controlSize(.small)
      }
    }
    .padding(.vertical, 9)
  }

  @ViewBuilder
  private func toolRow(_ item: ToolAccess) -> some View {
    let tool = item.tool
    let disabled = disabledTools.contains(tool.rawValue)
    let present = item.path != nil && !disabled
    let complete = present && item.total > 0 && item.installed == item.total
    let name = tool == .claude ? "Claude Code" : tool.displayName
    let subtitle: String = {
      if disabled {
        return tool == .opencode
          ? "已停用：选 AI 不显示，本地模型与 API 来源一并隐藏；不卸载、不删会话"
          : "已停用：选 AI、快捷按钮、收件面板和额度都不显示；不卸载、不删会话"
      }
      if !present { return "未检测到 \(tool.rawValue) 命令" }
      let ver = item.version ?? "无法读取版本"
      if item.total > 1 { return "\(ver) · \(item.total) 个账号" }
      return ver
    }()

    VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 12) {
        VStack(alignment: .leading, spacing: 2) {
          Text(name)
            .font(.subheadline.weight(.semibold))
          Text(subtitle)
            .font(.caption)
            .foregroundStyle(present && item.version == nil ? .orange : .secondary)
            .lineLimit(1)
        }

        Spacer(minLength: 8)

        if disabled {
          statusPill("已停用", ok: nil)
        } else if !present {
          statusPill("未安装", ok: nil)
          if let installTool = InstallableTool(rawValue: tool.rawValue) {
            let plan = ToolInstaller.plan(for: installTool)
            if plan.canInstallDirectly {
              Button("一键安装") {
                Terminal.run(plan.terminalCommand, in: Paths.home)
              }
              .controlSize(.small)
            } else if let prereq = plan.prerequisiteCommand {
              Button("先装 Homebrew") {
                Terminal.run(prereq, in: Paths.home)
              }
              .controlSize(.small)
            }
          }
        } else {
          // 1. 步骤清单（Claude / Codex 可切换，agy 自带，OpenCode 不支持不显示）
          if tool == .agy {
            statusPill("自带步骤", ok: nil)
              .help("agy 原生自带步骤清单")
          } else if item.supportsSteps || item.steps {
            HStack(spacing: 5) {
              Text("步骤清单")
                .font(.caption)
                .foregroundStyle(.secondary)
              Toggle("", isOn: Binding(
                get: { item.steps },
                set: { enabled in
                  model.refresh { try StepChecklist(tool: tool).setEnabled(enabled, claudeBinary: item.path) }
                }
              ))
              .labelsHidden()
              .toggleStyle(.switch)
              .controlSize(.mini)
            }
            .help("开启后新会话显示多阶段进度")
          }

          // 2. hooks 状态与操作
          let hookLabel: String = {
            if item.needsTrust { return "hooks 待信任" }
            if complete { return "hooks 已装" }
            if item.installed == 0 { return "hooks 未装" }
            return "hooks \(item.installed)/\(item.total)"
          }()
          let hookOK: Bool = complete && !item.needsTrust
          statusPill(hookLabel, ok: hookOK)

          if !complete {
            Button("安装") {
              model.refresh { try HookInstaller.install(tools: [tool]) }
            }
            .controlSize(.small)
          }
          if item.installed > 0 {
            Button("卸载") {
              model.refresh { try HookInstaller.uninstall(tools: [tool]) }
            }
            .controlSize(.small)
          }
        }

        enableToggle(tool: tool, disabled: disabled)
      }

      if present && tool == .codex && item.needsTrust {
        HStack(spacing: 6) {
          Image(systemName: "exclamationmark.triangle.fill")
            .font(.caption2)
            .foregroundStyle(.orange)
          Text("在 Codex 里输入 /hooks，选 Trust all and continue 后即可生效")
            .font(.caption)
            .foregroundStyle(.orange)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
      }
    }
    .padding(.vertical, 10)
  }

  // MARK: - 3. 账号与模型源（精简一行入口，避免与独立页重复）

  private var accountShortcutSection: some View {
    let proxyEnabled = accountSnap?.proxy.isEmpty == false
    let cliTools = model.tools.filter { $0.path != nil && !disabledTools.contains($0.tool.rawValue) }.compactMap { AccountTool(rawValue: $0.tool.rawValue) }
    let loggedIn = cliTools.filter { t in
      accountSnap?.profiles(for: t).contains { $0.loginEmail != nil || $0.email != nil } == true
    }
    let lmReady = lmProbe?.reachable == true
    let lmCount = lmProbe?.models.count ?? 0

    let summaryParts: [String] = {
      var parts: [String] = []
      parts.append(proxyEnabled ? "代理 \(accountSnap?.proxy ?? "")" : "直连网络")
      if !cliTools.isEmpty {
        parts.append("云端 CLI \(loggedIn.count)/\(cliTools.count) 已登录")
      }
      if lmReady {
        parts.append("LM Studio \(lmCount) 个本地模型")
      } else if accountSnap?.lmStudio.enabled == true {
        parts.append("LM Studio 未连接")
      }
      return parts
    }()

    return VStack(alignment: .leading, spacing: 10) {
      Label("账号与模型源", systemImage: "person.badge.key").font(.headline)
      VStack(spacing: 0) {
        HStack(spacing: 10) {
          VStack(alignment: .leading, spacing: 2) {
            Text("代理、云端账号与本地 / API 模型")
              .font(.subheadline.weight(.medium))
            Text(summaryParts.joined(separator: " · "))
              .font(.caption)
              .foregroundStyle(.secondary)
              .lineLimit(1)
          }
          Spacer(minLength: 8)
          Button("前往管理") { Haiyin.shared.openAccounts(.cli) }
            .controlSize(.small)
        }
        .padding(.vertical, 10)

        Divider()

        HStack(spacing: 10) {
          VStack(alignment: .leading, spacing: 2) {
            Text("知量（可选配套）")
              .font(.subheadline.weight(.medium))
            Text("实时显示各家 AI 额度百分比与跨工具完整 Token 统计（含 OpenCode）")
              .font(.caption)
              .foregroundStyle(.secondary)
              .lineLimit(1)
          }
          Spacer(minLength: 8)
          if zhiliangRunning {
            statusPill("运行中", ok: true)
          } else if zhiliangInstalled {
            statusPill("未启动", ok: nil)
            Button("打开知量") { ZhiliangApp.launch() }
              .controlSize(.small)
          } else {
            statusPill("未安装", ok: nil)
            Button("去下载") { ZhiliangApp.openDownloadPage() }
              .controlSize(.small)
          }
        }
        .padding(.vertical, 10)
      }
      .padding(.horizontal, 14)
      .surfaceCard(radius: 12)
    }
  }

  // MARK: - 辅助组件

  /// 「启用」开关：关掉 = 停用这个 AI 工具（只影响显示与启动，不卸载、不删数据，T160）
  private func enableToggle(tool: AITool, disabled: Bool) -> some View {
    Toggle("启用", isOn: Binding(
      get: { !disabled },
      set: { enabled in
        store.config.setTool(tool.rawValue, disabled: !enabled)
        store.save()
        LiveQuota.shared.reloadNow()
        Task { await Collab.shared.refresh() }
      }
    ))
    .toggleStyle(.switch)
    .controlSize(.mini)
    .font(.caption)
    .foregroundStyle(.secondary)
    .help(disabled ? "已停用，打开后全部回来" : "关掉即停用：全 App 不再出现这个工具，haiyin start 也会拒绝启动")
  }

  private func refreshAccountOverview() {
    zhiliangInstalled = ZhiliangApp.installed
    zhiliangRunning = ZhiliangApp.isRunning
    Task {
      let snap = await Task.detached(priority: .utility) {
        AccountManager.listAll(checkKeychain: false)
      }.value
      accountSnap = snap
      guard snap.lmStudio.enabled else { lmProbe = nil; return }
      lmProbe = await LMStudioClient.fetchModels(baseURL: snap.lmStudio.baseURL, timeout: 1.2)
    }
  }

  private func systemRow(_ title: String, _ detail: String, _ state: AccessState, _ pane: String,
                         optional: Bool = false,
                         _ request: @escaping () -> Void) -> some View {
    let screen = pane == "Privacy_ScreenCapture"
    let status: String = switch state {
    case .granted: "已授权"
    case .checking: "检测中"
    case .unavailable: "不适用"
    case .stopped: "未运行"
    default: "未授权"
    }
    let ok: Bool? = state == .granted ? true : (!optional && state.needsAttention ? false : nil)
    return HStack(spacing: 10) {
      VStack(alignment: .leading, spacing: 2) {
        Text(title).font(.subheadline.weight(.medium))
        Text(detail).font(.caption).foregroundStyle(.secondary)
      }
      Spacer(minLength: 8)
      statusPill(status, ok: ok)
      if state == .stopped && screen {
        Button("设置海印截图") { Haiyin.shared.openSettingsTab(.shot) }
          .controlSize(.small)
      } else if state == .request || state == .stopped {
        Button(state == .stopped ? "启动并申请授权" : "申请授权", action: request)
          .controlSize(.small)
      } else if state == .granted || state == .denied {
        Button("打开系统设置") {
          let path = pane == "notifications" ? "com.apple.Notifications-Settings.extension?id=\(Bundle.main.bundleIdentifier ?? "")"
            : "com.apple.preference.security?\(pane)"
          if let url = URL(string: "x-apple.systempreferences:" + path) { NSWorkspace.shared.open(url) }
        }
        .controlSize(.small)
      }
    }
    .padding(.vertical, 9)
  }

  private func statusPill(_ text: String, ok: Bool?) -> some View {
    let color: Color = ok.map { $0 ? .green : .orange } ?? .secondary
    return Text(text)
      .font(.caption.weight(.medium))
      .foregroundStyle(color)
      .padding(.horizontal, 8)
      .padding(.vertical, 3)
      .background(color.opacity(0.12), in: Capsule())
  }
}
