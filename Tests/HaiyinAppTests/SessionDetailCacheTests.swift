import XCTest
@testable import HaiyinApp

@MainActor
final class SessionDetailCacheTests: XCTestCase {
  private var tempFiles: [URL] = []

  override func tearDownWithError() throws {
    for u in tempFiles { try? FileManager.default.removeItem(at: u) }
    tempFiles.removeAll()
  }

  private func makeTempFile(_ content: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("t208-\(UUID().uuidString).jsonl")
    try Data(content.utf8).write(to: url)
    tempFiles.append(url)
    return url
  }

  private func page(start: UInt64 = 0, end: UInt64 = 100, count: Int = 2, prefix: String = "m") -> SessionReader.Page {
    let items = (0..<count).map { i in
      TimelineItem(id: i, role: .user, text: "\(prefix)-\(i)", byteOffset: start + UInt64(i * 10))
    }
    return SessionReader.Page(start: start, end: end, items: items)
  }

  func testCacheHitEvictionAndSessionIsolation() {
    let cache = SessionDetailCache(capacity: 6, maxTimelineItems: 50)
    let t0 = Date(timeIntervalSince1970: 1000)
    let t1 = Date(timeIntervalSince1970: 2000)

    for i in 1...6 {
      cache.updateTimeline(page(prefix: "s\(i)"), mtime: t0, for: "/tmp/s\(i).jsonl")
    }
    XCTAssertEqual(cache.count, 6)
    XCTAssertEqual(cache.keysInLRUOrder, (1...6).map { "/tmp/s\($0).jsonl" })

    // 给 s1 写附属信息，确认与 s2 完全隔离
    cache.applyExtrasPatch(.images(["/tmp/a.png"]), for: "/tmp/s1.jsonl")
    cache.applyExtrasPatch(.walkthrough("摘要1"), for: "/tmp/s1.jsonl")
    cache.markExtrasLoaded(mtime: t0, for: "/tmp/s1.jsonl")

    // applyExtrasPatch 不应改 LRU 顺序（s1 仍在最旧位）
    XCTAssertEqual(cache.keysInLRUOrder.first, "/tmp/s1.jsonl")

    // peek 不改 LRU 顺序
    XCTAssertEqual(cache.peek("/tmp/s1.jsonl")?.images, ["/tmp/a.png"])
    XCTAssertEqual(cache.keysInLRUOrder.first, "/tmp/s1.jsonl")

    // get 命中 s1 后把它提到最新位
    let hit1 = cache.get("/tmp/s1.jsonl")
    XCTAssertEqual(hit1?.images, ["/tmp/a.png"])
    XCTAssertEqual(hit1?.walkthrough, "摘要1")
    XCTAssertEqual(hit1?.hasLoadedExtras, true)
    XCTAssertEqual(cache.keysInLRUOrder.last, "/tmp/s1.jsonl")

    // 写入第 7 个会话时，淘汰的是最旧的 s2，而不是刚访问过的 s1
    cache.updateTimeline(page(prefix: "s7"), mtime: t1, for: "/tmp/s7.jsonl")
    XCTAssertEqual(cache.count, 6)
    XCTAssertNil(cache.peek("/tmp/s2.jsonl"))
    XCTAssertNotNil(cache.peek("/tmp/s1.jsonl"))
    XCTAssertNotNil(cache.peek("/tmp/s7.jsonl"))

    // 更新 s1 的时间线时保留已缓存的附属信息（不闪空）且不污染 s3
    cache.updateTimeline(page(count: 3, prefix: "s1-new"), mtime: t1, for: "/tmp/s1.jsonl")
    let updated1 = cache.peek("/tmp/s1.jsonl")
    XCTAssertEqual(updated1?.timeline.items.count, 3)
    XCTAssertEqual(updated1?.images, ["/tmp/a.png"])
    XCTAssertEqual(updated1?.walkthrough, "摘要1")
    XCTAssertEqual(updated1?.lastLoadedMtime, t1)
    XCTAssertEqual(cache.peek("/tmp/s3.jsonl")?.images, [])
    XCTAssertNil(cache.peek("/tmp/s3.jsonl")?.walkthrough)
  }

