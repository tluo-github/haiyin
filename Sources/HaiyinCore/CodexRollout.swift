import Foundation

/// Codex 会话文件（`~/.codex/sessions/年/月/日/rollout-*.jsonl`）第一行 `session_meta` 解析。
/// T80 起会话绑定全部走 hooks，此处仅保留给 `TokenStats` 历史统计扫描用来过滤审核员子会话与读取目录。
public enum CodexRollout {

  public struct Meta: Equatable, Sendable {
    /// 这份文件自己的线程 ID
    public var id: String
    /// 所属主会话的 ID（主会话就是自己）
    public var mainId: String
    public var cwd: String?
    public var originator: String?
    /// 自动审核员等子会话，不计入主会话 token 统计
    public var isSubagent: Bool
  }

  private static let lock = NSLock()
  nonisolated(unsafe) private static var cache: [String: Meta] = [:]

  /// 解析第一行（纯函数，便于单测）。第一行还没写完、不是 session_meta 时返回 nil
  public static func parseMeta(firstLine: String) -> Meta? {
    guard let data = firstLine.data(using: .utf8),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let payload = obj["payload"] as? [String: Any] else { return nil }
    let id = nonEmpty(payload["id"]) ?? nonEmpty(payload["session_id"]) ?? ""
    let parent = nonEmpty(payload["parent_thread_id"])
    var subagent = parent != nil
    if let source = payload["source"], !(source is NSNull), !(source is String) {
      subagent = true
    }
    if let ts = nonEmpty(payload["thread_source"]), ts != "user" {
      subagent = true
    }
    let mainId: String = subagent
      ? (nonEmpty(payload["session_id"]).flatMap { $0 == id ? nil : $0 } ?? parent ?? id)
      : id
    return Meta(
      id: id,
      mainId: mainId,
      cwd: nonEmpty(payload["cwd"]),
      originator: nonEmpty(payload["originator"]),
      isSubagent: subagent
    )
  }

  /// 读文件第一行并解析（带缓存）
  public static func meta(of file: String) -> Meta? {
    lock.lock()
    if let hit = cache[file] {
      lock.unlock()
      return hit
    }
    lock.unlock()
    guard let first = HaiyinPaths.firstLine(of: file), let m = parseMeta(firstLine: first) else { return nil }
    lock.lock()
    cache[file] = m
    lock.unlock()
    return m
  }

  public static func isSubagent(_ file: String) -> Bool {
    meta(of: file)?.isSubagent ?? false
  }

  private static func nonEmpty(_ v: Any?) -> String? {
    guard let s = v as? String, !s.isEmpty else { return nil }
    return s
  }
}
