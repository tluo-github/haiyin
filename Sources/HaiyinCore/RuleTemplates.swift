import Foundation

/// 内置守则模板入口：当前采用「一角色一守则」（BRAIN.md / WORKER.md / QA.md），
/// 不再自动补建 COMMON.md 或其他共用守则文件；用户已有文件一字不改。
public enum RuleTemplates {
  /// 检查并补建缺失的内置默认守则（当前无需自动补建，直接返回空列表）。
  @discardableResult
  public static func ensureDefaults(in rulesDir: String = HaiyinPaths.rulesDir) -> [String] {
    _ = rulesDir
    return []
  }
}
