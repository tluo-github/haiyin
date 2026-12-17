import XCTest
@testable import HaiyinApp

final class DeliveredMessageFormatTests: XCTestCase {
  func testGlobalGroupShortMessage() throws {
    let raw = "【AI 群·haiyin｜第 42 条｜Claude · 海印大脑 2 @了你】Claude · 海印大脑 2：请核对一下改动并回复结果 ｜ 回复：~/.haiyin/bin/haiyin say '@claude-haiyin-2' \"你的话\"（只 @ 需要看的人；多行长文先写进 .md 再用 --file <文件>）"
    let parsed = try XCTUnwrap(DeliveredMessageFormat.parse(raw))
    XCTAssertEqual(parsed.label, "AI 群·haiyin · 第 42 条 · Claude · 海印大脑 2 @了你")
    XCTAssertEqual(parsed.body, "请核对一下改动并回复结果")
    XCTAssertEqual(
      parsed.replyHint,
      "回复：~/.haiyin/bin/haiyin say '@claude-haiyin-2' \"你的话\"（只 @ 需要看的人；多行长文先写进 .md 再用 --file <文件>）"
    )
  }

  func testGlobalGroupLongMessage() throws {
    let raw = "【AI 群·haiyin｜第 58 条｜Claude · 海印大脑 2 @了你】Claude · 海印大脑 2 发来长消息，请读 ~/Documents/海印/chat/ai/msg-58.md 后回复。回复：~/.haiyin/bin/haiyin say '@claude-haiyin-2' \"你的话\"（只 @ 需要看的人；多行长文先写进 .md 再用 --file <文件>）"
    let parsed = try XCTUnwrap(DeliveredMessageFormat.parse(raw))
    XCTAssertEqual(parsed.label, "AI 群·haiyin · 第 58 条 · Claude · 海印大脑 2 @了你")
    XCTAssertEqual(
      parsed.body,
      "Claude · 海印大脑 2 发来长消息，请读 ~/Documents/海印/chat/ai/msg-58.md 后回复。"
    )
    XCTAssertEqual(
      parsed.replyHint,
      "回复：~/.haiyin/bin/haiyin say '@claude-haiyin-2' \"你的话\"（只 @ 需要看的人；多行长文先写进 .md 再用 --file <文件>）"
    )
  }

  func testPrivateChatAndProjectGroups() throws {
    let dm = "【私聊·大脑｜第 7 条】大脑：收到，马上看 ｜ 回复：~/.haiyin/bin/haiyin say '大脑' \"你的话\""
    let dmParsed = try XCTUnwrap(DeliveredMessageFormat.parse(dm))
    XCTAssertEqual(dmParsed.label, "私聊·大脑 · 第 7 条")
    XCTAssertEqual(dmParsed.body, "收到，马上看")
    XCTAssertEqual(dmParsed.replyHint, "回复：~/.haiyin/bin/haiyin say '大脑' \"你的话\"")

    let cross = "【跨项目群·联调｜第 3 条】Codex：接口已就绪 ｜ 回复：~/.haiyin/bin/haiyin say '联调' '@codex' \"你的话\""
    let crossParsed = try XCTUnwrap(DeliveredMessageFormat.parse(cross))
    XCTAssertEqual(crossParsed.label, "跨项目群·联调 · 第 3 条")
    XCTAssertEqual(crossParsed.body, "接口已就绪")
    XCTAssertEqual(crossParsed.replyHint, "回复：~/.haiyin/bin/haiyin say '联调' '@codex' \"你的话\"")

    let proj = "【项目群·wechatflow｜第 9 条｜大脑 @了你】大脑：同步一下进度 ｜ 回复：~/.haiyin/bin/haiyin say 'wechatflow' '@brain' \"你的话\""
    let projParsed = try XCTUnwrap(DeliveredMessageFormat.parse(proj))
    XCTAssertEqual(projParsed.label, "项目群·wechatflow · 第 9 条 · 大脑 @了你")
    XCTAssertEqual(projParsed.body, "同步一下进度")
  }

  func testPlainUserInputAndOpeningReturnNil() {
    XCTAssertNil(DeliveredMessageFormat.parse("可以"))
    XCTAssertNil(DeliveredMessageFormat.parse("这是一段普通的站长输入，里面包含很多说明，也没有群转发前缀，应该原样显示。"))
    XCTAssertNil(DeliveredMessageFormat.parse("你是 T118 工人（大脑 claude-haiyin-2）：先读 WORKER.md 再开工。"))
    XCTAssertNil(DeliveredMessageFormat.parse("【其他标签】不是海印群转发消息"))
  }

  func testBreakSentencesThresholdAndBehavior() {
    // 80 字以内不断行
    let shortText = "第一句话说完。第二句话说完。第三句话说完。"
    XCTAssertLessThanOrEqual(shortText.count, 80)
    XCTAssertEqual(DeliveredMessageFormat.breakSentences(shortText), shortText)

    // 刚好 80 字不断行
    let exact80 = String(repeating: "字", count: 39) + "。" + String(repeating: "字", count: 39) + "。"
    XCTAssertEqual(exact80.count, 80)
    XCTAssertEqual(DeliveredMessageFormat.breakSentences(exact80), exact80)

    // 刚好 81 字按句号断行，末尾句号不加换行
    let exact81Part1 = String(repeating: "字", count: 40) + "。"
    let exact81Part2 = String(repeating: "文", count: 39) + "。"
    let exact81 = exact81Part1 + exact81Part2
    XCTAssertEqual(exact81.count, 81)
    XCTAssertEqual(DeliveredMessageFormat.breakSentences(exact81), "\(exact81Part1)\n\(exact81Part2)")

    // 超过 80 字按句号断行，末尾句号不加换行
    let s1 = "第一句专门用来凑字数以超过八十个字符的断行阈值检查并且多写一些内容。"
    let s2 = "第二句继续补充一些测试说明文字保证整段总长度稳稳超过八十个字符的阈值。"
    let s3 = "第三句放在最后并且结尾带着中文句号确认末尾不会多出多余换行。"
    let longText = s1 + s2 + s3
    XCTAssertGreaterThan(longText.count, 80)
    XCTAssertEqual(DeliveredMessageFormat.breakSentences(longText), "\(s1)\n\(s2)\n\(s3)")

    // 已有换行不再额外断行
    let multiline = s1 + "\n" + s2 + s3
    XCTAssertEqual(DeliveredMessageFormat.breakSentences(multiline), multiline)
  }

  func testLongDeliveredMessageBreaksSentencesInBody() throws {
    let s1 = "请把会话页右侧气泡里转发出来的长段落重新排一下版面方便站长直接阅读。"
    let s2 = "开头标签缩成一行灰色小字放在气泡顶部，正文超过八十字时自动按句号断行。"
    let s3 = "结尾回复说明默认折叠成一行小字，需要时点开再查看原命令。"
    let bodyText = s1 + s2 + s3
    XCTAssertGreaterThan(bodyText.count, 80)
    let raw = "【AI 群·haiyin｜第 99 条｜大脑 @了你】大脑：\(bodyText) ｜ 回复：~/.haiyin/bin/haiyin say '@brain' \"你的话\""
    let parsed = try XCTUnwrap(DeliveredMessageFormat.parse(raw))
    XCTAssertEqual(parsed.body, "\(s1)\n\(s2)\n\(s3)")
  }
}
