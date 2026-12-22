import AccountCore
import CFNetwork
import XCTest
@testable import HaiyinApp

final class AppUpdaterTests: XCTestCase {
  // MARK: - 语义版本比较

  func testCompareVersionsOrdering() {
    XCTAssertEqual(AppUpdater.compareVersions("1.3.0", "1.3.1"), .orderedAscending)
    XCTAssertEqual(AppUpdater.compareVersions("1.3.1", "1.10.0"), .orderedAscending)
    XCTAssertEqual(AppUpdater.compareVersions("1.3.0", "1.10.0"), .orderedAscending)
    XCTAssertEqual(AppUpdater.compareVersions("1.10.0", "1.3.1"), .orderedDescending)
    XCTAssertEqual(AppUpdater.compareVersions("2.0.0", "1.99.99"), .orderedDescending)
  }

  func testCompareVersionsPrefixAndShorthand() {
    XCTAssertEqual(AppUpdater.compareVersions("v1.3.1", "1.3.1"), .orderedSame)
    XCTAssertEqual(AppUpdater.compareVersions("V1.3.1", "v1.3.1"), .orderedSame)
    XCTAssertEqual(AppUpdater.compareVersions("1.3", "1.3.0"), .orderedSame)
    XCTAssertEqual(AppUpdater.compareVersions(" v1.3.0 ", "1.3.0"), .orderedSame)
    XCTAssertEqual(AppUpdater.compareVersions("1.3.1-beta.1", "1.3.1"), .orderedAscending)
    XCTAssertEqual(AppUpdater.compareVersions("1.3.1-beta.1", "1.3.1-beta.2"), .orderedAscending)
  }

  // MARK: - 按芯片挑选附件

  func testPickAssetByArchitecture() {
    let armURL = URL(string: "https://github.com/tluo-github/haiyin/releases/download/v1.3.1/Haiyin-1.3.1-arm64.dmg")!
    let x86URL = URL(string: "https://github.com/tluo-github/haiyin/releases/download/v1.3.1/Haiyin-1.3.1-x86_64.dmg")!
    let sumURL = URL(string: "https://github.com/tluo-github/haiyin/releases/download/v1.3.1/SHA256SUMS.txt")!

    let assets: [AppUpdater.ReleaseAsset] = [
      .init(name: "SHA256SUMS.txt", browserDownloadURL: sumURL),
      .init(name: "Haiyin-1.3.1-arm64.dmg", browserDownloadURL: armURL),
      .init(name: "Haiyin-1.3.1-x86_64.dmg", browserDownloadURL: x86URL),
    ]

    XCTAssertEqual(AppUpdater.pickAsset(assets: assets, arch: "arm64")?.name, "Haiyin-1.3.1-arm64.dmg")
    XCTAssertEqual(AppUpdater.pickAsset(assets: assets, arch: "x86_64")?.name, "Haiyin-1.3.1-x86_64.dmg")
    XCTAssertEqual(AppUpdater.pickAsset(assets: assets, arch: "aarch64")?.name, "Haiyin-1.3.1-arm64.dmg")
    XCTAssertNil(AppUpdater.pickAsset(assets: assets, arch: "riscv64"))
    XCTAssertEqual(AppUpdater.pickChecksumAsset(assets: assets)?.name, "SHA256SUMS.txt")
  }

  // MARK: - SHA256SUMS.txt 解析

  func testParseSHA256SumsBothFormats() {
    let armHash = String(repeating: "a", count: 64)
    let x86HashUpper = String(repeating: "B", count: 64)
    let content = """
    # 注释行
    \(armHash)  Haiyin-1.3.1-arm64.dmg
    \(x86HashUpper) *Haiyin-1.3.1-x86_64.dmg
    \(armHash)  ./Haiyin-1.3.1-extra.dmg
    not-a-valid-hash  ignored.dmg

    """

    let parsed = AppUpdater.parseSHA256Sums(content)
    XCTAssertEqual(parsed.count, 3)
    XCTAssertEqual(parsed["Haiyin-1.3.1-arm64.dmg"], armHash)
    XCTAssertEqual(parsed["Haiyin-1.3.1-x86_64.dmg"], x86HashUpper.lowercased())
    XCTAssertEqual(parsed["Haiyin-1.3.1-extra.dmg"], armHash)
    XCTAssertNil(parsed["ignored.dmg"])
  }

  // MARK: - 辅助纯函数校验

