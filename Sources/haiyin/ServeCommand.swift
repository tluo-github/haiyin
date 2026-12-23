import AccountCore
import Darwin
import Foundation

/// 前台运行退出状态（线程安全，供信号源与监听致命失败回调共享）。
private final class ServeStopLatch: @unchecked Sendable {
  private let lock = NSLock()
  private let semaphore = DispatchSemaphore(value: 0)
  private var triggered = false
  private var fatalMessage: String?

  func trigger(fatal: String? = nil) {
    lock.lock()
    let first = !triggered
    if first {
      triggered = true
      fatalMessage = fatal
    }
    lock.unlock()
    if first {
      semaphore.signal()
    }
  }

  func wait() -> String? {
    semaphore.wait()
    lock.lock()
    defer { lock.unlock() }
    return fatalMessage
  }
}

/// `haiyin serve` 命令入口：本机 OpenAI 兼容翻译服务（常驻 Claude，可切 agy）。
enum ServeCommand {

  static func run(_ args: [String]) -> Int32 {
    guard let sub = args.first else {
      return runForeground()
    }

    let rest = Array(args.dropFirst())
    do {
      switch sub {
      case "install":
        try ServeLaunchAgent.install()
        let cfg = try ServeConfigStore.ensureExists()
        print("已安装开机自启：\(ServeLaunchAgent.plistPath)")
        print("接口地址：http://127.0.0.1:\(cfg.port)/v1（后端：\(cfg.backend.rawValue)）")
        print("查看状态：haiyin serve status；查看 Key：haiyin serve key")
        return 0

      case "uninstall":
        let wasInstalled = ServeLaunchAgent.isInstalled
        try ServeLaunchAgent.uninstall()
        print(wasInstalled ? "已停掉本机翻译服务并删除开机自启。" : "本来就没装本机翻译服务。")
        return 0

      case "status":
        return try runStatus(rest)

      case "backend":
        return try runBackend(rest)

      case "key":
        return try runKey(rest)

      default:
        writeErr("未知 serve 子命令：\(sub)\n运行 haiyin serve -h 查看用法。")
        return 1
      }
    } catch let err as AccountError {
      writeErr("haiyin serve \(sub)：\(err.description)")
      return 1
    } catch {
      writeErr("haiyin serve \(sub) 失败：\(error.localizedDescription)")
      return 1
    }
  }

  /// 前台运行服务（供 launchd 与调试使用），捕获 SIGINT / SIGTERM 优雅退出并清理子进程。
  private static func runForeground() -> Int32 {
    let config: ServeConfig
    do {
      config = try ServeConfigStore.ensureExists()
    } catch {
      writeErr("haiyin serve：读取或初始化配置失败：\(error.localizedDescription)")
      return 1
    }

    let store = ServeConfigStore()
    store.prime(config)
    let stopLatch = ServeStopLatch()

    let server = ServeServer(
      configStore: store,
      port: config.port,
      onFatalError: { reason in
        stopLatch.trigger(fatal: reason)
      }
    )

    let startDone = DispatchSemaphore(value: 0)
    var startError: Error?
    Task {
      do {
        try await server.start()
      } catch {
        startError = error
      }
      startDone.signal()
    }
    startDone.wait()

    if let startError {
      writeErr("haiyin serve：\(startError.localizedDescription)")
      return 1
    }

    // 屏蔽默认信号终止，交由 DispatchSource 优雅关闭监听器与全部子进程
    signal(SIGINT, SIG_IGN)
    signal(SIGTERM, SIG_IGN)

    let signalQueue = DispatchQueue(label: "local.luotao.haiyin.serve.signal")

    let intSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: signalQueue)
    intSource.setEventHandler { stopLatch.trigger() }
    intSource.resume()

    let termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: signalQueue)
    termSource.setEventHandler { stopLatch.trigger() }
    termSource.resume()

    let exitFatal = stopLatch.wait()

    intSource.cancel()
    termSource.cancel()

    let shutdownDone = DispatchSemaphore(value: 0)
    Task {
      await server.stop()
      shutdownDone.signal()
    }
    shutdownDone.wait()

    if let exitFatal {
      writeErr("haiyin serve：\(exitFatal)")
      return 1
    }
    return 0
  }

  private static func runStatus(_ args: [String]) throws -> Int32 {
    let jsonMode = args.contains("--json")
    let extra = args.filter { $0 != "--json" }
    guard extra.isEmpty else {
      writeErr("多余的参数：\(extra.joined(separator: " "))\n运行 haiyin serve status -h 查看用法。")
      return 1
    }

    let info = ServeLaunchAgent.status()
    if jsonMode {
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
      let data = try encoder.encode(info)
      if let text = String(data: data, encoding: .utf8) {
        print(text)
      }
      return 0
    }

    print("运行状态：\(info.running ? "运行中（127.0.0.1:\(info.port)）" : "未运行")")
    print("开机自启：\(info.installed ? (info.loaded ? "已安装" : "已安装（launchd 未加载）") : "未安装")")
    print("当前后端：\(info.backend.rawValue)")
    print("配置文件：\(ServePaths.configFile.path)\(info.configExists ? "" : "（尚未生成）")")
    if let reason = info.failureReason {
      print("异常原因：\(reason)")
    }
    return 0
  }

  private static func runBackend(_ args: [String]) throws -> Int32 {
    guard args.count == 1, let target = ServeBackendKind(rawValue: args[0].lowercased()) else {
      writeErr("用法：haiyin serve backend <claude|agy>")
      return 1
    }
    var config = try ServeConfigStore.ensureExists()
    config.backend = target
    try ServeConfigStore.save(config)
    print("已切到 \(target.rawValue)（无需重启，下一次请求立即生效）")
    return 0
  }

  private static func runKey(_ args: [String]) throws -> Int32 {
    let reset = args.contains("--reset")
    let extra = args.filter { $0 != "--reset" }
    guard extra.isEmpty else {
      writeErr("用法：haiyin serve key [--reset]")
      return 1
    }
    var config = try ServeConfigStore.ensureExists()
    if reset {
      config.key = ServeConfig.generateKey()
      try ServeConfigStore.save(config)
    }
    print(config.key)
    return 0
  }

  private static func writeErr(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
  }
}
