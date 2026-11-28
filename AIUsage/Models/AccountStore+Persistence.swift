import Foundation
import Combine
import QuotaBackend
import os.log

internal let accountPersistenceLog = Logger(subsystem: "com.aiusage.desktop", category: "AccountPersistence")

/// Single source of truth for account identity / dedup rules.
///
/// Provider-native accounts cannot always be identified by email: Codex uses a
/// workspace + user tuple, while Antigravity uses project + email. Registry
/// identity for Codex prefers **accountId + userId** (then accountId + email),
/// matching `AccountCredentialStore` / `ProviderEngine`. Path is only a fallback
/// when native components are incomplete — otherwise AuthImports copies of the
/// same `~/.codex/auth.json` become duplicate dashboard cards. Providers without
/// native multi-account identity keep the prior account/email fallback.
///
/// All matching and dedup logic lives here so the `AccountRegistryRefreshSnapshot`
/// (reconcile worker) and `AccountStore` extensions can share exactly one
/// implementation — the two used to be hand-kept in sync and were drifting.
nonisolated enum AccountIdentityPolicy {
    /// Delegates to the QuotaBackend definition so the credential store,
    /// provider engine, and app-side policy all agree on which providers
    /// are multi-workspace without three copies drifting out of sync.
    static var multiWorkspaceProviders: Set<String> {
        AccountCredentialStore.multiWorkspaceProviders
    }

    static func isMultiWorkspace(_ providerId: String) -> Bool {
        AccountCredentialStore.isMultiWorkspace(providerId)
    }

    // MARK: - Normalization

    static func normalizedLookupValue(_ value: String?) -> String? {
        value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().nilIfBlank
    }

    static func antigravityProjectId(for credential: AccountCredential) -> String? {
        normalizedLookupValue(credential.metadata["projectId"] ?? credential.metadata["project_id"])
            ?? normalizedLookupValue(credential.metadata["accountId"]).flatMap { $0.contains("@") ? nil : $0 }
    }

    /// Canonical Antigravity project scope for identity matching:
    /// treats blank values, email strings, `"unknown"`, and legacy `"aicode-consumers"` as `nil` (project-less consumer).
    static func normalizedAntigravityProjectId(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              !trimmed.contains("@") else {
            return nil
        }
        return AntigravityProvider.normalizedProjectId(trimmed)?.lowercased()
    }

    static func antigravityNormalizedProjectId(for credential: AccountCredential) -> String? {
        if let explicitProject = normalizedLookupValue(
            credential.metadata["projectId"] ?? credential.metadata["project_id"]
        ) {
            return normalizedAntigravityProjectId(explicitProject)
        }
        return normalizedAntigravityProjectId(credential.metadata["accountId"])
    }

    static func antigravityEmail(for credential: AccountCredential) -> String? {
        [
            credential.metadata["accountEmail"],
            credential.metadata["accountHandle"],
            credential.accountLabel
        ]
        .compactMap(normalizedLookupValue)
        .first(where: { $0.contains("@") })
    }

    /// Disjoint structural identity for Antigravity matching across discovery and registration.
    /// Keeping `projectId` as a separate `Optional<String>` ensures no concrete project ID
    /// (including `"consumer"`) can ever collide with a project-less consumer (`projectId == nil`,
    /// which normalizes blank, email, `"unknown"`, and legacy `"aicode-consumers"`).
    struct AntigravitySessionIdentity: Hashable, Sendable {
        let email: String
        let projectId: String?
    }

    static func antigravitySessionIdentity(
        email rawEmail: String?,
        projectId rawProjectId: String?
    ) -> AntigravitySessionIdentity? {
        guard let email = normalizedLookupValue(rawEmail), email.contains("@") else {
            return nil
        }
        return AntigravitySessionIdentity(
            email: email,
            projectId: normalizedAntigravityProjectId(rawProjectId)
        )
    }

    static func antigravitySessionIdentity(for credential: AccountCredential) -> AntigravitySessionIdentity? {
        antigravitySessionIdentity(
            email: antigravityEmail(for: credential),
            projectId: antigravityNormalizedProjectId(for: credential)
        )
    }

    static func preferredAccountId(for credential: AccountCredential) -> String? {
        if credential.providerId.lowercased() == "antigravity" {
            return (credential.metadata["projectId"]?.nilIfBlank
                ?? credential.metadata["project_id"]?.nilIfBlank)
                ?? credential.metadata["accountId"]?.nilIfBlank.flatMap { $0.contains("@") ? nil : $0 }
        }
        return credential.metadata["accountId"]?.nilIfBlank
    }

    static func extractCredentialId(from providerDataId: String) -> String? {
        guard let range = providerDataId.range(of: ":cred:") else { return nil }
        return String(providerDataId[range.upperBound...]).nilIfBlank
    }

    static func normalizedLiveAccountID(for provider: ProviderData) -> String? {
        normalizedLookupValue(provider.accountId)
    }

    static func normalizedAccountIdentifier(for provider: ProviderData) -> String? {
        normalizedLookupValue(provider.accountLabel)
    }

    static func normalizedSourceFilePath(_ path: String?) -> String? {
        guard let path = path?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty else { return nil }
        return AccountCredentialStore.normalizedAuthFilePath(path)
    }

    static func sourceFilePathsMatch(_ lhs: String?, _ rhs: String?) -> Bool {
        guard let a = normalizedSourceFilePath(lhs),
              let b = normalizedSourceFilePath(rhs) else { return false }
        return a == b
    }

    /// Codex 绑定实际托管副本；原始 sourcePath 是可切换账号的共享入口，不能作为绑定身份。
    /// 其他 Provider 保持原有路径策略。
    static func credentialAuthFilePath(_ credential: AccountCredential) -> String? {
        if credential.providerId == "claude-subscription", credential.authMethod == .auto {
            return credential.credential.nilIfBlank
        }
        guard credential.authMethod == .authFile else { return nil }
        if credential.providerId == "codex" { return credential.credential.nilIfBlank }
        return credential.metadata["sourcePath"]?.nilIfBlank
            ?? credential.credential.nilIfBlank
    }

    static func codexIdentity(for provider: ProviderData) -> CodexAccountIdentity {
        CodexAccountIdentity(accountId: provider.accountId, userId: provider.workspaceUserId, email: provider.accountLabel)
    }

    static func codexIdentity(
        for account: StoredProviderAccount,
        credentialLookup: [String: AccountCredential] = [:]
    ) -> CodexAccountIdentity {
        CodexAccountIdentity(
            accountId: account.accountId,
            userId: resolvedCodexUserId(for: account, credentialLookup: credentialLookup),
            email: account.email
        )
    }

    static func codexAccountsMatch(_ lhs: StoredProviderAccount, _ rhs: StoredProviderAccount) -> Bool {
        let left = codexIdentity(for: lhs)
        let right = codexIdentity(for: rhs)
        guard !left.conflicts(with: right) else { return false }
        if left.matches(right) { return true }
        if let lhsId = lhs.credentialId, let rhsId = rhs.credentialId { return lhsId == rhsId }
        return sourceFilePathsMatch(lhs.sourceFilePath, rhs.sourceFilePath)
    }

    static func liveIdentityKey(for provider: ProviderData) -> String {
        let pid = provider.baseProviderId
        if pid == "codex" {
            let fallback = extractCredentialId(from: provider.id).map { "cred:\($0.lowercased())" }
                ?? normalizedSourceFilePath(provider.sourceFilePath).map { "path:\($0)" }
                ?? "result:\(provider.id.lowercased())"
            return codexIdentity(for: provider).key(fallback: fallback)
        }
        if isMultiWorkspace(pid) {
            return normalizedSourceFilePath(provider.sourceFilePath).map { "\(pid):path:\($0)" }
                ?? "\(pid):result:\(provider.id.lowercased())"
        }
        if let accountId = normalizedLiveAccountID(for: provider) { return "\(pid):id:\(accountId)" }
        if let label = normalizedAccountIdentifier(for: provider) { return "\(pid):label:\(label)" }
        return "\(pid):result:\(provider.id.lowercased())"
    }

    static func codexLiveAccountsMatch(_ lhs: ProviderData, _ rhs: ProviderData) -> Bool {
        let left = codexIdentity(for: lhs)
        let right = codexIdentity(for: rhs)
        guard !left.conflicts(with: right) else { return false }
        if left.matches(right) { return true }
        if let lhsId = extractCredentialId(from: lhs.id), let rhsId = extractCredentialId(from: rhs.id) {
            return lhsId == rhsId
        }
        return lhs.id == rhs.id || sourceFilePathsMatch(lhs.sourceFilePath, rhs.sourceFilePath)
    }

    static func codexSubscriptionAlreadyContains(
        identity: CodexAccountIdentity,
        sourcePath: String?,
        registry: [StoredProviderAccount],
        credentialLookup: [String: AccountCredential],
        respectRemoval: Bool
    ) -> Bool {
        registry.contains { account in
            guard account.providerId == "codex", respectRemoval || !account.isHidden else { return false }
            let existing = codexIdentity(for: account, credentialLookup: credentialLookup)
            guard !existing.conflicts(with: identity) else { return false }
            return existing.matches(identity) || sourceFilePathsMatch(account.sourceFilePath, sourcePath)
        }
    }

    static func maxTimestampString(_ values: String?...) -> String? {
        values
            .compactMap { $0?.nilIfBlank }
            .max {
                (SharedFormatters.parseISO8601($0) ?? .distantPast)
                    < (SharedFormatters.parseISO8601($1) ?? .distantPast)
            }
    }

    // MARK: - Dedup key

    static func identityKey(
        for account: StoredProviderAccount,
        credentialLookup: [String: AccountCredential] = [:]
    ) -> String {
        let providerId = account.providerId.lowercased()
        if isMultiWorkspace(providerId) {
            if providerId == "codex" {
                let fallback = account.credentialId.map { "cred:\($0.lowercased())" }
                    ?? normalizedSourceFilePath(account.sourceFilePath).map { "path:\($0)" }
                    ?? "stored:\(account.id.lowercased())"
                return codexIdentity(for: account, credentialLookup: credentialLookup).key(fallback: fallback)
            }

            // Path next (same as ProviderEngine fallback): scan + credential branches.
            let resolvedPath = normalizedSourceFilePath(account.sourceFilePath)
                ?? account.credentialId.flatMap { credentialLookup[$0] }
                    .flatMap(credentialAuthFilePath)
                    .flatMap(normalizedSourceFilePath)
            if let resolvedPath {
                return "\(providerId):path:\(resolvedPath)"
            }
            if let credentialId = account.credentialId?.lowercased().nilIfBlank {
                return "\(providerId):cred:\(credentialId)"
            }
            return "\(providerId):stored:\(account.id.lowercased())"
        }
        if let accountId = account.normalizedAccountId {
            return "\(providerId):account:\(accountId)"
        }
        if !account.normalizedEmail.isEmpty {
            return "\(providerId):email:\(account.normalizedEmail)"
        }
        if let credentialId = account.credentialId?.lowercased().nilIfBlank {
            return "\(providerId):cred:\(credentialId)"
        }
        return "\(providerId):stored:\(account.id.lowercased())"
    }

    private static func resolvedCodexUserId(
        for account: StoredProviderAccount,
        credentialLookup: [String: AccountCredential]
    ) -> String? {
        if let userId = normalizedLookupValue(account.workspaceUserId) {
            return userId
        }
        guard let credentialId = account.credentialId?.nilIfBlank,
              let credential = credentialLookup[credentialId] else {
            return nil
        }
        return normalizedLookupValue(
            credential.metadata["workspaceUserId"] ?? credential.metadata["userId"]
        )
    }

    // MARK: - Preference / merge

    static func shouldPrefer(
        _ lhs: StoredProviderAccount,
        over rhs: StoredProviderAccount,
        credentialLookup: [String: AccountCredential]
    ) -> Bool {
        // Permanent-delete tombstones must win over empty rediscovered shells, but lose to
        // an explicit credential-backed re-add (same workspace imported again).
        if lhs.isPermanentlyRemoved != rhs.isPermanentlyRemoved {
            let lhsHasCredential = lhs.credentialId.flatMap { credentialLookup[$0] } != nil
            let rhsHasCredential = rhs.credentialId.flatMap { credentialLookup[$0] } != nil
            if lhs.isPermanentlyRemoved, rhsHasCredential, !rhs.isHidden { return false }
            if rhs.isPermanentlyRemoved, lhsHasCredential, !lhs.isHidden { return true }
            return lhs.isPermanentlyRemoved
        }

        if lhs.isHidden != rhs.isHidden {
            return !lhs.isHidden
        }

        let lhsHasCredential = lhs.credentialId.flatMap { credentialLookup[$0] } != nil
        let rhsHasCredential = rhs.credentialId.flatMap { credentialLookup[$0] } != nil
        if lhsHasCredential != rhsHasCredential {
            return lhsHasCredential
        }

        let lhsPathScore = canonicalAuthPathScore(lhs.sourceFilePath)
        let rhsPathScore = canonicalAuthPathScore(rhs.sourceFilePath)
        if lhsPathScore != rhsPathScore {
            return lhsPathScore > rhsPathScore
        }

        let lhsCredentialBound = extractCredentialId(from: lhs.providerResultId ?? "") != nil
        let rhsCredentialBound = extractCredentialId(from: rhs.providerResultId ?? "") != nil
        if lhsCredentialBound != rhsCredentialBound {
            return lhsCredentialBound
        }

        let lhsSeen = SharedFormatters.parseISO8601(lhs.lastSeenAt ?? "") ?? .distantPast
        let rhsSeen = SharedFormatters.parseISO8601(rhs.lastSeenAt ?? "") ?? .distantPast
        if lhsSeen != rhsSeen {
            return lhsSeen > rhsSeen
        }

        let lhsCreated = SharedFormatters.parseISO8601(lhs.createdAt) ?? .distantPast
        let rhsCreated = SharedFormatters.parseISO8601(rhs.createdAt) ?? .distantPast
        if lhsCreated != rhsCreated {
            return lhsCreated > rhsCreated
        }

        return lhs.id < rhs.id
    }

    static func merged(
        preferred: StoredProviderAccount,
        secondary: StoredProviderAccount,
        credentialLookup: [String: AccountCredential]
    ) -> StoredProviderAccount {
        var merged = preferred

        if merged.displayName?.nilIfBlank == nil {
            merged.displayName = secondary.displayName?.nilIfBlank
        }
        if merged.note?.nilIfBlank == nil {
            merged.note = secondary.note?.nilIfBlank
        }
        if merged.accountId?.nilIfBlank == nil {
            merged.accountId = secondary.accountId?.nilIfBlank
        }
        if merged.credentialId?.nilIfBlank == nil,
           let fallbackCredentialId = secondary.credentialId?.nilIfBlank,
           credentialLookup[fallbackCredentialId] != nil {
            merged.credentialId = fallbackCredentialId
        }
        if merged.providerResultId?.nilIfBlank == nil {
            merged.providerResultId = secondary.providerResultId?.nilIfBlank
        }
        if merged.sourceFilePath?.nilIfBlank == nil {
            merged.sourceFilePath = secondary.sourceFilePath?.nilIfBlank
        }
        if merged.workspaceUserId?.nilIfBlank == nil {
            merged.workspaceUserId = secondary.workspaceUserId?.nilIfBlank
        }
        // Codex 优先保留已绑定凭据的副本路径，不能再把共享 CLI 路径提升为身份锚点。
        if merged.providerId == "codex",
           let credential = merged.credentialId.flatMap({ credentialLookup[$0] }),
           let path = credentialAuthFilePath(credential) {
            merged.sourceFilePath = path
        } else if let preferredPath = preferredCanonicalAuthPath(
            merged.sourceFilePath,
            secondary.sourceFilePath
        ) {
            merged.sourceFilePath = preferredPath
        }
        merged.lastSeenAt = maxTimestampString(preferred.lastSeenAt, secondary.lastSeenAt)
        merged.isPermanentlyRemoved = preferred.isPermanentlyRemoved
        let keepHidden = secondary.isPermanentlyRemoved
            ? preferred.isHidden
            : (preferred.isHidden || secondary.isHidden)
        merged.isHidden = keepHidden || merged.isPermanentlyRemoved
        if merged.isPermanentlyRemoved {
            merged.credentialId = nil
            merged.note = nil
        }
        return merged
    }

    /// Prefer `~/.codex/auth.json` (or non-AuthImports paths) when merging duplicates.
    private static func preferredCanonicalAuthPath(_ lhs: String?, _ rhs: String?) -> String? {
        let left = canonicalAuthPathScore(lhs)
        let right = canonicalAuthPathScore(rhs)
        if left < 0, right < 0 { return nil }
        if left >= right { return lhs?.nilIfBlank ?? rhs?.nilIfBlank }
        return rhs?.nilIfBlank ?? lhs?.nilIfBlank
    }

    private static func canonicalAuthPathScore(_ path: String?) -> Int {
        guard let normalized = normalizedSourceFilePath(path) else { return -1 }
        if normalized.hasSuffix("/.codex/auth.json") { return 3 }
        if normalized.contains("/authimports/") { return 0 }
        return 1
    }

    // MARK: - Live matching

    static func matchesLive(stored: StoredProviderAccount, provider: ProviderData) -> Bool {
        guard stored.providerId == provider.baseProviderId else { return false }

        if stored.providerId == "codex" {
            let saved = codexIdentity(for: stored)
            let live = codexIdentity(for: provider)
            guard !saved.conflicts(with: live) else { return false }
            if saved.matches(live) { return true }
            if let savedId = stored.credentialId, let liveId = extractCredentialId(from: provider.id) {
                return savedId == liveId
            }
            if let savedResultId = stored.providerResultId.flatMap(extractCredentialId),
               let liveId = extractCredentialId(from: provider.id) {
                return savedResultId.caseInsensitiveCompare(liveId) == .orderedSame
            }
            return sourceFilePathsMatch(stored.sourceFilePath, provider.sourceFilePath)
        }

        if let credentialId = stored.credentialId?.nilIfBlank {
            let expectedId = "\(stored.providerId):cred:\(credentialId)"
            if provider.id.trimmingCharacters(in: .whitespacesAndNewlines)
                .caseInsensitiveCompare(expectedId) == .orderedSame {
                return true
            }
        }

        if isMultiWorkspace(stored.providerId) {
            if let storedResultId = stored.normalizedProviderResultId,
               extractCredentialId(from: storedResultId) != nil,
               storedResultId == provider.id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                return true
            }
            if sourceFilePathsMatch(stored.sourceFilePath, provider.sourceFilePath) {
                return true
            }
            return false
        }

        if let storedResultId = stored.normalizedProviderResultId {
            let liveId = provider.id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if storedResultId == liveId {
                return true
            }
            if liveId.hasPrefix(storedResultId + ":") || storedResultId.hasPrefix(liveId + ":") {
                return true
            }
        }

        if let storedAccountId = stored.normalizedAccountId,
           let liveAccountId = normalizedLiveAccountID(for: provider) {
            if storedAccountId == liveAccountId {
                return true
            }
            return false
        }

        if let liveEmail = normalizedAccountIdentifier(for: provider),
           stored.normalizedEmail == liveEmail {
            return true
        }

        return false
    }

    // MARK: - Index lookup

    static func bestStoredAccountIndex(
        in registry: [StoredProviderAccount],
        for provider: ProviderData,
        excluding reservedStoredIDs: Set<String>,
        allowUnseenCredentialFallback: Bool
    ) -> Int? {
        if provider.baseProviderId == "codex" {
            let candidates = registry.indices.filter {
                !registry[$0].isHidden && matchesLive(stored: registry[$0], provider: provider)
            }
            let match: Int?
            if let credentialId = extractCredentialId(from: provider.id),
               let exact = candidates.first(where: { registry[$0].credentialId == credentialId }) {
                match = exact
            } else if let nativeKey = codexIdentity(for: provider).nativeKey,
               let exact = candidates.first(where: { codexIdentity(for: registry[$0]).nativeKey == nativeKey }) {
                match = exact
            } else {
                // 旧数据缺用户 ID 时，不能从多个同邮箱成员中随便选第一个。
                match = candidates.count == 1 ? candidates[0] : nil
            }
            // 已消费的精确匹配应走重复结果分支，不能退到另一个含糊候选。
            guard let match, !reservedStoredIDs.contains(registry[match].id) else { return nil }
            return match
        }
        // Step 0: credentialId — 最精确，不受 accountId 格式影响
        if let liveCredentialId = extractCredentialId(from: provider.id) {
            if let credMatch = registry.firstIndex(where: {
                !reservedStoredIDs.contains($0.id) && !$0.isHidden &&
                $0.providerId == provider.baseProviderId &&
                $0.credentialId == liveCredentialId
            }) {
                return credMatch
            }
        }

        let liveIsMultiWs = isMultiWorkspace(provider.baseProviderId)

        // Step 0.6: sourceFilePath 归一化路径匹配（仅 multi-workspace provider）
        if liveIsMultiWs {
            if let livePath = provider.sourceFilePath {
                return registry.firstIndex(where: {
                    !reservedStoredIDs.contains($0.id) && !$0.isHidden &&
                    $0.providerId == provider.baseProviderId &&
                    sourceFilePathsMatch($0.sourceFilePath, livePath)
                })
            }
            return nil
        }

        // Step 1: accountId 精确匹配
        let liveAccountId = normalizedLiveAccountID(for: provider)
        if let liveAccountId {
            if let accountIdMatch = registry.firstIndex(where: {
                guard !reservedStoredIDs.contains($0.id), !$0.isHidden,
                      $0.providerId == provider.baseProviderId,
                      $0.normalizedAccountId == liveAccountId else { return false }
                return true
            }) {
                return accountIdMatch
            }
        }

        // Step 2: providerResultId / email 模糊匹配
        if let exactIndex = registry.firstIndex(where: {
            !reservedStoredIDs.contains($0.id) && !$0.isHidden && matchesLive(stored: $0, provider: provider)
        }) {
            return exactIndex
        }

        guard allowUnseenCredentialFallback,
              extractCredentialId(from: provider.id) != nil else {
            return nil
        }

        let fallbackCandidates = registry.enumerated().filter { _, stored in
            !reservedStoredIDs.contains(stored.id) &&
            stored.providerId == provider.baseProviderId &&
            !stored.isHidden &&
            stored.credentialId != nil &&
            stored.lastSeenAt == nil
        }

        guard fallbackCandidates.count == 1 else { return nil }
        return fallbackCandidates[0].offset
    }

    // MARK: - Credential match

    static func bestCredentialMatch(
        for account: StoredProviderAccount,
        candidates: [AccountCredential]
    ) -> AccountCredential? {
        if let credId = account.providerResultId.flatMap(extractCredentialId),
           let directMatch = candidates.first(where: {
               $0.id == credId && (account.providerId != "codex"
                   || !codexIdentity(for: account).conflicts(with: CodexAccountIdentity(credential: $0)))
           }) {
            return directMatch
        }

        if isMultiWorkspace(account.providerId) {
            return nil
        }

        let normalizedAccountId = account.normalizedAccountId

        if let normalizedAccountId,
           let accountIDMatch = candidates.first(where: {
               normalizedLookupValue($0.metadata["accountId"]) == normalizedAccountId
           }) {
            return accountIDMatch
        }

        if !account.normalizedEmail.isEmpty,
           let emailMatch = candidates.first(where: {
               let credAccountId = normalizedLookupValue($0.metadata["accountId"])
               if let normalizedAccountId, let credAccountId, credAccountId != normalizedAccountId {
                   return false
               }
               return normalizedLookupValue(
                   $0.metadata["accountEmail"]
                       ?? $0.metadata["accountHandle"]
                       ?? $0.accountLabel
               ) == account.normalizedEmail
           }) {
            return emailMatch
        }

        return nil
    }

    // MARK: - Dedup whole registry

    static func deduplicate(
        registry: inout [StoredProviderAccount],
        credentialLookup: [String: AccountCredential]
    ) {
        var seen: [String: Int] = [:]
        var indicesToRemove: [Int] = []

        for (index, account) in registry.enumerated() {
            let key = identityKey(for: account, credentialLookup: credentialLookup)
            if let existingIndex = seen[key] {
                let existing = registry[existingIndex]
                let keepExisting = shouldPrefer(existing, over: account, credentialLookup: credentialLookup)

                if keepExisting {
                    registry[existingIndex] = merged(preferred: existing, secondary: account, credentialLookup: credentialLookup)
                    indicesToRemove.append(index)
                } else {
                    registry[index] = merged(preferred: account, secondary: existing, credentialLookup: credentialLookup)
                    indicesToRemove.append(existingIndex)
                    seen[key] = index
                }
            } else {
                seen[key] = index
            }
        }

        if !indicesToRemove.isEmpty {
            for index in indicesToRemove.sorted(by: >) {
                registry.remove(at: index)
            }
        }
    }

    // MARK: - Sort

    static func providerSort(
        _ lhs: ProviderData,
        _ rhs: ProviderData,
        catalogOrder: [String]
    ) -> Bool {
        let lhsIndex = catalogOrder.firstIndex(of: lhs.baseProviderId) ?? Int.max
        let rhsIndex = catalogOrder.firstIndex(of: rhs.baseProviderId) ?? Int.max

        if lhsIndex != rhsIndex {
            return lhsIndex < rhsIndex
        }

        let lhsIdentity = (lhs.accountLabel ?? lhs.accountId ?? lhs.id).lowercased()
        let rhsIdentity = (rhs.accountLabel ?? rhs.accountId ?? rhs.id).lowercased()
        return lhsIdentity.localizedCaseInsensitiveCompare(rhsIdentity) == .orderedAscending
    }
}


