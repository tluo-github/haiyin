import Foundation
import XCTest
@testable import HaiyinCore

/// Codex rollout 第一行 `session_meta` 解析测试（供 `TokenStats` 历史统计过滤审核员子会话）
final class CodexRolloutTests: XCTestCase {

  private var tempDir: URL!

  private let mainId = "01a26ec4-e6ce-7931-a3ba-d6cc94ce185c"
  private let guardId = "01a26ec4-e728-7b62-9b5e-de23ac24e0f1"
  private let cwd = "/tmp/T53-demo"

  override func setUpWithError() throws {
    tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("CodexRolloutTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws {
    if let tempDir {
      try? FileManager.default.removeItem(at: tempDir)
    }
  }

  private var mainMeta: String {
    #"{"timestamp":"2026-12-13T09:38:47.668Z","type":"session_meta","payload":{"session_id":"\#(mainId)","id":"\#(mainId)","cwd":"\#(cwd)","originator":"codex-tui","source":"cli","thread_source":"user"}}"#
  }

  private var guardianMeta: String {
    #"{"timestamp":"2026-12-13T09:38:47.731Z","type":"session_meta","payload":{"session_id":"\#(mainId)","id":"\#(guardId)","parent_thread_id":"\#(mainId)","cwd":"\#(cwd)","originator":"codex-tui","source":{"subagent":{"other":"guardian"}},"thread_source":"guardian_review"}}"#
  }

  func testMainSessionFirstLine() throws {
    let m = try XCTUnwrap(CodexRollout.parseMeta(firstLine: mainMeta))
    XCTAssertFalse(m.isSubagent)
    XCTAssertEqual(m.id, mainId)
    XCTAssertEqual(m.mainId, mainId)
    XCTAssertEqual(m.cwd, cwd)
  }

  func testGuardianSubagentFirstLine() throws {
    let m = try XCTUnwrap(CodexRollout.parseMeta(firstLine: guardianMeta))
    XCTAssertTrue(m.isSubagent)
    XCTAssertEqual(m.id, guardId)
    XCTAssertEqual(m.mainId, mainId)
  }

  func testEachSubagentMarkerAloneCounts() throws {
    let onlyParent = #"{"type":"session_meta","payload":{"id":"a","parent_thread_id":"p","cwd":"/x"}}"#
    let onlySource = #"{"type":"session_meta","payload":{"id":"a","source":{"subagent":{"other":"guardian"}},"cwd":"/x"}}"#
    let onlyThreadSource = #"{"type":"session_meta","payload":{"id":"a","thread_source":"guardian_review","cwd":"/x"}}"#
    for line in [onlyParent, onlySource, onlyThreadSource] {
      XCTAssertEqual(CodexRollout.parseMeta(firstLine: line)?.isSubagent, true, line)
    }
    XCTAssertEqual(CodexRollout.parseMeta(firstLine: onlyParent)?.mainId, "p")
  }

  func testOldCodexWithoutFieldsIsMain() throws {
    let old = #"{"timestamp":"2026-12-11T10:27:02.000Z","type":"session_meta","payload":{"id":"codex-old","cwd":"/tmp/demo","originator":"codex_cli_rs"}}"#
    let m = try XCTUnwrap(CodexRollout.parseMeta(firstLine: old))
    XCTAssertFalse(m.isSubagent)
    XCTAssertEqual(m.id, "codex-old")
    XCTAssertEqual(m.mainId, "codex-old")
  }

  func testIncompleteFirstLineIsNotCached() throws {
    XCTAssertNil(CodexRollout.parseMeta(firstLine: #"{"type":"session_meta","payload":{"id":"#))
    let path = tempDir.appendingPathComponent("rollout-half.jsonl").path
    try #"{"type":"session_meta","payload":{"id":"#.write(toFile: path, atomically: true, encoding: .utf8)
    XCTAssertNil(CodexRollout.meta(of: path))
    try (mainMeta + "\n").write(toFile: path, atomically: true, encoding: .utf8)
    XCTAssertEqual(CodexRollout.meta(of: path)?.id, mainId)
    XCTAssertFalse(CodexRollout.isSubagent(path))
  }
}
