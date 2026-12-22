import XCTest
@testable import AIUsage

final class ClaudeBreakdownTests: XCTestCase {
    private let now = ISO8601DateFormatter().date(from: "2026-11-12T00:00:00Z")!
    private func body(_ rows: [[String: Any]]) -> [String: Any] { [
        "seven_day": ["utilization": 34, "resets_at": "2026-11-18T02:59:59Z"],
        "seven_day_breakdown": ["as_of": "2026-11-11T16:35:31Z", "window_started_at": "2026-11-11T02:59:59Z", "rows": rows]
    ] }
    private var rows: [[String: Any]] { [
        ["key": "claude_code", "display_name": "Claude Code", "percent": 0],
        ["key": "chat", "display_name": "Chats", "percent": 0],
        ["key": "cowork", "display_name": "Cowork", "percent": 100],
        ["key": "other", "display_name": "Other", "percent": 0]
    ] }
    func testActualClaudeSchemaMapsSurfaceSharesWithoutCreatingQuotaWindows() throws {
        let response = HTTPResponse(statusCode: 200, headers: [:], body: try JSONSerialization.data(withJSONObject: body(rows)))
        let value = try ClaudeUsageMapper.map(response: response, credentials: ClaudeOAuth(), now: now)
        XCTAssertEqual(value.windows.map(\.kind), [.weekly])
        XCTAssertEqual(value.consumptionShares.map(\.id), ["claude_code", "chat", "cowork", "other"])
        XCTAssertEqual(value.consumptionShares.map(\.percent), [0, 0, 100, 0])
        XCTAssertEqual(value.consumptionShares.first?.title, "Code")
        XCTAssertFalse(value.availableMenuBarItems.contains { $0.metric == .chat })
    }
    func testPartialDuplicateAndInvalidBreakdownsAreNotInvented() {
        XCTAssertNil(ClaudeUsageMapper.consumptionBreakdown(body([["key": "chat", "display_name": "Chats", "percent": 30]]), now: now))
        XCTAssertNil(ClaudeUsageMapper.consumptionBreakdown(body(rows + [rows[0]]), now: now))
        XCTAssertNil(ClaudeUsageMapper.consumptionBreakdown(body([["key": "chat", "display_name": "Chats", "percent": -1]]), now: now))
        XCTAssertNil(ClaudeUsageMapper.consumptionBreakdown([:], now: now))
    }
    func testExpiredAndFutureDatedBreakdownsAreHidden() {
        XCTAssertNil(ClaudeUsageMapper.consumptionBreakdown(body(rows), now: now.addingTimeInterval(14 * 86400)))
        XCTAssertNil(ClaudeUsageMapper.consumptionBreakdown(body(rows), now: now.addingTimeInterval(-7 * 86400)))
    }
    func testPreviousPeriodBreakdownIsNotAttachedToNewWeeklyQuota() {
        var next = body(rows)
        next["seven_day"] = ["utilization": 5, "resets_at": "2026-11-25T02:59:59Z"]
        XCTAssertNil(ClaudeUsageMapper.consumptionBreakdown(next, now: now.addingTimeInterval(7 * 86400)))
    }

    func testZeroSharesRequireConfirmedZeroWeeklyUse() {
        let empty = [["key": "chat", "display_name": "Chats", "percent": 0]] as [[String: Any]]
        XCTAssertNil(ClaudeUsageMapper.consumptionBreakdown(body(empty), now: now))
        var zero = body(empty)
        zero["seven_day"] = ["utilization": 0, "resets_at": "2026-11-18T02:59:59Z"]
        XCTAssertEqual(ClaudeUsageMapper.consumptionBreakdown(zero, now: now)?.shares.first?.percent, 0)
    }

    func testClaudeDuetBreakdownMapsToDuetTitleAndSubtitleIncludesDuet() throws {
        let duetRows: [[String: Any]] = [
            ["key": "claude_code", "display_name": "Claude Code", "percent": 50],
            ["key": "chat", "display_name": "Chats", "percent": 30],
            ["key": "cowork", "display_name": "Cowork", "percent": 10],
            ["key": "claude_duet", "display_name": "Claude Duet", "percent": 10]
        ]
        let response = HTTPResponse(statusCode: 200, headers: [:], body: try JSONSerialization.data(withJSONObject: body(duetRows)))
        let value = try ClaudeUsageMapper.map(response: response, credentials: ClaudeOAuth(), now: now)
        XCTAssertEqual(value.consumptionShares.map(\.id), ["claude_code", "chat", "cowork", "claude_duet"])
        XCTAssertEqual(value.consumptionShares.last?.title, "Duet")
        XCTAssertEqual(value.dashboardSubtitle, "Shared account limits • Chat, Code, Cowork & Duet")
    }

