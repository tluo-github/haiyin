import Darwin
import Foundation
import os

/// 本机翻译服务状态快照，适合 CLI 与设置页展示。
public struct ServeStatusInfo: Codable, Equatable, Sendable {
  public let installed: Bool
  public let loaded: Bool
  public let running: Bool
  public let port: Int
  public let backend: ServeBackendKind
  public let configExists: Bool
  public let failureReason: String?

  public init(
    installed: Bool,
    loaded: Bool,
    running: Bool,
    port: Int,
    backend: ServeBackendKind,
    configExists: Bool,
    failureReason: String?
  ) {
    self.installed = installed
    self.loaded = loaded
    self.running = running
    self.port = port
    self.backend = backend
    self.configExists = configExists
    self.failureReason = failureReason
  }
}

/// `haiyin serve` 的开机自启 LaunchAgent：`~/Library/LaunchAgents/local.luotao.haiyin.serve.plist`
/// 写法对照 `ShotLaunchAgent`（`RunAtLoad` + `KeepAlive`），程序路径固定 `/Applications/海印.app/Contents/MacOS/haiyin`。
public enum ServeLaunchAgent {
  public static let label = "local.luotao.haiyin.serve"
  public static let appBundlePath = "/Applications/海印.app"
  public static let program = "/Applications/海印.app/Contents/MacOS/haiyin"
  private static let logger = Logger(subsystem: "local.luotao.haiyin", category: "serve")

  public static var plistPath: String {
    AccountPaths.home.appendingPathComponent("Library/LaunchAgents/\(label).plist").path
  }

  public static var stdoutLogPath: String {
    ServePaths.logsDir.appendingPathComponent("serve.out.log").path
  }

  public static var stderrLogPath: String {
    ServePaths.logsDir.appendingPathComponent("serve.err.log").path
  }

  public static var isInstalled: Bool {
    FileManager.default.fileExists(atPath: plistPath)
  }

  static var domain: String { "gui/\(getuid())" }
  static var service: String { "\(domain)/\(label)" }

  public static var isLoaded: Bool {
    launchctl(["print", service]).status == 0
  }

  /// 安装开机自启：若 `~/.haiyin/serve.json` 不存在先生成并写入 `enabled=true`，写 plist 并 `launchctl bootstrap`。
  public static func install(configURL: URL = ServePaths.configFile) throws {
    guard FileManager.default.isExecutableFile(atPath: program) else {
      throw AccountError("找不到 \(program)，请先安装海印到 /Applications/海印.app")
    }
    var cfg = try ServeConfigStore.ensureExists(at: configURL)
    if cfg.enabled != true {
      cfg.enabled = true
      try ServeConfigStore.save(cfg, to: configURL)
    }

    if isLoaded {
      _ = launchctl(["bootout", service])
    }

    try FileManager.default.createDirectory(at: ServePaths.logsDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(
      atPath: (plistPath as NSString).deletingLastPathComponent,
      withIntermediateDirectories: true
    )

    let plist: [String: Any] = [
      "Label": label,
      "ProgramArguments": [program, "serve"],
      "RunAtLoad": true,
      "KeepAlive": true,
      "LimitLoadToSessionType": "Aqua",
      "StandardOutPath": stdoutLogPath,
      "StandardErrorPath": stderrLogPath,
    ]
    let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    try data.write(to: URL(fileURLWithPath: plistPath), options: .atomic)

    let r = launchctl(["bootstrap", domain, plistPath])
    guard r.status == 0 else {
      throw AccountError("launchctl bootstrap 失败（\(r.status)）：\(r.output)")
    }
  }

  /// 停止服务、删除 LaunchAgent plist，并把 `serve.json` 的 `enabled` 记为 `false`（后续启动、升级不再自动装）。
  public static func uninstall(configURL: URL = ServePaths.configFile) throws {
    if isLoaded {
      let r = launchctl(["bootout", service])
      guard r.status == 0 else {
        throw AccountError("launchctl bootout 失败（\(r.status)）：\(r.output)")
      }
    }
    if isInstalled {
      try FileManager.default.removeItem(atPath: plistPath)
    }
    var cfg = (try? ServeConfigStore.load(from: configURL)) ?? ServeConfig.makeDefault()
    cfg.enabled = false
    try ServeConfigStore.save(cfg, to: configURL)
  }

  /// 判断当前是否运行自正式安装路径 `/Applications/海印.app`。
  public static func isRunningFromApplicationsApp(_ bundlePath: String) -> Bool {
    guard !bundlePath.isEmpty else { return false }
    let normalized = URL(fileURLWithPath: bundlePath).standardizedFileURL.path
    return normalized == appBundlePath
  }

  /// 判断 App 启动时是否应自动安装本机翻译服务 LaunchAgent（纯函数，便于单测）。
  public static func shouldAutoInstall(
    configEnabled: Bool?,
    isInstalled: Bool,
    bundlePath: String,
    programExists: Bool,
    hasSupportedCLI: Bool,
    isRunningTests: Bool,
    isPreviewInstance: Bool
  ) -> Bool {
    guard !isRunningTests, !isPreviewInstance else { return false }
    guard isRunningFromApplicationsApp(bundlePath) else { return false }
    guard configEnabled != false else { return false }
    guard !isInstalled else { return false }
    guard programExists else { return false }
    guard hasSupportedCLI else { return false }
    return true
  }

  /// 本机是否找得到 `claude` 或 `agy` 可执行文件。
  public static func hasAvailableBackendCLI() -> Bool {
    ((try? ClaudeAccounts.binary()) != nil) || ((try? AgyAccounts.binary()) != nil)
  }

  /// App 启动后在后台按条件自动安装本机翻译服务；失败只写日志，不弹窗、不抛错。
  public static func autoInstallIfNeeded(
    bundlePath: String = Bundle.main.bundlePath,
    environment: [String: String] = ProcessInfo.processInfo.environment,
    configURL: URL = ServePaths.configFile
  ) {
    let isTests = NSClassFromString("XCTestCase") != nil
    let isPreview = !(environment["HAIYIN_PREVIEW_CMD_FILE"] ?? "").isEmpty
    let configEnabled = (try? ServeConfigStore.load(from: configURL))?.enabled
    let programExists = FileManager.default.isExecutableFile(atPath: program)
    let hasCLI = hasAvailableBackendCLI()

    guard shouldAutoInstall(
      configEnabled: configEnabled,
      isInstalled: isInstalled,
      bundlePath: bundlePath,
      programExists: programExists,
      hasSupportedCLI: hasCLI,
      isRunningTests: isTests,
      isPreviewInstance: isPreview
    ) else {
      return
    }

    do {
      try install(configURL: configURL)
      logger.info("已自动安装本机翻译服务 LaunchAgent")
    } catch {
      logger.error("自动安装本机翻译服务失败：\(error.localizedDescription, privacy: .public)")
    }
  }

  /// 探测 `127.0.0.1:<port>` 是否有服务在监听（纯本地非阻塞 TCP connect，超时 200ms）。
  public static func isPortListening(_ port: Int) -> Bool {
    guard (1...65535).contains(port) else { return false }
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return false }
    defer { close(fd) }

    let flags = fcntl(fd, F_GETFL, 0)
    _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = in_port_t(port).bigEndian
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")

    let connectResult = withUnsafePointer(to: &addr) { ptr in
      ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
        Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
      }
    }
    if connectResult == 0 { return true }
    guard errno == EINPROGRESS else { return false }

