import AccountCore
import HaiyinCore
import SwiftUI
import UserNotifications

@main
struct HaiyinApp: App {
  @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
  @State private var desk: Haiyin
  @State private var collab: Collab
  @State private var chats: ChatThreadsModel
  @State private var updater: AppUpdater

  init() {
    Self.sanitizeTerminalPaneEnvironment()
    _desk = State(initialValue: Haiyin.shared)
    _collab = State(initialValue: Collab.shared)
    _chats = State(initialValue: ChatThreadsModel.shared)
    _updater = State(initialValue: AppUpdater.shared)
  }

  /// 剥离从终端或后台 PTY 启动 App 时继承的分屏环境变量，避免 GUI 被误认成某个终端分屏
  private static func sanitizeTerminalPaneEnvironment() {
    guard NSClassFromString("XCTestCase") == nil else { return }
    unsetenv("HAIYIN_PANE_ID")
    unsetenv("ITERM_SESSION_ID")
    unsetenv("TERM_SESSION_ID")
  }

  var body: some Scene {
    Window("海印", id: "main") {
      MainView()
        .environment(desk)
        .environment(collab)
        .modifier(Themed())
        .frame(minWidth: 960, minHeight: 620)
    }
    .windowStyle(.hiddenTitleBar)
    .defaultSize(width: 1260, height: 800)
    .commands {
      CommandGroup(replacing: .newItem) {}
      CommandGroup(replacing: .appInfo) {
        Button("关于海印") { AboutPanel.show() }
        Button("检查更新…") {
          Task { await updater.check() }
        }
        .disabled(updater.isBusy)
      }
      // ⌘, 统一在主窗口内弹出居中圆角设置浮窗
      CommandGroup(replacing: .appSettings) {
        Button("设置…") { desk.openSettingsTab(.general) }
          .keyboardShortcut(",", modifiers: [.command])
      }
      CommandMenu("导航") {
        Button("新建对话") { desk.openNewChatCanvas() }
          .keyboardShortcut("n", modifiers: [.command])
        Divider()
        Button("会话") {
          desk.pane = .collab
          desk.showingNewChat = false
        }.keyboardShortcut("1", modifiers: [.command])
        Button("全景") {
          let target = AppShellLayoutPolicy.resolvedPane(
            current: .assistant,
            multiAgentCollab: ConfigStore.shared.config.multiAgentCollab
          )
          desk.pane = target
          if target == .collab { desk.showingNewChat = false }
        }.keyboardShortcut("2", modifiers: [.command])
        Button("技能与卡片") {
          desk.pane = .desk
          desk.workbenchTab = .actions
        }.keyboardShortcut("3", modifiers: [.command])
        Button("工作区") { desk.pane = .projects }.keyboardShortcut("4", modifiers: [.command])
        Button("账号与模型源…") { desk.openSettingsTab(.accounts) }.keyboardShortcut("5", modifiers: [.command])
        Divider()
        Button("重新载入配置") { desk.reload() }.keyboardShortcut("r", modifiers: [.command, .shift])
        Button("打开配置文件夹") { Terminal.open(HaiyinPaths.configDir) }
        Divider()
        Button("清除已结束的任务") { desk.clearFinished() }
      }
      CommandGroup(after: .toolbar) {
        ThemePicker().pickerStyle(.inline)
        Divider()
      }
    }

    // 悬浮拖拽区：总在最前面，拖文件进来就弹出选动作的面板
    Window("拖拽区", id: "drop") {
      DropPanel()
        .environment(desk)
        .modifier(Themed())
    }
    .windowStyle(.plain)
    .windowLevel(.floating)
    .windowResizability(.contentSize)
    .windowBackgroundDragBehavior(.enabled)
    .defaultPosition(.topTrailing)
    .defaultLaunchBehavior(.suppressed)

    MenuBarExtra {
      MenuPanel()
        .environment(desk)
        .environment(collab)
        .modifier(Themed())
    } label: {
      let working = collab.rows.contains { $0.state == .working }
      let hasAsks = !chats.pendingAsks.isEmpty
      Image(nsImage: MenuBarIcon.image(filled: working, badge: hasAsks))
    }
    .menuBarExtraStyle(.window)
  }
}

final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
  private var menuBarSyncTask: Task<Void, Never>?

  func applicationDidFinishLaunching(_ notification: Notification) {
    Theme.apply(Theme.current)
    if Bundle.main.bundleIdentifier != nil { UNUserNotificationCenter.current().delegate = self }
    InboxPicker.shared.restore()
    // 启动时自动软链海印命令行与自带技能（隔离预览/测试时不碰真实目录）
    let env = ProcessInfo.processInfo.environment
    if NSClassFromString("XCTestCase") == nil,
       env["HAIYIN_PREVIEW_CMD_FILE"] == nil {
      _ = CLILink.ensure()
      _ = SkillLinks.syncBundledSkills()
      Haiyin.shared.reload()
      startMenuBarBackgroundSync()
      Task.detached(priority: .utility) {
        ServeLaunchAgent.autoInstallIfNeeded()
      }
    }
    PermissionModel.shared.refresh()
  }

  /// 主窗口不可见（关闭、最小化、被完全遮挡或位于其他桌面 Space）时维持后台刷新，与 `Collab.loop()` 严格互补（只读本地文件与进程，零联网）
  private func startMenuBarBackgroundSync() {
    menuBarSyncTask?.cancel()
    menuBarSyncTask = Task { @MainActor in
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(8))
        if Task.isCancelled { break }
        if !Collab.hasVisibleMainWindow() {
          await Collab.shared.refresh(silent: true)
          await ChatThreadsModel.shared.refresh(force: false)
        }
      }
    }
  }

  /// 文件拖到 Dock 图标上、或者 open -a 海印 文件
  func application(_ application: NSApplication, open urls: [URL]) {
    let files = urls.filter(\.isFileURL).filter { !InboxPicker.shared.accept($0) }
    if !files.isEmpty { Haiyin.shared.receive(files.map(\.path)) }
  }

  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    Haiyin.shared.confirmQuit() ? .terminateNow : .terminateCancel
  }

  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    if !flag { Haiyin.shared.showMain() }
    return true
  }

  // 前台时也弹通知横幅
  func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                              withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
    completionHandler([.banner, .sound])
  }

  // 点通知：会话通知直达对应会话；旧任务通知跳到对应任务；其余唤醒主窗口
  func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                              withCompletionHandler completionHandler: @escaping () -> Void) {
    let userInfo = response.notification.request.content.userInfo
    let sessionId = (userInfo["sessionId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
    let idString = userInfo["task"] as? String
    Task { @MainActor in
      if let sessionId, !sessionId.isEmpty {
        Collab.shared.focusSessionFromNotification(sessionId: sessionId)
      } else if let s = idString, let id = UUID(uuidString: s) {
        Haiyin.shared.openQueue(selecting: id)
      } else {
        Haiyin.shared.showMain()
      }
    }
    completionHandler()
  }
}
