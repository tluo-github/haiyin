import Darwin
import Foundation

/// 管理 `~/.haiyin/bin/haiyin` 软链，使其指向当前海印 App 包内的 `Contents/MacOS/haiyin`。
/// 纯本地文件操作；支持注入 `appExecutableDir` 与 `home` 便于测试隔离，绝不碰 `~/.local/bin`。
public enum CLILink {
  /// 检测与修复结果状态
  public enum Status: Equatable, Sendable {
    /// 软链正常（指向当前 App 内置 `haiyin`；开发态无内置 `haiyin` 时指向有效可执行文件也视为正常）
    case ok(target: String)
    /// `~/.haiyin/bin/haiyin` 不存在
    case missing
    /// 是软链，但目标不存在或不可执行（坏链）
    case broken(destination: String)
    /// 是软链，但指向别处（与当前 App 内置 `haiyin` 不一致）
    case wrongTarget(current: String, expected: String)
    /// 目标路径被普通文件（或目录等非软链项）占用，不自动覆盖
    case regularFile
    /// 当前 `Bundle.main` 中未找到 `Contents/MacOS/haiyin`（如 `swift run` 开发态），启动时跳过
    case skippedNoBundledBinary
    /// 建目录或替换软链失败
    case failed(String)

    public var isOK: Bool {
      if case .ok = self { return true }
      return false
    }

    /// 权限页与左栏「设置」红点判断是否需要用户关注
    public var needsAttention: Bool {
      switch self {
      case .ok, .skippedNoBundledBinary:
        return false
      case .missing, .broken, .wrongTarget, .regularFile, .failed:
        return true
      }
    }
  }

  /// 当前 `Bundle.main` 内的 `Contents/MacOS` 目录
  public static var bundledExecutableDir: String {
    Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS").path
  }

  /// 计算软链文件路径；注入 `home` 时落到 `<home>/.haiyin/bin/haiyin`，否则走 `HaiyinPaths.haiyinCLIPath`
  public static func linkPath(home: String? = nil) -> String {
    if let home {
      return HaiyinPaths.normalizePath(home) + "/.haiyin/bin/haiyin"
    }
    return HaiyinPaths.haiyinCLIPath
  }

  /// 确保 `~/.haiyin/bin/haiyin` 是指向 `appExecutableDir/haiyin` 的软链：
  /// - 找不到源可执行文件 → 跳过（`.skippedNoBundledBinary`）
  /// - 已正确指向 → 不动（`.ok`）
  /// - 目标位置是普通文件（非软链）→ 不覆盖（`.regularFile`）
  /// - 不存在 / 坏链 / 指向别处 → 建目录后原子替换为正确软链
  @discardableResult
  public static func ensure(
    appExecutableDir: String = CLILink.bundledExecutableDir,
    home: String? = nil
  ) -> Status {
    guard let expected = resolvedBundledBinary(in: appExecutableDir) else {
      return .skippedNoBundledBinary
    }
    let dst = linkPath(home: home)
    switch inspectPath(dst) {
    case .regularFile, .directory, .other:
      return .regularFile
    case .symlink(let rawDest):
      let resolvedDest = resolveLinkDestination(rawDest, linkPath: dst)
      if pathsReferToSameTarget(resolvedDest, expected), isExecutableRegularFile(resolvedDest) {
        return .ok(target: expected)
      }
      return atomicReplaceSymlink(at: dst, to: expected)
    case .missing:
      return atomicReplaceSymlink(at: dst, to: expected)
    }
  }

  /// 只读检查当前 `~/.haiyin/bin/haiyin` 的状态
  public static func status(
    appExecutableDir: String = CLILink.bundledExecutableDir,
    home: String? = nil
  ) -> Status {
    let expected = resolvedBundledBinary(in: appExecutableDir)
    let dst = linkPath(home: home)
    switch inspectPath(dst) {
    case .missing:
      return .missing
    case .regularFile, .directory, .other:
      return .regularFile
    case .symlink(let rawDest):
      let resolvedDest = resolveLinkDestination(rawDest, linkPath: dst)
      guard isExecutableRegularFile(resolvedDest) else {
        return .broken(destination: rawDest)
      }
      if let expected {
        if pathsReferToSameTarget(resolvedDest, expected) {
          return .ok(target: expected)
        }
        return .wrongTarget(current: resolvedDest, expected: expected)
      }
      return .ok(target: resolvedDest)
    }
  }

