import Darwin
import Foundation
import XCTest
@testable import HaiyinCore

final class TabManagerTests: XCTestCase {
  private var tempBase: URL!
  private var savedBaseDir: String?
  private var server: PtyHostServer?

  override func setUpWithError() throws {
    savedBaseDir = ProcessInfo.processInfo.environment["HAIYIN_BASE_DIR"]
    tempBase = FileManager.default.temporaryDirectory
      .appendingPathComponent("hy-tab-t-\(UUID().uuidString.prefix(8))", isDirectory: true)
    try FileManager.default.createDirectory(at: tempBase, withIntermediateDirectories: true)
    setenv("HAIYIN_BASE_DIR", tempBase.path, 1)
  }

  override func tearDownWithError() throws {
    let sockPath = HaiyinPaths.hostSocketFile
    server?.stop()
    server = nil
    _ = unlink(sockPath)

    if let savedBaseDir {
      setenv("HAIYIN_BASE_DIR", savedBaseDir, 1)
    } else {
      unsetenv("HAIYIN_BASE_DIR")
    }
    if let tempBase {
      try? FileManager.default.removeItem(at: tempBase)
    }
  }

  func testTabManagerListsRenamesAndClosesHostedPty() throws {
    let srv = PtyHostServer(socketPath: HaiyinPaths.hostSocketFile, pidPath: HaiyinPaths.hostPidFile)
    self.server = srv
    try srv.start()

    let session = try PtyHostClient.start(
      command: "/bin/sh",
      directory: tempBase.path,
      title: "托管标签",
      socketPath: HaiyinPaths.hostSocketFile,
      autoStart: false
    )

    // list 应包含后台 PTY，且 state 不应因 pane == 0 被误判为 nil
    let tabs = try TabManager.list()
    let hit = try XCTUnwrap(tabs.first(where: { $0.sessionId == session.sessionId }))
    XCTAssertEqual(hit.name, "托管标签")
    XCTAssertNotNil(hit.state, "后台 PTY 会话不是空槽位，应有有效状态")

    // rename 走 PtyHostClient
    try TabManager.rename(session.sessionId, title: "托管标签-已改名")
    let afterRename = PtyHostClient.listIfRunning(socketPath: HaiyinPaths.hostSocketFile)
    XCTAssertEqual(afterRename.first(where: { $0.sessionId == session.sessionId })?.title, "托管标签-已改名")

    // close 走 PtyHostClient.stop 并确认已从活跃列表移除
    let forgotten = try TabManager.close(session.sessionId, force: true, forget: false)
    XCTAssertEqual(forgotten, [])
    XCTAssertFalse(
      PtyHostClient.listIfRunning(socketPath: HaiyinPaths.hostSocketFile)
        .contains(where: { $0.sessionId == session.sessionId }),
      "关闭后后台 PTY 应从活跃列表彻底移除"
    )
  }
}
