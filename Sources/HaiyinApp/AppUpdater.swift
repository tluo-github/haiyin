// AppUpdater.swift
// 注意：本文件是海印中唯一允许联网的模块。
// 仅在用户手动点击「检查更新」时触发，绝不在启动时或后台自动联网；
// 所有网络请求及重定向仅允许访问 GitHub（api.github.com / github.com / objects.githubusercontent.com / release-assets.githubusercontent.com）。
// 代理只读 AccountConfig.effectiveProxy()，不碰钥匙串、不改账号配置；代理连不上时自动不走代理重试一次。

import AccountCore
import AppKit
import CryptoKit
import Foundation
import Observation

/// 海印手动更新器：检查 GitHub Releases → 按芯片下载 dmg 与 SHA256SUMS.txt → 四重校验 → 独立脚本替换并重启。
@MainActor
@Observable
final class AppUpdater {
  static let shared = AppUpdater()

  // MARK: - 常量

  /// 发行签名证书（Developer ID Application: Tao Luo）的团队 ID（来自 security find-identity -v -p codesigning）
  nonisolated static let expectedTeamID = "MZ9KV92QM2"

  /// GitHub Releases latest 接口（仅用于尝试获取更新说明，失败或限流不影响检查更新）
  nonisolated static let latestReleaseURL = URL(
    string: "https://api.github.com/repos/tluo-github/haiyin/releases/latest"
  )!

  /// GitHub Releases latest 网页地址（默认查版本入口，通过 302 跳转解析版本号，不受 API 限流影响）
  nonisolated static let latestReleasePageURL = URL(
    string: "https://github.com/tluo-github/haiyin/releases/latest"
  )!

  /// GitHub Releases 根地址（用于拼接固定命名的附件与发布页 URL）
  nonisolated static let releasesBaseURL = URL(
    string: "https://github.com/tluo-github/haiyin/releases"
  )!

  /// 仅允许访问的 GitHub 主机白名单（含附件下载重定向域名）
  nonisolated static let allowedHosts: Set<String> = [
    "api.github.com",
    "github.com",
    "objects.githubusercontent.com",
    "release-assets.githubusercontent.com",
  ]

  /// 目标安装路径
  nonisolated static let targetAppPath = "/Applications/海印.app"

  /// 检查接口超时（秒）
  nonisolated static let checkTimeoutSeconds: TimeInterval = 20

  // MARK: - 数据模型

  struct ReleaseAsset: Decodable, Equatable, Sendable {
    let name: String
    let browserDownloadURL: URL
    let size: Int64?

    enum CodingKeys: String, CodingKey {
      case name
      case browserDownloadURL = "browser_download_url"
      case size
    }

    init(name: String, browserDownloadURL: URL, size: Int64? = nil) {
      self.name = name
      self.browserDownloadURL = browserDownloadURL
      self.size = size
    }
  }

  struct ReleaseInfo: Decodable, Equatable, Sendable {
    let tagName: String
    let name: String?
    let body: String?
    let htmlURL: URL?
    let assets: [ReleaseAsset]

    enum CodingKeys: String, CodingKey {
      case tagName = "tag_name"
      case name
      case body
      case htmlURL = "html_url"
      case assets
    }

    init(
      tagName: String,
      name: String? = nil,
      body: String? = nil,
      htmlURL: URL? = nil,
      assets: [ReleaseAsset] = []
    ) {
      self.tagName = tagName
      self.name = name
      self.body = body
      self.htmlURL = htmlURL
      self.assets = assets
    }
  }

  enum Phase: Equatable {
    case idle
    case checking
    case downloading(progress: Double?)
    case verifying(step: String)
    case preparingRestart
    case upToDate(version: String)
    case failed(message: String)
  }

  enum UpdateError: LocalizedError, Equatable {
    case disallowedHost(String)
    case timedOut(proxyNote: String)
    case networkUnavailable(detail: String, proxyNote: String)
    case rateLimited(retryMinutes: Int?, proxyNote: String)
    case releaseNotFound(proxyNote: String)
    case assetNotFound(fileName: String, proxyNote: String)
    case httpStatus(code: Int, proxyNote: String)
    case invalidResponse
    case missingAssetForArch(String)
    case missingChecksumFile
    case missingChecksumEntry(String)
    case sha256Mismatch(expected: String, actual: String)
    case mountFailed(String)
    case appNotFoundInDMG
    case codesignVerifyFailed(String)
    case teamIDMismatch(expected: String, actual: String?)
    case notarizationFailed(String)
    case copyFailed(String)
    case applicationsNotWritable
    case scriptLaunchFailed(String)

    var errorDescription: String? {
      switch self {
      case .disallowedHost(let host):
        return "已拦截非 GitHub 域名请求：\(host)"
      case .timedOut(let proxyNote):
        return "连接 GitHub 超时（20 秒），请稍后再试。\n\(proxyNote)"
      case .networkUnavailable(let detail, let proxyNote):
        let base = detail.isEmpty ? "无法连接网络，请检查网络连接或代理设置。" : "无法连接网络：\(detail)"
        return "\(base)\n\(proxyNote)"
      case .rateLimited(let minutes, let proxyNote):
        let base: String
        if let minutes, minutes > 0 {
          base = "GitHub 接口触发限流，请约 \(minutes) 分钟后再试。"
        } else {
          base = "GitHub 接口触发限流，请稍后再试。"
        }
        return "\(base)\n\(proxyNote)"
      case .releaseNotFound(let proxyNote):
        return "GitHub 仓库中暂未找到已发布的版本。\n\(proxyNote)"
      case .assetNotFound(let fileName, let proxyNote):
        return "找不到 \(fileName)，Release 附件命名可能不对。\n\(proxyNote)"
      case .httpStatus(let code, let proxyNote):
        return "GitHub 返回异常状态（HTTP \(code)）。\n\(proxyNote)"
      case .invalidResponse:
        return "无法解析 GitHub 返回的版本信息。"
      case .missingAssetForArch(let arch):
        return "本次发布中未找到适用于 \(arch) 芯片的 dmg 安装包。"
      case .missingChecksumFile:
        return "本次发布缺少 SHA256SUMS.txt 校验文件，已中止更新。"
      case .missingChecksumEntry(let name):
        return "SHA256SUMS.txt 中缺少 \(name) 的校验值，已中止更新。"
      case .sha256Mismatch:
        return "安装包 SHA-256 校验未通过，文件可能损坏或被篡改，已中止更新。"
      case .mountFailed(let detail):
        return "挂载 dmg 安装包失败：\(detail)"
      case .appNotFoundInDMG:
        return "dmg 安装包中未找到「海印.app」，已中止更新。"
      case .codesignVerifyFailed(let detail):
        return "应用代码签名校验未通过：\(detail)"
      case .teamIDMismatch(let expected, let actual):
        return "签名团队 ID 不匹配（期望 \(expected)，实际 \(actual ?? "无")），已中止更新。"
      case .notarizationFailed(let detail):
        return "应用未通过 Apple 公证检查：\(detail)"
      case .copyFailed(let detail):
        return "复制新版本到临时目录失败：\(detail)"
      case .applicationsNotWritable:
        return "当前账号无权写入 /Applications 目录，请手动安装。"
      case .scriptLaunchFailed(let detail):
        return "启动更新替换脚本失败：\(detail)"
      }
    }
  }