  func testAllowedGitHubURLsOnly() {
    XCTAssertTrue(AppUpdater.isAllowedURL(URL(string: "https://api.github.com/repos/tluo-github/haiyin/releases/latest")!))
    XCTAssertTrue(AppUpdater.isAllowedURL(URL(string: "https://github.com/tluo-github/haiyin/releases/download/v1.3.1/Haiyin-1.3.1-arm64.dmg")!))
    XCTAssertTrue(AppUpdater.isAllowedURL(URL(string: "https://objects.githubusercontent.com/github-production-release-asset-123")!))
    XCTAssertTrue(AppUpdater.isAllowedURL(URL(string: "https://release-assets.githubusercontent.com/github-production-release-asset-123")!))

    XCTAssertFalse(AppUpdater.isAllowedURL(URL(string: "http://api.github.com/repos/tluo-github/haiyin/releases/latest")!))
    XCTAssertFalse(AppUpdater.isAllowedURL(URL(string: "https://evil.example.com/Haiyin.dmg")!))
    XCTAssertFalse(AppUpdater.isAllowedURL(URL(string: "https://github.com.evil.com/Haiyin.dmg")!))
  }

  func testParseTeamIdentifierFromCodesignOutput() {
    let sample = """
    Executable=/Applications/海印.app/Contents/MacOS/HaiyinApp
    Identifier=local.luotao.haiyin
    TeamIdentifier=MZ9KV92QM2
    Sealed Resources version=2 rules=13 files=6
    """
    XCTAssertEqual(AppUpdater.parseTeamIdentifier(from: sample), AppUpdater.expectedTeamID)
    XCTAssertNil(AppUpdater.parseTeamIdentifier(from: "TeamIdentifier=not set\n"))
  }

  func testTruncatedReleaseBody() {
    let longText = String(repeating: "更", count: 850)
    let truncated = AppUpdater.truncatedReleaseBody(longText, maxLength: 800)
    XCTAssertEqual(truncated.count, 801)
    XCTAssertTrue(truncated.hasSuffix("…"))
    XCTAssertEqual(AppUpdater.truncatedReleaseBody("   "), "本次发布未提供更新说明。")
  }

  func testSHA256HexOfFile() throws {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("haiyin-sha-\(UUID().uuidString).bin")
    defer { try? FileManager.default.removeItem(at: tmp) }
    try Data("haiyin".utf8).write(to: tmp)
    let hash = try AppUpdater.sha256Hex(ofFileAt: tmp)
    // printf 'haiyin' | shasum -a 256
    XCTAssertEqual(hash, "2bf48aa2b85c993e2b36f7b370c6a604865fa60c9f30468eb154009d851e03c9")
  }

  // MARK: - 网页跳转解析与固定命名构造

  func testParseTagFromReleaseURL() {
    XCTAssertEqual(
      AppUpdater.parseTagFromReleaseURL(URL(string: "https://github.com/tluo-github/haiyin/releases/tag/v1.4.0")!),
      "1.4.0"
    )
    XCTAssertEqual(
      AppUpdater.parseTagFromReleaseURL(URL(string: "https://github.com/tluo-github/haiyin/releases/tag/1.4.0")!),
      "1.4.0"
    )
    XCTAssertEqual(
      AppUpdater.parseTagFromReleaseURL(URL(string: "https://github.com/tluo-github/haiyin/releases/tag/V1.4.0/")!),
      "1.4.0"
    )
    XCTAssertEqual(
      AppUpdater.parseTagFromReleaseURL(URL(string: "https://github.com/tluo-github/haiyin/releases/tag/v1.4.0-beta.1")!),
      "1.4.0-beta.1"
    )

    XCTAssertNil(AppUpdater.parseTagFromReleaseURL(URL(string: "https://github.com/tluo-github/haiyin/releases/latest")!))
    XCTAssertNil(AppUpdater.parseTagFromReleaseURL(URL(string: "https://github.com/tluo-github/haiyin/releases")!))
    XCTAssertNil(AppUpdater.parseTagFromReleaseURL(URL(string: "https://github.com/tluo-github/haiyin/releases/tag/")!))
    XCTAssertNil(AppUpdater.parseTagFromReleaseURL(URL(string: "https://github.com/tluo-github/haiyin/releases/tag/v")!))
    XCTAssertNil(AppUpdater.parseTagFromReleaseURL(URL(string: "https://github.com/tluo-github/haiyin/releases/tag/v1.4.0/extra")!))
    XCTAssertNil(AppUpdater.parseTagFromReleaseURL(URL(string: "https://github.com/tluo-github/haiyin")!))
  }

