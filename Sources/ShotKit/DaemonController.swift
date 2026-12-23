import AppKit
import CoreGraphics
import ScreenCaptureKit

/// 海印截图常驻进程：`haiyin shot --daemon` 调 `ShotDaemon.run()`，永不返回。
/// - 以 `.accessory` 身份跑（不出 Dock 图标、不占菜单栏）
/// - Carbon 注册截图快捷键（默认 Control+Command+A，config.json 的 shotHotkey 可改，改了当场换）
/// - 按键 → 并发截下所有屏幕 → 全屏冻结遮罩拖框 → 回车进剪贴板 / Esc 取消
/// - 预热：启动时先取好 SCShareableContent、建好遮罩窗口；屏幕变化、唤醒时刷新。不常开 SCStream（免得菜单栏一直亮录屏图标）
public enum ShotDaemon {
  @MainActor
  public static func run() -> Never {
    // 在海印主程序包里（Contents/MacOS/haiyin）跑会被系统当成海印本身，挡住海印正常打开：拒绝
    if Bundle.main.bundleIdentifier == "local.luotao.haiyin" {
      let msg = "不能用海印主程序包里的 haiyin 跑常驻进程（会挡住海印打开），请用 haiyin shot install，它会用 \(ShotLaunchAgent.program)"
      FileHandle.standardError.write(Data((msg + "\n").utf8))
      ShotDaemonLog.write(msg)
      exit(1)
    }
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let controller = ShotDaemonController()
    controller.start()
    withExtendedLifetime(controller) { app.run() }
    exit(0)
  }
}

@MainActor
final class ShotDaemonController {
  private var savePanel: NSSavePanel?
  private var results: [UUID: ShotTextWindow] = [:]
  private var hotkey: ShotHotkey?
  private var state: ShotDaemonState
  private var panels = [ShotOverlayPanel()]
  private weak var selected: ShotOverlayView?
  private var layoutVersion = 0
  private var content: SCShareableContent?
  private var busy = false
  private var signalSources: [DispatchSourceSignal] = []
  private var retryTimer: Timer?
  /// 本进程已经请求过一次屏幕录制授权
  private var askedForAccess = false
  /// 监视 ~/.haiyin/ 目录（config.json 是原子写入、整个文件被替换，盯文件本身会丢，所以盯目录）
  private var configWatcher: DispatchSourceFileSystemObject?
  private var configDebounce: DispatchWorkItem?

  init() {
    let program = CommandLine.arguments.first.map { URL(fileURLWithPath: $0).standardizedFileURL.path } ?? "haiyin"
    state = ShotDaemonState(pid: getpid(), program: program, startedAt: Date(), updatedAt: Date(),
                            hotkeyRegistered: false, hotkeyStatus: 0,
                            screenCaptureAccess: CGPreflightScreenCaptureAccess())
    configure(panels[0])
  }

  private func configure(_ panel: ShotOverlayPanel) {
    let view = panel.overlay
    view.onFinish = { [weak self] image, output in self?.finish(image, output) }
    view.onCancel = { [weak self] in self?.cancel() }
    view.onBeforeSystemDialog = { [weak self] in
      guard let self else { return }
      for overlay in self.panels { overlay.level = .floating }
      NSApp.activate()
    }
    view.onAfterSystemDialog = { [weak self, weak view] in
      guard let self else { return }
      for overlay in self.panels { overlay.level = .screenSaver }
      if let view, let owner = view.window, owner.isVisible {
        owner.makeKeyAndOrderFront(nil)
        owner.makeFirstResponder(view)
      }
    }
    view.onClaim = { [weak self, weak view] in
      guard let self, let view else { return }
      selected = view
      for other in panels where other.overlay !== view { other.overlay.clearSelection() }
      view.window?.makeKey()
      view.window?.makeFirstResponder(view)
    }
    view.canClaim = { [weak self] in self?.selected?.locked != true }
    view.canHover = { [weak self] in self?.selected == nil }
    view.onClearOrCancel = { [weak self] in
      guard let self else { return }
      guard let active = selected else { cancel(); return }
      selected = nil
      active.clearSelection()
      for panel in panels { panel.overlay.refreshHover() }
    }
  }

