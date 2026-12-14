import Foundation
@testable import QuotaBackend

struct ProviderAuthCandidate {
    enum IdentityScope: String { case sharedSource }
    var id = "candidate"
    var providerId = "antigravity"
    var title = "fixture@example.invalid"
    var authMethod: AuthMethod = .authFile
    var shouldCopyFile = true
    var sourcePath: String?
    var credentialValue: String
    var sourceIdentifier = "antigravity-ide:fixture@example.invalid"
    var sessionFingerprint: String? = "fixture@example.invalid"
    var identityScope = IdentityScope.sharedSource
    var workspaceId: String? = nil
    var capturesWorkspaceIdentity: Bool = false
    var requiresLiveSessionVerification: Bool = false
}

enum ProviderRegistry {
    static var injected: AntigravityProvider!
    static func provider(for _: String) -> Any? { injected }
}

// PRODUCTION_MANAGED_IMPORT_STORE

enum GeminiCredentialBridge {
    static func makeNativePayload(from data: Data) throws -> Data { data }
}

enum ProviderAuthManager {
    static var injected: ProviderAuthCandidate!
    nonisolated(unsafe) static var onWritePrivateAuthData: ((Data, URL) -> Void)?
    static func unmanagedCandidates(for _: String) -> [ProviderAuthCandidate] { [injected] }
    static func probeValidateLocalMetadata(_ credential: AccountCredential) throws -> ProviderUsage {
        try validateLocalAuthFileMetadata(credential: credential)
    }
    // PRODUCTION_AUTHENTICATE_CANDIDATE
    // PRODUCTION_NORMALIZED_AGY_WORKSPACE
    // PRODUCTION_RESOLVED_AGY_WORKSPACE
    static func isCandidateManaged(_ candidate: ProviderAuthCandidate, resolvedWorkspaceId: String?, includeHidden: Bool = true) -> Bool { false }
    static func isCredentialAlreadyManaged(_ credential: AccountCredential, includeHidden: Bool = true) -> Bool { false }
    private static func stageDeferredAuthFileIfNeeded(
        for candidate: ProviderAuthCandidate
    ) throws -> (directoryURL: URL, fileURL: URL)? { nil }
    // PRODUCTION_VALIDATE
    // PRODUCTION_VALIDATE_LOCAL_METADATA
    // PRODUCTION_COPY_IMPORTED_AUTH_FILE
    // PRODUCTION_MANAGED_IMPORT_DIRECTORY
    // PRODUCTION_SANITIZED_FILENAME_STEM
}

struct Settings { var backendMode = "local" }

@MainActor final class ProviderRefreshCoordinator {
    var settings = Settings()
    var discoveryFailureBackoff: [String: Date] = [:]
    var discoveryFailureCooldown: TimeInterval = 300
    var registered = 0
    func discoveryBackoffKey(for candidate: ProviderAuthCandidate) -> String { candidate.id }
    func shouldSuppressAutoManagedCandidate(_ candidate: ProviderAuthCandidate, providerId: String, resolvedWorkspaceId: String? = nil) -> Bool { false }
    func shouldSuppressAutoManagedAccount(providerId: String, usage: ProviderUsage, credential: AccountCredential) -> Bool { false }
    func registerAuthenticatedCredential(_ credential: AccountCredential, usage: ProviderUsage, note: String?, providerDisplayTitle: String) throws { registered += 1 }
    func providerTitleForId(_ id: String) -> String { id }
    // PRODUCTION_SYNC_UNIFIED
}

extension String { var nilIfBlank: String? { isEmpty ? nil : self } }

actor ConcurrentImportGate {
    private var calls = 0
    private var firstStarted = false
    private var released = false
    private var startedWaiter: CheckedContinuation<Void, Never>?
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    func handleStatusCall() async -> [String: Any]? {
        calls += 1
        if calls == 1 {
            firstStarted = true
            startedWaiter?.resume()
            startedWaiter = nil
            await withCheckedContinuation { releaseWaiter = $0 }
            return ["userStatus": ["email": "fixture@example.invalid", "userTier": ["id": "pro", "name": "Pro"]]]
        }
        if released {
            return ["userStatus": ["email": "fixture@example.invalid", "userTier": ["id": "pro", "name": "Pro"]]]
        }
        return nil
    }

    func waitForFirstStart() async {
        if !firstStarted {
            await withCheckedContinuation { startedWaiter = $0 }
        }
    }

    func releaseFirst() {
        released = true
        releaseWaiter?.resume()
        releaseWaiter = nil
    }
}