    func testActiveMapleSundialMapsPromoCreditsTotalAndExpiryWithoutQuotaWindow() throws {
        var payload = body(rows)
        payload["maple_sundial"] = [
            "utilization": 2.5,
            "resets_at": "2026-11-18T02:59:59Z",
            "limit_dollars": 500,
            "used_dollars": 12.5,
            "remaining_dollars": 487.5,
            "state": "available",
            "ends_at": "2026-12-10T07:59:59Z",
            "started": true,
            "total_used_dollars": 12.5,
            "total_limit_dollars": 3500.0
        ]
        let response = HTTPResponse(statusCode: 200, headers: [:], body: try JSONSerialization.data(withJSONObject: payload))
        let value = try ClaudeUsageMapper.map(response: response, credentials: ClaudeOAuth(), now: now)

        XCTAssertEqual(value.windows.map(\.kind), [.weekly])
        XCTAssertFalse(value.availableMenuBarItems.contains { $0.metric != .weekly })

        let credits = try XCTUnwrap(value.usageDetails.first { $0.id == "claude.duet.promo.credits" })
        XCTAssertEqual(credits.title, "Duet Promo Credits")
        let progress = try XCTUnwrap(credits.boundedProgress)
        XCTAssertEqual(progress.currencyCode, "USD")
        XCTAssertEqual(progress.used, 12.5, accuracy: 0.001)
        XCTAssertEqual(progress.limit, 500, accuracy: 0.001)
        XCTAssertNotNil(progress.resetsAt)
        XCTAssertTrue(progress.valueText(for: .used).hasSuffix("used"))
        XCTAssertTrue(progress.valueText(for: .remaining).hasSuffix("left"))
        XCTAssertTrue(progress.valueText(for: .used).contains("12.50"))
        XCTAssertTrue(progress.valueText(for: .remaining).contains("487.50"))

        XCTAssertEqual(try XCTUnwrap(progress.totalUsed), 12.5, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(progress.totalLimit), 3500, accuracy: 0.001)
        XCTAssertNotNil(progress.endsAt)
        let totalUsedText = try XCTUnwrap(progress.totalValueText(for: .used))
        XCTAssertTrue(totalUsedText.contains("12.50"))
        XCTAssertTrue(totalUsedText.contains("3,500.00"))
        XCTAssertTrue(totalUsedText.hasSuffix("used"))
        let totalLeftText = try XCTUnwrap(progress.totalValueText(for: .remaining))
        XCTAssertTrue(totalLeftText.contains("3,487.50"))
        XCTAssertTrue(totalLeftText.contains("3,500.00"))
        XCTAssertTrue(totalLeftText.hasSuffix("left"))

        XCTAssertNil(value.usageDetails.first { $0.id == "claude.duet.promo.total" })
        XCTAssertNil(value.usageDetails.first { $0.id == "claude.duet.promo.ends" })
    }

    func testMapleSundialZeroAndExhaustedStates() throws {
        var zeroPayload = body(rows)
        zeroPayload["maple_sundial"] = [
            "limit_dollars": 500,
            "used_dollars": 0,
            "remaining_dollars": 500,
            "state": "available",
            "started": true,
            "ends_at": "2026-12-10T07:59:59Z"
        ]
        let zeroResp = HTTPResponse(statusCode: 200, headers: [:], body: try JSONSerialization.data(withJSONObject: zeroPayload))
        let zeroSnapshot = try ClaudeUsageMapper.map(response: zeroResp, credentials: ClaudeOAuth(), now: now)
        let zeroProgress = try XCTUnwrap(zeroSnapshot.usageDetails.first { $0.id == "claude.duet.promo.credits" }?.boundedProgress)
        XCTAssertEqual(zeroProgress.used, 0, accuracy: 0.001)
        XCTAssertEqual(zeroProgress.limit, 500, accuracy: 0.001)

        var exhaustedPayload = body(rows)
        exhaustedPayload["maple_sundial"] = [
            "limit_dollars": 500,
            "used_dollars": 500,
            "remaining_dollars": 0,
            "state": "exhausted",
            "started": true,
            "ends_at": "2026-12-10T07:59:59Z"
        ]
        let exhaustedResp = HTTPResponse(statusCode: 200, headers: [:], body: try JSONSerialization.data(withJSONObject: exhaustedPayload))
        let exhaustedSnapshot = try ClaudeUsageMapper.map(response: exhaustedResp, credentials: ClaudeOAuth(), now: now)
        let exhaustedProgress = try XCTUnwrap(exhaustedSnapshot.usageDetails.first { $0.id == "claude.duet.promo.credits" }?.boundedProgress)
        XCTAssertEqual(exhaustedProgress.used, 500, accuracy: 0.001)
        XCTAssertEqual(exhaustedProgress.fraction(for: .remaining), 0)
        XCTAssertEqual(exhaustedSnapshot.usageDetails.first { $0.id == "claude.duet.promo.status" }?.value, "Exhausted")
    }

