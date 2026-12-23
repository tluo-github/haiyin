import AppKit
import CoreGraphics
import SceneKit
import XCTest
import simd
@testable import HaiyinApp

// MARK: - 内存拼装最小 GLB 辅助（不放二进制样例文件）

private enum MiniGLBBuilder {
  static func pack(json: [String: Any], bin: Data? = nil) throws -> Data {
    let rawJSON = try JSONSerialization.data(withJSONObject: json, options: [])
    var paddedJSON = rawJSON
    while paddedJSON.count % 4 != 0 { paddedJSON.append(0x20) } // 空格填充到 4 字节对齐

    var paddedBIN: Data?
    if var b = bin {
      while b.count % 4 != 0 { b.append(0x00) }
      paddedBIN = b
    }

    var totalLen = 12 + 8 + paddedJSON.count
    if let b = paddedBIN {
      totalLen += 8 + b.count
    }

    var out = Data()
    out.reserveCapacity(totalLen)
    appendUInt32(&out, 0x46546C67) // "glTF"
    appendUInt32(&out, 2)          // version 2
    appendUInt32(&out, UInt32(totalLen))

    appendUInt32(&out, UInt32(paddedJSON.count))
    appendUInt32(&out, 0x4E4F534A) // "JSON"
    out.append(paddedJSON)

    if let b = paddedBIN {
      appendUInt32(&out, UInt32(b.count))
      appendUInt32(&out, 0x004E4942) // "BIN\0"
      out.append(b)
    }
    return out
  }

  static func appendUInt32(_ data: inout Data, _ v: UInt32) {
    var le = v.littleEndian
    withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
  }

  static func floatData(_ values: [Float]) -> Data {
    var out = Data()
    out.reserveCapacity(values.count * 4)
    for v in values {
      var le = v.bitPattern.littleEndian
      withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
    }
    return out
  }

  static func u16Data(_ values: [UInt16]) -> Data {
    var out = Data()
    out.reserveCapacity(values.count * 2)
    for v in values {
      var le = v.littleEndian
      withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
    }
    return out
  }

  static func u32Data(_ values: [UInt32]) -> Data {
    var out = Data()
    out.reserveCapacity(values.count * 4)
    for v in values {
      var le = v.littleEndian
      withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
    }
    return out
  }

  /// 生成单色 2x2 PNG（用于验证贴图与通道提取）
  static func makePNG(r: UInt8, g: UInt8, b: UInt8, a: UInt8 = 255) throws -> Data {
    let w = 2, h = 2
    var pixels = [UInt8]()
    for _ in 0..<(w * h) { pixels.append(contentsOf: [r, g, b, a]) }
    let rep = NSBitmapImageRep(
      bitmapDataPlanes: nil,
      pixelsWide: w,
      pixelsHigh: h,
      bitsPerSample: 8,
      samplesPerPixel: 4,
      hasAlpha: true,
      isPlanar: false,
      colorSpaceName: .deviceRGB,
      bytesPerRow: w * 4,
      bitsPerPixel: 32
    )!
    memcpy(rep.bitmapData!, pixels, pixels.count)
    return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
  }

