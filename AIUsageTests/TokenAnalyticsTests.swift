import XCTest
@testable import AIUsage

final class TokenAnalyticsTests: XCTestCase {
    private func read(_ lines: [String], provider: ProviderID) throws -> [TokenUsageEvent] {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        return TokenLogImporter.read(url, provider: provider).events.sorted { $0.date < $1.date }
    }
    func testCodexUsesCumulativeDeltasAndDoesNotAddCacheOrReasoningTwice() throws {
        let model = #"{"type":"turn_context","payload":{"model":"gpt-6.1-sol"}}"#
        let first = #"{"type":"event_msg","timestamp":"2026-11-12T12:00:00.000Z","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":100,"cached_input_tokens":80,"output_tokens":10,"reasoning_output_tokens":5,"total_tokens":110}}}}"#
        let duplicate = first.replacingOccurrences(of: "12:00:00", with: "12:01:00")
        let second = #"{"type":"event_msg","timestamp":"2026-11-12T12:02:00.000Z","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":300,"cached_input_tokens":200,"output_tokens":40,"reasoning_output_tokens":20,"total_tokens":340}}}}"#
        let result = try read([model, first, duplicate, second], provider: .codex)
        XCTAssertEqual(result.count, 2)
        XCTAssertEqual(result.reduce(0) { $0 + $1.tokens }, 340)
        XCTAssertEqual(result[1].cached, 120)
        XCTAssertEqual(result[1].output, 30)
        XCTAssertEqual(result[0].apiValue!, (20 * 2 + 80 * 0.1 + 10 * 10) / 1e6, accuracy: 1e-12)
    }
    func testClaudeDeduplicatesStreamingMessageAndPricesHourCacheWrites() throws {
        let first = #"{"type":"assistant","timestamp":"2026-11-12T12:00:00Z","message":{"id":"msg1","model":"claude-opus-5-5","usage":{"input_tokens":10,"output_tokens":2,"cache_read_input_tokens":100,"cache_creation_input_tokens":50,"cache_creation":{"ephemeral_1h_input_tokens":20}}}}"#
        let final = first.replacingOccurrences(of: "\"output_tokens\":2", with: "\"output_tokens\":20")
        let result = try read([first, final, final], provider: .claude)
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result[0].tokens, 180)
        XCTAssertEqual(result[0].apiValue!, (10 * 4 + 100 * 0.2 + 20 * 20 + 30 * 5 + 20 * 8) / 1e6, accuracy: 1e-12)
    }
    func testUnknownModelHasNoFabricatedPrice() {
        let event = TokenUsageEvent(id: "x", provider: .codex, date: Date(), model: "codex-auto-review", input: 100, cached: 0, output: 10, cacheWrite: 0, cacheWriteHour: 0, fast: false)
        XCTAssertNil(event.apiValue)
        XCTAssertEqual(event.tokens, 110)
    }
    func testCalendarAlwaysHas53MondayAlignedWeeksIncludingEmptyDays() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let date = ISO8601DateFormatter().date(from: "2026-11-13T12:00:00Z")!
        let weeks = UsageCalendar.weeks(ending: date, calendar: calendar)
        XCTAssertEqual(weeks.count, 53)
        XCTAssertTrue(weeks.allSatisfy { $0.count == 7 && calendar.component(.weekday, from: $0[0]) == 2 })
        XCTAssertEqual(Set(weeks.flatMap { $0 }).count, 371)
        XCTAssertTrue(weeks.last!.contains(calendar.startOfDay(for: date)))
    }
    func testImportRetainsMetadataAfterLogsAreRemovedAndDeduplicatesFiles() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let directory = home.appendingPathComponent(".claude/projects/test")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let record = "{\"type\":\"assistant\",\"timestamp\":\"\(Date().ISO8601Format())\",\"message\":{\"id\":\"same\",\"model\":\"claude-opus-5-5\",\"usage\":{\"input_tokens\":10,\"output_tokens\":2}}}\n"
        try record.write(to: directory.appendingPathComponent("one.jsonl"), atomically: true, encoding: .utf8)
        try record.write(to: directory.appendingPathComponent("copy.jsonl"), atomically: true, encoding: .utf8)
        let importer = TokenLogImporter()
        let first = await importer.load(home: home)
        XCTAssertEqual(first.events.count, 1)
        try FileManager.default.removeItem(at: directory)
        let later = await importer.load(home: home)
        XCTAssertEqual(later.events.count, 1)
        XCTAssertEqual(later.events.first?.tokens, 12)
    }

    func testIncrementalTailReadPreservesCodexModelAndPriorTotalsAcrossAppends() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let directory = home.appendingPathComponent(".codex/sessions/2026/11")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("session.jsonl")
        let ts1 = Date(timeIntervalSinceNow: -120).ISO8601Format()
        let ts2 = Date(timeIntervalSinceNow: -60).ISO8601Format()
        let initial = """
        {"type":"turn_context","payload":{"model":"gpt-6.1-sol"}}
        {"type":"event_msg","timestamp":"\(ts1)","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":100,"cached_input_tokens":80,"output_tokens":10,"total_tokens":110}}}}

        """
        try initial.write(to: file, atomically: true, encoding: .utf8)

        let importer = TokenLogImporter()
        let first = await importer.load(home: home)
        XCTAssertEqual(first.events.count, 1)
        XCTAssertEqual(first.events[0].model, "gpt-6.1-sol")
        XCTAssertEqual(first.events[0].tokens, 110)

        let appended = """
        {"type":"event_msg","timestamp":"\(ts2)","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":300,"cached_input_tokens":200,"output_tokens":40,"total_tokens":340}}}}

        """
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(appended.utf8))
        try handle.close()

        let second = await importer.load(home: home)
        XCTAssertEqual(second.events.count, 2)
        XCTAssertEqual(second.events.reduce(0) { $0 + $1.tokens }, 340)
        XCTAssertEqual(second.events[1].model, "gpt-6.1-sol")
        XCTAssertEqual(second.events[1].cached, 120)
        XCTAssertEqual(second.events[1].output, 30)
    }

    func testIncrementalTailReadDeduplicatesClaudeStreamingAcrossAppends() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let directory = home.appendingPathComponent(".claude/projects/test")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("stream.jsonl")
        let ts = Date().ISO8601Format()
        let firstLine = #"{"type":"assistant","timestamp":"\#(ts)","message":{"id":"msg-stream","model":"claude-opus-5-5","usage":{"input_tokens":10,"output_tokens":2,"cache_read_input_tokens":100,"cache_creation_input_tokens":50}}}"# + "\n"
        try firstLine.write(to: file, atomically: true, encoding: .utf8)

        let importer = TokenLogImporter()
        let first = await importer.load(home: home)
        XCTAssertEqual(first.events.count, 1)
        XCTAssertEqual(first.events[0].tokens, 162)

        let secondLine = #"{"type":"assistant","timestamp":"\#(ts)","message":{"id":"msg-stream","model":"claude-opus-5-5","usage":{"input_tokens":10,"output_tokens":20,"cache_read_input_tokens":100,"cache_creation_input_tokens":50}}}"# + "\n"
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(secondLine.utf8))
        try handle.close()

        let second = await importer.load(home: home)
        XCTAssertEqual(second.events.count, 1)
        XCTAssertEqual(second.events[0].tokens, 180)
    }

    func testIncompleteTrailingLineIsRetriedAfterAppend() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let directory = home.appendingPathComponent(".claude/projects/test")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("partial.jsonl")
        let ts = Date().ISO8601Format()
        let full = #"{"type":"assistant","timestamp":"\#(ts)","message":{"id":"partial-1","model":"claude-opus-5-5","usage":{"input_tokens":15,"output_tokens":5}}}"# + "\n"
        let splitIndex = full.index(full.startIndex, offsetBy: full.count / 2)
        try String(full[..<splitIndex]).write(to: file, atomically: true, encoding: .utf8)

        let importer = TokenLogImporter()
        let first = await importer.load(home: home)
        XCTAssertEqual(first.events.count, 0)

        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(String(full[splitIndex...]).utf8))
        try handle.close()

        let second = await importer.load(home: home)
        XCTAssertEqual(second.events.count, 1)
        XCTAssertEqual(second.events[0].tokens, 20)
    }

    func testTruncatedOrRewrittenFileFallsBackToFullRead() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let directory = home.appendingPathComponent(".codex/sessions/2026/11")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("rewrite.jsonl")
        let ts1 = Date(timeIntervalSinceNow: -120).ISO8601Format()
        let ts2 = Date(timeIntervalSinceNow: -60).ISO8601Format()
        let original = """
        {"type":"turn_context","payload":{"model":"gpt-6.1-sol"}}
        {"type":"event_msg","timestamp":"\(ts1)","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":100,"cached_input_tokens":0,"output_tokens":10,"total_tokens":110}}}}

        """
        try original.write(to: file, atomically: true, encoding: .utf8)

        let importer = TokenLogImporter()
        let first = await importer.load(home: home)
        XCTAssertEqual(first.events.count, 1)

        // Rewrite with completely different header and content (even if larger than previous offset).
        let padding = String(repeating: " ", count: 300)
        let replacement = """
        {"type":"turn_context","payload":{"model":"gpt-6-astra","note":"\(padding)"}}
        {"type":"event_msg","timestamp":"\(ts2)","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":50,"cached_input_tokens":0,"output_tokens":5,"total_tokens":55}}}}

        """
        try replacement.write(to: file, atomically: true, encoding: .utf8)

        let second = await importer.load(home: home)
        XCTAssertTrue(second.events.contains { $0.model == "gpt-6-astra" && $0.tokens == 55 })
    }

    func testLargeMultiChunkLineParsesCorrectly() throws {
        let filler = String(repeating: "x", count: 350_000)
        let ts = "2026-11-12T12:00:00.123Z"
        let bigNonUsage = #"{"type":"user","filler":"\#(filler)"}"#
        let usageLine = #"{"type":"assistant","timestamp":"\#(ts)","message":{"id":"big-1","model":"claude-sonnet-5-5","usage":{"input_tokens":42,"output_tokens":8}}}"#
        let result = try read([bigNonUsage, usageLine], provider: .claude)
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result[0].tokens, 50)
        XCTAssertEqual(result[0].model, "claude-sonnet-5-5")
    }

    func testUnchangedReloadSkipsRewritingCacheFiles() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let directory = home.appendingPathComponent(".claude/projects/test")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let ts = Date().ISO8601Format()
        let line = #"{"type":"assistant","timestamp":"\#(ts)","message":{"id":"keep-1","model":"claude-opus-5-5","usage":{"input_tokens":10,"output_tokens":5}}}"# + "\n"
        try line.write(to: directory.appendingPathComponent("log.jsonl"), atomically: true, encoding: .utf8)

        let importer = TokenLogImporter()
        _ = await importer.load(home: home)

        let supportDir = home.appendingPathComponent("Library/Application Support/AI Usage")
        let historyFile = supportDir.appendingPathComponent("token-history.json")
        let cacheFile = supportDir.appendingPathComponent("token-file-cache.json")
        let past = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: past], ofItemAtPath: historyFile.path)
        try FileManager.default.setAttributes([.modificationDate: past], ofItemAtPath: cacheFile.path)

        let second = await importer.load(home: home)
        XCTAssertEqual(second.events.count, 1)

        let histAttrs = try FileManager.default.attributesOfItem(atPath: historyFile.path)
        let cacheAttrs = try FileManager.default.attributesOfItem(atPath: cacheFile.path)
        XCTAssertEqual(histAttrs[.modificationDate] as? Date, past)
        XCTAssertEqual(cacheAttrs[.modificationDate] as? Date, past)
    }

    @MainActor func testTwoPhaseRefreshShowsCachedHistoryBeforeFullScanCompletes() async {
        let cachedEvent = TokenUsageEvent(
            id: "cached-1", provider: .claude, date: Date(), model: "claude-opus-5-5",
            input: 10, cached: 0, output: 5, cacheWrite: 0, cacheWriteHour: 0, fast: false
        )
        let freshEvent = TokenUsageEvent(
            id: "fresh-2", provider: .codex, date: Date(), model: "gpt-6.1-sol",
            input: 20, cached: 0, output: 10, cacheWrite: 0, cacheWriteHour: 0, fast: false
        )
        let importer = TwoPhaseTestImporter(cached: [cachedEvent], full: [cachedEvent, freshEvent])
        let analytics = TokenAnalytics(importer: importer)
        let refreshTask = Task { await analytics.refresh() }
        for _ in 0..<100 where analytics.events.isEmpty {
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(analytics.events, [cachedEvent])
        XCTAssertTrue(analytics.isLoading)
        await importer.releaseFullLoad()
        await refreshTask.value
        XCTAssertEqual(analytics.events, [cachedEvent, freshEvent])
        XCTAssertFalse(analytics.isLoading)
    }
}

private actor TwoPhaseTestImporter: TokenUsageImporting {
    private let cached: [TokenUsageEvent]
    private let full: [TokenUsageEvent]
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false

    init(cached: [TokenUsageEvent], full: [TokenUsageEvent]) {
        self.cached = cached
        self.full = full
    }

    func loadCachedHistory(home: URL) async -> [TokenUsageEvent]? {
        cached
    }

    func load(home: URL) async -> TokenImportResult {
        if !released {
            await withCheckedContinuation { continuation = $0 }
        }
        return TokenImportResult(events: full, skipped: 0)
    }

    func releaseFullLoad() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}
