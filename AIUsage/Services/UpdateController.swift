import Foundation
import Observation

@MainActor
@Observable
final class UpdateController {
    /// Highest upstream release already reviewed/ported into this fork; footer notices hide <= this version.
    nonisolated static let syncedUpstreamVersion = "0.5.0"
    nonisolated static let upstreamAppcastURL = URL(
        string: "https://raw.githubusercontent.com/burakgon/ai-usage-menubar/main/appcast.xml"
    )!
    nonisolated static let checkInterval: Duration = .seconds(86_400)

    private(set) var availableVersion: String?
    private(set) var isChecking = false

    @ObservationIgnored
    private let httpClient: any HTTPClient
    @ObservationIgnored
    nonisolated(unsafe) private var monitorTask: Task<Void, Never>?

    init(
        startingUpdater: Bool = false,
        httpClient: any HTTPClient = GeminiReadOnlyHTTPClient(
            allowedHosts: ["raw.githubusercontent.com"],
            timeout: 15
        )
    ) {
        self.httpClient = httpClient
        if startingUpdater {
            monitorTask = Task { [weak self] in
                while !Task.isCancelled {
                    guard let self else { return }
                    await self.refreshUpstreamVersion()
                    try? await Task.sleep(for: Self.checkInterval)
                }
            }
        }
    }

    deinit {
        monitorTask?.cancel()
    }

    var isUpdateAvailable: Bool {
        availableVersion != nil
    }

    /// Placeholder for a future custom update mechanism; intentionally does nothing.
    func checkForUpdates() {}

    func refreshUpstreamVersion() async {
        isChecking = true
        defer { isChecking = false }

        do {
            let response = try await httpClient.send(
                HTTPRequest(method: .get, url: Self.upstreamAppcastURL)
            )
            guard response.statusCode == 200 else { return }
            let latest = Self.parseLatestUpstreamVersion(from: response.body)
            availableVersion = Self.visibleUpstreamVersion(latest)
        } catch {
            // Passive upstream check fails silently without clearing a previously seen version.
        }
    }

    nonisolated static func visibleUpstreamVersion(
        _ candidate: String?,
        syncedVersion: String = syncedUpstreamVersion
    ) -> String? {
        guard let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              isVersion(trimmed, newerThan: syncedVersion) else {
            return nil
        }
        return trimmed
    }

    nonisolated static func parseLatestUpstreamVersion(from data: Data) -> String? {
        guard !data.isEmpty else { return nil }
        let parserDelegate = AppcastVersionParser()
        let parser = XMLParser(data: data)
        parser.delegate = parserDelegate
        guard parser.parse() else { return nil }

        var highest: String?
        for candidate in parserDelegate.versions {
            guard parseVersion(candidate) != nil else { continue }
            if let currentHighest = highest {
                if isVersion(candidate, newerThan: currentHighest) {
                    highest = candidate
                }
            } else {
                highest = candidate
            }
        }
        return highest
    }

    nonisolated static func isVersion(_ candidate: String, newerThan baseline: String) -> Bool {
        guard let lhs = parseVersion(candidate), let rhs = parseVersion(baseline) else {
            return false
        }
        let count = max(lhs.parts.count, rhs.parts.count)
        for index in 0..<count {
            let left = index < lhs.parts.count ? lhs.parts[index] : 0
            let right = index < rhs.parts.count ? rhs.parts[index] : 0
            if left != right {
                return left > right
            }
        }
        if lhs.isPrerelease != rhs.isPrerelease {
            return !lhs.isPrerelease
        }
        return false
    }

    private nonisolated static func parseVersion(_ raw: String) -> (parts: [Int], isPrerelease: Bool)? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("v") || text.hasPrefix("V") {
            text.removeFirst()
        }
        if let buildIndex = text.firstIndex(of: "+") {
            text = String(text[..<buildIndex])
        }
        let isPrerelease: Bool
        let coreText: String
        if let dashIndex = text.firstIndex(of: "-") {
            coreText = String(text[..<dashIndex])
            isPrerelease = true
        } else {
            coreText = text
            isPrerelease = false
        }
        let rawParts = coreText.split(separator: ".", omittingEmptySubsequences: false)
        guard !rawParts.isEmpty else { return nil }
        var parts: [Int] = []
        parts.reserveCapacity(rawParts.count)
        for segment in rawParts {
            guard !segment.isEmpty,
                  segment.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let number = Int(segment) else {
                return nil
            }
            parts.append(number)
        }
        return (parts, isPrerelease)
    }
}

private final class AppcastVersionParser: NSObject, XMLParserDelegate {
    private(set) var versions: [String] = []

    private var insideItem = false
    private var currentElement = ""
    private var currentShortVersion = ""
    private var currentTitle = ""

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        currentElement = elementName
        if elementName == "item" {
            insideItem = true
            currentShortVersion = ""
            currentTitle = ""
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard insideItem else { return }
        switch currentElement {
        case "sparkle:shortVersionString":
            currentShortVersion += string
        case "title":
            currentTitle += string
        default:
            break
        }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        if elementName == "item", insideItem {
            let shortVersion = currentShortVersion.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = currentTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            let chosen = shortVersion.isEmpty ? title : shortVersion
            if !chosen.isEmpty {
                versions.append(chosen)
            }
            insideItem = false
        }
        currentElement = ""
    }
}