  func testMakeReleaseInfoByArchitecture() {
    let armInfo = AppUpdater.makeReleaseInfo(version: "1.4.0", arch: "arm64")
    XCTAssertEqual(armInfo.tagName, "v1.4.0")
    XCTAssertEqual(armInfo.htmlURL?.absoluteString, "https://github.com/tluo-github/haiyin/releases/tag/v1.4.0")
    XCTAssertNil(armInfo.body)
    let armDmg = AppUpdater.pickAsset(assets: armInfo.assets, arch: "arm64")
    XCTAssertEqual(armDmg?.name, "Haiyin-1.4.0-arm64.dmg")
    XCTAssertEqual(
      armDmg?.browserDownloadURL.absoluteString,
      "https://github.com/tluo-github/haiyin/releases/download/v1.4.0/Haiyin-1.4.0-arm64.dmg"
    )
    let armSums = AppUpdater.pickChecksumAsset(assets: armInfo.assets)
    XCTAssertEqual(armSums?.name, "SHA256SUMS.txt")
    XCTAssertEqual(
      armSums?.browserDownloadURL.absoluteString,
      "https://github.com/tluo-github/haiyin/releases/download/v1.4.0/SHA256SUMS.txt"
    )

    let x86Info = AppUpdater.makeReleaseInfo(version: "v1.4.0", arch: "x86_64")
    XCTAssertEqual(x86Info.tagName, "v1.4.0")
    let x86Dmg = AppUpdater.pickAsset(assets: x86Info.assets, arch: "x86_64")
    XCTAssertEqual(x86Dmg?.name, "Haiyin-1.4.0-x86_64.dmg")
    XCTAssertEqual(
      x86Dmg?.browserDownloadURL.absoluteString,
      "https://github.com/tluo-github/haiyin/releases/download/v1.4.0/Haiyin-1.4.0-x86_64.dmg"
    )
    let x86Sums = AppUpdater.pickChecksumAsset(assets: x86Info.assets)
    XCTAssertEqual(
      x86Sums?.browserDownloadURL.absoluteString,
      "https://github.com/tluo-github/haiyin/releases/download/v1.4.0/SHA256SUMS.txt"
    )
  }

  func testAssetNotFoundErrorDescription() {
    let err = AppUpdater.UpdateError.assetNotFound(
      fileName: "Haiyin-1.4.0-arm64.dmg",
      proxyNote: "代理设置：未配置（使用系统网络设置）"
    )
    XCTAssertTrue(err.localizedDescription.contains("找不到 Haiyin-1.4.0-arm64.dmg，Release 附件命名可能不对"))
  }

  // MARK: - 代理字符串到 connectionProxyDictionary 映射

  func testProxyConfigurationMapping() {
    // HTTP 代理（如站长本机 http://127.0.0.1:7890）
    let httpCfg = AppUpdater.sessionConfiguration(proxy: "http://127.0.0.1:7890")
    let httpDict = httpCfg.connectionProxyDictionary
    XCTAssertNotNil(httpDict)
    XCTAssertEqual(httpDict?[kCFNetworkProxiesHTTPEnable as String] as? Int, 1)
    XCTAssertEqual(httpDict?[kCFNetworkProxiesHTTPProxy as String] as? String, "127.0.0.1")
    XCTAssertEqual(httpDict?[kCFNetworkProxiesHTTPPort as String] as? Int, 7890)
    XCTAssertEqual(httpDict?[kCFNetworkProxiesHTTPSEnable as String] as? Int, 1)
    XCTAssertEqual(httpDict?[kCFNetworkProxiesHTTPSProxy as String] as? String, "127.0.0.1")
    XCTAssertEqual(httpDict?[kCFNetworkProxiesHTTPSPort as String] as? Int, 7890)
    XCTAssertNil(httpDict?[kCFNetworkProxiesSOCKSEnable as String])

    // SOCKS5 代理（缺省端口 1080 与自定义端口）
    let socksCfg = AppUpdater.sessionConfiguration(proxy: "socks5://127.0.0.1:10808")
    let socksDict = socksCfg.connectionProxyDictionary
    XCTAssertNotNil(socksDict)
    XCTAssertEqual(socksDict?[kCFNetworkProxiesSOCKSEnable as String] as? Int, 1)
    XCTAssertEqual(socksDict?[kCFNetworkProxiesSOCKSProxy as String] as? String, "127.0.0.1")
    XCTAssertEqual(socksDict?[kCFNetworkProxiesSOCKSPort as String] as? Int, 10808)
    XCTAssertNil(socksDict?[kCFNetworkProxiesHTTPEnable as String])

    let socksDefaultPort = AccountUsage.configuration(proxy: "socks5://127.0.0.1").connectionProxyDictionary
    XCTAssertEqual(socksDefaultPort?[kCFNetworkProxiesSOCKSPort as String] as? Int, 1080)

    // 空字符串代理：走系统网络设置（connectionProxyDictionary 为 nil）
    let emptyCfg = AppUpdater.sessionConfiguration(proxy: "")
    XCTAssertNil(emptyCfg.connectionProxyDictionary)
    let whitespaceCfg = AppUpdater.sessionConfiguration(proxy: "   ")
    XCTAssertNil(whitespaceCfg.connectionProxyDictionary)
  }
}
