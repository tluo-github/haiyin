import XCTest
@testable import HaiyinApp

final class NewChatCanvasTests: XCTestCase {
  func testShouldShowWelcomeGreetingHidesWhenWallpaperActive() {
    // 设背景图时无论有无草稿或附件，均隐藏居中欢迎语以完整展示原图
    XCTAssertFalse(
      NewChatCanvasPolicy.shouldShowWelcomeGreeting(wallpaperActive: true, hasDraftOrAttachments: false)
    )
    XCTAssertFalse(
      NewChatCanvasPolicy.shouldShowWelcomeGreeting(wallpaperActive: true, hasDraftOrAttachments: true)
    )

    // 未设背景图时始终显示居中图标与问候语
    XCTAssertTrue(
      NewChatCanvasPolicy.shouldShowWelcomeGreeting(wallpaperActive: false, hasDraftOrAttachments: false)
    )
    XCTAssertTrue(
      NewChatCanvasPolicy.shouldShowWelcomeGreeting(wallpaperActive: false, hasDraftOrAttachments: true)
    )
  }

  func testResolvedProjectNamePrefersWorkspaceFallsBackToFolderAndEmptyForHome() {
    // 显式选定工作区优先
    XCTAssertEqual(
      NewChatCanvasPolicy.resolvedProjectName(selectedProject: "海印", directory: Paths.home),
      "海印"
    )
    XCTAssertEqual(
      NewChatCanvasPolicy.resolvedProjectName(selectedProject: "  WeChatKB  ", directory: "/tmp/other"),
      "WeChatKB"
    )

    // 未指定工作区时取普通目录末段
    XCTAssertEqual(
      NewChatCanvasPolicy.resolvedProjectName(selectedProject: nil, directory: "/Users/demo/Code/haiyin"),
      "haiyin"
    )
    XCTAssertEqual(
      NewChatCanvasPolicy.resolvedProjectName(selectedProject: "   ", directory: "/Users/demo/Code/zhiliang/"),
      "zhiliang"
    )

    // 家目录 ~ 或展开后的主目录返回空串
    XCTAssertEqual(
      NewChatCanvasPolicy.resolvedProjectName(selectedProject: nil, directory: "~"),
      ""
    )
    XCTAssertEqual(
      NewChatCanvasPolicy.resolvedProjectName(selectedProject: nil, directory: "~/"),
      ""
    )
    XCTAssertEqual(
      NewChatCanvasPolicy.resolvedProjectName(selectedProject: nil, directory: Paths.home),
      ""
    )
    XCTAssertEqual(
      NewChatCanvasPolicy.resolvedProjectName(selectedProject: nil, directory: ""),
      ""
    )
  }

  func testEffectiveExtraPromptComposesTextAndAttachments() {
    // 全空或纯空白返回 nil
    XCTAssertNil(NewChatCanvasPolicy.effectiveExtraPrompt(text: "", attachments: []))
    XCTAssertNil(NewChatCanvasPolicy.effectiveExtraPrompt(text: "   \n\t  ", attachments: []))
    XCTAssertNil(NewChatCanvasPolicy.effectiveExtraPrompt(text: "  ", attachments: ["", "   "]))

    // 纯文本去除首尾空白
    XCTAssertEqual(
      NewChatCanvasPolicy.effectiveExtraPrompt(text: "  帮我查一下接口变更  ", attachments: []),
      "帮我查一下接口变更"
    )

    // 纯附件按 ComposerImages.compose 拼接（带空格路径自动反引号包裹）
    XCTAssertEqual(
      NewChatCanvasPolicy.effectiveExtraPrompt(
        text: "",
        attachments: ["/tmp/a.png", "/tmp/截屏 2026.png"]
      ),
      "/tmp/a.png\n`/tmp/截屏 2026.png`"
    )

    // 文本 + 附件
    XCTAssertEqual(
      NewChatCanvasPolicy.effectiveExtraPrompt(
        text: "看看这张报错截图",
        attachments: ["/tmp/error.png"]
      ),
      "看看这张报错截图\n\n/tmp/error.png"
    )
  }

  func testCanSubmitRequiresInstalledToolAndExistingDirectory() throws {
    let fm = FileManager.default
    let tempRoot = fm.temporaryDirectory.appendingPathComponent("NewChatCanvasTests-\(UUID().uuidString)")
    try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tempRoot) }

    let tempFile = tempRoot.appendingPathComponent("sample.txt")
    try Data("hi".utf8).write(to: tempFile)

    // 目录存在且工具就绪 → 允许提交
    XCTAssertTrue(NewChatCanvasPolicy.canSubmit(toolInstalled: true, directory: tempRoot.path))

    // 工具未安装 → 禁止提交
    XCTAssertFalse(NewChatCanvasPolicy.canSubmit(toolInstalled: false, directory: tempRoot.path))

    // 空目录、不存在目录、普通文件 → 禁止提交
    XCTAssertFalse(NewChatCanvasPolicy.canSubmit(toolInstalled: true, directory: ""))
    XCTAssertFalse(NewChatCanvasPolicy.canSubmit(toolInstalled: true, directory: "   "))
    XCTAssertFalse(
      NewChatCanvasPolicy.canSubmit(
        toolInstalled: true,
        directory: tempRoot.appendingPathComponent("non-existent").path
      )
    )
    XCTAssertFalse(NewChatCanvasPolicy.canSubmit(toolInstalled: true, directory: tempFile.path))
  }

  func testComposerWidthAndMarginMatchChatLayout() {
    // 与单会话页阅读列对齐，切入会话时输入框左右边界零跳动
    XCTAssertEqual(NewChatCanvasPolicy.composerMaxWidth, ChatLayout.readingMaxWidth)
    XCTAssertEqual(NewChatCanvasPolicy.composerHorizontalMargin, ChatLayout.readingHorizontalMargin)
  }
}
