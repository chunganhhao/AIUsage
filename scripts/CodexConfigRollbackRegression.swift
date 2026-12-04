import Darwin
import Foundation
import QuotaBackend
import SQLite3

enum AppSettings {
    struct Shared {
        func t(_ en: String, _ zh: String) -> String { en }
    }
    static let shared = Shared()
}

func aiusageCodexExecutable() -> String? { nil }
func aiusageDefaultCLIPath() -> String? { nil }

private func check(_ cond: @autoclosure () -> Bool, _ msg: String) {
    if !cond() {
        fputs("FAIL: \(msg)\n", stderr)
        exit(1)
    }
}

private func execSQL(_ dbPath: String, _ sql: String) {
    var db: OpaquePointer?
    check(sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK && db != nil, "open \(dbPath)")
    defer { if let db { sqlite3_close(db) } }
    check(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK, "sql \(sql)")
}

private func seedCookies(_ dbPath: String) {
    execSQL(dbPath, """
        CREATE TABLE IF NOT EXISTS cookies(host_key TEXT NOT NULL, name TEXT NOT NULL, value TEXT NOT NULL);
        DELETE FROM cookies;
        INSERT INTO cookies(host_key, name, value) VALUES
            ('.chatgpt.com', '_puid', 'old-puid'),
            ('.chatgpt.com', 'oai-sc', 'old-sc'),
            ('.openai.com', '_cfuvid', 'old-cfuvid'),
            ('github.com', '_gh_sess', 'keep-me');
        """)
}

private func countCookies(_ dbPath: String, whereClause: String) -> Int {
    var db: OpaquePointer?
    check(sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK && db != nil, "open \(dbPath)")
    defer { if let db { sqlite3_close(db) } }
    var stmt: OpaquePointer?
    let q = "SELECT COUNT(*) FROM cookies WHERE \(whereClause)"
    check(sqlite3_prepare_v2(db, q, -1, &stmt, nil) == SQLITE_OK && stmt != nil, "prep \(q)")
    defer { sqlite3_finalize(stmt) }
    check(sqlite3_step(stmt) == SQLITE_ROW, "step \(q)")
    return Int(sqlite3_column_int(stmt, 0))
}

private func makeAuth(account: String, user: String, email: String, refresh: String) throws -> Data {
    let claims: [String: Any] = [
        "email": email,
        "https://api.openai.com/auth": [
            "chatgpt_account_id": account,
            "chatgpt_user_id": user
        ]
    ]
    let claimsData = try JSONSerialization.data(withJSONObject: claims, options: [.sortedKeys])
    let payloadB64 = claimsData.base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
    let headerB64 = Data("{\"alg\":\"none\"}".utf8).base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
    let jwt = "\(headerB64).\(payloadB64).sig"
    let obj: [String: Any] = [
        "auth_mode": "chatgpt",
        "last_refresh": "2026-12-03T10:00:00Z",
        "tokens": [
            "account_id": account,
            "access_token": "tok-\(account)",
            "refresh_token": refresh,
            "id_token": jwt
        ]
    ]
    return try JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
}

