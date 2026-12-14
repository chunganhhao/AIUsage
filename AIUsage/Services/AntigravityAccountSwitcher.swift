import Foundation
import CryptoKit
import SQLite3
#if canImport(AppKit)
import AppKit
#endif
#if canImport(QuotaBackend)
import QuotaBackend
#endif

// MARK: - Antigravity Account Switcher
// Manages local Antigravity IDE / Hub account switching without browser re-login:
//   1. Backs up per-account SQLite state rows before switching (~/.config/aiusage/antigravity-switch/snapshots/).
//   2. Updates ~/Library/Application Support/Antigravity/User/globalStorage/state.vscdb (and .backup if present):
//      - antigravityAuthStatus (email, name, apiKey, userStatusProtoBinaryBase64 Field 3 & Field 7)
//      - jetskiStateSync.agentManagerInitState (Field 6 OAuthTokenInfo, preserving Field 19+ preferences)
//      - antigravityUnifiedStateSync.oauthToken & antigravityUnifiedStateSync.userStatus
//      - antigravityOnboarding = "true"
//   3. Updates ~/.gemini/jetski-standalone-oauth-token and ~/.gemini/antigravity-cli/antigravity-oauth-token when present.

enum AntigravitySwitchError: LocalizedError, Equatable {
    case authFileNotFound(String)
    case invalidAuthFile(String)
    case missingAccessToken
    case missingRefreshToken
    case databaseNotFound(String)
    case databaseOpenFailed(String)
    case databaseWriteFailed(String)

    var errorDescription: String? {
        switch self {
        case .authFileNotFound(let path):
            return "Antigravity auth file not found at \(path)."
        case .invalidAuthFile(let reason):
            return "Invalid Antigravity auth file: \(reason)"
        case .missingAccessToken:
            return "Antigravity credential is missing an access token."
        case .missingRefreshToken:
            return "Antigravity credential has no refresh token and none could be recovered for this account."
        case .databaseNotFound(let path):
            return "Antigravity database not found at \(path). Launch Antigravity at least once first."
        case .databaseOpenFailed(let reason):
            return "Could not open Antigravity state database: \(reason)"
        case .databaseWriteFailed(let reason):
            return "Could not write Antigravity state database: \(reason)"
        }
    }
}

struct AntigravityIDECandidatePayload: Equatable {
    let email: String?
    let name: String?
    let accessToken: String
    let refreshToken: String?
    let databasePath: String
    let expiryDate: Date?
    let idToken: String?
    let projectId: String?
    let userScope: String?

    init(
        email: String?,
        name: String?,
        accessToken: String,
        refreshToken: String?,
        databasePath: String,
        expiryDate: Date? = nil,
        idToken: String? = nil,
        projectId: String? = nil,
        userScope: String? = nil
    ) {
        self.email = email
        self.name = name
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.databasePath = databasePath
        self.expiryDate = expiryDate
        self.idToken = idToken
        self.projectId = projectId
        self.userScope = userScope
    }
}

struct AntigravitySwitchedIdentity: Equatable {
    let email: String
    let name: String
    let sourceFilePath: String
}

struct AntigravityDetectedAccount: Equatable {
    let email: String?
    let name: String?
    let hasAccessToken: Bool
    let hasRefreshToken: Bool
}

struct AntigravityEnvironmentSummary: Equatable {
    let isAppInstalled: Bool
    let isAppRunning: Bool
    let appVersion: String?
    let mcpServerCount: Int
    let skillCount: Int
    let brainSessionCount: Int
    let geminiRulesPath: String
    let mcpConfigPath: String
    let activeAccountEmail: String?
    let activeStoragePath: String
    let activeModel: String?
    let thinkingEffort: String?
    let executionPolicy: String?
    let artifactReviewPolicy: String?
    let securityMode: String?
    let workspaceCount: Int
    let activeProjectId: String?
    let activeWorkspaceVerified: Bool

    init(
        isAppInstalled: Bool,
        isAppRunning: Bool,
        appVersion: String?,
        mcpServerCount: Int,
        skillCount: Int,
        brainSessionCount: Int,
        geminiRulesPath: String,
        mcpConfigPath: String,
        activeAccountEmail: String?,
        activeStoragePath: String,
        activeModel: String? = nil,
        thinkingEffort: String? = nil,
        executionPolicy: String? = nil,
        artifactReviewPolicy: String? = nil,
        securityMode: String? = nil,
        workspaceCount: Int = 0,
        activeProjectId: String? = nil,
        activeWorkspaceVerified: Bool = false
    ) {
        self.isAppInstalled = isAppInstalled
        self.isAppRunning = isAppRunning
        self.appVersion = appVersion
        self.mcpServerCount = mcpServerCount
        self.skillCount = skillCount
        self.brainSessionCount = brainSessionCount
        self.geminiRulesPath = geminiRulesPath
        self.mcpConfigPath = mcpConfigPath
        self.activeAccountEmail = activeAccountEmail
        self.activeStoragePath = activeStoragePath
        self.activeModel = activeModel
        self.thinkingEffort = thinkingEffort
        self.executionPolicy = executionPolicy
        self.artifactReviewPolicy = artifactReviewPolicy
        self.securityMode = securityMode
        self.workspaceCount = workspaceCount
        self.activeProjectId = activeProjectId
        self.activeWorkspaceVerified = activeWorkspaceVerified
    }

    static let empty = AntigravityEnvironmentSummary(
        isAppInstalled: false,
        isAppRunning: false,
        appVersion: nil,
        mcpServerCount: 0,
        skillCount: 0,
        brainSessionCount: 0,
        geminiRulesPath: "",
        mcpConfigPath: "",
        activeAccountEmail: nil,
        activeStoragePath: "Keychain (gemini/antigravity)"
    )
}

enum AntigravityAccountSwitcher {
    static let bundleIdentifier = "com.google.antigravity"
    static let keyringService = "gemini"
    static let keyringAccount = "antigravity"
    static let unifiedKeyringAccount = "antigravity-unified"
    static let keyringBase64Prefix = "go-keyring-base64:"
    static let keyringHexPrefix = "go-keyring-encoded:"

    private static let stateKeysToSnapshot = [
        "antigravityAuthStatus",
        "jetskiStateSync.agentManagerInitState",
        "antigravityUnifiedStateSync.oauthToken",
        "antigravityUnifiedStateSync.userStatus"
    ]
    private static let snapshotStoredTokenRefreshKey = "storedTokenRefreshToken"

    private static let keyringCacheLock = NSLock()
    private static var cachedLiveKeyringEntries: [String: (entry: (secret: String, modifiedAt: Date?)?, timestamp: Date)] = [:]

    // MARK: - Paths

    static func candidateDBPaths(homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path) -> [String] {
        [
            "\(homeDirectory)/Library/Application Support/Antigravity/User/globalStorage/state.vscdb",
            "\(homeDirectory)/Library/Application Support/Antigravity IDE/User/globalStorage/state.vscdb",
            "\(homeDirectory)/Library/Application Support/Antigravity/state.vscdb"
        ]
    }

    static func primaryDBPath(homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path) -> String {
        let candidates = candidateDBPaths(homeDirectory: homeDirectory)
        return candidates.first { FileManager.default.fileExists(atPath: $0) } ?? candidates[0]
    }

    static func appStoragePath(homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path) -> String {
        "\(homeDirectory)/Library/Application Support/Antigravity/app_storage.json"
    }

    static func credentialUserScopePath(homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path) -> String {
        "\(homeDirectory)/Library/Application Support/Antigravity/credential-user-scope"
    }

