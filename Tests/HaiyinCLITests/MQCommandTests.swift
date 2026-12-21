import Foundation
import XCTest
import HaiyinCore
@testable import haiyin

/// T92 CLI 端到端测试：全程使用独立临时 HOME 与临时目录，绝不触碰真实 `~/.haiyin` 或 `~/Documents/海印`。
final class MQCommandTests: XCTestCase {
  private var tempHome: URL!

  override func setUpWithError() throws {
    tempHome = FileManager.default.temporaryDirectory
      .appendingPathComponent("haiyin-mq-cli-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempHome, withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws {
    if let tempHome {
      try? FileManager.default.removeItem(at: tempHome)
    }
  }

  private struct RunResult {
    let status: Int32
    let stdout: String
    let stderr: String
  }

  private func cliBinaryURL() throws -> URL {
    let productsDir = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
    let candidate = productsDir.appendingPathComponent("haiyin")
    if FileManager.default.isExecutableFile(atPath: candidate.path) {
      return candidate
    }
    throw XCTSkip("未在测试产物目录找到 haiyin 可执行文件：\(candidate.path)")
  }

  private func isolatedEnvironment(extra: [String: String] = [:]) -> [String: String] {
    var env: [String: String] = [
      "HOME": tempHome.path,
      "PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin",
      "HAIYIN_BASE_DIR": tempHome.appendingPathComponent(".haiyin").path,
      "HAIYIN_DOCS_DIR": tempHome.appendingPathComponent("Documents/海印").path,
      "HAIYIN_WORKTREES_ROOT": tempHome.appendingPathComponent("Documents/海印/worktrees").path,
    ]
    for (k, v) in extra { env[k] = v }
    return env
  }

  private func runCLI(_ args: [String], stdin: Data? = nil, extraEnv: [String: String] = [:]) throws -> RunResult {
    let exe = try cliBinaryURL()
    let proc = Process()
    proc.executableURL = exe
    proc.arguments = args
    proc.environment = isolatedEnvironment(extra: extraEnv)

    let outPipe = Pipe()
    let errPipe = Pipe()
    proc.standardOutput = outPipe
    proc.standardError = errPipe

    let inPipe: Pipe?
    if stdin != nil {
      let p = Pipe()
      proc.standardInput = p
      inPipe = p
    } else {
      proc.standardInput = FileHandle.nullDevice
      inPipe = nil
    }

    try proc.run()
    if let stdin, let inPipe {
      inPipe.fileHandleForWriting.write(stdin)
      try? inPipe.fileHandleForWriting.close()
    }
    let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
    let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
    proc.waitUntilExit()
    return RunResult(
      status: proc.terminationStatus,
      stdout: String(decoding: outData, as: UTF8.self),
      stderr: String(decoding: errData, as: UTF8.self)
    )
  }

  // MARK: - 1. 多进程并发 haiyin mq pub 100 条：seq 严格 1..100、零丢失、零损坏

  func testMultiProcessConcurrentPub100EventsZeroLoss() throws {
    let total = 100
    let concurrency = 16
    let sem = DispatchSemaphore(value: concurrency)
    let group = DispatchGroup()
    let lock = NSLock()
    var failures: [String] = []
    var seqs: [UInt64] = []

    for i in 0..<total {
      sem.wait()
      group.enter()
      DispatchQueue.global(qos: .userInitiated).async {
        defer {
          sem.signal()
          group.leave()
        }
        do {
          let res = try self.runCLI([
            "mq", "pub",
            "--kind", "system",
            "--to", "role:brain",
            "--from", "proc-\(i)",
            "--json",
            "多进程并发事件-\(i)"
          ])
          guard res.status == 0 else {
            lock.lock()
            failures.append("status=\(res.status) stderr=\(res.stderr)")
            lock.unlock()
            return
          }
          let ev = try JSONDecoder().decode(MQEvent.self, from: Data(res.stdout.utf8))
          lock.lock()
          seqs.append(ev.seq)
          lock.unlock()
        } catch {
          lock.lock()
          failures.append(error.localizedDescription)
          lock.unlock()
        }
      }
    }

    XCTAssertEqual(group.wait(timeout: .now() + 60), .success, "多进程并发 pub 超时")
    XCTAssertTrue(failures.isEmpty, "存在失败进程：\(failures.prefix(5))")
    XCTAssertEqual(seqs.sorted(), Array(UInt64(1)...UInt64(total)))

    let logPath = tempHome.appendingPathComponent(".haiyin/mq/topics/event/log.jsonl").path
    let raw = try String(contentsOfFile: logPath, encoding: .utf8)
    let lines = raw.split(separator: "\n", omittingEmptySubsequences: true)
    XCTAssertEqual(lines.count, total)
    let diskSeqs = try lines.map { try JSONDecoder().decode(MQEvent.self, from: Data($0.utf8)).seq }
    XCTAssertEqual(diskSeqs, Array(UInt64(1)...UInt64(total)))
  }

  // MARK: - 2. pub / pull / ack / status 与幂等去重

  func testCLIMQPubPullAckStatusLifecycle() throws {
    let p1 = try runCLI([
      "mq", "pub",
      "--kind", "mention",
      "--priority", "urgent",
      "--to", "agy-haiyin-brain,role:brain",
      "--project", "zhiyue",
      "--room", "zhiyue",
      "--from", "codex-w1",
      "--dedupe", "chat:zhiyue:1",
      "--json",
      "知阅项目进展汇报"
    ])
    XCTAssertEqual(p1.status, 0, p1.stderr)
    let ev1 = try JSONDecoder().decode(MQEvent.self, from: Data(p1.stdout.utf8))
    XCTAssertEqual(ev1.seq, 1)
    XCTAssertEqual(ev1.kind, .mention)
    XCTAssertEqual(ev1.priority, .urgent)

    // 重复 dedupeKey 幂等返回同一条
    let pDup = try runCLI([
      "mq", "pub",
      "--kind", "mention",
      "--priority", "urgent",
      "--to", "agy-haiyin-brain,role:brain",
      "--dedupe", "chat:zhiyue:1",
      "--json",
      "重复提交"
    ])
    XCTAssertEqual(pDup.status, 0, pDup.stderr)
    let evDup = try JSONDecoder().decode(MQEvent.self, from: Data(pDup.stdout.utf8))
    XCTAssertEqual(evDup.seq, 1)
    XCTAssertEqual(evDup.summary, "知阅项目进展汇报")

    // pull 领取进入 inflight
    let pull = try runCLI(["mq", "pull", "--for", "agy-haiyin-brain,role:brain", "--consumer", "brain", "--json"])
    XCTAssertEqual(pull.status, 0, pull.stderr)
    let pulled = try JSONDecoder().decode([MQEvent].self, from: Data(pull.stdout.utf8))
    XCTAssertEqual(pulled.map(\.seq), [1])

    // status 显示 inflight = 1, committedSeq = 0
    let stBefore = try runCLI(["mq", "status", "--consumer", "brain", "--json"])
    XCTAssertEqual(stBefore.status, 0, stBefore.stderr)
    let statusBefore = try JSONDecoder().decode(MQStatus.self, from: Data(stBefore.stdout.utf8))
    XCTAssertEqual(statusBefore.totalEvents, 1)
    XCTAssertEqual(statusBefore.latestSeq, 1)
    XCTAssertEqual(statusBefore.consumers.first?.committedSeq, 0)
    XCTAssertEqual(statusBefore.consumers.first?.inflightCount, 1)

    // ack --all-inflight
    let ack = try runCLI(["mq", "ack", "--consumer", "brain", "--all-inflight", "--json"])
    XCTAssertEqual(ack.status, 0, ack.stderr)
    let stAfter = try runCLI(["mq", "status", "--consumer", "brain", "--json"])
    let statusAfter = try JSONDecoder().decode(MQStatus.self, from: Data(stAfter.stdout.utf8))
    XCTAssertEqual(statusAfter.consumers.first?.committedSeq, 1)
    XCTAssertEqual(statusAfter.consumers.first?.inflightCount, 0)
    XCTAssertEqual(statusAfter.consumers.first?.unreadCount, 0)
  }

  // MARK: - 3. mq wait 毫秒级唤醒并立刻退出 0（不卡等超时）

  func testCLIMQWaitWakesUpImmediatelyAndAutoAcks() throws {
    let exe = try cliBinaryURL()
    let proc = Process()
    proc.executableURL = exe
    proc.arguments = [
      "mq", "wait",
      "--for", "agy-haiyin-brain,role:brain",
      "--consumer", "brain",
      "--timeout", "15",
      "--auto-ack",
      "--json"
    ]
    proc.environment = isolatedEnvironment()
    let outPipe = Pipe()
    let errPipe = Pipe()
    proc.standardInput = FileHandle.nullDevice
    proc.standardOutput = outPipe
    proc.standardError = errPipe

    let start = Date()
    try proc.run()

    // 等待 180ms 后由另一进程发布 urgent 事件
    Thread.sleep(forTimeInterval: 0.18)
    let pub = try runCLI([
      "mq", "pub",
      "--kind", "mention",
      "--priority", "urgent",
      "--to", "role:brain",
      "--from", "codex-t92",
      "紧急唤醒测试"
    ])
    XCTAssertEqual(pub.status, 0, pub.stderr)

    let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
    let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
    proc.waitUntilExit()
    let elapsed = Date().timeIntervalSince(start)

    XCTAssertEqual(proc.terminationStatus, 0, String(decoding: errData, as: UTF8.self))
    XCTAssertTrue(errData.isEmpty)
    XCTAssertLessThan(elapsed, 3.0, "mq wait 应立刻返回，实际耗时 \(elapsed) 秒")

    let line = String(decoding: outData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    let ev = try JSONDecoder().decode(MQEvent.self, from: Data(line.utf8))
    XCTAssertEqual(ev.summary, "紧急唤醒测试")

    // 验证 --auto-ack 已推进 committedSeq
    let st = try runCLI(["mq", "status", "--consumer", "brain", "--json"])
    let status = try JSONDecoder().decode(MQStatus.self, from: Data(st.stdout.utf8))
    XCTAssertEqual(status.consumers.first?.committedSeq, 1)
    XCTAssertEqual(status.consumers.first?.inflightCount, 0)
  }

  /// T166：mq wait 默认不输出 input 事件，显式 --kind input 才领取
  func testCLIMQWaitSkipsInputByDefault() throws {
    let pub = try runCLI(["mq", "pub", "--kind", "input", "--to", "claude-x", "--from", "user", "站长直发"])
    XCTAssertEqual(pub.status, 0, pub.stderr)

    let skip = try runCLI(["mq", "wait", "--for", "claude-x", "--consumer", "claude-x", "--timeout", "1", "--json"])
    XCTAssertEqual(skip.status, 0, skip.stderr)
    XCTAssertTrue(skip.stdout.contains(#""event":"timeout""#), skip.stdout)

    // 默认 wait 已把 input 跳过（不卡提交进度）；显式 --kind input 用另一个消费者能领到
    let got = try runCLI(["mq", "wait", "--for", "claude-x", "--consumer", "claude-x-input", "--kind", "input", "--timeout", "1", "--json"])
    XCTAssertEqual(got.status, 0, got.stderr)
    let ev = try JSONDecoder().decode(MQEvent.self, from: Data(got.stdout.trimmingCharacters(in: .whitespacesAndNewlines).utf8))
    XCTAssertEqual(ev.kind, .input)
    XCTAssertEqual(ev.summary, "站长直发")

    let bad = try runCLI(["mq", "wait", "--for", "claude-x", "--kind", "nope", "--timeout", "1"])
    XCTAssertNotEqual(bad.status, 0)
  }

  func testCLIMQWaitTimeoutExitsZero() throws {
    let res = try runCLI([
      "mq", "wait",
      "--for", "nobody",
      "--consumer", "nobody",
      "--timeout", "1",
      "--json"
    ])
    XCTAssertEqual(res.status, 0, res.stderr)
    XCTAssertTrue(res.stdout.contains(#""event":"timeout""#))
  }

  // MARK: - 4. haiyin hook 端到端静默入队到 event Topic（T100：Stop->done 走 90 秒降噪，error/waiting/off 立即推）

  func testCLIHookIngestPublishesStateEventSilently() throws {
    // 预登记派活工人（T106：仅已登记的非大脑派活成员发布 state 事件）
    let baseDir = tempHome.appendingPathComponent(".haiyin", isDirectory: true)
    try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
    let worker = MemberRecord(
      id: "claude-cli-mq",
      name: "claude-cli-mq",
      tool: .claude,
      sessionId: "PANE-CLI-MQ",
      path: "/tmp/demo",
      project: "demo",
      role: .worker
    )
    struct MembersWrapper: Codable { var members: [MemberRecord] }
    try JSONEncoder().encode(MembersWrapper(members: [worker])).write(to: baseDir.appendingPathComponent("members.json"))

    // 4a. Stop -> done 静默退出且进入 90 秒暂存，立即 pull 不应看到噪声 done
    let stopJSON = Data(#"{"hook_event_name":"Stop","session_id":"cli-mq-s1","cwd":"/tmp/demo","last_assistant_message":"全部通过"}"#.utf8)
    let hookRes = try runCLI(
      ["hook", "claude"],
      stdin: stopJSON,
      extraEnv: ["ITERM_SESSION_ID": "w0t0p0:PANE-CLI-MQ"]
    )
    XCTAssertEqual(hookRes.status, 0)
    XCTAssertTrue(hookRes.stdout.isEmpty, "hook 不能输出 stdout")
    XCTAssertTrue(hookRes.stderr.isEmpty, "hook 不能输出 stderr")

    let pullImmediate = try runCLI(["mq", "pull", "--for", "role:brain", "--consumer", "brain", "--json"])
    XCTAssertEqual(pullImmediate.status, 0, pullImmediate.stderr)
    let immediateEvents = try JSONDecoder().decode([MQEvent].self, from: Data(pullImmediate.stdout.utf8))
    XCTAssertTrue(immediateEvents.isEmpty, "Stop -> done 在 90 秒降噪期内不应立即推给大脑")

    // 4b. StopFailure -> error 照旧立即推
    let errJSON = Data(#"{"hook_event_name":"StopFailure","session_id":"cli-mq-s1","cwd":"/tmp/demo","error":"rate limit"}"#.utf8)
    let errHookRes = try runCLI(
      ["hook", "claude"],
      stdin: errJSON,
      extraEnv: ["ITERM_SESSION_ID": "w0t0p0:PANE-CLI-MQ"]
    )
    XCTAssertEqual(errHookRes.status, 0)
    XCTAssertTrue(errHookRes.stdout.isEmpty)
    XCTAssertTrue(errHookRes.stderr.isEmpty)

    let pull = try runCLI(["mq", "pull", "--for", "role:brain", "--consumer", "brain", "--json"])
    XCTAssertEqual(pull.status, 0, pull.stderr)
    let events = try JSONDecoder().decode([MQEvent].self, from: Data(pull.stdout.utf8))
    XCTAssertEqual(events.count, 1)
    XCTAssertEqual(events.first?.kind, .state)
    XCTAssertEqual(events.first?.priority, .urgent)
    XCTAssertEqual(events.first?.payload?["state"], "error")
  }

  // MARK: - 5. haiyin watch --once 收到首条消息立刻退出

  func testCLIWatchOnceExitsAfterFirstEvent() throws {
    let baseDir = tempHome.appendingPathComponent(".haiyin", isDirectory: true)
    let docsDir = tempHome.appendingPathComponent("Documents/海印", isDirectory: true)
    let roomDir = docsDir.appendingPathComponent("projects/demo/chats", isDirectory: true)
    try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: roomDir, withIntermediateDirectories: true)

    // 先建空群和已初始化的游标，再写入一条发给 brain 的未读消息
    let metaJSON = #"{"closed":false,"createdAt":"2026-12-15T12:00:00+08:00","creator":"system","kind":"group","members":["brain","worker"],"paused":false,"project":"demo","room":"demo","topic":"demo 项目群","updatedAt":"2026-12-15T12:00:00+08:00","workspace":"demo"}"#
    try Data(metaJSON.utf8).write(to: roomDir.appendingPathComponent("meta.json"))
    // 先初始化旧消息 1 + 游标（通过先写空 chat.jsonl 让 --from-now 不生效前写入未读：直接预设游标偏移 0）
    let msgLine = #"{"delivered":true,"from":"worker","mentions":["brain"],"seq":1,"text":"第一条未读","to":["brain"],"ts":"2026-12-15T12:01:00+08:00"}"# + "\n"
    let chatFile = roomDir.appendingPathComponent("chat.jsonl")
    try Data(msgLine.utf8).write(to: chatFile)

    // 写入游标，使 offset 为 0（模拟停挂期间新到的第 1 条）
    let stateDir = baseDir.appendingPathComponent("state", isDirectory: true)
    try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
    try Data("{}".utf8).write(to: stateDir.appendingPathComponent(".inbox-cursor-brain.json"))

    let start = Date()
    let res = try runCLI(["watch", "--inbox", "brain", "--once", "--json"])
    let elapsed = Date().timeIntervalSince(start)
    XCTAssertEqual(res.status, 0, res.stderr)
    XCTAssertLessThan(elapsed, 5.0, "watch --once 应在收到首条事件后立刻退出")
    XCTAssertTrue(res.stdout.contains("第一条未读"), "应输出首条收件箱事件，实际：\(res.stdout)")
  }

  // MARK: - 6. 帮助检查（一级目录 ≤ 45 行、无反引号/粗体、零副作用）

  func testHelpIncludesMQAndHasZeroSideEffects() throws {
    let idx = try runCLI(["-h"])
    XCTAssertEqual(idx.status, 0)
    let lines = idx.stdout.trimmingCharacters(in: .newlines).split(separator: "\n", omittingEmptySubsequences: false)
    XCTAssertLessThanOrEqual(lines.count, 45)
    XCTAssertTrue(idx.stdout.contains("  mq"))
    XCTAssertFalse(idx.stdout.contains("`"))
    XCTAssertFalse(idx.stdout.contains("**"))

    for sub in [[], ["pub"], ["live"], ["wait"], ["watch"], ["pull"], ["ack"], ["status"]] {
      let args = ["mq"] + sub + ["-h"]
      let res = try runCLI(args)
      XCTAssertEqual(res.status, 0, "haiyin \(args.joined(separator: " ")) 应退出 0")
      XCTAssertFalse(res.stdout.contains("`"))
      XCTAssertFalse(res.stdout.contains("**"))
      XCTAssertTrue(res.stdout.contains("haiyin mq"))
    }

    let created = (FileManager.default.enumerator(atPath: tempHome.path)?.allObjects as? [String]) ?? []
    XCTAssertTrue(created.isEmpty, "查看 mq 帮助不应写任何文件：\(created)")
  }

  // MARK: - 7. T94：haiyin mq live 写入 event Topic 并原子落盘 live/<memberId>.json

  func testCLIMQLivePublishesEventAndWritesAtomicSnapshot() throws {
    // 7a. 显式指定 --member / --project / --detail
    let res = try runCLI(
      [
        "mq", "live",
        "--member", "codex-t94",
        "--project", "haiyin",
        "--detail", "开发 T94 报到机制",
        "--json",
      ],
      extraEnv: ["ITERM_SESSION_ID": "w0t1p2:PANE-CLI-LIVE-94"]
    )
    XCTAssertEqual(res.status, 0, res.stderr)

    struct LiveCLIOutput: Codable {
      var event: MQEvent
      var live: MQLiveRecord
    }
    let output = try JSONDecoder().decode(LiveCLIOutput.self, from: Data(res.stdout.utf8))
    XCTAssertEqual(output.event.kind, .live)
    XCTAssertEqual(output.event.priority, .normal)
    XCTAssertEqual(output.event.from, "codex-t94")
    XCTAssertEqual(output.event.project, "haiyin")
    XCTAssertEqual(output.event.to, ["role:brain", "brain:haiyin"])
    XCTAssertEqual(output.live.memberId, "codex-t94")
    XCTAssertEqual(output.live.paneId, "PANE-CLI-LIVE-94")
    XCTAssertEqual(output.live.detail, "开发 T94 报到机制")

    // 验证 event Topic 日志已落盘
    let pull = try runCLI(["mq", "pull", "--for", "role:brain", "--consumer", "brain", "--json"])
    XCTAssertEqual(pull.status, 0, pull.stderr)
    let events = try JSONDecoder().decode([MQEvent].self, from: Data(pull.stdout.utf8))
    XCTAssertEqual(events.count, 1)
    XCTAssertEqual(events.first?.kind, .live)
    XCTAssertEqual(events.first?.from, "codex-t94")

    // 验证 ~/.haiyin/mq/live/codex-t94.json 已原子落盘且可反序列化
    let liveFile = tempHome.appendingPathComponent(".haiyin/mq/live/codex-t94.json")
    XCTAssertTrue(FileManager.default.fileExists(atPath: liveFile.path))
    let diskData = try Data(contentsOf: liveFile)
    let diskRec = try JSONDecoder().decode(MQLiveRecord.self, from: diskData)
    XCTAssertEqual(diskRec.memberId, "codex-t94")
    XCTAssertEqual(diskRec.paneId, "PANE-CLI-LIVE-94")
    XCTAssertEqual(diskRec.project, "haiyin")
    XCTAssertEqual(diskRec.detail, "开发 T94 报到机制")

    // 7b. 缺省 --member 时按 ITERM_SESSION_ID 自动匹配 members.json
    let membersDir = tempHome.appendingPathComponent(".haiyin", isDirectory: true)
    try FileManager.default.createDirectory(at: membersDir, withIntermediateDirectories: true)
    let member = MemberRecord(
      id: "agy-auto-member",
      name: "agy-auto-member",
      tool: .agy,
      sessionId: "PANE-AUTO-94",
      path: tempHome.path,
      project: "zhiyue",
      role: .worker
    )
    struct MembersWrapper: Codable { var members: [MemberRecord] }
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    try enc.encode(MembersWrapper(members: [member])).write(to: membersDir.appendingPathComponent("members.json"))

    let autoRes = try runCLI(
      ["mq", "live", "--detail", "自动识别成员", "--json"],
      extraEnv: ["ITERM_SESSION_ID": "w0t0p0:PANE-AUTO-94"]
    )
    XCTAssertEqual(autoRes.status, 0, autoRes.stderr)
    let autoOut = try JSONDecoder().decode(LiveCLIOutput.self, from: Data(autoRes.stdout.utf8))
    XCTAssertEqual(autoOut.live.memberId, "agy-auto-member")
    XCTAssertEqual(autoOut.live.project, "zhiyue")
    XCTAssertEqual(autoOut.live.tool, "agy")
    XCTAssertEqual(autoOut.event.to, ["role:brain", "brain:zhiyue"])
    XCTAssertTrue(FileManager.default.fileExists(atPath: tempHome.appendingPathComponent(".haiyin/mq/live/agy-auto-member.json").path))

    // 7c. 既无 --member 也无匹配成员时，退化为当前目录名
    let fallbackDir = tempHome.appendingPathComponent("fallback-demo-dir", isDirectory: true)
    try FileManager.default.createDirectory(at: fallbackDir, withIntermediateDirectories: true)
    let fallbackProc = Process()
    fallbackProc.executableURL = try cliBinaryURL()
    fallbackProc.arguments = ["mq", "live", "--json"]
    fallbackProc.currentDirectoryURL = fallbackDir
    fallbackProc.environment = isolatedEnvironment()
    let fbOut = Pipe()
    let fbErr = Pipe()
    fallbackProc.standardInput = FileHandle.nullDevice
    fallbackProc.standardOutput = fbOut
    fallbackProc.standardError = fbErr
    try fallbackProc.run()
    let fbData = fbOut.fileHandleForReading.readDataToEndOfFile()
    let fbErrData = fbErr.fileHandleForReading.readDataToEndOfFile()
    fallbackProc.waitUntilExit()
    XCTAssertEqual(fallbackProc.terminationStatus, 0, String(decoding: fbErrData, as: UTF8.self))
    let fbDecoded = try JSONDecoder().decode(LiveCLIOutput.self, from: fbData)
    XCTAssertEqual(fbDecoded.live.memberId, "fallback-demo-dir")
    XCTAssertTrue(FileManager.default.fileExists(atPath: tempHome.appendingPathComponent(".haiyin/mq/live/fallback-demo-dir.json").path))

    // 7d. haiyin mq pub --kind live 同样支持并落盘 live 快照
    let pubLive = try runCLI([
      "mq", "pub",
      "--kind", "live",
      "--from", "custom-cli-worker",
      "--to", "role:brain",
      "--project", "haiyin",
      "--json",
      "自定义工具上线",
    ])
    XCTAssertEqual(pubLive.status, 0, pubLive.stderr)
    let pubLiveFile = tempHome.appendingPathComponent(".haiyin/mq/live/custom-cli-worker.json")
    XCTAssertTrue(FileManager.default.fileExists(atPath: pubLiveFile.path))
    let customRec = try JSONDecoder().decode(MQLiveRecord.self, from: Data(contentsOf: pubLiveFile))
    XCTAssertEqual(customRec.memberId, "custom-cli-worker")
    XCTAssertEqual(customRec.detail, "自定义工具上线")
  }

  // MARK: - 8. T100：CLI 端到端验证 mq wait --auto-ack 与 mq ack 同步群消息已读、haiyin read 不再显示该成员待读取

  func testCLIMQAckAndWaitAutoAckClearChatInboxForConsumerOnly() throws {
    let baseDir = tempHome.appendingPathComponent(".haiyin", isDirectory: true)
    let docsDir = tempHome.appendingPathComponent("Documents/海印", isDirectory: true)
    let roomDir = docsDir.appendingPathComponent("projects/haiyin/chats", isDirectory: true)
    try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: roomDir, withIntermediateDirectories: true)

    let brainA = MemberRecord(
      id: "claude-haiyin",
      name: "claude-haiyin",
      tool: .claude,
      sessionId: "PANE-BRAIN-A",
      path: tempHome.path,
      project: "haiyin",
      role: .brain
    )
    let brainB = MemberRecord(
      id: "agy-brain-2",
      name: "agy-brain-2",
      tool: .agy,
      sessionId: "PANE-BRAIN-B",
      path: tempHome.path,
      project: "haiyin",
      role: .brain
    )
    struct MembersWrapper: Codable { var members: [MemberRecord] }
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    try enc.encode(MembersWrapper(members: [brainA, brainB])).write(to: baseDir.appendingPathComponent("members.json"))

    let metaJSON = #"{"closed":false,"createdAt":"2026-12-15T12:00:00+08:00","creator":"system","kind":"group","members":["claude-haiyin","agy-brain-2","worker"],"paused":false,"project":"haiyin","room":"haiyin","topic":"haiyin 项目群","updatedAt":"2026-12-15T12:00:00+08:00","workspace":"haiyin"}"#
    try Data(metaJSON.utf8).write(to: roomDir.appendingPathComponent("meta.json"))
    let msgLine = #"{"delivered":true,"from":"worker","inbox":["claude-haiyin","agy-brain-2"],"mentions":["claude-haiyin","agy-brain-2"],"seq":1,"text":"请两位大脑查收","to":["claude-haiyin","agy-brain-2"],"ts":"2026-12-15T12:01:00+08:00"}"# + "\n"
    try Data(msgLine.utf8).write(to: roomDir.appendingPathComponent("chat.jsonl"))

    // 发布对应 mention 事件
    let pub = try runCLI([
      "mq", "pub",
      "--kind", "mention",
      "--priority", "urgent",
      "--to", "claude-haiyin,agy-brain-2,role:brain,brain:haiyin",
      "--project", "haiyin",
      "--room", "haiyin",
      "--from", "worker",
      "--dedupe", "chat:haiyin:1",
      "请两位大脑查收",
    ])
    XCTAssertEqual(pub.status, 0, pub.stderr)

    // ack 前 haiyin read 同时显示两位待读取
    let readBefore = try runCLI(["read", "haiyin"])
    XCTAssertEqual(readBefore.status, 0, readBefore.stderr)
    XCTAssertTrue(readBefore.stdout.contains("已存，待大脑读取:claude-haiyin、agy-brain-2"), readBefore.stdout)

    // 1) claude-haiyin 通过 mq wait --auto-ack 消费 -> 仅清 claude-haiyin，agy-brain-2 仍在
    let waitA = try runCLI([
      "mq", "wait",
      "--for", "claude-haiyin,role:brain",
      "--consumer", "brain-a",
      "--timeout", "5",
      "--auto-ack",
      "--json",
    ])
    XCTAssertEqual(waitA.status, 0, waitA.stderr)

    let readAfterA = try runCLI(["read", "haiyin"])
    XCTAssertEqual(readAfterA.status, 0, readAfterA.stderr)
    XCTAssertTrue(readAfterA.stdout.contains("已存，待大脑读取:agy-brain-2"), readAfterA.stdout)
    XCTAssertFalse(readAfterA.stdout.contains("已存，待大脑读取:claude-haiyin"), readAfterA.stdout)

    // 2) agy-brain-2 通过 mq pull + mq ack 消费 -> 清掉 agy-brain-2，待读取标记彻底消失
    let pullB = try runCLI([
      "mq", "pull",
      "--for", "agy-brain-2,role:brain",
      "--consumer", "brain-b",
      "--json",
    ])
    XCTAssertEqual(pullB.status, 0, pullB.stderr)
    let ackB = try runCLI(["mq", "ack", "--consumer", "brain-b", "--all-inflight"])
    XCTAssertEqual(ackB.status, 0, ackB.stderr)

    let readAfterB = try runCLI(["read", "haiyin"])
    XCTAssertEqual(readAfterB.status, 0, readAfterB.stderr)
    XCTAssertFalse(readAfterB.stdout.contains("已存，待大脑读取"), readAfterB.stdout)
  }
}
