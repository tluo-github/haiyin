import Darwin
import Foundation
import HaiyinCore

/// `haiyin host` 命令入口：管理 Mac 后台 PTY 托管常驻守护进程（`daemon` / `status` / `stop`）。
enum HostCommand {

  private struct StatusPayload: Codable {
    var running: Bool
    var pid: Int32?
    var socketPath: String
    var sessionCount: Int
    var sessions: [PtySessionInfo]
  }

  private struct StopPayload: Codable {
    var stopped: Bool
    var socketPath: String
  }

  static func run(_ args: [String]) -> Int32 {
    let sub = args.first ?? "status"
    let rest = args.isEmpty ? [] : Array(args.dropFirst())

    do {
      switch sub {
      case "daemon":
        return try runDaemon(rest)
      case "status":
        return try runStatus(rest)
      case "stop":
        return try runStop(rest)
      default:
        writeErr("未知 host 子命令：\(sub)\n运行 haiyin host -h 查看用法。")
        return 1
      }
    } catch {
      writeErr("haiyin host \(sub) 失败：\(error.localizedDescription)")
      return 1
    }
  }

  /// 前台运行后台 PTY 守护进程，捕获 `SIGINT` / `SIGTERM` 优雅回收子 PTY 并清理 socket / pid 文件。
  private static func runDaemon(_ args: [String]) throws -> Int32 {
    var socketPath = HaiyinPaths.hostSocketFile
    var it = args.makeIterator()
    while let arg = it.next() {
      switch arg {
      case "--socket":
        guard let next = it.next(), !next.isEmpty else {
          throw HaiyinError.invalidArgument("--socket 缺少路径参数")
        }
        socketPath = next
      default:
        throw HaiyinError.invalidArgument("未知选项：\(arg)\n运行 haiyin host daemon -h 查看用法。")
      }
    }

    let pidPath: String? = (socketPath == HaiyinPaths.hostSocketFile) ? HaiyinPaths.hostPidFile : nil
    let server = PtyHostServer(socketPath: socketPath, pidPath: pidPath)
    try server.start()

    signal(SIGINT, SIG_IGN)
    signal(SIGTERM, SIG_IGN)
    let signalQueue = DispatchQueue(label: "haiyin.ptyhost.signal")

    let intSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: signalQueue)
    intSource.setEventHandler { server.stop() }
    intSource.resume()

    let termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: signalQueue)
    termSource.setEventHandler { server.stop() }
    termSource.resume()

    server.waitUntilStopped()

    intSource.cancel()
    termSource.cancel()
    server.stop()
    return 0
  }

  /// 查看后台 PTY 守护进程状态与活跃会话（绝不触发自启）。
  private static func runStatus(_ args: [String]) throws -> Int32 {
    let (jsonMode, socketPath) = try parseCommonOptions(args, subcommand: "status")
    let pid = PtyHostClient.ping(socketPath: socketPath, timeout: 1.0)
    let running = pid != nil
    let sessions = running ? PtyHostClient.listIfRunning(socketPath: socketPath, timeout: 2.0) : []

    if jsonMode {
      try printJSON(StatusPayload(
        running: running,
        pid: pid,
        socketPath: socketPath,
        sessionCount: sessions.count,
        sessions: sessions
      ))
      return 0
    }

    if let pid {
      print("运行状态：运行中（PID \(pid)）")
    } else {
      print("运行状态：未运行")
    }
    print("Socket：\(socketPath)")
    print("活跃会话：\(sessions.count)")
    for s in sessions {
      print("  \(s.sessionId) | pid:\(s.pid) | \(s.tty) | \(s.title) | \(HaiyinPaths.pretty(s.cwd))")
    }
    return 0
  }

  /// 优雅停止后台 PTY 守护进程并清理全部托管会话（绝不触发自启）。
  private static func runStop(_ args: [String]) throws -> Int32 {
    let (jsonMode, socketPath) = try parseCommonOptions(args, subcommand: "stop")
    let stopped = try PtyHostClient.shutdown(socketPath: socketPath, timeout: 5.0)
    if stopped {
      let deadline = Date().addingTimeInterval(3.0)
      while Date() < deadline, PtyHostClient.ping(socketPath: socketPath, timeout: 0.2) != nil {
        Thread.sleep(forTimeInterval: 0.05)
      }
    }

    if jsonMode {
      try printJSON(StopPayload(stopped: stopped, socketPath: socketPath))
      return 0
    }
    print(stopped ? "已停止后台 PTY 守护进程。" : "后台 PTY 守护进程本来就没运行。")
    return 0
  }

  private static func parseCommonOptions(_ args: [String], subcommand: String) throws -> (json: Bool, socketPath: String) {
    var jsonMode = false
    var socketPath = HaiyinPaths.hostSocketFile
    var it = args.makeIterator()
    while let arg = it.next() {
      switch arg {
      case "--json":
        jsonMode = true
      case "--socket":
        guard let next = it.next(), !next.isEmpty else {
          throw HaiyinError.invalidArgument("--socket 缺少路径参数")
        }
        socketPath = next
      default:
        throw HaiyinError.invalidArgument("未知选项：\(arg)\n运行 haiyin host \(subcommand) -h 查看用法。")
      }
    }
    return (jsonMode, socketPath)
  }

  private static func printJSON<T: Encodable>(_ value: T) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    let data = try encoder.encode(value)
    if let text = String(data: data, encoding: .utf8) {
      print(text)
    }
  }

  private static func writeErr(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
  }
}