struct AccountRegistryReconcileResult: Sendable {
    let accounts: [StoredProviderAccount]
    let didChange: Bool
}

enum AccountRegistrySaveOutcome: Equatable, Sendable {
    case committed
    case superseded(committedRevision: UInt64, committedAccounts: [StoredProviderAccount]?)
}

actor AccountRegistryRefreshWorker {
    static let shared = AccountRegistryRefreshWorker()

    private static let syncFailureLock = NSLock()
    private nonisolated(unsafe) static var pendingSyncFailureRevision: UInt64?

    private var latestRequestedRevision: UInt64 = 0
    private var lastPersistedRevision: UInt64 = 0
    private var lastPersistedAccounts: [StoredProviderAccount]?
    private var hasPendingPersistRetry = false
    private var persistGeneration: UInt64 = 0
    private var persistDebounceNanoseconds: UInt64 = 1_500_000_000

    nonisolated static func recordSyncPersistFailure(revision: UInt64) {
        syncFailureLock.withLock {
            pendingSyncFailureRevision = max(pendingSyncFailureRevision ?? 0, revision)
        }
    }

    nonisolated static func clearSyncPersistFailure(upTo revision: UInt64) {
        syncFailureLock.withLock {
            if let pending = pendingSyncFailureRevision, pending <= revision {
                pendingSyncFailureRevision = nil
            }
        }
    }

    nonisolated static func hasPendingSyncFailure() -> Bool {
        syncFailureLock.withLock { pendingSyncFailureRevision != nil }
    }

    func configurePersistForTesting(debounceNanoseconds: UInt64 = 1_500_000_000) {
        Self.syncFailureLock.withLock {
            Self.pendingSyncFailureRevision = nil
        }
        latestRequestedRevision = 0
        lastPersistedRevision = 0
        lastPersistedAccounts = nil
        persistGeneration &+= 1
        hasPendingPersistRetry = false
        persistDebounceNanoseconds = debounceNanoseconds
    }

    func reconcile(
        currentRegistry: [StoredProviderAccount],
        providers: [ProviderData],
        providerCatalogOrder: [String]
    ) -> AccountRegistryReconcileResult {
        let allCredentials = AccountCredentialStore.shared.loadAllCredentials()
        var snapshot = AccountRegistryRefreshSnapshot(
            accountRegistry: currentRegistry,
            providerCatalogOrder: providerCatalogOrder,
            allCredentials: allCredentials
        )
        let didChange = snapshot.reconcile(with: providers)
        let needsPersistRetry = Self.hasPendingSyncFailure()
            || (hasPendingPersistRetry && snapshot.accountRegistry != lastPersistedAccounts)
        return AccountRegistryReconcileResult(accounts: snapshot.accountRegistry,
                                             didChange: didChange || snapshot.accountRegistry != currentRegistry || needsPersistRetry)
    }

    func schedulePersist(_ accounts: [StoredProviderAccount], revision: UInt64) async {
        if let committed = SecureAccountVault.shared.committedRevision, revision < committed { return }
        guard revision >= latestRequestedRevision else { return }
        guard Self.hasPendingSyncFailure() || hasPendingPersistRetry || revision > lastPersistedRevision else { return }
        persistGeneration &+= 1
        let generation = persistGeneration
        latestRequestedRevision = revision

        try? await Task.sleep(nanoseconds: persistDebounceNanoseconds)
        guard generation == persistGeneration else { return }
        if let committed = SecureAccountVault.shared.committedRevision, revision < committed { return }
        guard revision == latestRequestedRevision else { return }
        let currentMainRevision = await MainActor.run { AccountStore.shared.accountRegistryRevision }
        guard generation == persistGeneration else { return }
        if let committed = SecureAccountVault.shared.committedRevision, revision < committed { return }
        guard revision == latestRequestedRevision, revision == currentMainRevision else { return }
        let syncFailurePending = Self.hasPendingSyncFailure()
        guard syncFailurePending || hasPendingPersistRetry || revision > lastPersistedRevision else { return }
        guard syncFailurePending || lastPersistedAccounts != accounts else {
            hasPendingPersistRetry = false
            return
        }

        do {
            switch try SecureAccountVault.shared.saveAccounts(accounts, revision: revision) {
            case .committed:
                Self.clearSyncPersistFailure(upTo: revision)
                if revision >= lastPersistedRevision {
                    lastPersistedRevision = revision
                    lastPersistedAccounts = accounts
                }
                if revision >= latestRequestedRevision && !Self.hasPendingSyncFailure() {
                    hasPendingPersistRetry = false
                }
            case .superseded(let committedRevision, let committedAccounts):
                Self.clearSyncPersistFailure(upTo: committedRevision)
                if let committedAccounts, committedRevision >= lastPersistedRevision {
                    lastPersistedRevision = committedRevision
                    lastPersistedAccounts = committedAccounts
                }
                if committedRevision >= latestRequestedRevision && !Self.hasPendingSyncFailure() {
                    hasPendingPersistRetry = false
                }
            }
        } catch {
            if SecureAccountVault.shared.committedRevision.map({ revision > $0 }) ?? true {
                hasPendingPersistRetry = true
            }
            Logger(subsystem: "com.aiusage.desktop", category: "AccountPersistence").error(
                "Failed to persist account registry from background refresh worker (state kept in memory): \(String(describing: error), privacy: .public)"
            )
        }
    }

    func notePersistedSnapshot(_ accounts: [StoredProviderAccount], revision: UInt64) {
        if let committed = SecureAccountVault.shared.committedRevision, revision < committed { return }
        Self.clearSyncPersistFailure(upTo: revision)
        if revision >= lastPersistedRevision {
            lastPersistedRevision = revision
            lastPersistedAccounts = accounts
        }
        guard revision >= latestRequestedRevision else { return }
        latestRequestedRevision = revision
        persistGeneration &+= 1
        hasPendingPersistRetry = false
    }

    func noteFailedPersist(revision: UInt64) {
        if let committed = SecureAccountVault.shared.committedRevision, revision <= committed { return }
        guard revision > lastPersistedRevision || (revision == lastPersistedRevision && lastPersistedAccounts == nil) else {
            return
        }
        guard revision >= latestRequestedRevision else { return }
        latestRequestedRevision = revision
        hasPendingPersistRetry = true
    }
}

