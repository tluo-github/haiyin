import Foundation
import OSLog
import SQLite3

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// 存储在 SQLite `events` 表中的事件记录（兼容原有 `HaiyinEventRecord` + 行号 ID）
public struct StoredHaiyinEvent: Codable, Equatable, Hashable, Sendable {
  public var id: Int
  public var ts: String
  public var tsEpoch: Double
  public var day: String
  public var kind: String
  public var project: String?
  public var task: String?
  public var agent: String?
  public var by: String?
  public var commit: String?
  public var text: String?

  public init(
    id: Int,
    ts: String,
    tsEpoch: Double,
    day: String,
    kind: String,
    project: String? = nil,
    task: String? = nil,
    agent: String? = nil,
    by: String? = nil,
    commit: String? = nil,
    text: String? = nil
  ) {
    self.id = id
    self.ts = ts
    self.tsEpoch = tsEpoch
    self.day = day
    self.kind = kind
    self.project = project
    self.task = task
    self.agent = agent
    self.by = by
    self.commit = commit
    self.text = text
  }
}

public struct StoredChatMessage: Codable, Equatable, Sendable {
  public var room: String
  public var kind: ChatKind
  public var seq: Int
  public var message: ChatMessage
  public var bodyText: String?

  public init(room: String, kind: ChatKind, seq: Int, message: ChatMessage, bodyText: String? = nil) {
    self.room = room
    self.kind = kind
    self.seq = seq
    self.message = message
    self.bodyText = bodyText
  }
}

/// SQLite `session_files` 表缓存记录（文件级元数据 + 全量 token 汇总 + 增量解析游标）
public struct CachedSessionFile: Equatable, Hashable, Sendable {
  public var path: String
  public var tool: AITool
  public var mtime: Double
  public var size: UInt64
  public var subagentSig: String
  public var cwd: String?
  public var sessionId: String?
  public var inputTokens: Int
  public var outputTokens: Int
  public var cacheReadTokens: Int
  public var cacheWriteTokens: Int
  public var cacheWrite5mTokens: Int
  public var cacheWrite1hTokens: Int
  public var reasoningTokens: Int
  public var turns: Int
  public var model: String?
  public var hasUsage: Bool
  public var parsedOffset: UInt64
  public var lastDedupeKey: String?

  public init(
    path: String,
    tool: AITool,
    mtime: Double,
    size: UInt64,
    subagentSig: String = "",
    cwd: String? = nil,
    sessionId: String? = nil,
    inputTokens: Int = 0,
    outputTokens: Int = 0,
    cacheReadTokens: Int = 0,
    cacheWriteTokens: Int = 0,
    cacheWrite5mTokens: Int = 0,
    cacheWrite1hTokens: Int = 0,
    reasoningTokens: Int = 0,
    turns: Int = 0,
    model: String? = nil,
    hasUsage: Bool = false,
    parsedOffset: UInt64 = 0,
    lastDedupeKey: String? = nil
  ) {
    self.path = path
    self.tool = tool
    self.mtime = mtime
    self.size = size
    self.subagentSig = subagentSig
    self.cwd = cwd
    self.sessionId = sessionId
    self.inputTokens = inputTokens
    self.outputTokens = outputTokens
    self.cacheReadTokens = cacheReadTokens
    self.cacheWriteTokens = cacheWriteTokens
    self.cacheWrite5mTokens = cacheWrite5mTokens
    self.cacheWrite1hTokens = cacheWrite1hTokens
    self.reasoningTokens = reasoningTokens
    self.turns = turns
    self.model = model
    self.hasUsage = hasUsage
    self.parsedOffset = parsedOffset
    self.lastDedupeKey = lastDedupeKey
  }
}

/// SQLite `session_daily_tokens` 表记录（单会话按自然日切片）
public struct SessionDailyTokenRow: Equatable, Hashable, Sendable {
  public var day: String
  public var inputTokens: Int
  public var outputTokens: Int
  public var cacheReadTokens: Int
  public var cacheWriteTokens: Int
  public var turns: Int

  public init(
    day: String,
    inputTokens: Int = 0,
    outputTokens: Int = 0,
    cacheReadTokens: Int = 0,
    cacheWriteTokens: Int = 0,
    turns: Int = 0
  ) {
    self.day = day
    self.inputTokens = max(0, inputTokens)
    self.outputTokens = max(0, outputTokens)
    self.cacheReadTokens = max(0, cacheReadTokens)
    self.cacheWriteTokens = max(0, cacheWriteTokens)
    self.turns = max(0, turns)
  }

  public var totalTokens: Int {
    inputTokens + outputTokens + cacheReadTokens + cacheWriteTokens
  }
}

/// 海印运行时 SQLite 数据库（`~/.haiyin/haiyin.sqlite`，WAL 模式，零第三方依赖）。
/// 管理六张核心表：`events`、`members`、`session_files`、`session_daily_tokens`、`roles`、`skills`。
public final class HaiyinDatabase: @unchecked Sendable {
  private static let log = Logger(subsystem: "local.luotao.haiyin", category: "HaiyinDatabase")
  private static let registryLock = NSLock()
  nonisolated(unsafe) private static var instances: [String: HaiyinDatabase] = [:]

  /// 获取当前 `HaiyinPaths.base` 对应的数据库实例（支持 `HAIYIN_BASE_DIR` 测试隔离）
  public static func shared() throws -> HaiyinDatabase {
    try open(path: HaiyinPaths.databaseFile)
  }

  public static func open(path: String) throws -> HaiyinDatabase {
    let std = (HaiyinPaths.expand(path) as NSString).standardizingPath
    registryLock.lock()
    if let existing = instances[std] {
      registryLock.unlock()
      return existing
    }
    registryLock.unlock()

    let db = try HaiyinDatabase(path: std)
    registryLock.lock()
    if let raced = instances[std] {
      registryLock.unlock()
      return raced
    }
    instances[std] = db
    registryLock.unlock()
    return db
  }

  /// 关闭并清空缓存连接（仅单测隔离清理用）
  public static func resetConnections() {
    registryLock.lock()
    let all = Array(instances.values)
    instances.removeAll()
    registryLock.unlock()
    for inst in all {
      inst.close()
    }
  }

  public let path: String
  private let lock = NSLock()
  private var db: OpaquePointer?
  private var localWriteCounter: Int64 = 0
  /// 缓存最近一次 `chatsChangeStamp()`：全库无任何写入时直接 O(1) 短路返回
  private var lastDbStampForChats: String = ""
  private var lastChatsStamp: String = ""

  static let currentSchemaVersion = "6"

  private init(path: String) throws {
    self.path = path
    let dir = (path as NSString).deletingLastPathComponent
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)

    var handle: OpaquePointer?
    let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
    let rc = sqlite3_open_v2(path, &handle, flags, nil)
    guard rc == SQLITE_OK, let handle else {
      let msg = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "sqlite3_open_v2 failed (\(rc))"
      if let handle { sqlite3_close(handle) }
      throw HaiyinError.invalidArgument("无法打开数据库 \(path)：\(msg)")
    }
    self.db = handle

