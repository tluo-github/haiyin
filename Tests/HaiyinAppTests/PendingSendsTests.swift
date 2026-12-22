@testable import HaiyinApp
import XCTest

@MainActor
final class PendingSendsTests: XCTestCase {
  private let t0 = Date(timeIntervalSince1970: 1_766_300_000)
  private let member = "m1"

  private func user(_ id: Int, _ text: String, _ offset: TimeInterval) -> TimelineItem {
    TimelineItem(id: id, role: .user, text: text, date: t0.addingTimeInterval(offset))
  }

  private func send(_ text: String, at offset: TimeInterval = 0, images: [String] = [],
                    status: PendingSend.Status = .sending) -> PendingSend {
    PendingSend(memberId: member, text: text, attachments: images,
                sentAt: t0.addingTimeInterval(offset), status: status)
  }

  func testMatchesTextPrefixIgnoringWhitespace() {
    let store = PendingSendStore()
    let head = String(repeating: "字", count: 40)
    let s = send("\(head.prefix(20))\n \(head.suffix(20))尾巴不同也算")
    store.add(s)
    XCTAssertEqual(store.reconcile(memberId: member, items: [user(1, "无关", 1)], now: t0), [])
    XCTAssertEqual(store.reconcile(memberId: member, items: [user(1, "无关", 1), user(2, "前缀 " + head, 2)], now: t0), [s.id])
    XCTAssertTrue(store.list(member).isEmpty)
  }

  func testEarlierMessageDoesNotMatch() {
    let store = PendingSendStore()
    let s = send("继续")
    store.add(s)
    XCTAssertEqual(store.reconcile(memberId: member, items: [user(1, "继续", -6)], now: t0), [])
    XCTAssertEqual(store.reconcile(memberId: member, items: [user(1, "继续", -6), user(2, "继续", -4)], now: t0), [s.id])
  }

  func testImageOnlyMatchesFirstUserMessage() {
    let store = PendingSendStore()
    let s = send(" ", images: ["/a/1.png"])
    let failed = send("", images: ["/a/2.png"], status: .failed("离线"))
    store.add(s)
    store.add(failed)
    let reply = TimelineItem(id: 1, role: .reply, text: "回复", date: t0.addingTimeInterval(1))
    XCTAssertEqual(store.reconcile(memberId: member, items: [reply], now: t0), [])
    let items = [reply, user(2, "[Image #1]", 2), user(3, "别的", 3)]
    XCTAssertEqual(store.reconcile(memberId: member, items: items, now: t0), [s.id])
    XCTAssertEqual(store.list(member), [failed])
  }

  func testDeliveredExpiresAfter60Seconds() {
    let store = PendingSendStore()
    let s = send("/compact")
    store.add(s)
    store.update(s.id, memberId: member, status: .delivered, now: t0.addingTimeInterval(10))
    XCTAssertEqual(store.reconcile(memberId: member, items: [], now: t0.addingTimeInterval(69)), [])
    XCTAssertEqual(store.reconcile(memberId: member, items: [], now: t0.addingTimeInterval(70)), [s.id])
  }

  func testSlashClearDeliveredExpiresAfter60SecondsEvenWhenNewMessagesArrive() {
    let store = PendingSendStore()
    let clearSend = send("/clear")
    store.add(clearSend)
    store.update(clearSend.id, memberId: member, status: .delivered, now: t0.addingTimeInterval(2))

    let nextMsg = user(1, "新会话的第一条任务", 5)
    XCTAssertEqual(store.reconcile(memberId: member, items: [nextMsg], now: t0.addingTimeInterval(61)), [])
    XCTAssertEqual(store.list(member).map(\.status), [.delivered])
    XCTAssertEqual(store.reconcile(memberId: member, items: [nextMsg], now: t0.addingTimeInterval(62)), [clearSend.id])
    XCTAssertTrue(store.list(member).isEmpty)
  }

  func testQueuedNeverExpires() {
    let store = PendingSendStore()
    let s = send("排队的", status: .queued)
    store.add(s)
    XCTAssertEqual(store.reconcile(memberId: member, items: [], now: t0.addingTimeInterval(3600)), [])
    XCTAssertEqual(store.reconcile(memberId: member, items: [user(9, "排队的", 3600)], now: t0.addingTimeInterval(3601)), [s.id])
  }

  func testQueuedKeepsMqSeq() throws {
    let store = PendingSendStore()
    let s = send("排队的")
    store.add(s)
    let json = Data(#"{"target":"m1","name":"m1","status":"queued","state":"working","mqSeq":42}"#.utf8)
    XCTAssertEqual(DirectSendRunner.parse(status: 0, stdout: json, stderr: Data()), .queued(seq: 42))
    store.update(s.id, memberId: member, status: .queued, mqSeq: 42)
    store.update(s.id, memberId: member, status: .sending)
    XCTAssertEqual(store.list(member).first?.mqSeq, 42)
  }

  func testCanSendNow() {
    var s = send("排队的", status: .queued)
    XCTAssertFalse(s.canSendNow(memberState: .working), "没有序号不给按钮")
    s.mqSeq = 42
    XCTAssertTrue(s.canSendNow(memberState: .working))
    XCTAssertTrue(s.canSendNow(memberState: .idle))
    XCTAssertFalse(s.canSendNow(memberState: .waiting), "等批准时不给按钮")
    s.status = .sending
    XCTAssertFalse(s.canSendNow(memberState: .working))
  }

  func testForceArguments() {
    XCTAssertEqual(DirectSendRunner.arguments(memberId: "m1", force: false, dropQueuedSeq: 42), ["send", "m1", "-", "--json"])
    XCTAssertEqual(DirectSendRunner.arguments(memberId: "m1", force: true, dropQueuedSeq: 42),
                   ["send", "m1", "-", "--json", "--now", "--drop-queued", "42"])
  }

  func testRepeatedTextNeedsItsOwnMessage() {
    let store = PendingSendStore()
    let a = send("继续")
    store.add(a)
    XCTAssertEqual(store.reconcile(memberId: member, items: [user(1, "继续", 1)], now: t0), [a.id])
    let b = send("继续", at: 3)
    store.add(b)
    XCTAssertEqual(store.reconcile(memberId: member, items: [user(1, "继续", 1)], now: t0), [])
    XCTAssertEqual(store.reconcile(memberId: member, items: [user(1, "继续", 1), user(2, "继续", 4)], now: t0), [b.id])
  }

  func testRequestEditMovesFailedOutOfList() {
    let store = PendingSendStore()
    let s = send("重来", images: ["/a/1.png"], status: .failed("离线"))
    store.add(s)
    store.requestEdit(s)
    XCTAssertTrue(store.list(member).isEmpty)
    XCTAssertEqual(store.takeEditRequest(member), s)
    XCTAssertNil(store.takeEditRequest(member))
  }
}
