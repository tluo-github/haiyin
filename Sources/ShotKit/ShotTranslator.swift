import AppKit
import Foundation
import SwiftUI
import Translation

/// `~/.haiyin/serve.json` 配置结构（遵循 T200 接口约定）。
public struct ShotServeConfig: Codable, Equatable, Sendable {
  public let backend: String
  public let key: String
  public let port: Int

  public init(backend: String, key: String, port: Int) {
    self.backend = backend
    self.key = key
    self.port = port
  }

  public var displayBackend: String {
    switch backend.lowercased() {
    case "claude": return "Claude"
    case "agy": return "agy"
    default: return backend.isEmpty ? "本机翻译" : backend
    }
  }

  public static var defaultPath: String {
    ShotDaemonPaths.haiyinDir + "/serve.json"
  }

  public static func load(from path: String = defaultPath) -> ShotServeConfig? {
    guard let data = FileManager.default.contents(atPath: path) else { return nil }
    guard let cfg = try? JSONDecoder().decode(ShotServeConfig.self, from: data),
          cfg.port > 0, cfg.port <= 65535, !cfg.key.isEmpty else {
      return nil
    }
    return cfg
  }
}

/// 单次批量翻译结果：译文数组与屏幕角标来源文案（不进导出图）。
public struct ShotTranslationResult: Equatable, Sendable {
  public let translations: [String]
  public let sourceLabel: String

  public init(translations: [String], sourceLabel: String) {
    self.translations = translations
    self.sourceLabel = sourceLabel
  }
}

/// 翻译解析和调度错误。
public enum ShotTranslationError: LocalizedError, Equatable {
  case invalidResponse(String)
  case serviceError(String)
  case unsupportedLanguage
  case downloadCancelled
  case systemUnavailable(String)

  public var errorDescription: String? {
    switch self {
    case .invalidResponse(let detail): return detail
    case .serviceError(let msg): return msg
    case .unsupportedLanguage: return "系统暂不支持这两种语言之间的翻译"
    case .downloadCancelled: return "语言包下载已取消或未完成，请重试或到「系统设置 → 通用 → 语言与地区 → 翻译语言」下载"
    case .systemUnavailable(let msg): return msg
    }
  }
}

/// 翻译调度器：优先走本机翻译服务（`serve.json`），未开启或出错时退回系统 Translation 框架。
public enum ShotTranslator {
  public typealias ServeTransport = @Sendable (URLRequest) async throws -> (Data, URLResponse)
  public typealias SystemFallback = @Sendable (_ texts: [String], _ source: Locale.Language, _ target: Locale.Language) async throws -> [String]

  /// 不走系统代理、超时 45 秒的独立 URLSession。
  public static let directSession: URLSession = {
    let config = URLSessionConfiguration.ephemeral
    config.connectionProxyDictionary = [:]
    config.timeoutIntervalForRequest = 45
    config.timeoutIntervalForResource = 45
    config.requestCachePolicy = .reloadIgnoringLocalCacheData
    config.urlCache = nil
    return URLSession(configuration: config)
  }()

