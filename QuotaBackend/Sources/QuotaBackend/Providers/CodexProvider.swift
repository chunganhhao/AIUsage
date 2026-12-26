import Foundation
import CoreFoundation
import os
import Darwin
import AppKit

// MARK: - Codex Provider
// Reads ~/.codex/auth.json, refreshes OAuth
// when needed, and fetches ChatGPT Codex quota windows for one or many accounts.

private let codexLog = Logger(subsystem: "com.aiusage.quotabackend", category: "CodexProvider")

public struct CodexProvider: MultiAccountProviderFetcher, CredentialAcceptingProvider {
    public let id = "codex"
    public let displayName = "Codex"
    public let description = "OpenAI Codex CLI quota windows"

    let homeDirectory: String
    let timeoutSeconds: Double
    private let allowCPACircuitBreakerMutation: Bool
    var desktopIsRunning: @Sendable () -> Bool = {
        NSRunningApplication.runningApplications(withBundleIdentifier: "com.openai.codex")
            .contains { !$0.isTerminated }
    }
    var externalCLIIsRunning: @Sendable () -> Bool
    static let requestUserAgent = "codex-cli"
    static let refreshURL = "https://auth.openai.com/oauth/token"
    static let oauthClientId = "app_EMoamEEZ73f0CkXaXp7hrann"
    static let defaultBaseURL = "https://chatgpt.com/backend-api/"
    /// 旧版 AIUsage 写入会话的 provider id；仅用于迁移期间兼容既有 JSONL。
    static let legacyProxyProviderId = CodexSessionProviderMigrator.legacyAIUsageProvider

    public var supportedAuthMethods: [AuthMethod] { [.token, .authFile, .auto] }

    public init(
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
        timeoutSeconds: Double = 20
    ) {
        self.homeDirectory = homeDirectory
        self.timeoutSeconds = timeoutSeconds
        self.allowCPACircuitBreakerMutation = false
        self.externalCLIIsRunning = Self.defaultExternalCLIProbe(homeDirectory: homeDirectory)
    }

    init(
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
        timeoutSeconds: Double = 20,
        allowCPACircuitBreakerMutation: Bool
    ) {
        self.homeDirectory = homeDirectory
        self.timeoutSeconds = timeoutSeconds
        self.allowCPACircuitBreakerMutation = allowCPACircuitBreakerMutation
        self.externalCLIIsRunning = Self.defaultExternalCLIProbe(homeDirectory: homeDirectory)
    }

    private static func defaultExternalCLIProbe(homeDirectory: String) -> @Sendable () -> Bool {
        let normalizedTargetHome = AccountCredentialStore.normalizedAuthFilePath(homeDirectory)
        return {
            let realHome = AccountCredentialStore.normalizedAuthFilePath(
                FileManager.default.homeDirectoryForCurrentUser.path
            )
            guard normalizedTargetHome == realHome else { return false }
            return CodexProvider.hasRunningExternalCodexCLI()
        }
    }

    public func fetchUsage() async throws -> ProviderUsage {
        let authContext = try resolvePrimaryAuthContext()
        return try await fetchForAuthContext(authContext)
    }

    public func fetchUsage(with credential: AccountCredential) async throws -> ProviderUsage {
        try await CodexQuotaPollSerializer.shared.run(timeout: timeoutSeconds) {
            try await self.fetchCredentialUsage(with: credential)
        }
    }

    /// Production reconnect validation path (used by `ProviderAuthManager.validate`).
    /// Verifies a fresh, non-expired credential via read-only `GET /wham/usage` (0 OAuth POST)
    /// to safely recover from guard saturation or access-token overflow Bloom false positives while
    /// failing closed on corrupted guards, exact burned chains, refresh-token overflow hits,
    /// active unpersisted stops, and pre-compaction backups.
    public func fetchUsageForReconnect(with credential: AccountCredential) async throws -> ProviderUsage {
        guard credential.authMethod == .authFile else {
            return try await fetchUsage(with: credential)
        }
        return try await CodexQuotaPollSerializer.shared.run(timeout: timeoutSeconds) {
            try await self.performReconnectValidation(with: credential)
        }
    }

    private func performReconnectValidation(with credential: AccountCredential) async throws -> ProviderUsage {
        let path = NSString(string: credential.credential).expandingTildeInPath
        let initialCreds = try loadCredentials(from: path)
        if initialCreds.isApiKeyMode {
            return try await fetchCredentialUsage(with: credential)
        }
        let expectedIdentity = CodexAccountIdentity(credential: credential)
        guard credentialIdentityIsCompatible(expectedIdentity, with: initialCreds) else {
            throw ProviderError("account_mismatch", "The auth file belongs to a different Codex account. Reconnect this account.")
        }
        let lockKey = Self.refreshLockKey(
            creds: initialCreds,
            path: path,
            refreshToken: initialCreds.refreshToken ?? ""
        )
        let inspection: (creds: Credentials, lookupGuardKeys: [String], needsRecovery: Bool) = try await CodexOAuthRefreshSerializer.shared.run(key: lockKey) {
            let current = try self.reloadGuardedCredentials(
                fallback: initialCreds,
                credentialPath: path,
                expectedIdentity: expectedIdentity
            )
            switch CodexRefreshGuardStore.load(homeDirectory: self.homeDirectory) {
            case .corrupted(let reason):
                throw CodexRefreshGuardStore.corruptedError(reason: reason)
            case .missing:
                return (current, [], false)
            case .loaded(let doc):
                let accessDigest = CodexCredentialPolicy.tokenDigest(current.accessToken)
                let refreshDigest = current.refreshToken.flatMap { $0.isEmpty ? nil : CodexCredentialPolicy.tokenDigest($0) }
                if doc.matchesExactBurnedRefresh(refreshDigest: refreshDigest) {
                    throw ProviderError(
                        "refresh_token_reused",
                        "The Codex credential has already been rotated. Sign in again to generate a new credential."
                    )
                }
                let issuedAt = self.tokenIssuedAt(current.accessToken)
                let lookupKeys = Self.guardLookupKeys(for: current, credentialPath: path)
                var needsRecovery = false
                var deferredStaleStops: [(guardKey: String, stop: CodexRefreshGuardStore.UnpersistedStopRecord)] = []
                for guardKey in lookupKeys {
                    guard let entry = doc.entriesByIdentity[guardKey] else { continue }
                    if entry.matchesExactBurned(accessDigest: accessDigest, refreshDigest: refreshDigest) {
                        throw ProviderError(
                            "refresh_token_reused",
                            "The Codex credential has already been rotated. Sign in again to generate a new credential."
                        )
                    }
                    if let refreshDigest,
                       entry.matchesOverflowFilter(accessDigest: nil, refreshDigest: refreshDigest) {
                        throw ProviderError(
                            "refresh_token_reused",
                            "The Codex refresh token matched rotated-token history and cannot be verified by read-only reconnect. Sign in again to generate a fresh credential."
                        )
                    }
                    let hitsAccessOverflowOrFloor = entry.matchesOverflowFilter(
                        accessDigest: accessDigest,
                        refreshDigest: nil
                    ) || entry.matchesCompactedFloor(accessIssuedAt: issuedAt > 0 ? issuedAt : nil)
                    let scopeNeedsRecovery = (entry.isCapacityExceeded || hitsAccessOverflowOrFloor)
                        && !entry.isVerifiedRecovery(accessDigest: accessDigest, refreshDigest: refreshDigest)
                    if scopeNeedsRecovery && current.needsRefresh {
                        throw entry.isCapacityExceeded
                            ? CodexRefreshGuardStore.capacityExceededError()
                            : ProviderError(
                                "refresh_token_reused",
                                "The Codex credential matched rotated-token history and requires a fresh sign-in."
                            )
                    }
                    let stopEval = entry.evaluateUnpersistedStops(
                        credentialPath: path,
                        currentData: current.sourceData,
                        guardDocument: doc,
                        allowPendingVerifiedRecoveryPassThrough: true
                    )
                    for staleStop in stopEval.staleStops {
                        deferredStaleStops.append((guardKey: guardKey, stop: staleStop))
                    }
                    if let stop = stopEval.matched {
                        throw ProviderError(stop.errorCode, stop.errorMessage)
                    }
                    if scopeNeedsRecovery {
                        if entry.matchesCompactedFloor(accessIssuedAt: issuedAt > 0 ? issuedAt : nil) {
                            throw ProviderError(
                                "refresh_token_reused",
                                "This Codex auth file is older than previously compacted rotations and cannot be reconnected."
                            )
                        }
                        needsRecovery = true
                    }
                }
                if !needsRecovery {
                    for stale in deferredStaleStops {
                        CodexRefreshGuardStore.clearUnpersistedStop(
                            homeDirectory: self.homeDirectory,
                            identityKey: stale.guardKey,
                            consumedPath: stale.stop.consumedPath,
                            consumedTokenFingerprint: stale.stop.consumedTokenFingerprint
                        )
                    }
                }
                return (current, lookupKeys, needsRecovery)
            }
        }
        guard inspection.needsRecovery else {
            return try await fetchCredentialUsage(with: credential)
        }
        let usageURL = try resolveUsageURL()
        let response = try await requestUsage(creds: inspection.creds, url: usageURL)
        let verifiedChain = CodexRefreshGuardStore.BurnedChainRecord(
            refreshTokenDigest: inspection.creds.refreshToken.flatMap { $0.isEmpty ? nil : CodexCredentialPolicy.tokenDigest($0) } ?? "",
            accessTokenDigest: CodexCredentialPolicy.tokenDigest(inspection.creds.accessToken),
            accessTokenIssuedAt: {
                let iat = self.tokenIssuedAt(inspection.creds.accessToken)
                return iat > 0 ? iat : nil
            }()
        )
        try CodexRefreshGuardStore.completeVerifiedRecovery(
            homeDirectory: homeDirectory,
            applicableIdentityKeys: inspection.lookupGuardKeys,
            credentialPath: path,
            currentData: inspection.creds.sourceData,
            allowAccessOverflowRecovery: true,
            verifiedChain: verifiedChain
        )
        let source = sourceInfo(for: URL(fileURLWithPath: path), mode: "manual")
        var usage = parseResponse(
            response,
            accountId: inspection.creds.accountId ?? normalizedLabel(credential.accountLabel),
            source: source,
            fallbackEmail: inspection.creds.accountEmail ?? normalizedLabel(credential.accountLabel),
            jwtPlanType: inspection.creds.jwtPlanType,
            jwtUserId: inspection.creds.jwtUserId
        )
        postProcessUsage(&usage, fileURL: URL(fileURLWithPath: path))
        return usage
    }

    private func fetchCredentialUsage(with credential: AccountCredential) async throws -> ProviderUsage {
        let usageURL = try resolveUsageURL()
        var usage = try await withCredential(credential) { creds, source in
            let response = try await requestUsage(creds: creds, url: usageURL)
            return parseResponse(
                response,
                accountId: creds.accountId ?? normalizedLabel(credential.accountLabel),
                source: source,
                fallbackEmail: creds.accountEmail ?? normalizedLabel(credential.accountLabel),
                jwtPlanType: creds.jwtPlanType,
                jwtUserId: creds.jwtUserId
            )
        }
        let path = credential.authMethod == .authFile
            ? NSString(string: credential.credential).expandingTildeInPath : nil
        postProcessUsage(&usage, fileURL: path.map { URL(fileURLWithPath: $0) })
        return usage
    }

    /// Retry only reads; reset-card writes must stay outside this closure.
    func withCredential<T>(
        _ credential: AccountCredential,
        read: (Credentials, SourceInfo) async throws -> T
    ) async throws -> T {
        let creds: Credentials
        let source: SourceInfo
        let credentialPath: String?

        switch credential.authMethod {
        case .authFile:
            let path = NSString(string: credential.credential).expandingTildeInPath
            creds = try loadCredentials(from: path)
            let expected = CodexAccountIdentity(credential: credential)
            guard credentialIdentityIsCompatible(expected, with: creds) else {
                throw ProviderError("account_mismatch", "The auth file belongs to a different Codex account. Reconnect this account.")
            }
            source = sourceInfo(for: URL(fileURLWithPath: path), mode: "manual")
            credentialPath = path
        case .token, .apiKey:
            let token = credential.credential.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !token.isEmpty else {
                throw ProviderError("missing_token", "Codex token is empty.")
            }
            let label = normalizedLabel(credential.accountLabel)
            creds = Credentials(
                authFile: "manual-token",
                accessToken: token,
                refreshToken: nil,
                idToken: nil,
                accountId: label,
                accountEmail: label,
                jwtPlanType: nil,
                jwtUserId: nil,
                needsRefresh: false,
                isApiKeyMode: true
            )
            source = SourceInfo(mode: "manual", type: "api-token")
            credentialPath = nil
        default:
            throw ProviderError("unsupported_auth_method", "Codex does not support \(credential.authMethod.rawValue) credentials.")
        }

        var effectiveCreds = creds
        var allowSaturatedReadOnlyProbe = false
        let expectedIdentity: CodexAccountIdentity? = credential.authMethod == .authFile
            ? CodexAccountIdentity(credential: credential)
            : nil
        if !creds.isApiKeyMode {
            let prepared = try await prepareCredentialWithDurableGuard(
                creds: creds,
                credentialPath: credentialPath,
                expectedIdentity: expectedIdentity
            )
            effectiveCreds = prepared.credentials
            allowSaturatedReadOnlyProbe = prepared.allowSaturatedReadOnlyProbe
        }
        var proactiveRefreshFailure: ProviderError?
        var rejectedAccessTokens = Set<String>()
        var rejectedRefreshTokens = Set<String>()
        let refreshPaths = credentialRefreshPaths(
            credentialPath: credentialPath,
            sourcePath: credential.metadata["sourcePath"],
            credentialId: credential.id,
            nativeIdentityKey: CodexAccountIdentity(accountId: effectiveCreds.accountId, userId: effectiveCreds.jwtUserId).nativeKey
        )
        // 有其他副本时每次都在锁内对齐一次（不需要刷新时不发网络请求），
        // 已经分叉的副本不必等到下次刷新才修好。
        if !effectiveCreds.isApiKeyMode, !allowSaturatedReadOnlyProbe, !refreshPaths.isEmpty,
           !deferProactiveRefresh(creds: effectiveCreds, paths: refreshPaths),
           effectiveCreds.needsRefresh || refreshPaths.count > 1 || effectiveCreds.sameSecondAlternateAccess != nil, let refreshToken = effectiveCreds.refreshToken {
            do {
                let outcome = try await refreshCredentialsOutcome(
                    effectiveCreds,
                    refreshToken: refreshToken,
                    persistTo: refreshPaths,
                    rejectedAccessTokens: rejectedAccessTokens,
                    rejectedRefreshTokens: rejectedRefreshTokens
                )
                effectiveCreds = outcome.credentials
                rejectedAccessTokens = outcome.rejectedAccessTokens
                rejectedRefreshTokens = outcome.rejectedRefreshTokens
            } catch let refreshError as ProviderError where refreshError.code == "auth_persist_failed" {
                throw refreshError
            } catch let refreshError as ProviderError {
                // A managed copy may hold a refresh token that another Codex
                // session already rotated. Keep the precise failure, but still
                // try its current access token and the authoritative source file
                // before declaring the credential expired.
                proactiveRefreshFailure = refreshError
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                proactiveRefreshFailure = CodexCredentialPolicy.refreshTransportFailure(error)
            }
        }

        do {
            if !effectiveCreds.isApiKeyMode {
                try ensureNotBurnedBeforeNetwork(
                    effectiveCreds,
                    proactiveRefreshFailure: proactiveRefreshFailure,
                    allowSaturatedReadOnlyProbe: allowSaturatedReadOnlyProbe
                )
            }
            let result = try await read(effectiveCreds, source)
            if allowSaturatedReadOnlyProbe {
                try commitVerifiedSaturatedRecovery(for: effectiveCreds, credentialPath: credentialPath)
            }
            if !effectiveCreds.isApiKeyMode, !refreshPaths.isEmpty {
                await syncValidatedCopies(
                    effectiveCreds,
                    at: refreshPaths,
                    rejectedAccessTokens: rejectedAccessTokens,
                    rejectedRefreshTokens: rejectedRefreshTokens
                )
            }
            return result
        } catch let error as ProviderError where error.code == "unauthorized" {
            var credentialFailure = proactiveRefreshFailure
            rejectedAccessTokens.insert(effectiveCreds.accessToken)
            var candidateCreds = effectiveCreds
            let maxRecoveryAttempts = max(3, refreshPaths.count * 2 + 2)

            if credentialFailure == nil, !effectiveCreds.isApiKeyMode, !refreshPaths.isEmpty {
                for _ in 0..<maxRecoveryAttempts {
                    guard let refreshToken = candidateCreds.refreshToken ?? creds.refreshToken else { break }
                    let outcome: RefreshOutcome
                    do {
                        outcome = try await refreshCredentialsOutcome(
                            creds,
                            refreshToken: refreshToken,
                            persistTo: refreshPaths,
                            rejectedAccessTokens: rejectedAccessTokens,
                            rejectedRefreshTokens: rejectedRefreshTokens
                        )
                    } catch let refreshError as ProviderError where refreshError.code == "auth_persist_failed" {
                        throw refreshError
                    } catch let refreshError as ProviderError {
                        if credentialFailure == nil {
                            credentialFailure = refreshError
                        }
                        break
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        if credentialFailure == nil {
                            credentialFailure = CodexCredentialPolicy.refreshTransportFailure(error)
                        }
                        break
                    }

                    let refreshed = outcome.credentials
                    rejectedAccessTokens = outcome.rejectedAccessTokens
                    rejectedRefreshTokens = outcome.rejectedRefreshTokens
                    candidateCreds = refreshed

                    do {
                        let result = try await read(refreshed, source)
                        if !refreshed.isApiKeyMode, !refreshPaths.isEmpty {
                            await syncValidatedCopies(
                                refreshed,
                                at: refreshPaths,
                                rejectedAccessTokens: rejectedAccessTokens,
                                rejectedRefreshTokens: rejectedRefreshTokens
                            )
                        }
                        return result
                    } catch let retryError as ProviderError where retryError.code == "unauthorized" {
                        rejectedAccessTokens.insert(refreshed.accessToken)
                        if outcome.didMintNewToken {
                            if let mintedRefresh = refreshed.refreshToken {
                                rejectedRefreshTokens.insert(mintedRefresh)
                            }
                            credentialFailure = ProviderError(
                                "unauthorized_after_refresh",
                                "Codex rejected the refreshed access token. Sign in again to reconnect this account."
                            )
                        }
                    }
                }
            }

            do {
                return try await recoverFromSourceAndRead(
                    staleCreds: creds,
                    rejectedAccessTokens: rejectedAccessTokens,
                    rejectedRefreshTokens: rejectedRefreshTokens,
                    credentialPath: credentialPath,
                    sourcePath: credential.metadata["sourcePath"],
                    read: read
                )
            } catch let recoveryError as ProviderError where recoveryError.code == "auth_persist_failed" {
                throw recoveryError
            } catch let recoveryError as ProviderError {
                if credentialFailure == nil,
                   !["no_source", "source_same_as_copy", "source_missing"].contains(recoveryError.code) {
                    credentialFailure = recoveryError
                }
            }

            throw credentialFailure ?? error
        }
    }

