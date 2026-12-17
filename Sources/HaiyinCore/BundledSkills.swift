import Foundation

/// 管理随 App 打包的自带技能（`Resources/skills/haiyin-skill/`）。
/// - 打包版位于 `海印.app/Contents/Resources/skills/<名字>`
/// - 开发 / 测试模式可从仓库根 `Resources/skills/<名字>` 或环境变量 `HAIYIN_BUNDLED_SKILLS_DIR` 定位
public enum BundledSkills {
  public static let haiyinSkillName = "haiyin-skill"
  public static let bundledDirOverrideEnvKey = "HAIYIN_BUNDLED_SKILLS_DIR"

  /// 内置技能定义列表
  public struct Spec: Hashable, Sendable {
    public let name: String
    public let displayName: String
  }

  public static let all: [Spec] = [
    Spec(name: haiyinSkillName, displayName: "海印技能编写"),
  ]

  public static func isBundled(_ name: String) -> Bool {
    all.contains { $0.name == name }
  }

  public static func displayName(for name: String) -> String? {
    all.first { $0.name == name }?.displayName
  }

  /// 定位自带技能根目录（含各技能子文件夹，如 `haiyin-skill/`）
  public static func skillsRootDirectory(env: [String: String] = ProcessInfo.processInfo.environment) -> String? {
    let fm = FileManager.default
    func isValidRoot(_ dir: String) -> Bool {
      fm.fileExists(atPath: dir + "/\(haiyinSkillName)/SKILL.md")
    }

    // 1. 环境变量显式指定（供单测与隔离实测使用）
    if let raw = env[bundledDirOverrideEnvKey]?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
      let path = URL(fileURLWithPath: HaiyinPaths.expand(raw)).standardizedFileURL.path
      if isValidRoot(path) { return path }
    }

    // 2. 当前 Bundle 的 Resources/skills（运行打包后的 海印.app 时命中）
    if let resURL = Bundle.main.resourceURL {
      let candidate = resURL.appendingPathComponent("skills").standardizedFileURL.path
      if isValidRoot(candidate) { return candidate }
    }

    // 3. 解析当前可执行文件真实路径（兼容 ~/.haiyin/bin/haiyin 软链指向 海印.app/Contents/MacOS/haiyin）
    if let execURL = Bundle.main.executableURL?.resolvingSymlinksInPath() {
      let execDir = execURL.deletingLastPathComponent()
      let appResources = execDir.deletingLastPathComponent().appendingPathComponent("Resources/skills").standardizedFileURL.path
      if isValidRoot(appResources) { return appResources }

      // 开发模式：.build/arm64-apple-macosx/release/haiyin 或 swift test，向上最多找 6 层源码根
      var cursor = execDir
      for _ in 0..<6 {
        let devCandidate = cursor.appendingPathComponent("Resources/skills").standardizedFileURL.path
        if isValidRoot(devCandidate) { return devCandidate }
        let parent = cursor.deletingLastPathComponent()
        if parent.path == cursor.path { break }
        cursor = parent
      }
    }

    // 4. 当前工作目录向上查找（swift test 或终端在仓库目录运行）
    var cwdCursor = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    for _ in 0..<4 {
      let candidate = cwdCursor.appendingPathComponent("Resources/skills").standardizedFileURL.path
      if isValidRoot(candidate) { return candidate }
      let parent = cwdCursor.deletingLastPathComponent()
      if parent.path == cwdCursor.path { break }
      cwdCursor = parent
    }

    // 5. 常规运行兜底：已安装的 /Applications/海印.app/Contents/Resources/skills（隔离测试下跳过）
    let isolated = !(env[SkillLinks.homeOverrideEnvKey]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    if !isolated {
      let installed = "/Applications/海印.app/Contents/Resources/skills"
      if isValidRoot(installed) { return installed }
    }

    return nil
  }

  /// 定位指定自带技能目录（例如 `.../skills/haiyin-skill`）
  public static func directory(
    for name: String = haiyinSkillName,
    env: [String: String] = ProcessInfo.processInfo.environment
  ) -> String? {
    guard let root = skillsRootDirectory(env: env) else { return nil }
    let path = root + "/" + name
    guard FileManager.default.fileExists(atPath: path + "/SKILL.md") else { return nil }
    return path
  }

  /// 读取 `haiyin-skill` 的 `SKILL.md` 和两份 reference 全文（供 `haiyin skill guide` 输出）
  public static func loadGuideText(env: [String: String] = ProcessInfo.processInfo.environment) throws -> String {
    guard let dir = directory(for: haiyinSkillName, env: env) else {
      throw HaiyinError.invalidArgument("找不到自带技能 haiyin-skill（请确认海印 App 资源完整或从源码目录运行）")
    }
    let files: [(title: String, relPath: String)] = [
      ("SKILL.md", "SKILL.md"),
      ("reference/skill-md.md", "reference/skill-md.md"),
      ("reference/card-fields.md", "reference/card-fields.md"),
    ]
    var sections: [String] = []
    for item in files {
      let fullPath = dir + "/" + item.relPath
      guard let text = try? String(contentsOfFile: fullPath, encoding: .utf8) else {
        throw HaiyinError.invalidArgument("缺少自带技能文档：\(fullPath)")
      }
      sections.append("""
      ================================================================
      海印技能编写说明：\(item.title)
      ================================================================

      \(text.trimmingCharacters(in: .whitespacesAndNewlines))
      """)
    }
    return sections.joined(separator: "\n\n")
  }
}