  // MARK: - 可观察状态

  private(set) var phase: Phase = .idle

  var isBusy: Bool {
    switch phase {
    case .checking, .downloading, .verifying, .preparingRestart:
      return true
    case .idle, .upToDate, .failed:
      return false
    }
  }

  var statusText: String? {
    switch phase {
    case .idle:
      return nil
    case .checking:
      return "正在检查更新…"
    case .downloading(let progress):
      if let progress {
        let pct = max(0, min(100, Int((progress * 100).rounded())))
        return "正在下载 \(pct)%"
      }
      return "正在下载安装包…"
    case .verifying(let step):
      return step
    case .preparingRestart:
      return "正在准备替换并重启…"
    case .upToDate(let version):
      return "已是最新版 \(version)"
    case .failed(let message):
      return message
    }
  }

  private init() {}

  // MARK: - 公开流程

  /// 手动检查更新（由关于页按钮或 App 菜单触发）
  func check() async {
    guard !isBusy else {
      AboutPanel.show()
      return
    }
    phase = .checking

    do {
      let latest = try await fetchLatestVersionFromPage()
      let current = currentAppVersion()
      let cmp = Self.compareVersions(current, latest)

      switch cmp {
      case .orderedSame, .orderedDescending:
        phase = .upToDate(version: current)
        presentUpToDateAlert(currentVersion: current, latestTag: "v\(latest)")
      case .orderedAscending:
        let body = await fetchReleaseBodyFromAPI(expectedVersion: latest)
        let release = Self.makeReleaseInfo(
          version: latest,
          arch: Self.currentArchitecture(),
          body: body
        )
        phase = .idle
        let shouldInstall = presentUpdateAvailableAlert(
          currentVersion: current,
          latestVersion: latest,
          body: release.body,
          releaseURL: release.htmlURL
        )
        if shouldInstall {
          AboutPanel.show()
          await downloadAndInstall(release: release)
        }
      }
    } catch {
      let message = (error as? UpdateError)?.localizedDescription ?? error.localizedDescription
      phase = .failed(message: message)
      presentErrorAlert(title: "检查更新失败", message: message)
    }
  }

