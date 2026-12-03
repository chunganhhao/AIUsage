import Darwin
import Foundation
import SQLite3
import XCTest
@testable import QuotaBackend

final class CodexCredentialPolicyTests: XCTestCase {
    func testWorkspaceIdentityUsesAccountAndUserNotPlan() {
        XCTAssertTrue(CodexCredentialPolicy.belongsToSameWorkspace(
            lhsAccountID: "workspace-1",
            lhsUserID: "member-1",
            rhsAccountID: " WORKSPACE-1 ",
            rhsUserID: "MEMBER-1"
        ))
        XCTAssertFalse(CodexCredentialPolicy.belongsToSameWorkspace(
            lhsAccountID: "workspace-1",
            lhsUserID: "member-1",
            rhsAccountID: "workspace-1",
            rhsUserID: "member-2"
        ))
        XCTAssertFalse(CodexCredentialPolicy.belongsToSameWorkspace(
            lhsAccountID: "workspace-1",
            lhsUserID: "member-1",
            rhsAccountID: "workspace-2",
            rhsUserID: "member-1"
        ))
    }

    func testWorkspaceIdentityRequiresUserOnBothSides() {
        XCTAssertFalse(CodexCredentialPolicy.belongsToSameWorkspace(
            lhsAccountID: "workspace-1",
            lhsUserID: nil,
            rhsAccountID: "workspace-1",
            rhsUserID: "member-1"
        ))
        XCTAssertFalse(CodexCredentialPolicy.belongsToSameWorkspace(
            lhsAccountID: "workspace-1",
            lhsUserID: nil,
            rhsAccountID: "workspace-1",
            rhsUserID: nil
        ))
    }

