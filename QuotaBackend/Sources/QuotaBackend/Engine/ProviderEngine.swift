import Foundation
import os.log

private let engineLog = Logger(subsystem: "com.aiusage.desktop", category: "ProviderEngine")

// MARK: - Provider Engine
// Orchestrates concurrent fetching of all providers and normalization.
// Supports multi-account providers that return results for each account in parallel.

public actor ProviderEngine {
    static let timeoutSeconds: Double = 15
    static let codexCostTimeoutSeconds: Double = 300
    // Droid 抓取需要按序探测多个域名（必要时还要 WorkOS 刷新后重试一轮），单个 15s 预算
    // 经常不够用、被整体超时打断后表现为「不可用」。给它一个更宽裕但仍有上限的预算，
    // 正常情况首个请求即返回、远用不到这个上限，只在网络退化时作为兜底天花板。
    static let droidTimeoutSeconds: Double = 45
    // OpenCode 首次全量导入要复制整库并扫描全部 message 行，大库时 15s 不够；
    // 之后的窗口扫描通常毫秒级，远用不到这个上限。
    static let openCodeTimeoutSeconds: Double = 60

    private struct AutomaticFlightKey: Hashable, Sendable {
        let providerId: String
        let excludedNativeKeys: Set<String>
    }

    private struct CredentialFlightKey: Hashable, Sendable {
        let key: String
        let version: Int
        let localOnly: Bool
    }

    private struct NativeCodexFlightOutcome: Sendable {
        let result: ProviderResult?
        let provenance: CredentialWriteRecorder.DecisiveProvenance?
    }

    private struct AntigravityTrickleRecord: Sendable {
        var lastCheckedAt: Date
        var backoffUntil: Date?
        var isTerminalStop: Bool = false
        var version: Int
    }

    private struct CodexBackoffRecord: Sendable {
        var backoffUntil: Date?
        var isTerminalStop: Bool = false
        var result: ProviderResult
        var version: Int
        var credentialTokenFingerprint: String? = nil
        var consumedPath: String? = nil
        var consumedTokenFingerprint: String? = nil
        var suppressCacheProjection: Bool = false
    }

    private static let antigravityAccountCooldownSeconds: TimeInterval = 15 * 60
    private static let antigravityRemoteMinSpacingSeconds: TimeInterval = 3 * 60
    private static let antigravityErrorBackoffSeconds: TimeInterval = 30 * 60
    private static let codexErrorBackoffSeconds: TimeInterval = 30 * 60
    private static let antigravityPermanentStopCodes: Set<String> = [
        "tos_violation", "account_disabled", "unsupported_client"
    ]
    private static let codexPermanentStopCodes: Set<String> = [
        "tos_violation", "account_disabled"
    ]
    private static let codexBackoffCodes: Set<String> = [
        "forbidden", "rate_limited"
    ]

    private static let terminalErrorCodes: Set<String> = [
        "tos_violation", "unsupported_client", "account_disabled", "forbidden", "rate_limited", "invalid_proxy", "local_only_unavailable", "auth_persist_failed"
    ]

    private var credentialFlights: [CredentialFlightKey: SingleFlight<ProviderResult>] = [:]
    private var nativeCodexFlights: [String: SingleFlight<NativeCodexFlightOutcome>] = [:]
    private var nativeCodexLaneTails: [String: Task<NativeCodexFlightOutcome, Never>] = [:]
    private var credentialLaneTails: [String: Task<ProviderResult, Never>] = [:]
    private var recentCredentials: [String: (Date, ProviderResult, Int)] = [:]
    private var lastCredentialResults: [String: (ProviderResult, Int)] = [:]
    private var lastNativeCodexResults: [String: ProviderResult] = [:]
    private var antigravityTrickleByKey: [String: AntigravityTrickleRecord] = [:]
    private var codexBackoffByKey: [String: CodexBackoffRecord] = [:]
    private var codexNativeBackoffByKey: [String: CodexBackoffRecord] = [:]
    private var codexBurnedRefreshChainsByKey: [String: Set<CredentialWriteRecorder.BurnedRefreshChain>] = [:]
    private var codexNativeBurnedRefreshChainsByKey: [String: Set<CredentialWriteRecorder.BurnedRefreshChain>] = [:]
    private var lastAntigravityRemoteCheckAt: Date?
    private var antigravityRemoteSlotInFlight = false
    private var cachedProviders: [String: (Date, [ProviderResult])] = [:]
    private var dashboardTasks: [String: Task<Void, Never>] = [:]
    private var didHydratePersistedSnapshots = false
    private var excludedCredentialIDs: Set<String> = []
    private var excludedCodexNativeKeys: Set<String> = []

    private static let cacheOnlyDashboardProviders: Set<String> = ["antigravity", "codex"]

    private let credentialStore: AccountCredentialStore
    private let providersOverride: [any ProviderFetcher]?
    private let snapshotStore: QuotaSnapshotStore?
    private let nowProvider: @Sendable () -> Date

    public init(
        credentialStore: AccountCredentialStore = .shared,
        providersOverride: [any ProviderFetcher]? = nil,
        homeDirectory: String? = nil,
        snapshotStore: QuotaSnapshotStore? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.credentialStore = credentialStore
        self.providersOverride = providersOverride
        if let snapshotStore {
            self.snapshotStore = snapshotStore
        } else if let homeDirectory {
            self.snapshotStore = QuotaSnapshotStore.store(homeDirectory: homeDirectory)
        } else if let inferredHome = providersOverride?.compactMap({
            ($0 as? AntigravityProvider)?.homeDirectory ?? ($0 as? CodexProvider)?.homeDirectory
        }).first {
            self.snapshotStore = QuotaSnapshotStore.store(homeDirectory: inferredHome)
        } else if credentialStore === AccountCredentialStore.shared && providersOverride == nil {
            self.snapshotStore = QuotaSnapshotStore.defaultStore
        } else {
            self.snapshotStore = nil
        }
        self.nowProvider = now
    }

    public func setExcludedAccounts(credentialIDs: Set<String>, codexNativeKeys: Set<String> = []) {
        let normalizedCredentialIDs = Set(
            credentialIDs
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        )
        let normalizedCodexKeys = Set(
            codexNativeKeys
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        )
        excludedCredentialIDs = normalizedCredentialIDs
        excludedCodexNativeKeys = normalizedCodexKeys

        for (providerId, entry) in cachedProviders {
            let filtered = entry.1.filter { result in
                if let credId = extractCredentialId(from: result.id)?.lowercased(),
                   normalizedCredentialIDs.contains(credId) {
                    return false
                }
                if providerId == "codex",
                   let nativeKey = codexIdentity(for: result).nativeKey?.lowercased(),
                   normalizedCodexKeys.contains(nativeKey) {
                    return false
                }
                return true
            }
            if filtered.isEmpty {
                cachedProviders.removeValue(forKey: providerId)
            } else {
                cachedProviders[providerId] = (entry.0, filtered)
            }
        }

        if !normalizedCodexKeys.isEmpty {
            lastNativeCodexResults = lastNativeCodexResults.filter { key, _ in
                !normalizedCodexKeys.contains(key.lowercased())
            }
        }
    }

    private func isCredentialExcluded(_ credential: AccountCredential) -> Bool {
        if excludedCredentialIDs.contains(credential.id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) {
            return true
        }
        if credential.providerId.lowercased() == "codex",
           let nativeKey = CodexAccountIdentity(credential: credential).nativeKey?.lowercased(),
           excludedCodexNativeKeys.contains(nativeKey) {
            return true
        }
        return false
    }

    private func isCodexNativeKeyExcluded(_ nativeKey: String?) -> Bool {
        guard let nativeKey = nativeKey?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !nativeKey.isEmpty else {
            return false
        }
        return excludedCodexNativeKeys.contains(nativeKey)
    }

    public func hydratePersistedSnapshotsIfNeeded() {
        guard !didHydratePersistedSnapshots, let snapshotStore else { return }
        didHydratePersistedSnapshots = true

        let doc = snapshotStore.loadDocument()
        guard !doc.snapshots.isEmpty else { return }

        for providerId in QuotaSnapshotStore.supportedProviders {
            let allCreds = credentialStore.loadCredentials(for: providerId)
            let creds = allCreds.filter { !isCredentialExcluded($0) }
            var hydratedResults: [ProviderResult] = []
            var hydratedTimestamps: [Date] = []

            for cred in creds {
                let key = "\(providerId):\(cred.id)"
                let version = credentialVersion(for: cred)
                if let provider = resolvedProvider(for: providerId),
                   let suspension = localSuspensionFailure(provider: provider, credential: cred) {
                    lastCredentialResults[key] = (suspension, version)
                    hydratedResults.append(suspension)
                    continue
                }
                if lastCredentialResults[key] == nil,
                   let snap = QuotaSnapshotStore.matchingSnapshot(in: doc, for: cred) {
                    var hydrated = snap.toProviderResult(credentialIdOverride: cred.id)
                    var summary = hydrated.summary
                    summary?.sourceFilePath = credentialSourceFilePath(for: cred)
                    hydrated.summary = summary
                    lastCredentialResults[key] = (hydrated, version)
                    hydratedResults.append(hydrated)
                    if let fetchedAt = summary?.fetchedAt.flatMap(SharedFormatters.parseISO8601) {
                        hydratedTimestamps.append(fetchedAt)
                    }
                }
            }

            if providerId == "codex" {
                let codexHome = resolvedProvider(for: "codex").map { codexHomeDirectory(for: $0) }
                    ?? FileManager.default.homeDirectoryForCurrentUser.path
                if let activeIdentity = CodexQuotaPollingPolicy.activeNativeIdentity(homeDirectory: codexHome),
                   let accountId = activeIdentity.accountId,
                   let userId = activeIdentity.userId,
                   let nativeKey = activeIdentity.nativeKey,
                   !isCodexNativeKeyExcluded(nativeKey),
                   lastNativeCodexResults[nativeKey] == nil,
                   let nativeSnap = doc.snapshots[QuotaSnapshotIdentity.codexNative(accountId: accountId, userId: userId).storageKey] {
                    let nativeResult = nativeSnap.toProviderResult(credentialIdOverride: nil)
                    lastNativeCodexResults[nativeKey] = nativeResult
                    let vaultCoversNative = allCreds.contains {
                        CodexQuotaPollingPolicy.credentialMatchesActiveIdentity($0, activeIdentity: activeIdentity)
                    }
                    if !vaultCoversNative {
                        hydratedResults.append(nativeResult)
                        if let fetchedAt = nativeResult.summary?.fetchedAt.flatMap(SharedFormatters.parseISO8601) {
                            hydratedTimestamps.append(fetchedAt)
                        }
                    }
                }
            }

            if cachedProviders[providerId] == nil && !hydratedResults.isEmpty {
                cachedProviders[providerId] = (hydratedTimestamps.max() ?? nowProvider(), hydratedResults)
            }
        }
    }

    public func persistAuthenticatedSnapshot(providerId: String, usage: ProviderUsage, credential: AccountCredential) {
        guard (usage.extra["snapshotState"]?.value as? String) != "pending" else { return }
        guard QuotaSnapshotStore.supportedProviders.contains(providerId.lowercased()),
              let provider = resolvedProvider(for: providerId) else { return }
        let uniqueId = "\(providerId):cred:\(credential.id)"
        var normalizedUsage = usage
        if normalizedUsage.usageAccountId?.nilIfBlank == nil {
            normalizedUsage.usageAccountId = resolveAccountIdFromCredential(credential) ?? credential.accountLabel ?? credential.id
        }
        var summary = UsageNormalizer.normalize(provider: provider, usage: normalizedUsage)
        summary.id = uniqueId
        summary.providerId = providerId
        summary.accountId = normalizedUsage.usageAccountId
        summary.accountLabel = summary.accountLabel ?? normalizedUsage.accountEmail ?? credential.accountLabel
        summary.sourceFilePath = credentialSourceFilePath(for: credential)
        let result = ProviderResult(
            id: uniqueId,
            providerId: providerId,
            accountId: summary.accountId,
            ok: true,
            usage: normalizedUsage,
            summary: summary
        )
        let key = "\(providerId):\(credential.id)"
        let version = credentialVersion(for: credential)
        lastCredentialResults[key] = (result, version)
        recordCachedCredentialProjection(providerId: providerId, result: result)
        _ = snapshotStore?.save(result: result, credential: credential)
    }

    public func purgePersistedSnapshots(
        providerId: String,
        storageKeys: Set<String> = [],
        credentialIds: Set<String> = [],
        accountIds: Set<String> = [],
        emails: Set<String> = []
    ) {
        let normalizedProvider = providerId.lowercased()
        let normalizedEmails = Set(emails.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty })
        let hasSpecificIdentity = !storageKeys.isEmpty || !credentialIds.isEmpty

        for credId in credentialIds {
            let key = "\(providerId):\(credId)"
            recentCredentials.removeValue(forKey: key)
            lastCredentialResults.removeValue(forKey: key)
            if normalizedProvider == "antigravity" {
                antigravityTrickleByKey.removeValue(forKey: key)
            } else if normalizedProvider == "codex" {
                codexBackoffByKey.removeValue(forKey: key)
                codexBurnedRefreshChainsByKey.removeValue(forKey: key)
            }
        }

        if let existing = cachedProviders[providerId] {
            let filtered = existing.1.filter { result in
                if let credId = extractCredentialId(from: result.id), credentialIds.contains(credId) {
                    return false
                }
                if storageKeys.contains(QuotaSnapshotStore.identity(from: result).storageKey) {
                    return false
                }
                if !hasSpecificIdentity {
                    if let acct = result.resultAccountId ?? result.summary?.accountId, accountIds.contains(acct) {
                        return false
                    }
                    if let label = result.summary?.accountLabel?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                       normalizedEmails.contains(label) {
                        return false
                    }
                }
                return true
            }
            if filtered.isEmpty {
                cachedProviders.removeValue(forKey: providerId)
            } else {
                cachedProviders[providerId] = (existing.0, filtered)
            }
        }

        if normalizedProvider == "codex" {
            let shouldKeepNativeResult: (ProviderResult) -> Bool = { result in
                if storageKeys.contains(QuotaSnapshotStore.identity(from: result).storageKey) {
                    return false
                }
                if !hasSpecificIdentity {
                    if let acct = result.resultAccountId ?? result.summary?.accountId, accountIds.contains(acct) {
                        return false
                    }
                    if let label = result.summary?.accountLabel?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                       normalizedEmails.contains(label) {
                        return false
                    }
                }
                return true
            }
            let purgedNativeKeys = Set(
                codexNativeBackoffByKey.compactMap { shouldKeepNativeResult($0.value.result) ? nil : $0.key }
                + lastNativeCodexResults.compactMap { shouldKeepNativeResult($0.value) ? nil : $0.key }
            )
            codexNativeBackoffByKey = codexNativeBackoffByKey.filter { _, record in
                shouldKeepNativeResult(record.result)
            }
            lastNativeCodexResults = lastNativeCodexResults.filter { _, result in
                shouldKeepNativeResult(result)
            }
            for purgedKey in purgedNativeKeys {
                codexNativeBurnedRefreshChainsByKey.removeValue(forKey: purgedKey)
                nativeCodexLaneTails.removeValue(forKey: purgedKey)
            }
        }

        snapshotStore?.removeSnapshots(
            providerId: providerId,
            storageKeys: storageKeys,
            credentialIds: credentialIds,
            accountIds: hasSpecificIdentity ? [] : accountIds,
            emails: hasSpecificIdentity ? [] : normalizedEmails
        )
    }

    private func resolvedProviders(for ids: [String]? = nil) -> [any ProviderFetcher] {
        if let providersOverride {
            guard let ids else { return providersOverride }
            let wanted = Set(ids)
            return providersOverride.filter { wanted.contains($0.id) }
        }
        return ids.map { ProviderRegistry.providers(for: $0) } ?? ProviderRegistry.allProviders()
    }

    private func resolvedProvider(for id: String) -> (any ProviderFetcher)? {
        if let providersOverride {
            return providersOverride.first { $0.id == id }
        }
        return ProviderRegistry.provider(for: id)
    }

    /// HTTP reads never wait behind a multi-account poll. Cold reads remain
    /// projection-only by default and return terminal `unavailable` on miss
    /// (zero upstream HTTP / OAuth calls).
    public func cachedDashboard(ids: [String]? = nil, spawnBackgroundRefresh: Bool = false) -> DashboardSnapshot {
        hydratePersistedSnapshotsIfNeeded()
        let providers = resolvedProviders(for: ids)
        var results: [ProviderResult] = []
        var timestamps: [Date] = []
        for provider in providers {
            if Self.cacheOnlyDashboardProviders.contains(provider.id) {
                let projected = cachedProjectionResults(for: provider)
                if !projected.isEmpty {
                    results += projected
                    if let cachedDate = cachedProviders[provider.id]?.0 {
                        timestamps.append(cachedDate)
                    }
                } else {
                    let error = ProviderError("unavailable", "No cached quota snapshot available yet.")
                    results.append(ProviderResult(
                        id: provider.id,
                        providerId: provider.id,
                        ok: false,
                        summary: UsageNormalizer.errorSummary(provider: provider, error: error),
                        error: error.localizedDescription
                    ))
                }
                continue
            }

            let cached = cachedProviders[provider.id]
            if spawnBackgroundRefresh,
               cached == nil || nowProvider().timeIntervalSince(cached!.0) >= 90 {
                if dashboardTasks[provider.id] == nil {
                    dashboardTasks[provider.id] = Task {
                        let fetched = await self.fetchAllResults(
                            for: provider,
                            useRecentResults: true,
                            backgroundAutomatic: true,
                            limitAntigravityPool: true,
                            enforceCodexActiveOnly: true
                        )
                        self.cachedProviders[provider.id] = (self.nowProvider(), fetched)
                        self.dashboardTasks[provider.id] = nil
                    }
                }
            }
            if let cached {
                results += cached.1
                timestamps.append(cached.0)
            } else if spawnBackgroundRefresh {
                let error = ProviderError("refresh_pending", "Initial quota refresh is in progress. Read the dashboard again shortly.")
                results.append(ProviderResult(id: provider.id, providerId: provider.id, ok: false,
                    summary: UsageNormalizer.errorSummary(provider: provider, error: error), error: error.localizedDescription))
            } else {
                let error = ProviderError("unavailable", "No cached quota snapshot available yet.")
                results.append(ProviderResult(id: provider.id, providerId: provider.id, ok: false,
                    summary: UsageNormalizer.errorSummary(provider: provider, error: error), error: error.localizedDescription))
            }
        }
        let date = timestamps.min() ?? nowProvider()
        let generated = SharedFormatters.iso8601String(from: date)
        return DashboardSnapshot(generatedAt: generated,
            overview: UsageNormalizer.createDashboardOverview(summaries: results.compactMap(\.summary), generatedAt: generated), providers: results)
    }

    private func cachedProjectionResults(for provider: any ProviderFetcher) -> [ProviderResult] {
        let currentCredentials = (provider as? CredentialAcceptingProvider).map { cp in
            credentialStore.loadCredentials(for: provider.id)
                .filter { cp.supportedAuthMethods.contains($0.authMethod) && !isCredentialExcluded($0) }
        } ?? []

        var projectedById: [String: ProviderResult] = [:]
        var orderedIds: [String] = []

        if let cached = cachedProviders[provider.id]?.1 {
            let validCredentialIDs = Set(currentCredentials.map(\.id))
            for entry in cached {
                if let credId = extractCredentialId(from: entry.id), !validCredentialIDs.contains(credId) {
                    continue
                }
                if provider.id == "codex",
                   isCodexNativeKeyExcluded(codexIdentity(for: entry).nativeKey) {
                    continue
                }
                projectedById[entry.id] = entry
                orderedIds.append(entry.id)
            }
        }

        let codexHome = provider.id == "codex" ? codexHomeDirectory(for: provider) : nil
        for credential in currentCredentials {
            let key = "\(provider.id):\(credential.id)"
            let version = credentialVersion(for: credential)
            if let suspension = localSuspensionFailure(provider: provider, credential: credential) {
                if projectedById[suspension.id] == nil { orderedIds.append(suspension.id) }
                projectedById[suspension.id] = suspension
            } else if provider.id == "codex",
                      let stop = codexBackoffShortCircuit(
                          provider: provider,
                          key: key,
                          identityKey: resolvedCodexNativeKey(for: credential),
                          credential: credential,
                          version: version,
                          respectCodexBackoff: false,
                          codexHomeDirectory: codexHome,
                          terminalOnly: true
                      ) {
                if projectedById[stop.id] == nil { orderedIds.append(stop.id) }
                projectedById[stop.id] = stop
            } else if let preserved = preservedCredentialResult(key: key, version: version, useRecentResults: true) {
                if projectedById[preserved.id] == nil { orderedIds.append(preserved.id) }
                projectedById[preserved.id] = preserved
            }
        }

        if provider.id == "codex", let codexHome {
            let allCodexCredentials = credentialStore.loadCredentials(for: "codex")
            if let activeIdentity = CodexQuotaPollingPolicy.activeNativeIdentity(homeDirectory: codexHome),
               let activeKey = activeIdentity.nativeKey,
               !isCodexNativeKeyExcluded(activeKey),
               !allCodexCredentials.contains(where: {
                   CodexQuotaPollingPolicy.credentialMatchesActiveIdentity($0, activeIdentity: activeIdentity) && isCredentialExcluded($0)
               }) {
                let nativePath = CodexQuotaPollingPolicy.nativeAuthFileURL(homeDirectory: codexHome).path
                if let persistedStop = persistedNativeCodexCacheProjectionStop(
                    provider: provider,
                    codexHome: codexHome,
                    nativePath: nativePath,
                    activeKey: activeKey
                ), !orderedIds.contains(where: { codexResultsShareIdentity(projectedById[$0]!, persistedStop) }) {
                    projectedById[persistedStop.id] = persistedStop
                    orderedIds.append(persistedStop.id)
                } else if let nativeResult = lastNativeCodexResults[activeKey],
                          !orderedIds.contains(where: { codexResultsShareIdentity(projectedById[$0]!, nativeResult) }) {
                    projectedById[nativeResult.id] = nativeResult
                    orderedIds.append(nativeResult.id)
                }
            }
        }

        return orderedIds.compactMap { projectedById[$0] }
    }

    private func recordCachedProjection(providerId: String, results: [ProviderResult]) {
        guard Self.cacheOnlyDashboardProviders.contains(providerId) else { return }
        if results.isEmpty {
            cachedProviders.removeValue(forKey: providerId)
        } else {
            cachedProviders[providerId] = (nowProvider(), results)
        }
    }

    private func recordCachedCredentialProjection(providerId: String, result: ProviderResult) {
        guard Self.cacheOnlyDashboardProviders.contains(providerId) else { return }
        var existing = cachedProviders[providerId]?.1 ?? []
        if let idx = existing.firstIndex(where: { $0.id == result.id }) {
            existing[idx] = result
        } else {
            existing.append(result)
        }
        cachedProviders[providerId] = (nowProvider(), existing)
    }

    // MARK: - Fetch All

    public func fetchAll(
        ids: [String]? = nil,
        useRecentResults: Bool = false,
        backgroundAutomatic: Bool = false,
        forceAntigravityLocalOnly: Bool = false
    ) async -> DashboardSnapshot {
        let providers = resolvedProviders(for: ids)
        let generatedAt = SharedFormatters.iso8601String(from: nowProvider())

        let results: [ProviderResult] = await withTaskGroup(of: [ProviderResult].self) { group in
            for provider in providers {
                group.addTask {
                    await self.fetchAllResults(
                        for: provider,
                        useRecentResults: useRecentResults,
                        backgroundAutomatic: backgroundAutomatic,
                        limitAntigravityPool: true,
                        enforceCodexActiveOnly: true,
                        forceAntigravityLocalOnly: forceAntigravityLocalOnly
                    )
                }
            }
            var collected: [ProviderResult] = []
            for await batch in group {
                collected.append(contentsOf: batch)
            }
            // Restore original ordering: group by providerId, maintain order within groups
            let providerOrder = providers.map(\.id)
            return collected.sorted { lhs, rhs in
                let lhsIdx = providerOrder.firstIndex(of: lhs.providerId) ?? Int.max
                let rhsIdx = providerOrder.firstIndex(of: rhs.providerId) ?? Int.max
                if lhsIdx != rhsIdx { return lhsIdx < rhsIdx }
                return lhs.id < rhs.id
            }
        }

        let summaries = results.compactMap { $0.summary }
        let overview = UsageNormalizer.createDashboardOverview(summaries: summaries, generatedAt: generatedAt)

        return DashboardSnapshot(generatedAt: generatedAt, overview: overview, providers: results)
    }

    // MARK: - Fetch Single

    public func cachedSingle(id: String) -> ProviderResult? {
        guard let provider = resolvedProvider(for: id) else { return nil }
        hydratePersistedSnapshotsIfNeeded()
        if id == "codex" {
            return cachedCodexActiveResult(for: provider)
        }
        if Self.cacheOnlyDashboardProviders.contains(id) {
            if let projected = cachedProjectionResults(for: provider).first {
                return projected
            }
            let error = ProviderError("unavailable", "No cached quota snapshot available yet.")
            return ProviderResult(
                id: "\(id):auto:default",
                providerId: id,
                ok: false,
                summary: UsageNormalizer.errorSummary(provider: provider, error: error),
                error: error.localizedDescription
            )
        }
        if let cached = cachedProviders[id]?.1.first {
            return cached
        }
        let error = ProviderError("unavailable", "No cached quota snapshot available yet.")
        return ProviderResult(
            id: "\(id):auto:default",
            providerId: id,
            ok: false,
            summary: UsageNormalizer.errorSummary(provider: provider, error: error),
            error: error.localizedDescription
        )
    }

    public func fetchSingle(id: String) async -> ProviderResult? {
        guard let provider = resolvedProvider(for: id) else { return nil }
        if id == "codex" {
            return cachedCodexActiveResult(for: provider)
        }
        return await fetchOne(provider: provider)
    }

    private func cachedCodexActiveResult(for provider: any ProviderFetcher) -> ProviderResult {
        hydratePersistedSnapshotsIfNeeded()
        let codexHome = codexHomeDirectory(for: provider)
        if let activeIdentity = CodexQuotaPollingPolicy.activeNativeIdentity(homeDirectory: codexHome),
           let activeKey = activeIdentity.nativeKey,
           !isCodexNativeKeyExcluded(activeKey) {
            let credentials = credentialStore.loadCredentials(for: "codex")
            let matchingAll = credentials.filter { CodexQuotaPollingPolicy.credentialMatchesActiveIdentity($0, activeIdentity: activeIdentity) }
            if !matchingAll.contains(where: { isCredentialExcluded($0) }) {
                for credential in matchingAll where !isCredentialExcluded(credential) {
                    let key = "codex:\(credential.id)"
                    let version = credentialVersion(for: credential)
                    if let stop = codexBackoffShortCircuit(
                        provider: provider,
                        key: key,
                        identityKey: activeKey,
                        credential: credential,
                        version: version,
                        respectCodexBackoff: false,
                        codexHomeDirectory: codexHome,
                        terminalOnly: true
                    ) {
                        return stop
                    }
                    if let preserved = preservedCredentialResult(key: key, version: version, useRecentResults: true) {
                        return preserved
                    }
                }
                let nativePath = CodexQuotaPollingPolicy.nativeAuthFileURL(homeDirectory: codexHome).path
                if let persistedStop = persistedNativeCodexCacheProjectionStop(
                    provider: provider,
                    codexHome: codexHome,
                    nativePath: nativePath,
                    activeKey: activeKey
                ) {
                    return persistedStop
                }
                if let nativeResult = lastNativeCodexResults[activeKey] {
                    return nativeResult
                }
                if let cached = cachedProviders["codex"]?.1.first(where: {
                    codexIdentity(for: $0).nativeKey == activeKey
                }) {
                    return cached
                }
            }
        }
        let error = ProviderError("unavailable", "No cached Codex snapshot available for the active account.")
        return ProviderResult(
            id: "codex:auto:default",
            providerId: "codex",
            ok: false,
            summary: UsageNormalizer.errorSummary(provider: provider, error: error),
            error: error.localizedDescription
        )
    }

    // MARK: - Fetch Single Account (for multi-account providers)

    public func fetchMultiAccountProvider(id: String) async -> [ProviderResult]? {
        guard let provider = resolvedProvider(for: id) else { return nil }
        return await fetchAllResults(
            for: provider,
            limitAntigravityPool: true,
            enforceCodexActiveOnly: true
        )
    }

    // MARK: - Fetch For Specific Credential

    private func isCredentialEligibleForDispatch(providerId: String, credential: AccountCredential) -> Bool {
        !isCredentialExcluded(credential)
            && credentialStore.loadCredential(providerId: providerId, credentialId: credential.id) != nil
    }

    public func fetchForCredential(providerId: String, credentialId: String) async -> ProviderResult? {
        guard let provider = resolvedProvider(for: providerId),
              let credentialProvider = provider as? any CredentialAcceptingProvider,
              let credential = credentialStore.loadCredential(
                providerId: providerId,
                credentialId: credentialId
              ),
              isCredentialEligibleForDispatch(providerId: providerId, credential: credential) else { return nil }
        if providerId == "antigravity" {
            let result = await fetchWithCredential(
                provider: provider,
                credentialProvider: credentialProvider,
                credential: credential,
                localOnly: true
            )
            let stillRegistered = isCredentialEligibleForDispatch(providerId: providerId, credential: credential)
            guard stillRegistered, result.summary?.errorCode != "account_paused" else {
                return nil
            }
            if result.summary?.errorCode == "local_only_unavailable" {
                let key = "\(providerId):\(credential.id)"
                let version = credentialVersion(for: credential)
                return preservedCredentialResult(
                    providerId: providerId,
                    credential: credential,
                    key: key,
                    version: version,
                    useRecentResults: true
                )
            }
            if result.ok || Self.antigravityPermanentStopCodes.contains(result.summary?.errorCode ?? "") {
                recordCachedCredentialProjection(providerId: providerId, result: result)
            }
            return result
        }
        let result = await fetchWithCredential(provider: provider, credentialProvider: credentialProvider, credential: credential)
        let stillRegistered = isCredentialEligibleForDispatch(providerId: providerId, credential: credential)
        guard stillRegistered, result.summary?.errorCode != "account_paused" else {
            return nil
        }
        if result.ok || Self.antigravityPermanentStopCodes.contains(result.summary?.errorCode ?? "") {
            recordCachedCredentialProjection(providerId: providerId, result: result)
        }
        return result
    }

    // MARK: - Internal: Single Account Fetch

    func fetchAllResults(
        for provider: any ProviderFetcher,
        useRecentResults: Bool = false,
        backgroundAutomatic: Bool = false,
        limitAntigravityPool: Bool = false,
        enforceCodexActiveOnly: Bool = false,
        forceAntigravityLocalOnly: Bool = false
    ) async -> [ProviderResult] {
        hydratePersistedSnapshotsIfNeeded()
        let isMultiAccount = provider is MultiAccountProviderFetcher
        let isCodexActiveOnly = provider.id == "codex" && (backgroundAutomatic || enforceCodexActiveOnly)
        let hasAnySupportedCredentials: Bool
        if let credentialProvider = provider as? CredentialAcceptingProvider {
            let creds = credentialStore.loadCredentials(for: provider.id)
            hasAnySupportedCredentials = creds.contains { credentialProvider.supportedAuthMethods.contains($0.authMethod) }
        } else {
            hasAnySupportedCredentials = false
        }

        if hasAnySupportedCredentials && !isMultiAccount {
            let results = await fetchCredentialBackedResults(
                for: provider,
                useRecentResults: useRecentResults,
                backgroundAutomatic: backgroundAutomatic,
                limitAntigravityPool: limitAntigravityPool,
                enforceCodexActiveOnly: enforceCodexActiveOnly,
                forceAntigravityLocalOnly: forceAntigravityLocalOnly
            )
            return results
        }

        if hasAnySupportedCredentials && isMultiAccount {
            // Credential fetches must finish before auto-scan. Running both at
            // once lets two Codex OAuth refreshes burn the same refresh_token;
            // the failed branch then keeps stale quota in the UI.
            let resolvedCredentialResults = await fetchCredentialBackedResults(
                for: provider,
                useRecentResults: useRecentResults,
                backgroundAutomatic: backgroundAutomatic,
                limitAntigravityPool: limitAntigravityPool,
                enforceCodexActiveOnly: enforceCodexActiveOnly,
                forceAntigravityLocalOnly: forceAntigravityLocalOnly
            )
            if provider.id == "antigravity", backgroundAutomatic || limitAntigravityPool {
                if !Task.isCancelled {
                    recordCachedProjection(providerId: provider.id, results: resolvedCredentialResults)
                }
                return resolvedCredentialResults
            }
            if isCodexActiveOnly {
                let merged = await mergeCodexActiveOnlyAutomaticIfNeeded(
                    provider: provider,
                    credentialBackedResults: resolvedCredentialResults
                )
                if !Task.isCancelled {
                    recordCachedProjection(providerId: provider.id, results: merged)
                }
                return merged
            }
            let credentialIdentityKeys = Set(
                resolvedCredentialResults.flatMap { identityKeys(for: $0, providerId: provider.id) }
            )
            let excludedNativeKeys = Set(resolvedCredentialResults.filter(\.ok).compactMap { result in
                CodexAccountIdentity(accountId: result.summary?.accountId, userId: result.summary?.workspaceUserId).nativeKey
            }).union(excludedCodexNativeKeys)
            let filteredAutomaticResults = (await fetchAutomaticResults(for: provider, useRecentResults: useRecentResults,
                                                                         excludingNativeKeys: excludedNativeKeys)).filter { result in
                if provider.id == "codex" {
                    return !resolvedCredentialResults.contains {
                        ($0.ok || !result.ok) && codexResultsShareIdentity($0, result)
                    }
                }
                return identityKeys(for: result, providerId: provider.id).isDisjoint(with: credentialIdentityKeys)
            }
            let merged = mergeResults(
                automatic: filteredAutomaticResults,
                credentialBacked: resolvedCredentialResults,
                provider: provider
            )
            return merged.isEmpty ? [await fetchOne(provider: provider)] : merged
        }

        if isCodexActiveOnly {
            let results = await mergeCodexActiveOnlyAutomaticIfNeeded(
                provider: provider,
                credentialBackedResults: []
            )
            if !Task.isCancelled {
                recordCachedProjection(providerId: provider.id, results: results)
            }
            return results
        }

        return await fetchAutomaticResults(
            for: provider,
            useRecentResults: useRecentResults,
            excludingNativeKeys: excludedCodexNativeKeys
        )
    }

    private var automaticFlights: [AutomaticFlightKey: SingleFlight<[ProviderResult]>] = [:]
    private var recentAutomatic: [AutomaticFlightKey: (Date, [ProviderResult])] = [:]
    private func fetchAutomaticResults(for provider: any ProviderFetcher, useRecentResults: Bool = false,
                                       excludingNativeKeys: Set<String> = []) async -> [ProviderResult] {
        if provider.id == "codex" {
            let cacheKey = AutomaticFlightKey(providerId: provider.id, excludedNativeKeys: excludingNativeKeys)
            recentAutomatic = recentAutomatic.filter { Date().timeIntervalSince($0.value.0) < 90 }
            if useRecentResults, let recent = recentAutomatic[cacheKey] { return recent.1 }
            guard !Task.isCancelled else { return [] }
            switch reserveFlight(
                in: &automaticFlights, key: cacheKey,
                work: { await self.fetchMultiAccount(provider: provider as! MultiAccountProviderFetcher, excludingNativeKeys: excludingNativeKeys) },
                onFinish: { finished, results in
                    await self.completeAutomaticFlight(key: cacheKey, excludedNativeKeys: excludingNativeKeys, flight: finished, results: results)
                }
            ) {
            case .completed(let results): return results
            case .wait(let flight, let waiterID): return await flight.wait(waiterID: waiterID) { [] }
            }
        }
        if let multiProvider = provider as? MultiAccountProviderFetcher {
            return await fetchMultiAccount(provider: multiProvider)
        }
        return [await fetchOne(provider: provider)]
    }

    private func completeAutomaticFlight(
        key: AutomaticFlightKey,
        excludedNativeKeys: Set<String>,
        flight: SingleFlight<[ProviderResult]>,
        results: [ProviderResult]
    ) {
        if automaticFlights[key] === flight { automaticFlights[key] = nil }
        recentAutomatic = recentAutomatic.filter { Date().timeIntervalSince($0.value.0) < 90 }
        guard !flight.isCancelledResult else { return }
        let cacheable = !results.isEmpty ? results.allSatisfy(\.ok) : !excludedNativeKeys.isEmpty
        if cacheable { recentAutomatic[key] = (Date(), results) }
    }

    private func fetchOne(provider: any ProviderFetcher) async -> ProviderResult {
        let start = Date()
        do {
            let usage = try await withTimeout(seconds: Self.timeoutSeconds(for: provider)) {
                try await provider.fetchUsage()
            }
            let elapsed = Date().timeIntervalSince(start)
            engineLog.debug("✓ \(provider.id): \(String(format: "%.0f", elapsed * 1000))ms")
            let autoId = "\(provider.id):auto:\(usage.usageAccountId ?? "default")"
            var summary = UsageNormalizer.normalize(provider: provider, usage: usage)
            summary.id = autoId
            return ProviderResult(id: autoId, providerId: provider.id, accountId: usage.usageAccountId, ok: true, usage: usage, summary: summary)
        } catch {
            let elapsed = Date().timeIntervalSince(start)
            let redactedError = SensitiveDataRedactor.redactedDescription(for: error)
            engineLog.warning("✗ \(provider.id): \(String(format: "%.0f", elapsed * 1000))ms - \(redactedError)")
            let autoId = "\(provider.id):auto:default"
            var summary = UsageNormalizer.errorSummary(provider: provider, error: error)
            summary.id = autoId
            return ProviderResult(id: autoId, providerId: provider.id, ok: false, summary: summary, error: redactedError)
        }
    }

    private static func timeoutSeconds(for provider: any ProviderFetcher) -> Double {
        switch provider.id {
        case "codex-cost", "claude": return codexCostTimeoutSeconds
        case "droid": return droidTimeoutSeconds
        case "opencode": return openCodeTimeoutSeconds
        default: return timeoutSeconds
        }
    }

    // MARK: - Internal: Multi-Account Fetch

    private func codexHomeDirectory(for provider: any ProviderFetcher) -> String {
        (provider as? CodexProvider)?.homeDirectory
            ?? FileManager.default.homeDirectoryForCurrentUser.path
    }

    private func antigravityPollingMode(for provider: any ProviderFetcher) -> AntigravityQuotaPollingMode {
        let home = (provider as? AntigravityProvider)?.homeDirectory
            ?? FileManager.default.homeDirectoryForCurrentUser.path
        return AntigravityPoolProtectionSettings.pollingMode(homeDirectory: home)
    }

    private func mergeCodexActiveOnlyAutomaticIfNeeded(
        provider: any ProviderFetcher,
        credentialBackedResults: [ProviderResult]
    ) async -> [ProviderResult] {
        let codexHome = codexHomeDirectory(for: provider)
        guard let activeIdentity = CodexQuotaPollingPolicy.activeNativeIdentity(homeDirectory: codexHome),
              let activeKey = activeIdentity.nativeKey else {
            if credentialBackedResults.isEmpty && credentialStore.loadCredentials(for: provider.id).isEmpty {
                let error = ProviderError("not_logged_in", "No active Codex native account found in ~/.codex/auth.json.")
                return [ProviderResult(
                    id: provider.id,
                    providerId: provider.id,
                    ok: false,
                    summary: UsageNormalizer.errorSummary(provider: provider, error: error),
                    error: error.localizedDescription
                )]
            }
            return credentialBackedResults
        }

        if isCodexNativeKeyExcluded(activeKey) {
            return credentialBackedResults
        }

        let vaultAlreadyCoversActive = credentialStore
            .loadCredentials(for: provider.id)
            .contains { CodexQuotaPollingPolicy.credentialMatchesActiveIdentity($0, activeIdentity: activeIdentity) }
            || credentialBackedResults.contains { codexIdentity(for: $0).nativeKey == activeKey }
        if vaultAlreadyCoversActive {
            return credentialBackedResults
        }

        let nativePath = CodexQuotaPollingPolicy.nativeAuthFileURL(homeDirectory: codexHome).path
        guard let codex = provider as? CodexProvider else {
            return credentialBackedResults
        }

        for _ in 0..<4 {
            guard !Task.isCancelled else { return credentialBackedResults }
            if let existing = nativeCodexFlights[activeKey], existing.isCancelledResult {
                _ = await existing.completionTask.value
                continue
            } else if nativeCodexFlights[activeKey] == nil, let tail = nativeCodexLaneTails[activeKey] {
                _ = await tail.value
                guard !Task.isCancelled else { return credentialBackedResults }
            }
            if nativeCodexFlights[activeKey] == nil,
               credentialFlights.keys.contains(where: { $0.key.hasPrefix("codex:") }),
               let credTail = credentialLaneTails["codex"] {
                _ = await credTail.value
                continue
            }
            guard CodexQuotaPollingPolicy.activeNativeIdentity(homeDirectory: codexHome)?.nativeKey == activeKey,
                  !isCodexNativeKeyExcluded(activeKey),
                  let preData = FileManager.default.contents(atPath: nativePath) else {
                return credentialBackedResults
            }

            let nativeVersion = credentialVersion(credentialPath: nativePath, contents: preData)
            if let record = codexNativeBackoffByKey[activeKey] {
                if matchesCodexBackoff(
                    record,
                    credentialPath: nativePath,
                    version: nativeVersion,
                    identityKey: activeKey,
                    codexHomeDirectory: codexHome
                ) {
                    if record.isTerminalStop {
                        if record.suppressCacheProjection {
                            codexNativeBackoffByKey[activeKey]?.suppressCacheProjection = false
                        }
                        if let guardKey = codexGuardKey(identityKey: activeKey, credentialPath: nativePath) {
                            CodexRefreshGuardStore.clearSuppressCacheProjection(
                                homeDirectory: codexHome,
                                identityKey: guardKey,
                                consumedPath: record.consumedPath,
                                consumedTokenFingerprint: record.consumedTokenFingerprint
                            )
                        }
                        return mergeResults(
                            automatic: [record.result],
                            credentialBacked: credentialBackedResults,
                            provider: provider
                        )
                    }
                    if let until = record.backoffUntil, nowProvider() < until {
                        let fallback = (lastNativeCodexResults[activeKey]?.ok == true ? lastNativeCodexResults[activeKey] : nil) ?? record.result
                        return mergeResults(
                            automatic: [fallback],
                            credentialBacked: credentialBackedResults,
                            provider: provider
                        )
                    }
                } else {
                    codexNativeBackoffByKey.removeValue(forKey: activeKey)
                }
            }

            if nativeCodexFlights[activeKey] == nil,
               let persistedNativeStop = persistedNativeCodexLiveStop(
                provider: provider,
                codexHome: codexHome,
                nativePath: nativePath,
                activeKey: activeKey
            ) {
                return mergeResults(
                    automatic: [persistedNativeStop],
                    credentialBacked: credentialBackedResults,
                    provider: provider
                )
            }

            let nativeWriteRecorder = CredentialWriteRecorder(
                burnedRefreshChains: codexBurnedRefreshChains(
                    key: nil,
                    identityKey: activeKey,
                    credentialPath: nativePath,
                    codexHomeDirectory: codexHome
                )
            )
            let flightAndOutcome: (SingleFlight<NativeCodexFlightOutcome>?, NativeCodexFlightOutcome)
            switch reserveFlight(
                in: &nativeCodexFlights,
                key: activeKey,
                work: {
                    guard !Task.isCancelled else {
                        return NativeCodexFlightOutcome(result: nil, provenance: nil)
                    }
                    guard let fetchResult = await CredentialWriteRecorder.$current.withValue(nativeWriteRecorder, operation: {
                        await codex.fetchNativeActiveAccount(expectedNativeKey: activeKey)
                    }) else {
                        let provenance = nativeWriteRecorder.decisiveProvenance(for: nativePath) ?? .fileBytes(preData)
                        return NativeCodexFlightOutcome(result: nil, provenance: provenance)
                    }
                    let provenance = nativeWriteRecorder.decisiveProvenance(for: nativePath) ?? .fileBytes(preData)
                    guard CodexQuotaPollingPolicy.activeNativeIdentity(homeDirectory: codexHome)?.nativeKey == activeKey,
                          await !self.isCodexNativeKeyExcluded(activeKey) else {
                        return NativeCodexFlightOutcome(result: nil, provenance: provenance)
                    }
                    let rawResult = await self.providerResult(from: fetchResult, provider: provider)
                    let result: ProviderResult
                    if case .unpersistedMint(let consumed?, _, _) = provenance,
                       rawResult.ok || rawResult.summary?.errorCode == "timeout",
                       Self.sameCodexTokenMaterial(FileManager.default.contents(atPath: nativePath), consumed) {
                        result = Self.unpersistedAuthResult(from: rawResult)
                    } else {
                        result = rawResult
                    }
                    return NativeCodexFlightOutcome(result: result, provenance: provenance)
                },
                onCreate: { self.nativeCodexLaneTails[activeKey] = $0.completionTask },
                onFinish: { finished, outcome in
                    await self.completeNativeCodexFlight(
                        provider: provider,
                        activeKey: activeKey,
                        codexHome: codexHome,
                        nativePath: nativePath,
                        unpersistedMint: nativeWriteRecorder.unpersistedMint(ifNotPersistedTo: nativePath),
                        burnedRefreshChains: nativeWriteRecorder.recordedBurnedRefreshChains,
                        flight: finished,
                        outcome: outcome
                    )
                }
            ) {
            case .completed(let outcome):
                flightAndOutcome = (nil, outcome)
            case .wait(let flight, let waiterID):
                let waited = await flight.wait(waiterID: waiterID) {
                    NativeCodexFlightOutcome(result: nil, provenance: nil)
                }
                flightAndOutcome = (flight, waited)
            }
            guard !Task.isCancelled else { return credentialBackedResults }
            let (flight, outcome) = flightAndOutcome
            let wasCancelled = flight?.isCancelledResult ?? false
            // Reuse result when disk matches decisive bytes or when an unpersisted OAuth mint
            // left the consumed auth file's tokens unchanged (fail closed instead of re-POSTing OAuth).
            let currentDiskData = FileManager.default.contents(atPath: nativePath)
            let matchesDisk: Bool
            switch outcome.provenance {
            case .fileBytes(let expected):
                matchesDisk = (currentDiskData == expected)
            case .unpersistedMint(let consumed, _, _):
                matchesDisk = Self.sameCodexTokenMaterial(currentDiskData, consumed)
            case nil:
                matchesDisk = false
            }
            if wasCancelled || !matchesDisk {
                if let flight, nativeCodexFlights[activeKey] === flight {
                    nativeCodexFlights[activeKey] = nil
                }
                continue
            }
            guard let liveResult = outcome.result else {
                return credentialBackedResults
            }
            return mergeResults(
                automatic: [liveResult],
                credentialBacked: credentialBackedResults,
                provider: provider
            )
        }
        return credentialBackedResults
    }

    private func completeNativeCodexFlight(
        provider: any ProviderFetcher,
        activeKey: String,
        codexHome: String,
        nativePath: String,
        unpersistedMint: (path: String, consumedDiskData: Data?, burnedChain: CredentialWriteRecorder.BurnedRefreshChain?, identityKey: String?)? = nil,
        burnedRefreshChains: Set<CredentialWriteRecorder.RecordedBurnedChain> = [],
        flight: SingleFlight<NativeCodexFlightOutcome>,
        outcome: NativeCodexFlightOutcome
    ) {
        if nativeCodexFlights[activeKey] === flight {
            nativeCodexFlights[activeKey] = nil
        }
        // Always commit confirmed OAuth replay protection even if callers cancelled or switched away;
        // quota publication remains strictly gated on a non-cancelled matching result below.
        for entry in burnedRefreshChains {
            let targetKey = entry.identityKey ?? activeKey
            codexNativeBurnedRefreshChainsByKey[targetKey, default: []].insert(entry.chain)
        }
        if let unpersistedMint,
           let consumedDiskData = unpersistedMint.consumedDiskData,
           Self.sameCodexTokenMaterial(FileManager.default.contents(atPath: unpersistedMint.path), consumedDiskData) {
            let targetIdentityKey = unpersistedMint.identityKey ?? activeKey
            if let burnedChain = unpersistedMint.burnedChain {
                codexNativeBurnedRefreshChainsByKey[targetIdentityKey, default: []].insert(burnedChain)
            }
            let canPublishQuota = !flight.isCancelledResult
                && outcome.result != nil
                && CodexQuotaPollingPolicy.activeNativeIdentity(homeDirectory: codexHome)?.nativeKey == targetIdentityKey
                && !isCodexNativeKeyExcluded(targetIdentityKey)
            if !canPublishQuota {
                let consumedTokenFP = CodexCredentialPolicy.credentialTokenFingerprint(data: consumedDiskData)
                let existing = codexNativeBackoffByKey[targetIdentityKey]
                let hasPublishedStop = existing?.isTerminalStop == true
                    && existing?.suppressCacheProjection == false
                    && existing?.consumedTokenFingerprint == consumedTokenFP
                if !hasPublishedStop {
                    let consumedVersion = credentialVersion(credentialPath: unpersistedMint.path, contents: consumedDiskData)
                    let failureResult = unpersistedNativeAuthFailureResult(
                        provider: provider,
                        nativePath: unpersistedMint.path,
                        identityKey: targetIdentityKey
                    )
                    codexNativeBackoffByKey[targetIdentityKey] = CodexBackoffRecord(
                        backoffUntil: nil,
                        isTerminalStop: true,
                        result: failureResult,
                        version: consumedVersion,
                        credentialTokenFingerprint: consumedTokenFP,
                        consumedPath: unpersistedMint.path,
                        consumedTokenFingerprint: consumedTokenFP,
                        suppressCacheProjection: true
                    )
                    if let consumedTokenFP,
                       let guardKey = codexGuardKey(identityKey: targetIdentityKey, credentialPath: unpersistedMint.path) {
                        let burnedRecord = unpersistedMint.burnedChain.map {
                            CodexRefreshGuardStore.BurnedChainRecord(
                                refreshTokenDigest: $0.refreshTokenDigest,
                                accessTokenDigest: $0.accessTokenDigest
                            )
                        }
                        CodexRefreshGuardStore.updateUnpersistedStop(
                            homeDirectory: codexHome,
                            identityKey: guardKey,
                            consumedPath: unpersistedMint.path,
                            consumedTokenFingerprint: consumedTokenFP,
                            credentialTokenFingerprints: [consumedTokenFP],
                            burnedChain: burnedRecord,
                            errorCode: "auth_persist_failed",
                            errorMessage: failureResult.error ?? "Refreshed Codex credentials could not be saved to disk. Fix auth file permissions or sign in again before refreshing.",
                            suppressCacheProjection: true,
                            preserveExistingStopMessage: true
                        )
                    }
                }
                return
            }
        }
        guard !flight.isCancelledResult,
              let liveResult = outcome.result,
              CodexQuotaPollingPolicy.activeNativeIdentity(homeDirectory: codexHome)?.nativeKey == activeKey,
              !isCodexNativeKeyExcluded(activeKey),
              let currentDiskData = FileManager.default.contents(atPath: nativePath) else {
            return
        }
        switch outcome.provenance {
        case .fileBytes(let expectedDiskData) where currentDiskData == expectedDiskData:
            let storedNativeVersion = credentialVersion(credentialPath: nativePath, contents: expectedDiskData)
            if liveResult.ok {
                codexNativeBackoffByKey.removeValue(forKey: activeKey)
                if let guardKey = codexGuardKey(identityKey: activeKey, credentialPath: nativePath) {
                    CodexRefreshGuardStore.clearUnpersistedStopIfConsumedChanged(
                        homeDirectory: codexHome,
                        identityKey: guardKey
                    )
                }
                lastNativeCodexResults[activeKey] = liveResult
                _ = snapshotStore?.save(result: liveResult, credential: nil)
            } else if let errorCode = liveResult.summary?.errorCode {
                let now = nowProvider()
                if Self.codexPermanentStopCodes.contains(errorCode) {
                    codexNativeBackoffByKey[activeKey] = CodexBackoffRecord(
                        backoffUntil: nil,
                        isTerminalStop: true,
                        result: liveResult,
                        version: storedNativeVersion
                    )
                    lastNativeCodexResults[activeKey] = liveResult
                } else if Self.codexBackoffCodes.contains(errorCode) {
                    let cooldown = Self.codexBackoffDuration(for: liveResult)
                    codexNativeBackoffByKey[activeKey] = CodexBackoffRecord(
                        backoffUntil: now.addingTimeInterval(cooldown),
                        isTerminalStop: false,
                        result: liveResult,
                        version: storedNativeVersion
                    )
                    if lastNativeCodexResults[activeKey]?.ok == false {
                        lastNativeCodexResults.removeValue(forKey: activeKey)
                    }
                }
            }
        case .unpersistedMint(let consumedDiskData?, let burnedChain, _)
            where Self.sameCodexTokenMaterial(currentDiskData, consumedDiskData):
            // Persist failed while the consumed auth file's tokens stayed unchanged on disk:
            // fail closed on this token fingerprint so metadata-only edits or follow-up polls
            // never re-POST the burned refresh chain, while clearing on genuine new credentials.
            if let burnedChain {
                codexNativeBurnedRefreshChainsByKey[activeKey, default: []].insert(burnedChain)
            }
            let consumedVersion = credentialVersion(credentialPath: nativePath, contents: consumedDiskData)
            let resolvedNativePath = URL(fileURLWithPath: NSString(string: nativePath).expandingTildeInPath)
                .resolvingSymlinksInPath()
                .standardizedFileURL
                .path
            let consumedTokenFP = CodexCredentialPolicy.credentialTokenFingerprint(data: consumedDiskData)
            codexNativeBackoffByKey[activeKey] = CodexBackoffRecord(
                backoffUntil: nil,
                isTerminalStop: true,
                result: liveResult,
                version: consumedVersion,
                credentialTokenFingerprint: consumedTokenFP,
                consumedPath: resolvedNativePath,
                consumedTokenFingerprint: consumedTokenFP
            )
            if let consumedTokenFP,
               let guardKey = codexGuardKey(identityKey: activeKey, credentialPath: resolvedNativePath) {
                let burnedRecord = burnedChain.map {
                    CodexRefreshGuardStore.BurnedChainRecord(
                        refreshTokenDigest: $0.refreshTokenDigest,
                        accessTokenDigest: $0.accessTokenDigest
                    )
                }
                CodexRefreshGuardStore.updateUnpersistedStop(
                    homeDirectory: codexHome,
                    identityKey: guardKey,
                    consumedPath: resolvedNativePath,
                    consumedTokenFingerprint: consumedTokenFP,
                    credentialTokenFingerprints: [consumedTokenFP],
                    burnedChain: burnedRecord,
                    errorCode: liveResult.summary?.errorCode ?? "auth_persist_failed",
                    errorMessage: liveResult.error
                        ?? liveResult.summary?.headline.secondary
                        ?? "Refreshed Codex credentials could not be saved to disk. Fix auth file permissions or sign in again before refreshing.",
                    suppressCacheProjection: false
                )
            }
            if liveResult.summary?.errorCode == "auth_persist_failed"
                || Self.codexPermanentStopCodes.contains(liveResult.summary?.errorCode ?? "") {
                lastNativeCodexResults[activeKey] = liveResult
            } else if lastNativeCodexResults[activeKey]?.ok == false {
                lastNativeCodexResults.removeValue(forKey: activeKey)
            }
        default:
            return
        }
    }

    private func credentialVersion(credentialPath: String, contents: Data?) -> Int {
        var fingerprint = Hasher()
        fingerprint.combine(credentialPath)
        fingerprint.combine(contents)
        return fingerprint.finalize()
    }

    private func credentialVersion(for credential: AccountCredential) -> Int {
        let contents = credential.authMethod == .authFile
            ? FileManager.default.contents(atPath: NSString(string: credential.credential).expandingTildeInPath)
            : nil
        return credentialVersion(credentialPath: credential.credential, contents: contents)
    }

    private func normalizedCredentialEmail(for credential: AccountCredential) -> String? {
        if credential.authMethod == .authFile {
            let path = NSString(string: credential.credential).expandingTildeInPath
            if let data = FileManager.default.contents(atPath: path),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let email = (json["email"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               !email.isEmpty {
                return email
            }
        }
        return credential.accountLabel?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().nilIfBlank
    }

    private static func parsedResultTimestamp(_ result: ProviderResult) -> Date? {
        if let raw = result.summary?.fetchedAt ?? result.usage?.fetchedAt,
           let parsed = SharedFormatters.parseISO8601(raw) {
            return parsed
        }
        return nil
    }

    private static func isTerminalErrorResult(_ result: ProviderResult) -> Bool {
        let code = result.summary?.errorCode ?? ""
        if antigravityPermanentStopCodes.contains(code) {
            return true
        }
        return !result.ok && !code.isEmpty && code != "local_only_unavailable"
    }

    private func preservedCredentialResult(
        providerId: String? = nil,
        credential: AccountCredential? = nil,
        key: String,
        version: Int,
        useRecentResults: Bool,
        snapshotDocument: QuotaSnapshotDocument? = nil,
        hasPreloadedSnapshotDocument: Bool = false
    ) -> ProviderResult? {
        if let providerId, let credential {
            guard isCredentialEligibleForDispatch(providerId: providerId, credential: credential) else {
                return nil
            }
        }
        let now = nowProvider()
        let recentMatch: ProviderResult? = {
            guard let recent = recentCredentials[key], recent.2 == version else { return nil }
            if useRecentResults && now.timeIntervalSince(recent.0) < 90 {
                return recent.1
            }
            return recent.1
        }()
        let preservedMatch: ProviderResult? = {
            guard let preserved = lastCredentialResults[key], preserved.1 == version else { return nil }
            return preserved.0
        }()
        let memoryCandidate: ProviderResult? = {
            switch (recentMatch, preservedMatch) {
            case let (r?, p?):
                if Self.isTerminalErrorResult(p) { return p }
                if Self.isTerminalErrorResult(r) { return r }
                if let rDate = Self.parsedResultTimestamp(r),
                   let pDate = Self.parsedResultTimestamp(p) {
                    return rDate >= pDate ? r : p
                }
                return p
            case let (r?, nil):
                return r
            case let (nil, p?):
                return p
            case (nil, nil):
                return nil
            }
        }()

        if let memoryCandidate, Self.isTerminalErrorResult(memoryCandidate) {
            return memoryCandidate
        }

        if !useRecentResults || providerId == "antigravity",
           let providerId,
           let credential,
           let doc = hasPreloadedSnapshotDocument ? snapshotDocument : snapshotStore?.loadDocument(),
           let snap = QuotaSnapshotStore.matchingSnapshot(in: doc, for: credential) {
            let diskDate = SharedFormatters.parseISO8601(snap.fetchedAt)
            if let memoryCandidate,
               let memoryDate = Self.parsedResultTimestamp(memoryCandidate) {
                guard let diskDate, diskDate >= memoryDate else {
                    return memoryCandidate
                }
            }
            var hydrated = snap.toProviderResult(credentialIdOverride: credential.id)
            var summary = hydrated.summary
            summary?.sourceFilePath = credentialSourceFilePath(for: credential)
            hydrated.summary = summary
            lastCredentialResults[key] = (hydrated, version)
            recordCachedCredentialProjection(providerId: providerId, result: hydrated)
            return hydrated
        }
        if useRecentResults,
           let recent = recentCredentials[key],
           recent.2 == version,
           now.timeIntervalSince(recent.0) < 90 {
            return recent.1
        }
        if let preserved = lastCredentialResults[key], preserved.1 == version {
            return preserved.0
        }
        return nil
    }

    private func selectRandomDueAntigravityDormantID(
        candidates: [(credential: AccountCredential, key: String, version: Int)],
        enforceGlobalSpacing: Bool,
        now: Date
    ) -> String? {
        let hasActiveRemoteFlight = credentialFlights.contains {
            $0.key.key.hasPrefix("antigravity:") && !$0.key.localOnly
        }
        guard !candidates.isEmpty, !antigravityRemoteSlotInFlight, !hasActiveRemoteFlight else { return nil }
        if enforceGlobalSpacing,
           let lastRemote = lastAntigravityRemoteCheckAt,
           now.timeIntervalSince(lastRemote) < Self.antigravityRemoteMinSpacingSeconds {
            return nil
        }

        let due = candidates.filter { item in
            guard let record = antigravityTrickleByKey[item.key], record.version == item.version else {
                return true
            }
            if record.isTerminalStop {
                return false
            }
            if let backoffUntil = record.backoffUntil, now < backoffUntil {
                return false
            }
            return now.timeIntervalSince(record.lastCheckedAt) >= Self.antigravityAccountCooldownSeconds
        }
        guard !due.isEmpty else { return nil }

        let unchecked = due.filter {
            guard let record = antigravityTrickleByKey[$0.key] else { return true }
            return record.version != $0.version
        }
        if let chosen = unchecked.shuffled().first {
            return chosen.credential.id
        }
        return due.shuffled().first?.credential.id
    }

    func fetchCredentialBackedResults(
        for provider: any ProviderFetcher,
        useRecentResults: Bool = false,
        backgroundAutomatic: Bool = false,
        limitAntigravityPool: Bool = false,
        enforceCodexActiveOnly: Bool = false,
        forceAntigravityLocalOnly: Bool = false
    ) async -> [ProviderResult] {
        hydratePersistedSnapshotsIfNeeded()
        guard let credentialProvider = provider as? CredentialAcceptingProvider else {
            return []
        }

        let credentials = credentialStore
            .loadCredentials(for: provider.id)
            .filter { credentialProvider.supportedAuthMethods.contains($0.authMethod) && !isCredentialExcluded($0) }

        guard !credentials.isEmpty else { return [] }

        if provider.id == "antigravity" || provider.id == "codex" {
            let isAntigravityPoolManaged = provider.id == "antigravity" && (backgroundAutomatic || limitAntigravityPool)
            let isCodexActiveOnly = provider.id == "codex" && (backgroundAutomatic || enforceCodexActiveOnly)

            if isCodexActiveOnly {
                let codexHome = codexHomeDirectory(for: provider)
                let activeIdentity = CodexQuotaPollingPolicy.activeNativeIdentity(homeDirectory: codexHome)
                let activeNativePath = AccountCredentialStore.normalizedAuthFilePath(
                    CodexQuotaPollingPolicy.nativeAuthFileURL(homeDirectory: codexHome).path
                )
                let matchingActiveCredential: AccountCredential?
                if let activeIdentity {
                    let matches = credentials.filter {
                        CodexQuotaPollingPolicy.credentialMatchesActiveIdentity($0, activeIdentity: activeIdentity)
                    }
                    matchingActiveCredential = matches.first(where: {
                        AccountCredentialStore.normalizedAuthFilePath($0.credential) == activeNativePath
                    }) ?? matches.first
                } else {
                    matchingActiveCredential = nil
                }

                var results: [ProviderResult] = []
                for credential in credentials {
                    guard !Task.isCancelled else { break }
                    let key = "\(provider.id):\(credential.id)"
                    let version = credentialVersion(for: credential)
                    if let activeCredential = matchingActiveCredential,
                       activeCredential.id == credential.id,
                       let activeIdentity,
                       let activeKey = activeIdentity.nativeKey,
                       CodexQuotaPollingPolicy.activeNativeIdentity(homeDirectory: codexHome)?.nativeKey == activeKey,
                       CodexQuotaPollingPolicy.credentialMatchesActiveIdentity(activeCredential, activeIdentity: activeIdentity) {
                        let result = await fetchWithCredential(
                            provider: provider,
                            credentialProvider: credentialProvider,
                            credential: activeCredential,
                            useRecentResults: useRecentResults,
                            respectCodexBackoff: true,
                            expectedCodexNativeKey: activeKey,
                            codexHomeDirectory: codexHome
                        )
                        guard !Task.isCancelled else { break }
                        // Drop stale response if ~/.codex/auth.json switched away mid-flight.
                        if CodexQuotaPollingPolicy.activeNativeIdentity(homeDirectory: codexHome)?.nativeKey != activeKey {
                            if isCredentialEligibleForDispatch(providerId: provider.id, credential: activeCredential),
                               let preserved = preservedCredentialResult(key: key, version: version, useRecentResults: useRecentResults) {
                                results.append(preserved)
                            }
                        } else if result.summary?.errorCode != "account_paused",
                                  isCredentialEligibleForDispatch(providerId: provider.id, credential: activeCredential) {
                            results.append(result)
                        }
                    } else if isCredentialEligibleForDispatch(providerId: provider.id, credential: credential),
                              let preserved = preservedCredentialResult(key: key, version: version, useRecentResults: useRecentResults) {
                        results.append(preserved)
                    }
                }
                return results
            }

            let pollingMode = forceAntigravityLocalOnly ? .localOnly : antigravityPollingMode(for: provider)
            let localActiveEmail: String?
            if isAntigravityPoolManaged,
               let reader = (provider as? AntigravityProvider)?.effectiveLocalQuotaReader {
                localActiveEmail = await reader.probeActiveEmail()?
                    .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            } else {
                localActiveEmail = nil
            }

            let shuffledCredentials = credentials.shuffled()
            if isAntigravityPoolManaged {
                var localAndImmediateById: [String: ProviderResult] = [:]
                var activeLocalCredentials: [AccountCredential] = []
                var dormantCredentials: [AccountCredential] = []

                for credential in shuffledCredentials {
                    let key = "\(provider.id):\(credential.id)"
                    let version = credentialVersion(for: credential)
                    if let terminal = recentCredentials[key], terminal.2 == version, terminal.1.summary?.errorCode == "tos_violation" {
                        localAndImmediateById[credential.id] = terminal.1
                        continue
                    }
                    if let suspensionFailure = localSuspensionFailure(provider: provider, credential: credential) {
                        localAndImmediateById[credential.id] = suspensionFailure
                        continue
                    }
                    let isActiveLocal = localActiveEmail != nil && normalizedCredentialEmail(for: credential) == localActiveEmail
                    if isActiveLocal {
                        activeLocalCredentials.append(credential)
                    } else {
                        dormantCredentials.append(credential)
                    }
                }

                for credential in activeLocalCredentials {
                    guard !Task.isCancelled,
                          isCredentialEligibleForDispatch(providerId: provider.id, credential: credential) else { continue }
                    let key = "\(provider.id):\(credential.id)"
                    let version = credentialVersion(for: credential)
                    let result = await fetchWithCredential(
                        provider: provider,
                        credentialProvider: credentialProvider,
                        credential: credential,
                        useRecentResults: useRecentResults,
                        localOnly: true
                    )
                    guard result.summary?.errorCode != "account_paused" else { continue }
                    if result.summary?.errorCode == "local_only_unavailable" {
                        if let preserved = preservedCredentialResult(
                            providerId: provider.id,
                            credential: credential,
                            key: key,
                            version: version,
                            useRecentResults: useRecentResults
                        ) {
                            localAndImmediateById[credential.id] = preserved
                        }
                    } else {
                        localAndImmediateById[credential.id] = result
                    }
                }

                // Recompute dormant candidates synchronously after local awaits and reserve the remote
                // slot before any await so concurrent ticks cannot bypass the 180s global spacing.
                let dormantCandidates: [(credential: AccountCredential, key: String, version: Int)] = dormantCredentials.compactMap { credential in
                    guard isCredentialEligibleForDispatch(providerId: provider.id, credential: credential) else { return nil }
                    let key = "\(provider.id):\(credential.id)"
                    let version = credentialVersion(for: credential)
                    if let terminal = recentCredentials[key], terminal.2 == version, terminal.1.summary?.errorCode == "tos_violation" {
                        localAndImmediateById[credential.id] = terminal.1
                        return nil
                    }
                    if let suspensionFailure = localSuspensionFailure(provider: provider, credential: credential) {
                        localAndImmediateById[credential.id] = suspensionFailure
                        return nil
                    }
                    return (credential, key, version)
                }

                // Policy compliance: dormant Antigravity accounts never poll remotely.
                _ = pollingMode
                let allowRemoteDormant = false
                let dispatchNow = nowProvider()
                let chosenDormantID = allowRemoteDormant
                    ? selectRandomDueAntigravityDormantID(
                        candidates: dormantCandidates,
                        enforceGlobalSpacing: true,
                        now: dispatchNow
                    )
                    : nil

                var chosenRemoteResultById: [String: ProviderResult] = [:]
                if let chosenDormantID,
                   let chosenItem = dormantCandidates.first(where: { $0.credential.id == chosenDormantID }),
                   isCredentialEligibleForDispatch(providerId: provider.id, credential: chosenItem.credential) {
                    antigravityRemoteSlotInFlight = true
                    lastAntigravityRemoteCheckAt = dispatchNow
                    antigravityTrickleByKey[chosenItem.key] = AntigravityTrickleRecord(
                        lastCheckedAt: dispatchNow,
                        backoffUntil: nil,
                        isTerminalStop: false,
                        version: chosenItem.version
                    )
                    let result = await fetchWithCredential(
                        provider: provider,
                        credentialProvider: credentialProvider,
                        credential: chosenItem.credential,
                        useRecentResults: useRecentResults
                    )
                    antigravityRemoteSlotInFlight = false
                    if result.summary?.errorCode != "account_paused" {
                        chosenRemoteResultById[chosenItem.credential.id] = result
                    }
                }

                let preloadedSnapshotDocument = snapshotStore?.loadDocument()
                var results: [ProviderResult] = []
                for credential in shuffledCredentials {
                    if let entry = localAndImmediateById[credential.id] ?? chosenRemoteResultById[credential.id] {
                        results.append(entry)
                        continue
                    }
                    guard !Task.isCancelled,
                          isCredentialEligibleForDispatch(providerId: provider.id, credential: credential) else { continue }
                    let key = "\(provider.id):\(credential.id)"
                    let version = credentialVersion(for: credential)
                    if let preserved = preservedCredentialResult(
                        providerId: provider.id,
                        credential: credential,
                        key: key,
                        version: version,
                        useRecentResults: useRecentResults,
                        snapshotDocument: preloadedSnapshotDocument,
                        hasPreloadedSnapshotDocument: true
                    ) {
                        results.append(preserved)
                    }
                }
                return results
            }

            var results: [ProviderResult] = []
            for credential in shuffledCredentials {
                guard !Task.isCancelled else { break }
                guard isCredentialEligibleForDispatch(providerId: provider.id, credential: credential) else { continue }
                let result = await fetchWithCredential(
                    provider: provider,
                    credentialProvider: credentialProvider,
                    credential: credential,
                    useRecentResults: useRecentResults
                )
                if result.summary?.errorCode != "account_paused" {
                    results.append(result)
                }
            }
            return results
        }
        return await withTaskGroup(of: ProviderResult?.self) { group in
            for credential in credentials {
                group.addTask {
                    let result = await self.fetchWithCredential(provider: provider, credentialProvider: credentialProvider, credential: credential,
                                                              useRecentResults: useRecentResults)
                    return result.summary?.errorCode == "account_paused" ? nil : result
                }
            }
            var results: [ProviderResult] = []
            for await result in group {
                if let result { results.append(result) }
            }
            return results
        }
    }

    private func localSuspensionFailure(provider: any ProviderFetcher, credential: AccountCredential) -> ProviderResult? {
        guard provider.id == "antigravity" else { return nil }
        let data = FileManager.default.contents(atPath: NSString(string: credential.credential).expandingTildeInPath)
        let suspension = data.flatMap { AntigravityAccountProtection.suspension(in: $0) }
        guard let error = suspension ?? (credential.metadata["tosSuspended"] == "true"
            ? ProviderError("tos_violation", "Antigravity account is suspended; re-authenticate to recheck.") : nil) else {
            return nil
        }
        return credentialFailure(provider: provider, credential: credential, error: error)
    }

    private func fetchWithCredential(
        provider: any ProviderFetcher,
        credentialProvider: any CredentialAcceptingProvider,
        credential: AccountCredential,
        useRecentResults: Bool = false,
        localOnly: Bool = false,
        respectCodexBackoff: Bool = false,
        expectedCodexNativeKey: String? = nil,
        codexHomeDirectory: String? = nil
    ) async -> ProviderResult {
        let key = "\(provider.id):\(credential.id)"
        let preCredentialData = credential.authMethod == .authFile
            ? FileManager.default.contents(atPath: NSString(string: credential.credential).expandingTildeInPath)
            : nil
        let version = credentialVersion(credentialPath: credential.credential, contents: preCredentialData)
        let flightKey = CredentialFlightKey(key: key, version: version, localOnly: localOnly)
        let codexIdentityKey = provider.id == "codex" ? resolvedCodexNativeKey(for: credential) : nil
        let effectiveCodexHome = codexHomeDirectory ?? (provider.id == "codex" ? self.codexHomeDirectory(for: provider) : nil)
        guard isCredentialEligibleForDispatch(providerId: provider.id, credential: credential) else {
            return credentialFailure(
                provider: provider,
                credential: credential,
                error: ProviderError("account_paused", "Account was paused or removed before dispatch.")
            )
        }
        if let terminal = recentCredentials[key], terminal.2 == version, terminal.1.summary?.errorCode == "tos_violation" { return terminal.1 }
        let hasActiveCodexFlight = provider.id == "codex" && (
            credentialFlights.keys.contains(where: { $0.key.hasPrefix("codex:") })
                || !nativeCodexFlights.isEmpty
        )
        if provider.id == "codex",
           let shortCircuit = codexBackoffShortCircuit(
               provider: provider,
               key: key,
               identityKey: codexIdentityKey,
               credential: credential,
               version: version,
               respectCodexBackoff: respectCodexBackoff,
               codexHomeDirectory: effectiveCodexHome,
               includePersistedGuard: !hasActiveCodexFlight
           ) {
            return shortCircuit
        }
        if let suspensionFailure = localSuspensionFailure(provider: provider, credential: credential) { return suspensionFailure }
        if useRecentResults, let recent = recentCredentials[key], recent.2 == version, nowProvider().timeIntervalSince(recent.0) < 90 { return recent.1 }
        let cancelledFallback = credentialFailure(provider: provider, credential: credential, error: CancellationError())
        guard !Task.isCancelled else { return cancelledFallback }
        let sensitive = (provider.id == "antigravity" && !localOnly) || provider.id == "codex"
        let previous = sensitive ? credentialLaneTails[provider.id] : nil
        let activeNativeFlight = provider.id == "codex"
            ? (codexIdentityKey ?? expectedCodexNativeKey).flatMap { nativeCodexFlights[$0]?.completionTask ?? nativeCodexLaneTails[$0] }
            : nil
        let writeRecorder = CredentialWriteRecorder()
        switch reserveFlight(
            in: &credentialFlights, key: flightKey,
            work: {
                if let activeNativeFlight {
                    _ = await activeNativeFlight.value
                }
                if let previous {
                    _ = await previous.value
                    guard !Task.isCancelled else { return cancelledFallback }
                    if provider.id == "codex",
                       case .shortCircuit(let cached) = await self.evaluateCodexDispatch(
                           provider: provider,
                           key: key,
                           credential: credential,
                           respectCodexBackoff: respectCodexBackoff,
                           useRecentResults: useRecentResults,
                           codexHomeDirectory: effectiveCodexHome
                       ) {
                        writeRecorder.markShortCircuited()
                        return cached
                    }
                    do { try await Task.sleep(for: .milliseconds(Int.random(in: 800...2500))) }
                    catch { return await self.credentialFailure(provider: provider, credential: credential, error: error) }
                }
                guard !Task.isCancelled else { return cancelledFallback }
                guard await self.isCredentialEligibleForDispatch(providerId: provider.id, credential: credential) else {
                    return await self.credentialFailure(
                        provider: provider,
                        credential: credential,
                        error: ProviderError("account_paused", "Account was paused or removed before dispatch.")
                    )
                }
                if !localOnly, let suspended = await self.localSuspensionFailure(provider: provider, credential: credential) {
                    return suspended
                }
                if let expectedCodexNativeKey, let codexHomeDirectory {
                    let activeStillMatches = CodexQuotaPollingPolicy.activeNativeIdentity(homeDirectory: codexHomeDirectory)?.nativeKey == expectedCodexNativeKey
                        && CodexQuotaPollingPolicy.credentialIdentity(for: credential)?.nativeKey == expectedCodexNativeKey
                    guard activeStillMatches else {
                        return await self.credentialFailure(
                            provider: provider,
                            credential: credential,
                            error: ProviderError("codex_active_switched", "Active Codex account changed before dispatch.")
                        )
                    }
                }
                if provider.id == "codex" {
                    switch await self.evaluateCodexDispatch(
                        provider: provider,
                        key: key,
                        credential: credential,
                        respectCodexBackoff: respectCodexBackoff,
                        useRecentResults: useRecentResults,
                        codexHomeDirectory: effectiveCodexHome
                    ) {
                    case .shortCircuit(let cached):
                        writeRecorder.markShortCircuited()
                        return cached
                    case .proceed(let burnedChains, let currentCredentialData):
                        writeRecorder.configureDispatch(
                            burnedRefreshChains: burnedChains,
                            preCredentialData: currentCredentialData
                        )
                    }
                }
                let rawResult = await CredentialWriteRecorder.$current.withValue(writeRecorder) {
                    await self.performFetchWithCredential(
                        provider: provider,
                        credentialProvider: credentialProvider,
                        credential: credential,
                        localOnly: localOnly
                    )
                }
                if provider.id == "codex",
                   credential.authMethod == .authFile,
                   rawResult.ok || rawResult.summary?.errorCode == "timeout",
                   let unpersisted = writeRecorder.unpersistedMint(ifNotPersistedTo: credential.credential),
                   let consumed = unpersisted.consumedDiskData,
                   Self.sameCodexTokenMaterial(FileManager.default.contents(atPath: unpersisted.path), consumed) {
                    return Self.unpersistedAuthResult(from: rawResult)
                }
                return rawResult
            },
            onCreate: { if sensitive { self.credentialLaneTails[provider.id] = $0.completionTask } },
            onFinish: { finished, result in
                await self.completeCredentialFlight(
                    provider: provider,
                    key: key,
                    flightKey: flightKey,
                    providerId: provider.id,
                    credential: credential,
                    preVersion: version,
                    preCredentialData: writeRecorder.resolvedPreCredentialData(fallback: preCredentialData),
                    wasShortCircuited: writeRecorder.wasShortCircuited,
                    provenance: writeRecorder.decisiveProvenance(for: credential.credential),
                    unpersistedMint: writeRecorder.unpersistedMint(ifNotPersistedTo: credential.credential),
                    burnedRefreshChains: writeRecorder.recordedBurnedRefreshChains,
                    writtenData: writeRecorder.data(for: credential.credential),
                    expectedCodexNativeKey: expectedCodexNativeKey,
                    codexHomeDirectory: effectiveCodexHome,
                    flight: finished,
                    result: result
                )
            }
        ) {
        case .completed(let result): return result
        case .wait(let flight, let waiterID): return await flight.wait(waiterID: waiterID) { cancelledFallback }
        }
    }

    private func recordAntigravityRemoteOutcome(
        key: String,
        version: Int,
        result: ProviderResult,
        at now: Date
    ) {
        let isLoopback = (result.usage?.extra["transport"]?.value as? String) == "loopback_rpc"
        if !isLoopback {
            lastAntigravityRemoteCheckAt = max(lastAntigravityRemoteCheckAt ?? .distantPast, now)
        }
        let errorCode = result.summary?.errorCode
        let isTerminal = errorCode.map { Self.antigravityPermanentStopCodes.contains($0) } ?? false
        let shouldBackoff = !result.ok && !isTerminal
        antigravityTrickleByKey[key] = AntigravityTrickleRecord(
            lastCheckedAt: now,
            backoffUntil: shouldBackoff ? now.addingTimeInterval(Self.antigravityErrorBackoffSeconds) : nil,
            isTerminalStop: isTerminal,
            version: version
        )
    }

    private static func codexBackoffDuration(for result: ProviderResult) -> TimeInterval {
        let message = result.error ?? result.summary?.headline.secondary ?? ""
        if let range = message.range(of: #"retry after (\d+)s"#, options: .regularExpression) {
            let digits = message[range].filter(\.isNumber)
            if let seconds = Double(digits), seconds.isFinite, seconds > 0 {
                return min(max(seconds, 60), 3600)
            }
        }
        return codexErrorBackoffSeconds
    }

    private static func unpersistedAuthResult(
        from result: ProviderResult,
        message: String? = nil
    ) -> ProviderResult {
        let effectiveMessage = message
            ?? "Refreshed Codex credentials could not be saved to disk. Fix auth file permissions or sign in again before refreshing."
        var updatedSummary = result.summary
        if var summary = updatedSummary {
            summary.status = "error"
            summary.statusLabel = "Auth Save Failed"
            summary.errorCode = "auth_persist_failed"
            summary.headline = HeadlineInfo(
                eyebrow: summary.headline.eyebrow,
                primary: summary.headline.primary,
                secondary: effectiveMessage,
                supporting: summary.headline.supporting
            )
            summary.spotlight = effectiveMessage
            updatedSummary = summary
        }
        return ProviderResult(
            id: result.id,
            providerId: result.providerId,
            accountId: result.resultAccountId,
            ok: false,
            usage: result.usage,
            summary: updatedSummary,
            error: effectiveMessage
        )
    }

    private static func sameCodexTokenMaterial(_ lhs: Data?, _ rhs: Data?) -> Bool {
        guard let lhs, let rhs else { return false }
        if lhs == rhs { return true }
        guard let lhsFP = CodexCredentialPolicy.credentialTokenFingerprint(data: lhs),
              let rhsFP = CodexCredentialPolicy.credentialTokenFingerprint(data: rhs) else {
            return false
        }
        return lhsFP == rhsFP
    }

    private func isCodexConsumedFileChanged(
        path: String,
        expectedFingerprint: String,
        identityKey: String?,
        codexHomeDirectory: String?
    ) -> Bool {
        var guardDoc: CodexRefreshGuardStore.Document?
        var burnedEntry: CodexRefreshGuardStore.Entry?
        if let codexHomeDirectory {
            switch CodexRefreshGuardStore.load(homeDirectory: codexHomeDirectory) {
            case .corrupted:
                return false
            case .missing:
                break
            case .loaded(let doc):
                guardDoc = doc
                for guardKey in CodexRefreshGuardStore.lookupKeys(identityKey: identityKey, credentialPath: path) {
                    if let entry = doc.entriesByIdentity[guardKey] {
                        burnedEntry = entry
                        break
                    }
                }
            }
        }
        return CodexRefreshGuardStore.isConfirmedConsumedFileChanged(
            path: path,
            expectedFingerprint: expectedFingerprint,
            burnedEntry: burnedEntry,
            guardDocument: guardDoc
        )
    }

    private func matchesCodexBackoff(
        _ record: CodexBackoffRecord,
        credentialPath: String?,
        version: Int,
        identityKey: String? = nil,
        codexHomeDirectory: String? = nil
    ) -> Bool {
        if let consumedPath = record.consumedPath,
           let expectedConsumedFP = record.consumedTokenFingerprint {
            if isCodexConsumedFileChanged(
                path: consumedPath,
                expectedFingerprint: expectedConsumedFP,
                identityKey: identityKey,
                codexHomeDirectory: codexHomeDirectory
            ) {
                return false
            }
            guard let credentialPath else {
                return true
            }
            if AccountCredentialStore.normalizedAuthFilePath(credentialPath)
                == AccountCredentialStore.normalizedAuthFilePath(consumedPath) {
                return true
            }
            guard let expectedCredentialFP = record.credentialTokenFingerprint else {
                return record.version == version
            }
            let expandedCredentialPath = NSString(string: credentialPath).expandingTildeInPath
            let currentData = FileManager.default.contents(atPath: expandedCredentialPath)
            return CodexCredentialPolicy.credentialDataMatchesFingerprint(
                currentData,
                expectedFingerprint: expectedCredentialFP
            ) || CodexCredentialPolicy.credentialDataMatchesFingerprint(
                currentData,
                expectedFingerprint: expectedConsumedFP
            )
        }
        return record.version == version
    }

    private enum CodexDispatchDecision: Sendable {
        case shortCircuit(ProviderResult)
        case proceed(burnedRefreshChains: Set<CredentialWriteRecorder.BurnedRefreshChain>, currentCredentialData: Data?)
    }

    private func resolvedCodexNativeKey(for credential: AccountCredential) -> String? {
        CodexQuotaPollingPolicy.credentialIdentity(for: credential)?.nativeKey
    }

    private func projectedCodexBackoffResult(
        _ result: ProviderResult,
        for credential: AccountCredential
    ) -> ProviderResult {
        let uniqueId = "codex:cred:\(credential.id)"
        guard result.id != uniqueId else { return result }
        var updatedSummary = result.summary
        if var summary = updatedSummary {
            summary.id = uniqueId
            summary.sourceFilePath = credentialSourceFilePath(for: credential)
            updatedSummary = summary
        }
        return ProviderResult(
            id: uniqueId,
            providerId: result.providerId,
            accountId: result.resultAccountId,
            ok: result.ok,
            usage: result.usage,
            summary: updatedSummary,
            error: result.error
        )
    }

    private func codexGuardKey(identityKey: String?, credentialPath: String?) -> String? {
        if let identityKey, !identityKey.isEmpty { return identityKey }
        if let credentialPath, !credentialPath.isEmpty {
            return "path:\(AccountCredentialStore.normalizedAuthFilePath(credentialPath))"
        }
        return nil
    }

    private func persistedCodexStopResult(
        provider: any ProviderFetcher,
        credential: AccountCredential,
        code: String,
        message: String
    ) -> ProviderResult {
        let base = credentialFailure(
            provider: provider,
            credential: credential,
            error: ProviderError(code, message)
        )
        if code == "auth_persist_failed" {
            return Self.unpersistedAuthResult(from: base, message: message)
        }
        return base
    }

    private func persistedNativeCodexStopResult(
        provider: any ProviderFetcher,
        nativePath: String,
        identityKey: String,
        code: String,
        message: String
    ) -> ProviderResult {
        let normalized = AccountCredentialStore.normalizedAuthFilePath(nativePath)
        let nativeId = "codex:auto:\(identityKey):path:\(normalized)"
        var summary = UsageNormalizer.errorSummary(
            provider: provider,
            error: ProviderError(code, message)
        )
        summary.id = nativeId
        summary.sourceFilePath = nativePath
        let base = ProviderResult(
            id: nativeId,
            providerId: provider.id,
            accountId: identityKey,
            ok: false,
            usage: nil,
            summary: summary,
            error: message
        )
        if code == "auth_persist_failed" {
            return Self.unpersistedAuthResult(from: base, message: message)
        }
        return base
    }

    private func persistedNativeCodexCacheProjectionStop(
        provider: any ProviderFetcher,
        codexHome: String,
        nativePath: String,
        activeKey: String
    ) -> ProviderResult? {
        guard case .loaded(let doc) = CodexRefreshGuardStore.load(homeDirectory: codexHome) else {
            return nil
        }
        let lookupKeys = CodexRefreshGuardStore.lookupKeys(identityKey: activeKey, credentialPath: nativePath)
        for guardKey in lookupKeys {
            guard let entry = doc.entriesByIdentity[guardKey] else { continue }
            let stopEval = entry.evaluateUnpersistedStops(
                credentialPath: nativePath,
                requirePublishedForCacheProjection: true,
                guardDocument: doc
            )
            for staleStop in stopEval.staleStops {
                CodexRefreshGuardStore.clearUnpersistedStop(
                    homeDirectory: codexHome,
                    identityKey: guardKey,
                    consumedPath: staleStop.consumedPath,
                    consumedTokenFingerprint: staleStop.consumedTokenFingerprint
                )
            }
            if let stop = stopEval.matched,
               stop.errorCode == "auth_persist_failed" || Self.codexPermanentStopCodes.contains(stop.errorCode) {
                return persistedNativeCodexStopResult(
                    provider: provider,
                    nativePath: nativePath,
                    identityKey: activeKey,
                    code: stop.errorCode,
                    message: stop.errorMessage
                )
            }
        }
        return nil
    }

    private func persistedNativeCodexLiveStop(
        provider: any ProviderFetcher,
        codexHome: String,
        nativePath: String,
        activeKey: String
    ) -> ProviderResult? {
        switch CodexRefreshGuardStore.load(homeDirectory: codexHome) {
        case .corrupted(let reason):
            let err = CodexRefreshGuardStore.corruptedError(reason: reason)
            return persistedNativeCodexStopResult(
                provider: provider,
                nativePath: nativePath,
                identityKey: activeKey,
                code: err.code,
                message: err.message
            )
        case .missing:
            return nil
        case .loaded(let doc):
            let lookupKeys = CodexRefreshGuardStore.lookupKeys(identityKey: activeKey, credentialPath: nativePath)
            for guardKey in lookupKeys {
                guard let entry = doc.entriesByIdentity[guardKey] else { continue }
                let canRecover = entry.isCapacityExceeded
                    && CodexProvider.canAttemptSaturatedReadOnlyRecovery(
                        atPath: nativePath,
                        entry: entry,
                        homeDirectory: codexHome
                    )
                if entry.isCapacityExceeded && !canRecover {
                    let err = CodexRefreshGuardStore.capacityExceededError()
                    return persistedNativeCodexStopResult(
                        provider: provider,
                        nativePath: nativePath,
                        identityKey: activeKey,
                        code: err.code,
                        message: err.message
                    )
                }
                let stopEval = entry.evaluateUnpersistedStops(
                    credentialPath: nativePath,
                    guardDocument: doc,
                    allowPendingVerifiedRecoveryPassThrough: canRecover
                )
                if !canRecover {
                    for staleStop in stopEval.staleStops {
                        CodexRefreshGuardStore.clearUnpersistedStop(
                            homeDirectory: codexHome,
                            identityKey: guardKey,
                            consumedPath: staleStop.consumedPath,
                            consumedTokenFingerprint: staleStop.consumedTokenFingerprint
                        )
                    }
                }
                if let stop = stopEval.matched {
                    if stop.suppressCacheProjection {
                        CodexRefreshGuardStore.clearSuppressCacheProjection(
                            homeDirectory: codexHome,
                            identityKey: guardKey,
                            consumedPath: stop.consumedPath,
                            consumedTokenFingerprint: stop.consumedTokenFingerprint
                        )
                    }
                    return persistedNativeCodexStopResult(
                        provider: provider,
                        nativePath: nativePath,
                        identityKey: activeKey,
                        code: stop.errorCode,
                        message: stop.errorMessage
                    )
                }
            }
            return nil
        }
    }

    private func codexBurnedRefreshChains(
        key: String?,
        identityKey: String?,
        credentialPath: String? = nil,
        codexHomeDirectory: String? = nil
    ) -> Set<CredentialWriteRecorder.BurnedRefreshChain> {
        var chains = key.flatMap { codexBurnedRefreshChainsByKey[$0] } ?? []
        if let identityKey, let nativeChains = codexNativeBurnedRefreshChainsByKey[identityKey] {
            chains.formUnion(nativeChains)
        }
        if let codexHomeDirectory,
           case .loaded(let doc) = CodexRefreshGuardStore.load(homeDirectory: codexHomeDirectory) {
            let lookupKeys = [
                codexGuardKey(identityKey: identityKey, credentialPath: nil),
                codexGuardKey(identityKey: nil, credentialPath: credentialPath)
            ].compactMap { $0 }
            for guardKey in lookupKeys {
                if let entry = doc.entriesByIdentity[guardKey] {
                    for chain in entry.burnedChains {
                        chains.insert(
                            CredentialWriteRecorder.BurnedRefreshChain(
                                refreshTokenDigest: chain.refreshTokenDigest,
                                accessTokenDigest: chain.accessTokenDigest
                            )
                        )
                    }
                }
            }
        }
        return chains
    }

    private func codexBackoffShortCircuit(
        provider: any ProviderFetcher,
        key: String,
        identityKey: String?,
        credential: AccountCredential,
        version: Int,
        respectCodexBackoff: Bool,
        codexHomeDirectory: String? = nil,
        terminalOnly: Bool = false,
        includePersistedGuard: Bool = true
    ) -> ProviderResult? {
        let credentialPath = credential.authMethod == .authFile ? credential.credential : nil
        if let backoff = codexBackoffByKey[key] {
            if matchesCodexBackoff(
                backoff,
                credentialPath: credentialPath,
                version: version,
                identityKey: identityKey,
                codexHomeDirectory: codexHomeDirectory
            ) {
                if backoff.isTerminalStop {
                    if terminalOnly && backoff.suppressCacheProjection {
                        // Safety-only guard from a cancelled flight must not publish into read-only cache projections.
                    } else {
                        if !terminalOnly && backoff.suppressCacheProjection {
                            codexBackoffByKey[key]?.suppressCacheProjection = false
                            if let codexHomeDirectory,
                               let guardKey = codexGuardKey(identityKey: identityKey, credentialPath: backoff.consumedPath ?? credentialPath) {
                                CodexRefreshGuardStore.clearSuppressCacheProjection(
                                    homeDirectory: codexHomeDirectory,
                                    identityKey: guardKey,
                                    consumedPath: backoff.consumedPath,
                                    consumedTokenFingerprint: backoff.consumedTokenFingerprint
                                )
                            }
                        }
                        return backoff.result
                    }
                } else if !terminalOnly, respectCodexBackoff, let until = backoff.backoffUntil, nowProvider() < until {
                    if let preserved = preservedCredentialResult(key: key, version: version, useRecentResults: true) {
                        return preserved
                    }
                    return backoff.result
                }
            } else {
                codexBackoffByKey.removeValue(forKey: key)
            }
        }
        if let identityKey, let nativeBackoff = codexNativeBackoffByKey[identityKey] {
            if matchesCodexBackoff(
                nativeBackoff,
                credentialPath: credentialPath,
                version: version,
                identityKey: identityKey,
                codexHomeDirectory: codexHomeDirectory
            ) {
                let projected = projectedCodexBackoffResult(nativeBackoff.result, for: credential)
                if nativeBackoff.isTerminalStop {
                    if terminalOnly && nativeBackoff.suppressCacheProjection {
                        // Safety-only guard from a cancelled flight must not publish into read-only cache projections.
                    } else {
                        if !terminalOnly && nativeBackoff.suppressCacheProjection {
                            codexNativeBackoffByKey[identityKey]?.suppressCacheProjection = false
                            if let codexHomeDirectory {
                                CodexRefreshGuardStore.clearSuppressCacheProjection(
                                    homeDirectory: codexHomeDirectory,
                                    identityKey: identityKey,
                                    consumedPath: nativeBackoff.consumedPath,
                                    consumedTokenFingerprint: nativeBackoff.consumedTokenFingerprint
                                )
                            }
                        }
                        return projected
                    }
                } else if !terminalOnly, respectCodexBackoff, let until = nativeBackoff.backoffUntil, nowProvider() < until {
                    if let preserved = preservedCredentialResult(key: key, version: version, useRecentResults: true) {
                        return preserved
                    }
                    return projected
                }
            } else if let consumedPath = nativeBackoff.consumedPath,
                      let expectedConsumedFP = nativeBackoff.consumedTokenFingerprint,
                      isCodexConsumedFileChanged(
                          path: consumedPath,
                          expectedFingerprint: expectedConsumedFP,
                          identityKey: identityKey,
                          codexHomeDirectory: codexHomeDirectory
                      ) {
                codexNativeBackoffByKey.removeValue(forKey: identityKey)
            }
        }
        if includePersistedGuard, let codexHomeDirectory {
            switch CodexRefreshGuardStore.load(homeDirectory: codexHomeDirectory) {
            case .corrupted(let reason):
                if !terminalOnly {
                    let err = CodexRefreshGuardStore.corruptedError(reason: reason)
                    return persistedCodexStopResult(
                        provider: provider,
                        credential: credential,
                        code: err.code,
                        message: err.message
                    )
                }
            case .missing:
                break
            case .loaded(let doc):
                let lookupKeys = CodexRefreshGuardStore.lookupKeys(identityKey: identityKey, credentialPath: credentialPath)
                for guardKey in lookupKeys {
                    guard let entry = doc.entriesByIdentity[guardKey] else { continue }
                    let canRecover = !terminalOnly && entry.isCapacityExceeded && (credentialPath.map {
                        CodexProvider.canAttemptSaturatedReadOnlyRecovery(
                            atPath: $0,
                            entry: entry,
                            homeDirectory: codexHomeDirectory
                        )
                    } ?? false)
                    if !terminalOnly && entry.isCapacityExceeded && !canRecover {
                        let err = CodexRefreshGuardStore.capacityExceededError()
                        return persistedCodexStopResult(
                            provider: provider,
                            credential: credential,
                            code: err.code,
                            message: err.message
                        )
                    }
                    let stopEval = entry.evaluateUnpersistedStops(
                        credentialPath: credentialPath,
                        requirePublishedForCacheProjection: terminalOnly,
                        guardDocument: doc,
                        allowPendingVerifiedRecoveryPassThrough: canRecover
                    )
                    if !canRecover {
                        for staleStop in stopEval.staleStops {
                            CodexRefreshGuardStore.clearUnpersistedStop(
                                homeDirectory: codexHomeDirectory,
                                identityKey: guardKey,
                                consumedPath: staleStop.consumedPath,
                                consumedTokenFingerprint: staleStop.consumedTokenFingerprint
                            )
                        }
                    }
                    if let stop = stopEval.matched {
                        if !terminalOnly && stop.suppressCacheProjection {
                            CodexRefreshGuardStore.clearSuppressCacheProjection(
                                homeDirectory: codexHomeDirectory,
                                identityKey: guardKey,
                                consumedPath: stop.consumedPath,
                                consumedTokenFingerprint: stop.consumedTokenFingerprint
                            )
                        }
                        return persistedCodexStopResult(
                            provider: provider,
                            credential: credential,
                            code: stop.errorCode,
                            message: stop.errorMessage
                        )
                    }
                }
            }
        }
        return nil
    }

    private func evaluateCodexDispatch(
        provider: any ProviderFetcher,
        key: String,
        credential: AccountCredential,
        respectCodexBackoff: Bool,
        useRecentResults: Bool,
        codexHomeDirectory: String?
    ) -> CodexDispatchDecision {
        let currentData = credential.authMethod == .authFile
            ? FileManager.default.contents(atPath: NSString(string: credential.credential).expandingTildeInPath)
            : nil
        let currentVersion = credentialVersion(credentialPath: credential.credential, contents: currentData)
        let identityKey = resolvedCodexNativeKey(for: credential)
        let credentialPath = credential.authMethod == .authFile ? credential.credential : nil
        if let shortCircuit = codexBackoffShortCircuit(
            provider: provider,
            key: key,
            identityKey: identityKey,
            credential: credential,
            version: currentVersion,
            respectCodexBackoff: respectCodexBackoff,
            codexHomeDirectory: codexHomeDirectory
        ) {
            return .shortCircuit(shortCircuit)
        }
        if useRecentResults,
           let recent = recentCredentials[key],
           recent.2 == currentVersion,
           nowProvider().timeIntervalSince(recent.0) < 90 {
            return .shortCircuit(recent.1)
        }
        return .proceed(
            burnedRefreshChains: codexBurnedRefreshChains(
                key: key,
                identityKey: identityKey,
                credentialPath: credentialPath,
                codexHomeDirectory: codexHomeDirectory
            ),
            currentCredentialData: currentData
        )
    }

    private func projectedNativeCodexBackoffResult(
        _ result: ProviderResult,
        nativePath: String,
        identityKey: String
    ) -> ProviderResult {
        let acctId = result.resultAccountId?.nilIfBlank ?? identityKey
        let normalized = AccountCredentialStore.normalizedAuthFilePath(nativePath)
        let nativeId = "codex:auto:\(acctId):path:\(normalized)"
        var updatedSummary = result.summary
        if var summary = updatedSummary {
            summary.id = nativeId
            summary.sourceFilePath = nativePath
            updatedSummary = summary
        }
        return ProviderResult(
            id: nativeId,
            providerId: result.providerId,
            accountId: result.resultAccountId,
            ok: result.ok,
            usage: result.usage,
            summary: updatedSummary,
            error: result.error
        )
    }

    private func unpersistedAuthFailureResult(
        provider: any ProviderFetcher,
        credential: AccountCredential
    ) -> ProviderResult {
        let message = "Refreshed Codex credentials could not be saved to disk. Fix auth file permissions or sign in again before refreshing."
        let base = credentialFailure(
            provider: provider,
            credential: credential,
            error: ProviderError("auth_persist_failed", message)
        )
        return Self.unpersistedAuthResult(from: base)
    }

    private func unpersistedNativeAuthFailureResult(
        provider: any ProviderFetcher,
        nativePath: String,
        identityKey: String
    ) -> ProviderResult {
        let message = "Refreshed Codex credentials could not be saved to disk. Fix auth file permissions or sign in again before refreshing."
        let normalized = AccountCredentialStore.normalizedAuthFilePath(nativePath)
        let nativeId = "codex:auto:\(identityKey):path:\(normalized)"
        var summary = UsageNormalizer.errorSummary(
            provider: provider,
            error: ProviderError("auth_persist_failed", message)
        )
        summary.id = nativeId
        summary.sourceFilePath = nativePath
        let base = ProviderResult(
            id: nativeId,
            providerId: provider.id,
            accountId: identityKey,
            ok: false,
            usage: nil,
            summary: summary,
            error: message
        )
        return Self.unpersistedAuthResult(from: base)
    }

    private func completeCredentialFlight(
        provider: any ProviderFetcher,
        key: String,
        flightKey: CredentialFlightKey,
        providerId: String,
        credential: AccountCredential,
        preVersion: Int,
        preCredentialData: Data? = nil,
        wasShortCircuited: Bool = false,
        provenance: CredentialWriteRecorder.DecisiveProvenance? = nil,
        unpersistedMint: (path: String, consumedDiskData: Data?, burnedChain: CredentialWriteRecorder.BurnedRefreshChain?, identityKey: String?)? = nil,
        burnedRefreshChains: Set<CredentialWriteRecorder.RecordedBurnedChain> = [],
        writtenData: Data?,
        expectedCodexNativeKey: String? = nil,
        codexHomeDirectory: String? = nil,
        flight: SingleFlight<ProviderResult>,
        result: ProviderResult
    ) {
        if credentialFlights[flightKey] === flight { credentialFlights[flightKey] = nil }
        if wasShortCircuited {
            return
        }
        let effectivePreVersion = credential.authMethod == .authFile
            ? credentialVersion(credentialPath: credential.credential, contents: preCredentialData)
            : preVersion
        let staleCodexSwitch: Bool
        if let expectedCodexNativeKey, let codexHomeDirectory {
            staleCodexSwitch = CodexQuotaPollingPolicy.activeNativeIdentity(homeDirectory: codexHomeDirectory)?.nativeKey != expectedCodexNativeKey
        } else {
            staleCodexSwitch = false
        }
        let credentialStillRegistered = credentialStore.loadCredential(providerId: providerId, credentialId: credential.id) != nil
            && !isCredentialExcluded(credential)
        let currentDiskData = (providerId == "codex" && credential.authMethod == .authFile)
            ? FileManager.default.contents(atPath: NSString(string: credential.credential).expandingTildeInPath)
            : nil
        let currentCodexIdentityKey = providerId == "codex" ? resolvedCodexNativeKey(for: credential) : nil
        let effectiveCodexIdentityKey: String? = {
            if let currentCodexIdentityKey { return currentCodexIdentityKey }
            // Non-atomic metadata rewrites can transiently truncate the vault file to 0 bytes;
            // fall back to verified pre-dispatch identity only on empty/missing reads, never on conflicting files.
            guard providerId == "codex", currentDiskData?.isEmpty != false else { return nil }
            if let preCredentialData,
               let json = try? JSONSerialization.jsonObject(with: preCredentialData) as? [String: Any],
               let preKey = CodexAccountIdentity(authJSON: json).nativeKey {
                return preKey
            }
            return CodexAccountIdentity(credential: credential).nativeKey
        }()

        // Always commit confirmed Codex OAuth replay protection even if callers cancelled or switched away;
        // quota publication remains strictly gated on a non-cancelled matching flight below.
        if providerId == "codex" {
            for entry in burnedRefreshChains {
                let targetIdentityKey = entry.identityKey ?? effectiveCodexIdentityKey ?? expectedCodexNativeKey
                if let targetIdentityKey {
                    codexNativeBurnedRefreshChainsByKey[targetIdentityKey, default: []].insert(entry.chain)
                }
                if credentialStillRegistered,
                   entry.identityKey == nil || effectiveCodexIdentityKey == entry.identityKey {
                    codexBurnedRefreshChainsByKey[key, default: []].insert(entry.chain)
                }
            }
            if credential.authMethod == .authFile,
               let unpersistedMint,
               let consumedDiskData = unpersistedMint.consumedDiskData,
               Self.sameCodexTokenMaterial(FileManager.default.contents(atPath: unpersistedMint.path), consumedDiskData) {
                let targetIdentityKey = unpersistedMint.identityKey ?? effectiveCodexIdentityKey ?? expectedCodexNativeKey
                let credentialMatchesConsumedIdentity = credentialStillRegistered
                    && (targetIdentityKey == nil || effectiveCodexIdentityKey == targetIdentityKey)
                if let burnedChain = unpersistedMint.burnedChain {
                    if let targetIdentityKey {
                        codexNativeBurnedRefreshChainsByKey[targetIdentityKey, default: []].insert(burnedChain)
                    }
                    if credentialMatchesConsumedIdentity {
                        codexBurnedRefreshChainsByKey[key, default: []].insert(burnedChain)
                    }
                }
                let canPublishQuota = !flight.isCancelledResult
                    && !staleCodexSwitch
                    && result.summary?.errorCode != "local_only_unavailable"
                    && result.summary?.errorCode != "codex_active_switched"
                    && result.summary?.errorCode != "account_paused"
                    && credentialMatchesConsumedIdentity
                if !canPublishQuota {
                    let isDistinctConsumedPath = AccountCredentialStore.normalizedAuthFilePath(unpersistedMint.path)
                        != AccountCredentialStore.normalizedAuthFilePath(credential.credential)
                    let recordVersion = isDistinctConsumedPath
                        ? effectivePreVersion
                        : credentialVersion(credentialPath: credential.credential, contents: consumedDiskData)
                    let consumedTokenFP = CodexCredentialPolicy.credentialTokenFingerprint(data: consumedDiskData)
                    let credentialTokenFP = isDistinctConsumedPath
                        ? CodexCredentialPolicy.credentialTokenFingerprint(data: preCredentialData)
                        : consumedTokenFP
                    if credentialMatchesConsumedIdentity {
                        let existing = codexBackoffByKey[key]
                        let hasPublishedStop = existing?.isTerminalStop == true
                            && existing?.suppressCacheProjection == false
                            && existing?.consumedTokenFingerprint == consumedTokenFP
                        if !hasPublishedStop {
                            codexBackoffByKey[key] = CodexBackoffRecord(
                                backoffUntil: nil,
                                isTerminalStop: true,
                                result: unpersistedAuthFailureResult(provider: provider, credential: credential),
                                version: recordVersion,
                                credentialTokenFingerprint: credentialTokenFP,
                                consumedPath: unpersistedMint.path,
                                consumedTokenFingerprint: consumedTokenFP,
                                suppressCacheProjection: true
                            )
                        }
                    }
                    if let targetIdentityKey,
                       let codexHomeDirectory,
                       AccountCredentialStore.normalizedAuthFilePath(unpersistedMint.path)
                        == AccountCredentialStore.normalizedAuthFilePath(
                            CodexQuotaPollingPolicy.nativeAuthFileURL(homeDirectory: codexHomeDirectory).path
                        ) {
                        let existingNative = codexNativeBackoffByKey[targetIdentityKey]
                        let hasPublishedNativeStop = existingNative?.isTerminalStop == true
                            && existingNative?.suppressCacheProjection == false
                            && existingNative?.consumedTokenFingerprint == consumedTokenFP
                        if !hasPublishedNativeStop {
                            codexNativeBackoffByKey[targetIdentityKey] = CodexBackoffRecord(
                                backoffUntil: nil,
                                isTerminalStop: true,
                                result: unpersistedNativeAuthFailureResult(
                                    provider: provider,
                                    nativePath: unpersistedMint.path,
                                    identityKey: targetIdentityKey
                                ),
                                version: credentialVersion(credentialPath: unpersistedMint.path, contents: consumedDiskData),
                                credentialTokenFingerprint: credentialTokenFP ?? consumedTokenFP,
                                consumedPath: unpersistedMint.path,
                                consumedTokenFingerprint: consumedTokenFP,
                                suppressCacheProjection: true
                            )
                        }
                    }
                    if let codexHomeDirectory,
                       let consumedTokenFP,
                       let guardKey = codexGuardKey(identityKey: targetIdentityKey, credentialPath: unpersistedMint.path) {
                        let existingPublished = (codexBackoffByKey[key]?.isTerminalStop == true
                            && codexBackoffByKey[key]?.suppressCacheProjection == false
                            && codexBackoffByKey[key]?.consumedTokenFingerprint == consumedTokenFP)
                            || (targetIdentityKey.flatMap { codexNativeBackoffByKey[$0] }.map {
                                $0.isTerminalStop && !$0.suppressCacheProjection && $0.consumedTokenFingerprint == consumedTokenFP
                            } ?? false)
                        if !existingPublished {
                            var fingerprints: Set<String> = [consumedTokenFP]
                            if let credentialTokenFP { fingerprints.insert(credentialTokenFP) }
                            let burnedRecord = unpersistedMint.burnedChain.map {
                                CodexRefreshGuardStore.BurnedChainRecord(
                                    refreshTokenDigest: $0.refreshTokenDigest,
                                    accessTokenDigest: $0.accessTokenDigest
                                )
                            }
                            CodexRefreshGuardStore.updateUnpersistedStop(
                                homeDirectory: codexHomeDirectory,
                                identityKey: guardKey,
                                consumedPath: unpersistedMint.path,
                                consumedTokenFingerprint: consumedTokenFP,
                                credentialTokenFingerprints: fingerprints,
                                burnedChain: burnedRecord,
                                errorCode: "auth_persist_failed",
                                errorMessage: "Refreshed Codex credentials could not be saved to disk. Fix auth file permissions or sign in again before refreshing.",
                                suppressCacheProjection: true,
                                preserveExistingStopMessage: true
                            )
                        }
                    }
                }
            }
        }

        if !flight.isCancelledResult,
           !staleCodexSwitch,
           result.summary?.errorCode != "local_only_unavailable",
           result.summary?.errorCode != "codex_active_switched",
           result.summary?.errorCode != "account_paused" {
            let codexIdentityKey = effectiveCodexIdentityKey
            if providerId == "codex",
               credential.authMethod == .authFile,
               let unpersistedMint {
                if let consumedDiskData = unpersistedMint.consumedDiskData,
                   Self.sameCodexTokenMaterial(FileManager.default.contents(atPath: unpersistedMint.path), consumedDiskData),
                   credentialStillRegistered,
                   unpersistedMint.identityKey == nil || codexIdentityKey == unpersistedMint.identityKey {
                    let isDistinctConsumedPath = AccountCredentialStore.normalizedAuthFilePath(unpersistedMint.path)
                        != AccountCredentialStore.normalizedAuthFilePath(credential.credential)
                    let recordVersion = isDistinctConsumedPath
                        ? effectivePreVersion
                        : credentialVersion(credentialPath: credential.credential, contents: consumedDiskData)
                    let consumedTokenFP = CodexCredentialPolicy.credentialTokenFingerprint(data: consumedDiskData)
                    let credentialTokenFP = isDistinctConsumedPath
                        ? CodexCredentialPolicy.credentialTokenFingerprint(data: preCredentialData)
                        : consumedTokenFP
                    let recordedResult = (result.ok || result.summary?.errorCode == "timeout")
                        ? Self.unpersistedAuthResult(from: result)
                        : result
                    codexBackoffByKey[key] = CodexBackoffRecord(
                        backoffUntil: nil,
                        isTerminalStop: true,
                        result: recordedResult,
                        version: recordVersion,
                        credentialTokenFingerprint: credentialTokenFP,
                        consumedPath: unpersistedMint.path,
                        consumedTokenFingerprint: consumedTokenFP
                    )
                    if let codexIdentityKey,
                       let codexHomeDirectory,
                       AccountCredentialStore.normalizedAuthFilePath(unpersistedMint.path)
                        == AccountCredentialStore.normalizedAuthFilePath(
                            CodexQuotaPollingPolicy.nativeAuthFileURL(homeDirectory: codexHomeDirectory).path
                        ) {
                        codexNativeBackoffByKey[codexIdentityKey] = CodexBackoffRecord(
                            backoffUntil: nil,
                            isTerminalStop: true,
                            result: projectedNativeCodexBackoffResult(
                                recordedResult,
                                nativePath: unpersistedMint.path,
                                identityKey: codexIdentityKey
                            ),
                            version: credentialVersion(credentialPath: unpersistedMint.path, contents: consumedDiskData),
                            credentialTokenFingerprint: credentialTokenFP ?? consumedTokenFP,
                            consumedPath: unpersistedMint.path,
                            consumedTokenFingerprint: consumedTokenFP
                        )
                    }
                    if let codexHomeDirectory,
                       let consumedTokenFP,
                       let guardKey = codexGuardKey(
                           identityKey: unpersistedMint.identityKey ?? codexIdentityKey,
                           credentialPath: unpersistedMint.path
                       ) {
                        var fingerprints: Set<String> = [consumedTokenFP]
                        if let credentialTokenFP { fingerprints.insert(credentialTokenFP) }
                        let burnedRecord = unpersistedMint.burnedChain.map {
                            CodexRefreshGuardStore.BurnedChainRecord(
                                refreshTokenDigest: $0.refreshTokenDigest,
                                accessTokenDigest: $0.accessTokenDigest
                            )
                        }
                        CodexRefreshGuardStore.updateUnpersistedStop(
                            homeDirectory: codexHomeDirectory,
                            identityKey: guardKey,
                            consumedPath: unpersistedMint.path,
                            consumedTokenFingerprint: consumedTokenFP,
                            credentialTokenFingerprints: fingerprints,
                            burnedChain: burnedRecord,
                            errorCode: recordedResult.summary?.errorCode ?? "auth_persist_failed",
                            errorMessage: recordedResult.error
                                ?? recordedResult.summary?.headline.secondary
                                ?? "Refreshed Codex credentials could not be saved to disk. Fix auth file permissions or sign in again before refreshing.",
                            suppressCacheProjection: false
                        )
                    }
                    lastCredentialResults[key] = (recordedResult, recordVersion)
                    recentCredentials.removeValue(forKey: key)
                }
            } else {
                // Only advance cached file version using bytes this request itself wrote or adopted;
                // external replacements keep preVersion so the next read sees a cache miss.
                let decisiveBytes: Data?
                if case .fileBytes(let data) = provenance {
                    decisiveBytes = data
                } else {
                    decisiveBytes = writtenData
                }
                let storedVersion = decisiveBytes.map {
                    credentialVersion(credentialPath: credential.credential, contents: $0)
                } ?? effectivePreVersion
                let now = nowProvider()
                if providerId == "antigravity" && !flightKey.localOnly {
                    recordAntigravityRemoteOutcome(key: key, version: storedVersion, result: result, at: now)
                }
                let code = result.summary?.errorCode
                if result.ok && credentialStillRegistered {
                    if providerId == "codex" {
                        codexBackoffByKey.removeValue(forKey: key)
                        if let codexIdentityKey, let nativeBackoff = codexNativeBackoffByKey[codexIdentityKey] {
                            let preserveUnchangedNativeStop: Bool = {
                                guard nativeBackoff.isTerminalStop,
                                      let consumedPath = nativeBackoff.consumedPath,
                                      let expectedFP = nativeBackoff.consumedTokenFingerprint else {
                                    return false
                                }
                                return !isCodexConsumedFileChanged(
                                    path: consumedPath,
                                    expectedFingerprint: expectedFP,
                                    identityKey: codexIdentityKey,
                                    codexHomeDirectory: codexHomeDirectory
                                )
                            }()
                            if !preserveUnchangedNativeStop {
                                codexNativeBackoffByKey.removeValue(forKey: codexIdentityKey)
                            }
                        }
                        if let codexHomeDirectory,
                           let guardKey = codexGuardKey(
                               identityKey: codexIdentityKey,
                               credentialPath: credential.authMethod == .authFile ? credential.credential : nil
                           ) {
                            CodexRefreshGuardStore.clearUnpersistedStopIfConsumedChanged(
                                homeDirectory: codexHomeDirectory,
                                identityKey: guardKey
                            )
                        }
                    }
                    recentCredentials[key] = (now, result, storedVersion)
                    lastCredentialResults[key] = (result, storedVersion)
                    if QuotaSnapshotStore.supportedProviders.contains(providerId.lowercased()) {
                        _ = snapshotStore?.save(result: result, credential: credential)
                    }
                } else if code == "tos_violation" {
                    recentCredentials[key] = (now, result, storedVersion)
                    lastCredentialResults[key] = (result, storedVersion)
                    if providerId == "codex" && credentialStillRegistered {
                        codexBackoffByKey[key] = CodexBackoffRecord(
                            backoffUntil: nil,
                            isTerminalStop: true,
                            result: result,
                            version: storedVersion
                        )
                    }
                } else if providerId == "codex", let code, credentialStillRegistered {
                    if Self.codexPermanentStopCodes.contains(code) {
                        codexBackoffByKey[key] = CodexBackoffRecord(
                            backoffUntil: nil,
                            isTerminalStop: true,
                            result: result,
                            version: storedVersion
                        )
                        lastCredentialResults[key] = (result, storedVersion)
                    } else if Self.codexBackoffCodes.contains(code) {
                        codexBackoffByKey[key] = CodexBackoffRecord(
                            backoffUntil: now.addingTimeInterval(Self.codexBackoffDuration(for: result)),
                            isTerminalStop: false,
                            result: result,
                            version: storedVersion
                        )
                    }
                } else if providerId == "antigravity",
                          let code, Self.antigravityPermanentStopCodes.contains(code),
                          credentialStillRegistered {
                    lastCredentialResults[key] = (result, storedVersion)
                }
            }
        }
        // Bound stale entries when credentials are removed from the vault.
        let currentIDs = Set(credentialStore.loadCredentials(for: providerId).map { "\(providerId):\($0.id)" })
        let now = nowProvider()
        recentCredentials = recentCredentials.filter {
            ($0.value.1.summary?.errorCode == "tos_violation" && (currentIDs.contains($0.key) || !$0.key.hasPrefix(providerId + ":")))
                || now.timeIntervalSince($0.value.0) < 90
        }
        lastCredentialResults = lastCredentialResults.filter {
            currentIDs.contains($0.key) || !$0.key.hasPrefix(providerId + ":")
        }
        if providerId == "antigravity" {
            antigravityTrickleByKey = antigravityTrickleByKey.filter { currentIDs.contains($0.key) }
        } else if providerId == "codex" {
            codexBackoffByKey = codexBackoffByKey.filter { currentIDs.contains($0.key) }
            codexBurnedRefreshChainsByKey = codexBurnedRefreshChainsByKey.filter { currentIDs.contains($0.key) }
        }
    }

    private enum FlightReservation<Value: Sendable> { case completed(Value), wait(SingleFlight<Value>, UUID) }
    private func reserveFlight<Key: Hashable, Value: Sendable>(
        in storage: inout [Key: SingleFlight<Value>],
        key: Key,
        work: @escaping @Sendable () async -> Value,
        onCreate: ((SingleFlight<Value>) -> Void)? = nil,
        onFinish: @escaping @Sendable (SingleFlight<Value>, Value) async -> Void
    ) -> FlightReservation<Value> {
        if let existing = storage[key] {
            switch existing.reserveWaiter() {
            case .completed(let value): return .completed(value)
            case .reserved(let id): return .wait(existing, id)
            case .unavailable: break
            }
        }
        let created = SingleFlight(work: work, onFinish: onFinish)
        storage[key] = created
        onCreate?(created)
        switch created.reserveWaiter() {
        case .completed(let value): return .completed(value)
        case .reserved(let id): return .wait(created, id)
        case .unavailable: preconditionFailure("New single-flight cannot be unavailable before reservation")
        }
    }

    private func performFetchWithCredential(
        provider: any ProviderFetcher,
        credentialProvider: any CredentialAcceptingProvider,
        credential: AccountCredential,
        localOnly: Bool = false
    ) async -> ProviderResult {
        let label = credential.accountLabel?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank
        let fallbackAccountId = resolveAccountIdFromCredential(credential) ?? label ?? credential.id
        let uniqueId = "\(provider.id):cred:\(credential.id)"

        guard isCredentialEligibleForDispatch(providerId: provider.id, credential: credential) else {
            return credentialFailure(
                provider: provider,
                credential: credential,
                error: ProviderError("account_paused", "Account was paused or removed before dispatch.")
            )
        }
        do {
            let usage = try await performCredentialFetch(
                credentialProvider: credentialProvider,
                credential: credential,
                label: label,
                fallbackAccountId: fallbackAccountId,
                localOnly: localOnly
            )
            return buildCredentialSuccess(provider: provider, usage: usage, credential: credential, uniqueId: uniqueId, label: label)
        } catch {
            let redactedError = SensitiveDataRedactor.redactedDescription(for: error)
            engineLog.warning("\(provider.id) credential-backed fetch failed: \(redactedError)")
            guard isCredentialEligibleForDispatch(providerId: provider.id, credential: credential) else {
                return credentialFailure(
                    provider: provider,
                    credential: credential,
                    error: ProviderError("account_paused", "Account was paused or removed before retry.")
                )
            }
            if !localOnly,
               !(error is CancellationError),
               !Self.terminalErrorCodes.contains((error as? ProviderError)?.code ?? ""),
               let refreshed = await refreshFromSourceAndRetry(
                provider: provider, credentialProvider: credentialProvider, credential: credential,
                uniqueId: uniqueId, label: label, fallbackAccountId: fallbackAccountId
            ) {
                return refreshed
            }

            return credentialFailure(provider: provider, credential: credential, error: error)
        }
    }

    private func credentialFailure(provider: any ProviderFetcher, credential: AccountCredential, error: Error) -> ProviderResult {
        let label = credential.accountLabel?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank
        let fallbackAccountId = resolveAccountIdFromCredential(credential) ?? label ?? credential.id
        let uniqueId = "\(provider.id):cred:\(credential.id)"
        let redactedError = SensitiveDataRedactor.redactedDescription(for: error)
        var summary = UsageNormalizer.errorSummary(provider: provider, error: error)
        summary.id = uniqueId
        summary.providerId = provider.id
        summary.accountId = fallbackAccountId
        summary.accountLabel = label
        if provider.id == "codex" {
            summary.accountLabel = CodexAccountIdentity(credential: credential).email ?? label
            summary.workspaceUserId = CodexAccountIdentity(credential: credential).userId
        }
        summary.sourceFilePath = credentialSourceFilePath(for: credential)

        return ProviderResult(
            id: uniqueId,
            providerId: provider.id,
            accountId: fallbackAccountId,
            ok: false,
            summary: summary,
            error: redactedError
        )
    }

    private func requiresAntigravityProjectMatch(for credential: AccountCredential) -> Bool {
        guard let targetEmail = normalizedCredentialEmail(for: credential) else {
            return true
        }
        var matchingCount = 0
        for candidate in credentialStore.loadCredentials(for: "antigravity") {
            guard isCredentialEligibleForDispatch(providerId: "antigravity", credential: candidate),
                  normalizedCredentialEmail(for: candidate) == targetEmail else {
                continue
            }
            matchingCount += 1
            if matchingCount > 1 {
                return true
            }
        }
        return false
    }

    private func performCredentialFetch(
        credentialProvider: any CredentialAcceptingProvider,
        credential: AccountCredential,
        label: String?,
        fallbackAccountId: String,
        localOnly: Bool = false
    ) async throws -> ProviderUsage {
        var usage: ProviderUsage
        if let antigravityProvider = credentialProvider as? AntigravityProvider {
            let requireProjectMatch = requiresAntigravityProjectMatch(for: credential)
            usage = try await withTimeout(seconds: Self.timeoutSeconds(for: credentialProvider)) {
                try await antigravityProvider.fetchUsage(
                    with: credential,
                    localOnly: localOnly,
                    requireProjectMatch: requireProjectMatch
                )
            }
        } else if credentialProvider is CodexProvider {
            usage = try await credentialProvider.fetchUsage(with: credential)
        } else {
            usage = try await withTimeout(seconds: Self.timeoutSeconds(for: credentialProvider)) {
                try await credentialProvider.fetchUsage(with: credential)
            }
        }
        if credentialProvider.id != "claude-subscription", usage.accountEmail?.nilIfBlank == nil { usage.accountEmail = label }
        if usage.accountName?.nilIfBlank == nil { usage.accountName = label }
        if usage.usageAccountId?.nilIfBlank == nil { usage.usageAccountId = fallbackAccountId }
        usage.extra["credentialId"] = AnyCodable(credential.id)
        return usage
    }

    private func buildCredentialSuccess(
        provider: any ProviderFetcher,
        usage: ProviderUsage,
        credential: AccountCredential,
        uniqueId: String,
        label: String?
    ) -> ProviderResult {
        credentialStore.updateLastUsed(credential, codexIdentity: provider.id == "codex"
            ? CodexAccountIdentity(accountId: usage.usageAccountId, userId: usage.extra["userId"]?.value as? String, email: usage.accountEmail)
            : nil)

        var summary = UsageNormalizer.normalize(provider: provider, usage: usage)
        summary.id = uniqueId
        summary.providerId = provider.id
        summary.accountId = usage.usageAccountId
        if summary.accountLabel?.nilIfBlank == nil {
            summary.accountLabel = label
        }
        // Multi-workspace identity anchor: ensure the credential-backed summary
        // carries the same sourceFilePath the automatic scan would produce, so
        // the two branches converge on one identityKey in mergeResults. Without
        // this, Codex would show the same workspace twice (one auto, one cred).
        if summary.sourceFilePath?.nilIfBlank == nil {
            summary.sourceFilePath = credentialSourceFilePath(for: credential)
        }

        return ProviderResult(
            id: uniqueId,
            providerId: provider.id,
            accountId: usage.usageAccountId,
            ok: true,
            usage: usage,
            summary: summary
        )
    }

    private func refreshFromSourceAndRetry(
        provider: any ProviderFetcher,
        credentialProvider: any CredentialAcceptingProvider,
        credential: AccountCredential,
        uniqueId: String,
        label: String?,
        fallbackAccountId: String
    ) async -> ProviderResult? {
        guard isCredentialEligibleForDispatch(providerId: provider.id, credential: credential) else { return nil }
        guard credential.authMethod == .authFile else { return nil }
        guard provider.id != "codex", provider.id != "gemini", provider.id != "kiro" else { return nil }
        let sourcePath = credential.metadata["sourcePath"]?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !sourcePath.isEmpty else { return nil }

        let sourceExpanded = NSString(string: sourcePath).expandingTildeInPath
        let credentialPath = NSString(string: credential.credential).expandingTildeInPath

        guard sourceExpanded != credentialPath,
              FileManager.default.fileExists(atPath: sourceExpanded),
              let sourceData = FileManager.default.contents(atPath: sourceExpanded) else {
            return nil
        }
        let copiedData = FileManager.default.contents(atPath: credentialPath)
        guard sourceData != copiedData else { return nil }

        guard isCredentialEligibleForDispatch(providerId: provider.id, credential: credential) else { return nil }
        let destinationURL = URL(fileURLWithPath: credentialPath)
        do {
            try sourceData.write(to: destinationURL, options: .atomic)
            CredentialWriteRecorder.current?.record(url: destinationURL, data: sourceData)
        } catch {
            return nil
        }

        do {
            let usage = try await performCredentialFetch(
                credentialProvider: credentialProvider, credential: credential,
                label: label, fallbackAccountId: fallbackAccountId
            )
            return buildCredentialSuccess(
                provider: provider, usage: usage, credential: credential,
                uniqueId: uniqueId, label: label
            )
        } catch let error as ProviderError where Self.terminalErrorCodes.contains(error.code) {
            return credentialFailure(provider: provider, credential: credential, error: error)
        } catch {
            return nil
        }
    }

    private func resolveAccountIdFromCredential(_ credential: AccountCredential) -> String? {
        if let metadataId = credential.metadata["accountId"]?.nilIfBlank {
            return metadataId
        }
        guard credential.authMethod == .authFile else { return nil }
        let path = NSString(string: credential.credential).expandingTildeInPath
        guard let data = FileManager.default.contents(atPath: path),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let tokens = json["tokens"] as? [String: Any] ?? [:]
        return (tokens["account_id"] as? String)?.nilIfBlank
            ?? (tokens["accountId"] as? String)?.nilIfBlank
            ?? (json["account_id"] as? String)?.nilIfBlank
            ?? (json["accountId"] as? String)?.nilIfBlank
    }

    /// Resolve the on-disk auth file path a credential points to, if any.
    /// Used so multi-workspace providers (Codex) can surface the same
    /// sourceFilePath on credential-backed and automatic-scan results, letting
    /// mergeResults dedupe them. Returns nil for non-authFile credentials.
    private func credentialSourceFilePath(for credential: AccountCredential) -> String? {
        guard credential.authMethod == .authFile else { return nil }
        // Codex 原始路径可被后续登录复用；监控绑定实际托管副本，不绑定共享入口。
        if credential.providerId == "codex" { return credential.credential.nilIfBlank }
        if let original = credential.metadata["sourcePath"]?.nilIfBlank {
            return original
        }
        return credential.credential.nilIfBlank
    }

    private func fetchMultiAccount(provider: MultiAccountProviderFetcher, excludingNativeKeys: Set<String> = []) async -> [ProviderResult] {
        let start = Date()
        let accountResults: [AccountFetchResult]
        if let codex = provider as? CodexProvider {
            accountResults = await codex.fetchAllAccounts(excludingNativeKeys: excludingNativeKeys)
        } else {
            accountResults = await withTimeout(seconds: Self.timeoutSeconds * 2) { await provider.fetchAllAccounts() } ?? []
        }

        if provider.id == "codex", !excludingNativeKeys.isEmpty, accountResults.isEmpty { return [] }
        if accountResults.isEmpty {
            let elapsed = Date().timeIntervalSince(start)
            engineLog.debug("✗ \(provider.id): \(String(format: "%.0f", elapsed * 1000))ms - no auto-discovered accounts")
            let summary = UsageNormalizer.errorSummary(
                provider: provider,
                error: ProviderError("not_logged_in", "No accounts found for \(provider.displayName)")
            )
            return [ProviderResult(id: provider.id, ok: false, summary: summary, error: "No accounts found")]
        }

        let elapsed = Date().timeIntervalSince(start)
        engineLog.debug("✓ \(provider.id): \(String(format: "%.0f", elapsed * 1000))ms [\(accountResults.count) accounts]")

        let results = accountResults.map { providerResult(from: $0, provider: provider) }

        let deduplicated = mergeResults(
            automatic: results,
            credentialBacked: [],
            provider: provider
        )

        if deduplicated.count != results.count {
            engineLog.debug("\(provider.id): deduplicated \(results.count - deduplicated.count) duplicate account result(s)")
        }

        return deduplicated
    }

    private func providerResult(from fetchResult: AccountFetchResult, provider: any ProviderFetcher) -> ProviderResult {
        let acctId = fetchResult.accountId
        let uniqueId: String
        if let path = fetchResult.sourceFilePath?.nilIfBlank {
            let normalized = AccountCredentialStore.normalizedAuthFilePath(path)
            uniqueId = "\(provider.id):auto:\(acctId):path:\(normalized)"
        } else {
            uniqueId = "\(provider.id):auto:\(acctId)"
        }
        switch fetchResult.result {
        case .success(let rawUsage):
            var usage = rawUsage
            let effectiveId = usage.usageAccountId?.nilIfBlank ?? acctId
            usage.usageAccountId = effectiveId
            var summary = UsageNormalizer.normalize(provider: provider, usage: usage)
            summary.id = uniqueId
            summary.providerId = provider.id
            summary.accountId = effectiveId
            summary.sourceFilePath = fetchResult.sourceFilePath ?? usage.source?.roots?.first
            return ProviderResult(
                id: uniqueId,
                providerId: provider.id,
                accountId: effectiveId,
                ok: true,
                usage: usage,
                summary: summary
            )
        case .failure(let error):
            var summary = UsageNormalizer.errorSummary(provider: provider, error: error)
            summary.id = uniqueId
            summary.providerId = provider.id
            summary.accountId = acctId
            summary.sourceFilePath = fetchResult.sourceFilePath
            summary.workspaceUserId = fetchResult.workspaceUserId
            if let label = fetchResult.accountLabel {
                summary.accountLabel = label
            }
            return ProviderResult(
                id: uniqueId,
                providerId: provider.id,
                accountId: acctId,
                ok: false,
                summary: summary,
                error: SensitiveDataRedactor.redactedDescription(for: error)
            )
        }
    }

    func mergeResults(
        automatic: [ProviderResult],
        credentialBacked: [ProviderResult],
        provider: any ProviderFetcher
    ) -> [ProviderResult] {
        var mergedByKey: [String: ProviderResult] = [:]
        var orderedKeys: [String] = []
        let shouldDropGenericAutomaticError = !credentialBacked.isEmpty

        for result in automatic + credentialBacked {
            if shouldDropGenericAutomaticError && isGenericAvailabilityError(result, providerId: provider.id) {
                continue
            }

            let key = identityKey(for: result, providerId: provider.id)
            if let existing = mergedByKey[key] {
                if shouldPrefer(result, over: existing) {
                    mergedByKey[key] = result
                }
            } else {
                mergedByKey[key] = result
                orderedKeys.append(key)
            }
        }

        let autoIdentityKeys = Set(automatic.map { identityKey(for: $0, providerId: provider.id) })

        return orderedKeys.compactMap { key -> ProviderResult? in
            guard let result = mergedByKey[key] else { return nil }
            if result.ok { return result }
            // 另一个成员仍正常，不代表这个成员的失败凭据可以从列表消失。
            if provider.id == "codex" { return result }
            guard result.id.contains(":cred:"), !autoIdentityKeys.isEmpty else { return result }
            let credKey = identityKey(for: result, providerId: provider.id)
            if autoIdentityKeys.contains(credKey) { return result }
            let msg = (result.error ?? "").lowercased()
            if msg.contains("unauthorized") || msg.contains("invalid or expired")
                || msg.contains("not_logged_in") || msg.contains("missing_token") {
                return nil
            }
            return result
        }
    }

    private func identityKeys(for result: ProviderResult, providerId: String) -> Set<String> {
        var keys: Set<String> = [identityKey(for: result, providerId: providerId)]
        if let path = result.summary?.sourceFilePath?.nilIfBlank {
            keys.insert("\(providerId):path:\(AccountCredentialStore.normalizedAuthFilePath(path))")
        }
        if let credentialId = extractCredentialId(from: result.id) {
            keys.insert("\(providerId):cred:\(credentialId)")
        }
        return keys
    }

    private func identityKey(for result: ProviderResult, providerId: String) -> String {
        // Multi-workspace: Codex native identity is accountId + userId (same as
        // AccountCredentialStore). Path-first incorrectly keeps AuthImports copies
        // of ~/.codex/auth.json as a second card. Fall back to path / cred only
        // when native components are incomplete.
        if AccountCredentialStore.isMultiWorkspace(providerId) {
            if providerId.lowercased() == "codex" {
                let identity = codexIdentity(for: result)
                let fallback: String
                if let credentialId = extractCredentialId(from: result.id) {
                    fallback = "cred:\(credentialId)"
                } else if let path = result.summary?.sourceFilePath?.nilIfBlank {
                    fallback = "path:\(AccountCredentialStore.normalizedAuthFilePath(path))"
                } else {
                    fallback = "result:\(result.id)"
                }
                return identity.key(fallback: fallback)
            }

            if let path = result.summary?.sourceFilePath?.nilIfBlank {
                let normalized = AccountCredentialStore.normalizedAuthFilePath(path)
                return "\(providerId):path:\(normalized)"
            }
            if let credentialId = extractCredentialId(from: result.id) {
                return "\(providerId):cred:\(credentialId)"
            }
            return "\(providerId):generic:\(result.id)"
        }

        if let accountId = normalizedIdentity(result.resultAccountId)
            ?? normalizedIdentity(result.summary?.accountId)
            ?? normalizedIdentity(result.usage?.usageAccountId) {
            return "\(providerId):id:\(accountId)"
        }

        if let label = normalizedIdentity(result.summary?.accountLabel)
            ?? normalizedIdentity(result.usage?.accountEmail)
            ?? normalizedIdentity(result.usage?.accountLogin)
            ?? normalizedIdentity(result.usage?.accountName) {
            return "\(providerId):label:\(label)"
        }

        return "\(providerId):generic:\(result.id)"
    }

    private func codexIdentity(for result: ProviderResult) -> CodexAccountIdentity {
        CodexAccountIdentity(
            accountId: result.resultAccountId ?? result.summary?.accountId ?? result.usage?.usageAccountId,
            userId: result.summary?.workspaceUserId ?? result.usage?.extra["userId"]?.value as? String,
            email: result.usage?.accountEmail ?? result.summary?.accountLabel
        )
    }

    func codexResultsShareIdentity(_ lhs: ProviderResult, _ rhs: ProviderResult) -> Bool {
        let left = codexIdentity(for: lhs)
        let right = codexIdentity(for: rhs)
        guard !left.conflicts(with: right) else { return false }
        if left.matches(right) { return true }
        if let lhsCredential = extractCredentialId(from: lhs.id),
           let rhsCredential = extractCredentialId(from: rhs.id) {
            return lhsCredential == rhsCredential
        }
        guard let lhsPath = lhs.summary?.sourceFilePath, let rhsPath = rhs.summary?.sourceFilePath else { return false }
        return AccountCredentialStore.normalizedAuthFilePath(lhsPath) == AccountCredentialStore.normalizedAuthFilePath(rhsPath)
    }

    private func extractCredentialId(from resultId: String) -> String? {
        guard let range = resultId.range(of: ":cred:") else { return nil }
        return String(resultId[range.upperBound...]).nilIfBlank
    }

    private func normalizedIdentity(_ value: String?) -> String? {
        value?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .nilIfBlank
    }

    private func isPlaceholderIdentity(_ value: String?) -> Bool {
        let norm = normalizedIdentity(value)
        return norm == nil || norm == "default"
    }

    private func isGenericAvailabilityError(_ result: ProviderResult, providerId: String) -> Bool {
        guard !result.ok,
              result.providerId == providerId,
              isPlaceholderIdentity(result.resultAccountId),
              isPlaceholderIdentity(result.summary?.accountId),
              normalizedIdentity(result.summary?.accountLabel) == nil,
              normalizedIdentity(result.usage?.accountEmail) == nil else {
            return false
        }

        let message = (result.error ?? result.summary?.headline.secondary ?? "").lowercased()
        return message.contains("no accounts found")
            || message.contains("not logged in")
            || message.contains("not_logged_in")
            || message.contains("no valid")
    }

    private func shouldPrefer(_ candidate: ProviderResult, over existing: ProviderResult) -> Bool {
        if candidate.ok != existing.ok {
            return candidate.ok
        }

        let candidateScore = detailScore(for: candidate)
        let existingScore = detailScore(for: existing)
        if candidateScore != existingScore {
            return candidateScore > existingScore
        }

        return candidate.id < existing.id
    }

    private func detailScore(for result: ProviderResult) -> Int {
        var score = 0
        if normalizedIdentity(result.resultAccountId) != nil || normalizedIdentity(result.summary?.accountId) != nil {
            score += 2
        }
        if normalizedIdentity(result.summary?.accountLabel) != nil
            || normalizedIdentity(result.usage?.accountEmail) != nil
            || normalizedIdentity(result.usage?.accountName) != nil {
            score += 1
        }
        return score
    }
}

private extension String {
    var nilIfBlank: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

// MARK: - Timeout Helpers

func withTimeout<T: Sendable>(seconds: Double, operation: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await operation() }
        group.addTask {
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            throw ProviderError("timeout", "Operation timed out after \(Int(seconds))s")
        }
        guard let result = try await group.next() else {
            group.cancelAll()
            throw ProviderError("timeout", "Operation ended without a result.")
        }
        group.cancelAll()
        return result
    }
}

