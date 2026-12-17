import Foundation

/// 某个目录所在的 git 仓库位置：主仓库根目录、项目名，以及它是不是副本（git worktree）
public struct RepoLocation: Codable, Hashable, Sendable {
  /// 主仓库（主文件夹）根目录
  public var mainRoot: String
  /// 项目名：主仓库文件夹名（App 再按已配置工作区换成工作区名）
  public var project: String
  /// 当前所在的副本根目录（在主文件夹里时等于 mainRoot）
  public var worktreeRoot: String
  /// 是否在副本里（而不是主文件夹）
  public var isLinkedWorktree: Bool
  /// 当前分支短名（分离 HEAD 时为 nil）
  public var branch: String?
  /// 从副本文件夹名 / 分支解析出的任务编号（如 T8）
  public var task: String?

  /// 行内标签：「T8 · claude/T8」，没有任务号时只给分支
  public var label: String {
    WorktreeManager.label(task: task, branch: branch, fallbackPath: worktreeRoot)
  }
}

/// `git worktree list` 里的一项（主文件夹或副本）
public struct WorktreeInfo: Codable, Hashable, Sendable, Identifiable {
  public var path: String
  public var head: String?
  /// 分支短名（分离 HEAD 时为 nil）
  public var branch: String?
  public var isMain: Bool
  public var detached: Bool
  public var locked: Bool
  public var prunable: Bool
  /// 副本目录还在不在硬盘上
  public var exists: Bool
  /// 任务编号（如 T8），从文件夹名 `<任务>-<工具>` 或分支 `<工具>/<任务>` 解析
  public var task: String?
  /// 工具名（claude / codex / agy），从文件夹名或分支解析
  public var tool: String?
  /// 拿来判断「已合并」的主分支
  public var baseBranch: String
  /// 分支已合进主分支（且分支上确实有过自己的提交）
  public var merged: Bool
  /// 分支上有没有自己的提交（读分支 reflog；读不到为 nil）。刚建好还没提交过时为 false，不算「已合并」
  public var hasOwnCommits: Bool?
  /// 未提交的改动条数（`git status --porcelain` 行数）；没查状态时为 0
  public var dirtyCount: Int

  public var id: String { path }
  public var clean: Bool { dirtyCount == 0 }
  /// 显示用：「T8 · claude/T8」
  public var label: String {
    if isMain { return "主文件夹 · " + (branch ?? "分离 HEAD") }
    return WorktreeManager.label(task: task, branch: branch, fallbackPath: path)
  }
}

/// `ensureWorktree` 的计划 / 结果
public struct WorktreePlan: Codable, Hashable, Sendable {
  public enum Action: String, Codable, Sendable {
    /// 副本目录已存在，直接复用
    case reuse
    /// 该分支已经在别的副本目录里打开着，直接复用那个目录
    case reuseOtherPath
    /// 分支已存在但没有副本目录：`git worktree add <路径> <分支>`
    case attachBranch
    /// 全新：`git worktree add -b <分支> <路径> <主分支>`
    case createBranch
  }
  public var mainRoot: String
  public var project: String
  public var task: String
  public var tool: String
  public var path: String
  public var branch: String
  public var baseBranch: String
  public var action: Action

  /// 给人看的一句话
  public var summary: String {
    switch action {
    case .reuse: return "复用已有副本 \(HaiyinPaths.pretty(path))（分支 \(branch)）"
    case .reuseOtherPath: return "分支 \(branch) 已在副本 \(HaiyinPaths.pretty(path)) 里，直接复用"
    case .attachBranch: return "新建副本 \(HaiyinPaths.pretty(path))，接上已有分支 \(branch)"
    case .createBranch: return "新建副本 \(HaiyinPaths.pretty(path))，从 \(baseBranch) 切出新分支 \(branch)"
    }
  }
}

/// 副本（git worktree）共用底座：App 新建会话、工作区页、侧栏归组和 `haiyin start` 都走这里。
/// 只调用本机 `git` 命令和读仓库里的小文件，不联网、不碰其他配置。
public enum WorktreeManager {

  // MARK: - 路径与命名

