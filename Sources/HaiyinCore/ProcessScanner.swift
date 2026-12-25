import Darwin
import Foundation

/// 单个挂在终端 tty 上的进程快照（通过 Darwin sysctl + libproc 直接读取，不调用 ps 命令）。
public struct RunningProcess: Hashable, Sendable {
  public var pid: Int32
  public var ppid: Int32
  public var ttyDev: dev_t
  public var executablePath: String
  public var commandLine: String
  public var cwd: String?
  public var tool: AITool
  /// 进程环境变量 ITERM_SESSION_ID 里的分屏 ID（iTerm unique ID）；认「进程在哪个分屏」以它为准
  public var itermSessionId: String?

  public init(
    pid: Int32,
    ppid: Int32,
    ttyDev: dev_t,
    executablePath: String,
    commandLine: String,
    cwd: String?,
    tool: AITool,
    itermSessionId: String? = nil
  ) {
    self.pid = pid
    self.ppid = ppid
    self.ttyDev = ttyDev
    self.executablePath = executablePath
    self.commandLine = commandLine
    self.cwd = cwd
    self.tool = tool
    self.itermSessionId = itermSessionId
  }
}

/// 纯系统接口进程扫描器：按 tty 设备号找出每个 iTerm2 分屏里正在运行的 AI CLI 进程。
public enum ProcessScanner {

  /// 收件箱可能由后台监视器（`haiyin watch --inbox` 或 `haiyin mq wait/watch --for`）启动，不限于有终端的进程。
  public static func watchedInboxes() -> Set<String> {
    var names = Set<String>()
    for kp in allKernelProcs() {
      let pid = kp.kp_proc.p_pid
      guard pid > 0, Int32(kp.kp_proc.p_stat) != SZOMB,
            pidPath(pid).hasSuffix("/haiyin") else { continue }
      let args = pidArgsAndEnv(pid).args
      if let name = watchedInbox(arguments: args) {
        names.insert(name)
      }
      names.formUnion(watchedMQTargets(arguments: args))
    }
    return names
  }

  /// 识别 `haiyin mq wait --for a,b` 与 `haiyin mq watch --for a,b` 正在监听的目标集合。
  static func watchedMQTargets(arguments: [String]) -> Set<String> {
    var args = arguments.dropFirst().makeIterator()
    guard args.next() == "mq" else { return [] }
    guard let sub = args.next(), sub == "wait" || sub == "watch" else { return [] }
    var targets = Set<String>()
    while let arg = args.next(), arg != "--" {
      switch arg {
      case "--consumer", "--topic", "--timeout", "--batch-ms", "--lease", "--interval":
        _ = args.next()
      case "--for":
        if let raw = args.next() {
          for piece in raw.split(separator: ",") {
            let trimmed = piece.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { targets.insert(trimmed) }
          }
        }
      default:
        break
      }
    }
    return targets
  }

  /// 按 watch 的参数规则取值，避免把 say 正文或其他选项里的文字认成收件箱。
  static func watchedInbox(arguments: [String]) -> String? {
    var args = arguments.dropFirst().makeIterator()
    guard args.next() == "watch" else { return nil }
    var inbox: String?
    while let arg = args.next(), arg != "--" {
      switch arg {
      case "--interval", "--agents": _ = args.next()
      case "--inbox":
        if let value = args.next() { inbox = value.trimmingCharacters(in: .whitespaces) }
      default: break
      }
    }
    return inbox
  }

  /// 不调 ps、不拉起 App，直接从内核进程表判断 iTerm2 是否正在运行
  public static func isITermRunning() -> Bool {
    for kp in allKernelProcs() {
      let pid = kp.kp_proc.p_pid
      guard pid > 0 else { continue }
      let path = pidPath(pid)
      if path.hasSuffix("/iTerm2") || path == "iTerm2" {
        return true
      }
    }
    return false
  }

  /// 获取某组 tty 路径对应的 AI 进程映射（key: tty 路径，如 "/dev/ttys011"）
  public static func aiProcessesByTTY(_ ttys: [String]) -> [String: RunningProcess] {
    aiProcessCandidatesByTTY(ttys, in: allKernelProcs()).compactMapValues { pickPrimaryAIProcess($0) }
  }

  /// 不调 AppleScript、只读内核进程表，按进程环境变量 `ITERM_SESSION_ID` 找出运行中的 AI 主进程（供启动首屏极速预览）
  public static func liveAIProcessesBySessionId() -> [String: RunningProcess] {
    liveAIProcessesBySessionId(in: allKernelProcs(), preferredTTYBySessionId: [:])
  }

