import Darwin
import Foundation
import XCTest
@testable import HaiyinCore

final class CLILinkTests: XCTestCase {
  private var tempDir: URL!
  private var fakeHome: String!
  private var appMacOSDir: String!
  private var bundledBinary: String!

  override func setUpWithError() throws {
    tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("haiyin-cli-link-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

    fakeHome = tempDir.appendingPathComponent("home", isDirectory: true).path
    try FileManager.default.createDirectory(atPath: fakeHome, withIntermediateDirectories: true)

    appMacOSDir = tempDir.appendingPathComponent("Haiyin.app/Contents/MacOS", isDirectory: true).path
    try FileManager.default.createDirectory(atPath: appMacOSDir, withIntermediateDirectories: true)
    bundledBinary = try makeExecutable(in: appMacOSDir, name: "haiyin", body: "#!/bin/sh\necho new\n")
  }

  override func tearDownWithError() throws {
    if let tempDir {
      try? FileManager.default.removeItem(at: tempDir)
    }
  }

  private func makeExecutable(in dir: String, name: String, body: String) throws -> String {
    let path = URL(fileURLWithPath: dir).appendingPathComponent(name).standardizedFileURL.path
    try Data(body.utf8).write(to: URL(fileURLWithPath: path))
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    return path
  }

  /// 1. 软链（及 ~/.haiyin/bin 目录）不存在 → 自动建目录并建软链
  func testEnsureCreatesSymlinkWhenMissing() throws {
    let link = CLILink.linkPath(home: fakeHome)
    XCTAssertEqual(CLILink.status(appExecutableDir: appMacOSDir, home: fakeHome), .missing)
    XCTAssertTrue(CLILink.Status.missing.needsAttention)

    let result = CLILink.ensure(appExecutableDir: appMacOSDir, home: fakeHome)
    XCTAssertEqual(result, .ok(target: bundledBinary))
    XCTAssertFalse(result.needsAttention)

    let dest = try FileManager.default.destinationOfSymbolicLink(atPath: link)
    XCTAssertEqual(dest, bundledBinary)
    XCTAssertEqual(CLILink.status(appExecutableDir: appMacOSDir, home: fakeHome), .ok(target: bundledBinary))
  }

  /// 2. 坏链 → 原子替换为正确软链
  func testEnsureReplacesBrokenSymlink() throws {
    let link = CLILink.linkPath(home: fakeHome)
    let binDir = URL(fileURLWithPath: link).deletingLastPathComponent().path
    try FileManager.default.createDirectory(atPath: binDir, withIntermediateDirectories: true)
    let deadTarget = tempDir.appendingPathComponent("Deleted.app/Contents/MacOS/haiyin").path
    try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: deadTarget)

    let before = CLILink.status(appExecutableDir: appMacOSDir, home: fakeHome)
    XCTAssertEqual(before, .broken(destination: deadTarget))
    XCTAssertTrue(before.needsAttention)

    let after = CLILink.ensure(appExecutableDir: appMacOSDir, home: fakeHome)
    XCTAssertEqual(after, .ok(target: bundledBinary))

    let dest = try FileManager.default.destinationOfSymbolicLink(atPath: link)
    XCTAssertEqual(dest, bundledBinary)
    XCTAssertEqual(CLILink.status(appExecutableDir: appMacOSDir, home: fakeHome), .ok(target: bundledBinary))
  }

  /// 3. 指向别处（如旧位置 App）→ 原子替换为当前 App 里的 haiyin
  func testEnsureReplacesSymlinkPointingElsewhere() throws {
    let oldDir = tempDir.appendingPathComponent("OldHaiyin.app/Contents/MacOS", isDirectory: true).path
    try FileManager.default.createDirectory(atPath: oldDir, withIntermediateDirectories: true)
    let oldBinary = try makeExecutable(in: oldDir, name: "haiyin", body: "#!/bin/sh\necho old\n")

    let link = CLILink.linkPath(home: fakeHome)
    let binDir = URL(fileURLWithPath: link).deletingLastPathComponent().path
    try FileManager.default.createDirectory(atPath: binDir, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: oldBinary)

    let before = CLILink.status(appExecutableDir: appMacOSDir, home: fakeHome)
    XCTAssertEqual(before, .wrongTarget(current: oldBinary, expected: bundledBinary))
    XCTAssertTrue(before.needsAttention)

    let after = CLILink.ensure(appExecutableDir: appMacOSDir, home: fakeHome)
    XCTAssertEqual(after, .ok(target: bundledBinary))

    let dest = try FileManager.default.destinationOfSymbolicLink(atPath: link)
    XCTAssertEqual(dest, bundledBinary)
    XCTAssertEqual(CLILink.status(appExecutableDir: appMacOSDir, home: fakeHome), .ok(target: bundledBinary))
  }

