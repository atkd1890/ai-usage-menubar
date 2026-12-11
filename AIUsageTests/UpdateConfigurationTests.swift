import Foundation
import XCTest
@testable import AIUsage

final class UpdateConfigurationTests: XCTestCase {
    func testUpstreamSparkleUpdateConfigurationIsRemovedFromAppBundle() {
        let info = Bundle.main.infoDictionary
        let removedKeys = [
            "SUFeedURL",
            "SUPublicEDKey",
            "SUEnableAutomaticChecks",
            "SUAllowsAutomaticUpdates",
            "SUAutomaticallyUpdate",
            "SURequireSignedFeed",
            "SUScheduledCheckInterval",
            "SUVerifyUpdateBeforeExtraction",
        ]

        for key in removedKeys {
            XCTAssertNil(info?[key], "Expected \(key) to be removed from Info.plist")
        }
    }

    func testUpstreamNoticeHidesSyncedCommitAndFormatsShortSHAForNewerCommits() {
        XCTAssertEqual(UpdateController.syncedUpstreamCommit, "8e79719e44c738f62bea168695ebe88514febf6c")

        let invalidOrSynced = [
            nil,
            "",
            "   ",
            "0.5.0",
            "8e79719",
            "8e79719e44c738f62bea168695ebe88514febf6c",
            "8E79719E44C738F62BEA168695EBE88514FEBF6C",
            "zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz",
            "abcdef0123456789abcdef0123456789abcdef0",
        ]
        for candidate in invalidOrSynced {
            XCTAssertNil(
                UpdateController.visibleUpstreamCommit(candidate),
                "Expected nil for \(String(describing: candidate))"
            )
        }

        XCTAssertEqual(
            UpdateController.visibleUpstreamCommit("ABCDEF0123456789ABCDEF0123456789ABCDEF01"),
            "abcdef0"
        )
        XCTAssertEqual(
            UpdateController.visibleUpstreamCommit("  8252849000000000000000000000000000000000\n"),
            "8252849"
        )
    }

    func testCommitParserAcceptsPlainSHAAndJSONResponses() {
        XCTAssertEqual(
            UpdateController.parseLatestUpstreamCommit(
                from: Data("  8E79719E44C738F62BEA168695EBE88514FEBF6C \n".utf8)
            ),
            "8e79719e44c738f62bea168695ebe88514febf6c"
        )
        XCTAssertEqual(
            UpdateController.parseLatestUpstreamCommit(
                from: Data(#"{"sha":"8252849000000000000000000000000000000000"}"#.utf8)
            ),
            "8252849000000000000000000000000000000000"
        )

        XCTAssertNil(UpdateController.parseLatestUpstreamCommit(from: Data()))
        XCTAssertNil(UpdateController.parseLatestUpstreamCommit(from: Data("8e79719".utf8)))
        XCTAssertNil(UpdateController.parseLatestUpstreamCommit(from: Data("not-a-sha".utf8)))
        XCTAssertNil(UpdateController.parseLatestUpstreamCommit(from: Data(#"{"sha":"invalid"}"#.utf8)))
        XCTAssertNil(UpdateController.parseLatestUpstreamCommit(from: Data("{broken".utf8)))
    }

    @MainActor
    func testPassiveUpstreamCommitCheckPersistsDailyThrottleAndRestoresAcrossRestarts() async {
        let suiteName = "com.atkd1890.aiusage.tests.update.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let clock = MutableTestClock(now: Date(timeIntervalSince1970: 1_700_000_000))
        let client = StubCommitHTTPClient()

        let controller = UpdateController(
            startingUpdater: false,
            httpClient: client,
            defaults: defaults,
            now: { clock.now }
        )

        let upstreamSHA = "abcdef0123456789abcdef0123456789abcdef01"
        await client.setResponse(statusCode: 200, body: Data("\(upstreamSHA)\n".utf8))
        await controller.refreshUpstreamCommitIfDue()

        let request = await client.lastRequest
        XCTAssertEqual(request?.url, UpdateController.upstreamCommitURL)
        XCTAssertEqual(request?.headers["Accept"], "application/vnd.github.sha")
        XCTAssertEqual(request?.headers["User-Agent"], "AIUsage")
        XCTAssertEqual(controller.availableVersion, "abcdef0")
        XCTAssertTrue(controller.isUpdateAvailable)
        XCTAssertFalse(controller.isChecking)

        let requestsBeforeNoOp = await client.requestCount
        controller.checkForUpdates()
        let requestsAfterNoOp = await client.requestCount
        XCTAssertEqual(requestsAfterNoOp, requestsBeforeNoOp)

        // New instance within 24h restores persisted short SHA without hitting the network.
        clock.now = clock.now.addingTimeInterval(3_600)
        let restartedController = UpdateController(
            startingUpdater: false,
            httpClient: client,
            defaults: defaults,
            now: { clock.now }
        )
        XCTAssertEqual(restartedController.availableVersion, "abcdef0")
        XCTAssertGreaterThan(restartedController.remainingIntervalUntilNextCheck(), 80_000)

        await restartedController.refreshUpstreamCommitIfDue()
        let requestsWhileThrottled = await client.requestCount
        XCTAssertEqual(requestsWhileThrottled, requestsAfterNoOp)

        // Transient failure after 24h keeps the previously seen commit visible.
        clock.now = clock.now.addingTimeInterval(86_400)
        await client.setResponse(statusCode: 503, body: Data())
        await restartedController.refreshUpstreamCommitIfDue()
        let requestsAfterFailure = await client.requestCount
        XCTAssertEqual(requestsAfterFailure, requestsWhileThrottled + 1)
        XCTAssertEqual(restartedController.availableVersion, "abcdef0")

        // Next check once synced upstream commit matches clears the notice.
        await client.setResponse(statusCode: 200, body: Data(UpdateController.syncedUpstreamCommit.utf8))
        await restartedController.refreshUpstreamCommit()
        XCTAssertNil(restartedController.availableVersion)
        XCTAssertFalse(restartedController.isUpdateAvailable)
        XCTAssertFalse(restartedController.isChecking)
    }
}

private final class MutableTestClock: @unchecked Sendable {
    var now: Date

    init(now: Date) {
        self.now = now
    }
}

private actor StubCommitHTTPClient: HTTPClient {
    private var statusCode = 200
    private var body = Data()
    private(set) var requestCount = 0
    private(set) var lastRequest: HTTPRequest?

    func setResponse(statusCode: Int, body: Data) {
        self.statusCode = statusCode
        self.body = body
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        requestCount += 1
        lastRequest = request
        return HTTPResponse(statusCode: statusCode, headers: [:], body: body)
    }
}
