import XCTest
@testable import AIUsage

final class ProviderTests: XCTestCase {
    func testClaudeExpiredLoginWaitsAndIsReadOnceClaudeCodeRenewsIt() async throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let date = MutableDateProvider(start)
        let expiredOAuth = ClaudeOAuth(
            accessToken: "expired-access",
            refreshToken: "old-refresh",
            expiresAt: (start.timeIntervalSince1970 - 60) * 1_000,
            subscriptionType: "pro",
            rateLimitTier: "max_20x",
            scopes: ["user:profile"]
        )
        let keychain = MemoryKeychain(currentUser: [
            "Claude Code-credentials":
                encodedJSON(ClaudeCredentialsDocument(claudeAiOauth: expiredOAuth))
        ])
        let http = MockHTTPClient([
            httpResponse(json: """
            {"five_hour": {"utilization": 31, "resets_at": 1800003600}}
            """)
        ])
        let provider = ClaudeProvider(
            authStore: ClaudeAuthStore(
                environment: MockEnvironment(),
                files: MemoryFiles(),
                keychain: keychain,
                dateProvider: date
            ),
            client: ClaudeUsageClient(http: http),
            dateProvider: date
        )

        do {
            _ = try await provider.fetch()
            XCTFail("Expected waitingForRenewal")
        } catch let failure as ProviderFailure {
            XCTAssertEqual(failure, ClaudeProvider.waitingForRenewal)
        }
        let requestsBefore = await http.capturedRequests()
        XCTAssertTrue(requestsBefore.isEmpty)

        // Login without refreshToken asks to re-authenticate instead of waiting.
        let noRefresh = ClaudeOAuth(
            accessToken: "expired-no-refresh",
            refreshToken: nil,
            expiresAt: (start.timeIntervalSince1970 - 60) * 1_000,
            subscriptionType: "pro",
            rateLimitTier: nil,
            scopes: ["user:profile"]
        )
        try keychain.writeGenericPasswordForCurrentUser(
            service: "Claude Code-credentials",
            value: encodedJSON(ClaudeCredentialsDocument(claudeAiOauth: noRefresh))
        )
        do {
            _ = try await provider.fetch()
            XCTFail("Expected authentication failure")
        } catch let failure as ProviderFailure {
            XCTAssertEqual(failure.kind, .authentication)
            XCTAssertEqual(failure.message, "Token expired. Run `claude` to log in again.")
        }

