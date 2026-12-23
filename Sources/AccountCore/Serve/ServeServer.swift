import Darwin
import Foundation
import Network

// MARK: - 串行队列（同一时刻只处理一个翻译请求，其余按 FIFO 排队）

actor ServeTurnQueue {
  private var busy = false
  private var waiters: [CheckedContinuation<Void, Never>] = []

  func run<T: Sendable>(_ operation: () async throws -> T) async throws -> T {
    await acquire()
    defer { release() }
    return try await operation()
  }

  private func acquire() async {
    if !busy {
      busy = true
      return
    }
    await withCheckedContinuation { cont in
      waiters.append(cont)
    }
  }

  private func release() {
    if let next = waiters.first {
      waiters.removeFirst()
      next.resume()
    } else {
      busy = false
    }
  }
}

/// 仅触发一次的线程安全标记（避免在 @Sendable 闭包里捕获可变局部变量）。
private final class ServeOnceFlag: @unchecked Sendable {
  private let lock = NSLock()
  private var fired = false

  func tryFire() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    if fired { return false }
    fired = true
    return true
  }
}

/// 跟踪单条客户端连接状态与流式写入标记，确保客户端断开后只丢弃输出、不打断后端读取。
private final class ServeStreamSink: @unchecked Sendable {
  private let lock = NSLock()
  private let connection: NWConnection
  private let corsOrigin: String?
  private let completionID: String
  private let created: Int
  private var disconnected = false
  private var headersSent = false

  init(connection: NWConnection, corsOrigin: String?, completionID: String, created: Int) {
    self.connection = connection
    self.corsOrigin = corsOrigin
    self.completionID = completionID
    self.created = created
  }

  func markDisconnected() {
    lock.lock()
    disconnected = true
    lock.unlock()
  }

  var isDisconnected: Bool {
    lock.lock()
    defer { lock.unlock() }
    return disconnected
  }

  var hasStartedStreaming: Bool {
    lock.lock()
    defer { lock.unlock() }
    return headersSent
  }

  func sendDelta(_ text: String) {
    guard !text.isEmpty else { return }
    lock.lock()
    if disconnected {
      lock.unlock()
      return
    }
    let needHeaders = !headersSent
    headersSent = true
    lock.unlock()

    var payload = Data()
    if needHeaders {
      payload.append(ServeHTTPResponseBuilder.sseHeaders(corsOrigin: corsOrigin))
    }
    payload.append(ServeHTTPResponseBuilder.sseDeltaChunk(id: completionID, created: created, content: text))
    sendRaw(payload, closeAfter: false)
  }

  func sendFinishAndClose() {
    lock.lock()
    if disconnected {
      lock.unlock()
      connection.cancel()
      return
    }
    let needHeaders = !headersSent
    headersSent = true
    disconnected = true
    lock.unlock()

    var payload = Data()
    if needHeaders {
      payload.append(ServeHTTPResponseBuilder.sseHeaders(corsOrigin: corsOrigin))
    }
    payload.append(ServeHTTPResponseBuilder.sseStopChunk(id: completionID, created: created))
    sendRaw(payload, closeAfter: true)
  }

  func sendErrorAndClose(_ error: ServeAPIError) {
    lock.lock()
    if disconnected {
      lock.unlock()
      connection.cancel()
      return
    }
    let alreadyStreaming = headersSent
    disconnected = true
    lock.unlock()

    let payload: Data
    if alreadyStreaming {
      payload = ServeHTTPResponseBuilder.sseErrorChunk(error)
    } else {
      payload = ServeHTTPResponseBuilder.errorResponse(error, corsOrigin: corsOrigin)
    }
    sendRaw(payload, closeAfter: true)
  }

  private func sendRaw(_ data: Data, closeAfter: Bool) {
    connection.send(content: data, completion: .contentProcessed { [weak self] err in
      if err != nil {
        self?.markDisconnected()
        self?.connection.cancel()
        return
      }
      if closeAfter {
        self?.connection.cancel()
      }
    })
  }
}

// MARK: - 本机翻译 HTTP 服务（Network.NWListener 绑死 127.0.0.1）

public final class ServeServer: @unchecked Sendable {
  public static let requestTimeoutSeconds: TimeInterval = 60