func withTimeout<T: Sendable>(seconds: Double, operation: @escaping @Sendable () async -> T) async -> T? {
    await withTaskGroup(of: T?.self) { group in
        group.addTask { await operation() }
        group.addTask {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            return nil
        }
        if let result = await group.next() ?? nil {
            group.cancelAll()
            return result
        }
        group.cancelAll()
        return nil
    }
}

/// Decouples individual caller cancellation from shared single-flight tasks;
/// the underlying task is cancelled only when every waiter has cancelled.
private final class SingleFlight<Value: Sendable>: @unchecked Sendable {
    enum Reservation { case completed(Value), reserved(UUID), unavailable }

    private let lock = NSLock()
    let task: Task<Value, Never>
    private var _completionTask: Task<Value, Never>?
    private var waiters: [UUID: CheckedContinuation<Value, Never>] = [:]
    private var activeWaiters: Set<UUID> = []
    private var cancelledWaiters: Set<UUID> = []
    private var completedValue: Value?
    private var invalidated = false

    var completionTask: Task<Value, Never> {
        lock.lock(); defer { lock.unlock() }
        return _completionTask ?? task
    }

    var isCancelledResult: Bool {
        lock.lock(); defer { lock.unlock() }
        return invalidated || task.isCancelled
    }

    init(work: @escaping @Sendable () async -> Value,
         onFinish: @escaping @Sendable (SingleFlight<Value>, Value) async -> Void) {
        let workTask = Task { await work() }
        self.task = workTask
        let done = Task {
            let value = await workTask.value
            // Commit actor cache/state before resuming any waiters or queued lane followers.
            await onFinish(self, value)
            self.finish(value)
            return value
        }
        lock.lock()
        if completedValue == nil {
            self._completionTask = done
        }
        lock.unlock()
    }

