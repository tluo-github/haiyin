import Foundation

/// 打开聊天记录里写死的旧路径时映射到新位置。
/// 聊天记录（`chat.jsonl`、`*.md`）只增不改，历史消息里留有改名前和目录整理前的旧路径
/// （如旧系统目录、旧文稿目录、旧顶层项目/截图/私聊目录、旧项目名路径），
/// 点击打开或读取历史长文时统一经此处定位现存文件；所有旧路径兼容逻辑只保留在这里。
public enum HistoryPaths {
  /// 改名前的产品/项目目录名（仅用于映射历史聊天记录中写死的旧路径）
  private static let formerSlug = ["agent", "desk"].joined(separator: "-")
  /// 改名后的本项目名
  private static let currentProjectSlug = "haiyin"
  /// 文稿根下保留的非项目顶层目录
  private static let keepAtDocsRoot: Set<String> = [
    "config", "projects", "groups", "worktrees", "chats-export", "inbox", "global", "海印助手",
  ]

  /// 原路径存在就直接返回；不存在时按历史目录变迁推导候选新路径，返回第一个存在的文件，否则返回原路径。
  public static func resolve(
    _ rawPath: String,
    baseDir: String = HaiyinPaths.base,
    documentsDir: String = HaiyinPaths.documentsDir
  ) -> String {
    let expanded = HaiyinPaths.normalizePath(rawPath)
    guard !expanded.isEmpty else { return rawPath }
    let fm = FileManager.default
    if fm.fileExists(atPath: expanded) { return expanded }

    let base = HaiyinPaths.normalizePath(baseDir)
    let docs = HaiyinPaths.normalizePath(documentsDir)
    let home = HaiyinPaths.normalizePath(HaiyinPaths.home)
    let formerBase = home + "/." + formerSlug
    let formerDocs = home + "/Documents/" + formerSlug
    let config = docs + "/config"
    let rules = config + "/rules"
    let cards = config + "/cards"
    let projects = docs + "/projects"

    var candidates: [String] = []
    func add(_ p: String) {
      if !candidates.contains(p) { candidates.append(p) }
    }

    func projectCandidates(_ name: String) -> [String] {
      name == formerSlug ? [currentProjectSlug, name] : [name]
    }

    func collectDocsCandidates(rel: String) {
      let cleanRel = rel.hasPrefix("/") ? String(rel.dropFirst()) : rel
      guard !cleanRel.isEmpty else { return }
      let parts = cleanRel.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
      guard let first = parts.first else { return }
      let tail = parts.dropFirst().joined(separator: "/")

      // 1. projects/<formerSlug>/... → projects/haiyin/...
      if first == "projects", parts.count >= 2, parts[1] == formerSlug {
        let rest = parts.dropFirst(2).joined(separator: "/")
        add(projects + "/" + currentProjectSlug + (rest.isEmpty ? "" : "/" + rest))
        return
      }

      // 2. worktrees/<formerSlug>/... → worktrees/haiyin/...
      if first == "worktrees", parts.count >= 2, parts[1] == formerSlug {
        let rest = parts.dropFirst(2).joined(separator: "/")
        add(docs + "/worktrees/" + currentProjectSlug + (rest.isEmpty ? "" : "/" + rest))
        return
      }

      // 3. 外层 shots/... → projects/<项目>/shots/... 或 projects/haiyin/shots/... 或 projects/misc/shots/...
      if first == "shots" {
        if parts.count >= 2 {
          let second = parts[1]
          let rest = parts.dropFirst(2).joined(separator: "/")
          if second == HaiyinPaths.miscProject {
            add(projects + "/\(HaiyinPaths.miscProject)/shots" + (rest.isEmpty ? "" : "/" + rest))
          } else {
            for proj in projectCandidates(second) {
              add(projects + "/" + proj + "/shots" + (rest.isEmpty ? "" : "/" + rest))
            }
            // 平铺任务截图（如 shots/T27/...）→ projects/haiyin/shots/...
            add(projects + "/" + currentProjectSlug + "/shots/" + tail)
          }
        }
        return
      }

      // 4. 外层 dm/<rest> → projects/<项目>/chats/dm-archive/<rest>
      if first == "dm", !tail.isEmpty {
        let projectDirs = ((try? fm.contentsOfDirectory(atPath: projects)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
        for p in projectDirs {
          add(projects + "/" + p + "/chats/dm-archive/" + tail)
        }
        add(projects + "/\(HaiyinPaths.miscProject)/chats/dm-archive/" + tail)
        return
      }

      // 5. 顶层项目目录 <项目>/... → projects/<项目>/...（旧项目名优先映射到 haiyin）
      if !first.hasPrefix("."), !keepAtDocsRoot.contains(first) {
        for proj in projectCandidates(first) {
          add(projects + "/" + proj + (tail.isEmpty ? "" : "/" + tail))
        }
      }
    }

    func collectBaseCandidates(rel: String) {
      let cleanRel = rel.hasPrefix("/") ? String(rel.dropFirst()) : rel
      guard !cleanRel.isEmpty else { return }
      add(base + "/" + cleanRel)
      if ["BRAIN.md", "WORKER.md", "QA.md"].contains(cleanRel) {
        add(rules + "/" + cleanRel)
      } else if cleanRel == "rules" {
        add(rules)
      } else if cleanRel.hasPrefix("rules/") {
        add(rules + "/" + String(cleanRel.dropFirst("rules/".count)))
      } else if cleanRel == "skills" {
        add(cards)
      } else if cleanRel.hasPrefix("skills/") {
        add(cards + "/" + String(cleanRel.dropFirst("skills/".count)))
      } else if cleanRel == "skill-links.json" {
        add(config + "/skills.json")
      } else if cleanRel == "presets.json" {
        add(config + "/presets.json")
      } else if cleanRel.hasPrefix("chats/dm/") {
        collectDocsCandidates(rel: "dm/" + String(cleanRel.dropFirst("chats/dm/".count)))
      } else if cleanRel.hasPrefix("chats/") {
        let rest = String(cleanRel.dropFirst("chats/".count))
        let parts = rest.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        if parts.count >= 2 {
          let room = parts[0]
          let sub = parts.dropFirst().joined(separator: "/")
          for proj in projectCandidates(room) {
            add(projects + "/" + proj + "/chats/" + sub)
          }
          add(docs + "/groups/" + room + "/" + sub)
        }
      }
    }

    // A. 系统目录（当前 base 或改名前的旧系统目录）下的历史路径
    for prefix in [base, formerBase] {
      if expanded.hasPrefix(prefix + "/") {
        collectBaseCandidates(rel: String(expanded.dropFirst(prefix.count + 1)))
      }
    }

    // B. ~/Documents/海印/... 下的历史项目/截图/私聊路径
    if expanded.hasPrefix(docs + "/") {
      collectDocsCandidates(rel: String(expanded.dropFirst(docs.count + 1)))
    }

    // C. 更早的旧文稿目录下的历史路径
    if expanded.hasPrefix(formerDocs + "/") {
      let rel = String(expanded.dropFirst(formerDocs.count + 1))
      add(docs + "/" + rel)
      collectDocsCandidates(rel: rel)
    }

    return candidates.first { fm.fileExists(atPath: $0) } ?? expanded
  }

  /// 解析聊天记录 `file` 字段里记录的长文相对或绝对路径（含改名前与目录整理前的旧写法）。
  public static func resolveBodyFile(
    _ rel: String,
    baseDir: String = HaiyinPaths.base,
    documentsDir: String = HaiyinPaths.documentsDir
  ) -> String {
    if rel.hasPrefix("/") || rel.hasPrefix("~/") {
      return resolve(rel, baseDir: baseDir, documentsDir: documentsDir)
    }
    let fm = FileManager.default
    let docs = HaiyinPaths.normalizePath(documentsDir)
    let fresh = docs + "/" + rel
    if fm.fileExists(atPath: fresh) { return fresh }
    let resolvedFromDocs = resolve(fresh, baseDir: baseDir, documentsDir: documentsDir)
    if fm.fileExists(atPath: resolvedFromDocs) { return resolvedFromDocs }
    if rel.hasPrefix("chats/") {
      let fromBase = resolve(HaiyinPaths.normalizePath(baseDir) + "/" + rel, baseDir: baseDir, documentsDir: documentsDir)
      if fm.fileExists(atPath: fromBase) { return fromBase }
    }
    return fresh
  }
}