  private let configStore: ServeConfigStore
  private let port: Int
  private let claudeBackend: any TranslateBackend
  private let agyBackend: any TranslateBackend
  private let queue = ServeTurnQueue()
  private let listenerQueue = DispatchQueue(label: "local.luotao.haiyin.serve.listener", qos: .userInitiated)
  private let logHandler: @Sendable (String) -> Void
  private let onFatalError: (@Sendable (String) -> Void)?
  private let listenerLock = NSLock()
  private var listener: NWListener?
  private var stopped = false

  public init(
    configStore: ServeConfigStore = ServeConfigStore(),
    port: Int? = nil,
    claudeBackend: (any TranslateBackend)? = nil,
    agyBackend: (any TranslateBackend)? = nil,
    logHandler: @escaping @Sendable (String) -> Void = { line in
      FileHandle.standardOutput.write(Data((line + "\n").utf8))
    },
    onFatalError: (@Sendable (String) -> Void)? = nil
  ) {
    self.configStore = configStore
    let initial = configStore.current()
    self.port = port ?? initial.port
    self.claudeBackend = claudeBackend ?? ClaudeTranslateBackend()
    self.agyBackend = agyBackend ?? AgyTranslateBackend()
    self.logHandler = logHandler
    self.onFatalError = onFatalError
  }

