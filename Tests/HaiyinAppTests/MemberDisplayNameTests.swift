@testable import HaiyinCore
import XCTest
@testable import HaiyinApp

final class MemberDisplayNameTests: XCTestCase {
  func testMemberDisplayNameWithWorkspaceChineseName() {
    let config = HaiyinConfig(workspaces: [
      HaiyinProject(name: "haiyin", path: "~/Code/haiyin", displayName: "海印"),
      HaiyinProject(name: "zongchi", path: "~/Code/zongchi", displayName: "总持"),
    ])

    XCTAssertEqual(
      config.memberDisplayName("Claude · 海印大脑", project: "haiyin"),
      "海印 · Claude · 海印大脑"
    )
    XCTAssertEqual(
      config.memberDisplayName("投产 · 知量 iOS 改名", project: "zongchi"),
      "总持 · 投产 · 知量 iOS 改名"
    )
    // 已有相同项目前缀不重复叠加
    XCTAssertEqual(
      config.memberDisplayName("海印 · Claude · 海印大脑", project: "haiyin"),
      "海印 · Claude · 海印大脑"
    )
  }

  func testMemberDisplayNameWithoutWorkspaceChineseNameFallsBackToProjectName() {
    let config = HaiyinConfig(workspaces: [
      HaiyinProject(name: "demo-audio", path: "~/Code/demo-audio", displayName: nil),
      HaiyinProject(name: "demo-asr", path: "~/Code/demo-asr", displayName: "   "),
    ])

    XCTAssertEqual(
      config.memberDisplayName("Claude · 音频", project: "demo-audio"),
      "demo-audio · Claude · 音频"
    )
    XCTAssertEqual(
      config.memberDisplayName("Codex · 字幕", project: "demo-asr"),
      "demo-asr · Codex · 字幕"
    )
    // 未在 workspaces 里登记的项目也回退原项目名
    XCTAssertEqual(
      config.memberDisplayName("agy · T107", project: "unregistered-repo"),
      "unregistered-repo · agy · T107"
    )
  }

  func testMemberDisplayNameWithoutProjectOrSpecialRoles() {
    let config = HaiyinConfig(workspaces: [
      HaiyinProject(name: "haiyin", path: "~/Code/haiyin", displayName: "海印"),
    ])

    // 无项目（nil / 空 / 空白 / 「其他」）不加前缀
    XCTAssertEqual(config.memberDisplayName("Claude · 自由会话", project: nil), "Claude · 自由会话")
    XCTAssertEqual(config.memberDisplayName("Claude · 自由会话", project: ""), "Claude · 自由会话")
    XCTAssertEqual(config.memberDisplayName("Claude · 自由会话", project: "  "), "Claude · 自由会话")
    XCTAssertEqual(config.memberDisplayName("Claude · 自由会话", project: ChatStore.otherProjectName), "Claude · 自由会话")

    // 站长、user、system 即使带有项目字段也不加前缀
    XCTAssertEqual(config.memberDisplayName("站长", project: "haiyin"), "站长")
    XCTAssertEqual(config.memberDisplayName("user", project: "haiyin"), "user")
    XCTAssertEqual(config.memberDisplayName("system", project: "haiyin"), "system")
    XCTAssertEqual(config.memberDisplayName("System", project: "haiyin"), "System")
  }

  func testSpeakerNamesCountsDistinctSpeakersOnly() {
    let brain = MemberRecord(
      id: "claude-haiyin",
      name: "Claude · 海印大脑",
      tool: .claude,
      path: "/tmp/haiyin",
      project: "haiyin",
      role: .brain
    )
    let silentMember = MemberRecord(
      id: "codex-silent",
      name: "Codex · 从未发言",
      tool: .codex,
      path: "/tmp/haiyin-w1",
      project: "haiyin",
      role: .worker
    )

    func makeItem(_ seq: Int, from: String) -> ChatStore.TimelineItem {
      ChatStore.TimelineItem(
        room: ChatStore.globalRoomName,
        kind: .group,
        message: ChatMessage(seq: seq, ts: "2026-12-15T10:00:0\(seq)+08:00", from: from, to: [], text: "hi")
      )
    }

    let items = [
      makeItem(1, from: "system"),
      makeItem(2, from: "站长"),
      makeItem(3, from: "user"),
      makeItem(4, from: "claude-haiyin"),
      makeItem(5, from: "Claude · 海印大脑"), // 与上一条为同一已登记成员，应去重
      makeItem(6, from: "agy · T107"),
      makeItem(7, from: "agy · T107"),
    ]

    let speakers = ChatThreadsModel.speakerNames(in: items, registered: [brain, silentMember])
    XCTAssertEqual(speakers, ["Claude · 海印大脑", "agy · T107"])
  }
}