  func start() {
    // 已有一个常驻进程在跑就不重复起（两个都注册同一快捷键只会有一个成功）
    if let other = ShotDaemonState.running(), other.pid != getpid() {
      FileHandle.standardError.write(Data("海印截图常驻进程已经在跑（pid \(other.pid)），不重复启动。\n".utf8))
      exit(1)
    }

    ShotDaemonLog.write("启动 pid \(state.pid)（\(state.program)）")
    hotkey = ShotHotkey(spec: ShotHotkeySpec.configured()) { [weak self] in self?.hotkeyPressed() }
    applyHotkey(ShotHotkeySpec.configured(), reason: nil)
    watchConfig()
    ShotDaemonLog.write(state.screenCaptureAccess ? "屏幕录制权限：有" : "屏幕录制权限：没有（第一次按快捷键时会请求）")
    let nc = NotificationCenter.default
    nc.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        self.layoutVersion += 1
        if self.panels.contains(where: { $0.isVisible }) { self.cancel() }
        self.content = nil
        self.prewarm(reason: "屏幕变化")
      }
    }
    NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.prewarm(reason: "唤醒") }
    }
    // 授权属于常驻助手，主程序点按钮时请助手自己申请。
    DistributedNotificationCenter.default().addObserver(
      forName: ShotDaemonState.requestAccess, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self, !self.askedForAccess else { return }
        self.requestAccess()
      }
    }
    installSignalHandlers()
    prewarm(reason: "启动")
  }

  // MARK: - 快捷键

  /// 换成这个组合键并注册，结果写进状态文件和日志；失败就开 5 秒重试
  private func applyHotkey(_ spec: ShotHotkeySpec, reason: String?) {
    guard let hk = hotkey else { return }
    retryTimer?.invalidate()
    retryTimer = nil
    let status = hk.register(spec)
    state.hotkey = hk.spec.string
    state.hotkeyRegistered = status == noErr
    state.hotkeyStatus = status
    saveState()
    ShotDaemonLog.write("\(reason.map { "\($0)，" } ?? "")快捷键 \(hk.spec.display) \(shotHotkeyStatusText(status, spec: hk.spec))")
    if status != noErr { scheduleHotkeyRetry() }
  }

  /// 注册失败（多半是微信还占着）就每 5 秒再试一次：站长在微信里让出快捷键后不用重启常驻进程
  private func scheduleHotkeyRetry() {
    retryTimer?.invalidate()
    retryTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] timer in
      MainActor.assumeIsolated {
        guard let self, let hk = self.hotkey else { timer.invalidate(); return }
        let status = hk.register()
        guard status == noErr else { return }
        timer.invalidate()
        self.retryTimer = nil
        self.state.hotkeyRegistered = true
        self.state.hotkeyStatus = status
        self.saveState()
        ShotDaemonLog.write("快捷键 \(hk.spec.display) 重试后注册成功")
      }
    }
  }

  /// 盯着 ~/.haiyin/：config.json 里的 shotHotkey 一变就当场换键（海印设置页改的）
  private func watchConfig() {
    let dir = ShotDaemonPaths.haiyinDir
    let fd = open(dir, O_EVTONLY)
    guard fd >= 0 else {
      ShotDaemonLog.write("监视配置目录失败（\(dir)），改快捷键后要重启常驻进程")
      return
    }
    let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: .main)
    src.setEventHandler { [weak self] in
      MainActor.assumeIsolated { self?.configChanged() }
    }
    src.setCancelHandler { close(fd) }
    src.resume()
    configWatcher = src
  }

  /// 目录里任何文件变动都会触发，等 0.3 秒再读，只在快捷键真变了时重新注册
  private func configChanged() {
    configDebounce?.cancel()
    let work = DispatchWorkItem { [weak self] in
      MainActor.assumeIsolated {
        guard let self, let hk = self.hotkey else { return }
        let next = ShotHotkeySpec.configured()
        guard next != hk.spec else { return }
        self.applyHotkey(next, reason: "设置里把快捷键从 \(hk.spec.display) 改成了 \(next.display)")
      }
    }
    configDebounce = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
  }

  // MARK: - 预热

  /// 只有已经有权限时才预取：没权限时取 SCShareableContent 会弹系统授权框，留到站长按快捷键时再说
  private func prewarm(reason: String) {
    guard CGPreflightScreenCaptureAccess() else { return }
    let version = layoutVersion
    Task { @MainActor in
      let t0 = DispatchTime.now()
      do {
        let snapshot = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard version == layoutVersion, !busy else { return }
        content = snapshot
        preparePanels(NSScreen.screens.count)
        ShotDaemonLog.write("预热（\(reason)）：\(content?.displays.count ?? 0) 块屏，\(Self.ms(since: t0))ms")
      } catch {
        ShotDaemonLog.write("预热（\(reason)）失败：\(error.localizedDescription)")
      }
    }
  }

  // MARK: - 按键 → 出画面

  private func hotkeyPressed() {
    if let savePanel { savePanel.cancel(nil); return }
    let t0 = DispatchTime.now()
    // 遮罩开着时再按一次 = 取消（万一键盘焦点没拿到、Esc 不灵，也有办法退出来）
    if panels.contains(where: { $0.isVisible }) { cancel(); return }
    guard !busy else { return }  // 上一次还在截
    let access = CGPreflightScreenCaptureAccess()
    if access != state.screenCaptureAccess {
      state.screenCaptureAccess = access
      saveState()
    }
    // 注意：CGPreflightScreenCaptureAccess 的结果在进程里是缓存的，站长授权后它仍报「没有」。
    // 所以这里不直接拦，照样去截一次（ScreenCaptureKit 会现查权限），截不了再处理。
    let screens = NSScreen.screens
    guard !screens.isEmpty else { return }
    let version = layoutVersion
    busy = true
    Task { @MainActor in
      do {
        // 预热的显示器可以直接截。窗口会移动、增减，同时刷新一次，避免命中旧位置。
        let snapshot: SCShareableContent
        let images: [CGImage]
        if let cached = content, screens.allSatisfy({ display(for: $0, in: cached) != nil }) {
          async let fresh = SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
          images = try await capture(screens, in: cached)
          snapshot = (try? await fresh) ?? cached
        } else {
          snapshot = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
          images = try await capture(screens, in: snapshot)
        }
        guard version == layoutVersion else { throw ShotDaemonError("屏幕布局已改变，请重新截图") }
        if !state.screenCaptureAccess {
          state.screenCaptureAccess = true
          saveState()
        }
        content = snapshot
        let grab = Self.ms(since: t0)
        show(images, on: screens, windows: visibleWindows(in: snapshot))
        let sizes = images.map { "\($0.width)x\($0.height)" }.joined(separator: "、")
        ShotDaemonLog.write("\(ShotDaemonLog.timingMarker)\(Self.ms(since: t0))ms（其中截屏 \(grab)ms）\(sizes)")
      } catch {
        busy = false
        if access {
          ShotDaemonLog.write("截屏失败：\(error.localizedDescription)")
        } else {
          noAccessPressed()
        }
      }
    }
  }

  /// 没权限时按了快捷键：第一次请求授权；之后再按还截不了，就退出让 launchd 重新拉起
  /// （新进程才读得到站长刚给的权限，KeepAlive 会在 10 秒内重启）
  private func noAccessPressed() {
    if askedForAccess {
      ShotDaemonLog.write("还是截不了：重启常驻进程以读取刚给的屏幕录制权限，几秒后再按")
      hotkey?.unregister()
      exit(0)
    }
    requestAccess()
  }

  private func requestAccess() {
    askedForAccess = true
    state.accessRequested = true
    saveState()
    state.screenCaptureAccess = CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess()
    saveState()
  }

  private func display(for screen: NSScreen, in snapshot: SCShareableContent) -> SCDisplay? {
    let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    return snapshot.displays.first { $0.displayID == id }
  }

  private func capture(_ screens: [NSScreen], in snapshot: SCShareableContent) async throws -> [CGImage] {
    try await withThrowingTaskGroup(of: (Int, CGImage).self) { group in
      for (index, screen) in screens.enumerated() {
        guard let display = display(for: screen, in: snapshot) else {
          throw ShotDaemonError("找不到屏幕「\(screen.localizedName)」")
        }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        config.width = Int((screen.frame.width * screen.backingScaleFactor).rounded())
        config.height = Int((screen.frame.height * screen.backingScaleFactor).rounded())
        config.showsCursor = false
        config.captureResolution = .best
        group.addTask {
          let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
          return (index, image)
        }
      }
      var results: [(Int, CGImage)] = []
      for try await result in group { results.append(result) }
      return results.sorted { $0.0 < $1.0 }.map { $0.1 }
    }
  }

  // SCWindow 提供窗口范围，窗口服务器提供从前到后的顺序。坐标原点在主屏左上角。
  private func visibleWindows(in snapshot: SCShareableContent) -> [CGRect] {
    var frames: [CGWindowID: CGRect] = [:]
    for window in snapshot.windows where window.isOnScreen && window.windowLayer == 0
      && window.owningApplication?.processID != getpid() && !window.frame.isEmpty {
      frames[window.windowID] = window.frame
    }
    let order = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
      as? [[String: Any]] ?? []
    return order.compactMap { info in
      guard let id = info[kCGWindowNumber as String] as? CGWindowID,
            (info[kCGWindowAlpha as String] as? Double ?? 1) > 0 else { return nil }
      return frames[id]
    }
  }

  private func preparePanels(_ count: Int) {
    while panels.count < count {
      let panel = ShotOverlayPanel()
      configure(panel)
      panels.append(panel)
    }
    if panels.count > count { panels.removeLast(panels.count - count) }
  }

  private func show(_ images: [CGImage], on screens: [NSScreen], windows: [CGRect]) {
    preparePanels(screens.count)
    let mouse = NSEvent.mouseLocation
    var key = panels[0]
    for (index, screen) in screens.enumerated() {
      let panel = panels[index]
      let frame = screen.frame
      let local = windows.map {
        CGRect(x: $0.minX - frame.minX, y: screens[0].frame.maxY - $0.maxY - frame.minY,
               width: $0.width, height: $0.height).intersection(CGRect(origin: .zero, size: frame.size))
      }.filter { !$0.isEmpty }
      panel.setFrame(frame, display: false)
      panel.overlay.frame = CGRect(origin: .zero, size: frame.size)
      panel.overlay.reset(image: images[index], scale: screen.backingScaleFactor, windows: local)
      panel.orderFrontRegardless()
      panel.makeFirstResponder(panel.overlay)
      panel.overlay.refreshHover()
      panel.displayIfNeeded()
      if NSMouseInRect(mouse, frame, false) { key = panel }
    }
    key.makeKeyAndOrderFront(nil)
    NSApp.activate()
  }

  // MARK: - 收尾

  private func finish(_ image: CGImage, _ output: ShotOverlayView.Output) {
    switch output {
    case .download:
      // 先结束鼠标按下时的绘图事务，再进入系统存储框的模态循环。
      DispatchQueue.main.async { [weak self] in self?.saveImage(image) }
    case .recognize:
      hide(returnFocus: false)
      let id = UUID()
      let result = ShotTextWindow(image: image)
      results[id] = result
      result.onClose = { [weak self] in self?.results[id] = nil }
      NSApp.activate()
      result.window?.makeKeyAndOrderFront(nil)
    case .clipboard:
      copyImage(image)
    }
  }

  private func saveImage(_ image: CGImage) {
    guard savePanel == nil, let selected, let owner = selected.window, owner.isVisible else { return }
    let panel = ShotDownload.makePanel()
    savePanel = panel
    // 遮罩平时高于系统对话框。临时降低所有屏幕的遮罩，避免挡住存储框和替换确认。
    for overlay in panels { overlay.level = .floating }
    panel.level = .modalPanel
    panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
    NSApp.activate()
    let response = panel.runModal()
    savePanel = nil
    for overlay in panels { overlay.level = .screenSaver }
    guard self.selected === selected, owner.isVisible else { return }
    if response == .OK, let url = panel.url {
      do {
        try ShotDownload.save(image, to: url)
        hide()
        return
      } catch {
        selected.showSaveError(error)
      }
    }
    owner.makeKeyAndOrderFront(nil)
    owner.makeFirstResponder(selected)
  }

  private func copyImage(_ image: CGImage) {
    let rep = NSBitmapImageRep(cgImage: image)
    let pb = NSPasteboard.general
    pb.clearContents()
    if let png = rep.representation(using: .png, properties: [:]) {
      pb.setData(png, forType: .png)
    }
    // 再放一份 TIFF：有些老 App 只认 TIFF
    if let tiff = rep.tiffRepresentation {
      pb.setData(tiff, forType: .tiff)
    }
    ShotDaemonLog.write("已复制到剪贴板 \(image.width)x\(image.height)")
    hide()
  }

  private func cancel() {
    ShotDaemonLog.write("取消")
    hide()
  }

  private func hide(returnFocus: Bool = true) {
    savePanel?.cancel(nil)
    selected = nil
    for panel in panels {
      panel.orderOut(nil)
      panel.overlay.clear()
    }
    busy = false
    // 把焦点还给之前的 App
    if returnFocus && results.isEmpty { NSApp.hide(nil) }
  }

  // MARK: - 状态与退出

  private func saveState() {
    state.updatedAt = Date()
    state.save()
  }

  private func installSignalHandlers() {
    for sig in [SIGTERM, SIGINT, SIGHUP] {
      signal(sig, SIG_IGN)
      let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
      src.setEventHandler { [weak self] in
        MainActor.assumeIsolated {
          self?.hotkey?.unregister()
          ShotDaemonLog.write("退出（收到信号 \(sig)）")
          exit(0)
        }
      }
      src.resume()
      signalSources.append(src)
    }
  }

  private static func ms(since t0: DispatchTime) -> Int {
    Int((DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1_000_000)
  }
}

struct ShotDaemonError: LocalizedError {
  let message: String
  init(_ message: String) { self.message = message }
  var errorDescription: String? { message }
}