private struct AccountRegistryRefreshSnapshot {
    var accountRegistry: [StoredProviderAccount]
    let providerCatalogOrder: [String]
    let credentialLookup: [String: AccountCredential]
    let credentialsByProvider: [String: [AccountCredential]]

    nonisolated init(
        accountRegistry: [StoredProviderAccount],
        providerCatalogOrder: [String],
        allCredentials: [AccountCredential]
    ) {
        self.accountRegistry = accountRegistry
        self.providerCatalogOrder = providerCatalogOrder
        self.credentialLookup = Dictionary(uniqueKeysWithValues: allCredentials.map { ($0.id, $0) })
        self.credentialsByProvider = Dictionary(grouping: allCredentials, by: \.providerId)
        // 已验证凭据是绑定记录的事实来源。先补齐旧版 ID，再匹配本轮结果，避免生成重复卡片。
        for index in self.accountRegistry.indices {
            let account = self.accountRegistry[index]
            guard account.providerId == "codex", !account.isHidden,
                  let id = account.credentialId, let credential = credentialLookup[id],
                  credential.providerId == "codex" else { continue }
            let identity = CodexAccountIdentity(credential: credential)
            if let accountId = identity.accountId { self.accountRegistry[index].accountId = accountId }
            if let userId = identity.userId { self.accountRegistry[index].workspaceUserId = userId }
        }
    }

