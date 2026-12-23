import AppKit
import HaiyinCore
import Metal
import Observation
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

// MARK: - 加载失败重试策略（纯逻辑，可单测）

/// GLB 文件加载失败时的重试判定（缩略图与弹窗预览共用）：
/// - 不支持的压缩扩展（Draco / meshopt / KTX2 等）：同一文件签名下绝不重试；
/// - 其他失败（例如导出写到一半或损坏）：同一文件签名下最多重试 3 次，之后只在签名变化时才再读。
struct GLBLoadRetryPolicy: Equatable, Sendable {
  static let maxRetriesPerSignature = 3

  private(set) var lastSignature: GLBFileSignature?
  private(set) var failureCount: Int = 0
  private(set) var blockedUnsupported: Bool = false
  private(set) var retryPending: Bool = false

  /// 加载成功时清零失败状态并记住当前签名
  mutating func recordSuccess(signature: GLBFileSignature?) {
    lastSignature = signature
    failureCount = 0
    blockedUnsupported = false
    retryPending = false
  }

  /// 记录一次失败，返回在签名不变的情况下是否还应自动重试
  @discardableResult
  mutating func recordFailure(signature: GLBFileSignature?, isUnsupportedExtension: Bool) -> Bool {
    if signature != lastSignature {
      lastSignature = signature
      failureCount = 0
      blockedUnsupported = false
    }
    if isUnsupportedExtension {
      blockedUnsupported = true
      retryPending = false
      return false
    }
    failureCount += 1
    // 第 1 次失败是首次加载，允许第 1/2/3 次自动重试；第 4 次失败（即第 3 次重试也失败）后停止
    let canRetry = failureCount <= Self.maxRetriesPerSignature
    retryPending = canRetry
    return canRetry
  }

  /// 纯函数判定：当前轮询节拍面对 `currentSignature` 时是否应当触发重新读取
  func shouldAttemptLoad(currentSignature: GLBFileSignature?) -> Bool {
    guard let currentSignature else { return false }
    if currentSignature != lastSignature {
      return true
    }
    if blockedUnsupported {
      return false
    }
    return retryPending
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
  case unsupportedExtension(String)
  case failed
}

enum GLBThumbnailRenderer {
  /// 超过 200MB 不自动渲染缩略图，点开弹窗预览再加载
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
          let doc: GLBDocument
          do {
            doc = try GLBModelLoader.load(path: sig.path)
          } catch GLBLoadError.unsupportedExtension(let ext) {
            continuation.resume(returning: .unsupportedExtension(ext))
            return
          } catch {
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
    .help("点击查看 3D 模型：" + Paths.pretty(path))
    .task(id: "\(path)|\(isDark)") {
      await loadAndWatch()
    }
  }

