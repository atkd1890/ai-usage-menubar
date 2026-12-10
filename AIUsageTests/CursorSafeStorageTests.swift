import CryptoKit
import XCTest
@testable import AIUsage

final class CursorSafeStorageTests: XCTestCase {
    private let password = "test-safe-storage-password"
    // Independently generated with Python hashlib PBKDF2 and OpenSSL AES-CBC.
    private let fixture = "cursor-safe-storage:v1:djEw0n4nhuLODwp9js1TG9vuFpdABm1vC+YjVYg+JbGubIM="

    func testChromiumKnownVector() throws {
        XCTAssertEqual(try CursorTokenCodec.decode(fixture, password: password), "fake-access-token")
        XCTAssertEqual(try CursorTokenCodec.encode("fake-access-token", password: password), fixture)
    }

    func testInvalidEnvelopeAndWrongKeyFail() {
        for value in ["cursor-safe-storage:v2:abc", "cursor-safe-storage:v1:!", "cursor-safe-storage:v1:djEx", "cursor-safe-storage:v1:djEw"] {
            XCTAssertThrowsError(try CursorTokenCodec.decode(value, password: password))
        }
        XCTAssertThrowsError(try CursorTokenCodec.decode(fixture, password: "wrong-password"))
    }

    func testLoadsBothEncryptedTokens() throws {
        let db = CursorTestSQLite(access: fixture, refresh: fixture)
        let store = CursorAuthStore(sqlite: db, keychain: keychain())
        let state = try XCTUnwrap(store.load())
        XCTAssertEqual(state.accessToken, "fake-access-token")
        XCTAssertEqual(state.refreshToken, "fake-access-token")
        XCTAssertEqual(state.source, .sqliteEncrypted)
        XCTAssertTrue(db.writes.isEmpty)
    }

    func testLegacyPlaintextDoesNotReadSafeStorageKey() throws {
        let db = CursorTestSQLite(access: "legacy-token", refresh: "legacy-refresh")
        let keys = MemoryKeychain()
        let store = CursorAuthStore(sqlite: db, keychain: keys)
        XCTAssertEqual(try store.load()?.source, .sqlite)
        XCTAssertFalse(keys.genericReads.contains(CursorTokenCodec.keychainService))
        try store.saveAccessToken("new-token", source: .sqlite)
        XCTAssertTrue(db.writes.last?.contains("'new-token'") == true)
    }

    func testLegacyKeychainFallbackStillWorks() throws {
        let keys = MemoryKeychain(generic: [CursorAuthStore.accessTokenService: "keychain-token"])
        let store = CursorAuthStore(sqlite: CursorTestSQLite(), keychain: keys)
        XCTAssertEqual(try store.load()?.accessToken, "keychain-token")
        XCTAssertEqual(try store.load()?.source, .keychain)
    }

    func testMissingKeyIsStorageFailureInsteadOfExpiredSession() {
        let store = CursorAuthStore(sqlite: CursorTestSQLite(access: fixture), keychain: MemoryKeychain())
        XCTAssertThrowsError(try store.load()) { error in
            XCTAssertEqual((error as? ProviderFailure)?.kind, .storage)
            XCTAssertTrue((error as? ProviderFailure)?.message.contains("key is missing") == true)
        }
    }

    func testDeniedKeychainIsStorageFailure() {
        let store = CursorAuthStore(sqlite: CursorTestSQLite(access: fixture), keychain: DeniedCursorKeychain())
        XCTAssertThrowsError(try store.load()) { error in
            XCTAssertEqual((error as? ProviderFailure)?.kind, .storage)
            XCTAssertTrue((error as? ProviderFailure)?.message.contains("Allow access") == true)
        }
    }

    func testRefreshPersistsRotatedTokenInSessionStoreWithoutWritingSourceDB() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let sessionURL = dir.appendingPathComponent("cursor-auth.json")
        defer { try? FileManager.default.removeItem(at: dir) }

