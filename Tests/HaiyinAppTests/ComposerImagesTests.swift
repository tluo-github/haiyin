import AppKit
@testable import HaiyinApp
import XCTest

final class ComposerImagesTests: XCTestCase {
  private var tmp: String!

  override func setUpWithError() throws {
    tmp = NSTemporaryDirectory() + "ComposerImagesTests-" + UUID().uuidString + "/images"
  }

  override func tearDownWithError() throws {
    try? FileManager.default.removeItem(atPath: (tmp as NSString).deletingLastPathComponent)
  }

  private func makeImage() -> NSImage {
    let img = NSImage(size: NSSize(width: 8, height: 6))
    img.lockFocus()
    NSColor.systemRed.setFill()
    NSRect(x: 0, y: 0, width: 8, height: 6).fill()
    img.unlockFocus()
    return img
  }

  func testSaveWritesPngUnderDir() throws {
    let now = Date(timeIntervalSince1970: 1_766_300_000.123)
    let path = try XCTUnwrap(ComposerImages.save(makeImage(), in: tmp, now: now))
    XCTAssertTrue(path.hasPrefix(tmp + "/"))
    XCTAssertEqual((path as NSString).pathExtension, "png")
    let name = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
    XCTAssertNotNil(name.range(of: #"^\d{8}-\d{6}-\d{3}$"#, options: .regularExpression), name)
    let data = try Data(contentsOf: URL(fileURLWithPath: path))
    XCTAssertEqual(Array(data.prefix(8)), [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

    // 同一毫秒再存一张不覆盖
    let second = try XCTUnwrap(ComposerImages.save(makeImage(), in: tmp, now: now))
    XCTAssertNotEqual(path, second)
    XCTAssertTrue(second.hasSuffix("-2.png"))
  }

  func testDefaultDir() {
    XCTAssertTrue(ComposerImages.dir.hasSuffix("/.haiyin/state/sends/images"))
  }

  func testComposeTextOnly() {
    XCTAssertEqual(ComposerImages.compose(text: "你好\n第二行", attachments: []), "你好\n第二行")
  }

  func testComposeImagesOnly() {
    XCTAssertEqual(ComposerImages.compose(text: "", attachments: ["/a/1.png", "/b/2.jpg"]), "/a/1.png\n/b/2.jpg")
    XCTAssertEqual(ComposerImages.compose(text: " \n", attachments: ["/a/1.png"]), "/a/1.png")
  }

  func testComposeTextAndImages() {
    XCTAssertEqual(
      ComposerImages.compose(text: "看下这两张\n", attachments: ["/a/1.png", "/b/2.jpg"]),
      "看下这两张\n\n/a/1.png\n/b/2.jpg"
    )
  }

  func testComposeQuotesPathsWithWhitespace() {
    let spaced = "/Users/me/Desktop/截屏 2026-12-21 下午3.04.05.png"
    XCTAssertEqual(
      ComposerImages.compose(text: "看图", attachments: [spaced, "/a/1.png"]),
      "看图\n\n`\(spaced)`\n/a/1.png"
    )
    XCTAssertEqual(ComposerImages.compose(text: "", attachments: ["/a/b\tc.png"]), "`/a/b\tc.png`")
  }

  func testIsImagePath() {
    for p in ["/x/a.png", "/x/a.JPG", "/x/a.jpeg", "/x/a.gif", "/x/a.HEIC", "/x/a.webp"] {
      XCTAssertTrue(ComposerImages.isImagePath(p), p)
    }
    for p in ["/x/a.pdf", "/x/a.md", "/x/a", "/x/png"] {
      XCTAssertFalse(ComposerImages.isImagePath(p), p)
    }
  }

  // MARK: T169 剪贴板判断

  private func makePasteboard() -> NSPasteboard {
    NSPasteboard(name: .init("haiyin-test-\(UUID())"))
  }

  private func pngData() throws -> Data {
    let tiff = try XCTUnwrap(makeImage().tiffRepresentation)
    let rep = try XCTUnwrap(NSBitmapImageRep(data: tiff))
    return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
  }

  func testPngOnPasteboardIsAttachable() throws {
    let pb = makePasteboard()
    defer { pb.releaseGlobally() }
    pb.clearContents()
    let png = try pngData()
    XCTAssertTrue(pb.setData(png, forType: .png))
    XCTAssertTrue(ComposerImages.hasAttachableImage(on: pb))
    let path = try XCTUnwrap(ComposerImages.pastedImagePath(from: pb, in: tmp))
    XCTAssertTrue(path.hasPrefix(tmp + "/"))
    XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), png)
  }

  func testTiffOnlyPasteboardSavesAsPng() throws {
    let pb = makePasteboard()
    defer { pb.releaseGlobally() }
    pb.clearContents()
    XCTAssertTrue(pb.setData(try XCTUnwrap(makeImage().tiffRepresentation), forType: .tiff))
    XCTAssertTrue(ComposerImages.hasAttachableImage(on: pb))
    let path = try XCTUnwrap(ComposerImages.pastedImagePath(from: pb, in: tmp))
    let data = try Data(contentsOf: URL(fileURLWithPath: path))
    XCTAssertEqual(Array(data.prefix(4)), [0x89, 0x50, 0x4E, 0x47])
  }

  func testStringOnlyPasteboardNotAttachable() {
    let pb = makePasteboard()
    defer { pb.releaseGlobally() }
    pb.clearContents()
    pb.setString("只有文字", forType: .string)
    XCTAssertFalse(ComposerImages.hasAttachableImage(on: pb))
  }

  func testImageFileURLIsAttachable() throws {
    let pb = makePasteboard()
    defer { pb.releaseGlobally() }
    pb.clearContents()
    let url = URL(fileURLWithPath: "/tmp/截屏 2026-12-21.png")
    XCTAssertTrue(pb.writeObjects([url as NSURL]))
    XCTAssertTrue(ComposerImages.hasAttachableImage(on: pb))
    XCTAssertEqual(ComposerImages.imagePaths(on: pb), [url.path])
  }

  func testNonImageFileURLNotAttachable() {
    let pb = makePasteboard()
    defer { pb.releaseGlobally() }
    pb.clearContents()
    pb.writeObjects([URL(fileURLWithPath: "/tmp/readme.md") as NSURL])
    XCTAssertFalse(ComposerImages.hasAttachableImage(on: pb))
  }

  func testReadablePasteboardTypesIncludeImages() {
    let tv = ComposerNSTextView(frame: .zero)
    tv.isRichText = false
    tv.importsGraphics = false
    let types = tv.readablePasteboardTypes
    for t in [NSPasteboard.PasteboardType.png, .tiff, .fileURL] {
      XCTAssertTrue(types.contains(t), t.rawValue)
    }
  }
}
