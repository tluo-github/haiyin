@testable import HaiyinApp
import XCTest

@MainActor
final class ComposerDraftStoreTests: XCTestCase {
  func testSaveLoadAndClear() {
    let store = ComposerDraftStore()
    XCTAssertEqual(store.load("m1"), .init(text: "", attachments: []))

    store.save("m1", text: "草稿正文", attachments: ["/tmp/a.png", "/tmp/b.png"])
    XCTAssertEqual(store.load("m1"), .init(text: "草稿正文", attachments: ["/tmp/a.png", "/tmp/b.png"]))

    store.clear("m1")
    XCTAssertEqual(store.load("m1"), .init(text: "", attachments: []))
  }

  func testDifferentMembersAreIsolated() {
    let store = ComposerDraftStore()
    store.save("m1", text: "会话一", attachments: ["/tmp/1.png"])
    store.save("m2", text: "会话二", attachments: ["/tmp/2.png"])

    XCTAssertEqual(store.load("m1"), .init(text: "会话一", attachments: ["/tmp/1.png"]))
    XCTAssertEqual(store.load("m2"), .init(text: "会话二", attachments: ["/tmp/2.png"]))

    // 清掉 m1 不影响 m2
    store.clear("m1")
    XCTAssertEqual(store.load("m1"), .init(text: "", attachments: []))
    XCTAssertEqual(store.load("m2"), .init(text: "会话二", attachments: ["/tmp/2.png"]))
  }

  func testSavingEmptyRemovesDraft() {
    let store = ComposerDraftStore()
    store.save("m1", text: "临时文字", attachments: ["/tmp/1.png"])
    store.save("m1", text: "", attachments: [])
    XCTAssertEqual(store.load("m1"), .init(text: "", attachments: []))

    // 仅剩图片附件时依然保留
    store.save("m1", text: "", attachments: ["/tmp/only-image.png"])
    XCTAssertEqual(store.load("m1"), .init(text: "", attachments: ["/tmp/only-image.png"]))
  }
}
