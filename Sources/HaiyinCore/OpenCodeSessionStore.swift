import Foundation
import SQLite3

/// OpenCode v2 会话元信息（只读 `~/.local/share/opencode/opencode.db` 的 `session_v2`）
public struct OpenCodeSessionMeta: Hashable, Sendable {
  public var id: String
  public var directory: String
  public var title: String?
  public var model: String?
  public var createdAt: Date?
  public var updatedAt: Date?
  public var tokensInput: Int
  public var tokensOutput: Int
  public var tokensReasoning: Int
  public var tokensCacheRead: Int
  public var tokensCacheWrite: Int
  public var cost: Double
}

/// OpenCode v2 单条消息里的工具调用记录
public struct OpenCodeToolCall: Hashable, Sendable {
  public var id: String?
  public var name: String
  public var status: String
  public var inputJSON: String?
  public var outputText: String?
  public var errorText: String?
  public var createdAt: Date?
}

/// OpenCode v2 归一化后的单条对话消息
public struct OpenCodeMessage: Hashable, Sendable {
  public enum Role: String, Hashable, Sendable {
    case user
    case assistant
  }

  public var id: String
  public var role: Role
  public var text: String
  public var reasoning: String
  public var createdAt: Date?
  public var tools: [OpenCodeToolCall]

  public init(
    id: String,
    role: Role,
    text: String,
    reasoning: String = "",
    createdAt: Date? = nil,
    tools: [OpenCodeToolCall] = []
  ) {
    self.id = id
    self.role = role
    self.text = text
    self.reasoning = reasoning
    self.createdAt = createdAt
    self.tools = tools
  }
}

/// OpenCode v2 本地 SQLite 只读访问器（零第三方依赖，仅用系统 SQLite3 只读打开，不加写锁、不改库）
public enum OpenCodeSessionStore {
  public static let refPrefix = "opencode-db://"

  public static var defaultDBPath: String {
    HaiyinPaths.home + "/.local/share/opencode/opencode.db"
  }

  /// 构造统一的虚拟会话引用：`opencode-db://<dbPath>#<sessionId>`
  public static func makeRef(dbPath: String = defaultDBPath, sessionId: String) -> String {
    "\(refPrefix)\(dbPath)#\(sessionId)"
  }

  /// 解析虚拟会话引用；非 OpenCode 引用返回 nil
  public static func parseRef(_ raw: String) -> (dbPath: String, sessionId: String)? {
    guard raw.hasPrefix(refPrefix) else { return nil }
    let body = String(raw.dropFirst(refPrefix.count))
    guard let hash = body.lastIndex(of: "#") else { return nil }
    let dbPath = String(body[..<hash])
    let sessionId = String(body[body.index(after: hash)...])
    guard !dbPath.isEmpty, !sessionId.isEmpty else { return nil }
    return (dbPath, sessionId)
  }

  /// 检查对应的 SQLite 数据库文件是否存在
  public static func exists(_ ref: String) -> Bool {
    guard let parsed = parseRef(ref) else { return false }
    return FileManager.default.fileExists(atPath: parsed.dbPath)
  }

  /// 返回该会话的最新更新时间（优先 `session_v2.time_updated`，读不到时回退数据库文件 mtime）
  public static func modifiedDate(ref: String) -> Date? {
    guard let parsed = parseRef(ref) else { return nil }
    if let meta = readMeta(dbPath: parsed.dbPath, sessionId: parsed.sessionId), let updated = meta.updatedAt {
      return updated
    }
    return HaiyinPaths.modifiedDate(of: parsed.dbPath)
  }

  /// 只读查询单条会话的元信息与 token 统计
  public static func readMeta(ref: String) -> OpenCodeSessionMeta? {
    guard let parsed = parseRef(ref) else { return nil }
    return readMeta(dbPath: parsed.dbPath, sessionId: parsed.sessionId)
  }

