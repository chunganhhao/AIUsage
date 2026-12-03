import Foundation
import SQLite3
#if canImport(Darwin)
import Darwin
#endif
@testable import QuotaBackend

@main
struct CodexSwitchTokenLossRegression {
    static var checks = 0

    static func check(_ condition: @autoclosure () throws -> Bool, _ message: String, file: StaticString = #file, line: UInt = #line) rethrows {
        checks += 1
        guard try condition() else {
            fatalError("FAIL [\(file):\(line)]: \(message)")
        }
    }

    static func jwt(_ payload: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        let b64 = data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "e30.\(b64).sig"
    }

    static func authPayload(
        account: String,
        user: String,
        email: String,
        refresh: String,
        iat: Int,
        lastRefresh: String
    ) throws -> (access: String, data: Data) {
        let access = try jwt([
            "iat": iat,
            "exp": iat + 86_400,
            "email": email,
            "https://api.openai.com/auth": [
                "chatgpt_account_id": account,
                "chatgpt_user_id": user
            ]
        ])
        let data = try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt",
            "last_refresh": lastRefresh,
            "tokens": [
                "account_id": account,
                "access_token": access,
                "refresh_token": refresh,
                "id_token": access
            ]
        ], options: [.sortedKeys])
        return (access, data)
    }

    static func cpaPayload(
        account: String,
        user: String,
        email: String,
        ownerCredentialId: String,
        refresh: String,
        iat: Int,
        lastRefresh: String
    ) throws -> Data {
        let access = try jwt([
            "iat": iat,
            "exp": iat + 86_400,
            "email": email,
            "https://api.openai.com/auth": [
                "chatgpt_account_id": account,
                "chatgpt_user_id": user
            ]
        ])
        return try JSONSerialization.data(withJSONObject: [
            "type": "codex",
            "email": email,
            "aiusage_credential_id": ownerCredentialId,
            "account_id": account,
            "access_token": access,
            "refresh_token": refresh,
            "id_token": access,
            "expired": "2020-01-01T00:00:00Z",
            "last_refresh": lastRefresh,
            "tokens": [
                "account_id": account,
                "access_token": access,
                "refresh_token": refresh,
                "id_token": access
            ]
        ], options: [.sortedKeys])
    }

    static func readJSON(_ url: URL) throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
    }

    static func refreshToken(at url: URL) throws -> String? {
        let json = try readJSON(url)
        return ((json["tokens"] as? [String: Any])?["refresh_token"] ?? json["refresh_token"]) as? String
    }

    @MainActor
    static func main() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("codex-switch-token-loss-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        try await testSwitchAndRestartPreservesOutgoingTokens(root: root, fm: fm)
        try testEphemeralSourcePathAndReLoginPreservation(root: root, fm: fm)
        try await testProviderHealsAndRecoversWithoutSourcePath(root: root, fm: fm)
        try await testDesktopCookieIsolationAndPermissionTightening(root: root, fm: fm)

        print("PASS: \(checks) switch/restart Codex token loss regression checks passed (production activation slices, store metadata, CodexProvider recovery)")
    }

    /// 1+2: Switching A -> B flushes A's live token to AuthImports + linked CPA, and Restart Codex (reapply B) keeps A in .bak.
    @MainActor
    static func testSwitchAndRestartPreservesOutgoingTokens(root: URL, fm: FileManager) async throws {
        let scenario = root.appendingPathComponent("switch-restart", isDirectory: true)
        let dotCodex = scenario.appendingPathComponent("dotcodex", isDirectory: true)
        let managedDir = scenario.appendingPathComponent("AuthImports/codex", isDirectory: true)
        let cpaDir = scenario.appendingPathComponent("CLIProxyAPI/auth", isDirectory: true)
        try fm.createDirectory(at: dotCodex, withIntermediateDirectories: true)
        try fm.createDirectory(at: managedDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: cpaDir, withIntermediateDirectories: true)

        CodexLinkedCredentialCopies.resetForTesting()
        CodexLinkedCredentialCopies.registerDirectory(cpaDir)
        defer { CodexLinkedCredentialCopies.resetForTesting() }

        let now = Int(Date().timeIntervalSince1970)
        let iso: (Int) -> String = { SharedFormatters.iso8601String(from: Date(timeIntervalSince1970: Double($0))) }
        let aStale = try authPayload(account: "acct-A", user: "user-A", email: "nhntrong@example.invalid", refresh: "rt-A-consumed", iat: now - 600, lastRefresh: iso(now - 600))
        let aFresh = try authPayload(account: "acct-A", user: "user-A", email: "nhntrong@example.invalid", refresh: "rt-A-live-fresh", iat: now - 30, lastRefresh: iso(now - 30))
        let bCurrent = try authPayload(account: "acct-B", user: "user-B", email: "chunganhhao@example.invalid", refresh: "rt-B-valid", iat: now - 10, lastRefresh: iso(now - 10))

        let managedA = managedDir.appendingPathComponent("a.json")
        let cpaA = cpaDir.appendingPathComponent("aiusage-codex-a.json")
        let managedB = managedDir.appendingPathComponent("b.json")
        let liveAuth = dotCodex.appendingPathComponent("auth.json")
        let liveBak = dotCodex.appendingPathComponent("auth.json.bak")

        try aStale.data.write(to: managedA)
        try cpaPayload(account: "acct-A", user: "user-A", email: "nhntrong@example.invalid", ownerCredentialId: "cred-A", refresh: "rt-A-cpa-consumed", iat: now - 700, lastRefresh: iso(now - 700))
            .write(to: cpaA)
        try bCurrent.data.write(to: managedB)
        try aFresh.data.write(to: liveAuth)

        let credA = AccountCredential(
            id: "cred-A",
            providerId: "codex",
            accountLabel: "nhntrong@example.invalid",
            authMethod: .authFile,
            credential: managedA.path,
            metadata: ["accountId": "acct-A", "workspaceUserId": "user-A", "accountEmail": "nhntrong@example.invalid"]
        )
        let credB = AccountCredential(
            id: "cred-B",
            providerId: "codex",
            accountLabel: "chunganhhao@example.invalid",
            authMethod: .authFile,
            credential: managedB.path,
            metadata: ["accountId": "acct-B", "workspaceUserId": "user-B", "accountEmail": "chunganhhao@example.invalid"]
        )
        AccountCredentialStore.shared.credentials = [credA, credB]
        defer { AccountCredentialStore.shared.credentials = [] }

        let harness = ActivationHarness()
        let identityA = CodexAccountIdentity(credential: credA)
        let identityB = CodexAccountIdentity(credential: credB)

        // Step 1: User clicks Switch Account from A -> B.
        try await harness.activateSlice(selected: ActivationTarget(authFileURL: managedB, expectedIdentity: identityB), testCodexDir: dotCodex.path)

        try check(try refreshToken(at: managedA) == "rt-A-live-fresh", "Switch A->B must flush live A refresh_token to managed AuthImports before overwriting ~/.codex/auth.json")
        func fileMode(_ url: URL) throws -> Int {
            ((try fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o777
        }
        try check(try fileMode(managedA) == 0o600, "Flushed managed copy must retain 0600 permissions")
        try check(try fileMode(cpaA) == 0o600, "Flushed CPA copy must retain 0600 permissions")
        try check(try fileMode(liveAuth) == 0o600, "Switched live auth.json must retain 0600 permissions")
        try check(try fileMode(liveBak) == 0o600, "Backup auth.json.bak must retain 0600 permissions")
        let healedCPA = try readJSON(cpaA)
        check(healedCPA["type"] as? String == "codex", "Linked CPA copy must retain type")
        check(healedCPA["aiusage_credential_id"] as? String == "cred-A", "Linked CPA copy must retain aiusage_credential_id")
        check(healedCPA["refresh_token"] as? String == "rt-A-live-fresh", "Linked CPA copy top-level refresh_token must be healed")
        check((healedCPA["tokens"] as? [String: Any])?["refresh_token"] as? String == "rt-A-live-fresh", "Linked CPA copy nested refresh_token must be healed")
        let expectedCPAExpired = SharedFormatters.iso8601String(from: Date(timeIntervalSince1970: Double((now - 30) + 86_400)))
        check(healedCPA["expired"] as? String == expectedCPAExpired, "Linked CPA copy must update stale past expired timestamp from adopted JWT exp")
        try check(!(try CodexProvider().loadCredentials(from: cpaA.path)).needsRefresh, "Healed CPA copy must not remain marked needsRefresh")
        try check(CodexAccountIdentity(authJSON: try readJSON(liveAuth)).matches(identityB), "Live auth.json must now be incoming account B")
        try check(CodexAccountIdentity(authJSON: try readJSON(liveBak)).matches(identityA) && (try refreshToken(at: liveBak)) == "rt-A-live-fresh",
              "Live auth.json.bak must preserve outgoing A")

        // Step 2: User immediately clicks Restart Codex on B.
        try await harness.reapplySlice(selected: ActivationTarget(authFileURL: managedB, expectedIdentity: identityB), testCodexDir: dotCodex.path)

        try check(CodexAccountIdentity(authJSON: try readJSON(liveAuth)).matches(identityB), "Restart Codex keeps B in auth.json")
        try check(CodexAccountIdentity(authJSON: try readJSON(liveBak)).matches(identityA), "Restart Codex must NOT overwrite foreign outgoing A in auth.json.bak")
        try check(try refreshToken(at: liveBak) == "rt-A-live-fresh", "Restart Codex must preserve A's fresh refresh_token in auth.json.bak")

        // Step 2b: If atomic write fails during Restart Codex, catch must NOT roll back foreign A from .bak onto auth.json.
        let oversizedAccessB = try jwt([
            "iat": now - 5,
            "exp": (now - 5) + 86_400,
            "email": "chunganhhao@example.invalid",
            "pad": String(repeating: "b", count: 4096),
            "https://api.openai.com/auth": [
                "chatgpt_account_id": "acct-B",
                "chatgpt_user_id": "user-B"
            ]
        ])
        let managedBPadded = root.appendingPathComponent("managed-B-padded.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt",
            "last_refresh": iso(now - 5),
            "tokens": [
                "account_id": "acct-B",
                "access_token": oversizedAccessB,
                "refresh_token": "rt-B-padded",
                "id_token": oversizedAccessB
            ]
        ], options: [.sortedKeys]).write(to: managedBPadded)
        var rollbackWriteFailed = false
        #if canImport(Darwin)
        var origLimit = rlimit()
        if getrlimit(RLIMIT_FSIZE, &origLimit) == 0 {
            let prevSig = signal(SIGXFSZ, SIG_IGN)
            var lowLimit = rlimit(rlim_cur: rlim_t(max(bCurrent.data.count, aFresh.data.count) + 512), rlim_max: origLimit.rlim_max)
            _ = setrlimit(RLIMIT_FSIZE, &lowLimit)
            defer {
                _ = setrlimit(RLIMIT_FSIZE, &origLimit)
                _ = signal(SIGXFSZ, prevSig)
            }
            do {
                try await harness.reapplySlice(selected: ActivationTarget(authFileURL: managedBPadded, expectedIdentity: identityB), testCodexDir: dotCodex.path)
            } catch {
                rollbackWriteFailed = true
            }
        }
        #endif
        check(rollbackWriteFailed, "Oversized atomic write under RLIMIT_FSIZE must fail so rollback branch executes")
        try check(CodexAccountIdentity(authJSON: try readJSON(liveAuth)).matches(identityB) && (try refreshToken(at: liveAuth)) == "rt-B-valid",
                  "Failed Restart write must keep B in auth.json and NEVER roll back foreign A from .bak")
        try check(CodexAccountIdentity(authJSON: try readJSON(liveBak)).matches(identityA) && (try refreshToken(at: liveBak)) == "rt-A-live-fresh",
                  "Failed Restart write must leave preserved foreign A intact in auth.json.bak")

        // Step 3: Same-account restart when .bak ALREADY holds same account B still refreshes .bak.
        let liveBNewer = try authPayload(account: "acct-B", user: "user-B", email: "chunganhhao@example.invalid", refresh: "rt-B-rotated", iat: now, lastRefresh: iso(now))
        try bCurrent.data.write(to: liveBak)
        try liveBNewer.data.write(to: liveAuth)
        try await harness.reapplySlice(selected: ActivationTarget(authFileURL: managedB, expectedIdentity: identityB), testCodexDir: dotCodex.path)
        try check(try refreshToken(at: liveBak) == "rt-B-rotated", "Same-identity backup updates normally when .bak belongs to the same account")
        try check(try fileMode(managedB) == 0o600, "Healed managed B copy after restart must retain 0600 permissions")

        // Step 4: Restart Codex (reapply B) while live ~/.codex/auth.json holds externally-rotated foreign account A must flush A back to managed A before overwriting.
        let aRotatedAgain = try authPayload(account: "acct-A", user: "user-A", email: "nhntrong@example.invalid", refresh: "rt-A-reapply-flush", iat: now + 60, lastRefresh: iso(now + 60))
        try aRotatedAgain.data.write(to: liveAuth)
        try await harness.reapplySlice(selected: ActivationTarget(authFileURL: managedB, expectedIdentity: identityB), testCodexDir: dotCodex.path)
        try check(try refreshToken(at: managedA) == "rt-A-reapply-flush", "Restart Codex reapply must flush live foreign outgoing A to managed AuthImports before overwriting auth.json")
        try check(try fileMode(managedA) == 0o600, "Reapply-flushed managed A must retain 0600 permissions")

        // Step 5: Post-await TOCTOU guard refuses write when Codex Desktop relaunches before entering the locked critical section.
        let liveBeforeBlocked = try Data(contentsOf: liveAuth)
        harness.simulateCodexDesktopRunning = true
        var activateBlockedCode: String?
        do {
            try await harness.activateSlice(selected: ActivationTarget(authFileURL: managedA, expectedIdentity: identityA), testCodexDir: dotCodex.path)
        } catch let error as ProviderError {
            activateBlockedCode = error.code
        }
        var reapplyBlockedCode: String?
        do {
            try await harness.reapplySlice(selected: ActivationTarget(authFileURL: managedA, expectedIdentity: identityA), testCodexDir: dotCodex.path)
        } catch let error as ProviderError {
            reapplyBlockedCode = error.code
        }
        harness.simulateCodexDesktopRunning = false
        check(activateBlockedCode == "codex_still_running" && reapplyBlockedCode == "codex_still_running",
              "Locked critical section must re-check isCodexDesktopRunning() and throw codex_still_running")
        try check(try Data(contentsOf: liveAuth) == liveBeforeBlocked, "Blocked TOCTOU switch/reapply must not modify live auth.json")

        // Step 6: codexSwitchLockKeys derives ws:<accountId>:<userId> from sourcePath JSON even when expectedIdentity.userId is nil.
        let partialIdentity = CodexAccountIdentity(accountId: "acct-B", userId: nil, email: "chunganhhao@example.invalid")
        let derivedKeys = harness.resolvedSwitchLockKeys(expectedIdentity: partialIdentity, sourcePath: managedB.path, liveAuthPath: liveAuth.path)
        check(derivedKeys.contains("ws:acct-b:user-b"), "codexSwitchLockKeys must resolve ws:<accountId>:<userId> from sourcePath when expectedIdentity.userId is nil (got \(derivedKeys))")

        // Step 7a: In-flight proxy enable (busy, active ID not yet published) refuses teardown -> switch fails closed before lock/restore/write.
        let liveBeforeProxyRace = try Data(contentsOf: liveAuth)
        CodexConfigManager.shared.restoreCount = 0
        var proxyEnabledFlag = false
        var proxyBusyInEnable = true
        var disableAttempts = 0
        harness.deactivateCodexProxyBeforeSwitch = {
            disableAttempts += 1
            // Mirrors GlobalProxyManager.disable() / ProxyViewModel.deactivateConfiguration() bailing out while busy.
            if proxyBusyInEnable { return }
            proxyEnabledFlag = false
        }
        harness.isCodexProxyActive = { proxyEnabledFlag }
        harness.isCodexProxyBusy = { proxyBusyInEnable }
        var inFlightBusyCode: String?
        do {
            try await harness.activateSlice(selected: ActivationTarget(authFileURL: managedA, expectedIdentity: identityA), testCodexDir: dotCodex.path)
        } catch let error as ProviderError {
            inFlightBusyCode = error.code
        }
        check(inFlightBusyCode == "proxy_deactivation_failed"
              && disableAttempts == 1
              && !harness.isCodexSwitching
              && CodexConfigManager.shared.restoreCount == 0,
              "In-flight proxy enable (busy before active ID published) must fail closed before lock/restore (code=\(String(describing: inFlightBusyCode)))")
        try check(try Data(contentsOf: liveAuth) == liveBeforeProxyRace, "In-flight proxy busy rejection must leave live auth.json untouched")

        // Step 7b: Proxy reactivating while switch waits on flock fails closed inside the lock without calling restore() or overwriting auth.json,
        // and switch holds isCodexSwitching == true throughout the lock wait so proxy enable/restore gates see it immediately.
        let lockPath = dotCodex.appendingPathComponent("auth.json.lock").path
        let lockFD = Darwin.open(lockPath, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        check(lockFD >= 0 && flock(lockFD, LOCK_EX | LOCK_NB) == 0, "Test must acquire real flock on auth.json.lock")
        proxyBusyInEnable = false
        proxyEnabledFlag = false
        let switchTask = Task { @MainActor in
            try await harness.activateSlice(selected: ActivationTarget(authFileURL: managedA, expectedIdentity: identityA), testCodexDir: dotCodex.path)
        }
        try await Task.sleep(nanoseconds: 120_000_000)
        check(harness.isCodexSwitching, "Switch must hold isCodexSwitching == true across flock wait so proxy enable gates refuse")
        try check(try Data(contentsOf: liveAuth) == liveBeforeProxyRace && CodexConfigManager.shared.restoreCount == 0,
                  "Switch must not touch config or auth.json while flock is held")
        proxyEnabledFlag = true
        _ = flock(lockFD, LOCK_UN)
        _ = Darwin.close(lockFD)
        var proxyRaceCode: String?
        do {
            try await switchTask.value
        } catch let error as ProviderError {
            proxyRaceCode = error.code
        }
        check(proxyRaceCode == "proxy_deactivation_failed"
              && !harness.isCodexSwitching
              && CodexConfigManager.shared.restoreCount == 0,
              "Switch must fail closed with proxy_deactivation_failed inside lock when proxy becomes active/busy during flock wait (code=\(String(describing: proxyRaceCode)), restores=\(CodexConfigManager.shared.restoreCount))")
        try check(try Data(contentsOf: liveAuth) == liveBeforeProxyRace, "Live auth.json must remain untouched when proxy re-activates during lock wait")

        var reapplyProxyCode: String?
        do {
            try await harness.reapplySlice(selected: ActivationTarget(authFileURL: managedA, expectedIdentity: identityA), testCodexDir: dotCodex.path)
        } catch let error as ProviderError {
            reapplyProxyCode = error.code
        }
        check(reapplyProxyCode == "proxy_deactivation_failed" && CodexConfigManager.shared.restoreCount == 0,
              "reapplySlice must also fail closed inside lock when proxy is active/busy")

        // Step 7c (§7.2): Opening MenuBar (detectActiveCodexAccount) while proxy enable is hung/busy (not yet owning route)
        // must preserve active ID, persisted value, and restart target if enable later fails;
        // once proxy genuinely acquires the route, subscription loses active badge & restart target.
        harness.testAuthPath = liveAuth.path
        let targetB = ActivationHarness.CodexRestartTargetCandidate(
            activeKey: identityB.key,
            authFileURL: managedB,
            expectedIdentity: identityB,
            email: identityB.email,
            accountId: identityB.accountId
        )
        harness.activeProviderAccountIds["codex"] = identityB.key
        harness.persistActiveIds()
        harness.lastActivatedCodexTarget = targetB
        proxyEnabledFlag = false
        proxyBusyInEnable = true
        harness.detectActiveCodexAccount()
        let restartWhileBusy = ActivationHarness.selectCodexRestartTarget(
            lastActivated: harness.lastActivatedCodexTarget,
            currentActiveKey: harness.activeProviderAccountIds["codex"],
            fallback: nil
        )
        check(harness.activeProviderAccountIds["codex"] == identityB.key
              && harness.persistedActiveIds["codex"] == identityB.key
              && harness.lastActivatedCodexTarget == targetB
              && restartWhileBusy == targetB,
              "Busy-not-active proxy must preserve active ID, persisted state, and restart target during detectActiveCodexAccount")
        // Enable fails -> proxy returns to idle (not enabled, not busy); selection & restart target stay intact without re-detecting.
        proxyBusyInEnable = false
        let restartAfterFailedEnable = ActivationHarness.selectCodexRestartTarget(
            lastActivated: harness.lastActivatedCodexTarget,
            currentActiveKey: harness.activeProviderAccountIds["codex"],
            fallback: nil
        )
        check(harness.activeProviderAccountIds["codex"] == identityB.key
              && harness.persistedActiveIds["codex"] == identityB.key
              && restartAfterFailedEnable == targetB,
              "Failed proxy enable must leave active subscription ID, persisted value, and restart target intact")
        // Proxy genuinely owns route -> clears active badge, persisted value, and restart target.
        proxyEnabledFlag = true
        harness.detectActiveCodexAccount()
        let restartWhileProxyOwns = ActivationHarness.selectCodexRestartTarget(
            lastActivated: harness.lastActivatedCodexTarget,
            currentActiveKey: harness.activeProviderAccountIds["codex"],
            fallback: nil
        )
        check(harness.activeProviderAccountIds["codex"] == nil
              && harness.persistedActiveIds["codex"] == nil
              && harness.lastActivatedCodexTarget == nil
              && restartWhileProxyOwns == nil,
              "Once proxy truly owns the Codex route, detectActiveCodexAccount must clear active ID, persisted state, and restart target")
        // Also verify markCodexSubscriptionInactiveForProxy clears state immediately on proxy ownership transfer.
        harness.activeProviderAccountIds["codex"] = identityB.key
        harness.persistActiveIds()
        harness.lastActivatedCodexTarget = targetB
        harness.markCodexSubscriptionInactiveForProxy()
        check(harness.activeProviderAccountIds["codex"] == nil
              && harness.persistedActiveIds["codex"] == nil
              && harness.lastActivatedCodexTarget == nil,
              "markCodexSubscriptionInactiveForProxy must clear active ID, persisted value, and restart target on proxy takeover")
        harness.deactivateCodexProxyBeforeSwitch = nil
        harness.isCodexProxyActive = nil
        harness.isCodexProxyBusy = nil
    }

    /// 3a: Ephemeral login temp dirs are never persisted in sourcePath, stale temp paths are stripped, durable sourcePath is kept across re-login.
    static func testEphemeralSourcePathAndReLoginPreservation(root: URL, fm: FileManager) throws {
        let loginTemp = fm.temporaryDirectory
            .appendingPathComponent("aiusage-codex-login-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("auth.json")
            .path
        check(AccountCredentialStore.isEphemeralTemporaryAuthPath(loginTemp), "Login coordinator temp path must be flagged ephemeral")
        check(AccountCredentialStore.persistentSourcePath(from: loginTemp) == nil, "Ephemeral login temp path must not be stored as sourcePath")
        check(AccountCredentialStore.isEphemeralTemporaryAuthPath("/tmp/aiusage-codex-login-abc/auth.json"), "/tmp codex login dir must be flagged ephemeral")
        check(AccountCredentialStore.persistentSourcePath(from: "/Users/example/.codex/auth.json") == "/Users/example/.codex/auth.json",
              "Durable sourcePath must be preserved")

        let store = AccountStore.shared
        AccountCredentialStore.shared.credentials = []
        SecureAccountVault.shared.accounts = []
        defer {
            AccountCredentialStore.shared.credentials = []
            SecureAccountVault.shared.accounts = []
        }

        func codexUsage(account: String, user: String, email: String) -> ProviderUsage {
            var usage = ProviderUsage(provider: "codex", label: "Codex")
            usage.usageAccountId = account
            usage.accountEmail = email
            usage.accountPlan = "Plus"
            usage.extra["userId"] = AnyCodable(user)
            return usage
        }

        let managedA = root.appendingPathComponent("relogin-a.json")
        try Data("{}".utf8).write(to: managedA)

        // Old broken credential had an ephemeral temp sourcePath recorded.
        let initialWithTemp = AccountCredential(
            id: "cred-relogin",
            providerId: "codex",
            accountLabel: "user@example.invalid",
            authMethod: .authFile,
            credential: managedA.path,
            metadata: [
                "accountId": "acct-1",
                "workspaceUserId": "user-1",
                "sourcePath": loginTemp
            ]
        )
        _ = try store.registerAuthenticatedCredential(
            initialWithTemp,
            usage: codexUsage(account: "acct-1", user: "user-1", email: "user@example.invalid"),
            note: nil,
            providerDisplayTitle: "Codex",
            insertImmediateProviderData: { _, _, _, _ in },
            ensureProviderSelected: { _ in }
        )

        // Re-login with empty incoming sourcePath (ephemeral filtered out) cleans stale ephemeral sourcePath.
        let reloginEmptySource = AccountCredential(
            id: "cred-relogin-2",
            providerId: "codex",
            accountLabel: "user@example.invalid",
            authMethod: .authFile,
            credential: managedA.path,
            metadata: [
                "accountId": "acct-1",
                "workspaceUserId": "user-1",
                "sourcePath": ""
            ]
        )
        _ = try store.registerAuthenticatedCredential(
            reloginEmptySource,
            usage: codexUsage(account: "acct-1", user: "user-1", email: "user@example.invalid"),
            note: nil,
            providerDisplayTitle: "Codex",
            insertImmediateProviderData: { _, _, _, _ in },
            ensureProviderSelected: { _ in }
        )
        let savedAfterClean = AccountCredentialStore.shared.loadCredentials(for: "codex").first
        check(savedAfterClean?.metadata["sourcePath"] == "", "Old ephemeral temp sourcePath must be cleared on re-login")

        // Next, import/re-connect with durable ~/.codex/auth.json, then re-login via isolated login dir (incoming "").
        let durableConnect = AccountCredential(
            id: savedAfterClean!.id,
            providerId: "codex",
            accountLabel: "user@example.invalid",
            authMethod: .authFile,
            credential: managedA.path,
            metadata: [
                "accountId": "acct-1",
                "workspaceUserId": "user-1",
                "sourcePath": "/Users/example/.codex/auth.json"
            ]
        )
        _ = try store.registerAuthenticatedCredential(
            durableConnect,
            usage: codexUsage(account: "acct-1", user: "user-1", email: "user@example.invalid"),
            note: nil,
            providerDisplayTitle: "Codex",
            insertImmediateProviderData: { _, _, _, _ in },
            ensureProviderSelected: { _ in }
        )
        _ = try store.registerAuthenticatedCredential(
            reloginEmptySource,
            usage: codexUsage(account: "acct-1", user: "user-1", email: "user@example.invalid"),
            note: nil,
            providerDisplayTitle: "Codex",
            insertImmediateProviderData: { _, _, _, _ in },
            ensureProviderSelected: { _ in }
        )
        let preserved = AccountCredentialStore.shared.loadCredentials(for: "codex").first?.metadata["sourcePath"]
        check(preserved == "/Users/example/.codex/auth.json", "Re-login with filtered ephemeral sourcePath must preserve existing durable sourcePath")
    }

    /// 3b: CodexProvider heals & recovers from homeDirectory/.codex/auth.json(.bak) even when sourcePath is nil or points to deleted temp dir.
    static func testProviderHealsAndRecoversWithoutSourcePath(root: URL, fm: FileManager) async throws {
        let home = root.appendingPathComponent("home-recovery", isDirectory: true)
        let dotCodex = home.appendingPathComponent(".codex", isDirectory: true)
        let cpaDir = home.appendingPathComponent("cpa", isDirectory: true)
        try fm.createDirectory(at: dotCodex, withIntermediateDirectories: true)
        try fm.createDirectory(at: cpaDir, withIntermediateDirectories: true)

        CodexLinkedCredentialCopies.resetForTesting()
        CodexLinkedCredentialCopies.registerDirectory(cpaDir)
        StubURLProtocol.install(hosts: ["chatgpt.com", "auth.openai.com"])
        defer {
            StubURLProtocol.uninstall()
            CodexLinkedCredentialCopies.resetForTesting()
        }

        let usageURL = "https://chatgpt.com/backend-api/wham/usage"
        let oauthURL = "https://auth.openai.com/oauth/token"
        let now = Int(Date().timeIntervalSince1970)
        let iso: (Int) -> String = { SharedFormatters.iso8601String(from: Date(timeIntervalSince1970: Double($0))) }

        let aStale = try authPayload(account: "ws-recovery", user: "user-A", email: "a@example.invalid", refresh: "rt-stale", iat: now - 500, lastRefresh: iso(now - 500))
        let aFresh = try authPayload(account: "ws-recovery", user: "user-A", email: "a@example.invalid", refresh: "rt-live-bak", iat: now - 10, lastRefresh: iso(now - 10))
        let bForeign = try authPayload(account: "ws-recovery", user: "user-B", email: "b@example.invalid", refresh: "rt-foreign-B", iat: now, lastRefresh: iso(now))

        let managedA = home.appendingPathComponent("managed-a.json")
        let cpaA = cpaDir.appendingPathComponent("aiusage-codex-a.json")
        let liveAuth = dotCodex.appendingPathComponent("auth.json")
        let liveBak = dotCodex.appendingPathComponent("auth.json.bak")

        try aStale.data.write(to: managedA)
        try cpaPayload(account: "ws-recovery", user: "user-A", email: "a@example.invalid", ownerCredentialId: "cred-rec-A", refresh: "rt-cpa-stale", iat: now - 600, lastRefresh: iso(now - 600))
            .write(to: cpaA)
        try bForeign.data.write(to: liveAuth)
        try aFresh.data.write(to: liveBak)
        let liveAuthBefore = try Data(contentsOf: liveAuth)

        StubURLProtocol.respond(usageURL) { req in
            if req.headers["Authorization"] == "Bearer \(aFresh.access)" {
                return (200, #"{"plan_type":"plus"}"#)
            }
            return (401, "{}")
        }
        StubURLProtocol.respond(oauthURL, status: 400, body: #"{"error":"refresh_token_reused"}"#)

        let credDeletedSource = AccountCredential(
            id: "cred-rec-A",
            providerId: "codex",
            authMethod: .authFile,
            credential: managedA.path,
            metadata: [
                "accountId": "ws-recovery",
                "workspaceUserId": "user-A",
                "sourcePath": "/var/folders/deleted/aiusage-codex-login-dead/auth.json"
            ]
        )

        let provider = CodexProvider(homeDirectory: home.path)
        _ = try await provider.fetchUsage(with: credDeletedSource)

        try check(try refreshToken(at: managedA) == "rt-live-bak", "Managed copy must heal from .codex/auth.json.bak when sourcePath is deleted temp dir")
        try check(try refreshToken(at: cpaA) == "rt-live-bak", "Linked CPA copy must also heal alongside managed copy")
        try check(try Data(contentsOf: liveAuth) == liveAuthBefore, "Foreign .codex/auth.json must never be modified or adopted")

        // Direct recoverFromSourceAndRead check: managed copy without refresh_token gets 401 and has nil sourcePath,
        // yet rescues from homeDirectory/.codex/auth.json.bak.
        let managedNoRefresh = home.appendingPathComponent("managed-no-refresh.json")
        let noRefreshAccess = try jwt([
            "iat": now - 500,
            "exp": now + 86_400,
            "email": "a@example.invalid",
            "https://api.openai.com/auth": [
                "chatgpt_account_id": "ws-recovery",
                "chatgpt_user_id": "user-A"
            ]
        ])
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt",
            "last_refresh": iso(now - 500),
            "tokens": [
                "account_id": "ws-recovery",
                "access_token": noRefreshAccess,
                "id_token": noRefreshAccess
            ]
        ], options: [.sortedKeys]).write(to: managedNoRefresh)
        let credNoSource = AccountCredential(
            id: "cred-rec-no-rt",
            providerId: "codex",
            authMethod: .authFile,
            credential: managedNoRefresh.path,
            metadata: ["accountId": "ws-recovery", "workspaceUserId": "user-A"]
        )
        _ = try await provider.fetchUsage(with: credNoSource)
        try check(try refreshToken(at: managedNoRefresh) == "rt-live-bak", "recoverFromSourceAndRead must rescue from .codex/auth.json.bak even when sourcePath is nil")

        // Equal-iat tie-break: explicit no-refresh source at exact same second yields to .codex/auth.json.bak with valid refresh_token.
        let sameSecondNoRefresh = try jwt([
            "jti": "same-second-explicit-no-rt",
            "iat": now - 10,
            "exp": (now - 10) + 86_400,
            "email": "a@example.invalid",
            "https://api.openai.com/auth": [
                "chatgpt_account_id": "ws-recovery",
                "chatgpt_user_id": "user-A"
            ]
        ])
        let sameSecondExplicit = home.appendingPathComponent("same-second-explicit.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt",
            "last_refresh": iso(now - 10),
            "tokens": [
                "account_id": "ws-recovery",
                "access_token": sameSecondNoRefresh,
                "id_token": sameSecondNoRefresh
            ]
        ], options: [.sortedKeys]).write(to: sameSecondExplicit)
        let tiedManaged = home.appendingPathComponent("managed-tied.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt",
            "last_refresh": iso(now - 500),
            "tokens": [
                "account_id": "ws-recovery",
                "access_token": noRefreshAccess,
                "id_token": noRefreshAccess
            ]
        ], options: [.sortedKeys]).write(to: tiedManaged)
        let credTied = AccountCredential(
            id: "cred-rec-tied",
            providerId: "codex",
            authMethod: .authFile,
            credential: tiedManaged.path,
            metadata: [
                "accountId": "ws-recovery",
                "workspaceUserId": "user-A",
                "sourcePath": sameSecondExplicit.path
            ]
        )
        StubURLProtocol.respond(usageURL) { req in
            req.headers["Authorization"] == "Bearer \(aFresh.access)" ? (200, #"{"plan_type":"plus"}"#) : (401, "{}")
        }
        _ = try await provider.fetchUsage(with: credTied)
        try check(try refreshToken(at: tiedManaged) == "rt-live-bak", "Equal-iat tie-break in recoverFromSourceAndRead must prefer candidate with refreshToken")

        // Equal-iat reverse case: explicit usable access token (without refresh_token) must NOT be displaced by a
        // known-rejected access token in .codex/auth.json.bak even when .bak also carries a refresh_token.
        let equalIat = now - 5
        let rejectedAccess = try jwt([
            "jti": "equal-iat-rejected",
            "iat": equalIat,
            "exp": equalIat + 86_400,
            "email": "a@example.invalid",
            "https://api.openai.com/auth": [
                "chatgpt_account_id": "ws-recovery",
                "chatgpt_user_id": "user-A"
            ]
        ])
        let goodAccessNoRT = try jwt([
            "jti": "equal-iat-good-no-rt",
            "iat": equalIat,
            "exp": equalIat + 86_400,
            "email": "a@example.invalid",
            "https://api.openai.com/auth": [
                "chatgpt_account_id": "ws-recovery",
                "chatgpt_user_id": "user-A"
            ]
        ])
        let revManaged = home.appendingPathComponent("managed-rev-tied.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt",
            "last_refresh": iso(equalIat),
            "tokens": [
                "account_id": "ws-recovery",
                "access_token": rejectedAccess,
                "id_token": rejectedAccess
            ]
        ], options: [.sortedKeys]).write(to: revManaged)
        let revExplicit = home.appendingPathComponent("explicit-good-no-rt.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt",
            "last_refresh": iso(equalIat),
            "tokens": [
                "account_id": "ws-recovery",
                "access_token": goodAccessNoRT,
                "id_token": goodAccessNoRT
            ]
        ], options: [.sortedKeys]).write(to: revExplicit)
        let savedLiveBak = try Data(contentsOf: liveBak)
        defer { try? savedLiveBak.write(to: liveBak, options: .atomic) }
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt",
            "last_refresh": iso(equalIat),
            "tokens": [
                "account_id": "ws-recovery",
                "access_token": rejectedAccess,
                "refresh_token": "rt-consumed-bak",
                "id_token": rejectedAccess
            ]
        ], options: [.sortedKeys]).write(to: liveBak)
        let revCred = AccountCredential(
            id: "cred-rec-rev-tied",
            providerId: "codex",
            authMethod: .authFile,
            credential: revManaged.path,
            metadata: [
                "accountId": "ws-recovery",
                "workspaceUserId": "user-A",
                "sourcePath": revExplicit.path
            ]
        )
        StubURLProtocol.respond(usageURL) { req in
            req.headers["Authorization"] == "Bearer \(goodAccessNoRT)" ? (200, #"{"plan_type":"plus"}"#) : (401, "{}")
        }
        _ = try await provider.fetchUsage(with: revCred)
        let revHealed = try CodexProvider(homeDirectory: home.path).loadCredentials(from: revManaged.path)
        check(revHealed.accessToken == goodAccessNoRT,
              "Equal-iat recovery must prefer usable access_token over known-rejected access_token even if rejected candidate has refresh_token")

        // Preserves workspace_mismatch when explicit sourcePath is foreign and no matching .codex fallback exists.
        try? fm.removeItem(at: liveBak)
        let foreignOnlyCred = AccountCredential(
            id: "cred-rec-mismatch",
            providerId: "codex",
            authMethod: .authFile,
            credential: managedNoRefresh.path,
            metadata: [
                "accountId": "ws-recovery",
                "workspaceUserId": "user-A",
                "sourcePath": liveAuth.path
            ]
        )
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt",
            "last_refresh": iso(now - 500),
            "tokens": [
                "account_id": "ws-recovery",
                "access_token": noRefreshAccess,
                "id_token": noRefreshAccess
            ]
        ], options: [.sortedKeys]).write(to: managedNoRefresh)
        var gotWorkspaceMismatch = false
        do {
            _ = try await provider.fetchUsage(with: foreignOnlyCred)
        } catch let error as ProviderError {
            gotWorkspaceMismatch = (error.code == "workspace_mismatch")
        }
        check(gotWorkspaceMismatch, "Explicit foreign sourcePath without matching .codex fallback must still report workspace_mismatch")
    }

    /// 8a–8f: Identity-changing switch clears OpenAI/ChatGPT cookies across all three Desktop stores
    /// (preserving 3rd-party cookies, unrelated partitions, symlinks, and archives), fails closed on SQLite errors,
    /// tightens 0644 managed auth copies to 0600 (surfacing redacted permission diagnostics), and preserves cookies on B -> B.
    @MainActor
    static func testDesktopCookieIsolationAndPermissionTightening(root: URL, fm: FileManager) async throws {
        func execSQL(_ dbPath: String, _ sql: String) {
            var db: OpaquePointer?
            check(sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK && db != nil,
                  "Test must open SQLite DB at \(dbPath)")
            defer { if let db { sqlite3_close(db) } }
            check(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK, "SQL exec failed on \(dbPath): \(sql)")
        }
        func countCookies(_ dbPath: String, whereClause: String) -> Int {
            var db: OpaquePointer?
            check(sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK && db != nil,
                  "Test must open SQLite DB at \(dbPath)")
            defer { if let db { sqlite3_close(db) } }
            var stmt: OpaquePointer?
            let q = "SELECT COUNT(*) FROM cookies WHERE \(whereClause)"
            check(sqlite3_prepare_v2(db, q, -1, &stmt, nil) == SQLITE_OK && stmt != nil, "Prepare failed: \(q)")
            defer { sqlite3_finalize(stmt) }
            check(sqlite3_step(stmt) == SQLITE_ROW, "Step failed: \(q)")
            return Int(sqlite3_column_int(stmt, 0))
        }
        func seedCookies(_ dbPath: String) {
            execSQL(dbPath, """
                CREATE TABLE IF NOT EXISTS cookies(host_key TEXT NOT NULL, name TEXT NOT NULL, value TEXT NOT NULL);
                DELETE FROM cookies;
                INSERT INTO cookies(host_key, name, value) VALUES
                    ('.chatgpt.com', '_puid', 'old-puid'),
                    ('.chatgpt.com', 'oai-sc', 'old-sc'),
                    ('.chatgpt.com', '_devicecheck', 'old-dc'),
                    ('.openai.com', '_cfuvid', 'old-cfuvid'),
                    ('chatgpt.com', '__cflb', 'old-cflb'),
                    ('.chatgpt-team.site', 'session', 'old-team'),
                    ('github.com', '_gh_sess', 'keep-me');
                """)
        }
        func fileMode(_ url: URL) throws -> Int {
            let attrs = try fm.attributesOfItem(atPath: url.path)
            return ((attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o777
        }

        let cookieHome = root.appendingPathComponent("cookie-home", isDirectory: true)
        let dotCodex = cookieHome.appendingPathComponent(".codex", isDirectory: true)
        let managedDir = cookieHome.appendingPathComponent("AuthImports/codex", isDirectory: true)
        let appSupportCodex = cookieHome.appendingPathComponent("Library/Application Support/Codex", isDirectory: true)
        let defaultCookies = appSupportCodex.appendingPathComponent("Default/Cookies")
        let browserCookies = appSupportCodex.appendingPathComponent("codex-browser-app/Cookies")
        let nestedBrowserCookies = appSupportCodex.appendingPathComponent("Default/Partitions/codex-browser-app/Cookies")
        let mcpSandboxCookies = appSupportCodex.appendingPathComponent("Default/Partitions/codex-mcp-app-sandbox%3Ashared/Cookies")
        let archiveDir = cookieHome.appendingPathComponent("Library/Application Support/AIUsage/CLIProxyAPI/auth", isDirectory: true)
        try fm.createDirectory(at: dotCodex, withIntermediateDirectories: true)
        try fm.createDirectory(at: managedDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: defaultCookies.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: browserCookies.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: nestedBrowserCookies.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: mcpSandboxCookies.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: archiveDir, withIntermediateDirectories: true)

        seedCookies(defaultCookies.path)
        seedCookies(browserCookies.path)
        seedCookies(nestedBrowserCookies.path)
        seedCookies(mcpSandboxCookies.path)

        let now = Int(Date().timeIntervalSince1970)
        let iso: (Int) -> String = { SharedFormatters.iso8601String(from: Date(timeIntervalSince1970: Double($0))) }
        let payloadA = try authPayload(account: "acct-ck-A", user: "user-ck-A", email: "a-ck@example.invalid", refresh: "rt-ck-A", iat: now - 60, lastRefresh: iso(now - 60))
        let payloadB = try authPayload(account: "acct-ck-B", user: "user-ck-B", email: "b-ck@example.invalid", refresh: "rt-ck-B", iat: now - 30, lastRefresh: iso(now - 30))
        let managedB = managedDir.appendingPathComponent("b-0644.json")
        let liveAuth = dotCodex.appendingPathComponent("auth.json")
        try payloadA.data.write(to: liveAuth)
        try payloadB.data.write(to: managedB)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: managedB.path)

        let identityB = CodexAccountIdentity(accountId: "acct-ck-B", userId: "user-ck-B", email: "b-ck@example.invalid")
        let harness = ActivationHarness()
        AccountCredentialStore.shared.credentials = []
        defer { AccountCredentialStore.shared.credentials = [] }

        // 8a: Switch A -> B clears OpenAI/ChatGPT cookies across all three Desktop stores, preserves github.com + MCP sandbox, and tightens B to 0600.
        try await harness.activateSlice(selected: ActivationTarget(authFileURL: managedB, expectedIdentity: identityB), testCodexDir: dotCodex.path)
        for (label, db) in [("Default", defaultCookies), ("codex-browser-app", browserCookies), ("Default/Partitions/codex-browser-app", nestedBrowserCookies)] {
            check(countCookies(db.path, whereClause: "host_key LIKE '%chatgpt%' OR host_key LIKE '%openai%'") == 0,
                  "8a: \(label)/Cookies OpenAI/ChatGPT cookies must be cleared on A -> B switch")
            check(countCookies(db.path, whereClause: "host_key = 'github.com'") == 1,
                  "8a: \(label)/Cookies third-party cookies must be preserved")
        }
        check(countCookies(mcpSandboxCookies.path, whereClause: "host_key LIKE '%chatgpt%' OR host_key LIKE '%openai%'") == 6
              && countCookies(mcpSandboxCookies.path, whereClause: "host_key = 'github.com'") == 1,
              "8a: Unrelated MCP sandbox partition cookies must remain completely untouched")
        try check(try fileMode(managedB) == 0o600 && harness.lastCodexPermissionDiagnostic == nil,
                  "8a: Legacy 0644 managed auth file must be tightened to 0600 with nil permission diagnostic")

        // 8b: Same-account B -> B restart via reapplySlice preserves OpenAI cookies across all three stores.
        seedCookies(defaultCookies.path)
        seedCookies(browserCookies.path)
        seedCookies(nestedBrowserCookies.path)
        try await harness.reapplySlice(selected: ActivationTarget(authFileURL: managedB, expectedIdentity: identityB), testCodexDir: dotCodex.path)
        for (label, db) in [("Default", defaultCookies), ("codex-browser-app", browserCookies), ("Default/Partitions/codex-browser-app", nestedBrowserCookies)] {
            check(countCookies(db.path, whereClause: "host_key = '.chatgpt.com' AND name = '_puid'") == 1,
                  "8b: Same-account restart must preserve existing \(label) Codex Desktop cookies")
        }

        // 8c: Symlinked Cookies / nested partition / sidecars and legacy CPA archive paths must fail closed
        // with codex_cookie_store_unsafe without touching external targets, archive files, or outgoing cookies.
        let symlinkHome = root.appendingPathComponent("cookie-symlink-home", isDirectory: true)
        let symDotCodex = symlinkHome.appendingPathComponent(".codex", isDirectory: true)
        let symDefaultDir = symlinkHome.appendingPathComponent("Library/Application Support/Codex/Default", isDirectory: true)
        let symBrowserDir = symlinkHome.appendingPathComponent("Library/Application Support/Codex/codex-browser-app", isDirectory: true)
        let symNestedDir = symlinkHome.appendingPathComponent("Library/Application Support/Codex/Default/Partitions/codex-browser-app", isDirectory: true)
        let symArchiveDir = symlinkHome.appendingPathComponent("Library/Application Support/AIUsage/CLIProxyAPI/auth", isDirectory: true)
        try fm.createDirectory(at: symDotCodex, withIntermediateDirectories: true)
        try fm.createDirectory(at: symDefaultDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: symBrowserDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: symNestedDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: symArchiveDir, withIntermediateDirectories: true)

        let externalCookies = root.appendingPathComponent("external-cookies.sqlite")
        seedCookies(externalCookies.path)
        let symCookies = symDefaultDir.appendingPathComponent("Cookies")
        try fm.createSymbolicLink(at: symCookies, withDestinationURL: externalCookies)

        let externalNestedCookies = root.appendingPathComponent("external-nested-cookies.sqlite")
        seedCookies(externalNestedCookies.path)
        let symNestedCookies = symNestedDir.appendingPathComponent("Cookies")
        try fm.createSymbolicLink(at: symNestedCookies, withDestinationURL: externalNestedCookies)

        let browserWalDB = symBrowserDir.appendingPathComponent("Cookies")
        seedCookies(browserWalDB.path)
        let browserWalBytesBefore = try Data(contentsOf: browserWalDB)
        let archiveWalTarget = symArchiveDir.appendingPathComponent("wal-target")
        let archiveWalBytes = Data("archive-wal".utf8)
        try archiveWalBytes.write(to: archiveWalTarget)
        try fm.createSymbolicLink(atPath: browserWalDB.path + "-wal", withDestinationPath: archiveWalTarget.path)

        var directUnsafeCode: String?
        do {
            _ = try CodexCredentialPolicy.clearCodexDesktopSessionCookies(forCodexDir: symDotCodex.path, homeDirectory: symlinkHome.path)
        } catch let error as ProviderError {
            directUnsafeCode = error.code
            check(!error.message.contains("/") && !error.message.contains("Cookies"),
                  "8c: codex_cookie_store_unsafe error must stay redacted")
        }
        check(directUnsafeCode == "codex_cookie_store_unsafe",
              "8c: Symlinked Cookies and archive-backed WAL sidecars must throw codex_cookie_store_unsafe (got \(String(describing: directUnsafeCode)))")
        check(countCookies(externalCookies.path, whereClause: "host_key LIKE '%chatgpt%'") == 5
              && countCookies(externalNestedCookies.path, whereClause: "host_key LIKE '%chatgpt%'") == 5,
              "8c: External symlink target Cookies DBs (Default & nested partition) must remain untouched")
        let walDBUnchanged = try Data(contentsOf: browserWalDB) == browserWalBytesBefore
        let walTargetUnchanged = try Data(contentsOf: archiveWalTarget) == archiveWalBytes
        check(walDBUnchanged && walTargetUnchanged,
              "8c: Cookies DB with symlinked WAL sidecar and archive WAL target must remain byte-for-byte untouched")

        // Activation-level refusal: valid Default/Cookies + symlinked nested partition must abort A -> B before any cookie or auth mutation.
        let symLiveAuth = symDotCodex.appendingPathComponent("auth.json")
        let symLiveBak = symDotCodex.appendingPathComponent("auth.json.bak")
        try payloadA.data.write(to: symLiveAuth)
        try? fm.removeItem(at: symLiveBak)
        try? fm.removeItem(at: symCookies)
        seedCookies(symCookies.path)
        try? fm.removeItem(at: browserWalDB)
        try? fm.removeItem(atPath: browserWalDB.path + "-wal")

        var actSymlinkCode: String?
        do {
            try await harness.activateSlice(selected: ActivationTarget(authFileURL: managedB, expectedIdentity: identityB), testCodexDir: symDotCodex.path)
        } catch let error as ProviderError {
            actSymlinkCode = error.code
        }
        try check(actSymlinkCode == "codex_cookie_store_unsafe"
                  && refreshToken(at: symLiveAuth) == "rt-ck-A"
                  && !fm.fileExists(atPath: symLiveBak.path)
                  && countCookies(symCookies.path, whereClause: "host_key LIKE '%chatgpt%' OR host_key LIKE '%openai%'") == 6
                  && countCookies(externalNestedCookies.path, whereClause: "host_key LIKE '%chatgpt%'") == 5,
                  "8c: Activation with symlinked nested store must fail with codex_cookie_store_unsafe and keep Default outgoing cookies + auth.json + symlink target untouched")

        // Activation-level archive-backed -wal sidecar refusal on top-level browser store keeps Default outgoing cookies + auth.json + archive target untouched.
        try? fm.removeItem(at: symNestedCookies)
        seedCookies(browserWalDB.path)
        let browserWalBeforeAct = try Data(contentsOf: browserWalDB)
        try fm.createSymbolicLink(atPath: browserWalDB.path + "-wal", withDestinationPath: archiveWalTarget.path)
        var actSidecarCode: String?
        do {
            try await harness.activateSlice(selected: ActivationTarget(authFileURL: managedB, expectedIdentity: identityB), testCodexDir: symDotCodex.path)
        } catch let error as ProviderError {
            actSidecarCode = error.code
        }
        try check(actSidecarCode == "codex_cookie_store_unsafe"
                  && refreshToken(at: symLiveAuth) == "rt-ck-A"
                  && !fm.fileExists(atPath: symLiveBak.path)
                  && countCookies(symCookies.path, whereClause: "host_key LIKE '%chatgpt%' OR host_key LIKE '%openai%'") == 6
                  && Data(contentsOf: browserWalDB) == browserWalBeforeAct
                  && Data(contentsOf: archiveWalTarget) == archiveWalBytes,
                  "8c: Activation with archive-backed -wal sidecar must fail with codex_cookie_store_unsafe and keep Default cookies + auth + archive WAL target untouched")

        let archiveAuth = symArchiveDir.appendingPathComponent("legacy-archive.json")
        try Data("{}".utf8).write(to: archiveAuth)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: archiveAuth.path)
        let archivePermResult = CodexCredentialPolicy.tightenPrivateAuthFilePermissionsIfNeeded(at: archiveAuth, homeDirectory: symlinkHome.path)
        try check(archivePermResult == .skipped && fileMode(archiveAuth) == 0o644,
                  "8c: Legacy CPA archive file must return .skipped and remain untouched (0644)")

        let permTarget = root.appendingPathComponent("perm-symlink-target.json")
        try Data("{}".utf8).write(to: permTarget)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: permTarget.path)
        let permLink = root.appendingPathComponent("perm-symlink.json")
        try fm.createSymbolicLink(at: permLink, withDestinationURL: permTarget)
        let symlinkPermResult = CodexCredentialPolicy.tightenPrivateAuthFilePermissionsIfNeeded(at: permLink, homeDirectory: symlinkHome.path)
        try check(symlinkPermResult == .skipped && fileMode(permTarget) == 0o644,
                  "8c: tightenPrivateAuthFilePermissionsIfNeeded must return .skipped and never follow symlinks")

        // 8d: Non-.codex directory guard returns 0 immediately.
        let customDir = cookieHome.appendingPathComponent("custom-codex-dir", isDirectory: true)
        try fm.createDirectory(at: customDir, withIntermediateDirectories: true)
        seedCookies(defaultCookies.path)
        let nonDotCodexCleared = try CodexCredentialPolicy.clearCodexDesktopSessionCookies(forCodexDir: customDir.path, homeDirectory: cookieHome.path)
        check(nonDotCodexCleared == 0 && countCookies(defaultCookies.path, whereClause: "host_key = '.chatgpt.com' AND name = '_puid'") == 1,
              "8d: Non-.codex directory must not touch Desktop cookies")

        // 8e-1: Busy last SQLite store fails closed before publishing auth.json AND rolls back earlier stores (zero outgoing cookies deleted), then retry succeeds.
        let managedBusyA = managedDir.appendingPathComponent("a-busy.json")
        let payloadAOld = try authPayload(account: "acct-ck-A", user: "user-ck-A", email: "a-ck@example.invalid", refresh: "rt-ck-A-old", iat: now - 120, lastRefresh: iso(now - 120))
        let payloadAFresh = try authPayload(account: "acct-ck-A", user: "user-ck-A", email: "a-ck@example.invalid", refresh: "rt-ck-A-busy", iat: now - 10, lastRefresh: iso(now - 10))
        try payloadAOld.data.write(to: managedBusyA)
        try payloadAFresh.data.write(to: liveAuth)
        let liveBak = dotCodex.appendingPathComponent("auth.json.bak")
        try? fm.removeItem(at: liveBak)
        AccountCredentialStore.shared.credentials = [
            AccountCredential(
                id: "cred-ck-A",
                providerId: "codex",
                accountLabel: "a-ck@example.invalid",
                authMethod: .authFile,
                credential: managedBusyA.path,
                metadata: ["accountId": "acct-ck-A", "workspaceUserId": "user-ck-A", "accountEmail": "a-ck@example.invalid"]
            )
        ]
        seedCookies(defaultCookies.path)
        seedCookies(browserCookies.path)
        seedCookies(nestedBrowserCookies.path)

        var busyConn: OpaquePointer?
        check(sqlite3_open_v2(nestedBrowserCookies.path, &busyConn, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK && busyConn != nil,
              "8e: Must open writer connection for busy lock test")
        check(sqlite3_exec(busyConn, "BEGIN IMMEDIATE; INSERT INTO cookies(host_key, name, value) VALUES ('lock.invalid', 'k', 'v');", nil, nil, nil) == SQLITE_OK,
              "8e: Must acquire SQLite write transaction lock on nested store")

        var busyThrewSanitized = false
        do {
            try await harness.activateSlice(selected: ActivationTarget(authFileURL: managedB, expectedIdentity: identityB), testCodexDir: dotCodex.path)
        } catch let error as ProviderError {
            busyThrewSanitized = error.code == "codex_cookie_cleanup_failed"
                && !error.message.contains("/")
                && !error.message.contains("Cookies")
                && !error.message.contains("rt-ck")
                && !error.message.contains("@example.invalid")
        }
        check(busyThrewSanitized, "8e: Busy last cookie DB must fail with sanitized codex_cookie_cleanup_failed error")
        if case .failure(let msg) = harness.activationResult {
            check(!msg.contains("/") && !msg.contains("Cookies"), "8e: activationResult failure must stay redacted")
        } else {
            check(false, "8e: activationResult must record .failure on busy cookie cleanup")
        }
        try check(try refreshToken(at: liveAuth) == "rt-ck-A-busy" && !fm.fileExists(atPath: liveBak.path),
                  "8e: Busy cookie DB failure must NOT publish new auth.json or overwrite .bak")
        try check(try refreshToken(at: managedBusyA) == "rt-ck-A-busy",
                  "8e: Outgoing account A's rotated token must still be flushed before cookie cleanup fails")
        for (label, db) in [("Default", defaultCookies), ("codex-browser-app", browserCookies)] {
            check(countCookies(db.path, whereClause: "host_key LIKE '%chatgpt%' OR host_key LIKE '%openai%'") == 6
                  && countCookies(db.path, whereClause: "host_key = 'github.com'") == 1,
                  "8e: Busy last cookie store must roll back \(label) so ZERO outgoing cookies are deleted ([6, 6, 6])")
        }

        _ = sqlite3_exec(busyConn, "ROLLBACK", nil, nil, nil)
        sqlite3_close(busyConn)
        busyConn = nil
        check(countCookies(nestedBrowserCookies.path, whereClause: "host_key LIKE '%chatgpt%' OR host_key LIKE '%openai%'") == 6,
              "8e: Nested store must still retain all 6 outgoing cookies after busy rollback")

        // 8e-2: Failed auth backup (immutable auth.json.bak) must roll back ALL staged cookie deletions, leaving A's auth, .bak, and all 3 cookie stores unchanged, then retry succeeds.
        try Data("{\"foreign\":\"preserved\"}".utf8).write(to: liveBak)
        let bakBytesBefore = try Data(contentsOf: liveBak)
        check(Darwin.chflags(liveBak.path, UInt32(UF_IMMUTABLE)) == 0, "8e-2: Must mark auth.json.bak immutable")
        defer { _ = Darwin.chflags(liveBak.path, 0) }

        var backupFailThrew = false
        do {
            try await harness.activateSlice(selected: ActivationTarget(authFileURL: managedB, expectedIdentity: identityB), testCodexDir: dotCodex.path)
        } catch {
            backupFailThrew = true
        }
        try check(backupFailThrew
                  && refreshToken(at: liveAuth) == "rt-ck-A-busy"
                  && Data(contentsOf: liveBak) == bakBytesBefore,
                  "8e-2: Failed backup write must keep outgoing auth.json and auth.json.bak bytes intact")
        for (label, db) in [("Default", defaultCookies), ("codex-browser-app", browserCookies), ("Default/Partitions/codex-browser-app", nestedBrowserCookies)] {
            check(countCookies(db.path, whereClause: "host_key LIKE '%chatgpt%' OR host_key LIKE '%openai%'") == 6
                  && countCookies(db.path, whereClause: "host_key = 'github.com'") == 1,
                  "8e-2: Failed auth backup must roll back \(label) so ALL outgoing session cookies remain intact")
        }

        check(Darwin.chflags(liveBak.path, 0) == 0, "8e-2: Must clear UF_IMMUTABLE on auth.json.bak")
        try await harness.activateSlice(selected: ActivationTarget(authFileURL: managedB, expectedIdentity: identityB), testCodexDir: dotCodex.path)
        try check(try refreshToken(at: liveAuth) == "rt-ck-B" && refreshToken(at: liveBak) == "rt-ck-A-busy",
                  "8e-2: Retry after clearing immutable .bak must publish B and preserve A in .bak")
        for (label, db) in [("Default", defaultCookies), ("codex-browser-app", browserCookies), ("Default/Partitions/codex-browser-app", nestedBrowserCookies)] {
            check(countCookies(db.path, whereClause: "host_key LIKE '%chatgpt%' OR host_key LIKE '%openai%'") == 0
                  && countCookies(db.path, whereClause: "host_key = 'github.com'") == 1,
                  "8e: Retry after failure must clear \(label) targeted cookies and preserve github.com")
        }

        // Same-account B -> B restart must continue succeeding even while a cookie store is busy.
        seedCookies(browserCookies.path)
        var restartBusyConn: OpaquePointer?
        check(sqlite3_open_v2(browserCookies.path, &restartBusyConn, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK && restartBusyConn != nil,
              "8e: Must open writer connection for same-account restart check")
        check(sqlite3_exec(restartBusyConn, "BEGIN IMMEDIATE; INSERT INTO cookies(host_key, name, value) VALUES ('lock.invalid', 'k', 'v');", nil, nil, nil) == SQLITE_OK,
              "8e: Must hold busy lock on browser store during B -> B restart")
        defer {
            if let restartBusyConn {
                _ = sqlite3_exec(restartBusyConn, "ROLLBACK", nil, nil, nil)
                sqlite3_close(restartBusyConn)
            }
        }
        try await harness.reapplySlice(selected: ActivationTarget(authFileURL: managedB, expectedIdentity: identityB), testCodexDir: dotCodex.path)
        _ = sqlite3_exec(restartBusyConn, "ROLLBACK", nil, nil, nil)
        sqlite3_close(restartBusyConn)
        restartBusyConn = nil
        check(countCookies(browserCookies.path, whereClause: "host_key = '.chatgpt.com' AND name = '_puid'") == 1,
              "8e: Same-account B -> B restart must succeed and preserve cookies even if a cookie DB is busy")

        // 8f: Deterministic fchmod failure on UF_IMMUTABLE readable 0644 credential surfaces redacted errno diagnostic without blocking switch.
        let payloadC = try authPayload(account: "acct-ck-C", user: "user-ck-C", email: "c-ck@example.invalid", refresh: "rt-ck-C", iat: now - 5, lastRefresh: iso(now - 5))
        let managedC = managedDir.appendingPathComponent("c-0644-immutable.json")
        let identityC = CodexAccountIdentity(accountId: "acct-ck-C", userId: "user-ck-C", email: "c-ck@example.invalid")
        try payloadC.data.write(to: managedC)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: managedC.path)
        check(Darwin.chflags(managedC.path, UInt32(UF_IMMUTABLE)) == 0, "8f: Must set UF_IMMUTABLE on synthetic fixture")
        defer { _ = Darwin.chflags(managedC.path, 0) }

        let directImmResult = CodexCredentialPolicy.tightenPrivateAuthFilePermissionsIfNeeded(at: managedC, homeDirectory: cookieHome.path)
        try check(directImmResult == .failed(errno: EPERM) && fileMode(managedC) == 0o644,
                  "8f: Immutable 0644 file must return .failed(errno: EPERM)")

        try await harness.activateSlice(selected: ActivationTarget(authFileURL: managedC, expectedIdentity: identityC), testCodexDir: dotCodex.path)
        let diagActivate = harness.lastCodexPermissionDiagnostic ?? ""
        try check(try refreshToken(at: liveAuth) == "rt-ck-C"
                  && fileMode(managedC) == 0o644
                  && diagActivate.contains("errno \(EPERM)")
                  && !diagActivate.contains("/")
                  && !diagActivate.contains("c-0644")
                  && !diagActivate.contains("@example.invalid"),
                  "8f: Switch with immutable managed auth must surface redacted errno diagnostic without leaking paths/tokens")

        try await harness.reapplySlice(selected: ActivationTarget(authFileURL: managedC, expectedIdentity: identityC), testCodexDir: dotCodex.path)
        let diagReapply = harness.lastCodexPermissionDiagnostic ?? ""
        try check(diagReapply.contains("errno \(EPERM)") && fileMode(managedC) == 0o644,
                  "8f: Reapply with immutable managed auth must surface redacted errno diagnostic")

        check(Darwin.chflags(managedC.path, 0) == 0, "8f: Must clear UF_IMMUTABLE")
        try await harness.reapplySlice(selected: ActivationTarget(authFileURL: managedC, expectedIdentity: identityC), testCodexDir: dotCodex.path)
        try check(try fileMode(managedC) == 0o600 && harness.lastCodexPermissionDiagnostic == nil,
                  "8f: Once mutable again, reapply must tighten to 0600 and clear permission diagnostic")

        // 8g: Pre-existing SQLite reader fails closed before writes; post-prepare late reader is blocked by BEGIN EXCLUSIVE.
        let pendingMarker = dotCodex.appendingPathComponent(".aiusage-cookie-cleanup-pending")
        try? fm.removeItem(at: pendingMarker)
        try payloadA.data.write(to: liveAuth)
        let foreignPayloadC = try authPayload(account: "acct-ck-C", user: "user-ck-C", email: "c-ck@example.invalid", refresh: "rt-ck-C-foreign", iat: now - 5, lastRefresh: iso(now - 5))
        try foreignPayloadC.data.write(to: liveBak)
        seedCookies(defaultCookies.path)
        seedCookies(browserCookies.path)
        seedCookies(nestedBrowserCookies.path)

        var preReaderConn: OpaquePointer?
        check(sqlite3_open_v2(nestedBrowserCookies.path, &preReaderConn, SQLITE_OPEN_READONLY, nil) == SQLITE_OK && preReaderConn != nil,
              "8g: Must open pre-existing SQLite reader connection")
        var preReaderStmt: OpaquePointer?
        check(sqlite3_exec(preReaderConn, "BEGIN;", nil, nil, nil) == SQLITE_OK
              && sqlite3_prepare_v2(preReaderConn, "SELECT COUNT(*) FROM cookies", -1, &preReaderStmt, nil) == SQLITE_OK
              && sqlite3_step(preReaderStmt) == SQLITE_ROW,
              "8g: Pre-existing reader must hold SHARED lock")
        sqlite3_finalize(preReaderStmt)

        var preReaderCode: String?
        do {
            try await harness.activateSlice(selected: ActivationTarget(authFileURL: managedB, expectedIdentity: identityB), testCodexDir: dotCodex.path)
        } catch let error as ProviderError {
            preReaderCode = error.code
        }
        _ = sqlite3_exec(preReaderConn, "ROLLBACK", nil, nil, nil)
        sqlite3_close(preReaderConn)
        preReaderConn = nil
        try check(preReaderCode == "codex_cookie_cleanup_failed"
                  && Data(contentsOf: liveAuth) == payloadA.data
                  && Data(contentsOf: liveBak) == foreignPayloadC.data
                  && !fm.fileExists(atPath: pendingMarker.path),
                  "8g: Pre-existing reader must fail closed before auth/backup mutation or pending marker")

        var lateReaderWasBlocked = false
        CodexConfigManager.shared.onRestore = {
            var lateConn: OpaquePointer?
            guard sqlite3_open_v2(nestedBrowserCookies.path, &lateConn, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
                  let lateConn else {
                lateReaderWasBlocked = true
                return
            }
            defer { sqlite3_close(lateConn) }
            sqlite3_busy_timeout(lateConn, 20)
            var stmt: OpaquePointer?
            let prepRC = sqlite3_prepare_v2(lateConn, "SELECT COUNT(*) FROM cookies", -1, &stmt, nil)
            if prepRC != SQLITE_OK {
                lateReaderWasBlocked = (prepRC == SQLITE_BUSY || prepRC == SQLITE_LOCKED)
                return
            }
            defer { sqlite3_finalize(stmt) }
            let stepRC = sqlite3_step(stmt)
            lateReaderWasBlocked = (stepRC == SQLITE_BUSY || stepRC == SQLITE_LOCKED)
        }
        defer { CodexConfigManager.shared.onRestore = nil }
        try await harness.activateSlice(selected: ActivationTarget(authFileURL: managedB, expectedIdentity: identityB), testCodexDir: dotCodex.path)
        CodexConfigManager.shared.onRestore = nil
        try check(lateReaderWasBlocked
                  && Data(contentsOf: liveAuth) == payloadB.data
                  && countCookies(nestedBrowserCookies.path, whereClause: "host_key LIKE '%chatgpt%' OR host_key LIKE '%openai%'") == 0
                  && !fm.fileExists(atPath: pendingMarker.path),
                  "8g: BEGIN EXCLUSIVE must block post-prepare late reader and commit switch cleanly")

        // 8h (§9 P2): First-store post-prepare COMMIT failure restores BOTH auth.json and foreign auth.json.bak (or removes newly-created .bak).
        let defaultJournal = defaultCookies.path + "-journal"
        defer { _ = Darwin.chflags(defaultJournal, 0) }
        try payloadA.data.write(to: liveAuth)
        try foreignPayloadC.data.write(to: liveBak)
        seedCookies(defaultCookies.path)
        seedCookies(browserCookies.path)
        seedCookies(nestedBrowserCookies.path)

        CodexConfigManager.shared.onRestore = {
            check(fm.fileExists(atPath: defaultJournal), "8h-1: Default Cookies-journal must exist after staged DELETE")
            check(Darwin.chflags(defaultJournal, UInt32(UF_IMMUTABLE)) == 0, "8h-1: Must mark Default Cookies-journal immutable")
        }
        var firstCommitCode: String?
        do {
            try await harness.activateSlice(selected: ActivationTarget(authFileURL: managedB, expectedIdentity: identityB), testCodexDir: dotCodex.path)
        } catch let error as ProviderError {
            firstCommitCode = error.code
        }
        CodexConfigManager.shared.onRestore = nil
        _ = Darwin.chflags(defaultJournal, 0)
        try check(firstCommitCode == "codex_cookie_cleanup_failed"
                  && Data(contentsOf: liveAuth) == payloadA.data
                  && Data(contentsOf: liveBak) == foreignPayloadC.data
                  && !fm.fileExists(atPath: pendingMarker.path),
                  "8h-1: First-store commit failure must restore outgoing A auth AND foreign C auth.json.bak byte-for-byte")
        for (label, db) in [("Default", defaultCookies), ("codex-browser-app", browserCookies), ("Default/Partitions/codex-browser-app", nestedBrowserCookies)] {
            check(countCookies(db.path, whereClause: "host_key LIKE '%chatgpt%' OR host_key LIKE '%openai%'") == 6,
                  "8h-1: First-store commit failure must keep \(label) outgoing cookies intact")
        }

        // 8h-2: Same first-store commit failure when auth.json.bak was previously absent removes the newly-created .bak.
        try? fm.removeItem(at: liveBak)
        CodexConfigManager.shared.onRestore = {
            check(Darwin.chflags(defaultJournal, UInt32(UF_IMMUTABLE)) == 0, "8h-2: Must mark Default Cookies-journal immutable")
        }
        var absentBakCode: String?
        do {
            try await harness.activateSlice(selected: ActivationTarget(authFileURL: managedB, expectedIdentity: identityB), testCodexDir: dotCodex.path)
        } catch let error as ProviderError {
            absentBakCode = error.code
        }
        CodexConfigManager.shared.onRestore = nil
        _ = Darwin.chflags(defaultJournal, 0)
        try check(absentBakCode == "codex_cookie_cleanup_failed"
                  && Data(contentsOf: liveAuth) == payloadA.data
                  && !fm.fileExists(atPath: liveBak.path)
                  && !fm.fileExists(atPath: pendingMarker.path),
                  "8h-2: First-store commit failure with no prior .bak must remove newly-created .bak and restore A")

        // 8i (§9 P1): Last-store partial commit persists pending marker so fresh-instance same-target B retry (Switch & Restart) cleans all stores.
        let nestedJournal = nestedBrowserCookies.path + "-journal"
        defer { _ = Darwin.chflags(nestedJournal, 0) }
        try payloadA.data.write(to: liveAuth)
        try? fm.removeItem(at: liveBak)
        seedCookies(defaultCookies.path)
        seedCookies(browserCookies.path)
        seedCookies(nestedBrowserCookies.path)

        CodexConfigManager.shared.onRestore = {
            check(fm.fileExists(atPath: nestedJournal), "8i: Nested Cookies-journal must exist after staged DELETE")
            check(Darwin.chflags(nestedJournal, UInt32(UF_IMMUTABLE)) == 0, "8i: Must mark nested Cookies-journal immutable")
        }
        var incompleteCode: String?
        do {
            try await harness.activateSlice(selected: ActivationTarget(authFileURL: managedB, expectedIdentity: identityB), testCodexDir: dotCodex.path)
        } catch let error as ProviderError {
            incompleteCode = error.code
        }
        CodexConfigManager.shared.onRestore = nil
        _ = Darwin.chflags(nestedJournal, 0)
        try check(incompleteCode == "codex_cookie_cleanup_incomplete"
                  && Data(contentsOf: liveAuth) == payloadB.data
                  && fm.fileExists(atPath: pendingMarker.path)
                  && fileMode(pendingMarker) == 0o600
                  && countCookies(defaultCookies.path, whereClause: "host_key LIKE '%chatgpt%' OR host_key LIKE '%openai%'") == 0
                  && countCookies(browserCookies.path, whereClause: "host_key LIKE '%chatgpt%' OR host_key LIKE '%openai%'") == 0
                  && countCookies(nestedBrowserCookies.path, whereClause: "host_key LIKE '%chatgpt%' OR host_key LIKE '%openai%'") == 6,
                  "8i: Partial commit failure must persist 0600 pending marker with [0, 0, 6] cookies and B in auth.json")

        // Failed retry while nested store is busy must preserve the pending marker.
        var retryBusyConn: OpaquePointer?
        check(sqlite3_open_v2(nestedBrowserCookies.path, &retryBusyConn, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK && retryBusyConn != nil,
              "8i: Must open writer on nested store for failed retry check")
        check(sqlite3_exec(retryBusyConn, "BEGIN EXCLUSIVE; INSERT INTO cookies(host_key, name, value) VALUES ('lock.invalid', 'k', 'v');", nil, nil, nil) == SQLITE_OK,
              "8i: Must hold exclusive lock on nested store")
        var failedRetryCode: String?
        do {
            let freshFailHarness = ActivationHarness()
            try await freshFailHarness.activateSlice(selected: ActivationTarget(authFileURL: managedB, expectedIdentity: identityB), testCodexDir: dotCodex.path)
        } catch let error as ProviderError {
            failedRetryCode = error.code
        }
        _ = sqlite3_exec(retryBusyConn, "ROLLBACK", nil, nil, nil)
        sqlite3_close(retryBusyConn)
        check(failedRetryCode == "codex_cookie_cleanup_failed"
              && fm.fileExists(atPath: pendingMarker.path)
              && countCookies(nestedBrowserCookies.path, whereClause: "host_key LIKE '%chatgpt%' OR host_key LIKE '%openai%'") == 6,
              "8i: Busy retry must fail closed and retain pending cleanup marker")

        // Fresh-instance same-target B retry via activateSlice must clean nested store and remove pending marker.
        let freshSwitchRetryHarness = ActivationHarness()
        try await freshSwitchRetryHarness.activateSlice(selected: ActivationTarget(authFileURL: managedB, expectedIdentity: identityB), testCodexDir: dotCodex.path)
        for (label, db) in [("Default", defaultCookies), ("codex-browser-app", browserCookies), ("Default/Partitions/codex-browser-app", nestedBrowserCookies)] {
            check(countCookies(db.path, whereClause: "host_key LIKE '%chatgpt%' OR host_key LIKE '%openai%'") == 0
                  && countCookies(db.path, whereClause: "host_key = 'github.com'") == 1,
                  "8i: Fresh-instance switch retry of B must clear \(label) and preserve github.com")
        }
        check(!fm.fileExists(atPath: pendingMarker.path), "8i: Successful switch retry must remove pending cleanup marker")

        // Repeat partial commit and verify fresh-instance reapplySlice (Restart Codex path) cleans all stores and clears marker.
        try payloadA.data.write(to: liveAuth)
        seedCookies(defaultCookies.path)
        seedCookies(browserCookies.path)
        seedCookies(nestedBrowserCookies.path)
        CodexConfigManager.shared.onRestore = {
            check(Darwin.chflags(nestedJournal, UInt32(UF_IMMUTABLE)) == 0, "8i-reapply: Must mark nested Cookies-journal immutable")
        }
        var incompleteForRestart = false
        do {
            try await harness.activateSlice(selected: ActivationTarget(authFileURL: managedB, expectedIdentity: identityB), testCodexDir: dotCodex.path)
        } catch let error as ProviderError where error.code == "codex_cookie_cleanup_incomplete" {
            incompleteForRestart = true
        }
        CodexConfigManager.shared.onRestore = nil
        _ = Darwin.chflags(nestedJournal, 0)
        check(incompleteForRestart && fm.fileExists(atPath: pendingMarker.path),
              "8i-reapply: Setup partial commit must persist pending marker")

        let freshRestartRetryHarness = ActivationHarness()
        try await freshRestartRetryHarness.reapplySlice(selected: ActivationTarget(authFileURL: managedB, expectedIdentity: identityB), testCodexDir: dotCodex.path)
        check(countCookies(nestedBrowserCookies.path, whereClause: "host_key LIKE '%chatgpt%' OR host_key LIKE '%openai%'") == 0
              && countCookies(nestedBrowserCookies.path, whereClause: "host_key = 'github.com'") == 1
              && !fm.fileExists(atPath: pendingMarker.path),
              "8i-reapply: Fresh-instance Restart reapply of B must clean remaining cookies and clear pending marker")

        // Ordinary B -> B restart without pending marker must still preserve cookies.
        seedCookies(nestedBrowserCookies.path)
        try await freshRestartRetryHarness.reapplySlice(selected: ActivationTarget(authFileURL: managedB, expectedIdentity: identityB), testCodexDir: dotCodex.path)
        check(countCookies(nestedBrowserCookies.path, whereClause: "host_key = '.chatgpt.com' AND name = '_puid'") == 1,
              "8i-reapply: Ordinary same-account B -> B restart without pending marker must still preserve cookies")

        // Symlinked pending marker must fail closed with codex_cookie_store_unsafe before touching auth.json or cookies.
        let markerTarget = root.appendingPathComponent("marker-symlink-target")
        try Data("1\n".utf8).write(to: markerTarget)
        try fm.createSymbolicLink(at: pendingMarker, withDestinationURL: markerTarget)
        var symMarkerCode: String?
        do {
            try await freshRestartRetryHarness.reapplySlice(selected: ActivationTarget(authFileURL: managedB, expectedIdentity: identityB), testCodexDir: dotCodex.path)
        } catch let error as ProviderError {
            symMarkerCode = error.code
        }
        try? fm.removeItem(at: pendingMarker)
        check(symMarkerCode == "codex_cookie_store_unsafe"
              && countCookies(nestedBrowserCookies.path, whereClause: "host_key = '.chatgpt.com' AND name = '_puid'") == 1,
              "8i: Symlinked pending marker must fail closed with codex_cookie_store_unsafe")

        // 8j (Gatekeeper P1): Production reapplyCodexAccountForRestart must still honor pending cleanup marker
        // even when activeProviderAccountIds/lastActivatedCodexTarget are nil (!hasTarget) or selected == nil.
        let targetlessHarness = ActivationHarness()
        targetlessHarness.testCodexDir = dotCodex.path
        targetlessHarness.activeProviderAccountIds = [:]
        targetlessHarness.lastActivatedCodexTarget = nil
        seedCookies(defaultCookies.path)
        seedCookies(browserCookies.path)
        seedCookies(nestedBrowserCookies.path)
        try CodexCredentialPolicy.markCodexDesktopCookieCleanupPending(forCodexDir: dotCodex.path, fm: fm)

        // Busy store during targetless restart must throw codex_cookie_cleanup_failed and keep pending marker.
        var targetlessBusyConn: OpaquePointer?
        check(sqlite3_open_v2(nestedBrowserCookies.path, &targetlessBusyConn, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK && targetlessBusyConn != nil,
              "8j: Must open writer on nested store for targetless restart busy check")
        check(sqlite3_exec(targetlessBusyConn, "BEGIN EXCLUSIVE; INSERT INTO cookies(host_key, name, value) VALUES ('lock.invalid', 'k', 'v');", nil, nil, nil) == SQLITE_OK,
              "8j: Must hold exclusive lock on nested store")
        var targetlessBusyCode: String?
        do {
            try await targetlessHarness.reapplyCodexAccountForRestart(fallbackEntry: nil)
        } catch let error as ProviderError {
            targetlessBusyCode = error.code
        }
        _ = sqlite3_exec(targetlessBusyConn, "ROLLBACK", nil, nil, nil)
        sqlite3_close(targetlessBusyConn)
        check(targetlessBusyCode == "codex_cookie_cleanup_failed"
              && fm.fileExists(atPath: pendingMarker.path)
              && countCookies(nestedBrowserCookies.path, whereClause: "host_key LIKE '%chatgpt%' OR host_key LIKE '%openai%'") == 6,
              "8j: Targetless restart with busy store must fail closed and retain pending marker")

        // Once unblocked, targetless restart must clear all 3 cookie stores and remove pending marker.
        try await targetlessHarness.reapplyCodexAccountForRestart(fallbackEntry: nil)
        for (label, db) in [("Default", defaultCookies), ("codex-browser-app", browserCookies), ("Default/Partitions/codex-browser-app", nestedBrowserCookies)] {
            check(countCookies(db.path, whereClause: "host_key LIKE '%chatgpt%' OR host_key LIKE '%openai%'") == 0
                  && countCookies(db.path, whereClause: "host_key = 'github.com'") == 1,
                  "8j: Targetless restart with pending marker must clear \(label) and preserve github.com")
        }
        check(!fm.fileExists(atPath: pendingMarker.path), "8j: Targetless restart must remove pending cleanup marker once clean")

        // Without pending marker, targetless restart must be a no-op and preserve cookies.
        seedCookies(nestedBrowserCookies.path)
        try await targetlessHarness.reapplyCodexAccountForRestart(fallbackEntry: nil)
        check(countCookies(nestedBrowserCookies.path, whereClause: "host_key = '.chatgpt.com' AND name = '_puid'") == 1,
              "8j: Targetless restart without pending marker must preserve cookies")

        // Case selected == nil (activeProviderAccountIds["codex"] != nil, lastActivatedCodexTarget == nil, fallbackEntry == nil)
        let missingSelectedHarness = ActivationHarness()
        missingSelectedHarness.testCodexDir = dotCodex.path
        missingSelectedHarness.activeProviderAccountIds["codex"] = "acct-missing"
        missingSelectedHarness.lastActivatedCodexTarget = nil
        seedCookies(defaultCookies.path)
        seedCookies(browserCookies.path)
        seedCookies(nestedBrowserCookies.path)
        try CodexCredentialPolicy.markCodexDesktopCookieCleanupPending(forCodexDir: dotCodex.path, fm: fm)
        try await missingSelectedHarness.reapplyCodexAccountForRestart(fallbackEntry: nil)
        for (label, db) in [("Default", defaultCookies), ("codex-browser-app", browserCookies), ("Default/Partitions/codex-browser-app", nestedBrowserCookies)] {
            check(countCookies(db.path, whereClause: "host_key LIKE '%chatgpt%' OR host_key LIKE '%openai%'") == 0
                  && countCookies(db.path, whereClause: "host_key = 'github.com'") == 1,
                  "8j: Restart with selected == nil and pending marker must clear \(label) and preserve github.com")
        }
        check(!fm.fileExists(atPath: pendingMarker.path), "8j: Restart with selected == nil must remove pending cleanup marker once clean")

        // 8k (§11 P1): Backup validation & pending-marker persistence occur BEFORE config restore and across proxy deactivation.
        // 8k-1: Non-archive symlink at auth.json.bak must fail closed with codex_cookie_store_unsafe BEFORE restore() mutates auth.json.
        let symlinkBakExternal = root.appendingPathComponent("external-bak-target.json")
        try foreignPayloadC.data.write(to: symlinkBakExternal)
        for isRestartSlice in [false, true] {
            try? fm.removeItem(at: pendingMarker)
            try? fm.removeItem(at: liveBak)
            try payloadA.data.write(to: liveAuth)
            try fm.createSymbolicLink(at: liveBak, withDestinationURL: symlinkBakExternal)
            seedCookies(defaultCookies.path)
            seedCookies(browserCookies.path)
            seedCookies(nestedBrowserCookies.path)
            CodexConfigManager.shared.restoreCount = 0
            CodexConfigManager.shared.onRestore = {
                try payloadB.data.write(to: liveAuth)
            }
            var bakSymCode: String?
            do {
                if isRestartSlice {
                    try await freshRestartRetryHarness.reapplySlice(selected: ActivationTarget(authFileURL: managedB, expectedIdentity: identityB), testCodexDir: dotCodex.path)
                } else {
                    try await freshSwitchRetryHarness.activateSlice(selected: ActivationTarget(authFileURL: managedB, expectedIdentity: identityB), testCodexDir: dotCodex.path)
                }
            } catch let error as ProviderError {
                bakSymCode = error.code
            }
            CodexConfigManager.shared.onRestore = nil
            try check(bakSymCode == "codex_cookie_store_unsafe"
                      && CodexConfigManager.shared.restoreCount == 0
                      && Data(contentsOf: liveAuth) == payloadA.data
                      && Data(contentsOf: symlinkBakExternal) == foreignPayloadC.data
                      && !fm.fileExists(atPath: pendingMarker.path),
                      "8k-1 (\(isRestartSlice ? "Restart" : "Switch")): Symlink auth.json.bak must reject before config restore or marker write")
            for (label, db) in [("Default", defaultCookies), ("codex-browser-app", browserCookies), ("Default/Partitions/codex-browser-app", nestedBrowserCookies)] {
                check(countCookies(db.path, whereClause: "host_key LIKE '%chatgpt%' OR host_key LIKE '%openai%'") == 6,
                      "8k-1: Symlink auth.json.bak rejection must preserve \(label) outgoing cookies")
            }

            // Removing rejected symlink and retrying B must clean all 3 stores; subsequent B -> B preserves B cookies.
            try? fm.removeItem(at: liveBak)
            if isRestartSlice {
                try await freshRestartRetryHarness.reapplySlice(selected: ActivationTarget(authFileURL: managedB, expectedIdentity: identityB), testCodexDir: dotCodex.path)
            } else {
                try await freshSwitchRetryHarness.activateSlice(selected: ActivationTarget(authFileURL: managedB, expectedIdentity: identityB), testCodexDir: dotCodex.path)
            }
            for (label, db) in [("Default", defaultCookies), ("codex-browser-app", browserCookies), ("Default/Partitions/codex-browser-app", nestedBrowserCookies)] {
                check(countCookies(db.path, whereClause: "host_key LIKE '%chatgpt%' OR host_key LIKE '%openai%'") == 0
                      && countCookies(db.path, whereClause: "host_key = 'github.com'") == 1,
                      "8k-1: Recovery retry B must clear \(label) and preserve github.com")
            }
            try check(Data(contentsOf: liveAuth) == payloadB.data && !fm.fileExists(atPath: pendingMarker.path),
                  "8k-1: Recovery retry B must publish B and clear marker")

            seedCookies(nestedBrowserCookies.path)
            try await freshRestartRetryHarness.reapplySlice(selected: ActivationTarget(authFileURL: managedB, expectedIdentity: identityB), testCodexDir: dotCodex.path)
            check(countCookies(nestedBrowserCookies.path, whereClause: "host_key = '.chatgpt.com' AND name = '_puid'") == 1,
                  "8k-1: Ordinary B -> B after recovery must preserve B cookies")
        }

        // 8k-2: If restore() publishes B and freezes auth.json (unrecoverable rollback), pending marker stays so B retry still cleans.
        defer { _ = Darwin.chflags(liveAuth.path, 0) }
        try? fm.removeItem(at: pendingMarker)
        try? fm.removeItem(at: liveBak)
        try payloadA.data.write(to: liveAuth)
        seedCookies(defaultCookies.path)
        seedCookies(browserCookies.path)
        seedCookies(nestedBrowserCookies.path)
        CodexConfigManager.shared.onRestore = {
            try payloadB.data.write(to: liveAuth)
            check(Darwin.chflags(liveAuth.path, UInt32(UF_IMMUTABLE)) == 0, "8k-2: Must mark restored auth.json immutable")
        }
        var unrecoverableCode: String?
        do {
            try await freshSwitchRetryHarness.activateSlice(selected: ActivationTarget(authFileURL: managedB, expectedIdentity: identityB), testCodexDir: dotCodex.path)
        } catch let error as ProviderError {
            unrecoverableCode = error.code
        }
        CodexConfigManager.shared.onRestore = nil
        _ = Darwin.chflags(liveAuth.path, 0)
        try check(unrecoverableCode == "codex_cookie_cleanup_incomplete"
                  && Data(contentsOf: liveAuth) == payloadB.data
                  && fm.fileExists(atPath: pendingMarker.path),
                  "8k-2: Unrecoverable rollback after config restore must preserve pending marker with B active")
        try await ActivationHarness().reapplySlice(selected: ActivationTarget(authFileURL: managedB, expectedIdentity: identityB), testCodexDir: dotCodex.path)
        for (label, db) in [("Default", defaultCookies), ("codex-browser-app", browserCookies), ("Default/Partitions/codex-browser-app", nestedBrowserCookies)] {
            check(countCookies(db.path, whereClause: "host_key LIKE '%chatgpt%' OR host_key LIKE '%openai%'") == 0,
                  "8k-2: Fresh-instance B retry after restore+rollback failure must clean \(label)")
        }
        check(!fm.fileExists(atPath: pendingMarker.path), "8k-2: Fresh-instance B retry must remove pending marker")

        // 8k-3: Proxy deactivation boundary calling restore() (stub/A -> stashed B) must persist marker if blocked, or clean if succeeding.
        let proxyBoundaryHarness = ActivationHarness()
        try? fm.removeItem(at: pendingMarker)
        try? fm.removeItem(at: liveBak)
        try Data("{\"auth_mode\":\"apikey\",\"OPENAI_API_KEY\":\"sk-proxy\"}".utf8).write(to: liveAuth)
        seedCookies(defaultCookies.path)
        seedCookies(browserCookies.path)
        seedCookies(nestedBrowserCookies.path)
        proxyBoundaryHarness.deactivateCodexProxyBeforeSwitch = {
            try? payloadB.data.write(to: liveAuth)
        }
        proxyBoundaryHarness.isCodexProxyBusy = { true }
        var proxyDeactivateFailCode: String?
        do {
            try await proxyBoundaryHarness.activateSlice(selected: ActivationTarget(authFileURL: managedB, expectedIdentity: identityB), testCodexDir: dotCodex.path)
        } catch let error as ProviderError {
            proxyDeactivateFailCode = error.code
        }
        proxyBoundaryHarness.deactivateCodexProxyBeforeSwitch = nil
        proxyBoundaryHarness.isCodexProxyBusy = nil
        try check(proxyDeactivateFailCode == "proxy_deactivation_failed"
                  && Data(contentsOf: liveAuth) == payloadB.data
                  && fm.fileExists(atPath: pendingMarker.path),
                  "8k-3: Proxy deactivation changing auth.json before busy abort must persist pending marker")
        try await ActivationHarness().activateSlice(selected: ActivationTarget(authFileURL: managedB, expectedIdentity: identityB), testCodexDir: dotCodex.path)
        for (label, db) in [("Default", defaultCookies), ("codex-browser-app", browserCookies), ("Default/Partitions/codex-browser-app", nestedBrowserCookies)] {
            check(countCookies(db.path, whereClause: "host_key LIKE '%chatgpt%' OR host_key LIKE '%openai%'") == 0,
                  "8k-3: Retry B after proxy-deactivation failure must clean \(label)")
        }
        check(!fm.fileExists(atPath: pendingMarker.path), "8k-3: Retry B must clear pending marker")

        // Also when proxy deactivation restores B cleanly and proceeds, activateSlice itself cleans all 3 stores.
        try Data("{\"auth_mode\":\"apikey\",\"OPENAI_API_KEY\":\"sk-proxy\"}".utf8).write(to: liveAuth)
        seedCookies(defaultCookies.path)
        seedCookies(browserCookies.path)
        seedCookies(nestedBrowserCookies.path)
        proxyBoundaryHarness.deactivateCodexProxyBeforeSwitch = {
            try? payloadB.data.write(to: liveAuth)
        }
        try await proxyBoundaryHarness.activateSlice(selected: ActivationTarget(authFileURL: managedB, expectedIdentity: identityB), testCodexDir: dotCodex.path)
        proxyBoundaryHarness.deactivateCodexProxyBeforeSwitch = nil
        for (label, db) in [("Default", defaultCookies), ("codex-browser-app", browserCookies), ("Default/Partitions/codex-browser-app", nestedBrowserCookies)] {
            check(countCookies(db.path, whereClause: "host_key LIKE '%chatgpt%' OR host_key LIKE '%openai%'") == 0,
                  "8k-3: Clean proxy deactivation restoring B must still clean \(label) in activateSlice")
        }
        check(!fm.fileExists(atPath: pendingMarker.path), "8k-3: Clean proxy deactivation switch must remove pending marker")

        // 8l (§11 P2): Failed auth.json publish (immutable auth.json) must preserve foreign .bak C or absent .bak across Switch & Restart.
        for (isRestartSlice, hasForeignBak) in [(false, true), (false, false), (true, true), (true, false)] {
            try? fm.removeItem(at: pendingMarker)
            try payloadA.data.write(to: liveAuth)
            if hasForeignBak {
                try foreignPayloadC.data.write(to: liveBak)
            } else {
                try? fm.removeItem(at: liveBak)
            }
            seedCookies(defaultCookies.path)
            seedCookies(browserCookies.path)
            seedCookies(nestedBrowserCookies.path)
            check(Darwin.chflags(liveAuth.path, UInt32(UF_IMMUTABLE)) == 0, "8l: Must mark auth.json immutable")
            var publishErr: Error?
            do {
                if isRestartSlice {
                    try await freshRestartRetryHarness.reapplySlice(selected: ActivationTarget(authFileURL: managedB, expectedIdentity: identityB), testCodexDir: dotCodex.path)
                } else {
                    try await freshSwitchRetryHarness.activateSlice(selected: ActivationTarget(authFileURL: managedB, expectedIdentity: identityB), testCodexDir: dotCodex.path)
                }
            } catch {
                publishErr = error
            }
            _ = Darwin.chflags(liveAuth.path, 0)
            check(publishErr != nil, "8l: Immutable auth.json publish must fail")
            try check(Data(contentsOf: liveAuth) == payloadA.data && !fm.fileExists(atPath: pendingMarker.path),
                      "8l: Failed auth publish must keep A in auth.json and remove newly created pending marker")
            if hasForeignBak {
                try check(Data(contentsOf: liveBak) == foreignPayloadC.data,
                          "8l (\(isRestartSlice ? "Restart" : "Switch")): Failed auth publish must preserve foreign C in auth.json.bak")
            } else {
                check(!fm.fileExists(atPath: liveBak.path),
                      "8l (\(isRestartSlice ? "Restart" : "Switch")): Failed auth publish with no prior .bak must not leave a newly created .bak")
            }
            for (label, db) in [("Default", defaultCookies), ("codex-browser-app", browserCookies), ("Default/Partitions/codex-browser-app", nestedBrowserCookies)] {
                check(countCookies(db.path, whereClause: "host_key LIKE '%chatgpt%' OR host_key LIKE '%openai%'") == 6,
                      "8l: Failed auth publish must keep \(label) outgoing cookies intact")
            }
        }

        // 8m (§11 P2): Failed pending-marker unlink must throw codex_cookie_cleanup_incomplete (Switch, Restart, and targetless Restart),
        // never reporting success; once lifted and retried, a subsequent ordinary B -> B restart preserves new B cookies.
        defer { _ = Darwin.chflags(pendingMarker.path, 0) }
        for mode in ["switch", "restart", "targetless"] {
            try? fm.removeItem(at: pendingMarker)
            try? fm.removeItem(at: liveBak)
            try payloadB.data.write(to: liveAuth)
            try CodexCredentialPolicy.markCodexDesktopCookieCleanupPending(forCodexDir: dotCodex.path, fm: fm)
            check(Darwin.chflags(pendingMarker.path, UInt32(UF_IMMUTABLE)) == 0, "8m (\(mode)): Must mark pending marker immutable")
            seedCookies(defaultCookies.path)
            seedCookies(browserCookies.path)
            seedCookies(nestedBrowserCookies.path)

            var unlinkErrCode: String?
            do {
                switch mode {
                case "switch":
                    try await freshSwitchRetryHarness.activateSlice(selected: ActivationTarget(authFileURL: managedB, expectedIdentity: identityB), testCodexDir: dotCodex.path)
                case "restart":
                    try await freshRestartRetryHarness.reapplySlice(selected: ActivationTarget(authFileURL: managedB, expectedIdentity: identityB), testCodexDir: dotCodex.path)
                default:
                    try await targetlessHarness.reapplyCodexAccountForRestart(fallbackEntry: nil)
                }
            } catch let error as ProviderError {
                unlinkErrCode = error.code
            }
            _ = Darwin.chflags(pendingMarker.path, 0)
            check(unlinkErrCode == "codex_cookie_cleanup_incomplete" && fm.fileExists(atPath: pendingMarker.path),
                  "8m (\(mode)): Failed marker unlink must throw codex_cookie_cleanup_incomplete and keep marker on disk (got \(String(describing: unlinkErrCode)))")

            // Retry after filesystem condition lifts -> clears marker cleanly.
            switch mode {
            case "switch":
                try await freshSwitchRetryHarness.activateSlice(selected: ActivationTarget(authFileURL: managedB, expectedIdentity: identityB), testCodexDir: dotCodex.path)
            case "restart":
                try await freshRestartRetryHarness.reapplySlice(selected: ActivationTarget(authFileURL: managedB, expectedIdentity: identityB), testCodexDir: dotCodex.path)
            default:
                try await targetlessHarness.reapplyCodexAccountForRestart(fallbackEntry: nil)
            }
            check(!fm.fileExists(atPath: pendingMarker.path), "8m (\(mode)): Retry after unfreezing marker must remove pending marker")

            // New B session cookies established -> ordinary B -> B restart must preserve them.
            seedCookies(defaultCookies.path)
            seedCookies(browserCookies.path)
            seedCookies(nestedBrowserCookies.path)
            try await freshRestartRetryHarness.reapplySlice(selected: ActivationTarget(authFileURL: managedB, expectedIdentity: identityB), testCodexDir: dotCodex.path)
            for (label, db) in [("Default", defaultCookies), ("codex-browser-app", browserCookies), ("Default/Partitions/codex-browser-app", nestedBrowserCookies)] {
                check(countCookies(db.path, whereClause: "host_key LIKE '%chatgpt%' OR host_key LIKE '%openai%'") == 6,
                      "8m (\(mode)): Subsequent ordinary B -> B restart must preserve new B cookies in \(label)")
            }
        }

        // 8n (§13.1 P1): Marker-write failure before deactivateProxy() must abort BEFORE calling deactivateProxy(),
        // preserving old auth.json + recoverable auth.json.aiusage.bak; ordinary B -> B with proxy off preserves B cookies.
        let liveStash = dotCodex.appendingPathComponent("auth.json.aiusage.bak")
        let payloadD = try authPayload(account: "acct-ck-D", user: "user-ck-D", email: "d-ck@example.invalid", refresh: "rt-ck-D-stash", iat: now - 3, lastRefresh: iso(now - 3))
        let proxyStubData = Data("{\"auth_mode\":\"apikey\",\"OPENAI_API_KEY\":\"sk-proxy\"}".utf8)
        defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dotCodex.path) }

        for markerBlockMode in ["dir_proxy_active", "chmod_0500_stash"] {
            try? fm.removeItem(at: pendingMarker)
            try? fm.removeItem(at: liveBak)
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dotCodex.path)
            try proxyStubData.write(to: liveAuth)
            try payloadD.data.write(to: liveStash)

            let guardHarness = ActivationHarness()
            var deactivateCalls = 0
            guardHarness.deactivateCodexProxyBeforeSwitch = {
                deactivateCalls += 1
                try? payloadD.data.write(to: liveAuth)
                try? fm.removeItem(at: liveStash)
            }
            if markerBlockMode == "dir_proxy_active" {
                try fm.createDirectory(at: pendingMarker, withIntermediateDirectories: true)
                guardHarness.isCodexProxyActive = { true }
            } else {
                try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dotCodex.path)
            }

            var preMarkErr: Error?
            do {
                try await guardHarness.activateSlice(selected: ActivationTarget(authFileURL: managedB, expectedIdentity: identityB), testCodexDir: dotCodex.path)
            } catch {
                preMarkErr = error
            }
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dotCodex.path)
            try? fm.removeItem(at: pendingMarker)
            try check(preMarkErr != nil
                      && deactivateCalls == 0
                      && Data(contentsOf: liveAuth) == proxyStubData
                      && Data(contentsOf: liveStash) == payloadD.data
                      && !fm.fileExists(atPath: pendingMarker.path),
                      "8n (\(markerBlockMode)): Marker pre-write failure must fail closed BEFORE deactivateProxy() and preserve auth + stash")
        }

        try? fm.removeItem(at: liveStash)
        try? fm.removeItem(at: pendingMarker)
        try payloadB.data.write(to: liveAuth)
        seedCookies(defaultCookies.path)
        seedCookies(browserCookies.path)
        seedCookies(nestedBrowserCookies.path)
        let noopHarness = ActivationHarness()
        noopHarness.deactivateCodexProxyBeforeSwitch = { }
        try await noopHarness.activateSlice(selected: ActivationTarget(authFileURL: managedB, expectedIdentity: identityB), testCodexDir: dotCodex.path)
        try await noopHarness.reapplySlice(selected: ActivationTarget(authFileURL: managedB, expectedIdentity: identityB), testCodexDir: dotCodex.path)
        for (label, db) in [("Default", defaultCookies), ("codex-browser-app", browserCookies), ("Default/Partitions/codex-browser-app", nestedBrowserCookies)] {
            check(countCookies(db.path, whereClause: "host_key = '.chatgpt.com' AND name = '_puid'") == 1,
                  "8n: Ordinary B -> B Switch & Restart with proxy off must preserve B cookies in \(label)")
        }
        check(!fm.fileExists(atPath: pendingMarker.path), "8n: Ordinary B -> B Switch & Restart must not leave pending marker")

        // 8o (§13.2 P2): Distinct stashed credential D in auth.json.aiusage.bak consumed by config restore
        // must be restored byte-for-byte at 0600 on BOTH failed publication and first-store COMMIT failure (Switch & Restart),
        // and B -> B with stale stash D must not leave a lingering pending marker after success or clean rollback.
        for isRestartSlice in [false, true] {
            for hasForeignBak in [true, false] {
                var failureModes = ["restore_throws", "first_commit_immutable"]
                if hasForeignBak {
                    failureModes.append("publish_bak_immutable")
                }
                for failureMode in failureModes {
                    try? fm.removeItem(at: pendingMarker)
                    try payloadA.data.write(to: liveAuth)
                    if hasForeignBak {
                        try foreignPayloadC.data.write(to: liveBak)
                    } else {
                        try? fm.removeItem(at: liveBak)
                    }
                    try payloadD.data.write(to: liveStash)
                    try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: liveStash.path)
                    seedCookies(defaultCookies.path)
                    seedCookies(browserCookies.path)
                    seedCookies(nestedBrowserCookies.path)

                    CodexConfigManager.shared.onRestore = {
                        // Simulate real restore() consuming distinct stash D into live auth.json.
                        let stashBytes = try Data(contentsOf: liveStash)
                        try stashBytes.write(to: liveAuth)
                        try fm.removeItem(at: liveStash)
                        switch failureMode {
                        case "restore_throws":
                            throw ProviderError("restore_failed", "Simulated config restore failure")
                        case "publish_bak_immutable":
                            check(Darwin.chflags(liveBak.path, UInt32(UF_IMMUTABLE)) == 0, "8o: Must mark auth.json.bak immutable")
                        default:
                            check(fm.fileExists(atPath: defaultJournal), "8o: Default Cookies-journal must exist")
                            check(Darwin.chflags(defaultJournal, UInt32(UF_IMMUTABLE)) == 0, "8o: Must mark Default Cookies-journal immutable")
                        }
                    }

                    var thrownErr: Error?
                    do {
                        if isRestartSlice {
                            try await freshRestartRetryHarness.reapplySlice(selected: ActivationTarget(authFileURL: managedB, expectedIdentity: identityB), testCodexDir: dotCodex.path)
                        } else {
                            try await freshSwitchRetryHarness.activateSlice(selected: ActivationTarget(authFileURL: managedB, expectedIdentity: identityB), testCodexDir: dotCodex.path)
                        }
                    } catch {
                        thrownErr = error
                    }
                    CodexConfigManager.shared.onRestore = nil
                    _ = Darwin.chflags(liveBak.path, 0)
                    _ = Darwin.chflags(defaultJournal, 0)

                    check(thrownErr != nil, "8o (\(isRestartSlice ? "Restart" : "Switch")/\(failureMode)): Operation must fail")
                    if failureMode == "first_commit_immutable" {
                        check((thrownErr as? ProviderError)?.code == "codex_cookie_cleanup_failed",
                              "8o: First-store commit failure must throw codex_cookie_cleanup_failed")
                    }
                    try check(Data(contentsOf: liveAuth) == payloadA.data
                              && Data(contentsOf: liveStash) == payloadD.data
                              && fileMode(liveStash) == 0o600
                              && !fm.fileExists(atPath: pendingMarker.path),
                              "8o (\(isRestartSlice ? "Restart" : "Switch")/\(failureMode)): Rollback must restore auth A, stash D at 0600, and clear marker")
                    if hasForeignBak {
                        try check(Data(contentsOf: liveBak) == foreignPayloadC.data,
                                  "8o (\(isRestartSlice ? "Restart" : "Switch")/\(failureMode)): Foreign backup C must remain intact")
                    } else {
                        check(!fm.fileExists(atPath: liveBak.path),
                              "8o (\(isRestartSlice ? "Restart" : "Switch")/\(failureMode)): Absent backup must stay absent")
                    }
                    for (label, db) in [("Default", defaultCookies), ("codex-browser-app", browserCookies), ("Default/Partitions/codex-browser-app", nestedBrowserCookies)] {
                        check(countCookies(db.path, whereClause: "host_key LIKE '%chatgpt%' OR host_key LIKE '%openai%'") == 6,
                              "8o (\(failureMode)): Must preserve outgoing cookies in \(label)")
                    }
                }
            }
        }

        // 8o-stale-stash: Same-account B -> B with stale distinct stash D must preserve B cookies & clear any transient marker.
        for isRestartSlice in [false, true] {
            try? fm.removeItem(at: pendingMarker)
            try? fm.removeItem(at: liveBak)
            try payloadB.data.write(to: liveAuth)
            try payloadD.data.write(to: liveStash)
            seedCookies(defaultCookies.path)
            seedCookies(browserCookies.path)
            seedCookies(nestedBrowserCookies.path)
            CodexConfigManager.shared.onRestore = {
                let stashBytes = try Data(contentsOf: liveStash)
                try stashBytes.write(to: liveAuth)
                try fm.removeItem(at: liveStash)
                try CodexCredentialPolicy.markCodexDesktopCookieCleanupPending(forCodexDir: dotCodex.path, fm: fm)
            }
            if isRestartSlice {
                try await freshRestartRetryHarness.reapplySlice(selected: ActivationTarget(authFileURL: managedB, expectedIdentity: identityB), testCodexDir: dotCodex.path)
            } else {
                try await freshSwitchRetryHarness.activateSlice(selected: ActivationTarget(authFileURL: managedB, expectedIdentity: identityB), testCodexDir: dotCodex.path)
            }
            CodexConfigManager.shared.onRestore = nil
            try check(Data(contentsOf: liveAuth) == payloadB.data && !fm.fileExists(atPath: pendingMarker.path),
                      "8o-stale-stash (\(isRestartSlice ? "Restart" : "Switch")): Same-account B -> B must clear transient marker")
            for (label, db) in [("Default", defaultCookies), ("codex-browser-app", browserCookies), ("Default/Partitions/codex-browser-app", nestedBrowserCookies)] {
                check(countCookies(db.path, whereClause: "host_key = '.chatgpt.com' AND name = '_puid'") == 1,
                      "8o-stale-stash: Same-account B -> B must preserve B cookies in \(label)")
            }
        }

        // 8p (§15.2 P2): Symlinked auth.json.aiusage.bak pointing to a fresher outgoing credential must fail closed
        // BEFORE flushLiveAuthToManagedCopies can read/adopt it (leaving managed outgoing bytes, inode & mtime unchanged),
        // while a regular 0600 auth.json.aiusage.bak participates in flushLiveAuthToManagedCopies.
        let managedStashA = managedDir.appendingPathComponent("a-stash-flush.json")
        let externalFresherStashA = root.appendingPathComponent("external-fresher-stash-a.json")
        let olderStashA = try authPayload(account: "acct-ck-A", user: "user-ck-A", email: "a-ck@example.invalid", refresh: "rt-ck-A-stash-old", iat: now - 240, lastRefresh: iso(now - 240))
        let fresherStashA = try authPayload(account: "acct-ck-A", user: "user-ck-A", email: "a-ck@example.invalid", refresh: "rt-ck-A-stash-fresh", iat: now - 2, lastRefresh: iso(now - 2))
        try olderStashA.data.write(to: managedStashA)
        try fresherStashA.data.write(to: externalFresherStashA)
        AccountCredentialStore.shared.credentials = [
            AccountCredential(
                id: "cred-ck-stash-A",
                providerId: "codex",
                accountLabel: "a-ck@example.invalid",
                authMethod: .authFile,
                credential: managedStashA.path,
                metadata: ["accountId": "acct-ck-A", "workspaceUserId": "user-ck-A", "accountEmail": "a-ck@example.invalid"]
            )
        ]

        func statTuple(_ url: URL) -> (ino: UInt64, sec: Int, nsec: Int) {
            var st = stat()
            check(Darwin.lstat(url.path, &st) == 0, "8p: lstat \(url.path)")
            return (st.st_ino, st.st_mtimespec.tv_sec, st.st_mtimespec.tv_nsec)
        }

        for mode in ["switch_with_proxy_hook", "switch_no_proxy_hook", "restart"] {
            try? fm.removeItem(at: pendingMarker)
            try? fm.removeItem(at: liveBak)
            try? fm.removeItem(at: liveStash)
            try payloadA.data.write(to: liveAuth)
            try olderStashA.data.write(to: managedStashA)
            try fm.createSymbolicLink(at: liveStash, withDestinationURL: externalFresherStashA)
            seedCookies(defaultCookies.path)
            seedCookies(browserCookies.path)
            seedCookies(nestedBrowserCookies.path)

            let managedBeforeStat = statTuple(managedStashA)
            let symHarness = ActivationHarness()
            var deactivateCalls = 0
            if mode == "switch_with_proxy_hook" {
                symHarness.deactivateCodexProxyBeforeSwitch = { deactivateCalls += 1 }
            }
            var symErrCode: String?
            do {
                if mode == "restart" {
                    try await symHarness.reapplySlice(selected: ActivationTarget(authFileURL: managedB, expectedIdentity: identityB), testCodexDir: dotCodex.path)
                } else {
                    try await symHarness.activateSlice(selected: ActivationTarget(authFileURL: managedB, expectedIdentity: identityB), testCodexDir: dotCodex.path)
                }
            } catch let err as ProviderError {
                symErrCode = err.code
            }
            let managedAfterStat = statTuple(managedStashA)
            try check(symErrCode == "codex_cookie_store_unsafe"
                      && deactivateCalls == 0
                      && Data(contentsOf: managedStashA) == olderStashA.data
                      && managedAfterStat == managedBeforeStat
                      && !fm.fileExists(atPath: pendingMarker.path),
                      "8p (\(mode)): Symlinked stash must reject with codex_cookie_store_unsafe and leave managed A bytes/inode/mtime untouched")
            for (label, db) in [("Default", defaultCookies), ("codex-browser-app", browserCookies), ("Default/Partitions/codex-browser-app", nestedBrowserCookies)] {
                check(countCookies(db.path, whereClause: "host_key LIKE '%chatgpt%' OR host_key LIKE '%openai%'") == 6,
                      "8p (\(mode)): Symlinked stash rejection must preserve outgoing cookies in \(label)")
            }
        }

        // Valid regular 0600 auth.json.aiusage.bak participates in flushLiveAuthToManagedCopies on A -> B switch.
        try? fm.removeItem(at: liveStash)
        try payloadA.data.write(to: liveAuth)
        try olderStashA.data.write(to: managedStashA)
        try fresherStashA.data.write(to: liveStash)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: liveStash.path)
        try await freshSwitchRetryHarness.activateSlice(selected: ActivationTarget(authFileURL: managedB, expectedIdentity: identityB), testCodexDir: dotCodex.path)
        let flushedManagedText = try String(contentsOf: managedStashA, encoding: .utf8)
        check(flushedManagedText.contains("rt-ck-A-stash-fresh"),
              "8p: Regular 0600 auth.json.aiusage.bak must flush fresher outgoing token to managed A")
        try? fm.removeItem(at: liveStash)
    }
}
