import AppKit
import CoreGraphics
import Foundation
import ImageIO
import SceneKit
import simd

/// GLB 解析失败原因（全部做边界检查，不崩溃）
enum GLBLoadError: Error, LocalizedError, Equatable {
  case invalidHeader
  case unsupportedVersion(UInt32)
  case invalidChunk
  case invalidJSON
  case missingBinaryChunk
  case outOfBounds(String)
  case invalidData(String)
  case unsupportedExtension(String)
  case emptyScene

  var errorDescription: String? {
    switch self {
    case .invalidHeader:
      "不是有效的 GLB 文件，或文件尚未写完"
    case .unsupportedVersion(let v):
      "不支持的 glTF 版本（v\(v)），仅支持 glTF 2.0"
    case .invalidChunk:
      "GLB 数据块损坏或截断"
    case .invalidJSON:
      "GLB 结构描述（JSON）无法解析"
    case .missingBinaryChunk:
      "缺少内嵌二进制网格数据块"
    case .outOfBounds(let detail):
      "模型数据越界：\(detail)"
    case .invalidData(let detail):
      "模型数据格式无效：\(detail)"
    case .unsupportedExtension(let ext):
      "这个模型用了 \(ext) 压缩，海印暂时打不开"
    case .emptyScene:
      "模型场景里没有可显示的网格"
    }
  }
}

/// 带网格的顶层部件信息
struct GLBPart: Identifiable, Hashable, Sendable {
  let id: String
  let name: String
  let defaultVisible: Bool
  let triangleCount: Int
  let boundsMin: SIMD3<Float>
  let boundsMax: SIMD3<Float>
}

/// 模型统计信息（面数、尺寸、文件大小）
struct GLBStats: Equatable, Sendable {
  let totalTriangleCount: Int
  let visibleTriangleCount: Int
  let sizeMeters: SIMD3<Float>
  let fileSizeBytes: Int64

  static func formatTriangles(_ count: Int) -> String {
    let f = NumberFormatter()
    f.numberStyle = .decimal
    return (f.string(from: NSNumber(value: count)) ?? "\(count)") + " 面"
  }

  static func formatSize(_ dims: SIMD3<Float>) -> String {
    func fmt(_ v: Float) -> String {
      let a = max(0, v)
      if a >= 10 { return String(format: "%.1f", a) }
      if a >= 0.01 { return String(format: "%.2f", a) }
      return String(format: "%.3f", a)
    }
    return "\(fmt(dims.x)) × \(fmt(dims.y)) × \(fmt(dims.z)) m"
  }

  static func formatFileSize(_ bytes: Int64) -> String {
    if bytes < 1024 { return "\(bytes) B" }
    if bytes < 1024 * 1024 { return String(format: "%.1f KB", Double(bytes) / 1024.0) }
    return String(format: "%.1f MB", Double(bytes) / (1024.0 * 1024.0))
  }
}

/// GLB 解析结果：可直接挂进 SCNScene 渲染
final class GLBDocument {
  let rootNode: SCNNode
  let parts: [GLBPart]
  let partNodes: [String: SCNNode]
  let stats: GLBStats
  let defaultBoundsMin: SIMD3<Float>
  let defaultBoundsMax: SIMD3<Float>

  init(
    rootNode: SCNNode,
    parts: [GLBPart],
    partNodes: [String: SCNNode],
    stats: GLBStats,
    defaultBoundsMin: SIMD3<Float>,
    defaultBoundsMax: SIMD3<Float>
  ) {
    self.rootNode = rootNode
    self.parts = parts
    self.partNodes = partNodes
    self.stats = stats
    self.defaultBoundsMin = defaultBoundsMin
    self.defaultBoundsMax = defaultBoundsMax
  }

  /// 按当前可见部件集合统计面数与尺寸（米）
  func stats(visiblePartIDs: Set<String>) -> GLBStats {
    var tris = 0
    var bMin = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
    var bMax = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
    var hasBounds = false
    for p in parts where visiblePartIDs.contains(p.id) {
      tris += p.triangleCount
      if p.boundsMin.x <= p.boundsMax.x {
        bMin = simd_min(bMin, p.boundsMin)
        bMax = simd_max(bMax, p.boundsMax)
        hasBounds = true
      }
    }
    let size = hasBounds ? simd_max(bMax - bMin, .zero) : stats.sizeMeters
    return GLBStats(
      totalTriangleCount: stats.totalTriangleCount,
      visibleTriangleCount: tris,
      sizeMeters: size,
      fileSizeBytes: stats.fileSizeBytes
    )
  }

  /// 应用可见部件集合到节点树
  func applyVisibility(_ visiblePartIDs: Set<String>) {
    for part in parts {
      partNodes[part.id]?.isHidden = !visiblePartIDs.contains(part.id)
    }
  }
}

/// glTF 2.0 二进制（.glb）纯 Swift 解析器，产出 SceneKit 节点树与统计信息。
/// 只读内嵌二进制块，不访问外部 URI、不联网，所有偏移/长度/下标严格校验越界。
enum GLBModelLoader {
  private static let glbMagic: UInt32 = 0x46546C67 // "glTF"
  private static let jsonChunkType: UInt32 = 0x4E4F534A // "JSON"
  private static let binChunkType: UInt32 = 0x004E4942  // "BIN\0"
  private static let maxNodeDepth = 128

  static let supportedExtensions: Set<String> = [
    "KHR_texture_transform",
    "KHR_materials_unlit",
    "KHR_mesh_quantization",
  ]

  /// 从文件路径解析 .glb（普通读入内存，避免 mmap 在导出工具原地截断重写时触发 SIGBUS）
  static func load(path: String) throws -> GLBDocument {
    let url = URL(fileURLWithPath: path)
    let data = try Data(contentsOf: url)
    return try parse(data: data, fileSizeBytes: Int64(data.count))
  }

  /// 从内存数据解析 .glb（纯逻辑入口，便于单测）
  static func parse(data: Data, fileSizeBytes: Int64? = nil) throws -> GLBDocument {
    let totalCount = data.count
    guard totalCount >= 12 else { throw GLBLoadError.invalidHeader }

    let magic = try readUInt32(data, at: 0)
    guard magic == glbMagic else { throw GLBLoadError.invalidHeader }
    let version = try readUInt32(data, at: 4)
    guard version == 2 else { throw GLBLoadError.unsupportedVersion(version) }
    let declaredLength = try readUInt32(data, at: 8)
    guard declaredLength >= 12, Int(declaredLength) <= totalCount else {
      throw GLBLoadError.invalidHeader
    }
    let containerEnd = Int(declaredLength)

    // 扫描 GLB Chunk：第 1 个必须是 JSON，后续可选 BIN
    var offset = 12
    var jsonData: Data?
    var binData: Data?
    var chunkIndex = 0

    while offset < containerEnd {
      guard containerEnd - offset >= 8 else { throw GLBLoadError.invalidChunk }
      let chunkLenU32 = try readUInt32(data, at: offset)
      let chunkType = try readUInt32(data, at: offset + 4)
      let chunkLen = Int(chunkLenU32)
      let payloadStart = offset + 8
      guard chunkLen >= 0, chunkLen <= containerEnd - payloadStart else {
        throw GLBLoadError.invalidChunk
      }
      let payloadEnd = payloadStart + chunkLen
      if chunkIndex == 0 {
        guard chunkType == jsonChunkType else { throw GLBLoadError.invalidChunk }
        jsonData = data.subdata(in: payloadStart..<payloadEnd)
      } else if chunkType == binChunkType, binData == nil {
        binData = data.subdata(in: payloadStart..<payloadEnd)
      }
      offset = payloadEnd
      chunkIndex += 1
    }

    guard let rawJSON = jsonData,
          let jsonObj = try? JSONSerialization.jsonObject(with: rawJSON),
          let root = jsonObj as? [String: Any] else {
      throw GLBLoadError.invalidJSON
    }

    // 检查必需扩展：遇到不支持的压缩扩展（如 Draco / meshopt / KTX2）立刻报错
    if let required = root["extensionsRequired"] as? [String] {
      for ext in required where !supportedExtensions.contains(ext) {
        throw GLBLoadError.unsupportedExtension(ext)
      }
    }

    let parser = Parser(json: root, bin: binData, fileSizeBytes: fileSizeBytes ?? Int64(totalCount))
    return try parser.buildDocument()
  }

