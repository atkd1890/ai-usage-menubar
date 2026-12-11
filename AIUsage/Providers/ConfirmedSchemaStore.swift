import Foundation
import Observation

/// Structured schema delta attached to a diagnostic warning so manual approval
/// (`Update`) updates only the reviewed API difference instead of muting future drift.
enum SchemaChangePatch: Codable, Equatable, Hashable, Sendable {
    case addJSONKeys(endpoint: String, keys: [String])
    case addNullOnlyJSONKeys(endpoint: String, keys: [String])
    case allowPopulatedJSONKeys(endpoint: String, keys: [String])
    case relaxRequiredJSONKeys(endpoint: String, keys: [String])
    case dropObservedJSONKeys(accountKey: String, endpoint: String, keys: [String], updatedPlanName: String?)
    case addProtobufTags(endpoint: String, tags: [Int])
    case relaxRequiredProtobufTags(endpoint: String, tags: [Int])
    case addEnumValue(endpoint: String, field: String, value: String)
    case acknowledgeNotice(endpoint: String, signature: String)
}

/// Per-account baseline of previously seen JSON keys and last observed plan name.
struct ObservedAccountSchema: Codable, Equatable, Sendable {
    var lastPlanName: String?
    var endpoints: [String: [String]]

    init(lastPlanName: String? = nil, endpoints: [String: [String]] = [:]) {
        self.lastPlanName = lastPlanName
        self.endpoints = endpoints
    }

    var isEmpty: Bool {
        endpoints.values.allSatisfy(\.isEmpty)
    }
}

/// User-accepted additions/relaxations layered over `ConfirmedSchemaCatalog`.
struct EndpointSchemaOverride: Codable, Equatable, Sendable {
    var addedJSONKeys: [String]
    var addedNullOnlyJSONKeys: [String]
    var allowedPopulatedJSONKeys: [String]
    var relaxedRequiredJSONKeys: [String]
    var addedProtobufTags: [Int]
    var relaxedRequiredProtobufTags: [Int]
    var addedEnums: [String: [String]]
    var acknowledgedNotices: [String]

    init(
        addedJSONKeys: [String] = [],
        addedNullOnlyJSONKeys: [String] = [],
        allowedPopulatedJSONKeys: [String] = [],
        relaxedRequiredJSONKeys: [String] = [],
        addedProtobufTags: [Int] = [],
        relaxedRequiredProtobufTags: [Int] = [],
        addedEnums: [String: [String]] = [:],
        acknowledgedNotices: [String] = []
    ) {
        self.addedJSONKeys = addedJSONKeys
        self.addedNullOnlyJSONKeys = addedNullOnlyJSONKeys
        self.allowedPopulatedJSONKeys = allowedPopulatedJSONKeys
        self.relaxedRequiredJSONKeys = relaxedRequiredJSONKeys
        self.addedProtobufTags = addedProtobufTags
        self.relaxedRequiredProtobufTags = relaxedRequiredProtobufTags
        self.addedEnums = addedEnums
        self.acknowledgedNotices = acknowledgedNotices
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        addedJSONKeys = try container.decodeIfPresent([String].self, forKey: .addedJSONKeys) ?? []
        addedNullOnlyJSONKeys = try container.decodeIfPresent([String].self, forKey: .addedNullOnlyJSONKeys) ?? []
        allowedPopulatedJSONKeys = try container.decodeIfPresent([String].self, forKey: .allowedPopulatedJSONKeys) ?? []
        relaxedRequiredJSONKeys = try container.decodeIfPresent([String].self, forKey: .relaxedRequiredJSONKeys) ?? []
        addedProtobufTags = try container.decodeIfPresent([Int].self, forKey: .addedProtobufTags) ?? []
        relaxedRequiredProtobufTags = try container.decodeIfPresent([Int].self, forKey: .relaxedRequiredProtobufTags) ?? []
        addedEnums = try container.decodeIfPresent([String: [String]].self, forKey: .addedEnums) ?? [:]
        acknowledgedNotices = try container.decodeIfPresent([String].self, forKey: .acknowledgedNotices) ?? []
    }

    var isEmpty: Bool {
        addedJSONKeys.isEmpty &&
            addedNullOnlyJSONKeys.isEmpty &&
            allowedPopulatedJSONKeys.isEmpty &&
            relaxedRequiredJSONKeys.isEmpty &&
            addedProtobufTags.isEmpty &&
            relaxedRequiredProtobufTags.isEmpty &&
            addedEnums.values.allSatisfy(\.isEmpty) &&
            acknowledgedNotices.isEmpty
    }
}