    func testRefreshFailureSeparatesRotationExpiryAndGenericInvalidGrant() {
        let reused = CodexCredentialPolicy.refreshFailure(
            statusCode: 400,
            data: Data(#"{"error":"invalid_grant","error_description":"refresh token already used"}"#.utf8)
        )
        let expired = CodexCredentialPolicy.refreshFailure(
            statusCode: 400,
            data: Data(#"{"error":"invalid_grant","error_description":"refresh token expired"}"#.utf8)
        )
        let rotated = CodexCredentialPolicy.refreshFailure(
            statusCode: 400,
            data: Data(#"{"error":"invalid_grant","error_description":"refresh token has been rotated"}"#.utf8)
        )
        let invalid = CodexCredentialPolicy.refreshFailure(
            statusCode: 400,
            data: Data(#"{"error":"invalid_grant"}"#.utf8)
        )

        XCTAssertEqual(reused.code, "refresh_token_reused")
        XCTAssertEqual(rotated.code, "refresh_token_reused")
        XCTAssertEqual(expired.code, "refresh_token_expired")
        XCTAssertEqual(invalid.code, "refresh_token_invalid")
    }

    func testRefreshFailureSeparatesRateLimitAndServerFailure() {
        XCTAssertEqual(
            CodexCredentialPolicy.refreshFailure(statusCode: 429, data: Data()).code,
            "oauth_rate_limited"
        )
        XCTAssertEqual(
            CodexCredentialPolicy.refreshFailure(statusCode: 503, data: Data()).code,
            "oauth_server_error"
        )
    }

    func testRefreshTransportFailureSeparatesTimeoutAndOffline() {
        XCTAssertEqual(
            CodexCredentialPolicy.refreshTransportFailure(URLError(.timedOut)).code,
            "oauth_network_timeout"
        )
        XCTAssertEqual(
            CodexCredentialPolicy.refreshTransportFailure(URLError(.notConnectedToInternet)).code,
            "oauth_network_unavailable"
        )
    }

    func testFlushLiveAuthToManagedCopiesHealsOutgoingAndLinkedCPAPreservingForeignAndInvalid() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("codex-flush-\(UUID().uuidString)")
        let cpaDir = dir.appendingPathComponent("cpa", isDirectory: true)
        try fm.createDirectory(at: cpaDir, withIntermediateDirectories: true)
        CodexLinkedCredentialCopies.resetForTesting()
        CodexLinkedCredentialCopies.registerDirectory(cpaDir)
        defer {
            CodexLinkedCredentialCopies.resetForTesting()
            try? fm.removeItem(at: dir)
        }

        func jwt(user: String, account: String, iat: Int) throws -> String {
            let payload: [String: Any] = [
                "iat": iat,
                "exp": iat + 86_400,
                "email": "\(user)@example.invalid",
                "https://api.openai.com/auth": [
                    "chatgpt_account_id": account,
                    "chatgpt_user_id": user
                ]
            ]
            let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
            let b64 = data.base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
            return "e30.\(b64).sig"
        }

        func nativeAuth(user: String, account: String, refresh: String, iat: Int, lastRefresh: String) throws -> Data {
            let tok = try jwt(user: user, account: account, iat: iat)
            return try JSONSerialization.data(withJSONObject: [
                "auth_mode": "chatgpt",
                "last_refresh": lastRefresh,
                "tokens": [
                    "account_id": account,
                    "access_token": tok,
                    "refresh_token": refresh,
                    "id_token": tok
                ]
            ], options: [.sortedKeys])
        }

        let now = Int(Date().timeIntervalSince1970)
        let outManagedURL = dir.appendingPathComponent("managed-out.json")
        let outCPAURL = cpaDir.appendingPathComponent("aiusage-codex-out.json")
        let inManagedURL = dir.appendingPathComponent("managed-in.json")
        let badBaselineURL = dir.appendingPathComponent("managed-bad.json")
        let liveAuthURL = dir.appendingPathComponent("auth.json")
        let liveBakURL = dir.appendingPathComponent("auth.json.bak")

        try nativeAuth(user: "user-out", account: "acct-out", refresh: "rt-out-stale", iat: now - 300, lastRefresh: "2026-11-12T00:00:00Z")
            .write(to: outManagedURL)
        let staleFlatTok = try jwt(user: "user-out", account: "acct-out", iat: now - 400)
        try JSONSerialization.data(withJSONObject: [
            "type": "codex",
            "email": "user-out@example.invalid",
            "aiusage_credential_id": "cred-out",
            "account_id": "acct-out",
            "access_token": staleFlatTok,
            "refresh_token": "rt-out-cpa-stale",
            "id_token": staleFlatTok,
            "expired": "2020-01-01T00:00:00Z",
            "last_refresh": "2026-11-11T00:00:00Z",
            "tokens": [
                "account_id": "acct-out",
                "access_token": staleFlatTok,
                "refresh_token": "rt-out-cpa-stale",
                "id_token": staleFlatTok
            ]
        ], options: [.sortedKeys]).write(to: outCPAURL)

        let inInitial = try nativeAuth(user: "user-in", account: "acct-in", refresh: "rt-in", iat: now - 10, lastRefresh: "2026-11-12T05:00:00Z")
        try inInitial.write(to: inManagedURL)

        // Conflicting baseline must remain untouched (fail-closed).
        let badFlat = try jwt(user: "user-out", account: "acct-out", iat: now - 500)
        let badNested = try jwt(user: "user-other", account: "acct-out", iat: now - 50)
        let badBytes = try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt",
            "access_token": badFlat,
            "refresh_token": "rt-bad-flat",
            "id_token": badFlat,
            "account_id": "acct-out",
            "tokens": [
                "access_token": badNested,
                "refresh_token": "rt-bad-nested",
                "id_token": badNested,
                "account_id": "acct-out"
            ]
        ], options: [.sortedKeys])
        try badBytes.write(to: badBaselineURL)

        // Live auth.json has already been overwritten or holds incoming while .bak still holds freshest outgoing.
        try inInitial.write(to: liveAuthURL)
        try nativeAuth(user: "user-out", account: "acct-out", refresh: "rt-out-fresh", iat: now, lastRefresh: "2026-11-12T06:00:00Z")
            .write(to: liveBakURL)

        let outCred = AccountCredential(
            id: "cred-out",
            providerId: "codex",
            authMethod: .authFile,
            credential: outManagedURL.path,
            metadata: ["accountId": "acct-out", "workspaceUserId": "user-out"]
        )
        let inCred = AccountCredential(
            id: "cred-in",
            providerId: "codex",
            authMethod: .authFile,
            credential: inManagedURL.path,
            metadata: ["accountId": "acct-in", "workspaceUserId": "user-in"]
        )
        let badCred = AccountCredential(
            id: "cred-bad",
            providerId: "codex",
            authMethod: .authFile,
            credential: badBaselineURL.path,
            metadata: ["accountId": "acct-out", "workspaceUserId": "user-out"]
        )

        let written = CodexCredentialPolicy.flushLiveAuthToManagedCopies(
            candidatePaths: [liveAuthURL.path, liveBakURL.path],
            excludingIdentity: CodexAccountIdentity(credential: inCred),
            loadCredentials: { [outCred, inCred, badCred] },
            fm: fm
        )
        XCTAssertEqual(written, 2)

        let healedManaged = try JSONSerialization.jsonObject(with: Data(contentsOf: outManagedURL)) as! [String: Any]
        XCTAssertEqual((healedManaged["tokens"] as? [String: Any])?["refresh_token"] as? String, "rt-out-fresh")

        let healedCPA = try JSONSerialization.jsonObject(with: Data(contentsOf: outCPAURL)) as! [String: Any]
        XCTAssertEqual(healedCPA["type"] as? String, "codex")
        XCTAssertEqual(healedCPA["aiusage_credential_id"] as? String, "cred-out")
        XCTAssertEqual(healedCPA["refresh_token"] as? String, "rt-out-fresh")
        XCTAssertEqual((healedCPA["tokens"] as? [String: Any])?["refresh_token"] as? String, "rt-out-fresh")
        let expectedExpired = SharedFormatters.iso8601String(from: Date(timeIntervalSince1970: Double(now + 86_400)))
        XCTAssertEqual(healedCPA["expired"] as? String, expectedExpired)
        XCTAssertFalse(try CodexProvider().loadCredentials(from: outCPAURL.path).needsRefresh)

        XCTAssertEqual(try Data(contentsOf: inManagedURL), inInitial)
        XCTAssertEqual(try Data(contentsOf: badBaselineURL), badBytes)
        let managedMode = ((try fm.attributesOfItem(atPath: outManagedURL.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o777
        let cpaMode = ((try fm.attributesOfItem(atPath: outCPAURL.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o777
        XCTAssertEqual(managedMode, 0o600)
        XCTAssertEqual(cpaMode, 0o600)
    }

    func testEphemeralTemporaryAuthPathRejectsLoginTempDirs() {
        let loginTemp = FileManager.default.temporaryDirectory
            .appendingPathComponent("aiusage-codex-login-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("auth.json")
            .path
        XCTAssertTrue(AccountCredentialStore.isEphemeralTemporaryAuthPath(loginTemp))
        XCTAssertNil(AccountCredentialStore.persistentSourcePath(from: loginTemp))
        XCTAssertTrue(AccountCredentialStore.isEphemeralTemporaryAuthPath("/tmp/aiusage-codex-login-123/auth.json"))
        XCTAssertFalse(AccountCredentialStore.isEphemeralTemporaryAuthPath("~/.codex/auth.json"))
        XCTAssertEqual(AccountCredentialStore.persistentSourcePath(from: "~/.codex/auth.json"), "~/.codex/auth.json")
    }

    func testCredentialTokenFingerprintIgnoresMetadataOnlyEdits() throws {
        let baseObj: [String: Any] = [
            "auth_mode": "chatgpt",
            "last_refresh": "2026-11-01T00:00:00Z",
            "tokens": [
                "access_token": "tok-access-1",
                "refresh_token": "tok-refresh-1",
                "id_token": "tok-id-1",
                "account_id": "acct-1"
            ]
        ]
        var metadataEdited = baseObj
        metadataEdited["note"] = "unrelated-metadata"
        metadataEdited["last_refresh"] = "2026-11-27T00:00:00Z"
        metadataEdited["email"] = "updated@example.invalid"

        var tokenChanged = baseObj
        tokenChanged["tokens"] = [
            "access_token": "tok-access-2",
            "refresh_token": "tok-refresh-1",
            "id_token": "tok-id-1",
            "account_id": "acct-1"
        ]

        let baseData = try JSONSerialization.data(withJSONObject: baseObj, options: [.sortedKeys])
        let metaData = try JSONSerialization.data(withJSONObject: metadataEdited, options: [.prettyPrinted])
        let changedData = try JSONSerialization.data(withJSONObject: tokenChanged, options: [.sortedKeys])

        let baseFP = CodexCredentialPolicy.credentialTokenFingerprint(data: baseData)
        let metaFP = CodexCredentialPolicy.credentialTokenFingerprint(data: metaData)
        let changedFP = CodexCredentialPolicy.credentialTokenFingerprint(data: changedData)

        XCTAssertNotNil(baseFP)
        XCTAssertEqual(baseFP, metaFP)
        XCTAssertNotEqual(baseFP, changedFP)
        XCTAssertNil(CodexCredentialPolicy.credentialTokenFingerprint(data: Data("{}".utf8)))
    }

    func testDefinitePreDispatchTransportErrorClassification() {
        XCTAssertTrue(CodexCredentialPolicy.isDefinitePreDispatchTransportError(URLError(.notConnectedToInternet)))
        XCTAssertTrue(CodexCredentialPolicy.isDefinitePreDispatchTransportError(URLError(.cannotFindHost)))
        XCTAssertTrue(CodexCredentialPolicy.isDefinitePreDispatchTransportError(URLError(.dnsLookupFailed)))
        XCTAssertTrue(CodexCredentialPolicy.isDefinitePreDispatchTransportError(URLError(.cannotConnectToHost)))

        XCTAssertFalse(CodexCredentialPolicy.isDefinitePreDispatchTransportError(URLError(.timedOut)))
        XCTAssertFalse(CodexCredentialPolicy.isDefinitePreDispatchTransportError(URLError(.networkConnectionLost)))
        XCTAssertFalse(CodexCredentialPolicy.isDefinitePreDispatchTransportError(URLError(.badServerResponse)))
        XCTAssertFalse(CodexCredentialPolicy.isDefinitePreDispatchTransportError(URLError(.cancelled)))
        XCTAssertFalse(CodexCredentialPolicy.isDefinitePreDispatchTransportError(ProviderError("timeout", "deadline")))

        XCTAssertFalse(CodexCredentialPolicy.definiteNonRotationRefreshErrorCodes.contains("oauth_server_error"))
        XCTAssertFalse(CodexCredentialPolicy.definiteNonRotationRefreshErrorCodes.contains("oauth_refresh_failed"))
        XCTAssertFalse(CodexCredentialPolicy.definiteNonRotationRefreshErrorCodes.contains("oauth_rate_limited"))
        XCTAssertTrue(CodexCredentialPolicy.definiteNonRotationRefreshErrorCodes.contains("refresh_token_reused"))
        XCTAssertTrue(CodexCredentialPolicy.definiteNonRotationRefreshErrorCodes.contains("refresh_token_invalid"))
        XCTAssertTrue(CodexCredentialPolicy.definiteNonRotationRefreshErrorCodes.contains("invalid_url"))
        XCTAssertFalse(CodexCredentialPolicy.definiteNonRotationRefreshErrorCodes.contains("timeout"))
        XCTAssertFalse(CodexCredentialPolicy.definiteNonRotationRefreshErrorCodes.contains("oauth_invalid_response"))
        XCTAssertFalse(CodexCredentialPolicy.definiteNonRotationRefreshErrorCodes.contains("account_mismatch"))
        XCTAssertEqual(
            CodexCredentialPolicy.refreshFailure(
                statusCode: 500,
                data: Data(#"{"error":"refresh_token_reused","error_description":"rotated before 500"}"#.utf8)
            ).code,
            "oauth_server_error"
        )
    }

    func testRefreshGuardStorePermissionsSecretsCorruptionAndUnwritable() throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent("codex-guard-store-\(UUID().uuidString)")
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        defer {
            let supportDir = CodexRefreshGuardStore.guardFileURL(homeDirectory: home.path).deletingLastPathComponent()
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: supportDir.path)
            try? fm.removeItem(at: home)
        }

        let rawRefresh = "rt-secret-never-persist-12345"
        let rawAccess = "at-secret-never-persist-67890"
        let chain = CodexRefreshGuardStore.BurnedChainRecord(
            refreshTokenDigest: CodexCredentialPolicy.tokenDigest(rawRefresh),
            accessTokenDigest: CodexCredentialPolicy.tokenDigest(rawAccess)
        )
        let consumedPath = home.appendingPathComponent(".codex/auth.json").path
        let dispatchRes = try CodexRefreshGuardStore.recordInFlightDispatch(
            homeDirectory: home.path,
            identityKey: "workspace|user",
            chain: chain,
            consumedPath: consumedPath,
            consumedTokenFingerprint: "fp-consumed-1",
            credentialTokenFingerprints: ["fp-vault-0", "fp-consumed-1"]
        )
        XCTAssertFalse(dispatchRes.wasPreviouslyBurned)
        XCTAssertFalse(dispatchRes.wasVerifiedRecovery)

        let guardURL = CodexRefreshGuardStore.guardFileURL(homeDirectory: home.path)
        let dirMode = ((try fm.attributesOfItem(atPath: guardURL.deletingLastPathComponent().path)[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o777
        let fileMode = ((try fm.attributesOfItem(atPath: guardURL.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o777
        XCTAssertEqual(dirMode, 0o700)
        XCTAssertEqual(fileMode, 0o600)

        let rawText = try String(contentsOf: guardURL, encoding: .utf8)
        XCTAssertFalse(rawText.contains(rawRefresh))
        XCTAssertFalse(rawText.contains(rawAccess))

        guard case .loaded(let doc) = CodexRefreshGuardStore.load(homeDirectory: home.path) else {
            return XCTFail("Expected loaded guard document")
        }
        XCTAssertEqual(doc.schemaVersion, 1)
        XCTAssertEqual(doc.entriesByIdentity["workspace|user"]?.burnedChains, [chain])
        XCTAssertEqual(doc.entriesByIdentity["workspace|user"]?.unpersistedStop?.consumedTokenFingerprint, "fp-consumed-1")
        let preservedGuardData = try Data(contentsOf: guardURL)

        // Corrupt JSON fails closed.
        try Data("{corrupt".utf8).write(to: guardURL)
        guard case .corrupted = CodexRefreshGuardStore.load(homeDirectory: home.path) else {
            return XCTFail("Expected corrupted guard load")
        }

        // Symlinked guard file fails closed.
        let decoy = home.appendingPathComponent("decoy.json")
        try Data("{\"schemaVersion\":1,\"entriesByIdentity\":{}}".utf8).write(to: decoy)
        try fm.removeItem(at: guardURL)
        try fm.createSymbolicLink(at: guardURL, withDestinationURL: decoy)
        guard case .corrupted = CodexRefreshGuardStore.load(homeDirectory: home.path) else {
            return XCTFail("Expected symlinked guard to fail closed")
        }
        try fm.removeItem(at: guardURL)

        // Unwritable directory throws auth_persist_failed before POST.
        let supportDir = guardURL.deletingLastPathComponent()
        try? fm.removeItem(atPath: guardURL.path + ".lock")
        try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: supportDir.path)
        do {
            _ = try CodexRefreshGuardStore.recordInFlightDispatch(
                homeDirectory: home.path,
                identityKey: "workspace|user",
                chain: chain,
                consumedPath: consumedPath,
                consumedTokenFingerprint: "fp-consumed-1",
                credentialTokenFingerprints: ["fp-consumed-1"]
            )
            XCTFail("Expected unwritable guard directory to fail closed")
        } catch let error as ProviderError {
            XCTAssertEqual(error.code, "auth_persist_failed")
        }

        // Restore permissions and verify >64 burned chains use exact 128-bit archive (0% FP),
        // compact safely on verified recovery without losing old chains, and preserve other identities.
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: supportDir.path)
        try preservedGuardData.write(to: guardURL)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: guardURL.path)
        let firstChain = CodexRefreshGuardStore.BurnedChainRecord(
            refreshTokenDigest: CodexCredentialPolicy.tokenDigest("rt-cap-0"),
            accessTokenDigest: CodexCredentialPolicy.tokenDigest("at-cap-0"),
            accessTokenIssuedAt: 1_700_000_000
        )
        for i in 0..<(CodexRefreshGuardStore.maxBurnedChainsPerIdentity + 6) {
            let record = CodexRefreshGuardStore.BurnedChainRecord(
                refreshTokenDigest: CodexCredentialPolicy.tokenDigest("rt-cap-\(i)"),
                accessTokenDigest: CodexCredentialPolicy.tokenDigest("at-cap-\(i)"),
                accessTokenIssuedAt: 1_700_000_000 + Double(i)
            )
            let fp = "fp-cap-\(i)"
            let prev = try CodexRefreshGuardStore.recordInFlightDispatch(
                homeDirectory: home.path,
                identityKey: "cap|user",
                chain: record,
                consumedPath: consumedPath,
                consumedTokenFingerprint: fp,
                credentialTokenFingerprints: [fp]
            )
            CodexRefreshGuardStore.completePersistedRefresh(
                homeDirectory: home.path,
                identityKey: "cap|user",
                chain: record,
                didRotateRefreshToken: true,
                wasPreviouslyBurned: prev.wasPreviouslyBurned,
                consumedTokenFingerprint: fp
            )
        }
        guard case .loaded(let capDoc) = CodexRefreshGuardStore.load(homeDirectory: home.path),
              let capEntry = capDoc.entriesByIdentity["cap|user"] else {
            return XCTFail("Expected loaded cap guard entry")
        }
        XCTAssertEqual(capEntry.burnedChains.count, CodexRefreshGuardStore.maxBurnedChainsPerIdentity)
        XCTAssertEqual(capEntry.exactArchivedCount, 6)
        XCTAssertNil(capEntry.overflowFilter)
        XCTAssertFalse(capEntry.isCapacityExceeded)
        XCTAssertTrue(capEntry.matchesBurned(accessDigest: firstChain.accessTokenDigest, refreshDigest: nil))
        XCTAssertTrue(capEntry.matchesBurned(accessDigest: nil, refreshDigest: firstChain.refreshTokenDigest))
        for j in 0..<200 {
            XCTAssertFalse(capEntry.matchesBurned(
                accessDigest: CodexCredentialPolicy.tokenDigest("at-brand-new-\(j)"),
                refreshDigest: CodexCredentialPolicy.tokenDigest("rt-brand-new-\(j)")
            ))
        }

        let recoveredChain = CodexRefreshGuardStore.BurnedChainRecord(
            refreshTokenDigest: CodexCredentialPolicy.tokenDigest("rt-verified-new"),
            accessTokenDigest: CodexCredentialPolicy.tokenDigest("at-verified-new"),
            accessTokenIssuedAt: 1_800_000_000
        )
        try CodexRefreshGuardStore.completeVerifiedRecovery(
            homeDirectory: home.path,
            identityKey: "cap|user",
            verifiedChain: recoveredChain
        )
        guard case .loaded(let afterRec) = CodexRefreshGuardStore.load(homeDirectory: home.path),
              let recEntry = afterRec.entriesByIdentity["cap|user"] else {
            return XCTFail("Expected loaded guard after verified recovery")
        }
        XCTAssertTrue(recEntry.matchesBurned(accessDigest: firstChain.accessTokenDigest, refreshDigest: firstChain.refreshTokenDigest))
        XCTAssertFalse(recEntry.matchesBurned(
            accessDigest: recoveredChain.accessTokenDigest,
            refreshDigest: recoveredChain.refreshTokenDigest,
            accessIssuedAt: recoveredChain.accessTokenIssuedAt
        ))
        XCTAssertNotNil(afterRec.entriesByIdentity["workspace|user"])

        // §27.2: A refresh_token hitting overflowFilter.refreshDomain MUST NEVER be exempted by
        // verifiedRecoveryChains (even if a legacy guard JSON contains it), and completeVerifiedRecovery
        // must fail closed with refresh_token_reused.
        let compactedRT = CodexCredentialPolicy.tokenDigest("rt-compacted-old-unit")
        let mixedFreshAT = CodexCredentialPolicy.tokenDigest("at-mixed-fresh-unit")
        let atFPOnly = CodexCredentialPolicy.tokenDigest("at-only-fp-unit")
        let cleanRT = CodexCredentialPolicy.tokenDigest("rt-clean-fresh-unit")
        var syntheticFilter = CodexRefreshGuardStore.BurnedChainBloomFilter()
        syntheticFilter.insert(
            domain: CodexRefreshGuardStore.BurnedChainBloomFilter.refreshDomain,
            digest16: CodexRefreshGuardStore.ArchivedExactChainTable.digest16(fromHex: compactedRT)!
        )
        syntheticFilter.insert(
            domain: CodexRefreshGuardStore.BurnedChainBloomFilter.accessDomain,
            digest16: CodexRefreshGuardStore.ArchivedExactChainTable.digest16(fromHex: atFPOnly)!
        )
        let poisonedMixedChain = CodexRefreshGuardStore.BurnedChainRecord(
            refreshTokenDigest: compactedRT,
            accessTokenDigest: mixedFreshAT,
            accessTokenIssuedAt: 1_800_000_100
        )
        let accessOnlyFPChain = CodexRefreshGuardStore.BurnedChainRecord(
            refreshTokenDigest: cleanRT,
            accessTokenDigest: atFPOnly,
            accessTokenIssuedAt: 1_800_000_200
        )
        let fpUnitDoc = CodexRefreshGuardStore.Document(
            schemaVersion: 1,
            entriesByIdentity: [
                "mixedfp|user": CodexRefreshGuardStore.Entry(
                    burnedChains: [],
                    unpersistedStop: nil,
                    archivedExactChains: nil,
                    overflowFilter: syntheticFilter,
                    overflowEvictedCount: 1,
                    compactedIssuedAtFloor: 1_700_000_000,
                    capacityExceeded: false,
                    verifiedRecoveryChains: [poisonedMixedChain]
                )
            ]
        )
        let fpUnitData = try JSONEncoder().encode(fpUnitDoc)
        try CodexCredentialPolicy.writePrivateAuthData(fpUnitData, to: guardURL, homeDirectory: home.path)

        guard case .loaded(let loadedMixed) = CodexRefreshGuardStore.load(homeDirectory: home.path),
              let mixedEntry = loadedMixed.entriesByIdentity["mixedfp|user"] else {
            return XCTFail("Expected loaded guard for mixedfp|user")
        }
        XCTAssertFalse(mixedEntry.isVerifiedRecovery(accessDigest: mixedFreshAT, refreshDigest: compactedRT))
        XCTAssertTrue(mixedEntry.matchesBurned(
            accessDigest: mixedFreshAT,
            refreshDigest: compactedRT,
            credentialRefreshDigest: compactedRT,
            accessIssuedAt: 1_800_000_100
        ))
        XCTAssertTrue(mixedEntry.matchesBurned(
            accessDigest: nil,
            refreshDigest: compactedRT,
            credentialRefreshDigest: compactedRT,
            accessIssuedAt: 1_800_000_100
        ))
        XCTAssertThrowsError(
            try CodexRefreshGuardStore.completeVerifiedRecovery(
                homeDirectory: home.path,
                identityKey: "mixedfp|user",
                verifiedChain: poisonedMixedChain
            )
        ) { err in
            XCTAssertEqual((err as? ProviderError)?.code, "refresh_token_reused")
        }

        // Access-domain-only Bloom FP (clean refresh_token) fails closed before reconnect,
        // recovers via completeVerifiedRecovery, rolls back cleanly on pre-dispatch failure,
        // and stays blocked once evicted.
        XCTAssertTrue(mixedEntry.matchesBurned(
            accessDigest: atFPOnly,
            refreshDigest: cleanRT,
            credentialRefreshDigest: cleanRT,
            accessIssuedAt: 1_800_000_200
        ))
        try CodexRefreshGuardStore.completeVerifiedRecovery(
            homeDirectory: home.path,
            identityKey: "mixedfp|user",
            verifiedChain: accessOnlyFPChain
        )
        guard case .loaded(let afterAtRec) = CodexRefreshGuardStore.load(homeDirectory: home.path),
              let atRecEntry = afterAtRec.entriesByIdentity["mixedfp|user"] else {
            return XCTFail("Expected loaded guard after access-only FP recovery")
        }
        XCTAssertTrue(atRecEntry.isVerifiedRecovery(accessDigest: atFPOnly, refreshDigest: cleanRT))
        XCTAssertFalse(atRecEntry.matchesBurned(
            accessDigest: atFPOnly,
            refreshDigest: cleanRT,
            credentialRefreshDigest: cleanRT,
            accessIssuedAt: 1_800_000_200
        ))

        let atFPDispatch = try CodexRefreshGuardStore.recordInFlightDispatch(
            homeDirectory: home.path,
            identityKey: "mixedfp|user",
            chain: accessOnlyFPChain,
            consumedPath: consumedPath,
            consumedTokenFingerprint: "fp-at-only-1",
            credentialTokenFingerprints: ["fp-at-only-1"]
        )
        XCTAssertFalse(atFPDispatch.wasPreviouslyBurned)
        XCTAssertTrue(atFPDispatch.wasVerifiedRecovery)
        CodexRefreshGuardStore.rollbackInFlightDispatch(
            homeDirectory: home.path,
            identityKey: "mixedfp|user",
            chain: accessOnlyFPChain,
            consumedTokenFingerprint: "fp-at-only-1",
            wasPreviouslyBurned: atFPDispatch.wasPreviouslyBurned,
            wasVerifiedRecovery: atFPDispatch.wasVerifiedRecovery
        )
        guard case .loaded(let afterAtRollback) = CodexRefreshGuardStore.load(homeDirectory: home.path),
              let atRollbackEntry = afterAtRollback.entriesByIdentity["mixedfp|user"] else {
            return XCTFail("Expected loaded guard after access-only FP pre-dispatch rollback")
        }
        XCTAssertFalse(atRollbackEntry.burnedChains.contains(accessOnlyFPChain))
        XCTAssertTrue(atRollbackEntry.verifiedRecoveryChains.contains(accessOnlyFPChain))

        // §29.2: recordInFlightDispatch must atomically reject duplicate/concurrent dispatches
        // for the same refresh token (same identity, different access token, or unlinked path key)
        // without clobbering the first dispatch's guard state, while allowing unrelated tokens/identities.
        let atomicHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("codex-guard-atomic-\(UUID().uuidString)")
        try fm.createDirectory(at: atomicHome, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: atomicHome) }
        let chain1 = CodexRefreshGuardStore.BurnedChainRecord(
            refreshTokenDigest: CodexCredentialPolicy.tokenDigest("rt-atomic-shared-1"),
            accessTokenDigest: CodexCredentialPolicy.tokenDigest("at-atomic-1"),
            accessTokenIssuedAt: 1_800_000_000
        )
        let pathA = atomicHome.appendingPathComponent("a.json").path
        let pathB = atomicHome.appendingPathComponent("b.json").path
        _ = try CodexRefreshGuardStore.recordInFlightDispatch(
            homeDirectory: atomicHome.path,
            identityKey: "acctA|user",
            chain: chain1,
            consumedPath: pathA,
            consumedTokenFingerprint: "fp-a-1",
            credentialTokenFingerprints: ["fp-a-1"]
        )
        XCTAssertThrowsError(
            try CodexRefreshGuardStore.recordInFlightDispatch(
                homeDirectory: atomicHome.path,
                identityKey: "acctA|user",
                chain: chain1,
                consumedPath: pathB,
                consumedTokenFingerprint: "fp-b-1",
                credentialTokenFingerprints: ["fp-b-1"]
            )
        ) { err in
            XCTAssertEqual((err as? ProviderError)?.code, "refresh_token_reused")
        }
        let chain1DiffAT = CodexRefreshGuardStore.BurnedChainRecord(
            refreshTokenDigest: chain1.refreshTokenDigest,
            accessTokenDigest: CodexCredentialPolicy.tokenDigest("at-atomic-different"),
            accessTokenIssuedAt: 1_800_000_050
        )
        XCTAssertThrowsError(
            try CodexRefreshGuardStore.recordInFlightDispatch(
                homeDirectory: atomicHome.path,
                identityKey: "path:\(pathB)",
                chain: chain1DiffAT,
                consumedPath: pathB,
                consumedTokenFingerprint: "fp-b-diff",
                credentialTokenFingerprints: ["fp-b-diff"]
            )
        ) { err in
            XCTAssertEqual((err as? ProviderError)?.code, "refresh_token_reused")
        }
        guard case .loaded(let afterRejectDoc) = CodexRefreshGuardStore.load(homeDirectory: atomicHome.path) else {
            return XCTFail("Expected guard intact after duplicate dispatch rejection")
        }
        XCTAssertEqual(afterRejectDoc.entriesByIdentity["acctA|user"]?.unpersistedStop?.consumedPath, pathA)
        XCTAssertTrue(afterRejectDoc.matchesExactBurnedRefresh(refreshDigest: chain1.refreshTokenDigest))
        XCTAssertFalse(afterRejectDoc.matchesExactBurnedRefresh(refreshDigest: CodexCredentialPolicy.tokenDigest("rt-never-seen")))
        let chainOther = CodexRefreshGuardStore.BurnedChainRecord(
            refreshTokenDigest: CodexCredentialPolicy.tokenDigest("rt-atomic-other-2"),
            accessTokenDigest: CodexCredentialPolicy.tokenDigest("at-atomic-other-2"),
            accessTokenIssuedAt: 1_800_000_060
        )
        _ = try CodexRefreshGuardStore.recordInFlightDispatch(
            homeDirectory: atomicHome.path,
            identityKey: "acctB|user",
            chain: chainOther,
            consumedPath: pathB,
            consumedTokenFingerprint: "fp-other-2",
            credentialTokenFingerprints: ["fp-other-2"]
        )

        // §29.3: completeVerifiedRecovery must persist compaction AND throw refresh_token_reused
        // when the 128-chain compaction batch newly causes the recovered refresh token to hit overflowFilter.
        let compactHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("codex-guard-compact-fp-\(UUID().uuidString)")
        try fm.createDirectory(at: compactHome, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: compactHome) }
        var preFilter = CodexRefreshGuardStore.BurnedChainBloomFilter()
        for i in 0..<640 {
            let rtHex = CodexCredentialPolicy.tokenDigest("rt-unit-pre-\(i)")
            let atHex = CodexCredentialPolicy.tokenDigest("at-unit-pre-\(i)")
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
                refreshTokenDigest: CodexCredentialPolicy.tokenDigest("rt-unit-arch-\(i)"),
                accessTokenDigest: CodexCredentialPolicy.tokenDigest("at-unit-arch-\(i)"),
                accessTokenIssuedAt: 1_700_010_000 + Double(i)
            )
            archivedTable.append(rec, fallbackIssuedAt: 1_700_010_000)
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
        var postOnlyRefreshDigest: String?
        for k in 0..<50_000 {
            let candHex = CodexCredentialPolicy.tokenDigest("rt-unit-postcompact-fp-\(k)")
            if !preFilter.mightContain(domain: CodexRefreshGuardStore.BurnedChainBloomFilter.refreshDomain, digestHex: candHex),
               postFilter.mightContain(domain: CodexRefreshGuardStore.BurnedChainBloomFilter.refreshDomain, digestHex: candHex) {
                postOnlyRefreshDigest = candHex
                break
            }
        }
        let targetPostFP = try XCTUnwrap(postOnlyRefreshDigest)
        let compactDoc = CodexRefreshGuardStore.Document(
            schemaVersion: 1,
            entriesByIdentity: [
                "compactfp|user": CodexRefreshGuardStore.Entry(
                    burnedChains: [],
                    unpersistedStop: nil,
                    archivedExactChains: archivedTable,
                    overflowFilter: preFilter,
                    overflowEvictedCount: 640,
                    compactedIssuedAtFloor: 1_700_005_000,
                    capacityExceeded: true,
                    verifiedRecoveryChains: []
                )
            ]
        )
        let compactGuardURL = CodexRefreshGuardStore.guardFileURL(homeDirectory: compactHome.path)
        try fm.createDirectory(at: compactGuardURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try CodexCredentialPolicy.writePrivateAuthData(
            try JSONEncoder().encode(compactDoc),
            to: compactGuardURL,
            homeDirectory: compactHome.path
        )
        let postFPChain = CodexRefreshGuardStore.BurnedChainRecord(
            refreshTokenDigest: targetPostFP,
            accessTokenDigest: CodexCredentialPolicy.tokenDigest("at-unit-postcompact-fp"),
            accessTokenIssuedAt: 1_800_000_500
        )
        XCTAssertThrowsError(
            try CodexRefreshGuardStore.completeVerifiedRecovery(
                homeDirectory: compactHome.path,
                identityKey: "compactfp|user",
                verifiedChain: postFPChain
            )
        ) { err in
            XCTAssertEqual((err as? ProviderError)?.code, "refresh_token_reused")
        }
        guard case .loaded(let afterCompactDoc) = CodexRefreshGuardStore.load(homeDirectory: compactHome.path),
              let afterCompactEntry = afterCompactDoc.entriesByIdentity["compactfp|user"] else {
            return XCTFail("Expected compacted guard persisted even when post-compaction FP throws")
        }
        XCTAssertEqual(afterCompactEntry.overflowEvictedCount, 640 + CodexRefreshGuardStore.compactionBatchSize)
        XCTAssertFalse(afterCompactEntry.isCapacityExceeded)
        XCTAssertFalse(afterCompactEntry.verifiedRecoveryChains.contains(postFPChain))
        XCTAssertTrue(afterCompactEntry.matchesBurned(
            accessDigest: postFPChain.accessTokenDigest,
            refreshDigest: postFPChain.refreshTokenDigest,
            credentialRefreshDigest: postFPChain.refreshTokenDigest,
            accessIssuedAt: postFPChain.accessTokenIssuedAt
        ))
        XCTAssertTrue(afterCompactEntry.matchesBurned(
            accessDigest: nil,
            refreshDigest: CodexCredentialPolicy.tokenDigest("rt-unit-arch-0")
        ))

        // §31.2 #1: completeVerifiedRecovery must enforce compactedIssuedAtFloor AFTER compaction
        // (even if candidate.iat > floor_before, once compaction raises floor_after >= candidate.iat),
        // and entry.isVerifiedRecovery/matchesBurned must also reject below-floor legacy recovery entries.
        let floorHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("codex-guard-s31-floor-\(UUID().uuidString)")
        try fm.createDirectory(at: floorHome, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: floorHome) }
        var floorArchive = CodexRefreshGuardStore.ArchivedExactChainTable()
        for i in 0..<CodexRefreshGuardStore.maxArchivedExactChainsPerIdentity {
            let issuedAt: Double = i < CodexRefreshGuardStore.compactionBatchSize ? 200 : 120
            let rec = CodexRefreshGuardStore.BurnedChainRecord(
                refreshTokenDigest: CodexCredentialPolicy.tokenDigest("rt-s31-floor-arch-\(i)"),
                accessTokenDigest: CodexCredentialPolicy.tokenDigest("at-s31-floor-arch-\(i)"),
                accessTokenIssuedAt: issuedAt
            )
            floorArchive.append(rec, fallbackIssuedAt: issuedAt)
        }
        let staleCandidate = CodexRefreshGuardStore.BurnedChainRecord(
            refreshTokenDigest: CodexCredentialPolicy.tokenDigest("rt-s31-floor-cand-150"),
            accessTokenDigest: CodexCredentialPolicy.tokenDigest("at-s31-floor-cand-150"),
            accessTokenIssuedAt: 150
        )
        let floorDoc = CodexRefreshGuardStore.Document(
            schemaVersion: 1,
            entriesByIdentity: [
                "floor|user": CodexRefreshGuardStore.Entry(
                    burnedChains: [],
                    unpersistedStops: [],
                    archivedExactChains: floorArchive,
                    overflowFilter: nil,
                    overflowEvictedCount: 0,
                    compactedIssuedAtFloor: 100,
                    capacityExceeded: true,
                    verifiedRecoveryChains: [staleCandidate]
                )
            ]
        )
        let floorGuardURL = CodexRefreshGuardStore.guardFileURL(homeDirectory: floorHome.path)
        try fm.createDirectory(at: floorGuardURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try CodexCredentialPolicy.writePrivateAuthData(
            try JSONEncoder().encode(floorDoc),
            to: floorGuardURL,
            homeDirectory: floorHome.path
        )
        XCTAssertThrowsError(
            try CodexRefreshGuardStore.completeVerifiedRecovery(
                homeDirectory: floorHome.path,
                identityKey: "floor|user",
                verifiedChain: staleCandidate
            )
        ) { err in
            XCTAssertEqual((err as? ProviderError)?.code, "refresh_token_reused")
        }
        guard case .loaded(let afterFloorDoc) = CodexRefreshGuardStore.load(homeDirectory: floorHome.path),
              let afterFloorEntry = afterFloorDoc.entriesByIdentity["floor|user"] else {
            return XCTFail("Expected compacted guard persisted on post-compaction floor rejection")
        }
        XCTAssertEqual(afterFloorEntry.compactedIssuedAtFloor, 200)
        XCTAssertFalse(afterFloorEntry.isCapacityExceeded)
        XCTAssertFalse(afterFloorEntry.isVerifiedRecovery(
            accessDigest: staleCandidate.accessTokenDigest,
            refreshDigest: staleCandidate.refreshTokenDigest
        ))
        XCTAssertTrue(afterFloorEntry.matchesBurned(
            accessDigest: staleCandidate.accessTokenDigest,
            refreshDigest: staleCandidate.refreshTokenDigest,
            credentialRefreshDigest: staleCandidate.refreshTokenDigest,
            accessIssuedAt: 150
        ))
        // Legacy guard JSON with stale below-floor record in verifiedRecoveryChains still fails closed.
        let legacyPoisonedFloorEntry = CodexRefreshGuardStore.Entry(
            compactedIssuedAtFloor: 200,
            verifiedRecoveryChains: [staleCandidate]
        )
        XCTAssertFalse(legacyPoisonedFloorEntry.isVerifiedRecovery(
            accessDigest: staleCandidate.accessTokenDigest,
            refreshDigest: staleCandidate.refreshTokenDigest
        ))
        XCTAssertTrue(legacyPoisonedFloorEntry.matchesBurned(
            accessDigest: staleCandidate.accessTokenDigest,
            refreshDigest: staleCandidate.refreshTokenDigest,
            credentialRefreshDigest: staleCandidate.refreshTokenDigest,
            accessIssuedAt: 150
        ))
        let freshAboveFloor = CodexRefreshGuardStore.BurnedChainRecord(
            refreshTokenDigest: CodexCredentialPolicy.tokenDigest("rt-s31-floor-cand-250"),
            accessTokenDigest: CodexCredentialPolicy.tokenDigest("at-s31-floor-cand-250"),
            accessTokenIssuedAt: 250
        )
        try CodexRefreshGuardStore.completeVerifiedRecovery(
            homeDirectory: floorHome.path,
            identityKey: "floor|user",
            verifiedChain: freshAboveFloor
        )
        guard case .loaded(let afterCleanFloorDoc) = CodexRefreshGuardStore.load(homeDirectory: floorHome.path),
              let afterCleanFloorEntry = afterCleanFloorDoc.entriesByIdentity["floor|user"] else {
            return XCTFail("Expected guard after clean above-floor recovery")
        }
        XCTAssertTrue(afterCleanFloorEntry.isVerifiedRecovery(
            accessDigest: freshAboveFloor.accessTokenDigest,
            refreshDigest: freshAboveFloor.refreshTokenDigest
        ))
        XCTAssertFalse(afterCleanFloorEntry.matchesBurned(
            accessDigest: freshAboveFloor.accessTokenDigest,
            refreshDigest: freshAboveFloor.refreshTokenDigest,
            credentialRefreshDigest: freshAboveFloor.refreshTokenDigest,
            accessIssuedAt: 250
        ))

        // §31.2 #2: Independent credentials on the same account preserve separate unpersistedStops
        // by `(consumedPath, consumedTokenFingerprint)`, plus backward-compatible legacy JSON decode.
        let stopsHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("codex-guard-s31-stops-\(UUID().uuidString)")
        try fm.createDirectory(at: stopsHome, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stopsHome) }
        let stopFileA = stopsHome.appendingPathComponent("auth-a.json")
        let stopFileB = stopsHome.appendingPathComponent("auth-b.json")
        let dataA = Data("{\"tokens\":{\"access_token\":\"at-stop-a\",\"refresh_token\":\"rt-stop-a\"}}".utf8)
        let dataB = Data("{\"tokens\":{\"access_token\":\"at-stop-b\",\"refresh_token\":\"rt-stop-b\"}}".utf8)
        try dataA.write(to: stopFileA)
        try dataB.write(to: stopFileB)
        let fpA = try XCTUnwrap(CodexCredentialPolicy.credentialTokenFingerprint(data: dataA))
        let fpB = try XCTUnwrap(CodexCredentialPolicy.credentialTokenFingerprint(data: dataB))
        let chainStopA = CodexRefreshGuardStore.BurnedChainRecord(
            refreshTokenDigest: CodexCredentialPolicy.tokenDigest("rt-stop-a"),
            accessTokenDigest: CodexCredentialPolicy.tokenDigest("at-stop-a"),
            accessTokenIssuedAt: 1_800_000_000
        )
        let chainStopB = CodexRefreshGuardStore.BurnedChainRecord(
            refreshTokenDigest: CodexCredentialPolicy.tokenDigest("rt-stop-b"),
            accessTokenDigest: CodexCredentialPolicy.tokenDigest("at-stop-b"),
            accessTokenIssuedAt: 1_800_000_100
        )
        CodexRefreshGuardStore.updateUnpersistedStop(
            homeDirectory: stopsHome.path,
            identityKey: "same|user",
            consumedPath: stopFileA.path,
            consumedTokenFingerprint: fpA,
            credentialTokenFingerprints: [fpA],
            burnedChain: chainStopA,
            errorCode: "auth_persist_failed",
            errorMessage: "A unresolved stop",
            suppressCacheProjection: false
        )
        _ = try CodexRefreshGuardStore.recordInFlightDispatch(
            homeDirectory: stopsHome.path,
            identityKey: "same|user",
            chain: chainStopB,
            consumedPath: stopFileB.path,
            consumedTokenFingerprint: fpB,
            credentialTokenFingerprints: [fpB]
        )
        guard case .loaded(let midDoc) = CodexRefreshGuardStore.load(homeDirectory: stopsHome.path),
              let midEntry = midDoc.entriesByIdentity["same|user"] else {
            return XCTFail("Expected both stops present during B dispatch")
        }
        XCTAssertEqual(midEntry.unpersistedStops.count, 2)
        CodexRefreshGuardStore.completePersistedRefresh(
            homeDirectory: stopsHome.path,
            identityKey: "same|user",
            chain: chainStopB,
            didRotateRefreshToken: true,
            wasPreviouslyBurned: false,
            consumedPath: stopFileB.path,
            consumedTokenFingerprint: fpB
        )
        CodexRefreshGuardStore.clearUnpersistedStopIfConsumedChanged(
            homeDirectory: stopsHome.path,
            identityKey: "same|user"
        )
        guard case .loaded(let afterBDoc) = CodexRefreshGuardStore.load(homeDirectory: stopsHome.path),
              let afterBEntry = afterBDoc.entriesByIdentity["same|user"] else {
            return XCTFail("Expected stopA preserved after B completes")
        }
        XCTAssertEqual(afterBEntry.unpersistedStops.count, 1)
        XCTAssertEqual(afterBEntry.unpersistedStops.first?.consumedTokenFingerprint, fpA)
        XCTAssertEqual(afterBEntry.unpersistedStops.first?.suppressCacheProjection, false)

        // Changing A on disk allows clearUnpersistedStopIfConsumedChanged to clean up stopA.
        try Data("{\"tokens\":{\"access_token\":\"at-stop-a2\",\"refresh_token\":\"rt-stop-a2\"}}".utf8).write(to: stopFileA)
        CodexRefreshGuardStore.clearUnpersistedStopIfConsumedChanged(
            homeDirectory: stopsHome.path,
            identityKey: "same|user"
        )
        guard case .loaded(let afterAChangedDoc) = CodexRefreshGuardStore.load(homeDirectory: stopsHome.path),
              let afterAChangedEntry = afterAChangedDoc.entriesByIdentity["same|user"] else {
            return XCTFail("Expected entry retained for burnedChain history")
        }
        XCTAssertTrue(afterAChangedEntry.unpersistedStops.isEmpty)

        // Legacy singular `unpersistedStop` JSON decodes cleanly into `unpersistedStops`.
        let legacyJSON = """
        {
          "schemaVersion": 1,
          "entriesByIdentity": {
            "legacy|user": {
              "burnedChains": [],
              "unpersistedStop": {
                "consumedPath": "/tmp/legacy.json",
                "consumedTokenFingerprint": "fp-legacy-1",
                "credentialTokenFingerprints": ["fp-legacy-1"],
                "errorCode": "auth_persist_failed",
                "errorMessage": "legacy",
                "suppressCacheProjection": false
              }
            }
          }
        }
        """
        let decodedLegacy = try JSONDecoder().decode(CodexRefreshGuardStore.Document.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decodedLegacy.entriesByIdentity["legacy|user"]?.unpersistedStops.count, 1)
        XCTAssertEqual(decodedLegacy.entriesByIdentity["legacy|user"]?.unpersistedStops.first?.consumedTokenFingerprint, "fp-legacy-1")

        // §33.2 #1: Full 32-stop identity ledger rejects a 33rd new source pre-dispatch without
        // evicting any active unresolved stop; replacing a failed source frees 1 slot cleanly.
        let capStopsHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("codex-guard-s33-stopcap-\(UUID().uuidString)")
        try fm.createDirectory(at: capStopsHome, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: capStopsHome) }
        var capFiles: [URL] = []
        var capFPs: [String] = []
        for i in 0..<CodexRefreshGuardStore.maxUnpersistedStopsPerIdentity {
            let f = capStopsHome.appendingPathComponent("s33-cap-\(i).json")
            let d = Data("{\"tokens\":{\"access_token\":\"at-s33-cap-\(i)\",\"refresh_token\":\"rt-s33-cap-\(i)\"}}".utf8)
            try d.write(to: f)
            let fp = try XCTUnwrap(CodexCredentialPolicy.credentialTokenFingerprint(data: d))
            let c = CodexRefreshGuardStore.BurnedChainRecord(
                refreshTokenDigest: CodexCredentialPolicy.tokenDigest("rt-s33-cap-\(i)"),
                accessTokenDigest: CodexCredentialPolicy.tokenDigest("at-s33-cap-\(i)"),
                accessTokenIssuedAt: 1_800_000_000 + Double(i)
            )
            _ = try CodexRefreshGuardStore.recordInFlightDispatch(
                homeDirectory: capStopsHome.path,
                identityKey: "cap32|user",
                chain: c,
                consumedPath: f.path,
                consumedTokenFingerprint: fp,
                credentialTokenFingerprints: [fp]
            )
            capFiles.append(f)
            capFPs.append(fp)
        }
        let file33 = capStopsHome.appendingPathComponent("s33-cap-32.json")
        let data33 = Data("{\"tokens\":{\"access_token\":\"at-s33-cap-32\",\"refresh_token\":\"rt-s33-cap-32\"}}".utf8)
        try data33.write(to: file33)
        let fp33 = try XCTUnwrap(CodexCredentialPolicy.credentialTokenFingerprint(data: data33))
        let chain33 = CodexRefreshGuardStore.BurnedChainRecord(
            refreshTokenDigest: CodexCredentialPolicy.tokenDigest("rt-s33-cap-32"),
            accessTokenDigest: CodexCredentialPolicy.tokenDigest("at-s33-cap-32"),
            accessTokenIssuedAt: 1_800_001_000
        )
        XCTAssertThrowsError(
            try CodexRefreshGuardStore.recordInFlightDispatch(
                homeDirectory: capStopsHome.path,
                identityKey: "cap32|user",
                chain: chain33,
                consumedPath: file33.path,
                consumedTokenFingerprint: fp33,
                credentialTokenFingerprints: [fp33]
            )
        ) { err in
            XCTAssertEqual((err as? ProviderError)?.code, "auth_persist_failed")
        }
        guard case .loaded(let afterReject33) = CodexRefreshGuardStore.load(homeDirectory: capStopsHome.path),
              let entryReject33 = afterReject33.entriesByIdentity["cap32|user"] else {
            return XCTFail("Expected guard intact after 33rd stop capacity rejection")
        }
        XCTAssertEqual(entryReject33.unpersistedStops.count, CodexRefreshGuardStore.maxUnpersistedStopsPerIdentity)
        XCTAssertEqual(entryReject33.evaluateUnpersistedStops(credentialPath: capFiles[0].path).matched?.consumedTokenFingerprint, capFPs[0])
        XCTAssertFalse(entryReject33.matchesExactBurned(accessDigest: chain33.accessTokenDigest, refreshDigest: chain33.refreshTokenDigest))
        // Post-dispatch updateUnpersistedStop on an existing slot keeps all 32 stops intact (zero eviction),
        // and even an unreserved post-dispatch update never drops stop #0.
        CodexRefreshGuardStore.updateUnpersistedStop(
            homeDirectory: capStopsHome.path,
            identityKey: "cap32|user",
            consumedPath: capFiles[0].path,
            consumedTokenFingerprint: capFPs[0],
            credentialTokenFingerprints: [capFPs[0]],
            burnedChain: nil,
            errorCode: "auth_persist_failed",
            errorMessage: "Updated stop 0",
            suppressCacheProjection: false
        )
        CodexRefreshGuardStore.updateUnpersistedStop(
            homeDirectory: capStopsHome.path,
            identityKey: "cap32|user",
            consumedPath: file33.path,
            consumedTokenFingerprint: fp33,
            credentialTokenFingerprints: [fp33],
            burnedChain: nil,
            errorCode: "auth_persist_failed",
            errorMessage: "Unreserved post-dispatch fallback",
            suppressCacheProjection: false
        )
        guard case .loaded(let afterPostUpdate) = CodexRefreshGuardStore.load(homeDirectory: capStopsHome.path),
              let postUpdateEntry = afterPostUpdate.entriesByIdentity["cap32|user"] else {
            return XCTFail("Expected guard after post-dispatch updates")
        }
        XCTAssertEqual(postUpdateEntry.evaluateUnpersistedStops(credentialPath: capFiles[0].path).matched?.consumedTokenFingerprint, capFPs[0])
        CodexRefreshGuardStore.clearUnpersistedStop(
            homeDirectory: capStopsHome.path,
            identityKey: "cap32|user",
            consumedPath: file33.path,
            consumedTokenFingerprint: fp33,
            requireConfirmedConsumedChange: false
        )
        // Control: genuinely replacing source #31 frees 1 slot so source #32 can dispatch and complete.
        try Data("{\"tokens\":{\"access_token\":\"at-s33-cap-31-replaced\",\"refresh_token\":\"rt-s33-cap-31-replaced\"}}".utf8)
            .write(to: capFiles[31])
        let res33 = try CodexRefreshGuardStore.recordInFlightDispatch(
            homeDirectory: capStopsHome.path,
            identityKey: "cap32|user",
            chain: chain33,
            consumedPath: file33.path,
            consumedTokenFingerprint: fp33,
            credentialTokenFingerprints: [fp33]
        )
        CodexRefreshGuardStore.completePersistedRefresh(
            homeDirectory: capStopsHome.path,
            identityKey: "cap32|user",
            chain: chain33,
            didRotateRefreshToken: true,
            wasPreviouslyBurned: res33.wasPreviouslyBurned,
            consumedPath: file33.path,
            consumedTokenFingerprint: fp33
        )
        guard case .loaded(let afterFreeSlot) = CodexRefreshGuardStore.load(homeDirectory: capStopsHome.path),
              let freeSlotEntry = afterFreeSlot.entriesByIdentity["cap32|user"] else {
            return XCTFail("Expected guard after freeing slot 31")
        }
        XCTAssertEqual(freeSlotEntry.unpersistedStops.count, 31)
        XCTAssertEqual(freeSlotEntry.evaluateUnpersistedStops(credentialPath: capFiles[0].path).matched?.consumedTokenFingerprint, capFPs[0])

        // §33.2 #2: Temporarily missing, corrupt, or chmod-000 unreadable auth files never mark
        // unresolved stops stale or allow cleanup to drop them before genuine credential replacement.
        let unreadableHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("codex-guard-s33-unreadable-\(UUID().uuidString)")
        try fm.createDirectory(at: unreadableHome, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: unreadableHome) }
        let fileUA = unreadableHome.appendingPathComponent("auth-a.json")
        let fileUB = unreadableHome.appendingPathComponent("auth-b.json")
        let fileUC = unreadableHome.appendingPathComponent("auth-c.json")
        let dataUA = Data("{\"tokens\":{\"access_token\":\"at-u-a\",\"refresh_token\":\"rt-u-a\"}}".utf8)
        let dataUB = Data("{\"tokens\":{\"access_token\":\"at-u-b\",\"refresh_token\":\"rt-u-b\"}}".utf8)
        let dataUC = Data("{\"tokens\":{\"access_token\":\"at-u-c\",\"refresh_token\":\"rt-u-c\"}}".utf8)
        try dataUA.write(to: fileUA)
        try dataUB.write(to: fileUB)
        try dataUC.write(to: fileUC)
        defer { try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileUA.path) }
        let fpUA = try XCTUnwrap(CodexCredentialPolicy.credentialTokenFingerprint(data: dataUA))
        let fpUC = try XCTUnwrap(CodexCredentialPolicy.credentialTokenFingerprint(data: dataUC))
        let stopRecordUA = CodexRefreshGuardStore.UnpersistedStopRecord(
            consumedPath: fileUA.path,
            consumedTokenFingerprint: fpUA,
            credentialTokenFingerprints: [fpUA],
            errorCode: "auth_persist_failed",
            errorMessage: "UA stop",
            suppressCacheProjection: false
        )
        CodexRefreshGuardStore.updateUnpersistedStop(
            homeDirectory: unreadableHome.path,
            identityKey: "unreadable|user",
            consumedPath: fileUA.path,
            consumedTokenFingerprint: fpUA,
            credentialTokenFingerprints: [fpUA],
            burnedChain: nil,
            errorCode: "auth_persist_failed",
            errorMessage: "UA stop",
            suppressCacheProjection: false
        )
        CodexRefreshGuardStore.updateUnpersistedStop(
            homeDirectory: unreadableHome.path,
            identityKey: "unreadable|user",
            consumedPath: fileUC.path,
            consumedTokenFingerprint: fpUC,
            credentialTokenFingerprints: [fpUC],
            burnedChain: nil,
            errorCode: "auth_persist_failed",
            errorMessage: "UC stop",
            suppressCacheProjection: false
        )
        let movedUA = unreadableHome.appendingPathComponent("auth-a.aside")
        try fm.moveItem(at: fileUA, to: movedUA)
        XCTAssertEqual(CodexRefreshGuardStore.matchUnpersistedStop(stopRecordUA, credentialPath: fileUA.path), .matched)
        XCTAssertEqual(CodexRefreshGuardStore.matchUnpersistedStop(stopRecordUA, credentialPath: fileUB.path), .distinctCredentialChanged)
        CodexRefreshGuardStore.clearUnpersistedStopIfConsumedChanged(homeDirectory: unreadableHome.path, identityKey: "unreadable|user")
        CodexRefreshGuardStore.clearUnpersistedStop(
            homeDirectory: unreadableHome.path,
            identityKey: "unreadable|user",
            consumedPath: fileUA.path,
            consumedTokenFingerprint: fpUA
        )
        try CodexRefreshGuardStore.completeVerifiedRecovery(
            homeDirectory: unreadableHome.path,
            identityKey: "unreadable|user",
            verifiedChain: CodexRefreshGuardStore.BurnedChainRecord(
                refreshTokenDigest: CodexCredentialPolicy.tokenDigest("rt-u-b"),
                accessTokenDigest: CodexCredentialPolicy.tokenDigest("at-u-b"),
                accessTokenIssuedAt: 1_800_000_900
            )
        )
        try Data("{corrupt".utf8).write(to: fileUA)
        XCTAssertEqual(CodexRefreshGuardStore.matchUnpersistedStop(stopRecordUA, credentialPath: fileUA.path), .matched)
        CodexRefreshGuardStore.clearUnpersistedStopIfConsumedChanged(homeDirectory: unreadableHome.path, identityKey: "unreadable|user")
        try dataUA.write(to: fileUA)
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: fileUA.path)
        XCTAssertEqual(CodexRefreshGuardStore.matchUnpersistedStop(stopRecordUA, credentialPath: fileUA.path), .matched)
        CodexRefreshGuardStore.clearUnpersistedStopIfConsumedChanged(homeDirectory: unreadableHome.path, identityKey: "unreadable|user")
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileUA.path)
        try dataUA.write(to: fileUA)
        guard case .loaded(let afterRestoreDoc) = CodexRefreshGuardStore.load(homeDirectory: unreadableHome.path),
              let afterRestoreEntry = afterRestoreDoc.entriesByIdentity["unreadable|user"] else {
            return XCTFail("Expected stops retained across unreadable states")
        }
        XCTAssertEqual(afterRestoreEntry.unpersistedStops.count, 2)
        XCTAssertEqual(afterRestoreEntry.evaluateUnpersistedStops(credentialPath: fileUA.path).matched?.consumedTokenFingerprint, fpUA)

        // Control: replacing auth-a with genuinely new valid credentials clears ONLY stop A.
        try Data("{\"tokens\":{\"access_token\":\"at-u-a-new\",\"refresh_token\":\"rt-u-a-new\"}}".utf8).write(to: fileUA)
        CodexRefreshGuardStore.clearUnpersistedStopIfConsumedChanged(homeDirectory: unreadableHome.path, identityKey: "unreadable|user")
        guard case .loaded(let afterReplaceUADoc) = CodexRefreshGuardStore.load(homeDirectory: unreadableHome.path),
              let afterReplaceUAEntry = afterReplaceUADoc.entriesByIdentity["unreadable|user"] else {
            return XCTFail("Expected stop C retained when only stop A was replaced")
        }
        XCTAssertEqual(afterReplaceUAEntry.unpersistedStops.count, 1)
        XCTAssertEqual(afterReplaceUAEntry.unpersistedStops.first?.consumedTokenFingerprint, fpUC)

        // §35.2: Auxiliary-only valid JSON (`id_token`-only / `refresh_token`-only / whitespace access_token)
        // returns nil from `credentialTokenFingerprint` matching `CodexProvider` (`missing_tokens`) and preserves
        // active stops; moving identical effective tokens across nested/top-level/camelCase/id_token-edited
        // layouts produces identical `"v2:"` fingerprints and preserves stops; legacy pre-v2 positional
        // persisted stops remain backward-compatible while only genuine new credentials clear ONLY that source.
        let s35Home = FileManager.default.temporaryDirectory
            .appendingPathComponent("codex-guard-s35-\(UUID().uuidString)")
        try fm.createDirectory(at: s35Home, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: s35Home) }
        let fileS35A = s35Home.appendingPathComponent("auth-s35-a.json")
        let fileS35C = s35Home.appendingPathComponent("auth-s35-c.json")
        let dataS35A = Data("""
        {"auth_mode":"chatgpt","tokens":{"access_token":"at-s35-a","refresh_token":"rt-s35-a","id_token":"id-s35-a","account_id":"acct-s35"}}
        """.utf8)
        let dataS35C = Data("""
        {"auth_mode":"chatgpt","tokens":{"access_token":"at-s35-c","refresh_token":"rt-s35-c","id_token":"id-s35-c","account_id":"acct-s35"}}
        """.utf8)
        try dataS35A.write(to: fileS35A)
        try dataS35C.write(to: fileS35C)

        // 1. Partial/unauthenticated JSON returns nil fingerprint matching CodexProvider `missing_tokens`.
        let idOnlyData = Data(#"{"tokens":{"id_token":"id-only-value","account_id":"acct-s35"}}"#.utf8)
        let refreshOnlyData = Data(#"{"tokens":{"refresh_token":"rt-only-value"}}"#.utf8)
        let blankAccessData = Data(#"{"tokens":{"access_token":"   ","refresh_token":"rt-blank","id_token":"id-blank"}}"#.utf8)
        XCTAssertNil(CodexCredentialPolicy.credentialTokenFingerprint(data: idOnlyData))
        XCTAssertNil(CodexCredentialPolicy.credentialTokenFingerprint(data: refreshOnlyData))
        XCTAssertNil(CodexCredentialPolicy.credentialTokenFingerprint(data: blankAccessData))
        let providerS35 = CodexProvider(homeDirectory: s35Home.path, timeoutSeconds: 2)
        try idOnlyData.write(to: fileS35A)
        XCTAssertThrowsError(try providerS35.loadCredentials(from: fileS35A.path)) { err in
            XCTAssertEqual((err as? ProviderError)?.code, "missing_tokens")
        }
        try dataS35A.write(to: fileS35A)

        // 2. Canonical "v2:" fingerprint is invariant across nested, flat, camelCase, and id_token-edited layouts.
        let fpS35A = try XCTUnwrap(CodexCredentialPolicy.credentialTokenFingerprint(data: dataS35A))
        XCTAssertTrue(fpS35A.hasPrefix(CodexCredentialPolicy.effectiveTokenFingerprintPrefix))
        let flatSameData = Data("""
        {"auth_mode":"chatgpt","access_token":"at-s35-a","refresh_token":"rt-s35-a","id_token":"id-s35-a","account_id":"acct-s35"}
        """.utf8)
        let camelSameData = Data("""
        {"accessToken":"at-s35-a","refreshToken":"rt-s35-a","idToken":"id-s35-a-renamed"}
        """.utf8)
        let idStrippedSameData = Data("""
        {"tokens":{"access_token":"at-s35-a","refresh_token":"rt-s35-a"}}
        """.utf8)
        XCTAssertEqual(CodexCredentialPolicy.credentialTokenFingerprint(data: flatSameData), fpS35A)
        XCTAssertEqual(CodexCredentialPolicy.credentialTokenFingerprint(data: camelSameData), fpS35A)
        XCTAssertEqual(CodexCredentialPolicy.credentialTokenFingerprint(data: idStrippedSameData), fpS35A)

        // 3. Unrecognized future version prefix fails closed (`isConfirmedConsumedFileChanged == false`).
        XCTAssertFalse(CodexRefreshGuardStore.isConfirmedConsumedFileChanged(path: fileS35A.path, expectedFingerprint: "v99:future"))

        // 4. Active stops (both v2: and legacy pre-v2 positional) survive id_token-only and format-only rewrites
        // across matchUnpersistedStop, clearUnpersistedStop, clearUnpersistedStopIfConsumedChanged, and completeVerifiedRecovery.
        let fpS35C = try XCTUnwrap(CodexCredentialPolicy.credentialTokenFingerprint(data: dataS35C))
        let chainS35A = CodexRefreshGuardStore.BurnedChainRecord(
            refreshTokenDigest: CodexCredentialPolicy.tokenDigest("rt-s35-a"),
            accessTokenDigest: CodexCredentialPolicy.tokenDigest("at-s35-a"),
            accessTokenIssuedAt: 1_800_002_000
        )
        let stopS35A = CodexRefreshGuardStore.UnpersistedStopRecord(
            consumedPath: fileS35A.path,
            consumedTokenFingerprint: fpS35A,
            credentialTokenFingerprints: [fpS35A],
            errorCode: "auth_persist_failed",
            errorMessage: "S35 A stop",
            suppressCacheProjection: false
        )
        CodexRefreshGuardStore.updateUnpersistedStop(
            homeDirectory: s35Home.path,
            identityKey: "s35|user",
            consumedPath: fileS35A.path,
            consumedTokenFingerprint: fpS35A,
            credentialTokenFingerprints: [fpS35A],
            burnedChain: chainS35A,
            errorCode: "auth_persist_failed",
            errorMessage: "S35 A stop",
            suppressCacheProjection: false
        )
        CodexRefreshGuardStore.updateUnpersistedStop(
            homeDirectory: s35Home.path,
            identityKey: "s35|user",
            consumedPath: fileS35C.path,
            consumedTokenFingerprint: fpS35C,
            credentialTokenFingerprints: [fpS35C],
            burnedChain: nil,
            errorCode: "auth_persist_failed",
            errorMessage: "S35 C stop",
            suppressCacheProjection: false
        )
        for intermediateData in [idOnlyData, refreshOnlyData, flatSameData, idStrippedSameData] {
            try intermediateData.write(to: fileS35A)
            XCTAssertFalse(CodexRefreshGuardStore.isConfirmedConsumedFileChanged(path: fileS35A.path, expectedFingerprint: fpS35A))
            XCTAssertEqual(CodexRefreshGuardStore.matchUnpersistedStop(stopS35A, credentialPath: fileS35A.path), .matched)
            CodexRefreshGuardStore.clearUnpersistedStop(
                homeDirectory: s35Home.path,
                identityKey: "s35|user",
                consumedPath: fileS35A.path,
                consumedTokenFingerprint: fpS35A
            )
            CodexRefreshGuardStore.clearUnpersistedStopIfConsumedChanged(homeDirectory: s35Home.path, identityKey: "s35|user")
            try CodexRefreshGuardStore.completeVerifiedRecovery(
                homeDirectory: s35Home.path,
                identityKey: "s35|user",
                verifiedChain: CodexRefreshGuardStore.BurnedChainRecord(
                    refreshTokenDigest: CodexCredentialPolicy.tokenDigest("rt-s35-b"),
                    accessTokenDigest: CodexCredentialPolicy.tokenDigest("at-s35-b"),
                    accessTokenIssuedAt: 1_800_002_500
                )
            )
        }
        try dataS35A.write(to: fileS35A)
        guard case .loaded(let afterV2IntermediateDoc) = CodexRefreshGuardStore.load(homeDirectory: s35Home.path),
              let afterV2IntermediateEntry = afterV2IntermediateDoc.entriesByIdentity["s35|user"] else {
            return XCTFail("Expected S35 guard intact after id_token-only / layout-only edits")
        }
        XCTAssertEqual(afterV2IntermediateEntry.unpersistedStops.count, 2)
        XCTAssertTrue(afterV2IntermediateEntry.matchesExactBurned(accessDigest: chainS35A.accessTokenDigest, refreshDigest: chainS35A.refreshTokenDigest))

        // Legacy pre-v2 positional fingerprint compatibility on disk.
        let legacyFP = try XCTUnwrap(CodexCredentialPolicy.legacyPositionalTokenFingerprint(data: dataS35A))
        XCTAssertFalse(legacyFP.hasPrefix(CodexCredentialPolicy.effectiveTokenFingerprintPrefix))
        var legacyDoc = afterV2IntermediateDoc
        var legacyEntry = afterV2IntermediateEntry
        legacyEntry.unpersistedStops = legacyEntry.unpersistedStops.map { stop in
            guard stop.consumedPath == fileS35A.path else { return stop }
            var copy = stop
            copy.consumedTokenFingerprint = legacyFP
            copy.credentialTokenFingerprints = [legacyFP]
            return copy
        }
        legacyDoc.entriesByIdentity["s35|user"] = legacyEntry
        let legacyGuardData = try JSONEncoder().encode(legacyDoc)
        try legacyGuardData.write(to: CodexRefreshGuardStore.guardFileURL(homeDirectory: s35Home.path), options: [.atomic])
        let legacyStopRecord = try XCTUnwrap(legacyEntry.unpersistedStops.first(where: { $0.consumedPath == fileS35A.path }))
        for legacyIntermediate in [dataS35A, idOnlyData, flatSameData, idStrippedSameData] {
            try legacyIntermediate.write(to: fileS35A)
            XCTAssertFalse(
                CodexRefreshGuardStore.isConfirmedConsumedFileChanged(
                    path: fileS35A.path,
                    expectedFingerprint: legacyFP,
                    burnedEntry: legacyEntry
                )
            )
            XCTAssertEqual(
                CodexRefreshGuardStore.matchUnpersistedStop(
                    legacyStopRecord,
                    credentialPath: fileS35A.path,
                    burnedEntry: legacyEntry
                ),
                .matched
            )
            CodexRefreshGuardStore.clearUnpersistedStopIfConsumedChanged(homeDirectory: s35Home.path, identityKey: "s35|user")
        }
        guard case .loaded(let afterLegacyIntermediateDoc) = CodexRefreshGuardStore.load(homeDirectory: s35Home.path),
              let afterLegacyIntermediateEntry = afterLegacyIntermediateDoc.entriesByIdentity["s35|user"] else {
            return XCTFail("Expected legacy guard stops intact")
        }
        XCTAssertEqual(afterLegacyIntermediateEntry.unpersistedStops.count, 2)
        XCTAssertTrue(afterLegacyIntermediateEntry.matchesExactBurned(accessDigest: chainS35A.accessTokenDigest, refreshDigest: chainS35A.refreshTokenDigest))

        // Control: genuinely new valid credential on S35 A clears ONLY stop A while preserving stop C & exact burned chain.
        try Data("""
        {"auth_mode":"chatgpt","tokens":{"access_token":"at-s35-a-new","refresh_token":"rt-s35-a-new","id_token":"id-s35-a-new","account_id":"acct-s35"}}
        """.utf8).write(to: fileS35A)
        CodexRefreshGuardStore.clearUnpersistedStopIfConsumedChanged(homeDirectory: s35Home.path, identityKey: "s35|user")
        guard case .loaded(let afterS35CtrlDoc) = CodexRefreshGuardStore.load(homeDirectory: s35Home.path),
              let afterS35CtrlEntry = afterS35CtrlDoc.entriesByIdentity["s35|user"] else {
            return XCTFail("Expected stop C retained when S35 A genuinely changed")
        }
        XCTAssertEqual(afterS35CtrlEntry.unpersistedStops.count, 1)
        XCTAssertEqual(afterS35CtrlEntry.unpersistedStops.first?.consumedTokenFingerprint, fpS35C)
        XCTAssertTrue(afterS35CtrlEntry.matchesExactBurned(accessDigest: chainS35A.accessTokenDigest, refreshDigest: chainS35A.refreshTokenDigest))
    }

    func testSection37StopCleanupRejectsConflictingAndExactBurnedCredentials() throws {
        let fm = FileManager.default
        let s37Home = fm.temporaryDirectory.appendingPathComponent("codex-guard-s37-\(UUID().uuidString)")
        try fm.createDirectory(at: s37Home, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: s37Home) }

        func makeJWT(account: String, user: String, iat: Int, jti: String) throws -> String {
            let claims: [String: Any] = [
                "iat": iat,
                "exp": iat + 86400,
                "jti": jti,
                "https://api.openai.com/auth": [
                    "chatgpt_account_id": account,
                    "chatgpt_user_id": user
                ]
            ]
            let payload = try JSONSerialization.data(withJSONObject: claims, options: [.sortedKeys])
                .base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
            return "e30.\(payload).sig"
        }

        func makeAuthData(access: String, refresh: String, id: String, account: String) throws -> Data {
            try JSONSerialization.data(withJSONObject: [
                "auth_mode": "chatgpt",
                "tokens": [
                    "access_token": access,
                    "refresh_token": refresh,
                    "id_token": id,
                    "account_id": account
                ]
            ], options: [.sortedKeys])
        }

        let fileA = s37Home.appendingPathComponent("auth-s37-a.json")
        let fileC = s37Home.appendingPathComponent("auth-s37-c.json")
        let now = 1_800_003_000
        let atA = try makeJWT(account: "acct-s37", user: "user-a", iat: now, jti: "at-s37-a")
        let atC = try makeJWT(account: "acct-s37", user: "user-a", iat: now, jti: "at-s37-c")
        let dataA = try makeAuthData(access: atA, refresh: "rt-s37-a", id: atA, account: "acct-s37")
        let dataC = try makeAuthData(access: atC, refresh: "rt-s37-c", id: atC, account: "acct-s37")
        try dataA.write(to: fileA)
        try dataC.write(to: fileC)

        let fpA = try XCTUnwrap(CodexCredentialPolicy.credentialTokenFingerprint(data: dataA))
        let fpC = try XCTUnwrap(CodexCredentialPolicy.credentialTokenFingerprint(data: dataC))
        let identityKey = CodexAccountIdentity(accountId: "acct-s37", userId: "user-a").nativeKey!
        let otherIdentityKey = CodexAccountIdentity(accountId: "acct-s37-other", userId: "user-other").nativeKey!
        let chainA = CodexRefreshGuardStore.BurnedChainRecord(
            refreshTokenDigest: CodexCredentialPolicy.tokenDigest("rt-s37-a"),
            accessTokenDigest: CodexCredentialPolicy.tokenDigest(atA),
            accessTokenIssuedAt: Double(now)
        )
        let stopA = CodexRefreshGuardStore.UnpersistedStopRecord(
            consumedPath: fileA.path,
            consumedTokenFingerprint: fpA,
            credentialTokenFingerprints: [fpA],
            errorCode: "auth_persist_failed",
            errorMessage: "S37 A stop",
            suppressCacheProjection: false
        )

        CodexRefreshGuardStore.updateUnpersistedStop(
            homeDirectory: s37Home.path,
            identityKey: identityKey,
            consumedPath: fileA.path,
            consumedTokenFingerprint: fpA,
            credentialTokenFingerprints: [fpA],
            burnedChain: chainA,
            errorCode: "auth_persist_failed",
            errorMessage: "S37 A stop",
            suppressCacheProjection: false
        )
        CodexRefreshGuardStore.updateUnpersistedStop(
            homeDirectory: s37Home.path,
            identityKey: identityKey,
            consumedPath: fileC.path,
            consumedTokenFingerprint: fpC,
            credentialTokenFingerprints: [fpC],
            burnedChain: nil,
            errorCode: "auth_persist_failed",
            errorMessage: "S37 C stop",
            suppressCacheProjection: false
        )
        CodexRefreshGuardStore.updateUnpersistedStop(
            homeDirectory: s37Home.path,
            identityKey: otherIdentityKey,
            consumedPath: s37Home.appendingPathComponent("other.json").path,
            consumedTokenFingerprint: "v2:other",
            credentialTokenFingerprints: ["v2:other"],
            burnedChain: CodexRefreshGuardStore.BurnedChainRecord(
                refreshTokenDigest: CodexCredentialPolicy.tokenDigest("rt-s37-other-burned"),
                accessTokenDigest: CodexCredentialPolicy.tokenDigest("at-s37-other-burned"),
                accessTokenIssuedAt: Double(now)
            ),
            errorCode: "auth_persist_failed",
            errorMessage: "Other stop",
            suppressCacheProjection: false
        )

        let freshAT1 = try makeJWT(account: "acct-s37", user: "user-a", iat: now + 60, jti: "at-s37-fresh-1")
        let conflictID = try makeJWT(account: "acct-s37", user: "user-b", iat: now + 60, jti: "id-s37-conflict")
        let conflictData = try makeAuthData(access: freshAT1, refresh: "rt-s37-conflict", id: conflictID, account: "acct-s37")

        let freshAT2 = try makeJWT(account: "acct-s37", user: "user-a", iat: now + 120, jti: "at-s37-fresh-2")
        let reusedRefreshData = try makeAuthData(access: freshAT2, refresh: "rt-s37-a", id: freshAT2, account: "acct-s37")
        let reusedAccessData = try makeAuthData(access: atA, refresh: "rt-s37-alt", id: atA, account: "acct-s37")

        let freshAT3 = try makeJWT(account: "acct-s37", user: "user-a", iat: now + 180, jti: "at-s37-fresh-3")
        let crossEntryBurnedData = try makeAuthData(access: freshAT3, refresh: "rt-s37-other-burned", id: freshAT3, account: "acct-s37")

        guard case .loaded(let initialDoc) = CodexRefreshGuardStore.load(homeDirectory: s37Home.path),
              let initialEntry = initialDoc.entriesByIdentity[identityKey] else {
            return XCTFail("Expected initial S37 guard entry")
        }

        for inadmissible in [conflictData, reusedRefreshData, reusedAccessData, crossEntryBurnedData] {
            try inadmissible.write(to: fileA)
            XCTAssertFalse(
                CodexRefreshGuardStore.isConfirmedConsumedFileChanged(
                    path: fileA.path,
                    expectedFingerprint: fpA,
                    burnedEntry: initialEntry,
                    guardDocument: initialDoc
                )
            )
            XCTAssertEqual(
                CodexRefreshGuardStore.matchUnpersistedStop(
                    stopA,
                    credentialPath: fileA.path,
                    burnedEntry: initialEntry,
                    guardDocument: initialDoc
                ),
                .matched
            )
            CodexRefreshGuardStore.clearUnpersistedStop(
                homeDirectory: s37Home.path,
                identityKey: identityKey,
                consumedPath: fileA.path,
                consumedTokenFingerprint: fpA
            )
            CodexRefreshGuardStore.clearUnpersistedStopIfConsumedChanged(homeDirectory: s37Home.path, identityKey: identityKey)
            try CodexRefreshGuardStore.completeVerifiedRecovery(
                homeDirectory: s37Home.path,
                identityKey: identityKey,
                verifiedChain: CodexRefreshGuardStore.BurnedChainRecord(
                    refreshTokenDigest: CodexCredentialPolicy.tokenDigest("rt-s37-rec"),
                    accessTokenDigest: CodexCredentialPolicy.tokenDigest("at-s37-rec"),
                    accessTokenIssuedAt: Double(now + 240)
                )
            )
        }

        try dataA.write(to: fileA)
        guard case .loaded(let afterV2Doc) = CodexRefreshGuardStore.load(homeDirectory: s37Home.path),
              let afterV2Entry = afterV2Doc.entriesByIdentity[identityKey] else {
            return XCTFail("Expected S37 v2 stops retained")
        }
        XCTAssertEqual(afterV2Entry.unpersistedStops.count, 2)
        XCTAssertTrue(afterV2Entry.matchesExactBurned(accessDigest: chainA.accessTokenDigest, refreshDigest: chainA.refreshTokenDigest))

        // Legacy pre-v2 parity for conflicting and exact-burned credentials.
        let legacyFPA = try XCTUnwrap(CodexCredentialPolicy.legacyPositionalTokenFingerprint(data: dataA))
        var legacyDoc = afterV2Doc
        var legacyEntry = afterV2Entry
        legacyEntry.unpersistedStops = legacyEntry.unpersistedStops.map { stop in
            guard stop.consumedPath == fileA.path else { return stop }
            var copy = stop
            copy.consumedTokenFingerprint = legacyFPA
            copy.credentialTokenFingerprints = [legacyFPA]
            return copy
        }
        legacyDoc.entriesByIdentity[identityKey] = legacyEntry
        try JSONEncoder().encode(legacyDoc)
            .write(to: CodexRefreshGuardStore.guardFileURL(homeDirectory: s37Home.path), options: [.atomic])
        for legacyCandidate in [conflictData, reusedRefreshData, crossEntryBurnedData] {
            try legacyCandidate.write(to: fileA)
            XCTAssertFalse(
                CodexRefreshGuardStore.isConfirmedConsumedFileChanged(
                    path: fileA.path,
                    expectedFingerprint: legacyFPA,
                    burnedEntry: legacyEntry,
                    guardDocument: legacyDoc
                )
            )
            CodexRefreshGuardStore.clearUnpersistedStopIfConsumedChanged(homeDirectory: s37Home.path, identityKey: identityKey)
        }
        try dataA.write(to: fileA)
        guard case .loaded(let afterLegacyDoc) = CodexRefreshGuardStore.load(homeDirectory: s37Home.path),
              let afterLegacyEntry = afterLegacyDoc.entriesByIdentity[identityKey] else {
            return XCTFail("Expected S37 legacy stops retained")
        }
        XCTAssertEqual(afterLegacyEntry.unpersistedStops.count, 2)

        // Control: genuinely fresh, non-conflicting credential clears ONLY stop A.
        let genuineAT = try makeJWT(account: "acct-s37", user: "user-a", iat: now + 300, jti: "at-s37-genuine")
        try makeAuthData(access: genuineAT, refresh: "rt-s37-genuine", id: genuineAT, account: "acct-s37").write(to: fileA)
        CodexRefreshGuardStore.clearUnpersistedStopIfConsumedChanged(homeDirectory: s37Home.path, identityKey: identityKey)
        guard case .loaded(let afterCtrlDoc) = CodexRefreshGuardStore.load(homeDirectory: s37Home.path),
              let afterCtrlEntry = afterCtrlDoc.entriesByIdentity[identityKey] else {
            return XCTFail("Expected S37 control guard")
        }
        XCTAssertEqual(afterCtrlEntry.unpersistedStops.count, 1)
        XCTAssertEqual(afterCtrlEntry.unpersistedStops.first?.consumedTokenFingerprint, fpC)
        XCTAssertTrue(afterCtrlEntry.matchesExactBurned(accessDigest: chainA.accessTokenDigest, refreshDigest: chainA.refreshTokenDigest))
    }

    func testSection39StopCleanupEnforcesCompactedHistoryWithinReplacementScope() throws {
        let fm = FileManager.default
        let s39Home = fm.temporaryDirectory.appendingPathComponent("codex-guard-s39-\(UUID().uuidString)")
        try fm.createDirectory(at: s39Home, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: s39Home) }

        func makeJWT(account: String?, user: String?, iat: Int?, jti: String) throws -> String {
            var claims: [String: Any] = ["jti": jti]
            if let iat {
                claims["iat"] = iat
                claims["exp"] = iat + 86400
            }
            if let account, let user {
                claims["https://api.openai.com/auth"] = [
                    "chatgpt_account_id": account,
                    "chatgpt_user_id": user
                ]
            }
            let payload = try JSONSerialization.data(withJSONObject: claims, options: [.sortedKeys])
                .base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
            return "e30.\(payload).sig"
        }

        func makeAuthData(access: String, refresh: String, id: String, account: String?) throws -> Data {
            var tokens: [String: Any] = [
                "access_token": access,
                "refresh_token": refresh,
                "id_token": id
            ]
            if let account { tokens["account_id"] = account }
            return try JSONSerialization.data(withJSONObject: [
                "auth_mode": "chatgpt",
                "tokens": tokens
            ], options: [.sortedKeys])
        }

        let fileA = s39Home.appendingPathComponent("auth-s39-a.json")
        let fileC = s39Home.appendingPathComponent("auth-s39-c.json")
        let pathOnlyFile = s39Home.appendingPathComponent("auth-s39-path.json")
        let now = 1_800_005_000
        let floor = Double(now)

        let atA = try makeJWT(account: "acct-s39", user: "user-a", iat: now - 500, jti: "at-s39-a")
        let atC = try makeJWT(account: "acct-s39", user: "user-a", iat: now - 500, jti: "at-s39-c")
        let atPath = try makeJWT(account: nil, user: nil, iat: now - 500, jti: "at-s39-path")
        let dataA = try makeAuthData(access: atA, refresh: "rt-s39-a", id: atA, account: "acct-s39")
        let dataC = try makeAuthData(access: atC, refresh: "rt-s39-c", id: atC, account: "acct-s39")
        let dataPath = try makeAuthData(access: atPath, refresh: "rt-s39-path", id: atPath, account: nil)
        try dataA.write(to: fileA)
        try dataC.write(to: fileC)
        try dataPath.write(to: pathOnlyFile)

        let fpA = try XCTUnwrap(CodexCredentialPolicy.credentialTokenFingerprint(data: dataA))
        let fpC = try XCTUnwrap(CodexCredentialPolicy.credentialTokenFingerprint(data: dataC))
        let fpPath = try XCTUnwrap(CodexCredentialPolicy.credentialTokenFingerprint(data: dataPath))
        let identityKey = CodexAccountIdentity(accountId: "acct-s39", userId: "user-a").nativeKey!
        let pathKey = "path:\(AccountCredentialStore.normalizedAuthFilePath(pathOnlyFile.path))"
        let chainA = CodexRefreshGuardStore.BurnedChainRecord(
            refreshTokenDigest: CodexCredentialPolicy.tokenDigest("rt-s39-a"),
            accessTokenDigest: CodexCredentialPolicy.tokenDigest(atA),
            accessTokenIssuedAt: Double(now - 500)
        )
        let chainPath = CodexRefreshGuardStore.BurnedChainRecord(
            refreshTokenDigest: CodexCredentialPolicy.tokenDigest("rt-s39-path"),
            accessTokenDigest: CodexCredentialPolicy.tokenDigest(atPath),
            accessTokenIssuedAt: Double(now - 500)
        )

        CodexRefreshGuardStore.updateUnpersistedStop(
            homeDirectory: s39Home.path,
            identityKey: identityKey,
            consumedPath: fileA.path,
            consumedTokenFingerprint: fpA,
            credentialTokenFingerprints: [fpA],
            burnedChain: chainA,
            errorCode: "auth_persist_failed",
            errorMessage: "S39 A stop",
            suppressCacheProjection: false
        )
        CodexRefreshGuardStore.updateUnpersistedStop(
            homeDirectory: s39Home.path,
            identityKey: identityKey,
            consumedPath: fileC.path,
            consumedTokenFingerprint: fpC,
            credentialTokenFingerprints: [fpC],
            burnedChain: nil,
            errorCode: "auth_persist_failed",
            errorMessage: "S39 C stop",
            suppressCacheProjection: false
        )
        CodexRefreshGuardStore.updateUnpersistedStop(
            homeDirectory: s39Home.path,
            identityKey: pathKey,
            consumedPath: pathOnlyFile.path,
            consumedTokenFingerprint: fpPath,
            credentialTokenFingerprints: [fpPath],
            burnedChain: chainPath,
            errorCode: "auth_persist_failed",
            errorMessage: "S39 path stop",
            suppressCacheProjection: false
        )

        let accessFPAT = try makeJWT(account: "acct-s39", user: "user-a", iat: now + 300, jti: "at-s39-access-fp")
        var filter = CodexRefreshGuardStore.BurnedChainBloomFilter()
        if let rt16 = CodexRefreshGuardStore.ArchivedExactChainTable.digest16(
            fromHex: CodexCredentialPolicy.tokenDigest("rt-s39-compacted")
        ) {
            filter.insert(domain: CodexRefreshGuardStore.BurnedChainBloomFilter.refreshDomain, digest16: rt16)
        }
        if let at16 = CodexRefreshGuardStore.ArchivedExactChainTable.digest16(
            fromHex: CodexCredentialPolicy.tokenDigest(accessFPAT)
        ) {
            filter.insert(domain: CodexRefreshGuardStore.BurnedChainBloomFilter.accessDomain, digest16: at16)
        }

        let guardURL = CodexRefreshGuardStore.guardFileURL(homeDirectory: s39Home.path)
        guard case .loaded(var doc) = CodexRefreshGuardStore.load(homeDirectory: s39Home.path),
              var entryA = doc.entriesByIdentity[identityKey],
              var entryPath = doc.entriesByIdentity[pathKey] else {
            return XCTFail("Expected S39 guard entries")
        }
        entryA.compactedIssuedAtFloor = floor
        entryA.overflowFilter = filter
        entryPath.compactedIssuedAtFloor = floor
        entryPath.overflowFilter = filter
        doc.entriesByIdentity[identityKey] = entryA
        doc.entriesByIdentity[pathKey] = entryPath
        try JSONEncoder().encode(doc).write(to: guardURL, options: [.atomic])

        let belowFloorAT = try makeJWT(account: "acct-s39", user: "user-a", iat: now - 60, jti: "at-s39-below")
        let belowFloorData = try makeAuthData(access: belowFloorAT, refresh: "rt-s39-below-fresh", id: belowFloorAT, account: "acct-s39")
        let missingIatData = try makeAuthData(
            access: try makeJWT(account: "acct-s39", user: "user-a", iat: nil, jti: "at-s39-opaque"),
            refresh: "rt-s39-opaque-fresh",
            id: try makeJWT(account: "acct-s39", user: "user-a", iat: nil, jti: "at-s39-opaque"),
            account: "acct-s39"
        )
        let compactedRefreshAT = try makeJWT(account: "acct-s39", user: "user-a", iat: now + 200, jti: "at-s39-above")
        let compactedRefreshData = try makeAuthData(access: compactedRefreshAT, refresh: "rt-s39-compacted", id: compactedRefreshAT, account: "acct-s39")

        for terminalData in [belowFloorData, missingIatData, compactedRefreshData] {
            try terminalData.write(to: fileA)
            XCTAssertFalse(
                CodexRefreshGuardStore.isConfirmedConsumedFileChanged(
                    path: fileA.path,
                    expectedFingerprint: fpA,
                    burnedEntry: entryA,
                    guardDocument: doc
                )
            )
            CodexRefreshGuardStore.clearUnpersistedStop(
                homeDirectory: s39Home.path,
                identityKey: identityKey,
                consumedPath: fileA.path,
                consumedTokenFingerprint: fpA
            )
            CodexRefreshGuardStore.clearUnpersistedStopIfConsumedChanged(homeDirectory: s39Home.path, identityKey: identityKey)
        }
        try dataA.write(to: fileA)
        guard case .loaded(let afterIdentityV2) = CodexRefreshGuardStore.load(homeDirectory: s39Home.path),
              let entryAfterV2 = afterIdentityV2.entriesByIdentity[identityKey] else {
            return XCTFail("Expected S39 identity entry retained")
        }
        XCTAssertEqual(entryAfterV2.unpersistedStops.count, 2)
        XCTAssertTrue(entryAfterV2.matchesExactBurned(accessDigest: chainA.accessTokenDigest, refreshDigest: chainA.refreshTokenDigest))

        // Path-scoped replacement also preserves stop when hitting path-scoped compacted floor or refresh filter.
        let pathBelowAT = try makeJWT(account: nil, user: nil, iat: now - 30, jti: "at-s39-path-below")
        let pathBelowData = try makeAuthData(access: pathBelowAT, refresh: "rt-s39-path-below", id: pathBelowAT, account: nil)
        let pathCompactedAT = try makeJWT(account: nil, user: nil, iat: now + 200, jti: "at-s39-path-above")
        let pathCompactedData = try makeAuthData(access: pathCompactedAT, refresh: "rt-s39-compacted", id: pathCompactedAT, account: nil)
        for pathTerminal in [pathBelowData, pathCompactedData] {
            try pathTerminal.write(to: pathOnlyFile)
            XCTAssertFalse(
                CodexRefreshGuardStore.isConfirmedConsumedFileChanged(
                    path: pathOnlyFile.path,
                    expectedFingerprint: fpPath,
                    burnedEntry: entryPath,
                    guardDocument: doc
                )
            )
            CodexRefreshGuardStore.clearUnpersistedStopIfConsumedChanged(homeDirectory: s39Home.path, identityKey: pathKey)
        }
        try dataPath.write(to: pathOnlyFile)
        guard case .loaded(let afterPathDoc) = CodexRefreshGuardStore.load(homeDirectory: s39Home.path),
              let entryAfterPath = afterPathDoc.entriesByIdentity[pathKey] else {
            return XCTFail("Expected S39 path entry retained")
        }
        XCTAssertEqual(entryAfterPath.unpersistedStops.count, 1)

        // Legacy pre-v2 parity for compacted floor & refreshDomain filter.
        let legacyFPA = try XCTUnwrap(CodexCredentialPolicy.legacyPositionalTokenFingerprint(data: dataA))
        var legacyDoc = afterIdentityV2
        var legacyEntry = entryAfterV2
        legacyEntry.unpersistedStops = legacyEntry.unpersistedStops.map { stop in
            guard stop.consumedPath == fileA.path else { return stop }
            var copy = stop
            copy.consumedTokenFingerprint = legacyFPA
            copy.credentialTokenFingerprints = [legacyFPA]
            return copy
        }
        legacyDoc.entriesByIdentity[identityKey] = legacyEntry
        try JSONEncoder().encode(legacyDoc).write(to: guardURL, options: [.atomic])
        for terminalData in [belowFloorData, compactedRefreshData] {
            try terminalData.write(to: fileA)
            XCTAssertFalse(
                CodexRefreshGuardStore.isConfirmedConsumedFileChanged(
                    path: fileA.path,
                    expectedFingerprint: legacyFPA,
                    burnedEntry: legacyEntry,
                    guardDocument: legacyDoc
                )
            )
            CodexRefreshGuardStore.clearUnpersistedStopIfConsumedChanged(homeDirectory: s39Home.path, identityKey: identityKey)
        }
        try dataA.write(to: fileA)
        guard case .loaded(let afterLegacyDoc) = CodexRefreshGuardStore.load(homeDirectory: s39Home.path),
              let afterLegacyEntry = afterLegacyDoc.entriesByIdentity[identityKey] else {
            return XCTFail("Expected S39 legacy stops retained")
        }
        XCTAssertEqual(afterLegacyEntry.unpersistedStops.count, 2)

        // Control 1 (§39 + §41): Recoverable accessDomain-only Bloom hit above floor must NOT be cleared
        // before verified recovery commits (`isConfirmedConsumedFileChanged == false`), while fresh non-expired
        // candidates get `.pendingVerifiedRecovery` pass-through and expired candidates fail as `.unchangedOrInadmissible`.
        let expiredAccessFPData = try makeAuthData(access: accessFPAT, refresh: "rt-s39-clean", id: accessFPAT, account: "acct-s39")
        try expiredAccessFPData.write(to: fileA)
        XCTAssertEqual(
            CodexRefreshGuardStore.consumedFileChangeStatus(
                path: fileA.path,
                expectedFingerprint: legacyFPA,
                burnedEntry: afterLegacyEntry,
                guardDocument: afterLegacyDoc
            ),
            .unchangedOrInadmissible
        )
        XCTAssertFalse(
            CodexRefreshGuardStore.isConfirmedConsumedFileChanged(
                path: fileA.path,
                expectedFingerprint: legacyFPA,
                burnedEntry: afterLegacyEntry,
                guardDocument: afterLegacyDoc
            )
        )
        let freshAccessFPData = try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt",
            "last_refresh": ISO8601DateFormatter().string(from: Date()),
            "tokens": [
                "access_token": accessFPAT,
                "refresh_token": "rt-s39-clean",
                "id_token": accessFPAT,
                "account_id": "acct-s39"
            ]
        ], options: [.sortedKeys])
        try freshAccessFPData.write(to: fileA)
        XCTAssertEqual(
            CodexRefreshGuardStore.consumedFileChangeStatus(
                path: fileA.path,
                expectedFingerprint: legacyFPA,
                burnedEntry: afterLegacyEntry,
                guardDocument: afterLegacyDoc
            ),
            .pendingVerifiedRecovery
        )
        XCTAssertFalse(
            CodexRefreshGuardStore.isConfirmedConsumedFileChanged(
                path: fileA.path,
                expectedFingerprint: legacyFPA,
                burnedEntry: afterLegacyEntry,
                guardDocument: afterLegacyDoc
            )
        )
        let passThroughEval = afterLegacyEntry.evaluateUnpersistedStops(
            credentialPath: fileA.path,
            currentData: freshAccessFPData,
            guardDocument: afterLegacyDoc,
            allowPendingVerifiedRecoveryPassThrough: true
        )
        XCTAssertNil(passThroughEval.matched)
        XCTAssertTrue(passThroughEval.staleStops.isEmpty)

        // Control 2: Different account (`acct-s39-other`) MUST NOT inherit Account A's floor or refreshDomain filter.
        let otherAcctAT = try makeJWT(account: "acct-s39-other", user: "user-other", iat: now - 400, jti: "at-s39-other")
        let otherAcctData = try makeAuthData(access: otherAcctAT, refresh: "rt-s39-compacted", id: otherAcctAT, account: "acct-s39-other")
        try otherAcctData.write(to: fileA)
        XCTAssertTrue(
            CodexRefreshGuardStore.isConfirmedConsumedFileChanged(
                path: fileA.path,
                expectedFingerprint: legacyFPA,
                burnedEntry: afterLegacyEntry,
                guardDocument: afterLegacyDoc
            )
        )

        // Control 3: Clean fresh same-account credential clears ONLY stop A and keeps stop C & exact burned chain.
        let freshAT = try makeJWT(account: "acct-s39", user: "user-a", iat: now + 600, jti: "at-s39-genuine")
        try makeAuthData(access: freshAT, refresh: "rt-s39-genuine", id: freshAT, account: "acct-s39").write(to: fileA)
        CodexRefreshGuardStore.clearUnpersistedStopIfConsumedChanged(homeDirectory: s39Home.path, identityKey: identityKey)
        guard case .loaded(let afterCtrlDoc) = CodexRefreshGuardStore.load(homeDirectory: s39Home.path),
              let afterCtrlEntry = afterCtrlDoc.entriesByIdentity[identityKey] else {
            return XCTFail("Expected S39 control entry")
        }
        XCTAssertEqual(afterCtrlEntry.unpersistedStops.count, 1)
        XCTAssertEqual(afterCtrlEntry.unpersistedStops.first?.consumedTokenFingerprint, fpC)
        XCTAssertTrue(afterCtrlEntry.matchesExactBurned(accessDigest: chainA.accessTokenDigest, refreshDigest: chainA.refreshTokenDigest))
    }

    func testSection41StopPreservedUntilVerifiedRecoveryCommitsAcrossAllScopes() throws {
        let fm = FileManager.default
        let s41Home = fm.temporaryDirectory.appendingPathComponent("codex-guard-s41-\(UUID().uuidString)")
        try fm.createDirectory(at: s41Home, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: s41Home) }

        func makeJWT(account: String, user: String, iat: Int, exp: Int, jti: String) throws -> String {
            let claims: [String: Any] = [
                "iat": iat,
                "exp": exp,
                "jti": jti,
                "https://api.openai.com/auth": [
                    "chatgpt_account_id": account,
                    "chatgpt_user_id": user
                ]
            ]
            let payload = try JSONSerialization.data(withJSONObject: claims, options: [.sortedKeys])
                .base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
            return "e30.\(payload).sig"
        }

        func makeAuthData(access: String, refresh: String, lastRefresh: Date?) throws -> Data {
            var root: [String: Any] = [
                "auth_mode": "chatgpt",
                "tokens": [
                    "access_token": access,
                    "refresh_token": refresh,
                    "id_token": access,
                    "account_id": "acct-s41"
                ]
            ]
            if let lastRefresh {
                root["last_refresh"] = ISO8601DateFormatter().string(from: lastRefresh)
            }
            return try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
        }

        let now = Int(Date().timeIntervalSince1970)
        let fileA = s41Home.appendingPathComponent("auth-s41-a.json")
        let fileC = s41Home.appendingPathComponent("auth-s41-c.json")
        let oldAT = try makeJWT(account: "acct-s41", user: "user-a", iat: now - 10 * 86400, exp: now - 86400, jti: "s41-old-a")
        let oldCT = try makeJWT(account: "acct-s41", user: "user-a", iat: now - 10 * 86400, exp: now - 86400, jti: "s41-old-c")
        let dataA = try makeAuthData(access: oldAT, refresh: "rt-s41-a", lastRefresh: Date().addingTimeInterval(-9 * 86400))
        let dataC = try makeAuthData(access: oldCT, refresh: "rt-s41-c", lastRefresh: Date().addingTimeInterval(-9 * 86400))
        try dataA.write(to: fileA)
        try dataC.write(to: fileC)

        let fpA = try XCTUnwrap(CodexCredentialPolicy.credentialTokenFingerprint(data: dataA))
        let fpC = try XCTUnwrap(CodexCredentialPolicy.credentialTokenFingerprint(data: dataC))
        let identityKey = CodexAccountIdentity(accountId: "acct-s41", userId: "user-a").nativeKey!
        let pathKey = "path:\(AccountCredentialStore.normalizedAuthFilePath(fileA.path))"

        let midCandidateAT = try makeJWT(account: "acct-s41", user: "user-a", iat: now - 1000, exp: now + 86400, jti: "s41-mid")
        let highCandidateAT = try makeJWT(account: "acct-s41", user: "user-a", iat: now + 100, exp: now + 86400, jti: "s41-high")
        var accessFilter = CodexRefreshGuardStore.BurnedChainBloomFilter()
        for at in [midCandidateAT, highCandidateAT] {
            if let at16 = CodexRefreshGuardStore.ArchivedExactChainTable.digest16(fromHex: CodexCredentialPolicy.tokenDigest(at)) {
                accessFilter.insert(domain: CodexRefreshGuardStore.BurnedChainBloomFilter.accessDomain, digest16: at16)
            }
        }

        // Scope 1 (`identityKey`): active stops A & C + accessDomain hit.
        // Scope 2 (`pathKey`): saturated 1024-chain archive whose compaction raises floor from now-5000 to now-500.
        let floorBefore = Double(now - 5000)
        let floorAfter = Double(now - 500)
        var archive = CodexRefreshGuardStore.ArchivedExactChainTable()
        for i in 0..<CodexRefreshGuardStore.maxArchivedExactChainsPerIdentity {
            let iat: Double = i < CodexRefreshGuardStore.compactionBatchSize ? floorAfter : Double(now - 2000)
            let rec = CodexRefreshGuardStore.BurnedChainRecord(
                refreshTokenDigest: CodexCredentialPolicy.tokenDigest("rt-s41-arch-\(i)"),
                accessTokenDigest: CodexCredentialPolicy.tokenDigest("at-s41-arch-\(i)"),
                accessTokenIssuedAt: iat
            )
            archive.append(rec, fallbackIssuedAt: iat)
        }
        let stopA = CodexRefreshGuardStore.UnpersistedStopRecord(
            consumedPath: fileA.path,
            consumedTokenFingerprint: fpA,
            credentialTokenFingerprints: [fpA],
            errorCode: "auth_persist_failed",
            errorMessage: "S41 A stop",
            suppressCacheProjection: false
        )
        let stopC = CodexRefreshGuardStore.UnpersistedStopRecord(
            consumedPath: fileC.path,
            consumedTokenFingerprint: fpC,
            credentialTokenFingerprints: [fpC],
            errorCode: "auth_persist_failed",
            errorMessage: "S41 C stop",
            suppressCacheProjection: false
        )
        let chainA = CodexRefreshGuardStore.BurnedChainRecord(
            refreshTokenDigest: CodexCredentialPolicy.tokenDigest("rt-s41-a"),
            accessTokenDigest: CodexCredentialPolicy.tokenDigest(oldAT),
            accessTokenIssuedAt: Double(now - 10 * 86400)
        )
        let guardDoc = CodexRefreshGuardStore.Document(
            schemaVersion: 1,
            entriesByIdentity: [
                identityKey: CodexRefreshGuardStore.Entry(
                    burnedChains: [chainA],
                    unpersistedStops: [stopA, stopC],
                    overflowFilter: accessFilter,
                    compactedIssuedAtFloor: floorBefore
                ),
                pathKey: CodexRefreshGuardStore.Entry(
                    archivedExactChains: archive,
                    compactedIssuedAtFloor: floorBefore,
                    capacityExceeded: true
                )
            ]
        )
        let guardURL = CodexRefreshGuardStore.guardFileURL(homeDirectory: s41Home.path)
        try fm.createDirectory(at: guardURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try CodexCredentialPolicy.writePrivateAuthData(
            try JSONEncoder().encode(guardDoc),
            to: guardURL,
            homeDirectory: s41Home.path
        )

        // 1. Expired accessDomain hit -> .unchangedOrInadmissible, stop preserved.
        let expiredMidData = try makeAuthData(access: midCandidateAT, refresh: "rt-s41-mid", lastRefresh: Date().addingTimeInterval(-9 * 86400))
        try expiredMidData.write(to: fileA)
        XCTAssertEqual(
            CodexRefreshGuardStore.consumedFileChangeStatus(
                path: fileA.path,
                expectedFingerprint: fpA,
                burnedEntry: guardDoc.entriesByIdentity[identityKey],
                guardDocument: guardDoc
            ),
            .unchangedOrInadmissible
        )
        CodexRefreshGuardStore.clearUnpersistedStopIfConsumedChanged(homeDirectory: s41Home.path, identityKey: identityKey)

        // 2. Fresh non-expired candidate (iat = now - 1000) -> .pendingVerifiedRecovery, stop preserved before commit.
        let freshMidData = try makeAuthData(access: midCandidateAT, refresh: "rt-s41-mid", lastRefresh: Date())
        try freshMidData.write(to: fileA)
        XCTAssertEqual(
            CodexRefreshGuardStore.consumedFileChangeStatus(
                path: fileA.path,
                expectedFingerprint: fpA,
                burnedEntry: guardDoc.entriesByIdentity[identityKey],
                guardDocument: guardDoc
            ),
            .pendingVerifiedRecovery
        )
        CodexRefreshGuardStore.clearUnpersistedStop(
            homeDirectory: s41Home.path,
            identityKey: identityKey,
            consumedPath: fileA.path,
            consumedTokenFingerprint: fpA
        )
        CodexRefreshGuardStore.clearUnpersistedStopIfConsumedChanged(homeDirectory: s41Home.path, identityKey: identityKey)

        // 3. Multi-scope atomic commit fails on scope 2 (`pathKey` compaction raises floor to now-500 > now-1000):
        // throws refresh_token_reused, neither scope gains verifiedRecoveryChains, and Stop A stays intact.
        let midChain = CodexRefreshGuardStore.BurnedChainRecord(
            refreshTokenDigest: CodexCredentialPolicy.tokenDigest("rt-s41-mid"),
            accessTokenDigest: CodexCredentialPolicy.tokenDigest(midCandidateAT),
            accessTokenIssuedAt: Double(now - 1000)
        )
        XCTAssertThrowsError(
            try CodexRefreshGuardStore.completeVerifiedRecovery(
                homeDirectory: s41Home.path,
                applicableIdentityKeys: [identityKey, pathKey],
                credentialPath: fileA.path,
                currentData: freshMidData,
                verifiedChain: midChain
            )
        ) { err in
            XCTAssertEqual((err as? ProviderError)?.code, "refresh_token_reused")
        }
        guard case .loaded(let afterFailDoc) = CodexRefreshGuardStore.load(homeDirectory: s41Home.path),
              let failEntryId = afterFailDoc.entriesByIdentity[identityKey],
              let failEntryPath = afterFailDoc.entriesByIdentity[pathKey] else {
            return XCTFail("Expected S41 guard entries after multi-scope failure")
        }
        XCTAssertEqual(failEntryPath.compactedIssuedAtFloor, floorAfter)
        XCTAssertTrue(failEntryId.verifiedRecoveryChains.isEmpty)
        XCTAssertTrue(failEntryPath.verifiedRecoveryChains.isEmpty)
        XCTAssertEqual(failEntryId.unpersistedStops.count, 2)

        // 4. Control: fresh non-expired high candidate (iat = now + 100 > floorAfter) succeeds cleanly;
        // `identityKey` (which hits accessFilter) receives verifiedRecoveryChains while clean `pathKey`
        // is verified without polluting its verifiedRecoveryChains, clearing ONLY Stop A.
        let freshHighData = try makeAuthData(access: highCandidateAT, refresh: "rt-s41-high", lastRefresh: Date())
        try freshHighData.write(to: fileA)
        let highChain = CodexRefreshGuardStore.BurnedChainRecord(
            refreshTokenDigest: CodexCredentialPolicy.tokenDigest("rt-s41-high"),
            accessTokenDigest: CodexCredentialPolicy.tokenDigest(highCandidateAT),
            accessTokenIssuedAt: Double(now + 100)
        )
        try CodexRefreshGuardStore.completeVerifiedRecovery(
            homeDirectory: s41Home.path,
            applicableIdentityKeys: [identityKey, pathKey],
            credentialPath: fileA.path,
            currentData: freshHighData,
            verifiedChain: highChain
        )
        guard case .loaded(let afterPassDoc) = CodexRefreshGuardStore.load(homeDirectory: s41Home.path),
              let passEntryId = afterPassDoc.entriesByIdentity[identityKey],
              let passEntryPath = afterPassDoc.entriesByIdentity[pathKey] else {
            return XCTFail("Expected S41 guard entries after multi-scope pass")
        }
        XCTAssertTrue(passEntryId.verifiedRecoveryChains.contains(highChain))
        XCTAssertTrue(passEntryPath.verifiedRecoveryChains.isEmpty)
        XCTAssertEqual(passEntryId.unpersistedStops.count, 1)
        XCTAssertEqual(passEntryId.unpersistedStops.first?.consumedTokenFingerprint, fpC)
        XCTAssertTrue(passEntryId.matchesExactBurned(accessDigest: chainA.accessTokenDigest, refreshDigest: chainA.refreshTokenDigest))
    }

    func testSection43CompleteVerifiedRecoveryReevaluatesAllApplicableScopesUnderLock() throws {
        let fm = FileManager.default
        let s43Home = fm.temporaryDirectory.appendingPathComponent("codex-guard-s43-\(UUID().uuidString)")
        try fm.createDirectory(at: s43Home, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: s43Home) }

        func makeJWT(account: String, user: String, iat: Int, exp: Int, jti: String) throws -> String {
            let claims: [String: Any] = [
                "iat": iat,
                "exp": exp,
                "jti": jti,
                "https://api.openai.com/auth": [
                    "chatgpt_account_id": account,
                    "chatgpt_user_id": user
                ]
            ]
            let payload = try JSONSerialization.data(withJSONObject: claims, options: [.sortedKeys])
                .base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
            return "e30.\(payload).sig"
        }

        func makeAuthData(access: String, refresh: String) throws -> Data {
            let root: [String: Any] = [
                "auth_mode": "chatgpt",
                "last_refresh": ISO8601DateFormatter().string(from: Date()),
                "tokens": [
                    "access_token": access,
                    "refresh_token": refresh,
                    "id_token": access,
                    "account_id": "acct-s43"
                ]
            ]
            return try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
        }

        let now = Int(Date().timeIntervalSince1970)
        let fileA = s43Home.appendingPathComponent("auth-s43-a.json")
        let fileC = s43Home.appendingPathComponent("auth-s43-c.json")
        let oldAT = try makeJWT(account: "acct-s43", user: "user-a", iat: now - 10 * 86400, exp: now + 86400, jti: "s43-old-a")
        let oldCT = try makeJWT(account: "acct-s43", user: "user-a", iat: now - 10 * 86400, exp: now + 86400, jti: "s43-old-c")
        let dataA = try makeAuthData(access: oldAT, refresh: "rt-s43-a")
        let dataC = try makeAuthData(access: oldCT, refresh: "rt-s43-c")
        try dataA.write(to: fileA)
        try dataC.write(to: fileC)

        let fpA = try XCTUnwrap(CodexCredentialPolicy.credentialTokenFingerprint(data: dataA))
        let fpC = try XCTUnwrap(CodexCredentialPolicy.credentialTokenFingerprint(data: dataC))
        let identityKey = CodexAccountIdentity(accountId: "acct-s43", userId: "user-a").nativeKey!
        let pathKey = "path:\(AccountCredentialStore.normalizedAuthFilePath(fileA.path))"

        func makeArchive(low: Double, high: Double) -> CodexRefreshGuardStore.ArchivedExactChainTable {
            var table = CodexRefreshGuardStore.ArchivedExactChainTable()
            for i in 0..<CodexRefreshGuardStore.maxArchivedExactChainsPerIdentity {
                let iat = i < CodexRefreshGuardStore.compactionBatchSize ? high : low
                let rec = CodexRefreshGuardStore.BurnedChainRecord(
                    refreshTokenDigest: CodexCredentialPolicy.tokenDigest("rt-s43-arch-\(UUID().uuidString)-\(i)"),
                    accessTokenDigest: CodexCredentialPolicy.tokenDigest("at-s43-arch-\(UUID().uuidString)-\(i)"),
                    accessTokenIssuedAt: iat
                )
                table.append(rec, fallbackIssuedAt: iat)
            }
            return table
        }

        let floorBefore = Double(now - 5000)
        let floorHigh = Double(now - 500)
        let midAT = try makeJWT(account: "acct-s43", user: "user-a", iat: now - 1000, exp: now + 86400, jti: "s43-mid")
        let highAT = try makeJWT(account: "acct-s43", user: "user-a", iat: now + 100, exp: now + 86400, jti: "s43-high")
        let midData = try makeAuthData(access: midAT, refresh: "rt-s43-mid")
        let highData = try makeAuthData(access: highAT, refresh: "rt-s43-high")
        let midChain = CodexRefreshGuardStore.BurnedChainRecord(
            refreshTokenDigest: CodexCredentialPolicy.tokenDigest("rt-s43-mid"),
            accessTokenDigest: CodexCredentialPolicy.tokenDigest(midAT),
            accessTokenIssuedAt: Double(now - 1000)
        )
        let highChain = CodexRefreshGuardStore.BurnedChainRecord(
            refreshTokenDigest: CodexCredentialPolicy.tokenDigest("rt-s43-high"),
            accessTokenDigest: CodexCredentialPolicy.tokenDigest(highAT),
            accessTokenIssuedAt: Double(now + 100)
        )
        let stopA = CodexRefreshGuardStore.UnpersistedStopRecord(
            consumedPath: fileA.path,
            consumedTokenFingerprint: fpA,
            credentialTokenFingerprints: [fpA],
            errorCode: "auth_persist_failed",
            errorMessage: "S43 A stop",
            suppressCacheProjection: false
        )
        let stopC = CodexRefreshGuardStore.UnpersistedStopRecord(
            consumedPath: fileC.path,
            consumedTokenFingerprint: fpC,
            credentialTokenFingerprints: [fpC],
            errorCode: "auth_persist_failed",
            errorMessage: "S43 C stop",
            suppressCacheProjection: false
        )
        let guardURL = CodexRefreshGuardStore.guardFileURL(homeDirectory: s43Home.path)
        try fm.createDirectory(at: guardURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        func writeGuard(_ doc: CodexRefreshGuardStore.Document) throws {
            try CodexCredentialPolicy.writePrivateAuthData(
                try JSONEncoder().encode(doc),
                to: guardURL,
                homeDirectory: s43Home.path
            )
        }

        // Case 1: Clean identityKey (full 1024 archive with capacityExceeded == false) + saturated pathKey.
        // Committing highChain must compact & verify ONLY pathKey, keep identityKey uncompacted/clean, and clear ONLY Stop A.
        try highData.write(to: fileA)
        try writeGuard(CodexRefreshGuardStore.Document(
            schemaVersion: 1,
            entriesByIdentity: [
                identityKey: CodexRefreshGuardStore.Entry(
                    unpersistedStops: [stopA, stopC],
                    archivedExactChains: makeArchive(low: Double(now - 2000), high: floorHigh),
                    capacityExceeded: false
                ),
                pathKey: CodexRefreshGuardStore.Entry(
                    archivedExactChains: makeArchive(low: floorBefore, high: Double(now - 2000)),
                    compactedIssuedAtFloor: floorBefore,
                    capacityExceeded: true
                )
            ]
        ))
        try CodexRefreshGuardStore.completeVerifiedRecovery(
            homeDirectory: s43Home.path,
            applicableIdentityKeys: [identityKey, pathKey],
            credentialPath: fileA.path,
            currentData: highData,
            allowAccessOverflowRecovery: true,
            verifiedChain: highChain
        )
        guard case .loaded(let doc1) = CodexRefreshGuardStore.load(homeDirectory: s43Home.path),
              let id1 = doc1.entriesByIdentity[identityKey],
              let path1 = doc1.entriesByIdentity[pathKey] else {
            return XCTFail("Expected S43 case 1 entries")
        }
        XCTAssertEqual(id1.exactArchivedCount, CodexRefreshGuardStore.maxArchivedExactChainsPerIdentity)
        XCTAssertEqual(id1.overflowEvictedCount, 0)
        XCTAssertNil(id1.overflowFilter)
        XCTAssertNil(id1.compactedIssuedAtFloor)
        XCTAssertTrue(id1.verifiedRecoveryChains.isEmpty)
        XCTAssertEqual(id1.unpersistedStops.count, 1)
        XCTAssertEqual(id1.unpersistedStops.first?.consumedTokenFingerprint, fpC)
        XCTAssertFalse(path1.isCapacityExceeded)
        XCTAssertTrue(path1.verifiedRecoveryChains.contains(highChain))

        // Case 2: Concurrent floor / exact-burned / matching-stop on identityKey rejects in Pass 1 BEFORE pathKey compaction.
        try midData.write(to: fileA)
        try writeGuard(CodexRefreshGuardStore.Document(
            schemaVersion: 1,
            entriesByIdentity: [
                identityKey: CodexRefreshGuardStore.Entry(
                    unpersistedStops: [stopA, stopC],
                    compactedIssuedAtFloor: floorHigh
                ),
                pathKey: CodexRefreshGuardStore.Entry(
                    archivedExactChains: makeArchive(low: floorBefore, high: Double(now - 2000)),
                    compactedIssuedAtFloor: floorBefore,
                    capacityExceeded: true
                )
            ]
        ))
        XCTAssertThrowsError(
            try CodexRefreshGuardStore.completeVerifiedRecovery(
                homeDirectory: s43Home.path,
                applicableIdentityKeys: [identityKey, pathKey],
                credentialPath: fileA.path,
                currentData: midData,
                verifiedChain: midChain
            )
        ) { err in
            XCTAssertEqual((err as? ProviderError)?.code, "refresh_token_reused")
        }
        guard case .loaded(let doc2) = CodexRefreshGuardStore.load(homeDirectory: s43Home.path),
              let id2 = doc2.entriesByIdentity[identityKey],
              let path2 = doc2.entriesByIdentity[pathKey] else {
            return XCTFail("Expected S43 case 2 entries")
        }
        XCTAssertTrue(path2.isCapacityExceeded)
        XCTAssertEqual(path2.overflowEvictedCount, 0)
        XCTAssertTrue(path2.verifiedRecoveryChains.isEmpty)
        XCTAssertEqual(id2.unpersistedStops.count, 2)

        // Exact burned accessDigest (with unrelated refresh) on identityKey also blocks Pass 1 and preserves Stop A.
        try writeGuard(CodexRefreshGuardStore.Document(
            schemaVersion: 1,
            entriesByIdentity: [
                identityKey: CodexRefreshGuardStore.Entry(
                    burnedChains: [
                        CodexRefreshGuardStore.BurnedChainRecord(
                            refreshTokenDigest: CodexCredentialPolicy.tokenDigest("rt-s43-other"),
                            accessTokenDigest: CodexCredentialPolicy.tokenDigest(highAT),
                            accessTokenIssuedAt: Double(now + 100)
                        )
                    ],
                    unpersistedStops: [stopA]
                ),
                pathKey: CodexRefreshGuardStore.Entry(
                    archivedExactChains: makeArchive(low: floorBefore, high: Double(now - 2000)),
                    compactedIssuedAtFloor: floorBefore,
                    capacityExceeded: true
                )
            ]
        ))
        try highData.write(to: fileA)
        XCTAssertThrowsError(
            try CodexRefreshGuardStore.completeVerifiedRecovery(
                homeDirectory: s43Home.path,
                applicableIdentityKeys: [identityKey, pathKey],
                credentialPath: fileA.path,
                currentData: highData,
                verifiedChain: highChain
            )
        )
        guard case .loaded(let doc2b) = CodexRefreshGuardStore.load(homeDirectory: s43Home.path) else {
            return XCTFail("Expected S43 case 2b guard")
        }
        XCTAssertTrue(doc2b.entriesByIdentity[pathKey]?.isCapacityExceeded == true)
        XCTAssertEqual(doc2b.entriesByIdentity[identityKey]?.unpersistedStops.count, 1)

        // Matching stop on identityKey for current file blocks Pass 1 without compacting pathKey.
        let fpHigh = try XCTUnwrap(CodexCredentialPolicy.credentialTokenFingerprint(data: highData))
        let stopHigh = CodexRefreshGuardStore.UnpersistedStopRecord(
            consumedPath: fileA.path,
            consumedTokenFingerprint: fpHigh,
            credentialTokenFingerprints: [fpHigh],
            errorCode: "auth_persist_failed",
            errorMessage: "S43 high stop",
            suppressCacheProjection: false
        )
        try writeGuard(CodexRefreshGuardStore.Document(
            schemaVersion: 1,
            entriesByIdentity: [
                identityKey: CodexRefreshGuardStore.Entry(unpersistedStops: [stopHigh]),
                pathKey: CodexRefreshGuardStore.Entry(
                    archivedExactChains: makeArchive(low: floorBefore, high: Double(now - 2000)),
                    compactedIssuedAtFloor: floorBefore,
                    capacityExceeded: true
                )
            ]
        ))
        XCTAssertThrowsError(
            try CodexRefreshGuardStore.completeVerifiedRecovery(
                homeDirectory: s43Home.path,
                applicableIdentityKeys: [identityKey, pathKey],
                credentialPath: fileA.path,
                currentData: highData,
                verifiedChain: highChain
            )
        ) { err in
            XCTAssertEqual((err as? ProviderError)?.code, "auth_persist_failed")
        }
        guard case .loaded(let doc2c) = CodexRefreshGuardStore.load(homeDirectory: s43Home.path) else {
            return XCTFail("Expected S43 case 2c guard")
        }
        XCTAssertTrue(doc2c.entriesByIdentity[pathKey]?.isCapacityExceeded == true)
        XCTAssertEqual(doc2c.entriesByIdentity[identityKey]?.unpersistedStops.count, 1)

        // Case 3: Concurrent capacityExceeded on identityKey whose compaction raises floor above midAT:
        // throws refresh_token_reused, persists compaction, records 0 verifiedRecoveryChains, keeps Stop A.
        try midData.write(to: fileA)
        try writeGuard(CodexRefreshGuardStore.Document(
            schemaVersion: 1,
            entriesByIdentity: [
                identityKey: CodexRefreshGuardStore.Entry(
                    unpersistedStops: [stopA],
                    archivedExactChains: makeArchive(low: Double(now - 2000), high: floorHigh),
                    compactedIssuedAtFloor: floorBefore,
                    capacityExceeded: true
                ),
                pathKey: CodexRefreshGuardStore.Entry(
                    archivedExactChains: makeArchive(low: floorBefore, high: Double(now - 2000)),
                    compactedIssuedAtFloor: floorBefore,
                    capacityExceeded: true
                )
            ]
        ))
        XCTAssertThrowsError(
            try CodexRefreshGuardStore.completeVerifiedRecovery(
                homeDirectory: s43Home.path,
                applicableIdentityKeys: [identityKey, pathKey],
                credentialPath: fileA.path,
                currentData: midData,
                verifiedChain: midChain
            )
        ) { err in
            XCTAssertEqual((err as? ProviderError)?.code, "refresh_token_reused")
        }
        guard case .loaded(let doc3) = CodexRefreshGuardStore.load(homeDirectory: s43Home.path),
              let id3 = doc3.entriesByIdentity[identityKey],
              let path3 = doc3.entriesByIdentity[pathKey] else {
            return XCTFail("Expected S43 case 3 guard")
        }
        XCTAssertEqual(id3.compactedIssuedAtFloor, floorHigh)
        XCTAssertTrue(id3.verifiedRecoveryChains.isEmpty)
        XCTAssertTrue(path3.verifiedRecoveryChains.isEmpty)
        XCTAssertEqual(id3.unpersistedStops.count, 1)

        // Case 4: Concurrent overflowFilter.accessDomain hit on identityKey:
        // allowAccessOverflowRecovery == false fails closed (0 compactions, Stop A kept);
        // allowAccessOverflowRecovery == true compacts ONLY pathKey, commits verified to BOTH, clears ONLY Stop A.
        var accessFilter = CodexRefreshGuardStore.BurnedChainBloomFilter()
        if let at16 = CodexRefreshGuardStore.ArchivedExactChainTable.digest16(fromHex: CodexCredentialPolicy.tokenDigest(highAT)) {
            accessFilter.insert(domain: CodexRefreshGuardStore.BurnedChainBloomFilter.accessDomain, digest16: at16)
        }
        try highData.write(to: fileA)
        try writeGuard(CodexRefreshGuardStore.Document(
            schemaVersion: 1,
            entriesByIdentity: [
                identityKey: CodexRefreshGuardStore.Entry(
                    unpersistedStops: [stopA, stopC],
                    overflowFilter: accessFilter,
                    compactedIssuedAtFloor: floorBefore
                ),
                pathKey: CodexRefreshGuardStore.Entry(
                    archivedExactChains: makeArchive(low: floorBefore, high: Double(now - 2000)),
                    compactedIssuedAtFloor: floorBefore,
                    capacityExceeded: true
                )
            ]
        ))
        XCTAssertThrowsError(
            try CodexRefreshGuardStore.completeVerifiedRecovery(
                homeDirectory: s43Home.path,
                applicableIdentityKeys: [identityKey, pathKey],
                credentialPath: fileA.path,
                currentData: highData,
                allowAccessOverflowRecovery: false,
                verifiedChain: highChain
            )
        ) { err in
            XCTAssertEqual((err as? ProviderError)?.code, "refresh_token_reused")
        }
        guard case .loaded(let doc4a) = CodexRefreshGuardStore.load(homeDirectory: s43Home.path) else {
            return XCTFail("Expected S43 case 4a guard")
        }
        XCTAssertTrue(doc4a.entriesByIdentity[pathKey]?.isCapacityExceeded == true)
        XCTAssertEqual(doc4a.entriesByIdentity[identityKey]?.unpersistedStops.count, 2)

        try CodexRefreshGuardStore.completeVerifiedRecovery(
            homeDirectory: s43Home.path,
            applicableIdentityKeys: [identityKey, pathKey],
            credentialPath: fileA.path,
            currentData: highData,
            allowAccessOverflowRecovery: true,
            verifiedChain: highChain
        )
        guard case .loaded(let doc4b) = CodexRefreshGuardStore.load(homeDirectory: s43Home.path),
              let id4b = doc4b.entriesByIdentity[identityKey],
              let path4b = doc4b.entriesByIdentity[pathKey] else {
            return XCTFail("Expected S43 case 4b guard")
        }
        XCTAssertTrue(id4b.verifiedRecoveryChains.contains(highChain))
        XCTAssertTrue(path4b.verifiedRecoveryChains.contains(highChain))
        XCTAssertEqual(id4b.overflowEvictedCount, 0)
        XCTAssertFalse(path4b.isCapacityExceeded)
        XCTAssertEqual(id4b.unpersistedStops.count, 1)
        XCTAssertEqual(id4b.unpersistedStops.first?.consumedTokenFingerprint, fpC)
    }

    func testSection45PostCompactionAccessOverflowMatchesAllowAccessOverflowPolicy() throws {
        let fm = FileManager.default
        let s45Home = fm.temporaryDirectory.appendingPathComponent("codex-guard-s45-\(UUID().uuidString)")
        try fm.createDirectory(at: s45Home, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: s45Home) }

        func makeJWT(account: String, user: String, iat: Int, exp: Int, jti: String) throws -> String {
            let claims: [String: Any] = [
                "iat": iat,
                "exp": exp,
                "jti": jti,
                "https://api.openai.com/auth": [
                    "chatgpt_account_id": account,
                    "chatgpt_user_id": user
                ]
            ]
            let payload = try JSONSerialization.data(withJSONObject: claims, options: [.sortedKeys])
                .base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
            return "e30.\(payload).sig"
        }

        func makeAuthData(access: String, refresh: String) throws -> Data {
            let root: [String: Any] = [
                "auth_mode": "chatgpt",
                "last_refresh": ISO8601DateFormatter().string(from: Date()),
                "tokens": [
                    "access_token": access,
                    "refresh_token": refresh,
                    "id_token": access,
                    "account_id": "acct-s45"
                ]
            ]
            return try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
        }

        let now = Int(Date().timeIntervalSince1970)
        let fileA = s45Home.appendingPathComponent("auth-s45-a.json")
        let fileC = s45Home.appendingPathComponent("auth-s45-c.json")
        let oldAT = try makeJWT(account: "acct-s45", user: "user-a", iat: now - 10 * 86400, exp: now + 86400, jti: "s45-old-a")
        let oldCT = try makeJWT(account: "acct-s45", user: "user-a", iat: now - 10 * 86400, exp: now + 86400, jti: "s45-old-c")
        let dataA = try makeAuthData(access: oldAT, refresh: "rt-s45-a")
        let dataC = try makeAuthData(access: oldCT, refresh: "rt-s45-c")
        try dataA.write(to: fileA)
        try dataC.write(to: fileC)

        let fpA = try XCTUnwrap(CodexCredentialPolicy.credentialTokenFingerprint(data: dataA))
        let fpC = try XCTUnwrap(CodexCredentialPolicy.credentialTokenFingerprint(data: dataC))
        let identityKey = CodexAccountIdentity(accountId: "acct-s45", userId: "user-a").nativeKey!
        let pathKey = "path:\(AccountCredentialStore.normalizedAuthFilePath(fileA.path))"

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
                    refreshTokenDigest: CodexCredentialPolicy.tokenDigest("rt-s45-clean-\(UUID().uuidString)-\(i)"),
                    accessTokenDigest: CodexCredentialPolicy.tokenDigest("at-s45-clean-\(UUID().uuidString)-\(i)"),
                    accessTokenIssuedAt: Double(now - 2000)
                )
                table.append(rec, fallbackIssuedAt: Double(now - 2000))
            }
            return table
        }
        var postOnlyAT: String?
        for k in 0..<50_000 {
            let candAT = try makeJWT(account: "acct-s45", user: "user-a", iat: now + 600, exp: now + 86400, jti: "s45-at-postfp-\(k)")
            let candHex = CodexCredentialPolicy.tokenDigest(candAT)
            if !preFilter.mightContain(domain: CodexRefreshGuardStore.BurnedChainBloomFilter.accessDomain, digestHex: candHex),
               postFilter.mightContain(domain: CodexRefreshGuardStore.BurnedChainBloomFilter.accessDomain, digestHex: candHex) {
                postOnlyAT = candAT
                break
            }
        }
        let targetPostOnlyAT = try XCTUnwrap(postOnlyAT)
        var cleanRT: String?
        for k in 0..<1000 {
            let candRT = "rt-s45-clean-postfp-\(k)"
            if !postFilter.mightContain(
                domain: CodexRefreshGuardStore.BurnedChainBloomFilter.refreshDomain,
                digestHex: CodexCredentialPolicy.tokenDigest(candRT)
            ) {
                cleanRT = candRT
                break
            }
        }
        let targetCleanRT = try XCTUnwrap(cleanRT)
        let postFPData = try makeAuthData(access: targetPostOnlyAT, refresh: targetCleanRT)
        try postFPData.write(to: fileA)

        let postFPChain = CodexRefreshGuardStore.BurnedChainRecord(
            refreshTokenDigest: CodexCredentialPolicy.tokenDigest(targetCleanRT),
            accessTokenDigest: CodexCredentialPolicy.tokenDigest(targetPostOnlyAT),
            accessTokenIssuedAt: Double(now + 600)
        )
        let chainA = CodexRefreshGuardStore.BurnedChainRecord(
            refreshTokenDigest: CodexCredentialPolicy.tokenDigest("rt-s45-a"),
            accessTokenDigest: CodexCredentialPolicy.tokenDigest(oldAT),
            accessTokenIssuedAt: Double(now - 10 * 86400)
        )
        let stopA = CodexRefreshGuardStore.UnpersistedStopRecord(
            consumedPath: fileA.path,
            consumedTokenFingerprint: fpA,
            credentialTokenFingerprints: [fpA],
            errorCode: "auth_persist_failed",
            errorMessage: "S45 A stop",
            suppressCacheProjection: false
        )
        let stopC = CodexRefreshGuardStore.UnpersistedStopRecord(
            consumedPath: fileC.path,
            consumedTokenFingerprint: fpC,
            credentialTokenFingerprints: [fpC],
            errorCode: "auth_persist_failed",
            errorMessage: "S45 C stop",
            suppressCacheProjection: false
        )
        let guardURL = CodexRefreshGuardStore.guardFileURL(homeDirectory: s45Home.path)
        try fm.createDirectory(at: guardURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        func makeInitialDoc() -> CodexRefreshGuardStore.Document {
            CodexRefreshGuardStore.Document(
                schemaVersion: 1,
                entriesByIdentity: [
                    identityKey: CodexRefreshGuardStore.Entry(
                        burnedChains: [chainA],
                        unpersistedStops: [stopC],
                        archivedExactChains: makeCleanArchive(),
                        capacityExceeded: false
                    ),
                    pathKey: CodexRefreshGuardStore.Entry(
                        unpersistedStops: [stopA],
                        archivedExactChains: archivedTable,
                        overflowFilter: preFilter,
                        overflowEvictedCount: 640,
                        compactedIssuedAtFloor: Double(now - 5000),
                        capacityExceeded: true
                    )
                ]
            )
        }
        func writeGuard(_ doc: CodexRefreshGuardStore.Document) throws {
            try CodexCredentialPolicy.writePrivateAuthData(
                try JSONEncoder().encode(doc),
                to: guardURL,
                homeDirectory: s45Home.path
            )
        }

        // 1. Normal poll (`allowAccessOverflowRecovery: false`): compaction causes a new accessDomain hit -> Pass 3
        // rejects with refresh_token_reused, persists compaction ONLY on pathKey, records 0 verifiedRecoveryChains,
        // preserves Stop A on pathKey, and leaves clean identityKey untouched.
        try writeGuard(makeInitialDoc())
        XCTAssertThrowsError(
            try CodexRefreshGuardStore.completeVerifiedRecovery(
                homeDirectory: s45Home.path,
                applicableIdentityKeys: [identityKey, pathKey],
                credentialPath: fileA.path,
                currentData: postFPData,
                allowAccessOverflowRecovery: false,
                verifiedChain: postFPChain
            )
        ) { err in
            XCTAssertEqual((err as? ProviderError)?.code, "refresh_token_reused")
        }
        guard case .loaded(let doc1) = CodexRefreshGuardStore.load(homeDirectory: s45Home.path),
              let id1 = doc1.entriesByIdentity[identityKey],
              let path1 = doc1.entriesByIdentity[pathKey] else {
            return XCTFail("Expected S45 guard entries after poll rejection")
        }
        XCTAssertFalse(path1.isCapacityExceeded)
        XCTAssertEqual(path1.overflowEvictedCount, 640 + CodexRefreshGuardStore.compactionBatchSize)
        XCTAssertTrue(path1.verifiedRecoveryChains.isEmpty)
        XCTAssertEqual(path1.unpersistedStops.count, 1)
        XCTAssertEqual(path1.unpersistedStops.first?.consumedTokenFingerprint, fpA)
        XCTAssertTrue(path1.matchesBurned(
            accessDigest: postFPChain.accessTokenDigest,
            refreshDigest: postFPChain.refreshTokenDigest,
            credentialRefreshDigest: postFPChain.refreshTokenDigest,
            accessIssuedAt: postFPChain.accessTokenIssuedAt
        ))
        XCTAssertEqual(id1.exactArchivedCount, CodexRefreshGuardStore.maxArchivedExactChainsPerIdentity)
        XCTAssertEqual(id1.overflowEvictedCount, 0)
        XCTAssertNil(id1.overflowFilter)
        XCTAssertNil(id1.compactedIssuedAtFloor)
        XCTAssertTrue(id1.verifiedRecoveryChains.isEmpty)
        XCTAssertEqual(id1.unpersistedStops.count, 1)
        XCTAssertEqual(id1.unpersistedStops.first?.consumedTokenFingerprint, fpC)

        // 2. Explicit reconnect (`allowAccessOverflowRecovery: true`) on that compacted state recovers pathKey
        // and clears ONLY Stop A while keeping clean identityKey untouched.
        try CodexRefreshGuardStore.completeVerifiedRecovery(
            homeDirectory: s45Home.path,
            applicableIdentityKeys: [identityKey, pathKey],
            credentialPath: fileA.path,
            currentData: postFPData,
            allowAccessOverflowRecovery: true,
            verifiedChain: postFPChain
        )
        guard case .loaded(let doc2) = CodexRefreshGuardStore.load(homeDirectory: s45Home.path),
              let id2 = doc2.entriesByIdentity[identityKey],
              let path2 = doc2.entriesByIdentity[pathKey] else {
            return XCTFail("Expected S45 guard entries after reconnect recovery")
        }
        XCTAssertTrue(path2.verifiedRecoveryChains.contains(postFPChain))
        XCTAssertTrue(path2.unpersistedStops.isEmpty)
        XCTAssertEqual(id2.exactArchivedCount, CodexRefreshGuardStore.maxArchivedExactChainsPerIdentity)
        XCTAssertEqual(id2.overflowEvictedCount, 0)
        XCTAssertNil(id2.overflowFilter)
        XCTAssertNil(id2.compactedIssuedAtFloor)
        XCTAssertTrue(id2.verifiedRecoveryChains.isEmpty)
        XCTAssertEqual(id2.unpersistedStops.count, 1)
        XCTAssertEqual(id2.unpersistedStops.first?.consumedTokenFingerprint, fpC)
        XCTAssertTrue(id2.matchesExactBurned(accessDigest: chainA.accessTokenDigest, refreshDigest: chainA.refreshTokenDigest))

        // 3. Explicit reconnect (`allowAccessOverflowRecovery: true`) directly from saturated pre-compaction state
        // succeeds in one step, compacting & verifying ONLY pathKey while leaving clean identityKey untouched.
        try writeGuard(makeInitialDoc())
        try CodexRefreshGuardStore.completeVerifiedRecovery(
            homeDirectory: s45Home.path,
            applicableIdentityKeys: [identityKey, pathKey],
            credentialPath: fileA.path,
            currentData: postFPData,
            allowAccessOverflowRecovery: true,
            verifiedChain: postFPChain
        )
        guard case .loaded(let doc3) = CodexRefreshGuardStore.load(homeDirectory: s45Home.path),
              let id3 = doc3.entriesByIdentity[identityKey],
              let path3 = doc3.entriesByIdentity[pathKey] else {
            return XCTFail("Expected S45 guard entries after direct reconnect")
        }
        XCTAssertFalse(path3.isCapacityExceeded)
        XCTAssertEqual(path3.overflowEvictedCount, 640 + CodexRefreshGuardStore.compactionBatchSize)
        XCTAssertTrue(path3.verifiedRecoveryChains.contains(postFPChain))
        XCTAssertTrue(path3.unpersistedStops.isEmpty)
        XCTAssertEqual(id3.exactArchivedCount, CodexRefreshGuardStore.maxArchivedExactChainsPerIdentity)
        XCTAssertEqual(id3.overflowEvictedCount, 0)
        XCTAssertNil(id3.overflowFilter)
        XCTAssertNil(id3.compactedIssuedAtFloor)
        XCTAssertTrue(id3.verifiedRecoveryChains.isEmpty)
        XCTAssertEqual(id3.unpersistedStops.count, 1)
        XCTAssertEqual(id3.unpersistedStops.first?.consumedTokenFingerprint, fpC)
        XCTAssertTrue(id3.matchesExactBurned(accessDigest: chainA.accessTokenDigest, refreshDigest: chainA.refreshTokenDigest))
    }

    func testClearCodexDesktopSessionCookiesAndTightenPermissions() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("codex-cookie-policy-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let dotCodex = root.appendingPathComponent(".codex", isDirectory: true)
        let defaultDir = root.appendingPathComponent("Library/Application Support/Codex/Default", isDirectory: true)
        let browserDir = root.appendingPathComponent("Library/Application Support/Codex/codex-browser-app", isDirectory: true)
        let nestedBrowserDir = root.appendingPathComponent("Library/Application Support/Codex/Default/Partitions/codex-browser-app", isDirectory: true)
        let mcpSandboxDir = root.appendingPathComponent("Library/Application Support/Codex/Default/Partitions/codex-mcp-app-sandbox%3Ashared", isDirectory: true)
        let archiveDir = root.appendingPathComponent("Library/Application Support/AIUsage/CLIProxyAPI/auth", isDirectory: true)
        try fm.createDirectory(at: dotCodex, withIntermediateDirectories: true)
        try fm.createDirectory(at: defaultDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: browserDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: nestedBrowserDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: mcpSandboxDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: archiveDir, withIntermediateDirectories: true)

        func execSQL(_ path: String, _ sql: String) throws {
            var db: OpaquePointer?
            XCTAssertEqual(sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil), SQLITE_OK)
            defer { if let db { sqlite3_close(db) } }
            XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        }
        func count(_ path: String, whereClause: String) throws -> Int {
            var db: OpaquePointer?
            XCTAssertEqual(sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
            defer { if let db { sqlite3_close(db) } }
            var stmt: OpaquePointer?
            XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM cookies WHERE \(whereClause)", -1, &stmt, nil), SQLITE_OK)
            defer { sqlite3_finalize(stmt) }
            XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
            return Int(sqlite3_column_int(stmt, 0))
        }

        let defaultDB = defaultDir.appendingPathComponent("Cookies").path
        let browserDB = browserDir.appendingPathComponent("Cookies").path
        let nestedBrowserDB = nestedBrowserDir.appendingPathComponent("Cookies").path
        let mcpSandboxDB = mcpSandboxDir.appendingPathComponent("Cookies").path
        let seedSQL = """
            CREATE TABLE cookies(host_key TEXT NOT NULL, name TEXT NOT NULL, value TEXT NOT NULL);
            INSERT INTO cookies(host_key, name, value) VALUES
                ('.chatgpt.com', '_puid', 'old'),
                ('.openai.com', '_cfuvid', 'old'),
                ('github.com', '_gh_sess', 'keep');
            """
        try execSQL(defaultDB, seedSQL)
        try execSQL(browserDB, seedSQL)
        try execSQL(nestedBrowserDB, seedSQL)
        try execSQL(mcpSandboxDB, seedSQL)

        var busyConn: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(nestedBrowserDB, &busyConn, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(busyConn, "BEGIN IMMEDIATE; INSERT INTO cookies(host_key, name, value) VALUES ('lock.invalid', 'k', 'v');", nil, nil, nil), SQLITE_OK)
        XCTAssertThrowsError(try CodexCredentialPolicy.clearCodexDesktopSessionCookies(forCodexDir: dotCodex.path, homeDirectory: root.path)) { error in
            XCTAssertEqual((error as? ProviderError)?.code, "codex_cookie_cleanup_failed")
        }
        // Busy 3rd store must roll back stores #1 and #2 completely (zero partial deletions).
        for db in [defaultDB, browserDB] {
            XCTAssertEqual(try count(db, whereClause: "host_key LIKE '%chatgpt%' OR host_key LIKE '%openai%'"), 2)
        }
        _ = sqlite3_exec(busyConn, "ROLLBACK", nil, nil, nil)
        sqlite3_close(busyConn)

        // Two-phase prepare + rollbackAndClose must leave all 3 stores untouched.
        let preparedRollback = try CodexCredentialPolicy.prepareCodexDesktopSessionCookieCleanup(forCodexDir: dotCodex.path, homeDirectory: root.path)
        preparedRollback.rollbackAndClose()
        for db in [defaultDB, browserDB, nestedBrowserDB] {
            XCTAssertEqual(try count(db, whereClause: "host_key LIKE '%chatgpt%' OR host_key LIKE '%openai%'"), 2)
        }

        // Symlinked store must fail closed with codex_cookie_store_unsafe before touching other stores or symlink target.
        let externalTargetDB = root.appendingPathComponent("external-target-cookies.sqlite").path
        try execSQL(externalTargetDB, seedSQL)
        let symRoot = root.appendingPathComponent("sym-home", isDirectory: true)
        let symCodex = symRoot.appendingPathComponent(".codex", isDirectory: true)
        let symDefaultDir = symRoot.appendingPathComponent("Library/Application Support/Codex/Default", isDirectory: true)
        let symNestedDir = symRoot.appendingPathComponent("Library/Application Support/Codex/Default/Partitions/codex-browser-app", isDirectory: true)
        try fm.createDirectory(at: symCodex, withIntermediateDirectories: true)
        try fm.createDirectory(at: symDefaultDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: symNestedDir, withIntermediateDirectories: true)
        let symDefaultDB = symDefaultDir.appendingPathComponent("Cookies").path
        try execSQL(symDefaultDB, seedSQL)
        try fm.createSymbolicLink(atPath: symNestedDir.appendingPathComponent("Cookies").path, withDestinationPath: externalTargetDB)
        XCTAssertThrowsError(try CodexCredentialPolicy.clearCodexDesktopSessionCookies(forCodexDir: symCodex.path, homeDirectory: symRoot.path)) { error in
            XCTAssertEqual((error as? ProviderError)?.code, "codex_cookie_store_unsafe")
        }
        XCTAssertEqual(try count(symDefaultDB, whereClause: "host_key LIKE '%chatgpt%' OR host_key LIKE '%openai%'"), 2)
        XCTAssertEqual(try count(externalTargetDB, whereClause: "host_key LIKE '%chatgpt%' OR host_key LIKE '%openai%'"), 2)

        let deleted = try CodexCredentialPolicy.clearCodexDesktopSessionCookies(forCodexDir: dotCodex.path, homeDirectory: root.path)
        XCTAssertEqual(deleted, 6)
        for db in [defaultDB, browserDB, nestedBrowserDB] {
            XCTAssertEqual(try count(db, whereClause: "host_key LIKE '%chatgpt%' OR host_key LIKE '%openai%'"), 0)
            XCTAssertEqual(try count(db, whereClause: "host_key = 'github.com'"), 1)
        }
        XCTAssertEqual(try count(mcpSandboxDB, whereClause: "host_key LIKE '%chatgpt%' OR host_key LIKE '%openai%'"), 2)
        XCTAssertEqual(try CodexCredentialPolicy.clearCodexDesktopSessionCookies(forCodexDir: root.appendingPathComponent("other").path, homeDirectory: root.path), 0)

        let authFile = root.appendingPathComponent("managed.json")
        try Data("{}".utf8).write(to: authFile)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: authFile.path)
        XCTAssertEqual(CodexCredentialPolicy.tightenPrivateAuthFilePermissionsIfNeeded(at: authFile, homeDirectory: root.path), .tightened)
        let mode = ((try fm.attributesOfItem(atPath: authFile.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o777
        XCTAssertEqual(mode, 0o600)
        XCTAssertEqual(CodexCredentialPolicy.tightenPrivateAuthFilePermissionsIfNeeded(at: authFile, homeDirectory: root.path), .alreadyPrivate)

        let immutableAuth = root.appendingPathComponent("immutable.json")
        try Data("{}".utf8).write(to: immutableAuth)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: immutableAuth.path)
        XCTAssertEqual(Darwin.chflags(immutableAuth.path, UInt32(UF_IMMUTABLE)), 0)
        defer { _ = Darwin.chflags(immutableAuth.path, 0) }
        XCTAssertEqual(CodexCredentialPolicy.tightenPrivateAuthFilePermissionsIfNeeded(at: immutableAuth, homeDirectory: root.path), .failed(errno: EPERM))

        let archiveFile = archiveDir.appendingPathComponent("archive.json")
        try Data("{}".utf8).write(to: archiveFile)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: archiveFile.path)
        XCTAssertEqual(CodexCredentialPolicy.tightenPrivateAuthFilePermissionsIfNeeded(at: archiveFile, homeDirectory: root.path), .skipped)
        let archiveMode = ((try fm.attributesOfItem(atPath: archiveFile.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o777
        XCTAssertEqual(archiveMode, 0o644)

        // Pending cookie cleanup marker & backup rollback helpers
        XCTAssertFalse(try CodexCredentialPolicy.hasPendingCodexDesktopCookieCleanup(forCodexDir: dotCodex.path, homeDirectory: root.path))
        try CodexCredentialPolicy.clearCodexDesktopCookieCleanupPending(forCodexDir: dotCodex.path, homeDirectory: root.path)
        try CodexCredentialPolicy.markCodexDesktopCookieCleanupPending(forCodexDir: dotCodex.path, homeDirectory: root.path, fm: fm)
        XCTAssertTrue(try CodexCredentialPolicy.hasPendingCodexDesktopCookieCleanup(forCodexDir: dotCodex.path, homeDirectory: root.path))
        let pendingMarkerFile = dotCodex.appendingPathComponent(".aiusage-cookie-cleanup-pending")
        XCTAssertEqual(Darwin.chflags(pendingMarkerFile.path, UInt32(UF_IMMUTABLE)), 0)
        XCTAssertThrowsError(try CodexCredentialPolicy.clearCodexDesktopCookieCleanupPending(forCodexDir: dotCodex.path, homeDirectory: root.path)) { error in
            XCTAssertEqual((error as? ProviderError)?.code, "codex_cookie_cleanup_incomplete")
        }
        XCTAssertTrue(fm.fileExists(atPath: pendingMarkerFile.path))
        XCTAssertEqual(Darwin.chflags(pendingMarkerFile.path, 0), 0)
        try CodexCredentialPolicy.clearCodexDesktopCookieCleanupPending(forCodexDir: dotCodex.path, homeDirectory: root.path)
        XCTAssertFalse(try CodexCredentialPolicy.hasPendingCodexDesktopCookieCleanup(forCodexDir: dotCodex.path, homeDirectory: root.path))

        let symMarker = dotCodex.appendingPathComponent(".aiusage-cookie-cleanup-pending")
        try fm.createSymbolicLink(at: symMarker, withDestinationURL: authFile)
        XCTAssertThrowsError(try CodexCredentialPolicy.hasPendingCodexDesktopCookieCleanup(forCodexDir: dotCodex.path, homeDirectory: root.path)) { error in
            XCTAssertEqual((error as? ProviderError)?.code, "codex_cookie_store_unsafe")
        }
        XCTAssertThrowsError(try CodexCredentialPolicy.clearCodexDesktopCookieCleanupPending(forCodexDir: dotCodex.path, homeDirectory: root.path)) { error in
            XCTAssertEqual((error as? ProviderError)?.code, "codex_cookie_store_unsafe")
        }
        try? fm.removeItem(at: symMarker)

        let rbLive = dotCodex.appendingPathComponent("auth.json")
        let rbBak = dotCodex.appendingPathComponent("auth.json.bak")
        let dataA = Data("{\"account\":\"A\"}".utf8)
        let dataB = Data("{\"account\":\"B\"}".utf8)
        let dataC = Data("{\"account\":\"C\"}".utf8)
        try dataA.write(to: rbLive)
        try dataC.write(to: rbBak)
        let snapBak = try CodexCredentialPolicy.snapshotCodexBackupForRollback(at: rbBak.path, homeDirectory: root.path)
        XCTAssertEqual(snapBak, dataC)
        try dataB.write(to: rbLive)
        try dataA.write(to: rbBak)
        XCTAssertTrue(CodexCredentialPolicy.rollbackNativeAuthAndBackup(targetPath: rbLive.path, existingLiveData: dataA, existingBackupData: snapBak, fm: fm, homeDirectory: root.path))
        XCTAssertEqual(try Data(contentsOf: rbLive), dataA)
        XCTAssertEqual(try Data(contentsOf: rbBak), dataC)

        // When backup was absent, rollback removes newly-created .bak; immutable .bak returns false.
        try fm.removeItem(at: rbBak)
        let snapNil = try CodexCredentialPolicy.snapshotCodexBackupForRollback(at: rbBak.path, homeDirectory: root.path)
        XCTAssertNil(snapNil)
        try dataB.write(to: rbLive)
        try dataA.write(to: rbBak)
        XCTAssertTrue(CodexCredentialPolicy.rollbackNativeAuthAndBackup(targetPath: rbLive.path, existingLiveData: dataA, existingBackupData: snapNil, fm: fm, homeDirectory: root.path))
        XCTAssertFalse(fm.fileExists(atPath: rbBak.path))

        try dataC.write(to: rbBak)
        XCTAssertEqual(Darwin.chflags(rbBak.path, UInt32(UF_IMMUTABLE)), 0)
        defer { _ = Darwin.chflags(rbBak.path, 0) }
        XCTAssertFalse(CodexCredentialPolicy.rollbackNativeAuthAndBackup(targetPath: rbLive.path, existingLiveData: dataA, existingBackupData: dataA, fm: fm, homeDirectory: root.path))

        // Proxy stash restoration: distinct stash D consumed during restore() is restored byte-for-byte; immutable stash returns false.
        _ = Darwin.chflags(rbBak.path, 0)
        let rbStash = dotCodex.appendingPathComponent("auth.json.aiusage.bak")
        let dataD = Data("{\"account\":\"D\"}".utf8)
        try dataA.write(to: rbLive)
        try dataC.write(to: rbBak)
        try dataD.write(to: rbStash)
        let snapStash = try CodexCredentialPolicy.snapshotCodexBackupForRollback(at: rbStash.path, homeDirectory: root.path)
        XCTAssertEqual(snapStash, dataD)
        try dataD.write(to: rbLive)
        try fm.removeItem(at: rbStash)
        try dataB.write(to: rbLive)
        try dataA.write(to: rbBak)
        XCTAssertTrue(CodexCredentialPolicy.rollbackNativeAuthAndBackup(
            targetPath: rbLive.path,
            existingLiveData: dataA,
            existingBackupData: dataC,
            proxyStashPath: rbStash.path,
            existingProxyStashData: snapStash,
            fm: fm,
            homeDirectory: root.path
        ))
        XCTAssertEqual(try Data(contentsOf: rbLive), dataA)
        XCTAssertEqual(try Data(contentsOf: rbBak), dataC)
        XCTAssertEqual(try Data(contentsOf: rbStash), dataD)

        XCTAssertEqual(Darwin.chflags(rbStash.path, UInt32(UF_IMMUTABLE)), 0)
        defer { _ = Darwin.chflags(rbStash.path, 0) }
        XCTAssertFalse(CodexCredentialPolicy.rollbackNativeAuthAndBackup(
            targetPath: rbLive.path,
            existingLiveData: dataA,
            existingBackupData: dataC,
            proxyStashPath: rbStash.path,
            existingProxyStashData: dataB,
            fm: fm,
            homeDirectory: root.path
        ))
        _ = Darwin.chflags(rbStash.path, 0)

        // §15.2: flushLiveAuthToManagedCopies must ignore symlinked auth.json.aiusage.bak (zero managed writes, inode/mtime preserved)
        // and adopt only from a regular non-archive stash.
        let flushManaged = root.appendingPathComponent("managed-flush-a.json")
        let flushTarget = root.appendingPathComponent("external-fresher-a.json")
        let flushStash = dotCodex.appendingPathComponent("auth.json.aiusage.bak")
        let flushNow = Int(Date().timeIntervalSince1970)
        func flushJWT(user: String, account: String, iat: Int) throws -> String {
            let hdr = Data("{\"alg\":\"none\",\"typ\":\"JWT\"}".utf8).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
            let pld = try JSONSerialization.data(withJSONObject: [
                "https://api.openai.com/auth": ["chatgpt_user_id": user, "chatgpt_account_id": account],
                "iat": iat,
            ], options: [.sortedKeys]).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
            return "\(hdr).\(pld).sig"
        }
        func flushNative(refresh: String, iat: Int) throws -> Data {
            let token = try flushJWT(user: "user-flush", account: "acct-flush", iat: iat)
            return try JSONSerialization.data(withJSONObject: [
                "auth_mode": "chatgpt",
                "last_refresh": iat > flushNow - 20 ? "2026-12-03T12:00:00Z" : "2026-12-03T10:00:00Z",
                "tokens": ["access_token": token, "refresh_token": refresh, "id_token": token, "account_id": "acct-flush"],
            ], options: [.sortedKeys])
        }
        let olderFlushA = try flushNative(refresh: "rt-flush-old", iat: flushNow - 120)
        let fresherFlushA = try flushNative(refresh: "rt-flush-fresh", iat: flushNow - 5)
        try olderFlushA.write(to: flushManaged)
        try fresherFlushA.write(to: flushTarget)
        try? fm.removeItem(at: flushStash)
        try fm.createSymbolicLink(at: flushStash, withDestinationURL: flushTarget)
        var beforeSt = stat()
        XCTAssertEqual(Darwin.lstat(flushManaged.path, &beforeSt), 0)
        let flushCred = AccountCredential(
            id: "cred-flush-a",
            providerId: "codex",
            authMethod: .authFile,
            credential: flushManaged.path,
            metadata: ["accountId": "acct-flush", "workspaceUserId": "user-flush"]
        )
        let flushSymCount = CodexCredentialPolicy.flushLiveAuthToManagedCopies(
            candidatePaths: [flushStash.path],
            excludingIdentity: CodexAccountIdentity(accountId: "acct-other", userId: "user-other"),
            loadCredentials: { [flushCred] },
            fm: fm,
            homeDirectory: root.path
        )
        XCTAssertEqual(flushSymCount, 0)
        var afterSt = stat()
        XCTAssertEqual(Darwin.lstat(flushManaged.path, &afterSt), 0)
        XCTAssertEqual(afterSt.st_ino, beforeSt.st_ino)
        XCTAssertEqual(afterSt.st_mtimespec.tv_sec, beforeSt.st_mtimespec.tv_sec)
        XCTAssertEqual(afterSt.st_mtimespec.tv_nsec, beforeSt.st_mtimespec.tv_nsec)
        XCTAssertEqual(try Data(contentsOf: flushManaged), olderFlushA)

        try fm.removeItem(at: flushStash)
        try fresherFlushA.write(to: flushStash)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: flushStash.path)
        let flushRegCount = CodexCredentialPolicy.flushLiveAuthToManagedCopies(
            candidatePaths: [flushStash.path],
            excludingIdentity: CodexAccountIdentity(accountId: "acct-other", userId: "user-other"),
            loadCredentials: { [flushCred] },
            fm: fm,
            homeDirectory: root.path
        )
        XCTAssertEqual(flushRegCount, 1)
        let updatedFlushData = try Data(contentsOf: flushManaged)
        XCTAssertTrue(String(data: updatedFlushData, encoding: .utf8)?.contains("rt-flush-fresh") == true)
    }
}