  // MARK: - 内部文件工具

  private enum EntryKind {
    case missing
    case symlink(destination: String)
    case regularFile
    case directory
    case other
  }

  private static func resolvedBundledBinary(in appExecutableDir: String) -> String? {
    let dir = HaiyinPaths.normalizePath(appExecutableDir)
    guard !dir.isEmpty else { return nil }
    let candidate = URL(fileURLWithPath: dir).appendingPathComponent("haiyin").standardizedFileURL.path
    guard isExecutableRegularFile(candidate) else { return nil }
    return candidate
  }

  /// 用 lstat 检查路径本身类型（断链也能准确识别为 `.symlink`，不跟随软链）
  private static func inspectPath(_ path: String) -> EntryKind {
    var st = stat()
    guard lstat(path, &st) == 0 else {
      return .missing
    }
    switch st.st_mode & S_IFMT {
    case S_IFLNK:
      let dest = (try? FileManager.default.destinationOfSymbolicLink(atPath: path)) ?? ""
      return .symlink(destination: dest)
    case S_IFREG:
      return .regularFile
    case S_IFDIR:
      return .directory
    default:
      return .other
    }
  }

  /// 目标路径（跟随链接）是否是已存在且可执行的普通文件
  private static func isExecutableRegularFile(_ path: String) -> Bool {
    var st = stat()
    guard stat(path, &st) == 0 else { return false }
    guard (st.st_mode & S_IFMT) == S_IFREG else { return false }
    return access(path, X_OK) == 0
  }

  /// 将软链 destination 解析为标准化绝对路径（支持相对软链）
  private static func resolveLinkDestination(_ destination: String, linkPath: String) -> String {
    if destination.hasPrefix("/") {
      return URL(fileURLWithPath: destination).standardizedFileURL.path
    }
    let parent = URL(fileURLWithPath: linkPath).deletingLastPathComponent()
    return parent.appendingPathComponent(destination).standardizedFileURL.path
  }

  /// 比较两个路径是否指向同一目标（兼容 `/var` 与 `/private/var` 等系统软链前缀）
  private static func pathsReferToSameTarget(_ a: String, _ b: String) -> Bool {
    let stdA = URL(fileURLWithPath: a).standardizedFileURL.path
    let stdB = URL(fileURLWithPath: b).standardizedFileURL.path
    if stdA == stdB { return true }
    let realA = URL(fileURLWithPath: stdA).resolvingSymlinksInPath().path
    let realB = URL(fileURLWithPath: stdB).resolvingSymlinksInPath().path
    return realA == realB
  }

  /// 同目录创建临时软链再用 `rename(2)` 原子替换，避免 hooks 并发执行时出现空窗
  private static func atomicReplaceSymlink(at linkPath: String, to target: String) -> Status {
    let fm = FileManager.default
    let binDir = URL(fileURLWithPath: linkPath).deletingLastPathComponent().path
    do {
      try HaiyinPaths.ensureDir(binDir)
    } catch {
      return .failed("无法创建目录 \(binDir)：\(error.localizedDescription)")
    }
    let tmpPath = binDir + "/.haiyin.tmp.\(UUID().uuidString)"
    do {
      try fm.createSymbolicLink(atPath: tmpPath, withDestinationPath: target)
    } catch {
      return .failed("无法创建临时软链：\(error.localizedDescription)")
    }
    if Darwin.rename(tmpPath, linkPath) != 0 {
      let msg = String(cString: strerror(errno))
      try? fm.removeItem(atPath: tmpPath)
      return .failed("替换软链失败：\(msg)")
    }
    return .ok(target: target)
  }
}
