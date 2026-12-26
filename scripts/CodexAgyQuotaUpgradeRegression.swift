import Foundation
@testable import QuotaBackend

private nonisolated(unsafe) var activeTempDir: URL?

private func check(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        if let dir = activeTempDir {
            try? FileManager.default.removeItem(at: dir)
        }
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

private func jwt(_ payload: [String: Any]) throws -> String {
    let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
    let b64 = data.base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
    return "e30.\(b64).sig"
}

private final class Round24URLStub: URLProtocol {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var handler: ((URLRequest) -> (Int, Data))?

    static func install(_ handler: @escaping (URLRequest) -> (Int, Data)) {
        lock.lock(); self.handler = handler; lock.unlock()
        URLProtocol.registerClass(Round24URLStub.self)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Round24URLStub.self]
        QuotaHTTP.sessionOverride = URLSession(configuration: config)
    }
    static func uninstall() {
        URLProtocol.unregisterClass(Round24URLStub.self)
        QuotaHTTP.sessionOverride = nil
        lock.lock(); self.handler = nil; lock.unlock()
    }
    override class func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host?.lowercased() else { return false }
        return host == "chatgpt.com" || host == "auth.openai.com"
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock(); let fn = Self.handler; Self.lock.unlock()
        guard let url = request.url, let (code, data) = fn?(request),
              let resp = HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: ["Content-Type": "application/json"]) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotLoadFromNetwork))
            return
        }
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@main
struct CodexAgyQuotaUpgradeRegression {
    static func main() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aiusage-codex-agy-upgrade-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        activeTempDir = tempDir
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let now = Int(Date().timeIntervalSince1970)
        var executed = 0
        var skipped = 0

