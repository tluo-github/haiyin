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

  func testToolCollapseAndWorkingBarHideDoNotDetachPin() {
    var pin = ChatScrollPinState()
    // 稳态贴底（working 中，底部有 WorkingNowBar，视口高度 600）
    _ = pin.updateGeometry(ScrollViewportMetrics(minY: 4200, maxY: 4800, contentHeight: 4800, viewportHeight: 600))
    pin.initialSettled = true
    XCTAssertTrue(pin.pinnedToBottom)

    // ToolStepsView 自动折叠（contentHeight 缩小 300pt）+ WorkingNowBar 消失（viewportHeight 增高 36pt），
    // 系统同时把 minY 钳制回退：绝不能误判为用户手动上翻
    let a1 = pin.updateGeometry(ScrollViewportMetrics(minY: 3864, maxY: 4500, contentHeight: 4500, viewportHeight: 636))
    XCTAssertEqual(a1, .none)
    XCTAssertTrue(pin.pinnedToBottom)

    // 紧接着新长回复卡片插入撑高内容到 5300pt，必须保持贴底态并要求追底
    let a2 = pin.updateGeometry(ScrollViewportMetrics(minY: 3864, maxY: 4500, contentHeight: 5300, viewportHeight: 636))
    XCTAssertEqual(a2, .scrollToBottom)
    XCTAssertTrue(pin.pinnedToBottom)

    // 追底途中即使布局抖动导致 minY 略微回退且该帧高度未变，也不应脱离贴底态
    let a3 = pin.updateGeometry(ScrollViewportMetrics(minY: 3850, maxY: 4486, contentHeight: 5300, viewportHeight: 636))
    XCTAssertEqual(a3, .scrollToBottom)
    XCTAssertTrue(pin.pinnedToBottom)

    // 最终追到底部
    let a4 = pin.updateGeometry(ScrollViewportMetrics(minY: 4664, maxY: 5300, contentHeight: 5300, viewportHeight: 636))
    XCTAssertEqual(a4, .none)
    XCTAssertTrue(pin.pinnedToBottom)
  }

  func testCollapseOvershootClampNextFrameDoesNotDetachPin() {
    var pin = ChatScrollPinState()
    _ = pin.updateGeometry(ScrollViewportMetrics(minY: 4200, maxY: 4800, contentHeight: 4800, viewportHeight: 600))
    pin.initialSettled = true

    // 第 1 帧：折叠与底栏消失先改了高度，maxY 暂时越过 contentHeight（4836 > 4500）
    let a1 = pin.updateGeometry(ScrollViewportMetrics(minY: 4200, maxY: 4836, contentHeight: 4500, viewportHeight: 636))
    XCTAssertEqual(a1, .none)
    XCTAssertTrue(pin.pinnedToBottom)

    // 第 2 帧：高度不再变，系统钳制回退 minY，即使略离底也不能误判成用户上翻
    let a2 = pin.updateGeometry(ScrollViewportMetrics(minY: 3800, maxY: 4436, contentHeight: 4500, viewportHeight: 636))
    XCTAssertEqual(a2, .scrollToBottom)
    XCTAssertTrue(pin.pinnedToBottom)
  }

  func testUnreadTailFlagOnDetachedNewMessageAndClearOnReturnOrJump() {
    var pin = ChatScrollPinState()
    _ = pin.updateGeometry(ScrollViewportMetrics(minY: 4200, maxY: 4800, contentHeight: 4800, viewportHeight: 600))
    pin.initialSettled = true

    // 贴底时来新消息：应追底，不亮未读浮标
    XCTAssertTrue(pin.noteTailChange(isFirstContent: false, loadingEarlier: false))
    XCTAssertFalse(pin.hasUnreadTail)

    // 用户上翻离底
    pin.updateScrollPhase(isUserDriven: true)
    _ = pin.updateGeometry(ScrollViewportMetrics(minY: 3000, maxY: 3600, contentHeight: 4800, viewportHeight: 600))
    pin.updateScrollPhase(isUserDriven: false)
    XCTAssertFalse(pin.pinnedToBottom)
    XCTAssertFalse(pin.hasUnreadTail)

    // 补加载更早历史不触发未读新消息浮标
    XCTAssertFalse(pin.noteTailChange(isFirstContent: false, loadingEarlier: true))
    XCTAssertFalse(pin.hasUnreadTail)

    // 离底时末尾来了新消息：不拽用户下去，点亮 hasUnreadTail
    XCTAssertFalse(pin.noteTailChange(isFirstContent: false, loadingEarlier: false))
    XCTAssertTrue(pin.hasUnreadTail)

    // 点击「↓ 新消息」跳转回底：清零并恢复贴底
    pin.jumpToBottom()
    XCTAssertTrue(pin.pinnedToBottom)
    XCTAssertFalse(pin.hasUnreadTail)

    // 再次离底并收到新消息后，手动滑回底部也应清零 hasUnreadTail
    pin.updateScrollPhase(isUserDriven: true)
    _ = pin.updateGeometry(ScrollViewportMetrics(minY: 2800, maxY: 3400, contentHeight: 5200, viewportHeight: 600))
    pin.updateScrollPhase(isUserDriven: false)
    XCTAssertFalse(pin.noteTailChange(isFirstContent: false, loadingEarlier: false))
    XCTAssertTrue(pin.hasUnreadTail)

    pin.updateScrollPhase(isUserDriven: true)
    _ = pin.updateGeometry(ScrollViewportMetrics(minY: 4590, maxY: 5190, contentHeight: 5200, viewportHeight: 600))
    pin.updateScrollPhase(isUserDriven: false)
    XCTAssertTrue(pin.pinnedToBottom)
    XCTAssertFalse(pin.hasUnreadTail)
  }
}