  /// 新副本统一存放根目录 `~/Documents/海印/worktrees`（`HAIYIN_WORKTREES_ROOT` 可覆写，供隔离自测）。
  /// 旧根 `~/.haiyin/worktrees` 里的副本照样能列、能归组、能删（都走 `git worktree list` 与主仓库反查，不靠路径前缀）
  public static var rootDir: String { HaiyinPaths.worktreesDir }

  /// 规范副本路径：`<根>/<项目>/<任务>-<工具>`
  public static func worktreePath(project: String, task: String, tool: String) -> String {
    rootDir + "/" + project + "/" + task + "-" + tool
  }

  /// 默认分支名：`<工具>/<任务>`
  public static func branchName(task: String, tool: String) -> String {
    tool + "/" + task
  }

  /// 任务编号只允许字母、数字、`-`、`_`、`.`（不能以 `-` 或 `.` 开头），免得拼出奇怪的路径或分支
  public static func validateTask(_ raw: String) throws -> String {
    let task = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !task.isEmpty else {
      throw HaiyinError.invalidArgument("请填任务编号（如 T9）")
    }
    let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")
    guard task.unicodeScalars.allSatisfy({ allowed.contains($0) }),
          !task.hasPrefix("-"), !task.hasPrefix("."), !task.contains(".."), task.count <= 40 else {
      throw HaiyinError.invalidArgument("任务编号「\(task)」不合规：只能用英文字母、数字、-、_、.（如 T9、T11b）")
    }
    return task
  }

  static let knownTools = ["claude", "codex", "agy", "opencode"]

  /// 从副本文件夹名 `<任务>-<工具>` 或分支 `<工具>/<任务>` 解析任务编号与工具
  public static func parseTask(folder: String?, branch: String?) -> (task: String?, tool: String?) {
    if let folder {
      for t in knownTools {
        let suffix = "-" + t
        if folder.lowercased().hasSuffix(suffix), folder.count > suffix.count {
          return (String(folder.dropLast(suffix.count)), t)
        }
      }
    }
    if let branch, let slash = branch.firstIndex(of: "/") {
      let head = String(branch[..<slash]).lowercased()
      let tail = String(branch[branch.index(after: slash)...])
      if knownTools.contains(head), !tail.isEmpty { return (tail, head) }
    }
    return (nil, nil)
  }

  static func label(task: String?, branch: String?, fallbackPath: String) -> String {
    switch (task, branch) {
    case let (t?, b?): return "\(t) · \(b)"
    case let (t?, nil): return "\(t) · 分离 HEAD"
    case let (nil, b?): return b
    default: return URL(fileURLWithPath: fallbackPath).lastPathComponent
    }
  }

  /// 比较路径用：展开 ~、去掉 `..`、解开软链接（/tmp 与 /private/tmp 视为同一处）
  public static func normalize(_ path: String) -> String {
    let expanded = (HaiyinPaths.expand(path) as NSString).standardizingPath
    return (expanded as NSString).resolvingSymlinksInPath
  }

  // MARK: - 反查主仓库

  private final class Cache: @unchecked Sendable {
    private let lock = NSLock()
    private var mainRoots: [String: String] = [:]
    func get(_ key: String) -> String? { lock.withLock { mainRoots[key] } }
    func set(_ key: String, _ value: String) { lock.withLock { mainRoots[key] = value } }
  }
  private static let cache = Cache()

