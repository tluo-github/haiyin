import AppKit
import HaiyinCore
import SwiftUI

/// 图片缩放状态，供外部工具栏按钮（缩小 / 适应 / 放大）与 ZoomableImageView 双向同步。
struct ImageZoom: Equatable {
  /// 手动指定的缩放倍率；nil 表示「适应窗口」。
  var manual: CGFloat?
  /// 当前视口下的适应窗口倍率，由 ZoomableImageView 根据图片与视口尺寸自动回写。
  var fitScale: CGFloat = 1

  var fitToView: Bool { manual == nil }
  var zoom: CGFloat { manual ?? fitScale }
  var minZoom: CGFloat { min(0.5, fitScale / 2) }
  var maxZoom: CGFloat { max(3, fitScale * 2) }
  var canZoomOut: Bool { zoom > minZoom + 0.0001 }
  var canZoomIn: Bool { zoom < maxZoom - 0.0001 }

  mutating func set(_ requested: CGFloat?) {
    manual = requested.map { min(maxZoom, max(minZoom, $0)) }
  }

  mutating func zoomIn(step: CGFloat = 0.25) {
    set(zoom + step)
  }

  mutating func zoomOut(step: CGFloat = 0.25) {
    set(zoom - step)
  }

  mutating func toggleFit() {
    set(fitToView ? 1 : nil)
  }

  mutating func reset() {
    manual = nil
  }
}

/// 打开通用大图查看器的请求模型，供各宿主视图 `.sheet(item:)` 绑定使用。
struct ImageViewerRequest: Identifiable, Equatable {
  let id = UUID()
  let paths: [String]
  let index: Int
  var initialZoom: CGFloat? = nil

  /// 在已有图片组中定位点击的图片，方便 ← / → 切换同组所有图片；找不到则单图打开。
  static func open(_ path: String, in allImages: [String], initialZoom: CGFloat? = nil) -> ImageViewerRequest {
    if let idx = allImages.firstIndex(of: path) {
      return ImageViewerRequest(paths: allImages, index: idx, initialZoom: initialZoom)
    }
    let resolved = HistoryPaths.resolve(path)
    if let idx = allImages.firstIndex(where: { HistoryPaths.resolve($0) == resolved }) {
      return ImageViewerRequest(paths: allImages, index: idx, initialZoom: initialZoom)
    }
    return ImageViewerRequest(paths: [path], index: 0, initialZoom: initialZoom)
  }
}

/// 通用高清图片查看组件：默认适应窗口，支持双指捏合缩放、双击切换适应/100%、触控板两指平移。
struct ZoomableImageView: View {
  let image: NSImage
  private let externalZoom: Binding<ImageZoom>?

  @State private var internalZoom = ImageZoom()
  @State private var viewport: CGSize = .zero
  @State private var position = ScrollPosition(point: .zero)
  @State private var scrollOffset: CGPoint = .zero
  @State private var pinchStart: (scale: CGFloat, offset: CGPoint)?
  @State private var suppressExternalScroll = false
  @State private var lastInternalManual: CGFloat?

  init(image: NSImage, zoom: Binding<ImageZoom>? = nil) {
    self.image = image
    self.externalZoom = zoom
  }

  private var manualZoom: CGFloat? {
    externalZoom?.wrappedValue.manual ?? internalZoom.manual
  }

  private var fitScale: CGFloat {
    let size = image.size
    guard size.width > 0, size.height > 0,
          viewport.width > 0, viewport.height > 0 else { return 1 }
    return min(viewport.width / size.width, viewport.height / size.height)
  }

  private var fitToView: Bool { manualZoom == nil }
  private var zoom: CGFloat { manualZoom ?? fitScale }
  private var minZoom: CGFloat { min(0.5, fitScale / 2) }
  private var maxZoom: CGFloat { max(3, fitScale * 2) }

  var body: some View {
    ScrollView([.horizontal, .vertical]) {
      Image(nsImage: image)
        .resizable()
        .frame(width: image.size.width * zoom, height: image.size.height * zoom)
        .frame(minWidth: viewport.width, minHeight: viewport.height)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { setZoom(fitToView ? 1 : nil) }
    }
    .background(DS.canvas)
    .onGeometryChange(for: CGSize.self) { $0.size } action: { newSize in
      viewport = newSize
      syncFitScale()
    }
    .scrollPosition($position)
    .onScrollGeometryChange(for: CGPoint.self) { $0.contentOffset } action: { _, offset in
      scrollOffset = offset
    }
    .simultaneousGesture(MagnifyGesture()
      .onChanged { value in
        if pinchStart == nil { pinchStart = (zoom, scrollOffset) }
        guard let start = pinchStart else { return }
        setZoom(start.scale * value.magnification, anchor: value.startAnchor, from: start)
      }
      .onEnded { _ in pinchStart = nil })
    .onAppear {
      syncFitScale()
    }
    .onChange(of: ObjectIdentifier(image)) {
      pinchStart = nil
      scrollOffset = .zero
      if externalZoom == nil {
        internalZoom.manual = nil
      }
      syncFitScale()
      position.scrollTo(x: 0, y: 0)
    }
    .onChange(of: manualZoom) { oldValue, newValue in
      if suppressExternalScroll && newValue == lastInternalManual {
        suppressExternalScroll = false
        return
      }
      suppressExternalScroll = false
      scrollForScaleChange(from: oldValue ?? fitScale, offset: scrollOffset,
                           to: newValue ?? fitScale, anchor: .center)
    }
  }

