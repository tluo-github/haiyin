import AppKit
import HaiyinCore
import Metal
import SceneKit
import SwiftUI
import simd

// MARK: - Blender 检测与打开

/// 本地 Blender 检测与唤起（只读本机应用路径，不联网）
enum BlenderApp {
  private static let bundleID = "org.blenderfoundation.blender"

  static var installedAppURL: URL? {
    if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
      return url
    }
    let candidates = [
      "/Applications/Blender.app",
      Paths.home + "/Applications/Blender.app",
    ]
    for p in candidates where FileManager.default.fileExists(atPath: p) {
      return URL(fileURLWithPath: p)
    }
    return nil
  }

  static var installed: Bool { installedAppURL != nil }

  /// 用 Blender 打开文件；若未安装且 `fallbackReveal` 为 true，则在访达中显示
  static func open(_ path: String, fallbackReveal: Bool = false) {
    let resolved = HistoryPaths.resolve(path)
    if let appURL = installedAppURL {
      let p = Process()
      p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
      p.arguments = ["-a", appURL.path, resolved]
      try? p.run()
    } else if fallbackReveal {
      Terminal.reveal(resolved)
    }
  }
}

// MARK: - 场景灯光、双主题背景与轨道相机

/// 轨道相机参数：支持保存/恢复视角（文件重载时保持不动）与双击复位
struct OrbitCameraState: Equatable {
  var yaw: Float
  var pitch: Float
  var distance: Float
  var target: SIMD3<Float>
  var minDistance: Float
  var maxDistance: Float

  static let defaultYaw: Float = 0.30    // ~17° 偏右 3/4 正面
  static let defaultPitch: Float = 0.12  // ~7° 微俯

  static func initial(boundsMin: SIMD3<Float>, boundsMax: SIMD3<Float>) -> OrbitCameraState {
    let center = (boundsMin + boundsMax) * 0.5
    let extents = simd_max(boundsMax - boundsMin, .zero)
    let radius = max(simd_length(extents) * 0.5, 0.05)
    let fovRad: Float = 32.0 * .pi / 180.0
    let fitDist = (radius / sinf(fovRad * 0.5)) * 1.16
    let dist = max(fitDist, radius * 2.15)
    return OrbitCameraState(
      yaw: defaultYaw,
      pitch: defaultPitch,
      distance: dist,
      target: center,
      minDistance: max(radius * 0.35, 0.05),
      maxDistance: max(radius * 24.0, 20.0)
    )
  }

  func apply(to cameraNode: SCNNode) {
    let cp = cosf(pitch)
    let sp = sinf(pitch)
    let sy = sinf(yaw)
    let cy = cosf(yaw)
    let offset = SIMD3<Float>(distance * cp * sy, distance * sp, distance * cp * cy)
    let pos = target + offset
    cameraNode.simdPosition = pos
    cameraNode.simdLook(at: target, up: SIMD3<Float>(0, 1, 0), localFront: SIMD3<Float>(0, 0, -1))
    if let cam = cameraNode.camera {
      cam.fieldOfView = 32
      cam.zNear = Double(max(distance * 0.004, 0.001))
      cam.zFar = Double(max(distance * 25.0, 100.0))
    }
  }
}

enum GLBSceneStage {
  /// 按当前明暗主题给出与 DS.* 协调的画布背景色（浅色/暗夜均保留柔和对比，轮廓清晰）
  static func backgroundColor(isDark: Bool) -> NSColor {
    if isDark {
      return NSColor(srgbRed: 26 / 255, green: 27 / 255, blue: 31 / 255, alpha: 1)
    } else {
      return NSColor(srgbRed: 244 / 255, green: 245 / 255, blue: 248 / 255, alpha: 1)
    }
  }