/// Persisted manual `confirmed` overrides for a single provider.
struct ProviderSchemaOverride: Codable, Equatable, Sendable {
    var endpoints: [String: EndpointSchemaOverride]
    var updatedAt: Date

    init(endpoints: [String: EndpointSchemaOverride] = [:], updatedAt: Date = Date()) {
        self.endpoints = endpoints
        self.updatedAt = updatedAt
    }
}

private struct PersistedConfirmedSchemasDocument: Codable {
    var schemaVersion: Int
    var providers: [String: ProviderSchemaOverride]
    var observedAccounts: [String: [String: ObservedAccountSchema]]?
}

/// Observable change token so SwiftUI views drop acknowledged warnings immediately
/// when the user clicks `Update` in the popover.
@MainActor
@Observable
final class ConfirmedSchemaObserver {
    static let shared = ConfirmedSchemaObserver()

    private(set) var revision = 0

    func notifyChanged() {
        revision += 1
    }
}

/// Thread-safe store combining bundled `ConfirmedSchemaCatalog` baselines with
/// persisted manual user confirmations (`confirmed-schemas.json`).
final class ConfirmedSchemaStore: @unchecked Sendable {
    static let defaultPath = "~/Library/Application Support/AI Usage/confirmed-schemas.json"
    static let fallbackNoticeEndpoint = "notices"

    static let shared: ConfirmedSchemaStore = {
        let isRunningTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        let url = isRunningTests ? nil : URL(fileURLWithPath: expandHome(defaultPath))
        return ConfirmedSchemaStore(fileURL: url) {
            Task { @MainActor in
                ConfirmedSchemaObserver.shared.notifyChanged()
            }
        }
    }()

    private let lock = NSLock()
    private let fileURL: URL?
    private let missingStreakThreshold: Int
    private let observer: (@Sendable () -> Void)?
    private var overrides: [String: ProviderSchemaOverride]
    private var observedAccounts: [String: [String: ObservedAccountSchema]]
    private var missingStreaks: [String: Int] = [:]

    init(
        fileURL: URL?,
        missingStreakThreshold: Int = 2,
        observer: (@Sendable () -> Void)? = nil
    ) {
        self.fileURL = fileURL
        self.missingStreakThreshold = max(1, missingStreakThreshold)
        self.observer = observer
        let loaded = Self.load(from: fileURL)
        self.overrides = loaded.providers
        self.observedAccounts = loaded.observedAccounts
    }

    func effectiveSchema(for provider: ProviderID, endpoint: String) -> EndpointConfirmedSchema {
        lock.withLock {
            effectiveSchemaLocked(for: provider, endpoint: endpoint)
        }
    }

    private func effectiveSchemaLocked(for provider: ProviderID, endpoint: String) -> EndpointConfirmedSchema {
        let baseline = ConfirmedSchemaCatalog.baseline(for: provider).endpoints[endpoint] ?? EndpointConfirmedSchema()
        let override = overrides[provider.rawValue]?.endpoints[endpoint]
        guard let override else { return baseline }

        let relaxedJSON = Set(override.relaxedRequiredJSONKeys)
        let relaxedProtobuf = Set(override.relaxedRequiredProtobufTags)

        var mergedEnums = baseline.enums
        for (field, extraValues) in override.addedEnums {
            mergedEnums[field] = Self.mergeUnique(mergedEnums[field] ?? [], with: extraValues)
        }

        let allowedPopulated = Set(override.allowedPopulatedJSONKeys)
        let mergedNullOnly = Self.mergeUnique(baseline.nullOnlyJSONKeys, with: override.addedNullOnlyJSONKeys)
            .filter { !allowedPopulated.contains($0) }

        return EndpointConfirmedSchema(
            jsonKeys: Self.mergeUnique(baseline.jsonKeys, with: override.addedJSONKeys),
            jsonKeyPrefixes: baseline.jsonKeyPrefixes,
            requiredJSONKeys: baseline.requiredJSONKeys.filter { !relaxedJSON.contains($0) },
            ephemeralJSONKeys: baseline.ephemeralJSONKeys,
            nullOnlyJSONKeys: mergedNullOnly,
            protobufTags: Self.mergeUnique(baseline.protobufTags, with: override.addedProtobufTags),
            requiredProtobufTags: baseline.requiredProtobufTags.filter { !relaxedProtobuf.contains($0) },
            enums: mergedEnums,
            acknowledgedNotices: Self.mergeUnique(baseline.acknowledgedNotices, with: override.acknowledgedNotices)
        )
    }