  private func setManualZoom(_ value: CGFloat?) {
    if let externalZoom {
      externalZoom.wrappedValue.manual = value
    } else {
      internalZoom.manual = value
    }
  }

  private func syncFitScale() {
    let nextFit = fitScale
    if let externalZoom {
      if abs(externalZoom.wrappedValue.fitScale - nextFit) > 0.0001 {
        externalZoom.wrappedValue.fitScale = nextFit
      }
    } else if abs(internalZoom.fitScale - nextFit) > 0.0001 {
      internalZoom.fitScale = nextFit
    }
  }

  /// 捏合时尽量固定指下的图像位置，点按钮或双击时以窗口中心为准。图比窗口小时扣掉居中留白。
  private func setZoom(_ requested: CGFloat?, anchor: UnitPoint = .center,
                       from start: (scale: CGFloat, offset: CGPoint)? = nil) {
    let (scale, offset) = start ?? (zoom, scrollOffset)
    let next = requested.map { min(maxZoom, max(minZoom, $0)) }
    let targetScale = next ?? fitScale
    if manualZoom != next {
      suppressExternalScroll = true
      lastInternalManual = next
      setManualZoom(next)
    }
    scrollForScaleChange(from: scale, offset: offset, to: targetScale, anchor: anchor)
  }

  private func scrollForScaleChange(from scale: CGFloat, offset: CGPoint,
                                    to targetScale: CGFloat, anchor: UnitPoint) {
    let size = image.size
    guard scale > 0, size.width > 0, size.height > 0 else { return }
    func origin(_ length: CGFloat, _ visible: CGFloat, _ scroll: CGFloat, _ fraction: CGFloat) -> CGFloat {
      let point = visible * fraction
      let margin = max(0, visible - length * scale) / 2
      let proposed = (scroll + point - margin) / scale * targetScale - point
      return max(0, min(length * targetScale - visible, proposed))
    }
    position.scrollTo(x: origin(size.width, viewport.width, offset.x, anchor.x),
                      y: origin(size.height, viewport.height, offset.y, anchor.y))
  }
}

/// 通用大图查看器弹窗：默认占主窗口 90%，支持双指缩放、双击切换适应/100%、平移、← → 多图切换。
struct ImageViewerSheet: View {
  let paths: [String]
  let index: Int
  var externalZoomOverride: CGFloat? = nil
  let onClose: () -> Void

  @AppStorage(Theme.key) private var themeRaw = Theme.light.rawValue
  @State private var currentIndex: Int
  @State private var image: NSImage?
  @State private var loadFailed = false
  @State private var zoom = ImageZoom()
  @State private var sheetSize: CGSize

  init(paths: [String], index: Int, externalZoomOverride: CGFloat? = nil, onClose: @escaping () -> Void) {
    self.paths = paths
    let clamped = paths.isEmpty ? 0 : min(max(0, index), paths.count - 1)
    self.index = clamped
    self.externalZoomOverride = externalZoomOverride
    self.onClose = onClose
    _currentIndex = State(initialValue: clamped)
    _sheetSize = State(initialValue: Self.computeSheetSize())
    if !paths.isEmpty {
      let resolved = HistoryPaths.resolve(paths[clamped])
      let loaded = NSImage(contentsOfFile: resolved)
      _image = State(initialValue: loaded)
      _loadFailed = State(initialValue: loaded == nil)
    }
  }

  private var currentPath: String {
    guard paths.indices.contains(currentIndex) else { return "" }
    return paths[currentIndex]
  }

  private var resolvedPath: String {
    HistoryPaths.resolve(currentPath)
  }

  private var filename: String {
    URL(fileURLWithPath: resolvedPath).lastPathComponent
  }

  private var hasMultiple: Bool { paths.count > 1 }
  private var hasPrev: Bool { currentIndex > 0 }
  private var hasNext: Bool { currentIndex + 1 < paths.count }

  private var titleText: String {
    if hasMultiple {
      return "第 \(currentIndex + 1) / \(paths.count) 张 · \(filename)"
    }
    return filename
  }

