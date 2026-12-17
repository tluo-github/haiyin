import XCTest
@testable import HaiyinApp

final class NewSessionSheetLayoutTests: XCTestCase {
  func testWidthMatchesPresentationMode() {
    XCTAssertEqual(NewSessionSheetLayout.width(isPopover: false), 460)
    XCTAssertEqual(NewSessionSheetLayout.width(isPopover: true), 420)
  }

  func testSheetHeightFitsNormalAndShortWindowsEvenWhenExpandedWithManyAccounts() {
    // 默认 800pt 窗口 + 900pt 屏幕，展开更多选项且 3 个账号也留有足够上下边距
    let normalMax = NewSessionSheetLayout.maxAllowedHeight(
      isPopover: false,
      windowHeight: 800,
      screenVisibleHeight: 900
    )
    let normalExpanded = NewSessionSheetLayout.resolvedHeight(
      isPopover: false,
      hasRepo: true,
      showMore: true,
      accountCount: 3,
      windowHeight: 800,
      screenVisibleHeight: 900
    )
    XCTAssertEqual(normalMax, 720)
    XCTAssertLessThanOrEqual(normalExpanded, normalMax)
    XCTAssertEqual(normalExpanded, 674)

    // 最小 620pt 矮窗口下，展开更多选项 + 多账号也绝不超出窗口可用高度（620 - 80 = 540）
    let shortMax = NewSessionSheetLayout.maxAllowedHeight(
      isPopover: false,
      windowHeight: 620,
      screenVisibleHeight: 900
    )
    let shortExpanded = NewSessionSheetLayout.resolvedHeight(
      isPopover: false,
      hasRepo: true,
      showMore: true,
      accountCount: 5,
      windowHeight: 620,
      screenVisibleHeight: 900
    )
    XCTAssertEqual(shortMax, 540)
    XCTAssertEqual(shortExpanded, 540)
  }

  func testPopoverHeightIsClampedToScreenAndHardCap() {
    let capOn900 = NewSessionSheetLayout.maxAllowedHeight(
      isPopover: true,
      windowHeight: 800,
      screenVisibleHeight: 900
    )
    XCTAssertEqual(capOn900, 520)

    let expandedPopover = NewSessionSheetLayout.resolvedHeight(
      isPopover: true,
      hasRepo: true,
      showMore: true,
      accountCount: 4,
      windowHeight: 800,
      screenVisibleHeight: 900
    )
    XCTAssertEqual(expandedPopover, 520)

    // 较矮屏幕（720pt 可用高度）按 65% 上限（468pt）夹紧
    let smallScreenPopover = NewSessionSheetLayout.resolvedHeight(
      isPopover: true,
      hasRepo: true,
      showMore: true,
      accountCount: 3,
      windowHeight: 620,
      screenVisibleHeight: 720
    )
    XCTAssertEqual(smallScreenPopover, 468)
  }

  func testUltraShortWindowRespectsMinimumUsableHeight() {
    let tiny = NewSessionSheetLayout.resolvedHeight(
      isPopover: false,
      hasRepo: true,
      showMore: true,
      accountCount: 3,
      windowHeight: 300,
      screenVisibleHeight: 500
    )
    XCTAssertEqual(tiny, NewSessionSheetLayout.minUsableHeight)
  }

  private func makePreset(name: String, role: AgentRole) -> LaunchPreset {
    LaunchPreset(
      id: "preset-\(role.rawValue)",
      name: name,
      summary: "",
      enabled: true,
      role: role,
      prompt: "",
      ruleFiles: [],
      tools: ["claude", "codex", "agy"],
      codexYolo: false,
      isDefaultForRole: false
    )
  }

  func testDefaultRegisterFollowsPresetRole() {
    // 带身份的预设默认打开登记
    XCTAssertTrue(NewSessionSheet.defaultRegister(for: makePreset(name: "调度大脑", role: .brain)))
    XCTAssertTrue(NewSessionSheet.defaultRegister(for: makePreset(name: "开发工人", role: .worker)))
    XCTAssertTrue(NewSessionSheet.defaultRegister(for: makePreset(name: "验收员", role: .qa)))
    // 自由对话（无预设）与无身份预设默认不登记
    XCTAssertFalse(NewSessionSheet.defaultRegister(for: nil))
    XCTAssertFalse(NewSessionSheet.defaultRegister(for: makePreset(name: "日常聊天", role: .none)))
  }

  func testResolvedRegisterLabelDefaultsToToolAndPresetName() {
    let brain = makePreset(name: "调度大脑", role: .brain)
    let worker = makePreset(name: "开发工人", role: .worker)
    let qa = makePreset(name: "验收员", role: .qa)

    // 未登记不传显示名
    XCTAssertNil(NewSessionSheet.resolvedRegisterLabel(register: false, customLabel: "自定义", tool: "claude", preset: brain))
    // 留空按「工具 · 预设名」生成
    XCTAssertEqual(NewSessionSheet.resolvedRegisterLabel(register: true, customLabel: "", tool: "claude", preset: brain), "Claude · 调度大脑")
    XCTAssertEqual(NewSessionSheet.resolvedRegisterLabel(register: true, customLabel: "   ", tool: "codex", preset: worker), "Codex · 开发工人")
    XCTAssertEqual(NewSessionSheet.resolvedRegisterLabel(register: true, customLabel: "", tool: "agy", preset: qa), "agy · 验收员")
    // 手填优先
    XCTAssertEqual(NewSessionSheet.resolvedRegisterLabel(register: true, customLabel: "  主大脑  ", tool: "claude", preset: brain), "主大脑")
    // 自由对话手动打开登记且留空时返回 nil，交由上层兜底
    XCTAssertNil(NewSessionSheet.resolvedRegisterLabel(register: true, customLabel: "", tool: "claude", preset: nil))
  }
}
