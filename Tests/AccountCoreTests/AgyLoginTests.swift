import Foundation
import XCTest
@testable import AccountCore

/// T48：agy 1.5.30 新登录（`antigravity-unified`）适配。全部用假凭据和临时目录，不碰真实钥匙串。
final class AgyLoginTests: XCTestCase {
  // MARK: - 假凭据

  private func fakeRaw(refresh: String, expiry: String = "2026-12-13T10:00:00.123456+08:00", wrapUnified: Bool = false) -> String {
    let token: [String: Any] = [
      "access_token": "fake-access",
      "token_type": "Bearer",
      "refresh_token": refresh,
      "expiry": expiry,
      "expires_in": 3599,
    ]
    let root: [String: Any] = wrapUnified
      ? ["unified": ["token": token], "auth_method": "unified_oauth"]
      : ["token": token, "auth_method": "consumer_oauth", "id_token_email": "a@example.com", "writer_id": "w"]
    let json = try! JSONSerialization.data(withJSONObject: root)
    return "go-keyring-base64:" + json.base64EncodedString()
  }

  // MARK: - 条目选择

  func testKindMapsToKeychainAccount() {
    XCTAssertEqual(AgyLoginKind.legacy.keychainAccount, "antigravity")
    XCTAssertEqual(AgyLoginKind.unified.keychainAccount, "antigravity-unified")
    XCTAssertEqual(AgyLoginKind.legacy.other, .unified)
    XCTAssertEqual(AgyLoginKind.unified.other, .legacy)
  }

  func testPickPrefersUnified() {
    let login = AgyKeychain.pick(unifiedRaw: fakeRaw(refresh: "new"), legacyRaw: fakeRaw(refresh: "old"))
    XCTAssertEqual(login?.kind, .unified)
    XCTAssertEqual(login?.token.refreshToken, "new")
  }

  func testPickFallsBackToLegacy() {
    let login = AgyKeychain.pick(unifiedRaw: nil, legacyRaw: fakeRaw(refresh: "old"))
    XCTAssertEqual(login?.kind, .legacy)
    XCTAssertEqual(login?.token.refreshToken, "old")
  }

  func testPickSkipsUnreadableUnified() {
    let login = AgyKeychain.pick(unifiedRaw: "go-keyring-base64:!!!", legacyRaw: fakeRaw(refresh: "old"))
    XCTAssertEqual(login?.kind, .legacy)
  }

  func testPickNothing() {
    XCTAssertNil(AgyKeychain.pick(unifiedRaw: nil, legacyRaw: nil))
    XCTAssertNil(AgyKeychain.pick(unifiedRaw: "", legacyRaw: "{}"))
  }

  // MARK: - 凭据解析

  func testTokenParsesLegacyShape() {
    let token = AgyToken(raw: fakeRaw(refresh: "r1"))
    XCTAssertEqual(token?.refreshToken, "r1")
    XCTAssertNotNil(token?.expiry)
  }

  func testTokenParsesWrappedUnifiedShape() {
    let token = AgyToken(raw: fakeRaw(refresh: "r2", wrapUnified: true))
    XCTAssertEqual(token?.refreshToken, "r2")
    XCTAssertNotNil(token?.expiry)
  }

