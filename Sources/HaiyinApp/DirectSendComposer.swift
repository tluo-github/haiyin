import AppKit
import HaiyinCore
import SwiftUI

/// T166：单会话页底栏输入框。App 自己不往终端打字，一律调 `haiyin send <成员ID> - --json`（正文走 stdin）。
enum DirectSendRunner {
  enum Outcome: Equatable {
    case delivered
    /// 带上排队事件的序号，「立即发送」时用来销掉它
    case queued(seq: UInt64?)
    case failed(String)
  }

  static var binary: String { Clix.binary ?? Paths.home + "/.haiyin/bin/haiyin" }

  /// 后台跑 `haiyin send`，不卡主线程
  static func send(
    memberId: String,
    text: String,
    force: Bool = false,
    dropQueuedSeq: UInt64? = nil,
    cancelPrompt: Bool = false
  ) async -> Outcome {
    await withCheckedContinuation { cont in
      DispatchQueue.global(qos: .userInitiated).async {
        cont.resume(returning: runSync(
          memberId: memberId,
          text: text,
          force: force,
          dropQueuedSeq: dropQueuedSeq,
          cancelPrompt: cancelPrompt
        ))
      }
    }
  }

  static func arguments(
    memberId: String,
    force: Bool = false,
    dropQueuedSeq: UInt64? = nil,
    cancelPrompt: Bool = false
  ) -> [String] {
    var args = ["send", memberId, "-", "--json"]
    if cancelPrompt {
      args.append("--cancel-prompt")
    }
    if force {
      args.append("--now")
      if let dropQueuedSeq { args += ["--drop-queued", String(dropQueuedSeq)] }
    }
    return args
  }

  static func runSync(
    memberId: String,
    text: String,
    force: Bool = false,
    dropQueuedSeq: UInt64? = nil,
    cancelPrompt: Bool = false
  ) -> Outcome {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: binary)
    p.arguments = arguments(memberId: memberId, force: force, dropQueuedSeq: dropQueuedSeq, cancelPrompt: cancelPrompt)
    let inPipe = Pipe()
    let outPipe = Pipe()
    let errPipe = Pipe()
    p.standardInput = inPipe
    p.standardOutput = outPipe
    p.standardError = errPipe
    do {
      try p.run()
    } catch {
      return .failed("启动 haiyin 失败：\(error.localizedDescription)")
    }
    inPipe.fileHandleForWriting.write(Data(text.utf8))
    try? inPipe.fileHandleForWriting.close()
    let out = outPipe.fileHandleForReading.readDataToEndOfFile()
    let err = errPipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return parse(status: p.terminationStatus, stdout: out, stderr: err)
  }

  static func parse(status: Int32, stdout: Data, stderr: Data) -> Outcome {
    guard status == 0 else {
      let msg = String(decoding: stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
      return .failed(msg.isEmpty ? "发送失败（退出码 \(status)）" : msg)
    }
    if let res = try? JSONDecoder().decode(HaiyinCoordinator.DirectSendOutcome.self, from: stdout),
       res.status == .queued {
      return .queued(seq: res.mqSeq)
    }
    return .delivered
  }
}

/// 截图预览：`compose=<文字>` 选项预填输入框（只在内存里，不落盘）
@MainActor
enum PreviewCompose {
  static var text: String?
  static let notification = Notification.Name("haiyin.previewCompose")
  /// 截图用：环境变量 `HAIYIN_PREVIEW_ATTACHMENTS`（多个路径用 `|` 分隔）预填附件条
  static var attachments: [String] {
    guard let raw = ProcessInfo.processInfo.environment["HAIYIN_PREVIEW_ATTACHMENTS"] else { return [] }
    return raw.split(separator: "|").map(String.init).filter { !$0.isEmpty }
  }
}

/// T167 / T217：输入框附件（粘贴位图或来自沙箱/临时目录的图存盘，普通目录拖入/粘贴用原路径），发送时路径逐行附在正文后
enum ComposerImages {
  static let imageExts: Set<String> = ["png", "jpg", "jpeg", "gif", "heic", "webp"]

  /// 粘贴图片的存放目录，不自动清理
  static var dir: String { Paths.root + "/state/sends/images" }

  static func isImagePath(_ path: String) -> Bool {
    imageExts.contains((path as NSString).pathExtension.lowercased())
  }

  /// 拼正文：文字 + 空行 + 每张图一行绝对路径；只有图时只发路径行。
  /// 路径带空白（如系统截图「截屏 2026-… .png」）用反引号包住，会话页才认得出来回显
  static func compose(text: String, attachments: [String]) -> String {
    guard !attachments.isEmpty else { return text }
    let paths = attachments
      .map { $0.contains(where: \.isWhitespace) ? "`" + $0 + "`" : $0 }
      .joined(separator: "\n")
    var body = text
    while let last = body.last, last.isWhitespace { body.removeLast() }
    return body.isEmpty ? paths : body + "\n\n" + paths
  }