  /// 给定一组同级部件名，计算默认显隐：同一组里既有 `<prefix>_near` 又有 `<prefix>_far` 时默认隐藏 `_far`
  static func defaultVisibility(forPartNames names: [String]) -> [Bool] {
    var nearPrefixes = Set<String>()
    for name in names {
      let lower = name.lowercased()
      if lower.hasSuffix("_near") {
        nearPrefixes.insert(String(lower.dropLast(5)))
      }
    }
    return names.map { name in
      let lower = name.lowercased()
      if lower.hasSuffix("_far") {
        let prefix = String(lower.dropLast(4))
        return !nearPrefixes.contains(prefix)
      }
      return true
    }
  }

  /// 计算 KHR_texture_transform 的 SCNMatrix4（顺序：T(offset) * R(rotation) * S(scale)）
  static func textureTransformMatrix(
    offset: SIMD2<Float>,
    rotation: Float,
    scale: SIMD2<Float>
  ) -> SCNMatrix4 {
    let c = cosf(rotation)
    let s = sinf(rotation)
    // glTF 规范：
    // u' =  cos(r)*sx*u + sin(r)*sy*v + ox
    // v' = -sin(r)*sx*u + cos(r)*sy*v + oy
    let m = simd_float4x4(columns: (
      SIMD4<Float>(c * scale.x, -s * scale.x, 0, 0),
      SIMD4<Float>(s * scale.y,  c * scale.y, 0, 0),
      SIMD4<Float>(0,            0,           1, 0),
      SIMD4<Float>(offset.x,     offset.y,    0, 1)
    ))
    return SCNMatrix4(m)
  }

  /// 从图像中提取单通道（R=0, G=1, B=2）并乘以系数，产出灰度 CGImage（用于金属度 B / 粗糙度 G / 遮挡 R）
  static func extractSingleChannel(
    from cgImage: CGImage,
    channel: Int,
    factor: Double
  ) -> CGImage? {
    let width = cgImage.width
    let height = cgImage.height
    guard width > 0, height > 0, (0...2).contains(channel) else { return nil }

    let clampedFactor = max(0.0, min(1.0, factor))
    let bytesPerRow = width * 4
    var rgba = [UInt8](repeating: 0, count: bytesPerRow * height)
    guard let srgb = CGColorSpace(name: CGColorSpace.sRGB),
          let ctx = CGContext(
            data: &rgba,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: srgb,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
          ) else { return nil }

    ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

    var gray = [UInt8](repeating: 0, count: width * height)
    for i in 0..<(width * height) {
      let src = rgba[i * 4 + channel]
      let scaled = Int((Double(src) * clampedFactor).rounded())
      gray[i] = UInt8(max(0, min(255, scaled)))
    }

    guard let graySpace = CGColorSpace(name: CGColorSpace.linearGray),
          let provider = CGDataProvider(data: Data(gray) as CFData) else { return nil }
    return CGImage(
      width: width,
      height: height,
      bitsPerComponent: 8,
      bitsPerPixel: 8,
      bytesPerRow: width,
      space: graySpace,
      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
      provider: provider,
      decode: nil,
      shouldInterpolate: true,
      intent: .defaultIntent
    )
  }

  /// 去除图像透明通道（用于 OPAQUE 材质，按 glTF 规范忽略 baseColorTexture 的 alpha）
  static func stripAlpha(from cgImage: CGImage) -> CGImage? {
    let width = cgImage.width
    let height = cgImage.height
    guard width > 0, height > 0 else { return nil }

    // 标准 PNG/JPEG 解码后的非预乘 RGBA（.last / .first）可直接替换 bitmapInfo 忽略 alpha，保留原始 RGB（即使 alpha=0）
    let alphaInfo = cgImage.alphaInfo
    if (alphaInfo == .last || alphaInfo == .first),
       let space = cgImage.colorSpace,
       let provider = cgImage.dataProvider {
      let nonAlphaMask = cgImage.bitmapInfo.rawValue & ~CGBitmapInfo.alphaInfoMask.rawValue
      let newAlpha: CGImageAlphaInfo = (alphaInfo == .last) ? .noneSkipLast : .noneSkipFirst
      let newInfo = CGBitmapInfo(rawValue: nonAlphaMask | newAlpha.rawValue)
      if let stripped = CGImage(
        width: width,
        height: height,
        bitsPerComponent: cgImage.bitsPerComponent,
        bitsPerPixel: cgImage.bitsPerPixel,
        bytesPerRow: cgImage.bytesPerRow,
        space: space,
        bitmapInfo: newInfo,
        provider: provider,
        decode: cgImage.decode,
        shouldInterpolate: cgImage.shouldInterpolate,
        intent: cgImage.renderingIntent
      ) {
        return stripped
      }
    }

    // 兜底：其它位图格式（如预乘/调色板/灰度+Alpha）用 copy 模式绘制到无 alpha 位图并反预乘
    let bytesPerRow = width * 4
    var rgba = [UInt8](repeating: 0, count: bytesPerRow * height)
    guard let srgb = CGColorSpace(name: CGColorSpace.sRGB),
          let ctx = CGContext(
            data: &rgba,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: srgb,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
          ) else { return nil }
    ctx.setBlendMode(.copy)
    ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

    for i in 0..<(width * height) {
      let base = i * 4
      let a = rgba[base + 3]
      if a > 0 && a < 255 {
        let inv = 255.0 / Double(a)
        rgba[base + 0] = UInt8(min(255, Int((Double(rgba[base + 0]) * inv).rounded())))
        rgba[base + 1] = UInt8(min(255, Int((Double(rgba[base + 1]) * inv).rounded())))
        rgba[base + 2] = UInt8(min(255, Int((Double(rgba[base + 2]) * inv).rounded())))
      }
      rgba[base + 3] = 255
    }

    guard let provider = CGDataProvider(data: Data(rgba) as CFData) else { return nil }
    return CGImage(
      width: width,
      height: height,
      bitsPerComponent: 8,
      bitsPerPixel: 32,
      bytesPerRow: bytesPerRow,
      space: srgb,
      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
      provider: provider,
      decode: nil,
      shouldInterpolate: true,
      intent: .defaultIntent
    )
  }

  /// 按线性 RGB 系数调制 sRGB 贴图（用于 emissiveTexture * emissiveFactor）
  static func tintSRGBImage(_ cgImage: CGImage, linearFactor: SIMD3<Double>) -> CGImage? {
    let width = cgImage.width
    let height = cgImage.height
    guard width > 0, height > 0 else { return nil }
    let bytesPerRow = width * 4
    var rgba = [UInt8](repeating: 0, count: bytesPerRow * height)
    guard let srgb = CGColorSpace(name: CGColorSpace.sRGB),
          let ctx = CGContext(
            data: &rgba,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: srgb,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
          ) else { return nil }
    ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

    func srgbToLinear(_ u: UInt8) -> Double {
      let c = Double(u) / 255.0
      return c <= 0.04045 ? (c / 12.92) : pow((c + 0.055) / 1.055, 2.4)
    }
    func linearToSRGB(_ v: Double) -> UInt8 {
      let c = max(0.0, min(1.0, v))
      let s = c <= 0.0031308 ? (c * 12.92) : (1.055 * pow(c, 1.0 / 2.4) - 0.055)
      return UInt8(max(0, min(255, Int((s * 255.0).rounded()))))
    }

    let fr = max(0.0, linearFactor.x)
    let fg = max(0.0, linearFactor.y)
    let fb = max(0.0, linearFactor.z)

    for i in 0..<(width * height) {
      let base = i * 4
      rgba[base + 0] = linearToSRGB(srgbToLinear(rgba[base + 0]) * fr)
      rgba[base + 1] = linearToSRGB(srgbToLinear(rgba[base + 1]) * fg)
      rgba[base + 2] = linearToSRGB(srgbToLinear(rgba[base + 2]) * fb)
      rgba[base + 3] = 255
    }

    guard let provider = CGDataProvider(data: Data(rgba) as CFData) else { return nil }
    return CGImage(
      width: width,
      height: height,
      bitsPerComponent: 8,
      bitsPerPixel: 32,
      bytesPerRow: bytesPerRow,
      space: srgb,
      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
      provider: provider,
      decode: nil,
      shouldInterpolate: true,
      intent: .defaultIntent
    )
  }