  /// 构造发往 `POST http://127.0.0.1:<port>/v1/chat/completions` 的非流式请求。
  public static func makeServeRequest(
    texts: [String],
    target: Locale.Language,
    config: ShotServeConfig
  ) throws -> URLRequest {
    guard let url = URL(string: "http://127.0.0.1:\(config.port)/v1/chat/completions") else {
      throw ShotTranslationError.invalidResponse("本机翻译服务地址无效")
    }
    let userJSONData = try JSONEncoder().encode(texts)
    let userJSON = String(decoding: userJSONData, as: UTF8.self)
    let targetName = target.languageCode?.identifier == "en" ? "English" : "简体中文"

    let systemPrompt = """
      你是屏幕截图原地翻译助手。将用户提供的 JSON 字符串数组逐项翻译成\(targetName)，并返回一个与输入长度完全相同的 JSON 字符串数组，顺序一一对应。
      规则：
      1. 严禁合并、拆分、增删任何条目，返回数组长度必须严格等于 \(texts.count)。
      2. 产品名、模型名、版本号、命令行参数、路径、快捷键（如 Opus 5.5、--model、/fast、enter、esc、↑/↓、←/→）保留原文不译。
      3. 已经是目标语言或无需翻译的项直接原样返回。
      4. 译文简洁自然，贴合原界面语境；只输出合法的 JSON 字符串数组，不要代码块围栏、不要解释或多余字符。
      """

    struct Message: Encodable {
      let role: String
      let content: String
    }
    struct Payload: Encodable {
      let model: String
      let stream: Bool
      let messages: [Message]
    }

    let payload = Payload(
      model: "haiyin",
      stream: false,
      messages: [
        Message(role: "system", content: systemPrompt),
        Message(role: "user", content: userJSON),
      ]
    )

    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.timeoutInterval = 45
    request.setValue("Bearer \(config.key)", forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = try JSONEncoder().encode(payload)
    return request
  }

  /// 剥离可能包裹在外部的 Markdown 代码块围栏（如 ```json ... ```）。
  public static func stripCodeFence(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.hasPrefix("```") else { return trimmed }

    var lines = trimmed.components(separatedBy: .newlines)
    guard lines.count >= 2 else { return trimmed }
    // 去掉首行 ``` 或 ```json
    lines.removeFirst()
    // 去掉尾行 ```
    if let last = lines.last, last.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
      lines.removeLast()
    }
    return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// 解析模型输出文本为长度严格等于 expectedCount 的字符串数组（纯函数，便于单测）。
  public static func parseTranslatedArray(_ content: String, expectedCount: Int) throws -> [String] {
    let cleaned = stripCodeFence(content)
    guard let data = cleaned.data(using: .utf8) else {
      throw ShotTranslationError.invalidResponse("翻译结果编码无效")
    }
    let decoded: [String]
    do {
      decoded = try JSONDecoder().decode([String].self, from: data)
    } catch {
      throw ShotTranslationError.invalidResponse("翻译结果不是合法 JSON 数组")
    }
    guard decoded.count == expectedCount else {
      throw ShotTranslationError.invalidResponse("翻译结果条目数不匹配（期望 \(expectedCount)，实际 \(decoded.count)）")
    }
    return decoded
  }

  /// 解析 OpenAI 非流式响应体，取出 choices[0].message.content。
  public static func parseChatCompletionContent(from data: Data) throws -> String {
    struct Response: Decodable {
      struct Choice: Decodable {
        struct Message: Decodable {
          let content: String?
        }
        let message: Message?
      }
      let choices: [Choice]?
    }
    let decoded = try JSONDecoder().decode(Response.self, from: data)
    guard let content = decoded.choices?.first?.message?.content else {
      throw ShotTranslationError.invalidResponse("本机服务返回缺少译文内容")
    }
    return content
  }

  /// 解析 T200 错误响应 `{"error":{"message":"..."}}`。
  public static func parseServiceErrorMessage(from data: Data) -> String? {
    struct ErrorEnvelope: Decodable {
      struct Body: Decodable {
        let message: String?
      }
      let error: Body?
    }
    guard let msg = (try? JSONDecoder().decode(ErrorEnvelope.self, from: data))?.error?.message else {
      return nil
    }
    let trimmed = msg.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
  }

  /// 翻译一组文本块：先试本机服务，失败或未开启则退回系统翻译。
  public static func translate(
    texts: [String],
    source: Locale.Language,
    target: Locale.Language,
    serveConfigPath: String = ShotServeConfig.defaultPath,
    transport: ServeTransport? = nil,
    systemFallback: SystemFallback
  ) async throws -> ShotTranslationResult {
    guard !texts.isEmpty else {
      return ShotTranslationResult(translations: [], sourceLabel: "")
    }

    var fallbackReason: String?
    if let config = ShotServeConfig.load(from: serveConfigPath) {
      let send = transport ?? { request in
        try await directSession.data(for: request)
      }
      do {
        let request = try makeServeRequest(texts: texts, target: target, config: config)
        let (data, response) = try await send(request)
        try Task.checkCancellation()
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
          fallbackReason = parseServiceErrorMessage(from: data) ?? "本机服务返回错误（\(http.statusCode)）"
        } else {
          let content = try parseChatCompletionContent(from: data)
          let translated = try parseTranslatedArray(content, expectedCount: texts.count)
          return ShotTranslationResult(translations: translated, sourceLabel: config.displayBackend)
        }
      } catch is CancellationError {
        throw CancellationError()
      } catch let urlError as URLError where isServiceNotRunning(urlError) {
        // 服务没开（连不上 localhost）：安静退回系统翻译，不报错误原因
        fallbackReason = nil
      } catch let urlError as URLError where urlError.code == .networkConnectionLost {
        fallbackReason = "本机翻译服务中断"
      } catch let urlError as URLError where urlError.code == .timedOut {
        fallbackReason = "本机翻译超时"
      } catch let err as ShotTranslationError {
        fallbackReason = err.localizedDescription
      } catch {
        fallbackReason = error.localizedDescription
      }
    }

    try Task.checkCancellation()
    let translated = try await systemFallback(texts, source, target)
    try Task.checkCancellation()
    let label = fallbackReason.map { "系统翻译 · \($0)" } ?? "系统翻译"
    return ShotTranslationResult(translations: translated, sourceLabel: label)
  }