  /// 柔和棚拍布光：正前主光 + 左侧补光 + 背上轮廓光 + 底部柔反射 + 环境光，避免背面发黑
  static func makeScene(modelRoot: SCNNode, isDark: Bool) -> (scene: SCNScene, cameraNode: SCNNode) {
    let scene = SCNScene()
    scene.background.contents = backgroundColor(isDark: isDark)
    scene.rootNode.addChildNode(modelRoot)

    func addLight(
      type: SCNLight.LightType,
      intensity: CGFloat,
      color: NSColor,
      euler: SCNVector3 = SCNVector3Zero
    ) {
      let n = SCNNode()
      let light = SCNLight()
      light.type = type
      light.intensity = intensity
      light.color = color
      n.light = light
      n.eulerAngles = euler
      scene.rootNode.addChildNode(n)
    }

    // 柔和环境底光，确保阴影面不死黑
    addLight(
      type: .ambient,
      intensity: isDark ? 520 : 580,
      color: NSColor(srgbRed: 0.97, green: 0.98, blue: 1.0, alpha: 1)
    )
    // 主光：前右上柔暖光
    addLight(
      type: .directional,
      intensity: 740,
      color: NSColor(srgbRed: 1.0, green: 0.99, blue: 0.96, alpha: 1),
      euler: SCNVector3(-0.55, 0.48, 0)
    )
    // 正面补光：前左微冷光，平衡明暗交界
    addLight(
      type: .directional,
      intensity: 390,
      color: NSColor(srgbRed: 0.94, green: 0.97, blue: 1.0, alpha: 1),
      euler: SCNVector3(-0.18, -0.82, 0)
    )
    // 背部柔光 + 轮廓光：直接照亮背面，解决背面偏黑问题
    addLight(
      type: .directional,
      intensity: 560,
      color: NSColor(srgbRed: 0.96, green: 0.97, blue: 1.0, alpha: 1),
      euler: SCNVector3(-0.42, .pi + 0.32, 0)
    )
    // 底部轻反射光：托起下巴与底面细节
    addLight(
      type: .directional,
      intensity: 190,
      color: NSColor(srgbRed: 0.98, green: 0.98, blue: 0.99, alpha: 1),
      euler: SCNVector3(1.15, 0, 0)
    )

    let camNode = SCNNode()
    camNode.name = "HaiyinGLBCamera"
    let cam = SCNCamera()
    cam.fieldOfView = 32
    cam.wantsHDR = false
    camNode.camera = cam
    scene.rootNode.addChildNode(camNode)

    return (scene, camNode)
  }
}

// MARK: - 缩略图离屏渲染与内存缓存（同时最多 1 张，>200MB 跳过）

struct GLBFileSignature: Equatable, Hashable, Sendable {
  let path: String
  let mtimeMs: Int64
  let fileSize: Int64

  static func read(path: String) -> GLBFileSignature? {
    let resolved = HistoryPaths.resolve(path)
    guard let attrs = try? FileManager.default.attributesOfItem(atPath: resolved),
          let size = (attrs[.size] as? NSNumber)?.int64Value else {
      return nil
    }
    let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
    return GLBFileSignature(path: resolved, mtimeMs: Int64((mtime * 1000).rounded()), fileSize: size)
  }
}

enum GLBThumbnailResult: Sendable {
  case image(NSImage)
  case tooLarge(Int64)
  case failed
}

enum GLBThumbnailRenderer {
  /// 超过 200MB 不自动渲染缩略图，点开右侧预览再加载
  static let maxAutoThumbnailBytes: Int64 = 200 * 1024 * 1024

  nonisolated(unsafe) private static let cache: NSCache<NSString, NSImage> = {
    let c = NSCache<NSString, NSImage>()
    c.countLimit = 80
    return c
  }()

  /// 专用串行队列：保证后台解析与 Metal 离屏渲染同时最多 1 张，不卡滚动
  private static let renderQueue = DispatchQueue(label: "haiyin.glb.thumbnail.serial", qos: .utility)