  public static func readMeta(dbPath: String, sessionId: String) -> OpenCodeSessionMeta? {
    guard let db = openReadOnly(dbPath) else { return nil }
    defer { sqlite3_close(db) }

    let sql = """
      SELECT s.id, s.directory, s.title, s.model, s.time_created,
             MAX(s.time_updated, COALESCE((SELECT MAX(p.time_updated) FROM session_part p WHERE p.session_id = s.id), 0)),
             s.tokens_input, s.tokens_output, s.tokens_reasoning, s.tokens_cache_read, s.tokens_cache_write, s.cost
      FROM session_v2 s
      WHERE s.id = ?
      LIMIT 1
      """
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
    defer { sqlite3_finalize(stmt) }

    bindText(stmt, index: 1, value: sessionId)
    guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }

    let id = colText(stmt, 0) ?? sessionId
    let directory = colText(stmt, 1) ?? ""
    let title = colText(stmt, 2)
    let model = formatModelName(colText(stmt, 3))
    let createdMs = sqlite3_column_int64(stmt, 4)
    let updatedMs = sqlite3_column_int64(stmt, 5)
    return OpenCodeSessionMeta(
      id: id,
      directory: directory,
      title: title,
      model: model,
      createdAt: createdMs > 0 ? Date(timeIntervalSince1970: Double(createdMs) / 1000.0) : nil,
      updatedAt: updatedMs > 0 ? Date(timeIntervalSince1970: Double(updatedMs) / 1000.0) : nil,
      tokensInput: Int(sqlite3_column_int64(stmt, 6)),
      tokensOutput: Int(sqlite3_column_int64(stmt, 7)),
      tokensReasoning: Int(sqlite3_column_int64(stmt, 8)),
      tokensCacheRead: Int(sqlite3_column_int64(stmt, 9)),
      tokensCacheWrite: Int(sqlite3_column_int64(stmt, 10)),
      cost: sqlite3_column_double(stmt, 11)
    )
  }

  /// 只读查询某会话的全部用户/助手消息与工具调用（按 seq / ordinal 排序）
  public static func readMessages(ref: String) -> [OpenCodeMessage] {
    guard let parsed = parseRef(ref) else { return [] }
    return readMessages(dbPath: parsed.dbPath, sessionId: parsed.sessionId)
  }

  public static func readMessages(dbPath: String, sessionId: String) -> [OpenCodeMessage] {
    guard let db = openReadOnly(dbPath) else { return [] }
    defer { sqlite3_close(db) }

    // 1. 先按 message_id 聚合 session_part（文本与工具调用）
    var partsByMsg: [String: [(type: String, data: String, createdMs: Int64)]] = [:]
    let partSQL = """
      SELECT message_id, type, data, time_created
      FROM session_part
      WHERE session_id = ?
      ORDER BY message_id ASC, ordinal ASC
      """
    var partStmt: OpaquePointer?
    if sqlite3_prepare_v2(db, partSQL, -1, &partStmt, nil) == SQLITE_OK, let partStmt {
      defer { sqlite3_finalize(partStmt) }
      bindText(partStmt, index: 1, value: sessionId)
      while sqlite3_step(partStmt) == SQLITE_ROW {
        guard let mid = colText(partStmt, 0),
              let ptype = colText(partStmt, 1),
              let pdata = colText(partStmt, 2) else { continue }
        let ms = sqlite3_column_int64(partStmt, 3)
        partsByMsg[mid, default: []].append((ptype, pdata, ms))
      }
    }

    // 2. 读取 session_message（按 seq 顺序）
    let msgSQL = """
      SELECT id, type, time_created, data
      FROM session_message
      WHERE session_id = ? AND type IN ('user', 'assistant')
      ORDER BY seq ASC
      """
    var msgStmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, msgSQL, -1, &msgStmt, nil) == SQLITE_OK, let msgStmt else { return [] }
    defer { sqlite3_finalize(msgStmt) }

    bindText(msgStmt, index: 1, value: sessionId)
    var out: [OpenCodeMessage] = []
    while sqlite3_step(msgStmt) == SQLITE_ROW {
      guard let mid = colText(msgStmt, 0),
            let mtype = colText(msgStmt, 1),
            let rawData = colText(msgStmt, 3) else { continue }
      let ms = sqlite3_column_int64(msgStmt, 2)
      let createdAt = ms > 0 ? Date(timeIntervalSince1970: Double(ms) / 1000.0) : nil
      let obj = parseJSONObject(rawData)

      if mtype == "user" {
        let text = (obj?["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !text.isEmpty else { continue }
        out.append(OpenCodeMessage(id: mid, role: .user, text: text, createdAt: createdAt, tools: []))
      } else if mtype == "assistant" {
        let parts = partsByMsg[mid] ?? []
        var texts: [String] = []
        var reasonings: [String] = []
        var tools: [OpenCodeToolCall] = []
        for part in parts {
          guard let pobj = parseJSONObject(part.data) else { continue }
          let partDate = part.createdMs > 0 ? Date(timeIntervalSince1970: Double(part.createdMs) / 1000.0) : createdAt
          switch part.type {
          case "text":
            if let t = pobj["text"] as? String {
              let trimmed = t.trimmingCharacters(in: .whitespacesAndNewlines)
              if !trimmed.isEmpty { texts.append(trimmed) }
            }
          case "reasoning":
            if let t = pobj["text"] as? String {
              let trimmed = t.trimmingCharacters(in: .whitespacesAndNewlines)
              if !trimmed.isEmpty { reasonings.append(trimmed) }
            }
          case "tool":
            let name = (pobj["name"] as? String) ?? (pobj["tool"] as? String) ?? "tool"
            let callId = pobj["id"] as? String
            let stateObj = pobj["state"] as? [String: Any]
            let status = (stateObj?["status"] as? String) ?? "completed"
            let inputJSON: String? = {
              guard let inp = stateObj?["input"],
                    JSONSerialization.isValidJSONObject(inp),
                    let d = try? JSONSerialization.data(withJSONObject: inp) else { return nil }
              return String(data: d, encoding: .utf8)
            }()
            let outputText = stateObj?["output"] as? String
            let errorText = stateObj?["error"] as? String
            tools.append(OpenCodeToolCall(
              id: callId,
              name: name,
              status: status,
              inputJSON: inputJSON,
              outputText: outputText,
              errorText: errorText,
              createdAt: partDate
            ))
          default:
            break
          }
        }
        let joinedText = texts.joined(separator: "\n\n")
        let joinedReasoning = reasonings.joined(separator: "\n\n")
        if !joinedText.isEmpty || !joinedReasoning.isEmpty || !tools.isEmpty {
          out.append(OpenCodeMessage(
            id: mid,
            role: .assistant,
            text: joinedText,
            reasoning: joinedReasoning,
            createdAt: createdAt,
            tools: tools
          ))
        }
      }
    }
    return out
  }

  // MARK: - SQLite Helpers

  private static func openReadOnly(_ dbPath: String) -> OpaquePointer? {
    guard FileManager.default.fileExists(atPath: dbPath) else { return nil }
    var db: OpaquePointer?
    let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
    guard sqlite3_open_v2(dbPath, &db, flags, nil) == SQLITE_OK, let db else {
      if let db { sqlite3_close(db) }
      return nil
    }
    sqlite3_busy_timeout(db, 1000)
    return db
  }

  private static func bindText(_ stmt: OpaquePointer, index: Int32, value: String) {
    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    sqlite3_bind_text(stmt, index, value, -1, transient)
  }

  private static func colText(_ stmt: OpaquePointer, _ index: Int32) -> String? {
    guard let ptr = sqlite3_column_text(stmt, index) else { return nil }
    return String(cString: ptr)
  }

  private static func parseJSONObject(_ raw: String) -> [String: Any]? {
    guard let data = raw.data(using: .utf8) else { return nil }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
  }

  /// OpenCode v2 `session_v2.model` 可能是 JSON 字符串 `{"id":"...","providerID":"..."}`，归一化为 `providerID/id`
  static func formatModelName(_ raw: String?) -> String? {
    guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
    if trimmed.hasPrefix("{"), let obj = parseJSONObject(trimmed) {
      let id = (obj["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      let provider = (obj["providerID"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      if !provider.isEmpty && !id.isEmpty {
        return id.hasPrefix(provider + "/") ? id : "\(provider)/\(id)"
      }
      if !id.isEmpty { return id }
    }
    return trimmed
  }
}