  /// 构造一个最简三角形（含 3 顶点，可选索引宽度、法线、顶点色）
  static func simpleTriangle(
    indexComponentType: Int? = 5123, // nil=无索引, 5121=UInt8, 5123=UInt16, 5125=UInt32
    includeNormals: Bool = true,
    includeColors: Bool = false,
    colorAsUInt8: Bool = false
  ) throws -> Data {
    var bin = Data()
    var views: [[String: Any]] = []
    var accessors: [[String: Any]] = []
    var attrs: [String: Any] = [:]

    func appendBlock(_ chunk: Data) -> Int {
      while bin.count % 4 != 0 { bin.append(0) }
      let off = bin.count
      bin.append(chunk)
      views.append(["buffer": 0, "byteOffset": off, "byteLength": chunk.count])
      return views.count - 1
    }

    // POSITION: XY 平面上的直角三角形 (0,0,0), (2,0,0), (0,3,0) -> 法线朝 +Z
    let posBV = appendBlock(floatData([0, 0, 0,  2, 0, 0,  0, 3, 0]))
    accessors.append(["bufferView": posBV, "componentType": 5126, "count": 3, "type": "VEC3"])
    attrs["POSITION"] = accessors.count - 1

    if includeNormals {
      let normBV = appendBlock(floatData([0, 0, 1,  0, 0, 1,  0, 0, 1]))
      accessors.append(["bufferView": normBV, "componentType": 5126, "count": 3, "type": "VEC3"])
      attrs["NORMAL"] = accessors.count - 1
    }

    if includeColors {
      if colorAsUInt8 {
        let colBV = appendBlock(Data([255, 0, 0, 255,  0, 255, 0, 255,  0, 0, 255, 255]))
        accessors.append([
          "bufferView": colBV,
          "componentType": 5121,
          "normalized": true,
          "count": 3,
          "type": "VEC4",
        ])
      } else {
        let colBV = appendBlock(floatData([1, 0, 0,  0, 1, 0,  0, 0, 1]))
        accessors.append(["bufferView": colBV, "componentType": 5126, "count": 3, "type": "VEC3"])
      }
      attrs["COLOR_0"] = accessors.count - 1
    }

    var prim: [String: Any] = ["attributes": attrs]
    if let ct = indexComponentType {
      let idxData: Data
      switch ct {
      case 5121: idxData = Data([0, 1, 2])
      case 5123: idxData = u16Data([0, 1, 2])
      default:   idxData = u32Data([0, 1, 2])
      }
      let idxBV = appendBlock(idxData)
      accessors.append(["bufferView": idxBV, "componentType": ct, "count": 3, "type": "SCALAR"])
      prim["indices"] = accessors.count - 1
    }

    let json: [String: Any] = [
      "asset": ["version": "2.0"],
      "scene": 0,
      "scenes": [["nodes": [0]]],
      "nodes": [["name": "tri", "mesh": 0]],
      "meshes": [["name": "triMesh", "primitives": [prim]]],
      "buffers": [["byteLength": bin.count]],
      "bufferViews": views,
      "accessors": accessors,
    ]
    return try pack(json: json, bin: bin)
  }
}

// MARK: - GLB 解析器单测

final class GLBModelTests: XCTestCase {
  func testNormalTriangleAndAllIndexWidths() throws {
    for ct in [5121, 5123, 5125] {
      let data = try MiniGLBBuilder.simpleTriangle(indexComponentType: ct)
      let doc = try GLBModelLoader.parse(data: data)
      XCTAssertEqual(doc.parts.count, 1)
      XCTAssertEqual(doc.parts[0].name, "tri")
      XCTAssertEqual(doc.stats.totalTriangleCount, 1)
      XCTAssertEqual(doc.stats.visibleTriangleCount, 1)
      XCTAssertEqual(doc.stats.sizeMeters.x, 2, accuracy: 1e-4)
      XCTAssertEqual(doc.stats.sizeMeters.y, 3, accuracy: 1e-4)
      XCTAssertEqual(doc.stats.sizeMeters.z, 0, accuracy: 1e-4)
      XCTAssertEqual(doc.stats.fileSizeBytes, Int64(data.count))
    }
  }