  var body: some View {
    VStack(spacing: 0) {
      header
      Rectangle().fill(DS.divider).frame(height: 1)

      ZStack {
        content
        if hasMultiple {
          HStack {
            ViewerArrowButton(symbol: "chevron.left", help: "上一张（←）", disabled: !hasPrev) {
              step(-1)
            }
            .keyboardShortcut(.leftArrow, modifiers: [])

            Spacer()

            ViewerArrowButton(symbol: "chevron.right", help: "下一张（→）", disabled: !hasNext) {
              step(1)
            }
            .keyboardShortcut(.rightArrow, modifiers: [])
          }
          .padding(.horizontal, 16)
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .background(DS.canvas)
    }
    .frame(width: sheetSize.width, height: sheetSize.height)
    .background(DS.canvas)
    .preferredColorScheme((Theme(rawValue: themeRaw) ?? .light).scheme)
    .task(id: currentIndex) {
      await loadCurrentImage()
    }
    .onChange(of: externalZoomOverride, initial: true) { _, target in
      if let target {
        zoom.set(target)
      } else {
        zoom.reset()
      }
    }
  }

  private var header: some View {
    HStack(spacing: 8) {
      Image(systemName: "photo")
        .font(.system(size: 13, weight: .medium))
        .foregroundStyle(Color.accentColor)

      Text(titleText)
        .font(.system(size: 13, weight: .semibold))
        .monospacedDigit()
        .lineLimit(1)
        .truncationMode(.middle)

      Spacer(minLength: 12)

      Text("\(Int(round(zoom.zoom * 100)))%")
        .font(.system(size: 11).monospacedDigit())
        .foregroundStyle(.secondary)
        .padding(.trailing, 4)

      HStack(spacing: 2) {
        HeaderIconButton(symbol: "minus.magnifyingglass", help: "缩小", disabled: !zoom.canZoomOut) {
          zoom.zoomOut()
        }
        HeaderIconButton(
          symbol: zoom.fitToView ? "1.magnifyingglass" : "arrow.up.left.and.arrow.down.right",
          help: zoom.fitToView ? "100% 原图大小" : "适应窗口大小"
        ) {
          zoom.toggleFit()
        }
        HeaderIconButton(symbol: "plus.magnifyingglass", help: "放大", disabled: !zoom.canZoomIn) {
          zoom.zoomIn()
        }
        HeaderIconButton(symbol: "folder", help: "在访达中显示", disabled: resolvedPath.isEmpty) {
          Terminal.reveal(resolvedPath)
        }
      }

      Button("关闭") { onClose() }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .keyboardShortcut(.cancelAction)
        .padding(.leading, 6)
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 9)
    .background(DS.readingPane)
    .zIndex(20)
  }

  @ViewBuilder
  private var content: some View {
    if let img = image {
      ZoomableImageView(image: img, zoom: $zoom)
    } else if loadFailed {
      ContentUnavailableView(
        "配图无法打开",
        systemImage: "photo",
        description: Text(Paths.pretty(resolvedPath))
      )
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .background(DS.canvas)
    } else {
      ProgressView()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(DS.canvas)
    }
  }

  private func step(_ delta: Int) {
    let next = currentIndex + delta
    guard paths.indices.contains(next) else { return }
    zoom.reset()
    currentIndex = next
  }

  private func loadCurrentImage() async {
    let resolved = resolvedPath
    guard !resolved.isEmpty else {
      image = nil
      loadFailed = true
      return
    }
    let loaded = await Task.detached(priority: .userInitiated) {
      NSImage(contentsOfFile: resolved)
    }.value
    guard !Task.isCancelled else { return }
    image = loaded
    loadFailed = (loaded == nil)
    if let target = externalZoomOverride {
      zoom.set(target)
    }
  }

  /// 主窗口尺寸的 90%（拿不到窗口时用屏幕可见区域的 85%），最小 1000×700。
  private static func computeSheetSize() -> CGSize {
    let raw: CGSize
    if let win = NSApp.mainWindow ?? NSApp.windows.first(where: { $0.isVisible && !$0.isSheet && $0.canBecomeMain }) {
      raw = CGSize(width: win.frame.width * 0.9, height: win.frame.height * 0.9)
    } else if let visible = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame.size {
      raw = CGSize(width: visible.width * 0.85, height: visible.height * 0.85)
    } else {
      raw = CGSize(width: 1000, height: 700)
    }
    return CGSize(width: max(1000, round(raw.width)), height: max(700, round(raw.height)))
  }
}

private struct ViewerArrowButton: View {
  let symbol: String
  let help: String
  let disabled: Bool
  let action: () -> Void
  @State private var hover = false

  var body: some View {
    Button(action: action) {
      Image(systemName: symbol)
        .font(.system(size: 16, weight: .semibold))
        .foregroundStyle(disabled ? .tertiary : .primary)
        .frame(width: 38, height: 38)
        .background(
          Circle()
            .fill(DS.elevated.opacity(disabled ? 0.35 : (hover ? 0.94 : 0.76)))
        )
        .overlay(
          Circle()
            .strokeBorder(DS.borderStrong.opacity(disabled ? 0.4 : 0.9), lineWidth: 1)
        )
        .shadow(color: DS.shadow, radius: disabled ? 0 : 8, y: 2)
    }
    .buttonStyle(.plain)
    .disabled(disabled)
    .help(help)
    .onHover { on in
      withAnimation(.easeOut(duration: 0.12)) { hover = on }
    }
  }
}