    nonisolated mutating func reconcile(with providers: [ProviderData]) -> Bool {
        var didChange = false
        let nowDate = Date()
        let now = SharedFormatters.iso8601String(from: nowDate)
        var reservedStoredIDs = Set<String>()
        let allowUnseenCredentialFallback = providers.count == 1
        let orderedProviders = providers.sorted { lhs, rhs in
            let lhsCredentialBacked = AccountIdentityPolicy.extractCredentialId(from: lhs.id) != nil
            let rhsCredentialBacked = AccountIdentityPolicy.extractCredentialId(from: rhs.id) != nil
            if lhsCredentialBacked != rhsCredentialBacked {
                return lhsCredentialBacked && !rhsCredentialBacked
            }
            return AccountIdentityPolicy.providerSort(lhs, rhs, catalogOrder: providerCatalogOrder)
        }

        for provider in orderedProviders {
            let label = provider.accountLabel?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank
                ?? provider.accountId?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank
                ?? provider.label.nilIfBlank

            guard let label else {
                continue
            }

            let inferredCredentialId = AccountIdentityPolicy.extractCredentialId(from: provider.id).flatMap { id in
                // 删除前已发出的请求可能稍后返回；失效凭据不能借刷新结果复活删除记录。
                credentialLookup[id] != nil ? id : nil
            }

            if let hiddenIndex = accountRegistry.firstIndex(where: {
                !$0.id.isEmpty && !reservedStoredIDs.contains($0.id) && $0.isHidden &&
                AccountIdentityPolicy.matchesLive(stored: $0, provider: provider)
            }) {
                var hidden = accountRegistry[hiddenIndex]
                if hidden.isPermanentlyRemoved {
                    reservedStoredIDs.insert(hidden.id)
                    continue
                }
                if hidden.credentialId == nil, let inferredCredentialId {
                    hidden.credentialId = inferredCredentialId
                    accountRegistry[hiddenIndex] = hidden
                    didChange = true
                }
                reservedStoredIDs.insert(hidden.id)
                continue
            }

            if let index = AccountIdentityPolicy.bestStoredAccountIndex(
                in: accountRegistry,
                for: provider,
                excluding: reservedStoredIDs,
                allowUnseenCredentialFallback: allowUnseenCredentialFallback
            ) {
                var updated = accountRegistry[index]
                if updated.email != label {
                    updated.email = label
                    didChange = true
                }
                let isLiveSuccess = provider.status != .error
                if isLiveSuccess, updated.accountId != provider.accountId {
                    updated.accountId = provider.accountId
                    didChange = true
                }
                if let userId = provider.workspaceUserId, updated.workspaceUserId != userId {
                    updated.workspaceUserId = userId
                    didChange = true
                }
                if updated.providerResultId != provider.id {
                    updated.providerResultId = provider.id
                    didChange = true
                }
                if updated.credentialId == nil, let inferredCredentialId {
                    updated.credentialId = inferredCredentialId
                    didChange = true
                }
                if let livePath = provider.sourceFilePath,
                   !AccountIdentityPolicy.sourceFilePathsMatch(updated.sourceFilePath, livePath) {
                    updated.sourceFilePath = livePath
                    didChange = true
                }
                if AccountStore.shouldRefreshLastSeenAt(existing: updated.lastSeenAt, now: nowDate) {
                    updated.lastSeenAt = now
                    didChange = true
                }
                accountRegistry[index] = updated
                reservedStoredIDs.insert(updated.id)
            } else if accountRegistry.contains(where: {
                !$0.id.isEmpty && reservedStoredIDs.contains($0.id) && $0.isHidden &&
                AccountIdentityPolicy.matchesLive(stored: $0, provider: provider)
            }) {
                continue
            } else {
                let normalizedNewEmail = label.lowercased()
                let normalizedNewAccountId = AccountIdentityPolicy.normalizedLookupValue(provider.accountId)
                let isMultiWs = AccountIdentityPolicy.isMultiWorkspace(provider.baseProviderId)
                let dupeIndex = provider.baseProviderId == "codex"
                    ? AccountIdentityPolicy.bestStoredAccountIndex(
                        in: accountRegistry,
                        for: provider,
                        excluding: [],
                        allowUnseenCredentialFallback: false
                    )
                    : accountRegistry.firstIndex(where: {
                    guard $0.providerId == provider.baseProviderId, !$0.isHidden else { return false }
                    if isMultiWs {
                        if let inferredCredentialId {
                            return $0.credentialId == inferredCredentialId
                        }
                        return AccountIdentityPolicy.sourceFilePathsMatch($0.sourceFilePath, provider.sourceFilePath)
                    }
                    if let normalizedNewAccountId, $0.normalizedAccountId == normalizedNewAccountId {
                        return true
                    }
                    if let normalizedNewAccountId, let storedAccountId = $0.normalizedAccountId,
                       storedAccountId != normalizedNewAccountId {
                        return false
                    }
                    return $0.normalizedEmail == normalizedNewEmail
                })
                if let dupeIndex {
                    var existing = accountRegistry[dupeIndex]
                    if existing.providerResultId != provider.id {
                        existing.providerResultId = provider.id
                        didChange = true
                    }
                    if provider.status != .error, existing.accountId != provider.accountId {
                        existing.accountId = provider.accountId
                        didChange = true
                    }
                    if let userId = provider.workspaceUserId, existing.workspaceUserId != userId {
                        existing.workspaceUserId = userId
                        didChange = true
                    }
                    if existing.credentialId == nil, let inferredCredentialId {
                        existing.credentialId = inferredCredentialId
                        didChange = true
                    }
                    if let livePath = provider.sourceFilePath,
                       !AccountIdentityPolicy.sourceFilePathsMatch(existing.sourceFilePath, livePath) {
                        existing.sourceFilePath = livePath
                        didChange = true
                    }
                    if AccountStore.shouldRefreshLastSeenAt(existing: existing.lastSeenAt, now: nowDate) {
                        existing.lastSeenAt = now
                        didChange = true
                    }
                    accountRegistry[dupeIndex] = existing
                    reservedStoredIDs.insert(existing.id)
                } else {
                    let stored = StoredProviderAccount(
                        id: UUID().uuidString,
                        providerId: provider.baseProviderId,
                        email: label,
                        displayName: nil,
                        note: nil,
                        accountId: provider.accountId,
                        providerResultId: provider.id,
                        credentialId: inferredCredentialId,
                        createdAt: now,
                        lastSeenAt: now,
                        isHidden: false,
                        sourceFilePath: provider.sourceFilePath,
                        workspaceUserId: provider.workspaceUserId
                    )
                    accountRegistry.append(stored)
                    reservedStoredIDs.insert(stored.id)
                    didChange = true
                }
            }
        }

        let beforeDedup = accountRegistry.count
        AccountIdentityPolicy.deduplicate(registry: &accountRegistry, credentialLookup: credentialLookup)
        if accountRegistry.count != beforeDedup {
            didChange = true
        }

        return didChange
    }
}

