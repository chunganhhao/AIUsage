import Foundation
import QuotaBackend

enum ProviderAuthManager {
    static func plan(for providerId: String) -> ProviderAuthPlan {
        switch providerId {
        case "codex":
            return ProviderAuthPlan(
                method: .codexCLI,
                summary: L("Sign in with ChatGPT through the official Codex CLI. Your 5-hour and weekly limits appear right after.",
                           "通过官方 Codex CLI 用 ChatGPT 账号登录，连接后立即显示 5 小时与每周额度。"),
                signInTitle: L("Sign in with ChatGPT", "使用 ChatGPT 登录"),
                signedOutTitle: L("Codex isn't signed in on this Mac", "本机 Codex 尚未登录"),
                signedOutDetail: L("Sign in with your ChatGPT account in the browser and AIUsage connects it automatically.",
                                   "在浏览器中登录 ChatGPT 账号，完成后 AIUsage 自动接入。"),
                downloadURL: URL(string: "https://developers.openai.com/codex/cli")
            )
        case "gemini":
            return ProviderAuthPlan(
                method: .googleOAuth,
                summary: L("Sign in with a Google account that has a Gemini Code Assist Standard or Enterprise license. AIUsage receives the authorization itself — no terminal needed.",
                           "使用拥有 Gemini Code Assist Standard / Enterprise 许可的 Google 账号登录，AIUsage 直接接收授权，无需终端。"),
                signInTitle: L("Sign in with Google", "使用 Google 登录"),
                signedOutTitle: L("Gemini CLI isn't signed in on this Mac", "本机 Gemini CLI 尚未登录"),
                signedOutDetail: L("Approve your Google account in the browser and AIUsage connects it automatically.",
                                   "在浏览器中授权 Google 账号，完成后自动接入。"),
                notice: ProviderAuthPlan.Notice(
                    title: L("Personal Google accounts no longer work", "个人 Google 账号已无法使用"),
                    detail: L("Google stopped Gemini CLI for free, Google AI Pro and Ultra accounts on June 18, 2026. Only Gemini Code Assist Standard or Enterprise licenses can connect — connect personal accounts through Antigravity instead.",
                              "Google 已于 2026 年 6 月 18 日停止为免费、Google AI Pro 与 Ultra 账号提供 Gemini CLI，只有 Gemini Code Assist Standard / Enterprise 许可仍可连接。个人账号请改为连接 Antigravity。")
                )
            )
        case "antigravity":
            return ProviderAuthPlan(
                method: .manual,
                summary: L("View local Antigravity IDE session quotas and saved snapshots.",
                           "查看本机 Antigravity IDE 会话额度与已保存的快照。"),
                signInTitle: L("Use Antigravity IDE Session", "使用 Antigravity IDE 会话"),
                signedOutTitle: L("Antigravity IDE session not detected", "未检测到 Antigravity IDE 会话"),
                signedOutDetail: L("Sign in inside the official Antigravity app, or view last-known cached snapshots. Direct browser OAuth is disabled per policy.",
                                   "请在官方 Antigravity 应用内登录，或查看本地缓存快照。按策略已禁用直接浏览器 OAuth。")
            )
        case "copilot":
            return ProviderAuthPlan(
                method: .githubDevice,
                summary: L("Authorize with GitHub to see Copilot entitlements and premium requests.",
                           "使用 GitHub 授权，查看 Copilot 权益与高级请求额度。"),
                signInTitle: L("Sign in with GitHub", "使用 GitHub 登录"),
                signedOutTitle: L("GitHub CLI isn't signed in on this Mac", "本机 GitHub CLI 尚未登录"),
                signedOutDetail: L("AIUsage copies a one-time code and opens GitHub — paste it there to approve. No gh CLI needed.",
                                   "AIUsage 会复制一次性验证码并打开 GitHub，粘贴确认即可，无需安装 gh。")
            )
        case "kiro":
            return ProviderAuthPlan(
                method: .kiro,
                summary: L("Connect the account signed in to the Kiro app — Google, GitHub, Builder ID and organization logins all work.",
                           "连接 Kiro 应用当前登录的账号，Google、GitHub、Builder ID 与组织账号均可。"),
                signInTitle: L("Sign In in Kiro", "在 Kiro 中登录"),
                signedOutTitle: L("Kiro isn't signed in on this Mac", "本机 Kiro 尚未登录"),
                signedOutDetail: L("Sign in to the Kiro app with any method and AIUsage connects it automatically. You can also authorize an AWS Builder ID directly.",
                                   "在 Kiro 应用中用任意方式登录，AIUsage 会自动接入；也可以直接授权 AWS Builder ID。"),
                appBundleIdentifier: "dev.kiro.desktop",
                downloadURL: URL(string: "https://kiro.dev/downloads/")
            )
        case "cursor":
            return ProviderAuthPlan(
                method: .embeddedWeb,
                summary: L("Connect the account signed in to the Cursor app, or sign in to cursor.com inside AIUsage.",
                           "连接 Cursor 应用当前登录的账号，或在 AIUsage 内登录 cursor.com。"),
                signInTitle: L("Sign In to Cursor", "登录 Cursor"),
                signedOutTitle: L("Cursor isn't signed in on this Mac", "本机 Cursor 尚未登录"),
                signedOutDetail: L("Sign in to cursor.com in AIUsage's built-in browser and the account connects automatically.",
                                   "在 AIUsage 内置浏览器中登录 cursor.com，完成后自动接入。")
            )
        case "warp":
            return ProviderAuthPlan(
                method: .apiKey,
                summary: L("Paste a personal Warp API key (wk-…) to track your credits through Warp's official API, including bonus credits.",
                           "粘贴 Warp 个人 API Key（wk-…），通过 Warp 官方接口追踪积分，含奖励积分。"),
                signInTitle: L("Connect", "连接"),
                signedOutTitle: L("No Warp API key found", "未找到 Warp API Key"),
                signedOutDetail: ""
            )
        case "kimi":
            return ProviderAuthPlan(
                method: .apiKey,
                summary: L("Keys from the Kimi Code CLI or your AIUsage API providers are detected automatically, or paste one from the Kimi Code Console. Shows the same weekly usage and rate-limit windows as /usage.",
                           "自动检测 Kimi Code CLI 与 AIUsage API 提供商里的 Key，也可以粘贴控制台创建的 Key。显示与 /usage 一致的本周用量和频控窗口。"),
                signInTitle: L("Connect", "连接"),
                signedOutTitle: L("No Kimi Code key found", "未找到 Kimi Code Key"),
                signedOutDetail: ""
            )
        case "minimax":
            return ProviderAuthPlan(
                method: .apiKey,
                summary: L("Paste a Token Plan Subscription Key (sk-cp-…) to track the 5-hour rolling and weekly windows. Subscription keys already in your AIUsage API providers are detected automatically.",
                           "粘贴 Token Plan 订阅 Key（sk-cp-…），同时追踪 5 小时滚动与每周额度。AIUsage API 提供商里已有的订阅 Key 会自动检测。"),
                signInTitle: L("Connect", "连接"),
                signedOutTitle: L("No MiniMax Subscription Key found", "未找到 MiniMax 订阅 Key"),
                signedOutDetail: ""
            )
        case "droid":
            return ProviderAuthPlan(
                method: .apiKey,
                summary: L("Paste a Factory API key (fk-…). It's the most stable way to read Droid usage; keys in your shell profile are detected automatically.",
                           "粘贴 Factory API Key（fk-…），这是读取 Droid 用量最稳定的方式；shell 配置里的 Key 会自动检测。"),
                signInTitle: L("Connect", "连接"),
                signedOutTitle: L("No Factory API key found", "未找到 Factory API Key"),
                signedOutDetail: ""
            )
        default:
            return ProviderAuthPlan(
                method: .manual,
                summary: L("Finish the provider's own sign-in first, then AIUsage can connect and monitor that account.",
                           "先完成服务商自己的登录，之后 AIUsage 才能连接并监控这个账号。"),
                signInTitle: L("Check Again", "重新检测"),
                signedOutTitle: L("No sign-in found on this Mac", "本机未检测到登录"),
                signedOutDetail: L("Sign in with the provider's app or CLI, then check again.",
                                   "在服务商的应用或 CLI 中登录后，点击重新检测。")
            )
        }
    }

