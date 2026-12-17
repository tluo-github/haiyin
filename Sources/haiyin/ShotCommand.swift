import CoreGraphics
import Foundation
import ShotKit

/// `haiyin shot` 里给人用的那半：快捷键常驻进程与开机自启管理（T40）。
/// AI 用的命令行截图（--app / --screen / --sim）在 ShotAICommand.swift（T41）。
enum ShotCommand {

  static func run(_ args: [String]) -> Int32 {
    let sub = args.first ?? "status"
    do {
      switch sub {
      case "--daemon":
        // 永不返回：一直跑到被 launchd / kill 结束
        MainActor.assumeIsolated { ShotDaemon.run() }
      case "install":
        try ShotLaunchAgent.install()
        print("已装好开机自启：\(ShotDaemonPaths.pretty(ShotLaunchAgent.plistPath))")
        print("常驻进程已拉起，按 \(ShotHotkeySpec.configured().display) 截图。用 haiyin shot status 看状态。")
        return 0
      case "uninstall":
        let was = ShotLaunchAgent.isInstalled
        try ShotLaunchAgent.uninstall()
        print(was ? "已停掉常驻进程并删除开机自启。" : "本来就没装开机自启。")
        return 0
      case "status":
        printStatus()
        return 0
      case "-h", "--help", "help":
        if let text = HaiyinHelp.detail(for: "shot") { print(text) }
        return 0
      case _ where sub.hasPrefix("--"):
        // AI 用的命令行截图（T41）：--app / --screen / --sim / --window / --crop / --project / --task / --name
        try ShotAICommand.run(args)
        return 0
      default:
        FileHandle.standardError.write(Data("未知的 shot 子命令：\(sub)\n".utf8))
        if let text = HaiyinHelp.detail(for: "shot") { print(text) }
        return 1
      }
    } catch {
      FileHandle.standardError.write(Data("haiyin shot \(sub)：\(error.localizedDescription)\n".utf8))
      return 1
    }
  }

  private static func printStatus() {
    let running = ShotDaemonState.running()
    if let s = running {
      print("常驻进程：在跑（pid \(s.pid)，\(format(s.startedAt)) 起，程序 \(ShotDaemonPaths.pretty(s.program))）")
    } else {
      print("常驻进程：没在跑")
    }

    if ShotLaunchAgent.isInstalled {
      print("开机自启：已装（\(ShotDaemonPaths.pretty(ShotLaunchAgent.plistPath))）\(ShotLaunchAgent.isLoaded ? "" : "，但 launchd 没加载，重新 haiyin shot install 一次")")
    } else {
      print("开机自启：没装（haiyin shot install 装上）")
    }

    if let s = running {
      print("快捷键 \(s.hotkeySpec.display)：\(shotHotkeyStatusText(s.hotkeyStatus, spec: s.hotkeySpec))")
      print("屏幕录制权限（常驻进程）：\(s.screenCaptureAccess ? "有" : "没有——去 系统设置 → 隐私与安全性 → 屏幕与系统录音 打开")")
    } else {
      print("快捷键 \(ShotHotkeySpec.configured().display)：常驻进程没在跑，没有注册")
    }
    print("屏幕录制权限（当前终端）：\(CGPreflightScreenCaptureAccess() ? "有" : "没有")（权限按程序分别算，以常驻进程那一行为准）")

    let timings = ShotDaemonLog.recentTimings(5)
    print("最近 \(timings.count) 次按键到出画面：\(timings.isEmpty ? "还没有记录" : timings.map { "\($0)ms" }.joined(separator: "、"))")
    print("日志：\(ShotDaemonPaths.pretty(ShotDaemonPaths.logFile))")
  }

  private static func format(_ d: Date) -> String {
    let f = DateFormatter()
    f.dateFormat = "MM-dd HH:mm"
    return f.string(from: d)
  }
}