  private static func liveAIProcessesBySessionId(
    in processes: [kinfo_proc],
    preferredTTYBySessionId: [String: dev_t],
    onlySessionIds: Set<String>? = nil
  ) -> [String: RunningProcess] {
    var candidates: [String: [RunningProcess]] = [:]
    for kp in processes {
      let pid = kp.kp_proc.p_pid
      guard pid > 0, Int32(kp.kp_proc.p_stat) != SZOMB else { continue }
      let tdev = kp.kp_eproc.e_tdev
      if onlySessionIds == nil && (tdev == -1 || tdev == 0) { continue }
      let exe = pidPath(pid)
      let comm = procComm(kp)
      let argsEnv = pidArgsAndEnv(pid)
      let tool = detectTool(executablePath: exe, args: argsEnv.args, comm: comm)
      guard tool != .unknown, let sid = itermSessionId(fromEnv: argsEnv.env), !sid.isEmpty else { continue }
      if let onlySessionIds, !onlySessionIds.contains(sid) { continue }
      let cmd = argsEnv.args.joined(separator: " ")
      let proc = RunningProcess(
        pid: pid,
        ppid: kp.kp_eproc.e_ppid,
        ttyDev: tdev,
        executablePath: exe,
        commandLine: cmd,
        cwd: pidCwd(pid),
        tool: tool,
        itermSessionId: sid
      )
      candidates[sid, default: []].append(proc)
    }
    var out: [String: RunningProcess] = [:]
    for (sid, list) in candidates {
      if let primary = pickPrimaryAIProcess(list, preferredTTY: preferredTTYBySessionId[sid]) {
        out[sid] = primary
      }
    }
    return out
  }

  private static func ttyDevice(_ tty: String) -> dev_t? {
    var st = stat()
    guard !tty.isEmpty, stat(tty, &st) == 0, (st.st_mode & S_IFMT) == S_IFCHR, st.st_rdev != 0 else {
      return nil
    }
    return st.st_rdev
  }

  private static func aiProcessCandidatesByTTY(_ ttys: [String], in processes: [kinfo_proc]) -> [String: [RunningProcess]] {
    var devToTTY: [dev_t: String] = [:]
    for tty in ttys {
      if let dev = ttyDevice(tty) { devToTTY[dev] = tty }
    }
    guard !devToTTY.isEmpty else { return [:] }

    var candidates: [String: [RunningProcess]] = [:]
    for kp in processes {
      let tdev = kp.kp_eproc.e_tdev
      guard let tty = devToTTY[tdev] else { continue }
      let pid = kp.kp_proc.p_pid
      guard pid > 0, Int32(kp.kp_proc.p_stat) != SZOMB else { continue }
      let exe = pidPath(pid)
      let comm = procComm(kp)
      let argsEnv = pidArgsAndEnv(pid)
      let tool = detectTool(executablePath: exe, args: argsEnv.args, comm: comm)
      guard tool != .unknown else { continue }
      let cmd = argsEnv.args.joined(separator: " ")
      let cwd = pidCwd(pid)
      let proc = RunningProcess(
        pid: pid,
        ppid: kp.kp_eproc.e_ppid,
        ttyDev: tdev,
        executablePath: exe,
        commandLine: cmd,
        cwd: cwd,
        tool: tool,
        itermSessionId: itermSessionId(fromEnv: argsEnv.env)
      )
      candidates[tty, default: []].append(proc)
    }

    return candidates
  }

  struct TabTermination {
    var callerUsesTTY: Bool
    var callerHasTTY: Bool
    var roots: [RunningProcess]
    fileprivate var processes: [ProcessIdentity]

    /// 只向本次查到的 AI 及其子进程逐个发信号，不碰登录 Shell 或共用的后台服务。
    func terminate() throws {
      let deadline = DispatchTime.now() + .seconds(3)
      for process in processes where process.isRunning {
        if kill(process.pid, SIGTERM) != 0 && errno != ESRCH {
          throw HaiyinError.invalidArgument("无法向 AI 进程 \(process.pid) 发 SIGTERM：\(String(cString: strerror(errno)))")
        }
      }
      while processes.contains(where: \.isRunning), DispatchTime.now() < deadline {
        let remaining = deadline.uptimeNanoseconds - min(deadline.uptimeNanoseconds, DispatchTime.now().uptimeNanoseconds)
        Thread.sleep(forTimeInterval: min(0.05, Double(remaining) / 1_000_000_000))
      }
    }
  }