  /// JSON 数值安全转 Int：拒绝布尔值、小数、非有限值与超 Int 范围的大数（如 2^63）
  static func safeInt(_ raw: Any?) -> Int? {
    if let n = raw as? NSNumber {
      if CFGetTypeID(n) == CFBooleanGetTypeID() { return nil }
      if CFNumberIsFloatType(n) {
        return Int(exactly: n.doubleValue)
      }
      let objCType = String(cString: n.objCType)
      if objCType == "Q" {
        let u = n.uint64Value
        return u <= UInt64(Int.max) ? Int(u) : nil
      }
      return Int(exactly: n.int64Value)
    }
    if let i = raw as? Int { return i }
    if let d = raw as? Double { return Int(exactly: d) }
    return nil
  }

  private static func readUInt32(_ data: Data, at offset: Int) throws -> UInt32 {
    guard offset >= 0, data.count - offset >= 4 else {
      throw GLBLoadError.outOfBounds("读取 UInt32 越界（offset=\(offset)）")
    }
    return data.withUnsafeBytes { raw in
      let p = raw.baseAddress!.advanced(by: offset).assumingMemoryBound(to: UInt8.self)
      return UInt32(p[0])
        | (UInt32(p[1]) << 8)
        | (UInt32(p[2]) << 16)
        | (UInt32(p[3]) << 24)
    }
  }

  // MARK: - 内部解析状态机

  private final class Parser {
    let json: [String: Any]
    let bin: Data?
    let fileSizeBytes: Int64

    let buffers: [[String: Any]]
    let bufferViews: [[String: Any]]
    let accessors: [[String: Any]]
    let meshes: [[String: Any]]
    let materials: [[String: Any]]
    let textures: [[String: Any]]
    let images: [[String: Any]]
    let samplers: [[String: Any]]
    let nodes: [[String: Any]]
    let scenes: [[String: Any]]

    private var imageCache: [Int: CGImage] = [:]
    private var opaqueImageCache: [Int: CGImage] = [:]
    private var channelCache: [String: CGImage] = [:]
    private var materialCache: [Int: SCNMaterial] = [:]

    private static let linearSRGB = CGColorSpace(name: CGColorSpace.linearSRGB)!

    init(json: [String: Any], bin: Data?, fileSizeBytes: Int64) {
      self.json = json
      self.bin = bin
      self.fileSizeBytes = fileSizeBytes
      self.buffers = json["buffers"] as? [[String: Any]] ?? []
      self.bufferViews = json["bufferViews"] as? [[String: Any]] ?? []
      self.accessors = json["accessors"] as? [[String: Any]] ?? []
      self.meshes = json["meshes"] as? [[String: Any]] ?? []
      self.materials = json["materials"] as? [[String: Any]] ?? []
      self.textures = json["textures"] as? [[String: Any]] ?? []
      self.images = json["images"] as? [[String: Any]] ?? []
      self.samplers = json["samplers"] as? [[String: Any]] ?? []
      self.nodes = json["nodes"] as? [[String: Any]] ?? []
      self.scenes = json["scenes"] as? [[String: Any]] ?? []
    }

    func buildDocument() throws -> GLBDocument {
      guard !scenes.isEmpty else { throw GLBLoadError.emptyScene }
      let sceneIdx = (json["scene"] as? Int) ?? 0
      guard sceneIdx >= 0, sceneIdx < scenes.count else {
        throw GLBLoadError.outOfBounds("scene 下标 \(sceneIdx) 越界")
      }
      let sceneObj = scenes[sceneIdx]
      let rootIndices = sceneObj["nodes"] as? [Int] ?? []
      guard !rootIndices.isEmpty else { throw GLBLoadError.emptyScene }

      let container = SCNNode()
      container.name = sceneObj["name"] as? String ?? "Scene"

      struct BuiltNode {
        let nodeIndex: Int
        let scnNode: SCNNode
        let localTransform: simd_float4x4
        let hasMesh: Bool
        let hasSubtreeMesh: Bool
        let triangles: Int
        let boundsMin: SIMD3<Float>
        let boundsMax: SIMD3<Float>
        let hasBounds: Bool
        let children: [BuiltNode]
      }

      func buildNode(_ idx: Int, parentWorld: simd_float4x4, visited: inout Set<Int>, depth: Int) throws -> BuiltNode {
        guard depth <= GLBModelLoader.maxNodeDepth else {
          throw GLBLoadError.invalidData("节点层级过深")
        }
        guard idx >= 0, idx < nodes.count else {
          throw GLBLoadError.outOfBounds("node 下标 \(idx) 越界")
        }
        // glTF 规范要求节点树严格为森林（每个节点最多一个父节点），防止循环引用或 DAG 重复引用导致指数级展开
        guard visited.insert(idx).inserted else {
          throw GLBLoadError.invalidData("节点 \(idx) 被重复引用或存在循环")
        }

        let g = nodes[idx]
        let node = SCNNode()
        node.name = g["name"] as? String

        let local = try applyTransform(from: g, to: node)
        let world = simd_mul(parentWorld, local)

        var tris = 0
        var bMin = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var bMax = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
        var hasBounds = false
        var hasOwnMesh = false

        if let mi = g["mesh"] as? Int {
          let builtMesh = try buildMesh(mi, worldTransform: world)
          if !builtMesh.nodes.isEmpty {
            hasOwnMesh = true
            for child in builtMesh.nodes {
              node.addChildNode(child)
            }
            tris += builtMesh.triangles
            if builtMesh.hasBounds {
              bMin = simd_min(bMin, builtMesh.boundsMin)
              bMax = simd_max(bMax, builtMesh.boundsMax)
              hasBounds = true
            }
          }
        }

        var builtChildren: [BuiltNode] = []
        if let childIndices = g["children"] as? [Int] {
          for ci in childIndices {
            let child = try buildNode(ci, parentWorld: world, visited: &visited, depth: depth + 1)
            node.addChildNode(child.scnNode)
            builtChildren.append(child)
            tris += child.triangles
            if child.hasBounds {
              bMin = simd_min(bMin, child.boundsMin)
              bMax = simd_max(bMax, child.boundsMax)
              hasBounds = true
            }
          }
        }

        let hasSubtreeMesh = hasOwnMesh || builtChildren.contains(where: { $0.hasSubtreeMesh })
        return BuiltNode(
          nodeIndex: idx,
          scnNode: node,
          localTransform: local,
          hasMesh: hasOwnMesh,
          hasSubtreeMesh: hasSubtreeMesh,
          triangles: tris,
          boundsMin: bMin,
          boundsMax: bMax,
          hasBounds: hasBounds,
          children: builtChildren
        )
      }

      var visited = Set<Int>()
      var topBuilt: [BuiltNode] = []
      for ni in rootIndices {
        let bn = try buildNode(ni, parentWorld: matrix_identity_float4x4, visited: &visited, depth: 0)
        container.addChildNode(bn.scnNode)
        topBuilt.append(bn)
      }

      // 定位带网格的顶层部件：若顶层仅有一个无自身网格的空包装容器（如 Blender Root），向下剥一层
      var candidateParts = topBuilt
      while candidateParts.count == 1,
            let only = candidateParts.first,
            !only.hasMesh,
            !only.children.isEmpty {
        candidateParts = only.children
      }
      let meshParts = candidateParts.filter { $0.hasSubtreeMesh }
      guard !meshParts.isEmpty else { throw GLBLoadError.emptyScene }

      let rawNames: [String] = meshParts.enumerated().map { idx, bn in
        let n = bn.scnNode.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return n.isEmpty ? "部件 \(idx + 1)" : n
      }
      let visFlags = GLBModelLoader.defaultVisibility(forPartNames: rawNames)

      var parts: [GLBPart] = []
      var partNodes: [String: SCNNode] = [:]
      var totalTris = 0
      var visibleTris = 0
      var visMin = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
      var visMax = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
      var hasVisBounds = false
      var allMin = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
      var allMax = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
      var hasAllBounds = false

      for (i, bn) in meshParts.enumerated() {
        let name = rawNames[i]
        let visible = visFlags[i]
        let partID = "\(bn.nodeIndex):\(name)"
        let part = GLBPart(
          id: partID,
          name: name,
          defaultVisible: visible,
          triangleCount: bn.triangles,
          boundsMin: bn.hasBounds ? bn.boundsMin : .zero,
          boundsMax: bn.hasBounds ? bn.boundsMax : .zero
        )
        parts.append(part)
        partNodes[partID] = bn.scnNode
        bn.scnNode.isHidden = !visible

        totalTris += bn.triangles
        if bn.hasBounds {
          allMin = simd_min(allMin, bn.boundsMin)
          allMax = simd_max(allMax, bn.boundsMax)
          hasAllBounds = true
        }
        if visible {
          visibleTris += bn.triangles
          if bn.hasBounds {
            visMin = simd_min(visMin, bn.boundsMin)
            visMax = simd_max(visMax, bn.boundsMax)
            hasVisBounds = true
          }
        }
      }

      let finalMin = hasVisBounds ? visMin : (hasAllBounds ? allMin : .zero)
      let finalMax = hasVisBounds ? visMax : (hasAllBounds ? allMax : .zero)
      let sizeMeters = simd_max(finalMax - finalMin, .zero)

      let stats = GLBStats(
        totalTriangleCount: totalTris,
        visibleTriangleCount: visibleTris,
        sizeMeters: sizeMeters,
        fileSizeBytes: fileSizeBytes
      )

      return GLBDocument(
        rootNode: container,
        parts: parts,
        partNodes: partNodes,
        stats: stats,
        defaultBoundsMin: finalMin,
        defaultBoundsMax: finalMax
      )
    }

