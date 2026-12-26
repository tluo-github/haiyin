import Foundation
import XCTest
@testable import HaiyinCore

/// T241：agy 启动致命错误在在线状态判定、HookStore 落盘与 MQ 高优告警中的联动测试。
final class AgyFatalStartupErrorTests: XCTestCase {
  private var tempDir: URL!

  override func setUpWithError() throws {
    tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("agy-fatal-startup-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws {
    if let tempDir {
      try? FileManager.default.removeItem(at: tempDir)
    }
  }

  // MARK: - resolveOnlineState

  func testResolveOnlineStateReturnsErrorWithAgyLogSourceWhenUnhookedAndFatalErrorPresent() {
    let fatal = "账号不可用：Your current account is not eligible for Antigravity"
    let resolved = HaiyinCoordinator.resolveOnlineState(
      memberId: "t241-repro",
      paneId: "pty-t241-001",
      tool: .agy,
      processStartDate: Date(),
      hookRecords: [],
      liveRecords: [],
      agyFatalError: fatal
    )

    XCTAssertEqual(resolved.stateSource, "agy-log")
    XCTAssertEqual(resolved.inspection.state, .error)
    XCTAssertFalse(resolved.inspection.unrecognized)
    XCTAssertEqual(resolved.inspection.errorDetail, fatal)
  }

  func testResolveOnlineStateKeepsUnhookedForNonAgyToolEvenWhenFatalStringProvided() {
    let resolved = HaiyinCoordinator.resolveOnlineState(
      memberId: "claude-1",
      paneId: "pty-claude-001",
      tool: .claude,
      processStartDate: Date(),
      hookRecords: [],
      liveRecords: [],
      agyFatalError: "账号不可用：不应生效"
    )

    XCTAssertEqual(resolved.stateSource, "unhooked")
    XCTAssertEqual(resolved.inspection.state, .idle)
    XCTAssertTrue(resolved.inspection.unrecognized)
    XCTAssertNil(resolved.inspection.errorDetail)
  }

  func testResolveOnlineStatePrefersHookOverAgyFatalErrorAndSkipsLazyProbe() {
    let now = Date()
    let hook = HookStateRecord(
      tool: .agy,
      sessionId: "conv-real-1",
      paneId: "pty-t241-002",
      event: "PreInvocation",
      state: .working,
      detail: "思考中",
      updatedAt: HaiyinTime.iso(now),
      updatedAtEpoch: now.timeIntervalSince1970
    )

    var probed = false
    func probeFatal() -> String? {
      probed = true
      return "账号不可用：不应被调用"
    }

    let resolved = HaiyinCoordinator.resolveOnlineState(
      memberId: "agy-ok",
      paneId: "pty-t241-002",
      tool: .agy,
      processStartDate: now.addingTimeInterval(-5),
      hookRecords: [hook],
      liveRecords: [],
      agyFatalError: probeFatal()
    )

    XCTAssertFalse(probed, "已命中 hook 时不得触发 agy 日志探查")
    XCTAssertEqual(resolved.stateSource, "hook")
    XCTAssertEqual(resolved.inspection.state, .working)
    XCTAssertEqual(resolved.inspection.conversationId, "conv-real-1")
    XCTAssertNil(resolved.inspection.errorDetail)
  }

  func testResolveOnlineStatePrefersLiveRecordOverAgyFatalError() {
    let now = Date()
    let live = MQLiveRecord(
      memberId: "agy-live",
      paneId: "pty-t241-003",
      tool: "agy",
      detail: "执行中",
      state: .working,
      ts: HaiyinTime.iso(now),
      updatedAtEpoch: now.timeIntervalSince1970
    )

    let resolved = HaiyinCoordinator.resolveOnlineState(
      memberId: "agy-live",
      paneId: "pty-t241-003",
      tool: .agy,
      processStartDate: now.addingTimeInterval(-3),
      hookRecords: [],
      liveRecords: [live],
      agyFatalError: "账号不可用：旧日志"
    )

    XCTAssertEqual(resolved.stateSource, "mq-live")
    XCTAssertEqual(resolved.inspection.state, .working)
    XCTAssertNil(resolved.inspection.errorDetail)
  }

  // MARK: - HookStore.recordStartupError + MQHookBridge

  func testRecordStartupErrorWritesHookSnapshotWithoutFakeConversationIdAndPublishesUrgentMQAlert() throws {
    let hooksDir = tempDir.appendingPathComponent("hooks").path
    let mqDir = tempDir.appendingPathComponent("mq").path
    let store = MQStore(baseDir: mqDir)
    let now = Date()
    let paneId = "pty-t241-repro"
    let fatal = "账号不可用：Your current account is not eligible for Antigravity"

    let record = try XCTUnwrap(HookStore.recordStartupError(
      tool: .agy,
      paneId: paneId,
      cwd: "/tmp/haiyin",
      errorDetail: fatal,
      hooksDir: hooksDir,
      now: now
    ))

    XCTAssertEqual(record.tool, .agy)
    XCTAssertEqual(record.paneId, paneId)
    XCTAssertEqual(record.event, HookStore.startupErrorEvent)
    XCTAssertEqual(record.state, .error)
    XCTAssertEqual(record.errorDetail, fatal)

    // 读取快照并经 resolveOnlineState / inspectionFromHook 验证：状态为 error 且不污染 conversationId
    let loaded = HookStore().loadStates(hooksDir: hooksDir)
    let resolved = HaiyinCoordinator.resolveOnlineState(
      memberId: "t241-repro",
      paneId: paneId,
      tool: .agy,
      processStartDate: now.addingTimeInterval(-2),
      hookRecords: loaded,
      liveRecords: []
    )
    XCTAssertEqual(resolved.stateSource, "hook")
    XCTAssertEqual(resolved.inspection.state, .error)
    XCTAssertEqual(resolved.inspection.errorDetail, fatal)
    XCTAssertNil(resolved.inspection.conversationId, "启动错误占位 sessionId 不得写入真实 conversationId")

    // 经 MQHookBridge 推送高优 state 告警给大脑，且带去重键防重复
    let member = MemberRecord(
      id: "t241-repro",
      name: "t241-repro",
      tool: .agy,
      sessionId: paneId,
      path: "/tmp/haiyin",
      project: "haiyin",
      role: .worker,
      autoNamed: nil
    )
    let first = MQHookBridge.handleIngestedHook(
      record: record,
      previousState: nil,
      store: store,
      members: [member],
      now: now
    )
    let firstEvent = try XCTUnwrap(first.publishedStateEvent)
    XCTAssertEqual(firstEvent.kind, .state)
    XCTAssertEqual(firstEvent.priority, .urgent)
    XCTAssertEqual(firstEvent.from, "t241-repro")
    XCTAssertTrue(firstEvent.to.contains("role:brain"))
    XCTAssertTrue(firstEvent.to.contains("brain:haiyin"))
    XCTAssertTrue(firstEvent.summary.contains(fatal))
    XCTAssertEqual(firstEvent.payload?["state"], "error")
    XCTAssertEqual(firstEvent.payload?["errorDetail"], fatal)
    XCTAssertNotNil(firstEvent.dedupeKey)

    // 同分屏重复触发时按 dedupeKey 幂等去重，不新增第二条 MQ 事件
    let second = MQHookBridge.handleIngestedHook(
      record: record,
      previousState: nil,
      store: store,
      members: [member],
      now: now.addingTimeInterval(1)
    )
    XCTAssertEqual(second.publishedStateEvent?.seq, firstEvent.seq)
  }
}