  fileprivate struct ProcessIdentity: Equatable {
    let pid: Int32
    let startedSeconds: Int
    let startedMicros: Int32

    init?(_ info: kinfo_proc) {
      let started = info.kp_proc.p_un.__p_starttime
      guard info.kp_proc.p_pid > 1, Int32(info.kp_proc.p_stat) != SZOMB, started.tv_sec > 0 else { return nil }
      pid = info.kp_proc.p_pid
      startedSeconds = started.tv_sec
      startedMicros = started.tv_usec
    }

    // PID 可能被系统重用。发信号和等待时都核对进程启动时间。
    var isRunning: Bool {
      guard let info = ProcessScanner.kernelProc(pid) else { return false }
      return ProcessIdentity(info) == self
    }
  }

  static func tabTermination(for pane: ITermPane) throws -> TabTermination {
    let snapshot = allKernelProcs()
    let byPID = Dictionary(snapshot.map { ($0.kp_proc.p_pid, $0) }, uniquingKeysWith: { first, _ in first })
    guard byPID[getpid()] != nil else {
      throw HaiyinError.invalidArgument("读不到本机进程表，已停止关闭分屏")
    }
    let device = ttyDevice(pane.tty)
    var ancestors = Set<Int32>()
    var callerDevices = Set<dev_t>()
    var pid = getpid()
    while pid > 1, let process = byPID[pid], ancestors.insert(pid).inserted {
      let tty = process.kp_eproc.e_tdev
      if tty != -1 && tty != 0 { callerDevices.insert(tty) }
      pid = process.kp_eproc.e_ppid
    }
    let ai = aiProcessCandidatesByTTY([pane.tty], in: snapshot)[pane.tty] ?? []
    guard ai.allSatisfy({ $0.itermSessionId == nil || $0.itermSessionId == pane.sessionId }) else {
      throw HaiyinError.invalidArgument("分屏与 AI 进程暂时对不上，请重新列出分屏后再试")
    }

    let aiPIDs = Set(ai.map(\.pid))
    let roots = ai.filter { process in
      var parent = process.ppid
      while parent > 1, let info = byPID[parent] {
        if aiPIDs.contains(parent) { return false }
        parent = info.kp_eproc.e_ppid
      }
      return true
    }
    let byParent = Dictionary(grouping: snapshot, by: { $0.kp_eproc.e_ppid })
    var ids: [ProcessIdentity] = []
    var queue = roots.map(\.pid)
    var index = 0
    while index < queue.count {
      let pid = queue[index]
      index += 1
      guard let info = byPID[pid], let identity = ProcessIdentity(info) else { continue }
      ids.append(identity)
      queue.append(contentsOf: (byParent[pid] ?? []).map { $0.kp_proc.p_pid })
    }

    let callerUsesTTY = device.map(callerDevices.contains) == true || queue.contains(where: ancestors.contains)
    return TabTermination(callerUsesTTY: callerUsesTTY, callerHasTTY: !callerDevices.isEmpty, roots: roots, processes: ids)
  }

  /// 找出指定 tty 上最新进程的工作目录（兜底给非 AI 分屏补全路径）
  public static func cwdForTTY(_ tty: String) -> String? {
    var st = stat()
    guard !tty.isEmpty, stat(tty, &st) == 0, st.st_rdev != 0 else { return nil }
    let tdev = st.st_rdev
    var latestPid: Int32 = 0
    for kp in allKernelProcs() where kp.kp_eproc.e_tdev == tdev {
      if kp.kp_proc.p_pid > latestPid {
        latestPid = kp.kp_proc.p_pid
      }
    }
    return latestPid > 0 ? pidCwd(latestPid) : nil
  }

  /// 一次扫完内核进程表，给每个 tty 找出最新进程的工作目录（给分屏补目录用）
  public static func cwdByTTY(_ ttys: [String]) -> [String: String] {
    var devToTTY: [dev_t: String] = [:]
    for tty in ttys where !tty.isEmpty {
      var st = stat()
      if stat(tty, &st) == 0, st.st_rdev != 0 { devToTTY[st.st_rdev] = tty }
    }
    guard !devToTTY.isEmpty else { return [:] }
    var latest: [String: Int32] = [:]
    for kp in allKernelProcs() {
      guard let tty = devToTTY[kp.kp_eproc.e_tdev] else { continue }
      let pid = kp.kp_proc.p_pid
      if pid > (latest[tty] ?? 0) { latest[tty] = pid }
    }
    var out: [String: String] = [:]
    for (tty, pid) in latest {
      if let cwd = pidCwd(pid) { out[tty] = cwd }
    }
    return out
  }

  public static func isProcessAlive(_ pid: Int32) -> Bool {
    guard pid > 0 else { return false }
    if kill(pid, 0) == 0 { return true }
    return errno == EPERM
  }

