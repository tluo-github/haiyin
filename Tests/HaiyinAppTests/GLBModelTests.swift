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

  /// 生成单色 2x2 非预乘 RGBA PNG（用于验证贴图与通道提取，保留 alpha=0 时的原始 RGB）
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
      bitmapFormat: .alphaNonpremultiplied,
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

  // MARK: - 退回修复单测（第 2、3、4、5、6、7、8 条）

  /// 第 2 条：2^63（9223372036854775808）转 Int 不能崩溃，应安全返回 nil / 报错
  func testSafeIntRejectsOverflow2Pow63() throws {
    let twoPow63: Double = 9223372036854775808.0
    XCTAssertNil(GLBModelLoader.safeInt(NSNumber(value: twoPow63)))
    XCTAssertNil(GLBModelLoader.safeInt(twoPow63))
    XCTAssertNil(GLBModelLoader.safeInt(NSNumber(value: true)))
    XCTAssertEqual(GLBModelLoader.safeInt(NSNumber(value: 42)), 42)

    // 端到端塞入 JSON 的 byteOffset 字段，不能崩溃
    let bin = MiniGLBBuilder.floatData([0, 0, 0,  1, 0, 0,  0, 1, 0])
    let jsonStr = """
    {"asset":{"version":"2.0"},"scene":0,"scenes":[{"nodes":[0]}],"nodes":[{"mesh":0}],
     "meshes":[{"primitives":[{"attributes":{"POSITION":0}}]}],
     "buffers":[{"byteLength":36}],
     "bufferViews":[{"buffer":0,"byteOffset":9223372036854775808,"byteLength":36}],
     "accessors":[{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3"}]}
    """
    let jsonObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(jsonStr.utf8)) as? [String: Any])
    let data = try MiniGLBBuilder.pack(json: jsonObj, bin: bin)
    // byteOffset 解析为 nil 落回 0，再测 byteLength 为 2^63 时必报 invalidData 不崩
    _ = try GLBModelLoader.parse(data: data)

    let badLenStr = """
    {"asset":{"version":"2.0"},"scene":0,"scenes":[{"nodes":[0]}],"nodes":[{"mesh":0}],
     "meshes":[{"primitives":[{"attributes":{"POSITION":0}}]}],
     "buffers":[{"byteLength":36}],
     "bufferViews":[{"buffer":0,"byteOffset":0,"byteLength":9223372036854775808}],
     "accessors":[{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3"}]}
    """
    let badLenObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(badLenStr.utf8)) as? [String: Any])
    XCTAssertThrowsError(try GLBModelLoader.parse(data: try MiniGLBBuilder.pack(json: badLenObj, bin: bin))) { err in
      guard case GLBLoadError.invalidData = err else {
        return XCTFail("期望 invalidData，实际 \(err)")
      }
    }
  }

  /// 第 3 条：count == 0 时也必须检查 accessor.byteOffset <= bufferView.byteLength，防止相加溢出崩溃
  func testZeroCountAccessorOutOfBoundsOffsetFails() throws {
    let bin = MiniGLBBuilder.floatData([0, 0, 0,  1, 0, 0,  0, 1, 0])
    let json: [String: Any] = [
      "asset": ["version": "2.0"],
      "scene": 0,
      "scenes": [["nodes": [0]]],
      "nodes": [["mesh": 0]],
      "meshes": [["primitives": [["attributes": ["POSITION": 0]]]]],
      "buffers": [["byteLength": bin.count]],
      "bufferViews": [["buffer": 0, "byteOffset": 12, "byteLength": 24]],
      "accessors": [[
        "bufferView": 0,
        "byteOffset": Int.max - 4,
        "componentType": 5126,
        "count": 0,
        "type": "VEC3",
      ]],
    ]
    XCTAssertThrowsError(try GLBModelLoader.parse(data: try MiniGLBBuilder.pack(json: json, bin: bin))) { err in
      guard case GLBLoadError.outOfBounds = err else {
        return XCTFail("期望 outOfBounds，实际 \(err)")
      }
    }
  }

  /// 第 4 条：同一节点被多个父节点引用（DAG 钻石结构）必须报 invalidData，避免指数级展开卡死
  func testSharedNodeMultiParentDAGRejected() throws {
    let bin = MiniGLBBuilder.floatData([0, 0, 0,  1, 0, 0,  0, 1, 0])
    // root -> [left, right]，且 left 和 right 都引用 sharedLeaf (node 3)
    let json: [String: Any] = [
      "asset": ["version": "2.0"],
      "scene": 0,
      "scenes": [["nodes": [0]]],
      "nodes": [
        ["name": "root", "children": [1, 2]],
        ["name": "left", "children": [3]],
        ["name": "right", "children": [3]],
        ["name": "sharedLeaf", "mesh": 0],
      ],
      "meshes": [["primitives": [["attributes": ["POSITION": 0]]]]],
      "buffers": [["byteLength": bin.count]],
      "bufferViews": [["buffer": 0, "byteOffset": 0, "byteLength": bin.count]],
      "accessors": [["bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3"]],
    ]
    XCTAssertThrowsError(try GLBModelLoader.parse(data: try MiniGLBBuilder.pack(json: json, bin: bin))) { err in
      guard case GLBLoadError.invalidData = err else {
        return XCTFail("期望 invalidData，实际 \(err)")
      }
    }
  }

  /// 第 5 条：纯逻辑重试策略——不支持扩展不重试；其他失败同签名最多重试 3 次，签名变化才重读
  func testRetryPolicyUnsupportedAndMaxThreeRetries() {
    let sig1 = GLBFileSignature(path: "/tmp/a.glb", mtimeMs: 1000, fileSize: 512)
    let sig2 = GLBFileSignature(path: "/tmp/a.glb", mtimeMs: 2000, fileSize: 1024)

    // 1. 不支持的扩展（如 Draco）：0 次重试，签名不变一直返回 false；签名变化后立刻返回 true
    var dracoPolicy = GLBLoadRetryPolicy()
    XCTAssertFalse(dracoPolicy.recordFailure(signature: sig1, isUnsupportedExtension: true))
    XCTAssertFalse(dracoPolicy.shouldAttemptLoad(currentSignature: sig1))
    XCTAssertTrue(dracoPolicy.shouldAttemptLoad(currentSignature: sig2))

    // 2. 其他失败：首次失败后允许重试 3 次（第 1/2/3 次失败返回 true，第 4 次失败即第 3 次重试失败后返回 false）
    var normalPolicy = GLBLoadRetryPolicy()
    XCTAssertTrue(normalPolicy.recordFailure(signature: sig1, isUnsupportedExtension: false))   // 首次失败 -> 允许重试 1
    XCTAssertTrue(normalPolicy.shouldAttemptLoad(currentSignature: sig1))
    XCTAssertTrue(normalPolicy.recordFailure(signature: sig1, isUnsupportedExtension: false))   // 重试 1 失败 -> 允许重试 2
    XCTAssertTrue(normalPolicy.shouldAttemptLoad(currentSignature: sig1))
    XCTAssertTrue(normalPolicy.recordFailure(signature: sig1, isUnsupportedExtension: false))   // 重试 2 失败 -> 允许重试 3
    XCTAssertTrue(normalPolicy.shouldAttemptLoad(currentSignature: sig1))
    XCTAssertFalse(normalPolicy.recordFailure(signature: sig1, isUnsupportedExtension: false))  // 重试 3 失败 -> 停止
    XCTAssertFalse(normalPolicy.shouldAttemptLoad(currentSignature: sig1))

    // 文件签名变了才允许重新读
    XCTAssertTrue(normalPolicy.shouldAttemptLoad(currentSignature: sig2))
    // 新签名下恢复 3 次配额，成功后归零
    XCTAssertTrue(normalPolicy.recordFailure(signature: sig2, isUnsupportedExtension: false))
    normalPolicy.recordSuccess(signature: sig2)
    XCTAssertFalse(normalPolicy.shouldAttemptLoad(currentSignature: sig2))
  }

  // MARK: - 离屏像素渲染辅助（供第 6、7、8 条使用）

  private func makeQuadGLB(material: [String: Any], pngData: Data? = nil) throws -> Data {
    // 覆盖 Z=0 平面 [-1, 1] x [-1, 1] 的双三角形正方形
    var bin = MiniGLBBuilder.floatData([
      -1, -1, 0,   1, -1, 0,   1, 1, 0,
      -1, -1, 0,   1,  1, 0,  -1, 1, 0,
    ])
    let uvOff = bin.count
    bin.append(MiniGLBBuilder.floatData([
      0, 0,  1, 0,  1, 1,
      0, 0,  1, 1,  0, 1,
    ]))
    var views: [[String: Any]] = [
      ["buffer": 0, "byteOffset": 0, "byteLength": 72],
      ["buffer": 0, "byteOffset": uvOff, "byteLength": 48],
    ]
    var json: [String: Any] = [
      "asset": ["version": "2.0"],
      "extensionsUsed": ["KHR_materials_unlit"],
      "scene": 0,
      "scenes": [["nodes": [0]]],
      "nodes": [["name": "quad", "mesh": 0]],
      "meshes": [["primitives": [[
        "attributes": ["POSITION": 0, "TEXCOORD_0": 1],
        "material": 0,
      ]]]],
      "materials": [material],
      "accessors": [
        ["bufferView": 0, "componentType": 5126, "count": 6, "type": "VEC3"],
        ["bufferView": 1, "componentType": 5126, "count": 6, "type": "VEC2"],
      ],
    ]
    if let png = pngData {
      while bin.count % 4 != 0 { bin.append(0) }
      let imgOff = bin.count
      bin.append(png)
      views.append(["buffer": 0, "byteOffset": imgOff, "byteLength": png.count])
      json["textures"] = [["source": 0]]
      json["images"] = [["bufferView": 2, "mimeType": "image/png"]]
    }
    json["buffers"] = [["byteLength": bin.count]]
    json["bufferViews"] = views
    return try MiniGLBBuilder.pack(json: json, bin: bin)
  }

  private func renderCenterPixel(
    glbData: Data,
    background: NSColor,
    withAmbientLight: Bool = false
  ) throws -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
    let doc = try GLBModelLoader.parse(data: glbData)
    let scene = SCNScene()
    scene.background.contents = background
    scene.rootNode.addChildNode(doc.rootNode)
    if withAmbientLight {
      let l = SCNNode()
      l.light = SCNLight()
      l.light?.type = .ambient
      l.light?.intensity = 1000
      scene.rootNode.addChildNode(l)
    }
    let cam = SCNNode()
    cam.camera = SCNCamera()
    cam.camera?.usesOrthographicProjection = true
    cam.camera?.orthographicScale = 0.5
    cam.position = SCNVector3(0, 0, 2)
    cam.look(at: SCNVector3(0, 0, 0))
    scene.rootNode.addChildNode(cam)

    let renderer = SCNRenderer(device: MTLCreateSystemDefaultDevice(), options: nil)
    renderer.scene = scene
    renderer.pointOfView = cam
    let img = renderer.snapshot(atTime: 0, with: CGSize(width: 64, height: 64), antialiasingMode: .none)
    return try samplePixel(of: img, x: 32, y: 32)
  }

  private func samplePixel(of image: NSImage, x: Int, y: Int) throws -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
    var rect = CGRect(origin: .zero, size: image.size)
    let cg = try XCTUnwrap(image.cgImage(forProposedRect: &rect, context: nil, hints: nil))
    let w = cg.width
    let h = cg.height
    var rgba = [UInt8](repeating: 0, count: w * h * 4)
    let cs = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
    let ctx = try XCTUnwrap(CGContext(
      data: &rgba,
      width: w,
      height: h,
      bitsPerComponent: 8,
      bytesPerRow: w * 4,
      space: cs,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    ))
    ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
    let px = min(max(0, x), w - 1)
    let py = min(max(0, y), h - 1)
    let idx = (py * w + px) * 4
    return (rgba[idx], rgba[idx + 1], rgba[idx + 2], rgba[idx + 3])
  }

  /// 计算两张同尺寸图像的平均每像素 RGB 绝对差（0 = 完全相同）
  private func meanRGBDiff(_ a: NSImage, _ b: NSImage) throws -> Double {
    var ra = CGRect(origin: .zero, size: a.size)
    var rb = CGRect(origin: .zero, size: b.size)
    let cga = try XCTUnwrap(a.cgImage(forProposedRect: &ra, context: nil, hints: nil))
    let cgb = try XCTUnwrap(b.cgImage(forProposedRect: &rb, context: nil, hints: nil))
    let w = min(cga.width, cgb.width)
    let h = min(cga.height, cgb.height)
    let cs = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
    func bytes(_ cg: CGImage) throws -> [UInt8] {
      var buf = [UInt8](repeating: 0, count: w * h * 4)
      let ctx = try XCTUnwrap(CGContext(
        data: &buf, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
      ))
      ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
      return buf
    }
    let ba = try bytes(cga)
    let bb = try bytes(cgb)
    var sum = 0.0
    for i in 0..<(w * h) {
      let o = i * 4
      sum += abs(Double(ba[o]) - Double(bb[o]))
        + abs(Double(ba[o + 1]) - Double(bb[o + 1]))
        + abs(Double(ba[o + 2]) - Double(bb[o + 2]))
    }
    return sum / Double(w * h * 3)
  }

  /// 第 6 条：alphaMode=BLEND 且无贴图时，透明度只生效一次（0.5 不会平方变成 0.25）
  func testAlphaModeBlendWithoutTextureAppliesAlphaOnce() throws {
    let black = NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
    let blend05 = try makeQuadGLB(material: [
      "alphaMode": "BLEND",
      "extensions": ["KHR_materials_unlit": [:]],
      "pbrMetallicRoughness": ["baseColorFactor": [1.0, 0.0, 0.0, 0.5]],
    ])
    // 对比：带贴图（纯白 alpha=1）乘 baseColorFactor=[1,0,0,0.5] 的标准单次混合结果
    let whitePNG = try MiniGLBBuilder.makePNG(r: 255, g: 255, b: 255, a: 255)
    let blendTex05 = try makeQuadGLB(material: [
      "alphaMode": "BLEND",
      "extensions": ["KHR_materials_unlit": [:]],
      "pbrMetallicRoughness": [
        "baseColorFactor": [1.0, 0.0, 0.0, 0.5],
        "baseColorTexture": ["index": 0],
      ],
    ], pngData: whitePNG)
    // 对比：真正的 0.25 透明度
    let blend025 = try makeQuadGLB(material: [
      "alphaMode": "BLEND",
      "extensions": ["KHR_materials_unlit": [:]],
      "pbrMetallicRoughness": ["baseColorFactor": [1.0, 0.0, 0.0, 0.25]],
    ])

    let px05 = try renderCenterPixel(glbData: blend05, background: black)
    let pxTex05 = try renderCenterPixel(glbData: blendTex05, background: black)
    let px025 = try renderCenterPixel(glbData: blend025, background: black)

    // 无贴图 0.5 与标准贴图 0.5 的红色分量应几乎一致，且显著高于 0.25
    XCTAssertEqual(Int(px05.r), Int(pxTex05.r), accuracy: 6)
    XCTAssertGreaterThan(Int(px05.r) - Int(px025.r), 35, "0.5 透明度不应退化成 0.25：px05=\(px05) px025=\(px025)")
  }

  /// 第 7 条：OPAQUE 材质的贴图带透明通道（alpha=0）时，必须忽略透明度，不能透出背景
  func testAlphaModeOpaqueIgnoresTextureAlpha() throws {
    let blue = NSColor(srgbRed: 0, green: 0, blue: 1, alpha: 1)
    let transparentRedPNG = try MiniGLBBuilder.makePNG(r: 255, g: 0, b: 0, a: 0)
    let opaqueQuad = try makeQuadGLB(material: [
      "alphaMode": "OPAQUE",
      "extensions": ["KHR_materials_unlit": [:]],
      "pbrMetallicRoughness": [
        "baseColorTexture": ["index": 0],
      ],
    ], pngData: transparentRedPNG)

    let px = try renderCenterPixel(glbData: opaqueQuad, background: blue)
    XCTAssertGreaterThan(px.r, 220, "OPAQUE 材质应显示红色贴图，实际像素 \(px)")
    XCTAssertLessThan(px.b, 30, "OPAQUE 材质不应透出蓝色背景，实际像素 \(px)")
  }

  /// 第 8 条：有 emissiveTexture 但未写 emissiveFactor 时不发光；系数三通道不同时按通道分别相乘
  func testEmissiveTextureDefaultZeroAndPerChannelFactor() throws {
    let black = NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
    let whitePNG = try MiniGLBBuilder.makePNG(r: 255, g: 255, b: 255, a: 255)

    // 1. 有 emissiveTexture 但缺省 emissiveFactor（默认 [0,0,0]）：黑底无光下应全黑不发光
    let zeroEmissive = try makeQuadGLB(material: [
      "pbrMetallicRoughness": ["baseColorFactor": [0.0, 0.0, 0.0, 1.0]],
      "emissiveTexture": ["index": 0],
    ], pngData: whitePNG)
    let pxZero = try renderCenterPixel(glbData: zeroEmissive, background: black, withAmbientLight: false)
    XCTAssertLessThan(pxZero.r, 8, "未写 emissiveFactor 时不应发光：\(pxZero)")
    XCTAssertLessThan(pxZero.g, 8, "未写 emissiveFactor 时不应发光：\(pxZero)")
    XCTAssertLessThan(pxZero.b, 8, "未写 emissiveFactor 时不应发光：\(pxZero)")

    // 2. 有 emissiveTexture 且三通道系数不同 [1.0, 0.25, 0.0]：R 亮、G 居中、B 为 0
    let coloredEmissive = try makeQuadGLB(material: [
      "pbrMetallicRoughness": ["baseColorFactor": [0.0, 0.0, 0.0, 1.0]],
      "emissiveFactor": [1.0, 0.25, 0.0],
      "emissiveTexture": ["index": 0],
    ], pngData: whitePNG)
    let pxColor = try renderCenterPixel(glbData: coloredEmissive, background: black, withAmbientLight: false)
    XCTAssertGreaterThan(pxColor.r, 220, "R 通道系数 1.0 应全亮：\(pxColor)")
    XCTAssertGreaterThan(pxColor.g, 60, "G 通道系数 0.25 应有中等亮度：\(pxColor)")
    XCTAssertLessThan(pxColor.g, 195, "G 通道不应被 R 最大值拉成全亮：\(pxColor)")
    XCTAssertLessThan(pxColor.b, 10, "B 通道系数 0.0 应为 0：\(pxColor)")
  }

  // MARK: - 进程内交互、部件开关与热刷新核实（不碰站长鼠标）

  /// 构造一个四面异色的三维棱锥，方便旋转/缩放后肉眼和像素级明显区分
  private func makeColoredPyramidGLB() throws -> Data {
    // 4 个三角形（12 顶点无共享，每个面不同纯色）
    let positions: [Float] = [
      // 前面 (+Z 侧): 红
       0,  1,  0,  -1, -1,  1,   1, -1,  1,
      // 右面 (+X 侧): 绿
       0,  1,  0,   1, -1,  1,   1, -1, -1,
      // 后面 (-Z 侧): 蓝
       0,  1,  0,   1, -1, -1,  -1, -1, -1,
      // 左面 (-X 侧): 黄
       0,  1,  0,  -1, -1, -1,  -1, -1,  1,
    ]
    let colors: [Float] = [
      1, 0, 0,  1, 0, 0,  1, 0, 0,
      0, 1, 0,  0, 1, 0,  0, 1, 0,
      0, 0, 1,  0, 0, 1,  0, 0, 1,
      1, 1, 0,  1, 1, 0,  1, 1, 0,
    ]
    var bin = MiniGLBBuilder.floatData(positions)
    let colOff = bin.count
    bin.append(MiniGLBBuilder.floatData(colors))
    let json: [String: Any] = [
      "asset": ["version": "2.0"],
      "scene": 0,
      "scenes": [["nodes": [0]]],
      "nodes": [["name": "pyramid", "mesh": 0]],
      "meshes": [["primitives": [[
        "attributes": ["POSITION": 0, "COLOR_0": 1],
        "material": 0,
      ]]]],
      "materials": [["doubleSided": true, "pbrMetallicRoughness": ["metallicFactor": 0, "roughnessFactor": 0.9]]],
      "buffers": [["byteLength": bin.count]],
      "bufferViews": [
        ["buffer": 0, "byteOffset": 0, "byteLength": positions.count * 4],
        ["buffer": 0, "byteOffset": colOff, "byteLength": colors.count * 4],
      ],
      "accessors": [
        ["bufferView": 0, "componentType": 5126, "count": 12, "type": "VEC3"],
        ["bufferView": 1, "componentType": 5126, "count": 12, "type": "VEC3"],
      ],
    ]
    return try MiniGLBBuilder.pack(json: json, bin: bin)
  }

  /// 核实 1：进程内派发拖动、滚轮、双击复位 NSEvent -> 相机参数改变且画面真实重绘
  @MainActor
  func testInteractiveEventsUpdateCameraAndRedrawPixels() throws {
    let doc = try GLBModelLoader.parse(data: try makeColoredPyramidGLB())
    let (scene, camNode) = GLBSceneStage.makeScene(modelRoot: doc.rootNode, isDark: false)
    let defaultOrbit = OrbitCameraState.initial(boundsMin: doc.defaultBoundsMin, boundsMax: doc.defaultBoundsMax)
    defaultOrbit.apply(to: camNode)

    let win = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 240, height: 240),
      styleMask: [.borderless],
      backing: .buffered,
      defer: false
    )
    let view = GLBInteractiveSCNView(frame: NSRect(x: 0, y: 0, width: 240, height: 240), options: nil)
    view.rendersContinuously = false
    view.isPlaying = false
    view.allowsCameraControl = false
    view.scene = scene
    view.pointOfView = camNode
    view.cameraNode = camNode
    view.orbitState = defaultOrbit
    view.defaultOrbitState = defaultOrbit
    view.onResetOrbit = {
      SCNTransaction.begin()
      SCNTransaction.animationDuration = 0
      view.orbitState = defaultOrbit
      defaultOrbit.apply(to: camNode)
      SCNTransaction.commit()
      view.needsDisplay = true
    }
    win.contentView = view
    win.layoutIfNeeded()

    let imgInitial = view.snapshot()

    // 1. 拖动旋转（在进程内构造 NSEvent，不动系统鼠标）
    let down = try XCTUnwrap(NSEvent.mouseEvent(
      with: .leftMouseDown, location: NSPoint(x: 100, y: 100), modifierFlags: [],
      timestamp: 1, windowNumber: win.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
    ))
    let drag = try XCTUnwrap(NSEvent.mouseEvent(
      with: .leftMouseDragged, location: NSPoint(x: 220, y: 150), modifierFlags: [],
      timestamp: 1.1, windowNumber: win.windowNumber, context: nil, eventNumber: 2, clickCount: 1, pressure: 1
    ))
    let up = try XCTUnwrap(NSEvent.mouseEvent(
      with: .leftMouseUp, location: NSPoint(x: 220, y: 150), modifierFlags: [],
      timestamp: 1.2, windowNumber: win.windowNumber, context: nil, eventNumber: 3, clickCount: 1, pressure: 0
    ))
    view.needsDisplay = false
    view.mouseDown(with: down)
    view.mouseDragged(with: drag)
    view.mouseUp(with: up)

    XCTAssertTrue(view.needsDisplay, "拖动后视图应标记重绘")
    XCTAssertNotEqual(view.orbitState.yaw, defaultOrbit.yaw)
    XCTAssertNotEqual(view.orbitState.pitch, defaultOrbit.pitch)
    let imgAfterDrag = view.snapshot()
    XCTAssertGreaterThan(try meanRGBDiff(imgInitial, imgAfterDrag), 3.0, "拖动旋转后画面像素应真实变化")

    // 2. 滚轮缩放
    let distBeforeScroll = view.orbitState.distance
    let cgScroll = try XCTUnwrap(CGEvent(
      scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 180, wheel2: 0, wheel3: 0
    ))
    let scrollEvent = try XCTUnwrap(NSEvent(cgEvent: cgScroll))
    view.needsDisplay = false
    view.scrollWheel(with: scrollEvent)

    XCTAssertTrue(view.needsDisplay, "滚轮缩放后视图应标记重绘")
    XCTAssertLessThan(view.orbitState.distance, distBeforeScroll)
    let imgAfterZoom = view.snapshot()
    XCTAssertGreaterThan(try meanRGBDiff(imgAfterDrag, imgAfterZoom), 2.0, "滚轮缩放后画面像素应真实变化")

    // 3. 双击复位
    let dblClick = try XCTUnwrap(NSEvent.mouseEvent(
      with: .leftMouseDown, location: NSPoint(x: 120, y: 120), modifierFlags: [],
      timestamp: 2.0, windowNumber: win.windowNumber, context: nil, eventNumber: 4, clickCount: 2, pressure: 1
    ))
    view.needsDisplay = false
    view.mouseDown(with: dblClick)

    XCTAssertTrue(view.needsDisplay, "双击复位后视图应标记重绘")
    XCTAssertEqual(view.orbitState, defaultOrbit)
    let imgAfterReset = view.snapshot()
    XCTAssertLessThan(try meanRGBDiff(imgInitial, imgAfterReset), 1.5, "双击复位后画面应恢复初始视角")

    view.scene = nil
    view.pointOfView = nil
  }

  /// 核实 2：点部件开关后画面真实变化
  @MainActor
  func testPartToggleChangesRenderedPixels() async throws {
    let p1 = MiniGLBBuilder.floatData([-1, -1, 0,  0, -1, 0,  -0.5, 1, 0])
    let p2 = MiniGLBBuilder.floatData([ 0, -1, 0,  1, -1, 0,   0.5, 1, 0])
    var bin = p1
    let off2 = bin.count
    bin.append(p2)
    let json: [String: Any] = [
      "asset": ["version": "2.0"],
      "scene": 0,
      "scenes": [["nodes": [0, 1]]],
      "nodes": [
        ["name": "left_part", "mesh": 0],
        ["name": "right_part", "mesh": 1],
      ],
      "meshes": [
        ["primitives": [["attributes": ["POSITION": 0], "material": 0]]],
        ["primitives": [["attributes": ["POSITION": 1], "material": 1]]],
      ],
      "materials": [
        ["doubleSided": true, "extensions": ["KHR_materials_unlit": [:]], "pbrMetallicRoughness": ["baseColorFactor": [1, 0, 0, 1]]],
        ["doubleSided": true, "extensions": ["KHR_materials_unlit": [:]], "pbrMetallicRoughness": ["baseColorFactor": [0, 0, 1, 1]]],
      ],
      "buffers": [["byteLength": bin.count]],
      "bufferViews": [
        ["buffer": 0, "byteOffset": 0, "byteLength": p1.count],
        ["buffer": 0, "byteOffset": off2, "byteLength": p2.count],
      ],
      "accessors": [
        ["bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3"],
        ["bufferView": 1, "componentType": 5126, "count": 3, "type": "VEC3"],
      ],
    ]
    let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("haiyin-part-toggle-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }
    let path = tmpDir.appendingPathComponent("two_parts.glb").path
    try MiniGLBBuilder.pack(json: json, bin: bin).write(to: URL(fileURLWithPath: path))

    let controller = ModelPreviewController()
    await controller.performLoad(path: path, signature: GLBFileSignature.read(path: path), isReload: false)
    let doc = try XCTUnwrap(controller.document)
    let orbit = try XCTUnwrap(controller.orbitState)

    let (scene, camNode) = GLBSceneStage.makeScene(modelRoot: doc.rootNode, isDark: false)
    orbit.apply(to: camNode)
    let view = GLBInteractiveSCNView(frame: NSRect(x: 0, y: 0, width: 200, height: 200), options: nil)
    view.rendersContinuously = false
    view.scene = scene
    view.pointOfView = camNode

    let imgBothVisible = view.snapshot()
    controller.togglePart(doc.parts[0].id) // 隐藏红色左部件
    let imgAfterToggle = view.snapshot()

    XCTAssertGreaterThan(try meanRGBDiff(imgBothVisible, imgAfterToggle), 3.0, "切换部件开关后渲染画面应真实变化")
    view.scene = nil
    view.pointOfView = nil
  }

  /// 核实 3：模型写入临时目录 -> 截断写一半保帧不崩 -> 写回完整另一模型自动刷新且视角不变
  @MainActor
  func testHotReloadTruncationPreservesFrameAndOrbit() async throws {
    let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("haiyin-hotreload-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    let liveURL = tmpDir.appendingPathComponent("live.glb")
    let initialData = try makeColoredPyramidGLB()
    try initialData.write(to: liveURL)

    let controller = ModelPreviewController()
    let loopTask = Task {
      await controller.runLoop(path: liveURL.path, pollIntervalMs: 80, retryIntervalMs: 80)
    }
    defer { loopTask.cancel() }

    // 1. 等待首次加载成功
    for _ in 0..<50 {
      if controller.document != nil { break }
      try await Task.sleep(for: .milliseconds(50))
    }
    let firstDoc = try XCTUnwrap(controller.document, "首次加载模型失败")
    let firstVersion = controller.sceneVersion
    XCTAssertEqual(firstDoc.parts.map(\.name), ["pyramid"])

    // 2. 调整用户视角（模拟拖动+缩放后的自定义相机）
    var customOrbit = try XCTUnwrap(controller.orbitState)
    customOrbit.yaw += 1.05
    customOrbit.pitch -= 0.25
    customOrbit.distance *= 0.72
    controller.orbitState = customOrbit

    // 拍下初始模型在自定义视角下的画面
    let view = GLBInteractiveSCNView(frame: NSRect(x: 0, y: 0, width: 200, height: 200), options: nil)
    view.rendersContinuously = false
    let (scene1, cam1) = GLBSceneStage.makeScene(modelRoot: firstDoc.rootNode, isDark: false)
    customOrbit.apply(to: cam1)
    view.scene = scene1
    view.pointOfView = cam1
    let imgBeforeReload = view.snapshot()

    // 3. 截断写一半：写入前一半字节并推进修改时间
    try initialData.prefix(initialData.count / 2).write(to: liveURL)
    try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(2)], ofItemAtPath: liveURL.path)

    // 等待超过 3 次重试周期，验证不崩溃、仍保留上一次模型且不覆盖成错误页、视角未变
    try await Task.sleep(for: .milliseconds(450))
    XCTAssertNotNil(controller.document, "文件写一半时必须保留上一次画面")
    XCTAssertEqual(controller.sceneVersion, firstVersion, "坏文件不应替换场景")
    XCTAssertEqual(controller.orbitState, customOrbit, "坏文件不应重置相机视角")
    XCTAssertFalse(controller.retryPolicy.retryPending, "同一坏签名超过 3 次重试后应停止空转")

    // 4. 写回完整的另一个模型（鲜绿无光照大正方形），推进修改时间
    let replacementData = try makeQuadGLB(material: [
      "doubleSided": true,
      "extensions": ["KHR_materials_unlit": [:]],
      "pbrMetallicRoughness": ["baseColorFactor": [0.0, 1.0, 0.0, 1.0]],
    ])
    try replacementData.write(to: liveURL)
    try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(4)], ofItemAtPath: liveURL.path)

    // 等待自动刷新完成
    for _ in 0..<50 {
      if controller.sceneVersion > firstVersion { break }
      try await Task.sleep(for: .milliseconds(50))
    }
    XCTAssertGreaterThan(controller.sceneVersion, firstVersion, "写回完整新模型后应自动刷新")
    let reloadedDoc = try XCTUnwrap(controller.document)
    XCTAssertEqual(reloadedDoc.parts.map(\.name), ["quad"])
    XCTAssertEqual(controller.orbitState, customOrbit, "热刷新后必须保持用户当前视角不变")

    // 用保持不变的 customOrbit 渲染新模型，确认画面已实际切换
    let (scene2, cam2) = GLBSceneStage.makeScene(modelRoot: reloadedDoc.rootNode, isDark: false)
    customOrbit.apply(to: cam2)
    view.scene = scene2
    view.pointOfView = cam2
    let imgAfterReload = view.snapshot()
    XCTAssertGreaterThan(try meanRGBDiff(imgBeforeReload, imgAfterReload), 2.0, "热刷新后渲染画面应更新为新模型")

    view.scene = nil
    view.pointOfView = nil
  }

  /// 核实 4：多 GLB 弹窗请求定位与切换模型后视角重置
  @MainActor
  func testModelViewerRequestMultiModelSwitchResetsOrbit() async throws {
    let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("haiyin-multi-glb-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    let m1 = tmpDir.appendingPathComponent("one.glb").path
    let m2 = tmpDir.appendingPathComponent("two.glb").path
    try makeColoredPyramidGLB().write(to: URL(fileURLWithPath: m1))
    try makeQuadGLB(material: ["pbrMetallicRoughness": ["baseColorFactor": [0, 1, 0, 1]]]).write(to: URL(fileURLWithPath: m2))

    let req = ModelViewerRequest.open(m2, in: [m1, m2])
    XCTAssertEqual(req.paths, [m1, m2])
    XCTAssertEqual(req.index, 1)

    let solo = ModelViewerRequest.open(m1, in: [m2])
    XCTAssertEqual(solo.paths, [m1])
    XCTAssertEqual(solo.index, 0)

    // 先加载模型 1 并转动视角，再切换到模型 2（非 reload），视角应重置为模型 2 的默认视角
    let controller = ModelPreviewController()
    await controller.performLoad(path: m1, signature: GLBFileSignature.read(path: m1), isReload: false)
    var rotated = try XCTUnwrap(controller.orbitState)
    rotated.yaw += 1.4
    rotated.pitch -= 0.4
    controller.orbitState = rotated

    await controller.performLoad(path: m2, signature: GLBFileSignature.read(path: m2), isReload: false)
    let resetOrbit = try XCTUnwrap(controller.orbitState)
    XCTAssertEqual(resetOrbit.yaw, OrbitCameraState.defaultYaw, accuracy: 1e-4, "切换模型后水平视角应重置")
    XCTAssertEqual(resetOrbit.pitch, OrbitCameraState.defaultPitch, accuracy: 1e-4, "切换模型后俯仰角应重置")
    XCTAssertEqual(controller.document?.parts.map(\.name), ["quad"])
  }

  /// 核实 5：反复开关模型弹窗 5 次不崩，且每次关掉后场景与节点内存真正释放
  @MainActor
  func testRepeatedPopupOpenCloseFiveTimesReleasesScene() async throws {
    let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("haiyin-popup-cycle-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    let path = tmpDir.appendingPathComponent("cycle.glb").path
    try makeColoredPyramidGLB().write(to: URL(fileURLWithPath: path))

    for round in 1...5 {
      weak var weakScene: SCNScene?
      weak var weakRootNode: SCNNode?

      do {
        let controller = ModelPreviewController()
        await controller.performLoad(path: path, signature: GLBFileSignature.read(path: path), isReload: false)
        let doc = try XCTUnwrap(controller.document, "第 \(round) 次打开弹窗加载失败")
        let orbit = try XCTUnwrap(controller.orbitState)

        autoreleasepool {
          let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 220, height: 220),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
          )
          let view = GLBInteractiveSCNView(frame: NSRect(x: 0, y: 0, width: 220, height: 220), options: nil)
          view.rendersContinuously = false
          view.isPlaying = false
          let (scene, camNode) = GLBSceneStage.makeScene(modelRoot: doc.rootNode, isDark: round % 2 == 0)
          orbit.apply(to: camNode)
          view.scene = scene
          view.pointOfView = camNode
          win.contentView = view
          win.layoutIfNeeded()
          _ = view.snapshot()

          weakScene = scene
          weakRootNode = doc.rootNode

          // 模拟关闭弹窗：onDisappear 释放控制器 + dismantleNSView 断开 SCNView 引用
          view.onOrbitChange = nil
          view.onResetOrbit = nil
          view.pointOfView = nil
          view.scene = nil
          win.contentView = nil
        }
        controller.releaseScene()
      }

      // 给 autorelease 池与主线程一拍回收 SCNScene
      try await Task.sleep(for: .milliseconds(20))
      XCTAssertNil(weakRootNode, "第 \(round) 次关闭弹窗后 GLB 根节点应被释放")
      XCTAssertNil(weakScene, "第 \(round) 次关闭弹窗后 SCNScene 应被释放")
    }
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

    // PreviewTarget 只把 .glb 映射到 .model，.blend 不做内置弹窗预览
    XCTAssertEqual(PreviewTarget.from(path: absGLB.path), .model(SessionPaths.normalize(absGLB.path)))
    XCTAssertEqual(PreviewTarget.from(path: "assets/hero.blend", baseDirs: [tmp.path]), nil)
    XCTAssertEqual(PreviewTarget.from(url: URL(fileURLWithPath: absGLB.path)), .model(SessionPaths.normalize(absGLB.path)))
  }
}
