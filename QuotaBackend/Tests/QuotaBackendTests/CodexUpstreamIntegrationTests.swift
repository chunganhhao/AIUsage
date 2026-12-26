import CryptoKit
import XCTest
@testable import QuotaBackend

/// Reset-card reads must use the private credential policy, not upstream's older token selection.
final class CodexUpstreamIntegrationTests: XCTestCase {
    private var directory: URL!
    private let identity = CodexAccountIdentity(accountId: "integration-workspace", userId: "member-a")
    private let endpoint = "https://chatgpt.com/backend-api/wham/rate-limit-reset-credits"
    private let oauth = "https://auth.openai.com/oauth/token"
    private let list = #"{"available_count":1,"credits":[{"id":"chosen","reset_type":"codex_rate_limits","status":"available","expires_at":null}]}"#

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        CodexLinkedCredentialCopies.resetForTesting()
        StubURLProtocol.install(hosts: ["chatgpt.com", "auth.openai.com"])
    }

    override func tearDown() {
        StubURLProtocol.uninstall()
        CodexLinkedCredentialCopies.resetForTesting()
        try? FileManager.default.removeItem(at: directory)
    }

    private func token(_ name: String, issuedAt: Int, user: String = "member-a") throws -> String {
        let payload: [String: Any] = [
            "jti": name, "iat": issuedAt, "exp": Int(Date().timeIntervalSince1970) + 864_000,
            "https://api.openai.com/auth": ["chatgpt_account_id": "integration-workspace", "chatgpt_user_id": user]
        ]
        return try jwt(payload)
    }

    private func jwt(_ payload: [String: Any]) throws -> String {
        let encoded = try JSONSerialization.data(withJSONObject: payload, options: .sortedKeys).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        return "e30.\(encoded).fixture"
    }

    private func write(_ name: String, access: String, refresh: String? = nil, nested: [String: Any]? = nil) throws -> URL {
        let url = directory.appendingPathComponent(name)
        var json: [String: Any] = ["access_token": access, "last_refresh": SharedFormatters.iso8601String(from: Date())]
        if let refresh { json["refresh_token"] = refresh }
        if let nested { json["tokens"] = nested }
        try JSONSerialization.data(withJSONObject: json, options: .sortedKeys).write(to: url)
        return url
    }

    private func credential(_ url: URL, source: URL? = nil) -> AccountCredential {
        var metadata = ["accountId": "integration-workspace", "workspaceUserId": "member-a"]
        if let source { metadata["sourcePath"] = source.path }
        return AccountCredential(providerId: "codex", authMethod: .authFile, credential: url.path, metadata: metadata)
    }

    func testResetListFallsBackToSameSecondAlternateAndHealsOnlyAfterSuccess() async throws {
        let now = Int(Date().timeIntervalSince1970)
        let rejected = try token("flat-rejected", issuedAt: now)
        let accepted = try token("nested-winner", issuedAt: now)
        let own = try write("own.json", access: rejected, refresh: "flat-refresh",
                            nested: ["access_token": accepted, "refresh_token": "nested-refresh"])
        let before = try Data(contentsOf: own)
        StubURLProtocol.respond(endpoint, handler: { request in
            // A speculative candidate must not overwrite either chain before the GET validates it.
            XCTAssertEqual(try? Data(contentsOf: own), before)
            return request.headers["Authorization"] == "Bearer \(accepted)" ? (200, self.list) : (401, "{}")
        })
        let result = try await CodexProvider(homeDirectory: directory.path).fetchResetCredits(with: credential(own), identity: identity)
        XCTAssertEqual(result.availableCount, 1)
        XCTAssertEqual(StubURLProtocol.requests.map { $0.headers["Authorization"] }, ["Bearer \(rejected)", "Bearer \(accepted)"])
        XCTAssertFalse(StubURLProtocol.requestedURLs.contains(oauth))
        let healed = try CodexProvider(homeDirectory: directory.path).loadCredentials(from: own.path)
        XCTAssertEqual(healed.accessToken, accepted)
        XCTAssertEqual(healed.refreshToken, "nested-refresh")
    }

    func testConsumeAdoptsNewerSourceWithoutReplayingRotatedRefreshToken() async throws {
        let now = Int(Date().timeIntervalSince1970)
        let stale = try token("old", issuedAt: now - 100)
        let fresh = try token("new", issuedAt: now)
        let own = try write("own.json", access: stale, refresh: "rotated-out")
        let source = try write("source.json", access: fresh, refresh: "current")
        StubURLProtocol.respond(endpoint, body: list)
        StubURLProtocol.respond(endpoint + "/consume", body: #"{"code":"reset","windows_reset":2}"#)
        let operations = CodexResetCreditsOperations(journalURL: directory.appendingPathComponent("journal.json"),
                                                    provider: CodexProvider(homeDirectory: directory.path))
        let result = try await operations.consume(credential: credential(own, source: source), identity: identity, creditID: "chosen")
        XCTAssertEqual(result.code, .reset)
        XCTAssertEqual(StubURLProtocol.requests.map(\.method), ["GET", "POST"])
        XCTAssertTrue(StubURLProtocol.requests.allSatisfy { $0.headers["Authorization"] == "Bearer \(fresh)" })
        XCTAssertEqual(try CodexProvider(homeDirectory: directory.path).loadCredentials(from: own.path).refreshToken, "current")
    }

    func testFailedSourceReadNeverOverwritesManagedCopy() async throws {
        let now = Int(Date().timeIntervalSince1970)
        let old = try token("own", issuedAt: now - 100)
        let sourceToken = try token("source", issuedAt: now)
        let own = try write("own.json", access: old)
        let source = try write("source.json", access: sourceToken)
        let before = try Data(contentsOf: own)
        StubURLProtocol.respond(endpoint, handler: { request in
            request.headers["Authorization"] == "Bearer \(old)" ? (401, "{}") : (500, "{}")
        })
        do {
            _ = try await CodexProvider(homeDirectory: directory.path).fetchResetCredits(with: credential(own, source: source), identity: identity)
            XCTFail("Failed recovery read must propagate")
        } catch { XCTAssertEqual((error as? ProviderError)?.code, "reset_list_failed") }
        XCTAssertEqual(try Data(contentsOf: own), before)
        XCTAssertEqual(StubURLProtocol.requests.count, 2)
    }

    func testResetRejectsInternalJWTIdentityConflictBeforeAnyRequest() async throws {
        let now = Int(Date().timeIntervalSince1970)
        let own = try write("own.json", access: token("access", issuedAt: now))
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: own)) as? [String: Any])
        json["id_token"] = try token("id", issuedAt: now, user: "member-b")
        try JSONSerialization.data(withJSONObject: json).write(to: own)
        let provider = CodexProvider(homeDirectory: directory.path)
        let creds = try provider.loadCredentials(from: own.path)
        XCTAssertTrue(creds.hasInternalIdentityConflict)
        XCTAssertThrowsError(try provider.validateResetIdentity(creds, identity: identity))
        do {
            _ = try await provider.fetchResetCredits(with: credential(own), identity: identity)
            XCTFail("Conflicting identity must not read reset cards")
        } catch { XCTAssertEqual((error as? ProviderError)?.code, "account_mismatch") }
        XCTAssertTrue(StubURLProtocol.requests.isEmpty)
    }

    func testResetCountsRejectBooleansFractionsAndNegativeValues() throws {
        let provider = CodexProvider(homeDirectory: directory.path)
        for raw in ["true", "false", "-1", "1.5", "null", "\"3\""] {
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data("{\"rate_limit_reset_credits\":{\"available_count\":\(raw)}}".utf8)) as? [String: Any])
            let usage = provider.parseResponse(json, accountId: "integration-workspace", source: SourceInfo(mode: "manual", type: "fixture"), fallbackEmail: nil)
            XCTAssertNil(usage.codexResetCreditsAvailableCount, raw)
        }
    }

    private func recursiveArchiveManifest(at root: URL) throws -> [String] {
        let fm = FileManager.default
        let resolvedRoot = root.resolvingSymlinksInPath().standardizedFileURL
        guard let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: []
        ) else { return [] }
        var entries: [String] = []
        for case let item as URL in enumerator {
            let values = try item.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            let resolvedItem = item.resolvingSymlinksInPath().standardizedFileURL
            let rel = resolvedItem.path.replacingOccurrences(of: resolvedRoot.path + "/", with: "")
            if values.isSymbolicLink == true {
                let target = (try? fm.destinationOfSymbolicLink(atPath: item.path)) ?? ""
                entries.append("L:\(rel)->\(target)")
                enumerator.skipDescendants()
            } else if values.isRegularFile == true {
                let data = try Data(contentsOf: item)
                let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                entries.append("F:\(rel):\(data.count):\(digest)")
            }
        }
        return entries.sorted()
    }

    func testUsageAndResetReadNeverMutateLegacyCPAAuthFiles() async throws {
        let folder = "Library/Application Support/AIUsage/CLIProxyAPI/auth"
        let archiveDir = directory.appendingPathComponent(folder, isDirectory: true)
        try FileManager.default.createDirectory(at: archiveDir, withIntermediateDirectories: true)
        let own = try write(folder + "/aiusage-codex-fixture.json", access: token("monthly", issuedAt: Int(Date().timeIntervalSince1970)), refresh: "arch-r0")
        var auth = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: own)) as? [String: Any])
        auth["type"] = "codex"
        auth["account_id"] = "integration-workspace"
        auth["user_id"] = "member-a"
        try JSONSerialization.data(withJSONObject: auth).write(to: own)
        let preExistingLock = archiveDir.appendingPathComponent("preexisting.lock")
        try Data("keep-me".utf8).write(to: preExistingLock)
        try CodexPoolProtectionSettings.setEnabled(true, homeDirectory: directory.path)

        let staleArchive = archiveDir.appendingPathComponent("nested/stale-cpa.json")
        try FileManager.default.createDirectory(at: staleArchive.deletingLastPathComponent(), withIntermediateDirectories: true)
        let staleAccess = try token("arch-stale", issuedAt: Int(Date().timeIntervalSince1970) - 9 * 86_400)
        let freshAccess = try token("arch-fresh", issuedAt: Int(Date().timeIntervalSince1970))
        try JSONSerialization.data(withJSONObject: [
            "type": "codex",
            "account_id": "integration-workspace",
            "user_id": "member-a",
            "last_refresh": "2020-01-01T00:00:00Z",
            "access_token": staleAccess,
            "refresh_token": "stale-arch-r0"
        ]).write(to: staleArchive)

        let linkDir = directory.appendingPathComponent("outside-aliases", isDirectory: true)
        try FileManager.default.createDirectory(at: linkDir, withIntermediateDirectories: true)
        let outsideTarget = linkDir.appendingPathComponent("outside-target.json")
        try JSONSerialization.data(withJSONObject: [
            "type": "codex",
            "account_id": "integration-workspace",
            "user_id": "member-a",
            "last_refresh": "2020-01-01T00:00:00Z",
            "access_token": staleAccess,
            "id_token": staleAccess,
            "refresh_token": "r-outside-orig"
        ]).write(to: outsideTarget)
        let insideSymlinkOut = archiveDir.appendingPathComponent("inside-symlink-out.json")
        let symlinkToArchiveFile = linkDir.appendingPathComponent("alias-file.json")
        let symlinkToArchiveDir = linkDir.appendingPathComponent("alias-dir")
        let symlinkToNestedDir = linkDir.appendingPathComponent("alias-nested-dir")
        let brokenHop1 = linkDir.appendingPathComponent("broken-hop1.json")
        let brokenHop2 = linkDir.appendingPathComponent("broken-hop2.json")
        try FileManager.default.createSymbolicLink(at: insideSymlinkOut, withDestinationURL: outsideTarget)
        try FileManager.default.createSymbolicLink(at: symlinkToArchiveFile, withDestinationURL: own)
        try FileManager.default.createSymbolicLink(at: symlinkToArchiveDir, withDestinationURL: archiveDir)
        try FileManager.default.createSymbolicLink(at: symlinkToNestedDir, withDestinationURL: staleArchive.deletingLastPathComponent())
        try FileManager.default.createSymbolicLink(atPath: brokenHop1.path, withDestinationPath: archiveDir.appendingPathComponent("nonexistent/missing.json").path)
        try FileManager.default.createSymbolicLink(atPath: brokenHop2.path, withDestinationPath: "broken-hop1.json")
        let nestedViaDirAlias = symlinkToArchiveDir.appendingPathComponent("nested/stale-cpa.json")
        let dotDotViaNestedAlias = symlinkToNestedDir.path + "/../missing-dotdot.json"
        let upperArchivePath = directory.appendingPathComponent("Library/Application Support/AIUsage/CLIPROXYAPI/AUTH/nested/stale-cpa.json").path
        XCTAssertTrue(CodexCredentialPolicy.isLegacyCPAArchivePath(brokenHop1.path, homeDirectory: directory.path))
        XCTAssertTrue(CodexCredentialPolicy.isLegacyCPAArchivePath(brokenHop2.path, homeDirectory: directory.path))
        XCTAssertTrue(CodexCredentialPolicy.isLegacyCPAArchivePath(dotDotViaNestedAlias, homeDirectory: directory.path))
        XCTAssertTrue(CodexCredentialPolicy.isLegacyCPAArchivePath(upperArchivePath, homeDirectory: directory.path))
        XCTAssertTrue(CodexCredentialPolicy.isLegacyCPAArchivePath("~/Library/Application Support/AIUsage/CLIProxyAPI/auth/fixture.json"))
        XCTAssertFalse(CodexCredentialPolicy.isLegacyCPAArchivePath(outsideTarget.path, homeDirectory: directory.path))

        let provider = CodexProvider(homeDirectory: directory.path)
        let before = try Data(contentsOf: own)
        let manifestBefore = try recursiveArchiveManifest(at: archiveDir)

        // 1. Fresh archive read (reset credits + usage) leaves recursive manifest identical (0 locks created, preexisting.lock kept)
        StubURLProtocol.respond(endpoint, body: list)
        _ = try await provider.fetchResetCredits(with: credential(own), identity: identity)
        XCTAssertEqual(try Data(contentsOf: own), before, "Reset-card reads must not mutate legacy CPA files")
        XCTAssertEqual(try recursiveArchiveManifest(at: archiveDir), manifestBefore)

        StubURLProtocol.respond("https://chatgpt.com/backend-api/wham/usage", body: #"{"plan_type":"self_serve_business_usage_based","spend_control":{"individual_limit":{"limit":"1000","used":"980","used_percent":98}}}"#)
        let usage = try await provider.fetchUsage(with: credential(own))
        XCTAssertNil(usage.extra["circuitBreakerTripped"])
        XCTAssertEqual(try recursiveArchiveManifest(at: archiveDir), manifestBefore, "Codex usage fetch must not mutate or lock legacy CPA directory")

        // 2. Stale direct archive & symlink aliases never trigger OAuth refresh or write locks into archive
        let oauthResponseData = try JSONSerialization.data(withJSONObject: ["access_token": freshAccess, "refresh_token": "r-new"])
        StubURLProtocol.respond(oauth, body: String(decoding: oauthResponseData, as: UTF8.self))
        StubURLProtocol.respond("https://chatgpt.com/backend-api/wham/usage", handler: { req in
            req.headers["Authorization"] == "Bearer \(freshAccess)" ? (200, #"{"plan_type":"team"}"#) : (401, "{}")
        })
        let oauthCountBeforeDirect = StubURLProtocol.requestedURLs.filter { $0 == oauth }.count
        for target in [own, staleArchive, symlinkToArchiveFile, nestedViaDirAlias] {
            _ = try? await provider.fetchUsage(with: credential(target))
        }
        XCTAssertEqual(StubURLProtocol.requestedURLs.filter { $0 == oauth }.count, oauthCountBeforeDirect,
                       "Archive-only credentials must not burn single-use OAuth refresh tokens")
        XCTAssertEqual(try recursiveArchiveManifest(at: archiveDir), manifestBefore, "Symlink aliases and stale archive reads must not alter archive")

        // 3. Direct persist sink refuses archive paths, symlink aliases, and inside-archive symlinks
        let origLoaded = try provider.loadCredentials(from: own.path)
        let outsideTargetBefore = try Data(contentsOf: outsideTarget)
        let minted = CodexProvider.Credentials(
            authFile: own.path, accessToken: freshAccess, refreshToken: "r-new", idToken: origLoaded.idToken,
            accountId: origLoaded.accountId, accountEmail: origLoaded.accountEmail, jwtPlanType: origLoaded.jwtPlanType,
            jwtUserId: origLoaded.jwtUserId, needsRefresh: false, isApiKeyMode: false
        )
        provider.persistRefreshedCredentials(minted, replacing: origLoaded, to: own.path)
        provider.persistRefreshedCredentials(minted, replacing: origLoaded, to: symlinkToArchiveFile.path)
        provider.persistRefreshedCredentials(minted, replacing: origLoaded, to: nestedViaDirAlias.path)
        provider.persistRefreshedCredentials(minted, replacing: try provider.loadCredentials(from: outsideTarget.path), to: insideSymlinkOut.path)
        XCTAssertEqual(try Data(contentsOf: outsideTarget), outsideTargetBefore)
        XCTAssertEqual(try recursiveArchiveManifest(at: archiveDir), manifestBefore)

        // 4. Managed Codex copy outside archive whose saved sourcePath points to archive refreshes & writes normally without touching archive
        let managedOutside = linkDir.appendingPathComponent("managed-own.json")
        try JSONSerialization.data(withJSONObject: [
            "last_refresh": "2020-01-01T00:00:00Z",
            "tokens": ["account_id": "integration-workspace", "id_token": staleAccess, "access_token": staleAccess, "refresh_token": "r-managed"]
        ]).write(to: managedOutside)
        _ = try await provider.fetchUsage(with: credential(managedOutside, source: symlinkToArchiveFile))
        XCTAssertEqual(try provider.loadCredentials(from: managedOutside.path).accessToken, freshAccess)

        // 5. Switch flush & warmup healing skip archive/aliases while healing writable copies outside archive
        let liveNewer = linkDir.appendingPathComponent("live-newer.json")
        let flushOutside = linkDir.appendingPathComponent("flush-outside.json")
        let warmupOutside = linkDir.appendingPathComponent("warmup-outside.json")
        let stagedNewer = linkDir.appendingPathComponent("staged-newer.json")
        let newerEpoch = Int(Date().timeIntervalSince1970) + 10
        let newerAccess = try token("arch-newer", issuedAt: newerEpoch)
        let staleData = try JSONSerialization.data(withJSONObject: [
            "last_refresh": "2020-01-01T00:00:00Z",
            "tokens": ["account_id": "integration-workspace", "id_token": staleAccess, "access_token": staleAccess, "refresh_token": "r-stale-out"]
        ])
        let newerData = try JSONSerialization.data(withJSONObject: [
            "last_refresh": SharedFormatters.iso8601String(from: Date(timeIntervalSince1970: TimeInterval(newerEpoch))),
            "tokens": ["account_id": "integration-workspace", "id_token": newerAccess, "access_token": newerAccess, "refresh_token": "r-newer-out"]
        ])
        try newerData.write(to: liveNewer)
        try newerData.write(to: stagedNewer)
        try staleData.write(to: flushOutside)
        try staleData.write(to: warmupOutside)
        let flushedCount = CodexCredentialPolicy.flushLiveAuthToManagedCopies(
            candidatePaths: [liveNewer.path],
            excludingIdentity: CodexAccountIdentity(accountId: "other-ws", userId: "other-u"),
            loadCredentials: { [credential(staleArchive), credential(symlinkToArchiveFile), credential(flushOutside)] },
            homeDirectory: directory.path
        )
        XCTAssertEqual(flushedCount, 1)
        XCTAssertEqual(try provider.loadCredentials(from: flushOutside.path).accessToken, newerAccess)

        let healOk = OfficialWarmupProcess.healStagedCodexAuth(
            stagedAuth: stagedNewer,
            stagedBaselineData: staleData,
            destinations: [staleArchive.path, symlinkToArchiveFile.path, insideSymlinkOut.path, warmupOutside.path],
            expectedIdentity: identity,
            boundary: ManagedAuthImportBoundary(bundleIdentifier: "com.test", applicationSupportDirectory: linkDir.appendingPathComponent("AppSupport")),
            homeURL: directory
        )
        XCTAssertTrue(healOk)
        XCTAssertEqual(try provider.loadCredentials(from: warmupOutside.path).accessToken, newerAccess)
        XCTAssertEqual(try Data(contentsOf: outsideTarget), outsideTargetBefore)
        XCTAssertEqual(try recursiveArchiveManifest(at: archiveDir), manifestBefore)
        XCTAssertTrue(FileManager.default.fileExists(atPath: preExistingLock.path), "Pre-existing lock in archive must not be deleted")
    }

    func testNativeUserAndLegacySubjectUseSeparateNamespacesInEitherDirection() throws {
        let native = try token("native", issuedAt: Int(Date().timeIntervalSince1970))
        let legacy = try jwt(["sub": "auth0-legacy"])
        for (access, id) in [(native, legacy), (legacy, native)] {
            let selected = CodexAccountIdentity(authJSON: ["tokens": ["access_token": access, "id_token": id]])
            XCTAssertEqual(selected.nativeKey, identity.nativeKey)
            let pair = CodexAccountIdentity.tokenPairIdentities(access, id)
            XCTAssertFalse(pair.access.conflicts(with: pair.id))
        }
        // External candidate identities still use subject fallback and strict conflict checks.
        XCTAssertEqual(CodexAccountIdentity.tokenIdentity(legacy).userId, "auth0-legacy")
        XCTAssertTrue(CodexAccountIdentity.tokenIdentity(native).conflicts(with: CodexAccountIdentity.tokenIdentity(legacy)))
    }

    func testExplicitNativeUserAndAccountMismatchesStillRejectTokenPair() throws {
        let native = try token("native", issuedAt: Int(Date().timeIntervalSince1970))
        let otherUser = try token("other-user", issuedAt: Int(Date().timeIntervalSince1970), user: "member-b")
        let otherAccount = try jwt(["sub": "auth0-legacy", "https://api.openai.com/auth": ["chatgpt_account_id": "different-workspace"]])
        for other in [otherUser, otherAccount] {
            for (access, id) in [(native, other), (other, native)] {
                let selected = CodexAccountIdentity(authJSON: ["tokens": ["access_token": access, "id_token": id]])
                XCTAssertNil(selected.nativeKey)
                let pair = CodexAccountIdentity.tokenPairIdentities(access, id)
                XCTAssertTrue(pair.access.conflicts(with: pair.id))
            }
        }
    }

    func testSameNativeIdentityIgnoresChangedEmailButUnknownUserKeepsEmailGuard() throws {
        let auth = ["chatgpt_account_id": "integration-workspace", "chatgpt_user_id": "member-a"]
        let access = try jwt(["email": "old@example.invalid", "https://api.openai.com/auth": auth])
        let id = try jwt(["email": "new@example.invalid", "https://api.openai.com/auth": auth])
        XCTAssertEqual(CodexAccountIdentity(authJSON: ["tokens": ["access_token": access, "id_token": id]]).nativeKey, identity.nativeKey)
        XCTAssertTrue(CodexAccountIdentity.tokenIdentity(access).matches(CodexAccountIdentity.tokenIdentity(id)))
        let legacy = try jwt(["sub": "legacy", "email": "new@example.invalid"])
        let pair = CodexAccountIdentity.tokenPairIdentities(access, legacy)
        XCTAssertTrue(pair.access.conflicts(with: pair.id), "Without two native IDs, different emails must still fail closed")
        XCTAssertNil(CodexAccountIdentity(authJSON: ["tokens": ["access_token": access, "id_token": legacy]]).nativeKey)
    }

    func testPureSubjectFallbackMismatchStillRejectsAndMatchingSubjectIsLastResort() throws {
        let access = try jwt(["sub": "legacy-a", "email": "same@example.invalid"])
        let id = try jwt(["sub": "legacy-b", "email": "same@example.invalid"])
        let pair = CodexAccountIdentity.tokenPairIdentities(access, id)
        XCTAssertTrue(pair.access.conflicts(with: pair.id))
        XCTAssertNil(CodexAccountIdentity(authJSON: ["tokens": ["access_token": access, "id_token": id]]).userId)
        XCTAssertEqual(CodexAccountIdentity(authJSON: ["tokens": ["access_token": access, "id_token": access]]).userId, "legacy-a")
        let own = try write("fallback-subjects.json", access: access)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: own)) as? [String: Any])
        json["id_token"] = id
        try JSONSerialization.data(withJSONObject: json).write(to: own)
        XCTAssertTrue(try CodexProvider(homeDirectory: directory.path).loadCredentials(from: own.path).hasInternalIdentityConflict)
    }

    func testResetAndAutomaticUsageAcceptNativeAccessWithLegacyIDSubject() async throws {
        let own = try write("own.json", access: token("native", issuedAt: Int(Date().timeIntervalSince1970)))
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: own)) as? [String: Any])
        json["id_token"] = try jwt(["sub": "auth0-legacy"])
        try JSONSerialization.data(withJSONObject: json).write(to: own)
        let provider = CodexProvider(homeDirectory: directory.path)
        let creds = try provider.loadCredentials(from: own.path)
        XCTAssertFalse(creds.hasInternalIdentityConflict)
        XCTAssertEqual(creds.jwtUserId, "member-a")
        StubURLProtocol.respond(endpoint, body: list)
        _ = try await provider.fetchResetCredits(with: credential(own), identity: identity)
        let authFolder = directory.appendingPathComponent(".codex")
        try FileManager.default.createDirectory(at: authFolder, withIntermediateDirectories: true)
        try Data(contentsOf: own).write(to: authFolder.appendingPathComponent("auth.json"))
        StubURLProtocol.respond("https://chatgpt.com/backend-api/wham/usage", body: #"{"plan_type":"plus"}"#)
        let usage = try await provider.fetchUsage()
        XCTAssertEqual(usage.extra["userId"]?.value as? String, "member-a")
        XCTAssertFalse(StubURLProtocol.requestedURLs.contains(oauth))
    }

    func testOAuthPairNamespaceFixRetainsCrossAccountAndNativeUserGuards() async throws {
        let now = Int(Date().timeIntervalSince1970)
        let valid = try token("new", issuedAt: now)
        let legacy = try jwt(["sub": "auth0-legacy"])
        let otherAccount = try jwt(["https://api.openai.com/auth": ["chatgpt_account_id": "other-workspace", "chatgpt_user_id": "member-a"]])
        let otherUser = try token("other", issuedAt: now, user: "member-b")
        for (index, responseTokens) in [(valid, legacy), (otherAccount, legacy), (otherUser, legacy),
                                         (valid, otherUser), (valid, otherAccount)].enumerated() {
            let iterHome = directory.appendingPathComponent("iter-\(index)", isDirectory: true)
            try FileManager.default.createDirectory(at: iterHome, withIntermediateDirectories: true)
            let provider = CodexProvider(homeDirectory: iterHome.path)
            let own = try write("refresh-\(index).json", access: token("old-\(index)", issuedAt: now - 100), refresh: "old-refresh-\(index)")
            var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: own)) as? [String: Any])
            json["last_refresh"] = "2020-01-01T00:00:00Z"
            json["id_token"] = legacy
            try JSONSerialization.data(withJSONObject: json).write(to: own)
            let before = try Data(contentsOf: own)
            let response = try JSONSerialization.data(withJSONObject: ["access_token": responseTokens.0, "id_token": responseTokens.1, "refresh_token": "new-refresh"])
            StubURLProtocol.respond(oauth, body: String(decoding: response, as: UTF8.self))
            let creds = try provider.loadCredentials(from: own.path)
            do {
                let refreshed = try await provider.performSerializedRefresh(creds, fallbackRefreshToken: "old-refresh-\(index)", persistTo: [own.path])
                XCTAssertEqual(index, 0, "Cross-account/member refresh must not succeed")
                XCTAssertEqual(refreshed.jwtUserId, "member-a")
                XCTAssertEqual(try provider.loadCredentials(from: own.path).accessToken, valid)
            } catch {
                XCTAssertNotEqual(index, 0, "Native access plus legacy ID subject must refresh successfully")
                XCTAssertEqual((error as? ProviderError)?.code, "account_mismatch")
                XCTAssertEqual(try Data(contentsOf: own), before)
            }
        }
    }

    func testWorkspaceSwitchedAuthResolvesActiveBusinessWorkspaceRefreshAndIsolation() async throws {
        let now = Int(Date().timeIntervalSince1970)
        let plusIdToken = try jwt([
            "email": "dual@example.invalid",
            "sub": "google-oauth2|dual",
            "iat": now - 10_000,
            "exp": now - 3_600,
            "https://api.openai.com/auth": [
                "chatgpt_account_id": "plus-ws",
                "chatgpt_plan_type": "plus",
                "chatgpt_user_id": "member-dual"
            ]
        ])
        let bizAccess = try jwt([
            "iat": now - 100,
            "exp": now + 86_400,
            "https://api.openai.com/auth": [
                "chatgpt_account_id": "biz-ws",
                "chatgpt_plan_type": "team",
                "chatgpt_user_id": "member-dual",
                "chatgpt_account_is_fedramp": true
            ]
        ])
        let bizRefreshedAccess = try jwt([
            "iat": now,
            "exp": now + 172_800,
            "https://api.openai.com/auth": [
                "chatgpt_account_id": "biz-ws",
                "chatgpt_plan_type": "team",
                "chatgpt_user_id": "member-dual",
                "chatgpt_account_is_fedramp": true
            ]
        ])
        let plusAccess = try jwt([
            "iat": now - 10_000,
            "exp": now + 86_400,
            "https://api.openai.com/auth": [
                "chatgpt_account_id": "plus-ws",
                "chatgpt_plan_type": "plus",
                "chatgpt_user_id": "member-dual"
            ]
        ])
        let switchedJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "other_sessions": [["account_id": "kept-session"]],
            "tokens": [
                "account_id": "biz-ws",
                "access_token": bizAccess,
                "id_token": plusIdToken,
                "refresh_token": "rt-biz-1",
                "login_owner_id": "owner-biz",
                "oauth_provenance": ["issuer": "https://auth.openai.com", "client_id": "app_custom_test"]
            ]
        ]
        let switchedURL = directory.appendingPathComponent("switched.json")
        try JSONSerialization.data(withJSONObject: switchedJSON, options: .sortedKeys).write(to: switchedURL)

        let identity = CodexAccountIdentity(authJSON: switchedJSON)
        XCTAssertEqual(identity.accountId, "biz-ws")
        XCTAssertEqual(identity.userId, "member-dual")
        XCTAssertEqual(identity.email, "dual@example.invalid")
        XCTAssertEqual(CodexAccountIdentity.effectiveJWTPlanType(fromAuthJSON: switchedJSON), "team")
        let principal = try XCTUnwrap(CodexAccountIdentity.rendererPrincipal(fromAuthJSON: switchedJSON))
        XCTAssertEqual(principal.accountId, "biz-ws")
        XCTAssertEqual(principal.userId, "member-dual")

        let selection = try XCTUnwrap(CodexCredentialPolicy.resolveEffectiveAuthSelection(from: switchedJSON))
        XCTAssertTrue(selection.isWorkspaceSwitched)
        XCTAssertFalse(selection.idConflictsWithAccess)
        XCTAssertEqual(selection.idToken, plusIdToken)

        let provider = CodexProvider(homeDirectory: directory.path)
        let creds = try provider.loadCredentials(from: switchedURL.path)
        XCTAssertFalse(creds.hasInternalIdentityConflict)
        XCTAssertEqual(creds.accountId, "biz-ws")
        XCTAssertEqual(creds.jwtPlanType, "team")
        XCTAssertEqual(creds.accountEmail, "dual@example.invalid")
        XCTAssertTrue(creds.isFedrampAccount)
        XCTAssertEqual(creds.oauthIssuer, "https://auth.openai.com")
        XCTAssertEqual(creds.oauthClientId, "app_custom_test")
        XCTAssertEqual(CodexQuotaPollingPolicy.verifiedNativeIdentity(atPath: switchedURL.path)?.nativeKey, "codex:account:biz-ws:user:member-dual")

        let bizCred = AccountCredential(
            providerId: "codex",
            authMethod: .authFile,
            credential: switchedURL.path,
            metadata: ["accountId": "biz-ws", "workspaceUserId": "member-dual"]
        )
        StubURLProtocol.respond("https://chatgpt.com/backend-api/wham/usage", body: #"{"plan_type":"team","rate_limit":{"allowed":true,"primary_window":{"used_percent":10,"limit_window_seconds":18000}}}"#)
        let usage = try await provider.fetchUsage(with: bizCred)
        XCTAssertEqual(usage.accountPlan, "Business")
        XCTAssertEqual(usage.usageAccountId, "biz-ws")
        XCTAssertEqual(StubURLProtocol.requests.last?.headers["ChatGPT-Account-Id"], "biz-ws")
        XCTAssertEqual(StubURLProtocol.requests.last?.headers["X-OpenAI-Fedramp"], "true")

        StubURLProtocol.respond(endpoint, body: list)
        let resets = try await provider.fetchResetCredits(with: bizCred, identity: identity)
        XCTAssertEqual(resets.availableCount, 1)
        XCTAssertEqual(StubURLProtocol.requests.last?.headers["X-OpenAI-Fedramp"], "true")

        // OAuth refresh omitting id_token preserves retained pre-switch id_token, keeps team plan, and keeps unknown keys
        let staleSwitchedURL = directory.appendingPathComponent("switched-stale.json")
        var staleJSON = switchedJSON
        staleJSON["last_refresh"] = "2020-01-01T00:00:00Z"
        try JSONSerialization.data(withJSONObject: staleJSON, options: .sortedKeys).write(to: staleSwitchedURL)
        StubURLProtocol.respond(oauth, handler: { req in
            let body = req.body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            XCTAssertEqual(body?["client_id"] as? String, "app_custom_test")
            return (200, try! String(decoding: JSONSerialization.data(withJSONObject: [
                "access_token": bizRefreshedAccess, "refresh_token": "rt-biz-2"
            ]), as: UTF8.self))
        })
        let staleCreds = try provider.loadCredentials(from: staleSwitchedURL.path)
        let refreshed = try await provider.performSerializedRefresh(staleCreds, fallbackRefreshToken: "rt-biz-1", persistTo: [staleSwitchedURL.path])
        XCTAssertEqual(refreshed.jwtPlanType, "team")
        XCTAssertEqual(refreshed.accessToken, bizRefreshedAccess)
        let persisted = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: staleSwitchedURL)) as? [String: Any])
        XCTAssertNotNil(persisted["other_sessions"])
        let persistedTokens = try XCTUnwrap(persisted["tokens"] as? [String: Any])
        XCTAssertEqual(persistedTokens["login_owner_id"] as? String, "owner-biz")
        XCTAssertNotNil(persistedTokens["oauth_provenance"])

        // OAuth refresh returning a FRESH mismatched id_token must STILL fail closed with account_mismatch.
        // Use an independent unburned refresh token/access pair on an isolated home directory so the durable
        // guard from the previous successful rotation cannot mask the mismatch check.
        let badHome = directory.appendingPathComponent("bad-refresh-home", isDirectory: true)
        try FileManager.default.createDirectory(at: badHome, withIntermediateDirectories: true)
        let badProvider = CodexProvider(homeDirectory: badHome.path)
        let badBizAccess = try jwt([
            "iat": now - 200,
            "exp": now + 86_400,
            "https://api.openai.com/auth": [
                "chatgpt_account_id": "biz-ws",
                "chatgpt_plan_type": "team",
                "chatgpt_user_id": "member-dual",
                "chatgpt_account_is_fedramp": true
            ]
        ])
        let badRefreshURL = badHome.appendingPathComponent("switched-bad-refresh.json")
        let badStaleJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "last_refresh": "2020-01-01T00:00:00Z",
            "tokens": [
                "account_id": "biz-ws",
                "access_token": badBizAccess,
                "id_token": plusIdToken,
                "refresh_token": "rt-biz-unburned-bad-id"
            ]
        ]
        let badBefore = try JSONSerialization.data(withJSONObject: badStaleJSON, options: .sortedKeys)
        try badBefore.write(to: badRefreshURL)
        let oauthCountBeforeBad = StubURLProtocol.requestedURLs.filter { $0 == oauth }.count
        StubURLProtocol.respond(oauth, handler: { _ in
            (200, try! String(decoding: JSONSerialization.data(withJSONObject: [
                "access_token": bizRefreshedAccess, "id_token": plusIdToken, "refresh_token": "rt-bad"
            ]), as: UTF8.self))
        })
        do {
            _ = try await badProvider.performSerializedRefresh(try badProvider.loadCredentials(from: badRefreshURL.path), fallbackRefreshToken: "rt-biz-unburned-bad-id", persistTo: [badRefreshURL.path])
            XCTFail("Fresh mismatched id_token returned from OAuth must be rejected")
        } catch {
            XCTAssertEqual((error as? ProviderError)?.code, "account_mismatch")
        }
        XCTAssertEqual(StubURLProtocol.requestedURLs.filter { $0 == oauth }.count, oauthCountBeforeBad + 1)
        XCTAssertEqual(try Data(contentsOf: badRefreshURL), badBefore)

        // flushLiveAuthToManagedCopies syncs Business copy without touching Plus copy
        let bizCopy = directory.appendingPathComponent("copy-biz.json")
        let plusCopy = directory.appendingPathComponent("copy-plus.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": "2020-01-01T00:00:00Z",
            "tokens": ["account_id": "biz-ws", "access_token": bizAccess, "id_token": bizAccess, "refresh_token": "rt-old-biz"]
        ]).write(to: bizCopy)
        let plusData = try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": "2020-01-01T00:00:00Z",
            "tokens": ["account_id": "plus-ws", "access_token": plusAccess, "id_token": plusIdToken, "refresh_token": "rt-plus"]
        ])
        try plusData.write(to: plusCopy)
        let flushed = CodexCredentialPolicy.flushLiveAuthToManagedCopies(
            candidatePaths: [staleSwitchedURL.path],
            excludingIdentity: CodexAccountIdentity(accountId: "other", userId: "other"),
            loadCredentials: { [
                AccountCredential(providerId: "codex", authMethod: .authFile, credential: bizCopy.path, metadata: ["accountId": "biz-ws", "workspaceUserId": "member-dual"]),
                AccountCredential(providerId: "codex", authMethod: .authFile, credential: plusCopy.path, metadata: ["accountId": "plus-ws", "workspaceUserId": "member-dual"])
            ] },
            homeDirectory: directory.path
        )
        XCTAssertEqual(flushed, 1)
        XCTAssertEqual(try provider.loadCredentials(from: bizCopy.path).accessToken, bizRefreshedAccess)
        XCTAssertEqual(try Data(contentsOf: plusCopy), plusData)
    }

    func testWorkspaceSwitchRejectsUnsafeMismatches() throws {
        let now = Int(Date().timeIntervalSince1970)
        func mk(_ acct: String, _ user: String, email: String? = "dual@example.invalid", iat: Int? = nil) throws -> String {
            var payload: [String: Any] = [
                "exp": now + 3600,
                "https://api.openai.com/auth": ["chatgpt_account_id": acct, "chatgpt_user_id": user]
            ]
            if let iat { payload["iat"] = iat }
            if let email { payload["email"] = email }
            return try jwt(payload)
        }
        let bizAccess = try mk("biz-ws", "member-dual", iat: now)
        let plusId = try mk("plus-ws", "member-dual", iat: now - 1000)
        let otherUserId = try mk("plus-ws", "member-other", iat: now - 1000)
        let otherEmailId = try mk("plus-ws", "member-dual", email: "other@example.invalid", iat: now - 1000)
        let sameIatId = try mk("plus-ws", "member-dual", iat: now)
        let newerIatId = try mk("plus-ws", "member-dual", iat: now + 60)
        let missingIatId = try mk("plus-ws", "member-dual", iat: nil)
        let legacySub = try jwt(["iat": now - 1000, "sub": "legacy-sub", "https://api.openai.com/auth": ["chatgpt_account_id": "plus-ws"]])

        XCTAssertTrue(CodexAccountIdentity.isWorkspaceSwitchedTokenPair(accessToken: bizAccess, idToken: plusId, explicitAccountId: "biz-ws"))
        XCTAssertFalse(CodexAccountIdentity.isWorkspaceSwitchedTokenPair(accessToken: bizAccess, idToken: otherUserId, explicitAccountId: "biz-ws"))
        XCTAssertFalse(CodexAccountIdentity.isWorkspaceSwitchedTokenPair(accessToken: bizAccess, idToken: plusId, explicitAccountId: nil))
        XCTAssertFalse(CodexAccountIdentity.isWorkspaceSwitchedTokenPair(accessToken: bizAccess, idToken: plusId, explicitAccountId: "plus-ws"))
        XCTAssertFalse(CodexAccountIdentity.isWorkspaceSwitchedTokenPair(accessToken: bizAccess, idToken: legacySub, explicitAccountId: "biz-ws"))
        XCTAssertFalse(CodexAccountIdentity.isWorkspaceSwitchedTokenPair(accessToken: bizAccess, idToken: otherEmailId, explicitAccountId: "biz-ws"))
        XCTAssertFalse(CodexAccountIdentity.isWorkspaceSwitchedTokenPair(accessToken: bizAccess, idToken: sameIatId, explicitAccountId: "biz-ws"))
        XCTAssertFalse(CodexAccountIdentity.isWorkspaceSwitchedTokenPair(accessToken: bizAccess, idToken: newerIatId, explicitAccountId: "biz-ws"))
        XCTAssertFalse(CodexAccountIdentity.isWorkspaceSwitchedTokenPair(accessToken: bizAccess, idToken: missingIatId, explicitAccountId: "biz-ws"))
    }

    func testConflictingSecondaryDonorAndDualLayoutProvenanceSync() async throws {
        let now = Int(Date().timeIntervalSince1970)
        let provider = CodexProvider(homeDirectory: directory.path)

        let bizAccess = try jwt([
            "iat": now,
            "exp": now + 86_400,
            "https://api.openai.com/auth": [
                "chatgpt_account_id": "biz-ws",
                "chatgpt_plan_type": "team",
                "chatgpt_user_id": "member-dual"
            ]
        ])
        let evilAccess = try jwt([
            "iat": now - 500,
            "exp": now + 86_400,
            "https://api.openai.com/auth": [
                "chatgpt_account_id": "evil-ws",
                "chatgpt_user_id": "member-evil"
            ]
        ])
        let evilOtherId = try jwt([
            "iat": now - 500,
            "exp": now + 3_600,
            "https://api.openai.com/auth": [
                "chatgpt_account_id": "biz-ws",
                "chatgpt_user_id": "member-other"
            ]
        ])
        let idlessAccess = try jwt(["iat": now - 500, "exp": now + 86_400])

        // 1. Conflicting secondary JWT pair with matching explicit root metadata must NEVER lend refresh_token or become alternate
        let conflictingDonorJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "last_refresh": "2020-01-01T00:00:00Z",
            "account_id": "biz-ws",
            "chatgpt_user_id": "member-dual",
            "access_token": evilAccess,
            "id_token": evilOtherId,
            "refresh_token": "rt-evil-donor",
            "tokens": [
                "account_id": "biz-ws",
                "access_token": bizAccess
            ]
        ]
        let donorSel = try XCTUnwrap(CodexCredentialPolicy.resolveEffectiveAuthSelection(from: conflictingDonorJSON))
        XCTAssertNil(donorSel.refreshToken)
        let donorURL = directory.appendingPathComponent("conflicting-donor.json")
        try JSONSerialization.data(withJSONObject: conflictingDonorJSON).write(to: donorURL)
        let donorCreds = try provider.loadCredentials(from: donorURL.path)
        XCTAssertNil(donorCreds.refreshToken)
        XCTAssertNil(donorCreds.sameSecondAlternateCredentials)
        let oauthCountBefore = StubURLProtocol.requestedURLs.filter { $0 == oauth }.count
        let usageURL = "https://chatgpt.com/backend-api/wham/usage"
        let usageCountBefore = StubURLProtocol.requestedURLs.filter { $0 == usageURL }.count
        StubURLProtocol.respond(usageURL, status: 200, body: #"{"plan_type":"team"}"#)
        let bizDonorCred = AccountCredential(
            providerId: "codex",
            authMethod: .authFile,
            credential: donorURL.path,
            metadata: ["accountId": "biz-ws", "workspaceUserId": "member-dual"]
        )
        _ = try await provider.fetchUsage(with: bizDonorCred)
        XCTAssertEqual(StubURLProtocol.requestedURLs.filter { $0 == usageURL }.count, usageCountBefore + 1)
        XCTAssertEqual(StubURLProtocol.requestedURLs.filter { $0 == oauth }.count, oauthCountBefore)

        // 2. Identity-less secondary access token (even with matching explicit account_id/email) must NOT borrow refresh or become alternate
        let bizAccessWithEmail = try jwt([
            "email": "dual@example.invalid",
            "iat": now,
            "exp": now + 86_400,
            "https://api.openai.com/auth": [
                "chatgpt_account_id": "biz-ws",
                "chatgpt_plan_type": "team",
                "chatgpt_user_id": "member-dual"
            ]
        ])
        let primaryWithEmail = CodexAccountIdentity(accountId: "biz-ws", userId: "member-dual", email: "dual@example.invalid")
        let secondaryExplicitOnly = CodexAccountIdentity(accountId: "biz-ws", userId: nil, email: "dual@example.invalid")
        XCTAssertTrue(secondaryExplicitOnly.matches(primaryWithEmail))
        let idlessDonorJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "account_id": "biz-ws",
            "email": "dual@example.invalid",
            "access_token": idlessAccess,
            "refresh_token": "rt-idless",
            "tokens": [
                "account_id": "biz-ws",
                "access_token": bizAccessWithEmail
            ]
        ]
        let idlessURL = directory.appendingPathComponent("idless-donor.json")
        try JSONSerialization.data(withJSONObject: idlessDonorJSON).write(to: idlessURL)
        let idlessCreds = try provider.loadCredentials(from: idlessURL.path)
        XCTAssertNil(idlessCreds.refreshToken)
        XCTAssertNil(idlessCreds.sameSecondAlternateCredentials)

        // 2b. Borrowed refresh token from matching refresh-only root uses donor's oauth_provenance
        let borrowedProvURL = directory.appendingPathComponent("borrowed-prov.json")
        let borrowedProvJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "account_id": "biz-ws",
            "chatgpt_user_id": "member-dual",
            "refresh_token": "rt-from-root-donor",
            "oauth_provenance": ["issuer": "https://auth.openai.com", "client_id": "app_donor_client"],
            "tokens": [
                "account_id": "biz-ws",
                "access_token": bizAccess,
                "oauth_provenance": ["issuer": "https://auth.openai.com", "client_id": "app_primary_client"]
            ]
        ]
        try JSONSerialization.data(withJSONObject: borrowedProvJSON).write(to: borrowedProvURL)
        let borrowedCreds = try provider.loadCredentials(from: borrowedProvURL.path)
        XCTAssertEqual(borrowedCreds.refreshToken, "rt-from-root-donor")
        XCTAssertEqual(borrowedCreds.oauthClientId, "app_donor_client")

        // 2c. Independent refresh chains do NOT inherit older flat root oauth_provenance
        let independentProvURL = directory.appendingPathComponent("independent-prov.json")
        let independentProvJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "account_id": "biz-ws",
            "chatgpt_user_id": "member-dual",
            "access_token": try jwt([
                "iat": now - 50,
                "exp": now + 86_400,
                "https://api.openai.com/auth": [
                    "chatgpt_account_id": "biz-ws",
                    "chatgpt_plan_type": "team",
                    "chatgpt_user_id": "member-dual"
                ]
            ]),
            "refresh_token": "rt-flat-old",
            "oauth_provenance": ["issuer": "https://auth.openai.com", "client_id": "app_old_flat"],
            "tokens": [
                "account_id": "biz-ws",
                "access_token": bizAccess,
                "refresh_token": "rt-nested-new"
            ]
        ]
        try JSONSerialization.data(withJSONObject: independentProvJSON).write(to: independentProvURL)
        let independentCreds = try provider.loadCredentials(from: independentProvURL.path)
        XCTAssertEqual(independentCreds.refreshToken, "rt-nested-new")
        XCTAssertNil(independentCreds.oauthClientId)

        // 3. Conflicting root email is suppressed in CodexAccountIdentity(authJSON:), loadCredentials, and parseResponse for both nested and flat layouts
        let rootConflictJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "account_id": "other-ws",
            "email": "evil@example.invalid",
            "tokens": [
                "account_id": "biz-ws",
                "access_token": bizAccess
            ]
        ]
        let rootConflictId = CodexAccountIdentity(authJSON: rootConflictJSON)
        XCTAssertEqual(rootConflictId.accountId, "biz-ws")
        XCTAssertNil(rootConflictId.email)
        let flatConflictJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "account_id": "other-ws",
            "email": "evil@example.invalid",
            "access_token": bizAccess
        ]
        let flatConflictId = CodexAccountIdentity(authJSON: flatConflictJSON)
        XCTAssertEqual(flatConflictId.accountId, "biz-ws")
        XCTAssertNil(flatConflictId.email)
        let flatConflictURL = directory.appendingPathComponent("flat-conflict.json")
        try JSONSerialization.data(withJSONObject: flatConflictJSON).write(to: flatConflictURL)
        let flatConflictCreds = try provider.loadCredentials(from: flatConflictURL.path)
        XCTAssertEqual(flatConflictCreds.accountId, "biz-ws")
        XCTAssertNil(flatConflictCreds.accountEmail)
        let flatConflictUsage = provider.parseResponse(
            ["plan_type": "team"],
            accountId: flatConflictCreds.accountId,
            source: SourceInfo(mode: "oauth", type: "auth_file"),
            fallbackEmail: flatConflictCreds.accountEmail,
            jwtPlanType: flatConflictCreds.jwtPlanType,
            jwtUserId: flatConflictCreds.jwtUserId
        )
        XCTAssertNil(flatConflictUsage.accountEmail)

        // 3b. Renderer workspace-switch proof must NOT borrow stale nested tokens.account_id for flat-preferred pair
        let oldPlusId = try jwt([
            "email": "dual@example.invalid",
            "sub": "google-oauth2|dual",
            "iat": now - 10_000,
            "exp": now - 3_600,
            "https://api.openai.com/auth": [
                "chatgpt_account_id": "plus-ws",
                "chatgpt_plan_type": "plus",
                "chatgpt_user_id": "member-dual"
            ]
        ])
        let mismatchedFlatSwitchJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "access_token": bizAccess,
            "id_token": oldPlusId,
            "tokens": [
                "account_id": "biz-ws"
            ]
        ]
        let mismatchedSwitchId = CodexAccountIdentity(authJSON: mismatchedFlatSwitchJSON)
        XCTAssertNil(mismatchedSwitchId.accountId)
        XCTAssertNil(mismatchedSwitchId.userId)
        XCTAssertNil(CodexAccountIdentity.rendererPrincipal(fromAuthJSON: mismatchedFlatSwitchJSON))
        XCTAssertNil(CodexAccountIdentity.rendererOwnerHash(fromAuthJSON: mismatchedFlatSwitchJSON))

        // 4. Dual-layout persistRefreshedCredentials overwrites/clears stale root oauth_provenance (including camelCase flat accessToken)
        let bizRefreshed = try jwt([
            "iat": now + 100,
            "exp": now + 172_800,
            "https://api.openai.com/auth": [
                "chatgpt_account_id": "biz-ws",
                "chatgpt_plan_type": "team",
                "chatgpt_user_id": "member-dual"
            ]
        ])
        let dualURL = directory.appendingPathComponent("dual-prov.json")
        let dualJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "last_refresh": "2020-01-01T00:00:00Z",
            "access_token": bizAccess,
            "refresh_token": "rt-old",
            "oauth_provenance": ["issuer": "https://auth.openai.com", "client_id": "app_stale_root"],
            "tokens": [
                "account_id": "biz-ws",
                "access_token": bizAccess,
                "refresh_token": "rt-old",
                "oauth_provenance": ["issuer": "https://auth.openai.com", "client_id": "app_new_nested"]
            ]
        ]
        try JSONSerialization.data(withJSONObject: dualJSON).write(to: dualURL)
        let dualOriginal = try provider.loadCredentials(from: dualURL.path)
        let dualNew = CodexProvider.Credentials(
            authFile: dualURL.path,
            accessToken: bizRefreshed,
            refreshToken: "rt-new",
            idToken: nil,
            accountId: "biz-ws",
            accountEmail: nil,
            jwtPlanType: "team",
            jwtUserId: "member-dual",
            needsRefresh: false,
            isApiKeyMode: false,
            oauthIssuer: "https://auth.openai.com",
            oauthClientId: "app_new_nested"
        )
        XCTAssertNotNil(provider.persistRefreshedCredentials(dualNew, replacing: dualOriginal, to: dualURL.path))
        let persistedDual = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: dualURL)) as? [String: Any])
        XCTAssertEqual((persistedDual["oauth_provenance"] as? [String: Any])?["client_id"] as? String, "app_new_nested")
        XCTAssertEqual(((persistedDual["tokens"] as? [String: Any])?["oauth_provenance"] as? [String: Any])?["client_id"] as? String, "app_new_nested")

        let camelDualURL = directory.appendingPathComponent("camel-dual-prov.json")
        let camelDualJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "last_refresh": "2020-01-01T00:00:00Z",
            "accessToken": bizAccess,
            "refreshToken": "rt-old",
            "oauth_provenance": ["issuer": "https://auth.openai.com", "client_id": "app_stale_camel"],
            "tokens": [
                "account_id": "biz-ws",
                "access_token": bizAccess,
                "refresh_token": "rt-old",
                "oauth_provenance": ["issuer": "https://auth.openai.com", "client_id": "app_new_nested"]
            ]
        ]
        try JSONSerialization.data(withJSONObject: camelDualJSON).write(to: camelDualURL)
        let camelOriginal = try provider.loadCredentials(from: camelDualURL.path)
        XCTAssertNotNil(provider.persistRefreshedCredentials(dualNew, replacing: camelOriginal, to: camelDualURL.path))
        let persistedCamel = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: camelDualURL)) as? [String: Any])
        XCTAssertNil(persistedCamel["accessToken"])
        XCTAssertEqual(persistedCamel["access_token"] as? String, bizRefreshed)
        XCTAssertEqual((persistedCamel["oauth_provenance"] as? [String: Any])?["client_id"] as? String, "app_new_nested")

        // 4b. Refresh-only root donor consumed cleanup (onlyConsumedChain: true and false) + non-switched camelCase accountId cleanup
        for onlyConsumed in [true, false] {
            let donorCleanupURL = directory.appendingPathComponent("donor-cleanup-\(onlyConsumed).json")
            try JSONSerialization.data(withJSONObject: borrowedProvJSON).write(to: donorCleanupURL)
            let origDonor = try provider.loadCredentials(from: donorCleanupURL.path)
            let refreshedDonor = CodexProvider.Credentials(
                authFile: donorCleanupURL.path,
                accessToken: bizRefreshed,
                refreshToken: "rt-donor-rotated",
                idToken: nil,
                accountId: "biz-ws",
                accountEmail: nil,
                jwtPlanType: "team",
                jwtUserId: "member-dual",
                needsRefresh: false,
                isApiKeyMode: false,
                oauthIssuer: "https://auth.openai.com",
                oauthClientId: "app_donor_client"
            )
            XCTAssertNotNil(provider.persistRefreshedCredentials(
                refreshedDonor,
                replacing: origDonor,
                to: donorCleanupURL.path,
                onlyConsumedChain: onlyConsumed,
                consumedAccessToken: origDonor.accessToken,
                consumedRefreshToken: origDonor.refreshToken
            ))
            let cleaned = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: donorCleanupURL)) as? [String: Any])
            XCTAssertNil(cleaned["refresh_token"])
            XCTAssertNil(cleaned["refreshToken"])
            XCTAssertNil(cleaned["oauth_provenance"])
            XCTAssertEqual((cleaned["tokens"] as? [String: Any])?["refresh_token"] as? String, "rt-donor-rotated")
            XCTAssertEqual(((cleaned["tokens"] as? [String: Any])?["oauth_provenance"] as? [String: Any])?["client_id"] as? String, "app_donor_client")
        }
        let nonSwitchedAcctIdURL = directory.appendingPathComponent("nonswitched-acctid.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt",
            "last_refresh": "2020-01-01T00:00:00Z",
            "accountId": "biz-ws",
            "accessToken": bizAccess,
            "refreshToken": "rt-old",
            "tokens": [
                "accountId": "biz-ws",
                "access_token": bizAccess,
                "refresh_token": "rt-old"
            ]
        ]).write(to: nonSwitchedAcctIdURL)
        let nonSwitchedOrig = try provider.loadCredentials(from: nonSwitchedAcctIdURL.path)
        XCTAssertNotNil(provider.persistRefreshedCredentials(dualNew, replacing: nonSwitchedOrig, to: nonSwitchedAcctIdURL.path))
        let nonSwitchedAfter = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: nonSwitchedAcctIdURL)) as? [String: Any])
        XCTAssertNil(nonSwitchedAfter["accountId"])
        XCTAssertEqual(nonSwitchedAfter["account_id"] as? String, "biz-ws")
        XCTAssertNil((nonSwitchedAfter["tokens"] as? [String: Any])?["accountId"])
        XCTAssertEqual((nonSwitchedAfter["tokens"] as? [String: Any])?["account_id"] as? String, "biz-ws")

        // 4c. Same-second 401 -> 200 access-only alternate MUST preserve sole camelCase refreshToken and oauth_provenance
        let sameSecFlatA = try jwt([
            "jti": "flat-a",
            "iat": now,
            "exp": now + 86_400,
            "https://api.openai.com/auth": [
                "chatgpt_account_id": "biz-ws",
                "chatgpt_plan_type": "team",
                "chatgpt_user_id": "member-dual"
            ]
        ])
        let sameSecNestedB = try jwt([
            "jti": "nested-b",
            "iat": now,
            "exp": now + 86_400,
            "https://api.openai.com/auth": [
                "chatgpt_account_id": "biz-ws",
                "chatgpt_plan_type": "team",
                "chatgpt_user_id": "member-dual"
            ]
        ])
        let soleRefreshURL = directory.appendingPathComponent("sole-camel-refresh.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt",
            "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "account_id": "biz-ws",
            "accessToken": sameSecFlatA,
            "refreshToken": "rt-camel-only",
            "oauth_provenance": ["issuer": "https://auth.openai.com", "client_id": "app_camel_client"],
            "tokens": [
                "account_id": "biz-ws",
                "access_token": sameSecNestedB
            ]
        ]).write(to: soleRefreshURL)
        StubURLProtocol.respond(usageURL, handler: { request in
            if request.headers["Authorization"] == "Bearer \(sameSecNestedB)" {
                return (200, #"{"plan_type":"team"}"#)
            }
            return (401, "{}")
        })
        let soleUsageStart = StubURLProtocol.requests.filter { $0.url == usageURL }.count
        let soleOAuthStart = StubURLProtocol.requestedURLs.filter { $0 == oauth }.count
        let soleCred = AccountCredential(
            providerId: "codex",
            authMethod: .authFile,
            credential: soleRefreshURL.path,
            metadata: ["accountId": "biz-ws", "workspaceUserId": "member-dual"]
        )
        _ = try await provider.fetchUsage(with: soleCred)
        let soleUsageAuths = StubURLProtocol.requests.filter { $0.url == usageURL }.dropFirst(soleUsageStart).compactMap { $0.headers["Authorization"] }
        XCTAssertEqual(soleUsageAuths, ["Bearer \(sameSecFlatA)", "Bearer \(sameSecNestedB)"])
        XCTAssertEqual(StubURLProtocol.requestedURLs.filter { $0 == oauth }.count, soleOAuthStart)
        let soleAfter = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: soleRefreshURL)) as? [String: Any])
        XCTAssertNil(soleAfter["accessToken"])
        XCTAssertEqual(soleAfter["access_token"] as? String, sameSecNestedB)
        XCTAssertEqual(soleAfter["refreshToken"] as? String, "rt-camel-only")
        XCTAssertEqual((soleAfter["oauth_provenance"] as? [String: Any])?["client_id"] as? String, "app_camel_client")
        let soleReloaded = try provider.loadCredentials(from: soleRefreshURL.path)
        XCTAssertEqual(soleReloaded.accessToken, sameSecNestedB)
        XCTAssertEqual(soleReloaded.refreshToken, "rt-camel-only")
        XCTAssertEqual(soleReloaded.oauthClientId, "app_camel_client")

        // 4d. Round 5 P1 #1: Conflicting flat root email (Alice JWT + Bob root metadata + Bob secondary JWT) must NEVER borrow refresh or become alternate
        let aliceAccess = try jwt([
            "iat": now,
            "exp": now + 86_400,
            "https://api.openai.com/auth": [
                "chatgpt_account_id": "ws-shared",
                "chatgpt_plan_type": "team",
                "chatgpt_user_id": "user-alice"
            ]
        ])
        let bobSecondaryAccess = try jwt([
            "iat": now - 10,
            "exp": now + 86_400,
            "email": "bob@example.invalid",
            "https://api.openai.com/auth": [
                "chatgpt_account_id": "ws-shared"
            ]
        ])
        for includeBobRootUser in [true, false] {
            var aliceBobJSON: [String: Any] = [
                "auth_mode": "chatgpt",
                "last_refresh": SharedFormatters.iso8601String(from: Date()),
                "email": "bob@example.invalid",
                "access_token": aliceAccess,
                "tokens": [
                    "account_id": "ws-shared",
                    "access_token": bobSecondaryAccess,
                    "refresh_token": "rt-bob"
                ]
            ]
            if includeBobRootUser {
                aliceBobJSON["chatgpt_user_id"] = "user-bob"
            }
            let abSel = try XCTUnwrap(CodexCredentialPolicy.resolveEffectiveAuthSelection(from: aliceBobJSON))
            XCTAssertNil(abSel.refreshToken)
            let abURL = directory.appendingPathComponent("alice-bob-\(includeBobRootUser).json")
            try JSONSerialization.data(withJSONObject: aliceBobJSON).write(to: abURL)
            let abCreds = try provider.loadCredentials(from: abURL.path)
            XCTAssertNil(abCreds.refreshToken)
            XCTAssertNil(abCreds.sameSecondAlternateCredentials)
        }

        // 4e. Round 5 P2 #1: Snapshot reconciliation must NOT copy root-only R1 OAuth provenance onto independent nested R2
        let r1r2SourceURL = directory.appendingPathComponent("r1-r2-source.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt",
            "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "refresh_token": "rt-root-r1",
            "oauth_provenance": ["issuer": "https://auth.openai.com", "client_id": "app_root_c1"],
            "tokens": [
                "account_id": "biz-ws",
                "access_token": bizRefreshed,
                "refresh_token": "rt-nested-r2"
            ]
        ]).write(to: r1r2SourceURL)
        let r1r2CopyURL = directory.appendingPathComponent("r1-r2-copy.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt",
            "last_refresh": "2020-01-01T00:00:00Z",
            "tokens": [
                "account_id": "biz-ws",
                "access_token": bizAccess,
                "refresh_token": "rt-old-copy"
            ]
        ]).write(to: r1r2CopyURL)
        let r1r2Flushed = CodexCredentialPolicy.flushLiveAuthToManagedCopies(
            candidatePaths: [r1r2SourceURL.path],
            excludingIdentity: CodexAccountIdentity(accountId: "other", userId: "other"),
            loadCredentials: { [
                AccountCredential(providerId: "codex", authMethod: .authFile, credential: r1r2CopyURL.path, metadata: ["accountId": "biz-ws", "workspaceUserId": "member-dual"])
            ] },
            homeDirectory: directory.path
        )
        XCTAssertEqual(r1r2Flushed, 1)
        let healedR1R2 = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: r1r2CopyURL)) as? [String: Any])
        XCTAssertNil(healedR1R2["oauth_provenance"])
        XCTAssertNil((healedR1R2["tokens"] as? [String: Any])?["oauth_provenance"])
        XCTAssertEqual((healedR1R2["tokens"] as? [String: Any])?["refresh_token"] as? String, "rt-nested-r2")

        // 4f. Round 5 P2 #2: Empty snake-case refresh_token with non-empty camelCase refreshToken must still block root fallback in rendererPrincipal
        let mixedAliasJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "account_id": "biz-ws",
            "refresh_token": "",
            "refreshToken": "independent-refresh",
            "tokens": [
                "access_token": bizAccess,
                "id_token": oldPlusId
            ]
        ]
        XCTAssertEqual(CodexCredentialPolicy.resolveEffectiveAuthSelection(from: mixedAliasJSON)?.isWorkspaceSwitched, false)
        let mixedAliasId = CodexAccountIdentity(authJSON: mixedAliasJSON)
        XCTAssertNil(mixedAliasId.accountId)
        XCTAssertNil(CodexAccountIdentity.rendererPrincipal(fromAuthJSON: mixedAliasJSON))
        XCTAssertNil(CodexAccountIdentity.rendererOwnerHash(fromAuthJSON: mixedAliasJSON))

        // 4g. Round 5 P2 #3: effectiveDisplayPlanType never leaks conflicting older nested plan_type into flat Business layout
        let bizNoPlanFlat = try jwt([
            "iat": now,
            "exp": now + 86_400,
            "https://api.openai.com/auth": [
                "chatgpt_account_id": "biz-ws",
                "chatgpt_user_id": "member-dual"
            ]
        ])
        let plusOlderNested = try jwt([
            "iat": now - 500,
            "exp": now + 86_400,
            "https://api.openai.com/auth": [
                "chatgpt_account_id": "plus-ws",
                "chatgpt_user_id": "member-dual"
            ]
        ])
        let planLeakJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "plan_type": "team",
            "access_token": bizNoPlanFlat,
            "tokens": [
                "account_id": "plus-ws",
                "plan_type": "plus",
                "access_token": plusOlderNested
            ]
        ]
        XCTAssertEqual(CodexAccountIdentity.effectiveDisplayPlanType(fromAuthJSON: planLeakJSON), "team")
        var planOmittedJSON = planLeakJSON
        planOmittedJSON.removeValue(forKey: "plan_type")
        XCTAssertNil(CodexAccountIdentity.effectiveDisplayPlanType(fromAuthJSON: planOmittedJSON))

        // 5. flushLiveAuthToManagedCopies preserves oauth_provenance and strips stale root provenance
        let targetCopy = directory.appendingPathComponent("copy-dual-prov.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt",
            "last_refresh": "2020-01-01T00:00:00Z",
            "oauth_provenance": ["issuer": "https://auth.openai.com", "client_id": "app_stale_copy_root"],
            "tokens": [
                "account_id": "biz-ws",
                "access_token": bizAccess,
                "refresh_token": "rt-copy-old"
            ]
        ]).write(to: targetCopy)
        let flushed = CodexCredentialPolicy.flushLiveAuthToManagedCopies(
            candidatePaths: [dualURL.path],
            excludingIdentity: CodexAccountIdentity(accountId: "other", userId: "other"),
            loadCredentials: { [
                AccountCredential(providerId: "codex", authMethod: .authFile, credential: targetCopy.path, metadata: ["accountId": "biz-ws", "workspaceUserId": "member-dual"])
            ] },
            homeDirectory: directory.path
        )
        XCTAssertEqual(flushed, 1)
        let healedCopy = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: targetCopy)) as? [String: Any])
        XCTAssertNil(healedCopy["oauth_provenance"])
        XCTAssertEqual(((healedCopy["tokens"] as? [String: Any])?["oauth_provenance"] as? [String: Any])?["client_id"] as? String, "app_new_nested")

        // 6. Round 6 P1 #1: Reversed Alice/Bob layout (nested primary Alice JWT + Bob nested container email + flat donor Bob JWT)
        for includeBobNestedUser in [true, false] {
            var nestedPrimary: [String: Any] = [
                "account_id": "ws-shared",
                "email": "bob@example.invalid",
                "access_token": aliceAccess
            ]
            if includeBobNestedUser {
                nestedPrimary["chatgpt_user_id"] = "user-bob"
            }
            let reversedAliceBob: [String: Any] = [
                "auth_mode": "chatgpt",
                "last_refresh": SharedFormatters.iso8601String(from: Date()),
                "access_token": bobSecondaryAccess,
                "refresh_token": "rt-bob",
                "tokens": nestedPrimary
            ]
            let revSel = try XCTUnwrap(CodexCredentialPolicy.resolveEffectiveAuthSelection(from: reversedAliceBob))
            XCTAssertNil(revSel.refreshToken)
            let revURL = directory.appendingPathComponent("alice-bob-rev-\(includeBobNestedUser).json")
            try JSONSerialization.data(withJSONObject: reversedAliceBob).write(to: revURL)
            let revCreds = try provider.loadCredentials(from: revURL.path)
            XCTAssertNil(revCreds.refreshToken)
            XCTAssertNil(revCreds.sameSecondAlternateCredentials)
        }

        // 7. Round 6 P2 #1: reconcileSameIdentityAuthData preserves valid sole root refresh donor and donor provenance
        let borrowedData = try JSONSerialization.data(withJSONObject: borrowedProvJSON)
        let reconciledBorrowed = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: borrowedData,
            expectedIdentity: CodexAccountIdentity(accountId: "biz-ws", userId: "member-dual"),
            candidatePaths: []
        )
        XCTAssertTrue(reconciledBorrowed.isValidBaseline)
        XCTAssertNil(reconciledBorrowed.nativeJSON["refresh_token"])
        let reconciledTokens = try XCTUnwrap(reconciledBorrowed.nativeJSON["tokens"] as? [String: Any])
        XCTAssertEqual(reconciledTokens["refresh_token"] as? String, "rt-from-root-donor")
        XCTAssertEqual((reconciledTokens["oauth_provenance"] as? [String: Any])?["client_id"] as? String, "app_donor_client")

        // 8. Round 6 P2 #2: Shared refresh token across dual layouts preserves root OAuth provenance in loadCredentials and reconciliation
        let sharedProvURL = directory.appendingPathComponent("shared-refresh-prov.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt",
            "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "account_id": "biz-ws",
            "chatgpt_user_id": "member-dual",
            "access_token": bizAccess,
            "refresh_token": "rt-shared",
            "oauth_provenance": ["issuer": "https://auth.openai.com", "client_id": "app_shared_c"],
            "tokens": [
                "account_id": "biz-ws",
                "access_token": bizRefreshed,
                "refresh_token": "rt-shared"
            ]
        ]).write(to: sharedProvURL)
        let sharedCreds = try provider.loadCredentials(from: sharedProvURL.path)
        XCTAssertEqual(sharedCreds.refreshToken, "rt-shared")
        XCTAssertEqual(sharedCreds.oauthClientId, "app_shared_c")
        let sharedCopyURL = directory.appendingPathComponent("shared-refresh-copy.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt",
            "last_refresh": "2020-01-01T00:00:00Z",
            "tokens": [
                "account_id": "biz-ws",
                "access_token": bizAccess,
                "refresh_token": "rt-old-copy"
            ]
        ]).write(to: sharedCopyURL)
        let sharedFlushed = CodexCredentialPolicy.flushLiveAuthToManagedCopies(
            candidatePaths: [sharedProvURL.path],
            excludingIdentity: CodexAccountIdentity(accountId: "other", userId: "other"),
            loadCredentials: { [
                AccountCredential(providerId: "codex", authMethod: .authFile, credential: sharedCopyURL.path, metadata: ["accountId": "biz-ws", "workspaceUserId": "member-dual"])
            ] },
            homeDirectory: directory.path
        )
        XCTAssertEqual(sharedFlushed, 1)
        let healedShared = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: sharedCopyURL)) as? [String: Any])
        XCTAssertEqual((healedShared["tokens"] as? [String: Any])?["refresh_token"] as? String, "rt-shared")
        XCTAssertEqual(((healedShared["tokens"] as? [String: Any])?["oauth_provenance"] as? [String: Any])?["client_id"] as? String, "app_shared_c")

        // 9. Round 7 P2 #1: Equal-iat snapshot reconciliation preserves sole flat refresh + provenance when nested has newer last_refresh
        let eqIatJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "flat_last_refresh": "2020-01-01T00:00:00Z",
            "account_id": "biz-ws",
            "chatgpt_user_id": "member-dual",
            "access_token": sameSecFlatA,
            "refresh_token": "rt-equal-iat",
            "oauth_provenance": ["issuer": "https://auth.openai.com", "client_id": "app_equal_iat"],
            "tokens": [
                "account_id": "biz-ws",
                "access_token": sameSecNestedB,
                "last_refresh": SharedFormatters.iso8601String(from: Date())
            ]
        ]
        let eqIatData = try JSONSerialization.data(withJSONObject: eqIatJSON)
        let eqIatRec = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: eqIatData,
            expectedIdentity: CodexAccountIdentity(accountId: "biz-ws", userId: "member-dual"),
            candidatePaths: []
        )
        XCTAssertTrue(eqIatRec.isValidBaseline)
        let eqIatTokens = try XCTUnwrap(eqIatRec.nativeJSON["tokens"] as? [String: Any])
        XCTAssertEqual(eqIatTokens["access_token"] as? String, sameSecNestedB)
        XCTAssertEqual(eqIatTokens["refresh_token"] as? String, "rt-equal-iat")
        XCTAssertEqual((eqIatTokens["oauth_provenance"] as? [String: Any])?["client_id"] as? String, "app_equal_iat")

        // 10. Round 7 P2 #2: Same-second 401 -> 200 alternate recovery preserves shared-refresh root OAuth provenance (and keeps independent refresh isolated)
        let sharedAltURL = directory.appendingPathComponent("shared-alt-prov.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt",
            "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "account_id": "biz-ws",
            "access_token": sameSecFlatA,
            "refresh_token": "rt-shared-alt",
            "oauth_provenance": ["issuer": "https://auth.openai.com", "client_id": "app_shared_alt"],
            "tokens": [
                "account_id": "biz-ws",
                "access_token": sameSecNestedB,
                "refresh_token": "rt-shared-alt"
            ]
        ]).write(to: sharedAltURL)
        let sharedAltUsageStart = StubURLProtocol.requests.filter { $0.url == usageURL }.count
        let sharedAltOAuthStart = StubURLProtocol.requestedURLs.filter { $0 == oauth }.count
        let sharedAltCred = AccountCredential(
            providerId: "codex",
            authMethod: .authFile,
            credential: sharedAltURL.path,
            metadata: ["accountId": "biz-ws", "workspaceUserId": "member-dual"]
        )
        _ = try await provider.fetchUsage(with: sharedAltCred)
        let sharedAltAuths = StubURLProtocol.requests.filter { $0.url == usageURL }.dropFirst(sharedAltUsageStart).compactMap { $0.headers["Authorization"] }
        XCTAssertEqual(sharedAltAuths, ["Bearer \(sameSecFlatA)", "Bearer \(sameSecNestedB)"])
        XCTAssertEqual(StubURLProtocol.requestedURLs.filter { $0 == oauth }.count, sharedAltOAuthStart)
        let sharedAltReloaded = try provider.loadCredentials(from: sharedAltURL.path)
        XCTAssertEqual(sharedAltReloaded.accessToken, sameSecNestedB)
        XCTAssertEqual(sharedAltReloaded.refreshToken, "rt-shared-alt")
        XCTAssertEqual(sharedAltReloaded.oauthClientId, "app_shared_alt")

        let indepAltURL = directory.appendingPathComponent("indep-alt-prov.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt",
            "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "account_id": "biz-ws",
            "access_token": sameSecFlatA,
            "refresh_token": "rt-shared-alt",
            "oauth_provenance": ["issuer": "https://auth.openai.com", "client_id": "app_shared_alt"],
            "tokens": [
                "account_id": "biz-ws",
                "access_token": sameSecNestedB,
                "refresh_token": "rt-other-alt"
            ]
        ]).write(to: indepAltURL)
        let indepAltCreds = try provider.loadCredentials(from: indepAltURL.path)
        let indepAlt = try XCTUnwrap(indepAltCreds.sameSecondAlternateCredentials)
        XCTAssertEqual(indepAlt.refreshToken, "rt-other-alt")
        XCTAssertNil(indepAlt.oauthClientId)

        // 11. Round 7 P3 #1: Conflicting nested container metadata suppresses tokens.plan_type in effectiveDisplayPlanType
        let aliceNoPlanNested = try jwt([
            "iat": now,
            "exp": now + 86_400,
            "https://api.openai.com/auth": [
                "chatgpt_account_id": "ws-shared",
                "chatgpt_user_id": "user-alice"
            ]
        ])
        let nestedConflictPlanJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "tokens": [
                "account_id": "ws-shared",
                "chatgpt_user_id": "user-bob",
                "plan_type": "plus",
                "access_token": aliceNoPlanNested
            ]
        ]
        XCTAssertNil(CodexAccountIdentity.effectiveDisplayPlanType(fromAuthJSON: nestedConflictPlanJSON))

        // 12. Round 8 P1 #1: Reconciliation must NOT adopt refresh/provenance from companion lacking token-derived workspace proof
        let userOnlyNested = try jwt([
            "iat": now - 100,
            "exp": now + 86_400,
            "https://api.openai.com/auth": [
                "chatgpt_user_id": "member-dual"
            ]
        ])
        let unprovenCompanionJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "account_id": "biz-ws",
            "chatgpt_user_id": "member-dual",
            "access_token": bizRefreshed,
            "tokens": [
                "access_token": userOnlyNested,
                "refresh_token": "rt-unproven",
                "oauth_provenance": ["issuer": "https://auth.openai.com", "client_id": "app_unproven"]
            ]
        ]
        XCTAssertNil(CodexCredentialPolicy.resolveEffectiveAuthSelection(from: unprovenCompanionJSON)?.refreshToken)
        let unprovenRec = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: try JSONSerialization.data(withJSONObject: unprovenCompanionJSON),
            expectedIdentity: CodexAccountIdentity(accountId: "biz-ws", userId: "member-dual"),
            candidatePaths: []
        )
        if unprovenRec.isValidBaseline {
            let uTok = unprovenRec.nativeJSON["tokens"] as? [String: Any]
            XCTAssertNotEqual(uTok?["refresh_token"] as? String, "rt-unproven")
            XCTAssertNil(uTok?["oauth_provenance"])
        }

        // 13. Round 8 P1 #2: Flat workspace-switched pair with unrelated nested group preserves valid flat identity
        let flatSwitchUnrelatedNestedURL = directory.appendingPathComponent("flat-switch-unrelated-nested.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt",
            "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "account_id": "biz-ws",
            "access_token": bizAccess,
            "id_token": oldPlusId,
            "tokens": [
                "access_token": evilAccess
            ]
        ]).write(to: flatSwitchUnrelatedNestedURL)
        let flatSwitchCreds = try provider.loadCredentials(from: flatSwitchUnrelatedNestedURL.path)
        XCTAssertEqual(flatSwitchCreds.accountId, "biz-ws")
        XCTAssertEqual(flatSwitchCreds.jwtUserId, "member-dual")
        XCTAssertFalse(flatSwitchCreds.hasInternalIdentityConflict)

        // 14. Round 8 P2 #1: Flat-primary shared refresh inherits nested-only OAuth provenance (and keeps distinct refresh isolated)
        let flatSharedProvURL = directory.appendingPathComponent("flat-shared-nested-prov.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt",
            "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "account_id": "biz-ws",
            "chatgpt_user_id": "member-dual",
            "access_token": bizRefreshed,
            "refresh_token": "rt-flat-shared",
            "tokens": [
                "account_id": "biz-ws",
                "access_token": bizAccess,
                "refresh_token": "rt-flat-shared",
                "oauth_provenance": ["issuer": "https://auth.openai.com", "client_id": "app_nested_shared"]
            ]
        ]).write(to: flatSharedProvURL)
        let flatSharedCreds = try provider.loadCredentials(from: flatSharedProvURL.path)
        XCTAssertEqual(flatSharedCreds.refreshToken, "rt-flat-shared")
        XCTAssertEqual(flatSharedCreds.oauthClientId, "app_nested_shared")

        let flatIndepProvURL = directory.appendingPathComponent("flat-indep-nested-prov.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt",
            "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "account_id": "biz-ws",
            "chatgpt_user_id": "member-dual",
            "access_token": bizRefreshed,
            "refresh_token": "rt-flat-shared",
            "tokens": [
                "account_id": "biz-ws",
                "access_token": bizAccess,
                "refresh_token": "rt-flat-other",
                "oauth_provenance": ["issuer": "https://auth.openai.com", "client_id": "app_nested_shared"]
            ]
        ]).write(to: flatIndepProvURL)
        let flatIndepCreds = try provider.loadCredentials(from: flatIndepProvURL.path)
        XCTAssertEqual(flatIndepCreds.refreshToken, "rt-flat-shared")
        XCTAssertNil(flatIndepCreds.oauthClientId)

        // 15. Round 9 P1 #1: Healing unproven-companion copy with newer access-only candidate never resurrects rejected refresh
        let newerAccessOnly = try jwt([
            "iat": now + 200,
            "exp": now + 259_200,
            "https://api.openai.com/auth": [
                "chatgpt_account_id": "biz-ws",
                "chatgpt_plan_type": "team",
                "chatgpt_user_id": "member-dual"
            ]
        ])
        let newerAccessOnlyURL = directory.appendingPathComponent("newer-access-only.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt",
            "last_refresh": SharedFormatters.iso8601String(from: Date(timeIntervalSince1970: TimeInterval(now + 200))),
            "tokens": [
                "account_id": "biz-ws",
                "access_token": newerAccessOnly
            ]
        ]).write(to: newerAccessOnlyURL)
        let unprovenHealRec = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: try JSONSerialization.data(withJSONObject: unprovenCompanionJSON),
            expectedIdentity: CodexAccountIdentity(accountId: "biz-ws", userId: "member-dual"),
            candidatePaths: [newerAccessOnlyURL.path]
        )
        let healedUnprovenData = try XCTUnwrap(unprovenHealRec.healedManagedData)
        let healedUnprovenJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: healedUnprovenData) as? [String: Any])
        XCTAssertNil((healedUnprovenJSON["tokens"] as? [String: Any])?["refresh_token"])
        XCTAssertNil((healedUnprovenJSON["tokens"] as? [String: Any])?["oauth_provenance"])
        XCTAssertNil(healedUnprovenJSON["refresh_token"])
        XCTAssertNil(healedUnprovenJSON["oauth_provenance"])
        let healedUnprovenURL = directory.appendingPathComponent("healed-unproven.json")
        try healedUnprovenData.write(to: healedUnprovenURL)
        let healedUnprovenCreds = try provider.loadCredentials(from: healedUnprovenURL.path)
        XCTAssertNil(healedUnprovenCreds.refreshToken)
        XCTAssertNil(healedUnprovenCreds.oauthClientId)

        // 16. Round 9 P1 #2: Conflicting root metadata on flat workspace-switched pair fails closed instead of erasing identity silently
        let conflictingFlatSwitchJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "account_id": "biz-ws",
            "chatgpt_user_id": "member-other",
            "access_token": bizAccess,
            "id_token": oldPlusId
        ]
        XCTAssertEqual(CodexCredentialPolicy.resolveEffectiveAuthSelection(from: conflictingFlatSwitchJSON)?.idConflictsWithAccess, true)
        let conflictingFlatSwitchURL = directory.appendingPathComponent("conflicting-flat-switch.json")
        try JSONSerialization.data(withJSONObject: conflictingFlatSwitchJSON).write(to: conflictingFlatSwitchURL)
        let conflictingFlatSwitchCreds = try provider.loadCredentials(from: conflictingFlatSwitchURL.path)
        XCTAssertTrue(conflictingFlatSwitchCreds.hasInternalIdentityConflict)
        let conflictingFlatSwitchId = CodexAccountIdentity(authJSON: conflictingFlatSwitchJSON)
        XCTAssertNil(conflictingFlatSwitchId.accountId)
        XCTAssertNil(conflictingFlatSwitchId.userId)
        XCTAssertNil(CodexAccountIdentity.rendererPrincipal(fromAuthJSON: conflictingFlatSwitchJSON))

        // 17. Round 9 P2 #1: Newer flat access-only Business token does NOT borrow incompatible pre-switch id_token from nested layout
        let flatAccessOnlyNestedSwitchJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "access_token": bizRefreshed,
            "tokens": [
                "account_id": "biz-ws",
                "access_token": bizAccess,
                "id_token": oldPlusId
            ]
        ]
        let flatOnlySel = try XCTUnwrap(CodexCredentialPolicy.resolveEffectiveAuthSelection(from: flatAccessOnlyNestedSwitchJSON))
        XCTAssertFalse(flatOnlySel.idConflictsWithAccess)
        XCTAssertNil(flatOnlySel.idToken)
        let flatOnlyURL = directory.appendingPathComponent("flat-only-nested-switch.json")
        try JSONSerialization.data(withJSONObject: flatAccessOnlyNestedSwitchJSON).write(to: flatOnlyURL)
        let flatOnlyCreds = try provider.loadCredentials(from: flatOnlyURL.path)
        XCTAssertEqual(flatOnlyCreds.accountId, "biz-ws")
        XCTAssertEqual(flatOnlyCreds.jwtUserId, "member-dual")
        XCTAssertFalse(flatOnlyCreds.hasInternalIdentityConflict)
        XCTAssertNil(flatOnlyCreds.idToken)

        // 18. Round 10 P1 #1: Post-fetch persistRefreshedCredentials on unprovenCompanion + newerAccessOnly must NOT resurrect rejected refresh
        let unprovenSyncURL = directory.appendingPathComponent("unproven-sync.json")
        try JSONSerialization.data(withJSONObject: unprovenCompanionJSON).write(to: unprovenSyncURL)
        let unprovenOrig = try provider.loadCredentials(from: unprovenSyncURL.path)
        XCTAssertNil(unprovenOrig.refreshToken)
        let newerAccessCreds = CodexProvider.Credentials(
            authFile: newerAccessOnlyURL.path,
            accessToken: newerAccessOnly,
            refreshToken: nil,
            idToken: nil,
            accountId: "biz-ws",
            accountEmail: nil,
            jwtPlanType: "team",
            jwtUserId: "member-dual",
            needsRefresh: false,
            isApiKeyMode: false
        )
        XCTAssertNotNil(provider.persistRefreshedCredentials(newerAccessCreds, replacing: unprovenOrig, to: unprovenSyncURL.path))
        let unprovenSyncAfter = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: unprovenSyncURL)) as? [String: Any])
        XCTAssertNil((unprovenSyncAfter["tokens"] as? [String: Any])?["refresh_token"])
        XCTAssertNil((unprovenSyncAfter["tokens"] as? [String: Any])?["oauth_provenance"])
        let unprovenSyncReloaded = try provider.loadCredentials(from: unprovenSyncURL.path)
        XCTAssertEqual(unprovenSyncReloaded.accessToken, newerAccessOnly)
        XCTAssertNil(unprovenSyncReloaded.refreshToken)
        XCTAssertNil(unprovenSyncReloaded.oauthClientId)

        // 19. Round 10 P1 #2: Equal-iat reconciliation must NOT promote unproven nested companion with later last_refresh
        let userOnlyEqIat = try jwt([
            "iat": now,
            "exp": now + 86_400,
            "https://api.openai.com/auth": [
                "chatgpt_user_id": "member-dual"
            ]
        ])
        let eqIatUnprovenJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "flat_last_refresh": "2020-01-01T00:00:00Z",
            "account_id": "biz-ws",
            "chatgpt_user_id": "member-dual",
            "access_token": sameSecFlatA,
            "tokens": [
                "access_token": userOnlyEqIat,
                "refresh_token": "rt-unproven-eq",
                "oauth_provenance": ["issuer": "https://auth.openai.com", "client_id": "app_unproven_eq"],
                "last_refresh": SharedFormatters.iso8601String(from: Date())
            ]
        ]
        let eqIatUnprovenRec = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: try JSONSerialization.data(withJSONObject: eqIatUnprovenJSON),
            expectedIdentity: CodexAccountIdentity(accountId: "biz-ws", userId: "member-dual"),
            candidatePaths: []
        )
        if eqIatUnprovenRec.isValidBaseline {
            let tok = eqIatUnprovenRec.nativeJSON["tokens"] as? [String: Any]
            XCTAssertEqual(tok?["access_token"] as? String, sameSecFlatA)
            XCTAssertNotEqual(tok?["refresh_token"] as? String, "rt-unproven-eq")
            XCTAssertNil(tok?["oauth_provenance"])
        }

        // 20. Round 10 P2 #1: Conflicting container email against retained id_token email fails closed across selection and rendererPrincipal
        let emailConflictSwitchJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "tokens": [
                "account_id": "biz-ws",
                "email": "other@example.invalid",
                "access_token": bizAccess,
                "id_token": oldPlusId
            ]
        ]
        XCTAssertEqual(CodexCredentialPolicy.resolveEffectiveAuthSelection(from: emailConflictSwitchJSON)?.idConflictsWithAccess, true)
        let emailConflictId = CodexAccountIdentity(authJSON: emailConflictSwitchJSON)
        XCTAssertNil(emailConflictId.accountId)
        XCTAssertNil(CodexAccountIdentity.rendererPrincipal(fromAuthJSON: emailConflictSwitchJSON))

        // 21. Round 10 P2 #2: Root-only account_id workspace-switch proof normalized into tokens.account_id during reconciliation
        let rootOnlySwitchJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "account_id": "biz-ws",
            "tokens": [
                "access_token": bizAccess,
                "id_token": oldPlusId,
                "refresh_token": "rt-root-switch"
            ]
        ]
        let rootOnlySwitchRec = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: try JSONSerialization.data(withJSONObject: rootOnlySwitchJSON),
            expectedIdentity: CodexAccountIdentity(accountId: "biz-ws", userId: "member-dual"),
            candidatePaths: []
        )
        XCTAssertTrue(rootOnlySwitchRec.isValidBaseline)
        let normalizedTokens = try XCTUnwrap(rootOnlySwitchRec.nativeJSON["tokens"] as? [String: Any])
        XCTAssertEqual(normalizedTokens["account_id"] as? String, "biz-ws")
        XCTAssertEqual(CodexAccountIdentity(authJSON: ["tokens": normalizedTokens]).accountId, "biz-ws")

        // 22. Round 11 P1 #1: Both groups user-only (no token workspace claim) equal-iat must NOT promote unproven nested refresh
        let userOnlyFlatEq = try jwt([
            "iat": now,
            "exp": now + 86_400,
            "https://api.openai.com/auth": [
                "chatgpt_user_id": "member-dual"
            ]
        ])
        let bothUserOnlyJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "flat_last_refresh": "2020-01-01T00:00:00Z",
            "account_id": "biz-ws",
            "access_token": userOnlyFlatEq,
            "tokens": [
                "access_token": userOnlyEqIat,
                "refresh_token": "rt-both-user-only",
                "oauth_provenance": ["issuer": "https://auth.openai.com", "client_id": "app_both_user_only"],
                "last_refresh": SharedFormatters.iso8601String(from: Date())
            ]
        ]
        XCTAssertNil(CodexCredentialPolicy.resolveEffectiveAuthSelection(from: bothUserOnlyJSON)?.refreshToken)
        let bothUserOnlyRec = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: try JSONSerialization.data(withJSONObject: bothUserOnlyJSON),
            expectedIdentity: CodexAccountIdentity(accountId: "biz-ws", userId: "member-dual"),
            candidatePaths: []
        )
        if bothUserOnlyRec.isValidBaseline {
            let tok = bothUserOnlyRec.nativeJSON["tokens"] as? [String: Any]
            XCTAssertNotEqual(tok?["refresh_token"] as? String, "rt-both-user-only")
            XCTAssertNil(tok?["oauth_provenance"])
        }

        // 23. Round 11 P2 #1: Root-only account_id + conflicting root email on nested switched pair without tokens.account_id
        let rootEmailConflictSwitchJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "account_id": "biz-ws",
            "email": "other@example.invalid",
            "tokens": [
                "access_token": bizAccess,
                "id_token": oldPlusId
            ]
        ]
        XCTAssertEqual(CodexCredentialPolicy.resolveEffectiveAuthSelection(from: rootEmailConflictSwitchJSON)?.idConflictsWithAccess, true)
        XCTAssertNil(CodexAccountIdentity(authJSON: rootEmailConflictSwitchJSON).accountId)
        XCTAssertNil(CodexAccountIdentity.rendererPrincipal(fromAuthJSON: rootEmailConflictSwitchJSON))

        // 24. Round 11 P2 #2: Pure nested credential with valid refresh + root-only oauth_provenance synced with access-only candidate
        let pureNestedRootProvURL = directory.appendingPathComponent("pure-nested-root-prov.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt",
            "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "oauth_provenance": ["issuer": "https://auth.openai.com", "client_id": "app_root_for_nested"],
            "tokens": [
                "account_id": "biz-ws",
                "access_token": bizAccess,
                "refresh_token": "rt-nested-valid"
            ]
        ]).write(to: pureNestedRootProvURL)
        let pureNestedOrig = try provider.loadCredentials(from: pureNestedRootProvURL.path)
        XCTAssertEqual(pureNestedOrig.oauthClientId, "app_root_for_nested")
        XCTAssertNotNil(provider.persistRefreshedCredentials(newerAccessCreds, replacing: pureNestedOrig, to: pureNestedRootProvURL.path))
        let pureNestedReloaded = try provider.loadCredentials(from: pureNestedRootProvURL.path)
        XCTAssertEqual(pureNestedReloaded.accessToken, newerAccessOnly)
        XCTAssertEqual(pureNestedReloaded.refreshToken, "rt-nested-valid")
        XCTAssertEqual(pureNestedReloaded.oauthClientId, "app_root_for_nested")

        // 25. Round 11 P2 #3: Root-only account_id normalization preserves unknown native session metadata
        let rootOnlyWithMetaJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "account_id": "biz-ws",
            "other_sessions": ["keep-me"],
            "tokens": [
                "access_token": bizAccess,
                "id_token": oldPlusId,
                "refresh_token": "rt-root-switch",
                "login_owner_id": "owner-keep"
            ]
        ]
        let rootOnlyWithMetaRec = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: try JSONSerialization.data(withJSONObject: rootOnlyWithMetaJSON),
            expectedIdentity: CodexAccountIdentity(accountId: "biz-ws", userId: "member-dual"),
            candidatePaths: []
        )
        XCTAssertTrue(rootOnlyWithMetaRec.isValidBaseline)
        let metaTokens = try XCTUnwrap(rootOnlyWithMetaRec.nativeJSON["tokens"] as? [String: Any])
        XCTAssertEqual(metaTokens["account_id"] as? String, "biz-ws")
        XCTAssertEqual(rootOnlyWithMetaRec.nativeJSON["other_sessions"] as? [String], ["keep-me"])
        XCTAssertEqual(metaTokens["login_owner_id"] as? String, "owner-keep")

        // 26. Round 12 P1 #1: Both user-only access JWTs without iat/exp + nested id_token with positive iat must NOT promote unproven refresh
        let userOnlyNoTs = try jwt([
            "https://api.openai.com/auth": ["chatgpt_user_id": "member-dual"]
        ])
        let userOnlyNoTsId = try jwt([
            "iat": now,
            "https://api.openai.com/auth": ["chatgpt_user_id": "member-dual"]
        ])
        let missingAccessTsJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "account_id": "biz-ws",
            "access_token": userOnlyNoTs,
            "tokens": [
                "access_token": userOnlyNoTs,
                "id_token": userOnlyNoTsId,
                "refresh_token": "rt-id-iat-unproven",
                "oauth_provenance": ["issuer": "https://auth.openai.com", "client_id": "app_id_iat_unproven"]
            ]
        ]
        XCTAssertNil(CodexCredentialPolicy.resolveEffectiveAuthSelection(from: missingAccessTsJSON)?.refreshToken)
        let missingAccessTsRec = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: try JSONSerialization.data(withJSONObject: missingAccessTsJSON),
            expectedIdentity: CodexAccountIdentity(accountId: "biz-ws", userId: "member-dual"),
            candidatePaths: []
        )
        if missingAccessTsRec.isValidBaseline {
            let tok = missingAccessTsRec.nativeJSON["tokens"] as? [String: Any]
            XCTAssertNotEqual(tok?["refresh_token"] as? String, "rt-id-iat-unproven")
            XCTAssertNil(tok?["oauth_provenance"])
        }

        // 27. Round 12 P1 #2: Conflicting switched secondary group (explicit email != retained id_token email) must NOT lend refresh or become alternate
        let conflictingSwitchedSecJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "access_token": bizRefreshed,
            "tokens": [
                "account_id": "biz-ws",
                "email": "other@example.invalid",
                "access_token": bizAccess,
                "id_token": oldPlusId,
                "refresh_token": "rt-conflicting-switched-sec",
                "oauth_provenance": ["issuer": "https://auth.openai.com", "client_id": "app_bad_sec"]
            ]
        ]
        XCTAssertNil(CodexCredentialPolicy.resolveEffectiveAuthSelection(from: conflictingSwitchedSecJSON)?.refreshToken)
        let conflictingSwitchedSecURL = directory.appendingPathComponent("conflicting-switched-sec.json")
        try JSONSerialization.data(withJSONObject: conflictingSwitchedSecJSON).write(to: conflictingSwitchedSecURL)
        let conflictingSwitchedSecCreds = try provider.loadCredentials(from: conflictingSwitchedSecURL.path)
        XCTAssertNil(conflictingSwitchedSecCreds.refreshToken)
        XCTAssertNil(conflictingSwitchedSecCreds.sameSecondAlternateCredentials)

        // 28. Round 12 P2 #1: Access-only sync on dual-layout independent refreshes preserves nested effective refresh without reactivating older flat chain
        let indepSyncURL = directory.appendingPathComponent("indep-access-only-sync.json")
        try JSONSerialization.data(withJSONObject: independentProvJSON).write(to: indepSyncURL)
        let indepSyncOrig = try provider.loadCredentials(from: indepSyncURL.path)
        XCTAssertEqual(indepSyncOrig.refreshToken, "rt-nested-new")
        XCTAssertNil(indepSyncOrig.oauthClientId)
        XCTAssertNotNil(provider.persistRefreshedCredentials(newerAccessCreds, replacing: indepSyncOrig, to: indepSyncURL.path))
        let indepSyncReloaded = try provider.loadCredentials(from: indepSyncURL.path)
        XCTAssertEqual(indepSyncReloaded.accessToken, newerAccessOnly)
        XCTAssertEqual(indepSyncReloaded.refreshToken, "rt-nested-new")
        XCTAssertNil(indepSyncReloaded.oauthClientId)

        // 29. Round 13 P2 #1: Flat user-A JWT without workspace must NOT inherit conflicting nested user-B workspace in rendererPrincipal
        let userAOnly = try jwt([
            "iat": now,
            "exp": now + 86_400,
            "https://api.openai.com/auth": ["chatgpt_user_id": "user-a"]
        ])
        let userBNested = try jwt([
            "iat": now - 100,
            "exp": now + 86_400,
            "https://api.openai.com/auth": ["chatgpt_user_id": "user-b", "chatgpt_account_id": "workspace-b"]
        ])
        let rendererCrossUserJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "access_token": userAOnly,
            "tokens": [
                "chatgpt_account_id": "workspace-b",
                "access_token": userBNested
            ]
        ]
        XCTAssertNil(CodexAccountIdentity(authJSON: rendererCrossUserJSON).accountId)
        XCTAssertNil(CodexAccountIdentity.rendererPrincipal(fromAuthJSON: rendererCrossUserJSON))
        XCTAssertNil(CodexAccountIdentity.rendererOwnerHash(fromAuthJSON: rendererCrossUserJSON))

        // 30. Round 13 P2 #2: Reconciliation preserves shared OAuth provenance from refresh-only nested companion
        let refreshOnlyNestedSharedJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "account_id": "biz-ws",
            "chatgpt_user_id": "member-dual",
            "access_token": bizRefreshed,
            "refresh_token": "rt-flat-shared",
            "tokens": [
                "account_id": "biz-ws",
                "chatgpt_user_id": "member-dual",
                "refresh_token": "rt-flat-shared",
                "oauth_provenance": ["issuer": "https://auth.openai.com", "client_id": "app_nested_shared"]
            ]
        ]
        let refreshOnlyNestedSharedURL = directory.appendingPathComponent("refresh-only-nested-shared.json")
        try JSONSerialization.data(withJSONObject: refreshOnlyNestedSharedJSON).write(to: refreshOnlyNestedSharedURL)
        let ronSharedCreds = try provider.loadCredentials(from: refreshOnlyNestedSharedURL.path)
        XCTAssertEqual(ronSharedCreds.refreshToken, "rt-flat-shared")
        XCTAssertEqual(ronSharedCreds.oauthClientId, "app_nested_shared")
        let ronSharedRec = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: try JSONSerialization.data(withJSONObject: refreshOnlyNestedSharedJSON),
            expectedIdentity: CodexAccountIdentity(accountId: "biz-ws", userId: "member-dual"),
            candidatePaths: []
        )
        XCTAssertTrue(ronSharedRec.isValidBaseline)
        let ronTokens = try XCTUnwrap(ronSharedRec.nativeJSON["tokens"] as? [String: Any])
        XCTAssertEqual(ronTokens["refresh_token"] as? String, "rt-flat-shared")
        XCTAssertEqual((ronTokens["oauth_provenance"] as? [String: Any])?["client_id"] as? String, "app_nested_shared")

        // 31. Round 13 P2 #3: Root-refresh cleanup preserves native session metadata (other_sessions, login_owner_id)
        var borrowedWithMeta = borrowedProvJSON
        borrowedWithMeta["other_sessions"] = ["keep-donor"]
        var borrowedMetaTokens = borrowedWithMeta["tokens"] as! [String: Any]
        borrowedMetaTokens["login_owner_id"] = "owner-donor"
        borrowedWithMeta["tokens"] = borrowedMetaTokens
        let borrowedMetaRec = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: try JSONSerialization.data(withJSONObject: borrowedWithMeta),
            expectedIdentity: CodexAccountIdentity(accountId: "biz-ws", userId: "member-dual"),
            candidatePaths: []
        )
        XCTAssertTrue(borrowedMetaRec.isValidBaseline)
        XCTAssertNil(borrowedMetaRec.nativeJSON["refresh_token"])
        XCTAssertEqual(borrowedMetaRec.nativeJSON["other_sessions"] as? [String], ["keep-donor"])
        let bMetaTok = try XCTUnwrap(borrowedMetaRec.nativeJSON["tokens"] as? [String: Any])
        XCTAssertEqual(bMetaTok["refresh_token"] as? String, "rt-from-root-donor")
        XCTAssertEqual((bMetaTok["oauth_provenance"] as? [String: Any])?["client_id"] as? String, "app_donor_client")
        XCTAssertEqual(bMetaTok["login_owner_id"] as? String, "owner-donor")

        // 32. Round 14 P2 #1: Legacy subject-only identities must NOT produce a mixed renderer principal
        let legacySubA = try jwt(["iat": now, "exp": now + 86_400, "sub": "legacy-a"])
        let legacySubB = try jwt([
            "iat": now - 100,
            "exp": now + 86_400,
            "sub": "legacy-b",
            "https://api.openai.com/auth": ["chatgpt_account_id": "workspace-b"]
        ])
        let legacySubJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "access_token": legacySubA,
            "tokens": [
                "account_id": "workspace-b",
                "access_token": legacySubB
            ]
        ]
        XCTAssertNil(CodexAccountIdentity(authJSON: legacySubJSON).accountId)
        XCTAssertNil(CodexAccountIdentity.rendererPrincipal(fromAuthJSON: legacySubJSON))
        XCTAssertNil(CodexAccountIdentity.rendererOwnerHash(fromAuthJSON: legacySubJSON))

        // 33. Round 14 P2 #2: Reconciliation must NOT accept unproven root OAuth provenance that loadCredentials rejects
        let unprovenRootProvJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "refresh_token": "rt-shared-no-root-id",
            "oauth_provenance": ["issuer": "https://auth.openai.com", "client_id": "app_unproven_root"],
            "tokens": [
                "account_id": "biz-ws",
                "access_token": bizAccess,
                "refresh_token": "rt-shared-no-root-id"
            ]
        ]
        let unprovenRootProvURL = directory.appendingPathComponent("unproven-root-prov.json")
        try JSONSerialization.data(withJSONObject: unprovenRootProvJSON).write(to: unprovenRootProvURL)
        let unprovenRootProvCreds = try provider.loadCredentials(from: unprovenRootProvURL.path)
        XCTAssertNil(unprovenRootProvCreds.oauthClientId)
        let unprovenRootProvRec = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: try JSONSerialization.data(withJSONObject: unprovenRootProvJSON),
            expectedIdentity: CodexAccountIdentity(accountId: "biz-ws", userId: "member-dual"),
            candidatePaths: []
        )
        XCTAssertTrue(unprovenRootProvRec.isValidBaseline)
        XCTAssertNil((unprovenRootProvRec.nativeJSON["tokens"] as? [String: Any])?["oauth_provenance"])

        // 34. Round 14 P3 #1: Healing nested-only managed copy removes obsolete root refresh aliases
        let obsoleteRootCopy: [String: Any] = [
            "auth_mode": "chatgpt",
            "last_refresh": "2020-01-01T00:00:00Z",
            "refresh_token": "rt-obsolete-r1",
            "refreshToken": "rt-obsolete-r1-camel",
            "oauth_provenance": ["issuer": "https://auth.openai.com", "client_id": "app_old_r1"],
            "tokens": [
                "account_id": "biz-ws",
                "access_token": bizAccess,
                "refresh_token": "rt-nested-old"
            ]
        ]
        let liveR2URL = directory.appendingPathComponent("live-r2.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt",
            "last_refresh": SharedFormatters.iso8601String(from: Date(timeIntervalSince1970: TimeInterval(now + 200))),
            "tokens": [
                "account_id": "biz-ws",
                "access_token": newerAccessOnly,
                "refresh_token": "rt-live-r2"
            ]
        ]).write(to: liveR2URL)
        let r2Rec = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: try JSONSerialization.data(withJSONObject: obsoleteRootCopy),
            expectedIdentity: CodexAccountIdentity(accountId: "biz-ws", userId: "member-dual"),
            candidatePaths: [liveR2URL.path]
        )
        let healedR2Data = try XCTUnwrap(r2Rec.healedManagedData)
        let healedR2JSON = try XCTUnwrap(JSONSerialization.jsonObject(with: healedR2Data) as? [String: Any])
        XCTAssertNil(healedR2JSON["refresh_token"])
        XCTAssertNil(healedR2JSON["refreshToken"])
        XCTAssertNil(healedR2JSON["oauth_provenance"])
        XCTAssertEqual((healedR2JSON["tokens"] as? [String: Any])?["refresh_token"] as? String, "rt-live-r2")

        // 35. Round 15 P2 #1: Conflicting selected nested container metadata must NOT create mixed rendererPrincipal
        let conflictingNestedOnlyJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "tokens": [
                "chatgpt_user_id": "user-b",
                "chatgpt_account_id": "workspace-b",
                "access_token": userAOnly
            ]
        ]
        XCTAssertNil(CodexAccountIdentity(authJSON: conflictingNestedOnlyJSON).accountId)
        XCTAssertNil(CodexAccountIdentity.rendererPrincipal(fromAuthJSON: conflictingNestedOnlyJSON))
        XCTAssertNil(CodexAccountIdentity.rendererOwnerHash(fromAuthJSON: conflictingNestedOnlyJSON))

        // 36. Round 15 P2 #2: Reconciliation fails closed rather than discarding active refresh R2 from newer flat group
        let userOnlyNewerFlat = try jwt([
            "iat": now + 100,
            "exp": now + 172_800,
            "https://api.openai.com/auth": ["chatgpt_user_id": "member-dual"]
        ])
        let activeR2DropJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "account_id": "biz-ws",
            "access_token": userOnlyNewerFlat,
            "refresh_token": "rt-active-r2",
            "tokens": [
                "account_id": "biz-ws",
                "access_token": bizAccess
            ]
        ]
        XCTAssertEqual(CodexCredentialPolicy.resolveEffectiveAuthSelection(from: activeR2DropJSON)?.refreshToken, "rt-active-r2")
        let activeR2DropRec = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: try JSONSerialization.data(withJSONObject: activeR2DropJSON),
            expectedIdentity: CodexAccountIdentity(accountId: "biz-ws", userId: "member-dual"),
            candidatePaths: []
        )
        XCTAssertFalse(activeR2DropRec.isValidBaseline)

        // 37. Round 15 P2 #3: Dual-group reconciliation rejects older flat donor whose individual id_token email conflicts with primary
        let olderBizNoEmail = try jwt([
            "iat": now - 300,
            "exp": now + 86_400,
            "https://api.openai.com/auth": [
                "chatgpt_account_id": "biz-ws",
                "chatgpt_plan_type": "team",
                "chatgpt_user_id": "member-dual"
            ]
        ])
        let emailBIdNoUser = try jwt([
            "iat": now - 200,
            "exp": now + 3_600,
            "email": "evil@example.invalid"
        ])
        let donorIdEmailConflictJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "account_id": "biz-ws",
            "access_token": olderBizNoEmail,
            "id_token": emailBIdNoUser,
            "refresh_token": "rt-bad-email-id",
            "oauth_provenance": ["issuer": "https://auth.openai.com", "client_id": "app_bad_email_id"],
            "tokens": [
                "account_id": "biz-ws",
                "access_token": bizAccessWithEmail
            ]
        ]
        let donorIdEmailURL = directory.appendingPathComponent("donor-id-email-conflict.json")
        try JSONSerialization.data(withJSONObject: donorIdEmailConflictJSON).write(to: donorIdEmailURL)
        let donorIdEmailCreds = try provider.loadCredentials(from: donorIdEmailURL.path)
        XCTAssertNil(donorIdEmailCreds.refreshToken)
        let donorIdEmailRec = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: try JSONSerialization.data(withJSONObject: donorIdEmailConflictJSON),
            expectedIdentity: CodexAccountIdentity(accountId: "biz-ws", userId: "member-dual"),
            candidatePaths: []
        )
        if donorIdEmailRec.isValidBaseline {
            let tok = donorIdEmailRec.nativeJSON["tokens"] as? [String: Any]
            XCTAssertNotEqual(tok?["refresh_token"] as? String, "rt-bad-email-id")
            XCTAssertNil(tok?["oauth_provenance"])
        }

        // 38. Round 16 P2 #1: Reconciliation fails closed rather than downgrading active refresh R2 to older nested R1
        let dualRefreshDowngradeJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "account_id": "biz-ws",
            "access_token": userOnlyNewerFlat,
            "refresh_token": "rt-active-r2",
            "tokens": [
                "account_id": "biz-ws",
                "access_token": bizAccess,
                "refresh_token": "rt-older-r1"
            ]
        ]
        XCTAssertEqual(CodexCredentialPolicy.resolveEffectiveAuthSelection(from: dualRefreshDowngradeJSON)?.refreshToken, "rt-active-r2")
        let dualRefreshDowngradeRec = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: try JSONSerialization.data(withJSONObject: dualRefreshDowngradeJSON),
            expectedIdentity: CodexAccountIdentity(accountId: "biz-ws", userId: "member-dual"),
            candidatePaths: []
        )
        XCTAssertFalse(dualRefreshDowngradeRec.isValidBaseline)

        // 39. Round 16 P2 #2: Equal-iat reversed donor conflict with later last_refresh fails closed
        let eqIatFlatWithEmail = try jwt([
            "iat": now,
            "exp": now + 86_400,
            "email": "dual@example.com",
            "https://api.openai.com/auth": [
                "chatgpt_account_id": "biz-ws",
                "chatgpt_plan_type": "team",
                "chatgpt_user_id": "member-dual"
            ]
        ])
        let eqIatNestedNoEmail = try jwt([
            "iat": now,
            "exp": now + 86_400,
            "https://api.openai.com/auth": [
                "chatgpt_account_id": "biz-ws",
                "chatgpt_plan_type": "team",
                "chatgpt_user_id": "member-dual"
            ]
        ])
        let eqIatReversedDonorJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "flat_last_refresh": "2020-01-01T00:00:00Z",
            "account_id": "biz-ws",
            "access_token": eqIatFlatWithEmail,
            "tokens": [
                "account_id": "biz-ws",
                "access_token": eqIatNestedNoEmail,
                "id_token": emailBIdNoUser,
                "refresh_token": "rt-bad-eq-iat",
                "oauth_provenance": ["issuer": "https://auth.openai.com", "client_id": "app_bad_eq_iat"],
                "last_refresh": SharedFormatters.iso8601String(from: Date())
            ]
        ]
        XCTAssertNil(CodexCredentialPolicy.resolveEffectiveAuthSelection(from: eqIatReversedDonorJSON)?.refreshToken)
        let eqIatReversedURL = directory.appendingPathComponent("eq-iat-reversed-donor.json")
        try JSONSerialization.data(withJSONObject: eqIatReversedDonorJSON).write(to: eqIatReversedURL)
        let eqIatReversedCreds = try provider.loadCredentials(from: eqIatReversedURL.path)
        XCTAssertNil(eqIatReversedCreds.refreshToken)
        let eqIatReversedRec = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: try JSONSerialization.data(withJSONObject: eqIatReversedDonorJSON),
            expectedIdentity: CodexAccountIdentity(accountId: "biz-ws", userId: "member-dual"),
            candidatePaths: []
        )
        XCTAssertFalse(eqIatReversedRec.isValidBaseline)

        // 40. Round 16 P2 #3: Claimless access JWT with container/root user fallback blocks cross-user workspace mixing
        let flatClaimlessCrossUserJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "chatgpt_user_id": "user-a",
            "access_token": idlessAccess,
            "tokens": [
                "chatgpt_user_id": "user-b",
                "chatgpt_account_id": "workspace-b"
            ]
        ]
        XCTAssertNil(CodexAccountIdentity(authJSON: flatClaimlessCrossUserJSON).accountId)
        XCTAssertNil(CodexAccountIdentity.rendererPrincipal(fromAuthJSON: flatClaimlessCrossUserJSON))
        XCTAssertNil(CodexAccountIdentity.rendererOwnerHash(fromAuthJSON: flatClaimlessCrossUserJSON))

        let nestedClaimlessCrossUserJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "chatgpt_user_id": "user-b",
            "chatgpt_account_id": "workspace-b",
            "tokens": [
                "chatgpt_user_id": "user-a",
                "access_token": idlessAccess
            ]
        ]
        XCTAssertNil(CodexAccountIdentity(authJSON: nestedClaimlessCrossUserJSON).accountId)
        XCTAssertNil(CodexAccountIdentity.rendererPrincipal(fromAuthJSON: nestedClaimlessCrossUserJSON))
        XCTAssertNil(CodexAccountIdentity.rendererOwnerHash(fromAuthJSON: nestedClaimlessCrossUserJSON))

        // 39b / Round 17 P3 #1: Equal-iat nil/nil reversed donor conflict exercises reversal guard independently
        let eqIatNilRefreshReversedJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "flat_last_refresh": "2020-01-01T00:00:00Z",
            "account_id": "biz-ws",
            "access_token": eqIatFlatWithEmail,
            "tokens": [
                "account_id": "biz-ws",
                "access_token": eqIatNestedNoEmail,
                "id_token": emailBIdNoUser,
                "last_refresh": SharedFormatters.iso8601String(from: Date())
            ]
        ]
        XCTAssertNil(CodexCredentialPolicy.resolveEffectiveAuthSelection(from: eqIatNilRefreshReversedJSON)?.refreshToken)
        let eqIatNilRefreshRec = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: try JSONSerialization.data(withJSONObject: eqIatNilRefreshReversedJSON),
            expectedIdentity: CodexAccountIdentity(accountId: "biz-ws", userId: "member-dual"),
            candidatePaths: []
        )
        XCTAssertFalse(eqIatNilRefreshRec.isValidBaseline)

        // 41. Round 17 P2 #1: Provider loadCredentials matches renderer on nestedClaimlessCrossUserJSON
        let nestedClaimlessURL = directory.appendingPathComponent("nested-claimless-cross-user.json")
        try JSONSerialization.data(withJSONObject: nestedClaimlessCrossUserJSON).write(to: nestedClaimlessURL)
        let nestedClaimlessCreds = try provider.loadCredentials(from: nestedClaimlessURL.path)
        XCTAssertNil(nestedClaimlessCreds.accountId)
        XCTAssertNil(nestedClaimlessCreds.jwtUserId)

        // 42. Round 17 P2 #2: Root user fallback must not conceal conflicting nested email metadata
        let nestedEmailConflictWithRootUserJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "email": "b@example.invalid",
            "chatgpt_user_id": "user-b",
            "chatgpt_account_id": "workspace-b",
            "tokens": [
                "email": "a@example.invalid",
                "access_token": idlessAccess
            ]
        ]
        XCTAssertNil(CodexAccountIdentity(authJSON: nestedEmailConflictWithRootUserJSON).accountId)
        XCTAssertNil(CodexAccountIdentity.rendererPrincipal(fromAuthJSON: nestedEmailConflictWithRootUserJSON))
        XCTAssertNil(CodexAccountIdentity.rendererOwnerHash(fromAuthJSON: nestedEmailConflictWithRootUserJSON))
        let nestedEmailConflictURL = directory.appendingPathComponent("nested-email-conflict-root-user.json")
        try JSONSerialization.data(withJSONObject: nestedEmailConflictWithRootUserJSON).write(to: nestedEmailConflictURL)
        let nestedEmailConflictCreds = try provider.loadCredentials(from: nestedEmailConflictURL.path)
        XCTAssertNil(nestedEmailConflictCreds.accountId)
        XCTAssertNil(nestedEmailConflictCreds.accountEmail)

        // 43. Round 17 P2 #3: Mixed API-key/OAuth snapshot fails closed in reconciliation
        let mixedApiKeyOAuthJSON: [String: Any] = [
            "OPENAI_API_KEY": "sk-live-mixed",
            "auth_mode": "chatgpt",
            "tokens": [
                "account_id": "biz-ws",
                "access_token": bizAccess,
                "refresh_token": "rt-stale-oauth"
            ]
        ]
        XCTAssertEqual(CodexCredentialPolicy.resolveEffectiveAuthSelection(from: mixedApiKeyOAuthJSON)?.isApiKeyMode, true)
        let mixedApiKeyOAuthRec = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: try JSONSerialization.data(withJSONObject: mixedApiKeyOAuthJSON),
            expectedIdentity: CodexAccountIdentity(accountId: "biz-ws", userId: "member-dual"),
            candidatePaths: []
        )
        XCTAssertFalse(mixedApiKeyOAuthRec.isValidBaseline)
        XCTAssertNil(CodexAccountIdentity(authJSON: mixedApiKeyOAuthJSON).accountId)
        XCTAssertNil(CodexAccountIdentity(authJSON: mixedApiKeyOAuthJSON).userId)
        XCTAssertNil(CodexAccountIdentity(authJSON: mixedApiKeyOAuthJSON).email)
        XCTAssertNil(CodexAccountIdentity.rendererPrincipal(fromAuthJSON: mixedApiKeyOAuthJSON))
        XCTAssertNil(CodexAccountIdentity.rendererOwnerHash(fromAuthJSON: mixedApiKeyOAuthJSON))
        XCTAssertNil(CodexAccountIdentity.effectiveDisplayPlanType(fromAuthJSON: mixedApiKeyOAuthJSON))

        // 44. Round 18 P2 #1: Conflicting nested container + duplicated root account_id fails closed in provider too
        var conflictingNestedDupRootJSON = conflictingNestedOnlyJSON
        conflictingNestedDupRootJSON["account_id"] = "workspace-b"
        let conflictingNestedDupRootURL = directory.appendingPathComponent("conflicting-nested-dup-root.json")
        try JSONSerialization.data(withJSONObject: conflictingNestedDupRootJSON).write(to: conflictingNestedDupRootURL)
        let conflictingNestedDupRootCreds = try provider.loadCredentials(from: conflictingNestedDupRootURL.path)
        XCTAssertNil(CodexAccountIdentity(authJSON: conflictingNestedDupRootJSON).accountId)
        XCTAssertNil(CodexAccountIdentity.rendererPrincipal(fromAuthJSON: conflictingNestedDupRootJSON))
        XCTAssertNil(CodexAccountIdentity.rendererOwnerHash(fromAuthJSON: conflictingNestedDupRootJSON))
        XCTAssertNil(conflictingNestedDupRootCreds.accountId)
        let rejectedWsKey = CodexAccountIdentity(accountId: "workspace-b", userId: "user-a").nativeKey!
        var rejectedWsGuardDoc = CodexRefreshGuardStore.Document()
        rejectedWsGuardDoc.entriesByIdentity[rejectedWsKey] = CodexRefreshGuardStore.Entry(
            compactedIssuedAtFloor: Double(now + 10_000)
        )
        XCTAssertEqual(
            CodexRefreshGuardStore.consumedFileChangeStatus(
                path: conflictingNestedDupRootURL.path,
                expectedFingerprint: "v2:different",
                guardDocument: rejectedWsGuardDoc
            ),
            .confirmedAdmissible
        )

        // 45. Round 18 P2 #2: Renderer rejects internally inconsistent secondary workspace; preserves valid switched secondary
        let userAWs1 = try jwt([
            "iat": now - 100,
            "exp": now + 86_400,
            "https://api.openai.com/auth": [
                "chatgpt_user_id": "user-a",
                "chatgpt_account_id": "ws-1"
            ]
        ])
        let inconsistentSecondaryWsJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "access_token": userAOnly,
            "tokens": [
                "account_id": "ws-2",
                "access_token": userAWs1
            ]
        ]
        XCTAssertNil(CodexAccountIdentity(authJSON: inconsistentSecondaryWsJSON).accountId)
        XCTAssertNil(CodexAccountIdentity.rendererPrincipal(fromAuthJSON: inconsistentSecondaryWsJSON))
        XCTAssertNil(CodexAccountIdentity.rendererOwnerHash(fromAuthJSON: inconsistentSecondaryWsJSON))

        let validSwitchedSecondaryJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "access_token": userOnlyNewerFlat,
            "tokens": [
                "account_id": "biz-ws",
                "access_token": bizAccess,
                "id_token": oldPlusId
            ]
        ]
        XCTAssertEqual(CodexAccountIdentity(authJSON: validSwitchedSecondaryJSON).accountId, "biz-ws")

        // 46. Round 19 P3 #1: Refresh-only metadata must not inherit conflicting root plan_type
        let refreshOnlyPlanLeakJSON: [String: Any] = [
            "account_id": "workspace-b",
            "plan_type": "plus",
            "tokens": [
                "account_id": "workspace-a",
                "refresh_token": "fixture-refresh"
            ]
        ]
        XCTAssertNil(CodexAccountIdentity.effectiveDisplayPlanType(fromAuthJSON: refreshOnlyPlanLeakJSON))
        let refreshOnlyPlanMatchJSON: [String: Any] = [
            "account_id": "workspace-a",
            "plan_type": "plus",
            "tokens": [
                "account_id": "workspace-a",
                "refresh_token": "fixture-refresh"
            ]
        ]
        XCTAssertEqual(CodexAccountIdentity.effectiveDisplayPlanType(fromAuthJSON: refreshOnlyPlanMatchJSON), "plus")

        // 47. Round 20 P2 #1: Conflicting nested tokens.account_id vs id_token workspace suppresses root user fallback
        let idTokenOnlyWsA = try jwt([
            "iat": now - 100,
            "exp": now + 3_600,
            "https://api.openai.com/auth": [
                "chatgpt_account_id": "workspace-a"
            ]
        ])
        let nestedContainerVsIdWsJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "chatgpt_user_id": "user-b",
            "tokens": [
                "account_id": "workspace-b",
                "access_token": idlessAccess,
                "id_token": idTokenOnlyWsA
            ]
        ]
        let nestedContainerVsIdWsURL = directory.appendingPathComponent("nested-container-vs-id-ws.json")
        try JSONSerialization.data(withJSONObject: nestedContainerVsIdWsJSON).write(to: nestedContainerVsIdWsURL)
        let nestedContainerVsIdWsCreds = try provider.loadCredentials(from: nestedContainerVsIdWsURL.path)
        XCTAssertNil(CodexAccountIdentity(authJSON: nestedContainerVsIdWsJSON).userId)
        XCTAssertNil(CodexAccountIdentity.rendererPrincipal(fromAuthJSON: nestedContainerVsIdWsJSON))
        XCTAssertNil(CodexAccountIdentity.rendererOwnerHash(fromAuthJSON: nestedContainerVsIdWsJSON))
        XCTAssertNil(nestedContainerVsIdWsCreds.jwtUserId)

        // 48. Round 20 P2 #2: Unmatched refresh-only secondary workspace must not contaminate renderer or provider
        let unmatchedRefreshRootJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "account_id": "workspace-b",
            "refresh_token": "rt-root-unmatched",
            "tokens": [
                "access_token": userAOnly
            ]
        ]
        let unmatchedRefreshRootURL = directory.appendingPathComponent("unmatched-refresh-root.json")
        try JSONSerialization.data(withJSONObject: unmatchedRefreshRootJSON).write(to: unmatchedRefreshRootURL)
        let unmatchedRefreshRootCreds = try provider.loadCredentials(from: unmatchedRefreshRootURL.path)
        XCTAssertNil(CodexAccountIdentity(authJSON: unmatchedRefreshRootJSON).accountId)
        XCTAssertNil(CodexAccountIdentity.rendererPrincipal(fromAuthJSON: unmatchedRefreshRootJSON))
        XCTAssertNil(CodexAccountIdentity.rendererOwnerHash(fromAuthJSON: unmatchedRefreshRootJSON))
        XCTAssertNil(unmatchedRefreshRootCreds.accountId)

        let unmatchedRefreshNestedJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "access_token": userAOnly,
            "tokens": [
                "account_id": "workspace-b",
                "refresh_token": "rt-nested-unmatched"
            ]
        ]
        XCTAssertNil(CodexAccountIdentity(authJSON: unmatchedRefreshNestedJSON).accountId)
        XCTAssertNil(CodexAccountIdentity.rendererPrincipal(fromAuthJSON: unmatchedRefreshNestedJSON))

        // 49. Round 21 P2 #1: Standalone flat refresh-only credential preserves identity metadata
        let standaloneFlatRefreshJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "account_id": "ws-flat-only",
            "chatgpt_user_id": "user-flat-only",
            "email": "flat-only@example.invalid",
            "refresh_token": "rt-flat-only"
        ]
        let standaloneFlatRefreshId = CodexAccountIdentity(authJSON: standaloneFlatRefreshJSON)
        let standaloneFlatRefreshPrincipal = CodexAccountIdentity.rendererPrincipal(fromAuthJSON: standaloneFlatRefreshJSON)
        XCTAssertEqual(standaloneFlatRefreshId.accountId, "ws-flat-only")
        XCTAssertEqual(standaloneFlatRefreshId.userId, "user-flat-only")
        XCTAssertEqual(standaloneFlatRefreshId.email, "flat-only@example.invalid")
        XCTAssertEqual(standaloneFlatRefreshPrincipal?.userId, "user-flat-only")
        XCTAssertEqual(standaloneFlatRefreshPrincipal?.accountId, "ws-flat-only")

        // 50. Round 21 P2 #2: Persisting same-second alternate without id_token clears stale id_token plan & FedRAMP metadata
        let sameSecOldPlan = try jwt([
            "jti": "plan-old", "iat": now, "exp": now + 86_400,
            "https://api.openai.com/auth": [
                "chatgpt_account_id": "biz-ws",
                "chatgpt_plan_type": "plus",
                "chatgpt_user_id": "member-dual",
                "chatgpt_account_is_fedramp": true
            ]
        ])
        let sameWsOldId = try jwt([
            "jti": "id-old", "iat": now, "exp": now + 86_400,
            "https://api.openai.com/auth": [
                "chatgpt_account_id": "biz-ws",
                "chatgpt_plan_type": "plus",
                "chatgpt_user_id": "member-dual",
                "chatgpt_account_is_fedramp": true
            ]
        ])
        let sameSecNewPlan = try jwt([
            "jti": "plan-new", "iat": now, "exp": now + 86_400,
            "https://api.openai.com/auth": [
                "chatgpt_account_id": "biz-ws",
                "chatgpt_plan_type": "team",
                "chatgpt_user_id": "member-dual"
            ]
        ])
        let staleIdHealURL = directory.appendingPathComponent("stale-id-heal.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt",
            "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "account_id": "biz-ws",
            "access_token": sameSecOldPlan,
            "id_token": sameWsOldId,
            "refresh_token": "rt-stale-id",
            "tokens": [
                "account_id": "biz-ws",
                "access_token": sameSecNewPlan
            ]
        ]).write(to: staleIdHealURL)
        let staleIdOrig = try provider.loadCredentials(from: staleIdHealURL.path)
        XCTAssertEqual(staleIdOrig.jwtPlanType, "plus")
        XCTAssertTrue(staleIdOrig.isFedrampAccount)
        let staleIdAlt = try XCTUnwrap(staleIdOrig.sameSecondAlternateCredentials)
        XCTAssertNil(staleIdAlt.idToken)
        XCTAssertEqual(staleIdAlt.jwtPlanType, "team")
        XCTAssertFalse(staleIdAlt.isFedrampAccount)
        XCTAssertNotNil(provider.persistRefreshedCredentials(staleIdAlt, replacing: staleIdOrig, to: staleIdHealURL.path))
        let staleIdAfter = try JSONSerialization.jsonObject(with: Data(contentsOf: staleIdHealURL)) as? [String: Any]
        XCTAssertNil(staleIdAfter?["id_token"])
        XCTAssertNil(staleIdAfter?["idToken"])
        XCTAssertNil((staleIdAfter?["tokens"] as? [String: Any])?["id_token"])
        XCTAssertNil((staleIdAfter?["tokens"] as? [String: Any])?["idToken"])
        let staleIdReloaded = try provider.loadCredentials(from: staleIdHealURL.path)
        XCTAssertEqual(staleIdReloaded.accessToken, sameSecNewPlan)
        XCTAssertNil(staleIdReloaded.idToken)
        XCTAssertEqual(staleIdReloaded.jwtPlanType, "team")
        XCTAssertFalse(staleIdReloaded.isFedrampAccount)

        // Round 22 P3 #1: Reverse-layout camelCase stale idToken aliases cleared without FedRAMP claim on replacement
        let staleCamelURL = directory.appendingPathComponent("stale-camel-id-heal.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt",
            "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "account_id": "biz-ws",
            "access_token": sameSecNewPlan,
            "idToken": sameWsOldId,
            "tokens": [
                "account_id": "biz-ws",
                "access_token": sameSecOldPlan,
                "idToken": sameWsOldId,
                "refresh_token": "rt-camel-stale"
            ]
        ]).write(to: staleCamelURL)
        let staleCamelOrig = try provider.loadCredentials(from: staleCamelURL.path)
        XCTAssertEqual(staleCamelOrig.jwtPlanType, "plus")
        XCTAssertTrue(staleCamelOrig.isFedrampAccount)
        XCTAssertNotNil(provider.persistRefreshedCredentials(staleIdAlt, replacing: staleCamelOrig, to: staleCamelURL.path))
        let staleCamelAfter = try JSONSerialization.jsonObject(with: Data(contentsOf: staleCamelURL)) as? [String: Any]
        XCTAssertNil(staleCamelAfter?["id_token"])
        XCTAssertNil(staleCamelAfter?["idToken"])
        XCTAssertNil((staleCamelAfter?["tokens"] as? [String: Any])?["id_token"])
        XCTAssertNil((staleCamelAfter?["tokens"] as? [String: Any])?["idToken"])
        let staleCamelReloaded = try provider.loadCredentials(from: staleCamelURL.path)
        XCTAssertEqual(staleCamelReloaded.jwtPlanType, "team")
        XCTAssertFalse(staleCamelReloaded.isFedrampAccount)

        // 51. Round 22 P2 #1: Older borrowed secondary id_token must not override newer primary plan/FedRAMP
        let newerPrimaryTeam = try jwt([
            "iat": now + 100, "exp": now + 172_800,
            "https://api.openai.com/auth": [
                "chatgpt_account_id": "biz-ws",
                "chatgpt_plan_type": "team",
                "chatgpt_user_id": "member-dual"
            ]
        ])
        let olderSecondaryPlus = try jwt([
            "iat": now - 100, "exp": now + 86_400,
            "https://api.openai.com/auth": [
                "chatgpt_account_id": "biz-ws",
                "chatgpt_plan_type": "plus",
                "chatgpt_user_id": "member-dual"
            ]
        ])
        let borrowedIdPlanJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "account_id": "biz-ws",
            "access_token": newerPrimaryTeam,
            "tokens": [
                "account_id": "biz-ws",
                "access_token": olderSecondaryPlus,
                "id_token": sameWsOldId
            ]
        ]
        let borrowedIdPlanURL = directory.appendingPathComponent("borrowed-id-plan.json")
        try JSONSerialization.data(withJSONObject: borrowedIdPlanJSON).write(to: borrowedIdPlanURL)
        let borrowedIdPlanCreds = try provider.loadCredentials(from: borrowedIdPlanURL.path)
        XCTAssertEqual(borrowedIdPlanCreds.jwtPlanType, "team")
        XCTAssertFalse(borrowedIdPlanCreds.isFedrampAccount)
        XCTAssertTrue(borrowedIdPlanCreds.idTokenWasBorrowed)
        XCTAssertEqual(CodexAccountIdentity.effectiveJWTPlanType(fromAuthJSON: borrowedIdPlanJSON), "team")
        // Round 23 P2 #1: Persisting after successful read must NOT promote borrowed secondary id_token into primary
        XCTAssertNotNil(provider.persistRefreshedCredentials(borrowedIdPlanCreds, replacing: borrowedIdPlanCreds, to: borrowedIdPlanURL.path))
        let borrowedAfter = try JSONSerialization.jsonObject(with: Data(contentsOf: borrowedIdPlanURL)) as? [String: Any] ?? [:]
        XCTAssertNil(borrowedAfter["id_token"])
        XCTAssertNil(borrowedAfter["idToken"])
        XCTAssertNil((borrowedAfter["tokens"] as? [String: Any])?["id_token"])
        XCTAssertNil((borrowedAfter["tokens"] as? [String: Any])?["idToken"])
        let borrowedReloaded = try provider.loadCredentials(from: borrowedIdPlanURL.path)
        XCTAssertEqual(borrowedReloaded.jwtPlanType, "team")
        XCTAssertFalse(borrowedReloaded.isFedrampAccount)
        XCTAssertNil(borrowedReloaded.idToken)

        // 52. Round 22 P2 #2 + Round 23 P2 #2: Explicit native user_id must not conflict with legacy JWT sub (flat & nested)
        let legacySubOnlyAccess = try jwt([
            "iat": now, "exp": now + 86_400,
            "sub": "auth0|legacy-123"
        ])
        let nativeRootVsLegacySubJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "account_id": "ws-legacy",
            "chatgpt_user_id": "user-native",
            "access_token": legacySubOnlyAccess
        ]
        let nativeRootVsLegacySubURL = directory.appendingPathComponent("native-root-legacy-sub.json")
        try JSONSerialization.data(withJSONObject: nativeRootVsLegacySubJSON).write(to: nativeRootVsLegacySubURL)
        let nativeRootVsLegacySubCreds = try provider.loadCredentials(from: nativeRootVsLegacySubURL.path)
        let nativeRootVsLegacySubId = CodexAccountIdentity(authJSON: nativeRootVsLegacySubJSON)
        let nativeRootVsLegacySubPrincipal = CodexAccountIdentity.rendererPrincipal(fromAuthJSON: nativeRootVsLegacySubJSON)
        XCTAssertEqual(nativeRootVsLegacySubId.accountId, "ws-legacy")
        XCTAssertEqual(nativeRootVsLegacySubId.userId, "user-native")
        XCTAssertEqual(nativeRootVsLegacySubPrincipal?.userId, "user-native")
        XCTAssertEqual(nativeRootVsLegacySubPrincipal?.accountId, "ws-legacy")
        XCTAssertEqual(nativeRootVsLegacySubCreds.accountId, "ws-legacy")
        XCTAssertEqual(nativeRootVsLegacySubCreds.jwtUserId, "user-native")
        XCTAssertTrue(provider.credentialIdentityIsCompatible(nativeRootVsLegacySubId, with: nativeRootVsLegacySubCreds))
        XCTAssertTrue(provider.credentialIdentityIsCompatible(CodexAccountIdentity(accountId: "ws-legacy", userId: "auth0|legacy-123"), with: nativeRootVsLegacySubCreds))
        XCTAssertFalse(provider.credentialIdentityIsCompatible(CodexAccountIdentity(accountId: "ws-legacy", userId: "user-other"), with: nativeRootVsLegacySubCreds))

        let nativeRootVsLegacySubNestedJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "account_id": "ws-legacy",
            "chatgpt_user_id": "user-native",
            "tokens": ["access_token": legacySubOnlyAccess]
        ]
        let nativeRootVsLegacySubNestedURL = directory.appendingPathComponent("native-root-legacy-sub-nested.json")
        try JSONSerialization.data(withJSONObject: nativeRootVsLegacySubNestedJSON).write(to: nativeRootVsLegacySubNestedURL)
        let nativeRootVsLegacySubNestedCreds = try provider.loadCredentials(from: nativeRootVsLegacySubNestedURL.path)
        let nativeRootVsLegacySubNestedId = CodexAccountIdentity(authJSON: nativeRootVsLegacySubNestedJSON)
        let nativeRootVsLegacySubNestedPrincipal = CodexAccountIdentity.rendererPrincipal(fromAuthJSON: nativeRootVsLegacySubNestedJSON)
        XCTAssertEqual(nativeRootVsLegacySubNestedId.accountId, "ws-legacy")
        XCTAssertEqual(nativeRootVsLegacySubNestedId.userId, "user-native")
        XCTAssertEqual(nativeRootVsLegacySubNestedPrincipal?.userId, "user-native")
        XCTAssertEqual(nativeRootVsLegacySubNestedPrincipal?.accountId, "ws-legacy")
        XCTAssertEqual(nativeRootVsLegacySubNestedCreds.accountId, "ws-legacy")
        XCTAssertEqual(nativeRootVsLegacySubNestedCreds.jwtUserId, "user-native")
        XCTAssertTrue(provider.credentialIdentityIsCompatible(nativeRootVsLegacySubNestedId, with: nativeRootVsLegacySubNestedCreds))
        XCTAssertTrue(provider.credentialIdentityIsCompatible(CodexAccountIdentity(accountId: "ws-legacy", userId: "auth0|legacy-123"), with: nativeRootVsLegacySubNestedCreds))
        XCTAssertFalse(provider.credentialIdentityIsCompatible(CodexAccountIdentity(accountId: "ws-legacy", userId: "user-other"), with: nativeRootVsLegacySubNestedCreds))

        // 53. Round 24 P2 #2: Nested-only tokens.chatgpt_user_id with legacy sub access token
        let nestedOnlyNativeUserJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "tokens": [
                "account_id": "ws-legacy",
                "chatgpt_user_id": "user-native",
                "access_token": legacySubOnlyAccess
            ]
        ]
        let nestedOnlyNativeUserURL = directory.appendingPathComponent("nested-only-native-user.json")
        try JSONSerialization.data(withJSONObject: nestedOnlyNativeUserJSON).write(to: nestedOnlyNativeUserURL)
        let nestedOnlyNativeUserCreds = try provider.loadCredentials(from: nestedOnlyNativeUserURL.path)
        let nestedOnlyNativeUserId = CodexAccountIdentity(authJSON: nestedOnlyNativeUserJSON)
        let nestedOnlyNativeUserPrincipal = CodexAccountIdentity.rendererPrincipal(fromAuthJSON: nestedOnlyNativeUserJSON)
        XCTAssertEqual(nestedOnlyNativeUserId.accountId, "ws-legacy")
        XCTAssertEqual(nestedOnlyNativeUserId.userId, "user-native")
        XCTAssertEqual(nestedOnlyNativeUserPrincipal?.userId, "user-native")
        XCTAssertEqual(nestedOnlyNativeUserPrincipal?.accountId, "ws-legacy")
        XCTAssertEqual(nestedOnlyNativeUserCreds.accountId, "ws-legacy")
        XCTAssertEqual(nestedOnlyNativeUserCreds.jwtUserId, "user-native")
        XCTAssertTrue(provider.credentialIdentityIsCompatible(nestedOnlyNativeUserId, with: nestedOnlyNativeUserCreds))
        XCTAssertTrue(provider.credentialIdentityIsCompatible(CodexAccountIdentity(accountId: "ws-legacy", userId: "auth0|legacy-123"), with: nestedOnlyNativeUserCreds))
        XCTAssertFalse(provider.credentialIdentityIsCompatible(CodexAccountIdentity(accountId: "ws-legacy", userId: "user-other"), with: nestedOnlyNativeUserCreds))

        // 54. Round 24 P2 #1: OAuth refresh preserves native jwtUserId for unchanged legacy sub; rejects changed sub
        let legacySubRefreshedSame = try jwt([
            "iat": now + 120, "exp": now + 172_800,
            "sub": "auth0|legacy-123"
        ])
        let legacySubRefreshedOther = try jwt([
            "iat": now + 120, "exp": now + 172_800,
            "sub": "auth0|other-999"
        ])
        let legacyRefreshSameJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "account_id": "ws-legacy",
            "chatgpt_user_id": "user-native",
            "access_token": legacySubOnlyAccess,
            "refresh_token": "rt-legacy-1"
        ]
        let legacyRefreshSameURL = directory.appendingPathComponent("legacy-refresh-same.json")
        try JSONSerialization.data(withJSONObject: legacyRefreshSameJSON).write(to: legacyRefreshSameURL)
        let legacyCred = AccountCredential(
            providerId: "codex",
            authMethod: .authFile,
            credential: legacyRefreshSameURL.path,
            metadata: ["accountId": "ws-legacy", "workspaceUserId": "user-native"]
        )
        let sameSubResp = try JSONSerialization.data(withJSONObject: [
            "access_token": legacySubRefreshedSame,
            "refresh_token": "rt-legacy-2"
        ])
        StubURLProtocol.respond(oauth, body: String(decoding: sameSubResp, as: UTF8.self))
        StubURLProtocol.respond("https://chatgpt.com/backend-api/wham/usage", handler: { req in
            req.headers["Authorization"] == "Bearer \(legacySubRefreshedSame)" ? (200, #"{"plan_type":"team"}"#) : (401, "{}")
        })
        _ = try await provider.fetchUsage(with: legacyCred)
        let legacyReloaded = try provider.loadCredentials(from: legacyRefreshSameURL.path)
        XCTAssertEqual(legacyReloaded.accessToken, legacySubRefreshedSame)
        XCTAssertEqual(legacyReloaded.refreshToken, "rt-legacy-2")
        XCTAssertEqual(legacyReloaded.accountId, "ws-legacy")
        XCTAssertEqual(legacyReloaded.jwtUserId, "user-native")

        let legacyRefreshOtherURL = directory.appendingPathComponent("legacy-refresh-other.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt",
            "account_id": "ws-legacy-other",
            "chatgpt_user_id": "user-native",
            "access_token": legacySubOnlyAccess,
            "refresh_token": "rt-legacy-other-1"
        ]).write(to: legacyRefreshOtherURL)
        let legacyOtherCred = AccountCredential(
            providerId: "codex",
            authMethod: .authFile,
            credential: legacyRefreshOtherURL.path,
            metadata: ["accountId": "ws-legacy-other", "workspaceUserId": "user-native"]
        )
        let otherSubResp = try JSONSerialization.data(withJSONObject: [
            "access_token": legacySubRefreshedOther,
            "refresh_token": "rt-legacy-other-2"
        ])
        StubURLProtocol.respond(oauth, body: String(decoding: otherSubResp, as: UTF8.self))
        StubURLProtocol.respond("https://chatgpt.com/backend-api/wham/usage", handler: { _ in (401, "{}") })
        do {
            _ = try await provider.fetchUsage(with: legacyOtherCred)
            XCTFail("Expected account_mismatch when legacy sub changes during OAuth refresh")
        } catch let error as ProviderError {
            XCTAssertEqual(error.code, "account_mismatch")
        }

        // 55. Round 24 P2 #3: onlyConsumedChain clears stale id_token/idToken on consumed side only (both layouts)
        let independentId = try jwt([
            "iat": now - 500, "exp": now + 86_400,
            "https://api.openai.com/auth": [
                "chatgpt_account_id": "biz-ws",
                "chatgpt_plan_type": "team",
                "chatgpt_user_id": "member-dual"
            ]
        ])
        let consumedRefreshedTeam = CodexProvider.Credentials(
            authFile: directory.appendingPathComponent("consumed-flat.json").path,
            accessToken: newerPrimaryTeam,
            refreshToken: "rt-rotated",
            idToken: nil,
            accountId: "biz-ws",
            accountEmail: nil,
            jwtPlanType: "team",
            jwtUserId: "member-dual",
            needsRefresh: false,
            isApiKeyMode: false
        )
        let consumedFlatURL = directory.appendingPathComponent("consumed-flat.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt",
            "account_id": "biz-ws",
            "access_token": olderSecondaryPlus,
            "refresh_token": "rt-consumed",
            "id_token": sameWsOldId,
            "idToken": sameWsOldId,
            "tokens": [
                "account_id": "biz-ws",
                "refresh_token": "rt-independent",
                "id_token": independentId
            ]
        ]).write(to: consumedFlatURL)
        let consumedFlatOrig = try provider.loadCredentials(from: consumedFlatURL.path)
        XCTAssertNotNil(provider.persistRefreshedCredentials(
            consumedRefreshedTeam,
            replacing: consumedFlatOrig,
            to: consumedFlatURL.path,
            onlyConsumedChain: true,
            consumedAccessToken: olderSecondaryPlus,
            consumedRefreshToken: "rt-consumed"
        ))
        let consumedFlatAfter = try JSONSerialization.jsonObject(with: Data(contentsOf: consumedFlatURL)) as? [String: Any] ?? [:]
        XCTAssertNil(consumedFlatAfter["id_token"])
        XCTAssertNil(consumedFlatAfter["idToken"])
        XCTAssertEqual(consumedFlatAfter["access_token"] as? String, newerPrimaryTeam)
        XCTAssertEqual(consumedFlatAfter["refresh_token"] as? String, "rt-rotated")
        XCTAssertEqual((consumedFlatAfter["tokens"] as? [String: Any])?["refresh_token"] as? String, "rt-independent")
        XCTAssertEqual((consumedFlatAfter["tokens"] as? [String: Any])?["id_token"] as? String, independentId)
        let consumedFlatReloaded = try provider.loadCredentials(from: consumedFlatURL.path)
        XCTAssertEqual(consumedFlatReloaded.jwtPlanType, "team")
        XCTAssertFalse(consumedFlatReloaded.isFedrampAccount)
        XCTAssertEqual(consumedFlatReloaded.idToken, independentId)
        XCTAssertTrue(consumedFlatReloaded.idTokenWasBorrowed)

        let consumedNestedURL = directory.appendingPathComponent("consumed-nested.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt",
            "account_id": "biz-ws",
            "refresh_token": "rt-independent",
            "id_token": independentId,
            "tokens": [
                "account_id": "biz-ws",
                "access_token": olderSecondaryPlus,
                "refresh_token": "rt-consumed",
                "id_token": sameWsOldId,
                "idToken": sameWsOldId
            ]
        ]).write(to: consumedNestedURL)
        let consumedNestedOrig = try provider.loadCredentials(from: consumedNestedURL.path)
        XCTAssertNotNil(provider.persistRefreshedCredentials(
            consumedRefreshedTeam,
            replacing: consumedNestedOrig,
            to: consumedNestedURL.path,
            onlyConsumedChain: true,
            consumedAccessToken: olderSecondaryPlus,
            consumedRefreshToken: "rt-consumed"
        ))
        let consumedNestedAfter = try JSONSerialization.jsonObject(with: Data(contentsOf: consumedNestedURL)) as? [String: Any] ?? [:]
        let consumedNestedTokens = consumedNestedAfter["tokens"] as? [String: Any] ?? [:]
        XCTAssertNil(consumedNestedTokens["id_token"])
        XCTAssertNil(consumedNestedTokens["idToken"])
        XCTAssertEqual(consumedNestedTokens["access_token"] as? String, newerPrimaryTeam)
        XCTAssertEqual(consumedNestedTokens["refresh_token"] as? String, "rt-rotated")
        XCTAssertEqual(consumedNestedAfter["refresh_token"] as? String, "rt-independent")
        XCTAssertEqual(consumedNestedAfter["id_token"] as? String, independentId)
        let consumedNestedReloaded = try provider.loadCredentials(from: consumedNestedURL.path)
        XCTAssertEqual(consumedNestedReloaded.jwtPlanType, "team")
        XCTAssertFalse(consumedNestedReloaded.isFedrampAccount)
        XCTAssertEqual(consumedNestedReloaded.idToken, independentId)
        XCTAssertTrue(consumedNestedReloaded.idTokenWasBorrowed)

        // 56. Round 25 P1 #1: Identical access_token A1 with distinct refresh_tokens R1/R2 protects independent chain (both directions)
        let sharedAccess = olderSecondaryPlus
        let identicalAccessFlatConsumedURL = directory.appendingPathComponent("identical-access-flat.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt",
            "account_id": "biz-ws",
            "access_token": sharedAccess,
            "refresh_token": "rt-consumed-1",
            "id_token": sameWsOldId,
            "tokens": [
                "account_id": "biz-ws",
                "access_token": sharedAccess,
                "refresh_token": "rt-indep-2",
                "id_token": independentId
            ]
        ]).write(to: identicalAccessFlatConsumedURL)
        let idFlatOrig = try provider.loadCredentials(from: identicalAccessFlatConsumedURL.path)
        XCTAssertNotNil(provider.persistRefreshedCredentials(
            consumedRefreshedTeam,
            replacing: idFlatOrig,
            to: identicalAccessFlatConsumedURL.path,
            onlyConsumedChain: true,
            consumedAccessToken: sharedAccess,
            consumedRefreshToken: "rt-consumed-1"
        ))
        let idFlatAfter = try JSONSerialization.jsonObject(with: Data(contentsOf: identicalAccessFlatConsumedURL)) as? [String: Any] ?? [:]
        let idFlatTokens = idFlatAfter["tokens"] as? [String: Any] ?? [:]
        XCTAssertEqual(idFlatAfter["access_token"] as? String, newerPrimaryTeam)
        XCTAssertEqual(idFlatAfter["refresh_token"] as? String, "rt-rotated")
        XCTAssertNil(idFlatAfter["id_token"])
        XCTAssertEqual(idFlatTokens["access_token"] as? String, sharedAccess)
        XCTAssertEqual(idFlatTokens["refresh_token"] as? String, "rt-indep-2")
        XCTAssertEqual(idFlatTokens["id_token"] as? String, independentId)

        let identicalAccessNestedConsumedURL = directory.appendingPathComponent("identical-access-nested.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt",
            "account_id": "biz-ws",
            "access_token": sharedAccess,
            "refresh_token": "rt-indep-2",
            "id_token": independentId,
            "tokens": [
                "account_id": "biz-ws",
                "access_token": sharedAccess,
                "refresh_token": "rt-consumed-1",
                "id_token": sameWsOldId
            ]
        ]).write(to: identicalAccessNestedConsumedURL)
        let idNestedOrig = try provider.loadCredentials(from: identicalAccessNestedConsumedURL.path)
        XCTAssertNotNil(provider.persistRefreshedCredentials(
            consumedRefreshedTeam,
            replacing: idNestedOrig,
            to: identicalAccessNestedConsumedURL.path,
            onlyConsumedChain: true,
            consumedAccessToken: sharedAccess,
            consumedRefreshToken: "rt-consumed-1"
        ))
        let idNestedAfter = try JSONSerialization.jsonObject(with: Data(contentsOf: identicalAccessNestedConsumedURL)) as? [String: Any] ?? [:]
        let idNestedTokens = idNestedAfter["tokens"] as? [String: Any] ?? [:]
        XCTAssertEqual(idNestedTokens["access_token"] as? String, newerPrimaryTeam)
        XCTAssertEqual(idNestedTokens["refresh_token"] as? String, "rt-rotated")
        XCTAssertNil(idNestedTokens["id_token"])
        XCTAssertEqual(idNestedAfter["access_token"] as? String, sharedAccess)
        XCTAssertEqual(idNestedAfter["refresh_token"] as? String, "rt-indep-2")
        XCTAssertEqual(idNestedAfter["id_token"] as? String, independentId)

        // 57. Round 25 P2 #1: Case-only legacy sub change rejected as account_mismatch
        let legacySubMixedCase = try jwt(["iat": now, "exp": now + 86_400, "sub": "auth0|AbC123"])
        let legacySubLowerCase = try jwt(["iat": now + 120, "exp": now + 172_800, "sub": "auth0|abc123"])
        let legacyCaseURL = directory.appendingPathComponent("legacy-refresh-case.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt",
            "account_id": "ws-legacy-case",
            "chatgpt_user_id": "user-native",
            "access_token": legacySubMixedCase,
            "refresh_token": "rt-legacy-case-1"
        ]).write(to: legacyCaseURL)
        let legacyCaseCred = AccountCredential(
            providerId: "codex",
            authMethod: .authFile,
            credential: legacyCaseURL.path,
            metadata: ["accountId": "ws-legacy-case", "workspaceUserId": "user-native"]
        )
        let lowerSubResp = try JSONSerialization.data(withJSONObject: [
            "access_token": legacySubLowerCase,
            "refresh_token": "rt-legacy-case-2"
        ])
        StubURLProtocol.respond(oauth, body: String(decoding: lowerSubResp, as: UTF8.self))
        StubURLProtocol.respond("https://chatgpt.com/backend-api/wham/usage", handler: { _ in (401, "{}") })
        do {
            _ = try await provider.fetchUsage(with: legacyCaseCred)
            XCTFail("Expected account_mismatch when legacy sub changes only in casing")
        } catch let error as ProviderError {
            XCTAssertEqual(error.code, "account_mismatch")
        }

        // 58. Round 25 P2 #2: Dual-layout nestedOnlyNativeUser with older flat legacy sub access token
        let olderLegacySubAccess = try jwt(["iat": now - 100, "exp": now + 86_400, "sub": "auth0|legacy-123"])
        let dualLegacyJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "access_token": olderLegacySubAccess,
            "tokens": [
                "account_id": "ws-legacy",
                "chatgpt_user_id": "user-native",
                "access_token": legacySubOnlyAccess
            ]
        ]
        let dualLegacyURL = directory.appendingPathComponent("dual-legacy-native-user.json")
        try JSONSerialization.data(withJSONObject: dualLegacyJSON).write(to: dualLegacyURL)
        let dualLegacyCreds = try provider.loadCredentials(from: dualLegacyURL.path)
        let dualLegacyId = CodexAccountIdentity(authJSON: dualLegacyJSON)
        let dualLegacyPrincipal = CodexAccountIdentity.rendererPrincipal(fromAuthJSON: dualLegacyJSON)
        XCTAssertEqual(dualLegacyId.accountId, "ws-legacy")
        XCTAssertEqual(dualLegacyId.userId, "user-native")
        XCTAssertEqual(dualLegacyPrincipal?.userId, "user-native")
        XCTAssertEqual(dualLegacyPrincipal?.accountId, "ws-legacy")
        XCTAssertEqual(dualLegacyCreds.accountId, "ws-legacy")
        XCTAssertEqual(dualLegacyCreds.jwtUserId, "user-native")

        // 59. Round 25 P2 #3: Snapshot reconciliation passes on nestedOnlyNativeUser
        let nestedRec = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: try JSONSerialization.data(withJSONObject: nestedOnlyNativeUserJSON),
            expectedIdentity: CodexAccountIdentity(accountId: "ws-legacy", userId: "user-native"),
            candidatePaths: []
        )
        XCTAssertTrue(nestedRec.isValidBaseline)

        // 60. Round 25 P2 #4: consumedFileChangeStatus uses native identity key for .pendingVerifiedRecovery
        let freshLegacyURL = directory.appendingPathComponent("guard-native-legacy.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt",
            "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "tokens": [
                "account_id": "ws-legacy",
                "chatgpt_user_id": "user-native",
                "access_token": legacySubRefreshedSame,
                "refresh_token": "rt-guard-native-new"
            ]
        ]).write(to: freshLegacyURL)
        var capEntry = CodexRefreshGuardStore.Entry()
        capEntry.capacityExceeded = true
        var guardDoc = CodexRefreshGuardStore.Document()
        let nativeGuardKey = try XCTUnwrap(CodexAccountIdentity(accountId: "ws-legacy", userId: "user-native").nativeKey)
        guardDoc.entriesByIdentity[nativeGuardKey] = capEntry
        let guardStatus = CodexRefreshGuardStore.consumedFileChangeStatus(
            path: freshLegacyURL.path,
            expectedFingerprint: "v2:old-fp",
            burnedEntry: capEntry,
            guardDocument: guardDoc
        )
        XCTAssertEqual(guardStatus, .pendingVerifiedRecovery)

        // 61. Round 25 P2 #5: Nested tokens.expired updated on rotation without mutating independent flat expired
        let nestedExpiredFullURL = directory.appendingPathComponent("nested-expired-full.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt",
            "tokens": [
                "account_id": "biz-ws",
                "access_token": olderSecondaryPlus,
                "refresh_token": "rt-exp-1",
                "expired": "2020-01-01T00:00:00Z"
            ]
        ]).write(to: nestedExpiredFullURL)
        let nestedExpFullOrig = try provider.loadCredentials(from: nestedExpiredFullURL.path)
        XCTAssertTrue(nestedExpFullOrig.needsRefresh)
        XCTAssertNotNil(provider.persistRefreshedCredentials(
            consumedRefreshedTeam,
            replacing: nestedExpFullOrig,
            to: nestedExpiredFullURL.path
        ))
        let nestedExpFullReloaded = try provider.loadCredentials(from: nestedExpiredFullURL.path)
        let nestedExpFullAfter = try JSONSerialization.jsonObject(with: Data(contentsOf: nestedExpiredFullURL)) as? [String: Any] ?? [:]
        XCTAssertFalse(nestedExpFullReloaded.needsRefresh)
        XCTAssertNotEqual((nestedExpFullAfter["tokens"] as? [String: Any])?["expired"] as? String, "2020-01-01T00:00:00Z")

        let nestedExpiredConsumedURL = directory.appendingPathComponent("nested-expired-consumed.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt",
            "account_id": "biz-ws",
            "access_token": sharedAccess,
            "refresh_token": "rt-indep-exp",
            "expired": "2021-01-01T00:00:00Z",
            "tokens": [
                "account_id": "biz-ws",
                "access_token": sharedAccess,
                "refresh_token": "rt-consumed-exp",
                "expired": "2020-01-01T00:00:00Z"
            ]
        ]).write(to: nestedExpiredConsumedURL)
        let nestedExpConsumedOrig = try provider.loadCredentials(from: nestedExpiredConsumedURL.path)
        XCTAssertNotNil(provider.persistRefreshedCredentials(
            consumedRefreshedTeam,
            replacing: nestedExpConsumedOrig,
            to: nestedExpiredConsumedURL.path,
            onlyConsumedChain: true,
            consumedAccessToken: sharedAccess,
            consumedRefreshToken: "rt-consumed-exp"
        ))
        let nestedExpConsumedAfter = try JSONSerialization.jsonObject(with: Data(contentsOf: nestedExpiredConsumedURL)) as? [String: Any] ?? [:]
        XCTAssertEqual(nestedExpConsumedAfter["expired"] as? String, "2021-01-01T00:00:00Z")
        XCTAssertNotEqual((nestedExpConsumedAfter["tokens"] as? [String: Any])?["expired"] as? String, "2020-01-01T00:00:00Z")
        let nestedExpConsumedReloaded = try provider.loadCredentials(from: nestedExpiredConsumedURL.path)
        XCTAssertFalse(nestedExpConsumedReloaded.needsRefresh)

        // 62. Round 26 P1 #1: Stale alternate must not overwrite newer primary A3/R3 when A2/R2 is adopted
        let a1 = try jwt(["jti": "sync-a1", "iat": now - 100, "exp": now + 86_400, "https://api.openai.com/auth": ["chatgpt_account_id": "biz-ws", "chatgpt_plan_type": "team", "chatgpt_user_id": "member-sync"]])
        let a2 = try jwt(["jti": "sync-a2", "iat": now + 200, "exp": now + 172_800, "https://api.openai.com/auth": ["chatgpt_account_id": "biz-ws", "chatgpt_plan_type": "team", "chatgpt_user_id": "member-sync"]])
        let a3 = try jwt(["jti": "sync-a3", "iat": now + 300, "exp": now + 172_800, "https://api.openai.com/auth": ["chatgpt_account_id": "biz-ws", "chatgpt_plan_type": "team", "chatgpt_user_id": "member-sync"]])
        let syncOwnURL = directory.appendingPathComponent("sync-own-a2.json")
        let syncSourceURL = directory.appendingPathComponent("sync-src-a3.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "tokens": ["account_id": "biz-ws", "access_token": a2, "refresh_token": "r2"]
        ]).write(to: syncOwnURL)
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "access_token": a1, "refresh_token": "r1"
        ]).write(to: syncSourceURL)
        StubURLProtocol.respond("https://chatgpt.com/backend-api/wham/usage", handler: { req in
            if req.headers["Authorization"] == "Bearer \(a2)" {
                if let advanced = try? JSONSerialization.data(withJSONObject: [
                    "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
                    "access_token": a3, "refresh_token": "r3",
                    "tokens": ["account_id": "biz-ws", "access_token": a1, "refresh_token": "r1"]
                ]) {
                    try? advanced.write(to: syncSourceURL)
                }
                return (200, #"{"plan_type":"team"}"#)
            }
            return (401, "{}")
        })
        let syncCred = AccountCredential(
            providerId: "codex", authMethod: .authFile, credential: syncOwnURL.path,
            metadata: ["accountId": "biz-ws", "workspaceUserId": "member-sync", "sourcePath": syncSourceURL.path]
        )
        _ = try await provider.fetchUsage(with: syncCred)
        let syncSrcAfter = try JSONSerialization.jsonObject(with: Data(contentsOf: syncSourceURL)) as? [String: Any] ?? [:]
        XCTAssertEqual(syncSrcAfter["access_token"] as? String, a3)
        XCTAssertEqual(syncSrcAfter["refresh_token"] as? String, "r3")

        // 63. Round 26 P1 #2: Case-only differing legacy sub rejected in cross-file reconciliation
        let caseManagedData = try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "tokens": ["account_id": "ws-case", "access_token": legacySubMixedCase, "refresh_token": "rt-case-m"]
        ])
        let caseLiveURL = directory.appendingPathComponent("case-live.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "tokens": ["account_id": "ws-case", "access_token": legacySubLowerCase, "refresh_token": "rt-case-l"]
        ]).write(to: caseLiveURL)
        let caseRec = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: caseManagedData,
            expectedIdentity: CodexAccountIdentity(accountId: "ws-case", userId: "auth0|AbC123"),
            candidatePaths: [caseLiveURL.path]
        )
        XCTAssertTrue(caseRec.isValidBaseline)
        XCTAssertFalse(caseRec.adoptedLiveCandidate)

        // 64. Round 26 P2 #1: dualLegacyJSON with matching root chatgpt_user_id resolves native user everywhere
        let dualLegacyRootMatchJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "chatgpt_user_id": "user-native",
            "access_token": olderLegacySubAccess,
            "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "tokens": [
                "account_id": "ws-legacy",
                "chatgpt_user_id": "user-native",
                "access_token": legacySubRefreshedSame,
                "refresh_token": "rt-dual-root-match"
            ]
        ]
        let dualLegacyRootMatchURL = directory.appendingPathComponent("dual-legacy-root-match.json")
        try JSONSerialization.data(withJSONObject: dualLegacyRootMatchJSON).write(to: dualLegacyRootMatchURL)
        let dualRootMatchCreds = try provider.loadCredentials(from: dualLegacyRootMatchURL.path)
        let dualRootMatchId = CodexAccountIdentity(authJSON: dualLegacyRootMatchJSON)
        let dualRootMatchPrincipal = CodexAccountIdentity.rendererPrincipal(fromAuthJSON: dualLegacyRootMatchJSON)
        XCTAssertEqual(dualRootMatchId.accountId, "ws-legacy")
        XCTAssertEqual(dualRootMatchId.userId, "user-native")
        XCTAssertEqual(dualRootMatchPrincipal?.userId, "user-native")
        XCTAssertEqual(dualRootMatchPrincipal?.accountId, "ws-legacy")
        XCTAssertEqual(dualRootMatchCreds.accountId, "ws-legacy")
        XCTAssertEqual(dualRootMatchCreds.jwtUserId, "user-native")
        XCTAssertEqual(
            CodexRefreshGuardStore.consumedFileChangeStatus(
                path: dualLegacyRootMatchURL.path,
                expectedFingerprint: "v2:old-fp",
                burnedEntry: capEntry,
                guardDocument: guardDoc
            ),
            .pendingVerifiedRecovery
        )

        // 65. Round 26 P2 #2: reconcileSameIdentityAuthData passes on flat nativeRootVsLegacySub
        let flatLegacyRec = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: try JSONSerialization.data(withJSONObject: nativeRootVsLegacySubJSON),
            expectedIdentity: CodexAccountIdentity(accountId: "ws-legacy", userId: "user-native"),
            candidatePaths: []
        )
        XCTAssertTrue(flatLegacyRec.isValidBaseline)
        XCTAssertEqual(flatLegacyRec.identity.userId, "user-native")

        // 66. Round 26 P2 #3: buildHealedManagedData updates nested tokens.expired; no-exp nested rotation skips flat root expired
        let healManagedURL = directory.appendingPathComponent("heal-nested-exp.json")
        let healLiveURL = directory.appendingPathComponent("heal-live.json")
        let healManagedData = try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": "2020-01-01T00:00:00Z",
            "tokens": ["account_id": "biz-ws", "access_token": olderSecondaryPlus, "refresh_token": "rt-h1", "expired": "2020-01-01T00:00:00Z"]
        ])
        try healManagedData.write(to: healManagedURL)
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "tokens": ["account_id": "biz-ws", "access_token": newerPrimaryTeam, "refresh_token": "rt-h2"]
        ]).write(to: healLiveURL)
        let healRec = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: healManagedData,
            expectedIdentity: CodexAccountIdentity(accountId: "biz-ws", userId: "member-dual"),
            candidatePaths: [healLiveURL.path]
        )
        XCTAssertTrue(healRec.adoptedLiveCandidate)
        let healedData = try XCTUnwrap(healRec.healedManagedData)
        let healedJSON = try JSONSerialization.jsonObject(with: healedData) as? [String: Any] ?? [:]
        XCTAssertNotEqual((healedJSON["tokens"] as? [String: Any])?["expired"] as? String, "2020-01-01T00:00:00Z")
        try healedData.write(to: healManagedURL)
        let healedReloaded = try provider.loadCredentials(from: healManagedURL.path)
        XCTAssertFalse(healedReloaded.needsRefresh)

        let noExpAccess = try jwt(["iat": now + 200, "https://api.openai.com/auth": ["chatgpt_account_id": "biz-ws", "chatgpt_plan_type": "team", "chatgpt_user_id": "member-dual"]])
        let noExpConsumedCreds = CodexProvider.Credentials(
            authFile: directory.appendingPathComponent("no-exp-consumed.json").path,
            accessToken: noExpAccess, refreshToken: "rt-noexp-new", idToken: nil,
            accountId: "biz-ws", accountEmail: nil, jwtPlanType: "team", jwtUserId: "member-dual",
            needsRefresh: false, isApiKeyMode: false
        )
        let noExpConsumedURL = directory.appendingPathComponent("no-exp-consumed.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "account_id": "biz-ws",
            "access_token": sharedAccess, "refresh_token": "rt-indep-noexp", "expired": "2021-01-01T00:00:00Z",
            "tokens": ["account_id": "biz-ws", "access_token": sharedAccess, "refresh_token": "rt-consumed-noexp", "expired": "2020-01-01T00:00:00Z"]
        ]).write(to: noExpConsumedURL)
        let noExpOrig = try provider.loadCredentials(from: noExpConsumedURL.path)
        XCTAssertNotNil(provider.persistRefreshedCredentials(
            noExpConsumedCreds, replacing: noExpOrig, to: noExpConsumedURL.path,
            onlyConsumedChain: true, consumedAccessToken: sharedAccess, consumedRefreshToken: "rt-consumed-noexp"
        ))
        let noExpAfter = try JSONSerialization.jsonObject(with: Data(contentsOf: noExpConsumedURL)) as? [String: Any] ?? [:]
        XCTAssertNil((noExpAfter["tokens"] as? [String: Any])?["expired"])
        XCTAssertEqual(noExpAfter["expired"] as? String, "2021-01-01T00:00:00Z")
        let noExpReloaded = try provider.loadCredentials(from: noExpConsumedURL.path)
        XCTAssertFalse(noExpReloaded.needsRefresh)

        // 67. Round 27 P1 #1: Identical access_token A2/R3 + stale alternate A1/R1 survives validation of A2/R2
        let peerSyncOwnURL = directory.appendingPathComponent("peer-sync-own-a2r2.json")
        let peerSyncSrcURL = directory.appendingPathComponent("peer-sync-src-a2r3.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "tokens": ["account_id": "biz-ws", "access_token": a2, "refresh_token": "r2"]
        ]).write(to: peerSyncOwnURL)
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "access_token": a1, "refresh_token": "r1"
        ]).write(to: peerSyncSrcURL)
        StubURLProtocol.respond("https://chatgpt.com/backend-api/wham/usage", handler: { req in
            if req.headers["Authorization"] == "Bearer \(a2)" {
                if let advanced = try? JSONSerialization.data(withJSONObject: [
                    "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
                    "access_token": a2, "refresh_token": "r3",
                    "tokens": ["account_id": "biz-ws", "access_token": a1, "refresh_token": "r1"]
                ]) {
                    try? advanced.write(to: peerSyncSrcURL)
                }
                return (200, #"{"plan_type":"team"}"#)
            }
            return (401, "{}")
        })
        let peerSyncCred = AccountCredential(
            providerId: "codex", authMethod: .authFile, credential: peerSyncOwnURL.path,
            metadata: ["accountId": "biz-ws", "workspaceUserId": "member-sync", "sourcePath": peerSyncSrcURL.path]
        )
        _ = try await provider.fetchUsage(with: peerSyncCred)
        let peerSrcAfter = try JSONSerialization.jsonObject(with: Data(contentsOf: peerSyncSrcURL)) as? [String: Any] ?? [:]
        XCTAssertEqual(peerSrcAfter["refresh_token"] as? String, "r3")

        // 68. Round 27 P1 #2 + Round 28 P3 #1: Case-only legacy sub rejected in 401 source recovery (strict header & error checks) AND internal access/id pair
        let caseOwnURL = directory.appendingPathComponent("case-401-own.json")
        let caseSrcURL = directory.appendingPathComponent("case-401-src.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "tokens": ["account_id": "ws-case-rec", "access_token": legacySubMixedCase]
        ]).write(to: caseOwnURL)
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "tokens": ["account_id": "ws-case-rec", "access_token": legacySubLowerCase]
        ]).write(to: caseSrcURL)
        let authLock = NSLock()
        var caseAuthHeaders: [String] = []
        StubURLProtocol.respond("https://chatgpt.com/backend-api/wham/usage", handler: { req in
            let auth = req.headers["Authorization"] ?? ""
            authLock.withLock { caseAuthHeaders.append(auth) }
            return auth == "Bearer \(legacySubLowerCase)" ? (200, #"{"plan_type":"team"}"#) : (401, "{}")
        })
        let caseRecCred = AccountCredential(
            providerId: "codex", authMethod: .authFile, credential: caseOwnURL.path,
            metadata: ["accountId": "ws-case-rec", "workspaceUserId": "auth0|AbC123", "sourcePath": caseSrcURL.path]
        )
        do {
            _ = try await provider.fetchUsage(with: caseRecCred)
            XCTFail("Expected workspace_mismatch when 401 source recovery rejects case-only differing legacy sub")
        } catch let error as ProviderError {
            XCTAssertEqual(error.code, "workspace_mismatch")
        }
        XCTAssertTrue(caseAuthHeaders.contains("Bearer \(legacySubMixedCase)"))
        XCTAssertFalse(caseAuthHeaders.contains("Bearer \(legacySubLowerCase)"))
        let caseOwnReloaded = try provider.loadCredentials(from: caseOwnURL.path)
        XCTAssertEqual(caseOwnReloaded.accessToken, legacySubMixedCase)

        let casePairIdToken = try jwt(["iat": now, "exp": now + 86_400, "sub": "auth0|abc123"])
        let casePairJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "tokens": ["account_id": "ws-case-pair", "access_token": legacySubMixedCase, "id_token": casePairIdToken]
        ]
        let casePairURL = directory.appendingPathComponent("case-pair.json")
        try JSONSerialization.data(withJSONObject: casePairJSON).write(to: casePairURL)
        let casePairIdentity = CodexAccountIdentity(authJSON: casePairJSON)
        XCTAssertNil(casePairIdentity.accountId)
        XCTAssertNil(casePairIdentity.userId)
        XCTAssertTrue(CodexCredentialPolicy.resolveEffectiveAuthSelection(from: casePairJSON)?.idConflictsWithAccess == true)
        let casePairCreds = try provider.loadCredentials(from: casePairURL.path)
        XCTAssertTrue(casePairCreds.hasInternalIdentityConflict)

        // 69. Round 27 P2 #1: Root chatgpt_user_id + nested tokens legacy-sub passes reconciliation and propagates user id
        let rootNativeNestedTokensJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "chatgpt_user_id": "user-native",
            "tokens": ["account_id": "ws-legacy", "access_token": legacySubOnlyAccess]
        ]
        let rootNativeNestedRec = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: try JSONSerialization.data(withJSONObject: rootNativeNestedTokensJSON),
            expectedIdentity: CodexAccountIdentity(accountId: "ws-legacy", userId: "user-native"),
            candidatePaths: []
        )
        XCTAssertTrue(rootNativeNestedRec.isValidBaseline)
        XCTAssertEqual(rootNativeNestedRec.identity.userId, "user-native")
        XCTAssertEqual((rootNativeNestedRec.nativeJSON["tokens"] as? [String: Any])?["chatgpt_user_id"] as? String, "user-native")

        // 70. Round 27 P2 #2: Reconciliation adopting no-exp consumed nested rotation does not inherit flat root expired
        let noExpHealManagedData = try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": "2020-01-01T00:00:00Z",
            "tokens": ["account_id": "biz-ws", "access_token": olderSecondaryPlus, "refresh_token": "rt-h-noexp", "expired": "2020-01-01T00:00:00Z"]
        ])
        let noExpHealRec = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: noExpHealManagedData,
            expectedIdentity: CodexAccountIdentity(accountId: "biz-ws", userId: "member-dual"),
            candidatePaths: [noExpConsumedURL.path]
        )
        XCTAssertTrue(noExpHealRec.adoptedLiveCandidate)
        let noExpHealedData = try XCTUnwrap(noExpHealRec.healedManagedData)
        let noExpHealedJSON = try JSONSerialization.jsonObject(with: noExpHealedData) as? [String: Any] ?? [:]
        XCTAssertNil((noExpHealedJSON["tokens"] as? [String: Any])?["expired"])
        let noExpHealedURL = directory.appendingPathComponent("no-exp-healed.json")
        try noExpHealedData.write(to: noExpHealedURL)
        let noExpHealedReloaded = try provider.loadCredentials(from: noExpHealedURL.path)
        XCTAssertFalse(noExpHealedReloaded.needsRefresh)

        // 71. Round 28 P1 #1: 401 recovery does NOT overwrite managed file that advanced to A3/R3 before recovery snapshot
        let recOwnURL = directory.appendingPathComponent("rec-401-own-a1.json")
        let recSrcURL = directory.appendingPathComponent("rec-401-src-a2.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "tokens": ["account_id": "biz-ws", "access_token": a1]
        ]).write(to: recOwnURL)
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "tokens": ["account_id": "biz-ws", "access_token": a2, "refresh_token": "r2"]
        ]).write(to: recSrcURL)
        StubURLProtocol.respond("https://chatgpt.com/backend-api/wham/usage", handler: { req in
            if req.headers["Authorization"] == "Bearer \(a1)" {
                if let advanced = try? JSONSerialization.data(withJSONObject: [
                    "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
                    "tokens": ["account_id": "biz-ws", "access_token": a3, "refresh_token": "r3"]
                ]) {
                    try? advanced.write(to: recOwnURL)
                }
                return (401, "{}")
            }
            if req.headers["Authorization"] == "Bearer \(a2)" {
                return (200, #"{"plan_type":"team"}"#)
            }
            return (401, "{}")
        })
        let rec401Cred = AccountCredential(
            providerId: "codex", authMethod: .authFile, credential: recOwnURL.path,
            metadata: ["accountId": "biz-ws", "workspaceUserId": "member-sync", "sourcePath": recSrcURL.path]
        )
        _ = try await provider.fetchUsage(with: rec401Cred)
        let recOwnAfter = try JSONSerialization.jsonObject(with: Data(contentsOf: recOwnURL)) as? [String: Any] ?? [:]
        let recOwnTokens = recOwnAfter["tokens"] as? [String: Any] ?? [:]
        XCTAssertEqual(recOwnTokens["access_token"] as? String, a3)
        XCTAssertEqual(recOwnTokens["refresh_token"] as? String, "r3")

        // 72. Round 28 P1 #2 + Round 29 P2 #3: Direct persistRefreshedCredentials(guardFresherDisk: true) on reversed dual-layout destination + writable stale positive control
        let revSyncSrcURL = directory.appendingPathComponent("rev-sync-src-rev.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "access_token": a1, "refresh_token": "r1"
        ]).write(to: revSyncSrcURL)
        let revStaleOrig = try provider.loadCredentials(from: revSyncSrcURL.path)
        let revAdvancedBytes = try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "access_token": a2, "refresh_token": "r2",
            "tokens": ["account_id": "biz-ws", "access_token": a2, "refresh_token": "r3"]
        ])
        try revAdvancedBytes.write(to: revSyncSrcURL)
        let a2r2Creds = CodexProvider.Credentials(
            authFile: revSyncSrcURL.path, accessToken: a2, refreshToken: "r2", idToken: nil,
            accountId: "biz-ws", accountEmail: nil, jwtPlanType: "team", jwtUserId: "member-sync",
            needsRefresh: false, isApiKeyMode: false
        )
        XCTAssertNil(provider.persistRefreshedCredentials(
            a2r2Creds, replacing: revStaleOrig, to: revSyncSrcURL.path, guardFresherDisk: true
        ))
        XCTAssertEqual(try Data(contentsOf: revSyncSrcURL), revAdvancedBytes)

        let writableStaleDstURL = directory.appendingPathComponent("writable-stale-dst.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "tokens": ["account_id": "biz-ws", "access_token": a1, "refresh_token": "r1"]
        ]).write(to: writableStaleDstURL)
        let writableStaleOrig = try provider.loadCredentials(from: writableStaleDstURL.path)
        XCTAssertNotNil(provider.persistRefreshedCredentials(
            a2r2Creds, replacing: writableStaleOrig, to: writableStaleDstURL.path, guardFresherDisk: true
        ))
        let writableAfter = try provider.loadCredentials(from: writableStaleDstURL.path)
        XCTAssertEqual(writableAfter.accessToken, a2)
        XCTAssertEqual(writableAfter.refreshToken, "r2")

        // 73. Round 28 P2 #1: Guarded reload rejects case-only legacy sub change even with expectedIdentity
        let reloadCaseURL = directory.appendingPathComponent("reload-case-swap.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "tokens": ["account_id": "ws-case-reload", "access_token": legacySubMixedCase, "refresh_token": "rt-case-reload-1"]
        ]).write(to: reloadCaseURL)
        let reloadCaseOrig = try provider.loadCredentials(from: reloadCaseURL.path)
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "tokens": ["account_id": "ws-case-reload", "access_token": legacySubLowerCase, "refresh_token": "rt-case-reload-2"]
        ]).write(to: reloadCaseURL)
        let reloadCaseCred = AccountCredential(
            providerId: "codex", authMethod: .authFile, credential: reloadCaseURL.path,
            metadata: ["accountId": "ws-case-reload", "workspaceUserId": "auth0|AbC123"]
        )
        do {
            _ = try provider.reloadGuardedCredentials(
                fallback: reloadCaseOrig,
                credentialPath: reloadCaseURL.path,
                expectedIdentity: CodexAccountIdentity(credential: reloadCaseCred)
            )
            XCTFail("Expected account_mismatch when legacy sub changes casing during guarded reload")
        } catch let error as ProviderError {
            XCTAssertEqual(error.code, "account_mismatch")
        }

        // 74. Round 28 P2 #2: buildHealedManagedData propagates validated explicit native user into managed copy
        let jwtNativeOlder = try jwt([
            "iat": now - 100, "exp": now + 86_400,
            "https://api.openai.com/auth": ["chatgpt_account_id": "ws-legacy", "chatgpt_user_id": "user-native"]
        ])
        let healNativeManagedData = try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": "2020-01-01T00:00:00Z",
            "tokens": ["account_id": "ws-legacy", "access_token": jwtNativeOlder, "refresh_token": "rt-nat-old"]
        ])
        let healNativeLiveURL = directory.appendingPathComponent("heal-native-live.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "account_id": "ws-legacy", "chatgpt_user_id": "user-native",
            "access_token": legacySubRefreshedSame, "refresh_token": "rt-nat-new"
        ]).write(to: healNativeLiveURL)
        let healNativeRec = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: healNativeManagedData,
            expectedIdentity: CodexAccountIdentity(accountId: "ws-legacy", userId: "user-native"),
            candidatePaths: [healNativeLiveURL.path]
        )
        XCTAssertTrue(healNativeRec.adoptedLiveCandidate)
        let healNativeData = try XCTUnwrap(healNativeRec.healedManagedData)
        let healNativeJSON = try JSONSerialization.jsonObject(with: healNativeData) as? [String: Any] ?? [:]
        XCTAssertEqual((healNativeJSON["tokens"] as? [String: Any])?["chatgpt_user_id"] as? String, "user-native")
        XCTAssertEqual(CodexAccountIdentity(authJSON: healNativeJSON).userId, "user-native")

        // 75. Round 29 P1 #1: Same-access A2/R2 -> A2/R3 rotation during 401 recovery never restores retired R2
        let sameAccRecOwnURL = directory.appendingPathComponent("same-acc-rec-own.json")
        let sameAccRecSrcURL = directory.appendingPathComponent("same-acc-rec-src.json")
        let sameAccA1 = try jwt(["jti": "same-rec-a1", "iat": now - 200, "exp": now + 86_400, "https://api.openai.com/auth": ["chatgpt_account_id": "ws-same-rec", "chatgpt_plan_type": "team", "chatgpt_user_id": "member-same-rec"]])
        let sameAccA2 = try jwt(["jti": "same-rec-a2", "iat": now + 100, "exp": now + 172_800, "https://api.openai.com/auth": ["chatgpt_account_id": "ws-same-rec", "chatgpt_plan_type": "team", "chatgpt_user_id": "member-same-rec"]])
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "tokens": ["account_id": "ws-same-rec", "access_token": sameAccA1]
        ]).write(to: sameAccRecOwnURL)
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": "2020-01-01T00:00:00Z",
            "tokens": ["account_id": "ws-same-rec", "access_token": sameAccA2, "refresh_token": "r2-retired"]
        ]).write(to: sameAccRecSrcURL)
        let sameAccOAuthResp = try JSONSerialization.data(withJSONObject: ["access_token": sameAccA2, "refresh_token": "r3-rotated"])
        StubURLProtocol.respond(oauth, body: String(decoding: sameAccOAuthResp, as: UTF8.self))
        StubURLProtocol.respond("https://chatgpt.com/backend-api/wham/usage", handler: { req in
            req.headers["Authorization"] == "Bearer \(sameAccA2)" ? (200, #"{"plan_type":"team"}"#) : (401, "{}")
        })
        let sameAccRecCred = AccountCredential(
            providerId: "codex", authMethod: .authFile, credential: sameAccRecOwnURL.path,
            metadata: ["accountId": "ws-same-rec", "workspaceUserId": "member-same-rec", "sourcePath": sameAccRecSrcURL.path]
        )
        _ = try await provider.fetchUsage(with: sameAccRecCred)
        let sameAccOwnReloaded = try provider.loadCredentials(from: sameAccRecOwnURL.path)
        let sameAccSrcReloaded = try provider.loadCredentials(from: sameAccRecSrcURL.path)
        XCTAssertEqual(sameAccOwnReloaded.accessToken, sameAccA2)
        XCTAssertEqual(sameAccOwnReloaded.refreshToken, "r3-rotated")
        XCTAssertEqual(sameAccSrcReloaded.accessToken, sameAccA2)
        XCTAssertEqual(sameAccSrcReloaded.refreshToken, "r3-rotated")

        // 76. Round 29 P2 #1: persistRefreshedCredentials propagates explicit native user into JWT-native managed destination
        let syncNativeDestURL = directory.appendingPathComponent("sync-native-dest.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": "2020-01-01T00:00:00Z",
            "tokens": ["account_id": "ws-legacy", "access_token": jwtNativeOlder, "refresh_token": "rt-dest-old"]
        ]).write(to: syncNativeDestURL)
        let syncNativeDestOrig = try provider.loadCredentials(from: syncNativeDestURL.path)
        let syncNativeSrcCreds = CodexProvider.Credentials(
            authFile: healNativeLiveURL.path, accessToken: legacySubRefreshedSame, refreshToken: "rt-src-new", idToken: nil,
            accountId: "ws-legacy", accountEmail: nil, jwtPlanType: "team", jwtUserId: "user-native",
            needsRefresh: false, isApiKeyMode: false
        )
        XCTAssertNotNil(provider.persistRefreshedCredentials(syncNativeSrcCreds, replacing: syncNativeDestOrig, to: syncNativeDestURL.path))
        let syncNativeDestReloaded = try provider.loadCredentials(from: syncNativeDestURL.path)
        let syncNativeDestJSON = try JSONSerialization.jsonObject(with: Data(contentsOf: syncNativeDestURL)) as? [String: Any] ?? [:]
        XCTAssertEqual(syncNativeDestReloaded.accessToken, legacySubRefreshedSame)
        XCTAssertEqual(syncNativeDestReloaded.refreshToken, "rt-src-new")
        XCTAssertEqual(syncNativeDestReloaded.accountId, "ws-legacy")
        XCTAssertEqual(syncNativeDestReloaded.jwtUserId, "user-native")
        XCTAssertEqual(CodexAccountIdentity(authJSON: syncNativeDestJSON).userId, "user-native")

        // 77. Round 29 P2 #2: Flat managed healing materializes account_id when replacing JWT-only workspace with legacy-sub candidate
        let flatJwtOnlyData = try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": "2020-01-01T00:00:00Z",
            "access_token": jwtNativeOlder, "refresh_token": "rt-flat-old"
        ])
        let flatHealRec = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: flatJwtOnlyData,
            expectedIdentity: CodexAccountIdentity(accountId: "ws-legacy", userId: "user-native"),
            candidatePaths: [healNativeLiveURL.path]
        )
        XCTAssertTrue(flatHealRec.adoptedLiveCandidate)
        let flatHealData = try XCTUnwrap(flatHealRec.healedManagedData)
        let flatHealJSON = try JSONSerialization.jsonObject(with: flatHealData) as? [String: Any] ?? [:]
        XCTAssertEqual(flatHealJSON["account_id"] as? String, "ws-legacy")
        XCTAssertEqual(flatHealJSON["chatgpt_user_id"] as? String, "user-native")
        XCTAssertEqual(CodexAccountIdentity(authJSON: flatHealJSON), CodexAccountIdentity(accountId: "ws-legacy", userId: "user-native"))

        // 78. Round 30 P1 #1: Source rotates A2/R2 -> A2/R3 during recovery usage read; managed file must NOT receive retired R2
        let srcRotA1 = try jwt(["jti": "src-rot-a1", "iat": now - 200, "exp": now + 86_400, "https://api.openai.com/auth": ["chatgpt_account_id": "ws-src-rot", "chatgpt_plan_type": "team", "chatgpt_user_id": "member-src-rot"]])
        let srcRotA2 = try jwt(["jti": "src-rot-a2", "iat": now + 100, "exp": now + 172_800, "https://api.openai.com/auth": ["chatgpt_account_id": "ws-src-rot", "chatgpt_plan_type": "team", "chatgpt_user_id": "member-src-rot"]])
        let srcRotOwnURL = directory.appendingPathComponent("src-rot-own.json")
        let srcRotSrcURL = directory.appendingPathComponent("src-rot-src.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "tokens": ["account_id": "ws-src-rot", "access_token": srcRotA1]
        ]).write(to: srcRotOwnURL)
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "tokens": ["account_id": "ws-src-rot", "access_token": srcRotA2, "refresh_token": "r2-src-old"]
        ]).write(to: srcRotSrcURL)
        StubURLProtocol.respond("https://chatgpt.com/backend-api/wham/usage", handler: { req in
            if req.headers["Authorization"] == "Bearer \(srcRotA2)" {
                if let rotated = try? JSONSerialization.data(withJSONObject: [
                    "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
                    "tokens": ["account_id": "ws-src-rot", "access_token": srcRotA2, "refresh_token": "r3-src-new"]
                ]) {
                    try? rotated.write(to: srcRotSrcURL)
                }
                return (200, #"{"plan_type":"team"}"#)
            }
            return (401, "{}")
        })
        let srcRotCred = AccountCredential(
            providerId: "codex", authMethod: .authFile, credential: srcRotOwnURL.path,
            metadata: ["accountId": "ws-src-rot", "workspaceUserId": "member-src-rot", "sourcePath": srcRotSrcURL.path]
        )
        _ = try await provider.fetchUsage(with: srcRotCred)
        XCTAssertEqual(try provider.loadCredentials(from: srcRotSrcURL.path).refreshToken, "r3-src-new")
        let srcRotOwnAfter = try provider.loadCredentials(from: srcRotOwnURL.path)
        XCTAssertNotEqual(srcRotOwnAfter.refreshToken, "r2-src-old")
        XCTAssertEqual(srcRotOwnAfter.accessToken, srcRotA1)

        // 79. Round 30 P1 #2: Same-access rotation A2/R2 -> A2/R3 preserves unrelated peer A2/R4 + stale alternate A1/R1
        let peerRotOwnURL = directory.appendingPathComponent("peer-rot-own.json")
        let peerRotSrcURL = directory.appendingPathComponent("peer-rot-src.json")
        let peerA1 = try jwt(["jti": "peer-rot-a1", "iat": now - 200, "exp": now + 86_400, "https://api.openai.com/auth": ["chatgpt_account_id": "ws-peer-rot", "chatgpt_plan_type": "team", "chatgpt_user_id": "member-peer-rot"]])
        let peerA2 = try jwt(["jti": "peer-rot-a2", "iat": now + 100, "exp": now + 172_800, "https://api.openai.com/auth": ["chatgpt_account_id": "ws-peer-rot", "chatgpt_plan_type": "team", "chatgpt_user_id": "member-peer-rot"]])
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": "2020-01-01T00:00:00Z",
            "tokens": ["account_id": "ws-peer-rot", "access_token": peerA2, "refresh_token": "r2-peer"]
        ]).write(to: peerRotOwnURL)
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "access_token": peerA2, "refresh_token": "r4-peer",
            "tokens": ["account_id": "ws-peer-rot", "access_token": peerA1, "refresh_token": "r1-peer"]
        ]).write(to: peerRotSrcURL)
        let peerOAuthResp = try JSONSerialization.data(withJSONObject: ["access_token": peerA2, "refresh_token": "r3-peer"])
        let peerOAuthCountLock = NSLock()
        var peerOAuthCount = 0
        StubURLProtocol.respond(oauth, handler: { _ in
            peerOAuthCountLock.withLock { peerOAuthCount += 1 }
            return (200, String(decoding: peerOAuthResp, as: UTF8.self))
        })
        StubURLProtocol.respond("https://chatgpt.com/backend-api/wham/usage", handler: { req in
            req.headers["Authorization"] == "Bearer \(peerA2)" ? (200, #"{"plan_type":"team"}"#) : (401, "{}")
        })
        let peerRotCred = AccountCredential(
            providerId: "codex", authMethod: .authFile, credential: peerRotOwnURL.path,
            metadata: ["accountId": "ws-peer-rot", "workspaceUserId": "member-peer-rot", "sourcePath": peerRotSrcURL.path]
        )
        _ = try await provider.fetchUsage(with: peerRotCred)
        XCTAssertEqual(peerOAuthCountLock.withLock { peerOAuthCount }, 1)
        XCTAssertEqual(try provider.loadCredentials(from: peerRotOwnURL.path).refreshToken, "r3-peer")
        let peerRotSrcAfter = try JSONSerialization.jsonObject(with: Data(contentsOf: peerRotSrcURL)) as? [String: Any] ?? [:]
        XCTAssertEqual(peerRotSrcAfter["refresh_token"] as? String, "r4-peer")
        guard case .loaded(let peerGuardDoc) = CodexRefreshGuardStore.load(homeDirectory: directory.path) else {
            return XCTFail("expected loaded refresh guard document")
        }
        let peerIdentityKey = try XCTUnwrap(CodexAccountIdentity(accountId: "ws-peer-rot", userId: "member-peer-rot").nativeKey)
        let peerGuardEntry = try XCTUnwrap(peerGuardDoc.entriesByIdentity[peerIdentityKey])
        XCTAssertTrue(peerGuardEntry.matchesExactBurned(accessDigest: nil, refreshDigest: CodexCredentialPolicy.tokenDigest("r2-peer")))
        XCTAssertFalse(
            peerGuardEntry.matchesExactBurned(
                accessDigest: CodexCredentialPolicy.tokenDigest(peerA2),
                refreshDigest: CodexCredentialPolicy.tokenDigest("r3-peer")
            )
        )

        // 80. Round 30 P2 #1: Mixed-case WS-Legacy / User-Native preserves exact rendererPrincipal & rendererOwnerHash
        let mixedSrcJSON: [String: Any] = [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "account_id": "WS-Legacy", "chatgpt_user_id": "User-Native",
            "access_token": legacySubRefreshedSame, "refresh_token": "rt-mixed-new"
        ]
        let mixedSrcURL = directory.appendingPathComponent("mixed-case-src.json")
        try JSONSerialization.data(withJSONObject: mixedSrcJSON).write(to: mixedSrcURL)
        let expectedHash = try XCTUnwrap(CodexAccountIdentity.rendererOwnerHash(fromAuthJSON: mixedSrcJSON))
        let mixedSrcCreds = try provider.loadCredentials(from: mixedSrcURL.path)
        let mixedDestURL = directory.appendingPathComponent("mixed-case-dest.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": "2020-01-01T00:00:00Z",
            "tokens": ["account_id": "WS-Legacy", "access_token": jwtNativeOlder, "refresh_token": "rt-mixed-old"]
        ]).write(to: mixedDestURL)
        let mixedDestOrig = try provider.loadCredentials(from: mixedDestURL.path)
        XCTAssertNotNil(provider.persistRefreshedCredentials(mixedSrcCreds, replacing: mixedDestOrig, to: mixedDestURL.path))
        let mixedDestAfterJSON = try JSONSerialization.jsonObject(with: Data(contentsOf: mixedDestURL)) as? [String: Any] ?? [:]
        XCTAssertEqual(CodexAccountIdentity.rendererPrincipal(fromAuthJSON: mixedDestAfterJSON)?.userId, "User-Native")
        XCTAssertEqual(CodexAccountIdentity.rendererPrincipal(fromAuthJSON: mixedDestAfterJSON)?.accountId, "WS-Legacy")
        XCTAssertEqual(CodexAccountIdentity.rendererOwnerHash(fromAuthJSON: mixedDestAfterJSON), expectedHash)

        let mixedHealRec = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: flatJwtOnlyData,
            expectedIdentity: CodexAccountIdentity(accountId: "ws-legacy", userId: "user-native"),
            candidatePaths: [mixedSrcURL.path]
        )
        XCTAssertTrue(mixedHealRec.adoptedLiveCandidate)
        let mixedHealJSON = try JSONSerialization.jsonObject(with: try XCTUnwrap(mixedHealRec.healedManagedData)) as? [String: Any] ?? [:]
        XCTAssertEqual(mixedHealJSON["account_id"] as? String, "WS-Legacy")
        XCTAssertEqual(mixedHealJSON["chatgpt_user_id"] as? String, "User-Native")
        XCTAssertEqual(CodexAccountIdentity.rendererPrincipal(fromAuthJSON: mixedHealJSON)?.userId, "User-Native")
        XCTAssertEqual(CodexAccountIdentity.rendererPrincipal(fromAuthJSON: mixedHealJSON)?.accountId, "WS-Legacy")
        XCTAssertEqual(CodexAccountIdentity.rendererOwnerHash(fromAuthJSON: mixedHealJSON), expectedHash)

        // 81. Round 31 P1 #1: Combined #75/#78 — recovery refreshes source A2/R2 -> A2/R3, then source advances to A2/R4 during usage GET
        let r31OwnURL = directory.appendingPathComponent("r31-sync-own.json")
        let r31SrcURL = directory.appendingPathComponent("r31-sync-src.json")
        let r31A1 = try jwt(["jti": "r31-a1", "iat": now - 500, "exp": now + 86_400, "https://api.openai.com/auth": ["chatgpt_account_id": "ws-r31-sync", "chatgpt_plan_type": "team", "chatgpt_user_id": "member-r31-sync"]])
        let r31A2 = try jwt(["jti": "r31-a2", "iat": now + 100, "exp": now + 172_800, "https://api.openai.com/auth": ["chatgpt_account_id": "ws-r31-sync", "chatgpt_plan_type": "team", "chatgpt_user_id": "member-r31-sync"]])
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "tokens": ["account_id": "ws-r31-sync", "access_token": r31A1, "refresh_token": "r1-r31"]
        ]).write(to: r31OwnURL)
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": "2020-01-01T00:00:00Z",
            "tokens": ["account_id": "ws-r31-sync", "access_token": r31A2, "refresh_token": "r2-r31"]
        ]).write(to: r31SrcURL)
        let r31OAuthResp = try JSONSerialization.data(withJSONObject: ["access_token": r31A2, "refresh_token": "r3-r31"])
        let r31OAuthCountLock = NSLock()
        var r31OAuthCount = 0
        StubURLProtocol.respond(oauth, handler: { _ in
            r31OAuthCountLock.withLock { r31OAuthCount += 1 }
            return (200, String(decoding: r31OAuthResp, as: UTF8.self))
        })
        StubURLProtocol.respond("https://chatgpt.com/backend-api/wham/usage", handler: { req in
            if req.headers["Authorization"] == "Bearer \(r31A2)" {
                if let advanced = try? JSONSerialization.data(withJSONObject: [
                    "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
                    "tokens": ["account_id": "ws-r31-sync", "access_token": r31A2, "refresh_token": "r4-r31"]
                ]) {
                    try? advanced.write(to: r31SrcURL)
                }
                return (200, #"{"plan_type":"team"}"#)
            }
            return (401, "{}")
        })
        let r31Cred = AccountCredential(
            providerId: "codex", authMethod: .authFile, credential: r31OwnURL.path,
            metadata: ["accountId": "ws-r31-sync", "workspaceUserId": "member-r31-sync", "sourcePath": r31SrcURL.path]
        )
        _ = try await provider.fetchUsage(with: r31Cred)
        XCTAssertEqual(r31OAuthCountLock.withLock { r31OAuthCount }, 1)
        XCTAssertEqual(try provider.loadCredentials(from: r31SrcURL.path).refreshToken, "r4-r31")
        let r31OwnAfter = try provider.loadCredentials(from: r31OwnURL.path)
        XCTAssertEqual(r31OwnAfter.accessToken, r31A1)
        XCTAssertEqual(r31OwnAfter.refreshToken, "r1-r31")

        // 82. Round 31 P2 #2: Canonical multi-path lock domain for non-native pairs vs native/bak collapse
        let r31LockManaged = directory.appendingPathComponent("lock-z-managed.json").path
        let r31LockSource = directory.appendingPathComponent("lock-a-source.json").path
        let r31Native = "\(directory.path)/.codex/auth.json"
        let r31NativeBak = "\(directory.path)/.codex/auth.json.bak"
        let expectedNonNative = [
            URL(fileURLWithPath: r31LockSource).resolvingSymlinksInPath().standardizedFileURL.path,
            URL(fileURLWithPath: r31LockManaged).resolvingSymlinksInPath().standardizedFileURL.path
        ].sorted()
        let expectedNative = [URL(fileURLWithPath: r31Native).resolvingSymlinksInPath().standardizedFileURL.path]
        XCTAssertEqual(
            CodexCredentialPolicy.codexAuthLockBases(for: [r31LockManaged, r31LockSource], homeDirectory: directory.path),
            expectedNonNative
        )
        XCTAssertEqual(
            CodexCredentialPolicy.codexAuthLockBases(for: [r31Native, r31NativeBak], homeDirectory: directory.path),
            expectedNative
        )
        let lockContentionTimedOut: Bool = try await CodexCredentialPolicy.withCodexAuthFileLock(paths: [r31LockSource], homeDirectory: directory.path, timeoutSeconds: 1.0) {
            do {
                try await CodexCredentialPolicy.withCodexAuthFileLock(paths: [r31LockManaged, r31LockSource], homeDirectory: directory.path, timeoutSeconds: 0.15) {}
                return false
            } catch let err as ProviderError {
                return err.code == "refresh_lock_timeout"
            }
        }
        XCTAssertTrue(lockContentionTimedOut)

        // 83. Round 31 P2 #3: Same-access rotation preserves unrelated peer verifiedRecoveryChains entry
        let r31GuardHome = directory.appendingPathComponent("r31-guard-home")
        try FileManager.default.createDirectory(at: r31GuardHome, withIntermediateDirectories: true)
        let r31IdKey = "ws-r31-ver:member-r31-ver"
        let r31RecA2 = CodexCredentialPolicy.tokenDigest("r31-ver-a2")
        let r31RecR2 = CodexCredentialPolicy.tokenDigest("r31-ver-r2")
        let r31RecR4 = CodexCredentialPolicy.tokenDigest("r31-ver-r4")
        let r31RecR5 = CodexCredentialPolicy.tokenDigest("r31-ver-r5")
        let r31RecR6 = CodexCredentialPolicy.tokenDigest("r31-ver-r6")
        let r31ChainR2 = CodexRefreshGuardStore.BurnedChainRecord(refreshTokenDigest: r31RecR2, accessTokenDigest: r31RecA2, accessTokenIssuedAt: Double(now))
        let r31ChainR4 = CodexRefreshGuardStore.BurnedChainRecord(refreshTokenDigest: r31RecR4, accessTokenDigest: r31RecA2, accessTokenIssuedAt: Double(now))
        let r31ChainR5 = CodexRefreshGuardStore.BurnedChainRecord(refreshTokenDigest: r31RecR5, accessTokenDigest: r31RecA2, accessTokenIssuedAt: Double(now))
        let r31ChainR6 = CodexRefreshGuardStore.BurnedChainRecord(refreshTokenDigest: r31RecR6, accessTokenDigest: r31RecA2, accessTokenIssuedAt: Double(now))
        let r31SeedURL = r31GuardHome.appendingPathComponent("Library/Application Support/AIUsage/codex-refresh-guard.json")
        try FileManager.default.createDirectory(at: r31SeedURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(CodexRefreshGuardStore.Document(entriesByIdentity: [
            r31IdKey: CodexRefreshGuardStore.Entry(verifiedRecoveryChains: [r31ChainR2, r31ChainR4])
        ])).write(to: r31SeedURL)
        let r31Dispatch1 = try CodexRefreshGuardStore.recordInFlightDispatch(
            homeDirectory: r31GuardHome.path,
            identityKey: r31IdKey,
            chain: r31ChainR2,
            consumedPath: r31OwnURL.path,
            consumedTokenFingerprint: "fp-r31-1",
            credentialTokenFingerprints: ["fp-r31-1"]
        )
        CodexRefreshGuardStore.completePersistedRefresh(
            homeDirectory: r31GuardHome.path,
            identityKey: r31IdKey,
            chain: r31ChainR2,
            didRotateRefreshToken: true,
            didRotateAccessToken: false,
            wasPreviouslyBurned: r31Dispatch1.wasPreviouslyBurned,
            consumedPath: r31OwnURL.path,
            consumedTokenFingerprint: "fp-r31-1",
            restoredVerifiedChains: r31Dispatch1.removedSameAccessVerifiedChains
        )
        guard case .loaded(let r31Doc1) = CodexRefreshGuardStore.load(homeDirectory: r31GuardHome.path) else {
            return XCTFail("expected loaded r31Doc1")
        }
        let r31Entry1 = try XCTUnwrap(r31Doc1.entriesByIdentity[r31IdKey])
        XCTAssertTrue(r31Entry1.verifiedRecoveryChains.contains(r31ChainR4))
        XCTAssertFalse(r31Entry1.verifiedRecoveryChains.contains(r31ChainR2))
        XCTAssertTrue(r31Entry1.matchesExactBurned(accessDigest: nil, refreshDigest: r31RecR2))
        XCTAssertFalse(r31Entry1.matchesExactBurned(accessDigest: r31RecA2, refreshDigest: nil))

        try JSONEncoder().encode(CodexRefreshGuardStore.Document(entriesByIdentity: [
            r31IdKey: CodexRefreshGuardStore.Entry(verifiedRecoveryChains: [r31ChainR5, r31ChainR6])
        ])).write(to: r31SeedURL)
        let r31Dispatch2 = try CodexRefreshGuardStore.recordInFlightDispatch(
            homeDirectory: r31GuardHome.path,
            identityKey: r31IdKey,
            chain: r31ChainR5,
            consumedPath: r31OwnURL.path,
            consumedTokenFingerprint: "fp-r31-2",
            credentialTokenFingerprints: ["fp-r31-2"]
        )
        CodexRefreshGuardStore.downgradeInFlightBurnToRefreshOnly(
            homeDirectory: r31GuardHome.path,
            identityKey: r31IdKey,
            chain: r31ChainR5,
            wasPreviouslyBurned: r31Dispatch2.wasPreviouslyBurned,
            restoredVerifiedChains: r31Dispatch2.removedSameAccessVerifiedChains
        )
        guard case .loaded(let r31Doc2) = CodexRefreshGuardStore.load(homeDirectory: r31GuardHome.path) else {
            return XCTFail("expected loaded r31Doc2")
        }
        let r31Entry2 = try XCTUnwrap(r31Doc2.entriesByIdentity[r31IdKey])
        XCTAssertTrue(r31Entry2.verifiedRecoveryChains.contains(r31ChainR6))
        XCTAssertFalse(r31Entry2.verifiedRecoveryChains.contains(r31ChainR5))
        XCTAssertTrue(r31Entry2.matchesExactBurned(accessDigest: nil, refreshDigest: r31RecR5))
        XCTAssertFalse(r31Entry2.matchesExactBurned(accessDigest: r31RecA2, refreshDigest: nil))

        let r31RecR7 = CodexCredentialPolicy.tokenDigest("r31-ver-r7")
        let r31RecR8 = CodexCredentialPolicy.tokenDigest("r31-ver-r8")
        let r31ChainR7 = CodexRefreshGuardStore.BurnedChainRecord(refreshTokenDigest: r31RecR7, accessTokenDigest: r31RecA2, accessTokenIssuedAt: Double(now))
        let r31ChainR8 = CodexRefreshGuardStore.BurnedChainRecord(refreshTokenDigest: r31RecR8, accessTokenDigest: r31RecA2, accessTokenIssuedAt: Double(now))
        try JSONEncoder().encode(CodexRefreshGuardStore.Document(entriesByIdentity: [
            r31IdKey: CodexRefreshGuardStore.Entry(verifiedRecoveryChains: [r31ChainR7, r31ChainR8])
        ])).write(to: r31SeedURL)
        let r31Dispatch3 = try CodexRefreshGuardStore.recordInFlightDispatch(
            homeDirectory: r31GuardHome.path,
            identityKey: r31IdKey,
            chain: r31ChainR7,
            consumedPath: r31OwnURL.path,
            consumedTokenFingerprint: "fp-r31-3",
            credentialTokenFingerprints: ["fp-r31-3"]
        )
        CodexRefreshGuardStore.rollbackInFlightDispatch(
            homeDirectory: r31GuardHome.path,
            identityKey: r31IdKey,
            chain: r31ChainR7,
            consumedPath: r31OwnURL.path,
            consumedTokenFingerprint: "fp-r31-3",
            wasPreviouslyBurned: r31Dispatch3.wasPreviouslyBurned,
            wasVerifiedRecovery: r31Dispatch3.wasVerifiedRecovery,
            restoredVerifiedChains: r31Dispatch3.removedSameAccessVerifiedChains
        )
        guard case .loaded(let r31Doc3) = CodexRefreshGuardStore.load(homeDirectory: r31GuardHome.path) else {
            return XCTFail("expected loaded r31Doc3")
        }
        let r31Entry3 = try XCTUnwrap(r31Doc3.entriesByIdentity[r31IdKey])
        XCTAssertTrue(r31Entry3.verifiedRecoveryChains.contains(r31ChainR8))
        XCTAssertTrue(r31Entry3.verifiedRecoveryChains.contains(r31ChainR7))

        try JSONEncoder().encode(CodexRefreshGuardStore.Document(entriesByIdentity: [
            r31IdKey: CodexRefreshGuardStore.Entry(compactedIssuedAtFloor: Double(now) + 100, verifiedRecoveryChains: [r31ChainR4])
        ])).write(to: r31SeedURL)
        let r31StaleR4 = CodexRefreshGuardStore.BurnedChainRecord(refreshTokenDigest: CodexCredentialPolicy.tokenDigest("r9-r31-stale"), accessTokenDigest: r31RecA2, accessTokenIssuedAt: Double(now) - 10)
        CodexRefreshGuardStore.completePersistedRefresh(
            homeDirectory: r31GuardHome.path,
            identityKey: r31IdKey,
            chain: r31ChainR2,
            didRotateRefreshToken: true,
            didRotateAccessToken: false,
            wasPreviouslyBurned: false,
            consumedPath: r31OwnURL.path,
            consumedTokenFingerprint: "fp-r31-4",
            restoredVerifiedChains: [r31StaleR4]
        )
        guard case .loaded(let r31Doc4) = CodexRefreshGuardStore.load(homeDirectory: r31GuardHome.path) else {
            return XCTFail("expected loaded r31Doc4")
        }
        let r31Entry4 = try XCTUnwrap(r31Doc4.entriesByIdentity[r31IdKey])
        XCTAssertFalse(r31Entry4.verifiedRecoveryChains.contains(r31StaleR4))

        // 84. Round 31 P2 #4: Claimless OAuth replacement preserves rawUserId; persist & heal upgrade lowercase explicit user/account
        let r31ClaimlessJWT = try jwt(["jti": "r31-claimless", "iat": now + 200, "exp": now + 172_800])
        let r31MixedLowerURL = directory.appendingPathComponent("r31-mixed-lower.json")
        let r31LowerJSON: [String: Any] = [
            "auth_mode": "chatgpt", "last_refresh": "2020-01-01T00:00:00Z",
            "account_id": "ws-legacy", "chatgpt_user_id": "user-native",
            "access_token": jwtNativeOlder, "refresh_token": "rt-r31-old"
        ]
        try JSONSerialization.data(withJSONObject: r31LowerJSON).write(to: r31MixedLowerURL)
        let r31ClaimlessResp = try JSONSerialization.data(withJSONObject: ["access_token": r31ClaimlessJWT, "refresh_token": "rt-r31-new"])
        StubURLProtocol.respond(oauth, handler: { _ in (200, String(decoding: r31ClaimlessResp, as: UTF8.self)) })
        let r31RefreshedCreds = try await provider.performOAuthRefresh(mixedSrcCreds, refreshToken: "rt-mixed-new")
        XCTAssertEqual(r31RefreshedCreds.rawUserId, "User-Native")
        XCTAssertEqual(r31RefreshedCreds.jwtUserId, "user-native")
        let r31LowerOrig = try provider.loadCredentials(from: r31MixedLowerURL.path)
        XCTAssertNotNil(provider.persistRefreshedCredentials(r31RefreshedCreds, replacing: r31LowerOrig, to: r31MixedLowerURL.path))
        let r31LowerAfterJSON = try JSONSerialization.jsonObject(with: Data(contentsOf: r31MixedLowerURL)) as? [String: Any] ?? [:]
        XCTAssertEqual(r31LowerAfterJSON["chatgpt_user_id"] as? String, "User-Native")
        XCTAssertEqual(r31LowerAfterJSON["account_id"] as? String, "WS-Legacy")
        XCTAssertEqual(CodexAccountIdentity.rendererPrincipal(fromAuthJSON: r31LowerAfterJSON)?.userId, "User-Native")
        XCTAssertEqual(CodexAccountIdentity.rendererOwnerHash(fromAuthJSON: r31LowerAfterJSON), expectedHash)

        let r31HealRec = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: try JSONSerialization.data(withJSONObject: r31LowerJSON),
            expectedIdentity: CodexAccountIdentity(accountId: "ws-legacy", userId: "user-native"),
            candidatePaths: [mixedSrcURL.path]
        )
        XCTAssertTrue(r31HealRec.adoptedLiveCandidate)
        let r31HealJSON = try JSONSerialization.jsonObject(with: try XCTUnwrap(r31HealRec.healedManagedData)) as? [String: Any] ?? [:]
        XCTAssertEqual(r31HealJSON["chatgpt_user_id"] as? String, "User-Native")
        XCTAssertEqual(r31HealJSON["account_id"] as? String, "WS-Legacy")
        XCTAssertEqual(CodexAccountIdentity.rendererOwnerHash(fromAuthJSON: r31HealJSON), expectedHash)

        // 85. Round 32 P1 #1: Raw recovery revalidates refresh guard inside lock before copying sourceData
        let r32BurnOwnURL = directory.appendingPathComponent("r32-burn-own.json")
        let r32BurnSrcURL = directory.appendingPathComponent("r32-burn-src.json")
        let r32BurnA1 = try jwt(["jti": "r32-burn-a1", "iat": now - 500, "exp": now + 86_400, "https://api.openai.com/auth": ["chatgpt_account_id": "ws-r32-burn", "chatgpt_plan_type": "team", "chatgpt_user_id": "member-r32-burn"]])
        let r32BurnA2 = try jwt(["jti": "r32-burn-a2", "iat": now + 100, "exp": now + 172_800, "https://api.openai.com/auth": ["chatgpt_account_id": "ws-r32-burn", "chatgpt_plan_type": "team", "chatgpt_user_id": "member-r32-burn"]])
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "tokens": ["account_id": "ws-r32-burn", "access_token": r32BurnA1]
        ]).write(to: r32BurnOwnURL)
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "tokens": ["account_id": "ws-r32-burn", "access_token": r32BurnA2, "refresh_token": "r2-r32-burn"]
        ]).write(to: r32BurnSrcURL)
        let r32BurnHomeDir = directory.path
        StubURLProtocol.respond("https://chatgpt.com/backend-api/wham/usage", handler: { req in
            if req.headers["Authorization"] == "Bearer \(r32BurnA2)" {
                let burnIdKey = CodexAccountIdentity(accountId: "ws-r32-burn", userId: "member-r32-burn").nativeKey!
                let burnChain = CodexRefreshGuardStore.BurnedChainRecord(
                    refreshTokenDigest: CodexCredentialPolicy.tokenDigest("r2-r32-burn"),
                    accessTokenDigest: CodexCredentialPolicy.tokenDigest(r32BurnA2),
                    accessTokenIssuedAt: Double(now + 100)
                )
                CodexRefreshGuardStore.updateUnpersistedStop(
                    homeDirectory: r32BurnHomeDir,
                    identityKey: burnIdKey,
                    consumedPath: r32BurnSrcURL.path,
                    consumedTokenFingerprint: "fp-r32-burn",
                    credentialTokenFingerprints: ["fp-r32-burn"],
                    burnedChain: burnChain,
                    errorCode: "refresh_token_reused",
                    errorMessage: "burned mid-flight",
                    suppressCacheProjection: false
                )
                return (200, #"{"plan_type":"team"}"#)
            }
            return (401, "{}")
        })
        let r32BurnCred = AccountCredential(
            providerId: "codex", authMethod: .authFile, credential: r32BurnOwnURL.path,
            metadata: ["accountId": "ws-r32-burn", "workspaceUserId": "member-r32-burn", "sourcePath": r32BurnSrcURL.path]
        )
        _ = try await provider.fetchUsage(with: r32BurnCred)
        let r32BurnOwnAfter = try provider.loadCredentials(from: r32BurnOwnURL.path)
        XCTAssertEqual(r32BurnOwnAfter.accessToken, r32BurnA1)
        XCTAssertNil(r32BurnOwnAfter.refreshToken)

        // 86. Round 32 P2 #2: Validated same-second alternate heals older sibling copy via syncValidatedCopies
        let r32AltDonorURL = directory.appendingPathComponent("r32-alt-donor.json")
        let r32AltOlderURL = directory.appendingPathComponent("r32-alt-older.json")
        let r32AltA0 = try jwt(["jti": "r32-alt-a0", "iat": now - 500, "exp": now + 86_400, "https://api.openai.com/auth": ["chatgpt_account_id": "ws-r32-alt", "chatgpt_plan_type": "team", "chatgpt_user_id": "member-r32-alt"]])
        let r32AltA1 = try jwt(["jti": "r32-alt-a1", "iat": now + 100, "exp": now + 172_800, "https://api.openai.com/auth": ["chatgpt_account_id": "ws-r32-alt", "chatgpt_plan_type": "team", "chatgpt_user_id": "member-r32-alt"]])
        let r32AltA2 = try jwt(["jti": "r32-alt-a2", "iat": now + 100, "exp": now + 172_800, "https://api.openai.com/auth": ["chatgpt_account_id": "ws-r32-alt", "chatgpt_plan_type": "team", "chatgpt_user_id": "member-r32-alt"]])
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "access_token": r32AltA1, "refresh_token": "r1-r32-alt",
            "tokens": ["account_id": "ws-r32-alt", "access_token": r32AltA2, "refresh_token": "r2-r32-alt"]
        ]).write(to: r32AltDonorURL)
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": "2020-01-01T00:00:00Z",
            "tokens": ["account_id": "ws-r32-alt", "access_token": r32AltA0, "refresh_token": "r0-r32-alt"]
        ]).write(to: r32AltOlderURL)
        let r32AltDonorCreds = try provider.loadCredentials(from: r32AltDonorURL.path)
        let r32AltValidated = try XCTUnwrap(r32AltDonorCreds.sameSecondAlternateCredentials)
        await provider.syncValidatedCopies(
            r32AltValidated,
            at: [r32AltOlderURL.path, r32AltDonorURL.path],
            rejectedAccessTokens: [r32AltA1],
            rejectedRefreshTokens: ["r1-r32-alt"]
        )
        let r32AltOlderAfter = try provider.loadCredentials(from: r32AltOlderURL.path)
        XCTAssertEqual(r32AltOlderAfter.accessToken, r32AltA2)
        XCTAssertEqual(r32AltOlderAfter.refreshToken, "r2-r32-alt")

        // 87. Round 32 P2 #3 & #4: Claimless OAuth with retained legacy-subject id_token & equal-iat nested explicit user casing
        let r32OrigAccess = try jwt(["jti": "r32-orig-a", "iat": now - 100, "exp": now + 86_400, "https://api.openai.com/auth": ["chatgpt_account_id": "ws-r32-id", "chatgpt_plan_type": "team", "chatgpt_user_id": "User-Native"]])
        let r32LegacySubId = try jwt(["jti": "r32-legacy-id", "sub": "auth0|legacy-r32", "https://api.openai.com/auth": ["chatgpt_account_id": "ws-r32-id", "chatgpt_plan_type": "team"]])
        let r32RetainURL = directory.appendingPathComponent("r32-retain.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "tokens": ["account_id": "ws-r32-id", "access_token": r32OrigAccess, "id_token": r32LegacySubId, "refresh_token": "rt-r32-old"]
        ]).write(to: r32RetainURL)
        let r32RetainOrig = try provider.loadCredentials(from: r32RetainURL.path)
        let r32ClaimlessAccess = try jwt(["jti": "r32-cl-a", "iat": now + 200, "exp": now + 172_800])
        let r32ClaimlessResp = try JSONSerialization.data(withJSONObject: ["access_token": r32ClaimlessAccess, "refresh_token": "rt-r32-new"])
        StubURLProtocol.respond(oauth, handler: { _ in (200, String(decoding: r32ClaimlessResp, as: UTF8.self)) })
        let r32RetainedRefreshed = try await provider.performOAuthRefresh(r32RetainOrig, refreshToken: "rt-r32-old")
        XCTAssertEqual(r32RetainedRefreshed.rawUserId, "User-Native")
        XCTAssertEqual(r32RetainedRefreshed.jwtUserId, "user-native")

        let r32TieAccess = try jwt([
            "jti": "r32-tie",
            "iat": now + 300,
            "exp": now + 172_800,
            "https://api.openai.com/auth": ["chatgpt_account_id": "ws-legacy"],
            "https://api.openai.com/profile": ["email": "tie@example.com"]
        ])
        let r32TieDonorURL = directory.appendingPathComponent("r32-tie-donor.json")
        let r32TieDonorJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "flat_last_refresh": "2025-01-01T00:00:00Z",
            "last_refresh": "2025-01-01T00:00:00Z",
            "account_id": "ws-legacy", "chatgpt_user_id": "user-native",
            "access_token": r32TieAccess, "refresh_token": "rt-tie",
            "tokens": [
                "account_id": "ws-legacy", "chatgpt_user_id": "User-Native",
                "access_token": r32TieAccess, "refresh_token": "rt-tie",
                "last_refresh": "2026-01-01T00:00:00Z"
            ]
        ]
        try JSONSerialization.data(withJSONObject: r32TieDonorJSON).write(to: r32TieDonorURL)
        let r32TieHeal = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: try JSONSerialization.data(withJSONObject: r31LowerJSON),
            expectedIdentity: CodexAccountIdentity(accountId: "ws-legacy", userId: "user-native"),
            candidatePaths: [r32TieDonorURL.path]
        )
        XCTAssertTrue(r32TieHeal.adoptedLiveCandidate)
        let r32TieHealJSON = try JSONSerialization.jsonObject(with: try XCTUnwrap(r32TieHeal.healedManagedData)) as? [String: Any] ?? [:]
        XCTAssertEqual(r32TieHealJSON["chatgpt_user_id"] as? String, "User-Native")
    }
}