  private static func cacheKey(sig: GLBFileSignature, isDark: Bool) -> String {
    "\(sig.path)|\(sig.mtimeMs)|\(sig.fileSize)|\(isDark ? "dark" : "light")"
  }

  static func cachedImage(for sig: GLBFileSignature, isDark: Bool) -> NSImage? {
    cache.object(forKey: cacheKey(sig: sig, isDark: isDark) as NSString)
  }

  /// 异步生成缩略图（后台串行执行，不阻塞主线程）
  static func render(sig: GLBFileSignature, isDark: Bool, pixelSize: CGSize = CGSize(width: 224, height: 192)) async -> GLBThumbnailResult {
    if sig.fileSize > maxAutoThumbnailBytes {
      return .tooLarge(sig.fileSize)
    }
    let keyStr = cacheKey(sig: sig, isDark: isDark)
    if let hit = cache.object(forKey: keyStr as NSString) {
      return .image(hit)
    }

    return await withCheckedContinuation { continuation in
      renderQueue.async {
        let nsKey = keyStr as NSString
        if let hit = cache.object(forKey: nsKey) {
          continuation.resume(returning: .image(hit))
          return
        }
        autoreleasepool {
          guard let doc = try? GLBModelLoader.load(path: sig.path) else {
            continuation.resume(returning: .failed)
            return
          }
          let (scene, camNode) = GLBSceneStage.makeScene(modelRoot: doc.rootNode, isDark: isDark)
          let orbit = OrbitCameraState.initial(boundsMin: doc.defaultBoundsMin, boundsMax: doc.defaultBoundsMax)
          orbit.apply(to: camNode)

          let device = MTLCreateSystemDefaultDevice()
          let renderer = SCNRenderer(device: device, options: nil)
          renderer.scene = scene
          renderer.pointOfView = camNode
          let img = renderer.snapshot(atTime: 0, with: pixelSize, antialiasingMode: .multisampling4X)
          // 立刻断开引用释放 Metal 资源
          renderer.scene = nil
          renderer.pointOfView = nil

          cache.setObject(img, forKey: nsKey)
          continuation.resume(returning: .image(img))
        }
      }
    }
  }
}

// MARK: - 消息内 .glb 缩略图与 .blend 文件卡片

/// 消息气泡底部的 GLB 3D 缩略图：与现有图片缩略图同高、同圆角，角上标 GLB
struct GLBThumbView: View {
  var path: String
  var height: CGFloat = 96
  var onTap: (() -> Void)? = nil

  @Environment(\.colorScheme) private var scheme
  @State private var image: NSImage?
  @State private var tooLargeBytes: Int64?
  @State private var failed = false
  @State private var hover = false

  private var width: CGFloat { round(height * 1.18) }
  private var isDark: Bool { scheme == .dark }
  private var filename: String { URL(fileURLWithPath: path).lastPathComponent }

