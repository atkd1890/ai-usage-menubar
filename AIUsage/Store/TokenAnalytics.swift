import Foundation
import Observation

struct TokenUsageEvent: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let provider: ProviderID
    let date: Date
    let model: String
    let input: Int
    let cached: Int
    let output: Int
    let cacheWrite: Int
    let cacheWriteHour: Int
    let fast: Bool
    var tokens: Int { input + output + (provider == .claude ? cached + cacheWrite : 0) }
    // Standard first-party USD prices verified 2026-11-13. Unknown model IDs
    // deliberately remain unpriced. Cached/reasoning subsets are not added twice.
    // https://openai.com/index/introducing-gpt-6-1-sol/
    // https://platform.claude.com/docs/en/about-claude/pricing
    var apiValue: Double? {
        let rates: (Double, Double, Double, Double, Double)
        switch model {
        case "gpt-6.1-sol": rates = (2, 0.1, 10, 0, 0)
        case "gpt-6-astra": rates = (10, 1, 50, 0, 0)
        case "gpt-6-luna": rates = (0.1, 0.01, 0.5, 0, 0)
        case "claude-opus-5-5": rates = (4, 0.2, 20, 5, 8)
        case "claude-sonnet-5-5": rates = (2, 0.1, 10, 2.5, 4)
        default: return nil
        }
        let uncached = provider == .codex ? max(0, input - cached) : input
        let value = Double(uncached) * rates.0 + Double(cached) * rates.1 + Double(output) * rates.2
            + Double(max(0, cacheWrite - cacheWriteHour)) * rates.3 + Double(cacheWriteHour) * rates.4
        return value / 1_000_000 * (fast ? 2 : 1)
    }
}

struct TokenImportResult: Sendable {
    var events: [TokenUsageEvent]
    var skipped: Int
}

protocol TokenUsageImporting: Sendable {
    func loadCachedHistory(home: URL) async -> [TokenUsageEvent]?
    func load(home: URL) async -> TokenImportResult
}

extension TokenUsageImporting {
    func loadCachedHistory(home: URL) async -> [TokenUsageEvent]? { nil }
}

