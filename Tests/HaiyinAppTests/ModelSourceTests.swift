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
    state.tool = "codex"
    state.account = "work"
    state.scope = "model-source-test"

    state.selectSource(.local)
    XCTAssertEqual(state.tool, "opencode")
    state.lmModel = "qwen3-8b"
    XCTAssertEqual(state.selectedModel, "lmstudio:qwen3-8b")

    state.source = .api
    state.apiModel = "openai/gpt-4.1"
    XCTAssertEqual(state.selectedModel, "openai/gpt-4.1")
    XCTAssertEqual(state.tool, "opencode")

    state.selectSource(.cli)
    XCTAssertEqual(state.tool, "codex")
    XCTAssertEqual(state.account, "work")
    XCTAssertNil(state.selectedModel)
  }
}
