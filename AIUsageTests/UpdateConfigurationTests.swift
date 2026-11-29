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

    func testUpstreamNoticeHidesSyncedAndOlderVersionsUntilNewerReleaseAppears() {
        XCTAssertEqual(UpdateController.syncedUpstreamVersion, "0.5.0")

        for suppressed in [nil, "", "   ", "0.4.0", "0.4.9", "0.5", "0.5.0", "v0.5.0", "0.5.0-beta.1", "abc", "0..5"] {
            XCTAssertNil(UpdateController.visibleUpstreamVersion(suppressed), "Expected nil for \(String(describing: suppressed))")
        }

        for expected in ["0.5.1", "0.6.0", "0.10.0", "1.0.0", "v0.5.1", "0.5.1-beta.1"] {
            XCTAssertEqual(UpdateController.visibleUpstreamVersion(expected), expected)
        }
        XCTAssertEqual(UpdateController.visibleUpstreamVersion("  0.5.1  "), "0.5.1")
        XCTAssertTrue(UpdateController.isVersion("0.5.0", newerThan: "0.5.0-beta.1"))
    }

    func testAppcastParserSelectsHighestVersionAcrossItems() {
        let xml = """
        <?xml version="1.0" standalone="yes"?>
        <rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0">
            <channel>
                <title>AI Usage</title>
                <item>
                    <title>0.4.0</title>
                    <sparkle:shortVersionString>0.4.0</sparkle:shortVersionString>
                </item>
                <item>
                    <title>0.6.1</title>
                </item>
                <item>
                    <title>Release 0.5.0</title>
                    <sparkle:shortVersionString>0.5.0</sparkle:shortVersionString>
                </item>
            </channel>
        </rss>
        """
        XCTAssertEqual(UpdateController.parseLatestUpstreamVersion(from: Data(xml.utf8)), "0.6.1")
        XCTAssertNil(UpdateController.parseLatestUpstreamVersion(from: Data()))
        XCTAssertNil(UpdateController.parseLatestUpstreamVersion(from: Data("<rss><broken".utf8)))
    }

    @MainActor
    func testPassiveUpstreamCheckUpdatesAvailableVersionAndKeepsCheckForUpdatesNoOp() async {
        let client = StubAppcastHTTPClient()
        let controller = UpdateController(startingUpdater: false, httpClient: client)

        await client.setResponseBody(Self.makeAppcastXML(version: "0.6.0"))
        await controller.refreshUpstreamVersion()
        XCTAssertEqual(controller.availableVersion, "0.6.0")
        XCTAssertTrue(controller.isUpdateAvailable)
        XCTAssertFalse(controller.isChecking)

        let requestsBeforeNoOp = await client.requestCount
        controller.checkForUpdates()
        let requestsAfterNoOp = await client.requestCount
        XCTAssertEqual(requestsAfterNoOp, requestsBeforeNoOp)
        XCTAssertFalse(controller.isChecking)

        await client.setResponseBody(Self.makeAppcastXML(version: "0.5.0"))
        await controller.refreshUpstreamVersion()
        XCTAssertNil(controller.availableVersion)
        XCTAssertFalse(controller.isUpdateAvailable)
        XCTAssertFalse(controller.isChecking)
    }

    private static func makeAppcastXML(version: String) -> Data {
        let xml = """
        <?xml version="1.0" standalone="yes"?>
        <rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0">
            <channel>
                <item>
                    <title>\(version)</title>
                    <sparkle:shortVersionString>\(version)</sparkle:shortVersionString>
                </item>
            </channel>
        </rss>
        """
        return Data(xml.utf8)
    }
}

private actor StubAppcastHTTPClient: HTTPClient {
    private var body = Data()
    private(set) var requestCount = 0

    func setResponseBody(_ data: Data) {
        body = data
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        requestCount += 1
        return HTTPResponse(statusCode: 200, headers: [:], body: body)
    }
}