  func testLateExtrasDiscardedAfterSessionSwitch() async {
    let gateA = AsyncGate()
    let startedA = XCTestExpectation(description: "A started")
    let finishedB = XCTestExpectation(description: "B finished")

    var received: [(file: String, kind: String)] = []
    var completed: [String] = []

    let scheduler = SessionExtrasScheduler { req, deliver in
      if req.session.file == "/tmp/a.jsonl" {
        startedA.fulfill()
        await gateA.wait()
        // 模拟切走后 A 的后台附属信息晚到
        deliver(.images(["/tmp/from-a.png"]))
        deliver(.walkthrough("A 的文档"))
      } else {
        deliver(.images(["/tmp/from-b.png"]))
        finishedB.fulfill()
      }
    }
    scheduler.configure(
      onPatch: { file, patch in
        switch patch {
        case .images(let list): received.append((file, "images:\(list.joined(separator: ","))"))
        case .walkthrough(let w): received.append((file, "walk:\(w ?? "")"))
        default: break
        }
      },
      onComplete: { file, _ in
        completed.append(file)
      }
    )

    let sessionA = SessionRef(tool: "claude", id: "a", file: "/tmp/a.jsonl")
    let sessionB = SessionRef(tool: "claude", id: "b", file: "/tmp/b.jsonl")

    scheduler.activate(file: sessionA.file)
    scheduler.schedule(.init(session: sessionA, baseDir: "", mtime: Date(timeIntervalSince1970: 10), timelineItems: []))
    await fulfillment(of: [startedA], timeout: 2)

    // 快速切到 B，再放行 A 的晚到结果
    scheduler.activate(file: sessionB.file)
    scheduler.schedule(.init(session: sessionB, baseDir: "", mtime: Date(timeIntervalSince1970: 20), timelineItems: []))
    await gateA.open()
    await fulfillment(of: [finishedB], timeout: 2)
    try? await Task.sleep(for: .milliseconds(40))

    XCTAssertEqual(received.map(\.file), ["/tmp/b.jsonl"])
    XCTAssertEqual(received.map(\.kind), ["images:/tmp/from-b.png"])
    XCTAssertEqual(completed, ["/tmp/b.jsonl"])
  }

  func testOldTaskCleanupAfterFileSwitchDoesNotCancelNewSession() async {
    let finishedB = XCTestExpectation(description: "B receives extras after A cleanup")
    var received: [(file: String, images: [String])] = []
    var completed: [String] = []

    let scheduler = SessionExtrasScheduler { req, deliver in
      deliver(.images(["/tmp/img-\(req.session.id).png"]))
      if req.session.file == "/tmp/b.jsonl" {
        finishedB.fulfill()
      }
    }
    scheduler.configure(
      onPatch: { file, patch in
        if case .images(let imgs) = patch {
          received.append((file, imgs))
        }
      },
      onComplete: { file, _ in
        completed.append(file)
      }
    )

    let sessionA = SessionRef(tool: "claude", id: "a", file: "/tmp/a.jsonl")
    let sessionB = SessionRef(tool: "claude", id: "b", file: "/tmp/b.jsonl")

    // 先激活 A，再换文件激活 B，随后模拟旧 A 的 .task defer 退出清理
    let tokenA = scheduler.activate(file: sessionA.file)
    let tokenB = scheduler.activate(file: sessionB.file)
    scheduler.cancel(generation: tokenA)

    // B 仍处于激活状态，可正常调度并收到结果
    XCTAssertEqual(scheduler.activeFile, sessionB.file)
    scheduler.schedule(.init(session: sessionB, baseDir: "", mtime: Date(timeIntervalSince1970: 30), timelineItems: []))
    await fulfillment(of: [finishedB], timeout: 2)
    try? await Task.sleep(for: .milliseconds(20))

    XCTAssertEqual(received.map(\.file), ["/tmp/b.jsonl"])
    XCTAssertEqual(received.map(\.images), [["/tmp/img-b.png"]])
    XCTAssertEqual(completed, ["/tmp/b.jsonl"])

    // 只有当前活跃令牌 B 的退出清理才会清空 activeFile
    scheduler.cancel(generation: tokenB)
    XCTAssertNil(scheduler.activeFile)
  }

