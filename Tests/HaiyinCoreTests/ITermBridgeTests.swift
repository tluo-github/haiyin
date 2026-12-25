import Darwin
import Foundation
import XCTest
@testable import HaiyinCore

final class ITermBridgeTests: XCTestCase {
  private var tempBase: URL!
  private var savedBaseDir: String?
  private var server: PtyHostServer?

  override func setUpWithError() throws {
    savedBaseDir = ProcessInfo.processInfo.environment["HAIYIN_BASE_DIR"]
    tempBase = FileManager.default.temporaryDirectory
      .appendingPathComponent("hy-iterm-t-\(UUID().uuidString.prefix(8))", isDirectory: true)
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

  func testCurrentSessionIdFromEnvPrefersHaiyinPaneId() {
    XCTAssertEqual(
      ITermBridge.currentSessionIdFromEnv([
        "HAIYIN_PANE_ID": "pty-aabbccdd",
        "ITERM_SESSION_ID": "w0t0p0:1111-2222",
      ]),
      "pty-aabbccdd"
    )
    XCTAssertEqual(
      ITermBridge.currentSessionIdFromEnv([
        "HAIYIN_PANE_ID": "   ",
        "ITERM_SESSION_ID": "w0t0p0:1111-2222",
      ]),
      "1111-2222"
    )
    XCTAssertNil(ITermBridge.currentSessionIdFromEnv([:]))
  }

  func testPtySessionRoutesThroughPtyHostWithoutITerm() throws {
    let srv = PtyHostServer(socketPath: HaiyinPaths.hostSocketFile, pidPath: HaiyinPaths.hostPidFile)
    self.server = srv
    try srv.start()

    let session = try PtyHostClient.start(
      command: "/bin/sh",
      directory: tempBase.path,
      title: "路由测试",
      socketPath: HaiyinPaths.hostSocketFile,
      autoStart: false
    )

    // sendLine / pasteText / pressEscape / pressEnter / rename / closeSession 全部经 ITermBridge 自动路由到 PtyHostClient
    try ITermBridge.sendLine(sessionId: session.sessionId, text: "echo BRIDGE_SEND_OK")
    XCTAssertTrue(waitUntil(timeout: 5.0) {
      (try? PtyHostClient.tail(sessionId: session.sessionId, socketPath: HaiyinPaths.hostSocketFile, autoStart: false))?
        .contains("BRIDGE_SEND_OK") == true
    })

    try ITermBridge.pasteText(sessionId: session.sessionId, text: "echo BRIDGE_PASTE_OK")
    XCTAssertTrue(waitUntil(timeout: 5.0) {
      (try? PtyHostClient.tail(sessionId: session.sessionId, socketPath: HaiyinPaths.hostSocketFile, autoStart: false))?
        .contains("BRIDGE_PASTE_OK") == true
    })

    try ITermBridge.pressEscape(sessionId: session.sessionId)
    try ITermBridge.pressEnter(sessionId: session.sessionId)
    try ITermBridge.rename(sessionId: session.sessionId, title: "改名后标题")

    let panes = PtyHostClient.listIfRunning(socketPath: HaiyinPaths.hostSocketFile).map { $0.toITermPane() }
    XCTAssertEqual(panes.count, 1)
    XCTAssertTrue(panes[0].isHostedPty)
    XCTAssertEqual(panes[0].name, "改名后标题")

    // focus 后台 PTY 应给出明确错误而不去调 AppleScript
    XCTAssertThrowsError(try ITermBridge.focus(sessionId: session.sessionId))

    // closeSession 路由到 PtyHostClient.stop
    try ITermBridge.closeSession(sessionId: session.sessionId)
    XCTAssertEqual(PtyHostClient.listIfRunning(socketPath: HaiyinPaths.hostSocketFile), [])
  }

  private func waitUntil(timeout: TimeInterval, condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      if condition() { return true }
      Thread.sleep(forTimeInterval: 0.05)
    }
    return condition()
  }
}
