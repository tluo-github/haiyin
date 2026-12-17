import Foundation
import XCTest
@testable import haiyin

/// T85：验证 haiyin 两级帮助目录、集中表、子命令详情与 `-h` 零副作用（全程使用临时 HOME）。
final class HaiyinHelpTests: XCTestCase {
  private var tempHome: URL!

  override func setUpWithError() throws {
    tempHome = FileManager.default.temporaryDirectory
      .appendingPathComponent("haiyin-t85-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempHome, withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws {
    if let tempHome {
      try? FileManager.default.removeItem(at: tempHome)
    }
  }

  private struct RunResult {
    let status: Int32
    let stdout: String
    let stderr: String
  }

  private func cliBinaryURL() throws -> URL {
    let productsDir = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
    let candidate = productsDir.appendingPathComponent("haiyin")
    if FileManager.default.isExecutableFile(atPath: candidate.path) {
      return candidate
    }
    throw XCTSkip("未在测试产物目录找到 haiyin 可执行文件：\(candidate.path)")
  }

  private func runCLI(_ args: [String], home: URL? = nil) throws -> RunResult {
    let exe = try cliBinaryURL()
    let isolatedHome = home ?? tempHome!
    let proc = Process()
    proc.executableURL = exe
    proc.arguments = args
    proc.environment = [
      "HOME": isolatedHome.path,
      "PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin",
      "HAIYIN_BASE_DIR": isolatedHome.appendingPathComponent(".haiyin").path,
      "HAIYIN_DOCS_DIR": isolatedHome.appendingPathComponent("Documents/海印").path,
      "HAIYIN_WORKTREES_ROOT": isolatedHome.appendingPathComponent("Documents/海印/worktrees").path,
    ]
    let outPipe = Pipe()
    let errPipe = Pipe()
    proc.standardInput = FileHandle.nullDevice
    proc.standardOutput = outPipe
    proc.standardError = errPipe
    try proc.run()
    let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
    let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
    proc.waitUntilExit()
    return RunResult(
      status: proc.terminationStatus,
      stdout: String(decoding: outData, as: UTF8.self),
      stderr: String(decoding: errData, as: UTF8.self)
    )
  }

  private func snapshotTree(under dir: URL) -> [String] {
    guard let enumerator = FileManager.default.enumerator(atPath: dir.path) else { return [] }
    return (enumerator.allObjects as? [String] ?? []).sorted()
  }

  // MARK: - 1. 一级目录行数与集中表一致性

  func testLevelOneIndexWithin45LinesAndMatchesTable() throws {
    let index = HaiyinHelp.renderIndex()
    let lines = index.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    XCTAssertLessThanOrEqual(lines.count, 45, "一级目录不得超过 45 行，实际 \(lines.count) 行")

    XCTAssertTrue(index.hasPrefix("用法：haiyin <命令> [参数]\n\n"))
    XCTAssertFalse(index.contains("`"))
    XCTAssertFalse(index.contains("**"))
    XCTAssertTrue(index.contains("\n\n看某个命令的详细用法："))
    // 确认六个分组齐全
    for group in HaiyinHelp.Group.allCases {
      XCTAssertTrue(index.contains("\n\n\(group.rawValue)：\n  "), "一级目录缺少分组：\(group.rawValue)")
    }
    XCTAssertTrue(lines.last?.contains("haiyin <命令> -h") == true, "末尾应提示 haiyin <命令> -h")

    // 确认目录里列出的每个命令都在集中表里，且表中每个命令都出现在目录里
    let tableNames = Set(HaiyinHelp.commands.map(\.name))
    let listedCommands = lines
      .filter { $0.hasPrefix("  ") }
      .compactMap { $0.trimmingCharacters(in: .whitespaces).split(separator: " ").first.map(String.init) }
    XCTAssertEqual(listedCommands.count, Set(listedCommands).count, "一级目录不应有重复命令")
    for name in listedCommands {
      XCTAssertTrue(tableNames.contains(name), "一级目录列出了不在帮助表里的命令：\(name)")
    }
    XCTAssertEqual(Set(listedCommands), tableNames, "一级目录应与帮助表命令集合完全一致")

    // 真实跑 haiyin -h / --help / help，确认一致、退出码 0、不碰文件
    for flag in [["-h"], ["--help"], ["help"], []] {
      let res = try runCLI(flag)
      XCTAssertEqual(res.status, 0, "haiyin \(flag.joined(separator: " ")) 应返回 0")
      XCTAssertEqual(res.stdout.trimmingCharacters(in: .newlines), index)
      XCTAssertTrue(res.stderr.isEmpty)
    }
    XCTAssertEqual(snapshotTree(under: tempHome), [], "查看一级目录不得创建任何文件")
  }

  func testDetailSectionsAndPlainText() throws {
    let headings = ["选项：", "子命令：", "说明与注意："]
    for entry in HaiyinHelp.commands {
      for detail in [entry.detail] + entry.subcommands.map(\.detail) {
        XCTAssertFalse(detail.contains("`"))
        XCTAssertFalse(detail.contains("**"))
        let sections = detail.components(separatedBy: "\n\n")
        XCTAssertTrue(sections[0].hasPrefix("用法：\n  haiyin \(entry.name)"))
        let summary = try XCTUnwrap(sections.dropFirst().first)
        XCTAssertFalse(summary.isEmpty)
        XCTAssertFalse(summary.contains("\n"))
        let titles = sections.dropFirst(2).map { String($0.prefix { $0 != "\n" }) }
        XCTAssertEqual(titles, headings.filter { titles.contains($0) }, detail)
        XCTAssertEqual(titles.contains("子命令："), detail == entry.detail && !entry.subcommands.isEmpty)
      }
    }
  }

  // MARK: - 2. 表里每个命令的 -h / --help / help 均退出 0、输出非空、不碰文件

  func testEveryCommandHelpExitsZeroNonEmptyAndTouchesNoFiles() throws {
    for entry in HaiyinHelp.commands {
      for args in [[entry.name, "-h"], [entry.name, "--help"], ["help", entry.name]] {
        let res = try runCLI(args)
        XCTAssertEqual(res.status, 0, "haiyin \(args.joined(separator: " ")) 退出码应为 0，stderr: \(res.stderr)")
        XCTAssertFalse(res.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                       "haiyin \(args.joined(separator: " ")) 输出不应为空")
        XCTAssertTrue(res.stderr.isEmpty, "haiyin \(args.joined(separator: " ")) 不应写 stderr：\(res.stderr)")
        XCTAssertTrue(res.stdout.contains("haiyin \(entry.name)"),
                      "haiyin \(args.joined(separator: " ")) 应包含命令标题")
      }
      for alias in entry.aliases {
        let res = try runCLI([alias, "-h"])
        XCTAssertEqual(res.status, 0, "别名 haiyin \(alias) -h 退出码应为 0")
        XCTAssertEqual(res.stdout.trimmingCharacters(in: .newlines), entry.detail)
      }
      for sub in entry.subcommands {
        let subRes = try runCLI([entry.name, sub.name, "-h"])
        XCTAssertEqual(subRes.status, 0, "haiyin \(entry.name) \(sub.name) -h 退出码应为 0")
        XCTAssertEqual(subRes.stdout.trimmingCharacters(in: .newlines), sub.detail)
      }
    }

    // 未知子命令带 -h 回退到主命令详情
    let fallback = try runCLI(["group", "nonexistent", "-h"])
    XCTAssertEqual(fallback.status, 0)
    XCTAssertEqual(fallback.stdout.trimmingCharacters(in: .newlines), HaiyinHelp.detail(for: "group"))

    // help <命令> <子命令>
    let helpSub = try runCLI(["help", "group", "list"])
    XCTAssertEqual(helpSub.status, 0)
    XCTAssertEqual(helpSub.stdout.trimmingCharacters(in: .newlines), HaiyinHelp.detail(for: "group", subcommand: "list"))

    // 确认临时 HOME 全程零文件写入
    XCTAssertEqual(snapshotTree(under: tempHome), [], "遍历全部命令 -h / --help / help 不得写入任何文件")
  }

  // MARK: - 3. say -h 绝不投递、不写群记录

  func testSayHelpDoesNotDeliverOrWriteChatLogs() throws {
    // 预先在临时 HOME 放一份模拟的 members.json 与项目群目录，验证 say -h 绝不改写
    let baseDir = tempHome.appendingPathComponent(".haiyin", isDirectory: true)
    let chatDir = tempHome.appendingPathComponent("Documents/海印/projects/demo/chats", isDirectory: true)
    try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: chatDir, withIntermediateDirectories: true)
    let membersFile = baseDir.appendingPathComponent("members.json")
    try Data("[]\n".utf8).write(to: membersFile)

    let before = snapshotTree(under: tempHome)

    for args in [
      ["say", "-h"],
      ["say", "--help"],
      ["say", "@claude-haiyin", "-h"],
      ["say", "demo", "@claude-haiyin", "测试正文", "-h"],
      ["say", "@claude-haiyin", "--file", "/nonexistent/path.md", "--help"],
      ["help", "say"],
    ] {
      let res = try runCLI(args)
      XCTAssertEqual(res.status, 0, "haiyin \(args.joined(separator: " ")) 应返回 0，stderr: \(res.stderr)")
      XCTAssertTrue(res.stderr.isEmpty, "不应报错：\(res.stderr)")
      XCTAssertFalse(res.stdout.contains("请提供发言内容"), "不得把 -h 当正文处理")
      XCTAssertEqual(res.stdout.trimmingCharacters(in: .newlines), HaiyinHelp.detail(for: "say"))
    }

    let after = snapshotTree(under: tempHome)
    XCTAssertEqual(before, after, "say -h 不得创建或修改任何群记录/长文文件")
    XCTAssertFalse(FileManager.default.fileExists(atPath: chatDir.appendingPathComponent("chat.jsonl").path))
  }

  // MARK: - 4. 边界：-- 之后的 -h 与未知命令

  func testDashDashAndUnknownHelp() throws {
    // -- 之后的 -h 不被帮助系统拦截
    XCTAssertNil(HaiyinHelp.intercept(["say", "@worker", "--", "-h"]))
    XCTAssertNil(HaiyinHelp.intercept(["start", "claude", "--project", "haiyin", "--", "-h"]))
    XCTAssertNil(HaiyinHelp.intercept(["inbox", "--source", "test", "--chat", "c", "--", "-h"]))
    // 正文里包含 -h 子串不被拦截
    XCTAssertNil(HaiyinHelp.intercept(["say", "@worker", "请修复 -h 参数"]))

    // haiyin help <未知命令> 报未知命令并退出 1，不写文件
    let unknown = try runCLI(["help", "definitely-not-a-command"])
    XCTAssertEqual(unknown.status, 1)
    XCTAssertTrue(unknown.stderr.contains("未知命令"))
    XCTAssertEqual(snapshotTree(under: tempHome), [])
  }
}