actor TokenLogImporter: TokenUsageImporting {
    private struct CachedFile: Codable, Sendable {
        let size: Int
        let modified: Date
        let events: [TokenUsageEvent]
        let skipped: Int
        var parsedOffset: UInt64?
        var lastModel: String?
        var priorTotals: [String: Int]?
        var headSignature: Data?
    }

    struct FileReadState: Sendable {
        var events: [TokenUsageEvent]
        var skipped: Int
        var parsedOffset: UInt64
        var lastModel: String
        var priorTotals: [String: Int]
    }

    private struct WorkItem: Sendable {
        let path: String
        let url: URL
        let provider: ProviderID
        let size: Int
        let modified: Date
        let previous: CachedFile?
    }

    private static let chunkSize = 262_144
    private static let maxRecordBytes = 16 * 1024 * 1024
    private static let headSignatureBytes = 64
    private static let tokenCountNeedle = Array("\"token_count\"".utf8)
    private static let turnContextNeedle = Array("\"turn_context\"".utf8)
    private static let assistantNeedle = Array("\"assistant\"".utf8)
    private static let usageNeedle = Array("\"usage\"".utf8)

    private var loadedHome: URL?
    private var cache: [String: CachedFile] = [:]
    private var historyByID: [String: TokenUsageEvent] = [:]
    private var lastRetained: [TokenUsageEvent] = []
    private var lastSkipped = 0
    private var historyFileExists = false
    private var cacheFileExists = false

    private func ensureLoaded(home: URL) {
        guard loadedHome != home else { return }
        loadedHome = home
        cache = [:]
        historyByID = [:]
        lastRetained = []
        lastSkipped = 0
        historyFileExists = false
        cacheFileExists = false

        let storage = home.appendingPathComponent("Library/Application Support/AI Usage/token-history.json")
        let cacheFile = storage.deletingLastPathComponent().appendingPathComponent("token-file-cache.json")
        if let data = try? Data(contentsOf: cacheFile),
           let saved = try? JSONDecoder().decode([String: CachedFile].self, from: data) {
            cache = saved
            cacheFileExists = true
        }
        if let data = try? Data(contentsOf: storage),
           let saved = try? JSONDecoder().decode([TokenUsageEvent].self, from: data) {
            for event in saved { historyByID[event.id] = event }
            historyFileExists = true
        }
        let cutoff = Calendar.current.date(byAdding: .month, value: -13, to: Date())!
        lastRetained = historyByID.values.filter { $0.date >= cutoff }.sorted { $0.date < $1.date }
    }

    func loadCachedHistory(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [TokenUsageEvent]? {
        ensureLoaded(home: home)
        return lastRetained.isEmpty ? nil : lastRetained
    }

    private struct EnumerationResult {
        var workItems: [WorkItem]
        var seenFiles: Set<String>
        var enumSkipped: Int
        var unchangedSkipped: Int
        var cancelled: Bool
    }

    private func enumerateFiles(home: URL) -> EnumerationResult {
        var seenFiles = Set<String>()
        var enumSkipped = 0
        var unchangedSkipped = 0
        var workItems: [WorkItem] = []

        let sources: [(ProviderID, String)] = [
            (.codex, ".codex/sessions"),
            (.codex, ".codex/archived_sessions"),
            (.claude, ".claude/projects"),
        ]
        for (provider, path) in sources {
            let directory = home.appendingPathComponent(path)
            guard let files = FileManager.default.enumerator(
                at: directory,
                includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for case let file as URL in files where file.pathExtension == "jsonl" {
                guard !Task.isCancelled else {
                    return EnumerationResult(
                        workItems: [],
                        seenFiles: seenFiles,
                        enumSkipped: enumSkipped,
                        unchangedSkipped: unchangedSkipped,
                        cancelled: true
                    )
                }
                seenFiles.insert(file.path)
                guard let attributes = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) else {
                    enumSkipped += 1
                    continue
                }
                let size = attributes.fileSize ?? 0
                let modified = attributes.contentModificationDate ?? .distantPast
                if let previous = cache[file.path], previous.size == size, previous.modified == modified {
                    unchangedSkipped += previous.skipped
                } else {
                    workItems.append(WorkItem(
                        path: file.path,
                        url: file,
                        provider: provider,
                        size: size,
                        modified: modified,
                        previous: cache[file.path]
                    ))
                }
            }
        }
        return EnumerationResult(
            workItems: workItems,
            seenFiles: seenFiles,
            enumSkipped: enumSkipped,
            unchangedSkipped: unchangedSkipped,
            cancelled: false
        )
    }

    func load(home: URL = FileManager.default.homeDirectoryForCurrentUser) async -> TokenImportResult {
        ensureLoaded(home: home)
        let storage = home.appendingPathComponent("Library/Application Support/AI Usage/token-history.json")
        let cacheFile = storage.deletingLastPathComponent().appendingPathComponent("token-file-cache.json")

        let enumeration = enumerateFiles(home: home)
        if enumeration.cancelled {
            return TokenImportResult(events: [], skipped: enumeration.enumSkipped)
        }
        let seenFiles = enumeration.seenFiles
        let enumSkipped = enumeration.enumSkipped
        let unchangedSkipped = enumeration.unchangedSkipped
        let workItems = enumeration.workItems

        let removedKeys = Set(cache.keys).subtracting(seenFiles)
        let cutoff = Calendar.current.date(byAdding: .month, value: -13, to: Date())!
        let hasExpired = historyByID.values.contains { $0.date < cutoff }

        if workItems.isEmpty && removedKeys.isEmpty && !hasExpired && historyFileExists && cacheFileExists {
            let skipped = enumSkipped + unchangedSkipped
            lastSkipped = skipped
            return TokenImportResult(events: lastRetained, skipped: skipped)
        }

        var parsedResults: [(String, CachedFile)] = []
        if !workItems.isEmpty {
            let maxConcurrent = min(6, max(2, ProcessInfo.processInfo.activeProcessorCount))
            parsedResults.reserveCapacity(workItems.count)
            await withTaskGroup(of: (String, CachedFile).self) { group in
                var index = 0
                let initial = min(maxConcurrent, workItems.count)
                while index < initial {
                    let item = workItems[index]
                    index += 1
                    group.addTask {
                        let entry = Self.parseFile(
                            url: item.url,
                            provider: item.provider,
                            size: item.size,
                            modified: item.modified,
                            previous: item.previous
                        )
                        return (item.path, entry)
                    }
                }
                while let finished = await group.next() {
                    if Task.isCancelled {
                        group.cancelAll()
                        return
                    }
                    parsedResults.append(finished)
                    if index < workItems.count {
                        let item = workItems[index]
                        index += 1
                        group.addTask {
                            let entry = Self.parseFile(
                                url: item.url,
                                provider: item.provider,
                                size: item.size,
                                modified: item.modified,
                                previous: item.previous
                            )
                            return (item.path, entry)
                        }
                    }
                }
            }
        }

        guard !Task.isCancelled else { return TokenImportResult(events: [], skipped: enumSkipped) }

        for (path, entry) in parsedResults {
            cache[path] = entry
            for event in entry.events {
                // Claude streaming entries share a message ID. Keep the
                // fullest usage snapshot, including copies across log files.
                if event.tokens >= (historyByID[event.id]?.tokens ?? -1) {
                    historyByID[event.id] = event
                }
            }
        }
        for key in removedKeys {
            cache.removeValue(forKey: key)
        }

        if hasExpired {
            historyByID = historyByID.filter { $0.value.date >= cutoff }
        }
        let retained = historyByID.values.filter { $0.date >= cutoff }.sorted { $0.date < $1.date }
        var totalSkipped = enumSkipped + cache.values.reduce(0) { $0 + $1.skipped }

        do {
            try FileManager.default.createDirectory(at: storage.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(retained).write(to: storage, options: .atomic)
            try JSONEncoder().encode(cache).write(to: cacheFile, options: .atomic)
            historyFileExists = true
            cacheFileExists = true
        } catch {
            totalSkipped += 1
        }
        lastRetained = retained
        lastSkipped = totalSkipped
        return TokenImportResult(events: retained, skipped: totalSkipped)
    }

    private nonisolated static func readHeadSignature(_ url: URL, length: Int = headSignatureBytes) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        return try? handle.read(upToCount: length)
    }

    private nonisolated static func parseFile(
        url: URL,
        provider: ProviderID,
        size: Int,
        modified: Date,
        previous: CachedFile?
    ) -> CachedFile {
        if let previous,
           let offset = previous.parsedOffset,
           offset > 0,
           UInt64(size) >= offset,
           let sig = previous.headSignature,
           !sig.isEmpty,
           readHeadSignature(url, length: sig.count) == sig {
            let delta = readIncremental(
                url,
                provider: provider,
                startOffset: offset,
                initialModel: previous.lastModel ?? "unknown",
                initialPrior: previous.priorTotals ?? [:]
            )
            var merged: [String: TokenUsageEvent] = Dictionary(
                uniqueKeysWithValues: previous.events.map { ($0.id, $0) }
            )
            for event in delta.events {
                if event.tokens >= (merged[event.id]?.tokens ?? -1) {
                    merged[event.id] = event
                }
            }
            return CachedFile(
                size: size,
                modified: modified,
                events: Array(merged.values),
                skipped: previous.skipped + delta.skipped,
                parsedOffset: delta.parsedOffset,
                lastModel: delta.lastModel,
                priorTotals: delta.priorTotals,
                headSignature: sig
            )
        }

        let state = readIncremental(
            url,
            provider: provider,
            startOffset: 0,
            initialModel: "unknown",
            initialPrior: [:]
        )
        return CachedFile(
            size: size,
            modified: modified,
            events: state.events,
            skipped: state.skipped,
            parsedOffset: state.parsedOffset,
            lastModel: state.lastModel,
            priorTotals: state.priorTotals,
            headSignature: readHeadSignature(url)
        )
    }

    nonisolated static func read(_ url: URL, provider: ProviderID) -> TokenImportResult {
        let state = readIncremental(url, provider: provider, startOffset: 0, initialModel: "unknown", initialPrior: [:])
        return TokenImportResult(events: state.events, skipped: state.skipped)
    }

    nonisolated static func readIncremental(
        _ url: URL,
        provider: ProviderID,
        startOffset: UInt64,
        initialModel: String,
        initialPrior: [String: Int]
    ) -> FileReadState {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return FileReadState(events: [], skipped: 1, parsedOffset: startOffset, lastModel: initialModel, priorTotals: initialPrior)
        }
        defer { try? handle.close() }

        var buffer = Data()
        var dropping = false
        var skipped = 0
        var model = initialModel
        var prior = initialPrior
        var events: [String: TokenUsageEvent] = [:]
        var fileCursor = startOffset
        var parsedOffset = startOffset
        var lineStart = 0
        var scanFrom = 0

        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()

        func consume(_ linePtr: UnsafeRawPointer, _ length: Int) {
            guard length > 0 else { return }
            let matched: Bool
            if provider == .codex {
                matched = containsBytes(linePtr, length, tokenCountNeedle) || containsBytes(linePtr, length, turnContextNeedle)
            } else {
                matched = containsBytes(linePtr, length, assistantNeedle) && containsBytes(linePtr, length, usageNeedle)
            }
            guard matched else { return }

            let lineData = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: linePtr), count: length, deallocator: .none)
            guard let item = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else {
                skipped += 1
                return
            }
            if provider == .codex, item["type"] as? String == "turn_context" {
                model = (item["payload"] as? [String: Any])?["model"] as? String ?? "unknown"
                return
            }
            guard let timestamp = item["timestamp"] as? String,
                  let date = parseISO8601(timestamp, fractional: fractional, plain: plain) else { return }

            if provider == .codex {
                guard item["type"] as? String == "event_msg",
                      let payload = item["payload"] as? [String: Any],
                      payload["type"] as? String == "token_count",
                      let info = payload["info"] as? [String: Any],
                      let total = info["total_token_usage"] as? [String: Int] else { return }
                func delta(_ key: String) -> Int { max(0, (total[key] ?? 0) - (prior[key] ?? 0)) }
                if (total["total_tokens"] ?? 0) < (prior["total_tokens"] ?? 0) { prior = [:] }
                let event = TokenUsageEvent(
                    id: "codex|\(timestamp)|\(model)|\(total["total_tokens"] ?? 0)",
                    provider: provider,
                    date: date,
                    model: model,
                    input: delta("input_tokens"),
                    cached: delta("cached_input_tokens"),
                    output: delta("output_tokens"),
                    cacheWrite: 0,
                    cacheWriteHour: 0,
                    fast: false
                )
                prior = total
                if event.tokens > 0 { events[event.id] = event }
            } else {
                guard item["type"] as? String == "assistant",
                      let message = item["message"] as? [String: Any],
                      let id = message["id"] as? String,
                      let usage = message["usage"] as? [String: Any],
                      let name = message["model"] as? String,
                      name != "<synthetic>" else { return }
                let creation = usage["cache_creation"] as? [String: Int]
                let event = TokenUsageEvent(
                    id: "claude|\(id)",
                    provider: provider,
                    date: date,
                    model: name,
                    input: usage["input_tokens"] as? Int ?? 0,
                    cached: usage["cache_read_input_tokens"] as? Int ?? 0,
                    output: usage["output_tokens"] as? Int ?? 0,
                    cacheWrite: usage["cache_creation_input_tokens"] as? Int ?? 0,
                    cacheWriteHour: creation?["ephemeral_1h_input_tokens"] ?? 0,
                    fast: usage["speed"] as? String == "fast"
                )
                if event.tokens >= (events[event.id]?.tokens ?? -1) { events[event.id] = event }
            }
        }

        do {
            if startOffset > 0 {
                try handle.seek(toFileOffset: startOffset)
            }
            while let chunk = try handle.read(upToCount: chunkSize), !chunk.isEmpty {
                buffer.append(chunk)
                let count = buffer.count
                buffer.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    while scanFrom < count {
                        let remaining = count - scanFrom
                        guard let nlPtr = memchr(base.advanced(by: scanFrom), 10, remaining) else { break }
                        let nlIndex = UnsafeRawPointer(nlPtr) - base
                        parsedOffset = fileCursor + UInt64(nlIndex + 1)
                        if !dropping {
                            let lineLen = nlIndex - lineStart
                            if lineLen > maxRecordBytes {
                                skipped += 1
                            } else {
                                consume(base.advanced(by: lineStart), lineLen)
                            }
                        }
                        dropping = false
                        lineStart = nlIndex + 1
                        scanFrom = lineStart
                    }
                }
                if lineStart == count {
                    fileCursor += UInt64(count)
                    buffer.removeAll(keepingCapacity: true)
                    lineStart = 0
                    scanFrom = 0
                } else if lineStart > 0 {
                    fileCursor += UInt64(lineStart)
                    buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + lineStart))
                    lineStart = 0
                    scanFrom = buffer.count
                } else {
                    scanFrom = count
                    if count > maxRecordBytes {
                        fileCursor += UInt64(count)
                        buffer.removeAll(keepingCapacity: false)
                        scanFrom = 0
                        if !dropping {
                            skipped += 1
                            dropping = true
                        }
                    }
                }
            }
            // An unfinished last JSONL record leaves parsedOffset at the end of
            // the last complete line and is retried when the file changes.
        } catch {
            skipped += 1
        }
        return FileReadState(
            events: Array(events.values),
            skipped: skipped,
            parsedOffset: parsedOffset,
            lastModel: model,
            priorTotals: prior
        )
    }

    private nonisolated static func containsBytes(_ hay: UnsafeRawPointer, _ hayLen: Int, _ needle: [UInt8]) -> Bool {
        guard hayLen >= needle.count else { return false }
        return needle.withUnsafeBytes { nBuf in
            memmem(hay, hayLen, nBuf.baseAddress, nBuf.count) != nil
        }
    }

    private nonisolated static func parseISO8601(
        _ string: String,
        fractional: ISO8601DateFormatter,
        plain: ISO8601DateFormatter
    ) -> Date? {
        let bytes = Array(string.utf8)
        let n = bytes.count
        if n >= 20, bytes[n - 1] == 0x5A, // 'Z'
           bytes[4] == 0x2D, bytes[7] == 0x2D, (bytes[10] == 0x54 || bytes[10] == 0x74),
           bytes[13] == 0x3A, bytes[16] == 0x3A {
            func digits(_ start: Int, _ len: Int) -> Int? {
                var val = 0
                for i in start..<(start + len) {
                    let b = bytes[i]
                    guard b >= 0x30 && b <= 0x39 else { return nil }
                    val = val * 10 + Int(b - 0x30)
                }
                return val
            }
            if let year = digits(0, 4),
               let month = digits(5, 2), (1...12).contains(month),
               let day = digits(8, 2), (1...31).contains(day),
               let hour = digits(11, 2), (0...23).contains(hour),
               let minute = digits(14, 2), (0...59).contains(minute),
               let second = digits(17, 2), (0...59).contains(second) {
                var fracSeconds = 0.0
                var valid = true
                if n == 20 {
                    valid = true
                } else if bytes[19] == 0x2E, n > 21 { // '.'
                    var scale = 0.1
                    for i in 20..<(n - 1) {
                        let b = bytes[i]
                        guard b >= 0x30 && b <= 0x39 else { valid = false; break }
                        fracSeconds += Double(b - 0x30) * scale
                        scale *= 0.1
                    }
                } else {
                    valid = false
                }
                if valid {
                    // Howard Hinnant's civil_from_days inverse (days since 1970-01-01).
                    let y = year - (month <= 2 ? 1 : 0)
                    let era = (y >= 0 ? y : y - 399) / 400
                    let yoe = y - era * 400
                    let doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
                    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
                    let days = era * 146097 + doe - 719468
                    let totalSeconds = Double(days) * 86400.0 + Double(hour * 3600 + minute * 60 + second) + fracSeconds
                    return Date(timeIntervalSince1970: totalSeconds)
                }
            }
        }
        return fractional.date(from: string) ?? plain.date(from: string)
    }
}

