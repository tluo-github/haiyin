import AppKit
import ShotKit
import SwiftUI

/// 设置页「海印截图」：改快捷键、看常驻进程状态、开关开机自启。
/// App 只写本地 config.json 的 shotHotkey 和 LaunchAgent plist，截图本身由后台的「海印截图」常驻进程做，
/// 它盯着 config.json，快捷键改了当场换，不用重启。
struct ShotSettingsPane: View {
  @State private var store = ConfigStore.shared
  @State private var daemon: ShotDaemonState?
  @State private var agentInstalled = ShotLaunchAgent.isInstalled
  @State private var timings: [Int] = []
  @State private var recording = false
  @State private var keyMonitor: Any?
  @State private var message: (text: String, ok: Bool)?
  @State private var agentBusy = false
  @State private var agentError: String?

  private var configured: ShotHotkeySpec {
    ShotHotkeySpec(string: store.config.shotHotkey).flatMap { $0.isUsable ? $0 : nil } ?? .default
  }

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 16) {
        VStack(alignment: .leading, spacing: 4) {
          Text("海印截图")
            .font(.system(size: 22, weight: .bold))
          Text("按快捷键冻结全屏、拖框选区，回车放进剪贴板，Esc 取消。由后台常驻的「海印截图」处理，海印没开也能截。")
            .font(.callout)
            .foregroundStyle(.secondary)
        }
        hotkeyCard
        statusCard
        autostartCard
      }
      .padding(22)
    }
    .task {
      while !Task.isCancelled {
        refresh()
        try? await Task.sleep(for: .seconds(2))
      }
    }
    .onAppear { store.reload() }
    .onDisappear { stopRecording() }
  }

  // MARK: - 快捷键

  private var hotkeyCard: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(alignment: .center) {
        VStack(alignment: .leading, spacing: 2) {
          Text("截图快捷键").font(.callout.weight(.semibold))
          Text("点右边的按键框，再按下新的组合键（要带 ⌃ / ⌥ / ⌘ 之一），Esc 放弃。按了没反应，多半是被系统或别的 App 占着，换一个。")
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        Spacer(minLength: 16)
        if configured != .default && !recording {
          Button("恢复默认") { save(.default) }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        Button {
          recording ? stopRecording() : startRecording()
        } label: {
          Text(recording ? "请按快捷键…" : configured.symbols)
            .font(.system(size: recording ? 12 : 14, weight: .semibold, design: recording ? .default : .rounded))
            .foregroundStyle(recording ? .secondary : .primary)
            .frame(minWidth: 96)
            .padding(.vertical, 6)
            .padding(.horizontal, 10)
            .background(
              RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(recording ? Color.accentColor.opacity(0.12) : DS.subtleFill)
            )
            .overlay(
              RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(recording ? Color.accentColor : DS.borderStrong, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(recording ? "按下新的组合键，Esc 放弃" : "点一下录新的快捷键")
      }
      if let message {
        Label(message.text, systemImage: message.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
          .font(.caption)
          .foregroundStyle(message.ok ? DS.quotaNormal : DS.quotaWarning)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .padding(16)
    .surfaceCard(radius: 12)
  }

  private func startRecording() {
    message = nil
    recording = true
    keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
      handleRecorded(event)
      return nil  // 录制时吞掉按键，免得触发菜单快捷键
    }
  }

  private func stopRecording() {
    if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
    keyMonitor = nil
    recording = false
  }

  private func handleRecorded(_ event: NSEvent) {
    let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
    if event.keyCode == 53 && flags.intersection([.control, .option, .command, .shift]).isEmpty {
      stopRecording()  // 单按 Esc：放弃
      return
    }
    guard let spec = ShotHotkeySpec(keyCode: event.keyCode, flags: flags) else {
      message = ("这个键不能当快捷键，换字母、数字、F1–F12 或空格。", false)
      return
    }
    guard spec.isUsable else {
      message = ("要带 Control（⌃）、Option（⌥）或 Command（⌘）之一，免得抢走平时打字。", false)
      return
    }
    stopRecording()
    save(spec)
  }

  private func save(_ spec: ShotHotkeySpec) {
    // 先试一下能不能独占：被别的 App 用 Carbon 占着就当场提示，不保存
    // （常驻进程正占着的就是当前这个键，不用试）
    let current = daemon?.hotkeyRegistered == true ? daemon?.hotkeySpec : nil
    if spec != current && ShotHotkey.probe(spec) == -9878 {
      message = ("\(spec.symbols) 被别的 App 占着，换一个，或先去那个 App 里把它让出来。", false)
      return
    }
    store.config.shotHotkey = spec.string
    store.save()
    message = daemon == nil
      ? ("已改成 \(spec.symbols)。常驻进程没在跑，打开下面的「开机自启」后生效。", true)
      : ("已改成 \(spec.symbols)，常驻进程马上换上，不用重启。", true)
  }

  // MARK: - 状态

  private var statusCard: some View {
    VStack(alignment: .leading, spacing: 10) {
      Text("运行状态").font(.callout.weight(.semibold))
      statusRow(
        ok: daemon != nil,
        title: "常驻进程",
        detail: daemon.map { "在跑（pid \($0.pid)，\(Self.timeText($0.startedAt)) 起）" }
          ?? (agentInstalled ? "没在跑：开机自启装了但没起来，看看日志" : "没在跑：打开下面的「开机自启」")
      )
      statusRow(
        ok: daemon?.hotkeyRegistered == true,
        title: "快捷键",
        detail: hotkeyDetail
      )
      HStack(alignment: .firstTextBaseline) {
        statusRow(
          ok: daemon?.screenCaptureAccess == true,
          title: "屏幕录制权限",
          detail: daemon.map { $0.screenCaptureAccess ? "有" : "没有：在系统设置里给「海印截图」打开" } ?? "常驻进程没在跑，看不到"
        )
        Spacer()
        if let d = daemon, !d.screenCaptureAccess {
          Button("打开系统设置") { openScreenCaptureSettings() }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
      }
      HStack(alignment: .firstTextBaseline) {
        statusRow(
          ok: nil,
          title: "最近耗时",
          detail: timings.isEmpty ? "还没有记录" : "按键到出画面 " + timings.map { "\($0)ms" }.joined(separator: "、")
        )
        Spacer()
        Button("查看日志") { NSWorkspace.shared.open(URL(fileURLWithPath: ShotDaemonPaths.logFile)) }
          .buttonStyle(.bordered)
          .controlSize(.small)
          .disabled(!FileManager.default.fileExists(atPath: ShotDaemonPaths.logFile))
      }
    }
    .padding(16)
    .frame(maxWidth: .infinity, alignment: .leading)
    .surfaceCard(radius: 12)
  }

  private var hotkeyDetail: String {
    guard let d = daemon else { return "\(configured.symbols)：常驻进程没在跑，没有注册" }
    let spec = d.hotkeySpec
    if d.hotkeyRegistered { return "\(spec.symbols) 注册成功" }
    if d.hotkeyStatus == -9878 {
      return "\(spec.symbols) 被别的 App 占着（比如微信的截图键），让出来或在上面换一个；让出后 5 秒内自动生效"
    }
    return "\(spec.symbols) 注册失败（错误码 \(d.hotkeyStatus)）"
  }

  /// ok: true 绿点 / false 橙点 / nil 灰点
  private func statusRow(ok: Bool?, title: String, detail: String) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 8) {
      Circle()
        .fill(ok == nil ? Color.secondary.opacity(0.5) : (ok! ? DS.quotaNormal : DS.quotaWarning))
        .frame(width: 7, height: 7)
        .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
      Text(title)
        .font(.callout)
        .frame(width: 92, alignment: .leading)
      Text(detail)
        .font(.callout)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
  }

  // MARK: - 开机自启

  private var autostartCard: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(alignment: .center) {
        VStack(alignment: .leading, spacing: 2) {
          Text("开机自启").font(.callout.weight(.semibold))
          Text("登录 Mac 后自动在后台启动「海印截图」，崩了自动重启；关掉后常驻进程停止、快捷键失效。")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        Spacer(minLength: 16)
        Toggle("开机自启", isOn: Binding(get: { agentInstalled }, set: { setAutostart($0) }))
          .toggleStyle(.switch)
          .labelsHidden()
          .disabled(agentBusy)
      }
      if let agentError {
        Label(agentError, systemImage: "exclamationmark.triangle.fill")
          .font(.caption)
          .foregroundStyle(DS.stateError)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .padding(16)
    .frame(maxWidth: .infinity, alignment: .leading)
    .surfaceCard(radius: 12)
  }

  private func setAutostart(_ on: Bool) {
    agentBusy = true
    agentError = nil
    Task.detached {
      var failure: String?
      do {
        if on { try ShotLaunchAgent.install() } else { try ShotLaunchAgent.uninstall() }
      } catch {
        failure = error.localizedDescription
      }
      let result = failure
      // 给常驻进程一点时间起来、写状态文件
      try? await Task.sleep(for: .milliseconds(600))
      await MainActor.run {
        agentError = result
        agentBusy = false
        refresh()
      }
    }
  }

  // MARK: - 杂项

  private func refresh() {
    daemon = ShotDaemonState.running()
    agentInstalled = ShotLaunchAgent.isInstalled
    timings = ShotDaemonLog.recentTimings(5)
  }

  private func openScreenCaptureSettings() {
    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
      NSWorkspace.shared.open(url)
    }
  }

  private static func timeText(_ d: Date) -> String {
    let f = DateFormatter()
    f.dateFormat = Calendar.current.isDateInToday(d) ? "HH:mm" : "MM-dd HH:mm"
    return f.string(from: d)
  }
}
