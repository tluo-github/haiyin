import Darwin
import Foundation

/// 本机翻译服务状态快照（不含完整 Key，适合 CLI 与设置页展示）。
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
  public static let program = "/Applications/海印.app/Contents/MacOS/haiyin"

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

  /// 安装开机自启：若 `~/.haiyin/serve.json` 不存在先生成，写 plist 并 `launchctl bootstrap`。
  public static func install() throws {
    _ = try ServeConfigStore.ensureExists()

    guard FileManager.default.isExecutableFile(atPath: program) else {
      throw AccountError("找不到 \(program)，请先安装海印到 /Applications/海印.app")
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

  /// 停止服务并删除 LaunchAgent plist（不删 `~/.haiyin/serve.json`，保留已有 Key 与后端选择）。
  public static func uninstall() throws {
    if isLoaded {
      let r = launchctl(["bootout", service])
      guard r.status == 0 else {
        throw AccountError("launchctl bootout 失败（\(r.status)）：\(r.output)")
      }
    }
    if isInstalled {
      try FileManager.default.removeItem(atPath: plistPath)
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
