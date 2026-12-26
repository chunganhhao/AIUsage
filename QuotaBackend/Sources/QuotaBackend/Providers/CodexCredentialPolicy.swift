import CryptoKit
import Darwin
import Foundation
import os.log
import SQLite3

/// 一个用户在一个工作区中的订阅身份。名称、套餐和导入路径都不是原生身份。
public struct CodexAccountIdentity: Equatable, Sendable {
    public let accountId: String?
    public let userId: String?
    public let email: String?

    public init(accountId: String?, userId: String?, email: String? = nil) {
        self.accountId = Self.normalized(accountId)
        self.userId = Self.normalized(userId)
        let email = Self.normalized(email)
        self.email = email?.contains("@") == true ? email : nil
    }

    public init(credential: AccountCredential) {
        self.init(
            accountId: credential.metadata["accountId"],
            userId: Self.normalized(credential.metadata["workspaceUserId"]) ?? credential.metadata["userId"],
            email: Self.normalized(credential.metadata["accountEmail"])
                ?? Self.normalized(credential.metadata["accountHandle"]) ?? credential.accountLabel
        )
    }

    private struct ResolvedAuthLayout {
        let preferFlat: Bool
        let rawIdToken: String?
        let activeAccessToken: String?
        let isWorkspaceSwitched: Bool
        let internalConflict: Bool
        let allowRootFallback: Bool
        let accountCandidates: [Any?]
        let explicitUserCandidates: [Any?]
    }