    var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
    let ready = Darwin.poll(&pfd, 1, 200)
    guard ready > 0 else { return false }

    var sockErr: Int32 = 0
    var len = socklen_t(MemoryLayout<Int32>.size)
    guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &sockErr, &len) == 0 else { return false }
    return sockErr == 0
  }

  /// 汇总安装、运行与端口状态。
  public static func status(configURL: URL = ServePaths.configFile) -> ServeStatusInfo {
    let configExists = FileManager.default.fileExists(atPath: configURL.path)
    let config = try? ServeConfigStore.load(from: configURL)
    let port = config?.port ?? ServeConfig.defaultPort
    let backend = config?.backend ?? ServeConfig.defaultBackend

    let installed = isInstalled
    let launchPrint = installed ? launchctl(["print", service]) : (status: Int32(1), output: "")
    let loaded = installed && launchPrint.status == 0
    let running = isPortListening(port)

    var failureReason: String? = nil
    if installed && !running {
      if !FileManager.default.isExecutableFile(atPath: program) {
        failureReason = "未找到 /Applications/海印.app"
      } else if !loaded {
        failureReason = "launchd 未加载，请重新开启"
      } else if let errLine = lastNonEmptyErrorLine() {
        failureReason = errLine
      } else {
        failureReason = "端口 127.0.0.1:\(port) 未就绪"
      }
    }

    return ServeStatusInfo(
      installed: installed,
      loaded: loaded,
      running: running,
      port: port,
      backend: backend,
      configExists: configExists,
      failureReason: failureReason
    )
  }

  private static func lastNonEmptyErrorLine() -> String? {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: stderrLogPath)),
          !data.isEmpty else { return nil }
    let tail = data.suffix(2048)
    let text = String(decoding: tail, as: UTF8.self)
    guard let line = text
      .split(whereSeparator: \.isNewline)
      .map({ $0.trimmingCharacters(in: .whitespaces) })
      .last(where: { !$0.isEmpty }) else { return nil }
    // 防御性过滤，避免日志里意外带出敏感前缀
    if line.contains("hy-") || line.lowercased().contains("bearer ") {
      return "启动失败，请查看 ~/.haiyin/logs/serve.err.log"
    }
    return String(line.prefix(120))
  }

  @discardableResult
  static func launchctl(_ args: [String]) -> (status: Int32, output: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    p.arguments = args
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    do { try p.run() } catch { return (-1, error.localizedDescription) }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    let out = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    return (p.terminationStatus, out)
  }
}