    /// Rescue path for managed-import copies whose refresh_token has been
    /// rotated out by the Codex CLI/App. When the authoritative auth file
    /// (credential.metadata["sourcePath"], typically ~/.codex/auth.json)
    /// belongs to the same workspace, overwrite the stale copy and retry.
    /// Workspace identity = accountId + userId. Plan is mutable display metadata
    /// and must never block recovery after an upgrade or downgrade.
    private func recoverFromSourceAndRead<T>(
        staleCreds: Credentials,
        rejectedAccessTokens: Set<String> = [],
        rejectedRefreshTokens: Set<String> = [],
        credentialPath: String?,
        sourcePath: String?,
        read: (Credentials, SourceInfo) async throws -> T
    ) async throws -> T {
        guard let credentialPath else {
            throw ProviderError("no_source", "No sourcePath metadata available for recovery.")
        }

        let expandedCredential = NSString(string: credentialPath).expandingTildeInPath
        guard !isLegacyCPAArchivePath(expandedCredential) else {
            throw ProviderError("read_only_archive", "Legacy CPA archive credentials are read-only while managed CPA is paused.")
        }
        let normalizedCredential = AccountCredentialStore.normalizedAuthFilePath(expandedCredential)
        let explicitSource = stringValue(sourcePath).map { NSString(string: $0).expandingTildeInPath }
        let fallbackCandidates = [
            "\(homeDirectory)/.codex/auth.json",
            "\(homeDirectory)/.codex/auth.json.bak"
        ]
        let candidatePaths = uniqueRefreshPaths((explicitSource.map { [$0] } ?? []) + fallbackCandidates)

        let persistedGuardDoc: CodexRefreshGuardStore.Document?
        switch CodexRefreshGuardStore.load(homeDirectory: homeDirectory) {
        case .corrupted(let reason):
            throw CodexRefreshGuardStore.corruptedError(reason: reason)
        case .missing:
            persistedGuardDoc = nil
        case .loaded(let doc):
            if Self.isCapacityExceededByGuardDocument(staleCreds, doc: doc, credentialPath: expandedCredential) {
                throw CodexRefreshGuardStore.capacityExceededError()
            }
            persistedGuardDoc = doc
        }

        let rejectedAccess = rejectedAccessTokens.union([staleCreds.accessToken])
        var explicitError: ProviderError?
        var chosen: (path: String, data: Data, creds: Credentials)?
        for candidate in candidatePaths {
            let isExplicit = explicitSource.map {
                AccountCredentialStore.normalizedAuthFilePath($0) == AccountCredentialStore.normalizedAuthFilePath(candidate)
            } ?? false
            if AccountCredentialStore.normalizedAuthFilePath(candidate) == normalizedCredential {
                if isExplicit {
                    explicitError = explicitError ?? ProviderError("source_same_as_copy", "Credential already points at the authoritative source.")
                }
                continue
            }
            guard FileManager.default.fileExists(atPath: candidate),
                  let candidateData = FileManager.default.contents(atPath: candidate) else {
                if isExplicit {
                    explicitError = explicitError ?? ProviderError("source_missing", "Original auth file not found; cannot recover.")
                }
                continue
            }
            do {
                let candidateCreds = try loadCredentials(from: candidate, data: candidateData)
                guard sameCodexWorkspace(staleCreds, candidateCreds) else {
                    if isExplicit {
                        explicitError = explicitError ?? ProviderError("workspace_mismatch", "Source auth file is a different Codex workspace.")
                    }
                    continue
                }
                let burnedByGuard = persistedGuardDoc.map {
                    Self.isBurnedByGuardDocument(candidateCreds, doc: $0, checkRefresh: true)
                } ?? false
                if Self.isBurnedAccessToken(candidateCreds.accessToken)
                    || (candidateCreds.needsRefresh && Self.isBurnedRefreshToken(candidateCreds.refreshToken))
                    || burnedByGuard {
                    continue
                }
                if let currentChosen = chosen {
                    let candIssued = tokenIssuedAt(candidateCreds.accessToken)
                    let currIssued = tokenIssuedAt(currentChosen.creds.accessToken)
                    if candIssued < currIssued {
                        continue
                    }
                    if candIssued == currIssued {
                        let candUsableAccess = !rejectedAccess.contains(candidateCreds.accessToken)
                        let currUsableAccess = !rejectedAccess.contains(currentChosen.creds.accessToken)
                        let candPreferred = (candUsableAccess && !currUsableAccess)
                            || (candUsableAccess == currUsableAccess
                                && candidateCreds.refreshToken != nil
                                && currentChosen.creds.refreshToken == nil)
                        if !candPreferred {
                            continue
                        }
                    }
                }
                chosen = (candidate, candidateData, candidateCreds)
            } catch let error as ProviderError where isExplicit {
                explicitError = explicitError ?? error
            } catch {
                if isExplicit {
                    explicitError = explicitError ?? ProviderError("source_missing", "Original auth file could not be read.")
                }
            }
        }

        guard let resolvedSource = chosen else {
            if let explicitError {
                throw explicitError
            }
            throw ProviderError("no_source", "No sourcePath metadata available for recovery.")
        }

        let expandedSource = resolvedSource.path
        let sourceData = resolvedSource.data
        let sourceCreds = resolvedSource.creds

        guard let targetData = FileManager.default.contents(atPath: expandedCredential),
              let targetCreds = try? loadCredentials(from: expandedCredential, data: targetData),
              canReuseCredentials(staleCreds, targetCreds) else {
            throw ProviderError("account_mismatch", "The managed auth file changed accounts during recovery.")
        }

        var effective = sourceCreds
        var didRecoveryRefresh = false
        var recoveryRejectedAccess = rejectedAccess
        var recoveryRejectedRefresh = rejectedRefreshTokens
        let writableRecoveryPaths = [expandedSource, expandedCredential].filter { !isLegacyCPAArchivePath($0) }
        if !sourceCreds.isApiKeyMode, sourceCreds.needsRefresh, !writableRecoveryPaths.isEmpty, let rt = sourceCreds.refreshToken {
            do {
                let outcome = try await refreshCredentialsOutcome(
                    sourceCreds,
                    refreshToken: rt,
                    persistTo: writableRecoveryPaths,
                    rejectedAccessTokens: recoveryRejectedAccess,
                    rejectedRefreshTokens: recoveryRejectedRefresh
                )
                effective = outcome.credentials
                didRecoveryRefresh = outcome.didMintNewToken
                recoveryRejectedAccess = outcome.rejectedAccessTokens
                recoveryRejectedRefresh = outcome.rejectedRefreshTokens
            } catch let refreshError as ProviderError where refreshError.code == "auth_persist_failed" {
                throw refreshError
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                codexLog.warning("Recovery refresh failed for \(expandedCredential, privacy: .private): \(error.localizedDescription)")
                throw ProviderError("recovery_refresh_failed", "Source credential refresh failed: \(error.localizedDescription)")
            }
        }

        let result = try await read(effective, sourceInfo(for: URL(fileURLWithPath: expandedCredential), mode: "manual"))
        if !effective.isApiKeyMode {
            let canCopyRawSource = !didRecoveryRefresh
                && effective.accessToken == sourceCreds.accessToken
                && effective.refreshToken == sourceCreds.refreshToken
                && effective.idToken == sourceCreds.idToken
                && targetData != sourceData
            if canCopyRawSource {
                let targetProtected = snapshotContainsProtectedPeerOrFresher(
                    data: targetData,
                    disk: targetCreds,
                    comparedTo: effective,
                    rejectedAccessTokens: recoveryRejectedAccess,
                    rejectedRefreshTokens: recoveryRejectedRefresh
                )
                if !targetProtected, !isLegacyCPAArchivePath(expandedCredential) {
                    do {
                        let capturedEffective = effective
                        let lockPaths = uniqueRefreshPaths([expandedCredential, expandedSource])
                            .filter { !isLegacyCPAArchivePath($0) }
                        try await CodexCredentialPolicy.withCodexAuthFileLock(
                            paths: lockPaths,
                            homeDirectory: homeDirectory,
                            timeoutSeconds: timeoutSeconds
                        ) {
                            guard FileManager.default.contents(atPath: expandedCredential) == targetData else {
                                throw ProviderError("account_mismatch", "The auth file changed during recovery.")
                            }
                            guard FileManager.default.contents(atPath: expandedSource) == sourceData else {
                                return
                            }
                            guard !Self.isBurnedAccessToken(capturedEffective.accessToken),
                                  !Self.isBurnedRefreshToken(capturedEffective.refreshToken) else {
                                return
                            }
                            switch CodexRefreshGuardStore.load(homeDirectory: homeDirectory) {
                            case .corrupted:
                                return
                            case .loaded(let freshGuardDoc):
                                if Self.isBurnedByGuardDocument(capturedEffective, doc: freshGuardDoc, checkRefresh: true) {
                                    return
                                }
                            case .missing:
                                break
                            }
                            let targetURL = URL(fileURLWithPath: expandedCredential)
                            try CodexCredentialPolicy.writePrivateAuthData(
                                sourceData,
                                to: targetURL,
                                homeDirectory: homeDirectory
                            )
                            CredentialWriteRecorder.current?.record(url: targetURL, data: sourceData)
                        }
                    } catch let error as ProviderError {
                        throw error
                    } catch {
                        codexLog.warning("Failed to sync authoritative auth to managed copy at \(expandedCredential, privacy: .private): \(error.localizedDescription)")
                    }
                }
            } else if !writableRecoveryPaths.isEmpty {
                await syncValidatedCopies(
                    effective,
                    at: writableRecoveryPaths,
                    rejectedAccessTokens: recoveryRejectedAccess,
                    rejectedRefreshTokens: recoveryRejectedRefresh
                )
            }
        }
        return result
    }

    private func sameCodexWorkspace(_ lhs: Credentials, _ rhs: Credentials) -> Bool {
        guard !lhs.hasInternalIdentityConflict && !rhs.hasInternalIdentityConflict,
              !CodexCredentialPolicy.legacySubjectsConflict(
                  lhsAccess: lhs.accessToken,
                  lhsId: lhs.idToken,
                  rhsAccess: rhs.accessToken,
                  rhsId: rhs.idToken
              ) else { return false }
        return CodexCredentialPolicy.belongsToSameWorkspace(
            lhsAccountID: lhs.accountId,
            lhsUserID: lhs.jwtUserId,
            rhsAccountID: rhs.accountId,
            rhsUserID: rhs.jwtUserId
        )
    }

    private func canReuseCredentials(_ lhs: Credentials, _ rhs: Credentials) -> Bool {
        guard !lhs.hasInternalIdentityConflict && !rhs.hasInternalIdentityConflict else { return false }
        let left = CodexAccountIdentity(accountId: lhs.accountId, userId: lhs.jwtUserId, email: lhs.accountEmail)
        let right = CodexAccountIdentity(accountId: rhs.accountId, userId: rhs.jwtUserId, email: rhs.accountEmail)
        guard !left.conflicts(with: right),
              !CodexCredentialPolicy.legacySubjectsConflict(
                  lhsAccess: lhs.accessToken,
                  lhsId: lhs.idToken,
                  rhsAccess: rhs.accessToken,
                  rhsId: rhs.idToken
              ) else { return false }
        return sameCodexWorkspace(lhs, rhs)
            || (lhs.accessToken == rhs.accessToken && lhs.refreshToken == rhs.refreshToken)
    }

    func credentialIdentityIsCompatible(_ expected: CodexAccountIdentity, with creds: Credentials) -> Bool {
        guard !creds.hasInternalIdentityConflict else { return false }
        let actual = CodexAccountIdentity(accountId: creds.accountId, userId: creds.jwtUserId, email: creds.accountEmail)
        if !expected.conflicts(with: actual) { return true }
        // 旧版曾把 JWT sub 当作 userId；只在工作区完全一致且 JWT 能证明旧 subject 时升级。
        // 工作区本身冲突时不能根据同邮箱或同用户猜测，应重新连接明确的工作区。
        let subject = ((decodeJWTPayload(token: creds.idToken)?["sub"] as? String)
            ?? (decodeJWTPayload(token: creds.accessToken)?["sub"] as? String))?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let legacyUser = subject != nil && expected.userId == subject
        guard expected.accountId != nil, expected.accountId == actual.accountId, legacyUser else { return false }
        let upgraded = CodexAccountIdentity(
            accountId: expected.accountId,
            userId: actual.userId,
            email: expected.email
        )
        return upgraded.matches(actual)
    }

    public func fetchAllAccounts() async -> [AccountFetchResult] {
        await fetchAllAccounts(excludingNativeKeys: [])
    }

    public func fetchAllAccounts(excludingNativeKeys: Set<String>) async -> [AccountFetchResult] {
        let contexts: [AuthContext]
        do {
            contexts = try resolveAllAuthContexts()
        } catch {
            return [AccountFetchResult(accountId: "default", accountLabel: nil, result: .failure(error))]
        }

        guard !contexts.isEmpty else {
            return [AccountFetchResult(
                accountId: "default",
                accountLabel: nil,
                result: .failure(ProviderError("not_logged_in", "No Codex auth files found. Run `codex login` and sign in with ChatGPT first."))
            )]
        }

        var results: [AccountFetchResult] = []
        for context in contexts.shuffled() {
            guard !Task.isCancelled else { break }
            if let key = CodexAccountIdentity(accountId: context.creds.accountId, userId: context.creds.jwtUserId).nativeKey,
               excludingNativeKeys.contains(key) { continue }
            let accountId = context.creds.accountId ?? context.creds.accountEmail ?? context.url.lastPathComponent
            let result: Result<ProviderUsage, Error>
            do { result = .success(try await fetchForAuthContext(context)) }
            catch { result = .failure(error) }
            results.append(AccountFetchResult(accountId: accountId, accountLabel: context.creds.accountEmail,
                result: result, sourceFilePath: context.url.path, workspaceUserId: context.creds.jwtUserId))
        }
        return results
    }

    /// Reads strictly `homeDirectory/.codex/auth.json` (never `CODEX_AUTH_FILE` or
    /// `CODEX_AUTH_DIR`) and fetches only when its native `accountId + userId` matches.
    func fetchNativeActiveAccount(expectedNativeKey: String) async -> AccountFetchResult? {
        guard !Task.isCancelled,
              CodexQuotaPollingPolicy.activeNativeIdentity(homeDirectory: homeDirectory)?.nativeKey == expectedNativeKey else {
            return nil
        }
        let nativeURL = CodexQuotaPollingPolicy.nativeAuthFileURL(homeDirectory: homeDirectory)
        let creds: Credentials
        do {
            creds = try loadCredentials(from: nativeURL.path)
        } catch {
            return AccountFetchResult(accountId: "default", accountLabel: nil, result: .failure(error), sourceFilePath: nativeURL.path)
        }
        let loadedKey = CodexAccountIdentity(accountId: creds.accountId, userId: creds.jwtUserId, email: creds.accountEmail).nativeKey
        guard !creds.hasInternalIdentityConflict,
              loadedKey == expectedNativeKey,
              CodexQuotaPollingPolicy.activeNativeIdentity(homeDirectory: homeDirectory)?.nativeKey == expectedNativeKey else {
            return nil
        }
        let accountId = creds.accountId ?? creds.accountEmail ?? nativeURL.lastPathComponent
        let result: Result<ProviderUsage, Error>
        do { result = .success(try await fetchForAuthContext(AuthContext(url: nativeURL, creds: creds))) }
        catch { result = .failure(error) }
        return AccountFetchResult(
            accountId: accountId,
            accountLabel: creds.accountEmail,
            result: result,
            sourceFilePath: nativeURL.path,
            workspaceUserId: creds.jwtUserId
        )
    }

    // MARK: - Credentials

    struct Credentials: Sendable {
        let authFile: String
        let accessToken: String
        let refreshToken: String?
        let idToken: String?
        let accountId: String?
        let accountEmail: String?
        let jwtPlanType: String?
        let jwtUserId: String?
        let needsRefresh: Bool
        let isApiKeyMode: Bool
        var supersededAccessToken: String? = nil
        var hasInternalIdentityConflict: Bool = false
        var sameSecondAlternateAccess: String? = nil
        var sameSecondAlternateRefresh: String? = nil
        var sameSecondAlternateId: String? = nil
        var sameSecondAlternateNeedsRefresh: Bool? = nil
        var sameSecondAlternateIsFedramp: Bool? = nil
        var sameSecondAlternateOAuthIssuer: String? = nil
        var sameSecondAlternateOAuthClientId: String? = nil
        var sameSecondAlternatePlanType: String? = nil
        var sourceData: Data? = nil
        var unpersistedSourceData: Data? = nil
        var unpersistedBurnedChain: CredentialWriteRecorder.BurnedRefreshChain? = nil
        var unpersistedIdentityKey: String? = nil
        var isFedrampAccount: Bool = false
        var oauthIssuer: String? = nil
        var oauthClientId: String? = nil
        var idTokenWasBorrowed: Bool = false
        var rawAccountId: String? = nil
        var rawUserId: String? = nil

        var sameSecondAlternateCredentials: Credentials? {
            guard let altAccess = sameSecondAlternateAccess else { return nil }
            return Credentials(
                authFile: authFile,
                accessToken: altAccess,
                refreshToken: sameSecondAlternateRefresh,
                idToken: sameSecondAlternateId,
                accountId: accountId,
                accountEmail: accountEmail,
                jwtPlanType: sameSecondAlternatePlanType,
                jwtUserId: jwtUserId,
                needsRefresh: sameSecondAlternateNeedsRefresh ?? needsRefresh,
                isApiKeyMode: isApiKeyMode,
                sourceData: sourceData,
                isFedrampAccount: sameSecondAlternateIsFedramp ?? false,
                oauthIssuer: sameSecondAlternateOAuthIssuer,
                oauthClientId: sameSecondAlternateOAuthClientId,
                rawAccountId: rawAccountId,
                rawUserId: rawUserId
            )
        }
    }

    private struct AuthContext {
        let url: URL
        let creds: Credentials
    }

    private func resolvePrimaryAuthContext() throws -> AuthContext {
        let contexts = try resolveAllAuthContexts()
        if let first = contexts.first {
            return first
        }

        let fallbackURL = URL(fileURLWithPath: "\(homeDirectory)/.codex/auth.json")
        return AuthContext(url: fallbackURL, creds: try loadCredentials(from: fallbackURL.path))
    }

    private func resolveAllAuthContexts() throws -> [AuthContext] {
        let env = ProcessInfo.processInfo.environment

        if let explicitFile = env["CODEX_AUTH_FILE"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicitFile.isEmpty {
            let url = URL(fileURLWithPath: NSString(string: explicitFile).expandingTildeInPath)
            return [AuthContext(url: url, creds: try loadCredentials(from: url.path))]
        }

        var candidates: [URL] = []

        let defaultAuthFile = URL(fileURLWithPath: "\(homeDirectory)/.codex/auth.json")
        if FileManager.default.fileExists(atPath: defaultAuthFile.path) {
            candidates.append(defaultAuthFile)
        }

        if let authDirectoryRaw = env["CODEX_AUTH_DIR"], !authDirectoryRaw.isEmpty {
            let authDirectory = NSString(string: authDirectoryRaw).expandingTildeInPath
            let directoryURL = URL(fileURLWithPath: authDirectory, isDirectory: true)
            let files = (try? FileManager.default.contentsOfDirectory(
                at: directoryURL,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles]
            )) ?? []

            candidates.append(contentsOf: files.filter {
                $0.lastPathComponent.hasPrefix("codex-") && $0.pathExtension == "json"
            })
        }

        var seen = Set<String>()
        return candidates
            .sorted { modificationDate(for: $0) > modificationDate(for: $1) }
            .compactMap { url in
                let resolved = url.resolvingSymlinksInPath().standardizedFileURL.path
                guard seen.insert(resolved).inserted else { return nil }
                guard let creds = try? loadCredentials(from: resolved) else { return nil }
                return AuthContext(url: URL(fileURLWithPath: resolved), creds: creds)
            }
    }