    static func makeCodexCandidate(
        authFileURL: URL,
        shouldCopyFile: Bool = true
    ) -> ProviderAuthCandidate {
        let path = authFileURL.path
        let json = loadJSONObject(at: path)
        let identity = json.map { CodexAccountIdentity(authJSON: $0) }
        let email = identity?.email
        let fingerprint: String?
        if let json {
            fingerprint = codexSessionFingerprint(from: json)
        } else {
            fingerprint = nil
        }
        let plan = json.flatMap {
            CodexProvider.planDisplayName(forRaw: CodexAccountIdentity.effectiveJWTPlanType(fromAuthJSON: $0))
        }

        return ProviderAuthCandidate(
            id: "codex-oauth:\(path)",
            providerId: "codex",
            sourceIdentifier: "codex-oauth:\(path)",
            sessionFingerprint: fingerprint,
            title: email ?? "Codex ChatGPT Login",
            subtitle: "Fresh login",
            detail: authFileURL.lastPathComponent,
            modifiedAt: Date(),
            authMethod: .authFile,
            credentialValue: path,
            sourcePath: path,
            shouldCopyFile: shouldCopyFile,
            identityScope: .sharedSource,
            plan: plan
        )
    }

    static func discoverCandidates(for providerId: String) -> [ProviderAuthCandidate] {
        let rawCandidates: [ProviderAuthCandidate]

        switch providerId {
        case "codex":
            rawCandidates = codexCandidates()
        case "cursor":
            rawCandidates = cursorCandidates()
        case "copilot":
            rawCandidates = copilotCandidates()
        case "antigravity":
            rawCandidates = antigravityCandidates()
        case "kimi":
            rawCandidates = kimiCandidates()
        case "kiro":
            rawCandidates = kiroCandidates()
        case "gemini":
            rawCandidates = geminiCandidates()
        case "droid":
            rawCandidates = droidCandidates()
        default:
            // minimax 没有本地 CLI 配置可扫描；AIUsage 已保存的 Key 见 savedAPIKeyCandidates（仅连接弹窗使用）。
            rawCandidates = []
        }

        return rawCandidates.sorted {
            if $0.modifiedAt != $1.modifiedAt {
                return ($0.modifiedAt ?? .distantPast) > ($1.modifiedAt ?? .distantPast)
            }
            return $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending
        }
    }