  var body: some View {
    Button {
      if let onTap { onTap() } else { BlenderApp.open(path, fallbackReveal: true) }
    } label: {
      ZStack {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .fill(DS.subtleFill)

        if let image {
          Image(nsImage: image)
            .resizable()
            .scaledToFill()
            .frame(width: width, height: height)
        } else if let bytes = tooLargeBytes {
          VStack(spacing: 4) {
            Image(systemName: "cube.transparent")
              .font(.system(size: 20, weight: .medium))
              .foregroundStyle(.secondary)
            Text(GLBStats.formatFileSize(bytes))
              .font(.system(size: 10, weight: .medium).monospacedDigit())
              .foregroundStyle(.secondary)
            Text("点击加载")
              .font(.system(size: 9.5))
              .foregroundStyle(.tertiary)
          }
          .padding(6)
        } else if failed {
          VStack(spacing: 4) {
            Image(systemName: "cube.transparent")
              .font(.system(size: 20, weight: .medium))
              .foregroundStyle(.secondary)
            Text(filename)
              .font(.system(size: 9.5, weight: .medium))
              .foregroundStyle(.secondary)
              .lineLimit(1)
              .truncationMode(.middle)
          }
          .padding(6)
        } else {
          ProgressView().controlSize(.small)
        }

        // 右下角 GLB 角标
        VStack {
          Spacer()
          HStack {
            Spacer()
            Text("GLB")
              .font(.system(size: 9, weight: .bold, design: .monospaced))
              .foregroundStyle(isDark ? Color.white.opacity(0.92) : Color.black.opacity(0.78))
              .padding(.horizontal, 5)
              .padding(.vertical, 1.5)
              .background(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                  .fill(isDark ? Color.black.opacity(0.58) : Color.white.opacity(0.84))
              )
              .overlay(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                  .strokeBorder(DS.border, lineWidth: 0.5)
              )
              .padding(5)
          }
        }
      }
      .frame(width: width, height: height)
      .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
      .overlay(
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .strokeBorder(hover ? DS.borderStrong : DS.border, lineWidth: 1)
      )
    }
    .buttonStyle(.plain)
    .onHover { on in
      hover = on
      if on { NSCursor.pointingHand.push() } else { NSCursor.pop() }
    }
    .help("点击在右侧预览 3D 模型：" + Paths.pretty(path))
    .task(id: "\(path)|\(isDark)") {
      await loadAndWatch()
    }
  }

  private func loadAndWatch() async {
    var lastSig: GLBFileSignature?
    var retryPending = false

    func attemptLoad(_ sig: GLBFileSignature) async {
      if let cached = GLBThumbnailRenderer.cachedImage(for: sig, isDark: isDark) {
        image = cached
        tooLargeBytes = nil
        failed = false
        retryPending = false
        return
      }
      let result = await GLBThumbnailRenderer.render(sig: sig, isDark: isDark)
      guard !Task.isCancelled else { return }
      switch result {
      case .image(let img):
        image = img
        tooLargeBytes = nil
        failed = false
        retryPending = false
      case .tooLarge(let bytes):
        tooLargeBytes = bytes
        failed = false
        retryPending = false
      case .failed:
        // 若已有旧图（文件写到一半时），保留旧图稍后重试；无旧图才显示占位
        if image == nil {
          failed = true
        }
        retryPending = true
      }
    }

    if let sig = GLBFileSignature.read(path: path) {
      lastSig = sig
      await attemptLoad(sig)
    } else {
      failed = true
    }

    // 轻检文件变化以自动刷新缩略图（仅在视图展示期间，间隔 2 秒）
    while !Task.isCancelled {
      let intervalMs = retryPending ? 700 : 2000
      try? await Task.sleep(for: .milliseconds(intervalMs))
      guard !Task.isCancelled else { break }
      guard let sig = GLBFileSignature.read(path: path) else { continue }
      if sig != lastSig || retryPending {
        lastSig = sig
        await attemptLoad(sig)
      }
    }
  }
}

/// 消息中提取出来的 .blend 文件卡片（样式同 DocChip）：点击用 Blender 打开，没装就在访达中显示
struct BlendChip: View {
  var path: String
  @State private var hover = false

  private var helpText: String {
    let prefix = BlenderApp.installed ? "点击用 Blender 打开：" : "点击在访达中显示："
    return prefix + Paths.pretty(path)
  }

  var body: some View {
    Button {
      BlenderApp.open(path, fallbackReveal: true)
    } label: {
      HStack(spacing: 5) {
        Image(systemName: "cube")
          .font(.system(size: 11, weight: .medium))
          .foregroundStyle(Color.accentColor)
        Text(URL(fileURLWithPath: path).lastPathComponent)
          .font(.system(size: 11.5, weight: .medium))
          .foregroundStyle(.primary)
          .lineLimit(1)
        Image(systemName: "arrow.up.forward.square")
          .font(.system(size: 10))
          .foregroundStyle(.tertiary)
      }
      .padding(.horizontal, 9)
      .padding(.vertical, 5)
      .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(hover ? DS.selectedFill : DS.subtleFill))
      .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(hover ? DS.borderStrong : DS.border, lineWidth: 0.75))
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { on in
      hover = on
      if on { NSCursor.pointingHand.push() } else { NSCursor.pop() }
    }
    .help(helpText)
  }
}

