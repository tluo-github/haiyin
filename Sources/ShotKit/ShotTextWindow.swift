import AppKit
import NaturalLanguage
import SwiftUI
import Translation
import Vision

enum ShotOCR {
  static func read(_ image: CGImage) throws -> String {
    let request = VNRecognizeTextRequest()
    request.recognitionLanguages = ["zh-Hans", "en-US"]
    request.recognitionLevel = .accurate
    try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
    return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
      .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
  }

  static func readBlocks(_ image: CGImage) throws -> [ShotTextBlock] {
    let request = VNRecognizeTextRequest()
    request.recognitionLanguages = ["zh-Hans", "en-US"]
    request.recognitionLevel = .accurate
    try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
    let imageSize = CGSize(width: image.width, height: image.height)
    let inkMap = ShotInPlace.InkMap(image: image)
    var blocks: [ShotTextBlock] = []
    for observation in request.results ?? [] {
      guard let candidate = observation.topCandidates(1).first else { continue }
      let raw = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !raw.isEmpty else { continue }
      blocks.append(contentsOf: ShotInPlace.extractBlocks(from: candidate,
                                                          observationBox: observation.boundingBox,
                                                          imageSize: imageSize,
                                                          inkMap: inkMap))
    }
    return ShotInPlace.sortBlocks(blocks)
  }

  static func languages(_ text: String) -> (source: Locale.Language, target: Locale.Language) {
    let language = NLLanguageRecognizer.dominantLanguage(for: text) ?? .english
    let source = Locale.Language(identifier: language.rawValue)
    return (source, Locale.Language(identifier: source.languageCode == "zh" ? "en" : "zh-Hans"))
  }
}

/// 在文字框和翻译按钮收到按键前处理关闭，只作用于当前结果窗。
private final class ShotResultWindow: NSWindow {
  override func sendEvent(_ event: NSEvent) {
    if event.type == .keyDown, event.keyCode == 53,
       event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
       (firstResponder as? NSTextInputClient)?.hasMarkedText() != true {
      performClose(nil)
      return
    }
    // 输入法正在选字时，Esc 交给系统取消选字。
    super.sendEvent(event)
  }

  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    if event.type == .keyDown,
       event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command,
       event.charactersIgnoringModifiers?.lowercased() == "w" {
      performClose(nil)
      return true
    }
    return super.performKeyEquivalent(with: event)
  }
}

@MainActor
final class ShotTextWindow: NSWindowController, NSWindowDelegate {
  var onClose: (() -> Void)?

  init(image: CGImage) {
    let content = ShotTextView(image: image)
    let window = ShotResultWindow(contentViewController: NSHostingController(rootView: content))
    window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
    window.title = "海印截图"
    window.setContentSize(NSSize(width: 800, height: 460))
    window.center()
    window.isReleasedWhenClosed = false
    super.init(window: window)
    window.delegate = self
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("不支持") }

  func windowWillClose(_ notification: Notification) {
    window?.contentViewController = nil
    onClose?()
  }
}

struct ShotTextView: View {
  let image: CGImage
  @State private var source = ""
  @State private var translated = ""
  private enum Phase: Equatable {
    case reading, ready, empty, preparing, translating, success, failed(String)
  }

  @State private var phase = Phase.reading
  @State private var configuration: TranslationSession.Configuration?

  private var translating: Bool { phase == .preparing || phase == .translating }
  private var working: Bool { phase == .reading || translating }

  @ViewBuilder private var status: some View {
    switch phase {
    case .reading: Text("正在识别文字…").foregroundStyle(.secondary)
    case .ready, .translating: EmptyView()
    case .empty: Text("没有识别到文字").foregroundStyle(.secondary)
    case .preparing: Text("正在准备语言包，请留意系统下载确认框。").foregroundStyle(.secondary)
    case .success: Label("翻译完成", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
    case .failed(let message):
      Label(message, systemImage: "exclamationmark.triangle.fill")
        .foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
    }
  }

  var body: some View {
    HStack(spacing: 20) {
      Image(decorative: image, scale: 1)
        .resizable().scaledToFit()
        .frame(width: 265)
        .frame(maxHeight: .infinity)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))
      VStack(alignment: .leading, spacing: 12) {
        HStack {
          Text("识别文字").font(.headline)
          Spacer()
          Button("复制全部") { copy(source) }.disabled(source.isEmpty)
          Button(action: translate) {
            HStack(spacing: 6) {
              if translating { ProgressView().controlSize(.small) }
              Text(translating ? "正在翻译…" : "翻译")
            }
          }
          .buttonStyle(.borderedProminent)
          .disabled(working || source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        status.frame(maxWidth: .infinity, alignment: .trailing)
        TextEditor(text: Binding(get: { source }, set: { value in
          guard value != source else { return }
          source = value
          translated = ""
          phase = .ready
        }))
          .font(.body).disabled(working)
          .scrollContentBackground(.hidden)
          .padding(8).background(.background, in: RoundedRectangle(cornerRadius: 8))
        if !translated.isEmpty {
          HStack {
            Text("译文").font(.headline)
            Spacer()
            Button("复制译文") { copy(translated) }
          }
          ScrollView {
            Text(translated).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
          }
          .frame(maxHeight: .infinity)
          .padding(12).background(.background, in: RoundedRectangle(cornerRadius: 8))
        }
      }
    }
    .padding(20)
    .frame(minWidth: 680, minHeight: 380)
    .background(Color(nsColor: .windowBackgroundColor))
    .task {
      do {
        let image = image
        let result = try await Task.detached(priority: .userInitiated) { try ShotOCR.read(image) }.value
        guard !Task.isCancelled else { return }
        source = result
        phase = result.isEmpty ? .empty : .ready
      } catch {
        phase = .failed("识别失败，" + error.localizedDescription)
      }
    }
    .translationTask(configuration) { session in
      await run(session)
    }
  }

  private func copy(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
  }

  private func translate() {
    guard !working else { return }
    phase = .preparing
    translated = ""
    let pair = ShotOCR.languages(source)
    configuration = .init(source: pair.source, target: pair.target)
  }

  private func run(_ session: TranslationSession) async {
    defer { configuration = nil }
    do {
      // 由系统会话询问是否下载，已安装的语言包可直接使用。
      try await session.prepareTranslation()
      phase = .translating
      translated = try await session.translate(source).targetText
      phase = .success
    } catch TranslationError.unsupportedLanguagePairing,
            TranslationError.unsupportedSourceLanguage,
            TranslationError.unsupportedTargetLanguage {
      phase = .failed("翻译失败，系统暂不支持这两种语言之间的翻译。")
    } catch {
      if phase == .preparing {
        phase = .failed("语言包下载已取消或未完成，请点「翻译」重试，或到「系统设置 → 通用 → 语言与地区 → 翻译语言」下载。")
      } else {
        phase = .failed("翻译失败，" + error.localizedDescription)
      }
    }
  }
}