  func testHierarchyTransformsTRSAndMatrix() throws {
    let posData = MiniGLBBuilder.floatData([0, 0, 0,  1, 0, 0,  0, 1, 0])
    // 父节点用 matrix 平移 (+10, +20, +30)（列主序第 4 列），子节点用 scale (2, 3, 1) + translation (1, 0, 0)
    let parentMatrix: [Double] = [
      1, 0, 0, 0,
      0, 1, 0, 0,
      0, 0, 1, 0,
      10, 20, 30, 1,
    ]
    let json: [String: Any] = [
      "asset": ["version": "2.0"],
      "scene": 0,
      "scenes": [["nodes": [0]]],
      "nodes": [
        ["name": "parent", "matrix": parentMatrix, "children": [1]],
        ["name": "child", "translation": [1.0, 0.0, 0.0], "scale": [2.0, 3.0, 1.0], "mesh": 0],
      ],
      "meshes": [["primitives": [["attributes": ["POSITION": 0]]]]],
      "buffers": [["byteLength": posData.count]],
      "bufferViews": [["buffer": 0, "byteOffset": 0, "byteLength": posData.count]],
      "accessors": [["bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3"]],
    ]
    let doc = try GLBModelLoader.parse(data: try MiniGLBBuilder.pack(json: json, bin: posData))
    // 顶点经子节点变换为 (1,0,0), (3,0,0), (1,3,0)，再经父矩阵平移为 (11,20,30)..(13,23,30)
    XCTAssertEqual(doc.defaultBoundsMin.x, 11, accuracy: 1e-4)
    XCTAssertEqual(doc.defaultBoundsMin.y, 20, accuracy: 1e-4)
    XCTAssertEqual(doc.defaultBoundsMin.z, 30, accuracy: 1e-4)
    XCTAssertEqual(doc.defaultBoundsMax.x, 13, accuracy: 1e-4)
    XCTAssertEqual(doc.defaultBoundsMax.y, 23, accuracy: 1e-4)
    XCTAssertEqual(doc.stats.sizeMeters.x, 2, accuracy: 1e-4)
    XCTAssertEqual(doc.stats.sizeMeters.y, 3, accuracy: 1e-4)
  }

  func testVertexColorsFloatAndNormalizedUInt8() throws {
    for asU8 in [false, true] {
      let data = try MiniGLBBuilder.simpleTriangle(includeColors: true, colorAsUInt8: asU8)
      let doc = try GLBModelLoader.parse(data: data)
      let meshNode = try XCTUnwrap(doc.partNodes[doc.parts[0].id]?.childNodes.first)
      let geo = try XCTUnwrap(meshNode.geometry)
      let colorSrc = try XCTUnwrap(geo.sources(for: .color).first)
      XCTAssertEqual(colorSrc.vectorCount, 3)
      XCTAssertTrue(colorSrc.usesFloatComponents)
      XCTAssertEqual(colorSrc.componentsPerVector, asU8 ? 4 : 3)
    }
  }

  func testNonIndexedMesh() throws {
    let data = try MiniGLBBuilder.simpleTriangle(indexComponentType: nil)
    let doc = try GLBModelLoader.parse(data: data)
    XCTAssertEqual(doc.stats.totalTriangleCount, 1)
    let meshNode = try XCTUnwrap(doc.partNodes[doc.parts[0].id]?.childNodes.first)
    XCTAssertEqual(meshNode.geometry?.elements.first?.primitiveCount, 1)
  }

  func testAutoGeneratedNormalsWhenMissing() throws {
    let data = try MiniGLBBuilder.simpleTriangle(includeNormals: false)
    let doc = try GLBModelLoader.parse(data: data)
    let meshNode = try XCTUnwrap(doc.partNodes[doc.parts[0].id]?.childNodes.first)
    let geo = try XCTUnwrap(meshNode.geometry)
    let normalSrc = try XCTUnwrap(geo.sources(for: .normal).first)
    XCTAssertEqual(normalSrc.vectorCount, 3)

    // 校验自动补算的法线指向 +Z (0, 0, 1)
    let floats: [Float] = normalSrc.data.withUnsafeBytes { raw in
      Array(raw.bindMemory(to: Float.self))
    }
    XCTAssertEqual(floats.count, 9)
    for v in 0..<3 {
      XCTAssertEqual(floats[v * 3 + 0], 0, accuracy: 1e-4)
      XCTAssertEqual(floats[v * 3 + 1], 0, accuracy: 1e-4)
      XCTAssertEqual(floats[v * 3 + 2], 1, accuracy: 1e-4)
    }
  }