    func testMapleSundialDailyCapLockedStatusAndAvailableAgain() throws {
        var payload = body(rows)
        payload["maple_sundial"] = [
            "limit_dollars": 500,
            "used_dollars": 75,
            "remaining_dollars": 425,
            "daily_limit_dollars": 75,
            "daily_remaining_dollars": 0,
            "daily_resets_at": "2026-11-12T12:00:00Z",
            "locked_reason": "daily_limit_reached",
            "state": "locked",
            "available_again_at": "2026-11-12T12:00:00Z",
            "started": true,
            "ends_at": "2026-12-10T07:59:59Z"
        ]
        let response = HTTPResponse(statusCode: 200, headers: [:], body: try JSONSerialization.data(withJSONObject: payload))
        let value = try ClaudeUsageMapper.map(response: response, credentials: ClaudeOAuth(), now: now)

        let daily = try XCTUnwrap(value.usageDetails.first { $0.id == "claude.duet.promo.daily.credits" }?.boundedProgress)
        XCTAssertEqual(daily.used, 75, accuracy: 0.001)
        XCTAssertEqual(daily.limit, 75, accuracy: 0.001)
        XCTAssertEqual(daily.currencyCode, "USD")
        XCTAssertNotNil(daily.resetsAt)

        XCTAssertEqual(value.usageDetails.first { $0.id == "claude.duet.promo.status" }?.value, "Daily Limit Reached")
        XCTAssertNotNil(value.usageDetails.first { $0.id == "claude.duet.promo.available_again" }?.targetDate)
    }

    func testMapleSundialExpiredNotStartedOrNullProducesNoPromoDetails() throws {
        for candidate: Any in [
            NSNull(),
            ["started": false, "limit_dollars": 500, "used_dollars": 0, "ends_at": "2026-12-10T07:59:59Z"],
            ["started": true, "limit_dollars": 500, "used_dollars": 0, "ends_at": "2026-11-11T00:00:00Z"]
        ] {
            var payload = body(rows)
            payload["maple_sundial"] = candidate
            let response = HTTPResponse(statusCode: 200, headers: [:], body: try JSONSerialization.data(withJSONObject: payload))
            let value = try ClaudeUsageMapper.map(response: response, credentials: ClaudeOAuth(), now: now)
            XCTAssertFalse(value.usageDetails.contains { $0.id.hasPrefix("claude.duet.promo.") })
        }
    }

    func testActiveHarborLanternMapsOneTimeCreditWithoutQuotaWindowOrSchemaWarning() throws {
        var payload = body(rows)
        payload["harbor_lantern"] = [
            "utilization": 25.0,
            "resets_at": "2026-12-01T00:00:00Z",
            "limit_dollars": 20.0,
            "remaining_dollars": 15.0
        ]
        let response = HTTPResponse(statusCode: 200, headers: [:], body: try JSONSerialization.data(withJSONObject: payload))
        let value = try ClaudeUsageMapper.map(response: response, credentials: ClaudeOAuth(), now: now)

        XCTAssertEqual(value.windows.map(\.kind), [.weekly])
        XCTAssertFalse(value.availableMenuBarItems.contains { $0.metric != .weekly })
        XCTAssertFalse(value.diagnosticWarnings.contains { $0.id.hasPrefix("schema.") && $0.detail.contains("harbor_lantern") })

        let credit = try XCTUnwrap(value.usageDetails.first { $0.id == "claude.one_time.credits" })
        XCTAssertEqual(credit.title, "One-time Credit")
        let progress = try XCTUnwrap(credit.boundedProgress)
        XCTAssertEqual(progress.label, "One-time")
        XCTAssertEqual(progress.currencyCode, "USD")
        XCTAssertEqual(progress.used, 5.0, accuracy: 0.001)
        XCTAssertEqual(progress.limit, 20.0, accuracy: 0.001)
        XCTAssertNil(progress.resetsAt)
        XCTAssertNotNil(progress.endsAt)
        XCTAssertEqual(progress.resetNote, "One-time credit")
    }