  /// 下载安装包、校验 SHA-256 / 签名 / 团队 ID / 公证，全部通过后由独立脚本替换并重启
  func downloadAndInstall(release: ReleaseInfo) async {
    guard !isBusy else { return }

    let arch = Self.currentArchitecture()
    guard let dmgAsset = Self.pickAsset(assets: release.assets, arch: arch) else {
      let err = UpdateError.missingAssetForArch(arch)
      failAndAlert(title: "无法下载更新", error: err)
      return
    }
    guard let checksumAsset = Self.pickChecksumAsset(assets: release.assets) else {
      let err = UpdateError.missingChecksumFile
      failAndAlert(title: "无法校验更新", error: err)
      return
    }

    guard FileManager.default.isWritableFile(atPath: "/Applications") else {
      failAndAlert(title: "无法安装更新", error: UpdateError.applicationsNotWritable)
      return
    }

    let workDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("haiyin-update-\(UUID().uuidString)", isDirectory: true)
    var keepWorkDirForScript = false
    defer {
      if !keepWorkDirForScript {
        try? FileManager.default.removeItem(at: workDir)
      }
    }

    do {
      try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)

      // 1. 先下载并解析 SHA256SUMS.txt，确保对应 dmg 的期望校验值存在
      phase = .downloading(progress: nil)
      let checksumData = try await fetchData(
        from: checksumAsset.browserDownloadURL,
        timeout: Self.checkTimeoutSeconds,
        notFoundFileName: checksumAsset.name
      )
      guard let checksumText = String(data: checksumData, encoding: .utf8) else {
        throw UpdateError.invalidResponse
      }
      let sums = Self.parseSHA256Sums(checksumText)
      guard let expectedHash = sums[dmgAsset.name] else {
        throw UpdateError.missingChecksumEntry(dmgAsset.name)
      }

      // 2. 下载对应芯片的 dmg，实时汇报下载进度
      let dmgURL = workDir.appendingPathComponent(dmgAsset.name)
      phase = .downloading(progress: 0)
      try await downloadFile(from: dmgAsset.browserDownloadURL, fileName: dmgAsset.name, to: dmgURL) { [weak self] written, total in
        Task { @MainActor [weak self] in
          guard let self else { return }
          if total > 0 {
            self.phase = .downloading(progress: Double(written) / Double(total))
          } else {
            self.phase = .downloading(progress: nil)
          }
        }
      }

      // 3. 校验 SHA-256（CryptoKit）
      phase = .verifying(step: "正在校验文件完整性…")
      let actualHash = try await Task.detached(priority: .userInitiated) {
        try Self.sha256Hex(ofFileAt: dmgURL)
      }.value
      guard actualHash == expectedHash else {
        throw UpdateError.sha256Mismatch(expected: expectedHash, actual: actualHash)
      }

      // 4. 挂载 dmg → 校验签名 / 团队 ID / 公证 → ditto 拷到临时目录 → 卸载 dmg
      let mountDir = workDir.appendingPathComponent("mount", isDirectory: true)
      let stagedDir = workDir.appendingPathComponent("staged", isDirectory: true)
      let stagedApp = stagedDir.appendingPathComponent("海印.app", isDirectory: true)
      try FileManager.default.createDirectory(at: mountDir, withIntermediateDirectories: true)
      try FileManager.default.createDirectory(at: stagedDir, withIntermediateDirectories: true)

      phase = .verifying(step: "正在挂载安装包…")
      try await Self.verifyAndStageFromDMG(
        dmgURL: dmgURL,
        mountDir: mountDir,
        stagedAppURL: stagedApp,
        onStep: { [weak self] step in
          Task { @MainActor [weak self] in
            self?.phase = .verifying(step: step)
          }
        }
      )

      // 5. 启动与当前进程脱钩的替换脚本，随后退出自身
      phase = .preparingRestart
      try Self.launchReplaceScript(stagedAppURL: stagedApp, workDir: workDir)
      keepWorkDirForScript = true
      NSApp.terminate(nil)
    } catch {
      let message = (error as? UpdateError)?.localizedDescription ?? error.localizedDescription
      phase = .failed(message: message)
      presentErrorAlert(title: "更新失败", message: message)
    }
  }

  // MARK: - 纯函数（可单测）

  /// 当前本机芯片架构（`arm64` 或 `x86_64`）
  nonisolated static func currentArchitecture() -> String {
    #if arch(arm64)
      return "arm64"
    #elseif arch(x86_64)
      return "x86_64"
    #else
      var info = utsname()
      uname(&info)
      let machine = withUnsafePointer(to: &info.machine) {
        $0.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) }
      }
      return machine
    #endif
  }

  /// 校验 URL 是否符合「仅 HTTPS 且仅 GitHub 白名单主机」红线
  nonisolated static func isAllowedURL(_ url: URL) -> Bool {
    guard url.scheme?.lowercased() == "https",
          let host = url.host?.lowercased()
    else { return false }
    return allowedHosts.contains(host)
  }

  /// 规范化版本号（去首尾空白与开头的 v / V）
  nonisolated static func normalizedVersion(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
      return String(trimmed.dropFirst())
    }
    return trimmed
  }

  /// 从 GitHub Release 跳转后的 URL（如 `.../releases/tag/v1.4.0` 或 `.../releases/tag/1.4.0`）解析出规范化版本号
  nonisolated static func parseTagFromReleaseURL(_ url: URL) -> String? {
    let components = url.pathComponents.filter { $0 != "/" }
    guard components.count >= 3,
          components[components.count - 3].lowercased() == "releases",
          components[components.count - 2].lowercased() == "tag"
    else { return nil }
    let version = normalizedVersion(components[components.count - 1])
    return version.isEmpty ? nil : version
  }

  /// 按固定发布命名规则构造 ReleaseInfo（`Haiyin-<版本>-<架构>.dmg` 与 `SHA256SUMS.txt`）
  nonisolated static func makeReleaseInfo(
    version: String,
    arch: String,
    body: String? = nil
  ) -> ReleaseInfo {
    let ver = normalizedVersion(version)
    let tag = "v\(ver)"
    let normArch = normalizedArchitecture(arch)
    let downloadBase = releasesBaseURL
      .appendingPathComponent("download", isDirectory: true)
      .appendingPathComponent(tag, isDirectory: true)
    let dmgName = "Haiyin-\(ver)-\(normArch).dmg"
    let dmgAsset = ReleaseAsset(
      name: dmgName,
      browserDownloadURL: downloadBase.appendingPathComponent(dmgName)
    )
    let checksumAsset = ReleaseAsset(
      name: "SHA256SUMS.txt",
      browserDownloadURL: downloadBase.appendingPathComponent("SHA256SUMS.txt")
    )
    let htmlURL = releasesBaseURL
      .appendingPathComponent("tag", isDirectory: true)
      .appendingPathComponent(tag)
    return ReleaseInfo(
      tagName: tag,
      name: tag,
      body: body,
      htmlURL: htmlURL,
      assets: [dmgAsset, checksumAsset]
    )
  }

  nonisolated private static func normalizedArchitecture(_ arch: String) -> String {
    let rawArch = arch.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    switch rawArch {
    case "aarch64": return "arm64"
    case "amd64": return "x86_64"
    default: return rawArch
    }
  }

  /// 语义版本比较：支持 `v` 前缀、任意段数（如 `1.3` 与 `1.3.0` 相等、`1.3.0` < `1.3.1` < `1.10.0`）以及预发布后缀
  nonisolated static func compareVersions(_ lhs: String, _ rhs: String) -> ComparisonResult {
    let a = parseSemVer(lhs)
    let b = parseSemVer(rhs)

    let count = max(a.core.count, b.core.count)
    for i in 0..<count {
      let va = i < a.core.count ? a.core[i] : 0
      let vb = i < b.core.count ? b.core[i] : 0
      if va < vb { return .orderedAscending }
      if va > vb { return .orderedDescending }
    }

    // 预发布版本低于同数字正式版（例如 1.3.1-beta.1 < 1.3.1）
    switch (a.prerelease, b.prerelease) {
    case (nil, nil):
      return .orderedSame
    case (.some, nil):
      return .orderedAscending
    case (nil, .some):
      return .orderedDescending
    case (.some(let pa), .some(let pb)):
      let segsA = pa.split(separator: ".").map(String.init)
      let segsB = pb.split(separator: ".").map(String.init)
      let n = max(segsA.count, segsB.count)
      for i in 0..<n {
        if i >= segsA.count { return .orderedAscending }
        if i >= segsB.count { return .orderedDescending }
        let sa = segsA[i]
        let sb = segsB[i]
        if let na = Int(sa), let nb = Int(sb) {
          if na != nb { return na < nb ? .orderedAscending : .orderedDescending }
        } else if sa != sb {
          return sa < sb ? .orderedAscending : .orderedDescending
        }
      }
      return .orderedSame
    }
  }

  /// 按芯片架构从 Release 附件中挑选对应 dmg（如 `Haiyin-1.3.1-arm64.dmg` / `Haiyin-1.3.1-x86_64.dmg`）
  nonisolated static func pickAsset(assets: [ReleaseAsset], arch: String) -> ReleaseAsset? {
    let normArch = normalizedArchitecture(arch)
    guard !normArch.isEmpty else { return nil }

    let dmgs = assets.filter { $0.name.lowercased().hasSuffix(".dmg") }
    // 优先精确匹配 `-\(arch).dmg` 或 `_\(arch).dmg`
    if let exact = dmgs.first(where: {
      let lower = $0.name.lowercased()
      return lower.hasSuffix("-\(normArch).dmg") || lower.hasSuffix("_\(normArch).dmg")
    }) {
      return exact
    }
    // 退而匹配文件名包含架构名
    return dmgs.first { $0.name.lowercased().contains(normArch) }
  }

  /// 从 Release 附件中挑选 `SHA256SUMS.txt`
  nonisolated static func pickChecksumAsset(assets: [ReleaseAsset]) -> ReleaseAsset? {
    assets.first { $0.name.lowercased() == "sha256sums.txt" }
  }

  /// 解析 `SHA256SUMS.txt`，支持 `<hash>  <file>`（文本模式）与 `<hash> *<file>`（二进制模式）两种标准格式
  nonisolated static func parseSHA256Sums(_ text: String) -> [String: String] {
    var result: [String: String] = [:]
    let lines = text.components(separatedBy: .newlines)
    for rawLine in lines {
      let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !line.isEmpty, !line.hasPrefix("#") else { continue }

      guard let splitIdx = line.firstIndex(where: { $0 == " " || $0 == "\t" }) else { continue }
      let hashPart = String(line[..<splitIdx]).lowercased()
      guard isValidSHA256Hex(hashPart) else { continue }

      var rest = line[splitIdx...].drop(while: { $0 == " " || $0 == "\t" })
      if rest.first == "*" {
        rest = rest.dropFirst()
      }
      var filename = String(rest).trimmingCharacters(in: .whitespacesAndNewlines)
      if filename.hasPrefix("./") {
        filename = String(filename.dropFirst(2))
      }
      guard !filename.isEmpty else { continue }
      result[filename] = hashPart
    }
    return result
  }

  /// 从 `codesign -dv` 输出中提取 `TeamIdentifier=` 的值
  nonisolated static func parseTeamIdentifier(from codesignOutput: String) -> String? {
    for rawLine in codesignOutput.components(separatedBy: .newlines) {
      let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
      if line.hasPrefix("TeamIdentifier=") {
        let value = String(line.dropFirst("TeamIdentifier=".count))
          .trimmingCharacters(in: .whitespacesAndNewlines)
        if !value.isEmpty && value != "not set" {
          return value
        }
      }
    }
    return nil
  }

  /// 截断 Release 正文到指定字符数（默认 800 字）
  nonisolated static func truncatedReleaseBody(_ body: String?, maxLength: Int = 800) -> String {
    let trimmed = (body ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return "本次发布未提供更新说明。" }
    guard trimmed.count > maxLength else { return trimmed }
    let end = trimmed.index(trimmed.startIndex, offsetBy: maxLength)
    return String(trimmed[..<end]).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
  }

  /// 流式计算文件 SHA-256（小写十六进制），避免把大 dmg 一次性读入内存
  nonisolated static func sha256Hex(ofFileAt url: URL) throws -> String {
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    var hasher = SHA256()
    while true {
      let chunk = try handle.read(upToCount: 1_048_576) ?? Data()
      if chunk.isEmpty { break }
      hasher.update(data: chunk)
    }
    let digest = hasher.finalize()
    return digest.map { String(format: "%02x", $0) }.joined()
  }

  // MARK: - 网络请求（本文件独占）

  /// 复用 AccountUsage.configuration(proxy:) 构造 URLSessionConfiguration（代理为空时走系统网络设置）
  nonisolated static func sessionConfiguration(
    proxy: String,
    requestTimeout: TimeInterval = AppUpdater.checkTimeoutSeconds,
    resourceTimeout: TimeInterval? = nil
  ) -> URLSessionConfiguration {
    let cfg = AccountUsage.configuration(proxy: proxy)
    cfg.timeoutIntervalForRequest = requestTimeout
    cfg.timeoutIntervalForResource = resourceTimeout ?? requestTimeout
    cfg.waitsForConnectivity = false
    return cfg
  }

  /// 生成用于错误弹窗展示的代理说明
  nonisolated static func proxyNote(proxy: String, fellBackToDirect: Bool) -> String {
    let trimmed = proxy.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty {
      return "代理设置：未配置（使用系统网络设置）"
    }
    if fellBackToDirect {
      return "代理设置：\(trimmed)（连接失败，已自动不走代理重试仍失败）"
    }
    return "代理设置：\(trimmed)"
  }

  /// 通过 `HEAD https://github.com/tluo-github/haiyin/releases/latest` 的 302 跳转解析最新版本号
  private func fetchLatestVersionFromPage() async throws -> String {
    let url = Self.latestReleasePageURL
    guard Self.isAllowedURL(url) else {
      throw UpdateError.disallowedHost(url.host ?? url.absoluteString)
    }

    let proxy = AccountConfig.effectiveProxy()
    let primaryConfig = Self.sessionConfiguration(proxy: proxy, requestTimeout: Self.checkTimeoutSeconds)
    do {
      return try await performLatestVersionHeadRequest(
        url: url,
        config: primaryConfig,
        timeout: Self.checkTimeoutSeconds,
        proxyNote: Self.proxyNote(proxy: proxy, fellBackToDirect: false)
      )
    } catch let firstErr as UpdateError where Self.shouldRetryWithoutProxy(firstErr, usedProxyConfig: primaryConfig) {
      let directConfig = Self.sessionConfiguration(proxy: "", requestTimeout: Self.checkTimeoutSeconds)
      return try await performLatestVersionHeadRequest(
        url: url,
        config: directConfig,
        timeout: Self.checkTimeoutSeconds,
        proxyNote: Self.proxyNote(proxy: proxy, fellBackToDirect: true)
      )
    }
  }

  private func performLatestVersionHeadRequest(
    url: URL,
    config: URLSessionConfiguration,
    timeout: TimeInterval,
    proxyNote: String
  ) async throws -> String {
    let guardDelegate = GitHubRedirectGuard(stopAtReleaseTag: true)
    let session = URLSession(configuration: config, delegate: guardDelegate, delegateQueue: nil)
    defer { session.finishTasksAndInvalidate() }

    var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
    req.httpMethod = "HEAD"
    req.setValue("Haiyin/\(currentAppVersion())", forHTTPHeaderField: "User-Agent")

    do {
      let (_, response) = try await session.data(for: req)
      if let blockedHost = guardDelegate.blockedHost {
        throw UpdateError.disallowedHost(blockedHost)
      }
      if let resolvedURL = guardDelegate.resolvedReleaseURL,
         let version = Self.parseTagFromReleaseURL(resolvedURL)
      {
        return version
      }
      try Self.validateHTTPResponse(response, proxyNote: proxyNote)
      if let finalURL = response.url, let version = Self.parseTagFromReleaseURL(finalURL) {
        return version
      }
      throw UpdateError.releaseNotFound(proxyNote: proxyNote)
    } catch let err as UpdateError {
      throw err
    } catch {
      if let blockedHost = guardDelegate.blockedHost {
        throw UpdateError.disallowedHost(blockedHost)
      }
      throw Self.mapNetworkError(error, proxyNote: proxyNote)
    }
  }

  /// 尝试从 GitHub API 读取更新说明；限流、超时或任何错误都静默返回 nil，不影响检查更新
  private func fetchReleaseBodyFromAPI(expectedVersion: String) async -> String? {
    do {
      let data = try await fetchData(
        from: Self.latestReleaseURL,
        timeout: min(Self.checkTimeoutSeconds, 8),
        acceptJSON: true
      )
      let info = try JSONDecoder().decode(ReleaseInfo.self, from: data)
      guard Self.normalizedVersion(info.tagName) == Self.normalizedVersion(expectedVersion) else {
        return nil
      }
      let trimmed = (info.body ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      return trimmed.isEmpty ? nil : info.body
    } catch {
      return nil
    }
  }

  private func fetchData(
    from url: URL,
    timeout: TimeInterval,
    acceptJSON: Bool = false,
    notFoundFileName: String? = nil
  ) async throws -> Data {
    guard Self.isAllowedURL(url) else {
      throw UpdateError.disallowedHost(url.host ?? url.absoluteString)
    }

    let proxy = AccountConfig.effectiveProxy()
    let primaryConfig = Self.sessionConfiguration(proxy: proxy, requestTimeout: timeout)
    do {
      return try await performDataRequest(
        url: url,
        config: primaryConfig,
        timeout: timeout,
        acceptJSON: acceptJSON,
        notFoundFileName: notFoundFileName,
        proxyNote: Self.proxyNote(proxy: proxy, fellBackToDirect: false)
      )
    } catch let firstErr as UpdateError where Self.shouldRetryWithoutProxy(firstErr, usedProxyConfig: primaryConfig) {
      let directConfig = Self.sessionConfiguration(proxy: "", requestTimeout: timeout)
      return try await performDataRequest(
        url: url,
        config: directConfig,
        timeout: timeout,
        acceptJSON: acceptJSON,
        notFoundFileName: notFoundFileName,
        proxyNote: Self.proxyNote(proxy: proxy, fellBackToDirect: true)
      )
    }
  }

  private func performDataRequest(
    url: URL,
    config: URLSessionConfiguration,
    timeout: TimeInterval,
    acceptJSON: Bool,
    notFoundFileName: String?,
    proxyNote: String
  ) async throws -> Data {
    let guardDelegate = GitHubRedirectGuard()
    let session = URLSession(configuration: config, delegate: guardDelegate, delegateQueue: nil)
    defer { session.finishTasksAndInvalidate() }

    var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
    req.setValue("Haiyin/\(currentAppVersion())", forHTTPHeaderField: "User-Agent")
    if acceptJSON {
      req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
      req.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
    }

    do {
      let (data, response) = try await session.data(for: req)
      if let blockedHost = guardDelegate.blockedHost {
        throw UpdateError.disallowedHost(blockedHost)
      }
      try Self.validateHTTPResponse(response, proxyNote: proxyNote, notFoundFileName: notFoundFileName)
      return data
    } catch let err as UpdateError {
      throw err
    } catch {
      if let blockedHost = guardDelegate.blockedHost {
        throw UpdateError.disallowedHost(blockedHost)
      }
      throw Self.mapNetworkError(error, proxyNote: proxyNote)
    }
  }

  private func downloadFile(
    from url: URL,
    fileName: String,
    to destinationURL: URL,
    onProgress: @escaping @Sendable (Int64, Int64) -> Void
  ) async throws {
    guard Self.isAllowedURL(url) else {
      throw UpdateError.disallowedHost(url.host ?? url.absoluteString)
    }

    let proxy = AccountConfig.effectiveProxy()
    let primaryConfig = Self.sessionConfiguration(
      proxy: proxy,
      requestTimeout: Self.checkTimeoutSeconds,
      resourceTimeout: 600
    )
    do {
      try await performDownload(
        url: url,
        fileName: fileName,
        destinationURL: destinationURL,
        config: primaryConfig,
        proxyNote: Self.proxyNote(proxy: proxy, fellBackToDirect: false),
        onProgress: onProgress
      )
    } catch let firstErr as UpdateError where Self.shouldRetryWithoutProxy(firstErr, usedProxyConfig: primaryConfig) {
      try? FileManager.default.removeItem(at: destinationURL)
      let directConfig = Self.sessionConfiguration(
        proxy: "",
        requestTimeout: Self.checkTimeoutSeconds,
        resourceTimeout: 600
      )
      try await performDownload(
        url: url,
        fileName: fileName,
        destinationURL: destinationURL,
        config: directConfig,
        proxyNote: Self.proxyNote(proxy: proxy, fellBackToDirect: true),
        onProgress: onProgress
      )
    }
  }

  private func performDownload(
    url: URL,
    fileName: String,
    destinationURL: URL,
    config: URLSessionConfiguration,
    proxyNote: String,
    onProgress: @escaping @Sendable (Int64, Int64) -> Void
  ) async throws {
    let delegate = GitHubDownloadDelegate(
      fileName: fileName,
      destinationURL: destinationURL,
      proxyNote: proxyNote,
      onProgress: onProgress
    )
    let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    defer { session.finishTasksAndInvalidate() }

    var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: Self.checkTimeoutSeconds)
    req.setValue("Haiyin/\(currentAppVersion())", forHTTPHeaderField: "User-Agent")

    try await delegate.start(request: req, on: session)
  }

  /// 仅当本次请求实际挂了自定义代理且发生连接失败或超时时，才回退不走代理重试一次（HTTP 限流/404/域名拦截不重试）
  nonisolated private static func shouldRetryWithoutProxy(
    _ error: UpdateError,
    usedProxyConfig: URLSessionConfiguration
  ) -> Bool {
    guard usedProxyConfig.connectionProxyDictionary != nil else { return false }
    switch error {
    case .timedOut, .networkUnavailable:
      return true
    default:
      return false
    }
  }

  nonisolated fileprivate static func retryAfterMinutes(from http: HTTPURLResponse) -> Int? {
    if let retryAfter = http.value(forHTTPHeaderField: "Retry-After")?.trimmingCharacters(in: .whitespacesAndNewlines),
       let seconds = TimeInterval(retryAfter), seconds > 0
    {
      return max(1, Int(ceil(seconds / 60)))
    }
    if let resetStr = http.value(forHTTPHeaderField: "X-RateLimit-Reset"),
       let resetEpoch = TimeInterval(resetStr)
    {
      let diff = resetEpoch - Date().timeIntervalSince1970
      return diff > 0 ? max(1, Int(ceil(diff / 60))) : nil
    }
    return nil
  }

  nonisolated private static func validateHTTPResponse(
    _ response: URLResponse,
    proxyNote: String,
    notFoundFileName: String? = nil
  ) throws {
    guard let http = response as? HTTPURLResponse else {
      throw UpdateError.invalidResponse
    }
    if (200...299).contains(http.statusCode) { return }
    if http.statusCode == 429 {
      throw UpdateError.rateLimited(
        retryMinutes: retryAfterMinutes(from: http),
        proxyNote: proxyNote
      )
    }
    if http.statusCode == 404 {
      if let notFoundFileName {
        throw UpdateError.assetNotFound(fileName: notFoundFileName, proxyNote: proxyNote)
      }
      throw UpdateError.releaseNotFound(proxyNote: proxyNote)
    }
    throw UpdateError.httpStatus(code: http.statusCode, proxyNote: proxyNote)
  }

  nonisolated private static func mapNetworkError(_ error: Error, proxyNote: String) -> UpdateError {
    let nsErr = error as NSError
    if nsErr.domain == NSURLErrorDomain {
      switch nsErr.code {
      case NSURLErrorTimedOut:
        return .timedOut(proxyNote: proxyNote)
      case NSURLErrorNotConnectedToInternet,
           NSURLErrorNetworkConnectionLost,
           NSURLErrorCannotFindHost,
           NSURLErrorCannotConnectToHost,
           NSURLErrorDNSLookupFailed:
        return .networkUnavailable(detail: "", proxyNote: proxyNote)
      default:
        return .networkUnavailable(detail: nsErr.localizedDescription, proxyNote: proxyNote)
      }
    }
    return .networkUnavailable(detail: error.localizedDescription, proxyNote: proxyNote)
  }

  // MARK: - 挂载、校验与替换脚本

  nonisolated private static func verifyAndStageFromDMG(
    dmgURL: URL,
    mountDir: URL,
    stagedAppURL: URL,
    onStep: @escaping @Sendable (String) -> Void
  ) async throws {
    try await Task.detached(priority: .userInitiated) {
      let attach = try runProcess(
        "/usr/bin/hdiutil",
        arguments: ["attach", "-nobrowse", "-readonly", "-mountpoint", mountDir.path, dmgURL.path]
      )
      guard attach.exitCode == 0 else {
        throw UpdateError.mountFailed(attach.combinedOutput)
      }
      defer {
        let detach = try? runProcess("/usr/bin/hdiutil", arguments: ["detach", mountDir.path, "-quiet"])
        if detach?.exitCode != 0 {
          _ = try? runProcess("/usr/bin/hdiutil", arguments: ["detach", mountDir.path, "-force", "-quiet"])
        }
      }

      let mountedApp = mountDir.appendingPathComponent("海印.app", isDirectory: true)
      guard FileManager.default.fileExists(atPath: mountedApp.path) else {
        throw UpdateError.appNotFoundInDMG
      }

      // 校验 1：codesign --verify --deep --strict
      onStep("正在校验应用签名…")
      let verifySign = try runProcess(
        "/usr/bin/codesign",
        arguments: ["--verify", "--deep", "--strict", mountedApp.path]
      )
      guard verifySign.exitCode == 0 else {
        throw UpdateError.codesignVerifyFailed(verifySign.combinedOutput)
      }

      // 校验 2：codesign -dv 检查 TeamIdentifier
      onStep("正在核对签名团队 ID…")
      let inspectSign = try runProcess(
        "/usr/bin/codesign",
        arguments: ["-dv", mountedApp.path]
      )
      let teamID = parseTeamIdentifier(from: inspectSign.combinedOutput)
      guard inspectSign.exitCode == 0, teamID == expectedTeamID else {
        throw UpdateError.teamIDMismatch(expected: expectedTeamID, actual: teamID)
      }

      // 校验 3：spctl --assess --type execute 检查公证
      onStep("正在校验 Apple 公证…")
      let spctl = try runProcess(
        "/usr/sbin/spctl",
        arguments: ["--assess", "--type", "execute", mountedApp.path]
      )
      guard spctl.exitCode == 0 else {
        throw UpdateError.notarizationFailed(spctl.combinedOutput)
      }

      // 拷贝到临时目录（卸载 dmg 由 defer 完成）
      onStep("正在解压新版本…")
      let ditto = try runProcess(
        "/usr/bin/ditto",
        arguments: [mountedApp.path, stagedAppURL.path]
      )
      guard ditto.exitCode == 0 else {
        throw UpdateError.copyFailed(ditto.combinedOutput)
      }
    }.value
  }

  /// 生成独立的 /bin/sh 替换脚本：等旧进程退出 → 备份旧 App → ditto 写入新 App → 失败自动回滚 → 重启新 App
  nonisolated static func makeReplaceScript() -> String {
    """
    #!/bin/sh
    set -u

    OLD_PID="$1"
    STAGED_APP="$2"
    TARGET_APP="$3"
    WORK_DIR="$4"
    BACKUP_DIR="$WORK_DIR/backup"
    BACKUP_APP="$BACKUP_DIR/海印.app"
    LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
    SHOT_LABEL="local.luotao.haiyin.shot"
    SHOT_PLIST="$HOME/Library/LaunchAgents/$SHOT_LABEL.plist"
    SERVE_LABEL="local.luotao.haiyin.serve"
    SERVE_PLIST="$HOME/Library/LaunchAgents/$SERVE_LABEL.plist"

    # 1. 等待旧 App 退出（最多 60 秒；若用户取消退出则清理临时目录并中止）
    WAITED=0
    while kill -0 "$OLD_PID" 2>/dev/null; do
      if [ "$WAITED" -ge 300 ]; then
        rm -rf "$WORK_DIR"
        exit 0
      fi
      sleep 0.2
      WAITED=$((WAITED + 1))
    done

    # 2. 备份现有 /Applications/海印.app
    HAS_BACKUP=0
    if [ -e "$TARGET_APP" ]; then
      mkdir -p "$BACKUP_DIR"
      if mv "$TARGET_APP" "$BACKUP_APP"; then
        HAS_BACKUP=1
      else
        rm -rf "$WORK_DIR"
        exit 1
      fi
    fi

    # 3. 放入新 App（成功删备份，失败恢复备份）
    if /usr/bin/ditto "$STAGED_APP" "$TARGET_APP"; then
      [ "$HAS_BACKUP" -eq 1 ] && rm -rf "$BACKUP_APP"
      /usr/bin/touch "$TARGET_APP" 2>/dev/null || true
      if [ -x "$LSREGISTER" ]; then
        "$LSREGISTER" -f "$TARGET_APP" >/dev/null 2>&1 || true
      fi
      # 若本机装过截图常驻进程，一并重启到新版本
      if [ -f "$SHOT_PLIST" ]; then
        UID_NUM="$(id -u)"
        /bin/launchctl kickstart -k "gui/$UID_NUM/$SHOT_LABEL" >/dev/null 2>&1 || \
          /bin/launchctl bootstrap "gui/$UID_NUM" "$SHOT_PLIST" >/dev/null 2>&1 || true
      fi
      # 若本机装过本机翻译服务，一并重启到新版本
      if [ -f "$SERVE_PLIST" ]; then
        UID_NUM="$(id -u)"
        /bin/launchctl kickstart -k "gui/$UID_NUM/$SERVE_LABEL" >/dev/null 2>&1 || \
          /bin/launchctl bootstrap "gui/$UID_NUM" "$SERVE_PLIST" >/dev/null 2>&1 || true
      fi
      /usr/bin/open "$TARGET_APP" >/dev/null 2>&1 || true
      rm -rf "$WORK_DIR"
      exit 0
    else
      rm -rf "$TARGET_APP"
      if [ "$HAS_BACKUP" -eq 1 ] && [ -e "$BACKUP_APP" ]; then
        mv "$BACKUP_APP" "$TARGET_APP" || true
        /usr/bin/open "$TARGET_APP" >/dev/null 2>&1 || true
      fi
      rm -rf "$WORK_DIR"
      exit 1
    fi
    """
  }

  nonisolated private static func launchReplaceScript(stagedAppURL: URL, workDir: URL) throws {
    let scriptURL = workDir.appendingPathComponent("apply-update.sh")
    do {
      try makeReplaceScript().write(to: scriptURL, atomically: true, encoding: .utf8)
      try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)
    } catch {
      throw UpdateError.scriptLaunchFailed(error.localizedDescription)
    }

    // 通过 nohup + 后台启动，使替换脚本与当前 App 进程彻底脱钩
    let launcher = Process()
    launcher.executableURL = URL(fileURLWithPath: "/bin/sh")
    launcher.arguments = [
      "-c",
      "nohup /bin/sh \"$1\" \"$2\" \"$3\" \"$4\" \"$5\" >/dev/null 2>&1 </dev/null &",
      "_",
      scriptURL.path,
      String(ProcessInfo.processInfo.processIdentifier),
      stagedAppURL.path,
      targetAppPath,
      workDir.path,
    ]
    launcher.standardInput = FileHandle.nullDevice
    launcher.standardOutput = FileHandle.nullDevice
    launcher.standardError = FileHandle.nullDevice

    do {
      try launcher.run()
      launcher.waitUntilExit()
      if launcher.terminationStatus != 0 {
        throw UpdateError.scriptLaunchFailed("退出码 \(launcher.terminationStatus)")
      }
    } catch let err as UpdateError {
      throw err
    } catch {
      throw UpdateError.scriptLaunchFailed(error.localizedDescription)
    }
  }

  // MARK: - 弹窗与辅助

  private func currentAppVersion() -> String {
    let raw = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
    let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return trimmed.isEmpty ? "0.0.0" : trimmed
  }

  private func failAndAlert(title: String, error: UpdateError) {
    let msg = error.localizedDescription
    phase = .failed(message: msg)
    presentErrorAlert(title: title, message: msg)
  }

  private func presentUpToDateAlert(currentVersion: String, latestTag: String) {
    NSApp.activate()
    let alert = NSAlert()
    alert.alertStyle = .informational
    alert.messageText = "已是最新版 \(currentVersion)"
    alert.informativeText = "当前安装的海印已是 GitHub 上的最新版本（\(latestTag)）。"
    alert.addButton(withTitle: "好")
    alert.runModal()
  }

  private func presentUpdateAvailableAlert(
    currentVersion: String,
    latestVersion: String,
    body: String?,
    releaseURL: URL?
  ) -> Bool {
    NSApp.activate()
    let alert = NSAlert()
    alert.alertStyle = .informational
    alert.messageText = "发现新版本 \(latestVersion)"
    let trimmedBody = (body ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    if !trimmedBody.isEmpty {
      let notes = Self.truncatedReleaseBody(trimmedBody, maxLength: 800)
      alert.informativeText = "当前版本：\(currentVersion) → 最新版本：\(latestVersion)\n\n\(notes)"
    } else if let releaseURL {
      alert.informativeText = "当前版本：\(currentVersion) → 最新版本：\(latestVersion)"
      alert.accessoryView = makeReleaseLinkView(url: releaseURL)
    } else {
      let notes = Self.truncatedReleaseBody(nil, maxLength: 800)
      alert.informativeText = "当前版本：\(currentVersion) → 最新版本：\(latestVersion)\n\n\(notes)"
    }
    alert.addButton(withTitle: "下载并安装")
    alert.addButton(withTitle: "取消")
    return alert.runModal() == .alertFirstButtonReturn
  }

  private func makeReleaseLinkView(url: URL) -> NSView {
    let font = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
    let prefixLabel = NSTextField(labelWithString: "更新说明：")
    prefixLabel.font = font
    prefixLabel.textColor = .secondaryLabelColor
    prefixLabel.lineBreakMode = .byClipping

    let linkButton = ReleaseLinkButton(url: url, font: font)

    let stack = NSStackView(views: [prefixLabel, linkButton])
    stack.orientation = .horizontal
    stack.alignment = .firstBaseline
    stack.spacing = 0
    stack.translatesAutoresizingMaskIntoConstraints = false

    let size = stack.fittingSize
    let container = NSView(frame: NSRect(origin: .zero, size: size))
    container.addSubview(stack)
    NSLayoutConstraint.activate([
      stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
      stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
      stack.topAnchor.constraint(equalTo: container.topAnchor),
      stack.bottomAnchor.constraint(equalTo: container.bottomAnchor),
    ])
    return container
  }

  private func presentErrorAlert(title: String, message: String) {
    NSApp.activate()
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = title
    alert.informativeText = message
    alert.addButton(withTitle: "好")
    alert.runModal()
  }

  // MARK: - 内部解析与子进程工具

  private struct ParsedSemVer {
    let core: [Int]
    let prerelease: String?
  }

  nonisolated private static func parseSemVer(_ raw: String) -> ParsedSemVer {
    var s = normalizedVersion(raw)
    if let plusIdx = s.firstIndex(of: "+") {
      s = String(s[..<plusIdx])
    }
    let corePart: String
    let prerelease: String?
    if let dashIdx = s.firstIndex(of: "-") {
      corePart = String(s[..<dashIdx])
      let pre = String(s[s.index(after: dashIdx)...])
      prerelease = pre.isEmpty ? nil : pre
    } else {
      corePart = s
      prerelease = nil
    }
    let nums = corePart.split(separator: ".").map { Int($0) ?? 0 }
    return ParsedSemVer(core: nums, prerelease: prerelease)
  }

  nonisolated private static func isValidSHA256Hex(_ value: String) -> Bool {
    guard value.count == 64 else { return false }
    return value.utf8.allSatisfy { b in
      (b >= 48 && b <= 57) || (b >= 97 && b <= 102)
    }
  }

  private struct ProcessResult {
    let exitCode: Int32
    let stdout: String
    let stderr: String

    var combinedOutput: String {
      let parts = [stdout, stderr]
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
      return parts.joined(separator: "\n")
    }
  }

  nonisolated private static func runProcess(_ executable: String, arguments: [String]) throws -> ProcessResult {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: executable)
    proc.arguments = arguments

    let outPipe = Pipe()
    let errPipe = Pipe()
    proc.standardOutput = outPipe
    proc.standardError = errPipe

    try proc.run()

    // 并发读 stdout/stderr，避免大输出撑满管道缓冲区导致阻塞
    let group = DispatchGroup()
    final class DataBox: @unchecked Sendable { var data = Data() }
    let outBox = DataBox()
    let errBox = DataBox()

    group.enter()
    DispatchQueue.global(qos: .userInitiated).async {
      outBox.data = outPipe.fileHandleForReading.readDataToEndOfFile()
      group.leave()
    }
    group.enter()
    DispatchQueue.global(qos: .userInitiated).async {
      errBox.data = errPipe.fileHandleForReading.readDataToEndOfFile()
      group.leave()
    }

    proc.waitUntilExit()
    group.wait()

    return ProcessResult(
      exitCode: proc.terminationStatus,
      stdout: String(data: outBox.data, encoding: .utf8) ?? "",
      stderr: String(data: errBox.data, encoding: .utf8) ?? ""
    )
  }
}