  func testTruncatedFilesFailSafely() throws {
    let valid = try MiniGLBBuilder.simpleTriangle()
    // 过短头部
    XCTAssertThrowsError(try GLBModelLoader.parse(data: Data([0x67, 0x6C, 0x54]))) { err in
      XCTAssertEqual(err as? GLBLoadError, .invalidHeader)
    }
    // 截断一半（模拟正在写入）
    let half = valid.prefix(valid.count / 2)
    XCTAssertThrowsError(try GLBModelLoader.parse(data: Data(half))) { err in
      XCTAssertEqual(err as? GLBLoadError, .invalidHeader)
    }
    // 篡改 chunk 长度超出容器
    var badChunk = valid
    badChunk[12] = 0xFF
    badChunk[13] = 0xFF
    badChunk[14] = 0x00
    badChunk[15] = 0x00
    XCTAssertThrowsError(try GLBModelLoader.parse(data: badChunk)) { err in
      XCTAssertEqual(err as? GLBLoadError, .invalidChunk)
    }
  }

  func testOutOfBoundsIndicesAndAccessors() throws {
    // 1. 顶点索引值 >= 顶点数
    var bin = MiniGLBBuilder.floatData([0, 0, 0,  1, 0, 0,  0, 1, 0])
    let idxOff = bin.count
    bin.append(MiniGLBBuilder.u16Data([0, 1, 99])) // 99 越界
    let badIdxJSON: [String: Any] = [
      "asset": ["version": "2.0"],
      "scene": 0,
      "scenes": [["nodes": [0]]],
      "nodes": [["mesh": 0]],
      "meshes": [["primitives": [["attributes": ["POSITION": 0], "indices": 1]]]],
      "buffers": [["byteLength": bin.count]],
      "bufferViews": [
        ["buffer": 0, "byteOffset": 0, "byteLength": 36],
        ["buffer": 0, "byteOffset": idxOff, "byteLength": 6],
      ],
      "accessors": [
        ["bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3"],
        ["bufferView": 1, "componentType": 5123, "count": 3, "type": "SCALAR"],
      ],
    ]
    XCTAssertThrowsError(try GLBModelLoader.parse(data: try MiniGLBBuilder.pack(json: badIdxJSON, bin: bin))) { err in
      guard case GLBLoadError.outOfBounds = err else {
        return XCTFail("期望 outOfBounds，实际 \(err)")
      }
    }

    // 2. accessor 下标越界
    let badAccJSON: [String: Any] = [
      "asset": ["version": "2.0"],
      "scene": 0,
      "scenes": [["nodes": [0]]],
      "nodes": [["mesh": 0]],
      "meshes": [["primitives": [["attributes": ["POSITION": 9]]]]],
      "buffers": [["byteLength": bin.count]],
      "bufferViews": [],
      "accessors": [],
    ]
    XCTAssertThrowsError(try GLBModelLoader.parse(data: try MiniGLBBuilder.pack(json: badAccJSON, bin: bin))) { err in
      guard case GLBLoadError.outOfBounds = err else {
        return XCTFail("期望 outOfBounds，实际 \(err)")
      }
    }

    // 3. 节点循环引用不能栈溢出
    let cycleJSON: [String: Any] = [
      "asset": ["version": "2.0"],
      "scene": 0,
      "scenes": [["nodes": [0]]],
      "nodes": [["children": [0]]],
    ]
    XCTAssertThrowsError(try GLBModelLoader.parse(data: try MiniGLBBuilder.pack(json: cycleJSON))) { err in
      guard case GLBLoadError.invalidData = err else {
        return XCTFail("期望 invalidData，实际 \(err)")
      }
    }
  }

