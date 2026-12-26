import XCTest
@testable import HaiyinApp

final class AppShellLayoutTests: XCTestCase {
  func testPrimaryNavItemsMatchKnowledgeAndEngineeringModes() {
    // 知识工作极简模式：仅显示「技能与卡片」和「工作区」，隐藏「全景」
    XCTAssertEqual(
      AppShellLayoutPolicy.primaryNavItems(multiAgentCollab: false),
      [.desk, .projects]
    )

    // 软件工程完整模式：包含「全景」「技能与卡片」「工作区」
    XCTAssertEqual(
      AppShellLayoutPolicy.primaryNavItems(multiAgentCollab: true),
      [.assistant, .desk, .projects]
    )
  }

  func testResolvedPaneNormalizesModeAndLegacySettingsPanes() {
    // 知识工作模式下停在 .assistant 自动退回 .collab
    XCTAssertEqual(
      AppShellLayoutPolicy.resolvedPane(current: .assistant, multiAgentCollab: false),
      .collab
    )
    // 软件工程模式下保留 .assistant
    XCTAssertEqual(
      AppShellLayoutPolicy.resolvedPane(current: .assistant, multiAgentCollab: true),
      .assistant
    )

    // 常规页面按原样保留
    for pane in [Pane.collab, .desk, .projects] {
      XCTAssertEqual(AppShellLayoutPolicy.resolvedPane(current: pane, multiAgentCollab: false), pane)
      XCTAssertEqual(AppShellLayoutPolicy.resolvedPane(current: pane, multiAgentCollab: true), pane)
    }

    // 旧独立页 .accounts / .settings 统一收归居中设置浮窗，主画布归一化回 .collab
    for legacy in [Pane.accounts, .settings] {
      XCTAssertEqual(AppShellLayoutPolicy.resolvedPane(current: legacy, multiAgentCollab: false), .collab)
      XCTAssertEqual(AppShellLayoutPolicy.resolvedPane(current: legacy, multiAgentCollab: true), .collab)
    }
  }

  func testOpenAndCloseSettingsModalDoesNotSwitchMainCanvasPane() {
    let desk = Haiyin()
    var mainActivated = 0
    desk.openMain = { mainActivated += 1 }
    desk.pane = .projects
    desk.showSettingsModal = false

    desk.openSettingsTab(.accounts)
    XCTAssertTrue(desk.showSettingsModal)
    XCTAssertEqual(desk.settingsTab, .accounts)
    XCTAssertEqual(desk.pane, .projects, "打开设置浮窗不应切走主画布当前页")
    XCTAssertEqual(mainActivated, 1)

    desk.openSettingsTab(.general)
    XCTAssertTrue(desk.showSettingsModal)
    XCTAssertEqual(desk.settingsTab, .general)
    XCTAssertEqual(desk.pane, .projects)
    XCTAssertEqual(mainActivated, 2)

    desk.closeSettingsModal()
    XCTAssertFalse(desk.showSettingsModal)
    XCTAssertEqual(desk.pane, .projects)
  }

  func testOpenNewChatCanvasEntersNewChatStateAndClearsAsksAndThread() {
    let savedThread = UserDefaults.standard.string(forKey: "sessionChatThread")
    defer {
      if let savedThread {
        UserDefaults.standard.set(savedThread, forKey: "sessionChatThread")
      } else {
        UserDefaults.standard.removeObject(forKey: "sessionChatThread")
      }
    }

    let desk = Haiyin()
    var mainActivated = 0
    desk.openMain = { mainActivated += 1 }
    desk.pane = .desk
    desk.showingAsks = true
    desk.chatThread = "group:ai"

    desk.openNewChatCanvas(project: "haiyin", path: "/Users/demo/Code/haiyin")
    XCTAssertEqual(desk.pane, .collab)
    XCTAssertTrue(desk.showingNewChat)
    XCTAssertFalse(desk.showingAsks)
    XCTAssertNil(desk.chatThread)
    XCTAssertEqual(desk.newChatProject, "haiyin")
    XCTAssertEqual(desk.newChatPath, "/Users/demo/Code/haiyin")
    XCTAssertEqual(mainActivated, 1)

    // 切进具体群聊时自动退出新建直聊态
    desk.chatThread = "group:ai"
    XCTAssertFalse(desk.showingNewChat)
  }

  func testPreviewWallpaperOverrideMasksActiveCheckWithoutTouchingDefaults() {
    let original = PreviewWallpaperOverride.shared.disabled
    defer { PreviewWallpaperOverride.shared.disabled = original }

    let tempFile = FileManager.default.temporaryDirectory
      .appendingPathComponent("wallpaper-test-\(UUID().uuidString).png")
    FileManager.default.createFile(atPath: tempFile.path, contents: Data([0x89, 0x50]))
    defer { try? FileManager.default.removeItem(at: tempFile) }

    PreviewWallpaperOverride.shared.disabled = false
    XCTAssertTrue(Wallpaper.isActive(tempFile.path))
    XCTAssertTrue(Wallpaper.isRenderActive(tempFile.path))

    PreviewWallpaperOverride.shared.disabled = true
    XCTAssertTrue(Wallpaper.isActive(tempFile.path), "磁盘文件存在校验不应受预览屏蔽影响")
    XCTAssertFalse(Wallpaper.isRenderActive(tempFile.path), "渲染层在预览屏蔽开启时应返回 false")
  }
}