extension AccountStore {
    // MARK: - Persistence & normalization

    nonisolated static let lastSeenAtRefreshInterval: TimeInterval = 900

    nonisolated static func shouldRefreshLastSeenAt(
        existing: String?,
        now: Date,
        minInterval: TimeInterval = lastSeenAtRefreshInterval
    ) -> Bool {
        guard let existing = existing?.trimmingCharacters(in: .whitespacesAndNewlines),
              !existing.isEmpty,
              let existingDate = SharedFormatters.parseISO8601(existing) else {
            return true
        }
        return now.timeIntervalSince(existingDate) >= minInterval
    }

    func normalizePersistedState() {
        bootstrapCredentialIndexFromRegistry()
        let credentialStore = AccountCredentialStore.shared
        let deduplicationPlan = credentialStore.planCredentialDeduplication()
        var didChange = applyCredentialRemapping(deduplicationPlan.remappedCredentialIDs)
        if normalizeAccountRegistryAgainstCredentials() {
            didChange = true
        }
        if stripCompositeAccountIds() {
            didChange = true
        }
        if removeAutoDiscoveredDuplicates() {
            didChange = true
        }
        let beforeDedup = accountRegistry.count
        deduplicateAccountRegistry()
        if accountRegistry.count != beforeDedup {
            didChange = true
        }

        let requiresRegistryBarrier = !deduplicationPlan.isEmpty
        let registryPersisted: Bool
        if didChange || requiresRegistryBarrier {
            registryPersisted = persistAccountRegistry()
        } else {
            registryPersisted = true
        }

        var credentialVaultCommitted = true
        if registryPersisted, requiresRegistryBarrier {
            credentialVaultCommitted = credentialStore.commitCredentialDeduplication(deduplicationPlan)
            if !credentialVaultCommitted {
                accountPersistenceLog.error("Credential deduplication commit deferred because the staged plan changed or the vault write failed.")
            }
        }

        if registryPersisted, credentialVaultCommitted {
            cleanupManagedCredentialArtifacts()
        }
    }