// MARK: - 右侧 3D 交互预览视图（SceneKit，按需渲染，静止零消耗）

struct ModelPreviewView: View {
  var path: String

  @Environment(\.colorScheme) private var scheme
  @State private var document: GLBDocument?
  @State private var loadError: Error?
  @State private var isLoading = true
  @State private var visiblePartIDs: Set<String> = []
  @State private var orbitState: OrbitCameraState?
  @State private var defaultOrbitState: OrbitCameraState?
  @State private var sceneVersion: Int = 0
  @State private var visibilityVersion: Int = 0

  private var isDark: Bool { scheme == .dark }

  private var activeStats: GLBStats? {
    document?.stats(visiblePartIDs: visiblePartIDs)
  }

  var body: some View {
    VStack(spacing: 0) {
      ZStack {
        if let document, let orbitState, let defaultOrbitState {
          GLBSceneCanvas(
            document: document,
            isDark: isDark,
            sceneVersion: sceneVersion,
            visibilityVersion: visibilityVersion,
            defaultOrbit: defaultOrbitState,
            orbit: Binding(
              get: { self.orbitState ?? orbitState },
              set: { self.orbitState = $0 }
            )
          )
        } else if isLoading {
          VStack(spacing: 10) {
            ProgressView()
            Text("正在加载 3D 模型…")
              .font(.caption)
              .foregroundStyle(.secondary)
          }
          .frame(maxWidth: .infinity, maxHeight: .infinity)
          .background(Color(nsColor: GLBSceneStage.backgroundColor(isDark: isDark)))
        } else if let loadError {
          errorStateView(loadError)
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)

      // 部件开关栏（列出带网格的顶层部件）
      if let document, !document.parts.isEmpty {
        Rectangle().fill(DS.divider).frame(height: 1)
        partsBar(document.parts)
      }

      // 底部统计信息栏：面数、尺寸（米）、文件大小
      if let stats = activeStats {
        Rectangle().fill(DS.divider).frame(height: 1)
        footerBar(stats)
      }
    }
    .task(id: path) {
      await loadAndWatchFile()
    }
    .onDisappear {
      // 关掉预览时立即释放场景与节点内存
      document = nil
    }
  }

  @ViewBuilder
  private func partsBar(_ parts: [GLBPart]) -> some View {
    ScrollView(.horizontal, showsIndicators: false) {
      HStack(spacing: 6) {
        Text("部件")
          .font(.system(size: 10.5, weight: .medium))
          .foregroundStyle(.tertiary)
        ForEach(parts) { part in
          let on = visiblePartIDs.contains(part.id)
          Button {
            togglePart(part.id)
          } label: {
            HStack(spacing: 4) {
              Image(systemName: on ? "eye.fill" : "eye.slash")
                .font(.system(size: 9.5))
                .foregroundStyle(on ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.tertiary))
              Text(part.name)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(on ? .primary : .secondary)
                .lineLimit(1)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(
              RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(on ? DS.selectedFill : DS.subtleFill)
            )
            .overlay(
              RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(on ? DS.borderStrong : DS.border, lineWidth: 0.75)
            )
            .opacity(on ? 1 : 0.72)
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .help(on ? "点击隐藏「\(part.name)」" : "点击显示「\(part.name)」")
        }
      }
      .padding(.horizontal, 12)
      .padding(.vertical, 7)
    }
    .background(DS.readingPane)
  }

  @ViewBuilder
  private func footerBar(_ stats: GLBStats) -> some View {
    HStack(spacing: 10) {
      Text(GLBStats.formatTriangles(stats.visibleTriangleCount))
      Text("·").foregroundStyle(.quaternary)
      Text(GLBStats.formatSize(stats.sizeMeters))
      Text("·").foregroundStyle(.quaternary)
      Text(GLBStats.formatFileSize(stats.fileSizeBytes))
      Spacer(minLength: 8)
      Text("拖动旋转 · 缩放 · 双击复位")
        .foregroundStyle(.tertiary)
    }
    .font(.system(size: 10.5).monospacedDigit())
    .foregroundStyle(.secondary)
    .lineLimit(1)
    .padding(.horizontal, 12)
    .padding(.vertical, 6)
    .background(DS.readingPane)
  }

  @ViewBuilder
  private func errorStateView(_ error: Error) -> some View {
    VStack(spacing: 12) {
      Image(systemName: "cube.transparent")
        .font(.system(size: 30, weight: .light))
        .foregroundStyle(.secondary)

      Text(error.localizedDescription)
        .font(.system(size: 13, weight: .medium))
        .foregroundStyle(.primary)
        .multilineTextAlignment(.center)
        .frame(maxWidth: 320)

      HStack(spacing: 10) {
        if BlenderApp.installed {
          Button {
            BlenderApp.open(path)
          } label: {
            Label("用 Blender 打开", systemImage: "arrow.up.forward.square")
          }
          .buttonStyle(.borderedProminent)
          .controlSize(.small)
        }
        Button {
          Terminal.reveal(HistoryPaths.resolve(path))
        } label: {
          Label("在访达中显示", systemImage: "folder")
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
      }
    }
    .padding(24)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(Color(nsColor: GLBSceneStage.backgroundColor(isDark: isDark)))
  }

  private func togglePart(_ partID: String) {
    if visiblePartIDs.contains(partID) {
      visiblePartIDs.remove(partID)
    } else {
      visiblePartIDs.insert(partID)
    }
    document?.applyVisibility(visiblePartIDs)
    visibilityVersion &+= 1
  }

  private func loadAndWatchFile() async {
    let resolved = HistoryPaths.resolve(path)
    document = nil
    loadError = nil
    isLoading = true
    visiblePartIDs = []
    orbitState = nil
    defaultOrbitState = nil

    var lastSig = GLBFileSignature.read(path: resolved)
    var retryPending = false

    func performLoad(isReload: Bool) async {
      let result: Result<GLBDocument, Error> = await Task.detached(priority: .userInitiated) {
        do {
          return .success(try GLBModelLoader.load(path: resolved))
        } catch {
          return .failure(error)
        }
      }.value
      guard !Task.isCancelled else { return }

      switch result {
      case .success(let newDoc):
        let nextDefault = OrbitCameraState.initial(
          boundsMin: newDoc.defaultBoundsMin,
          boundsMax: newDoc.defaultBoundsMax
        )
        defaultOrbitState = nextDefault

        if isReload, let prevDoc = document {
          // 文件变了重新加载：保持现有视角不变，按部件名尽量保留用户的部件开关
          var prevVisibilityByName: [String: Bool] = [:]
          for p in prevDoc.parts {
            prevVisibilityByName[p.name] = visiblePartIDs.contains(p.id)
          }
          var nextVisible = Set<String>()
          for p in newDoc.parts {
            if let kept = prevVisibilityByName[p.name] {
              if kept { nextVisible.insert(p.id) }
            } else if p.defaultVisible {
              nextVisible.insert(p.id)
            }
          }
          visiblePartIDs = nextVisible
          newDoc.applyVisibility(nextVisible)
          if orbitState == nil {
            orbitState = nextDefault
          }
        } else {
          let initialVisible = Set(newDoc.parts.filter(\.defaultVisible).map(\.id))
          visiblePartIDs = initialVisible
          newDoc.applyVisibility(initialVisible)
          orbitState = nextDefault
        }

        document = newDoc
        loadError = nil
        isLoading = false
        retryPending = false
        sceneVersion &+= 1

      case .failure(let err):
        // 写到一半解析失败时保留上一次画面，稍后重试
        if document != nil {
          retryPending = true
        } else {
          loadError = err
          isLoading = false
          // 若不是明确不支持的扩展，稍后也允许自动重试（比如刚打开时文件还没写完）
          if case GLBLoadError.unsupportedExtension = err {
            retryPending = false
          } else {
            retryPending = true
          }
        }
      }
    }

    await performLoad(isReload: false)

    // 轻检文件变动并自动刷新，静止时仅做 stat 几乎零 CPU
    while !Task.isCancelled {
      let waitMs = retryPending ? 600 : 1200
      try? await Task.sleep(for: .milliseconds(waitMs))
      guard !Task.isCancelled else { break }
      let curSig = GLBFileSignature.read(path: resolved)
      if curSig != lastSig || retryPending {
        lastSig = curSig
        if curSig != nil {
          await performLoad(isReload: document != nil)
        }
      }
    }
  }
}

// MARK: - 按需渲染的交互式 SCNView 包装

private struct GLBSceneCanvas: NSViewRepresentable {
  var document: GLBDocument
  var isDark: Bool
  var sceneVersion: Int
  var visibilityVersion: Int
  var defaultOrbit: OrbitCameraState
  @Binding var orbit: OrbitCameraState

  func makeCoordinator() -> Coordinator {
    Coordinator(parent: self)
  }

  func makeNSView(context: Context) -> GLBInteractiveSCNView {
    let view = GLBInteractiveSCNView(frame: .zero, options: nil)
    view.rendersContinuously = false
    view.isPlaying = false
    view.allowsCameraControl = false
    view.antialiasingMode = .multisampling4X
    view.autoenablesDefaultLighting = false
    view.backgroundColor = GLBSceneStage.backgroundColor(isDark: isDark)
    view.onOrbitChange = { [weak coordinator = context.coordinator] next in
      coordinator?.handleUserOrbit(next)
    }
    view.onResetOrbit = { [weak coordinator = context.coordinator] in
      coordinator?.handleResetOrbit()
    }
    context.coordinator.installScene(into: view, document: document, isDark: isDark, orbit: orbit)
    return view
  }

  func updateNSView(_ view: GLBInteractiveSCNView, context: Context) {
    let c = context.coordinator
    c.parent = self
    view.orbitState = orbit
    view.defaultOrbitState = defaultOrbit

    if c.installedSceneVersion != sceneVersion {
      c.installScene(into: view, document: document, isDark: isDark, orbit: orbit)
    } else {
      if c.installedIsDark != isDark {
        c.installedIsDark = isDark
        let bg = GLBSceneStage.backgroundColor(isDark: isDark)
        view.backgroundColor = bg
        view.scene?.background.contents = bg
        view.needsDisplay = true
      }
      if c.installedVisibilityVersion != visibilityVersion {
        c.installedVisibilityVersion = visibilityVersion
        view.needsDisplay = true
      }
      if let cam = c.cameraNode {
        orbit.apply(to: cam)
      }
    }
  }

  static func dismantleNSView(_ view: GLBInteractiveSCNView, coordinator: Coordinator) {
    view.onOrbitChange = nil
    view.onResetOrbit = nil
    view.pointOfView = nil
    view.scene = nil
    coordinator.cameraNode = nil
  }

  final class Coordinator {
    var parent: GLBSceneCanvas
    var installedSceneVersion: Int = -1
    var installedVisibilityVersion: Int = -1
    var installedIsDark: Bool = false
    weak var cameraNode: SCNNode?
    weak var scnView: GLBInteractiveSCNView?

    init(parent: GLBSceneCanvas) {
      self.parent = parent
    }

    func installScene(into view: GLBInteractiveSCNView, document: GLBDocument, isDark: Bool, orbit: OrbitCameraState) {
      let (scene, camNode) = GLBSceneStage.makeScene(modelRoot: document.rootNode, isDark: isDark)
      orbit.apply(to: camNode)
      view.backgroundColor = GLBSceneStage.backgroundColor(isDark: isDark)
      view.scene = scene
      view.pointOfView = camNode
      view.orbitState = orbit
      view.defaultOrbitState = parent.defaultOrbit
      view.cameraNode = camNode
      view.needsDisplay = true

      self.scnView = view
      self.cameraNode = camNode
      self.installedSceneVersion = parent.sceneVersion
      self.installedVisibilityVersion = parent.visibilityVersion
      self.installedIsDark = isDark
    }

    func handleUserOrbit(_ next: OrbitCameraState) {
      parent.orbit = next
    }

    func handleResetOrbit() {
      let reset = parent.defaultOrbit
      parent.orbit = reset
      if let view = scnView, let cam = cameraNode {
        view.orbitState = reset
        reset.apply(to: cam)
        view.needsDisplay = true
      }
    }
  }
}

/// 轻量自管轨道交互 SCNView：只在收到拖动/滚轮/捏合/双击时更新相机并重绘，静止时零帧渲染、零 CPU
private final class GLBInteractiveSCNView: SCNView {
  var orbitState: OrbitCameraState = OrbitCameraState.initial(boundsMin: .zero, boundsMax: SIMD3<Float>(1, 1, 1))
  var defaultOrbitState: OrbitCameraState = OrbitCameraState.initial(boundsMin: .zero, boundsMax: SIMD3<Float>(1, 1, 1))
  weak var cameraNode: SCNNode?
  var onOrbitChange: ((OrbitCameraState) -> Void)?
  var onResetOrbit: (() -> Void)?

  private var lastDragPoint: NSPoint?

  override func mouseDown(with event: NSEvent) {
    if event.clickCount == 2 {
      onResetOrbit?()
      lastDragPoint = nil
      return
    }
    lastDragPoint = convert(event.locationInWindow, from: nil)
  }

  override func mouseDragged(with event: NSEvent) {
    let pt = convert(event.locationInWindow, from: nil)
    guard let prev = lastDragPoint else {
      lastDragPoint = pt
      return
    }
    lastDragPoint = pt

    let dx = Float(pt.x - prev.x)
    let dy = Float(pt.y - prev.y)
    let sensitivity: Float = 0.0085
    let maxPitch: Float = 1.48 // ~85°，防止万向节翻转

    orbitState.yaw -= dx * sensitivity
    orbitState.pitch = max(-maxPitch, min(maxPitch, orbitState.pitch - dy * sensitivity))
    applyAndRedraw()
  }

  override func mouseUp(with event: NSEvent) {
    lastDragPoint = nil
  }

  override func scrollWheel(with event: NSEvent) {
    let delta = Float(event.scrollingDeltaY)
    guard delta != 0 else { return }
    let factor: Float = event.hasPreciseScrollingDeltas ? 0.0045 : 0.05
    let scale = expf(-delta * factor)
    orbitState.distance = max(orbitState.minDistance, min(orbitState.maxDistance, orbitState.distance * scale))
    applyAndRedraw()
  }

  override func magnify(with event: NSEvent) {
    let m = Float(event.magnification)
    guard m != 0 else { return }
    let scale = expf(-m)
    orbitState.distance = max(orbitState.minDistance, min(orbitState.maxDistance, orbitState.distance * scale))
    applyAndRedraw()
  }

  private func applyAndRedraw() {
    if let cam = cameraNode {
      orbitState.apply(to: cam)
    }
    needsDisplay = true
    onOrbitChange?(orbitState)
  }
}