@main struct DiscoveryAntiBanRegression {
    @MainActor static func main() async throws {
        let fixtureBase = CommandLine.arguments.dropFirst().first.map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? TokenSaverSettingsStore.resolvedTemporaryDirectory()
        try FileManager.default.createDirectory(at: fixtureBase, withIntermediateDirectories: true)
        let home = fixtureBase.appendingPathComponent(UUID().uuidString)
        let managedBase = home.appendingPathComponent("AppSupport")
        try FileManager.default.createDirectory(at: managedBase, withIntermediateDirectories: true)
        ProviderManagedImportStore.managedBase = managedBase
        let managedRoot = try ProviderManagedImportStore.managedImportsRootDirectory()
        defer { try? FileManager.default.removeItem(at: home); StubURLProtocol.uninstall() }

        let source = home.appendingPathComponent("ide-import.json")
        try Data(#"{"type":"antigravity","email":"fixture@example.invalid","access_token":"fixture","refresh_token":"fixture-refresh","expired":"2099-01-01T00:00:00Z"}"#.utf8).write(to: source)
        ProviderAuthManager.injected = ProviderAuthCandidate(sourcePath: source.path, credentialValue: source.path)

        let load = "https://daily-cloudcode-pa.googleapis.com/v1internal:loadCodeAssist"
        let quota = "https://daily-cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary"
        let summary = #"{"groups":[{"displayName":"Gemini Models","buckets":[{"bucketId":"gemini-weekly","window":"weekly","remainingFraction":0.8,"resetTime":"2027-01-01T00:00:00Z"}]}]}"#
        StubURLProtocol.install(hosts: ["googleapis.com"])
        StubURLProtocol.respond(load, body: "{}")
        StubURLProtocol.respond(quota, body: summary)

        // 1. Default localOnly with closed IDE sends ZERO Google HTTPS/OAuth during automatic discovery and leaves no backoff poison or stray copies.
        let absent = AntigravityLocalQuotaReader(listProcesses: { [] }, listPorts: { _ in [] }, callRPC: { _, _, _, _ in nil })
        ProviderRegistry.injected = AntigravityProvider(homeDirectory: home.path, localQuotaReader: absent)
        let coordinator = ProviderRefreshCoordinator()
        await coordinator.syncUnifiedManagedAccounts(for: ["antigravity"])
        let emptyAfterFail = (try? FileManager.default.contentsOfDirectory(atPath: managedRoot.appendingPathComponent("antigravity").path)) ?? []
        precondition(coordinator.registered == 0 && StubURLProtocol.requests.isEmpty && coordinator.discoveryFailureBackoff.isEmpty && emptyAfterFail.isEmpty,
                     "Closed IDE discovery must send 0 Google HTTP requests, leave no stray copied files, and must not set discovery backoff")

        // 2. Even if pollingMode == .randomTrickle, passive automatic discovery stays localOnly (0 Google HTTP) until IDE runs or user connects explicitly.
        try AntigravityPoolProtectionSettings.setPollingMode(.randomTrickle, homeDirectory: home.path)
        await coordinator.syncUnifiedManagedAccounts(for: ["antigravity"])
        precondition(coordinator.registered == 0 && StubURLProtocol.requests.isEmpty,
                     "Passive discovery in randomTrickle also stays localOnly when IDE is closed")

        // 3. Even when Antigravity IDE is running locally on 127.0.0.1, background syncUnifiedManagedAccounts skips Antigravity auto-import (0 files, 0 HTTP).
        let liveReader = AntigravityLocalQuotaReader(
            listProcesses: { [.init(pid: 1, csrfToken: "csrf")] },
            listPorts: { _ in [60439] },
            callRPC: { _, method, _, _ in
                if method.hasSuffix("GetUserStatus") {
                    return ["userStatus": ["email": "fixture@example.invalid", "userTier": ["id": "pro", "name": "Pro"]]]
                }
                return ["response": ["groups": [["displayName": "Gemini Models", "buckets": [["bucketId": "gemini-5h", "window": "5h", "remainingFraction": 0.9, "resetTime": "2027-01-01T00:00:00Z"]]]]]]
            }
        )
        ProviderRegistry.injected = AntigravityProvider(homeDirectory: home.path, localQuotaReader: liveReader)
        await coordinator.syncUnifiedManagedAccounts(for: ["antigravity"])
        let emptyAfterRunningSync = (try? FileManager.default.contentsOfDirectory(atPath: managedRoot.appendingPathComponent("antigravity").path)) ?? []
        precondition(coordinator.registered == 0 && emptyAfterRunningSync.isEmpty && StubURLProtocol.requests.isEmpty,
                     "Background syncUnifiedManagedAccounts must never auto-import Antigravity or persist token files")

        // 3b. Explicit manual connect succeeds via 127.0.0.1 loopback RPC with 0 Google HTTP requests AND strips OAuth tokens on disk.
        let (manualCred, _) = try await ProviderAuthManager.authenticateCandidate(ProviderAuthManager.injected, localOnly: true)
        let manualData = try Data(contentsOf: URL(fileURLWithPath: manualCred.credential))
        let manualJSON = try JSONSerialization.jsonObject(with: manualData) as? [String: Any]
        precondition(manualJSON?["local_only"] as? Bool == true
                        && manualJSON?["auth_mode"] as? String == "local_loopback_only"
                        && manualJSON?["email"] as? String == "fixture@example.invalid"
                        && manualJSON?["access_token"] == nil
                        && manualJSON?["refresh_token"] == nil
                        && manualJSON?["id_token"] == nil
                        && StubURLProtocol.requests.isEmpty,
                     "Explicit manual Antigravity connect uses 127.0.0.1 RPC with 0 Google HTTP and stores tokenless local-only metadata")
        ProviderManagedImportStore.cleanupManagedImports(forDeletedCredentials: [manualCred], referencedBy: [])

        // 4. Policy compliance: closed IDE explicit connect refuses remote Google HTTPS fallback, while metadata fallback stays strictly local (0 HTTPS).
        ProviderRegistry.injected = AntigravityProvider(homeDirectory: home.path, localQuotaReader: absent)
        var absentExplicitCode: String?
        do {
            _ = try await ProviderAuthManager.authenticateCandidate(ProviderAuthManager.injected)
        } catch let error as ProviderError {
            absentExplicitCode = error.code
        }
        precondition(absentExplicitCode == "local_only_unavailable" && StubURLProtocol.requests.isEmpty,
                     "Explicit closed-IDE connect fails closed locally without Google HTTPS fallback")
        let localMeta = try await ProviderAuthManager.authenticateCandidate(
            ProviderAuthManager.injected,
            localOnly: true,
            allowLocalMetadataFallback: true
        )
        precondition(localMeta.0.providerId == "antigravity"
                        && (localMeta.1.extra["snapshotState"]?.value as? String) == "pending"
                        && StubURLProtocol.requests.isEmpty,
                     "Local metadata fallback preserves offline pending registration with 0 Google HTTPS calls")

        // 5. [R5 Finding 2] Concurrent same-second imports via production copyImportedAuthFile use distinct UUID files; failed cleanup cannot delete first credential.
        let concBase = home.appendingPathComponent("ConcurrentAppSupport")
        try FileManager.default.createDirectory(at: concBase, withIntermediateDirectories: true)
        ProviderManagedImportStore.managedBase = concBase
        let concManagedRoot = try ProviderManagedImportStore.managedImportsRootDirectory()
        let ns = Calendar.current.component(.nanosecond, from: Date())
        if ns > 500_000_000 {
            try await Task.sleep(for: .nanoseconds(1_050_000_000 - ns))
        }
        let gate = ConcurrentImportGate()
        let concReader = AntigravityLocalQuotaReader(
            listProcesses: { [.init(pid: 1, csrfToken: "csrf")] },
            listPorts: { _ in [60440] },
            callRPC: { _, method, _, _ in
                if method.hasSuffix("GetUserStatus") {
                    return await gate.handleStatusCall()
                }
                return ["response": ["groups": [["displayName": "Gemini Models", "buckets": [["bucketId": "gemini-5h", "window": "5h", "remainingFraction": 0.9, "resetTime": "2027-01-01T00:00:00Z"]]]]]]
            }
        )
        ProviderRegistry.injected = AntigravityProvider(homeDirectory: home.path, localQuotaReader: concReader)
        let concCandidate = ProviderAuthManager.injected!
        let firstImport = Task { try await ProviderAuthManager.authenticateCandidate(concCandidate, localOnly: true) }
        await gate.waitForFirstStart()
        let agyDir = concManagedRoot.appendingPathComponent("antigravity")
        let filesBeforeSecond = try FileManager.default.contentsOfDirectory(atPath: agyDir.path)
        precondition(filesBeforeSecond.count == 1, "First import wrote exactly one UUID-suffixed managed file")
        var secondErrorCode: String?
        do {
            _ = try await ProviderAuthManager.authenticateCandidate(concCandidate, localOnly: true)
        } catch let error as ProviderError {
            secondErrorCode = error.code
        }
        let filesAfterSecondFail = try FileManager.default.contentsOfDirectory(atPath: agyDir.path)
        await gate.releaseFirst()
        let (firstCredential, _) = try await firstImport.value
        precondition(secondErrorCode == "local_only_unavailable"
                        && filesAfterSecondFail == filesBeforeSecond
                        && FileManager.default.fileExists(atPath: firstCredential.credential),
                     "R5-F2 Concurrent failed import cleans only its own UUID file without deleting the succeeding credential")

        // 6. [R6 Finding 2] Runtime deletion cleanup removes only unreferenced files owned by deleted credentials, sparing in-flight imports & shared paths.
        let cleanupBase = home.appendingPathComponent("CleanupAppSupport")
        try FileManager.default.createDirectory(at: cleanupBase, withIntermediateDirectories: true)
        ProviderManagedImportStore.managedBase = cleanupBase
        let cleanupAgyDir = try ProviderManagedImportStore.managedImportsRootDirectory().appendingPathComponent("antigravity")
        try FileManager.default.createDirectory(at: cleanupAgyDir, withIntermediateDirectories: true)
        let retainedFile = cleanupAgyDir.appendingPathComponent("retained.json")
        let deletedFile = cleanupAgyDir.appendingPathComponent("deleted.json")
        let sharedFile = cleanupAgyDir.appendingPathComponent("shared.json")
        for url in [retainedFile, deletedFile, sharedFile] {
            try FileManager.default.copyItem(at: source, to: url)
        }
        let retainedCred = AccountCredential(providerId: "antigravity", accountLabel: "retained", authMethod: .authFile, credential: retainedFile.path)
        let retainedShared = AccountCredential(providerId: "antigravity", accountLabel: "retainedShared", authMethod: .authFile, credential: sharedFile.path)
        let deletedCred = AccountCredential(providerId: "antigravity", accountLabel: "deleted", authMethod: .authFile, credential: deletedFile.path)
        let deletedShared = AccountCredential(providerId: "antigravity", accountLabel: "deletedShared", authMethod: .authFile, credential: sharedFile.path)
        let cleanupGate = ConcurrentImportGate()
        let cleanupReader = AntigravityLocalQuotaReader(
            listProcesses: { [.init(pid: 1, csrfToken: "csrf")] },
            listPorts: { _ in [60441] },
            callRPC: { _, method, _, _ in
                if method.hasSuffix("GetUserStatus") {
                    return await cleanupGate.handleStatusCall()
                }
                return ["response": ["groups": [["displayName": "Gemini Models", "buckets": [["bucketId": "gemini-5h", "window": "5h", "remainingFraction": 0.9, "resetTime": "2027-01-01T00:00:00Z"]]]]]]
            }
        )
        ProviderRegistry.injected = AntigravityProvider(homeDirectory: home.path, localQuotaReader: cleanupReader)
        let pendingImport = Task { try await ProviderAuthManager.authenticateCandidate(concCandidate, localOnly: true) }
        await cleanupGate.waitForFirstStart()
        let beforeCleanupFiles = try FileManager.default.contentsOfDirectory(atPath: cleanupAgyDir.path)
        precondition(beforeCleanupFiles.count == 4, "Three existing managed files plus one in-flight import exist prior to runtime deletion")
        ProviderManagedImportStore.cleanupManagedImports(
            forDeletedCredentials: [deletedCred, deletedShared],
            referencedBy: [retainedCred, retainedShared]
        )
        let afterCleanupFiles = try FileManager.default.contentsOfDirectory(atPath: cleanupAgyDir.path)
        await cleanupGate.releaseFirst()
        let (pendingCredential, _) = try await pendingImport.value
        precondition(!FileManager.default.fileExists(atPath: deletedFile.path)
                        && FileManager.default.fileExists(atPath: retainedFile.path)
                        && FileManager.default.fileExists(atPath: sharedFile.path)
                        && afterCleanupFiles.count == 3
                        && FileManager.default.fileExists(atPath: pendingCredential.credential),
                     "R6-F2 Runtime account deletion removes only unreferenced deleted files while preserving retained, shared, and in-flight imports")

        // 7. [§5.1 Probes A/B/C] Zero-writer-call rejections for malformed/non-object/unrelated JSON and strict explicit-email tokenless check
        let probeBase = home.appendingPathComponent("ProbeAppSupport")
        try FileManager.default.createDirectory(at: probeBase, withIntermediateDirectories: true)
        ProviderManagedImportStore.managedBase = probeBase
        let probeManagedAgy = try ProviderManagedImportStore.managedImportsRootDirectory().appendingPathComponent("antigravity")
        var writeCalls = 0
        ProviderAuthManager.onWritePrivateAuthData = { _, _ in writeCalls += 1 }
        defer { ProviderAuthManager.onWritePrivateAuthData = nil }

        // Probe A (P1): malformed JSON and non-object JSON root never reach managed writer
        let malformedFile = home.appendingPathComponent("truncated-token.json")
        try Data(#"{"access_token":"ya29.partial"#.utf8).write(to: malformedFile)
        var malformedCode: String?
        do {
            _ = try await ProviderAuthManager.authenticateCandidate(
                ProviderAuthCandidate(sourcePath: malformedFile.path, credentialValue: malformedFile.path),
                localOnly: true,
                allowLocalMetadataFallback: true
            )
        } catch let error as ProviderError { malformedCode = error.code }
        let nonObjectFile = home.appendingPathComponent("array-root.json")
        try Data(#"["fixture@example.invalid"]"#.utf8).write(to: nonObjectFile)
        var nonObjectCode: String?
        do {
            _ = try await ProviderAuthManager.authenticateCandidate(
                ProviderAuthCandidate(sourcePath: nonObjectFile.path, credentialValue: nonObjectFile.path),
                localOnly: true,
                allowLocalMetadataFallback: true
            )
        } catch let error as ProviderError { nonObjectCode = error.code }
        precondition(malformedCode == "invalid_auth_file" && nonObjectCode == "invalid_auth_file"
                        && writeCalls == 0
                        && !FileManager.default.fileExists(atPath: probeManagedAgy.path),
                     "Probe A: malformed and non-object JSON fail before managed writer (writeCalls=0)")

        // Probe B (P2): unrelated email-bearing JSON & wrong-provider JSON never turn into Antigravity accounts offline
        let unrelatedFile = home.appendingPathComponent("contacts-export.json")
        try Data(#"{"email":"contact@example.invalid","phone":"555-0100"}"#.utf8).write(to: unrelatedFile)
        var unrelatedCode: String?
        do {
            _ = try await ProviderAuthManager.authenticateCandidate(
                ProviderAuthCandidate(sourcePath: unrelatedFile.path, credentialValue: unrelatedFile.path),
                localOnly: true,
                allowLocalMetadataFallback: true
            )
        } catch let error as ProviderError { unrelatedCode = error.code }
        let wrongTypeFile = home.appendingPathComponent("codex-typed.json")
        try Data(#"{"type":"codex","email":"codex@example.invalid","access_token":"ya29.wrong"}"#.utf8).write(to: wrongTypeFile)
        var wrongTypeCode: String?
        do {
            _ = try await ProviderAuthManager.authenticateCandidate(
                ProviderAuthCandidate(sourcePath: wrongTypeFile.path, credentialValue: wrongTypeFile.path),
                localOnly: true,
                allowLocalMetadataFallback: true
            )
        } catch let error as ProviderError { wrongTypeCode = error.code }
        precondition(unrelatedCode == "invalid_auth_file" && wrongTypeCode == "invalid_auth_file"
                        && writeCalls == 0
                        && !FileManager.default.fileExists(atPath: probeManagedAgy.path),
                     "Probe B: unrelated email-bearing and wrong-type JSON reject offline with 0 writer calls")

        // Probe C (P2): tokenless local-only metadata without JSON email fails even when credential.accountLabel is populated
        let labelOnlyFile = home.appendingPathComponent("label-only.json")
        try Data(#"{"auth_mode":"local_loopback_only","local_only":true}"#.utf8).write(to: labelOnlyFile)
        var labelOnlyCode: String?
        do {
            _ = try ProviderAuthManager.probeValidateLocalMetadata(
                AccountCredential(providerId: "antigravity", accountLabel: "Work Caption", authMethod: .authFile, credential: labelOnlyFile.path)
            )
        } catch let error as ProviderError { labelOnlyCode = error.code }
        precondition(labelOnlyCode == "missing_token",
                     "Probe C: tokenless metadata missing JSON email rejects even with populated accountLabel")

        // Probe D (§5.3 P2 #1 & #2): reject untyped Gemini-native export & numeric local_only:1; accept real JSON Boolean local_only:true
        let geminiNativeFile = home.appendingPathComponent("gemini-native-export.json")
        try Data(#"{"email":"gemini-native@example.invalid","access_token":"ya29.gemini","refresh_token":"1//gemini","expiry_date":1893456000000,"token_type":"Bearer","scope":"openid email"}"#.utf8).write(to: geminiNativeFile)
        var geminiNativeCode: String?
        do {
            _ = try await ProviderAuthManager.authenticateCandidate(
                ProviderAuthCandidate(sourcePath: geminiNativeFile.path, credentialValue: geminiNativeFile.path),
                localOnly: true,
                allowLocalMetadataFallback: true
            )
        } catch let error as ProviderError { geminiNativeCode = error.code }
        precondition(geminiNativeCode == "invalid_auth_file"
                        && writeCalls == 0
                        && !FileManager.default.fileExists(atPath: probeManagedAgy.path),
                     "Probe D1: untyped Gemini-native OAuth export rejects with 0 writer calls")

        for (fileName, payload) in [
            ("numeric-local-only.json", #"{"local_only":1,"email":"num@example.invalid"}"#),
            ("numeric-with-mode.json", #"{"auth_mode":"local_loopback_only","local_only":1,"email":"num-mode@example.invalid"}"#)
        ] {
            let file = home.appendingPathComponent(fileName)
            try Data(payload.utf8).write(to: file)
            var copyErr: String?
            do {
                _ = try await ProviderAuthManager.authenticateCandidate(
                    ProviderAuthCandidate(sourcePath: file.path, credentialValue: file.path),
                    localOnly: true,
                    allowLocalMetadataFallback: true
                )
            } catch let error as ProviderError { copyErr = error.code }
            var metaErr: String?
            do {
                _ = try ProviderAuthManager.probeValidateLocalMetadata(
                    AccountCredential(providerId: "antigravity", accountLabel: nil, authMethod: .authFile, credential: file.path)
                )
            } catch let error as ProviderError { metaErr = error.code }
            precondition(copyErr == "invalid_auth_file" && metaErr == "invalid_auth_file"
                            && writeCalls == 0
                            && !FileManager.default.fileExists(atPath: probeManagedAgy.path),
                         "Probe D2: numeric local_only:1 rejected by both importer and metadata validator (\(fileName))")
        }

        let realBoolFile = home.appendingPathComponent("real-bool-local-only.json")
        try Data(#"{"local_only":true,"email":"real-bool@example.invalid"}"#.utf8).write(to: realBoolFile)
        let (realBoolCred, realBoolUsage) = try await ProviderAuthManager.authenticateCandidate(
            ProviderAuthCandidate(sourcePath: realBoolFile.path, credentialValue: realBoolFile.path),
            localOnly: true,
            allowLocalMetadataFallback: true
        )
        let realBoolOutData = try Data(contentsOf: URL(fileURLWithPath: realBoolCred.credential))
        let realBoolOutJSON = try JSONSerialization.jsonObject(with: realBoolOutData) as? [String: Any]
        let realBoolNumber = realBoolOutJSON?["local_only"] as? NSNumber
        precondition(writeCalls == 1
                        && realBoolUsage.accountEmail == "real-bool@example.invalid"
                        && realBoolNumber != nil
                        && CFGetTypeID(realBoolNumber!) == CFBooleanGetTypeID()
                        && realBoolNumber!.boolValue == true
                        && realBoolOutJSON?["auth_mode"] as? String == "local_loopback_only"
                        && realBoolOutJSON?["email"] as? String == "real-bool@example.invalid",
                     "Probe D3: real JSON Boolean local_only:true succeeds and writes strict Boolean metadata")
        ProviderManagedImportStore.cleanupManagedImports(forDeletedCredentials: [realBoolCred], referencedBy: [])

        print("Discovery anti-ban workflow regression: PASS (8 assertions)")
    }
}
