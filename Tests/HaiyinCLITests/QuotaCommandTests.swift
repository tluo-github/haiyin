import Foundation
import XCTest
@testable import haiyin

/// T117：`haiyin quota` 渲染、过滤、告警标记、过期提示与异常处理单测。
final class QuotaCommandTests: XCTestCase {
  private let shanghai = TimeZone(identifier: "Asia/Shanghai")!

  private func isoDate(_ raw: String) -> Date {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime]
    return f.date(from: raw)!
  }

  private let sampleJSON = """
  {
    "generated_at": "2026-12-16T10:23:08+08:00",
    "schema": 1,
    "quotlet_version": "0.14.0",
    "accounts": [
      {
        "email": "alice@example.com",
        "plan": "pro",
        "profile": "default",
        "tool": "claude",
        "windows": [
          {
            "id": "five_hour",
            "used_percent": 3.9,
            "resets_at": "2026-12-16T14:50:00+08:00",
            "estimated": true,
            "official_used_percent": 3,
            "official_at": "2026-12-16T10:20:00+08:00"
          },
          {
            "id": "seven_day",
            "used_percent": 88,
            "resets_at": "2026-12-20T03:00:00+08:00"
          }
        ]
      },
      {
        "email": "alice@example.com",
        "plan": "plus",
        "profile": "default",
        "tool": "codex",
        "windows": [
          {
            "id": "five_hour",
            "used_percent": 0,
            "resets_at": "2026-12-16T13:28:28+08:00"
          },
          {
            "id": "seven_day",
            "used_percent": 100,
            "resets_at": "2026-12-19T15:37:23+08:00"
          }
        ]
      },
      {
        "email": "bob1@example.com",
        "plan": "Pro",
        "profile": "bob",
        "tool": "agy",
        "windows": [
          {
            "id": "five_hour",
            "used_percent": 0,
            "resets_at": "2026-12-16T13:29:00+08:00"
          },
          {
            "id": "seven_day",
            "used_percent": 33.8,
            "resets_at": "2026-12-22T10:46:00+08:00"
          }
        ]
      }
    ]
  }
  """

  func testRenderThreeToolsMatchesExpectedFormat() throws {
    let now = isoDate("2026-12-16T10:25:20+08:00")
    let out = try QuotaCommand.render(
      data: Data(sampleJSON.utf8),
      tools: [],
      now: now,
      timeZone: shanghai
    )

    let expected = [
      "知量 10:23 更新（2 分钟前）",
      "claude alice@example.com  5h 4% 14:50 | 周 88% 12-20 03:00",
      "codex  alice@example.com  5h 0% 13:28 | 周 100% 12-19 15:37 见底",
      "agy    bob1@example.com   5h 0% 13:29 | 周 34% 12-22 10:46",
    ].joined(separator: "\n")
    XCTAssertEqual(out, expected)
  }

  func testToolFilteringPreservesOriginalOrder() throws {
    let now = isoDate("2026-12-16T10:25:20+08:00")
    let out = try QuotaCommand.render(
      data: Data(sampleJSON.utf8),
      tools: ["agy", "claude"],
      now: now,
      timeZone: shanghai
    )

    let lines = out.components(separatedBy: "\n")
    XCTAssertEqual(lines.count, 3)
    XCTAssertEqual(lines[0], "知量 10:23 更新（2 分钟前）")
    XCTAssertTrue(lines[1].hasPrefix("claude "))
    XCTAssertTrue(lines[2].hasPrefix("agy "))
    XCTAssertFalse(out.contains("codex"))
  }

  func testHighUsageTagsFiveHourSevenDayAndBoth() throws {
    let json = """
    {
      "generated_at": "2026-12-16T10:23:08+08:00",
      "accounts": [
        {
          "email": "a@example.com",
          "tool": "claude",
          "windows": [
            {"id": "five_hour", "used_percent": 90, "resets_at": "2026-12-16T15:00:00+08:00"},
            {"id": "seven_day", "used_percent": 50, "resets_at": "2026-12-20T03:00:00+08:00"}
          ]
        },
        {
          "email": "b@example.com",
          "tool": "codex",
          "windows": [
            {"id": "five_hour", "used_percent": 20},
            {"id": "seven_day", "used_percent": 91.6, "resets_at": "2026-12-19T15:37:00+08:00"}
          ]
        },
        {
          "email": "c@example.com",
          "tool": "agy",
          "windows": [
            {"id": "five_hour", "used_percent": 95, "resets_at": "2026-12-16T13:00:00+08:00"},
            {"id": "seven_day", "used_percent": 98},
            {"id": "monthly", "used_percent": 12.4, "resets_at": "2026-12-31T23:59:00+08:00"}
          ]
        }
      ]
    }
    """
    let now = isoDate("2026-12-16T10:23:20+08:00")
    let out = try QuotaCommand.render(
      data: Data(json.utf8),
      tools: [],
      now: now,
      timeZone: shanghai
    )
    let lines = out.components(separatedBy: "\n")
    XCTAssertEqual(lines[0], "知量 10:23 更新（刚刚）")
    XCTAssertEqual(lines[1], "claude a@example.com  5h 90% 15:00 | 周 50% 12-20 03:00 不派")
    XCTAssertEqual(lines[2], "codex  b@example.com  5h 20% | 周 92% 12-19 15:37 见底")
    XCTAssertEqual(lines[3], "agy    c@example.com  5h 95% 13:00 | 周 98% | monthly 12% 12-31 23:59 不派 见底")
  }

  func testStaleNoticeAfterTenMinutes() throws {
    // 刚好 10 分钟不提示过期
    let exactTenMin = isoDate("2026-12-16T10:33:08+08:00")
    let freshOut = try QuotaCommand.render(
      data: Data(sampleJSON.utf8),
      tools: ["claude"],
      now: exactTenMin,
      timeZone: shanghai
    )
    XCTAssertFalse(freshOut.contains("已过期"))

    // 超过 10 分钟（15 分钟前）在首行后插入过期提示
    let fifteenMinLater = isoDate("2026-12-16T10:38:08+08:00")
    let staleOut = try QuotaCommand.render(
      data: Data(sampleJSON.utf8),
      tools: ["claude"],
      now: fifteenMinLater,
      timeZone: shanghai
    )
    let lines = staleOut.components(separatedBy: "\n")
    XCTAssertEqual(lines[0], "知量 10:23 更新（15 分钟前）")
    XCTAssertEqual(lines[1], "已过期 15 分钟，可用 haiyin usage <工具> --refresh")
    XCTAssertTrue(lines[2].hasPrefix("claude "))
  }

  func testRenderJSONOutputsFilteredRawAccounts() throws {
    let jsonOut = try QuotaCommand.renderJSON(
      data: Data(sampleJSON.utf8),
      tools: ["claude"]
    )
    let parsed = try JSONSerialization.jsonObject(with: Data(jsonOut.utf8)) as? [[String: Any]]
    let accounts = try XCTUnwrap(parsed)
    XCTAssertEqual(accounts.count, 1)
    XCTAssertEqual(accounts[0]["tool"] as? String, "claude")
    XCTAssertEqual(accounts[0]["plan"] as? String, "pro")
    let windows = try XCTUnwrap(accounts[0]["windows"] as? [[String: Any]])
    XCTAssertEqual(windows[0]["official_used_percent"] as? Int, 3)
    XCTAssertFalse(jsonOut.contains("不派"))
    XCTAssertFalse(jsonOut.contains("见底"))
  }

  func testInvalidJSONThrowsError() {
    let now = isoDate("2026-12-16T10:25:00+08:00")

    XCTAssertThrowsError(
      try QuotaCommand.render(data: Data("{not json".utf8), tools: [], now: now, timeZone: shanghai)
    )
    XCTAssertThrowsError(
      try QuotaCommand.render(data: Data("{\"accounts\":[]}".utf8), tools: [], now: now, timeZone: shanghai)
    )
    XCTAssertThrowsError(
      try QuotaCommand.render(
        data: Data("{\"generated_at\":\"2026-12-16T10:23:08+08:00\"}".utf8),
        tools: [],
        now: now,
        timeZone: shanghai
      )
    )
    XCTAssertThrowsError(
      try QuotaCommand.renderJSON(data: Data("[]".utf8), tools: [])
    )
  }
}