    // MARK: - 节点变换（matrix 或 TRS）

    private func applyTransform(from dict: [String: Any], to node: SCNNode) throws -> simd_float4x4 {
      if let matRaw = dict["matrix"] as? [Any] {
        guard matRaw.count == 16 else {
          throw GLBLoadError.invalidData("node.matrix 长度不为 16")
        }
        var f = [Float](repeating: 0, count: 16)
        for i in 0..<16 {
          guard let d = doubleValue(matRaw[i]), d.isFinite else {
            throw GLBLoadError.invalidData("node.matrix 包含非法数值")
          }
          f[i] = Float(d)
        }
        let m = simd_float4x4(columns: (
          SIMD4<Float>(f[0], f[1], f[2], f[3]),
          SIMD4<Float>(f[4], f[5], f[6], f[7]),
          SIMD4<Float>(f[8], f[9], f[10], f[11]),
          SIMD4<Float>(f[12], f[13], f[14], f[15])
        ))
        node.simdTransform = m
        return m
      }

      var t = SIMD3<Float>(0, 0, 0)
      var q = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
      var s = SIMD3<Float>(1, 1, 1)

      if let rawT = dict["translation"] as? [Any] {
        guard rawT.count == 3,
              let x = doubleValue(rawT[0]), let y = doubleValue(rawT[1]), let z = doubleValue(rawT[2]),
              x.isFinite, y.isFinite, z.isFinite else {
          throw GLBLoadError.invalidData("node.translation 无效")
        }
        t = SIMD3<Float>(Float(x), Float(y), Float(z))
        node.simdPosition = t
      }
      if let rawR = dict["rotation"] as? [Any] {
        guard rawR.count == 4,
              let x = doubleValue(rawR[0]), let y = doubleValue(rawR[1]),
              let z = doubleValue(rawR[2]), let w = doubleValue(rawR[3]),
              x.isFinite, y.isFinite, z.isFinite, w.isFinite else {
          throw GLBLoadError.invalidData("node.rotation 无效")
        }
        let rawQ = simd_quatf(ix: Float(x), iy: Float(y), iz: Float(z), r: Float(w))
        let len = simd_length(rawQ.vector)
        q = len > 1e-6 ? simd_normalize(rawQ) : simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
        node.simdOrientation = q
      }
      if let rawS = dict["scale"] as? [Any] {
        guard rawS.count == 3,
              let x = doubleValue(rawS[0]), let y = doubleValue(rawS[1]), let z = doubleValue(rawS[2]),
              x.isFinite, y.isFinite, z.isFinite else {
          throw GLBLoadError.invalidData("node.scale 无效")
        }
        s = SIMD3<Float>(Float(x), Float(y), Float(z))
        node.simdScale = s
      }

      let tMat = simd_float4x4(columns: (
        SIMD4<Float>(1, 0, 0, 0),
        SIMD4<Float>(0, 1, 0, 0),
        SIMD4<Float>(0, 0, 1, 0),
        SIMD4<Float>(t.x, t.y, t.z, 1)
      ))
      let rMat = simd_float4x4(q)
      let sMat = simd_float4x4(diagonal: SIMD4<Float>(s.x, s.y, s.z, 1))
      return simd_mul(simd_mul(tMat, rMat), sMat)
    }

    // MARK: - 网格与图元

    private struct BuiltMesh {
      let nodes: [SCNNode]
      let triangles: Int
      let boundsMin: SIMD3<Float>
      let boundsMax: SIMD3<Float>
      let hasBounds: Bool
    }

