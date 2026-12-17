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
}