  func testTokenParsesPlainJSONAndTopLevel() {
    XCTAssertEqual(AgyToken(raw: #"{"token":{"refresh_token":"r3"}}"#)?.refreshToken, "r3")
    XCTAssertEqual(AgyToken(raw: #"{"refresh_token":"r4"}"#)?.refreshToken, "r4")
    XCTAssertNil(AgyToken(raw: #"{"token":{"refresh_token":""}}"#))
  }

  func testFingerprintIgnoresKind() {
    let a = AgyKeychain.pick(unifiedRaw: fakeRaw(refresh: "same", wrapUnified: true), legacyRaw: nil)
    let b = AgyKeychain.pick(unifiedRaw: nil, legacyRaw: fakeRaw(refresh: "same"))
    XCTAssertEqual(a?.token.fingerprint, b?.token.fingerprint)
  }

  // MARK: - 档案兼容

  func testOldProfileWithoutLoginDecodesAsLegacy() throws {
    let json = #"{"profiles":[{"name":"alice","email":"a@example.com","fingerprint":"abc","savedAt":"2026-12-01T00:00:00Z","updatedAt":"2026-12-01T00:00:00Z"}]}"#
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let store = try decoder.decode(AgyProfileStore.self, from: Data(json.utf8))
    XCTAssertNil(store.profiles.first?.login)
    XCTAssertEqual(store.profiles.first?.loginKind, .legacy)
  }

  func testUnifiedProfileRoundTrip() throws {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let store = AgyProfileStore(profiles: [
      AgyProfile(name: "x", email: nil, fingerprint: "f", savedAt: now, updatedAt: now, login: .unified),
    ])
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    let data = try encoder.encode(store)
    XCTAssertTrue(String(decoding: data, as: UTF8.self).contains(#""login":"unified""#))
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    XCTAssertEqual(try decoder.decode(AgyProfileStore.self, from: data).profiles.first?.loginKind, .unified)
  }

  // MARK: - session 标记复制（临时目录）

  private func tempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agy-t48-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
    return dir
  }

  func testMirrorCopiesFileAndReplaces() throws {
    let dir = try tempDir()
    let src = dir.appendingPathComponent("src")
    let dst = dir.appendingPathComponent("sub/dst")
    try Data("A".utf8).write(to: src)
    try AgySessionFlag.mirror(from: src, to: dst)
    XCTAssertEqual(try Data(contentsOf: dst), Data("A".utf8))
    try Data("B".utf8).write(to: src)
    try AgySessionFlag.mirror(from: src, to: dst)
    XCTAssertEqual(try Data(contentsOf: dst), Data("B".utf8))
    let leftovers = try FileManager.default.contentsOfDirectory(atPath: dst.deletingLastPathComponent().path)
    XCTAssertEqual(leftovers, ["dst"])
  }

  func testMirrorCopiesDirectory() throws {
    let dir = try tempDir()
    let src = dir.appendingPathComponent("src")
    try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
    try Data("x".utf8).write(to: src.appendingPathComponent("inner"))
    let dst = dir.appendingPathComponent("dst")
    try AgySessionFlag.mirror(from: src, to: dst)
    XCTAssertEqual(try Data(contentsOf: dst.appendingPathComponent("inner")), Data("x".utf8))
  }

  func testMirrorRemovesDestinationWhenSourceMissing() throws {
    let dir = try tempDir()
    let dst = dir.appendingPathComponent("dst")
    try Data("A".utf8).write(to: dst)
    try AgySessionFlag.mirror(from: dir.appendingPathComponent("missing"), to: dst)
    XCTAssertFalse(AgySessionFlag.exists(dst))
  }

  func testSessionFlagPathStaysInsideSessionsDir() {
    let base = AgyAccounts.sessionsDir.path
    XCTAssertEqual(AgyVault.sessionFlag(for: "alice").deletingLastPathComponent().path, base)
    XCTAssertEqual(AgyVault.sessionFlag(for: "../../evil").deletingLastPathComponent().path, base)
  }

  // MARK: - T90：钥匙串租约（同号不互锁、不同号保护 6 秒）与 session 标记比对

  func testKeychainLeaseFormatAndLegacyParse() {
    let until = Date(timeIntervalSince1970: 1_800_000_123.5)
    let formatted = AgyKeychainLock.formatLease(until: until, owner: "alice")
    let parsed = AgyKeychainLock.parseLease(formatted)
    XCTAssertEqual(parsed.until.timeIntervalSince1970, until.timeIntervalSince1970, accuracy: 0.001)
    XCTAssertEqual(parsed.owner, "alice")

    // 向下兼容老版本只写时间戳的租约文件
    let legacy = AgyKeychainLock.parseLease("1800000123.5\n")
    XCTAssertEqual(legacy.until.timeIntervalSince1970, 1_800_000_123.5, accuracy: 0.001)
    XCTAssertNil(legacy.owner)
  }

  func testKeychainLeaseAllowsSameOwnerAndBlocksDifferentOwner() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let active = AgyKeychainLock.Lease(until: now.addingTimeInterval(AgyKeychainLock.launchLease), owner: "alice")
    XCTAssertEqual(AgyKeychainLock.launchLease, 6)

    // 同号连开无需互相死等
    XCTAssertFalse(AgyKeychainLock.shouldWait(lease: active, forOwner: "alice", now: now))
    // 换号必须等租约到期
    XCTAssertTrue(AgyKeychainLock.shouldWait(lease: active, forOwner: "bob", now: now))
    // 排他操作（如查额度 / add / save，owner == nil）必须等租约到期
    XCTAssertTrue(AgyKeychainLock.shouldWait(lease: active, forOwner: nil, now: now))
    // 过期后全部放行
    XCTAssertFalse(AgyKeychainLock.shouldWait(lease: active, forOwner: "bob", now: now.addingTimeInterval(6.1)))
  }

  func testSessionFlagContentsEqual() throws {
    let dir = try tempDir()
    let a = dir.appendingPathComponent("a")
    let b = dir.appendingPathComponent("b")
    let c = dir.appendingPathComponent("c")
    try Data("same".utf8).write(to: a)
    try Data("same".utf8).write(to: b)
    try Data("diff".utf8).write(to: c)
    XCTAssertTrue(AgySessionFlag.contentsEqual(a, b))
    XCTAssertFalse(AgySessionFlag.contentsEqual(a, c))
    XCTAssertFalse(AgySessionFlag.contentsEqual(a, dir.appendingPathComponent("missing")))
  }
}
