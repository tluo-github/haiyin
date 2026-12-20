import Foundation
import XCTest
@testable import AccountCore

/// T160：主账号「退出登录」只清登录凭据。全部用临时目录与假钥匙串服务名，绝不碰站长真实账号。
final class LogoutMainTests: XCTestCase {
  private var dir: URL!
  private var service: String!

  override func setUpWithError() throws {
    dir = FileManager.default.temporaryDirectory.appendingPathComponent("T160-logout-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    service = "haiyin.test.T160.\(UUID().uuidString)"
  }

  override func tearDownWithError() throws {
    AccountKeychain.delete(service: service, account: nil)
    try? FileManager.default.removeItem(at: dir)
  }

  private func write(_ text: String, _ name: String, in folder: URL? = nil) throws -> URL {
    let url = (folder ?? dir).appendingPathComponent(name)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url)
    return url
  }

  private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

  func testCodexClearsOnlyAuthAndKeychain() throws {
    let home = dir.appendingPathComponent("codex-home")
    let auth = try write(#"{"OPENAI_API_KEY":"sk-fake"}"#, "auth.json", in: home)
    let config = try write("model = \"gpt\"\n", "config.toml", in: home)
    let session = try write("{}\n", "sessions/2026/12/20/rollout.jsonl", in: home)
    let account = CodexAccounts.keychainAccount(codexHome: home)
    try AccountKeychain.write(service: service, account: account, value: "fake-token")
    XCTAssertEqual(AccountKeychain.read(service: service, account: account), "fake-token")

    CodexAccounts.clearCredentials(codexHome: home, keychainService: service)

    XCTAssertFalse(exists(auth))
    XCTAssertNil(AccountKeychain.read(service: service, account: account))
    XCTAssertTrue(exists(config), "配置不动")
    XCTAssertTrue(exists(session), "会话记录不动")
    // 再跑一次也不报错（已退出时幂等）
    CodexAccounts.clearCredentials(codexHome: home, keychainService: service)
  }

  func testClaudeClearsCredentialsAndOAuthAccountOnly() throws {
    let home = dir.appendingPathComponent("claude-home")
    let cred = try write(#"{"claudeAiOauth":{"accessToken":"fake"}}"#, ".credentials.json", in: home)
    let settings = try write(#"{"model":"opus"}"#, "settings.json", in: home)
    let project = try write("{}\n", "projects/demo/session.jsonl", in: home)
    let configFile = try write(
      #"{"numStartups":3,"oauthAccount":{"emailAddress":"a@example.com"},"projects":{"/x":{"hasTrustDialogAccepted":true}}}"#,
      ".claude.json"
    )
    try AccountKeychain.write(service: service, account: "tester", value: "fake-token")

    try ClaudeAccounts.clearCredentials(home: home, configFile: configFile, keychainService: service)

    XCTAssertFalse(exists(cred))
    XCTAssertNil(AccountKeychain.read(service: service, account: nil))
    XCTAssertTrue(exists(settings), "设置不动")
    XCTAssertTrue(exists(project), "会话记录不动")
    let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: configFile)) as? [String: Any])
    XCTAssertNil(root["oauthAccount"])
    XCTAssertEqual(root["numStartups"] as? Int, 3)
    XCTAssertNotNil((root["projects"] as? [String: Any])?["/x"], "其余字段原样保留")
  }

  func testClaudeLeavesConfigUntouchedWhenAlreadyLoggedOut() throws {
    let home = dir.appendingPathComponent("claude-home")
    let original = #"{"numStartups":3}"#
    let configFile = try write(original, ".claude.json")
    try ClaudeAccounts.clearCredentials(home: home, configFile: configFile, keychainService: service)
    XCTAssertEqual(try String(contentsOf: configFile, encoding: .utf8), original)
  }

  func testRemoveAccountFromUsageCacheKeepsOthers() throws {
    let root = dir.appendingPathComponent("accounts")
    setenv("HAIYIN_ACCOUNTS_HOME", root.path, 1)
    defer { unsetenv("HAIYIN_ACCOUNTS_HOME") }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let report = ToolUsageReport(accounts: [
      AccountUsage(profile: "default", email: "main@example.com"),
      AccountUsage(profile: "work", email: "work@example.com"),
    ])
    try AccountUsageCache.save(report, tool: .codex)

    AccountUsageCache.removeAccount("default", tool: .codex)

    XCTAssertEqual(AccountUsageCache.load(.codex)?.accounts.map(\.profile), ["work"])
  }
}
