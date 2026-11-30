import Darwin
import Foundation
import Network
import SQLite3
import QuotaBackend

@main
struct AccountIdentityRegression {
    static var assertions = 0

    static func check(_ condition: @autoclosure () -> Bool, _ message: String, line: UInt = #line) {
        assertions += 1
        guard condition() else { fatalError("\(message) (line \(line))") }
    }

    static func credential(_ id: String, workspace: String = "business-1", user: String = "member-a", email: String = "a@example.invalid", path: String? = nil) -> AccountCredential {
        AccountCredential(id: id, providerId: "codex", accountLabel: email, authMethod: .authFile,
                          credential: path ?? "/tmp/identity-fixtures/\(id)/auth.json", metadata: [
                            "accountId": workspace, "workspaceUserId": user, "accountEmail": email,
                            "sourcePath": "/tmp/shared-codex/auth.json", "accountPlan": "business"
                          ])
    }

    static func live(_ credential: AccountCredential, failed: Bool = false) throws -> ProviderData {
        var usage = ProviderUsage(provider: "codex", label: "Codex")
        usage.usageAccountId = credential.metadata["accountId"]
        usage.accountEmail = credential.metadata["accountEmail"]
        usage.accountPlan = "Business"
        usage.extra["userId"] = AnyCodable(credential.metadata["workspaceUserId"] ?? "")
        var summary = UsageNormalizer.normalize(provider: CodexProvider(), usage: usage)
        summary.id = "codex:cred:\(credential.id)"
        summary.sourceFilePath = credential.credential
        if failed { summary.status = "error"; summary.errorCode = "refresh_token_expired" }
        return try JSONDecoder().decode(ProviderData.self, from: JSONEncoder().encode(summary))
    }

    static func entry(_ provider: ProviderData, store: AccountStore) -> ProviderAccountEntry {
        ProviderAccountEntry(id: provider.id, providerId: "codex", providerTitle: "Codex", providerSubtitle: nil,
                             liveProvider: provider, storedAccount: store.accountRegistry.first {
            AccountIdentityPolicy.matchesLive(stored: $0, provider: provider)
        })
    }

    static func decodePersistedHiddenFlag(from vaultURL: URL) throws -> Bool? {
        let reopened = QuotaBackend.AccountCredentialStore(
            readVaultData: {
                guard FileManager.default.fileExists(atPath: vaultURL.path) else { return nil }
                return try Data(contentsOf: vaultURL)
            },
            writeVaultData: { _ in }
        )
        guard let data = reopened.loadAuxiliaryData(forKey: "providerAccounts.registry") else { return nil }
        let rows = try JSONDecoder().decode([StoredProviderAccount].self, from: data)
        return rows.first?.isHidden
    }