@MainActor @Observable final class TokenAnalytics {
    private(set) var events: [TokenUsageEvent] = []
    private(set) var lastLoadedAt: Date?
    private(set) var revision = 0
    private(set) var isLoading = false
    private(set) var skipped = 0
    private let importer: any TokenUsageImporting
    private let enabled: Bool
    private let home: URL
    init(
        enabled: Bool = true,
        events: [TokenUsageEvent] = [],
        importer: any TokenUsageImporting = TokenLogImporter(),
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) {
        self.enabled = enabled
        self.events = events
        self.importer = importer
        self.home = home
    }
    func refresh(force: Bool = false) async {
        guard enabled, !isLoading else { return }
        if !force, let lastLoadedAt, Date().timeIntervalSince(lastLoadedAt) < 300 { return }
        isLoading = true
        if events.isEmpty, let cached = await importer.loadCachedHistory(home: home), !cached.isEmpty, !Task.isCancelled {
            events = cached
            revision += 1
        }
        let result = await importer.load(home: home)
        guard !Task.isCancelled else { isLoading = false; return }
        if events != result.events || (lastLoadedAt == nil && revision == 0) {
            events = result.events
            revision += 1
        }
        skipped = result.skipped
        lastLoadedAt = Date()
        isLoading = false
    }
}

struct UsageCalendar {
    static func weeks(ending date: Date, calendar: Calendar = .current) -> [[Date]] {
        var calendar = calendar; calendar.firstWeekday = 2
        let end = calendar.dateInterval(of: .weekOfYear, for: date)!.start
        return (0..<53).map { week in
            let start = calendar.date(byAdding: .weekOfYear, value: week - 52, to: end)!
            return (0..<7).map { calendar.date(byAdding: .day, value: $0, to: start)! }
        }
    }
}
