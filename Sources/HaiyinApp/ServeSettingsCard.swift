import AccountCore
import AppKit
import SwiftUI

/// 设置 → 通用 中的「本机翻译服务」卡片。
/// App 只读写 `~/.haiyin/serve.json` 与 LaunchAgent plist，不在 App 进程内运行服务。
struct ServeSettingsCard: View {
  @State private var status: ServeStatusInfo?
  @State private var backend: ServeBackendKind = .claude
  @State private var isBusy = false
  @State private var actionError: String?
  @State private var copiedHint: String?

  private var endpointURL: String {
    let port = status?.port ?? ServeConfig.defaultPort
    return "http://127.0.0.1:\(port)/v1"
  }

  private var statusDisplay: (text: String, color: Color) {
    if let actionError, !actionError.isEmpty {
      return ("起不来：\(actionError)", DS.stateError)
    }
    guard let status else {
      return ("读取中…", .secondary)
    }
    if status.running {
      return ("运行中 · 127.0.0.1:\(status.port)", Color(nsColor: .systemGreen))
    }
    if status.installed {
      let reason = status.failureReason ?? "服务未响应"
      return ("起不来：\(reason)", DS.stateError)
    }
    return ("未开启", .secondary)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack(alignment: .center, spacing: 12) {
        VStack(alignment: .leading, spacing: 4) {
          Text("本机翻译服务")
            .font(.callout.weight(.semibold))
          HStack(spacing: 6) {
            Circle()
              .fill(statusDisplay.color)
              .frame(width: 7, height: 7)
            Text(statusDisplay.text)
              .font(.caption)
              .foregroundStyle(statusDisplay.color == .secondary ? Color.secondary : statusDisplay.color)
              .lineLimit(2)
          }
        }
        Spacer()
        if isBusy {
          ProgressView()
            .controlSize(.small)
        }
        Toggle("", isOn: Binding(
          get: { status?.installed ?? false },
          set: { enable in toggleService(enable) }
        ))
        .labelsHidden()
        .toggleStyle(.switch)
        .disabled(isBusy || status == nil)
      }

      Rectangle().fill(DS.divider).frame(height: 1)

      HStack(alignment: .center, spacing: 12) {
        VStack(alignment: .leading, spacing: 2) {
          Text("翻译后端")
            .font(.callout.weight(.semibold))
          Text("截图翻译和了义共用；agy 较慢，Claude 额度不够时再切")
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        Spacer()
        Picker("", selection: Binding(
          get: { backend },
          set: { next in switchBackend(next) }
        )) {
          Text("Claude").tag(ServeBackendKind.claude)
          Text("agy").tag(ServeBackendKind.agy)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .frame(width: 150)
        .disabled(isBusy || status == nil)
      }

      Rectangle().fill(DS.divider).frame(height: 1)

      HStack(spacing: 8) {
        Button("复制接口地址") {
          copyToPasteboard(endpointURL, hint: "已复制接口地址")
        }
        .buttonStyle(.bordered)
        .controlSize(.small)

        Button("复制 Key") {
          copyKey()
        }
        .buttonStyle(.bordered)
        .controlSize(.small)

        if let copiedHint {
          Text(copiedHint)
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        Spacer()
      }
    }
    .padding(16)
    .surfaceCard(radius: 12)
    .id("serveSettingsCard")
    .task {
      while !Task.isCancelled {
        await refreshStatus()
        try? await Task.sleep(for: .seconds(3))
      }
    }
  }

  private func refreshStatus() async {
    let snapshot = await Task.detached(priority: .utility) {
      let info = ServeLaunchAgent.status()
      let cfgBackend = (try? ServeConfigStore.load())?.backend ?? info.backend
      return (info, cfgBackend)
    }.value
    status = snapshot.0
    backend = snapshot.1
  }

  private func toggleService(_ enable: Bool) {
    guard !isBusy else { return }
    isBusy = true
    actionError = nil
    Task {
      let err: String? = await Task.detached(priority: .userInitiated) {
        do {
          if enable {
            try ServeLaunchAgent.install()
            // 给 launchd 短暂拉起时间，让状态立即反映「运行中」
            try? await Task.sleep(for: .milliseconds(450))
          } else {
            try ServeLaunchAgent.uninstall()
          }
          return nil
        } catch {
          return error.localizedDescription
        }
      }.value
      actionError = err
      await refreshStatus()
      isBusy = false
    }
  }

  private func switchBackend(_ next: ServeBackendKind) {
    guard !isBusy else { return }
    backend = next
    isBusy = true
    actionError = nil
    Task {
      let err: String? = await Task.detached(priority: .userInitiated) {
        do {
          var cfg = try ServeConfigStore.ensureExists()
          cfg.backend = next
          try ServeConfigStore.save(cfg)
          return nil
        } catch {
          return error.localizedDescription
        }
      }.value
      actionError = err
      await refreshStatus()
      isBusy = false
    }
  }

  private func copyKey() {
    do {
      let cfg = try ServeConfigStore.ensureExists()
      copyToPasteboard(cfg.key, hint: "已复制 Key")
    } catch {
      actionError = error.localizedDescription
    }
  }

  private func copyToPasteboard(_ text: String, hint: String) {
    let pb = NSPasteboard.general
    pb.clearContents()
    pb.setString(text, forType: .string)
    copiedHint = hint
    Task {
      try? await Task.sleep(for: .seconds(2))
      if copiedHint == hint {
        copiedHint = nil
      }
    }
  }
}
