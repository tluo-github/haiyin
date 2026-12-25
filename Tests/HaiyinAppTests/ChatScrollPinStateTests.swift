import XCTest
@testable import HaiyinApp

final class ChatScrollPinStateTests: XCTestCase {
  func testInitialOpenFollowsGrowingLazyContentToBottom() {
    var pin = ChatScrollPinState()

    // 首帧 LazyVStack 估算高度 2000，视口停在顶部（离底 1400pt）→ 必须追底
    let a1 = pin.updateGeometry(ScrollViewportMetrics(minY: 0, maxY: 600, contentHeight: 2000, viewportHeight: 600))
    XCTAssertEqual(a1, .scrollToBottom)
    XCTAssertTrue(pin.pinnedToBottom)

    // 滚到 2000 附近后，真实卡片布局把 contentHeight 撑到 4800（此时离底 2800pt）→ 继续追底
    let a2 = pin.updateGeometry(ScrollViewportMetrics(minY: 1400, maxY: 2000, contentHeight: 4800, viewportHeight: 600))
    XCTAssertEqual(a2, .scrollToBottom)
    XCTAssertTrue(pin.pinnedToBottom)

    // 最终稳稳贴底（离底 0pt）→ 不再多余触发滚动
    let a3 = pin.updateGeometry(ScrollViewportMetrics(minY: 4200, maxY: 4800, contentHeight: 4800, viewportHeight: 600))
    XCTAssertEqual(a3, .none)
    XCTAssertTrue(pin.pinnedToBottom)
  }

  func testUserScrollingUpDetachesAndIgnoresIncomingMessages() {
    var pin = ChatScrollPinState()
    _ = pin.updateGeometry(ScrollViewportMetrics(minY: 4200, maxY: 4800, contentHeight: 4800, viewportHeight: 600))
    pin.initialSettled = true

    // 用户开始向上滑动查看历史
    pin.updateScrollPhase(isUserDriven: true)
    let a1 = pin.updateGeometry(ScrollViewportMetrics(minY: 3600, maxY: 4200, contentHeight: 4800, viewportHeight: 600))
    XCTAssertEqual(a1, .none)
    XCTAssertFalse(pin.pinnedToBottom)
    pin.updateScrollPhase(isUserDriven: false)

    // 来了新消息，contentHeight 涨到 5400 → 绝不能把用户拽回底部
    let a2 = pin.updateGeometry(ScrollViewportMetrics(minY: 3600, maxY: 4200, contentHeight: 5400, viewportHeight: 600))
    XCTAssertEqual(a2, .none)
    XCTAssertFalse(pin.pinnedToBottom)
    XCTAssertFalse(pin.shouldScrollOnTailChange(isFirstContent: false, loadingEarlier: false))
  }

  func testManualWheelScrollWithoutPhaseEventAlsoDetaches() {
    var pin = ChatScrollPinState()
    _ = pin.updateGeometry(ScrollViewportMetrics(minY: 4200, maxY: 4800, contentHeight: 4800, viewportHeight: 600))
    pin.initialSettled = true

    // 未收到 scrollPhase 变化时，内容高度未变但 minY 突然减小（滚轮/键盘上翻）→ 识别为用户上翻
    let a = pin.updateGeometry(ScrollViewportMetrics(minY: 3800, maxY: 4400, contentHeight: 4800, viewportHeight: 600))
    XCTAssertEqual(a, .none)
    XCTAssertFalse(pin.pinnedToBottom)
  }

  func testScrollingBackToBottomReenablesAutoFollow() {
    var pin = ChatScrollPinState()
    _ = pin.updateGeometry(ScrollViewportMetrics(minY: 4200, maxY: 4800, contentHeight: 4800, viewportHeight: 600))
    pin.initialSettled = true

    // 上翻离底
    pin.updateScrollPhase(isUserDriven: true)
    _ = pin.updateGeometry(ScrollViewportMetrics(minY: 3000, maxY: 3600, contentHeight: 4800, viewportHeight: 600))
    XCTAssertFalse(pin.pinnedToBottom)

    // 滑回底部
    _ = pin.updateGeometry(ScrollViewportMetrics(minY: 4190, maxY: 4790, contentHeight: 4800, viewportHeight: 600))
    pin.updateScrollPhase(isUserDriven: false)
    XCTAssertTrue(pin.pinnedToBottom)
    XCTAssertTrue(pin.shouldScrollOnTailChange(isFirstContent: false, loadingEarlier: false))

    // 在底部时来新消息使高度变大 → 自动跟滚到底
    let follow = pin.updateGeometry(ScrollViewportMetrics(minY: 4190, maxY: 4790, contentHeight: 5200, viewportHeight: 600))
    XCTAssertEqual(follow, .scrollToBottom)
  }

  func testManualJumpDetachesFromBottom() {
    var pin = ChatScrollPinState()
    pin.detachForManualNavigation()
    XCTAssertFalse(pin.pinnedToBottom)
    XCTAssertTrue(pin.initialSettled)
    XCTAssertFalse(pin.shouldScrollOnTailChange(isFirstContent: false, loadingEarlier: false))
  }

  func testTimelineWindowDefaultTailSlice() {
    let window = ChatTimelineWindow()
    XCTAssertEqual(window.visibleLimit, ChatTimelineWindow.defaultPageSize)
    XCTAssertEqual(window.sliceRange(totalCount: 150), 90..<150)
    XCTAssertTrue(window.hasHiddenLocalEarlier(totalCount: 150))
  }

  func testTimelineWindowShowsAllWhenUnderOnePage() {
    var window = ChatTimelineWindow()
    XCTAssertEqual(window.sliceRange(totalCount: 0), 0..<0)
    XCTAssertFalse(window.hasHiddenLocalEarlier(totalCount: 0))
    XCTAssertFalse(window.expandLocalEarlier(totalCount: 0))

    XCTAssertEqual(window.sliceRange(totalCount: 25), 0..<25)
    XCTAssertFalse(window.hasHiddenLocalEarlier(totalCount: 25))
    XCTAssertFalse(window.expandLocalEarlier(totalCount: 25))

    XCTAssertEqual(window.sliceRange(totalCount: 60), 0..<60)
    XCTAssertFalse(window.hasHiddenLocalEarlier(totalCount: 60))
    XCTAssertFalse(window.expandLocalEarlier(totalCount: 60))
  }

  func testTimelineWindowExpandsLocalEarlierUntilTop() {
    var window = ChatTimelineWindow()
    XCTAssertTrue(window.expandLocalEarlier(totalCount: 150))
    XCTAssertEqual(window.visibleLimit, 120)
    XCTAssertEqual(window.sliceRange(totalCount: 150), 30..<150)
    XCTAssertTrue(window.hasHiddenLocalEarlier(totalCount: 150))

    XCTAssertTrue(window.expandLocalEarlier(totalCount: 150))
    XCTAssertEqual(window.visibleLimit, 150)
    XCTAssertEqual(window.sliceRange(totalCount: 150), 0..<150)
    XCTAssertFalse(window.hasHiddenLocalEarlier(totalCount: 150))

    // 本地全部展开后返回 false，交由调用方触发磁盘分页
    XCTAssertFalse(window.expandLocalEarlier(totalCount: 150))
    XCTAssertEqual(window.visibleLimit, 150)
  }
}