  func testExtrasSchedulerCoalescesBurstAndRunsAtMostOne() async {
    let gateFirst = AsyncGate()
    let firstStarted = XCTestExpectation(description: "first run started")
    let secondFinished = XCTestExpectation(description: "coalesced second run finished")

    var activeRuns = 0
    var maxConcurrentRuns = 0
    var startedMtimes: [TimeInterval] = []
    var completedMtimes: [TimeInterval] = []

    let scheduler = SessionExtrasScheduler { req, deliver in
      activeRuns += 1
      maxConcurrentRuns = max(maxConcurrentRuns, activeRuns)
      let ts = req.mtime?.timeIntervalSince1970 ?? -1
      startedMtimes.append(ts)
      if ts == 1 {
        firstStarted.fulfill()
        await gateFirst.wait()
      }
      deliver(.walkthrough("v\(Int(ts))"))
      activeRuns -= 1
    }
    scheduler.configure(
      onPatch: { _, _ in },
      onComplete: { _, mtime in
        let ts = mtime?.timeIntervalSince1970 ?? -1
        completedMtimes.append(ts)
        if ts == 4 { secondFinished.fulfill() }
      }
    )

    let s = SessionRef(tool: "claude", id: "a", file: "/tmp/busy.jsonl")
    scheduler.activate(file: s.file)
    scheduler.schedule(.init(session: s, baseDir: "", mtime: Date(timeIntervalSince1970: 1), timelineItems: []))
    await fulfillment(of: [firstStarted], timeout: 2)

    // 第一轮还在跑，连续收到 3 次变化：不并发堆积，只记最后一笔（mtime=4）
    scheduler.schedule(.init(session: s, baseDir: "", mtime: Date(timeIntervalSince1970: 2), timelineItems: []))
    scheduler.schedule(.init(session: s, baseDir: "", mtime: Date(timeIntervalSince1970: 3), timelineItems: []))
    scheduler.schedule(.init(session: s, baseDir: "", mtime: Date(timeIntervalSince1970: 4), timelineItems: []))

    await gateFirst.open()
    await fulfillment(of: [secondFinished], timeout: 2)
    try? await Task.sleep(for: .milliseconds(30))

    XCTAssertEqual(maxConcurrentRuns, 1)
    XCTAssertEqual(startedMtimes, [1, 4])
    XCTAssertEqual(completedMtimes, [1, 4])
  }

  func testTrimmedPageUpdatesStartAndAllowsContinuedPaging() throws {
    let lines = (0..<40).map { i in
      "{\"type\":\"user\",\"message\":{\"content\":\"第\(i)条消息，用来测试缓存裁剪与继续上翻\"}}\n"
    }
    let url = try makeTempFile(lines.joined())
    let session = SessionRef(tool: "claude", id: "trim", file: url.path)

    // 全量加载（上翻到头）
    var full = try SessionReader.page(session, baseDir: "", bytes: 180)
    while full.start > 0 {
      let prev = try SessionReader.page(session, baseDir: "", before: full.start, bytes: 180)
      full.prepend(prev)
    }
    XCTAssertEqual(full.items.count, 40)

    // 存入上限 10 条的缓存：应裁成最近 10 条，并且 start 同步推进到第 30 条的行首偏移
    let cache = SessionDetailCache(capacity: 6, maxTimelineItems: 10)
    cache.updateTimeline(full, mtime: nil, for: url.path)

    var cached = try XCTUnwrap(cache.get(url.path)?.timeline)
    XCTAssertEqual(cached.items.count, 10)
    XCTAssertGreaterThan(cached.start, 0)
    XCTAssertEqual(cached.start, cached.items.first?.byteOffset)
    XCTAssertEqual(cached.items.map(\.text), full.items.suffix(10).map(\.text))

    // 从裁剪后的 start 继续上翻直到头：拼出来的全部消息必须与完整会话 100% 一致
    while cached.start > 0 {
      let prev = try SessionReader.page(session, baseDir: "", before: cached.start, bytes: 180)
      XCTAssertEqual(prev.end, cached.start)
      cached.prepend(prev)
    }
    XCTAssertEqual(cached.items.map(\.text), full.items.map(\.text))
  }

  func testTrimmedPageDoesNotSplitItemsFromSameJSONLLine() throws {
    // 第 1 行普通 user，第 2 行 assistant 同时产生 text + tool_use（同一字节偏移），第 3 行 user
    let line0 = "{\"type\":\"user\",\"message\":{\"content\":\"开头\"}}\n"
    let line1 = #"{"type":"assistant","message":{"content":[{"type":"text","text":"先读文件"},{"type":"tool_use","id":"t1","name":"Read","input":{"file_path":"/tmp/x.swift"}}]}}"# + "\n"
    let line2 = "{\"type\":\"user\",\"message\":{\"content\":\"结尾\"}}\n"
    let url = try makeTempFile(line0 + line1 + line2)
    let session = SessionRef(tool: "claude", id: "same-line", file: url.path)

    let full = try SessionReader.page(session, baseDir: "")
    // 4 条：user("开头"), reply("先读文件"), tools(Read), user("结尾")
    XCTAssertEqual(full.items.count, 4)
    XCTAssertEqual(full.items[1].byteOffset, full.items[2].byteOffset)

    // 裁成最多 2 条：target=2 恰好落在 line1 的第 2 条 item（tools），不能在 line1 中间切开
    var trimmed = full.trimmedToTail(maxItems: 2)
    XCTAssertEqual(trimmed.items.map(\.role), [.user])
    XCTAssertEqual(trimmed.items.map(\.text), ["结尾"])
    XCTAssertEqual(trimmed.start, UInt64((line0 + line1).utf8.count))

    // 从裁剪后的 start 上翻，能完整拿回 line0 和 line1 的两条消息，不丢不重
    let earlier = try SessionReader.page(session, baseDir: "", before: trimmed.start)
    trimmed.prepend(earlier)
    XCTAssertEqual(trimmed.items.count, 4)
    XCTAssertEqual(trimmed.items.map(\.role), [.user, .reply, .tools, .user])
    XCTAssertEqual(trimmed.items[1].text, "先读文件")
  }