    try execLocked("""
      PRAGMA journal_mode = WAL;
      PRAGMA synchronous = NORMAL;
      PRAGMA busy_timeout = 5000;
      PRAGMA temp_store = MEMORY;
      """)
    try createTablesLocked()
  }

  deinit {
    close()
  }

  private func close() {
    lock.lock()
    defer { lock.unlock() }
    if let handle = db {
      sqlite3_close_v2(handle)
      db = nil
    }
  }

  private func createTablesLocked() throws {
    try execLocked("""
      CREATE TABLE IF NOT EXISTS meta (
        key TEXT PRIMARY KEY,
        value TEXT NOT NULL
      );

      CREATE TABLE IF NOT EXISTS events (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        ts TEXT NOT NULL,
        ts_epoch REAL NOT NULL,
        day TEXT NOT NULL,
        kind TEXT NOT NULL,
        project TEXT,
        task TEXT,
        agent TEXT,
        by_name TEXT,
        commit_hash TEXT,
        text TEXT
      );
      CREATE INDEX IF NOT EXISTS idx_events_ts ON events(ts_epoch);
      CREATE INDEX IF NOT EXISTS idx_events_kind_proj_task ON events(kind, project, task);
      CREATE INDEX IF NOT EXISTS idx_events_day ON events(day);

      CREATE TABLE IF NOT EXISTS members (
        id TEXT PRIMARY KEY,
        sort_order INTEGER NOT NULL DEFAULT 0,
        name TEXT NOT NULL,
        tool TEXT NOT NULL,
        session_id TEXT,
        session_file TEXT,
        conversation_id TEXT,
        path TEXT NOT NULL,
        project TEXT,
        task TEXT,
        role TEXT NOT NULL,
        account TEXT,
        model TEXT,
        port INTEGER,
        updated_at TEXT NOT NULL,
        auto_named INTEGER
      );

      CREATE TABLE IF NOT EXISTS session_files (
        path TEXT PRIMARY KEY,
        tool TEXT NOT NULL,
        mtime REAL NOT NULL,
        size INTEGER NOT NULL,
        subagent_sig TEXT NOT NULL DEFAULT '',
        cwd TEXT,
        session_id TEXT,
        input_tokens INTEGER NOT NULL DEFAULT 0,
        output_tokens INTEGER NOT NULL DEFAULT 0,
        cache_read_tokens INTEGER NOT NULL DEFAULT 0,
        cache_write_tokens INTEGER NOT NULL DEFAULT 0,
        turns INTEGER NOT NULL DEFAULT 0,
        model TEXT,
        has_usage INTEGER NOT NULL DEFAULT 0,
        reasoning_tokens INTEGER NOT NULL DEFAULT 0,
        cache_write_5m_tokens INTEGER NOT NULL DEFAULT 0,
        cache_write_1h_tokens INTEGER NOT NULL DEFAULT 0,
        parsed_offset INTEGER NOT NULL DEFAULT 0,
        last_dedupe_key TEXT
      );
      CREATE INDEX IF NOT EXISTS idx_session_files_tool_mtime ON session_files(tool, mtime);

      CREATE TABLE IF NOT EXISTS session_daily_tokens (
        path TEXT NOT NULL,
        day TEXT NOT NULL,
        input_tokens INTEGER NOT NULL DEFAULT 0,
        output_tokens INTEGER NOT NULL DEFAULT 0,
        cache_read_tokens INTEGER NOT NULL DEFAULT 0,
        cache_write_tokens INTEGER NOT NULL DEFAULT 0,
        turns INTEGER NOT NULL DEFAULT 0,
        PRIMARY KEY (path, day)
      );
      CREATE INDEX IF NOT EXISTS idx_session_daily_day ON session_daily_tokens(day);

      CREATE TABLE IF NOT EXISTS roles (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        summary TEXT NOT NULL DEFAULT '',
        project TEXT,
        color TEXT NOT NULL DEFAULT 'cyan',
        is_brain INTEGER NOT NULL DEFAULT 0,
        rule_files_json TEXT NOT NULL DEFAULT '[]',
        prompt TEXT NOT NULL DEFAULT '',
        tools_json TEXT NOT NULL DEFAULT '["claude","agy","codex","opencode"]',
        codex_yolo INTEGER NOT NULL DEFAULT 1,
        enabled INTEGER NOT NULL DEFAULT 1,
        is_builtin INTEGER NOT NULL DEFAULT 0,
        sort_order INTEGER NOT NULL DEFAULT 0,
        updated_at TEXT NOT NULL
      );
      CREATE INDEX IF NOT EXISTS idx_roles_project ON roles(project);

      CREATE TABLE IF NOT EXISTS skills (
        name TEXT PRIMARY KEY,
        source_path TEXT NOT NULL,
        installed_at TEXT NOT NULL
      );

      CREATE TABLE IF NOT EXISTS chat_rooms (
        room TEXT NOT NULL,
        kind TEXT NOT NULL,
        meta_json TEXT NOT NULL,
        updated_at TEXT NOT NULL,
        PRIMARY KEY (room, kind)
      );
      CREATE TABLE IF NOT EXISTS chat_messages (
        room TEXT NOT NULL,
        kind TEXT NOT NULL,
        seq INTEGER NOT NULL,
        ts TEXT NOT NULL,
        message_json TEXT NOT NULL,
        body_text TEXT,
        PRIMARY KEY (room, kind, seq)
      );
      CREATE INDEX IF NOT EXISTS idx_chat_messages_room_seq ON chat_messages(room, kind, seq);

      CREATE TABLE IF NOT EXISTS asks (
        id TEXT PRIMARY KEY,
        project TEXT NOT NULL,
        task TEXT,
        asker TEXT NOT NULL,
        created_at TEXT NOT NULL,
        question TEXT NOT NULL,
        options_json TEXT NOT NULL DEFAULT '[]',
        images_json TEXT NOT NULL DEFAULT '[]',
        multi INTEGER NOT NULL DEFAULT 0,
        status TEXT NOT NULL DEFAULT 'open',
        answer TEXT,
        resolved_at TEXT
      );
      CREATE INDEX IF NOT EXISTS idx_asks_project_status ON asks(project, status);
      """)
    try migrateSessionFilesColumnsLocked()
    try setMetaLocked("schema_version", value: Self.currentSchemaVersion)
  }

  /// v6 迁移：`session_files` 补齐分项列与增量游标列，并令旧版缓存失效一次以重算补齐分项
  private func migrateSessionFilesColumnsLocked() throws {
    var existingCols = Set<String>()
    if let stmt = try? prepareLocked("PRAGMA table_info(session_files);") {
      defer { sqlite3_finalize(stmt) }
      while sqlite3_step(stmt) == SQLITE_ROW {
        if let name = columnString(stmt, index: 1) {
          existingCols.insert(name)
        }
      }
    }
    let additions: [(String, String)] = [
      ("reasoning_tokens", "INTEGER NOT NULL DEFAULT 0"),
      ("cache_write_5m_tokens", "INTEGER NOT NULL DEFAULT 0"),
      ("cache_write_1h_tokens", "INTEGER NOT NULL DEFAULT 0"),
      ("parsed_offset", "INTEGER NOT NULL DEFAULT 0"),
      ("last_dedupe_key", "TEXT"),
    ]
    for (col, ddl) in additions where !existingCols.contains(col) {
      try execLocked("ALTER TABLE session_files ADD COLUMN \(col) \(ddl);")
    }
    // 旧 schema（< 6）的记录缺少新增分项和 parsed_offset，重置元数据让下次读取自然重算（保留 cwd）
    if let prev = getMetaLocked("schema_version"), (Int(prev) ?? 0) < 6 {
      try execLocked("""
        UPDATE session_files
        SET mtime = -1, size = 0, parsed_offset = 0, last_dedupe_key = NULL
        WHERE subagent_sig != '__cwd_only__';
        DELETE FROM session_daily_tokens;
        """)
    }
  }

  // MARK: - 底层执行辅助

  private func execLocked(_ sql: String) throws {
    guard let db else { throw HaiyinError.invalidArgument("数据库已关闭") }
    var errMsg: UnsafeMutablePointer<CChar>?
    let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
    if rc != SQLITE_OK {
      let msg = errMsg.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(db))
      if let errMsg { sqlite3_free(errMsg) }
      throw HaiyinError.invalidArgument("SQL 执行失败(\(rc))：\(msg)")
    }
  }

  private func prepareLocked(_ sql: String) throws -> OpaquePointer {
    guard let db else { throw HaiyinError.invalidArgument("数据库已关闭") }
    var stmt: OpaquePointer?
    let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
    guard rc == SQLITE_OK, let stmt else {
      let msg = String(cString: sqlite3_errmsg(db))
      throw HaiyinError.invalidArgument("SQL 准备失败(\(rc))：\(msg)")
    }
    return stmt
  }

  private func inImmediateTransactionLocked<T>(_ body: () throws -> T) throws -> T {
    try execLocked("BEGIN IMMEDIATE;")
    do {
      let result = try body()
      try execLocked("COMMIT;")
      localWriteCounter &+= 1
      return result
    } catch {
      try? execLocked("ROLLBACK;")
      throw error
    }
  }

  private func getMetaLocked(_ key: String) -> String? {
    guard let stmt = try? prepareLocked("SELECT value FROM meta WHERE key = ?1;") else { return nil }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, key, -1, sqliteTransient)
    guard sqlite3_step(stmt) == SQLITE_ROW, let cstr = sqlite3_column_text(stmt, 0) else { return nil }
    return String(cString: cstr)
  }

  private func setMetaLocked(_ key: String, value: String) throws {
    let stmt = try prepareLocked("INSERT INTO meta(key, value) VALUES(?1, ?2) ON CONFLICT(key) DO UPDATE SET value = excluded.value;")
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, key, -1, sqliteTransient)
    sqlite3_bind_text(stmt, 2, value, -1, sqliteTransient)
    let rc = sqlite3_step(stmt)
    guard rc == SQLITE_DONE else {
      throw HaiyinError.invalidArgument("写入 meta 失败(\(rc))")
    }
  }

  private func bindOptionalText(_ stmt: OpaquePointer, index: Int32, value: String?) {
    if let value {
      sqlite3_bind_text(stmt, index, value, -1, sqliteTransient)
    } else {
      sqlite3_bind_null(stmt, index)
    }
  }

  private func bindOptionalInt(_ stmt: OpaquePointer, index: Int32, value: Int?) {
    if let value {
      sqlite3_bind_int64(stmt, index, Int64(value))
    } else {
      sqlite3_bind_null(stmt, index)
    }
  }

  private func columnString(_ stmt: OpaquePointer, index: Int32) -> String? {
    guard sqlite3_column_type(stmt, index) != SQLITE_NULL,
          let ptr = sqlite3_column_text(stmt, index) else { return nil }
    return String(cString: ptr)
  }

  private func columnInt(_ stmt: OpaquePointer, index: Int32) -> Int? {
    guard sqlite3_column_type(stmt, index) != SQLITE_NULL else { return nil }
    return Int(sqlite3_column_int64(stmt, index))
  }

  /// 数据库变更指纹（融合跨进程 `PRAGMA data_version` 与本进程写计数），用于极轻量轮询判变
  public func changeStamp() -> String {
    lock.lock()
    defer { lock.unlock() }
    return changeStampLocked()
  }

  private func changeStampLocked() -> String {
    var dataVer: Int64 = 0
    if let stmt = try? prepareLocked("PRAGMA data_version;") {
      if sqlite3_step(stmt) == SQLITE_ROW {
        dataVer = sqlite3_column_int64(stmt, 0)
      }
      sqlite3_finalize(stmt)
    }
    return "\(dataVer):\(localWriteCounter)"
  }

  /// 对单条 SELECT 查询的结果做 64-bit FNV-1a 内容哈希（直接扫 SQLite C 字节缓冲区，零 String 分配）
  private func hashQueryLocked(_ sql: String, columnCount: Int32) -> (rows: Int, hash: UInt64) {
    guard let stmt = try? prepareLocked(sql) else { return (0, 0) }
    defer { sqlite3_finalize(stmt) }
    var h: UInt64 = 14_695_981_039_346_656_037
    let prime: UInt64 = 1_099_511_628_211
    var rowCount = 0
    while sqlite3_step(stmt) == SQLITE_ROW {
      rowCount += 1
      for col in 0..<columnCount {
        let colType = sqlite3_column_type(stmt, col)
        h ^= UInt64(colType)
        h &*= prime
        switch colType {
        case SQLITE_NULL:
          break
        case SQLITE_INTEGER:
          let v = UInt64(bitPattern: sqlite3_column_int64(stmt, col))
          h ^= v
          h &*= prime
        default:
          let len = Int(sqlite3_column_bytes(stmt, col))
          h ^= UInt64(len)
          h &*= prime
          if len > 0, let ptr = sqlite3_column_text(stmt, col) {
            for i in 0..<len {
              h ^= UInt64(ptr[i])
              h &*= prime
            }
          }
        }
        h ^= 0x1f
        h &*= prime
      }
      h ^= 0x1e
      h &*= prime
    }
    return (rowCount, h)
  }

  /// 仅反映 `members` 表内容的精确指纹（按全列内容哈希，等长修改或未改 updated_at 也能立即感知）
  public func membersChangeStamp() -> String {
    lock.lock()
    defer { lock.unlock() }
    let r = hashQueryLocked("""
      SELECT id, sort_order, name, tool, session_id, session_file, conversation_id,
             path, project, task, role, account, model, port, updated_at, auto_named
      FROM members
      ORDER BY sort_order ASC, id ASC;
      """, columnCount: 16)
    return "\(r.rows):\(String(r.hash, radix: 16))"
  }

  /// 供群聊轮询使用的数据库指纹：覆盖 `members`、`chat_rooms`、`chat_messages`、`asks` 四张表的真实内容；
  /// `mq` / `events` 等其他表写入不会改变此指纹；全库无任何写入时通过 `changeStampLocked()` 直接短路返回缓存。
  public func chatsChangeStamp() -> String {
    lock.lock()
    defer { lock.unlock() }
    let dbStamp = changeStampLocked()
    if !lastChatsStamp.isEmpty && dbStamp == lastDbStampForChats {
      return lastChatsStamp
    }
    let m = hashQueryLocked("""
      SELECT id, sort_order, name, tool, session_id, session_file, conversation_id,
             path, project, task, role, account, model, port, updated_at, auto_named
      FROM members
      ORDER BY sort_order ASC, id ASC;
      """, columnCount: 16)
    let r = hashQueryLocked("""
      SELECT room, kind, meta_json, updated_at
      FROM chat_rooms
      ORDER BY room ASC, kind ASC;
      """, columnCount: 4)
    let msg = hashQueryLocked("""
      SELECT room, kind, seq, ts, message_json, body_text
      FROM chat_messages
      ORDER BY room ASC, kind ASC, seq ASC;
      """, columnCount: 6)
    let a = hashQueryLocked("""
      SELECT id, project, task, asker, created_at, question, options_json, images_json,
             multi, status, answer, resolved_at
      FROM asks
      ORDER BY id ASC;
      """, columnCount: 12)
    let stamp = "m=\(m.rows):\(String(m.hash, radix: 16))|r=\(r.rows):\(String(r.hash, radix: 16))|c=\(msg.rows):\(String(msg.hash, radix: 16))|a=\(a.rows):\(String(a.hash, radix: 16))"
    lastDbStampForChats = dbStamp
    lastChatsStamp = stamp
    return stamp
  }

  // MARK: - 日期工具

  public static func dayString(for date: Date, timeZone: TimeZone = .current) -> String {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = timeZone
    let c = cal.dateComponents([.year, .month, .day], from: date)
    return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
  }

  // MARK: - 1. Events 表（协作事件主存储，自动迁移 events.jsonl）

  /// 若尚未迁移且存在历史 `~/.haiyin/events.jsonl`，一次性导入进 SQLite（保留原文件不删）
  public func migrateEventsIfNeeded(legacyFile: String = HaiyinPaths.eventsFile) {
    lock.lock()
    defer { lock.unlock() }
    if getMetaLocked("events_migrated") == "1" { return }

    let fm = FileManager.default
    guard fm.fileExists(atPath: legacyFile),
          let text = try? String(contentsOfFile: legacyFile, encoding: .utf8) else {
      try? setMetaLocked("events_migrated", value: "1")
      return
    }

    let decoder = JSONDecoder()
    var rows: [HaiyinEventRecord] = []
    for line in text.split(separator: "\n") {
      guard let data = line.data(using: .utf8),
            let rec = try? decoder.decode(HaiyinEventRecord.self, from: data) else { continue }
      rows.append(rec)
    }

    do {
      try inImmediateTransactionLocked {
        // 并发双进程检查
        if self.getMetaLocked("events_migrated") == "1" { return }
        let stmt = try self.prepareLocked("""
          INSERT INTO events(ts, ts_epoch, day, kind, project, task, agent, by_name, commit_hash, text)
          VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10);
          """)
        defer { sqlite3_finalize(stmt) }
        for rec in rows {
          let date = HaiyinTime.parse(rec.ts) ?? Date(timeIntervalSince1970: 0)
          let epoch = date.timeIntervalSince1970
          let day = Self.dayString(for: date)
          sqlite3_reset(stmt)
          sqlite3_clear_bindings(stmt)
          sqlite3_bind_text(stmt, 1, rec.ts, -1, sqliteTransient)
          sqlite3_bind_double(stmt, 2, epoch)
          sqlite3_bind_text(stmt, 3, day, -1, sqliteTransient)
          sqlite3_bind_text(stmt, 4, rec.kind, -1, sqliteTransient)
          self.bindOptionalText(stmt, index: 5, value: rec.project)
          self.bindOptionalText(stmt, index: 6, value: rec.task)
          self.bindOptionalText(stmt, index: 7, value: rec.agent)
          self.bindOptionalText(stmt, index: 8, value: rec.by)
          self.bindOptionalText(stmt, index: 9, value: rec.commit)
          self.bindOptionalText(stmt, index: 10, value: rec.text)
          _ = sqlite3_step(stmt)
        }
        try self.setMetaLocked("events_migrated", value: "1")
      }
    } catch {
      Self.log.error("迁移 events.jsonl 失败：\(error.localizedDescription)")
    }
  }

  /// 追加一条协作事件到 SQLite
  @discardableResult
  public func appendEvent(_ rec: HaiyinEventRecord) throws -> Int64 {
    migrateEventsIfNeeded()
    lock.lock()
    defer { lock.unlock() }
    return try inImmediateTransactionLocked {
      let date = HaiyinTime.parse(rec.ts) ?? Date()
      let epoch = date.timeIntervalSince1970
      let day = Self.dayString(for: date)
      let stmt = try self.prepareLocked("""
        INSERT INTO events(ts, ts_epoch, day, kind, project, task, agent, by_name, commit_hash, text)
        VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10);
        """)
      defer { sqlite3_finalize(stmt) }
      sqlite3_bind_text(stmt, 1, rec.ts, -1, sqliteTransient)
      sqlite3_bind_double(stmt, 2, epoch)
      sqlite3_bind_text(stmt, 3, day, -1, sqliteTransient)
      sqlite3_bind_text(stmt, 4, rec.kind, -1, sqliteTransient)
      self.bindOptionalText(stmt, index: 5, value: rec.project)
      self.bindOptionalText(stmt, index: 6, value: rec.task)
      self.bindOptionalText(stmt, index: 7, value: rec.agent)
      self.bindOptionalText(stmt, index: 8, value: rec.by)
      self.bindOptionalText(stmt, index: 9, value: rec.commit)
      self.bindOptionalText(stmt, index: 10, value: rec.text)
      let rc = sqlite3_step(stmt)
      guard rc == SQLITE_DONE, let db = self.db else {
        throw HaiyinError.invalidArgument("写入事件失败(\(rc))")
      }
      return sqlite3_last_insert_rowid(db)
    }
  }

  /// 读取协作事件（默认按 id 升序；给定 limit 时返回最新的 limit 条并保持升序）
  public func loadEvents(limit: Int? = nil, migrateLegacyFile: Bool = true) -> [StoredHaiyinEvent] {
    if migrateLegacyFile { migrateEventsIfNeeded() }
    lock.lock()
    defer { lock.unlock() }

    let sql: String
    if let limit, limit > 0 {
      sql = """
        SELECT id, ts, ts_epoch, day, kind, project, task, agent, by_name, commit_hash, text
        FROM (
          SELECT id, ts, ts_epoch, day, kind, project, task, agent, by_name, commit_hash, text
          FROM events
          ORDER BY id DESC
          LIMIT \(limit)
        )
        ORDER BY id ASC;
        """
    } else {
      sql = """
        SELECT id, ts, ts_epoch, day, kind, project, task, agent, by_name, commit_hash, text
        FROM events
        ORDER BY id ASC;
        """
    }

    guard let stmt = try? prepareLocked(sql) else { return [] }
    defer { sqlite3_finalize(stmt) }

    var out: [StoredHaiyinEvent] = []
    while sqlite3_step(stmt) == SQLITE_ROW {
      let id = Int(sqlite3_column_int64(stmt, 0))
      let ts = columnString(stmt, index: 1) ?? ""
      let epoch = sqlite3_column_double(stmt, 2)
      let day = columnString(stmt, index: 3) ?? ""
      let kind = columnString(stmt, index: 4) ?? ""
      out.append(StoredHaiyinEvent(
        id: id,
        ts: ts,
        tsEpoch: epoch,
        day: day,
        kind: kind,
        project: columnString(stmt, index: 5),
        task: columnString(stmt, index: 6),
        agent: columnString(stmt, index: 7),
        by: columnString(stmt, index: 8),
        commit: columnString(stmt, index: 9),
        text: columnString(stmt, index: 10)
      ))
    }
    return out
  }

  // MARK: - 2. Members 表（成员登记主存储）

  public func isMembersMigrated() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return getMetaLocked("members_migrated") == "1"
  }

  public func membersMigrationSkippedCount() -> Int {
    lock.lock()
    defer { lock.unlock() }
    return Int(getMetaLocked("members_migrated_skipped") ?? "0") ?? 0
  }

  public func saveMigratedMembers(_ members: [MemberRecord], skippedCount: Int) throws {
    lock.lock()
    defer { lock.unlock() }
    try inImmediateTransactionLocked {
      if self.getMetaLocked("members_migrated") == "1" { return }
      try self.replaceMembersLocked(members)
      try self.setMetaLocked("members_migrated", value: "1")
      try self.setMetaLocked("members_migrated_skipped", value: "\(skippedCount)")
    }
  }

  public func loadMembers() throws -> [MemberRecord] {
    lock.lock()
    defer { lock.unlock() }
    return try loadMembersLocked()
  }

  public func saveMembers(_ members: [MemberRecord]) throws {
    lock.lock()
    defer { lock.unlock() }
    try inImmediateTransactionLocked {
      try self.replaceMembersLocked(members)
      try self.setMetaLocked("members_migrated", value: "1")
      try self.setMetaLocked("members_migrated_skipped", value: "0")
    }
  }

  public func updateMembers(_ body: (inout [MemberRecord]) throws -> Void) throws {
    lock.lock()
    defer { lock.unlock() }
    try inImmediateTransactionLocked {
      var list = try self.loadMembersLocked()
      let before = list
      try body(&list)
      if list != before {
        try self.replaceMembersLocked(list)
        try self.setMetaLocked("members_migrated", value: "1")
        try self.setMetaLocked("members_migrated_skipped", value: "0")
      }
    }
  }

  public func hasAnyMembers() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    guard let stmt = try? prepareLocked("SELECT 1 FROM members LIMIT 1;") else { return false }
    defer { sqlite3_finalize(stmt) }
    return sqlite3_step(stmt) == SQLITE_ROW
  }

  private func loadMembersLocked() throws -> [MemberRecord] {
    let stmt = try prepareLocked("""
      SELECT id, name, tool, session_id, session_file, conversation_id, path,
             project, task, role, account, model, port, updated_at, auto_named
      FROM members
      ORDER BY sort_order ASC, id ASC;
      """)
    defer { sqlite3_finalize(stmt) }
    var out: [MemberRecord] = []
    while sqlite3_step(stmt) == SQLITE_ROW {
      guard let id = columnString(stmt, index: 0),
            let name = columnString(stmt, index: 1),
            let path = columnString(stmt, index: 6) else { continue }
      let toolRaw = columnString(stmt, index: 2) ?? AITool.unknown.rawValue
      let roleRaw = columnString(stmt, index: 9) ?? CollabRole.none.rawValue
      let autoInt = columnInt(stmt, index: 14)
      out.append(MemberRecord(
        id: id,
        name: name,
        tool: AITool(rawValue: toolRaw) ?? .unknown,
        sessionId: columnString(stmt, index: 3),
        sessionFile: columnString(stmt, index: 4),
        conversationId: columnString(stmt, index: 5),
        path: path,
        project: columnString(stmt, index: 7),
        task: columnString(stmt, index: 8),
        role: CollabRole(rawValue: roleRaw) ?? .none,
        account: columnString(stmt, index: 10),
        model: columnString(stmt, index: 11),
        port: columnInt(stmt, index: 12),
        updatedAt: columnString(stmt, index: 13) ?? HaiyinTime.nowISO(),
        autoNamed: autoInt.map { $0 != 0 }
      ))
    }
    return out
  }

  private func replaceMembersLocked(_ members: [MemberRecord]) throws {
    try execLocked("DELETE FROM members;")
    let stmt = try prepareLocked("""
      INSERT INTO members(
        id, sort_order, name, tool, session_id, session_file, conversation_id,
        path, project, task, role, account, model, port, updated_at, auto_named
      ) VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16);
      """)
    defer { sqlite3_finalize(stmt) }
    var seen = Set<String>()
    for (idx, m) in members.enumerated() {
      guard seen.insert(m.id).inserted else { continue }
      sqlite3_reset(stmt)
      sqlite3_clear_bindings(stmt)
      sqlite3_bind_text(stmt, 1, m.id, -1, sqliteTransient)
      sqlite3_bind_int64(stmt, 2, Int64(idx))
      sqlite3_bind_text(stmt, 3, m.name, -1, sqliteTransient)
      sqlite3_bind_text(stmt, 4, m.tool.rawValue, -1, sqliteTransient)
      bindOptionalText(stmt, index: 5, value: m.sessionId)
      bindOptionalText(stmt, index: 6, value: m.sessionFile)
      bindOptionalText(stmt, index: 7, value: m.conversationId)
      sqlite3_bind_text(stmt, 8, m.path, -1, sqliteTransient)
      bindOptionalText(stmt, index: 9, value: m.project)
      bindOptionalText(stmt, index: 10, value: m.task)
      sqlite3_bind_text(stmt, 11, m.role.rawValue, -1, sqliteTransient)
      bindOptionalText(stmt, index: 12, value: m.account)
      bindOptionalText(stmt, index: 13, value: m.model)
      bindOptionalInt(stmt, index: 14, value: m.port)
      sqlite3_bind_text(stmt, 15, m.updatedAt, -1, sqliteTransient)
      bindOptionalInt(stmt, index: 16, value: m.autoNamed.map { $0 ? 1 : 0 })
      let rc = sqlite3_step(stmt)
      guard rc == SQLITE_DONE else {
        throw HaiyinError.invalidArgument("写入成员 \(m.id) 失败(\(rc))")
      }
    }
  }

  // MARK: - 3. Session Files & Daily Tokens 缓存表

  public func loadSessionFile(path: String) -> CachedSessionFile? {
    lock.lock()
    defer { lock.unlock() }
    guard let stmt = try? prepareLocked("""
      SELECT path, tool, mtime, size, subagent_sig, cwd, session_id,
             input_tokens, output_tokens, cache_read_tokens, cache_write_tokens,
             turns, model, has_usage,
             reasoning_tokens, cache_write_5m_tokens, cache_write_1h_tokens,
             parsed_offset, last_dedupe_key
      FROM session_files
      WHERE path = ?1;
      """) else { return nil }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, path, -1, sqliteTransient)
    guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
    return decodeSessionFileRow(stmt)
  }

  public func loadSessionFiles(tool: AITool? = nil, modifiedSince: Double? = nil) -> [String: CachedSessionFile] {
    lock.lock()
    defer { lock.unlock() }
    var clauses: [String] = []
    if tool != nil { clauses.append("tool = ?1") }
    if modifiedSince != nil { clauses.append(tool != nil ? "mtime >= ?2" : "mtime >= ?1") }
    let whereSql = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")
    let sql = """
      SELECT path, tool, mtime, size, subagent_sig, cwd, session_id,
             input_tokens, output_tokens, cache_read_tokens, cache_write_tokens,
             turns, model, has_usage,
             reasoning_tokens, cache_write_5m_tokens, cache_write_1h_tokens,
             parsed_offset, last_dedupe_key
      FROM session_files
      \(whereSql);
      """
    guard let stmt = try? prepareLocked(sql) else { return [:] }
    defer { sqlite3_finalize(stmt) }
    var idx: Int32 = 1
    if let tool {
      sqlite3_bind_text(stmt, idx, tool.rawValue, -1, sqliteTransient)
      idx += 1
    }
    if let modifiedSince {
      sqlite3_bind_double(stmt, idx, modifiedSince)
    }
    var out: [String: CachedSessionFile] = [:]
    while sqlite3_step(stmt) == SQLITE_ROW {
      let row = decodeSessionFileRow(stmt)
      out[row.path] = row
    }
    return out
  }

  public func upsertSessionFile(_ file: CachedSessionFile, daily: [SessionDailyTokenRow]) {
    lock.lock()
    defer { lock.unlock() }
    try? inImmediateTransactionLocked {
      let stmt = try self.prepareLocked("""
        INSERT INTO session_files(
          path, tool, mtime, size, subagent_sig, cwd, session_id,
          input_tokens, output_tokens, cache_read_tokens, cache_write_tokens,
          turns, model, has_usage,
          reasoning_tokens, cache_write_5m_tokens, cache_write_1h_tokens,
          parsed_offset, last_dedupe_key
        ) VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?18, ?19)
        ON CONFLICT(path) DO UPDATE SET
          tool = excluded.tool,
          mtime = excluded.mtime,
          size = excluded.size,
          subagent_sig = excluded.subagent_sig,
          cwd = COALESCE(excluded.cwd, session_files.cwd),
          session_id = COALESCE(excluded.session_id, session_files.session_id),
          input_tokens = excluded.input_tokens,
          output_tokens = excluded.output_tokens,
          cache_read_tokens = excluded.cache_read_tokens,
          cache_write_tokens = excluded.cache_write_tokens,
          turns = excluded.turns,
          model = excluded.model,
          has_usage = excluded.has_usage,
          reasoning_tokens = excluded.reasoning_tokens,
          cache_write_5m_tokens = excluded.cache_write_5m_tokens,
          cache_write_1h_tokens = excluded.cache_write_1h_tokens,
          parsed_offset = excluded.parsed_offset,
          last_dedupe_key = excluded.last_dedupe_key;
        """)
      defer { sqlite3_finalize(stmt) }
      sqlite3_bind_text(stmt, 1, file.path, -1, sqliteTransient)
      sqlite3_bind_text(stmt, 2, file.tool.rawValue, -1, sqliteTransient)
      sqlite3_bind_double(stmt, 3, file.mtime)
      sqlite3_bind_int64(stmt, 4, Int64(bitPattern: file.size))
      sqlite3_bind_text(stmt, 5, file.subagentSig, -1, sqliteTransient)
      self.bindOptionalText(stmt, index: 6, value: file.cwd)
      self.bindOptionalText(stmt, index: 7, value: file.sessionId)
      sqlite3_bind_int64(stmt, 8, Int64(file.inputTokens))
      sqlite3_bind_int64(stmt, 9, Int64(file.outputTokens))
      sqlite3_bind_int64(stmt, 10, Int64(file.cacheReadTokens))
      sqlite3_bind_int64(stmt, 11, Int64(file.cacheWriteTokens))
      sqlite3_bind_int64(stmt, 12, Int64(file.turns))
      self.bindOptionalText(stmt, index: 13, value: file.model)
      sqlite3_bind_int64(stmt, 14, file.hasUsage ? 1 : 0)
      sqlite3_bind_int64(stmt, 15, Int64(file.reasoningTokens))
      sqlite3_bind_int64(stmt, 16, Int64(file.cacheWrite5mTokens))
      sqlite3_bind_int64(stmt, 17, Int64(file.cacheWrite1hTokens))
      sqlite3_bind_int64(stmt, 18, Int64(bitPattern: file.parsedOffset))
      self.bindOptionalText(stmt, index: 19, value: file.lastDedupeKey)
      _ = sqlite3_step(stmt)

      let delStmt = try self.prepareLocked("DELETE FROM session_daily_tokens WHERE path = ?1;")
      defer { sqlite3_finalize(delStmt) }
      sqlite3_bind_text(delStmt, 1, file.path, -1, sqliteTransient)
      _ = sqlite3_step(delStmt)

      if !daily.isEmpty {
        let ins = try self.prepareLocked("""
          INSERT INTO session_daily_tokens(path, day, input_tokens, output_tokens, cache_read_tokens, cache_write_tokens, turns)
          VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7);
          """)
        defer { sqlite3_finalize(ins) }
        for row in daily {
          sqlite3_reset(ins)
          sqlite3_clear_bindings(ins)
          sqlite3_bind_text(ins, 1, file.path, -1, sqliteTransient)
          sqlite3_bind_text(ins, 2, row.day, -1, sqliteTransient)
          sqlite3_bind_int64(ins, 3, Int64(row.inputTokens))
          sqlite3_bind_int64(ins, 4, Int64(row.outputTokens))
          sqlite3_bind_int64(ins, 5, Int64(row.cacheReadTokens))
          sqlite3_bind_int64(ins, 6, Int64(row.cacheWriteTokens))
          sqlite3_bind_int64(ins, 7, Int64(row.turns))
          _ = sqlite3_step(ins)
        }
      }
    }
  }

  /// 增量更新 `session_files` 并将新增按天切片累加进 `session_daily_tokens`（单事务原子提交）
  public func upsertSessionFileIncremental(_ file: CachedSessionFile, dailyDelta: [SessionDailyTokenRow]) {
    lock.lock()
    defer { lock.unlock() }
    try? inImmediateTransactionLocked {
      let stmt = try self.prepareLocked("""
        INSERT INTO session_files(
          path, tool, mtime, size, subagent_sig, cwd, session_id,
          input_tokens, output_tokens, cache_read_tokens, cache_write_tokens,
          turns, model, has_usage,
          reasoning_tokens, cache_write_5m_tokens, cache_write_1h_tokens,
          parsed_offset, last_dedupe_key
        ) VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?18, ?19)
        ON CONFLICT(path) DO UPDATE SET
          tool = excluded.tool,
          mtime = excluded.mtime,
          size = excluded.size,
          subagent_sig = excluded.subagent_sig,
          cwd = COALESCE(excluded.cwd, session_files.cwd),
          session_id = COALESCE(excluded.session_id, session_files.session_id),
          input_tokens = excluded.input_tokens,
          output_tokens = excluded.output_tokens,
          cache_read_tokens = excluded.cache_read_tokens,
          cache_write_tokens = excluded.cache_write_tokens,
          turns = excluded.turns,
          model = COALESCE(excluded.model, session_files.model),
          has_usage = excluded.has_usage,
          reasoning_tokens = excluded.reasoning_tokens,
          cache_write_5m_tokens = excluded.cache_write_5m_tokens,
          cache_write_1h_tokens = excluded.cache_write_1h_tokens,
          parsed_offset = excluded.parsed_offset,
          last_dedupe_key = excluded.last_dedupe_key;
        """)
      defer { sqlite3_finalize(stmt) }
      sqlite3_bind_text(stmt, 1, file.path, -1, sqliteTransient)
      sqlite3_bind_text(stmt, 2, file.tool.rawValue, -1, sqliteTransient)
      sqlite3_bind_double(stmt, 3, file.mtime)
      sqlite3_bind_int64(stmt, 4, Int64(bitPattern: file.size))
      sqlite3_bind_text(stmt, 5, file.subagentSig, -1, sqliteTransient)
      self.bindOptionalText(stmt, index: 6, value: file.cwd)
      self.bindOptionalText(stmt, index: 7, value: file.sessionId)
      sqlite3_bind_int64(stmt, 8, Int64(file.inputTokens))
      sqlite3_bind_int64(stmt, 9, Int64(file.outputTokens))
      sqlite3_bind_int64(stmt, 10, Int64(file.cacheReadTokens))
      sqlite3_bind_int64(stmt, 11, Int64(file.cacheWriteTokens))
      sqlite3_bind_int64(stmt, 12, Int64(file.turns))
      self.bindOptionalText(stmt, index: 13, value: file.model)
      sqlite3_bind_int64(stmt, 14, file.hasUsage ? 1 : 0)
      sqlite3_bind_int64(stmt, 15, Int64(file.reasoningTokens))
      sqlite3_bind_int64(stmt, 16, Int64(file.cacheWrite5mTokens))
      sqlite3_bind_int64(stmt, 17, Int64(file.cacheWrite1hTokens))
      sqlite3_bind_int64(stmt, 18, Int64(bitPattern: file.parsedOffset))
      self.bindOptionalText(stmt, index: 19, value: file.lastDedupeKey)
      _ = sqlite3_step(stmt)

      if !dailyDelta.isEmpty {
        let ins = try self.prepareLocked("""
          INSERT INTO session_daily_tokens(path, day, input_tokens, output_tokens, cache_read_tokens, cache_write_tokens, turns)
          VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7)
          ON CONFLICT(path, day) DO UPDATE SET
            input_tokens = session_daily_tokens.input_tokens + excluded.input_tokens,
            output_tokens = session_daily_tokens.output_tokens + excluded.output_tokens,
            cache_read_tokens = session_daily_tokens.cache_read_tokens + excluded.cache_read_tokens,
            cache_write_tokens = session_daily_tokens.cache_write_tokens + excluded.cache_write_tokens,
            turns = session_daily_tokens.turns + excluded.turns;
          """)
        defer { sqlite3_finalize(ins) }
        for row in dailyDelta {
          sqlite3_reset(ins)
          sqlite3_clear_bindings(ins)
          sqlite3_bind_text(ins, 1, file.path, -1, sqliteTransient)
          sqlite3_bind_text(ins, 2, row.day, -1, sqliteTransient)
          sqlite3_bind_int64(ins, 3, Int64(row.inputTokens))
          sqlite3_bind_int64(ins, 4, Int64(row.outputTokens))
          sqlite3_bind_int64(ins, 5, Int64(row.cacheReadTokens))
          sqlite3_bind_int64(ins, 6, Int64(row.cacheWriteTokens))
          sqlite3_bind_int64(ins, 7, Int64(row.turns))
          _ = sqlite3_step(ins)
        }
      }
    }
  }

  /// 仅更新会话文件的 cwd 索引（供 `discoverRecentSessions` 缓存用，不覆盖已解析的 token）
  public func upsertSessionCwd(path: String, tool: AITool, mtime: Double, size: UInt64, cwd: String) {
    lock.lock()
    defer { lock.unlock() }
    try? inImmediateTransactionLocked {
      let stmt = try self.prepareLocked("""
        INSERT INTO session_files(path, tool, mtime, size, subagent_sig, cwd, has_usage)
        VALUES(?1, ?2, ?3, ?4, '__cwd_only__', ?5, 0)
        ON CONFLICT(path) DO UPDATE SET
          cwd = excluded.cwd;
        """)
      defer { sqlite3_finalize(stmt) }
      sqlite3_bind_text(stmt, 1, path, -1, sqliteTransient)
      sqlite3_bind_text(stmt, 2, tool.rawValue, -1, sqliteTransient)
      sqlite3_bind_double(stmt, 3, mtime)
      sqlite3_bind_int64(stmt, 4, Int64(bitPattern: size))
      sqlite3_bind_text(stmt, 5, cwd, -1, sqliteTransient)
      _ = sqlite3_step(stmt)
    }
  }

  public func loadSessionDailyTokens(
    path: String,
    sinceDay: String? = nil,
    untilDay: String? = nil
  ) -> [SessionDailyTokenRow] {
    lock.lock()
    defer { lock.unlock() }
    var sql = """
      SELECT day, input_tokens, output_tokens, cache_read_tokens, cache_write_tokens, turns
      FROM session_daily_tokens
      WHERE path = ?1
      """
    if sinceDay != nil { sql += " AND day >= ?2" }
    if untilDay != nil { sql += sinceDay != nil ? " AND day <= ?3" : " AND day <= ?2" }
    sql += " ORDER BY day ASC;"

    guard let stmt = try? prepareLocked(sql) else { return [] }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, path, -1, sqliteTransient)
    var idx: Int32 = 2
    if let sinceDay {
      sqlite3_bind_text(stmt, idx, sinceDay, -1, sqliteTransient)
      idx += 1
    }
    if let untilDay {
      sqlite3_bind_text(stmt, idx, untilDay, -1, sqliteTransient)
    }
    var rows: [SessionDailyTokenRow] = []
    while sqlite3_step(stmt) == SQLITE_ROW {
      rows.append(SessionDailyTokenRow(
        day: columnString(stmt, index: 0) ?? "",
        inputTokens: Int(sqlite3_column_int64(stmt, 1)),
        outputTokens: Int(sqlite3_column_int64(stmt, 2)),
        cacheReadTokens: Int(sqlite3_column_int64(stmt, 3)),
        cacheWriteTokens: Int(sqlite3_column_int64(stmt, 4)),
        turns: Int(sqlite3_column_int64(stmt, 5))
      ))
    }
    return rows
  }

  private func decodeSessionFileRow(_ stmt: OpaquePointer) -> CachedSessionFile {
    CachedSessionFile(
      path: columnString(stmt, index: 0) ?? "",
      tool: AITool(rawValue: columnString(stmt, index: 1) ?? "") ?? .unknown,
      mtime: sqlite3_column_double(stmt, 2),
      size: UInt64(bitPattern: sqlite3_column_int64(stmt, 3)),
      subagentSig: columnString(stmt, index: 4) ?? "",
      cwd: columnString(stmt, index: 5),
      sessionId: columnString(stmt, index: 6),
      inputTokens: Int(sqlite3_column_int64(stmt, 7)),
      outputTokens: Int(sqlite3_column_int64(stmt, 8)),
      cacheReadTokens: Int(sqlite3_column_int64(stmt, 9)),
      cacheWriteTokens: Int(sqlite3_column_int64(stmt, 10)),
      cacheWrite5mTokens: Int(sqlite3_column_int64(stmt, 15)),
      cacheWrite1hTokens: Int(sqlite3_column_int64(stmt, 16)),
      reasoningTokens: Int(sqlite3_column_int64(stmt, 14)),
      turns: Int(sqlite3_column_int64(stmt, 11)),
      model: columnString(stmt, index: 12),
      hasUsage: sqlite3_column_int64(stmt, 13) != 0,
      parsedOffset: UInt64(bitPattern: sqlite3_column_int64(stmt, 17)),
      lastDedupeKey: columnString(stmt, index: 18)
    )
  }

  // MARK: - 4. Roles 表（动态协作角色）

  public func schemaVersionValue() -> String? {
    lock.lock()
    defer { lock.unlock() }
    return getMetaLocked("schema_version")
  }

  // MARK: - 群聊

  private func encodeChat<T: Encodable>(_ value: T) throws -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return String(data: try encoder.encode(value), encoding: .utf8) ?? "{}"
  }

  private func upsertChatRoomLocked(_ meta: ChatMeta) throws {
    let stmt = try prepareLocked("INSERT INTO chat_rooms(room, kind, meta_json, updated_at) VALUES(?1, ?2, ?3, ?4) ON CONFLICT(room, kind) DO UPDATE SET meta_json=excluded.meta_json, updated_at=excluded.updated_at;")
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, meta.room, -1, sqliteTransient)
    sqlite3_bind_text(stmt, 2, meta.kind.rawValue, -1, sqliteTransient)
    sqlite3_bind_text(stmt, 3, try encodeChat(meta), -1, sqliteTransient)
    sqlite3_bind_text(stmt, 4, meta.updatedAt, -1, sqliteTransient)
    guard sqlite3_step(stmt) == SQLITE_DONE else { throw HaiyinError.invalidArgument("写入群聊房间失败") }
  }

  private func insertChatMessageLocked(room: String, kind: ChatKind, message: ChatMessage, bodyText: String?, replace: Bool = false) throws {
    let mode = replace ? "DO UPDATE SET ts=excluded.ts, message_json=excluded.message_json, body_text=excluded.body_text" : "DO NOTHING"
    let stmt = try prepareLocked("INSERT INTO chat_messages(room, kind, seq, ts, message_json, body_text) VALUES(?1, ?2, ?3, ?4, ?5, ?6) ON CONFLICT(room, kind, seq) \(mode);")
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, room, -1, sqliteTransient)
    sqlite3_bind_text(stmt, 2, kind.rawValue, -1, sqliteTransient)
    sqlite3_bind_int64(stmt, 3, Int64(message.seq))
    sqlite3_bind_text(stmt, 4, message.ts, -1, sqliteTransient)
    sqlite3_bind_text(stmt, 5, try encodeChat(message), -1, sqliteTransient)
    bindOptionalText(stmt, index: 6, value: bodyText)
    guard sqlite3_step(stmt) == SQLITE_DONE else { throw HaiyinError.invalidArgument("写入群聊消息失败") }
  }

  public func loadChatRooms() -> [ChatMeta] {
    lock.lock(); defer { lock.unlock() }
    guard let stmt = try? prepareLocked("SELECT meta_json FROM chat_rooms ORDER BY updated_at DESC;") else { return [] }
    defer { sqlite3_finalize(stmt) }
    var rows: [ChatMeta] = []
    while sqlite3_step(stmt) == SQLITE_ROW {
      if let raw = columnString(stmt, index: 0), let meta = try? JSONDecoder().decode(ChatMeta.self, from: Data(raw.utf8)) { rows.append(meta) }
    }
    return rows
  }

  public func loadChatRoom(room: String, kind: ChatKind) -> ChatMeta? {
    lock.lock(); defer { lock.unlock() }
    guard let stmt = try? prepareLocked("SELECT meta_json FROM chat_rooms WHERE room=?1 AND kind=?2;") else { return nil }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, room, -1, sqliteTransient); sqlite3_bind_text(stmt, 2, kind.rawValue, -1, sqliteTransient)
    guard sqlite3_step(stmt) == SQLITE_ROW, let raw = columnString(stmt, index: 0) else { return nil }
    return try? JSONDecoder().decode(ChatMeta.self, from: Data(raw.utf8))
  }

  public func upsertChatRoom(_ meta: ChatMeta) throws { lock.lock(); defer { lock.unlock() }; try upsertChatRoomLocked(meta); localWriteCounter &+= 1 }

  public func deleteChatRoom(room: String, kind: ChatKind) throws {
    lock.lock(); defer { lock.unlock() }
    try inImmediateTransactionLocked {
      for table in ["chat_rooms", "chat_messages"] {
        let stmt = try prepareLocked("DELETE FROM \(table) WHERE room=?1 AND kind=?2;")
        sqlite3_bind_text(stmt, 1, room, -1, sqliteTransient); sqlite3_bind_text(stmt, 2, kind.rawValue, -1, sqliteTransient)
        let rc = sqlite3_step(stmt); sqlite3_finalize(stmt)
        guard rc == SQLITE_DONE else { throw HaiyinError.invalidArgument("删除群聊失败") }
      }
    }
  }

  public func loadChatMessages(room: String, kind: ChatKind, limit: Int? = nil) -> [ChatMessage] {
    lock.lock(); defer { lock.unlock() }
    let sql = limit.map { $0 > 0 ? "SELECT message_json FROM chat_messages WHERE room=?1 AND kind=?2 ORDER BY seq DESC LIMIT ?3;" : "SELECT message_json FROM chat_messages WHERE room=?1 AND kind=?2 ORDER BY seq;" } ?? "SELECT message_json FROM chat_messages WHERE room=?1 AND kind=?2 ORDER BY seq;"
    guard let stmt = try? prepareLocked(sql) else { return [] }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, room, -1, sqliteTransient); sqlite3_bind_text(stmt, 2, kind.rawValue, -1, sqliteTransient)
    if let limit, limit > 0 { sqlite3_bind_int64(stmt, 3, Int64(limit)) }
    var result: [ChatMessage] = []
    while sqlite3_step(stmt) == SQLITE_ROW { if let raw = columnString(stmt, index: 0), let msg = try? JSONDecoder().decode(ChatMessage.self, from: Data(raw.utf8)) { result.append(msg) } }
    return limit.map { $0 > 0 ? result.reversed() : result }.map(Array.init) ?? result
  }

  public func loadChatMessageBody(room: String, kind: ChatKind, seq: Int) -> String? {
    lock.lock(); defer { lock.unlock() }
    guard let stmt = try? prepareLocked("SELECT body_text FROM chat_messages WHERE room=?1 AND kind=?2 AND seq=?3;") else { return nil }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, room, -1, sqliteTransient); sqlite3_bind_text(stmt, 2, kind.rawValue, -1, sqliteTransient); sqlite3_bind_int64(stmt, 3, Int64(seq))
    guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }; return columnString(stmt, index: 0)
  }

  public func loadAllStoredChatMessages() -> [StoredChatMessage] {
    lock.lock(); defer { lock.unlock() }
    guard let stmt = try? prepareLocked("SELECT room, kind, seq, message_json, body_text FROM chat_messages ORDER BY room, kind, seq;") else { return [] }
    defer { sqlite3_finalize(stmt) }
    var rows: [StoredChatMessage] = []
    while sqlite3_step(stmt) == SQLITE_ROW {
      guard let room = columnString(stmt, index: 0), let kind = ChatKind(rawValue: columnString(stmt, index: 1) ?? ""), let raw = columnString(stmt, index: 3), let msg = try? JSONDecoder().decode(ChatMessage.self, from: Data(raw.utf8)) else { continue }
      rows.append(StoredChatMessage(room: room, kind: kind, seq: Int(sqlite3_column_int64(stmt, 2)), message: msg, bodyText: columnString(stmt, index: 4)))
    }
    return rows
  }

  public func insertChatMessage(room: String, kind: ChatKind, message: ChatMessage, bodyText: String? = nil) throws {
    lock.lock(); defer { lock.unlock() }; try insertChatMessageLocked(room: room, kind: kind, message: message, bodyText: bodyText); localWriteCounter &+= 1
  }

  public func updateChatMessage(room: String, kind: ChatKind, message: ChatMessage) throws {
    lock.lock(); defer { lock.unlock() }
    let stmt = try prepareLocked("UPDATE chat_messages SET ts=?4, message_json=?5 WHERE room=?1 AND kind=?2 AND seq=?3;")
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, room, -1, sqliteTransient); sqlite3_bind_text(stmt, 2, kind.rawValue, -1, sqliteTransient); sqlite3_bind_int64(stmt, 3, Int64(message.seq)); sqlite3_bind_text(stmt, 4, message.ts, -1, sqliteTransient); sqlite3_bind_text(stmt, 5, try encodeChat(message), -1, sqliteTransient)
    guard sqlite3_step(stmt) == SQLITE_DONE else { throw HaiyinError.invalidArgument("更新群聊消息失败") }; localWriteCounter &+= 1
  }

  public func maxChatSeq(room: String, kind: ChatKind) -> Int {
    lock.lock(); defer { lock.unlock() }
    guard let stmt = try? prepareLocked("SELECT MAX(seq) FROM chat_messages WHERE room=?1 AND kind=?2;") else { return 0 }
    defer { sqlite3_finalize(stmt) }; sqlite3_bind_text(stmt, 1, room, -1, sqliteTransient); sqlite3_bind_text(stmt, 2, kind.rawValue, -1, sqliteTransient)
    return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int64(stmt, 0)) : 0
  }

  public func isChatsMigrated() -> Bool { lock.lock(); defer { lock.unlock() }; return getMetaLocked("chats_migrated") == "1" }

  public func migrateChatsIfNeeded(rooms: [ChatMeta], messages: [StoredChatMessage]) {
    lock.lock(); defer { lock.unlock() }
    do { try inImmediateTransactionLocked {
      if getMetaLocked("chats_migrated") == "1" { return }
      if try self.chatRoomCountLocked() == 0 {
        for room in rooms { try self.upsertChatRoomLocked(room) }
        for row in messages { try self.insertChatMessageLocked(room: row.room, kind: row.kind, message: row.message, bodyText: row.bodyText) }
      }
      try self.setMetaLocked("chats_migrated", value: "1")
    } } catch { Self.log.error("迁移旧群聊失败：\(error.localizedDescription)") }
  }

  private func chatRoomCountLocked() throws -> Int {
    let stmt = try prepareLocked("SELECT COUNT(*) FROM chat_rooms;"); defer { sqlite3_finalize(stmt) }
    return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int64(stmt, 0)) : 0
  }

  public func importChats(rooms: [ChatMeta], messages: [StoredChatMessage], replace: Bool) throws -> (rooms: Int, messages: Int) {
    lock.lock(); defer { lock.unlock() }
    return try inImmediateTransactionLocked {
      if replace { try execLocked("DELETE FROM chat_messages; DELETE FROM chat_rooms;") }
      for room in rooms { try upsertChatRoomLocked(room) }
      for row in messages { try insertChatMessageLocked(room: row.room, kind: row.kind, message: row.message, bodyText: row.bodyText) }
      return (rooms.count, messages.count)
    }
  }

  // MARK: - 拍板事项

  private func askCountLocked() -> Int {
    guard let stmt = try? prepareLocked("SELECT COUNT(*) FROM asks;") else { return 0 }
    defer { sqlite3_finalize(stmt) }
    guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
    return Int(sqlite3_column_int64(stmt, 0))
  }

  public func askCount() -> Int {
    lock.lock()
    defer { lock.unlock() }
    return askCountLocked()
  }

  public func isAsksMigrated() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return getMetaLocked("asks_migrated") == "1"
  }

  /// 仅首次导入旧 JSON；事务内检查标记和空表，保证多进程同时启动也只迁移一次。
  public func migrateAsksIfNeeded(_ asks: [HaiyinAsk]) {
    lock.lock()
    defer { lock.unlock() }
    do {
      try inImmediateTransactionLocked {
        if self.getMetaLocked("asks_migrated") == "1" { return }
        if self.askCountLocked() == 0 {
          for ask in asks { try self.upsertAskLocked(ask) }
        }
        try self.setMetaLocked("asks_migrated", value: "1")
      }
    } catch {
      Self.log.error("迁移旧 asks JSON 失败：\(error.localizedDescription)")
    }
  }

  public func loadAsks(project: String? = nil) -> [HaiyinAsk] {
    lock.lock()
    defer { lock.unlock() }
    let sql = project == nil
      ? "SELECT id, project, task, asker, created_at, question, options_json, images_json, multi, status, answer, resolved_at FROM asks ORDER BY created_at DESC, id DESC;"
      : "SELECT id, project, task, asker, created_at, question, options_json, images_json, multi, status, answer, resolved_at FROM asks WHERE project = ?1 ORDER BY created_at DESC, id DESC;"
    guard let stmt = try? prepareLocked(sql) else { return [] }
    defer { sqlite3_finalize(stmt) }
    if let project { sqlite3_bind_text(stmt, 1, project, -1, sqliteTransient) }
    var result: [HaiyinAsk] = []
    while sqlite3_step(stmt) == SQLITE_ROW {
      if let ask = decodeAskRow(stmt) { result.append(ask) }
    }
    return result
  }

  public func loadAsk(id: String) -> HaiyinAsk? {
    lock.lock()
    defer { lock.unlock() }
    guard let stmt = try? prepareLocked("SELECT id, project, task, asker, created_at, question, options_json, images_json, multi, status, answer, resolved_at FROM asks WHERE id = ?1;") else { return nil }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, id, -1, sqliteTransient)
    guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
    return decodeAskRow(stmt)
  }

  public func upsertAsk(_ ask: HaiyinAsk) throws {
    lock.lock()
    defer { lock.unlock() }
    try inImmediateTransactionLocked { try self.upsertAskLocked(ask) }
  }

  private func upsertAskLocked(_ ask: HaiyinAsk) throws {
    let stmt = try prepareLocked("""
      INSERT INTO asks(id, project, task, asker, created_at, question, options_json, images_json, multi, status, answer, resolved_at)
      VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12)
      ON CONFLICT(id) DO UPDATE SET project=excluded.project, task=excluded.task, asker=excluded.asker,
        created_at=excluded.created_at, question=excluded.question, options_json=excluded.options_json,
        images_json=excluded.images_json, multi=excluded.multi, status=excluded.status,
        answer=excluded.answer, resolved_at=excluded.resolved_at;
      """)
    defer { sqlite3_finalize(stmt) }
    let encoder = JSONEncoder()
    let options = try encoder.encode(ask.options)
    let images = try encoder.encode(ask.images)
    sqlite3_bind_text(stmt, 1, ask.id, -1, sqliteTransient)
    sqlite3_bind_text(stmt, 2, ask.project, -1, sqliteTransient)
    bindOptionalText(stmt, index: 3, value: ask.task)
    sqlite3_bind_text(stmt, 4, ask.asker, -1, sqliteTransient)
    sqlite3_bind_text(stmt, 5, ask.createdAt, -1, sqliteTransient)
    sqlite3_bind_text(stmt, 6, ask.question, -1, sqliteTransient)
    sqlite3_bind_text(stmt, 7, String(decoding: options, as: UTF8.self), -1, sqliteTransient)
    sqlite3_bind_text(stmt, 8, String(decoding: images, as: UTF8.self), -1, sqliteTransient)
    sqlite3_bind_int(stmt, 9, ask.multi ? 1 : 0)
    sqlite3_bind_text(stmt, 10, ask.status.rawValue, -1, sqliteTransient)
    bindOptionalText(stmt, index: 11, value: ask.answer)
    bindOptionalText(stmt, index: 12, value: ask.resolvedAt)
    let rc = sqlite3_step(stmt)
    guard rc == SQLITE_DONE else { throw HaiyinError.invalidArgument("写入拍板事项失败(\(rc))") }
  }

  public func deleteAsk(id: String) throws {
    lock.lock()
    defer { lock.unlock() }
    try inImmediateTransactionLocked {
      let stmt = try self.prepareLocked("DELETE FROM asks WHERE id = ?1;")
      defer { sqlite3_finalize(stmt) }
      sqlite3_bind_text(stmt, 1, id, -1, sqliteTransient)
      let rc = sqlite3_step(stmt)
      guard rc == SQLITE_DONE else { throw HaiyinError.invalidArgument("删除拍板事项失败(\(rc))") }
    }
  }

  @discardableResult
  public func importAsks(_ asks: [HaiyinAsk], replace: Bool) throws -> Int {
    lock.lock()
    defer { lock.unlock() }
    return try inImmediateTransactionLocked {
      if replace { try self.execLocked("DELETE FROM asks;") }
      for ask in asks { try self.upsertAskLocked(ask) }
      try self.setMetaLocked("asks_migrated", value: "1")
      return asks.count
    }
  }

  private func decodeAskRow(_ stmt: OpaquePointer) -> HaiyinAsk? {
    func text(_ index: Int32) -> String? {
      guard let value = sqlite3_column_text(stmt, index) else { return nil }
      return String(cString: value)
    }
    guard let id = text(0), let project = text(1), let asker = text(3),
          let createdAt = text(4), let question = text(5), let optionsJSON = text(6),
          let imagesJSON = text(7), let statusRaw = text(9), let status = HaiyinAsk.Status(rawValue: statusRaw),
          let options = try? JSONDecoder().decode([String].self, from: Data(optionsJSON.utf8)),
          let images = try? JSONDecoder().decode([String].self, from: Data(imagesJSON.utf8)) else { return nil }
    return HaiyinAsk(id: id, project: project, task: text(2), asker: asker, createdAt: createdAt,
                     question: question, options: options, images: images,
                     multi: sqlite3_column_int(stmt, 8) != 0, status: status, answer: text(10), resolvedAt: text(11))
  }

  public func roleCount() -> Int {
    lock.lock()
    defer { lock.unlock() }
    return roleCountLocked()
  }

  private func roleCountLocked() -> Int {
    guard let stmt = try? prepareLocked("SELECT COUNT(*) FROM roles;") else { return 0 }
    defer { sqlite3_finalize(stmt) }
    guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
    return Int(sqlite3_column_int64(stmt, 0))
  }

  public func loadRoles() -> [RoleRecord] {
    lock.lock()
    defer { lock.unlock() }
    guard let stmt = try? prepareLocked("""
      SELECT id, name, summary, project, color, is_brain, rule_files_json, prompt,
             tools_json, codex_yolo, enabled, is_builtin, sort_order, updated_at
      FROM roles
      ORDER BY sort_order ASC, id ASC;
      """) else { return [] }
    defer { sqlite3_finalize(stmt) }
    var out: [RoleRecord] = []
    while sqlite3_step(stmt) == SQLITE_ROW {
      out.append(decodeRoleRow(stmt))
    }
    return out
  }

  public func loadRole(id: String) -> RoleRecord? {
    let cleanId = RoleStore.normalizeId(id)
    guard !cleanId.isEmpty else { return nil }
    lock.lock()
    defer { lock.unlock() }
    guard let stmt = try? prepareLocked("""
      SELECT id, name, summary, project, color, is_brain, rule_files_json, prompt,
             tools_json, codex_yolo, enabled, is_builtin, sort_order, updated_at
      FROM roles
      WHERE id = ?1;
      """) else { return nil }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, cleanId, -1, sqliteTransient)
    guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
    return decodeRoleRow(stmt)
  }

  /// 仅当 `roles` 表为空时在立即事务中写入初始角色（并发安全），返回是否实际写入。
  @discardableResult
  public func seedRolesIfEmpty(_ roles: [RoleRecord]) throws -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return try inImmediateTransactionLocked {
      if self.roleCountLocked() > 0 { return false }
      for role in roles {
        try self.upsertRoleLocked(role)
      }
      return true
    }
  }

  public func upsertRole(_ role: RoleRecord) throws {
    lock.lock()
    defer { lock.unlock() }
    try inImmediateTransactionLocked {
      try self.upsertRoleLocked(role)
    }
  }

  /// 导入角色；覆盖模式仅删除包中不存在的非内置角色。
  @discardableResult
  public func importRoles(_ roles: [RoleRecord], replaceNonBuiltin: Bool) throws -> Int {
    lock.lock()
    defer { lock.unlock() }
    return try inImmediateTransactionLocked {
      if replaceNonBuiltin {
        let incomingIds = Set(roles.map(\.id))
        let existing = try self.prepareLocked("SELECT id, is_builtin FROM roles;")
        defer { sqlite3_finalize(existing) }
        var deleteIds: [String] = []
        while sqlite3_step(existing) == SQLITE_ROW {
          guard let raw = sqlite3_column_text(existing, 0) else { continue }
          let id = String(cString: raw)
          let isBuiltin = sqlite3_column_int(existing, 1) != 0 || RoleRecord.builtinIds.contains(id)
          if !isBuiltin && !incomingIds.contains(id) { deleteIds.append(id) }
        }
        for id in deleteIds {
          let stmt = try self.prepareLocked("DELETE FROM roles WHERE id = ?1;")
          sqlite3_bind_text(stmt, 1, id, -1, sqliteTransient)
          let rc = sqlite3_step(stmt)
          sqlite3_finalize(stmt)
          guard rc == SQLITE_DONE else { throw HaiyinError.invalidArgument("删除角色 \(id) 失败(\(rc))") }
        }
      }
      for incoming in roles {
        var role = incoming
        if RoleRecord.builtinIds.contains(role.id) || self.loadRoleLocked(id: role.id)?.isBuiltin == true {
          role.isBuiltin = true
        }
        try self.upsertRoleLocked(role)
      }
      return roles.count
    }
  }

  /// 幂等导入事件，按迁移协议定义的六个字段判断重复。
  @discardableResult
  public func importEvents(_ events: [StoredHaiyinEvent]) throws -> Int {
    lock.lock()
    defer { lock.unlock() }
    return try inImmediateTransactionLocked {
      var inserted = 0
      for event in events {
        let exists = try self.prepareLocked("""
          SELECT 1 FROM events
          WHERE ts = ?1 AND kind = ?2 AND project IS ?3 AND task IS ?4 AND agent IS ?5 AND text IS ?6
          LIMIT 1;
          """)
        sqlite3_bind_text(exists, 1, event.ts, -1, sqliteTransient)
        sqlite3_bind_text(exists, 2, event.kind, -1, sqliteTransient)
        self.bindOptionalText(exists, index: 3, value: event.project)
        self.bindOptionalText(exists, index: 4, value: event.task)
        self.bindOptionalText(exists, index: 5, value: event.agent)
        self.bindOptionalText(exists, index: 6, value: event.text)
        let duplicate = sqlite3_step(exists) == SQLITE_ROW
        sqlite3_finalize(exists)
        if duplicate { continue }

        let stmt = try self.prepareLocked("""
          INSERT INTO events(ts, ts_epoch, day, kind, project, task, agent, by_name, commit_hash, text)
          VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10);
          """)
        sqlite3_bind_text(stmt, 1, event.ts, -1, sqliteTransient)
        sqlite3_bind_double(stmt, 2, event.tsEpoch)
        sqlite3_bind_text(stmt, 3, event.day, -1, sqliteTransient)
        sqlite3_bind_text(stmt, 4, event.kind, -1, sqliteTransient)
        self.bindOptionalText(stmt, index: 5, value: event.project)
        self.bindOptionalText(stmt, index: 6, value: event.task)
        self.bindOptionalText(stmt, index: 7, value: event.agent)
        self.bindOptionalText(stmt, index: 8, value: event.by)
        self.bindOptionalText(stmt, index: 9, value: event.commit)
        self.bindOptionalText(stmt, index: 10, value: event.text)
        let rc = sqlite3_step(stmt)
        sqlite3_finalize(stmt)
        guard rc == SQLITE_DONE else { throw HaiyinError.invalidArgument("导入事件失败(\(rc))") }
        inserted += 1
      }
      return inserted
    }
  }

  public func deleteRole(id: String) throws {
    let cleanId = RoleStore.normalizeId(id)
    lock.lock()
    defer { lock.unlock() }
    try inImmediateTransactionLocked {
      let stmt = try self.prepareLocked("DELETE FROM roles WHERE id = ?1;")
      defer { sqlite3_finalize(stmt) }
      sqlite3_bind_text(stmt, 1, cleanId, -1, sqliteTransient)
      let rc = sqlite3_step(stmt)
      guard rc == SQLITE_DONE else {
        throw HaiyinError.invalidArgument("删除角色 \(cleanId) 失败(\(rc))")
      }
    }
  }

  private func upsertRoleLocked(_ role: RoleRecord) throws {
    let stmt = try prepareLocked("""
      INSERT INTO roles(
        id, name, summary, project, color, is_brain, rule_files_json, prompt,
        tools_json, codex_yolo, enabled, is_builtin, sort_order, updated_at
      ) VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14)
      ON CONFLICT(id) DO UPDATE SET
        name = excluded.name,
        summary = excluded.summary,
        project = excluded.project,
        color = excluded.color,
        is_brain = excluded.is_brain,
        rule_files_json = excluded.rule_files_json,
        prompt = excluded.prompt,
        tools_json = excluded.tools_json,
        codex_yolo = excluded.codex_yolo,
        enabled = excluded.enabled,
        is_builtin = excluded.is_builtin,
        sort_order = excluded.sort_order,
        updated_at = excluded.updated_at;
      """)
    defer { sqlite3_finalize(stmt) }

    let ruleFilesJson = encodeStringArrayJSON(role.ruleFiles)
    let toolsJson = encodeStringArrayJSON(role.tools)
    let projectValue = (role.project?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false) ? role.project : nil

    sqlite3_bind_text(stmt, 1, role.id, -1, sqliteTransient)
    sqlite3_bind_text(stmt, 2, role.name, -1, sqliteTransient)
    sqlite3_bind_text(stmt, 3, role.summary, -1, sqliteTransient)
    bindOptionalText(stmt, index: 4, value: projectValue)
    sqlite3_bind_text(stmt, 5, role.color, -1, sqliteTransient)
    sqlite3_bind_int64(stmt, 6, role.isBrain ? 1 : 0)
    sqlite3_bind_text(stmt, 7, ruleFilesJson, -1, sqliteTransient)
    sqlite3_bind_text(stmt, 8, role.prompt, -1, sqliteTransient)
    sqlite3_bind_text(stmt, 9, toolsJson, -1, sqliteTransient)
    sqlite3_bind_int64(stmt, 10, role.codexYolo ? 1 : 0)
    sqlite3_bind_int64(stmt, 11, role.enabled ? 1 : 0)
    sqlite3_bind_int64(stmt, 12, role.isBuiltin ? 1 : 0)
    sqlite3_bind_int64(stmt, 13, Int64(role.sortOrder))
    sqlite3_bind_text(stmt, 14, role.updatedAt, -1, sqliteTransient)

    let rc = sqlite3_step(stmt)
    guard rc == SQLITE_DONE else {
      throw HaiyinError.invalidArgument("写入角色 \(role.id) 失败(\(rc))")
    }
  }

  private func loadRoleLocked(id: String) -> RoleRecord? {
    guard let stmt = try? prepareLocked("""
      SELECT id, name, summary, project, color, is_brain, rule_files_json, prompt,
             tools_json, codex_yolo, enabled, is_builtin, sort_order, updated_at
      FROM roles WHERE id = ?1;
      """) else { return nil }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, id, -1, sqliteTransient)
    guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
    return decodeRoleRow(stmt)
  }

  private func decodeRoleRow(_ stmt: OpaquePointer) -> RoleRecord {
    let id = columnString(stmt, index: 0) ?? ""
    let name = columnString(stmt, index: 1) ?? id
    let summary = columnString(stmt, index: 2) ?? ""
    let project = columnString(stmt, index: 3)
    let color = columnString(stmt, index: 4) ?? RoleColor.defaultColor.rawValue
    let isBrain = sqlite3_column_int64(stmt, 5) != 0
    let ruleFiles = decodeStringArrayJSON(columnString(stmt, index: 6)) ?? []
    let prompt = columnString(stmt, index: 7) ?? ""
    let tools = decodeStringArrayJSON(columnString(stmt, index: 8)) ?? RoleRecord.defaultTools
    let codexYolo = sqlite3_column_int64(stmt, 9) != 0
    let enabled = sqlite3_column_int64(stmt, 10) != 0
    let isBuiltin = sqlite3_column_int64(stmt, 11) != 0
    let sortOrder = Int(sqlite3_column_int64(stmt, 12))
    let updatedAt = columnString(stmt, index: 13) ?? HaiyinTime.nowISO()

    return RoleRecord(
      id: id,
      name: name,
      summary: summary,
      project: project,
      color: color,
      isBrain: isBrain,
      ruleFiles: ruleFiles,
      prompt: prompt,
      tools: tools,
      codexYolo: codexYolo,
      enabled: enabled,
      isBuiltin: isBuiltin,
      sortOrder: sortOrder,
      updatedAt: updatedAt
    )
  }

  private func encodeStringArrayJSON(_ items: [String]) -> String {
    guard let data = try? JSONEncoder().encode(items),
          let str = String(data: data, encoding: .utf8) else {
      return "[]"
    }
    return str
  }

  private func decodeStringArrayJSON(_ raw: String?) -> [String]? {
    guard let raw, let data = raw.data(using: .utf8) else { return nil }
    return try? JSONDecoder().decode([String].self, from: data)
  }

  // MARK: - 5. Skills 表（技能登记表）

  public func isSkillsMigrated() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return getMetaLocked("skills_migrated") == "1"
  }

  /// 若尚未迁移，在立即事务中原子检查 `skills_migrated` 与 `skills` 表是否为空；
  /// 仅当未迁移且表为空时导入历史登记项，并始终记录 `skills_migrated = 1`（只迁一次）。
  @discardableResult
  public func migrateSkillsIfNeeded(_ loader: () -> [SkillLinks.RegistryEntry]) throws -> Bool {
    lock.lock()
    defer { lock.unlock() }
    if getMetaLocked("skills_migrated") == "1" { return false }
    let candidates = loader()
    return try inImmediateTransactionLocked {
      if self.getMetaLocked("skills_migrated") == "1" { return false }
      let migrated: Bool
      if self.skillCountLocked() == 0, !candidates.isEmpty {
        for entry in candidates {
          try self.upsertSkillLocked(entry)
        }
        migrated = true
      } else {
        migrated = false
      }
      try self.setMetaLocked("skills_migrated", value: "1")
      return migrated
    }
  }

  public func skillCount() -> Int {
    lock.lock()
    defer { lock.unlock() }
    return skillCountLocked()
  }

  private func skillCountLocked() -> Int {
    guard let stmt = try? prepareLocked("SELECT COUNT(*) FROM skills;") else { return 0 }
    defer { sqlite3_finalize(stmt) }
    guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
    return Int(sqlite3_column_int64(stmt, 0))
  }

  /// 读取 `skills` 表全部登记项（库中 `source_path` 保持 `~/` 开头，由 `SkillLinks` 展开）。
  public func loadSkills() -> [SkillLinks.RegistryEntry] {
    lock.lock()
    defer { lock.unlock() }
    guard let stmt = try? prepareLocked("""
      SELECT name, source_path, installed_at
      FROM skills
      ORDER BY name COLLATE NOCASE ASC, name ASC;
      """) else { return [] }
    defer { sqlite3_finalize(stmt) }
    var out: [SkillLinks.RegistryEntry] = []
    while sqlite3_step(stmt) == SQLITE_ROW {
      guard let name = columnString(stmt, index: 0),
            let sourcePath = columnString(stmt, index: 1) else { continue }
      let installedAt = columnString(stmt, index: 2) ?? HaiyinTime.nowISO()
      out.append(SkillLinks.RegistryEntry(name: name, sourcePath: sourcePath, installedAt: installedAt))
    }
    return out
  }

  public func upsertSkill(_ entry: SkillLinks.RegistryEntry) throws {
    lock.lock()
    defer { lock.unlock() }
    try inImmediateTransactionLocked {
      try self.upsertSkillLocked(entry)
    }
  }

  public func deleteSkill(name: String) throws {
    lock.lock()
    defer { lock.unlock() }
    try inImmediateTransactionLocked {
      let stmt = try self.prepareLocked("DELETE FROM skills WHERE name = ?1;")
      defer { sqlite3_finalize(stmt) }
      sqlite3_bind_text(stmt, 1, name, -1, sqliteTransient)
      let rc = sqlite3_step(stmt)
      guard rc == SQLITE_DONE else {
        throw HaiyinError.invalidArgument("删除技能 \(name) 失败(\(rc))")
      }
    }
  }

  public func replaceSkills(_ entries: [SkillLinks.RegistryEntry]) throws {
    lock.lock()
    defer { lock.unlock() }
    try inImmediateTransactionLocked {
      try self.execLocked("DELETE FROM skills;")
      for entry in entries {
        try self.upsertSkillLocked(entry)
      }
      try self.setMetaLocked("skills_migrated", value: "1")
    }
  }

  /// 导入技能登记表；`replace == true` 时清空旧表后写入，否则按 `name` 合并更新。
  @discardableResult
  public func importSkills(_ entries: [SkillLinks.RegistryEntry], replace: Bool) throws -> Int {
    lock.lock()
    defer { lock.unlock() }
    return try inImmediateTransactionLocked {
      if replace {
        try self.execLocked("DELETE FROM skills;")
      }
      for entry in entries {
        try self.upsertSkillLocked(entry)
      }
      try self.setMetaLocked("skills_migrated", value: "1")
      return entries.count
    }
  }

  private func upsertSkillLocked(_ entry: SkillLinks.RegistryEntry) throws {
    let stmt = try prepareLocked("""
      INSERT INTO skills(name, source_path, installed_at)
      VALUES(?1, ?2, ?3)
      ON CONFLICT(name) DO UPDATE SET
        source_path = excluded.source_path,
        installed_at = excluded.installed_at;
      """)
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, entry.name, -1, sqliteTransient)
    sqlite3_bind_text(stmt, 2, entry.sourcePath, -1, sqliteTransient)
    sqlite3_bind_text(stmt, 3, entry.installedAt, -1, sqliteTransient)
    let rc = sqlite3_step(stmt)
    guard rc == SQLITE_DONE else {
      throw HaiyinError.invalidArgument("写入技能 \(entry.name) 失败(\(rc))")
    }
  }
}