        let token = "header.eyJleHAiOjQxMDI0NDQ4MDB9.signature"
        let validRefreshed = "header.eyJleHAiOjQxMDI0NDQ5MDB9.signature"
        let encrypted = try CursorTokenCodec.encode(token, password: password)
        let db = CursorTestSQLite(access: encrypted, refresh: fixture)
        let http = MockHTTPClient([
            httpResponse(401),
            httpResponse(json: "{\"access_token\":\"\(validRefreshed)\",\"refresh_token\":\"rotated-refresh\"}"),
            httpResponse(json: "{\"enabled\":true,\"planUsage\":{\"totalPercentUsed\":25}}"),
            httpResponse(json: "{\"planInfo\":{\"planName\":\"Pro\"}}"),
            httpResponse(json: "{\"enabled\":true,\"planUsage\":{\"totalPercentUsed\":30}}"),
            httpResponse(json: "{\"planInfo\":{\"planName\":\"Pro\"}}")
        ])
        let sessionStore = CursorSessionStore(fileURL: sessionURL)
        let provider = CursorProvider(
            authStore: CursorAuthStore(sqlite: db, keychain: keychain()),
            client: CursorUsageClient(http: http),
            sessionStore: sessionStore
        )
        let result = try await provider.fetch()
        XCTAssertEqual(result.windows.first?.usedPercent, 25)
        XCTAssertTrue(db.writes.isEmpty)

        // New provider instance reloads the rotated access token from CursorSessionStore without re-refreshing.
        let reloadedProvider = CursorProvider(
            authStore: CursorAuthStore(sqlite: db, keychain: keychain()),
            client: CursorUsageClient(http: http),
            sessionStore: CursorSessionStore(fileURL: sessionURL)
        )
        let second = try await reloadedProvider.fetch()
        XCTAssertEqual(second.windows.first?.usedPercent, 30)