        // Once Claude Code writes a renewed token, it is read immediately.
        let renewed = ClaudeOAuth(
            accessToken: "renewed-access",
            refreshToken: "new-refresh",
            expiresAt: (start.timeIntervalSince1970 + 3_600) * 1_000,
            subscriptionType: "pro",
            rateLimitTier: "max_20x",
            scopes: ["user:profile"]
        )
        try keychain.writeGenericPasswordForCurrentUser(
            service: "Claude Code-credentials",
            value: encodedJSON(ClaudeCredentialsDocument(claudeAiOauth: renewed))
        )
        let snapshot = try await provider.fetch()
        XCTAssertEqual(snapshot.sessionWindow?.usedPercent, 31)
        let requestsAfter = await http.capturedRequests()
        XCTAssertEqual(requestsAfter.map(\.url), [ClaudeAuthStore.usageWithResetGrantsURL])
    }

    func testClaudeWaitsForClaudeCodeAfter401Or403AndCachesRejectionFor15Minutes() async throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let date = MutableDateProvider(start)
        let oauth = ClaudeOAuth(
            accessToken: "revoked-access",
            refreshToken: "refresh",
            expiresAt: (start.timeIntervalSince1970 + 3_600) * 1_000,
            subscriptionType: "pro",
            rateLimitTier: nil,
            scopes: ["user:profile"]
        )
        let keychain = MemoryKeychain(currentUser: [
            "Claude Code-credentials":
                encodedJSON(ClaudeCredentialsDocument(claudeAiOauth: oauth))
        ])
        let http = MockHTTPClient([
            httpResponse(401),
            httpResponse(json: #"{"five_hour":{"utilization":18}}"#)
        ])
        let provider = ClaudeProvider(
            authStore: ClaudeAuthStore(
                environment: MockEnvironment(),
                files: MemoryFiles(),
                keychain: keychain,
                dateProvider: date
            ),
            client: ClaudeUsageClient(http: http),
            dateProvider: date
        )

        for _ in 0..<2 {
            do {
                _ = try await provider.fetch()
                XCTFail("Expected waitingForRenewal")
            } catch let failure as ProviderFailure {
                XCTAssertEqual(failure, ClaudeProvider.waitingForRenewal)
            }
            date.advance(by: 60)
        }
        // Only 1 HTTP request was sent; the second call hit the 15-minute rejection cache.
        let requestsDuringCache = await http.capturedRequests()
        XCTAssertEqual(requestsDuringCache.count, 1)

        // Replacing the token reads at once without waiting out the 15-minute cache.
        let fresh = ClaudeOAuth(
            accessToken: "fresh-access",
            refreshToken: "refresh-2",
            expiresAt: (start.timeIntervalSince1970 + 3_600) * 1_000,
            subscriptionType: "pro",
            rateLimitTier: nil,
            scopes: ["user:profile"]
        )
        try keychain.writeGenericPasswordForCurrentUser(
            service: "Claude Code-credentials",
            value: encodedJSON(ClaudeCredentialsDocument(claudeAiOauth: fresh))
        )
        let snapshot = try await provider.fetch()
        XCTAssertEqual(snapshot.sessionWindow?.usedPercent, 18)
        let requestsAfterReplace = await http.capturedRequests()
        XCTAssertEqual(requestsAfterReplace.count, 2)
    }

    func testClaudeCooldownSkipsSecondRequestAfter429() async {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let oauth = ClaudeOAuth(
            accessToken: "access",
            refreshToken: "refresh",
            expiresAt: (now.timeIntervalSince1970 + 3_600) * 1_000,
            subscriptionType: nil,
            rateLimitTier: nil,
            scopes: ["user:profile"]
        )
        let keychain = MemoryKeychain(currentUser: [
            "Claude Code-credentials":
                encodedJSON(ClaudeCredentialsDocument(claudeAiOauth: oauth))
        ])
        // The first fetch reads the reset grants; their limit only falls back
        // to the plain read, whose limit starts the cooldown.
        let http = MockHTTPClient([
            httpResponse(429, headers: ["Retry-After": "120"]),
            httpResponse(429, headers: ["Retry-After": "120"])
        ])
        let date = FixedDateProvider(value: now)
        let provider = ClaudeProvider(
            authStore: ClaudeAuthStore(
                environment: MockEnvironment(),
                files: MemoryFiles(),
                keychain: keychain,
                dateProvider: date
            ),
            client: ClaudeUsageClient(http: http),
            dateProvider: date
        )

        for _ in 0..<2 {
            do {
                _ = try await provider.fetch()
                XCTFail("Expected rate limit")
            } catch let failure as ProviderFailure {
                XCTAssertEqual(failure.kind, .rateLimited)
                // A short Retry-After still waits the five-minute minimum,
                // because Anthropic keeps its own penalty for longer.
                XCTAssertEqual(
                    failure.retryAt,
                    now.addingTimeInterval(300)
                )
            } catch {
                XCTFail("Unexpected error: \(error)")
            }
        }

        let urls = await http.capturedRequests().map(\.url)
        XCTAssertEqual(urls, [
            ClaudeAuthStore.usageWithResetGrantsURL,
            ClaudeAuthStore.usageURL
        ])
    }

    func testCodexProactiveRefreshUsesExactSourceAndFormEncoding() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let auth = CodexAuth(
            tokens: CodexTokens(
                accessToken: jwt(expiration: now.timeIntervalSince1970 + 60),
                refreshToken: "refresh +&",
                idToken: "old-id",
                accountID: "account-1"
            ),
            lastRefresh: nil,
            apiKey: nil
        )
        let files = MemoryFiles([
            "~/.config/codex/auth.json": encodedJSON(auth)
        ])
        let http = MockHTTPClient([
            httpResponse(json: """
            {
              "access_token": "new-access",
              "refresh_token": "new-refresh",
              "id_token": "new-id"
            }
            """),
            httpResponse(json: """
            {
              "plan_type": "pro",
              "rate_limit": {
                "primary_window": {
                  "used_percent": 9,
                  "limit_window_seconds": 18000
                }
              }
            }
            """)
        ])
        let date = FixedDateProvider(value: now)
        let provider = CodexProvider(
            authStore: CodexAuthStore(
                environment: MockEnvironment(),
                files: files,
                keychain: MemoryKeychain(),
                dateProvider: date
            ),
            client: CodexUsageClient(http: http),
            dateProvider: date
        )

        let snapshot = try await provider.fetch()

        XCTAssertEqual(snapshot.planName, "Pro 200")
        XCTAssertEqual(snapshot.sessionWindow?.usedPercent, 9)
        let requests = await http.capturedRequests()
        XCTAssertEqual(requests.map(\.url), [
            CodexUsageClient.refreshURL,
            CodexUsageClient.usageURL
        ])
        let form = String(data: requests[0].body ?? Data(), encoding: .utf8)
        XCTAssertTrue(form?.contains("refresh_token=refresh%20%2B%26") == true)
        XCTAssertEqual(requests[1].headers["ChatGPT-Account-Id"], "account-1")

        let saved = try XCTUnwrap(files.value(at: "~/.config/codex/auth.json"))
        let savedAuth = try XCTUnwrap(CodexAuthStore.parseAuth(saved))
        XCTAssertEqual(savedAuth.tokens?.accessToken, "new-access")
        XCTAssertEqual(savedAuth.tokens?.refreshToken, "new-refresh")
    }

    func testClaudeOrganizationOAuthBlockSkipsRefreshAndReportsWhy() async {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let oauth = ClaudeOAuth(
            accessToken: "access",
            refreshToken: "refresh",
            expiresAt: (now.timeIntervalSince1970 + 3_600) * 1_000,
            subscriptionType: nil,
            rateLimitTier: nil,
            scopes: ["user:profile"]
        )
        let keychain = MemoryKeychain(currentUser: [
            "Claude Code-credentials":
                encodedJSON(ClaudeCredentialsDocument(claudeAiOauth: oauth))
        ])
        let http = MockHTTPClient([
            httpResponse(
                403,
                json: """
                {
                  "error": {
                    "details": {
                      "error_code": "oauth_not_allowed_for_organization"
                    }
                  }
                }
                """
            )
        ])
        let date = FixedDateProvider(value: now)
        let provider = ClaudeProvider(
            authStore: ClaudeAuthStore(
                environment: MockEnvironment(),
                files: MemoryFiles(),
                keychain: keychain,
                dateProvider: date
            ),
            client: ClaudeUsageClient(http: http),
            dateProvider: date
        )

        do {
            _ = try await provider.fetch()
            XCTFail("Expected organization OAuth block failure")
        } catch let failure as ProviderFailure {
            XCTAssertEqual(failure.kind, .authentication)
            XCTAssertEqual(
                failure.message,
                "This Claude organization doesn't allow OAuth sign-ins, so its usage can't be read."
            )
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let requests = await http.capturedRequests()
        XCTAssertEqual(requests.count, 1)
    }

    func testClaudeStaleFallbackCopyDoesNotResetActiveReading() async throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let date = MutableDateProvider(start)
        let keychainOAuth = ClaudeOAuth(
            accessToken: "kc-active",
            refreshToken: "kc-refresh",
            expiresAt: (start.timeIntervalSince1970 + 3_600) * 1_000,
            subscriptionType: "pro",
            rateLimitTier: nil,
            scopes: ["user:profile"]
        )
        let expiredFileOAuth = ClaudeOAuth(
            accessToken: "file-expired",
            refreshToken: "file-refresh",
            expiresAt: (start.timeIntervalSince1970 - 60) * 1_000,
            subscriptionType: "pro",
            rateLimitTier: nil,
            scopes: ["user:profile"]
        )
        let keychain = MemoryKeychain(currentUser: [
            "Claude Code-credentials":
                encodedJSON(ClaudeCredentialsDocument(claudeAiOauth: keychainOAuth))
        ])
        let files = MemoryFiles([
            "~/.claude/.credentials.json":
                encodedJSON(ClaudeCredentialsDocument(claudeAiOauth: expiredFileOAuth))
        ])
        let http = MockHTTPClient([
            httpResponse(json: #"{"five_hour":{"utilization":22}}"#),
            httpResponse(json: #"{"five_hour":{"utilization":99}}"#)
        ])
        let provider = ClaudeProvider(
            authStore: ClaudeAuthStore(
                environment: MockEnvironment(),
                files: files,
                keychain: keychain,
                dateProvider: date
            ),
            client: ClaudeUsageClient(http: http),
            dateProvider: date
        )

        let first = try await provider.fetch()
        XCTAssertEqual(first.sessionWindow?.usedPercent, 22)

        // Even if the keychain temporarily disappears and only the expired file
        // copy is probed, returning the keychain login keeps its active reading
        // within the 15-minute window instead of re-reading.
        try keychain.writeGenericPasswordForCurrentUser(service: "Claude Code-credentials", value: "{}")
        do {
            _ = try await provider.fetch()
            XCTFail("Expected waitingForRenewal")
        } catch let failure as ProviderFailure {
            XCTAssertEqual(failure, ClaudeProvider.waitingForRenewal)
        }

        try keychain.writeGenericPasswordForCurrentUser(
            service: "Claude Code-credentials",
            value: encodedJSON(ClaudeCredentialsDocument(claudeAiOauth: keychainOAuth))
        )
        date.advance(by: 60)
        let second = try await provider.fetch()
        XCTAssertEqual(second.sessionWindow?.usedPercent, 22)
        let requests = await http.capturedRequests()
        XCTAssertEqual(requests.count, 1)
    }
}