@main
struct CodexConfigRollbackRegression {
    @MainActor
    static func main() async throws {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.standardizedFileURL
        let fixture = ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"] ?? ""
        check(!fixture.isEmpty && URL(fileURLWithPath: fixture).standardizedFileURL == home
              && home.path.contains("aiusage-codex-config-rollback"),
              "CodexConfigManager must use an isolated fixture home")
        let dotCodex = home.appendingPathComponent(".codex", isDirectory: true)
        check(CodexConfigManager.shared.configPath == dotCodex.appendingPathComponent("config.toml").path,
              "Codex config must be inside the fixture home")
        try fm.createDirectory(at: dotCodex, withIntermediateDirectories: true)

        let dataB = try makeAuth(account: "acct-B", user: "user-B", email: "b@example.invalid", refresh: "rt-B")
        let dataC = try makeAuth(account: "acct-C", user: "user-C", email: "c@example.invalid", refresh: "rt-C")
        let dataD = try makeAuth(account: "acct-D", user: "user-D", email: "d@example.invalid", refresh: "rt-D")
        let proxyStub = Data("{\"auth_mode\":\"apikey\",\"OPENAI_API_KEY\":\"sk-proxy\"}".utf8)
        let managedB = home.appendingPathComponent("managed-B.json")
        try dataB.write(to: managedB)
        let identityB = CodexAccountIdentity(accountId: "acct-B", userId: "user-B", email: "b@example.invalid")

        let liveAuth = dotCodex.appendingPathComponent("auth.json")
        let liveBak = dotCodex.appendingPathComponent("auth.json.bak")
        let liveStash = dotCodex.appendingPathComponent("auth.json.aiusage.bak")
        let configToml = dotCodex.appendingPathComponent("config.toml")
        let configBak = dotCodex.appendingPathComponent("config.toml.aiusage.bak")
        let pendingMarker = dotCodex.appendingPathComponent(".aiusage-cookie-cleanup-pending")
        let appSupportCodex = home.appendingPathComponent("Library/Application Support/Codex", isDirectory: true)
        let defaultCookies = appSupportCodex.appendingPathComponent("Default/Cookies")
        let defaultJournal = "\(defaultCookies.path)-journal"
        defer {
            _ = Darwin.chflags(liveBak.path, 0)
            _ = Darwin.chflags(defaultJournal, 0)
            try? fm.removeItem(at: configBak)
        }

        let envPath = dotCodex.appendingPathComponent(".env")
        let modelCatalog = dotCodex.appendingPathComponent(".aiusage-global-proxy-model-catalog.json")
        let catalogTarget = home.appendingPathComponent("catalog-source.json")
        let proxyConfig = Data("model = \"o3\"\nforced_login_method = \"api\"\nopenai_base_url = \"http://127.0.0.1:9000/v1\"\n".utf8)
        let nativeConfig = Data("model = \"o3\"\n".utf8)
        let catalogData = Data("{}".utf8)
        var rollbackChecks: [Bool] = []
        for isRestart in [false, true] {
            try proxyStub.write(to: liveAuth)
            try dataC.write(to: liveBak)
            try dataD.write(to: liveStash)
            try proxyConfig.write(to: configToml)
            try nativeConfig.write(to: configBak)
            if isRestart {
                if fm.fileExists(atPath: modelCatalog.path) {
                    try fm.removeItem(at: modelCatalog)
                }
                try catalogData.write(to: catalogTarget)
                try fm.createSymbolicLink(at: modelCatalog, withDestinationURL: catalogTarget)
            } else {
                try catalogData.write(to: modelCatalog)
            }
            try CodexNoProxyFixer.apply(openAIBaseURL: "http://127.0.0.1:9000/v1", openAIAPIKey: "sk-proxy")
            let envData = try Data(contentsOf: envPath)
            check(Darwin.chflags(liveBak.path, UInt32(UF_IMMUTABLE)) == 0, "RealConfig: mark proxy rollback .bak immutable")
            let harness = ActivationHarness()
            let target = ActivationTarget(authFileURL: managedB, expectedIdentity: identityB)
            var failed = false
            do {
                if isRestart {
                    try await harness.reapplySlice(selected: target, testCodexDir: dotCodex.path)
                } else {
                    harness.deactivateCodexProxyBeforeSwitch = {}
                    try await harness.activateSlice(selected: target, testCodexDir: dotCodex.path)
                }
            } catch {
                failed = true
            }
            _ = Darwin.chflags(liveBak.path, 0)
            let authRestored = (try? Data(contentsOf: liveAuth)) == proxyStub && (try? Data(contentsOf: liveStash)) == dataD
            let configRestored = (try? Data(contentsOf: configToml)) == proxyConfig
            let configBackupRestored = (try? Data(contentsOf: configBak)) == nativeConfig
            let envRestored = (try? Data(contentsOf: envPath)) == envData
            let catalogRestored = (try? Data(contentsOf: modelCatalog)) == catalogData
                && (!isRestart || (try? fm.destinationOfSymbolicLink(atPath: modelCatalog.path)) == catalogTarget.path)
            print("PROXY_CONFIG_ROLLBACK restart=\(isRestart) failed=\(failed) auth=\(authRestored) config=\(configRestored) backup=\(configBackupRestored) env=\(envRestored) catalog=\(catalogRestored)")
            rollbackChecks.append(failed && authRestored && configRestored && configBackupRestored && envRestored && catalogRestored)
        }
        check(rollbackChecks.allSatisfy { $0 }, "RealConfig: failed switch and restart must restore proxy config with proxy auth")

        let configManager = CodexConfigManager.shared
        try configManager.restore()
        try CodexCredentialPolicy.clearCodexDesktopCookieCleanupPending(forCodexDir: dotCodex.path)
        try configManager.activate(baseURL: "http://127.0.0.1:9000/v1", bearerToken: "sk-proxy", model: "o3")
        let watchedProxyStub = try Data(contentsOf: liveAuth)
        check(Darwin.chflags(liveBak.path, UInt32(UF_IMMUTABLE)) == 0, "RealConfig: mark watched proxy .bak immutable")
        var watchedSwitchFailed = false
        do {
            let harness = ActivationHarness()
            harness.deactivateCodexProxyBeforeSwitch = {}
            try await harness.activateSlice(
                selected: ActivationTarget(authFileURL: managedB, expectedIdentity: identityB),
                testCodexDir: dotCodex.path
            )
        } catch {
            watchedSwitchFailed = true
        }
        _ = Darwin.chflags(liveBak.path, 0)
        check(watchedSwitchFailed && (try? Data(contentsOf: liveAuth)) == watchedProxyStub,
              "RealConfig: failed switch must restore the watched proxy auth stub")
        try dataD.write(to: liveAuth, options: .atomic)
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(2))
        while clock.now < deadline && (try? Data(contentsOf: liveAuth)) != watchedProxyStub {
            try await Task.sleep(for: .milliseconds(20))
        }
        let watchRestored = (try? Data(contentsOf: liveAuth)) == watchedProxyStub
        print("PROXY_CONFIG_ROLLBACK watchRestored=\(watchRestored)")
        check(watchRestored, "RealConfig: rolled back proxy must keep watching for auth changes")