    /// Compares observed keys against the per-account baseline, tolerating ephemeral keys
    /// and requiring `missingStreakThreshold` consecutive absences before warning.
    func observe(
        provider: ProviderID,
        accountKey: String,
        planName: String?,
        endpoints: [String: Set<String>]
    ) -> [ProviderDiagnosticWarning] {
        guard !endpoints.isEmpty else { return [] }
        return lock.withLock {
            var providerAccounts = observedAccounts[provider.rawValue] ?? [:]
            var account = providerAccounts[accountKey] ?? ObservedAccountSchema()
            let previousPlan = account.lastPlanName
            var warnings: [ProviderDiagnosticWarning] = []
            var hasPendingMissing = false
            var dirty = false

            for endpoint in endpoints.keys.sorted() {
                guard let rawKeys = endpoints[endpoint] else { continue }
                let schema = effectiveSchemaLocked(for: provider, endpoint: endpoint)
                let ephemeral = Set(schema.ephemeralJSONKeys)
                let filteredActual = rawKeys.subtracting(ResponseSchemaWatch.noiseKeys).subtracting(ephemeral)

                if let existingKeys = account.endpoints[endpoint] {
                    let existingSet = Set(existingKeys)
                    for presentKey in filteredActual {
                        missingStreaks.removeValue(forKey: Self.streakKey(provider, accountKey, endpoint, presentKey))
                    }

                    let addedToAccount = filteredActual.subtracting(existingSet)
                    if !addedToAccount.isEmpty {
                        account.endpoints[endpoint] = Self.mergeUnique(existingKeys, with: Array(addedToAccount))
                        dirty = true
                    }

                    let missingNow = existingSet
                        .subtracting(filteredActual)
                        .subtracting(ephemeral)
                        .subtracting(ResponseSchemaWatch.noiseKeys)
                    if !missingNow.isEmpty {
                        hasPendingMissing = true
                    }
                    var confirmedMissing: [String] = []
                    for key in missingNow.sorted() {
                        let sKey = Self.streakKey(provider, accountKey, endpoint, key)
                        let streak = (missingStreaks[sKey] ?? 0) + 1
                        missingStreaks[sKey] = streak
                        if streak >= missingStreakThreshold {
                            confirmedMissing.append(key)
                        }
                    }

                    if !confirmedMissing.isEmpty {
                        let planChanged = previousPlan != planName && (previousPlan != nil || planName != nil)
                        let summary: String
                        let detail: String
                        if planChanged {
                            summary = confirmedMissing.count == 1
                                ? "Plan changed — field missing in \(endpoint)"
                                : "Plan changed — fields missing in \(endpoint)"
                            detail = "\(previousPlan ?? "None") → \(planName ?? "None"): \(confirmedMissing.joined(separator: ", "))"
                        } else {
                            summary = confirmedMissing.count == 1
                                ? "Previously seen field missing in \(endpoint)"
                                : "Previously seen fields missing in \(endpoint)"
                            detail = confirmedMissing.joined(separator: ", ")
                        }
                        warnings.append(ProviderDiagnosticWarning(
                            id: "schema.observedRemoved.\(endpoint)",
                            kind: .schemaRemoved,
                            summary: summary,
                            detail: detail,
                            patch: .dropObservedJSONKeys(
                                accountKey: accountKey,
                                endpoint: endpoint,
                                keys: confirmedMissing,
                                updatedPlanName: planName
                            )
                        ))
                    }
                } else if !filteredActual.isEmpty {
                    account.endpoints[endpoint] = filteredActual.sorted()
                    dirty = true
                }
            }

            if warnings.isEmpty && !hasPendingMissing && account.lastPlanName != planName {
                account.lastPlanName = planName
                dirty = true
            } else if account.lastPlanName == nil && planName != nil && warnings.isEmpty && !hasPendingMissing {
                account.lastPlanName = planName
                dirty = true
            }

            if dirty {
                providerAccounts[accountKey] = account
                observedAccounts[provider.rawValue] = providerAccounts
                persistLocked()
            }
            return warnings
        }
    }