  /// 给定任意目录（可以是副本或其子目录），反查主仓库根目录与项目名。不是 git 仓库返回 nil。
  /// 先只读文件往上找 `.git`（非 git 目录零子进程），是副本时用 `git rev-parse --git-common-dir` 反查主仓库（结果缓存）。
  public static func resolveMainRepo(for path: String) -> RepoLocation? {
    guard !path.isEmpty else { return nil }
    let fm = FileManager.default
    var dir = (HaiyinPaths.expand(path) as NSString).standardizingPath
    var isDir: ObjCBool = false
    // 往上找最近的 `.git`（目录 = 主文件夹；文件 = 副本）
    var gitEntry: String?
    var entryIsDir = false
    while true {
      let candidate = dir + "/.git"
      if fm.fileExists(atPath: candidate, isDirectory: &isDir) {
        gitEntry = candidate
        entryIsDir = isDir.boolValue
        break
      }
      let parent = (dir as NSString).deletingLastPathComponent
      if parent == dir || parent.isEmpty { break }
      dir = parent
    }
    guard let gitEntry else { return nil }
    let worktreeRoot = dir

    let mainRoot: String
    let gitDir: String
    if entryIsDir {
      mainRoot = worktreeRoot
      gitDir = gitEntry
    } else {
      guard let gd = readGitDirPointer(gitEntry, relativeTo: worktreeRoot) else { return nil }
      gitDir = gd
      if let cached = cache.get(worktreeRoot) {
        mainRoot = cached
      } else if let resolved = commonDirViaFile(gitDir) ?? commonDirViaGit(worktreeRoot) {
        // 优先直接读 gitdir/commondir 纯文件，避免启动时为每个副本起 git 子进程
        mainRoot = resolved
        cache.set(worktreeRoot, resolved)
      } else {
        return nil
      }
    }

    let branch = readHeadBranch(gitDir: gitDir)
    let parsed = parseTask(folder: entryIsDir ? nil : URL(fileURLWithPath: worktreeRoot).lastPathComponent, branch: entryIsDir ? nil : branch)
    return RepoLocation(
      mainRoot: mainRoot,
      project: URL(fileURLWithPath: mainRoot).lastPathComponent,
      worktreeRoot: worktreeRoot,
      isLinkedWorktree: !entryIsDir,
      branch: branch,
      task: parsed.task
    )
  }

  /// 副本根目录下的 `.git` 文件形如 `gitdir: /主仓库/.git/worktrees/<名字>`
  private static func readGitDirPointer(_ file: String, relativeTo base: String) -> String? {
    guard let text = try? String(contentsOfFile: file, encoding: .utf8) else { return nil }
    for line in text.split(whereSeparator: \.isNewline) {
      let s = line.trimmingCharacters(in: .whitespaces)
      guard s.hasPrefix("gitdir:") else { continue }
      let raw = s.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
      guard !raw.isEmpty else { return nil }
      if raw.hasPrefix("/") { return (raw as NSString).standardizingPath }
      return ((base as NSString).appendingPathComponent(raw) as NSString).standardizingPath
    }
    return nil
  }

  private static func commonDirViaGit(_ worktreeRoot: String) -> String? {
    guard let out = try? runGit(["rev-parse", "--path-format=absolute", "--git-common-dir"], in: worktreeRoot, timeout: 5),
          out.status == 0 else { return nil }
    let common = out.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    return mainRoot(fromCommonDir: common)
  }

  private static func commonDirViaFile(_ gitDir: String) -> String? {
    guard let text = try? String(contentsOfFile: gitDir + "/commondir", encoding: .utf8) else { return nil }
    let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !raw.isEmpty else { return nil }
    let common = raw.hasPrefix("/") ? raw : (gitDir as NSString).appendingPathComponent(raw)
    return mainRoot(fromCommonDir: (common as NSString).standardizingPath)
  }

  private static func mainRoot(fromCommonDir common: String) -> String? {
    guard !common.isEmpty else { return nil }
    let url = URL(fileURLWithPath: common)
    // 普通仓库的公共目录是 `<主仓库>/.git`；裸仓库没有主文件夹，不处理
    guard url.lastPathComponent == ".git" else { return nil }
    return url.deletingLastPathComponent().path
  }

  private static func readHeadBranch(gitDir: String) -> String? {
    guard let text = try? String(contentsOfFile: gitDir + "/HEAD", encoding: .utf8) else { return nil }
    let s = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard s.hasPrefix("ref:") else { return nil }
    let ref = s.dropFirst(4).trimmingCharacters(in: .whitespaces)
    let prefix = "refs/heads/"
    return ref.hasPrefix(prefix) ? String(ref.dropFirst(prefix.count)) : ref
  }

  // MARK: - 主分支

  /// 主分支：优先 main，其次 master，再看 origin/HEAD，最后用主文件夹当前分支
  public static func defaultBaseBranch(repoPath: String) -> String {
    for b in ["main", "master"] where branchExists(b, repoPath: repoPath) { return b }
    if let out = try? runGit(["symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD"], in: repoPath, timeout: 5),
       out.status == 0 {
      let s = out.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
      if let slash = s.firstIndex(of: "/") {
        let name = String(s[s.index(after: slash)...])
        if !name.isEmpty, branchExists(name, repoPath: repoPath) { return name }
      }
    }
    if let out = try? runGit(["symbolic-ref", "--quiet", "--short", "HEAD"], in: repoPath, timeout: 5), out.status == 0 {
      let s = out.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
      if !s.isEmpty { return s }
    }
    return "main"
  }