    func testHarborLanternZeroExhaustedAndLockedReason() throws {
        var zeroPayload = body(rows)
        zeroPayload["harbor_lantern"] = [
            "limit_dollars": 20.0,
            "used_dollars": 0.0,
            "remaining_dollars": 20.0,
            "resets_at": "2026-12-01T00:00:00Z"
        ]
        let zeroResp = HTTPResponse(statusCode: 200, headers: [:], body: try JSONSerialization.data(withJSONObject: zeroPayload))
        let zeroSnapshot = try ClaudeUsageMapper.map(response: zeroResp, credentials: ClaudeOAuth(), now: now)
        let zeroProgress = try XCTUnwrap(zeroSnapshot.usageDetails.first { $0.id == "claude.one_time.credits" }?.boundedProgress)
        XCTAssertEqual(zeroProgress.used, 0.0, accuracy: 0.001)
        XCTAssertEqual(zeroProgress.limit, 20.0, accuracy: 0.001)

        var lockedPayload = body(rows)
        lockedPayload["harbor_lantern"] = [
            "limit_dollars": 20.0,
            "remaining_dollars": 0.0,
            "locked_reason": "credit_exhausted",
            "resets_at": "2026-12-01T00:00:00Z"
        ]
        let lockedResp = HTTPResponse(statusCode: 200, headers: [:], body: try JSONSerialization.data(withJSONObject: lockedPayload))
        let lockedSnapshot = try ClaudeUsageMapper.map(response: lockedResp, credentials: ClaudeOAuth(), now: now)
        let lockedProgress = try XCTUnwrap(lockedSnapshot.usageDetails.first { $0.id == "claude.one_time.credits" }?.boundedProgress)
        XCTAssertEqual(lockedProgress.used, 20.0, accuracy: 0.001)
        XCTAssertEqual(lockedProgress.fraction(for: .remaining), 0)
        XCTAssertEqual(lockedSnapshot.usageDetails.first { $0.id == "claude.one_time_credit.status" }?.value, "Credit Exhausted")
    }

    func testHarborLanternExpiredNullOrMalformedProducesNoDetails() throws {
        for candidate: Any in [
            NSNull(),
            ["limit_dollars": 20.0, "remaining_dollars": 15.0, "resets_at": "2026-11-11T00:00:00Z"],
            ["utilization": 25.0, "resets_at": "2026-12-01T00:00:00Z"]
        ] {
            var payload = body(rows)
            payload["harbor_lantern"] = candidate
            let response = HTTPResponse(statusCode: 200, headers: [:], body: try JSONSerialization.data(withJSONObject: payload))
            let value = try ClaudeUsageMapper.map(response: response, credentials: ClaudeOAuth(), now: now)
            XCTAssertFalse(value.usageDetails.contains { $0.id.hasPrefix("claude.one_time") })
        }
    }

    func testHarborLanternAppearsBeforeMapleSundialInUsageDetails() throws {
        var payload = body(rows)
        payload["harbor_lantern"] = [
            "limit_dollars": 20.0,
            "remaining_dollars": 15.0,
            "resets_at": "2026-12-01T00:00:00Z"
        ]
        payload["maple_sundial"] = [
            "limit_dollars": 500.0,
            "used_dollars": 10.0,
            "remaining_dollars": 490.0,
            "state": "available",
            "started": true,
            "ends_at": "2026-12-10T07:59:59Z"
        ]
        let response = HTTPResponse(statusCode: 200, headers: [:], body: try JSONSerialization.data(withJSONObject: payload))
        let value = try ClaudeUsageMapper.map(response: response, credentials: ClaudeOAuth(), now: now)
        let oneTimeIndex = try XCTUnwrap(value.usageDetails.firstIndex { $0.id == "claude.one_time.credits" })
        let duetIndex = try XCTUnwrap(value.usageDetails.firstIndex { $0.id == "claude.duet.promo.credits" })
        XCTAssertLessThan(oneTimeIndex, duetIndex)
    }
}
