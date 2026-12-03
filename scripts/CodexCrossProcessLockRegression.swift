import Foundation
import Darwin
@testable import QuotaBackend

@main
struct CodexCrossProcessLockRegression {
    final class ClockBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value = Date()
        func get() -> Date { lock.withLock { value } }
        func advance(by seconds: TimeInterval) { lock.withLock { value = value.addingTimeInterval(seconds) } }
    }

    final class CounterBox: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func next() -> Int { lock.withLock { count += 1; return count } }
    }

    static var checks = 0
    static func check(_ value: @autoclosure () throws -> Bool, _ message: String) rethrows {
        checks += 1
        let result = try value()
        precondition(result, message)
    }

    static func jwt(iat: Int, account: String = "workspace", jti: String? = nil) throws -> String {
        var claims: [String: Any] = [
            "iat": iat, "exp": iat + 10 * 86400,
            "email": "test@example.invalid",
            "https://api.openai.com/auth": ["chatgpt_account_id": account, "chatgpt_user_id": "user"]
        ]
        if let jti { claims["jti"] = jti }
        let payload = try JSONSerialization.data(withJSONObject: claims, options: [.sortedKeys]).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "e30.\(payload).sig"
    }

    static func auth(iat: Int, refresh: String, oldHeuristic: Bool = false, account: String = "workspace", jti: String? = nil) throws -> Data {
        let token = try jwt(iat: iat, account: account, jti: jti ?? refresh)
        return try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt",
            "last_refresh": ISO8601DateFormatter().string(from: oldHeuristic ? Date().addingTimeInterval(-9 * 86400) : Date()),
            "tokens": ["access_token": token, "refresh_token": refresh, "id_token": token, "account_id": account]
        ], options: [.sortedKeys])
    }

    static func accessToken(fromAuthData data: Data) throws -> String {
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let tokens = json?["tokens"] as? [String: Any]
        guard let token = tokens?["access_token"] as? String else {
            preconditionFailure("Fixture auth JSON missing tokens.access_token")
        }
        return token
    }

    static func withMetadataOnlyEdit(_ data: Data, note: String) throws -> Data {
        guard var json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            preconditionFailure("Fixture auth JSON invalid")
        }
        json["note"] = note
        json["last_refresh"] = ISO8601DateFormatter().string(from: Date())
        return try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted])
    }

    static func holdLock(path: String, seconds: Double, replacement: Data? = nil) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-c", """
import base64, fcntl, os, sys, time
with open(sys.argv[1] + '.lock', 'a') as lock:
    fcntl.flock(lock, fcntl.LOCK_EX)
    print('ready', flush=True)
    time.sleep(float(sys.argv[2]))
    if len(sys.argv) > 3:
        target = sys.argv[1]
        temp = target + '.rotated'
        with open(temp, 'wb') as out:
            out.write(base64.b64decode(sys.argv[3]))
        os.replace(temp, target)
""", path, String(seconds)] + (replacement.map { [$0.base64EncodedString()] } ?? [])
        let ready = Pipe()
        process.standardOutput = ready
        try process.run()
        let signal = ready.fileHandleForReading.availableData
        check(String(data: signal, encoding: .utf8)?.contains("ready") == true, "child owns actual flock before provider starts")
        return process
    }

    static func main() async throws {
        if CommandLine.arguments.count >= 5, CommandLine.arguments[1] == "--restart-child-probe" {
            try await runRestartChildProbe(arguments: CommandLine.arguments)
            return
        }
        if CommandLine.arguments.count >= 6, CommandLine.arguments[1] == "--race-child-probe" {
            try await runRaceChildProbe(arguments: CommandLine.arguments)
            return
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("codex-process-lock-\(UUID().uuidString)")
        let codex = root.appendingPathComponent(".codex")
        try FileManager.default.createDirectory(at: codex, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = codex.appendingPathComponent("auth.json")
        let now = Int(Date().timeIntervalSince1970)
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        defer { StubURLProtocol.uninstall() }
        let provider = CodexProvider(homeDirectory: root.path, timeoutSeconds: 3)

        // A separate process rotates RT-0 -> RT-1 while owning the native lock.
        try auth(iat: now - 9 * 86400, refresh: "RT-0", oldHeuristic: true).write(to: file)
        let stale = try provider.loadCredentials(from: file.path)
        let rotated = try auth(iat: now, refresh: "RT-1")
        let child = try holdLock(path: file.path, seconds: 0.8, replacement: rotated)
        let started = Date()
        let adopted = try await provider.performSerializedRefresh(stale, fallbackRefreshToken: "RT-0", persistTo: [file.path])
        child.waitUntilExit()
        check(child.terminationStatus == 0, "rotating process exited successfully")
        check(Date().timeIntervalSince(started) >= 0.7, "provider waited for cross-process lock")
        check(adopted.refreshToken == "RT-1", "provider rereads and adopts rotation inside flock")
        check(StubURLProtocol.requests.isEmpty, "adopted access avoids duplicate OAuth POST")
        try check(try Data(contentsOf: file) == rotated, "rotation remains intact")

        // Both managed copies choose one lock even when callers reverse their order.
        let firstCopy = root.appendingPathComponent("a-managed.json")
        let lastCopy = root.appendingPathComponent("z-managed.json")
        let oldManaged = try auth(iat: now - 9 * 86400, refresh: "RT-0", oldHeuristic: true)
        try oldManaged.write(to: firstCopy)
        try oldManaged.write(to: lastCopy)
        let managed = try provider.loadCredentials(from: lastCopy.path)
        let linkedHolder = try holdLock(path: firstCopy.path, seconds: 0.7, replacement: rotated)
        let linkedStart = Date()
        let linkedAdopted = try await provider.performSerializedRefresh(managed, fallbackRefreshToken: "RT-0", persistTo: [lastCopy.path, firstCopy.path])
        linkedHolder.waitUntilExit()
        check(Date().timeIntervalSince(linkedStart) >= 0.6, "reordered linked copies share one deterministic file lock")
        check(linkedAdopted.refreshToken == "RT-1", "linked copy rotation is reread inside common lock")
        check(StubURLProtocol.requests.isEmpty, "linked adoption does not mint a token")

        // Waiting must remain bounded and cancellation must release our descriptor.
        let blocked = try holdLock(path: file.path, seconds: 0.7)
        let waiting = Task { try await provider.performSerializedRefresh(stale, fallbackRefreshToken: "RT-0", persistTo: [file.path]) }
        try await Task.sleep(nanoseconds: 150_000_000)
        waiting.cancel()
        do { _ = try await waiting.value; preconditionFailure("cancelled lock wait completed") }
        catch is CancellationError { check(true, "lock wait responds to task cancellation") }
        blocked.waitUntilExit()
        let afterCancel = try await provider.performSerializedRefresh(stale, fallbackRefreshToken: "RT-0", persistTo: [file.path])
        check(afterCancel.refreshToken == "RT-1", "cancelled wait does not leave held lock")

        let held = try holdLock(path: file.path, seconds: 0.7)
        let impatient = CodexProvider(homeDirectory: root.path, timeoutSeconds: 0.1)
        do { _ = try await impatient.performSerializedRefresh(stale, fallbackRefreshToken: "RT-0", persistTo: [file.path]); preconditionFailure("lock deadline ignored") }
        catch let error as ProviderError { check(error.code == "refresh_lock_timeout", "contended lock has a finite deadline") }
        held.waitUntilExit()

        // Old local heuristics do not prove server expiry while Desktop owns auth.
        try auth(iat: now - 9 * 86400, refresh: "RT-0", oldHeuristic: true).write(to: file)
        var activeProvider = provider
        activeProvider.desktopIsRunning = { true }
        let active = try activeProvider.loadCredentials(from: file.path)
        check(active.needsRefresh, "fixture really triggers proactive heuristic")
        check(activeProvider.deferProactiveRefresh(creds: active, paths: [file.path]), "active native account defers heuristic refresh")
        var stoppedProvider = provider
        stoppedProvider.desktopIsRunning = { false }
        stoppedProvider.externalCLIIsRunning = { false }
        check(!stoppedProvider.deferProactiveRefresh(creds: active, paths: [file.path]), "stopped Desktop and CLI retain normal refresh behavior")
        var cliProvider = provider
        cliProvider.desktopIsRunning = { false }
        cliProvider.externalCLIIsRunning = { true }
        check(cliProvider.deferProactiveRefresh(creds: active, paths: [file.path]), "running external Codex CLI defers proactive heuristic refresh")
        try auth(iat: now, refresh: "other", account: "other-workspace").write(to: file)
        check(!activeProvider.deferProactiveRefresh(creds: active, paths: [file.path]), "unrelated live account does not defer managed refresh")
        try auth(iat: now - 9 * 86400, refresh: "RT-0", oldHeuristic: true).write(to: file)
        let previousAuthFile = ProcessInfo.processInfo.environment["CODEX_AUTH_FILE"]
        setenv("CODEX_AUTH_FILE", file.path, 1)
        defer {
            if let previousAuthFile { setenv("CODEX_AUTH_FILE", previousAuthFile, 1) }
            else { unsetenv("CODEX_AUTH_FILE") }
        }
        StubURLProtocol.respond("https://chatgpt.com/backend-api/wham/usage", body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
        let automaticUsage = try await activeProvider.fetchUsage()
        check(automaticUsage.provider == "codex", "automatic native path fetch succeeds with live access")
        check(StubURLProtocol.requestedURLs == ["https://chatgpt.com/backend-api/wham/usage"], "automatic path tries usage without proactive OAuth")
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        let credential = AccountCredential(providerId: "codex", accountLabel: "test@example.invalid", authMethod: .authFile, credential: file.path)
        var readCount = 0
        let token = try await activeProvider.withCredential(credential) { creds, _ in
            readCount += 1
            return creds.refreshToken
        }
        check(readCount == 1 && token == "RT-0", "active usage reads current token before OAuth")
        check(StubURLProtocol.requests.isEmpty, "successful active usage never posts OAuth")

        // An actual access rejection still enters the protected refresh path.
        let replacement = try auth(iat: now, refresh: "RT-2")
        var rejectedReads = 0
        let refreshed = try await activeProvider.withCredential(credential) { creds, _ in
            rejectedReads += 1
            if rejectedReads == 1 {
                try replacement.write(to: file, options: .atomic)
                throw ProviderError("unauthorized", "stub rejected old access")
            }
            return creds.refreshToken
        }
        check(rejectedReads == 2 && refreshed == "RT-2", "401 recovers the rotated Desktop chain")
        check(StubURLProtocol.requests.isEmpty, "401 adopts newer disk access without duplicate refresh")
        // Desktop ownership must never suppress a needed refresh after a 401.
        try auth(iat: now - 9 * 86400, refresh: "RT-0", oldHeuristic: true).write(to: file)
        let mintedJSON = try JSONSerialization.jsonObject(with: auth(iat: now + 1, refresh: "RT-4")) as! [String: Any]
        let mintedTokens = mintedJSON["tokens"] as! [String: Any]
        let mintedBody = String(data: try JSONSerialization.data(withJSONObject: mintedTokens), encoding: .utf8)!
        StubURLProtocol.respond("https://auth.openai.com/oauth/token", body: mintedBody)
        var expiredReads = 0
        let minted = try await activeProvider.withCredential(credential) { creds, _ in
            expiredReads += 1
            if expiredReads == 1 { throw ProviderError("unauthorized", "stub expired access") }
            return creds.refreshToken
        }
        check(expiredReads == 2 && minted == "RT-4", "rejected live access can refresh even while Desktop runs")
        check(StubURLProtocol.requestedURLs == ["https://auth.openai.com/oauth/token"], "a real 401 causes exactly one protected OAuth POST")
        check(StubURLProtocol.requests.first?.headers["User-Agent"] == "codex-cli", "OAuth refresh sends codex-cli User-Agent via QuotaHTTP")
        let refreshedMode = ((try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o777
        check(refreshedMode == 0o600, "persisted refreshed auth.json retains 0600 permissions")

        // Switch serialization lock must wait behind an active cross-process flock.
        let switchHolder = try holdLock(path: file.path, seconds: 0.5)
        let switchWaitStart = Date()
        try await CodexCredentialPolicy.withSerializedAuthSwitch(
            codexDir: codex.path,
            identityLockKeys: ["ws:workspace:user"],
            homeDirectory: root.path,
            timeoutSeconds: 3
        ) {}
        switchHolder.waitUntilExit()
        check(Date().timeIntervalSince(switchWaitStart) >= 0.45, "withSerializedAuthSwitch waits behind cross-process auth.json.lock")

        // HTTP 403 and 429 on wham/usage must NEVER trigger OAuth token refresh, and ProviderEngine must back off / permanent-stop.
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        let forbiddenUsageURL = "https://chatgpt.com/backend-api/wham/usage"
        try auth(iat: now, refresh: "RT-403-check").write(to: file)
        let forbiddenCred = AccountCredential(
            id: "codex-403",
            providerId: "codex",
            accountLabel: "test@example.invalid",
            authMethod: .authFile,
            credential: file.path,
            metadata: ["accountId": "workspace", "workspaceUserId": "user"]
        )
        StubURLProtocol.respond(forbiddenUsageURL, status: 403, body: #"{"error":{"code":"forbidden","message":"Blocked"}}"#)
        do {
            _ = try await stoppedProvider.fetchUsage(with: forbiddenCred)
            preconditionFailure("HTTP 403 must throw forbidden")
        } catch let err as ProviderError {
            check(err.code == "forbidden", "generic HTTP 403 maps to forbidden (got \(err.code))")
        }
        check(!StubURLProtocol.requestedURLs.contains("https://auth.openai.com/oauth/token"), "HTTP 403 must never trigger OAuth refresh")

        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        StubURLProtocol.respond(forbiddenUsageURL, status: 403, body: #"{"error":{"code":"account_deactivated","message":"Account deactivated"}}"#)
        let backoffStore = AccountCredentialStore(readVaultData: { nil }, writeVaultData: { _ in })
        try backoffStore.saveCredential(forbiddenCred)
        let fakeClock = ClockBox()
        let backoffEngine = ProviderEngine(
            credentialStore: backoffStore,
            providersOverride: [stoppedProvider],
            homeDirectory: root.path,
            now: { fakeClock.get() }
        )
        let disabledFirst = await backoffEngine.fetchAllResults(for: stoppedProvider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        check(disabledFirst.first?.summary?.errorCode == "account_disabled", "403 account_deactivated maps to account_disabled")
        check(StubURLProtocol.requestedURLs == [forbiddenUsageURL], "account_deactivated hits usage once and never posts OAuth")
        let disabledSecond = await backoffEngine.fetchAllResults(for: stoppedProvider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        check(disabledSecond.first?.summary?.errorCode == "account_disabled", "permanent stop keeps account_disabled result")
        check(StubURLProtocol.requests.count == 1, "account_disabled permanently stops further HTTP until credential changes")

        // Changing credential file version clears permanent stop; HTTP 429 triggers cooldown backoff.
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        try auth(iat: now + 10, refresh: "RT-429-check").write(to: file)
        StubURLProtocol.respond(forbiddenUsageURL, status: 429, body: #"{"error":"rate_limit_exceeded"}"#)
        let limitedFirst = await backoffEngine.fetchAllResults(for: stoppedProvider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        check(limitedFirst.first?.summary?.errorCode == "rate_limited", "HTTP 429 maps to rate_limited")
        check(StubURLProtocol.requests.count == 1, "HTTP 429 sends one request and zero OAuth refresh")
        _ = await backoffEngine.fetchAllResults(for: stoppedProvider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        check(StubURLProtocol.requests.count == 1, "HTTP 429 cooldown blocks automatic re-polling during 30m backoff")
        fakeClock.advance(by: 31 * 60)
        StubURLProtocol.respond(forbiddenUsageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
        let recoveredAfterCooldown = await backoffEngine.fetchAllResults(for: stoppedProvider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        check(recoveredAfterCooldown.first?.ok == true && StubURLProtocol.requests.count == 2, "automatic polling resumes cleanly after cooldown expires")

        // Native-only Codex permanent stop overrides cached OK snapshot and clears cleanly via purgePersistedSnapshots fallback.
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        let nativeOnlyStore = AccountCredentialStore(readVaultData: { nil }, writeVaultData: { _ in })
        let nativeClock = ClockBox()
        let nativeEngine = ProviderEngine(
            credentialStore: nativeOnlyStore,
            providersOverride: [stoppedProvider],
            homeDirectory: root.path,
            now: { nativeClock.get() }
        )
        StubURLProtocol.respond(forbiddenUsageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
        let nativeInitialOK = await nativeEngine.fetchAllResults(for: stoppedProvider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        check(nativeInitialOK.first?.ok == true && StubURLProtocol.requests.count == 1, "native-only active Codex initial poll succeeds")
        StubURLProtocol.respond(forbiddenUsageURL, status: 403, body: #"{"error":{"code":"account_deactivated","message":"Deactivated"}}"#)
        let nativeDisabled = await nativeEngine.fetchAllResults(for: stoppedProvider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        check(nativeDisabled.first?.summary?.errorCode == "account_disabled" && StubURLProtocol.requests.count == 2, "native-only 403 account_deactivated records permanent stop")
        let nativeStopped = await nativeEngine.fetchAllResults(for: stoppedProvider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        check(nativeStopped.first?.summary?.errorCode == "account_disabled" && StubURLProtocol.requests.count == 2, "native-only permanent stop blocks repeat HTTP")
        let nativeCachedAfterStop = await nativeEngine.fetchSingle(id: "codex")
        check(nativeCachedAfterStop?.summary?.errorCode == "account_disabled", "native-only permanent stop must replace stale OK cachedCodexActiveResult")
        await nativeEngine.purgePersistedSnapshots(providerId: "codex", accountIds: ["workspace"])
        StubURLProtocol.respond(forbiddenUsageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
        let nativeAfterPurge = await nativeEngine.fetchAllResults(for: stoppedProvider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        check(nativeAfterPurge.first?.ok == true && StubURLProtocol.requests.count == 3, "purgePersistedSnapshots fallback clears native-only backoff state")

        // Overlapping native-only polls for the same auth version coalesce via SingleFlight:
        // first 403 account_deactivated must return account_disabled to both waiters with 1 GET total and 0 OAuth POSTs.
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        let overlap403Counter = CounterBox()
        StubURLProtocol.respond(forbiddenUsageURL) { _ in
            let hit = overlap403Counter.next()
            if hit == 1 {
                Thread.sleep(forTimeInterval: 0.12)
                return (403, #"{"error":{"code":"account_deactivated","message":"Account deactivated"}}"#)
            }
            return (200, "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
        }
        let overlapProvider = stoppedProvider
        let overlap403Engine = ProviderEngine(
            credentialStore: nativeOnlyStore,
            providersOverride: [overlapProvider],
            homeDirectory: root.path,
            now: { nativeClock.get() }
        )
        async let overlapA = overlap403Engine.fetchAllResults(for: overlapProvider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        async let overlapB = overlap403Engine.fetchAllResults(for: overlapProvider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        let (resA, resB) = await (overlapA, overlapB)
        check(resA.first?.summary?.errorCode == "account_disabled" && resB.first?.summary?.errorCode == "account_disabled",
              "overlapping native-only 403 terminal polls must both return account_disabled")
        check(StubURLProtocol.requests.count == 1 && !StubURLProtocol.requestedURLs.contains("https://auth.openai.com/oauth/token"),
              "overlapping native-only 403 terminal polls must send exactly 1 GET and 0 OAuth POSTs (got \(StubURLProtocol.requests.count))")
        let overlapCached = await overlap403Engine.fetchSingle(id: "codex")
        let overlapAfter = await overlap403Engine.fetchAllResults(for: overlapProvider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        check(overlapCached?.summary?.errorCode == "account_disabled"
              && overlapAfter.first?.summary?.errorCode == "account_disabled"
              && StubURLProtocol.requests.count == 1,
              "terminal stop committed by coalesced native-only flight must block follow-up polls with 0 extra HTTP")

        // Overlapping native-only 429 polls coalesce to 1 GET and enforce cooldown for both waiters and follow-ups.
        try auth(iat: now + 20, refresh: "RT-overlap-429").write(to: file)
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        let overlap429Counter = CounterBox()
        StubURLProtocol.respond(forbiddenUsageURL) { _ in
            let hit = overlap429Counter.next()
            if hit == 1 {
                Thread.sleep(forTimeInterval: 0.12)
                return (429, #"{"error":"rate_limit_exceeded"}"#)
            }
            return (200, "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
        }
        async let limitA = overlap403Engine.fetchAllResults(for: overlapProvider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        async let limitB = overlap403Engine.fetchAllResults(for: overlapProvider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        let (limResA, limResB) = await (limitA, limitB)
        check(limResA.first?.summary?.errorCode == "rate_limited" && limResB.first?.summary?.errorCode == "rate_limited",
              "overlapping native-only 429 polls must both return rate_limited")
        let limitFollowUp = await overlap403Engine.fetchAllResults(for: overlapProvider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        check(limitFollowUp.first?.summary?.errorCode == "rate_limited"
              && StubURLProtocol.requests.count == 1
              && !StubURLProtocol.requestedURLs.contains("https://auth.openai.com/oauth/token"),
              "overlapping native-only 429 polls must send 1 GET total and block follow-ups during cooldown")

        // §7.1: Poll A refreshes V0 -> V1 on disk, GET is held, Poll B arrives AFTER V1 is written ->
        // 403 account_deactivated must commit terminal stop for V1 and coalesce both waiters with 1 POST + 1 GET.
        let oauthTokenURL = "https://auth.openai.com/oauth/token"
        let selfRot403V0 = try auth(iat: now - 9 * 86400, refresh: "RT-self-403-v0", oldHeuristic: true)
        try selfRot403V0.write(to: file)
        let selfRot403JWT = try jwt(iat: now + 25)
        let selfRot403RefreshBody = #"{"access_token":"\#(selfRot403JWT)","refresh_token":"RT-self-403-v1","id_token":"\#(selfRot403JWT)"}"#
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        let (selfRot403StartedStream, selfRot403StartedCont) = AsyncStream<Void>.makeStream()
        let selfRot403Release = DispatchSemaphore(value: 0)
        let selfRot403UsageHits = CounterBox()
        StubURLProtocol.respond(oauthTokenURL, status: 200, body: selfRot403RefreshBody)
        StubURLProtocol.respond(forbiddenUsageURL) { _ in
            let hit = selfRot403UsageHits.next()
            if hit == 1 {
                selfRot403StartedCont.yield(())
                selfRot403StartedCont.finish()
                _ = selfRot403Release.wait(timeout: .now() + 5)
                return (403, #"{"error":{"code":"account_deactivated","message":"Account deactivated"}}"#)
            }
            return (200, "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
        }
        let selfRot403Engine = ProviderEngine(
            credentialStore: nativeOnlyStore,
            providersOverride: [overlapProvider],
            homeDirectory: root.path,
            now: { nativeClock.get() }
        )
        let selfRot403TaskA = Task {
            await selfRot403Engine.fetchAllResults(for: overlapProvider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        }
        var selfRot403Iter = selfRot403StartedStream.makeAsyncIterator()
        let selfRot403Arrived = await selfRot403Iter.next() != nil
        check(selfRot403Arrived,
              "[§7.1] 403 self-rotation poll A must reach held GET after OAuth refresh")
        let selfRot403DiskV1 = try Data(contentsOf: file)
        check(selfRot403DiskV1 != selfRot403V0
              && String(data: selfRot403DiskV1, encoding: .utf8)?.contains("RT-self-403-v1") == true,
              "[§7.1] V1 must already be persisted on disk before launching poll B")
        let selfRot403TaskB = Task {
            await selfRot403Engine.fetchAllResults(for: overlapProvider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        }
        try await Task.sleep(nanoseconds: 60_000_000)
        selfRot403Release.signal()
        let selfRot403ResA = await selfRot403TaskA.value
        let selfRot403ResB = await selfRot403TaskB.value
        let selfRot403Cached = await selfRot403Engine.fetchSingle(id: "codex")
        let selfRot403Follow = await selfRot403Engine.fetchAllResults(for: overlapProvider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        let selfRot403Posts = StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count
        let selfRot403Gets = StubURLProtocol.requestedURLs.filter { $0 == forbiddenUsageURL }.count
        check(selfRot403ResA.first?.summary?.errorCode == "account_disabled"
              && selfRot403ResB.first?.summary?.errorCode == "account_disabled"
              && selfRot403Cached?.summary?.errorCode == "account_disabled"
              && selfRot403Follow.first?.summary?.errorCode == "account_disabled",
              "[§7.1] V0->V1 self-rotation 403 must keep both waiters, cache, and follow-up at account_disabled")
        check(selfRot403Posts == 1 && selfRot403Gets == 1,
              "[§7.1] V0->V1 self-rotation 403 must send exactly 1 POST + 1 GET and 0 follow-ups (posts=\(selfRot403Posts), gets=\(selfRot403Gets))")

        // §7.1: Same V0 -> V1 self-rotation race for HTTP 429 cooldown.
        let selfRot429V0 = try auth(iat: now - 9 * 86400, refresh: "RT-self-429-v0", oldHeuristic: true)
        try selfRot429V0.write(to: file)
        let selfRot429JWT = try jwt(iat: now + 26)
        let selfRot429RefreshBody = #"{"access_token":"\#(selfRot429JWT)","refresh_token":"RT-self-429-v1","id_token":"\#(selfRot429JWT)"}"#
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        let (selfRot429StartedStream, selfRot429StartedCont) = AsyncStream<Void>.makeStream()
        let selfRot429Release = DispatchSemaphore(value: 0)
        let selfRot429UsageHits = CounterBox()
        StubURLProtocol.respond(oauthTokenURL, status: 200, body: selfRot429RefreshBody)
        StubURLProtocol.respond(forbiddenUsageURL) { _ in
            let hit = selfRot429UsageHits.next()
            if hit == 1 {
                selfRot429StartedCont.yield(())
                selfRot429StartedCont.finish()
                _ = selfRot429Release.wait(timeout: .now() + 5)
                return (429, #"{"error":"rate_limit_exceeded"}"#)
            }
            return (200, "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
        }
        let selfRot429Engine = ProviderEngine(
            credentialStore: nativeOnlyStore,
            providersOverride: [overlapProvider],
            homeDirectory: root.path,
            snapshotStore: QuotaSnapshotStore.store(homeDirectory: root.appendingPathComponent("self-rot-429-snaps").path),
            now: { nativeClock.get() }
        )
        let selfRot429TaskA = Task {
            await selfRot429Engine.fetchAllResults(for: overlapProvider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        }
        var selfRot429Iter = selfRot429StartedStream.makeAsyncIterator()
        let selfRot429Arrived = await selfRot429Iter.next() != nil
        check(selfRot429Arrived,
              "[§7.1] 429 self-rotation poll A must reach held GET after OAuth refresh")
        let selfRot429DiskV1 = try Data(contentsOf: file)
        check(selfRot429DiskV1 != selfRot429V0
              && String(data: selfRot429DiskV1, encoding: .utf8)?.contains("RT-self-429-v1") == true,
              "[§7.1] 429 V1 must already be persisted on disk before launching poll B")
        let selfRot429TaskB = Task {
            await selfRot429Engine.fetchAllResults(for: overlapProvider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        }
        try await Task.sleep(nanoseconds: 60_000_000)
        selfRot429Release.signal()
        let selfRot429ResA = await selfRot429TaskA.value
        let selfRot429ResB = await selfRot429TaskB.value
        let selfRot429Follow = await selfRot429Engine.fetchAllResults(for: overlapProvider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        let selfRot429Posts = StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count
        let selfRot429Gets = StubURLProtocol.requestedURLs.filter { $0 == forbiddenUsageURL }.count
        check(selfRot429ResA.first?.summary?.errorCode == "rate_limited"
              && selfRot429ResB.first?.summary?.errorCode == "rate_limited"
              && selfRot429Follow.first?.summary?.errorCode == "rate_limited",
              "[§7.1] V0->V1 self-rotation 429 must keep both waiters and follow-up at rate_limited")
        check(selfRot429Posts == 1 && selfRot429Gets == 1,
              "[§7.1] V0->V1 self-rotation 429 must send exactly 1 POST + 1 GET and 0 follow-ups (posts=\(selfRot429Posts), gets=\(selfRot429Gets))")

        // §7.1 external auth replacement: if an external actor writes V2 while poll A (on V0) is in flight,
        // stale V0 403 must NOT poison cache/backoff, and V2 must be re-evaluated cleanly.
        let externalV0 = try auth(iat: now + 30, refresh: "RT-ext-v0")
        let externalV2 = try auth(iat: now + 40, refresh: "RT-ext-v2")
        try externalV0.write(to: file)
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        let (extStartedStream, extStartedCont) = AsyncStream<Void>.makeStream()
        let extRelease = DispatchSemaphore(value: 0)
        let extHits = CounterBox()
        StubURLProtocol.respond(forbiddenUsageURL) { _ in
            let hit = extHits.next()
            if hit == 1 {
                extStartedCont.yield(())
                extStartedCont.finish()
                _ = extRelease.wait(timeout: .now() + 5)
                return (403, #"{"error":{"code":"account_deactivated","message":"Stale V0 deactivated"}}"#)
            }
            return (200, "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
        }
        let externalEngine = ProviderEngine(
            credentialStore: nativeOnlyStore,
            providersOverride: [overlapProvider],
            homeDirectory: root.path,
            snapshotStore: QuotaSnapshotStore.store(homeDirectory: root.appendingPathComponent("external-v2-snaps").path),
            now: { nativeClock.get() }
        )
        let extTaskA = Task {
            await externalEngine.fetchAllResults(for: overlapProvider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        }
        var extIter = extStartedStream.makeAsyncIterator()
        let extArrived = await extIter.next() != nil
        check(extArrived,
              "[§7.1] external-replacement poll A must reach held GET on V0")
        try externalV2.write(to: file)
        let extTaskB = Task {
            await externalEngine.fetchAllResults(for: overlapProvider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        }
        try await Task.sleep(nanoseconds: 60_000_000)
        extRelease.signal()
        let extResA = await extTaskA.value
        let extResB = await extTaskB.value
        let extCached = await externalEngine.fetchSingle(id: "codex")
        let extGets = StubURLProtocol.requestedURLs.filter { $0 == forbiddenUsageURL }.count
        check(extResA.first?.ok == true && extResB.first?.ok == true && extCached?.ok == true && extGets == 2,
              "[§7.1] external auth replacement V0->V2 must skip committing stale V0 stop and re-evaluate V2 once (gets=\(extGets))")

        try await runAdoptProvenanceChecks(
            root: root, file: file, now: now, overlapProvider: overlapProvider,
            nativeOnlyStore: nativeOnlyStore, nativeClock: nativeClock,
            oauthTokenURL: oauthTokenURL, forbiddenUsageURL: forbiddenUsageURL
        )
        try await runUnpersistedMintChecks(
            root: root, file: file, now: now, overlapProvider: overlapProvider,
            nativeOnlyStore: nativeOnlyStore, nativeClock: nativeClock,
            oauthTokenURL: oauthTokenURL, forbiddenUsageURL: forbiddenUsageURL
        )

        // Structured-only 403 classification: negated diagnostics and non-JSON HTML must never become account_disabled.
        check(CodexCredentialPolicy.usageForbiddenError(data: Data(#"{"error":{"code":"account_deactivated"}}"#.utf8)).code == "account_disabled",
              "structured error.code=account_deactivated maps to account_disabled")
        check(CodexCredentialPolicy.usageForbiddenError(data: Data(#"{"detail":{"code":"account_deactivated"}}"#.utf8)).code == "account_disabled",
              "structured detail.code=account_deactivated maps to account_disabled")
        check(CodexCredentialPolicy.usageForbiddenError(data: Data(#"{"error":{"code":"policy_temporarily_unavailable","message":"Try again"},"diagnostics":{"suspended":false}}"#.utf8)).code == "forbidden",
              "transient 403 with negated suspended:false diagnostic must stay temporary forbidden")
        check(CodexCredentialPolicy.usageForbiddenError(data: Data("<html><body>account suspended</body></html>".utf8)).code == "forbidden",
              "non-JSON 403 body must stay temporary forbidden")

        // Atomic 0600-at-birth publish: new file, replacing 0644 file, and pre-publish failure leaving target intact with zero temp debris.
        let atomicDir = root.appendingPathComponent("atomic-0600", isDirectory: true)
        let atomicNew = atomicDir.appendingPathComponent("new.json")
        let initialSecret = Data("{\"secret\":\"v1\"}".utf8)
        try CodexCredentialPolicy.writePrivateAuthData(initialSecret, to: atomicNew, homeDirectory: root.path)
        let newPerms = ((try FileManager.default.attributesOfItem(atPath: atomicNew.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o777
        let newContents = try Data(contentsOf: atomicNew)
        check(newPerms == 0o600 && newContents == initialSecret, "writePrivateAuthData creates new file at 0600")
        let atomicLegacy = atomicDir.appendingPathComponent("legacy-0644.json")
        try Data("{\"secret\":\"old\"}".utf8).write(to: atomicLegacy)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: atomicLegacy.path)
        let updatedSecret = Data("{\"secret\":\"v2\"}".utf8)
        try CodexCredentialPolicy.writePrivateAuthData(updatedSecret, to: atomicLegacy, homeDirectory: root.path)
        let replacedPerms = ((try FileManager.default.attributesOfItem(atPath: atomicLegacy.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o777
        let replacedContents = try Data(contentsOf: atomicLegacy)
        check(replacedPerms == 0o600 && replacedContents == updatedSecret, "writePrivateAuthData replaces 0644 target atomically with 0600")
        var prePublishFailed = false
        var origLimit = rlimit()
        if getrlimit(RLIMIT_FSIZE, &origLimit) == 0 {
            let prevSig = signal(SIGXFSZ, SIG_IGN)
            var tinyLimit = rlimit(rlim_cur: 32, rlim_max: origLimit.rlim_max)
            _ = setrlimit(RLIMIT_FSIZE, &tinyLimit)
            defer {
                _ = setrlimit(RLIMIT_FSIZE, &origLimit)
                _ = signal(SIGXFSZ, prevSig)
            }
            do {
                try CodexCredentialPolicy.writePrivateAuthData(Data(repeating: 0x41, count: 512), to: atomicLegacy, homeDirectory: root.path)
            } catch {
                prePublishFailed = true
            }
        }
        let survivingPerms = ((try FileManager.default.attributesOfItem(atPath: atomicLegacy.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o777
        let survivingContents = try Data(contentsOf: atomicLegacy)
        let leftoverTemps = ((try? FileManager.default.contentsOfDirectory(atPath: atomicDir.path)) ?? []).filter { $0.contains(".tmp.") }
        check(prePublishFailed && survivingPerms == 0o600 && survivingContents == updatedSecret && leftoverTemps.isEmpty,
              "pre-publish write failure must keep original 0600 file intact and unlink staging temp file")

        // Pre-existing 0644 .lock file must be tightened to 0600 when acquired by withCodexAuthFileLock.
        let lockPermsDir = root.appendingPathComponent("lock-perms", isDirectory: true)
        let lockPermsAuth = lockPermsDir.appendingPathComponent("auth.json")
        let lockPermsLock = lockPermsDir.appendingPathComponent("auth.json.lock")
        try FileManager.default.createDirectory(at: lockPermsDir, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: lockPermsLock)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: lockPermsLock.path)
        try await CodexCredentialPolicy.withCodexAuthFileLock(paths: [lockPermsAuth.path], homeDirectory: root.path) {
            let mode = ((try FileManager.default.attributesOfItem(atPath: lockPermsLock.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o777
            check(mode == 0o600, "withCodexAuthFileLock must tighten pre-existing 0644 lock file to 0600 (got \(String(mode, radix: 8)))")
        }
        // Immutable 0644 .lock file fails closed at open(O_RDWR) and direct open-fd helper surfaces .failed(errno: EPERM) without masking errors.
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: lockPermsLock.path)
        check(Darwin.chflags(lockPermsLock.path, UInt32(UF_IMMUTABLE)) == 0, "must mark lock file immutable for permission failure test")
        defer { _ = Darwin.chflags(lockPermsLock.path, 0) }
        let immLockFD = Darwin.open(lockPermsLock.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        check(immLockFD >= 0, "must open immutable 0644 lock file read-only")
        let lockTightenResult = CodexCredentialPolicy.tightenOpenRegularFilePermissions(fd: immLockFD)
        _ = Darwin.close(immLockFD)
        check(lockTightenResult == .failed(errno: EPERM), "tightenOpenRegularFilePermissions must report .failed(errno: EPERM) on immutable lock (got \(lockTightenResult))")
        var immutableLockThrew = false
        do {
            try await CodexCredentialPolicy.withCodexAuthFileLock(paths: [lockPermsAuth.path], homeDirectory: root.path) {}
        } catch let error as ProviderError {
            immutableLockThrew = error.code == "refresh_lock_failed" && !error.message.contains("/")
        }
        let immutableLockMode = ((try FileManager.default.attributesOfItem(atPath: lockPermsLock.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o777
        check(immutableLockThrew && immutableLockMode == 0o644,
              "withCodexAuthFileLock must fail closed with redacted refresh_lock_failed on immutable 0644 lock file")
        check(Darwin.chflags(lockPermsLock.path, 0) == 0, "must clear UF_IMMUTABLE on lock fixture")
        // Actual native+managed discovery must skip a duplicate BEFORE HTTP.
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        let usageURL = "https://chatgpt.com/backend-api/wham/usage"
        StubURLProtocol.respond(usageURL, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
        let freshData = try auth(iat: now, refresh: "RT-fresh")
        try freshData.write(to: file)
        let managedURL = root.appendingPathComponent("managed.json")
        try freshData.write(to: managedURL)
        let memoryStore = AccountCredentialStore(readVaultData: { nil }, writeVaultData: { _ in })
        try memoryStore.saveCredential(AccountCredential(id: "managed", providerId: "codex", authMethod: .authFile,
            credential: managedURL.path, metadata: ["accountId": "workspace", "workspaceUserId": "user"]))
        let engine = ProviderEngine(credentialStore: memoryStore)
        let managedResults = await engine.fetchAllResults(for: stoppedProvider)
        check(managedResults.count == 1 && managedResults[0].ok, "native duplicate does not add a ghost failure")
        check(StubURLProtocol.requests.count == 1, "native and managed same identity send one usage HTTP request")
        _ = await engine.fetchAllResults(for: stoppedProvider, useRecentResults: true)
        check(StubURLProtocol.requests.count == 1, "background recency covers automatic native scan too")
        try memoryStore.deleteCredential(AccountCredential(id: "managed", providerId: "codex", authMethod: .authFile, credential: managedURL.path))
        let afterManagedDelete = await engine.fetchAllResults(for: stoppedProvider, useRecentResults: true)
        check(afterManagedDelete.count == 1 && afterManagedDelete[0].ok, "deleting managed credential must not hide native auth under cached empty excluded scan")
        let emptyStore = AccountCredentialStore(readVaultData: { nil }, writeVaultData: { _ in })
        let cancelEngine = ProviderEngine(credentialStore: emptyStore)
        let cancelledNative = Task { await cancelEngine.fetchAllResults(for: stoppedProvider) }
        cancelledNative.cancel()
        _ = await cancelledNative.value
        let recoveredNative = await cancelEngine.fetchAllResults(for: stoppedProvider, useRecentResults: true)
        check(recoveredNative.count == 1 && recoveredNative[0].ok, "cancelled automatic scan must not poison 90s recency cache")
        // Automatic-only CODEX_AUTH_DIR contexts share the same serial lane.
        let directory = root.appendingPathComponent("discovered")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try auth(iat: now, refresh: "RT-A", account: "A").write(to: directory.appendingPathComponent("codex-a.json"))
        try auth(iat: now, refresh: "RT-B", account: "B").write(to: directory.appendingPathComponent("codex-b.json"))
        let previousDirectory = ProcessInfo.processInfo.environment["CODEX_AUTH_DIR"]
        unsetenv("CODEX_AUTH_FILE")
        setenv("CODEX_AUTH_DIR", directory.path, 1)
        defer {
            if let previousDirectory { setenv("CODEX_AUTH_DIR", previousDirectory, 1) }
            else { unsetenv("CODEX_AUTH_DIR") }
        }
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        var timestamps: [Date] = []
        StubURLProtocol.respond(usageURL) { _ in
            timestamps.append(Date())
            return (200, "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
        }
        let discovered = await stoppedProvider.fetchAllAccounts()
        check(discovered.count == 3 && timestamps.count == 3, "three automatic contexts fetch once each")
        for pair in zip(timestamps, timestamps.dropFirst()) {
            check(pair.1.timeIntervalSince(pair.0) >= 0.8, "automatic contexts retain800ms minimum gap")
        }
        print("PASS: \(checks) Codex cross-process lock and active-account deferral regression checks")
    }

    static func runAdoptProvenanceChecks(
        root: URL,
        file: URL,
        now: Int,
        overlapProvider: CodexProvider,
        nativeOnlyStore: AccountCredentialStore,
        nativeClock: ClockBox,
        oauthTokenURL: String,
        forbiddenUsageURL: String
    ) async throws {
        // §9: V0 GET 401 -> V2 already written on disk (adopted read-only, 0 OAuth POST, 0 file write) ->
        // V2 GET 403 account_deactivated must commit terminal stop for V2 without retrying V2 inside the same fetch.
        let adopt403V0 = try auth(iat: now + 50, refresh: "RT-adopt-403-v0")
        let adopt403V2 = try auth(iat: now + 60, refresh: "RT-adopt-403-v2")
        let adopt403V0JWT = try accessToken(fromAuthData: adopt403V0)
        let adopt403V2JWT = try accessToken(fromAuthData: adopt403V2)
        try adopt403V0.write(to: file)
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        let (adopt403Hit1Stream, adopt403Hit1Cont) = AsyncStream<Void>.makeStream()
        let adopt403Hit1Release = DispatchSemaphore(value: 0)
        let adopt403Hits = CounterBox()
        StubURLProtocol.respond(forbiddenUsageURL) { _ in
            let hit = adopt403Hits.next()
            if hit == 1 {
                adopt403Hit1Cont.yield(())
                adopt403Hit1Cont.finish()
                _ = adopt403Hit1Release.wait(timeout: .now() + 5)
                return (401, #"{"error":{"code":"invalid_token","message":"Expired"}}"#)
            }
            if hit == 2 {
                return (403, #"{"error":{"code":"account_deactivated","message":"Deactivated"}}"#)
            }
            return (200, "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
        }
        let adopt403Engine = ProviderEngine(
            credentialStore: nativeOnlyStore,
            providersOverride: [overlapProvider],
            homeDirectory: root.path,
            snapshotStore: QuotaSnapshotStore.store(homeDirectory: root.appendingPathComponent("adopt-403-snaps").path),
            now: { nativeClock.get() }
        )
        let adopt403Task = Task {
            await adopt403Engine.fetchAllResults(for: overlapProvider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        }
        var adopt403Iter = adopt403Hit1Stream.makeAsyncIterator()
        let adopt403Arrived = await adopt403Iter.next() != nil
        check(adopt403Arrived, "[§9] 401-adopt 403 test must reach held V0 GET")
        try adopt403V2.write(to: file)
        adopt403Hit1Release.signal()
        let adopt403First = await adopt403Task.value
        let adopt403Cached = await adopt403Engine.fetchSingle(id: "codex")
        let adopt403Follow = await adopt403Engine.fetchAllResults(for: overlapProvider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        let adopt403Posts = StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count
        let adopt403Gets = StubURLProtocol.requests.filter { $0.url == forbiddenUsageURL }
        let adopt403AuthHeaders = adopt403Gets.map { $0.headers["Authorization"] ?? "" }
        let adopt403DiskAfter = try Data(contentsOf: file)
        check(adopt403First.first?.summary?.errorCode == "account_disabled"
              && adopt403Cached?.summary?.errorCode == "account_disabled"
              && adopt403Follow.first?.summary?.errorCode == "account_disabled",
              "[§9] V0 401 -> adopt V2 -> 403 must return account_disabled on first fetch, cache, and follow-up")
        check(adopt403Posts == 0
              && adopt403Gets.count == 2
              && adopt403AuthHeaders == ["Bearer \(adopt403V0JWT)", "Bearer \(adopt403V2JWT)"]
              && adopt403DiskAfter == adopt403V2,
              "[§9] V0 401 -> adopt V2 -> 403 must perform 0 POST, 2 GETs [V0, V2], 0 follow-ups, and leave V2 untouched on disk (posts=\(adopt403Posts), gets=\(adopt403Gets.count))")

        // §9: V0 GET 401 -> V2 already on disk -> V2 GET 429 rate_limit_exceeded must commit cooldown for V2.
        let adopt429V0 = try auth(iat: now + 70, refresh: "RT-adopt-429-v0")
        let adopt429V2 = try auth(iat: now + 80, refresh: "RT-adopt-429-v2")
        let adopt429V0JWT = try accessToken(fromAuthData: adopt429V0)
        let adopt429V2JWT = try accessToken(fromAuthData: adopt429V2)
        try adopt429V0.write(to: file)
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        let (adopt429Hit1Stream, adopt429Hit1Cont) = AsyncStream<Void>.makeStream()
        let adopt429Hit1Release = DispatchSemaphore(value: 0)
        let adopt429Hits = CounterBox()
        StubURLProtocol.respond(forbiddenUsageURL) { _ in
            let hit = adopt429Hits.next()
            if hit == 1 {
                adopt429Hit1Cont.yield(())
                adopt429Hit1Cont.finish()
                _ = adopt429Hit1Release.wait(timeout: .now() + 5)
                return (401, #"{"error":{"code":"invalid_token","message":"Expired"}}"#)
            }
            if hit == 2 {
                return (429, #"{"error":"rate_limit_exceeded"}"#)
            }
            return (200, "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
        }
        let adopt429Engine = ProviderEngine(
            credentialStore: nativeOnlyStore,
            providersOverride: [overlapProvider],
            homeDirectory: root.path,
            snapshotStore: QuotaSnapshotStore.store(homeDirectory: root.appendingPathComponent("adopt-429-snaps").path),
            now: { nativeClock.get() }
        )
        let adopt429Task = Task {
            await adopt429Engine.fetchAllResults(for: overlapProvider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        }
        var adopt429Iter = adopt429Hit1Stream.makeAsyncIterator()
        let adopt429Arrived = await adopt429Iter.next() != nil
        check(adopt429Arrived, "[§9] 401-adopt 429 test must reach held V0 GET")
        try adopt429V2.write(to: file)
        adopt429Hit1Release.signal()
        let adopt429First = await adopt429Task.value
        let adopt429Follow = await adopt429Engine.fetchAllResults(for: overlapProvider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        let adopt429Posts = StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count
        let adopt429Gets = StubURLProtocol.requests.filter { $0.url == forbiddenUsageURL }
        let adopt429AuthHeaders = adopt429Gets.map { $0.headers["Authorization"] ?? "" }
        let adopt429DiskAfter = try Data(contentsOf: file)
        check(adopt429First.first?.summary?.errorCode == "rate_limited"
              && adopt429Follow.first?.summary?.errorCode == "rate_limited",
              "[§9] V0 401 -> adopt V2 -> 429 must return rate_limited on first fetch and follow-up during cooldown")
        check(adopt429Posts == 0
              && adopt429Gets.count == 2
              && adopt429AuthHeaders == ["Bearer \(adopt429V0JWT)", "Bearer \(adopt429V2JWT)"]
              && adopt429DiskAfter == adopt429V2,
              "[§9] V0 401 -> adopt V2 -> 429 must perform 0 POST, 2 GETs [V0, V2], 0 follow-ups, and leave V2 untouched on disk (posts=\(adopt429Posts), gets=\(adopt429Gets.count))")

        // §9: If external actor writes V3 AFTER adopted V2 is dispatched, V2's 403 must NOT poison V3.
        let adoptV3V0 = try auth(iat: now + 90, refresh: "RT-adopt-v3-v0")
        let adoptV3V2 = try auth(iat: now + 100, refresh: "RT-adopt-v3-v2")
        let adoptV3V3 = try auth(iat: now + 110, refresh: "RT-adopt-v3-v3")
        let adoptV3V0JWT = try accessToken(fromAuthData: adoptV3V0)
        let adoptV3V2JWT = try accessToken(fromAuthData: adoptV3V2)
        let adoptV3V3JWT = try accessToken(fromAuthData: adoptV3V3)
        try adoptV3V0.write(to: file)
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        let (adoptV3Hit1Stream, adoptV3Hit1Cont) = AsyncStream<Void>.makeStream()
        let adoptV3Hit1Release = DispatchSemaphore(value: 0)
        let (adoptV3Hit2Stream, adoptV3Hit2Cont) = AsyncStream<Void>.makeStream()
        let adoptV3Hit2Release = DispatchSemaphore(value: 0)
        let adoptV3Hits = CounterBox()
        StubURLProtocol.respond(forbiddenUsageURL) { _ in
            let hit = adoptV3Hits.next()
            if hit == 1 {
                adoptV3Hit1Cont.yield(())
                adoptV3Hit1Cont.finish()
                _ = adoptV3Hit1Release.wait(timeout: .now() + 5)
                return (401, #"{"error":{"code":"invalid_token","message":"Expired"}}"#)
            }
            if hit == 2 {
                adoptV3Hit2Cont.yield(())
                adoptV3Hit2Cont.finish()
                _ = adoptV3Hit2Release.wait(timeout: .now() + 5)
                return (403, #"{"error":{"code":"account_deactivated","message":"V2 deactivated"}}"#)
            }
            return (200, "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
        }
        let adoptV3Engine = ProviderEngine(
            credentialStore: nativeOnlyStore,
            providersOverride: [overlapProvider],
            homeDirectory: root.path,
            snapshotStore: QuotaSnapshotStore.store(homeDirectory: root.appendingPathComponent("adopt-v3-snaps").path),
            now: { nativeClock.get() }
        )
        let adoptV3Task = Task {
            await adoptV3Engine.fetchAllResults(for: overlapProvider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        }
        var adoptV3Iter1 = adoptV3Hit1Stream.makeAsyncIterator()
        let adoptV3Hit1Arrived = await adoptV3Iter1.next() != nil
        check(adoptV3Hit1Arrived, "[§9] V3-after-V2 test must reach held V0 GET")
        try adoptV3V2.write(to: file)
        adoptV3Hit1Release.signal()
        var adoptV3Iter2 = adoptV3Hit2Stream.makeAsyncIterator()
        let adoptV3Hit2Arrived = await adoptV3Iter2.next() != nil
        check(adoptV3Hit2Arrived, "[§9] V3-after-V2 test must reach held adopted V2 GET")
        try adoptV3V3.write(to: file)
        adoptV3Hit2Release.signal()
        let adoptV3First = await adoptV3Task.value
        let adoptV3Cached = await adoptV3Engine.fetchSingle(id: "codex")
        let adoptV3Posts = StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count
        let adoptV3Gets = StubURLProtocol.requests.filter { $0.url == forbiddenUsageURL }
        let adoptV3AuthHeaders = adoptV3Gets.map { $0.headers["Authorization"] ?? "" }
        check(adoptV3First.first?.ok == true
              && adoptV3Cached?.ok == true
              && adoptV3Posts == 0
              && adoptV3Gets.count == 3
              && adoptV3AuthHeaders == ["Bearer \(adoptV3V0JWT)", "Bearer \(adoptV3V2JWT)", "Bearer \(adoptV3V3JWT)"],
              "[§9] V3 written after V2 dispatch must not inherit V2's 403 stop and must re-evaluate V3 cleanly (posts=\(adoptV3Posts), gets=\(adoptV3Gets.count))")

    }

    static func runUnpersistedMintChecks(
        root: URL,
        file: URL,
        now: Int,
        overlapProvider: CodexProvider,
        nativeOnlyStore: AccountCredentialStore,
        nativeClock: ClockBox,
        oauthTokenURL: String,
        forbiddenUsageURL: String
    ) async throws {
        // §11 #1: OAuth refresh succeeds in memory, but persisting auth.json fails (read-only .codex dir with usable lock).
        // With V0 unchanged on disk, engine must fail closed (preserving 403/429) with 1 POST + 1 GET and 0 repeat POSTs
        // inside the same fetch or follow-up polls, while recovering cleanly once a genuinely new auth file replaces V0.
        let roHome = root.appendingPathComponent("ro-persist-\(UUID().uuidString)", isDirectory: true)
        let roCodex = roHome.appendingPathComponent(".codex", isDirectory: true)
        try FileManager.default.createDirectory(at: roCodex, withIntermediateDirectories: true)
        let roAuthFile = roCodex.appendingPathComponent("auth.json")
        let roLockFile = roCodex.appendingPathComponent("auth.json.lock")
        try Data().write(to: roLockFile)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: roLockFile.path)
        var roProvider = CodexProvider(homeDirectory: roHome.path, timeoutSeconds: 3)
        roProvider.desktopIsRunning = { false }
        roProvider.externalCLIIsRunning = { false }
        let roProviderImmutable = roProvider
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: roCodex.path) }

        // 11.1a: Unpersisted mint + V0 unchanged -> 403 account_deactivated -> 1 POST + 1 GET, 0 follow-up POST, recovers on V_new.
        let ro403V0 = try auth(iat: now - 9 * 86400, refresh: "RT-ro-403-v0", oldHeuristic: true)
        try ro403V0.write(to: roAuthFile)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: roCodex.path)
        let ro403MintJWT = try jwt(iat: now + 120)
        let ro403MintBody = #"{"access_token":"\#(ro403MintJWT)","refresh_token":"RT-ro-403-v1","id_token":"\#(ro403MintJWT)"}"#
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        let ro403PostHits = CounterBox()
        StubURLProtocol.respond(oauthTokenURL) { _ in
            if ro403PostHits.next() == 1 { return (200, ro403MintBody) }
            return (400, #"{"error":{"code":"refresh_token_reused","message":"Reused"}}"#)
        }
        StubURLProtocol.respond(forbiddenUsageURL, status: 403, body: #"{"error":{"code":"account_deactivated","message":"Deactivated"}}"#)
        let ro403Engine = ProviderEngine(
            credentialStore: nativeOnlyStore,
            providersOverride: [roProviderImmutable],
            homeDirectory: roHome.path,
            snapshotStore: QuotaSnapshotStore.store(homeDirectory: root.appendingPathComponent("ro-403-snaps").path),
            now: { nativeClock.get() }
        )
        let ro403First = await ro403Engine.fetchAllResults(for: roProviderImmutable, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        let ro403Cached = await ro403Engine.fetchSingle(id: "codex")
        let ro403Follow = await ro403Engine.fetchAllResults(for: roProviderImmutable, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        let ro403Posts = StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count
        let ro403Gets = StubURLProtocol.requestedURLs.filter { $0 == forbiddenUsageURL }.count
        let ro403DiskStillV0 = try Data(contentsOf: roAuthFile) == ro403V0
        check(ro403First.first?.summary?.errorCode == "account_disabled"
              && ro403Cached?.summary?.errorCode == "account_disabled"
              && ro403Follow.first?.summary?.errorCode == "account_disabled"
              && ro403Posts == 1 && ro403Gets == 1 && ro403DiskStillV0,
              "[§11 #1] unpersisted mint 403 with unchanged V0 must keep account_disabled with 1 POST + 1 GET and 0 repeat POSTs (posts=\(ro403Posts), gets=\(ro403Gets))")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: roCodex.path)
        let ro403VNew = try auth(iat: now + 125, refresh: "RT-ro-403-vnew")
        try ro403VNew.write(to: roAuthFile)
        StubURLProtocol.respond(forbiddenUsageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
        let ro403Recovered = await ro403Engine.fetchAllResults(for: roProviderImmutable, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        let ro403PostsAfterRecover = StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count
        let ro403GetsAfterRecover = StubURLProtocol.requestedURLs.filter { $0 == forbiddenUsageURL }.count
        check(ro403Recovered.first?.ok == true && ro403PostsAfterRecover == 1 && ro403GetsAfterRecover == 2,
              "[§11 #1] writing genuinely new auth file V_new must clear unpersisted-mint stop on V0")

        // 11.1b: Unpersisted mint + V0 unchanged -> 429 rate_limit_exceeded -> 1 POST + 1 GET, 0 repeat POSTs.
        let ro429V0 = try auth(iat: now - 9 * 86400, refresh: "RT-ro-429-v0", oldHeuristic: true)
        try ro429V0.write(to: roAuthFile)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: roCodex.path)
        let ro429MintJWT = try jwt(iat: now + 130)
        let ro429MintBody = #"{"access_token":"\#(ro429MintJWT)","refresh_token":"RT-ro-429-v1","id_token":"\#(ro429MintJWT)"}"#
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        let ro429PostHits = CounterBox()
        StubURLProtocol.respond(oauthTokenURL) { _ in
            if ro429PostHits.next() == 1 { return (200, ro429MintBody) }
            return (400, #"{"error":{"code":"refresh_token_reused","message":"Reused"}}"#)
        }
        StubURLProtocol.respond(forbiddenUsageURL, status: 429, body: #"{"error":"rate_limit_exceeded"}"#)
        let ro429Engine = ProviderEngine(
            credentialStore: nativeOnlyStore,
            providersOverride: [roProviderImmutable],
            homeDirectory: roHome.path,
            snapshotStore: QuotaSnapshotStore.store(homeDirectory: root.appendingPathComponent("ro-429-snaps").path),
            now: { nativeClock.get() }
        )
        let ro429First = await ro429Engine.fetchAllResults(for: roProviderImmutable, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        let ro429Follow = await ro429Engine.fetchAllResults(for: roProviderImmutable, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        let ro429Posts = StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count
        let ro429Gets = StubURLProtocol.requestedURLs.filter { $0 == forbiddenUsageURL }.count
        let ro429DiskStillV0 = try Data(contentsOf: roAuthFile) == ro429V0
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: roCodex.path)
        check(ro429First.first?.summary?.errorCode == "rate_limited"
              && ro429Follow.first?.summary?.errorCode == "rate_limited"
              && ro429Posts == 1 && ro429Gets == 1 && ro429DiskStillV0,
              "[§11 #1] unpersisted mint 429 with unchanged V0 must keep rate_limited with 1 POST + 1 GET and 0 repeat POSTs (posts=\(ro429Posts), gets=\(ro429Gets))")

        // 11.1c: Unpersisted mint due to CAS skip (external actor wrote V_ext while OAuth POST was in flight) ->
        // must NOT bind RAM token's 403 onto V_ext, and must re-evaluate V_ext cleanly.
        let casV0 = try auth(iat: now - 9 * 86400, refresh: "RT-cas-v0", oldHeuristic: true)
        let casVExt = try auth(iat: now + 140, refresh: "RT-cas-vext")
        let casVExtJWT = try accessToken(fromAuthData: casVExt)
        let casRamJWT = try jwt(iat: now + 135)
        let casMintBody = #"{"access_token":"\#(casRamJWT)","refresh_token":"RT-cas-vram","id_token":"\#(casRamJWT)"}"#
        try casV0.write(to: file)
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        let (casPostStartedStream, casPostStartedCont) = AsyncStream<Void>.makeStream()
        let casPostRelease = DispatchSemaphore(value: 0)
        StubURLProtocol.respond(oauthTokenURL) { _ in
            casPostStartedCont.yield(())
            casPostStartedCont.finish()
            _ = casPostRelease.wait(timeout: .now() + 5)
            return (200, casMintBody)
        }
        let casUsageHits = CounterBox()
        StubURLProtocol.respond(forbiddenUsageURL) { _ in
            if casUsageHits.next() == 1 {
                return (403, #"{"error":{"code":"account_deactivated","message":"RAM token deactivated"}}"#)
            }
            return (200, "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
        }
        let casEngine = ProviderEngine(
            credentialStore: nativeOnlyStore,
            providersOverride: [overlapProvider],
            homeDirectory: root.path,
            snapshotStore: QuotaSnapshotStore.store(homeDirectory: root.appendingPathComponent("cas-ext-snaps").path),
            now: { nativeClock.get() }
        )
        let casTask = Task {
            await casEngine.fetchAllResults(for: overlapProvider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        }
        var casPostIter = casPostStartedStream.makeAsyncIterator()
        let casPostArrived = await casPostIter.next() != nil
        check(casPostArrived, "[§11 #1] CAS external-replacement test must reach held OAuth POST")
        try casVExt.write(to: file)
        casPostRelease.signal()
        let casFirst = await casTask.value
        let casCached = await casEngine.fetchSingle(id: "codex")
        let casPosts = StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count
        let casGets = StubURLProtocol.requests.filter { $0.url == forbiddenUsageURL }
        let casAuthHeaders = casGets.map { $0.headers["Authorization"] ?? "" }
        check(casFirst.first?.ok == true
              && casCached?.ok == true
              && casPosts == 1
              && casGets.count == 2
              && casAuthHeaders == ["Bearer \(casRamJWT)", "Bearer \(casVExtJWT)"],
              "[§11 #1] CAS-skipped mint when external V_ext replaced V0 must not poison V_ext and must re-evaluate V_ext to ok (posts=\(casPosts), gets=\(casGets.count))")

        try await runUnpersistedVaultAnd200Checks(
            root: root, roHome: roHome, roCodex: roCodex, roAuthFile: roAuthFile,
            now: now, roProviderImmutable: roProviderImmutable,
            nativeOnlyStore: nativeOnlyStore, nativeClock: nativeClock,
            oauthTokenURL: oauthTokenURL, forbiddenUsageURL: forbiddenUsageURL
        )
    }

    static func runUnpersistedVaultAnd200Checks(
        root: URL,
        roHome: URL,
        roCodex: URL,
        roAuthFile: URL,
        now: Int,
        roProviderImmutable: CodexProvider,
        nativeOnlyStore: AccountCredentialStore,
        nativeClock: ClockBox,
        oauthTokenURL: String,
        forbiddenUsageURL: String
    ) async throws {
        // §13 #1a: Native-only 200 OK after unpersisted OAuth mint must preserve fetched quota while surfacing
        // auth_persist_failed (ok=false + recovery message) and blocking follow-up OAuth POSTs even after +3700s.
        let ro200V0 = try auth(iat: now - 9 * 86400, refresh: "RT-ro-200-v0", oldHeuristic: true)
        try ro200V0.write(to: roAuthFile)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: roCodex.path)
        let ro200MintJWT = try jwt(iat: now + 150)
        let ro200MintBody = #"{"access_token":"\#(ro200MintJWT)","refresh_token":"RT-ro-200-v1","id_token":"\#(ro200MintJWT)"}"#
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        let ro200PostHits = CounterBox()
        StubURLProtocol.respond(oauthTokenURL) { _ in
            if ro200PostHits.next() == 1 { return (200, ro200MintBody) }
            return (400, #"{"error":{"code":"refresh_token_reused","message":"Reused"}}"#)
        }
        StubURLProtocol.respond(forbiddenUsageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
        let ro200NativeEngine = ProviderEngine(
            credentialStore: nativeOnlyStore,
            providersOverride: [roProviderImmutable],
            homeDirectory: roHome.path,
            snapshotStore: QuotaSnapshotStore.store(homeDirectory: root.appendingPathComponent("ro-200-native-snaps").path),
            now: { nativeClock.get() }
        )
        let ro200NativeFirst = await ro200NativeEngine.fetchAllResults(for: roProviderImmutable, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        let ro200NativeCached = await ro200NativeEngine.fetchSingle(id: "codex")
        nativeClock.advance(by: 3700)
        let ro200NativeFollow = await ro200NativeEngine.fetchAllResults(for: roProviderImmutable, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        let ro200NativePosts = StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count
        let ro200NativeGets = StubURLProtocol.requestedURLs.filter { $0 == forbiddenUsageURL }.count
        check(ro200NativeFirst.first?.ok == false
              && ro200NativeFirst.first?.summary?.errorCode == "auth_persist_failed"
              && ro200NativeFirst.first?.usage?.accountPlan == "Plus"
              && ro200NativeCached?.ok == false
              && ro200NativeCached?.summary?.errorCode == "auth_persist_failed"
              && ro200NativeFollow.first?.ok == false
              && ro200NativeFollow.first?.summary?.errorCode == "auth_persist_failed"
              && ro200NativePosts == 1 && ro200NativeGets == 1,
              "[§13] native 200 after unpersisted mint must surface auth_persist_failed while preserving quota and blocking follow-ups after +3700s (posts=\(ro200NativePosts), gets=\(ro200NativeGets))")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: roCodex.path)
        let ro200NativeVNew = try auth(iat: now + 155, refresh: "RT-ro-200-vnew")
        try ro200NativeVNew.write(to: roAuthFile)
        let ro200NativeRecovered = await ro200NativeEngine.fetchAllResults(for: roProviderImmutable, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        check(ro200NativeRecovered.first?.ok == true
              && ro200NativeRecovered.first?.summary?.errorCode == nil
              && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count == 1
              && StubURLProtocol.requestedURLs.filter { $0 == forbiddenUsageURL }.count == 2,
              "[§13] native 200 unpersisted-mint stop must recover cleanly when V_new replaces V0")

        // §13 #1b: Vault-backed Codex credential pointing to the same auth.json, usage 200 after unpersisted mint:
        // must preserve quota + report auth_persist_failed, send 1 POST + 1 GET total even after +3700s, and recover on V_new.
        let vaultRoStore = AccountCredentialStore(readVaultData: { nil }, writeVaultData: { _ in })
        try vaultRoStore.saveCredential(AccountCredential(
            id: "vault-ro-codex",
            providerId: "codex",
            accountLabel: "test@example.invalid",
            authMethod: .authFile,
            credential: roAuthFile.path,
            metadata: ["accountId": "workspace", "workspaceUserId": "user"]
        ))
        let vault200V0 = try auth(iat: now - 9 * 86400, refresh: "RT-vault-200-v0", oldHeuristic: true)
        try vault200V0.write(to: roAuthFile)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: roCodex.path)
        let vault200MintJWT = try jwt(iat: now + 160)
        let vault200MintBody = #"{"access_token":"\#(vault200MintJWT)","refresh_token":"RT-vault-200-v1","id_token":"\#(vault200MintJWT)"}"#
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        let vault200PostHits = CounterBox()
        StubURLProtocol.respond(oauthTokenURL) { _ in
            if vault200PostHits.next() == 1 { return (200, vault200MintBody) }
            return (400, #"{"error":{"code":"refresh_token_reused","message":"Reused"}}"#)
        }
        StubURLProtocol.respond(forbiddenUsageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
        let vault200Engine = ProviderEngine(
            credentialStore: vaultRoStore,
            providersOverride: [roProviderImmutable],
            homeDirectory: roHome.path,
            snapshotStore: QuotaSnapshotStore.store(homeDirectory: root.appendingPathComponent("vault-200-snaps").path),
            now: { nativeClock.get() }
        )
        let vault200First = await vault200Engine.fetchAllResults(for: roProviderImmutable, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        let vault200Cached = await vault200Engine.fetchSingle(id: "codex")
        nativeClock.advance(by: 3700)
        let vault200Follow = await vault200Engine.fetchAllResults(for: roProviderImmutable, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        let vault200Posts = StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count
        let vault200Gets = StubURLProtocol.requestedURLs.filter { $0 == forbiddenUsageURL }.count
        let vault200DiskStillV0 = try Data(contentsOf: roAuthFile) == vault200V0
        check(vault200First.first?.ok == false
              && vault200First.first?.summary?.errorCode == "auth_persist_failed"
              && vault200First.first?.usage?.accountPlan == "Plus"
              && vault200First.first?.error?.isEmpty == false
              && vault200Cached?.ok == false
              && vault200Cached?.summary?.errorCode == "auth_persist_failed"
              && vault200Follow.first?.ok == false
              && vault200Follow.first?.summary?.errorCode == "auth_persist_failed"
              && vault200Posts == 1 && vault200Gets == 1 && vault200DiskStillV0,
              "[§13] vault-backed 200 after unpersisted mint must surface auth_persist_failed with quota preserved and 0 follow-up POST/GET after +3700s (posts=\(vault200Posts), gets=\(vault200Gets))")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: roCodex.path)
        let vault200VNew = try auth(iat: now + 165, refresh: "RT-vault-200-vnew")
        try vault200VNew.write(to: roAuthFile)
        let vault200Recovered = await vault200Engine.fetchAllResults(for: roProviderImmutable, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        check(vault200Recovered.first?.ok == true
              && vault200Recovered.first?.summary?.errorCode == nil
              && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count == 1
              && StubURLProtocol.requestedURLs.filter { $0 == forbiddenUsageURL }.count == 2,
              "[§13] vault-backed 200 unpersisted-mint stop must recover cleanly on V_new")

        // §13 #1c: Vault-backed Codex credential pointing to the same auth.json, usage 429 after unpersisted mint:
        // must keep rate_limited with 1 POST + 1 GET even after +3700s past cooldown, and recover cleanly on V_new.
        let vault429V0 = try auth(iat: now - 9 * 86400, refresh: "RT-vault-429-v0", oldHeuristic: true)
        try vault429V0.write(to: roAuthFile)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: roCodex.path)
        let vault429MintJWT = try jwt(iat: now + 170)
        let vault429MintBody = #"{"access_token":"\#(vault429MintJWT)","refresh_token":"RT-vault-429-v1","id_token":"\#(vault429MintJWT)"}"#
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        let vault429PostHits = CounterBox()
        StubURLProtocol.respond(oauthTokenURL) { _ in
            if vault429PostHits.next() == 1 { return (200, vault429MintBody) }
            return (400, #"{"error":{"code":"refresh_token_reused","message":"Reused"}}"#)
        }
        StubURLProtocol.respond(forbiddenUsageURL, status: 429, body: #"{"error":"rate_limit_exceeded"}"#)
        let vault429Engine = ProviderEngine(
            credentialStore: vaultRoStore,
            providersOverride: [roProviderImmutable],
            homeDirectory: roHome.path,
            snapshotStore: QuotaSnapshotStore.store(homeDirectory: root.appendingPathComponent("vault-429-snaps").path),
            now: { nativeClock.get() }
        )
        let vault429First = await vault429Engine.fetchAllResults(for: roProviderImmutable, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        let vault429Cached = await vault429Engine.fetchSingle(id: "codex")
        nativeClock.advance(by: 3700)
        let vault429Follow = await vault429Engine.fetchAllResults(for: roProviderImmutable, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        let vault429Posts = StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count
        let vault429Gets = StubURLProtocol.requestedURLs.filter { $0 == forbiddenUsageURL }.count
        let vault429DiskStillV0 = try Data(contentsOf: roAuthFile) == vault429V0
        check(vault429First.first?.summary?.errorCode == "rate_limited"
              && vault429Cached?.summary?.errorCode == "rate_limited"
              && vault429Follow.first?.summary?.errorCode == "rate_limited"
              && vault429Posts == 1 && vault429Gets == 1 && vault429DiskStillV0,
              "[§13] vault-backed 429 after unpersisted mint must block follow-up POST/GET even after +3700s (posts=\(vault429Posts), gets=\(vault429Gets))")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: roCodex.path)
        let vault429VNew = try auth(iat: now + 175, refresh: "RT-vault-429-vnew")
        try vault429VNew.write(to: roAuthFile)
        StubURLProtocol.respond(forbiddenUsageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
        let vault429Recovered = await vault429Engine.fetchAllResults(for: roProviderImmutable, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        check(vault429Recovered.first?.ok == true
              && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count == 1
              && StubURLProtocol.requestedURLs.filter { $0 == forbiddenUsageURL }.count == 2,
              "[§13] vault-backed 429 unpersisted-mint stop must recover cleanly on V_new")

        // §13 #1d: Distinct vault path (older V0) + read-only ~/.codex/auth.json (newer expired V1):
        // OAuth mints from ~/.codex/auth.json and fails to persist; both 429 (writable vault) and 200 (unwritable vault)
        // must fail closed with 0 repeat POSTs even after +3700s, and recover as soon as ~/.codex/auth.json is replaced with V_new.
        let distinctVaultDir = root.appendingPathComponent("distinct-vault-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: distinctVaultDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: distinctVaultDir.path) }
        let distinctVaultFile = distinctVaultDir.appendingPathComponent("managed-codex.json")
        let distinctVaultLock = distinctVaultDir.appendingPathComponent("managed-codex.json.lock")
        try Data().write(to: distinctVaultLock)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: distinctVaultLock.path)
        let distinctVaultStore = AccountCredentialStore(readVaultData: { nil }, writeVaultData: { _ in })
        try distinctVaultStore.saveCredential(AccountCredential(
            id: "distinct-vault-codex",
            providerId: "codex",
            accountLabel: "test@example.invalid",
            authMethod: .authFile,
            credential: distinctVaultFile.path,
            metadata: ["accountId": "workspace", "workspaceUserId": "user"]
        ))

        // Distinct vault + read-only native (429): writable vault holds older V0, read-only native holds newer expired V1.
        let dv429VaultV0 = try auth(iat: now - 10 * 86400, refresh: "RT-dv-429-v0", oldHeuristic: true)
        let dv429NativeV1 = try auth(iat: now - 9 * 86400, refresh: "RT-dv-429-v1", oldHeuristic: true)
        try dv429VaultV0.write(to: distinctVaultFile)
        try dv429NativeV1.write(to: roAuthFile)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: roCodex.path)
        let dv429MintJWT = try jwt(iat: now + 180)
        let dv429MintBody = #"{"access_token":"\#(dv429MintJWT)","refresh_token":"RT-dv-429-v2","id_token":"\#(dv429MintJWT)"}"#
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        let dv429PostHits = CounterBox()
        StubURLProtocol.respond(oauthTokenURL) { _ in
            if dv429PostHits.next() == 1 { return (200, dv429MintBody) }
            return (400, #"{"error":{"code":"refresh_token_reused","message":"Reused"}}"#)
        }
        StubURLProtocol.respond(forbiddenUsageURL, status: 429, body: #"{"error":"rate_limit_exceeded"}"#)
        let dv429Engine = ProviderEngine(
            credentialStore: distinctVaultStore,
            providersOverride: [roProviderImmutable],
            homeDirectory: roHome.path,
            snapshotStore: QuotaSnapshotStore.store(homeDirectory: root.appendingPathComponent("dv-429-snaps").path),
            now: { nativeClock.get() }
        )
        let dv429First = await dv429Engine.fetchAllResults(for: roProviderImmutable, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        nativeClock.advance(by: 3700)
        let dv429Follow = await dv429Engine.fetchAllResults(for: roProviderImmutable, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        check(dv429First.first?.summary?.errorCode == "rate_limited"
              && dv429Follow.first?.summary?.errorCode == "rate_limited"
              && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count == 1
              && StubURLProtocol.requestedURLs.filter { $0 == forbiddenUsageURL }.count == 1,
              "[§13 #1d] distinct-vault 429 when read-only native minted must block repeat POST/GET even after +3700s")
        // §15 control (429): unrelated metadata-only edit on distinct vault JSON must NOT drop the stop or replay native RT.
        let dv429VaultMetaEdited = try withMetadataOnlyEdit(dv429VaultV0, note: "meta-edit-429")
        try dv429VaultMetaEdited.write(to: distinctVaultFile)
        nativeClock.advance(by: 3700)
        let dv429AfterMetaSingle = await dv429Engine.fetchSingle(id: "codex")
        let dv429AfterMetaFollow = await dv429Engine.fetchAllResults(for: roProviderImmutable, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        check(dv429AfterMetaSingle?.summary?.errorCode == "rate_limited"
              && dv429AfterMetaFollow.first?.summary?.errorCode == "rate_limited"
              && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count == 1
              && StubURLProtocol.requestedURLs.filter { $0 == forbiddenUsageURL }.count == 1,
              "[§15] distinct-vault 429 metadata-only edit must not drop terminal stop or replay burned native RT")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: roCodex.path)
        let dv429NativeVNew = try auth(iat: now + 185, refresh: "RT-dv-429-vnew")
        try dv429NativeVNew.write(to: roAuthFile)
        StubURLProtocol.respond(forbiddenUsageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
        let dv429Recovered = await dv429Engine.fetchAllResults(for: roProviderImmutable, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        check(dv429Recovered.first?.ok == true
              && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count == 1
              && StubURLProtocol.requestedURLs.filter { $0 == forbiddenUsageURL }.count == 2,
              "[§13 #1d] distinct-vault 429 unpersisted-mint stop must clear when ~/.codex/auth.json changes to V_new")

        // Distinct vault (also read-only) + read-only native (200): both fail to persist -> auth_persist_failed, 0 repeat POSTs after +3700s, recovers on V_new.
        let dv200VaultV0 = try auth(iat: now - 10 * 86400, refresh: "RT-dv-200-v0", oldHeuristic: true)
        let dv200NativeV1 = try auth(iat: now - 9 * 86400, refresh: "RT-dv-200-v1", oldHeuristic: true)
        try dv200VaultV0.write(to: distinctVaultFile)
        try dv200NativeV1.write(to: roAuthFile)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: roCodex.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: distinctVaultDir.path)
        let dv200MintJWT = try jwt(iat: now + 190)
        let dv200MintBody = #"{"access_token":"\#(dv200MintJWT)","refresh_token":"RT-dv-200-v2","id_token":"\#(dv200MintJWT)"}"#
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        let dv200PostHits = CounterBox()
        StubURLProtocol.respond(oauthTokenURL) { _ in
            if dv200PostHits.next() == 1 { return (200, dv200MintBody) }
            return (400, #"{"error":{"code":"refresh_token_reused","message":"Reused"}}"#)
        }
        StubURLProtocol.respond(forbiddenUsageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
        let dv200Engine = ProviderEngine(
            credentialStore: distinctVaultStore,
            providersOverride: [roProviderImmutable],
            homeDirectory: roHome.path,
            snapshotStore: QuotaSnapshotStore.store(homeDirectory: root.appendingPathComponent("dv-200-snaps").path),
            now: { nativeClock.get() }
        )
        let dv200First = await dv200Engine.fetchAllResults(for: roProviderImmutable, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        let dv200Cached = await dv200Engine.fetchSingle(id: "codex")
        nativeClock.advance(by: 3700)
        let dv200Follow = await dv200Engine.fetchAllResults(for: roProviderImmutable, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        check(dv200First.first?.ok == false
              && dv200First.first?.summary?.errorCode == "auth_persist_failed"
              && dv200First.first?.usage?.accountPlan == "Plus"
              && dv200Cached?.summary?.errorCode == "auth_persist_failed"
              && dv200Follow.first?.summary?.errorCode == "auth_persist_failed"
              && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count == 1
              && StubURLProtocol.requestedURLs.filter { $0 == forbiddenUsageURL }.count == 1,
              "[§13 #1d] distinct-vault 200 when neither copy persisted must surface auth_persist_failed with 0 repeat POST/GET after +3700s")
        // §15 control (200): in-place metadata-only edit on distinct vault JSON must NOT drop auth_persist_failed or replay native RT.
        let dv200VaultMetaEdited = try withMetadataOnlyEdit(dv200VaultV0, note: "meta-edit-200")
        try dv200VaultMetaEdited.write(to: distinctVaultFile)
        nativeClock.advance(by: 3700)
        let dv200AfterMetaSingle = await dv200Engine.fetchSingle(id: "codex")
        let dv200AfterMetaFollow = await dv200Engine.fetchAllResults(for: roProviderImmutable, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        check(dv200AfterMetaSingle?.summary?.errorCode == "auth_persist_failed"
              && dv200AfterMetaFollow.first?.summary?.errorCode == "auth_persist_failed"
              && dv200AfterMetaFollow.first?.usage?.accountPlan == "Plus"
              && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count == 1
              && StubURLProtocol.requestedURLs.filter { $0 == forbiddenUsageURL }.count == 1,
              "[§15] distinct-vault 200 metadata-only edit must not drop auth_persist_failed or replay burned native RT")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: roCodex.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: distinctVaultDir.path)
        let dv200NativeVNew = try auth(iat: now + 195, refresh: "RT-dv-200-vnew")
        try dv200NativeVNew.write(to: roAuthFile)
        let dv200Recovered = await dv200Engine.fetchAllResults(for: roProviderImmutable, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        check(dv200Recovered.first?.ok == true
              && dv200Recovered.first?.summary?.errorCode == nil
              && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count == 1
              && StubURLProtocol.requestedURLs.filter { $0 == forbiddenUsageURL }.count == 2,
              "[§13 #1d] distinct-vault 200 unpersisted-mint stop must recover cleanly when ~/.codex/auth.json changes to V_new")

        try await runDistinctVaultSideRecoveryChecks(
            root: root, roHome: roHome, roCodex: roCodex, roAuthFile: roAuthFile,
            distinctVaultDir: distinctVaultDir, distinctVaultFile: distinctVaultFile,
            distinctVaultStore: distinctVaultStore, now: now,
            roProviderImmutable: roProviderImmutable, nativeClock: nativeClock,
            oauthTokenURL: oauthTokenURL, forbiddenUsageURL: forbiddenUsageURL
        )
    }

    static func runDistinctVaultSideRecoveryChecks(
        root: URL,
        roHome: URL,
        roCodex: URL,
        roAuthFile: URL,
        distinctVaultDir: URL,
        distinctVaultFile: URL,
        distinctVaultStore: AccountCredentialStore,
        now: Int,
        roProviderImmutable: CodexProvider,
        nativeClock: ClockBox,
        oauthTokenURL: String,
        forbiddenUsageURL: String
    ) async throws {
        // §15 control: recovery via distinct vault file while read-only ~/.codex/auth.json still holds burned V1
        // (even when vault V_new has an older JWT iat than burned V1, burned native chain must be excluded and never re-POSTed).
        let rec429VaultV0 = try auth(iat: now - 10 * 86400, refresh: "RT-dv-rec429-v0", oldHeuristic: true)
        let rec429NativeV1 = try auth(iat: now - 9 * 86400, refresh: "RT-dv-rec429-v1", oldHeuristic: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: roCodex.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: distinctVaultDir.path)
        try rec429VaultV0.write(to: distinctVaultFile)
        try rec429NativeV1.write(to: roAuthFile)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: roCodex.path)
        let rec429MintJWT = try jwt(iat: now + 200)
        let rec429MintBody = #"{"access_token":"\#(rec429MintJWT)","refresh_token":"RT-dv-rec429-v2","id_token":"\#(rec429MintJWT)"}"#
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        let rec429PostHits = CounterBox()
        StubURLProtocol.respond(oauthTokenURL) { _ in
            if rec429PostHits.next() == 1 { return (200, rec429MintBody) }
            return (400, #"{"error":{"code":"refresh_token_reused","message":"Reused"}}"#)
        }
        StubURLProtocol.respond(forbiddenUsageURL, status: 429, body: #"{"error":"rate_limit_exceeded"}"#)
        let rec429Engine = ProviderEngine(
            credentialStore: distinctVaultStore,
            providersOverride: [roProviderImmutable],
            homeDirectory: roHome.path,
            snapshotStore: QuotaSnapshotStore.store(homeDirectory: root.appendingPathComponent("dv-rec429-snaps").path),
            now: { nativeClock.get() }
        )
        let rec429First = await rec429Engine.fetchAllResults(for: roProviderImmutable, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        check(rec429First.first?.summary?.errorCode == "rate_limited", "[§15] vault-recovery 429 initial flight must return rate_limited")

        // Usable replacement in distinct vault (strictly older iat than burned V1, fresh last_refresh -> needsRefresh == false)
        // while ~/.codex/auth.json stays read-only with burned V1.
        let rec429VaultVNew = try auth(iat: now - 9 * 86400 - 60, refresh: "RT-dv-rec429-vnew", oldHeuristic: false)
        let rec429VaultVNewToken = try accessToken(fromAuthData: rec429VaultVNew)
        try rec429VaultVNew.write(to: distinctVaultFile)
        StubURLProtocol.respond(forbiddenUsageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
        let rec429Recovered = await rec429Engine.fetchAllResults(for: roProviderImmutable, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        let rec429Gets = StubURLProtocol.requests.filter { $0.url == forbiddenUsageURL }
        check(rec429Recovered.first?.ok == true
              && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count == 1
              && rec429Gets.count == 2
              && rec429Gets.last?.headers["Authorization"] == "Bearer \(rec429VaultVNewToken)",
              "[§15] vault-side replacement must recover using vault token without re-POSTing burned native chain (429)")

        // Same vault-side recovery check for usage 200 (both copies initially unwritable -> auth_persist_failed).
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: roCodex.path)
        let rec200VaultV0 = try auth(iat: now - 10 * 86400, refresh: "RT-dv-rec200-v0", oldHeuristic: true)
        let rec200NativeV1 = try auth(iat: now - 9 * 86400, refresh: "RT-dv-rec200-v1", oldHeuristic: true)
        try rec200VaultV0.write(to: distinctVaultFile)
        try rec200NativeV1.write(to: roAuthFile)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: roCodex.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: distinctVaultDir.path)
        let rec200MintJWT = try jwt(iat: now + 210)
        let rec200MintBody = #"{"access_token":"\#(rec200MintJWT)","refresh_token":"RT-dv-rec200-v2","id_token":"\#(rec200MintJWT)"}"#
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        let rec200PostHits = CounterBox()
        StubURLProtocol.respond(oauthTokenURL) { _ in
            if rec200PostHits.next() == 1 { return (200, rec200MintBody) }
            return (400, #"{"error":{"code":"refresh_token_reused","message":"Reused"}}"#)
        }
        StubURLProtocol.respond(forbiddenUsageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
        let rec200Engine = ProviderEngine(
            credentialStore: distinctVaultStore,
            providersOverride: [roProviderImmutable],
            homeDirectory: roHome.path,
            snapshotStore: QuotaSnapshotStore.store(homeDirectory: root.appendingPathComponent("dv-rec200-snaps").path),
            now: { nativeClock.get() }
        )
        let rec200First = await rec200Engine.fetchAllResults(for: roProviderImmutable, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        check(rec200First.first?.summary?.errorCode == "auth_persist_failed", "[§15] vault-recovery 200 initial flight must return auth_persist_failed")
        let rec200VaultVNew = try auth(iat: now + 215, refresh: "RT-dv-rec200-vnew", oldHeuristic: false)
        let rec200VaultVNewToken = try accessToken(fromAuthData: rec200VaultVNew)
        try rec200VaultVNew.write(to: distinctVaultFile)
        let rec200Recovered = await rec200Engine.fetchAllResults(for: roProviderImmutable, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        let rec200Gets = StubURLProtocol.requests.filter { $0.url == forbiddenUsageURL }
        check(rec200Recovered.first?.ok == true
              && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count == 1
              && rec200Gets.count == 2
              && rec200Gets.last?.headers["Authorization"] == "Bearer \(rec200VaultVNewToken)",
              "[§15] vault-side replacement must recover using vault token without re-POSTing burned native chain (200)")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: roCodex.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: distinctVaultDir.path)

        try await runQueuedAndRouteTransitionChecks(
            root: root, roHome: roHome, roCodex: roCodex, roAuthFile: roAuthFile,
            distinctVaultDir: distinctVaultDir, distinctVaultFile: distinctVaultFile,
            distinctVaultStore: distinctVaultStore, now: now,
            roProviderImmutable: roProviderImmutable, nativeClock: nativeClock,
            oauthTokenURL: oauthTokenURL, forbiddenUsageURL: forbiddenUsageURL
        )
    }

    static func runQueuedAndRouteTransitionChecks(
        root: URL,
        roHome: URL,
        roCodex: URL,
        roAuthFile: URL,
        distinctVaultDir: URL,
        distinctVaultFile: URL,
        distinctVaultStore: AccountCredentialStore,
        now: Int,
        roProviderImmutable: CodexProvider,
        nativeClock: ClockBox,
        oauthTokenURL: String,
        forbiddenUsageURL: String
    ) async throws {
        // §17 #1a (usage 200) & #1b (usage 429): hold first GET on distinct vault after unpersisted native mint,
        // apply metadata-only edit on vault file mid-flight, queue Poll B, then release Poll A's GET.
        // Both polls must return the same terminal stop with 1 POST + 1 GET total and stay stopped after +3700s.
        for (idx, statusCode, expectedCode, lockVaultDir) in [
            (0, 200, "auth_persist_failed", true),
            (1, 429, "rate_limited", false)
        ] {
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: roCodex.path)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: distinctVaultDir.path)
            let qVaultV0 = try auth(iat: now - 10 * 86400, refresh: "RT-s17-q\(idx)-v0", oldHeuristic: true)
            let qNativeV1 = try auth(iat: now - 9 * 86400, refresh: "RT-s17-q\(idx)-v1", oldHeuristic: true)
            try qVaultV0.write(to: distinctVaultFile)
            try qNativeV1.write(to: roAuthFile)
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: roCodex.path)
            if lockVaultDir {
                try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: distinctVaultDir.path)
            }
            let qMintJWT = try jwt(iat: now + 220 + idx)
            let qMintBody = #"{"access_token":"\#(qMintJWT)","refresh_token":"RT-s17-q\#(idx)-v2","id_token":"\#(qMintJWT)"}"#
            let (getStartedStream, getStartedCont) = AsyncStream<Void>.makeStream()
            let releaseGet = DispatchSemaphore(value: 0)
            let qPostHits = CounterBox()
            let qGetHits = CounterBox()
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(oauthTokenURL) { _ in
                if qPostHits.next() == 1 { return (200, qMintBody) }
                return (400, #"{"error":{"code":"refresh_token_reused","message":"Reused"}}"#)
            }
            StubURLProtocol.respond(forbiddenUsageURL) { _ in
                if qGetHits.next() == 1 {
                    getStartedCont.yield(())
                    getStartedCont.finish()
                    _ = releaseGet.wait(timeout: .now() + 5)
                }
                if statusCode == 200 {
                    return (200, "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
                }
                return (429, #"{"error":"rate_limit_exceeded"}"#)
            }
            let qEngine = ProviderEngine(
                credentialStore: distinctVaultStore,
                providersOverride: [roProviderImmutable],
                homeDirectory: roHome.path,
                snapshotStore: QuotaSnapshotStore.store(homeDirectory: root.appendingPathComponent("s17-q\(idx)-snaps").path),
                now: { nativeClock.get() }
            )
            let pollATask = Task {
                await qEngine.fetchAllResults(for: roProviderImmutable, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            }
            var getIter = getStartedStream.makeAsyncIterator()
            let reachedGet = await getIter.next() != nil
            check(reachedGet, "[§17 #1] queued metadata test (\(statusCode)) must reach held GET")
            // Mutate only unrelated metadata/formatting in distinctVaultFile while Poll A's GET is held, then queue Poll B.
            try withMetadataOnlyEdit(qVaultV0, note: "mid-flight-\(statusCode)").write(to: distinctVaultFile)
            let pollBTask = Task {
                await qEngine.fetchAllResults(for: roProviderImmutable, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            }
            try await Task.sleep(for: .milliseconds(150))
            releaseGet.signal()
            let pollA = await pollATask.value
            let pollB = await pollBTask.value
            nativeClock.advance(by: 3700)
            let pollC = await qEngine.fetchAllResults(for: roProviderImmutable, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            let qPosts = StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count
            let qGets = StubURLProtocol.requestedURLs.filter { $0 == forbiddenUsageURL }.count
            check(pollA.first?.summary?.errorCode == expectedCode
                  && pollB.first?.summary?.errorCode == expectedCode
                  && pollC.first?.summary?.errorCode == expectedCode
                  && (statusCode != 200 || (pollA.first?.usage?.accountPlan == "Plus" && pollB.first?.usage?.accountPlan == "Plus"))
                  && qPosts == 1 && qGets == 1,
                  "[§17 #1] queued poll after mid-flight metadata edit (\(statusCode)) must return \(expectedCode) with 1 POST + 1 GET total (posts=\(qPosts), gets=\(qGets))")
        }

        // §17 #1c control: genuinely new credential written to distinct vault mid-flight must NOT be swallowed by Poll A
        // and Poll B must recover using V_new without re-POSTing burned native chain.
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: roCodex.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: distinctVaultDir.path)
        let qNewVaultV0 = try auth(iat: now - 10 * 86400, refresh: "RT-s17-qnew-v0", oldHeuristic: true)
        let qNewNativeV1 = try auth(iat: now - 9 * 86400, refresh: "RT-s17-qnew-v1", oldHeuristic: true)
        try qNewVaultV0.write(to: distinctVaultFile)
        try qNewNativeV1.write(to: roAuthFile)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: roCodex.path)
        let qNewMintJWT = try jwt(iat: now + 225)
        let qNewMintBody = #"{"access_token":"\#(qNewMintJWT)","refresh_token":"RT-s17-qnew-v2","id_token":"\#(qNewMintJWT)"}"#
        let (qNewStartedStream, qNewStartedCont) = AsyncStream<Void>.makeStream()
        let qNewRelease = DispatchSemaphore(value: 0)
        let qNewPostHits = CounterBox()
        let qNewGetHits = CounterBox()
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        StubURLProtocol.respond(oauthTokenURL) { _ in
            if qNewPostHits.next() == 1 { return (200, qNewMintBody) }
            return (400, #"{"error":{"code":"refresh_token_reused","message":"Reused"}}"#)
        }
        StubURLProtocol.respond(forbiddenUsageURL) { _ in
            if qNewGetHits.next() == 1 {
                qNewStartedCont.yield(())
                qNewStartedCont.finish()
                _ = qNewRelease.wait(timeout: .now() + 5)
                return (429, #"{"error":"rate_limit_exceeded"}"#)
            }
            return (200, "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
        }
        let qNewEngine = ProviderEngine(
            credentialStore: distinctVaultStore,
            providersOverride: [roProviderImmutable],
            homeDirectory: roHome.path,
            snapshotStore: QuotaSnapshotStore.store(homeDirectory: root.appendingPathComponent("s17-qnew-snaps").path),
            now: { nativeClock.get() }
        )
        let qNewPollATask = Task {
            await qNewEngine.fetchAllResults(for: roProviderImmutable, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        }
        var qNewIter = qNewStartedStream.makeAsyncIterator()
        let qNewReachedGet = await qNewIter.next() != nil
        check(qNewReachedGet, "[§17 #1c] queued new-token control must reach held GET")
        let qNewVaultVNew = try auth(iat: now - 9 * 86400 - 60, refresh: "RT-s17-qnew-vnew", oldHeuristic: false)
        let qNewVaultVNewToken = try accessToken(fromAuthData: qNewVaultVNew)
        try qNewVaultVNew.write(to: distinctVaultFile)
        let qNewPollBTask = Task {
            await qNewEngine.fetchAllResults(for: roProviderImmutable, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        }
        try await Task.sleep(for: .milliseconds(150))
        qNewRelease.signal()
        let qNewPollA = await qNewPollATask.value
        let qNewPollB = await qNewPollBTask.value
        let qNewGets = StubURLProtocol.requests.filter { $0.url == forbiddenUsageURL }
        check(qNewPollA.first?.summary?.errorCode == "rate_limited"
              && qNewPollB.first?.ok == true
              && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count == 1
              && qNewGets.count == 2
              && qNewGets.last?.headers["Authorization"] == "Bearer \(qNewVaultVNewToken)",
              "[§17 #1c] queued poll with genuinely new vault token must recover without re-POSTing burned native RT")

        // §17 #2 (usage 200 & 429): native-only unpersisted mint followed by importing an unchanged byte-copy
        // (and same-path credential) into the vault must preserve the stop (0 new POST/GET) and recover on V_new without re-POSTing burned native RT.
        let importedVaultFile = distinctVaultDir.appendingPathComponent("imported-native-copy.json")
        for (idx, statusCode, expectedCode) in [
            (0, 200, "auth_persist_failed"),
            (1, 429, "rate_limited")
        ] {
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: roCodex.path)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: distinctVaultDir.path)
            let transV0 = try auth(iat: now - 9 * 86400, refresh: "RT-s17-trans\(idx)-v0", oldHeuristic: true)
            try transV0.write(to: roAuthFile)
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: roCodex.path)
            let transMintJWT = try jwt(iat: now + 230 + idx)
            let transMintBody = #"{"access_token":"\#(transMintJWT)","refresh_token":"RT-s17-trans\#(idx)-v1","id_token":"\#(transMintJWT)"}"#
            let transPostHits = CounterBox()
            let transGetHits = CounterBox()
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(oauthTokenURL) { _ in
                if transPostHits.next() == 1 { return (200, transMintBody) }
                return (400, #"{"error":{"code":"refresh_token_reused","message":"Reused"}}"#)
            }
            StubURLProtocol.respond(forbiddenUsageURL) { _ in
                if transGetHits.next() == 1 {
                    if statusCode == 200 {
                        return (200, "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
                    }
                    return (429, #"{"error":"rate_limit_exceeded"}"#)
                }
                return (200, "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
            }
            let transitionStore = AccountCredentialStore(readVaultData: { nil }, writeVaultData: { _ in })
            let transitionEngine = ProviderEngine(
                credentialStore: transitionStore,
                providersOverride: [roProviderImmutable],
                homeDirectory: roHome.path,
                snapshotStore: QuotaSnapshotStore.store(homeDirectory: root.appendingPathComponent("s17-trans\(idx)-snaps").path),
                now: { nativeClock.get() }
            )
            let nativeFirst = await transitionEngine.fetchAllResults(for: roProviderImmutable, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            check(nativeFirst.first?.summary?.errorCode == expectedCode,
                  "[§17 #2] native initial flight (\(statusCode)) must return \(expectedCode)")

            // Import exact byte-copy of native auth into vault under a distinct file path.
            try transV0.write(to: importedVaultFile)
            let importedCopyCred = AccountCredential(
                id: "imported-copy-\(idx)",
                providerId: "codex",
                accountLabel: "test@example.invalid",
                authMethod: .authFile,
                credential: importedVaultFile.path,
                metadata: ["accountId": "workspace", "workspaceUserId": "user"]
            )
            try transitionStore.saveCredential(importedCopyCred)
            let afterImport = await transitionEngine.fetchAllResults(for: roProviderImmutable, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            let afterImportSingle = await transitionEngine.fetchSingle(id: "codex")
            nativeClock.advance(by: 3700)
            let afterImportLater = await transitionEngine.fetchAllResults(for: roProviderImmutable, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            let importPosts = StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count
            let importGets = StubURLProtocol.requestedURLs.filter { $0 == forbiddenUsageURL }.count
            check(afterImport.first?.summary?.errorCode == expectedCode
                  && afterImport.first?.id == "codex:cred:imported-copy-\(idx)"
                  && afterImportSingle?.summary?.errorCode == expectedCode
                  && afterImportLater.first?.summary?.errorCode == expectedCode
                  && (statusCode != 200 || afterImport.first?.usage?.accountPlan == "Plus")
                  && importPosts == 1 && importGets == 1,
                  "[§17 #2] importing unchanged native copy into vault (\(statusCode)) must preserve \(expectedCode) with 0 new POST/GET (posts=\(importPosts), gets=\(importGets))")

            // Same-path import control (replacing the distinct-copy vault entry with a same-path entry) must also preserve the stop with 0 new POST/GET.
            try transitionStore.deleteCredential(importedCopyCred)
            let samePathCred = AccountCredential(
                id: "imported-same-\(idx)",
                providerId: "codex",
                accountLabel: "test@example.invalid",
                authMethod: .authFile,
                credential: roAuthFile.path,
                metadata: ["accountId": "workspace", "workspaceUserId": "user"]
            )
            try transitionStore.saveCredential(samePathCred)
            let samePathImport = await transitionEngine.fetchAllResults(for: roProviderImmutable, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            check(samePathImport.first?.id == "codex:cred:imported-same-\(idx)"
                  && samePathImport.first?.summary?.errorCode == expectedCode
                  && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count == 1
                  && StubURLProtocol.requestedURLs.filter { $0 == forbiddenUsageURL }.count == 1,
                  "[§17 #2] same-path vault import (\(statusCode)) must preserve \(expectedCode) with 0 new POST/GET")

            // Switch back to distinct-copy entry with genuinely new V_new (older iat than burned native V0):
            // must recover using V_new with 0 new POST + 1 new GET while native remains read-only with burned V0.
            try transitionStore.deleteCredential(samePathCred)
            try transitionStore.saveCredential(importedCopyCred)
            let transVNew = try auth(iat: now - 9 * 86400 - 60, refresh: "RT-s17-trans\(idx)-vnew", oldHeuristic: false)
            let transVNewToken = try accessToken(fromAuthData: transVNew)
            try transVNew.write(to: importedVaultFile)
            let recovered = await transitionEngine.fetchAllResults(for: roProviderImmutable, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            let transGets = StubURLProtocol.requests.filter { $0.url == forbiddenUsageURL }
            check(recovered.first?.ok == true
                  && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count == 1
                  && transGets.count == 2
                  && transGets.last?.headers["Authorization"] == "Bearer \(transVNewToken)",
                  "[§17 #2] genuinely new token after native->vault import (\(statusCode)) must recover without re-POSTing burned native RT")
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: roCodex.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: distinctVaultDir.path)

        try await runCancellationOAuthSafetyChecks(
            root: root, roHome: roHome, roCodex: roCodex, roAuthFile: roAuthFile,
            distinctVaultDir: distinctVaultDir, distinctVaultFile: distinctVaultFile,
            distinctVaultStore: distinctVaultStore, now: now,
            roProviderImmutable: roProviderImmutable, nativeClock: nativeClock,
            oauthTokenURL: oauthTokenURL, forbiddenUsageURL: forbiddenUsageURL
        )
    }

    static func runCancellationOAuthSafetyChecks(
        root: URL,
        roHome: URL,
        roCodex: URL,
        roAuthFile: URL,
        distinctVaultDir: URL,
        distinctVaultFile: URL,
        distinctVaultStore: AccountCredentialStore,
        now: Int,
        roProviderImmutable: CodexProvider,
        nativeClock: ClockBox,
        oauthTokenURL: String,
        forbiddenUsageURL: String
    ) async throws {
        // §19 #1 (vault route, configured 200 & 429 GETs): cancel last waiter during held GET after confirmed OAuth
        // rotation + persist failure, apply metadata-only edit on distinct vault, queue Poll B, release GET, then Poll C (+3700s).
        // Must NOT publish cancelled quota, must keep total 1 POST + 1 GET across A/B/C, and must recover on V_new without re-POSTing burned RT.
        for (idx, statusCode, lockVaultDir) in [
            (0, 200, true),
            (1, 429, false)
        ] {
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: roCodex.path)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: distinctVaultDir.path)
            let cVaultV0 = try auth(iat: now - 10 * 86400, refresh: "RT-s19-v\(idx)-v0", oldHeuristic: true)
            let cNativeV1 = try auth(iat: now - 9 * 86400, refresh: "RT-s19-v\(idx)-v1", oldHeuristic: true)
            try cVaultV0.write(to: distinctVaultFile)
            try cNativeV1.write(to: roAuthFile)
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: roCodex.path)
            if lockVaultDir {
                try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: distinctVaultDir.path)
            }
            let cMintJWT = try jwt(iat: now + 240 + idx)
            let cMintBody = #"{"access_token":"\#(cMintJWT)","refresh_token":"RT-s19-v\#(idx)-v2","id_token":"\#(cMintJWT)"}"#
            let (getStartedStream, getStartedCont) = AsyncStream<Void>.makeStream()
            let releaseGet = DispatchSemaphore(value: 0)
            let postHits = CounterBox()
            let getHits = CounterBox()
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(oauthTokenURL) { _ in
                if postHits.next() == 1 { return (200, cMintBody) }
                return (400, #"{"error":{"code":"refresh_token_reused","message":"Reused"}}"#)
            }
            StubURLProtocol.respond(forbiddenUsageURL) { _ in
                if getHits.next() == 1 {
                    getStartedCont.yield(())
                    getStartedCont.finish()
                    _ = releaseGet.wait(timeout: .now() + 5)
                    if statusCode == 200 {
                        return (200, "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
                    }
                    return (429, #"{"error":"rate_limit_exceeded"}"#)
                }
                return (200, "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
            }
            let engine = ProviderEngine(
                credentialStore: distinctVaultStore,
                providersOverride: [roProviderImmutable],
                homeDirectory: roHome.path,
                snapshotStore: QuotaSnapshotStore.store(homeDirectory: root.appendingPathComponent("s19-v\(idx)-snaps").path),
                now: { nativeClock.get() }
            )
            let pollATask = Task {
                defer { getStartedCont.finish() }
                return await engine.fetchAllResults(for: roProviderImmutable, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            }
            var getIter = getStartedStream.makeAsyncIterator()
            let reachedGet = await getIter.next() != nil
            check(reachedGet, "[§19 #1] vault cancel test (\(statusCode)) must reach held GET")
            pollATask.cancel()
            let pollA = await pollATask.value
            // Cancelled Poll A must not publish cancelled quota into UI/cache before any non-cancelled poll runs.
            let cacheAfterCancel = await engine.fetchSingle(id: "codex")
            check(pollA.isEmpty
                  && cacheAfterCancel?.summary?.errorCode == "unavailable"
                  && cacheAfterCancel?.usage == nil,
                  "[§19 #1] cancelling Poll A (\(statusCode)) must not publish cancelled result into UI/cache")
            // Apply metadata-only edit to vault, queue Poll B while GET is still held, then release GET and run Poll C (+3700s).
            try withMetadataOnlyEdit(cVaultV0, note: "s19-cancel-meta-\(statusCode)").write(to: distinctVaultFile)
            let pollBTask = Task {
                await engine.fetchAllResults(for: roProviderImmutable, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            }
            try await Task.sleep(for: .milliseconds(150))
            releaseGet.signal()
            let pollB = await pollBTask.value
            nativeClock.advance(by: 3700)
            let pollC = await engine.fetchAllResults(for: roProviderImmutable, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            let posts = StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count
            let gets = StubURLProtocol.requestedURLs.filter { $0 == forbiddenUsageURL }.count
            check(pollB.first?.ok == false
                  && pollB.first?.summary?.errorCode == "auth_persist_failed"
                  && pollB.first?.usage == nil
                  && pollC.first?.summary?.errorCode == "auth_persist_failed"
                  && pollC.first?.usage == nil
                  && posts == 1 && gets == 1,
                  "[§19 #1] vault cancel after unpersisted mint (\(statusCode)) must keep 1 POST + 1 GET across A/B/C with quota-free auth_persist_failed (posts=\(posts), gets=\(gets))")

            // Recovery via genuinely new V_new (older JWT iat than burned native V1) while native remains read-only with burned V1.
            let cVaultVNew = try auth(iat: now - 9 * 86400 - 60, refresh: "RT-s19-v\(idx)-vnew", oldHeuristic: false)
            let cVaultVNewToken = try accessToken(fromAuthData: cVaultVNew)
            try cVaultVNew.write(to: distinctVaultFile)
            let pollD = await engine.fetchAllResults(for: roProviderImmutable, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            let getsAfterRec = StubURLProtocol.requests.filter { $0.url == forbiddenUsageURL }
            check(pollD.first?.ok == true
                  && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count == 1
                  && getsAfterRec.count == 2
                  && getsAfterRec.last?.headers["Authorization"] == "Bearer \(cVaultVNewToken)",
                  "[§19 #1] vault cancel stop (\(statusCode)) must recover on genuinely new V_new without re-POSTing burned native RT")
        }

        // §19 #2 (native-only cancel + native->vault byte-copy import): cancel native Poll A during held GET after unpersisted mint,
        // verify no cancelled quota published, verify Native Poll B does 0 new POST/GET, then import byte-copy into vault -> 0 new POST/GET,
        // then replace imported file with V_new -> recovers with 0 new POST + 1 new GET.
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: roCodex.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: distinctVaultDir.path)
        let natCancelV0 = try auth(iat: now - 9 * 86400, refresh: "RT-s19-nat-v0", oldHeuristic: true)
        try natCancelV0.write(to: roAuthFile)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: roCodex.path)
        let natMintJWT = try jwt(iat: now + 245)
        let natMintBody = #"{"access_token":"\#(natMintJWT)","refresh_token":"RT-s19-nat-v1","id_token":"\#(natMintJWT)"}"#
        let (natGetStarted, natGetCont) = AsyncStream<Void>.makeStream()
        let natReleaseGet = DispatchSemaphore(value: 0)
        let natPostHits = CounterBox()
        let natGetHits = CounterBox()
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        StubURLProtocol.respond(oauthTokenURL) { _ in
            if natPostHits.next() == 1 { return (200, natMintBody) }
            return (400, #"{"error":{"code":"refresh_token_reused","message":"Reused"}}"#)
        }
        StubURLProtocol.respond(forbiddenUsageURL) { _ in
            if natGetHits.next() == 1 {
                natGetCont.yield(())
                natGetCont.finish()
                _ = natReleaseGet.wait(timeout: .now() + 5)
            }
            return (200, "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
        }
        let natStore = AccountCredentialStore(readVaultData: { nil }, writeVaultData: { _ in })
        let natEngine = ProviderEngine(
            credentialStore: natStore,
            providersOverride: [roProviderImmutable],
            homeDirectory: roHome.path,
            snapshotStore: QuotaSnapshotStore.store(homeDirectory: root.appendingPathComponent("s19-nat-snaps").path),
            now: { nativeClock.get() }
        )
        let natPollATask = Task {
            defer { natGetCont.finish() }
            return await natEngine.fetchAllResults(for: roProviderImmutable, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        }
        var natIter = natGetStarted.makeAsyncIterator()
        let natReachedGet = await natIter.next() != nil
        check(natReachedGet, "[§19 #2] native cancel test must reach held GET")
        natPollATask.cancel()
        let natPollA = await natPollATask.value
        let natCacheAfterCancel = await natEngine.fetchSingle(id: "codex")
        check(natPollA.isEmpty && natCacheAfterCancel?.summary?.errorCode == "unavailable",
              "[§19 #2] native cancel must not publish cancelled quota into UI/cache")
        let natPollBTask = Task {
            await natEngine.fetchAllResults(for: roProviderImmutable, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        }
        try await Task.sleep(for: .milliseconds(150))
        natReleaseGet.signal()
        let natPollB = await natPollBTask.value
        check(natPollB.first?.summary?.errorCode == "auth_persist_failed"
              && natPollB.first?.usage == nil
              && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count == 1
              && StubURLProtocol.requestedURLs.filter { $0 == forbiddenUsageURL }.count == 1,
              "[§19 #2] native follow-up after cancelled unpersisted mint must keep 1 POST + 1 GET")
        // Import exact byte-copy into vault -> 0 new POST/GET.
        let natImportedCopy = distinctVaultDir.appendingPathComponent("s19-nat-imported.json")
        try natCancelV0.write(to: natImportedCopy)
        try natStore.saveCredential(AccountCredential(
            id: "s19-nat-imported",
            providerId: "codex",
            accountLabel: "test@example.invalid",
            authMethod: .authFile,
            credential: natImportedCopy.path,
            metadata: ["accountId": "workspace", "workspaceUserId": "user"]
        ))
        let natAfterImport = await natEngine.fetchAllResults(for: roProviderImmutable, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        check(natAfterImport.first?.summary?.errorCode == "auth_persist_failed"
              && natAfterImport.first?.usage == nil
              && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count == 1
              && StubURLProtocol.requestedURLs.filter { $0 == forbiddenUsageURL }.count == 1,
              "[§19 #2] native->vault byte-copy import after cancelled unpersisted mint must make 0 new POST/GET")
        // Recovery via V_new in imported vault copy (older JWT iat than burned native V0).
        let natVNew = try auth(iat: now - 9 * 86400 - 60, refresh: "RT-s19-nat-vnew", oldHeuristic: false)
        let natVNewToken = try accessToken(fromAuthData: natVNew)
        try natVNew.write(to: natImportedCopy)
        let natRecovered = await natEngine.fetchAllResults(for: roProviderImmutable, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        let natGets = StubURLProtocol.requests.filter { $0.url == forbiddenUsageURL }
        check(natRecovered.first?.ok == true
              && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count == 1
              && natGets.count == 2
              && natGets.last?.headers["Authorization"] == "Bearer \(natVNewToken)",
              "[§19 #2] native->vault cancel stop must recover on V_new without re-POSTing burned native RT")

        // §19 #3 (cancel BEFORE OAuth mint completes): cancel while POST itself is held -> must NOT record false stop;
        // subsequent Poll B must still be allowed to refresh and succeed cleanly.
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: roCodex.path)
        let preMintV0 = try auth(iat: now - 9 * 86400, refresh: "RT-s19-premint-v0", oldHeuristic: true)
        try preMintV0.write(to: roAuthFile)
        let preMintJWT = try jwt(iat: now + 250)
        let preMintBody = #"{"access_token":"\#(preMintJWT)","refresh_token":"RT-s19-premint-v1","id_token":"\#(preMintJWT)"}"#
        let (postHeldStream, postHeldCont) = AsyncStream<Void>.makeStream()
        let releasePost = DispatchSemaphore(value: 0)
        let preMintPostHits = CounterBox()
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        StubURLProtocol.respond(oauthTokenURL, status: 200, body: preMintBody)
        StubURLProtocol.fail(oauthTokenURL) { _ in
            if preMintPostHits.next() == 1 {
                postHeldCont.yield(())
                postHeldCont.finish()
                _ = releasePost.wait(timeout: .now() + 5)
                return URLError(.cannotConnectToHost)
            }
            return nil
        }
        StubURLProtocol.respond(forbiddenUsageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
        let preMintEngine = ProviderEngine(
            credentialStore: AccountCredentialStore(readVaultData: { nil }, writeVaultData: { _ in }),
            providersOverride: [roProviderImmutable],
            homeDirectory: roHome.path,
            snapshotStore: QuotaSnapshotStore.store(homeDirectory: root.appendingPathComponent("s19-premint-snaps").path),
            now: { nativeClock.get() }
        )
        let preMintTaskA = Task {
            defer { postHeldCont.finish() }
            return await preMintEngine.fetchAllResults(for: roProviderImmutable, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        }
        var preMintIter = postHeldStream.makeAsyncIterator()
        let preMintReached = await preMintIter.next() != nil
        check(preMintReached, "[§19 #3] cancel-before-mint test must reach held POST")
        preMintTaskA.cancel()
        _ = await preMintTaskA.value
        releasePost.signal()
        let preMintPollB = await preMintEngine.fetchAllResults(for: roProviderImmutable, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        check(preMintPollB.first?.ok == true
              && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count == 2
              && StubURLProtocol.requestedURLs.filter { $0 == forbiddenUsageURL }.count == 1,
              "[§19 #3] cancelling before OAuth mint is confirmed must not install a false terminal stop")

        // §19 #4 (multi-waiter with one waiter alive): Waiter 1 & Waiter 2 coalesce on the same unpersisted-mint flight;
        // Waiter 1 cancels during held GET while Waiter 2 remains alive -> flight must complete and deliver real auth_persist_failed + Plus to Waiter 2.
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: roCodex.path)
        let mwV0 = try auth(iat: now - 9 * 86400, refresh: "RT-s19-mw-v0", oldHeuristic: true)
        try mwV0.write(to: roAuthFile)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: roCodex.path)
        let mwMintJWT = try jwt(iat: now + 255)
        let mwMintBody = #"{"access_token":"\#(mwMintJWT)","refresh_token":"RT-s19-mw-v1","id_token":"\#(mwMintJWT)"}"#
        let (mwGetStream, mwGetCont) = AsyncStream<Void>.makeStream()
        let mwReleaseGet = DispatchSemaphore(value: 0)
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        StubURLProtocol.respond(oauthTokenURL, status: 200, body: mwMintBody)
        StubURLProtocol.respond(forbiddenUsageURL) { _ in
            mwGetCont.yield(())
            mwGetCont.finish()
            _ = mwReleaseGet.wait(timeout: .now() + 5)
            return (200, "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
        }
        let mwEngine = ProviderEngine(
            credentialStore: AccountCredentialStore(readVaultData: { nil }, writeVaultData: { _ in }),
            providersOverride: [roProviderImmutable],
            homeDirectory: roHome.path,
            snapshotStore: QuotaSnapshotStore.store(homeDirectory: root.appendingPathComponent("s19-mw-snaps").path),
            now: { nativeClock.get() }
        )
        let mwWaiter1 = Task {
            defer { mwGetCont.finish() }
            return await mwEngine.fetchAllResults(for: roProviderImmutable, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        }
        var mwIter = mwGetStream.makeAsyncIterator()
        let mwReached = await mwIter.next() != nil
        check(mwReached, "[§19 #4] multi-waiter test must reach held GET")
        let mwWaiter2 = Task {
            await mwEngine.fetchAllResults(for: roProviderImmutable, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        }
        try await Task.sleep(for: .milliseconds(100))
        mwWaiter1.cancel()
        _ = await mwWaiter1.value
        mwReleaseGet.signal()
        let mwResult2 = await mwWaiter2.value
        check(mwResult2.first?.ok == false
              && mwResult2.first?.summary?.errorCode == "auth_persist_failed"
              && mwResult2.first?.usage?.accountPlan == "Plus"
              && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count == 1
              && StubURLProtocol.requestedURLs.filter { $0 == forbiddenUsageURL }.count == 1,
              "[§19 #4] cancelling one of two waiters must let live waiter receive real auth_persist_failed + Plus with 1 POST + 1 GET")

        // §19 #5 (external account/identity switch mid-flight + cancel): Account A burns RT-A1 and cancels while Account B replaces ~/.codex/auth.json;
        // Account B must never inherit Account A's stop or burned-chain guard.
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: roCodex.path)
        let swA = try auth(iat: now - 9 * 86400, refresh: "RT-s19-sw-A", oldHeuristic: true, account: "workspace-A")
        try swA.write(to: roAuthFile)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: roCodex.path)
        let swAMintJWT = try jwt(iat: now + 260, account: "workspace-A")
        let swAMintBody = #"{"access_token":"\#(swAMintJWT)","refresh_token":"RT-s19-sw-A2","id_token":"\#(swAMintJWT)"}"#
        let (swGetStream, swGetCont) = AsyncStream<Void>.makeStream()
        let swReleaseGet = DispatchSemaphore(value: 0)
        let swGetHits = CounterBox()
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        StubURLProtocol.respond(oauthTokenURL, status: 200, body: swAMintBody)
        StubURLProtocol.respond(forbiddenUsageURL) { _ in
            if swGetHits.next() == 1 {
                swGetCont.yield(())
                swGetCont.finish()
                _ = swReleaseGet.wait(timeout: .now() + 5)
            }
            return (200, "{\"plan_type\":\"pro\",\"rate_limit\":{}}")
        }
        let swEngine = ProviderEngine(
            credentialStore: AccountCredentialStore(readVaultData: { nil }, writeVaultData: { _ in }),
            providersOverride: [roProviderImmutable],
            homeDirectory: roHome.path,
            snapshotStore: QuotaSnapshotStore.store(homeDirectory: root.appendingPathComponent("s19-sw-snaps").path),
            now: { nativeClock.get() }
        )
        let swTaskA = Task {
            defer { swGetCont.finish() }
            return await swEngine.fetchAllResults(for: roProviderImmutable, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        }
        var swIter = swGetStream.makeAsyncIterator()
        let swReached = await swIter.next() != nil
        check(swReached, "[§19 #5] identity-switch cancel test must reach held GET")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: roCodex.path)
        let swB = try auth(iat: now + 265, refresh: "RT-s19-sw-B", oldHeuristic: false, account: "workspace-B")
        let swBToken = try accessToken(fromAuthData: swB)
        try swB.write(to: roAuthFile)
        swTaskA.cancel()
        _ = await swTaskA.value
        swReleaseGet.signal()
        let swPollB = await swEngine.fetchAllResults(for: roProviderImmutable, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        let swGets = StubURLProtocol.requests.filter { $0.url == forbiddenUsageURL }
        check(swPollB.first?.ok == true
              && swPollB.first?.resultAccountId?.lowercased() == "workspace-b"
              && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count == 1
              && swGets.count == 2
              && swGets.last?.headers["Authorization"] == "Bearer \(swBToken)",
              "[§19 #5] external switch to Account B during cancelled Account A mint must not leak Account A's guard to Account B")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: roCodex.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: distinctVaultDir.path)

        try await runAmbiguousPostChecks(
            root: root,
            now: now,
            oauthTokenURL: oauthTokenURL,
            usageURL: forbiddenUsageURL
        )
        try await runDurableGuardAndRestartChecks(
            root: root,
            now: now,
            oauthTokenURL: oauthTokenURL,
            usageURL: forbiddenUsageURL
        )
        try await runSection23HardeningChecks(
            root: root,
            now: now,
            oauthTokenURL: oauthTokenURL,
            usageURL: forbiddenUsageURL
        )
    }

    static func runRestartChildProbe(arguments: [String]) async throws {
        let mode = arguments[2]
        let homeDir = arguments[3]
        let expectedCode = arguments[4]
        let vaultPath = arguments.count >= 6 ? arguments[5] : ""
        let oauthTokenURL = "https://auth.openai.com/oauth/token"
        let usageURL = "https://chatgpt.com/backend-api/wham/usage"
        let now = Int(Date().timeIntervalSince1970)

        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        defer { StubURLProtocol.uninstall() }
        StubURLProtocol.respond(oauthTokenURL, status: 400, body: #"{"error":{"code":"refresh_token_reused","message":"Reused"}}"#)
        if mode == "cap-bak" {
            StubURLProtocol.respond(usageURL, status: 401, body: #"{"error":"unauthorized"}"#)
        } else {
            StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
        }

        var provider = CodexProvider(homeDirectory: homeDir, timeoutSeconds: 3)
        provider.desktopIsRunning = { false }
        provider.externalCLIIsRunning = { false }
        let immutableProvider = provider

        var vaultBytes: Data?
        let store = AccountCredentialStore(readVaultData: { vaultBytes }, writeVaultData: { vaultBytes = $0 })
        if !vaultPath.isEmpty {
            try store.saveCredential(AccountCredential(
                id: "child-\(mode)",
                providerId: "codex",
                accountLabel: "test@example.invalid",
                authMethod: .authFile,
                credential: vaultPath,
                metadata: ["accountId": "workspace", "workspaceUserId": "user"]
            ))
        }
        let clock = ClockBox()
        let engine = ProviderEngine(
            credentialStore: store,
            providersOverride: [immutableProvider],
            homeDirectory: homeDir,
            snapshotStore: QuotaSnapshotStore.store(homeDirectory: homeDir),
            now: { clock.get() }
        )

        if mode == "cap-bak" {
            let res = await engine.fetchAllResults(for: immutableProvider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            let posts = StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count
            let gets = StubURLProtocol.requestedURLs.filter { $0 == usageURL }.count
            check(res.first?.ok == false
                  && res.first?.summary?.errorCode == expectedCode
                  && posts == 0 && gets == 1,
                  "[§23 child cap-bak] burned evicted .bak must not trigger OAuth POST or fallback GET (code=\(res.first?.summary?.errorCode ?? "nil"), posts=\(posts), gets=\(gets))")
            print("CHILD_PASS:\(mode)")
            return
        }

        let blocked = await engine.fetchAllResults(for: immutableProvider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        let blockedPosts = StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count
        let blockedGets = StubURLProtocol.requestedURLs.filter { $0 == usageURL }.count
        check(blocked.first?.ok == false
              && blocked.first?.summary?.errorCode == expectedCode
              && blockedPosts == 0 && blockedGets == 0,
              "[child \(mode)] fresh child process must fail closed with \(expectedCode) and 0 POST/0 GET (got code=\(blocked.first?.summary?.errorCode ?? "nil"), posts=\(blockedPosts), gets=\(blockedGets))")

        if mode == "cap-saturated" {
            let codexDir = URL(fileURLWithPath: homeDir).appendingPathComponent(".codex")
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: codexDir.path)
            let acctB = try auth(iat: now + 450, refresh: "RT-s23-child-acctB", oldHeuristic: false, account: "workspace-B")
            try acctB.write(to: codexDir.appendingPathComponent("auth.json"))
            let resB = await engine.fetchAllResults(for: immutableProvider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            check(resB.first?.ok == true
                  && resB.first?.resultAccountId?.lowercased() == "workspace-b"
                  && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count == 0
                  && StubURLProtocol.requestedURLs.filter { $0 == usageURL }.count == 1,
                  "[§23 child cap-saturated] Account B must remain unaffected when Account A guard is saturated")
            print("CHILD_PASS:\(mode)")
            return
        }

        // Recover with genuinely new V_new (older JWT iat before compaction to prove burned-chain exclusion;
        // fresh post-compaction JWT iat after compaction floor is established).
        let vNewIAT = (mode.hasPrefix("cap-post-") || mode.hasPrefix("cap-mixed-")) ? (now + 600) : (now - 9 * 86400 - 120)
        let vNew = try auth(iat: vNewIAT, refresh: "RT-s21-child-vnew-\(mode)", oldHeuristic: false)
        let vNewToken = try accessToken(fromAuthData: vNew)
        if mode == "native" || mode == "cap-native" || mode == "cap-post-native" || mode == "cap-mixed-native" {
            let codexDir = URL(fileURLWithPath: homeDir).appendingPathComponent(".codex")
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: codexDir.path)
            try vNew.write(to: codexDir.appendingPathComponent("auth.json"))
        } else {
            try vNew.write(to: URL(fileURLWithPath: vaultPath))
        }
        let recovered = await engine.fetchAllResults(for: immutableProvider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
        let recPosts = StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count
        let recGets = StubURLProtocol.requests.filter { $0.url == usageURL }
        check(recovered.first?.ok == true
              && recPosts == 0
              && recGets.count == 1
              && recGets.last?.headers["Authorization"] == "Bearer \(vNewToken)",
              "[child \(mode)] fresh child process must recover on V_new with 0 POST + 1 GET (posts=\(recPosts), gets=\(recGets.count))")
        print("CHILD_PASS:\(mode)")
    }

    static func runRaceChildProbe(arguments: [String]) async throws {
        // Usage: --race-child-probe <mode> <homeDir> <authFilePath> <rotatedRefresh> <accountOrNONE>
        let mode = arguments[2]
        let homeDir = arguments[3]
        let authFilePath = arguments[4]
        let rotatedRefresh = arguments[5]
        let accountArg = arguments.count >= 7 ? arguments[6] : "workspace"
        let oauthTokenURL = "https://auth.openai.com/oauth/token"
        let usageURL = "https://chatgpt.com/backend-api/wham/usage"
        let now = Int(Date().timeIntervalSince1970)

        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        defer { StubURLProtocol.uninstall() }

        let rotatedJWT: String
        if accountArg == "NONE" {
            let claims: [String: Any] = ["iat": now + 1200, "exp": now + 11 * 86400, "jti": rotatedRefresh]
            let payload = try JSONSerialization.data(withJSONObject: claims, options: [.sortedKeys]).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
            rotatedJWT = "e30.\(payload).sig"
        } else {
            rotatedJWT = try jwt(iat: now + 1200, account: accountArg, jti: rotatedRefresh)
        }
        StubURLProtocol.respond(
            oauthTokenURL,
            status: 200,
            body: #"{"access_token":"\#(rotatedJWT)","refresh_token":"\#(rotatedRefresh)","id_token":"\#(rotatedJWT)"}"#
        )
        StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")

        var provider = CodexProvider(homeDirectory: homeDir, timeoutSeconds: 5)
        provider.desktopIsRunning = { false }
        provider.externalCLIIsRunning = { false }
        let immutableProvider = provider

        if mode == "refresh" {
            let creds = try immutableProvider.loadCredentials(from: authFilePath)
            var status = "ok"
            var finalRT = ""
            do {
                let refreshed = try await immutableProvider.performSerializedRefresh(
                    creds,
                    fallbackRefreshToken: creds.refreshToken ?? "",
                    persistTo: [authFilePath]
                )
                finalRT = refreshed.refreshToken ?? ""
            } catch let e as ProviderError {
                status = "err:\(e.code)"
            } catch {
                status = "err:other"
            }
            let posts = StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count
            let gets = StubURLProtocol.requestedURLs.filter { $0 == usageURL }.count
            print("RACE_CHILD status=\(status) posts=\(posts) gets=\(gets) final_rt=\(finalRT)")
            return
        }

        if mode == "restart-poll" {
            var vaultBytes: Data?
            let store = AccountCredentialStore(readVaultData: { vaultBytes }, writeVaultData: { vaultBytes = $0 })
            var metadata: [String: String] = [:]
            if accountArg != "NONE" {
                metadata["accountId"] = accountArg
                metadata["workspaceUserId"] = "user"
            }
            try store.saveCredential(AccountCredential(
                id: "race-restart-\(UUID().uuidString)",
                providerId: "codex",
                accountLabel: accountArg == "NONE" ? "unidentified" : "test@example.invalid",
                authMethod: .authFile,
                credential: authFilePath,
                metadata: metadata
            ))
            let clock = ClockBox()
            let engine = ProviderEngine(
                credentialStore: store,
                providersOverride: [immutableProvider],
                homeDirectory: homeDir,
                snapshotStore: QuotaSnapshotStore.store(homeDirectory: homeDir),
                now: { clock.get() }
            )
            let results = await engine.fetchAllResults(for: immutableProvider, backgroundAutomatic: false, enforceCodexActiveOnly: false)
            let posts = StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count
            let gets = StubURLProtocol.requestedURLs.filter { $0 == usageURL }.count
            let ok = results.first?.ok == true
            let code = results.first?.summary?.errorCode ?? "none"
            print("RACE_RESTART ok=\(ok) code=\(code) posts=\(posts) gets=\(gets)")
            return
        }

        preconditionFailure("Unknown --race-child-probe mode: \(mode)")
    }

    static func runAmbiguousPostChecks(
        root: URL,
        now: Int,
        oauthTokenURL: String,
        usageURL: String
    ) async throws {
        let fm = FileManager.default
        let clock = ClockBox()

        func makeEnv(_ tag: String, timeoutSeconds: Double = 3) throws -> (home: URL, codexDir: URL, authFile: URL, vaultDir: URL, provider: CodexProvider) {
            let home = root.appendingPathComponent("s21-\(tag)-\(UUID().uuidString)")
            let codexDir = home.appendingPathComponent(".codex")
            let vaultDir = home.appendingPathComponent("vault")
            try fm.createDirectory(at: codexDir, withIntermediateDirectories: true)
            try fm.createDirectory(at: vaultDir, withIntermediateDirectories: true)
            let lockFile = codexDir.appendingPathComponent("auth.json.lock")
            try Data().write(to: lockFile)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: lockFile.path)
            var provider = CodexProvider(homeDirectory: home.path, timeoutSeconds: timeoutSeconds)
            provider.desktopIsRunning = { false }
            provider.externalCLIIsRunning = { false }
            return (home, codexDir, codexDir.appendingPathComponent("auth.json"), vaultDir, provider)
        }

        // §21 #1a-1 (Native, writable disk): Held POST -> 200 + cancel last waiter -> shielded transaction persists rotated token,
        // no cancelled quota published, Poll B uses persisted AT1 with 1 POST + 1 GET total.
        do {
            let env = try makeEnv("1a-native")
            try auth(iat: now - 9 * 86400, refresh: "RT-s21-1a-nat-v0", oldHeuristic: true).write(to: env.authFile)
            let rotatedJWT = try jwt(iat: now + 300)
            let rotatedBody = #"{"access_token":"\#(rotatedJWT)","refresh_token":"RT-s21-1a-nat-v1","id_token":"\#(rotatedJWT)"}"#
            let (postStream, postCont) = AsyncStream<Void>.makeStream()
            let releasePost = DispatchSemaphore(value: 0)
            let postHits = CounterBox()
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(oauthTokenURL) { _ in
                if postHits.next() == 1 {
                    postCont.yield(())
                    postCont.finish()
                    _ = releasePost.wait(timeout: .now() + 5)
                    return (200, rotatedBody)
                }
                return (400, #"{"error":{"code":"refresh_token_reused","message":"Reused"}}"#)
            }
            StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
            let engine = ProviderEngine(
                credentialStore: AccountCredentialStore(readVaultData: { nil }, writeVaultData: { _ in }),
                providersOverride: [env.provider],
                homeDirectory: env.home.path,
                snapshotStore: QuotaSnapshotStore.store(homeDirectory: env.home.path),
                now: { clock.get() }
            )
            let pollATask = Task {
                await engine.fetchAllResults(for: env.provider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            }
            var iter = postStream.makeAsyncIterator()
            let reached = await iter.next() != nil
            check(reached, "[§21 #1a native] must reach held POST")
            pollATask.cancel()
            let pollA = await pollATask.value
            let cacheAfterCancel = await engine.fetchSingle(id: "codex")
            check(pollA.isEmpty && cacheAfterCancel?.summary?.errorCode == "unavailable",
                  "[§21 #1a native] cancelling during held POST must not publish cancelled quota")
            releasePost.signal()
            let pollB = await engine.fetchAllResults(for: env.provider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            let posts = StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count
            let gets = StubURLProtocol.requests.filter { $0.url == usageURL }
            let savedCreds = try env.provider.loadCredentials(from: env.authFile.path)
            check(pollB.first?.ok == true
                  && savedCreds.refreshToken == "RT-s21-1a-nat-v1"
                  && posts == 1 && gets.count == 1
                  && gets.last?.headers["Authorization"] == "Bearer \(rotatedJWT)",
                  "[§21 #1a native] shielded POST must persist rotated token and let Poll B finish in 1 POST + 1 GET (posts=\(posts), gets=\(gets.count))")
        }

        // §21 #1a-2 (Distinct vault, writable disk): Held POST -> 200 + cancel last waiter -> persists rotated token, 1 POST + 1 GET total.
        do {
            let env = try makeEnv("1a-vault")
            let vaultFile = env.vaultDir.appendingPathComponent("vault.json")
            try auth(iat: now - 9 * 86400 - 300, refresh: "RT-s21-1a-v-old", oldHeuristic: true).write(to: vaultFile)
            try auth(iat: now - 9 * 86400, refresh: "RT-s21-1a-v-v1", oldHeuristic: true).write(to: env.authFile)
            let rotatedJWT = try jwt(iat: now + 305)
            let rotatedBody = #"{"access_token":"\#(rotatedJWT)","refresh_token":"RT-s21-1a-v-v2","id_token":"\#(rotatedJWT)"}"#
            let (postStream, postCont) = AsyncStream<Void>.makeStream()
            let releasePost = DispatchSemaphore(value: 0)
            let postHits = CounterBox()
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(oauthTokenURL) { _ in
                if postHits.next() == 1 {
                    postCont.yield(())
                    postCont.finish()
                    _ = releasePost.wait(timeout: .now() + 5)
                    return (200, rotatedBody)
                }
                return (400, #"{"error":{"code":"refresh_token_reused","message":"Reused"}}"#)
            }
            StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
            var vaultBytes: Data?
            let store = AccountCredentialStore(readVaultData: { vaultBytes }, writeVaultData: { vaultBytes = $0 })
            try store.saveCredential(AccountCredential(
                id: "s21-1a-vault",
                providerId: "codex",
                accountLabel: "test@example.invalid",
                authMethod: .authFile,
                credential: vaultFile.path,
                metadata: ["accountId": "workspace", "workspaceUserId": "user"]
            ))
            let engine = ProviderEngine(
                credentialStore: store,
                providersOverride: [env.provider],
                homeDirectory: env.home.path,
                snapshotStore: QuotaSnapshotStore.store(homeDirectory: env.home.path),
                now: { clock.get() }
            )
            let pollATask = Task {
                await engine.fetchAllResults(for: env.provider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            }
            var iter = postStream.makeAsyncIterator()
            let reached = await iter.next() != nil
            check(reached, "[§21 #1a vault] must reach held POST")
            pollATask.cancel()
            let pollA = await pollATask.value
            let cacheAfterCancel = await engine.fetchSingle(id: "codex")
            check(pollA.isEmpty && cacheAfterCancel?.summary?.errorCode == "unavailable",
                  "[§21 #1a vault] cancelling during held POST must not publish cancelled quota")
            releasePost.signal()
            let pollB = await engine.fetchAllResults(for: env.provider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            let posts = StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count
            let gets = StubURLProtocol.requests.filter { $0.url == usageURL }
            check(pollB.first?.ok == true
                  && posts == 1 && gets.count == 1
                  && gets.last?.headers["Authorization"] == "Bearer \(rotatedJWT)",
                  "[§21 #1a vault] shielded POST must persist rotated token and let Poll B finish in 1 POST + 1 GET (posts=\(posts), gets=\(gets.count))")
        }

        // §21 #1b (Native + Distinct vault, READ-ONLY disk): Held POST -> 200 + cancel last waiter -> fails closed with 1 POST + 0 GET,
        // survives metadata-only vault edit, and recovers on V_new.
        for isVault in [false, true] {
            let env = try makeEnv(isVault ? "1b-vault" : "1b-native")
            defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: env.codexDir.path) }
            let vaultFile = env.vaultDir.appendingPathComponent("vault.json")
            let v0 = try auth(iat: now - 9 * 86400 - 300, refresh: "RT-s21-1b-\(isVault)-v0", oldHeuristic: true)
            let v1 = try auth(iat: now - 9 * 86400, refresh: "RT-s21-1b-\(isVault)-v1", oldHeuristic: true)
            if isVault { try v0.write(to: vaultFile) }
            try v1.write(to: env.authFile)
            try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: env.codexDir.path)

            let rotatedJWT = try jwt(iat: now + 310)
            let rotatedBody = #"{"access_token":"\#(rotatedJWT)","refresh_token":"RT-s21-1b-\#(isVault)-v2","id_token":"\#(rotatedJWT)"}"#
            let (postStream, postCont) = AsyncStream<Void>.makeStream()
            let releasePost = DispatchSemaphore(value: 0)
            let postHits = CounterBox()
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(oauthTokenURL) { _ in
                if postHits.next() == 1 {
                    postCont.yield(())
                    postCont.finish()
                    _ = releasePost.wait(timeout: .now() + 5)
                    return (200, rotatedBody)
                }
                return (400, #"{"error":{"code":"refresh_token_reused","message":"Reused"}}"#)
            }
            StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")

            var vaultBytes: Data?
            let store = AccountCredentialStore(readVaultData: { vaultBytes }, writeVaultData: { vaultBytes = $0 })
            if isVault {
                try store.saveCredential(AccountCredential(
                    id: "s21-1b-vault",
                    providerId: "codex",
                    accountLabel: "test@example.invalid",
                    authMethod: .authFile,
                    credential: vaultFile.path,
                    metadata: ["accountId": "workspace", "workspaceUserId": "user"]
                ))
            }
            let engine = ProviderEngine(
                credentialStore: store,
                providersOverride: [env.provider],
                homeDirectory: env.home.path,
                snapshotStore: QuotaSnapshotStore.store(homeDirectory: env.home.path),
                now: { clock.get() }
            )
            let pollATask = Task {
                await engine.fetchAllResults(for: env.provider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            }
            var iter = postStream.makeAsyncIterator()
            let reached = await iter.next() != nil
            check(reached, "[§21 #1b \(isVault ? "vault" : "native")] must reach held POST")
            pollATask.cancel()
            let pollA = await pollATask.value
            let cacheAfterCancel = await engine.fetchSingle(id: "codex")
            check(pollA.isEmpty && cacheAfterCancel?.summary?.errorCode == "unavailable",
                  "[§21 #1b \(isVault ? "vault" : "native")] cancel during POST must not publish cancelled quota")
            releasePost.signal()
            if isVault {
                try withMetadataOnlyEdit(v0, note: "s21-1b-meta").write(to: vaultFile)
            }
            let pollB = await engine.fetchAllResults(for: env.provider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            let posts = StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count
            let gets = StubURLProtocol.requestedURLs.filter { $0 == usageURL }.count
            check(pollB.first?.ok == false
                  && pollB.first?.summary?.errorCode == "auth_persist_failed"
                  && pollB.first?.usage == nil
                  && posts == 1 && gets == 0,
                  "[§21 #1b \(isVault ? "vault" : "native")] read-only cancel during POST must fail closed with 1 POST + 0 GET (posts=\(posts), gets=\(gets))")

            let vNew = try auth(iat: now - 9 * 86400 - 120, refresh: "RT-s21-1b-\(isVault)-vnew", oldHeuristic: false)
            let vNewToken = try accessToken(fromAuthData: vNew)
            if isVault {
                try vNew.write(to: vaultFile)
            } else {
                try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: env.codexDir.path)
                try vNew.write(to: env.authFile)
            }
            let pollC = await engine.fetchAllResults(for: env.provider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            let recGets = StubURLProtocol.requests.filter { $0.url == usageURL }
            check(pollC.first?.ok == true
                  && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count == 1
                  && recGets.count == 1
                  && recGets.last?.headers["Authorization"] == "Bearer \(vNewToken)",
                  "[§21 #1b \(isVault ? "vault" : "native")] must recover on V_new without re-POSTing burned RT")
        }

        // §21 #1c (Post-dispatch ambiguous failures: URLError.timedOut, URLError.networkConnectionLost, truncated 200 JSON)
        // on both native and distinct vault -> fail closed (1 POST + 0 GET), survive metadata edit & engine restart, recover on V_new.
        enum AmbiguousKind: String, CaseIterable { case timedOut, connectionLost, truncated200 }
        for kind in AmbiguousKind.allCases {
            for isVault in [false, true] {
                let env = try makeEnv("1c-\(kind.rawValue)-\(isVault ? "vault" : "native")")
                let vaultFile = env.vaultDir.appendingPathComponent("vault.json")
                let v0 = try auth(iat: now - 9 * 86400 - 300, refresh: "RT-s21-1c-\(kind.rawValue)-\(isVault)-v0", oldHeuristic: true)
                let v1 = try auth(iat: now - 9 * 86400, refresh: "RT-s21-1c-\(kind.rawValue)-\(isVault)-v1", oldHeuristic: true)
                if isVault { try v0.write(to: vaultFile) }
                try v1.write(to: env.authFile)

                StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
                switch kind {
                case .timedOut:
                    StubURLProtocol.fail(oauthTokenURL) { _ in URLError(.timedOut) }
                case .connectionLost:
                    StubURLProtocol.fail(oauthTokenURL) { _ in URLError(.networkConnectionLost) }
                case .truncated200:
                    StubURLProtocol.respond(oauthTokenURL, status: 200, body: "{\"access_token\":")
                }
                StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")

                var vaultBytes: Data?
                let store = AccountCredentialStore(readVaultData: { vaultBytes }, writeVaultData: { vaultBytes = $0 })
                if isVault {
                    try store.saveCredential(AccountCredential(
                        id: "s21-1c-\(kind.rawValue)",
                        providerId: "codex",
                        accountLabel: "test@example.invalid",
                        authMethod: .authFile,
                        credential: vaultFile.path,
                        metadata: ["accountId": "workspace", "workspaceUserId": "user"]
                    ))
                }
                let engine1 = ProviderEngine(
                    credentialStore: store,
                    providersOverride: [env.provider],
                    homeDirectory: env.home.path,
                    snapshotStore: QuotaSnapshotStore.store(homeDirectory: env.home.path),
                    now: { clock.get() }
                )
                let pollA = await engine1.fetchAllResults(for: env.provider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
                if isVault {
                    try withMetadataOnlyEdit(v0, note: "s21-1c-meta").write(to: vaultFile)
                }
                let pollB = await engine1.fetchAllResults(for: env.provider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
                // Fresh engine on same homeDir must also fail closed with 0 new POST/GET.
                let engine2 = ProviderEngine(
                    credentialStore: store,
                    providersOverride: [env.provider],
                    homeDirectory: env.home.path,
                    snapshotStore: QuotaSnapshotStore.store(homeDirectory: env.home.path),
                    now: { clock.get() }
                )
                let pollC = await engine2.fetchAllResults(for: env.provider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
                let posts = StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count
                let gets = StubURLProtocol.requestedURLs.filter { $0 == usageURL }.count
                check(pollA.first?.summary?.errorCode == "auth_persist_failed"
                      && pollB.first?.summary?.errorCode == "auth_persist_failed"
                      && pollC.first?.summary?.errorCode == "auth_persist_failed"
                      && posts == 1 && gets == 0,
                      "[§21 #1c \(kind.rawValue) \(isVault ? "vault" : "native")] ambiguous POST must fail closed across retries & restart with 1 POST + 0 GET (posts=\(posts), gets=\(gets))")

                let vNew = try auth(iat: now - 9 * 86400 - 120, refresh: "RT-s21-1c-\(kind.rawValue)-\(isVault)-vnew", oldHeuristic: false)
                let vNewToken = try accessToken(fromAuthData: vNew)
                try vNew.write(to: isVault ? vaultFile : env.authFile)
                let pollD = await engine2.fetchAllResults(for: env.provider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
                let recGets = StubURLProtocol.requests.filter { $0.url == usageURL }
                check(pollD.first?.ok == true
                      && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count == 1
                      && recGets.count == 1
                      && recGets.last?.headers["Authorization"] == "Bearer \(vNewToken)",
                      "[§21 #1c \(kind.rawValue) \(isVault ? "vault" : "native")] must recover cleanly on V_new")
            }
        }

        // §21 #1d (Real deadline timeout — held POST exceeds CodexProvider.timeoutSeconds)
        do {
            let env = try makeEnv("1d-deadline", timeoutSeconds: 0.35)
            try auth(iat: now - 9 * 86400, refresh: "RT-s21-1d-v0", oldHeuristic: true).write(to: env.authFile)
            let releaseHungPost = DispatchSemaphore(value: 0)
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(oauthTokenURL) { _ in
                _ = releaseHungPost.wait(timeout: .now() + 2)
                return (503, #"{"error":"late"}"#)
            }
            StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
            let engine = ProviderEngine(
                credentialStore: AccountCredentialStore(readVaultData: { nil }, writeVaultData: { _ in }),
                providersOverride: [env.provider],
                homeDirectory: env.home.path,
                snapshotStore: QuotaSnapshotStore.store(homeDirectory: env.home.path),
                now: { clock.get() }
            )
            let pollA = await engine.fetchAllResults(for: env.provider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            releaseHungPost.signal()
            let pollB = await engine.fetchAllResults(for: env.provider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            let posts = StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count
            let gets = StubURLProtocol.requestedURLs.filter { $0 == usageURL }.count
            check(pollA.first?.summary?.errorCode == "auth_persist_failed"
                  && pollB.first?.summary?.errorCode == "auth_persist_failed"
                  && posts == 1 && gets == 0,
                  "[§21 #1d deadline] real withTimeout on hung POST must fail closed with 1 POST + 0 GET (pollA=\(pollA.first?.summary?.errorCode ?? "nil"), pollB=\(pollB.first?.summary?.errorCode ?? "nil"), posts=\(posts), gets=\(gets))")
            let vNew = try auth(iat: now - 9 * 86400 - 120, refresh: "RT-s21-1d-vnew", oldHeuristic: false)
            try vNew.write(to: env.authFile)
            let pollC = await engine.fetchAllResults(for: env.provider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            check(pollC.first?.ok == true
                  && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count == 1
                  && StubURLProtocol.requestedURLs.filter { $0 == usageURL }.count == 1,
                  "[§21 #1d deadline] must recover cleanly on V_new")
        }

        // §21 #1e-1 (Control: definite pre-dispatch errors roll back WAL so next poll succeeds)
        for code in [URLError.Code.notConnectedToInternet, URLError.Code.cannotConnectToHost] {
            let env = try makeEnv("1e-predispatch-\(code.rawValue)")
            try auth(iat: now - 9 * 86400, refresh: "RT-s21-1e-pre-\(code.rawValue)-v0", oldHeuristic: true).write(to: env.authFile)
            let freshJWT = try jwt(iat: now + 320)
            let freshBody = #"{"access_token":"\#(freshJWT)","refresh_token":"RT-s21-1e-pre-\#(code.rawValue)-v1","id_token":"\#(freshJWT)"}"#
            let attempts = CounterBox()
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(oauthTokenURL, status: 200, body: freshBody)
            StubURLProtocol.fail(oauthTokenURL) { _ in
                attempts.next() == 1 ? URLError(code) : nil
            }
            StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
            let engine = ProviderEngine(
                credentialStore: AccountCredentialStore(readVaultData: { nil }, writeVaultData: { _ in }),
                providersOverride: [env.provider],
                homeDirectory: env.home.path,
                snapshotStore: QuotaSnapshotStore.store(homeDirectory: env.home.path),
                now: { clock.get() }
            )
            let pollA = await engine.fetchAllResults(for: env.provider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            let pollB = await engine.fetchAllResults(for: env.provider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            let posts = StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count
            let gets = StubURLProtocol.requestedURLs.filter { $0 == usageURL }.count
            check(pollA.first?.ok == false
                  && pollA.first?.summary?.errorCode == "oauth_network_unavailable"
                  && pollB.first?.ok == true
                  && posts == 2
                  && gets == 1,
                  "[§21 #1e pre-dispatch \(code.rawValue)] definite pre-dispatch transport error must roll back WAL and allow clean retry (pollA=\(pollA.first?.summary?.errorCode ?? "nil"), pollB.ok=\(pollB.first?.ok.description ?? "nil"), pollB.code=\(pollB.first?.summary?.errorCode ?? "nil"), posts=\(posts), gets=\(gets))")
        }

        // §21 #1e-2 (Control: cancel BEFORE dispatch while waiting on external flock -> 0 POST, 0 WAL, next poll succeeds)
        do {
            let env = try makeEnv("1e-before-dispatch")
            try auth(iat: now - 9 * 86400, refresh: "RT-s21-1e-prelock-v0", oldHeuristic: true).write(to: env.authFile)
            let freshJWT = try jwt(iat: now + 325)
            let freshBody = #"{"access_token":"\#(freshJWT)","refresh_token":"RT-s21-1e-prelock-v1","id_token":"\#(freshJWT)"}"#
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(oauthTokenURL, status: 200, body: freshBody)
            StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
            let engine = ProviderEngine(
                credentialStore: AccountCredentialStore(readVaultData: { nil }, writeVaultData: { _ in }),
                providersOverride: [env.provider],
                homeDirectory: env.home.path,
                snapshotStore: QuotaSnapshotStore.store(homeDirectory: env.home.path),
                now: { clock.get() }
            )
            let holder = try holdLock(path: env.authFile.path, seconds: 0.6)
            let taskA = Task {
                await engine.fetchAllResults(for: env.provider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            }
            try await Task.sleep(for: .milliseconds(150))
            taskA.cancel()
            _ = await taskA.value
            holder.waitUntilExit()
            let postsAfterCancel = StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count
            let guardFileExists = fm.fileExists(atPath: CodexRefreshGuardStore.guardFileURL(homeDirectory: env.home.path).path)
            check(postsAfterCancel == 0 && !guardFileExists,
                  "[§21 #1e pre-dispatch cancel] cancelling before flock/POST must make 0 POST and install 0 WAL")
            let pollB = await engine.fetchAllResults(for: env.provider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            check(pollB.first?.ok == true
                  && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count == 1
                  && StubURLProtocol.requestedURLs.filter { $0 == usageURL }.count == 1,
                  "[§21 #1e pre-dispatch cancel] next poll after pre-dispatch cancel must refresh cleanly")
        }

        // §21 #1e-3 (Control: multi-waiter during held POST — Waiter 1 cancels while Waiter 2 stays alive -> Waiter 2 gets ok == true)
        do {
            let env = try makeEnv("1e-multiwaiter-post")
            try auth(iat: now - 9 * 86400, refresh: "RT-s21-1e-mw-v0", oldHeuristic: true).write(to: env.authFile)
            let freshJWT = try jwt(iat: now + 330)
            let freshBody = #"{"access_token":"\#(freshJWT)","refresh_token":"RT-s21-1e-mw-v1","id_token":"\#(freshJWT)"}"#
            let (postStream, postCont) = AsyncStream<Void>.makeStream()
            let releasePost = DispatchSemaphore(value: 0)
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(oauthTokenURL) { _ in
                postCont.yield(())
                postCont.finish()
                _ = releasePost.wait(timeout: .now() + 5)
                return (200, freshBody)
            }
            StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
            let engine = ProviderEngine(
                credentialStore: AccountCredentialStore(readVaultData: { nil }, writeVaultData: { _ in }),
                providersOverride: [env.provider],
                homeDirectory: env.home.path,
                snapshotStore: QuotaSnapshotStore.store(homeDirectory: env.home.path),
                now: { clock.get() }
            )
            let w1 = Task {
                await engine.fetchAllResults(for: env.provider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            }
            var iter = postStream.makeAsyncIterator()
            let reached = await iter.next() != nil
            check(reached, "[§21 #1e multi-waiter POST] must reach held POST")
            let w2 = Task {
                await engine.fetchAllResults(for: env.provider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            }
            try await Task.sleep(for: .milliseconds(100))
            w1.cancel()
            _ = await w1.value
            releasePost.signal()
            let r2 = await w2.value
            check(r2.first?.ok == true
                  && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count == 1
                  && StubURLProtocol.requestedURLs.filter { $0 == usageURL }.count == 1,
                  "[§21 #1e multi-waiter POST] cancelling 1 of 2 waiters during held POST must deliver real ok result to live waiter")
        }

        // §21 #1f (Gatekeeper R13): 401-triggered auth_persist_failed (ambiguous POST timeout, unwritable guard dir,
        // and recoverFromSourceAndRead refresh ambiguity) must never fall through to ~/.codex/auth.json.bak GET
        // or downgrade auth_persist_failed into recovery_refresh_failed.
        do {
            // Subcase 1: 401 -> ambiguous POST URLError.timedOut with fresh ~/.codex/auth.json.bak present.
            let env = try makeEnv("1f-401-ambiguous")
            let vaultFile = env.vaultDir.appendingPathComponent("vault.json")
            let bakFile = env.codexDir.appendingPathComponent("auth.json.bak")
            let v0 = try auth(iat: now - 3600, refresh: "RT-s21-1f-amb-v0", oldHeuristic: false)
            let vBak = try auth(iat: now - 1800, refresh: "RT-s21-1f-amb-bak", oldHeuristic: false)
            try v0.write(to: vaultFile)
            try v0.write(to: env.authFile)
            try vBak.write(to: bakFile)

            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.fail(oauthTokenURL) { _ in URLError(.timedOut) }
            let getHits = CounterBox()
            StubURLProtocol.respond(usageURL) { _ in
                if getHits.next() == 1 { return (401, #"{"error":"unauthorized"}"#) }
                return (200, "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
            }

            var vaultBytes: Data?
            let store = AccountCredentialStore(readVaultData: { vaultBytes }, writeVaultData: { vaultBytes = $0 })
            try store.saveCredential(AccountCredential(
                id: "s21-1f-amb",
                providerId: "codex",
                accountLabel: "test@example.invalid",
                authMethod: .authFile,
                credential: vaultFile.path,
                metadata: ["accountId": "workspace", "workspaceUserId": "user"]
            ))
            let engine1 = ProviderEngine(
                credentialStore: store,
                providersOverride: [env.provider],
                homeDirectory: env.home.path,
                snapshotStore: QuotaSnapshotStore.store(homeDirectory: env.home.path),
                now: { clock.get() }
            )
            let pollA = await engine1.fetchAllResults(for: env.provider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            let engine2 = ProviderEngine(
                credentialStore: store,
                providersOverride: [env.provider],
                homeDirectory: env.home.path,
                snapshotStore: QuotaSnapshotStore.store(homeDirectory: env.home.path),
                now: { clock.get() }
            )
            let pollB = await engine2.fetchAllResults(for: env.provider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            let posts = StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count
            let gets = StubURLProtocol.requestedURLs.filter { $0 == usageURL }.count
            check(pollA.first?.ok == false
                  && pollA.first?.summary?.errorCode == "auth_persist_failed"
                  && pollB.first?.summary?.errorCode == "auth_persist_failed"
                  && posts == 1 && gets == 1,
                  "[§21 #1f-1 401 ambiguous] 401-triggered ambiguous POST must not fall through to auth.json.bak GET (pollA=\(pollA.first?.summary?.errorCode ?? "nil"), pollB=\(pollB.first?.summary?.errorCode ?? "nil"), posts=\(posts), gets=\(gets))")
        }

        do {
            // Subcase 2: 401 -> unwritable 0o500 guard dir with fresh ~/.codex/auth.json.bak present -> 0 POST, 1 GET, auth_persist_failed.
            let env = try makeEnv("1f-401-unwritable")
            let guardURL = CodexRefreshGuardStore.guardFileURL(homeDirectory: env.home.path)
            let supportDir = guardURL.deletingLastPathComponent()
            defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: supportDir.path) }
            try fm.createDirectory(at: supportDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let vaultFile = env.vaultDir.appendingPathComponent("vault.json")
            let bakFile = env.codexDir.appendingPathComponent("auth.json.bak")
            let v0 = try auth(iat: now - 3600, refresh: "RT-s21-1f-unw-v0", oldHeuristic: false)
            let vBak = try auth(iat: now - 1800, refresh: "RT-s21-1f-unw-bak", oldHeuristic: false)
            try v0.write(to: vaultFile)
            try v0.write(to: env.authFile)
            try vBak.write(to: bakFile)

            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(oauthTokenURL, status: 200, body: #"{"access_token":"\#(try jwt(iat: now + 335))","refresh_token":"RT-s21-1f-unw-v1"}"#)
            let getHits = CounterBox()
            StubURLProtocol.respond(usageURL) { _ in
                if getHits.next() == 1 { return (401, #"{"error":"unauthorized"}"#) }
                return (200, "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
            }

            var vaultBytes: Data?
            let store = AccountCredentialStore(readVaultData: { vaultBytes }, writeVaultData: { vaultBytes = $0 })
            try store.saveCredential(AccountCredential(
                id: "s21-1f-unw",
                providerId: "codex",
                accountLabel: "test@example.invalid",
                authMethod: .authFile,
                credential: vaultFile.path,
                metadata: ["accountId": "workspace", "workspaceUserId": "user"]
            ))
            let engine = ProviderEngine(
                credentialStore: store,
                providersOverride: [env.provider],
                homeDirectory: env.home.path,
                snapshotStore: QuotaSnapshotStore.store(homeDirectory: env.home.path),
                now: { clock.get() }
            )
            await engine.hydratePersistedSnapshotsIfNeeded()
            try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: supportDir.path)
            let pollA = await engine.fetchAllResults(for: env.provider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            let posts = StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count
            let gets = StubURLProtocol.requestedURLs.filter { $0 == usageURL }.count
            check(pollA.first?.ok == false
                  && pollA.first?.summary?.errorCode == "auth_persist_failed"
                  && posts == 0 && gets == 1,
                  "[§21 #1f-2 401 unwritable] 401 with unwritable guard dir must fail closed before POST without fallback GET (code=\(pollA.first?.summary?.errorCode ?? "nil"), posts=\(posts), gets=\(gets))")
        }

        do {
            // Subcase 3: 401 on refreshless vault copy -> recoverFromSourceAndRead refreshes expired native -> ambiguous POST timeout ->
            // must preserve auth_persist_failed (never downgrade to recovery_refresh_failed) and stay stopped.
            let env = try makeEnv("1f-recovery-refresh-ambiguous")
            let vaultFile = env.vaultDir.appendingPathComponent("vault.json")
            let tok0 = try jwt(iat: now - 3600)
            let refreshlessVault = try JSONSerialization.data(withJSONObject: [
                "auth_mode": "chatgpt",
                "last_refresh": ISO8601DateFormatter().string(from: Date()),
                "tokens": ["access_token": tok0, "id_token": tok0, "account_id": "workspace"]
            ], options: [.sortedKeys])
            let expiredNative = try auth(iat: now - 9 * 86400, refresh: "RT-s21-1f-rec-v1", oldHeuristic: true)
            try refreshlessVault.write(to: vaultFile)
            try expiredNative.write(to: env.authFile)

            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.fail(oauthTokenURL) { _ in URLError(.timedOut) }
            StubURLProtocol.respond(usageURL, status: 401, body: #"{"error":"unauthorized"}"#)

            var vaultBytes: Data?
            let store = AccountCredentialStore(readVaultData: { vaultBytes }, writeVaultData: { vaultBytes = $0 })
            try store.saveCredential(AccountCredential(
                id: "s21-1f-rec",
                providerId: "codex",
                accountLabel: "test@example.invalid",
                authMethod: .authFile,
                credential: vaultFile.path,
                metadata: ["accountId": "workspace", "workspaceUserId": "user"]
            ))
            let engine = ProviderEngine(
                credentialStore: store,
                providersOverride: [env.provider],
                homeDirectory: env.home.path,
                snapshotStore: QuotaSnapshotStore.store(homeDirectory: env.home.path),
                now: { clock.get() }
            )
            let pollA = await engine.fetchAllResults(for: env.provider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            let pollB = await engine.fetchAllResults(for: env.provider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            let posts = StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count
            let gets = StubURLProtocol.requestedURLs.filter { $0 == usageURL }.count
            check(pollA.first?.ok == false
                  && pollA.first?.summary?.errorCode == "auth_persist_failed"
                  && pollB.first?.summary?.errorCode == "auth_persist_failed"
                  && posts == 1 && gets == 1,
                  "[§21 #1f-3 recovery refresh] recoverFromSourceAndRead must preserve auth_persist_failed instead of recovery_refresh_failed (pollA=\(pollA.first?.summary?.errorCode ?? "nil"), pollB=\(pollB.first?.summary?.errorCode ?? "nil"), posts=\(posts), gets=\(gets))")
        }
    }

    static func runDurableGuardAndRestartChecks(
        root: URL,
        now: Int,
        oauthTokenURL: String,
        usageURL: String
    ) async throws {
        let fm = FileManager.default
        let clock = ClockBox()

        func makeEnv(_ tag: String) throws -> (home: URL, codexDir: URL, authFile: URL, vaultDir: URL, provider: CodexProvider) {
            let home = root.appendingPathComponent("s21-p2-\(tag)-\(UUID().uuidString)")
            let codexDir = home.appendingPathComponent(".codex")
            let vaultDir = home.appendingPathComponent("vault")
            try fm.createDirectory(at: codexDir, withIntermediateDirectories: true)
            try fm.createDirectory(at: vaultDir, withIntermediateDirectories: true)
            let lockFile = codexDir.appendingPathComponent("auth.json.lock")
            try Data().write(to: lockFile)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: lockFile.path)
            var provider = CodexProvider(homeDirectory: home.path, timeoutSeconds: 3)
            provider.desktopIsRunning = { false }
            provider.externalCLIIsRunning = { false }
            return (home, codexDir, codexDir.appendingPathComponent("auth.json"), vaultDir, provider)
        }

        func runChildProbe(mode: String, homeDir: String, expectedCode: String, vaultPath: String = "") throws {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
            proc.arguments = ["--restart-child-probe", mode, homeDir, expectedCode, vaultPath]
            var env = ProcessInfo.processInfo.environment
            env.removeValue(forKey: "CODEX_AUTH_FILE")
            env.removeValue(forKey: "CODEX_AUTH_DIR")
            proc.environment = env
            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = errPipe
            try proc.run()
            proc.waitUntilExit()
            let outStr = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            let errStr = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            check(proc.terminationStatus == 0 && outStr.contains("CHILD_PASS:\(mode)"),
                  "[§21 #2b child \(mode)] real child-process restart probe failed (status=\(proc.terminationStatus), out=\(outStr), err=\(errStr))")
        }

        // §21 #2a + #2b (1): Native-only unpersisted 200 -> engine restart + cache projection + Account B isolation + REAL child-process restart.
        do {
            let env = try makeEnv("nat-200")
            defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: env.codexDir.path) }
            let rawRefresh = "RT-s21-2a-nat200-secret"
            let v0 = try auth(iat: now - 9 * 86400, refresh: rawRefresh, oldHeuristic: true)
            let rawAccess = try accessToken(fromAuthData: v0)
            try v0.write(to: env.authFile)
            try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: env.codexDir.path)

            let mintedJWT = try jwt(iat: now + 340)
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(oauthTokenURL, status: 200, body: #"{"access_token":"\#(mintedJWT)","refresh_token":"RT-s21-2a-nat200-v2","id_token":"\#(mintedJWT)"}"#)
            StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")

            let engine1 = ProviderEngine(
                credentialStore: AccountCredentialStore(readVaultData: { nil }, writeVaultData: { _ in }),
                providersOverride: [env.provider],
                homeDirectory: env.home.path,
                snapshotStore: QuotaSnapshotStore.store(homeDirectory: env.home.path),
                now: { clock.get() }
            )
            let poll1 = await engine1.fetchAllResults(for: env.provider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            check(poll1.first?.summary?.errorCode == "auth_persist_failed"
                  && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count == 1,
                  "[§21 #2a nat-200] engine1 must fail closed on unpersisted 200 mint")

            // §21 #2c hygiene: verify 0700 dir, 0600 guard file, zero raw tokens persisted.
            let guardURL = CodexRefreshGuardStore.guardFileURL(homeDirectory: env.home.path)
            let dirMode = ((try fm.attributesOfItem(atPath: guardURL.deletingLastPathComponent().path)[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o777
            let fileMode = ((try fm.attributesOfItem(atPath: guardURL.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o777
            let guardText = try String(contentsOf: guardURL, encoding: .utf8)
            check(dirMode == 0o700 && fileMode == 0o600
                  && !guardText.contains(rawRefresh) && !guardText.contains(rawAccess),
                  "[§21 #2c hygiene] guard file must be 0600 in 0700 dir with zero raw tokens (dir=\(String(dirMode, radix: 8)), file=\(String(fileMode, radix: 8)))")

            // Fresh engine2 after restart + cache purge must preserve guard with 0 new POST/GET.
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(oauthTokenURL, status: 400, body: #"{"error":{"code":"refresh_token_reused","message":"Reused"}}"#)
            StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
            let engine2 = ProviderEngine(
                credentialStore: AccountCredentialStore(readVaultData: { nil }, writeVaultData: { _ in }),
                providersOverride: [env.provider],
                homeDirectory: env.home.path,
                snapshotStore: QuotaSnapshotStore.store(homeDirectory: env.home.path),
                now: { clock.get() }
            )
            let cachedAfterRestart = await engine2.cachedSingle(id: "codex")
            check(cachedAfterRestart?.summary?.errorCode == "auth_persist_failed",
                  "[§21 #2a nat-200] non-cancelled persisted stop must project into cachedSingle after restart")
            await engine2.purgePersistedSnapshots(providerId: "codex", accountIds: ["workspace"], emails: ["test@example.invalid"])
            check(fm.fileExists(atPath: guardURL.path),
                  "[§21 #2c cache-purge] purgePersistedSnapshots must never delete codex-refresh-guard.json")
            let poll2 = await engine2.fetchAllResults(for: env.provider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            check(poll2.first?.summary?.errorCode == "auth_persist_failed"
                  && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count == 0
                  && StubURLProtocol.requestedURLs.filter { $0 == usageURL }.count == 0,
                  "[§21 #2a/#2c nat-200] fresh engine after restart + cache purge must make 0 POST / 0 GET")

            // Account B on fresh engine2 must NOT be affected by Account A's persisted guard.
            let acctBHome = env.home
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: env.codexDir.path)
            let acctBData = try auth(iat: now + 345, refresh: "RT-s21-2a-acctB", oldHeuristic: false, account: "workspace-B")
            try acctBData.write(to: env.authFile)
            let pollB = await engine2.fetchAllResults(for: env.provider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            check(pollB.first?.ok == true
                  && pollB.first?.resultAccountId?.lowercased() == "workspace-b"
                  && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count == 0
                  && StubURLProtocol.requestedURLs.filter { $0 == usageURL }.count == 1,
                  "[§21 #2a acct-B] Account B must not inherit Account A's persisted guard across restart")

            // Restore Account A's burned auth file & 0o500 dir, then spawn a REAL child OS process!
            try v0.write(to: env.authFile)
            try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: env.codexDir.path)
            try runChildProbe(mode: "native", homeDir: acctBHome.path, expectedCode: "auth_persist_failed")
        }

        // §21 #2a + #2b (2): Distinct vault + 429 unpersisted mint -> metadata-only edit -> REAL child-process restart!
        do {
            let env = try makeEnv("vault-429")
            defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: env.codexDir.path) }
            let vaultFile = env.vaultDir.appendingPathComponent("vault.json")
            let v0 = try auth(iat: now - 9 * 86400 - 300, refresh: "RT-s21-2b-v429-v0", oldHeuristic: true)
            let v1 = try auth(iat: now - 9 * 86400, refresh: "RT-s21-2b-v429-v1", oldHeuristic: true)
            try v0.write(to: vaultFile)
            try v1.write(to: env.authFile)
            try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: env.codexDir.path)

            let mintedJWT = try jwt(iat: now + 350)
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(oauthTokenURL, status: 200, body: #"{"access_token":"\#(mintedJWT)","refresh_token":"RT-s21-2b-v429-v2","id_token":"\#(mintedJWT)"}"#)
            StubURLProtocol.respond(usageURL, status: 429, body: #"{"error":"rate_limited"}"#)

            var vaultBytes: Data?
            let store = AccountCredentialStore(readVaultData: { vaultBytes }, writeVaultData: { vaultBytes = $0 })
            try store.saveCredential(AccountCredential(
                id: "s21-2b-vault",
                providerId: "codex",
                accountLabel: "test@example.invalid",
                authMethod: .authFile,
                credential: vaultFile.path,
                metadata: ["accountId": "workspace", "workspaceUserId": "user"]
            ))
            let engine1 = ProviderEngine(
                credentialStore: store,
                providersOverride: [env.provider],
                homeDirectory: env.home.path,
                snapshotStore: QuotaSnapshotStore.store(homeDirectory: env.home.path),
                now: { clock.get() }
            )
            let poll1 = await engine1.fetchAllResults(for: env.provider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            check(poll1.first?.summary?.errorCode == "rate_limited",
                  "[§21 #2b vault-429] initial unpersisted mint 429 must return rate_limited")

            // Metadata-only edit on distinct vault before spawning fresh OS child process.
            try withMetadataOnlyEdit(v0, note: "s21-2b-child-meta").write(to: vaultFile)
            try runChildProbe(mode: "vault", homeDir: env.home.path, expectedCode: "rate_limited", vaultPath: vaultFile.path)
        }

        // §21 #2a + #2b (3): Cancelled native unpersisted mint -> cache suppression preserved across restart ->
        // byte-copy vault import in REAL child OS process makes 0 POST/0 GET and recovers on V_new.
        do {
            let env = try makeEnv("nat-cancel-import")
            defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: env.codexDir.path) }
            let v0 = try auth(iat: now - 9 * 86400, refresh: "RT-s21-2b-imp-v0", oldHeuristic: true)
            try v0.write(to: env.authFile)
            try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: env.codexDir.path)

            let mintedJWT = try jwt(iat: now + 355)
            let (postStream, postCont) = AsyncStream<Void>.makeStream()
            let releasePost = DispatchSemaphore(value: 0)
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(oauthTokenURL) { _ in
                postCont.yield(())
                postCont.finish()
                _ = releasePost.wait(timeout: .now() + 5)
                return (200, #"{"access_token":"\#(mintedJWT)","refresh_token":"RT-s21-2b-imp-v1","id_token":"\#(mintedJWT)"}"#)
            }
            StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")

            let engine1 = ProviderEngine(
                credentialStore: AccountCredentialStore(readVaultData: { nil }, writeVaultData: { _ in }),
                providersOverride: [env.provider],
                homeDirectory: env.home.path,
                snapshotStore: QuotaSnapshotStore.store(homeDirectory: env.home.path),
                now: { clock.get() }
            )
            let cancelTask = Task {
                await engine1.fetchAllResults(for: env.provider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            }
            var iter = postStream.makeAsyncIterator()
            let reached = await iter.next() != nil
            check(reached, "[§21 #2b cancel-import] must reach held POST")
            cancelTask.cancel()
            _ = await cancelTask.value
            releasePost.signal()
            // Wait for shielded transaction + onFinish to settle on disk before checking fresh engine.
            try await Task.sleep(for: .milliseconds(150))

            let engine2 = ProviderEngine(
                credentialStore: AccountCredentialStore(readVaultData: { nil }, writeVaultData: { _ in }),
                providersOverride: [env.provider],
                homeDirectory: env.home.path,
                snapshotStore: QuotaSnapshotStore.store(homeDirectory: env.home.path),
                now: { clock.get() }
            )
            let cachedAfterRestart = await engine2.cachedSingle(id: "codex")
            check(cachedAfterRestart?.summary?.errorCode == "unavailable",
                  "[§21 #2b cancel-import] cancelled safety guard must stay suppressed in read-only cache after restart")

            let importedCopy = env.vaultDir.appendingPathComponent("imported-copy.json")
            try v0.write(to: importedCopy)
            try runChildProbe(mode: "import", homeDir: env.home.path, expectedCode: "auth_persist_failed", vaultPath: importedCopy.path)
        }

        // §21 #2c (Corrupted guard JSON, unsupported schemaVersion, symlinked guard, and unwritable 0o500 guard dir -> 0 POST, 0 GET).
        do {
            let env = try makeEnv("corrupt-and-unwritable")
            let guardURL = CodexRefreshGuardStore.guardFileURL(homeDirectory: env.home.path)
            let supportDir = guardURL.deletingLastPathComponent()
            defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: supportDir.path) }
            try fm.createDirectory(at: supportDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try auth(iat: now - 9 * 86400, refresh: "RT-s21-2c-v0", oldHeuristic: true).write(to: env.authFile)

            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(oauthTokenURL, status: 200, body: #"{"access_token":"\#(try jwt(iat: now + 360))","refresh_token":"RT-s21-2c-v1"}"#)
            StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")

            let engine = ProviderEngine(
                credentialStore: AccountCredentialStore(readVaultData: { nil }, writeVaultData: { _ in }),
                providersOverride: [env.provider],
                homeDirectory: env.home.path,
                snapshotStore: QuotaSnapshotStore.store(homeDirectory: env.home.path),
                now: { clock.get() }
            )

            // 1. Corrupt JSON
            try Data("{not-valid-json".utf8).write(to: guardURL)
            let rCorrupt = await engine.fetchAllResults(for: env.provider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            check(rCorrupt.first?.summary?.errorCode == "auth_persist_failed" && StubURLProtocol.requests.isEmpty,
                  "[§21 #2c corrupt JSON] corrupted guard file must fail closed with 0 POST / 0 GET")

            // 2. Unsupported schemaVersion
            try Data(#"{"schemaVersion":99,"entriesByIdentity":{}}"#.utf8).write(to: guardURL)
            let rSchema = await engine.fetchAllResults(for: env.provider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            check(rSchema.first?.summary?.errorCode == "auth_persist_failed" && StubURLProtocol.requests.isEmpty,
                  "[§21 #2c schema] unsupported guard schemaVersion must fail closed with 0 POST / 0 GET")

            // 3. Symlinked guard file
            let decoy = env.home.appendingPathComponent("decoy-guard.json")
            try Data(#"{"schemaVersion":1,"entriesByIdentity":{}}"#.utf8).write(to: decoy)
            try fm.removeItem(at: guardURL)
            try fm.createSymbolicLink(at: guardURL, withDestinationURL: decoy)
            let rSymlink = await engine.fetchAllResults(for: env.provider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            check(rSymlink.first?.summary?.errorCode == "auth_persist_failed" && StubURLProtocol.requests.isEmpty,
                  "[§21 #2c symlink] symlinked guard file must fail closed with 0 POST / 0 GET")
            try fm.removeItem(at: guardURL)

            // 4. Unwritable 0o500 guard dir -> fails closed BEFORE POST (0 POST, 0 GET), recovers once restored to 0o700.
            try? fm.removeItem(atPath: guardURL.path + ".lock")
            try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: supportDir.path)
            let rUnwritable = await engine.fetchAllResults(for: env.provider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            check(rUnwritable.first?.summary?.errorCode == "auth_persist_failed" && StubURLProtocol.requests.isEmpty,
                  "[§21 #2c unwritable] unwritable guard directory must fail closed BEFORE POST with 0 POST / 0 GET")

            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: supportDir.path)
            let rRecovered = await engine.fetchAllResults(for: env.provider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            check(rRecovered.first?.ok == true
                  && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count == 1
                  && StubURLProtocol.requestedURLs.filter { $0 == usageURL }.count == 1,
                  "[§21 #2c unwritable] restoring guard directory permissions must allow clean refresh")
        }
    }

    static func runSection23HardeningChecks(
        root: URL,
        now: Int,
        oauthTokenURL: String,
        usageURL: String
    ) async throws {
        let fm = FileManager.default
        let clock = ClockBox()
        let identityKeyA = CodexAccountIdentity(accountId: "workspace", userId: "user").nativeKey!
        let resetURL = CodexProvider.resetCreditsURL.absoluteString
        let resetConsumeURL = CodexProvider.resetCreditsURL.appendingPathComponent("consume").absoluteString
        let resetListBody = #"{"available_count":1,"credits":[{"id":"card-1","reset_type":"codex_rate_limits","status":"available","granted_at":"2026-01-01T00:00:00Z","expires_at":"2099-01-01T00:00:00Z"}]}"#
        let resetConsumeBody = #"{"code":"reset","windows_reset":2}"#

        func makeEnv(_ tag: String) throws -> (home: URL, codexDir: URL, authFile: URL, vaultDir: URL, provider: CodexProvider) {
            let home = root.appendingPathComponent("s23-\(tag)-\(UUID().uuidString)")
            let codexDir = home.appendingPathComponent(".codex")
            let vaultDir = home.appendingPathComponent("vault")
            try fm.createDirectory(at: codexDir, withIntermediateDirectories: true)
            try fm.createDirectory(at: vaultDir, withIntermediateDirectories: true)
            let lockFile = codexDir.appendingPathComponent("auth.json.lock")
            try Data().write(to: lockFile)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: lockFile.path)
            var provider = CodexProvider(homeDirectory: home.path, timeoutSeconds: 3)
            provider.desktopIsRunning = { false }
            provider.externalCLIIsRunning = { false }
            return (home, codexDir, codexDir.appendingPathComponent("auth.json"), vaultDir, provider)
        }

        func runChildProbe(mode: String, homeDir: String, expectedCode: String, vaultPath: String = "") throws {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
            proc.arguments = ["--restart-child-probe", mode, homeDir, expectedCode, vaultPath]
            var env = ProcessInfo.processInfo.environment
            env.removeValue(forKey: "CODEX_AUTH_FILE")
            env.removeValue(forKey: "CODEX_AUTH_DIR")
            proc.environment = env
            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = errPipe
            try proc.run()
            proc.waitUntilExit()
            let outStr = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            let errStr = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            check(proc.terminationStatus == 0 && outStr.contains("CHILD_PASS:\(mode)"),
                  "[§23 child \(mode)] child-process restart probe failed (status=\(proc.terminationStatus), out=\(outStr), err=\(errStr))")
        }

        // §23 #1 + §25 #1: HTTP 429 and 500/502/503 after OAuth POST must keep WAL guard active (fail closed) across
        // same engine, engine restart, and real OS child-process restart for both native and vault.
        for status in [429, 500, 502, 503] {
            for isVault in [false, true] {
                let env = try makeEnv("p1-\(status)-\(isVault ? "vault" : "native")")
                let rawRefresh = "RT-s23-amb-\(status)-\(isVault)-secret"
                let v0 = try auth(iat: now - 9 * 86400, refresh: rawRefresh, oldHeuristic: true)
                let rawAccess = try accessToken(fromAuthData: v0)
                let vaultFile = env.vaultDir.appendingPathComponent("vault.json")
                try v0.write(to: env.authFile)
                if isVault { try v0.write(to: vaultFile) }

                let postHits = CounterBox()
                StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
                StubURLProtocol.respond(oauthTokenURL) { _ in
                    if postHits.next() == 1 {
                        // Even if a 429/5xx payload mentions "rotation", ambiguous post-dispatch responses must NEVER roll back WAL.
                        if status == 429 {
                            return (429, #"{"error":"rate_limit_exceeded","error_description":"rate limited after dispatch"}"#)
                        }
                        return (status, #"{"error":"server_error","error_description":"rotation commit failed"}"#)
                    }
                    return (400, #"{"error":{"code":"refresh_token_reused","message":"Reused"}}"#)
                }
                StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")

                var vaultBytes: Data?
                let store = AccountCredentialStore(readVaultData: { vaultBytes }, writeVaultData: { vaultBytes = $0 })
                if isVault {
                    try store.saveCredential(AccountCredential(
                        id: "s23-amb-\(status)",
                        providerId: "codex",
                        accountLabel: "test@example.invalid",
                        authMethod: .authFile,
                        credential: vaultFile.path,
                        metadata: ["accountId": "workspace", "workspaceUserId": "user"]
                    ))
                }
                let engine1 = ProviderEngine(
                    credentialStore: store,
                    providersOverride: [env.provider],
                    homeDirectory: env.home.path,
                    snapshotStore: QuotaSnapshotStore.store(homeDirectory: env.home.path),
                    now: { clock.get() }
                )
                let pollA = await engine1.fetchAllResults(for: env.provider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
                let pollB = await engine1.fetchAllResults(for: env.provider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
                let engine2 = ProviderEngine(
                    credentialStore: store,
                    providersOverride: [env.provider],
                    homeDirectory: env.home.path,
                    snapshotStore: QuotaSnapshotStore.store(homeDirectory: env.home.path),
                    now: { clock.get() }
                )
                let pollC = await engine2.fetchAllResults(for: env.provider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
                let posts = StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count
                let gets = StubURLProtocol.requestedURLs.filter { $0 == usageURL }.count
                let guardURL = CodexRefreshGuardStore.guardFileURL(homeDirectory: env.home.path)
                let guardText = (try? String(contentsOf: guardURL, encoding: .utf8)) ?? ""
                check(pollA.first?.summary?.errorCode == "auth_persist_failed"
                      && pollB.first?.summary?.errorCode == "auth_persist_failed"
                      && pollC.first?.summary?.errorCode == "auth_persist_failed"
                      && posts == 1 && gets == 0
                      && !guardText.contains(rawRefresh) && !guardText.contains(rawAccess),
                      "[§25 #1 HTTP \(status) \(isVault ? "vault" : "native")] 429/5xx must fail closed with 1 POST, 0 GET, 0 raw tokens (A=\(pollA.first?.summary?.errorCode ?? "nil"), B=\(pollB.first?.summary?.errorCode ?? "nil"), C=\(pollC.first?.summary?.errorCode ?? "nil"), posts=\(posts), gets=\(gets))")

                // Real OS child-process restart probe for HTTP 429 & 500 native & vault (verifies 0 POST/0 GET + V_new recovery).
                if status == 429 || status == 500 {
                    try runChildProbe(
                        mode: isVault ? "vault" : "native",
                        homeDir: env.home.path,
                        expectedCode: "auth_persist_failed",
                        vaultPath: isVault ? vaultFile.path : ""
                    )
                    // Confirm Account B isolation after 429/500 guard.
                    let acctBData = try auth(iat: now + 400, refresh: "RT-s25-\(status)-acctB-\(isVault)", oldHeuristic: false, account: "workspace-B")
                    try acctBData.write(to: env.authFile)
                    let acctBEngine = ProviderEngine(
                        credentialStore: AccountCredentialStore(readVaultData: { nil }, writeVaultData: { _ in }),
                        providersOverride: [env.provider],
                        homeDirectory: env.home.path,
                        snapshotStore: QuotaSnapshotStore.store(homeDirectory: env.home.path),
                        now: { clock.get() }
                    )
                    let resB = await acctBEngine.fetchAllResults(for: env.provider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
                    check(resB.first?.ok == true && resB.first?.resultAccountId?.lowercased() == "workspace-b",
                          "[§25 #1 HTTP \(status) \(isVault ? "vault" : "native")] Account B must stay unaffected")
                } else {
                    let vNew = try auth(iat: now - 9 * 86400 - 120, refresh: "RT-s23-5xx-\(status)-\(isVault)-vnew", oldHeuristic: false)
                    let vNewToken = try accessToken(fromAuthData: vNew)
                    try vNew.write(to: isVault ? vaultFile : env.authFile)
                    let pollRec = await engine2.fetchAllResults(for: env.provider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
                    let recGets = StubURLProtocol.requests.filter { $0.url == usageURL }
                    check(pollRec.first?.ok == true
                          && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count == 1
                          && recGets.count == 1
                          && recGets.last?.headers["Authorization"] == "Bearer \(vNewToken)",
                          "[§23 #1 HTTP \(status) \(isVault ? "vault" : "native")] V_new must recover cleanly after 5xx stop")
                }
            }
        }

        // §25 #1 Controls: definite 400 invalid_grant rolls back unpersistedStop while preserving refresh_token_invalid.
        do {
            let env = try makeEnv("p1-ctrl-400")
            try auth(iat: now - 9 * 86400, refresh: "RT-s23-400-v0", oldHeuristic: true).write(to: env.authFile)
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(oauthTokenURL, status: 400, body: #"{"error":"invalid_grant"}"#)
            StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
            let engine = ProviderEngine(
                credentialStore: AccountCredentialStore(readVaultData: { nil }, writeVaultData: { _ in }),
                providersOverride: [env.provider],
                homeDirectory: env.home.path,
                snapshotStore: QuotaSnapshotStore.store(homeDirectory: env.home.path),
                now: { clock.get() }
            )
            let p1 = await engine.fetchAllResults(for: env.provider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            check(p1.first?.summary?.errorCode == "refresh_token_invalid"
                  && (!fm.fileExists(atPath: CodexRefreshGuardStore.guardFileURL(homeDirectory: env.home.path).path) || {
                      if case .loaded(let d) = CodexRefreshGuardStore.load(homeDirectory: env.home.path) {
                          return d.entriesByIdentity[identityKeyA]?.unpersistedStop == nil
                      }
                      return true
                  }()),
                  "[§23 #1 ctrl 400] definite 400 invalid_grant must preserve refresh_token_invalid and roll back unpersistedStop")
        }

        // §23 #2: Direct CodexResetCreditsOperations.list and .consume must enforce durable guard,
        // corruption fail-closed, burned chains, and in-flight refresh serialization even when Desktop/CLI
        // is running and access token is unexpired or expired.
        do {
            let env = try makeEnv("p2-reset-guards")
            let identityA = CodexAccountIdentity(accountId: "workspace", userId: "user")
            let identityB = CodexAccountIdentity(accountId: "workspace-b", userId: "user")
            let authA = env.authFile
            let authB = env.vaultDir.appendingPathComponent("acct-b.json")
            let vUnexpired = try auth(iat: now - 600, refresh: "RT-s23-reset-unexp", oldHeuristic: false)
            let vExpired = try auth(iat: now - 9 * 86400, refresh: "RT-s23-reset-exp", oldHeuristic: true)
            let vAcctB = try auth(iat: now - 300, refresh: "RT-s23-reset-acctB", oldHeuristic: false, account: "workspace-B")
            try vUnexpired.write(to: authA)
            try vAcctB.write(to: authB)
            let credA = AccountCredential(
                id: "s23-reset-A",
                providerId: "codex",
                accountLabel: "test@example.invalid",
                authMethod: .authFile,
                credential: authA.path,
                metadata: ["accountId": "workspace", "workspaceUserId": "user"]
            )
            let credB = AccountCredential(
                id: "s23-reset-B",
                providerId: "codex",
                accountLabel: "test@example.invalid",
                authMethod: .authFile,
                credential: authB.path,
                metadata: ["accountId": "workspace-b", "workspaceUserId": "user"]
            )

            // 2a: Control — no guard -> list & consume succeed with Desktop running.
            var desktopProvider = CodexProvider(homeDirectory: env.home.path, timeoutSeconds: 3)
            desktopProvider.desktopIsRunning = { true }
            desktopProvider.externalCLIIsRunning = { false }
            let opsDesktop = CodexResetCreditsOperations(
                journalURL: env.home.appendingPathComponent("reset-journal-1.json"),
                provider: desktopProvider
            )
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(resetURL, status: 200, body: resetListBody)
            StubURLProtocol.respond(resetConsumeURL, status: 200, body: resetConsumeBody)
            let listNoGuard = try await opsDesktop.list(credential: credA, identity: identityA)
            let consumeNoGuard = try await opsDesktop.consume(credential: credA, identity: identityA, creditID: "card-1")
            check(listNoGuard.availableCount == 1 && consumeNoGuard.code == .reset
                  && StubURLProtocol.requestedURLs.filter { $0 == resetURL }.count == 2
                  && StubURLProtocol.requestedURLs.filter { $0 == resetConsumeURL }.count == 1,
                  "[§23 #2 ctrl no-guard] list & consume must succeed cleanly when no guard exists")

            // 2b: Active unresolved unpersistedStop + Desktop running + unexpired access token -> 0 GET, 0 POST!
            let fpUnexp = CodexCredentialPolicy.credentialTokenFingerprint(data: vUnexpired)!
            let chainUnexp = CodexRefreshGuardStore.BurnedChainRecord(
                refreshTokenDigest: CodexCredentialPolicy.tokenDigest("RT-s23-reset-unexp"),
                accessTokenDigest: CodexCredentialPolicy.tokenDigest(try accessToken(fromAuthData: vUnexpired))
            )
            _ = try CodexRefreshGuardStore.recordInFlightDispatch(
                homeDirectory: env.home.path,
                identityKey: identityKeyA,
                chain: chainUnexp,
                consumedPath: authA.path,
                consumedTokenFingerprint: fpUnexp,
                credentialTokenFingerprints: [fpUnexp]
            )
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(resetURL, status: 200, body: resetListBody)
            StubURLProtocol.respond(resetConsumeURL, status: 200, body: resetConsumeBody)
            var listErrA: String?
            do { _ = try await opsDesktop.list(credential: credA, identity: identityA) } catch let e as ProviderError { listErrA = e.code }
            var consumeErrA: String?
            do { _ = try await opsDesktop.consume(credential: credA, identity: identityA, creditID: "card-1") } catch let e as ProviderError { consumeErrA = e.code }
            check(listErrA == "auth_persist_failed" && consumeErrA == "auth_persist_failed"
                  && StubURLProtocol.requests.isEmpty,
                  "[§23 #2 desktop unexpired guard] unresolved guard with Desktop running must block list & consume with 0 GET/0 POST (list=\(listErrA ?? "ok"), consume=\(consumeErrA ?? "ok"), reqs=\(StubURLProtocol.requests.count))")

            // 2c: Different identity (Account B) remains unaffected while Account A is guarded!
            let listB = try await opsDesktop.list(credential: credB, identity: identityB)
            let consumeB = try await opsDesktop.consume(credential: credB, identity: identityB, creditID: "card-1")
            check(listB.availableCount == 1 && consumeB.code == .reset
                  && StubURLProtocol.requestedURLs.filter { $0 == resetConsumeURL }.count == 1,
                  "[§23 #2 acct-B] Account B reset list & consume must stay unaffected while Account A is guarded")

            // 2d: Active unresolved unpersistedStop + external CLI running + EXPIRED access token -> 0 GET, 0 POST!
            try vExpired.write(to: authA)
            let fpExp = CodexCredentialPolicy.credentialTokenFingerprint(data: vExpired)!
            let chainExp = CodexRefreshGuardStore.BurnedChainRecord(
                refreshTokenDigest: CodexCredentialPolicy.tokenDigest("RT-s23-reset-exp"),
                accessTokenDigest: CodexCredentialPolicy.tokenDigest(try accessToken(fromAuthData: vExpired))
            )
            _ = try CodexRefreshGuardStore.recordInFlightDispatch(
                homeDirectory: env.home.path,
                identityKey: identityKeyA,
                chain: chainExp,
                consumedPath: authA.path,
                consumedTokenFingerprint: fpExp,
                credentialTokenFingerprints: [fpExp]
            )
            var cliProvider = CodexProvider(homeDirectory: env.home.path, timeoutSeconds: 3)
            cliProvider.desktopIsRunning = { false }
            cliProvider.externalCLIIsRunning = { true }
            let opsCLI = CodexResetCreditsOperations(
                journalURL: env.home.appendingPathComponent("reset-journal-2.json"),
                provider: cliProvider
            )
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(resetURL, status: 200, body: resetListBody)
            StubURLProtocol.respond(resetConsumeURL, status: 200, body: resetConsumeBody)
            var cliListErr: String?
            do { _ = try await opsCLI.list(credential: credA, identity: identityA) } catch let e as ProviderError { cliListErr = e.code }
            var cliConsumeErr: String?
            do { _ = try await opsCLI.consume(credential: credA, identity: identityA, creditID: "card-1") } catch let e as ProviderError { cliConsumeErr = e.code }
            check(cliListErr == "auth_persist_failed" && cliConsumeErr == "auth_persist_failed"
                  && StubURLProtocol.requests.isEmpty,
                  "[§23 #2 cli expired guard] unresolved guard with CLI running must block list & consume with 0 GET/0 POST")

            // 2e: Completed rotation (unpersistedStop == nil, burnedChains retains chainExp) + Desktop running -> 0 GET, 0 POST!
            CodexRefreshGuardStore.completePersistedRefresh(
                homeDirectory: env.home.path,
                identityKey: identityKeyA,
                chain: chainExp,
                didRotateRefreshToken: true,
                wasPreviouslyBurned: false,
                consumedTokenFingerprint: fpExp
            )
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(resetURL, status: 200, body: resetListBody)
            StubURLProtocol.respond(resetConsumeURL, status: 200, body: resetConsumeBody)
            var burnedListErr: String?
            do { _ = try await opsDesktop.list(credential: credA, identity: identityA) } catch let e as ProviderError { burnedListErr = e.code }
            var burnedConsumeErr: String?
            do { _ = try await opsDesktop.consume(credential: credA, identity: identityA, creditID: "card-1") } catch let e as ProviderError { burnedConsumeErr = e.code }
            check(burnedListErr == "refresh_token_reused" && burnedConsumeErr == "refresh_token_reused"
                  && StubURLProtocol.requests.isEmpty,
                  "[§23 #2 burned chain] burned access/refresh chain with Desktop running must block list & consume with 0 GET/0 POST (list=\(burnedListErr ?? "ok"), consume=\(burnedConsumeErr ?? "ok"))")

            // 2f: Genuine new credential V_new recovers list & consume cleanly!
            let vNewReset = try auth(iat: now + 420, refresh: "RT-s23-reset-vnew", oldHeuristic: false)
            let vNewResetToken = try accessToken(fromAuthData: vNewReset)
            try vNewReset.write(to: authA)
            let listRec = try await opsDesktop.list(credential: credA, identity: identityA)
            let consumeRec = try await opsDesktop.consume(credential: credA, identity: identityA, creditID: "card-1")
            check(listRec.availableCount == 1 && consumeRec.code == .reset
                  && StubURLProtocol.requests.last?.headers["Authorization"] == "Bearer \(vNewResetToken)",
                  "[§23 #2 V_new recovery] genuine new credential must allow list & consume")

            // 2g: Corrupted guard (bad JSON, unsupported schema, symlink) + Desktop running + unexpired token -> 0 GET, 0 POST!
            let guardURL = CodexRefreshGuardStore.guardFileURL(homeDirectory: env.home.path)
            for corruptKind in ["json", "schema", "symlink"] {
                if corruptKind == "json" {
                    try Data("{broken".utf8).write(to: guardURL)
                } else if corruptKind == "schema" {
                    try Data(#"{"schemaVersion":99,"entriesByIdentity":{}}"#.utf8).write(to: guardURL)
                } else {
                    let decoy = env.home.appendingPathComponent("reset-decoy.json")
                    try Data(#"{"schemaVersion":1,"entriesByIdentity":{}}"#.utf8).write(to: decoy)
                    try? fm.removeItem(at: guardURL)
                    try fm.createSymbolicLink(at: guardURL, withDestinationURL: decoy)
                }
                StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
                StubURLProtocol.respond(resetURL, status: 200, body: resetListBody)
                StubURLProtocol.respond(resetConsumeURL, status: 200, body: resetConsumeBody)
                var cListErr: String?
                do { _ = try await opsDesktop.list(credential: credA, identity: identityA) } catch let e as ProviderError { cListErr = e.code }
                var cConsumeErr: String?
                do { _ = try await opsDesktop.consume(credential: credA, identity: identityA, creditID: "card-1") } catch let e as ProviderError { cConsumeErr = e.code }
                check(cListErr == "auth_persist_failed" && cConsumeErr == "auth_persist_failed"
                      && StubURLProtocol.requests.isEmpty,
                      "[§23 #2 corrupt \(corruptKind)] corrupted guard must fail closed on reset list & consume with 0 GET/0 POST")
            }
            try? fm.removeItem(at: guardURL)

            // 2h: Mid-consume guard corruption (guard corrupts after list GET, before POST /consume) -> 0 POST /consume & 0 journal file!
            let midJournal = env.home.appendingPathComponent("reset-journal-mid.json")
            let opsMid = CodexResetCreditsOperations(journalURL: midJournal, provider: desktopProvider)
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(resetURL) { _ in
                try? Data("{mid-consume-corrupt".utf8).write(to: guardURL)
                return (200, resetListBody)
            }
            StubURLProtocol.respond(resetConsumeURL, status: 200, body: resetConsumeBody)
            var midErr: String?
            do { _ = try await opsMid.consume(credential: credA, identity: identityA, creditID: "card-1") } catch let e as ProviderError { midErr = e.code }
            check(midErr == "auth_persist_failed"
                  && StubURLProtocol.requestedURLs.filter { $0 == resetConsumeURL }.count == 0
                  && !fm.fileExists(atPath: midJournal.path),
                  "[§23 #2 mid-consume corrupt] guard corrupting between list and consume must abort before journal & POST /consume")
            try? fm.removeItem(at: guardURL)

            // 2i: Control — concurrent in-flight OAuth refresh (provisional WAL written while POST is held):
            // Reset list() + consume() must serialize behind the refresh, reload persisted V1, and succeed!
            let vStaleConc = try auth(iat: now - 9 * 86400, refresh: "RT-s23-conc-v0", oldHeuristic: true)
            try vStaleConc.write(to: authA)
            let rotatedConcJWT = try jwt(iat: now + 430)
            let rotatedConcBody = #"{"access_token":"\#(rotatedConcJWT)","refresh_token":"RT-s23-conc-v1","id_token":"\#(rotatedConcJWT)"}"#
            let (concPostStream, concPostCont) = AsyncStream<Void>.makeStream()
            let concReleasePost = DispatchSemaphore(value: 0)
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(oauthTokenURL) { _ in
                concPostCont.yield(())
                concPostCont.finish()
                _ = concReleasePost.wait(timeout: .now() + 5)
                return (200, rotatedConcBody)
            }
            StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
            StubURLProtocol.respond(resetURL, status: 200, body: resetListBody)
            StubURLProtocol.respond(resetConsumeURL, status: 200, body: resetConsumeBody)
            let refreshTask = Task { () -> Result<ProviderUsage, Error> in
                defer { concPostCont.finish() }
                do {
                    return .success(try await env.provider.fetchUsage(with: credA))
                } catch {
                    return .failure(error)
                }
            }
            var concIter = concPostStream.makeAsyncIterator()
            let concReached = await concIter.next() != nil
            if !concReached {
                let res = await refreshTask.value
                preconditionFailure("[§23 #2 concurrent refresh] OAuth refresh did not reach held POST: \(res)")
            }
            let resetDuringRefresh = Task {
                try await opsDesktop.consume(credential: credA, identity: identityA, creditID: "card-1")
            }
            try await Task.sleep(for: .milliseconds(100))
            // While POST is held, reset must be serialized (0 reset GETs yet).
            check(StubURLProtocol.requestedURLs.filter { $0 == resetURL }.isEmpty,
                  "[§23 #2 concurrent refresh] reset must wait on refresh serializer instead of firing during provisional WAL")
            concReleasePost.signal()
            _ = try await refreshTask.value.get()
            let concOutcome = try await resetDuringRefresh.value
            let consumeAuthHeader = StubURLProtocol.requests.last(where: { $0.url == resetConsumeURL })?.headers["Authorization"]
            check(concOutcome.code == .reset
                  && consumeAuthHeader == "Bearer \(rotatedConcJWT)"
                  && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count == 1,
                  "[§23 #2 concurrent refresh] reset serialized behind live refresh must reload V1 and succeed cleanly")
        }

        // §23 #3 + §25 #2: Exact 128-bit archive up to 64+1024=1088 chains (0/1000 false positives),
        // bounded file size, real production saturation & deterministic Bloom-FP recovery via
        // `fetchUsageForReconnect` / read-only live GET (NO test-only resetIdentity), and old native/vault/.bak
        // copies remain permanently blocked (0 OAuth POST / 0 old GET) across real OS child-process restarts.
        do {
            let env = try makeEnv("p3-guard-cap")
            let oldestRawRefresh = "RT-s23-cap-0-secret"
            let oldestAuth = try auth(iat: now - 9 * 86400, refresh: oldestRawRefresh, oldHeuristic: true)
            let oldestRawAccess = try accessToken(fromAuthData: oldestAuth)
            let oldestFP = CodexCredentialPolicy.credentialTokenFingerprint(data: oldestAuth)!
            let totalPhase1 = CodexRefreshGuardStore.maxBurnedChainsPerIdentity + 6 // 70 chains (> 64)

            for i in 0..<totalPhase1 {
                let chain: CodexRefreshGuardStore.BurnedChainRecord
                let fp: String
                if i == 0 {
                    chain = CodexRefreshGuardStore.BurnedChainRecord(
                        refreshTokenDigest: CodexCredentialPolicy.tokenDigest(oldestRawRefresh),
                        accessTokenDigest: CodexCredentialPolicy.tokenDigest(oldestRawAccess),
                        accessTokenIssuedAt: Double(now - 9 * 86400)
                    )
                    fp = oldestFP
                } else {
                    chain = CodexRefreshGuardStore.BurnedChainRecord(
                        refreshTokenDigest: CodexCredentialPolicy.tokenDigest("RT-s23-cap-\(i)"),
                        accessTokenDigest: CodexCredentialPolicy.tokenDigest("AT-s23-cap-\(i)"),
                        accessTokenIssuedAt: Double(now - 9 * 86400 + i)
                    )
                    fp = "fp-s23-cap-\(i)"
                }
                let prev = try CodexRefreshGuardStore.recordInFlightDispatch(
                    homeDirectory: env.home.path,
                    identityKey: identityKeyA,
                    chain: chain,
                    consumedPath: env.authFile.path,
                    consumedTokenFingerprint: fp,
                    credentialTokenFingerprints: [fp]
                )
                CodexRefreshGuardStore.completePersistedRefresh(
                    homeDirectory: env.home.path,
                    identityKey: identityKeyA,
                    chain: chain,
                    didRotateRefreshToken: true,
                    wasPreviouslyBurned: prev.wasPreviouslyBurned,
                    consumedTokenFingerprint: fp
                )
            }

            let guardURL = CodexRefreshGuardStore.guardFileURL(homeDirectory: env.home.path)
            let guardData = try Data(contentsOf: guardURL)
            let guardText = String(decoding: guardData, as: UTF8.self)
            guard case .loaded(let capDoc) = CodexRefreshGuardStore.load(homeDirectory: env.home.path),
                  let capEntry = capDoc.entriesByIdentity[identityKeyA] else {
                preconditionFailure("[§23 #3] failed to load guard after 70 chains")
            }
            check(capEntry.burnedChains.count == CodexRefreshGuardStore.maxBurnedChainsPerIdentity
                  && capEntry.exactArchivedCount == 6
                  && capEntry.overflowFilter == nil
                  && !capEntry.isCapacityExceeded
                  && guardData.count < 16_384
                  && !guardText.contains(oldestRawRefresh) && !guardText.contains(oldestRawAccess),
                  "[§23 #3 cap-70] guard must stay bounded (<16KB), retain 64 recent + 6 exact archived (0% FP), 0 raw tokens (bytes=\(guardData.count))")

            // 3a: Real OS child-process restart — oldest chain restored to native ~/.codex/auth.json -> 0 POST, 0 GET, V_new recovers!
            try oldestAuth.write(to: env.authFile)
            try runChildProbe(mode: "cap-native", homeDir: env.home.path, expectedCode: "refresh_token_reused")

            // 3b: Real OS child-process restart — oldest chain restored to vault copy -> 0 POST, 0 GET, V_new recovers!
            let capVault = env.vaultDir.appendingPathComponent("cap-vault.json")
            try oldestAuth.write(to: env.authFile)
            try oldestAuth.write(to: capVault)
            try runChildProbe(mode: "cap-vault", homeDir: env.home.path, expectedCode: "refresh_token_reused", vaultPath: capVault.path)

            // 3c: Real OS child-process restart — oldest chain restored to ~/.codex/auth.json.bak during 401 rescue -> 0 POST, 0 fallback GET!
            let tok401 = try jwt(iat: now - 3600)
            let refreshlessVault = try JSONSerialization.data(withJSONObject: [
                "auth_mode": "chatgpt",
                "last_refresh": ISO8601DateFormatter().string(from: Date()),
                "tokens": ["access_token": tok401, "id_token": tok401, "account_id": "workspace"]
            ], options: [.sortedKeys])
            try refreshlessVault.write(to: env.authFile)
            try oldestAuth.write(to: env.codexDir.appendingPathComponent("auth.json.bak"))
            try runChildProbe(mode: "cap-bak", homeDir: env.home.path, expectedCode: "unauthorized", vaultPath: env.authFile.path)
            try? fm.removeItem(at: env.codexDir.appendingPathComponent("auth.json.bak"))

            // 3d: Account B unaffected after Account A exceeded 64 chains.
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
            let acctB = try auth(iat: now + 440, refresh: "RT-s23-cap-acctB", oldHeuristic: false, account: "workspace-B")
            try acctB.write(to: env.authFile)
            let engineB = ProviderEngine(
                credentialStore: AccountCredentialStore(readVaultData: { nil }, writeVaultData: { _ in }),
                providersOverride: [env.provider],
                homeDirectory: env.home.path,
                snapshotStore: QuotaSnapshotStore.store(homeDirectory: env.home.path),
                now: { clock.get() }
            )
            let pollB = await engineB.fetchAllResults(for: env.provider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            check(pollB.first?.ok == true && pollB.first?.resultAccountId?.lowercased() == "workspace-b",
                  "[§23 #3 acct-B] Account B must remain unaffected after Account A overflows 64 chains")

            // 3e: Fill full exact capacity (64 recent + 1024 archived = 1088 chains) -> assert 0/1000 false positives!
            let exactLimit = CodexRefreshGuardStore.maxBurnedChainsPerIdentity + CodexRefreshGuardStore.maxArchivedExactChainsPerIdentity
            for i in totalPhase1..<exactLimit {
                let chain = CodexRefreshGuardStore.BurnedChainRecord(
                    refreshTokenDigest: CodexCredentialPolicy.tokenDigest("RT-s23-cap-\(i)"),
                    accessTokenDigest: CodexCredentialPolicy.tokenDigest("AT-s23-cap-\(i)"),
                    accessTokenIssuedAt: Double(now - 9 * 86400 + i)
                )
                let fp = "fp-s23-cap-\(i)"
                let prev = try CodexRefreshGuardStore.recordInFlightDispatch(
                    homeDirectory: env.home.path,
                    identityKey: identityKeyA,
                    chain: chain,
                    consumedPath: env.authFile.path,
                    consumedTokenFingerprint: fp,
                    credentialTokenFingerprints: [fp]
                )
                CodexRefreshGuardStore.completePersistedRefresh(
                    homeDirectory: env.home.path,
                    identityKey: identityKeyA,
                    chain: chain,
                    didRotateRefreshToken: true,
                    wasPreviouslyBurned: prev.wasPreviouslyBurned,
                    consumedTokenFingerprint: fp
                )
            }
            guard case .loaded(let fullDoc) = CodexRefreshGuardStore.load(homeDirectory: env.home.path),
                  let fullEntry = fullDoc.entriesByIdentity[identityKeyA] else {
                preconditionFailure("[§25 #2] failed to load guard at 1088 exact chains")
            }
            var falsePositives = 0
            for j in 0..<1000 {
                if fullEntry.matchesBurned(
                    accessDigest: CodexCredentialPolicy.tokenDigest("AT-s25-fresh-probe-\(j)"),
                    refreshDigest: CodexCredentialPolicy.tokenDigest("RT-s25-fresh-probe-\(j)"),
                    accessIssuedAt: Double(now + 100)
                ) {
                    falsePositives += 1
                }
            }
            let fullSize = (try Data(contentsOf: guardURL)).count
            check(fullEntry.burnedChains.count == CodexRefreshGuardStore.maxBurnedChainsPerIdentity
                  && fullEntry.exactArchivedCount == CodexRefreshGuardStore.maxArchivedExactChainsPerIdentity
                  && fullEntry.overflowFilter == nil
                  && falsePositives == 0
                  && fullSize < 80_000,
                  "[§25 #2 exact-1088] 1088 exact chains must have 0/1000 false positives and bounded size (fp=\(falsePositives), bytes=\(fullSize))")

            // 3f: Chain 1089 triggers fail-closed saturation BEFORE POST -> survives cache purge + real OS child-process restart!
            let overAuth = try auth(iat: now - 9 * 86400, refresh: "RT-s25-cap-1089", oldHeuristic: true)
            try overAuth.write(to: env.authFile)
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(oauthTokenURL, status: 200, body: #"{"access_token":"\#(try jwt(iat: now + 445))","refresh_token":"RT-s25-cap-1090"}"#)
            StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
            let satEngine = ProviderEngine(
                credentialStore: AccountCredentialStore(readVaultData: { nil }, writeVaultData: { _ in }),
                providersOverride: [env.provider],
                homeDirectory: env.home.path,
                snapshotStore: QuotaSnapshotStore.store(homeDirectory: env.home.path),
                now: { clock.get() }
            )
            let satRes = await satEngine.fetchAllResults(for: env.provider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            let satSize = (try Data(contentsOf: guardURL)).count
            check(satRes.first?.summary?.errorCode == "auth_persist_failed"
                  && StubURLProtocol.requests.isEmpty
                  && satSize < 80_000,
                  "[§25 #2 saturation] exceeding 1088 exact chains must fail closed BEFORE POST with bounded size (code=\(satRes.first?.summary?.errorCode ?? "nil"), reqs=\(StubURLProtocol.requests.count), bytes=\(satSize))")

            await satEngine.purgePersistedSnapshots(providerId: "codex", accountIds: ["workspace"], emails: ["test@example.invalid"])
            try runChildProbe(mode: "cap-saturated", homeDir: env.home.path, expectedCode: "auth_persist_failed")

            // 3g: Real production saturation recovery (NO test-only resetIdentity!):
            // Replacing auth with fresh valid V_new recovers via read-only GET 200 (0 OAuth POST),
            // compacts oldest 128 chains into 2KB overflowFilter + compactedIssuedAtFloor, clears capacityExceeded,
            // and STILL blocks oldestAuth (`chain_0`) across native / vault / `.bak` + real OS child-process restart!
            let freshAfterSat = try auth(iat: now + 455, refresh: "RT-s25-sat-vnew", oldHeuristic: false)
            try freshAfterSat.write(to: env.authFile)
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(oauthTokenURL, status: 400, body: #"{"error":{"code":"refresh_token_reused","message":"Reused"}}"#)
            StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
            let freshRecEngine = ProviderEngine(
                credentialStore: AccountCredentialStore(readVaultData: { nil }, writeVaultData: { _ in }),
                providersOverride: [env.provider],
                homeDirectory: env.home.path,
                snapshotStore: QuotaSnapshotStore.store(homeDirectory: env.home.path),
                now: { clock.get() }
            )
            let satRecovered = await freshRecEngine.fetchAllResults(for: env.provider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            guard case .loaded(let postSatDoc) = CodexRefreshGuardStore.load(homeDirectory: env.home.path),
                  let postSatEntry = postSatDoc.entriesByIdentity[identityKeyA] else {
                preconditionFailure("[§25 #2] guard unreadable after saturation recovery")
            }
            check(satRecovered.first?.ok == true
                  && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.isEmpty
                  && StubURLProtocol.requestedURLs.filter { $0 == usageURL }.count == 1
                  && !postSatEntry.isCapacityExceeded
                  && postSatEntry.overflowEvictedCount == CodexRefreshGuardStore.compactionBatchSize
                  && postSatEntry.overflowFilter != nil
                  && postSatEntry.compactedIssuedAtFloor != nil,
                  "[§25 #2 sat-recovery] fresh V_new must recover from saturation via read-only GET (0 POST) while compacting old chains into overflowFilter + floor")

            // Verify oldestAuth (`chain_0`, now compacted into overflowFilter + floor!) STILL makes 0 POST / 0 GET across real OS child-process restart!
            try oldestAuth.write(to: env.authFile)
            try runChildProbe(mode: "cap-post-native", homeDir: env.home.path, expectedCode: "refresh_token_reused")
            let postSatVault = env.vaultDir.appendingPathComponent("post-sat-vault.json")
            try oldestAuth.write(to: env.authFile)
            try oldestAuth.write(to: postSatVault)
            try runChildProbe(mode: "cap-post-vault", homeDir: env.home.path, expectedCode: "refresh_token_reused", vaultPath: postSatVault.path)
            try refreshlessVault.write(to: env.authFile)
            try oldestAuth.write(to: env.codexDir.appendingPathComponent("auth.json.bak"))
            try runChildProbe(mode: "cap-bak", homeDir: env.home.path, expectedCode: "unauthorized", vaultPath: env.authFile.path)
            try? fm.removeItem(at: env.codexDir.appendingPathComponent("auth.json.bak"))

            // Even calling production reconnect (`fetchUsageForReconnect`) on old backup `oldestAuth` must reject with 0 GET / 0 POST!
            try oldestAuth.write(to: env.authFile)
            let oldestCred = AccountCredential(
                id: "s25-old-reconnect",
                providerId: "codex",
                accountLabel: "test@example.invalid",
                authMethod: .authFile,
                credential: env.authFile.path,
                metadata: ["accountId": "workspace", "workspaceUserId": "user"]
            )
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
            var oldReconnectErr: String?
            do { _ = try await env.provider.fetchUsageForReconnect(with: oldestCred) } catch let e as ProviderError { oldReconnectErr = e.code }
            check(oldReconnectErr == "refresh_token_reused" && StubURLProtocol.requests.isEmpty,
                  "[§25 #2 old-reconnect] fetchUsageForReconnect must reject pre-compaction old backup with 0 GET / 0 POST (err=\(oldReconnectErr ?? "ok"))")

            // 3h: Codex §27.2 Mixed-pair `(fresh_AT, compacted_old_RT)` after compaction:
            // Fresh access_token (`iat > compactedIssuedAtFloor`) paired with `oldestRawRefresh` (`chain_0`, now in overflowFilter).
            // Read-only GET 200 validates ONLY access_token, NEVER refresh_token -> MUST fail closed (0 GET, 0 OAuth POST)
            // on reconnect, poll, Reset Credits, forced proactive refresh, both native & vault, fresh engines,
            // real OS child-process restarts, AND even if a legacy guard JSON had the pair in verifiedRecoveryChains!
            let mixedFreshAuth = try auth(iat: now + 700, refresh: oldestRawRefresh, oldHeuristic: false, jti: "s27-mixed-fresh-at")
            let mixedFreshAccess = try accessToken(fromAuthData: mixedFreshAuth)
            let mixedExpiredAuth = try JSONSerialization.data(withJSONObject: [
                "auth_mode": "chatgpt",
                "last_refresh": ISO8601DateFormatter().string(from: Date().addingTimeInterval(-9 * 86400)),
                "tokens": ["access_token": mixedFreshAccess, "refresh_token": oldestRawRefresh, "id_token": mixedFreshAccess, "account_id": "workspace"]
            ], options: [.sortedKeys])

            // 3h-1: Native mixed-pair (reconnect, poll, Reset Credits, forced proactive refresh, real OS child-process restart).
            try mixedFreshAuth.write(to: env.authFile)
            let mixedNativeCred = AccountCredential(
                id: "s27-mixed-native",
                providerId: "codex",
                accountLabel: "test@example.invalid",
                authMethod: .authFile,
                credential: env.authFile.path,
                metadata: ["accountId": "workspace", "workspaceUserId": "user"]
            )
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(oauthTokenURL, status: 400, body: #"{"error":{"code":"refresh_token_reused","message":"Reused"}}"#)
            StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
            StubURLProtocol.respond(resetURL, status: 200, body: resetListBody)
            var mixedNativeReconnectErr: String?
            do { _ = try await env.provider.fetchUsageForReconnect(with: mixedNativeCred) } catch let e as ProviderError { mixedNativeReconnectErr = e.code }
            let mixedNativeEngine1 = ProviderEngine(
                credentialStore: AccountCredentialStore(readVaultData: { nil }, writeVaultData: { _ in }),
                providersOverride: [env.provider],
                homeDirectory: env.home.path,
                snapshotStore: QuotaSnapshotStore.store(homeDirectory: env.home.path),
                now: { clock.get() }
            )
            let mixedNativePoll = await mixedNativeEngine1.fetchAllResults(for: env.provider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            let opsMixed = CodexResetCreditsOperations(
                journalURL: env.home.appendingPathComponent("mixed-reset-journal.json"),
                provider: env.provider
            )
            var mixedResetErr: String?
            do {
                _ = try await opsMixed.list(credential: mixedNativeCred, identity: CodexAccountIdentity(accountId: "workspace", userId: "user"))
            } catch let e as ProviderError {
                mixedResetErr = e.code
            }
            try mixedExpiredAuth.write(to: env.authFile)
            let mixedNativeEngine2 = ProviderEngine(
                credentialStore: AccountCredentialStore(readVaultData: { nil }, writeVaultData: { _ in }),
                providersOverride: [env.provider],
                homeDirectory: env.home.path,
                snapshotStore: QuotaSnapshotStore.store(homeDirectory: env.home.path),
                now: { clock.get() }
            )
            let mixedNativeRefreshPoll = await mixedNativeEngine2.fetchAllResults(for: env.provider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            check(mixedNativeReconnectErr == "refresh_token_reused"
                  && mixedNativePoll.first?.summary?.errorCode == "refresh_token_reused"
                  && mixedResetErr == "refresh_token_reused"
                  && mixedNativeRefreshPoll.first?.summary?.errorCode == "refresh_token_reused"
                  && StubURLProtocol.requests.isEmpty,
                  "[§27.2 mixed-native] compacted RT paired with fresh AT must fail closed on reconnect/poll/reset/refresh with 0 POST & 0 GET (rec=\(mixedNativeReconnectErr ?? "ok"), reqs=\(StubURLProtocol.requests.count))")

            try runChildProbe(mode: "cap-mixed-native", homeDir: env.home.path, expectedCode: "refresh_token_reused")

            // 3h-2: Distinct vault mixed-pair (reconnect, fresh engine forced proactive refresh, real OS child-process restart).
            let mixedVaultFile = env.vaultDir.appendingPathComponent("mixed-vault.json")
            try mixedFreshAuth.write(to: mixedVaultFile)
            try mixedFreshAuth.write(to: env.authFile)
            let mixedVaultCred = AccountCredential(
                id: "s27-mixed-vault",
                providerId: "codex",
                accountLabel: "test@example.invalid",
                authMethod: .authFile,
                credential: mixedVaultFile.path,
                metadata: ["accountId": "workspace", "workspaceUserId": "user"]
            )
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(oauthTokenURL, status: 400, body: #"{"error":{"code":"refresh_token_reused","message":"Reused"}}"#)
            StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
            var mixedVaultReconnectErr: String?
            do { _ = try await env.provider.fetchUsageForReconnect(with: mixedVaultCred) } catch let e as ProviderError { mixedVaultReconnectErr = e.code }
            try mixedExpiredAuth.write(to: mixedVaultFile)
            try mixedExpiredAuth.write(to: env.authFile)
            var mixedVaultBytes: Data?
            let mixedVaultStore = AccountCredentialStore(readVaultData: { mixedVaultBytes }, writeVaultData: { mixedVaultBytes = $0 })
            try mixedVaultStore.saveCredential(mixedVaultCred)
            let mixedVaultEngine = ProviderEngine(
                credentialStore: mixedVaultStore,
                providersOverride: [env.provider],
                homeDirectory: env.home.path,
                snapshotStore: QuotaSnapshotStore.store(homeDirectory: env.home.path),
                now: { clock.get() }
            )
            let mixedVaultPoll = await mixedVaultEngine.fetchAllResults(for: env.provider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            check(mixedVaultReconnectErr == "refresh_token_reused"
                  && mixedVaultPoll.first?.summary?.errorCode == "refresh_token_reused"
                  && StubURLProtocol.requests.isEmpty,
                  "[§27.2 mixed-vault] vault mixed pair must fail closed on reconnect & refresh with 0 POST & 0 GET")

            try runChildProbe(mode: "cap-mixed-vault", homeDir: env.home.path, expectedCode: "refresh_token_reused", vaultPath: mixedVaultFile.path)

            // 3h-3: Defense-in-depth — even if a pre-upgrade guard JSON already listed the mixed pair
            // in verifiedRecoveryChains, forced proactive refresh must STILL fail closed with 0 OAuth POST & 0 GET.
            let savedCleanGuard = try Data(contentsOf: guardURL)
            if case .loaded(var legacyDoc) = CodexRefreshGuardStore.load(homeDirectory: env.home.path),
               var legacyEntry = legacyDoc.entriesByIdentity[identityKeyA] {
                legacyEntry.verifiedRecoveryChains.append(CodexRefreshGuardStore.BurnedChainRecord(
                    refreshTokenDigest: CodexCredentialPolicy.tokenDigest(oldestRawRefresh),
                    accessTokenDigest: CodexCredentialPolicy.tokenDigest(mixedFreshAccess),
                    accessTokenIssuedAt: Double(now + 700)
                ))
                legacyDoc.entriesByIdentity[identityKeyA] = legacyEntry
                let legacyData = try JSONEncoder().encode(legacyDoc)
                try CodexCredentialPolicy.writePrivateAuthData(legacyData, to: guardURL, homeDirectory: env.home.path)
            }
            try mixedExpiredAuth.write(to: env.authFile)
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(oauthTokenURL, status: 400, body: #"{"error":{"code":"refresh_token_reused","message":"Reused"}}"#)
            StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
            let legacyPoisonEngine = ProviderEngine(
                credentialStore: AccountCredentialStore(readVaultData: { nil }, writeVaultData: { _ in }),
                providersOverride: [env.provider],
                homeDirectory: env.home.path,
                snapshotStore: QuotaSnapshotStore.store(homeDirectory: env.home.path),
                now: { clock.get() }
            )
            let legacyPoisonPoll = await legacyPoisonEngine.fetchAllResults(for: env.provider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            check(legacyPoisonPoll.first?.summary?.errorCode == "refresh_token_reused"
                  && StubURLProtocol.requests.isEmpty,
                  "[§27.2 legacy-poison] pre-existing verifiedRecoveryChains entry with compacted RT must still fail closed with 0 POST & 0 GET")
            try CodexCredentialPolicy.writePrivateAuthData(savedCleanGuard, to: guardURL, homeDirectory: env.home.path)

            // 3h-4: Account B isolation after Account A mixed-pair rejections.
            let acctBAfterMixed = try auth(iat: now + 720, refresh: "RT-s27-mixed-acctB", oldHeuristic: false, account: "workspace-B")
            try acctBAfterMixed.write(to: env.authFile)
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
            let acctBMixedEngine = ProviderEngine(
                credentialStore: AccountCredentialStore(readVaultData: { nil }, writeVaultData: { _ in }),
                providersOverride: [env.provider],
                homeDirectory: env.home.path,
                snapshotStore: QuotaSnapshotStore.store(homeDirectory: env.home.path),
                now: { clock.get() }
            )
            let acctBMixedPoll = await acctBMixedEngine.fetchAllResults(for: env.provider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            check(acctBMixedPoll.first?.ok == true
                  && acctBMixedPoll.first?.resultAccountId?.lowercased() == "workspace-b"
                  && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.isEmpty
                  && StubURLProtocol.requestedURLs.filter { $0 == usageURL }.count == 1,
                  "[§27.2 acct-B] Account B must remain unaffected after Account A mixed-pair rejections")

            // 3i: Post-compaction Bloom false-positive controls:
            // Compact enough batches (~640 entries) so deterministic Bloom FPs are found in <5ms.
            // (1) refreshDomain Bloom FP stays strictly fail-closed (0 POST / 0 GET even on fetchUsageForReconnect —
            //     because read-only GET cannot distinguish a refresh FP from a compacted burned RT).
            // (2) accessDomain Bloom FP paired with a clean refresh token recovers via fetchUsageForReconnect (0 OAuth POST),
            //     works across restarts & Reset Credits, rolls back cleanly on pre-dispatch offline error, rotates cleanly,
            //     and stays evicted on server 400 rejection, while oldestAuth (`chain_0`) remains permanently blocked!
            var seq = exactLimit + 100
            for _ in 0..<4 {
                for _ in 0..<CodexRefreshGuardStore.compactionBatchSize {
                    let chain = CodexRefreshGuardStore.BurnedChainRecord(
                        refreshTokenDigest: CodexCredentialPolicy.tokenDigest("RT-s25-fpfill-\(seq)"),
                        accessTokenDigest: CodexCredentialPolicy.tokenDigest("AT-s25-fpfill-\(seq)"),
                        accessTokenIssuedAt: Double(now - 7 * 86400 + seq)
                    )
                    let fp = "fp-s25-fpfill-\(seq)"
                    let prev = try CodexRefreshGuardStore.recordInFlightDispatch(
                        homeDirectory: env.home.path,
                        identityKey: identityKeyA,
                        chain: chain,
                        consumedPath: env.authFile.path,
                        consumedTokenFingerprint: fp,
                        credentialTokenFingerprints: [fp]
                    )
                    CodexRefreshGuardStore.completePersistedRefresh(
                        homeDirectory: env.home.path,
                        identityKey: identityKeyA,
                        chain: chain,
                        didRotateRefreshToken: true,
                        wasPreviouslyBurned: prev.wasPreviouslyBurned,
                        consumedTokenFingerprint: fp
                    )
                    seq += 1
                }
                let cycleChain = CodexRefreshGuardStore.BurnedChainRecord(
                    refreshTokenDigest: CodexCredentialPolicy.tokenDigest("RT-s25-cycle-\(seq)"),
                    accessTokenDigest: CodexCredentialPolicy.tokenDigest("AT-s25-cycle-\(seq)"),
                    accessTokenIssuedAt: Double(now + 500 + seq)
                )
                try CodexRefreshGuardStore.completeVerifiedRecovery(
                    homeDirectory: env.home.path,
                    identityKey: identityKeyA,
                    verifiedChain: cycleChain
                )
            }

            guard case .loaded(let fpDoc) = CodexRefreshGuardStore.load(homeDirectory: env.home.path),
                  let fpEntry = fpDoc.entriesByIdentity[identityKeyA] else {
                preconditionFailure("[§25 #2 fp] failed to load guard after multi-cycle compaction")
            }
            let fpSize = (try Data(contentsOf: guardURL)).count
            check(fpEntry.overflowEvictedCount >= 640 && fpSize < 80_000,
                  "[§25 #2 fp-bound] multi-cycle compaction must stay strictly bounded (<80KB, evicted=\(fpEntry.overflowEvictedCount), bytes=\(fpSize))")

            // 3i-1: Deterministic refreshDomain Bloom FP (`RT_fp`) fails closed everywhere (0 POST, 0 GET).
            var collidedRefresh: String?
            for k in 0..<20_000 {
                let candidate = "RT-s25-det-fp-\(k)"
                let digest = CodexCredentialPolicy.tokenDigest(candidate)
                if fpEntry.matchesOverflowFilter(accessDigest: nil, refreshDigest: digest),
                   !fpEntry.matchesExactBurned(accessDigest: nil, refreshDigest: digest) {
                    collidedRefresh = candidate
                    break
                }
            }
            guard let rtFP = collidedRefresh else {
                preconditionFailure("[§27.2 rt-fp] failed to find deterministic refreshDomain Bloom FP within 20000 candidates")
            }
            let rtFPAuth = try auth(iat: now + 850, refresh: rtFP, oldHeuristic: false)
            try rtFPAuth.write(to: env.authFile)
            let rtFPCred = AccountCredential(
                id: "s27-rt-fp-cred",
                providerId: "codex",
                accountLabel: "test@example.invalid",
                authMethod: .authFile,
                credential: env.authFile.path,
                metadata: ["accountId": "workspace", "workspaceUserId": "user"]
            )
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(oauthTokenURL, status: 400, body: #"{"error":{"code":"refresh_token_reused","message":"Reused"}}"#)
            StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
            StubURLProtocol.respond(resetURL, status: 200, body: resetListBody)
            var rtFPReconnectErr: String?
            do { _ = try await env.provider.fetchUsageForReconnect(with: rtFPCred) } catch let e as ProviderError { rtFPReconnectErr = e.code }
            let rtFPNeedsRefresh = try auth(iat: now + 850, refresh: rtFP, oldHeuristic: true)
            try rtFPNeedsRefresh.write(to: env.authFile)
            let rtFPEngine = ProviderEngine(
                credentialStore: AccountCredentialStore(readVaultData: { nil }, writeVaultData: { _ in }),
                providersOverride: [env.provider],
                homeDirectory: env.home.path,
                snapshotStore: QuotaSnapshotStore.store(homeDirectory: env.home.path),
                now: { clock.get() }
            )
            let rtFPPoll = await rtFPEngine.fetchAllResults(for: env.provider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            check(rtFPReconnectErr == "refresh_token_reused"
                  && rtFPPoll.first?.summary?.errorCode == "refresh_token_reused"
                  && StubURLProtocol.requests.isEmpty,
                  "[§27.2 rt-fp] refreshDomain Bloom FP must stay fail-closed even on reconnect (0 GET / 0 POST)")

            // 3i-2: Deterministic accessDomain Bloom FP (`AT_fp`) paired with clean `fresh_RT`:
            // Find real JWT `AT_fp` colliding with overflowFilter.accessDomain and clean `fresh_RT` NOT hitting refreshDomain.
            func findAccessDomainFP(iat: Int, prefix: String) throws -> String {
                for k in 0..<20_000 {
                    let candidateJWT = try jwt(iat: iat, jti: "\(prefix)-\(k)")
                    let digest = CodexCredentialPolicy.tokenDigest(candidateJWT)
                    if fpEntry.matchesOverflowFilter(accessDigest: digest, refreshDigest: nil),
                       !fpEntry.matchesExactBurned(accessDigest: digest, refreshDigest: nil) {
                        return candidateJWT
                    }
                }
                preconditionFailure("[§27.2 at-fp] failed to find deterministic accessDomain Bloom FP for \(prefix)")
            }
            func findCleanRefresh(_ prefix: String) -> String {
                for k in 0..<1000 {
                    let candidate = "\(prefix)-\(k)"
                    let digest = CodexCredentialPolicy.tokenDigest(candidate)
                    if !fpEntry.matchesOverflowFilter(accessDigest: nil, refreshDigest: digest),
                       !fpEntry.matchesExactBurned(accessDigest: nil, refreshDigest: digest) {
                        return candidate
                    }
                }
                preconditionFailure("[§27.2 at-fp] failed to find clean refresh token for \(prefix)")
            }

            let fpAccess = try findAccessDomainFP(iat: now + 900, prefix: "s27-at-fp-1")
            let fpRefresh = findCleanRefresh("RT-s27-clean-1")
            let fpAuth = try JSONSerialization.data(withJSONObject: [
                "auth_mode": "chatgpt",
                "last_refresh": ISO8601DateFormatter().string(from: Date()),
                "tokens": ["access_token": fpAccess, "refresh_token": fpRefresh, "id_token": fpAccess, "account_id": "workspace"]
            ], options: [.sortedKeys])
            try fpAuth.write(to: env.authFile)
            let fpCred = AccountCredential(
                id: "s25-fp-cred",
                providerId: "codex",
                accountLabel: "test@example.invalid",
                authMethod: .authFile,
                credential: env.authFile.path,
                metadata: ["accountId": "workspace", "workspaceUserId": "user"]
            )

            // Before reconnect: normal poll & direct Reset Credits fail closed on deterministic accessDomain Bloom FP (0 POST, 0 GET).
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
            StubURLProtocol.respond(resetURL, status: 200, body: resetListBody)
            let preFpEngine = ProviderEngine(
                credentialStore: AccountCredentialStore(readVaultData: { nil }, writeVaultData: { _ in }),
                providersOverride: [env.provider],
                homeDirectory: env.home.path,
                snapshotStore: QuotaSnapshotStore.store(homeDirectory: env.home.path),
                now: { clock.get() }
            )
            let preFpPoll = await preFpEngine.fetchAllResults(for: env.provider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            let opsFp = CodexResetCreditsOperations(
                journalURL: env.home.appendingPathComponent("fp-reset-journal.json"),
                provider: env.provider
            )
            var preFpResetErr: String?
            do {
                _ = try await opsFp.list(credential: fpCred, identity: CodexAccountIdentity(accountId: "workspace", userId: "user"))
            } catch let e as ProviderError {
                preFpResetErr = e.code
            }
            check(preFpPoll.first?.summary?.errorCode == "refresh_token_reused"
                  && preFpResetErr == "refresh_token_reused"
                  && StubURLProtocol.requests.isEmpty,
                  "[§27.2 at-fp-before-reconnect] unverified accessDomain Bloom FP must fail closed on poll & reset with 0 GET / 0 POST")

            // Real production reconnect (`fetchUsageForReconnect` — called by ProviderAuthManager.validate):
            let reconnectedUsage = try await env.provider.fetchUsageForReconnect(with: fpCred)
            check(reconnectedUsage.provider == "codex"
                  && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.isEmpty
                  && StubURLProtocol.requestedURLs.filter { $0 == usageURL }.count == 1
                  && StubURLProtocol.requests.last?.headers["Authorization"] == "Bearer \(fpAccess)",
                  "[§27.2 at-fp-reconnect] fetchUsageForReconnect must verify AT_fp via read-only GET (0 OAuth POST)")

            // After reconnect: fresh restarted engine & Reset Credits both succeed on (AT_fp, fresh_RT)!
            let postFpEngine = ProviderEngine(
                credentialStore: AccountCredentialStore(readVaultData: { nil }, writeVaultData: { _ in }),
                providersOverride: [env.provider],
                homeDirectory: env.home.path,
                snapshotStore: QuotaSnapshotStore.store(homeDirectory: env.home.path),
                now: { clock.get() }
            )
            let postFpPoll = await postFpEngine.fetchAllResults(for: env.provider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            let postFpReset = try await opsFp.list(credential: fpCred, identity: CodexAccountIdentity(accountId: "workspace", userId: "user"))
            check(postFpPoll.first?.ok == true && postFpReset.availableCount == 1,
                  "[§27.2 at-fp-after-reconnect] verified (AT_fp, fresh_RT) must succeed on restarted engine poll and Reset Credits")

            // After AT_fp reconnect: oldestAuth (`chain_0`) STILL blocked with 0 POST / 0 GET across real OS child-process restart!
            try oldestAuth.write(to: env.authFile)
            try runChildProbe(mode: "cap-post-native", homeDir: env.home.path, expectedCode: "refresh_token_reused")

            // Gatekeeper R16 #1B: Verified accessDomain Bloom-FP chain hitting definite pre-dispatch offline error
            // must roll back cleanly (never stuck in exact burnedChains, restored to verifiedRecoveryChains)
            // and succeed once back online.
            let fpNeedsRefresh = try JSONSerialization.data(withJSONObject: [
                "auth_mode": "chatgpt",
                "last_refresh": ISO8601DateFormatter().string(from: Date().addingTimeInterval(-9 * 86400)),
                "tokens": ["access_token": fpAccess, "refresh_token": fpRefresh, "id_token": fpAccess, "account_id": "workspace"]
            ], options: [.sortedKeys])
            try fpNeedsRefresh.write(to: env.authFile)
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.fail(oauthTokenURL) { _ in URLError(.notConnectedToInternet) }
            StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
            let offlineFpEngine = ProviderEngine(
                credentialStore: AccountCredentialStore(readVaultData: { nil }, writeVaultData: { _ in }),
                providersOverride: [env.provider],
                homeDirectory: env.home.path,
                snapshotStore: QuotaSnapshotStore.store(homeDirectory: env.home.path),
                now: { clock.get() }
            )
            let offlineFpPoll = await offlineFpEngine.fetchAllResults(for: env.provider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            guard case .loaded(let afterOfflineDoc) = CodexRefreshGuardStore.load(homeDirectory: env.home.path),
                  let afterOfflineEntry = afterOfflineDoc.entriesByIdentity[identityKeyA] else {
                preconditionFailure("[§27.2 at-fp-offline] guard unreadable after offline pre-dispatch error")
            }
            let fpChainCheck = CodexRefreshGuardStore.BurnedChainRecord(
                refreshTokenDigest: CodexCredentialPolicy.tokenDigest(fpRefresh),
                accessTokenDigest: CodexCredentialPolicy.tokenDigest(fpAccess)
            )
            check(offlineFpPoll.first?.summary?.errorCode == "oauth_network_unavailable"
                  && !afterOfflineEntry.burnedChains.contains(fpChainCheck)
                  && afterOfflineEntry.verifiedRecoveryChains.contains(fpChainCheck),
                  "[§27.2 at-fp-offline] definite pre-dispatch offline error must keep (AT_fp, fresh_RT) out of exact burnedChains and restore verifiedRecoveryChains")

            // When (AT_fp, fresh_RT) itself later rotates (`oldHeuristic: true`), it is evicted from verifiedRecoveryChains
            // into exact burnedChains, and replaying it afterward makes 0 POST / 0 GET!
            let fpRotatedJWT = try jwt(iat: now + 1000)
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(oauthTokenURL, status: 200, body: #"{"access_token":"\#(fpRotatedJWT)","refresh_token":"RT-s25-fp-rotated-v2","id_token":"\#(fpRotatedJWT)"}"#)
            StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
            let rotEngine = ProviderEngine(
                credentialStore: AccountCredentialStore(readVaultData: { nil }, writeVaultData: { _ in }),
                providersOverride: [env.provider],
                homeDirectory: env.home.path,
                snapshotStore: QuotaSnapshotStore.store(homeDirectory: env.home.path),
                now: { clock.get() }
            )
            let rotPoll = await rotEngine.fetchAllResults(for: env.provider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            check(rotPoll.first?.ok == true
                  && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count == 1
                  && StubURLProtocol.requestedURLs.filter { $0 == usageURL }.count == 1,
                  "[§27.2 at-fp-rotate] verified (AT_fp, fresh_RT) must rotate cleanly once back online")

            // Replay old (AT_fp, fresh_RT) after rotation -> must fail closed with 0 POST / 0 GET!
            try fpNeedsRefresh.write(to: env.authFile)
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(oauthTokenURL, status: 400, body: #"{"error":{"code":"refresh_token_reused","message":"Reused"}}"#)
            StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
            let replayFpEngine = ProviderEngine(
                credentialStore: AccountCredentialStore(readVaultData: { nil }, writeVaultData: { _ in }),
                providersOverride: [env.provider],
                homeDirectory: env.home.path,
                snapshotStore: QuotaSnapshotStore.store(homeDirectory: env.home.path),
                now: { clock.get() }
            )
            let replayFpPoll = await replayFpEngine.fetchAllResults(for: env.provider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            check(replayFpPoll.first?.summary?.errorCode == "refresh_token_reused"
                  && StubURLProtocol.requests.isEmpty,
                  "[§27.2 at-fp-post-rotate-replay] rotated (AT_fp, fresh_RT) must be evicted from verifiedRecoveryChains and blocked with 0 POST / 0 GET")

            // Gatekeeper R16 #1A: A verified accessDomain Bloom-FP chain that receives HTTP 400 refresh_token_reused
            // on refresh must NOT be re-inserted into verifiedRecoveryChains and must NOT re-POST on a restarted engine.
            let fpAccess2 = try findAccessDomainFP(iat: now + 1100, prefix: "s27-at-fp-rej-2")
            let fpRefresh2 = findCleanRefresh("RT-s27-clean-rej-2")
            let fpAuth2 = try JSONSerialization.data(withJSONObject: [
                "auth_mode": "chatgpt",
                "last_refresh": ISO8601DateFormatter().string(from: Date()),
                "tokens": ["access_token": fpAccess2, "refresh_token": fpRefresh2, "id_token": fpAccess2, "account_id": "workspace"]
            ], options: [.sortedKeys])
            try fpAuth2.write(to: env.authFile)
            let fpCred2 = AccountCredential(
                id: "s25-fp-cred-2",
                providerId: "codex",
                accountLabel: "test@example.invalid",
                authMethod: .authFile,
                credential: env.authFile.path,
                metadata: ["accountId": "workspace", "workspaceUserId": "user"]
            )
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
            _ = try await env.provider.fetchUsageForReconnect(with: fpCred2)

            let fpNeedsRefresh2 = try JSONSerialization.data(withJSONObject: [
                "auth_mode": "chatgpt",
                "last_refresh": ISO8601DateFormatter().string(from: Date().addingTimeInterval(-9 * 86400)),
                "tokens": ["access_token": fpAccess2, "refresh_token": fpRefresh2, "id_token": fpAccess2, "account_id": "workspace"]
            ], options: [.sortedKeys])
            try fpNeedsRefresh2.write(to: env.authFile)
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(oauthTokenURL, status: 400, body: #"{"error":{"code":"refresh_token_reused","message":"Reused"}}"#)
            StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
            let rejEngine = ProviderEngine(
                credentialStore: AccountCredentialStore(readVaultData: { nil }, writeVaultData: { _ in }),
                providersOverride: [env.provider],
                homeDirectory: env.home.path,
                snapshotStore: QuotaSnapshotStore.store(homeDirectory: env.home.path),
                now: { clock.get() }
            )
            let rejPoll1 = await rejEngine.fetchAllResults(for: env.provider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            guard case .loaded(let afterRejDoc) = CodexRefreshGuardStore.load(homeDirectory: env.home.path),
                  let afterRejEntry = afterRejDoc.entriesByIdentity[identityKeyA] else {
                preconditionFailure("[§27.2 at-fp-400] guard unreadable after 400 rejection")
            }
            let fpChainCheck2 = CodexRefreshGuardStore.BurnedChainRecord(
                refreshTokenDigest: CodexCredentialPolicy.tokenDigest(fpRefresh2),
                accessTokenDigest: CodexCredentialPolicy.tokenDigest(fpAccess2)
            )
            let rejEngine2 = ProviderEngine(
                credentialStore: AccountCredentialStore(readVaultData: { nil }, writeVaultData: { _ in }),
                providersOverride: [env.provider],
                homeDirectory: env.home.path,
                snapshotStore: QuotaSnapshotStore.store(homeDirectory: env.home.path),
                now: { clock.get() }
            )
            let rejPoll2 = await rejEngine2.fetchAllResults(for: env.provider, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            check(rejPoll1.first?.summary?.errorCode == "refresh_token_reused"
                  && !afterRejEntry.verifiedRecoveryChains.contains(fpChainCheck2)
                  && rejPoll2.first?.summary?.errorCode == "refresh_token_reused"
                  && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count == 1,
                  "[§27.2 at-fp-400] server-rejected verified accessDomain FP chain must stay evicted from verifiedRecoveryChains and not re-POST on restarted engine")

            // §29.2 & §29.3 regressions
            try await runSection29HardeningChecks(
                root: root,
                now: now,
                oauthTokenURL: oauthTokenURL,
                usageURL: usageURL
            )
        }
    }

    static func runSection29HardeningChecks(
        root: URL,
        now: Int,
        oauthTokenURL: String,
        usageURL: String
    ) async throws {
        let fm = FileManager.default
        let clock = ClockBox()
        let identityKeyA = CodexAccountIdentity(accountId: "workspace", userId: "user").nativeKey!

        func isFlockHeldByOtherProcess(_ lockPath: String) -> Bool {
            let fd = Darwin.open(lockPath, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { return false }
            defer { _ = Darwin.close(fd) }
            if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                _ = flock(fd, LOCK_UN)
                return false
            }
            return errno == EWOULDBLOCK || errno == EAGAIN
        }

        func spawnRaceChild(
            mode: String,
            homeDir: String,
            authFilePath: String,
            rotatedRefresh: String,
            accountArg: String
        ) throws -> (Process, Pipe, Pipe, AsyncStream<Void>) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
            proc.arguments = ["--race-child-probe", mode, homeDir, authFilePath, rotatedRefresh, accountArg]
            var env = ProcessInfo.processInfo.environment
            env.removeValue(forKey: "CODEX_AUTH_FILE")
            env.removeValue(forKey: "CODEX_AUTH_DIR")
            proc.environment = env
            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = errPipe
            let (doneStream, doneCont) = AsyncStream<Void>.makeStream()
            proc.terminationHandler = { _ in doneCont.finish() }
            try proc.run()
            return (proc, outPipe, errPipe, doneStream)
        }

        func parseKVLine(_ output: String, prefix: String) -> [String: String] {
            guard let line = output.split(separator: "\n").first(where: { $0.hasPrefix(prefix) }) else {
                return [:]
            }
            var dict: [String: String] = [:]
            for part in line.split(separator: " ").dropFirst() {
                let kv = part.split(separator: "=", maxSplits: 1)
                if kv.count == 2 {
                    dict[String(kv[0])] = String(kv[1])
                }
            }
            return dict
        }

        func runTwoProcessBarrierRace(
            tag: String,
            authAData: Data,
            authBData: Data,
            rotatedRefreshA: String,
            rotatedRefreshB: String,
            accountA: String,
            accountB: String
        ) async throws -> (
            home: URL,
            fileA: URL,
            fileB: URL,
            bothLocksHeld: Bool,
            guardAbsentAtBarrier: Bool,
            resA: [String: String],
            resB: [String: String]
        ) {
            let home = root.appendingPathComponent("s29-race-\(tag)-\(UUID().uuidString)")
            let dirA = home.appendingPathComponent("unlinked-a")
            let dirB = home.appendingPathComponent("unlinked-b")
            try fm.createDirectory(at: dirA, withIntermediateDirectories: true)
            try fm.createDirectory(at: dirB, withIntermediateDirectories: true)
            // Explicitly NO ~/.codex/auth.json so both processes take independent auth-file locks.
            let fileA = dirA.appendingPathComponent("a.json")
            let fileB = dirB.appendingPathComponent("b.json")
            try authAData.write(to: fileA)
            try authBData.write(to: fileB)

            let guardURL = CodexRefreshGuardStore.guardFileURL(homeDirectory: home.path)
            let guardDir = guardURL.deletingLastPathComponent()
            try fm.createDirectory(at: guardDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let guardLockPath = guardURL.path + ".lock"
            let guardFd = Darwin.open(guardLockPath, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
            precondition(guardFd >= 0, "[§29.2 \(tag)] failed to open guard lock for barrier")
            precondition(flock(guardFd, LOCK_EX) == 0, "[§29.2 \(tag)] failed to acquire guard lock barrier")

            let (procA, outA, errA, doneA) = try spawnRaceChild(
                mode: "refresh",
                homeDir: home.path,
                authFilePath: fileA.path,
                rotatedRefresh: rotatedRefreshA,
                accountArg: accountA
            )
            let (procB, outB, errB, doneB) = try spawnRaceChild(
                mode: "refresh",
                homeDir: home.path,
                authFilePath: fileB.path,
                rotatedRefresh: rotatedRefreshB,
                accountArg: accountB
            )

            let deadline = Date().addingTimeInterval(10)
            var bothLocksHeld = false
            while Date() < deadline {
                if isFlockHeldByOtherProcess(fileA.path + ".lock")
                    && isFlockHeldByOtherProcess(fileB.path + ".lock") {
                    bothLocksHeld = true
                    break
                }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            // Give both processes time to finish reading `.missing` guard before releasing the guard lock barrier.
            try await Task.sleep(nanoseconds: 150_000_000)
            let guardAbsentAtBarrier = !fm.fileExists(atPath: guardURL.path)

            _ = flock(guardFd, LOCK_UN)
            _ = Darwin.close(guardFd)

            for await _ in doneA {}
            for await _ in doneB {}
            let strA = String(data: outA.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            let strB = String(data: outB.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            let eA = String(data: errA.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            let eB = String(data: errB.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            check(procA.terminationStatus == 0 && procB.terminationStatus == 0,
                  "[§29.2 \(tag)] child processes must exit 0 (A=\(procA.terminationStatus) err=\(eA), B=\(procB.terminationStatus) err=\(eB))")
            return (
                home,
                fileA,
                fileB,
                bothLocksHeld,
                guardAbsentAtBarrier,
                parseKVLine(strA, prefix: "RACE_CHILD"),
                parseKVLine(strB, prefix: "RACE_CHILD")
            )
        }

        func runRestartPollChild(homeDir: String, authFilePath: String, accountArg: String) async throws -> [String: String] {
            let (proc, outPipe, errPipe, done) = try spawnRaceChild(
                mode: "restart-poll",
                homeDir: homeDir,
                authFilePath: authFilePath,
                rotatedRefresh: "unused",
                accountArg: accountArg
            )
            for await _ in done {}
            let out = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            check(proc.terminationStatus == 0,
                  "[§29 restart-poll] child exited \(proc.terminationStatus): err=\(err)")
            return parseKVLine(out, prefix: "RACE_RESTART")
        }

        // §29.2a: Two OS processes, two unlinked auth files (no native ~/.codex/auth.json),
        // same account + same refresh token, deterministic guard-lock barrier -> strictly <= 1 POST total!
        do {
            let sharedAuth = try auth(iat: now - 9 * 86400, refresh: "RT-s29-race-same-token", oldHeuristic: true)
            let race = try await runTwoProcessBarrierRace(
                tag: "same-token",
                authAData: sharedAuth,
                authBData: sharedAuth,
                rotatedRefreshA: "RT-s29-race-rot-A",
                rotatedRefreshB: "RT-s29-race-rot-B",
                accountA: "workspace",
                accountB: "workspace"
            )
            let postsA = Int(race.resA["posts"] ?? "-1") ?? -1
            let postsB = Int(race.resB["posts"] ?? "-1") ?? -1
            let statuses = Set([race.resA["status"] ?? "", race.resB["status"] ?? ""])
            check(race.bothLocksHeld
                  && race.guardAbsentAtBarrier
                  && postsA + postsB == 1
                  && statuses == Set(["ok", "err:refresh_token_reused"]),
                  "[§29.2 same-token] two unlinked OS processes racing on identical RT must send strictly 1 POST (locks=\(race.bothLocksHeld), guardAbsent=\(race.guardAbsentAtBarrier), A=\(race.resA), B=\(race.resB))")

            let winnerFile = (race.resA["status"] == "ok") ? race.fileA : race.fileB
            let loserFile = (race.resA["status"] == "ok") ? race.fileB : race.fileA
            let loserRestart = try await runRestartPollChild(homeDir: race.home.path, authFilePath: loserFile.path, accountArg: "workspace")
            let winnerRestart = try await runRestartPollChild(homeDir: race.home.path, authFilePath: winnerFile.path, accountArg: "workspace")
            check(loserRestart["ok"] == "false"
                  && loserRestart["code"] == "refresh_token_reused"
                  && loserRestart["posts"] == "0"
                  && loserRestart["gets"] == "0"
                  && winnerRestart["ok"] == "true"
                  && winnerRestart["posts"] == "0"
                  && winnerRestart["gets"] == "1",
                  "[§29.2 restart] stale unlinked copy must fail closed (0 POST/0 GET) while rotated winner succeeds after OS restart (loser=\(loserRestart), winner=\(winnerRestart))")
        }

        // §29.2b Control 1: Different accounts under the exact same barrier both refresh cleanly (1 POST each).
        do {
            let authA = try auth(iat: now - 9 * 86400, refresh: "RT-s29-ctrl-acctA", oldHeuristic: true, account: "workspace")
            let authB = try auth(iat: now - 9 * 86400, refresh: "RT-s29-ctrl-acctB", oldHeuristic: true, account: "workspace-B")
            let race = try await runTwoProcessBarrierRace(
                tag: "diff-account",
                authAData: authA,
                authBData: authB,
                rotatedRefreshA: "RT-s29-ctrl-acctA-v2",
                rotatedRefreshB: "RT-s29-ctrl-acctB-v2",
                accountA: "workspace",
                accountB: "workspace-B"
            )
            check(race.bothLocksHeld
                  && race.guardAbsentAtBarrier
                  && race.resA["status"] == "ok" && race.resA["posts"] == "1"
                  && race.resB["status"] == "ok" && race.resB["posts"] == "1",
                  "[§29.2 ctrl diff-account] different accounts must both dispatch cleanly under guard barrier (A=\(race.resA), B=\(race.resB))")
        }

        // §29.2c Control 2: Same account, genuinely different refresh tokens under the same barrier both refresh cleanly.
        do {
            let authX = try auth(iat: now - 9 * 86400, refresh: "RT-s29-ctrl-diffRT-X", oldHeuristic: true, account: "workspace")
            let authY = try auth(iat: now - 9 * 86400, refresh: "RT-s29-ctrl-diffRT-Y", oldHeuristic: true, account: "workspace")
            let race = try await runTwoProcessBarrierRace(
                tag: "diff-rt",
                authAData: authX,
                authBData: authY,
                rotatedRefreshA: "RT-s29-ctrl-diffRT-X2",
                rotatedRefreshB: "RT-s29-ctrl-diffRT-Y2",
                accountA: "workspace",
                accountB: "workspace"
            )
            guard case .loaded(let diffRTDoc) = CodexRefreshGuardStore.load(homeDirectory: race.home.path),
                  let diffRTEntry = diffRTDoc.entriesByIdentity[identityKeyA] else {
                preconditionFailure("[§29.2 ctrl diff-rt] guard missing after dual refresh")
            }
            check(race.bothLocksHeld
                  && race.guardAbsentAtBarrier
                  && race.resA["status"] == "ok" && race.resA["posts"] == "1"
                  && race.resB["status"] == "ok" && race.resB["posts"] == "1"
                  && diffRTEntry.unpersistedStop == nil
                  && diffRTEntry.matchesExactBurned(accessDigest: nil, refreshDigest: CodexCredentialPolicy.tokenDigest("RT-s29-ctrl-diffRT-X"))
                  && diffRTEntry.matchesExactBurned(accessDigest: nil, refreshDigest: CodexCredentialPolicy.tokenDigest("RT-s29-ctrl-diffRT-Y")),
                  "[§29.2 ctrl diff-rt] distinct refresh tokens on same account must both refresh and retain both burned chains (A=\(race.resA), B=\(race.resB))")
        }

        // §29.2d Control 3: Unlinked files with NO identity claims (distinct `path:` guard keys) sharing same refresh token -> strictly 1 POST!
        do {
            let claims: [String: Any] = ["iat": now - 9 * 86400, "exp": now + 86400, "jti": "RT-s29-noid-shared"]
            let payload = try JSONSerialization.data(withJSONObject: claims, options: [.sortedKeys]).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
            let noIdJWT = "e30.\(payload).sig"
            let noIdAuth = try JSONSerialization.data(withJSONObject: [
                "auth_mode": "chatgpt",
                "last_refresh": ISO8601DateFormatter().string(from: Date().addingTimeInterval(-9 * 86400)),
                "tokens": ["access_token": noIdJWT, "refresh_token": "RT-s29-noid-shared", "id_token": noIdJWT]
            ], options: [.sortedKeys])
            let race = try await runTwoProcessBarrierRace(
                tag: "no-identity",
                authAData: noIdAuth,
                authBData: noIdAuth,
                rotatedRefreshA: "RT-s29-noid-rot-A",
                rotatedRefreshB: "RT-s29-noid-rot-B",
                accountA: "NONE",
                accountB: "NONE"
            )
            let postsA = Int(race.resA["posts"] ?? "-1") ?? -1
            let postsB = Int(race.resB["posts"] ?? "-1") ?? -1
            let statuses = Set([race.resA["status"] ?? "", race.resB["status"] ?? ""])
            check(race.bothLocksHeld
                  && race.guardAbsentAtBarrier
                  && postsA + postsB == 1
                  && statuses == Set(["ok", "err:refresh_token_reused"]),
                  "[§29.2 no-identity] unlinked path-keyed files sharing same RT must send strictly 1 POST (A=\(race.resA), B=\(race.resB))")

            let noIdWinnerFile = (race.resA["status"] == "ok") ? race.fileA : race.fileB
            let noIdLoserFile = (race.resA["status"] == "ok") ? race.fileB : race.fileA
            let noIdLoserRestart = try await runRestartPollChild(homeDir: race.home.path, authFilePath: noIdLoserFile.path, accountArg: "NONE")
            let noIdWinnerRestart = try await runRestartPollChild(homeDir: race.home.path, authFilePath: noIdWinnerFile.path, accountArg: "NONE")
            var noIdProvider = CodexProvider(homeDirectory: race.home.path, timeoutSeconds: 3)
            noIdProvider.desktopIsRunning = { false }
            noIdProvider.externalCLIIsRunning = { false }
            let noIdLoserCred = AccountCredential(
                id: "s29-noid-loser-reconnect",
                providerId: "codex",
                accountLabel: "unidentified",
                authMethod: .authFile,
                credential: noIdLoserFile.path
            )
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(oauthTokenURL, status: 400, body: #"{"error":{"code":"refresh_token_reused","message":"Reused"}}"#)
            StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
            var noIdReconnectErr: String?
            do {
                _ = try await noIdProvider.fetchUsageForReconnect(with: noIdLoserCred)
            } catch let e as ProviderError {
                noIdReconnectErr = e.code
            }
            check(noIdLoserRestart["ok"] == "false"
                  && noIdLoserRestart["code"] == "refresh_token_reused"
                  && noIdLoserRestart["posts"] == "0"
                  && noIdLoserRestart["gets"] == "0"
                  && noIdWinnerRestart["ok"] == "true"
                  && noIdWinnerRestart["posts"] == "0"
                  && noIdWinnerRestart["gets"] == "1"
                  && noIdReconnectErr == "refresh_token_reused"
                  && StubURLProtocol.requests.isEmpty,
                  "[§29.2 no-identity restart/reconnect] cross-key stale path copy must fail closed with 0 GET / 0 POST on restart poll and reconnect while winner succeeds (loser=\(noIdLoserRestart), winner=\(noIdWinnerRestart), reconnect=\(noIdReconnectErr ?? "ok"))")
        }

        // §29.3: Provider-level reconnect -> poll & saturated read-only probe when compaction newly causes
        // the candidate refresh token to hit overflowFilter.refreshDomain:
        // must persist compaction safely, NEVER report false reconnect/poll success, make 0 OAuth POST,
        // keep old compacted chains & mixed pairs blocked, allow clean post-compaction token, and preserve Account B isolation.
        do {
            func buildSaturatedGuardFixtures() -> (
                doc: CodexRefreshGuardStore.Document,
                rtPostCompactFP: String,
                rtCleanAfterCompact: String,
                atCleanAfterCompact: String,
                compactedOldRT: String
            ) {
                var preFilter = CodexRefreshGuardStore.BurnedChainBloomFilter()
                for i in 0..<640 {
                    let rtHex = CodexCredentialPolicy.tokenDigest("RT-s29-pre-\(i)")
                    let atHex = CodexCredentialPolicy.tokenDigest("AT-s29-pre-\(i)")
                    preFilter.insert(
                        domain: CodexRefreshGuardStore.BurnedChainBloomFilter.refreshDomain,
                        digest16: CodexRefreshGuardStore.ArchivedExactChainTable.digest16(fromHex: rtHex)!
                    )
                    preFilter.insert(
                        domain: CodexRefreshGuardStore.BurnedChainBloomFilter.accessDomain,
                        digest16: CodexRefreshGuardStore.ArchivedExactChainTable.digest16(fromHex: atHex)!
                    )
                }
                var archived = CodexRefreshGuardStore.ArchivedExactChainTable()
                var postFilter = preFilter
                for i in 0..<CodexRefreshGuardStore.maxArchivedExactChainsPerIdentity {
                    let rec = CodexRefreshGuardStore.BurnedChainRecord(
                        refreshTokenDigest: CodexCredentialPolicy.tokenDigest("RT-s29-arch-\(i)"),
                        accessTokenDigest: CodexCredentialPolicy.tokenDigest("AT-s29-arch-\(i)"),
                        accessTokenIssuedAt: Double(now - 7 * 86400 + i)
                    )
                    archived.append(rec, fallbackIssuedAt: Double(now - 7 * 86400))
                    if i < CodexRefreshGuardStore.compactionBatchSize {
                        postFilter.insert(
                            domain: CodexRefreshGuardStore.BurnedChainBloomFilter.refreshDomain,
                            digest16: CodexRefreshGuardStore.ArchivedExactChainTable.digest16(fromHex: rec.refreshTokenDigest)!
                        )
                        postFilter.insert(
                            domain: CodexRefreshGuardStore.BurnedChainBloomFilter.accessDomain,
                            digest16: CodexRefreshGuardStore.ArchivedExactChainTable.digest16(fromHex: rec.accessTokenDigest)!
                        )
                    }
                }
                var recent: [CodexRefreshGuardStore.BurnedChainRecord] = []
                for i in 0..<CodexRefreshGuardStore.maxBurnedChainsPerIdentity {
                    recent.append(CodexRefreshGuardStore.BurnedChainRecord(
                        refreshTokenDigest: CodexCredentialPolicy.tokenDigest("RT-s29-recent-\(i)"),
                        accessTokenDigest: CodexCredentialPolicy.tokenDigest("AT-s29-recent-\(i)"),
                        accessTokenIssuedAt: Double(now - 6 * 86400 + i)
                    ))
                }
                var foundPostFP: String?
                for k in 0..<50_000 {
                    let candidate = "RT-s29-postcompact-fp-\(k)"
                    let hex = CodexCredentialPolicy.tokenDigest(candidate)
                    if !preFilter.mightContain(domain: CodexRefreshGuardStore.BurnedChainBloomFilter.refreshDomain, digestHex: hex),
                       postFilter.mightContain(domain: CodexRefreshGuardStore.BurnedChainBloomFilter.refreshDomain, digestHex: hex) {
                        foundPostFP = candidate
                        break
                    }
                }
                var foundCleanRT: String?
                for k in 0..<2_000 {
                    let candidate = "RT-s29-postcompact-clean-\(k)"
                    let hex = CodexCredentialPolicy.tokenDigest(candidate)
                    if !preFilter.mightContain(domain: CodexRefreshGuardStore.BurnedChainBloomFilter.refreshDomain, digestHex: hex),
                       !postFilter.mightContain(domain: CodexRefreshGuardStore.BurnedChainBloomFilter.refreshDomain, digestHex: hex) {
                        foundCleanRT = candidate
                        break
                    }
                }
                var foundCleanAT: String?
                for k in 0..<2_000 {
                    let candidateJWT = try! jwt(iat: now + 1500, jti: "s29-clean-at-\(k)")
                    let hex = CodexCredentialPolicy.tokenDigest(candidateJWT)
                    if !preFilter.mightContain(domain: CodexRefreshGuardStore.BurnedChainBloomFilter.accessDomain, digestHex: hex),
                       !postFilter.mightContain(domain: CodexRefreshGuardStore.BurnedChainBloomFilter.accessDomain, digestHex: hex) {
                        foundCleanAT = candidateJWT
                        break
                    }
                }
                guard let rtFP = foundPostFP, let rtClean = foundCleanRT, let atClean = foundCleanAT else {
                    preconditionFailure("[§29.3] failed to find deterministic post-compaction FP/clean controls")
                }
                let entry = CodexRefreshGuardStore.Entry(
                    burnedChains: recent,
                    unpersistedStop: nil,
                    archivedExactChains: archived,
                    overflowFilter: preFilter,
                    overflowEvictedCount: 640,
                    compactedIssuedAtFloor: Double(now - 8 * 86400),
                    capacityExceeded: true,
                    verifiedRecoveryChains: []
                )
                return (
                    CodexRefreshGuardStore.Document(schemaVersion: 1, entriesByIdentity: [identityKeyA: entry]),
                    rtFP,
                    rtClean,
                    atClean,
                    "RT-s29-arch-0"
                )
            }

            let fx = buildSaturatedGuardFixtures()

            // 3j-1: Reconnect path (`fetchUsageForReconnect`) -> poll -> restart -> clean control -> mixed-pair -> Account B isolation
            let home1 = root.appendingPathComponent("s29-compact-reconnect-\(UUID().uuidString)")
            let codexDir1 = home1.appendingPathComponent(".codex")
            try fm.createDirectory(at: codexDir1, withIntermediateDirectories: true)
            let authFile1 = codexDir1.appendingPathComponent("auth.json")
            let guardURL1 = CodexRefreshGuardStore.guardFileURL(homeDirectory: home1.path)
            try fm.createDirectory(at: guardURL1.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try CodexCredentialPolicy.writePrivateAuthData(
                try JSONEncoder().encode(fx.doc),
                to: guardURL1,
                homeDirectory: home1.path
            )
            let fpAuthData = try JSONSerialization.data(withJSONObject: [
                "auth_mode": "chatgpt",
                "last_refresh": ISO8601DateFormatter().string(from: Date()),
                "tokens": ["access_token": fx.atCleanAfterCompact, "refresh_token": fx.rtPostCompactFP, "id_token": fx.atCleanAfterCompact, "account_id": "workspace"]
            ], options: [.sortedKeys])
            try fpAuthData.write(to: authFile1)
            let cred1 = AccountCredential(
                id: "s29-compact-cred",
                providerId: "codex",
                accountLabel: "test@example.invalid",
                authMethod: .authFile,
                credential: authFile1.path,
                metadata: ["accountId": "workspace", "workspaceUserId": "user"]
            )
            var provider1 = CodexProvider(homeDirectory: home1.path, timeoutSeconds: 3)
            provider1.desktopIsRunning = { false }
            provider1.externalCLIIsRunning = { false }

            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(oauthTokenURL, status: 400, body: #"{"error":{"code":"refresh_token_reused","message":"Reused"}}"#)
            StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")

            var reconnectErr: String?
            do {
                _ = try await provider1.fetchUsageForReconnect(with: cred1)
            } catch let e as ProviderError {
                reconnectErr = e.code
            }
            guard case .loaded(let afterRecDoc) = CodexRefreshGuardStore.load(homeDirectory: home1.path),
                  let afterRecEntry = afterRecDoc.entriesByIdentity[identityKeyA] else {
                preconditionFailure("[§29.3 reconnect] guard unreadable after compaction throw")
            }
            check(reconnectErr == "refresh_token_reused"
                  && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.isEmpty
                  && StubURLProtocol.requestedURLs.filter { $0 == usageURL }.count == 1
                  && afterRecEntry.overflowEvictedCount == 640 + CodexRefreshGuardStore.compactionBatchSize
                  && !afterRecEntry.isCapacityExceeded
                  && afterRecEntry.verifiedRecoveryChains.isEmpty
                  && afterRecEntry.matchesOverflowFilter(accessDigest: nil, refreshDigest: CodexCredentialPolicy.tokenDigest(fx.rtPostCompactFP)),
                  "[§29.3 reconnect] fetchUsageForReconnect must persist compaction and throw refresh_token_reused (0 OAuth POST) instead of false success (err=\(reconnectErr ?? "ok"))")

            // Follow-up poll, second reconnect, and real OS restart on same post-compaction FP credential -> 0 GET / 0 POST
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(oauthTokenURL, status: 400, body: #"{"error":{"code":"refresh_token_reused","message":"Reused"}}"#)
            StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
            let pollEngine = ProviderEngine(
                credentialStore: AccountCredentialStore(readVaultData: { nil }, writeVaultData: { _ in }),
                providersOverride: [provider1],
                homeDirectory: home1.path,
                snapshotStore: QuotaSnapshotStore.store(homeDirectory: home1.path),
                now: { clock.get() }
            )
            let followUpPoll = await pollEngine.fetchAllResults(for: provider1, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            var secondReconnectErr: String?
            do { _ = try await provider1.fetchUsageForReconnect(with: cred1) } catch let e as ProviderError { secondReconnectErr = e.code }
            let restartFP = try await runRestartPollChild(homeDir: home1.path, authFilePath: authFile1.path, accountArg: "workspace")
            check(followUpPoll.first?.summary?.errorCode == "refresh_token_reused"
                  && secondReconnectErr == "refresh_token_reused"
                  && StubURLProtocol.requests.isEmpty
                  && restartFP["ok"] == "false"
                  && restartFP["code"] == "refresh_token_reused"
                  && restartFP["posts"] == "0"
                  && restartFP["gets"] == "0",
                  "[§29.3 follow-up] post-compaction FP credential must stay blocked across poll, reconnect, and OS restart with 0 GET / 0 POST")

            // Control 1: Clean fresh credential after compaction succeeds immediately (1 GET / 0 OAuth POST)
            let cleanAuthData = try JSONSerialization.data(withJSONObject: [
                "auth_mode": "chatgpt",
                "last_refresh": ISO8601DateFormatter().string(from: Date()),
                "tokens": ["access_token": fx.atCleanAfterCompact, "refresh_token": fx.rtCleanAfterCompact, "id_token": fx.atCleanAfterCompact, "account_id": "workspace"]
            ], options: [.sortedKeys])
            try cleanAuthData.write(to: authFile1)
            let cleanPoll = await pollEngine.fetchAllResults(for: provider1, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            let cleanRestart = try await runRestartPollChild(homeDir: home1.path, authFilePath: authFile1.path, accountArg: "workspace")
            check(cleanPoll.first?.ok == true
                  && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.isEmpty
                  && StubURLProtocol.requestedURLs.filter { $0 == usageURL }.count == 1
                  && cleanRestart["ok"] == "true"
                  && cleanRestart["posts"] == "0"
                  && cleanRestart["gets"] == "1",
                  "[§29.3 ctrl clean] clean refresh token after compaction must succeed on poll and OS restart (0 OAuth POST)")

            // Control 2: Mixed-pair (fresh AT + newly compacted RT-s29-arch-0) stays blocked on reconnect, poll, and OS restart (0 GET / 0 POST)
            let mixedPostCompactAuth = try JSONSerialization.data(withJSONObject: [
                "auth_mode": "chatgpt",
                "last_refresh": ISO8601DateFormatter().string(from: Date()),
                "tokens": ["access_token": fx.atCleanAfterCompact, "refresh_token": fx.compactedOldRT, "id_token": fx.atCleanAfterCompact, "account_id": "workspace"]
            ], options: [.sortedKeys])
            try mixedPostCompactAuth.write(to: authFile1)
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(oauthTokenURL, status: 400, body: #"{"error":{"code":"refresh_token_reused","message":"Reused"}}"#)
            StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
            var mixedErr: String?
            do { _ = try await provider1.fetchUsageForReconnect(with: cred1) } catch let e as ProviderError { mixedErr = e.code }
            let mixedPoll = await pollEngine.fetchAllResults(for: provider1, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            let mixedRestart = try await runRestartPollChild(homeDir: home1.path, authFilePath: authFile1.path, accountArg: "workspace")
            check(mixedErr == "refresh_token_reused"
                  && mixedPoll.first?.summary?.errorCode == "refresh_token_reused"
                  && StubURLProtocol.requests.isEmpty
                  && mixedRestart["ok"] == "false"
                  && mixedRestart["code"] == "refresh_token_reused"
                  && mixedRestart["posts"] == "0"
                  && mixedRestart["gets"] == "0",
                  "[§29.3 ctrl mixed] newly compacted old RT paired with fresh AT must fail closed on reconnect, poll, and OS restart (0 GET / 0 POST)")

            // Control 3: Account B isolation
            let acctBData = try auth(iat: now + 1600, refresh: "RT-s29-acctB-clean", oldHeuristic: false, account: "workspace-B")
            try acctBData.write(to: authFile1)
            let acctBPoll = await pollEngine.fetchAllResults(for: provider1, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            check(acctBPoll.first?.ok == true
                  && acctBPoll.first?.resultAccountId?.lowercased() == "workspace-b"
                  && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.isEmpty
                  && StubURLProtocol.requestedURLs.filter { $0 == usageURL }.count == 1,
                  "[§29.3 ctrl acct-B] Account B must stay unaffected by Account A post-compaction FP")

            // 3j-2: Normal `fetchUsage(with:)` saturated read-only probe path (`commitVerifiedSaturatedRecovery`)
            // also fails closed with `refresh_token_reused` instead of false success when compaction hits FP!
            let home2 = root.appendingPathComponent("s29-compact-probe-\(UUID().uuidString)")
            let codexDir2 = home2.appendingPathComponent(".codex")
            try fm.createDirectory(at: codexDir2, withIntermediateDirectories: true)
            let authFile2 = codexDir2.appendingPathComponent("auth.json")
            let guardURL2 = CodexRefreshGuardStore.guardFileURL(homeDirectory: home2.path)
            try fm.createDirectory(at: guardURL2.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try CodexCredentialPolicy.writePrivateAuthData(
                try JSONEncoder().encode(fx.doc),
                to: guardURL2,
                homeDirectory: home2.path
            )
            try fpAuthData.write(to: authFile2)
            let cred2 = AccountCredential(
                id: "s29-probe-cred",
                providerId: "codex",
                accountLabel: "test@example.invalid",
                authMethod: .authFile,
                credential: authFile2.path,
                metadata: ["accountId": "workspace", "workspaceUserId": "user"]
            )
            var provider2 = CodexProvider(homeDirectory: home2.path, timeoutSeconds: 3)
            provider2.desktopIsRunning = { false }
            provider2.externalCLIIsRunning = { false }
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(oauthTokenURL, status: 400, body: #"{"error":{"code":"refresh_token_reused","message":"Reused"}}"#)
            StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
            var probeErr: String?
            do { _ = try await provider2.fetchUsage(with: cred2) } catch let e as ProviderError { probeErr = e.code }
            var probeFollowUpErr: String?
            do { _ = try await provider2.fetchUsage(with: cred2) } catch let e as ProviderError { probeFollowUpErr = e.code }
            check(probeErr == "refresh_token_reused"
                  && probeFollowUpErr == "refresh_token_reused"
                  && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.isEmpty
                  && StubURLProtocol.requestedURLs.filter { $0 == usageURL }.count == 1,
                  "[§29.3 saturated-probe] normal fetchUsage saturated read-only probe must also fail closed after compaction FP (0 OAuth POST, 1 GET total)")
        }

        // §31.2 #1 & #2 regressions
        try await runSection31HardeningChecks(
            root: root,
            now: now,
            oauthTokenURL: oauthTokenURL,
            usageURL: usageURL
        )

        // §33.2 #1 & #2 regressions
        try await runSection33HardeningChecks(
            root: root,
            now: now,
            oauthTokenURL: oauthTokenURL,
            usageURL: usageURL
        )

        // §35.2 effective-token fingerprinting, id_token-only / layout-move stop preservation, & legacy stop compatibility
        try await runSection35HardeningChecks(
            root: root,
            now: now,
            oauthTokenURL: oauthTokenURL,
            usageURL: usageURL
        )

        // §37.2 stop cleanup admissibility for access/ID identity conflicts & exact-burned tokens under v2:/legacy stops
        try await runSection37HardeningChecks(
            root: root,
            now: now,
            oauthTokenURL: oauthTokenURL,
            usageURL: usageURL
        )

        // §39.2 replacement-scope compacted floor & refreshDomain filter enforcement without blocking accessDomain recovery or other accounts
        try await runSection39HardeningChecks(
            root: root,
            now: now,
            oauthTokenURL: oauthTokenURL,
            usageURL: usageURL
        )

        // §41.2 stop preservation until verified recovery commits atomically across all applicable scopes
        try await runSection41HardeningChecks(
            root: root,
            now: now,
            oauthTokenURL: oauthTokenURL,
            usageURL: usageURL
        )

        // §43.2 locked re-evaluation of all applicable scopes during post-GET commit (no stale pre-GET key list)
        try await runSection43HardeningChecks(
            root: root,
            now: now,
            oauthTokenURL: oauthTokenURL,
            usageURL: usageURL
        )

        // §45.2 post-compaction access-domain Bloom FP consistency across ordinary fetchUsage vs explicit reconnect
        try await runSection45HardeningChecks(
            root: root,
            now: now,
            oauthTokenURL: oauthTokenURL,
            usageURL: usageURL
        )
    }

    static func spawnRaceRestartPoll(homeDir: String, authFilePath: String, accountArg: String) async throws -> [String: String] {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        proc.arguments = ["--race-child-probe", "restart-poll", homeDir, authFilePath, "unused", accountArg]
        var env = ProcessInfo.processInfo.environment
        env.removeValue(forKey: "CODEX_AUTH_FILE")
        env.removeValue(forKey: "CODEX_AUTH_DIR")
        proc.environment = env
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        let (doneStream, doneCont) = AsyncStream<Void>.makeStream()
        proc.terminationHandler = { _ in doneCont.finish() }
        try proc.run()
        for await _ in doneStream {}
        let out = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        check(proc.terminationStatus == 0, "[restart-poll] child exited \(proc.terminationStatus): err=\(err)")
        guard let line = out.split(separator: "\n").first(where: { $0.hasPrefix("RACE_RESTART") }) else {
            return [:]
        }
        var dict: [String: String] = [:]
        for part in line.split(separator: " ").dropFirst() {
            let kv = part.split(separator: "=", maxSplits: 1)
            if kv.count == 2 { dict[String(kv[0])] = String(kv[1]) }
        }
        return dict
    }

    static func runSection31HardeningChecks(
        root: URL,
        now: Int,
        oauthTokenURL: String,
        usageURL: String
    ) async throws {
        let fm = FileManager.default
        let clock = ClockBox()
        let identityKeyA = CodexAccountIdentity(accountId: "workspace", userId: "user").nativeKey!
        func spawnRestartPoll(homeDir: String, authFilePath: String, accountArg: String) async throws -> [String: String] {
            try await spawnRaceRestartPoll(homeDir: homeDir, authFilePath: authFilePath, accountArg: accountArg)
        }

        // 3k (§31.2 #1): Compaction raises compactedIssuedAtFloor past candidate `iat` (`floor_before < iat <= floor_after`).
        // Reconnect and saturated read-only probe must persist compaction and fail closed (0 OAuth POST),
        // without granting a verifiedRecoveryChains exemption; control with `iat > floor_after` succeeds.
        do {
            let floorBefore = Double(now - 8 * 86400)
            let floorAfter = Double(now - 6 * 86400)
            let midCandidateIAT = now - 7 * 86400
            let aboveFloorIAT = now + 1800

            func buildFloorFixtures() -> CodexRefreshGuardStore.Document {
                var archived = CodexRefreshGuardStore.ArchivedExactChainTable()
                for i in 0..<CodexRefreshGuardStore.maxArchivedExactChainsPerIdentity {
                    let iat: Double = i < CodexRefreshGuardStore.compactionBatchSize ? floorAfter : Double(now - 7 * 86400 - 100)
                    let rec = CodexRefreshGuardStore.BurnedChainRecord(
                        refreshTokenDigest: CodexCredentialPolicy.tokenDigest("RT-s31-floor-arch-\(i)"),
                        accessTokenDigest: CodexCredentialPolicy.tokenDigest("AT-s31-floor-arch-\(i)"),
                        accessTokenIssuedAt: iat
                    )
                    archived.append(rec, fallbackIssuedAt: iat)
                }
                var recent: [CodexRefreshGuardStore.BurnedChainRecord] = []
                for i in 0..<CodexRefreshGuardStore.maxBurnedChainsPerIdentity {
                    recent.append(CodexRefreshGuardStore.BurnedChainRecord(
                        refreshTokenDigest: CodexCredentialPolicy.tokenDigest("RT-s31-floor-rec-\(i)"),
                        accessTokenDigest: CodexCredentialPolicy.tokenDigest("AT-s31-floor-rec-\(i)"),
                        accessTokenIssuedAt: Double(now - 5 * 86400 + i)
                    ))
                }
                let entry = CodexRefreshGuardStore.Entry(
                    burnedChains: recent,
                    unpersistedStops: [],
                    archivedExactChains: archived,
                    overflowFilter: nil,
                    overflowEvictedCount: 0,
                    compactedIssuedAtFloor: floorBefore,
                    capacityExceeded: true,
                    verifiedRecoveryChains: []
                )
                return CodexRefreshGuardStore.Document(schemaVersion: 1, entriesByIdentity: [identityKeyA: entry])
            }

            let floorDoc = buildFloorFixtures()

            // 3k-1: Reconnect path on candidate with `floor_before < iat <= floor_after`
            let home1 = root.appendingPathComponent("s31-floor-reconnect-\(UUID().uuidString)")
            let codexDir1 = home1.appendingPathComponent(".codex")
            try fm.createDirectory(at: codexDir1, withIntermediateDirectories: true)
            let authFile1 = codexDir1.appendingPathComponent("auth.json")
            let guardURL1 = CodexRefreshGuardStore.guardFileURL(homeDirectory: home1.path)
            try fm.createDirectory(at: guardURL1.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try CodexCredentialPolicy.writePrivateAuthData(
                try JSONEncoder().encode(floorDoc),
                to: guardURL1,
                homeDirectory: home1.path
            )
            let midAuth = try auth(iat: midCandidateIAT, refresh: "RT-s31-clean-mid-150", oldHeuristic: false)
            try midAuth.write(to: authFile1)
            let cred1 = AccountCredential(
                id: "s31-floor-cred",
                providerId: "codex",
                accountLabel: "test@example.invalid",
                authMethod: .authFile,
                credential: authFile1.path,
                metadata: ["accountId": "workspace", "workspaceUserId": "user"]
            )
            var provider1 = CodexProvider(homeDirectory: home1.path, timeoutSeconds: 3)
            provider1.desktopIsRunning = { false }
            provider1.externalCLIIsRunning = { false }

            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(oauthTokenURL, status: 400, body: #"{"error":{"code":"refresh_token_reused","message":"Reused"}}"#)
            StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")

            var reconnectErr: String?
            do { _ = try await provider1.fetchUsageForReconnect(with: cred1) } catch let e as ProviderError { reconnectErr = e.code }
            guard case .loaded(let afterRecDoc) = CodexRefreshGuardStore.load(homeDirectory: home1.path),
                  let afterRecEntry = afterRecDoc.entriesByIdentity[identityKeyA] else {
                preconditionFailure("[§31 #1 reconnect] guard unreadable after compaction floor throw")
            }
            check(reconnectErr == "refresh_token_reused"
                  && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.isEmpty
                  && StubURLProtocol.requestedURLs.filter { $0 == usageURL }.count == 1
                  && afterRecEntry.compactedIssuedAtFloor == floorAfter
                  && !afterRecEntry.isCapacityExceeded
                  && afterRecEntry.verifiedRecoveryChains.isEmpty,
                  "[§31 #1 reconnect] reconnect must persist raised floor and throw refresh_token_reused instead of registering below-floor exemption (err=\(reconnectErr ?? "ok"), floor=\(afterRecEntry.compactedIssuedAtFloor ?? -1))")

            // Follow-up poll, reconnect, and OS restart all fail closed with 0 GET / 0 POST
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(oauthTokenURL, status: 400, body: #"{"error":{"code":"refresh_token_reused","message":"Reused"}}"#)
            StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
            let engine1 = ProviderEngine(
                credentialStore: AccountCredentialStore(readVaultData: { nil }, writeVaultData: { _ in }),
                providersOverride: [provider1],
                homeDirectory: home1.path,
                snapshotStore: QuotaSnapshotStore.store(homeDirectory: home1.path),
                now: { clock.get() }
            )
            let followPoll = await engine1.fetchAllResults(for: provider1, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            var secondReconnectErr: String?
            do { _ = try await provider1.fetchUsageForReconnect(with: cred1) } catch let e as ProviderError { secondReconnectErr = e.code }
            let restartMid = try await spawnRestartPoll(homeDir: home1.path, authFilePath: authFile1.path, accountArg: "workspace")
            check(followPoll.first?.summary?.errorCode == "refresh_token_reused"
                  && secondReconnectErr == "refresh_token_reused"
                  && StubURLProtocol.requests.isEmpty
                  && restartMid["ok"] == "false"
                  && restartMid["code"] == "refresh_token_reused"
                  && restartMid["posts"] == "0"
                  && restartMid["gets"] == "0",
                  "[§31 #1 follow-up] below-new-floor candidate must stay blocked across poll, reconnect, and OS restart with 0 GET / 0 POST")

            // Control: fresh credential with `iat > floor_after` succeeds on reconnect, poll, and OS restart (0 OAuth POST)
            let aboveAuth = try auth(iat: aboveFloorIAT, refresh: "RT-s31-clean-above-floor", oldHeuristic: false)
            try aboveAuth.write(to: authFile1)
            let aboveReconnect = try await provider1.fetchUsageForReconnect(with: cred1)
            let abovePoll = await engine1.fetchAllResults(for: provider1, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            let aboveRestart = try await spawnRestartPoll(homeDir: home1.path, authFilePath: authFile1.path, accountArg: "workspace")
            check(aboveReconnect.provider == "codex"
                  && abovePoll.first?.ok == true
                  && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.isEmpty
                  && aboveRestart["ok"] == "true"
                  && aboveRestart["posts"] == "0"
                  && aboveRestart["gets"] == "1",
                  "[§31 #1 ctrl above-floor] fresh credential above compacted floor must succeed on reconnect, poll, and OS restart (0 OAuth POST)")

            // Control: Account B unaffected
            let acctBData = try auth(iat: now + 1900, refresh: "RT-s31-floor-acctB", oldHeuristic: false, account: "workspace-B")
            try acctBData.write(to: authFile1)
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
            let acctBPoll = await engine1.fetchAllResults(for: provider1, backgroundAutomatic: true, enforceCodexActiveOnly: true)
            check(acctBPoll.first?.ok == true && acctBPoll.first?.resultAccountId?.lowercased() == "workspace-b",
                  "[§31 #1 ctrl acct-B] Account B remains unaffected")

            // 3k-2: Normal `fetchUsage(with:)` saturated read-only probe path also fails closed on below-new-floor `iat`
            let home2 = root.appendingPathComponent("s31-floor-probe-\(UUID().uuidString)")
            let codexDir2 = home2.appendingPathComponent(".codex")
            try fm.createDirectory(at: codexDir2, withIntermediateDirectories: true)
            let authFile2 = codexDir2.appendingPathComponent("auth.json")
            let guardURL2 = CodexRefreshGuardStore.guardFileURL(homeDirectory: home2.path)
            try fm.createDirectory(at: guardURL2.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try CodexCredentialPolicy.writePrivateAuthData(
                try JSONEncoder().encode(floorDoc),
                to: guardURL2,
                homeDirectory: home2.path
            )
            try midAuth.write(to: authFile2)
            let cred2 = AccountCredential(
                id: "s31-floor-probe-cred",
                providerId: "codex",
                accountLabel: "test@example.invalid",
                authMethod: .authFile,
                credential: authFile2.path,
                metadata: ["accountId": "workspace", "workspaceUserId": "user"]
            )
            var provider2 = CodexProvider(homeDirectory: home2.path, timeoutSeconds: 3)
            provider2.desktopIsRunning = { false }
            provider2.externalCLIIsRunning = { false }
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(oauthTokenURL, status: 400, body: #"{"error":{"code":"refresh_token_reused","message":"Reused"}}"#)
            StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
            var probeErr: String?
            do { _ = try await provider2.fetchUsage(with: cred2) } catch let e as ProviderError { probeErr = e.code }
            var probeErr2: String?
            do { _ = try await provider2.fetchUsage(with: cred2) } catch let e as ProviderError { probeErr2 = e.code }
            check(probeErr == "refresh_token_reused"
                  && probeErr2 == "refresh_token_reused"
                  && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.isEmpty
                  && StubURLProtocol.requestedURLs.filter { $0 == usageURL }.count == 1,
                  "[§31 #1 probe] normal fetchUsage saturated probe must fail closed on below-new-floor candidate (0 OAuth POST, 1 GET)")
        }

        // 3l (§31.2 #2): Two independent auth files for the SAME account (`a.json` & `b.json`, independent RT chains).
        // Credential B dispatching/completing must NEVER clobber Credential A's unresolved persisted stop or let
        // ProviderEngine cache projection fall back to A's stale cached quota snapshot.
        do {
            let savedCodexAuthDir = ProcessInfo.processInfo.environment["CODEX_AUTH_DIR"]
            let savedCodexAuthFile = ProcessInfo.processInfo.environment["CODEX_AUTH_FILE"]
            unsetenv("CODEX_AUTH_DIR")
            unsetenv("CODEX_AUTH_FILE")
            defer {
                if let savedCodexAuthDir { setenv("CODEX_AUTH_DIR", savedCodexAuthDir, 1) } else { unsetenv("CODEX_AUTH_DIR") }
                if let savedCodexAuthFile { setenv("CODEX_AUTH_FILE", savedCodexAuthFile, 1) } else { unsetenv("CODEX_AUTH_FILE") }
            }
            let home = root.appendingPathComponent("s31-multi-stop-\(UUID().uuidString)")
            let dirA = home.appendingPathComponent("cred-a")
            let dirB = home.appendingPathComponent("cred-b")
            try fm.createDirectory(at: dirA, withIntermediateDirectories: true)
            try fm.createDirectory(at: dirB, withIntermediateDirectories: true)
            let fileA = dirA.appendingPathComponent("a.json")
            let fileB = dirB.appendingPathComponent("b.json")

            var provider = CodexProvider(homeDirectory: home.path, timeoutSeconds: 3)
            provider.desktopIsRunning = { false }
            provider.externalCLIIsRunning = { false }

            let credA = AccountCredential(
                id: "s31-cred-A",
                providerId: "codex",
                accountLabel: "test@example.invalid",
                authMethod: .authFile,
                credential: fileA.path,
                metadata: ["accountId": "workspace", "workspaceUserId": "user"]
            )
            let credB = AccountCredential(
                id: "s31-cred-B",
                providerId: "codex",
                accountLabel: "test@example.invalid",
                authMethod: .authFile,
                credential: fileB.path,
                metadata: ["accountId": "workspace", "workspaceUserId": "user"]
            )

            var vaultA: Data?
            let storeA = AccountCredentialStore(readVaultData: { vaultA }, writeVaultData: { vaultA = $0 })
            try storeA.saveCredential(credA)
            var vaultB: Data?
            let storeB = AccountCredentialStore(readVaultData: { vaultB }, writeVaultData: { vaultB = $0 })
            try storeB.saveCredential(credB)

            let sharedSnapshots = QuotaSnapshotStore.store(homeDirectory: home.path)

            // 1. Seed a real cached healthy quota snapshot for A in QuotaSnapshotStore.
            try auth(iat: now + 10, refresh: "RT-s31-A-healthy", oldHeuristic: false).write(to: fileA)
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
            let seedEngineA = ProviderEngine(
                credentialStore: storeA,
                providersOverride: [provider],
                homeDirectory: home.path,
                snapshotStore: sharedSnapshots,
                now: { clock.get() }
            )
            let seedResA = await seedEngineA.fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false)
            check(seedResA.first?.ok == true, "[§31 #2 seed-A] initial healthy quota snapshot for A must cache cleanly")

            // 2. Put A into an unresolved `auth_persist_failed` stop (HTTP 500 ambiguous POST), leaving A's auth file unchanged on disk.
            let staleAuthA = try auth(iat: now - 9 * 86400, refresh: "RT-s31-A-amb", oldHeuristic: true)
            try staleAuthA.write(to: fileA)
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(oauthTokenURL, status: 500, body: #"{"error":"server_error"}"#)
            StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
            let failEngineA = ProviderEngine(
                credentialStore: storeA,
                providersOverride: [provider],
                homeDirectory: home.path,
                snapshotStore: sharedSnapshots,
                now: { clock.get() }
            )
            let failResA = await failEngineA.fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false)
            check(failResA.first?.summary?.errorCode == "auth_persist_failed"
                  && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count == 1,
                  "[§31 #2 stop-A] A enters unresolved auth_persist_failed stop (ok=\(String(describing: failResA.first?.ok)), code=\(failResA.first?.summary?.errorCode ?? "nil"), err=\(failResA.first?.error ?? "nil"), urls=\(StubURLProtocol.requestedURLs))")

            // 3. Now B (independent file & independent RT chain on same account) dispatches OAuth refresh & completes cleanly!
            try auth(iat: now - 9 * 86400, refresh: "RT-s31-B-v1", oldHeuristic: true).write(to: fileB)
            let rotBJWT = try jwt(iat: now + 2000, jti: "RT-s31-B-v2")
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(oauthTokenURL, status: 200, body: #"{"access_token":"\#(rotBJWT)","refresh_token":"RT-s31-B-v2","id_token":"\#(rotBJWT)"}"#)
            StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
            let engineB = ProviderEngine(
                credentialStore: storeB,
                providersOverride: [provider],
                homeDirectory: home.path,
                snapshotStore: sharedSnapshots,
                now: { clock.get() }
            )
            let okResB = await engineB.fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false)
            guard case .loaded(let afterBDoc) = CodexRefreshGuardStore.load(homeDirectory: home.path),
                  let afterBEntry = afterBDoc.entriesByIdentity[identityKeyA] else {
                preconditionFailure("[§31 #2 after-B] guard missing after B completed")
            }
            let fpStaleA = CodexCredentialPolicy.credentialTokenFingerprint(data: staleAuthA)!
            check(okResB.first?.ok == true
                  && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count == 1
                  && afterBEntry.unpersistedStops.count == 1
                  && afterBEntry.unpersistedStops.first?.consumedTokenFingerprint == fpStaleA
                  && afterBEntry.unpersistedStops.first?.suppressCacheProjection == false,
                  "[§31 #2 B-ok] B completing OAuth refresh must keep A's unresolved stop intact on guard (stops=\(afterBEntry.unpersistedStops.count))")

            // 4. Open brand-new restarted engines + same QuotaSnapshotStore (containing stale ok=true for A):
            // cache projection must show A's `auth_persist_failed` error (NEVER stale cached quota), and B must stay healthy!
            let restartA = ProviderEngine(
                credentialStore: storeA,
                providersOverride: [provider],
                homeDirectory: home.path,
                snapshotStore: QuotaSnapshotStore.store(homeDirectory: home.path),
                now: { clock.get() }
            )
            let restartB = ProviderEngine(
                credentialStore: storeB,
                providersOverride: [provider],
                homeDirectory: home.path,
                snapshotStore: QuotaSnapshotStore.store(homeDirectory: home.path),
                now: { clock.get() }
            )
            let cachedSnapA = await restartA.cachedDashboard(ids: ["codex"], spawnBackgroundRefresh: false)
            let cachedSnapB = await restartB.cachedDashboard(ids: ["codex"], spawnBackgroundRefresh: false)
            let cachedA = cachedSnapA.providers.first { $0.id == "codex:cred:\(credA.id)" }
            let cachedB = cachedSnapB.providers.first { $0.id == "codex:cred:\(credB.id)" }
            check(cachedA?.ok == false
                  && cachedA?.summary?.errorCode == "auth_persist_failed"
                  && cachedB?.ok == true,
                  "[§31 #2 restart-cache] cache projection after B success must project A's unresolved error (never stale ok=true quota) and B ok (A=\(cachedA?.summary?.errorCode ?? "nil") ok=\(String(describing: cachedA?.ok)), B ok=\(String(describing: cachedB?.ok)))")

            // Live poll on restarted engines & OS child restart: A fails closed (0 GET / 0 POST), B succeeds (0 POST / 1 GET).
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(oauthTokenURL, status: 400, body: #"{"error":{"code":"refresh_token_reused","message":"Reused"}}"#)
            StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
            let liveA = (await restartA.fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false)).first { $0.id == "codex:cred:\(credA.id)" }
            let liveB = (await restartB.fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false)).first { $0.id == "codex:cred:\(credB.id)" }
            let restartChildA = try await spawnRestartPoll(homeDir: home.path, authFilePath: fileA.path, accountArg: "workspace")
            let restartChildB = try await spawnRestartPoll(homeDir: home.path, authFilePath: fileB.path, accountArg: "workspace")
            check(liveA?.summary?.errorCode == "auth_persist_failed"
                  && liveB?.ok == true
                  && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.isEmpty
                  && StubURLProtocol.requestedURLs.filter { $0 == usageURL }.count == 1
                  && restartChildA["code"] == "auth_persist_failed" && restartChildA["posts"] == "0" && restartChildA["gets"] == "0"
                  && restartChildB["ok"] == "true" && restartChildB["posts"] == "0" && restartChildB["gets"] == "1",
                  "[§31 #2 live/restart] A stays fail-closed while B polls normally across engine and OS restarts")

            // 5. Alternating failure/cancellation controls on B while A stays stopped:
            // (a) B hits definite pre-dispatch offline error -> B rolls back cleanly while stopA remains intact.
            try auth(iat: now - 9 * 86400, refresh: "RT-s31-B-v2", oldHeuristic: true).write(to: fileB)
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.fail(oauthTokenURL) { _ in URLError(.notConnectedToInternet) }
            StubURLProtocol.respond(usageURL, status: 401, body: #"{"error":"unauthorized"}"#)
            let offlineB = await engineB.fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false)
            guard case .loaded(let afterOfflineBDoc) = CodexRefreshGuardStore.load(homeDirectory: home.path),
                  let afterOfflineBEntry = afterOfflineBDoc.entriesByIdentity[identityKeyA] else {
                preconditionFailure("[§31 #2 offline-B] guard missing")
            }
            check(offlineB.first?.summary?.errorCode == "oauth_network_unavailable"
                  && afterOfflineBEntry.unpersistedStops.count == 1
                  && afterOfflineBEntry.unpersistedStops.first?.consumedTokenFingerprint == fpStaleA,
                  "[§31 #2 ctrl B-offline] B pre-dispatch rollback must not touch A's stop (code=\(offlineB.first?.summary?.errorCode ?? "nil"))")

            // (b) B is cancelled mid-flight during held POST returning 500 -> stopB (`suppressCacheProjection=true`) coexists with stopA (`suppressCacheProjection=false`).
            let (postStream, postCont) = AsyncStream<Void>.makeStream()
            let releasePost = DispatchSemaphore(value: 0)
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(oauthTokenURL) { _ in
                defer { postCont.finish() }
                postCont.yield(())
                _ = releasePost.wait(timeout: .now() + 5)
                return (500, #"{"error":"server_error"}"#)
            }
            let cancelEngineB = ProviderEngine(
                credentialStore: storeB,
                providersOverride: [provider],
                homeDirectory: home.path,
                snapshotStore: sharedSnapshots,
                now: { clock.get() }
            )
            let cancelBTask = Task {
                await cancelEngineB.fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false)
            }
            var postIter = postStream.makeAsyncIterator()
            let reachedPost = await postIter.next() != nil
            check(reachedPost, "[§31 #2 ctrl cancel-B] cancelled B flight must reach held OAuth POST")
            cancelBTask.cancel()
            _ = await cancelBTask.value
            releasePost.signal()
            let stopDeadline = Date().addingTimeInterval(2)
            var persistedStopCount = 0
            while Date() < stopDeadline {
                if case .loaded(let d) = CodexRefreshGuardStore.load(homeDirectory: home.path),
                   let count = d.entriesByIdentity[identityKeyA]?.unpersistedStops.count {
                    persistedStopCount = count
                    if count == 2 { break }
                }
                try await Task.sleep(nanoseconds: 25_000_000)
            }
            check(persistedStopCount == 2, "[§31 #2 ctrl cancel-B] guard must retain both stopA and stopB (count=\(persistedStopCount))")

            let cacheADuringSuppressedB = await ProviderEngine(
                credentialStore: storeA,
                providersOverride: [provider],
                homeDirectory: home.path,
                snapshotStore: QuotaSnapshotStore.store(homeDirectory: home.path),
                now: { clock.get() }
            ).cachedDashboard(ids: ["codex"], spawnBackgroundRefresh: false).providers.first { $0.id == "codex:cred:\(credA.id)" }
            let cacheBDuringSuppressedB = await ProviderEngine(
                credentialStore: storeB,
                providersOverride: [provider],
                homeDirectory: home.path,
                snapshotStore: QuotaSnapshotStore.store(homeDirectory: home.path),
                now: { clock.get() }
            ).cachedDashboard(ids: ["codex"], spawnBackgroundRefresh: false).providers.first { $0.id == "codex:cred:\(credB.id)" }
            check(cacheADuringSuppressedB?.summary?.errorCode == "auth_persist_failed"
                  && cacheBDuringSuppressedB?.ok == true,
                  "[§31 #2 ctrl cancel-B] while cancelled B suppresses its own cache projection, A still surfaces its unresolved stop (A=\(cacheADuringSuppressedB?.summary?.errorCode ?? "nil"), B ok=\(String(describing: cacheBDuringSuppressedB?.ok)))")

            // Replace A on disk with genuine new V_new_A -> A recovers cleanly, stopA clears, while stopB stays intact!
            try auth(iat: now + 2500, refresh: "RT-s31-A-vnew", oldHeuristic: false).write(to: fileA)
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
            let recA = await ProviderEngine(
                credentialStore: storeA,
                providersOverride: [provider],
                homeDirectory: home.path,
                snapshotStore: QuotaSnapshotStore.store(homeDirectory: home.path),
                now: { clock.get() }
            ).fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false).first { $0.id == "codex:cred:\(credA.id)" }
            let recB = await ProviderEngine(
                credentialStore: storeB,
                providersOverride: [provider],
                homeDirectory: home.path,
                snapshotStore: QuotaSnapshotStore.store(homeDirectory: home.path),
                now: { clock.get() }
            ).fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false).first { $0.id == "codex:cred:\(credB.id)" }
            check(recA?.ok == true
                  && recB?.summary?.errorCode == "auth_persist_failed"
                  && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.isEmpty
                  && StubURLProtocol.requestedURLs.filter { $0 == usageURL }.count == 1,
                  "[§31 #2 alternating] A replacing auth file recovers while B's independent unresolved stop remains blocked (0 POST / 1 GET)")
        }
    }

    static func runSection33HardeningChecks(
        root: URL,
        now: Int,
        oauthTokenURL: String,
        usageURL: String
    ) async throws {
        let fm = FileManager.default
        let clock = ClockBox()
        let identityKeyA = CodexAccountIdentity(accountId: "workspace", userId: "user").nativeKey!
        let savedCodexAuthDir = ProcessInfo.processInfo.environment["CODEX_AUTH_DIR"]
        let savedCodexAuthFile = ProcessInfo.processInfo.environment["CODEX_AUTH_FILE"]
        unsetenv("CODEX_AUTH_DIR")
        unsetenv("CODEX_AUTH_FILE")
        defer {
            if let savedCodexAuthDir { setenv("CODEX_AUTH_DIR", savedCodexAuthDir, 1) } else { unsetenv("CODEX_AUTH_DIR") }
            if let savedCodexAuthFile { setenv("CODEX_AUTH_FILE", savedCodexAuthFile, 1) } else { unsetenv("CODEX_AUTH_FILE") }
        }

        // 3m (§33.2 #1): 32 active unresolved stops on one identity reject the 33rd new source
        // pre-dispatch (0 OAuth POST) without evicting stop #0; replacing source #31 frees 1 slot cleanly.
        do {
            let home = root.appendingPathComponent("s33-stop-cap-\(UUID().uuidString)")
            try fm.createDirectory(at: home, withIntermediateDirectories: true)
            var provider = CodexProvider(homeDirectory: home.path, timeoutSeconds: 3)
            provider.desktopIsRunning = { false }
            provider.externalCLIIsRunning = { false }
            let sharedSnapshots = QuotaSnapshotStore.store(homeDirectory: home.path)

            var files: [URL] = []
            for i in 0..<CodexRefreshGuardStore.maxUnpersistedStopsPerIdentity {
                let dir = home.appendingPathComponent("src-\(i)")
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                let f = dir.appendingPathComponent("auth-\(i).json")
                try auth(iat: now + 10, refresh: "RT-s33-cap-\(i)", oldHeuristic: false).write(to: f)
                files.append(f)
            }
            let cred1 = AccountCredential(
                id: "s33-cap-cred-0",
                providerId: "codex",
                accountLabel: "test@example.invalid",
                authMethod: .authFile,
                credential: files[0].path,
                metadata: ["accountId": "workspace", "workspaceUserId": "user"]
            )
            var vault1: Data?
            let store1 = AccountCredentialStore(readVaultData: { vault1 }, writeVaultData: { vault1 = $0 })
            try store1.saveCredential(cred1)

            // Seed healthy cached quota snapshot for source #0 before putting all 32 sources into unresolved stops.
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
            let seedRes1 = await ProviderEngine(
                credentialStore: store1,
                providersOverride: [provider],
                homeDirectory: home.path,
                snapshotStore: sharedSnapshots,
                now: { clock.get() }
            ).fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false)
            check(seedRes1.first?.ok == true, "[§33 #1 seed] initial healthy snapshot for source #0 cached")

            // Now put all 32 files into published unresolved `auth_persist_failed` stops.
            for i in 0..<CodexRefreshGuardStore.maxUnpersistedStopsPerIdentity {
                let d = try auth(iat: now - 9 * 86400, refresh: "RT-s33-cap-stop-\(i)", oldHeuristic: true)
                try d.write(to: files[i])
                let fp = CodexCredentialPolicy.credentialTokenFingerprint(data: d)!
                let c = CodexRefreshGuardStore.BurnedChainRecord(
                    refreshTokenDigest: CodexCredentialPolicy.tokenDigest("RT-s33-cap-stop-\(i)"),
                    accessTokenDigest: CodexCredentialPolicy.tokenDigest(try accessToken(fromAuthData: d)),
                    accessTokenIssuedAt: Double(now - 9 * 86400)
                )
                _ = try CodexRefreshGuardStore.recordInFlightDispatch(
                    homeDirectory: home.path,
                    identityKey: identityKeyA,
                    chain: c,
                    consumedPath: files[i].path,
                    consumedTokenFingerprint: fp,
                    credentialTokenFingerprints: [fp]
                )
                CodexRefreshGuardStore.updateUnpersistedStop(
                    homeDirectory: home.path,
                    identityKey: identityKeyA,
                    consumedPath: files[i].path,
                    consumedTokenFingerprint: fp,
                    credentialTokenFingerprints: [fp],
                    burnedChain: c,
                    errorCode: "auth_persist_failed",
                    errorMessage: "Unresolved stop \(i)",
                    suppressCacheProjection: false
                )
            }

            // 33rd independent source polls via ProviderEngine -> must fail closed BEFORE OAuth POST (0 POST / 0 GET).
            let dir33 = home.appendingPathComponent("src-32")
            try fm.createDirectory(at: dir33, withIntermediateDirectories: true)
            let file33 = dir33.appendingPathComponent("auth-32.json")
            let auth33 = try auth(iat: now - 9 * 86400, refresh: "RT-s33-cap-32", oldHeuristic: true)
            try auth33.write(to: file33)
            let cred33 = AccountCredential(
                id: "s33-cap-cred-32",
                providerId: "codex",
                accountLabel: "test@example.invalid",
                authMethod: .authFile,
                credential: file33.path,
                metadata: ["accountId": "workspace", "workspaceUserId": "user"]
            )
            var vault33: Data?
            let store33 = AccountCredentialStore(readVaultData: { vault33 }, writeVaultData: { vault33 = $0 })
            try store33.saveCredential(cred33)
            let rot33JWT = try jwt(iat: now + 3100, jti: "RT-s33-cap-32-rot")
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(oauthTokenURL, status: 200, body: #"{"access_token":"\#(rot33JWT)","refresh_token":"RT-s33-cap-32-rot","id_token":"\#(rot33JWT)"}"#)
            StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")

            let engine33 = ProviderEngine(
                credentialStore: store33,
                providersOverride: [provider],
                homeDirectory: home.path,
                snapshotStore: QuotaSnapshotStore.store(homeDirectory: home.path),
                now: { clock.get() }
            )
            let res33 = (await engine33.fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false))
                .first { $0.id == "codex:cred:\(cred33.id)" }
            guard case .loaded(let after33Doc) = CodexRefreshGuardStore.load(homeDirectory: home.path),
                  let after33Entry = after33Doc.entriesByIdentity[identityKeyA] else {
                preconditionFailure("[§33 #1 after-33] guard missing")
            }
            let rt33Digest = CodexCredentialPolicy.tokenDigest("RT-s33-cap-32")
            check(res33?.summary?.errorCode == "auth_persist_failed"
                  && StubURLProtocol.requests.isEmpty
                  && after33Entry.unpersistedStops.count == CodexRefreshGuardStore.maxUnpersistedStopsPerIdentity
                  && !after33Entry.matchesExactBurned(accessDigest: nil, refreshDigest: rt33Digest),
                  "[§33 #1 reject-33] 33rd source must fail closed pre-POST with all 32 stops intact (code=\(res33?.summary?.errorCode ?? "nil"), reqs=\(StubURLProtocol.requests.count), stops=\(after33Entry.unpersistedStops.count))")

            // Reloaded cache projection, live poll, and OS child restart on source #0 still report auth_persist_failed (0 POST / 0 GET).
            let restart1 = ProviderEngine(
                credentialStore: store1,
                providersOverride: [provider],
                homeDirectory: home.path,
                snapshotStore: QuotaSnapshotStore.store(homeDirectory: home.path),
                now: { clock.get() }
            )
            let cache1 = (await restart1.cachedDashboard(ids: ["codex"], spawnBackgroundRefresh: false))
                .providers.first { $0.id == "codex:cred:\(cred1.id)" }
            let live1 = (await restart1.fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false))
                .first { $0.id == "codex:cred:\(cred1.id)" }
            let child1 = try await spawnRaceRestartPoll(homeDir: home.path, authFilePath: files[0].path, accountArg: "workspace")
            check(cache1?.ok == false && cache1?.summary?.errorCode == "auth_persist_failed"
                  && live1?.summary?.errorCode == "auth_persist_failed"
                  && StubURLProtocol.requests.isEmpty
                  && child1["code"] == "auth_persist_failed" && child1["posts"] == "0" && child1["gets"] == "0",
                  "[§33 #1 source0-intact] source #0 stop survives across reload, live poll, and OS restart after 33rd rejection")

            // Control: genuinely replacing source #31 frees 1 slot -> source #32 dispatches, completes, and source #0 stays stopped.
            try auth(iat: now + 3200, refresh: "RT-s33-cap-31-replaced", oldHeuristic: false).write(to: files[31])
            let ctrl33 = (await engine33.fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false))
                .first { $0.id == "codex:cred:\(cred33.id)" }
            guard case .loaded(let afterCtrlDoc) = CodexRefreshGuardStore.load(homeDirectory: home.path),
                  let afterCtrlEntry = afterCtrlDoc.entriesByIdentity[identityKeyA] else {
                preconditionFailure("[§33 #1 ctrl] guard missing")
            }
            let cache1AfterCtrl = (await restart1.cachedDashboard(ids: ["codex"], spawnBackgroundRefresh: false))
                .providers.first { $0.id == "codex:cred:\(cred1.id)" }
            check(ctrl33?.ok == true
                  && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count == 1
                  && StubURLProtocol.requestedURLs.filter { $0 == usageURL }.count == 1
                  && afterCtrlEntry.unpersistedStops.count == 31
                  && cache1AfterCtrl?.summary?.errorCode == "auth_persist_failed",
                  "[§33 #1 ctrl free-slot] replacing source #31 frees 1 slot so source #32 succeeds while source #0 stays stopped")
        }

        // 3n (§33.2 #2): Temporarily missing or corrupt auth file A while source B succeeds must NOT erase A's
        // unresolved stop; restoring exact bytes keeps A's error stop on cache projection, live poll, and OS restart.
        // Control: genuinely replacing A with valid new credential clears ONLY stop A while stop C stays intact.
        do {
            let home = root.appendingPathComponent("s33-unreadable-\(UUID().uuidString)")
            let dirA = home.appendingPathComponent("cred-a")
            let dirB = home.appendingPathComponent("cred-b")
            let dirC = home.appendingPathComponent("cred-c")
            try fm.createDirectory(at: dirA, withIntermediateDirectories: true)
            try fm.createDirectory(at: dirB, withIntermediateDirectories: true)
            try fm.createDirectory(at: dirC, withIntermediateDirectories: true)
            let fileA = dirA.appendingPathComponent("a.json")
            let fileB = dirB.appendingPathComponent("b.json")
            let fileC = dirC.appendingPathComponent("c.json")

            var provider = CodexProvider(homeDirectory: home.path, timeoutSeconds: 3)
            provider.desktopIsRunning = { false }
            provider.externalCLIIsRunning = { false }
            let sharedSnapshots = QuotaSnapshotStore.store(homeDirectory: home.path)

            func cred(id: String, path: String) -> AccountCredential {
                AccountCredential(
                    id: id,
                    providerId: "codex",
                    accountLabel: "test@example.invalid",
                    authMethod: .authFile,
                    credential: path,
                    metadata: ["accountId": "workspace", "workspaceUserId": "user"]
                )
            }
            let credA = cred(id: "s33-u-A", path: fileA.path)
            let credB = cred(id: "s33-u-B", path: fileB.path)
            let credC = cred(id: "s33-u-C", path: fileC.path)
            var vA: Data?; let storeA = AccountCredentialStore(readVaultData: { vA }, writeVaultData: { vA = $0 }); try storeA.saveCredential(credA)
            var vB: Data?; let storeB = AccountCredentialStore(readVaultData: { vB }, writeVaultData: { vB = $0 }); try storeB.saveCredential(credB)
            var vC: Data?; let storeC = AccountCredentialStore(readVaultData: { vC }, writeVaultData: { vC = $0 }); try storeC.saveCredential(credC)

            // Seed healthy cached quota for A so stale fallback would be visible if stop A were lost.
            try auth(iat: now + 20, refresh: "RT-s33-u-A-healthy", oldHeuristic: false).write(to: fileA)
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
            let liveEngineA = ProviderEngine(
                credentialStore: storeA,
                providersOverride: [provider],
                homeDirectory: home.path,
                snapshotStore: sharedSnapshots,
                now: { clock.get() }
            )
            let seedA = await liveEngineA.fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false)
            check(seedA.first?.ok == true, "[§33 #2 seed-A] cached ok=true snapshot seeded for A")

            // Put A and C into unresolved `auth_persist_failed` stops via ambiguous 500 OAuth POST.
            let staleAuthA = try auth(iat: now - 9 * 86400, refresh: "RT-s33-u-A-amb", oldHeuristic: true)
            let staleAuthC = try auth(iat: now - 9 * 86400, refresh: "RT-s33-u-C-amb", oldHeuristic: true)
            try staleAuthA.write(to: fileA)
            try staleAuthC.write(to: fileC)
            let fpA = CodexCredentialPolicy.credentialTokenFingerprint(data: staleAuthA)!
            let fpC = CodexCredentialPolicy.credentialTokenFingerprint(data: staleAuthC)!
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(oauthTokenURL, status: 500, body: #"{"error":"server_error"}"#)
            let stopA = await liveEngineA.fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false)
            let liveEngineC = ProviderEngine(
                credentialStore: storeC,
                providersOverride: [provider],
                homeDirectory: home.path,
                snapshotStore: sharedSnapshots,
                now: { clock.get() }
            )
            let stopC = await liveEngineC.fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false)
            check(stopA.first?.summary?.errorCode == "auth_persist_failed"
                  && stopC.first?.summary?.errorCode == "auth_persist_failed",
                  "[§33 #2 setup] both A and C entered unresolved auth_persist_failed stops")

            // Phase 1: Temporarily move A aside (missing) while B completes OAuth refresh cleanly, then restore exact bytes of A.
            let asideA = home.appendingPathComponent("a.aside")
            try fm.moveItem(at: fileA, to: asideA)
            // Also verify direct clearUnpersistedStop under guard lock refuses to clear A while missing or unchanged.
            CodexRefreshGuardStore.clearUnpersistedStop(
                homeDirectory: home.path,
                identityKey: identityKeyA,
                consumedPath: fileA.path,
                consumedTokenFingerprint: fpA
            )
            try auth(iat: now - 9 * 86400, refresh: "RT-s33-u-B-v1", oldHeuristic: true).write(to: fileB)
            let rotB1 = try jwt(iat: now + 3300, jti: "RT-s33-u-B-v2")
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(oauthTokenURL, status: 200, body: #"{"access_token":"\#(rotB1)","refresh_token":"RT-s33-u-B-v2","id_token":"\#(rotB1)"}"#)
            StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
            let engineB = ProviderEngine(
                credentialStore: storeB,
                providersOverride: [provider],
                homeDirectory: home.path,
                snapshotStore: sharedSnapshots,
                now: { clock.get() }
            )
            let resB1 = await engineB.fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false)
            try fm.moveItem(at: asideA, to: fileA)

            // Phase 2: Temporarily corrupt A with unparseable JSON while B polls cleanly again, then restore exact bytes of A.
            try Data("{corrupt".utf8).write(to: fileA)
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
            let resB2 = await engineB.fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false)
            try staleAuthA.write(to: fileA)
            // Direct stale clear while unchanged must remain a no-op under guard lock.
            CodexRefreshGuardStore.clearUnpersistedStop(
                homeDirectory: home.path,
                identityKey: identityKeyA,
                consumedPath: fileA.path,
                consumedTokenFingerprint: fpA
            )

            guard case .loaded(let afterUnreadableDoc) = CodexRefreshGuardStore.load(homeDirectory: home.path),
                  let afterUnreadableEntry = afterUnreadableDoc.entriesByIdentity[identityKeyA] else {
                preconditionFailure("[§33 #2 after-unreadable] guard missing")
            }
            let liveCacheA = (await liveEngineA.cachedDashboard(ids: ["codex"], spawnBackgroundRefresh: false))
                .providers.first { $0.id == "codex:cred:\(credA.id)" }
            let restartA = ProviderEngine(
                credentialStore: storeA,
                providersOverride: [provider],
                homeDirectory: home.path,
                snapshotStore: QuotaSnapshotStore.store(homeDirectory: home.path),
                now: { clock.get() }
            )
            let restartCacheA = (await restartA.cachedDashboard(ids: ["codex"], spawnBackgroundRefresh: false))
                .providers.first { $0.id == "codex:cred:\(credA.id)" }
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(oauthTokenURL, status: 400, body: #"{"error":{"code":"refresh_token_reused","message":"Reused"}}"#)
            StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
            let livePollA = (await restartA.fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false))
                .first { $0.id == "codex:cred:\(credA.id)" }
            let childA = try await spawnRaceRestartPoll(homeDir: home.path, authFilePath: fileA.path, accountArg: "workspace")
            check(resB1.first?.ok == true && resB2.first?.ok == true
                  && afterUnreadableEntry.unpersistedStops.count == 2
                  && liveCacheA?.summary?.errorCode == "auth_persist_failed"
                  && restartCacheA?.ok == false && restartCacheA?.summary?.errorCode == "auth_persist_failed"
                  && livePollA?.summary?.errorCode == "auth_persist_failed"
                  && StubURLProtocol.requests.isEmpty
                  && childA["code"] == "auth_persist_failed" && childA["posts"] == "0" && childA["gets"] == "0",
                  "[§33 #2 restored-A] A restored with exact bytes must still surface auth_persist_failed across cache, live poll, and OS restart (liveCache=\(liveCacheA?.summary?.errorCode ?? "nil"), restartCache=\(restartCacheA?.summary?.errorCode ?? "nil"))")

            // Control: replacing A with genuinely new valid credentials recovers A and clears ONLY stop A (stop C stays intact!).
            try auth(iat: now + 3500, refresh: "RT-s33-u-A-new", oldHeuristic: false).write(to: fileA)
            let ctrlPollA = (await restartA.fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false))
                .first { $0.id == "codex:cred:\(credA.id)" }
            let ctrlPollC = (await ProviderEngine(
                credentialStore: storeC,
                providersOverride: [provider],
                homeDirectory: home.path,
                snapshotStore: QuotaSnapshotStore.store(homeDirectory: home.path),
                now: { clock.get() }
            ).fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false))
                .first { $0.id == "codex:cred:\(credC.id)" }
            guard case .loaded(let afterCtrlDoc) = CodexRefreshGuardStore.load(homeDirectory: home.path),
                  let afterCtrlEntry = afterCtrlDoc.entriesByIdentity[identityKeyA] else {
                preconditionFailure("[§33 #2 ctrl] guard missing")
            }
            check(ctrlPollA?.ok == true
                  && ctrlPollC?.summary?.errorCode == "auth_persist_failed"
                  && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.isEmpty
                  && StubURLProtocol.requestedURLs.filter { $0 == usageURL }.count == 1
                  && afterCtrlEntry.unpersistedStops.count == 1
                  && afterCtrlEntry.unpersistedStops.first?.consumedTokenFingerprint == fpC,
                  "[§33 #2 ctrl replace-A] genuine replacement clears ONLY stop A while stop C stays blocked (0 POST / 1 GET)")
        }
    }

    static func runSection35HardeningChecks(
        root: URL,
        now: Int,
        oauthTokenURL: String,
        usageURL: String
    ) async throws {
        let fm = FileManager.default
        let clock = ClockBox()
        let identityKey = CodexAccountIdentity(accountId: "workspace", userId: "user").nativeKey!
        let savedCodexAuthDir = ProcessInfo.processInfo.environment["CODEX_AUTH_DIR"]
        let savedCodexAuthFile = ProcessInfo.processInfo.environment["CODEX_AUTH_FILE"]
        unsetenv("CODEX_AUTH_DIR")
        unsetenv("CODEX_AUTH_FILE")
        defer {
            if let savedCodexAuthDir { setenv("CODEX_AUTH_DIR", savedCodexAuthDir, 1) } else { unsetenv("CODEX_AUTH_DIR") }
            if let savedCodexAuthFile { setenv("CODEX_AUTH_FILE", savedCodexAuthFile, 1) } else { unsetenv("CODEX_AUTH_FILE") }
        }

        // 3o (§35.2): Valid JSON missing access_token (`id_token`-only) or moving identical tokens
        // between nested `tokens` and top-level flat MUST retain active stops (and legacy pre-v2 stops)
        // across cleanup/recovery, while replacing A with a genuinely new credential clears ONLY stop A.
        let home = root.appendingPathComponent("s35-fp-\(UUID().uuidString)")
        let dirA = home.appendingPathComponent("cred-a")
        let dirB = home.appendingPathComponent("cred-b")
        let dirC = home.appendingPathComponent("cred-c")
        try fm.createDirectory(at: dirA, withIntermediateDirectories: true)
        try fm.createDirectory(at: dirB, withIntermediateDirectories: true)
        try fm.createDirectory(at: dirC, withIntermediateDirectories: true)
        let fileA = dirA.appendingPathComponent("a.json")
        let fileB = dirB.appendingPathComponent("b.json")
        let fileC = dirC.appendingPathComponent("c.json")

        var provider = CodexProvider(homeDirectory: home.path, timeoutSeconds: 3)
        provider.desktopIsRunning = { false }
        provider.externalCLIIsRunning = { false }
        let sharedSnapshots = QuotaSnapshotStore.store(homeDirectory: home.path)

        func makeCred(id: String, path: String) -> AccountCredential {
            AccountCredential(
                id: id,
                providerId: "codex",
                accountLabel: "test@example.invalid",
                authMethod: .authFile,
                credential: path,
                metadata: ["accountId": "workspace", "workspaceUserId": "user"]
            )
        }
        let credA = makeCred(id: "s35-A", path: fileA.path)
        let credB = makeCred(id: "s35-B", path: fileB.path)
        let credC = makeCred(id: "s35-C", path: fileC.path)
        var vA: Data?; let storeA = AccountCredentialStore(readVaultData: { vA }, writeVaultData: { vA = $0 }); try storeA.saveCredential(credA)
        var vB: Data?; let storeB = AccountCredentialStore(readVaultData: { vB }, writeVaultData: { vB = $0 }); try storeB.saveCredential(credB)
        var vC: Data?; let storeC = AccountCredentialStore(readVaultData: { vC }, writeVaultData: { vC = $0 }); try storeC.saveCredential(credC)

        // Seed healthy cached snapshot for A so any dropped stop would fall back to stale ok=true cache.
        try auth(iat: now + 20, refresh: "RT-s35-A-healthy", oldHeuristic: false).write(to: fileA)
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
        let engineA = ProviderEngine(
            credentialStore: storeA,
            providersOverride: [provider],
            homeDirectory: home.path,
            snapshotStore: sharedSnapshots,
            now: { clock.get() }
        )
        let seedA = await engineA.fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false)
        check(seedA.first?.ok == true, "[§35 seed-A] cached ok=true snapshot seeded for A")

        // Put A and C into unresolved `auth_persist_failed` stops via ambiguous 500 OAuth POST.
        let staleAuthA = try auth(iat: now - 9 * 86400, refresh: "RT-s35-A-amb", oldHeuristic: true)
        let staleAuthC = try auth(iat: now - 9 * 86400, refresh: "RT-s35-C-amb", oldHeuristic: true)
        try staleAuthA.write(to: fileA)
        try staleAuthC.write(to: fileC)
        let fpA = CodexCredentialPolicy.credentialTokenFingerprint(data: staleAuthA)!
        let fpC = CodexCredentialPolicy.credentialTokenFingerprint(data: staleAuthC)!
        let atA = try accessToken(fromAuthData: staleAuthA)
        let atDigestA = CodexCredentialPolicy.tokenDigest(atA)
        let rtDigestA = CodexCredentialPolicy.tokenDigest("RT-s35-A-amb")

        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        StubURLProtocol.respond(oauthTokenURL, status: 500, body: #"{"error":"server_error"}"#)
        let stopA = await engineA.fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false)
        let engineC = ProviderEngine(
            credentialStore: storeC,
            providersOverride: [provider],
            homeDirectory: home.path,
            snapshotStore: QuotaSnapshotStore.store(homeDirectory: home.path),
            now: { clock.get() }
        )
        let stopC = await engineC.fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false)
        check(stopA.first?.summary?.errorCode == "auth_persist_failed"
              && stopC.first?.summary?.errorCode == "auth_persist_failed"
              && fpA.hasPrefix(CodexCredentialPolicy.effectiveTokenFingerprintPrefix),
              "[§35 setup] A and C entered published auth_persist_failed stops with v2: fingerprint")

        let engineB = ProviderEngine(
            credentialStore: storeB,
            providersOverride: [provider],
            homeDirectory: home.path,
            snapshotStore: sharedSnapshots,
            now: { clock.get() }
        )
        let flatSameA = try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt",
            "last_refresh": ISO8601DateFormatter().string(from: Date().addingTimeInterval(-9 * 86400)),
            "access_token": atA,
            "refresh_token": "RT-s35-A-amb",
            "id_token": atA,
            "account_id": "workspace"
        ], options: [.sortedKeys])
        let idOnlyA = try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt",
            "tokens": [
                "id_token": atA,
                "account_id": "workspace"
            ]
        ], options: [.sortedKeys])
        let idStrippedA = try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt",
            "last_refresh": ISO8601DateFormatter().string(from: Date().addingTimeInterval(-9 * 86400)),
            "tokens": [
                "access_token": atA,
                "refresh_token": "RT-s35-A-amb",
                "account_id": "workspace"
            ]
        ], options: [.sortedKeys])

        // Phase 1: Valid JSON containing ONLY `id_token` (`CodexProvider` -> `missing_tokens`) while B succeeds (`GET 200 OK`).
        try idOnlyA.write(to: fileA)
        var idOnlyErrCode: String?
        do { _ = try provider.loadCredentials(from: fileA.path) } catch let e as ProviderError { idOnlyErrCode = e.code }
        try auth(iat: now + 3300, refresh: "RT-s35-B-ok", oldHeuristic: false).write(to: fileB)
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
        let resBIdOnly = await engineB.fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false)
        CodexRefreshGuardStore.clearUnpersistedStop(
            homeDirectory: home.path,
            identityKey: identityKey,
            consumedPath: fileA.path,
            consumedTokenFingerprint: fpA
        )
        let cacheDuringIdOnly = (await engineA.cachedDashboard(ids: ["codex"], spawnBackgroundRefresh: false))
            .providers.first { $0.id == "codex:cred:\(credA.id)" }
        try staleAuthA.write(to: fileA)
        let restartA = ProviderEngine(
            credentialStore: storeA,
            providersOverride: [provider],
            homeDirectory: home.path,
            snapshotStore: QuotaSnapshotStore.store(homeDirectory: home.path),
            now: { clock.get() }
        )
        let cacheAfterIdOnlyRestore = (await restartA.cachedDashboard(ids: ["codex"], spawnBackgroundRefresh: false))
            .providers.first { $0.id == "codex:cred:\(credA.id)" }
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        StubURLProtocol.respond(oauthTokenURL, status: 400, body: #"{"error":{"code":"refresh_token_reused","message":"Reused"}}"#)
        StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
        let liveAfterIdOnlyRestore = (await restartA.fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false))
            .first { $0.id == "codex:cred:\(credA.id)" }
        let childAfterIdOnly = try await spawnRaceRestartPoll(homeDir: home.path, authFilePath: fileA.path, accountArg: "workspace")
        guard case .loaded(let afterIdOnlyDoc) = CodexRefreshGuardStore.load(homeDirectory: home.path),
              let afterIdOnlyEntry = afterIdOnlyDoc.entriesByIdentity[identityKey] else {
            preconditionFailure("[§35 id-only] guard missing")
        }
        check(idOnlyErrCode == "missing_tokens"
              && resBIdOnly.first?.ok == true
              && cacheDuringIdOnly?.summary?.errorCode == "auth_persist_failed"
              && cacheAfterIdOnlyRestore?.summary?.errorCode == "auth_persist_failed"
              && liveAfterIdOnlyRestore?.summary?.errorCode == "auth_persist_failed"
              && StubURLProtocol.requests.isEmpty
              && childAfterIdOnly["code"] == "auth_persist_failed" && childAfterIdOnly["posts"] == "0" && childAfterIdOnly["gets"] == "0"
              && afterIdOnlyEntry.unpersistedStops.count == 2
              && afterIdOnlyEntry.matchesExactBurned(accessDigest: atDigestA, refreshDigest: rtDigestA),
              "[§35 id-only] JSON with only id_token retains stop A across cleanup, cache, live poll, and OS restart (0 POST / 0 GET)")

        // Phase 2: Moving identical tokens from nested `tokens` to top-level flat retains stop A on BOTH flat layout and restored nested layout.
        try flatSameA.write(to: fileA)
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
        let resBFlat = await engineB.fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false)
        CodexRefreshGuardStore.clearUnpersistedStop(
            homeDirectory: home.path,
            identityKey: identityKey,
            consumedPath: fileA.path,
            consumedTokenFingerprint: fpA
        )
        let flatRestartA = ProviderEngine(
            credentialStore: storeA,
            providersOverride: [provider],
            homeDirectory: home.path,
            snapshotStore: QuotaSnapshotStore.store(homeDirectory: home.path),
            now: { clock.get() }
        )
        let cacheFlatA = (await flatRestartA.cachedDashboard(ids: ["codex"], spawnBackgroundRefresh: false))
            .providers.first { $0.id == "codex:cred:\(credA.id)" }
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        StubURLProtocol.respond(oauthTokenURL, status: 400, body: #"{"error":{"code":"refresh_token_reused","message":"Reused"}}"#)
        StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
        let liveFlatA = (await flatRestartA.fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false))
            .first { $0.id == "codex:cred:\(credA.id)" }
        try staleAuthA.write(to: fileA)
        let liveFlatRestoredA = (await flatRestartA.fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false))
            .first { $0.id == "codex:cred:\(credA.id)" }
        let childAfterFlat = try await spawnRaceRestartPoll(homeDir: home.path, authFilePath: fileA.path, accountArg: "workspace")
        guard case .loaded(let afterFlatDoc) = CodexRefreshGuardStore.load(homeDirectory: home.path),
              let afterFlatEntry = afterFlatDoc.entriesByIdentity[identityKey] else {
            preconditionFailure("[§35 flat-move] guard missing")
        }
        check(resBFlat.first?.ok == true
              && cacheFlatA?.summary?.errorCode == "auth_persist_failed"
              && liveFlatA?.summary?.errorCode == "auth_persist_failed"
              && liveFlatRestoredA?.summary?.errorCode == "auth_persist_failed"
              && StubURLProtocol.requests.isEmpty
              && childAfterFlat["code"] == "auth_persist_failed" && childAfterFlat["posts"] == "0" && childAfterFlat["gets"] == "0"
              && afterFlatEntry.unpersistedStops.count == 2
              && afterFlatEntry.matchesExactBurned(accessDigest: atDigestA, refreshDigest: rtDigestA),
              "[§35 layout-move] nested->flat same tokens keep stop A across cleanup, cache, live poll, and OS restart")

        // Phase 3: Legacy pre-v2 positional persisted fingerprint compatibility (unchanged, id_token-only, flat rewrite, id_token-stripped).
        let legacyFPA = CodexCredentialPolicy.legacyPositionalTokenFingerprint(data: staleAuthA)!
        var legacyDoc = afterFlatDoc
        var legacyEntry = afterFlatEntry
        legacyEntry.unpersistedStops = legacyEntry.unpersistedStops.map { stop in
            guard stop.consumedPath == fileA.path else { return stop }
            var copy = stop
            copy.consumedTokenFingerprint = legacyFPA
            copy.credentialTokenFingerprints = [legacyFPA]
            return copy
        }
        legacyDoc.entriesByIdentity[identityKey] = legacyEntry
        let legacyData = try JSONEncoder().encode(legacyDoc)
        try legacyData.write(to: CodexRefreshGuardStore.guardFileURL(homeDirectory: home.path), options: [.atomic])
        for (label, bytes) in [("nested", staleAuthA), ("id_only", idOnlyA), ("flat", flatSameA), ("id_stripped", idStrippedA)] {
            try bytes.write(to: fileA)
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
            let _ = await engineB.fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false)
            let legacyEngineA = ProviderEngine(
                credentialStore: storeA,
                providersOverride: [provider],
                homeDirectory: home.path,
                snapshotStore: QuotaSnapshotStore.store(homeDirectory: home.path),
                now: { clock.get() }
            )
            let legacyCache = (await legacyEngineA.cachedDashboard(ids: ["codex"], spawnBackgroundRefresh: false))
                .providers.first { $0.id == "codex:cred:\(credA.id)" }
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(oauthTokenURL, status: 400, body: #"{"error":{"code":"refresh_token_reused","message":"Reused"}}"#)
            StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
            let legacyLive = (await legacyEngineA.fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false))
                .first { $0.id == "codex:cred:\(credA.id)" }
            let expectedStopCount: Bool = {
                guard case .loaded(let d) = CodexRefreshGuardStore.load(homeDirectory: home.path),
                      let e = d.entriesByIdentity[identityKey] else { return false }
                return e.unpersistedStops.count == 2 && e.matchesExactBurned(accessDigest: atDigestA, refreshDigest: rtDigestA)
            }()
            check(legacyCache?.summary?.errorCode == "auth_persist_failed"
                  && (label == "id_only" || (legacyLive?.summary?.errorCode == "auth_persist_failed" && StubURLProtocol.requests.isEmpty))
                  && expectedStopCount,
                  "[§35 legacy-compat \(label)] pre-v2 persisted stop stays intact without clearing burned history")
        }

        // Phase 4 (Control): Replacing A with a genuinely fresh credential recovers A and clears ONLY stop A (stop C & burned history remain intact).
        try staleAuthA.write(to: fileA)
        try auth(iat: now + 3600, refresh: "RT-s35-A-new", oldHeuristic: false).write(to: fileA)
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
        let ctrlEngineA = ProviderEngine(
            credentialStore: storeA,
            providersOverride: [provider],
            homeDirectory: home.path,
            snapshotStore: QuotaSnapshotStore.store(homeDirectory: home.path),
            now: { clock.get() }
        )
        let ctrlResA = (await ctrlEngineA.fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false))
            .first { $0.id == "codex:cred:\(credA.id)" }
        let ctrlResC = (await ProviderEngine(
            credentialStore: storeC,
            providersOverride: [provider],
            homeDirectory: home.path,
            snapshotStore: QuotaSnapshotStore.store(homeDirectory: home.path),
            now: { clock.get() }
        ).fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false))
            .first { $0.id == "codex:cred:\(credC.id)" }
        guard case .loaded(let afterCtrlDoc) = CodexRefreshGuardStore.load(homeDirectory: home.path),
              let afterCtrlEntry = afterCtrlDoc.entriesByIdentity[identityKey] else {
            preconditionFailure("[§35 ctrl] guard missing")
        }
        check(ctrlResA?.ok == true
              && ctrlResC?.summary?.errorCode == "auth_persist_failed"
              && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.isEmpty
              && StubURLProtocol.requestedURLs.filter { $0 == usageURL }.count == 1
              && afterCtrlEntry.unpersistedStops.count == 1
              && afterCtrlEntry.unpersistedStops.first?.consumedTokenFingerprint == fpC
              && afterCtrlEntry.matchesExactBurned(accessDigest: atDigestA, refreshDigest: rtDigestA),
              "[§35 ctrl replace-A] genuinely fresh credential recovers A, clears ONLY stop A, keeps stop C & exact burned chain intact (0 POST / 1 GET)")
    }

    static func runSection37HardeningChecks(
        root: URL,
        now: Int,
        oauthTokenURL: String,
        usageURL: String
    ) async throws {
        let fm = FileManager.default
        let clock = ClockBox()
        let identityKey = CodexAccountIdentity(accountId: "workspace", userId: "user").nativeKey!
        let otherIdentityKey = CodexAccountIdentity(accountId: "other-workspace", userId: "user").nativeKey!
        let savedCodexAuthDir = ProcessInfo.processInfo.environment["CODEX_AUTH_DIR"]
        let savedCodexAuthFile = ProcessInfo.processInfo.environment["CODEX_AUTH_FILE"]
        unsetenv("CODEX_AUTH_DIR")
        unsetenv("CODEX_AUTH_FILE")
        defer {
            if let savedCodexAuthDir { setenv("CODEX_AUTH_DIR", savedCodexAuthDir, 1) } else { unsetenv("CODEX_AUTH_DIR") }
            if let savedCodexAuthFile { setenv("CODEX_AUTH_FILE", savedCodexAuthFile, 1) } else { unsetenv("CODEX_AUTH_FILE") }
        }

        // 3p (§37.2): Conflicting access/ID tokens (`account_mismatch`) or exact-burned tokens (`refresh_token_reused`,
        // same-entry or cross-entry) MUST retain unresolved v2: and legacy stops across cleanup, peer polls, restore, and restart.
        let home = root.appendingPathComponent("s37-adm-\(UUID().uuidString)")
        let dirA = home.appendingPathComponent("cred-a")
        let dirB = home.appendingPathComponent("cred-b")
        let dirC = home.appendingPathComponent("cred-c")
        try fm.createDirectory(at: dirA, withIntermediateDirectories: true)
        try fm.createDirectory(at: dirB, withIntermediateDirectories: true)
        try fm.createDirectory(at: dirC, withIntermediateDirectories: true)
        let fileA = dirA.appendingPathComponent("a.json")
        let fileB = dirB.appendingPathComponent("b.json")
        let fileC = dirC.appendingPathComponent("c.json")

        var provider = CodexProvider(homeDirectory: home.path, timeoutSeconds: 3)
        provider.desktopIsRunning = { false }
        provider.externalCLIIsRunning = { false }
        let sharedSnapshots = QuotaSnapshotStore.store(homeDirectory: home.path)

        func makeCred(id: String, path: String) -> AccountCredential {
            AccountCredential(
                id: id,
                providerId: "codex",
                accountLabel: "test@example.invalid",
                authMethod: .authFile,
                credential: path,
                metadata: ["accountId": "workspace", "workspaceUserId": "user"]
            )
        }
        let credA = makeCred(id: "s37-A", path: fileA.path)
        let credB = makeCred(id: "s37-B", path: fileB.path)
        let credC = makeCred(id: "s37-C", path: fileC.path)
        var vA: Data?; let storeA = AccountCredentialStore(readVaultData: { vA }, writeVaultData: { vA = $0 }); try storeA.saveCredential(credA)
        var vB: Data?; let storeB = AccountCredentialStore(readVaultData: { vB }, writeVaultData: { vB = $0 }); try storeB.saveCredential(credB)
        var vC: Data?; let storeC = AccountCredentialStore(readVaultData: { vC }, writeVaultData: { vC = $0 }); try storeC.saveCredential(credC)

        // Seed healthy cached snapshot for A so any dropped stop would fall back to stale ok=true cache.
        try auth(iat: now + 20, refresh: "RT-s37-A-healthy", oldHeuristic: false).write(to: fileA)
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
        let engineA = ProviderEngine(
            credentialStore: storeA,
            providersOverride: [provider],
            homeDirectory: home.path,
            snapshotStore: sharedSnapshots,
            now: { clock.get() }
        )
        let seedA = await engineA.fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false)
        check(seedA.first?.ok == true, "[§37 seed-A] cached ok=true snapshot seeded for A")

        // Put A and C into published `auth_persist_failed` stops and record a cross-entry burned refresh token.
        let staleAuthA = try auth(iat: now - 9 * 86400, refresh: "RT-s37-A-amb", oldHeuristic: true)
        let staleAuthC = try auth(iat: now - 9 * 86400, refresh: "RT-s37-C-amb", oldHeuristic: true)
        try staleAuthA.write(to: fileA)
        try staleAuthC.write(to: fileC)
        let fpA = CodexCredentialPolicy.credentialTokenFingerprint(data: staleAuthA)!
        let fpC = CodexCredentialPolicy.credentialTokenFingerprint(data: staleAuthC)!
        let atA = try accessToken(fromAuthData: staleAuthA)
        let atDigestA = CodexCredentialPolicy.tokenDigest(atA)
        let rtDigestA = CodexCredentialPolicy.tokenDigest("RT-s37-A-amb")

        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        StubURLProtocol.respond(oauthTokenURL, status: 500, body: #"{"error":"server_error"}"#)
        let stopA = await engineA.fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false)
        let engineC = ProviderEngine(
            credentialStore: storeC,
            providersOverride: [provider],
            homeDirectory: home.path,
            snapshotStore: QuotaSnapshotStore.store(homeDirectory: home.path),
            now: { clock.get() }
        )
        let stopC = await engineC.fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false)
        CodexRefreshGuardStore.updateUnpersistedStop(
            homeDirectory: home.path,
            identityKey: otherIdentityKey,
            consumedPath: home.appendingPathComponent("other-burned.json").path,
            consumedTokenFingerprint: "v2:other-burned",
            credentialTokenFingerprints: ["v2:other-burned"],
            burnedChain: CodexRefreshGuardStore.BurnedChainRecord(
                refreshTokenDigest: CodexCredentialPolicy.tokenDigest("RT-s37-other-burned"),
                accessTokenDigest: CodexCredentialPolicy.tokenDigest("AT-s37-other-burned"),
                accessTokenIssuedAt: Double(now - 100)
            ),
            errorCode: "auth_persist_failed",
            errorMessage: "Other burned stop",
            suppressCacheProjection: false
        )
        check(stopA.first?.summary?.errorCode == "auth_persist_failed"
              && stopC.first?.summary?.errorCode == "auth_persist_failed"
              && fpA.hasPrefix(CodexCredentialPolicy.effectiveTokenFingerprintPrefix),
              "[§37 setup] A and C entered published auth_persist_failed stops with v2: fingerprint")

        let engineB = ProviderEngine(
            credentialStore: storeB,
            providersOverride: [provider],
            homeDirectory: home.path,
            snapshotStore: sharedSnapshots,
            now: { clock.get() }
        )

        func writePayload(access: String, refresh: String, id: String, to target: URL) throws {
            let data = try JSONSerialization.data(withJSONObject: [
                "auth_mode": "chatgpt",
                "last_refresh": ISO8601DateFormatter().string(from: Date()),
                "tokens": [
                    "access_token": access,
                    "refresh_token": refresh,
                    "id_token": id,
                    "account_id": "workspace"
                ]
            ], options: [.sortedKeys])
            try data.write(to: target)
        }

        // Phase 1: Access/ID identity conflict -> reconnect throws `account_mismatch` (0 requests) and v2: stop stays intact.
        let freshATConflict = try jwt(iat: now + 3600, account: "workspace", jti: "at-s37-conflict")
        let conflictID = try jwt(iat: now + 3600, account: "other-workspace", jti: "id-s37-conflict")
        try writePayload(access: freshATConflict, refresh: "RT-s37-conflict", id: conflictID, to: fileA)
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        var conflictErrCode: String?
        do { _ = try await provider.fetchUsageForReconnect(with: credA) } catch let e as ProviderError { conflictErrCode = e.code }
        let conflictRequests = StubURLProtocol.requests.count
        try auth(iat: now + 3600, refresh: "RT-s37-B-ok-1", oldHeuristic: false).write(to: fileB)
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
        let resBConflict = await engineB.fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false)
        CodexRefreshGuardStore.clearUnpersistedStop(
            homeDirectory: home.path,
            identityKey: identityKey,
            consumedPath: fileA.path,
            consumedTokenFingerprint: fpA
        )
        CodexRefreshGuardStore.clearUnpersistedStopIfConsumedChanged(homeDirectory: home.path, identityKey: identityKey)
        try? CodexRefreshGuardStore.completeVerifiedRecovery(
            homeDirectory: home.path,
            identityKey: identityKey,
            verifiedChain: CodexRefreshGuardStore.BurnedChainRecord(
                refreshTokenDigest: CodexCredentialPolicy.tokenDigest("RT-s37-rec-1"),
                accessTokenDigest: CodexCredentialPolicy.tokenDigest("AT-s37-rec-1"),
                accessTokenIssuedAt: Double(now + 3600)
            )
        )
        try staleAuthA.write(to: fileA)
        let restartConflict = ProviderEngine(
            credentialStore: storeA,
            providersOverride: [provider],
            homeDirectory: home.path,
            snapshotStore: QuotaSnapshotStore.store(homeDirectory: home.path),
            now: { clock.get() }
        )
        let cacheAfterConflict = (await restartConflict.cachedDashboard(ids: ["codex"], spawnBackgroundRefresh: false))
            .providers.first { $0.id == "codex:cred:\(credA.id)" }
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        StubURLProtocol.respond(oauthTokenURL, status: 400, body: #"{"error":{"code":"refresh_token_reused","message":"Reused"}}"#)
        StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
        let liveAfterConflict = (await restartConflict.fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false))
            .first { $0.id == "codex:cred:\(credA.id)" }
        let childAfterConflict = try await spawnRaceRestartPoll(homeDir: home.path, authFilePath: fileA.path, accountArg: "workspace")
        guard case .loaded(let afterConflictDoc) = CodexRefreshGuardStore.load(homeDirectory: home.path),
              let afterConflictEntry = afterConflictDoc.entriesByIdentity[identityKey] else {
            preconditionFailure("[§37 conflict] guard missing")
        }
        check(conflictErrCode == "account_mismatch"
              && conflictRequests == 0
              && resBConflict.first?.ok == true
              && cacheAfterConflict?.summary?.errorCode == "auth_persist_failed"
              && liveAfterConflict?.summary?.errorCode == "auth_persist_failed"
              && StubURLProtocol.requests.isEmpty
              && childAfterConflict["code"] == "auth_persist_failed" && childAfterConflict["posts"] == "0" && childAfterConflict["gets"] == "0"
              && afterConflictEntry.unpersistedStops.count == 2
              && afterConflictEntry.matchesExactBurned(accessDigest: atDigestA, refreshDigest: rtDigestA),
              "[§37 conflict v2:] access/ID mismatch retains stop A across reconnect, peer poll, cleanup, restore, and restart (0 POST / 0 GET)")

        // Phase 2: Exact-burned tokens under v2: (same-entry refresh, same-entry access, cross-entry refresh) retain stop A.
        let freshATReusedRT = try jwt(iat: now + 3700, account: "workspace", jti: "at-s37-reused-rt")
        let freshATCrossRT = try jwt(iat: now + 3800, account: "workspace", jti: "at-s37-cross-rt")
        let burnedCases: [(String, String, String, String)] = [
            ("same-refresh", freshATReusedRT, "RT-s37-A-amb", freshATReusedRT),
            ("same-access", atA, "RT-s37-A-alt", atA),
            ("cross-entry-refresh", freshATCrossRT, "RT-s37-other-burned", freshATCrossRT)
        ]
        for (label, atVal, rtVal, idVal) in burnedCases {
            try writePayload(access: atVal, refresh: rtVal, id: idVal, to: fileA)
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            var burnedErrCode: String?
            do { _ = try await provider.fetchUsageForReconnect(with: credA) } catch let e as ProviderError { burnedErrCode = e.code }
            let reconnectReqs = StubURLProtocol.requests.count
            try auth(iat: now + 3900, refresh: "RT-s37-B-\(label)", oldHeuristic: false).write(to: fileB)
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
            let resB = await engineB.fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false)
            CodexRefreshGuardStore.clearUnpersistedStop(
                homeDirectory: home.path,
                identityKey: identityKey,
                consumedPath: fileA.path,
                consumedTokenFingerprint: fpA
            )
            CodexRefreshGuardStore.clearUnpersistedStopIfConsumedChanged(homeDirectory: home.path, identityKey: identityKey)
            try staleAuthA.write(to: fileA)
            let restartEngine = ProviderEngine(
                credentialStore: storeA,
                providersOverride: [provider],
                homeDirectory: home.path,
                snapshotStore: QuotaSnapshotStore.store(homeDirectory: home.path),
                now: { clock.get() }
            )
            let cacheAfter = (await restartEngine.cachedDashboard(ids: ["codex"], spawnBackgroundRefresh: false))
                .providers.first { $0.id == "codex:cred:\(credA.id)" }
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(oauthTokenURL, status: 400, body: #"{"error":{"code":"refresh_token_reused","message":"Reused"}}"#)
            StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
            let liveAfter = (await restartEngine.fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false))
                .first { $0.id == "codex:cred:\(credA.id)" }
            let childAfter = try await spawnRaceRestartPoll(homeDir: home.path, authFilePath: fileA.path, accountArg: "workspace")
            guard case .loaded(let docAfter) = CodexRefreshGuardStore.load(homeDirectory: home.path),
                  let entryAfter = docAfter.entriesByIdentity[identityKey] else {
                preconditionFailure("[§37 \(label)] guard missing")
            }
            check(burnedErrCode == "refresh_token_reused"
                  && reconnectReqs == 0
                  && resB.first?.ok == true
                  && cacheAfter?.summary?.errorCode == "auth_persist_failed"
                  && liveAfter?.summary?.errorCode == "auth_persist_failed"
                  && StubURLProtocol.requests.isEmpty
                  && childAfter["code"] == "auth_persist_failed" && childAfter["posts"] == "0" && childAfter["gets"] == "0"
                  && entryAfter.unpersistedStops.count == 2
                  && entryAfter.matchesExactBurned(accessDigest: atDigestA, refreshDigest: rtDigestA),
                  "[§37 burned v2: \(label)] exact-burned replacement retains stop A across reconnect, peer poll, cleanup, restore, and restart")
        }

        // Phase 3: Legacy pre-v2 parity for conflicting access/ID and exact-burned refresh token.
        guard case .loaded(var legacyDoc) = CodexRefreshGuardStore.load(homeDirectory: home.path),
              var legacyEntry = legacyDoc.entriesByIdentity[identityKey] else {
            preconditionFailure("[§37 legacy] guard missing")
        }
        let legacyFPA = CodexCredentialPolicy.legacyPositionalTokenFingerprint(data: staleAuthA)!
        legacyEntry.unpersistedStops = legacyEntry.unpersistedStops.map { stop in
            guard stop.consumedPath == fileA.path else { return stop }
            var copy = stop
            copy.consumedTokenFingerprint = legacyFPA
            copy.credentialTokenFingerprints = [legacyFPA]
            return copy
        }
        legacyDoc.entriesByIdentity[identityKey] = legacyEntry
        try JSONEncoder().encode(legacyDoc)
            .write(to: CodexRefreshGuardStore.guardFileURL(homeDirectory: home.path), options: [.atomic])
        for (label, atVal, rtVal, idVal) in [
            ("legacy-conflict", freshATConflict, "RT-s37-conflict", conflictID),
            ("legacy-same-refresh", freshATReusedRT, "RT-s37-A-amb", freshATReusedRT)
        ] {
            try writePayload(access: atVal, refresh: rtVal, id: idVal, to: fileA)
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
            _ = await engineB.fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false)
            CodexRefreshGuardStore.clearUnpersistedStopIfConsumedChanged(homeDirectory: home.path, identityKey: identityKey)
            try staleAuthA.write(to: fileA)
            let legacyEngineA = ProviderEngine(
                credentialStore: storeA,
                providersOverride: [provider],
                homeDirectory: home.path,
                snapshotStore: QuotaSnapshotStore.store(homeDirectory: home.path),
                now: { clock.get() }
            )
            let legacyCache = (await legacyEngineA.cachedDashboard(ids: ["codex"], spawnBackgroundRefresh: false))
                .providers.first { $0.id == "codex:cred:\(credA.id)" }
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            let legacyLive = (await legacyEngineA.fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false))
                .first { $0.id == "codex:cred:\(credA.id)" }
            guard case .loaded(let afterLegacyDoc) = CodexRefreshGuardStore.load(homeDirectory: home.path),
                  let afterLegacyEntry = afterLegacyDoc.entriesByIdentity[identityKey] else {
                preconditionFailure("[§37 \(label)] guard missing")
            }
            check(legacyCache?.summary?.errorCode == "auth_persist_failed"
                  && legacyLive?.summary?.errorCode == "auth_persist_failed"
                  && StubURLProtocol.requests.isEmpty
                  && afterLegacyEntry.unpersistedStops.count == 2
                  && afterLegacyEntry.matchesExactBurned(accessDigest: atDigestA, refreshDigest: rtDigestA),
                  "[§37 \(label)] pre-v2 persisted stop stays intact without clearing burned history")
        }

        // Phase 4 (Control): Genuinely fresh admissible credential recovers A and clears ONLY stop A (stop C & burned history intact).
        try auth(iat: now + 4200, refresh: "RT-s37-A-genuine", oldHeuristic: false).write(to: fileA)
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
        let ctrlEngineA = ProviderEngine(
            credentialStore: storeA,
            providersOverride: [provider],
            homeDirectory: home.path,
            snapshotStore: QuotaSnapshotStore.store(homeDirectory: home.path),
            now: { clock.get() }
        )
        let ctrlResA = (await ctrlEngineA.fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false))
            .first { $0.id == "codex:cred:\(credA.id)" }
        let ctrlResC = (await ProviderEngine(
            credentialStore: storeC,
            providersOverride: [provider],
            homeDirectory: home.path,
            snapshotStore: QuotaSnapshotStore.store(homeDirectory: home.path),
            now: { clock.get() }
        ).fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false))
            .first { $0.id == "codex:cred:\(credC.id)" }
        guard case .loaded(let afterCtrlDoc) = CodexRefreshGuardStore.load(homeDirectory: home.path),
              let afterCtrlEntry = afterCtrlDoc.entriesByIdentity[identityKey] else {
            preconditionFailure("[§37 ctrl] guard missing")
        }
        check(ctrlResA?.ok == true
              && ctrlResC?.summary?.errorCode == "auth_persist_failed"
              && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.isEmpty
              && StubURLProtocol.requestedURLs.filter { $0 == usageURL }.count == 1
              && afterCtrlEntry.unpersistedStops.count == 1
              && afterCtrlEntry.unpersistedStops.first?.consumedTokenFingerprint == fpC
              && afterCtrlEntry.matchesExactBurned(accessDigest: atDigestA, refreshDigest: rtDigestA),
              "[§37 ctrl replace-A] genuinely fresh credential recovers A, clears ONLY stop A, keeps stop C & exact burned chain intact (0 POST / 1 GET)")
    }

    static func runSection39HardeningChecks(
        root: URL,
        now: Int,
        oauthTokenURL: String,
        usageURL: String
    ) async throws {
        let fm = FileManager.default
        let clock = ClockBox()
        let identityKey = CodexAccountIdentity(accountId: "workspace", userId: "user").nativeKey!
        let savedCodexAuthDir = ProcessInfo.processInfo.environment["CODEX_AUTH_DIR"]
        let savedCodexAuthFile = ProcessInfo.processInfo.environment["CODEX_AUTH_FILE"]
        unsetenv("CODEX_AUTH_DIR")
        unsetenv("CODEX_AUTH_FILE")
        defer {
            if let savedCodexAuthDir { setenv("CODEX_AUTH_DIR", savedCodexAuthDir, 1) } else { unsetenv("CODEX_AUTH_DIR") }
            if let savedCodexAuthFile { setenv("CODEX_AUTH_FILE", savedCodexAuthFile, 1) } else { unsetenv("CODEX_AUTH_FILE") }
        }

        // 3q (§39.2): Replacement below `compactedIssuedAtFloor` or hitting `overflowFilter.refreshDomain`
        // within its own guard scope (identity or `path:`) MUST retain published v2: and legacy stops across
        // cleanup, peer poll, restore, and restart, without blocking accessDomain recovery or other accounts.
        let home = root.appendingPathComponent("s39-compact-\(UUID().uuidString)")
        let dirA = home.appendingPathComponent("cred-a")
        let dirB = home.appendingPathComponent("cred-b")
        let dirC = home.appendingPathComponent("cred-c")
        let dirP = home.appendingPathComponent("cred-p")
        try fm.createDirectory(at: dirA, withIntermediateDirectories: true)
        try fm.createDirectory(at: dirB, withIntermediateDirectories: true)
        try fm.createDirectory(at: dirC, withIntermediateDirectories: true)
        try fm.createDirectory(at: dirP, withIntermediateDirectories: true)
        let fileA = dirA.appendingPathComponent("a.json")
        let fileB = dirB.appendingPathComponent("b.json")
        let fileC = dirC.appendingPathComponent("c.json")
        let filePathOnly = dirP.appendingPathComponent("path-only.json")

        var provider = CodexProvider(homeDirectory: home.path, timeoutSeconds: 3)
        provider.desktopIsRunning = { false }
        provider.externalCLIIsRunning = { false }
        let sharedSnapshots = QuotaSnapshotStore.store(homeDirectory: home.path)

        func makeCred(id: String, path: String, account: String? = "workspace", user: String? = "user") -> AccountCredential {
            var meta: [String: String] = [:]
            if let account { meta["accountId"] = account }
            if let user { meta["workspaceUserId"] = user }
            return AccountCredential(
                id: id,
                providerId: "codex",
                accountLabel: "test@example.invalid",
                authMethod: .authFile,
                credential: path,
                metadata: meta
            )
        }
        let credA = makeCred(id: "s39-A", path: fileA.path)
        let credB = makeCred(id: "s39-B", path: fileB.path)
        let credC = makeCred(id: "s39-C", path: fileC.path)
        let credPath = makeCred(id: "s39-P", path: filePathOnly.path, account: nil, user: nil)
        let credOther = makeCred(id: "s39-Other", path: fileA.path, account: "other-workspace", user: "user")
        var vA: Data?; let storeA = AccountCredentialStore(readVaultData: { vA }, writeVaultData: { vA = $0 }); try storeA.saveCredential(credA)
        var vB: Data?; let storeB = AccountCredentialStore(readVaultData: { vB }, writeVaultData: { vB = $0 }); try storeB.saveCredential(credB)
        var vC: Data?; let storeC = AccountCredentialStore(readVaultData: { vC }, writeVaultData: { vC = $0 }); try storeC.saveCredential(credC)
        var vP: Data?; let storeP = AccountCredentialStore(readVaultData: { vP }, writeVaultData: { vP = $0 }); try storeP.saveCredential(credPath)

        func opaquePathJWT(iat: Int, jti: String) throws -> String {
            let payload = try JSONSerialization.data(
                withJSONObject: ["iat": iat, "exp": iat + 10 * 86400, "jti": jti],
                options: [.sortedKeys]
            )
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
            return "e30.\(payload).sig"
        }

        func writeTokens(access: String, refresh: String, id: String, account: String?, oldHeuristic: Bool, to target: URL) throws -> Data {
            var tokens: [String: Any] = [
                "access_token": access,
                "refresh_token": refresh,
                "id_token": id
            ]
            if let account { tokens["account_id"] = account }
            let data = try JSONSerialization.data(withJSONObject: [
                "auth_mode": "chatgpt",
                "last_refresh": ISO8601DateFormatter().string(
                    from: oldHeuristic ? Date().addingTimeInterval(-9 * 86400) : Date()
                ),
                "tokens": tokens
            ], options: [.sortedKeys])
            try data.write(to: target)
            return data
        }

        // Seed healthy cached snapshot for A so any dropped stop would fall back to stale ok=true cache.
        try auth(iat: now + 20, refresh: "RT-s39-A-healthy", oldHeuristic: false).write(to: fileA)
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
        let engineA = ProviderEngine(
            credentialStore: storeA,
            providersOverride: [provider],
            homeDirectory: home.path,
            snapshotStore: sharedSnapshots,
            now: { clock.get() }
        )
        let seedA = await engineA.fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false)
        check(seedA.first?.ok == true, "[§39 seed-A] cached ok=true snapshot seeded for A")

        // Put A, C, and identity-less pathOnlyFile into published `auth_persist_failed` stops.
        let staleAuthA = try auth(iat: now - 9 * 86400, refresh: "RT-s39-A-amb", oldHeuristic: true)
        let staleAuthC = try auth(iat: now - 9 * 86400, refresh: "RT-s39-C-amb", oldHeuristic: true)
        let stalePathAT = try opaquePathJWT(iat: now - 9 * 86400, jti: "at-s39-path-amb")
        let staleAuthPath = try writeTokens(
            access: stalePathAT,
            refresh: "RT-s39-path-amb",
            id: stalePathAT,
            account: nil,
            oldHeuristic: true,
            to: filePathOnly
        )
        try staleAuthA.write(to: fileA)
        try staleAuthC.write(to: fileC)
        let fpA = CodexCredentialPolicy.credentialTokenFingerprint(data: staleAuthA)!
        let fpP = CodexCredentialPolicy.credentialTokenFingerprint(data: staleAuthPath)!
        let fpC = CodexCredentialPolicy.credentialTokenFingerprint(data: staleAuthC)!
        let atA = try accessToken(fromAuthData: staleAuthA)
        let atDigestA = CodexCredentialPolicy.tokenDigest(atA)
        let rtDigestA = CodexCredentialPolicy.tokenDigest("RT-s39-A-amb")
        let pathKey = "path:\(AccountCredentialStore.normalizedAuthFilePath(filePathOnly.path))"

        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        StubURLProtocol.respond(oauthTokenURL, status: 500, body: #"{"error":"server_error"}"#)
        let stopA = await engineA.fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false)
        let stopC = await ProviderEngine(
            credentialStore: storeC,
            providersOverride: [provider],
            homeDirectory: home.path,
            snapshotStore: QuotaSnapshotStore.store(homeDirectory: home.path),
            now: { clock.get() }
        ).fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false)
        let stopP = await ProviderEngine(
            credentialStore: storeP,
            providersOverride: [provider],
            homeDirectory: home.path,
            snapshotStore: QuotaSnapshotStore.store(homeDirectory: home.path),
            now: { clock.get() }
        ).fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false)

        // Attach compactedIssuedAtFloor and overflowFilter (with refreshDomain & accessDomain-only entries)
        // to both identity-keyed Account A and path-keyed `pathKey`.
        let compactedFloor = Double(now)
        let accessFPAT = try jwt(iat: now + 3700, account: "workspace", jti: "at-s39-access-fp")
        var filter = CodexRefreshGuardStore.BurnedChainBloomFilter()
        if let rt16 = CodexRefreshGuardStore.ArchivedExactChainTable.digest16(
            fromHex: CodexCredentialPolicy.tokenDigest("RT-s39-compacted")
        ) {
            filter.insert(domain: CodexRefreshGuardStore.BurnedChainBloomFilter.refreshDomain, digest16: rt16)
        }
        if let pathRT16 = CodexRefreshGuardStore.ArchivedExactChainTable.digest16(
            fromHex: CodexCredentialPolicy.tokenDigest("RT-s39-path-compacted")
        ) {
            filter.insert(domain: CodexRefreshGuardStore.BurnedChainBloomFilter.refreshDomain, digest16: pathRT16)
        }
        if let at16 = CodexRefreshGuardStore.ArchivedExactChainTable.digest16(
            fromHex: CodexCredentialPolicy.tokenDigest(accessFPAT)
        ) {
            filter.insert(domain: CodexRefreshGuardStore.BurnedChainBloomFilter.accessDomain, digest16: at16)
        }
        let guardURL = CodexRefreshGuardStore.guardFileURL(homeDirectory: home.path)
        guard case .loaded(var initialDoc) = CodexRefreshGuardStore.load(homeDirectory: home.path),
              var entryA = initialDoc.entriesByIdentity[identityKey],
              var entryP = initialDoc.entriesByIdentity[pathKey] else {
            preconditionFailure("[§39 setup] guard entries missing")
        }
        entryA.compactedIssuedAtFloor = compactedFloor
        entryA.overflowFilter = filter
        entryP.compactedIssuedAtFloor = compactedFloor
        entryP.overflowFilter = filter
        initialDoc.entriesByIdentity[identityKey] = entryA
        initialDoc.entriesByIdentity[pathKey] = entryP
        try JSONEncoder().encode(initialDoc).write(to: guardURL, options: [.atomic])
        check(stopA.first?.summary?.errorCode == "auth_persist_failed"
              && stopC.first?.summary?.errorCode == "auth_persist_failed"
              && stopP.first?.summary?.errorCode == "auth_persist_failed",
              "[§39 setup] A, C, and path-only entered published auth_persist_failed stops with compacted history")

        let engineB = ProviderEngine(
            credentialStore: storeB,
            providersOverride: [provider],
            homeDirectory: home.path,
            snapshotStore: sharedSnapshots,
            now: { clock.get() }
        )

        // Phase 1 & 2: Under v2:, below-floor and refreshDomain compacted hits (identity scope & path: scope)
        // both fail reconnect locally (0 requests: `auth_persist_failed` when retained stop preempts floor,
        // `refresh_token_reused` on refreshDomain) and retain stops across peer poll, cleanup, restore, and restart.
        let atBelowFloor = try jwt(iat: now - 60, account: "workspace", jti: "at-s39-below-floor")
        let atAboveFloor = try jwt(iat: now + 3600, account: "workspace", jti: "at-s39-above-floor")
        for (label, atVal, rtVal, expectedRecErr) in [
            ("below-floor", atBelowFloor, "RT-s39-below-fresh", "auth_persist_failed"),
            ("refresh-domain", atAboveFloor, "RT-s39-compacted", "refresh_token_reused")
        ] {
            _ = try writeTokens(access: atVal, refresh: rtVal, id: atVal, account: "workspace", oldHeuristic: false, to: fileA)
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            var recErr: String?
            do { _ = try await provider.fetchUsageForReconnect(with: credA) } catch let e as ProviderError { recErr = e.code }
            let recReqs = StubURLProtocol.requests.count
            try auth(iat: now + 3800, refresh: "RT-s39-B-\(label)", oldHeuristic: false).write(to: fileB)
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
            let resB = await engineB.fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false)
            CodexRefreshGuardStore.clearUnpersistedStop(
                homeDirectory: home.path,
                identityKey: identityKey,
                consumedPath: fileA.path,
                consumedTokenFingerprint: fpA
            )
            CodexRefreshGuardStore.clearUnpersistedStopIfConsumedChanged(homeDirectory: home.path, identityKey: identityKey)
            try staleAuthA.write(to: fileA)
            let restartA = ProviderEngine(
                credentialStore: storeA,
                providersOverride: [provider],
                homeDirectory: home.path,
                snapshotStore: QuotaSnapshotStore.store(homeDirectory: home.path),
                now: { clock.get() }
            )
            let cacheAfter = (await restartA.cachedDashboard(ids: ["codex"], spawnBackgroundRefresh: false))
                .providers.first { $0.id == "codex:cred:\(credA.id)" }
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            let liveAfter = (await restartA.fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false))
                .first { $0.id == "codex:cred:\(credA.id)" }
            let childAfter = try await spawnRaceRestartPoll(homeDir: home.path, authFilePath: fileA.path, accountArg: "workspace")
            guard case .loaded(let afterDoc) = CodexRefreshGuardStore.load(homeDirectory: home.path),
                  let afterEntry = afterDoc.entriesByIdentity[identityKey] else {
                preconditionFailure("[§39 \(label)] guard missing")
            }
            check(recErr == expectedRecErr
                  && recReqs == 0
                  && resB.first?.ok == true
                  && cacheAfter?.summary?.errorCode == "auth_persist_failed"
                  && liveAfter?.summary?.errorCode == "auth_persist_failed"
                  && StubURLProtocol.requests.isEmpty
                  && childAfter["code"] == "auth_persist_failed" && childAfter["posts"] == "0" && childAfter["gets"] == "0"
                  && afterEntry.unpersistedStops.count == 2
                  && afterEntry.matchesExactBurned(accessDigest: atDigestA, refreshDigest: rtDigestA),
                  "[§39 identity v2: \(label)] compacted terminal stop retains stop A across reconnect, peer poll, cleanup, restore, and restart")
        }

        // Path-scoped compacted checks (identity-less auth file sharing `path:` key).
        let pathBelowAT = try opaquePathJWT(iat: now - 60, jti: "at-s39-path-below")
        let pathAboveAT = try opaquePathJWT(iat: now + 3600, jti: "at-s39-path-above")
        for (label, atVal, rtVal, expectedRecErr) in [
            ("path-below-floor", pathBelowAT, "RT-s39-path-below-fresh", "auth_persist_failed"),
            ("path-refresh-domain", pathAboveAT, "RT-s39-path-compacted", "refresh_token_reused")
        ] {
            _ = try writeTokens(access: atVal, refresh: rtVal, id: atVal, account: nil, oldHeuristic: false, to: filePathOnly)
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            var recErr: String?
            do { _ = try await provider.fetchUsageForReconnect(with: credPath) } catch let e as ProviderError { recErr = e.code }
            let recReqs = StubURLProtocol.requests.count
            CodexRefreshGuardStore.clearUnpersistedStop(
                homeDirectory: home.path,
                identityKey: pathKey,
                consumedPath: filePathOnly.path,
                consumedTokenFingerprint: fpP
            )
            CodexRefreshGuardStore.clearUnpersistedStopIfConsumedChanged(homeDirectory: home.path, identityKey: pathKey)
            try staleAuthPath.write(to: filePathOnly)
            let restartP = ProviderEngine(
                credentialStore: storeP,
                providersOverride: [provider],
                homeDirectory: home.path,
                snapshotStore: QuotaSnapshotStore.store(homeDirectory: home.path),
                now: { clock.get() }
            )
            let cacheP = (await restartP.cachedDashboard(ids: ["codex"], spawnBackgroundRefresh: false))
                .providers.first { $0.id == "codex:cred:\(credPath.id)" }
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            let liveP = (await restartP.fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false))
                .first { $0.id == "codex:cred:\(credPath.id)" }
            guard case .loaded(let afterPDoc) = CodexRefreshGuardStore.load(homeDirectory: home.path),
                  let afterPEntry = afterPDoc.entriesByIdentity[pathKey] else {
                preconditionFailure("[§39 \(label)] guard missing")
            }
            check(recErr == expectedRecErr
                  && recReqs == 0
                  && cacheP?.summary?.errorCode == "auth_persist_failed"
                  && liveP?.summary?.errorCode == "auth_persist_failed"
                  && StubURLProtocol.requests.isEmpty
                  && afterPEntry.unpersistedStops.count == 1,
                  "[§39 \(label)] path-scoped compacted stop retains stop P across reconnect, cleanup, restore, and reload")
        }

        // Phase 3: Legacy pre-v2 parity for compacted floor & refreshDomain filter.
        guard case .loaded(var legacyDoc) = CodexRefreshGuardStore.load(homeDirectory: home.path),
              var legacyEntry = legacyDoc.entriesByIdentity[identityKey] else {
            preconditionFailure("[§39 legacy] guard missing")
        }
        let legacyFPA = CodexCredentialPolicy.legacyPositionalTokenFingerprint(data: staleAuthA)!
        legacyEntry.unpersistedStops = legacyEntry.unpersistedStops.map { stop in
            guard stop.consumedPath == fileA.path else { return stop }
            var copy = stop
            copy.consumedTokenFingerprint = legacyFPA
            copy.credentialTokenFingerprints = [legacyFPA]
            return copy
        }
        legacyDoc.entriesByIdentity[identityKey] = legacyEntry
        try JSONEncoder().encode(legacyDoc).write(to: guardURL, options: [.atomic])
        for (label, atVal, rtVal) in [
            ("legacy-below-floor", atBelowFloor, "RT-s39-below-fresh"),
            ("legacy-refresh-domain", atAboveFloor, "RT-s39-compacted")
        ] {
            _ = try writeTokens(access: atVal, refresh: rtVal, id: atVal, account: "workspace", oldHeuristic: false, to: fileA)
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
            _ = await engineB.fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false)
            CodexRefreshGuardStore.clearUnpersistedStopIfConsumedChanged(homeDirectory: home.path, identityKey: identityKey)
            try staleAuthA.write(to: fileA)
            let legacyEngineA = ProviderEngine(
                credentialStore: storeA,
                providersOverride: [provider],
                homeDirectory: home.path,
                snapshotStore: QuotaSnapshotStore.store(homeDirectory: home.path),
                now: { clock.get() }
            )
            let legacyCache = (await legacyEngineA.cachedDashboard(ids: ["codex"], spawnBackgroundRefresh: false))
                .providers.first { $0.id == "codex:cred:\(credA.id)" }
            StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
            let legacyLive = (await legacyEngineA.fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false))
                .first { $0.id == "codex:cred:\(credA.id)" }
            guard case .loaded(let afterLegacyDoc) = CodexRefreshGuardStore.load(homeDirectory: home.path),
                  let afterLegacyEntry = afterLegacyDoc.entriesByIdentity[identityKey] else {
                preconditionFailure("[§39 \(label)] guard missing")
            }
            check(legacyCache?.summary?.errorCode == "auth_persist_failed"
                  && legacyLive?.summary?.errorCode == "auth_persist_failed"
                  && StubURLProtocol.requests.isEmpty
                  && afterLegacyEntry.unpersistedStops.count == 2
                  && afterLegacyEntry.matchesExactBurned(accessDigest: atDigestA, refreshDigest: rtDigestA),
                  "[§39 \(label)] pre-v2 stop stays intact against compacted terminal replacements")
        }

        // Phase 4 (Control 1 — Recoverable accessDomain-only Bloom hit above floor):
        // Reconnect succeeds with 1 GET 200 / 0 POST and clears ONLY stop A.
        _ = try writeTokens(access: accessFPAT, refresh: "RT-s39-access-fp-clean", id: accessFPAT, account: "workspace", oldHeuristic: false, to: fileA)
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
        let accessFPRec = try await provider.fetchUsageForReconnect(with: credA)
        guard case .loaded(let afterAccessFPDoc) = CodexRefreshGuardStore.load(homeDirectory: home.path),
              let afterAccessFPEntry = afterAccessFPDoc.entriesByIdentity[identityKey] else {
            preconditionFailure("[§39 access-fp] guard missing")
        }
        check(accessFPRec.provider == "codex"
              && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.isEmpty
              && StubURLProtocol.requestedURLs.filter { $0 == usageURL }.count == 1
              && afterAccessFPEntry.unpersistedStops.count == 1
              && afterAccessFPEntry.unpersistedStops.first?.consumedTokenFingerprint == fpC
              && afterAccessFPEntry.matchesExactBurned(accessDigest: atDigestA, refreshDigest: rtDigestA),
              "[§39 ctrl accessDomain] recoverable accessDomain Bloom hit succeeds (0 POST / 1 GET) and clears ONLY stop A")

        // Phase 5 (Control 2 — Switch to different account `other-workspace|user`):
        // Re-seed stop A under compacted Account A, then replace fileA with Account B whose iat < Account A's floor
        // and whose refresh token collides ONLY with Account A's overflowFilter.refreshDomain -> admissible & reconnect succeeds.
        CodexRefreshGuardStore.updateUnpersistedStop(
            homeDirectory: home.path,
            identityKey: identityKey,
            consumedPath: fileA.path,
            consumedTokenFingerprint: fpA,
            credentialTokenFingerprints: [fpA],
            burnedChain: nil,
            errorCode: "auth_persist_failed",
            errorMessage: "S39 A reseeded",
            suppressCacheProjection: false
        )
        let otherAT = try jwt(iat: now - 500, account: "other-workspace", jti: "at-s39-other-acct")
        _ = try writeTokens(access: otherAT, refresh: "RT-s39-compacted", id: otherAT, account: "other-workspace", oldHeuristic: false, to: fileA)
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"pro\",\"rate_limit\":{}}")
        let otherChangedBefore = CodexRefreshGuardStore.isConfirmedConsumedFileChanged(
            path: fileA.path,
            expectedFingerprint: fpA,
            burnedEntry: afterAccessFPEntry,
            guardDocument: afterAccessFPDoc
        )
        let otherRec = try await provider.fetchUsageForReconnect(with: credOther)
        CodexRefreshGuardStore.clearUnpersistedStopIfConsumedChanged(homeDirectory: home.path, identityKey: identityKey)
        guard case .loaded(let afterOtherDoc) = CodexRefreshGuardStore.load(homeDirectory: home.path),
              let afterOtherEntry = afterOtherDoc.entriesByIdentity[identityKey] else {
            preconditionFailure("[§39 other-acct] guard missing")
        }
        check(otherChangedBefore
              && otherRec.provider == "codex"
              && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.isEmpty
              && StubURLProtocol.requestedURLs.filter { $0 == usageURL }.count == 1
              && afterOtherEntry.unpersistedStops.count == 1
              && afterOtherEntry.unpersistedStops.first?.consumedTokenFingerprint == fpC,
              "[§39 ctrl other-account] Account A compacted history never blocks switching fileA to Account B (0 POST / 1 GET)")

        // Phase 6 (Control 3 — Clean fresh credential of Account A):
        // Re-seed stop A under compacted Account A, replace fileA with fresh Account A above floor -> poll A recovers ok=true,
        // clears ONLY stop A, while stop C & exact burned chain remain intact.
        CodexRefreshGuardStore.updateUnpersistedStop(
            homeDirectory: home.path,
            identityKey: identityKey,
            consumedPath: fileA.path,
            consumedTokenFingerprint: fpA,
            credentialTokenFingerprints: [fpA],
            burnedChain: nil,
            errorCode: "auth_persist_failed",
            errorMessage: "S39 A reseeded 2",
            suppressCacheProjection: false
        )
        try auth(iat: now + 4200, refresh: "RT-s39-A-genuine", oldHeuristic: false).write(to: fileA)
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
        let ctrlEngineA = ProviderEngine(
            credentialStore: storeA,
            providersOverride: [provider],
            homeDirectory: home.path,
            snapshotStore: QuotaSnapshotStore.store(homeDirectory: home.path),
            now: { clock.get() }
        )
        let ctrlResA = (await ctrlEngineA.fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false))
            .first { $0.id == "codex:cred:\(credA.id)" }
        let ctrlResC = (await ProviderEngine(
            credentialStore: storeC,
            providersOverride: [provider],
            homeDirectory: home.path,
            snapshotStore: QuotaSnapshotStore.store(homeDirectory: home.path),
            now: { clock.get() }
        ).fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false))
            .first { $0.id == "codex:cred:\(credC.id)" }
        guard case .loaded(let afterCtrlDoc) = CodexRefreshGuardStore.load(homeDirectory: home.path),
              let afterCtrlEntry = afterCtrlDoc.entriesByIdentity[identityKey] else {
            preconditionFailure("[§39 ctrl] guard missing")
        }
        check(ctrlResA?.ok == true
              && ctrlResC?.summary?.errorCode == "auth_persist_failed"
              && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.isEmpty
              && StubURLProtocol.requestedURLs.filter { $0 == usageURL }.count == 1
              && afterCtrlEntry.unpersistedStops.count == 1
              && afterCtrlEntry.unpersistedStops.first?.consumedTokenFingerprint == fpC
              && afterCtrlEntry.matchesExactBurned(accessDigest: atDigestA, refreshDigest: rtDigestA),
              "[§39 ctrl replace-A] clean fresh Account A recovers, clears ONLY stop A, keeps stop C & exact burned chain intact (0 POST / 1 GET)")
    }

    static func runSection41HardeningChecks(
        root: URL,
        now: Int,
        oauthTokenURL: String,
        usageURL: String
    ) async throws {
        let fm = FileManager.default
        let clock = ClockBox()
        let identityKey = CodexAccountIdentity(accountId: "workspace", userId: "user").nativeKey!
        let savedCodexAuthDir = ProcessInfo.processInfo.environment["CODEX_AUTH_DIR"]
        let savedCodexAuthFile = ProcessInfo.processInfo.environment["CODEX_AUTH_FILE"]
        unsetenv("CODEX_AUTH_DIR")
        unsetenv("CODEX_AUTH_FILE")
        defer {
            if let savedCodexAuthDir { setenv("CODEX_AUTH_DIR", savedCodexAuthDir, 1) } else { unsetenv("CODEX_AUTH_DIR") }
            if let savedCodexAuthFile { setenv("CODEX_AUTH_FILE", savedCodexAuthFile, 1) } else { unsetenv("CODEX_AUTH_FILE") }
        }

        // 3r (§41.2): Expired recovery candidates (0 requests), GET 200 followed by post-compaction
        // floor rejection (single-scope and multi-scope), and GET 500 failure MUST preserve persisted stops
        // across restore/reload/restart; only atomic verified recovery commit across all scopes clears Stop A.
        let home = root.appendingPathComponent("s41-rec-stop-\(UUID().uuidString)")
        let dirA = home.appendingPathComponent("cred-a")
        let dirB = home.appendingPathComponent("cred-b")
        let dirC = home.appendingPathComponent("cred-c")
        try fm.createDirectory(at: dirA, withIntermediateDirectories: true)
        try fm.createDirectory(at: dirB, withIntermediateDirectories: true)
        try fm.createDirectory(at: dirC, withIntermediateDirectories: true)
        let fileA = dirA.appendingPathComponent("a.json")
        let fileB = dirB.appendingPathComponent("b.json")
        let fileC = dirC.appendingPathComponent("c.json")
        let pathKeyA = "path:\(AccountCredentialStore.normalizedAuthFilePath(fileA.path))"

        var provider = CodexProvider(homeDirectory: home.path, timeoutSeconds: 3)
        provider.desktopIsRunning = { false }
        provider.externalCLIIsRunning = { false }
        let sharedSnapshots = QuotaSnapshotStore.store(homeDirectory: home.path)

        func makeCred(id: String, path: String, account: String = "workspace", user: String = "user") -> AccountCredential {
            AccountCredential(
                id: id,
                providerId: "codex",
                accountLabel: "test@example.invalid",
                authMethod: .authFile,
                credential: path,
                metadata: ["accountId": account, "workspaceUserId": user]
            )
        }
        let credA = makeCred(id: "s41-A", path: fileA.path)
        let credB = makeCred(id: "s41-B", path: fileB.path)
        let credC = makeCred(id: "s41-C", path: fileC.path)
        let credOther = makeCred(id: "s41-Other", path: fileA.path, account: "other-workspace", user: "user")
        var vA: Data?; let storeA = AccountCredentialStore(readVaultData: { vA }, writeVaultData: { vA = $0 }); try storeA.saveCredential(credA)
        var vB: Data?; let storeB = AccountCredentialStore(readVaultData: { vB }, writeVaultData: { vB = $0 }); try storeB.saveCredential(credB)
        var vC: Data?; let storeC = AccountCredentialStore(readVaultData: { vC }, writeVaultData: { vC = $0 }); try storeC.saveCredential(credC)

        func writeCandidate(access: String, refresh: String, oldHeuristic: Bool, to target: URL) throws {
            let data = try JSONSerialization.data(withJSONObject: [
                "auth_mode": "chatgpt",
                "last_refresh": ISO8601DateFormatter().string(
                    from: oldHeuristic ? Date().addingTimeInterval(-9 * 86400) : Date()
                ),
                "tokens": [
                    "access_token": access,
                    "refresh_token": refresh,
                    "id_token": access,
                    "account_id": "workspace"
                ]
            ], options: [.sortedKeys])
            try data.write(to: target)
        }

        // Seed cached ok=true snapshot for A so any lost stop falls back to stale cache.
        try auth(iat: now + 20, refresh: "RT-s41-A-healthy", oldHeuristic: false).write(to: fileA)
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
        let engineA = ProviderEngine(
            credentialStore: storeA,
            providersOverride: [provider],
            homeDirectory: home.path,
            snapshotStore: sharedSnapshots,
            now: { clock.get() }
        )
        let seedA = await engineA.fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false)
        check(seedA.first?.ok == true, "[§41 seed-A] cached ok=true snapshot seeded for A")

        // Put A & C into published `auth_persist_failed` stops.
        let staleAuthA = try auth(iat: now - 9 * 86400, refresh: "RT-s41-A-amb", oldHeuristic: true)
        let staleAuthC = try auth(iat: now - 9 * 86400, refresh: "RT-s41-C-amb", oldHeuristic: true)
        try staleAuthA.write(to: fileA)
        try staleAuthC.write(to: fileC)
        let fpA = CodexCredentialPolicy.credentialTokenFingerprint(data: staleAuthA)!
        let fpC = CodexCredentialPolicy.credentialTokenFingerprint(data: staleAuthC)!
        let atA = try accessToken(fromAuthData: staleAuthA)
        let atDigestA = CodexCredentialPolicy.tokenDigest(atA)
        let rtDigestA = CodexCredentialPolicy.tokenDigest("RT-s41-A-amb")

        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        StubURLProtocol.respond(oauthTokenURL, status: 500, body: #"{"error":"server_error"}"#)
        let stopA = await engineA.fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false)
        let stopC = await ProviderEngine(
            credentialStore: storeC,
            providersOverride: [provider],
            homeDirectory: home.path,
            snapshotStore: QuotaSnapshotStore.store(homeDirectory: home.path),
            now: { clock.get() }
        ).fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false)
        check(stopA.first?.summary?.errorCode == "auth_persist_failed"
              && stopC.first?.summary?.errorCode == "auth_persist_failed",
              "[§41 setup] A and C entered published auth_persist_failed stops")

        let engineB = ProviderEngine(
            credentialStore: storeB,
            providersOverride: [provider],
            homeDirectory: home.path,
            snapshotStore: sharedSnapshots,
            now: { clock.get() }
        )
        let guardURL = CodexRefreshGuardStore.guardFileURL(homeDirectory: home.path)

        let accessFPAT = try jwt(iat: now + 300, account: "workspace", jti: "at-s41-access-fp")
        let midAT = try jwt(iat: now - 1000, account: "workspace", jti: "at-s41-mid")
        let highAT = try jwt(iat: now + 600, account: "workspace", jti: "at-s41-high")
        var accessFilter = CodexRefreshGuardStore.BurnedChainBloomFilter()
        for tok in [accessFPAT, midAT, highAT] {
            if let at16 = CodexRefreshGuardStore.ArchivedExactChainTable.digest16(fromHex: CodexCredentialPolicy.tokenDigest(tok)) {
                accessFilter.insert(domain: CodexRefreshGuardStore.BurnedChainBloomFilter.accessDomain, digest16: at16)
            }
        }

        // Phase 1: Expired accessDomain hit -> reconnect rejects locally (0 requests), Stop A retained across peer poll,
        // cleanup, restore, cachedDashboard, live poll, and OS child restart.
        guard case .loaded(var p1Doc) = CodexRefreshGuardStore.load(homeDirectory: home.path),
              var p1Entry = p1Doc.entriesByIdentity[identityKey] else {
            preconditionFailure("[§41 p1] guard missing")
        }
        let savedOriginalStops = p1Entry.unpersistedStops
        p1Entry.overflowFilter = accessFilter
        p1Entry.compactedIssuedAtFloor = Double(now - 5000)
        p1Doc.entriesByIdentity[identityKey] = p1Entry
        try JSONEncoder().encode(p1Doc).write(to: guardURL, options: [.atomic])

        try writeCandidate(access: accessFPAT, refresh: "RT-s41-expired-fp", oldHeuristic: true, to: fileA)
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        var p1RecErr: String?
        do { _ = try await provider.fetchUsageForReconnect(with: credA) } catch let e as ProviderError { p1RecErr = e.code }
        let p1Reqs = StubURLProtocol.requests.count
        try auth(iat: now + 3800, refresh: "RT-s41-B-p1", oldHeuristic: false).write(to: fileB)
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
        let p1ResB = await engineB.fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false)
        CodexRefreshGuardStore.clearUnpersistedStop(
            homeDirectory: home.path,
            identityKey: identityKey,
            consumedPath: fileA.path,
            consumedTokenFingerprint: fpA
        )
        CodexRefreshGuardStore.clearUnpersistedStopIfConsumedChanged(homeDirectory: home.path, identityKey: identityKey)
        try staleAuthA.write(to: fileA)
        let p1RestartA = ProviderEngine(
            credentialStore: storeA,
            providersOverride: [provider],
            homeDirectory: home.path,
            snapshotStore: QuotaSnapshotStore.store(homeDirectory: home.path),
            now: { clock.get() }
        )
        let p1Cache = (await p1RestartA.cachedDashboard(ids: ["codex"], spawnBackgroundRefresh: false))
            .providers.first { $0.id == "codex:cred:\(credA.id)" }
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        let p1Live = (await p1RestartA.fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false))
            .first { $0.id == "codex:cred:\(credA.id)" }
        let p1Child = try await spawnRaceRestartPoll(homeDir: home.path, authFilePath: fileA.path, accountArg: "workspace")
        guard case .loaded(let afterP1Doc) = CodexRefreshGuardStore.load(homeDirectory: home.path),
              let afterP1Entry = afterP1Doc.entriesByIdentity[identityKey] else {
            preconditionFailure("[§41 p1] guard missing after")
        }
        check(p1RecErr == "refresh_token_reused"
              && p1Reqs == 0
              && p1ResB.first?.ok == true
              && p1Cache?.summary?.errorCode == "auth_persist_failed"
              && p1Live?.summary?.errorCode == "auth_persist_failed"
              && StubURLProtocol.requests.isEmpty
              && p1Child["code"] == "auth_persist_failed" && p1Child["posts"] == "0" && p1Child["gets"] == "0"
              && afterP1Entry.verifiedRecoveryChains.isEmpty
              && afterP1Entry.unpersistedStops.count == 2
              && afterP1Entry.matchesExactBurned(accessDigest: atDigestA, refreshDigest: rtDigestA),
              "[§41 expired-access-fp] pre-network rejection retains Stop A across reconnect, peer poll, cleanup, restore, and restart (0 reqs)")

        // Helper to build a 1024-chain archive whose compaction raises floor from `now - 5000` to `now - 500`.
        let floorBefore = Double(now - 5000)
        let floorAfter = Double(now - 500)
        func makeSaturatedArchive() -> CodexRefreshGuardStore.ArchivedExactChainTable {
            var table = CodexRefreshGuardStore.ArchivedExactChainTable()
            for i in 0..<CodexRefreshGuardStore.maxArchivedExactChainsPerIdentity {
                let iat: Double = i < CodexRefreshGuardStore.compactionBatchSize ? floorAfter : Double(now - 2000)
                let rec = CodexRefreshGuardStore.BurnedChainRecord(
                    refreshTokenDigest: CodexCredentialPolicy.tokenDigest("RT-s41-arch-\(UUID().uuidString)-\(i)"),
                    accessTokenDigest: CodexCredentialPolicy.tokenDigest("AT-s41-arch-\(UUID().uuidString)-\(i)"),
                    accessTokenIssuedAt: iat
                )
                table.append(rec, fallbackIssuedAt: iat)
            }
            return table
        }

        // Phase 2a: Single-scope saturated `identityKey` + Stop A: GET 200 -> post-compaction floor rejects (iat = now - 1000 <= floorAfter),
        // persists raised floor, records 0 verifiedRecoveryChains, and RETAINS Stop A after restore/reload/restart.
        guard case .loaded(var p2aDoc) = CodexRefreshGuardStore.load(homeDirectory: home.path),
              var p2aEntry = p2aDoc.entriesByIdentity[identityKey] else {
            preconditionFailure("[§41 p2a] guard missing")
        }
        p2aEntry.archivedExactChains = makeSaturatedArchive()
        p2aEntry.compactedIssuedAtFloor = floorBefore
        p2aEntry.capacityExceeded = true
        p2aEntry.unpersistedStops = savedOriginalStops
        p2aEntry.verifiedRecoveryChains = []
        p2aDoc.entriesByIdentity[identityKey] = p2aEntry
        try JSONEncoder().encode(p2aDoc).write(to: guardURL, options: [.atomic])

        try writeCandidate(access: midAT, refresh: "RT-s41-mid-2a", oldHeuristic: false, to: fileA)
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
        var p2aErr: String?
        do { _ = try await provider.fetchUsageForReconnect(with: credA) } catch let e as ProviderError { p2aErr = e.code }
        let p2aPostCount = StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count
        let p2aGetCount = StubURLProtocol.requestedURLs.filter { $0 == usageURL }.count
        try staleAuthA.write(to: fileA)
        let p2aRestart = ProviderEngine(
            credentialStore: storeA,
            providersOverride: [provider],
            homeDirectory: home.path,
            snapshotStore: QuotaSnapshotStore.store(homeDirectory: home.path),
            now: { clock.get() }
        )
        let p2aCache = (await p2aRestart.cachedDashboard(ids: ["codex"], spawnBackgroundRefresh: false))
            .providers.first { $0.id == "codex:cred:\(credA.id)" }
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        let p2aLive = (await p2aRestart.fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false))
            .first { $0.id == "codex:cred:\(credA.id)" }
        let p2aChild = try await spawnRaceRestartPoll(homeDir: home.path, authFilePath: fileA.path, accountArg: "workspace")
        guard case .loaded(let afterP2aDoc) = CodexRefreshGuardStore.load(homeDirectory: home.path),
              let afterP2aEntry = afterP2aDoc.entriesByIdentity[identityKey] else {
            preconditionFailure("[§41 p2a] guard missing after")
        }
        check(p2aErr == "refresh_token_reused"
              && p2aPostCount == 0 && p2aGetCount == 1
              && afterP2aEntry.compactedIssuedAtFloor == floorAfter
              && afterP2aEntry.verifiedRecoveryChains.isEmpty
              && p2aCache?.summary?.errorCode == "auth_persist_failed"
              && p2aLive?.summary?.errorCode == "auth_persist_failed"
              && StubURLProtocol.requests.isEmpty
              && p2aChild["code"] == "auth_persist_failed" && p2aChild["posts"] == "0" && p2aChild["gets"] == "0"
              && afterP2aEntry.unpersistedStops.count == 2
              && afterP2aEntry.matchesExactBurned(accessDigest: atDigestA, refreshDigest: rtDigestA),
              "[§41 single-scope post-compaction fail] GET 200 then floor rejection preserves Stop A across restore and restart")

        // Phase 2b: Multi-scope (`identityKey` passes accessDomain + `pathKeyA` saturated compaction raises floor past midAT):
        // atomic completeVerifiedRecovery fails -> NEITHER scope gets verifiedRecoveryChains and Stop A on `identityKey` stays intact.
        var p2bDoc = afterP2aDoc
        var p2bEntryId = afterP2aEntry
        p2bEntryId.archivedExactChains = nil
        p2bEntryId.overflowFilter = accessFilter
        p2bEntryId.compactedIssuedAtFloor = floorBefore
        p2bEntryId.capacityExceeded = false
        p2bEntryId.verifiedRecoveryChains = []
        p2bEntryId.unpersistedStops = savedOriginalStops
        p2bDoc.entriesByIdentity[identityKey] = p2bEntryId
        p2bDoc.entriesByIdentity[pathKeyA] = CodexRefreshGuardStore.Entry(
            archivedExactChains: makeSaturatedArchive(),
            compactedIssuedAtFloor: floorBefore,
            capacityExceeded: true
        )
        try JSONEncoder().encode(p2bDoc).write(to: guardURL, options: [.atomic])

        try writeCandidate(access: midAT, refresh: "RT-s41-mid-2b", oldHeuristic: false, to: fileA)
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
        var p2bErr: String?
        do { _ = try await provider.fetchUsageForReconnect(with: credA) } catch let e as ProviderError { p2bErr = e.code }
        let p2bPostCount = StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count
        let p2bGetCount = StubURLProtocol.requestedURLs.filter { $0 == usageURL }.count
        try staleAuthA.write(to: fileA)
        let p2bRestart = ProviderEngine(
            credentialStore: storeA,
            providersOverride: [provider],
            homeDirectory: home.path,
            snapshotStore: QuotaSnapshotStore.store(homeDirectory: home.path),
            now: { clock.get() }
        )
        let p2bCache = (await p2bRestart.cachedDashboard(ids: ["codex"], spawnBackgroundRefresh: false))
            .providers.first { $0.id == "codex:cred:\(credA.id)" }
        guard case .loaded(let afterP2bDoc) = CodexRefreshGuardStore.load(homeDirectory: home.path),
              let afterP2bEntryId = afterP2bDoc.entriesByIdentity[identityKey],
              let afterP2bEntryPath = afterP2bDoc.entriesByIdentity[pathKeyA] else {
            preconditionFailure("[§41 p2b] guard missing after")
        }
        check(p2bErr == "refresh_token_reused"
              && p2bPostCount == 0 && p2bGetCount == 1
              && afterP2bEntryPath.compactedIssuedAtFloor == floorAfter
              && afterP2bEntryId.verifiedRecoveryChains.isEmpty
              && afterP2bEntryPath.verifiedRecoveryChains.isEmpty
              && p2bCache?.summary?.errorCode == "auth_persist_failed"
              && afterP2bEntryId.unpersistedStops.count == 2,
              "[§41 multi-scope atomic fail] scope-2 compaction failure prevents verified commit on scope-1 and keeps Stop A")

        // Phase 3: Non-expired accessDomain hit where GET fails HTTP 500 -> Stop A stays intact across restore/reload.
        try writeCandidate(access: highAT, refresh: "RT-s41-high-500", oldHeuristic: false, to: fileA)
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        StubURLProtocol.respond(usageURL, status: 500, body: "{}")
        var p3Err: String?
        do { _ = try await provider.fetchUsageForReconnect(with: credA) } catch let e as ProviderError { p3Err = e.code }
        let p3GetCount = StubURLProtocol.requestedURLs.filter { $0 == usageURL }.count
        try staleAuthA.write(to: fileA)
        let p3Cache = (await ProviderEngine(
            credentialStore: storeA,
            providersOverride: [provider],
            homeDirectory: home.path,
            snapshotStore: QuotaSnapshotStore.store(homeDirectory: home.path),
            now: { clock.get() }
        ).cachedDashboard(ids: ["codex"], spawnBackgroundRefresh: false))
            .providers.first { $0.id == "codex:cred:\(credA.id)" }
        guard case .loaded(let afterP3Doc) = CodexRefreshGuardStore.load(homeDirectory: home.path),
              let afterP3Entry = afterP3Doc.entriesByIdentity[identityKey] else {
            preconditionFailure("[§41 p3] guard missing after")
        }
        check(p3Err == "api_error"
              && p3GetCount == 1
              && p3Cache?.summary?.errorCode == "auth_persist_failed"
              && afterP3Entry.verifiedRecoveryChains.isEmpty
              && afterP3Entry.unpersistedStops.count == 2,
              "[§41 get-500] GET 500 failure during pending recovery keeps Stop A intact")

        // Phase 4a (Control 1): Non-expired high candidate (iat > floorAfter) succeeds across multi-scope (`identityKey` + `pathKeyA`)
        // with 1 GET 200 / 0 POST, commits verifiedRecoveryChains on BOTH scopes, and clears ONLY Stop A (keeping Stop C & exact history).
        var p4Doc = afterP3Doc
        var p4PathEntry = p4Doc.entriesByIdentity[pathKeyA]!
        p4PathEntry.capacityExceeded = true
        p4Doc.entriesByIdentity[pathKeyA] = p4PathEntry
        try JSONEncoder().encode(p4Doc).write(to: guardURL, options: [.atomic])

        try writeCandidate(access: highAT, refresh: "RT-s41-high-ok", oldHeuristic: false, to: fileA)
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
        let p4Usage = try await provider.fetchUsageForReconnect(with: credA)
        let p4PostCount = StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count
        let p4GetCount = StubURLProtocol.requestedURLs.filter { $0 == usageURL }.count
        guard case .loaded(let afterP4Doc) = CodexRefreshGuardStore.load(homeDirectory: home.path),
              let afterP4Id = afterP4Doc.entriesByIdentity[identityKey],
              let afterP4Path = afterP4Doc.entriesByIdentity[pathKeyA] else {
            preconditionFailure("[§41 p4] guard missing after")
        }
        let highDigest = CodexCredentialPolicy.tokenDigest(highAT)
        let highRTDigest = CodexCredentialPolicy.tokenDigest("RT-s41-high-ok")
        check(p4Usage.provider == "codex"
              && p4PostCount == 0 && p4GetCount == 1
              && afterP4Id.isVerifiedRecovery(accessDigest: highDigest, refreshDigest: highRTDigest)
              && afterP4Path.isVerifiedRecovery(accessDigest: highDigest, refreshDigest: highRTDigest)
              && afterP4Id.unpersistedStops.count == 1
              && afterP4Id.unpersistedStops.first?.consumedTokenFingerprint == fpC
              && afterP4Id.matchesExactBurned(accessDigest: atDigestA, refreshDigest: rtDigestA),
              "[§41 ctrl multi-scope ok] verified recovery commits atomically across all scopes and clears ONLY Stop A (0 POST / 1 GET)")

        // Phase 4b (Control 2): Re-seed Stop A under saturated/compacted Account A, then switch `fileA` to different account -> succeeds 1 GET / 0 POST and clears Stop A.
        CodexRefreshGuardStore.updateUnpersistedStop(
            homeDirectory: home.path,
            identityKey: identityKey,
            consumedPath: fileA.path,
            consumedTokenFingerprint: fpA,
            credentialTokenFingerprints: [fpA],
            burnedChain: nil,
            errorCode: "auth_persist_failed",
            errorMessage: "S41 A reseeded",
            suppressCacheProjection: false
        )
        let otherAT = try jwt(iat: now + 700, account: "other-workspace", jti: "at-s41-other")
        let otherData = try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt",
            "last_refresh": ISO8601DateFormatter().string(from: Date()),
            "tokens": [
                "access_token": otherAT,
                "refresh_token": "RT-s41-other-genuine",
                "id_token": otherAT,
                "account_id": "other-workspace"
            ]
        ], options: [.sortedKeys])
        try otherData.write(to: fileA)
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"pro\",\"rate_limit\":{}}")
        let otherUsage = try await provider.fetchUsageForReconnect(with: credOther)
        CodexRefreshGuardStore.clearUnpersistedStopIfConsumedChanged(homeDirectory: home.path, identityKey: identityKey)
        guard case .loaded(let afterOtherDoc) = CodexRefreshGuardStore.load(homeDirectory: home.path),
              let afterOtherEntry = afterOtherDoc.entriesByIdentity[identityKey] else {
            preconditionFailure("[§41 other] guard missing after")
        }
        check(otherUsage.provider == "codex"
              && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.isEmpty
              && StubURLProtocol.requestedURLs.filter { $0 == usageURL }.count == 1
              && afterOtherEntry.unpersistedStops.count == 1
              && afterOtherEntry.unpersistedStops.first?.consumedTokenFingerprint == fpC,
              "[§41 ctrl other-account] switching fileA to different account still succeeds (0 POST / 1 GET) and clears ONLY Stop A")
    }

    static func runSection43HardeningChecks(
        root: URL,
        now: Int,
        oauthTokenURL: String,
        usageURL: String
    ) async throws {
        let fm = FileManager.default
        let clock = ClockBox()
        let identityKey = CodexAccountIdentity(accountId: "workspace", userId: "user").nativeKey!
        let savedCodexAuthDir = ProcessInfo.processInfo.environment["CODEX_AUTH_DIR"]
        let savedCodexAuthFile = ProcessInfo.processInfo.environment["CODEX_AUTH_FILE"]
        unsetenv("CODEX_AUTH_DIR")
        unsetenv("CODEX_AUTH_FILE")
        defer {
            if let savedCodexAuthDir { setenv("CODEX_AUTH_DIR", savedCodexAuthDir, 1) } else { unsetenv("CODEX_AUTH_DIR") }
            if let savedCodexAuthFile { setenv("CODEX_AUTH_FILE", savedCodexAuthFile, 1) } else { unsetenv("CODEX_AUTH_FILE") }
        }

        // 3s (§43.2): Post-GET recovery commit MUST re-evaluate ALL applicable scopes under lock instead of trusting
        // the pre-GET `recoveryGuardKeys` / `saturatedKeys` subset, without compacting/polluting clean scopes.
        let home = root.appendingPathComponent("s43-midget-scope-\(UUID().uuidString)")
        let dirA = home.appendingPathComponent("cred-a")
        let dirC = home.appendingPathComponent("cred-c")
        try fm.createDirectory(at: dirA, withIntermediateDirectories: true)
        try fm.createDirectory(at: dirC, withIntermediateDirectories: true)
        let fileA = dirA.appendingPathComponent("a.json")
        let fileC = dirC.appendingPathComponent("c.json")
        let pathKeyA = "path:\(AccountCredentialStore.normalizedAuthFilePath(fileA.path))"

        var provider = CodexProvider(homeDirectory: home.path, timeoutSeconds: 3)
        provider.desktopIsRunning = { false }
        provider.externalCLIIsRunning = { false }
        let sharedSnapshots = QuotaSnapshotStore.store(homeDirectory: home.path)

        func makeCred(id: String, path: String) -> AccountCredential {
            AccountCredential(
                id: id,
                providerId: "codex",
                accountLabel: "test@example.invalid",
                authMethod: .authFile,
                credential: path,
                metadata: ["accountId": "workspace", "workspaceUserId": "user"]
            )
        }
        let credA = makeCred(id: "s43-A", path: fileA.path)
        let credC = makeCred(id: "s43-C", path: fileC.path)
        var vA: Data?; let storeA = AccountCredentialStore(readVaultData: { vA }, writeVaultData: { vA = $0 }); try storeA.saveCredential(credA)
        var vC: Data?; let storeC = AccountCredentialStore(readVaultData: { vC }, writeVaultData: { vC = $0 }); try storeC.saveCredential(credC)

        func writeCandidate(access: String, refresh: String, to target: URL) throws {
            let data = try JSONSerialization.data(withJSONObject: [
                "auth_mode": "chatgpt",
                "last_refresh": ISO8601DateFormatter().string(from: Date()),
                "tokens": [
                    "access_token": access,
                    "refresh_token": refresh,
                    "id_token": access,
                    "account_id": "workspace"
                ]
            ], options: [.sortedKeys])
            try data.write(to: target)
        }

        // Seed cached ok=true snapshot for A and put A & C into published `auth_persist_failed` stops.
        try auth(iat: now + 20, refresh: "RT-s43-A-healthy", oldHeuristic: false).write(to: fileA)
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
        let engineA = ProviderEngine(
            credentialStore: storeA,
            providersOverride: [provider],
            homeDirectory: home.path,
            snapshotStore: sharedSnapshots,
            now: { clock.get() }
        )
        let seedA = await engineA.fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false)
        check(seedA.first?.ok == true, "[§43 seed-A] cached ok=true snapshot seeded for A")

        let staleAuthA = try auth(iat: now - 9 * 86400, refresh: "RT-s43-A-amb", oldHeuristic: true)
        let staleAuthC = try auth(iat: now - 9 * 86400, refresh: "RT-s43-C-amb", oldHeuristic: true)
        try staleAuthA.write(to: fileA)
        try staleAuthC.write(to: fileC)
        let fpC = CodexCredentialPolicy.credentialTokenFingerprint(data: staleAuthC)!
        let atA = try accessToken(fromAuthData: staleAuthA)
        let atDigestA = CodexCredentialPolicy.tokenDigest(atA)
        let rtDigestA = CodexCredentialPolicy.tokenDigest("RT-s43-A-amb")

        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        StubURLProtocol.respond(oauthTokenURL, status: 500, body: #"{"error":"server_error"}"#)
        let stopA = await engineA.fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false)
        let stopC = await ProviderEngine(
            credentialStore: storeC,
            providersOverride: [provider],
            homeDirectory: home.path,
            snapshotStore: QuotaSnapshotStore.store(homeDirectory: home.path),
            now: { clock.get() }
        ).fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false)
        check(stopA.first?.summary?.errorCode == "auth_persist_failed"
              && stopC.first?.summary?.errorCode == "auth_persist_failed",
              "[§43 setup] A and C entered published auth_persist_failed stops")

        guard case .loaded(let setupDoc) = CodexRefreshGuardStore.load(homeDirectory: home.path),
              let setupEntry = setupDoc.entriesByIdentity[identityKey] else {
            preconditionFailure("[§43 setup] guard missing")
        }
        let savedOriginalStops = setupEntry.unpersistedStops
        let savedBurnedChains = setupEntry.burnedChains
        let guardURL = CodexRefreshGuardStore.guardFileURL(homeDirectory: home.path)

        let floorBefore = Double(now - 5000)
        let floorHigh = Double(now - 500)
        func makeArchive(low: Double, high: Double) -> CodexRefreshGuardStore.ArchivedExactChainTable {
            var table = CodexRefreshGuardStore.ArchivedExactChainTable()
            for i in 0..<CodexRefreshGuardStore.maxArchivedExactChainsPerIdentity {
                let iat = i < CodexRefreshGuardStore.compactionBatchSize ? high : low
                let rec = CodexRefreshGuardStore.BurnedChainRecord(
                    refreshTokenDigest: CodexCredentialPolicy.tokenDigest("RT-s43-arch-\(UUID().uuidString)-\(i)"),
                    accessTokenDigest: CodexCredentialPolicy.tokenDigest("AT-s43-arch-\(UUID().uuidString)-\(i)"),
                    accessTokenIssuedAt: iat
                )
                table.append(rec, fallbackIssuedAt: iat)
            }
            return table
        }
        func writeGuardDoc(_ doc: CodexRefreshGuardStore.Document) throws {
            try CodexCredentialPolicy.writePrivateAuthData(
                try JSONEncoder().encode(doc),
                to: guardURL,
                homeDirectory: home.path
            )
        }

        let midAT = try jwt(iat: now - 1000, account: "workspace", jti: "at-s43-mid")
        let highAT = try jwt(iat: now + 600, account: "workspace", jti: "at-s43-high")
        let okUsageBody = "{\"plan_type\":\"plus\",\"rate_limit\":{}}"

        // Phase 1: Reconnect mid-GET floor block on previously clean identityKey while pathKeyA was saturated pre-GET.
        try writeGuardDoc(CodexRefreshGuardStore.Document(
            schemaVersion: 1,
            entriesByIdentity: [
                identityKey: CodexRefreshGuardStore.Entry(
                    burnedChains: savedBurnedChains,
                    unpersistedStops: savedOriginalStops,
                    archivedExactChains: makeArchive(low: Double(now - 2000), high: floorHigh),
                    capacityExceeded: false
                ),
                pathKeyA: CodexRefreshGuardStore.Entry(
                    archivedExactChains: makeArchive(low: floorBefore, high: Double(now - 2000)),
                    compactedIssuedAtFloor: floorBefore,
                    capacityExceeded: true
                )
            ]
        ))
        try writeCandidate(access: midAT, refresh: "RT-s43-mid-p1", to: fileA)
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        StubURLProtocol.respond(usageURL) { _ in
            if case .loaded(var doc) = CodexRefreshGuardStore.load(homeDirectory: home.path),
               var idEntry = doc.entriesByIdentity[identityKey] {
                idEntry.compactedIssuedAtFloor = floorHigh
                doc.entriesByIdentity[identityKey] = idEntry
                try? writeGuardDoc(doc)
            }
            return (200, okUsageBody)
        }
        var p1Err: String?
        do { _ = try await provider.fetchUsageForReconnect(with: credA) } catch let e as ProviderError { p1Err = e.code }
        let p1PostCount = StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count
        let p1GetCount = StubURLProtocol.requestedURLs.filter { $0 == usageURL }.count
        try staleAuthA.write(to: fileA)
        let p1Restart = ProviderEngine(
            credentialStore: storeA,
            providersOverride: [provider],
            homeDirectory: home.path,
            snapshotStore: QuotaSnapshotStore.store(homeDirectory: home.path),
            now: { clock.get() }
        )
        let p1Cache = (await p1Restart.cachedDashboard(ids: ["codex"], spawnBackgroundRefresh: false))
            .providers.first { $0.id == "codex:cred:\(credA.id)" }
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        let p1Live = (await p1Restart.fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false))
            .first { $0.id == "codex:cred:\(credA.id)" }
        let p1Child = try await spawnRaceRestartPoll(homeDir: home.path, authFilePath: fileA.path, accountArg: "workspace")
        guard case .loaded(let afterP1Doc) = CodexRefreshGuardStore.load(homeDirectory: home.path),
              let afterP1Id = afterP1Doc.entriesByIdentity[identityKey],
              let afterP1Path = afterP1Doc.entriesByIdentity[pathKeyA] else {
            preconditionFailure("[§43 p1] guard missing after")
        }
        check(p1Err == "refresh_token_reused"
              && p1PostCount == 0 && p1GetCount == 1
              && afterP1Path.isCapacityExceeded
              && afterP1Path.overflowEvictedCount == 0
              && afterP1Path.verifiedRecoveryChains.isEmpty
              && afterP1Id.verifiedRecoveryChains.isEmpty
              && p1Cache?.summary?.errorCode == "auth_persist_failed"
              && p1Live?.summary?.errorCode == "auth_persist_failed"
              && StubURLProtocol.requests.isEmpty
              && p1Child["code"] == "auth_persist_failed" && p1Child["posts"] == "0" && p1Child["gets"] == "0"
              && afterP1Id.unpersistedStops.count == 2,
              "[§43 reconnect mid-GET floor] concurrent floor on clean identityKey blocks commit before path compaction and retains Stop A")

        // Phase 2: Reconnect mid-GET newly saturated identityKey fails post-compaction floor on midAT.
        try writeGuardDoc(CodexRefreshGuardStore.Document(
            schemaVersion: 1,
            entriesByIdentity: [
                identityKey: CodexRefreshGuardStore.Entry(
                    burnedChains: savedBurnedChains,
                    unpersistedStops: savedOriginalStops,
                    archivedExactChains: makeArchive(low: Double(now - 2000), high: floorHigh),
                    compactedIssuedAtFloor: floorBefore,
                    capacityExceeded: false
                ),
                pathKeyA: CodexRefreshGuardStore.Entry(
                    archivedExactChains: makeArchive(low: floorBefore, high: Double(now - 2000)),
                    compactedIssuedAtFloor: floorBefore,
                    capacityExceeded: true
                )
            ]
        ))
        try writeCandidate(access: midAT, refresh: "RT-s43-mid-p2", to: fileA)
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        StubURLProtocol.respond(usageURL) { _ in
            if case .loaded(var doc) = CodexRefreshGuardStore.load(homeDirectory: home.path),
               var idEntry = doc.entriesByIdentity[identityKey] {
                idEntry.capacityExceeded = true
                doc.entriesByIdentity[identityKey] = idEntry
                try? writeGuardDoc(doc)
            }
            return (200, okUsageBody)
        }
        var p2Err: String?
        do { _ = try await provider.fetchUsageForReconnect(with: credA) } catch let e as ProviderError { p2Err = e.code }
        let p2PostCount = StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count
        let p2GetCount = StubURLProtocol.requestedURLs.filter { $0 == usageURL }.count
        try staleAuthA.write(to: fileA)
        let p2Restart = ProviderEngine(
            credentialStore: storeA,
            providersOverride: [provider],
            homeDirectory: home.path,
            snapshotStore: QuotaSnapshotStore.store(homeDirectory: home.path),
            now: { clock.get() }
        )
        let p2Cache = (await p2Restart.cachedDashboard(ids: ["codex"], spawnBackgroundRefresh: false))
            .providers.first { $0.id == "codex:cred:\(credA.id)" }
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        let p2Live = (await p2Restart.fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false))
            .first { $0.id == "codex:cred:\(credA.id)" }
        let p2Child = try await spawnRaceRestartPoll(homeDir: home.path, authFilePath: fileA.path, accountArg: "workspace")
        guard case .loaded(let afterP2Doc) = CodexRefreshGuardStore.load(homeDirectory: home.path),
              let afterP2Id = afterP2Doc.entriesByIdentity[identityKey],
              let afterP2Path = afterP2Doc.entriesByIdentity[pathKeyA] else {
            preconditionFailure("[§43 p2] guard missing after")
        }
        check(p2Err == "refresh_token_reused"
              && p2PostCount == 0 && p2GetCount == 1
              && afterP2Id.compactedIssuedAtFloor == floorHigh
              && afterP2Id.verifiedRecoveryChains.isEmpty
              && afterP2Path.verifiedRecoveryChains.isEmpty
              && p2Cache?.summary?.errorCode == "auth_persist_failed"
              && p2Live?.summary?.errorCode == "auth_persist_failed"
              && StubURLProtocol.requests.isEmpty
              && p2Child["code"] == "auth_persist_failed" && p2Child["posts"] == "0" && p2Child["gets"] == "0"
              && afterP2Id.unpersistedStops.count == 2,
              "[§43 reconnect mid-GET newly saturated fail] newly saturated identityKey compaction fails post-compaction floor atomically and keeps Stop A")

        // Phase 3: Reconnect mid-GET newly saturated identityKey passing post-compaction with highAT commits BOTH scopes & clears ONLY Stop A.
        try writeGuardDoc(CodexRefreshGuardStore.Document(
            schemaVersion: 1,
            entriesByIdentity: [
                identityKey: CodexRefreshGuardStore.Entry(
                    burnedChains: savedBurnedChains,
                    unpersistedStops: savedOriginalStops,
                    archivedExactChains: makeArchive(low: Double(now - 2000), high: floorHigh),
                    compactedIssuedAtFloor: floorBefore,
                    capacityExceeded: false
                ),
                pathKeyA: CodexRefreshGuardStore.Entry(
                    archivedExactChains: makeArchive(low: floorBefore, high: Double(now - 2000)),
                    compactedIssuedAtFloor: floorBefore,
                    capacityExceeded: true
                )
            ]
        ))
        try writeCandidate(access: highAT, refresh: "RT-s43-high-p3", to: fileA)
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        StubURLProtocol.respond(usageURL) { _ in
            if case .loaded(var doc) = CodexRefreshGuardStore.load(homeDirectory: home.path),
               var idEntry = doc.entriesByIdentity[identityKey] {
                idEntry.capacityExceeded = true
                doc.entriesByIdentity[identityKey] = idEntry
                try? writeGuardDoc(doc)
            }
            return (200, okUsageBody)
        }
        let p3Usage = try await provider.fetchUsageForReconnect(with: credA)
        let p3PostCount = StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count
        let p3GetCount = StubURLProtocol.requestedURLs.filter { $0 == usageURL }.count
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        StubURLProtocol.respond(usageURL, status: 200, body: okUsageBody)
        let p3FollowUp = try await provider.fetchUsage(with: credA)
        guard case .loaded(let afterP3Doc) = CodexRefreshGuardStore.load(homeDirectory: home.path),
              let afterP3Id = afterP3Doc.entriesByIdentity[identityKey],
              let afterP3Path = afterP3Doc.entriesByIdentity[pathKeyA] else {
            preconditionFailure("[§43 p3] guard missing after")
        }
        let highDigest = CodexCredentialPolicy.tokenDigest(highAT)
        let highP3RTDigest = CodexCredentialPolicy.tokenDigest("RT-s43-high-p3")
        check(p3Usage.provider == "codex"
              && p3PostCount == 0 && p3GetCount == 1
              && p3FollowUp.provider == "codex"
              && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.isEmpty
              && StubURLProtocol.requestedURLs.filter { $0 == usageURL }.count == 1
              && !afterP3Id.isCapacityExceeded && !afterP3Path.isCapacityExceeded
              && afterP3Id.isVerifiedRecovery(accessDigest: highDigest, refreshDigest: highP3RTDigest)
              && afterP3Path.isVerifiedRecovery(accessDigest: highDigest, refreshDigest: highP3RTDigest)
              && afterP3Id.unpersistedStops.count == 1
              && afterP3Id.unpersistedStops.first?.consumedTokenFingerprint == fpC
              && afterP3Id.matchesExactBurned(accessDigest: atDigestA, refreshDigest: rtDigestA),
              "[§43 reconnect mid-GET newly saturated ok] compacts and verifies BOTH scopes atomically and clears ONLY Stop A (0 POST / 1 GET)")

        // Phase 4: Normal fetchUsage saturated probe commit (`commitVerifiedSaturatedRecovery`) mid-GET check & clean control.
        var accessFilter = CodexRefreshGuardStore.BurnedChainBloomFilter()
        if let at16 = CodexRefreshGuardStore.ArchivedExactChainTable.digest16(fromHex: highDigest) {
            accessFilter.insert(domain: CodexRefreshGuardStore.BurnedChainBloomFilter.accessDomain, digest16: at16)
        }
        let savedOnlyStopC = savedOriginalStops.filter {
            AccountCredentialStore.normalizedAuthFilePath($0.consumedPath)
                != AccountCredentialStore.normalizedAuthFilePath(fileA.path)
        }
        try writeGuardDoc(CodexRefreshGuardStore.Document(
            schemaVersion: 1,
            entriesByIdentity: [
                identityKey: CodexRefreshGuardStore.Entry(
                    burnedChains: savedBurnedChains,
                    unpersistedStops: savedOnlyStopC,
                    archivedExactChains: makeArchive(low: Double(now - 2000), high: floorHigh),
                    capacityExceeded: false
                ),
                pathKeyA: CodexRefreshGuardStore.Entry(
                    archivedExactChains: makeArchive(low: floorBefore, high: Double(now - 2000)),
                    compactedIssuedAtFloor: floorBefore,
                    capacityExceeded: true
                )
            ]
        ))
        try writeCandidate(access: highAT, refresh: "RT-s43-high-p4a", to: fileA)
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        StubURLProtocol.respond(usageURL) { _ in
            if case .loaded(var doc) = CodexRefreshGuardStore.load(homeDirectory: home.path),
               var idEntry = doc.entriesByIdentity[identityKey] {
                idEntry.overflowFilter = accessFilter
                doc.entriesByIdentity[identityKey] = idEntry
                try? writeGuardDoc(doc)
            }
            return (200, okUsageBody)
        }
        var p4aErr: String?
        do { _ = try await provider.fetchUsage(with: credA) } catch let e as ProviderError { p4aErr = e.code }
        let p4aPostCount = StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count
        let p4aGetCount = StubURLProtocol.requestedURLs.filter { $0 == usageURL }.count
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        var p4aFollowUpErr: String?
        do { _ = try await provider.fetchUsage(with: credA) } catch let e as ProviderError { p4aFollowUpErr = e.code }
        guard case .loaded(let afterP4aDoc) = CodexRefreshGuardStore.load(homeDirectory: home.path),
              let afterP4aId = afterP4aDoc.entriesByIdentity[identityKey],
              let afterP4aPath = afterP4aDoc.entriesByIdentity[pathKeyA] else {
            preconditionFailure("[§43 p4a] guard missing after")
        }
        check(p4aErr == "refresh_token_reused"
              && p4aPostCount == 0 && p4aGetCount == 1
              && p4aFollowUpErr == "refresh_token_reused"
              && StubURLProtocol.requests.isEmpty
              && afterP4aPath.isCapacityExceeded
              && afterP4aPath.overflowEvictedCount == 0
              && afterP4aPath.verifiedRecoveryChains.isEmpty
              && afterP4aId.unpersistedStops.count == 1
              && afterP4aId.unpersistedStops.first?.consumedTokenFingerprint == fpC,
              "[§43 saturated probe mid-GET fail] concurrent accessDomain hit blocks commitVerifiedSaturatedRecovery without compacting pathKeyA")

        // Phase 4b (Saturated probe control — unchanged clean identityKey with 1024 archive & capacityExceeded == false).
        try writeGuardDoc(CodexRefreshGuardStore.Document(
            schemaVersion: 1,
            entriesByIdentity: [
                identityKey: CodexRefreshGuardStore.Entry(
                    burnedChains: savedBurnedChains,
                    archivedExactChains: makeArchive(low: Double(now - 2000), high: floorHigh),
                    capacityExceeded: false
                ),
                pathKeyA: CodexRefreshGuardStore.Entry(
                    archivedExactChains: makeArchive(low: floorBefore, high: Double(now - 2000)),
                    compactedIssuedAtFloor: floorBefore,
                    capacityExceeded: true
                )
            ]
        ))
        try writeCandidate(access: highAT, refresh: "RT-s43-high-p4b", to: fileA)
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        StubURLProtocol.respond(usageURL, status: 200, body: okUsageBody)
        let p4bUsage = try await provider.fetchUsage(with: credA)
        guard case .loaded(let afterP4bDoc) = CodexRefreshGuardStore.load(homeDirectory: home.path),
              let afterP4bId = afterP4bDoc.entriesByIdentity[identityKey],
              let afterP4bPath = afterP4bDoc.entriesByIdentity[pathKeyA] else {
            preconditionFailure("[§43 p4b] guard missing after")
        }
        check(p4bUsage.provider == "codex"
              && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.isEmpty
              && StubURLProtocol.requestedURLs.filter { $0 == usageURL }.count == 1
              && !afterP4bPath.isCapacityExceeded
              && afterP4bPath.isVerifiedRecovery(accessDigest: highDigest, refreshDigest: CodexCredentialPolicy.tokenDigest("RT-s43-high-p4b"))
              && afterP4bId.exactArchivedCount == CodexRefreshGuardStore.maxArchivedExactChainsPerIdentity
              && afterP4bId.overflowEvictedCount == 0
              && afterP4bId.overflowFilter == nil
              && afterP4bId.compactedIssuedAtFloor == nil
              && afterP4bId.verifiedRecoveryChains.isEmpty,
              "[§43 saturated probe ctrl] commits ONLY saturated pathKeyA and leaves clean identityKey uncompacted/unpolluted")

        // Phase 5 (Reconnect Control — unchanged clean identityKey with 1024 archive & capacityExceeded == false + Stop A & Stop C).
        try writeGuardDoc(CodexRefreshGuardStore.Document(
            schemaVersion: 1,
            entriesByIdentity: [
                identityKey: CodexRefreshGuardStore.Entry(
                    burnedChains: savedBurnedChains,
                    unpersistedStops: savedOriginalStops,
                    archivedExactChains: makeArchive(low: Double(now - 2000), high: floorHigh),
                    capacityExceeded: false
                ),
                pathKeyA: CodexRefreshGuardStore.Entry(
                    archivedExactChains: makeArchive(low: floorBefore, high: Double(now - 2000)),
                    compactedIssuedAtFloor: floorBefore,
                    capacityExceeded: true
                )
            ]
        ))
        try writeCandidate(access: highAT, refresh: "RT-s43-high-p5", to: fileA)
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        StubURLProtocol.respond(usageURL, status: 200, body: okUsageBody)
        let p5Usage = try await provider.fetchUsageForReconnect(with: credA)
        guard case .loaded(let afterP5Doc) = CodexRefreshGuardStore.load(homeDirectory: home.path),
              let afterP5Id = afterP5Doc.entriesByIdentity[identityKey],
              let afterP5Path = afterP5Doc.entriesByIdentity[pathKeyA] else {
            preconditionFailure("[§43 p5] guard missing after")
        }
        check(p5Usage.provider == "codex"
              && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.isEmpty
              && StubURLProtocol.requestedURLs.filter { $0 == usageURL }.count == 1
              && !afterP5Path.isCapacityExceeded
              && afterP5Path.isVerifiedRecovery(accessDigest: highDigest, refreshDigest: CodexCredentialPolicy.tokenDigest("RT-s43-high-p5"))
              && afterP5Id.exactArchivedCount == CodexRefreshGuardStore.maxArchivedExactChainsPerIdentity
              && afterP5Id.overflowEvictedCount == 0
              && afterP5Id.overflowFilter == nil
              && afterP5Id.compactedIssuedAtFloor == nil
              && afterP5Id.verifiedRecoveryChains.isEmpty
              && afterP5Id.unpersistedStops.count == 1
              && afterP5Id.unpersistedStops.first?.consumedTokenFingerprint == fpC
              && afterP5Id.matchesExactBurned(accessDigest: atDigestA, refreshDigest: rtDigestA),
              "[§43 reconnect ctrl clean identity] commits ONLY pathKeyA, keeps clean identityKey uncompacted, and clears ONLY Stop A (0 POST / 1 GET)")
    }

    static func runSection45HardeningChecks(
        root: URL,
        now: Int,
        oauthTokenURL: String,
        usageURL: String
    ) async throws {
        let fm = FileManager.default
        let clock = ClockBox()
        let identityKey = CodexAccountIdentity(accountId: "workspace", userId: "user").nativeKey!
        let savedCodexAuthDir = ProcessInfo.processInfo.environment["CODEX_AUTH_DIR"]
        let savedCodexAuthFile = ProcessInfo.processInfo.environment["CODEX_AUTH_FILE"]
        unsetenv("CODEX_AUTH_DIR")
        unsetenv("CODEX_AUTH_FILE")
        defer {
            if let savedCodexAuthDir { setenv("CODEX_AUTH_DIR", savedCodexAuthDir, 1) } else { unsetenv("CODEX_AUTH_DIR") }
            if let savedCodexAuthFile { setenv("CODEX_AUTH_FILE", savedCodexAuthFile, 1) } else { unsetenv("CODEX_AUTH_FILE") }
        }

        // 3t (§45.2): When compaction in Pass 2 newly inserts a digest causing an access-domain Bloom FP on
        // `verifiedChain.accessTokenDigest`, normal poll (`allowAccessOverflowRecovery: false`) MUST reject in Pass 3
        // (persisting compaction only, 0 verifiedRecoveryChains, preserving Stop A), whereas explicit reconnect recovers it
        // cleanly, without compacting or polluting a clean 1024-archive sibling `identityKey`.
        let home = root.appendingPathComponent("s45-postcompact-access-\(UUID().uuidString)")
        let dirA = home.appendingPathComponent("cred-a")
        let dirC = home.appendingPathComponent("cred-c")
        try fm.createDirectory(at: dirA, withIntermediateDirectories: true)
        try fm.createDirectory(at: dirC, withIntermediateDirectories: true)
        let fileA = dirA.appendingPathComponent("a.json")
        let fileC = dirC.appendingPathComponent("c.json")
        let pathKeyA = "path:\(AccountCredentialStore.normalizedAuthFilePath(fileA.path))"

        var provider = CodexProvider(homeDirectory: home.path, timeoutSeconds: 3)
        provider.desktopIsRunning = { false }
        provider.externalCLIIsRunning = { false }
        let sharedSnapshots = QuotaSnapshotStore.store(homeDirectory: home.path)

        let credA = AccountCredential(
            id: "s45-A",
            providerId: "codex",
            accountLabel: "test@example.invalid",
            authMethod: .authFile,
            credential: fileA.path,
            metadata: ["accountId": "workspace", "workspaceUserId": "user"]
        )
        let credC = AccountCredential(
            id: "s45-C",
            providerId: "codex",
            accountLabel: "test@example.invalid",
            authMethod: .authFile,
            credential: fileC.path,
            metadata: ["accountId": "workspace", "workspaceUserId": "user"]
        )
        var vA: Data?; let storeA = AccountCredentialStore(readVaultData: { vA }, writeVaultData: { vA = $0 }); try storeA.saveCredential(credA)
        var vC: Data?; let storeC = AccountCredentialStore(readVaultData: { vC }, writeVaultData: { vC = $0 }); try storeC.saveCredential(credC)

        func writeCandidate(access: String, refresh: String, to target: URL) throws {
            let data = try JSONSerialization.data(withJSONObject: [
                "auth_mode": "chatgpt",
                "last_refresh": ISO8601DateFormatter().string(from: Date()),
                "tokens": [
                    "access_token": access,
                    "refresh_token": refresh,
                    "id_token": access,
                    "account_id": "workspace"
                ]
            ], options: [.sortedKeys])
            try data.write(to: target)
        }

        // Seed cached ok=true snapshot for A and publish stops on fileA (Stop A) and fileC (Stop C).
        try auth(iat: now + 20, refresh: "RT-s45-A-healthy", oldHeuristic: false).write(to: fileA)
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        StubURLProtocol.respond(usageURL, status: 200, body: "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
        let engineA = ProviderEngine(
            credentialStore: storeA,
            providersOverride: [provider],
            homeDirectory: home.path,
            snapshotStore: sharedSnapshots,
            now: { clock.get() }
        )
        let seedA = await engineA.fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false)
        check(seedA.first?.ok == true, "[§45 seed-A] cached ok=true snapshot seeded for A")

        let staleAuthA = try auth(iat: now - 9 * 86400, refresh: "RT-s45-A-amb", oldHeuristic: true)
        let staleAuthC = try auth(iat: now - 9 * 86400, refresh: "RT-s45-C-amb", oldHeuristic: true)
        try staleAuthA.write(to: fileA)
        try staleAuthC.write(to: fileC)
        let fpA = CodexCredentialPolicy.credentialTokenFingerprint(data: staleAuthA)!
        let fpC = CodexCredentialPolicy.credentialTokenFingerprint(data: staleAuthC)!
        let atA = try accessToken(fromAuthData: staleAuthA)
        let atDigestA = CodexCredentialPolicy.tokenDigest(atA)
        let rtDigestA = CodexCredentialPolicy.tokenDigest("RT-s45-A-amb")

        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        StubURLProtocol.respond(oauthTokenURL, status: 500, body: #"{"error":"server_error"}"#)
        let stopResA = await engineA.fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false)
        let stopResC = await ProviderEngine(
            credentialStore: storeC,
            providersOverride: [provider],
            homeDirectory: home.path,
            snapshotStore: QuotaSnapshotStore.store(homeDirectory: home.path),
            now: { clock.get() }
        ).fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false)
        check(stopResA.first?.summary?.errorCode == "auth_persist_failed"
              && stopResC.first?.summary?.errorCode == "auth_persist_failed",
              "[§45 setup] A and C entered published auth_persist_failed stops")

        guard case .loaded(let setupDoc) = CodexRefreshGuardStore.load(homeDirectory: home.path),
              let setupEntry = setupDoc.entriesByIdentity[identityKey] else {
            preconditionFailure("[§45 setup] guard missing")
        }
        let stopRecordA = setupEntry.unpersistedStops.first {
            AccountCredentialStore.normalizedAuthFilePath($0.consumedPath)
                == AccountCredentialStore.normalizedAuthFilePath(fileA.path)
        }!
        let stopRecordC = setupEntry.unpersistedStops.first {
            AccountCredentialStore.normalizedAuthFilePath($0.consumedPath)
                == AccountCredentialStore.normalizedAuthFilePath(fileC.path)
        }!
        let savedBurnedChains = setupEntry.burnedChains
        let guardURL = CodexRefreshGuardStore.guardFileURL(homeDirectory: home.path)

        var preFilter = CodexRefreshGuardStore.BurnedChainBloomFilter()
        for i in 0..<640 {
            let rtHex = CodexCredentialPolicy.tokenDigest("rt-s45-pre-\(i)")
            let atHex = CodexCredentialPolicy.tokenDigest("at-s45-pre-\(i)")
            preFilter.insert(
                domain: CodexRefreshGuardStore.BurnedChainBloomFilter.refreshDomain,
                digest16: CodexRefreshGuardStore.ArchivedExactChainTable.digest16(fromHex: rtHex)!
            )
            preFilter.insert(
                domain: CodexRefreshGuardStore.BurnedChainBloomFilter.accessDomain,
                digest16: CodexRefreshGuardStore.ArchivedExactChainTable.digest16(fromHex: atHex)!
            )
        }
        var archivedTable = CodexRefreshGuardStore.ArchivedExactChainTable()
        var postFilter = preFilter
        for i in 0..<CodexRefreshGuardStore.maxArchivedExactChainsPerIdentity {
            let rec = CodexRefreshGuardStore.BurnedChainRecord(
                refreshTokenDigest: CodexCredentialPolicy.tokenDigest("rt-s45-arch-\(i)"),
                accessTokenDigest: CodexCredentialPolicy.tokenDigest("at-s45-arch-\(i)"),
                accessTokenIssuedAt: Double(now - 2000)
            )
            archivedTable.append(rec, fallbackIssuedAt: Double(now - 2000))
            if i < CodexRefreshGuardStore.compactionBatchSize {
                postFilter.insert(
                    domain: CodexRefreshGuardStore.BurnedChainBloomFilter.refreshDomain,
                    digest16: CodexRefreshGuardStore.ArchivedExactChainTable.digest16(fromHex: rec.refreshTokenDigest)!
                )
                postFilter.insert(
                    domain: CodexRefreshGuardStore.BurnedChainBloomFilter.accessDomain,
                    digest16: CodexRefreshGuardStore.ArchivedExactChainTable.digest16(fromHex: rec.accessTokenDigest)!
                )
            }
        }
        func makeCleanArchive() -> CodexRefreshGuardStore.ArchivedExactChainTable {
            var table = CodexRefreshGuardStore.ArchivedExactChainTable()
            for i in 0..<CodexRefreshGuardStore.maxArchivedExactChainsPerIdentity {
                let rec = CodexRefreshGuardStore.BurnedChainRecord(
                    refreshTokenDigest: CodexCredentialPolicy.tokenDigest("RT-s45-clean-\(UUID().uuidString)-\(i)"),
                    accessTokenDigest: CodexCredentialPolicy.tokenDigest("AT-s45-clean-\(UUID().uuidString)-\(i)"),
                    accessTokenIssuedAt: Double(now - 2000)
                )
                table.append(rec, fallbackIssuedAt: Double(now - 2000))
            }
            return table
        }
        var postOnlyAT: String?
        for k in 0..<50_000 {
            let candAT = try jwt(iat: now + 600, account: "workspace", jti: "at-s45-postfp-\(k)")
            let candDigest = CodexCredentialPolicy.tokenDigest(candAT)
            if !preFilter.mightContain(domain: CodexRefreshGuardStore.BurnedChainBloomFilter.accessDomain, digestHex: candDigest),
               postFilter.mightContain(domain: CodexRefreshGuardStore.BurnedChainBloomFilter.accessDomain, digestHex: candDigest) {
                postOnlyAT = candAT
                break
            }
        }
        guard let postOnlyAccess = postOnlyAT else {
            preconditionFailure("[§45] failed to find deterministic post-compaction accessDomain Bloom FP")
        }
        let postOnlyAccessDigest = CodexCredentialPolicy.tokenDigest(postOnlyAccess)
        var cleanRT: String?
        for k in 0..<1000 {
            let candRT = "RT-s45-clean-postfp-\(k)"
            let rtHex = CodexCredentialPolicy.tokenDigest(candRT)
            if !postFilter.mightContain(domain: CodexRefreshGuardStore.BurnedChainBloomFilter.refreshDomain, digestHex: rtHex) {
                cleanRT = candRT
                break
            }
        }
        guard let cleanRefresh = cleanRT else {
            preconditionFailure("[§45] failed to find clean refresh token")
        }
        let cleanRefreshDigest = CodexCredentialPolicy.tokenDigest(cleanRefresh)

        func writeGuardDoc(_ doc: CodexRefreshGuardStore.Document) throws {
            try CodexCredentialPolicy.writePrivateAuthData(
                try JSONEncoder().encode(doc),
                to: guardURL,
                homeDirectory: home.path
            )
        }
        func initialDoc(includeStopAOnPath: Bool) -> CodexRefreshGuardStore.Document {
            CodexRefreshGuardStore.Document(
                schemaVersion: 1,
                entriesByIdentity: [
                    identityKey: CodexRefreshGuardStore.Entry(
                        burnedChains: savedBurnedChains,
                        unpersistedStops: [stopRecordC],
                        archivedExactChains: makeCleanArchive(),
                        capacityExceeded: false
                    ),
                    pathKeyA: CodexRefreshGuardStore.Entry(
                        unpersistedStops: includeStopAOnPath ? [stopRecordA] : [],
                        archivedExactChains: archivedTable,
                        overflowFilter: preFilter,
                        overflowEvictedCount: 640,
                        compactedIssuedAtFloor: Double(now - 5000),
                        capacityExceeded: true
                    )
                ]
            )
        }
        let okUsageBody = "{\"plan_type\":\"plus\",\"rate_limit\":{}}"

        // Phase 1a: Normal fetchUsage saturated probe with Stop A on pathKeyA + clean 1024-archive identityKey.
        try writeGuardDoc(initialDoc(includeStopAOnPath: true))
        try writeCandidate(access: postOnlyAccess, refresh: cleanRefresh, to: fileA)
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        StubURLProtocol.respond(usageURL, status: 200, body: okUsageBody)
        var p1aErr: String?
        do { _ = try await provider.fetchUsage(with: credA) } catch let e as ProviderError { p1aErr = e.code }
        let p1aPostCount = StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count
        let p1aGetCount = StubURLProtocol.requestedURLs.filter { $0 == usageURL }.count
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        var p1aFollowUpErr: String?
        do { _ = try await provider.fetchUsage(with: credA) } catch let e as ProviderError { p1aFollowUpErr = e.code }
        let p1aFollowUpReqs = StubURLProtocol.requests.count
        guard case .loaded(let afterP1aDoc) = CodexRefreshGuardStore.load(homeDirectory: home.path),
              let afterP1aId = afterP1aDoc.entriesByIdentity[identityKey],
              let afterP1aPath = afterP1aDoc.entriesByIdentity[pathKeyA] else {
            preconditionFailure("[§45 p1a] guard missing after")
        }
        try staleAuthA.write(to: fileA)
        let p1aRestart = ProviderEngine(
            credentialStore: storeA,
            providersOverride: [provider],
            homeDirectory: home.path,
            snapshotStore: QuotaSnapshotStore.store(homeDirectory: home.path),
            now: { clock.get() }
        )
        let p1aCache = (await p1aRestart.cachedDashboard(ids: ["codex"], spawnBackgroundRefresh: false))
            .providers.first { $0.id == "codex:cred:\(credA.id)" }
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        let p1aLive = (await p1aRestart.fetchAllResults(for: provider, backgroundAutomatic: false, enforceCodexActiveOnly: false))
            .first { $0.id == "codex:cred:\(credA.id)" }
        let p1aChild = try await spawnRaceRestartPoll(homeDir: home.path, authFilePath: fileA.path, accountArg: "workspace")
        check(p1aErr == "refresh_token_reused"
              && p1aPostCount == 0 && p1aGetCount == 1
              && p1aFollowUpErr == "auth_persist_failed" && p1aFollowUpReqs == 0
              && !afterP1aPath.isCapacityExceeded
              && afterP1aPath.overflowEvictedCount == 640 + CodexRefreshGuardStore.compactionBatchSize
              && afterP1aPath.verifiedRecoveryChains.isEmpty
              && afterP1aPath.unpersistedStops.count == 1
              && afterP1aPath.unpersistedStops.first?.consumedTokenFingerprint == fpA
              && afterP1aId.exactArchivedCount == CodexRefreshGuardStore.maxArchivedExactChainsPerIdentity
              && afterP1aId.overflowEvictedCount == 0
              && afterP1aId.overflowFilter == nil
              && afterP1aId.compactedIssuedAtFloor == nil
              && afterP1aId.verifiedRecoveryChains.isEmpty
              && afterP1aId.unpersistedStops.count == 1
              && afterP1aId.unpersistedStops.first?.consumedTokenFingerprint == fpC
              && p1aCache?.summary?.errorCode == "auth_persist_failed"
              && p1aLive?.summary?.errorCode == "auth_persist_failed"
              && StubURLProtocol.requests.isEmpty
              && p1aChild["code"] == "auth_persist_failed" && p1aChild["posts"] == "0" && p1aChild["gets"] == "0",
              "[§45 poll post-compaction access FP + Stop A] rejects without verifiedRecoveryChains, persists compaction only, preserves Stop A & clean identityKey")

        // Phase 1b: Normal fetchUsage pure saturated probe WITHOUT Stop A on fileA.
        try writeGuardDoc(initialDoc(includeStopAOnPath: false))
        try writeCandidate(access: postOnlyAccess, refresh: cleanRefresh, to: fileA)
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        StubURLProtocol.respond(usageURL, status: 200, body: okUsageBody)
        var p1bErr: String?
        do { _ = try await provider.fetchUsage(with: credA) } catch let e as ProviderError { p1bErr = e.code }
        let p1bPostCount = StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count
        let p1bGetCount = StubURLProtocol.requestedURLs.filter { $0 == usageURL }.count
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        var p1bFollowUpErr: String?
        do { _ = try await provider.fetchUsage(with: credA) } catch let e as ProviderError { p1bFollowUpErr = e.code }
        guard case .loaded(let afterP1bDoc) = CodexRefreshGuardStore.load(homeDirectory: home.path),
              let afterP1bId = afterP1bDoc.entriesByIdentity[identityKey],
              let afterP1bPath = afterP1bDoc.entriesByIdentity[pathKeyA] else {
            preconditionFailure("[§45 p1b] guard missing after")
        }
        check(p1bErr == "refresh_token_reused"
              && p1bPostCount == 0 && p1bGetCount == 1
              && p1bFollowUpErr == "refresh_token_reused" && StubURLProtocol.requests.isEmpty
              && !afterP1bPath.isCapacityExceeded
              && afterP1bPath.overflowEvictedCount == 640 + CodexRefreshGuardStore.compactionBatchSize
              && afterP1bPath.verifiedRecoveryChains.isEmpty
              && afterP1bId.exactArchivedCount == CodexRefreshGuardStore.maxArchivedExactChainsPerIdentity
              && afterP1bId.overflowEvictedCount == 0
              && afterP1bId.overflowFilter == nil
              && afterP1bId.verifiedRecoveryChains.isEmpty
              && afterP1bId.unpersistedStops.count == 1,
              "[§45 poll post-compaction access FP no-stop] rejects with 0 verifiedRecoveryChains and follow-up fails closed with 0 HTTP")

        // Phase 2: Explicit reconnect (`fetchUsageForReconnect`) recovers compacted Phase 1a state & clears ONLY Stop A.
        try writeGuardDoc(afterP1aDoc)
        try writeCandidate(access: postOnlyAccess, refresh: cleanRefresh, to: fileA)
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        StubURLProtocol.respond(usageURL, status: 200, body: okUsageBody)
        let p2Usage = try await provider.fetchUsageForReconnect(with: credA)
        let p2PostCount = StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count
        let p2GetCount = StubURLProtocol.requestedURLs.filter { $0 == usageURL }.count
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        StubURLProtocol.respond(usageURL, status: 200, body: okUsageBody)
        let p2FollowUp = try await provider.fetchUsage(with: credA)
        guard case .loaded(let afterP2Doc) = CodexRefreshGuardStore.load(homeDirectory: home.path),
              let afterP2Id = afterP2Doc.entriesByIdentity[identityKey],
              let afterP2Path = afterP2Doc.entriesByIdentity[pathKeyA] else {
            preconditionFailure("[§45 p2] guard missing after")
        }
        check(p2Usage.provider == "codex"
              && p2PostCount == 0 && p2GetCount == 1
              && p2FollowUp.provider == "codex"
              && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.isEmpty
              && StubURLProtocol.requestedURLs.filter { $0 == usageURL }.count == 1
              && afterP2Path.isVerifiedRecovery(accessDigest: postOnlyAccessDigest, refreshDigest: cleanRefreshDigest)
              && afterP2Path.unpersistedStops.isEmpty
              && afterP2Id.exactArchivedCount == CodexRefreshGuardStore.maxArchivedExactChainsPerIdentity
              && afterP2Id.overflowEvictedCount == 0
              && afterP2Id.overflowFilter == nil
              && afterP2Id.compactedIssuedAtFloor == nil
              && afterP2Id.verifiedRecoveryChains.isEmpty
              && afterP2Id.unpersistedStops.count == 1
              && afterP2Id.unpersistedStops.first?.consumedTokenFingerprint == fpC
              && afterP2Id.matchesExactBurned(accessDigest: atDigestA, refreshDigest: rtDigestA),
              "[§45 reconnect compacted access FP ok] recovers access-only Bloom FP (0 POST / 1 GET), clears ONLY Stop A, keeps clean identityKey untouched")

        // Phase 3: Explicit reconnect directly from saturated pre-compaction state compacts & recovers in one step.
        try writeGuardDoc(initialDoc(includeStopAOnPath: true))
        try writeCandidate(access: postOnlyAccess, refresh: cleanRefresh, to: fileA)
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        StubURLProtocol.respond(usageURL, status: 200, body: okUsageBody)
        let p3Usage = try await provider.fetchUsageForReconnect(with: credA)
        let p3PostCount = StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.count
        let p3GetCount = StubURLProtocol.requestedURLs.filter { $0 == usageURL }.count
        StubURLProtocol.install(hosts: ["auth.openai.com", "chatgpt.com"])
        StubURLProtocol.respond(usageURL, status: 200, body: okUsageBody)
        let p3FollowUp = try await provider.fetchUsage(with: credA)
        guard case .loaded(let afterP3Doc) = CodexRefreshGuardStore.load(homeDirectory: home.path),
              let afterP3Id = afterP3Doc.entriesByIdentity[identityKey],
              let afterP3Path = afterP3Doc.entriesByIdentity[pathKeyA] else {
            preconditionFailure("[§45 p3] guard missing after")
        }
        check(p3Usage.provider == "codex"
              && p3PostCount == 0 && p3GetCount == 1
              && p3FollowUp.provider == "codex"
              && StubURLProtocol.requestedURLs.filter { $0 == oauthTokenURL }.isEmpty
              && StubURLProtocol.requestedURLs.filter { $0 == usageURL }.count == 1
              && !afterP3Path.isCapacityExceeded
              && afterP3Path.overflowEvictedCount == 640 + CodexRefreshGuardStore.compactionBatchSize
              && afterP3Path.isVerifiedRecovery(accessDigest: postOnlyAccessDigest, refreshDigest: cleanRefreshDigest)
              && afterP3Path.unpersistedStops.isEmpty
              && afterP3Id.exactArchivedCount == CodexRefreshGuardStore.maxArchivedExactChainsPerIdentity
              && afterP3Id.overflowEvictedCount == 0
              && afterP3Id.overflowFilter == nil
              && afterP3Id.compactedIssuedAtFloor == nil
              && afterP3Id.verifiedRecoveryChains.isEmpty
              && afterP3Id.unpersistedStops.count == 1
              && afterP3Id.unpersistedStops.first?.consumedTokenFingerprint == fpC
              && afterP3Id.matchesExactBurned(accessDigest: atDigestA, refreshDigest: rtDigestA),
              "[§45 reconnect saturated post-compaction access FP ok] compacts & verifies ONLY pathKeyA, clears ONLY Stop A, keeps clean identityKey untouched")
    }
}