    static func unmanagedCandidates(for providerId: String) -> [ProviderAuthCandidate] {
        if AgentVisibility.isLocalCostCatalogId(providerId) {
            return []
        }
        let monitored = monitoredSessions(for: providerId)
        return discoverCandidates(for: providerId).filter { candidate in
            if candidate.providerId == "antigravity",
               candidate.sourceIdentifier.hasPrefix("antigravity-ide:"),
               candidate.capturesWorkspaceIdentity,
               normalizedAntigravityWorkspaceId(candidate.workspaceId) == nil {
                return true
            }
            return !isCandidateManaged(candidate, monitored: monitored)
        }
    }

    static func resolvedAntigravityWorkspaceId(for candidate: ProviderAuthCandidate) async -> String? {
        guard candidate.providerId == "antigravity",
              candidate.sourceIdentifier.hasPrefix("antigravity-ide:"),
              candidate.capturesWorkspaceIdentity else {
            return nil
        }
        if let storageWorkspace = normalizedAntigravityWorkspaceId(candidate.workspaceId) {
            return storageWorkspace
        }
        let email = [candidate.sessionFingerprint, candidate.title]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().nilIfBlank }
            .first(where: { $0.contains("@") })
        guard let email,
              let antigravity = ProviderRegistry.provider(for: "antigravity") as? AntigravityProvider else {
            return nil
        }
        return await antigravity.resolveLocalActiveProjectId(forEmail: email)
    }

    static func isCandidateManagedAsync(
        _ candidate: ProviderAuthCandidate,
        monitored: ProviderMonitoredSessionIndex
    ) async -> Bool {
        let resolvedWorkspaceId: String?
        if candidate.providerId == "antigravity",
           !candidate.requiresLiveSessionVerification,
           normalizedAntigravityWorkspaceId(candidate.workspaceId) == nil {
            resolvedWorkspaceId = await resolvedAntigravityWorkspaceId(for: candidate)
        } else {
            resolvedWorkspaceId = nil
        }
        return isCandidateManaged(
            candidate,
            monitored: monitored,
            resolvedWorkspaceId: resolvedWorkspaceId
        )
    }

    static func authenticateCandidate(
        _ candidate: ProviderAuthCandidate,
        localOnly: Bool = false,
        allowLocalMetadataFallback: Bool = false
    ) async throws -> (AccountCredential, ProviderUsage) {
        var copiedPath: String?
        var temporaryStageDir: URL?
        defer {
            if let dir = temporaryStageDir {
                try? FileManager.default.removeItem(at: dir)
            }
        }
        do {
            let credentialValue: String
            if candidate.authMethod == .authFile, candidate.shouldCopyFile {
                let effectiveSourcePath: String
                if let explicitSourcePath = candidate.sourcePath?.nilIfBlank {
                    effectiveSourcePath = explicitSourcePath
                } else {
                    let staged: (directoryURL: URL, fileURL: URL)?
                    do {
                        staged = try await stageDeferredAuthFileIfNeeded(for: candidate)
                    } catch let error as ProviderError
                        where !allowLocalMetadataFallback
                        && !candidate.requiresLiveSessionVerification
                        && error.code == "candidate_changed"
                        && error.metadata["reason"] == "live_workspace_mismatch" {
                        throw ProviderError("local_only_unavailable", error.message, metadata: error.metadata)
                    }
                    if let staged {
                        temporaryStageDir = staged.directoryURL
                        effectiveSourcePath = staged.fileURL.path
                    } else {
                        effectiveSourcePath = candidate.credentialValue
                    }
                }
                copiedPath = try copyImportedAuthFile(
                    providerId: candidate.providerId,
                    sourcePath: effectiveSourcePath,
                    suggestedName: candidate.title
                )
                if let dir = temporaryStageDir {
                    try? FileManager.default.removeItem(at: dir)
                    temporaryStageDir = nil
                }
                credentialValue = copiedPath ?? effectiveSourcePath
            } else {
                credentialValue = candidate.credentialValue
            }

            let storedSourcePath = AccountCredentialStore.persistentSourcePath(from: candidate.sourcePath) ?? ""

            var metadata: [String: String] = [
                "sourceIdentifier": candidate.sourceIdentifier,
                "sourcePath": storedSourcePath,
                "importedAt": SharedFormatters.iso8601String(from: Date()),
                "sessionFingerprint": candidate.sessionFingerprint ?? "",
                "identityScope": candidate.identityScope.rawValue
            ]
            if candidate.providerId == "antigravity",
               let workspaceId = normalizedAntigravityWorkspaceId(candidate.workspaceId) {
                metadata["projectId"] = workspaceId
                metadata["project_id"] = workspaceId
            }

            var credential = AccountCredential(
                providerId: candidate.providerId,
                accountLabel: candidate.title.nilIfBlank,
                authMethod: candidate.authMethod,
                credential: credentialValue,
                metadata: metadata
            )

            let usage: ProviderUsage
            if candidate.providerId == "antigravity", candidate.requiresLiveSessionVerification {
                do {
                    usage = try await validate(
                        credential: credential,
                        localOnly: localOnly,
                        allowLocalMetadataFallback: false
                    )
                } catch let error as ProviderError where error.code == "local_only_unavailable" {
                    throw ProviderError(
                        "candidate_changed",
                        "The active Antigravity IDE session changed or could not be verified during import. Refresh and select the session again."
                    )
                }
            } else {
                var validationCredential = credential
                if candidate.sourcePath?.nilIfBlank != nil,
                   (validationCredential.metadata["sourceIdentifier"] ?? "").hasPrefix("antigravity-ide:") {
                    validationCredential.metadata["sourceIdentifier"] = "file:\(candidate.sourcePath ?? "")"
                }
                usage = try await validate(
                    credential: validationCredential,
                    localOnly: localOnly,
                    allowLocalMetadataFallback: allowLocalMetadataFallback
                )
            }
            if candidate.providerId == "antigravity", candidate.capturesWorkspaceIdentity {
                let expectedWorkspace = normalizedAntigravityWorkspaceId(candidate.workspaceId)
                let usageWorkspace = normalizedAntigravityWorkspaceId(usage.extra["projectId"]?.value as? String)
                if let expectedWorkspace {
                    guard usageWorkspace == expectedWorkspace else {
                        throw ProviderError(
                            "candidate_changed",
                            "The active Antigravity workspace changed or could not be verified during import. Refresh and select the workspace again."
                        )
                    }
                } else if let usageWorkspace {
                    let isLocalMetadataFallback = (usage.extra["snapshotState"]?.value as? String) == "pending"
                    guard !candidate.requiresLiveSessionVerification, !isLocalMetadataFallback else {
                        throw ProviderError(
                            "candidate_changed",
                            "The active Antigravity workspace changed or could not be verified during import. Refresh and select the workspace again."
                        )
                    }
                    let resolvedProjectId = (usage.extra["projectId"]?.value as? String)?
                        .trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank ?? usageWorkspace
                    credential.metadata["projectId"] = resolvedProjectId
                    credential.metadata["project_id"] = resolvedProjectId
                }
            }
            return (credential, usage)
        } catch {
            if let copiedPath {
                try? FileManager.default.removeItem(atPath: copiedPath)
            }
            throw error
        }
    }

    static func authenticateManualCredential(
        providerId: String,
        authMethod: AuthMethod,
        value: String,
        suggestedLabel: String? = nil,
        apiRegion: ProviderAPIRegion = .auto
    ) async throws -> (AccountCredential, ProviderUsage) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ProviderError("missing_credential", "Credential value is empty.")
        }

        var metadata: [String: String] = [
            "sourceIdentifier": "manual:\(authMethod.rawValue):\(UUID().uuidString)",
            "importedAt": SharedFormatters.iso8601String(from: Date()),
            "identityScope": ProviderAuthCandidate.IdentityScope.sharedSource.rawValue
        ]
        if apiRegion != .auto {
            metadata[ProviderAPIRegion.metadataKey] = apiRegion.rawValue
        }
        // 与本地发现的 Key 候选同一指纹：之后再打开连接弹窗时，同一个 Key 会显示为「已在同步」。
        if authMethod == .apiKey {
            metadata["sessionFingerprint"] = tokenFingerprint(trimmed)
        }

        var credential = AccountCredential(
            providerId: providerId,
            accountLabel: suggestedLabel?.nilIfBlank,
            authMethod: authMethod,
            credential: trimmed,
            metadata: metadata
        )
        let usage = try await validate(credential: credential)
        // 自动探测成功后把实际命中区域写回，后续刷新直打对应端点。
        if let resolved = (usage.extra[ProviderAPIRegion.metadataKey]?.value as? String)?.nilIfBlank {
            credential.metadata[ProviderAPIRegion.metadataKey] = resolved
        }
        return (credential, usage)
    }

    // MARK: - Validation

    private static func validate(
        credential: AccountCredential,
        localOnly: Bool = false,
        allowLocalMetadataFallback: Bool = false
    ) async throws -> ProviderUsage {
        if localOnly, allowLocalMetadataFallback, credential.providerId != "antigravity" {
            if credential.authMethod == .authFile {
                return try validateLocalAuthFileMetadata(credential: credential)
            }
            let trimmed = credential.credential.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw ProviderError("missing_credential", "\(credential.providerId) credential is empty.")
            }
            var usage = ProviderUsage(
                provider: credential.providerId,
                label: credential.providerId.capitalized,
                accountId: credential.accountLabel?.nilIfBlank ?? credential.id
            )
            usage.accountEmail = credential.accountLabel?.nilIfBlank
            usage.fetchedAt = ""
            usage.extra["snapshotState"] = AnyCodable("pending")
            return usage
        }
        guard let provider = ProviderRegistry.provider(for: credential.providerId) as? any CredentialAcceptingProvider else {
            if localOnly, allowLocalMetadataFallback, credential.authMethod == .authFile {
                return try validateLocalAuthFileMetadata(credential: credential)
            }
            throw ProviderError("unsupported_provider", "\(credential.providerId) does not accept imported credentials.")
        }
        if localOnly, let antigravity = provider as? AntigravityProvider {
            let requiresConcreteProject = AntigravityProvider.normalizedProjectId(
                credential.metadata["projectId"] ?? credential.metadata["project_id"]
            ) != nil
            do {
                return try await antigravity.fetchUsage(
                    with: credential,
                    localOnly: true,
                    requireProjectMatch: requiresConcreteProject
                )
            } catch let error as ProviderError where allowLocalMetadataFallback && error.code == "local_only_unavailable" {
                let isIDESessionCredential = (credential.metadata["sourceIdentifier"] ?? "")
                    .hasPrefix("antigravity-ide:")
                if isIDESessionCredential, error.metadata["reason"] == "identity_conflict" {
                    throw ProviderError(
                        "candidate_changed",
                        "The active Antigravity IDE session or workspace changed before import. Refresh and select the session again."
                    )
                }
                return try validateLocalAuthFileMetadata(credential: credential)
            }
        }
        if localOnly, allowLocalMetadataFallback, credential.authMethod == .authFile {
            return try validateLocalAuthFileMetadata(credential: credential)
        }
        if localOnly, credential.providerId == "codex", credential.authMethod == .authFile {
            let candidateKey = CodexQuotaPollingPolicy.verifiedNativeIdentity(atPath: credential.credential)?.nativeKey
            let activeKey = CodexQuotaPollingPolicy.activeNativeIdentity()?.nativeKey
            if activeKey == nil || candidateKey != activeKey {
                return try validateLocalAuthFileMetadata(credential: credential)
            }
        }
        if let codex = provider as? CodexProvider, credential.authMethod == .authFile {
            return try await codex.fetchUsageForReconnect(with: credential)
        }
        return try await provider.fetchUsage(with: credential)
    }

    private static func validateLocalAuthFileMetadata(credential: AccountCredential) throws -> ProviderUsage {
        guard credential.authMethod == .authFile else {
            throw ProviderError("unsupported_auth_method", "\(credential.providerId) local metadata validation requires an auth file.")
        }
        let expandedPath = NSString(string: credential.credential).expandingTildeInPath
        guard let data = FileManager.default.contents(atPath: expandedPath),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ProviderError("invalid_auth_file", "Auth file could not be parsed as JSON.")
        }
        let tokens = json["tokens"] as? [String: Any]
        func nonEmptyString(_ value: Any?) -> String? {
            guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty else {
                return nil
            }
            return text
        }
        let providerId = credential.providerId.lowercased()
        switch providerId {
        case "antigravity":
            if let suspension = AntigravityAccountProtection.suspension(in: data) {
                throw suspension
            }
            func strictOptionalString(_ key: String) throws -> String? {
                guard let raw = json[key], !(raw is NSNull) else { return nil }
                guard let text = raw as? String else {
                    throw ProviderError("invalid_auth_file", "Antigravity auth file field '\(key)' must be a string.")
                }
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
            func strictOptionalBool(_ key: String) throws -> Bool? {
                guard let raw = json[key], !(raw is NSNull) else { return nil }
                guard let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
                    throw ProviderError("invalid_auth_file", "Antigravity auth file field '\(key)' must be a JSON boolean.")
                }
                return number.boolValue
            }
            _ = try strictOptionalString("type")
            let explicitAuthMode = try strictOptionalString("auth_mode")
            let localOnlyFlag = try strictOptionalBool("local_only")
            let explicitEmail = try strictOptionalString("email")
            let accessTokenSnake = try strictOptionalString("access_token")
            let accessTokenCamel = try strictOptionalString("accessToken")
            let refreshTokenSnake = try strictOptionalString("refresh_token")
            let refreshTokenCamel = try strictOptionalString("refreshToken")
            let projectIdSnake = try strictOptionalString("project_id")
            let projectIdCamel = try strictOptionalString("projectId")
            let isLocalOnlyMetadata = (localOnlyFlag != false)
                && ((localOnlyFlag == true
                    && (explicitAuthMode == nil || explicitAuthMode == "local_loopback_only"))
                    || explicitAuthMode == "local_loopback_only")
            let hasToken = accessTokenSnake != nil
                || accessTokenCamel != nil
                || refreshTokenSnake != nil
                || refreshTokenCamel != nil
            guard hasToken || (isLocalOnlyMetadata && explicitEmail != nil) else {
                throw ProviderError("missing_token", "Antigravity auth file is missing an OAuth token.")
            }
            let email = explicitEmail ?? (hasToken ? nonEmptyString(credential.accountLabel) : nil)
            let projectId = projectIdSnake ?? projectIdCamel
            var usage = ProviderUsage(
                provider: "antigravity",
                label: "Antigravity",
                accountId: email ?? credential.id
            )
            usage.accountEmail = email
            usage.fetchedAt = ""
            usage.extra["snapshotState"] = AnyCodable("pending")
            if let projectId {
                usage.extra["projectId"] = AnyCodable(projectId)
            }
            return usage
        case "codex":
            guard nonEmptyString(json["OPENAI_API_KEY"]) == nil else {
                throw ProviderError("api_key_mode", "Codex auth file is configured for API key mode.")
            }
            let hasToken = nonEmptyString(tokens?["access_token"]) != nil
                || nonEmptyString(tokens?["accessToken"]) != nil
                || nonEmptyString(tokens?["refresh_token"]) != nil
                || nonEmptyString(tokens?["refreshToken"]) != nil
                || nonEmptyString(json["access_token"]) != nil
                || nonEmptyString(json["accessToken"]) != nil
                || nonEmptyString(json["refresh_token"]) != nil
                || nonEmptyString(json["refreshToken"]) != nil
            guard hasToken else {
                throw ProviderError("missing_token", "Codex auth file is missing OAuth tokens.")
            }
            let identity = CodexAccountIdentity(authJSON: json)
            let planRaw = CodexAccountIdentity.effectiveDisplayPlanType(fromAuthJSON: json)
            var usage = ProviderUsage(
                provider: "codex",
                label: "Codex",
                accountId: identity.accountId
            )
            usage.accountEmail = identity.email ?? nonEmptyString(credential.accountLabel)
            usage.accountPlan = CodexProvider.planDisplayName(forRaw: planRaw)
            usage.fetchedAt = ""
            if let userId = identity.userId {
                usage.extra["userId"] = AnyCodable(userId)
            }
            usage.extra["snapshotState"] = AnyCodable("pending")
            return usage
        default:
            let hasToken = nonEmptyString(tokens?["access_token"] ?? tokens?["accessToken"]) != nil
                || nonEmptyString(tokens?["refresh_token"] ?? tokens?["refreshToken"]) != nil
                || nonEmptyString(json["access_token"] ?? json["accessToken"]) != nil
                || nonEmptyString(json["refresh_token"] ?? json["refreshToken"]) != nil
            guard hasToken else {
                throw ProviderError("missing_token", "\(credential.providerId) auth file is missing OAuth tokens.")
            }
            let email = nonEmptyString(json["email"]) ?? nonEmptyString(credential.accountLabel)
            let accountId = nonEmptyString(json["account_id"] ?? json["accountId"] ?? json["project_id"] ?? json["projectId"])
            var usage = ProviderUsage(
                provider: credential.providerId,
                label: credential.providerId.capitalized,
                accountId: accountId
            )
            usage.accountEmail = email
            usage.fetchedAt = ""
            usage.extra["snapshotState"] = AnyCodable("pending")
            return usage
        }
    }

    // MARK: - Import Persistence

    private static func stageDeferredAuthFileIfNeeded(
        for candidate: ProviderAuthCandidate
    ) async throws -> (directoryURL: URL, fileURL: URL)? {
        guard candidate.providerId == "antigravity",
              candidate.sourceIdentifier.hasPrefix("antigravity-ide:"),
              candidate.sourcePath?.nilIfBlank == nil else {
            return nil
        }
        guard candidate.capturesWorkspaceIdentity else {
            throw ProviderError(
                "candidate_changed",
                "The active Antigravity workspace could not be verified before import. Refresh and select the workspace again."
            )
        }
        let expectedWorkspace = normalizedAntigravityWorkspaceId(candidate.workspaceId)
        let liveSession: AntigravityProvider.LocalActiveSessionInfo?
        if let antigravity = ProviderRegistry.provider(for: "antigravity") as? AntigravityProvider {
            switch await antigravity.probeLocalActiveSessionResult(
                allowCached: false,
                resolveSummaryProject: candidate.requiresLiveSessionVerification
            ) {
            case .session(let session):
                liveSession = session
            case .conflict:
                throw ProviderError(
                    "candidate_changed",
                    "The active Antigravity IDE session or workspace changed before import. Refresh and select the session again."
                )
            case .unavailable:
                liveSession = nil
            }
        } else {
            liveSession = nil
        }
        return try stageAntigravityIDECandidate(
            expectedSourceIdentifier: candidate.sourceIdentifier,
            liveSessionOverride: liveSession,
            requiresLiveSessionVerification: candidate.requiresLiveSessionVerification,
            expectedStorageUserScope: candidate.storageUserScope,
            expectedWorkspaceId: expectedWorkspace
        )
    }

    private static func copyImportedAuthFile(
        providerId: String,
        sourcePath: String,
        suggestedName: String
    ) throws -> String {
        let sourceURL = URL(fileURLWithPath: sourcePath)
        let data: Data
        let normalizedProviderID = providerId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if providerId == "droid",
           let normalizedData = DroidProvider.managedSessionData(from: sourcePath) {
            data = normalizedData
        } else if normalizedProviderID == "gemini" {
            data = try GeminiCredentialBridge.makeNativePayload(
                from: Data(contentsOf: sourceURL, options: .mappedIfSafe)
            )
        } else if normalizedProviderID == "antigravity" {
            let rawData = try Data(contentsOf: sourceURL)
            guard let sourceJSON = try? JSONSerialization.jsonObject(with: rawData) as? [String: Any] else {
                throw ProviderError("invalid_auth_file", "Antigravity auth file could not be parsed as a JSON object.")
            }
            if let suspension = AntigravityAccountProtection.suspension(in: rawData) {
                throw suspension
            }
            func strictOptionalString(_ key: String) throws -> String? {
                guard let raw = sourceJSON[key], !(raw is NSNull) else { return nil }
                guard let text = raw as? String else {
                    throw ProviderError("invalid_auth_file", "Antigravity auth file field '\(key)' must be a string.")
                }
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
            func strictOptionalBool(_ key: String) throws -> Bool? {
                guard let raw = sourceJSON[key], !(raw is NSNull) else { return nil }
                guard let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
                    throw ProviderError("invalid_auth_file", "Antigravity auth file field '\(key)' must be a JSON boolean.")
                }
                return number.boolValue
            }
            let explicitType = try strictOptionalString("type")?.lowercased()
            if let explicitType,
               !["antigravity", "google-antigravity"].contains(explicitType) {
                throw ProviderError("invalid_auth_file", "Auth file type '\(explicitType)' is not an Antigravity credential.")
            }
            let explicitAuthMode = try strictOptionalString("auth_mode")
            if let explicitAuthMode, explicitAuthMode != "local_loopback_only" {
                throw ProviderError("invalid_auth_file", "Unsupported Antigravity auth_mode '\(explicitAuthMode)'.")
            }
            let localOnlyFlag = try strictOptionalBool("local_only")
            if localOnlyFlag == false && explicitAuthMode == "local_loopback_only" {
                throw ProviderError("invalid_auth_file", "Conflicting Antigravity local_only=false with auth_mode=local_loopback_only.")
            }
            let explicitEmail = try strictOptionalString("email")
            let accessTokenSnake = try strictOptionalString("access_token")
            let accessTokenCamel = try strictOptionalString("accessToken")
            let refreshTokenSnake = try strictOptionalString("refresh_token")
            let refreshTokenCamel = try strictOptionalString("refreshToken")
            let projectIdSnake = try strictOptionalString("project_id")
            let projectIdCamel = try strictOptionalString("projectId")

            let isValidTokenlessEnvelope = (localOnlyFlag != false)
                && ((localOnlyFlag == true) || explicitAuthMode == "local_loopback_only")
                && explicitEmail != nil
            let isTypedAntigravity = explicitType == "antigravity" || explicitType == "google-antigravity"
            let hasLegacyToken = accessTokenSnake != nil
                || accessTokenCamel != nil
                || refreshTokenSnake != nil
                || refreshTokenCamel != nil
            let isValidLegacyEnvelope = isTypedAntigravity && hasLegacyToken && explicitEmail != nil
            guard isValidTokenlessEnvelope || isValidLegacyEnvelope else {
                throw ProviderError("invalid_auth_file", "Antigravity auth file must include an explicit email and either local-only metadata or typed Antigravity credentials.")
            }
            var sanitized: [String: Any] = [
                "auth_mode": "local_loopback_only",
                "local_only": true,
                "email": explicitEmail!
            ]
            let rawProject = projectIdSnake ?? projectIdCamel
            if let projectId = rawProject,
               !["unknown", "aicode-consumers"].contains(projectId.lowercased()) {
                sanitized["project_id"] = projectId
            }
            data = try JSONSerialization.data(withJSONObject: sanitized, options: [.prettyPrinted, .sortedKeys])
        } else {
            data = try Data(contentsOf: sourceURL)
        }
        let directory = try managedImportDirectory(for: providerId)
        let stem = sanitizedFilenameStem(suggestedName)
        let filename = "\(stem)-\(DateFormat.string(from: Date(), format: "yyyyMMdd-HHmmss"))-\(UUID().uuidString).json"
        let destinationURL = directory.appendingPathComponent(filename)
        try CodexCredentialPolicy.writePrivateAuthData(data, to: destinationURL)
        return destinationURL.path
    }

    private static func managedImportDirectory(for providerId: String) throws -> URL {
        let root = try ProviderManagedImportStore.managedImportsRootDirectory()
        let directory = root.appendingPathComponent(providerId, isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        return directory
    }
}