// MARK: - 弹窗可点击链接按钮

@MainActor
private final class ReleaseLinkButton: NSButton {
  private let targetURL: URL

  init(url: URL, font: NSFont) {
    self.targetURL = url
    super.init(frame: .zero)
    isBordered = false
    bezelStyle = .inline
    setButtonType(.momentaryChange)
    attributedTitle = NSAttributedString(
      string: url.absoluteString,
      attributes: [
        .font: font,
        .foregroundColor: NSColor.linkColor,
        .underlineStyle: NSUnderlineStyle.single.rawValue,
      ]
    )
    target = self
    action = #selector(openURL)
    sizeToFit()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  override func resetCursorRects() {
    addCursorRect(bounds, cursor: .pointingHand)
  }

  @objc private func openURL() {
    NSWorkspace.shared.open(targetURL)
  }
}

// MARK: - GitHub 重定向守卫与带进度下载委托

private final class GitHubRedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
  private let stopAtReleaseTag: Bool
  private let lock = NSLock()
  private var _blockedHost: String?
  private var _resolvedReleaseURL: URL?

  init(stopAtReleaseTag: Bool = false) {
    self.stopAtReleaseTag = stopAtReleaseTag
  }

  var blockedHost: String? {
    lock.withLock { _blockedHost }
  }