  public func start() async throws {
    // 忽略 SIGPIPE，防止写入已断开管道/套接字杀掉服务进程
    signal(SIGPIPE, SIG_IGN)

    guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)), port >= 1, port <= 65535 else {
      throw AccountError("非法监听端口：\(port)")
    }

    let params = NWParameters.tcp
    params.allowLocalEndpointReuse = true
    params.requiredLocalEndpoint = NWEndpoint.hostPort(
      host: NWEndpoint.Host("127.0.0.1"),
      port: nwPort
    )

    let nwListener = try NWListener(using: params)
    storeListener(nwListener)

    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
      let once = ServeOnceFlag()

      nwListener.stateUpdateHandler = { [weak self] state in
        guard let self else { return }
        switch state {
        case .ready:
          if once.tryFire() { cont.resume() }
        case .failed(let error):
          let reason = "监听 127.0.0.1:\(self.port) 失败：\(error)"
          if once.tryFire() {
            cont.resume(throwing: AccountError(reason))
          } else if !self.isStopped() {
            self.log("[\(self.timestamp())] serve listener failed: \(error)")
            self.onFatalError?(reason)
          }
        case .cancelled:
          if once.tryFire() {
            cont.resume(throwing: AccountError("监听器已取消"))
          }
        default:
          break
        }
      }

      nwListener.newConnectionHandler = { [weak self] connection in
        self?.handleConnection(connection)
      }

      nwListener.start(queue: listenerQueue)
    }

    let initialConfig = configStore.current()
    log("[\(timestamp())] serve listening 127.0.0.1:\(port) backend=\(initialConfig.backend.rawValue)")

    // Claude 启动即预热；agy 惰性启动（首次用到才起）
    if initialConfig.backend == .claude {
      Task {
        await claudeBackend.warmup()
      }
    }
  }

  private func isStopped() -> Bool {
    listenerLock.lock()
    defer { listenerLock.unlock() }
    return stopped
  }

  private func storeListener(_ nwListener: NWListener) {
    listenerLock.lock()
    defer { listenerLock.unlock() }
    self.listener = nwListener
  }

  private func takeListenerForStop() -> (alreadyStopped: Bool, listener: NWListener?) {
    listenerLock.lock()
    defer { listenerLock.unlock() }
    if stopped { return (true, nil) }
    stopped = true
    let current = listener
    listener = nil
    return (false, current)
  }

  public func stop() async {
    let taken = takeListenerForStop()
    if taken.alreadyStopped { return }

    taken.listener?.cancel()
    await claudeBackend.shutdown()
    await agyBackend.shutdown()
    log("[\(timestamp())] serve stopped")
  }

  private func handleConnection(_ connection: NWConnection) {
    connection.start(queue: listenerQueue)
    receiveRequest(on: connection, buffer: Data())
  }

  private func receiveRequest(on connection: NWConnection, buffer: Data) {
    connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
      guard let self else {
        connection.cancel()
        return
      }
      if error != nil {
        connection.cancel()
        return
      }
      var nextBuffer = buffer
      if let data, !data.isEmpty {
        nextBuffer.append(data)
      }

      switch ServeHTTPParser.parse(nextBuffer) {
      case .needMore:
        if isComplete {
          self.sendFinal(ServeHTTPResponseBuilder.errorResponse(.badRequest("连接提前关闭，请求不完整"), corsOrigin: nil), on: connection)
          return
        }
        self.receiveRequest(on: connection, buffer: nextBuffer)

      case .tooLarge:
        self.logRequest(method: "POST", path: "/v1/chat/completions", backend: nil, chars: 0, ms: 0, status: 413)
        self.sendFinal(ServeHTTPResponseBuilder.errorResponse(.tooLarge, corsOrigin: nil), on: connection)

      case .badRequest(let detail):
        self.logRequest(method: "?", path: "?", backend: nil, chars: 0, ms: 0, status: 400)
        self.sendFinal(ServeHTTPResponseBuilder.errorResponse(.badRequest(detail), corsOrigin: nil), on: connection)

      case .complete(let request, _):
        Task {
          await self.dispatch(request: request, on: connection)
        }
      }
    }
  }

  private func dispatch(request: ServeHTTPRequest, on connection: NWConnection) async {
    let startTime = Date()
    let config = configStore.current()

    let corsOrigin: String?
    switch ServeSecurity.validate(request: request, expectedKey: config.key, port: port) {
    case .preflight(let origin):
      logRequest(method: request.method, path: request.path, backend: nil, chars: 0, ms: elapsedMs(since: startTime), status: 204)
      sendFinal(ServeHTTPResponseBuilder.preflight(corsOrigin: origin), on: connection)
      return
    case .reject(let apiError):
      logRequest(method: request.method, path: request.path, backend: nil, chars: 0, ms: elapsedMs(since: startTime), status: apiError.statusCode)
      sendFinal(ServeHTTPResponseBuilder.errorResponse(apiError, corsOrigin: nil), on: connection)
      return
    case .allow(let origin):
      corsOrigin = origin
    }

    switch (request.method, request.path) {
    case ("GET", "/v1/models"):
      logRequest(method: "GET", path: "/v1/models", backend: config.backend, chars: 0, ms: elapsedMs(since: startTime), status: 200)
      sendFinal(ServeHTTPResponseBuilder.modelsResponse(corsOrigin: corsOrigin), on: connection)

    case ("POST", "/v1/chat/completions"):
      await handleChatCompletions(request: request, config: config, corsOrigin: corsOrigin, startTime: startTime, connection: connection)

    case (_, "/v1/models"), (_, "/v1/chat/completions"):
      logRequest(method: request.method, path: request.path, backend: config.backend, chars: 0, ms: elapsedMs(since: startTime), status: 405)
      sendFinal(ServeHTTPResponseBuilder.errorResponse(.methodNotAllowed, corsOrigin: corsOrigin), on: connection)

    default:
      logRequest(method: request.method, path: request.path, backend: config.backend, chars: 0, ms: elapsedMs(since: startTime), status: 404)
      sendFinal(ServeHTTPResponseBuilder.errorResponse(.notFound, corsOrigin: corsOrigin), on: connection)
    }
  }

  private func handleChatCompletions(
    request: ServeHTTPRequest,
    config: ServeConfig,
    corsOrigin: String?,
    startTime: Date,
    connection: NWConnection
  ) async {
    let chatReq: ServeChatRequest
    switch ServeChatParser.parse(request.body) {
    case .failure(let err):
      logRequest(method: "POST", path: "/v1/chat/completions", backend: config.backend, chars: 0, ms: elapsedMs(since: startTime), status: err.statusCode)
      sendFinal(ServeHTTPResponseBuilder.errorResponse(err, corsOrigin: corsOrigin), on: connection)
      return
    case .success(let parsed):
      chatReq = parsed
    }

    let completionID = "chatcmpl-" + UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(24)
    let created = Int(Date().timeIntervalSince1970)
    let chars = chatReq.totalCharacters
    let sink = ServeStreamSink(connection: connection, corsOrigin: corsOrigin, completionID: completionID, created: created)

    // 监听客户端主动断开：只把 sink 标成断开，不取消后端读取，防止污染下一轮
    connection.stateUpdateHandler = { state in
      switch state {
      case .failed, .cancelled:
        sink.markDisconnected()
      default:
        break
      }
    }

    // 读一次探测对端关闭（TCP FIN）
    connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, isComplete, error in
      if isComplete || error != nil {
        sink.markDisconnected()
      }
    }

    // 入队后再读一次配置，保证刚切完后端排队中的请求也能立刻走新后端
    do {
      let result: (backend: ServeBackendKind, text: String)? = try await queue.run {
        // 客户端在排队期间已断开：直接放弃，不调后端、不浪费额度
        if sink.isDisconnected {
          return nil
        }
        let activeConfig = self.configStore.current()
        let backendKind = activeConfig.backend
        let backend = self.backend(for: backendKind)
        let prompt = ServePrompt.build(messages: chatReq.messages, backend: backendKind)

        let text = try await backend.translate(
          prompt: prompt,
          timeout: Self.requestTimeoutSeconds,
          onDelta: { delta in
            if chatReq.stream {
              sink.sendDelta(delta)
            }
          }
        )
        return (backendKind, text)
      }

      guard let result else {
        connection.cancel()
        logRequest(method: "POST", path: "/v1/chat/completions", backend: configStore.current().backend, chars: chars, ms: elapsedMs(since: startTime), status: 499)
        return
      }

      if chatReq.stream {
        sink.sendFinishAndClose()
      } else {
        let data = ServeHTTPResponseBuilder.chatCompletionResponse(
          id: completionID,
          created: created,
          content: result.text,
          corsOrigin: corsOrigin
        )
        sendFinal(data, on: connection)
      }
      logRequest(method: "POST", path: "/v1/chat/completions", backend: result.backend, chars: chars, ms: elapsedMs(since: startTime), status: 200)
    } catch let err as ServeBackendError {
      let apiError = err.toAPIError()
      if chatReq.stream {
        sink.sendErrorAndClose(apiError)
      } else {
        sendFinal(ServeHTTPResponseBuilder.errorResponse(apiError, corsOrigin: corsOrigin), on: connection)
      }
      logRequest(method: "POST", path: "/v1/chat/completions", backend: configStore.current().backend, chars: chars, ms: elapsedMs(since: startTime), status: apiError.statusCode)
    } catch {
      let apiError = ServeAPIError.backendUnavailable(error.localizedDescription)
      if chatReq.stream {
        sink.sendErrorAndClose(apiError)
      } else {
        sendFinal(ServeHTTPResponseBuilder.errorResponse(apiError, corsOrigin: corsOrigin), on: connection)
      }
      logRequest(method: "POST", path: "/v1/chat/completions", backend: configStore.current().backend, chars: chars, ms: elapsedMs(since: startTime), status: apiError.statusCode)
    }
  }

  private func backend(for kind: ServeBackendKind) -> any TranslateBackend {
    switch kind {
    case .claude: return claudeBackend
    case .agy: return agyBackend
    }
  }

  private func sendFinal(_ data: Data, on connection: NWConnection) {
    connection.send(content: data, completion: .contentProcessed { _ in
      connection.cancel()
    })
  }

  private func elapsedMs(since start: Date) -> Int {
    max(0, Int(Date().timeIntervalSince(start) * 1000))
  }

  private func timestamp() -> String {
    accountISOFormatter.string(from: Date())
  }

  /// 日志严格只记录时间、后端、字数、耗时、状态码，绝不记录原文、译文或 Key。
  private func logRequest(
    method: String,
    path: String,
    backend: ServeBackendKind?,
    chars: Int,
    ms: Int,
    status: Int
  ) {
    let backendTag = backend?.rawValue ?? "-"
    log("[\(timestamp())] \(method) \(path) backend=\(backendTag) chars=\(chars) ms=\(ms) status=\(status)")
  }

  private func log(_ line: String) {
    logHandler(line)
  }
}