    private func stripCompositeAccountIds() -> Bool {
        var didChange = false
        for index in accountRegistry.indices {
            guard let accountId = accountRegistry[index].accountId?.nilIfBlank,
                  accountId.contains(":"),
                  !AccountIdentityPolicy.isMultiWorkspace(accountRegistry[index].providerId) else { continue }
            let parts = accountId.split(separator: ":", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let rawId = String(parts[0])
            let emailPart = String(parts[1]).lowercased()
            let storedEmail = accountRegistry[index].email.lowercased().nilIfBlank
            if storedEmail == emailPart || emailPart.contains("@") {
                accountRegistry[index].accountId = rawId
                didChange = true
            }
        }
        return didChange
    }

    /// Remove redundant accounts: non-credentialed when a credentialed account
    /// exists for the same email, and accounts with invalid emails when a valid
    /// account exists for the same provider.
    private func removeAutoDiscoveredDuplicates() -> Bool {
        var credentialedEmails: [String: Set<String>] = [:]
        var providersWithValidEmail: Set<String> = []
        for account in accountRegistry where !account.isHidden {
            let key = account.providerId.lowercased()
            let email = account.email.lowercased()
            if account.credentialId != nil {
                credentialedEmails[key, default: []].insert(email)
            }
            if email.contains("@") {
                providersWithValidEmail.insert(key)
            }
        }
        let before = accountRegistry.count
        accountRegistry.removeAll { account in
            guard !account.isHidden else { return false }
            let key = account.providerId.lowercased()
            let email = account.email.lowercased()
            if account.credentialId == nil,
               !AccountIdentityPolicy.isMultiWorkspace(key),
               credentialedEmails[key]?.contains(email) == true {
                return true
            }
            if !email.contains("@"),
               !AccountIdentityPolicy.isMultiWorkspace(key),
               providersWithValidEmail.contains(key),
               account.normalizedAccountId == nil {
                return true
            }
            return false
        }
        return accountRegistry.count != before
    }

    @discardableResult
    func applyCredentialRemapping(_ remappedCredentialIDs: [String: String]) -> Bool {
        guard !remappedCredentialIDs.isEmpty else { return false }

        var didChange = false
        for index in accountRegistry.indices {
            var updated = accountRegistry[index]

            if let credentialId = updated.credentialId,
               let canonicalID = remappedCredentialIDs[credentialId],
               canonicalID != credentialId {
                updated.credentialId = canonicalID
                didChange = true
            }

            if let providerResultId = updated.providerResultId,
               let resultCredentialId = extractCredentialId(from: providerResultId),
               let canonicalID = remappedCredentialIDs[resultCredentialId],
               canonicalID != resultCredentialId {
                updated.providerResultId = "\(updated.providerId):cred:\(canonicalID)"
                didChange = true
            }

            accountRegistry[index] = updated
        }

        return didChange
    }

    func normalizedAccountLookupValue(_ value: String?) -> String? {
        AccountIdentityPolicy.normalizedLookupValue(value)
    }

    func existingAuthenticatedCredential(
        incomingCredential: AccountCredential,
        providerId: String,
        accountHandle: String,
        accountId: String?,
        sessionFingerprint: String?,
        sourceIdentifier: String?,
        sourceIdentifierIsStable: Bool
    ) -> AccountCredential? {
        let normalizedHandle = normalizedAccountLookupValue(accountHandle)
        let normalizedAccountId = normalizedAccountLookupValue(accountId)
        let normalizedFingerprint = normalizedAccountLookupValue(sessionFingerprint)
        let normalizedSourceIdentifier = normalizedAccountLookupValue(sourceIdentifier)
        let providerCredentials = AccountCredentialStore.shared.loadCredentials(for: providerId)
        let isAntigravity = providerId.lowercased() == "antigravity"
        let incomingAntigravityIdentity: AccountIdentityPolicy.AntigravitySessionIdentity? = {
            guard isAntigravity else { return nil }
            let incomingProject = AccountIdentityPolicy.antigravityNormalizedProjectId(for: incomingCredential)
                ?? AccountIdentityPolicy.normalizedAntigravityProjectId(accountId)
            return AccountIdentityPolicy.antigravitySessionIdentity(
                email: normalizedHandle ?? AccountIdentityPolicy.antigravityEmail(for: incomingCredential),
                projectId: incomingProject
            )
        }()

        return providerCredentials.first { credential in
            if AccountCredentialStore.credentialsShareCanonicalIdentity(
                credential,
                incomingCredential
            ) {
                return true
            }
            if isAntigravity {
                guard let incomingAntigravityIdentity,
                      let existingIdentity = AccountIdentityPolicy.antigravitySessionIdentity(for: credential) else {
                    return false
                }
                return existingIdentity == incomingAntigravityIdentity
            }
            let isMultiWs = AccountIdentityPolicy.isMultiWorkspace(providerId)

            if !isMultiWs,
               sourceIdentifierIsStable,
               let normalizedSourceIdentifier,
               credential.metadata["identityScope"] == ProviderAuthCandidate.IdentityScope.accountScoped.rawValue,
               normalizedAccountLookupValue(credential.metadata["sourceIdentifier"]) == normalizedSourceIdentifier {
                return true
            }

            if !isMultiWs,
               let normalizedFingerprint,
               normalizedAccountLookupValue(credential.metadata["sessionFingerprint"]) == normalizedFingerprint {
                return true
            }

            if let normalizedAccountId,
               normalizedAccountLookupValue(credential.metadata["accountId"]) == normalizedAccountId {
                if isMultiWs {
                    return false
                }
                return true
            }

            if let normalizedAccountId,
               let credentialAccountId = normalizedAccountLookupValue(credential.metadata["accountId"]),
               credentialAccountId != normalizedAccountId {
                return false
            }

            if isMultiWs {
                return false
            }

            return normalizedAccountLookupValue(
                credential.metadata["accountEmail"]
                    ?? credential.metadata["accountHandle"]
                    ?? credential.accountLabel
            ) == normalizedHandle
        }
    }

    func extractCredentialId(from providerDataId: String) -> String? {
        AccountIdentityPolicy.extractCredentialId(from: providerDataId)
    }

    struct CredentialAccountSnapshot {
        let accountHandle: String?
        let displayName: String?
        let accountId: String?
        let validatedAt: String?
        let workspaceUserId: String?

        var normalizedAccountId: String? {
            accountId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().nilIfBlank
        }
    }

    func credentialAccountSnapshot(providerId: String, credentialId: String) -> CredentialAccountSnapshot? {
        guard let credential = AccountCredentialStore.shared
            .loadCredential(providerId: providerId, credentialId: credentialId) else {
            return nil
        }

        return CredentialAccountSnapshot(
            accountHandle: credential.metadata["accountEmail"]?.nilIfBlank
                ?? credential.metadata["accountHandle"]?.nilIfBlank
                ?? credential.accountLabel?.nilIfBlank,
            displayName: credential.metadata["displayName"]?.nilIfBlank,
            accountId: AccountIdentityPolicy.preferredAccountId(for: credential),
            validatedAt: credential.metadata["lastValidatedAt"]?.nilIfBlank
                ?? credential.lastUsedAt?.nilIfBlank,
            workspaceUserId: CodexAccountIdentity(credential: credential).userId
        )
    }

    @discardableResult
    func normalizeAccountRegistryAgainstCredentials() -> Bool {
        let allCredentials = AccountCredentialStore.shared.loadAllCredentials()
        let credentialLookup = Dictionary(uniqueKeysWithValues: allCredentials.map { ($0.id, $0) })
        let credentialsByProvider = Dictionary(grouping: allCredentials, by: \.providerId)
        var didChange = false

        for index in accountRegistry.indices {
            var account = accountRegistry[index]
            // 隐藏/删除记录保留身份，但不能在归一化阶段自动解除隔离或重新绑定凭据。
            if account.isPermanentlyRemoved {
                if account.credentialId != nil {
                    account.credentialId = nil
                    accountRegistry[index] = account
                    didChange = true
                }
                continue
            }
            if account.isHidden { continue }
            var resolvedCredentialId = account.credentialId?.nilIfBlank

            if resolvedCredentialId == nil,
               let resultCredentialId = account.providerResultId.flatMap(extractCredentialId),
               let credential = credentialLookup[resultCredentialId],
               credential.providerId == account.providerId {
                resolvedCredentialId = credential.id
                account.credentialId = credential.id
                didChange = true
            }

            if resolvedCredentialId == nil,
               let matchedCredential = AccountIdentityPolicy.bestCredentialMatch(
                for: account,
                candidates: credentialsByProvider[account.providerId] ?? []
               ) {
                resolvedCredentialId = matchedCredential.id
                account.credentialId = matchedCredential.id
                didChange = true
            }

            guard let credentialId = resolvedCredentialId else { continue }
            guard let credential = credentialLookup[credentialId] else {
                if account.credentialId != nil {
                    account.credentialId = nil
                    account.providerResultId = nil
                    didChange = true
                }
                accountRegistry[index] = account
                continue
            }

            guard credential.providerId == account.providerId else { continue }

            let accountHandle = credential.metadata["accountEmail"]?.nilIfBlank
                ?? credential.metadata["accountHandle"]?.nilIfBlank
                ?? credential.accountLabel?.nilIfBlank
            let displayName = credential.metadata["displayName"]?.nilIfBlank
            let accountId = AccountIdentityPolicy.preferredAccountId(for: credential)
            let validatedAt = credential.metadata["lastValidatedAt"]?.nilIfBlank
                ?? credential.lastUsedAt?.nilIfBlank
            let expectedResultId = "\(account.providerId):cred:\(credential.id)"

            if let accountHandle, account.email != accountHandle {
                account.email = accountHandle
                didChange = true
            }
            if let displayName, account.displayName != displayName {
                account.displayName = displayName
                didChange = true
            }
            if let accountId, account.accountId != accountId {
                account.accountId = accountId
                didChange = true
            }
            let workspaceUserId = credential.metadata["workspaceUserId"]?.nilIfBlank
                ?? credential.metadata["userId"]?.nilIfBlank
            if let workspaceUserId, account.workspaceUserId != workspaceUserId {
                account.workspaceUserId = workspaceUserId
                didChange = true
            }
            let credSourcePath = AccountIdentityPolicy.credentialAuthFilePath(credential)
            if let credSourcePath,
               !AccountIdentityPolicy.sourceFilePathsMatch(account.sourceFilePath, credSourcePath) {
                account.sourceFilePath = credSourcePath
                didChange = true
            }
            if account.providerResultId != expectedResultId {
                account.providerResultId = expectedResultId
                didChange = true
            }
            let normalizedSeenAt = maxTimestampString(account.lastSeenAt, validatedAt)
            if account.lastSeenAt != normalizedSeenAt {
                account.lastSeenAt = normalizedSeenAt
                didChange = true
            }

            accountRegistry[index] = account
        }

        return didChange
    }

    func bootstrapCredentialIndexFromRegistry() {
        let references = Set(
            accountRegistry.flatMap { account -> [AccountCredentialReference] in
                var refs: [AccountCredentialReference] = []
                if let credentialId = account.credentialId?.nilIfBlank {
                    refs.append(AccountCredentialReference(providerId: account.providerId, credentialId: credentialId))
                }
                if let providerResultCredentialId = account.providerResultId.flatMap(extractCredentialId) {
                    refs.append(AccountCredentialReference(providerId: account.providerId, credentialId: providerResultCredentialId))
                }
                return refs
            }
        )
        AccountCredentialStore.shared.bootstrapCredentialIndex(references: Array(references))
    }

    func deduplicateAccountRegistry() {
        let credentialLookup = Dictionary(
            uniqueKeysWithValues: AccountCredentialStore.shared.loadAllCredentials().map { ($0.id, $0) }
        )
        AccountIdentityPolicy.deduplicate(registry: &accountRegistry, credentialLookup: credentialLookup)
    }

    func maxTimestampString(_ values: String?...) -> String? {
        values
            .compactMap { $0?.nilIfBlank }
            .max {
                (SharedFormatters.parseISO8601($0) ?? .distantPast) < (SharedFormatters.parseISO8601($1) ?? .distantPast)
            }
    }

    @discardableResult
    func persistAccountRegistry() -> Bool {
        let snapshot = accountRegistry
        let revision = accountRegistryRevision
        do {
            switch try SecureAccountVault.shared.saveAccounts(snapshot, revision: revision) {
            case .committed:
                AccountRegistryRefreshWorker.clearSyncPersistFailure(upTo: revision)
                Task.detached(priority: .utility) {
                    await AccountRegistryRefreshWorker.shared.notePersistedSnapshot(snapshot, revision: revision)
                }
            case .superseded(let committedRevision, let committedAccounts):
                AccountRegistryRefreshWorker.clearSyncPersistFailure(upTo: committedRevision)
                if let committedAccounts {
                    Task.detached(priority: .utility) {
                        await AccountRegistryRefreshWorker.shared.notePersistedSnapshot(
                            committedAccounts,
                            revision: committedRevision
                        )
                    }
                }
            }
            return true
        } catch {
            if SecureAccountVault.shared.committedRevision.map({ revision > $0 }) ?? true {
                AccountRegistryRefreshWorker.recordSyncPersistFailure(revision: revision)
                Task.detached(priority: .utility) {
                    await AccountRegistryRefreshWorker.shared.noteFailedPersist(revision: revision)
                }
            }
            accountPersistenceLog.error("Failed to persist account registry (state kept in memory): \(String(describing: error), privacy: .public)")
            return false
        }
    }

    func cleanupManagedCredentialArtifacts() {
        let credentials = AccountCredentialStore.shared.loadAllCredentials()
        guard !credentials.isEmpty else { return }
        ProviderManagedImportStore.cleanupOrphanedManagedImports(referencedBy: credentials)
    }

    func cleanupManagedCredentialArtifacts(forDeletedCredentials deletedCredentials: [AccountCredential]) {
        guard !deletedCredentials.isEmpty else { return }
        let remainingCredentials = AccountCredentialStore.shared.loadAllCredentials()
        ProviderManagedImportStore.cleanupManagedImports(
            forDeletedCredentials: deletedCredentials,
            referencedBy: remainingCredentials
        )
    }
}