  func testTimelineSyncNeedsReloadChecksMtimeAndFileSize() {
    let t0 = Date(timeIntervalSince1970: 1000)
    let t1 = Date(timeIntervalSince1970: 1001)

    // 文件型会话：mtime 相同但 fileSize > loadedEnd（半行截断或同 tick 追加）→ 必须重读
    XCTAssertTrue(
      SessionTimelineSync.needsReload(
        currentMtime: t0,
        lastLoadedMtime: t0,
        currentSize: 256,
        loadedEnd: 200,
        isOpenCode: false
      )
    )

    // 文件型会话：fileSize < loadedEnd（文件被重写或截断）→ 必须重读
    XCTAssertTrue(
      SessionTimelineSync.needsReload(
        currentMtime: t0,
        lastLoadedMtime: t0,
        currentSize: 120,
        loadedEnd: 200,
        isOpenCode: false
      )
    )

    // 文件型会话：首次尚未加载（loadedEnd == nil）→ 必须重读
    XCTAssertTrue(
      SessionTimelineSync.needsReload(
        currentMtime: t0,
        lastLoadedMtime: t0,
        currentSize: 200,
        loadedEnd: nil,
        isOpenCode: false
      )
    )

    // 文件型会话：mtime 变化 → 必须重读
    XCTAssertTrue(
      SessionTimelineSync.needsReload(
        currentMtime: t1,
        lastLoadedMtime: t0,
        currentSize: 200,
        loadedEnd: 200,
        isOpenCode: false
      )
    )

    // 文件型会话：mtime 与 fileSize 均一致 → 跳过
    XCTAssertFalse(
      SessionTimelineSync.needsReload(
        currentMtime: t0,
        lastLoadedMtime: t0,
        currentSize: 200,
        loadedEnd: 200,
        isOpenCode: false
      )
    )

    // OpenCode 会话仅按 mtime 判断（不看字节大小）
    XCTAssertFalse(
      SessionTimelineSync.needsReload(
        currentMtime: t0,
        lastLoadedMtime: t0,
        currentSize: 999,
        loadedEnd: 0,
        isOpenCode: true
      )
    )
    XCTAssertTrue(
      SessionTimelineSync.needsReload(
        currentMtime: t1,
        lastLoadedMtime: t0,
        currentSize: 0,
        loadedEnd: 0,
        isOpenCode: true
      )
    )
  }

  func testTimelineSyncSettledMtimeDoesNotLockTrailingHalfLine() {
    let t0 = Date(timeIntervalSince1970: 1000)
    let t1 = Date(timeIntervalSince1970: 1001)

    // 尾部存在未闭合半行（currentSize > loadedEnd）：不锁定到 t1，保留旧 t0
    XCTAssertEqual(
      SessionTimelineSync.settledMtime(
        currentMtime: t1,
        previousMtime: t0,
        currentSize: 256,
        loadedEnd: 200,
        isOpenCode: false
      ),
      t0
    )

    // 同 tick 二次写入且有半行（previousMtime == currentMtime）：退回 nil，确保下轮补读
    XCTAssertNil(
      SessionTimelineSync.settledMtime(
        currentMtime: t1,
        previousMtime: t1,
        currentSize: 256,
        loadedEnd: 200,
        isOpenCode: false
      )
    )

    // 完整读到文件尾（currentSize == loadedEnd）：正常记录 currentMtime
    XCTAssertEqual(
      SessionTimelineSync.settledMtime(
        currentMtime: t1,
        previousMtime: t0,
        currentSize: 256,
        loadedEnd: 256,
        isOpenCode: false
      ),
      t1
    )

    // OpenCode 会话直接记录 currentMtime
    XCTAssertEqual(
      SessionTimelineSync.settledMtime(
        currentMtime: t1,
        previousMtime: t0,
        currentSize: 256,
        loadedEnd: 0,
        isOpenCode: true
      ),
      t1
    )
  }
}

private actor AsyncGate {
  private var opened = false
  private var waiters: [CheckedContinuation<Void, Never>] = []

  func wait() async {
    if opened { return }
    await withCheckedContinuation { cont in
      waiters.append(cont)
    }
  }

  func open() {
    opened = true
    let list = waiters
    waiters.removeAll()
    for w in list { w.resume() }
  }
}