  func testUnsupportedRequiredExtensions() throws {
    for ext in ["KHR_draco_mesh_compression", "EXT_meshopt_compression", "KHR_texture_basisu"] {
      let json: [String: Any] = [
        "asset": ["version": "2.0"],
        "extensionsRequired": [ext],
        "scenes": [["nodes": []]],
      ]
      let data = try MiniGLBBuilder.pack(json: json)
      XCTAssertThrowsError(try GLBModelLoader.parse(data: data)) { err in
        XCTAssertEqual(err as? GLBLoadError, .unsupportedExtension(ext))
        XCTAssertEqual(err.localizedDescription, "这个模型用了 \(ext) 压缩，海印暂时打不开")
      }
    }
  }

  func testNearFarDefaultVisibility() throws {
    let posData = MiniGLBBuilder.floatData([0, 0, 0,  1, 0, 0,  0, 1, 0])
    let json: [String: Any] = [
      "asset": ["version": "2.0"],
      "scene": 0,
      "scenes": [["nodes": [0, 1, 2]]],
      "nodes": [
        ["name": "novice_near", "mesh": 0],
        ["name": "novice_far", "mesh": 0],
        ["name": "prop_far", "mesh": 0], // 无配对 prop_near，应默认显示
      ],
      "meshes": [["primitives": [["attributes": ["POSITION": 0]]]]],
      "buffers": [["byteLength": posData.count]],
      "bufferViews": [["buffer": 0, "byteOffset": 0, "byteLength": posData.count]],
      "accessors": [["bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3"]],
    ]
    let doc = try GLBModelLoader.parse(data: try MiniGLBBuilder.pack(json: json, bin: posData))
    XCTAssertEqual(doc.parts.map(\.name), ["novice_near", "novice_far", "prop_far"])
    XCTAssertEqual(doc.parts.map(\.defaultVisible), [true, false, true])

    let nearNode = try XCTUnwrap(doc.partNodes[doc.parts[0].id])
    let farNode = try XCTUnwrap(doc.partNodes[doc.parts[1].id])
    let soloFarNode = try XCTUnwrap(doc.partNodes[doc.parts[2].id])
    XCTAssertFalse(nearNode.isHidden)
    XCTAssertTrue(farNode.isHidden)
    XCTAssertFalse(soloFarNode.isHidden)
    // 默认可见 2 个三角形，总计 3 个三角形
    XCTAssertEqual(doc.stats.totalTriangleCount, 3)
    XCTAssertEqual(doc.stats.visibleTriangleCount, 2)
  }