  /// 进程某个文件描述符指向的文件路径（只读 libproc；不是普通文件或拿不到就返回 nil）。
  /// agy 把自己的标准输出（fd 1）接到 `~/.gemini/antigravity-cli/log/cli-<启动时间>.log`，据此认出它的当前会话。
  public static func openFilePath(pid: Int32, fd: Int32) -> String? {
    guard pid > 0 else { return nil }
    var info = vnode_fdinfowithpath()
    let expected = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
    let ret = proc_pidfdinfo(pid, fd, PROC_PIDFDVNODEPATHINFO, &info, expected)
    guard ret == expected else { return nil }
    let path = withUnsafePointer(to: &info.pvip.vip_path) { ptr in
      ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
    }
    return path.isEmpty ? nil : path
  }

  /// 进程启动时间（内核进程表里的 p_starttime）
  public static func startDate(pid: Int32) -> Date? {
    guard let kp = kernelProc(pid) else { return nil }
    let tv = kp.kp_proc.p_un.__p_starttime
    guard tv.tv_sec > 0 else { return nil }
    return Date(timeIntervalSince1970: TimeInterval(tv.tv_sec) + TimeInterval(tv.tv_usec) / 1_000_000)
  }

  private static func kernelProc(_ pid: Int32) -> kinfo_proc? {
    guard pid > 0 else { return nil }
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
    var kp = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.stride
    guard sysctl(&mib, 4, &kp, &size, nil, 0) == 0, size > 0 else { return nil }
    return kp
  }

  // MARK: - 内部系统调用

