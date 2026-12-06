import Foundation
import Observation

@MainActor
@Observable
final class UpdateController {
    /// Upstream `main` commit already reviewed/ported into this fork; footer notices hide when HEAD matches.
    nonisolated static let syncedUpstreamCommit = "7edaa03bc0a5bf3a193f23d0705afdc2dfe15757"
    nonisolated static let upstreamCommitURL = URL(
        string: "https://api.github.com/repos/burakgon/ai-usage-menubar/commits/main"
    )!
    nonisolated static let checkInterval: TimeInterval = 86_400
    nonisolated static let lastCheckedAtKey = "upstreamCommitLastCheckedAt"
    nonisolated static let lastSeenCommitKey = "upstreamCommitLastSeenSHA"

    private(set) var availableVersion: String?
    private(set) var isChecking = false

    @ObservationIgnored
    private let httpClient: any HTTPClient
    @ObservationIgnored
    private let defaults: UserDefaults
    @ObservationIgnored
    private let now: @Sendable () -> Date
    @ObservationIgnored
    nonisolated(unsafe) private var monitorTask: Task<Void, Never>?

    init(
        startingUpdater: Bool = false,
        httpClient: any HTTPClient = GeminiReadOnlyHTTPClient(
            allowedHosts: ["api.github.com"],
            timeout: 15
        ),
        defaults: UserDefaults = .standard,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.httpClient = httpClient
        self.defaults = defaults
        self.now = now
        self.availableVersion = Self.visibleUpstreamCommit(defaults.string(forKey: Self.lastSeenCommitKey))
        if startingUpdater {
            monitorTask = Task { [weak self] in
                while !Task.isCancelled {
                    guard let self else { return }
                    let remaining = self.remainingIntervalUntilNextCheck()
                    if remaining > 0 {
                        try? await Task.sleep(for: .seconds(remaining))
                    }
                    guard !Task.isCancelled else { return }
                    await self.refreshUpstreamCommit()
                    try? await Task.sleep(for: .seconds(Self.checkInterval))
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

    func remainingIntervalUntilNextCheck() -> TimeInterval {
        guard let lastCheckedAt = defaults.object(forKey: Self.lastCheckedAtKey) as? Double else {
            return 0
        }
        let elapsed = now().timeIntervalSince1970 - lastCheckedAt
        if elapsed < 0 {
            return Self.checkInterval
        }
        return max(0, Self.checkInterval - elapsed)
    }

    func refreshUpstreamCommitIfDue() async {
        guard remainingIntervalUntilNextCheck() <= 0 else { return }
        await refreshUpstreamCommit()
    }

    func refreshUpstreamCommit() async {
        isChecking = true
        defer { isChecking = false }

        do {
            let response = try await httpClient.send(
                HTTPRequest(
                    method: .get,
                    url: Self.upstreamCommitURL,
                    headers: [
                        "Accept": "application/vnd.github.sha",
                        "User-Agent": "AIUsage",
                        "X-GitHub-Api-Version": "2022-11-28",
                    ]
                )
            )
            guard response.statusCode == 200,
                  let latest = Self.parseLatestUpstreamCommit(from: response.body) else {
                return
            }
            defaults.set(now().timeIntervalSince1970, forKey: Self.lastCheckedAtKey)
            defaults.set(latest, forKey: Self.lastSeenCommitKey)
            availableVersion = Self.visibleUpstreamCommit(latest)
        } catch {
            // Passive upstream check fails silently without clearing a previously seen commit.
        }
    }

    nonisolated static func visibleUpstreamCommit(
        _ candidate: String?,
        syncedCommit: String = syncedUpstreamCommit
    ) -> String? {
        guard let candidate,
              let normalizedCandidate = normalizedSHA(candidate),
              let normalizedSynced = normalizedSHA(syncedCommit),
              normalizedCandidate != normalizedSynced else {
            return nil
        }
        return String(normalizedCandidate.prefix(7))
    }

    nonisolated static func parseLatestUpstreamCommit(from data: Data) -> String? {
        guard !data.isEmpty else { return nil }
        if let text = String(data: data, encoding: .utf8),
           let sha = normalizedSHA(text) {
            return sha
        }
        struct CommitResponse: Decodable {
            let sha: String
        }
        guard let decoded = try? JSONDecoder().decode(CommitResponse.self, from: data) else {
            return nil
        }
        return normalizedSHA(decoded.sha)
    }

    private nonisolated static func normalizedSHA(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count == 40,
              trimmed.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
            return nil
        }
        return trimmed.lowercased()
    }
}