  var resolvedReleaseURL: URL? {
    lock.withLock { _resolvedReleaseURL }
  }

  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) {
    guard let url = request.url, AppUpdater.isAllowedURL(url) else {
      let host = request.url?.host ?? request.url?.absoluteString ?? "unknown"
      lock.withLock { _blockedHost = host }
      task.cancel()
      completionHandler(nil)
      return
    }
    if stopAtReleaseTag, AppUpdater.parseTagFromReleaseURL(url) != nil {
      lock.withLock { _resolvedReleaseURL = url }
      completionHandler(nil)
      return
    }
    completionHandler(request)
  }
}

private final class GitHubDownloadDelegate: NSObject, URLSessionDownloadDelegate, URLSessionTaskDelegate, @unchecked Sendable {
  private let fileName: String
  private let destinationURL: URL
  private let proxyNote: String
  private let onProgress: @Sendable (Int64, Int64) -> Void
  private let lock = NSLock()
  private var continuation: CheckedContinuation<Void, Error>?
  private var blockedHost: String?
  private var moveError: Error?
  private var lastReportedPercent: Int = -1

  init(
    fileName: String,
    destinationURL: URL,
    proxyNote: String,
    onProgress: @escaping @Sendable (Int64, Int64) -> Void
  ) {
    self.fileName = fileName
    self.destinationURL = destinationURL
    self.proxyNote = proxyNote
    self.onProgress = onProgress
  }