  /// 把图片写成 png：`<dir>/<yyyyMMdd-HHmmss-SSS>.png`，同毫秒重名加 `-2`、`-3`
  static func save(_ image: NSImage, in dir: String = dir, now: Date = Date()) -> String? {
    guard let tiff = image.tiffRepresentation,
          let rep = NSBitmapImageRep(data: tiff),
          let png = rep.representation(using: .png, properties: [:]) else { return nil }
    return write(png, in: dir, now: now)
  }

  static func write(_ png: Data, in dir: String = dir, now: Date = Date()) -> String? {
    writeData(png, ext: "png", in: dir, now: now)
  }

  private static func writeData(_ data: Data, ext: String, in dir: String, now: Date) -> String? {
    let fm = FileManager.default
    do {
      try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
    } catch {
      return nil
    }
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "yyyyMMdd-HHmmss-SSS"
    let stem = f.string(from: now)
    var path = dir + "/" + stem + "." + ext
    var n = 2
    while fm.fileExists(atPath: path) {
      path = dir + "/" + stem + "-\(n)." + ext
      n += 1
    }
    return fm.createFile(atPath: path, contents: data) ? path : nil
  }

  /// T217：判断是否位于沙箱容器、缓存或系统临时目录（终端 AI 受沙箱限制无权读取，或随时会被清理）
  static func needsLocalCopy(
    _ path: String,
    home: String = NSHomeDirectory(),
    tempDir: String = NSTemporaryDirectory()
  ) -> Bool {
    let normHome = (home as NSString).standardizingPath
    let expanded: String
    if path == "~" {
      expanded = normHome
    } else if path.hasPrefix("~/") {
      expanded = normHome + "/" + path.dropFirst(2)
    } else {
      expanded = (path as NSString).expandingTildeInPath
    }
    let normPath = (expanded as NSString).standardizingPath
    let homeBase = normHome == "/" ? "" : (normHome.hasSuffix("/") ? String(normHome.dropLast()) : normHome)

    var prefixes = [
      homeBase + "/Library/Containers/",
      homeBase + "/Library/Group Containers/",
      homeBase + "/Library/Caches/",
      "/tmp/",
      "/private/tmp/",
      "/var/folders/",
      "/private/var/folders/",
    ]
    let normTemp = (tempDir as NSString).standardizingPath
    if !normTemp.isEmpty, normTemp != "/" {
      prefixes.append(normTemp.hasSuffix("/") ? normTemp : normTemp + "/")
    }
    return prefixes.contains { normPath.hasPrefix($0) }
  }

  /// T217：将图片拷贝到指定目录，保留原扩展名（小写，缺省用 png），命名规则同 `write`
  static func copyFile(_ srcPath: String, in dir: String = dir, now: Date = Date()) -> String? {
    let expanded = (srcPath as NSString).expandingTildeInPath
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: expanded)) else { return nil }
    let rawExt = (expanded as NSString).pathExtension.lowercased()
    let ext = rawExt.isEmpty ? "png" : rawExt
    return writeData(data, ext: ext, in: dir, now: now)
  }

  /// T217：落盘受限路径图片到海印附件目录；普通目录保留原路径，单图读不到时降级从剪贴板位图存 PNG
  static func materialize(
    paths: [String],
    pasteboard: NSPasteboard? = nil,
    in dir: String = dir,
    home: String = NSHomeDirectory(),
    tempDir: String = NSTemporaryDirectory(),
    now: Date = Date()
  ) -> [String] {
    paths.map { path in
      guard needsLocalCopy(path, home: home, tempDir: tempDir) else { return path }
      if let copied = copyFile(path, in: dir, now: now) { return copied }
      if paths.count == 1, let pb = pasteboard,
         let fallback = pastedImagePath(from: pb, in: dir, now: now) {
        return fallback
      }
      return path
    }
  }

  /// 剪贴板 / 拖入里的文件 URL（只取本地文件）
  static func fileURLs(on pb: NSPasteboard) -> [URL] {
    let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
    return urls ?? []
  }

  /// 剪贴板 / 拖入里的图片文件路径
  static func imagePaths(on pb: NSPasteboard) -> [String] {
    fileURLs(on: pb).map(\.path).filter(isImagePath)
  }

  /// 剪贴板里的位图类型（截图是 png + tiff，部分 App 只给 jpeg）
  static let bitmapTypes: [String] = [
    NSPasteboard.PasteboardType.png.rawValue,
    NSPasteboard.PasteboardType.tiff.rawValue,
    "public.jpeg",
  ]

  /// T169：剪贴板能否当附件粘贴——有文件 URL 时看其中有无图片文件；
  /// 否则无字符串且有位图（截图）。粘贴与菜单校验共用
  static func hasAttachableImage(on pb: NSPasteboard) -> Bool {
    if !fileURLs(on: pb).isEmpty { return !imagePaths(on: pb).isEmpty }
    return pb.string(forType: .string) == nil && pb.canReadItem(withDataConformingToTypes: bitmapTypes)
  }

  /// 剪贴板里的位图（截图等）：优先原样 png，否则转 png
  static func pastedImagePath(from pb: NSPasteboard, in dir: String = dir, now: Date = Date()) -> String? {
    if let png = pb.data(forType: .png) { return write(png, in: dir, now: now) }
    if let image = NSImage(pasteboard: pb) { return save(image, in: dir, now: now) }
    return nil
  }
}