    private func buildMesh(_ meshIdx: Int, worldTransform: simd_float4x4) throws -> BuiltMesh {
      guard meshIdx >= 0, meshIdx < meshes.count else {
        throw GLBLoadError.outOfBounds("mesh 下标 \(meshIdx) 越界")
      }
      let meshObj = meshes[meshIdx]
      let primitives = meshObj["primitives"] as? [[String: Any]] ?? []

      var outNodes: [SCNNode] = []
      var totalTris = 0
      var bMin = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
      var bMax = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
      var hasBounds = false

      for prim in primitives {
        let mode = (prim["mode"] as? Int) ?? 4
        // 仅渲染三角形族（4=TRIANGLES, 5=TRIANGLE_STRIP, 6=TRIANGLE_FAN）
        guard mode == 4 || mode == 5 || mode == 6 else { continue }
        guard let attrs = prim["attributes"] as? [String: Any],
              let posIdx = intValue(attrs["POSITION"]) else {
          continue
        }

        let positions = try readFloatVec3(accessorIndex: posIdx)
        let vertexCount = positions.count
        guard vertexCount > 0 else { continue }

        // 计算世界坐标包围盒
        for p in positions {
          let wp = simd_mul(worldTransform, SIMD4<Float>(p.x, p.y, p.z, 1))
          let v = SIMD3<Float>(wp.x, wp.y, wp.z)
          bMin = simd_min(bMin, v)
          bMax = simd_max(bMax, v)
          hasBounds = true
        }

        // 读取并校验索引（有索引支持 1/2/4 字节；无索引顺序生成）
        let rawIndices: [UInt32]
        if let idxAcc = intValue(prim["indices"]) {
          rawIndices = try readIndices(accessorIndex: idxAcc, vertexCount: vertexCount)
        } else {
          rawIndices = (0..<vertexCount).map { UInt32($0) }
        }

        let triIndices = triangulate(indices: rawIndices, mode: mode)
        let triCount = triIndices.count / 3
        guard triCount > 0 else { continue }
        totalTris += triCount

        // 顶点位置 Source
        var sources: [SCNGeometrySource] = [makeVec3Source(positions, semantic: .vertex)]

        // 法线 Source：有则读取，缺失则自动按三角形面法线补算
        if let normIdx = intValue(attrs["NORMAL"]) {
          let normals = try readFloatVec3(accessorIndex: normIdx)
          guard normals.count == vertexCount else {
            throw GLBLoadError.invalidData("NORMAL 数量(\(normals.count)) 与 POSITION(\(vertexCount)) 不一致")
          }
          sources.append(makeVec3Source(normals, semantic: .normal))
        } else {
          let computed = computeVertexNormals(positions: positions, triangleIndices: triIndices)
          sources.append(makeVec3Source(computed, semantic: .normal))
        }

        // UV：两套 UV 取第一套 TEXCOORD_0
        if let uvIdx = intValue(attrs["TEXCOORD_0"]) {
          let uvs = try readFloatVec2(accessorIndex: uvIdx)
          guard uvs.count == vertexCount else {
            throw GLBLoadError.invalidData("TEXCOORD_0 数量与 POSITION 不一致")
          }
          sources.append(makeVec2Source(uvs, semantic: .texcoord))
        }

        // 顶点色 COLOR_0（VEC3 或 VEC4，支持 FLOAT / normalized UInt8 / normalized UInt16）
        if let colIdx = intValue(attrs["COLOR_0"]) {
          let (colorFloats, comps) = try readColorFloats(accessorIndex: colIdx, expectedCount: vertexCount)
          let data = colorFloats.withUnsafeBufferPointer { Data(buffer: $0) }
          sources.append(SCNGeometrySource(
            data: data,
            semantic: .color,
            vectorCount: vertexCount,
            usesFloatComponents: true,
            componentsPerVector: comps,
            bytesPerComponent: MemoryLayout<Float>.size,
            dataOffset: 0,
            dataStride: comps * MemoryLayout<Float>.size
          ))
        }

        // 构建索引 Element（尽量压缩到 UInt16 省显存，超过则用 UInt32）
        let element: SCNGeometryElement
        if vertexCount <= Int(UInt16.max) {
          let u16 = triIndices.prefix(triCount * 3).map { UInt16($0) }
          let idxData = u16.withUnsafeBufferPointer { Data(buffer: $0) }
          element = SCNGeometryElement(
            data: idxData,
            primitiveType: .triangles,
            primitiveCount: triCount,
            bytesPerIndex: 2
          )
        } else {
          let u32 = Array(triIndices.prefix(triCount * 3))
          let idxData = u32.withUnsafeBufferPointer { Data(buffer: $0) }
          element = SCNGeometryElement(
            data: idxData,
            primitiveType: .triangles,
            primitiveCount: triCount,
            bytesPerIndex: 4
          )
        }

        let geometry = SCNGeometry(sources: sources, elements: [element])
        let matIdx = intValue(prim["material"])
        geometry.materials = [try buildMaterial(matIdx)]
        outNodes.append(SCNNode(geometry: geometry))
      }

      return BuiltMesh(
        nodes: outNodes,
        triangles: totalTris,
        boundsMin: bMin,
        boundsMax: bMax,
        hasBounds: hasBounds
      )
    }

    private func triangulate(indices: [UInt32], mode: Int) -> [UInt32] {
      switch mode {
      case 4: // TRIANGLES
        let count = (indices.count / 3) * 3
        return count == indices.count ? indices : Array(indices.prefix(count))
      case 5: // TRIANGLE_STRIP
        guard indices.count >= 3 else { return [] }
        var out: [UInt32] = []
        out.reserveCapacity((indices.count - 2) * 3)
        for i in 0..<(indices.count - 2) {
          if i % 2 == 0 {
            out.append(contentsOf: [indices[i], indices[i + 1], indices[i + 2]])
          } else {
            out.append(contentsOf: [indices[i + 1], indices[i], indices[i + 2]])
          }
        }
        return out
      case 6: // TRIANGLE_FAN
        guard indices.count >= 3 else { return [] }
        var out: [UInt32] = []
        out.reserveCapacity((indices.count - 2) * 3)
        let first = indices[0]
        for i in 1..<(indices.count - 1) {
          out.append(contentsOf: [first, indices[i], indices[i + 1]])
        }
        return out
      default:
        return []
      }
    }

    private func computeVertexNormals(positions: [SIMD3<Float>], triangleIndices: [UInt32]) -> [SIMD3<Float>] {
      var accum = [SIMD3<Float>](repeating: .zero, count: positions.count)
      let triCount = triangleIndices.count / 3
      for t in 0..<triCount {
        let i0 = Int(triangleIndices[t * 3])
        let i1 = Int(triangleIndices[t * 3 + 1])
        let i2 = Int(triangleIndices[t * 3 + 2])
        let p0 = positions[i0]
        let p1 = positions[i1]
        let p2 = positions[i2]
        let faceNormal = simd_cross(p1 - p0, p2 - p0)
        accum[i0] += faceNormal
        accum[i1] += faceNormal
        accum[i2] += faceNormal
      }
      return accum.map { n in
        let len = simd_length(n)
        return len > 1e-8 ? (n / len) : SIMD3<Float>(0, 1, 0)
      }
    }

    private func makeVec3Source(_ vecs: [SIMD3<Float>], semantic: SCNGeometrySource.Semantic) -> SCNGeometrySource {
      var floats = [Float]()
      floats.reserveCapacity(vecs.count * 3)
      for v in vecs {
        floats.append(v.x)
        floats.append(v.y)
        floats.append(v.z)
      }
      let data = floats.withUnsafeBufferPointer { Data(buffer: $0) }
      return SCNGeometrySource(
        data: data,
        semantic: semantic,
        vectorCount: vecs.count,
        usesFloatComponents: true,
        componentsPerVector: 3,
        bytesPerComponent: MemoryLayout<Float>.size,
        dataOffset: 0,
        dataStride: 3 * MemoryLayout<Float>.size
      )
    }

    private func makeVec2Source(_ vecs: [SIMD2<Float>], semantic: SCNGeometrySource.Semantic) -> SCNGeometrySource {
      var floats = [Float]()
      floats.reserveCapacity(vecs.count * 2)
      for v in vecs {
        floats.append(v.x)
        floats.append(v.y)
      }
      let data = floats.withUnsafeBufferPointer { Data(buffer: $0) }
      return SCNGeometrySource(
        data: data,
        semantic: semantic,
        vectorCount: vecs.count,
        usesFloatComponents: true,
        componentsPerVector: 2,
        bytesPerComponent: MemoryLayout<Float>.size,
        dataOffset: 0,
        dataStride: 2 * MemoryLayout<Float>.size
      )
    }

    // MARK: - BufferView 与 Accessor 安全解码

    private struct ResolvedAccessor {
      let data: Data
      let baseOffset: Int
      let count: Int
      let stride: Int
      let componentType: Int
      let componentCount: Int
      let normalized: Bool
    }

