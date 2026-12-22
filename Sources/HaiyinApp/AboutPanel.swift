import AppKit
import SwiftUI

/// 「关于海印」窗口（站长 12-12 定：名出《楞严经》卷四；经文用楷体、不滚动、跟随浅色 / 暗夜主题）
enum AboutPanel {
  private static var window: NSWindow?

  static func show() {
    NSApp.activate()
    if let window {
      window.makeKeyAndOrderFront(nil)
      return
    }
    let host = NSHostingController(rootView: AboutView().modifier(Themed()))
    host.sizingOptions = [.intrinsicContentSize]
    let w = NSWindow(contentViewController: host)
    w.title = "关于海印"
    w.styleMask = [.titled, .closable, .fullSizeContentView]
    w.titlebarAppearsTransparent = true
    w.titleVisibility = .hidden
    w.isMovableByWindowBackground = true
    w.isReleasedWhenClosed = false
    w.setContentSize(host.view.fittingSize)
    w.center()
    window = w
    w.makeKeyAndOrderFront(nil)
  }
}

private struct AboutView: View {
  @State private var updater = AppUpdater.shared

  private var version: String {
    let info = Bundle.main.infoDictionary
    let v = info?["CFBundleShortVersionString"] as? String ?? "—"
    let b = info?["CFBundleVersion"] as? String ?? ""
    return b.isEmpty ? "版本 \(v)" : "版本 \(v)（\(b)）"
  }

  /// 楷体：本机有「Kaiti SC」就用，没有时 SwiftUI 自动退回系统字体
  private func kai(_ size: CGFloat) -> Font { .custom("Kaiti SC", size: size) }

  var body: some View {
    VStack(spacing: 0) {
      Image(nsImage: NSApp.applicationIconImage)
        .resizable()
        .frame(width: 64, height: 64)
        .padding(.top, 30)

      Text("海印")
        .font(kai(28))
        .foregroundStyle(.primary)
        .padding(.top, 6)
      Text(version)
        .font(.system(size: 11))
        .foregroundStyle(.tertiary)
        .padding(.top, 4)

      updateSection
        .padding(.top, 10)

      Rectangle()
        .fill(Color.secondary.opacity(0.18))
        .frame(width: 40, height: 1)
        .padding(.top, 16)

      VStack(spacing: 6) {
        Text("如我按指，海印发光；")
        Text("汝暂举心，尘劳先起。")
      }
      .font(kai(20))
      .foregroundStyle(.primary)
      .padding(.top, 16)

      VStack(spacing: 6) {
        Text("大海平静时，万象同时印现海面，一眼全见。")
        Text("海印让你一眼看清每位 AI 在做什么，只照见、不动手。")
      }
      .font(.system(size: 12))
      .foregroundStyle(.primary)
      .multilineTextAlignment(.center)
      .padding(.top, 16)
      .padding(.horizontal, 20)

      Text("本机 AI 协作与调度台 · 数据只存在这台 Mac 上")
        .font(.system(size: 10.5))
        .foregroundStyle(.secondary)
        .padding(.top, 18)
      Text("海印家族：海印 · 微信流 · 知量 · 指月 · 总持（筹备中）")
        .font(.system(size: 10.5))
        .foregroundStyle(.tertiary)
        .padding(.top, 4)
        .padding(.bottom, 20)
    }
    .frame(width: 360)
    .background(DS.canvas)
  }

  @ViewBuilder
  private var updateSection: some View {
    VStack(spacing: 6) {
      Button {
        Task { await updater.check() }
      } label: {
        Text("检查更新")
          .font(.system(size: 11.5))
      }
      .buttonStyle(.bordered)
      .controlSize(.small)
      .disabled(updater.isBusy)

      if case .downloading(let progress) = updater.phase {
        VStack(spacing: 4) {
          if let progress {
            ProgressView(value: progress)
              .progressViewStyle(.linear)
              .frame(width: 180)
          } else {
            ProgressView()
              .controlSize(.mini)
          }
          if let text = updater.statusText {
            Text(text)
              .font(.system(size: 10.5))
              .foregroundStyle(.secondary)
          }
        }
      } else if let text = updater.statusText {
        HStack(spacing: 5) {
          if updater.isBusy {
            ProgressView()
              .controlSize(.mini)
          }
          Text(text)
            .font(.system(size: 10.5))
            .foregroundStyle(isFailedPhase ? DS.stateError : Color.secondary)
            .multilineTextAlignment(.center)
            .lineLimit(2)
        }
        .padding(.horizontal, 24)
      }
    }
  }

  private var isFailedPhase: Bool {
    if case .failed = updater.phase { return true }
    return false
  }
}