/// 输入框 NSTextView：⌘V 粘贴图片 / 图片文件、拖入图片文件 → 附件；Esc 避让输入法组字后尝试打断会话；文字照旧
final class ComposerNSTextView: NSTextView {
  var onAttach: (([String]) -> Void)?
  /// T224：焦点在输入框时按 Esc 的回调；返回 true 表示已消费（如打断 AI 或关预览栏）
  var onEscape: (() -> Bool)?

  override func cancelOperation(_ sender: Any?) {
    if hasMarkedText() {
      // NSTextView 父类本身不实现 cancelOperation:，禁止直接调用 super（会抛 unrecognized selector）；
      // 输入法组字期间直接交给响应链，避免误触发会话打断。
      nextResponder?.tryToPerform(#selector(NSResponder.cancelOperation(_:)), with: sender)
      return
    }
    if let event = NSApp?.currentEvent, event.type == .keyDown {
      let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
      // ⌘. 等非单纯 Esc 的 cancelOperation 交给上层响应链，不误触发 Esc 打断
      if event.keyCode != EscapeInterruptPolicy.escapeKeyCode || !mods.isEmpty {
        nextResponder?.tryToPerform(#selector(NSResponder.cancelOperation(_:)), with: sender)
        return
      }
    }
    if onEscape?() == true {
      return
    }
    // 未消费为打断时静默返回，避免 AppKit 默认弹出系统单词补全干扰输入
  }

  override func paste(_ sender: Any?) {
    let pb = NSPasteboard.general
    // 图片一律在这里 return，不交给 super（纯文本框读不了图，避免插入空内容）
    if ComposerImages.hasAttachableImage(on: pb) {
      let images = ComposerImages.imagePaths(on: pb)
      if !images.isEmpty {
        onAttach?(ComposerImages.materialize(paths: images, pasteboard: pb))
      } else if let path = ComposerImages.pastedImagePath(from: pb) {
        onAttach?([path])
      }
      return
    }
    super.paste(sender)
  }

  /// T169：纯文本框默认只认文字类型，只有图片的剪贴板会让「粘贴」被判不可用、⌘V 被吞
  override var readablePasteboardTypes: [NSPasteboard.PasteboardType] {
    var types = super.readablePasteboardTypes
    for t in [NSPasteboard.PasteboardType.png, .tiff, .fileURL] where !types.contains(t) {
      types.append(t)
    }
    return types
  }

  private var canPasteImage: Bool {
    isEditable && ComposerImages.hasAttachableImage(on: .general)
  }

  override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
    if item.action == #selector(paste(_:)), canPasteImage { return true }
    return super.validateUserInterfaceItem(item)
  }

  override func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
    if menuItem.action == #selector(paste(_:)), canPasteImage { return true }
    return super.validateMenuItem(menuItem)
  }

  private func draggedImages(_ info: NSDraggingInfo) -> [String]? {
    let files = ComposerImages.fileURLs(on: info.draggingPasteboard)
    guard !files.isEmpty else { return nil }
    return files.map(\.path).filter(ComposerImages.isImagePath)
  }

  override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
    guard let images = draggedImages(sender) else { return super.draggingEntered(sender) }
    return images.isEmpty || !isEditable ? [] : .copy
  }

  override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
    guard let images = draggedImages(sender) else { return super.draggingUpdated(sender) }
    return images.isEmpty || !isEditable ? [] : .copy
  }

  override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
    guard let images = draggedImages(sender) else { return super.prepareForDragOperation(sender) }
    return !images.isEmpty && isEditable
  }

  override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
    guard let images = draggedImages(sender) else { return super.performDragOperation(sender) }
    guard !images.isEmpty, isEditable else { return false }
    onAttach?(ComposerImages.materialize(paths: images))
    return true
  }

  override func concludeDragOperation(_ sender: NSDraggingInfo?) {
    if let sender, draggedImages(sender) != nil { return }
    super.concludeDragOperation(sender)
  }
}