    private func resolveBufferView(_ bvIdx: Int) throws -> (data: Data, byteOffset: Int, byteLength: Int, byteStride: Int?) {
      guard bvIdx >= 0, bvIdx < bufferViews.count else {
        throw GLBLoadError.outOfBounds("bufferView 下标 \(bvIdx) 越界")
      }
      let bv = bufferViews[bvIdx]
      let bufferIdx = intValue(bv["buffer"]) ?? 0
      guard bufferIdx == 0 else {
        throw GLBLoadError.invalidData("仅支持内嵌 buffer 0")
      }
      if bufferIdx < buffers.count, let uri = buffers[bufferIdx]["uri"] as? String, !uri.isEmpty {
        throw GLBLoadError.invalidData("不读取外部 buffer uri")
      }
      guard let bin else {
        throw GLBLoadError.missingBinaryChunk
      }
      let byteOffset = intValue(bv["byteOffset"]) ?? 0
      guard let byteLength = intValue(bv["byteLength"]), byteOffset >= 0, byteLength >= 0 else {
        throw GLBLoadError.invalidData("bufferView 缺少合法 byteLength")
      }
      guard byteOffset <= bin.count, byteLength <= bin.count - byteOffset else {
        throw GLBLoadError.outOfBounds("bufferView[\(bvIdx)] 区间超出 BIN 长度")
      }
      let byteStride = intValue(bv["byteStride"])
      if let s = byteStride, (s < 1 || s > 252) {
        throw GLBLoadError.invalidData("bufferView[\(bvIdx)].byteStride 非法")
      }
      return (bin, byteOffset, byteLength, byteStride)
    }

    private func resolveAccessor(_ accIdx: Int) throws -> ResolvedAccessor {
      guard accIdx >= 0, accIdx < accessors.count else {
        throw GLBLoadError.outOfBounds("accessor 下标 \(accIdx) 越界")
      }
      let acc = accessors[accIdx]
      guard let bvIdx = intValue(acc["bufferView"]) else {
        throw GLBLoadError.invalidData("accessor[\(accIdx)] 缺少 bufferView")
      }
      guard let componentType = intValue(acc["componentType"]),
            let compBytes = componentByteSize(componentType) else {
        throw GLBLoadError.invalidData("accessor[\(accIdx)] componentType 无效")
      }
      guard let typeStr = acc["type"] as? String,
            let compCount = elementComponentCount(typeStr) else {
        throw GLBLoadError.invalidData("accessor[\(accIdx)] type 无效")
      }
      guard let count = intValue(acc["count"]), count >= 0 else {
        throw GLBLoadError.invalidData("accessor[\(accIdx)] count 无效")
      }
      let accOffset = intValue(acc["byteOffset"]) ?? 0
      guard accOffset >= 0 else {
        throw GLBLoadError.outOfBounds("accessor[\(accIdx)] byteOffset 为负")
      }

      let bv = try resolveBufferView(bvIdx)
      guard accOffset <= bv.byteLength else {
        throw GLBLoadError.outOfBounds("accessor[\(accIdx)] byteOffset 超出 bufferView 边界")
      }
      let elemSize = compCount * compBytes
      let stride = bv.byteStride ?? elemSize
      guard stride >= elemSize else {
        throw GLBLoadError.invalidData("accessor[\(accIdx)] stride 小于元素大小")
      }

      if count > 0 {
        let (span, overflow1) = (count - 1).multipliedReportingOverflow(by: stride)
        let (needed, overflow2) = span.addingReportingOverflow(elemSize)
        let (endInBV, overflow3) = accOffset.addingReportingOverflow(needed)
        if overflow1 || overflow2 || overflow3 || endInBV > bv.byteLength {
          throw GLBLoadError.outOfBounds("accessor[\(accIdx)] 数据超出 bufferView 边界")
        }
      }

      let normalized = (acc["normalized"] as? Bool) ?? false
      return ResolvedAccessor(
        data: bv.data,
        baseOffset: bv.byteOffset + accOffset,
        count: count,
        stride: stride,
        componentType: componentType,
        componentCount: compCount,
        normalized: normalized
      )
    }

    private func componentByteSize(_ ct: Int) -> Int? {
      switch ct {
      case 5120, 5121: 1
      case 5122, 5123: 2
      case 5125, 5126: 4
      default: nil
      }
    }

    private func elementComponentCount(_ type: String) -> Int? {
      switch type {
      case "SCALAR": 1
      case "VEC2": 2
      case "VEC3": 3
      case "VEC4": 4
      case "MAT2": 4
      case "MAT3": 9
      case "MAT4": 16
      default: nil
      }
    }

    private func readFloatComponent(_ raw: UnsafeRawPointer, offset: Int, componentType: Int, normalized: Bool) -> Float {
      switch componentType {
      case 5126: // FLOAT
        var bits: UInt32 = 0
        memcpy(&bits, raw.advanced(by: offset), 4)
        let v = Float(bitPattern: UInt32(littleEndian: bits))
        return v.isFinite ? v : 0
      case 5121: // UNSIGNED_BYTE
        let b = raw.load(fromByteOffset: offset, as: UInt8.self)
        return normalized ? Float(b) / 255.0 : Float(b)
      case 5123: // UNSIGNED_SHORT
        var u: UInt16 = 0
        memcpy(&u, raw.advanced(by: offset), 2)
        let v = UInt16(littleEndian: u)
        return normalized ? Float(v) / 65535.0 : Float(v)
      case 5120: // BYTE
        let b = raw.load(fromByteOffset: offset, as: Int8.self)
        return normalized ? max(Float(b) / 127.0, -1.0) : Float(b)
      case 5122: // SHORT
        var s: Int16 = 0
        memcpy(&s, raw.advanced(by: offset), 2)
        let v = Int16(littleEndian: s)
        return normalized ? max(Float(v) / 32767.0, -1.0) : Float(v)
      case 5125: // UNSIGNED_INT
        var u: UInt32 = 0
        memcpy(&u, raw.advanced(by: offset), 4)
        return Float(UInt32(littleEndian: u))
      default:
        return 0
      }
    }

    private func readFloatVec3(accessorIndex: Int) throws -> [SIMD3<Float>] {
      let r = try resolveAccessor(accessorIndex)
      guard r.componentCount == 3 else {
        throw GLBLoadError.invalidData("accessor[\(accessorIndex)] 期望 VEC3")
      }
      guard let cSize = componentByteSize(r.componentType) else {
        throw GLBLoadError.invalidData("accessor[\(accessorIndex)] 无效 componentType")
      }
      var result = [SIMD3<Float>]()
      result.reserveCapacity(r.count)
      r.data.withUnsafeBytes { buf in
        guard let base = buf.baseAddress else { return }
        for i in 0..<r.count {
          let o = r.baseOffset + i * r.stride
          let x = readFloatComponent(base, offset: o, componentType: r.componentType, normalized: r.normalized)
          let y = readFloatComponent(base, offset: o + cSize, componentType: r.componentType, normalized: r.normalized)
          let z = readFloatComponent(base, offset: o + cSize * 2, componentType: r.componentType, normalized: r.normalized)
          result.append(SIMD3<Float>(x, y, z))
        }
      }
      return result
    }

    private func readFloatVec2(accessorIndex: Int) throws -> [SIMD2<Float>] {
      let r = try resolveAccessor(accessorIndex)
      guard r.componentCount == 2 else {
        throw GLBLoadError.invalidData("accessor[\(accessorIndex)] 期望 VEC2")
      }
      guard let cSize = componentByteSize(r.componentType) else {
        throw GLBLoadError.invalidData("accessor[\(accessorIndex)] 无效 componentType")
      }
      var result = [SIMD2<Float>]()
      result.reserveCapacity(r.count)
      r.data.withUnsafeBytes { buf in
        guard let base = buf.baseAddress else { return }
        for i in 0..<r.count {
          let o = r.baseOffset + i * r.stride
          let x = readFloatComponent(base, offset: o, componentType: r.componentType, normalized: r.normalized)
          let y = readFloatComponent(base, offset: o + cSize, componentType: r.componentType, normalized: r.normalized)
          result.append(SIMD2<Float>(x, y))
        }
      }
      return result
    }

