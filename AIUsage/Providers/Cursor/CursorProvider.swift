import CryptoKit
import Foundation

private struct CursorRefreshResponse: Decodable {
    let accessToken: String?
    let refreshToken: String?
    let shouldLogout: Bool?
    let error: String?

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
        case shouldLogout
        case error
    }
}

actor CursorProvider: UsageProvider {
    nonisolated let id = ProviderID.cursor

    private let authStore: CursorAuthStore
    private let client: CursorUsageClient
    private let dateProvider: DateProviding
    private let identity: AccountIdentityClient?
    private let sessionStore: CursorSessionStore
    private let identityCache = AccountIdentityCache(provider: .cursor, source: "desktop")
    /// An access token renewed with the Cursor CLI's refresh token. It is
    /// kept in memory only, for as long as that refresh token is the stored
    /// one, so the CLI's Keychain items are never written and the token is
    /// not renewed again on every refresh.
    private var renewedCLIToken: (accessToken: String, refreshToken: String)?
    private var refreshTasks: [String: Task<CursorPersistedSession, Error>] = [:]

    init(
        authStore: CursorAuthStore = CursorAuthStore(),
        client: CursorUsageClient = CursorUsageClient(),
        dateProvider: DateProviding = SystemDateProvider(),
        identity: AccountIdentityClient? = nil,
        sessionStore: CursorSessionStore = .shared
    ) {
        self.authStore = authStore
        self.client = client
        self.dateProvider = dateProvider
        self.identity = identity
        self.sessionStore = sessionStore
    }

    func fetch() async throws -> ProviderSnapshot {
        guard var auth = try authStore.load() else {
            throw ProviderFailure(
                .authentication,
                "Not logged in. Sign in through Grok Build."
            )
        }
        let sourceKey = auth.source == .keychain ? "cli" : "desktop"
        let isRotatingSession = Self.isRotatingSessionToken(auth.refreshToken)
        var effectiveRefreshToken = auth.refreshToken
        let seedFingerprint = Self.fingerprint(sourceKey: sourceKey, auth: auth)

        let token: String
        var usage: HTTPResponse
        if isRotatingSession {
            sessionStore.remove(for: sourceKey)
            guard let accessToken = auth.accessToken, !accessToken.isEmpty else {
                throw Self.expiredRotatingSession()
            }
            if let exp = ProviderParsing.jwtExpiration(accessToken), exp <= dateProvider.now() {
                throw Self.expiredRotatingSession()
            }
            token = accessToken
            usage = try await requestUsage(token)
            if usage.statusCode == 401 || usage.statusCode == 403 {
                throw Self.expiredRotatingSession()
            }
        } else {
            if let persisted = sessionStore.load(for: sourceKey) {
                if persisted.seedFingerprint == seedFingerprint {
                    auth.accessToken = persisted.accessToken
                    if let rotatedRefresh = persisted.refreshToken, !rotatedRefresh.isEmpty {
                        effectiveRefreshToken = rotatedRefresh
                    }
                } else {
                    sessionStore.remove(for: sourceKey)
                }
            }

            if auth.source == .keychain,
               authStore.needsRefresh(auth.accessToken),
               let renewed = renewedCLIToken,
               renewed.refreshToken == effectiveRefreshToken {
                auth.accessToken = renewed.accessToken
            }
            if authStore.needsRefresh(auth.accessToken) {
                let refreshed = try await refresh(
                    source: auth.source,
                    refreshToken: effectiveRefreshToken,
                    dpopKey: auth.dpopKey,
                    seedFingerprint: seedFingerprint,
                    sourceKey: sourceKey
                )
                auth.accessToken = refreshed.accessToken
                if let rotated = refreshed.refreshToken, !rotated.isEmpty {
                    effectiveRefreshToken = rotated
                }
            }
            guard var resolvedToken = auth.accessToken else {
                throw Self.expiredSession(auth.source)
            }

            usage = try await requestUsage(resolvedToken)
            if usage.statusCode == 401 || usage.statusCode == 403 {
                let refreshed = try await refresh(
                    source: auth.source,
                    refreshToken: effectiveRefreshToken,
                    dpopKey: auth.dpopKey,
                    seedFingerprint: seedFingerprint,
                    sourceKey: sourceKey
                )
                resolvedToken = refreshed.accessToken
                if let rotated = refreshed.refreshToken, !rotated.isEmpty {
                    effectiveRefreshToken = rotated
                }
                usage = try await requestUsage(resolvedToken)
            }
            if usage.statusCode == 401 || usage.statusCode == 403 {
                if auth.source == .keychain {
                    renewedCLIToken = nil
                }
                sessionStore.remove(for: sourceKey)
                throw Self.expiredSession(auth.source)
            }
            token = resolvedToken
        }
        if usage.statusCode == 429 {
            throw ProviderFailure(
                .rateLimited,
                "Grok Build is rate limited. Try again later.",
                retryAt: ProviderParsing.retryDate(
                    from: usage,
                    now: dateProvider.now()
                )
            )
        }
        let plan = try? await client.fetchPlan(accessToken: token)
        let legacy = try CursorUsageMapper.map(
            usageResponse: usage,
            planResponse: plan,
            now: dateProvider.now()
        )
        var email = AccountEmail.jwt(token)
        if email == nil, let identity, let cookie = try? CursorUsageClient.sessionCookie(accessToken: token) {
            email = await identityCache.read(credential: auth.refreshToken ?? token) { try await identity.cursor(cookie) }
        }
        let merged = plan.flatMap { try? ProviderParsing.object(from: $0.body) }?["isMerged"] as? Bool == true
        let weekly = legacyPlanIsWeekly(plan)
        guard merged || weekly else { return legacy.withCredential(source: "Cursor desktop", account: email, email: email) }
        let dashboardToken = token
        let sharedToken = token
        async let dashboard = try? client.fetchDashboard(accessToken: dashboardToken, path: "/api/dashboard/v2/usage-status?scope=user")
        async let shared = try? client.fetchDashboard(accessToken: sharedToken, path: "/api/dashboard/get-sand-usage-status", post: true)
        let snapshot = try await CursorUnifiedUsageMapper.map(legacy: legacy, dashboard: dashboard, shared: shared,
                                                     isMerged: merged, now: dateProvider.now())
        return snapshot.withCredential(source: "Grok Build desktop", account: email, email: email)
    }

    private func legacyPlanIsWeekly(_ response: HTTPResponse?) -> Bool {
        guard let response, let body = try? ProviderParsing.object(from: response.body),
              let info = ProviderParsing.object(body["planInfo"]) else { return false }
        return ProviderParsing.string(info["includedUsagePeriod"]) == "INCLUDED_USAGE_PERIOD_WEEKLY"
    }

    private func requestUsage(_ token: String) async throws -> HTTPResponse {
        do {
            return try await client.fetchUsage(accessToken: token)
        } catch {
            throw ProviderFailure(
                .transient,
                "Grok Build could not be reached."
            )
        }
    }

    private static func isRotatingSessionToken(_ refreshToken: String?) -> Bool {
        refreshToken?.hasPrefix("session_rt_") == true
    }

    private static func expiredRotatingSession() -> ProviderFailure {
        ProviderFailure(
            .authentication,
            "Grok Build session expired. Open Grok Build to refresh."
        )
    }

    /// Signing in to the editor again does not renew the Grok Build CLI's login,
    /// so an expired CLI session names the command that does.
    private static func expiredSession(
        _ source: CursorAuthState.Source
    ) -> ProviderFailure {
        switch source {
        case .sqlite, .sqliteEncrypted:
            ProviderFailure(
                .authentication,
                "Grok Build session expired. Sign in again."
            )
        case .keychain:
            ProviderFailure(
                .authentication,
                "Grok Build CLI session expired. Run `agent login`."
            )
        }
    }

    private func refresh(
        source: CursorAuthState.Source,
        refreshToken: String?,
        dpopKey: CursorDpopKey?,
        seedFingerprint: String,
        sourceKey: String
    ) async throws -> CursorPersistedSession {
        guard !Self.isRotatingSessionToken(refreshToken) else {
            throw Self.expiredRotatingSession()
        }
        guard let refreshToken, !refreshToken.isEmpty else {
            if source == .keychain {
                renewedCLIToken = nil
            }
            throw Self.expiredSession(source)
        }
        if let existing = refreshTasks[seedFingerprint] {
            return try await existing.value
        }

        let client = self.client
        let dateProvider = self.dateProvider
        let sessionStore = self.sessionStore

        let task = Task<CursorPersistedSession, Error> {
            if refreshToken.hasPrefix("session_rt_"), dpopKey == nil {
                throw Self.expiredSession(source)
            }
            let requestRefresh: @Sendable (Date) async throws -> HTTPResponse = { now in
                let proof = try dpopKey?.signProof(
                    method: "POST",
                    url: CursorUsageClient.refreshURL,
                    now: now
                )
                do {
                    return try await client.refresh(refreshToken, dpopProof: proof)
                } catch {
                    throw ProviderFailure(.transient, "Grok Build could not refresh its session.")
                }
            }

            let initialNow = dateProvider.now()
            var response = try await requestRefresh(initialNow)
            var decoded = try? JSONDecoder().decode(CursorRefreshResponse.self, from: response.body)

            if response.statusCode == 401,
               decoded?.error == "invalid_dpop_proof",
               dpopKey != nil,
               let serverDate = Self.parseHTTPDate(from: response.headers),
               abs(serverDate.timeIntervalSince(initialNow)) >= 1 {
                response = try await requestRefresh(serverDate)
                decoded = try? JSONDecoder().decode(CursorRefreshResponse.self, from: response.body)
            }

            if response.statusCode == 429 {
                throw ProviderFailure(
                    .rateLimited,
                    "Grok Build is rate limited. Try again later.",
                    retryAt: ProviderParsing.retryDate(from: response, now: dateProvider.now())
                )
            }
            if (500...599).contains(response.statusCode) {
                throw ProviderFailure(.transient, "Grok Build could not refresh its session.")
            }

            guard (200..<300).contains(response.statusCode),
                  let decoded,
                  decoded.shouldLogout != true,
                  let accessToken = decoded.accessToken,
                  !accessToken.isEmpty else {
                sessionStore.remove(for: sourceKey)
                throw Self.expiredSession(source)
            }

            let nextRefresh = decoded.refreshToken.flatMap { $0.isEmpty ? nil : $0 } ?? refreshToken
            let persisted = CursorPersistedSession(
                seedFingerprint: seedFingerprint,
                accessToken: accessToken,
                refreshToken: nextRefresh,
                updatedAt: dateProvider.now()
            )
            sessionStore.save(persisted, for: sourceKey)
            return persisted
        }

        refreshTasks[seedFingerprint] = task
        defer { refreshTasks.removeValue(forKey: seedFingerprint) }

        do {
            let persisted = try await task.value
            if source == .keychain {
                renewedCLIToken = (persisted.accessToken, refreshToken)
            }
            return persisted
        } catch let failure as ProviderFailure where failure.kind == .authentication {
            if source == .keychain {
                renewedCLIToken = nil
            }
            throw failure
        }
    }

    private static func fingerprint(sourceKey: String, auth: CursorAuthState) -> String {
        let seed = "\(sourceKey)\0\(auth.accessToken ?? "")\0\(auth.refreshToken ?? "")"
        return Data(SHA256.hash(data: Data(seed.utf8)))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private static func parseHTTPDate(from headers: [String: String]) -> Date? {
        guard let raw = headers.first(where: { $0.key.caseInsensitiveCompare("Date") == .orderedSame })?.value else {
            return nil
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: raw)
    }
}
