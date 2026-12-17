import Foundation

/// 截图常驻进程的开机自启：~/Library/LaunchAgents/local.luotao.haiyin.shot.plist
/// RunAtLoad 登录即起，KeepAlive 崩了自动重启；不依赖 Raycast。
public enum ShotLaunchAgent {
  public static let label = "local.luotao.haiyin.shot"
  /// 常驻进程固定用装好的海印里「海印截图」小助手包中的 haiyin（build.sh 重装后 kickstart 一下就换到新版）。
  /// 不用 Contents/MacOS/haiyin：在主程序包里跑 NSApplication 会被系统认成「海印」本身，挡住海印正常打开。
  public static let program = "/Applications/海印.app/Contents/Helpers/海印截图.app/Contents/MacOS/haiyin"

  public static var plistPath: String { NSHomeDirectory() + "/Library/LaunchAgents/\(label).plist" }
  public static var isInstalled: Bool { FileManager.default.fileExists(atPath: plistPath) }
  static var domain: String { "gui/\(getuid())" }
  static var service: String { "\(domain)/\(label)" }

  /// launchd 里是否已加载（装了但被 bootout 过就是 false）
  public static var isLoaded: Bool { launchctl(["print", service]).status == 0 }

  /// 写 plist 并加载；已装过就先卸掉旧的再装
  public static func install() throws {
    guard FileManager.default.isExecutableFile(atPath: program) else {
      throw ShotDaemonError("找不到 \(program)，先运行 ./app/build.sh 装好海印")
    }
    if isLoaded { _ = launchctl(["bootout", service]) }

    let logs = ShotDaemonPaths.logsDir
    try FileManager.default.createDirectory(atPath: logs, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(atPath: (plistPath as NSString).deletingLastPathComponent,
                                            withIntermediateDirectories: true)
    let plist: [String: Any] = [
      "Label": label,
      "ProgramArguments": [program, "shot", "--daemon"],
      "RunAtLoad": true,
      "KeepAlive": true,
      "ProcessType": "Interactive",
      "LimitLoadToSessionType": "Aqua",
      "StandardOutPath": logs + "/shot-daemon.out.log",
      "StandardErrorPath": logs + "/shot-daemon.err.log",
    ]
    let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    try data.write(to: URL(fileURLWithPath: plistPath), options: .atomic)

    let r = launchctl(["bootstrap", domain, plistPath])
    guard r.status == 0 else {
      throw ShotDaemonError("launchctl bootstrap 失败（\(r.status)）：\(r.output)")
    }
  }

  /// 停掉并删除 plist
  public static func uninstall() throws {
    if isLoaded {
      let r = launchctl(["bootout", service])
      guard r.status == 0 else { throw ShotDaemonError("launchctl bootout 失败（\(r.status)）：\(r.output)") }
    }
    if isInstalled { try FileManager.default.removeItem(atPath: plistPath) }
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