  private func loadAndWatch() async {
    var retryPolicy = GLBLoadRetryPolicy()

    func attemptLoad(_ sig: GLBFileSignature) async {
      if let cached = GLBThumbnailRenderer.cachedImage(for: sig, isDark: isDark) {
        image = cached
        tooLargeBytes = nil
        failed = false
        retryPolicy.recordSuccess(signature: sig)
        return
      }
      let result = await GLBThumbnailRenderer.render(sig: sig, isDark: isDark)
      guard !Task.isCancelled else { return }
      switch result {
      case .image(let img):
        image = img
        tooLargeBytes = nil
        failed = false
        retryPolicy.recordSuccess(signature: sig)
      case .tooLarge(let bytes):
        tooLargeBytes = bytes
        failed = false
        retryPolicy.recordSuccess(signature: sig)
      case .unsupportedExtension:
        // 不支持的压缩扩展（如 Draco）：签名不变绝不重试
        if image == nil {
          failed = true
        }
        retryPolicy.recordFailure(signature: sig, isUnsupportedExtension: true)
      case .failed:
        // 若已有旧图（文件写到一半时），保留旧图；同一签名最多重试 3 次，之后静默等待签名变化
        if image == nil {
          failed = true
        }
        retryPolicy.recordFailure(signature: sig, isUnsupportedExtension: false)
      }
    }

    if let sig = GLBFileSignature.read(path: path) {
      await attemptLoad(sig)
    } else {
      failed = true
    }

    // 轻检文件变化以自动刷新缩略图（仅在视图展示期间）
    while !Task.isCancelled {
      let intervalMs = retryPolicy.retryPending ? 700 : 2000
      try? await Task.sleep(for: .milliseconds(intervalMs))
      guard !Task.isCancelled else { break }
      let curSig = GLBFileSignature.read(path: path)
      if let curSig, retryPolicy.shouldAttemptLoad(currentSignature: curSig) {
        await attemptLoad(curSig)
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

// MARK: - 3D 交互弹窗预览控制器与视图（按需渲染，静止零消耗）

/// 3D 模型弹窗状态与热刷新控制器（抽离为独立类型，便于单测验证截断保帧与热刷新保视角）
@MainActor
@Observable
final class ModelPreviewController {
  var document: GLBDocument?
  var loadError: Error?
  var isLoading: Bool = true
  var visiblePartIDs: Set<String> = []
  var orbitState: OrbitCameraState?
  var defaultOrbitState: OrbitCameraState?
  var sceneVersion: Int = 0
  var visibilityVersion: Int = 0
  var retryPolicy = GLBLoadRetryPolicy()

  var activeStats: GLBStats? {
    document?.stats(visiblePartIDs: visiblePartIDs)
  }

  func togglePart(_ partID: String) {
    if visiblePartIDs.contains(partID) {
      visiblePartIDs.remove(partID)
    } else {
      visiblePartIDs.insert(partID)
    }
    document?.applyVisibility(visiblePartIDs)
    visibilityVersion &+= 1
  }

  func releaseScene() {
    document = nil
  }

  /// 执行一次加载或热重载（文件变化时保持视角与部件开关，写到一半失败保留上一帧并受 retryPolicy 限流）
  func performLoad(path: String, signature: GLBFileSignature?, isReload: Bool, initialYaw: Float? = nil) async {
    let resolved = HistoryPaths.resolve(path)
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
      var nextDefault = OrbitCameraState.initial(
        boundsMin: newDoc.defaultBoundsMin,
        boundsMax: newDoc.defaultBoundsMax
      )
      if let initialYaw {
        nextDefault.yaw = initialYaw
      }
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
      retryPolicy.recordSuccess(signature: signature)
      sceneVersion &+= 1

    case .failure(let err):
      let isUnsupported: Bool = {
        if case GLBLoadError.unsupportedExtension = err { return true }
        return false
      }()
      retryPolicy.recordFailure(signature: signature, isUnsupportedExtension: isUnsupported)

      // 写到一半解析失败时保留上一次画面，绝不覆盖；首次即失败才展示错误页
      if document == nil {
        loadError = err
        isLoading = false
      }
    }
  }

  /// 启动首次加载与文件变化监听循环（静止时只做 stat 几乎零 CPU；失败按 retryPolicy 最多重试 3 次）
  func runLoop(path: String, initialYaw: Float? = nil, pollIntervalMs: Int = 1200, retryIntervalMs: Int = 600) async {
    let resolved = HistoryPaths.resolve(path)
    document = nil
    loadError = nil
    isLoading = true
    visiblePartIDs = []
    orbitState = nil
    defaultOrbitState = nil
    retryPolicy = GLBLoadRetryPolicy()

    let initialSig = GLBFileSignature.read(path: resolved)
    await performLoad(path: resolved, signature: initialSig, isReload: false, initialYaw: initialYaw)

    while !Task.isCancelled {
      let waitMs = retryPolicy.retryPending ? retryIntervalMs : pollIntervalMs
      try? await Task.sleep(for: .milliseconds(waitMs))
      guard !Task.isCancelled else { break }
      let curSig = GLBFileSignature.read(path: resolved)
      if let curSig, retryPolicy.shouldAttemptLoad(currentSignature: curSig) {
        await performLoad(path: resolved, signature: curSig, isReload: document != nil, initialYaw: initialYaw)
      }
    }
  }
}

// MARK: - 通用 3D 模型弹窗查看器（样式、尺寸、Esc 与 ←/→ 切换对齐 ImageViewerSheet）

/// 打开 3D 模型弹窗查看器的请求模型，供各宿主视图 `.sheet(item:)` 绑定使用。
struct ModelViewerRequest: Identifiable, Equatable {
  let id = UUID()
  let paths: [String]
  let index: Int
  /// 隔离截图自测用：覆写初始水平视角（如 `.pi` 看背面）；平时为 nil（正面 3/4 视角）
  var initialYaw: Float? = nil

  /// 在已有模型列表中定位点击的模型，方便 ← / → 切换同会话所有 .glb；找不到则单个打开。
  static func open(_ path: String, in allModels: [String], initialYaw: Float? = nil) -> ModelViewerRequest {
    if let idx = allModels.firstIndex(of: path) {
      return ModelViewerRequest(paths: allModels, index: idx, initialYaw: initialYaw)
    }
    let resolved = HistoryPaths.resolve(path)
    if let idx = allModels.firstIndex(where: { HistoryPaths.resolve($0) == resolved }) {
      return ModelViewerRequest(paths: allModels, index: idx, initialYaw: initialYaw)
    }
    return ModelViewerRequest(paths: [path], index: 0, initialYaw: initialYaw)
  }
}

/// 通用 3D 模型查看器弹窗：默认占主窗口 90%（最小 1000×700），标题栏/关闭按钮/Esc/←→切换与 ImageViewerSheet 一致。
struct ModelViewerSheet: View {
  let paths: [String]
  let index: Int
  var externalYawOverride: Float? = nil
  let onClose: () -> Void

  @AppStorage(Theme.key) private var themeRaw = Theme.light.rawValue
  @State private var currentIndex: Int
  @State private var sheetSize: CGSize

  init(paths: [String], index: Int, externalYawOverride: Float? = nil, onClose: @escaping () -> Void) {
    self.paths = paths
    let clamped = paths.isEmpty ? 0 : min(max(0, index), paths.count - 1)
    self.index = clamped
    self.externalYawOverride = externalYawOverride
    self.onClose = onClose
    _currentIndex = State(initialValue: clamped)
    _sheetSize = State(initialValue: Self.computeSheetSize())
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
      return "第 \(currentIndex + 1) / \(paths.count) 个 · \(filename)"
    }
    return filename
  }

  var body: some View {
    VStack(spacing: 0) {
      header
      Rectangle().fill(DS.divider).frame(height: 1)

      ZStack {
        if !resolvedPath.isEmpty {
          ModelPreviewView(path: resolvedPath, initialYaw: externalYawOverride)
        } else {
          ContentUnavailableView("模型无法打开", systemImage: "cube.transparent")
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(DS.canvas)
        }

        if hasMultiple {
          HStack {
            ModelViewerArrowButton(symbol: "chevron.left", help: "上一个模型（←）", disabled: !hasPrev) {
              step(-1)
            }
            .keyboardShortcut(.leftArrow, modifiers: [])

            Spacer()

            ModelViewerArrowButton(symbol: "chevron.right", help: "下一个模型（→）", disabled: !hasNext) {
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
  }

  private var header: some View {
    HStack(spacing: 8) {
      Image(systemName: "cube.transparent")
        .font(.system(size: 13, weight: .medium))
        .foregroundStyle(Color.accentColor)

      Text(titleText)
        .font(.system(size: 13, weight: .semibold))
        .monospacedDigit()
        .lineLimit(1)
        .truncationMode(.middle)

      Spacer(minLength: 12)

      HStack(spacing: 2) {
        if BlenderApp.installed {
          HeaderIconButton(symbol: "arrow.up.forward.square", help: "用 Blender 打开", disabled: resolvedPath.isEmpty) {
            BlenderApp.open(resolvedPath)
          }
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

  private func step(_ delta: Int) {
    let next = currentIndex + delta
    guard paths.indices.contains(next) else { return }
    currentIndex = next
  }

  /// 主窗口尺寸的 90%（拿不到窗口时用屏幕可见区域的 85%），最小 1000×700（与 ImageViewerSheet 一致）。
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

private struct ModelViewerArrowButton: View {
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

struct ModelPreviewView: View {
  var path: String
  var initialYaw: Float? = nil

  @Environment(\.colorScheme) private var scheme
  @State private var controller = ModelPreviewController()

  private var isDark: Bool { scheme == .dark }

  var body: some View {
    VStack(spacing: 0) {
      ZStack {
        if let document = controller.document,
           let orbitState = controller.orbitState,
           let defaultOrbitState = controller.defaultOrbitState {
          GLBSceneCanvas(
            document: document,
            isDark: isDark,
            sceneVersion: controller.sceneVersion,
            visibilityVersion: controller.visibilityVersion,
            defaultOrbit: defaultOrbitState,
            orbit: Binding(
              get: { controller.orbitState ?? orbitState },
              set: { controller.orbitState = $0 }
            )
          )
        } else if controller.isLoading {
          VStack(spacing: 10) {
            ProgressView()
            Text("正在加载 3D 模型…")
              .font(.caption)
              .foregroundStyle(.secondary)
          }
          .frame(maxWidth: .infinity, maxHeight: .infinity)
          .background(Color(nsColor: GLBSceneStage.backgroundColor(isDark: isDark)))
        } else if let loadError = controller.loadError {
          errorStateView(loadError)
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)

      // 部件开关栏（列出带网格的顶层部件）
      if let document = controller.document, !document.parts.isEmpty {
        Rectangle().fill(DS.divider).frame(height: 1)
        partsBar(document.parts)
      }

      // 底部统计信息栏：面数、尺寸（米）、文件大小
      if let stats = controller.activeStats {
        Rectangle().fill(DS.divider).frame(height: 1)
        footerBar(stats)
      }
    }
    .task(id: path) {
      await controller.runLoop(path: path, initialYaw: initialYaw)
    }
    .onChange(of: initialYaw) { _, nextYaw in
      guard let nextYaw, var orbit = controller.orbitState else { return }
      orbit.yaw = nextYaw
      controller.orbitState = orbit
      controller.visibilityVersion &+= 1
    }
    .onDisappear {
      // 关掉预览时立即释放场景与节点内存
      controller.releaseScene()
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
          let on = controller.visiblePartIDs.contains(part.id)
          Button {
            controller.togglePart(part.id)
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
        SCNTransaction.begin()
        SCNTransaction.animationDuration = 0
        orbit.apply(to: cam)
        SCNTransaction.commit()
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
        SCNTransaction.begin()
        SCNTransaction.animationDuration = 0
        view.orbitState = reset
        reset.apply(to: cam)
        SCNTransaction.commit()
        view.needsDisplay = true
      }
    }
  }
}

/// 轻量自管轨道交互 SCNView：只在收到拖动/滚轮/捏合/双击时更新相机并重绘，静止时零帧渲染、零 CPU
final class GLBInteractiveSCNView: SCNView {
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
    SCNTransaction.begin()
    SCNTransaction.animationDuration = 0
    if let cam = cameraNode {
      orbitState.apply(to: cam)
    }
    SCNTransaction.commit()
    needsDisplay = true
    onOrbitChange?(orbitState)
  }
}