    func loadCredentials(from path: String) throws -> Credentials {
        guard FileManager.default.fileExists(atPath: path) else {
            throw ProviderError("not_logged_in", "\(path) not found. Run `codex login` and sign in with ChatGPT first.")
        }
        guard let data = FileManager.default.contents(atPath: path) else {
            throw ProviderError("invalid_auth_file", "\(path) could not be read.")
        }
        return try loadCredentials(from: path, data: data)
    }

    private func loadCredentials(from path: String, data: Data) throws -> Credentials {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ProviderError("invalid_auth_file", "\(path) could not be parsed.")
        }

        guard let selection = CodexCredentialPolicy.resolveEffectiveAuthSelection(from: json) else {
            throw ProviderError("missing_tokens", "\(path) exists but has no access token.")
        }

        if selection.isApiKeyMode {
            return Credentials(
                authFile: path,
                accessToken: selection.accessToken,
                refreshToken: nil,
                idToken: nil,
                accountId: nil,
                accountEmail: stringValue(json["email"]),
                jwtPlanType: nil,
                jwtUserId: nil,
                needsRefresh: false,
                isApiKeyMode: true,
                sourceData: data
            )
        }

        let nestedDict = selection.nestedDict
        let flatIsNewer = selection.flatIsNewer
        let groupsConflict = selection.groupsConflict
        let accessToken = selection.accessToken
        let refreshToken = selection.refreshToken
        let idToken = selection.idToken
        let idConflictsWithAccess = selection.idConflictsWithAccess
        let secondary = selection.secondary
        let selectedContainer = flatIsNewer ? json : nestedDict
        let secondaryContainer = flatIsNewer ? nestedDict : json
        let secondaryHasAny = secondary.access != nil || secondary.id != nil || secondary.refresh != nil
        let selectedContainerConflicts = flatIsNewer
            ? selection.rootConflictsWithSelected
            : selection.nestedContainerMetadataConflicts
        let allowRootIdentityFallback = !groupsConflict
            && !idConflictsWithAccess
            && !selectedContainerConflicts
            && !selection.rootConflictsWithSelected
            && (!secondaryHasAny || selection.primaryMatchesSecondary)
        let identity = CodexCredentialPolicy.effectiveIdentity(from: json, selection: selection)
        let accountId = identity.accountId
        let accountEmail = decodeEmail(fromJWT: idToken)
            ?? decodeEmail(fromJWT: accessToken)
            ?? (allowRootIdentityFallback ? stringValue(json["email"]) : nil)
        let jwtPlanType: String?
        if selection.isWorkspaceSwitched {
            jwtPlanType = decodePlanType(fromJWT: accessToken)
        } else if selection.borrowedIdFromSecondary {
            jwtPlanType = decodePlanType(fromJWT: accessToken) ?? decodePlanType(fromJWT: idToken)
        } else {
            jwtPlanType = decodePlanType(fromJWT: idToken) ?? decodePlanType(fromJWT: accessToken)
        }
        let idMatchesAccessWorkspace: Bool = {
            guard !selection.isWorkspaceSwitched, !selection.borrowedIdFromSecondary, let idToken else { return false }
            let pair = CodexAccountIdentity.tokenPairIdentities(accessToken, idToken)
            return pair.access.accountId != nil
                && pair.access.accountId == pair.id.accountId
                && !pair.access.conflicts(with: pair.id)
        }()
        let isFedrampAccount = (decodeFedrampFlag(fromJWT: accessToken)
            ?? (idMatchesAccessWorkspace ? decodeFedrampFlag(fromJWT: idToken) : nil)) ?? false
        let sharedRefreshCompanionProvenanceAllowed = !selection.borrowedRefreshFromSecondary
            && !groupsConflict
            && !idConflictsWithAccess
            && selection.primaryMatchesSecondary
            && refreshToken != nil
            && secondary.refresh == refreshToken
            && (flatIsNewer ? !selection.nestedContainerMetadataConflicts : !selection.rootConflictsWithSelected)
        let allowPureNestedRootProvenance = !selection.borrowedRefreshFromSecondary
            && allowRootIdentityFallback
            && !flatIsNewer
            && !secondaryHasAny
        let provenanceContainer = selection.borrowedRefreshFromSecondary ? secondaryContainer : selectedContainer
        let provenance = (provenanceContainer["oauth_provenance"] as? [String: Any])
            ?? ((allowPureNestedRootProvenance || sharedRefreshCompanionProvenanceAllowed)
                ? (secondaryContainer["oauth_provenance"] as? [String: Any])
                : nil)
        let oauthIssuer = stringValue(provenance?["issuer"])
        let oauthClientId = stringValue(provenance?["client_id"])
        let jwtUserId = identity.userId
        let rawPrincipal = CodexAccountIdentity.rendererPrincipal(fromAuthJSON: json)
        let rawAccountId: String? = {
            if let pAcct = rawPrincipal?.accountId, pAcct.lowercased() == accountId?.lowercased() {
                return pAcct
            }
            if let acct = accountId {
                let explicit = CodexAccountIdentity.explicitAccountId(in: selectedContainer)
                    ?? CodexAccountIdentity.explicitAccountId(in: json)
                if let explicit, explicit.lowercased() == acct.lowercased() {
                    return explicit
                }
            }
            return accountId
        }()
        let rawUserId: String? = {
            if let pUser = rawPrincipal?.userId, pUser.lowercased() == jwtUserId?.lowercased() {
                return pUser
            }
            return jwtUserId
        }()
        let primaryIssuedAt = tokenIssuedAt(accessToken)
        let secondaryIssuedAt = tokenIssuedAt(secondary.access)
        let supersededAccessToken = (!groupsConflict
            && secondary.access != nil
            && secondary.access != accessToken
            && primaryIssuedAt > secondaryIssuedAt)
            ? secondary.access
            : nil
        let secondaryExplicitAccountId = CodexAccountIdentity.explicitAccountId(in: secondaryContainer)
        let secondaryWorkspaceSwitched = CodexAccountIdentity.isWorkspaceSwitchedTokenPair(
            accessToken: secondary.access,
            idToken: secondary.id,
            explicitAccountId: secondaryExplicitAccountId
        )
        let secondaryIdentities = CodexAccountIdentity.tokenPairIdentities(secondary.access, secondary.id)
        let secondaryIdConflict = secondary.access != nil
            && secondary.id != nil
            && ((secondaryIdentities.access.conflicts(with: secondaryIdentities.id)
                && !secondaryWorkspaceSwitched)
                || CodexCredentialPolicy.legacySubjectsConflict(
                    lhsAccess: secondary.access,
                    lhsId: nil,
                    rhsAccess: secondary.id,
                    rhsId: nil
                ))
        let hasSameSecondAlternate = !groupsConflict
            && !idConflictsWithAccess
            && !secondaryIdConflict
            && selection.primaryMatchesSecondary
            && secondary.access != nil
            && secondary.access != accessToken
        let secondaryIdSameWorkspace: Bool = {
            guard !secondaryWorkspaceSwitched, let altAccess = secondary.access, let altId = secondary.id else { return false }
            let pair = CodexAccountIdentity.tokenPairIdentities(altAccess, altId)
            return pair.access.accountId != nil
                && pair.access.accountId == pair.id.accountId
                && !pair.access.conflicts(with: pair.id)
        }()
        let altFedramp: Bool? = hasSameSecondAlternate
            ? ((decodeFedrampFlag(fromJWT: secondary.access)
                ?? (secondaryIdSameWorkspace ? decodeFedrampFlag(fromJWT: secondary.id) : nil)) ?? false)
            : nil
        let altPlan: String? = hasSameSecondAlternate
            ? (secondaryWorkspaceSwitched
                ? decodePlanType(fromJWT: secondary.access)
                : (decodePlanType(fromJWT: secondary.id) ?? decodePlanType(fromJWT: secondary.access)))
            : nil
        let altProvenance: [String: Any]? = hasSameSecondAlternate
            ? ((secondaryContainer["oauth_provenance"] as? [String: Any])
                ?? (secondary.refresh != nil && secondary.refresh == refreshToken ? provenance : nil))
            : nil
        let altIssuer = stringValue(altProvenance?["issuer"])
        let altClientId = stringValue(altProvenance?["client_id"])

        let needsRefresh = CodexCredentialPolicy.groupNeedsRefresh(
            access: accessToken,
            container: selectedContainer,
            root: json,
            isFlatGroup: flatIsNewer
        )
        let secondaryNeedsRefresh = hasSameSecondAlternate
            ? CodexCredentialPolicy.groupNeedsRefresh(
                access: secondary.access,
                container: secondaryContainer,
                root: json,
                isFlatGroup: !flatIsNewer
            )
            : nil