  private static func isServiceNotRunning(_ error: URLError) -> Bool {
    switch error.code {
    case .cannotConnectToHost, .cannotFindHost, .notConnectedToInternet:
      return true
    default:
      return false
    }
  }
}

// MARK: - 挂在遮罩窗口里的隐藏系统翻译承载视图

/// 承载 SwiftUI `.translationTask` 的无界面控制器，避免单独弹出翻译窗口。
@MainActor
final class ShotSystemTranslatorHost {
  var onBeforeSystemDialog: (() -> Void)?
  var onAfterSystemDialog: (() -> Void)?

  private final class Model: ObservableObject {
    @Published var configuration: TranslationSession.Configuration?
    /// 当前生效轮次 ID，防止旧轮次收尾误清掉新轮次的 configuration。
    var activeJobID: UUID?
    var pending: (
      id: UUID,
      texts: [String],
      needsDialog: Bool,
      onBeforeDialog: (() -> Void)?,
      onAfterDialog: (() -> Void)?,
      continuation: CheckedContinuation<[String], Error>
    )?
  }

  private struct CarrierView: View {
    @ObservedObject var model: Model

    var body: some View {
      Color.clear
        .frame(width: 1, height: 1)
        .allowsHitTesting(false)
        .translationTask(model.configuration) { session in
          await run(session)
        }
    }

    @MainActor
    private func run(_ session: TranslationSession) async {
      guard let job = model.pending else {
        if model.activeJobID == nil {
          model.configuration = nil
        }
        return
      }
      model.pending = nil
      let jobID = job.id
      var preparing = true
      var loweredOverlay = false
      defer {
        if loweredOverlay { job.onAfterDialog?() }
        if model.activeJobID == jobID {
          model.activeJobID = nil
          model.configuration = nil
        }
      }
      do {
        if job.needsDialog {
          loweredOverlay = true
          job.onBeforeDialog?()
        }
        try await session.prepareTranslation()
        if loweredOverlay {
          loweredOverlay = false
          job.onAfterDialog?()
        }
        preparing = false
        let requests = job.texts.enumerated().map { idx, text in
          TranslationSession.Request(sourceText: text, clientIdentifier: "\(idx)")
        }
        let responses = try await session.translations(from: requests)
        var output = job.texts
        for res in responses {
          if let id = res.clientIdentifier, let idx = Int(id), output.indices.contains(idx) {
            output[idx] = res.targetText
          }
        }
        job.continuation.resume(returning: output)
      } catch TranslationError.unsupportedLanguagePairing,
              TranslationError.unsupportedSourceLanguage,
              TranslationError.unsupportedTargetLanguage {
        job.continuation.resume(throwing: ShotTranslationError.unsupportedLanguage)
      } catch is CancellationError {
        job.continuation.resume(throwing: CancellationError())
      } catch {
        if preparing {
          job.continuation.resume(throwing: ShotTranslationError.downloadCancelled)
        } else {
          job.continuation.resume(throwing: ShotTranslationError.systemUnavailable(error.localizedDescription))
        }
      }
    }
  }

  private let model = Model()
  let view: NSView

  init() {
    let hosting = NSHostingView(rootView: CarrierView(model: model))
    hosting.frame = NSRect(x: 0, y: 0, width: 1, height: 1)
    hosting.alphaValue = 0.001
    self.view = hosting
  }

  func cancel() {
    if let pending = model.pending {
      model.pending = nil
      pending.continuation.resume(throwing: CancellationError())
    }
    model.activeJobID = nil
    model.configuration = nil
  }

  func translate(
    texts: [String],
    source: Locale.Language,
    target: Locale.Language
  ) async throws -> [String] {
    cancel()
    let availability = await LanguageAvailability().status(from: source, to: target)
    switch availability {
    case .unsupported:
      throw ShotTranslationError.unsupportedLanguage
    case .installed, .supported:
      break
    @unknown default:
      break
    }
    let needsDialog = (availability == .supported)
    let jobID = UUID()

    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        model.activeJobID = jobID
        model.pending = (
          id: jobID,
          texts: texts,
          needsDialog: needsDialog,
          onBeforeDialog: onBeforeSystemDialog,
          onAfterDialog: onAfterSystemDialog,
          continuation: continuation
        )
        model.configuration = TranslationSession.Configuration(source: source, target: target)
      }
    } onCancel: {
      Task { @MainActor [weak self] in
        guard let self, self.model.activeJobID == jobID else { return }
        self.cancel()
      }
    }
  }
}