    func reserveWaiter() -> Reservation {
        lock.lock(); defer { lock.unlock() }
        guard !invalidated else { return .unavailable }
        if let completedValue { return .completed(completedValue) }
        let id = UUID()
        activeWaiters.insert(id)
        return .reserved(id)
    }

    func wait(waiterID: UUID, onCancelledValue: @escaping @Sendable () -> Value) async -> Value {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                lock.lock()
                if let completedValue {
                    activeWaiters.remove(waiterID)
                    lock.unlock()
                    continuation.resume(returning: completedValue)
                    return
                }
                if cancelledWaiters.remove(waiterID) != nil || Task.isCancelled {
                    let hadActive = activeWaiters.remove(waiterID) != nil
                    let cancelTask = hadActive && activeWaiters.isEmpty
                    if cancelTask { invalidated = true }
                    lock.unlock()
                    if cancelTask { task.cancel() }
                    continuation.resume(returning: onCancelledValue())
                    return
                }
                waiters[waiterID] = continuation
                lock.unlock()
            }
        } onCancel: {
            lock.lock()
            guard completedValue == nil else { lock.unlock(); return }
            let hadActive = activeWaiters.remove(waiterID) != nil
            let continuation = waiters.removeValue(forKey: waiterID)
            if continuation == nil && hadActive { cancelledWaiters.insert(waiterID) }
            let cancelTask = hadActive && activeWaiters.isEmpty
            if cancelTask { invalidated = true }
            lock.unlock()
            if cancelTask { task.cancel() }
            continuation?.resume(returning: onCancelledValue())
        }
    }

    private func finish(_ value: Value) {
        lock.lock()
        guard completedValue == nil else { lock.unlock(); return }
        completedValue = value
        let pending = waiters
        waiters.removeAll()
        activeWaiters.removeAll()
        cancelledWaiters.removeAll()
        _completionTask = nil
        lock.unlock()
        for continuation in pending.values { continuation.resume(returning: value) }
    }
}