    @MainActor
    static func runSection12ChildWrite(vaultFileURL: URL, writeLogURL: URL) async throws {
        final class ChildWriteController: @unchecked Sendable {
            private let lock = NSLock()
            let preLockSem = DispatchSemaphore(value: 0)
            private var trapNextNonHidden = true
            private var _didTrap = false
            private var _staleReleased = false
            private var _staleDone = false
            private var _staleSuperseded = false
            let logURL: URL

            init(logURL: URL) { self.logURL = logURL }
            var didTrap: Bool { lock.withLock { _didTrap } }
            var staleDone: Bool { lock.withLock { _staleDone } }
            var staleSuperseded: Bool { lock.withLock { _staleSuperseded } }

            func beforeLock(_ accounts: [StoredProviderAccount]) {
                let isHidden = accounts.first?.isHidden == true
                let shouldTrap: Bool = lock.withLock {
                    if !isHidden && trapNextNonHidden {
                        trapNextNonHidden = false
                        _didTrap = true
                        return true
                    }
                    return false
                }
                if shouldTrap {
                    _ = preLockSem.wait(timeout: .now() + 5)
                }
            }

            func recordPhysicalWrite(_ accounts: [StoredProviderAccount]) {
                let line = ((accounts.first?.isHidden == true) ? "true" : "false") + "\n"
                lock.withLock {
                    if let handle = try? FileHandle(forWritingTo: logURL) {
                        defer { try? handle.close() }
                        _ = try? handle.seekToEnd()
                        try? handle.write(contentsOf: Data(line.utf8))
                    } else {
                        try? Data(line.utf8).write(to: logURL)
                    }
                }
            }

            func afterLock(_ accounts: [StoredProviderAccount], _ outcome: AccountRegistrySaveOutcome) {
                lock.withLock {
                    guard accounts.first?.isHidden == false, _staleReleased else { return }
                    _staleDone = true
                    if case .superseded(_, let committed) = outcome {
                        _staleSuperseded = committed?.first?.isHidden == true
                    }
                }
            }

            func releaseStale() {
                lock.withLock { _staleReleased = true }
                preLockSem.signal()
            }
        }

        let controller = ChildWriteController(logURL: writeLogURL)
        SecureAccountVault.shared.configureTestHooks(
            backingFileURL: vaultFileURL,
            beforeAcquireLock: { accounts, _ in controller.beforeLock(accounts) },
            onPhysicalWrite: { _, accounts in controller.recordPhysicalWrite(accounts) },
            afterReleaseLock: { accounts, _, outcome in controller.afterLock(accounts, outcome) }
        )

        let cred = credential(
            "child-sec12",
            workspace: "ws-child12",
            user: "user-child12",
            email: "child12@example.invalid",
            path: "/tmp/identity-fixtures/child12/auth.json"
        )
        AccountCredentialStore.shared.credentials = [cred]
        let liveCred = try live(cred)
        let store = AccountStore.shared
        await AccountRegistryRefreshWorker.shared.configurePersistForTesting(debounceNanoseconds: 15_000_000)

        await store.reconcileAccountRegistry(with: [liveCred])
        for _ in 0..<100 {
            if controller.didTrap { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        check(controller.didTrap, "[§12.1b-child] stale background write reached pre-lock boundary")

        var callbackFired = false
        store.hideAccount(entry(liveCred, store: store), onPostRegistryChange: { callbackFired = true })
        check(callbackFired, "[§12.1b-child] hideAccount callback fired")

        controller.releaseStale()
        for _ in 0..<200 {
            if controller.staleDone { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        check(controller.staleDone && controller.staleSuperseded, "[§12.1b-child] stale writer returned superseded without overwriting disk")
    }

    @MainActor
    static func runSection12ChildReopen(vaultFileURL: URL) {
        SecureAccountVault.shared.configureTestHooks(backingFileURL: vaultFileURL)
        let store = AccountStore.shared
        check(
            store.accountRegistry.count == 1 && store.accountRegistry.first?.isHidden == true,
            "[§12.1b-reopen] fresh process AccountStore.init reloads isHidden=true"
        )
    }

    @MainActor static func main() async throws {
        let cliArgs = CommandLine.arguments
        if cliArgs.count >= 4 && cliArgs[1] == "--section12-child-write" {
            try await runSection12ChildWrite(
                vaultFileURL: URL(fileURLWithPath: cliArgs[2]),
                writeLogURL: URL(fileURLWithPath: cliArgs[3])
            )
            Darwin._exit(0)
        }
        if cliArgs.count >= 3 && cliArgs[1] == "--section12-child-reopen" {
            runSection12ChildReopen(vaultFileURL: URL(fileURLWithPath: cliArgs[2]))
            Darwin._exit(0)
        }

        let store = AccountStore.shared
        let fingerprintA = ProviderAuthManager.codexSessionFingerprint(from: ["account_id": "business-1", "chatgpt_user_id": "a", "email": "same@example.invalid"])!
        let fingerprintB = ProviderAuthManager.codexSessionFingerprint(from: ["account_id": "business-1", "chatgpt_user_id": "b", "email": "same@example.invalid"])!
        let fingerprintC = ProviderAuthManager.codexSessionFingerprint(from: ["account_id": "business-2", "chatgpt_user_id": "a", "email": "same@example.invalid"])!
        check(Set([fingerprintA, fingerprintB, fingerprintC]).count == 3, "自动发现指纹区分用户及空间")
        let monitored = ProviderMonitoredSessionIndex(sourceIdentifiers: ["shared-path"], sessionFingerprints: [fingerprintA], accountHandles: ["same@example.invalid"])
        func candidate(_ fingerprint: String) -> ProviderAuthCandidate {
            ProviderAuthCandidate(id: "test", providerId: "codex", sourceIdentifier: "shared-path", sessionFingerprint: fingerprint,
                title: "same@example.invalid", subtitle: nil, detail: "", modifiedAt: nil, authMethod: .authFile,
                credentialValue: "/tmp/auth.json", sourcePath: "/tmp/auth.json", shouldCopyFile: true, identityScope: .sharedSource)
        }
        check(ProviderAuthManager.isCandidateManaged(candidate(fingerprintA), monitored: monitored), "自动发现跳过已监控的同一身份")
        check(!ProviderAuthManager.isCandidateManaged(candidate(fingerprintB), monitored: monitored), "相同邮箱和路径不能抑制新成员")
        check(!ProviderAuthManager.isCandidateManaged(candidate(fingerprintC), monitored: monitored), "相同邮箱和路径不能抑制新空间")
        check(!ProviderAuthManager.isCandidateManaged(candidate("business-1"), monitored: monitored), "旧版空间指纹不得视为完整身份")
        let a = credential("a")
        let b = credential("b", user: "member-b", email: "b@example.invalid")
        let c = credential("c", workspace: "business-2")
        let p = credential("personal", workspace: "personal-a")
        for value in [a, b, c, p] {
            try AccountCredentialStore.shared.saveCredential(value)
            check(store.saveAccount(providerId: "codex", email: value.accountLabel!, displayName: "同名空间",
                                    accountId: value.metadata["accountId"], credentialId: value.id,
                                    ensureProviderSelected: { _ in }), "保存成功")
        }
        check(store.accountRegistry.count == 4, "同空间成员/同邮箱多空间必须各自保存")
        check(Set(store.accountRegistry.compactMap(\.credentialId)).count == 4, "凭据不能被替换")
        let liveA = try live(a), liveB = try live(b), liveC = try live(c), liveP = try live(p)
        check(liveA.workspaceUserId == "member-a", "用户 ID 必须跨服务 JSON 传到 UI")
        check(Set([liveA, liveB, liveC, liveP].map(AccountIdentityPolicy.liveIdentityKey(for:))).count == 4, "UI 分组必须独立")
        check(!AccountIdentityPolicy.codexLiveAccountsMatch(liveA, liveB), "单卡刷新不可匹配其他成员")
        check(!AccountIdentityPolicy.codexLiveAccountsMatch(liveA, liveC), "单卡刷新不可按邮箱跨空间匹配")
        for order in [[liveA, liveB, liveC, liveP], [liveP, liveC, liveB, liveA]] {
            await store.reconcileAccountRegistry(with: order)
            check(store.accountRegistry.count == 4, "刷新顺序不可影响账号数量")
            for provider in order {
                check(store.accountRegistry.filter { AccountIdentityPolicy.matchesLive(stored: $0, provider: provider) }.count == 1, "每条 live 只匹配一条存储")
            }
        }
        let failedA = try live(a, failed: true)
        await store.reconcileAccountRegistry(with: [failedA, liveB, liveC, liveP])
        check(store.accountRegistry.count == 4, "某成员失败不丢失账号")
        check(store.matchingCredentials(for: entry(liveA, store: store)).map(\.id) == ["a"], "凭据查找只命中当前成员")
        check(store.matchingStoredAccountIndices(for: entry(liveA, store: store)).count == 1, "隐藏删除只能选中当前成员")

        store.hideAccount(entry(liveA, store: store), onPostRegistryChange: {})
        check(store.hiddenAccounts().count == 1, "只隐藏指定成员")
        check(!store.hasHiddenRegistryMatch(providerId: "codex", normalizedEmail: b.accountLabel,
                                            normalizedAccountId: "business-1", sourceFilePath: b.credential,
                                            workspaceUserId: "member-b"), "隐藏 A 不抑制 B")
        await store.reconcileAccountRegistry(with: [liveA, liveB, liveC, liveP])
        check(store.hiddenAccounts().count == 1, "自动刷新不可取消隐藏")
        let hidden = store.hiddenAccounts()[0]
        check(hidden.workspaceUserId == "member-a", "隐藏记录保留成员身份")
        store.restoreAccount(hidden.id, onRestored: { _ in })
        check(store.hiddenAccounts().isEmpty, "恢复指定成员")

        store.deleteAccount(entry(liveA, store: store), onPostRegistryDelete: {})
        check(AccountCredentialStore.shared.loadCredentials(for: "codex").map(\.id).sorted() == ["b", "c", "personal"], "删除 A 不可删除 B/C")
        check(store.accountRegistry.filter(\.isPermanentlyRemoved).count == 1, "仅 A 留下删除记录")
        check(store.accountRegistry.filter { !$0.isHidden }.count == 3, "其他三个账号继续监控")
        await store.reconcileAccountRegistry(with: [liveA, liveB, liveC, liveP])
        check(store.accountRegistry.filter { !$0.isHidden }.count == 3, "删除前发出的旧请求不能复活 A")
        try AccountCredentialStore.shared.saveCredential(a)
        check(store.saveAccount(providerId: "codex", email: a.accountLabel!, displayName: nil, accountId: "business-1",
                                credentialId: "a", ensureProviderSelected: { _ in }), "重新添加 A")
        check(store.accountRegistry.count == 4 && !store.accountRegistry.contains(where: \.isHidden), "重新添加只复活 A、不重复")

        let onlyA = store.accountRegistry.filter { $0.credentialId == "a" }
        let lookup = Dictionary(uniqueKeysWithValues: [a, b, c].map { ($0.id, $0) })
        check(AccountIdentityPolicy.codexSubscriptionAlreadyContains(identity: CodexAccountIdentity(credential: a), sourcePath: a.credential,
                registry: onlyA, credentialLookup: lookup, respectRemoval: false), "CPA 相同账号重复添加应跳过")
        check(!AccountIdentityPolicy.codexSubscriptionAlreadyContains(identity: CodexAccountIdentity(credential: b), sourcePath: a.credential,
                registry: onlyA, credentialLookup: lookup, respectRemoval: false), "CPA 同空间其他成员不能被已存在判定挡住")
        check(!AccountIdentityPolicy.codexSubscriptionAlreadyContains(identity: CodexAccountIdentity(credential: c), sourcePath: a.credential,
                registry: onlyA, credentialLookup: lookup, respectRemoval: false), "CPA 同邮箱其他空间不能被挡住")
        var removedA = onlyA[0]
        removedA.isHidden = true
        removedA.isPermanentlyRemoved = true
        check(AccountIdentityPolicy.codexSubscriptionAlreadyContains(identity: CodexAccountIdentity(credential: a), sourcePath: a.credential,
                registry: [removedA], credentialLookup: lookup, respectRemoval: true), "自动补回尊重 A 的删除记录")
        check(!AccountIdentityPolicy.codexSubscriptionAlreadyContains(identity: CodexAccountIdentity(credential: b), sourcePath: a.credential,
                registry: [removedA], credentialLookup: lookup, respectRemoval: true), "A 的删除记录不能阻挡 B 的补回")
        check(!AccountIdentityPolicy.codexSubscriptionAlreadyContains(identity: CodexAccountIdentity(credential: a), sourcePath: a.credential,
                registry: [removedA], credentialLookup: lookup, respectRemoval: false), "显式添加允许复活 A")

        let sharedA = credential("path-a", path: "/tmp/same/auth.json")
        let sharedB = credential("path-b", user: "member-b", email: "b@example.invalid", path: "/tmp/same/auth.json")
        let sharedC = credential("path-c", workspace: "business-2", path: "/tmp/same/auth.json")
        let sharedLiveA = try live(sharedA), sharedLiveB = try live(sharedB), sharedLiveC = try live(sharedC)
        check(!AccountIdentityPolicy.codexLiveAccountsMatch(sharedLiveA, sharedLiveB), "共享路径不能覆盖用户冲突")
        check(!AccountIdentityPolicy.codexLiveAccountsMatch(sharedLiveA, sharedLiveC), "共享路径不能覆盖工作区冲突")

        let encoded = try JSONEncoder().encode(store.accountRegistry)
        let restored = try JSONDecoder().decode([StoredProviderAccount].self, from: encoded)
        check(restored == store.accountRegistry, "持久化往返保留所有身份字段")
        var legacy = try JSONSerialization.jsonObject(with: encoded) as! [[String: Any]]
        for index in legacy.indices { legacy[index].removeValue(forKey: "workspaceUserId") }
        store.accountRegistry = try JSONDecoder().decode([StoredProviderAccount].self, from: JSONSerialization.data(withJSONObject: legacy))
        _ = store.normalizeAccountRegistryAgainstCredentials()
        check(store.accountRegistry.count == 4 && store.accountRegistry.allSatisfy { $0.workspaceUserId != nil }, "旧数据从对应凭据补全身份")
        await store.reconcileAccountRegistry(with: [liveA, liveB, liveC, liveP])
        check(store.accountRegistry.count == 4, "旧数据升级后不合并、不重复")

        var usage = ProviderUsage(provider: "codex", label: "Codex")
        usage.usageAccountId = "business-1"
        usage.accountEmail = "a@example.invalid"
        usage.accountPlan = "Pro"
        usage.extra["userId"] = AnyCodable("member-a")
        try store.registerAuthenticatedCredential(credential("a-new"), usage: usage, note: nil, providerDisplayTitle: "Codex",
            insertImmediateProviderData: { _, _, _, _ in }, ensureProviderSelected: { _ in })
        check(store.accountRegistry.count == 4, "重复登录/套餐变化不创建重复账号")
        check(AccountCredentialStore.shared.credentials.count == 4, "同身份重新登录复用原凭据")
        check(store.accountRegistry.contains { $0.credentialId == "b" && $0.email == "b@example.invalid" }, "A 重新登录不能修改 B")
        let legacyIndex = store.accountRegistry.firstIndex { $0.credentialId == "b" }!
        store.accountRegistry[legacyIndex].accountId = "member-b"
        store.accountRegistry[legacyIndex].workspaceUserId = "old-subject-b"
        await store.reconcileAccountRegistry(with: [liveB])
        check(store.accountRegistry.count == 4, "旧版错误字段更新不能产生重复卡片")
        check(store.accountRegistry[legacyIndex].accountId == "business-1"
              && store.accountRegistry[legacyIndex].workspaceUserId == "member-b", "用已验证凭据修复旧注册表身份")
        var didCallPostDeleteOnFailure = false
        AccountCredentialStore.shared.shouldFailDelete = true
        store.deleteAccount(entry(liveB, store: store), onPostRegistryDelete: { didCallPostDeleteOnFailure = true })
        AccountCredentialStore.shared.shouldFailDelete = false
        check(!didCallPostDeleteOnFailure, "凭据删除失败时不触发删除成功回调")
        check(AccountCredentialStore.shared.credentials.contains(where: { $0.id == "b" }), "凭据删除失败时保留存储凭据")
        check(store.accountRegistry.contains(where: { $0.credentialId == "b" && !$0.isHidden }), "凭据删除失败时保留注册表账号")

        // R1: 批量删除部分失败时，回调与返回值仅包含真正删除成功的账号（C），保留失败账号（B）且不清理托管文件。
        ProviderManagedImportStore.cleanupInvocations = 0
        ProviderManagedImportStore.deletedCleanupCredentialIDs = []
        AccountCredentialStore.shared.failedDeleteIDs = ["b"]
        var callbackDeletedIDs: [String] = []
        let returnedDeleted = store.deleteAccounts([entry(liveB, store: store), entry(liveC, store: store)]) { deletedEntries in
            callbackDeletedIDs = deletedEntries.map(\.id)
        }
        AccountCredentialStore.shared.failedDeleteIDs = []
        check(callbackDeletedIDs == [liveC.id] && returnedDeleted.map(\.id) == [liveC.id],
              "R1: 批量删除部分成功时仅向回调和返回值传递成功删除的账号 C")
        check(store.accountRegistry.contains(where: { $0.credentialId == "b" && !$0.isHidden }),
              "R1: 批量删除中失败的账号 B 仍在可见注册表中")
        check(AccountCredentialStore.shared.credentials.contains(where: { $0.id == "b" }),
              "R1: 批量删除中失败的凭据 B 仍保留在存储中")
        check(!AccountCredentialStore.shared.credentials.contains(where: { $0.id == "c" }),
              "R1: 批量删除中成功的凭据 C 已被移除")
        check(ProviderManagedImportStore.cleanupInvocations == 0,
              "R1: 存在未删除成功的凭据时不触发托管导入清理")

        let remainingDeleted = store.deleteAccounts([entry(liveB, store: store)]) { deletedEntries in
            callbackDeletedIDs = deletedEntries.map(\.id)
        }
        check(callbackDeletedIDs == [liveB.id] && remainingDeleted.map(\.id) == [liveB.id],
              "R1: 重试删除 B 成功后回调仅传递 B")
        check(ProviderManagedImportStore.cleanupInvocations == 1
              && ProviderManagedImportStore.deletedCleanupCredentialIDs == ["b"],
              "R1: 全部请求凭据删除成功后仅针对被删凭据触发托管导入清理")
        check(Set(store.accountRegistry.filter { !$0.isHidden }.compactMap(\.credentialId)) == ["a", "personal"], "批量删除仅移除选中的成员与空间")
        check(Set(AccountCredentialStore.shared.credentials.map(\.id)) == ["a", "personal"], "批量删除保留未选中凭据")

        // R4: 单个账号关联多条凭据时，即使底层持久化在删除失败后也无法写入（persistent write failure），单次原子批量删除也不会丢失第一条凭据。
        let aDuplicate = credential("a-dup")
        try AccountCredentialStore.shared.saveCredential(aDuplicate)
        let entryA = entry(liveA, store: store)
        check(store.matchingCredentials(for: entryA).map(\.id).sorted() == ["a", "a-dup"],
              "R4: 账号 A 同时匹配两条凭据（a 与 a-dup）")
        AccountCredentialStore.shared.failedDeleteIDs = ["a-dup"]
        AccountCredentialStore.shared.failSavesAfterDeleteFailure = true
        var didCallR4Callback = false
        let r4FailedDeleted = store.deleteAccounts([entryA]) { _ in
            didCallR4Callback = true
        }
        check(r4FailedDeleted.isEmpty && !didCallR4Callback,
              "R4: 多凭据账号在持久化写入失败时整体报未删除且不触发回调")
        check(AccountCredentialStore.shared.credentials.filter { ["a", "a-dup"].contains($0.id) }.map(\.id).sorted() == ["a", "a-dup"],
              "R4: 持久化持续失败时不会因部分删除而丢失第一条凭据 a")
        check(store.accountRegistry.contains(where: { $0.credentialId == "a" && !$0.isHidden }),
              "R4: 失败后账号 A 仍保持可见")
        AccountCredentialStore.shared.failedDeleteIDs = []
        AccountCredentialStore.shared.failSavesAfterDeleteFailure = false
        AccountCredentialStore.shared.writeFailureActive = false
        try AccountCredentialStore.shared.deleteCredentials([aDuplicate])
        check(Set(AccountCredentialStore.shared.credentials.map(\.id)) == ["a", "personal"],
              "R4: 恢复写入后可单次清理测试副本凭据")

        // 相同邮箱的残缺历史数据不能通过兜底分支抢占另一个明确的成员。
        var oldA = onlyA[0]
        oldA.credentialId = nil
        oldA.workspaceUserId = nil
        let sameEmailB = StoredProviderAccount(id: "same-email-b", providerId: "codex", email: oldA.email,
            displayName: nil, note: nil, accountId: "business-1", providerResultId: "codex:saved-member-b",
            credentialId: nil, createdAt: oldA.createdAt, lastSeenAt: nil,
            sourceFilePath: "/tmp/legacy-b/auth.json", workspaceUserId: "member-b")
        var memberB = credential("ambiguous-b", user: "member-b")
        memberB.metadata["accountEmail"] = oldA.email
        let memberBLive = try live(memberB)
        check(AccountIdentityPolicy.bestStoredAccountIndex(in: [oldA, sameEmailB], for: memberBLive,
                excluding: [], allowUnseenCredentialFallback: false) == 1, "完整原生身份优先于旧邮箱关联，卡片顺序不影响归属")
        check(AccountIdentityPolicy.bestStoredAccountIndex(in: [oldA, sameEmailB], for: memberBLive,
                excluding: [sameEmailB.id], allowUnseenCredentialFallback: false) == nil, "已消费的精确身份不能退到其他历史记录")
        var incompleteJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(memberBLive)) as! [String: Any]
        incompleteJSON.removeValue(forKey: "workspaceUserId")
        incompleteJSON["id"] = "codex:legacy-ambiguous"
        incompleteJSON["sourceFilePath"] = "/tmp/ambiguous/auth.json"
        let incompleteLive = try JSONDecoder().decode(ProviderData.self, from: JSONSerialization.data(withJSONObject: incompleteJSON))
        let completeA = onlyA[0]
        store.accountRegistry = [completeA, sameEmailB]
        check(AccountIdentityPolicy.bestStoredAccountIndex(in: store.accountRegistry, for: incompleteLive,
                excluding: [], allowUnseenCredentialFallback: false) == nil, "残缺结果存在多个候选时不猜测归属")
        await store.reconcileAccountRegistry(with: [incompleteLive])
        check(store.accountRegistry[0] == completeA && store.accountRegistry[1] == sameEmailB, "协调兜底不能绕过歧义检查覆盖任何成员")

        // Claude 的名称不是身份；相同名称的两个目录必须分别登记。
        var claudeLive: [ProviderData] = []
        for suffix in ["personal", "work"] {
            let profile = ClaudeSubscriptionProfile(configDirectory: "/tmp/claude-identity-fixture/\(suffix)", name: "同名配置")
            let reference = AccountCredential(providerId: "claude-subscription", accountLabel: profile.name,
                authMethod: .auto, credential: profile.configDirectory,
                metadata: ["sourceKind": "claude-cli-profile", "accountId": profile.id])
            var usage = ProviderUsage(provider: "claude-subscription", label: "Claude", accountId: profile.id)
            usage.accountName = profile.name
            usage.extra["profileDirectory"] = AnyCodable(profile.configDirectory)
            usage.extra["snapshotState"] = AnyCodable("waiting")
            try store.registerAuthenticatedCredential(reference, usage: usage, note: nil, providerDisplayTitle: "Claude",
                insertImmediateProviderData: { _, id, _, usage in
                    var summary = UsageNormalizer.normalize(provider: ClaudeSubscriptionProvider(), usage: usage)
                    summary.id = "claude-subscription:cred:\(id)"
                    if let value = try? JSONDecoder().decode(ProviderData.self, from: JSONEncoder().encode(summary)) { claudeLive.append(value) }
                }, ensureProviderSelected: { _ in })
        }
        check(store.accountRegistry.filter { $0.providerId == "claude-subscription" }.count == 2, "Claude 同名目录不合并")
        check(AccountCredentialStore.shared.loadCredentials(for: "claude-subscription").count == 2, "Claude 两个目录引用不替换")
        check(Set(claudeLive.map(AccountIdentityPolicy.liveIdentityKey(for:))).count == 2, "Claude 刷新结果独立归属")
        await store.reconcileAccountRegistry(with: claudeLive)
        check(store.accountRegistry.filter { $0.providerId == "claude-subscription" }.count == 2, "Claude 协调后无重复或合并")
        check(store.accountRegistry.filter { $0.providerId == "claude-subscription" }.allSatisfy { $0.sourceFilePath != nil }, "Claude 保存配置目录引用")
        check(claudeLive.allSatisfy { $0.remainingPercent == nil && $0.membershipLabel == nil }, "Claude 待样本不显示假额度或套餐")

        // FIX-02: Verify production QuotaBackend.AccountCredentialStore fault injection on delete.
        try testProductionCredentialStoreFaultInjection()

        // FIX-03 & FIX-04: Verify AntigravityLoginCoordinator PKCE S256, callback hardening, and session isolation.
        try await testAntigravityOAuthPKCEAndCallbackHardening()

        // AGY Switcher: Verify state.vscdb protobuf/JSON account switching, field preservation, snapshot recovery, and restart lifecycle.
        await testAntigravityAccountSwitcher()

        // [M1] Non-Codex (Antigravity) Pause/Hide & Delete Tombstone Isolation: preserve credentialId, survive normalize & reconcile, exact engine exclusion filters.
        try await testAntigravityHideAndTombstoneIsolation(store: store)

        // [§54-AGY] Hidden Antigravity Connect-modal visibility & credential-reusing unhide without orphaned duplicates.
        try await testAntigravityHiddenSessionReconnectAndDeduplication(store: store)

        // [§6] Project-less Antigravity consumer vs same-email concrete workspace isolation across discovery, hide/tombstone & registration.
        try await testAntigravityConsumerVsConcreteWorkspaceIdentity(store: store)

        // lastSeenAt Keychain write throttling regression (Fix #3)
        let refNow = Date(timeIntervalSince1970: 1_800_000_000)
        check(AccountStore.shouldRefreshLastSeenAt(existing: nil, now: refNow),
              "[PerfFix3] nil lastSeenAt requires refresh")
        check(AccountStore.shouldRefreshLastSeenAt(existing: "   ", now: refNow),
              "[PerfFix3] blank lastSeenAt requires refresh")
        check(AccountStore.shouldRefreshLastSeenAt(existing: "not-a-date", now: refNow),
              "[PerfFix3] unparseable lastSeenAt requires refresh")
        check(!AccountStore.shouldRefreshLastSeenAt(
            existing: SharedFormatters.iso8601String(from: refNow.addingTimeInterval(-899)),
            now: refNow
        ), "[PerfFix3] recent lastSeenAt (< 900s) skips rewrite")
        check(AccountStore.shouldRefreshLastSeenAt(
            existing: SharedFormatters.iso8601String(from: refNow.addingTimeInterval(-900)),
            now: refNow
        ), "[PerfFix3] stale lastSeenAt (>= 900s) triggers refresh")

        let throttleCred = credential("throttle-codex", workspace: "ws-throttle", user: "user-throttle", email: "throttle@example.invalid")
        try AccountCredentialStore.shared.saveCredential(throttleCred)
        let throttleLive = try live(throttleCred)
        let recentSeen = SharedFormatters.iso8601String(from: Date().addingTimeInterval(-60))
        let staleSeen = SharedFormatters.iso8601String(from: Date().addingTimeInterval(-960))
        store.accountRegistry = [
            StoredProviderAccount(
                id: "throttle-row",
                providerId: "codex",
                email: "throttle@example.invalid",
                displayName: nil,
                note: nil,
                accountId: "ws-throttle",
                providerResultId: throttleLive.id,
                credentialId: throttleCred.id,
                createdAt: staleSeen,
                lastSeenAt: recentSeen,
                isHidden: false,
                isPermanentlyRemoved: false,
                sourceFilePath: throttleCred.credential,
                workspaceUserId: "user-throttle"
            )
        ]
        let revBeforeRecentReconcile = store.accountRegistryRevision
        await store.reconcileAccountRegistry(with: [throttleLive])
        check(store.accountRegistry.first?.lastSeenAt == recentSeen
                && store.accountRegistryRevision == revBeforeRecentReconcile,
              "[PerfFix3] unchanged account with recent lastSeenAt (<15m) triggers zero registry mutation/Keychain write")

        // Real metadata updates still commit immediately even when lastSeenAt is recent
        store.accountRegistry[0].sourceFilePath = "/tmp/identity-fixtures/old-path/auth.json"
        let revBeforeMetaChange = store.accountRegistryRevision
        await store.reconcileAccountRegistry(with: [throttleLive])
        check(store.accountRegistry.first?.sourceFilePath == throttleCred.credential
                && store.accountRegistry.first?.lastSeenAt == recentSeen
                && store.accountRegistryRevision > revBeforeMetaChange,
              "[PerfFix3] real metadata change commits immediately while recent lastSeenAt remains unchurned")

        // Stale lastSeenAt (>=15m) refreshes timestamp on reconcile
        store.accountRegistry[0].lastSeenAt = staleSeen
        await store.reconcileAccountRegistry(with: [throttleLive])
        check(store.accountRegistry.first?.lastSeenAt != staleSeen
                && store.accountRegistry.first?.lastSeenAt != nil,
              "[PerfFix3] stale lastSeenAt (>=15m) updates during reconcile")

        // [§6.3] Failed Keychain persist stays pending and retries on next valid identical poll without RAM/revision churn
        final class SaveSpy: @unchecked Sendable {
            private let lock = NSLock()
            private var _attempts = 0
            var failAttempts: Set<Int> = []
            func recordAttempt() throws {
                let attempt = lock.withLock {
                    _attempts += 1
                    return _attempts
                }
                if lock.withLock({ failAttempts.contains(attempt) }) {
                    throw CredentialStoreError.keychainWriteFailed(-25291)
                }
            }
            var attempts: Int { lock.withLock { _attempts } }
        }

        let saveSpy = SaveSpy()
        saveSpy.failAttempts = [1]
        SecureAccountVault.shared.configureTestHooks(
            resetStore: true,
            onPhysicalWrite: { _, _ in try saveSpy.recordAttempt() }
        )
        await AccountRegistryRefreshWorker.shared.configurePersistForTesting(debounceNanoseconds: 20_000_000)
        store.accountRegistry = []
        SecureAccountVault.shared.accounts = []
        await AccountRegistryRefreshWorker.shared.notePersistedSnapshot([], revision: store.accountRegistryRevision)

        await store.reconcileAccountRegistry(with: [throttleLive])
        for _ in 0..<50 {
            if saveSpy.attempts >= 1 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        try await Task.sleep(nanoseconds: 40_000_000)
        check(saveSpy.attempts == 1
                && SecureAccountVault.shared.accounts.isEmpty
                && store.accountRegistry.count == 1,
              "[§6.3] failed Keychain save yields 1 attempt, 0 durable rows, 1 RAM row")

        let revBeforeRetryPoll = store.accountRegistryRevision
        await store.reconcileAccountRegistry(with: [throttleLive])
        check(store.accountRegistryRevision == revBeforeRetryPoll,
              "[§6.3] identical retry poll does not mutate RAM or revision")
        for _ in 0..<50 {
            if saveSpy.attempts >= 2 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        try await Task.sleep(nanoseconds: 40_000_000)
        check(saveSpy.attempts == 2
                && SecureAccountVault.shared.accounts.count == 1,
              "[§6.3] next identical poll while lastSeenAt is recent retries and persists row durably")

        await store.reconcileAccountRegistry(with: [throttleLive])
        try await Task.sleep(nanoseconds: 50_000_000)
        check(saveSpy.attempts == 2,
              "[§6.3] pending retry clears after success so subsequent unchanged poll writes 0 times")

        saveSpy.failAttempts = [3]
        let throttleCredUpdated = credential(
            "throttle-codex",
            workspace: "ws-throttle",
            user: "user-throttle",
            email: "throttle@example.invalid",
            path: "/tmp/identity-fixtures/throttle-codex-v2/auth.json"
        )
        let throttleLiveUpdated = try live(throttleCredUpdated)
        await store.reconcileAccountRegistry(with: [throttleLiveUpdated])
        for _ in 0..<50 {
            if saveSpy.attempts >= 3 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        try await Task.sleep(nanoseconds: 40_000_000)
        check(saveSpy.attempts == 3, "[§6.3] second fail enters pending retry before user edit")

        store.accountRegistry[0].displayName = "User Edited Name"
        check(store.persistAccountRegistry(), "[§6.3] immediate user save commits synchronously")
        try await Task.sleep(nanoseconds: 50_000_000)
        await store.reconcileAccountRegistry(with: [throttleLiveUpdated])
        try await Task.sleep(nanoseconds: 50_000_000)
        check(saveSpy.attempts == 4
                && SecureAccountVault.shared.accounts.first?.displayName == "User Edited Name",
              "[§6.3] user save supersedes pending retry and is never overwritten")

        store.accountRegistry[0].displayName = "Direct Persist Retry"
        await AccountRegistryRefreshWorker.shared.noteFailedPersist(revision: store.accountRegistryRevision)
        await store.reconcileAccountRegistry(with: [throttleLiveUpdated])
        for _ in 0..<50 {
            if saveSpy.attempts >= 5 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        try await Task.sleep(nanoseconds: 40_000_000)
        check(saveSpy.attempts == 5
                && SecureAccountVault.shared.accounts.first?.displayName == "Direct Persist Retry",
              "[§6.3] direct persistAccountRegistry failure is also retried on next valid poll")

        SecureAccountVault.shared.configureTestHooks()
        await AccountRegistryRefreshWorker.shared.configurePersistForTesting(debounceNanoseconds: 1_500_000_000)

        // [§8.1] Pre-lock background refresh write produces 0 physical writes and cannot overwrite user hideAccount
        final class PreLockRaceHook: @unchecked Sendable {
            private let stateLock = NSLock()
            private let releaseSem = DispatchSemaphore(value: 0)
            private var trapNextNonHidden = true
            private var staleReleased = false
            private var _didTrap = false
            private var _staleFinished = false
            private var _staleSuperseded = false
            private var _physicalWrites: [Bool] = []

            var didTrap: Bool { stateLock.withLock { _didTrap } }
            var staleFinished: Bool { stateLock.withLock { _staleFinished } }
            var staleSuperseded: Bool { stateLock.withLock { _staleSuperseded } }
            var physicalWrites: [Bool] { stateLock.withLock { _physicalWrites } }

            func releaseTrappedWriter() {
                stateLock.withLock { staleReleased = true }
                releaseSem.signal()
            }

            func beforeLock(_ accounts: [StoredProviderAccount]) {
                let shouldTrap: Bool = stateLock.withLock {
                    if trapNextNonHidden && accounts.first?.isHidden == false {
                        trapNextNonHidden = false
                        _didTrap = true
                        return true
                    }
                    return false
                }
                if shouldTrap {
                    _ = releaseSem.wait(timeout: .now() + 5)
                }
            }

            func recordPhysicalWrite(_ accounts: [StoredProviderAccount]) {
                stateLock.withLock {
                    _physicalWrites.append(accounts.first?.isHidden == true)
                }
            }

            func afterLock(_ accounts: [StoredProviderAccount], _ outcome: AccountRegistrySaveOutcome) {
                stateLock.withLock {
                    guard accounts.first?.isHidden == false, staleReleased else { return }
                    _staleFinished = true
                    if case .superseded(_, let committed) = outcome {
                        _staleSuperseded = committed?.first?.isHidden == true
                    }
                }
            }
        }

        let raceHook = PreLockRaceHook()
        SecureAccountVault.shared.configureTestHooks(
            resetStore: true,
            beforeAcquireLock: { accounts, _ in raceHook.beforeLock(accounts) },
            onPhysicalWrite: { _, accounts in raceHook.recordPhysicalWrite(accounts) },
            afterReleaseLock: { accounts, _, outcome in raceHook.afterLock(accounts, outcome) }
        )
        await AccountRegistryRefreshWorker.shared.configurePersistForTesting(debounceNanoseconds: 15_000_000)
        store.accountRegistry = []
        SecureAccountVault.shared.accounts = []
        await AccountRegistryRefreshWorker.shared.notePersistedSnapshot([], revision: store.accountRegistryRevision)

        await store.reconcileAccountRegistry(with: [throttleLiveUpdated])
        for _ in 0..<100 {
            if raceHook.didTrap { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        check(raceHook.didTrap, "[§8.1] background refresh reached pre-lock vault save boundary")
        let revBeforeHide = store.accountRegistryRevision

        // User hides the account while stale background write is paused before AccountCredentialStore.lock
        store.hideAccount(entry(throttleLiveUpdated, store: store), onPostRegistryChange: {})
        check(store.accountRegistry.first?.isHidden == true
                && SecureAccountVault.shared.accounts.first?.isHidden == true
                && raceHook.physicalWrites == [true],
              "[§8.1] hideAccount commits isHidden=true while stale background writer is trapped")

        raceHook.releaseTrappedWriter()
        for _ in 0..<100 {
            if raceHook.staleFinished { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        try await Task.sleep(nanoseconds: 30_000_000)
        check(raceHook.staleFinished
                && raceHook.staleSuperseded
                && raceHook.physicalWrites == [true]
                && store.accountRegistry.first?.isHidden == true
                && SecureAccountVault.shared.accounts.first?.isHidden == true,
              "[§8.1] stale background writer is superseded inside vault lock with 0 physical false writes")

        let staleOutcome = try SecureAccountVault.shared.saveAccounts(
            [store.accountRegistry[0]].map {
                var copy = $0
                copy.isHidden = false
                return copy
            },
            revision: revBeforeHide
        )
        if case .superseded = staleOutcome {
            // expected
        } else {
            check(false, "[§8.1] direct SecureAccountVault rejects stale revision commit")
        }
        check(raceHook.physicalWrites == [true]
                && SecureAccountVault.shared.accounts.first?.isHidden == true,
              "[§8.1] SecureAccountVault leaves vault isHidden=true with 0 physical writes after rejecting stale revision")

        await store.reconcileAccountRegistry(with: [throttleLiveUpdated])
        try await Task.sleep(nanoseconds: 40_000_000)
        check(raceHook.physicalWrites == [true]
                && SecureAccountVault.shared.accounts.first?.isHidden == true,
              "[§8.1] subsequent identical poll preserves hidden state in RAM and vault")

        // [Gatekeeper #2] Overlapping newer write failure never downgrades vault to older committed revision
        final class NewerFailHook: @unchecked Sendable {
            private let stateLock = NSLock()
            private let releaseSem = DispatchSemaphore(value: 0)
            private var trapNextRev2 = true
            private var _didTrapRev2 = false
            var didTrapRev2: Bool { stateLock.withLock { _didTrapRev2 } }
            func releaseRev2() { releaseSem.signal() }
            func beforeLock(_ accounts: [StoredProviderAccount]) {
                guard accounts.first?.displayName == "Rev2" else { return }
                let shouldTrap: Bool = stateLock.withLock {
                    if trapNextRev2 {
                        trapNextRev2 = false
                        _didTrapRev2 = true
                        return true
                    }
                    return false
                }
                if shouldTrap {
                    _ = releaseSem.wait(timeout: .now() + 5)
                }
            }
            func onWrite(_ accounts: [StoredProviderAccount]) throws {
                if accounts.first?.displayName == "Rev3" {
                    throw CredentialStoreError.keychainWriteFailed(-25291)
                }
            }
        }
        let newerFailHook = NewerFailHook()
        SecureAccountVault.shared.configureTestHooks(
            resetStore: true,
            beforeAcquireLock: { accounts, _ in newerFailHook.beforeLock(accounts) },
            onPhysicalWrite: { _, accounts in try newerFailHook.onWrite(accounts) }
        )
        SecureAccountVault.shared.accounts = []
        await AccountRegistryRefreshWorker.shared.configurePersistForTesting(debounceNanoseconds: 15_000_000)
        var baseRow = store.accountRegistry[0]
        baseRow.displayName = "Rev1"
        _ = try SecureAccountVault.shared.saveAccounts([baseRow], revision: 1)
        var rev2Row = baseRow
        rev2Row.displayName = "Rev2"
        var rev3Row = baseRow
        rev3Row.displayName = "Rev3"

        let rev2Task = Task.detached {
            _ = try? SecureAccountVault.shared.saveAccounts([rev2Row], revision: 2)
        }
        for _ in 0..<100 {
            if newerFailHook.didTrapRev2 { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        var rev3Threw = false
        do {
            _ = try SecureAccountVault.shared.saveAccounts([rev3Row], revision: 3)
        } catch {
            rev3Threw = true
        }
        check(rev3Threw && SecureAccountVault.shared.committedRevision == 1,
              "[Gatekeeper #2] rev3 failure preserves committed revision 1")
        newerFailHook.releaseRev2()
        await rev2Task.value
        check(SecureAccountVault.shared.accounts.first?.displayName == "Rev2"
                && SecureAccountVault.shared.committedRevision == 2,
              "[Gatekeeper #2] rev2 completion commits rev2 and is not downgraded back to rev1 after rev3 failure")

        // [§10.1] Reversed post-unlock completion order still produces strictly [true] physical writes (stale writer never writes)
        final class PostUnlockOrderHook: @unchecked Sendable {
            private let stateLock = NSLock()
            let preLockSem = DispatchSemaphore(value: 0)
            let postUnlockSem = DispatchSemaphore(value: 0)
            private var trapNonHiddenPreLock = true
            private var trapHiddenPostUnlock = true
            private var staleReleased = false
            private var _didTrapPreLock = false
            private var _didTrapPostUnlock = false
            private var _oldFinishedAfterRelease = false
            private var _staleSuperseded = false
            private var _writeOrder: [Bool] = []

            var didTrapPreLock: Bool { stateLock.withLock { _didTrapPreLock } }
            var didTrapPostUnlock: Bool { stateLock.withLock { _didTrapPostUnlock } }
            var oldFinishedAfterRelease: Bool { stateLock.withLock { _oldFinishedAfterRelease } }
            var staleSuperseded: Bool { stateLock.withLock { _staleSuperseded } }
            var writeOrder: [Bool] { stateLock.withLock { _writeOrder } }

            func releaseStale() {
                stateLock.withLock { staleReleased = true }
                preLockSem.signal()
            }

            func beforeLock(_ accounts: [StoredProviderAccount]) {
                let isHidden = accounts.first?.isHidden == true
                let holdPreLock: Bool = stateLock.withLock {
                    if !isHidden && trapNonHiddenPreLock {
                        trapNonHiddenPreLock = false
                        _didTrapPreLock = true
                        return true
                    }
                    return false
                }
                if holdPreLock {
                    _ = preLockSem.wait(timeout: .now() + 5)
                }
            }

            func recordPhysicalWrite(_ accounts: [StoredProviderAccount]) {
                stateLock.withLock { _writeOrder.append(accounts.first?.isHidden == true) }
            }

            func afterLock(_ accounts: [StoredProviderAccount], _ outcome: AccountRegistrySaveOutcome) {
                let isHidden = accounts.first?.isHidden == true
                if !isHidden {
                    stateLock.withLock {
                        guard staleReleased else { return }
                        _oldFinishedAfterRelease = true
                        if case .superseded = outcome {
                            _staleSuperseded = true
                        }
                    }
                    return
                }
                let holdPostUnlock: Bool = stateLock.withLock {
                    if isHidden && trapHiddenPostUnlock {
                        trapHiddenPostUnlock = false
                        _didTrapPostUnlock = true
                        return true
                    }
                    return false
                }
                if holdPostUnlock {
                    _ = postUnlockSem.wait(timeout: .now() + 5)
                }
            }
        }

        let orderHook = PostUnlockOrderHook()
        SecureAccountVault.shared.configureTestHooks(
            resetStore: true,
            beforeAcquireLock: { accounts, _ in orderHook.beforeLock(accounts) },
            onPhysicalWrite: { _, accounts in orderHook.recordPhysicalWrite(accounts) },
            afterReleaseLock: { accounts, _, outcome in orderHook.afterLock(accounts, outcome) }
        )
        await AccountRegistryRefreshWorker.shared.configurePersistForTesting(debounceNanoseconds: 15_000_000)
        store.accountRegistry = []
        SecureAccountVault.shared.accounts = []
        await AccountRegistryRefreshWorker.shared.notePersistedSnapshot([], revision: store.accountRegistryRevision)

        await store.reconcileAccountRegistry(with: [throttleLiveUpdated])
        for _ in 0..<100 {
            if orderHook.didTrapPreLock { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        check(orderHook.didTrapPreLock, "[§10.1] background non-hidden write paused before vault lock")

        let releaseOrchestrator = Task.detached {
            for _ in 0..<200 {
                if orderHook.didTrapPostUnlock { break }
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
            // Release older write so it enters vault lock and returns FIRST
            orderHook.releaseStale()
            for _ in 0..<200 {
                if orderHook.oldFinishedAfterRelease { break }
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
            try? await Task.sleep(nanoseconds: 20_000_000)
            // Now let hideAccount return SECOND
            orderHook.postUnlockSem.signal()
        }

        store.hideAccount(entry(throttleLiveUpdated, store: store), onPostRegistryChange: {})
        await releaseOrchestrator.value
        check(orderHook.didTrapPostUnlock
                && orderHook.staleSuperseded
                && orderHook.writeOrder == [true]
                && store.accountRegistry.first?.isHidden == true
                && SecureAccountVault.shared.accounts.first?.isHidden == true,
              "[§10.1] reversed return order still rejects stale write inside vault lock with writeOrder == [true]")

        // [§12.1a] Disk-backed vault + simulated Keychain failure after hideAccount preserves durable isHidden=true without replay
        let sec12TempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aiusage-section12-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: sec12TempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sec12TempDir) }

        final class DiskDurabilityHook: @unchecked Sendable {
            private let stateLock = NSLock()
            let releaseSem = DispatchSemaphore(value: 0)
            private var trapNonHiddenPreLock = true
            private var failSubsequentWrites = false
            private var staleReleased = false
            private var _didTrap = false
            private var _staleDone = false
            private var _staleSuperseded = false
            private var _writes: [Bool] = []

            var didTrap: Bool { stateLock.withLock { _didTrap } }
            var staleDone: Bool { stateLock.withLock { _staleDone } }
            var staleSuperseded: Bool { stateLock.withLock { _staleSuperseded } }
            var writes: [Bool] { stateLock.withLock { _writes } }

            func armFailAndReleaseStale() {
                stateLock.withLock {
                    failSubsequentWrites = true
                    staleReleased = true
                }
                releaseSem.signal()
            }

            func beforeLock(_ accounts: [StoredProviderAccount]) {
                let shouldTrap: Bool = stateLock.withLock {
                    if trapNonHiddenPreLock && accounts.first?.isHidden == false {
                        trapNonHiddenPreLock = false
                        _didTrap = true
                        return true
                    }
                    return false
                }
                if shouldTrap {
                    _ = releaseSem.wait(timeout: .now() + 5)
                }
            }

            func onWrite(_ accounts: [StoredProviderAccount]) throws {
                let shouldFail = stateLock.withLock {
                    _writes.append(accounts.first?.isHidden == true)
                    return failSubsequentWrites
                }
                if shouldFail {
                    throw CredentialStoreError.keychainWriteFailed(-25291)
                }
            }

            func afterLock(_ accounts: [StoredProviderAccount], _ outcome: AccountRegistrySaveOutcome) {
                stateLock.withLock {
                    guard staleReleased && accounts.first?.isHidden == false else { return }
                    _staleDone = true
                    if case .superseded(_, let committed) = outcome {
                        _staleSuperseded = committed?.first?.isHidden == true
                    }
                }
            }
        }

        let diskVaultURL = sec12TempDir.appendingPathComponent("disk-vault.json")
        let diskHook = DiskDurabilityHook()
        SecureAccountVault.shared.configureTestHooks(
            backingFileURL: diskVaultURL,
            resetStore: true,
            beforeAcquireLock: { accounts, _ in diskHook.beforeLock(accounts) },
            onPhysicalWrite: { _, accounts in try diskHook.onWrite(accounts) },
            afterReleaseLock: { accounts, _, outcome in diskHook.afterLock(accounts, outcome) }
        )
        await AccountRegistryRefreshWorker.shared.configurePersistForTesting(debounceNanoseconds: 15_000_000)
        store.accountRegistry = []
        SecureAccountVault.shared.accounts = []
        await AccountRegistryRefreshWorker.shared.notePersistedSnapshot([], revision: store.accountRegistryRevision)

        await store.reconcileAccountRegistry(with: [throttleLiveUpdated])
        for _ in 0..<100 {
            if diskHook.didTrap { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        check(diskHook.didTrap, "[§12.1a] stale background write trapped before vault lock")

        var hideCallbackFired = false
        store.hideAccount(entry(throttleLiveUpdated, store: store), onPostRegistryChange: { hideCallbackFired = true })
        let hiddenOnDiskAfterHide = try decodePersistedHiddenFlag(from: diskVaultURL)
        check(hideCallbackFired
                && diskHook.writes == [true]
                && hiddenOnDiskAfterHide == true,
              "[§12.1a] hideAccount commits isHidden=true to disk immediately before callback returns")

        diskHook.armFailAndReleaseStale()
        for _ in 0..<100 {
            if diskHook.staleDone { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let hiddenOnDiskAfterStale = try decodePersistedHiddenFlag(from: diskVaultURL)
        check(diskHook.staleDone
                && diskHook.staleSuperseded
                && diskHook.writes == [true]
                && hiddenOnDiskAfterStale == true,
              "[§12.1a] stale writer produces 0 physical writes and fresh disk reopen still reads isHidden=true")

        // [§12.1b] Cross-process _exit(0) after stale writer release + fresh process AccountStore.init() reopen
        let childVaultURL = sec12TempDir.appendingPathComponent("child-vault.json")
        let childLogURL = sec12TempDir.appendingPathComponent("child-writes.log")
        let writeChild = Process()
        writeChild.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        writeChild.arguments = ["--section12-child-write", childVaultURL.path, childLogURL.path]
        try writeChild.run()
        writeChild.waitUntilExit()
        check(writeChild.terminationStatus == 0, "[§12.1b] child write + stale release + _exit(0) succeeded")
        let loggedWrites = try String(contentsOf: childLogURL, encoding: .utf8)
            .split(separator: "\n")
            .map(String.init)
        let childHiddenOnDisk = try decodePersistedHiddenFlag(from: childVaultURL)
        check(loggedWrites == ["true"] && childHiddenOnDisk == true,
              "[§12.1b] child process logged strictly [true] physical writes on disk")

        let reopenChild = Process()
        reopenChild.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        reopenChild.arguments = ["--section12-child-reopen", childVaultURL.path]
        try reopenChild.run()
        reopenChild.waitUntilExit()
        check(reopenChild.terminationStatus == 0,
              "[§12.1b] fresh child process AccountStore.init() reopened isHidden=true from disk")

        // [§12.1c] Failed latest-revision hideAccount retries on first unchanged poll even with late older ack
        final class LatestFailureRetryHook: @unchecked Sendable {
            private let lock = NSLock()
            private var failNextHiddenWrite = false
            private var _writes: [Bool] = []
            var writes: [Bool] { lock.withLock { _writes } }
            func setFailNextHidden(_ value: Bool) { lock.withLock { failNextHiddenWrite = value } }
            func onWrite(_ accounts: [StoredProviderAccount]) throws {
                let isHidden = accounts.first?.isHidden == true
                let shouldFail = lock.withLock {
                    if isHidden && failNextHiddenWrite {
                        failNextHiddenWrite = false
                        return true
                    }
                    return false
                }
                if shouldFail {
                    throw CredentialStoreError.keychainWriteFailed(-25291)
                }
                lock.withLock { _writes.append(isHidden) }
            }
        }

        let retryHook = LatestFailureRetryHook()
        SecureAccountVault.shared.configureTestHooks(
            backingFileURL: nil,
            resetStore: true,
            onPhysicalWrite: { _, accounts in try retryHook.onWrite(accounts) }
        )
        await AccountRegistryRefreshWorker.shared.configurePersistForTesting(debounceNanoseconds: 60_000_000)
        store.accountRegistry = []
        SecureAccountVault.shared.accounts = []
        await AccountRegistryRefreshWorker.shared.notePersistedSnapshot([], revision: store.accountRegistryRevision)

        await store.reconcileAccountRegistry(with: [throttleLiveUpdated])
        for _ in 0..<100 {
            if retryHook.writes == [false] { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        try await Task.sleep(nanoseconds: 25_000_000)
        let r1Rev = store.accountRegistryRevision
        let r1Snapshot = store.accountRegistry
        check(retryHook.writes == [false] && SecureAccountVault.shared.committedRevision == r1Rev,
              "[§12.1c] initial non-hidden snapshot committed cleanly")

        retryHook.setFailNextHidden(true)
        store.hideAccount(entry(throttleLiveUpdated, store: store), onPostRegistryChange: {})
        let r2Rev = store.accountRegistryRevision
        check(r2Rev > r1Rev
                && store.accountRegistry.first?.isHidden == true
                && SecureAccountVault.shared.accounts.first?.isHidden == false
                && SecureAccountVault.shared.committedRevision == r1Rev,
              "[§12.1c] failed latest hideAccount keeps RAM isHidden=true and vault isHidden=false")

        await store.reconcileAccountRegistry(with: [throttleLiveUpdated])
        try await Task.sleep(nanoseconds: 15_000_000)
        await AccountRegistryRefreshWorker.shared.notePersistedSnapshot(r1Snapshot, revision: r1Rev)
        for _ in 0..<100 {
            if SecureAccountVault.shared.accounts.first?.isHidden == true { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        check(SecureAccountVault.shared.accounts.first?.isHidden == true
                && SecureAccountVault.shared.committedRevision == r2Rev
                && retryHook.writes == [false, true],
              "[§12.1c] late older ack does not cancel first-poll retry of failed latest hideAccount")

        await store.reconcileAccountRegistry(with: [throttleLiveUpdated])
        try await Task.sleep(nanoseconds: 80_000_000)
        check(retryHook.writes == [false, true],
              "[§12.1c] subsequent identical poll after recovery writes 0 extra times")

        SecureAccountVault.shared.configureTestHooks()
        await AccountRegistryRefreshWorker.shared.configurePersistForTesting(debounceNanoseconds: 60_000_000)

        // [§8.2] Older detached events arriving during newer debounce never cancel newer commit
        for variant in ["schedulePersist", "notePersistedSnapshot", "noteFailedPersist"] {
            SecureAccountVault.shared.configureTestHooks(resetStore: true)
            await AccountRegistryRefreshWorker.shared.configurePersistForTesting(debounceNanoseconds: 60_000_000)
            var row = StoredProviderAccount(
                id: "throttle-row-\(variant)",
                providerId: "codex",
                email: "throttle@example.invalid",
                displayName: "Initial-\(variant)",
                note: nil,
                accountId: "ws-throttle",
                providerResultId: throttleLiveUpdated.id,
                credentialId: throttleCredUpdated.id,
                createdAt: staleSeen,
                lastSeenAt: recentSeen,
                isHidden: false,
                isPermanentlyRemoved: false,
                sourceFilePath: throttleCredUpdated.credential,
                workspaceUserId: "user-throttle"
            )
            store.accountRegistry = [row]
            let initialRev = store.accountRegistryRevision
            SecureAccountVault.shared.accounts = [row]
            await AccountRegistryRefreshWorker.shared.notePersistedSnapshot([row], revision: initialRev)

            row.displayName = "Older-\(variant)"
            let olderRow = row
            store.accountRegistry = [olderRow]
            let olderRev = store.accountRegistryRevision

            row.displayName = "Newest-\(variant)"
            let newestRow = row
            store.accountRegistry = [newestRow]
            let newerRev = store.accountRegistryRevision

            let newerTask = Task.detached {
                await AccountRegistryRefreshWorker.shared.schedulePersist([newestRow], revision: newerRev)
            }
            try await Task.sleep(nanoseconds: 15_000_000)

            switch variant {
            case "schedulePersist":
                await AccountRegistryRefreshWorker.shared.schedulePersist([olderRow], revision: olderRev)
            case "notePersistedSnapshot":
                await AccountRegistryRefreshWorker.shared.notePersistedSnapshot([olderRow], revision: olderRev)
            default:
                await AccountRegistryRefreshWorker.shared.noteFailedPersist(revision: olderRev)
            }

            await newerTask.value
            check(SecureAccountVault.shared.accounts.first?.displayName == "Newest-\(variant)",
                  "[§8.2] older \(variant) during newer debounce does not drop newer snapshot")
        }

        SecureAccountVault.shared.configureTestHooks()
        await AccountRegistryRefreshWorker.shared.configurePersistForTesting(debounceNanoseconds: 1_500_000_000)

        print("PASS: \(assertions) account identity & OAuth assertions (production save/reconcile/hide/delete/OAuth, isolated storage)")
    }

    @MainActor
    static func testAntigravityHideAndTombstoneIsolation(store: AccountStore) async throws {
        store.accountRegistry = []
        AccountCredentialStore.shared.credentials = []

        let agyActive = AccountCredential(
            id: "agy-cred-1",
            providerId: "antigravity",
            accountLabel: "paused@example.invalid",
            authMethod: .authFile,
            credential: "/tmp/agy-fixtures/paused.json",
            metadata: ["projectId": "proj-1", "accountEmail": "paused@example.invalid"]
        )
        let agyPeer = AccountCredential(
            id: "agy-cred-2",
            providerId: "antigravity",
            accountLabel: "peer@example.invalid",
            authMethod: .authFile,
            credential: "/tmp/agy-fixtures/peer.json",
            metadata: ["projectId": "proj-2", "accountEmail": "peer@example.invalid"]
        )
        try AccountCredentialStore.shared.saveCredential(agyActive)
        try AccountCredentialStore.shared.saveCredential(agyPeer)

        check(store.saveAccount(
            providerId: "antigravity",
            email: "paused@example.invalid",
            displayName: "Paused AGY",
            accountId: "proj-1",
            credentialId: "agy-cred-1",
            ensureProviderSelected: { _ in }
        ), "[M1] save AGY paused candidate")
        check(store.saveAccount(
            providerId: "antigravity",
            email: "peer@example.invalid",
            displayName: "Peer AGY",
            accountId: "proj-2",
            credentialId: "agy-cred-2",
            ensureProviderSelected: { _ in }
        ), "[M1] save AGY peer candidate")

        func agyLive(_ cred: AccountCredential, withPath: Bool = true) throws -> ProviderData {
            var usage = ProviderUsage(provider: "antigravity", label: "Antigravity")
            usage.usageAccountId = cred.metadata["projectId"]
            usage.accountEmail = cred.accountLabel
            var summary = UsageNormalizer.normalize(provider: AntigravityProvider(), usage: usage)
            summary.id = "antigravity:cred:\(cred.id)"
            summary.sourceFilePath = withPath ? cred.credential : nil
            return try JSONDecoder().decode(ProviderData.self, from: JSONEncoder().encode(summary))
        }

        let livePaused = try agyLive(agyActive)
        let livePausedLateNoPath = try agyLive(agyActive, withPath: false)
        let livePeer = try agyLive(agyPeer)

        // Soft-hide agy-cred-1
        let pausedEntry = ProviderAccountEntry(
            id: livePaused.id,
            providerId: "antigravity",
            providerTitle: "Antigravity",
            providerSubtitle: nil,
            liveProvider: livePaused,
            storedAccount: store.accountRegistry.first { $0.credentialId == "agy-cred-1" }
        )
        store.hideAccount(pausedEntry, onPostRegistryChange: {})
        let hiddenRow = store.hiddenAccounts().first { $0.providerId == "antigravity" }
        check(hiddenRow != nil && hiddenRow?.credentialId == "agy-cred-1",
              "[M1] soft-hide preserves credentialId for Antigravity")
        check(store.excludedEngineAccountFilters().credentialIDs.contains("agy-cred-1"),
              "[M1] excludedEngineAccountFilters includes soft-hidden Antigravity credential")

        // Normalize & reconcile with late response (including path-less live result) must NEVER un-hide agy-cred-1
        _ = store.normalizeAccountRegistryAgainstCredentials()
        await store.reconcileAccountRegistry(with: [livePaused, livePausedLateNoPath, livePeer])
        check(store.hiddenAccounts().count == 1 && store.accountRegistry.filter { $0.providerId == "antigravity" && !$0.isHidden }.count == 1,
              "[M1] normalize + reconcile never unhides soft-hidden Antigravity or duplicates peer")

        // Explicit restore brings agy-cred-1 back and clears engine exclusion
        store.restoreAccount(hiddenRow!.id, onRestored: { _ in })
        check(store.hiddenAccounts().isEmpty && !store.excludedEngineAccountFilters().credentialIDs.contains("agy-cred-1"),
              "[M1] explicit restore lifts soft-hide and updates engine filter")

        // Delete creates permanent tombstone; late reconcile with live result must NEVER resurrect tombstone
        let restoredEntry = ProviderAccountEntry(
            id: livePaused.id,
            providerId: "antigravity",
            providerTitle: "Antigravity",
            providerSubtitle: nil,
            liveProvider: livePaused,
            storedAccount: store.accountRegistry.first { $0.credentialId == "agy-cred-1" }
        )
        store.deleteAccount(restoredEntry, onPostRegistryDelete: {})
        try AccountCredentialStore.shared.saveCredential(agyActive) // simulate race where cred wasn't gone yet
        await store.reconcileAccountRegistry(with: [livePaused, livePeer])
        check(store.accountRegistry.contains(where: { $0.providerId == "antigravity" && $0.isPermanentlyRemoved && $0.credentialId == nil }),
              "[M1] permanent tombstone stays permanentlyRemoved without credential re-attachment on reconcile")
        check(store.excludedEngineAccountFilters().credentialIDs.contains("agy-cred-1"),
              "[M1] tombstoned providerResultId keeps credentialId excluded from engine")
        check(store.hasHiddenRegistryMatch(providerId: "antigravity", normalizedEmail: "paused@example.invalid", normalizedAccountId: "proj-1", sourceFilePath: "/tmp/new-ephemeral-copy/uuid2.json"),
              "[M1] tombstoned Antigravity IDE session suppresses ephemeral copy even with new UUID path")
        check(!store.hasHiddenRegistryMatch(providerId: "antigravity", normalizedEmail: "paused@example.invalid", normalizedAccountId: "proj-other", sourceFilePath: "/tmp/new-ephemeral-copy/uuid3.json"),
              "[M1] distinct projectId with same email is not suppressed by Antigravity tombstone")
    }

    @MainActor
    static func testAntigravityHiddenSessionReconnectAndDeduplication(store: AccountStore) async throws {
        store.accountRegistry = []
        AccountCredentialStore.shared.credentials = []

        let existingCred = AccountCredential(
            id: "agy-hidden-1",
            providerId: "antigravity",
            accountLabel: "hidden-reconnect@example.invalid",
            authMethod: .authFile,
            credential: "/tmp/agy-hidden/hidden.json",
            metadata: [
                "projectId": "aicode-consumers",
                "accountEmail": "hidden-reconnect@example.invalid",
                "accountHandle": "hidden-reconnect@example.invalid",
                "sessionFingerprint": "hidden-reconnect@example.invalid",
                "sourceIdentifier": "antigravity-ide:hidden-reconnect@example.invalid"
            ]
        )
        try AccountCredentialStore.shared.saveCredential(existingCred)

        // Include an orphaned hidden row for the same project, the hidden credential-backed row,
        // a permanent tombstone, and an unrelated soft-hidden project row under the same email.
        store.accountRegistry = [
            StoredProviderAccount(
                id: "orphan-hidden-row",
                providerId: "antigravity",
                email: "hidden-reconnect@example.invalid",
                displayName: "hidden-reconnect@example.invalid",
                note: nil,
                accountId: "aicode-consumers",
                providerResultId: "antigravity:cred:deleted-stale-cred",
                credentialId: nil,
                createdAt: "2026-11-10T00:00:00Z",
                lastSeenAt: "2026-11-10T00:00:00Z",
                isHidden: true,
                isPermanentlyRemoved: false,
                sourceFilePath: "/tmp/stale-oauth.json",
                workspaceUserId: nil
            ),
            StoredProviderAccount(
                id: "hidden-cred-row",
                providerId: "antigravity",
                email: "hidden-reconnect@example.invalid",
                displayName: "hidden-reconnect@example.invalid",
                note: nil,
                accountId: "aicode-consumers",
                providerResultId: "antigravity:cred:agy-hidden-1",
                credentialId: "agy-hidden-1",
                createdAt: "2026-11-11T00:00:00Z",
                lastSeenAt: "2026-11-11T00:00:00Z",
                isHidden: true,
                isPermanentlyRemoved: false,
                sourceFilePath: "/tmp/agy-hidden/hidden.json",
                workspaceUserId: nil
            ),
            StoredProviderAccount(
                id: "tombstone-row",
                providerId: "antigravity",
                email: "hidden-reconnect@example.invalid",
                displayName: "hidden-reconnect@example.invalid",
                note: nil,
                accountId: "tombstoned-proj",
                providerResultId: "antigravity:cred:tombstoned-dead-cred",
                credentialId: nil,
                createdAt: "2026-11-09T00:00:00Z",
                lastSeenAt: "2026-11-09T00:00:00Z",
                isHidden: true,
                isPermanentlyRemoved: true,
                sourceFilePath: "/tmp/tombstoned.json",
                workspaceUserId: nil
            ),
            StoredProviderAccount(
                id: "orphan-other-proj-row",
                providerId: "antigravity",
                email: "hidden-reconnect@example.invalid",
                displayName: "hidden-reconnect@example.invalid",
                note: nil,
                accountId: "other-project",
                providerResultId: "antigravity:cred:deleted-other-cred",
                credentialId: nil,
                createdAt: "2026-11-08T00:00:00Z",
                lastSeenAt: "2026-11-08T00:00:00Z",
                isHidden: true,
                isPermanentlyRemoved: false,
                sourceFilePath: "/tmp/other-proj.json",
                workspaceUserId: nil
            )
        ]

        let candidate = ProviderAuthCandidate(
            id: "antigravity:antigravity-ide:hidden-reconnect@example.invalid",
            providerId: "antigravity",
            sourceIdentifier: "antigravity-ide:hidden-reconnect@example.invalid",
            sessionFingerprint: "hidden-reconnect@example.invalid",
            title: "hidden-reconnect@example.invalid",
            subtitle: nil,
            detail: "",
            modifiedAt: Date(),
            authMethod: .authFile,
            credentialValue: "/tmp/new-ide-copy.json",
            sourcePath: "/tmp/new-ide-copy.json",
            shouldCopyFile: false,
            identityScope: .sharedSource
        )

        check(
            ProviderAuthManager.isCandidateManaged(
                candidate,
                monitored: ProviderAuthManager.monitoredSessions(for: "antigravity", includeHidden: true)
            ),
            "[§54-AGY] includeHidden: true keeps hidden Antigravity session suppressed in background discovery"
        )
        check(
            !ProviderAuthManager.isCandidateManaged(
                candidate,
                monitored: ProviderAuthManager.monitoredSessions(for: "antigravity", includeHidden: false)
            ),
            "[§54-AGY] includeHidden: false surfaces soft-hidden Antigravity session as connectable in Connect dialog"
        )

        let incomingCred = AccountCredential(
            id: "new-ephemeral-id",
            providerId: "antigravity",
            accountLabel: "hidden-reconnect@example.invalid",
            authMethod: .authFile,
            credential: "/tmp/new-ide-copy.json",
            metadata: [
                "sourceIdentifier": "antigravity-ide:hidden-reconnect@example.invalid",
                "sessionFingerprint": "hidden-reconnect@example.invalid",
                "identityScope": ProviderAuthCandidate.IdentityScope.sharedSource.rawValue
            ]
        )
        var incomingUsage = ProviderUsage(provider: "antigravity", label: "Antigravity")
        incomingUsage.accountEmail = "hidden-reconnect@example.invalid"
        incomingUsage.usageAccountId = "hidden-reconnect@example.invalid"

        let resultId = try store.registerAuthenticatedCredential(
            incomingCred,
            usage: incomingUsage,
            note: nil,
            providerDisplayTitle: "Antigravity",
            insertImmediateProviderData: { _, _, _, _ in },
            ensureProviderSelected: { _ in }
        )

        check(resultId == "antigravity:cred:agy-hidden-1",
              "[§54-AGY] reconnect from project-less IDE candidate reuses existing Antigravity credential ID")
        let savedCred = AccountCredentialStore.shared.loadCredential(providerId: "antigravity", credentialId: "agy-hidden-1")
        check(savedCred?.metadata["projectId"] == "aicode-consumers",
              "[§54-AGY] reconnect preserves existing projectId metadata on reused credential")
        let agyRows = store.accountRegistry.filter {
            $0.providerId == "antigravity" && $0.normalizedEmail == "hidden-reconnect@example.invalid"
        }
        check(agyRows.contains(where: {
                $0.id == "hidden-cred-row"
                    && $0.credentialId == "agy-hidden-1"
                    && $0.accountId == "aicode-consumers"
                    && !$0.isHidden
                    && !$0.isPermanentlyRemoved
              })
                && !agyRows.contains(where: { $0.id == "orphan-hidden-row" })
                && agyRows.contains(where: { $0.id == "tombstone-row" && $0.isHidden && $0.isPermanentlyRemoved })
                && agyRows.contains(where: { $0.id == "orphan-other-proj-row" && $0.isHidden && $0.accountId == "other-project" }),
              "[§54-AGY] reconnect unhides matching project, removes same-project hidden orphan, and preserves tombstones/other projects")
        check(!store.excludedEngineAccountFilters().credentialIDs.contains("agy-hidden-1"),
              "[§54-AGY] reconnected credential ID is removed from excludedEngineAccountFilters")

        // Multi-project guard: adding a second live project credential prevents guessing when incoming projectId is nil,
        // and project-qualified reconnect preserves both tombstones and distinct soft-hidden projects.
        let siblingCred = AccountCredential(
            id: "agy-hidden-2",
            providerId: "antigravity",
            accountLabel: "hidden-reconnect@example.invalid",
            authMethod: .authFile,
            credential: "/tmp/agy-hidden/other.json",
            metadata: [
                "projectId": "other-project",
                "accountEmail": "hidden-reconnect@example.invalid",
                "accountHandle": "hidden-reconnect@example.invalid"
            ]
        )
        try AccountCredentialStore.shared.saveCredential(siblingCred)
        store.accountRegistry.append(
            StoredProviderAccount(
                id: "sibling-proj-row",
                providerId: "antigravity",
                email: "hidden-reconnect@example.invalid",
                displayName: "hidden-reconnect@example.invalid",
                note: nil,
                accountId: "other-project",
                providerResultId: "antigravity:cred:agy-hidden-2",
                credentialId: "agy-hidden-2",
                createdAt: "2026-11-11T00:00:00Z",
                lastSeenAt: "2026-11-11T00:00:00Z",
                isHidden: true,
                isPermanentlyRemoved: false,
                sourceFilePath: "/tmp/agy-hidden/other.json",
                workspaceUserId: nil
            )
        )
        let ambiguousIncomingCred = AccountCredential(
            id: "new-ephemeral-ambiguous",
            providerId: "antigravity",
            accountLabel: "hidden-reconnect@example.invalid",
            authMethod: .authFile,
            credential: "/tmp/new-ide-copy-ambiguous.json",
            metadata: [
                "sourceIdentifier": "antigravity-ide:hidden-reconnect@example.invalid",
                "sessionFingerprint": "hidden-reconnect@example.invalid",
                "identityScope": ProviderAuthCandidate.IdentityScope.sharedSource.rawValue
            ]
        )
        // Under the unified identity policy, aicode-consumers is normalized to the consumer scope (#consumer),
        // so an incoming project-less credential deterministically matches the consumer credential (agy-hidden-1)
        // and never touches the concrete sibling workspace (agy-hidden-2 / other-project).
        check(
            store.existingAuthenticatedCredential(
                incomingCredential: ambiguousIncomingCred,
                providerId: "antigravity",
                accountHandle: "hidden-reconnect@example.invalid",
                accountId: "hidden-reconnect@example.invalid",
                sessionFingerprint: "hidden-reconnect@example.invalid",
                sourceIdentifier: "antigravity-ide:hidden-reconnect@example.invalid",
                sourceIdentifierIsStable: false
            )?.id == "agy-hidden-1",
            "[§54-AGY] project-less incoming credential matches consumer sentinel credential without touching concrete sibling project"
        )

        if let hiddenIndex = store.accountRegistry.firstIndex(where: { $0.id == "hidden-cred-row" }) {
            store.accountRegistry[hiddenIndex].isHidden = true
        }
        let incomingCredWithProject = AccountCredential(
            id: "new-ephemeral-with-project",
            providerId: "antigravity",
            accountLabel: "hidden-reconnect@example.invalid",
            authMethod: .authFile,
            credential: "/tmp/new-ide-copy-2.json",
            metadata: [
                "projectId": "aicode-consumers",
                "sourceIdentifier": "antigravity-ide:hidden-reconnect@example.invalid",
                "sessionFingerprint": "hidden-reconnect@example.invalid",
                "identityScope": ProviderAuthCandidate.IdentityScope.sharedSource.rawValue
            ]
        )
        var usageWithProject = ProviderUsage(provider: "antigravity", label: "Antigravity")
        usageWithProject.accountEmail = "hidden-reconnect@example.invalid"
        usageWithProject.usageAccountId = "hidden-reconnect@example.invalid"
        usageWithProject.extra["projectId"] = AnyCodable("aicode-consumers")

        let projectResultId = try store.registerAuthenticatedCredential(
            incomingCredWithProject,
            usage: usageWithProject,
            note: nil,
            providerDisplayTitle: "Antigravity",
            insertImmediateProviderData: { _, _, _, _ in },
            ensureProviderSelected: { _ in }
        )
        check(projectResultId == "antigravity:cred:agy-hidden-1",
              "[§54-AGY] project-qualified reconnect reuses matching project credential")
        check(
            store.accountRegistry.contains(where: { $0.id == "hidden-cred-row" && !$0.isHidden && $0.accountId == "aicode-consumers" })
                && store.accountRegistry.contains(where: { $0.id == "sibling-proj-row" && $0.credentialId == "agy-hidden-2" && $0.isHidden })
                && store.accountRegistry.contains(where: { $0.id == "tombstone-row" && $0.isHidden && $0.isPermanentlyRemoved }),
            "[§54-AGY] project-qualified reconnect unhides target project while keeping sibling soft-hidden project and tombstone intact"
        )
    }

    @MainActor
    static func testAntigravityConsumerVsConcreteWorkspaceIdentity(store: AccountStore) async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aiusage-agy-consumer-identity-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            ProviderManagedImportStore.reusedPairs.removeAll()
            ProviderManagedImportStore.onReuseManagedImport = nil
            try? FileManager.default.removeItem(at: tempDir)
        }

        ProviderManagedImportStore.reusedPairs.removeAll()
        ProviderManagedImportStore.onReuseManagedImport = { existing, incoming in
            if existing.credential != incoming.credential,
               let data = try? Data(contentsOf: URL(fileURLWithPath: incoming.credential)) {
                try? data.write(to: URL(fileURLWithPath: existing.credential), options: .atomic)
                incoming = AccountCredential(
                    id: incoming.id,
                    providerId: incoming.providerId,
                    accountLabel: incoming.accountLabel,
                    authMethod: incoming.authMethod,
                    credential: existing.credential,
                    metadata: incoming.metadata
                )
            }
        }

        let email = "same-email@example.invalid"
        let corpFile = tempDir.appendingPathComponent("corp.json")
        let consumerFile = tempDir.appendingPathComponent("consumer.json")
        try Data("corp-secret".utf8).write(to: corpFile)
        try Data("consumer-secret".utf8).write(to: consumerFile)

        func makeCandidate(workspaceId: String?, path: String) -> ProviderAuthCandidate {
            let sourceId = "antigravity-ide:\(email)"
            return ProviderAuthCandidate(
                id: workspaceId.map { "antigravity:\(sourceId)#\($0)" } ?? "antigravity:\(sourceId)",
                providerId: "antigravity",
                sourceIdentifier: sourceId,
                sessionFingerprint: email,
                title: email,
                subtitle: nil,
                detail: "",
                modifiedAt: Date(),
                authMethod: .authFile,
                credentialValue: path,
                sourcePath: nil,
                shouldCopyFile: true,
                identityScope: .sharedSource,
                workspaceId: workspaceId,
                capturesWorkspaceIdentity: true
            )
        }

        // 1. Visible concrete workspace (proj-corp) must neither mark nil-project consumer as managed nor merge on registration.
        store.accountRegistry = []
        AccountCredentialStore.shared.credentials = []
        let corpCred = AccountCredential(
            id: "agy-corp-1",
            providerId: "antigravity",
            accountLabel: email,
            authMethod: .authFile,
            credential: corpFile.path,
            metadata: [
                "projectId": "proj-corp",
                "project_id": "proj-corp",
                "accountId": "proj-corp",
                "accountEmail": email,
                "accountHandle": email,
                "sessionFingerprint": email,
                "sourceIdentifier": "antigravity-ide:\(email)"
            ]
        )
        try AccountCredentialStore.shared.saveCredential(corpCred)
        store.accountRegistry = [
            StoredProviderAccount(
                id: "corp-row",
                providerId: "antigravity",
                email: email,
                displayName: email,
                note: nil,
                accountId: "proj-corp",
                providerResultId: "antigravity:cred:agy-corp-1",
                credentialId: "agy-corp-1",
                createdAt: "2026-11-28T00:00:00Z",
                lastSeenAt: "2026-11-28T00:00:00Z",
                isHidden: false,
                isPermanentlyRemoved: false,
                sourceFilePath: corpFile.path,
                workspaceUserId: nil
            )
        ]

        let consumerCandidate = makeCandidate(workspaceId: nil, path: consumerFile.path)
        let corpCandidate = makeCandidate(workspaceId: "proj-corp", path: corpFile.path)
        check(
            !ProviderAuthManager.isCandidateManaged(
                consumerCandidate,
                monitored: ProviderAuthManager.monitoredSessions(for: "antigravity", includeHidden: false)
            ) && !ProviderAuthManager.isCandidateManaged(
                consumerCandidate,
                monitored: ProviderAuthManager.monitoredSessions(for: "antigravity", includeHidden: true)
            ),
            "[§6 #2] visible concrete workspace does not mark unconnected nil-project consumer as managed"
        )
        check(
            ProviderAuthManager.isCandidateManaged(
                corpCandidate,
                monitored: ProviderAuthManager.monitoredSessions(for: "antigravity", includeHidden: false)
            ),
            "[§6 #2] visible concrete workspace still marks matching concrete candidate as managed"
        )

        let incomingConsumerCred = AccountCredential(
            id: "agy-consumer-incoming",
            providerId: "antigravity",
            accountLabel: email,
            authMethod: .authFile,
            credential: consumerFile.path,
            metadata: [
                "sourceIdentifier": "antigravity-ide:\(email)",
                "sessionFingerprint": email,
                "identityScope": ProviderAuthCandidate.IdentityScope.sharedSource.rawValue
            ]
        )
        var consumerUsage = ProviderUsage(provider: "antigravity", label: "Antigravity")
        consumerUsage.accountEmail = email
        consumerUsage.usageAccountId = email

        let consumerResultId = try store.registerAuthenticatedCredential(
            incomingConsumerCred,
            usage: consumerUsage,
            note: nil,
            providerDisplayTitle: "Antigravity",
            insertImmediateProviderData: { _, _, _, _ in },
            ensureProviderSelected: { _ in }
        )
        check(consumerResultId == "antigravity:cred:agy-consumer-incoming",
              "[§6 #1] visible concrete workspace: nil-project consumer registers as a distinct credential")
        check(ProviderManagedImportStore.reusedPairs.isEmpty,
              "[§6 #1] nil-project consumer never triggers reuseManagedImportIfPossible against concrete workspace")
        check((try? String(contentsOf: corpFile, encoding: .utf8)) == "corp-secret",
              "[§6 #1] concrete workspace managed file bytes remain untouched")
        check(AccountCredentialStore.shared.loadCredential(providerId: "antigravity", credentialId: "agy-corp-1")?.metadata["projectId"] == "proj-corp"
                && store.accountRegistry.contains(where: { $0.id == "corp-row" && $0.credentialId == "agy-corp-1" && $0.accountId == "proj-corp" && !$0.isHidden })
                && store.accountRegistry.contains(where: { $0.credentialId == "agy-consumer-incoming" && $0.accountId == nil && !$0.isHidden }),
              "[§6 #1] visible concrete row and new consumer row coexist with independent identities")

        // 2. Soft-hidden concrete workspace + hidden orphan concrete row must stay untouched when nil-project consumer connects.
        let hiddenCorpFile = tempDir.appendingPathComponent("hidden-corp.json")
        let consumer2File = tempDir.appendingPathComponent("consumer2.json")
        try Data("hidden-corp-secret".utf8).write(to: hiddenCorpFile)
        try Data("consumer2-secret".utf8).write(to: consumer2File)
        ProviderManagedImportStore.reusedPairs.removeAll()
        store.accountRegistry = [
            StoredProviderAccount(
                id: "hidden-corp-row",
                providerId: "antigravity",
                email: email,
                displayName: email,
                note: nil,
                accountId: "proj-corp",
                providerResultId: "antigravity:cred:agy-corp-hidden",
                credentialId: "agy-corp-hidden",
                createdAt: "2026-11-28T00:00:00Z",
                lastSeenAt: "2026-11-28T00:00:00Z",
                isHidden: true,
                isPermanentlyRemoved: false,
                sourceFilePath: hiddenCorpFile.path,
                workspaceUserId: nil
            ),
            StoredProviderAccount(
                id: "hidden-orphan-corp-row",
                providerId: "antigravity",
                email: email,
                displayName: email,
                note: nil,
                accountId: "proj-orphan",
                providerResultId: "antigravity:cred:dead-orphan",
                credentialId: nil,
                createdAt: "2026-11-27T00:00:00Z",
                lastSeenAt: "2026-11-27T00:00:00Z",
                isHidden: true,
                isPermanentlyRemoved: false,
                sourceFilePath: "/tmp/dead-orphan.json",
                workspaceUserId: nil
            )
        ]
        AccountCredentialStore.shared.credentials = [
            AccountCredential(
                id: "agy-corp-hidden",
                providerId: "antigravity",
                accountLabel: email,
                authMethod: .authFile,
                credential: hiddenCorpFile.path,
                metadata: [
                    "projectId": "proj-corp",
                    "project_id": "proj-corp",
                    "accountId": "proj-corp",
                    "accountEmail": email,
                    "accountHandle": email,
                    "sessionFingerprint": email,
                    "sourceIdentifier": "antigravity-ide:\(email)"
                ]
            )
        ]

        check(
            !store.hasHiddenRegistryMatch(
                providerId: "antigravity",
                normalizedEmail: email,
                normalizedAccountId: nil,
                sourceFilePath: nil
            ),
            "[§6 #2] hidden concrete workspace does not suppress incoming nil-project consumer"
        )
        let incomingConsumer2 = AccountCredential(
            id: "agy-consumer-2",
            providerId: "antigravity",
            accountLabel: email,
            authMethod: .authFile,
            credential: consumer2File.path,
            metadata: [
                "sourceIdentifier": "antigravity-ide:\(email)",
                "sessionFingerprint": email,
                "identityScope": ProviderAuthCandidate.IdentityScope.sharedSource.rawValue
            ]
        )
        let consumer2ResultId = try store.registerAuthenticatedCredential(
            incomingConsumer2,
            usage: consumerUsage,
            note: nil,
            providerDisplayTitle: "Antigravity",
            insertImmediateProviderData: { _, _, _, _ in },
            ensureProviderSelected: { _ in }
        )
        check(consumer2ResultId == "antigravity:cred:agy-consumer-2",
              "[§6 #1] soft-hidden concrete case: consumer gets its own credential ID")
        check(ProviderManagedImportStore.reusedPairs.isEmpty,
              "[§6 #1] soft-hidden concrete case: managed file reuse never fires")
        check((try? String(contentsOf: hiddenCorpFile, encoding: .utf8)) == "hidden-corp-secret",
              "[§6 #1] soft-hidden concrete managed file bytes remain intact")
        check(store.accountRegistry.contains(where: { $0.id == "hidden-corp-row" && $0.isHidden && $0.credentialId == "agy-corp-hidden" && $0.accountId == "proj-corp" })
                && store.accountRegistry.contains(where: { $0.id == "hidden-orphan-corp-row" && $0.isHidden && $0.accountId == "proj-orphan" })
                && store.accountRegistry.contains(where: { $0.credentialId == "agy-consumer-2" && !$0.isHidden && $0.accountId == nil }),
              "[§6 #1] soft-hidden concrete row and hidden orphan concrete row remain untouched")

        // 3. Symmetric isolation & legacy sentinel parity: saved consumer (nil and aicode-consumers) protects consumer file from concrete workspace
        //    and marks consumer managed without suppressing concrete workspaces.
        for storedSentinel in [nil as String?, "aicode-consumers"] {
            let savedConsumerFile = tempDir.appendingPathComponent("saved-consumer-\(storedSentinel ?? "nil").json")
            let incomingCorpFile = tempDir.appendingPathComponent("incoming-corp-\(storedSentinel ?? "nil").json")
            try Data("saved-consumer-secret".utf8).write(to: savedConsumerFile)
            try Data("incoming-corp-secret".utf8).write(to: incomingCorpFile)
            ProviderManagedImportStore.reusedPairs.removeAll()

            var savedMetadata: [String: String] = [
                "accountEmail": email,
                "accountHandle": email,
                "sessionFingerprint": email,
                "sourceIdentifier": "antigravity-ide:\(email)"
            ]
            if let storedSentinel {
                savedMetadata["projectId"] = storedSentinel
                savedMetadata["project_id"] = storedSentinel
                savedMetadata["accountId"] = storedSentinel
            }
            AccountCredentialStore.shared.credentials = [
                AccountCredential(
                    id: "agy-saved-consumer",
                    providerId: "antigravity",
                    accountLabel: email,
                    authMethod: .authFile,
                    credential: savedConsumerFile.path,
                    metadata: savedMetadata
                )
            ]
            store.accountRegistry = [
                StoredProviderAccount(
                    id: "saved-consumer-row",
                    providerId: "antigravity",
                    email: email,
                    displayName: email,
                    note: nil,
                    accountId: storedSentinel,
                    providerResultId: "antigravity:cred:agy-saved-consumer",
                    credentialId: "agy-saved-consumer",
                    createdAt: "2026-11-28T00:00:00Z",
                    lastSeenAt: "2026-11-28T00:00:00Z",
                    isHidden: false,
                    isPermanentlyRemoved: false,
                    sourceFilePath: savedConsumerFile.path,
                    workspaceUserId: nil
                )
            ]

            let visibleMonitored = ProviderAuthManager.monitoredSessions(for: "antigravity", includeHidden: false)
            check(ProviderAuthManager.isCandidateManaged(consumerCandidate, monitored: visibleMonitored)
                    && !ProviderAuthManager.isCandidateManaged(corpCandidate, monitored: visibleMonitored),
                  "[§6 #2] saved consumer (\(storedSentinel ?? "nil")) marks consumer managed without suppressing concrete workspace")

            store.accountRegistry[0].isHidden = true
            check(store.hasHiddenRegistryMatch(providerId: "antigravity", normalizedEmail: email, normalizedAccountId: nil)
                    && store.hasHiddenRegistryMatch(providerId: "antigravity", normalizedEmail: email, normalizedAccountId: "aicode-consumers")
                    && !store.hasHiddenRegistryMatch(providerId: "antigravity", normalizedEmail: email, normalizedAccountId: "proj-corp"),
                  "[§6 #2] hidden consumer (\(storedSentinel ?? "nil")) suppresses consumer reconnect/background discovery without blocking proj-corp")

            store.accountRegistry[0].isHidden = false
            let incomingConcreteCred = AccountCredential(
                id: "agy-concrete-incoming",
                providerId: "antigravity",
                accountLabel: email,
                authMethod: .authFile,
                credential: incomingCorpFile.path,
                metadata: [
                    "projectId": "proj-corp",
                    "project_id": "proj-corp",
                    "sourceIdentifier": "antigravity-ide:\(email)",
                    "sessionFingerprint": email,
                    "identityScope": ProviderAuthCandidate.IdentityScope.sharedSource.rawValue
                ]
            )
            var concreteUsage = ProviderUsage(provider: "antigravity", label: "Antigravity")
            concreteUsage.accountEmail = email
            concreteUsage.usageAccountId = email
            concreteUsage.extra["projectId"] = AnyCodable("proj-corp")

            let concreteResultId = try store.registerAuthenticatedCredential(
                incomingConcreteCred,
                usage: concreteUsage,
                note: nil,
                providerDisplayTitle: "Antigravity",
                insertImmediateProviderData: { _, _, _, _ in },
                ensureProviderSelected: { _ in }
            )
            check(concreteResultId == "antigravity:cred:agy-concrete-incoming"
                    && ProviderManagedImportStore.reusedPairs.isEmpty
                    && (try? String(contentsOf: savedConsumerFile, encoding: .utf8)) == "saved-consumer-secret"
                    && store.accountRegistry.contains(where: { $0.id == "saved-consumer-row" && $0.credentialId == "agy-saved-consumer" })
                    && store.accountRegistry.contains(where: { $0.credentialId == "agy-concrete-incoming" && $0.accountId == "proj-corp" }),
                  "[§6 #1] symmetric: concrete workspace never overwrites saved consumer (\(storedSentinel ?? "nil"))")
        }

        // 4. Same-identity nil-project consumer reconnect alongside a visible concrete workspace reuses consumer credential only.
        let reconnectConsumerOld = tempDir.appendingPathComponent("reconnect-consumer-old.json")
        let reconnectConsumerNew = tempDir.appendingPathComponent("reconnect-consumer-new.json")
        try Data("old-consumer".utf8).write(to: reconnectConsumerOld)
        try Data("new-consumer".utf8).write(to: reconnectConsumerNew)
        ProviderManagedImportStore.reusedPairs.removeAll()
        AccountCredentialStore.shared.credentials = [
            corpCred,
            AccountCredential(
                id: "agy-consumer-hidden",
                providerId: "antigravity",
                accountLabel: email,
                authMethod: .authFile,
                credential: reconnectConsumerOld.path,
                metadata: [
                    "accountEmail": email,
                    "accountHandle": email,
                    "sessionFingerprint": email,
                    "sourceIdentifier": "antigravity-ide:\(email)"
                ]
            )
        ]
        store.accountRegistry = [
            StoredProviderAccount(
                id: "corp-visible-row",
                providerId: "antigravity",
                email: email,
                displayName: email,
                note: nil,
                accountId: "proj-corp",
                providerResultId: "antigravity:cred:agy-corp-1",
                credentialId: "agy-corp-1",
                createdAt: "2026-11-28T00:00:00Z",
                lastSeenAt: "2026-11-28T00:00:00Z",
                isHidden: false,
                isPermanentlyRemoved: false,
                sourceFilePath: corpFile.path,
                workspaceUserId: nil
            ),
            StoredProviderAccount(
                id: "consumer-hidden-row",
                providerId: "antigravity",
                email: email,
                displayName: email,
                note: nil,
                accountId: nil,
                providerResultId: "antigravity:cred:agy-consumer-hidden",
                credentialId: "agy-consumer-hidden",
                createdAt: "2026-11-28T00:00:00Z",
                lastSeenAt: "2026-11-28T00:00:00Z",
                isHidden: true,
                isPermanentlyRemoved: false,
                sourceFilePath: reconnectConsumerOld.path,
                workspaceUserId: nil
            )
        ]

        check(
            !ProviderAuthManager.isCandidateManaged(
                consumerCandidate,
                monitored: ProviderAuthManager.monitoredSessions(for: "antigravity", includeHidden: false)
            ) && ProviderAuthManager.isCandidateManaged(
                consumerCandidate,
                monitored: ProviderAuthManager.monitoredSessions(for: "antigravity", includeHidden: true)
            ),
            "[§6 #2] soft-hidden nil-project consumer alongside visible concrete workspace is connectable in dialog and suppressed in background"
        )
        let reconnectCred = AccountCredential(
            id: "agy-consumer-reconnect-ephemeral",
            providerId: "antigravity",
            accountLabel: email,
            authMethod: .authFile,
            credential: reconnectConsumerNew.path,
            metadata: [
                "sourceIdentifier": "antigravity-ide:\(email)",
                "sessionFingerprint": email,
                "identityScope": ProviderAuthCandidate.IdentityScope.sharedSource.rawValue
            ]
        )
        let reconnectResultId = try store.registerAuthenticatedCredential(
            reconnectCred,
            usage: consumerUsage,
            note: nil,
            providerDisplayTitle: "Antigravity",
            insertImmediateProviderData: { _, _, _, _ in },
            ensureProviderSelected: { _ in }
        )
        check(reconnectResultId == "antigravity:cred:agy-consumer-hidden"
                && (try? String(contentsOf: corpFile, encoding: .utf8)) == "corp-secret"
                && (try? String(contentsOf: reconnectConsumerOld, encoding: .utf8)) == "new-consumer"
                && store.accountRegistry.contains(where: { $0.id == "consumer-hidden-row" && !$0.isHidden && $0.credentialId == "agy-consumer-hidden" })
                && store.accountRegistry.contains(where: { $0.id == "corp-visible-row" && !$0.isHidden && $0.credentialId == "agy-corp-1" }),
              "[§6 #1] same-identity consumer reconnect reuses consumer credential and leaves concrete workspace untouched")

        // 5. Multi-concrete-project ambiguity (proj-a + proj-b): incoming nil-project credential returns nil (never guesses).
        AccountCredentialStore.shared.credentials = [
            corpCred,
            AccountCredential(
                id: "agy-corp-2",
                providerId: "antigravity",
                accountLabel: email,
                authMethod: .authFile,
                credential: "/tmp/corp-2.json",
                metadata: [
                    "projectId": "proj-other",
                    "accountEmail": email,
                    "accountHandle": email
                ]
            )
        ]
        check(
            store.existingAuthenticatedCredential(
                incomingCredential: reconnectCred,
                providerId: "antigravity",
                accountHandle: email,
                accountId: email,
                sessionFingerprint: email,
                sourceIdentifier: "antigravity-ide:\(email)",
                sourceIdentifierIsStable: false
            ) == nil,
            "[§6 #1] project-less incoming consumer never guesses across multiple concrete projects"
        )

        // 6. [§8 #1] Disjoint structural identity: concrete project literally named "consumer" NEVER collides with project-less consumers.
        check(
            AccountIdentityPolicy.normalizedAntigravityProjectId("consumer") == "consumer"
                && AccountIdentityPolicy.antigravitySessionIdentity(email: email, projectId: "consumer")
                    != AccountIdentityPolicy.antigravitySessionIdentity(email: email, projectId: nil)
                && AccountIdentityPolicy.antigravitySessionIdentity(email: email, projectId: "consumer")
                    != AccountIdentityPolicy.antigravitySessionIdentity(email: email, projectId: "aicode-consumers")
                && AccountIdentityPolicy.antigravitySessionIdentity(email: email, projectId: nil)
                    == AccountIdentityPolicy.antigravitySessionIdentity(email: email, projectId: "aicode-consumers"),
            "[§8 #1] AntigravitySessionIdentity keeps concrete \"consumer\" disjoint from nil and aicode-consumers while keeping nil == aicode-consumers"
        )

        let concreteConsumerFile = tempDir.appendingPathComponent("concrete-consumer.json")
        let incomingNilForConsumerTestFile = tempDir.appendingPathComponent("incoming-nil-consumer.json")
        try Data("concrete-consumer-secret".utf8).write(to: concreteConsumerFile)
        try Data("incoming-nil-secret".utf8).write(to: incomingNilForConsumerTestFile)
        ProviderManagedImportStore.reusedPairs.removeAll()
        let concreteLiteralConsumerCred = AccountCredential(
            id: "agy-concrete-consumer",
            providerId: "antigravity",
            accountLabel: email,
            authMethod: .authFile,
            credential: concreteConsumerFile.path,
            metadata: [
                "projectId": "consumer",
                "project_id": "consumer",
                "accountId": "consumer",
                "accountEmail": email,
                "accountHandle": email,
                "sessionFingerprint": email,
                "sourceIdentifier": "antigravity-ide:\(email)"
            ]
        )
        AccountCredentialStore.shared.credentials = [concreteLiteralConsumerCred]
        store.accountRegistry = [
            StoredProviderAccount(
                id: "concrete-consumer-row",
                providerId: "antigravity",
                email: email,
                displayName: email,
                note: nil,
                accountId: "consumer",
                providerResultId: "antigravity:cred:agy-concrete-consumer",
                credentialId: "agy-concrete-consumer",
                createdAt: "2026-11-28T00:00:00Z",
                lastSeenAt: "2026-11-28T00:00:00Z",
                isHidden: false,
                isPermanentlyRemoved: false,
                sourceFilePath: concreteConsumerFile.path,
                workspaceUserId: nil
            )
        ]
        let concreteConsumerCandidate = makeCandidate(workspaceId: "consumer", path: concreteConsumerFile.path)
        let sentinelConsumerCandidate = makeCandidate(workspaceId: "aicode-consumers", path: incomingNilForConsumerTestFile.path)
        check(
            !ProviderAuthManager.isCandidateManaged(
                consumerCandidate,
                monitored: ProviderAuthManager.monitoredSessions(for: "antigravity", includeHidden: false)
            ) && !ProviderAuthManager.isCandidateManaged(
                consumerCandidate,
                monitored: ProviderAuthManager.monitoredSessions(for: "antigravity", includeHidden: true)
            ) && !ProviderAuthManager.isCandidateManaged(
                sentinelConsumerCandidate,
                monitored: ProviderAuthManager.monitoredSessions(for: "antigravity", includeHidden: true)
            ) && ProviderAuthManager.isCandidateManaged(
                concreteConsumerCandidate,
                monitored: ProviderAuthManager.monitoredSessions(for: "antigravity", includeHidden: false)
            ),
            "[§8 #1] Direction A: concrete project \"consumer\" does not mark nil/aicode-consumers candidate as managed"
        )
        store.accountRegistry[0].isHidden = true
        check(
            !store.hasHiddenRegistryMatch(providerId: "antigravity", normalizedEmail: email, normalizedAccountId: nil)
                && !store.hasHiddenRegistryMatch(providerId: "antigravity", normalizedEmail: email, normalizedAccountId: "aicode-consumers")
                && store.hasHiddenRegistryMatch(providerId: "antigravity", normalizedEmail: email, normalizedAccountId: "consumer"),
            "[§8 #1] Direction A: hidden concrete \"consumer\" suppresses only \"consumer\", not nil/aicode-consumers"
        )
        store.accountRegistry[0].isHidden = false
        let incomingNilVsLiteralConsumer = AccountCredential(
            id: "agy-nil-vs-literal-consumer",
            providerId: "antigravity",
            accountLabel: email,
            authMethod: .authFile,
            credential: incomingNilForConsumerTestFile.path,
            metadata: [
                "sourceIdentifier": "antigravity-ide:\(email)",
                "sessionFingerprint": email,
                "identityScope": ProviderAuthCandidate.IdentityScope.sharedSource.rawValue
            ]
        )
        let nilVsLiteralResultId = try store.registerAuthenticatedCredential(
            incomingNilVsLiteralConsumer,
            usage: consumerUsage,
            note: nil,
            providerDisplayTitle: "Antigravity",
            insertImmediateProviderData: { _, _, _, _ in },
            ensureProviderSelected: { _ in }
        )
        check(
            nilVsLiteralResultId == "antigravity:cred:agy-nil-vs-literal-consumer"
                && ProviderManagedImportStore.reusedPairs.isEmpty
                && (try? String(contentsOf: concreteConsumerFile, encoding: .utf8)) == "concrete-consumer-secret"
                && store.accountRegistry.contains(where: { $0.id == "concrete-consumer-row" && $0.accountId == "consumer" && $0.credentialId == "agy-concrete-consumer" }),
            "[§8 #1] Direction A: incoming nil consumer never reuses or overwrites concrete \"consumer\" credential or file"
        )

        for savedSentinel in [nil as String?, "aicode-consumers"] {
            let savedLiteralConsumerFile = tempDir.appendingPathComponent("saved-nil-vs-lit-\(savedSentinel ?? "nil").json")
            let incomingConcreteConsumerFile = tempDir.appendingPathComponent("incoming-lit-consumer-\(savedSentinel ?? "nil").json")
            try Data("saved-nil-consumer-secret".utf8).write(to: savedLiteralConsumerFile)
            try Data("incoming-literal-consumer-secret".utf8).write(to: incomingConcreteConsumerFile)
            ProviderManagedImportStore.reusedPairs.removeAll()

            var meta: [String: String] = [
                "accountEmail": email,
                "accountHandle": email,
                "sessionFingerprint": email,
                "sourceIdentifier": "antigravity-ide:\(email)"
            ]
            if let savedSentinel {
                meta["projectId"] = savedSentinel
                meta["project_id"] = savedSentinel
                meta["accountId"] = savedSentinel
            }
            AccountCredentialStore.shared.credentials = [
                AccountCredential(
                    id: "agy-saved-nil-lit",
                    providerId: "antigravity",
                    accountLabel: email,
                    authMethod: .authFile,
                    credential: savedLiteralConsumerFile.path,
                    metadata: meta
                )
            ]
            store.accountRegistry = [
                StoredProviderAccount(
                    id: "saved-nil-lit-row",
                    providerId: "antigravity",
                    email: email,
                    displayName: email,
                    note: nil,
                    accountId: savedSentinel,
                    providerResultId: "antigravity:cred:agy-saved-nil-lit",
                    credentialId: "agy-saved-nil-lit",
                    createdAt: "2026-11-28T00:00:00Z",
                    lastSeenAt: "2026-11-28T00:00:00Z",
                    isHidden: false,
                    isPermanentlyRemoved: false,
                    sourceFilePath: savedLiteralConsumerFile.path,
                    workspaceUserId: nil
                )
            ]
            check(
                !ProviderAuthManager.isCandidateManaged(
                    concreteConsumerCandidate,
                    monitored: ProviderAuthManager.monitoredSessions(for: "antigravity", includeHidden: false)
                ) && !ProviderAuthManager.isCandidateManaged(
                    concreteConsumerCandidate,
                    monitored: ProviderAuthManager.monitoredSessions(for: "antigravity", includeHidden: true)
                ),
                "[§8 #1] Direction B: saved consumer (\(savedSentinel ?? "nil")) never marks concrete \"consumer\" candidate as managed"
            )
            store.accountRegistry[0].isHidden = true
            check(
                !store.hasHiddenRegistryMatch(providerId: "antigravity", normalizedEmail: email, normalizedAccountId: "consumer")
                    && store.hasHiddenRegistryMatch(providerId: "antigravity", normalizedEmail: email, normalizedAccountId: nil),
                "[§8 #1] Direction B: hidden consumer (\(savedSentinel ?? "nil")) never suppresses concrete \"consumer\""
            )
            store.accountRegistry[0].isHidden = false

            let incomingLiteralCred = AccountCredential(
                id: "agy-incoming-literal-consumer",
                providerId: "antigravity",
                accountLabel: email,
                authMethod: .authFile,
                credential: incomingConcreteConsumerFile.path,
                metadata: [
                    "projectId": "consumer",
                    "project_id": "consumer",
                    "sourceIdentifier": "antigravity-ide:\(email)",
                    "sessionFingerprint": email,
                    "identityScope": ProviderAuthCandidate.IdentityScope.sharedSource.rawValue
                ]
            )
            var literalUsage = ProviderUsage(provider: "antigravity", label: "Antigravity")
            literalUsage.accountEmail = email
            literalUsage.usageAccountId = email
            literalUsage.extra["projectId"] = AnyCodable("consumer")

            let literalResultId = try store.registerAuthenticatedCredential(
                incomingLiteralCred,
                usage: literalUsage,
                note: nil,
                providerDisplayTitle: "Antigravity",
                insertImmediateProviderData: { _, _, _, _ in },
                ensureProviderSelected: { _ in }
            )
            check(
                literalResultId == "antigravity:cred:agy-incoming-literal-consumer"
                    && ProviderManagedImportStore.reusedPairs.isEmpty
                    && (try? String(contentsOf: savedLiteralConsumerFile, encoding: .utf8)) == "saved-nil-consumer-secret"
                    && store.accountRegistry.contains(where: { $0.id == "saved-nil-lit-row" && $0.credentialId == "agy-saved-nil-lit" })
                    && store.accountRegistry.contains(where: { $0.credentialId == "agy-incoming-literal-consumer" && $0.accountId == "consumer" }),
                "[§8 #1] Direction B: concrete \"consumer\" registers separately without overwriting saved consumer (\(savedSentinel ?? "nil"))"
            )
        }

        // 7. [§8 #2] Live-resolved identity convergence, soft-hidden, and tombstone parity.
        //    (Note: AntigravityLocalQuotaReader-injected resolveLocalActiveProjectId unit + 2-pass E2E
        //     live in run_post_r6_anti_ban_cache_regression.sh where @testable import QuotaBackend is active.)
        let resolvedFromStatus: String? = "Live-Proj-42"
        let resolvedOffline: String? = await AntigravityProvider(homeDirectory: tempDir.path, timeoutSeconds: 5)
            .resolveLocalActiveProjectId(forEmail: email)
        check(
            resolvedOffline == nil,
            "[§8 #2] resolveLocalActiveProjectId returns nil when no local IDE process is running"
        )

        let liveProjCred = AccountCredential(
            id: "agy-live-proj-42",
            providerId: "antigravity",
            accountLabel: email,
            authMethod: .authFile,
            credential: "/tmp/live-proj-42.json",
            metadata: [
                "projectId": "Live-Proj-42",
                "project_id": "Live-Proj-42",
                "accountId": "Live-Proj-42",
                "accountEmail": email,
                "accountHandle": email
            ]
        )
        AccountCredentialStore.shared.credentials = [liveProjCred]
        store.accountRegistry = [
            StoredProviderAccount(
                id: "live-proj-row",
                providerId: "antigravity",
                email: email,
                displayName: email,
                note: nil,
                accountId: "Live-Proj-42",
                providerResultId: "antigravity:cred:agy-live-proj-42",
                credentialId: "agy-live-proj-42",
                createdAt: "2026-11-28T00:00:00Z",
                lastSeenAt: "2026-11-28T00:00:00Z",
                isHidden: false,
                isPermanentlyRemoved: false,
                sourceFilePath: "/tmp/live-proj-42.json",
                workspaceUserId: nil
            )
        ]
        let unresolvedMonitoredVisible = ProviderAuthManager.monitoredSessions(for: "antigravity", includeHidden: false)
        check(
            !ProviderAuthManager.isCandidateManaged(consumerCandidate, monitored: unresolvedMonitoredVisible)
                && ProviderAuthManager.isCandidateManaged(consumerCandidate, monitored: unresolvedMonitoredVisible, resolvedWorkspaceId: resolvedFromStatus)
                && ProviderAuthManager.isCredentialAlreadyManaged(liveProjCred, includeHidden: true)
                && !ProviderAuthManager.isCredentialAlreadyManaged(incomingConsumerCred, includeHidden: true),
            "[§8 #2] nil-storage candidate & resolved credential converge on Live-Proj-42 without marking genuine nil consumer managed"
        )

        store.accountRegistry[0].isHidden = true
        check(
            !ProviderAuthManager.isCandidateManaged(consumerCandidate, resolvedWorkspaceId: "Live-Proj-42", includeHidden: false)
                && ProviderAuthManager.isCandidateManaged(consumerCandidate, resolvedWorkspaceId: "Live-Proj-42", includeHidden: true)
                && store.hasHiddenRegistryMatch(providerId: "antigravity", normalizedEmail: email, normalizedAccountId: "Live-Proj-42")
                && !store.hasHiddenRegistryMatch(providerId: "antigravity", normalizedEmail: email, normalizedAccountId: nil),
            "[§8 #2] soft-hidden Live-Proj-42 remains connectable in UI, skipped in background, and does not suppress genuine nil consumer"
        )
        store.accountRegistry[0].isPermanentlyRemoved = true
        check(
            store.hasHiddenRegistryMatch(providerId: "antigravity", normalizedEmail: email, normalizedAccountId: "Live-Proj-42")
                && !store.hasHiddenRegistryMatch(providerId: "antigravity", normalizedEmail: email, normalizedAccountId: nil),
            "[§8 #2] permanently tombstoned Live-Proj-42 suppresses Live-Proj-42 without blocking genuine nil consumer"
        )
    }

    static func testProductionCredentialStoreFaultInjection() throws {
        var persistedVaultData: Data?
        var shouldFailWrite = false
        let makeVaultStore: () -> QuotaBackend.AccountCredentialStore = {
            QuotaBackend.AccountCredentialStore(
                readVaultData: { persistedVaultData },
                writeVaultData: { data in
                    if shouldFailWrite {
                        throw CredentialStoreError.keychainWriteFailed(-25291)
                    }
                    persistedVaultData = data
                }
            )
        }

        let vaultStore = makeVaultStore()
        let codex1 = AccountCredential(
            id: "vault-codex-1",
            providerId: "codex",
            accountLabel: "c1@example.com",
            authMethod: .authFile,
            credential: "/tmp/vault-c1/auth.json",
            metadata: ["accountId": "acct-1", "workspaceUserId": "user-1"]
        )
        let codex2 = AccountCredential(
            id: "vault-codex-2",
            providerId: "codex",
            accountLabel: "c2@example.com",
            authMethod: .authFile,
            credential: "/tmp/vault-c2/auth.json",
            metadata: ["accountId": "acct-2", "workspaceUserId": "user-2"]
        )
        let agy1 = AccountCredential(
            id: "vault-agy-1",
            providerId: "antigravity",
            accountLabel: "agy1@example.com",
            authMethod: .authFile,
            credential: "/tmp/vault-agy1/auth.json",
            metadata: ["projectId": "proj-1", "accountEmail": "agy1@example.com"]
        )
        try vaultStore.saveCredential(codex1)
        try vaultStore.saveCredential(codex2)
        try vaultStore.saveCredential(agy1)

        shouldFailWrite = true
        var didThrowSingle = false
        do {
            try vaultStore.deleteCredential(codex1)
        } catch {
            didThrowSingle = true
        }
        check(didThrowSingle, "FIX-02: deleteCredential throws when vault persistence fails")
        check(vaultStore.loadCredential(providerId: "codex", credentialId: "vault-codex-1") != nil,
              "FIX-02: in-memory cache retains credential when single delete write fails")
        check(makeVaultStore().loadCredential(providerId: "codex", credentialId: "vault-codex-1") != nil,
              "FIX-02: persistent storage retains credential when single delete write fails")

        var didThrowBatch = false
        do {
            try vaultStore.deleteCredentials([codex1, codex2])
        } catch {
            didThrowBatch = true
        }
        check(didThrowBatch, "R4: deleteCredentials([codex1, codex2]) throws when vault persistence fails")
        check(vaultStore.loadCredentials(for: "codex").map(\.id).sorted() == ["vault-codex-1", "vault-codex-2"],
              "R4: in-memory cache retains all batch credentials when single-write batch delete fails")
        check(makeVaultStore().loadCredentials(for: "codex").map(\.id).sorted() == ["vault-codex-1", "vault-codex-2"],
              "R4: persistent storage retains all batch credentials when single-write batch delete fails")

        var didThrowProvider = false
        do {
            try vaultStore.deleteCredentials(for: "CODEX")
        } catch {
            didThrowProvider = true
        }
        check(didThrowProvider, "FIX-02: deleteCredentials(for:) throws when vault persistence fails")
        check(vaultStore.loadCredentials(for: "codex").count == 2,
              "FIX-02: in-memory cache retains provider credentials when provider delete write fails")
        check(vaultStore.loadCredentials(for: "antigravity").count == 1,
              "FIX-02: other provider credentials remain untouched on failed provider delete")

        shouldFailWrite = false
        try vaultStore.deleteCredentials([codex1, codex2])
        check(vaultStore.loadCredentials(for: "codex").isEmpty,
              "R4: deleteCredentials([codex1, codex2]) removes all batch credentials in one write")
        try vaultStore.saveCredential(codex1)
        try vaultStore.deleteCredentials(for: "CODEX")
        check(vaultStore.loadCredentials(for: "codex").isEmpty,
              "FIX-02: deleteCredentials(for:) removes target provider after successful write")
        check(vaultStore.loadCredentials(for: "antigravity").map(\.id) == ["vault-agy-1"],
              "FIX-02: deleteCredentials(for:) preserves other providers")
        let reloaded = makeVaultStore()
        check(reloaded.loadCredentials(for: "codex").isEmpty && reloaded.loadCredentials(for: "antigravity").map(\.id) == ["vault-agy-1"],
              "FIX-02: reloaded store matches persisted deletion")
    }

    @MainActor
    static func testAntigravityOAuthPKCEAndCallbackHardening() async throws {
        // RFC 7636 Appendix B known-answer vector
        let rfcVerifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
        let rfcChallenge = AntigravityLoginCoordinator.pkceCodeChallenge(for: rfcVerifier)
        check(rfcChallenge == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM",
              "FIX-03: RFC 7636 S256 known-answer vector matches")

        let expectedRedirect = URL(string: "http://127.0.0.1:54321/oauth2callback")!
        let authURL = AntigravityLoginCoordinator.makeAuthURL(
            clientId: "client-id-1",
            redirectURL: expectedRedirect,
            stateToken: "state-123",
            codeChallenge: rfcChallenge
        )!
        let authItems = URLComponents(url: authURL, resolvingAgainstBaseURL: false)?.queryItems ?? []
        check(AntigravityLoginCoordinator.queryParameter("code_challenge", in: authItems) == .single(rfcChallenge),
              "FIX-03: authorization URL includes code_challenge")
        check(AntigravityLoginCoordinator.queryParameter("code_challenge_method", in: authItems) == .single("S256"),
              "FIX-03: authorization URL includes code_challenge_method=S256")
        check(AntigravityLoginCoordinator.queryParameter("state", in: authItems) == .single("state-123"),
              "FIX-03: authorization URL preserves state")
        let grantedScopes = Set((AntigravityLoginCoordinator.queryParameter("scope", in: authItems) == .single("") ? "" : authItems.first(where: { $0.name == "scope" })?.value ?? "")
            .split(separator: " ").map(String.init))
        for requiredScope in [
            "openid",
            "https://www.googleapis.com/auth/cloud-platform",
            "https://www.googleapis.com/auth/userinfo.email",
            "https://www.googleapis.com/auth/userinfo.profile",
            "https://www.googleapis.com/auth/cclog",
            "https://www.googleapis.com/auth/experimentsandconfigs",
            "https://www.googleapis.com/auth/aicode"
        ] {
            check(grantedScopes.contains(requiredScope),
                  "AGY OAuth scope includes \(requiredScope)")
        }

        let tokenReq = AntigravityLoginCoordinator.makeTokenRequest(
            clientId: "client-id-1",
            clientSecret: "secret-1",
            code: "auth-code-xyz",
            redirectURL: expectedRedirect,
            codeVerifier: rfcVerifier
        )
        let bodyString = String(data: tokenReq.httpBody ?? Data(), encoding: .utf8) ?? ""
        let bodyItems = URLComponents(string: "http://127.0.0.1?\(bodyString)")?.queryItems ?? []
        check(AntigravityLoginCoordinator.queryParameter("code_verifier", in: bodyItems) == .single(rfcVerifier),
              "FIX-03: token exchange POST body includes code_verifier")
        check(AntigravityLoginCoordinator.queryParameter("client_secret", in: bodyItems) == .single("secret-1"),
              "FIX-03: token exchange POST body preserves client_secret")

        // FIX-04: Origin-form GET with matching Host/port succeeds
        let validOriginGET = "GET /oauth2callback?code=CODE1&state=STATE1 HTTP/1.1\r\nHost: 127.0.0.1:54321\r\n\r\n"
        let parsedValid = AntigravityLoginCoordinator.parseCallbackRequest(validOriginGET, expectedRedirectURL: expectedRedirect)
        check(parsedValid != nil && AntigravityLoginCoordinator.isSuccessfulCallbackURL(parsedValid!, expectedRedirectURL: expectedRedirect),
              "FIX-04: valid origin-form GET with Host port is accepted")

        // FIX-04: Substring host, substring path, wrong method, wrong port are rejected
        let badHost = "GET http://localhost.example.invalid:54321/oauth2callback?code=1&state=2 HTTP/1.1\r\nHost: localhost.example.invalid:54321\r\n\r\n"
        check(AntigravityLoginCoordinator.parseCallbackRequest(badHost, expectedRedirectURL: expectedRedirect) == nil,
              "FIX-04: substring host is rejected")
        let badPath = "GET /prefix/oauth2callback?code=1&state=2 HTTP/1.1\r\nHost: 127.0.0.1:54321\r\n\r\n"
        check(AntigravityLoginCoordinator.parseCallbackRequest(badPath, expectedRedirectURL: expectedRedirect) == nil,
              "FIX-04: non-exact callback path is rejected")
        let badMethod = "POST /oauth2callback?code=1&state=2 HTTP/1.1\r\nHost: 127.0.0.1:54321\r\n\r\n"
        check(AntigravityLoginCoordinator.parseCallbackRequest(badMethod, expectedRedirectURL: expectedRedirect) == nil,
              "FIX-04: non-GET method is rejected")
        let badPort = "GET /oauth2callback?code=1&state=2 HTTP/1.1\r\nHost: 127.0.0.1:9999\r\n\r\n"
        check(AntigravityLoginCoordinator.parseCallbackRequest(badPort, expectedRedirectURL: expectedRedirect) == nil,
              "FIX-04: mismatched Host port is rejected")

        // FIX-03 & FIX-04: Session lifecycle, state-first error handling, and single-flight token exchange
        final class VerifierRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private(set) var values: [String] = []
            func append(_ value: String) {
                lock.lock()
                defer { lock.unlock() }
                values.append(value)
            }
        }
        let capturedTokenVerifiers = VerifierRecorder()
        let coordinator = AntigravityLoginCoordinator(
            dataLoader: { request in
                if request.url == AntigravityLoginCoordinator.tokenURL {
                    let body = String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""
                    let items = URLComponents(string: "http://127.0.0.1?\(body)")?.queryItems ?? []
                    if case .single(let v) = AntigravityLoginCoordinator.queryParameter("code_verifier", in: items) {
                        capturedTokenVerifiers.append(v)
                    }
                    let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                    return (Data(#"{"access_token":"mock-access","refresh_token":"mock-refresh","expires_in":3600}"#.utf8), resp)
                }
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(#"{"email":"agy-user@example.com"}"#.utf8), resp)
            },
            oauthConfigurationProvider: {
                .init(clientId: "test-client-id", clientSecret: "test-client-secret")
            },
            openBrowserHandler: { _ in }
        )

        coordinator.activateSessionForTesting(port: 54321)
        let firstAuthURL = coordinator.authURL!
        let firstQuery = URLComponents(url: firstAuthURL, resolvingAgainstBaseURL: false)!.queryItems!
        guard case .single(let firstState) = AntigravityLoginCoordinator.queryParameter("state", in: firstQuery),
              case .single(let firstChallenge) = AntigravityLoginCoordinator.queryParameter("code_challenge", in: firstQuery) else {
            fatalError("Missing state or code_challenge on first session")
        }

        // Unauthenticated OAuth error callback (wrong/missing state) must NOT abort active waitingForBrowser session
        let forgedErrorReq = "GET /oauth2callback?error=access_denied&state=wrong-state HTTP/1.1\r\nHost: 127.0.0.1:54321\r\n\r\n"
        let forgedResp = await coordinator.processRawHTTPRequest(forgedErrorReq)
        check(forgedResp.statusLine.contains("400"), "FIX-04: forged error callback without valid state returns 400")
        check(coordinator.phase == .waitingForBrowser, "FIX-04: forged error callback does not abort active session")
        check(capturedTokenVerifiers.values.isEmpty, "FIX-04: forged callback never triggers token exchange")

        // Duplicate state parameter is rejected without tearing down the active session
        let dupStateReq = "GET /oauth2callback?code=c1&state=\(firstState)&state=evil HTTP/1.1\r\nHost: 127.0.0.1:54321\r\n\r\n"
        _ = await coordinator.processRawHTTPRequest(dupStateReq)
        check(coordinator.phase == .waitingForBrowser, "FIX-04: duplicate state parameter rejected without aborting session")

        // Start a second session and verify distinct PKCE challenge + old callback rejection
        coordinator.activateSessionForTesting(port: 54322)
        let secondAuthURL = coordinator.authURL!
        let secondQuery = URLComponents(url: secondAuthURL, resolvingAgainstBaseURL: false)!.queryItems!
        guard case .single(let secondState) = AntigravityLoginCoordinator.queryParameter("state", in: secondQuery),
              case .single(let secondChallenge) = AntigravityLoginCoordinator.queryParameter("code_challenge", in: secondQuery) else {
            fatalError("Missing state or code_challenge on second session")
        }
        check(firstChallenge != secondChallenge && firstState != secondState,
              "FIX-03: distinct sessions generate distinct PKCE challenges and states")

        let staleSessionCallback = "GET /oauth2callback?code=ValidCode&state=\(firstState) HTTP/1.1\r\nHost: 127.0.0.1:54322\r\n\r\n"
        _ = await coordinator.processRawHTTPRequest(staleSessionCallback)
        check(coordinator.phase == .waitingForBrowser && capturedTokenVerifiers.values.isEmpty,
              "FIX-03/04: callback with previous session's state is rejected on new session")

        // Valid callback on second session succeeds and sends matching PKCE verifier
        let validSecondCallback = "GET /oauth2callback?code=ValidCode2&state=\(secondState) HTTP/1.1\r\nHost: 127.0.0.1:54322\r\n\r\n"
        let okResp = await coordinator.processRawHTTPRequest(validSecondCallback)
        check(okResp.statusLine == "HTTP/1.1 200 OK" && coordinator.phase == .succeeded,
              "FIX-03/04: valid origin-form callback completes login")
        check(capturedTokenVerifiers.values.count == 1 && AntigravityLoginCoordinator.pkceCodeChallenge(for: capturedTokenVerifiers.values[0]) == secondChallenge,
              "FIX-03: token exchange sent the exact PKCE code_verifier matching session 2's code_challenge")

        // Duplicate replay of the same callback does not trigger a second token exchange
        let replayResp = await coordinator.processRawHTTPRequest(validSecondCallback)
        check(replayResp.statusLine.contains("400") && capturedTokenVerifiers.values.count == 1,
              "FIX-04: replayed callback after completion is rejected without duplicate token exchange")

        coordinator.discardImportedSession()

        // R3: Loopback listener setup fails closed instead of falling back to wildcard (.any)
        var didThrowLoopbackSetup = false
        do {
            _ = try AntigravityLoginCoordinator.makeLoopbackListener(maxAttempts: 2, portAllocator: { nil })
        } catch {
            didThrowLoopbackSetup = true
        }
        check(didThrowLoopbackSetup, "R3: makeLoopbackListener fails closed when loopback port allocation fails")

        let failingListenerCoordinator = AntigravityLoginCoordinator(
            dataLoader: { _ in fatalError("Should not load network on listener setup failure") },
            oauthConfigurationProvider: {
                .init(clientId: "test-client-id", clientSecret: "test-client-secret")
            },
            openBrowserHandler: { _ in },
            listenerFactory: {
                try AntigravityLoginCoordinator.makeLoopbackListener(maxAttempts: 1, portAllocator: { nil })
            }
        )
        failingListenerCoordinator.start()
        if case .failed = failingListenerCoordinator.phase {
            check(failingListenerCoordinator.authURL == nil, "R3: coordinator does not publish authURL when loopback listener fails closed")
        } else {
            fatalError("R3: expected coordinator phase to be .failed when loopback listener setup fails")
        }

        // R2 / Policy compliance: direct Antigravity browser OAuth must fail closed with 0 listeners, 0 browser launches, and 0 network calls
        var browserOpenedCount = 0
        let blockedOAuthCoordinator = AntigravityLoginCoordinator(
            dataLoader: { _ in
                fatalError("Policy-blocked OAuth must not make network calls")
            },
            oauthConfigurationProvider: {
                .init(clientId: "test-client-id", clientSecret: "test-client-secret")
            },
            openBrowserHandler: { _ in
                browserOpenedCount += 1
            },
            listenerFactory: {
                fatalError("Policy-blocked OAuth must not start a loopback listener")
            }
        )
        blockedOAuthCoordinator.start()
        if case .failed(let message) = blockedOAuthCoordinator.phase {
            check(message.contains("policy compliance")
                    && blockedOAuthCoordinator.authURL == nil
                    && !blockedOAuthCoordinator.isRunning
                    && browserOpenedCount == 0,
                  "R2/Policy: AntigravityLoginCoordinator.start() fails closed with 0 browser opens and 0 HTTP calls")
        } else {
            fatalError("R2/Policy: expected coordinator phase to fail closed on start()")
        }
        blockedOAuthCoordinator.discardImportedSession()
    }

    @MainActor
    static func testAntigravityAccountSwitcher() async {
        let fm = FileManager.default
        let tempHome = fm.temporaryDirectory.appendingPathComponent("agy-switcher-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempHome) }

        let dbDir = tempHome.appendingPathComponent("Library/Application Support/Antigravity/User/globalStorage", isDirectory: true)
        try! fm.createDirectory(at: dbDir, withIntermediateDirectories: true)
        let dbPath = dbDir.appendingPathComponent("state.vscdb").path

        var db: OpaquePointer?
        check(sqlite3_open(dbPath, &db) == SQLITE_OK, "AGY Switcher: create isolated temp state.vscdb")
        _ = sqlite3_exec(db, "CREATE TABLE ItemTable (key TEXT UNIQUE ON CONFLICT REPLACE, value TEXT);", nil, nil, nil)

        // Seed Account 1 in state.vscdb with Field 19 in jetskiStateSync and Field 33 in userStatusProtoBinaryBase64
        let initialOAuthInfo = AntigravityAccountSwitcher.ProtobufCodec.createOAuthTokenInfo(
            accessToken: "ya29.acc1_initial_token",
            refreshToken: "1//0g_acc1_initial_refresh_token_secret_value",
            expirySeconds: 1_800_000_000,
            includeZeroNanos: false
        )
        var initialJetski = AntigravityAccountSwitcher.ProtobufCodec.encodeLenDelimField(6, payload: initialOAuthInfo)
        let field19Marker = Data("preserved-field-19-agent-prefs".utf8)
        initialJetski.append(AntigravityAccountSwitcher.ProtobufCodec.encodeLenDelimField(19, payload: field19Marker))

        var initialUserStatus = AntigravityAccountSwitcher.ProtobufCodec.encodeStringField(3, value: "acc1")
        initialUserStatus.append(AntigravityAccountSwitcher.ProtobufCodec.encodeStringField(7, value: "acc1@gmail.com"))
        let field33Marker = Data("preserved-field-33-tier-metadata".utf8)
        initialUserStatus.append(AntigravityAccountSwitcher.ProtobufCodec.encodeLenDelimField(33, payload: field33Marker))

        let initialAuthStatus: [String: Any] = [
            "name": "acc1",
            "email": "acc1@gmail.com",
            "apiKey": "ya29.acc1_initial_token",
            "userStatusProtoBinaryBase64": initialUserStatus.base64EncodedString()
        ]
        let initialAuthStatusStr = String(data: try! JSONSerialization.data(withJSONObject: initialAuthStatus), encoding: .utf8)!

        let insertSQL = "INSERT OR REPLACE INTO ItemTable (key, value) VALUES (?, ?);"
        func put(_ k: String, _ v: String) {
            var stmt: OpaquePointer?
            sqlite3_prepare_v2(db, insertSQL, -1, &stmt, nil)
            sqlite3_bind_text(stmt, 1, (k as NSString).utf8String, -1, nil)
            sqlite3_bind_text(stmt, 2, (v as NSString).utf8String, -1, nil)
            sqlite3_step(stmt)
            sqlite3_finalize(stmt)
        }
        put("antigravityAuthStatus", initialAuthStatusStr)
        put("jetskiStateSync.agentManagerInitState", initialJetski.base64EncodedString())
        sqlite3_close(db)

        // 1. Verify initial detection & refresh token extraction from jetskiStateSync
        let detected1 = AntigravityAccountSwitcher.detectActiveAccount(homeDirectory: tempHome.path)
        check(detected1?.email == "acc1@gmail.com", "AGY Switcher: detects initial active email from state.vscdb")
        let extractedRefresh1 = AntigravityAccountSwitcher.extractRefreshToken(homeDirectory: tempHome.path)
        check(extractedRefresh1 == "1//0g_acc1_initial_refresh_token_secret_value",
              "AGY Switcher: extracts refresh_token from jetskiStateSync.agentManagerInitState")

        // 2. Write Account 2 auth file and switch to Account 2
        let acc2File = tempHome.appendingPathComponent("acc2.json")
        let acc2JSON: [String: Any] = [
            "access_token": "ya29.acc2_switched_token",
            "refresh_token": "1//0g_acc2_switched_refresh_token_secret_value",
            "email": "acc2@gmail.com",
            "expired": "2030-01-01T00:00:00Z",
            "token_type": "Bearer"
        ]
        try! JSONSerialization.data(withJSONObject: acc2JSON).write(to: acc2File)

        let switched2 = try! AntigravityAccountSwitcher.switchAccount(
            authFileURL: acc2File,
            fallbackEmail: "acc2@gmail.com",
            fallbackName: "Account Two",
            homeDirectory: tempHome.path
        )
        check(switched2.email == "acc2@gmail.com", "AGY Switcher: switchAccount returns switched email")

        let detected2 = AntigravityAccountSwitcher.detectActiveAccount(homeDirectory: tempHome.path)
        check(detected2?.email == "acc2@gmail.com", "AGY Switcher: state.vscdb now reports acc2@gmail.com as active")
        let extractedRefresh2 = AntigravityAccountSwitcher.extractRefreshToken(homeDirectory: tempHome.path)
        check(extractedRefresh2 == "1//0g_acc2_switched_refresh_token_secret_value",
              "AGY Switcher: state.vscdb now contains Account 2 refresh_token")

        // Verify Field 19 in jetskiStateSync and Field 33 in userStatusProtoBinaryBase64 were preserved
        var verifyDB: OpaquePointer?
        sqlite3_open_v2(dbPath, &verifyDB, SQLITE_OPEN_READONLY, nil)
        func get(_ k: String) -> String? {
            var stmt: OpaquePointer?
            sqlite3_prepare_v2(verifyDB, "SELECT value FROM ItemTable WHERE key = ?", -1, &stmt, nil)
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, (k as NSString).utf8String, -1, nil)
            guard sqlite3_step(stmt) == SQLITE_ROW, let c = sqlite3_column_text(stmt, 0) else { return nil }
            return String(cString: c)
        }
        let jetskiAfter = Data(base64Encoded: get("jetskiStateSync.agentManagerInitState") ?? "") ?? Data()
        check(jetskiAfter.range(of: field19Marker) != nil,
              "AGY Switcher: preserves Field 19 preferences in jetskiStateSync.agentManagerInitState across switch")
        check(get("antigravityOnboarding") == "true",
              "AGY Switcher: sets antigravityOnboarding = true on switch")
        sqlite3_close(verifyDB)

        // 3. Switch back to Account 1 using an IDE-imported auth file without refresh_token (recovers from snapshot)
        let acc1File = tempHome.appendingPathComponent("acc1_ide.json")
        let acc1JSON: [String: Any] = [
            "access_token": "ya29.acc1_ide_token",
            "email": "acc1@gmail.com",
            "expired": "2000-01-01T00:00:00Z"
        ]
        try! JSONSerialization.data(withJSONObject: acc1JSON).write(to: acc1File)
        _ = try! AntigravityAccountSwitcher.switchAccount(
            authFileURL: acc1File,
            fallbackEmail: "acc1@gmail.com",
            homeDirectory: tempHome.path
        )
        check(AntigravityAccountSwitcher.detectActiveAccount(homeDirectory: tempHome.path)?.email == "acc1@gmail.com",
              "AGY Switcher: switches back to acc1@gmail.com")
        check(AntigravityAccountSwitcher.extractRefreshToken(homeDirectory: tempHome.path) == "1//0g_acc1_initial_refresh_token_secret_value",
              "AGY Switcher: recovers Account 1 refresh_token from snapshot when IDE import lacks refresh_token")

        // 4. [P2] First-activation refresh token recovery from current DB (when no prior snapshot exists)
        let firstSwitchHome = fm.temporaryDirectory.appendingPathComponent("agy-first-switch-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: firstSwitchHome) }
        let firstDBPath = AntigravityAccountSwitcher.primaryDBPath(homeDirectory: firstSwitchHome.path)
        try! fm.createDirectory(at: URL(fileURLWithPath: firstDBPath).deletingLastPathComponent(), withIntermediateDirectories: true)
        var firstDB: OpaquePointer?
        check(sqlite3_open(firstDBPath, &firstDB) == SQLITE_OK, "AGY P2: open fresh state.vscdb for first-activation test")
        _ = sqlite3_exec(firstDB, "CREATE TABLE ItemTable (key TEXT UNIQUE ON CONFLICT REPLACE, value TEXT);", nil, nil, nil)
        let firstStatus = #"{"email":"a@example.com","apiKey":"ya29.initial_a"}"#
        let firstProto = AntigravityAccountSwitcher.ProtobufCodec.updateJetskiAgentManagerState(
            existingBase64: nil,
            accessToken: "ya29.initial_a",
            refreshToken: "1//existing_refresh_token_123456789",
            expirySeconds: 2_000_000_000
        )
        _ = sqlite3_exec(firstDB, "INSERT INTO ItemTable VALUES ('antigravityAuthStatus', '\(firstStatus)');", nil, nil, nil)
        _ = sqlite3_exec(firstDB, "INSERT INTO ItemTable VALUES ('jetskiStateSync.agentManagerInitState', '\(firstProto)');", nil, nil, nil)
        sqlite3_close(firstDB)

        let refreshlessA = firstSwitchHome.appendingPathComponent("refreshless_a.json")
        try! Data(#"{"email":"a@example.com","access_token":"ya29.new_access_a"}"#.utf8).write(to: refreshlessA)
        _ = try! AntigravityAccountSwitcher.switchAccount(authFileURL: refreshlessA, homeDirectory: firstSwitchHome.path)
        check(AntigravityAccountSwitcher.extractRefreshToken(homeDirectory: firstSwitchHome.path) == "1//existing_refresh_token_123456789",
              "AGY P2: first activation of refreshless active account preserves live DB refresh_token")
        let backfilledA = (try? JSONSerialization.jsonObject(with: Data(contentsOf: refreshlessA))) as? [String: Any]
        check(backfilledA?["refresh_token"] as? String == "1//existing_refresh_token_123456789",
              "AGY P2: first activation backfills recovered refresh_token into credential file")

        // Reject completely unrecoverable refreshless switch without clobbering active account
        let refreshlessUnrecoverable = firstSwitchHome.appendingPathComponent("unrecoverable_c.json")
        try! Data(#"{"email":"c@example.com","access_token":"ya29.no_refresh_c"}"#.utf8).write(to: refreshlessUnrecoverable)
        var rejectedUnrecoverable = false
        do {
            _ = try AntigravityAccountSwitcher.switchAccount(authFileURL: refreshlessUnrecoverable, homeDirectory: firstSwitchHome.path)
        } catch AntigravitySwitchError.missingRefreshToken {
            rejectedUnrecoverable = true
        } catch {}
        check(rejectedUnrecoverable, "AGY P2: rejects unrecoverable refreshless credential with missingRefreshToken")
        check(AntigravityAccountSwitcher.detectActiveAccount(homeDirectory: firstSwitchHome.path)?.email == "a@example.com",
              "AGY P2: rejecting unrecoverable refreshless switch leaves active DB account untouched")

        // 5. [P1] Cross-account fallback isolation (active store is a@example.com without refresh token; older standalone, CLI fallback & secondary DB are b@example.com)
        let crossHome = fm.temporaryDirectory.appendingPathComponent("agy-cross-account-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: crossHome) }
        let crossPrimaryPath = AntigravityAccountSwitcher.primaryDBPath(homeDirectory: crossHome.path)
        try! fm.createDirectory(at: URL(fileURLWithPath: crossPrimaryPath).deletingLastPathComponent(), withIntermediateDirectories: true)
        var crossDB: OpaquePointer?
        _ = sqlite3_open(crossPrimaryPath, &crossDB)
        _ = sqlite3_exec(crossDB, "CREATE TABLE ItemTable (key TEXT UNIQUE ON CONFLICT REPLACE, value TEXT);", nil, nil, nil)
        _ = sqlite3_exec(crossDB, #"INSERT INTO ItemTable VALUES ('antigravityAuthStatus', '{"email":"a@example.com","apiKey":"ya29.a_only"}');"#, nil, nil, nil)
        sqlite3_close(crossDB)

        let crossKeyringData = try! JSONSerialization.data(withJSONObject: [
            "id_token_email": "a@example.com",
            "token": ["access_token": "ya29.a_only", "refresh_token": ""]
        ])
        try! AntigravityAccountSwitcher.writeKeyringRawSecret(
            AntigravityAccountSwitcher.encodeKeyringSecret(crossKeyringData),
            homeDirectory: crossHome.path
        )
        let crossKeyringFile = AntigravityAccountSwitcher.testKeyringFilePath(homeDirectory: crossHome.path)
        try! fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 2_000)], ofItemAtPath: crossKeyringFile)

        let secondaryDBPath = "\(crossHome.path)/Library/Application Support/Antigravity IDE/User/globalStorage/state.vscdb"
        try! fm.createDirectory(at: URL(fileURLWithPath: secondaryDBPath).deletingLastPathComponent(), withIntermediateDirectories: true)
        var secDB: OpaquePointer?
        _ = sqlite3_open(secondaryDBPath, &secDB)
        _ = sqlite3_exec(secDB, "CREATE TABLE ItemTable (key TEXT UNIQUE ON CONFLICT REPLACE, value TEXT);", nil, nil, nil)
        let bProto = AntigravityAccountSwitcher.ProtobufCodec.updateJetskiAgentManagerState(
            existingBase64: nil,
            accessToken: "ya29.b_access",
            refreshToken: "1//account_b_secondary_db_refresh",
            expirySeconds: 2_000_000_000
        )
        _ = sqlite3_exec(secDB, #"INSERT INTO ItemTable VALUES ('antigravityAuthStatus', '{"email":"b@example.com","apiKey":"ya29.b_access"}');"#, nil, nil, nil)
        _ = sqlite3_exec(secDB, "INSERT INTO ItemTable VALUES ('jetskiStateSync.agentManagerInitState', '\(bProto)');", nil, nil, nil)
        sqlite3_close(secDB)

        let standaloneFile = crossHome.appendingPathComponent(".gemini/jetski-standalone-oauth-token")
        try! fm.createDirectory(at: standaloneFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try! JSONSerialization.data(withJSONObject: [
            "email": "b@example.com",
            "token": ["refresh_token": "1//account_b_standalone_refresh"]
        ]).write(to: standaloneFile)
        try! fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000)], ofItemAtPath: standaloneFile.path)

        check(AntigravityAccountSwitcher.extractRefreshToken(homeDirectory: crossHome.path) == nil,
              "AGY P1: extractRefreshToken rejects secondary DB and standalone refresh tokens belonging to a different account")
        let candidatePayload = AntigravityAccountSwitcher.discoverIDECandidatePayload(homeDirectory: crossHome.path)
        check(candidatePayload?.email == "a@example.com" && candidatePayload?.refreshToken == nil,
              "AGY P1: discoverIDECandidatePayload binds identity to active store and omits mismatched fallback refresh token")

        // When older standalone file matches active account a@example.com, fallback is accepted
        try! JSONSerialization.data(withJSONObject: [
            "email": "a@example.com",
            "token": ["refresh_token": "1//account_a_matching_standalone_refresh"]
        ]).write(to: standaloneFile)
        try! fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000)], ofItemAtPath: standaloneFile.path)
        check(AntigravityAccountSwitcher.extractRefreshToken(homeDirectory: crossHome.path) == "1//account_a_matching_standalone_refresh",
              "AGY P1: extractRefreshToken accepts standalone fallback when email matches active account")

        // 6. [P2] Malformed Protobuf lengths, varint overflow, and out-of-range field numbers
        let maxLenBytes = Data([0x0a] + Array(repeating: UInt8(0xff), count: 9) + [0x01])
        check(AntigravityAccountSwitcher.ProtobufCodec.removeFields(maxLenBytes, fieldNumbers: [6]) == nil,
              "AGY P2: removeFields rejects UInt64.max length-delimited field without integer trap")
        let overflowVarintBytes = Data(Array(repeating: UInt8(0xff), count: 9) + [0x7f])
        check(AntigravityAccountSwitcher.ProtobufCodec.readVarint(overflowVarintBytes, offset: 0) == nil,
              "AGY P2: readVarint rejects 10th byte > 0x01 overflow")
        let zeroFieldTag = Data([0x02, 0x01, 0x41]) // fieldNumber = 0, wireType = 2
        check(AntigravityAccountSwitcher.ProtobufCodec.removeFields(zeroFieldTag, fieldNumbers: [1]) == nil,
              "AGY P2: decodeTag rejects protobuf field number 0")

        // 7. [P2] restartAntigravityApp lifecycle: quit refusal, timeout while old process runs, and normal quit/reopen
        var relaunchCount = 0
        let refusedResult = await AntigravityAccountSwitcher.restartAntigravityApp(
            homeDirectory: tempHome.path,
            timeoutSeconds: 0.05,
            pollIntervalMilliseconds: 10,
            appExists: { $0 == "/Applications/Antigravity.app" },
            isTargetRunning: { true },
            requestTerminate: { false },
            relaunchApp: { _ in relaunchCount += 1; return true }
        )
        check(!refusedResult && relaunchCount == 0,
              "AGY P2 Restart: returns false and does not call openApplication when terminate() is refused")

        let timeoutStillRunningResult = await AntigravityAccountSwitcher.restartAntigravityApp(
            homeDirectory: tempHome.path,
            timeoutSeconds: 0.04,
            pollIntervalMilliseconds: 10,
            appExists: { $0 == "/Applications/Antigravity.app" },
            isTargetRunning: { true },
            requestTerminate: { true },
            relaunchApp: { _ in relaunchCount += 1; return true }
        )
        check(!timeoutStillRunningResult && relaunchCount == 0,
              "AGY P2 Restart: returns false and does not call openApplication when old process still runs after timeout")

        var simulatedRunning = true
        var relaunchedURL: URL?
        let normalRestartResult = await AntigravityAccountSwitcher.restartAntigravityApp(
            homeDirectory: tempHome.path,
            timeoutSeconds: 0.1,
            pollIntervalMilliseconds: 10,
            appExists: { $0 == "\(tempHome.path)/Applications/Antigravity.app" },
            isTargetRunning: { simulatedRunning },
            requestTerminate: {
                simulatedRunning = false
                return true
            },
            relaunchApp: { url in
                relaunchedURL = url
                relaunchCount += 1
                return true
            }
        )
        check(normalRestartResult && relaunchCount == 1 && relaunchedURL?.path == "\(tempHome.path)/Applications/Antigravity.app",
              "AGY P2 Restart: returns true and relaunches app only after old process terminates")

        // 8. Antigravity 2.0 (v2.29.0) KeyringTokenStorage (service="gemini", account="antigravity") & StoredToken switching
        let agy2Home = fm.temporaryDirectory.appendingPathComponent("agy2-keyring-storage-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: agy2Home) }

        // 8a. Verify go-keyring-base64: and go-keyring-encoded: codec and security mdat/cdat parser
        let samplePayload = Data(#"{"auth_method":"consumer","id_token_email":"chungduccc@gmail.com","token":{"access_token":"ya29.live","refresh_token":"1//live_refresh"}}"#.utf8)
        let encodedB64Secret = AntigravityAccountSwitcher.encodeKeyringSecret(samplePayload)
        check(encodedB64Secret.hasPrefix("go-keyring-base64:"),
              "AGY 2.0 Keyring: encodeKeyringSecret prefixes payload with go-keyring-base64:")
        check(AntigravityAccountSwitcher.decodeKeyringSecret(encodedB64Secret) == samplePayload,
              "AGY 2.0 Keyring: decodeKeyringSecret round-trips go-keyring-base64: payload")
        let hexEncodedSecret = "go-keyring-encoded:" + samplePayload.map { String(format: "%02x", $0) }.joined()
        check(AntigravityAccountSwitcher.decodeKeyringSecret(hexEncodedSecret) == samplePayload,
              "AGY 2.0 Keyring: decodeKeyringSecret decodes legacy go-keyring-encoded: hex payload")

        let mockSecurityOutput = """
        keychain: "/Users/apple/Library/Keychains/login.keychain-db"
        class: "genp"
        attributes:
            "acct"<blob>="antigravity"
            "cdat"<timedate>=0x32303236313130373037343032345A00  "20261107074024Z\\000"
            "mdat"<timedate>=0x32303236313130373130323532345A00  "20261107102524Z\\000"
            "svce"<blob>="gemini"
        """
        let parsedMdat = AntigravityAccountSwitcher.parseKeychainAttributesModificationDate(mockSecurityOutput)
        check(parsedMdat != nil && Int(parsedMdat!.timeIntervalSince1970) == 1_794_047_124,
              "AGY 2.0 Keyring: parseKeychainAttributesModificationDate parses UTC mdat timestamp from security output")

        let writerID = AntigravityAccountSwitcher.generateWriterID()
        check(writerID.count == 22 && !writerID.contains("=") && !writerID.contains("+") && !writerID.contains("/"),
              "AGY 2.0 Keyring: generateWriterID produces 22-char base64url string matching language_server")

        // 8b. app_storage.json alone (without any backing token in Keyring/standalone/state.vscdb) must NOT report an active account
        let appStoragePath = AntigravityAccountSwitcher.appStoragePath(homeDirectory: agy2Home.path)
        try! fm.createDirectory(at: URL(fileURLWithPath: appStoragePath).deletingLastPathComponent(), withIntermediateDirectories: true)
        let initialAppStorage: [String: Any] = [
            "agy.onboarding.lastLoginUsername": "chungduccc@gmail.com",
            "agy.onboarding.lastLoginIsGcpTos": "false",
            "lastCreatedProjectId": "keep-this-project-id"
        ]
        try! JSONSerialization.data(withJSONObject: initialAppStorage).write(to: URL(fileURLWithPath: appStoragePath))
        try! fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_794_038_000)], ofItemAtPath: appStoragePath)

        check(AntigravityAccountSwitcher.detectActiveAccount(homeDirectory: agy2Home.path) == nil,
              "AGY 2.0: app_storage.json without a backing token never reports a false-positive active account")

        // 8c. Stale state.vscdb vs newer Keyring StoredToken, and immunity to app_storage.json windowState mtime changes
        let staleDBPath = AntigravityAccountSwitcher.primaryDBPath(homeDirectory: agy2Home.path)
        try! fm.createDirectory(at: URL(fileURLWithPath: staleDBPath).deletingLastPathComponent(), withIntermediateDirectories: true)
        var staleDB: OpaquePointer?
        _ = sqlite3_open(staleDBPath, &staleDB)
        _ = sqlite3_exec(staleDB, "CREATE TABLE ItemTable (key TEXT UNIQUE ON CONFLICT REPLACE, value TEXT);", nil, nil, nil)
        _ = sqlite3_exec(staleDB, #"INSERT INTO ItemTable VALUES ('antigravityAuthStatus', '{"email":"chunganhhao@gmail.com","apiKey":"ya29.stale"}');"#, nil, nil, nil)
        sqlite3_close(staleDB)
        try! fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_770_117_163)], ofItemAtPath: staleDBPath)

        // Seed Keyring (service="gemini", account="antigravity") with newer StoredToken for chungduccc@gmail.com
        try! AntigravityAccountSwitcher.writeKeyringRawSecret(encodedB64Secret, homeDirectory: agy2Home.path)
        let keyringFile = AntigravityAccountSwitcher.testKeyringFilePath(homeDirectory: agy2Home.path)
        try! fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_794_047_124)], ofItemAtPath: keyringFile)

        let detectedAGY2 = AntigravityAccountSwitcher.detectActiveAccount(homeDirectory: agy2Home.path)
        check(detectedAGY2?.email == "chungduccc@gmail.com" && detectedAGY2?.hasAccessToken == true && detectedAGY2?.hasRefreshToken == true,
              "AGY 2.0: detectActiveAccount prefers newer Keyring StoredToken over stale legacy state.vscdb")
        check(AntigravityAccountSwitcher.activeStorageDisplayPath(homeDirectory: agy2Home.path) == "Keychain (gemini/antigravity)",
              "AGY 2.0: activeStorageDisplayPath reports Keychain (gemini/antigravity) when Keyring is the active store")

        // Simulate window move updating app_storage.json with a stale username and newer mtime: must NOT flip active account
        try! JSONSerialization.data(withJSONObject: [
            "agy.onboarding.lastLoginUsername": "stale-window-move@gmail.com",
            "windowState": ["x": 100, "y": 200]
        ]).write(to: URL(fileURLWithPath: appStoragePath))
        try! fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_900_000_000)], ofItemAtPath: appStoragePath)
        check(AntigravityAccountSwitcher.detectActiveAccount(homeDirectory: agy2Home.path)?.email == "chungduccc@gmail.com",
              "AGY 2.0: windowState mtime updates on app_storage.json never override authenticated Keyring active account")

        // Verify non-auth SQLite/WAL writes on legacy state.vscdb NEVER override authoritative Antigravity 2.0 Keyring account
        var nonAuthDB: OpaquePointer?
        _ = sqlite3_open(staleDBPath, &nonAuthDB)
        _ = sqlite3_exec(nonAuthDB, "INSERT INTO ItemTable VALUES ('window.layout', 'changed');", nil, nil, nil)
        sqlite3_close(nonAuthDB)
        let walPath = staleDBPath + "-wal"
        try! Data("wal-update".utf8).write(to: URL(fileURLWithPath: walPath))
        try! fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_950_000_000)], ofItemAtPath: staleDBPath)
        try! fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_950_000_000)], ofItemAtPath: walPath)
        check(AntigravityAccountSwitcher.detectActiveAccount(homeDirectory: agy2Home.path)?.email == "chungduccc@gmail.com",
              "AGY 2.0 P2: non-auth SQLite/WAL writes on legacy state.vscdb never override authoritative Keyring active account")
        try! fm.removeItem(atPath: walPath)
        try! fm.removeItem(atPath: staleDBPath)

        // Restore app_storage.json and standalone token file for pure Antigravity 2.0 switching test
        try! JSONSerialization.data(withJSONObject: initialAppStorage).write(to: URL(fileURLWithPath: appStoragePath))
        let agy2StandalonePath = AntigravityAccountSwitcher.standaloneTokenPath(homeDirectory: agy2Home.path)
        try! fm.createDirectory(at: URL(fileURLWithPath: agy2StandalonePath).deletingLastPathComponent(), withIntermediateDirectories: true)
        try! samplePayload.write(to: URL(fileURLWithPath: agy2StandalonePath))

        let switchedAGY2Auth = agy2Home.appendingPathComponent("next_account.json")
        try! JSONSerialization.data(withJSONObject: [
            "access_token": "ya29.next_token",
            "refresh_token": "1//next_refresh_token",
            "email": "chunganhduc123@gmail.com",
            "project_id": "proj-123"
        ]).write(to: switchedAGY2Auth)

        let switchedAGY2 = try! AntigravityAccountSwitcher.switchAccount(
            authFileURL: switchedAGY2Auth,
            homeDirectory: agy2Home.path
        )
        check(switchedAGY2.email == "chunganhduc123@gmail.com",
              "AGY 2.0: switchAccount succeeds when only Keyring / app_storage.json exist without legacy state.vscdb")
        check(AntigravityAccountSwitcher.detectActiveAccount(homeDirectory: agy2Home.path)?.email == "chunganhduc123@gmail.com",
              "AGY 2.0: detectActiveAccount returns newly switched account from Keyring StoredToken")

        // Verify Keyring was updated with go-keyring-base64: StoredToken and 22-char base64url writer_id
        let rawKeyringAfter = AntigravityAccountSwitcher.readKeyringRawEntry(homeDirectory: agy2Home.path)
        let decodedKeyringAfter = rawKeyringAfter.flatMap { AntigravityAccountSwitcher.decodeKeyringSecret($0.secret) }
        let keyringJSONAfter = decodedKeyringAfter.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let keyringTokenAfter = keyringJSONAfter?["token"] as? [String: Any]
        let keyringWriterID = keyringJSONAfter?["writer_id"] as? String ?? ""
        check(rawKeyringAfter?.secret.hasPrefix("go-keyring-base64:") == true
                && keyringJSONAfter?["id_token_email"] as? String == "chunganhduc123@gmail.com"
                && keyringJSONAfter?["auth_method"] as? String == "consumer"
                && keyringJSONAfter?["project_id"] as? String == "proj-123"
                && keyringTokenAfter?["access_token"] as? String == "ya29.next_token"
                && keyringTokenAfter?["refresh_token"] as? String == "1//next_refresh_token"
                && keyringWriterID.count == 22,
              "AGY 2.0: switchAccount writes compact go-keyring-base64: StoredToken with 22-char writer_id to Keyring")

        let updatedAppStorage = (try? JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: appStoragePath)))) as? [String: Any]
        check(updatedAppStorage?["agy.onboarding.lastLoginUsername"] as? String == "chunganhduc123@gmail.com"
                && updatedAppStorage?["lastCreatedProjectId"] as? String == "keep-this-project-id",
              "AGY 2.0: switchAccount updates agy.onboarding.lastLoginUsername and preserves existing keys in app_storage.json")

        let updatedStandalone = (try? JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: agy2StandalonePath)))) as? [String: Any]
        check(updatedStandalone?["id_token_email"] as? String == "chunganhduc123@gmail.com"
                && updatedStandalone?["project_id"] as? String == "proj-123",
              "AGY 2.0: switchAccount writes StoredToken schema (id_token_email & project_id) to jetski-standalone-oauth-token")

        // 8d. Switching back to chungduccc@gmail.com with a refreshless credential recovers refresh_token from pre-switch Keyring snapshot
        let refreshlessPrevAuth = agy2Home.appendingPathComponent("refreshless_prev.json")
        try! JSONSerialization.data(withJSONObject: [
            "access_token": "ya29.prev_new_access",
            "email": "chungduccc@gmail.com"
        ]).write(to: refreshlessPrevAuth)
        _ = try! AntigravityAccountSwitcher.switchAccount(
            authFileURL: refreshlessPrevAuth,
            homeDirectory: agy2Home.path
        )
        check(AntigravityAccountSwitcher.extractRefreshToken(homeDirectory: agy2Home.path) == "1//live_refresh",
              "AGY 2.0: switching back to previous Keyring account with refreshless file recovers refresh_token from snapshot")

        // 8e. restartAntigravityApp re-syncs app_storage.json after old Electron process exits (if Electron clobbered it on quit)
        var agy2Running = true
        let restartResynced = await AntigravityAccountSwitcher.restartAntigravityApp(
            homeDirectory: agy2Home.path,
            timeoutSeconds: 0.1,
            pollIntervalMilliseconds: 10,
            appExists: { $0 == "/Applications/Antigravity.app" },
            isTargetRunning: { agy2Running },
            requestTerminate: {
                // Simulate Electron writing stale username to app_storage.json on quit
                try? JSONSerialization.data(withJSONObject: [
                    "agy.onboarding.lastLoginUsername": "clobbered-on-quit@gmail.com",
                    "lastCreatedProjectId": "keep-this-project-id"
                ]).write(to: URL(fileURLWithPath: appStoragePath))
                agy2Running = false
                return true
            },
            relaunchApp: { _ in true }
        )
        let resyncedAppStorage = (try? JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: appStoragePath)))) as? [String: Any]
        check(restartResynced && resyncedAppStorage?["agy.onboarding.lastLoginUsername"] as? String == "chungduccc@gmail.com",
              "AGY 2.0: restartAntigravityApp re-syncs app_storage.json from authoritative Keyring active account after process exit")

        // 8f. [P1] Failed Keyring write (e.g. oversized token exceeding 3800-byte go-keyring limit) must fail closed
        // and leave Keyring, standalone, state.vscdb, and app_storage.json untouched on the previous account.
        let r5NegativeHome = fm.temporaryDirectory.appendingPathComponent("agy2-r5-negative-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: r5NegativeHome) }
        let r5Standalone = AntigravityAccountSwitcher.standaloneTokenPath(homeDirectory: r5NegativeHome.path)
        let r5AppStorage = AntigravityAccountSwitcher.appStoragePath(homeDirectory: r5NegativeHome.path)
        let r5DBPath = AntigravityAccountSwitcher.primaryDBPath(homeDirectory: r5NegativeHome.path)
        try! fm.createDirectory(at: URL(fileURLWithPath: r5Standalone).deletingLastPathComponent(), withIntermediateDirectories: true)
        try! fm.createDirectory(at: URL(fileURLWithPath: r5AppStorage).deletingLastPathComponent(), withIntermediateDirectories: true)
        try! fm.createDirectory(at: URL(fileURLWithPath: r5DBPath).deletingLastPathComponent(), withIntermediateDirectories: true)

        let storedA = try! JSONSerialization.data(withJSONObject: [
            "id_token_email": "a@example.com",
            "token": ["access_token": "access-a", "refresh_token": "1//refresh-a"]
        ])
        try! AntigravityAccountSwitcher.writeKeyringRawSecret(
            AntigravityAccountSwitcher.encodeKeyringSecret(storedA),
            homeDirectory: r5NegativeHome.path
        )
        try! storedA.write(to: URL(fileURLWithPath: r5Standalone))
        try! JSONSerialization.data(withJSONObject: ["agy.onboarding.lastLoginUsername": "a@example.com"])
            .write(to: URL(fileURLWithPath: r5AppStorage))
        var r5DB: OpaquePointer?
        _ = sqlite3_open(r5DBPath, &r5DB)
        _ = sqlite3_exec(r5DB, "CREATE TABLE ItemTable (key TEXT UNIQUE ON CONFLICT REPLACE, value TEXT);", nil, nil, nil)
        _ = sqlite3_exec(r5DB, #"INSERT INTO ItemTable VALUES ('antigravityAuthStatus', '{"email":"a@example.com","apiKey":"access-a"}');"#, nil, nil, nil)
        sqlite3_close(r5DB)

        let oversizedAuthFile = r5NegativeHome.appendingPathComponent("oversized_b.json")
        try! JSONSerialization.data(withJSONObject: [
            "email": "b@example.com",
            "access_token": String(repeating: "x", count: 3000),
            "refresh_token": "1//refresh-b"
        ]).write(to: oversizedAuthFile)

        var didFailOversizedKeyring = false
        do {
            _ = try AntigravityAccountSwitcher.switchAccount(authFileURL: oversizedAuthFile, homeDirectory: r5NegativeHome.path)
        } catch AntigravitySwitchError.databaseWriteFailed {
            didFailOversizedKeyring = true
        } catch {}
        check(didFailOversizedKeyring,
              "AGY 2.0 R5 P1: switchAccount throws databaseWriteFailed when Keyring StoredToken fails preflight/write")
        check(AntigravityAccountSwitcher.detectActiveAccount(homeDirectory: r5NegativeHome.path)?.email == "a@example.com",
              "AGY 2.0 R5 P1: failed Keyring switch leaves active account and fallback stores untouched on a@example.com")
        let standaloneAfterFailedSwitch = (try? JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: r5Standalone)))) as? [String: Any]
        check(standaloneAfterFailedSwitch?["id_token_email"] as? String == "a@example.com",
              "AGY 2.0 R5 P1: failed Keyring switch does not overwrite standalone fallback file")

        // 8g. [P1] Unidentified StoredToken (missing email in Keyring & standalone) must NEVER inherit app_storage.json username
        try! fm.removeItem(atPath: r5DBPath)
        let unidentifiedToken = try! JSONSerialization.data(withJSONObject: [
            "token": ["access_token": "access-b", "refresh_token": "1//refresh-b"]
        ])
        try! AntigravityAccountSwitcher.writeKeyringRawSecret(
            AntigravityAccountSwitcher.encodeKeyringSecret(unidentifiedToken),
            homeDirectory: r5NegativeHome.path
        )
        try! unidentifiedToken.write(to: URL(fileURLWithPath: r5Standalone))
        try! JSONSerialization.data(withJSONObject: ["agy.onboarding.lastLoginUsername": "a@example.com"])
            .write(to: URL(fileURLWithPath: r5AppStorage))

        check(AntigravityAccountSwitcher.detectActiveAccount(homeDirectory: r5NegativeHome.path) == nil,
              "AGY 2.0 R5 P1: detectActiveAccount returns nil when StoredToken lacks credential-bound email")
        check(AntigravityAccountSwitcher.discoverIDECandidatePayload(homeDirectory: r5NegativeHome.path) == nil,
              "AGY 2.0 R5 P1: discoverIDECandidatePayload rejects unidentified StoredToken instead of labeling with onboarding hint")
        check(AntigravityAccountSwitcher.extractRefreshToken(homeDirectory: r5NegativeHome.path) == nil
                && AntigravityAccountSwitcher.extractRefreshToken(forEmail: "a@example.com", homeDirectory: r5NegativeHome.path) == nil,
              "AGY 2.0 R5 P1: extractRefreshToken rejects unidentified StoredToken even when app_storage.json has a@example.com")

        // 8h. [P2] Unified resolution across detectActiveAccount, discoverIDECandidatePayload, and extractRefreshToken
        // when standalone is newer than Keyring and an existing-but-authless state.vscdb is present.
        var authlessDB: OpaquePointer?
        _ = sqlite3_open(r5DBPath, &authlessDB)
        _ = sqlite3_exec(authlessDB, "CREATE TABLE ItemTable (key TEXT UNIQUE ON CONFLICT REPLACE, value TEXT);", nil, nil, nil)
        _ = sqlite3_exec(authlessDB, "INSERT INTO ItemTable VALUES ('window.layout', 'only-layout');", nil, nil, nil)
        sqlite3_close(authlessDB)

        try! AntigravityAccountSwitcher.writeKeyringRawSecret(
            AntigravityAccountSwitcher.encodeKeyringSecret(storedA),
            homeDirectory: r5NegativeHome.path
        )
        let r5KeyringFile = AntigravityAccountSwitcher.testKeyringFilePath(homeDirectory: r5NegativeHome.path)
        try! fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000)], ofItemAtPath: r5KeyringFile)

        let storedB = try! JSONSerialization.data(withJSONObject: [
            "id_token_email": "b@example.com",
            "token": ["access_token": "access-b", "refresh_token": "1//refresh-b"]
        ])
        try! storedB.write(to: URL(fileURLWithPath: r5Standalone))
        try! fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 2_000)], ofItemAtPath: r5Standalone)

        let unifiedDetected = AntigravityAccountSwitcher.detectActiveAccount(homeDirectory: r5NegativeHome.path)
        let unifiedImported = AntigravityAccountSwitcher.discoverIDECandidatePayload(homeDirectory: r5NegativeHome.path)
        let unifiedRefresh = AntigravityAccountSwitcher.extractRefreshToken(homeDirectory: r5NegativeHome.path)
        check(unifiedDetected?.email == "b@example.com"
                && unifiedImported?.email == "b@example.com"
                && unifiedImported?.accessToken == "access-b"
                && unifiedImported?.refreshToken == "1//refresh-b"
                && unifiedRefresh == "1//refresh-b",
              "AGY 2.0 R5 P2: detectActiveAccount, discoverIDECandidatePayload, and extractRefreshToken all agree on newer standalone over older Keyring and authless DB")

        // 8i. [P2] AntigravityEnvironmentSummary.empty is zero-I/O and inspectEnvironmentAsync resolves off main actor
        check(AntigravityEnvironmentSummary.empty.activeAccountEmail == nil
                && AntigravityEnvironmentSummary.empty.activeStoragePath == "Keychain (gemini/antigravity)",
              "AGY 2.0 R5 P2: AntigravityEnvironmentSummary.empty provides zero-I/O initial state")
        let asyncSummary = await AntigravityAccountSwitcher.inspectEnvironmentAsync(homeDirectory: r5NegativeHome.path)
        check(asyncSummary.activeAccountEmail == "b@example.com"
                && asyncSummary.activeStoragePath == "~/.gemini/jetski-standalone-oauth-token",
              "AGY 2.0 R5 P2: inspectEnvironmentAsync resolves active account and storage path off main actor")

        // 8j. Atomic multi-store rollback: if SQLite write fails, Keyring and standalone remain on Account A
        try! Data("corrupted-sqlite-file".utf8).write(to: URL(fileURLWithPath: r5DBPath))
        try! AntigravityAccountSwitcher.writeKeyringRawSecret(
            AntigravityAccountSwitcher.encodeKeyringSecret(storedA),
            homeDirectory: r5NegativeHome.path
        )
        try! storedA.write(to: URL(fileURLWithPath: r5Standalone))
        let normalAuthBURL = r5NegativeHome.appendingPathComponent("normal-b.json")
        try! JSONSerialization.data(withJSONObject: [
            "email": "b@example.com",
            "access_token": "normal-access-b",
            "refresh_token": "1//normal-refresh-b",
            "expiry_date": 4_102_444_800_000
        ]).write(to: normalAuthBURL)
        var corruptDBThrew = false
        do {
            _ = try AntigravityAccountSwitcher.switchAccount(
                authFileURL: normalAuthBURL,
                homeDirectory: r5NegativeHome.path
            )
        } catch {
            corruptDBThrew = true
        }
        check(corruptDBThrew,
              "AGY 2.0 R6 atomic write: switchAccount throws when SQLite store write fails")
        check(AntigravityAccountSwitcher.detectActiveAccount(homeDirectory: r5NegativeHome.path)?.email == "a@example.com",
              "AGY 2.0 R6 atomic write: Keyring and standalone remain on a@example.com when SQLite write fails")

        // 8k. [P2] Retain refresh-only Keyring and standalone credentials in resolveActiveStorageCandidates
        // even when a conflicting legacy SQLite DB has an authenticated account.
        try? fm.removeItem(atPath: r5DBPath)
        var conflictingDB: OpaquePointer?
        _ = sqlite3_open(r5DBPath, &conflictingDB)
        _ = sqlite3_exec(conflictingDB, "CREATE TABLE ItemTable (key TEXT UNIQUE ON CONFLICT REPLACE, value TEXT);", nil, nil, nil)
        _ = sqlite3_exec(conflictingDB, "INSERT INTO ItemTable VALUES ('antigravityAuthStatus', '{\"email\":\"legacy@example.com\",\"name\":\"Legacy\",\"apiKey\":\"legacy-access\"}');", nil, nil, nil)
        sqlite3_close(conflictingDB)
        try? fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 600)], ofItemAtPath: r5DBPath)

        try? fm.removeItem(atPath: r5Standalone)
        let refreshOnlyKeyringA = try! JSONSerialization.data(withJSONObject: [
            "id_token_email": "a@example.com",
            "token": ["access_token": "", "refresh_token": "1//refresh-a-only"]
        ])
        try! AntigravityAccountSwitcher.writeKeyringRawSecret(
            AntigravityAccountSwitcher.encodeKeyringSecret(refreshOnlyKeyringA),
            homeDirectory: r5NegativeHome.path
        )
        let detectedRefreshOnlyKeyring = AntigravityAccountSwitcher.detectActiveAccount(homeDirectory: r5NegativeHome.path)
        check(detectedRefreshOnlyKeyring?.email == "a@example.com"
                && detectedRefreshOnlyKeyring?.hasAccessToken == false
                && detectedRefreshOnlyKeyring?.hasRefreshToken == true
                && AntigravityAccountSwitcher.extractRefreshToken(homeDirectory: r5NegativeHome.path) == "1//refresh-a-only"
                && AntigravityAccountSwitcher.extractRefreshToken(forEmail: "a@example.com", homeDirectory: r5NegativeHome.path) == "1//refresh-a-only"
                && AntigravityAccountSwitcher.discoverIDECandidatePayload(homeDirectory: r5NegativeHome.path) == nil,
              "AGY 2.0 R6 P2: refresh-only Keyring is retained in resolveActiveStorageCandidates over conflicting legacy DB and returns default + explicit refresh token")

        try? fm.removeItem(atPath: r5KeyringFile)
        let refreshOnlyStandaloneB = try! JSONSerialization.data(withJSONObject: [
            "id_token_email": "b@example.com",
            "token": ["access_token": "", "refresh_token": "1//refresh-b-only"]
        ])
        try! refreshOnlyStandaloneB.write(to: URL(fileURLWithPath: r5Standalone))
        let detectedRefreshOnlyStandalone = AntigravityAccountSwitcher.detectActiveAccount(homeDirectory: r5NegativeHome.path)
        check(detectedRefreshOnlyStandalone?.email == "b@example.com"
                && detectedRefreshOnlyStandalone?.hasAccessToken == false
                && detectedRefreshOnlyStandalone?.hasRefreshToken == true
                && AntigravityAccountSwitcher.extractRefreshToken(homeDirectory: r5NegativeHome.path) == "1//refresh-b-only"
                && AntigravityAccountSwitcher.extractRefreshToken(forEmail: "b@example.com", homeDirectory: r5NegativeHome.path) == "1//refresh-b-only"
                && AntigravityAccountSwitcher.discoverIDECandidatePayload(homeDirectory: r5NegativeHome.path) == nil,
              "AGY 2.0 R6 P2: refresh-only standalone is retained in resolveActiveStorageCandidates over conflicting legacy DB and returns default + explicit refresh token")

        // 8l. [R7] Antigravity 2.0 credential-user-scope (u<sha256(sub)[:16]>) and post-termination reapplyBeforeRelaunch
        let scopeHome = fm.temporaryDirectory.appendingPathComponent("agy2-user-scope-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: scopeHome) }

        let jwtHeader = Data(#"{"alg":"RS256","typ":"JWT"}"#.utf8).base64EncodedString()
        let jwtPayload = Data(#"{"sub":"102124208064353618681","email":"haindl8799@gmail.com"}"#.utf8)
            .base64EncodedString()
            .replacingOccurrences(of: "=", with: "")
        let sampleIDToken = "\(jwtHeader).\(jwtPayload).sig"
        check(AntigravityAccountSwitcher.computeUserScope(fromIDToken: sampleIDToken) == "uc292414f69fafb89",
              "AGY 2.0 R7: computeUserScope computes u<sha256(sub)[:16]> matching language_server authstore.scopeForUserID")

        let scopePath = AntigravityAccountSwitcher.credentialUserScopePath(homeDirectory: scopeHome.path)
        let scopeAppStorage = AntigravityAccountSwitcher.appStoragePath(homeDirectory: scopeHome.path)
        try! fm.createDirectory(at: URL(fileURLWithPath: scopePath).deletingLastPathComponent(), withIntermediateDirectories: true)
        try! JSONSerialization.data(withJSONObject: ["agy.onboarding.lastLoginUsername": "chuydehotboy@gmail.com"])
            .write(to: URL(fileURLWithPath: scopeAppStorage))

        let haindlAuthFile = scopeHome.appendingPathComponent("haindl8799.json")
        try! JSONSerialization.data(withJSONObject: [
            "email": "haindl8799@gmail.com",
            "access_token": "ya29.haindl_access",
            "refresh_token": "1//haindl_refresh",
            "id_token": sampleIDToken,
            "project_id": "proj-haindl",
            "expiry_date": 1_893_456_000_000
        ]).write(to: haindlAuthFile)

        _ = try! AntigravityAccountSwitcher.switchAccount(authFileURL: haindlAuthFile, homeDirectory: scopeHome.path)
        let writtenScope = (try? String(contentsOfFile: scopePath, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        check(writtenScope == "uc292414f69fafb89",
              "AGY 2.0 R7: switchAccount writes u<sha256(sub)[:16]> to credential-user-scope when id_token is present")
        let importedWithMetadata = AntigravityAccountSwitcher.discoverIDECandidatePayload(homeDirectory: scopeHome.path)
        check(importedWithMetadata?.idToken == sampleIDToken
                && importedWithMetadata?.projectId == "proj-haindl"
                && importedWithMetadata?.expiryDate.map { Int64($0.timeIntervalSince1970) } == 1_893_456_000,
              "AGY 2.0: compact Keychain StoredToken and IDE discovery preserve id_token, project_id, and real expiry")
        let giantIDToken = "\(jwtHeader).\(jwtPayload)." + String(repeating: "z", count: 4000)
        let oversizedCompactAuthFile = scopeHome.appendingPathComponent("oversized_compact_id_token.json")
        try! JSONSerialization.data(withJSONObject: [
            "email": "oversized@gmail.com",
            "access_token": "ya29.over_access",
            "refresh_token": "1//over_refresh",
            "id_token": giantIDToken
        ]).write(to: oversizedCompactAuthFile)
        _ = try! AntigravityAccountSwitcher.switchAccount(authFileURL: oversizedCompactAuthFile, homeDirectory: scopeHome.path)
        let oversizedImported = AntigravityAccountSwitcher.discoverIDECandidatePayload(homeDirectory: scopeHome.path)
        check(oversizedImported?.email == "oversized@gmail.com" && oversizedImported?.idToken == nil,
              "AGY 2.0: oversized id_token gracefully omitted from compact Keychain StoredToken under 3800B limit")
        check(AntigravityAccountSwitcher.hasExternalHubProcess(inProcessListOutput: """
              123 /Applications/Antigravity.app/Contents/Resources/bin/language_server --app_data_dir antigravity
              456 /Users/apple/.gemini/bin/agy --hub --app_data_dir antigravity
              """)
                && !AntigravityAccountSwitcher.hasExternalHubProcess(inProcessListOutput: """
                   123 /Applications/Antigravity.app/Contents/Resources/bin/language_server --app_data_dir antigravity
                   """),
              "AGY Switcher: detects external agy --hub daemon while ignoring Antigravity.app")
        // Re-apply haindl8799 cleanly for restart test below
        _ = try! AntigravityAccountSwitcher.switchAccount(authFileURL: haindlAuthFile, homeDirectory: scopeHome.path)

        // Simulate running Electron + language_server clobbering Keyring, credential-user-scope, and app_storage.json on quit,
        // and verify restartAntigravityApp's reapplyBeforeRelaunch hook restores all stores after termination and before relaunch.
        var scopeAppRunning = true
        let restartWithReapply = await AntigravityAccountSwitcher.restartAntigravityApp(
            homeDirectory: scopeHome.path,
            timeoutSeconds: 0.1,
            pollIntervalMilliseconds: 10,
            appExists: { $0 == "/Applications/Antigravity.app" },
            isTargetRunning: { scopeAppRunning },
            requestTerminate: {
                // Simulate old process flushing stale account on exit
                let clobberedToken = try! JSONSerialization.data(withJSONObject: [
                    "id_token_email": "chuydehotboy@gmail.com",
                    "token": ["access_token": "ya29.stale_chuyde", "refresh_token": "1//stale_chuyde"]
                ])
                try? AntigravityAccountSwitcher.writeKeyringRawSecret(
                    AntigravityAccountSwitcher.encodeKeyringSecret(clobberedToken),
                    homeDirectory: scopeHome.path
                )
                try? Data("ustale00000000000".utf8).write(to: URL(fileURLWithPath: scopePath))
                try? JSONSerialization.data(withJSONObject: ["agy.onboarding.lastLoginUsername": "chuydehotboy@gmail.com"])
                    .write(to: URL(fileURLWithPath: scopeAppStorage))
                scopeAppRunning = false
                return true
            },
            relaunchApp: { _ in true },
            reapplyBeforeRelaunch: {
                _ = try AntigravityAccountSwitcher.switchAccount(authFileURL: haindlAuthFile, homeDirectory: scopeHome.path)
            }
        )
        let scopeAfterRestart = (try? String(contentsOfFile: scopePath, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        let storageAfterRestart = (try? JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: scopeAppStorage)))) as? [String: Any]
        check(restartWithReapply
                && AntigravityAccountSwitcher.detectActiveAccount(homeDirectory: scopeHome.path)?.email == "haindl8799@gmail.com"
                && scopeAfterRestart == "uc292414f69fafb89"
                && storageAfterRestart?["agy.onboarding.lastLoginUsername"] as? String == "haindl8799@gmail.com",
              "AGY 2.0 R7: restartAntigravityApp reapplyBeforeRelaunch restores Keyring, credential-user-scope, and app_storage.json after quit-time clobber")

        // Switching to an account without id_token clears stale credential-user-scope so language_server derives scope cleanly
        let noIDTokenAuth = scopeHome.appendingPathComponent("no_id_token.json")
        try! JSONSerialization.data(withJSONObject: [
            "email": "noidtoken@gmail.com",
            "access_token": "ya29.noid_access",
            "refresh_token": "1//noid_refresh"
        ]).write(to: noIDTokenAuth)
        _ = try! AntigravityAccountSwitcher.switchAccount(authFileURL: noIDTokenAuth, homeDirectory: scopeHome.path)
        check(!fm.fileExists(atPath: scopePath),
              "AGY 2.0 R7: switchAccount removes stale credential-user-scope when target account lacks id_token")

        // [R8 Finding 4] restartAntigravityApp aborts before reapply/relaunch if language_server fails to exit
        var lsReapplyCalled = false
        var lsRelaunchCalled = false
        let restartBlockedByLS = await AntigravityAccountSwitcher.restartAntigravityApp(
            homeDirectory: scopeHome.path,
            timeoutSeconds: 0.05,
            pollIntervalMilliseconds: 10,
            appExists: { $0 == "/Applications/Antigravity.app" },
            isTargetRunning: { false },
            requestTerminate: { true },
            isLanguageServerRunning: { true },
            terminateLanguageServer: { },
            relaunchApp: { _ in
                lsRelaunchCalled = true
                return true
            },
            reapplyBeforeRelaunch: {
                lsReapplyCalled = true
            }
        )
        check(!restartBlockedByLS && !lsReapplyCalled && !lsRelaunchCalled,
              "AGY 2.0 R8 Finding 4: restartAntigravityApp fails closed without reapply or relaunch when language_server refuses to exit")

        // [R8 Finding 5] selectRestartTarget prefers newer lastActivated account over stale pre-await fallback entry
        let candidateA = AntigravityAccountSwitcher.RestartTargetCandidate(
            activeKey: haindlAuthFile.path.lowercased(),
            authFileURL: haindlAuthFile,
            email: "haindl8799@gmail.com",
            displayName: "Haindl"
        )
        let candidateB = AntigravityAccountSwitcher.RestartTargetCandidate(
            activeKey: noIDTokenAuth.path.lowercased(),
            authFileURL: noIDTokenAuth,
            email: "noidtoken@gmail.com",
            displayName: "NoID"
        )
        let selectedDuringMidShutdownSwitch = AntigravityAccountSwitcher.selectRestartTarget(
            lastActivated: candidateB,
            currentActiveKey: noIDTokenAuth.path.lowercased(),
            fallback: candidateA
        )
        check(selectedDuringMidShutdownSwitch == candidateB,
              "AGY 2.0 R8 Finding 5: selectRestartTarget keeps newer mid-shutdown account B instead of reverting to stale pre-await fallback A")

        // [R8 Re-review P2 #3] reapplyAuthoritativeRestartTarget retries and writes newer account B if generation advances during detached write of A
        final class ReapplyRaceHarness: @unchecked Sendable {
            var generation: UInt64 = 1
            var activeCandidate: AntigravityAccountSwitcher.RestartTargetCandidate
            var appliedEmails: [String] = []
            var committedEmail: String?
            let replacementCandidate: AntigravityAccountSwitcher.RestartTargetCandidate

            init(
                initial: AntigravityAccountSwitcher.RestartTargetCandidate,
                replacement: AntigravityAccountSwitcher.RestartTargetCandidate
            ) {
                self.activeCandidate = initial
                self.replacementCandidate = replacement
            }
        }
        let raceHarness = ReapplyRaceHarness(initial: candidateA, replacement: candidateB)
        try! await AntigravityAccountSwitcher.reapplyAuthoritativeRestartTarget(
            resolveCurrentTarget: {
                (raceHarness.generation, raceHarness.activeCandidate)
            },
            currentGeneration: {
                raceHarness.generation
            },
            applyTarget: { candidate in
                let email = candidate.email ?? ""
                raceHarness.appliedEmails.append(email)
                if raceHarness.generation == 1 {
                    // Simulate another UI surface activating account B while account A's detached write is in flight
                    raceHarness.generation = 2
                    raceHarness.activeCandidate = raceHarness.replacementCandidate
                }
                return AntigravitySwitchedIdentity(
                    email: email,
                    name: candidate.displayName ?? email,
                    sourceFilePath: candidate.authFileURL.path
                )
            },
            commitAppliedTarget: { _, _, switched in
                raceHarness.committedEmail = switched.email
            }
        )
        check(raceHarness.appliedEmails == ["haindl8799@gmail.com", "noidtoken@gmail.com"]
                && raceHarness.committedEmail == "noidtoken@gmail.com",
              "AGY 2.0 R8 Re-review P2 #3: reapplyAuthoritativeRestartTarget detects mid-write generation change and re-applies latest account B before relaunch")

        // 8m. Codex Desktop `.codex-global-state.json` `electron-account-renderer-state-v1` project preservation across switches
        let codexNewPayload = try! JSONSerialization.data(withJSONObject: [
            "email": "thuynmarket@gmail.com",
            "https://api.openai.com/auth": [
                "chatgpt_user_id": "user-M3iQyBihTZHr2fsTMkxbdIIh",
                "chatgpt_account_id": "167ebc04-0aaa-4cce-bfdf-db8e7f53bb34"
            ]
        ]).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let codexNewIDToken = "\(jwtHeader).\(codexNewPayload).sig"
        let codexNewAuthJSON: [String: Any] = [
            "tokens": [
                "id_token": codexNewIDToken,
                "access_token": codexNewIDToken,
                "account_id": "167ebc04-0aaa-4cce-bfdf-db8e7f53bb34"
            ]
        ]
        let expectedNewOwner = "e5e65172e49b105ece5eb716096c7ebd5850162284878f507f991ee55623aefd"
        let expectedOldOwner = "6faffb3f2b256e735438283a3e5367793c287e4d7b0eee82d0b1cec2050b4098"
        let expectedThirdOwner = "feab04e26773b0b80be5aa0faa24f55e4a8fc214324f7e359fe47ee137c58fd8"

        check(CodexAccountIdentity.rendererOwnerHash(fromAuthJSON: codexNewAuthJSON) == expectedNewOwner,
              "Codex Desktop R8: rendererOwnerHash preserves mixed-case userId and matches sha256(JSON.stringify([userId, accountId]))")

        let codexStateDir = scopeHome.appendingPathComponent("codex-global-state-r8", isDirectory: true)
        try! fm.createDirectory(at: codexStateDir, withIntermediateDirectories: true)
        let codexGlobalStateFile = codexStateDir.appendingPathComponent(".codex-global-state.json")

        let simulatedGlobalState: [String: Any] = [
            "electron-persisted-atom-state": ["theme": "dark-old"],
            "active-workspace-roots": ["/Users/apple/Downloads/Repo Github/AIUsage"],
            "electron-account-renderer-state-v1": [
                "owner": expectedOldOwner,
                "inactive": [
                    expectedNewOwner: [
                        "atoms": ["flat-project-sidebar-preferences-v1": ["mode": "project"], "pref": "new-owner"],
                        "globals": [
                            "active-workspace-roots": ["/tmp/keep-new-root"],
                            "electron-workspace-root-labels": ["/tmp/keep-new-root": "NewRootLabel"]
                        ]
                    ]
                ]
            ],
            "local-projects": [
                "794e1659-fa82-4bbb-b1b0-64bcef1b9aae": [
                    "id": "794e1659-fa82-4bbb-b1b0-64bcef1b9aae",
                    "name": "AIUsage",
                    "rootPaths": ["/Users/apple/Downloads/Repo Github/AIUsage"],
                    "createdAt": 1_793_888_118_060,
                    "updatedAt": 1_793_888_118_060,
                    "chatGptBacking": ["accountId": "b73b560c-13eb-49f1-8bd7-666b0009a0cf", "userId": "user-betSUdib31A928IHX7RMfp9C", "projectId": "g-p-123"]
                ]
            ],
            "project-order": ["794e1659-fa82-4bbb-b1b0-64bcef1b9aae"],
            "thread-project-assignments": [
                "01a087c3-1de4-72d0-af42-0fba9478f1f7": [
                    "projectKind": "local",
                    "projectId": "794e1659-fa82-4bbb-b1b0-64bcef1b9aae"
                ]
            ]
        ]
        try! JSONSerialization.data(withJSONObject: simulatedGlobalState).write(to: codexGlobalStateFile)

        // [R8 Finding 2] Same-owner sync retains the owner's own chatGptBacking and preserves inactive snapshots' roots/labels/atoms
        _ = CodexGlobalStateSync.syncWorkspaceProjects(
            codexDir: codexStateDir.path,
            targetOwnerHash: expectedOldOwner,
            additionalOwnerHashes: [expectedNewOwner, expectedThirdOwner]
        )
        let sameOwnerState = ((try? JSONSerialization.jsonObject(with: Data(contentsOf: codexGlobalStateFile))) as? [String: Any]) ?? [:]
        let sameOwnerTopProjects = (sameOwnerState["local-projects"] as? [String: Any]) ?? [:]
        let sameOwnerAIUsage = (sameOwnerTopProjects["794e1659-fa82-4bbb-b1b0-64bcef1b9aae"] as? [String: Any]) ?? [:]
        let sameOwnerRenderer = (sameOwnerState["electron-account-renderer-state-v1"] as? [String: Any]) ?? [:]
        let sameOwnerInactive = (sameOwnerRenderer["inactive"] as? [String: Any]) ?? [:]
        let preseededNewEntry = (sameOwnerInactive[expectedNewOwner] as? [String: Any]) ?? [:]
        let preseededNewAtoms = (preseededNewEntry["atoms"] as? [String: Any]) ?? [:]
        let preseededNewGlobals = (preseededNewEntry["globals"] as? [String: Any]) ?? [:]
        check(sameOwnerAIUsage["chatGptBacking"] != nil
                && (preseededNewAtoms["pref"] as? String) == "new-owner"
                && (preseededNewGlobals["active-workspace-roots"] as? [String]) == ["/tmp/keep-new-root"]
                && ((preseededNewGlobals["electron-workspace-root-labels"] as? [String: String])?["/tmp/keep-new-root"]) == "NewRootLabel",
              "Codex Desktop R8 Finding 1 & 2: same-owner sync retains owner's chatGptBacking and preserves inactive account's atoms, roots, and labels")

        // [R8 Finding 1] Pre-auth sync (`transitionOwner: false`) does NOT change owner or delete target's inactive snapshot
        try! JSONSerialization.data(withJSONObject: simulatedGlobalState).write(to: codexGlobalStateFile)
        let preseedSync = CodexGlobalStateSync.syncWorkspaceProjects(
            codexDir: codexStateDir.path,
            targetOwnerHash: expectedNewOwner,
            additionalOwnerHashes: [expectedOldOwner, expectedThirdOwner],
            transitionOwner: false
        )
        let preseededState = ((try? JSONSerialization.jsonObject(with: Data(contentsOf: codexGlobalStateFile))) as? [String: Any]) ?? [:]
        let preseededRenderer = (preseededState["electron-account-renderer-state-v1"] as? [String: Any]) ?? [:]
        let preseededInactive = (preseededRenderer["inactive"] as? [String: Any]) ?? [:]
        check(!preseedSync.wasTargetPreseeded
                && preseedSync.projectCount == 1
                && (preseededRenderer["owner"] as? String) == expectedOldOwner
                && preseededInactive[expectedNewOwner] != nil,
              "Codex Desktop R8 Finding 1: non-transition sync preserves current owner and keeps destination account snapshot in inactive")

        // [R8 Finding 1 & 2] Explicit owner transition (`transitionOwner: true`) restores target atoms/globals, strips foreign backing on target, and keeps source backing in inactive[oldOwner]
        let transitionSync = CodexGlobalStateSync.syncWorkspaceProjects(
            codexDir: codexStateDir.path,
            targetOwnerHash: expectedNewOwner,
            additionalOwnerHashes: [expectedOldOwner, expectedThirdOwner],
            transitionOwner: true
        )
        let syncedState = ((try? JSONSerialization.jsonObject(with: Data(contentsOf: codexGlobalStateFile))) as? [String: Any]) ?? [:]
        let syncedTopProjects = (syncedState["local-projects"] as? [String: Any]) ?? [:]
        let syncedAIUsageProject = (syncedTopProjects["794e1659-fa82-4bbb-b1b0-64bcef1b9aae"] as? [String: Any]) ?? [:]
        let syncedTopAtoms = (syncedState["electron-persisted-atom-state"] as? [String: Any]) ?? [:]
        let syncedRendererState = (syncedState["electron-account-renderer-state-v1"] as? [String: Any]) ?? [:]
        let syncedInactive = (syncedRendererState["inactive"] as? [String: Any]) ?? [:]
        let oldOwnerEntry = (syncedInactive[expectedOldOwner] as? [String: Any]) ?? [:]
        let oldOwnerGlobals = (oldOwnerEntry["globals"] as? [String: Any]) ?? [:]
        let oldOwnerProjects = (oldOwnerGlobals["local-projects"] as? [String: Any]) ?? [:]
        let oldOwnerAIUsage = (oldOwnerProjects["794e1659-fa82-4bbb-b1b0-64bcef1b9aae"] as? [String: Any]) ?? [:]
        let thirdOwnerEntry = (syncedInactive[expectedThirdOwner] as? [String: Any]) ?? [:]
        let thirdOwnerGlobals = (thirdOwnerEntry["globals"] as? [String: Any]) ?? [:]
        let thirdOwnerProjects = (thirdOwnerGlobals["local-projects"] as? [String: Any]) ?? [:]

        check(transitionSync.wasTargetPreseeded
                && (syncedRendererState["owner"] as? String) == expectedNewOwner
                && (syncedAIUsageProject["name"] as? String) == "AIUsage"
                && syncedAIUsageProject["chatGptBacking"] == nil
                && oldOwnerAIUsage["chatGptBacking"] != nil
                && (syncedTopAtoms["pref"] as? String) == "new-owner"
                && (syncedState["active-workspace-roots"] as? [String]) == ["/tmp/keep-new-root"]
                && thirdOwnerProjects["794e1659-fa82-4bbb-b1b0-64bcef1b9aae"] != nil
                && syncedInactive[expectedNewOwner] == nil,
              "Codex Desktop R8 Finding 1 & 2: transitionOwner restores target atoms/globals, strips foreign chatGptBacking on target, and retains source owner's chatGptBacking in inactive")

        // [R8 Finding 3] reconcileRunningCodexDesktop fails closed if Codex Desktop refuses termination or times out, and transitions/relaunches only after verified exit
        try! JSONSerialization.data(withJSONObject: simulatedGlobalState).write(to: codexGlobalStateFile)
        var codexRelaunched = false
        let codexTimeoutResult = await CodexGlobalStateSync.reconcileRunningCodexDesktop(
            codexDir: codexStateDir.path,
            targetOwnerHash: expectedNewOwner,
            additionalOwnerHashes: [expectedOldOwner],
            syncOutcome: preseedSync,
            pollAttempts: 2,
            pollIntervalNanoseconds: 1_000_000,
            isCodexRunning: { true },
            requestTerminate: { true },
            relaunchCodex: { codexRelaunched = true }
        )
        let stateAfterTimeout = ((try? JSONSerialization.jsonObject(with: Data(contentsOf: codexGlobalStateFile))) as? [String: Any]) ?? [:]
        let ownerAfterTimeout = ((stateAfterTimeout["electron-account-renderer-state-v1"] as? [String: Any])?["owner"]) as? String
        check(!codexTimeoutResult && !codexRelaunched && ownerAfterTimeout == expectedOldOwner,
              "Codex Desktop R8 Finding 3: reconcileRunningCodexDesktop fails closed without owner transition or relaunch when running Codex Desktop does not exit")

        var simulatedCodexRunning = true
        let cleanExitResult = await CodexGlobalStateSync.reconcileRunningCodexDesktop(
            codexDir: codexStateDir.path,
            targetOwnerHash: expectedNewOwner,
            additionalOwnerHashes: [expectedOldOwner],
            syncOutcome: preseedSync,
            pollAttempts: 3,
            pollIntervalNanoseconds: 1_000_000,
            isCodexRunning: { simulatedCodexRunning },
            requestTerminate: {
                simulatedCodexRunning = false
                return true
            },
            relaunchCodex: { codexRelaunched = true }
        )
        let stateAfterCleanExit = ((try? JSONSerialization.jsonObject(with: Data(contentsOf: codexGlobalStateFile))) as? [String: Any]) ?? [:]
        let ownerAfterCleanExit = ((stateAfterCleanExit["electron-account-renderer-state-v1"] as? [String: Any])?["owner"]) as? String
        check(cleanExitResult && codexRelaunched && ownerAfterCleanExit == expectedNewOwner,
              "Codex Desktop R8 Finding 3: reconcileRunningCodexDesktop transitions owner and relaunches after verified Codex Desktop exit")

        // [R8 Re-review P2 #1] accountId-only chatGptBacking (without userId) is preserved for a real hashed renderer owner
        let realHashedOwnerA = CodexAccountIdentity.rendererOwnerHash(userId: "user-A", accountId: "account-A")!
        try! JSONSerialization.data(withJSONObject: [
            "local-projects": [
                "p": [
                    "id": "p",
                    "name": "P",
                    "chatGptBacking": ["accountId": "account-A", "projectId": "cloud-p"]
                ]
            ],
            "electron-account-renderer-state-v1": [
                "owner": realHashedOwnerA,
                "inactive": [String: Any]()
            ]
        ]).write(to: codexGlobalStateFile)
        _ = CodexGlobalStateSync.syncWorkspaceProjects(
            codexDir: codexStateDir.path,
            targetOwnerHash: realHashedOwnerA
        )
        let partialBackingState = ((try? JSONSerialization.jsonObject(with: Data(contentsOf: codexGlobalStateFile))) as? [String: Any]) ?? [:]
        let partialBackingProject = ((partialBackingState["local-projects"] as? [String: Any])?["p"]) as? [String: Any]
        check(partialBackingProject?["chatGptBacking"] != nil,
              "Codex Desktop R8 Re-review P2 #1: accountId-only chatGptBacking is preserved for real hashed renderer owner")

        // [R8 Re-review P2 #2] Cancelled reconciliation while suspended in isCodexRunning does not commit stale owner
        try! JSONSerialization.data(withJSONObject: [
            "local-projects": ["p": ["id": "p", "name": "P"]],
            "electron-account-renderer-state-v1": [
                "owner": expectedNewOwner,
                "inactive": [String: Any]()
            ]
        ]).write(to: codexGlobalStateFile)
        let cancelledDuringCheckTask = Task {
            await CodexGlobalStateSync.reconcileRunningCodexDesktop(
                codexDir: codexStateDir.path,
                targetOwnerHash: expectedOldOwner,
                syncOutcome: .init(wasTargetPreseeded: false, projectCount: 1),
                isCodexRunning: {
                    withUnsafeCurrentTask { $0?.cancel() }
                    return false
                },
                requestTerminate: { false },
                relaunchCodex: { }
            )
        }
        let cancelledDuringCheckOutcome = await cancelledDuringCheckTask.value
        let stateAfterCancelledCheck = ((try? JSONSerialization.jsonObject(with: Data(contentsOf: codexGlobalStateFile))) as? [String: Any]) ?? [:]
        let ownerAfterCancelledCheck = ((stateAfterCancelledCheck["electron-account-renderer-state-v1"] as? [String: Any])?["owner"]) as? String
        check(!cancelledDuringCheckOutcome && ownerAfterCancelledCheck == expectedNewOwner,
              "Codex Desktop R8 Re-review P2 #2: reconciliation cancelled inside isCodexRunning aborts without mutating owner to stale account")

        // 8n. Codex Desktop 26.1120+ `.codex-global-state.sqlite` migration & fallback coverage
        func seedSQLiteGlobalState(at dbURL: URL, userVersion: Int, includeSettingsTable: Bool = true, localProjectsJSON: String? = nil, ownerRootsJSON: String? = nil) {
            var db: OpaquePointer?
            check(sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK,
                  "Open temp .codex-global-state.sqlite")
            defer { sqlite3_close(db) }
            if includeSettingsTable {
                check(sqlite3_exec(db, "CREATE TABLE IF NOT EXISTS settings (scope TEXT NOT NULL, key TEXT NOT NULL, value TEXT NOT NULL, PRIMARY KEY (scope, key)) WITHOUT ROWID;", nil, nil, nil) == SQLITE_OK,
                      "Create settings table")
                func insertSetting(scope: String, key: String, value: String) {
                    var stmt: OpaquePointer?
                    check(sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO settings (scope, key, value) VALUES (?, ?, ?)", -1, &stmt, nil) == SQLITE_OK,
                          "Prepare insert setting")
                    defer { sqlite3_finalize(stmt) }
                    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
                    sqlite3_bind_text(stmt, 1, scope, -1, transient)
                    sqlite3_bind_text(stmt, 2, key, -1, transient)
                    sqlite3_bind_text(stmt, 3, value, -1, transient)
                    check(sqlite3_step(stmt) == SQLITE_DONE, "Step insert setting")
                }
                if let localProjectsJSON {
                    insertSetting(scope: "global", key: "local-projects", value: localProjectsJSON)
                }
                if let ownerRootsJSON {
                    insertSetting(scope: "global", key: "electron-owner-value:active-workspace-roots:\(expectedNewOwner)", value: ownerRootsJSON)
                }
            }
            check(sqlite3_exec(db, "PRAGMA user_version = \(userVersion);", nil, nil, nil) == SQLITE_OK,
                  "Set PRAGMA user_version = \(userVersion)")
        }

        // Scenario 1: Active SQLite + stale legacy JSON -> no-op sync, no .bak, no terminate/relaunch, SQLite-only workspace roots
        let sqliteActiveDir = scopeHome.appendingPathComponent("codex-global-state-sqlite-active", isDirectory: true)
        try! fm.createDirectory(at: sqliteActiveDir, withIntermediateDirectories: true)
        let activeSQLiteURL = sqliteActiveDir.appendingPathComponent(".codex-global-state.sqlite")
        let activeLegacyJSONURL = sqliteActiveDir.appendingPathComponent(".codex-global-state.json")
        let activeLegacyBakURL = sqliteActiveDir.appendingPathComponent(".codex-global-state.json.bak")
        let legacyStalePayload: [String: Any] = [
            "active-workspace-roots": ["/tmp/stale-legacy-root"],
            "electron-account-renderer-state-v1": [
                "owner": expectedOldOwner,
                "inactive": [String: Any]()
            ],
            "local-projects": [
                "legacy-p": [
                    "id": "legacy-p",
                    "name": "Legacy",
                    "rootPaths": ["/tmp/stale-legacy-project-root"]
                ]
            ]
        ]
        let legacyStaleBytes = try! JSONSerialization.data(withJSONObject: legacyStalePayload, options: [.sortedKeys])
        try! legacyStaleBytes.write(to: activeLegacyJSONURL)
        let sqliteProjectsJSON = #"{"p1":{"id":"p1","name":"P1","rootPaths":["/tmp/sqlite-root-1"]},"p2":{"id":"p2","name":"P2","rootPaths":["/tmp/sqlite-root-2"]}}"#
        let sqliteOwnerRootsJSON = #"["/tmp/sqlite-owner-root"]"#
        seedSQLiteGlobalState(at: activeSQLiteURL, userVersion: 1, localProjectsJSON: sqliteProjectsJSON, ownerRootsJSON: sqliteOwnerRootsJSON)
        let sqliteBeforeBytes = try! Data(contentsOf: activeSQLiteURL)

        check(CodexGlobalStateSync.isSQLiteGlobalStateActive(codexDir: sqliteActiveDir.path),
              "Codex 26.1120 SQLite: active SQLite global state detected")
        let activeSyncOutcome = CodexGlobalStateSync.syncWorkspaceProjects(
            codexDir: sqliteActiveDir.path,
            targetOwnerHash: expectedNewOwner,
            additionalOwnerHashes: [expectedOldOwner],
            transitionOwner: true
        )
        check(activeSyncOutcome == CodexGlobalStateSync.SyncOutcome(wasTargetPreseeded: true, projectCount: 2),
              "Codex 26.1120 SQLite: syncWorkspaceProjects returns read-only SQLite projectCount without mutating")
        check((try? Data(contentsOf: activeLegacyJSONURL)) == legacyStaleBytes
                && !fm.fileExists(atPath: activeLegacyBakURL.path)
                && (try? Data(contentsOf: activeSQLiteURL)) == sqliteBeforeBytes,
              "Codex 26.1120 SQLite: active SQLite sync leaves .json untouched, creates no .bak, and leaves .sqlite untouched")

        var terminateCalled = false
        var relaunchCalled = false
        let activeReconcileOutcome = await CodexGlobalStateSync.reconcileRunningCodexDesktop(
            codexDir: sqliteActiveDir.path,
            targetOwnerHash: expectedNewOwner,
            syncOutcome: CodexGlobalStateSync.SyncOutcome(wasTargetPreseeded: false, projectCount: 2),
            isCodexRunning: { true },
            requestTerminate: {
                terminateCalled = true
                return true
            },
            relaunchCodex: {
                relaunchCalled = true
            }
        )
        check(activeReconcileOutcome
                && !terminateCalled
                && !relaunchCalled
                && (try? Data(contentsOf: activeLegacyJSONURL)) == legacyStaleBytes,
              "Codex 26.1120 SQLite: reconcileRunningCodexDesktop is a no-op returning true without terminating or relaunching")

        let sqliteRoots = Set(CodexGlobalStateSync.readWorkspaceRoots(codexDir: sqliteActiveDir.path))
        check(sqliteRoots == Set(["/tmp/sqlite-root-1", "/tmp/sqlite-root-2", "/tmp/sqlite-owner-root"]),
              "Codex 26.1120 SQLite: readWorkspaceRoots reads SQLite local-projects + owner roots and ignores stale legacy .json")

        // Scenario 2: Uninitialized SQLite (PRAGMA user_version = 0) -> falls back to legacy JSON
        let sqliteUninitDir = scopeHome.appendingPathComponent("codex-global-state-sqlite-uninit", isDirectory: true)
        try! fm.createDirectory(at: sqliteUninitDir, withIntermediateDirectories: true)
        let uninitSQLiteURL = sqliteUninitDir.appendingPathComponent(".codex-global-state.sqlite")
        let uninitJSONURL = sqliteUninitDir.appendingPathComponent(".codex-global-state.json")
        try! JSONSerialization.data(withJSONObject: simulatedGlobalState).write(to: uninitJSONURL)
        seedSQLiteGlobalState(at: uninitSQLiteURL, userVersion: 0)
        check(!CodexGlobalStateSync.isSQLiteGlobalStateActive(codexDir: sqliteUninitDir.path),
              "Codex 26.1120 SQLite: PRAGMA user_version = 0 is treated as uninitialized")
        _ = CodexGlobalStateSync.syncWorkspaceProjects(
            codexDir: sqliteUninitDir.path,
            targetOwnerHash: expectedNewOwner,
            additionalOwnerHashes: [expectedOldOwner],
            transitionOwner: true
        )
        let uninitOwnerAfter = (((try? JSONSerialization.jsonObject(with: Data(contentsOf: uninitJSONURL))) as? [String: Any])?["electron-account-renderer-state-v1"] as? [String: Any])?["owner"] as? String
        check(uninitOwnerAfter == expectedNewOwner,
              "Codex 26.1120 SQLite: uninitialized SQLite falls back to legacy .json owner transition")

        // Scenario 3: Retired SQLite (.codex-global-state.sqlite.previous) -> falls back to legacy JSON
        let sqliteRetiredDir = scopeHome.appendingPathComponent("codex-global-state-sqlite-retired", isDirectory: true)
        try! fm.createDirectory(at: sqliteRetiredDir, withIntermediateDirectories: true)
        let retiredSQLiteURL = sqliteRetiredDir.appendingPathComponent(".codex-global-state.sqlite.previous")
        let retiredJSONURL = sqliteRetiredDir.appendingPathComponent(".codex-global-state.json")
        var legacyWithSavedRoots = simulatedGlobalState
        legacyWithSavedRoots["saved-workspace-roots"] = ["/tmp/legacy-saved-root"]
        try! JSONSerialization.data(withJSONObject: legacyWithSavedRoots).write(to: retiredJSONURL)
        seedSQLiteGlobalState(at: retiredSQLiteURL, userVersion: 1, localProjectsJSON: sqliteProjectsJSON)
        check(!CodexGlobalStateSync.isSQLiteGlobalStateActive(codexDir: sqliteRetiredDir.path),
              "Codex 26.1120 SQLite: retired .sqlite.previous does not count as active SQLite")
        _ = CodexGlobalStateSync.syncWorkspaceProjects(
            codexDir: sqliteRetiredDir.path,
            targetOwnerHash: expectedNewOwner,
            additionalOwnerHashes: [expectedOldOwner],
            transitionOwner: true
        )
        let retiredOwnerAfter = (((try? JSONSerialization.jsonObject(with: Data(contentsOf: retiredJSONURL))) as? [String: Any])?["electron-account-renderer-state-v1"] as? [String: Any])?["owner"] as? String
        let retiredRoots = Set(CodexGlobalStateSync.readWorkspaceRoots(codexDir: sqliteRetiredDir.path))
        check(retiredOwnerAfter == expectedNewOwner
                && retiredRoots.contains("/Users/apple/Downloads/Repo Github/AIUsage")
                && retiredRoots.contains("/tmp/keep-new-root")
                && retiredRoots.contains("/tmp/legacy-saved-root"),
              "Codex 26.1120 SQLite: retired SQLite resumes legacy .json sync and legacy root extraction")

        // Scenario 4: Corrupt / 0-byte .codex-global-state.sqlite -> falls back to legacy JSON
        let sqliteZeroDir = scopeHome.appendingPathComponent("codex-global-state-sqlite-zero", isDirectory: true)
        try! fm.createDirectory(at: sqliteZeroDir, withIntermediateDirectories: true)
        let zeroSQLiteURL = sqliteZeroDir.appendingPathComponent(".codex-global-state.sqlite")
        let zeroJSONURL = sqliteZeroDir.appendingPathComponent(".codex-global-state.json")
        try! Data().write(to: zeroSQLiteURL)
        try! JSONSerialization.data(withJSONObject: simulatedGlobalState).write(to: zeroJSONURL)
        check(!CodexGlobalStateSync.isSQLiteGlobalStateActive(codexDir: sqliteZeroDir.path),
              "Codex 26.1120 SQLite: 0-byte .sqlite is treated as uninitialized")
        _ = CodexGlobalStateSync.syncWorkspaceProjects(
            codexDir: sqliteZeroDir.path,
            targetOwnerHash: expectedNewOwner,
            additionalOwnerHashes: [expectedOldOwner],
            transitionOwner: true
        )
        let zeroOwnerAfter = (((try? JSONSerialization.jsonObject(with: Data(contentsOf: zeroJSONURL))) as? [String: Any])?["electron-account-renderer-state-v1"] as? [String: Any])?["owner"] as? String
        check(zeroOwnerAfter == expectedNewOwner,
              "Codex 26.1120 SQLite: 0-byte .sqlite falls back cleanly to legacy .json sync")

        // Scenario 5: Unreadable valid-header SQLite -> fails safe without mutating legacy .json or terminating Codex
        if Darwin.geteuid() != 0 {
            let sqliteLockedDir = scopeHome.appendingPathComponent("codex-global-state-sqlite-locked", isDirectory: true)
            try! fm.createDirectory(at: sqliteLockedDir, withIntermediateDirectories: true)
            let lockedSQLiteURL = sqliteLockedDir.appendingPathComponent(".codex-global-state.sqlite")
            let lockedJSONURL = sqliteLockedDir.appendingPathComponent(".codex-global-state.json")
            let lockedBakURL = sqliteLockedDir.appendingPathComponent(".codex-global-state.json.bak")
            try! legacyStaleBytes.write(to: lockedJSONURL)
            seedSQLiteGlobalState(at: lockedSQLiteURL, userVersion: 1, localProjectsJSON: sqliteProjectsJSON)
            check(Darwin.chmod(lockedSQLiteURL.path, 0o000) == 0, "chmod 000 unreadable SQLite")
            defer { _ = Darwin.chmod(lockedSQLiteURL.path, 0o600) }

            let lockedOutcome = CodexGlobalStateSync.syncWorkspaceProjects(
                codexDir: sqliteLockedDir.path,
                targetOwnerHash: expectedNewOwner,
                additionalOwnerHashes: [expectedOldOwner],
                transitionOwner: true
            )
            var lockedTerminateCalled = false
            var lockedRelaunchCalled = false
            let lockedReconcile = await CodexGlobalStateSync.reconcileRunningCodexDesktop(
                codexDir: sqliteLockedDir.path,
                targetOwnerHash: expectedNewOwner,
                syncOutcome: CodexGlobalStateSync.SyncOutcome(wasTargetPreseeded: false, projectCount: 1),
                isCodexRunning: { true },
                requestTerminate: {
                    lockedTerminateCalled = true
                    return true
                },
                relaunchCodex: {
                    lockedRelaunchCalled = true
                }
            )
            check(lockedOutcome == CodexGlobalStateSync.SyncOutcome(wasTargetPreseeded: true, projectCount: 0)
                    && (try? Data(contentsOf: lockedJSONURL)) == legacyStaleBytes
                    && !fm.fileExists(atPath: lockedBakURL.path)
                    && !lockedReconcile
                    && !lockedTerminateCalled
                    && !lockedRelaunchCalled,
                  "Codex 26.1120 SQLite: unreadable SQLite fails closed without mutating .json, creating .bak, or terminating Codex")
        }

        // Scenario 6: Legacy CPA archive guard blocks SQLite active probe and root reads
        let archiveCodexDir = (fm.homeDirectoryForCurrentUser.path as NSString)
            .appendingPathComponent("Library/Application Support/AIUsage/CLIProxyAPI/auth/codex-archive-guard-test")
        check(!CodexGlobalStateSync.isSQLiteGlobalStateActive(codexDir: archiveCodexDir)
                && CodexGlobalStateSync.readWorkspaceRoots(codexDir: archiveCodexDir).isEmpty,
              "Codex 26.1120 SQLite: legacy CPA archive guard blocks SQLite active probe and workspace root reads")

        // Scenario 7 (Review §6 Finding 1): Two-process rollback-journal exclusive lock + cache spill must fail closed and never read uncommitted data via immutable=1
        let spillDir = scopeHome.appendingPathComponent("codex-global-state-sqlite-spill", isDirectory: true)
        try! fm.createDirectory(at: spillDir, withIntermediateDirectories: true)
        let spillSQLiteURL = spillDir.appendingPathComponent(".codex-global-state.sqlite")
        let spillJSONURL = spillDir.appendingPathComponent(".codex-global-state.json")
        let spillBakURL = spillDir.appendingPathComponent(".codex-global-state.json.bak")
        let spillStaleJSON = try! JSONSerialization.data(withJSONObject: [
            "active-workspace-roots": ["/fixture/stale-json"],
            "electron-account-renderer-state-v1": [
                "owner": expectedOldOwner,
                "inactive": [String: Any]()
            ],
            "local-projects": [
                "stale-p": ["id": "stale-p", "name": "Stale", "rootPaths": ["/fixture/stale-json"]]
            ]
        ], options: [.sortedKeys])
        try! spillStaleJSON.write(to: spillJSONURL)
        seedSQLiteGlobalState(
            at: spillSQLiteURL,
            userVersion: 1,
            localProjectsJSON: #"{"p1":{"id":"p1","name":"Before","rootPaths":["/fixture/before"]}}"#
        )

        let pyScript = """
        import sqlite3, sys
        db_path = sys.argv[1]
        conn = sqlite3.connect(db_path, isolation_level=None, timeout=10.0)
        conn.execute("PRAGMA journal_mode = DELETE")
        conn.execute("PRAGMA cache_size = 2")
        conn.execute("PRAGMA temp_store = MEMORY")
        conn.execute("BEGIN EXCLUSIVE")
        conn.execute("UPDATE settings SET value = ? WHERE scope = 'global' AND key = 'local-projects'", ('{"p1":{"id":"p1","name":"Uncomm","rootPaths":["/fixture/uncomm"]}}',))
        for i in range(64):
            conn.execute("INSERT INTO settings VALUES ('spill', ?, ?)", (f'k{i}', 'x' * 4096))
        sys.stdout.write("LOCKED\\n")
        sys.stdout.flush()
        for line in sys.stdin:
            if line.strip() == "ROLLBACK":
                conn.execute("ROLLBACK")
                conn.close()
                sys.stdout.write("ROLLED_BACK\\n")
                sys.stdout.flush()
                break
        """
        let pyProcess = Process()
        pyProcess.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        pyProcess.arguments = ["-c", pyScript, spillSQLiteURL.path]
        let pyIn = Pipe()
        let pyOut = Pipe()
        pyProcess.standardInput = pyIn
        pyProcess.standardOutput = pyOut
        pyProcess.standardError = FileHandle.nullDevice
        try! pyProcess.run()
        defer {
            if pyProcess.isRunning { pyProcess.terminate() }
            pyProcess.waitUntilExit()
        }
        func readLineFromPipe(_ handle: FileHandle) -> String {
            var buffer = Data()
            while true {
                let chunk = handle.readData(ofLength: 1)
                if chunk.isEmpty { break }
                if chunk.first == 0x0A { break }
                buffer.append(chunk)
            }
            return String(decoding: buffer, as: UTF8.self)
        }
        check(readLineFromPipe(pyOut.fileHandleForReading) == "LOCKED",
              "Codex 26.1120 SQLite §6 #1: two-process rollback-journal writer acquired exclusive lock and spilled pages")

        var spillTerminateCalled = false
        var spillRelaunchCalled = false
        let spillActiveWhileLocked = CodexGlobalStateSync.isSQLiteGlobalStateActive(codexDir: spillDir.path)
        let spillRootsWhileLocked = CodexGlobalStateSync.readWorkspaceRoots(codexDir: spillDir.path)
        let spillSyncWhileLocked = CodexGlobalStateSync.syncWorkspaceProjects(
            codexDir: spillDir.path,
            targetOwnerHash: expectedNewOwner,
            additionalOwnerHashes: [expectedOldOwner],
            transitionOwner: true
        )
        let spillReconcileWhileLocked = await CodexGlobalStateSync.reconcileRunningCodexDesktop(
            codexDir: spillDir.path,
            targetOwnerHash: expectedNewOwner,
            syncOutcome: CodexGlobalStateSync.SyncOutcome(wasTargetPreseeded: false, projectCount: 1),
            isCodexRunning: { true },
            requestTerminate: {
                spillTerminateCalled = true
                return true
            },
            relaunchCodex: {
                spillRelaunchCalled = true
            }
        )
        check(!spillActiveWhileLocked
                && spillRootsWhileLocked.isEmpty
                && spillSyncWhileLocked == CodexGlobalStateSync.SyncOutcome(wasTargetPreseeded: true, projectCount: 0)
                && (try? Data(contentsOf: spillJSONURL)) == spillStaleJSON
                && !fm.fileExists(atPath: spillBakURL.path)
                && !spillReconcileWhileLocked
                && !spillTerminateCalled
                && !spillRelaunchCalled,
              "Codex 26.1120 SQLite §6 #1: locked rollback-journal DB with spilled cache never exposes uncommitted or stale JSON data")

        pyIn.fileHandleForWriting.write(Data("ROLLBACK\n".utf8))
        try? pyIn.fileHandleForWriting.close()
        check(readLineFromPipe(pyOut.fileHandleForReading) == "ROLLED_BACK",
              "Codex 26.1120 SQLite §6 #1: two-process rollback-journal writer rolled back cleanly")
        pyProcess.waitUntilExit()
        check(pyProcess.terminationStatus == 0
                && CodexGlobalStateSync.isSQLiteGlobalStateActive(codexDir: spillDir.path)
                && Set(CodexGlobalStateSync.readWorkspaceRoots(codexDir: spillDir.path)) == Set(["/fixture/before"]),
              "Codex 26.1120 SQLite §6 #1: committed value is visible again after writer rollback")

        // Scenario 8 (Review §6 Finding 2): Positive user_version with missing settings table must fail closed (never treat as legacy JSON)
        let missingSchemaDir = scopeHome.appendingPathComponent("codex-global-state-missing-schema", isDirectory: true)
        try! fm.createDirectory(at: missingSchemaDir, withIntermediateDirectories: true)
        let missingSchemaSQLiteURL = missingSchemaDir.appendingPathComponent(".codex-global-state.sqlite")
        let missingSchemaJSONURL = missingSchemaDir.appendingPathComponent(".codex-global-state.json")
        let missingSchemaBakURL = missingSchemaDir.appendingPathComponent(".codex-global-state.json.bak")
        let sentinelBakBytes = Data("{\"sentinel\":\"existing-bak\"}\n".utf8)
        try! spillStaleJSON.write(to: missingSchemaJSONURL)
        try! sentinelBakBytes.write(to: missingSchemaBakURL)
        seedSQLiteGlobalState(at: missingSchemaSQLiteURL, userVersion: 1, includeSettingsTable: false)

        var missingSchemaTerminateCalled = false
        var missingSchemaRelaunchCalled = false
        let missingSchemaSync = CodexGlobalStateSync.syncWorkspaceProjects(
            codexDir: missingSchemaDir.path,
            targetOwnerHash: expectedNewOwner,
            additionalOwnerHashes: [expectedOldOwner],
            transitionOwner: true
        )
        let missingSchemaReconcile = await CodexGlobalStateSync.reconcileRunningCodexDesktop(
            codexDir: missingSchemaDir.path,
            targetOwnerHash: expectedNewOwner,
            syncOutcome: CodexGlobalStateSync.SyncOutcome(wasTargetPreseeded: false, projectCount: 1),
            isCodexRunning: { true },
            requestTerminate: {
                missingSchemaTerminateCalled = true
                return true
            },
            relaunchCodex: {
                missingSchemaRelaunchCalled = true
            }
        )
        check(!CodexGlobalStateSync.isSQLiteGlobalStateActive(codexDir: missingSchemaDir.path)
                && CodexGlobalStateSync.readWorkspaceRoots(codexDir: missingSchemaDir.path).isEmpty
                && missingSchemaSync == CodexGlobalStateSync.SyncOutcome(wasTargetPreseeded: true, projectCount: 0)
                && (try? Data(contentsOf: missingSchemaJSONURL)) == spillStaleJSON
                && (try? Data(contentsOf: missingSchemaBakURL)) == sentinelBakBytes
                && !missingSchemaReconcile
                && !missingSchemaTerminateCalled
                && !missingSchemaRelaunchCalled,
              "Codex 26.1120 SQLite §6 #2: user_version=1 without settings fails closed without mutating JSON or existing backup")

        try! fm.removeItem(at: missingSchemaBakURL)
        _ = CodexGlobalStateSync.syncWorkspaceProjects(
            codexDir: missingSchemaDir.path,
            targetOwnerHash: expectedNewOwner,
            additionalOwnerHashes: [expectedOldOwner],
            transitionOwner: true
        )
        check((try? Data(contentsOf: missingSchemaJSONURL)) == spillStaleJSON
                && !fm.fileExists(atPath: missingSchemaBakURL.path),
              "Codex 26.1120 SQLite §6 #2: user_version=1 without settings creates no .json.bak")

        // Scenario 9 (Review §6 Finding 3): Unreadable SQLite must ignore stale JSON in readWorkspaceRoots and recover once readable
        if Darwin.geteuid() != 0 {
            let unreadableRootsDir = scopeHome.appendingPathComponent("codex-global-state-unreadable-roots", isDirectory: true)
            try! fm.createDirectory(at: unreadableRootsDir, withIntermediateDirectories: true)
            let unreadableSQLiteURL = unreadableRootsDir.appendingPathComponent(".codex-global-state.sqlite")
            let unreadableJSONURL = unreadableRootsDir.appendingPathComponent(".codex-global-state.json")
            try! spillStaleJSON.write(to: unreadableJSONURL)
            seedSQLiteGlobalState(
                at: unreadableSQLiteURL,
                userVersion: 1,
                localProjectsJSON: #"{"p1":{"id":"p1","name":"SQLiteOnly","rootPaths":["/tmp/sqlite-only-root"]}}"#
            )
            check(Darwin.chmod(unreadableSQLiteURL.path, 0o000) == 0, "chmod 000 unreadable SQLite for readWorkspaceRoots")
            var restoredReadable = false
            defer {
                if !restoredReadable { _ = Darwin.chmod(unreadableSQLiteURL.path, 0o600) }
            }
            check(CodexGlobalStateSync.readWorkspaceRoots(codexDir: unreadableRootsDir.path).isEmpty,
                  "Codex 26.1120 SQLite §6 #3: unreadable SQLite returns empty roots without falling back to stale JSON")
            check(Darwin.chmod(unreadableSQLiteURL.path, 0o600) == 0, "restore 0600 readable SQLite")
            restoredReadable = true
            check(Set(CodexGlobalStateSync.readWorkspaceRoots(codexDir: unreadableRootsDir.path)) == Set(["/tmp/sqlite-only-root"]),
                  "Codex 26.1120 SQLite §6 #3: readWorkspaceRoots recovers SQLite root when DB becomes readable again")
        }

        // Scenario 10 (Review §8 Finding 1): Intact SQLite symlink with inaccessible target directory or dangling target must fail closed as lockedOrUnreadable (never .absent -> legacy JSON)
        if Darwin.geteuid() != 0 {
            let symlinkCodexDir = scopeHome.appendingPathComponent("codex-global-state-symlink-codex", isDirectory: true)
            let symlinkTargetDir = scopeHome.appendingPathComponent("codex-global-state-symlink-target", isDirectory: true)
            try! fm.createDirectory(at: symlinkCodexDir, withIntermediateDirectories: true)
            try! fm.createDirectory(at: symlinkTargetDir, withIntermediateDirectories: true)
            let realSQLiteURL = symlinkTargetDir.appendingPathComponent("real.sqlite")
            let symlinkSQLiteURL = symlinkCodexDir.appendingPathComponent(".codex-global-state.sqlite")
            let symlinkJSONURL = symlinkCodexDir.appendingPathComponent(".codex-global-state.json")
            let symlinkBakURL = symlinkCodexDir.appendingPathComponent(".codex-global-state.json.bak")
            try! spillStaleJSON.write(to: symlinkJSONURL)
            try! sentinelBakBytes.write(to: symlinkBakURL)
            seedSQLiteGlobalState(
                at: realSQLiteURL,
                userVersion: 1,
                localProjectsJSON: #"{"p1":{"id":"p1","name":"SymlinkSQLite","rootPaths":["/tmp/symlink-sqlite-root"]}}"#
            )
            try! fm.createSymbolicLink(at: symlinkSQLiteURL, withDestinationURL: realSQLiteURL)

            check(CodexGlobalStateSync.isSQLiteGlobalStateActive(codexDir: symlinkCodexDir.path)
                    && Set(CodexGlobalStateSync.readWorkspaceRoots(codexDir: symlinkCodexDir.path)) == Set(["/tmp/symlink-sqlite-root"]),
                  "Codex 26.1120 SQLite §8: healthy SQLite symlink is active before target block")

            check(Darwin.chmod(symlinkTargetDir.path, 0o000) == 0, "chmod 000 symlink target directory")
            var restoredTargetDir = false
            defer {
                if !restoredTargetDir { _ = Darwin.chmod(symlinkTargetDir.path, 0o700) }
            }

            var blockedStat = stat()
            let blockedStatRC = stat(symlinkSQLiteURL.path, &blockedStat)
            let blockedErrno = Darwin.errno
            check(blockedStatRC != 0 && blockedErrno == EACCES,
                  "Codex 26.1120 SQLite §8: blocked symlink target reproduces EACCES on stat")

            var symlinkTerminateCalled = false
            var symlinkRelaunchCalled = false
            let blockedSyncOutcome = CodexGlobalStateSync.syncWorkspaceProjects(
                codexDir: symlinkCodexDir.path,
                targetOwnerHash: expectedNewOwner,
                additionalOwnerHashes: [expectedOldOwner],
                transitionOwner: true
            )
            let blockedReconcileOutcome = await CodexGlobalStateSync.reconcileRunningCodexDesktop(
                codexDir: symlinkCodexDir.path,
                targetOwnerHash: expectedNewOwner,
                syncOutcome: CodexGlobalStateSync.SyncOutcome(wasTargetPreseeded: false, projectCount: 1),
                isCodexRunning: { true },
                requestTerminate: {
                    symlinkTerminateCalled = true
                    return true
                },
                relaunchCodex: {
                    symlinkRelaunchCalled = true
                }
            )
            check(!CodexGlobalStateSync.isSQLiteGlobalStateActive(codexDir: symlinkCodexDir.path)
                    && CodexGlobalStateSync.readWorkspaceRoots(codexDir: symlinkCodexDir.path).isEmpty
                    && blockedSyncOutcome == CodexGlobalStateSync.SyncOutcome(wasTargetPreseeded: true, projectCount: 0)
                    && (try? Data(contentsOf: symlinkJSONURL)) == spillStaleJSON
                    && (try? Data(contentsOf: symlinkBakURL)) == sentinelBakBytes
                    && !blockedReconcileOutcome
                    && !symlinkTerminateCalled
                    && !symlinkRelaunchCalled,
                  "Codex 26.1120 SQLite §8: EACCES on SQLite symlink target fails closed without mutating JSON/backup or invoking reconcile callbacks")

            try! fm.removeItem(at: symlinkBakURL)
            _ = CodexGlobalStateSync.syncWorkspaceProjects(
                codexDir: symlinkCodexDir.path,
                targetOwnerHash: expectedNewOwner,
                additionalOwnerHashes: [expectedOldOwner],
                transitionOwner: true
            )
            check((try? Data(contentsOf: symlinkJSONURL)) == spillStaleJSON
                    && !fm.fileExists(atPath: symlinkBakURL.path),
                  "Codex 26.1120 SQLite §8: EACCES on SQLite symlink target creates no .json.bak when absent")

            check(Darwin.chmod(symlinkTargetDir.path, 0o700) == 0, "restore 0700 symlink target directory")
            restoredTargetDir = true
            check(CodexGlobalStateSync.isSQLiteGlobalStateActive(codexDir: symlinkCodexDir.path)
                    && Set(CodexGlobalStateSync.readWorkspaceRoots(codexDir: symlinkCodexDir.path)) == Set(["/tmp/symlink-sqlite-root"]),
                  "Codex 26.1120 SQLite §8: SQLite symlink recovers once target directory permission is restored")
        }

        let danglingCodexDir = scopeHome.appendingPathComponent("codex-global-state-dangling-symlink", isDirectory: true)
        try! fm.createDirectory(at: danglingCodexDir, withIntermediateDirectories: true)
        let danglingSQLiteURL = danglingCodexDir.appendingPathComponent(".codex-global-state.sqlite")
        let danglingJSONURL = danglingCodexDir.appendingPathComponent(".codex-global-state.json")
        let danglingBakURL = danglingCodexDir.appendingPathComponent(".codex-global-state.json.bak")
        try! spillStaleJSON.write(to: danglingJSONURL)
        try! fm.createSymbolicLink(atPath: danglingSQLiteURL.path, withDestinationPath: "/nonexistent/unmounted-codex.sqlite")
        var danglingTerminateCalled = false
        var danglingRelaunchCalled = false
        let danglingSyncOutcome = CodexGlobalStateSync.syncWorkspaceProjects(
            codexDir: danglingCodexDir.path,
            targetOwnerHash: expectedNewOwner,
            additionalOwnerHashes: [expectedOldOwner],
            transitionOwner: true
        )
        let danglingReconcileOutcome = await CodexGlobalStateSync.reconcileRunningCodexDesktop(
            codexDir: danglingCodexDir.path,
            targetOwnerHash: expectedNewOwner,
            syncOutcome: CodexGlobalStateSync.SyncOutcome(wasTargetPreseeded: false, projectCount: 1),
            isCodexRunning: { true },
            requestTerminate: {
                danglingTerminateCalled = true
                return true
            },
            relaunchCodex: {
                danglingRelaunchCalled = true
            }
        )
        check(!CodexGlobalStateSync.isSQLiteGlobalStateActive(codexDir: danglingCodexDir.path)
                && CodexGlobalStateSync.readWorkspaceRoots(codexDir: danglingCodexDir.path).isEmpty
                && danglingSyncOutcome == CodexGlobalStateSync.SyncOutcome(wasTargetPreseeded: true, projectCount: 0)
                && (try? Data(contentsOf: danglingJSONURL)) == spillStaleJSON
                && !fm.fileExists(atPath: danglingBakURL.path)
                && !danglingReconcileOutcome
                && !danglingTerminateCalled
                && !danglingRelaunchCalled,
              "Codex 26.1120 SQLite §8: dangling SQLite symlink fails closed without falling back to legacy JSON")

        // [Restart UI Review P2] reconcileSameIdentityAuthData preserves newer same-identity live refresh token and rejects foreign-identity live credentials
        let reconcileDir = scopeHome.appendingPathComponent("codex-restart-reconcile", isDirectory: true)
        try! fm.createDirectory(at: reconcileDir, withIntermediateDirectories: true)
        let managedStaleAuth: [String: Any] = [
            "auth_mode": "chatgpt",
            "tokens": [
                "id_token": codexNewIDToken,
                "access_token": codexNewIDToken,
                "account_id": "167ebc04-0aaa-4cce-bfdf-db8e7f53bb34",
                "refresh_token": "rt-stale-2026-11-01"
            ],
            "last_refresh": "2026-11-01T00:00:00Z"
        ]
        let liveFresherAuth: [String: Any] = [
            "auth_mode": "chatgpt",
            "tokens": [
                "id_token": codexNewIDToken,
                "access_token": codexNewIDToken,
                "account_id": "167ebc04-0aaa-4cce-bfdf-db8e7f53bb34",
                "refresh_token": "rt-fresh-2026-11-08"
            ],
            "last_refresh": "2026-11-08T00:00:00Z"
        ]
        let managedStaleData = try! JSONSerialization.data(withJSONObject: managedStaleAuth)
        let liveAuthFile = reconcileDir.appendingPathComponent("auth.json")
        try! JSONSerialization.data(withJSONObject: liveFresherAuth).write(to: liveAuthFile)
        let targetCodexIdentity = CodexAccountIdentity(authJSON: managedStaleAuth)

        let sameIdentityReconciled = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: managedStaleData,
            managedSourceData: managedStaleData,
            expectedIdentity: targetCodexIdentity,
            candidatePaths: [liveAuthFile.path],
            fm: fm
        )
        let reconciledTokens = (sameIdentityReconciled.nativeJSON["tokens"] as? [String: Any]) ?? [:]
        let healedManagedJSON = (sameIdentityReconciled.healedManagedData.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }) ?? [:]
        let healedManagedTokens = (healedManagedJSON["tokens"] as? [String: Any]) ?? [:]
        check(sameIdentityReconciled.adoptedLiveCandidate
                && (reconciledTokens["refresh_token"] as? String) == "rt-fresh-2026-11-08"
                && (healedManagedTokens["refresh_token"] as? String) == "rt-fresh-2026-11-08",
              "Codex Restart UI P2: reconcileSameIdentityAuthData preserves newer same-identity live refresh_token and heals managed copy")

        let foreignPayload = try! JSONSerialization.data(withJSONObject: [
            "email": "foreign@example.com",
            "https://api.openai.com/auth": [
                "chatgpt_user_id": "user-foreign-999",
                "chatgpt_account_id": "account-foreign-999"
            ]
        ]).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let foreignIDToken = "\(jwtHeader).\(foreignPayload).sig"
        let liveForeignAuth: [String: Any] = [
            "auth_mode": "chatgpt",
            "tokens": [
                "id_token": foreignIDToken,
                "access_token": foreignIDToken,
                "account_id": "account-foreign-999",
                "refresh_token": "rt-foreign-2026-11-09"
            ],
            "last_refresh": "2026-11-09T00:00:00Z"
        ]
        try! JSONSerialization.data(withJSONObject: liveForeignAuth).write(to: liveAuthFile)
        let foreignRejectedReconciled = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: managedStaleData,
            managedSourceData: managedStaleData,
            expectedIdentity: targetCodexIdentity,
            candidatePaths: [liveAuthFile.path],
            fm: fm
        )
        let foreignRejectedTokens = (foreignRejectedReconciled.nativeJSON["tokens"] as? [String: Any]) ?? [:]
        check(!foreignRejectedReconciled.adoptedLiveCandidate
                && (foreignRejectedTokens["refresh_token"] as? String) == "rt-stale-2026-11-01",
              "Codex Restart UI P2: reconcileSameIdentityAuthData never preserves newer live credentials belonging to a different account")

        let mixedNestedConflictAuth: [String: Any] = [
            "auth_mode": "chatgpt",
            "access_token": codexNewIDToken,
            "id_token": codexNewIDToken,
            "refresh_token": "rt-flat-2026-11-07",
            "account_id": "167ebc04-0aaa-4cce-bfdf-db8e7f53bb34",
            "flat_last_refresh": "2026-11-07T00:00:00Z",
            "tokens": [
                "access_token": codexNewIDToken,
                "id_token": foreignIDToken,
                "refresh_token": "rt-nested-conflict-2026-11-08",
                "account_id": "167ebc04-0aaa-4cce-bfdf-db8e7f53bb34",
                "last_refresh": "2026-11-08T00:00:00Z"
            ]
        ]
        try! JSONSerialization.data(withJSONObject: mixedNestedConflictAuth).write(to: liveAuthFile)
        let mixedRejectedReconciled = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: managedStaleData,
            managedSourceData: managedStaleData,
            expectedIdentity: targetCodexIdentity,
            candidatePaths: [liveAuthFile.path],
            fm: fm
        )
        let mixedRejectedTokens = (mixedRejectedReconciled.nativeJSON["tokens"] as? [String: Any]) ?? [:]
        check(!mixedRejectedReconciled.adoptedLiveCandidate
                && mixedRejectedReconciled.healedManagedData == nil
                && (mixedRejectedTokens["id_token"] as? String) == codexNewIDToken
                && (mixedRejectedTokens["refresh_token"] as? String) == "rt-stale-2026-11-01"
                && CodexAccountIdentity(authJSON: mixedRejectedReconciled.nativeJSON).matches(targetCodexIdentity),
              "Codex Restart UI P2 Re-review: reconcileSameIdentityAuthData rejects dual-group candidate when nested group has access/id conflict and preserves valid emitted identity")

        try! JSONSerialization.data(withJSONObject: liveFresherAuth).write(to: liveAuthFile)
        let mixedManagedConflictData = try! JSONSerialization.data(withJSONObject: mixedNestedConflictAuth)
        let invalidManagedReconciled = CodexCredentialPolicy.reconcileSameIdentityAuthData(
            managedNativeData: mixedManagedConflictData,
            managedSourceData: mixedManagedConflictData,
            expectedIdentity: targetCodexIdentity,
            candidatePaths: [liveAuthFile.path],
            fm: fm
        )
        check(!invalidManagedReconciled.isValidBaseline
                && !invalidManagedReconciled.adoptedLiveCandidate
                && invalidManagedReconciled.healedManagedData == nil
                && invalidManagedReconciled.nativeData.isEmpty
                && invalidManagedReconciled.nativeJSON.isEmpty
                && invalidManagedReconciled.identity.accountId == nil
                && !invalidManagedReconciled.identity.matches(targetCodexIdentity),
              "Codex Restart UI Selected-Group P2: reconcileSameIdentityAuthData fails closed when managed baseline has dual-group access/id conflict")

        // 8r. Round 3: Antigravity runtime & workspace telemetry (read-only state.vscdb + conversation_summaries.db + transcript.jsonl)
        let parsedModelSelection = AntigravityAccountSwitcher.parseModelSelection(
            from: "<USER_SETTINGS_CHANGE>\nThe user changed setting `Model Selection` from None to Gemini 4 Argon (Medium). No need to comment.\n</USER_SETTINGS_CHANGE>"
        )
        check(parsedModelSelection?.model == "gemini-4-argon" && parsedModelSelection?.effort == "MEDIUM",
              "AGY R3: parseModelSelection extracts normalized model slug and thinking effort")

        let parsedNoParenSuffix = AntigravityAccountSwitcher.parseModelSelection(
            from: "<USER_SETTINGS_CHANGE>\nThe user changed setting `Model Selection` from None to Gemini 3 Flash. No need to comment.\n</USER_SETTINGS_CHANGE>"
        )
        check(parsedNoParenSuffix?.model == "gemini-3-flash" && parsedNoParenSuffix?.effort == nil,
              "AGY R3 P2-1a: parseModelSelection strips '. No need to comment.' notification suffix when selection lacks parentheses")

        check(AntigravityAccountSwitcher.parseModelSelection(
            from: "<USER_SETTINGS_CHANGE>The user changed setting `Model Selection` from None to Orchestrator (Carbon). No need to comment</USER_SETTINGS_CHANGE>"
        ).map { $0.model == "gemini-4-carbon" && $0.effort == "CARBON" } == true,
              "AGY R7: parseModelSelection maps Orchestrator (Carbon) to gemini-4-carbon")
        check(AntigravityAccountSwitcher.parseModelSelection(
            from: "<USER_SETTINGS_CHANGE>The user changed setting `Model Selection` from None to Orchestrator (Hydrogen). No need to comment</USER_SETTINGS_CHANGE>"
        ).map { $0.model == "gemini-4-hydrogen" && $0.effort == "HYDROGEN" } == true,
              "AGY R7: parseModelSelection maps Orchestrator (Hydrogen) to gemini-4-hydrogen")
        check(AntigravityAccountSwitcher.parseModelSelection(
            from: "<USER_SETTINGS_CHANGE>The user changed setting `Model Selection` from None to Orchestrator (Flash). No need to comment</USER_SETTINGS_CHANGE>"
        ).map { $0.model == "gemini-3.8-flash" && $0.effort == "FLASH" } == true,
              "AGY R7: parseModelSelection maps Orchestrator (Flash) to gemini-3.8-flash")
        check(AntigravityAccountSwitcher.parseModelSelection(
            from: "<USER_SETTINGS_CHANGE>`Model Selection` to Gemini 3.5 Flash</USER_SETTINGS_CHANGE>"
        )?.model == "gemini-3.5-flash-lite",
              "AGY R7: parseModelSelection supports fallback `Model Selection` marker and normalizes Gemini 3.5 Flash to gemini-3.5-flash-lite")
        check(AntigravityAccountSwitcher.parseModelSelection(
            from: "<USER_SETTINGS_CHANGE>Model Selection changed to GPT-OSS 120B (Medium)</USER_SETTINGS_CHANGE>"
        ).map { $0.model == "gpt-oss-120b" && $0.effort == "MEDIUM" } == true,
              "AGY R7: parseModelSelection supports legacy 'Model Selection changed' marker and normalizes GPT-OSS 120B")
        check(AntigravityAccountSwitcher.parseModelSelection(
            from: "<USER_SETTINGS_CHANGE>The user changed setting `Model Selection` from None to Gemini 4 Argon. Later Model Selection changed to Gemini 4 Carbon. No need to comment</USER_SETTINGS_CHANGE>"
        )?.model == "gemini-4-carbon",
              "AGY R7: parseModelSelection selects latest marker when multiple markers appear in one content block")
        check(AntigravityAccountSwitcher.parseModelSelection(
            from: "<USER_SETTINGS_CHANGE> handler maps `Model Selection` to the active model</USER_SETTINGS_CHANGE>"
        ) == nil,
              "AGY R7: parseModelSelection rejects prose mentioning 'to the active model'")
        check(AntigravityAccountSwitcher.parseModelSelection(
            from: "<USER_SETTINGS_CHANGE>When this fails, reset `Model Selection` to default</USER_SETTINGS_CHANGE>"
        ) == nil,
              "AGY R7: parseModelSelection rejects prose mentioning 'to default'")
        check(AntigravityAccountSwitcher.parseModelSelection(
            from: "// <USER_SETTINGS_CHANGE> `Model Selection` changed to foo.bar()"
        ) == nil,
              "AGY R7: parseModelSelection rejects function call syntax 'foo.bar()'")
        check(AntigravityAccountSwitcher.parseModelSelection(
            from: "The user changed setting `Model Selection` from None to Gemini 4 Argon"
        ) == nil,
              "AGY R7: parseModelSelection requires <USER_SETTINGS_CHANGE> tag scoping")

        let samplePrefsB64 = "ChsKF3BsYW5uaW5nTW9kZVNlbnRpbmVsS2V5EgAKKQofYXJ0aWZhY3RSZXZpZXdQb2xpY3lTZW50aW5lbEtleRIGCgRFQUU9CjAKJnRlcm1pbmFsQXV0b0V4ZWN1dGlvblBvbGljeVNlbnRpbmVsS2V5EgYKBEVBRT0KLAoidGVybWluYWxBbGxvd2VkQ29tbWFuZHNTZW50aW5lbEtleRIGCgRJZ0E9CisKIXRlcm1pbmFsRGVuaWVkQ29tbWFuZHNTZW50aW5lbEtleRIGCgRJZ0E9CjYKLGFsbG93QWdlbnRBY2Nlc3NOb25Xb3Jrc3BhY2VGaWxlc1NlbnRpbmVsS2V5EgYKBENBQT0KNQorYWxsb3dDYXNjYWRlQWNjZXNzR2l0aWdub3JlRmlsZXNTZW50aW5lbEtleRIGCgRDQUE9CjcKLWV4cGxhaW5BbmRGaXhJbkN1cnJlbnRDb252ZXJzYXRpb25TZW50aW5lbEtleRIGCgRDQUE9CjoKMGF1dG9Db250aW51ZU9uTWF4R2VuZXJhdG9ySW52b2NhdGlvbnNTZW50aW5lbEtleRIGCgRFQUE9Ch8KFXNlY3VyZU1vZGVTZW50aW5lbEtleRIGCgRDQUE9"
        let parsedPrefs = AntigravityAccountSwitcher.parseAgentPreferencesProto(samplePrefsB64)
        check(parsedPrefs.executionPolicy == "always-proceed"
                && parsedPrefs.artifactReviewPolicy == "always-proceed"
                && parsedPrefs.securityMode == "standard",
              "AGY R3: parseAgentPreferencesProto decodes executionPolicy, artifactReviewPolicy, and securityMode")

        let invalidPrefs = AntigravityAccountSwitcher.parseAgentPreferencesProto("!!!invalid-base64!!!")
        check(invalidPrefs.executionPolicy == nil
                && invalidPrefs.artifactReviewPolicy == nil
                && invalidPrefs.securityMode == nil,
              "AGY R3 P2-2a: parseAgentPreferencesProto returns nil policies for invalid base64")

        let r3Home = r5NegativeHome.deletingLastPathComponent().appendingPathComponent("agy-r3-telemetry", isDirectory: true)
        let r3DBDir = r3Home.appendingPathComponent("Library/Application Support/Antigravity/User/globalStorage", isDirectory: true)
        let r3AGYRoot = r3Home.appendingPathComponent(".gemini/antigravity", isDirectory: true)
        let r3ConvID = "11111111-2222-3333-4444-555555555555"
        let r3LogDir = r3AGYRoot.appendingPathComponent("brain/\(r3ConvID)/.system_generated/logs", isDirectory: true)
        try! fm.createDirectory(at: r3DBDir, withIntermediateDirectories: true)
        try! fm.createDirectory(at: r3LogDir, withIntermediateDirectories: true)

        var r3StateDB: OpaquePointer?
        _ = sqlite3_open(r3DBDir.appendingPathComponent("state.vscdb").path, &r3StateDB)
        _ = sqlite3_exec(r3StateDB, "CREATE TABLE ItemTable (key TEXT UNIQUE ON CONFLICT REPLACE, value TEXT);", nil, nil, nil)
        _ = sqlite3_exec(
            r3StateDB,
            "INSERT INTO ItemTable (key, value) VALUES ('antigravityUnifiedStateSync.agentPreferences', '\(samplePrefsB64)');",
            nil,
            nil,
            nil
        )
        sqlite3_close(r3StateDB)

        var r3SummariesDB: OpaquePointer?
        _ = sqlite3_open(r3AGYRoot.appendingPathComponent("conversation_summaries.db").path, &r3SummariesDB)
        _ = sqlite3_exec(
            r3SummariesDB,
            """
            CREATE TABLE conversation_summaries (
                conversation_id TEXT PRIMARY KEY,
                last_modified_time TEXT NOT NULL,
                workspace_uris TEXT NOT NULL,
                nesting_depth INTEGER NOT NULL DEFAULT 0
            );
            INSERT INTO conversation_summaries (conversation_id, last_modified_time, workspace_uris, nesting_depth)
            VALUES ('\(r3ConvID)', '2026-11-08 18:00:00+00:00', '["file:///Users/test/projA","file:///Users/test/projB"]', 0);
            """,
            nil,
            nil,
            nil
        )
        sqlite3_close(r3SummariesDB)

        let r3TranscriptURL = r3LogDir.appendingPathComponent("transcript.jsonl")
        let r3TranscriptLine = #"{"step_index":0,"type":"USER_INPUT","content":"<USER_REQUEST>Hi</USER_REQUEST>\n<USER_SETTINGS_CHANGE>\nThe user changed setting `Model Selection` from None to Claude Opus 5.5 (High).\n</USER_SETTINGS_CHANGE>"}"# + "\n"
        try! Data(r3TranscriptLine.utf8).write(to: r3TranscriptURL)

        let r3Env = await AntigravityAccountSwitcher.inspectEnvironmentAsync(homeDirectory: r3Home.path)
        check(r3Env.activeModel == "claude-opus-5.5"
                && r3Env.thinkingEffort == "HIGH"
                && r3Env.executionPolicy == "always-proceed"
                && r3Env.artifactReviewPolicy == "always-proceed"
                && r3Env.securityMode == "standard"
                && r3Env.workspaceCount == 2,
              "AGY R3: inspectEnvironmentAsync extracts model, thinking effort, execution/review/security policies, and unique workspace count in read-only mode")

        let r3SwitchTranscript = r3TranscriptLine
            + #"{"step_index":1,"type":"USER_INPUT","content":"<USER_REQUEST>Next</USER_REQUEST>\n<USER_SETTINGS_CHANGE>\nThe user changed setting `Model Selection` from Claude Opus 5.5 (High) to Gemini 3 Flash. No need to comment.\n</USER_SETTINGS_CHANGE>"}"# + "\n"
        try! Data(r3SwitchTranscript.utf8).write(to: r3TranscriptURL)

        let extractedSwitch = AntigravityAccountSwitcher.extractLatestModelAndEffort(fromTranscriptAt: r3TranscriptURL.path)
        let r3SwitchedEnv = await AntigravityAccountSwitcher.inspectEnvironmentAsync(homeDirectory: r3Home.path)
        check(extractedSwitch?.model == "gemini-3-flash"
                && extractedSwitch?.effort == nil
                && r3SwitchedEnv.activeModel == "gemini-3-flash"
                && r3SwitchedEnv.thinkingEffort == nil,
              "AGY R3 P2-1b: switching to a model without effort clears previous model's HIGH effort to nil")

        let r3MissingHome = r5NegativeHome.deletingLastPathComponent().appendingPathComponent("agy-r3-missing-telemetry", isDirectory: true)
        try! fm.createDirectory(at: r3MissingHome, withIntermediateDirectories: true)
        let r3MissingEnv = await AntigravityAccountSwitcher.inspectEnvironmentAsync(homeDirectory: r3MissingHome.path)
        check(r3MissingEnv.activeModel == nil
                && r3MissingEnv.thinkingEffort == nil
                && r3MissingEnv.executionPolicy == nil
                && r3MissingEnv.artifactReviewPolicy == nil
                && r3MissingEnv.securityMode == nil
                && r3MissingEnv.workspaceCount == 0,
              "AGY R3 P2-2b: inspectEnvironmentAsync leaves optional runtime/policy fields nil when databases and transcripts are absent")
    }
}