    func isConfirmed(_ warning: ProviderDiagnosticWarning, for provider: ProviderID) -> Bool {
        guard let patch = warning.patch else {
            let schema = effectiveSchema(for: provider, endpoint: Self.fallbackNoticeEndpoint)
            return schema.acknowledgedNotices.contains(warning.id)
        }
        switch patch {
        case let .addJSONKeys(endpoint, keys),
             let .addNullOnlyJSONKeys(endpoint, keys):
            guard !keys.isEmpty else { return false }
            let schema = effectiveSchema(for: provider, endpoint: endpoint)
            let known = Set(schema.jsonKeys)
            return keys.allSatisfy { key in
                known.contains(key) || schema.jsonKeyPrefixes.contains { key.hasPrefix($0) }
            }
        case let .allowPopulatedJSONKeys(endpoint, keys):
            guard !keys.isEmpty else { return false }
            let nullOnly = Set(effectiveSchema(for: provider, endpoint: endpoint).nullOnlyJSONKeys)
            return keys.allSatisfy { !nullOnly.contains($0) }
        case let .relaxRequiredJSONKeys(endpoint, keys):
            guard !keys.isEmpty else { return false }
            let required = Set(effectiveSchema(for: provider, endpoint: endpoint).requiredJSONKeys)
            return keys.allSatisfy { !required.contains($0) }
        case let .dropObservedJSONKeys(accountKey, endpoint, keys, _):
            guard !keys.isEmpty else { return false }
            return lock.withLock {
                let recorded = Set(observedAccounts[provider.rawValue]?[accountKey]?.endpoints[endpoint] ?? [])
                return keys.allSatisfy { !recorded.contains($0) }
            }
        case let .addProtobufTags(endpoint, tags):
            guard !tags.isEmpty else { return false }
            let known = Set(effectiveSchema(for: provider, endpoint: endpoint).protobufTags)
            return tags.allSatisfy(known.contains)
        case let .relaxRequiredProtobufTags(endpoint, tags):
            guard !tags.isEmpty else { return false }
            let required = Set(effectiveSchema(for: provider, endpoint: endpoint).requiredProtobufTags)
            return tags.allSatisfy { !required.contains($0) }
        case let .addEnumValue(endpoint, field, value):
            let values = effectiveSchema(for: provider, endpoint: endpoint).enums[field] ?? []
            return values.contains(value)
        case let .acknowledgeNotice(endpoint, signature):
            let notices = effectiveSchema(for: provider, endpoint: endpoint).acknowledgedNotices
            return notices.contains(signature)
        }
    }

    func activeWarnings(for snapshot: ProviderSnapshot) -> [ProviderDiagnosticWarning] {
        snapshot.allDiagnosticWarnings.filter { !isConfirmed($0, for: snapshot.provider) }
    }

    func hasActiveWarnings(for snapshot: ProviderSnapshot) -> Bool {
        !activeWarnings(for: snapshot).isEmpty
    }

    func confirm(warnings: [ProviderDiagnosticWarning], for provider: ProviderID) {
        guard !warnings.isEmpty else { return }
        lock.withLock {
            var providerOverride = overrides[provider.rawValue] ?? ProviderSchemaOverride()
            var hasOverrideChange = false
            for warning in warnings {
                let patch = warning.patch ?? .acknowledgeNotice(
                    endpoint: Self.fallbackNoticeEndpoint,
                    signature: warning.id
                )
                if case let .dropObservedJSONKeys(accountKey, endpoint, keys, updatedPlanName) = patch {
                    var providerAccounts = observedAccounts[provider.rawValue] ?? [:]
                    var account = providerAccounts[accountKey] ?? ObservedAccountSchema()
                    let dropSet = Set(keys)
                    let updated = (account.endpoints[endpoint] ?? []).filter { !dropSet.contains($0) }
                    account.endpoints[endpoint] = updated
                    account.lastPlanName = updatedPlanName
                    providerAccounts[accountKey] = account
                    observedAccounts[provider.rawValue] = providerAccounts
                    for key in keys {
                        missingStreaks.removeValue(forKey: Self.streakKey(provider, accountKey, endpoint, key))
                    }
                    continue
                }
                let endpoint = Self.endpoint(for: patch)
                var endpointOverride = providerOverride.endpoints[endpoint] ?? EndpointSchemaOverride()
                Self.apply(patch, to: &endpointOverride)
                providerOverride.endpoints[endpoint] = endpointOverride
                hasOverrideChange = true
            }
            if hasOverrideChange {
                providerOverride.updatedAt = Date()
                overrides[provider.rawValue] = providerOverride
            }
            persistLocked()
        }
        observer?()
    }

    func resetOverrides(for provider: ProviderID? = nil) {
        lock.withLock {
            if let provider {
                overrides.removeValue(forKey: provider.rawValue)
                observedAccounts.removeValue(forKey: provider.rawValue)
                let prefix = "\(provider.rawValue)|"
                missingStreaks = missingStreaks.filter { !$0.key.hasPrefix(prefix) }
            } else {
                overrides.removeAll()
                observedAccounts.removeAll()
                missingStreaks.removeAll()
            }
            persistLocked()
        }
        observer?()
    }