    private func readColorFloats(accessorIndex: Int, expectedCount: Int) throws -> ([Float], Int) {
      let r = try resolveAccessor(accessorIndex)
      guard r.componentCount == 3 || r.componentCount == 4 else {
        throw GLBLoadError.invalidData("COLOR_0 期望 VEC3 或 VEC4")
      }
      guard r.count == expectedCount else {
        throw GLBLoadError.invalidData("COLOR_0 数量与 POSITION 不一致")
      }
      guard let cSize = componentByteSize(r.componentType) else {
        throw GLBLoadError.invalidData("COLOR_0 componentType 无效")
      }
      // glTF 规范要求整型 COLOR_0 按归一化解读
      let norm = r.normalized || r.componentType == 5121 || r.componentType == 5123
      var floats = [Float]()
      floats.reserveCapacity(r.count * r.componentCount)
      r.data.withUnsafeBytes { buf in
        guard let base = buf.baseAddress else { return }
        for i in 0..<r.count {
          let o = r.baseOffset + i * r.stride
          for c in 0..<r.componentCount {
            floats.append(readFloatComponent(base, offset: o + c * cSize, componentType: r.componentType, normalized: norm))
          }
        }
      }
      return (floats, r.componentCount)
    }

    private func readIndices(accessorIndex: Int, vertexCount: Int) throws -> [UInt32] {
      let r = try resolveAccessor(accessorIndex)
      guard r.componentCount == 1 else {
        throw GLBLoadError.invalidData("indices 必须为 SCALAR")
      }
      guard r.componentType == 5121 || r.componentType == 5123 || r.componentType == 5125 else {
        throw GLBLoadError.invalidData("indices 仅支持 UInt8 / UInt16 / UInt32")
      }
      var indices = [UInt32]()
      indices.reserveCapacity(r.count)
      var outOfBoundsIndex: UInt32?
      r.data.withUnsafeBytes { buf in
        guard let base = buf.baseAddress else { return }
        for i in 0..<r.count {
          let o = r.baseOffset + i * r.stride
          let value: UInt32
          switch r.componentType {
          case 5121:
            value = UInt32(base.load(fromByteOffset: o, as: UInt8.self))
          case 5123:
            var u: UInt16 = 0
            memcpy(&u, base.advanced(by: o), 2)
            value = UInt32(UInt16(littleEndian: u))
          default:
            var u: UInt32 = 0
            memcpy(&u, base.advanced(by: o), 4)
            value = UInt32(littleEndian: u)
          }
          if Int(value) >= vertexCount {
            outOfBoundsIndex = value
            return
          }
          indices.append(value)
        }
      }
      if let bad = outOfBoundsIndex {
        throw GLBLoadError.outOfBounds("顶点索引 \(bad) 超出顶点数 \(vertexCount)")
      }
      return indices
    }

    // MARK: - 材质与贴图

    private func buildMaterial(_ index: Int?) throws -> SCNMaterial {
      guard let index else {
        let m = SCNMaterial()
        m.lightingModel = .physicallyBased
        m.diffuse.contents = CGColor(colorSpace: Self.linearSRGB, components: [1, 1, 1, 1])
        m.metalness.contents = NSNumber(value: 0.0)
        m.roughness.contents = NSNumber(value: 1.0)
        return m
      }
      if let cached = materialCache[index] { return cached }
      guard index >= 0, index < materials.count else {
        throw GLBLoadError.outOfBounds("material 下标 \(index) 越界")
      }

      let g = materials[index]
      let m = SCNMaterial()
      let extensions = g["extensions"] as? [String: Any]
      let isUnlit = extensions?["KHR_materials_unlit"] != nil
      m.lightingModel = isUnlit ? .constant : .physicallyBased
      m.isDoubleSided = (g["doubleSided"] as? Bool) ?? false

      let alphaMode = (g["alphaMode"] as? String) ?? "OPAQUE"
      let alphaCutoff = doubleValue(g["alphaCutoff"]) ?? 0.5

      let pbr = g["pbrMetallicRoughness"] as? [String: Any] ?? [:]
      let baseFactor = doubleArray(pbr["baseColorFactor"], count: 4) ?? [1, 1, 1, 1]
      let alpha = alphaMode == "OPAQUE" ? 1.0 : max(0.0, min(1.0, baseFactor[3]))

      if let texInfo = pbr["baseColorTexture"] as? [String: Any],
         let resolved = try loadTexture(texInfo) {
        // OPAQUE 材质按 glTF 规范忽略贴图透明通道
        let cgForDiffuse: CGImage = {
          if alphaMode == "OPAQUE", let stripped = cachedOpaqueImage(imageIndex: resolved.imageIndex, cg: resolved.image) {
            return stripped
          }
          return resolved.image
        }()
        m.diffuse.contents = NSImage(cgImage: cgForDiffuse, size: NSSize(width: cgForDiffuse.width, height: cgForDiffuse.height))
        applyTextureConfig(resolved, to: m.diffuse)
        if baseFactor[0] != 1 || baseFactor[1] != 1 || baseFactor[2] != 1 {
          m.multiply.contents = CGColor(
            colorSpace: Self.linearSRGB,
            components: [CGFloat(baseFactor[0]), CGFloat(baseFactor[1]), CGFloat(baseFactor[2]), 1.0]
          )
        }
        if alphaMode == "BLEND", alpha < 1.0 {
          m.transparency = CGFloat(alpha)
        }
      } else {
        // 无贴图时：diffuse 保持 alpha=1，BLEND 透明度只经 m.transparency 生效一次（避免平方）
        let opaqueLinearColor = CGColor(
          colorSpace: Self.linearSRGB,
          components: [CGFloat(baseFactor[0]), CGFloat(baseFactor[1]), CGFloat(baseFactor[2]), 1.0]
        )
        m.diffuse.contents = opaqueLinearColor
        if alphaMode == "BLEND", alpha < 1.0 {
          m.transparency = CGFloat(alpha)
        } else if alphaMode == "MASK", alpha < alphaCutoff {
          m.diffuse.contents = CGColor(
            colorSpace: Self.linearSRGB,
            components: [CGFloat(baseFactor[0]), CGFloat(baseFactor[1]), CGFloat(baseFactor[2]), CGFloat(alpha)]
          )
        }
      }

      // AlphaMode 处理
      switch alphaMode {
      case "MASK":
        m.transparencyMode = .aOne
        let cutoff = max(0.0, min(1.0, alphaCutoff))
        m.shaderModifiers = [
          .surface: "if (_surface.diffuse.a < \(String(format: "%.5f", cutoff))) { discard_fragment(); }"
        ]
      case "BLEND":
        m.blendMode = .alpha
        m.transparencyMode = .aOne
        m.writesToDepthBuffer = false
      default: // OPAQUE
        m.transparencyMode = .aOne
      }

      if !isUnlit {
        let metallicFactor = max(0.0, min(1.0, doubleValue(pbr["metallicFactor"]) ?? 1.0))
        let roughnessFactor = max(0.0, min(1.0, doubleValue(pbr["roughnessFactor"]) ?? 1.0))

        // 金属度取蓝通道 (B=2)，粗糙度取绿通道 (G=1)
        if let mrInfo = pbr["metallicRoughnessTexture"] as? [String: Any],
           let resolved = try loadTexture(mrInfo) {
          if let metalCG = cachedChannel(imageIndex: resolved.imageIndex, cg: resolved.image, channel: 2, factor: metallicFactor) {
            m.metalness.contents = NSImage(cgImage: metalCG, size: NSSize(width: metalCG.width, height: metalCG.height))
            applyTextureConfig(resolved, to: m.metalness)
          } else {
            m.metalness.contents = NSNumber(value: metallicFactor)
          }
          if let roughCG = cachedChannel(imageIndex: resolved.imageIndex, cg: resolved.image, channel: 1, factor: roughnessFactor) {
            m.roughness.contents = NSImage(cgImage: roughCG, size: NSSize(width: roughCG.width, height: roughCG.height))
            applyTextureConfig(resolved, to: m.roughness)
          } else {
            m.roughness.contents = NSNumber(value: roughnessFactor)
          }
        } else {
          m.metalness.contents = NSNumber(value: metallicFactor)
          m.roughness.contents = NSNumber(value: roughnessFactor)
        }

        // 法线贴图（含 scale）
        if let normInfo = g["normalTexture"] as? [String: Any],
           let resolved = try loadTexture(normInfo) {
          m.normal.contents = NSImage(cgImage: resolved.image, size: NSSize(width: resolved.image.width, height: resolved.image.height))
          applyTextureConfig(resolved, to: m.normal)
          let scale = doubleValue(normInfo["scale"]) ?? 1.0
          m.normal.intensity = CGFloat(max(0.0, scale))
        }

        // 遮挡贴图（红通道 R=0，含 strength）
        if let occInfo = g["occlusionTexture"] as? [String: Any],
           let resolved = try loadTexture(occInfo) {
          let strength = max(0.0, min(1.0, doubleValue(occInfo["strength"]) ?? 1.0))
          if let occCG = cachedChannel(imageIndex: resolved.imageIndex, cg: resolved.image, channel: 0, factor: 1.0) {
            m.ambientOcclusion.contents = NSImage(cgImage: occCG, size: NSSize(width: occCG.width, height: occCG.height))
            applyTextureConfig(resolved, to: m.ambientOcclusion)
            m.ambientOcclusion.intensity = CGFloat(strength)
          }
        }

        // 自发光贴图与因子：glTF 规范 emissiveFactor 默认为 [0, 0, 0]；为 0 时即使有贴图也不发光，非零时按三通道分别相乘
        let emissiveFactor = doubleArray(g["emissiveFactor"], count: 3) ?? [0, 0, 0]
        let hasEmissive = emissiveFactor[0] > 0 || emissiveFactor[1] > 0 || emissiveFactor[2] > 0
        if hasEmissive {
          if let emInfo = g["emissiveTexture"] as? [String: Any],
             let resolved = try loadTexture(emInfo) {
            let finalCG: CGImage
            if emissiveFactor[0] == 1 && emissiveFactor[1] == 1 && emissiveFactor[2] == 1 {
              finalCG = resolved.image
            } else if let tinted = GLBModelLoader.tintSRGBImage(
              resolved.image,
              linearFactor: SIMD3<Double>(emissiveFactor[0], emissiveFactor[1], emissiveFactor[2])
            ) {
              finalCG = tinted
            } else {
              finalCG = resolved.image
            }
            m.emission.contents = NSImage(cgImage: finalCG, size: NSSize(width: finalCG.width, height: finalCG.height))
            applyTextureConfig(resolved, to: m.emission)
          } else {
            m.emission.contents = CGColor(
              colorSpace: Self.linearSRGB,
              components: [CGFloat(emissiveFactor[0]), CGFloat(emissiveFactor[1]), CGFloat(emissiveFactor[2]), 1.0]
            )
          }
        }
      }

      materialCache[index] = m
      return m
    }