        // Case 1: preparedCookies.commit() throws codex_cookie_cleanup_failed after writeAuthFileWithBackup succeeds
        try configManager.restore()
        try CodexCredentialPolicy.clearCodexDesktopCookieCleanupPending(forCodexDir: dotCodex.path)
        try fm.createDirectory(at: defaultCookies.deletingLastPathComponent(), withIntermediateDirectories: true)
        var cookieCommitChecks: [Bool] = []
        for isRestart in [false, true] {
            _ = Darwin.chflags(defaultJournal, 0)
            try? fm.removeItem(atPath: defaultJournal)
            seedCookies(defaultCookies.path)
            try proxyStub.write(to: liveAuth)
            try dataC.write(to: liveBak)
            try dataD.write(to: liveStash)
            try proxyConfig.write(to: configToml)
            try nativeConfig.write(to: configBak)
            if fm.fileExists(atPath: modelCatalog.path) {
                try fm.removeItem(at: modelCatalog)
            }
            try catalogData.write(to: modelCatalog)
            try CodexNoProxyFixer.apply(openAIBaseURL: "http://127.0.0.1:9000/v1", openAIAPIKey: "sk-proxy")
            let envData = try Data(contentsOf: envPath)
            try CodexCredentialPolicy.clearCodexDesktopCookieCleanupPending(forCodexDir: dotCodex.path)

            let harness = ActivationHarness()
            harness.afterWriteAuthFileWithBackup = {
                check(fm.fileExists(atPath: defaultJournal), "CookieCommitFailure: Default Cookies-journal must exist before commit")
                check(Darwin.chflags(defaultJournal, UInt32(UF_IMMUTABLE)) == 0, "CookieCommitFailure: mark Default Cookies-journal immutable")
            }
            let target = ActivationTarget(authFileURL: managedB, expectedIdentity: identityB)
            var caughtCode: String?
            do {
                if isRestart {
                    try await harness.reapplySlice(selected: target, testCodexDir: dotCodex.path)
                } else {
                    harness.deactivateCodexProxyBeforeSwitch = {}
                    try await harness.activateSlice(selected: target, testCodexDir: dotCodex.path)
                }
            } catch let err as ProviderError {
                caughtCode = err.code
            }
            _ = Darwin.chflags(defaultJournal, 0)

            let authRestored = (try? Data(contentsOf: liveAuth)) == proxyStub
                && (try? Data(contentsOf: liveBak)) == dataC
                && (try? Data(contentsOf: liveStash)) == dataD
            let configRestored = (try? Data(contentsOf: configToml)) == proxyConfig
                && (try? Data(contentsOf: configBak)) == nativeConfig
                && (try? Data(contentsOf: envPath)) == envData
                && (try? Data(contentsOf: modelCatalog)) == catalogData
            let markerCleared = !fm.fileExists(atPath: pendingMarker.path)
            let cookiesIntact = countCookies(defaultCookies.path, whereClause: "host_key LIKE '%chatgpt%' OR host_key LIKE '%openai%'") == 3
                && countCookies(defaultCookies.path, whereClause: "host_key = 'github.com'") == 1
            print("PROXY_CONFIG_ROLLBACK cookieCommitFailure restart=\(isRestart) code=\(caughtCode ?? "nil") auth=\(authRestored) config=\(configRestored) markerCleared=\(markerCleared) cookiesIntact=\(cookiesIntact)")
            cookieCommitChecks.append(caughtCode == "codex_cookie_cleanup_failed" && authRestored && configRestored && markerCleared && cookiesIntact)
        }
        try? fm.removeItem(at: appSupportCodex)
        check(cookieCommitChecks.allSatisfy { $0 }, "RealConfig: codex_cookie_cleanup_failed must roll back auth, proxy config, pending marker, and cookies")