  func testMetallicRoughnessChannelsAndMaterialExtensions() throws {
    // 金属度=蓝通道(200), 粗糙度=绿通道(100), 遮挡=红通道(50)
    let png = try MiniGLBBuilder.makePNG(r: 50, g: 100, b: 200)
    let src = try XCTUnwrap(CGImageSourceCreateWithData(png as CFData, nil))
    let cg = try XCTUnwrap(CGImageSourceCreateImageAtIndex(src, 0, nil))

    let metalCG = try XCTUnwrap(GLBModelLoader.extractSingleChannel(from: cg, channel: 2, factor: 0.5))
    let roughCG = try XCTUnwrap(GLBModelLoader.extractSingleChannel(from: cg, channel: 1, factor: 1.0))

    func firstGrayByte(_ img: CGImage) -> UInt8 {
      let data = img.dataProvider!.data! as Data
      return data[0]
    }
    XCTAssertEqual(Int(firstGrayByte(metalCG)), 100, accuracy: 2)
    XCTAssertEqual(Int(firstGrayByte(roughCG)), 100, accuracy: 2)

    // 验证 KHR_materials_unlit + KHR_texture_transform + doubleSided 完整解析
    var bin = MiniGLBBuilder.floatData([0, 0, 0,  1, 0, 0,  0, 1, 0])
    let uvOff = bin.count
    bin.append(MiniGLBBuilder.floatData([0, 0,  1, 0,  0, 1]))
    while bin.count % 4 != 0 { bin.append(0) }
    let imgOff = bin.count
    bin.append(png)

    let json: [String: Any] = [
      "asset": ["version": "2.0"],
      "extensionsUsed": ["KHR_materials_unlit", "KHR_texture_transform"],
      "extensionsRequired": ["KHR_materials_unlit", "KHR_texture_transform"],
      "scene": 0,
      "scenes": [["nodes": [0]]],
      "nodes": [["name": "quad", "mesh": 0]],
      "meshes": [["primitives": [["attributes": ["POSITION": 0, "TEXCOORD_0": 1], "material": 0]]]],
      "materials": [[
        "doubleSided": true,
        "alphaMode": "MASK",
        "alphaCutoff": 0.4,
        "extensions": ["KHR_materials_unlit": [:]],
        "pbrMetallicRoughness": [
          "baseColorFactor": [0.8, 0.6, 0.4, 1.0],
          "baseColorTexture": [
            "index": 0,
            "extensions": [
              "KHR_texture_transform": [
                "offset": [0.25, 0.5],
                "scale": [2.0, 3.0],
              ]
            ],
          ],
        ],
      ]],
      "textures": [["source": 0]],
      "images": [["bufferView": 2, "mimeType": "image/png"]],
      "buffers": [["byteLength": bin.count]],
      "bufferViews": [
        ["buffer": 0, "byteOffset": 0, "byteLength": 36],
        ["buffer": 0, "byteOffset": uvOff, "byteLength": 24],
        ["buffer": 0, "byteOffset": imgOff, "byteLength": png.count],
      ],
      "accessors": [
        ["bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3"],
        ["bufferView": 1, "componentType": 5126, "count": 3, "type": "VEC2"],
      ],
    ]
    let doc = try GLBModelLoader.parse(data: try MiniGLBBuilder.pack(json: json, bin: bin))
    let mat = try XCTUnwrap(doc.partNodes[doc.parts[0].id]?.childNodes.first?.geometry?.firstMaterial)
    XCTAssertEqual(mat.lightingModel, .constant)
    XCTAssertTrue(mat.isDoubleSided)
    XCTAssertEqual(Float(mat.diffuse.contentsTransform.m11), 2.0, accuracy: 1e-4)
    XCTAssertEqual(Float(mat.diffuse.contentsTransform.m22), 3.0, accuracy: 1e-4)
    XCTAssertEqual(Float(mat.diffuse.contentsTransform.m41), 0.25, accuracy: 1e-4)
    XCTAssertEqual(Float(mat.diffuse.contentsTransform.m42), 0.5, accuracy: 1e-4)
  }

  func testMeshQuantizationNormalizedShortNormals() throws {
    var bin = MiniGLBBuilder.floatData([0, 0, 0,  1, 0, 0,  0, 1, 0])
    let normOff = bin.count
    // KHR_mesh_quantization 常用 SHORT(5122) normalized=true 存法线 (0, 0, 32767) -> (0, 0, 1)
    let shortNormals: [Int16] = [0, 0, 32767,  0, 0, 32767,  0, 0, 32767]
    for s in shortNormals {
      var le = s.littleEndian
      withUnsafeBytes(of: &le) { bin.append(contentsOf: $0) }
    }
    let json: [String: Any] = [
      "asset": ["version": "2.0"],
      "extensionsUsed": ["KHR_mesh_quantization"],
      "extensionsRequired": ["KHR_mesh_quantization"],
      "scene": 0,
      "scenes": [["nodes": [0]]],
      "nodes": [["name": "quantized", "mesh": 0]],
      "meshes": [["primitives": [["attributes": ["POSITION": 0, "NORMAL": 1]]]]],
      "buffers": [["byteLength": bin.count]],
      "bufferViews": [
        ["buffer": 0, "byteOffset": 0, "byteLength": 36],
        ["buffer": 0, "byteOffset": normOff, "byteLength": shortNormals.count * 2],
      ],
      "accessors": [
        ["bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3"],
        ["bufferView": 1, "componentType": 5122, "normalized": true, "count": 3, "type": "VEC3"],
      ],
    ]
    let doc = try GLBModelLoader.parse(data: try MiniGLBBuilder.pack(json: json, bin: bin))
    let meshNode = try XCTUnwrap(doc.partNodes[doc.parts[0].id]?.childNodes.first)
    let normalSrc = try XCTUnwrap(meshNode.geometry?.sources(for: .normal).first)
    let floats: [Float] = normalSrc.data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    XCTAssertEqual(floats[2], 1.0, accuracy: 1e-4)
  }
}