  public static func branchExists(_ branch: String, repoPath: String) -> Bool {
    guard let out = try? runGit(["show-ref", "--verify", "--quiet", "refs/heads/" + branch], in: repoPath, timeout: 5) else {
      return false
    }
    return out.status == 0
  }

  // MARK: - 列副本

  /// 列出主文件夹与全部副本（第一项是主文件夹）。`includeStatus` 为 true 时再逐个查「已合并」「有没有改动」。
  public static func listWorktrees(repoPath: String, baseBranch: String? = nil, includeStatus: Bool = true) throws -> [WorktreeInfo] {
    let main = resolveMainRepo(for: repoPath)?.mainRoot ?? HaiyinPaths.expand(repoPath)
    let out = try runGit(["worktree", "list", "--porcelain"], in: main, timeout: 10)
    guard out.status == 0 else {
      throw HaiyinError.invalidArgument("读不到副本列表（\(HaiyinPaths.pretty(main)) 不是 git 仓库？）：\(out.stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
    }
    let base = baseBranch ?? defaultBaseBranch(repoPath: main)
    let mainNorm = normalize(main)
    var items = parsePorcelain(out.stdout, mainNorm: mainNorm, base: base)
    if includeStatus {
      for i in items.indices {
        fillStatus(&items[i], repoPath: main)
      }
    }
    return items
  }

  /// 解析 `git worktree list --porcelain`（每项以空行分隔）
  static func parsePorcelain(_ text: String, mainNorm: String, base: String) -> [WorktreeInfo] {
    var items: [WorktreeInfo] = []
    let blocks = text.components(separatedBy: "\n\n")
    for (index, block) in blocks.enumerated() {
      var path: String?
      var head: String?
      var branch: String?
      var detached = false
      var locked = false
      var prunable = false
      var bare = false
      for line in block.split(separator: "\n", omittingEmptySubsequences: true) {
        let s = String(line)
        if s.hasPrefix("worktree ") { path = String(s.dropFirst("worktree ".count)) }
        else if s.hasPrefix("HEAD ") { head = String(s.dropFirst("HEAD ".count)) }
        else if s.hasPrefix("branch ") {
          let ref = String(s.dropFirst("branch ".count))
          branch = ref.hasPrefix("refs/heads/") ? String(ref.dropFirst("refs/heads/".count)) : ref
        }
        else if s == "detached" { detached = true }
        else if s == "bare" { bare = true }
        else if s == "locked" || s.hasPrefix("locked ") { locked = true }
        else if s == "prunable" || s.hasPrefix("prunable ") { prunable = true }
      }
      guard let path, !bare else { continue }
      let isMain = index == 0 || normalize(path) == mainNorm
      let parsed = isMain ? (task: nil, tool: nil) : parseTask(folder: URL(fileURLWithPath: path).lastPathComponent, branch: branch)
      items.append(WorktreeInfo(
        path: path,
        head: head,
        branch: branch,
        isMain: isMain,
        detached: detached,
        locked: locked,
        prunable: prunable,
        exists: FileManager.default.fileExists(atPath: path),
        task: parsed.task,
        tool: parsed.tool,
        baseBranch: base,
        merged: false,
        hasOwnCommits: nil,
        dirtyCount: 0
      ))
    }
    return items
  }

  private static func fillStatus(_ item: inout WorktreeInfo, repoPath: String) {
    if item.exists, let st = try? runGit(["status", "--porcelain"], in: item.path, timeout: 10), st.status == 0 {
      item.dirtyCount = st.stdout.split(separator: "\n", omittingEmptySubsequences: true).count
    }
    guard !item.isMain else { return }
    let tip = item.branch.map { "refs/heads/" + $0 } ?? item.head
    guard let tip else { return }
    if let branch = item.branch {
      item.hasOwnCommits = hasOwnCommits(branch: branch, repoPath: repoPath)
    }
    guard item.branch != item.baseBranch, item.hasOwnCommits != false,
          let anc = try? runGit(["merge-base", "--is-ancestor", tip, "refs/heads/" + item.baseBranch], in: repoPath, timeout: 10) else {
      return
    }
    item.merged = anc.status == 0
  }

  /// 读分支 reflog：最早一条是建分支时的提交，分支尖端还停在那里就说明还没提交过
  private static func hasOwnCommits(branch: String, repoPath: String) -> Bool? {
    guard let log = try? runGit(["reflog", "show", "--format=%H", "refs/heads/" + branch, "--"], in: repoPath, timeout: 10),
          log.status == 0 else { return nil }
    let hashes = log.stdout.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
    guard let newest = hashes.first, let oldest = hashes.last else { return nil }
    return newest != oldest
  }

  // MARK: - 建 / 复用副本

  /// 只算不建：副本放哪、分支叫什么、要复用还是新建（`--dry-run` 与界面预览用）
  public static func planWorktree(repoPath: String, project: String? = nil, task rawTask: String, tool: String, baseBranch: String? = nil) throws -> WorktreePlan {
    let task = try validateTask(rawTask)
    let toolName = tool.lowercased()
    guard let loc = resolveMainRepo(for: repoPath) else {
      throw HaiyinError.invalidArgument("\(HaiyinPaths.pretty(HaiyinPaths.expand(repoPath))) 不是 git 仓库，开不了副本")
    }
    let main = loc.mainRoot
    let proj = (project?.isEmpty == false) ? project! : loc.project
    let path = worktreePath(project: proj, task: task, tool: toolName)
    let branch = branchName(task: task, tool: toolName)
    let base = baseBranch ?? defaultBaseBranch(repoPath: main)
    let existing = try listWorktrees(repoPath: main, baseBranch: base, includeStatus: false)
    let pathNorm = normalize(path)

    func plan(_ p: String, _ b: String, _ action: WorktreePlan.Action) -> WorktreePlan {
      WorktreePlan(mainRoot: main, project: proj, task: task, tool: toolName, path: p, branch: b, baseBranch: base, action: action)
    }

    if let hit = existing.first(where: { normalize($0.path) == pathNorm }) {
      guard hit.exists else {
        throw HaiyinError.invalidArgument("副本登记还在但目录 \(HaiyinPaths.pretty(path)) 已不见了，请先在主仓库运行 git worktree prune")
      }
      return plan(hit.path, hit.branch ?? branch, .reuse)
    }
    if FileManager.default.fileExists(atPath: path) {
      throw HaiyinError.invalidArgument("\(HaiyinPaths.pretty(path)) 已存在，但不是这个仓库的副本，不敢动它，请先看看里面是什么")
    }
    if let other = existing.first(where: { $0.branch == branch }) {
      guard other.exists else {
        throw HaiyinError.invalidArgument("分支 \(branch) 登记在副本 \(HaiyinPaths.pretty(other.path))，但那个目录已不见了，请先在主仓库运行 git worktree prune")
      }
      if other.isMain {
        throw HaiyinError.invalidArgument("分支 \(branch) 正在主文件夹里打开着，git 不允许同一分支开两处；请先把主文件夹切回 \(base) 再开副本")
      }
      return plan(other.path, branch, .reuseOtherPath)
    }
    if branchExists(branch, repoPath: main) {
      return plan(path, branch, .attachBranch)
    }
    guard branchExists(base, repoPath: main) else {
      throw HaiyinError.invalidArgument("主仓库里没有主分支 \(base)，没法从它切出 \(branch)")
    }
    return plan(path, branch, .createBranch)
  }

  /// 有则复用、无则新建副本，返回最终计划（`action` 说明这次是复用还是新建）
  @discardableResult
  public static func ensureWorktree(repoPath: String, project: String? = nil, task: String, tool: String, baseBranch: String? = nil) throws -> WorktreePlan {
    let p = try planWorktree(repoPath: repoPath, project: project, task: task, tool: tool, baseBranch: baseBranch)
    let args: [String]
    switch p.action {
    case .reuse, .reuseOtherPath:
      return p
    case .attachBranch:
      args = ["worktree", "add", p.path, p.branch]
    case .createBranch:
      args = ["worktree", "add", "-b", p.branch, p.path, p.baseBranch]
    }
    try HaiyinPaths.ensureDir((p.path as NSString).deletingLastPathComponent)
    let out = try runGit(args, in: p.mainRoot, timeout: 120)
    guard out.status == 0 else {
      let err = out.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
      throw HaiyinError.invalidArgument("建副本失败（git worktree add）：\(err.isEmpty ? "退出码 \(out.status)" : err)")
    }
    return p
  }

  // MARK: - 删副本

  /// 删副本（只删副本目录，不删分支）。默认有未提交改动就拒绝；主文件夹绝不删。
  public static func removeWorktree(repoPath: String, worktreePath: String, force: Bool = false) throws {
    let main = resolveMainRepo(for: repoPath)?.mainRoot ?? HaiyinPaths.expand(repoPath)
    let target = normalize(worktreePath)
    let list = try listWorktrees(repoPath: main, includeStatus: false)
    guard let hit = list.first(where: { normalize($0.path) == target }) else {
      throw HaiyinError.invalidArgument("\(HaiyinPaths.pretty(worktreePath)) 不是这个仓库的副本，没有删")
    }
    guard !hit.isMain else {
      throw HaiyinError.invalidArgument("这是主文件夹，不能当副本删")
    }
    if hit.exists && !force {
      let st = try runGit(["status", "--porcelain"], in: hit.path, timeout: 10)
      guard st.status == 0 else {
        throw HaiyinError.invalidArgument("查不了副本 \(HaiyinPaths.pretty(hit.path)) 的改动状态，先不删：\(st.stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
      }
      let dirty = st.stdout.split(separator: "\n", omittingEmptySubsequences: true).count
      if dirty > 0 {
        throw HaiyinError.invalidArgument("副本 \(HaiyinPaths.pretty(hit.path)) 还有 \(dirty) 处没提交的改动，不能删。请让工人先提交（或确认不要了再手动处理）")
      }
    }
    if hit.locked && !force {
      throw HaiyinError.invalidArgument("副本 \(HaiyinPaths.pretty(hit.path)) 被锁住了（git worktree lock），没有删")
    }
    var args = ["worktree", "remove"]
    if force { args.append("--force") }
    args.append(hit.path)
    let out = try runGit(args, in: main, timeout: 60)
    guard out.status == 0 else {
      let err = out.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
      throw HaiyinError.invalidArgument("删副本失败：\(err.isEmpty ? "退出码 \(out.status)" : err)")
    }
  }

  // MARK: - git 执行器

  public struct GitOutput: Sendable {
    public var status: Int32
    public var stdout: String
    public var stderr: String
  }

  /// 在指定目录跑一条 git 命令（不弹密码框、不走分页器），超时自动结束
  public static func runGit(_ args: [String], in dir: String, timeout: TimeInterval = 30) throws -> GitOutput {
    let process = Process()
    let gitPath = "/usr/bin/git"
    if FileManager.default.isExecutableFile(atPath: gitPath) {
      process.executableURL = URL(fileURLWithPath: gitPath)
      process.arguments = ["-C", dir] + args
    } else {
      process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
      process.arguments = ["git", "-C", dir] + args
    }
    var env = ProcessInfo.processInfo.environment
    env["GIT_TERMINAL_PROMPT"] = "0"
    env["GIT_PAGER"] = "cat"
    process.environment = env
    let outPipe = Pipe()
    let errPipe = Pipe()
    process.standardOutput = outPipe
    process.standardError = errPipe
    process.standardInput = FileHandle.nullDevice
    try process.run()

    let timer = DispatchWorkItem { if process.isRunning { process.terminate() } }
    DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
    let errBox = DataBox()
    let group = DispatchGroup()
    group.enter()
    DispatchQueue.global().async {
      errBox.set(errPipe.fileHandleForReading.readDataToEndOfFile())
      group.leave()
    }
    let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
    group.wait()
    process.waitUntilExit()
    timer.cancel()
    return GitOutput(
      status: process.terminationStatus,
      stdout: String(decoding: outData, as: UTF8.self),
      stderr: String(decoding: errBox.get(), as: UTF8.self)
    )
  }

  private final class DataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = Data()
    func get() -> Data { lock.withLock { value } }
    func set(_ v: Data) { lock.withLock { value = v } }
  }
}
