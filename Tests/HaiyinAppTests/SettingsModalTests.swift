import XCTest
@testable import HaiyinApp

final class SettingsModalTests: XCTestCase {
  func testInterfaceLayoutModeMapsMultiAgentCollabBidirectionally() {
    let knowledge = InterfaceLayoutMode(multiAgentCollab: false)
    XCTAssertEqual(knowledge, .knowledge)
    XCTAssertFalse(knowledge.enablesMultiAgentCollab)
    XCTAssertEqual(knowledge.title, "知识工作")
    XCTAssertEqual(knowledge.icon, "briefcase")
    XCTAssertTrue(knowledge.subtitle.contains("极简界面"))

    let engineering = InterfaceLayoutMode(multiAgentCollab: true)
    XCTAssertEqual(engineering, .engineering)
    XCTAssertTrue(engineering.enablesMultiAgentCollab)
    XCTAssertEqual(engineering.title, "软件工程")
    XCTAssertEqual(engineering.icon, "wrench.and.screwdriver")
    XCTAssertTrue(engineering.subtitle.contains("多智能体调度"))

    XCTAssertEqual(InterfaceLayoutMode.allCases, [.knowledge, .engineering])
  }

  func testFilteredSectionsEmptyQueryReturnsAllThreeCategoriesWithGeneralFirst() {
    let groups = SettingsSection.filteredSections(query: "")
    XCTAssertEqual(groups.map(\.category), [.preferences, .agents, .system])
    XCTAssertEqual(groups[0].category.title, "偏好设置")
    XCTAssertEqual(groups[0].items, [.general, .shot])
    XCTAssertEqual(groups[0].items.first, .general)
    XCTAssertEqual(SettingsSection.general.title, "常规")

    XCTAssertEqual(groups[1].category.title, "智能体与协作")
    XCTAssertEqual(groups[1].items, [.accounts, .presets, .packs, .permissions])

    XCTAssertEqual(groups[2].category.title, "工作区与系统")
    XCTAssertEqual(groups[2].items, [.workspaces])

    // 纯空白查询与空串结果一致
    let blankGroups = SettingsSection.filteredSections(query: "   \n\t  ")
    XCTAssertEqual(blankGroups.map(\.category), [.preferences, .agents, .system])
    XCTAssertEqual(blankGroups.flatMap(\.items), groups.flatMap(\.items))
  }

  func testFilteredSectionsMatchesChineseAndCaseInsensitiveKeywords() {
    for keyword in ["知识工作", "通知", "背景", "界面布局", "软件工程", "翻译", "更新"] {
      let matched = SettingsSection.filteredSections(query: keyword).flatMap(\.items)
      XCTAssertTrue(matched.contains(.general), "搜索「\(keyword)」应命中 .general")
    }

    for keyword in ["额度", "代理", "模型", "API", "lm studio"] {
      let matched = SettingsSection.filteredSections(query: keyword).flatMap(\.items)
      XCTAssertTrue(matched.contains(.accounts), "搜索「\(keyword)」应命中 .accounts")
    }

    let permissionMatched = SettingsSection.filteredSections(query: "权限").flatMap(\.items)
    XCTAssertTrue(permissionMatched.contains(.permissions))

    let skillMatched = SettingsSection.filteredSections(query: "SKILL").flatMap(\.items)
    XCTAssertTrue(skillMatched.contains(.packs))

    let shotMatched = SettingsSection.filteredSections(query: "截图").flatMap(\.items)
    XCTAssertTrue(shotMatched.contains(.shot))
  }

  func testFilteredSectionsHidesEmptyCategoriesAndReturnsEmptyForUnknownQuery() {
    let groups = SettingsSection.filteredSections(query: "完全不存在的设置关键词xyz")
    XCTAssertTrue(groups.isEmpty)

    // 仅命中单个分组时隐藏其余空分组
    let workspaceGroups = SettingsSection.filteredSections(query: "工作区")
    XCTAssertEqual(workspaceGroups.map(\.category), [.system])
    XCTAssertEqual(workspaceGroups.first?.items, [.workspaces])
  }

  func testFilteredSectionsExcludeAccountsWhenIncludeAccountsIsFalse() {
    let allWithoutAccounts = SettingsSection.filteredSections(query: "", includeAccounts: false)
    XCTAssertFalse(allWithoutAccounts.flatMap(\.items).contains(.accounts))
    XCTAssertEqual(allWithoutAccounts[1].items, [.presets, .packs, .permissions])

    let quotaWithoutAccounts = SettingsSection.filteredSections(query: "额度", includeAccounts: false)
    XCTAssertFalse(quotaWithoutAccounts.flatMap(\.items).contains(.accounts))

    let proxyWithoutAccounts = SettingsSection.filteredSections(query: "代理", includeAccounts: false)
    XCTAssertTrue(proxyWithoutAccounts.isEmpty)
  }

  func testResolveInitialSectionDefaultsToGeneralAndHonorsOverrides() {
    XCTAssertEqual(SettingsView.resolveInitialSection(initialTab: nil, savedRaw: nil), .general)
    XCTAssertEqual(SettingsView.resolveInitialSection(initialTab: nil, savedRaw: "invalid"), .general)
    XCTAssertEqual(SettingsView.resolveInitialSection(initialTab: nil, savedRaw: "accounts"), .accounts)
    XCTAssertEqual(SettingsView.resolveInitialSection(initialTab: .permissions, savedRaw: "accounts"), .permissions)
  }
}