  private static func allKernelProcs() -> [kinfo_proc] {
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
    for attempt in 0..<3 {
      var size: Int = 0
      guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return [] }
      // 预留余量防止并发新起进程撑爆缓冲；若遇 ENOMEM 自动加倍重试
      size += MemoryLayout<kinfo_proc>.stride * (32 << attempt)
      let count = size / MemoryLayout<kinfo_proc>.stride
      var procs = Array(repeating: kinfo_proc(), count: count)
      var actualSize = size
      let rc = procs.withUnsafeMutableBufferPointer { buf in
        sysctl(&mib, 3, buf.baseAddress, &actualSize, nil, 0)
      }
      if rc == 0 {
        let actualCount = actualSize / MemoryLayout<kinfo_proc>.stride
        return Array(procs.prefix(actualCount))
      }
      if errno != ENOMEM { return [] }
    }
    return []
  }

  private static func procComm(_ kp: kinfo_proc) -> String {
    var comm = kp.kp_proc.p_comm
    return withUnsafePointer(to: &comm) { ptr in
      ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXCOMLEN) + 1) {
        String(cString: $0)
      }
    }
  }

  private static func pidPath(_ pid: Int32) -> String {
    var buf = [CChar](repeating: 0, count: 4096) // PROC_PIDPATHINFO_MAXSIZE
    let ret = proc_pidpath(pid, &buf, UInt32(buf.count))
    guard ret > 0 else { return "" }
    return String(cString: buf)
  }

  private static func pidCwd(_ pid: Int32) -> String? {
    var info = proc_vnodepathinfo()
    let expected = Int32(MemoryLayout<proc_vnodepathinfo>.size)
    let ret = proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, expected)
    guard ret == expected else { return nil }
    let path = withUnsafePointer(to: &info.pvi_cdir.vip_path) { ptr in
      ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { cstr in
        String(cString: cstr)
      }
    }
    return path.isEmpty ? nil : path
  }

  private static func pidCommandLine(_ pid: Int32) -> String {
    pidArgsAndEnv(pid).args.joined(separator: " ")
  }

  /// 读进程的命令行参数和环境变量（KERN_PROCARGS2：argc + exec_path + 参数 + 环境变量，都以 \\0 分隔）
  private static func pidArgsAndEnv(_ pid: Int32) -> (args: [String], env: [String]) {
    var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
    var size: Int = 0
    guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else {
      return ([], [])
    }
    var buffer = [UInt8]()
    var actualSize = size
    for attempt in 0..<2 {
      let cap = actualSize + (attempt == 0 ? 0 : 4096)
      buffer = [UInt8](repeating: 0, count: cap)
      actualSize = cap
      let rc = buffer.withUnsafeMutableBufferPointer { ptr in
        sysctl(&mib, 3, ptr.baseAddress, &actualSize, nil, 0)
      }
      if rc == 0, actualSize > MemoryLayout<Int32>.size {
        return parseProcArgs2(buffer, size: actualSize)
      }
      if errno != ENOMEM { return ([], []) }
    }
    return ([], [])
  }

  /// 解析 KERN_PROCARGS2 原始字节缓冲（纯函数，便于单测）
  static func parseProcArgs2(_ buffer: [UInt8], size: Int) -> (args: [String], env: [String]) {
    guard size > MemoryLayout<Int32>.size, size <= buffer.count else { return ([], []) }
    let argc: Int32 = buffer.withUnsafeBytes { $0.load(as: Int32.self) }
    var idx = MemoryLayout<Int32>.size
    // 跳过 exec_path 和后续的 \0 填充
    while idx < size && buffer[idx] != 0 { idx += 1 }
    while idx < size && buffer[idx] == 0 { idx += 1 }

    var args: [String] = []
    var env: [String] = []
    var remaining = max(0, Int(argc))
    while idx < size {
      let start = idx
      while idx < size && buffer[idx] != 0 { idx += 1 }
      if remaining > 0 {
        if idx > start { args.append(String(decoding: buffer[start..<idx], as: UTF8.self)) }
        remaining -= 1
      } else {
        // 跳过 argv 与 env 之间可能存在的前导 \0；环境变量区读完后遇 \0 才停止
        if idx == start {
          if !env.isEmpty { break }
          idx += 1
          continue
        }
        env.append(String(decoding: buffer[start..<idx], as: UTF8.self))
      }
      idx += 1
    }
    return (args, env)
  }

  /// 进程所在的 iTerm 分屏 ID：iTerm 给每个分屏里起的进程都设了环境变量 ITERM_SESSION_ID=w0t1p0:<分屏ID>，
  /// 子进程一路继承。用它核对「tty ↔ 分屏」有没有对错（只读进程信息，不碰 iTerm）。
  public static func itermSessionId(pid: Int32) -> String? {
    guard pid > 0 else { return nil }
    return itermSessionId(fromEnv: pidArgsAndEnv(pid).env)
  }

  /// 优先读后台 PTY 注入的 `HAIYIN_PANE_ID`，再回退 `ITERM_SESSION_ID`。
  static func itermSessionId(fromEnv env: [String]) -> String? {
    var itermRaw: String?
    for item in env {
      if item.hasPrefix("HAIYIN_PANE_ID=") {
        let raw = String(item.dropFirst("HAIYIN_PANE_ID=".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        if !raw.isEmpty { return raw }
      } else if item.hasPrefix("ITERM_SESSION_ID=") {
        itermRaw = String(item.dropFirst("ITERM_SESSION_ID=".count))
      }
    }
    guard let itermRaw else { return nil }
    return ITermBridge.currentSessionIdFromEnv(["ITERM_SESSION_ID": itermRaw])
  }

  /// 仅读取进程环境变量里的 `ITERM_SESSION_ID`（不读 `HAIYIN_PANE_ID`，专用于识别外层 iTerm2 分屏）。
  static func rawITermSessionId(fromEnv env: [String]) -> String? {
    for item in env where item.hasPrefix("ITERM_SESSION_ID=") {
      let raw = String(item.dropFirst("ITERM_SESSION_ID=".count))
      return ITermBridge.currentSessionIdFromEnv(["ITERM_SESSION_ID": raw])
    }
    return nil
  }

  /// 识别运行 `haiyin host attach` 的外部终端附着套壳进程。
  public static func isHostAttachProcess(executablePath: String, args: [String]) -> Bool {
    guard executablePath == "haiyin" || executablePath.hasSuffix("/haiyin") else {
      return false
    }
    var iter = args.dropFirst().makeIterator()
    return iter.next() == "host" && iter.next() == "attach"
  }

  /// 解析 `haiyin host attach ...` 进程要附着的目标后台 PTY `sessionId`。
  /// 兼容 `haiyin` 与 `.../haiyin`，跳过 `--socket <值>`、`--socket=<值>` 等选项，
  /// 返回首个非空且不以 `-` 开头的位置参数；不是 `host attach` 或缺少目标参数返回 `nil`。
  public static func hostAttachTargetSessionId(executablePath: String, args: [String]) -> String? {
    guard isHostAttachProcess(executablePath: executablePath, args: args) else {
      return nil
    }
    var iter = args.dropFirst(3).makeIterator()
    while let arg = iter.next() {
      if arg == "--socket" {
        _ = iter.next()
        continue
      }
      if arg.hasPrefix("--socket=") {
        continue
      }
      if arg == "--" {
        guard let next = iter.next() else { return nil }
        let trimmed = next.trimmingCharacters(in: .whitespacesAndNewlines)
        return (!trimmed.isEmpty && !trimmed.hasPrefix("-")) ? trimmed : nil
      }
      if arg.hasPrefix("-") {
        continue
      }
      let trimmed = arg.trimmingCharacters(in: .whitespacesAndNewlines)
      return trimmed.isEmpty ? nil : trimmed
    }
    return nil
  }

  /// 单个附着候选进程快照（纯数据结构，便于单测验证匹配逻辑）。
  struct HostAttachProcessSnapshot: Equatable, Sendable {
    var pid: Int32
    var executablePath: String
    var args: [String]
    var env: [String]
    var ttyDev: dev_t

    init(pid: Int32, executablePath: String, args: [String], env: [String], ttyDev: dev_t = -1) {
      self.pid = pid
      self.executablePath = executablePath
      self.args = args
      self.env = env
      self.ttyDev = ttyDev
    }
  }

  /// 纯函数：按目标后台 PTY `sessionId` 从候选进程快照与当前活跃外部 iTerm2 分屏中找出已附着的分屏 ID。
  /// 优先核对进程环境变量里的外层 `ITERM_SESSION_ID`，无环境命中时再按 `ttyDev` 兜底；
  /// 自动忽略 `pty-*` 后台分屏、已关闭的旧分屏以及附着到其他目标会话的进程。
  static func matchHostAttachITermPaneId(
    for targetSessionId: String,
    panes: [ITermPane],
    processes: [HostAttachProcessSnapshot],
    ttyDeviceResolver: (String) -> dev_t? = ProcessScanner.ttyDevice
  ) -> String? {
    let target = targetSessionId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !target.isEmpty else { return nil }

    let externalPanes = panes.filter { !$0.isHostedPty && !$0.sessionId.isEmpty }
    guard !externalPanes.isEmpty else { return nil }

    let externalIds = Set(externalPanes.map(\.sessionId))
    var devToSessionId: [dev_t: String] = [:]
    for pane in externalPanes {
      if let dev = ttyDeviceResolver(pane.tty), dev != -1, dev != 0, devToSessionId[dev] == nil {
        devToSessionId[dev] = pane.sessionId
      }
    }

    var ttyFallback: String?
    for proc in processes {
      guard hostAttachTargetSessionId(executablePath: proc.executablePath, args: proc.args) == target else {
        continue
      }
      if let sid = rawITermSessionId(fromEnv: proc.env), externalIds.contains(sid) {
        return sid
      }
      if ttyFallback == nil,
         proc.ttyDev != -1 && proc.ttyDev != 0,
         let sid = devToSessionId[proc.ttyDev] {
        ttyFallback = sid
      }
    }
    return ttyFallback
  }

  /// 查找 iTerm2 中是否已有正在附着到指定后台 PTY 会话（`haiyin host attach <targetSessionId>`）的活跃分屏。
  /// iTerm2 未运行时直接返回 `nil`，绝不触发 AppleScript 启动或系统权限弹窗。
  public static func existingHostAttachITermPaneId(for targetSessionId: String) -> String? {
    let target = targetSessionId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !target.isEmpty, isITermRunning() else { return nil }

    var candidates: [HostAttachProcessSnapshot] = []
    for kp in allKernelProcs() {
      let pid = kp.kp_proc.p_pid
      guard pid > 0, Int32(kp.kp_proc.p_stat) != SZOMB else { continue }
      let exe = pidPath(pid)
      guard exe == "haiyin" || exe.hasSuffix("/haiyin") else { continue }
      let argsEnv = pidArgsAndEnv(pid)
      guard hostAttachTargetSessionId(executablePath: exe, args: argsEnv.args) == target else {
        continue
      }
      candidates.append(
        HostAttachProcessSnapshot(
          pid: pid,
          executablePath: exe,
          args: argsEnv.args,
          env: argsEnv.env,
          ttyDev: kp.kp_eproc.e_tdev
        )
      )
    }
    guard !candidates.isEmpty else { return nil }
    guard let panes = try? ITermBridge.listPanes() else { return nil }
    return matchHostAttachITermPaneId(for: target, panes: panes, processes: candidates)
  }

  /// 从同一份内核进程快照中识别运行 `haiyin host attach` 的外层 iTerm2 分屏 ID（绝不含 `pty-*` 与含独立 AI 主进程的分屏）。
  private static func hostAttachPaneIds(
    for panes: [ITermPane],
    in processes: [kinfo_proc],
    excludingAIPaneIds: Set<String>
  ) -> Set<String> {
    let externalPanes = panes.filter {
      !$0.isHostedPty && !$0.sessionId.isEmpty && !excludingAIPaneIds.contains($0.sessionId)
    }
    guard !externalPanes.isEmpty else { return [] }

    let externalIds = Set(externalPanes.map(\.sessionId))
    var devToSessionId: [dev_t: String] = [:]
    for pane in externalPanes {
      if let dev = ttyDevice(pane.tty) {
        devToSessionId[dev] = pane.sessionId
      }
    }

    var matched = Set<String>()
    for kp in processes {
      let pid = kp.kp_proc.p_pid
      guard pid > 0, Int32(kp.kp_proc.p_stat) != SZOMB else { continue }
      let exe = pidPath(pid)
      guard exe == "haiyin" || exe.hasSuffix("/haiyin") else { continue }
      let argsEnv = pidArgsAndEnv(pid)
      guard isHostAttachProcess(executablePath: exe, args: argsEnv.args) else { continue }

      if let sid = rawITermSessionId(fromEnv: argsEnv.env), externalIds.contains(sid) {
        matched.insert(sid)
      } else {
        let tdev = kp.kp_eproc.e_tdev
        if tdev != -1 && tdev != 0, let sid = devToSessionId[tdev] {
          matched.insert(sid)
        }
      }
    }
    return matched
  }

  /// AI 进程 ↔ 分屏：以进程环境变量 ITERM_SESSION_ID 里的分屏 ID 为准（直接对 iTerm unique ID，不受开关窗口、
  /// 焦点变化影响），没有这个变量才按 tty 兜底。`consistent` 为 false 表示进程说的分屏和 AppleScript 快照里
  /// 按 tty 对出来的分屏不一致（快照可能过时）：调用方这一轮只显示、不改登记。
  /// 若个别分屏按 tty 未扫到（例如 tty 暂缺或子 pty），再从同一份内核快照按 ITERM_SESSION_ID 兜底补齐，防止漏扫。
  /// 同一次快照一并返回运行 `haiyin host attach` 的外层附着分屏集合 `attachPaneIds`，避免二次扫描进程表。
  public static func aiProcessesByPane(_ panes: [ITermPane]) -> (byPane: [String: RunningProcess], consistent: Bool, attachPaneIds: Set<String>) {
    let snapshot = allKernelProcs()
    let byTTY = aiProcessCandidatesByTTY(panes.map(\.tty), in: snapshot)
      .compactMapValues { pickPrimaryAIProcess($0) }
    let liveIds = Set(panes.map(\.sessionId))
    var byPane: [String: RunningProcess] = [:]
    var consistent = true
    for pane in panes {
      guard let proc = byTTY[pane.tty] else { continue }
      if let envSid = proc.itermSessionId, !envSid.isEmpty {
        if envSid != pane.sessionId { consistent = false }
        if liveIds.contains(envSid) { byPane[envSid] = proc }
      } else if byPane[pane.sessionId] == nil {
        byPane[pane.sessionId] = proc
      }
    }

    // 兜底：对 tty 路径没命中的在线分屏，按 ITERM_SESSION_ID 从同一份快照补齐，避免漏扫活着的 AI 进程
    let missingIds = Set(panes.map(\.sessionId).filter { !$0.isEmpty && byPane[$0] == nil })
    if !missingIds.isEmpty {
      var preferredTTY: [String: dev_t] = [:]
      for pane in panes where missingIds.contains(pane.sessionId) {
        if let dev = ttyDevice(pane.tty) { preferredTTY[pane.sessionId] = dev }
      }
      let fallback = liveAIProcessesBySessionId(
        in: snapshot,
        preferredTTYBySessionId: preferredTTY,
        onlySessionIds: missingIds
      )
      for (sid, proc) in fallback where byPane[sid] == nil {
        byPane[sid] = proc
      }
    }

    let attachPaneIds = hostAttachPaneIds(
      for: panes,
      in: snapshot,
      excludingAIPaneIds: Set(byPane.keys)
    )
    return (byPane, consistent, attachPaneIds)
  }

  /// 判断某进程是否属于子服务/后端辅助进程（仅检查可执行文件名与前部子命令参数，绝不扫描 -i / 提示词正文）
  static func isAuxiliaryAIProcess(executablePath: String, args: [String]) -> Bool {
    let exeName = executablePath.isEmpty ? "" : URL(fileURLWithPath: executablePath).lastPathComponent.lowercased()
    if exeName.contains("language_server") || exeName.contains("app-server") {
      return true
    }
    let promptFlags: Set<String> = ["-i", "--prompt-interactive", "-p", "--print", "--prompt", "--"]
    var subcommandChecked = 0
    var skipNextValue = false
    let valueFlags: Set<String> = ["--settings", "-settings", "--mode", "--model", "-m", "--conversation", "-r", "--resume", "--add-dir", "--permission-mode", "--effort", "--log-file", "--agent", "--project"]
    for raw in args.dropFirst() {
      let tok = raw.lowercased()
      if skipNextValue {
        skipNextValue = false
        continue
      }
      if promptFlags.contains(tok) { break }
      if valueFlags.contains(tok) {
        skipNextValue = true
        continue
      }
      if tok.hasPrefix("-") { continue }
      if tok == "app-server" || tok == "mcp" || tok == "language_server" {
        return true
      }
      subcommandChecked += 1
      if subcommandChecked >= 2 { break }
    }
    return false
  }

  static func detectTool(executablePath: String, args: [String], comm: String = "") -> AITool {
    let exeName = executablePath.isEmpty ? "" : URL(fileURLWithPath: executablePath).lastPathComponent.lowercased()
    let lowerComm = comm.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

    // 跳过壳/子命令进程（如 bash/zsh/python/haiyin/clix 包装器）
    let shells: Set<String> = ["haiyin", "clix", "zsh", "bash", "sh"]
    if shells.contains(exeName) || (exeName.isEmpty && shells.contains(lowerComm)) {
      return .unknown
    }
    // OpenCode 后台服务可能继承 iTerm 环境，不能算成活跃对话。
    let openCodeNames = ["opencode", "opencode-v2"]
    let arg0 = args.first.map { URL(fileURLWithPath: $0).lastPathComponent.lowercased() } ?? ""
    if openCodeNames.contains(exeName) || openCodeNames.contains(arg0) ||
        (exeName.isEmpty && openCodeNames.contains(lowerComm)) {
      let subcommand = args.dropFirst().first ?? ""
      if ["service", "serve", "web", "auth", "models", "debug", "stats", "acp", "mcp", "session"].contains(subcommand) {
        return .unknown
      }
      return .opencode
    }
    if exeName == "claude" { return .claude }
    if exeName == "agy" || exeName == "antigravity" || exeName == "antigravity-cli" { return .agy }
    if exeName == "codex" { return .codex }

    // 原生安装版 Claude Code 的可执行文件以版本号命名（~/.local/share/claude/versions/2.1.345），
    // 光看文件名认不出：再看安装路径和命令行第一个词（argv[0] 是 claude）
    let lowerExe = executablePath.lowercased()
    if lowerExe.contains("/claude/versions/") { return .claude }
    if let first = args.first, !first.isEmpty {
      let arg0 = URL(fileURLWithPath: first).lastPathComponent.lowercased()
      switch arg0 {
      case "claude": return .claude
      case "codex": return .codex
      case "agy", "antigravity", "antigravity-cli": return .agy
      default: break
      }
    }

    // 二进制被自更新替换/unlink 后 proc_pidpath 可能返回空字符串：兜底核对内核 p_comm
    switch lowerComm {
    case "claude": return .claude
    case "codex": return .codex
    case "agy", "antigravity", "antigravity-cli": return .agy
    default: break
    }

    // Node / Bun / Electron 包装启动的 CLI
    if exeName == "node" || exeName == "bun" || exeName == "deno" {
      for raw in args.prefix(4) {
        let tok = raw.lowercased()
        let base = URL(fileURLWithPath: tok).lastPathComponent
        if base == "opencode" || tok.hasSuffix("/opencode-ai/bin/opencode") { return .opencode }
        if base == "claude" || tok.contains("/@anthropic-ai/claude-code/") || tok.contains("/claude-code/") {
          return .claude
        }
        if base == "codex" || tok.contains("/@openai/codex/") || tok.contains("/codex/") {
          return .codex
        }
        if base == "agy" || tok.contains("antigravity") {
          return .agy
        }
      }
    }

    // 路径特征兜底（排除真正的 language_server 二进制，但不因 -i 开场白含 language_server 误杀 agy）
    if lowerExe.contains("antigravity") && !isAuxiliaryAIProcess(executablePath: executablePath, args: args) {
      return .agy
    }
    return .unknown
  }

  static func pickPrimaryAIProcess(_ list: [RunningProcess], preferredTTY: dev_t? = nil) -> RunningProcess? {
    guard !list.isEmpty else { return nil }
    // 排除明显是子工具或后端服务进程的项，优先选择主交互进程（不扫描自然语言提示词）
    let filtered = list.filter { p in
      let args = p.commandLine.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
      return !isAuxiliaryAIProcess(executablePath: p.executablePath, args: args)
    }
    let pool = filtered.isEmpty ? list : filtered
    // 若指定了该分屏的 tty，优先选直接跑在该 tty 上的外层进程（排除子命令新开 pty 里的套开进程）
    let ttyPool: [RunningProcess] = {
      guard let preferredTTY else { return pool }
      let sameTTY = pool.filter { $0.ttyDev == preferredTTY }
      return sameTTY.isEmpty ? pool : sameTTY
    }()
    // 若同组里既有父进程也有子进程，选择直接面向用户的 AI 主进程（优先不是另一个 AI 进程子代的那个）
    let pids = Set(ttyPool.map(\.pid))
    if let root = ttyPool.first(where: { !pids.contains($0.ppid) }) {
      return root
    }
    return ttyPool.min(by: { $0.pid < $1.pid })
  }
}