        // Case 2a: configRestored == false with pending cookie cleanup -> codex_cookie_cleanup_incomplete & watcher stays off
        try dataD.write(to: liveAuth)
        try? fm.removeItem(at: liveBak)
        try? fm.removeItem(at: liveStash)
        try? fm.removeItem(at: configBak)
        try? fm.removeItem(at: modelCatalog)
        try? fm.removeItem(at: envPath)
        try CodexCredentialPolicy.clearCodexDesktopCookieCleanupPending(forCodexDir: dotCodex.path)
        try nativeConfig.write(to: configToml)
        try fm.createDirectory(at: defaultCookies.deletingLastPathComponent(), withIntermediateDirectories: true)
        seedCookies(defaultCookies.path)

        try configManager.activate(baseURL: "http://127.0.0.1:9000/v1", bearerToken: "sk-proxy", model: "o3")
        let partialWatchedStub = try Data(contentsOf: liveAuth)
        try dataC.write(to: liveBak)
        check(Darwin.chflags(liveBak.path, UInt32(UF_IMMUTABLE)) == 0, "PartialRollback2a: mark .bak immutable")
        var partialCode2a: String?
        do {
            let harness = ActivationHarness()
            harness.deactivateCodexProxyBeforeSwitch = {}
            harness.beforeWriteAuthFileWithBackup = {
                try fm.createDirectory(at: configBak, withIntermediateDirectories: true)
            }
            try await harness.activateSlice(
                selected: ActivationTarget(authFileURL: managedB, expectedIdentity: identityB),
                testCodexDir: dotCodex.path
            )
        } catch let err as ProviderError {
            partialCode2a = err.code
        }
        _ = Darwin.chflags(liveBak.path, 0)
        try? fm.removeItem(at: configBak)
        try? fm.removeItem(at: appSupportCodex)
        let partialAuthRestored2a = (try? Data(contentsOf: liveAuth)) == partialWatchedStub
            && (try? Data(contentsOf: liveStash)) == dataD
        let pendingExists2a = fm.fileExists(atPath: pendingMarker.path)
        try dataD.write(to: liveAuth, options: .atomic)
        try await Task.sleep(for: .milliseconds(250))
        let watcherStayedOff = (try? Data(contentsOf: liveAuth)) == dataD
        print("PROXY_CONFIG_ROLLBACK partial2a code=\(partialCode2a ?? "nil") auth=\(partialAuthRestored2a) pending=\(pendingExists2a) watcherStayedOff=\(watcherStayedOff)")
        check(partialCode2a == "codex_cookie_cleanup_incomplete" && partialAuthRestored2a && pendingExists2a && watcherStayedOff,
              "RealConfig: configRestored == false with pending cookie cleanup must throw codex_cookie_cleanup_incomplete and keep authDirWatch off")

        // Case 2b: configRestored == false without pending cookie cleanup -> codex_auth_rollback_incomplete
        try CodexCredentialPolicy.clearCodexDesktopCookieCleanupPending(forCodexDir: dotCodex.path)
        try? fm.removeItem(at: liveStash)
        try? fm.removeItem(at: modelCatalog)
        try? fm.removeItem(at: envPath)
        try dataD.write(to: liveAuth)
        try dataC.write(to: liveBak)
        try proxyConfig.write(to: configToml)
        try nativeConfig.write(to: configBak)
        check(Darwin.chflags(liveBak.path, UInt32(UF_IMMUTABLE)) == 0, "PartialRollback2b: mark .bak immutable")
        var partialCode2b: String?
        do {
            let harness = ActivationHarness()
            harness.deactivateCodexProxyBeforeSwitch = {}
            harness.beforeWriteAuthFileWithBackup = {
                try fm.createDirectory(at: configBak, withIntermediateDirectories: true)
            }
            try await harness.activateSlice(
                selected: ActivationTarget(authFileURL: managedB, expectedIdentity: identityB),
                testCodexDir: dotCodex.path
            )
        } catch let err as ProviderError {
            partialCode2b = err.code
        }
        _ = Darwin.chflags(liveBak.path, 0)
        try? fm.removeItem(at: configBak)
        let partialAuthRestored2b = (try? Data(contentsOf: liveAuth)) == dataD
        let noPendingMarker2b = !fm.fileExists(atPath: pendingMarker.path)
        print("PROXY_CONFIG_ROLLBACK partial2b code=\(partialCode2b ?? "nil") auth=\(partialAuthRestored2b) noPending=\(noPendingMarker2b)")
        check(partialCode2b == "codex_auth_rollback_incomplete" && partialAuthRestored2b && noPendingMarker2b,
              "RealConfig: configRestored == false without pending cookie cleanup must throw codex_auth_rollback_incomplete")
        print("CODEX_CONFIG_ROLLBACK_REGRESSION_OK")
    }
}