    private static func resolveAuthLayout(from json: [String: Any]) -> ResolvedAuthLayout {
        if CodexCredentialPolicy.nonEmptyString(json["OPENAI_API_KEY"]) != nil {
            return ResolvedAuthLayout(
                preferFlat: true,
                rawIdToken: nil,
                activeAccessToken: nil,
                isWorkspaceSwitched: false,
                internalConflict: true,
                allowRootFallback: false,
                accountCandidates: [],
                explicitUserCandidates: []
            )
        }
        let tokens = json["tokens"] as? [String: Any] ?? [:]
        let flatFields = CodexCredentialPolicy.tokenFields(json)
        let nestedFields = CodexCredentialPolicy.tokenFields(tokens)
        let flatAccess = flatFields.access
        let nestedAccess = nestedFields.access
        let flatId = flatFields.id
        let nestedId = nestedFields.id
        let flatRefresh = flatFields.refresh

        let hasFlatTokens = flatAccess != nil || flatId != nil
        let hasFlatAny = hasFlatTokens || flatRefresh != nil
        let hasNestedTokens = nestedAccess != nil || nestedId != nil
        let hasNestedAny = hasNestedTokens || nestedFields.refresh != nil
        let preferFlat: Bool
        if hasFlatTokens && hasNestedTokens {
            preferFlat = Self.tokenIssuedAt(flatAccess) >= Self.tokenIssuedAt(nestedAccess)
        } else if hasFlatTokens || hasNestedTokens {
            preferFlat = hasFlatTokens
        } else {
            preferFlat = hasFlatAny && !hasNestedAny
        }

        let rawIdToken = preferFlat ? (flatId ?? (hasFlatTokens ? nil : nestedId)) : (nestedId ?? (hasNestedTokens ? nil : flatId))
        let activeAccessToken = preferFlat ? (flatAccess ?? (hasFlatTokens ? nil : nestedAccess)) : (nestedAccess ?? (hasNestedTokens ? nil : flatAccess))
        let nestedAccountCandidates: [Any?] = [tokens["account_id"], tokens["accountId"], tokens["chatgpt_account_id"]]
        let flatAccountCandidates: [Any?] = [json["account_id"], json["accountId"], json["chatgpt_account_id"]]
        let selectedContainerAccountCandidates: [Any?] = preferFlat ? flatAccountCandidates : nestedAccountCandidates
        let rootAccountCandidates: [Any?] = preferFlat ? nestedAccountCandidates : flatAccountCandidates
        let selectedExplicitAccountId = selectedContainerAccountCandidates.lazy.compactMap { $0 as? String }.first {
            !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let fallbackExplicitAccountId = rootAccountCandidates.lazy.compactMap { $0 as? String }.first {
            !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let rootExplicitIdentity = Self(
            accountId: fallbackExplicitAccountId,
            userId: CodexCredentialPolicy.nonEmptyString(json["chatgpt_user_id"]) ?? CodexCredentialPolicy.nonEmptyString(json["user_id"]),
            email: CodexCredentialPolicy.nonEmptyString(json["email"])
        )
        let (accessIdentity, idTokenIdentity) = Self.tokenPairIdentities(activeAccessToken, rawIdToken)
        let accessNativeIdentity = Self.tokenIdentity(activeAccessToken, includeSubjectFallback: false)
        let idNativeIdentity = Self.tokenIdentity(rawIdToken, includeSubjectFallback: false)
        let switchedTokenPairNativeIdentity = Self(
            accountId: accessNativeIdentity.accountId,
            userId: accessNativeIdentity.userId ?? idNativeIdentity.userId,
            email: accessNativeIdentity.email ?? idNativeIdentity.email
        )
        let selectedContainerDict = preferFlat ? json : tokens
        let selectedContainerExplicitIdentity = Self(
            accountId: selectedExplicitAccountId,
            userId: CodexCredentialPolicy.nonEmptyString(selectedContainerDict["chatgpt_user_id"])
                ?? CodexCredentialPolicy.nonEmptyString(selectedContainerDict["user_id"]),
            email: CodexCredentialPolicy.nonEmptyString(selectedContainerDict["email"])
        )
        let selectedContainerConflictsAccess = selectedContainerExplicitIdentity.conflicts(with: switchedTokenPairNativeIdentity)
        let switchExplicitAccountId = selectedContainerConflictsAccess
            ? nil
            : (selectedExplicitAccountId
                ?? (!preferFlat && !hasFlatAny && !rootExplicitIdentity.conflicts(with: switchedTokenPairNativeIdentity)
                    ? fallbackExplicitAccountId
                    : nil))
        let isWorkspaceSwitched = Self.isWorkspaceSwitchedTokenPair(
            accessToken: activeAccessToken,
            idToken: rawIdToken,
            explicitAccountId: switchExplicitAccountId
        )
        let selectedTokenPairEffectiveNativeIdentity = Self(
            accountId: accessNativeIdentity.accountId ?? (isWorkspaceSwitched ? nil : idNativeIdentity.accountId),
            userId: accessNativeIdentity.userId ?? idNativeIdentity.userId,
            email: accessNativeIdentity.email ?? idNativeIdentity.email
        )
        let selectedContainerConflictsTokens = selectedContainerConflictsAccess
            || selectedContainerExplicitIdentity.conflicts(with: selectedTokenPairEffectiveNativeIdentity)
        let internalConflict = activeAccessToken != nil && rawIdToken != nil && (
            (accessIdentity.conflicts(with: idTokenIdentity) && !isWorkspaceSwitched)
            || CodexCredentialPolicy.legacySubjectsConflict(lhsAccess: activeAccessToken, lhsId: nil, rhsAccess: rawIdToken, rhsId: nil)
        )
        let claims = [rawIdToken, activeAccessToken].compactMap { Self.jwtPayload($0) }
        let auth = claims.compactMap { $0["https://api.openai.com/auth"] as? [String: Any] }
        let workspaceClaims = isWorkspaceSwitched ? [activeAccessToken].compactMap { Self.jwtPayload($0) } : claims
        let workspaceAuth = workspaceClaims.compactMap { $0["https://api.openai.com/auth"] as? [String: Any] }
        func firstNormalized(_ values: [Any?]) -> String? {
            values.lazy.compactMap { Self.normalized($0 as? String) }.first
        }
        let selectedTokenOwnAccount = firstNormalized(workspaceAuth.map { $0["chatgpt_account_id"] } + workspaceClaims.map { $0["chatgpt_account_id"] })
        let selectedTokenNativeUser = firstNormalized(auth.map { $0["chatgpt_user_id"] } + claims.map { $0["chatgpt_user_id"] }
            + auth.map { $0["user_id"] } + claims.map { $0["user_id"] })
        let selectedTokenSubjectUser = firstNormalized(claims.map { $0["sub"] })
        let selectedTokenOwnUser = selectedTokenNativeUser ?? selectedTokenSubjectUser
        let selectedTokenOwnEmail = firstNormalized(claims.map { $0["email"] }
            + claims.map { ($0["https://api.openai.com/profile"] as? [String: Any])?["email"] })
        let selectedTokenOwnNativeIdentity = Self(
            accountId: selectedTokenOwnAccount,
            userId: selectedTokenNativeUser,
            email: selectedTokenOwnEmail
        )
        let selectedTokenOwnIdentity = Self(
            accountId: selectedTokenOwnAccount,
            userId: selectedTokenOwnUser,
            email: selectedTokenOwnEmail
        )
        let allowSelectedContainerAccounts = !selectedContainerConflictsTokens
        let selectedOwnIdentity = Self(
            accountId: selectedTokenOwnAccount ?? (allowSelectedContainerAccounts ? firstNormalized(selectedContainerAccountCandidates) : nil),
            userId: selectedTokenOwnUser,
            email: selectedTokenOwnEmail
        )
        let flatRootExplicitIdentity = Self(
            accountId: Self.explicitAccountId(in: json),
            userId: CodexCredentialPolicy.nonEmptyString(json["chatgpt_user_id"]) ?? CodexCredentialPolicy.nonEmptyString(json["user_id"]),
            email: CodexCredentialPolicy.nonEmptyString(json["email"])
        )
        let selectedContainerNativeUser = allowSelectedContainerAccounts ? selectedContainerExplicitIdentity.userId : nil
        let selectedContainerEmail = allowSelectedContainerAccounts ? selectedContainerExplicitIdentity.email : nil
        let selectedContainerComparisonIdentity = Self(
            accountId: selectedOwnIdentity.accountId,
            userId: selectedTokenNativeUser ?? selectedContainerNativeUser ?? selectedTokenSubjectUser,
            email: selectedTokenOwnEmail ?? selectedContainerEmail
        )
        let selectedContainerNativeComparisonIdentity = Self(
            accountId: selectedOwnIdentity.accountId,
            userId: selectedTokenNativeUser ?? selectedContainerNativeUser,
            email: selectedTokenOwnEmail ?? selectedContainerEmail
        )
        let selectedContainerHasNativeUserId = (selectedTokenNativeUser ?? selectedContainerNativeUser) != nil
        let rootFallbackEligible = allowSelectedContainerAccounts
            && !flatRootExplicitIdentity.conflicts(with: selectedContainerNativeComparisonIdentity)
            && (preferFlat || !rootExplicitIdentity.conflicts(with: selectedContainerNativeComparisonIdentity))
        let selectedNativeUserId = selectedTokenNativeUser
            ?? selectedContainerNativeUser
            ?? (rootFallbackEligible ? flatRootExplicitIdentity.userId : nil)
        let selectedFallbackUserId = selectedNativeUserId ?? selectedTokenSubjectUser
        let selectedFallbackEmail = selectedTokenOwnEmail
            ?? selectedContainerEmail
            ?? (rootFallbackEligible ? flatRootExplicitIdentity.email : nil)
        let selectedComparisonIdentity = Self(
            accountId: selectedOwnIdentity.accountId,
            userId: selectedFallbackUserId,
            email: selectedFallbackEmail
        )
        let selectedHasNativeUserId = selectedNativeUserId != nil
        func secondaryTokenConflictsSelected(_ token: String?) -> Bool {
            func conflictsWith(_ target: Self, targetHasNativeUser: Bool) -> Bool {
                let nativeOnly = Self.tokenIdentity(token, includeSubjectFallback: false)
                if targetHasNativeUser || nativeOnly.userId != nil {
                    return nativeOnly.conflicts(with: target)
                }
                return Self.tokenIdentity(token, includeSubjectFallback: true).conflicts(with: target)
            }
            return conflictsWith(selectedContainerComparisonIdentity, targetHasNativeUser: selectedContainerHasNativeUserId)
                || conflictsWith(selectedComparisonIdentity, targetHasNativeUser: selectedHasNativeUserId)
                || CodexCredentialPolicy.legacySubjectsConflict(lhsAccess: activeAccessToken, lhsId: rawIdToken, rhsAccess: token, rhsId: nil)
        }
        let nestedExplicitAccountId = Self.explicitAccountId(in: tokens)
        let nestedExplicitIdentity = Self(
            accountId: nestedExplicitAccountId,
            userId: CodexCredentialPolicy.nonEmptyString(tokens["chatgpt_user_id"]) ?? CodexCredentialPolicy.nonEmptyString(tokens["user_id"]),
            email: CodexCredentialPolicy.nonEmptyString(tokens["email"])
        )
        let nestedTokenPair = Self.tokenPairIdentities(nestedAccess, nestedId)
        let nestedIsWorkspaceSwitched = Self.isWorkspaceSwitchedTokenPair(
            accessToken: nestedAccess,
            idToken: nestedId,
            explicitAccountId: nestedExplicitAccountId
        )
        let nestedTokenOwnIdentity = Self(
            accountId: nestedTokenPair.access.accountId ?? (nestedIsWorkspaceSwitched ? nil : nestedTokenPair.id.accountId),
            userId: nestedTokenPair.access.userId ?? nestedTokenPair.id.userId,
            email: nestedTokenPair.access.email ?? nestedTokenPair.id.email
        )
        let nestedAccessNative = Self.tokenIdentity(nestedAccess, includeSubjectFallback: false)
        let nestedIdNative = Self.tokenIdentity(nestedId, includeSubjectFallback: false)
        let nestedTokenOwnNativeIdentity = Self(
            accountId: nestedAccessNative.accountId ?? (nestedIsWorkspaceSwitched ? nil : nestedIdNative.accountId),
            userId: nestedAccessNative.userId ?? nestedIdNative.userId,
            email: nestedAccessNative.email ?? nestedIdNative.email
        )
        let nestedInternalConflict = (nestedAccess != nil && nestedId != nil
            && ((nestedTokenPair.access.conflicts(with: nestedTokenPair.id)
                && !nestedIsWorkspaceSwitched)
                || CodexCredentialPolicy.legacySubjectsConflict(lhsAccess: nestedAccess, lhsId: nil, rhsAccess: nestedId, rhsId: nil)))
            || nestedExplicitIdentity.conflicts(with: nestedTokenOwnNativeIdentity)
        let flatTokenPair = Self.tokenPairIdentities(flatAccess, flatId)
        let flatIsWorkspaceSwitched = Self.isWorkspaceSwitchedTokenPair(
            accessToken: flatAccess,
            idToken: flatId,
            explicitAccountId: Self.explicitAccountId(in: json)
        )
        let flatTokenOwnIdentity = Self(
            accountId: flatTokenPair.access.accountId ?? (flatIsWorkspaceSwitched ? nil : flatTokenPair.id.accountId),
            userId: flatTokenPair.access.userId ?? flatTokenPair.id.userId,
            email: flatTokenPair.access.email ?? flatTokenPair.id.email
        )
        let flatAccessNative = Self.tokenIdentity(flatAccess, includeSubjectFallback: false)
        let flatIdNative = Self.tokenIdentity(flatId, includeSubjectFallback: false)
        let flatTokenOwnNativeIdentity = Self(
            accountId: flatAccessNative.accountId ?? (flatIsWorkspaceSwitched ? nil : flatIdNative.accountId),
            userId: flatAccessNative.userId ?? flatIdNative.userId,
            email: flatAccessNative.email ?? flatIdNative.email
        )
        let flatInternalConflict = (flatAccess != nil && flatId != nil
            && ((flatTokenPair.access.conflicts(with: flatTokenPair.id)
                && !flatIsWorkspaceSwitched)
                || CodexCredentialPolicy.legacySubjectsConflict(lhsAccess: flatAccess, lhsId: nil, rhsAccess: flatId, rhsId: nil)))
            || flatRootExplicitIdentity.conflicts(with: flatTokenOwnNativeIdentity)
        let flatSecondaryConflicts = nestedInternalConflict
            || nestedExplicitIdentity.conflicts(with: selectedContainerComparisonIdentity)
            || nestedExplicitIdentity.conflicts(with: selectedComparisonIdentity)
            || (hasNestedTokens && (
                secondaryTokenConflictsSelected(nestedAccess)
                || secondaryTokenConflictsSelected(nestedId)
            ))
        let nestedSecondaryConflicts = hasFlatTokens && (
            flatInternalConflict
            || secondaryTokenConflictsSelected(flatAccess)
            || secondaryTokenConflictsSelected(flatId)
        )
        let secondaryHasAny = preferFlat ? hasNestedAny : hasFlatAny
        let secondaryHasTokens = preferFlat ? hasNestedTokens : hasFlatTokens
        let secondaryTokenIdentityForMatch = preferFlat ? nestedTokenOwnIdentity : flatTokenOwnIdentity
        let secondaryExplicitIdentityForMatch = preferFlat ? nestedExplicitIdentity : flatRootExplicitIdentity
        let primaryHasTokens = activeAccessToken != nil || rawIdToken != nil
        let primaryMatchIdentity = primaryHasTokens ? selectedTokenOwnIdentity : selectedContainerComparisonIdentity
        func sharesTokenProvenUserOrAccount(_ lhs: Self, _ rhs: Self) -> Bool {
            guard !lhs.conflicts(with: rhs) else { return false }
            if let lUser = lhs.userId, let rUser = rhs.userId, lUser == rUser { return true }
            if let lEmail = lhs.email, let rEmail = rhs.email, lEmail == rEmail { return true }
            if let lAcc = lhs.accountId, let rAcc = rhs.accountId, lAcc == rAcc { return true }
            return false
        }
        let secondaryMatchesPrimary = !secondaryHasAny || (
            secondaryHasTokens
                ? sharesTokenProvenUserOrAccount(secondaryTokenIdentityForMatch, primaryMatchIdentity)
                : secondaryExplicitIdentityForMatch.matches(primaryMatchIdentity)
        )
        let rootMetadataConflicts = preferFlat
            ? flatRootExplicitIdentity.conflicts(with: selectedTokenOwnNativeIdentity)
            : (rootExplicitIdentity.conflicts(with: selectedContainerNativeComparisonIdentity) || nestedSecondaryConflicts)
        let allowRootFallback = !internalConflict
            && !rootMetadataConflicts
            && !selectedContainerConflictsTokens
            && (preferFlat || secondaryMatchesPrimary)
        let allowSecondaryAccountFallback = allowRootFallback
            && secondaryMatchesPrimary
            && !(preferFlat ? flatSecondaryConflicts : nestedSecondaryConflicts)
        let accountCandidates: [Any?] = allowSecondaryAccountFallback
            ? (selectedContainerAccountCandidates + rootAccountCandidates)
            : (allowSelectedContainerAccounts && !(preferFlat && rootMetadataConflicts) ? selectedContainerAccountCandidates : [])
        let allowSelectedContainerNativeUser = !internalConflict
            && !selectedContainerConflictsTokens
            && !rootMetadataConflicts
            && !(preferFlat ? flatSecondaryConflicts : nestedSecondaryConflicts)
        let explicitUserCandidates: [Any?] = {
            var candidates: [Any?] = []
            if allowSelectedContainerNativeUser {
                candidates.append(selectedContainerDict["chatgpt_user_id"])
                candidates.append(selectedContainerDict["user_id"])
            }
            if allowRootFallback && !preferFlat {
                candidates.append(json["chatgpt_user_id"])
                candidates.append(json["user_id"])
            }
            return candidates
        }()
        return ResolvedAuthLayout(
            preferFlat: preferFlat,
            rawIdToken: rawIdToken,
            activeAccessToken: activeAccessToken,
            isWorkspaceSwitched: isWorkspaceSwitched,
            internalConflict: internalConflict,
            allowRootFallback: allowRootFallback,
            accountCandidates: accountCandidates,
            explicitUserCandidates: explicitUserCandidates
        )
    }

    /// 同时支持 Codex 原生 auth.json 和 CPA 扁平文件；先取当前生效 token 组的用户原生 ID，最后才取 sub。
    public init(authJSON json: [String: Any]) {
        let layout = Self.resolveAuthLayout(from: json)
        if layout.internalConflict {
            self.init(accountId: nil, userId: nil, email: nil)
            return
        }
        let activeIdToken = layout.rawIdToken
        let activeAccessToken = layout.activeAccessToken

        let claims = [activeIdToken, activeAccessToken].compactMap { Self.jwtPayload($0) }
        let auth = claims.compactMap { $0["https://api.openai.com/auth"] as? [String: Any] }
        let workspaceClaims = layout.isWorkspaceSwitched ? [activeAccessToken].compactMap { Self.jwtPayload($0) } : claims
        let workspaceAuth = workspaceClaims.compactMap { $0["https://api.openai.com/auth"] as? [String: Any] }
        func first(_ values: [Any?]) -> String? {
            values.lazy.compactMap { Self.normalized($0 as? String) }.first
        }
        let accountId = first(workspaceAuth.map { $0["chatgpt_account_id"] } + workspaceClaims.map { $0["chatgpt_account_id"] } + layout.accountCandidates)
        let userId = first(auth.map { $0["chatgpt_user_id"] } + claims.map { $0["chatgpt_user_id"] }
            + auth.map { $0["user_id"] } + claims.map { $0["user_id"] }
            + layout.explicitUserCandidates + claims.map { $0["sub"] })
        let rootEmailCandidates: [Any?] = layout.allowRootFallback ? [json["email"]] : []
        let email = first(claims.map { $0["email"] }
            + claims.map { ($0["https://api.openai.com/profile"] as? [String: Any])?["email"] }
            + rootEmailCandidates)
        self.init(accountId: accountId, userId: userId, email: email)
    }

    static func explicitAccountId(in container: [String: Any]) -> String? {
        for key in ["account_id", "accountId", "chatgpt_account_id"] {
            if let raw = (container[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !raw.isEmpty {
                return raw
            }
        }
        return nil
    }

    private static func strictIssuedAt(_ token: String?) -> Double? {
        guard let raw = jwtPayload(token)?["iat"] as? NSNumber,
              CFGetTypeID(raw) != CFBooleanGetTypeID() else {
            return nil
        }
        let value = raw.doubleValue
        return (value.isFinite && value > 0) ? value : nil
    }

    /// Upstream Codex `switch-workspace-token` replaces `tokens.account_id` + `tokens.access_token`
    /// while retaining the pre-switch `id_token`. Allow that mismatch ONLY when both tokens carry
    /// the same native ChatGPT user ID (never legacy `sub`), emails do not conflict, the explicit
    /// workspace `account_id` matches the `access_token`, and the retained `id_token` has a strictly
    /// older positive `iat` than `access_token` (never falling back to `exp`).
    static func isWorkspaceSwitchedTokenPair(
        accessToken: String?,
        idToken: String?,
        explicitAccountId: String?
    ) -> Bool {
        guard let explicit = normalized(explicitAccountId),
              let accessToken, let idToken,
              let accessIssuedAt = strictIssuedAt(accessToken),
              let idIssuedAt = strictIssuedAt(idToken),
              accessIssuedAt > idIssuedAt else {
            return false
        }
        let access = tokenIdentity(accessToken, includeSubjectFallback: false)
        let id = tokenIdentity(idToken, includeSubjectFallback: false)
        guard let accessAccount = access.accountId,
              let idAccount = id.accountId,
              accessAccount == explicit,
              idAccount != accessAccount,
              let accessUser = access.userId,
              accessUser == id.userId else {
            return false
        }
        if let accessEmail = access.email, let idEmail = id.email, accessEmail != idEmail {
            return false
        }
        return true
    }

    public static func isWorkspaceSwitchedAuthJSON(_ json: [String: Any]) -> Bool {
        guard let selection = CodexCredentialPolicy.resolveEffectiveAuthSelection(from: json),
              !selection.isApiKeyMode,
              !selection.idConflictsWithAccess else {
            return false
        }
        return selection.isWorkspaceSwitched
    }

    /// Resolves the effective `chatgpt_plan_type` JWT claim for display/discovery.
    /// For workspace-switched auth files, read ONLY from `access_token` so the previous
    /// workspace's `id_token` plan can never leak into the active workspace.
    public static func effectiveJWTPlanType(fromAuthJSON json: [String: Any]) -> String? {
        guard let selection = CodexCredentialPolicy.resolveEffectiveAuthSelection(from: json),
              !selection.isApiKeyMode,
              !selection.idConflictsWithAccess else {
            return nil
        }
        func planClaim(_ token: String?) -> String? {
            guard let payload = jwtPayload(token),
                  let auth = payload["https://api.openai.com/auth"] as? [String: Any],
                  let raw = (auth["chatgpt_plan_type"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty else {
                return nil
            }
            return raw
        }
        if selection.isWorkspaceSwitched {
            return planClaim(selection.accessToken)
        }
        if selection.borrowedIdFromSecondary {
            return planClaim(selection.accessToken) ?? planClaim(selection.idToken)
        }
        return planClaim(selection.idToken) ?? planClaim(selection.accessToken)
    }

    /// Resolves display plan metadata strictly from the selected auth layout without leaking
    /// a conflicting secondary layout's `plan_type`.
    public static func effectiveDisplayPlanType(fromAuthJSON json: [String: Any]) -> String? {
        if let jwtPlan = effectiveJWTPlanType(fromAuthJSON: json) {
            return jwtPlan
        }
        func planIn(_ container: [String: Any]) -> String? {
            CodexCredentialPolicy.nonEmptyString(container["plan_type"])
                ?? CodexCredentialPolicy.nonEmptyString(container["planType"])
        }
        if let selection = CodexCredentialPolicy.resolveEffectiveAuthSelection(from: json) {
            guard !selection.isApiKeyMode,
                  !selection.idConflictsWithAccess,
                  !selection.isWorkspaceSwitched else {
                return nil
            }
            let secondaryHasAny = selection.secondary.access != nil
                || selection.secondary.id != nil
                || selection.secondary.refresh != nil
            if selection.flatIsNewer {
                if selection.rootConflictsWithSelected {
                    return nil
                }
                return planIn(json)
                    ?? (!selection.groupsConflict
                        && !selection.nestedContainerMetadataConflicts
                        && selection.primaryMatchesSecondary
                        ? planIn(selection.nestedDict)
                        : nil)
            } else {
                if selection.nestedContainerMetadataConflicts {
                    return nil
                }
                return planIn(selection.nestedDict)
                    ?? (!selection.groupsConflict
                        && !selection.rootConflictsWithSelected
                        && (!secondaryHasAny || selection.primaryMatchesSecondary)
                        ? planIn(json)
                        : nil)
            }
        }
        let tokens = json["tokens"] as? [String: Any] ?? [:]
        let flatFields = CodexCredentialPolicy.tokenFields(json)
        let nestedFields = CodexCredentialPolicy.tokenFields(tokens)
        let hasFlatAny = flatFields.access != nil || flatFields.id != nil || flatFields.refresh != nil
        let hasNestedAny = nestedFields.access != nil || nestedFields.id != nil || nestedFields.refresh != nil
        let rootExplicit = Self(
            accountId: Self.explicitAccountId(in: json),
            userId: CodexCredentialPolicy.nonEmptyString(json["chatgpt_user_id"]) ?? CodexCredentialPolicy.nonEmptyString(json["user_id"]),
            email: CodexCredentialPolicy.nonEmptyString(json["email"])
        )
        if hasFlatAny && !hasNestedAny {
            let flatIdIdentity = Self.tokenIdentity(flatFields.id, includeSubjectFallback: false)
            return rootExplicit.conflicts(with: flatIdIdentity) ? nil : planIn(json)
        }
        if hasNestedAny && !hasFlatAny {
            let nestedExplicit = Self(
                accountId: Self.explicitAccountId(in: tokens),
                userId: CodexCredentialPolicy.nonEmptyString(tokens["chatgpt_user_id"]) ?? CodexCredentialPolicy.nonEmptyString(tokens["user_id"]),
                email: CodexCredentialPolicy.nonEmptyString(tokens["email"])
            )
            let nestedIdIdentity = Self.tokenIdentity(nestedFields.id, includeSubjectFallback: false)
            if nestedExplicit.conflicts(with: nestedIdIdentity) {
                return nil
            }
            let allowRootFallback = !rootExplicit.conflicts(with: nestedExplicit)
                && !rootExplicit.conflicts(with: nestedIdIdentity)
            return planIn(tokens) ?? (allowRootFallback ? planIn(json) : nil)
        }
        return nil
    }

    static func tokenIdentity(_ token: String?, includeSubjectFallback: Bool = true) -> Self {
        guard let claim = jwtPayload(token) else {
            return Self(accountId: nil, userId: nil, email: nil)
        }
        let auth = claim["https://api.openai.com/auth"] as? [String: Any]
        func first(_ values: [Any?]) -> String? {
            values.lazy.compactMap { Self.normalized($0 as? String) }.first
        }
        let accountId = first([auth?["chatgpt_account_id"], claim["chatgpt_account_id"]])
        let userId = first([auth?["chatgpt_user_id"], claim["chatgpt_user_id"], auth?["user_id"], claim["user_id"],
                            includeSubjectFallback ? claim["sub"] : nil])
        let email = first([claim["email"], (claim["https://api.openai.com/profile"] as? [String: Any])?["email"]])
        return Self(accountId: accountId, userId: userId, email: email)
    }

    /// Native user IDs and legacy subjects are different namespaces. Compare subjects only
    /// when neither token has a native user ID; account and email guards still apply.
    static func tokenPairIdentities(_ accessToken: String?, _ idToken: String?) -> (access: Self, id: Self) {
        let access = tokenIdentity(accessToken, includeSubjectFallback: false)
        let id = tokenIdentity(idToken, includeSubjectFallback: false)
        if access.userId == nil && id.userId == nil {
            return (tokenIdentity(accessToken), tokenIdentity(idToken))
        }
        return (access, id)
    }

    static func tokenIssuedAt(_ token: String?) -> Double {
        let payload = jwtPayload(token)
        return (payload?["iat"] as? Double) ?? (payload?["exp"] as? Double) ?? 0
    }

    public var nativeKey: String? {
        guard let accountId, let userId else { return nil }
        return "codex:account:\(accountId):user:\(userId)"
    }

    /// 旧数据缺少 userId 时，工作区 + 有效邮箱可用于关联；邮箱永远不能单独匹配。
    public var key: String? {
        if let nativeKey { return nativeKey }
        guard let accountId, let email else { return nil }
        return "codex:account:\(accountId):email:\(email)"
    }

    public func conflicts(with other: Self) -> Bool {
        if let accountId, let otherId = other.accountId, accountId != otherId { return true }
        if let userId, let otherUser = other.userId { return userId != otherUser }
        if let email, let otherEmail = other.email, email != otherEmail { return true }
        return false
    }

    public func matches(_ other: Self) -> Bool {
        guard !conflicts(with: other), let accountId, accountId == other.accountId else { return false }
        if let userId, let otherUser = other.userId { return userId == otherUser }
        return email != nil && email == other.email
    }

    /// 不完整身份的路径/UUID 回退也保留已知字段，防止同路径的不同账号碰撞。
    public func key(fallback: String) -> String {
        key ?? "codex:incomplete:account:\(accountId ?? "*"):user:\(userId ?? "*"):email:\(email ?? "*"):\(fallback)"
    }

    /// Extracts the case-preserving `(userId, accountId)` principal pair used by
    /// Codex Desktop (`ChatGPT.app`) `electron-account-renderer-state-v1`.
    public static func rendererPrincipal(fromAuthJSON json: [String: Any]) -> (userId: String, accountId: String)? {
        let layout = Self.resolveAuthLayout(from: json)
        guard !layout.internalConflict else {
            return nil
        }

        let claims = [layout.rawIdToken, layout.activeAccessToken].compactMap { Self.jwtPayload($0) }
        let auth = claims.compactMap { $0["https://api.openai.com/auth"] as? [String: Any] }
        let workspaceClaims = layout.isWorkspaceSwitched ? [layout.activeAccessToken].compactMap { Self.jwtPayload($0) } : claims
        let workspaceAuth = workspaceClaims.compactMap { $0["https://api.openai.com/auth"] as? [String: Any] }
        func first(_ values: [Any?]) -> String? {
            values.lazy.compactMap { Self.trimmedCasePreserving($0 as? String) }.first
        }
        guard let accountId = first(workspaceAuth.map { $0["chatgpt_account_id"] } + workspaceClaims.map { $0["chatgpt_account_id"] } + layout.accountCandidates),
              let userId = first(auth.map { $0["chatgpt_user_id"] } + claims.map { $0["chatgpt_user_id"] }
                  + auth.map { $0["user_id"] } + claims.map { $0["user_id"] }
                  + layout.explicitUserCandidates + claims.map { $0["sub"] }) else {
            return nil
        }
        return (userId: userId, accountId: accountId)
    }

    /// Computes `sha256(JSON.stringify([userId, accountId]))` matching Codex Desktop (`ChatGPT.app`).
    public static func rendererOwnerHash(userId: String?, accountId: String?) -> String? {
        guard let userId = trimmedCasePreserving(userId),
              let accountId = trimmedCasePreserving(accountId),
              let data = try? JSONSerialization.data(withJSONObject: [userId, accountId]) else {
            return nil
        }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public static func rendererOwnerHash(fromAuthJSON json: [String: Any]) -> String? {
        guard let principal = rendererPrincipal(fromAuthJSON: json) else { return nil }
        return rendererOwnerHash(userId: principal.userId, accountId: principal.accountId)
    }

    private static func trimmedCasePreserving(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines)
            .precomposedStringWithCanonicalMapping, !trimmed.isEmpty else { return nil }
        return trimmed
    }

    private static func normalized(_ value: String?) -> String? {
        guard let normalized = value?.trimmingCharacters(in: .whitespacesAndNewlines)
            .precomposedStringWithCanonicalMapping.lowercased(), !normalized.isEmpty else { return nil }
        return normalized
    }

    fileprivate static func jwtPayload(_ token: String?) -> [String: Any]? {
        guard let pieces = token?.split(separator: "."), pieces.count >= 2 else { return nil }
        var payload = String(pieces[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        guard let data = Data(base64Encoded: payload) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }
}

public enum CodexGlobalStateSync {
    private static let rendererStateKey = "electron-account-renderer-state-v1"
    private static let persistedAtomStateKey = "electron-persisted-atom-state"
    private static let unownedTopSnapshotKey = "__top_unowned__"
    private static let legacyJSONFileName = ".codex-global-state.json"
    private static let sqliteFileName = ".codex-global-state.sqlite"
    private static let sqliteMagicHeader = Data("SQLite format 3\0".utf8)

    private enum SQLiteGlobalStateProbe {
        case absent
        case uninitialized
        case active(SessionSQLite)
        case lockedOrUnreadable
    }

    private static func probeSQLiteGlobalState(codexDir: String) -> SQLiteGlobalStateProbe {
        let sqlitePath = (codexDir as NSString).appendingPathComponent(sqliteFileName)
        var entryStat = stat()
        if lstat(sqlitePath, &entryStat) != 0 {
            let err = errno
            return (err == ENOENT || err == ENOTDIR) ? .absent : .lockedOrUnreadable
        }
        var targetStat = entryStat
        if (entryStat.st_mode & S_IFMT) == S_IFLNK {
            if stat(sqlitePath, &targetStat) != 0 {
                return .lockedOrUnreadable
            }
        }
        let targetType = targetStat.st_mode & S_IFMT
        if targetType == S_IFDIR {
            return .absent
        }
        guard targetType == S_IFREG else {
            return .lockedOrUnreadable
        }
        // Never fall back to `immutable=1`: rollback-journal DBs can spill uncommitted pages before commit.
        if let db = SessionSQLite(path: sqlitePath, strictNoImmutable: true) {
            guard db.execute("BEGIN DEFERRED") else {
                return .lockedOrUnreadable
            }
            var userVersion: Int64?
            let versionOK = db.query("PRAGMA user_version") { row in
                userVersion = row.int64("user_version")
            }
            var hasSettings = false
            let schemaOK = versionOK && db.query(
                "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?",
                [.text("settings")]
            ) { _ in
                hasSettings = true
            }
            _ = db.execute("ROLLBACK")
            guard versionOK, schemaOK, let userVersion else {
                return .lockedOrUnreadable
            }
            if userVersion > 0 {
                return hasSettings ? .active(db) : .lockedOrUnreadable
            }
            return userVersion == 0 ? .uninitialized : .lockedOrUnreadable
        }
        if let handle = FileHandle(forReadingAtPath: sqlitePath) {
            defer { try? handle.close() }
            let prefix = handle.readData(ofLength: sqliteMagicHeader.count)
            return prefix == sqliteMagicHeader ? .lockedOrUnreadable : .uninitialized
        }
        return .lockedOrUnreadable
    }

    /// Returns `true` when Codex Desktop `26.1120+` has an initialized `.codex-global-state.sqlite`.
    public static func isSQLiteGlobalStateActive(codexDir: String, fm: FileManager = .default) -> Bool {
        let sqlitePath = (codexDir as NSString).appendingPathComponent(sqliteFileName)
        guard ![codexDir, sqlitePath].contains(where: { CodexCredentialPolicy.isLegacyCPAArchivePath($0) }) else {
            return false
        }
        if case .active = probeSQLiteGlobalState(codexDir: codexDir) {
            return true
        }
        return false
    }

    private static func readSQLiteLocalProjectCount(from db: SessionSQLite) -> Int {
        var rawValue: String?
        let ok = db.query("SELECT value FROM settings WHERE scope = 'global' AND key = 'local-projects' LIMIT 1") { row in
            rawValue = row.string("value")
        }
        guard ok,
              let rawValue,
              let dict = (try? JSONSerialization.jsonObject(with: Data(rawValue.utf8))) as? [String: Any] else {
            return 0
        }
        return dict.count
    }

    private static func appendRoots(fromLocalProjectsObject rawObject: Any?, to roots: inout [String]) {
        guard let projects = rawObject as? [String: Any] else { return }
        for rawProject in projects.values {
            guard let project = rawProject as? [String: Any],
                  let rootPaths = project["rootPaths"] as? [String] else { continue }
            roots.append(contentsOf: rootPaths)
        }
    }

    /// Reads workspace root paths from active `.codex-global-state.sqlite` or falls back to `.codex-global-state.json`
    /// only when SQLite is genuinely absent or uninitialized (returns `[]` on `.lockedOrUnreadable`).
    public static func readWorkspaceRoots(codexDir: String, fm: FileManager = .default) -> [String] {
        let sqlitePath = (codexDir as NSString).appendingPathComponent(sqliteFileName)
        let statePath = (codexDir as NSString).appendingPathComponent(legacyJSONFileName)
        guard ![codexDir, sqlitePath, statePath].contains(where: { CodexCredentialPolicy.isLegacyCPAArchivePath($0) }) else {
            return []
        }
        var roots: [String] = []
        switch probeSQLiteGlobalState(codexDir: codexDir) {
        case .active(let db):
            let sql = """
                SELECT key, value FROM settings
                WHERE scope = 'global'
                  AND (key = 'local-projects'
                       OR key IN ('active-workspace-roots', 'saved-workspace-roots', 'electron-saved-workspace-roots')
                       OR key LIKE 'electron-owner-value:active-workspace-roots:%'
                       OR key LIKE 'electron-owner-value:electron-saved-workspace-roots:%')
                """
            let queryOK = db.query(sql) { row in
                guard let key = row.string("key"),
                      let value = row.string("value"),
                      let parsed = try? JSONSerialization.jsonObject(with: Data(value.utf8)) else { return }
                if key == "local-projects" {
                    appendRoots(fromLocalProjectsObject: parsed, to: &roots)
                } else if let array = parsed as? [String] {
                    roots.append(contentsOf: array)
                }
            }
            return queryOK ? roots : []
        case .lockedOrUnreadable:
            return []
        case .absent, .uninitialized:
            guard let stateData = fm.contents(atPath: statePath),
                  let stateObj = (try? JSONSerialization.jsonObject(with: stateData)) as? [String: Any] else {
                return []
            }
            appendRoots(fromLocalProjectsObject: stateObj["local-projects"], to: &roots)
            for key in ["active-workspace-roots", "saved-workspace-roots", "electron-saved-workspace-roots"] {
                if let list = stateObj[key] as? [String] {
                    roots.append(contentsOf: list)
                }
            }
            return roots
        }
    }

    private static let projectBackingKeys: [String] = [
        "chatGptBacking",
        "chatGptBackingCreation",
        "chatGptBackingRecoveryPending"
    ]

    private static let accountLocalWorkspaceKeys: [String] = [
        "active-workspace-roots",
        "electron-saved-workspace-roots",
        "electron-workspace-root-labels"
    ]

    private static let flatDictionaryKeys: [String] = [
        "project-appearances",
        "sidebar-project-thread-orders",
        "thread-project-assignments",
        "thread-project-membership-host-ids",
        "thread-workspace-root-hints",
        "thread-projectless-output-directories",
        "app-server-projects-migration-by-host",
        "queued-follow-ups"
    ]

    private static let nestedHostDictionaryKeys: [String] = [
        "app-server-project-id-by-legacy-project-id-by-host"
    ]

    private static let nestedHostArrayKeys: [String] = [
        "app-server-migrated-pinned-thread-ids-by-host"
    ]

    private static let orderedArrayKeys: [String] = [
        "project-order",
        "pinned-thread-ids",
        "projectless-thread-ids",
        "pinned-project-ids"
    ]

    public struct SyncOutcome: Equatable, Sendable {
        public let wasTargetPreseeded: Bool
        public let projectCount: Int

        public init(wasTargetPreseeded: Bool, projectCount: Int) {
            self.wasTargetPreseeded = wasTargetPreseeded
            self.projectCount = projectCount
        }
    }

    /// Preserves local workspace projects across Codex account switches.
    ///
    /// On Codex Desktop `26.1120+` (when `.codex-global-state.sqlite` is active with
    /// `PRAGMA user_version > 0` and table `settings`), Codex natively manages `local-projects`
    /// in global scope and owner partitions in SQLite, so this returns a read-only count without
    /// mutating `.sqlite` or legacy `.json` files. When SQLite is locked/unreadable, it fails safe
    /// without touching legacy `.json`. On older Codex versions (`.absent` / `.uninitialized`),
    /// it falls back to merging `~/.codex/.codex-global-state.json` and
    /// `electron-account-renderer-state-v1.inactive` snapshots.
    ///
    /// - Parameters:
    ///   - codexDir: Path to `~/.codex`.
    ///   - targetOwnerHash: Target account renderer owner hash (`sha256(JSON.stringify([userId, accountId]))`).
    ///   - additionalOwnerHashes: Known inactive Codex account owner hashes to pre-seed.
    ///   - transitionOwner: When `false` (default), preserves the current active `owner` and keeps
    ///     `inactive[targetOwnerHash]` intact (overlaying only shared project fields). When `true`,
    ///     performs an explicit owner transition (`currentOwner -> targetOwnerHash`) that archives
    ///     `currentOwner`'s atoms/globals into `inactive[currentOwner]` and restores `targetOwnerHash`'s
    ///     atoms/globals to top-level.
    @discardableResult
    public static func syncWorkspaceProjects(
        codexDir: String,
        targetOwnerHash: String?,
        additionalOwnerHashes: Set<String> = [],
        transitionOwner: Bool = false
    ) -> SyncOutcome {
        let fm = FileManager.default
        let sqlitePath = (codexDir as NSString).appendingPathComponent(sqliteFileName)
        let statePath = (codexDir as NSString).appendingPathComponent(legacyJSONFileName)
        let backupPath = statePath + ".bak"

        guard ![codexDir, sqlitePath, statePath, backupPath].contains(where: { CodexCredentialPolicy.isLegacyCPAArchivePath($0) }) else {
            return SyncOutcome(wasTargetPreseeded: true, projectCount: 0)
        }

        switch probeSQLiteGlobalState(codexDir: codexDir) {
        case .active(let db):
            return SyncOutcome(wasTargetPreseeded: true, projectCount: readSQLiteLocalProjectCount(from: db))
        case .lockedOrUnreadable:
            return SyncOutcome(wasTargetPreseeded: true, projectCount: 0)
        case .absent, .uninitialized:
            break
        }

        guard var state = loadStateObject(primaryPath: statePath, backupPath: backupPath, fm: fm) else {
            return SyncOutcome(wasTargetPreseeded: true, projectCount: 0)
        }

        let rendererState = state[rendererStateKey] as? [String: Any]
        let rawCurrentOwner = (rendererState?["owner"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let currentOwner = (rawCurrentOwner?.isEmpty == false) ? rawCurrentOwner : nil
        let inactiveMap = rendererState?["inactive"] as? [String: Any] ?? [:]

        let rawTarget = targetOwnerHash?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedTarget = (rawTarget?.isEmpty == false) ? rawTarget : nil

        var ownedSnapshots: [(ownerKey: String, globals: [String: Any])] = []
        for ownerKey in inactiveMap.keys.sorted() {
            if let entry = inactiveMap[ownerKey] as? [String: Any],
               let globals = entry["globals"] as? [String: Any] {
                ownedSnapshots.append((ownerKey: ownerKey, globals: globals))
            }
        }
        let topOwnerKey = currentOwner ?? normalizedTarget ?? unownedTopSnapshotKey
        ownedSnapshots.append((ownerKey: topOwnerKey, globals: state))
        let snapshots = ownedSnapshots.map(\.globals)

        var knownRendererOwnerKeys = Set(inactiveMap.keys)
        if let currentOwner {
            knownRendererOwnerKeys.insert(currentOwner)
        }
        if let normalizedTarget {
            knownRendererOwnerKeys.insert(normalizedTarget)
        }
        for hash in additionalOwnerHashes {
            let trimmed = hash.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                knownRendererOwnerKeys.insert(trimmed)
            }
        }

        var mergedBaseProjects: [String: [String: Any]] = [:]
        var ownerProjectBackings: [String: [String: [String: Any]]] = [:]

        for (ownerKey, snapshot) in ownedSnapshots {
            guard let projects = snapshot["local-projects"] as? [String: Any] else { continue }
            for (projectId, rawProject) in projects {
                guard var projectDict = rawProject as? [String: Any] else { continue }
                var backing: [String: Any] = [:]
                for bKey in projectBackingKeys {
                    if let bVal = projectDict.removeValue(forKey: bKey) {
                        backing[bKey] = bVal
                    }
                }
                if !backing.isEmpty {
                    let resolvedBackingOwner = resolveBackingOwnerKey(
                        backing: backing,
                        fallbackSnapshotOwnerKey: ownerKey,
                        knownRendererOwnerKeys: knownRendererOwnerKeys
                    )
                    var perOwner = ownerProjectBackings[resolvedBackingOwner] ?? [:]
                    perOwner[projectId] = backing
                    ownerProjectBackings[resolvedBackingOwner] = perOwner
                }
                if let existing = mergedBaseProjects[projectId] {
                    let existingUpdated = (existing["updatedAt"] as? NSNumber)?.doubleValue ?? 0
                    let incomingUpdated = (projectDict["updatedAt"] as? NSNumber)?.doubleValue ?? 0
                    if incomingUpdated >= existingUpdated {
                        mergedBaseProjects[projectId] = projectDict
                    }
                } else {
                    mergedBaseProjects[projectId] = projectDict
                }
            }
        }

        guard !mergedBaseProjects.isEmpty else {
            return SyncOutcome(wasTargetPreseeded: true, projectCount: 0)
        }

        let wasTargetPreseeded: Bool = {
            guard let normalizedTarget else {
                let topProjects = state["local-projects"] as? [String: Any] ?? [:]
                return rendererState == nil && mergedBaseProjects.keys.allSatisfy { topProjects[$0] != nil }
            }
            if currentOwner == normalizedTarget {
                let topProjects = state["local-projects"] as? [String: Any] ?? [:]
                return mergedBaseProjects.keys.allSatisfy { topProjects[$0] != nil }
            }
            if let entry = inactiveMap[normalizedTarget] as? [String: Any],
               let globals = entry["globals"] as? [String: Any],
               let projects = globals["local-projects"] as? [String: Any] {
                return mergedBaseProjects.keys.allSatisfy { projects[$0] != nil }
            }
            return false
        }()

        var sharedNonProjectGlobals: [String: Any] = [:]

        for key in flatDictionaryKeys {
            var acc: [String: Any] = [:]
            for snapshot in snapshots {
                guard let dict = snapshot[key] as? [String: Any] else { continue }
                for (k, v) in dict { acc[k] = v }
            }
            if !acc.isEmpty || snapshots.contains(where: { $0[key] != nil }) {
                sharedNonProjectGlobals[key] = acc
            }
        }

        for key in nestedHostDictionaryKeys {
            var acc: [String: [String: Any]] = [:]
            for snapshot in snapshots {
                guard let hostDict = snapshot[key] as? [String: Any] else { continue }
                for (hostKey, rawInner) in hostDict {
                    guard let inner = rawInner as? [String: Any] else { continue }
                    var mergedInner = acc[hostKey] ?? [:]
                    for (ik, iv) in inner { mergedInner[ik] = iv }
                    acc[hostKey] = mergedInner
                }
            }
            if !acc.isEmpty {
                sharedNonProjectGlobals[key] = acc
            }
        }

        for key in nestedHostArrayKeys {
            var acc: [String: [String]] = [:]
            for snapshot in snapshots {
                guard let hostDict = snapshot[key] as? [String: Any] else { continue }
                for (hostKey, rawArr) in hostDict {
                    guard let arr = rawArr as? [String] else { continue }
                    var existing = acc[hostKey] ?? []
                    for item in arr where !existing.contains(item) {
                        existing.append(item)
                    }
                    acc[hostKey] = existing
                }
            }
            if !acc.isEmpty {
                sharedNonProjectGlobals[key] = acc
            }
        }

        for key in orderedArrayKeys {
            var ordered: [String] = []
            for snapshot in snapshots.reversed() {
                guard let arr = snapshot[key] as? [String] else { continue }
                for item in arr where !ordered.contains(item) {
                    ordered.append(item)
                }
            }
            if key == "project-order" {
                for pid in mergedBaseProjects.keys.sorted() where !ordered.contains(pid) {
                    ordered.append(pid)
                }
            }
            if !ordered.isEmpty || snapshots.contains(where: { $0[key] != nil }) {
                sharedNonProjectGlobals[key] = ordered
            }
        }

        for snapshot in snapshots.reversed() {
            if let selected = snapshot["selected-project"] as? [String: Any] {
                sharedNonProjectGlobals["selected-project"] = selected
                break
            }
        }

        if snapshots.contains(where: { ($0["remote-project-connection-backfill-completed"] as? Bool) == true }) {
            sharedNonProjectGlobals["remote-project-connection-backfill-completed"] = true
        }

        func projectsForOwner(_ ownerHash: String?) -> [String: [String: Any]] {
            let key = (ownerHash?.isEmpty == false) ? ownerHash! : topOwnerKey
            let backings = ownerProjectBackings[key] ?? [:]
            var result = mergedBaseProjects
            for (projectId, backing) in backings {
                guard var proj = result[projectId] else { continue }
                for (bKey, bVal) in backing {
                    proj[bKey] = bVal
                }
                result[projectId] = proj
            }
            return result
        }

        func sharedGlobals(forOwner ownerHash: String?) -> [String: Any] {
            var globals = sharedNonProjectGlobals
            globals["local-projects"] = projectsForOwner(ownerHash)
            return globals
        }

        if rendererState != nil || normalizedTarget != nil {
            var updatedInactive = inactiveMap
            var otherOwners = Set(inactiveMap.keys)
            if let currentOwner {
                otherOwners.insert(currentOwner)
            }
            if let normalizedTarget {
                otherOwners.insert(normalizedTarget)
            }
            for hash in additionalOwnerHashes {
                let trimmed = hash.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    otherOwners.insert(trimmed)
                }
            }

            let effectiveOwner: String? = {
                if transitionOwner {
                    return normalizedTarget ?? currentOwner
                }
                return currentOwner
            }()

            if transitionOwner,
               let normalizedTarget,
               currentOwner != normalizedTarget {
                // 1. Archive `currentOwner`'s active atoms and workspace globals into `updatedInactive[currentOwner]`.
                if let currentOwner {
                    var currentEntry = (updatedInactive[currentOwner] as? [String: Any]) ?? [:]
                    var currentAtoms = (currentEntry["atoms"] as? [String: Any]) ?? [:]
                    if let topAtoms = state[persistedAtomStateKey] as? [String: Any] {
                        for (ak, av) in topAtoms {
                            currentAtoms[ak] = av
                        }
                    }
                    currentEntry["atoms"] = currentAtoms

                    var currentGlobals = (currentEntry["globals"] as? [String: Any]) ?? [:]
                    for key in accountLocalWorkspaceKeys {
                        if let val = state[key] {
                            currentGlobals[key] = val
                        }
                    }
                    for (k, v) in sharedGlobals(forOwner: currentOwner) {
                        currentGlobals[k] = v
                    }
                    currentEntry["globals"] = currentGlobals
                    updatedInactive[currentOwner] = currentEntry
                }

                // 2. Restore `normalizedTarget`'s inactive snapshot (`atoms` + account-local `globals`) to top-level.
                let targetEntry = updatedInactive.removeValue(forKey: normalizedTarget) as? [String: Any]
                if let targetAtoms = targetEntry?["atoms"] as? [String: Any] {
                    state[persistedAtomStateKey] = targetAtoms
                } else if currentOwner != nil {
                    state.removeValue(forKey: persistedAtomStateKey)
                }

                for key in accountLocalWorkspaceKeys {
                    state.removeValue(forKey: key)
                }
                if let targetGlobals = targetEntry?["globals"] as? [String: Any] {
                    for (gk, gv) in targetGlobals {
                        state[gk] = gv
                    }
                }
            } else if let effectiveOwner,
                      let strayActiveEntry = updatedInactive.removeValue(forKey: effectiveOwner) as? [String: Any] {
                // If an entry for the already-active owner existed in `inactive`, merge its atoms/globals
                // into top-level without overwriting newer top-level values before removing the duplicate slot.
                if let strayAtoms = strayActiveEntry["atoms"] as? [String: Any] {
                    var mergedAtoms = strayAtoms
                    if let topAtoms = state[persistedAtomStateKey] as? [String: Any] {
                        for (ak, av) in topAtoms {
                            mergedAtoms[ak] = av
                        }
                    }
                    state[persistedAtomStateKey] = mergedAtoms
                }
                if let strayGlobals = strayActiveEntry["globals"] as? [String: Any] {
                    for (gk, gv) in strayGlobals where state[gk] == nil {
                        state[gk] = gv
                    }
                }
            }

            if let effectiveOwner {
                otherOwners.remove(effectiveOwner)
            }

            for (key, value) in sharedGlobals(forOwner: effectiveOwner) {
                state[key] = value
            }

            for ownerHash in otherOwners {
                var entry = (updatedInactive[ownerHash] as? [String: Any]) ?? [:]
                if entry["atoms"] == nil {
                    entry["atoms"] = [String: Any]()
                }
                var entryGlobals = (entry["globals"] as? [String: Any]) ?? [:]
                for (k, v) in sharedGlobals(forOwner: ownerHash) {
                    entryGlobals[k] = v
                }
                entry["globals"] = entryGlobals
                updatedInactive[ownerHash] = entry
            }

            var updatedRendererState = rendererState ?? [:]
            updatedRendererState["owner"] = effectiveOwner ?? NSNull()
            updatedRendererState["inactive"] = updatedInactive
            state[rendererStateKey] = updatedRendererState
        } else {
            for (key, value) in sharedGlobals(forOwner: nil) {
                state[key] = value
            }
        }

        if let serialized = try? JSONSerialization.data(withJSONObject: state) {
            try? serialized.write(to: URL(fileURLWithPath: statePath), options: .atomic)
            try? serialized.write(to: URL(fileURLWithPath: backupPath), options: .atomic)
        }

        return SyncOutcome(wasTargetPreseeded: wasTargetPreseeded, projectCount: mergedBaseProjects.count)
    }

    /// Reconciles `~/.codex` global state after `~/.codex/auth.json` has been updated.
    ///
    /// On Codex Desktop `26.1120+` (when `.codex-global-state.sqlite` is active), this is a safe
    /// no-op returning `true` without mutating legacy `.json` or terminating/relaunching Codex.
    /// When SQLite is locked or unreadable, it fails closed (`false`). On legacy `.json` installs,
    /// if Codex Desktop (`com.openai.codex`) is running and wiped `local-projects` on an unseeded
    /// account switch, terminates it and waits for verified process exit before writing the final
    /// owner transition and relaunching. Fails closed if termination is refused or times out.
    @discardableResult
    public static func reconcileRunningCodexDesktop(
        codexDir: String,
        targetOwnerHash: String?,
        additionalOwnerHashes: Set<String> = [],
        syncOutcome: SyncOutcome,
        pollAttempts: Int = 25,
        pollIntervalNanoseconds: UInt64 = 150_000_000,
        isCodexRunning: () async -> Bool,
        requestTerminate: () async -> Bool,
        relaunchCodex: () async -> Void
    ) async -> Bool {
        guard !Task.isCancelled,
              isCurrentTargetStillAuthorized(codexDir: codexDir, targetOwnerHash: targetOwnerHash) else {
            return false
        }

        let sqlitePath = (codexDir as NSString).appendingPathComponent(sqliteFileName)
        guard ![codexDir, sqlitePath].contains(where: { CodexCredentialPolicy.isLegacyCPAArchivePath($0) }) else {
            return false
        }
        switch probeSQLiteGlobalState(codexDir: codexDir) {
        case .active:
            return true
        case .lockedOrUnreadable:
            return false
        case .absent, .uninitialized:
            break
        }

        let statePath = (codexDir as NSString).appendingPathComponent(legacyJSONFileName)
        let topProjectsAfterSwitch: Int = {
            guard let data = FileManager.default.contents(atPath: statePath),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let projects = json["local-projects"] as? [String: Any] else {
                return 0
            }
            return projects.count
        }()

        let currentlyRunning = await isCodexRunning()
        guard !Task.isCancelled,
              isCurrentTargetStillAuthorized(codexDir: codexDir, targetOwnerHash: targetOwnerHash) else {
            return false
        }

        if !currentlyRunning {
            _ = syncWorkspaceProjects(
                codexDir: codexDir,
                targetOwnerHash: targetOwnerHash,
                additionalOwnerHashes: additionalOwnerHashes,
                transitionOwner: true
            )
            return true
        }

        _ = syncWorkspaceProjects(
            codexDir: codexDir,
            targetOwnerHash: targetOwnerHash,
            additionalOwnerHashes: additionalOwnerHashes,
            transitionOwner: false
        )

        guard syncOutcome.projectCount > 0,
              (!syncOutcome.wasTargetPreseeded || topProjectsAfterSwitch == 0) else {
            return true
        }

        let terminateAccepted = await requestTerminate()
        guard terminateAccepted,
              !Task.isCancelled,
              isCurrentTargetStillAuthorized(codexDir: codexDir, targetOwnerHash: targetOwnerHash) else {
            return false
        }

        var exitedCleanly = false
        for _ in 0..<max(1, pollAttempts) {
            guard !Task.isCancelled else { return false }
            let runningNow = await isCodexRunning()
            guard !Task.isCancelled else { return false }
            if !runningNow {
                exitedCleanly = true
                break
            }
            try? await Task.sleep(nanoseconds: pollIntervalNanoseconds)
        }

        // Fail closed if the old Codex Desktop process is still running after the poll window
        // or if a newer account activation superseded this reconciliation task.
        guard exitedCleanly,
              !Task.isCancelled,
              isCurrentTargetStillAuthorized(codexDir: codexDir, targetOwnerHash: targetOwnerHash) else {
            return false
        }

        _ = syncWorkspaceProjects(
            codexDir: codexDir,
            targetOwnerHash: targetOwnerHash,
            additionalOwnerHashes: additionalOwnerHashes,
            transitionOwner: true
        )

        guard !Task.isCancelled else { return false }
        await relaunchCodex()
        return true
    }

    private static func isCurrentTargetStillAuthorized(
        codexDir: String,
        targetOwnerHash: String?
    ) -> Bool {
        guard let rawTarget = targetOwnerHash?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawTarget.isEmpty else {
            return true
        }
        let authPath = (codexDir as NSString).appendingPathComponent("auth.json")
        guard FileManager.default.fileExists(atPath: authPath) else {
            return true
        }
        guard let data = FileManager.default.contents(atPath: authPath),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let diskOwnerHash = CodexAccountIdentity.rendererOwnerHash(fromAuthJSON: json) else {
            return false
        }
        return diskOwnerHash == rawTarget
    }

    private static func resolveBackingOwnerKey(
        backing: [String: Any],
        fallbackSnapshotOwnerKey: String,
        knownRendererOwnerKeys: Set<String>
    ) -> String {
        if let bDict = backing["chatGptBacking"] as? [String: Any] {
            if let bUser = bDict["userId"] as? String,
               let bAcc = bDict["accountId"] as? String,
               let computedHash = CodexAccountIdentity.rendererOwnerHash(userId: bUser, accountId: bAcc) {
                return computedHash
            }
            if let bAcc = (bDict["accountId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !bAcc.isEmpty,
               knownRendererOwnerKeys.contains(bAcc) {
                return bAcc
            }
        }
        return fallbackSnapshotOwnerKey
    }

    private static func loadStateObject(primaryPath: String, backupPath: String, fm: FileManager) -> [String: Any]? {
        for path in [primaryPath, backupPath] {
            guard let data = fm.contents(atPath: path),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                continue
            }
            return obj
        }
        return nil
    }
}

public enum CodexCredentialPolicy {
    private static let policyLog = Logger(subsystem: "com.aiusage.quotabackend", category: "CodexCredentialPolicy")

    public enum PrivateAuthPermissionResult: Equatable, Sendable {
        case alreadyPrivate
        case tightened
        case skipped
        case failed(errno: Int32)
    }

    public struct ReconciledAuthPayload: @unchecked Sendable {
        public let nativeData: Data
        public let nativeJSON: [String: Any]
        public let identity: CodexAccountIdentity
        public let adoptedLiveCandidate: Bool
        public let healedManagedData: Data?
        public let isValidBaseline: Bool
    }

    private static func invalidReconciledPayload() -> ReconciledAuthPayload {
        ReconciledAuthPayload(
            nativeData: Data(),
            nativeJSON: [:],
            identity: CodexAccountIdentity(accountId: nil, userId: nil, email: nil),
            adoptedLiveCandidate: false,
            healedManagedData: nil,
            isValidBaseline: false
        )
    }

    private struct ValidatedTokenGroup {
        let accessToken: String
        let refreshToken: String?
        let idToken: String?
        let accountId: String
        let email: String?
        let identity: CodexAccountIdentity
        let tokenDerivedIdentity: CodexAccountIdentity
        let isWorkspaceSwitched: Bool
        let lastRefreshRaw: String?
        let lastRefreshTime: TimeInterval?
        let expiredRaw: String?
        let expiredTime: TimeInterval?
        let accessIssuedAt: Double
        let oauthProvenance: [String: Any]?
    }

    private struct ParsedAuthSnapshot {
        let rawData: Data
        let rawJSON: [String: Any]
        let identity: CodexAccountIdentity
        let accessToken: String
        let refreshToken: String?
        let idToken: String?
        let accountId: String?
        let email: String?
        let lastRefreshRaw: String?
        let lastRefreshTime: TimeInterval?
        let expiredRaw: String?
        let expiredTime: TimeInterval?
        let accessIssuedAt: Double
        let oauthProvenance: [String: Any]?
        let isAlreadyCleanNative: Bool
        let preservesNativeMetadataOnNormalize: Bool
        let selectedIsFlat: Bool
    }

    /// Reconciles the managed auth payload for `expectedIdentity` against live candidate files
    /// (such as `~/.codex/auth.json` and `~/.codex/auth.json.bak`).
    /// - Fails closed (`isValidBaseline == false`, empty payload/identity) if the managed baseline
    ///   (or `managedSourceData` when provided) fails strict validation or does not match `expectedIdentity`.
    /// - Preserves/selects a candidate ONLY when it is a valid OAuth credential belonging to the
    ///   exact same `expectedIdentity` and is strictly newer than the managed copy.
    /// - Never adopts a candidate belonging to a different account or workspace.
    public static func reconcileSameIdentityAuthData(
        managedNativeData: Data,
        managedSourceData: Data? = nil,
        expectedIdentity: CodexAccountIdentity,
        candidatePaths: [String],
        fm: FileManager = .default
    ) -> ReconciledAuthPayload {
        guard let nativeSnapshot = parseAuthSnapshot(from: managedNativeData),
              expectedIdentity.matches(nativeSnapshot.identity) else {
            return invalidReconciledPayload()
        }
        if let eKey = expectedIdentity.nativeKey,
           let nKey = nativeSnapshot.identity.nativeKey,
           eKey != nKey {
            return invalidReconciledPayload()
        }

        var managedSnapshot = nativeSnapshot
        if let managedSourceData {
            guard let sourceSnapshot = parseAuthSnapshot(from: managedSourceData),
                  expectedIdentity.matches(sourceSnapshot.identity),
                  nativeSnapshot.identity.matches(sourceSnapshot.identity),
                  !legacySubjectsConflict(
                      lhsAccess: nativeSnapshot.accessToken,
                      lhsId: nativeSnapshot.idToken,
                      rhsAccess: sourceSnapshot.accessToken,
                      rhsId: sourceSnapshot.idToken
                  ) else {
                return invalidReconciledPayload()
            }
            if let sKey = sourceSnapshot.identity.nativeKey,
               let nKey = nativeSnapshot.identity.nativeKey,
               sKey != nKey {
                return invalidReconciledPayload()
            }
            if isStrictlyNewer(sourceSnapshot, than: managedSnapshot) {
                managedSnapshot = sourceSnapshot
            }
        }

        var best = managedSnapshot
        var adoptedLive = false

        for path in candidatePaths {
            guard let candData = fm.contents(atPath: path),
                  let candSnapshot = parseAuthSnapshot(from: candData) else {
                continue
            }
            guard expectedIdentity.matches(candSnapshot.identity),
                  managedSnapshot.identity.matches(candSnapshot.identity),
                  !legacySubjectsConflict(
                      lhsAccess: managedSnapshot.accessToken,
                      lhsId: managedSnapshot.idToken,
                      rhsAccess: candSnapshot.accessToken,
                      rhsId: candSnapshot.idToken
                  ) else {
                continue
            }
            if let mKey = managedSnapshot.identity.nativeKey,
               let cKey = candSnapshot.identity.nativeKey,
               mKey != cKey {
                continue
            }
            if isStrictlyNewer(candSnapshot, than: best) {
                best = candSnapshot
                adoptedLive = true
            }
        }

        let (bestNativeData, bestNativeJSON) = buildCleanNativePayload(from: best)
        let emittedIdentity = CodexAccountIdentity(authJSON: bestNativeJSON)
        let tokensOnlyIdentity = CodexAccountIdentity(
            authJSON: ["tokens": (bestNativeJSON["tokens"] as? [String: Any]) ?? [:]]
        )
        guard emittedIdentity.accountId != nil,
              tokensOnlyIdentity.accountId != nil,
              let verifiedEmittedSnapshot = parseAuthSnapshot(from: bestNativeData),
              expectedIdentity.matches(emittedIdentity),
              expectedIdentity.matches(tokensOnlyIdentity),
              managedSnapshot.identity.matches(emittedIdentity),
              best.identity.matches(emittedIdentity),
              expectedIdentity.matches(verifiedEmittedSnapshot.identity) else {
            return invalidReconciledPayload()
        }

        let healedManaged: Data? = adoptedLive
            ? buildHealedManagedData(from: managedSourceData ?? managedNativeData, adopting: best)
            : nil
        return ReconciledAuthPayload(
            nativeData: bestNativeData,
            nativeJSON: bestNativeJSON,
            identity: emittedIdentity,
            adoptedLiveCandidate: adoptedLive,
            healedManagedData: healedManaged,
            isValidBaseline: true
        )
    }

    public static func identitiesMatchExactly(_ lhs: CodexAccountIdentity, _ rhs: CodexAccountIdentity) -> Bool {
        guard lhs.matches(rhs) else { return false }
        if let lKey = lhs.nativeKey, let rKey = rhs.nativeKey {
            return lKey == rKey
        }
        return true
    }

    /// Flushes any fresher live Codex OAuth session from `candidatePaths` (e.g. `~/.codex/auth.json` and `.bak`)
    /// back into managed credential files and their linked CPA copies BEFORE an incoming account switch
    /// overwrites the shared live auth file.
    @discardableResult
    public static func flushLiveAuthToManagedCopies(
        candidatePaths: [String],
        excludingIdentity: CodexAccountIdentity,
        loadCredentials: () -> [AccountCredential],
        fm: FileManager = .default,
        homeDirectory: String? = nil
    ) -> Int {
        let normalizedCandidates = candidatePaths.compactMap { rawPath -> String? in
            let expanded = NSString(string: rawPath).expandingTildeInPath
            let normalized = URL(fileURLWithPath: expanded).standardizedFileURL.path
            guard !normalized.isEmpty,
                  !isLegacyCPAArchivePath(normalized, homeDirectory: homeDirectory) else {
                return nil
            }
            var st = stat()
            guard Darwin.lstat(normalized, &st) == 0,
                  (st.st_mode & S_IFMT) == S_IFREG else {
                return nil
            }
            return normalized
        }
        let candidateSet = Set(normalizedCandidates)
        let hasOutgoingCandidate = normalizedCandidates.contains { path in
            guard let data = fm.contents(atPath: path),
                  let snapshot = parseAuthSnapshot(from: data) else {
                return false
            }
            return !identitiesMatchExactly(excludingIdentity, snapshot.identity)
        }
        guard hasOutgoingCandidate else { return 0 }

        var writtenCount = 0
        var visitedPaths = Set<String>()

        for credential in loadCredentials() where credential.providerId == "codex" && credential.authMethod == .authFile {
            let primaryPath = NSString(string: credential.credential).expandingTildeInPath
            let normalizedPrimary = URL(fileURLWithPath: primaryPath).standardizedFileURL.path
            guard !normalizedPrimary.isEmpty,
                  !candidateSet.contains(normalizedPrimary),
                  let primaryData = fm.contents(atPath: primaryPath),
                  let primarySnapshot = parseAuthSnapshot(from: primaryData) else {
                continue
            }

            let credentialIdentity = CodexAccountIdentity(credential: credential)
            let expectedIdentity: CodexAccountIdentity
            if credentialIdentity.key != nil {
                guard identitiesMatchExactly(credentialIdentity, primarySnapshot.identity) else { continue }
                expectedIdentity = primarySnapshot.identity.nativeKey != nil ? primarySnapshot.identity : credentialIdentity
            } else {
                expectedIdentity = primarySnapshot.identity
            }

            guard !identitiesMatchExactly(excludingIdentity, expectedIdentity) else { continue }

            let linkedPaths = CodexLinkedCredentialCopies.paths(
                forCredentialId: credential.id,
                nativeIdentityKey: expectedIdentity.nativeKey
            )
            let targetGroups: [(path: String, sources: [String])] =
                [(primaryPath, normalizedCandidates)]
                + linkedPaths.map { ($0, normalizedCandidates + [primaryPath]) }

            for entry in targetGroups {
                guard !isLegacyCPAArchivePath(entry.path, homeDirectory: homeDirectory) else { continue }
                let targetStdPath = URL(fileURLWithPath: NSString(string: entry.path).expandingTildeInPath).standardizedFileURL.path
                guard !targetStdPath.isEmpty,
                      !candidateSet.contains(targetStdPath),
                      visitedPaths.insert(targetStdPath).inserted,
                      let currentData = fm.contents(atPath: entry.path),
                      let targetSnapshot = parseAuthSnapshot(from: currentData),
                      identitiesMatchExactly(expectedIdentity, targetSnapshot.identity) else {
                    continue
                }

                let reconciled = reconcileSameIdentityAuthData(
                    managedNativeData: currentData,
                    managedSourceData: currentData,
                    expectedIdentity: expectedIdentity,
                    candidatePaths: entry.sources,
                    fm: fm
                )
                guard reconciled.isValidBaseline,
                      reconciled.adoptedLiveCandidate,
                      let healedData = reconciled.healedManagedData,
                      healedData != currentData,
                      fm.contents(atPath: entry.path) == currentData else {
                    continue
                }
                do {
                    try writePrivateAuthData(
                        healedData,
                        to: URL(fileURLWithPath: entry.path),
                        fm: fm,
                        homeDirectory: homeDirectory
                    )
                    writtenCount += 1
                } catch {
                    continue
                }
            }
        }
        return writtenCount
    }

    private static func isStrictlyNewer(_ candidate: ParsedAuthSnapshot, than baseline: ParsedAuthSnapshot) -> Bool {
        if baseline.refreshToken != nil && candidate.refreshToken == nil {
            return false
        }
        if candidate.accessIssuedAt > 0 || baseline.accessIssuedAt > 0,
           candidate.accessIssuedAt != baseline.accessIssuedAt {
            return candidate.accessIssuedAt > baseline.accessIssuedAt
        }
        if let candLR = candidate.lastRefreshTime, let baseLR = baseline.lastRefreshTime {
            if candLR != baseLR { return candLR > baseLR }
        } else if candidate.lastRefreshTime != nil && baseline.lastRefreshTime == nil {
            return true
        } else if candidate.lastRefreshTime == nil && baseline.lastRefreshTime != nil {
            return false
        }
        if let candExp = candidate.expiredTime, let baseExp = baseline.expiredTime, candExp != baseExp {
            return candExp > baseExp
        }
        return false
    }

    private static func validateTokenGroup(
        container: [String: Any],
        root: [String: Any],
        isFlat: Bool,
        hasOtherGroup: Bool
    ) -> ValidatedTokenGroup? {
        let snakeAccess = nonEmptyString(container["access_token"])
        let camelAccess = nonEmptyString(container["accessToken"])
        if let s = snakeAccess, let c = camelAccess, s != c { return nil }
        if container["access_token"] is String && snakeAccess == nil && camelAccess != nil { return nil }
        guard let accessToken = snakeAccess ?? camelAccess else { return nil }

        let snakeRefresh = nonEmptyString(container["refresh_token"])
        let camelRefresh = nonEmptyString(container["refreshToken"])
        if let s = snakeRefresh, let c = camelRefresh, s != c { return nil }
        let refreshToken = snakeRefresh ?? camelRefresh

        let snakeId = nonEmptyString(container["id_token"])
        let camelId = nonEmptyString(container["idToken"])
        if let s = snakeId, let c = camelId, s != c { return nil }
        if container["id_token"] is String && snakeId == nil && camelId != nil { return nil }
        let idToken = snakeId ?? camelId

        let containerAcct = nonEmptyString(container["account_id"])
            ?? nonEmptyString(container["accountId"])
            ?? nonEmptyString(container["chatgpt_account_id"])
        let rootAcct = nonEmptyString(root["account_id"])
            ?? nonEmptyString(root["accountId"])
            ?? nonEmptyString(root["chatgpt_account_id"])
        if let cAcct = containerAcct, let rAcct = rootAcct, cAcct.lowercased() != rAcct.lowercased() {
            return nil
        }

        let pair = CodexAccountIdentity.tokenPairIdentities(accessToken, idToken)
        let switchExplicitAcct = containerAcct ?? (!hasOtherGroup ? rootAcct : nil)
        let isWorkspaceSwitched = CodexAccountIdentity.isWorkspaceSwitchedTokenPair(
            accessToken: accessToken,
            idToken: idToken,
            explicitAccountId: switchExplicitAcct
        )
        let tokenDerivedIdentity = CodexAccountIdentity(
            accountId: pair.access.accountId ?? (isWorkspaceSwitched ? nil : pair.id.accountId),
            userId: pair.access.userId ?? pair.id.userId,
            email: pair.access.email ?? pair.id.email
        )
        if idToken != nil && pair.access.conflicts(with: pair.id) && !isWorkspaceSwitched {
            return nil
        }
        if idToken != nil && legacySubjectsConflict(lhsAccess: accessToken, lhsId: nil, rhsAccess: idToken, rhsId: nil) {
            return nil
        }

        var isolatedTokens: [String: Any] = ["access_token": accessToken]
        if let refreshToken { isolatedTokens["refresh_token"] = refreshToken }
        if let idToken { isolatedTokens["id_token"] = idToken }
        if let acct = containerAcct ?? rootAcct {
            isolatedTokens["account_id"] = acct
        }
        if let containerUser = nonEmptyString(container["chatgpt_user_id"]) ?? nonEmptyString(container["user_id"]) {
            isolatedTokens["chatgpt_user_id"] = containerUser
        }
        if let containerEmail = nonEmptyString(container["email"]) {
            isolatedTokens["email"] = containerEmail
        }
        var isolatedJSON: [String: Any] = [
            "auth_mode": (root["auth_mode"] as? String) ?? "chatgpt",
            "tokens": isolatedTokens
        ]
        if !hasOtherGroup {
            if let rootUser = nonEmptyString(root["chatgpt_user_id"]) ?? nonEmptyString(root["user_id"]) {
                isolatedJSON["chatgpt_user_id"] = rootUser
            }
            if let rootEmail = nonEmptyString(root["email"]) {
                isolatedJSON["email"] = rootEmail
            }
        }

        let groupIdentity = CodexAccountIdentity(authJSON: isolatedJSON)
        guard let resolvedAccountId = groupIdentity.accountId,
              groupIdentity.key != nil else {
            return nil
        }

        if let cAcct = containerAcct, cAcct.lowercased() != resolvedAccountId.lowercased() {
            return nil
        }
        if let rAcct = rootAcct, rAcct.lowercased() != resolvedAccountId.lowercased() {
            return nil
        }

        let explicitContainerIdentity = CodexAccountIdentity(
            accountId: containerAcct,
            userId: nonEmptyString(container["chatgpt_user_id"]) ?? nonEmptyString(container["user_id"]),
            email: nonEmptyString(container["email"])
        )
        let explicitRootIdentity = CodexAccountIdentity(
            accountId: rootAcct,
            userId: nonEmptyString(root["chatgpt_user_id"]) ?? nonEmptyString(root["user_id"]),
            email: nonEmptyString(root["email"])
        )
        let accessNative = CodexAccountIdentity.tokenIdentity(accessToken, includeSubjectFallback: false)
        let idNative = CodexAccountIdentity.tokenIdentity(idToken, includeSubjectFallback: false)
        if groupIdentity.conflicts(with: explicitContainerIdentity)
            || groupIdentity.conflicts(with: explicitRootIdentity)
            || accessNative.conflicts(with: groupIdentity)
            || (!isWorkspaceSwitched && idNative.conflicts(with: groupIdentity)) {
            return nil
        }

        if let idToken {
            let fullId = CodexAccountIdentity.tokenIdentity(idToken, includeSubjectFallback: true)
            let idHasIdentity = fullId.accountId != nil || fullId.userId != nil || fullId.email != nil
            guard idHasIdentity else { return nil }
        }

        let lastRefreshRaw: String? = isFlat
            ? (nonEmptyString(root["flat_last_refresh"]) ?? nonEmptyString(root["last_refresh"]))
            : (nonEmptyString(container["last_refresh"]) ?? nonEmptyString(root["last_refresh"]))
        let lastRefreshTime = lastRefreshRaw.flatMap(SharedFormatters.parseISO8601)?.timeIntervalSince1970
        let expiredRaw = effectiveExpiryRaw(container: container, root: root, isFlatGroup: isFlat)
        let expiredTime = expiredRaw.flatMap(SharedFormatters.parseISO8601)?.timeIntervalSince1970
        let accessIssued = jwtIssuedAt(accessToken)
        let accessIssuedAt = accessIssued > 0 ? accessIssued : jwtIssuedAt(idToken)
        let email = nonEmptyString(container["email"]) ?? nonEmptyString(root["email"]) ?? groupIdentity.email
        let rootRefresh = tokenFields(root).refresh
        let allowRootProvenanceFallback = !isFlat
            && !hasOtherGroup
            && rootRefresh == nil
        let oauthProvenance = (container["oauth_provenance"] as? [String: Any])
            ?? (allowRootProvenanceFallback ? (root["oauth_provenance"] as? [String: Any]) : nil)

        let casePreservingAccountId: String = {
            if let principalAcct = CodexAccountIdentity.rendererPrincipal(fromAuthJSON: isolatedJSON)?.accountId,
               principalAcct.lowercased() == resolvedAccountId {
                return principalAcct
            }
            if let cAcct = containerAcct, cAcct.lowercased() == resolvedAccountId { return cAcct }
            if let rAcct = rootAcct, rAcct.lowercased() == resolvedAccountId { return rAcct }
            return resolvedAccountId
        }()
        return ValidatedTokenGroup(
            accessToken: accessToken,
            refreshToken: refreshToken,
            idToken: idToken,
            accountId: casePreservingAccountId,
            email: email,
            identity: groupIdentity,
            tokenDerivedIdentity: tokenDerivedIdentity,
            isWorkspaceSwitched: isWorkspaceSwitched,
            lastRefreshRaw: lastRefreshRaw,
            lastRefreshTime: lastRefreshTime,
            expiredRaw: expiredRaw,
            expiredTime: expiredTime,
            accessIssuedAt: accessIssuedAt,
            oauthProvenance: oauthProvenance
        )
    }

    private static func parseAuthSnapshot(from data: Data) -> ParsedAuthSnapshot? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        if nonEmptyString(json["OPENAI_API_KEY"]) != nil {
            return nil
        }

        let tokens = json["tokens"] as? [String: Any] ?? [:]
        let hasFlat = nonEmptyString(json["access_token"]) != nil
            || nonEmptyString(json["accessToken"]) != nil
            || nonEmptyString(json["id_token"]) != nil
            || nonEmptyString(json["idToken"]) != nil
        let hasNested = nonEmptyString(tokens["access_token"]) != nil
            || nonEmptyString(tokens["accessToken"]) != nil
            || nonEmptyString(tokens["id_token"]) != nil
            || nonEmptyString(tokens["idToken"]) != nil
        guard hasFlat || hasNested else { return nil }

        let selectedGroup: ValidatedTokenGroup
        let companionGroup: ValidatedTokenGroup?
        let selectedIsFlat: Bool
        if hasFlat && hasNested {
            guard let flatGroup = validateTokenGroup(container: json, root: json, isFlat: true, hasOtherGroup: true),
                  let nestedGroup = validateTokenGroup(container: tokens, root: json, isFlat: false, hasOtherGroup: true),
                  !flatGroup.identity.conflicts(with: nestedGroup.identity),
                  flatGroup.identity.matches(nestedGroup.identity),
                  !legacySubjectsConflict(
                      lhsAccess: flatGroup.accessToken,
                      lhsId: flatGroup.idToken,
                      rhsAccess: nestedGroup.accessToken,
                      rhsId: nestedGroup.idToken
                  ) else {
                return nil
            }
            if let fKey = flatGroup.identity.nativeKey,
               let nKey = nestedGroup.identity.nativeKey,
               fKey != nKey {
                return nil
            }
            let flatHasTokenWorkspace = flatGroup.tokenDerivedIdentity.accountId != nil
            let nestedHasTokenWorkspace = nestedGroup.tokenDerivedIdentity.accountId != nil
            let preferFlat: Bool
            if flatHasTokenWorkspace != nestedHasTokenWorkspace {
                preferFlat = flatHasTokenWorkspace
            } else if !flatHasTokenWorkspace && !nestedHasTokenWorkspace {
                preferFlat = CodexAccountIdentity.tokenIssuedAt(flatGroup.accessToken)
                    >= CodexAccountIdentity.tokenIssuedAt(nestedGroup.accessToken)
            } else if flatGroup.accessIssuedAt != nestedGroup.accessIssuedAt {
                preferFlat = flatGroup.accessIssuedAt > nestedGroup.accessIssuedAt
            } else if let fLR = flatGroup.lastRefreshTime, let nLR = nestedGroup.lastRefreshTime, fLR != nLR {
                preferFlat = fLR > nLR
            } else {
                preferFlat = true
            }
            selectedGroup = preferFlat ? flatGroup : nestedGroup
            companionGroup = preferFlat ? nestedGroup : flatGroup
            selectedIsFlat = preferFlat
        } else if hasFlat {
            guard let flatGroup = validateTokenGroup(container: json, root: json, isFlat: true, hasOtherGroup: false) else {
                return nil
            }
            selectedGroup = flatGroup
            companionGroup = nil
            selectedIsFlat = true
        } else {
            guard let nestedGroup = validateTokenGroup(container: tokens, root: json, isFlat: false, hasOtherGroup: false) else {
                return nil
            }
            selectedGroup = nestedGroup
            companionGroup = nil
            selectedIsFlat = false
        }

        let aggregateIdentity = CodexAccountIdentity(authJSON: json)
        guard aggregateIdentity.accountId != nil,
              !selectedGroup.identity.conflicts(with: aggregateIdentity),
              selectedGroup.identity.matches(aggregateIdentity) else {
            return nil
        }

        let hasFlatRefresh = tokenFields(json).refresh != nil
        let hasCamelNested = tokens["accessToken"] != nil
            || tokens["refreshToken"] != nil
            || tokens["idToken"] != nil
            || tokens["accountId"] != nil
        let hasNestedExplicitAccountId = CodexAccountIdentity.explicitAccountId(in: tokens) != nil
        let rootSuppliesAccountId = CodexAccountIdentity.explicitAccountId(in: json) != nil
        let isNativeDictionaryShape = (json["tokens"] is [String: Any])
            && (json["auth_mode"] != nil)
            && !hasFlat
            && !hasCamelNested
        let tokensOnlyIdentity = CodexAccountIdentity(authJSON: ["tokens": tokens])
        let nestedIdentityIsSelfContained = tokensOnlyIdentity.accountId != nil
            && tokensOnlyIdentity.matches(selectedGroup.identity)
            && tokensOnlyIdentity.nativeKey == selectedGroup.identity.nativeKey
        let isAlreadyCleanNative = isNativeDictionaryShape
            && !hasFlatRefresh
            && (hasNestedExplicitAccountId || !rootSuppliesAccountId)
            && nestedIdentityIsSelfContained
        let preservesNativeMetadataOnNormalize = isNativeDictionaryShape
            && !isAlreadyCleanNative

        let effectiveSelection = resolveEffectiveAuthSelection(from: json)
        var resolvedRefreshToken = selectedGroup.refreshToken
        var resolvedProvenance = selectedGroup.oauthProvenance
        if let companionGroup {
            let companionProvenByTokens = companionGroup.tokenDerivedIdentity.matches(selectedGroup.tokenDerivedIdentity)
            let companionPair = CodexAccountIdentity.tokenPairIdentities(companionGroup.accessToken, companionGroup.idToken)
            let companionTokensConflictSelected = companionPair.access.conflicts(with: selectedGroup.identity)
                || (companionGroup.isWorkspaceSwitched
                    ? CodexAccountIdentity(accountId: nil, userId: companionPair.id.userId, email: companionPair.id.email).conflicts(with: selectedGroup.identity)
                    : companionPair.id.conflicts(with: selectedGroup.identity))
            let selectionAllowsCompanion = effectiveSelection.map {
                !$0.isApiKeyMode
                    && !$0.idConflictsWithAccess
                    && !$0.groupsConflict
                    && $0.primaryMatchesSecondary
            } ?? false
            if companionProvenByTokens && !companionTokensConflictSelected && selectionAllowsCompanion {
                if resolvedRefreshToken == nil, let companionRefresh = companionGroup.refreshToken {
                    resolvedRefreshToken = companionRefresh
                    resolvedProvenance = companionGroup.oauthProvenance
                } else if resolvedProvenance == nil,
                          let activeRefresh = resolvedRefreshToken,
                          companionGroup.refreshToken == activeRefresh {
                    resolvedProvenance = companionGroup.oauthProvenance
                }
            }
        } else if let selection = effectiveSelection,
                  !selection.isApiKeyMode,
                  !selection.idConflictsWithAccess,
                  selection.flatIsNewer == selectedIsFlat {
            if resolvedRefreshToken == nil,
               selection.borrowedRefreshFromSecondary,
               let borrowedRefresh = selection.refreshToken {
                resolvedRefreshToken = borrowedRefresh
                let donorContainer = selectedIsFlat ? tokens : json
                resolvedProvenance = donorContainer["oauth_provenance"] as? [String: Any]
            }
            if resolvedProvenance == nil,
               !selection.groupsConflict,
               selection.primaryMatchesSecondary,
               let activeRefresh = resolvedRefreshToken,
               selection.secondary.refresh == activeRefresh,
               (selection.flatIsNewer ? !selection.nestedContainerMetadataConflicts : !selection.rootConflictsWithSelected) {
                let donorContainer = selectedIsFlat ? tokens : json
                resolvedProvenance = donorContainer["oauth_provenance"] as? [String: Any]
            }
        }

        if let effectiveSelection, !effectiveSelection.isApiKeyMode {
            if effectiveSelection.idConflictsWithAccess {
                return nil
            }
            if effectiveSelection.refreshToken != resolvedRefreshToken {
                return nil
            }
            if let companionGroup, selectedIsFlat != effectiveSelection.flatIsNewer {
                guard !effectiveSelection.groupsConflict,
                      effectiveSelection.primaryMatchesSecondary,
                      companionGroup.tokenDerivedIdentity.matches(selectedGroup.tokenDerivedIdentity) else {
                    return nil
                }
            }
        }

        return ParsedAuthSnapshot(
            rawData: data,
            rawJSON: json,
            identity: selectedGroup.identity,
            accessToken: selectedGroup.accessToken,
            refreshToken: resolvedRefreshToken,
            idToken: selectedGroup.idToken,
            accountId: selectedGroup.accountId,
            email: selectedGroup.email,
            lastRefreshRaw: selectedGroup.lastRefreshRaw,
            lastRefreshTime: selectedGroup.lastRefreshTime,
            expiredRaw: selectedGroup.expiredRaw,
            expiredTime: selectedGroup.expiredTime,
            accessIssuedAt: selectedGroup.accessIssuedAt,
            oauthProvenance: resolvedProvenance,
            isAlreadyCleanNative: isAlreadyCleanNative,
            preservesNativeMetadataOnNormalize: preservesNativeMetadataOnNormalize,
            selectedIsFlat: selectedIsFlat
        )
    }

    private static func validatedExplicitNativeUser(from snapshot: ParsedAuthSnapshot) -> String? {
        let tokenNativeUser = CodexAccountIdentity.tokenIdentity(snapshot.idToken, includeSubjectFallback: false).userId
            ?? CodexAccountIdentity.tokenIdentity(snapshot.accessToken, includeSubjectFallback: false).userId
        guard tokenNativeUser == nil else { return nil }
        let rawTokens = snapshot.rawJSON["tokens"] as? [String: Any] ?? [:]
        let flatFirst = snapshot.selectedIsFlat
        let primaryContainer = flatFirst ? snapshot.rawJSON : rawTokens
        let secondaryContainer = flatFirst ? rawTokens : snapshot.rawJSON
        let rawCandidate = nonEmptyString(primaryContainer["chatgpt_user_id"])
            ?? nonEmptyString(primaryContainer["user_id"])
            ?? nonEmptyString(secondaryContainer["chatgpt_user_id"])
            ?? nonEmptyString(secondaryContainer["user_id"])
        guard let rawCandidate,
              rawCandidate.lowercased() == snapshot.identity.userId else {
            return nil
        }
        return rawCandidate
    }

    static func applyExplicitNativeUser(_ explicitUser: String, to dict: inout [String: Any]) {
        let existingChatgpt = nonEmptyString(dict["chatgpt_user_id"])
        let existingUser = nonEmptyString(dict["user_id"])
        if existingChatgpt == nil && existingUser == nil {
            dict["chatgpt_user_id"] = explicitUser
        } else {
            if let existingChatgpt, existingChatgpt.lowercased() == explicitUser.lowercased() {
                dict["chatgpt_user_id"] = explicitUser
            }
            if let existingUser, existingUser.lowercased() == explicitUser.lowercased() {
                dict["user_id"] = explicitUser
            }
        }
    }

    private static func buildCleanNativePayload(from snapshot: ParsedAuthSnapshot) -> (Data, [String: Any]) {
        if snapshot.isAlreadyCleanNative {
            return (snapshot.rawData, snapshot.rawJSON)
        }
        let validatedExplicitNativeUser = Self.validatedExplicitNativeUser(from: snapshot)
        if snapshot.preservesNativeMetadataOnNormalize,
           var tokensDict = snapshot.rawJSON["tokens"] as? [String: Any] {
            var patched = snapshot.rawJSON
            if let acct = snapshot.accountId, !acct.isEmpty,
               CodexAccountIdentity.explicitAccountId(in: tokensDict) == nil {
                tokensDict["account_id"] = acct
            }
            if let explicitUser = validatedExplicitNativeUser {
                Self.applyExplicitNativeUser(explicitUser, to: &tokensDict)
            }
            if let rt = snapshot.refreshToken, !rt.isEmpty {
                tokensDict["refresh_token"] = rt
            }
            if let oauthProvenance = snapshot.oauthProvenance {
                tokensDict["oauth_provenance"] = oauthProvenance
            } else {
                tokensDict.removeValue(forKey: "oauth_provenance")
            }
            patched["tokens"] = tokensDict
            patched.removeValue(forKey: "refresh_token")
            patched.removeValue(forKey: "refreshToken")
            patched.removeValue(forKey: "oauth_provenance")
            patched.removeValue(forKey: "flat_last_refresh")
            let data = (try? JSONSerialization.data(withJSONObject: patched, options: [.prettyPrinted, .sortedKeys])) ?? snapshot.rawData
            return (data, patched)
        }
        var tokensDict: [String: Any] = [
            "access_token": snapshot.accessToken,
            "refresh_token": snapshot.refreshToken ?? "",
            "account_id": snapshot.accountId ?? "",
            "id_token": snapshot.idToken ?? ""
        ]
        if let explicitUser = validatedExplicitNativeUser {
            tokensDict["chatgpt_user_id"] = explicitUser
        }
        if let oauthProvenance = snapshot.oauthProvenance {
            tokensDict["oauth_provenance"] = oauthProvenance
        }
        var native: [String: Any] = [
            "auth_mode": (snapshot.rawJSON["auth_mode"] as? String) ?? "chatgpt",
            "tokens": tokensDict,
            "last_refresh": snapshot.lastRefreshRaw ?? SharedFormatters.iso8601String(from: Date())
        ]
        if let email = snapshot.email, !email.isEmpty {
            native["email"] = email
        }
        native["OPENAI_API_KEY"] = NSNull()
        let data = (try? JSONSerialization.data(withJSONObject: native, options: [.prettyPrinted, .sortedKeys])) ?? snapshot.rawData
        return (data, native)
    }

    private static func buildHealedManagedData(from originalData: Data, adopting best: ParsedAuthSnapshot) -> Data? {
        guard var json = (try? JSONSerialization.jsonObject(with: originalData)) as? [String: Any] else {
            return nil
        }
        let resolvedBestExpired: String? = {
            let jwtExp = (CodexAccountIdentity.jwtPayload(best.accessToken)?["exp"] as? NSNumber)?.doubleValue
            if let expRaw = best.expiredRaw {
                if let expTime = best.expiredTime, expTime <= Date().timeIntervalSince1970 + 300,
                   let jwtExp, jwtExp > expTime {
                    return SharedFormatters.iso8601String(from: Date(timeIntervalSince1970: jwtExp))
                }
                return expRaw
            }
            if let jwtExp {
                return SharedFormatters.iso8601String(from: Date(timeIntervalSince1970: jwtExp))
            }
            return nil
        }()
        let validatedNativeUser = Self.validatedExplicitNativeUser(from: best)
        let hadNested = json["tokens"] is [String: Any]
        if var tokens = json["tokens"] as? [String: Any] {
            tokens["access_token"] = best.accessToken
            tokens.removeValue(forKey: "accessToken")
            if let rt = best.refreshToken {
                tokens["refresh_token"] = rt
            } else {
                tokens.removeValue(forKey: "refresh_token")
            }
            tokens.removeValue(forKey: "refreshToken")
            if let it = best.idToken {
                tokens["id_token"] = it
            } else {
                tokens.removeValue(forKey: "id_token")
            }
            tokens.removeValue(forKey: "idToken")
            if let acct = best.accountId { tokens["account_id"] = acct }
            tokens.removeValue(forKey: "accountId")
            tokens.removeValue(forKey: "chatgpt_account_id")
            if let explicitUser = validatedNativeUser {
                Self.applyExplicitNativeUser(explicitUser, to: &tokens)
            }
            if let bestProvenance = best.oauthProvenance {
                tokens["oauth_provenance"] = bestProvenance
            } else {
                tokens.removeValue(forKey: "oauth_provenance")
            }
            if tokens["expired"] != nil {
                if let exp = resolvedBestExpired {
                    tokens["expired"] = exp
                } else {
                    tokens.removeValue(forKey: "expired")
                }
            }
            tokens.removeValue(forKey: "last_refresh")
            json["tokens"] = tokens
        }
        let hasFlatTokens = !hadNested
            || json["access_token"] != nil
            || json["accessToken"] != nil
            || json["id_token"] != nil
            || json["idToken"] != nil
        if hasFlatTokens {
            json["access_token"] = best.accessToken
            json.removeValue(forKey: "accessToken")
            if let rt = best.refreshToken {
                json["refresh_token"] = rt
            } else {
                json.removeValue(forKey: "refresh_token")
            }
            json.removeValue(forKey: "refreshToken")
            if let it = best.idToken {
                json["id_token"] = it
            } else {
                json.removeValue(forKey: "id_token")
            }
            json.removeValue(forKey: "idToken")
            let bestTokenAccount: String? = {
                let pair = CodexAccountIdentity.tokenPairIdentities(best.accessToken, best.idToken)
                let switched = CodexAccountIdentity.isWorkspaceSwitchedTokenPair(
                    accessToken: best.accessToken,
                    idToken: best.idToken,
                    explicitAccountId: best.accountId
                )
                return pair.access.accountId ?? (switched ? nil : pair.id.accountId)
            }()
            if let acct = best.accountId,
               bestTokenAccount == nil
                   || json["account_id"] != nil || json["accountId"] != nil || json["chatgpt_account_id"] != nil
                   || CodexAccountIdentity.isWorkspaceSwitchedTokenPair(accessToken: best.accessToken, idToken: best.idToken, explicitAccountId: acct) {
                json["account_id"] = acct
                json.removeValue(forKey: "accountId")
                json.removeValue(forKey: "chatgpt_account_id")
            }
            if let explicitUser = validatedNativeUser {
                Self.applyExplicitNativeUser(explicitUser, to: &json)
            }
            if let bestProvenance = best.oauthProvenance {
                json["oauth_provenance"] = bestProvenance
            } else {
                json.removeValue(forKey: "oauth_provenance")
            }
        } else if hadNested {
            json.removeValue(forKey: "refresh_token")
            json.removeValue(forKey: "refreshToken")
            json.removeValue(forKey: "oauth_provenance")
        }
        json.removeValue(forKey: "flat_last_refresh")
        if let lr = best.lastRefreshRaw {
            json["last_refresh"] = lr
        }
        if json["expired"] != nil {
            if let exp = resolvedBestExpired {
                json["expired"] = exp
            } else {
                json.removeValue(forKey: "expired")
            }
        }
        guard let healedData = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys]),
              let healedSnapshot = parseAuthSnapshot(from: healedData),
              healedSnapshot.identity.matches(best.identity),
              healedSnapshot.refreshToken == best.refreshToken,
              resolveEffectiveAuthSelection(from: json)?.refreshToken == best.refreshToken,
              CodexAccountIdentity(authJSON: json).matches(best.identity) else {
            return nil
        }
        return healedData
    }

    /// Case-sensitive legacy JWT `sub` extracted only when the token pair carries no native user ID.
    static func legacyOnlySubject(accessToken: String?, idToken: String?) -> String? {
        let accessNative = CodexAccountIdentity.tokenIdentity(accessToken, includeSubjectFallback: false).userId
        let idNative = CodexAccountIdentity.tokenIdentity(idToken, includeSubjectFallback: false).userId
        guard accessNative == nil && idNative == nil else { return nil }
        let raw = (CodexAccountIdentity.jwtPayload(idToken)?["sub"] as? String)
            ?? (CodexAccountIdentity.jwtPayload(accessToken)?["sub"] as? String)
        return nonEmptyString(raw)
    }

    static func legacySubjectsConflict(
        lhsAccess: String?,
        lhsId: String?,
        rhsAccess: String?,
        rhsId: String?
    ) -> Bool {
        guard let lhsSub = legacyOnlySubject(accessToken: lhsAccess, idToken: lhsId),
              let rhsSub = legacyOnlySubject(accessToken: rhsAccess, idToken: rhsId) else {
            return false
        }
        return lhsSub != rhsSub
    }

    static func nonEmptyString(_ value: Any?) -> String? {
        guard let str = value as? String else { return nil }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func jwtIssuedAt(_ token: String?) -> Double {
        guard let pieces = token?.split(separator: "."), pieces.count >= 2 else { return 0 }
        var payload = String(pieces[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        guard let data = Data(base64Encoded: payload),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return 0
        }
        if let iat = (json["iat"] as? NSNumber)?.doubleValue { return iat }
        if let exp = (json["exp"] as? NSNumber)?.doubleValue { return exp }
        return 0
    }

    static func belongsToSameWorkspace(
        lhsAccountID: String?,
        lhsUserID: String?,
        rhsAccountID: String?,
        rhsUserID: String?
    ) -> Bool {
        let lhs = CodexAccountIdentity(accountId: lhsAccountID, userId: lhsUserID)
        let rhs = CodexAccountIdentity(accountId: rhsAccountID, userId: rhsUserID)
        return lhs.nativeKey != nil && lhs.nativeKey == rhs.nativeKey
    }

    static func refreshFailure(statusCode: Int, data: Data) -> ProviderError {
        if (500..<600).contains(statusCode) {
            return ProviderError(
                "oauth_server_error",
                "Codex OAuth is temporarily unavailable (HTTP \(statusCode))."
            )
        }

        if statusCode == 429 {
            return ProviderError(
                "oauth_rate_limited",
                "Codex OAuth is temporarily rate limited. Wait a moment and try again."
            )
        }

        if statusCode == 400 || statusCode == 401 {
            let details = oauthErrorDetails(from: data)
            let code = normalized(details.code)?.replacingOccurrences(of: "-", with: "_")
            let description = normalized(details.description) ?? ""
            let combined = [code, description].compactMap { $0 }.joined(separator: " ")

            if combined.contains("reused")
                || combined.contains("already used")
                || combined.contains("rotat") {
                return ProviderError(
                    "refresh_token_reused",
                    "The Codex refresh token was already rotated by another session. Sign in again to replace this credential."
                )
            }

            if combined.contains("expired") || combined.contains("revoked") {
                return ProviderError(
                    "refresh_token_expired",
                    "The Codex refresh token expired or was revoked. Sign in again to reconnect this account."
                )
            }

            return ProviderError(
                "refresh_token_invalid",
                "The Codex refresh token was rejected. Sign in again if the account does not recover automatically."
            )
        }

        return ProviderError(
            "oauth_refresh_failed",
            "Codex OAuth refresh failed (HTTP \(statusCode))."
        )
    }

    public static func writePrivateAuthData(
        _ data: Data,
        to url: URL,
        fm: FileManager = .default,
        homeDirectory: String? = nil
    ) throws {
        let parentDir = url.deletingLastPathComponent()
        guard !isLegacyCPAArchivePath(url.path, homeDirectory: homeDirectory),
              !isLegacyCPAArchivePath(parentDir.path, homeDirectory: homeDirectory) else {
            throw ProviderError(
                "read_only_archive",
                "Legacy CPA archive credentials are read-only while managed CPA is paused."
            )
        }
        if !fm.fileExists(atPath: parentDir.path) {
            try fm.createDirectory(
                at: parentDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
        // Stage in a sibling file created with mode 0600 before writing bytes, then publish via rename(2)
        // so the target path never exists with umask-default permissions (e.g., 0644).
        let tempURL = parentDir.appendingPathComponent(".\(url.lastPathComponent).tmp.\(UUID().uuidString)")
        let fd = Darwin.open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var closed = false
        var published = false
        defer {
            if !closed { _ = Darwin.close(fd) }
            if !published { _ = Darwin.unlink(tempURL.path) }
        }
        if Darwin.fchmod(fd, mode_t(0o600)) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EPERM)
        }
        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var written = 0
            while written < rawBuffer.count {
                let count = Darwin.write(fd, base.advanced(by: written), rawBuffer.count - written)
                if count < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                if count == 0 {
                    throw POSIXError(.EIO)
                }
                written += count
            }
        }
        closed = true
        if Darwin.close(fd) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        if Darwin.rename(tempURL.path, url.path) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        published = true
    }

    /// Tightens an already-opened regular file descriptor to mode 0600 if needed.
    public static func tightenOpenRegularFilePermissions(fd: Int32) -> PrivateAuthPermissionResult {
        var st = stat()
        guard Darwin.fstat(fd, &st) == 0 else {
            return .failed(errno: errno)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            return .skipped
        }
        guard (st.st_mode & 0o777) != 0o600 else {
            return .alreadyPrivate
        }
        return Darwin.fchmod(fd, mode_t(0o600)) == 0 ? .tightened : .failed(errno: errno)
    }

    /// Tightens an existing non-archive regular credential file from broader umask modes (e.g. 0644) to 0600 without following symlinks.
    @discardableResult
    public static func tightenPrivateAuthFilePermissionsIfNeeded(
        at url: URL,
        homeDirectory: String? = nil
    ) -> PrivateAuthPermissionResult {
        let parentDir = url.deletingLastPathComponent()
        guard !isLegacyCPAArchivePath(url.path, homeDirectory: homeDirectory),
              !isLegacyCPAArchivePath(parentDir.path, homeDirectory: homeDirectory) else {
            return .skipped
        }
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            let err = errno
            if err == ELOOP || err == ENOENT || err == ENOTDIR {
                return .skipped
            }
            return .failed(errno: err)
        }
        defer { _ = Darwin.close(fd) }
        return tightenOpenRegularFilePermissions(fd: fd)
    }

    /// Two-phase handle holding staged `BEGIN EXCLUSIVE` cookie-delete transactions across Codex Desktop stores
    /// so callers can acquire locks before writing `auth.json` and either commit together or roll back cleanly.
    public final class PreparedCodexDesktopCookieCleanup {
        private var staged: [(db: OpaquePointer, deleted: Int)]
        private var closed = false

        public var hasStagedStores: Bool { !staged.isEmpty }

        fileprivate init(staged: [(db: OpaquePointer, deleted: Int)]) {
            self.staged = staged
        }

        deinit {
            rollbackAndClose()
        }

        public func rollbackAndClose() {
            guard !closed else { return }
            closed = true
            for entry in staged {
                _ = sqlite3_exec(entry.db, "ROLLBACK", nil, nil, nil)
                sqlite3_close(entry.db)
            }
            staged.removeAll()
        }

        @discardableResult
        public func commit() throws -> Int {
            guard !closed else { return 0 }
            closed = true
            var committedStores = 0
            var totalDeleted = 0
            for (index, entry) in staged.enumerated() {
                guard sqlite3_exec(entry.db, "COMMIT", nil, nil, nil) == SQLITE_OK else {
                    for remaining in staged[index...] {
                        _ = sqlite3_exec(remaining.db, "ROLLBACK", nil, nil, nil)
                        sqlite3_close(remaining.db)
                    }
                    staged.removeAll()
                    if committedStores > 0 {
                        throw ProviderError(
                            "codex_cookie_cleanup_incomplete",
                            "Could not finish clearing all Codex Desktop session cookies after updating credentials. Retry switching accounts before opening Codex."
                        )
                    }
                    throw CodexCredentialPolicy.cookieCleanupRetryError()
                }
                sqlite3_close(entry.db)
                committedStores += 1
                totalDeleted += entry.deleted
            }
            staged.removeAll()
            return totalDeleted
        }
    }

    /// Preflights all three allowlisted Codex Desktop Chromium cookie stores (`Default`, `codex-browser-app`, and
    /// `Default/Partitions/codex-browser-app`), rejecting present symlinked/archive/non-regular paths before opening any DB,
    /// and acquires + stages `DELETE` transactions across all present non-empty stores without committing any yet.
    public static func prepareCodexDesktopSessionCookieCleanup(
        forCodexDir codexDir: String,
        homeDirectory: String? = nil
    ) throws -> PreparedCodexDesktopCookieCleanup {
        let codexURL = URL(fileURLWithPath: codexDir).standardizedFileURL
        guard codexURL.lastPathComponent == ".codex" else {
            return PreparedCodexDesktopCookieCleanup(staged: [])
        }
        let derivedHome = codexURL.deletingLastPathComponent().path
        let archiveHome = homeDirectory ?? derivedHome
        let appSupportCodex = URL(fileURLWithPath: derivedHome, isDirectory: true)
            .appendingPathComponent("Library/Application Support/Codex", isDirectory: true)

        func cookieCleanupError() -> ProviderError { Self.cookieCleanupRetryError() }
        func unsafeStoreError() -> ProviderError { Self.cookieStoreUnsafeError() }
        enum PathStat {
            case missing
            case symlink
            case directory
            case regular(size: off_t)
            case other
        }
        func inspectPath(_ path: String) throws -> PathStat {
            var st = stat()
            if Darwin.lstat(path, &st) != 0 {
                let err = errno
                if err == ENOENT || err == ENOTDIR {
                    return .missing
                }
                throw cookieCleanupError()
            }
            switch st.st_mode & S_IFMT {
            case S_IFLNK: return .symlink
            case S_IFDIR: return .directory
            case S_IFREG: return .regular(size: st.st_size)
            default: return .other
            }
        }

        guard !isLegacyCPAArchivePath(codexURL.path, homeDirectory: archiveHome) else {
            throw unsafeStoreError()
        }
        switch try inspectPath(appSupportCodex.path) {
        case .missing:
            return PreparedCodexDesktopCookieCleanup(staged: [])
        case .directory:
            guard !isLegacyCPAArchivePath(appSupportCodex.path, homeDirectory: archiveHome) else {
                throw unsafeStoreError()
            }
        case .symlink, .regular, .other:
            throw unsafeStoreError()
        }

        let targetStoreSegments: [[String]] = [
            ["Default"],
            ["codex-browser-app"],
            ["Default", "Partitions", "codex-browser-app"]
        ]

        // Phase 1: Preflight all allowlisted stores before opening or locking any database.
        var candidateCookiePaths: [String] = []
        for segments in targetStoreSegments {
            var storeDir = appSupportCodex
            var storeExists = true
            for segment in segments {
                storeDir = storeDir.appendingPathComponent(segment, isDirectory: true)
                switch try inspectPath(storeDir.path) {
                case .missing:
                    storeExists = false
                case .directory:
                    guard !isLegacyCPAArchivePath(storeDir.path, homeDirectory: archiveHome) else {
                        throw unsafeStoreError()
                    }
                case .symlink, .regular, .other:
                    throw unsafeStoreError()
                }
                if !storeExists { break }
            }
            guard storeExists else { continue }

            let cookiesPath = storeDir.appendingPathComponent("Cookies", isDirectory: false).path
            var hasNonEmptyWal = false
            for sidecar in ["\(cookiesPath)-wal", "\(cookiesPath)-shm", "\(cookiesPath)-journal"] {
                switch try inspectPath(sidecar) {
                case .missing:
                    break
                case .regular(let size):
                    guard !isLegacyCPAArchivePath(sidecar, homeDirectory: archiveHome) else {
                        throw unsafeStoreError()
                    }
                    if sidecar.hasSuffix("-wal"), size > 0 {
                        hasNonEmptyWal = true
                    }
                case .symlink, .directory, .other:
                    throw unsafeStoreError()
                }
            }

            switch try inspectPath(cookiesPath) {
            case .missing:
                continue
            case .regular(let fileSize):
                guard !isLegacyCPAArchivePath(cookiesPath, homeDirectory: archiveHome) else {
                    throw unsafeStoreError()
                }
                guard fileSize > 0 || hasNonEmptyWal else { continue }
                candidateCookiePaths.append(cookiesPath)
            case .symlink, .directory, .other:
                throw unsafeStoreError()
            }
        }

        // Phase 2: Acquire write locks and stage deletes across all stores before committing any.
        let deleteSQL = """
            DELETE FROM cookies
            WHERE LOWER(host_key) IN ('chatgpt.com', 'openai.com', 'chatgpt.site', 'chatgpt-team.site')
               OR LOWER(host_key) LIKE '%.chatgpt.com'
               OR LOWER(host_key) LIKE '%.openai.com'
               OR LOWER(host_key) LIKE '%.chatgpt.site'
               OR LOWER(host_key) LIKE '%.chatgpt-team.site'
            """

        var staged: [(db: OpaquePointer, deleted: Int)] = []
        func rollbackStaged() {
            for entry in staged {
                _ = sqlite3_exec(entry.db, "ROLLBACK", nil, nil, nil)
                sqlite3_close(entry.db)
            }
            staged.removeAll()
        }

        for cookiesPath in candidateCookiePaths {
            var db: OpaquePointer?
            guard sqlite3_open_v2(cookiesPath, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
                  let db else {
                if let db { sqlite3_close(db) }
                rollbackStaged()
                throw cookieCleanupError()
            }
            sqlite3_busy_timeout(db, 1_000)

            guard sqlite3_exec(db, "BEGIN EXCLUSIVE", nil, nil, nil) == SQLITE_OK else {
                sqlite3_close(db)
                rollbackStaged()
                throw cookieCleanupError()
            }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(
                db,
                "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'cookies' LIMIT 1",
                -1,
                &stmt,
                nil
            ) == SQLITE_OK, let stmt else {
                _ = sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
                sqlite3_close(db)
                rollbackStaged()
                throw cookieCleanupError()
            }
            let tableCheckRC = sqlite3_step(stmt)
            sqlite3_finalize(stmt)
            if tableCheckRC == SQLITE_DONE {
                _ = sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
                sqlite3_close(db)
                continue
            }
            guard tableCheckRC == SQLITE_ROW else {
                _ = sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
                sqlite3_close(db)
                rollbackStaged()
                throw cookieCleanupError()
            }
            guard sqlite3_exec(db, deleteSQL, nil, nil, nil) == SQLITE_OK else {
                _ = sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
                sqlite3_close(db)
                rollbackStaged()
                throw cookieCleanupError()
            }
            staged.append((db: db, deleted: Int(sqlite3_changes(db))))
        }

        return PreparedCodexDesktopCookieCleanup(staged: staged)
    }

    /// Clears OpenAI/ChatGPT cookies from Codex Desktop's Chromium cookie stores
    /// (`Default`, `codex-browser-app`, and `Default/Partitions/codex-browser-app`)
    /// on account switch while preserving third-party cookies, unrelated partitions, symlinks, and legacy CPA archives.
    /// Throws a sanitized retryable error if a present cookie store is unsafe, busy, or fails to commit.
    @discardableResult
    public static func clearCodexDesktopSessionCookies(
        forCodexDir codexDir: String,
        homeDirectory: String? = nil
    ) throws -> Int {
        let prepared = try prepareCodexDesktopSessionCookieCleanup(
            forCodexDir: codexDir,
            homeDirectory: homeDirectory
        )
        return try prepared.commit()
    }

    private static let codexCookieCleanupPendingFileName = ".aiusage-cookie-cleanup-pending"

    private static func cookieStoreUnsafeError() -> ProviderError {
        ProviderError(
            "codex_cookie_store_unsafe",
            "Could not safely clear Codex Desktop session cookies because a cookie store path is redirected or protected. Quit Codex and check its profile directory before retrying."
        )
    }

    private static func cookieCleanupRetryError() -> ProviderError {
        ProviderError(
            "codex_cookie_cleanup_failed",
            "Could not clear Codex Desktop session cookies because a cookie store is busy or unavailable. Quit Codex and try again."
        )
    }

    private static func cookieCleanupFinalizeError() -> ProviderError {
        ProviderError(
            "codex_cookie_cleanup_incomplete",
            "Could not finalize Codex Desktop session cookie cleanup state. Quit Codex and retry before opening Codex."
        )
    }

    private static func pendingCookieCleanupMarkerPath(
        forCodexDir codexDir: String,
        homeDirectory: String?
    ) throws -> String? {
        let codexURL = URL(fileURLWithPath: codexDir).standardizedFileURL
        guard codexURL.lastPathComponent == ".codex" else {
            return nil
        }
        let archiveHome = homeDirectory ?? codexURL.deletingLastPathComponent().path
        let markerPath = codexURL.appendingPathComponent(codexCookieCleanupPendingFileName, isDirectory: false).path
        guard !isLegacyCPAArchivePath(codexURL.path, homeDirectory: archiveHome),
              !isLegacyCPAArchivePath(markerPath, homeDirectory: archiveHome) else {
            throw cookieStoreUnsafeError()
        }
        return markerPath
    }

    /// Returns whether a previous Codex account switch left desktop cookie cleanup incomplete for `codexDir`.
    public static func hasPendingCodexDesktopCookieCleanup(
        forCodexDir codexDir: String,
        homeDirectory: String? = nil
    ) throws -> Bool {
        guard let markerPath = try pendingCookieCleanupMarkerPath(forCodexDir: codexDir, homeDirectory: homeDirectory) else {
            return false
        }
        var st = stat()
        guard Darwin.lstat(markerPath, &st) == 0 else {
            let err = errno
            if err == ENOENT || err == ENOTDIR {
                return false
            }
            throw cookieCleanupRetryError()
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw cookieStoreUnsafeError()
        }
        return true
    }

    /// Persists a `0600` marker in `codexDir` before rotating credentials so retries cannot bypass unfinished cookie cleanup.
    public static func markCodexDesktopCookieCleanupPending(
        forCodexDir codexDir: String,
        homeDirectory: String? = nil,
        fm: FileManager = .default
    ) throws {
        guard let markerPath = try pendingCookieCleanupMarkerPath(forCodexDir: codexDir, homeDirectory: homeDirectory) else {
            return
        }
        let codexURL = URL(fileURLWithPath: codexDir).standardizedFileURL
        let archiveHome = homeDirectory ?? codexURL.deletingLastPathComponent().path
        var st = stat()
        if Darwin.lstat(markerPath, &st) == 0, (st.st_mode & S_IFMT) != S_IFREG {
            throw cookieStoreUnsafeError()
        }
        try writePrivateAuthData(
            Data("1\n".utf8),
            to: URL(fileURLWithPath: markerPath),
            fm: fm,
            homeDirectory: archiveHome
        )
    }

    /// Removes the pending cookie cleanup marker from `codexDir` if it is a regular non-archive file.
    /// Already-absent markers succeed; non-regular/archive paths or unlink failures throw so callers do not advance.
    public static func clearCodexDesktopCookieCleanupPending(
        forCodexDir codexDir: String,
        homeDirectory: String? = nil
    ) throws {
        guard let markerPath = try pendingCookieCleanupMarkerPath(forCodexDir: codexDir, homeDirectory: homeDirectory) else {
            return
        }
        var st = stat()
        guard Darwin.lstat(markerPath, &st) == 0 else {
            let err = errno
            if err == ENOENT || err == ENOTDIR {
                return
            }
            policyLog.warning("Could not stat Codex cookie cleanup marker errno=\(err, privacy: .public)")
            throw cookieCleanupFinalizeError()
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw cookieStoreUnsafeError()
        }
        if Darwin.unlink(markerPath) != 0 && errno != ENOENT {
            let err = errno
            policyLog.warning("Could not clear Codex cookie cleanup marker errno=\(err, privacy: .public)")
            throw cookieCleanupFinalizeError()
        }
    }

    /// Snapshots an existing regular non-archive `auth.json.bak` before backup rotation so a clean first-store failure restores it.
    public static func snapshotCodexBackupForRollback(
        at backupPath: String,
        homeDirectory: String? = nil
    ) throws -> Data? {
        guard !isLegacyCPAArchivePath(backupPath, homeDirectory: homeDirectory) else {
            throw cookieStoreUnsafeError()
        }
        var st = stat()
        guard Darwin.lstat(backupPath, &st) == 0 else {
            let err = errno
            if err == ENOENT || err == ENOTDIR {
                return nil
            }
            throw cookieCleanupRetryError()
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw cookieStoreUnsafeError()
        }
        return try Data(contentsOf: URL(fileURLWithPath: backupPath))
    }

    /// Restores `auth.json`, `auth.json.bak`, and (when supplied) the proxy stash file to their pre-attempt snapshots
    /// (or removes newly created files) without ever copying `.bak` or the stash onto `auth.json`.
    public static func rollbackNativeAuthAndBackup(
        targetPath: String,
        existingLiveData: Data?,
        existingBackupData: Data?,
        proxyStashPath: String? = nil,
        existingProxyStashData: Data? = nil,
        fm: FileManager = .default,
        homeDirectory: String? = nil
    ) -> Bool {
        func restoreRegularFile(path: String, previousData: Data?) -> Bool {
            guard !isLegacyCPAArchivePath(path, homeDirectory: homeDirectory) else {
                return false
            }
            if let previousData {
                var st = stat()
                if Darwin.lstat(path, &st) == 0,
                   (st.st_mode & S_IFMT) == S_IFREG,
                   fm.contents(atPath: path) == previousData {
                    return true
                }
                return (try? writePrivateAuthData(
                    previousData,
                    to: URL(fileURLWithPath: path),
                    fm: fm,
                    homeDirectory: homeDirectory
                )) != nil
            }
            var st = stat()
            if Darwin.lstat(path, &st) != 0 {
                return errno == ENOENT || errno == ENOTDIR
            }
            guard (st.st_mode & S_IFMT) == S_IFREG else {
                return false
            }
            return Darwin.unlink(path) == 0 || errno == ENOENT
        }
        let authRestored = restoreRegularFile(path: targetPath, previousData: existingLiveData)
        let backupRestored = restoreRegularFile(path: "\(targetPath).bak", previousData: existingBackupData)
        let stashRestored = proxyStashPath.map {
            restoreRegularFile(path: $0, previousData: existingProxyStashData)
        } ?? true
        return authRestored && backupRestored && stashRestored
    }

    static func codexAuthLockBases(for paths: [String], homeDirectory: String) -> [String] {
        let native = "\(homeDirectory)/.codex/auth.json"
        let nativeBak = "\(homeDirectory)/.codex/auth.json.bak"
        let nativeNorm = AccountCredentialStore.normalizedAuthFilePath(native)
        let nativeBakNorm = AccountCredentialStore.normalizedAuthFilePath(nativeBak)
        var unique = Set<String>()
        for rawPath in paths {
            let expanded = NSString(string: rawPath).expandingTildeInPath
            guard !isLegacyCPAArchivePath(expanded, homeDirectory: homeDirectory) else { continue }
            let norm = AccountCredentialStore.normalizedAuthFilePath(expanded)
            let candidate = (norm == nativeNorm || norm == nativeBakNorm) ? native : expanded
            let resolved = URL(fileURLWithPath: candidate)
                .resolvingSymlinksInPath()
                .standardizedFileURL
                .path
            guard !isLegacyCPAArchivePath(resolved, homeDirectory: homeDirectory) else { continue }
            unique.insert(resolved)
        }
        return unique.sorted()
    }

    /// Acquires the shared cross-process advisory flock used by Codex OAuth refresh and account switching.
    public static func withCodexAuthFileLock<T: Sendable>(
        paths: [String],
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
        timeoutSeconds: Double = 20,
        operation: @Sendable () async throws -> T
    ) async throws -> T {
        let lockBases = Self.codexAuthLockBases(for: paths, homeDirectory: homeDirectory)
        guard !lockBases.isEmpty else {
            return try await operation()
        }
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        var acquiredFDs: [Int32] = []
        acquiredFDs.reserveCapacity(lockBases.count)
        func releaseAllLocks() {
            for fd in acquiredFDs.reversed() {
                _ = flock(fd, LOCK_UN)
                close(fd)
            }
            acquiredFDs.removeAll()
        }
        do {
            for lockBase in lockBases {
                let lockDir = (lockBase as NSString).deletingLastPathComponent
                if !FileManager.default.fileExists(atPath: lockDir) {
                    try FileManager.default.createDirectory(
                        atPath: lockDir,
                        withIntermediateDirectories: true,
                        attributes: [.posixPermissions: 0o700]
                    )
                }
                let fd = open(lockBase + ".lock", O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
                guard fd >= 0 else {
                    throw ProviderError("refresh_lock_failed", "Cannot open the Codex credential refresh lock.")
                }
                if case .failed(let err) = Self.tightenOpenRegularFilePermissions(fd: fd) {
                    Self.policyLog.warning("Could not tighten Codex refresh lock permissions errno=\(err, privacy: .public)")
                }
                do {
                    while true {
                        try Task.checkCancellation()
                        if flock(fd, LOCK_EX | LOCK_NB) == 0 { break }
                        guard errno == EWOULDBLOCK || errno == EAGAIN || errno == EINTR else {
                            throw ProviderError("refresh_lock_failed", "Cannot acquire the Codex credential refresh lock.")
                        }
                        guard Date() < deadline else {
                            throw ProviderError("refresh_lock_timeout", "Another process is refreshing Codex credentials. Try again shortly.")
                        }
                        try await Task.sleep(nanoseconds: 50_000_000)
                    }
                } catch {
                    close(fd)
                    throw error
                }
                acquiredFDs.append(fd)
            }
        } catch {
            releaseAllLocks()
            throw error
        }
        defer { releaseAllLocks() }
        return try await operation()
    }

    /// Serializes a Codex account switch against both in-process OAuth refresh/warmup tasks
    /// (`CodexOAuthRefreshSerializer`, acquired in canonical sorted key order to prevent deadlock)
    /// and cross-process refreshers (`flock` on `<codexDir>/auth.json.lock`).
    public static func withSerializedAuthSwitch<T: Sendable>(
        codexDir: String,
        identityLockKeys: [String],
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
        timeoutSeconds: Double = 20,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let uniqueSortedKeys = Array(Set(
            identityLockKeys
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        )).sorted()
        let nativeAuthPath = (codexDir as NSString).appendingPathComponent("auth.json")
        return try await runNestedSerializedAuthSwitch(
            keys: uniqueSortedKeys,
            index: 0,
            nativeAuthPath: nativeAuthPath,
            homeDirectory: homeDirectory,
            timeoutSeconds: timeoutSeconds,
            operation: operation
        )
    }

    private static func runNestedSerializedAuthSwitch<T: Sendable>(
        keys: [String],
        index: Int,
        nativeAuthPath: String,
        homeDirectory: String,
        timeoutSeconds: Double,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        if index >= keys.count {
            return try await withCodexAuthFileLock(
                paths: [nativeAuthPath],
                homeDirectory: homeDirectory,
                timeoutSeconds: timeoutSeconds,
                operation: operation
            )
        }
        return try await CodexOAuthRefreshSerializer.shared.run(key: keys[index]) {
            try await runNestedSerializedAuthSwitch(
                keys: keys,
                index: index + 1,
                nativeAuthPath: nativeAuthPath,
                homeDirectory: homeDirectory,
                timeoutSeconds: timeoutSeconds,
                operation: operation
            )
        }
    }

    private static let terminalForbiddenErrorCodes: Set<String> = [
        "account_deactivated",
        "account_disabled",
        "account_suspended",
        "account_terminated",
        "account_banned",
        "tos_violation",
        "user_suspended",
        "user_deactivated",
        "suspended",
        "banned",
        "terminated",
        "deactivated"
    ]

    public static func usageForbiddenError(data: Data) -> ProviderError {
        let details = oauthErrorDetails(from: data)
        let code = normalized(details.code)?.replacingOccurrences(of: "-", with: "_") ?? ""
        if terminalForbiddenErrorCodes.contains(code) {
            return ProviderError(
                "account_disabled",
                "Codex account access was restricted or deactivated (HTTP 403). Check your account status in ChatGPT before retrying."
            )
        }
        return ProviderError(
            "forbidden",
            "Codex usage API refused the request (HTTP 403). Polling paused temporarily to protect your account."
        )
    }

    public static func usageRateLimitedError(retryAfterHeader: String?) -> ProviderError {
        if let raw = retryAfterHeader?.trimmingCharacters(in: .whitespacesAndNewlines),
           let seconds = Int(raw), seconds > 0 {
            return ProviderError(
                "rate_limited",
                "Codex usage API is rate limited (HTTP 429; retry after \(seconds)s). Polling paused temporarily."
            )
        }
        return ProviderError(
            "rate_limited",
            "Codex usage API is temporarily rate limited (HTTP 429). Polling paused temporarily."
        )
    }

    static let definiteNonRotationRefreshErrorCodes: Set<String> = [
        "invalid_url",
        "refresh_token_reused",
        "refresh_token_expired",
        "refresh_token_invalid"
    ]

    /// Returns `true` only when a transport failure definitely occurred before the HTTP OAuth POST
    /// could reach the remote token endpoint (DNS, offline, TCP connect refused, bad URL, TLS cert).
    /// Post-dispatch ambiguities (`timedOut`, `networkConnectionLost`, `badServerResponse`, `cancelled`)
    /// return `false` so callers fail closed and keep the refresh guard active.
    static func isDefinitePreDispatchTransportError(_ error: Error) -> Bool {
        guard let urlError = error as? URLError else { return false }
        switch urlError.code {
        case .notConnectedToInternet,
             .cannotFindHost,
             .dnsLookupFailed,
             .cannotConnectToHost,
             .unsupportedURL,
             .badURL,
             .internationalRoamingOff,
             .callIsActive,
             .dataNotAllowed,
             .appTransportSecurityRequiresSecureConnection,
             .serverCertificateHasBadDate,
             .serverCertificateUntrusted,
             .serverCertificateHasUnknownRoot,
             .serverCertificateNotYetValid:
            return true
        default:
            return false
        }
    }

    static func refreshTransportFailure(_ error: Error) -> ProviderError {
        if let providerError = error as? ProviderError {
            return providerError
        }
        guard let urlError = error as? URLError else {
            return ProviderError(
                "oauth_network_error",
                "Codex OAuth refresh could not complete because of a network error."
            )
        }

        switch urlError.code {
        case .timedOut:
            return ProviderError(
                "oauth_network_timeout",
                "Codex OAuth refresh timed out. Check the network or proxy and try again."
            )
        case .notConnectedToInternet,
             .networkConnectionLost,
             .cannotConnectToHost,
             .cannotFindHost,
             .dnsLookupFailed:
            return ProviderError(
                "oauth_network_unavailable",
                "Codex OAuth could not reach the authentication service. Check the network or proxy."
            )
        default:
            return ProviderError(
                "oauth_network_error",
                "Codex OAuth refresh failed because of a network error."
            )
        }
    }

    /// Computes canonical lowercased `<home>/Library/Application Support/AIUsage/CLIProxyAPI/auth` roots once per scan.
    public static func resolvedLegacyCPAArchiveRoots(homeDirectory: String? = nil) -> Set<String> {
        let archiveSubpath = "Library/Application Support/AIUsage/CLIProxyAPI/auth"
        let homes = ([
            homeDirectory,
            ProcessInfo.processInfo.environment["HOME"],
            FileManager.default.homeDirectoryForCurrentUser.path
        ] as [String?])
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return Set(homes.map {
            canonicalPath(
                URL(fileURLWithPath: NSString(string: $0).expandingTildeInPath)
                    .appendingPathComponent(archiveSubpath, isDirectory: true)
                    .path
            ).lowercased()
        })
    }

    /// Returns `true` when `rawPath` resolves into, aliases via symlink, or sits beneath
    /// `<home>/Library/Application Support/AIUsage/CLIProxyAPI/auth`.
    public static func isLegacyCPAArchivePath(
        _ rawPath: String,
        homeDirectory: String? = nil,
        archiveRoots precomputedRoots: Set<String>? = nil
    ) -> Bool {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let expanded = NSString(string: trimmed).expandingTildeInPath
        let absoluteExpanded = expanded.hasPrefix("/")
            ? expanded
            : FileManager.default.currentDirectoryPath + "/" + expanded
        let archiveRoots = precomputedRoots ?? resolvedLegacyCPAArchiveRoots(homeDirectory: homeDirectory)
        guard !archiveRoots.isEmpty else { return false }

        func matchesRoot(_ path: String) -> Bool {
            let lower = path.lowercased()
            return archiveRoots.contains { root in lower == root || lower.hasPrefix(root + "/") }
        }

        func trimTrailingSlashes(_ path: String) -> String {
            var p = path
            while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
            return p
        }

        var cursorPath = trimTrailingSlashes(absoluteExpanded)
        while !cursorPath.isEmpty {
            var probePath = cursorPath
            var visited = Set<String>()
            for _ in 0..<16 {
                guard visited.insert(probePath).inserted else { break }
                if matchesRoot(canonicalPath(probePath)) { return true }
                guard let linkDest = try? FileManager.default.destinationOfSymbolicLink(atPath: probePath) else {
                    break
                }
                let parentDir = (probePath as NSString).deletingLastPathComponent
                let canonicalParent = parentDir.isEmpty ? "/" : canonicalPath(parentDir)
                let nextPath = linkDest.hasPrefix("/")
                    ? linkDest
                    : URL(fileURLWithPath: canonicalParent, isDirectory: true).appendingPathComponent(linkDest).path
                if matchesRoot(canonicalPath(nextPath)) { return true }
                probePath = trimTrailingSlashes(nextPath)
            }
            if cursorPath == "/" || cursorPath.isEmpty { break }
            let parent = trimTrailingSlashes((cursorPath as NSString).deletingLastPathComponent)
            if parent == cursorPath || parent.isEmpty || parent == "/.." { break }
            cursorPath = parent
        }
        return false
    }

    private static func canonicalPath(_ rawPath: String) -> String {
        let absoluteRaw = rawPath.hasPrefix("/")
            ? rawPath
            : FileManager.default.currentDirectoryPath + "/" + rawPath
        if let direct = realpath(absoluteRaw, nil) {
            defer { free(direct) }
            return String(cString: direct)
        }
        var currentPath = absoluteRaw
        while currentPath.count > 1 && currentPath.hasSuffix("/") { currentPath.removeLast() }
        var tail: [String] = []
        while !currentPath.isEmpty {
            if let pointer = realpath(currentPath, nil) {
                defer { free(pointer) }
                var components = String(cString: pointer).split(separator: "/").map(String.init)
                for component in tail.reversed() {
                    if component.isEmpty || component == "." { continue }
                    if component == ".." {
                        if !components.isEmpty { components.removeLast() }
                    } else {
                        components.append(component)
                    }
                }
                return "/" + components.joined(separator: "/")
            }
            if currentPath == "/" || currentPath.isEmpty { break }
            let last = (currentPath as NSString).lastPathComponent
            var parent = (currentPath as NSString).deletingLastPathComponent
            while parent.count > 1 && parent.hasSuffix("/") { parent.removeLast() }
            if parent == currentPath || parent.isEmpty || parent == "/.." { break }
            tail.append(last)
            currentPath = parent
        }
        var fallback: [String] = []
        for component in absoluteRaw.split(separator: "/") {
            let part = String(component)
            if part.isEmpty || part == "." { continue }
            if part == ".." {
                if !fallback.isEmpty { fallback.removeLast() }
            } else {
                fallback.append(part)
            }
        }
        return "/" + fallback.joined(separator: "/")
    }

    private static func normalized(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !value.isEmpty else {
            return nil
        }
        return value
    }

    static func tokenDigest(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    struct TokenFields: Equatable, Sendable {
        let access: String?
        let refresh: String?
        let id: String?
    }

    struct EffectiveAuthSelection {
        let isApiKeyMode: Bool
        let accessToken: String
        let refreshToken: String?
        let idToken: String?
        let flatIsNewer: Bool
        let groupsConflict: Bool
        let rootConflictsWithSelected: Bool
        let nestedContainerMetadataConflicts: Bool
        let primaryMatchesSecondary: Bool
        let borrowedRefreshFromSecondary: Bool
        let borrowedIdFromSecondary: Bool
        let idConflictsWithAccess: Bool
        let isWorkspaceSwitched: Bool
        let primary: TokenFields
        let secondary: TokenFields
        let nestedDict: [String: Any]
    }

    static let effectiveTokenFingerprintPrefix = "v2:"

    static func tokenFields(_ object: [String: Any]) -> TokenFields {
        TokenFields(
            access: nonEmptyString(object["access_token"]) ?? nonEmptyString(object["accessToken"]),
            refresh: nonEmptyString(object["refresh_token"]) ?? nonEmptyString(object["refreshToken"]),
            id: nonEmptyString(object["id_token"]) ?? nonEmptyString(object["idToken"])
        )
    }

    static func tokenGroupIdentity(
        _ group: TokenFields,
        container: [String: Any],
        root: [String: Any],
        includeRootEmail: Bool,
        allowRootAccountFallback: Bool = true,
        isFlatContainer: Bool = false,
        allowContainerAccount: Bool = true
    ) -> CodexAccountIdentity {
        let containerAcct = allowContainerAccount
            ? CodexAccountIdentity.explicitAccountId(in: container)
            : nil
        let rootAcct = allowRootAccountFallback ? CodexAccountIdentity.explicitAccountId(in: root) : nil
        var synthetic: [String: Any] = [:]
        if let acct = containerAcct ?? rootAcct {
            synthetic["account_id"] = acct
        }
        if includeRootEmail, let email = root["email"] {
            synthetic["email"] = email
        } else if !isFlatContainer, let email = container["email"] {
            synthetic["email"] = email
        }
        var tok: [String: Any] = [:]
        if let access = group.access { tok["access_token"] = access }
        if let refresh = group.refresh { tok["refresh_token"] = refresh }
        if let id = group.id { tok["id_token"] = id }
        if let acct = containerAcct { tok["account_id"] = acct }
        synthetic["tokens"] = tok
        return CodexAccountIdentity(authJSON: synthetic)
    }

    static func effectiveIdentity(
        from json: [String: Any],
        selection: EffectiveAuthSelection
    ) -> CodexAccountIdentity {
        let selectedContainer = selection.flatIsNewer ? json : selection.nestedDict
        let selectedGroup = TokenFields(
            access: selection.accessToken,
            refresh: selection.refreshToken,
            id: selection.idToken
        )
        let secondaryHasAny = selection.secondary.access != nil
            || selection.secondary.id != nil
            || selection.secondary.refresh != nil
        let selectedContainerConflicts = selection.flatIsNewer
            ? selection.rootConflictsWithSelected
            : selection.nestedContainerMetadataConflicts
        let allowSelectedContainerNativeUser = !selection.groupsConflict
            && !selection.idConflictsWithAccess
            && !selectedContainerConflicts
            && !selection.rootConflictsWithSelected
        let secondarySharesPrimaryTokenIdentity: Bool = {
            guard secondaryHasAny, !selection.primaryMatchesSecondary else { return true }
            let primaryPair = CodexAccountIdentity.tokenPairIdentities(selection.accessToken, selection.idToken)
            let primaryToken = CodexAccountIdentity(
                accountId: primaryPair.access.accountId ?? (selection.isWorkspaceSwitched ? nil : primaryPair.id.accountId),
                userId: primaryPair.access.userId ?? primaryPair.id.userId,
                email: primaryPair.access.email ?? primaryPair.id.email
            )
            let secondaryPair = CodexAccountIdentity.tokenPairIdentities(selection.secondary.access, selection.secondary.id)
            let secondaryToken = CodexAccountIdentity(
                accountId: secondaryPair.access.accountId ?? secondaryPair.id.accountId,
                userId: secondaryPair.access.userId ?? secondaryPair.id.userId,
                email: secondaryPair.access.email ?? secondaryPair.id.email
            )
            guard !primaryToken.conflicts(with: secondaryToken) else { return false }
            if let lu = primaryToken.userId, let ru = secondaryToken.userId, lu == ru { return true }
            if let le = primaryToken.email, let re = secondaryToken.email, le == re { return true }
            if let la = primaryToken.accountId, let ra = secondaryToken.accountId, la == ra { return true }
            return false
        }()
        let allowRootIdentityFallback = allowSelectedContainerNativeUser
            && (!secondaryHasAny || selection.primaryMatchesSecondary)
        let allowRootNativeUserFallback = allowSelectedContainerNativeUser
            && secondarySharesPrimaryTokenIdentity
        let base = tokenGroupIdentity(
            selectedGroup,
            container: selectedContainerConflicts ? [:] : selectedContainer,
            root: json,
            includeRootEmail: allowRootIdentityFallback,
            allowRootAccountFallback: allowRootIdentityFallback,
            isFlatContainer: selection.flatIsNewer,
            allowContainerAccount: !selectedContainerConflicts
        )
        let tokenNativeUser = CodexAccountIdentity.tokenIdentity(selection.idToken, includeSubjectFallback: false).userId
            ?? CodexAccountIdentity.tokenIdentity(selection.accessToken, includeSubjectFallback: false).userId
        let containerNativeUser = allowSelectedContainerNativeUser
            ? (nonEmptyString(selectedContainer["chatgpt_user_id"])
                ?? nonEmptyString(selectedContainer["user_id"]))
            : nil
        let rootNativeUser = allowRootNativeUserFallback
            ? (nonEmptyString(json["chatgpt_user_id"])
                ?? nonEmptyString(json["user_id"]))
            : nil
        return CodexAccountIdentity(
            accountId: base.accountId,
            userId: tokenNativeUser ?? containerNativeUser ?? rootNativeUser ?? base.userId,
            email: base.email
        )
    }

    static func effectiveExpiryRaw(
        container: [String: Any],
        root: [String: Any],
        isFlatGroup: Bool
    ) -> String? {
        let flatFields = tokenFields(root)
        let hasIndependentFlatGroup = !isFlatGroup
            && (flatFields.access != nil || flatFields.refresh != nil)
            && nonEmptyString(container["last_refresh"]) != nil
        return nonEmptyString(container["expired"])
            ?? (hasIndependentFlatGroup ? nil : nonEmptyString(root["expired"]))
    }

    static func groupNeedsRefresh(
        access: String?,
        container: [String: Any],
        root: [String: Any],
        isFlatGroup: Bool
    ) -> Bool {
        let groupLastRefreshKey = isFlatGroup ? "flat_last_refresh" : "last_refresh"
        let lastRefreshRaw = nonEmptyString(container[groupLastRefreshKey])
            ?? nonEmptyString(container["last_refresh"])
            ?? nonEmptyString(root["last_refresh"])
        let expiryRaw = effectiveExpiryRaw(container: container, root: root, isFlatGroup: isFlatGroup)
        let lastRefresh = lastRefreshRaw.flatMap(SharedFormatters.parseISO8601)
        let expiryDate = expiryRaw.flatMap(SharedFormatters.parseISO8601)
        var refreshNeeded: Bool
        if let expiryDate {
            refreshNeeded = expiryDate.timeIntervalSinceNow <= 300
        } else if let lastRefresh {
            refreshNeeded = Date().timeIntervalSince(lastRefresh) > 8 * 86400
        } else {
            refreshNeeded = true
        }
        if !refreshNeeded, let payload = CodexAccountIdentity.jwtPayload(access),
           let exp = (payload["exp"] as? NSNumber)?.doubleValue,
           Date(timeIntervalSince1970: exp).timeIntervalSinceNow <= 60 {
            refreshNeeded = true
        }
        return refreshNeeded
    }

    /// Mirrors `CodexProvider.loadCredentials` effective-token selection so guard fingerprinting
    /// and credential loading share one source of truth for usable credentials.
    static func resolveEffectiveAuthSelection(from json: [String: Any]) -> EffectiveAuthSelection? {
        if let apiKey = nonEmptyString(json["OPENAI_API_KEY"]) {
            let empty = TokenFields(access: nil, refresh: nil, id: nil)
            return EffectiveAuthSelection(
                isApiKeyMode: true,
                accessToken: apiKey,
                refreshToken: nil,
                idToken: nil,
                flatIsNewer: true,
                groupsConflict: false,
                rootConflictsWithSelected: false,
                nestedContainerMetadataConflicts: false,
                primaryMatchesSecondary: false,
                borrowedRefreshFromSecondary: false,
                borrowedIdFromSecondary: false,
                idConflictsWithAccess: false,
                isWorkspaceSwitched: false,
                primary: TokenFields(access: apiKey, refresh: nil, id: nil),
                secondary: empty,
                nestedDict: [:]
            )
        }

        let nestedDict = json["tokens"] as? [String: Any] ?? [:]
        let nested = tokenFields(nestedDict)
        let flat = tokenFields(json)
        let hasFlat = flat.access != nil || flat.id != nil
        let hasNested = nested.access != nil || nested.id != nil
        let hasFlatAny = hasFlat || flat.refresh != nil
        let hasNestedAny = hasNested || nested.refresh != nil
        let flatIsNewer: Bool
        if hasFlat && hasNested {
            flatIsNewer = CodexAccountIdentity.tokenIssuedAt(flat.access) >= CodexAccountIdentity.tokenIssuedAt(nested.access)
        } else {
            flatIsNewer = hasFlat
        }
        let primary = flatIsNewer ? flat : nested
        let secondary = flatIsNewer ? nested : flat

        let nestedExplicitIdentity = CodexAccountIdentity(
            accountId: CodexAccountIdentity.explicitAccountId(in: nestedDict),
            userId: nonEmptyString(nestedDict["chatgpt_user_id"]) ?? nonEmptyString(nestedDict["user_id"]),
            email: nonEmptyString(nestedDict["email"])
        )
        let nestedExplicitAccountId = CodexAccountIdentity.explicitAccountId(in: nestedDict)
        let nestedWorkspaceSwitched = CodexAccountIdentity.isWorkspaceSwitchedTokenPair(
            accessToken: nested.access,
            idToken: nested.id,
            explicitAccountId: nestedExplicitAccountId
        )
        let nestedPair = CodexAccountIdentity.tokenPairIdentities(nested.access, nested.id)
        let nestedAccessNative = CodexAccountIdentity.tokenIdentity(nested.access, includeSubjectFallback: false)
        let nestedIdNative = CodexAccountIdentity.tokenIdentity(nested.id, includeSubjectFallback: false)
        let nestedTokenOwnIdentity = CodexAccountIdentity(
            accountId: nestedPair.access.accountId ?? (nestedWorkspaceSwitched ? nil : nestedPair.id.accountId),
            userId: nestedPair.access.userId ?? nestedPair.id.userId,
            email: nestedPair.access.email ?? nestedPair.id.email
        )
        let nestedTokenOwnNativeIdentity = CodexAccountIdentity(
            accountId: nestedAccessNative.accountId ?? (nestedWorkspaceSwitched ? nil : nestedIdNative.accountId),
            userId: nestedAccessNative.userId ?? nestedIdNative.userId,
            email: nestedAccessNative.email ?? nestedIdNative.email
        )
        let nestedContainerMetadataConflicts = nestedExplicitIdentity.conflicts(with: nestedTokenOwnNativeIdentity)
        let nestedIdentity = tokenGroupIdentity(
            nested,
            container: nestedContainerMetadataConflicts ? [:] : nestedDict,
            root: json,
            includeRootEmail: !hasFlatAny && !nestedContainerMetadataConflicts,
            allowRootAccountFallback: !hasFlatAny && !nestedContainerMetadataConflicts
        )
        let flatExplicitIdentity = CodexAccountIdentity(
            accountId: CodexAccountIdentity.explicitAccountId(in: json),
            userId: nonEmptyString(json["chatgpt_user_id"]) ?? nonEmptyString(json["user_id"]),
            email: nonEmptyString(json["email"])
        )
        let flatExplicitAccountId = CodexAccountIdentity.explicitAccountId(in: json)
        let flatWorkspaceSwitched = CodexAccountIdentity.isWorkspaceSwitchedTokenPair(
            accessToken: flat.access,
            idToken: flat.id,
            explicitAccountId: flatExplicitAccountId
        )
        let flatPair = CodexAccountIdentity.tokenPairIdentities(flat.access, flat.id)
        let flatAccessNative = CodexAccountIdentity.tokenIdentity(flat.access, includeSubjectFallback: false)
        let flatIdNative = CodexAccountIdentity.tokenIdentity(flat.id, includeSubjectFallback: false)
        let flatTokenOwnIdentity = CodexAccountIdentity(
            accountId: flatPair.access.accountId ?? (flatWorkspaceSwitched ? nil : flatPair.id.accountId),
            userId: flatPair.access.userId ?? flatPair.id.userId,
            email: flatPair.access.email ?? flatPair.id.email
        )
        let flatTokenOwnNativeIdentity = CodexAccountIdentity(
            accountId: flatAccessNative.accountId ?? (flatWorkspaceSwitched ? nil : flatIdNative.accountId),
            userId: flatAccessNative.userId ?? flatIdNative.userId,
            email: flatAccessNative.email ?? flatIdNative.email
        )
        let flatRootMetadataConflicts = flatExplicitIdentity.conflicts(with: flatTokenOwnNativeIdentity)
        let flatIdentity = tokenGroupIdentity(
            flat,
            container: json,
            root: json,
            includeRootEmail: !hasNestedAny && !flatRootMetadataConflicts,
            allowRootAccountFallback: !flatRootMetadataConflicts,
            isFlatContainer: true,
            allowContainerAccount: !flatRootMetadataConflicts
        )
        let primaryIdentity = flatIsNewer ? flatIdentity : nestedIdentity
        let secondaryIdentity = flatIsNewer ? nestedIdentity : flatIdentity
        let secondaryExplicitIdentity = flatIsNewer ? nestedExplicitIdentity : flatExplicitIdentity
        let secondaryContainer = flatIsNewer ? nestedDict : json
        let secondaryExplicitAccountId = CodexAccountIdentity.explicitAccountId(in: secondaryContainer)
        let secondaryWorkspaceSwitched = CodexAccountIdentity.isWorkspaceSwitchedTokenPair(
            accessToken: secondary.access,
            idToken: secondary.id,
            explicitAccountId: secondaryExplicitAccountId
        )
        let secondaryPair = CodexAccountIdentity.tokenPairIdentities(secondary.access, secondary.id)
        let secondaryContainerMetadataConflicts = flatIsNewer
            ? nestedContainerMetadataConflicts
            : flatRootMetadataConflicts
        let secondarySwitchedIdUserEmail = CodexAccountIdentity(
            accountId: nil,
            userId: secondaryPair.id.userId,
            email: secondaryPair.id.email
        )
        let secondaryHasInternalConflict = secondary.access != nil
            && secondary.id != nil
            && ((secondaryPair.access.conflicts(with: secondaryPair.id)
                && !secondaryWorkspaceSwitched)
                || legacySubjectsConflict(lhsAccess: secondary.access, lhsId: nil, rhsAccess: secondary.id, rhsId: nil))
        let secondaryTokensConflictPrimary = secondaryPair.access.conflicts(with: primaryIdentity)
            || (secondaryWorkspaceSwitched
                ? secondarySwitchedIdUserEmail.conflicts(with: primaryIdentity)
                : secondaryPair.id.conflicts(with: primaryIdentity))
        let secondaryAccessNative = CodexAccountIdentity.tokenIdentity(secondary.access, includeSubjectFallback: false)
        let secondaryIdNative = CodexAccountIdentity.tokenIdentity(secondary.id, includeSubjectFallback: false)
        let secondarySwitchedIdNativeUserEmail = CodexAccountIdentity(
            accountId: nil,
            userId: secondaryIdNative.userId,
            email: secondaryIdNative.email
        )
        let secondaryTokensConflictExplicit = secondaryAccessNative.conflicts(with: secondaryExplicitIdentity)
            || (secondaryWorkspaceSwitched
                ? secondarySwitchedIdNativeUserEmail.conflicts(with: secondaryExplicitIdentity)
                : secondaryIdNative.conflicts(with: secondaryExplicitIdentity))
        let secondaryIsUnusableDonor = secondaryHasInternalConflict
            || secondaryContainerMetadataConflicts
            || secondaryTokensConflictPrimary
            || secondaryTokensConflictExplicit
        let explicitContainersConflict = flatIsNewer
            ? (!flatRootMetadataConflicts && nestedExplicitIdentity.conflicts(with: flatExplicitIdentity))
            : (!nestedContainerMetadataConflicts && flatExplicitIdentity.conflicts(with: nestedExplicitIdentity))
        let flatIdentityNativeOnly = CodexAccountIdentity(
            accountId: flatIdentity.accountId,
            userId: flatTokenOwnNativeIdentity.userId,
            email: flatIdentity.email
        )
        let nestedIdentityNativeOnly = CodexAccountIdentity(
            accountId: nestedIdentity.accountId,
            userId: nestedTokenOwnNativeIdentity.userId,
            email: nestedIdentity.email
        )
        let groupsConflict = (hasFlatAny && hasNestedAny && (
            nestedIdentity.conflicts(with: flatIdentity)
            || legacySubjectsConflict(lhsAccess: flat.access, lhsId: flat.id, rhsAccess: nested.access, rhsId: nested.id)
            || (flatIsNewer
                ? nestedExplicitIdentity.conflicts(with: flatIdentityNativeOnly)
                : flatExplicitIdentity.conflicts(with: nestedIdentityNativeOnly))
            || explicitContainersConflict
            || secondaryTokensConflictPrimary
        ))
        let nestedOwnIdentity = tokenGroupIdentity(
            nested,
            container: nestedDict,
            root: json,
            includeRootEmail: false,
            allowRootAccountFallback: false
        )
        let nestedAccessIdentity = CodexAccountIdentity.tokenIdentity(nested.access, includeSubjectFallback: false)
        let nestedSwitchedTokenPairNativeIdentity = CodexAccountIdentity(
            accountId: nestedAccessNative.accountId,
            userId: nestedAccessNative.userId ?? nestedIdNative.userId,
            email: nestedAccessNative.email ?? nestedIdNative.email
        )
        let nestedOwnNativeIdentity = CodexAccountIdentity(
            accountId: nestedOwnIdentity.accountId,
            userId: nestedAccessNative.userId ?? nestedIdNative.userId,
            email: nestedOwnIdentity.email
        )
        let rootConflictsWithSelected = flatIsNewer
            ? flatRootMetadataConflicts
            : (flatExplicitIdentity.conflicts(with: nestedOwnNativeIdentity)
                || flatExplicitIdentity.conflicts(with: nestedAccessIdentity)
                || flatExplicitIdentity.conflicts(with: nestedSwitchedTokenPairNativeIdentity)
                || (!nestedContainerMetadataConflicts && flatExplicitIdentity.conflicts(with: nestedExplicitIdentity)))
        let secondaryHasTokens = secondary.access != nil || secondary.id != nil
        let secondaryTokenDerivedIdentity = CodexAccountIdentity(
            accountId: secondaryPair.access.accountId
                ?? (secondaryWorkspaceSwitched ? nil : secondaryPair.id.accountId),
            userId: secondaryPair.access.userId ?? secondaryPair.id.userId,
            email: secondaryPair.access.email ?? secondaryPair.id.email
        )
        let primaryHasTokens = primary.access != nil || primary.id != nil
        let primaryTokenDerivedIdentity = flatIsNewer ? flatTokenOwnIdentity : nestedTokenOwnIdentity
        let primaryDonorMatchIdentity = primaryHasTokens ? primaryTokenDerivedIdentity : primaryIdentity
        let primaryMatchesSecondary = !secondaryIsUnusableDonor && (
            secondaryHasTokens
                ? secondaryTokenDerivedIdentity.matches(primaryDonorMatchIdentity)
                : secondaryExplicitIdentity.matches(primaryDonorMatchIdentity)
        )

        guard let accessToken = primary.access ?? (groupsConflict ? nil : secondary.access) else {
            return nil
        }

        let canBorrowSecondary = !groupsConflict
            && !secondaryIsUnusableDonor
            && primaryMatchesSecondary
            && !primaryIdentity.conflicts(with: secondaryIdentity)
            && !primaryIdentity.conflicts(with: secondaryExplicitIdentity)
        let borrowedRefreshFromSecondary = primary.refresh == nil && canBorrowSecondary && secondary.refresh != nil
        let refreshToken = primary.refresh ?? (canBorrowSecondary ? secondary.refresh : nil)
        let selectedContainer = flatIsNewer ? json : nestedDict
        let selectedContainerConflicts = flatIsNewer
            ? rootConflictsWithSelected
            : nestedContainerMetadataConflicts
        let selectedExplicitAccountId = selectedContainerConflicts
            ? nil
            : (CodexAccountIdentity.explicitAccountId(in: selectedContainer)
                ?? (!groupsConflict && !rootConflictsWithSelected && !(hasFlatAny && hasNestedAny)
                    ? CodexAccountIdentity.explicitAccountId(in: json)
                    : nil))
        let borrowedIdCandidate: String? = {
            guard primary.id == nil, canBorrowSecondary, let secId = secondary.id else { return nil }
            let borrowedPair = CodexAccountIdentity.tokenPairIdentities(accessToken, secId)
            let borrowedSwitched = CodexAccountIdentity.isWorkspaceSwitchedTokenPair(
                accessToken: accessToken,
                idToken: secId,
                explicitAccountId: selectedExplicitAccountId
            )
            if (borrowedPair.access.conflicts(with: borrowedPair.id) && !borrowedSwitched)
                || legacySubjectsConflict(lhsAccess: accessToken, lhsId: nil, rhsAccess: secId, rhsId: nil) {
                return nil
            }
            return secId
        }()
        let candidateIdToken = primary.id ?? borrowedIdCandidate
        let isWorkspaceSwitched = CodexAccountIdentity.isWorkspaceSwitchedTokenPair(
            accessToken: accessToken,
            idToken: candidateIdToken,
            explicitAccountId: selectedExplicitAccountId
        )
        let primaryIdentities = CodexAccountIdentity.tokenPairIdentities(accessToken, candidateIdToken)
        let idConflictsWithAccess = candidateIdToken != nil
            && ((primaryIdentities.access.conflicts(with: primaryIdentities.id)
                && !isWorkspaceSwitched)
                || legacySubjectsConflict(lhsAccess: accessToken, lhsId: nil, rhsAccess: candidateIdToken, rhsId: nil))
        let idToken = idConflictsWithAccess ? nil : candidateIdToken

        return EffectiveAuthSelection(
            isApiKeyMode: false,
            accessToken: accessToken,
            refreshToken: refreshToken,
            idToken: idToken,
            flatIsNewer: flatIsNewer,
            groupsConflict: groupsConflict,
            rootConflictsWithSelected: rootConflictsWithSelected,
            nestedContainerMetadataConflicts: nestedContainerMetadataConflicts,
            primaryMatchesSecondary: primaryMatchesSecondary,
            borrowedRefreshFromSecondary: borrowedRefreshFromSecondary,
            borrowedIdFromSecondary: primary.id == nil && borrowedIdCandidate != nil && !idConflictsWithAccess,
            idConflictsWithAccess: idConflictsWithAccess,
            isWorkspaceSwitched: isWorkspaceSwitched,
            primary: primary,
            secondary: secondary,
            nestedDict: nestedDict
        )
    }

    static func resolveEffectiveAuthSelection(from data: Data?) -> EffectiveAuthSelection? {
        guard let data,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return resolveEffectiveAuthSelection(from: json)
    }

    private static func sha256JSONArrayHex(_ fields: [String]) -> String? {
        guard let encoded = try? JSONSerialization.data(withJSONObject: fields) else {
            return nil
        }
        return SHA256.hash(data: encoded).map { String(format: "%02x", $0) }.joined()
    }

    static func effectiveTokenFingerprint(for selection: EffectiveAuthSelection) -> String? {
        let fields: [String] = selection.isApiKeyMode
            ? ["api_key", selection.accessToken]
            : ["oauth", selection.accessToken, selection.refreshToken ?? ""]
        guard let digest = sha256JSONArrayHex(fields) else { return nil }
        return "\(effectiveTokenFingerprintPrefix)\(digest)"
    }

    /// Digests the effective auth credential material actually selected by `CodexProvider`
    /// (`OPENAI_API_KEY` or resolved `access_token` + `refresh_token`), ignoring layout moves
    /// (nested `tokens` vs top-level flat), metadata, timestamps, and partial unauthenticated JSON.
    static func credentialTokenFingerprint(data: Data?) -> String? {
        guard let selection = resolveEffectiveAuthSelection(from: data) else {
            return nil
        }
        return effectiveTokenFingerprint(for: selection)
    }

    /// Legacy pre-v2 positional 7-field digest retained strictly for verifying persisted stops
    /// written before canonical `"v2:"` effective-token fingerprinting.
    static func legacyPositionalTokenFingerprint(data: Data?) -> String? {
        guard let data,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let tokens = json["tokens"] as? [String: Any] ?? [:]
        let fields: [String] = [
            nonEmptyString(json["OPENAI_API_KEY"]) ?? "",
            nonEmptyString(json["access_token"]) ?? nonEmptyString(json["accessToken"]) ?? "",
            nonEmptyString(json["refresh_token"]) ?? nonEmptyString(json["refreshToken"]) ?? "",
            nonEmptyString(json["id_token"]) ?? nonEmptyString(json["idToken"]) ?? "",
            nonEmptyString(tokens["access_token"]) ?? nonEmptyString(tokens["accessToken"]) ?? "",
            nonEmptyString(tokens["refresh_token"]) ?? nonEmptyString(tokens["refreshToken"]) ?? "",
            nonEmptyString(tokens["id_token"]) ?? nonEmptyString(tokens["idToken"]) ?? ""
        ]
        guard fields.contains(where: { !$0.isEmpty }) else { return nil }
        return sha256JSONArrayHex(fields)
    }

    private static func legacyPositionalTokenFingerprints(
        rawData: Data,
        selection: EffectiveAuthSelection
    ) -> Set<String> {
        var candidates = Set<String>()
        if let rawLegacy = legacyPositionalTokenFingerprint(data: rawData) {
            candidates.insert(rawLegacy)
        }
        if selection.isApiKeyMode {
            if let digest = sha256JSONArrayHex([selection.accessToken, "", "", "", "", "", ""]) {
                candidates.insert(digest)
            }
            return candidates
        }
        let access = selection.accessToken
        let refresh = selection.refreshToken ?? ""
        let idVariants: [String] = {
            if let id = selection.idToken, !id.isEmpty {
                return [id, ""]
            }
            return [""]
        }()
        for id in idVariants {
            if let nestedOnly = sha256JSONArrayHex(["", "", "", "", access, refresh, id]) {
                candidates.insert(nestedOnly)
            }
            if let flatOnly = sha256JSONArrayHex(["", access, refresh, id, "", "", ""]) {
                candidates.insert(flatOnly)
            }
            if let dual = sha256JSONArrayHex(["", access, refresh, id, access, refresh, id]) {
                candidates.insert(dual)
            }
        }
        return candidates
    }

    static func selectionMatchesFingerprint(
        _ selection: EffectiveAuthSelection,
        rawData: Data,
        expectedFingerprint: String
    ) -> Bool {
        if expectedFingerprint.hasPrefix(effectiveTokenFingerprintPrefix) {
            return effectiveTokenFingerprint(for: selection) == expectedFingerprint
        }
        if expectedFingerprint.contains(":") {
            return false
        }
        return legacyPositionalTokenFingerprints(rawData: rawData, selection: selection)
            .contains(expectedFingerprint)
    }

    static func credentialDataMatchesFingerprint(
        _ data: Data?,
        expectedFingerprint: String
    ) -> Bool {
        guard let data,
              let selection = resolveEffectiveAuthSelection(from: data) else {
            return false
        }
        return selectionMatchesFingerprint(selection, rawData: data, expectedFingerprint: expectedFingerprint)
    }

    private static func oauthErrorDetails(from data: Data) -> (code: String?, description: String?) {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return (nil, nil)
        }

        if let code = object["error"] as? String {
            return (code, object["error_description"] as? String ?? object["message"] as? String)
        }
        if let nested = object["error"] as? [String: Any] {
            return (
                nested["code"] as? String ?? nested["type"] as? String,
                nested["message"] as? String ?? object["error_description"] as? String
            )
        }
        if let detail = object["detail"] as? [String: Any] {
            return (
                detail["code"] as? String ?? detail["type"] as? String,
                detail["message"] as? String
            )
        }
        if let detailCode = object["detail"] as? String {
            return (detailCode, nil)
        }
        return (nil, object["error_description"] as? String ?? object["message"] as? String)
    }
}

/// Durable, non-secret (SHA-256 digest only) OAuth refresh replay guard stored under
/// `~/Library/Application Support/AIUsage/codex-refresh-guard.json` (mode `0600` in `0700` dir),
/// isolated from quota caches so clearing quota snapshots or restarting the app never loses
/// protection for rotated-but-unpersisted or post-dispatch-ambiguous refresh chains.
enum CodexRefreshGuardStore {
    struct BurnedChainRecord: Codable, Hashable, Sendable {
        var refreshTokenDigest: String
        var accessTokenDigest: String
        var accessTokenIssuedAt: Double?

        enum CodingKeys: String, CodingKey {
            case refreshTokenDigest
            case accessTokenDigest
            case accessTokenIssuedAt
        }

        init(
            refreshTokenDigest: String,
            accessTokenDigest: String,
            accessTokenIssuedAt: Double? = nil
        ) {
            self.refreshTokenDigest = refreshTokenDigest
            self.accessTokenDigest = accessTokenDigest
            self.accessTokenIssuedAt = accessTokenIssuedAt
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            refreshTokenDigest = try c.decode(String.self, forKey: .refreshTokenDigest)
            accessTokenDigest = try c.decode(String.self, forKey: .accessTokenDigest)
            accessTokenIssuedAt = try c.decodeIfPresent(Double.self, forKey: .accessTokenIssuedAt)
        }

        static func == (lhs: BurnedChainRecord, rhs: BurnedChainRecord) -> Bool {
            lhs.refreshTokenDigest == rhs.refreshTokenDigest
                && lhs.accessTokenDigest == rhs.accessTokenDigest
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(refreshTokenDigest)
            hasher.combine(accessTokenDigest)
        }
    }

    /// Packed binary table of exact 128-bit SHA-256 digest prefixes plus issued-at floor (40 bytes/entry).
    /// Zero false positives up to `maxArchivedExactChainsPerIdentity` (1024 entries = 40 KB raw).
    struct ArchivedExactChainTable: Codable, Equatable, Sendable {
        static let digestByteCount = 16
        static let recordByteCount = 40 // 16B rt16 + 16B at16 + 8B little-endian Double bits
        static let zeroDigest16 = Data(repeating: 0, count: digestByteCount)

        var data: Data

        init(data: Data = Data()) {
            self.data = data
        }

        var count: Int {
            data.count / Self.recordByteCount
        }

        var isValid: Bool {
            data.count % Self.recordByteCount == 0
                && count <= CodexRefreshGuardStore.maxArchivedExactChainsPerIdentity
        }

        static func digest16(fromHex hex: String) -> Data? {
            let chars = Array(hex.utf8)
            guard chars.count >= digestByteCount * 2 else { return nil }
            var out = Data(capacity: digestByteCount)
            func nibble(_ byte: UInt8) -> UInt8? {
                switch byte {
                case 48...57: return byte - 48
                case 65...70: return byte - 55
                case 97...102: return byte - 87
                default: return nil
                }
            }
            for i in 0..<digestByteCount {
                guard let hi = nibble(chars[i * 2]), let lo = nibble(chars[i * 2 + 1]) else {
                    return nil
                }
                out.append((hi << 4) | lo)
            }
            return out
        }

        private static func encodeDoubleLE(_ value: Double) -> Data {
            var bits = value.bitPattern.littleEndian
            return withUnsafeBytes(of: &bits) { Data($0) }
        }

        private static func decodeDoubleLE(_ slice: Data.SubSequence) -> Double {
            var bits: UInt64 = 0
            _ = withUnsafeMutableBytes(of: &bits) { slice.copyBytes(to: $0) }
            return Double(bitPattern: UInt64(littleEndian: bits))
        }

        func matchesExactPair(_ chain: BurnedChainRecord) -> Bool {
            let rtOpt = Self.digest16(fromHex: chain.refreshTokenDigest)
            let atOpt = Self.digest16(fromHex: chain.accessTokenDigest)
            guard (rtOpt != nil || atOpt != nil),
                  data.count >= Self.recordByteCount else {
                return false
            }
            let rt16 = rtOpt ?? Self.zeroDigest16
            let at16 = atOpt ?? Self.zeroDigest16
            var offset = 0
            while offset + Self.recordByteCount <= data.count {
                if data[offset..<(offset + 16)] == rt16 && data[(offset + 16)..<(offset + 32)] == at16 {
                    return true
                }
                offset += Self.recordByteCount
            }
            return false
        }

        func matches(accessDigest: String?, refreshDigest: String?) -> Bool {
            let at16 = accessDigest.flatMap(Self.digest16(fromHex:)).flatMap { $0 == Self.zeroDigest16 ? nil : $0 }
            let rt16 = refreshDigest.flatMap(Self.digest16(fromHex:)).flatMap { $0 == Self.zeroDigest16 ? nil : $0 }
            guard (at16 != nil || rt16 != nil), data.count >= Self.recordByteCount else {
                return false
            }
            var offset = 0
            while offset + Self.recordByteCount <= data.count {
                if let rt16, data[offset..<(offset + 16)] == rt16 {
                    return true
                }
                if let at16, data[(offset + 16)..<(offset + 32)] == at16 {
                    return true
                }
                offset += Self.recordByteCount
            }
            return false
        }

        mutating func append(_ record: BurnedChainRecord, fallbackIssuedAt: Double) {
            guard !matchesExactPair(record) else { return }
            let rtOpt = Self.digest16(fromHex: record.refreshTokenDigest)
            let atOpt = Self.digest16(fromHex: record.accessTokenDigest)
            let rt16 = rtOpt ?? Self.zeroDigest16
            let at16 = atOpt ?? Self.zeroDigest16
            let issuedAt = atOpt != nil
                ? ((record.accessTokenIssuedAt.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }) ?? fallbackIssuedAt)
                : 0
            data.append(rt16)
            data.append(at16)
            data.append(Self.encodeDoubleLE(issuedAt))
        }

        mutating func popOldest(_ requestedCount: Int) -> [(rt16: Data, at16: Data, issuedAt: Double)] {
            let actual = min(max(0, requestedCount), count)
            guard actual > 0 else { return [] }
            var popped: [(rt16: Data, at16: Data, issuedAt: Double)] = []
            popped.reserveCapacity(actual)
            for i in 0..<actual {
                let offset = i * Self.recordByteCount
                let rt16 = Data(data[offset..<(offset + 16)])
                let at16 = Data(data[(offset + 16)..<(offset + 32)])
                let issuedAt = Self.decodeDoubleLE(data[(offset + 32)..<(offset + 40)])
                popped.append((rt16: rt16, at16: at16, issuedAt: issuedAt))
            }
            // Materialize a zero-based Data buffer; Data.removeFirst() shifts startIndex and traps offset-0 reads.
            data = Data(data.dropFirst(actual * Self.recordByteCount))
            return popped
        }
    }

    /// Fixed-size (2 KB = 16384 bits, 6 SHA-256 probes) overflow Bloom filter populated ONLY when
    /// exact archive compaction occurs past `maxBurnedChainsPerIdentity + maxArchivedExactChainsPerIdentity`.
    /// 0% false negatives; verified read-only GET reconnect can recover access-domain false positives,
    /// while refresh-domain hits always stay fail-closed (GET never validates a refresh token).
    struct BurnedChainBloomFilter: Codable, Equatable, Sendable {
        static let byteCount = 2048
        static let bitCount = byteCount * 8
        static let probeCount = 6
        static let refreshDomain: UInt8 = 0x01
        static let accessDomain: UInt8 = 0x02

        var bits: Data

        init() {
            self.bits = Data(repeating: 0, count: Self.byteCount)
        }

        var isValid: Bool {
            bits.count == Self.byteCount
        }

        private static func probeIndices(domain: UInt8, digest16: Data) -> [Int] {
            var input = Data(capacity: 1 + digest16.count)
            input.append(domain)
            input.append(digest16)
            let hash = Array(SHA256.hash(data: input))
            var indices: [Int] = []
            indices.reserveCapacity(probeCount)
            for i in 0..<probeCount {
                let word = (Int(hash[i * 2]) << 8) | Int(hash[i * 2 + 1])
                indices.append(word & (bitCount - 1))
            }
            return indices
        }

        mutating func insert(domain: UInt8, digest16: Data) {
            guard isValid, digest16.count == ArchivedExactChainTable.digestByteCount else { return }
            for bit in Self.probeIndices(domain: domain, digest16: digest16) {
                bits[bit >> 3] |= UInt8(1 << (bit & 7))
            }
        }

        func mightContain(domain: UInt8, digestHex: String) -> Bool {
            guard isValid, let digest16 = ArchivedExactChainTable.digest16(fromHex: digestHex) else {
                return false
            }
            for bit in Self.probeIndices(domain: domain, digest16: digest16) {
                if (bits[bit >> 3] & UInt8(1 << (bit & 7))) == 0 {
                    return false
                }
            }
            return true
        }
    }

    struct UnpersistedStopRecord: Codable, Equatable, Sendable {
        var consumedPath: String
        var consumedTokenFingerprint: String
        var credentialTokenFingerprints: [String]
        var errorCode: String
        var errorMessage: String
        var suppressCacheProjection: Bool
    }

    enum UnpersistedStopMatch: Equatable, Sendable {
        case matched
        case consumedFileChanged
        case distinctCredentialChanged
    }

    enum ConsumedFileChangeStatus: Equatable, Sendable {
        case unchangedOrInadmissible
        case pendingVerifiedRecovery
        case confirmedAdmissible
    }

    struct DispatchRecordResult: Equatable, Sendable {
        let wasPreviouslyBurned: Bool
        let wasVerifiedRecovery: Bool
        let removedSameAccessVerifiedChains: [BurnedChainRecord]

        init(
            wasPreviouslyBurned: Bool,
            wasVerifiedRecovery: Bool,
            removedSameAccessVerifiedChains: [BurnedChainRecord] = []
        ) {
            self.wasPreviouslyBurned = wasPreviouslyBurned
            self.wasVerifiedRecovery = wasVerifiedRecovery
            self.removedSameAccessVerifiedChains = removedSameAccessVerifiedChains
        }
    }

    struct Entry: Codable, Equatable, Sendable {
        var burnedChains: [BurnedChainRecord] = []
        var unpersistedStops: [UnpersistedStopRecord] = []
        var archivedExactChains: ArchivedExactChainTable?
        var overflowFilter: BurnedChainBloomFilter?
        var overflowEvictedCount: Int = 0
        var compactedIssuedAtFloor: Double?
        var capacityExceeded: Bool = false
        var verifiedRecoveryChains: [BurnedChainRecord] = []

        /// Compatibility accessor for callers expecting a single stop.
        var unpersistedStop: UnpersistedStopRecord? {
            get { unpersistedStops.last }
            set {
                if let newValue {
                    unpersistedStops = [newValue]
                } else {
                    unpersistedStops = []
                }
            }
        }

        enum CodingKeys: String, CodingKey {
            case burnedChains
            case unpersistedStop
            case unpersistedStops
            case archivedExactChains
            case overflowFilter
            case overflowEvictedCount
            case compactedIssuedAtFloor
            case capacityExceeded
            case verifiedRecoveryChains
        }

        init(
            burnedChains: [BurnedChainRecord] = [],
            unpersistedStop: UnpersistedStopRecord? = nil,
            unpersistedStops: [UnpersistedStopRecord] = [],
            archivedExactChains: ArchivedExactChainTable? = nil,
            overflowFilter: BurnedChainBloomFilter? = nil,
            overflowEvictedCount: Int = 0,
            compactedIssuedAtFloor: Double? = nil,
            capacityExceeded: Bool = false,
            verifiedRecoveryChains: [BurnedChainRecord] = []
        ) {
            self.burnedChains = burnedChains
            var mergedStops = unpersistedStops
            if let unpersistedStop,
               !mergedStops.contains(where: {
                   CodexRefreshGuardStore.sameStopKey(
                       $0,
                       consumedPath: unpersistedStop.consumedPath,
                       consumedTokenFingerprint: unpersistedStop.consumedTokenFingerprint
                   )
               }) {
                mergedStops.append(unpersistedStop)
            }
            self.unpersistedStops = mergedStops
            self.archivedExactChains = archivedExactChains
            self.overflowFilter = overflowFilter
            self.overflowEvictedCount = overflowEvictedCount
            self.compactedIssuedAtFloor = compactedIssuedAtFloor
            self.capacityExceeded = capacityExceeded
            self.verifiedRecoveryChains = verifiedRecoveryChains
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            burnedChains = try c.decodeIfPresent([BurnedChainRecord].self, forKey: .burnedChains) ?? []
            var stops = try c.decodeIfPresent([UnpersistedStopRecord].self, forKey: .unpersistedStops) ?? []
            if let legacyStop = try c.decodeIfPresent(UnpersistedStopRecord.self, forKey: .unpersistedStop),
               !stops.contains(where: {
                   CodexRefreshGuardStore.sameStopKey(
                       $0,
                       consumedPath: legacyStop.consumedPath,
                       consumedTokenFingerprint: legacyStop.consumedTokenFingerprint
                   )
               }) {
                stops.append(legacyStop)
            }
            unpersistedStops = stops
            archivedExactChains = try c.decodeIfPresent(ArchivedExactChainTable.self, forKey: .archivedExactChains)
            overflowFilter = try c.decodeIfPresent(BurnedChainBloomFilter.self, forKey: .overflowFilter)
            overflowEvictedCount = try c.decodeIfPresent(Int.self, forKey: .overflowEvictedCount) ?? 0
            compactedIssuedAtFloor = try c.decodeIfPresent(Double.self, forKey: .compactedIssuedAtFloor)
            capacityExceeded = try c.decodeIfPresent(Bool.self, forKey: .capacityExceeded) ?? false
            verifiedRecoveryChains = try c.decodeIfPresent([BurnedChainRecord].self, forKey: .verifiedRecoveryChains) ?? []
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(burnedChains, forKey: .burnedChains)
            if !unpersistedStops.isEmpty {
                try c.encode(unpersistedStops, forKey: .unpersistedStops)
            }
            try c.encodeIfPresent(archivedExactChains, forKey: .archivedExactChains)
            try c.encodeIfPresent(overflowFilter, forKey: .overflowFilter)
            try c.encode(overflowEvictedCount, forKey: .overflowEvictedCount)
            try c.encodeIfPresent(compactedIssuedAtFloor, forKey: .compactedIssuedAtFloor)
            try c.encode(capacityExceeded, forKey: .capacityExceeded)
            try c.encode(verifiedRecoveryChains, forKey: .verifiedRecoveryChains)
        }

        var exactArchivedCount: Int {
            archivedExactChains?.count ?? 0
        }

        var isCapacityExceeded: Bool {
            capacityExceeded
        }

        var isEmpty: Bool {
            unpersistedStops.isEmpty
                && burnedChains.isEmpty
                && exactArchivedCount == 0
                && overflowEvictedCount == 0
                && overflowFilter == nil
                && compactedIssuedAtFloor == nil
                && !capacityExceeded
                && verifiedRecoveryChains.isEmpty
        }

        func evaluateUnpersistedStops(
            credentialPath: String?,
            currentData: Data? = nil,
            requirePublishedForCacheProjection: Bool = false,
            guardDocument: Document? = nil,
            allowPendingVerifiedRecoveryPassThrough: Bool = false
        ) -> (matched: UnpersistedStopRecord?, staleStops: [UnpersistedStopRecord]) {
            var staleStops: [UnpersistedStopRecord] = []
            var matched: UnpersistedStopRecord?
            let normalizedCredPath = credentialPath.map { AccountCredentialStore.normalizedAuthFilePath($0) }
            for stop in unpersistedStops {
                switch CodexRefreshGuardStore.matchUnpersistedStop(
                    stop,
                    credentialPath: credentialPath,
                    currentData: currentData,
                    burnedEntry: self,
                    guardDocument: guardDocument,
                    allowPendingVerifiedRecoveryPassThrough: allowPendingVerifiedRecoveryPassThrough
                ) {
                case .matched:
                    if requirePublishedForCacheProjection && stop.suppressCacheProjection {
                        continue
                    }
                    if let currentBest = matched {
                        let stopDirectPath = normalizedCredPath != nil
                            && AccountCredentialStore.normalizedAuthFilePath(stop.consumedPath) == normalizedCredPath
                        let bestDirectPath = normalizedCredPath != nil
                            && AccountCredentialStore.normalizedAuthFilePath(currentBest.consumedPath) == normalizedCredPath
                        if (stopDirectPath && !bestDirectPath)
                            || (stopDirectPath == bestDirectPath && !stop.suppressCacheProjection && currentBest.suppressCacheProjection) {
                            matched = stop
                        }
                    } else {
                        matched = stop
                    }
                case .consumedFileChanged:
                    staleStops.append(stop)
                case .distinctCredentialChanged:
                    break
                }
            }
            return (matched, staleStops)
        }

        func isVerifiedRecovery(accessDigest: String?, refreshDigest: String?) -> Bool {
            guard !verifiedRecoveryChains.isEmpty else { return false }
            // Read-only GET recovery proves only access_token; never exempt a refresh_token hitting overflowFilter
            // or a credential older than `compactedIssuedAtFloor`.
            if let refreshDigest, !refreshDigest.isEmpty,
               matchesOverflowFilter(accessDigest: nil, refreshDigest: refreshDigest) {
                return false
            }
            if let accessDigest, let refreshDigest, !refreshDigest.isEmpty {
                return verifiedRecoveryChains.contains {
                    $0.accessTokenDigest == accessDigest
                        && $0.refreshTokenDigest == refreshDigest
                        && !matchesCompactedFloor(accessIssuedAt: $0.accessTokenIssuedAt)
                }
            }
            if let accessDigest {
                return verifiedRecoveryChains.contains {
                    $0.accessTokenDigest == accessDigest
                        && $0.refreshTokenDigest.isEmpty
                        && !matchesCompactedFloor(accessIssuedAt: $0.accessTokenIssuedAt)
                }
            }
            return false
        }

        func matchesExactBurned(accessDigest: String?, refreshDigest: String?) -> Bool {
            if burnedChains.contains(where: {
                (accessDigest != nil && !accessDigest!.isEmpty && !$0.accessTokenDigest.isEmpty && $0.accessTokenDigest == accessDigest)
                    || (refreshDigest != nil && !refreshDigest!.isEmpty && !$0.refreshTokenDigest.isEmpty && $0.refreshTokenDigest == refreshDigest)
            }) {
                return true
            }
            return archivedExactChains?.matches(accessDigest: accessDigest, refreshDigest: refreshDigest) ?? false
        }

        func matchesOverflowFilter(accessDigest: String?, refreshDigest: String?) -> Bool {
            guard let overflowFilter else { return false }
            if let accessDigest, !accessDigest.isEmpty,
               overflowFilter.mightContain(domain: BurnedChainBloomFilter.accessDomain, digestHex: accessDigest) {
                return true
            }
            if let refreshDigest, !refreshDigest.isEmpty,
               overflowFilter.mightContain(domain: BurnedChainBloomFilter.refreshDomain, digestHex: refreshDigest) {
                return true
            }
            return false
        }

        func matchesCompactedFloor(accessIssuedAt: Double?) -> Bool {
            guard let floor = compactedIssuedAtFloor else { return false }
            guard let iat = accessIssuedAt, iat > 0 else { return true }
            return iat <= floor
        }

        func matchesBurned(
            accessDigest: String?,
            refreshDigest: String?,
            credentialRefreshDigest: String? = nil,
            accessIssuedAt: Double? = nil,
            allowSaturatedReadOnlyProbe: Bool = false
        ) -> Bool {
            if matchesExactBurned(accessDigest: accessDigest, refreshDigest: refreshDigest) {
                return true
            }
            if let refreshDigest, !refreshDigest.isEmpty,
               matchesOverflowFilter(accessDigest: nil, refreshDigest: refreshDigest) {
                return true
            }
            if matchesCompactedFloor(accessIssuedAt: accessIssuedAt) {
                return true
            }
            let effectiveRecoveryRefresh = credentialRefreshDigest ?? refreshDigest
            if isVerifiedRecovery(accessDigest: accessDigest, refreshDigest: effectiveRecoveryRefresh) {
                return false
            }
            if isCapacityExceeded && !allowSaturatedReadOnlyProbe {
                return true
            }
            if matchesOverflowFilter(accessDigest: accessDigest, refreshDigest: refreshDigest) {
                return true
            }
            return false
        }
    }

    struct Document: Codable, Equatable, Sendable {
        var schemaVersion: Int = 1
        var entriesByIdentity: [String: Entry] = [:]

        /// Exact-only cross-entry refresh-token check (0% FP, never checks Bloom filters or floors)
        /// so unlinked copies with distinct `path:` or missing identity keys still fail closed.
        func matchesExactBurnedRefresh(refreshDigest: String?) -> Bool {
            guard let refreshDigest, !refreshDigest.isEmpty else { return false }
            return entriesByIdentity.values.contains {
                $0.matchesExactBurned(accessDigest: nil, refreshDigest: refreshDigest)
            }
        }
    }

    enum LoadResult: Sendable {
        case missing
        case loaded(Document)
        case corrupted(String)
    }

    static let maxBurnedChainsPerIdentity = 64
    /// Exact 128-bit archived burned chains per identity before requiring verified reconnect compaction (0% FP).
    static let maxArchivedExactChainsPerIdentity = 1024
    static let compactionBatchSize = 128
    static let maxVerifiedRecoveryChainsPerIdentity = 8
    static let maxUnpersistedStopsPerIdentity = 32

    static func sameStopKey(
        _ stop: UnpersistedStopRecord,
        consumedPath: String,
        consumedTokenFingerprint: String
    ) -> Bool {
        AccountCredentialStore.normalizedAuthFilePath(stop.consumedPath)
            == AccountCredentialStore.normalizedAuthFilePath(consumedPath)
            && stop.consumedTokenFingerprint == consumedTokenFingerprint
    }

    /// Classifies whether the consumed auth file on disk has been replaced with a locally admissible
    /// credential differing from `expectedFingerprint`, distinguishing unverified replacements that
    /// still require read-only `GET` recovery (`.pendingVerifiedRecovery`) so cleanup never deletes
    /// diagnostic stops before verified recovery commits across all applicable scopes.
    static func consumedFileChangeStatus(
        path: String,
        expectedFingerprint: String,
        burnedEntry: Entry? = nil,
        guardDocument: Document? = nil
    ) -> ConsumedFileChangeStatus {
        let expanded = NSString(string: path).expandingTildeInPath
        guard let data = FileManager.default.contents(atPath: expanded),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let selection = CodexCredentialPolicy.resolveEffectiveAuthSelection(from: json),
              !selection.idConflictsWithAccess else {
            return .unchangedOrInadmissible
        }
        if !expectedFingerprint.hasPrefix(CodexCredentialPolicy.effectiveTokenFingerprintPrefix),
           expectedFingerprint.contains(":") {
            return .unchangedOrInadmissible
        }
        if CodexCredentialPolicy.selectionMatchesFingerprint(
            selection,
            rawData: data,
            expectedFingerprint: expectedFingerprint
        ) {
            return .unchangedOrInadmissible
        }
        if !selection.isApiKeyMode {
            let accessDigest = CodexCredentialPolicy.tokenDigest(selection.accessToken)
            let refreshDigest = selection.refreshToken.flatMap {
                $0.isEmpty ? nil : CodexCredentialPolicy.tokenDigest($0)
            }
            if burnedEntry?.matchesExactBurned(accessDigest: accessDigest, refreshDigest: refreshDigest) == true {
                return .unchangedOrInadmissible
            }
            if let guardDocument {
                if guardDocument.matchesExactBurnedRefresh(refreshDigest: refreshDigest) {
                    return .unchangedOrInadmissible
                }
                let selectedContainer = selection.flatIsNewer ? json : selection.nestedDict
                let identity = CodexCredentialPolicy.effectiveIdentity(from: json, selection: selection)
                let issuedAt = CodexCredentialPolicy.jwtIssuedAt(selection.accessToken)
                let accessIssuedAt: Double? = issuedAt > 0 ? issuedAt : nil
                var requiresRecovery = false
                for guardKey in lookupKeys(identityKey: identity.nativeKey, credentialPath: path) {
                    guard let scopedEntry = guardDocument.entriesByIdentity[guardKey] else { continue }
                    if scopedEntry.matchesExactBurned(
                        accessDigest: accessDigest,
                        refreshDigest: refreshDigest
                    ) {
                        return .unchangedOrInadmissible
                    }
                    if let refreshDigest,
                       scopedEntry.matchesOverflowFilter(accessDigest: nil, refreshDigest: refreshDigest) {
                        return .unchangedOrInadmissible
                    }
                    if scopedEntry.matchesCompactedFloor(accessIssuedAt: accessIssuedAt) {
                        return .unchangedOrInadmissible
                    }
                    let hitsAccessOverflow = scopedEntry.matchesOverflowFilter(
                        accessDigest: accessDigest,
                        refreshDigest: nil
                    )
                    if (scopedEntry.isCapacityExceeded || hitsAccessOverflow),
                       !scopedEntry.isVerifiedRecovery(accessDigest: accessDigest, refreshDigest: refreshDigest) {
                        requiresRecovery = true
                    }
                }
                if requiresRecovery {
                    let needsRefresh = CodexCredentialPolicy.groupNeedsRefresh(
                        access: selection.accessToken,
                        container: selectedContainer,
                        root: json,
                        isFlatGroup: selection.flatIsNewer
                    )
                    return needsRefresh ? .unchangedOrInadmissible : .pendingVerifiedRecovery
                }
            }
        }
        return .confirmedAdmissible
    }

    static func isConfirmedConsumedFileChanged(
        path: String,
        expectedFingerprint: String,
        burnedEntry: Entry? = nil,
        guardDocument: Document? = nil
    ) -> Bool {
        consumedFileChangeStatus(
            path: path,
            expectedFingerprint: expectedFingerprint,
            burnedEntry: burnedEntry,
            guardDocument: guardDocument
        ) == .confirmedAdmissible
    }

    private static func matchesStopTarget(
        _ stop: UnpersistedStopRecord,
        consumedPath: String?,
        consumedTokenFingerprint: String?
    ) -> Bool {
        if let consumedPath, let consumedTokenFingerprint {
            return sameStopKey(stop, consumedPath: consumedPath, consumedTokenFingerprint: consumedTokenFingerprint)
        }
        if let consumedTokenFingerprint {
            return stop.consumedTokenFingerprint == consumedTokenFingerprint
        }
        if let consumedPath {
            return AccountCredentialStore.normalizedAuthFilePath(stop.consumedPath)
                == AccountCredentialStore.normalizedAuthFilePath(consumedPath)
        }
        return true
    }

    private static func upsertUnpersistedStop(
        consumedPath: String,
        consumedTokenFingerprint: String,
        credentialTokenFingerprints: Set<String>,
        errorCode: String,
        errorMessage: String,
        suppressCacheProjection: Bool,
        preserveExistingStopMessage: Bool,
        guardDocument: Document? = nil,
        into entry: inout Entry
    ) {
        // Prune only stops whose consumed file is confirmed on disk with a different admissible credential;
        // never drop unreadable/unparseable/missing_tokens/conflicting/exact-burned or still-matching stops.
        let entrySnapshot = entry
        entry.unpersistedStops.removeAll { stop in
            guard !sameStopKey(stop, consumedPath: consumedPath, consumedTokenFingerprint: consumedTokenFingerprint) else {
                return false
            }
            return isConfirmedConsumedFileChanged(
                path: stop.consumedPath,
                expectedFingerprint: stop.consumedTokenFingerprint,
                burnedEntry: entrySnapshot,
                guardDocument: guardDocument
            )
        }
        let existingIndex = entry.unpersistedStops.firstIndex {
            sameStopKey($0, consumedPath: consumedPath, consumedTokenFingerprint: consumedTokenFingerprint)
        }
        let existingStop = existingIndex.map { entry.unpersistedStops[$0] }
        var mergedFingerprints = Set(existingStop?.credentialTokenFingerprints ?? [])
        mergedFingerprints.formUnion(credentialTokenFingerprints)
        mergedFingerprints.insert(consumedTokenFingerprint)
        let effectiveMessage = (preserveExistingStopMessage
            && existingStop?.errorCode == errorCode
            && !(existingStop?.errorMessage.isEmpty ?? true))
            ? (existingStop?.errorMessage ?? errorMessage)
            : errorMessage
        let updated = UnpersistedStopRecord(
            consumedPath: consumedPath,
            consumedTokenFingerprint: consumedTokenFingerprint,
            credentialTokenFingerprints: mergedFingerprints.sorted(),
            errorCode: errorCode,
            errorMessage: effectiveMessage,
            suppressCacheProjection: suppressCacheProjection
        )
        if let existingIndex {
            entry.unpersistedStops[existingIndex] = updated
        } else {
            entry.unpersistedStops.append(updated)
        }
    }

    static func guardFileURL(homeDirectory: String) -> URL {
        URL(fileURLWithPath: homeDirectory)
            .appendingPathComponent("Library/Application Support/AIUsage", isDirectory: true)
            .appendingPathComponent("codex-refresh-guard.json")
    }

    static func lookupKeys(identityKey: String?, credentialPath: String?) -> [String] {
        var keys: [String] = []
        if let identityKey, !identityKey.isEmpty {
            keys.append(identityKey)
        }
        if let credentialPath, !credentialPath.isEmpty,
           credentialPath.hasPrefix("/") || credentialPath.hasPrefix("~") {
            let pathKey = "path:\(AccountCredentialStore.normalizedAuthFilePath(credentialPath))"
            if !keys.contains(pathKey) {
                keys.append(pathKey)
            }
        }
        return keys
    }

    static func corruptedError(reason: String) -> ProviderError {
        ProviderError(
            "auth_persist_failed",
            "Codex refresh safety guard is unreadable or corrupted (\(reason)). Repair or remove codex-refresh-guard.json before refreshing."
        )
    }

    static func capacityExceededError() -> ProviderError {
        ProviderError(
            "auth_persist_failed",
            "Codex refresh safety guard reached its history limit for this account. Sign in again with a fresh credential to reconnect and recover this account."
        )
    }

    static func unpersistedStopCapacityExceededError() -> ProviderError {
        ProviderError(
            "auth_persist_failed",
            "Codex refresh safety guard reached its limit of \(maxUnpersistedStopsPerIdentity) unresolved auth stops for this account. Replace or sign in again on an existing failed auth file before refreshing another source."
        )
    }

    static func matchUnpersistedStop(
        _ stop: UnpersistedStopRecord,
        credentialPath: String?,
        currentData: Data? = nil,
        burnedEntry: Entry? = nil,
        guardDocument: Document? = nil,
        allowPendingVerifiedRecoveryPassThrough: Bool = false
    ) -> UnpersistedStopMatch {
        switch consumedFileChangeStatus(
            path: stop.consumedPath,
            expectedFingerprint: stop.consumedTokenFingerprint,
            burnedEntry: burnedEntry,
            guardDocument: guardDocument
        ) {
        case .confirmedAdmissible:
            return .consumedFileChanged
        case .pendingVerifiedRecovery:
            if allowPendingVerifiedRecoveryPassThrough {
                return .distinctCredentialChanged
            }
        case .unchangedOrInadmissible:
            break
        }
        guard let credentialPath else {
            return .matched
        }
        if AccountCredentialStore.normalizedAuthFilePath(credentialPath)
            == AccountCredentialStore.normalizedAuthFilePath(stop.consumedPath) {
            return .matched
        }
        let expandedCredentialPath = NSString(string: credentialPath).expandingTildeInPath
        let dataToCheck = currentData ?? FileManager.default.contents(atPath: expandedCredentialPath)
        guard let dataToCheck,
              let selection = CodexCredentialPolicy.resolveEffectiveAuthSelection(from: dataToCheck) else {
            return .distinctCredentialChanged
        }
        if CodexCredentialPolicy.selectionMatchesFingerprint(
            selection,
            rawData: dataToCheck,
            expectedFingerprint: stop.consumedTokenFingerprint
        ) || stop.credentialTokenFingerprints.contains(where: {
            CodexCredentialPolicy.selectionMatchesFingerprint(
                selection,
                rawData: dataToCheck,
                expectedFingerprint: $0
            )
        }) {
            return .matched
        }
        return .distinctCredentialChanged
    }

    /// Waits for an already-existing cross-process auth refresh lock (`LOCK_SH`) without creating
    /// any file or failing on read-only directories. Used only when a matching provisional guard is seen.
    static func waitForExistingAuthLockIfPresent(
        paths: [String],
        homeDirectory: String,
        timeoutSeconds: Double = 20
    ) async throws {
        let lockBases = CodexCredentialPolicy.codexAuthLockBases(for: paths, homeDirectory: homeDirectory)
        guard !lockBases.isEmpty else { return }
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        for lockBase in lockBases {
            let lockPath = lockBase + ".lock"
            let fd = Darwin.open(lockPath, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { continue }
            defer {
                _ = flock(fd, LOCK_UN)
                _ = Darwin.close(fd)
            }
            while true {
                try Task.checkCancellation()
                if flock(fd, LOCK_SH | LOCK_NB) == 0 {
                    break
                }
                guard errno == EWOULDBLOCK || errno == EAGAIN || errno == EINTR else {
                    break
                }
                guard Date() < deadline else {
                    return
                }
                try await Task.sleep(nanoseconds: 50_000_000)
            }
        }
    }

    private static func isSymlink(path: String) -> Bool {
        var st = stat()
        guard Darwin.lstat(path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFLNK
    }

    private static func readNoFollow(url: URL) throws -> Data {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { _ = Darwin.close(fd) }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count < 0 {
                if errno == EINTR { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            if count == 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }

    static func load(homeDirectory: String) -> LoadResult {
        let fileURL = guardFileURL(homeDirectory: homeDirectory)
        let dirURL = fileURL.deletingLastPathComponent()
        if isSymlink(path: dirURL.path) || isSymlink(path: fileURL.path) {
            return .corrupted("symlink_guard_path")
        }
        var st = stat()
        if Darwin.lstat(fileURL.path, &st) != 0 {
            if errno == ENOENT || errno == ENOTDIR {
                return .missing
            }
            return .corrupted("stat_error_\(errno)")
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            return .corrupted("non_regular_guard_file")
        }
        do {
            let data = try readNoFollow(url: fileURL)
            let doc = try JSONDecoder().decode(Document.self, from: data)
            guard doc.schemaVersion == 1 else {
                return .corrupted("unsupported_schema_\(doc.schemaVersion)")
            }
            for entry in doc.entriesByIdentity.values {
                if let archived = entry.archivedExactChains, !archived.isValid {
                    return .corrupted("invalid_archived_chains")
                }
                if entry.overflowEvictedCount < 0 {
                    return .corrupted("invalid_overflow_count")
                }
                if let filter = entry.overflowFilter, !filter.isValid {
                    return .corrupted("invalid_overflow_filter")
                }
                if entry.overflowEvictedCount > 0 && entry.overflowFilter == nil {
                    return .corrupted("missing_overflow_filter")
                }
                if let floor = entry.compactedIssuedAtFloor, !floor.isFinite || floor < 0 {
                    return .corrupted("invalid_compacted_floor")
                }
            }
            return .loaded(doc)
        } catch {
            return .corrupted("decode_or_read_failed")
        }
    }

    private static func withGuardFileLock<T>(homeDirectory: String, _ body: (URL) throws -> T) throws -> T {
        let fileURL = guardFileURL(homeDirectory: homeDirectory)
        let dirURL = fileURL.deletingLastPathComponent()
        if isSymlink(path: dirURL.path) || isSymlink(path: fileURL.path) {
            throw ProviderError(
                "auth_persist_failed",
                "Codex refresh safety guard path is an unsafe symlink. Remove the symlink before refreshing."
            )
        }
        let fm = FileManager.default
        if !fm.fileExists(atPath: dirURL.path) {
            do {
                try fm.createDirectory(
                    at: dirURL,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            } catch {
                throw ProviderError(
                    "auth_persist_failed",
                    "Cannot create Codex refresh safety guard directory. Check Application Support/AIUsage permissions."
                )
            }
        }
        let lockPath = fileURL.path + ".lock"
        if isSymlink(path: lockPath) {
            throw ProviderError(
                "auth_persist_failed",
                "Codex refresh safety guard lock path is an unsafe symlink."
            )
        }
        let fd = Darwin.open(lockPath, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else {
            throw ProviderError(
                "auth_persist_failed",
                "Cannot open Codex refresh safety guard lock. Check Application Support/AIUsage permissions."
            )
        }
        defer {
            _ = flock(fd, LOCK_UN)
            _ = Darwin.close(fd)
        }
        while flock(fd, LOCK_EX) != 0 {
            if errno == EINTR { continue }
            throw ProviderError(
                "auth_persist_failed",
                "Cannot lock Codex refresh safety guard."
            )
        }
        return try body(fileURL)
    }

    private static func writeDocument(_ doc: Document, to fileURL: URL, homeDirectory: String) throws {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(doc)
            try CodexCredentialPolicy.writePrivateAuthData(data, to: fileURL, homeDirectory: homeDirectory)
        } catch let error as ProviderError {
            throw error
        } catch {
            throw ProviderError(
                "auth_persist_failed",
                "Cannot persist Codex refresh safety guard. Check Application Support/AIUsage permissions."
            )
        }
    }

    private static func compactOldestArchivedChains(of entry: inout Entry, count batchSize: Int) {
        guard var archived = entry.archivedExactChains, archived.count > 0 else { return }
        let popped = archived.popOldest(batchSize)
        guard !popped.isEmpty else { return }
        var filter = entry.overflowFilter ?? BurnedChainBloomFilter()
        var maxIssuedAt = entry.compactedIssuedAtFloor ?? 0
        let zero16 = ArchivedExactChainTable.zeroDigest16
        for item in popped {
            if item.rt16 != zero16 {
                filter.insert(domain: BurnedChainBloomFilter.refreshDomain, digest16: item.rt16)
            }
            if item.at16 != zero16 {
                filter.insert(domain: BurnedChainBloomFilter.accessDomain, digest16: item.at16)
                if item.issuedAt.isFinite && item.issuedAt > maxIssuedAt {
                    maxIssuedAt = item.issuedAt
                }
            }
        }
        entry.archivedExactChains = archived.count > 0 ? archived : nil
        entry.overflowFilter = filter
        entry.overflowEvictedCount += popped.count
        if maxIssuedAt > 0 {
            entry.compactedIssuedAtFloor = maxIssuedAt
        }
    }

    private static func appendChain(_ chain: BurnedChainRecord, to entry: inout Entry) {
        guard !entry.burnedChains.contains(chain) else { return }
        let fallbackIssuedAt = max(1, floor(Date().timeIntervalSince1970) - 1)
        entry.burnedChains.append(chain)
        while entry.burnedChains.count > maxBurnedChainsPerIdentity {
            let evicted = entry.burnedChains.removeFirst()
            var archived = entry.archivedExactChains ?? ArchivedExactChainTable()
            if archived.count >= maxArchivedExactChainsPerIdentity {
                entry.archivedExactChains = archived
                compactOldestArchivedChains(of: &entry, count: 1)
                archived = entry.archivedExactChains ?? ArchivedExactChainTable()
            }
            archived.append(evicted, fallbackIssuedAt: fallbackIssuedAt)
            entry.archivedExactChains = archived
        }
    }

    /// Write-ahead guard committed atomically BEFORE dispatching an OAuth refresh POST.
    /// Atomically verifies under the shared guard lock that the chain is not already in-flight,
    /// burned, overflow-blocked, or stopped so unlinked multi-process copies cannot double-POST.
    /// Fails closed if the guard file is corrupted, saturated, or cannot be persisted.
    @discardableResult
    static func recordInFlightDispatch(
        homeDirectory: String,
        identityKey: String,
        lookupKeys: [String] = [],
        chain: BurnedChainRecord,
        consumedPath: String,
        consumedTokenFingerprint: String,
        credentialTokenFingerprints: Set<String>
    ) throws -> DispatchRecordResult {
        try withGuardFileLock(homeDirectory: homeDirectory) { fileURL in
            var doc: Document
            switch load(homeDirectory: homeDirectory) {
            case .missing:
                doc = Document()
            case .loaded(let existing):
                doc = existing
            case .corrupted(let reason):
                throw corruptedError(reason: reason)
            }
            let refreshOpt = chain.refreshTokenDigest.isEmpty ? nil : chain.refreshTokenDigest
            var effectiveLookupKeys = lookupKeys
            if !effectiveLookupKeys.contains(identityKey) {
                effectiveLookupKeys.insert(identityKey, at: 0)
            }
            for key in effectiveLookupKeys {
                guard let existingEntry = doc.entriesByIdentity[key] else { continue }
                if existingEntry.isCapacityExceeded {
                    throw capacityExceededError()
                }
                if existingEntry.matchesExactBurned(
                    accessDigest: chain.accessTokenDigest,
                    refreshDigest: refreshOpt
                ) {
                    throw ProviderError(
                        "refresh_token_reused",
                        "Codex OAuth refresh token has already been used or is already being refreshed."
                    )
                }
                if let refreshOpt,
                   existingEntry.matchesOverflowFilter(accessDigest: nil, refreshDigest: refreshOpt) {
                    throw ProviderError(
                        "refresh_token_reused",
                        "Codex OAuth refresh token matched rotated-token history and cannot be refreshed."
                    )
                }
                if existingEntry.matchesCompactedFloor(accessIssuedAt: chain.accessTokenIssuedAt) {
                    throw ProviderError(
                        "refresh_token_reused",
                        "Codex credential is older than compacted rotations and cannot be refreshed."
                    )
                }
                if !existingEntry.isVerifiedRecovery(
                    accessDigest: chain.accessTokenDigest,
                    refreshDigest: refreshOpt
                ) {
                    if existingEntry.matchesOverflowFilter(accessDigest: chain.accessTokenDigest, refreshDigest: nil) {
                        throw ProviderError(
                            "refresh_token_reused",
                            "Codex credential matched rotated-token history and cannot be refreshed."
                        )
                    }
                }
                if let stop = existingEntry.evaluateUnpersistedStops(credentialPath: consumedPath, guardDocument: doc).matched {
                    throw ProviderError(stop.errorCode, stop.errorMessage)
                }
            }
            // Exact refresh-token digest check across entries protects even unlinked files lacking
            // identity claims (different `path:` keys) without affecting unrelated accounts/tokens.
            if doc.matchesExactBurnedRefresh(refreshDigest: refreshOpt) {
                throw ProviderError(
                    "refresh_token_reused",
                    "Codex OAuth refresh token has already been used or is already being refreshed."
                )
            }
            var entry = doc.entriesByIdentity[identityKey] ?? Entry()
            let wouldExceedExactCap = entry.burnedChains.count >= maxBurnedChainsPerIdentity
                && entry.exactArchivedCount >= maxArchivedExactChainsPerIdentity
            if wouldExceedExactCap {
                entry.capacityExceeded = true
                doc.entriesByIdentity[identityKey] = entry
                try writeDocument(doc, to: fileURL, homeDirectory: homeDirectory)
                throw capacityExceededError()
            }
            let beforePruneCount = entry.unpersistedStops.count
            let entrySnapshot = entry
            let docSnapshot = doc
            entry.unpersistedStops.removeAll { stop in
                isConfirmedConsumedFileChanged(
                    path: stop.consumedPath,
                    expectedFingerprint: stop.consumedTokenFingerprint,
                    burnedEntry: entrySnapshot,
                    guardDocument: docSnapshot
                )
            }
            let hasExistingStopSlot = entry.unpersistedStops.contains {
                sameStopKey($0, consumedPath: consumedPath, consumedTokenFingerprint: consumedTokenFingerprint)
            }
            if !hasExistingStopSlot && entry.unpersistedStops.count >= maxUnpersistedStopsPerIdentity {
                if entry.unpersistedStops.count != beforePruneCount {
                    doc.entriesByIdentity[identityKey] = entry
                    try writeDocument(doc, to: fileURL, homeDirectory: homeDirectory)
                }
                throw unpersistedStopCapacityExceededError()
            }
            let wasVerifiedRecovery = entry.isVerifiedRecovery(
                accessDigest: chain.accessTokenDigest,
                refreshDigest: refreshOpt
            )
            let removedSameAccessVerifiedChains = entry.verifiedRecoveryChains.filter { existing in
                !chain.accessTokenDigest.isEmpty
                    && existing.accessTokenDigest == chain.accessTokenDigest
                    && (chain.refreshTokenDigest.isEmpty || existing.refreshTokenDigest != chain.refreshTokenDigest)
                    && existing != chain
            }
            entry.verifiedRecoveryChains.removeAll {
                (!chain.refreshTokenDigest.isEmpty && $0.refreshTokenDigest == chain.refreshTokenDigest)
                    || (!chain.accessTokenDigest.isEmpty && $0.accessTokenDigest == chain.accessTokenDigest)
            }
            appendChain(chain, to: &entry)
            var postAppendDoc = doc
            postAppendDoc.entriesByIdentity[identityKey] = entry
            upsertUnpersistedStop(
                consumedPath: consumedPath,
                consumedTokenFingerprint: consumedTokenFingerprint,
                credentialTokenFingerprints: credentialTokenFingerprints,
                errorCode: "auth_persist_failed",
                errorMessage: "Refreshed Codex credentials could not be confirmed or saved to disk. Fix auth file permissions or sign in again before refreshing.",
                suppressCacheProjection: true,
                preserveExistingStopMessage: false,
                guardDocument: postAppendDoc,
                into: &entry
            )
            doc.entriesByIdentity[identityKey] = entry
            try writeDocument(doc, to: fileURL, homeDirectory: homeDirectory)
            return DispatchRecordResult(
                wasPreviouslyBurned: false,
                wasVerifiedRecovery: wasVerifiedRecovery,
                removedSameAccessVerifiedChains: removedSameAccessVerifiedChains
            )
        }
    }

    private static func restoreVerifiedChains(_ chains: [BurnedChainRecord], into entry: inout Entry) {
        for candidate in chains {
            let refreshOpt = candidate.refreshTokenDigest.isEmpty ? nil : candidate.refreshTokenDigest
            guard !entry.matchesExactBurned(
                    accessDigest: candidate.accessTokenDigest,
                    refreshDigest: refreshOpt
                  ),
                  (refreshOpt == nil || !entry.matchesOverflowFilter(accessDigest: nil, refreshDigest: refreshOpt)),
                  !entry.matchesCompactedFloor(accessIssuedAt: candidate.accessTokenIssuedAt),
                  !entry.verifiedRecoveryChains.contains(candidate) else {
                continue
            }
            entry.verifiedRecoveryChains.append(candidate)
        }
        if entry.verifiedRecoveryChains.count > maxVerifiedRecoveryChainsPerIdentity {
            entry.verifiedRecoveryChains.removeFirst(
                entry.verifiedRecoveryChains.count - maxVerifiedRecoveryChainsPerIdentity
            )
        }
    }

    /// Rolls back a write-ahead guard ONLY after a definite pre-dispatch failure or definitive
    /// non-rotation server rejection. Never erases chains that were already burned earlier.
    static func rollbackInFlightDispatch(
        homeDirectory: String,
        identityKey: String,
        chain: BurnedChainRecord,
        consumedPath: String? = nil,
        consumedTokenFingerprint: String,
        wasPreviouslyBurned: Bool,
        wasVerifiedRecovery: Bool = false,
        restoredVerifiedChains: [BurnedChainRecord] = []
    ) {
        _ = try? withGuardFileLock(homeDirectory: homeDirectory) { fileURL in
            guard case .loaded(var doc) = load(homeDirectory: homeDirectory),
                  var entry = doc.entriesByIdentity[identityKey] else {
                return
            }
            entry.unpersistedStops.removeAll {
                matchesStopTarget($0, consumedPath: consumedPath, consumedTokenFingerprint: consumedTokenFingerprint)
            }
            if !wasPreviouslyBurned {
                entry.burnedChains.removeAll { $0 == chain }
                if !restoredVerifiedChains.isEmpty {
                    restoreVerifiedChains(restoredVerifiedChains, into: &entry)
                }
                if wasVerifiedRecovery {
                    restoreVerifiedChains([chain], into: &entry)
                }
            }
            if entry.isEmpty {
                doc.entriesByIdentity.removeValue(forKey: identityKey)
            } else {
                doc.entriesByIdentity[identityKey] = entry
            }
            try writeDocument(doc, to: fileURL, homeDirectory: homeDirectory)
        }
    }

    /// Clears the pending stop after an OAuth mint succeeded AND persisted to disk, while
    /// retaining rotated refresh-token digests so stale copies can never replay them.
    static func completePersistedRefresh(
        homeDirectory: String,
        identityKey: String,
        chain: BurnedChainRecord,
        didRotateRefreshToken: Bool,
        didRotateAccessToken: Bool = true,
        wasPreviouslyBurned: Bool,
        consumedPath: String? = nil,
        consumedTokenFingerprint: String,
        preservedVerifiedChain: BurnedChainRecord? = nil,
        restoredVerifiedChains: [BurnedChainRecord] = []
    ) {
        _ = try? withGuardFileLock(homeDirectory: homeDirectory) { fileURL in
            guard case .loaded(var doc) = load(homeDirectory: homeDirectory),
                  var entry = doc.entriesByIdentity[identityKey] else {
                return
            }
            entry.unpersistedStops.removeAll {
                matchesStopTarget($0, consumedPath: consumedPath, consumedTokenFingerprint: consumedTokenFingerprint)
            }
            if didRotateRefreshToken && didRotateAccessToken {
                appendChain(chain, to: &entry)
            } else if didRotateRefreshToken && !didRotateAccessToken {
                if !wasPreviouslyBurned {
                    entry.burnedChains.removeAll { $0 == chain }
                }
                let refreshOnlyChain = BurnedChainRecord(
                    refreshTokenDigest: chain.refreshTokenDigest,
                    accessTokenDigest: "",
                    accessTokenIssuedAt: nil
                )
                appendChain(refreshOnlyChain, to: &entry)
                if !wasPreviouslyBurned {
                    restoreVerifiedChains(restoredVerifiedChains, into: &entry)
                    if let preservedVerifiedChain {
                        restoreVerifiedChains([preservedVerifiedChain], into: &entry)
                    }
                }
            } else if !wasPreviouslyBurned {
                entry.burnedChains.removeAll { $0 == chain }
                if !didRotateAccessToken {
                    restoreVerifiedChains(restoredVerifiedChains, into: &entry)
                }
                if let preservedVerifiedChain {
                    restoreVerifiedChains([preservedVerifiedChain], into: &entry)
                }
            }
            if entry.isEmpty {
                doc.entriesByIdentity.removeValue(forKey: identityKey)
            } else {
                doc.entriesByIdentity[identityKey] = entry
            }
            try writeDocument(doc, to: fileURL, homeDirectory: homeDirectory)
        }
    }

    static func downgradeInFlightBurnToRefreshOnly(
        homeDirectory: String,
        identityKey: String,
        chain: BurnedChainRecord,
        wasPreviouslyBurned: Bool,
        restoredVerifiedChains: [BurnedChainRecord] = []
    ) {
        _ = try? withGuardFileLock(homeDirectory: homeDirectory) { fileURL in
            guard case .loaded(var doc) = load(homeDirectory: homeDirectory),
                  var entry = doc.entriesByIdentity[identityKey],
                  !wasPreviouslyBurned else {
                return
            }
            entry.burnedChains.removeAll { $0 == chain }
            let refreshOnlyChain = BurnedChainRecord(
                refreshTokenDigest: chain.refreshTokenDigest,
                accessTokenDigest: "",
                accessTokenIssuedAt: nil
            )
            appendChain(refreshOnlyChain, to: &entry)
            restoreVerifiedChains(restoredVerifiedChains, into: &entry)
            doc.entriesByIdentity[identityKey] = entry
            try writeDocument(doc, to: fileURL, homeDirectory: homeDirectory)
        }
    }

    static func updateUnpersistedStop(
        homeDirectory: String,
        identityKey: String,
        consumedPath: String,
        consumedTokenFingerprint: String,
        credentialTokenFingerprints: Set<String>,
        burnedChain: BurnedChainRecord?,
        errorCode: String,
        errorMessage: String,
        suppressCacheProjection: Bool,
        preserveExistingStopMessage: Bool = false
    ) {
        _ = try? withGuardFileLock(homeDirectory: homeDirectory) { fileURL in
            var doc: Document
            switch load(homeDirectory: homeDirectory) {
            case .missing:
                doc = Document()
            case .loaded(let existing):
                doc = existing
            case .corrupted:
                return
            }
            var entry = doc.entriesByIdentity[identityKey] ?? Entry()
            if let burnedChain {
                entry.verifiedRecoveryChains.removeAll {
                    (!burnedChain.refreshTokenDigest.isEmpty && $0.refreshTokenDigest == burnedChain.refreshTokenDigest)
                        || (!burnedChain.accessTokenDigest.isEmpty && $0.accessTokenDigest == burnedChain.accessTokenDigest)
                }
                appendChain(burnedChain, to: &entry)
            }
            var docSnapshot = doc
            docSnapshot.entriesByIdentity[identityKey] = entry
            upsertUnpersistedStop(
                consumedPath: consumedPath,
                consumedTokenFingerprint: consumedTokenFingerprint,
                credentialTokenFingerprints: credentialTokenFingerprints,
                errorCode: errorCode,
                errorMessage: errorMessage,
                suppressCacheProjection: suppressCacheProjection,
                preserveExistingStopMessage: preserveExistingStopMessage,
                guardDocument: docSnapshot,
                into: &entry
            )
            doc.entriesByIdentity[identityKey] = entry
            try writeDocument(doc, to: fileURL, homeDirectory: homeDirectory)
        }
    }

    static func clearUnpersistedStop(
        homeDirectory: String,
        identityKey: String,
        consumedPath: String? = nil,
        consumedTokenFingerprint: String? = nil,
        requireConfirmedConsumedChange: Bool = true
    ) {
        _ = try? withGuardFileLock(homeDirectory: homeDirectory) { fileURL in
            guard case .loaded(var doc) = load(homeDirectory: homeDirectory),
                  var entry = doc.entriesByIdentity[identityKey],
                  !entry.unpersistedStops.isEmpty else {
                return
            }
            let beforeCount = entry.unpersistedStops.count
            let entrySnapshot = entry
            let docSnapshot = doc
            entry.unpersistedStops.removeAll { stop in
                guard matchesStopTarget(stop, consumedPath: consumedPath, consumedTokenFingerprint: consumedTokenFingerprint) else {
                    return false
                }
                if requireConfirmedConsumedChange {
                    return isConfirmedConsumedFileChanged(
                        path: stop.consumedPath,
                        expectedFingerprint: stop.consumedTokenFingerprint,
                        burnedEntry: entrySnapshot,
                        guardDocument: docSnapshot
                    )
                }
                return true
            }
            guard entry.unpersistedStops.count != beforeCount else { return }
            if entry.isEmpty {
                doc.entriesByIdentity.removeValue(forKey: identityKey)
            } else {
                doc.entriesByIdentity[identityKey] = entry
            }
            try writeDocument(doc, to: fileURL, homeDirectory: homeDirectory)
        }
    }

    static func clearUnpersistedStopIfConsumedChanged(homeDirectory: String, identityKey: String) {
        _ = try? withGuardFileLock(homeDirectory: homeDirectory) { fileURL in
            guard case .loaded(var doc) = load(homeDirectory: homeDirectory),
                  var entry = doc.entriesByIdentity[identityKey],
                  !entry.unpersistedStops.isEmpty else {
                return
            }
            let beforeCount = entry.unpersistedStops.count
            let entrySnapshot = entry
            let docSnapshot = doc
            entry.unpersistedStops.removeAll { stop in
                isConfirmedConsumedFileChanged(
                    path: stop.consumedPath,
                    expectedFingerprint: stop.consumedTokenFingerprint,
                    burnedEntry: entrySnapshot,
                    guardDocument: docSnapshot
                )
            }
            guard entry.unpersistedStops.count != beforeCount else { return }
            if entry.isEmpty {
                doc.entriesByIdentity.removeValue(forKey: identityKey)
            } else {
                doc.entriesByIdentity[identityKey] = entry
            }
            try writeDocument(doc, to: fileURL, homeDirectory: homeDirectory)
        }
    }

    static func clearSuppressCacheProjection(
        homeDirectory: String,
        identityKey: String,
        consumedPath: String? = nil,
        consumedTokenFingerprint: String? = nil
    ) {
        _ = try? withGuardFileLock(homeDirectory: homeDirectory) { fileURL in
            guard case .loaded(var doc) = load(homeDirectory: homeDirectory),
                  var entry = doc.entriesByIdentity[identityKey],
                  !entry.unpersistedStops.isEmpty else {
                return
            }
            var mutated = false
            for idx in entry.unpersistedStops.indices {
                if entry.unpersistedStops[idx].suppressCacheProjection,
                   matchesStopTarget(
                       entry.unpersistedStops[idx],
                       consumedPath: consumedPath,
                       consumedTokenFingerprint: consumedTokenFingerprint
                   ) {
                    entry.unpersistedStops[idx].suppressCacheProjection = false
                    mutated = true
                }
            }
            guard mutated else { return }
            doc.entriesByIdentity[identityKey] = entry
            try writeDocument(doc, to: fileURL, homeDirectory: homeDirectory)
        }
    }

    /// Commits a live-verified fresh credential after `GET 200 OK` (0 OAuth POST), compacting oldest
    /// archived exact chains into the bounded 2 KB overflow Bloom filter + monotonic `compactedIssuedAtFloor`
    /// if saturated so future rotations succeed without ever discarding old burned-chain protection.
    /// Re-evaluates ALL applicable scopes atomically under one lock before mutating, compacting,
    /// committing `verifiedRecoveryChains`, or pruning confirmed-admissible stops.
    static func completeVerifiedRecovery(
        homeDirectory: String,
        identityKey: String,
        verifiedChain: BurnedChainRecord
    ) throws {
        try completeVerifiedRecoveryCore(
            homeDirectory: homeDirectory,
            applicableIdentityKeys: [identityKey],
            explicitTargetKey: identityKey,
            credentialPath: nil,
            currentData: nil,
            allowAccessOverflowRecovery: true,
            verifiedChain: verifiedChain
        )
    }

    static func completeVerifiedRecovery(
        homeDirectory: String,
        applicableIdentityKeys: [String],
        credentialPath: String? = nil,
        currentData: Data? = nil,
        allowAccessOverflowRecovery: Bool = true,
        verifiedChain: BurnedChainRecord
    ) throws {
        try completeVerifiedRecoveryCore(
            homeDirectory: homeDirectory,
            applicableIdentityKeys: applicableIdentityKeys,
            explicitTargetKey: nil,
            credentialPath: credentialPath,
            currentData: currentData,
            allowAccessOverflowRecovery: allowAccessOverflowRecovery,
            verifiedChain: verifiedChain
        )
    }

    private static func completeVerifiedRecoveryCore(
        homeDirectory: String,
        applicableIdentityKeys: [String],
        explicitTargetKey: String?,
        credentialPath: String?,
        currentData: Data?,
        allowAccessOverflowRecovery: Bool,
        verifiedChain: BurnedChainRecord
    ) throws {
        var orderedKeys: [String] = []
        for key in applicableIdentityKeys where !key.isEmpty && !orderedKeys.contains(key) {
            orderedKeys.append(key)
        }
        guard !orderedKeys.isEmpty else { return }
        try withGuardFileLock(homeDirectory: homeDirectory) { fileURL in
            switch load(homeDirectory: homeDirectory) {
            case .missing:
                return
            case .corrupted(let reason):
                throw corruptedError(reason: reason)
            case .loaded(var doc):
                let refreshOpt = verifiedChain.refreshTokenDigest.isEmpty ? nil : verifiedChain.refreshTokenDigest
                if doc.matchesExactBurnedRefresh(refreshDigest: refreshOpt) {
                    throw ProviderError("refresh_token_reused", "Codex credential has already been rotated.")
                }
                var applicableEntries: [(key: String, entry: Entry)] = []
                for key in orderedKeys {
                    if let entry = doc.entriesByIdentity[key] {
                        applicableEntries.append((key, entry))
                    }
                }
                guard !applicableEntries.isEmpty else { return }

                // Pass 1: pre-compaction hard admissibility across ALL applicable scopes on freshly-loaded locked `doc`.
                for (_, entry) in applicableEntries {
                    if entry.matchesExactBurned(
                        accessDigest: verifiedChain.accessTokenDigest,
                        refreshDigest: refreshOpt
                    ) {
                        throw ProviderError("refresh_token_reused", "Codex credential has already been rotated.")
                    }
                    if let refreshOpt,
                       entry.matchesOverflowFilter(accessDigest: nil, refreshDigest: refreshOpt) {
                        throw ProviderError(
                            "refresh_token_reused",
                            "The Codex refresh token matched rotated-token history and cannot be verified by read-only reconnect. Sign in again to generate a fresh credential."
                        )
                    }
                    if entry.matchesCompactedFloor(accessIssuedAt: verifiedChain.accessTokenIssuedAt) {
                        throw ProviderError(
                            "refresh_token_reused",
                            "This Codex auth file is older than previously compacted rotations and cannot be reconnected."
                        )
                    }
                    if !allowAccessOverflowRecovery,
                       entry.matchesOverflowFilter(accessDigest: verifiedChain.accessTokenDigest, refreshDigest: nil),
                       !entry.isVerifiedRecovery(accessDigest: verifiedChain.accessTokenDigest, refreshDigest: refreshOpt) {
                        throw ProviderError(
                            "refresh_token_reused",
                            "The Codex credential matched rotated-token history and requires reconnect verification."
                        )
                    }
                    if let credentialPath,
                       let stop = entry.evaluateUnpersistedStops(
                           credentialPath: credentialPath,
                           currentData: currentData,
                           guardDocument: doc,
                           allowPendingVerifiedRecoveryPassThrough: true
                       ).matched {
                        throw ProviderError(stop.errorCode, stop.errorMessage)
                    }
                }

                // Classify scopes solely from locked `doc` so clean scopes are neither compacted nor polluted.
                var needsCompaction = Array(repeating: false, count: applicableEntries.count)
                var needsVerifiedCommit = Array(repeating: false, count: applicableEntries.count)
                for idx in applicableEntries.indices {
                    let (key, entry) = applicableEntries[idx]
                    let isExplicit = (explicitTargetKey != nil && key == explicitTargetKey)
                    let shouldCompact = entry.isCapacityExceeded
                        || (isExplicit && entry.exactArchivedCount >= maxArchivedExactChainsPerIdentity)
                    let hitsAccessOverflow = allowAccessOverflowRecovery
                        && entry.matchesOverflowFilter(accessDigest: verifiedChain.accessTokenDigest, refreshDigest: nil)
                    needsCompaction[idx] = shouldCompact
                    needsVerifiedCommit[idx] = isExplicit || shouldCompact || hitsAccessOverflow
                }

                // Pass 2: compact ONLY scopes needing compaction.
                var didCompact = false
                for idx in applicableEntries.indices where needsCompaction[idx] {
                    compactOldestArchivedChains(of: &applicableEntries[idx].entry, count: compactionBatchSize)
                    applicableEntries[idx].entry.capacityExceeded = false
                    let postCompactionEntry = applicableEntries[idx].entry
                    applicableEntries[idx].entry.verifiedRecoveryChains.removeAll { rec in
                        postCompactionEntry.matchesCompactedFloor(accessIssuedAt: rec.accessTokenIssuedAt)
                            || (!rec.refreshTokenDigest.isEmpty
                                && postCompactionEntry.matchesOverflowFilter(accessDigest: nil, refreshDigest: rec.refreshTokenDigest))
                    }
                    didCompact = true
                }

                // Pass 3: post-compaction validation across ALL applicable scopes; persist compaction only on failure.
                for (_, entry) in applicableEntries {
                    let refreshHitsOverflowAfterCompaction = refreshOpt.map {
                        entry.matchesOverflowFilter(accessDigest: nil, refreshDigest: $0)
                    } ?? false
                    let hitsCompactedFloorAfterCompaction = entry.matchesCompactedFloor(
                        accessIssuedAt: verifiedChain.accessTokenIssuedAt
                    )
                    let accessHitsOverflowAfterCompaction = !allowAccessOverflowRecovery
                        && entry.matchesOverflowFilter(accessDigest: verifiedChain.accessTokenDigest, refreshDigest: nil)
                        && !entry.isVerifiedRecovery(accessDigest: verifiedChain.accessTokenDigest, refreshDigest: refreshOpt)
                    if refreshHitsOverflowAfterCompaction
                        || hitsCompactedFloorAfterCompaction
                        || accessHitsOverflowAfterCompaction {
                        if didCompact {
                            for idx in applicableEntries.indices where needsCompaction[idx] {
                                doc.entriesByIdentity[applicableEntries[idx].key] = applicableEntries[idx].entry
                            }
                            try writeDocument(doc, to: fileURL, homeDirectory: homeDirectory)
                        }
                        let message: String
                        if refreshHitsOverflowAfterCompaction {
                            message = "The Codex refresh token matched rotated-token history after guard compaction and cannot be used safely. Sign in again to generate a fresh credential."
                        } else if hitsCompactedFloorAfterCompaction {
                            message = "This Codex auth file is older than newly compacted rotations and cannot be reconnected. Sign in again to generate a fresh credential."
                        } else {
                            message = "The Codex credential matched rotated-token history after guard compaction and requires reconnect verification."
                        }
                        throw ProviderError("refresh_token_reused", message)
                    }
                }

                // Pass 4: all applicable scopes passed; commit verifiedRecoveryChains FIRST, then prune confirmed stops.
                var didMutateDoc = didCompact
                for idx in applicableEntries.indices {
                    if needsVerifiedCommit[idx],
                       !applicableEntries[idx].entry.verifiedRecoveryChains.contains(verifiedChain) {
                        applicableEntries[idx].entry.verifiedRecoveryChains.append(verifiedChain)
                        if applicableEntries[idx].entry.verifiedRecoveryChains.count > maxVerifiedRecoveryChainsPerIdentity {
                            applicableEntries[idx].entry.verifiedRecoveryChains.removeFirst(
                                applicableEntries[idx].entry.verifiedRecoveryChains.count - maxVerifiedRecoveryChainsPerIdentity
                            )
                        }
                        didMutateDoc = true
                    }
                    if needsCompaction[idx] || needsVerifiedCommit[idx] {
                        doc.entriesByIdentity[applicableEntries[idx].key] = applicableEntries[idx].entry
                    }
                }
                let finalDocSnapshot = doc
                for cleanupKey in orderedKeys {
                    guard var cleanupEntry = doc.entriesByIdentity[cleanupKey],
                          !cleanupEntry.unpersistedStops.isEmpty else {
                        continue
                    }
                    let beforeCount = cleanupEntry.unpersistedStops.count
                    let cleanupEntrySnapshot = cleanupEntry
                    cleanupEntry.unpersistedStops.removeAll { stop in
                        isConfirmedConsumedFileChanged(
                            path: stop.consumedPath,
                            expectedFingerprint: stop.consumedTokenFingerprint,
                            burnedEntry: cleanupEntrySnapshot,
                            guardDocument: finalDocSnapshot
                        )
                    }
                    if cleanupEntry.unpersistedStops.count != beforeCount {
                        didMutateDoc = true
                        if cleanupEntry.isEmpty {
                            doc.entriesByIdentity.removeValue(forKey: cleanupKey)
                        } else {
                            doc.entriesByIdentity[cleanupKey] = cleanupEntry
                        }
                    }
                }
                if didMutateDoc {
                    try writeDocument(doc, to: fileURL, homeDirectory: homeDirectory)
                }
            }
        }
    }
}