    private struct ResolvedTexture {
      let imageIndex: Int
      let image: CGImage
      let wrapS: SCNWrapMode
      let wrapT: SCNWrapMode
      let magFilter: SCNFilterMode
      let minFilter: SCNFilterMode
      let transform: SCNMatrix4?
    }

    private func loadTexture(_ texInfo: [String: Any]) throws -> ResolvedTexture? {
      guard let texIdx = intValue(texInfo["index"]) else { return nil }
      guard texIdx >= 0, texIdx < textures.count else {
        throw GLBLoadError.outOfBounds("texture 下标 \(texIdx) 越界")
      }
      let tex = textures[texIdx]
      guard let imgIdx = intValue(tex["source"]) else { return nil }
      guard let cgImage = try loadImage(imgIdx) else { return nil }

      var wrapS: SCNWrapMode = .repeat
      var wrapT: SCNWrapMode = .repeat
      var magFilter: SCNFilterMode = .linear
      var minFilter: SCNFilterMode = .linear

      if let sampIdx = intValue(tex["sampler"]), sampIdx >= 0, sampIdx < samplers.count {
        let s = samplers[sampIdx]
        wrapS = mapWrapMode(intValue(s["wrapS"]))
        wrapT = mapWrapMode(intValue(s["wrapT"]))
        if intValue(s["magFilter"]) == 9728 { magFilter = .nearest }
        if intValue(s["minFilter"]) == 9728 { minFilter = .nearest }
      }

      var transform: SCNMatrix4?
      if let exts = texInfo["extensions"] as? [String: Any],
         let xform = exts["KHR_texture_transform"] as? [String: Any] {
        let off = doubleArray(xform["offset"], count: 2) ?? [0, 0]
        let rot = doubleValue(xform["rotation"]) ?? 0
        let scl = doubleArray(xform["scale"], count: 2) ?? [1, 1]
        transform = GLBModelLoader.textureTransformMatrix(
          offset: SIMD2<Float>(Float(off[0]), Float(off[1])),
          rotation: Float(rot),
          scale: SIMD2<Float>(Float(scl[0]), Float(scl[1]))
        )
      }

      return ResolvedTexture(
        imageIndex: imgIdx,
        image: cgImage,
        wrapS: wrapS,
        wrapT: wrapT,
        magFilter: magFilter,
        minFilter: minFilter,
        transform: transform
      )
    }

    private func applyTextureConfig(_ tex: ResolvedTexture, to prop: SCNMaterialProperty) {
      prop.wrapS = tex.wrapS
      prop.wrapT = tex.wrapT
      prop.magnificationFilter = tex.magFilter
      prop.minificationFilter = tex.minFilter
      if let m = tex.transform {
        prop.contentsTransform = m
      }
    }

    private func mapWrapMode(_ glMode: Int?) -> SCNWrapMode {
      switch glMode {
      case 33071: .clamp
      case 33648: .mirror
      default: .repeat
      }
    }

    private func loadImage(_ imgIdx: Int) throws -> CGImage? {
      if let cached = imageCache[imgIdx] { return cached }
      guard imgIdx >= 0, imgIdx < images.count else {
        throw GLBLoadError.outOfBounds("image 下标 \(imgIdx) 越界")
      }
      let img = images[imgIdx]
      // 只读内嵌 bufferView（PNG / JPEG），不读取外部 uri 文件，不联网
      guard let bvIdx = intValue(img["bufferView"]) else {
        return nil
      }
      let bv = try resolveBufferView(bvIdx)
      let slice = bv.data.subdata(in: bv.byteOffset..<(bv.byteOffset + bv.byteLength))
      guard let src = CGImageSourceCreateWithData(slice as CFData, nil),
            let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
        return nil
      }
      imageCache[imgIdx] = cg
      return cg
    }

    private func cachedOpaqueImage(imageIndex: Int, cg: CGImage) -> CGImage? {
      if let hit = opaqueImageCache[imageIndex] { return hit }
      guard let stripped = GLBModelLoader.stripAlpha(from: cg) else { return nil }
      opaqueImageCache[imageIndex] = stripped
      return stripped
    }

    private func cachedChannel(imageIndex: Int, cg: CGImage, channel: Int, factor: Double) -> CGImage? {
      let key = "\(imageIndex):\(channel):\(Int((factor * 1000).rounded()))"
      if let hit = channelCache[key] { return hit }
      guard let extracted = GLBModelLoader.extractSingleChannel(from: cg, channel: channel, factor: factor) else {
        return nil
      }
      channelCache[key] = extracted
      return extracted
    }

    // MARK: - JSON 数值工具

    private func intValue(_ raw: Any?) -> Int? {
      GLBModelLoader.safeInt(raw)
    }

    private func doubleValue(_ raw: Any?) -> Double? {
      if let d = raw as? Double { return d }
      if let i = raw as? Int { return Double(i) }
      if let n = raw as? NSNumber { return n.doubleValue }
      return nil
    }

    private func doubleArray(_ raw: Any?, count: Int) -> [Double]? {
      guard let arr = raw as? [Any], arr.count >= count else { return nil }
      var out = [Double]()
      out.reserveCapacity(count)
      for i in 0..<count {
        guard let d = doubleValue(arr[i]), d.isFinite else { return nil }
        out.append(d)
      }
      return out
    }
  }
}