// MARK: - 会话消息模型路径提取单测（绝对 / ~/ / 相对 / 不存在）

final class ModelMessageExtractionTests: XCTestCase {
  private var tmp: URL!
  private var homeTmp: URL!
  private var file: URL { tmp.appendingPathComponent("session.jsonl") }
  private var session: SessionRef { SessionRef(tool: "claude", id: "测试模型提取", file: file.path) }

  override func setUpWithError() throws {
    tmp = FileManager.default.temporaryDirectory.appendingPathComponent("haiyin-t209-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmp.appendingPathComponent("assets"), withIntermediateDirectories: true)
    homeTmp = URL(fileURLWithPath: NSHomeDirectory())
      .appendingPathComponent(".haiyin/tmp-t209-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: homeTmp, withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws {
    try? FileManager.default.removeItem(at: tmp)
    try? FileManager.default.removeItem(at: homeTmp)
  }

  private func line(_ object: [String: Any]) throws -> String {
    String(decoding: try JSONSerialization.data(withJSONObject: object, options: .withoutEscapingSlashes), as: UTF8.self) + "\n"
  }

  func testExtractAbsoluteTildeRelativeAndIgnoreMissing() throws {
    let absGLB = tmp.appendingPathComponent("hero.glb")
    let relBlend = tmp.appendingPathComponent("assets/hero.blend")
    let tildeGLB = homeTmp.appendingPathComponent("tilde_prop.glb")
    try Data("glb".utf8).write(to: absGLB)
    try Data("blend".utf8).write(to: relBlend)
    try Data("glb2".utf8).write(to: tildeGLB)

    let tildeRelPath = tildeGLB.path.replacingOccurrences(of: NSHomeDirectory(), with: "~")
    let missingPath = tmp.appendingPathComponent("does_not_exist.glb").path

    let userText = "请看绝对路径 \(absGLB.path) 和不存在的 \(missingPath)"
    let replyText = "已导出 `\(tildeRelPath)` 以及相对路径 assets/hero.blend 和不存在的 assets/ghost.blend"

    let jsonl = try line(["type": "user", "message": ["role": "user", "content": userText]])
      + line(["type": "assistant", "message": ["role": "assistant", "content": [["type": "text", "text": replyText]]]])
    try Data(jsonl.utf8).write(to: file)

    let items = try SessionReader.page(session, baseDir: tmp.path).items
    XCTAssertEqual(items.count, 2)
    XCTAssertEqual(items[0].models, [SessionPaths.normalize(absGLB.path)])
    XCTAssertEqual(items[1].models, [
      SessionPaths.normalize(tildeGLB.path),
      SessionPaths.normalize(relBlend.path),
    ])

    // PreviewTarget 只把 .glb 映射到 .model，.blend 不做右侧预览
    XCTAssertEqual(PreviewTarget.from(path: absGLB.path), .model(SessionPaths.normalize(absGLB.path)))
    XCTAssertEqual(PreviewTarget.from(path: "assets/hero.blend", baseDirs: [tmp.path]), nil)
    XCTAssertEqual(PreviewTarget.from(url: URL(fileURLWithPath: absGLB.path)), .model(SessionPaths.normalize(absGLB.path)))
  }
}