    func userOverride(for provider: ProviderID) -> ProviderSchemaOverride? {
        lock.withLock {
            overrides[provider.rawValue]
        }
    }

    private static func streakKey(
        _ provider: ProviderID,
        _ accountKey: String,
        _ endpoint: String,
        _ key: String
    ) -> String {
        "\(provider.rawValue)|\(accountKey)|\(endpoint)|\(key)"
    }

    private static func endpoint(for patch: SchemaChangePatch) -> String {
        switch patch {
        case let .addJSONKeys(endpoint, _),
             let .addNullOnlyJSONKeys(endpoint, _),
             let .allowPopulatedJSONKeys(endpoint, _),
             let .relaxRequiredJSONKeys(endpoint, _),
             let .dropObservedJSONKeys(_, endpoint, _, _),
             let .addProtobufTags(endpoint, _),
             let .relaxRequiredProtobufTags(endpoint, _),
             let .addEnumValue(endpoint, _, _),
             let .acknowledgeNotice(endpoint, _):
            endpoint
        }
    }

    private static func apply(_ patch: SchemaChangePatch, to target: inout EndpointSchemaOverride) {
        switch patch {
        case let .addJSONKeys(_, keys):
            target.addedJSONKeys = mergeUnique(target.addedJSONKeys, with: keys)
        case let .addNullOnlyJSONKeys(_, keys):
            target.addedJSONKeys = mergeUnique(target.addedJSONKeys, with: keys)
            target.addedNullOnlyJSONKeys = mergeUnique(target.addedNullOnlyJSONKeys, with: keys)
        case let .allowPopulatedJSONKeys(_, keys):
            target.allowedPopulatedJSONKeys = mergeUnique(target.allowedPopulatedJSONKeys, with: keys)
            let allowedSet = Set(keys)
            target.addedNullOnlyJSONKeys.removeAll { allowedSet.contains($0) }
        case let .relaxRequiredJSONKeys(_, keys):
            target.relaxedRequiredJSONKeys = mergeUnique(target.relaxedRequiredJSONKeys, with: keys)
        case .dropObservedJSONKeys:
            break
        case let .addProtobufTags(_, tags):
            target.addedProtobufTags = mergeUnique(target.addedProtobufTags, with: tags)
        case let .relaxRequiredProtobufTags(_, tags):
            target.relaxedRequiredProtobufTags = mergeUnique(target.relaxedRequiredProtobufTags, with: tags)
        case let .addEnumValue(_, field, value):
            target.addedEnums[field] = mergeUnique(target.addedEnums[field] ?? [], with: [value])
        case let .acknowledgeNotice(_, signature):
            target.acknowledgedNotices = mergeUnique(target.acknowledgedNotices, with: [signature])
        }
    }

    private static func mergeUnique<T: Hashable & Comparable>(_ existing: [T], with additions: [T]) -> [T] {
        var seen = Set(existing)
        var result = existing
        for item in additions where seen.insert(item).inserted {
            result.append(item)
        }
        return result.sorted()
    }

    private func persistLocked() {
        guard let fileURL else { return }
        do {
            let directory = fileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let cleanedOverrides = overrides.filter { _, value in
                value.endpoints.values.contains { !$0.isEmpty }
            }
            let cleanedObserved = observedAccounts.compactMapValues { accounts -> [String: ObservedAccountSchema]? in
                let nonEmpty = accounts.filter { !$0.value.isEmpty }
                return nonEmpty.isEmpty ? nil : nonEmpty
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let document = PersistedConfirmedSchemasDocument(
                schemaVersion: 1,
                providers: cleanedOverrides,
                observedAccounts: cleanedObserved.isEmpty ? nil : cleanedObserved
            )
            let data = try encoder.encode(document)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            // Persistence failure should not crash the UI or polling loop.
        }
    }

    private static func load(from fileURL: URL?) -> (
        providers: [String: ProviderSchemaOverride],
        observedAccounts: [String: [String: ObservedAccountSchema]]
    ) {
        guard let fileURL,
              FileManager.default.fileExists(atPath: fileURL.path),
              let data = try? Data(contentsOf: fileURL) else {
            return ([:], [:])
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let document = try? decoder.decode(PersistedConfirmedSchemasDocument.self, from: data) {
            return (document.providers, document.observedAccounts ?? [:])
        }
        return ([:], [:])
    }
}
