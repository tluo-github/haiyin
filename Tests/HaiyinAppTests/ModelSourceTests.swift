import AccountCore
import XCTest
@testable import HaiyinApp

final class ModelSourceTests: XCTestCase {
  func testSourcesStayVisibleWithoutCLIOrLocalService() {
    XCTAssertEqual(ModelSource.allCases, [.cli, .local, .api])
    XCTAssertTrue(ModelSource.cli.allowsLaunch(runnerInstalled: false, localEnabled: false, hasModel: false))
    XCTAssertFalse(ModelSource.api.allowsLaunch(runnerInstalled: false, localEnabled: true, hasModel: true))
    XCTAssertTrue(ModelSource.api.allowsLaunch(runnerInstalled: true, localEnabled: false, hasModel: true))
  }

  func testLocalLaunchRequiresOpenCodeAndAvailableModel() {
    for installed in [true, false] {
      for enabled in [true, false] {
        for available in [true, false] {
          XCTAssertEqual(ModelSource.local.allowsLaunch(runnerInstalled: installed, localEnabled: enabled,
                                                        hasModel: available), installed && enabled && available)
        }
      }
    }
  }

  @MainActor
  func testSharedChooserSwitchesModelsAndRestoresCLISelection() {
    let state = AIModelChooserState()
    // 不探测本机 LM Studio、不跑 opencode
    state.lmConfig = LMStudioConfig(enabled: false)
    state.openCodeInstalled = false
    state.tool = "codex"
    state.account = "work"
    state.scope = "model-source-test"
    XCTAssertNil(state.selectedModel)
    XCTAssertNil(state.launchLMStudioConfig)

    var toolChanges: [String] = []
    state.selectSource(.local) { toolChanges.append(state.tool) }
    XCTAssertEqual(state.tool, "opencode")
    XCTAssertEqual(state.account, "")
    state.lmModel = "qwen3-8b"
    XCTAssertEqual(state.selectedModel, "lmstudio:qwen3-8b")
    XCTAssertNotNil(state.launchLMStudioConfig)
    XCTAssertFalse(state.canLaunch, "本地模型未启用时不能开")

    state.selectSource(.api) { toolChanges.append(state.tool) }
    state.apiModel = "openai/gpt-4.1"
    XCTAssertEqual(state.selectedModel, "openai/gpt-4.1")
    XCTAssertEqual(state.tool, "opencode")
    XCTAssertNil(state.lmContext)
    XCTAssertNil(state.launchLMStudioConfig)

    // 切回 CLI：先回调（调用方按偏好对账号），再还原离开 CLI 前的账号
    state.selectSource(.cli) {
      toolChanges.append(state.tool)
      state.account = "被偏好覆盖"
    }
    XCTAssertEqual(state.tool, "codex")
    XCTAssertEqual(state.account, "work")
    XCTAssertNil(state.previousCLI)
    XCTAssertNil(state.selectedModel)
    XCTAssertTrue(state.canLaunch)
    XCTAssertEqual(toolChanges, ["opencode", "opencode", "codex"])
  }
}