        // 1. Workspace-switched auth JSON (Plus id_token retained + Business access_token + tokens.account_id)
        let plusId = try jwt([
            "email": "dual@example.invalid",
            "sub": "google-oauth2|dual",
            "iat": now - 10_000,
            "exp": now - 3_600,
            "https://api.openai.com/auth": [
                "chatgpt_account_id": "plus-ws",
                "chatgpt_plan_type": "plus",
                "chatgpt_user_id": "user-dual"
            ]
        ])
        let bizAccess = try jwt([
            "iat": now - 100,
            "exp": now + 86_400,
            "https://api.openai.com/auth": [
                "chatgpt_account_id": "biz-ws",
                "chatgpt_plan_type": "team",
                "chatgpt_user_id": "user-dual",
                "chatgpt_account_is_fedramp": true
            ]
        ])
        let bizRefreshed = try jwt([
            "iat": now,
            "exp": now + 172_800,
            "https://api.openai.com/auth": [
                "chatgpt_account_id": "biz-ws",
                "chatgpt_plan_type": "team",
                "chatgpt_user_id": "user-dual",
                "chatgpt_account_is_fedramp": true
            ]
        ])
        let switchedJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "other_sessions": [["account_id": "saved-other"]],
            "tokens": [
                "account_id": "biz-ws",
                "access_token": bizAccess,
                "id_token": plusId,
                "refresh_token": "rt-biz-1",
                "login_owner_id": "owner-123",
                "oauth_provenance": ["issuer": "https://auth.openai.com", "client_id": "app_custom_client"]
            ]
        ]
        let switchedURL = tempDir.appendingPathComponent("switched.json")
        try JSONSerialization.data(withJSONObject: switchedJSON, options: .sortedKeys).write(to: switchedURL)

        let id = CodexAccountIdentity(authJSON: switchedJSON)
        check(id.accountId == "biz-ws", "identity.accountId == biz-ws (got \(id.accountId ?? "nil"))")
        check(id.userId == "user-dual", "identity.userId == user-dual")
        check(id.email == "dual@example.invalid", "identity.email == dual@example.invalid")
        check(CodexAccountIdentity.effectiveJWTPlanType(fromAuthJSON: switchedJSON) == "team", "effectiveJWTPlanType == team")
        let principal = CodexAccountIdentity.rendererPrincipal(fromAuthJSON: switchedJSON)
        check(principal?.accountId == "biz-ws" && principal?.userId == "user-dual", "rendererPrincipal matches active Business workspace")
        let sel = CodexCredentialPolicy.resolveEffectiveAuthSelection(from: switchedJSON)
        check(sel?.isWorkspaceSwitched == true && sel?.idConflictsWithAccess == false && sel?.idToken == plusId, "resolveEffectiveAuthSelection flags workspace switch cleanly")
        check(CodexQuotaPollingPolicy.verifiedNativeIdentity(atPath: switchedURL.path)?.nativeKey == "codex:account:biz-ws:user:user-dual", "verifiedNativeIdentity resolves Business")
        executed += 1

        // 2. CodexProvider loadCredentials, fetchUsage, X-OpenAI-Fedramp, and new wham/usage fields
        let provider = CodexProvider(homeDirectory: tempDir.path)
        let creds = try provider.loadCredentials(from: switchedURL.path)
        check(!creds.hasInternalIdentityConflict, "hasInternalIdentityConflict == false")
        check(creds.accountId == "biz-ws" && creds.jwtPlanType == "team" && creds.isFedrampAccount, "loadCredentials fields")
        check(creds.oauthIssuer == "https://auth.openai.com" && creds.oauthClientId == "app_custom_client", "oauth_provenance decoded")

        let usageJSON = try JSONSerialization.jsonObject(with: Data("""
        {"plan_type":"hc_consumption",
         "rate_limit":{"allowed":false,"limit_reached":true,"primary_window":{"used_percent":25,"limit_window_seconds":18000}},
         "rate_limit_reached_type":{"kind":"workspace_owner_credits_depleted"},
         "spend_control":{"reached":true},
         "additional_rate_limits":[{"limit_name":"gpt-5.3-codex-spark","metered_feature":"codex_spark","normal_model_slug":"gpt-5.3-codex",
           "rate_limit":{"primary_window":{"used_percent":10,"limit_window_seconds":18000}}}]}
        """.utf8)) as! [String: Any]
        let parsedUsage = provider.parseResponse(
            usageJSON,
            accountId: creds.accountId,
            source: SourceInfo(mode: "oauth", type: "codex-auth-json"),
            fallbackEmail: creds.accountEmail,
            jwtPlanType: creds.jwtPlanType,
            jwtUserId: creds.jwtUserId
        )
        check(parsedUsage.accountPlan == "Enterprise", "hc_consumption -> Enterprise")
        check(CodexProvider.workspaceType(fromPlan: "law") == "Enterprise", "law -> Enterprise")
        check(CodexProvider.workspaceType(fromPlan: "finserv") == "Enterprise", "finserv -> Enterprise")
        check(CodexProvider.workspaceType(fromPlan: "enterprise_cbp_trial") == "Enterprise", "enterprise_cbp_trial -> Enterprise")
        let normalizedCodex = UsageNormalizer.normalize(provider: provider, usage: parsedUsage)
        check(normalizedCodex.status == "critical", "limit_reached_type escalates status to critical")
        check(normalizedCodex.metrics.first { $0.label == "Limit State" }?.value == "Workspace credits depleted", "Limit State metric")
        let extra = parsedUsage.extra["extraWindows"]?.value as? [AnyCodable]
        let firstExtra = extra?.first?.value as? [String: AnyCodable]
        check(firstExtra?["normalModelSlug"]?.value as? String == "gpt-5.3-codex", "normalModelSlug preserved")
        check(firstExtra?["meteredFeature"]?.value as? String == "codex_spark", "meteredFeature preserved")
        executed += 1

        // 3. persistRefreshedCredentials keeps other_sessions, login_owner_id, oauth_provenance
        let refreshedCreds = CodexProvider.Credentials(
            authFile: switchedURL.path,
            accessToken: bizRefreshed,
            refreshToken: "rt-biz-2",
            idToken: plusId,
            accountId: "biz-ws",
            accountEmail: "dual@example.invalid",
            jwtPlanType: "team",
            jwtUserId: "user-dual",
            needsRefresh: false,
            isApiKeyMode: false,
            isFedrampAccount: true,
            oauthIssuer: "https://auth.openai.com",
            oauthClientId: "app_custom_client"
        )
        let persistedData = provider.persistRefreshedCredentials(refreshedCreds, replacing: creds, to: switchedURL.path)
        check(persistedData != nil, "persistRefreshedCredentials succeeded")
        let persistedJSON = try JSONSerialization.jsonObject(with: Data(contentsOf: switchedURL)) as! [String: Any]
        check(persistedJSON["other_sessions"] != nil, "other_sessions preserved")
        let pTokens = persistedJSON["tokens"] as! [String: Any]
        check(pTokens["login_owner_id"] as? String == "owner-123", "login_owner_id preserved")
        check(pTokens["oauth_provenance"] != nil, "oauth_provenance preserved")
        executed += 1

        // 4. Negative security checks: mismatched user, missing explicit account, wrong explicit account, legacy sub, mismatched email, iat ordering, SSRF issuer
        let otherUser = try jwt(["iat": now - 10_000, "https://api.openai.com/auth": ["chatgpt_account_id": "plus-ws", "chatgpt_user_id": "user-evil"]])
        let otherEmail = try jwt(["iat": now - 10_000, "email": "evil@example.invalid", "https://api.openai.com/auth": ["chatgpt_account_id": "plus-ws", "chatgpt_user_id": "user-dual"]])
        let sameIatId = try jwt(["iat": now - 100, "email": "dual@example.invalid", "https://api.openai.com/auth": ["chatgpt_account_id": "plus-ws", "chatgpt_user_id": "user-dual"]])
        let newerIatId = try jwt(["iat": now, "email": "dual@example.invalid", "https://api.openai.com/auth": ["chatgpt_account_id": "plus-ws", "chatgpt_user_id": "user-dual"]])
        let missingIatId = try jwt(["email": "dual@example.invalid", "exp": now - 3_600, "https://api.openai.com/auth": ["chatgpt_account_id": "plus-ws", "chatgpt_user_id": "user-dual"]])
        let legacySub = try jwt(["iat": now - 10_000, "sub": "legacy-1", "https://api.openai.com/auth": ["chatgpt_account_id": "plus-ws"]])
        check(!CodexAccountIdentity.isWorkspaceSwitchedTokenPair(accessToken: bizAccess, idToken: otherUser, explicitAccountId: "biz-ws"), "rejects different userId")
        check(!CodexAccountIdentity.isWorkspaceSwitchedTokenPair(accessToken: bizAccess, idToken: plusId, explicitAccountId: nil), "rejects missing explicitAccountId")
        check(!CodexAccountIdentity.isWorkspaceSwitchedTokenPair(accessToken: bizAccess, idToken: plusId, explicitAccountId: "plus-ws"), "rejects explicitAccountId matching old id_token")
        check(!CodexAccountIdentity.isWorkspaceSwitchedTokenPair(accessToken: bizAccess, idToken: legacySub, explicitAccountId: "biz-ws"), "rejects legacy sub")
        let bizAccessWithEmail = try jwt([
            "email": "dual@example.invalid",
            "iat": now - 100,
            "exp": now + 86_400,
            "https://api.openai.com/auth": [
                "chatgpt_account_id": "biz-ws",
                "chatgpt_plan_type": "team",
                "chatgpt_user_id": "user-dual"
            ]
        ])
        check(!CodexAccountIdentity.isWorkspaceSwitchedTokenPair(accessToken: bizAccessWithEmail, idToken: otherEmail, explicitAccountId: "biz-ws"), "rejects email mismatch")
        check(!CodexAccountIdentity.isWorkspaceSwitchedTokenPair(accessToken: bizAccess, idToken: sameIatId, explicitAccountId: "biz-ws"), "rejects same iat")
        check(!CodexAccountIdentity.isWorkspaceSwitchedTokenPair(accessToken: bizAccess, idToken: newerIatId, explicitAccountId: "biz-ws"), "rejects newer id_token iat")
        check(!CodexAccountIdentity.isWorkspaceSwitchedTokenPair(accessToken: bizAccess, idToken: missingIatId, explicitAccountId: "biz-ws"), "rejects missing id_token iat")
        check(CodexAccountIdentity.isWorkspaceSwitchedTokenPair(accessToken: bizAccess, idToken: plusId, explicitAccountId: "biz-ws"), "allows access_token without email claim")
        check(CodexProvider.resolveRefreshURL(forIssuer: "https://auth.openai.com")?.absoluteString == "https://auth.openai.com/oauth/token", "allows https://auth.openai.com issuer")
        for bad in ["http://auth.openai.com", "https://gov.openai.com", "https://api.openai.com/unrelated", "https://evil.example.com", "https://auth.openai.com.evil.com", "https://u:p@auth.openai.com", "https://auth.openai.com/a/../b", "https://auth.openai.com?x=1"] {
            let resolved = CodexProvider.resolveOAuthEndpoint(issuer: bad, clientId: "app_untrusted")
            check(!resolved.usedProvenance && resolved.url?.absoluteString == CodexProvider.refreshURL && resolved.clientId == CodexProvider.oauthClientId, "rejects unsafe issuer and client_id: \(bad)")
        }

        // #1: Refresh-only conflicting root container must NEVER lend refresh_token to nested switched pair
        let crossAcctJSON: [String: Any] = [
            "account_id": "other-ws-c",
            "refresh_token": "rt-other-c",
            "oauth_provenance": ["issuer": "https://auth.openai.com", "client_id": "app_other_c"],
            "tokens": [
                "account_id": "biz-ws",
                "access_token": bizAccess,
                "id_token": plusId
            ]
        ]
        let crossSel = CodexCredentialPolicy.resolveEffectiveAuthSelection(from: crossAcctJSON)
        check(crossSel == nil || (crossSel?.groupsConflict == true && crossSel?.refreshToken == nil), "blocks cross-account refresh_token borrowing")

        // #1b: Identity-less refresh-only root container must NEVER lend refresh_token across layouts
        let idlessRootJSON: [String: Any] = [
            "refresh_token": "rt-unproven",
            "tokens": [
                "account_id": "biz-ws",
                "access_token": bizAccess,
                "id_token": plusId
            ]
        ]
        let idlessSel = CodexCredentialPolicy.resolveEffectiveAuthSelection(from: idlessRootJSON)
        check(idlessSel?.refreshToken == nil, "blocks identity-less refresh_token borrowing across containers")

        // #1c: Root explicit identity conflict with nested-only file blocks root identity fallback
        let rootConflictNestedJSON: [String: Any] = [
            "account_id": "other-ws-root",
            "email": "other@example.invalid",
            "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "tokens": [
                "account_id": "biz-ws",
                "access_token": bizAccess
            ]
        ]
        let rootConflictSel = CodexCredentialPolicy.resolveEffectiveAuthSelection(from: rootConflictNestedJSON)
        check(rootConflictSel?.rootConflictsWithSelected == true, "flags root explicit identity conflict on nested-only file")
        let rootConflictURL = tempDir.appendingPathComponent("root-conflict-nested.json")
        try JSONSerialization.data(withJSONObject: rootConflictNestedJSON).write(to: rootConflictURL)
        let rootConflictCreds = try provider.loadCredentials(from: rootConflictURL.path)
        check(rootConflictCreds.accountId == "biz-ws" && rootConflictCreds.accountEmail == nil, "root explicit conflict blocks root email/account fallback")
        let rootConflictIdentity = CodexAccountIdentity(authJSON: rootConflictNestedJSON)
        check(rootConflictIdentity.accountId == "biz-ws" && rootConflictIdentity.email == nil, "CodexAccountIdentity suppresses conflicting root email")
        let flatConflictJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "account_id": "other-ws-root",
            "email": "evil@example.invalid",
            "access_token": bizAccess
        ]
        let flatConflictId = CodexAccountIdentity(authJSON: flatConflictJSON)
        check(flatConflictId.accountId == "biz-ws" && flatConflictId.email == nil, "CodexAccountIdentity suppresses conflicting flat explicit root email")
        let flatConflictURL = tempDir.appendingPathComponent("flat-conflict.json")
        try JSONSerialization.data(withJSONObject: flatConflictJSON).write(to: flatConflictURL)
        let flatConflictCreds = try provider.loadCredentials(from: flatConflictURL.path)
        check(flatConflictCreds.accountId == "biz-ws" && flatConflictCreds.accountEmail == nil, "loadCredentials suppresses conflicting flat explicit root email")
        let flatConflictUsage = provider.parseResponse(
            ["plan_type": "team"],
            accountId: flatConflictCreds.accountId,
            source: SourceInfo(mode: "oauth", type: "auth_file"),
            fallbackEmail: flatConflictCreds.accountEmail,
            jwtPlanType: flatConflictCreds.jwtPlanType,
            jwtUserId: flatConflictCreds.jwtUserId
        )
        check(flatConflictUsage.accountEmail == nil, "parseResponse keeps conflicting flat root email nil when omitted")

        // Round 4 P2: rendererPrincipal must NOT borrow stale nested tokens.account_id for flat-preferred workspace switch
        let mismatchedFlatSwitchJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "access_token": bizAccess,
            "id_token": plusId,
            "tokens": ["account_id": "biz-ws"]
        ]
        let mismatchedSwitchId = CodexAccountIdentity(authJSON: mismatchedFlatSwitchJSON)
        check(mismatchedSwitchId.accountId == nil && mismatchedSwitchId.userId == nil, "flat switch without flat account_id rejects stale nested tokens.account_id in CodexAccountIdentity")
        check(CodexAccountIdentity.rendererPrincipal(fromAuthJSON: mismatchedFlatSwitchJSON) == nil && CodexAccountIdentity.rendererOwnerHash(fromAuthJSON: mismatchedFlatSwitchJSON) == nil, "rendererPrincipal rejects stale nested tokens.account_id for flat switch")

        // Round 2 P1 #1 & #2: Conflicting secondary JWT pair + matching explicit metadata & identity-less secondary access
        let evilAccess = try jwt(["iat": now - 500, "exp": now + 3600, "https://api.openai.com/auth": ["chatgpt_account_id": "evil-ws", "chatgpt_user_id": "user-evil"]])
        let evilOtherId = try jwt(["iat": now - 500, "exp": now + 3600, "https://api.openai.com/auth": ["chatgpt_account_id": "biz-ws", "chatgpt_user_id": "user-other"]])
        let idlessAccess = try jwt(["iat": now - 500, "exp": now + 3600])
        let conflictingDonorJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "account_id": "biz-ws",
            "chatgpt_user_id": "user-dual",
            "access_token": evilAccess,
            "id_token": evilOtherId,
            "refresh_token": "rt-evil-donor",
            "tokens": ["account_id": "biz-ws", "access_token": bizAccess]
        ]
        let donorSel = CodexCredentialPolicy.resolveEffectiveAuthSelection(from: conflictingDonorJSON)
        check(donorSel?.refreshToken == nil, "conflicting secondary JWT pair cannot lend refresh_token via matching explicit metadata")
        let donorURL = tempDir.appendingPathComponent("conflicting-donor.json")
        try JSONSerialization.data(withJSONObject: conflictingDonorJSON).write(to: donorURL)
        let donorCreds = try provider.loadCredentials(from: donorURL.path)
        check(donorCreds.refreshToken == nil && donorCreds.sameSecondAlternateCredentials == nil, "conflicting donor has nil refreshToken and nil alternate")

        let bizAccessDualEmail = try jwt([
            "email": "dual@example.invalid",
            "iat": now - 100,
            "exp": now + 86_400,
            "https://api.openai.com/auth": [
                "chatgpt_account_id": "biz-ws",
                "chatgpt_plan_type": "team",
                "chatgpt_user_id": "user-dual",
                "chatgpt_account_is_fedramp": true
            ]
        ])
        let explicitMatchCheck = CodexAccountIdentity(accountId: "biz-ws", userId: nil, email: "dual@example.invalid")
            .matches(CodexAccountIdentity(accountId: "biz-ws", userId: "user-dual", email: "dual@example.invalid"))
        check(explicitMatchCheck, "fixture verifies explicit metadata matches primary JWT email before asserting claimless donor rejection")
        let idlessDonorJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "account_id": "biz-ws",
            "email": "dual@example.invalid",
            "access_token": idlessAccess,
            "refresh_token": "rt-idless",
            "tokens": ["account_id": "biz-ws", "access_token": bizAccessDualEmail]
        ]
        let idlessDonorURL = tempDir.appendingPathComponent("idless-donor.json")
        try JSONSerialization.data(withJSONObject: idlessDonorJSON).write(to: idlessDonorURL)
        let idlessDonorCreds = try provider.loadCredentials(from: idlessDonorURL.path)
        check(idlessDonorCreds.refreshToken == nil && idlessDonorCreds.sameSecondAlternateCredentials == nil, "identity-less secondary access with matching explicit metadata cannot become alternate or lend refresh")

        // Round 3 P2 #2: Borrowed refresh uses donor oauth_provenance; camelCase flat accessToken synced
        let borrowedURL = tempDir.appendingPathComponent("borrowed-prov.json")
        let borrowedJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "account_id": "biz-ws",
            "chatgpt_user_id": "user-dual",
            "refresh_token": "rt-donor",
            "oauth_provenance": ["issuer": "https://auth.openai.com", "client_id": "app_donor_client"],
            "tokens": [
                "account_id": "biz-ws",
                "access_token": bizAccess,
                "oauth_provenance": ["issuer": "https://auth.openai.com", "client_id": "app_primary_client"]
            ]
        ]
        try JSONSerialization.data(withJSONObject: borrowedJSON).write(to: borrowedURL)
        let borrowedCreds = try provider.loadCredentials(from: borrowedURL.path)
        check(borrowedCreds.refreshToken == "rt-donor" && borrowedCreds.oauthClientId == "app_donor_client", "borrowed refresh uses donor oauth_provenance")

        // Round 4 P2: Independent refresh chains do NOT inherit older flat root oauth_provenance
        let independentProvURL = tempDir.appendingPathComponent("independent-prov.json")
        let independentProvJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "account_id": "biz-ws",
            "chatgpt_user_id": "user-dual",
            "access_token": try jwt(["iat": now - 500, "exp": now + 86_400, "https://api.openai.com/auth": ["chatgpt_account_id": "biz-ws", "chatgpt_plan_type": "team", "chatgpt_user_id": "user-dual"]]),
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
        check(independentCreds.refreshToken == "rt-nested-new" && independentCreds.oauthClientId == nil, "independent refresh chain does not inherit older flat root oauth_provenance")

        // Round 4 P2 #2: Consumed refresh-only root donor cleanup (onlyConsumedChain true & false) + non-switched camelCase accountId
        for onlyConsumed in [true, false] {
            let donorCleanURL = tempDir.appendingPathComponent("donor-clean-\(onlyConsumed).json")
            try JSONSerialization.data(withJSONObject: borrowedJSON).write(to: donorCleanURL)
            let origDonor = try provider.loadCredentials(from: donorCleanURL.path)
            let rotatedDonor = CodexProvider.Credentials(
                authFile: donorCleanURL.path, accessToken: bizRefreshed, refreshToken: "rt-donor-new", idToken: nil,
                accountId: "biz-ws", accountEmail: nil, jwtPlanType: "team", jwtUserId: "user-dual",
                needsRefresh: false, isApiKeyMode: false, oauthIssuer: "https://auth.openai.com", oauthClientId: "app_donor_client"
            )
            check(provider.persistRefreshedCredentials(rotatedDonor, replacing: origDonor, to: donorCleanURL.path, onlyConsumedChain: onlyConsumed, consumedAccessToken: origDonor.accessToken, consumedRefreshToken: origDonor.refreshToken) != nil, "donor cleanup persist succeeds (onlyConsumed=\(onlyConsumed))")
            let cleaned = try JSONSerialization.jsonObject(with: Data(contentsOf: donorCleanURL)) as! [String: Any]
            check(cleaned["refresh_token"] == nil && cleaned["refreshToken"] == nil && cleaned["oauth_provenance"] == nil, "consumed refresh-only root donor removed (onlyConsumed=\(onlyConsumed))")
            check((cleaned["tokens"] as? [String: Any])?["refresh_token"] as? String == "rt-donor-new", "nested tokens updated after root donor refresh (onlyConsumed=\(onlyConsumed))")
        }
        let nonSwitchedAcctURL = tempDir.appendingPathComponent("nonswitched-acct.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": "2020-01-01T00:00:00Z",
            "accountId": "biz-ws", "accessToken": bizAccess, "refreshToken": "rt-old",
            "tokens": ["accountId": "biz-ws", "access_token": bizAccess, "refresh_token": "rt-old"]
        ]).write(to: nonSwitchedAcctURL)
        let nonSwitchedOrig = try provider.loadCredentials(from: nonSwitchedAcctURL.path)
        let nonSwitchedNew = CodexProvider.Credentials(
            authFile: nonSwitchedAcctURL.path, accessToken: bizRefreshed, refreshToken: "rt-new", idToken: nil,
            accountId: "biz-ws", accountEmail: nil, jwtPlanType: "team", jwtUserId: "user-dual",
            needsRefresh: false, isApiKeyMode: false, oauthIssuer: "https://auth.openai.com", oauthClientId: "app_new_nested"
        )
        check(provider.persistRefreshedCredentials(nonSwitchedNew, replacing: nonSwitchedOrig, to: nonSwitchedAcctURL.path) != nil, "non-switched camelCase accountId persist succeeds")
        let nonSwitchedAfter = try JSONSerialization.jsonObject(with: Data(contentsOf: nonSwitchedAcctURL)) as! [String: Any]
        check(nonSwitchedAfter["accountId"] == nil && nonSwitchedAfter["account_id"] as? String == "biz-ws" && (nonSwitchedAfter["tokens"] as? [String: Any])?["accountId"] == nil && (nonSwitchedAfter["tokens"] as? [String: Any])?["account_id"] as? String == "biz-ws", "non-switched camelCase accountId normalized and stripped")

        // Round 4 P1: Same-second access-only alternate preserves sole camelCase refreshToken & oauth_provenance
        let sameSecA = try jwt(["jti": "flat-a", "iat": now, "exp": now + 86_400, "https://api.openai.com/auth": ["chatgpt_account_id": "biz-ws", "chatgpt_plan_type": "team", "chatgpt_user_id": "user-dual"]])
        let sameSecB = try jwt(["jti": "nested-b", "iat": now, "exp": now + 86_400, "https://api.openai.com/auth": ["chatgpt_account_id": "biz-ws", "chatgpt_plan_type": "team", "chatgpt_user_id": "user-dual"]])
        let soleRefreshURL = tempDir.appendingPathComponent("sole-camel-refresh.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "account_id": "biz-ws", "accessToken": sameSecA, "refreshToken": "rt-camel-only",
            "oauth_provenance": ["issuer": "https://auth.openai.com", "client_id": "app_camel_client"],
            "tokens": ["account_id": "biz-ws", "access_token": sameSecB]
        ]).write(to: soleRefreshURL)
        let soleOrig = try provider.loadCredentials(from: soleRefreshURL.path)
        let soleAlt = soleOrig.sameSecondAlternateCredentials!
        check(provider.persistRefreshedCredentials(soleAlt, replacing: soleOrig, to: soleRefreshURL.path) != nil, "same-second access-only alternate persist succeeds")
        let soleAfter = try JSONSerialization.jsonObject(with: Data(contentsOf: soleRefreshURL)) as! [String: Any]
        check(soleAfter["accessToken"] == nil && soleAfter["access_token"] as? String == sameSecB && soleAfter["refreshToken"] as? String == "rt-camel-only" && (soleAfter["oauth_provenance"] as? [String: Any])?["client_id"] as? String == "app_camel_client", "sole camelCase refreshToken and provenance preserved and access_token healed after access-only alternate persist")
        let soleReloaded = try provider.loadCredentials(from: soleRefreshURL.path)
        check(soleReloaded.accessToken == sameSecB && soleReloaded.refreshToken == "rt-camel-only" && soleReloaded.oauthClientId == "app_camel_client", "reloaded sole camelCase refreshToken, provenance, and healed accessToken intact")

        // Round 5 P1 #1: Alice JWT + conflicting Bob root email + Bob secondary JWT must NEVER borrow refresh or become alternate
        let aliceAccess = try jwt(["iat": now, "exp": now + 86_400, "https://api.openai.com/auth": ["chatgpt_account_id": "ws-shared", "chatgpt_plan_type": "team", "chatgpt_user_id": "user-alice"]])
        let bobSecondary = try jwt(["iat": now - 10, "exp": now + 86_400, "email": "bob@example.invalid", "https://api.openai.com/auth": ["chatgpt_account_id": "ws-shared"]])
        for includeBobRootUser in [true, false] {
            var aliceBob: [String: Any] = [
                "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
                "email": "bob@example.invalid", "access_token": aliceAccess,
                "tokens": ["account_id": "ws-shared", "access_token": bobSecondary, "refresh_token": "rt-bob"]
            ]
            if includeBobRootUser { aliceBob["chatgpt_user_id"] = "user-bob" }
            let abSel = CodexCredentialPolicy.resolveEffectiveAuthSelection(from: aliceBob)
            check(abSel?.refreshToken == nil, "Alice/Bob conflicting flat email blocks refresh borrowing (bobRootUser=\(includeBobRootUser))")
            let abURL = tempDir.appendingPathComponent("alice-bob-\(includeBobRootUser).json")
            try JSONSerialization.data(withJSONObject: aliceBob).write(to: abURL)
            let abCreds = try provider.loadCredentials(from: abURL.path)
            check(abCreds.refreshToken == nil && abCreds.sameSecondAlternateCredentials == nil, "Alice/Bob conflicting flat email blocks donor refresh and alternate (bobRootUser=\(includeBobRootUser))")
        }

        // Round 5 P2 #1: Snapshot reconciliation must NOT copy root-only R1 provenance onto independent nested R2
        let r1r2SrcURL = tempDir.appendingPathComponent("r1-r2-src.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "refresh_token": "rt-root-r1",
            "oauth_provenance": ["issuer": "https://auth.openai.com", "client_id": "app_root_c1"],
            "tokens": ["account_id": "biz-ws", "access_token": bizRefreshed, "refresh_token": "rt-nested-r2"]
        ]).write(to: r1r2SrcURL)
        let r1r2CopyURL = tempDir.appendingPathComponent("r1-r2-copy.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": "2020-01-01T00:00:00Z",
            "tokens": ["account_id": "biz-ws", "access_token": bizAccess, "refresh_token": "rt-old-copy"]
        ]).write(to: r1r2CopyURL)
        let r1r2Flushed = CodexCredentialPolicy.flushLiveAuthToManagedCopies(
            candidatePaths: [r1r2SrcURL.path],
            excludingIdentity: CodexAccountIdentity(accountId: "other", userId: "other"),
            loadCredentials: { [AccountCredential(providerId: "codex", authMethod: .authFile, credential: r1r2CopyURL.path, metadata: ["accountId": "biz-ws", "workspaceUserId": "user-dual"])] },
            homeDirectory: tempDir.path
        )
        check(r1r2Flushed == 1, "R1/R2 snapshot reconciliation updated copy")
        let healedR1R2 = try JSONSerialization.jsonObject(with: Data(contentsOf: r1r2CopyURL)) as! [String: Any]
        check(healedR1R2["oauth_provenance"] == nil && (healedR1R2["tokens"] as? [String: Any])?["oauth_provenance"] == nil && (healedR1R2["tokens"] as? [String: Any])?["refresh_token"] as? String == "rt-nested-r2", "R1/R2 reconciliation does not inherit root-only OAuth provenance")

        // Round 5 P2 #2: Mixed empty snake-case refresh_token + non-empty camelCase refreshToken
        let mixedAlias: [String: Any] = [
            "auth_mode": "chatgpt", "account_id": "biz-ws",
            "refresh_token": "", "refreshToken": "independent-refresh",
            "tokens": ["access_token": bizAccess, "id_token": plusId]
        ]
        check(CodexCredentialPolicy.resolveEffectiveAuthSelection(from: mixedAlias)?.isWorkspaceSwitched == false, "mixed refresh aliases block workspace switch in effective selection")
        check(CodexAccountIdentity(authJSON: mixedAlias).accountId == nil && CodexAccountIdentity.rendererPrincipal(fromAuthJSON: mixedAlias) == nil && CodexAccountIdentity.rendererOwnerHash(fromAuthJSON: mixedAlias) == nil, "mixed refresh aliases block root account fallback in rendererPrincipal")

        // Round 5 P2 #3: effectiveDisplayPlanType prefers selected flat root plan_type over conflicting older nested plan_type
        let bizNoPlanFlat = try jwt(["iat": now, "exp": now + 86_400, "https://api.openai.com/auth": ["chatgpt_account_id": "biz-ws", "chatgpt_user_id": "user-dual"]])
        let plusOlderNested = try jwt(["iat": now - 500, "exp": now + 86_400, "https://api.openai.com/auth": ["chatgpt_account_id": "plus-ws", "chatgpt_user_id": "user-dual"]])
        var planLeak: [String: Any] = [
            "auth_mode": "chatgpt", "plan_type": "team", "access_token": bizNoPlanFlat,
            "tokens": ["account_id": "plus-ws", "plan_type": "plus", "access_token": plusOlderNested]
        ]
        check(CodexAccountIdentity.effectiveDisplayPlanType(fromAuthJSON: planLeak) == "team", "effectiveDisplayPlanType returns flat root team over conflicting nested plus")
        planLeak.removeValue(forKey: "plan_type")
        check(CodexAccountIdentity.effectiveDisplayPlanType(fromAuthJSON: planLeak) == nil, "effectiveDisplayPlanType suppresses conflicting nested plus when flat root omits plan_type")

        // Round 6 P1 #1: Reversed Alice/Bob layout (nested primary Alice JWT + Bob nested container email + flat donor Bob JWT)
        for includeBobNestedUser in [true, false] {
            var nestedPrimary: [String: Any] = ["account_id": "ws-shared", "email": "bob@example.invalid", "access_token": aliceAccess]
            if includeBobNestedUser { nestedPrimary["chatgpt_user_id"] = "user-bob" }
            let revAliceBob: [String: Any] = [
                "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
                "access_token": bobSecondary, "refresh_token": "rt-bob",
                "tokens": nestedPrimary
            ]
            let revSel = CodexCredentialPolicy.resolveEffectiveAuthSelection(from: revAliceBob)
            check(revSel?.refreshToken == nil, "reversed Alice/Bob blocks refresh borrowing (bobNestedUser=\(includeBobNestedUser))")
            let revURL = tempDir.appendingPathComponent("alice-bob-rev-\(includeBobNestedUser).json")
            try JSONSerialization.data(withJSONObject: revAliceBob).write(to: revURL)
            let revCreds = try provider.loadCredentials(from: revURL.path)
            check(revCreds.refreshToken == nil && revCreds.sameSecondAlternateCredentials == nil, "reversed Alice/Bob blocks donor refresh and alternate (bobNestedUser=\(includeBobNestedUser))")
        }

        // Round 6 P2 #1: reconcileSameIdentityAuthData preserves valid sole root refresh donor and donor provenance
        let borrowedData = try JSONSerialization.data(withJSONObject: borrowedJSON)
        let reconciledBorrowed = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: borrowedData,
            expectedIdentity: CodexAccountIdentity(accountId: "biz-ws", userId: "user-dual"),
            candidatePaths: []
        )
        let recTokens = reconciledBorrowed.nativeJSON["tokens"] as? [String: Any]
        check(reconciledBorrowed.isValidBaseline && reconciledBorrowed.nativeJSON["refresh_token"] == nil && recTokens?["refresh_token"] as? String == "rt-donor" && (recTokens?["oauth_provenance"] as? [String: Any])?["client_id"] as? String == "app_donor_client", "reconcileSameIdentityAuthData preserves valid sole root refresh donor and donor provenance")

        // Round 6 P2 #2: Shared refresh token across dual layouts preserves root OAuth provenance in loadCredentials and reconciliation
        let sharedProvURL = tempDir.appendingPathComponent("shared-refresh-prov.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "account_id": "biz-ws", "chatgpt_user_id": "user-dual",
            "access_token": bizAccess, "refresh_token": "rt-shared",
            "oauth_provenance": ["issuer": "https://auth.openai.com", "client_id": "app_shared_c"],
            "tokens": ["account_id": "biz-ws", "access_token": bizRefreshed, "refresh_token": "rt-shared"]
        ]).write(to: sharedProvURL)
        let sharedCreds = try provider.loadCredentials(from: sharedProvURL.path)
        check(sharedCreds.refreshToken == "rt-shared" && sharedCreds.oauthClientId == "app_shared_c", "loadCredentials preserves root provenance for shared refresh across dual layouts")
        let sharedCopyURL = tempDir.appendingPathComponent("shared-refresh-copy.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": "2020-01-01T00:00:00Z",
            "tokens": ["account_id": "biz-ws", "access_token": bizAccess, "refresh_token": "rt-old-copy"]
        ]).write(to: sharedCopyURL)
        let sharedFlushed = CodexCredentialPolicy.flushLiveAuthToManagedCopies(
            candidatePaths: [sharedProvURL.path],
            excludingIdentity: CodexAccountIdentity(accountId: "other", userId: "other"),
            loadCredentials: { [AccountCredential(providerId: "codex", authMethod: .authFile, credential: sharedCopyURL.path, metadata: ["accountId": "biz-ws", "workspaceUserId": "user-dual"])] },
            homeDirectory: tempDir.path
        )
        let healedShared = try JSONSerialization.jsonObject(with: Data(contentsOf: sharedCopyURL)) as! [String: Any]
        check(sharedFlushed == 1 && (healedShared["tokens"] as? [String: Any])?["refresh_token"] as? String == "rt-shared" && ((healedShared["tokens"] as? [String: Any])?["oauth_provenance"] as? [String: Any])?["client_id"] as? String == "app_shared_c", "flushLiveAuthToManagedCopies preserves root provenance for shared refresh across dual layouts")

        // Round 7 P2 #1: Equal-iat reconciliation preserves sole flat refresh + OAuth client when nested has newer last_refresh
        let eqIatJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "flat_last_refresh": "2020-01-01T00:00:00Z",
            "account_id": "biz-ws",
            "chatgpt_user_id": "user-dual",
            "access_token": sameSecA,
            "refresh_token": "rt-equal-iat",
            "oauth_provenance": ["issuer": "https://auth.openai.com", "client_id": "app_equal_iat"],
            "tokens": [
                "account_id": "biz-ws",
                "access_token": sameSecB,
                "last_refresh": SharedFormatters.iso8601String(from: Date())
            ]
        ]
        let eqIatData = try JSONSerialization.data(withJSONObject: eqIatJSON)
        let eqIatRec = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: eqIatData,
            expectedIdentity: CodexAccountIdentity(accountId: "biz-ws", userId: "user-dual"),
            candidatePaths: []
        )
        let eqIatTokens = eqIatRec.nativeJSON["tokens"] as? [String: Any]
        check(eqIatRec.isValidBaseline && eqIatTokens?["access_token"] as? String == sameSecB && eqIatTokens?["refresh_token"] as? String == "rt-equal-iat" && (eqIatTokens?["oauth_provenance"] as? [String: Any])?["client_id"] as? String == "app_equal_iat", "equal-iat reconciliation preserves sole flat refresh and provenance when nested has newer last_refresh")

        // Round 7 P2 #2: Same-second alternate preserves shared-refresh root provenance (and isolates independent refresh)
        let sharedAltURL = tempDir.appendingPathComponent("shared-alt-prov.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "account_id": "biz-ws", "access_token": sameSecA, "refresh_token": "rt-shared-alt",
            "oauth_provenance": ["issuer": "https://auth.openai.com", "client_id": "app_shared_alt"],
            "tokens": ["account_id": "biz-ws", "access_token": sameSecB, "refresh_token": "rt-shared-alt"]
        ]).write(to: sharedAltURL)
        let sharedAltOrig = try provider.loadCredentials(from: sharedAltURL.path)
        let sharedAlt = sharedAltOrig.sameSecondAlternateCredentials!
        check(sharedAlt.oauthClientId == "app_shared_alt", "same-second alternate inherits root provenance for identical shared refresh")
        check(provider.persistRefreshedCredentials(sharedAlt, replacing: sharedAltOrig, to: sharedAltURL.path) != nil, "shared-refresh alternate persist succeeds")
        let sharedAltReloaded = try provider.loadCredentials(from: sharedAltURL.path)
        check(sharedAltReloaded.accessToken == sameSecB && sharedAltReloaded.refreshToken == "rt-shared-alt" && sharedAltReloaded.oauthClientId == "app_shared_alt", "reloaded shared-refresh alternate preserves access, refresh, and OAuth client")

        let indepAltURL = tempDir.appendingPathComponent("indep-alt-prov.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "account_id": "biz-ws", "access_token": sameSecA, "refresh_token": "rt-shared-alt",
            "oauth_provenance": ["issuer": "https://auth.openai.com", "client_id": "app_shared_alt"],
            "tokens": ["account_id": "biz-ws", "access_token": sameSecB, "refresh_token": "rt-other-alt"]
        ]).write(to: indepAltURL)
        let indepAltCreds = try provider.loadCredentials(from: indepAltURL.path)
        guard let indepAlt = indepAltCreds.sameSecondAlternateCredentials else {
            check(false, "independent alternate must exist")
            fatalError()
        }
        check(indepAlt.refreshToken == "rt-other-alt" && indepAlt.oauthClientId == nil, "independent alternate refresh does not inherit root OAuth client")

        // Round 7 P3 #1: Conflicting nested container metadata suppresses tokens.plan_type in effectiveDisplayPlanType
        let aliceNoPlanNested = try jwt(["iat": now, "exp": now + 86_400, "https://api.openai.com/auth": ["chatgpt_account_id": "ws-shared", "chatgpt_user_id": "user-alice"]])
        let nestedConflictPlan: [String: Any] = [
            "auth_mode": "chatgpt",
            "tokens": ["account_id": "ws-shared", "chatgpt_user_id": "user-bob", "plan_type": "plus", "access_token": aliceNoPlanNested]
        ]
        check(CodexAccountIdentity.effectiveDisplayPlanType(fromAuthJSON: nestedConflictPlan) == nil, "conflicting nested container metadata suppresses tokens.plan_type in effectiveDisplayPlanType")

        // Round 8 P1 #1: Unproven nested companion lacking token-derived workspace must NOT lend refresh/provenance in reconciliation
        let userOnlyNested = try jwt(["iat": now - 100, "exp": now + 86_400, "https://api.openai.com/auth": ["chatgpt_user_id": "user-dual"]])
        let unprovenCompanion: [String: Any] = [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "account_id": "biz-ws", "chatgpt_user_id": "user-dual", "access_token": bizRefreshed,
            "tokens": [
                "access_token": userOnlyNested,
                "refresh_token": "rt-unproven",
                "oauth_provenance": ["issuer": "https://auth.openai.com", "client_id": "app_unproven"]
            ]
        ]
        check(CodexCredentialPolicy.resolveEffectiveAuthSelection(from: unprovenCompanion)?.refreshToken == nil, "effective selection rejects unproven companion refresh")
        let unprovenRec = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: try JSONSerialization.data(withJSONObject: unprovenCompanion),
            expectedIdentity: CodexAccountIdentity(accountId: "biz-ws", userId: "user-dual"),
            candidatePaths: []
        )
        if unprovenRec.isValidBaseline {
            let uTok = unprovenRec.nativeJSON["tokens"] as? [String: Any]
            check(uTok?["refresh_token"] as? String != "rt-unproven" && uTok?["oauth_provenance"] == nil, "reconciliation does not adopt unproven companion refresh or provenance")
        }

        // Round 8 P1 #2: Flat workspace-switched pair + unrelated nested group preserves valid flat identity
        let flatSwitchUnrelURL = tempDir.appendingPathComponent("flat-switch-unrel.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "account_id": "biz-ws", "access_token": bizAccess, "id_token": plusId,
            "tokens": ["access_token": evilAccess]
        ]).write(to: flatSwitchUnrelURL)
        let flatSwitchUnrelCreds = try provider.loadCredentials(from: flatSwitchUnrelURL.path)
        check(flatSwitchUnrelCreds.accountId == "biz-ws" && flatSwitchUnrelCreds.jwtUserId == "user-dual" && !flatSwitchUnrelCreds.hasInternalIdentityConflict, "flat workspace-switched pair preserves identity despite unrelated nested group")

        // Round 8 P2 #1: Flat-primary shared refresh inherits nested-only OAuth provenance (and keeps distinct refresh isolated)
        let flatSharedURL = tempDir.appendingPathComponent("flat-shared-nested-prov.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "account_id": "biz-ws", "chatgpt_user_id": "user-dual",
            "access_token": bizRefreshed, "refresh_token": "rt-flat-shared",
            "tokens": [
                "account_id": "biz-ws", "access_token": bizAccess, "refresh_token": "rt-flat-shared",
                "oauth_provenance": ["issuer": "https://auth.openai.com", "client_id": "app_nested_shared"]
            ]
        ]).write(to: flatSharedURL)
        let flatSharedCreds = try provider.loadCredentials(from: flatSharedURL.path)
        check(flatSharedCreds.refreshToken == "rt-flat-shared" && flatSharedCreds.oauthClientId == "app_nested_shared", "flat-primary shared refresh inherits nested-only OAuth provenance")

        let flatIndepURL = tempDir.appendingPathComponent("flat-indep-nested-prov.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "account_id": "biz-ws", "chatgpt_user_id": "user-dual",
            "access_token": bizRefreshed, "refresh_token": "rt-flat-shared",
            "tokens": [
                "account_id": "biz-ws", "access_token": bizAccess, "refresh_token": "rt-flat-other",
                "oauth_provenance": ["issuer": "https://auth.openai.com", "client_id": "app_nested_shared"]
            ]
        ]).write(to: flatIndepURL)
        let flatIndepCreds = try provider.loadCredentials(from: flatIndepURL.path)
        check(flatIndepCreds.refreshToken == "rt-flat-shared" && flatIndepCreds.oauthClientId == nil, "flat-primary distinct refresh does not inherit nested OAuth provenance")

        // Round 9 P1 #1: Healing unproven-companion copy with newer access-only candidate never resurrects rejected refresh
        let newerAccessOnly = try jwt(["iat": now + 200, "exp": now + 259_200, "https://api.openai.com/auth": ["chatgpt_account_id": "biz-ws", "chatgpt_plan_type": "team", "chatgpt_user_id": "user-dual"]])
        let newerAccessOnlyURL = tempDir.appendingPathComponent("newer-access-only.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt",
            "last_refresh": SharedFormatters.iso8601String(from: Date(timeIntervalSince1970: TimeInterval(now + 200))),
            "tokens": ["account_id": "biz-ws", "access_token": newerAccessOnly]
        ]).write(to: newerAccessOnlyURL)
        let unprovenHealRec = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: try JSONSerialization.data(withJSONObject: unprovenCompanion),
            expectedIdentity: CodexAccountIdentity(accountId: "biz-ws", userId: "user-dual"),
            candidatePaths: [newerAccessOnlyURL.path]
        )
        guard let healedUnprovenData = unprovenHealRec.healedManagedData,
              let healedUnprovenJSON = try JSONSerialization.jsonObject(with: healedUnprovenData) as? [String: Any] else {
            check(false, "unproven-companion heal must produce healed data")
            fatalError()
        }
        let healedUnprovenURL = tempDir.appendingPathComponent("healed-unproven.json")
        try healedUnprovenData.write(to: healedUnprovenURL)
        let healedUnprovenCreds = try provider.loadCredentials(from: healedUnprovenURL.path)
        check((healedUnprovenJSON["tokens"] as? [String: Any])?["refresh_token"] == nil && (healedUnprovenJSON["tokens"] as? [String: Any])?["oauth_provenance"] == nil && healedUnprovenJSON["refresh_token"] == nil && healedUnprovenJSON["oauth_provenance"] == nil && healedUnprovenCreds.refreshToken == nil && healedUnprovenCreds.oauthClientId == nil, "healed unproven-companion copy does not resurrect rejected refresh or provenance")

        // Round 9 P1 #2: Conflicting root metadata on flat workspace-switched pair fails closed
        let conflictingFlatSwitch: [String: Any] = [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "account_id": "biz-ws", "chatgpt_user_id": "user-other",
            "access_token": bizAccess, "id_token": plusId
        ]
        check(CodexCredentialPolicy.resolveEffectiveAuthSelection(from: conflictingFlatSwitch)?.idConflictsWithAccess == true, "conflicting flat switch marks idConflictsWithAccess")
        let conflictingFlatSwitchURL = tempDir.appendingPathComponent("conflicting-flat-switch.json")
        try JSONSerialization.data(withJSONObject: conflictingFlatSwitch).write(to: conflictingFlatSwitchURL)
        let conflictingFlatSwitchCreds = try provider.loadCredentials(from: conflictingFlatSwitchURL.path)
        let conflictingFlatSwitchId = CodexAccountIdentity(authJSON: conflictingFlatSwitch)
        check(conflictingFlatSwitchCreds.hasInternalIdentityConflict && conflictingFlatSwitchId.accountId == nil && conflictingFlatSwitchId.userId == nil && CodexAccountIdentity.rendererPrincipal(fromAuthJSON: conflictingFlatSwitch) == nil, "conflicting flat switch fails closed across loadCredentials, identity, and rendererPrincipal")

        // Round 9 P2 #1: Newer flat access-only Business token does NOT borrow incompatible pre-switch id_token from nested layout
        let flatOnlyNestedSwitch: [String: Any] = [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "access_token": bizRefreshed,
            "tokens": ["account_id": "biz-ws", "access_token": bizAccess, "id_token": plusId]
        ]
        let flatOnlySel = CodexCredentialPolicy.resolveEffectiveAuthSelection(from: flatOnlyNestedSwitch)
        let flatOnlyURL = tempDir.appendingPathComponent("flat-only-nested-switch.json")
        try JSONSerialization.data(withJSONObject: flatOnlyNestedSwitch).write(to: flatOnlyURL)
        let flatOnlyCreds = try provider.loadCredentials(from: flatOnlyURL.path)
        check(flatOnlySel?.idConflictsWithAccess == false && flatOnlySel?.idToken == nil && flatOnlyCreds.accountId == "biz-ws" && flatOnlyCreds.jwtUserId == "user-dual" && !flatOnlyCreds.hasInternalIdentityConflict && flatOnlyCreds.idToken == nil, "newer flat access-only token drops incompatible borrowed pre-switch id_token")

        // Round 10 P1 #1: Post-fetch persistRefreshedCredentials on unprovenCompanion + newerAccessOnly never resurrects rejected refresh
        let unprovenSyncURL = tempDir.appendingPathComponent("unproven-sync.json")
        try JSONSerialization.data(withJSONObject: unprovenCompanion).write(to: unprovenSyncURL)
        let unprovenOrig = try provider.loadCredentials(from: unprovenSyncURL.path)
        let newerAccessCreds = CodexProvider.Credentials(
            authFile: newerAccessOnlyURL.path, accessToken: newerAccessOnly, refreshToken: nil, idToken: nil,
            accountId: "biz-ws", accountEmail: nil, jwtPlanType: "team", jwtUserId: "user-dual",
            needsRefresh: false, isApiKeyMode: false
        )
        check(unprovenOrig.refreshToken == nil && provider.persistRefreshedCredentials(newerAccessCreds, replacing: unprovenOrig, to: unprovenSyncURL.path) != nil, "unproven-companion post-fetch persist succeeds")
        let unprovenSyncAfter = try JSONSerialization.jsonObject(with: Data(contentsOf: unprovenSyncURL)) as! [String: Any]
        let unprovenSyncReloaded = try provider.loadCredentials(from: unprovenSyncURL.path)
        check((unprovenSyncAfter["tokens"] as? [String: Any])?["refresh_token"] == nil && (unprovenSyncAfter["tokens"] as? [String: Any])?["oauth_provenance"] == nil && unprovenSyncReloaded.accessToken == newerAccessOnly && unprovenSyncReloaded.refreshToken == nil && unprovenSyncReloaded.oauthClientId == nil, "post-fetch persist does not resurrect unproven refresh or provenance")

        // Round 10 P1 #2: Equal-iat unproven nested companion with later last_refresh is NOT promoted
        let userOnlyEqIat = try jwt(["iat": now, "exp": now + 86_400, "https://api.openai.com/auth": ["chatgpt_user_id": "user-dual"]])
        let eqIatUnproven: [String: Any] = [
            "auth_mode": "chatgpt", "flat_last_refresh": "2020-01-01T00:00:00Z",
            "account_id": "biz-ws", "chatgpt_user_id": "user-dual", "access_token": sameSecA,
            "tokens": [
                "access_token": userOnlyEqIat,
                "refresh_token": "rt-unproven-eq",
                "oauth_provenance": ["issuer": "https://auth.openai.com", "client_id": "app_unproven_eq"],
                "last_refresh": SharedFormatters.iso8601String(from: Date())
            ]
        ]
        let eqIatUnprovenRec = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: try JSONSerialization.data(withJSONObject: eqIatUnproven),
            expectedIdentity: CodexAccountIdentity(accountId: "biz-ws", userId: "user-dual"),
            candidatePaths: []
        )
        if eqIatUnprovenRec.isValidBaseline {
            let tok = eqIatUnprovenRec.nativeJSON["tokens"] as? [String: Any]
            check(tok?["access_token"] as? String == sameSecA && tok?["refresh_token"] as? String != "rt-unproven-eq" && tok?["oauth_provenance"] == nil, "equal-iat reconciliation does not promote unproven nested companion")
        }

        // Round 10 P2 #1: Conflicting container email against retained id_token email fails closed in both selection and rendererPrincipal
        let emailConflictSwitch: [String: Any] = [
            "auth_mode": "chatgpt",
            "tokens": ["account_id": "biz-ws", "email": "other@example.invalid", "access_token": bizAccess, "id_token": plusId]
        ]
        check(CodexCredentialPolicy.resolveEffectiveAuthSelection(from: emailConflictSwitch)?.idConflictsWithAccess == true && CodexAccountIdentity(authJSON: emailConflictSwitch).accountId == nil && CodexAccountIdentity.rendererPrincipal(fromAuthJSON: emailConflictSwitch) == nil, "conflicting container email against retained id_token fails closed")

        // Round 10 P2 #2: Root-only account_id workspace-switch proof normalized into tokens.account_id
        let rootOnlySwitch: [String: Any] = [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "account_id": "biz-ws",
            "tokens": ["access_token": bizAccess, "id_token": plusId, "refresh_token": "rt-root-switch"]
        ]
        let rootOnlySwitchRec = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: try JSONSerialization.data(withJSONObject: rootOnlySwitch),
            expectedIdentity: CodexAccountIdentity(accountId: "biz-ws", userId: "user-dual"),
            candidatePaths: []
        )
        let normTok = rootOnlySwitchRec.nativeJSON["tokens"] as? [String: Any]
        check(rootOnlySwitchRec.isValidBaseline && normTok?["account_id"] as? String == "biz-ws" && CodexAccountIdentity(authJSON: ["tokens": normTok ?? [:]]).accountId == "biz-ws", "root-only account_id switch proof normalized into tokens.account_id")

        // Round 11 P1 #1: Both groups user-only equal-iat must NOT promote unproven nested refresh
        let userOnlyFlatEq = try jwt(["iat": now, "exp": now + 86_400, "https://api.openai.com/auth": ["chatgpt_user_id": "user-dual"]])
        let bothUserOnly: [String: Any] = [
            "auth_mode": "chatgpt", "flat_last_refresh": "2020-01-01T00:00:00Z",
            "account_id": "biz-ws", "access_token": userOnlyFlatEq,
            "tokens": [
                "access_token": userOnlyEqIat,
                "refresh_token": "rt-both-user-only",
                "oauth_provenance": ["issuer": "https://auth.openai.com", "client_id": "app_both_user_only"],
                "last_refresh": SharedFormatters.iso8601String(from: Date())
            ]
        ]
        check(CodexCredentialPolicy.resolveEffectiveAuthSelection(from: bothUserOnly)?.refreshToken == nil, "both-user-only equal-iat rejects borrowing in effective selection")
        let bothUserOnlyRec = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: try JSONSerialization.data(withJSONObject: bothUserOnly),
            expectedIdentity: CodexAccountIdentity(accountId: "biz-ws", userId: "user-dual"),
            candidatePaths: []
        )
        if bothUserOnlyRec.isValidBaseline {
            let tok = bothUserOnlyRec.nativeJSON["tokens"] as? [String: Any]
            check(tok?["refresh_token"] as? String != "rt-both-user-only" && tok?["oauth_provenance"] == nil, "both-user-only equal-iat reconciliation does not promote unproven nested refresh")
        }

        // Round 11 P2 #1: Root-only account_id + conflicting root email on nested switched pair without tokens.account_id
        let rootEmailConflictSwitch: [String: Any] = [
            "auth_mode": "chatgpt", "account_id": "biz-ws", "email": "other@example.invalid",
            "tokens": ["access_token": bizAccess, "id_token": plusId]
        ]
        check(CodexCredentialPolicy.resolveEffectiveAuthSelection(from: rootEmailConflictSwitch)?.idConflictsWithAccess == true && CodexAccountIdentity(authJSON: rootEmailConflictSwitch).accountId == nil && CodexAccountIdentity.rendererPrincipal(fromAuthJSON: rootEmailConflictSwitch) == nil, "root-only account_id with conflicting root email fails closed")

        // Round 11 P2 #2: Pure nested credential with valid refresh + root-only oauth_provenance synced with newer access-only candidate
        let pureNestedRootProvURL = tempDir.appendingPathComponent("pure-nested-root-prov.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "oauth_provenance": ["issuer": "https://auth.openai.com", "client_id": "app_root_for_nested"],
            "tokens": ["account_id": "biz-ws", "access_token": bizAccess, "refresh_token": "rt-nested-valid"]
        ]).write(to: pureNestedRootProvURL)
        let pureNestedOrig = try provider.loadCredentials(from: pureNestedRootProvURL.path)
        check(pureNestedOrig.oauthClientId == "app_root_for_nested" && provider.persistRefreshedCredentials(newerAccessCreds, replacing: pureNestedOrig, to: pureNestedRootProvURL.path) != nil, "pure nested root-provenance persist succeeds")
        let pureNestedReloaded = try provider.loadCredentials(from: pureNestedRootProvURL.path)
        check(pureNestedReloaded.accessToken == newerAccessOnly && pureNestedReloaded.refreshToken == "rt-nested-valid" && pureNestedReloaded.oauthClientId == "app_root_for_nested", "pure nested access-only sync preserves valid refresh and migrates root OAuth provenance")

        // Round 11 P2 #3: Root-only account_id normalization preserves unknown native session metadata
        let rootOnlyWithMeta: [String: Any] = [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "account_id": "biz-ws", "other_sessions": ["keep-me"],
            "tokens": ["access_token": bizAccess, "id_token": plusId, "refresh_token": "rt-root-switch", "login_owner_id": "owner-keep"]
        ]
        let rootOnlyWithMetaRec = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: try JSONSerialization.data(withJSONObject: rootOnlyWithMeta),
            expectedIdentity: CodexAccountIdentity(accountId: "biz-ws", userId: "user-dual"),
            candidatePaths: []
        )
        let metaTok = rootOnlyWithMetaRec.nativeJSON["tokens"] as? [String: Any]
        check(rootOnlyWithMetaRec.isValidBaseline && metaTok?["account_id"] as? String == "biz-ws" && (rootOnlyWithMetaRec.nativeJSON["other_sessions"] as? [String]) == ["keep-me"] && metaTok?["login_owner_id"] as? String == "owner-keep", "root-only account_id normalization preserves other_sessions and login_owner_id")

        // Round 12 P1 #1: Both user-only access JWTs without iat/exp + nested id_token with positive iat must NOT promote unproven refresh
        let userOnlyNoTs = try jwt(["https://api.openai.com/auth": ["chatgpt_user_id": "user-dual"]])
        let userOnlyNoTsId = try jwt(["iat": now, "https://api.openai.com/auth": ["chatgpt_user_id": "user-dual"]])
        let missingAccessTs: [String: Any] = [
            "auth_mode": "chatgpt", "account_id": "biz-ws", "access_token": userOnlyNoTs,
            "tokens": [
                "access_token": userOnlyNoTs, "id_token": userOnlyNoTsId,
                "refresh_token": "rt-id-iat-unproven",
                "oauth_provenance": ["issuer": "https://auth.openai.com", "client_id": "app_id_iat_unproven"]
            ]
        ]
        check(CodexCredentialPolicy.resolveEffectiveAuthSelection(from: missingAccessTs)?.refreshToken == nil, "missing access iat rejects unproven refresh in effective selection")
        let missingAccessTsRec = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: try JSONSerialization.data(withJSONObject: missingAccessTs),
            expectedIdentity: CodexAccountIdentity(accountId: "biz-ws", userId: "user-dual"),
            candidatePaths: []
        )
        if missingAccessTsRec.isValidBaseline {
            let tok = missingAccessTsRec.nativeJSON["tokens"] as? [String: Any]
            check(tok?["refresh_token"] as? String != "rt-id-iat-unproven" && tok?["oauth_provenance"] == nil, "missing access iat reconciliation does not promote unproven refresh via id_token iat")
        }

        // Round 12 P1 #2: Conflicting switched secondary group (explicit email != retained id_token email) must NOT lend refresh or become alternate
        let conflictingSwitchedSec: [String: Any] = [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "access_token": bizRefreshed,
            "tokens": [
                "account_id": "biz-ws", "email": "other@example.invalid",
                "access_token": bizAccess, "id_token": plusId,
                "refresh_token": "rt-conflicting-switched-sec",
                "oauth_provenance": ["issuer": "https://auth.openai.com", "client_id": "app_bad_sec"]
            ]
        ]
        let conflictingSwitchedSecURL = tempDir.appendingPathComponent("conflicting-switched-sec.json")
        try JSONSerialization.data(withJSONObject: conflictingSwitchedSec).write(to: conflictingSwitchedSecURL)
        let conflictingSwitchedSecCreds = try provider.loadCredentials(from: conflictingSwitchedSecURL.path)
        check(CodexCredentialPolicy.resolveEffectiveAuthSelection(from: conflictingSwitchedSec)?.refreshToken == nil && conflictingSwitchedSecCreds.refreshToken == nil && conflictingSwitchedSecCreds.sameSecondAlternateCredentials == nil, "conflicting switched secondary cannot lend refresh or become alternate")

        // Round 12 P2 #1: Access-only sync on dual-layout independent refreshes preserves nested effective refresh without reactivating older flat chain
        let indepSyncURL = tempDir.appendingPathComponent("indep-access-only-sync.json")
        try JSONSerialization.data(withJSONObject: independentProvJSON).write(to: indepSyncURL)
        let indepSyncOrig = try provider.loadCredentials(from: indepSyncURL.path)
        check(indepSyncOrig.refreshToken == "rt-nested-new" && indepSyncOrig.oauthClientId == nil && provider.persistRefreshedCredentials(newerAccessCreds, replacing: indepSyncOrig, to: indepSyncURL.path) != nil, "independent dual-layout access-only persist succeeds")
        let indepSyncReloaded = try provider.loadCredentials(from: indepSyncURL.path)
        check(indepSyncReloaded.accessToken == newerAccessOnly && indepSyncReloaded.refreshToken == "rt-nested-new" && indepSyncReloaded.oauthClientId == nil, "access-only sync preserves nested effective refresh and does not reactivate older flat chain")

        // Round 13 P2 #1: Flat user-A JWT without workspace must NOT inherit conflicting nested user-B workspace in rendererPrincipal
        let userAOnly = try jwt(["iat": now, "exp": now + 86_400, "https://api.openai.com/auth": ["chatgpt_user_id": "user-a"]])
        let userBNested = try jwt(["iat": now - 100, "exp": now + 86_400, "https://api.openai.com/auth": ["chatgpt_user_id": "user-b", "chatgpt_account_id": "workspace-b"]])
        let rendererCrossUser: [String: Any] = [
            "auth_mode": "chatgpt", "access_token": userAOnly,
            "tokens": ["chatgpt_account_id": "workspace-b", "access_token": userBNested]
        ]
        check(CodexAccountIdentity(authJSON: rendererCrossUser).accountId == nil && CodexAccountIdentity.rendererPrincipal(fromAuthJSON: rendererCrossUser) == nil && CodexAccountIdentity.rendererOwnerHash(fromAuthJSON: rendererCrossUser) == nil, "conflicting nested workspace does not contaminate rendererPrincipal")

        // Round 13 P2 #2: Reconciliation preserves shared OAuth provenance from refresh-only nested companion
        let refreshOnlyNestedShared: [String: Any] = [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "account_id": "biz-ws", "chatgpt_user_id": "user-dual",
            "access_token": bizRefreshed, "refresh_token": "rt-flat-shared",
            "tokens": [
                "account_id": "biz-ws", "chatgpt_user_id": "user-dual",
                "refresh_token": "rt-flat-shared",
                "oauth_provenance": ["issuer": "https://auth.openai.com", "client_id": "app_nested_shared"]
            ]
        ]
        let ronURL = tempDir.appendingPathComponent("refresh-only-nested-shared.json")
        try JSONSerialization.data(withJSONObject: refreshOnlyNestedShared).write(to: ronURL)
        let ronCreds = try provider.loadCredentials(from: ronURL.path)
        let ronRec = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: try JSONSerialization.data(withJSONObject: refreshOnlyNestedShared),
            expectedIdentity: CodexAccountIdentity(accountId: "biz-ws", userId: "user-dual"),
            candidatePaths: []
        )
        let ronTok = ronRec.nativeJSON["tokens"] as? [String: Any]
        check(ronCreds.refreshToken == "rt-flat-shared" && ronCreds.oauthClientId == "app_nested_shared" && ronRec.isValidBaseline && ronTok?["refresh_token"] as? String == "rt-flat-shared" && (ronTok?["oauth_provenance"] as? [String: Any])?["client_id"] as? String == "app_nested_shared", "reconciliation preserves shared OAuth provenance from refresh-only nested companion")

        // Round 13 P2 #3: Root-refresh cleanup preserves native session metadata (other_sessions, login_owner_id)
        var borrowedWithMeta = borrowedJSON
        borrowedWithMeta["other_sessions"] = ["keep-donor"]
        var bmTok = borrowedWithMeta["tokens"] as! [String: Any]
        bmTok["login_owner_id"] = "owner-donor"
        borrowedWithMeta["tokens"] = bmTok
        let bmRec = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: try JSONSerialization.data(withJSONObject: borrowedWithMeta),
            expectedIdentity: CodexAccountIdentity(accountId: "biz-ws", userId: "user-dual"),
            candidatePaths: []
        )
        let bmOutTok = bmRec.nativeJSON["tokens"] as? [String: Any]
        check(bmRec.isValidBaseline && bmRec.nativeJSON["refresh_token"] == nil && (bmRec.nativeJSON["other_sessions"] as? [String]) == ["keep-donor"] && bmOutTok?["refresh_token"] as? String == "rt-donor" && (bmOutTok?["oauth_provenance"] as? [String: Any])?["client_id"] as? String == "app_donor_client" && bmOutTok?["login_owner_id"] as? String == "owner-donor", "root-refresh cleanup preserves other_sessions and login_owner_id")

        // Round 14 P2 #1: Legacy subject-only identities must NOT produce a mixed renderer principal
        let legacySubA = try jwt(["iat": now, "exp": now + 86_400, "sub": "legacy-a"])
        let legacySubB = try jwt(["iat": now - 100, "exp": now + 86_400, "sub": "legacy-b", "https://api.openai.com/auth": ["chatgpt_account_id": "workspace-b"]])
        let legacySubMix: [String: Any] = [
            "auth_mode": "chatgpt", "access_token": legacySubA,
            "tokens": ["account_id": "workspace-b", "access_token": legacySubB]
        ]
        check(CodexAccountIdentity(authJSON: legacySubMix).accountId == nil && CodexAccountIdentity.rendererPrincipal(fromAuthJSON: legacySubMix) == nil && CodexAccountIdentity.rendererOwnerHash(fromAuthJSON: legacySubMix) == nil, "legacy subject-only conflict blocks mixed rendererPrincipal")

        // Round 14 P2 #2: Reconciliation must NOT accept unproven root OAuth provenance that loadCredentials rejects
        let unprovenRootProv: [String: Any] = [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "refresh_token": "rt-shared-no-root-id",
            "oauth_provenance": ["issuer": "https://auth.openai.com", "client_id": "app_unproven_root"],
            "tokens": ["account_id": "biz-ws", "access_token": bizAccess, "refresh_token": "rt-shared-no-root-id"]
        ]
        let unprovenRootProvURL = tempDir.appendingPathComponent("unproven-root-prov.json")
        try JSONSerialization.data(withJSONObject: unprovenRootProv).write(to: unprovenRootProvURL)
        let unprovenRootProvCreds = try provider.loadCredentials(from: unprovenRootProvURL.path)
        let unprovenRootProvRec = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: try JSONSerialization.data(withJSONObject: unprovenRootProv),
            expectedIdentity: CodexAccountIdentity(accountId: "biz-ws", userId: "user-dual"),
            candidatePaths: []
        )
        check(unprovenRootProvCreds.oauthClientId == nil && unprovenRootProvRec.isValidBaseline && (unprovenRootProvRec.nativeJSON["tokens"] as? [String: Any])?["oauth_provenance"] == nil, "unproven root provenance rejected consistently in loadCredentials and reconciliation")

        // Round 14 P3 #1: Healing nested-only managed copy removes obsolete root refresh aliases
        let obsoleteRootCopy: [String: Any] = [
            "auth_mode": "chatgpt", "last_refresh": "2020-01-01T00:00:00Z",
            "refresh_token": "rt-obsolete-r1", "refreshToken": "rt-obsolete-r1-camel",
            "oauth_provenance": ["issuer": "https://auth.openai.com", "client_id": "app_old_r1"],
            "tokens": ["account_id": "biz-ws", "access_token": bizAccess, "refresh_token": "rt-nested-old"]
        ]
        let liveR2URL = tempDir.appendingPathComponent("live-r2.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt",
            "last_refresh": SharedFormatters.iso8601String(from: Date(timeIntervalSince1970: TimeInterval(now + 200))),
            "tokens": ["account_id": "biz-ws", "access_token": newerAccessOnly, "refresh_token": "rt-live-r2"]
        ]).write(to: liveR2URL)
        let r2Rec = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: try JSONSerialization.data(withJSONObject: obsoleteRootCopy),
            expectedIdentity: CodexAccountIdentity(accountId: "biz-ws", userId: "user-dual"),
            candidatePaths: [liveR2URL.path]
        )
        guard let healedR2Data = r2Rec.healedManagedData,
              let healedR2JSON = try JSONSerialization.jsonObject(with: healedR2Data) as? [String: Any] else {
            check(false, "r2 heal must emit healedManagedData")
            fatalError()
        }
        check(healedR2JSON["refresh_token"] == nil && healedR2JSON["refreshToken"] == nil && healedR2JSON["oauth_provenance"] == nil && (healedR2JSON["tokens"] as? [String: Any])?["refresh_token"] as? String == "rt-live-r2", "healing nested-only managed copy strips obsolete root refresh aliases and provenance")

        // Round 15 P2 #1: Conflicting selected nested container metadata must NOT create mixed rendererPrincipal
        let conflictingNestedOnly: [String: Any] = [
            "auth_mode": "chatgpt",
            "tokens": ["chatgpt_user_id": "user-b", "chatgpt_account_id": "workspace-b", "access_token": userAOnly]
        ]
        check(CodexAccountIdentity(authJSON: conflictingNestedOnly).accountId == nil && CodexAccountIdentity.rendererPrincipal(fromAuthJSON: conflictingNestedOnly) == nil && CodexAccountIdentity.rendererOwnerHash(fromAuthJSON: conflictingNestedOnly) == nil, "conflicting selected nested metadata blocks mixed rendererPrincipal")

        // Round 15 P2 #2: Reconciliation fails closed rather than discarding newer flat active refresh R2
        let userOnlyNewerFlat = try jwt(["iat": now + 100, "exp": now + 172_800, "https://api.openai.com/auth": ["chatgpt_user_id": "user-dual"]])
        let activeR2Drop: [String: Any] = [
            "auth_mode": "chatgpt", "account_id": "biz-ws",
            "access_token": userOnlyNewerFlat, "refresh_token": "rt-active-r2",
            "tokens": ["account_id": "biz-ws", "access_token": bizAccess]
        ]
        let activeR2DropRec = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: try JSONSerialization.data(withJSONObject: activeR2Drop),
            expectedIdentity: CodexAccountIdentity(accountId: "biz-ws", userId: "user-dual"),
            candidatePaths: []
        )
        check(CodexCredentialPolicy.resolveEffectiveAuthSelection(from: activeR2Drop)?.refreshToken == "rt-active-r2" && !activeR2DropRec.isValidBaseline, "reconciliation fails closed instead of discarding newer flat active refresh")

        // Round 15 P2 #3: Dual-group reconciliation rejects older flat donor whose individual id_token email conflicts with primary
        let olderBizNoEmail = try jwt(["iat": now - 300, "exp": now + 86_400, "https://api.openai.com/auth": ["chatgpt_account_id": "biz-ws", "chatgpt_plan_type": "team", "chatgpt_user_id": "user-dual"]])
        let emailBIdNoUser = try jwt(["iat": now - 200, "exp": now + 3_600, "email": "evil@example.invalid"])
        let donorIdEmailConflict: [String: Any] = [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "account_id": "biz-ws", "access_token": olderBizNoEmail, "id_token": emailBIdNoUser,
            "refresh_token": "rt-bad-email-id",
            "oauth_provenance": ["issuer": "https://auth.openai.com", "client_id": "app_bad_email_id"],
            "tokens": ["account_id": "biz-ws", "access_token": bizAccessDualEmail]
        ]
        let donorIdEmailURL = tempDir.appendingPathComponent("donor-id-email-conflict.json")
        try JSONSerialization.data(withJSONObject: donorIdEmailConflict).write(to: donorIdEmailURL)
        let donorIdEmailCreds = try provider.loadCredentials(from: donorIdEmailURL.path)
        let donorIdEmailRec = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: try JSONSerialization.data(withJSONObject: donorIdEmailConflict),
            expectedIdentity: CodexAccountIdentity(accountId: "biz-ws", userId: "user-dual"),
            candidatePaths: []
        )
        let donorIdEmailTok = donorIdEmailRec.nativeJSON["tokens"] as? [String: Any]
        check(donorIdEmailCreds.refreshToken == nil && (!donorIdEmailRec.isValidBaseline || (donorIdEmailTok?["refresh_token"] as? String != "rt-bad-email-id" && donorIdEmailTok?["oauth_provenance"] == nil)), "dual-group reconciliation rejects donor with conflicting individual id_token email")

        // Round 16 P2 #1: Reconciliation fails closed rather than downgrading active refresh R2 to older nested R1
        let dualRefreshDowngrade: [String: Any] = [
            "auth_mode": "chatgpt", "account_id": "biz-ws",
            "access_token": userOnlyNewerFlat, "refresh_token": "rt-active-r2",
            "tokens": ["account_id": "biz-ws", "access_token": bizAccess, "refresh_token": "rt-older-r1"]
        ]
        let dualRefreshDowngradeRec = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: try JSONSerialization.data(withJSONObject: dualRefreshDowngrade),
            expectedIdentity: CodexAccountIdentity(accountId: "biz-ws", userId: "user-dual"),
            candidatePaths: []
        )
        check(CodexCredentialPolicy.resolveEffectiveAuthSelection(from: dualRefreshDowngrade)?.refreshToken == "rt-active-r2" && !dualRefreshDowngradeRec.isValidBaseline, "reconciliation fails closed instead of downgrading active R2 to older nested R1")

        // Round 16 P2 #2: Equal-iat reversed donor conflict with later last_refresh fails closed
        let eqIatFlatWithEmail = try jwt(["iat": now, "exp": now + 86_400, "email": "dual@example.com", "https://api.openai.com/auth": ["chatgpt_account_id": "biz-ws", "chatgpt_plan_type": "team", "chatgpt_user_id": "user-dual"]])
        let eqIatNestedNoEmail = try jwt(["iat": now, "exp": now + 86_400, "https://api.openai.com/auth": ["chatgpt_account_id": "biz-ws", "chatgpt_plan_type": "team", "chatgpt_user_id": "user-dual"]])
        let eqIatReversedDonor: [String: Any] = [
            "auth_mode": "chatgpt", "flat_last_refresh": "2020-01-01T00:00:00Z",
            "account_id": "biz-ws", "access_token": eqIatFlatWithEmail,
            "tokens": [
                "account_id": "biz-ws", "access_token": eqIatNestedNoEmail,
                "id_token": emailBIdNoUser, "refresh_token": "rt-bad-eq-iat",
                "oauth_provenance": ["issuer": "https://auth.openai.com", "client_id": "app_bad_eq_iat"],
                "last_refresh": SharedFormatters.iso8601String(from: Date())
            ]
        ]
        let eqIatReversedURL = tempDir.appendingPathComponent("eq-iat-reversed-donor.json")
        try JSONSerialization.data(withJSONObject: eqIatReversedDonor).write(to: eqIatReversedURL)
        let eqIatReversedCreds = try provider.loadCredentials(from: eqIatReversedURL.path)
        let eqIatReversedRec = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: try JSONSerialization.data(withJSONObject: eqIatReversedDonor),
            expectedIdentity: CodexAccountIdentity(accountId: "biz-ws", userId: "user-dual"),
            candidatePaths: []
        )
        check(CodexCredentialPolicy.resolveEffectiveAuthSelection(from: eqIatReversedDonor)?.refreshToken == nil && eqIatReversedCreds.refreshToken == nil && !eqIatReversedRec.isValidBaseline, "equal-iat reversed donor conflict with later last_refresh fails closed")

        // Round 16 P2 #3: Claimless access JWT with container/root user fallback blocks cross-user workspace mixing
        let flatClaimlessCrossUser: [String: Any] = [
            "auth_mode": "chatgpt", "chatgpt_user_id": "user-a", "access_token": idlessAccess,
            "tokens": ["chatgpt_user_id": "user-b", "chatgpt_account_id": "workspace-b"]
        ]
        let nestedClaimlessCrossUser: [String: Any] = [
            "auth_mode": "chatgpt", "chatgpt_user_id": "user-b", "chatgpt_account_id": "workspace-b",
            "tokens": ["chatgpt_user_id": "user-a", "access_token": idlessAccess]
        ]
        check(
            CodexAccountIdentity(authJSON: flatClaimlessCrossUser).accountId == nil
                && CodexAccountIdentity.rendererPrincipal(fromAuthJSON: flatClaimlessCrossUser) == nil
                && CodexAccountIdentity.rendererOwnerHash(fromAuthJSON: flatClaimlessCrossUser) == nil
                && CodexAccountIdentity(authJSON: nestedClaimlessCrossUser).accountId == nil
                && CodexAccountIdentity.rendererPrincipal(fromAuthJSON: nestedClaimlessCrossUser) == nil
                && CodexAccountIdentity.rendererOwnerHash(fromAuthJSON: nestedClaimlessCrossUser) == nil,
            "claimless access JWT with fallback user blocks cross-user workspace mixing"
        )

        // Round 17 P2 #1: Provider loadCredentials matches renderer on nestedClaimlessCrossUser
        let nestedClaimlessURL = tempDir.appendingPathComponent("nested-claimless-cross-user.json")
        try JSONSerialization.data(withJSONObject: nestedClaimlessCrossUser).write(to: nestedClaimlessURL)
        let nestedClaimlessCreds = try provider.loadCredentials(from: nestedClaimlessURL.path)
        check(
            nestedClaimlessCreds.accountId == nil && nestedClaimlessCreds.jwtUserId == nil,
            "loadCredentials rejects conflicting root workspace on nestedClaimlessCrossUser"
        )

        // Round 17 P2 #2: Root user fallback must not conceal conflicting nested email metadata
        let nestedEmailConflictWithRootUser: [String: Any] = [
            "auth_mode": "chatgpt",
            "email": "b@example.invalid",
            "chatgpt_user_id": "user-b",
            "chatgpt_account_id": "workspace-b",
            "tokens": [
                "email": "a@example.invalid",
                "access_token": idlessAccess
            ]
        ]
        let nestedEmailConflictURL = tempDir.appendingPathComponent("nested-email-conflict-root-user.json")
        try JSONSerialization.data(withJSONObject: nestedEmailConflictWithRootUser).write(to: nestedEmailConflictURL)
        let nestedEmailConflictCreds = try provider.loadCredentials(from: nestedEmailConflictURL.path)
        check(
            CodexAccountIdentity(authJSON: nestedEmailConflictWithRootUser).accountId == nil
                && CodexAccountIdentity.rendererPrincipal(fromAuthJSON: nestedEmailConflictWithRootUser) == nil
                && CodexAccountIdentity.rendererOwnerHash(fromAuthJSON: nestedEmailConflictWithRootUser) == nil
                && nestedEmailConflictCreds.accountId == nil
                && nestedEmailConflictCreds.accountEmail == nil,
            "root user fallback cannot conceal conflicting nested email metadata"
        )

        // Round 17 P2 #3: Mixed API-key/OAuth snapshot fails closed in reconciliation
        let mixedApiKeyOAuth: [String: Any] = [
            "OPENAI_API_KEY": "sk-live-mixed",
            "auth_mode": "chatgpt",
            "tokens": [
                "account_id": "biz-ws",
                "access_token": bizAccess,
                "refresh_token": "rt-stale-oauth"
            ]
        ]
        let mixedApiKeyOAuthRec = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: try JSONSerialization.data(withJSONObject: mixedApiKeyOAuth),
            expectedIdentity: CodexAccountIdentity(accountId: "biz-ws", userId: "user-dual"),
            candidatePaths: []
        )
        check(
            CodexCredentialPolicy.resolveEffectiveAuthSelection(from: mixedApiKeyOAuth)?.isApiKeyMode == true
                && !mixedApiKeyOAuthRec.isValidBaseline
                && CodexAccountIdentity(authJSON: mixedApiKeyOAuth).accountId == nil
                && CodexAccountIdentity(authJSON: mixedApiKeyOAuth).userId == nil
                && CodexAccountIdentity(authJSON: mixedApiKeyOAuth).email == nil
                && CodexAccountIdentity.rendererPrincipal(fromAuthJSON: mixedApiKeyOAuth) == nil
                && CodexAccountIdentity.rendererOwnerHash(fromAuthJSON: mixedApiKeyOAuth) == nil
                && CodexAccountIdentity.effectiveDisplayPlanType(fromAuthJSON: mixedApiKeyOAuth) == nil,
            "mixed API-key/OAuth snapshot fails closed across reconciliation, identity, rendererPrincipal, and plan"
        )

        // Round 18 P2 #1: Conflicting nested container + duplicated root account_id fails closed in provider too
        var conflictingNestedDupRoot = conflictingNestedOnly
        conflictingNestedDupRoot["account_id"] = "workspace-b"
        let conflictingNestedDupRootURL = tempDir.appendingPathComponent("conflicting-nested-dup-root.json")
        try JSONSerialization.data(withJSONObject: conflictingNestedDupRoot).write(to: conflictingNestedDupRootURL)
        let conflictingNestedDupRootCreds = try provider.loadCredentials(from: conflictingNestedDupRootURL.path)
        check(
            CodexAccountIdentity(authJSON: conflictingNestedDupRoot).accountId == nil
                && CodexAccountIdentity.rendererPrincipal(fromAuthJSON: conflictingNestedDupRoot) == nil
                && CodexAccountIdentity.rendererOwnerHash(fromAuthJSON: conflictingNestedDupRoot) == nil
                && conflictingNestedDupRootCreds.accountId == nil,
            "conflicting nested container with duplicated root account_id fails closed in provider and renderer"
        )
        let rejectedWsKey = CodexAccountIdentity(accountId: "workspace-b", userId: "user-a").nativeKey!
        var rejectedWsGuardDoc = CodexRefreshGuardStore.Document()
        rejectedWsGuardDoc.entriesByIdentity[rejectedWsKey] = CodexRefreshGuardStore.Entry(
            compactedIssuedAtFloor: Double(now + 10_000)
        )
        check(
            CodexRefreshGuardStore.consumedFileChangeStatus(
                path: conflictingNestedDupRootURL.path,
                expectedFingerprint: "v2:different",
                guardDocument: rejectedWsGuardDoc
            ) == .confirmedAdmissible,
            "refresh guard does not reconstruct rejected workspace identity on conflictingNestedDupRoot"
        )

        // Round 19 P3 #1: Refresh-only metadata must not inherit conflicting root plan_type
        let refreshOnlyPlanLeak: [String: Any] = [
            "account_id": "workspace-b", "plan_type": "plus",
            "tokens": ["account_id": "workspace-a", "refresh_token": "fixture-refresh"]
        ]
        let refreshOnlyPlanMatch: [String: Any] = [
            "account_id": "workspace-a", "plan_type": "plus",
            "tokens": ["account_id": "workspace-a", "refresh_token": "fixture-refresh"]
        ]
        check(
            CodexAccountIdentity.effectiveDisplayPlanType(fromAuthJSON: refreshOnlyPlanLeak) == nil
                && CodexAccountIdentity.effectiveDisplayPlanType(fromAuthJSON: refreshOnlyPlanMatch) == "plus",
            "refresh-only metadata blocks conflicting root plan_type while preserving matching workspace plan"
        )

        // Round 20 P2 #1: Conflicting nested tokens.account_id vs id_token workspace suppresses root user fallback
        let idTokenOnlyWsA = try jwt([
            "iat": now - 100, "exp": now + 3_600,
            "https://api.openai.com/auth": ["chatgpt_account_id": "workspace-a"]
        ])
        let nestedContainerVsIdWs: [String: Any] = [
            "auth_mode": "chatgpt", "chatgpt_user_id": "user-b",
            "tokens": ["account_id": "workspace-b", "access_token": idlessAccess, "id_token": idTokenOnlyWsA]
        ]
        let nestedContainerVsIdWsURL = tempDir.appendingPathComponent("nested-container-vs-id-ws.json")
        try JSONSerialization.data(withJSONObject: nestedContainerVsIdWs).write(to: nestedContainerVsIdWsURL)
        let nestedContainerVsIdWsCreds = try provider.loadCredentials(from: nestedContainerVsIdWsURL.path)
        check(
            CodexAccountIdentity(authJSON: nestedContainerVsIdWs).userId == nil
                && CodexAccountIdentity.rendererPrincipal(fromAuthJSON: nestedContainerVsIdWs) == nil
                && CodexAccountIdentity.rendererOwnerHash(fromAuthJSON: nestedContainerVsIdWs) == nil
                && nestedContainerVsIdWsCreds.jwtUserId == nil,
            "conflicting nested tokens.account_id vs id_token workspace suppresses root user fallback"
        )

        // Round 20 P2 #2: Unmatched refresh-only secondary workspace must not contaminate renderer or provider
        let unmatchedRefreshRoot: [String: Any] = [
            "auth_mode": "chatgpt", "account_id": "workspace-b", "refresh_token": "rt-root-unmatched",
            "tokens": ["access_token": userAOnly]
        ]
        let unmatchedRefreshRootURL = tempDir.appendingPathComponent("unmatched-refresh-root.json")
        try JSONSerialization.data(withJSONObject: unmatchedRefreshRoot).write(to: unmatchedRefreshRootURL)
        let unmatchedRefreshRootCreds = try provider.loadCredentials(from: unmatchedRefreshRootURL.path)
        let unmatchedRefreshNested: [String: Any] = [
            "auth_mode": "chatgpt", "access_token": userAOnly,
            "tokens": ["account_id": "workspace-b", "refresh_token": "rt-nested-unmatched"]
        ]
        check(
            CodexAccountIdentity(authJSON: unmatchedRefreshRoot).accountId == nil
                && CodexAccountIdentity.rendererPrincipal(fromAuthJSON: unmatchedRefreshRoot) == nil
                && CodexAccountIdentity.rendererOwnerHash(fromAuthJSON: unmatchedRefreshRoot) == nil
                && unmatchedRefreshRootCreds.accountId == nil
                && CodexAccountIdentity(authJSON: unmatchedRefreshNested).accountId == nil
                && CodexAccountIdentity.rendererPrincipal(fromAuthJSON: unmatchedRefreshNested) == nil,
            "unmatched refresh-only secondary workspace cannot contaminate renderer or provider"
        )

        // Round 21 P2 #1: Standalone flat refresh-only credential preserves identity metadata
        let standaloneFlatRefresh: [String: Any] = [
            "auth_mode": "chatgpt", "account_id": "ws-flat-only",
            "chatgpt_user_id": "user-flat-only", "email": "flat-only@example.invalid",
            "refresh_token": "rt-flat-only"
        ]
        let standaloneFlatRefreshId = CodexAccountIdentity(authJSON: standaloneFlatRefresh)
        let standaloneFlatRefreshPrincipal = CodexAccountIdentity.rendererPrincipal(fromAuthJSON: standaloneFlatRefresh)
        check(
            standaloneFlatRefreshId.accountId == "ws-flat-only"
                && standaloneFlatRefreshId.userId == "user-flat-only"
                && standaloneFlatRefreshId.email == "flat-only@example.invalid"
                && standaloneFlatRefreshPrincipal?.userId == "user-flat-only"
                && standaloneFlatRefreshPrincipal?.accountId == "ws-flat-only",
            "standalone flat refresh-only credential preserves identity metadata"
        )

        // Round 21 P2 #2: Persisting same-second alternate without id_token clears stale id_token plan & FedRAMP metadata
        let sameSecOldPlan = try jwt(["jti": "plan-old", "iat": now, "exp": now + 86_400, "https://api.openai.com/auth": ["chatgpt_account_id": "biz-ws", "chatgpt_plan_type": "plus", "chatgpt_user_id": "user-dual", "chatgpt_account_is_fedramp": true]])
        let sameWsOldId = try jwt(["jti": "id-old", "iat": now, "exp": now + 86_400, "https://api.openai.com/auth": ["chatgpt_account_id": "biz-ws", "chatgpt_plan_type": "plus", "chatgpt_user_id": "user-dual", "chatgpt_account_is_fedramp": true]])
        let sameSecNewPlan = try jwt(["jti": "plan-new", "iat": now, "exp": now + 86_400, "https://api.openai.com/auth": ["chatgpt_account_id": "biz-ws", "chatgpt_plan_type": "team", "chatgpt_user_id": "user-dual"]])
        let staleIdHealURL = tempDir.appendingPathComponent("stale-id-heal.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "account_id": "biz-ws", "access_token": sameSecOldPlan, "id_token": sameWsOldId,
            "refresh_token": "rt-stale-id",
            "tokens": ["account_id": "biz-ws", "access_token": sameSecNewPlan]
        ]).write(to: staleIdHealURL)
        let staleIdOrig = try provider.loadCredentials(from: staleIdHealURL.path)
        let staleIdAlt = staleIdOrig.sameSecondAlternateCredentials!
        check(
            staleIdOrig.jwtPlanType == "plus"
                && staleIdOrig.isFedrampAccount
                && staleIdAlt.idToken == nil
                && staleIdAlt.jwtPlanType == "team"
                && !staleIdAlt.isFedrampAccount
                && provider.persistRefreshedCredentials(staleIdAlt, replacing: staleIdOrig, to: staleIdHealURL.path) != nil,
            "persisting same-second alternate without id_token succeeds"
        )
        let staleIdAfter = try JSONSerialization.jsonObject(with: Data(contentsOf: staleIdHealURL)) as! [String: Any]
        let staleIdReloaded = try provider.loadCredentials(from: staleIdHealURL.path)
        check(
            staleIdAfter["id_token"] == nil && staleIdAfter["idToken"] == nil
                && (staleIdAfter["tokens"] as? [String: Any])?["id_token"] == nil
                && (staleIdAfter["tokens"] as? [String: Any])?["idToken"] == nil
                && staleIdReloaded.accessToken == sameSecNewPlan
                && staleIdReloaded.idToken == nil
                && staleIdReloaded.jwtPlanType == "team"
                && !staleIdReloaded.isFedrampAccount,
            "reloaded credential drops stale id_token plan and FedRAMP metadata"
        )

        // Round 22 P3 #1: Reverse-layout camelCase stale idToken aliases cleared without FedRAMP claim on replacement
        let staleCamelURL = tempDir.appendingPathComponent("stale-camel-id-heal.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "account_id": "biz-ws", "access_token": sameSecNewPlan, "idToken": sameWsOldId,
            "tokens": ["account_id": "biz-ws", "access_token": sameSecOldPlan, "idToken": sameWsOldId, "refresh_token": "rt-camel-stale"]
        ]).write(to: staleCamelURL)
        let staleCamelOrig = try provider.loadCredentials(from: staleCamelURL.path)
        check(
            staleCamelOrig.jwtPlanType == "plus"
                && staleCamelOrig.isFedrampAccount
                && provider.persistRefreshedCredentials(staleIdAlt, replacing: staleCamelOrig, to: staleCamelURL.path) != nil,
            "reverse-layout camelCase stale idToken persist succeeds"
        )
        let staleCamelAfter = try JSONSerialization.jsonObject(with: Data(contentsOf: staleCamelURL)) as! [String: Any]
        let staleCamelReloaded = try provider.loadCredentials(from: staleCamelURL.path)
        check(
            staleCamelAfter["id_token"] == nil && staleCamelAfter["idToken"] == nil
                && (staleCamelAfter["tokens"] as? [String: Any])?["id_token"] == nil
                && (staleCamelAfter["tokens"] as? [String: Any])?["idToken"] == nil
                && staleCamelReloaded.jwtPlanType == "team"
                && !staleCamelReloaded.isFedrampAccount,
            "reverse-layout camelCase stale idToken aliases cleared on root and tokens"
        )

        // Round 22 P2 #1: Older borrowed secondary id_token must not override newer primary plan/FedRAMP
        let newerPrimaryTeam = try jwt(["iat": now + 100, "exp": now + 172_800, "https://api.openai.com/auth": ["chatgpt_account_id": "biz-ws", "chatgpt_plan_type": "team", "chatgpt_user_id": "user-dual"]])
        let olderSecondaryPlus = try jwt(["iat": now - 100, "exp": now + 86_400, "https://api.openai.com/auth": ["chatgpt_account_id": "biz-ws", "chatgpt_plan_type": "plus", "chatgpt_user_id": "user-dual"]])
        let borrowedIdPlan: [String: Any] = [
            "auth_mode": "chatgpt", "account_id": "biz-ws", "access_token": newerPrimaryTeam,
            "tokens": ["account_id": "biz-ws", "access_token": olderSecondaryPlus, "id_token": sameWsOldId]
        ]
        let borrowedIdPlanURL = tempDir.appendingPathComponent("borrowed-id-plan.json")
        try JSONSerialization.data(withJSONObject: borrowedIdPlan).write(to: borrowedIdPlanURL)
        let borrowedIdPlanCreds = try provider.loadCredentials(from: borrowedIdPlanURL.path)
        let borrowedPersisted = provider.persistRefreshedCredentials(borrowedIdPlanCreds, replacing: borrowedIdPlanCreds, to: borrowedIdPlanURL.path)
        let borrowedAfter = (try? JSONSerialization.jsonObject(with: Data(contentsOf: borrowedIdPlanURL)) as? [String: Any]) ?? [:]
        let borrowedReloaded = try provider.loadCredentials(from: borrowedIdPlanURL.path)
        check(
            borrowedIdPlanCreds.jwtPlanType == "team"
                && !borrowedIdPlanCreds.isFedrampAccount
                && borrowedIdPlanCreds.idTokenWasBorrowed
                && CodexAccountIdentity.effectiveJWTPlanType(fromAuthJSON: borrowedIdPlan) == "team"
                && borrowedPersisted != nil
                && borrowedAfter["id_token"] == nil && borrowedAfter["idToken"] == nil
                && (borrowedAfter["tokens"] as? [String: Any])?["id_token"] == nil
                && (borrowedAfter["tokens"] as? [String: Any])?["idToken"] == nil
                && borrowedReloaded.jwtPlanType == "team"
                && !borrowedReloaded.isFedrampAccount
                && borrowedReloaded.idToken == nil,
            "older borrowed secondary id_token does not override newer primary plan or FedRAMP across load, persist, and reload"
        )

        // Round 22 P2 #2 + Round 23 P2 #2: Explicit native user_id must not conflict with legacy JWT sub (flat & nested)
        let legacySubOnlyAccess = try jwt(["iat": now, "exp": now + 86_400, "sub": "auth0|legacy-123"])
        let nativeRootVsLegacySub: [String: Any] = [
            "auth_mode": "chatgpt", "account_id": "ws-legacy", "chatgpt_user_id": "user-native",
            "access_token": legacySubOnlyAccess
        ]
        let nativeRootVsLegacySubURL = tempDir.appendingPathComponent("native-root-legacy-sub.json")
        try JSONSerialization.data(withJSONObject: nativeRootVsLegacySub).write(to: nativeRootVsLegacySubURL)
        let nativeRootVsLegacySubCreds = try provider.loadCredentials(from: nativeRootVsLegacySubURL.path)
        let nativeRootVsLegacySubId = CodexAccountIdentity(authJSON: nativeRootVsLegacySub)
        let nativeRootVsLegacySubPrincipal = CodexAccountIdentity.rendererPrincipal(fromAuthJSON: nativeRootVsLegacySub)
        check(
            nativeRootVsLegacySubId.accountId == "ws-legacy"
                && nativeRootVsLegacySubId.userId == "user-native"
                && nativeRootVsLegacySubPrincipal?.userId == "user-native"
                && nativeRootVsLegacySubPrincipal?.accountId == "ws-legacy"
                && nativeRootVsLegacySubCreds.accountId == "ws-legacy"
                && nativeRootVsLegacySubCreds.jwtUserId == "user-native"
                && provider.credentialIdentityIsCompatible(nativeRootVsLegacySubId, with: nativeRootVsLegacySubCreds)
                && provider.credentialIdentityIsCompatible(CodexAccountIdentity(accountId: "ws-legacy", userId: "auth0|legacy-123"), with: nativeRootVsLegacySubCreds)
                && !provider.credentialIdentityIsCompatible(CodexAccountIdentity(accountId: "ws-legacy", userId: "user-other"), with: nativeRootVsLegacySubCreds),
            "explicit native user_id does not conflict with legacy JWT sub (flat) and preserves compatibility"
        )

        let nativeRootVsLegacySubNested: [String: Any] = [
            "auth_mode": "chatgpt", "account_id": "ws-legacy", "chatgpt_user_id": "user-native",
            "tokens": ["access_token": legacySubOnlyAccess]
        ]
        let nativeRootVsLegacySubNestedURL = tempDir.appendingPathComponent("native-root-legacy-sub-nested.json")
        try JSONSerialization.data(withJSONObject: nativeRootVsLegacySubNested).write(to: nativeRootVsLegacySubNestedURL)
        let nativeRootVsLegacySubNestedCreds = try provider.loadCredentials(from: nativeRootVsLegacySubNestedURL.path)
        let nativeRootVsLegacySubNestedId = CodexAccountIdentity(authJSON: nativeRootVsLegacySubNested)
        let nativeRootVsLegacySubNestedPrincipal = CodexAccountIdentity.rendererPrincipal(fromAuthJSON: nativeRootVsLegacySubNested)
        check(
            nativeRootVsLegacySubNestedId.accountId == "ws-legacy"
                && nativeRootVsLegacySubNestedId.userId == "user-native"
                && nativeRootVsLegacySubNestedPrincipal?.userId == "user-native"
                && nativeRootVsLegacySubNestedPrincipal?.accountId == "ws-legacy"
                && nativeRootVsLegacySubNestedCreds.accountId == "ws-legacy"
                && nativeRootVsLegacySubNestedCreds.jwtUserId == "user-native"
                && provider.credentialIdentityIsCompatible(nativeRootVsLegacySubNestedId, with: nativeRootVsLegacySubNestedCreds)
                && provider.credentialIdentityIsCompatible(CodexAccountIdentity(accountId: "ws-legacy", userId: "auth0|legacy-123"), with: nativeRootVsLegacySubNestedCreds)
                && !provider.credentialIdentityIsCompatible(CodexAccountIdentity(accountId: "ws-legacy", userId: "user-other"), with: nativeRootVsLegacySubNestedCreds),
            "explicit native user_id does not conflict with legacy JWT sub (nested) and preserves compatibility"
        )

        // Round 24 P2 #2: Nested-only tokens.chatgpt_user_id with legacy sub access token
        let nestedOnlyNativeUser: [String: Any] = [
            "auth_mode": "chatgpt",
            "tokens": ["account_id": "ws-legacy", "chatgpt_user_id": "user-native", "access_token": legacySubOnlyAccess]
        ]
        let nestedOnlyNativeUserURL = tempDir.appendingPathComponent("nested-only-native-user.json")
        try JSONSerialization.data(withJSONObject: nestedOnlyNativeUser).write(to: nestedOnlyNativeUserURL)
        let nestedOnlyNativeUserCreds = try provider.loadCredentials(from: nestedOnlyNativeUserURL.path)
        let nestedOnlyNativeUserId = CodexAccountIdentity(authJSON: nestedOnlyNativeUser)
        let nestedOnlyNativeUserPrincipal = CodexAccountIdentity.rendererPrincipal(fromAuthJSON: nestedOnlyNativeUser)
        check(
            nestedOnlyNativeUserId.accountId == "ws-legacy"
                && nestedOnlyNativeUserId.userId == "user-native"
                && nestedOnlyNativeUserPrincipal?.userId == "user-native"
                && nestedOnlyNativeUserPrincipal?.accountId == "ws-legacy"
                && nestedOnlyNativeUserCreds.accountId == "ws-legacy"
                && nestedOnlyNativeUserCreds.jwtUserId == "user-native"
                && provider.credentialIdentityIsCompatible(nestedOnlyNativeUserId, with: nestedOnlyNativeUserCreds)
                && provider.credentialIdentityIsCompatible(CodexAccountIdentity(accountId: "ws-legacy", userId: "auth0|legacy-123"), with: nestedOnlyNativeUserCreds)
                && !provider.credentialIdentityIsCompatible(CodexAccountIdentity(accountId: "ws-legacy", userId: "user-other"), with: nestedOnlyNativeUserCreds),
            "nested-only tokens.chatgpt_user_id resolves consistently across provider and renderer"
        )

        // Round 24 P2 #1: OAuth refresh preserves native jwtUserId for unchanged legacy sub; rejects changed sub
        let legacySubRefreshedSame = try jwt(["iat": now + 120, "exp": now + 172_800, "sub": "auth0|legacy-123"])
        let legacySubRefreshedOther = try jwt(["iat": now + 120, "exp": now + 172_800, "sub": "auth0|other-999"])
        let legacyRefreshSameURL = tempDir.appendingPathComponent("legacy-refresh-same.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "account_id": "ws-legacy", "chatgpt_user_id": "user-native",
            "access_token": legacySubOnlyAccess, "refresh_token": "rt-legacy-1"
        ]).write(to: legacyRefreshSameURL)
        let legacySameCred = AccountCredential(
            providerId: "codex", authMethod: .authFile, credential: legacyRefreshSameURL.path,
            metadata: ["accountId": "ws-legacy", "workspaceUserId": "user-native"]
        )
        let sameSubResp = try JSONSerialization.data(withJSONObject: ["access_token": legacySubRefreshedSame, "refresh_token": "rt-legacy-2"])
        Round24URLStub.install { req in
            if req.url?.host == "auth.openai.com" { return (200, sameSubResp) }
            if req.value(forHTTPHeaderField: "Authorization") == "Bearer \(legacySubRefreshedSame)" {
                return (200, Data(#"{"plan_type":"team"}"#.utf8))
            }
            return (401, Data("{}".utf8))
        }
        defer { Round24URLStub.uninstall() }
        _ = try await provider.fetchUsage(with: legacySameCred)
        let legacySameReloaded = try provider.loadCredentials(from: legacyRefreshSameURL.path)
        check(
            legacySameReloaded.accessToken == legacySubRefreshedSame
                && legacySameReloaded.refreshToken == "rt-legacy-2"
                && legacySameReloaded.accountId == "ws-legacy"
                && legacySameReloaded.jwtUserId == "user-native",
            "OAuth refresh preserves native jwtUserId for unchanged legacy sub"
        )
        let legacyRefreshOtherURL = tempDir.appendingPathComponent("legacy-refresh-other.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "account_id": "ws-legacy-other", "chatgpt_user_id": "user-native",
            "access_token": legacySubOnlyAccess, "refresh_token": "rt-legacy-other-1"
        ]).write(to: legacyRefreshOtherURL)
        let legacyOtherCred = AccountCredential(
            providerId: "codex", authMethod: .authFile, credential: legacyRefreshOtherURL.path,
            metadata: ["accountId": "ws-legacy-other", "workspaceUserId": "user-native"]
        )
        let otherSubResp = try JSONSerialization.data(withJSONObject: ["access_token": legacySubRefreshedOther, "refresh_token": "rt-legacy-other-2"])
        Round24URLStub.uninstall()
        Round24URLStub.install { req in
            if req.url?.host == "auth.openai.com" { return (200, otherSubResp) }
            return (401, Data("{}".utf8))
        }
        var rejectedOtherSub = false
        var otherSubDetail = "did not throw"
        do {
            _ = try await provider.fetchUsage(with: legacyOtherCred)
        } catch let error as ProviderError {
            otherSubDetail = "\(error.code): \(error.message)"
            rejectedOtherSub = (error.code == "account_mismatch")
        } catch {
            otherSubDetail = String(describing: error)
        }
        Round24URLStub.uninstall()
        check(rejectedOtherSub, "OAuth refresh rejects changed legacy sub with account_mismatch (got: \(otherSubDetail))")

        // Round 24 P2 #3: onlyConsumedChain clears stale id_token/idToken on consumed side only (both layouts)
        let independentId = try jwt(["iat": now - 500, "exp": now + 86_400, "https://api.openai.com/auth": ["chatgpt_account_id": "biz-ws", "chatgpt_plan_type": "team", "chatgpt_user_id": "user-dual"]])
        let consumedRefreshedTeam = CodexProvider.Credentials(
            authFile: tempDir.appendingPathComponent("consumed-flat.json").path,
            accessToken: newerPrimaryTeam, refreshToken: "rt-rotated", idToken: nil,
            accountId: "biz-ws", accountEmail: nil, jwtPlanType: "team", jwtUserId: "user-dual",
            needsRefresh: false, isApiKeyMode: false
        )
        let consumedFlatURL = tempDir.appendingPathComponent("consumed-flat.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "account_id": "biz-ws",
            "access_token": olderSecondaryPlus, "refresh_token": "rt-consumed", "id_token": sameWsOldId, "idToken": sameWsOldId,
            "tokens": ["account_id": "biz-ws", "refresh_token": "rt-independent", "id_token": independentId]
        ]).write(to: consumedFlatURL)
        let consumedFlatOrig = try provider.loadCredentials(from: consumedFlatURL.path)
        let consumedFlatPersisted = provider.persistRefreshedCredentials(
            consumedRefreshedTeam, replacing: consumedFlatOrig, to: consumedFlatURL.path,
            onlyConsumedChain: true, consumedAccessToken: olderSecondaryPlus, consumedRefreshToken: "rt-consumed"
        )
        let consumedFlatAfter = (try? JSONSerialization.jsonObject(with: Data(contentsOf: consumedFlatURL)) as? [String: Any]) ?? [:]
        let consumedFlatReloaded = try provider.loadCredentials(from: consumedFlatURL.path)
        check(
            consumedFlatPersisted != nil
                && consumedFlatAfter["id_token"] == nil && consumedFlatAfter["idToken"] == nil
                && consumedFlatAfter["access_token"] as? String == newerPrimaryTeam
                && consumedFlatAfter["refresh_token"] as? String == "rt-rotated"
                && (consumedFlatAfter["tokens"] as? [String: Any])?["refresh_token"] as? String == "rt-independent"
                && (consumedFlatAfter["tokens"] as? [String: Any])?["id_token"] as? String == independentId
                && consumedFlatReloaded.jwtPlanType == "team"
                && !consumedFlatReloaded.isFedrampAccount
                && consumedFlatReloaded.idToken == independentId
                && consumedFlatReloaded.idTokenWasBorrowed,
            "onlyConsumedChain clears stale id_token/idToken on flat consumed side while preserving independent nested layout"
        )
        let consumedNestedURL = tempDir.appendingPathComponent("consumed-nested.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "account_id": "biz-ws",
            "refresh_token": "rt-independent", "id_token": independentId,
            "tokens": ["account_id": "biz-ws", "access_token": olderSecondaryPlus, "refresh_token": "rt-consumed", "id_token": sameWsOldId, "idToken": sameWsOldId]
        ]).write(to: consumedNestedURL)
        let consumedNestedOrig = try provider.loadCredentials(from: consumedNestedURL.path)
        let consumedNestedPersisted = provider.persistRefreshedCredentials(
            consumedRefreshedTeam, replacing: consumedNestedOrig, to: consumedNestedURL.path,
            onlyConsumedChain: true, consumedAccessToken: olderSecondaryPlus, consumedRefreshToken: "rt-consumed"
        )
        let consumedNestedAfter = (try? JSONSerialization.jsonObject(with: Data(contentsOf: consumedNestedURL)) as? [String: Any]) ?? [:]
        let consumedNestedTokens = consumedNestedAfter["tokens"] as? [String: Any] ?? [:]
        let consumedNestedReloaded = try provider.loadCredentials(from: consumedNestedURL.path)
        check(
            consumedNestedPersisted != nil
                && consumedNestedTokens["id_token"] == nil && consumedNestedTokens["idToken"] == nil
                && consumedNestedTokens["access_token"] as? String == newerPrimaryTeam
                && consumedNestedTokens["refresh_token"] as? String == "rt-rotated"
                && consumedNestedAfter["refresh_token"] as? String == "rt-independent"
                && consumedNestedAfter["id_token"] as? String == independentId
                && consumedNestedReloaded.jwtPlanType == "team"
                && !consumedNestedReloaded.isFedrampAccount
                && consumedNestedReloaded.idToken == independentId
                && consumedNestedReloaded.idTokenWasBorrowed,
            "onlyConsumedChain clears stale id_token/idToken on nested consumed side while preserving independent flat layout"
        )

        // Round 25 P1 #1: Identical access_token A1 with distinct refresh_tokens R1/R2 protects independent chain (both directions)
        let sharedAccess = olderSecondaryPlus
        let identicalAccessFlatURL = tempDir.appendingPathComponent("identical-access-flat.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "account_id": "biz-ws",
            "access_token": sharedAccess, "refresh_token": "rt-consumed-1", "id_token": sameWsOldId,
            "tokens": ["account_id": "biz-ws", "access_token": sharedAccess, "refresh_token": "rt-indep-2", "id_token": independentId]
        ]).write(to: identicalAccessFlatURL)
        let idFlatOrig = try provider.loadCredentials(from: identicalAccessFlatURL.path)
        let idFlatPersisted = provider.persistRefreshedCredentials(
            consumedRefreshedTeam, replacing: idFlatOrig, to: identicalAccessFlatURL.path,
            onlyConsumedChain: true, consumedAccessToken: sharedAccess, consumedRefreshToken: "rt-consumed-1"
        )
        let idFlatAfter = (try? JSONSerialization.jsonObject(with: Data(contentsOf: identicalAccessFlatURL)) as? [String: Any]) ?? [:]
        let idFlatTokens = idFlatAfter["tokens"] as? [String: Any] ?? [:]
        check(
            idFlatPersisted != nil
                && idFlatAfter["access_token"] as? String == newerPrimaryTeam
                && idFlatAfter["refresh_token"] as? String == "rt-rotated"
                && idFlatAfter["id_token"] == nil
                && idFlatTokens["access_token"] as? String == sharedAccess
                && idFlatTokens["refresh_token"] as? String == "rt-indep-2"
                && idFlatTokens["id_token"] as? String == independentId,
            "identical access_token with distinct refresh_tokens updates only flat consumed chain"
        )
        let identicalAccessNestedURL = tempDir.appendingPathComponent("identical-access-nested.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "account_id": "biz-ws",
            "access_token": sharedAccess, "refresh_token": "rt-indep-2", "id_token": independentId,
            "tokens": ["account_id": "biz-ws", "access_token": sharedAccess, "refresh_token": "rt-consumed-1", "id_token": sameWsOldId]
        ]).write(to: identicalAccessNestedURL)
        let idNestedOrig = try provider.loadCredentials(from: identicalAccessNestedURL.path)
        let idNestedPersisted = provider.persistRefreshedCredentials(
            consumedRefreshedTeam, replacing: idNestedOrig, to: identicalAccessNestedURL.path,
            onlyConsumedChain: true, consumedAccessToken: sharedAccess, consumedRefreshToken: "rt-consumed-1"
        )
        let idNestedAfter = (try? JSONSerialization.jsonObject(with: Data(contentsOf: identicalAccessNestedURL)) as? [String: Any]) ?? [:]
        let idNestedTokens = idNestedAfter["tokens"] as? [String: Any] ?? [:]
        check(
            idNestedPersisted != nil
                && idNestedTokens["access_token"] as? String == newerPrimaryTeam
                && idNestedTokens["refresh_token"] as? String == "rt-rotated"
                && idNestedTokens["id_token"] == nil
                && idNestedAfter["access_token"] as? String == sharedAccess
                && idNestedAfter["refresh_token"] as? String == "rt-indep-2"
                && idNestedAfter["id_token"] as? String == independentId,
            "identical access_token with distinct refresh_tokens updates only nested consumed chain"
        )

        // Round 25 P2 #1: Case-only legacy sub change rejected as account_mismatch
        let legacySubMixedCase = try jwt(["iat": now, "exp": now + 86_400, "sub": "auth0|AbC123"])
        let legacySubLowerCase = try jwt(["iat": now + 120, "exp": now + 172_800, "sub": "auth0|abc123"])
        let legacyCaseURL = tempDir.appendingPathComponent("legacy-refresh-case.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "account_id": "ws-legacy-case", "chatgpt_user_id": "user-native",
            "access_token": legacySubMixedCase, "refresh_token": "rt-legacy-case-1"
        ]).write(to: legacyCaseURL)
        let legacyCaseCred = AccountCredential(
            providerId: "codex", authMethod: .authFile, credential: legacyCaseURL.path,
            metadata: ["accountId": "ws-legacy-case", "workspaceUserId": "user-native"]
        )
        let lowerSubResp = try JSONSerialization.data(withJSONObject: ["access_token": legacySubLowerCase, "refresh_token": "rt-legacy-case-2"])
        Round24URLStub.install { req in
            if req.url?.host == "auth.openai.com" { return (200, lowerSubResp) }
            return (401, Data("{}".utf8))
        }
        var rejectedCaseSub = false
        var caseSubDetail = "did not throw"
        do {
            _ = try await provider.fetchUsage(with: legacyCaseCred)
        } catch let error as ProviderError {
            caseSubDetail = "\(error.code): \(error.message)"
            rejectedCaseSub = (error.code == "account_mismatch")
        } catch {
            caseSubDetail = String(describing: error)
        }
        Round24URLStub.uninstall()
        check(rejectedCaseSub, "OAuth refresh rejects case-only legacy sub change (got: \(caseSubDetail))")

        // Round 25 P2 #2: Dual-layout nestedOnlyNativeUser with older flat legacy sub access token
        let olderLegacySubAccess = try jwt(["iat": now - 100, "exp": now + 86_400, "sub": "auth0|legacy-123"])
        let dualLegacyJSON: [String: Any] = [
            "auth_mode": "chatgpt", "access_token": olderLegacySubAccess,
            "tokens": ["account_id": "ws-legacy", "chatgpt_user_id": "user-native", "access_token": legacySubOnlyAccess]
        ]
        let dualLegacyURL = tempDir.appendingPathComponent("dual-legacy-native-user.json")
        try JSONSerialization.data(withJSONObject: dualLegacyJSON).write(to: dualLegacyURL)
        let dualLegacyCreds = try provider.loadCredentials(from: dualLegacyURL.path)
        let dualLegacyId = CodexAccountIdentity(authJSON: dualLegacyJSON)
        let dualLegacyPrincipal = CodexAccountIdentity.rendererPrincipal(fromAuthJSON: dualLegacyJSON)
        check(
            dualLegacyId.accountId == "ws-legacy" && dualLegacyId.userId == "user-native"
                && dualLegacyPrincipal?.userId == "user-native" && dualLegacyPrincipal?.accountId == "ws-legacy"
                && dualLegacyCreds.accountId == "ws-legacy" && dualLegacyCreds.jwtUserId == "user-native",
            "dual-layout nestedOnlyNativeUser resolves consistently across provider and renderer"
        )

        // Round 25 P2 #3: Snapshot reconciliation passes on nestedOnlyNativeUser
        let nestedRec = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: try JSONSerialization.data(withJSONObject: nestedOnlyNativeUser),
            expectedIdentity: CodexAccountIdentity(accountId: "ws-legacy", userId: "user-native"),
            candidatePaths: []
        )
        check(nestedRec.isValidBaseline, "snapshot reconciliation preserves validated nested native user on legacy sub token")

        // Round 25 P2 #4: consumedFileChangeStatus uses native identity key for .pendingVerifiedRecovery
        let freshLegacyURL = tempDir.appendingPathComponent("guard-native-legacy.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "tokens": ["account_id": "ws-legacy", "chatgpt_user_id": "user-native", "access_token": legacySubRefreshedSame, "refresh_token": "rt-guard-native-new"]
        ]).write(to: freshLegacyURL)
        var capEntry = CodexRefreshGuardStore.Entry()
        capEntry.capacityExceeded = true
        var guardDoc = CodexRefreshGuardStore.Document()
        if let nativeGuardKey = CodexAccountIdentity(accountId: "ws-legacy", userId: "user-native").nativeKey {
            guardDoc.entriesByIdentity[nativeGuardKey] = capEntry
        }
        let guardStatus = CodexRefreshGuardStore.consumedFileChangeStatus(
            path: freshLegacyURL.path,
            expectedFingerprint: "v2:old-fp",
            burnedEntry: capEntry,
            guardDocument: guardDoc
        )
        check(guardStatus == .pendingVerifiedRecovery, "consumedFileChangeStatus uses native identity key for legacy-sub credential")

        // Round 25 P2 #5: Nested tokens.expired updated on rotation without mutating independent flat expired
        let nestedExpiredFullURL = tempDir.appendingPathComponent("nested-expired-full.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt",
            "tokens": ["account_id": "biz-ws", "access_token": olderSecondaryPlus, "refresh_token": "rt-exp-1", "expired": "2020-01-01T00:00:00Z"]
        ]).write(to: nestedExpiredFullURL)
        let nestedExpFullOrig = try provider.loadCredentials(from: nestedExpiredFullURL.path)
        let nestedExpFullPersisted = provider.persistRefreshedCredentials(consumedRefreshedTeam, replacing: nestedExpFullOrig, to: nestedExpiredFullURL.path)
        let nestedExpFullReloaded = try provider.loadCredentials(from: nestedExpiredFullURL.path)
        let nestedExpFullAfter = (try? JSONSerialization.jsonObject(with: Data(contentsOf: nestedExpiredFullURL)) as? [String: Any]) ?? [:]
        check(
            nestedExpFullOrig.needsRefresh && nestedExpFullPersisted != nil && !nestedExpFullReloaded.needsRefresh
                && (nestedExpFullAfter["tokens"] as? [String: Any])?["expired"] as? String != "2020-01-01T00:00:00Z",
            "full persistence updates stale nested tokens.expired"
        )
        let nestedExpiredConsumedURL = tempDir.appendingPathComponent("nested-expired-consumed.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "account_id": "biz-ws",
            "access_token": sharedAccess, "refresh_token": "rt-indep-exp", "expired": "2021-01-01T00:00:00Z",
            "tokens": ["account_id": "biz-ws", "access_token": sharedAccess, "refresh_token": "rt-consumed-exp", "expired": "2020-01-01T00:00:00Z"]
        ]).write(to: nestedExpiredConsumedURL)
        let nestedExpConsumedOrig = try provider.loadCredentials(from: nestedExpiredConsumedURL.path)
        let nestedExpConsumedPersisted = provider.persistRefreshedCredentials(
            consumedRefreshedTeam, replacing: nestedExpConsumedOrig, to: nestedExpiredConsumedURL.path,
            onlyConsumedChain: true, consumedAccessToken: sharedAccess, consumedRefreshToken: "rt-consumed-exp"
        )
        let nestedExpConsumedAfter = (try? JSONSerialization.jsonObject(with: Data(contentsOf: nestedExpiredConsumedURL)) as? [String: Any]) ?? [:]
        let nestedExpConsumedReloaded = try provider.loadCredentials(from: nestedExpiredConsumedURL.path)
        check(
            nestedExpConsumedPersisted != nil
                && nestedExpConsumedAfter["expired"] as? String == "2021-01-01T00:00:00Z"
                && (nestedExpConsumedAfter["tokens"] as? [String: Any])?["expired"] as? String != "2020-01-01T00:00:00Z"
                && !nestedExpConsumedReloaded.needsRefresh,
            "onlyConsumedChain updates nested tokens.expired without mutating independent flat expired"
        )

        // Round 26 P1 #1: Stale alternate must not overwrite newer primary A3/R3 when A2/R2 is adopted
        let a1 = try jwt(["jti": "sync-a1", "iat": now - 100, "exp": now + 86_400, "https://api.openai.com/auth": ["chatgpt_account_id": "biz-ws", "chatgpt_plan_type": "team", "chatgpt_user_id": "user-sync"]])
        let a2 = try jwt(["jti": "sync-a2", "iat": now + 200, "exp": now + 172_800, "https://api.openai.com/auth": ["chatgpt_account_id": "biz-ws", "chatgpt_plan_type": "team", "chatgpt_user_id": "user-sync"]])
        let a3 = try jwt(["jti": "sync-a3", "iat": now + 300, "exp": now + 172_800, "https://api.openai.com/auth": ["chatgpt_account_id": "biz-ws", "chatgpt_plan_type": "team", "chatgpt_user_id": "user-sync"]])
        let syncOwnURL = tempDir.appendingPathComponent("sync-own-a2.json")
        let syncSourceURL = tempDir.appendingPathComponent("sync-src-a3.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "tokens": ["account_id": "biz-ws", "access_token": a2, "refresh_token": "r2"]
        ]).write(to: syncOwnURL)
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "access_token": a1, "refresh_token": "r1"
        ]).write(to: syncSourceURL)
        Round24URLStub.install { req in
            if req.value(forHTTPHeaderField: "Authorization") == "Bearer \(a2)" {
                if let advanced = try? JSONSerialization.data(withJSONObject: [
                    "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
                    "access_token": a3, "refresh_token": "r3",
                    "tokens": ["account_id": "biz-ws", "access_token": a1, "refresh_token": "r1"]
                ]) {
                    try? advanced.write(to: syncSourceURL)
                }
                return (200, Data(#"{"plan_type":"team"}"#.utf8))
            }
            return (401, Data("{}".utf8))
        }
        let syncCred = AccountCredential(
            providerId: "codex", authMethod: .authFile, credential: syncOwnURL.path,
            metadata: ["accountId": "biz-ws", "workspaceUserId": "user-sync", "sourcePath": syncSourceURL.path]
        )
        _ = try await provider.fetchUsage(with: syncCred)
        Round24URLStub.uninstall()
        let syncSrcAfter = (try? JSONSerialization.jsonObject(with: Data(contentsOf: syncSourceURL)) as? [String: Any]) ?? [:]
        check(
            syncSrcAfter["access_token"] as? String == a3 && syncSrcAfter["refresh_token"] as? String == "r3",
            "stale alternate does not authorize overwriting newer primary A3/R3 during syncStaleCopies"
        )

        // Round 26 P1 #2: Case-only differing legacy sub rejected in cross-file reconciliation
        let caseManagedData = try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "tokens": ["account_id": "ws-case", "access_token": legacySubMixedCase, "refresh_token": "rt-case-m"]
        ])
        let caseLiveURL = tempDir.appendingPathComponent("case-live.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "tokens": ["account_id": "ws-case", "access_token": legacySubLowerCase, "refresh_token": "rt-case-l"]
        ]).write(to: caseLiveURL)
        let caseRec = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: caseManagedData,
            expectedIdentity: CodexAccountIdentity(accountId: "ws-case", userId: "auth0|AbC123"),
            candidatePaths: [caseLiveURL.path]
        )
        check(caseRec.isValidBaseline && !caseRec.adoptedLiveCandidate, "reconciliation rejects case-only differing legacy sub")

        // Round 26 P2 #1: dualLegacyJSON with matching root chatgpt_user_id resolves native user everywhere
        let dualLegacyRootMatchJSON: [String: Any] = [
            "auth_mode": "chatgpt", "chatgpt_user_id": "user-native",
            "access_token": olderLegacySubAccess, "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "tokens": ["account_id": "ws-legacy", "chatgpt_user_id": "user-native", "access_token": legacySubRefreshedSame, "refresh_token": "rt-dual-root-match"]
        ]
        let dualLegacyRootMatchURL = tempDir.appendingPathComponent("dual-legacy-root-match.json")
        try JSONSerialization.data(withJSONObject: dualLegacyRootMatchJSON).write(to: dualLegacyRootMatchURL)
        let dualRootMatchCreds = try provider.loadCredentials(from: dualLegacyRootMatchURL.path)
        let dualRootMatchId = CodexAccountIdentity(authJSON: dualLegacyRootMatchJSON)
        let dualRootMatchPrincipal = CodexAccountIdentity.rendererPrincipal(fromAuthJSON: dualLegacyRootMatchJSON)
        let dualRootMatchGuardStatus = CodexRefreshGuardStore.consumedFileChangeStatus(
            path: dualLegacyRootMatchURL.path,
            expectedFingerprint: "v2:old-fp",
            burnedEntry: capEntry,
            guardDocument: guardDoc
        )
        check(
            dualRootMatchId.accountId == "ws-legacy" && dualRootMatchId.userId == "user-native"
                && dualRootMatchPrincipal?.userId == "user-native" && dualRootMatchPrincipal?.accountId == "ws-legacy"
                && dualRootMatchCreds.accountId == "ws-legacy" && dualRootMatchCreds.jwtUserId == "user-native"
                && dualRootMatchGuardStatus == .pendingVerifiedRecovery,
            "dualLegacyJSON with matching root chatgpt_user_id resolves native user across renderer, provider, and guard"
        )

        // Round 26 P2 #2: reconcileSameIdentityAuthData passes on flat nativeRootVsLegacySub
        let flatLegacyRec = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: try JSONSerialization.data(withJSONObject: nativeRootVsLegacySub),
            expectedIdentity: CodexAccountIdentity(accountId: "ws-legacy", userId: "user-native"),
            candidatePaths: []
        )
        check(flatLegacyRec.isValidBaseline && flatLegacyRec.identity.userId == "user-native", "reconciliation preserves explicit native user on flat nativeRootVsLegacySub")

        // Round 26 P2 #3: buildHealedManagedData updates nested tokens.expired; no-exp nested rotation skips flat root expired
        let healManagedURL = tempDir.appendingPathComponent("heal-nested-exp.json")
        let healLiveURL = tempDir.appendingPathComponent("heal-live.json")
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
            expectedIdentity: CodexAccountIdentity(accountId: "biz-ws", userId: "user-dual"),
            candidatePaths: [healLiveURL.path]
        )
        let healedJSON = healRec.healedManagedData.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] } ?? [:]
        if let healedData = healRec.healedManagedData {
            try healedData.write(to: healManagedURL)
        }
        let healedReloaded = try? provider.loadCredentials(from: healManagedURL.path)
        check(
            healRec.adoptedLiveCandidate
                && (healedJSON["tokens"] as? [String: Any])?["expired"] as? String != "2020-01-01T00:00:00Z"
                && healedReloaded?.needsRefresh == false,
            "buildHealedManagedData updates stale nested tokens.expired"
        )
        let noExpAccess = try jwt(["iat": now + 200, "https://api.openai.com/auth": ["chatgpt_account_id": "biz-ws", "chatgpt_plan_type": "team", "chatgpt_user_id": "user-dual"]])
        let noExpConsumedCreds = CodexProvider.Credentials(
            authFile: tempDir.appendingPathComponent("no-exp-consumed.json").path,
            accessToken: noExpAccess, refreshToken: "rt-noexp-new", idToken: nil,
            accountId: "biz-ws", accountEmail: nil, jwtPlanType: "team", jwtUserId: "user-dual",
            needsRefresh: false, isApiKeyMode: false
        )
        let noExpConsumedURL = tempDir.appendingPathComponent("no-exp-consumed.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "account_id": "biz-ws",
            "access_token": sharedAccess, "refresh_token": "rt-indep-noexp", "expired": "2021-01-01T00:00:00Z",
            "tokens": ["account_id": "biz-ws", "access_token": sharedAccess, "refresh_token": "rt-consumed-noexp", "expired": "2020-01-01T00:00:00Z"]
        ]).write(to: noExpConsumedURL)
        let noExpOrig = try provider.loadCredentials(from: noExpConsumedURL.path)
        let noExpPersisted = provider.persistRefreshedCredentials(
            noExpConsumedCreds, replacing: noExpOrig, to: noExpConsumedURL.path,
            onlyConsumedChain: true, consumedAccessToken: sharedAccess, consumedRefreshToken: "rt-consumed-noexp"
        )
        let noExpAfter = (try? JSONSerialization.jsonObject(with: Data(contentsOf: noExpConsumedURL)) as? [String: Any]) ?? [:]
        let noExpReloaded = try provider.loadCredentials(from: noExpConsumedURL.path)
        check(
            noExpPersisted != nil
                && (noExpAfter["tokens"] as? [String: Any])?["expired"] == nil
                && noExpAfter["expired"] as? String == "2021-01-01T00:00:00Z"
                && !noExpReloaded.needsRefresh,
            "consumed nested rotation without JWT exp does not inherit independent flat root expired"
        )

        // Round 26 P2 #4: Out-of-range limit_window_seconds does not trap
        check(
            CodexProvider.windowLabel(forLimitSeconds: 1e20) == nil
                && CodexProvider.windowLabel(forLimitSeconds: .infinity) == nil
                && CodexProvider.windowLabel(forLimitSeconds: .nan) == nil
                && CodexProvider.windowLabel(forLimitSeconds: 0.1) == nil
                && CodexProvider.windowLabel(forLimitSeconds: 18_000) == "5h Window",
            "windowLabel handles out-of-range durations without crashing"
        )

        // Round 27 P1 #1: Identical access_token A2/R3 + stale alternate A1/R1 survives validation of A2/R2
        let peerSyncOwnURL = tempDir.appendingPathComponent("peer-sync-own-a2r2.json")
        let peerSyncSrcURL = tempDir.appendingPathComponent("peer-sync-src-a2r3.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "tokens": ["account_id": "biz-ws", "access_token": a2, "refresh_token": "r2"]
        ]).write(to: peerSyncOwnURL)
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "access_token": a1, "refresh_token": "r1"
        ]).write(to: peerSyncSrcURL)
        Round24URLStub.install { req in
            if req.value(forHTTPHeaderField: "Authorization") == "Bearer \(a2)" {
                if let advanced = try? JSONSerialization.data(withJSONObject: [
                    "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
                    "access_token": a2, "refresh_token": "r3",
                    "tokens": ["account_id": "biz-ws", "access_token": a1, "refresh_token": "r1"]
                ]) {
                    try? advanced.write(to: peerSyncSrcURL)
                }
                return (200, Data(#"{"plan_type":"team"}"#.utf8))
            }
            return (401, Data("{}".utf8))
        }
        let peerSyncCred = AccountCredential(
            providerId: "codex", authMethod: .authFile, credential: peerSyncOwnURL.path,
            metadata: ["accountId": "biz-ws", "workspaceUserId": "user-sync", "sourcePath": peerSyncSrcURL.path]
        )
        _ = try await provider.fetchUsage(with: peerSyncCred)
        Round24URLStub.uninstall()
        let peerSrcAfter = (try? JSONSerialization.jsonObject(with: Data(contentsOf: peerSyncSrcURL)) as? [String: Any]) ?? [:]
        check(
            peerSrcAfter["refresh_token"] as? String == "r3",
            "identical access_token A2/R3 + stale alternate A1/R1 survives validation of A2/R2"
        )

        // Round 27 P1 #2 + Round 28 P3 #1: Case-only legacy sub rejected in 401 source recovery (strict error & header checks) AND internal access/id pair
        let caseOwnURL = tempDir.appendingPathComponent("case-401-own.json")
        let caseSrcURL = tempDir.appendingPathComponent("case-401-src.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "tokens": ["account_id": "ws-case-rec", "access_token": legacySubMixedCase]
        ]).write(to: caseOwnURL)
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "tokens": ["account_id": "ws-case-rec", "access_token": legacySubLowerCase]
        ]).write(to: caseSrcURL)
        let caseAuthLock = NSLock()
        var caseAuthHeaders: [String] = []
        Round24URLStub.install { req in
            let auth = req.value(forHTTPHeaderField: "Authorization") ?? ""
            caseAuthLock.withLock { caseAuthHeaders.append(auth) }
            return auth == "Bearer \(legacySubLowerCase)"
                ? (200, Data(#"{"plan_type":"team"}"#.utf8))
                : (401, Data("{}".utf8))
        }
        let caseRecCred = AccountCredential(
            providerId: "codex", authMethod: .authFile, credential: caseOwnURL.path,
            metadata: ["accountId": "ws-case-rec", "workspaceUserId": "auth0|AbC123", "sourcePath": caseSrcURL.path]
        )
        var caseRecErrorCode: String?
        do {
            _ = try await provider.fetchUsage(with: caseRecCred)
        } catch let error as ProviderError {
            caseRecErrorCode = error.code
        }
        Round24URLStub.uninstall()
        let caseOwnReloaded = try provider.loadCredentials(from: caseOwnURL.path)
        check(
            caseRecErrorCode == "workspace_mismatch"
                && caseAuthHeaders.contains("Bearer \(legacySubMixedCase)")
                && !caseAuthHeaders.contains("Bearer \(legacySubLowerCase)")
                && caseOwnReloaded.accessToken == legacySubMixedCase,
            "401 source recovery rejects case-only differing legacy sub with workspace_mismatch and never sends conflicting source"
        )

        let casePairIdToken = try jwt(["iat": now, "exp": now + 86_400, "sub": "auth0|abc123"])
        let casePairJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "tokens": ["account_id": "ws-case-pair", "access_token": legacySubMixedCase, "id_token": casePairIdToken]
        ]
        let casePairURL = tempDir.appendingPathComponent("case-pair.json")
        try JSONSerialization.data(withJSONObject: casePairJSON).write(to: casePairURL)
        let casePairIdentity = CodexAccountIdentity(authJSON: casePairJSON)
        let casePairCreds = try provider.loadCredentials(from: casePairURL.path)
        check(
            casePairIdentity.accountId == nil && casePairIdentity.userId == nil
                && CodexCredentialPolicy.resolveEffectiveAuthSelection(from: casePairJSON)?.idConflictsWithAccess == true
                && casePairCreds.hasInternalIdentityConflict,
            "internal access/id pair rejects case-only differing legacy sub"
        )

        // Round 27 P2 #1: Root chatgpt_user_id + nested tokens legacy-sub passes reconciliation and propagates user id
        let rootNativeNestedTokensJSON: [String: Any] = [
            "auth_mode": "chatgpt", "chatgpt_user_id": "user-native",
            "tokens": ["account_id": "ws-legacy", "access_token": legacySubOnlyAccess]
        ]
        let rootNativeNestedRec = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: try JSONSerialization.data(withJSONObject: rootNativeNestedTokensJSON),
            expectedIdentity: CodexAccountIdentity(accountId: "ws-legacy", userId: "user-native"),
            candidatePaths: []
        )
        check(
            rootNativeNestedRec.isValidBaseline
                && rootNativeNestedRec.identity.userId == "user-native"
                && (rootNativeNestedRec.nativeJSON["tokens"] as? [String: Any])?["chatgpt_user_id"] as? String == "user-native",
            "reconciliation propagates root chatgpt_user_id into nested legacy-sub clean native payload"
        )

        // Round 27 P2 #2: Reconciliation adopting no-exp consumed nested rotation does not inherit flat root expired
        let noExpHealManagedData = try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": "2020-01-01T00:00:00Z",
            "tokens": ["account_id": "biz-ws", "access_token": olderSecondaryPlus, "refresh_token": "rt-h-noexp", "expired": "2020-01-01T00:00:00Z"]
        ])
        let noExpHealRec = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: noExpHealManagedData,
            expectedIdentity: CodexAccountIdentity(accountId: "biz-ws", userId: "user-dual"),
            candidatePaths: [noExpConsumedURL.path]
        )
        let noExpHealedJSON = noExpHealRec.healedManagedData.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] } ?? [:]
        let noExpHealedURL = tempDir.appendingPathComponent("no-exp-healed.json")
        if let noExpHealedData = noExpHealRec.healedManagedData {
            try noExpHealedData.write(to: noExpHealedURL)
        }
        let noExpHealedReloaded = try? provider.loadCredentials(from: noExpHealedURL.path)
        check(
            noExpHealRec.adoptedLiveCandidate
                && (noExpHealedJSON["tokens"] as? [String: Any])?["expired"] == nil
                && noExpHealedReloaded?.needsRefresh == false,
            "reconciliation adopting no-exp consumed nested rotation does not inherit flat root expired"
        )

        // Round 27 P2 #3 + Round 28 P2 #3: Out-of-range reset_at in ordinary window and spend_control (typed AnyCodable assertions + positive control)
        let overflowResetUsage = provider.parseResponse(
            [
                "plan_type": "plus",
                "rate_limit": ["primary_window": ["used_percent": 20.0, "limit_window_seconds": 18_000, "reset_at": 1e30]],
                "spend_control": ["individual_limit": ["used_percent": 10.0, "reset_at": 1e30]]
            ],
            accountId: "acct-overflow",
            source: SourceInfo(mode: "oauth", type: "codex-auth-json"),
            fallbackEmail: "u@example.invalid"
        )
        let overflowSpendEntry = (overflowResetUsage.extra["extraWindows"]?.value as? [AnyCodable])?.first?.value as? [String: AnyCodable]
        let validResetUsage = provider.parseResponse(
            [
                "plan_type": "plus",
                "rate_limit": ["primary_window": ["used_percent": 20.0, "limit_window_seconds": 18_000, "reset_at": Double(now + 3600)]],
                "spend_control": ["individual_limit": ["used_percent": 10.0, "reset_at": Double(now + 3600)]]
            ],
            accountId: "acct-valid-reset",
            source: SourceInfo(mode: "oauth", type: "codex-auth-json"),
            fallbackEmail: "u@example.invalid"
        )
        let validSpendEntry = (validResetUsage.extra["extraWindows"]?.value as? [AnyCodable])?.first?.value as? [String: AnyCodable]
        check(
            overflowResetUsage.primary?.resetAt == nil
                && overflowResetUsage.primary?.resetDescription == nil
                && overflowSpendEntry?["label"]?.value as? String == "Monthly Credit Limit"
                && overflowSpendEntry?["resetAt"]?.value as? String == ""
                && overflowSpendEntry?["resetDescription"]?.value as? String == ""
                && validResetUsage.primary?.resetAt != nil
                && validResetUsage.primary?.resetDescription?.hasPrefix("Resets in ") == true
                && validSpendEntry?["label"]?.value as? String == "Monthly Credit Limit"
                && !(validSpendEntry?["resetAt"]?.value as? String ?? "").isEmpty
                && (validSpendEntry?["resetDescription"]?.value as? String ?? "").hasPrefix("Resets in "),
            "out-of-range reset_at parses safely (typed spend_control assertion) while valid reset_at formats normally"
        )

        // Round 28 P1 #1: 401 recovery does NOT overwrite managed file that advanced to A3/R3 before recovery snapshot
        let recOwnURL = tempDir.appendingPathComponent("rec-401-own-a1.json")
        let recSrcURL = tempDir.appendingPathComponent("rec-401-src-a2.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "tokens": ["account_id": "biz-ws", "access_token": a1]
        ]).write(to: recOwnURL)
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "tokens": ["account_id": "biz-ws", "access_token": a2, "refresh_token": "r2"]
        ]).write(to: recSrcURL)
        Round24URLStub.install { req in
            if req.value(forHTTPHeaderField: "Authorization") == "Bearer \(a1)" {
                if let advanced = try? JSONSerialization.data(withJSONObject: [
                    "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
                    "tokens": ["account_id": "biz-ws", "access_token": a3, "refresh_token": "r3"]
                ]) {
                    try? advanced.write(to: recOwnURL)
                }
                return (401, Data("{}".utf8))
            }
            if req.value(forHTTPHeaderField: "Authorization") == "Bearer \(a2)" {
                return (200, Data(#"{"plan_type":"team"}"#.utf8))
            }
            return (401, Data("{}".utf8))
        }
        let rec401Cred = AccountCredential(
            providerId: "codex", authMethod: .authFile, credential: recOwnURL.path,
            metadata: ["accountId": "biz-ws", "workspaceUserId": "user-sync", "sourcePath": recSrcURL.path]
        )
        _ = try await provider.fetchUsage(with: rec401Cred)
        Round24URLStub.uninstall()
        let recOwnAfter = (try? JSONSerialization.jsonObject(with: Data(contentsOf: recOwnURL)) as? [String: Any]) ?? [:]
        let recOwnTokens = recOwnAfter["tokens"] as? [String: Any] ?? [:]
        check(
            recOwnTokens["access_token"] as? String == a3 && recOwnTokens["refresh_token"] as? String == "r3",
            "401 recovery does not overwrite managed file that advanced to A3/R3"
        )

        // Round 28 P1 #2 + Round 29 P2 #3: Direct persistRefreshedCredentials(guardFresherDisk: true) on reversed dual-layout destination + writable stale positive control
        let revSyncSrcURL = tempDir.appendingPathComponent("rev-sync-src-rev.json")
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
            accountId: "biz-ws", accountEmail: nil, jwtPlanType: "team", jwtUserId: "user-sync",
            needsRefresh: false, isApiKeyMode: false
        )
        let revBlocked = provider.persistRefreshedCredentials(
            a2r2Creds, replacing: revStaleOrig, to: revSyncSrcURL.path, guardFresherDisk: true
        )
        let writableStaleDstURL = tempDir.appendingPathComponent("writable-stale-dst.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "tokens": ["account_id": "biz-ws", "access_token": a1, "refresh_token": "r1"]
        ]).write(to: writableStaleDstURL)
        let writableStaleOrig = try provider.loadCredentials(from: writableStaleDstURL.path)
        let writablePersisted = provider.persistRefreshedCredentials(
            a2r2Creds, replacing: writableStaleOrig, to: writableStaleDstURL.path, guardFresherDisk: true
        )
        let writableAfter = try provider.loadCredentials(from: writableStaleDstURL.path)
        let revAfterBytes = try Data(contentsOf: revSyncSrcURL)
        check(
            revBlocked == nil
                && revAfterBytes == revAdvancedBytes
                && writablePersisted != nil
                && writableAfter.accessToken == a2
                && writableAfter.refreshToken == "r2",
            "direct persistRefreshedCredentials(guardFresherDisk: true) protects reversed dual-layout destination and writes stale destination"
        )

        // Round 28 P2 #1: Guarded reload rejects case-only legacy sub change even with expectedIdentity
        let reloadCaseURL = tempDir.appendingPathComponent("reload-case-swap.json")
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
        var reloadRejectedCase = false
        do {
            _ = try provider.reloadGuardedCredentials(
                fallback: reloadCaseOrig,
                credentialPath: reloadCaseURL.path,
                expectedIdentity: CodexAccountIdentity(credential: reloadCaseCred)
            )
        } catch let error as ProviderError {
            reloadRejectedCase = (error.code == "account_mismatch")
        }
        check(reloadRejectedCase, "reloadGuardedCredentials rejects case-only legacy sub swap even with expectedIdentity")

        // Round 28 P2 #2: buildHealedManagedData propagates validated explicit native user into managed copy
        let jwtNativeOlder = try jwt([
            "iat": now - 100, "exp": now + 86_400,
            "https://api.openai.com/auth": ["chatgpt_account_id": "ws-legacy", "chatgpt_user_id": "user-native"]
        ])
        let healNativeManagedData = try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": "2020-01-01T00:00:00Z",
            "tokens": ["account_id": "ws-legacy", "access_token": jwtNativeOlder, "refresh_token": "rt-nat-old"]
        ])
        let healNativeLiveURL = tempDir.appendingPathComponent("heal-native-live.json")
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
        let healNativeJSON = healNativeRec.healedManagedData.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] } ?? [:]
        check(
            healNativeRec.adoptedLiveCandidate
                && (healNativeJSON["tokens"] as? [String: Any])?["chatgpt_user_id"] as? String == "user-native"
                && CodexAccountIdentity(authJSON: healNativeJSON).userId == "user-native",
            "buildHealedManagedData propagates validated explicit native user into managed copy"
        )

        // Round 29 P1 #1: Same-access A2/R2 -> A2/R3 rotation during 401 recovery never restores retired R2
        let sameAccRecOwnURL = tempDir.appendingPathComponent("same-acc-rec-own.json")
        let sameAccRecSrcURL = tempDir.appendingPathComponent("same-acc-rec-src.json")
        let sameAccA1 = try jwt(["jti": "same-rec-a1", "iat": now - 200, "exp": now + 86_400, "https://api.openai.com/auth": ["chatgpt_account_id": "ws-same-rec", "chatgpt_plan_type": "team", "chatgpt_user_id": "user-same-rec"]])
        let sameAccA2 = try jwt(["jti": "same-rec-a2", "iat": now + 100, "exp": now + 172_800, "https://api.openai.com/auth": ["chatgpt_account_id": "ws-same-rec", "chatgpt_plan_type": "team", "chatgpt_user_id": "user-same-rec"]])
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "tokens": ["account_id": "ws-same-rec", "access_token": sameAccA1]
        ]).write(to: sameAccRecOwnURL)
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": "2020-01-01T00:00:00Z",
            "tokens": ["account_id": "ws-same-rec", "access_token": sameAccA2, "refresh_token": "r2-retired"]
        ]).write(to: sameAccRecSrcURL)
        let sameAccOAuthResp = try JSONSerialization.data(withJSONObject: ["access_token": sameAccA2, "refresh_token": "r3-rotated"])
        Round24URLStub.install { req in
            if req.url?.host == "auth.openai.com" { return (200, sameAccOAuthResp) }
            return req.value(forHTTPHeaderField: "Authorization") == "Bearer \(sameAccA2)"
                ? (200, Data(#"{"plan_type":"team"}"#.utf8))
                : (401, Data("{}".utf8))
        }
        let sameAccRecCred = AccountCredential(
            providerId: "codex", authMethod: .authFile, credential: sameAccRecOwnURL.path,
            metadata: ["accountId": "ws-same-rec", "workspaceUserId": "user-same-rec", "sourcePath": sameAccRecSrcURL.path]
        )
        _ = try await provider.fetchUsage(with: sameAccRecCred)
        Round24URLStub.uninstall()
        let sameAccOwnReloaded = try provider.loadCredentials(from: sameAccRecOwnURL.path)
        let sameAccSrcReloaded = try provider.loadCredentials(from: sameAccRecSrcURL.path)
        check(
            sameAccOwnReloaded.accessToken == sameAccA2 && sameAccOwnReloaded.refreshToken == "r3-rotated"
                && sameAccSrcReloaded.accessToken == sameAccA2 && sameAccSrcReloaded.refreshToken == "r3-rotated",
            "same-access A2/R2 -> A2/R3 rotation during 401 recovery never restores retired R2"
        )

        // Round 29 P2 #1: persistRefreshedCredentials propagates explicit native user into JWT-native managed destination
        let syncNativeDestURL = tempDir.appendingPathComponent("sync-native-dest.json")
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
        let syncNativePersisted = provider.persistRefreshedCredentials(syncNativeSrcCreds, replacing: syncNativeDestOrig, to: syncNativeDestURL.path)
        let syncNativeDestReloaded = try provider.loadCredentials(from: syncNativeDestURL.path)
        let syncNativeDestJSON = (try? JSONSerialization.jsonObject(with: Data(contentsOf: syncNativeDestURL)) as? [String: Any]) ?? [:]
        check(
            syncNativePersisted != nil
                && syncNativeDestReloaded.accessToken == legacySubRefreshedSame
                && syncNativeDestReloaded.refreshToken == "rt-src-new"
                && syncNativeDestReloaded.accountId == "ws-legacy"
                && syncNativeDestReloaded.jwtUserId == "user-native"
                && CodexAccountIdentity(authJSON: syncNativeDestJSON).userId == "user-native",
            "persistRefreshedCredentials replaces tokens and preserves explicit native user into JWT-native managed destination"
        )

        // Round 29 P2 #2: Flat managed healing materializes account_id when replacing JWT-only workspace with legacy-sub candidate
        let flatJwtOnlyData = try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": "2020-01-01T00:00:00Z",
            "access_token": jwtNativeOlder, "refresh_token": "rt-flat-old"
        ])
        let flatHealRec = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: flatJwtOnlyData,
            expectedIdentity: CodexAccountIdentity(accountId: "ws-legacy", userId: "user-native"),
            candidatePaths: [healNativeLiveURL.path]
        )
        let flatHealJSON = flatHealRec.healedManagedData.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] } ?? [:]
        check(
            flatHealRec.adoptedLiveCandidate
                && flatHealJSON["account_id"] as? String == "ws-legacy"
                && flatHealJSON["chatgpt_user_id"] as? String == "user-native"
                && CodexAccountIdentity(authJSON: flatHealJSON) == CodexAccountIdentity(accountId: "ws-legacy", userId: "user-native"),
            "flat managed healing materializes account_id for JWT-only workspace replaced with legacy-sub candidate"
        )

        // Round 30 P1 #1: Source rotates A2/R2 -> A2/R3 during recovery usage read; managed file must NOT receive retired R2
        let srcRotA1 = try jwt(["jti": "src-rot-a1", "iat": now - 200, "exp": now + 86_400, "https://api.openai.com/auth": ["chatgpt_account_id": "ws-src-rot", "chatgpt_plan_type": "team", "chatgpt_user_id": "user-src-rot"]])
        let srcRotA2 = try jwt(["jti": "src-rot-a2", "iat": now + 100, "exp": now + 172_800, "https://api.openai.com/auth": ["chatgpt_account_id": "ws-src-rot", "chatgpt_plan_type": "team", "chatgpt_user_id": "user-src-rot"]])
        let srcRotOwnURL = tempDir.appendingPathComponent("src-rot-own.json")
        let srcRotSrcURL = tempDir.appendingPathComponent("src-rot-src.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "tokens": ["account_id": "ws-src-rot", "access_token": srcRotA1]
        ]).write(to: srcRotOwnURL)
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "tokens": ["account_id": "ws-src-rot", "access_token": srcRotA2, "refresh_token": "r2-src-old"]
        ]).write(to: srcRotSrcURL)
        Round24URLStub.install { req in
            if req.value(forHTTPHeaderField: "Authorization") == "Bearer \(srcRotA2)" {
                if let rotated = try? JSONSerialization.data(withJSONObject: [
                    "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
                    "tokens": ["account_id": "ws-src-rot", "access_token": srcRotA2, "refresh_token": "r3-src-new"]
                ]) {
                    try? rotated.write(to: srcRotSrcURL)
                }
                return (200, Data(#"{"plan_type":"team"}"#.utf8))
            }
            return (401, Data("{}".utf8))
        }
        let srcRotCred = AccountCredential(
            providerId: "codex", authMethod: .authFile, credential: srcRotOwnURL.path,
            metadata: ["accountId": "ws-src-rot", "workspaceUserId": "user-src-rot", "sourcePath": srcRotSrcURL.path]
        )
        _ = try await provider.fetchUsage(with: srcRotCred)
        Round24URLStub.uninstall()
        let srcRotSrcReloaded = try provider.loadCredentials(from: srcRotSrcURL.path)
        let srcRotOwnAfter = try provider.loadCredentials(from: srcRotOwnURL.path)
        check(
            srcRotSrcReloaded.refreshToken == "r3-src-new"
                && srcRotOwnAfter.refreshToken != "r2-src-old"
                && srcRotOwnAfter.accessToken == srcRotA1,
            "source rotating A2/R2 -> A2/R3 during recovery read never copies retired R2 into managed file"
        )

        // Round 30 P1 #2: Same-access rotation A2/R2 -> A2/R3 preserves unrelated peer A2/R4 + stale alternate A1/R1
        let peerRotOwnURL = tempDir.appendingPathComponent("peer-rot-own.json")
        let peerRotSrcURL = tempDir.appendingPathComponent("peer-rot-src.json")
        let peerA1 = try jwt(["jti": "peer-rot-a1", "iat": now - 200, "exp": now + 86_400, "https://api.openai.com/auth": ["chatgpt_account_id": "ws-peer-rot", "chatgpt_plan_type": "team", "chatgpt_user_id": "user-peer-rot"]])
        let peerA2 = try jwt(["jti": "peer-rot-a2", "iat": now + 100, "exp": now + 172_800, "https://api.openai.com/auth": ["chatgpt_account_id": "ws-peer-rot", "chatgpt_plan_type": "team", "chatgpt_user_id": "user-peer-rot"]])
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
        Round24URLStub.install { req in
            if req.url?.host == "auth.openai.com" {
                peerOAuthCountLock.withLock { peerOAuthCount += 1 }
                return (200, peerOAuthResp)
            }
            return req.value(forHTTPHeaderField: "Authorization") == "Bearer \(peerA2)"
                ? (200, Data(#"{"plan_type":"team"}"#.utf8))
                : (401, Data("{}".utf8))
        }
        let peerRotCred = AccountCredential(
            providerId: "codex", authMethod: .authFile, credential: peerRotOwnURL.path,
            metadata: ["accountId": "ws-peer-rot", "workspaceUserId": "user-peer-rot", "sourcePath": peerRotSrcURL.path]
        )
        _ = try await provider.fetchUsage(with: peerRotCred)
        Round24URLStub.uninstall()
        let peerRotOwnAfter = try provider.loadCredentials(from: peerRotOwnURL.path)
        let peerRotSrcAfter = (try? JSONSerialization.jsonObject(with: Data(contentsOf: peerRotSrcURL)) as? [String: Any]) ?? [:]
        let peerGuardLoaded: CodexRefreshGuardStore.Document? = {
            if case .loaded(let doc) = CodexRefreshGuardStore.load(homeDirectory: tempDir.path) { return doc }
            return nil
        }()
        let peerIdentityKey = CodexAccountIdentity(accountId: "ws-peer-rot", userId: "user-peer-rot").nativeKey!
        let peerGuardEntry = peerGuardLoaded?.entriesByIdentity[peerIdentityKey]
        let peerR2Burned = peerGuardEntry?.matchesExactBurned(
            accessDigest: nil,
            refreshDigest: CodexCredentialPolicy.tokenDigest("r2-peer")
        ) == true
        let peerA2OrR3Burned = peerGuardEntry?.matchesExactBurned(
            accessDigest: CodexCredentialPolicy.tokenDigest(peerA2),
            refreshDigest: CodexCredentialPolicy.tokenDigest("r3-peer")
        ) == true
        check(
            peerOAuthCountLock.withLock({ peerOAuthCount }) == 1
                && peerGuardEntry != nil
                && peerRotOwnAfter.refreshToken == "r3-peer"
                && peerRotSrcAfter["refresh_token"] as? String == "r4-peer"
                && peerR2Burned
                && !peerA2OrR3Burned,
            "same-access rotation A2/R2 -> A2/R3 preserves unrelated peer A2/R4 and burns only R2"
        )

        // Round 30 P2 #1: Mixed-case WS-Legacy / User-Native preserves exact rendererPrincipal & rendererOwnerHash
        let mixedSrcJSON: [String: Any] = [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "account_id": "WS-Legacy", "chatgpt_user_id": "User-Native",
            "access_token": legacySubRefreshedSame, "refresh_token": "rt-mixed-new"
        ]
        let mixedSrcURL = tempDir.appendingPathComponent("mixed-case-src.json")
        try JSONSerialization.data(withJSONObject: mixedSrcJSON).write(to: mixedSrcURL)
        let expectedHash = CodexAccountIdentity.rendererOwnerHash(fromAuthJSON: mixedSrcJSON)
        let mixedSrcCreds = try provider.loadCredentials(from: mixedSrcURL.path)
        let mixedDestURL = tempDir.appendingPathComponent("mixed-case-dest.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": "2020-01-01T00:00:00Z",
            "tokens": ["account_id": "WS-Legacy", "access_token": jwtNativeOlder, "refresh_token": "rt-mixed-old"]
        ]).write(to: mixedDestURL)
        let mixedDestOrig = try provider.loadCredentials(from: mixedDestURL.path)
        let mixedPersisted = provider.persistRefreshedCredentials(mixedSrcCreds, replacing: mixedDestOrig, to: mixedDestURL.path)
        let mixedDestAfterJSON = (try? JSONSerialization.jsonObject(with: Data(contentsOf: mixedDestURL)) as? [String: Any]) ?? [:]
        let mixedHealRec = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: flatJwtOnlyData,
            expectedIdentity: CodexAccountIdentity(accountId: "ws-legacy", userId: "user-native"),
            candidatePaths: [mixedSrcURL.path]
        )
        let mixedHealJSON = mixedHealRec.healedManagedData.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] } ?? [:]
        check(
            mixedPersisted != nil
                && CodexAccountIdentity.rendererPrincipal(fromAuthJSON: mixedDestAfterJSON)?.userId == "User-Native"
                && CodexAccountIdentity.rendererPrincipal(fromAuthJSON: mixedDestAfterJSON)?.accountId == "WS-Legacy"
                && expectedHash != nil
                && CodexAccountIdentity.rendererOwnerHash(fromAuthJSON: mixedDestAfterJSON) == expectedHash
                && mixedHealRec.adoptedLiveCandidate
                && mixedHealJSON["account_id"] as? String == "WS-Legacy"
                && mixedHealJSON["chatgpt_user_id"] as? String == "User-Native"
                && CodexAccountIdentity.rendererPrincipal(fromAuthJSON: mixedHealJSON)?.userId == "User-Native"
                && CodexAccountIdentity.rendererPrincipal(fromAuthJSON: mixedHealJSON)?.accountId == "WS-Legacy"
                && CodexAccountIdentity.rendererOwnerHash(fromAuthJSON: mixedHealJSON) == expectedHash,
            "mixed-case WS-Legacy / User-Native preserves exact rendererPrincipal and rendererOwnerHash across sync and healing"
        )

        // 81. Round 31 P1 #1: Combined #75/#78 — recovery refreshes source A2/R2 -> A2/R3, then source advances to A2/R4 during usage GET
        let r31OwnURL = tempDir.appendingPathComponent("r31-sync-own.json")
        let r31SrcURL = tempDir.appendingPathComponent("r31-sync-src.json")
        let r31A1 = try jwt(["jti": "r31-a1", "iat": now - 500, "exp": now + 86_400, "https://api.openai.com/auth": ["chatgpt_account_id": "ws-r31-sync", "chatgpt_plan_type": "team", "chatgpt_user_id": "user-r31-sync"]])
        let r31A2 = try jwt(["jti": "r31-a2", "iat": now + 100, "exp": now + 172_800, "https://api.openai.com/auth": ["chatgpt_account_id": "ws-r31-sync", "chatgpt_plan_type": "team", "chatgpt_user_id": "user-r31-sync"]])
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
        Round24URLStub.install { req in
            if req.url?.host == "auth.openai.com" {
                r31OAuthCountLock.withLock { r31OAuthCount += 1 }
                return (200, r31OAuthResp)
            }
            if req.value(forHTTPHeaderField: "Authorization") == "Bearer \(r31A2)" {
                if let advanced = try? JSONSerialization.data(withJSONObject: [
                    "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
                    "tokens": ["account_id": "ws-r31-sync", "access_token": r31A2, "refresh_token": "r4-r31"]
                ]) {
                    try? advanced.write(to: r31SrcURL)
                }
                return (200, Data(#"{"plan_type":"team"}"#.utf8))
            }
            return (401, Data("{}".utf8))
        }
        let r31Cred = AccountCredential(
            providerId: "codex", authMethod: .authFile, credential: r31OwnURL.path,
            metadata: ["accountId": "ws-r31-sync", "workspaceUserId": "user-r31-sync", "sourcePath": r31SrcURL.path]
        )
        _ = try await provider.fetchUsage(with: r31Cred)
        Round24URLStub.uninstall()
        let r31SrcAfter = try provider.loadCredentials(from: r31SrcURL.path)
        let r31OwnAfter = try provider.loadCredentials(from: r31OwnURL.path)
        check(
            r31OAuthCountLock.withLock({ r31OAuthCount }) == 1
                && r31SrcAfter.refreshToken == "r4-r31"
                && r31OwnAfter.accessToken == r31A1
                && r31OwnAfter.refreshToken == "r1-r31",
            "donor advancing A2/R3 -> A2/R4 during post-mint usage GET prevents syncValidatedCopies from writing retired R3"
        )

        // 82. Round 31 P2 #2: Canonical multi-path lock domain for non-native pairs vs native/bak collapse
        let r31LockManaged = tempDir.appendingPathComponent("lock-z-managed.json").path
        let r31LockSource = tempDir.appendingPathComponent("lock-a-source.json").path
        let r31Native = "\(tempDir.path)/.codex/auth.json"
        let r31NativeBak = "\(tempDir.path)/.codex/auth.json.bak"
        let nonNativeBases = CodexCredentialPolicy.codexAuthLockBases(for: [r31LockManaged, r31LockSource], homeDirectory: tempDir.path)
        let nativeCollapsedBases = CodexCredentialPolicy.codexAuthLockBases(for: [r31Native, r31NativeBak], homeDirectory: tempDir.path)
        let expectedNonNative = [
            URL(fileURLWithPath: r31LockSource).resolvingSymlinksInPath().standardizedFileURL.path,
            URL(fileURLWithPath: r31LockManaged).resolvingSymlinksInPath().standardizedFileURL.path
        ].sorted()
        let expectedNative = [URL(fileURLWithPath: r31Native).resolvingSymlinksInPath().standardizedFileURL.path]
        let lockContentionTimedOut: Bool = try await CodexCredentialPolicy.withCodexAuthFileLock(paths: [r31LockSource], homeDirectory: tempDir.path, timeoutSeconds: 1.0) {
            do {
                try await CodexCredentialPolicy.withCodexAuthFileLock(paths: [r31LockManaged, r31LockSource], homeDirectory: tempDir.path, timeoutSeconds: 0.15) {}
                return false
            } catch let err as ProviderError {
                return err.code == "refresh_lock_timeout"
            }
        }
        check(
            nonNativeBases == expectedNonNative
                && nativeCollapsedBases == expectedNative
                && lockContentionTimedOut,
            "codexAuthLockBases locks both sorted non-native paths, collapses auth.json + auth.json.bak, and serializes overlapping lock requests"
        )

        // 83. Round 31 P2 #3: Same-access rotation preserves unrelated peer verifiedRecoveryChains entry
        let r31GuardHome = tempDir.appendingPathComponent("r31-guard-home")
        try FileManager.default.createDirectory(at: r31GuardHome, withIntermediateDirectories: true)
        let r31IdKey = "ws-r31-ver:user-r31-ver"
        let r31RecA2 = CodexCredentialPolicy.tokenDigest("r31-ver-a2")
        let r31RecR2 = CodexCredentialPolicy.tokenDigest("r31-ver-r2")
        let r31RecR4 = CodexCredentialPolicy.tokenDigest("r31-ver-r4")
        let r31RecR5 = CodexCredentialPolicy.tokenDigest("r31-ver-r5")
        let r31RecR6 = CodexCredentialPolicy.tokenDigest("r31-ver-r6")
        let r31ChainR2 = CodexRefreshGuardStore.BurnedChainRecord(refreshTokenDigest: r31RecR2, accessTokenDigest: r31RecA2, accessTokenIssuedAt: Double(now))
        let r31ChainR4 = CodexRefreshGuardStore.BurnedChainRecord(refreshTokenDigest: r31RecR4, accessTokenDigest: r31RecA2, accessTokenIssuedAt: Double(now))
        let r31ChainR5 = CodexRefreshGuardStore.BurnedChainRecord(refreshTokenDigest: r31RecR5, accessTokenDigest: r31RecA2, accessTokenIssuedAt: Double(now))
        let r31ChainR6 = CodexRefreshGuardStore.BurnedChainRecord(refreshTokenDigest: r31RecR6, accessTokenDigest: r31RecA2, accessTokenIssuedAt: Double(now))
        try CodexRefreshGuardStore.completeVerifiedRecovery(homeDirectory: r31GuardHome.path, identityKey: r31IdKey, verifiedChain: r31ChainR2)
        // Seed entry with both (A2, R2) and peer (A2, R4)
        let r31SeedURL = r31GuardHome.appendingPathComponent("Library/Application Support/AIUsage/codex-refresh-guard.json")
        try FileManager.default.createDirectory(at: r31SeedURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let r31SeedDoc = CodexRefreshGuardStore.Document(entriesByIdentity: [
            r31IdKey: CodexRefreshGuardStore.Entry(verifiedRecoveryChains: [r31ChainR2, r31ChainR4])
        ])
        try JSONEncoder().encode(r31SeedDoc).write(to: r31SeedURL)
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
        let r31AfterComplete: CodexRefreshGuardStore.Entry? = {
            if case .loaded(let doc) = CodexRefreshGuardStore.load(homeDirectory: r31GuardHome.path) {
                return doc.entriesByIdentity[r31IdKey]
            }
            return nil
        }()
        // Also verify downgradeInFlightBurnToRefreshOnly preserves peer (A2, R6) on unpersisted same-access rotation of R5
        let r31SeedDoc2 = CodexRefreshGuardStore.Document(entriesByIdentity: [
            r31IdKey: CodexRefreshGuardStore.Entry(verifiedRecoveryChains: [r31ChainR5, r31ChainR6])
        ])
        try JSONEncoder().encode(r31SeedDoc2).write(to: r31SeedURL)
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
        let r31AfterDowngrade: CodexRefreshGuardStore.Entry? = {
            if case .loaded(let doc) = CodexRefreshGuardStore.load(homeDirectory: r31GuardHome.path) {
                return doc.entriesByIdentity[r31IdKey]
            }
            return nil
        }()
        // Also verify rollbackInFlightDispatch restores peer (A2, R8), and negative guard blocks restoring R4 when below compactedIssuedAtFloor
        let r31RecR7 = CodexCredentialPolicy.tokenDigest("r31-ver-r7")
        let r31RecR8 = CodexCredentialPolicy.tokenDigest("r31-ver-r8")
        let r31ChainR7 = CodexRefreshGuardStore.BurnedChainRecord(refreshTokenDigest: r31RecR7, accessTokenDigest: r31RecA2, accessTokenIssuedAt: Double(now))
        let r31ChainR8 = CodexRefreshGuardStore.BurnedChainRecord(refreshTokenDigest: r31RecR8, accessTokenDigest: r31RecA2, accessTokenIssuedAt: Double(now))
        let r31SeedDoc3 = CodexRefreshGuardStore.Document(entriesByIdentity: [
            r31IdKey: CodexRefreshGuardStore.Entry(verifiedRecoveryChains: [r31ChainR7, r31ChainR8])
        ])
        try JSONEncoder().encode(r31SeedDoc3).write(to: r31SeedURL)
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
        let r31AfterRollback: CodexRefreshGuardStore.Entry? = {
            if case .loaded(let doc) = CodexRefreshGuardStore.load(homeDirectory: r31GuardHome.path) {
                return doc.entriesByIdentity[r31IdKey]
            }
            return nil
        }()
        let r31SeedDoc4 = CodexRefreshGuardStore.Document(entriesByIdentity: [
            r31IdKey: CodexRefreshGuardStore.Entry(
                compactedIssuedAtFloor: Double(now) + 100,
                verifiedRecoveryChains: [r31ChainR4]
            )
        ])
        try JSONEncoder().encode(r31SeedDoc4).write(to: r31SeedURL)
        CodexRefreshGuardStore.completePersistedRefresh(
            homeDirectory: r31GuardHome.path,
            identityKey: r31IdKey,
            chain: r31ChainR2,
            didRotateRefreshToken: true,
            didRotateAccessToken: false,
            wasPreviouslyBurned: false,
            consumedPath: r31OwnURL.path,
            consumedTokenFingerprint: "fp-r31-4",
            restoredVerifiedChains: [CodexRefreshGuardStore.BurnedChainRecord(refreshTokenDigest: r31RecR4, accessTokenDigest: r31RecA2, accessTokenIssuedAt: Double(now) - 10)]
        )
        let r31AfterFloorBlock: CodexRefreshGuardStore.Entry? = {
            if case .loaded(let doc) = CodexRefreshGuardStore.load(homeDirectory: r31GuardHome.path) {
                return doc.entriesByIdentity[r31IdKey]
            }
            return nil
        }()
        check(
            r31AfterComplete?.verifiedRecoveryChains.contains(r31ChainR4) == true
                && r31AfterComplete?.verifiedRecoveryChains.contains(r31ChainR2) == false
                && r31AfterComplete?.matchesExactBurned(accessDigest: nil, refreshDigest: r31RecR2) == true
                && r31AfterComplete?.matchesExactBurned(accessDigest: r31RecA2, refreshDigest: nil) == false
                && r31AfterDowngrade?.verifiedRecoveryChains.contains(r31ChainR6) == true
                && r31AfterDowngrade?.verifiedRecoveryChains.contains(r31ChainR5) == false
                && r31AfterDowngrade?.matchesExactBurned(accessDigest: nil, refreshDigest: r31RecR5) == true
                && r31AfterDowngrade?.matchesExactBurned(accessDigest: r31RecA2, refreshDigest: nil) == false
                && r31AfterRollback?.verifiedRecoveryChains.contains(r31ChainR8) == true
                && r31AfterRollback?.verifiedRecoveryChains.contains(r31ChainR7) == true
                && r31AfterFloorBlock?.verifiedRecoveryChains.contains { $0.refreshTokenDigest == r31RecR4 && $0.accessTokenIssuedAt == Double(now) - 10 } == false,
            "same-access complete, downgrade, and rollback preserve unrelated peer verifiedRecoveryChains and honor compacted floor"
        )

        // 84. Round 31 P2 #4: Claimless OAuth replacement preserves rawUserId; persist & heal upgrade lowercase explicit user/account
        let r31ClaimlessJWT = try jwt(["jti": "r31-claimless", "iat": now + 200, "exp": now + 172_800])
        let r31MixedLowerURL = tempDir.appendingPathComponent("r31-mixed-lower.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": "2020-01-01T00:00:00Z",
            "account_id": "ws-legacy", "chatgpt_user_id": "user-native",
            "access_token": jwtNativeOlder, "refresh_token": "rt-r31-old"
        ]).write(to: r31MixedLowerURL)
        Round24URLStub.install { req in
            if req.url?.host == "auth.openai.com" {
                let body = (try? JSONSerialization.data(withJSONObject: ["access_token": r31ClaimlessJWT, "refresh_token": "rt-r31-new"])) ?? Data()
                return (200, body)
            }
            return (200, Data(#"{"plan_type":"team"}"#.utf8))
        }
        let r31RefreshedCreds = try await provider.performOAuthRefresh(mixedSrcCreds, refreshToken: "rt-mixed-new")
        Round24URLStub.uninstall()
        let r31LowerOrig = try provider.loadCredentials(from: r31MixedLowerURL.path)
        let r31PersistedLower = provider.persistRefreshedCredentials(r31RefreshedCreds, replacing: r31LowerOrig, to: r31MixedLowerURL.path)
        let r31LowerAfterJSON = (try? JSONSerialization.jsonObject(with: Data(contentsOf: r31MixedLowerURL)) as? [String: Any]) ?? [:]
        let r31LowerManagedData = try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": "2020-01-01T00:00:00Z",
            "account_id": "ws-legacy", "chatgpt_user_id": "user-native",
            "access_token": jwtNativeOlder, "refresh_token": "rt-r31-old"
        ])
        let r31HealRec = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: r31LowerManagedData,
            expectedIdentity: CodexAccountIdentity(accountId: "ws-legacy", userId: "user-native"),
            candidatePaths: [mixedSrcURL.path]
        )
        let r31HealJSON = r31HealRec.healedManagedData.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] } ?? [:]
        check(
            r31RefreshedCreds.rawUserId == "User-Native"
                && r31RefreshedCreds.jwtUserId == "user-native"
                && r31PersistedLower != nil
                && r31LowerAfterJSON["chatgpt_user_id"] as? String == "User-Native"
                && r31LowerAfterJSON["account_id"] as? String == "WS-Legacy"
                && CodexAccountIdentity.rendererPrincipal(fromAuthJSON: r31LowerAfterJSON)?.userId == "User-Native"
                && CodexAccountIdentity.rendererOwnerHash(fromAuthJSON: r31LowerAfterJSON) == expectedHash
                && r31HealRec.adoptedLiveCandidate
                && r31HealJSON["chatgpt_user_id"] as? String == "User-Native"
                && r31HealJSON["account_id"] as? String == "WS-Legacy"
                && CodexAccountIdentity.rendererOwnerHash(fromAuthJSON: r31HealJSON) == expectedHash,
            "claimless OAuth refresh preserves rawUserId and persist/heal upgrade lowercase explicit user & account casing"
        )

        // 85. Round 32 P1 #1: Raw recovery revalidates refresh guard inside lock before copying sourceData
        let r32BurnOwnURL = tempDir.appendingPathComponent("r32-burn-own.json")
        let r32BurnSrcURL = tempDir.appendingPathComponent("r32-burn-src.json")
        let r32BurnA1 = try jwt(["jti": "r32-burn-a1", "iat": now - 500, "exp": now + 86_400, "https://api.openai.com/auth": ["chatgpt_account_id": "ws-r32-burn", "chatgpt_plan_type": "team", "chatgpt_user_id": "user-r32-burn"]])
        let r32BurnA2 = try jwt(["jti": "r32-burn-a2", "iat": now + 100, "exp": now + 172_800, "https://api.openai.com/auth": ["chatgpt_account_id": "ws-r32-burn", "chatgpt_plan_type": "team", "chatgpt_user_id": "user-r32-burn"]])
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "tokens": ["account_id": "ws-r32-burn", "access_token": r32BurnA1]
        ]).write(to: r32BurnOwnURL)
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "tokens": ["account_id": "ws-r32-burn", "access_token": r32BurnA2, "refresh_token": "r2-r32-burn"]
        ]).write(to: r32BurnSrcURL)
        Round24URLStub.install { req in
            if req.value(forHTTPHeaderField: "Authorization") == "Bearer \(r32BurnA2)" {
                let burnIdKey = CodexAccountIdentity(accountId: "ws-r32-burn", userId: "user-r32-burn").nativeKey!
                let burnChain = CodexRefreshGuardStore.BurnedChainRecord(
                    refreshTokenDigest: CodexCredentialPolicy.tokenDigest("r2-r32-burn"),
                    accessTokenDigest: CodexCredentialPolicy.tokenDigest(r32BurnA2),
                    accessTokenIssuedAt: Double(now + 100)
                )
                CodexRefreshGuardStore.updateUnpersistedStop(
                    homeDirectory: tempDir.path,
                    identityKey: burnIdKey,
                    consumedPath: r32BurnSrcURL.path,
                    consumedTokenFingerprint: "fp-r32-burn",
                    credentialTokenFingerprints: ["fp-r32-burn"],
                    burnedChain: burnChain,
                    errorCode: "refresh_token_reused",
                    errorMessage: "burned mid-flight",
                    suppressCacheProjection: false
                )
                return (200, Data(#"{"plan_type":"team"}"#.utf8))
            }
            return (401, Data("{}".utf8))
        }
        let r32BurnCred = AccountCredential(
            providerId: "codex", authMethod: .authFile, credential: r32BurnOwnURL.path,
            metadata: ["accountId": "ws-r32-burn", "workspaceUserId": "user-r32-burn", "sourcePath": r32BurnSrcURL.path]
        )
        _ = try await provider.fetchUsage(with: r32BurnCred)
        Round24URLStub.uninstall()
        let r32BurnOwnAfter = try provider.loadCredentials(from: r32BurnOwnURL.path)
        check(
            r32BurnOwnAfter.accessToken == r32BurnA1 && r32BurnOwnAfter.refreshToken == nil,
            "raw recovery revalidates guard store inside write lock and never copies mid-flight burned source"
        )

        // 86. Round 32 P2 #2: Validated same-second alternate heals older sibling copy via syncValidatedCopies
        let r32AltDonorURL = tempDir.appendingPathComponent("r32-alt-donor.json")
        let r32AltOlderURL = tempDir.appendingPathComponent("r32-alt-older.json")
        let r32AltA0 = try jwt(["jti": "r32-alt-a0", "iat": now - 500, "exp": now + 86_400, "https://api.openai.com/auth": ["chatgpt_account_id": "ws-r32-alt", "chatgpt_plan_type": "team", "chatgpt_user_id": "user-r32-alt"]])
        let r32AltA1 = try jwt(["jti": "r32-alt-a1", "iat": now + 100, "exp": now + 172_800, "https://api.openai.com/auth": ["chatgpt_account_id": "ws-r32-alt", "chatgpt_plan_type": "team", "chatgpt_user_id": "user-r32-alt"]])
        let r32AltA2 = try jwt(["jti": "r32-alt-a2", "iat": now + 100, "exp": now + 172_800, "https://api.openai.com/auth": ["chatgpt_account_id": "ws-r32-alt", "chatgpt_plan_type": "team", "chatgpt_user_id": "user-r32-alt"]])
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
        let r32AltValidated = r32AltDonorCreds.sameSecondAlternateCredentials!
        await provider.syncValidatedCopies(
            r32AltValidated,
            at: [r32AltOlderURL.path, r32AltDonorURL.path],
            rejectedAccessTokens: [r32AltA1],
            rejectedRefreshTokens: ["r1-r32-alt"]
        )
        let r32AltOlderAfter = try provider.loadCredentials(from: r32AltOlderURL.path)
        check(
            r32AltOlderAfter.accessToken == r32AltA2 && r32AltOlderAfter.refreshToken == "r2-r32-alt",
            "syncValidatedCopies accepts validated same-second alternate and heals older sibling copy"
        )

        // 87. Round 32 P2 #3 & #4: Claimless OAuth with retained legacy-subject id_token & equal-iat nested explicit user casing
        let r32OrigAccess = try jwt(["jti": "r32-orig-a", "iat": now - 100, "exp": now + 86_400, "https://api.openai.com/auth": ["chatgpt_account_id": "ws-r32-id", "chatgpt_plan_type": "team", "chatgpt_user_id": "User-Native"]])
        let r32LegacySubId = try jwt(["jti": "r32-legacy-id", "sub": "auth0|legacy-r32", "https://api.openai.com/auth": ["chatgpt_account_id": "ws-r32-id", "chatgpt_plan_type": "team"]])
        let r32RetainURL = tempDir.appendingPathComponent("r32-retain.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()),
            "tokens": ["account_id": "ws-r32-id", "access_token": r32OrigAccess, "id_token": r32LegacySubId, "refresh_token": "rt-r32-old"]
        ]).write(to: r32RetainURL)
        let r32RetainOrig = try provider.loadCredentials(from: r32RetainURL.path)
        let r32ClaimlessAccess = try jwt(["jti": "r32-cl-a", "iat": now + 200, "exp": now + 172_800])
        Round24URLStub.install { req in
            if req.url?.host == "auth.openai.com" {
                let body = (try? JSONSerialization.data(withJSONObject: ["access_token": r32ClaimlessAccess, "refresh_token": "rt-r32-new"])) ?? Data()
                return (200, body)
            }
            return (200, Data(#"{"plan_type":"team"}"#.utf8))
        }
        let r32RetainedRefreshed = try await provider.performOAuthRefresh(r32RetainOrig, refreshToken: "rt-r32-old")
        Round24URLStub.uninstall()
        let r32TieAccess = try jwt([
            "jti": "r32-tie",
            "iat": now + 300,
            "exp": now + 172_800,
            "https://api.openai.com/auth": ["chatgpt_account_id": "ws-legacy"],
            "https://api.openai.com/profile": ["email": "tie@example.com"]
        ])
        let r32TieDonorURL = tempDir.appendingPathComponent("r32-tie-donor.json")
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
            managedNativeData: r31LowerManagedData,
            expectedIdentity: CodexAccountIdentity(accountId: "ws-legacy", userId: "user-native"),
            candidatePaths: [r32TieDonorURL.path]
        )
        let r32TieHealJSON = r32TieHeal.healedManagedData.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] } ?? [:]
        check(
            r32RetainedRefreshed.rawUserId == "User-Native"
                && r32RetainedRefreshed.jwtUserId == "user-native",
            "claimless OAuth with retained legacy-subject id_token succeeds and preserves rawUserId"
        )
        check(
            r32TieHeal.adoptedLiveCandidate
                && r32TieHealJSON["chatgpt_user_id"] as? String == "User-Native",
            "equal-iat nested explicit user casing wins over older flat explicit user casing"
        )

        // Round 18 P2 #2: Renderer rejects internally inconsistent secondary workspace; preserves valid switched secondary
        let userAWs1 = try jwt(["iat": now - 100, "exp": now + 86_400, "https://api.openai.com/auth": ["chatgpt_user_id": "user-a", "chatgpt_account_id": "ws-1"]])
        let inconsistentSecondaryWs: [String: Any] = [
            "auth_mode": "chatgpt", "access_token": userAOnly,
            "tokens": ["account_id": "ws-2", "access_token": userAWs1]
        ]
        let validSwitchedSecondary: [String: Any] = [
            "auth_mode": "chatgpt", "access_token": userOnlyNewerFlat,
            "tokens": ["account_id": "biz-ws", "access_token": bizAccess, "id_token": plusId]
        ]
        check(
            CodexAccountIdentity(authJSON: inconsistentSecondaryWs).accountId == nil
                && CodexAccountIdentity.rendererPrincipal(fromAuthJSON: inconsistentSecondaryWs) == nil
                && CodexAccountIdentity.rendererOwnerHash(fromAuthJSON: inconsistentSecondaryWs) == nil
                && CodexAccountIdentity(authJSON: validSwitchedSecondary).accountId == "biz-ws",
            "renderer rejects inconsistent secondary workspace while preserving valid switched secondary"
        )

        // Round 17 P3 #1: Equal-iat nil/nil reversed donor conflict exercises reversal guard independently
        let eqIatNilRefreshReversed: [String: Any] = [
            "auth_mode": "chatgpt", "flat_last_refresh": "2020-01-01T00:00:00Z",
            "account_id": "biz-ws", "access_token": eqIatFlatWithEmail,
            "tokens": [
                "account_id": "biz-ws", "access_token": eqIatNestedNoEmail,
                "id_token": emailBIdNoUser,
                "last_refresh": SharedFormatters.iso8601String(from: Date())
            ]
        ]
        let eqIatNilRefreshRec = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: try JSONSerialization.data(withJSONObject: eqIatNilRefreshReversed),
            expectedIdentity: CodexAccountIdentity(accountId: "biz-ws", userId: "user-dual"),
            candidatePaths: []
        )
        check(
            CodexCredentialPolicy.resolveEffectiveAuthSelection(from: eqIatNilRefreshReversed)?.refreshToken == nil
                && !eqIatNilRefreshRec.isValidBaseline,
            "equal-iat nil/nil reversed donor conflict fails closed via reversal guard"
        )

        // Round 2 P2 #3: Dual-layout persistRefreshedCredentials & flushLiveAuthToManagedCopies sync oauth_provenance
        let dualProvURL = tempDir.appendingPathComponent("dual-prov.json")
        let dualProvJSON: [String: Any] = [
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
        try JSONSerialization.data(withJSONObject: dualProvJSON).write(to: dualProvURL)
        let dualOrig = try provider.loadCredentials(from: dualProvURL.path)
        let dualNew = CodexProvider.Credentials(
            authFile: dualProvURL.path, accessToken: bizRefreshed, refreshToken: "rt-new", idToken: nil,
            accountId: "biz-ws", accountEmail: nil, jwtPlanType: "team", jwtUserId: "user-dual",
            needsRefresh: false, isApiKeyMode: false, oauthIssuer: "https://auth.openai.com", oauthClientId: "app_new_nested"
        )
        check(provider.persistRefreshedCredentials(dualNew, replacing: dualOrig, to: dualProvURL.path) != nil, "dual-layout persistRefreshedCredentials succeeds")
        let persistedDual = try JSONSerialization.jsonObject(with: Data(contentsOf: dualProvURL)) as! [String: Any]
        check((persistedDual["oauth_provenance"] as? [String: Any])?["client_id"] as? String == "app_new_nested", "dual-layout root oauth_provenance synced")
        check(((persistedDual["tokens"] as? [String: Any])?["oauth_provenance"] as? [String: Any])?["client_id"] as? String == "app_new_nested", "dual-layout nested oauth_provenance synced")
        let copyProvURL = tempDir.appendingPathComponent("copy-prov.json")
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "last_refresh": "2020-01-01T00:00:00Z",
            "oauth_provenance": ["issuer": "https://auth.openai.com", "client_id": "app_stale_copy"],
            "tokens": ["account_id": "biz-ws", "access_token": bizAccess, "refresh_token": "rt-copy-old"]
        ]).write(to: copyProvURL)
        let flushedProv = CodexCredentialPolicy.flushLiveAuthToManagedCopies(
            candidatePaths: [dualProvURL.path],
            excludingIdentity: CodexAccountIdentity(accountId: "other", userId: "other"),
            loadCredentials: { [AccountCredential(providerId: "codex", authMethod: .authFile, credential: copyProvURL.path, metadata: ["accountId": "biz-ws", "workspaceUserId": "user-dual"])] },
            homeDirectory: tempDir.path
        )
        check(flushedProv == 1, "flushLiveAuthToManagedCopies updated copy")
        let healedCopy = try JSONSerialization.jsonObject(with: Data(contentsOf: copyProvURL)) as! [String: Any]
        check(healedCopy["oauth_provenance"] == nil && ((healedCopy["tokens"] as? [String: Any])?["oauth_provenance"] as? [String: Any])?["client_id"] as? String == "app_new_nested", "healed copy preserves nested provenance and removes stale root provenance")

        // #2: Explicit account only in tokens.chatgpt_account_id still resolves full native identity
        let chatgptAcctAliasJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "tokens": [
                "chatgpt_account_id": "biz-ws",
                "access_token": bizAccess,
                "id_token": plusId
            ]
        ]
        let aliasId = CodexAccountIdentity(authJSON: chatgptAcctAliasJSON)
        check(aliasId.accountId == "biz-ws" && aliasId.userId == "user-dual", "tokens.chatgpt_account_id resolves full identity")

        // #6: Unbound ID token with FedRAMP=true must NOT leak FedRAMP to access_token with FedRAMP=false
        let accessNonFed = try jwt(["iat": now, "exp": now + 3600, "https://api.openai.com/auth": ["chatgpt_account_id": "ws-x", "chatgpt_user_id": "u-x", "chatgpt_account_is_fedramp": false]])
        let idUnboundFed = try jwt(["email": "x@example.invalid", "https://api.openai.com/auth": ["chatgpt_user_id": "u-x", "chatgpt_account_is_fedramp": true]])
        let fedURL = tempDir.appendingPathComponent("fed-leak.json")
        try JSONSerialization.data(withJSONObject: ["auth_mode": "chatgpt", "last_refresh": SharedFormatters.iso8601String(from: Date()), "tokens": ["account_id": "ws-x", "access_token": accessNonFed, "id_token": idUnboundFed]]).write(to: fedURL)
        let fedCreds = try provider.loadCredentials(from: fedURL.path)
        check(!fedCreds.isFedrampAccount, "unbound id_token cannot leak FedRAMP flag")

        // #14: Switched access_token without plan claim must NOT inherit previous workspace's id_token plan
        let bizNoPlan = try jwt(["iat": now, "exp": now + 3600, "https://api.openai.com/auth": ["chatgpt_account_id": "biz-ws", "chatgpt_user_id": "user-dual"]])
        let noPlanJSON: [String: Any] = ["auth_mode": "chatgpt", "tokens": ["account_id": "biz-ws", "access_token": bizNoPlan, "id_token": plusId]]
        check(CodexAccountIdentity.isWorkspaceSwitchedAuthJSON(noPlanJSON), "isWorkspaceSwitchedAuthJSON detects switched pair without plan")
        check(CodexAccountIdentity.effectiveJWTPlanType(fromAuthJSON: noPlanJSON) == nil, "switched token without plan does not inherit old id_token plan")

        // #11: Ordinary limit_reached:true without allowed:false escalates status to critical
        let limUsage = provider.parseResponse(["plan_type": "plus", "rate_limit": ["limit_reached": true, "primary_window": ["used_percent": 10, "limit_window_seconds": 18000]]], accountId: "a", source: SourceInfo(mode: "oauth", type: "codex-auth-json"), fallbackEmail: "u@e.invalid")
        let limNorm = UsageNormalizer.normalize(provider: provider, usage: limUsage)
        check(limNorm.status == "critical" && limNorm.metrics.first { $0.label == "Limit State" }?.value == "Rate limit reached", "limit_reached escalates status to critical")

        // #9 & #10 & #12: Flat Argon auxiliary bucket, malformed fraction/bool skipped, empty primary triggers fallback
        let flatBad = agyTestFlatSummary()
        check(flatBad.map(\.label) == ["Gemini · Daily", "Gemini · Weekly"] && flatBad.last?.isAuxiliary == true, "flat Argon auxiliary & strict bool/fraction parsing")
        let agyFlatCredFile = tempDir.appendingPathComponent("agy-flat.json")
        try Data(#"{"email":"agy@example.invalid","auth_mode":"local_loopback_only","local_only":true}"#.utf8).write(to: agyFlatCredFile)
        let agyFlatCred = AccountCredential(providerId: "antigravity", authMethod: .authFile, credential: agyFlatCredFile.path)
        let flatZeroReader = AntigravityLocalQuotaReader(
            listProcesses: { [.init(pid: 10, csrfToken: "tok-z")] },
            listPorts: { _ in [60433] },
            callRPC: { _, method, _, _ in
                if method.hasSuffix("GetUserStatus") {
                    return ["userStatus": ["email": "agy@example.invalid", "userTier": ["id": "pro", "name": "Pro"]]]
                }
                if method.hasSuffix("RetrieveUserQuotaSummary") {
                    return [
                        "buckets": [
                            ["bucketId": "gemini-custom", "refreshWindowLabel": "Daily", "remainingFraction": 0.6, "resetTime": "2026-12-26T10:00:00Z"],
                            ["bucketId": "gemini-argon-wtu-weekly", "refreshWindowLabel": "Weekly", "remainingFraction": 0.0, "resetTime": "2026-12-26T10:00:00Z"]
                        ],
                        "bankedResets": [
                            ["resetId": "r-zero", "displayLabel": "Zero", "claimable": true, "remainingCount": 0, "bucketIds": ["gemini-custom"]]
                        ]
                    ]
                }
                return nil
            }
        )
        let flatZeroProvider = AntigravityProvider(homeDirectory: tempDir.path, localQuotaReader: flatZeroReader)
        let flatNormUsage = try await flatZeroProvider.fetchUsage(with: agyFlatCred)
        let flatNorm = UsageNormalizer.normalize(provider: flatZeroProvider, usage: flatNormUsage)
        check(flatNorm.status == "healthy" && abs((flatNorm.remainingPercent ?? -1) - 60) < 0.001, "exhausted flat Argon does not lower headline/status")
        check(flatNorm.metrics.first { $0.label == "Banked Resets" }?.value == "1 claimable · 1 total", "bankedResets claimable=true,remaining=0 -> 1 claimable · 1 total")
        let nonClaimReader = AntigravityLocalQuotaReader(
            listProcesses: { [.init(pid: 10, csrfToken: "tok-nc")] },
            listPorts: { _ in [60433] },
            callRPC: { _, method, _, _ in
                if method.hasSuffix("GetUserStatus") {
                    return ["userStatus": ["email": "agy@example.invalid", "userTier": ["id": "pro", "name": "Pro"]]]
                }
                if method.hasSuffix("RetrieveUserQuotaSummary") {
                    return [
                        "buckets": [["bucketId": "gemini-custom", "refreshWindowLabel": "Daily", "remainingFraction": 0.6, "resetTime": "2026-12-26T10:00:00Z"]],
                        "bankedResets": [["resetId": "r-nc", "displayLabel": "Locked", "claimable": false, "remainingCount": 2, "bucketIds": ["gemini-custom"]]]
                    ]
                }
                return nil
            }
        )
        let nonClaimProvider = AntigravityProvider(homeDirectory: tempDir.path, localQuotaReader: nonClaimReader)
        let nonClaimUsage = try await nonClaimProvider.fetchUsage(with: agyFlatCred)
        let nonClaimNorm = UsageNormalizer.normalize(provider: nonClaimProvider, usage: nonClaimUsage)
        check(nonClaimNorm.metrics.first { $0.label == "Banked Resets" }?.value == "0 claimable · 2 total", "non-claimable bankedResets -> 0 claimable · 2 total")
        let hugeReader = AntigravityLocalQuotaReader(
            listProcesses: { [.init(pid: 11, csrfToken: "tok-h")] },
            listPorts: { _ in [60433] },
            callRPC: { _, method, _, _ in
                if method.hasSuffix("GetUserStatus") {
                    return ["userStatus": ["email": "agy@example.invalid", "userTier": ["id": "pro", "name": "Pro"]]]
                }
                if method.hasSuffix("RetrieveUserQuotaSummary") {
                    return [
                        "buckets": [["bucketId": "gemini-custom", "refreshWindowLabel": "Daily", "remainingFraction": 0.6, "resetTime": "2026-12-26T10:00:00Z"]],
                        "bankedResets": [
                            ["resetId": "r1", "displayLabel": "A", "claimable": true, "remainingCount": Int.max, "bucketIds": []],
                            ["resetId": "r2", "displayLabel": "B", "claimable": true, "remainingCount": Int.max, "bucketIds": []]
                        ]
                    ]
                }
                return nil
            }
        )
        let hugeUsage = try await AntigravityProvider(homeDirectory: tempDir.path, localQuotaReader: hugeReader).fetchUsage(with: agyFlatCred)
        check(hugeUsage.extra["bankedResetsRemainingCount"]?.value as? Int == 1_000_000 && hugeUsage.extra["bankedResetsClaimableCount"]?.value as? Int == 1_000_000, "bankedResets saturates without overflow")
        executed += 1

        // 5. Real ~/.codex/auth.json read-only smoke check (opt-in via RUN_REAL_CODEX_AUTH_SMOKE=1)
        let realAuthPath = NSString(string: "~/.codex/auth.json").expandingTildeInPath
        if ProcessInfo.processInfo.environment["RUN_REAL_CODEX_AUTH_SMOKE"] == "1",
           let realData = FileManager.default.contents(atPath: realAuthPath),
           let realJSON = (try? JSONSerialization.jsonObject(with: realData)) as? [String: Any],
           let realSelection = CodexCredentialPolicy.resolveEffectiveAuthSelection(from: realJSON),
           !realSelection.isApiKeyMode {
            let realId = CodexAccountIdentity(authJSON: realJSON)
            let realCreds = try provider.loadCredentials(from: realAuthPath)
            check(realId.accountId != nil && realId.userId != nil, "real ~/.codex/auth.json resolves full native identity")
            check(!realCreds.hasInternalIdentityConflict, "real ~/.codex/auth.json has no false internal identity conflict")
            check(CodexQuotaPollingPolicy.verifiedNativeIdentity(atPath: realAuthPath)?.nativeKey == realId.nativeKey, "real ~/.codex/auth.json passes activeNativeIdentity check")
            print("INFO: real ~/.codex/auth.json verified ok (plan=\(CodexAccountIdentity.effectiveJWTPlanType(fromAuthJSON: realJSON) ?? "nil"), conflict=\(realCreds.hasInternalIdentityConflict))")
            executed += 1
        } else {
            print("INFO: real ~/.codex/auth.json skipped (opt-in RUN_REAL_CODEX_AUTH_SMOKE=1, absent, refresh-only, or API key mode)")
            skipped += 1
        }

        // 6. Antigravity 2.43.1 new fields + GetUserQuotaSummary fallback + flat buckets
        let agyCredFile = tempDir.appendingPathComponent("agy.json")
        try Data(#"{"email":"agy@example.invalid","auth_mode":"local_loopback_only","local_only":true}"#.utf8).write(to: agyCredFile)
        let agyCred = AccountCredential(providerId: "antigravity", authMethod: .authFile, credential: agyCredFile.path)
        final class CallLog: @unchecked Sendable {
            private let lock = NSLock()
            private var values: [String] = []
            func append(_ v: String) { lock.lock(); values.append(v); lock.unlock() }
            var all: [String] { lock.lock(); defer { lock.unlock() }; return values }
        }
        let rpcCalls = CallLog()
        let reader = AntigravityLocalQuotaReader(
            listProcesses: { [.init(pid: 1, csrfToken: "tok")] },
            listPorts: { _ in [60433] },
            callRPC: { _, method, _, _ in
                rpcCalls.append(method)
                if method.hasSuffix("GetUserStatus") {
                    return ["userStatus": ["email": "agy@example.invalid", "userTier": ["id": "pro", "name": "Pro"]]]
                }
                if method.hasSuffix("RetrieveUserQuotaSummary") {
                    return [:]
                }
                if method.hasSuffix("GetUserQuotaSummary") {
                    return [
                        "summary": [
                            "fromBusinessAiCode": true,
                            "overageInfo": ["enabled": true, "prepaidBalanceState": "AVAILABLE"],
                            "response": [
                                "buckets": [
                                    ["bucketId": "gemini-daily", "refreshWindowLabel": "Daily", "remainingFraction": 0.4, "resetTime": "2026-12-26T10:00:00Z"],
                                    ["bucketId": "3p-off", "remainingFraction": 1.0, "disabled": true]
                                ],
                                "bankedResets": [
                                    ["resetId": "r1", "displayLabel": "Reset Pass", "claimable": true, "remainingCount": 2, "bucketIds": ["gemini-daily"]]
                                ],
                                "modelAvailabilities": [
                                    "gemini-4": ["state": "MODEL_AVAILABILITY_STATE_OPERATIONAL"],
                                    "claude-opus": ["state": "MODEL_AVAILABILITY_STATE_HIGH_LOAD", "explanation": "Busy"]
                                ]
                            ]
                        ]
                    ]
                }
                return nil
            }
        )
        let agyProvider = AntigravityProvider(homeDirectory: tempDir.path, localQuotaReader: reader)
        let agyUsage = try await agyProvider.fetchUsage(with: agyCred)
        check(rpcCalls.all.contains { $0.hasSuffix("RetrieveUserQuotaSummary") } && rpcCalls.all.contains { $0.hasSuffix("GetUserQuotaSummary") }, "falls back to GetUserQuotaSummary")
        let agySummary = UsageNormalizer.normalize(provider: agyProvider, usage: agyUsage)
        check(agySummary.windows.map(\.label) == ["Gemini · Daily"], "flat buckets parsed & disabled bucket skipped")
        check(agySummary.metrics.first { $0.label == "Track" }?.value == "Business AI Code", "Track metric")
        check(agySummary.metrics.first { $0.label == "AI Credit Overages" }?.value == "Enabled · Available", "AI Credit Overages metric")
        check(agySummary.metrics.first { $0.label == "Banked Resets" }?.value == "2 claimable · 2 total", "Banked Resets metric")
        check(agySummary.metrics.first { $0.label == "Model Status" }?.value == "claude-opus · high load", "Model Status metric")
        executed += 1

        // 7. Antigravity fallback identity revalidation: primary conflict skips fallback; A->B switch fails closed
        let primaryConflictCalls = CallLog()
        let conflictReader = AntigravityLocalQuotaReader(
            listProcesses: { [.init(pid: 2, csrfToken: "tok-c")] },
            listPorts: { _ in [60434] },
            callRPC: { _, method, _, _ in
                primaryConflictCalls.append(method)
                if method.hasSuffix("GetUserStatus") {
                    return ["userStatus": ["email": "agy@example.invalid", "userTier": ["id": "pro", "name": "Pro"]]]
                }
                if method.hasSuffix("RetrieveUserQuotaSummary") {
                    return ["email": "other@example.invalid"]
                }
                return nil
            }
        )
        let primaryConflictRes = await conflictReader.fetchMatchingQuotaResult(expectedEmail: "agy@example.invalid")
        if case .identityConflict = primaryConflictRes {} else {
            check(false, "primary identity conflict must return .identityConflict")
        }
        check(!primaryConflictCalls.all.contains { $0.hasSuffix("GetUserQuotaSummary") }, "primary conflict must not call fallback")

        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func next() -> Int { lock.lock(); defer { lock.unlock() }; value += 1; return value }
        }
        let statusSeq = Counter()
        let switchReader = AntigravityLocalQuotaReader(
            listProcesses: { [.init(pid: 3, csrfToken: "tok-s")] },
            listPorts: { _ in [60435] },
            callRPC: { _, method, _, _ in
                if method.hasSuffix("GetUserStatus") {
                    let email = statusSeq.next() == 1 ? "agy@example.invalid" : "evil@example.invalid"
                    return ["userStatus": ["email": email, "userTier": ["id": "pro", "name": "Pro"]]]
                }
                if method.hasSuffix("RetrieveUserQuotaSummary") { return nil }
                if method.hasSuffix("GetUserQuotaSummary") {
                    return ["summary": ["buckets": [["bucketId": "gemini-daily", "refreshWindowLabel": "Daily", "remainingFraction": 0.5, "resetTime": "2026-12-26T10:00:00Z"]]]]
                }
                return nil
            }
        )
        let switchRes = await switchReader.fetchMatchingQuotaResult(expectedEmail: "agy@example.invalid")
        if case .identityConflict = switchRes {} else {
            check(false, "A->B switch during fallback must return .identityConflict")
        }

        // Round 22 P2 #3: Conflicting projectId across RPC attempts returns .identityConflict
        let projSeqReader = AntigravityLocalQuotaReader(
            listProcesses: { [.init(pid: 99, csrfToken: "tok-proj-seq")] },
            listPorts: { _ in [60438] },
            callRPC: { _, method, _, _ in
                if method.hasSuffix("GetUserStatus") {
                    return ["userStatus": ["email": "agy@example.invalid", "userTier": ["id": "pro", "name": "Pro"]]]
                }
                if method.hasSuffix("RetrieveUserQuotaSummary") {
                    return ["projectId": "proj-a"]
                }
                if method.hasSuffix("GetUserQuotaSummary") {
                    return ["email": "agy@example.invalid", "summary": ["projectId": "proj-b", "buckets": [["bucketId": "gemini-daily", "refreshWindowLabel": "Daily", "remainingFraction": 0.5, "resetTime": "2026-12-26T10:00:00Z"]]]]
                }
                return nil
            }
        )
        let projSeqRes = await projSeqReader.fetchMatchingQuotaResult(expectedEmail: "agy@example.invalid")
        if case .identityConflict = projSeqRes {} else {
            check(false, "conflicting projectId across RPC attempts must return .identityConflict")
        }

        // Round 23 P2 #3: Unusable prior RPC projectId must not satisfy strict project attribution
        let projUnusableReader = AntigravityLocalQuotaReader(
            listProcesses: { [.init(pid: 99, csrfToken: "tok-proj-unusable")] },
            listPorts: { _ in [60438] },
            callRPC: { _, method, _, _ in
                if method.hasSuffix("GetUserStatus") {
                    return ["userStatus": ["email": "agy@example.invalid", "userTier": ["id": "pro", "name": "Pro"]]]
                }
                if method.hasSuffix("RetrieveUserQuotaSummary") {
                    return ["projectId": "proj-a"]
                }
                if method.hasSuffix("GetUserQuotaSummary") {
                    return ["email": "agy@example.invalid", "summary": ["buckets": [["bucketId": "gemini-daily", "refreshWindowLabel": "Daily", "remainingFraction": 0.5, "resetTime": "2026-12-26T10:00:00Z"]]]]
                }
                return nil
            }
        )
        let projUnusableRes = await projUnusableReader.fetchMatchingQuotaResult(
            expectedEmail: "agy@example.invalid",
            expectedProjectId: "proj-a",
            requireProjectMatch: true
        )
        if case .identityConflict = projUnusableRes {} else {
            check(false, "unusable prior RPC projectId must not satisfy strict project match")
        }

        // Round 18 P2 #4: Integral Antigravity percentages (0, 60, 100) survive ProviderUsage JSON round-trip
        var rtUsage = ProviderUsage(provider: "antigravity", label: "Antigravity", accountId: "agy@example.invalid")
        rtUsage.accountEmail = "agy@example.invalid"
        rtUsage.accountPlan = "Pro"
        rtUsage.extra["quotaSource"] = AnyCodable("groups")
        rtUsage.extra["trackedModels"] = AnyCodable([
            AnyCodable(["id": AnyCodable("gemini-daily"), "label": AnyCodable("Gemini · Daily"), "remainingPercent": AnyCodable(0.0), "resetAt": AnyCodable("2026-12-26T10:00:00Z"), "isAuxiliary": AnyCodable(false)]),
            AnyCodable(["id": AnyCodable("claude-daily"), "label": AnyCodable("Claude · Daily"), "remainingPercent": AnyCodable(100.0), "resetAt": AnyCodable("2026-12-26T10:00:00Z"), "isAuxiliary": AnyCodable(false)]),
            AnyCodable(["id": AnyCodable("gemini-argon-wtu-weekly"), "label": AnyCodable("Argon · Weekly"), "remainingPercent": AnyCodable(60.0), "resetAt": AnyCodable("2026-12-26T10:00:00Z"), "isAuxiliary": AnyCodable(true)])
        ])
        let rtDecoded = try JSONDecoder().decode(ProviderUsage.self, from: JSONEncoder().encode(rtUsage))
        let rtSummary = UsageNormalizer.normalize(provider: agyProvider, usage: rtDecoded)
        check(
            rtSummary.windows.map(\.label) == ["Gemini · Daily", "Claude · Daily", "Argon · Weekly"]
                && rtSummary.remainingPercent == 0
                && rtSummary.status == "critical",
            "integral Antigravity percentages survive Codable round-trip without dropping windows"
        )
        executed += 1
        check(executed >= 6, "at least 6 checks executed")

        print("PASS: CodexAgyQuotaUpgradeRegression (\(executed) executed, \(skipped) skipped)")
    }

    private static func agyTestFlatSummary() -> [AntigravityProvider.ModelQuota] {
        let json: [String: Any] = [
            "buckets": [
                ["bucketId": "gemini-custom", "refreshWindowLabel": "Daily", "remainingFraction": 0.6, "resetTime": "2026-12-26T10:00:00Z"],
                ["bucketId": "gemini-argon-wtu-weekly", "refreshWindowLabel": "Weekly", "remainingFraction": 0.0, "resetTime": "2026-12-26T10:00:00Z"],
                ["bucketId": "3p-disabled-int", "remainingFraction": 1, "disabled": 1],
                ["bucketId": "3p-bad-bool", "remainingFraction": true, "resetTime": "2026-12-26T10:00:00Z"],
                ["bucketId": "3p-bad-str", "remainingFraction": "bad", "resetTime": "2026-12-26T10:00:00Z"]
            ]
        ]
        return AntigravityProvider.parseQuotaSummaryPayload(json) ?? []
    }
}