  /// 4. 目标位置是普通文件（非软链）→ 绝不覆盖，返回 .regularFile
  func testEnsureDoesNotOverwriteRegularFile() throws {
    let link = CLILink.linkPath(home: fakeHome)
    let binDir = URL(fileURLWithPath: link).deletingLastPathComponent().path
    try FileManager.default.createDirectory(atPath: binDir, withIntermediateDirectories: true)
    let originalContent = "#!/bin/sh\necho user-custom-file\n"
    try Data(originalContent.utf8).write(to: URL(fileURLWithPath: link))

    let before = CLILink.status(appExecutableDir: appMacOSDir, home: fakeHome)
    XCTAssertEqual(before, .regularFile)
    XCTAssertTrue(before.needsAttention)

    let after = CLILink.ensure(appExecutableDir: appMacOSDir, home: fakeHome)
    XCTAssertEqual(after, .regularFile)

    // 确认仍是普通文件且内容未被改动
    var st = stat()
    XCTAssertEqual(lstat(link, &st), 0)
    XCTAssertEqual(st.st_mode & S_IFMT, S_IFREG)
    let readBack = try String(contentsOfFile: link, encoding: .utf8)
    XCTAssertEqual(readBack, originalContent)
  }

  /// 5. 已正确指向目标 → 保持原软链不动（inode 不变）
  func testEnsureNoOpWhenAlreadyCorrect() throws {
    let link = CLILink.linkPath(home: fakeHome)
    XCTAssertEqual(CLILink.ensure(appExecutableDir: appMacOSDir, home: fakeHome), .ok(target: bundledBinary))

    var beforeStat = stat()
    XCTAssertEqual(lstat(link, &beforeStat), 0)

    XCTAssertEqual(CLILink.ensure(appExecutableDir: appMacOSDir, home: fakeHome), .ok(target: bundledBinary))

    var afterStat = stat()
    XCTAssertEqual(lstat(link, &afterStat), 0)
    XCTAssertEqual(beforeStat.st_ino, afterStat.st_ino)
  }

  /// 6. Bundle.main 里找不到 haiyin（如 swift run 开发态）→ ensure 跳过不动，status 对已有有效软链判正常
  func testEnsureSkipsWhenBundledBinaryMissing() throws {
    let emptyDir = tempDir.appendingPathComponent("dev-build", isDirectory: true).path
    try FileManager.default.createDirectory(atPath: emptyDir, withIntermediateDirectories: true)

    let link = CLILink.linkPath(home: fakeHome)
    XCTAssertEqual(CLILink.ensure(appExecutableDir: emptyDir, home: fakeHome), .skippedNoBundledBinary)
    XCTAssertFalse(FileManager.default.fileExists(atPath: link))
    XCTAssertEqual(CLILink.status(appExecutableDir: emptyDir, home: fakeHome), .missing)

    // 若已存在有效软链（例如 build.sh 建过），开发态 status 视为正常且 ensure 不动它
    let binDir = URL(fileURLWithPath: link).deletingLastPathComponent().path
    try FileManager.default.createDirectory(atPath: binDir, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: bundledBinary)

    XCTAssertEqual(CLILink.ensure(appExecutableDir: emptyDir, home: fakeHome), .skippedNoBundledBinary)
    XCTAssertEqual(CLILink.status(appExecutableDir: emptyDir, home: fakeHome), .ok(target: bundledBinary))
  }
}
