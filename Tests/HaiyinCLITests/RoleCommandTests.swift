import Foundation
import HaiyinCore
import XCTest

/// T147：`haiyin role` 子命令与 `haiyin start --role <自定义角色>` 端到端 CLI 测试（全程临时目录隔离）。
final class RoleCommandTests: XCTestCase {
  private var tempHome: URL!

  override func setUpWithError() throws {
    tempHome = FileManager.default.temporaryDirectory
      .appendingPathComponent("haiyin-t147-cli-\(UUID().uuidString)", isDirectory: true)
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

  private func runCLI(_ args: [String]) throws -> RunResult {
    let exe = try cliBinaryURL()
    let proc = Process()
    proc.executableURL = exe
    proc.arguments = args
    proc.environment = [
      "HOME": tempHome.path,
      "PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin",
      "HAIYIN_BASE_DIR": tempHome.appendingPathComponent(".haiyin").path,
      "HAIYIN_DOCS_DIR": tempHome.appendingPathComponent("Documents/海印").path,
      "HAIYIN_WORKTREES_ROOT": tempHome.appendingPathComponent("Documents/海印/worktrees").path,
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

  func testRoleListAddEditRmAndStartDefaultOpening() throws {
    // 1. 首次 list 返回内置 brain / worker
    let list0 = try runCLI(["role", "list", "--json"])
    XCTAssertEqual(list0.status, 0, list0.stderr)
    let initial = try JSONDecoder().decode([RoleRecord].self, from: Data(list0.stdout.utf8))
    XCTAssertEqual(initial.map(\.id), ["brain", "worker"])

    // 2. add 自定义项目专属大脑角色
    let add = try runCLI([
      "role", "add", "zhen-brain",
      "--name", "震寺大脑",
      "--project", "zaiyinwen-zhen",
      "--color", "rose",
      "--brain",
      "--rule", "BRAIN.md",
      "--rule", "ZHEN.md",
      "--prompt", "先确认佛堂动线。",
      "--json",
    ])
    XCTAssertEqual(add.status, 0, add.stderr)
    let added = try JSONDecoder().decode(RoleRecord.self, from: Data(add.stdout.utf8))
    XCTAssertEqual(added.id, "zhen-brain")
    XCTAssertEqual(added.name, "震寺大脑")
    XCTAssertEqual(added.project, "zaiyinwen-zhen")
    XCTAssertTrue(added.isBrain)
    XCTAssertEqual(added.ruleFiles, ["BRAIN.md", "ZHEN.md"])
    XCTAssertEqual(added.prompt, "先确认佛堂动线。")

    // 3. list --project 置前返回项目专属角色 + 全局角色
    let projList = try runCLI(["role", "list", "--project", "zaiyinwen-zhen", "--json"])
    XCTAssertEqual(projList.status, 0, projList.stderr)
    let projRoles = try JSONDecoder().decode([RoleRecord].self, from: Data(projList.stdout.utf8))
    XCTAssertEqual(projRoles.map(\.id), ["zhen-brain", "brain", "worker"])

    // 4. start --dry-run --role zhen-brain 未手传开场白时自动按角色生成开场白
    let fakeProject = tempHome.appendingPathComponent("proj-zhen")
    try FileManager.default.createDirectory(at: fakeProject, withIntermediateDirectories: true)
    let startDry = try runCLI([
      "start", "claude",
      "--project", fakeProject.path,
      "--role", "zhen-brain",
      "--dry-run", "--json",
    ])
    XCTAssertEqual(startDry.status, 0, startDry.stderr)
    XCTAssertTrue(startDry.stdout.contains("ZHEN.md"), startDry.stdout)
    XCTAssertTrue(startDry.stdout.contains("先确认佛堂动线。"), startDry.stdout)

    // 5. 非法角色 ID 被 parseRole 拒绝
    let badRole = try runCLI(["start", "claude", "--project", fakeProject.path, "--role", "bad role!", "--dry-run"])
    XCTAssertNotEqual(badRole.status, 0)

    // 6. edit 更新角色
    let edit = try runCLI([
      "role", "edit", "zhen-brain",
      "--name", "震寺总控",
      "--no-brain",
      "--color", "amber",
      "--json",
    ])
    XCTAssertEqual(edit.status, 0, edit.stderr)
    let edited = try JSONDecoder().decode(RoleRecord.self, from: Data(edit.stdout.utf8))
    XCTAssertEqual(edited.name, "震寺总控")
    XCTAssertFalse(edited.isBrain)
    XCTAssertEqual(edited.color, "amber")

    // 7. 禁止删除内置 brain，允许删除自定义 zhen-brain
    let rmBuiltin = try runCLI(["role", "rm", "brain"])
    XCTAssertNotEqual(rmBuiltin.status, 0)

    let rmCustom = try runCLI(["role", "rm", "zhen-brain", "--json"])
    XCTAssertEqual(rmCustom.status, 0, rmCustom.stderr)
  }
}