/// 多行输入框（原生 NSTextView）：回车发送、Shift+回车换行；输入法组字期间回车交给输入法、不发送。
struct ComposerTextView: NSViewRepresentable {
  @Binding var text: String
  @Binding var height: CGFloat
  var isEnabled: Bool
  var onSubmit: () -> Void
  var onAttach: ([String]) -> Void = { _ in }
  var onEscape: () -> Bool = { false }

  static let font = NSFont.systemFont(ofSize: 13)
  static let maxLines: CGFloat = 6
  static let inset = NSSize(width: 0, height: 3)
  static var lineHeight: CGFloat { ceil(NSLayoutManager().defaultLineHeight(for: font)) }
  static let minLines: CGFloat = 1
  static var minHeight: CGFloat { lineHeight * minLines + inset.height * 2 }

  func makeCoordinator() -> Coordinator { Coordinator(self) }

  func makeNSView(context: Context) -> NSScrollView {
    let scroll = NSScrollView()
    scroll.drawsBackground = false
    scroll.borderType = .noBorder
    scroll.hasVerticalScroller = true
    scroll.autohidesScrollers = true
    let tv = ComposerNSTextView(frame: NSRect(origin: .zero, size: scroll.contentSize))
    tv.minSize = NSSize(width: 0, height: 0)
    tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
    tv.isVerticallyResizable = true
    tv.isHorizontallyResizable = false
    tv.autoresizingMask = [.width]
    tv.textContainer?.containerSize = NSSize(width: scroll.contentSize.width, height: CGFloat.greatestFiniteMagnitude)
    tv.textContainer?.widthTracksTextView = true
    tv.registerForDraggedTypes([.fileURL])
    tv.onAttach = { paths in context.coordinator.parent.onAttach(paths) }
    tv.onEscape = { context.coordinator.parent.onEscape() }
    scroll.documentView = tv
    tv.delegate = context.coordinator
    tv.isRichText = false
    tv.importsGraphics = false
    tv.allowsUndo = true
    tv.drawsBackground = false
    tv.font = Self.font
    tv.textColor = .labelColor
    tv.insertionPointColor = .labelColor
    tv.textContainerInset = Self.inset
    tv.textContainer?.lineFragmentPadding = 0
    tv.isAutomaticQuoteSubstitutionEnabled = false
    tv.isAutomaticDashSubstitutionEnabled = false
    tv.isAutomaticTextReplacementEnabled = false
    tv.isAutomaticSpellingCorrectionEnabled = false
    tv.string = text
    return scroll
  }

  func updateNSView(_ scroll: NSScrollView, context: Context) {
    context.coordinator.parent = self
    guard let tv = scroll.documentView as? NSTextView else { return }
    if tv.string != text && !tv.hasMarkedText() {
      tv.string = text
    }
    tv.isEditable = isEnabled
    tv.isSelectable = isEnabled
    tv.textColor = isEnabled ? .labelColor : .secondaryLabelColor
    context.coordinator.recalcHeight(tv)
  }

  final class Coordinator: NSObject, NSTextViewDelegate {
    var parent: ComposerTextView

    init(_ parent: ComposerTextView) { self.parent = parent }

    func textDidChange(_ notification: Notification) {
      guard let tv = notification.object as? NSTextView else { return }
      parent.text = tv.string
      recalcHeight(tv)
    }

    func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
      guard selector == #selector(NSResponder.insertNewline(_:)) else { return false }
      if textView.hasMarkedText() { return false }
      if NSApp.currentEvent?.modifierFlags.contains(.shift) == true {
        textView.insertNewlineIgnoringFieldEditor(nil)
        return true
      }
      parent.onSubmit()
      return true
    }

    func recalcHeight(_ tv: NSTextView) {
      guard let lm = tv.layoutManager, let tc = tv.textContainer else { return }
      lm.ensureLayout(for: tc)
      let used = lm.usedRect(for: tc).height + ComposerTextView.inset.height * 2
      let maxH = ComposerTextView.lineHeight * ComposerTextView.maxLines + ComposerTextView.inset.height * 2
      let h = min(max(ceil(used), ComposerTextView.minHeight), maxH)
      if abs(h - parent.height) > 0.5 {
        DispatchQueue.main.async { [parent] in parent.height = h }
      }
    }
  }
}
