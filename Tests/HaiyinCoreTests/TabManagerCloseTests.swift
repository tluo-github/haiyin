import XCTest
@testable import HaiyinCore

final class TabManagerCloseTests: XCTestCase {
  func testValidateCloseRejectsBrainWhenAllowBrainIsFalse() {
    for force in [false, true] {
      for state in [SessionState.idle, .done, .error, .working, .waiting, .off] {
        XCTAssertThrowsError(
          try TabManager.validateClose(
            ownsPane: false,
            brain: true,
            state: state,
            force: force
          ),
          "默认 allowBrain=false 时即使 force=\(force) 也必须拒绝关闭大脑"
        )
        XCTAssertThrowsError(
          try TabManager.validateClose(
            ownsPane: false,
            brain: true,
            state: state,
            force: force,
            allowBrain: false
          ),
          "显式 allowBrain=false 时即使 force=\(force) 也必须拒绝关闭大脑"
        )
      }
    }
  }

  func testValidateCloseRejectsBrainWhenAllowBrainTrueWithoutForce() {
    for state in [SessionState.idle, .done, .error, .working, .waiting, .off] {
      XCTAssertThrowsError(
        try TabManager.validateClose(
          ownsPane: false,
          brain: true,
          state: state,
          force: false,
          allowBrain: true
        ),
        "allowBrain=true 但 force=false 时必须拒绝关闭大脑"
      )
    }
  }

  func testValidateCloseAllowsBrainOnlyWhenAllowBrainAndForceBothTrue() {
    for state in [SessionState.idle, .done, .error, .working, .waiting, .off] {
      XCTAssertNoThrow(
        try TabManager.validateClose(
          ownsPane: false,
          brain: true,
          state: state,
          force: true,
          allowBrain: true
        ),
        "allowBrain=true 且 force=true（App 人类确认）应允许关闭大脑"
      )
    }
  }

  func testValidateCloseAlwaysRejectsOwnsPane() {
    for brain in [false, true] {
      for force in [false, true] {
        for allowBrain in [false, true] {
          for state in [SessionState.idle, .done, .error, .working, .waiting, .off] {
            XCTAssertThrowsError(
              try TabManager.validateClose(
                ownsPane: true,
                brain: brain,
                state: state,
                force: force,
                allowBrain: allowBrain
              ),
              "ownsPane=true 在任何参数组合下都必须拒绝"
            )
          }
        }
      }
    }
  }

  func testValidateCloseNonBrainStateRulesUnchanged() {
    // 非大脑：done/idle/error/off 无需 force，working/waiting 需要 force
    for state in [SessionState.done, .idle, .error, .off] {
      XCTAssertNoThrow(
        try TabManager.validateClose(ownsPane: false, brain: false, state: state, force: false)
      )
    }
    for state in [SessionState.working, .waiting] {
      XCTAssertThrowsError(
        try TabManager.validateClose(ownsPane: false, brain: false, state: state, force: false)
      )
      XCTAssertNoThrow(
        try TabManager.validateClose(ownsPane: false, brain: false, state: state, force: true)
      )
    }
  }

  func testValidateCloseAllowOwnPanePermitsNonBrainIdleStates() {
    for state in [SessionState.done, .idle, .error, .off] {
      for force in [false, true] {
        XCTAssertNoThrow(
          try TabManager.validateClose(
            ownsPane: true,
            brain: false,
            state: state,
            force: force,
            allowOwnPane: true
          ),
          "allowOwnPane=true 时非大脑的 \(state.rawValue) 会话应允许关闭（force=\(force)）"
        )
      }
    }
  }

  func testValidateCloseAllowOwnPaneBusyStillRequiresForce() {
    for state in [SessionState.working, .waiting] {
      XCTAssertThrowsError(
        try TabManager.validateClose(
          ownsPane: true,
          brain: false,
          state: state,
          force: false,
          allowOwnPane: true
        ),
        "allowOwnPane=true 时忙碌会话（\(state.rawValue)）未传 force 仍必须拒绝"
      )
      XCTAssertNoThrow(
        try TabManager.validateClose(
          ownsPane: true,
          brain: false,
          state: state,
          force: true,
          allowOwnPane: true
        ),
        "allowOwnPane=true 且 force=true 时应允许关闭忙碌会话（\(state.rawValue)）"
      )
    }
  }

  func testValidateCloseAllowOwnPaneBrainStillRequiresAllowBrainAndForce() {
    for state in [SessionState.idle, .done, .error, .working, .waiting, .off] {
      for force in [false, true] {
        XCTAssertThrowsError(
          try TabManager.validateClose(
            ownsPane: true,
            brain: true,
            state: state,
            force: force,
            allowBrain: false,
            allowOwnPane: true
          ),
          "allowOwnPane=true 但 allowBrain=false 时即使 force=\(force) 也必须拒绝关闭大脑"
        )
      }
      XCTAssertThrowsError(
        try TabManager.validateClose(
          ownsPane: true,
          brain: true,
          state: state,
          force: false,
          allowBrain: true,
          allowOwnPane: true
        ),
        "allowOwnPane=true 且 allowBrain=true 但 force=false 时必须拒绝关闭大脑"
      )
      XCTAssertNoThrow(
        try TabManager.validateClose(
          ownsPane: true,
          brain: true,
          state: state,
          force: true,
          allowBrain: true,
          allowOwnPane: true
        ),
        "allowOwnPane=true、allowBrain=true 且 force=true（App 人类确认）应允许关闭大脑"
      )
    }
  }
}