        let requests = await http.capturedRequests()
        XCTAssertEqual(requests[0].headers["Authorization"], "Bearer " + token)
        let body = try XCTUnwrap(requests[1].body)
        let refresh = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: String])
        XCTAssertEqual(refresh["refresh_token"], "fake-access-token")
        XCTAssertEqual(requests[2].headers["Authorization"], "Bearer \(validRefreshed)")
        XCTAssertEqual(requests.filter { $0.url.absoluteString.contains("oauth/token") }.count, 1)
    }

    func testRotatingSessionTokenNeverCallsRefreshWhenExpired() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let sessionURL = dir.appendingPathComponent("cursor-auth.json")
        defer { try? FileManager.default.removeItem(at: dir) }

        let expiredToken = "header.eyJleHAiOjEwfQ.signature"
        let db = CursorTestSQLite(
            access: try CursorTokenCodec.encode(expiredToken, password: password),
            refresh: try CursorTokenCodec.encode("session_rt_test_token", password: password)
        )
        let store = CursorSessionStore(fileURL: sessionURL)
        store.save(
            CursorPersistedSession(seedFingerprint: "stale", accessToken: "stale-access", refreshToken: "session_rt_stale", updatedAt: Date()),
            for: "desktop"
        )
        let http = MockHTTPClient([])

        let provider = CursorProvider(
            authStore: CursorAuthStore(sqlite: db, keychain: keychain()),
            client: CursorUsageClient(http: http),
            dateProvider: FixedDateProvider(value: Date(timeIntervalSince1970: 1_796_544_000)),
            sessionStore: store
        )
        do {
            _ = try await provider.fetch()
            XCTFail("Expected authentication failure")
        } catch let failure as ProviderFailure {
            XCTAssertEqual(failure.kind, .authentication)
            XCTAssertEqual(failure.message, "Grok Build session expired. Open Grok Build to refresh.")
        }

        let requests = await http.capturedRequests()
        XCTAssertTrue(requests.isEmpty)
        XCTAssertNil(store.load(for: "desktop"))
    }

    func testRotatingSessionTokenUsesValidAccessTokenNearExpiryWithoutProactiveRefresh() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let sessionURL = dir.appendingPathComponent("cursor-auth.json")
        defer { try? FileManager.default.removeItem(at: dir) }

        let now = Date(timeIntervalSince1970: 1_796_544_000)
        // exp = now + 120s (within the 300s proactive refresh window, but not yet expired)
        let payloadData = try JSONSerialization.data(withJSONObject: ["exp": Int(now.timeIntervalSince1970) + 120])
        let payloadB64 = payloadData.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        let nearExpiryToken = "header.\(payloadB64).signature"

        let db = CursorTestSQLite(
            access: try CursorTokenCodec.encode(nearExpiryToken, password: password),
            refresh: try CursorTokenCodec.encode("session_rt_test_token", password: password)
        )
        let http = MockHTTPClient([
            httpResponse(json: "{\"enabled\":true,\"planUsage\":{\"totalPercentUsed\":42}}"),
            httpResponse(json: "{\"planInfo\":{\"planName\":\"Pro\"}}")
        ])

        let provider = CursorProvider(
            authStore: CursorAuthStore(sqlite: db, keychain: keychain()),
            client: CursorUsageClient(http: http),
            dateProvider: FixedDateProvider(value: now),
            sessionStore: CursorSessionStore(fileURL: sessionURL)
        )
        let result = try await provider.fetch()
        XCTAssertEqual(result.windows.first?.usedPercent, 42)

        let requests = await http.capturedRequests()
        XCTAssertFalse(requests.contains { $0.url.absoluteString.contains("oauth/token") })
    }

    func testRotatingSessionTokenDoesNotRefreshOn401() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let sessionURL = dir.appendingPathComponent("cursor-auth.json")
        defer { try? FileManager.default.removeItem(at: dir) }

        let validToken = "header.eyJleHAiOjQxMDI0NDk5MDB9.signature"
        let db = CursorTestSQLite(
            access: try CursorTokenCodec.encode(validToken, password: password),
            refresh: try CursorTokenCodec.encode("session_rt_test_token", password: password)
        )
        let http = MockHTTPClient([httpResponse(401)])

        let provider = CursorProvider(
            authStore: CursorAuthStore(sqlite: db, keychain: keychain()),
            client: CursorUsageClient(http: http),
            dateProvider: FixedDateProvider(value: Date(timeIntervalSince1970: 1_796_544_000)),
            sessionStore: CursorSessionStore(fileURL: sessionURL)
        )
        do {
            _ = try await provider.fetch()
            XCTFail("Expected authentication failure")
        } catch let failure as ProviderFailure {
            XCTAssertEqual(failure.kind, .authentication)
            XCTAssertEqual(failure.message, "Grok Build session expired. Open Grok Build to refresh.")
        }

        let requests = await http.capturedRequests()
        XCTAssertEqual(requests.count, 1)
        XCTAssertFalse(requests.contains { $0.url.absoluteString.contains("oauth/token") })
    }

    func testRateLimitedRefreshPreservesPersistedSession() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let sessionURL = dir.appendingPathComponent("cursor-auth.json")
        defer { try? FileManager.default.removeItem(at: dir) }

        let expiredToken = "header.eyJleHAiOjEwfQ.signature"
        let db = CursorTestSQLite(
            access: try CursorTokenCodec.encode(expiredToken, password: password),
            refresh: fixture
        )
        let store = CursorSessionStore(fileURL: sessionURL)
        let auth = try XCTUnwrap(CursorAuthStore(sqlite: db, keychain: keychain()).load())
        let seedSeed = "desktop\0\(auth.accessToken ?? "")\0\(auth.refreshToken ?? "")"
        let seedData = Data(SHA256.hash(data: Data(seedSeed.utf8))).map { String(format: "%02x", $0) }.joined()
        store.save(
            CursorPersistedSession(seedFingerprint: seedData, accessToken: expiredToken, refreshToken: "rotated-rt", updatedAt: Date()),
            for: "desktop"
        )

        let provider = CursorProvider(
            authStore: CursorAuthStore(sqlite: db, keychain: keychain()),
            client: CursorUsageClient(http: MockHTTPClient([httpResponse(429)])),
            sessionStore: store
        )
        do {
            _ = try await provider.fetch()
            XCTFail("Expected rateLimited error")
        } catch let failure as ProviderFailure {
            XCTAssertEqual(failure.kind, .rateLimited)
        }
        XCTAssertNotNil(store.load(for: "desktop"))
    }

    @MainActor
    func testUsageStorePreservesGrokBrandingAfterAuthenticationFailure() async {
        let provider = SequenceCursorProvider(results: [
            .success(ProviderSnapshot(
                provider: .cursor,
                planName: "X Premium+",
                windows: [QuotaWindow(kind: .weekly, usedPercent: 12, resetsAt: nil)],
                fetchedAt: Date(),
                xSubscription: XSubscriptionUsage(products: [], prepaidDollars: nil, additionalUsageResetsAt: nil, additionalUsageEnabled: nil, additionalUsageUnavailable: false)
            )),
            .failure(ProviderFailure(.authentication, "Grok Build session expired. Sign in again."))
        ])
        let store = UsageStore(
            providers: [provider],
            history: UsageHistory(file: nil),
            analytics: TokenAnalytics(enabled: false),
            availabilityChecker: FixedProviderAvailabilityChecker(installed: [.cursor]),
            trackedProviderIDs: [.cursor]
        )
        await store.refresh()
        XCTAssertEqual(store.states[.cursor]?.isXSubscription, true)
        XCTAssertEqual(store.states[.cursor]?.displayName, "Grok")

        await store.refresh()
        XCTAssertNil(store.states[.cursor]?.snapshot)
        XCTAssertEqual(store.states[.cursor]?.failure?.kind, .authentication)
        XCTAssertEqual(store.states[.cursor]?.isXSubscription, true)
        XCTAssertEqual(store.states[.cursor]?.displayName, "Grok")
    }

    func testCLIRefreshKeepsTokenInMemoryWithoutWritingKeychain() async throws {
        let validJWT = "header.eyJleHAiOjQxMDI0NDQ4MDB9.signature"
        let secondValidJWT = "header.eyJleHAiOjQxMDI0NDQ4MDF9.signature"
        let keychain = WriteRejectingCursorKeychain(generic: [
            CursorAuthStore.accessTokenService: "expired-cli-token",
            CursorAuthStore.refreshTokenService: "cli-refresh-1"
        ])
        let http = MockHTTPClient([
            httpResponse(json: "{\"access_token\":\"\(validJWT)\"}"),
            httpResponse(json: "{\"enabled\":true,\"planUsage\":{\"totalPercentUsed\":15}}"),
            httpResponse(json: "{\"planInfo\":{\"planName\":\"Pro\"}}"),
            // Second fetch reuses renewedCLIToken in memory without refreshing
            httpResponse(json: "{\"enabled\":true,\"planUsage\":{\"totalPercentUsed\":20}}"),
            httpResponse(json: "{\"planInfo\":{\"planName\":\"Pro\"}}"),
            // Third fetch sees a changed refreshToken -> refreshes again
            httpResponse(json: "{\"access_token\":\"\(secondValidJWT)\"}"),
            httpResponse(json: "{\"enabled\":true,\"planUsage\":{\"totalPercentUsed\":25}}"),
            httpResponse(json: "{\"planInfo\":{\"planName\":\"Pro\"}}")
        ])
        let provider = CursorProvider(
            authStore: CursorAuthStore(sqlite: CursorTestSQLite(), keychain: keychain),
            client: CursorUsageClient(http: http)
        )

        let first = try await provider.fetch()
        XCTAssertEqual(first.windows.first?.usedPercent, 15)

        let second = try await provider.fetch()
        XCTAssertEqual(second.windows.first?.usedPercent, 20)

        keychain.setGeneric(service: CursorAuthStore.refreshTokenService, value: "cli-refresh-2")
        let third = try await provider.fetch()
        XCTAssertEqual(third.windows.first?.usedPercent, 25)

        let requests = await http.capturedRequests()
        let refreshCalls = requests.filter { $0.url.absoluteString.contains("oauth/token") }
        XCTAssertEqual(refreshCalls.count, 2)
    }

    func testExpiredCLISessionPromptsAgentLogin() async {
        let noRefreshKeychain = WriteRejectingCursorKeychain(generic: [
            CursorAuthStore.accessTokenService: "expired-cli-token"
        ])
        let providerNoRefresh = CursorProvider(
            authStore: CursorAuthStore(sqlite: CursorTestSQLite(), keychain: noRefreshKeychain),
            client: CursorUsageClient(http: MockHTTPClient([]))
        )
        do {
            _ = try await providerNoRefresh.fetch()
            XCTFail("Expected Grok Build CLI session expired error")
        } catch let failure as ProviderFailure {
            XCTAssertEqual(failure.kind, .authentication)
            XCTAssertEqual(failure.message, "Grok Build CLI session expired. Run `agent login`.")
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let failingKeychain = WriteRejectingCursorKeychain(generic: [
            CursorAuthStore.accessTokenService: "expired-cli-token",
            CursorAuthStore.refreshTokenService: "expired-refresh"
        ])
        let http = MockHTTPClient([
            httpResponse(401, json: "{\"shouldLogout\":true}")
        ])
        let providerFailedRefresh = CursorProvider(
            authStore: CursorAuthStore(sqlite: CursorTestSQLite(), keychain: failingKeychain),
            client: CursorUsageClient(http: http)
        )
        do {
            _ = try await providerFailedRefresh.fetch()
            XCTFail("Expected Grok Build CLI session expired error")
        } catch let failure as ProviderFailure {
            XCTAssertEqual(failure.kind, .authentication)
            XCTAssertEqual(failure.message, "Grok Build CLI session expired. Run `agent login`.")
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testStoragePermissionErrorPropagatesInsteadOfLookingLoggedOut() {
        let store = CursorAuthStore(sqlite: PermissionDeniedCursorSQLite(), keychain: MemoryKeychain())
        XCTAssertThrowsError(try store.load()) { error in
            guard let failure = error as? ProviderFailure else {
                return XCTFail("Expected ProviderFailure, got \(error)")
            }
            XCTAssertEqual(failure.kind, .storage)
            XCTAssertTrue(failure.message.contains("Privacy & Security"))
        }
    }

    private func keychain() -> MemoryKeychain {
        MemoryKeychain(generic: [CursorTokenCodec.keychainService: password])
    }
}

private final class CursorTestSQLite: SQLiteValueReading, @unchecked Sendable {
    let access: String?
    let refresh: String?
    let dpop: String?
    private let lock = NSLock()
    private var statements: [String] = []
    var writes: [String] { lock.withLock { statements } }

    init(access: String? = nil, refresh: String? = nil, dpop: String? = nil) {
        self.access = access
        self.refresh = refresh
        self.dpop = dpop
    }
    func queryValue(path: String, sql: String) throws -> String? {
        if sql.contains(CursorAuthStore.accessTokenKey) { return access }
        if sql.contains(CursorAuthStore.refreshTokenKey) { return refresh }
        if sql.contains(CursorAuthStore.dpopKeyKey) { return dpop }
        return nil
    }
    func execute(path: String, sql: String) throws {
        lock.withLock { statements.append(sql) }
    }
}

private struct PermissionDeniedCursorSQLite: SQLiteValueReading {
    func queryValue(path: String, sql: String) throws -> String? {
        throw ProviderFailure(
            .storage,
            "macOS denied access to the selected app or browser data. Allow AI Usage access in Privacy & Security, then refresh."
        )
    }

    func execute(path: String, sql: String) throws {}
}

private struct DeniedCursorKeychain: KeychainAccessing {
    func readGenericPassword(service: String) throws -> String? { throw KeychainError.readFailed }
    func writeGenericPassword(service: String, value: String) throws { throw KeychainError.writeFailed }
    func readGenericPasswordForCurrentUser(service: String) throws -> String? { throw KeychainError.readFailed }
    func writeGenericPasswordForCurrentUser(service: String, value: String) throws { throw KeychainError.writeFailed }
}

private final class WriteRejectingCursorKeychain: KeychainAccessing, @unchecked Sendable {
    private let lock = NSLock()
    private var generic: [String: String]

    init(generic: [String: String] = [:]) {
        self.generic = generic
    }

    func setGeneric(service: String, value: String) {
        lock.withLock { generic[service] = value }
    }

    func readGenericPassword(service: String) throws -> String? {
        lock.withLock { generic[service] }
    }

    func writeGenericPassword(service: String, value: String) throws {
        throw KeychainError.writeFailed
    }

    func readGenericPasswordForCurrentUser(service: String) throws -> String? { nil }

    func writeGenericPasswordForCurrentUser(service: String, value: String) throws {
        throw KeychainError.writeFailed
    }
}

private actor SequenceCursorProvider: UsageProvider {
    nonisolated let id: ProviderID = .cursor
    private var results: [Result<ProviderSnapshot, Error>]

    init(results: [Result<ProviderSnapshot, Error>]) {
        self.results = results
    }

    func fetch() async throws -> ProviderSnapshot {
        let next = results.isEmpty ? .failure(ProviderFailure(.authentication, "empty")) : results.removeFirst()
        return try next.get()
    }
}