    static func readCredentialUserScope(
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> String? {
        let path = credentialUserScopePath(homeDirectory: homeDirectory)
        guard let raw = try? String(contentsOfFile: path, encoding: .utf8) else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func computeUserScope(fromIDToken idToken: String?) -> String? {
        guard let idToken = idToken?.trimmingCharacters(in: .whitespacesAndNewlines),
              !idToken.isEmpty else {
            return nil
        }
        let segments = idToken.split(separator: ".", omittingEmptySubsequences: false)
        guard segments.count >= 2 else { return nil }
        var b64 = String(segments[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = b64.count % 4
        if remainder > 0 {
            b64 += String(repeating: "=", count: 4 - remainder)
        }
        guard let payloadData = Data(base64Encoded: b64),
              let claims = (try? JSONSerialization.jsonObject(with: payloadData)) as? [String: Any],
              let sub = (claims["sub"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !sub.isEmpty else {
            return nil
        }
        let digest = SHA256.hash(data: Data(sub.utf8))
        let hex16 = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        return "u" + hex16
    }

    static func standaloneTokenPath(homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path) -> String {
        "\(homeDirectory)/.gemini/jetski-standalone-oauth-token"
    }

    static func testKeyringFilePath(homeDirectory: String) -> String {
        "\(homeDirectory)/.gemini/.keychain-gemini-antigravity"
    }

    static func testUnifiedKeyringFilePath(homeDirectory: String) -> String {
        "\(homeDirectory)/.gemini/.keychain-gemini-antigravity-unified"
    }

    private static func isRealUserHomeDirectory(_ homeDirectory: String) -> Bool {
        let lhs = URL(fileURLWithPath: homeDirectory).standardizedFileURL.path
        let rhs = URL(fileURLWithPath: FileManager.default.homeDirectoryForCurrentUser.path).standardizedFileURL.path
        return lhs == rhs
    }

    static func activeStorageDisplayPath(
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> String {
        if let best = resolveActiveStorageCandidates(homeDirectory: homeDirectory).first {
            return best.displayPath
        }
        if FileManager.default.fileExists(atPath: credentialUserScopePath(homeDirectory: homeDirectory)) {
            return "Keychain (gemini/antigravity-unified)"
        }
        if FileManager.default.fileExists(atPath: appStoragePath(homeDirectory: homeDirectory)) {
            return "Keychain (gemini/antigravity)"
        }
        return "~/Library/Application Support/Antigravity/.../state.vscdb"
    }

    static func snapshotsDirectory(homeDirectory: String) -> URL {
        URL(fileURLWithPath: homeDirectory)
            .appendingPathComponent(".config/aiusage/antigravity-switch/snapshots", isDirectory: true)
    }

    // MARK: - Keyring (zalando/go-keyring service="gemini", account="antigravity")

    static func encodeKeyringSecret(_ jsonData: Data) -> String {
        keyringBase64Prefix + jsonData.base64EncodedString()
    }

    static func decodeKeyringSecret(_ rawSecret: String) -> Data? {
        let trimmed = rawSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix(keyringBase64Prefix) {
            let b64 = String(trimmed.dropFirst(keyringBase64Prefix.count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return Data(base64Encoded: b64)
        }
        if trimmed.hasPrefix(keyringHexPrefix) {
            let hex = String(trimmed.dropFirst(keyringHexPrefix.count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard hex.count % 2 == 0 else { return nil }
            var data = Data(capacity: hex.count / 2)
            var index = hex.startIndex
            while index < hex.endIndex {
                let nextIndex = hex.index(index, offsetBy: 2)
                guard let byte = UInt8(hex[index..<nextIndex], radix: 16) else { return nil }
                data.append(byte)
                index = nextIndex
            }
            return data
        }
        if trimmed.hasPrefix("{") {
            return Data(trimmed.utf8)
        }
        return nil
    }

    static func parseKeychainAttributesModificationDate(_ output: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMddHHmmss"

        for tag in ["\"mdat\"<timedate>=", "\"cdat\"<timedate>="] {
            guard let tagRange = output.range(of: tag) else { continue }
            let tail = output[tagRange.upperBound...]
            let line = tail.prefix { $0 != "\n" && $0 != "\r" }
            guard let quoteStart = line.firstIndex(of: "\"") else { continue }
            let afterQuote = line[line.index(after: quoteStart)...]
            let digits = afterQuote.prefix(14)
            if digits.count == 14, digits.allSatisfy(\.isNumber),
               let parsed = formatter.date(from: String(digits)) {
                return parsed
            }
        }
        return nil
    }

    static func generateWriterID() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        for index in 0..<16 {
            bytes[index] = UInt8.random(in: 0...255)
        }
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func runSecurityCommand(
        arguments: [String],
        stdinString: String? = nil,
        timeoutSeconds: TimeInterval = 60.0,
        securityPath: String = "/usr/bin/security"
    ) -> (exitCode: Int32, stdout: String)? {
        guard FileManager.default.isExecutableFile(atPath: securityPath) else { return nil }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: securityPath)
        process.arguments = arguments
        // Install a non-nil terminationHandler so Foundation uses the GCD Mach port waiter
        // rather than blocking CFRunLoopRunInMode on Swift Concurrency cooperative threads.
        process.terminationHandler = { _ in }

        let stdoutPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.nullDevice

        var stdinPipe: Pipe?
        if stdinString != nil {
            let pipe = Pipe()
            process.standardInput = pipe
            stdinPipe = pipe
        } else {
            process.standardInput = FileHandle.nullDevice
        }

        do {
            try process.run()
        } catch {
            return nil
        }

        if let stdinString, let writer = stdinPipe?.fileHandleForWriting {
            try? writer.write(contentsOf: Data(stdinString.utf8))
            try? writer.close()
        }

        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while process.isRunning && Date() < deadline {
            Darwin.usleep(10_000)
        }
        if process.isRunning {
            process.terminate()
            let killDeadline = Date().addingTimeInterval(0.1)
            while process.isRunning && Date() < killDeadline {
                Darwin.usleep(10_000)
            }
            if process.isRunning {
                Darwin.kill(process.processIdentifier, SIGKILL)
            }
            return nil
        }

        let data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let output = String(data: data, encoding: .utf8) ?? ""
        return (process.terminationStatus, output)
    }

    static func readKeyringRawEntry(
        account: String = keyringAccount,
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> (secret: String, modifiedAt: Date?)? {
        if !isRealUserHomeDirectory(homeDirectory) {
            let path = account == unifiedKeyringAccount
                ? testUnifiedKeyringFilePath(homeDirectory: homeDirectory)
                : testKeyringFilePath(homeDirectory: homeDirectory)
            guard let data = FileManager.default.contents(atPath: path),
                  let secret = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !secret.isEmpty else {
                return nil
            }
            return (secret, fileModificationDate(atPath: path))
        }

        keyringCacheLock.lock()
        if let cached = cachedLiveKeyringEntries[account],
           Date().timeIntervalSince(cached.timestamp) < 1.0 {
            keyringCacheLock.unlock()
            return cached.entry
        }
        keyringCacheLock.unlock()

        guard let secretRes = runSecurityCommand(arguments: [
            "find-generic-password", "-s", keyringService, "-wa", account
        ]), secretRes.exitCode == 0 else {
            keyringCacheLock.lock()
            cachedLiveKeyringEntries[account] = (entry: nil, timestamp: Date())
            keyringCacheLock.unlock()
            return nil
        }

        let secret = secretRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !secret.isEmpty else { return nil }

        var modifiedAt: Date?
        if let metaRes = runSecurityCommand(arguments: [
            "find-generic-password", "-s", keyringService, "-a", account
        ]), metaRes.exitCode == 0 {
            modifiedAt = parseKeychainAttributesModificationDate(metaRes.stdout)
        }

        let entry = (secret: secret, modifiedAt: modifiedAt)
        keyringCacheLock.lock()
        cachedLiveKeyringEntries[account] = (entry: entry, timestamp: Date())
        keyringCacheLock.unlock()
        return entry
    }

    static func writeKeyringRawSecret(
        _ encodedSecret: String,
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) throws {
        let clean = encodedSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        // zalando/go-keyring macOSXKeychain.Set enforces a 4096-byte command buffer for `/usr/bin/security -i`.
        guard !clean.isEmpty, clean.utf8.count <= 3800,
              !clean.contains("\"") && !clean.contains("\n") && !clean.contains("\r") else {
            throw AntigravitySwitchError.databaseWriteFailed("Encoded Keychain StoredToken exceeds safe go-keyring command size.")
        }

        if !isRealUserHomeDirectory(homeDirectory) {
            let path = testKeyringFilePath(homeDirectory: homeDirectory)
            let url = URL(fileURLWithPath: path)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try Data(clean.utf8).write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
            return
        }

        let command = "add-generic-password -U -s \"\(keyringService)\" -a \"\(keyringAccount)\" -w \"\(clean)\"\n"
        guard let result = runSecurityCommand(arguments: ["-i"], stdinString: command),
              result.exitCode == 0 else {
            throw AntigravitySwitchError.databaseWriteFailed("Could not update macOS Keychain item (\(keyringService)/\(keyringAccount)).")
        }

        keyringCacheLock.lock()
        cachedLiveKeyringEntries[keyringAccount] = (entry: (secret: clean, modifiedAt: Date()), timestamp: Date())
        keyringCacheLock.unlock()
    }

    // MARK: - Detection

    private struct StorageCandidate {
        let account: AntigravityDetectedAccount
        let accessToken: String
        let refreshToken: String
        let tier: Int
        let modifiedAt: Date
        let priority: Int
        let displayPath: String
        let sourcePath: String
        let expiryDate: Date?
        let idToken: String?
        let projectId: String?
        let userScope: String?
    }

    // Authoritative storage resolution shared across detection, IDE import, and default refresh extraction:
    //   - Tier 4 (Antigravity 2.40+ Selector-Matched Unified Keyring): gemini/antigravity-unified matching
    //     credential-user-scope beats all other stores regardless of timestamps or malformed legacy entries.
    //   - Tier 3 (Selector-Matched Legacy Keyring / Standalone): legacy gemini/antigravity or standalone file whose
    //     ID token matches credential-user-scope beats unbound records regardless of timestamps.
    //   - Tier 2 (Unbound CompositeTokenStorage): unbound Keyring or standalone token ranked by mtime then priority
    //     (fails closed when an active selector has conflicting unbound emails and no Tier 3/4 match).
    //   - Tier 1 (Legacy Antigravity 1.x): state.vscdb. Used only when Tier 2–4 has no authenticated StoredToken and no
    //     Antigravity 2.x credential-user-scope / unified Keyring migration evidence invalidates the SQLite row.
    private static func resolveActiveStorageCandidates(
        homeDirectory: String
    ) -> [StorageCandidate] {
        let preferredScope = readCredentialUserScope(homeDirectory: homeDirectory)
        guard var candidates = resolveKeyringCandidates(
            homeDirectory: homeDirectory,
            preferredScope: preferredScope
        ) else {
            return []
        }

        let standalonePath = standaloneTokenPath(homeDirectory: homeDirectory)
        if let standalone = detectAccountFromStandaloneFile(at: standalonePath, preferredUserScope: preferredScope) {
            let mtime = fileModificationDate(atPath: standalonePath) ?? .distantPast
            candidates.append(StorageCandidate(
                account: standalone.account,
                accessToken: standalone.accessToken,
                refreshToken: standalone.refreshToken,
                tier: standalone.isScopeMatched ? 3 : 2,
                modifiedAt: mtime,
                priority: 2,
                displayPath: "~/.gemini/jetski-standalone-oauth-token",
                sourcePath: standalonePath,
                expiryDate: standalone.expiryDate,
                idToken: standalone.idToken,
                projectId: standalone.projectId,
                userScope: preferredScope
            ))
        }

        let dbPath = primaryDBPath(homeDirectory: homeDirectory)
        let hasUnifiedMigrationEvidence = FileManager.default.fileExists(atPath: credentialUserScopePath(homeDirectory: homeDirectory))
            || readKeyringRawEntry(account: unifiedKeyringAccount, homeDirectory: homeDirectory) != nil
        if !hasUnifiedMigrationEvidence,
           FileManager.default.fileExists(atPath: dbPath),
           let detectedDB = detectAccountFromDB(at: dbPath) {
            let mtime = sqliteModificationDate(atPath: dbPath) ?? .distantPast
            candidates.append(StorageCandidate(
                account: detectedDB.account,
                accessToken: detectedDB.accessToken,
                refreshToken: detectedDB.refreshToken,
                tier: 1,
                modifiedAt: mtime,
                priority: 1,
                displayPath: "~/Library/Application Support/Antigravity/.../state.vscdb",
                sourcePath: dbPath,
                expiryDate: nil,
                idToken: nil,
                projectId: nil,
                userScope: preferredScope
            ))
        }

        let sorted = candidates.sorted { lhs, rhs in
            if lhs.tier != rhs.tier {
                return lhs.tier > rhs.tier
            }
            if lhs.modifiedAt != rhs.modifiedAt {
                return lhs.modifiedAt > rhs.modifiedAt
            }
            return lhs.priority > rhs.priority
        }
        if preferredScope != nil,
           let topTier = sorted.first?.tier,
           topTier < 3 {
            let distinctEmails = Set(sorted.compactMap { normalizeEmail($0.account.email) })
            if distinctEmails.count > 1 {
                return []
            }
        }
        return sorted
    }

    struct LiveActiveDetection: Equatable {
        let account: AntigravityDetectedAccount
        let projectId: String?
        let storageDisplayPath: String
        let isWorkspaceVerified: Bool

        init(
            account: AntigravityDetectedAccount,
            projectId: String?,
            storageDisplayPath: String,
            isWorkspaceVerified: Bool = true
        ) {
            self.account = account
            self.projectId = projectId
            self.storageDisplayPath = storageDisplayPath
            self.isWorkspaceVerified = isWorkspaceVerified
        }
    }

    /// Detects the active Antigravity IDE account, prioritizing the live running `language_server`
    /// loopback RPC session (Antigravity 2.40.0+ unified token storage) before falling back to
    /// Keychain / standalone / legacy SQLite storage.
    static func detectActiveAccountLive(
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
        probeLiveSession: (() async -> AntigravityProvider.LocalActiveSessionInfo?)? = nil
    ) async -> LiveActiveDetection? {
        let session: AntigravityProvider.LocalActiveSessionInfo?
        if let probeLiveSession {
            session = await probeLiveSession()
        } else {
            switch await AntigravityProvider(homeDirectory: homeDirectory)
                .probeLocalActiveSessionResult(allowCached: false, resolveSummaryProject: true) {
            case .session(let info):
                session = info
            case .conflict(let info):
                guard let info else {
                    return LiveActiveDetection(
                        account: AntigravityDetectedAccount(
                            email: nil,
                            name: nil,
                            hasAccessToken: false,
                            hasRefreshToken: false
                        ),
                        projectId: nil,
                        storageDisplayPath: "Antigravity IDE (Loopback RPC)",
                        isWorkspaceVerified: false
                    )
                }
                session = info
            case .unavailable:
                session = nil
            }
        }
        if let session {
            let email = session.email.trimmingCharacters(in: .whitespacesAndNewlines)
            if !email.isEmpty && email.contains("@") {
                let name = email.components(separatedBy: "@").first ?? email
                return LiveActiveDetection(
                    account: AntigravityDetectedAccount(
                        email: email,
                        name: name,
                        hasAccessToken: true,
                        hasRefreshToken: false
                    ),
                    projectId: session.projectId,
                    storageDisplayPath: "Antigravity IDE (Loopback RPC)",
                    isWorkspaceVerified: session.isWorkspaceVerified
                )
            }
            return LiveActiveDetection(
                account: AntigravityDetectedAccount(
                    email: nil,
                    name: nil,
                    hasAccessToken: false,
                    hasRefreshToken: false
                ),
                projectId: nil,
                storageDisplayPath: "Antigravity IDE (Loopback RPC)",
                isWorkspaceVerified: false
            )
        }
        guard let storage = resolveActiveStorageCandidates(homeDirectory: homeDirectory).first else {
            return nil
        }
        return LiveActiveDetection(
            account: storage.account,
            projectId: storage.projectId,
            storageDisplayPath: storage.displayPath,
            isWorkspaceVerified: AntigravityProvider.normalizedProjectId(storage.projectId) != nil
        )
    }

    static func detectActiveAccount(
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> AntigravityDetectedAccount? {
        resolveActiveStorageCandidates(homeDirectory: homeDirectory).first?.account
    }

    private static func fileModificationDate(atPath path: String) -> Date? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else {
            return nil
        }
        return attrs[.modificationDate] as? Date
    }

    private static func sqliteModificationDate(atPath dbPath: String) -> Date? {
        let mainDate = fileModificationDate(atPath: dbPath)
        let walDate = fileModificationDate(atPath: dbPath + "-wal")
        switch (mainDate, walDate) {
        case let (m?, w?): return max(m, w)
        case let (m?, nil): return m
        case let (nil, w?): return w
        case (nil, nil): return nil
        }
    }

    private struct ParsedStoredToken {
        let account: AntigravityDetectedAccount
        let accessToken: String
        let refreshToken: String
        let expiryDate: Date?
        let idToken: String?
        let projectId: String?
        let isScopeMatched: Bool
    }

    private static func jwtEmailClaim(from idToken: String?) -> String? {
        guard let raw = idToken?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        let segments = raw.split(separator: ".", omittingEmptySubsequences: false)
        guard segments.count >= 2 else { return nil }
        var b64 = String(segments[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = b64.count % 4
        if remainder > 0 {
            b64 += String(repeating: "=", count: 4 - remainder)
        }
        guard let payloadData = Data(base64Encoded: b64),
              let claims = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any],
              let email = (claims["email"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              email.contains("@") else {
            return nil
        }
        return email
    }

    private static func isUserScopeKey(_ key: String) -> Bool {
        guard key.hasPrefix("u"), key.count >= 9 else { return false }
        return key.dropFirst().allSatisfy { $0.isHexDigit }
    }

    private static func parseStoredTokenObject(
        _ json: [String: Any],
        preferredUserScope: String? = nil,
        hasExternalSelector: Bool? = nil,
        matchedScopeKey: Bool = false,
        depth: Int = 0
    ) -> ParsedStoredToken? {
        guard depth <= 2 else { return nil }
        let selectorActive = hasExternalSelector ?? (preferredUserScope != nil)

        // Reject mixed ambiguous shapes (scoped map + flat token/identity fields, or multiple scoped containers).
        let hasFlatFields = json["token"] != nil
            || json["access_token"] != nil
            || json["refresh_token"] != nil
            || json["id_token"] != nil
            || json["id_token_email"] != nil
        let scopedContainers = ["scopes", "users", "accounts"].compactMap { key -> [String: Any]? in
            guard let map = json[key] as? [String: Any], !map.isEmpty else { return nil }
            return map
        }
        let scopeKeys = json.keys.filter { isUserScopeKey($0) }
        let hasScopedMap = !scopedContainers.isEmpty || !scopeKeys.isEmpty
        if hasScopedMap && hasFlatFields {
            return nil
        }
        if scopedContainers.count > 1 || (!scopedContainers.isEmpty && !scopeKeys.isEmpty) {
            return nil
        }

        // Support Antigravity 2.40+ unified Keychain envelopes keyed by user scope (`u<sha256[:16]>`).
        if let scopedMap = scopedContainers.first {
            if let preferred = preferredUserScope {
                guard let match = scopedMap[preferred] as? [String: Any] else {
                    return nil
                }
                return parseStoredTokenObject(
                    match,
                    preferredUserScope: preferred,
                    hasExternalSelector: selectorActive,
                    matchedScopeKey: true,
                    depth: depth + 1
                )
            }
            if scopedMap.count == 1,
               let (onlyKey, onlyValue) = scopedMap.first,
               let only = onlyValue as? [String: Any] {
                return parseStoredTokenObject(
                    only,
                    preferredUserScope: isUserScopeKey(onlyKey) ? onlyKey : nil,
                    hasExternalSelector: false,
                    matchedScopeKey: false,
                    depth: depth + 1
                )
            }
            return nil
        }

        if !scopeKeys.isEmpty {
            let scopeEntries = json.filter { isUserScopeKey($0.key) && ($0.value is [String: Any]) }
            guard scopeEntries.count == scopeKeys.count else {
                return nil
            }
            if let preferred = preferredUserScope {
                guard let match = scopeEntries[preferred] as? [String: Any] else {
                    return nil
                }
                return parseStoredTokenObject(
                    match,
                    preferredUserScope: preferred,
                    hasExternalSelector: selectorActive,
                    matchedScopeKey: true,
                    depth: depth + 1
                )
            }
            if scopeEntries.count == 1,
               let (onlyKey, onlyValue) = scopeEntries.first,
               let only = onlyValue as? [String: Any] {
                return parseStoredTokenObject(
                    only,
                    preferredUserScope: onlyKey,
                    hasExternalSelector: false,
                    matchedScopeKey: false,
                    depth: depth + 1
                )
            }
            return nil
        }

        func nonEmptyTrimmed(_ raw: Any?) -> String? {
            guard let trimmed = (raw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty else {
                return nil
            }
            return trimmed
        }

        let nestedToken = json["token"] as? [String: Any]
        let token = nestedToken ?? json
        let access = nonEmptyTrimmed(token["access_token"]) ?? nonEmptyTrimmed(json["access_token"]) ?? ""
        let refresh = nonEmptyTrimmed(token["refresh_token"]) ?? nonEmptyTrimmed(json["refresh_token"]) ?? ""
        let hasAccess = !access.isEmpty
        let hasRefresh = !refresh.isEmpty
        guard hasAccess || hasRefresh else {
            return nil
        }

        // Collect all non-empty outer/nested ID tokens so blank outer fields cannot mask nested tokens
        // and two conflicting subjects cannot coexist in the same record.
        let availableIdTokens = [
            nonEmptyTrimmed(json["id_token"]),
            nestedToken.flatMap { nonEmptyTrimmed($0["id_token"]) }
        ].compactMap { $0 }
        let derivedScopes = availableIdTokens.compactMap { computeUserScope(fromIDToken: $0) }
        if let firstScope = derivedScopes.first,
           derivedScopes.contains(where: { $0.caseInsensitiveCompare(firstScope) != .orderedSame }) {
            return nil
        }
        let derivedScope = derivedScopes.first
        if let preferred = preferredUserScope,
           let derivedScope,
           derivedScope.caseInsensitiveCompare(preferred) != .orderedSame {
            return nil
        }
        let isScopeMatched = selectorActive && (
            matchedScopeKey
                || (preferredUserScope.flatMap { preferred in
                    derivedScope?.caseInsensitiveCompare(preferred) == .orderedSame
                } ?? false)
        )

        // Trim and skip empty email fields before selecting, then verify all nonblank aliases and JWT emails agree.
        let emailCandidates = [
            nonEmptyTrimmed(json["id_token_email"]),
            nonEmptyTrimmed(json["email"]),
            nestedToken.flatMap { nonEmptyTrimmed($0["id_token_email"]) },
            nestedToken.flatMap { nonEmptyTrimmed($0["email"]) },
            nonEmptyTrimmed((json["user_info"] as? [String: Any])?["email"]),
            nonEmptyTrimmed((json["account"] as? [String: Any])?["email"]),
            nonEmptyTrimmed((json["user"] as? [String: Any])?["email"])
        ].compactMap { $0 }.filter { $0.contains("@") }
        let tokenEmails = availableIdTokens.compactMap { jwtEmailClaim(from: $0) }
        let allEmails = emailCandidates + tokenEmails

        // Identity must be bound directly to the StoredToken payload itself;
        // never substitute agy.onboarding.lastLoginUsername from app_storage.json.
        guard let email = allEmails.first,
              let normalizedSelectedEmail = normalizeEmail(email) else {
            return nil
        }
        let normalizedEmails = allEmails.compactMap { normalizeEmail($0) }
        if normalizedEmails.contains(where: { $0 != normalizedSelectedEmail }) {
            return nil
        }

        let expiryStr = nonEmptyTrimmed(token["expiry"]) ?? nonEmptyTrimmed(token["expired"])
        let expiryDate = expiryStr.flatMap { parseISO8601($0) }
        let outerProject = nonEmptyTrimmed(json["project_id"])
        let nestedProject = nestedToken.flatMap { nonEmptyTrimmed($0["project_id"]) }
        let outerConcreteProject = normalizedConcreteProjectId(outerProject)
        let nestedConcreteProject = normalizedConcreteProjectId(nestedProject)
        if let outerConcreteProject,
           let nestedConcreteProject,
           outerConcreteProject != nestedConcreteProject {
            return nil
        }
        let rawProjectId: String?
        if outerConcreteProject != nil {
            rawProjectId = outerProject
        } else if nestedConcreteProject != nil {
            rawProjectId = nestedProject
        } else {
            rawProjectId = [outerProject, nestedProject].compactMap { $0 }.first { !$0.contains("@") }
        }
        let rawIdToken = availableIdTokens.first(where: { computeUserScope(fromIDToken: $0) != nil }) ?? availableIdTokens.first
        let name = email.components(separatedBy: "@").first ?? email
        let detected = AntigravityDetectedAccount(
            email: email,
            name: name,
            hasAccessToken: hasAccess,
            hasRefreshToken: hasRefresh
        )
        return ParsedStoredToken(
            account: detected,
            accessToken: access,
            refreshToken: refresh,
            expiryDate: expiryDate,
            idToken: rawIdToken,
            projectId: rawProjectId,
            isScopeMatched: isScopeMatched
        )
    }

    private static func parseStoredTokenJSON(_ data: Data, preferredUserScope: String? = nil) -> ParsedStoredToken? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return parseStoredTokenObject(json, preferredUserScope: preferredUserScope)
    }

    private static func resolveKeyringCandidates(
        homeDirectory: String,
        preferredScope: String?
    ) -> [StorageCandidate]? {
        var candidates: [StorageCandidate] = []
        if let unifiedEntry = readKeyringRawEntry(account: unifiedKeyringAccount, homeDirectory: homeDirectory) {
            guard let jsonData = decodeKeyringSecret(unifiedEntry.secret),
                  let parsed = parseStoredTokenJSON(jsonData, preferredUserScope: preferredScope) else {
                return nil
            }
            let effectiveDate = unifiedEntry.modifiedAt ?? parsed.expiryDate?.addingTimeInterval(-3600)
            let unifiedCandidate = StorageCandidate(
                account: parsed.account,
                accessToken: parsed.accessToken,
                refreshToken: parsed.refreshToken,
                tier: parsed.isScopeMatched ? 4 : 2,
                modifiedAt: effectiveDate ?? .distantPast,
                priority: 4,
                displayPath: "Keychain (gemini/antigravity-unified)",
                sourcePath: "Keychain (gemini/antigravity-unified)",
                expiryDate: parsed.expiryDate,
                idToken: parsed.idToken,
                projectId: parsed.projectId,
                userScope: preferredScope
            )
            // Fast path: matched unified record always wins and cannot be vetoed by malformed legacy Keychain.
            if parsed.isScopeMatched {
                return [unifiedCandidate]
            }
            candidates.append(unifiedCandidate)
        }
        guard let legacyEntry = readKeyringRawEntry(account: keyringAccount, homeDirectory: homeDirectory) else {
            return candidates
        }
        guard let jsonData = decodeKeyringSecret(legacyEntry.secret),
              let parsed = parseStoredTokenJSON(jsonData, preferredUserScope: preferredScope) else {
            return preferredScope != nil ? nil : candidates
        }
        let effectiveDate = legacyEntry.modifiedAt ?? parsed.expiryDate?.addingTimeInterval(-3600)
        candidates.append(StorageCandidate(
            account: parsed.account,
            accessToken: parsed.accessToken,
            refreshToken: parsed.refreshToken,
            tier: parsed.isScopeMatched ? 3 : 2,
            modifiedAt: effectiveDate ?? .distantPast,
            priority: 3,
            displayPath: "Keychain (gemini/antigravity)",
            sourcePath: "Keychain (gemini/antigravity)",
            expiryDate: parsed.expiryDate,
            idToken: parsed.idToken,
            projectId: parsed.projectId,
            userScope: preferredScope
        ))
        return candidates
    }

    private static func detectAccountFromStandaloneFile(
        at path: String,
        preferredUserScope: String? = nil
    ) -> ParsedStoredToken? {
        guard let data = FileManager.default.contents(atPath: path) else {
            return nil
        }
        return parseStoredTokenJSON(data, preferredUserScope: preferredUserScope)
    }

    static func extractRefreshToken(
        forEmail expectedEmail: String? = nil,
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> String? {
        let targetEmail: String
        if let expectedEmail {
            guard let clean = normalizeEmail(expectedEmail) else { return nil }
            targetEmail = clean
        } else {
            // Use the exact same active storage resolution policy as detectActiveAccount & discoverIDECandidatePayload.
            guard let active = resolveActiveStorageCandidates(homeDirectory: homeDirectory).first else {
                return nil
            }
            if !active.refreshToken.isEmpty {
                return active.refreshToken
            }
            guard let activeEmail = normalizeEmail(active.account.email) else {
                return nil
            }
            targetEmail = activeEmail
        }

        let fm = FileManager.default

        let preferredScope = readCredentialUserScope(homeDirectory: homeDirectory)
        for accountName in [unifiedKeyringAccount, keyringAccount] {
            if let keyringEntry = readKeyringRawEntry(account: accountName, homeDirectory: homeDirectory),
               let keyringData = decodeKeyringSecret(keyringEntry.secret),
               let parsedKeyring = parseStoredTokenJSON(keyringData, preferredUserScope: preferredScope),
               !parsedKeyring.refreshToken.isEmpty,
               normalizeEmail(parsedKeyring.account.email) == targetEmail {
                return parsedKeyring.refreshToken
            }
        }

        for dbPath in candidateDBPaths(homeDirectory: homeDirectory) where fm.fileExists(atPath: dbPath) {
            if let token = extractRefreshTokenFromDB(at: dbPath, expectedEmail: targetEmail) {
                return token
            }
        }

        if let snapshot = loadAccountSnapshot(forEmail: targetEmail, homeDirectory: homeDirectory) {
            if let storedTokenRefresh = snapshot[snapshotStoredTokenRefreshKey]?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !storedTokenRefresh.isEmpty {
                return storedTokenRefresh
            }
            for key in ["antigravityUnifiedStateSync.oauthToken", "jetskiStateSync.agentManagerInitState"] {
                if let b64 = snapshot[key],
                   let token = extractRefreshTokenFromBase64Protobuf(b64) {
                    return token
                }
            }
        }

        let standaloneCandidates = [
            "\(homeDirectory)/.gemini/jetski-standalone-oauth-token",
            "\(homeDirectory)/.gemini/antigravity-cli/antigravity-oauth-token"
        ]
        for path in standaloneCandidates {
            if let data = fm.contents(atPath: path),
               let parsed = parseStoredTokenJSON(data),
               !parsed.refreshToken.isEmpty,
               normalizeEmail(parsed.account.email) == targetEmail {
                return parsed.refreshToken
            }
        }
        return nil
    }

    static func discoverIDECandidatePayload(
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> AntigravityIDECandidatePayload? {
        guard let active = resolveActiveStorageCandidates(homeDirectory: homeDirectory).first,
              !active.accessToken.isEmpty else {
            return nil
        }

        let email = active.account.email
        let refreshToken: String?
        if !active.refreshToken.isEmpty {
            refreshToken = active.refreshToken
        } else if let email {
            refreshToken = extractRefreshToken(forEmail: email, homeDirectory: homeDirectory)
        } else {
            refreshToken = nil
        }

        return AntigravityIDECandidatePayload(
            email: email,
            name: active.account.name,
            accessToken: active.accessToken,
            refreshToken: refreshToken,
            databasePath: active.sourcePath,
            expiryDate: active.expiryDate,
            idToken: active.idToken,
            projectId: active.projectId,
            userScope: active.userScope
        )
    }

    private static func normalizedConcreteProjectId(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              !trimmed.contains("@") else {
            return nil
        }
        let lower = trimmed.lowercased()
        if lower == "unknown" || lower == "aicode-consumers" {
            return nil
        }
        return lower
    }

    private static func normalizeEmail(_ email: String?) -> String? {
        guard let trimmed = email?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func readAuthStatusJSON(db: OpaquePointer?) -> [String: Any]? {
        guard let rawStatus = queryItemValue(db: db, key: "antigravityAuthStatus"),
              let data = rawStatus.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return json
    }

    private static func readEmailFromOpenDB(_ db: OpaquePointer?) -> String? {
        readAuthStatusJSON(db: db)?["email"] as? String
    }

    private static func detectAccountFromDB(
        at dbPath: String
    ) -> (account: AntigravityDetectedAccount, accessToken: String, refreshToken: String)? {
        guard let db = openSQLite(at: dbPath, readonly: true) else { return nil }
        defer { sqlite3_close(db) }

        var email: String?
        var name: String?
        var accessToken = ""

        if let json = readAuthStatusJSON(db: db) {
            email = (json["email"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            name = (json["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let apiKey = (json["apiKey"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !apiKey.isEmpty {
                accessToken = apiKey
            }
        }

        let refreshToken = extractRefreshTokenFromOpenDB(db) ?? ""
        let hasAccess = !accessToken.isEmpty
        let hasRefresh = !refreshToken.isEmpty
        guard hasAccess || hasRefresh else {
            return nil
        }
        let detected = AntigravityDetectedAccount(
            email: email?.isEmpty == false ? email : nil,
            name: name?.isEmpty == false ? name : nil,
            hasAccessToken: hasAccess,
            hasRefreshToken: hasRefresh
        )
        return (detected, accessToken, refreshToken)
    }

    static func extractRefreshTokenFromDB(at dbPath: String, expectedEmail: String? = nil) -> String? {
        guard let db = openSQLite(at: dbPath, readonly: true) else { return nil }
        defer { sqlite3_close(db) }
        if let expectedEmail {
            guard let required = normalizeEmail(expectedEmail),
                  normalizeEmail(readEmailFromOpenDB(db)) == required else {
                return nil
            }
        }
        return extractRefreshTokenFromOpenDB(db)
    }

    private static func extractRefreshTokenFromOpenDB(_ db: OpaquePointer?) -> String? {
        for key in ["antigravityUnifiedStateSync.oauthToken", "jetskiStateSync.agentManagerInitState"] {
            if let b64 = queryItemValue(db: db, key: key),
               let token = extractRefreshTokenFromBase64Protobuf(b64) {
                return token
            }
        }
        return nil
    }

    static func extractRefreshTokenFromBase64Protobuf(_ b64String: String) -> String? {
        guard let outerDecoded = Data(base64Encoded: b64String) else {
            return nil
        }

        // 1. Structured Protobuf extraction (jetskiStateSync Field 6 -> OAuthTokenInfo Field 3)
        if let oauthInfo = ProtobufCodec.extractFirstBytesField(outerDecoded, fieldNumber: 6),
           let token = ProtobufCodec.extractFirstStringField(oauthInfo, fieldNumber: 3)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !token.isEmpty {
            return token
        }

        // 2. Structured Protobuf extraction (antigravityUnifiedStateSync.oauthToken sentinel -> OAuthTokenInfo Field 3)
        if let oauthInfo = ProtobufCodec.extractUnifiedTopicPayload(outerDecoded, targetKey: "oauthTokenInfoSentinelKey"),
           let token = ProtobufCodec.extractFirstStringField(oauthInfo, fieldNumber: 3)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !token.isEmpty {
            return token
        }

        // 3. Fallback regex scan for raw 1// refresh token patterns
        guard let outerText = String(data: outerDecoded, encoding: .isoLatin1),
              let refreshTokenPattern = try? NSRegularExpression(pattern: #"1//[A-Za-z0-9_-]+"#) else {
            return nil
        }

        if let match = refreshTokenPattern.firstMatch(in: outerText, range: NSRange(outerText.startIndex..., in: outerText)),
           let range = Range(match.range, in: outerText) {
            return String(outerText[range])
        }

        guard let innerB64Pattern = try? NSRegularExpression(pattern: #"[A-Za-z0-9+/_-]{40,}"#) else { return nil }
        let innerMatches = innerB64Pattern.matches(in: outerText, range: NSRange(outerText.startIndex..., in: outerText))
        for innerMatch in innerMatches {
            guard let matchRange = Range(innerMatch.range, in: outerText) else { continue }
            let segment = String(outerText[matchRange])
                .replacingOccurrences(of: "-", with: "+")
                .replacingOccurrences(of: "_", with: "/")
            let padded = segment + String(repeating: "=", count: (4 - segment.count % 4) % 4)
            guard let innerData = Data(base64Encoded: padded),
                  let innerText = String(data: innerData, encoding: .isoLatin1) else {
                continue
            }
            if let match = refreshTokenPattern.firstMatch(in: innerText, range: NSRange(innerText.startIndex..., in: innerText)),
               let range = Range(match.range, in: innerText) {
                return String(innerText[range])
            }
        }
        return nil
    }

    // MARK: - Switching

    struct ParsedCredential {
        let accessToken: String
        let refreshToken: String
        let email: String
        let name: String
        let expirySeconds: Int64
        let idToken: String?
        let projectId: String?
    }

    static func parseCredentialFile(
        at url: URL,
        fallbackEmail: String?,
        fallbackName: String?
    ) throws -> ParsedCredential {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw AntigravitySwitchError.authFileNotFound(url.path)
        }
        let data = try Data(contentsOf: url)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AntigravitySwitchError.invalidAuthFile("Root JSON is not an object")
        }

        let tokenDict = (root["token"] as? [String: Any]) ?? (root["tokens"] as? [String: Any]) ?? root
        let accessToken = ((tokenDict["access_token"] as? String) ?? (root["access_token"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let refreshToken = ((tokenDict["refresh_token"] as? String) ?? (root["refresh_token"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !accessToken.isEmpty else {
            throw AntigravitySwitchError.missingAccessToken
        }

        let rawEmail = ((root["email"] as? String)
            ?? (root["id_token_email"] as? String)
            ?? (tokenDict["email"] as? String)
            ?? fallbackEmail
            ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let email = rawEmail.isEmpty ? "antigravity-user@google.com" : rawEmail
        let rawName = ((root["name"] as? String) ?? fallbackName ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let defaultName = email.components(separatedBy: "@").first ?? email
        let name = (rawName.isEmpty || rawName == email) ? defaultName : rawName

        let defaultExpiry = Int64(Date().addingTimeInterval(3600).timeIntervalSince1970)
        var expirySeconds = defaultExpiry

        if let expiredStr = (tokenDict["expired"] as? String) ?? (tokenDict["expiry"] as? String) ?? (root["expired"] as? String),
           let parsedDate = parseISO8601(expiredStr) {
            let ts = Int64(parsedDate.timeIntervalSince1970)
            // Ignore synthetic 2000-01-01 placeholder timestamps
            if ts > 1_000_000_000 {
                expirySeconds = ts
            }
        } else if let expiryDateVal = int64Value(tokenDict["expiry_date"]) ?? int64Value(root["expiry_date"]),
                  expiryDateVal > 1_000_000_000 {
            expirySeconds = expiryDateVal > 10_000_000_000 ? (expiryDateVal / 1000) : expiryDateVal
        } else if let timestampMs = int64Value(root["timestamp"]),
                  let expiresIn = int64Value(root["expires_in"]) {
            expirySeconds = (timestampMs / 1000) + expiresIn
        }

        if expirySeconds <= Int64(Date().timeIntervalSince1970) && refreshToken.isEmpty {
            expirySeconds = defaultExpiry
        }

        let idToken = ((tokenDict["id_token"] as? String) ?? (root["id_token"] as? String))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let projectId = ((root["project_id"] as? String) ?? (tokenDict["project_id"] as? String))?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        return ParsedCredential(
            accessToken: accessToken,
            refreshToken: refreshToken,
            email: email,
            name: name,
            expirySeconds: expirySeconds,
            idToken: idToken?.isEmpty == false ? idToken : nil,
            projectId: projectId?.isEmpty == false ? projectId : nil
        )
    }

    private static let switchMutationLock = NSRecursiveLock()

    @discardableResult
    static func switchAccount(
        authFileURL: URL,
        fallbackEmail: String? = nil,
        fallbackName: String? = nil,
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
        managedAuthPaths: [String] = []
    ) throws -> AntigravitySwitchedIdentity {
        switchMutationLock.lock()
        defer { switchMutationLock.unlock() }

        var parsed = try parseCredentialFile(at: authFileURL, fallbackEmail: fallbackEmail, fallbackName: fallbackName)

        let existingDBPaths = candidateDBPaths(homeDirectory: homeDirectory).filter {
            FileManager.default.fileExists(atPath: $0)
        }
        let appStorage = appStoragePath(homeDirectory: homeDirectory)
        let hasAppStorage = FileManager.default.fileExists(atPath: appStorage)
        let standalonePath = standaloneTokenPath(homeDirectory: homeDirectory)
        let hasStandaloneToken = FileManager.default.fileExists(atPath: standalonePath)
        let existingKeyringEntry = readKeyringRawEntry(homeDirectory: homeDirectory)
        let hasKeyringToken = existingKeyringEntry != nil

        guard !existingDBPaths.isEmpty || hasAppStorage || hasStandaloneToken || hasKeyringToken else {
            throw AntigravitySwitchError.databaseNotFound(primaryDBPath(homeDirectory: homeDirectory))
        }

        // Capture the outgoing IDE rotation before replacing any live store.
        if let existingKeyringEntry {
            try flushLiveKeyringToManagedCopies(
                secret: existingKeyringEntry.secret,
                managedAuthPaths: managedAuthPaths,
                homeDirectory: homeDirectory
            )
            parsed = try parseCredentialFile(at: authFileURL, fallbackEmail: fallbackEmail, fallbackName: fallbackName)
        }

        // If the stored auth file came from IDE import without a refresh_token, try recovering
        // the refresh_token from a verified same-email current DB, Keyring, snapshot, or standalone file.
        var recoveredRefreshToken: String?
        if parsed.refreshToken.isEmpty {
            if let recovered = extractRefreshToken(forEmail: parsed.email, homeDirectory: homeDirectory) {
                parsed = ParsedCredential(
                    accessToken: parsed.accessToken,
                    refreshToken: recovered,
                    email: parsed.email,
                    name: parsed.name,
                    expirySeconds: parsed.expirySeconds,
                    idToken: parsed.idToken,
                    projectId: parsed.projectId
                )
                recoveredRefreshToken = recovered
            }
        }

        guard !parsed.refreshToken.isEmpty else {
            throw AntigravitySwitchError.missingRefreshToken
        }

        let writerID = generateWriterID()
        let requiresKeyringUpdate = hasAppStorage || hasKeyringToken

        // Preflight Keyring StoredToken encoding and size limit BEFORE mutating any database, snapshot, or file,
        // so oversized or invalid tokens fail atomically without leaving side effects or divergent stores.
        let preflightKeyringSecret: String?
        if requiresKeyringUpdate {
            preflightKeyringSecret = try encodeValidatedKeyringStoredToken(
                credential: parsed,
                writerID: writerID
            )
        } else {
            preflightKeyringSecret = nil
        }

        // Snapshot all existing databases and StoredToken stores right before writing,
        // so activating a refreshless credential for the currently active account preserves its live refresh token.
        for dbPath in existingDBPaths {
            if let db = openSQLite(at: dbPath, readonly: true) {
                saveCurrentAccountSnapshot(db: db, homeDirectory: homeDirectory)
                sqlite3_close(db)
            }
        }
        if let existingKeyringEntry,
           let keyringData = decodeKeyringSecret(existingKeyringEntry.secret) {
            saveCurrentStoredTokenSnapshot(from: keyringData, homeDirectory: homeDirectory)
        }
        if let standaloneData = FileManager.default.contents(atPath: standalonePath) {
            saveCurrentStoredTokenSnapshot(from: standaloneData, homeDirectory: homeDirectory)
        }

        var fileBackups: [(path: String, data: Data?)] = []
        var candidateRollbackPaths: [String] = [
            "\(homeDirectory)/.gemini/jetski-standalone-oauth-token",
            "\(homeDirectory)/.gemini/antigravity-cli/antigravity-oauth-token",
            credentialUserScopePath(homeDirectory: homeDirectory)
        ]
        for dbPath in existingDBPaths {
            candidateRollbackPaths.append(dbPath)
            candidateRollbackPaths.append("\(dbPath)-wal")
            candidateRollbackPaths.append("\(dbPath)-shm")
            candidateRollbackPaths.append("\(dbPath).backup")
            candidateRollbackPaths.append("\(dbPath).backup-wal")
            candidateRollbackPaths.append("\(dbPath).backup-shm")
        }
        for path in candidateRollbackPaths {
            if FileManager.default.fileExists(atPath: path) {
                fileBackups.append((path: path, data: FileManager.default.contents(atPath: path)))
            } else {
                fileBackups.append((path: path, data: nil))
            }
        }
        let previousKeyringSecret = existingKeyringEntry?.secret
        let testKeyringPath = testKeyringFilePath(homeDirectory: homeDirectory)
        let hadTestKeyringFile = !isRealUserHomeDirectory(homeDirectory)
            && FileManager.default.fileExists(atPath: testKeyringPath)

        var updatedAnyAuthStore = false

        do {
            // 1. Update legacy SQLite databases first if present.
            for dbPath in existingDBPaths {
                try injectCredentialIntoDatabase(
                    at: dbPath,
                    credential: parsed,
                    homeDirectory: homeDirectory,
                    saveSnapshotBeforeWrite: false
                )
                updatedAnyAuthStore = true
                let backupDBPath = dbPath + ".backup"
                if FileManager.default.fileExists(atPath: backupDBPath) {
                    try injectCredentialIntoDatabase(
                        at: backupDBPath,
                        credential: parsed,
                        homeDirectory: homeDirectory,
                        saveSnapshotBeforeWrite: false
                    )
                }
            }

            // 2. Sync standalone/CLI fallback files if present on disk; surface write errors if present.
            if try syncStandaloneFallbackFiles(credential: parsed, writerID: writerID, homeDirectory: homeDirectory) {
                updatedAnyAuthStore = true
            }

            // 3. Sync Antigravity 2.0 credential-user-scope (u<sha256(sub)[:16]>) or clear stale scope when sub is absent.
            try syncCredentialUserScopeFile(idToken: parsed.idToken, homeDirectory: homeDirectory)

            // 4. Commit authoritative Antigravity 2.0 KeyringTokenStorage last so a SQLite/fallback failure
            // never leaves Keyring holding the new account while local stores fail.
            if let preflightKeyringSecret {
                try writeKeyringRawSecret(preflightKeyringSecret, homeDirectory: homeDirectory)
                updatedAnyAuthStore = true
            }

            guard updatedAnyAuthStore else {
                throw AntigravitySwitchError.databaseWriteFailed("No Antigravity credential store could be updated.")
            }
        } catch {
            for backup in fileBackups {
                if let data = backup.data {
                    try? data.write(to: URL(fileURLWithPath: backup.path), options: .atomic)
                } else if FileManager.default.fileExists(atPath: backup.path) {
                    try? FileManager.default.removeItem(atPath: backup.path)
                }
            }
            if let previousKeyringSecret {
                try? writeKeyringRawSecret(previousKeyringSecret, homeDirectory: homeDirectory)
            } else if !isRealUserHomeDirectory(homeDirectory) && !hadTestKeyringFile {
                try? FileManager.default.removeItem(atPath: testKeyringPath)
            }
            throw error
        }

        if let recoveredRefreshToken {
            backfillRefreshTokenInAuthFile(at: authFileURL, refreshToken: recoveredRefreshToken)
        }

        // 4. Sync Antigravity 2.0 Hub onboarding username hint in app_storage.json last.
        syncAppStorageFile(email: parsed.email, homeDirectory: homeDirectory)

        return AntigravitySwitchedIdentity(
            email: parsed.email,
            name: parsed.name,
            sourceFilePath: authFileURL.path
        )
    }

    static func flushLiveKeyringToManagedCopies(
        secret: String,
        managedAuthPaths: [String],
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) throws {
        guard let liveData = decodeKeyringSecret(secret),
              let live = parseStoredTokenJSON(liveData),
              let liveEmail = normalizeEmail(live.account.email),
              !live.accessToken.isEmpty else { return }
        let sharedPaths = Set([
            standaloneTokenPath(homeDirectory: homeDirectory),
            "\(homeDirectory)/.gemini/antigravity-cli/antigravity-oauth-token"
        ].map { URL(fileURLWithPath: $0).standardizedFileURL.path })
        for path in Set(managedAuthPaths.map { NSString(string: $0).expandingTildeInPath }) {
            let url = URL(fileURLWithPath: path).standardizedFileURL
            guard !sharedPaths.contains(url.path),
                  let original = FileManager.default.contents(atPath: url.path),
                  var root = (try? JSONSerialization.jsonObject(with: original)) as? [String: Any],
                  let managed = try? parseCredentialFile(at: url, fallbackEmail: nil, fallbackName: nil),
                  normalizeEmail(managed.email) == liveEmail else { continue }
            let recoveredRefresh = managed.refreshToken.isEmpty && !live.refreshToken.isEmpty
            let newerAccess = live.expiryDate.map { Int64($0.timeIntervalSince1970) > managed.expirySeconds } ?? false
            guard recoveredRefresh || newerAccess else { continue }
            let nestedKey = root["token"] is [String: Any] ? "token" : root["tokens"] is [String: Any] ? "tokens" : nil
            var token = nestedKey.flatMap { root[$0] as? [String: Any] } ?? root
            if newerAccess {
                token["access_token"] = live.accessToken
                if let expiry = live.expiryDate {
                    let iso = ISO8601DateFormatter().string(from: expiry)
                    token["expiry"] = iso
                    token["expired"] = iso
                    token["expiry_date"] = Int64(expiry.timeIntervalSince1970 * 1000)
                }
            }
            if !live.refreshToken.isEmpty { token["refresh_token"] = live.refreshToken }
            if let nestedKey { root[nestedKey] = token } else { root = token }
            if let idToken = live.idToken, !idToken.isEmpty { root["id_token"] = idToken }
            let updated = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
            // Do not overwrite a provider refresh that raced our read.
            guard FileManager.default.contents(atPath: url.path) == original else {
                throw AntigravitySwitchError.databaseWriteFailed("Managed Antigravity credentials changed during outgoing token backfill. Retry the switch.")
            }
            try updated.write(to: url, options: .atomic)
        }
    }

    private static func backfillRefreshTokenInAuthFile(at url: URL, refreshToken: String) {
        guard !refreshToken.isEmpty,
              let data = try? Data(contentsOf: url),
              var root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return
        }
        if var tokenDict = root["token"] as? [String: Any] {
            tokenDict["refresh_token"] = refreshToken
            root["token"] = tokenDict
        } else if var tokensDict = root["tokens"] as? [String: Any] {
            tokensDict["refresh_token"] = refreshToken
            root["tokens"] = tokensDict
        } else {
            root["refresh_token"] = refreshToken
        }
        guard let encoded = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys]) else {
            return
        }
        try? encoded.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private static func injectCredentialIntoDatabase(
        at dbPath: String,
        credential: ParsedCredential,
        homeDirectory: String,
        saveSnapshotBeforeWrite: Bool = true
    ) throws {
        guard let db = openSQLite(at: dbPath, readonly: false) else {
            throw AntigravitySwitchError.databaseOpenFailed(dbPath)
        }
        defer { sqlite3_close(db) }

        sqlite3_busy_timeout(db, 2000)

        if saveSnapshotBeforeWrite {
            saveCurrentAccountSnapshot(db: db, homeDirectory: homeDirectory)
        }

        let targetSnapshot = loadAccountSnapshot(forEmail: credential.email, homeDirectory: homeDirectory)

        // 1. Build updated antigravityAuthStatus JSON
        let existingAuthStatusRaw = targetSnapshot?["antigravityAuthStatus"]
            ?? queryItemValue(db: db, key: "antigravityAuthStatus")
        var authStatusDict: [String: Any] = [:]
        if let existingAuthStatusRaw,
           let data = existingAuthStatusRaw.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            authStatusDict = json
        }

        let existingUserStatusB64 = authStatusDict["userStatusProtoBinaryBase64"] as? String
        let updatedUserStatusBytes = ProtobufCodec.updateUserStatusPayload(
            existingBase64: existingUserStatusB64,
            name: credential.name,
            email: credential.email
        )
        authStatusDict["name"] = credential.name
        authStatusDict["email"] = credential.email
        authStatusDict["apiKey"] = credential.accessToken
        authStatusDict["userStatusProtoBinaryBase64"] = updatedUserStatusBytes.base64EncodedString()

        let authStatusData = try JSONSerialization.data(withJSONObject: authStatusDict, options: [.sortedKeys])
        guard let authStatusJSON = String(data: authStatusData, encoding: .utf8) else {
            throw AntigravitySwitchError.databaseWriteFailed("Could not encode antigravityAuthStatus JSON")
        }

        // 2. Build updated jetskiStateSync.agentManagerInitState (Field 6 OAuthTokenInfo + preserved fields)
        let existingJetskiB64 = targetSnapshot?["jetskiStateSync.agentManagerInitState"]
            ?? queryItemValue(db: db, key: "jetskiStateSync.agentManagerInitState")
        let updatedJetskiB64 = ProtobufCodec.updateJetskiAgentManagerState(
            existingBase64: existingJetskiB64,
            accessToken: credential.accessToken,
            refreshToken: credential.refreshToken,
            expirySeconds: credential.expirySeconds
        )

        // 3. Build updated antigravityUnifiedStateSync.oauthToken & userStatus
        let existingUnifiedOAuthB64 = targetSnapshot?["antigravityUnifiedStateSync.oauthToken"]
            ?? queryItemValue(db: db, key: "antigravityUnifiedStateSync.oauthToken")
        let updatedUnifiedOAuthB64 = ProtobufCodec.updateUnifiedOAuthTokenTopic(
            existingBase64: existingUnifiedOAuthB64,
            accessToken: credential.accessToken,
            refreshToken: credential.refreshToken,
            expirySeconds: credential.expirySeconds,
            idToken: credential.idToken
        )
        let updatedUnifiedUserStatusB64 = ProtobufCodec.createUnifiedStateEntry(
            sentinelKey: "userStatusSentinelKey",
            payload: updatedUserStatusBytes
        )

        // Execute atomic transaction in SQLite
        guard sqlite3_exec(db, "BEGIN IMMEDIATE TRANSACTION;", nil, nil, nil) == SQLITE_OK else {
            let msg = String(cString: sqlite3_errmsg(db))
            throw AntigravitySwitchError.databaseWriteFailed(msg)
        }

        do {
            try upsertItemValue(db: db, key: "antigravityAuthStatus", value: authStatusJSON)
            try upsertItemValue(db: db, key: "jetskiStateSync.agentManagerInitState", value: updatedJetskiB64)
            try upsertItemValue(db: db, key: "antigravityUnifiedStateSync.oauthToken", value: updatedUnifiedOAuthB64)
            try upsertItemValue(db: db, key: "antigravityUnifiedStateSync.userStatus", value: updatedUnifiedUserStatusB64)
            try upsertItemValue(db: db, key: "antigravityOnboarding", value: "true")
            guard sqlite3_exec(db, "COMMIT;", nil, nil, nil) == SQLITE_OK else {
                let msg = String(cString: sqlite3_errmsg(db))
                throw AntigravitySwitchError.databaseWriteFailed(msg)
            }
        } catch {
            sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
            throw error
        }
    }

    private static func buildStoredTokenPayload(
        credential: ParsedCredential,
        writerID: String,
        includeExtendedFields: Bool,
        includeIDToken: Bool = true
    ) -> [String: Any] {
        let expiryISO = ISO8601DateFormatter().string(
            from: Date(timeIntervalSince1970: TimeInterval(credential.expirySeconds))
        )
        var payload: [String: Any] = [
            "token": [
                "access_token": credential.accessToken,
                "token_type": "Bearer",
                "refresh_token": credential.refreshToken,
                "expiry": expiryISO
            ],
            "auth_method": "consumer",
            "id_token_email": credential.email,
            "writer_id": writerID
        ]
        if let projectId = credential.projectId {
            payload["project_id"] = projectId
        }
        if includeExtendedFields {
            payload["email"] = credential.email
        }
        if (includeExtendedFields || includeIDToken), let idToken = credential.idToken {
            payload["id_token"] = idToken
        }
        return payload
    }

    private static func encodeValidatedKeyringStoredToken(
        credential: ParsedCredential,
        writerID: String
    ) throws -> String {
        // Prefer retaining compact id_token in Keychain (~2.3 KB with go-keyring-base64:),
        // dropping it automatically if an unusually large JWT would exceed the 3800-byte security -i budget.
        let candidates: [Bool] = credential.idToken != nil ? [true, false] : [false]
        for includeIDToken in candidates {
            let payload = buildStoredTokenPayload(
                credential: credential,
                writerID: writerID,
                includeExtendedFields: false,
                includeIDToken: includeIDToken
            )
            guard let jsonData = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else {
                throw AntigravitySwitchError.databaseWriteFailed("Could not encode Keychain StoredToken JSON.")
            }
            let encodedSecret = encodeKeyringSecret(jsonData).trimmingCharacters(in: .whitespacesAndNewlines)
            if !encodedSecret.isEmpty, encodedSecret.utf8.count <= 3800,
               !encodedSecret.contains("\"") && !encodedSecret.contains("\n") && !encodedSecret.contains("\r") {
                return encodedSecret
            }
        }
        throw AntigravitySwitchError.databaseWriteFailed("Encoded Keychain StoredToken exceeds safe go-keyring command size.")
    }

    static func syncAppStorageFile(email: String, homeDirectory: String) {
        let trimmed = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let path = appStoragePath(homeDirectory: homeDirectory)
        let fm = FileManager.default
        guard fm.fileExists(atPath: path) else { return }

        var storageDict: [String: Any] = [:]
        if let existingData = fm.contents(atPath: path),
           let json = try? JSONSerialization.jsonObject(with: existingData) as? [String: Any] {
            storageDict = json
        }
        storageDict["agy.onboarding.lastLoginUsername"] = trimmed
        if storageDict["agy.onboarding.lastLoginIsGcpTos"] == nil {
            storageDict["agy.onboarding.lastLoginIsGcpTos"] = "false"
        }
        guard let encoded = try? JSONSerialization.data(withJSONObject: storageDict, options: [.prettyPrinted, .sortedKeys]) else {
            return
        }
        try? encoded.write(to: URL(fileURLWithPath: path), options: .atomic)
    }

    private static func syncCredentialUserScopeFile(idToken: String?, homeDirectory: String) throws {
        let scopePath = credentialUserScopePath(homeDirectory: homeDirectory)
        let parentDir = URL(fileURLWithPath: scopePath).deletingLastPathComponent().path
        let fm = FileManager.default
        guard fm.fileExists(atPath: parentDir) else { return }

        if let scope = computeUserScope(fromIDToken: idToken) {
            let url = URL(fileURLWithPath: scopePath)
            do {
                try Data(scope.utf8).write(to: url, options: .atomic)
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: scopePath)
            } catch {
                throw AntigravitySwitchError.databaseWriteFailed("Could not update credential-user-scope at \(scopePath).")
            }
        } else if fm.fileExists(atPath: scopePath) {
            do {
                try fm.removeItem(atPath: scopePath)
            } catch {
                if fm.fileExists(atPath: scopePath) {
                    throw AntigravitySwitchError.databaseWriteFailed("Could not remove stale credential-user-scope at \(scopePath).")
                }
            }
        }
    }

    @discardableResult
    private static func syncStandaloneFallbackFiles(
        credential: ParsedCredential,
        writerID: String,
        homeDirectory: String
    ) throws -> Bool {
        let payload = buildStoredTokenPayload(
            credential: credential,
            writerID: writerID,
            includeExtendedFields: true
        )
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) else {
            throw AntigravitySwitchError.databaseWriteFailed("Could not encode standalone StoredToken JSON.")
        }

        let fm = FileManager.default
        let candidatePaths = [
            "\(homeDirectory)/.gemini/jetski-standalone-oauth-token",
            "\(homeDirectory)/.gemini/antigravity-cli/antigravity-oauth-token"
        ]
        var wroteAny = false
        for path in candidatePaths where fm.fileExists(atPath: path) {
            let url = URL(fileURLWithPath: path)
            do {
                try data.write(to: url, options: .atomic)
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
                wroteAny = true
            } catch {
                throw AntigravitySwitchError.databaseWriteFailed("Could not update standalone token file at \(path).")
            }
        }
        return wroteAny
    }

    // MARK: - Per-Account SQLite & StoredToken Snapshots

    private static func saveCurrentStoredTokenSnapshot(from jsonData: Data, homeDirectory: String) {
        guard let parsed = parseStoredTokenJSON(jsonData),
              !parsed.refreshToken.isEmpty,
              let email = normalizeEmail(parsed.account.email) else {
            return
        }
        var snapshot = loadAccountSnapshot(forEmail: email, homeDirectory: homeDirectory) ?? [:]
        snapshot[snapshotStoredTokenRefreshKey] = parsed.refreshToken
        writeAccountSnapshot(snapshot, forEmail: email, homeDirectory: homeDirectory)
    }

    private static func saveCurrentAccountSnapshot(db: OpaquePointer?, homeDirectory: String) {
        guard let statusJSON = readAuthStatusJSON(db: db),
              let email = normalizeEmail(statusJSON["email"] as? String) else {
            return
        }

        var snapshot = loadAccountSnapshot(forEmail: email, homeDirectory: homeDirectory) ?? [:]
        let currentHasRefresh = extractRefreshTokenFromOpenDB(db) != nil
        for key in stateKeysToSnapshot {
            if let val = queryItemValue(db: db, key: key) {
                if !currentHasRefresh,
                   (key == "jetskiStateSync.agentManagerInitState" || key == "antigravityUnifiedStateSync.oauthToken"),
                   let existingVal = snapshot[key],
                   extractRefreshTokenFromBase64Protobuf(existingVal) != nil {
                    continue
                }
                snapshot[key] = val
            }
        }
        guard !snapshot.isEmpty else { return }
        writeAccountSnapshot(snapshot, forEmail: email, homeDirectory: homeDirectory)
    }

    private static func writeAccountSnapshot(_ snapshot: [String: String], forEmail email: String, homeDirectory: String) {
        let dir = snapshotsDirectory(homeDirectory: homeDirectory)
        let fm = FileManager.default
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let safeFilename = email.replacingOccurrences(of: "/", with: "_") + ".json"
        let fileURL = dir.appendingPathComponent(safeFilename)
        if let encoded = try? JSONSerialization.data(withJSONObject: snapshot, options: [.prettyPrinted, .sortedKeys]) {
            try? encoded.write(to: fileURL, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        }
    }

    private static func loadAccountSnapshot(forEmail email: String, homeDirectory: String) -> [String: String]? {
        guard let normalized = normalizeEmail(email) else { return nil }
        let safeFilename = normalized.replacingOccurrences(of: "/", with: "_") + ".json"
        let fileURL = snapshotsDirectory(homeDirectory: homeDirectory).appendingPathComponent(safeFilename)
        guard let data = try? Data(contentsOf: fileURL),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: String] else {
            return nil
        }
        return dict
    }

    // MARK: - SQLite Helpers

    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private static func openSQLite(at path: String, readonly: Bool) -> OpaquePointer? {
        var db: OpaquePointer?
        let flags = (readonly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE) | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(path, &db, flags, nil) == SQLITE_OK else {
            if let db { sqlite3_close(db) }
            return nil
        }
        return db
    }

    private static func queryItemValue(db: OpaquePointer?, key: String) -> String? {
        var stmt: OpaquePointer?
        let sql = "SELECT value FROM ItemTable WHERE key = ?"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, (key as NSString).utf8String, -1, sqliteTransient)
        guard sqlite3_step(stmt) == SQLITE_ROW,
              let cStr = sqlite3_column_text(stmt, 0) else {
            return nil
        }
        return String(cString: cStr)
    }

    private static func upsertItemValue(db: OpaquePointer?, key: String, value: String) throws {
        var stmt: OpaquePointer?
        let sql = "INSERT OR REPLACE INTO ItemTable (key, value) VALUES (?, ?)"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            let msg = db.map { String(cString: sqlite3_errmsg($0)) } ?? "prepare failed"
            throw AntigravitySwitchError.databaseWriteFailed(msg)
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, (key as NSString).utf8String, -1, sqliteTransient)
        sqlite3_bind_text(stmt, 2, (value as NSString).utf8String, -1, sqliteTransient)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            let msg = db.map { String(cString: sqlite3_errmsg($0)) } ?? "step failed"
            throw AntigravitySwitchError.databaseWriteFailed(msg)
        }
    }

    // MARK: - Protobuf Wire Codec

    enum ProtobufCodec {
        static func encodeVarint(_ value: UInt64) -> Data {
            var val = value
            var data = Data()
            while val >= 0x80 {
                data.append(UInt8((val & 0x7F) | 0x80))
                val >>= 7
            }
            data.append(UInt8(val))
            return data
        }

        static func readVarint(_ data: Data, offset: Int) -> (UInt64, Int)? {
            guard offset >= 0, offset < data.count else { return nil }
            var result: UInt64 = 0
            var shift: UInt64 = 0
            var pos = offset
            while pos < data.count {
                let byte = data[pos]
                pos += 1
                if shift == 63 && byte > 0x01 {
                    return nil
                }
                result |= UInt64(byte & 0x7F) << shift
                if (byte & 0x80) == 0 {
                    return (result, pos)
                }
                shift += 7
                if shift >= 64 { return nil }
            }
            return nil
        }

        static func decodeTag(_ data: Data, offset: Int) -> (fieldNumber: UInt32, wireType: UInt8, afterTag: Int)? {
            guard let (tag, afterTag) = readVarint(data, offset: offset) else { return nil }
            let wireType = UInt8(tag & 0x07)
            let rawFieldNum = tag >> 3
            // Protobuf valid field number range is 1 ... 536,870,911 ((1 << 29) - 1)
            guard rawFieldNum >= 1, rawFieldNum <= 0x1FFF_FFFF else { return nil }
            return (UInt32(rawFieldNum), wireType, afterTag)
        }

        static func readLengthDelimitedRange(_ data: Data, offset: Int) -> Range<Int>? {
            guard offset >= 0, offset <= data.count,
                  let (len, contentStart) = readVarint(data, offset: offset),
                  contentStart >= 0,
                  contentStart <= data.count,
                  len <= UInt64(data.count - contentStart) else {
                return nil
            }
            let end = contentStart + Int(len)
            return contentStart..<end
        }

        static func skipField(_ data: Data, offset: Int, wireType: UInt8) -> Int? {
            guard offset >= 0, offset <= data.count else { return nil }
            switch wireType {
            case 0:
                guard let (_, next) = readVarint(data, offset: offset) else { return nil }
                return next
            case 1:
                guard data.count - offset >= 8 else { return nil }
                return offset + 8
            case 2:
                return readLengthDelimitedRange(data, offset: offset)?.upperBound
            case 5:
                guard data.count - offset >= 4 else { return nil }
                return offset + 4
            default:
                return nil
            }
        }

        static func removeFields(_ data: Data, fieldNumbers: Set<UInt32>) -> Data? {
            var result = Data()
            var offset = 0
            while offset < data.count {
                let start = offset
                guard let (fieldNum, wireType, afterTag) = decodeTag(data, offset: offset),
                      let nextOffset = skipField(data, offset: afterTag, wireType: wireType) else {
                    return nil
                }
                if !fieldNumbers.contains(fieldNum) {
                    result.append(data.subdata(in: start..<nextOffset))
                }
                offset = nextOffset
            }
            return result
        }

        static func encodeLenDelimField(_ fieldNumber: UInt32, payload: Data) -> Data {
            let tag = UInt64(fieldNumber << 3) | 2
            var out = encodeVarint(tag)
            out.append(encodeVarint(UInt64(payload.count)))
            out.append(payload)
            return out
        }

        static func encodeStringField(_ fieldNumber: UInt32, value: String) -> Data {
            encodeLenDelimField(fieldNumber, payload: Data(value.utf8))
        }

        static func encodeVarintField(_ fieldNumber: UInt32, value: UInt64) -> Data {
            let tag = UInt64(fieldNumber << 3) | 0
            var out = encodeVarint(tag)
            out.append(encodeVarint(value))
            return out
        }

        static func createOAuthTokenInfo(
            accessToken: String,
            refreshToken: String,
            expirySeconds: Int64,
            includeZeroNanos: Bool,
            idToken: String? = nil
        ) -> Data {
            var info = Data()
            info.append(encodeStringField(1, value: accessToken))
            info.append(encodeStringField(2, value: "Bearer"))
            if !refreshToken.isEmpty {
                info.append(encodeStringField(3, value: refreshToken))
            }
            var timestampMsg = encodeVarintField(1, value: UInt64(max(expirySeconds, 0)))
            if includeZeroNanos {
                timestampMsg.append(encodeVarintField(2, value: 0))
            }
            info.append(encodeLenDelimField(4, payload: timestampMsg))
            if let idToken, !idToken.isEmpty {
                info.append(encodeStringField(5, value: idToken))
            }
            return info
        }

        static func updateJetskiAgentManagerState(
            existingBase64: String?,
            accessToken: String,
            refreshToken: String,
            expirySeconds: Int64
        ) -> String {
            let oauthInfo = createOAuthTokenInfo(
                accessToken: accessToken,
                refreshToken: refreshToken,
                expirySeconds: expirySeconds,
                includeZeroNanos: false
            )
            let field6 = encodeLenDelimField(6, payload: oauthInfo)

            if let existingBase64,
               let existingData = Data(base64Encoded: existingBase64),
               let stripped = removeFields(existingData, fieldNumbers: [6]) {
                var combined = Data()
                combined.append(field6)
                combined.append(stripped)
                return combined.base64EncodedString()
            }
            return field6.base64EncodedString()
        }

        static func updateUserStatusPayload(
            existingBase64: String?,
            name: String,
            email: String
        ) -> Data {
            var header = Data()
            header.append(encodeStringField(3, value: name))
            header.append(encodeStringField(7, value: email))

            if let existingBase64,
               let existingData = Data(base64Encoded: existingBase64),
               let stripped = removeFields(existingData, fieldNumbers: [3, 7]) {
                var combined = Data()
                combined.append(header)
                combined.append(stripped)
                return combined
            }
            return header
        }

        static func createUnifiedTopicEntry(sentinelKey: String, payload: Data) -> Data {
            let row = encodeStringField(1, value: payload.base64EncodedString())
            var entry = encodeStringField(1, value: sentinelKey)
            entry.append(encodeLenDelimField(2, payload: row))
            return encodeLenDelimField(1, payload: entry)
        }

        static func createUnifiedStateEntry(sentinelKey: String, payload: Data) -> String {
            createUnifiedTopicEntry(sentinelKey: sentinelKey, payload: payload).base64EncodedString()
        }

        static func updateUnifiedOAuthTokenTopic(
            existingBase64: String?,
            accessToken: String,
            refreshToken: String,
            expirySeconds: Int64,
            idToken: String?
        ) -> String {
            let oauthInfo = createOAuthTokenInfo(
                accessToken: accessToken,
                refreshToken: refreshToken,
                expirySeconds: expirySeconds,
                includeZeroNanos: true,
                idToken: idToken
            )
            let newEntry = createUnifiedTopicEntry(sentinelKey: "oauthTokenInfoSentinelKey", payload: oauthInfo)

            guard let existingBase64,
                  let existingData = Data(base64Encoded: existingBase64),
                  let filtered = removeUnifiedTopicEntry(existingData, targetKey: "oauthTokenInfoSentinelKey") else {
                return newEntry.base64EncodedString()
            }
            var combined = filtered
            combined.append(newEntry)
            return combined.base64EncodedString()
        }

        private static func removeUnifiedTopicEntry(_ data: Data, targetKey: String) -> Data? {
            var result = Data()
            var offset = 0
            while offset < data.count {
                let start = offset
                guard let (fieldNum, wireType, afterTag) = decodeTag(data, offset: offset),
                      let nextOffset = skipField(data, offset: afterTag, wireType: wireType) else {
                    return nil
                }

                var shouldRemove = false
                if fieldNum == 1 && wireType == 2,
                   let payloadRange = readLengthDelimitedRange(data, offset: afterTag) {
                    let entryData = data.subdata(in: payloadRange)
                    if extractFirstStringField(entryData, fieldNumber: 1) == targetKey {
                        shouldRemove = true
                    }
                }
                if !shouldRemove {
                    result.append(data.subdata(in: start..<nextOffset))
                }
                offset = nextOffset
            }
            return result
        }

        static func extractUnifiedTopicPayload(_ data: Data, targetKey: String) -> Data? {
            var offset = 0
            while offset < data.count {
                guard let (fieldNum, wireType, afterTag) = decodeTag(data, offset: offset),
                      let nextOffset = skipField(data, offset: afterTag, wireType: wireType) else {
                    return nil
                }
                if fieldNum == 1 && wireType == 2,
                   let entryRange = readLengthDelimitedRange(data, offset: afterTag) {
                    let entryData = data.subdata(in: entryRange)
                    if extractFirstStringField(entryData, fieldNumber: 1) == targetKey,
                       let rowData = extractFirstBytesField(entryData, fieldNumber: 2),
                       let innerB64 = extractFirstStringField(rowData, fieldNumber: 1),
                       let decoded = Data(base64Encoded: innerB64) {
                        return decoded
                    }
                }
                offset = nextOffset
            }
            return nil
        }

        static func extractFirstBytesField(_ data: Data, fieldNumber: UInt32) -> Data? {
            var offset = 0
            while offset < data.count {
                guard let (fieldNum, wireType, afterTag) = decodeTag(data, offset: offset),
                      let nextOffset = skipField(data, offset: afterTag, wireType: wireType) else {
                    return nil
                }
                if fieldNum == fieldNumber && wireType == 2,
                   let payloadRange = readLengthDelimitedRange(data, offset: afterTag) {
                    return data.subdata(in: payloadRange)
                }
                offset = nextOffset
            }
            return nil
        }

        static func extractFirstStringField(_ data: Data, fieldNumber: UInt32) -> String? {
            guard let sub = extractFirstBytesField(data, fieldNumber: fieldNumber) else { return nil }
            return String(data: sub, encoding: .utf8)
        }
    }

    // MARK: - App & Environment Inspection

    static func inspectEnvironment(
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
        isRunningOverride: Bool? = nil
    ) -> AntigravityEnvironmentSummary {
        let fm = FileManager.default
        let appCandidates = [
            "/Applications/Antigravity.app",
            "\(homeDirectory)/Applications/Antigravity.app"
        ]
        let installedAppPath = appCandidates.first { fm.fileExists(atPath: $0) }
        let appVersion = installedAppPath
            .flatMap { Bundle(path: $0)?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String }

        let isRunning: Bool
        if let isRunningOverride {
            isRunning = isRunningOverride
        } else {
            #if canImport(AppKit)
            isRunning = NSWorkspace.shared.runningApplications.contains {
                $0.bundleIdentifier == bundleIdentifier || $0.localizedName == "Antigravity"
            }
            #else
            isRunning = false
            #endif
        }

        // Count MCP servers from ~/.gemini/antigravity/mcp_config.json or ~/.gemini/config/mcp_config.json
        let mcpCandidates = [
            "\(homeDirectory)/.gemini/antigravity/mcp_config.json",
            "\(homeDirectory)/.gemini/config/mcp_config.json"
        ]
        let mcpConfigPath = mcpCandidates.first { fm.fileExists(atPath: $0) } ?? mcpCandidates[0]
        var mcpServerCount = 0
        if let data = fm.contents(atPath: mcpConfigPath),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let servers = json["mcpServers"] as? [String: Any] {
            mcpServerCount = servers.count
        }

        // Count skills across ~/.gemini/antigravity/global_skills and ~/.gemini/config/skills
        let skillDirs = [
            "\(homeDirectory)/.gemini/antigravity/global_skills",
            "\(homeDirectory)/.gemini/config/skills",
            "\(homeDirectory)/.gemini/skills"
        ]
        var skillNames = Set<String>()
        for dir in skillDirs {
            if let items = try? fm.contentsOfDirectory(atPath: dir) {
                for item in items where !item.hasPrefix(".") {
                    var isDir: ObjCBool = false
                    let full = (dir as NSString).appendingPathComponent(item)
                    if fm.fileExists(atPath: full, isDirectory: &isDir), isDir.boolValue {
                        skillNames.insert(item)
                    }
                }
            }
        }

        // Count local brain sessions in ~/.gemini/antigravity/brain
        let brainDir = "\(homeDirectory)/.gemini/antigravity/brain"
        var brainSessionCount = 0
        if let items = try? fm.contentsOfDirectory(atPath: brainDir) {
            for item in items where !item.hasPrefix(".") {
                var isDir: ObjCBool = false
                let full = (brainDir as NSString).appendingPathComponent(item)
                if fm.fileExists(atPath: full, isDirectory: &isDir), isDir.boolValue {
                    brainSessionCount += 1
                }
            }
        }

        let activeCandidates = resolveActiveStorageCandidates(homeDirectory: homeDirectory)
        let activeAccountEmail = activeCandidates.first?.account.email
        let activeStoragePath = activeCandidates.first?.displayPath
            ?? (fm.fileExists(atPath: credentialUserScopePath(homeDirectory: homeDirectory))
                ? "Keychain (gemini/antigravity-unified)"
                : (fm.fileExists(atPath: appStoragePath(homeDirectory: homeDirectory))
                    ? "Keychain (gemini/antigravity)"
                    : "~/Library/Application Support/Antigravity/.../state.vscdb"))

        let runtime = inspectRuntimeAndWorkspaces(homeDirectory: homeDirectory)

        return AntigravityEnvironmentSummary(
            isAppInstalled: installedAppPath != nil,
            isAppRunning: isRunning,
            appVersion: appVersion,
            mcpServerCount: mcpServerCount,
            skillCount: skillNames.count,
            brainSessionCount: brainSessionCount,
            geminiRulesPath: "\(homeDirectory)/.gemini/GEMINI.md",
            mcpConfigPath: mcpConfigPath,
            activeAccountEmail: activeAccountEmail,
            activeStoragePath: activeStoragePath,
            activeModel: runtime.model,
            thinkingEffort: runtime.thinkingEffort,
            executionPolicy: runtime.executionPolicy,
            artifactReviewPolicy: runtime.artifactReviewPolicy,
            securityMode: runtime.securityMode,
            workspaceCount: runtime.workspaceCount,
            activeProjectId: activeCandidates.first?.projectId,
            activeWorkspaceVerified: AntigravityProvider.normalizedProjectId(activeCandidates.first?.projectId) != nil
        )
    }

    static func inspectEnvironmentAsync(
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
        probeLiveSession: (() async -> AntigravityProvider.LocalActiveSessionInfo?)? = nil
    ) async -> AntigravityEnvironmentSummary {
        #if canImport(AppKit)
        let isRunning = await MainActor.run {
            NSWorkspace.shared.runningApplications.contains {
                $0.bundleIdentifier == bundleIdentifier || $0.localizedName == "Antigravity"
            }
        }
        #else
        let isRunning = false
        #endif
        async let summaryTask = Task.detached(priority: .userInitiated) {
            inspectEnvironment(homeDirectory: homeDirectory, isRunningOverride: isRunning)
        }.value
        async let liveDetectionTask = detectActiveAccountLive(
            homeDirectory: homeDirectory,
            probeLiveSession: probeLiveSession
        )
        let base = await summaryTask
        guard let liveDetection = await liveDetectionTask else {
            return base
        }
        return AntigravityEnvironmentSummary(
            isAppInstalled: base.isAppInstalled,
            isAppRunning: base.isAppRunning,
            appVersion: base.appVersion,
            mcpServerCount: base.mcpServerCount,
            skillCount: base.skillCount,
            brainSessionCount: base.brainSessionCount,
            geminiRulesPath: base.geminiRulesPath,
            mcpConfigPath: base.mcpConfigPath,
            activeAccountEmail: liveDetection.account.email ?? (liveDetection.isWorkspaceVerified ? base.activeAccountEmail : nil),
            activeStoragePath: liveDetection.storageDisplayPath,
            activeModel: base.activeModel,
            thinkingEffort: base.thinkingEffort,
            executionPolicy: base.executionPolicy,
            artifactReviewPolicy: base.artifactReviewPolicy,
            securityMode: base.securityMode,
            workspaceCount: base.workspaceCount,
            activeProjectId: liveDetection.projectId,
            activeWorkspaceVerified: liveDetection.isWorkspaceVerified
        )
    }

    private struct RuntimeTelemetry {
        var model: String?
        var thinkingEffort: String?
        var executionPolicy: String?
        var artifactReviewPolicy: String?
        var securityMode: String?
        var workspaceCount: Int = 0
    }

    private static func inspectRuntimeAndWorkspaces(homeDirectory: String) -> RuntimeTelemetry {
        var result = RuntimeTelemetry()
        let fm = FileManager.default

        // 1. Read agentPreferences and recent paths from state.vscdb (strictly read-only)
        let dbPath = primaryDBPath(homeDirectory: homeDirectory)
        var workspaces = Set<String>()
        if fm.fileExists(atPath: dbPath), let db = openReadOnlySQLiteWithImmutableFallback(at: dbPath) {
            defer { sqlite3_close(db) }
            if let prefsB64 = queryItemValue(db: db, key: "antigravityUnifiedStateSync.agentPreferences") {
                let prefs = parseAgentPreferencesProto(prefsB64)
                result.executionPolicy = prefs.executionPolicy
                result.artifactReviewPolicy = prefs.artifactReviewPolicy
                result.securityMode = prefs.securityMode
            }
            if let historyJSON = queryItemValue(db: db, key: "history.recentlyOpenedPathsList"),
               let data = historyJSON.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let entries = obj["entries"] as? [[String: Any]] {
                for entry in entries {
                    if let uri = (entry["folderUri"] as? String) ?? (entry["workspace"] as? [String: Any])?["configPath"] as? String {
                        let normalized = normalizeWorkspaceEntry(uri)
                        if !normalized.isEmpty { workspaces.insert(normalized) }
                    }
                }
            }
        }

        // 2. Read unique workspace URIs & recent top-level conversation IDs from conversation_summaries.db (strictly read-only)
        let summariesDBPath = "\(homeDirectory)/.gemini/antigravity/conversation_summaries.db"
        var recentConversationIDs: [String] = []
        if fm.fileExists(atPath: summariesDBPath), let db = openReadOnlySQLiteWithImmutableFallback(at: summariesDBPath) {
            defer { sqlite3_close(db) }
            var wsStmt: OpaquePointer?
            if sqlite3_prepare_v2(
                db,
                "SELECT workspace_uris FROM conversation_summaries WHERE workspace_uris != '' AND workspace_uris != '[]'",
                -1,
                &wsStmt,
                nil
            ) == SQLITE_OK {
                defer { sqlite3_finalize(wsStmt) }
                while sqlite3_step(wsStmt) == SQLITE_ROW {
                    guard let cStr = sqlite3_column_text(wsStmt, 0) else { continue }
                    let raw = String(cString: cStr)
                    if let data = raw.data(using: .utf8),
                       let arr = try? JSONSerialization.jsonObject(with: data) as? [String] {
                        for uri in arr {
                            let normalized = normalizeWorkspaceEntry(uri)
                            if !normalized.isEmpty { workspaces.insert(normalized) }
                        }
                    }
                }
            }

            var recentStmt: OpaquePointer?
            if sqlite3_prepare_v2(
                db,
                "SELECT conversation_id FROM conversation_summaries WHERE nesting_depth = 0 ORDER BY last_modified_time DESC LIMIT 8",
                -1,
                &recentStmt,
                nil
            ) == SQLITE_OK {
                defer { sqlite3_finalize(recentStmt) }
                while sqlite3_step(recentStmt) == SQLITE_ROW {
                    if let cStr = sqlite3_column_text(recentStmt, 0) {
                        let id = String(cString: cStr).trimmingCharacters(in: .whitespacesAndNewlines)
                        if !id.isEmpty { recentConversationIDs.append(id) }
                    }
                }
            }
        }

        // Fallback workspace count from app_storage.json projectsOrder if needed
        if workspaces.isEmpty,
           let data = fm.contents(atPath: appStoragePath(homeDirectory: homeDirectory)),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let projectsOrderRaw = obj["projectsOrder"] as? String,
           let orderData = projectsOrderRaw.data(using: .utf8),
           let orderArr = try? JSONSerialization.jsonObject(with: orderData) as? [String] {
            for item in orderArr where !item.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                workspaces.insert(item)
            }
        }
        result.workspaceCount = workspaces.count

        // 3. Extract active model and thinking effort from recent conversation transcripts
        let brainDir = "\(homeDirectory)/.gemini/antigravity/brain"
        if recentConversationIDs.isEmpty, let items = try? fm.contentsOfDirectory(atPath: brainDir) {
            let sorted = items
                .filter { !$0.hasPrefix(".") }
                .compactMap { id -> (String, Date)? in
                    let logPath = "\(brainDir)/\(id)/.system_generated/logs/transcript.jsonl"
                    guard let attrs = try? fm.attributesOfItem(atPath: logPath),
                          let mod = attrs[.modificationDate] as? Date else { return nil }
                    return (id, mod)
                }
                .sorted { $0.1 > $1.1 }
                .prefix(6)
                .map(\.0)
            recentConversationIDs = Array(sorted)
        }

        for id in recentConversationIDs {
            let logCandidates = [
                "\(brainDir)/\(id)/.system_generated/logs/transcript.jsonl",
                "\(brainDir)/\(id)/.system_generated/logs/transcript_full.jsonl"
            ]
            guard let logPath = logCandidates.first(where: { fm.fileExists(atPath: $0) }) else { continue }
            if let (model, effort) = extractLatestModelAndEffort(fromTranscriptAt: logPath) {
                result.model = model
                result.thinkingEffort = effort
                break
            }
        }

        return result
    }

    private static func openReadOnlySQLiteWithImmutableFallback(at path: String) -> OpaquePointer? {
        if let db = openSQLite(at: path, readonly: true) {
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "SELECT 1 FROM sqlite_master LIMIT 1", -1, &stmt, nil) == SQLITE_OK {
                sqlite3_finalize(stmt)
                return db
            }
            sqlite3_close(db)
        }
        var components = URLComponents()
        components.scheme = "file"
        components.path = path
        components.queryItems = [
            URLQueryItem(name: "mode", value: "ro"),
            URLQueryItem(name: "immutable", value: "1")
        ]
        guard let uri = components.string else { return nil }
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(uri, &db, flags, nil) == SQLITE_OK else {
            if let db { sqlite3_close(db) }
            return nil
        }
        return db
    }

    private static func normalizeWorkspaceEntry(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if let url = URL(string: trimmed), url.isFileURL {
            return url.standardizedFileURL.path
        }
        return (trimmed as NSString).standardizingPath
    }

    static func extractLatestModelAndEffort(fromTranscriptAt path: String) -> (model: String, effort: String?)? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        let maxTailBytes: UInt64 = 256 * 1024
        let fileSize = (try? handle.seekToEnd()) ?? 0
        let startOffset = fileSize > maxTailBytes ? (fileSize - maxTailBytes) : 0
        try? handle.seek(toOffset: startOffset)
        guard let data = try? handle.readToEnd(), !data.isEmpty else { return nil }
        let text = String(decoding: data, as: UTF8.self)
        var latestModel: String?
        var latestEffort: String?
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            guard line.contains("<USER_SETTINGS_CHANGE>") else { continue }
            guard let lineData = String(line).data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                  let content = obj["content"] as? String else { continue }
            if let parsed = parseModelSelection(from: content) {
                latestModel = parsed.model
                latestEffort = parsed.effort
            }
        }
        if let latestModel {
            return (latestModel, latestEffort)
        }
        return nil
    }

    static func parseModelSelection(from content: String) -> (model: String, effort: String?)? {
        guard content.contains("<USER_SETTINGS_CHANGE>") else { return nil }
        let markers = ["changed setting `Model Selection`", "`Model Selection`", "Model Selection changed"]
        guard let markerRange = markers
            .compactMap({ content.range(of: $0, options: .backwards) })
            .max(by: { $0.upperBound < $1.upperBound }) else { return nil }
        let tail = content[markerRange.upperBound...]
        guard let toRange = tail.range(of: " to ") else { return nil }
        let afterTo = tail[toRange.upperBound...]
        let delimiters: [(pattern: String, options: String.CompareOptions)] = [
            (". No need", .caseInsensitive),
            ("\\n", []),
            ("\n", []),
            ("\r", []),
            ("</USER_SETTINGS_CHANGE>", []),
            ("<", [])
        ]
        var endIndex = afterTo.endIndex
        for (pattern, options) in delimiters {
            if let range = afterTo.range(of: pattern, options: options),
               range.lowerBound < endIndex {
                endIndex = range.lowerBound
            }
        }
        var rawTarget = String(afterTo[..<endIndex]).trimmingCharacters(in: CharacterSet(charactersIn: ". \t\r\n"))
        guard !rawTarget.isEmpty, rawTarget.lowercased() != "none" else { return nil }
        if rawTarget.contains("\"") || rawTarget.contains("'") || rawTarget.contains("`")
            || rawTarget.contains("\\") || rawTarget.contains(":") || rawTarget.contains("{")
            || rawTarget.contains("}") || rawTarget.contains("[") || rawTarget.contains("]")
            || rawTarget.split(whereSeparator: \.isWhitespace).count > 5 {
            return nil
        }

        var effort: String?
        if rawTarget.hasSuffix(")"),
           let openParen = rawTarget.lastIndex(of: "("),
           let closeParen = rawTarget.lastIndex(of: ")"),
           openParen < closeParen {
            let inside = rawTarget[rawTarget.index(after: openParen)..<closeParen]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let allowedEffortChars = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_ "))
            guard !inside.isEmpty,
                  inside.unicodeScalars.allSatisfy({ allowedEffortChars.contains($0) }) else {
                return nil
            }
            effort = inside.uppercased()
            rawTarget = String(rawTarget[..<openParen]).trimmingCharacters(in: CharacterSet(charactersIn: ". \t\r\n"))
        }
        guard !rawTarget.contains("("), !rawTarget.contains(")") else { return nil }
        let normalizedModel: String
        let lowerTarget = rawTarget.lowercased()
        if lowerTarget.contains("orchestrator") {
            if effort == "NEON" || lowerTarget.contains("neon") { normalizedModel = "gemini-4-neon" }
            else if effort == "CARBON" || lowerTarget.contains("carbon") { normalizedModel = "gemini-4-carbon" }
            else if effort == "HYDROGEN" || lowerTarget.contains("hydrogen") { normalizedModel = "gemini-4-hydrogen" }
            else if effort == "FLASH" || lowerTarget.contains("flash") { normalizedModel = "gemini-3.8-flash" }
            else { normalizedModel = "gemini-4-argon" }
        } else if lowerTarget.contains("gemini 3.5 flash") || lowerTarget.contains("gemini-3.5-flash") {
            normalizedModel = "gemini-3.5-flash-lite"
        } else if lowerTarget.contains("gpt-oss") {
            normalizedModel = "gpt-oss-120b"
        } else {
            normalizedModel = lowerTarget
                .components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-")).inverted)
                .filter { !$0.isEmpty }
                .joined(separator: "-")
                .trimmingCharacters(in: CharacterSet(charactersIn: ".-"))
        }
        let knownPrefixes = ["gemini-", "claude-", "gpt-", "o1", "o3", "o4"]
        guard !normalizedModel.isEmpty,
              normalizedModel != "unknown-model",
              !normalizedModel.hasPrefix("model-placeholder"),
              knownPrefixes.contains(where: { normalizedModel.hasPrefix($0) }) else { return nil }
        return (normalizedModel, effort)
    }

    static func parseAgentPreferencesProto(_ base64String: String) -> (
        executionPolicy: String?,
        artifactReviewPolicy: String?,
        securityMode: String?
    ) {
        let cleaned = base64String.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let outerData = Data(base64Encoded: cleaned) else {
            return (nil, nil, nil)
        }
        var executionPolicy: String?
        var artifactReviewPolicy: String?
        var securityMode: String?

        var offset = 0
        while offset < outerData.count {
            guard let (fieldNum, wireType, afterTag) = ProtobufCodec.decodeTag(outerData, offset: offset) else { break }
            if fieldNum == 1, wireType == 2,
               let range = ProtobufCodec.readLengthDelimitedRange(outerData, offset: afterTag) {
                let entryData = outerData.subdata(in: range)
                if let (key, innerVal) = parseSentinelEntry(entryData) {
                    switch key {
                    case "terminalAutoExecutionPolicySentinelKey":
                        switch innerVal {
                        case 1: executionPolicy = "always-proceed"
                        case 2: executionPolicy = "request-review"
                        case 3: executionPolicy = "strict"
                        case 4: executionPolicy = "sandbox"
                        default: break
                        }
                    case "artifactReviewPolicySentinelKey":
                        switch innerVal {
                        case 1: artifactReviewPolicy = "always-proceed"
                        case 2: artifactReviewPolicy = "agent-decides"
                        case 3: artifactReviewPolicy = "ask-review"
                        default: break
                        }
                    case "secureModeSentinelKey":
                        securityMode = (innerVal == 1) ? "secure-sandbox" : "standard"
                    default:
                        break
                    }
                }
                offset = range.upperBound
            } else if let next = ProtobufCodec.skipField(outerData, offset: afterTag, wireType: wireType) {
                offset = next
            } else {
                break
            }
        }
        return (executionPolicy, artifactReviewPolicy, securityMode)
    }

    private static func parseSentinelEntry(_ entryData: Data) -> (String, UInt64)? {
        var offset = 0
        var key: String?
        var innerB64: String?
        while offset < entryData.count {
            guard let (fieldNum, wireType, afterTag) = ProtobufCodec.decodeTag(entryData, offset: offset) else { break }
            if wireType == 2, let range = ProtobufCodec.readLengthDelimitedRange(entryData, offset: afterTag) {
                let sub = entryData.subdata(in: range)
                if fieldNum == 1 {
                    key = String(data: sub, encoding: .utf8)
                } else if fieldNum == 2 {
                    // Field 2 is a nested message whose field 1 is the base64 sentinel payload
                    var innerOffset = 0
                    while innerOffset < sub.count {
                        guard let (fNum, wType, aTag) = ProtobufCodec.decodeTag(sub, offset: innerOffset) else { break }
                        if fNum == 1, wType == 2,
                           let innerRange = ProtobufCodec.readLengthDelimitedRange(sub, offset: aTag) {
                            innerB64 = String(data: sub.subdata(in: innerRange), encoding: .utf8)?
                                .trimmingCharacters(in: .whitespacesAndNewlines)
                            break
                        } else if let next = ProtobufCodec.skipField(sub, offset: aTag, wireType: wType) {
                            innerOffset = next
                        } else {
                            break
                        }
                    }
                }
                offset = range.upperBound
            } else if let next = ProtobufCodec.skipField(entryData, offset: afterTag, wireType: wireType) {
                offset = next
            } else {
                break
            }
        }
        guard let resolvedKey = key,
              let b64 = innerB64,
              let valData = Data(base64Encoded: b64) else {
            return nil
        }
        if valData.isEmpty { return (resolvedKey, 0) }
        var valOffset = 0
        while valOffset < valData.count {
            guard let (_, wType, aTag) = ProtobufCodec.decodeTag(valData, offset: valOffset) else { break }
            if wType == 0, let (num, _) = ProtobufCodec.readVarint(valData, offset: aTag) {
                return (resolvedKey, num)
            } else if let next = ProtobufCodec.skipField(valData, offset: aTag, wireType: wType) {
                valOffset = next
            } else {
                break
            }
        }
        return (resolvedKey, 0)
    }

    #if canImport(AppKit)
    private static func isMatchingRunningApp(_ app: NSRunningApplication) -> Bool {
        app.bundleIdentifier == bundleIdentifier || app.localizedName == "Antigravity"
    }

    private static func defaultIsAntigravityRunning() -> Bool {
        NSWorkspace.shared.runningApplications.contains { isMatchingRunningApp($0) && !$0.isTerminated }
    }

    private static func defaultTerminateAntigravity() -> Bool {
        let runningApps = NSWorkspace.shared.runningApplications.filter { isMatchingRunningApp($0) && !$0.isTerminated }
        for app in runningApps {
            if !app.terminate() {
                return false
            }
        }
        return true
    }

    private static func isAntigravityLanguageServerRunning() -> Bool {
        let pgrepPath = "/usr/bin/pgrep"
        guard FileManager.default.isExecutableFile(atPath: pgrepPath) else { return false }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: pgrepPath)
        process.arguments = ["-f", "/Antigravity.app/Contents/Resources/bin/language_server"]
        process.terminationHandler = { _ in }
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return false
        }
        let deadline = Date().addingTimeInterval(0.5)
        while process.isRunning && Date() < deadline {
            Darwin.usleep(5_000)
        }
        if process.isRunning {
            process.terminate()
            return false
        }
        return process.terminationStatus == 0
    }

    /// Detects an external standalone Antigravity CLI daemon (`agy --hub ... antigravity`)
    /// so we refuse to race Keychain/SQLite mutations behind it.
    static func hasExternalHubProcess() -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-axo", "args="]
        process.terminationHandler = { _ in }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return false }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return hasExternalHubProcess(inProcessListOutput: String(decoding: data, as: UTF8.self))
    }

    static func hasExternalHubProcess(inProcessListOutput output: String) -> Bool {
        output.split(separator: "\n").contains { rawLine in
            let line = String(rawLine)
            guard !line.contains("/Antigravity.app/") else { return false }
            let tokens = line.split(whereSeparator: \.isWhitespace).map(String.init)
            let hasHubBinary = tokens.contains {
                let name = URL(fileURLWithPath: $0).lastPathComponent
                return name == "agy" || name.hasPrefix("agy-")
            }
            let hasHubFlag = tokens.contains("--hub")
            let targetsAntigravity = tokens.contains {
                $0 == "antigravity" || $0.localizedCaseInsensitiveContains("antigravity")
            }
            return hasHubBinary && hasHubFlag && targetsAntigravity
        }
    }

    private static func terminateOrphanedLanguageServer() {
        let pkillPath = "/usr/bin/pkill"
        guard FileManager.default.isExecutableFile(atPath: pkillPath) else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: pkillPath)
        process.arguments = ["-TERM", "-f", "/Antigravity.app/Contents/Resources/bin/language_server"]
        process.terminationHandler = { _ in }
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try? process.run()
        let deadline = Date().addingTimeInterval(0.5)
        while process.isRunning && Date() < deadline {
            Darwin.usleep(5_000)
        }
        if process.isRunning {
            process.terminate()
        }
    }

    @MainActor
    private static func defaultRelaunchAntigravity(at appURL: URL) async -> Bool {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        do {
            _ = try await NSWorkspace.shared.openApplication(at: appURL, configuration: config)
            return true
        } catch {
            return false
        }
    }

    struct RestartTargetCandidate: Equatable, Sendable {
        let activeKey: String?
        let authFileURL: URL
        let email: String?
        let displayName: String?

        init(activeKey: String? = nil, authFileURL: URL, email: String?, displayName: String?) {
            self.activeKey = activeKey
            self.authFileURL = authFileURL
            self.email = email
            self.displayName = displayName
        }
    }

    /// Selects the authoritative account target to reapply after Antigravity shuts down.
    /// Prefers `lastActivated` whenever it matches `currentActiveKey` (or when `currentActiveKey`
    /// is unset) so an account switch performed while awaiting shutdown is never overwritten
    /// by a stale pre-await `fallback` entry.
    static func selectRestartTarget(
        lastActivated: RestartTargetCandidate?,
        currentActiveKey: String?,
        fallback: RestartTargetCandidate?,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> RestartTargetCandidate? {
        let normalizedCurrentKey = currentActiveKey?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let hasCurrentKey = normalizedCurrentKey?.isEmpty == false

        if let lastActivated, fileExists(lastActivated.authFileURL.path) {
            let lastKey = lastActivated.activeKey?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            let lastEmail = lastActivated.email?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            if !hasCurrentKey
                || (lastKey?.isEmpty == false && lastKey == normalizedCurrentKey)
                || (lastEmail?.isEmpty == false && lastEmail == normalizedCurrentKey) {
                return lastActivated
            }
        }

        if let fallback, fileExists(fallback.authFileURL.path) {
            let fallbackKey = fallback.activeKey?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            let fallbackEmail = fallback.email?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            if !hasCurrentKey
                || (fallbackKey?.isEmpty == false && fallbackKey == normalizedCurrentKey)
                || (fallbackEmail?.isEmpty == false && fallbackEmail == normalizedCurrentKey)
                || lastActivated == nil {
                return fallback
            }
        }

        if let lastActivated, fileExists(lastActivated.authFileURL.path) {
            return lastActivated
        }
        return nil
    }

    /// Re-applies the authoritative Antigravity account target before relaunch, retrying if a
    /// newer account selection (`generation`) occurred while the detached credential write was in flight.
    static func reapplyAuthoritativeRestartTarget(
        maxAttempts: Int = 3,
        resolveCurrentTarget: () async -> (generation: UInt64, target: RestartTargetCandidate?),
        currentGeneration: () async -> UInt64,
        applyTarget: @Sendable @escaping (RestartTargetCandidate) throws -> AntigravitySwitchedIdentity = { candidate in
            try switchAccount(
                authFileURL: candidate.authFileURL,
                fallbackEmail: candidate.email,
                fallbackName: candidate.displayName
            )
        },
        commitAppliedTarget: (UInt64, RestartTargetCandidate, AntigravitySwitchedIdentity) async -> Void
    ) async throws {
        for _ in 0..<max(1, maxAttempts) {
            let (genBefore, selected) = await resolveCurrentTarget()
            guard let selected else { return }

            let switched = try await Task.detached(priority: .userInitiated) {
                try applyTarget(selected)
            }.value

            let genAfter = await currentGeneration()
            if genAfter == genBefore {
                await commitAppliedTarget(genBefore, selected, switched)
                return
            }
        }
    }

    @MainActor
    static func openAntigravityApp(
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) {
        if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) {
            NSWorkspace.shared.openApplication(at: appURL, configuration: NSWorkspace.OpenConfiguration())
            return
        }
        for path in ["/Applications/Antigravity.app", "\(homeDirectory)/Applications/Antigravity.app"]
        where FileManager.default.fileExists(atPath: path) {
            NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: path), configuration: NSWorkspace.OpenConfiguration())
            return
        }
        if let docsURL = URL(string: "https://antigravity.google/docs/faq") {
            NSWorkspace.shared.open(docsURL)
        }
    }

    static func restartAntigravityApp(
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
        timeoutSeconds: TimeInterval = 6.0,
        pollIntervalMilliseconds: Int = 150,
        appExists: ((String) -> Bool)? = nil,
        isTargetRunning: (() -> Bool)? = nil,
        requestTerminate: (() -> Bool)? = nil,
        isLanguageServerRunning: (@Sendable () -> Bool)? = nil,
        terminateLanguageServer: (@Sendable () -> Void)? = nil,
        relaunchApp: ((URL) async -> Bool)? = nil,
        reapplyBeforeRelaunch: (() async throws -> Void)? = nil
    ) async -> Bool {
        let checkAppExists = appExists ?? { FileManager.default.fileExists(atPath: $0) }
        let checkRunning = isTargetRunning ?? { defaultIsAntigravityRunning() }
        let terminateRunning = requestTerminate ?? { defaultTerminateAntigravity() }
        let relaunch = relaunchApp ?? { await defaultRelaunchAntigravity(at: $0) }

        let appCandidates = [
            "/Applications/Antigravity.app",
            "\(homeDirectory)/Applications/Antigravity.app"
        ]
        guard let appPath = appCandidates.first(where: { checkAppExists($0) }) else {
            return false
        }

        if checkRunning() {
            guard terminateRunning() else {
                return false
            }
            let deadline = Date().addingTimeInterval(timeoutSeconds)
            while Date() < deadline && checkRunning() {
                try? await Task.sleep(for: .milliseconds(pollIntervalMilliseconds))
            }
            // Do not report restart success or call openApplication while the old process still runs.
            guard !checkRunning() else {
                return false
            }
        }

        let shouldCheckLanguageServer = isLanguageServerRunning != nil
            || (isTargetRunning == nil && isRealUserHomeDirectory(homeDirectory))
        if shouldCheckLanguageServer {
            let checkLS = isLanguageServerRunning ?? { isAntigravityLanguageServerRunning() }
            let terminateLS = terminateLanguageServer ?? { terminateOrphanedLanguageServer() }
            let pollNs = UInt64(max(10, pollIntervalMilliseconds)) * 1_000_000
            let waitTimeout = isLanguageServerRunning != nil ? min(timeoutSeconds, 0.2) : 1.5
            let postTermTimeout = isLanguageServerRunning != nil ? min(timeoutSeconds, 0.2) : 1.0
            let lsExited = await Task.detached(priority: .userInitiated) { () -> Bool in
                let lsDeadline = Date().addingTimeInterval(waitTimeout)
                while Date() < lsDeadline && checkLS() {
                    try? await Task.sleep(nanoseconds: pollNs)
                }
                if checkLS() {
                    terminateLS()
                    let postTermDeadline = Date().addingTimeInterval(postTermTimeout)
                    while Date() < postTermDeadline && checkLS() {
                        try? await Task.sleep(nanoseconds: pollNs)
                    }
                }
                return !checkLS()
            }.value
            // Abort before reapply/relaunch if the language server is still alive and could flush old credentials.
            guard lsExited else {
                return false
            }
        }

        // Re-apply the active account credentials after the old Electron & language_server processes have
        // completely exited and before relaunching, so quit-time Keyring/app_storage.json/SQLite flushes
        // from the old process can never revert the newly switched account.
        if let reapplyBeforeRelaunch {
            do {
                try await reapplyBeforeRelaunch()
            } catch {
                return false
            }
        }

        await Task.detached(priority: .userInitiated) {
            if let activeEmail = detectActiveAccount(homeDirectory: homeDirectory)?.email {
                syncAppStorageFile(email: activeEmail, homeDirectory: homeDirectory)
            }
        }.value

        return await relaunch(URL(fileURLWithPath: appPath))
    }
    #endif

    // MARK: - Formatting Helpers

    private static func parseISO8601(_ value: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: value) { return date }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: value)
    }

    private static func int64Value(_ any: Any?) -> Int64? {
        switch any {
        case let v as Int64: return v
        case let v as Int: return Int64(v)
        case let v as Double: return Int64(v)
        case let v as NSNumber: return v.int64Value
        case let v as String: return Int64(v)
        default: return nil
        }
    }
}