  func start(request: URLRequest, on session: URLSession) async throws {
    try await withCheckedThrowingContinuation { cont in
      lock.withLock { self.continuation = cont }
      let task = session.downloadTask(with: request)
      task.resume()
    }
  }

  private func finish(with result: Result<Void, Error>) {
    let cont: CheckedContinuation<Void, Error>? = lock.withLock {
      let c = continuation
      continuation = nil
      return c
    }
    switch result {
    case .success: cont?.resume()
    case .failure(let err): cont?.resume(throwing: err)
    }
  }

  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) {
    guard let url = request.url, AppUpdater.isAllowedURL(url) else {
      let host = request.url?.host ?? request.url?.absoluteString ?? "unknown"
      lock.withLock { blockedHost = host }
      task.cancel()
      completionHandler(nil)
      return
    }
    completionHandler(request)
  }

  func urlSession(
    _ session: URLSession,
    downloadTask: URLSessionDownloadTask,
    didWriteData bytesWritten: Int64,
    totalBytesWritten: Int64,
    totalBytesExpectedToWrite: Int64
  ) {
    if totalBytesExpectedToWrite > 0 {
      let pct = Int((Double(totalBytesWritten) / Double(totalBytesExpectedToWrite) * 100).rounded())
      let shouldNotify: Bool = lock.withLock {
        guard pct != lastReportedPercent else { return false }
        lastReportedPercent = pct
        return true
      }
      if shouldNotify {
        onProgress(totalBytesWritten, totalBytesExpectedToWrite)
      }
    } else {
      onProgress(totalBytesWritten, -1)
    }
  }

  func urlSession(
    _ session: URLSession,
    downloadTask: URLSessionDownloadTask,
    didFinishDownloadingTo location: URL
  ) {
    if let response = downloadTask.response as? HTTPURLResponse,
       !(200...299).contains(response.statusCode)
    {
      return
    }
    do {
      let fm = FileManager.default
      if fm.fileExists(atPath: destinationURL.path) {
        try fm.removeItem(at: destinationURL)
      }
      try fm.moveItem(at: location, to: destinationURL)
    } catch {
      lock.withLock { moveError = error }
    }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    let (blocked, moveErr) = lock.withLock { (blockedHost, moveError) }
    if let blocked {
      finish(with: .failure(AppUpdater.UpdateError.disallowedHost(blocked)))
      return
    }
    if let error {
      let nsErr = error as NSError
      if nsErr.domain == NSURLErrorDomain, nsErr.code == NSURLErrorTimedOut {
        finish(with: .failure(AppUpdater.UpdateError.timedOut(proxyNote: proxyNote)))
      } else {
        finish(with: .failure(AppUpdater.UpdateError.networkUnavailable(detail: error.localizedDescription, proxyNote: proxyNote)))
      }
      return
    }
    if let http = task.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
      if http.statusCode == 429 {
        finish(with: .failure(AppUpdater.UpdateError.rateLimited(
          retryMinutes: AppUpdater.retryAfterMinutes(from: http),
          proxyNote: proxyNote
        )))
      } else if http.statusCode == 404 {
        finish(with: .failure(AppUpdater.UpdateError.assetNotFound(fileName: fileName, proxyNote: proxyNote)))
      } else {
        finish(with: .failure(AppUpdater.UpdateError.httpStatus(code: http.statusCode, proxyNote: proxyNote)))
      }
      return
    }
    if let moveErr {
      finish(with: .failure(AppUpdater.UpdateError.copyFailed(moveErr.localizedDescription)))
      return
    }
    finish(with: .success(()))
  }
}
