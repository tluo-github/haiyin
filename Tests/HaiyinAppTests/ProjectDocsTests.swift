import Foundation
import XCTest
@testable import HaiyinApp

/// T125：项目文档与任务规格扫描、排序及空目录容错测试。
final class ProjectDocsTests: XCTestCase {
  func testScanOrdersProjectDocsAndTaskSpecsAndFiltersHiddenAndDeep() throws {
    let tmp = FileManager.default.temporaryDirectory
      .appendingPathComponent("haiyin-project-docs-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tmp) }

    try createFile(tmp, "README.md")
    try createFile(tmp, "TODO.md")
    try createFile(tmp, "AGENTS.md")
    try createFile(tmp, "zeta.md")
    try createFile(tmp, ".hidden.md")
    try createFile(tmp, "docs/DECISIONS.md")
    try createFile(tmp, "docs/sub/deep.md")
    try createFile(tmp, "docs/tasks/T9.md")
    try createFile(tmp, "docs/tasks/T125.md")
    try createFile(tmp, "docs/tasks/T99.md")
    try createFile(tmp, "docs/tasks/Q3.md")
    try createFile(tmp, "docs/tasks/notes.md")
    try createFile(tmp, "docs/tasks/.hidden-task.md")
    try createFile(tmp, "docs/tasks/ignore.txt")

    let listing = ProjectDocs.scan(repoRoot: tmp.path)
    let relDocs = listing.docs.map { ProjectDocs.relativePath($0, to: tmp.path) }
    let relTasks = listing.taskSpecs.map { ProjectDocs.relativePath($0, to: tmp.path) }

    XCTAssertEqual(relDocs, [
      "README.md",
      "AGENTS.md",
      "TODO.md",
      "docs/DECISIONS.md",
      "zeta.md",
    ])
    XCTAssertFalse(relDocs.contains(".hidden.md"))
    XCTAssertFalse(relDocs.contains("docs/sub/deep.md"))
    XCTAssertTrue(relDocs.allSatisfy { !$0.hasPrefix("docs/tasks/") })

    XCTAssertEqual(relTasks, [
      "docs/tasks/T125.md",
      "docs/tasks/T99.md",
      "docs/tasks/T9.md",
      "docs/tasks/Q3.md",
      "docs/tasks/notes.md",
    ])
  }

  func testTaskSpecOrderNumberThenPrefixThenFallbackName() {
    let names = ["notes.md", "Q3.md", "T3.md", "T9.md", "T125.md", "T99.md", "alpha.md", "Q12.md"]
    let sorted = names.sorted(by: ProjectDocs.taskSpecOrder)
    XCTAssertEqual(sorted, [
      "T125.md",
      "T99.md",
      "Q12.md",
      "T9.md",
      "T3.md",
      "Q3.md",
      "alpha.md",
      "notes.md",
    ])
  }

  func testPinnedOrderIncludesClaudeBetweenAgentsAndTodo() throws {
    let tmp = FileManager.default.temporaryDirectory
      .appendingPathComponent("haiyin-project-docs-claude-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tmp) }

    try createFile(tmp, "TODO.md")
    try createFile(tmp, "CLAUDE.md")
    try createFile(tmp, "AGENTS.md")
    try createFile(tmp, "README.md")

    let listing = ProjectDocs.scan(repoRoot: tmp.path)
    let relDocs = listing.docs.map { ProjectDocs.relativePath($0, to: tmp.path) }
    XCTAssertEqual(relDocs, ["README.md", "AGENTS.md", "CLAUDE.md", "TODO.md"])
  }

  func testScanMissingDirectoryReturnsEmpty() {
    let missing = FileManager.default.temporaryDirectory
      .appendingPathComponent("haiyin-project-docs-missing-\(UUID().uuidString)").path
    let listing = ProjectDocs.scan(repoRoot: missing)
    XCTAssertTrue(listing.docs.isEmpty)
    XCTAssertTrue(listing.taskSpecs.isEmpty)
    XCTAssertTrue(listing.isEmpty)
  }

  private func createFile(_ root: URL, _ relative: String) throws {
    let url = root.appendingPathComponent(relative)
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(),
      withIntermediateDirectories: true
    )
    try Data("# \(relative)\n".utf8).write(to: url)
  }
}