        return Credentials(
            authFile: path,
            accessToken: accessToken,
            refreshToken: refreshToken,
            idToken: idToken,
            accountId: accountId,
            accountEmail: accountEmail,
            jwtPlanType: jwtPlanType,
            jwtUserId: jwtUserId,
            needsRefresh: needsRefresh,
            isApiKeyMode: false,
            supersededAccessToken: supersededAccessToken,
            hasInternalIdentityConflict: idConflictsWithAccess,
            sameSecondAlternateAccess: hasSameSecondAlternate ? secondary.access : nil,
            sameSecondAlternateRefresh: hasSameSecondAlternate ? secondary.refresh : nil,
            sameSecondAlternateId: hasSameSecondAlternate ? secondary.id : nil,
            sameSecondAlternateNeedsRefresh: secondaryNeedsRefresh,
            sameSecondAlternateIsFedramp: altFedramp,
            sameSecondAlternateOAuthIssuer: altIssuer,
            sameSecondAlternateOAuthClientId: altClientId,
            sameSecondAlternatePlanType: altPlan,
            sourceData: data,
            isFedrampAccount: isFedrampAccount,
            oauthIssuer: oauthIssuer,
            oauthClientId: oauthClientId,
            idTokenWasBorrowed: selection.borrowedIdFromSecondary,
            rawAccountId: rawAccountId,
            rawUserId: rawUserId
        )
    }

    private struct RefreshOutcome {
        let credentials: Credentials
        let didMintNewToken: Bool
        let rejectedAccessTokens: Set<String>
        let rejectedRefreshTokens: Set<String>
    }

    private func refreshCredentialsOutcome(
        _ creds: Credentials,
        refreshToken: String,
        persistTo paths: [String],
        rejectedAccessTokens: Set<String> = [],
        rejectedRefreshTokens: Set<String> = []
    ) async throws -> RefreshOutcome {
        let key = Self.refreshLockKey(creds: creds, path: paths.first, refreshToken: refreshToken)
        return try await CodexOAuthRefreshSerializer.shared.run(key: key) {
            try await self.performSerializedRefreshOutcome(
                creds,
                fallbackRefreshToken: refreshToken,
                persistTo: paths,
                rejectedAccessTokens: rejectedAccessTokens,
                rejectedRefreshTokens: rejectedRefreshTokens
            )
        }
    }

    /// `rejectedAccessToken`：usage 接口刚拒绝的 token。它可能被上游提前作废，
    /// 即使没到过期时间也不能再作为「已是最新」直接返回。
    private func refreshCredentials(
        _ creds: Credentials,
        refreshToken: String,
        persistTo paths: [String],
        rejectedAccessToken: String? = nil
    ) async throws -> Credentials {
        let rejectedAccess = rejectedAccessToken.map { Set([$0]) } ?? []
        let outcome = try await refreshCredentialsOutcome(
            creds,
            refreshToken: refreshToken,
            persistTo: paths,
            rejectedAccessTokens: rejectedAccess
        )
        return outcome.credentials
    }

    func syncValidatedCopies(
        _ validated: Credentials,
        at paths: [String],
        rejectedAccessTokens: Set<String> = [],
        rejectedRefreshTokens: Set<String> = []
    ) async {
        let donorPaths = (validated.authFile.hasPrefix("/") || validated.authFile.hasPrefix("~"))
            ? [validated.authFile]
            : []
        let writablePaths = uniqueRefreshPaths(paths).filter { !isLegacyCPAArchivePath($0) }
        guard !writablePaths.isEmpty else { return }
        let lockPaths = uniqueRefreshPaths(paths + donorPaths).filter { !isLegacyCPAArchivePath($0) }
        let key = Self.refreshLockKey(creds: validated, path: writablePaths.first, refreshToken: validated.refreshToken ?? "")
        _ = try? await CodexOAuthRefreshSerializer.shared.run(key: key) {
            try await CodexCredentialPolicy.withCodexAuthFileLock(
                paths: lockPaths,
                homeDirectory: self.homeDirectory,
                timeoutSeconds: self.timeoutSeconds
            ) {
                guard let copies = try? self.sameAccountCopies(of: validated, at: writablePaths) else { return }
                self.syncStaleCopies(
                    copies,
                    to: validated,
                    rejectedAccessTokens: rejectedAccessTokens,
                    rejectedRefreshTokens: rejectedRefreshTokens
                )
            }
        }
    }

    /// `paths` 是同一账号的全部副本，第一个是凭据自己的文件。锁内重读全部副本：
    /// 等锁期间 CPA、Codex CLI 或并发请求可能已经轮换过 token，旧 refresh_token 不能再用。
    func performSerializedRefresh(
        _ creds: Credentials,
        fallbackRefreshToken: String,
        persistTo paths: [String],
        rejectedAccessToken: String? = nil
    ) async throws -> Credentials {
        let rejectedAccess = rejectedAccessToken.map { Set([$0]) } ?? []
        let outcome = try await performSerializedRefreshOutcome(
            creds,
            fallbackRefreshToken: fallbackRefreshToken,
            persistTo: paths,
            rejectedAccessTokens: rejectedAccess,
            rejectedRefreshTokens: []
        )
        return outcome.credentials
    }

    private func performSerializedRefreshOutcome(
        _ creds: Credentials,
        fallbackRefreshToken: String,
        persistTo paths: [String],
        rejectedAccessTokens: Set<String>,
        rejectedRefreshTokens: Set<String>
    ) async throws -> RefreshOutcome {
        let paths = uniqueRefreshPaths(paths).filter { !isLegacyCPAArchivePath($0) }
        guard !paths.isEmpty else {
            throw ProviderError("read_only_archive", "Legacy CPA archive credentials are read-only while managed CPA is paused.")
        }
        return try await CodexCredentialPolicy.withCodexAuthFileLock(
            paths: paths,
            homeDirectory: homeDirectory,
            timeoutSeconds: timeoutSeconds
        ) {
            try await self.performLockedRefreshOutcome(
                creds,
                fallbackRefreshToken: fallbackRefreshToken,
                paths: paths,
                rejectedAccessTokens: rejectedAccessTokens,
                rejectedRefreshTokens: rejectedRefreshTokens
            )
        }
    }

    struct GuardedCredentialPreparation: Sendable {
        let credentials: Credentials
        let allowSaturatedReadOnlyProbe: Bool
    }

    private static func guardLookupKeys(for creds: Credentials, credentialPath: String? = nil) -> [String] {
        let identityKey = CodexAccountIdentity(
            accountId: creds.accountId,
            userId: creds.jwtUserId,
            email: creds.accountEmail
        ).nativeKey
        return CodexRefreshGuardStore.lookupKeys(
            identityKey: identityKey,
            credentialPath: credentialPath ?? creds.authFile
        )
    }

    private static func isCapacityExceededByGuardDocument(
        _ creds: Credentials,
        doc: CodexRefreshGuardStore.Document,
        credentialPath: String? = nil
    ) -> Bool {
        for key in guardLookupKeys(for: creds, credentialPath: credentialPath) {
            if doc.entriesByIdentity[key]?.isCapacityExceeded == true {
                return true
            }
        }
        return false
    }

    private static func canAttemptSaturatedReadOnlyProbe(
        _ creds: Credentials,
        entry: CodexRefreshGuardStore.Entry
    ) -> Bool {
        guard entry.isCapacityExceeded, !creds.isApiKeyMode, !creds.needsRefresh else { return false }
        let accessDigest = CodexCredentialPolicy.tokenDigest(creds.accessToken)
        let refreshDigest = creds.refreshToken.flatMap { $0.isEmpty ? nil : CodexCredentialPolicy.tokenDigest($0) }
        let issuedAt = CodexCredentialPolicy.jwtIssuedAt(creds.accessToken)
        if entry.matchesExactBurned(accessDigest: accessDigest, refreshDigest: refreshDigest) {
            return false
        }
        if let refreshDigest,
           entry.matchesOverflowFilter(accessDigest: nil, refreshDigest: refreshDigest) {
            return false
        }
        if entry.isVerifiedRecovery(accessDigest: accessDigest, refreshDigest: refreshDigest) {
            return true
        }
        if entry.matchesOverflowFilter(accessDigest: accessDigest, refreshDigest: nil) {
            return false
        }
        if entry.matchesCompactedFloor(accessIssuedAt: issuedAt > 0 ? issuedAt : nil) {
            return false
        }
        return true
    }

    static func canAttemptSaturatedReadOnlyRecovery(
        atPath path: String,
        entry: CodexRefreshGuardStore.Entry,
        homeDirectory: String
    ) -> Bool {
        guard entry.isCapacityExceeded else { return false }
        let expanded = NSString(string: path).expandingTildeInPath
        guard let creds = try? CodexProvider(homeDirectory: homeDirectory).loadCredentials(from: expanded) else {
            return false
        }
        return canAttemptSaturatedReadOnlyProbe(creds, entry: entry)
    }

    private static func isBurnedByGuardDocument(
        _ creds: Credentials,
        doc: CodexRefreshGuardStore.Document,
        checkRefresh: Bool,
        credentialPath: String? = nil,
        allowSaturatedReadOnlyProbe: Bool = false
    ) -> Bool {
        let accessDigest = CodexCredentialPolicy.tokenDigest(creds.accessToken)
        let credentialRefreshDigest = creds.refreshToken
            .flatMap { $0.isEmpty ? nil : CodexCredentialPolicy.tokenDigest($0) }
        let refreshDigest = checkRefresh ? credentialRefreshDigest : nil
        let issuedAt = CodexCredentialPolicy.jwtIssuedAt(creds.accessToken)
        for key in guardLookupKeys(for: creds, credentialPath: credentialPath) {
            guard let entry = doc.entriesByIdentity[key] else { continue }
            if entry.matchesBurned(
                accessDigest: accessDigest,
                refreshDigest: refreshDigest,
                credentialRefreshDigest: credentialRefreshDigest,
                accessIssuedAt: issuedAt > 0 ? issuedAt : nil,
                allowSaturatedReadOnlyProbe: allowSaturatedReadOnlyProbe
            ) {
                return true
            }
        }
        return doc.matchesExactBurnedRefresh(refreshDigest: refreshDigest)
    }

    func reloadGuardedCredentials(
        fallback: Credentials,
        credentialPath: String?,
        expectedIdentity: CodexAccountIdentity?
    ) throws -> Credentials {
        guard let credentialPath else { return fallback }
        let reloaded = try loadCredentials(from: credentialPath)
        guard !CodexCredentialPolicy.legacySubjectsConflict(
            lhsAccess: fallback.accessToken,
            lhsId: fallback.idToken,
            rhsAccess: reloaded.accessToken,
            rhsId: reloaded.idToken
        ) else {
            throw ProviderError("account_mismatch", "The auth file now belongs to a different Codex account.")
        }
        if let expectedIdentity {
            guard credentialIdentityIsCompatible(expectedIdentity, with: reloaded) else {
                throw ProviderError("account_mismatch", "The auth file belongs to a different Codex account. Reconnect this account.")
            }
        } else if !canReuseCredentials(fallback, reloaded) {
            throw ProviderError("account_mismatch", "The auth file now belongs to a different Codex account.")
        }
        return reloaded
    }

    private func evaluatePersistedGuardStop(
        for creds: Credentials,
        credentialPath: String?
    ) throws -> (stop: CodexRefreshGuardStore.UnpersistedStopRecord?, allowSaturatedReadOnlyProbe: Bool) {
        switch CodexRefreshGuardStore.load(homeDirectory: homeDirectory) {
        case .corrupted(let reason):
            throw CodexRefreshGuardStore.corruptedError(reason: reason)
        case .missing:
            return (nil, false)
        case .loaded(let doc):
            var allowSaturatedProbe = false
            var deferredStaleStops: [(guardKey: String, stop: CodexRefreshGuardStore.UnpersistedStopRecord)] = []
            for guardKey in Self.guardLookupKeys(for: creds, credentialPath: credentialPath) {
                guard let entry = doc.entriesByIdentity[guardKey] else { continue }
                let canAttemptSaturatedProbe = entry.isCapacityExceeded
                    && Self.canAttemptSaturatedReadOnlyProbe(creds, entry: entry)
                let stopEval = entry.evaluateUnpersistedStops(
                    credentialPath: credentialPath,
                    currentData: creds.sourceData,
                    guardDocument: doc,
                    allowPendingVerifiedRecoveryPassThrough: canAttemptSaturatedProbe
                )
                for staleStop in stopEval.staleStops {
                    deferredStaleStops.append((guardKey: guardKey, stop: staleStop))
                }
                if let stop = stopEval.matched {
                    return (stop, false)
                }
                if entry.isCapacityExceeded {
                    let accessDigest = CodexCredentialPolicy.tokenDigest(creds.accessToken)
                    let refreshDigest = creds.refreshToken.flatMap { $0.isEmpty ? nil : CodexCredentialPolicy.tokenDigest($0) }
                    if entry.matchesExactBurned(accessDigest: accessDigest, refreshDigest: refreshDigest)
                        || (refreshDigest.map { entry.matchesOverflowFilter(accessDigest: nil, refreshDigest: $0) } ?? false) {
                        throw ProviderError(
                            "refresh_token_reused",
                            "The Codex credential has already been rotated. Sign in again to generate a new credential."
                        )
                    }
                    if canAttemptSaturatedProbe {
                        allowSaturatedProbe = true
                    } else {
                        throw CodexRefreshGuardStore.capacityExceededError()
                    }
                }
            }
            if !allowSaturatedProbe {
                for stale in deferredStaleStops {
                    CodexRefreshGuardStore.clearUnpersistedStop(
                        homeDirectory: homeDirectory,
                        identityKey: stale.guardKey,
                        consumedPath: stale.stop.consumedPath,
                        consumedTokenFingerprint: stale.stop.consumedTokenFingerprint
                    )
                }
            }
            return (nil, allowSaturatedProbe)
        }
    }

    private func commitVerifiedSaturatedRecovery(
        for creds: Credentials,
        credentialPath: String?
    ) throws {
        let lookupKeys = Self.guardLookupKeys(for: creds, credentialPath: credentialPath)
        guard !lookupKeys.isEmpty else { return }
        let verifiedChain = CodexRefreshGuardStore.BurnedChainRecord(
            refreshTokenDigest: creds.refreshToken.flatMap { $0.isEmpty ? nil : CodexCredentialPolicy.tokenDigest($0) } ?? "",
            accessTokenDigest: CodexCredentialPolicy.tokenDigest(creds.accessToken),
            accessTokenIssuedAt: {
                let iat = tokenIssuedAt(creds.accessToken)
                return iat > 0 ? iat : nil
            }()
        )
        try CodexRefreshGuardStore.completeVerifiedRecovery(
            homeDirectory: homeDirectory,
            applicableIdentityKeys: lookupKeys,
            credentialPath: credentialPath,
            currentData: creds.sourceData,
            allowAccessOverflowRecovery: false,
            verifiedChain: verifiedChain
        )
    }

    /// Shared provider-level durable guard boundary: serializes with in-flight OAuth refreshes
    /// (in-process and existing cross-process lock), reloads fresh persisted tokens if rotated,
    /// and fails closed on corrupted/saturated guards or unresolved unpersisted stops even when
    /// proactive refresh is deferred (Desktop/CLI running) or callers bypass ProviderEngine.
    func prepareCredentialWithDurableGuard(
        creds: Credentials,
        credentialPath: String?,
        expectedIdentity: CodexAccountIdentity?
    ) async throws -> GuardedCredentialPreparation {
        guard !creds.isApiKeyMode else {
            return GuardedCredentialPreparation(credentials: creds, allowSaturatedReadOnlyProbe: false)
        }
        let lockKey = Self.refreshLockKey(creds: creds, path: credentialPath, refreshToken: creds.refreshToken ?? "")
        return try await CodexOAuthRefreshSerializer.shared.run(key: lockKey) {
            var current = try self.reloadGuardedCredentials(
                fallback: creds,
                credentialPath: credentialPath,
                expectedIdentity: expectedIdentity
            )
            var eval = try self.evaluatePersistedGuardStop(
                for: current,
                credentialPath: credentialPath
            )
            if let matchedStop = eval.stop {
                let lockCandidates = [matchedStop.consumedPath, credentialPath].compactMap { $0 }
                try await CodexRefreshGuardStore.waitForExistingAuthLockIfPresent(
                    paths: lockCandidates,
                    homeDirectory: self.homeDirectory,
                    timeoutSeconds: self.timeoutSeconds
                )
                current = try self.reloadGuardedCredentials(
                    fallback: creds,
                    credentialPath: credentialPath,
                    expectedIdentity: expectedIdentity
                )
                eval = try self.evaluatePersistedGuardStop(
                    for: current,
                    credentialPath: credentialPath
                )
                if let persistedStop = eval.stop {
                    throw ProviderError(persistedStop.errorCode, persistedStop.errorMessage)
                }
            }
            return GuardedCredentialPreparation(
                credentials: current,
                allowSaturatedReadOnlyProbe: eval.allowSaturatedReadOnlyProbe
            )
        }
    }

    func ensureNotBurnedBeforeNetwork(
        _ creds: Credentials,
        proactiveRefreshFailure: ProviderError?,
        allowSaturatedReadOnlyProbe: Bool = false
    ) throws {
        guard !creds.isApiKeyMode else { return }
        let checkRefresh = creds.unpersistedSourceData == nil
        let fallbackError = proactiveRefreshFailure ?? ProviderError(
            "refresh_token_reused",
            "The Codex credential has already been rotated. Sign in again to reconnect this account."
        )
        if Self.isBurnedAccessToken(creds.accessToken)
            || (checkRefresh && Self.isBurnedRefreshToken(creds.refreshToken)) {
            throw fallbackError
        }
        switch CodexRefreshGuardStore.load(homeDirectory: homeDirectory) {
        case .corrupted(let reason):
            throw CodexRefreshGuardStore.corruptedError(reason: reason)
        case .missing:
            return
        case .loaded(let doc):
            if !allowSaturatedReadOnlyProbe,
               Self.isCapacityExceededByGuardDocument(creds, doc: doc) {
                throw CodexRefreshGuardStore.capacityExceededError()
            }
            if Self.isBurnedByGuardDocument(
                creds,
                doc: doc,
                checkRefresh: checkRefresh,
                allowSaturatedReadOnlyProbe: allowSaturatedReadOnlyProbe
            ) {
                throw fallbackError
            }
        }
    }

    private func performLockedRefreshOutcome(
        _ creds: Credentials,
        fallbackRefreshToken: String,
        paths: [String],
        rejectedAccessTokens: Set<String>,
        rejectedRefreshTokens: Set<String>
    ) async throws -> RefreshOutcome {
        var copies = try sameAccountCopies(of: creds, at: paths)
        var rejectedAccess = rejectedAccessTokens
        var rejectedRefresh = rejectedRefreshTokens
        let persistedGuardKeys = Self.guardLookupKeys(for: creds)
        let persistedGuardDoc: CodexRefreshGuardStore.Document?
        switch CodexRefreshGuardStore.load(homeDirectory: homeDirectory) {
        case .corrupted(let reason):
            throw CodexRefreshGuardStore.corruptedError(reason: reason)
        case .missing:
            persistedGuardDoc = nil
        case .loaded(let doc):
            if Self.isCapacityExceededByGuardDocument(creds, doc: doc) {
                throw CodexRefreshGuardStore.capacityExceededError()
            }
            persistedGuardDoc = doc
        }

        func isPersistedOrActiveBurnedRefresh(_ token: String?, accessToken: String?) -> Bool {
            guard let token, !token.isEmpty else { return false }
            if Self.isBurnedRefreshToken(token) { return true }
            guard let doc = persistedGuardDoc else { return false }
            let rtDigest = CodexCredentialPolicy.tokenDigest(token)
            if doc.matchesExactBurnedRefresh(refreshDigest: rtDigest) { return true }
            let issuedAt = accessToken.map { self.tokenIssuedAt($0) } ?? 0
            return persistedGuardKeys.contains { key in
                doc.entriesByIdentity[key]?.matchesBurned(
                    accessDigest: nil,
                    refreshDigest: rtDigest,
                    credentialRefreshDigest: rtDigest,
                    accessIssuedAt: issuedAt > 0 ? issuedAt : nil
                ) == true
            }
        }

        func isPersistedOrActiveBurnedAccess(_ token: String, refreshToken: String?) -> Bool {
            if Self.isBurnedAccessToken(token) { return true }
            guard let doc = persistedGuardDoc else { return false }
            let atDigest = CodexCredentialPolicy.tokenDigest(token)
            let rtDigest = refreshToken.flatMap { $0.isEmpty ? nil : CodexCredentialPolicy.tokenDigest($0) }
            let issuedAt = self.tokenIssuedAt(token)
            return persistedGuardKeys.contains { key in
                doc.entriesByIdentity[key]?.matchesBurned(
                    accessDigest: atDigest,
                    refreshDigest: nil,
                    credentialRefreshDigest: rtDigest,
                    accessIssuedAt: issuedAt > 0 ? issuedAt : nil
                ) == true
            }
        }

        func viableCandidates(from list: [CredentialCopy]) -> [Credentials] {
            list.map(\.creds).filter { candidate in
                let isRefreshRejected = candidate.refreshToken.map { rejectedRefresh.contains($0) } ?? false
                guard !isRefreshRejected else { return false }
                let isAccessBurned = isPersistedOrActiveBurnedAccess(candidate.accessToken, refreshToken: candidate.refreshToken)
                let isRefreshBurned = isPersistedOrActiveBurnedRefresh(candidate.refreshToken, accessToken: candidate.accessToken)
                guard !isAccessBurned, !isRefreshBurned else { return false }
                let hasUntriedAccess = !rejectedAccess.contains(candidate.accessToken)
                    && !candidate.needsRefresh
                let hasUntriedRefresh = candidate.refreshToken.map {
                    !$0.isEmpty && !rejectedRefresh.contains($0)
                } ?? false
                return hasUntriedAccess || hasUntriedRefresh
            }
        }

        var current: Credentials
        if let selected = freshest(
            viableCandidates(from: copies),
            rejectedAccessTokens: rejectedAccess,
            rejectedRefreshTokens: rejectedRefresh
        ) {
            current = selected
        } else if copies.isEmpty,
                  !isLegacyCPAArchivePath(creds.authFile),
                  !isPersistedOrActiveBurnedAccess(creds.accessToken, refreshToken: creds.refreshToken),
                  !isPersistedOrActiveBurnedRefresh(creds.refreshToken, accessToken: creds.accessToken),
                  (!rejectedAccess.contains(creds.accessToken) && !creds.needsRefresh)
                    || (!fallbackRefreshToken.isEmpty && !rejectedRefresh.contains(fallbackRefreshToken) && !isPersistedOrActiveBurnedRefresh(fallbackRefreshToken, accessToken: creds.accessToken)) {
            current = creds
        } else if copies.isEmpty, isLegacyCPAArchivePath(creds.authFile) {
            throw ProviderError("read_only_archive", "Legacy CPA archive credentials are read-only while managed CPA is paused.")
        } else {
            throw ProviderError("refresh_token_reused", "Codex OAuth refresh token has already been used.")
        }

        while true {
            // Never overwrite other copies with an adopted local candidate before
            // requestUsage validates it; syncValidatedCopies heals stale/rejected
            // copies only after a 200 OK usage response.
            if !rejectedAccess.contains(current.accessToken), !isPersistedOrActiveBurnedAccess(current.accessToken, refreshToken: current.refreshToken), !current.needsRefresh {
                return RefreshOutcome(
                    credentials: current,
                    didMintNewToken: false,
                    rejectedAccessTokens: rejectedAccess,
                    rejectedRefreshTokens: rejectedRefresh
                )
            }

            let token = current.refreshToken ?? fallbackRefreshToken
            guard !token.isEmpty,
                  !rejectedRefresh.contains(token),
                  !isPersistedOrActiveBurnedAccess(current.accessToken, refreshToken: token),
                  !isPersistedOrActiveBurnedRefresh(token, accessToken: current.accessToken) else {
                throw ProviderError("refresh_token_reused", "Codex OAuth refresh token has already been used.")
            }

            // Cancellation before dispatching POST must never install a false guard.
            try Task.checkCancellation()

            let burnedChain = CredentialWriteRecorder.BurnedRefreshChain(
                refreshTokenDigest: CodexCredentialPolicy.tokenDigest(token),
                accessTokenDigest: CodexCredentialPolicy.tokenDigest(current.accessToken)
            )
            let currentIssuedAt = tokenIssuedAt(current.accessToken)
            let guardChainRecord = CodexRefreshGuardStore.BurnedChainRecord(
                refreshTokenDigest: burnedChain.refreshTokenDigest,
                accessTokenDigest: burnedChain.accessTokenDigest,
                accessTokenIssuedAt: currentIssuedAt > 0 ? currentIssuedAt : nil
            )
            let consumedIdentityKey = CodexAccountIdentity(
                accountId: current.accountId,
                userId: current.jwtUserId,
                email: current.accountEmail
            ).nativeKey
            let consumedFilePath: String? = (current.authFile.hasPrefix("/") || current.authFile.hasPrefix("~"))
                ? URL(fileURLWithPath: NSString(string: current.authFile).expandingTildeInPath)
                    .resolvingSymlinksInPath()
                    .standardizedFileURL
                    .path
                : nil
            let consumedTokenFP = CodexCredentialPolicy.credentialTokenFingerprint(data: current.sourceData)
            let copyFingerprints = Set(copies.compactMap {
                CodexCredentialPolicy.credentialTokenFingerprint(data: $0.creds.sourceData)
            })
            let walGuardKey = consumedIdentityKey
                ?? consumedFilePath.map { "path:\(AccountCredentialStore.normalizedAuthFilePath($0))" }
            var walLookupKeys = Self.guardLookupKeys(for: current, credentialPath: consumedFilePath)
            for key in persistedGuardKeys where !walLookupKeys.contains(key) {
                walLookupKeys.append(key)
            }
            var walRecorded = false
            var walPreviouslyBurned = false
            var walWasVerifiedRecovery = false
            var walRemovedSameAccessVerified: [CodexRefreshGuardStore.BurnedChainRecord] = []
            if let walGuardKey, let consumedFilePath, let consumedTokenFP {
                let dispatchRecord = try CodexRefreshGuardStore.recordInFlightDispatch(
                    homeDirectory: homeDirectory,
                    identityKey: walGuardKey,
                    lookupKeys: walLookupKeys,
                    chain: guardChainRecord,
                    consumedPath: consumedFilePath,
                    consumedTokenFingerprint: consumedTokenFP,
                    credentialTokenFingerprints: copyFingerprints
                )
                walPreviouslyBurned = dispatchRecord.wasPreviouslyBurned
                walWasVerifiedRecovery = dispatchRecord.wasVerifiedRecovery
                walRemovedSameAccessVerified = dispatchRecord.removedSameAccessVerifiedChains
                walRecorded = true
            }

            // Shield the OAuth POST + disk persist transaction from caller cancellation once
            // dispatched so a server-side token rotation is either persisted or durably guarded.
            let capturedCopies = copies
            let capturedCurrent = current
            let refreshTx = Task { () -> Result<Credentials, Error> in
                do {
                    var refreshed = try await self.performOAuthRefreshWithDeadline(capturedCurrent, refreshToken: token)
                    var writtenPaths = Set<String>()
                    let normalizedRefreshedPath = AccountCredentialStore.normalizedAuthFilePath(refreshed.authFile)
                    for copy in capturedCopies where (copy.creds.accessToken == capturedCurrent.accessToken || copy.creds.refreshToken == token)
                        && writtenPaths.insert(copy.path).inserted {
                        if let writtenData = self.persistRefreshedCredentials(
                            refreshed,
                            replacing: copy.creds,
                            to: copy.path,
                            onlyConsumedChain: true,
                            consumedAccessToken: capturedCurrent.accessToken,
                            consumedRefreshToken: token
                        ), AccountCredentialStore.normalizedAuthFilePath(copy.path) == normalizedRefreshedPath {
                            refreshed.sourceData = writtenData
                        }
                    }
                    return .success(refreshed)
                } catch {
                    return .failure(error)
                }
            }

            switch await refreshTx.value {
            case .success(var refreshed):
                let didRotateAccess = refreshed.accessToken != current.accessToken
                let didRotateRefresh = refreshed.refreshToken != token
                if didRotateAccess {
                    rejectedAccess.insert(current.accessToken)
                }
                if didRotateRefresh {
                    rejectedRefresh.insert(token)
                }
                if refreshed.sourceData != nil {
                    if walRecorded, let walGuardKey, let consumedTokenFP {
                        let preservedVerified: CodexRefreshGuardStore.BurnedChainRecord? = (walWasVerifiedRecovery && (!didRotateRefresh || !didRotateAccess))
                            ? CodexRefreshGuardStore.BurnedChainRecord(
                                refreshTokenDigest: CodexCredentialPolicy.tokenDigest(refreshed.refreshToken ?? token),
                                accessTokenDigest: CodexCredentialPolicy.tokenDigest(refreshed.accessToken),
                                accessTokenIssuedAt: {
                                    let iat = tokenIssuedAt(refreshed.accessToken)
                                    return iat > 0 ? iat : nil
                                }()
                            )
                            : nil
                        CodexRefreshGuardStore.completePersistedRefresh(
                            homeDirectory: homeDirectory,
                            identityKey: walGuardKey,
                            chain: guardChainRecord,
                            didRotateRefreshToken: didRotateRefresh,
                            didRotateAccessToken: didRotateAccess,
                            wasPreviouslyBurned: walPreviouslyBurned,
                            consumedPath: consumedFilePath,
                            consumedTokenFingerprint: consumedTokenFP,
                            preservedVerifiedChain: preservedVerified,
                            restoredVerifiedChains: didRotateAccess ? [] : walRemovedSameAccessVerified
                        )
                    }
                    try Task.checkCancellation()
                } else {
                    let effectiveBurnedChain = CredentialWriteRecorder.BurnedRefreshChain(
                        refreshTokenDigest: burnedChain.refreshTokenDigest,
                        accessTokenDigest: didRotateAccess ? burnedChain.accessTokenDigest : ""
                    )
                    refreshed.unpersistedSourceData = current.sourceData
                    refreshed.unpersistedBurnedChain = effectiveBurnedChain
                    refreshed.unpersistedIdentityKey = consumedIdentityKey
                    if let consumedFilePath {
                        CredentialWriteRecorder.current?.recordDecisive(
                            url: URL(fileURLWithPath: consumedFilePath),
                            provenance: .unpersistedMint(
                                consumedDiskData: current.sourceData,
                                burnedChain: effectiveBurnedChain,
                                identityKey: consumedIdentityKey
                            )
                        )
                    }
                    if didRotateRefresh {
                        CredentialWriteRecorder.current?.recordBurnedRefreshChain(
                            effectiveBurnedChain,
                            identityKey: consumedIdentityKey
                        )
                    }
                    if walRecorded, let walGuardKey, didRotateRefresh, !didRotateAccess {
                        CodexRefreshGuardStore.downgradeInFlightBurnToRefreshOnly(
                            homeDirectory: homeDirectory,
                            identityKey: walGuardKey,
                            chain: guardChainRecord,
                            wasPreviouslyBurned: walPreviouslyBurned,
                            restoredVerifiedChains: walRemovedSameAccessVerified
                        )
                    }
                    try Task.checkCancellation()
                }
                return RefreshOutcome(
                    credentials: refreshed,
                    didMintNewToken: true,
                    rejectedAccessTokens: rejectedAccess,
                    rejectedRefreshTokens: rejectedRefresh
                )
            case .failure(let txError):
                let isDefinitePreDispatch = CodexCredentialPolicy.isDefinitePreDispatchTransportError(txError)
                let definiteServerProviderError: ProviderError? = {
                    guard let err = txError as? ProviderError,
                          CodexCredentialPolicy.definiteNonRotationRefreshErrorCodes.contains(err.code) else {
                        return nil
                    }
                    return err
                }()
                if isDefinitePreDispatch || definiteServerProviderError != nil {
                    if walRecorded, let walGuardKey, let consumedTokenFP {
                        let restoreVerifiedRecovery = walWasVerifiedRecovery
                            && (isDefinitePreDispatch || definiteServerProviderError?.code == "invalid_url")
                        CodexRefreshGuardStore.rollbackInFlightDispatch(
                            homeDirectory: homeDirectory,
                            identityKey: walGuardKey,
                            chain: guardChainRecord,
                            consumedPath: consumedFilePath,
                            consumedTokenFingerprint: consumedTokenFP,
                            wasPreviouslyBurned: walPreviouslyBurned,
                            wasVerifiedRecovery: restoreVerifiedRecovery,
                            restoredVerifiedChains: walRemovedSameAccessVerified
                        )
                    }
                    try Task.checkCancellation()
                    if let serverError = definiteServerProviderError, Self.refreshTokenWasRejected(serverError) {
                        rejectedAccess.insert(current.accessToken)
                        rejectedRefresh.insert(token)
                        copies = (try? sameAccountCopies(of: creds, at: paths)) ?? copies
                        guard let newer = freshest(
                            viableCandidates(from: copies),
                            rejectedAccessTokens: rejectedAccess,
                            rejectedRefreshTokens: rejectedRefresh
                        ) else {
                            throw serverError
                        }
                        current = newer
                        continue
                    }
                    if let serverError = definiteServerProviderError {
                        throw serverError
                    }
                    throw CodexCredentialPolicy.refreshTransportFailure(txError)
                }

                // Ambiguous post-dispatch failure (5xx, unknown HTTP status, timeout, dropped connection, truncated 200 JSON,
                // or cross-account OAuth mismatch): server may have rotated refresh_token; fail closed and keep WAL guard active.
                let mismatchError = (txError as? ProviderError).flatMap { $0.code == "account_mismatch" ? $0 : nil }
                let ambiguousMessage = "Codex OAuth refresh returned an ambiguous server or network failure after sending the request; token state is unknown. Sign in again or replace the auth file before refreshing."
                if let consumedFilePath {
                    CredentialWriteRecorder.current?.recordDecisive(
                        url: URL(fileURLWithPath: consumedFilePath),
                        provenance: .unpersistedMint(
                            consumedDiskData: current.sourceData,
                            burnedChain: burnedChain,
                            identityKey: consumedIdentityKey
                        )
                    )
                }
                CredentialWriteRecorder.current?.recordBurnedRefreshChain(
                    burnedChain,
                    identityKey: consumedIdentityKey
                )
                if walRecorded, let walGuardKey, let consumedFilePath, let consumedTokenFP {
                    CodexRefreshGuardStore.updateUnpersistedStop(
                        homeDirectory: homeDirectory,
                        identityKey: walGuardKey,
                        consumedPath: consumedFilePath,
                        consumedTokenFingerprint: consumedTokenFP,
                        credentialTokenFingerprints: copyFingerprints,
                        burnedChain: guardChainRecord,
                        errorCode: mismatchError?.code ?? "auth_persist_failed",
                        errorMessage: mismatchError?.message ?? ambiguousMessage,
                        suppressCacheProjection: Task.isCancelled
                    )
                }
                try Task.checkCancellation()
                if let mismatchError {
                    throw mismatchError
                }
                throw ProviderError("auth_persist_failed", ambiguousMessage)
            }
        }
    }

    private struct CredentialCopy {
        let path: String
        let creds: Credentials
    }

    /// 凭据自己的文件换了账号必须报错；其他副本换了账号只跳过，不读也不写。
    private func sameAccountCopies(of creds: Credentials, at paths: [String]) throws -> [CredentialCopy] {
        var copies: [CredentialCopy] = []
        for (index, path) in paths.enumerated() {
            guard let disk = try? loadCredentials(from: path), !disk.isApiKeyMode else { continue }
            guard canReuseCredentials(creds, disk) else {
                if index == 0 {
                    throw ProviderError("account_mismatch", "The auth file now belongs to a different Codex account.")
                }
                continue
            }
            copies.append(CredentialCopy(path: path, creds: disk))
            if let alt = disk.sameSecondAlternateCredentials {
                copies.append(CredentialCopy(path: path, creds: alt))
            }
        }
        return copies
    }

    /// 先排除已被接口拒绝的 refresh_token 链，再取签发时间最新的一份；
    /// 签发时间相同时，排除刚被 usage 401 拒绝的 access_token，其余保留靠前的（凭据自己的文件）。
    private func freshest(
        _ candidates: [Credentials],
        rejectedAccessTokens: Set<String> = [],
        rejectedRefreshTokens: Set<String> = []
    ) -> Credentials? {
        candidates.reduce(nil) { best, candidate in
            guard let best else { return candidate }
            if !rejectedRefreshTokens.isEmpty {
                let bestRejected = best.refreshToken.map { rejectedRefreshTokens.contains($0) } ?? false
                let candidateRejected = candidate.refreshToken.map { rejectedRefreshTokens.contains($0) } ?? false
                if bestRejected != candidateRejected {
                    return candidateRejected ? best : candidate
                }
            }
            let candidateAt = tokenIssuedAt(candidate.accessToken)
            let bestAt = tokenIssuedAt(best.accessToken)
            if candidateAt != bestAt {
                return candidateAt > bestAt ? candidate : best
            }
            if !rejectedAccessTokens.isEmpty {
                let bestRejected = rejectedAccessTokens.contains(best.accessToken)
                let candidateRejected = rejectedAccessTokens.contains(candidate.accessToken)
                if bestRejected != candidateRejected {
                    return candidateRejected ? best : candidate
                }
            }
            return best
        }
    }

    /// Returns true if `diskData` contains ANY unrejected token group (effective primary, alternate, flat, or nested)
    /// whose `(accessToken, refreshToken)` is at least as fresh as `adopted` and differs from `adopted`'s pair.
    private func snapshotContainsProtectedPeerOrFresher(
        data diskData: Data,
        disk: Credentials,
        comparedTo adopted: Credentials,
        rejectedAccessTokens: Set<String>,
        rejectedRefreshTokens: Set<String>
    ) -> Bool {
        let adoptedAt = tokenIssuedAt(adopted.accessToken)
        func pairIsProtected(access: String?, refresh: String?, isBorrowedEffectiveRefresh: Bool) -> Bool {
            guard access != nil || refresh != nil else { return false }
            let isRejected: Bool = {
                if let refresh, rejectedRefreshTokens.contains(refresh) { return true }
                if let access, rejectedAccessTokens.contains(access) {
                    if access == adopted.accessToken, let refresh, refresh != adopted.refreshToken {
                        return false
                    }
                    return true
                }
                return false
            }()
            guard !isRejected else { return false }
            let distinctAccess = access != nil && access != adopted.accessToken
            let distinctRefresh = refresh != nil && refresh != adopted.refreshToken
            guard distinctAccess || distinctRefresh else { return false }
            if let access {
                return tokenIssuedAt(access) >= adoptedAt
            }
            // Refresh-only group: protect only independent refresh chains (not an already-stale borrowed effective refresh).
            return !isBorrowedEffectiveRefresh || tokenIssuedAt(disk.accessToken) >= adoptedAt
        }
        if pairIsProtected(access: disk.accessToken, refresh: disk.refreshToken, isBorrowedEffectiveRefresh: false) {
            return true
        }
        if let alt = disk.sameSecondAlternateCredentials,
           pairIsProtected(access: alt.accessToken, refresh: alt.refreshToken, isBorrowedEffectiveRefresh: false) {
            return true
        }
        if let json = try? JSONSerialization.jsonObject(with: diskData) as? [String: Any] {
            let flat = CodexCredentialPolicy.tokenFields(json)
            if pairIsProtected(
                access: flat.access,
                refresh: flat.refresh,
                isBorrowedEffectiveRefresh: flat.access == nil && flat.refresh != nil && flat.refresh == disk.refreshToken
            ) {
                return true
            }
            if let nestedDict = json["tokens"] as? [String: Any] {
                let nested = CodexCredentialPolicy.tokenFields(nestedDict)
                if pairIsProtected(
                    access: nested.access,
                    refresh: nested.refresh,
                    isBorrowedEffectiveRefresh: nested.access == nil && nested.refresh != nil && nested.refresh == disk.refreshToken
                ) {
                    return true
                }
            }
        }
        return false
    }

    /// 把已通过校验的 token 补写到更旧（或已证实失效）的副本，免得它们之后拿已作废的 refresh_token 去刷新。
    /// 若两份副本同秒签发且尚未证实哪份失效，不覆盖另一份副本。
    private func syncStaleCopies(
        _ copies: [CredentialCopy],
        to adopted: Credentials,
        rejectedAccessTokens: Set<String> = [],
        rejectedRefreshTokens: Set<String> = []
    ) {
        guard !Self.isBurnedAccessToken(adopted.accessToken),
              !Self.isBurnedRefreshToken(adopted.refreshToken) else {
            return
        }
        switch CodexRefreshGuardStore.load(homeDirectory: homeDirectory) {
        case .corrupted:
            return
        case .loaded(let doc):
            if Self.isBurnedByGuardDocument(adopted, doc: doc, checkRefresh: adopted.unpersistedSourceData == nil) {
                return
            }
        case .missing:
            break
        }
        if adopted.authFile.hasPrefix("/") || adopted.authFile.hasPrefix("~") {
            let expandedDonor = NSString(string: adopted.authFile).expandingTildeInPath
            if adopted.sourceData != nil {
                guard let donorData = FileManager.default.contents(atPath: expandedDonor),
                      let donorDisk = try? loadCredentials(from: expandedDonor, data: donorData),
                      !donorDisk.isApiKeyMode,
                      canReuseCredentials(adopted, donorDisk) else {
                    return
                }
                let donorMatchesPrimary = donorDisk.accessToken == adopted.accessToken
                    && donorDisk.refreshToken == adopted.refreshToken
                let donorMatchesAlternate = donorDisk.sameSecondAlternateCredentials.map { alt in
                    alt.accessToken == adopted.accessToken && alt.refreshToken == adopted.refreshToken
                } ?? false
                guard donorMatchesPrimary || donorMatchesAlternate,
                      !snapshotContainsProtectedPeerOrFresher(
                          data: donorData,
                          disk: donorDisk,
                          comparedTo: adopted,
                          rejectedAccessTokens: rejectedAccessTokens,
                          rejectedRefreshTokens: rejectedRefreshTokens
                      ) else {
                    return
                }
            } else if let donorData = FileManager.default.contents(atPath: expandedDonor),
                      let donorDisk = try? loadCredentials(from: expandedDonor, data: donorData),
                      !donorDisk.isApiKeyMode,
                      canReuseCredentials(adopted, donorDisk),
                      snapshotContainsProtectedPeerOrFresher(
                          data: donorData,
                          disk: donorDisk,
                          comparedTo: adopted,
                          rejectedAccessTokens: rejectedAccessTokens,
                          rejectedRefreshTokens: rejectedRefreshTokens
                      ) {
                return
            }
        }
        let adoptedAt = tokenIssuedAt(adopted.accessToken)
        func isRejected(_ candidate: Credentials) -> Bool {
            if let rt = candidate.refreshToken, rejectedRefreshTokens.contains(rt) {
                return true
            }
            if rejectedAccessTokens.contains(candidate.accessToken) {
                if candidate.accessToken == adopted.accessToken,
                   let rt = candidate.refreshToken,
                   rt != adopted.refreshToken {
                    return false
                }
                return true
            }
            return false
        }
        func isDistinctFresherOrPeer(_ candidate: Credentials) -> Bool {
            !isRejected(candidate)
                && tokenIssuedAt(candidate.accessToken) >= adoptedAt
                && (candidate.accessToken != adopted.accessToken
                    || (candidate.refreshToken != nil && candidate.refreshToken != adopted.refreshToken))
        }
        var protectedPaths = Set<String>()
        for copy in copies where isDistinctFresherOrPeer(copy.creds) {
            protectedPaths.insert(copy.path)
        }
        var writtenPaths = Set<String>()
        for copy in copies where copy.creds.accessToken != adopted.accessToken {
            guard !protectedPaths.contains(copy.path) else { continue }
            let copyAt = tokenIssuedAt(copy.creds.accessToken)
            let isStrictlyOlder = copyAt < adoptedAt
            let isProvenRejected = isRejected(copy.creds)
            guard isStrictlyOlder || isProvenRejected else { continue }
            if let diskData = FileManager.default.contents(atPath: copy.path),
               let currentDisk = try? loadCredentials(from: copy.path, data: diskData),
               snapshotContainsProtectedPeerOrFresher(
                   data: diskData,
                   disk: currentDisk,
                   comparedTo: adopted,
                   rejectedAccessTokens: rejectedAccessTokens,
                   rejectedRefreshTokens: rejectedRefreshTokens
               ) {
                protectedPaths.insert(copy.path)
                continue
            }
            if writtenPaths.insert(copy.path).inserted {
                persistRefreshedCredentials(
                    adopted,
                    replacing: copy.creds,
                    to: copy.path,
                    guardFresherDisk: true,
                    rejectedAccessTokens: rejectedAccessTokens,
                    rejectedRefreshTokens: rejectedRefreshTokens
                )
            }
        }
    }

    private static func refreshTokenWasRejected(_ error: ProviderError) -> Bool {
        ["refresh_token_reused", "refresh_token_invalid", "refresh_token_expired"].contains(error.code)
    }

    private static func isBurnedRefreshToken(_ token: String?) -> Bool {
        guard let token, !token.isEmpty,
              let burned = CredentialWriteRecorder.current?.burnedRefreshChains,
              !burned.isEmpty else {
            return false
        }
        let digest = CodexCredentialPolicy.tokenDigest(token)
        return burned.contains { !$0.refreshTokenDigest.isEmpty && $0.refreshTokenDigest == digest }
    }

    private static func isBurnedAccessToken(_ token: String) -> Bool {
        guard let burned = CredentialWriteRecorder.current?.burnedRefreshChains,
              !burned.isEmpty else {
            return false
        }
        let digest = CodexCredentialPolicy.tokenDigest(token)
        return burned.contains { !$0.accessTokenDigest.isEmpty && $0.accessTokenDigest == digest }
    }

    private func isLegacyCPAArchivePath(_ path: String) -> Bool {
        CodexCredentialPolicy.isLegacyCPAArchivePath(path, homeDirectory: homeDirectory)
    }

    private func credentialRefreshPaths(
        credentialPath: String?,
        sourcePath: String?,
        credentialId: String,
        nativeIdentityKey: String?
    ) -> [String] {
        if let credentialPath, isLegacyCPAArchivePath(credentialPath) {
            return []
        }
        let fallbackLivePaths = [
            "\(homeDirectory)/.codex/auth.json",
            "\(homeDirectory)/.codex/auth.json.bak"
        ].filter { FileManager.default.fileExists(atPath: $0) }
        let local = ([credentialPath, sourcePath] + fallbackLivePaths).compactMap { raw -> String? in
            let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !trimmed.isEmpty else { return nil }
            return NSString(string: trimmed).expandingTildeInPath
        }
        let linked = CodexLinkedCredentialCopies.paths(forCredentialId: credentialId, nativeIdentityKey: nativeIdentityKey)
        return uniqueRefreshPaths(local + linked).filter { !isLegacyCPAArchivePath($0) }
    }

    private func uniqueRefreshPaths(_ paths: [String]) -> [String] {
        var seen = Set<String>()
        var unique: [String] = []
        for path in paths {
            let normalized = AccountCredentialStore.normalizedAuthFilePath(path)
            guard !normalized.isEmpty, seen.insert(normalized).inserted else { continue }
            unique.append(path)
        }
        return unique
    }

    func deferProactiveRefresh(creds: Credentials, paths: [String]) -> Bool {
        let native = "\(homeDirectory)/.codex/auth.json"
        let normalizedNative = AccountCredentialStore.normalizedAuthFilePath(native)
        guard paths.contains(where: { AccountCredentialStore.normalizedAuthFilePath($0) == normalizedNative }),
              desktopIsRunning() || externalCLIIsRunning(),
              let live = try? loadCredentials(from: native) else { return false }
        // The eight-day heuristic is not a server rejection. Let Desktop or a running
        // Codex CLI own rotation until the current access token actually fails usage.
        return canReuseCredentials(creds, live)
    }

    /// Checks for a running external `codex` CLI process (excluding bundled `com.openai.codex` app helpers).
    private static func hasRunningExternalCodexCLI() -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-acxo", "pid=,comm="]
        process.terminationHandler = { _ in }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return false }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return false }
        let output = String(decoding: data, as: UTF8.self)
        let pids = output.split(separator: "\n").compactMap { rawLine -> Int32? in
            let parts = rawLine.split(whereSeparator: \.isWhitespace)
            guard parts.count == 2, parts[1] == "codex", let pid = Int32(parts[0]) else { return nil }
            return pid
        }
        guard !pids.isEmpty else { return false }
        var verifiedBundles = Set<String>()
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: "com.openai.codex") where !app.isTerminated {
            if let url = app.bundleURL {
                verifiedBundles.insert(url.standardizedFileURL.path)
                verifiedBundles.insert(url.resolvingSymlinksInPath().path)
            }
        }
        for pid in pids {
            var buffer = [CChar](repeating: 0, count: 4 * 1024)
            let length = Darwin.proc_pidpath(pid, &buffer, UInt32(buffer.count))
            guard length > 0 else { continue }
            let execPath = URL(fileURLWithPath: String(cString: buffer)).standardizedFileURL.path
            let isBundledDesktopHelper = verifiedBundles.contains { bundle in
                execPath.hasPrefix(bundle + "/Contents/Resources/codex-cli/")
                    || execPath == bundle + "/Contents/MacOS/codex"
                    || execPath.hasPrefix(bundle + "/Contents/Helpers/")
            }
            if !isBundledDesktopHelper {
                return true
            }
        }
        return false
    }

    private static func refreshLockKey(creds: Credentials, path: String?, refreshToken: String) -> String {
        CodexOAuthRefreshSerializer.lockKey(
            accountId: creds.accountId,
            userId: creds.jwtUserId,
            refreshToken: refreshToken,
            path: path
        )
    }

    private func performOAuthRefreshWithDeadline(_ creds: Credentials, refreshToken: String) async throws -> Credentials {
        let refreshDeadline = max(0.05, timeoutSeconds * 0.85)
        return try await withTimeout(seconds: refreshDeadline) {
            try await self.performOAuthRefresh(creds, refreshToken: refreshToken)
        }
    }

    private static let allowedOAuthIssuerOrigins: Set<String> = [
        "https://auth.openai.com"
    ]

    static func resolveRefreshURL(forIssuer issuer: String?) -> URL? {
        resolveOAuthEndpoint(issuer: issuer, clientId: nil).url
    }

    static func resolveOAuthEndpoint(issuer: String?, clientId: String?) -> (url: URL?, clientId: String, usedProvenance: Bool) {
        let defaultURL = URL(string: Self.refreshURL)
        guard let raw = issuer?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return (defaultURL, Self.oauthClientId, false)
        }
        guard let components = URLComponents(string: raw),
              components.scheme?.lowercased() == "https",
              let host = components.host?.lowercased(),
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil,
              components.port == nil || components.port == 443,
              components.path.isEmpty || components.path == "/" else {
            return (defaultURL, Self.oauthClientId, false)
        }
        let origin = "https://\(host)"
        guard allowedOAuthIssuerOrigins.contains(origin),
              let tokenURL = URL(string: "\(origin)/oauth/token") else {
            return (defaultURL, Self.oauthClientId, false)
        }
        let resolvedClientId = clientId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveClient = (resolvedClientId?.isEmpty == false) ? resolvedClientId! : Self.oauthClientId
        return (tokenURL, effectiveClient, true)
    }

    func performOAuthRefresh(_ creds: Credentials, refreshToken: String) async throws -> Credentials {
        let endpoint = Self.resolveOAuthEndpoint(issuer: creds.oauthIssuer, clientId: creds.oauthClientId)
        guard let url = endpoint.url else {
            throw ProviderError("invalid_url", "Codex OAuth refresh URL is invalid.")
        }
        var request = QuotaHTTP.request(url: url, timeout: timeoutSeconds)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(Self.requestUserAgent, forHTTPHeaderField: "User-Agent")
        let body: [String: Any] = [
            "grant_type": "refresh_token",
            "client_id": endpoint.clientId,
            "refresh_token": refreshToken
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await QuotaHTTP.data(for: request, allowRedirects: false)
        guard let http = response as? HTTPURLResponse else {
            throw ProviderError(
                "oauth_invalid_response",
                "Codex OAuth refresh returned a non-HTTP response."
            )
        }
        guard (200..<300).contains(http.statusCode) else {
            throw CodexCredentialPolicy.refreshFailure(statusCode: http.statusCode, data: data)
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let newAccess = stringValue(json["access_token"]) else {
            throw ProviderError(
                "oauth_invalid_response",
                "Codex OAuth refresh succeeded but returned no access token."
            )
        }

        let newRefresh = stringValue(json["refresh_token"]) ?? refreshToken
        let returnedIdToken = stringValue(json["id_token"])
        let newIdToken = returnedIdToken ?? (creds.idTokenWasBorrowed ? nil : creds.idToken)
        let retainedWorkspaceSwitchId = returnedIdToken == nil
            && CodexAccountIdentity.isWorkspaceSwitchedTokenPair(
                accessToken: newAccess,
                idToken: newIdToken,
                explicitAccountId: creds.accountId
            )
        let originalIdentity = CodexAccountIdentity(accountId: creds.accountId, userId: creds.jwtUserId, email: creds.accountEmail)
        let (newAccessIdentity, newIdIdentity) = CodexAccountIdentity.tokenPairIdentities(newAccess, newIdToken)
        let origTokenNativeUser = CodexAccountIdentity.tokenIdentity(creds.idToken, includeSubjectFallback: false).userId
            ?? CodexAccountIdentity.tokenIdentity(creds.accessToken, includeSubjectFallback: false).userId
        let newAccessNative = CodexAccountIdentity.tokenIdentity(newAccess, includeSubjectFallback: false)
        let newIdNative = CodexAccountIdentity.tokenIdentity(newIdToken, includeSubjectFallback: false)
        let origSubject = ((decodeJWTPayload(token: creds.idToken)?["sub"] as? String)
            ?? (decodeJWTPayload(token: creds.accessToken)?["sub"] as? String))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let newAccessSub = (decodeJWTPayload(token: newAccess)?["sub"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let newIdSub = (decodeJWTPayload(token: newIdToken)?["sub"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let legacyOnlySubjectChanged = origTokenNativeUser == nil
            && newAccessNative.userId == nil
            && newIdNative.userId == nil
            && origSubject != nil
            && !origSubject!.isEmpty
            && ((newAccessSub != nil && !newAccessSub!.isEmpty && newAccessSub != origSubject)
                || (newIdSub != nil && !newIdSub!.isEmpty && newIdSub != origSubject))
        let sameLegacySubjectOnly = origTokenNativeUser == nil
            && creds.jwtUserId != nil
            && newAccessNative.userId == nil
            && newIdNative.userId == nil
            && origSubject != nil
            && !origSubject!.isEmpty
            && (newAccessSub == origSubject || (newAccessSub == nil && newIdSub == origSubject))
            && (newIdSub == nil || newIdSub == origSubject)
        let retainedLegacySubjectIdOnly = returnedIdToken == nil
            && newIdToken != nil
            && origTokenNativeUser != nil
            && newAccessNative.userId == nil
            && (newAccessSub == nil || newAccessSub!.isEmpty)
            && newIdNative.userId == nil
        let ignoreLegacySubjectFallback = sameLegacySubjectOnly || retainedLegacySubjectIdOnly
        let internalIdConflict = newIdToken != nil && newAccessIdentity.conflicts(with: newIdIdentity) && !retainedWorkspaceSwitchId
        let refreshedIdentity = CodexAccountIdentity(authJSON: ["tokens": [
            "account_id": creds.accountId ?? "", "id_token": newIdToken ?? "", "access_token": newAccess
        ]])
        let accessCheckIdentity = sameLegacySubjectOnly ? newAccessNative : newAccessIdentity
        let idCheckIdentity = ignoreLegacySubjectFallback ? newIdNative : newIdIdentity
        let refreshedCheckIdentity = ignoreLegacySubjectFallback
            ? CodexAccountIdentity(accountId: refreshedIdentity.accountId, userId: nil, email: refreshedIdentity.email)
            : refreshedIdentity
        guard !internalIdConflict,
              !legacyOnlySubjectChanged,
              !originalIdentity.conflicts(with: accessCheckIdentity),
              (retainedWorkspaceSwitchId || !originalIdentity.conflicts(with: idCheckIdentity)),
              !originalIdentity.conflicts(with: refreshedCheckIdentity) else {
            throw ProviderError("account_mismatch", "Codex OAuth returned credentials for a different account.")
        }
        let refreshedPlan = retainedWorkspaceSwitchId
            ? decodePlanType(fromJWT: newAccess)
            : (decodePlanType(fromJWT: newIdToken) ?? decodePlanType(fromJWT: newAccess) ?? creds.jwtPlanType)
        let idSameWorkspace = !retainedWorkspaceSwitchId
            && newAccessIdentity.accountId != nil
            && newAccessIdentity.accountId == newIdIdentity.accountId
            && !newAccessIdentity.conflicts(with: newIdIdentity)
        let refreshedFedramp = (decodeFedrampFlag(fromJWT: newAccess)
            ?? (idSameWorkspace ? decodeFedrampFlag(fromJWT: newIdToken) : nil)) ?? false
        let retainPreviousUser = ignoreLegacySubjectFallback
            || (refreshedIdentity.userId == nil && newAccessIdentity.userId == nil)
        return Credentials(
            authFile: creds.authFile,
            accessToken: newAccess,
            refreshToken: newRefresh,
            idToken: newIdToken,
            accountId: creds.accountId,
            accountEmail: creds.accountEmail,
            jwtPlanType: refreshedPlan,
            jwtUserId: retainPreviousUser ? creds.jwtUserId : (refreshedIdentity.userId ?? newAccessIdentity.userId),
            needsRefresh: false,
            isApiKeyMode: false,
            isFedrampAccount: refreshedFedramp,
            oauthIssuer: endpoint.usedProvenance ? creds.oauthIssuer : nil,
            oauthClientId: endpoint.usedProvenance ? creds.oauthClientId : nil,
            rawAccountId: creds.rawAccountId,
            rawUserId: retainPreviousUser ? creds.rawUserId : nil
        )
    }

    @discardableResult
    func persistRefreshedCredentials(
        _ creds: Credentials,
        replacing original: Credentials,
        to path: String,
        onlyConsumedChain: Bool = false,
        consumedAccessToken: String? = nil,
        consumedRefreshToken: String? = nil,
        guardFresherDisk: Bool = false,
        rejectedAccessTokens: Set<String> = [],
        rejectedRefreshTokens: Set<String> = []
    ) -> Data? {
        guard !creds.isApiKeyMode, !creds.hasInternalIdentityConflict, !isLegacyCPAArchivePath(path) else { return nil }
        // sourcePath 常是共享的 ~/.codex/auth.json；写回前核对当前内容，不能覆盖后来登录的成员。
        guard let originalData = FileManager.default.contents(atPath: path),
              let disk = try? loadCredentials(from: path, data: originalData), !disk.isApiKeyMode,
              canReuseCredentials(original, disk) else { return nil }
        if guardFresherDisk,
           snapshotContainsProtectedPeerOrFresher(
               data: originalData,
               disk: disk,
               comparedTo: creds,
               rejectedAccessTokens: rejectedAccessTokens,
               rejectedRefreshTokens: rejectedRefreshTokens
           ) {
            return nil
        }
        guard var json = try? JSONSerialization.jsonObject(with: originalData) as? [String: Any] else { return nil }
        let diskEffectiveRefresh = disk.refreshToken

        let payload = decodeJWTPayload(token: creds.accessToken)
        let issuedAt = (payload?["iat"] as? Double).map { Date(timeIntervalSince1970: $0) }
        let newLastRefresh = SharedFormatters.iso8601String(from: min(issuedAt ?? Date(), Date()))
        let newExpiryString: String? = (payload?["exp"] as? Double).map {
            SharedFormatters.iso8601String(from: Date(timeIntervalSince1970: $0))
        }

        // CPA 副本同时带嵌套 tokens 和顶层字段（CPA 读顶层）。
        // 在请求 usage 验证新 token 之前（onlyConsumedChain == true），若同文件内另一布局含独立的未消耗链，
        // 仅更新刚被 OAuth 消耗的那一组，保留另一组及其 last_refresh 以便新 token 401 时仍可回退恢复。
        let hasNestedTokens = json["tokens"] is [String: Any]
        let nestedDict = json["tokens"] as? [String: Any] ?? [:]
        let flatFields = CodexCredentialPolicy.tokenFields(json)
        let nestedFields = CodexCredentialPolicy.tokenFields(nestedDict)
        let hasFlatGroup = !hasNestedTokens || flatFields.access != nil || flatFields.refresh != nil
        let hasNestedGroup = hasNestedTokens && (nestedFields.access != nil || nestedFields.refresh != nil)
        let targetAccess = consumedAccessToken ?? original.accessToken
        let targetRefresh = consumedRefreshToken ?? original.refreshToken
        func groupMatchesConsumed(_ fields: CodexCredentialPolicy.TokenFields) -> Bool {
            if let groupRefresh = fields.refresh {
                if let targetRefresh {
                    return groupRefresh == targetRefresh
                }
                return false
            }
            return fields.access != nil && fields.access == targetAccess
        }
        let flatMatchesConsumed = groupMatchesConsumed(flatFields)
        let nestedMatchesConsumed = groupMatchesConsumed(nestedFields)

        if onlyConsumedChain, !flatMatchesConsumed, !nestedMatchesConsumed {
            return nil
        }

        let idTokenToPersist = creds.idTokenWasBorrowed ? nil : creds.idToken
        let isSwitchedWrite = CodexAccountIdentity.isWorkspaceSwitchedTokenPair(
            accessToken: creds.accessToken,
            idToken: idTokenToPersist,
            explicitAccountId: creds.accountId
        )
        let persistedTokenNativeUser = CodexAccountIdentity.tokenIdentity(idTokenToPersist, includeSubjectFallback: false).userId
            ?? CodexAccountIdentity.tokenIdentity(creds.accessToken, includeSubjectFallback: false).userId
        let persistedTokenSubject = ((decodeJWTPayload(token: idTokenToPersist)?["sub"] as? String)
            ?? (decodeJWTPayload(token: creds.accessToken)?["sub"] as? String))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let explicitNativeUserToWrite: String? = {
            guard persistedTokenNativeUser == nil,
                  let userId = (creds.rawUserId ?? creds.jwtUserId)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !userId.isEmpty else {
                return nil
            }
            if let sub = persistedTokenSubject, userId.lowercased() == sub.lowercased() {
                return nil
            }
            return userId
        }()
        let accountIdToWrite = creds.rawAccountId ?? creds.accountId
        let persistedTokenAccount: String? = {
            let pair = CodexAccountIdentity.tokenPairIdentities(creds.accessToken, idTokenToPersist)
            return pair.access.accountId ?? (isSwitchedWrite ? nil : pair.id.accountId)
        }()
        let needsExplicitAccountId = accountIdToWrite != nil && persistedTokenAccount == nil
        func shouldWriteAccountId(_ acct: String, into dict: [String: Any]) -> Bool {
            if isSwitchedWrite || needsExplicitAccountId || dict["accountId"] != nil {
                return true
            }
            if let existing = CodexCredentialPolicy.nonEmptyString(dict["account_id"]),
               existing.lowercased() == acct.lowercased(), existing != acct {
                return true
            }
            if let existing = CodexCredentialPolicy.nonEmptyString(dict["chatgpt_account_id"]),
               existing.lowercased() == acct.lowercased(), existing != acct {
                return true
            }
            return false
        }
        let provenanceToWrite: [String: String]? = {
            let endpoint = Self.resolveOAuthEndpoint(issuer: creds.oauthIssuer, clientId: creds.oauthClientId)
            guard endpoint.usedProvenance, let issuer = creds.oauthIssuer else { return nil }
            return ["issuer": issuer, "client_id": endpoint.clientId]
        }()

        if onlyConsumedChain, hasFlatGroup, hasNestedGroup, flatMatchesConsumed != nestedMatchesConsumed {
            if flatMatchesConsumed {
                if var tokens = json["tokens"] as? [String: Any],
                   tokens["last_refresh"] == nil,
                   let oldLR = json["last_refresh"] {
                    tokens["last_refresh"] = oldLR
                    json["tokens"] = tokens
                }
                json["access_token"] = creds.accessToken
                json.removeValue(forKey: "accessToken")
                if let rt = creds.refreshToken {
                    json["refresh_token"] = rt
                    json.removeValue(forKey: "refreshToken")
                }
                if let it = idTokenToPersist {
                    json["id_token"] = it
                    json.removeValue(forKey: "idToken")
                } else {
                    json.removeValue(forKey: "id_token")
                    json.removeValue(forKey: "idToken")
                }
                if let acct = accountIdToWrite, shouldWriteAccountId(acct, into: json) {
                    json["account_id"] = acct
                    json.removeValue(forKey: "accountId")
                    json.removeValue(forKey: "chatgpt_account_id")
                }
                if let explicitUser = explicitNativeUserToWrite {
                    CodexCredentialPolicy.applyExplicitNativeUser(explicitUser, to: &json)
                }
                let preservesUnreplacedRefresh = creds.refreshToken == nil
                    && CodexCredentialPolicy.tokenFields(json).refresh != nil
                if !preservesUnreplacedRefresh {
                    if let provenanceToWrite {
                        json["oauth_provenance"] = provenanceToWrite
                    } else {
                        json.removeValue(forKey: "oauth_provenance")
                    }
                }
                json["flat_last_refresh"] = newLastRefresh
                json["last_refresh"] = newLastRefresh
                if json["expired"] != nil {
                    if let newExpiryString {
                        json["expired"] = newExpiryString
                    } else {
                        json.removeValue(forKey: "expired")
                    }
                }
            } else {
                if json["flat_last_refresh"] == nil, let oldLR = json["last_refresh"] {
                    json["flat_last_refresh"] = oldLR
                }
                if var tokens = json["tokens"] as? [String: Any] {
                    tokens["access_token"] = creds.accessToken
                    tokens.removeValue(forKey: "accessToken")
                    if let rt = creds.refreshToken {
                        tokens["refresh_token"] = rt
                        tokens.removeValue(forKey: "refreshToken")
                    }
                    if let it = idTokenToPersist {
                        tokens["id_token"] = it
                        tokens.removeValue(forKey: "idToken")
                    } else {
                        tokens.removeValue(forKey: "id_token")
                        tokens.removeValue(forKey: "idToken")
                    }
                    if let acct = accountIdToWrite, shouldWriteAccountId(acct, into: tokens) {
                        tokens["account_id"] = acct
                        tokens.removeValue(forKey: "accountId")
                        tokens.removeValue(forKey: "chatgpt_account_id")
                    }
                    if let explicitUser = explicitNativeUserToWrite {
                        CodexCredentialPolicy.applyExplicitNativeUser(explicitUser, to: &tokens)
                    }
                    let preservesUnreplacedRefresh = creds.refreshToken == nil
                        && CodexCredentialPolicy.tokenFields(tokens).refresh != nil
                    if !preservesUnreplacedRefresh {
                        if let provenanceToWrite {
                            tokens["oauth_provenance"] = provenanceToWrite
                        } else {
                            tokens.removeValue(forKey: "oauth_provenance")
                        }
                    }
                    if tokens["expired"] != nil {
                        if let newExpiryString {
                            tokens["expired"] = newExpiryString
                        } else {
                            tokens.removeValue(forKey: "expired")
                        }
                    } else if json["expired"] != nil, let newExpiryString {
                        tokens["expired"] = newExpiryString
                    }
                    tokens["last_refresh"] = newLastRefresh
                    json["tokens"] = tokens
                }
                json["last_refresh"] = newLastRefresh
            }
        } else {
            if var tokens = json["tokens"] as? [String: Any] {
                tokens["access_token"] = creds.accessToken
                tokens.removeValue(forKey: "accessToken")
                let existingNestedRefresh = CodexCredentialPolicy.tokenFields(tokens).refresh
                let preservesUnreplacedRefresh = creds.refreshToken == nil
                    && existingNestedRefresh != nil
                    && existingNestedRefresh == diskEffectiveRefresh
                if let rt = creds.refreshToken {
                    tokens["refresh_token"] = rt
                    tokens.removeValue(forKey: "refreshToken")
                } else if !preservesUnreplacedRefresh {
                    tokens.removeValue(forKey: "refresh_token")
                    tokens.removeValue(forKey: "refreshToken")
                }
                if let it = idTokenToPersist {
                    tokens["id_token"] = it
                    tokens.removeValue(forKey: "idToken")
                } else {
                    tokens.removeValue(forKey: "id_token")
                    tokens.removeValue(forKey: "idToken")
                }
                if let acct = accountIdToWrite, shouldWriteAccountId(acct, into: tokens) {
                    tokens["account_id"] = acct
                    tokens.removeValue(forKey: "accountId")
                    tokens.removeValue(forKey: "chatgpt_account_id")
                }
                if let explicitUser = explicitNativeUserToWrite {
                    CodexCredentialPolicy.applyExplicitNativeUser(explicitUser, to: &tokens)
                }
                if !preservesUnreplacedRefresh {
                    if let provenanceToWrite {
                        tokens["oauth_provenance"] = provenanceToWrite
                    } else {
                        tokens.removeValue(forKey: "oauth_provenance")
                    }
                } else if tokens["oauth_provenance"] == nil,
                          !hasFlatGroup,
                          let inheritedRootProv = json["oauth_provenance"] as? [String: Any],
                          disk.oauthIssuer != nil,
                          disk.refreshToken == existingNestedRefresh {
                    tokens["oauth_provenance"] = inheritedRootProv
                }
                if tokens["expired"] != nil {
                    if let newExpiryString {
                        tokens["expired"] = newExpiryString
                    } else {
                        tokens.removeValue(forKey: "expired")
                    }
                }
                tokens.removeValue(forKey: "last_refresh")
                json["tokens"] = tokens
            }
            if !hasNestedTokens || json["access_token"] != nil || json["accessToken"] != nil {
                json["access_token"] = creds.accessToken
                json.removeValue(forKey: "accessToken")
                let existingFlatRefresh = CodexCredentialPolicy.tokenFields(json).refresh
                let preservesUnreplacedRefresh = creds.refreshToken == nil
                    && existingFlatRefresh != nil
                    && existingFlatRefresh == diskEffectiveRefresh
                if let rt = creds.refreshToken {
                    json["refresh_token"] = rt
                    json.removeValue(forKey: "refreshToken")
                } else if !preservesUnreplacedRefresh {
                    json.removeValue(forKey: "refresh_token")
                    json.removeValue(forKey: "refreshToken")
                }
                if let it = idTokenToPersist {
                    json["id_token"] = it
                    json.removeValue(forKey: "idToken")
                } else {
                    json.removeValue(forKey: "id_token")
                    json.removeValue(forKey: "idToken")
                }
                if let acct = accountIdToWrite, shouldWriteAccountId(acct, into: json) {
                    json["account_id"] = acct
                    json.removeValue(forKey: "accountId")
                    json.removeValue(forKey: "chatgpt_account_id")
                }
                if let explicitUser = explicitNativeUserToWrite {
                    CodexCredentialPolicy.applyExplicitNativeUser(explicitUser, to: &json)
                }
                if !preservesUnreplacedRefresh {
                    if let provenanceToWrite {
                        json["oauth_provenance"] = provenanceToWrite
                    } else {
                        json.removeValue(forKey: "oauth_provenance")
                    }
                }
            } else if hasNestedTokens {
                if idTokenToPersist == nil {
                    json.removeValue(forKey: "id_token")
                    json.removeValue(forKey: "idToken")
                }
                let flatRefreshWasEligible = flatFields.refresh != nil
                    && flatFields.refresh == diskEffectiveRefresh
                let rootPreservesIndependentRefresh = flatFields.refresh != nil
                    && flatRefreshWasEligible
                    && flatFields.refresh != targetRefresh
                    && flatFields.refresh != creds.refreshToken
                if !rootPreservesIndependentRefresh {
                    if flatFields.refresh != nil && (creds.refreshToken != nil || !flatRefreshWasEligible) {
                        json.removeValue(forKey: "refresh_token")
                        json.removeValue(forKey: "refreshToken")
                    }
                    if !(creds.refreshToken == nil && flatFields.refresh != nil && flatRefreshWasEligible) {
                        json.removeValue(forKey: "oauth_provenance")
                    }
                }
            }
            json.removeValue(forKey: "flat_last_refresh")
            json["last_refresh"] = newLastRefresh
            if json["expired"] != nil {
                if let newExpiryString {
                    json["expired"] = newExpiryString
                } else {
                    json.removeValue(forKey: "expired")
                }
            }
        }

        if let data = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted]) {
            guard let reparsed = try? loadCredentials(from: path, data: data),
                  !reparsed.hasInternalIdentityConflict,
                  creds.accountId == nil || reparsed.accountId?.lowercased() == creds.accountId?.lowercased(),
                  creds.jwtUserId == nil || reparsed.jwtUserId?.lowercased() == creds.jwtUserId?.lowercased(),
                  creds.refreshToken != nil
                      || (reparsed.refreshToken == disk.refreshToken
                          && reparsed.oauthIssuer == disk.oauthIssuer
                          && reparsed.oauthClientId == disk.oauthClientId) else {
                return nil
            }
            guard FileManager.default.contents(atPath: path) == originalData else { return nil }
            let targetURL = URL(fileURLWithPath: path)
            if (try? CodexCredentialPolicy.writePrivateAuthData(data, to: targetURL, homeDirectory: homeDirectory)) != nil {
                CredentialWriteRecorder.current?.record(url: targetURL, data: data)
                return data
            }
        }
        return nil
    }

    private func resolveUsageURL() throws -> URL {
        try Self.resolveUsageEndpointURL(homeDirectory: homeDirectory)
    }

    /// ChatGPT subscription quota endpoint. Never derived from Codex inference `base_url`.
    static func resolveUsageEndpointURL(homeDirectory _: String) throws -> URL {
        guard let url = URL(string: "\(Self.defaultBaseURL)wham/usage") else {
            throw ProviderError("invalid_url", "Codex usage URL is invalid.")
        }
        return url
    }

    private func requestUsage(creds: Credentials, url: URL) async throws -> [String: Any] {
        guard !creds.hasInternalIdentityConflict else {
            throw ProviderError("account_mismatch", "The auth file contains conflicting Codex account claims. Reconnect this account.")
        }
        // The usage URL is identical for every account; identity lives in the
        // headers below. Cached responses would leak across accounts, so this
        // goes through the cache-free quota session.
        var request = QuotaHTTP.request(url: url, timeout: timeoutSeconds)
        request.setValue("Bearer \(creds.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(Self.requestUserAgent, forHTTPHeaderField: "User-Agent")
        if let accountId = creds.accountId {
            request.setValue(accountId, forHTTPHeaderField: "ChatGPT-Account-Id")
        }
        if creds.isFedrampAccount {
            request.setValue("true", forHTTPHeaderField: "X-OpenAI-Fedramp")
        }

        // Bind decisive-request provenance before network I/O so 401-adopted read-only
        // candidates commit stop/cooldown against their exact file bytes without writing,
        // and unpersisted OAuth mints distinguish unchanged-disk persist failures from external replacements.
        if creds.authFile.hasPrefix("/") || creds.authFile.hasPrefix("~") {
            let provenance: CredentialWriteRecorder.DecisiveProvenance =
                creds.sourceData.map { .fileBytes($0) }
                ?? .unpersistedMint(
                    consumedDiskData: creds.unpersistedSourceData,
                    burnedChain: creds.unpersistedBurnedChain,
                    identityKey: creds.unpersistedIdentityKey
                )
            CredentialWriteRecorder.current?.recordDecisive(
                url: URL(fileURLWithPath: NSString(string: creds.authFile).expandingTildeInPath),
                provenance: provenance
            )
        }
        let (data, response) = try await QuotaHTTP.data(for: request)
        if let http = response as? HTTPURLResponse {
            if http.statusCode == 401 {
                throw ProviderError("unauthorized", "Codex OAuth token is invalid or expired.")
            }
            if http.statusCode == 403 {
                throw CodexCredentialPolicy.usageForbiddenError(data: data)
            }
            if http.statusCode == 429 {
                throw CodexCredentialPolicy.usageRateLimitedError(
                    retryAfterHeader: http.value(forHTTPHeaderField: "Retry-After")
                )
            }
            if !((200..<300).contains(http.statusCode)) {
                throw ProviderError("api_error", "Codex usage API returned HTTP \(http.statusCode).")
            }
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ProviderError("parse_failed", "Codex usage API returned invalid JSON.")
        }
        return json
    }

    private func fetchForAuthContext(_ authContext: AuthContext) async throws -> ProviderUsage {
        try await CodexQuotaPollSerializer.shared.run(timeout: timeoutSeconds) {
            try await self.performFetchForAuthContext(authContext)
        }
    }

    private func performFetchForAuthContext(_ authContext: AuthContext) async throws -> ProviderUsage {
        var creds = authContext.creds
        var allowSaturatedReadOnlyProbe = false
        guard !creds.hasInternalIdentityConflict else {
            throw ProviderError("account_mismatch", "The auth file contains conflicting Codex account claims. Reconnect this account.")
        }
        if !creds.isApiKeyMode {
            let prepared = try await prepareCredentialWithDurableGuard(
                creds: creds,
                credentialPath: authContext.url.path,
                expectedIdentity: nil
            )
            creds = prepared.credentials
            allowSaturatedReadOnlyProbe = prepared.allowSaturatedReadOnlyProbe
        }

        let refreshPaths = isLegacyCPAArchivePath(authContext.url.path) ? [] : [authContext.url.path]
        var rejectedAccessTokens = Set<String>()
        var rejectedRefreshTokens = Set<String>()

        if !creds.isApiKeyMode, !allowSaturatedReadOnlyProbe, creds.needsRefresh, !refreshPaths.isEmpty,
           !deferProactiveRefresh(creds: creds, paths: refreshPaths), let refreshToken = creds.refreshToken {
            let outcome = try await refreshCredentialsOutcome(
                creds,
                refreshToken: refreshToken,
                persistTo: refreshPaths,
                rejectedAccessTokens: rejectedAccessTokens,
                rejectedRefreshTokens: rejectedRefreshTokens
            )
            creds = outcome.credentials
            rejectedAccessTokens = outcome.rejectedAccessTokens
            rejectedRefreshTokens = outcome.rejectedRefreshTokens
        }

        let usageURL = try resolveUsageURL()

        do {
            if !creds.isApiKeyMode {
                try ensureNotBurnedBeforeNetwork(
                    creds,
                    proactiveRefreshFailure: nil,
                    allowSaturatedReadOnlyProbe: allowSaturatedReadOnlyProbe
                )
            }
            let response = try await requestUsage(creds: creds, url: usageURL)
            if allowSaturatedReadOnlyProbe {
                try commitVerifiedSaturatedRecovery(for: creds, credentialPath: authContext.url.path)
            }
            if !creds.isApiKeyMode, !refreshPaths.isEmpty {
                await syncValidatedCopies(
                    creds,
                    at: refreshPaths,
                    rejectedAccessTokens: rejectedAccessTokens,
                    rejectedRefreshTokens: rejectedRefreshTokens
                )
            }
            var usage = parseResponse(
                response,
                accountId: creds.accountId,
                source: sourceInfo(for: authContext.url, mode: "oauth"),
                fallbackEmail: creds.accountEmail,
                jwtPlanType: creds.jwtPlanType,
                jwtUserId: creds.jwtUserId
            )
            postProcessUsage(&usage, fileURL: authContext.url)
            return usage
        } catch let error as ProviderError where error.code == "unauthorized" {
            guard !creds.isApiKeyMode, !refreshPaths.isEmpty else { throw error }
            var credentialFailure: ProviderError?
            rejectedAccessTokens.insert(creds.accessToken)
            var candidateCreds = creds
            let maxRecoveryAttempts = 4

            for _ in 0..<maxRecoveryAttempts {
                guard let refreshToken = candidateCreds.refreshToken ?? authContext.creds.refreshToken else { break }
                let outcome: RefreshOutcome
                do {
                    outcome = try await refreshCredentialsOutcome(
                        authContext.creds,
                        refreshToken: refreshToken,
                        persistTo: refreshPaths,
                        rejectedAccessTokens: rejectedAccessTokens,
                        rejectedRefreshTokens: rejectedRefreshTokens
                    )
                } catch let refreshError as ProviderError where refreshError.code == "auth_persist_failed" {
                    throw refreshError
                } catch let refreshError as ProviderError {
                    if credentialFailure == nil {
                        credentialFailure = refreshError
                    }
                    break
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    if credentialFailure == nil {
                        credentialFailure = CodexCredentialPolicy.refreshTransportFailure(error)
                    }
                    break
                }

                let refreshed = outcome.credentials
                rejectedAccessTokens = outcome.rejectedAccessTokens
                rejectedRefreshTokens = outcome.rejectedRefreshTokens
                candidateCreds = refreshed

                do {
                    let response = try await requestUsage(creds: refreshed, url: usageURL)
                    if !refreshPaths.isEmpty {
                        await syncValidatedCopies(
                            refreshed,
                            at: refreshPaths,
                            rejectedAccessTokens: rejectedAccessTokens,
                            rejectedRefreshTokens: rejectedRefreshTokens
                        )
                    }
                    var usage = parseResponse(
                        response,
                        accountId: refreshed.accountId,
                        source: sourceInfo(for: authContext.url, mode: "oauth"),
                        fallbackEmail: refreshed.accountEmail,
                        jwtPlanType: refreshed.jwtPlanType,
                        jwtUserId: refreshed.jwtUserId
                    )
                    postProcessUsage(&usage, fileURL: authContext.url)
                    return usage
                } catch let retryError as ProviderError where retryError.code == "unauthorized" {
                    rejectedAccessTokens.insert(refreshed.accessToken)
                    if outcome.didMintNewToken {
                        if let mintedRefresh = refreshed.refreshToken {
                            rejectedRefreshTokens.insert(mintedRefresh)
                        }
                        credentialFailure = ProviderError(
                            "unauthorized_after_refresh",
                            "Codex rejected the refreshed access token. Sign in again to reconnect this account."
                        )
                    }
                }
            }
            throw credentialFailure ?? error
        }
    }

    func parseResponse(
        _ json: [String: Any],
        accountId: String?,
        source: SourceInfo,
        fallbackEmail: String?,
        jwtPlanType: String? = nil,
        jwtUserId: String? = nil
    ) -> ProviderUsage {
        let rateLimit = json["rate_limit"] as? [String: Any] ?? [:]
        let codeReviewLimit = json["code_review_rate_limit"] as? [String: Any] ?? [:]

        var usage = ProviderUsage(provider: "codex", label: "Codex")
        usage.accountEmail = stringValue(json["email"]) ?? fallbackEmail

        // 请求使用的工作区 ID 是身份锚点；响应中的 account_id 可能是旧式用户级 ID。
        let rawAccountId = accountId ?? stringValue(json["account_id"])
        usage.usageAccountId = rawAccountId

        let apiPlan = stringValue(json["plan_type"])
        let rawPlan = apiPlan ?? jwtPlanType
        // 规范成展示名（Plus/Pro/Business/...），未知值原样保留。
        usage.accountPlan = Self.planDisplayName(forRaw: rawPlan) ?? rawPlan

        // 工作区归类仍以原始 plan 计算（兼容 *_usage_based / hc 等变体）。
        let wsType = Self.workspaceType(fromPlan: rawPlan)
        usage.extra["workspaceType"] = AnyCodable(wsType)
        if let rawAccountId { usage.extra["workspaceId"] = AnyCodable(rawAccountId) }
        if let jwtUserId { usage.extra["userId"] = AnyCodable(jwtUserId) }

        if let summary = json["rate_limit_reset_credits"] as? [String: Any],
           let number = summary["available_count"] as? NSNumber,
           CFGetTypeID(number) != CFBooleanGetTypeID(),
           let count = Int(number.stringValue), count >= 0 {
            usage.codexResetCreditsAvailableCount = count
        }

        if let allowed = boolValue(rateLimit["allowed"]) {
            usage.extra["ordinaryUsageAllowed"] = AnyCodable(allowed)
        }
        if let limitReached = boolValue(rateLimit["limit_reached"]) {
            usage.extra["rateLimitReached"] = AnyCodable(limitReached)
        }
        let reachedType: String? = {
            if let direct = stringValue(json["rate_limit_reached_type"]) {
                return direct
            }
            if let dict = json["rate_limit_reached_type"] as? [String: Any] {
                return stringValue(dict["kind"])
            }
            return nil
        }()
        if let reachedType {
            usage.extra["rateLimitReachedType"] = AnyCodable(reachedType)
        }
        let spendControl = json["spend_control"] as? [String: Any]
        if let spendReached = boolValue(spendControl?["reached"]) {
            usage.extra["spendControlReached"] = AnyCodable(spendReached)
        }

        usage.primary = parseWindow(rateLimit["primary_window"] as? [String: Any])
        usage.secondary = parseWindow(rateLimit["secondary_window"] as? [String: Any])
        usage.tertiary = parseWindow(codeReviewLimit["primary_window"] as? [String: Any])
        var quotaWindowKeys: [String: String] = [:]
        for role in ["primary", "secondary"] {
            if let window = rateLimit[role + "_window"] as? [String: Any],
               let seconds = (window["limit_window_seconds"] as? NSNumber)?.doubleValue,
               seconds.isFinite, seconds > 0 {
                quotaWindowKeys[role] = "rate-limit-seconds:\(seconds)"
            }
        }
        usage.extra["codexQuotaWindowKeys"] = AnyCodable(quotaWindowKeys)
        usage.source = source

        // 按量计费工作区的月度个人上限排前（计入告警），按模型的额外限额（如 Spark）随后（只展示）。
        var extraWindows: [AnyCodable] = []
        if let spendLimit = parseSpendControlWindow(spendControl) {
            extraWindows.append(spendLimit)
        }
        extraWindows += parseAdditionalWindows(json["additional_rate_limits"])
        if !extraWindows.isEmpty {
            usage.extra["extraWindows"] = AnyCodable(extraWindows)
        }
        if let credits = creditsDisplay(json["credits"] as? [String: Any]) {
            usage.extra["credits"] = AnyCodable(credits)
        }

        return usage
    }

    /// `spend_control.individual_limit`：官方 TUI 的 "Monthly credit limit"。
    private func parseSpendControlWindow(_ spendControl: [String: Any]?) -> AnyCodable? {
        guard let limit = spendControl?["individual_limit"] as? [String: Any] else { return nil }
        let usedPercent = (limit["used_percent"] as? NSNumber)?.doubleValue
            ?? (limit["remaining_percent"] as? NSNumber).map { 100 - $0.doubleValue }
        guard let usedPercent else { return nil }

        var window = RawQuotaWindow()
        window.usedPercent = min(100, max(0, usedPercent))
        window.remainingPercent = 100 - (window.usedPercent ?? 0)
        if let resetDate = Self.validResetDate(fromUnixSeconds: (limit["reset_at"] as? NSNumber)?.doubleValue) {
            window.resetAt = SharedFormatters.iso8601String(from: resetDate)
            window.resetDescription = formatResetDescription(resetDate)
        }
        return Self.extraWindowEntry(label: "Monthly Credit Limit", window: window, affectsStatus: true)
    }

    /// `additional_rate_limits[]`：按模型的单独限额，每个限额最多两个窗口。
    private func parseAdditionalWindows(_ value: Any?) -> [AnyCodable] {
        guard let limits = value as? [[String: Any]] else { return [] }
        return limits.flatMap { limit -> [AnyCodable] in
            let rateLimit = limit["rate_limit"] as? [String: Any] ?? [:]
            let meteredFeature = stringValue(limit["metered_feature"])
            let normalModelSlug = stringValue(limit["normal_model_slug"])
            let name = Self.limitDisplayName(
                stringValue(limit["limit_name"]) ?? meteredFeature ?? ""
            )
            return [rateLimit["primary_window"], rateLimit["secondary_window"]].compactMap { raw in
                guard let window = parseWindow(raw as? [String: Any]) else { return nil }
                let span = window.label?.replacingOccurrences(of: " Window", with: "") ?? "Limit"
                return Self.extraWindowEntry(
                    label: "\(name) · \(span)",
                    window: window,
                    affectsStatus: false,
                    normalModelSlug: normalModelSlug,
                    meteredFeature: meteredFeature
                )
            }
        }
    }

    private func creditsDisplay(_ credits: [String: Any]?) -> String? {
        guard let credits else { return nil }
        if credits["unlimited"] as? Bool == true { return "Unlimited" }
        // 显式零余额也要展示；缺失余额不能伪装成零。
        let balance: Double?
        if let number = credits["balance"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            balance = number.doubleValue
        } else {
            balance = stringValue(credits["balance"]).flatMap(Double.init)
        }
        if let balance, balance.isFinite, balance >= 0 {
            let value = balance.formatted(.number.locale(Locale(identifier: "en_US_POSIX"))
                .grouping(.never).precision(.fractionLength(0...2)))
            return "\(value) credits"
        }
        if let hasCredits = credits["has_credits"] as? Bool {
            return hasCredits ? "Available" : "No available credits"
        }
        return nil
    }

    private static func extraWindowEntry(
        label: String,
        window: RawQuotaWindow,
        affectsStatus: Bool,
        normalModelSlug: String? = nil,
        meteredFeature: String? = nil
    ) -> AnyCodable {
        var entry: [String: AnyCodable] = [
            "label": AnyCodable(label),
            "usedPercent": AnyCodable(window.usedPercent ?? 0),
            "resetAt": AnyCodable(window.resetAt ?? ""),
            "resetDescription": AnyCodable(window.resetDescription ?? ""),
            "affectsStatus": AnyCodable(affectsStatus)
        ]
        if let normalModelSlug {
            entry["normalModelSlug"] = AnyCodable(normalModelSlug)
        }
        if let meteredFeature {
            entry["meteredFeature"] = AnyCodable(meteredFeature)
        }
        return AnyCodable(entry)
    }

    /// "gpt-5.3-codex-spark" → "GPT-5.3-Codex-Spark"，"codex_other" → "Codex Other"；已含大写的视为展示名原样保留。
    static func limitDisplayName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Model" }
        guard trimmed == trimmed.lowercased() else { return trimmed }
        let separator = trimmed.contains("-") ? "-" : " "
        return trimmed
            .split(whereSeparator: { $0 == "-" || $0 == "_" || $0 == " " })
            .map { part in part == "gpt" ? "GPT" : part.prefix(1).uppercased() + part.dropFirst() }
            .joined(separator: separator)
    }

    private func parseWindow(_ window: [String: Any]?) -> RawQuotaWindow? {
        guard let window,
              let usedPercent = window["used_percent"] as? Double else {
            return nil
        }
        var result = RawQuotaWindow()
        result.usedPercent = usedPercent
        result.remainingPercent = max(0, 100 - usedPercent)
        result.label = Self.windowLabel(
            forLimitSeconds: (window["limit_window_seconds"] as? NSNumber)?.doubleValue
        )

        if let resetDate = Self.validResetDate(fromUnixSeconds: (window["reset_at"] as? NSNumber)?.doubleValue) {
            result.resetAt = SharedFormatters.iso8601String(from: resetDate)
            result.resetDescription = formatResetDescription(resetDate)
        }
        return result
    }

    /// OpenAI may temporarily move a remaining quota window into `primary_window`.
    /// The reported duration is therefore the source of truth, not its position.
    static func windowLabel(forLimitSeconds seconds: Double?) -> String? {
        guard let seconds, seconds.isFinite, seconds > 0 else { return nil }
        let rounded = seconds.rounded()
        guard let totalSeconds = Int(exactly: rounded), totalSeconds > 0 else { return nil }
        let minute = 60
        let hour = 60 * minute
        let day = 24 * hour
        let week = 7 * day

        if totalSeconds == week { return "Weekly Window" }
        if totalSeconds.isMultiple(of: day) { return "\(totalSeconds / day)d Window" }
        if totalSeconds.isMultiple(of: hour) { return "\(totalSeconds / hour)h Window" }
        if totalSeconds.isMultiple(of: minute) { return "\(totalSeconds / minute)m Window" }
        return "Quota Window"
    }

    private static func validResetDate(fromUnixSeconds raw: Double?) -> Date? {
        guard let raw, raw.isFinite, raw > 0, raw <= 4_102_444_800 else { return nil }
        return Date(timeIntervalSince1970: raw)
    }

    private func formatResetDescription(_ date: Date) -> String {
        let diff = date.timeIntervalSinceNow
        guard diff.isFinite else { return "Resets soon" }
        if diff <= 0 { return "Resets soon" }
        let minutesFloat = (diff / 60).rounded(.towardZero)
        guard let totalMinutes = Int(exactly: minutesFloat), totalMinutes >= 0 else {
            return "Resets later"
        }
        let days = totalMinutes / 1440
        let hours = (totalMinutes % 1440) / 60
        let minutes = totalMinutes % 60
        if days > 0 { return "Resets in \(days)d \(hours)h" }
        if hours > 0 { return "Resets in \(hours)h \(minutes)m" }
        return "Resets in \(minutes)m"
    }

    private func parseDate(_ value: String) -> Date? {
        SharedFormatters.parseISO8601(value)
    }

    private func modificationDate(for url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
    }

    private func sourceInfo(for url: URL, mode: String) -> SourceInfo {
        let defaultAuthPath = "\(homeDirectory)/.codex/auth.json"
        var info = SourceInfo(
            mode: mode,
            type: url.path == defaultAuthPath ? "codex-auth-json" : "imported-auth-file"
        )
        info.roots = [url.path]
        return info
    }

    private func normalizedLabel(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func stringValue(_ value: Any?) -> String? {
        guard let string = value as? String else { return nil }
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func decodeJWTPayload(token: String?) -> [String: Any]? {
        guard let token, token.contains(".") else { return nil }
        let segments = token.split(separator: ".")
        guard segments.count >= 2 else { return nil }

        var payload = String(segments[1])
        let remainder = payload.count % 4
        if remainder > 0 {
            payload += String(repeating: "=", count: 4 - remainder)
        }
        payload = payload
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")

        guard let data = Data(base64Encoded: payload),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return json
    }

    /// access_token 的签发时间（iat，缺失时用 exp），用来比较同一账号哪份 token 更新。
    private func tokenIssuedAt(_ accessToken: String?) -> Double {
        let payload = decodeJWTPayload(token: accessToken)
        return (payload?["iat"] as? Double) ?? (payload?["exp"] as? Double) ?? 0
    }

    private func decodeEmail(fromJWT token: String?) -> String? {
        guard let payload = decodeJWTPayload(token: token) else { return nil }
        if let email = stringValue(payload["email"]) {
            return email
        }
        if let profile = payload["https://api.openai.com/profile"] as? [String: Any] {
            return stringValue(profile["email"])
        }
        return nil
    }

    private func boolValue(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) == CFBooleanGetTypeID() else {
            return nil
        }
        return number.boolValue
    }

    private func decodeFedrampFlag(fromJWT token: String?) -> Bool? {
        guard let payload = decodeJWTPayload(token: token),
              let auth = payload["https://api.openai.com/auth"] as? [String: Any] else {
            return nil
        }
        return boolValue(auth["chatgpt_account_is_fedramp"])
    }

    private func decodePlanType(fromJWT token: String?) -> String? {
        guard let payload = decodeJWTPayload(token: token) else { return nil }
        if let auth = payload["https://api.openai.com/auth"] as? [String: Any] {
            return stringValue(auth["chatgpt_plan_type"])
        }
        return nil
    }

    // MARK: - ChatGPT / Codex Plan Mapping
    // 基于 openai/codex 的 PlanType / KnownPlan（codex-rs/protocol/src/{account,auth}.rs）做映射，
    // 个人方案展示名与官方一致（pro → Pro (More)，prolite → Pro，promax → Pro (Max)）。要点：
    //   - 旧的 "team" 已更名为 "ChatGPT Business"，团队类方案统一展示为 Business（旧账号 JWT 仍可能下发 team）；
    //   - ent26 / enterprise_cbp_* / "hc" → Enterprise；edu_* / sci_* 属于教育科研工作区。

    /// 规范化原始 plan 键：小写、去空白、空格/连字符→下划线，
    /// 以便同时兼容原始值（"self_serve_business_usage_based"）与展示名（"Self Serve Business Usage Based"）。
    private static func normalizePlanKey(_ raw: String) -> String {
        raw.lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: " ", with: "_")
            .replacingOccurrences(of: "-", with: "_")
    }

    private static let businessPlanKeys: Set<String> = [
        "team", "self_serve_business_prolite", "self_serve_business_usage_based", "business"
    ]
    private static let enterprisePlanKeys: Set<String> = [
        "ent26", "enterprise", "enterprise_cbp_automation", "enterprise_cbp_trial",
        "enterprise_cbp_usage_based", "hc", "hc_consumption", "law", "finserv"
    ]
    /// 含展示名形式（academic_researchers*），因为 workspaceType 也会拿展示名来判断。
    private static let educationPlanKeys: Set<String> = [
        "edu", "education", "edu_plus", "edu_pro",
        "sci", "sci_plus", "academic_researchers", "academic_researchers_plus"
    ]

    /// 展示名（贴合 ChatGPT / Codex 现行方案命名）。未知值原样返回。
    public static func planDisplayName(forRaw raw: String?) -> String? {
        guard let raw, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let key = normalizePlanKey(raw)
        switch key {
        case "free": return "Free"
        case "go": return "Go"
        case "plus": return "Plus"
        case "pro": return "Pro (More)"
        case "prolite": return "Pro"
        case "promax": return "Pro (Max)"
        case "edu_plus": return "Edu Plus"
        case "edu_pro": return "Edu Pro"
        case "sci": return "Academic Researchers"
        case "sci_plus": return "Academic Researchers Plus"
        default:
            if businessPlanKeys.contains(key) { return "Business" }
            if enterprisePlanKeys.contains(key) { return "Enterprise" }
            if key == "edu" || key == "education" { return "Edu" }
            return raw
        }
    }

    /// Derive a workspace type label from the plan string (raw value or display name).
    /// 个人计划 (free/go/plus/pro*) → "Personal"；团队/企业/教育科研 → 对应工作区名。
    static func workspaceType(fromPlan plan: String?) -> String {
        guard let plan, !plan.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return "Personal"
        }
        let key = normalizePlanKey(plan)
        if businessPlanKeys.contains(key) { return "Business" }
        if enterprisePlanKeys.contains(key) { return "Enterprise" }
        if educationPlanKeys.contains(key) { return "Edu" }
        return "Personal"
    }

    // MARK: - Smart Circuit Breaker Implementation

    private struct CircuitBreakerResult {
        let tripped: Bool
        let reason: String
        let error: String?
    }

    private func postProcessUsage(_ usage: inout ProviderUsage, fileURL: URL?) {
        guard let fileURL else { return }
        let email = usage.accountEmail
        if let circuitBreakerInfo = applySmartCircuitBreaker(at: fileURL, usage: usage, email: email) {
            usage.extra["circuitBreakerTripped"] = AnyCodable(circuitBreakerInfo.tripped)
            usage.extra["circuitBreakerReason"] = AnyCodable(circuitBreakerInfo.reason)
            if let error = circuitBreakerInfo.error { usage.extra["circuitBreakerError"] = AnyCodable(error) }
        }
    }

    private func applySmartCircuitBreaker(at fileURL: URL, usage: ProviderUsage, email: String?) -> CircuitBreakerResult? {
        // shortcut: managed CPA subscriptions are paused (§41.3/§42); never mutate legacy CLIProxyAPI/auth in production.
        guard allowCPACircuitBreakerMutation else { return nil }
        guard CodexPoolProtectionSettings.isEnabled(homeDirectory: homeDirectory) else { return nil }
        let configuredThreshold = CodexPoolProtectionSettings.threshold(homeDirectory: homeDirectory)
        let windowKeys = usage.extra["codexQuotaWindowKeys"]?.value as? [String: String] ?? [:]
        var windows: [(key: String?, label: String, remaining: Double)] = []
        if let remaining = usage.primary?.remainingPercent, remaining.isFinite {
            windows.append((windowKeys["primary"], usage.primary?.label ?? "Primary Window", remaining))
        }
        if let remaining = usage.secondary?.remainingPercent, remaining.isFinite {
            windows.append((windowKeys["secondary"], usage.secondary?.label ?? "Weekly Window", remaining))
        }
        if let items = usage.extra["extraWindows"]?.value as? [AnyCodable] {
            for item in items {
                guard let dict = item.value as? [String: AnyCodable],
                      dict["affectsStatus"]?.value as? Bool == true,
                      let used = (dict["usedPercent"]?.value as? NSNumber)?.doubleValue,
                      used.isFinite else { continue }
                // Monthly spend control is the only status-affecting extra window.
                windows.append(("monthly-credit-limit", (dict["label"]?.value as? String) ?? "Monthly Credit Limit", max(0, 100 - used)))
            }
        }
        let depleted = windows.first { $0.remaining <= configuredThreshold }
        let shouldTrip = depleted != nil
        let reason = depleted.map { "\($0.label) còn \(Int($0.remaining))% (<= \(Int(configuredThreshold))%)" }
            ?? "Quota above configured \(Int(configuredThreshold))% threshold."
        var quotaRemaining = Dictionary(windows.compactMap { window in window.key.map { ($0, window.remaining) } }, uniquingKeysWith: min)
        if windows.contains(where: { $0.key == nil && $0.remaining <= configuredThreshold }) {
            // A low quota without a stable duration can pause, but cannot prove later recovery.
            quotaRemaining["unknown-window"] = 0
        }

        let identity = CodexAccountIdentity(accountId: usage.usageAccountId, userId: usage.extra["userId"]?.value as? String, email: email)
        let targets = QuotaCircuitBreakerHelper.findTargetCPAAuthFiles(
            providerPrefix: "codex",
            email: email,
            currentFileURL: fileURL,
            homeDirectory: homeDirectory,
            codexIdentity: identity
        )
        guard !targets.isEmpty else { return nil }

        if let outcome = CodexPoolProtectionSettings.sync(
            targets: targets,
            shouldTrip: shouldTrip,
            reason: reason,
            homeDirectory: homeDirectory,
            identity: identity,
            quotaRemaining: quotaRemaining,
            threshold: configuredThreshold
        ) {
            return CircuitBreakerResult(tripped: outcome.tripped, reason: outcome.reason, error: outcome.error)
        }
        return nil
    }
}

/// Serializes Codex OAuth refresh per workspace so parallel account fetches
/// cannot rotate the same refresh_token. Callers must reload/persist inside
/// `run`; awaiting across the actor boundary is not a lock.
public actor CodexOAuthRefreshSerializer {
    public static let shared = CodexOAuthRefreshSerializer()
    private var tails: [String: Task<Void, Never>] = [:]

    public static func lockKey(accountId: String?, userId: String?, refreshToken: String?, path: String?) -> String {
        if let account = accountId?.trimmingCharacters(in: .whitespacesAndNewlines), !account.isEmpty,
           let user = userId?.trimmingCharacters(in: .whitespacesAndNewlines), !user.isEmpty {
            return "ws:\(account.lowercased()):\(user.lowercased())"
        }
        let token = refreshToken?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !token.isEmpty {
            return "rt:\(token)"
        }
        if let path, !path.isEmpty {
            return "path:\(AccountCredentialStore.normalizedAuthFilePath(path))"
        }
        return "codex-oauth"
    }

    public func run<T: Sendable>(
        key: String,
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let previous = tails[key]
        let current = Task {
            await previous?.value
            try Task.checkCancellation()
            return try await operation()
        }
        tails[key] = Task { _ = try? await current.value }
        return try await withTaskCancellationHandler(operation: {
            try await current.value
        }, onCancel: {
            current.cancel()
        })
    }
}

// ProviderUsage doesn't have accountId by default, add it via extra
extension ProviderUsage {
    var accountId: String? {
        get { extra["accountId"]?.value as? String }
        set { extra["accountId"] = newValue.map { AnyCodable($0) } }
    }
}

/// One quota lane across native discovery and managed credentials, including
/// separate ProviderEngine instances. OAuth's account lock has a different job.
private actor CodexQuotaPollSerializer {
    static let shared = CodexQuotaPollSerializer()
    private var tail: Task<Void, Never>?
    private var finishedAt: Date?
    func run(timeout: Double, operation: @escaping @Sendable () async throws -> ProviderUsage) async throws -> ProviderUsage {
        let previous = tail
        let current = Task {
            await previous?.value
            try Task.checkCancellation()
            if let finishedAt = self.finishedAt {
                let delay = Double.random(in: 0.8...2.5) - Date().timeIntervalSince(finishedAt)
                if delay > 0 { try await Task.sleep(for: .seconds(delay)) }
            }
            defer { self.finishedAt = Date() }
            return try await withTimeout(seconds: timeout) { try await operation() }
        }
        tail = Task { _ = try? await current.value }
        return try await withTaskCancellationHandler { try await current.value } onCancel: { current.cancel() }
    }
}
