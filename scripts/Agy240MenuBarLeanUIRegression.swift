import AppKit
import Foundation
import SQLite3
import SwiftUI
@testable import QuotaBackend

// MARK: - Extracted Production Fixtures (injected by run_agy240_menubar_lean_ui_regression.sh)
// PRODUCTION_EXTRACTED_SLOTS

@main
struct Agy240MenuBarLeanUIRegression {
    private static var passed = 0

    private static func check(_ condition: @autoclosure () -> Bool, _ message: String, file: StaticString = #file, line: UInt = #line) {
        if condition() {
            passed += 1
        } else {
            fputs("FAIL [\(file):\(line)]: \(message)\n", stderr)
            Foundation.exit(1)
        }
    }

    @MainActor
    static func main() async throws {
        let fm = FileManager.default
        let tempRoot = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("agy240-lean-ui-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        // MARK: 1. Antigravity 2.40.0 Active Account & Discovery
        // 1A. AntigravityProvider.probeLocalActiveSession respects realHome isolation (#8517)
        let isolatedHome = tempRoot.appendingPathComponent("isolated-home", isDirectory: true)
        try fm.createDirectory(at: isolatedHome, withIntermediateDirectories: true)
        let uninjectedProvider = AntigravityProvider(homeDirectory: isolatedHome.path)
        let uninjectedSession = await uninjectedProvider.probeLocalActiveSession(allowCached: false)
        check(uninjectedSession == nil, "[AGY 2.40] Non-real home without override must not probe live loopback server")

        // 1B. Live loopback RPC active session wins over frozen legacy state.vscdb
        let staleHome = tempRoot.appendingPathComponent("stale-vscdb-home", isDirectory: true)
        let globalStorage = staleHome.appendingPathComponent("Library/Application Support/Antigravity/User/globalStorage", isDirectory: true)
        try fm.createDirectory(at: globalStorage, withIntermediateDirectories: true)
        let dbURL = globalStorage.appendingPathComponent("state.vscdb")
        try seedLegacyDB(at: dbURL, email: "chunganhduc123@gmail.com", apiKey: "ya29.stale_nov17", refreshToken: "1//stale_nov17")

        let appSupportDir = staleHome.appendingPathComponent("Library/Application Support/Antigravity", isDirectory: true)
        let scopeFile = appSupportDir.appendingPathComponent("credential-user-scope")
        try Data("uf600730ffe8561f3\n".utf8).write(to: scopeFile)
        // Ensure credential-user-scope mtime is strictly newer than state.vscdb
        let pastDate = Date(timeIntervalSinceNow: -86_400 * 20)
        try fm.setAttributes([.modificationDate: pastDate], ofItemAtPath: dbURL.path)
        try fm.setAttributes([.modificationDate: Date()], ofItemAtPath: scopeFile.path)

        let liveInfo = AntigravityProvider.LocalActiveSessionInfo(
            email: "tranthaiduong196@gmail.com",
            tierId: "g1-pro-tier",
            tierName: "Google AI Pro",
            projectId: "proj-agy240"
        )
        let liveDetected = await AntigravityAccountSwitcher.detectActiveAccountLive(
            homeDirectory: staleHome.path,
            probeLiveSession: { liveInfo }
        )
        check(liveDetected?.account.email == "tranthaiduong196@gmail.com"
                && liveDetected?.projectId == "proj-agy240"
                && liveDetected?.storageDisplayPath == "Antigravity IDE (Loopback RPC)",
              "[AGY 2.40] Live loopback RPC overrides frozen state.vscdb")

        // 1C. When IDE is offline & credential-user-scope is newer than state.vscdb, frozen SQLite is suppressed
        let offlineDetection = await AntigravityAccountSwitcher.detectActiveAccountLive(
            homeDirectory: staleHome.path,
            probeLiveSession: { nil }
        )
        check(offlineDetection == nil && AntigravityAccountSwitcher.detectActiveAccount(homeDirectory: staleHome.path) == nil,
              "[AGY 2.40] Stale state.vscdb is suppressed when credential-user-scope is newer")

        // 1D. Antigravity 2.40.0 Keychain unified scoped storage (`gemini/antigravity-unified`) selects matching scope
        let appStorageURL = appSupportDir.appendingPathComponent("app_storage.json")
        try Data(#"{"agy.onboarding.lastLoginUsername":"fake-app-storage@gmail.com"}"#.utf8).write(to: appStorageURL)
        let unifiedPayload: [String: Any] = [
            "scopes": [
                "uother00000000000": [
                    "id_token_email": "other-scope@gmail.com",
                    "token": ["access_token": "ya29.other", "refresh_token": "1//other"]
                ],
                "uf600730ffe8561f3": [
                    "id_token_email": "tranthaiduong196@gmail.com",
                    "project_id": "proj-agy240",
                    "token": ["access_token": "ya29.unified", "refresh_token": "1//unified"]
                ]
            ]
        ]
        let unifiedData = try JSONSerialization.data(withJSONObject: unifiedPayload)
        let unifiedPath = AntigravityAccountSwitcher.testUnifiedKeyringFilePath(homeDirectory: staleHome.path)
        try fm.createDirectory(at: URL(fileURLWithPath: unifiedPath).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(AntigravityAccountSwitcher.encodeKeyringSecret(unifiedData).utf8).write(to: URL(fileURLWithPath: unifiedPath))
        let unifiedOffline = await AntigravityAccountSwitcher.detectActiveAccountLive(
            homeDirectory: staleHome.path,
            probeLiveSession: { nil }
        )
        check(unifiedOffline?.account.email == "tranthaiduong196@gmail.com"
                && unifiedOffline?.projectId == "proj-agy240"
                && unifiedOffline?.storageDisplayPath == "Keychain (gemini/antigravity-unified)",
              "[AGY 2.40] Scoped antigravity-unified Keychain selects matching credential-user-scope and ignores app_storage.json (#6949)")

        // 1E. Multi-scope Keychain with unknown/missing scope fails closed instead of guessing wrong account
        let ambiguousHome = tempRoot.appendingPathComponent("ambiguous-home", isDirectory: true)
        let ambiguousUnified = AntigravityAccountSwitcher.testUnifiedKeyringFilePath(homeDirectory: ambiguousHome.path)
        try fm.createDirectory(at: URL(fileURLWithPath: ambiguousUnified).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(AntigravityAccountSwitcher.encodeKeyringSecret(unifiedData).utf8).write(to: URL(fileURLWithPath: ambiguousUnified))
        check(AntigravityAccountSwitcher.detectActiveAccount(homeDirectory: ambiguousHome.path) == nil,
              "[AGY 2.40] Ambiguous multi-scope Keychain without credential-user-scope fails closed")

        // 1F. Legacy Antigravity 1.x without credential-user-scope still falls back to state.vscdb
        let legacyHome = tempRoot.appendingPathComponent("legacy-1x-home", isDirectory: true)
        let legacyGS = legacyHome.appendingPathComponent("Library/Application Support/Antigravity/User/globalStorage", isDirectory: true)
        try fm.createDirectory(at: legacyGS, withIntermediateDirectories: true)
        try seedLegacyDB(at: legacyGS.appendingPathComponent("state.vscdb"), email: "legacy1x@gmail.com", apiKey: "ya29.legacy1x", refreshToken: "1//legacy1x")
        check(AntigravityAccountSwitcher.detectActiveAccount(homeDirectory: legacyHome.path)?.email == "legacy1x@gmail.com",
              "[AGY 1.x] Legacy state.vscdb detection remains intact when credential-user-scope is absent")

        // 1G. discoverAntigravityCandidatesAsync + tokenless stageAntigravityIDECandidate from live loopback RPC (#11021)
        let discoveryHome = tempRoot.appendingPathComponent("discovery-rpc-only", isDirectory: true)
        try fm.createDirectory(at: discoveryHome, withIntermediateDirectories: true)
        let candidates = await ProviderAuthManager.discoverAntigravityCandidatesAsync(
            homeDirectory: discoveryHome.path,
            probeLiveSession: { liveInfo }
        )
        check(candidates.count == 1
                && candidates[0].title == "tranthaiduong196@gmail.com"
                && candidates[0].sourceIdentifier == "antigravity-ide:tranthaiduong196@gmail.com"
                && candidates[0].workspaceId == "proj-agy240",
              "[AGY 2.40] discoverAntigravityCandidatesAsync discovers active IDE account via loopback RPC")

        let stageRoot = tempRoot.appendingPathComponent("stage-root", isDirectory: true)
        let staged = try ProviderAuthManager.stageAntigravityIDECandidate(
            expectedSourceIdentifier: candidates[0].sourceIdentifier,
            liveSessionOverride: liveInfo,
            expectedWorkspaceId: candidates[0].workspaceId,
            homeDirectory: discoveryHome.path,
            stagingRootOverride: stageRoot
        )
        let stagedJSON = try JSONSerialization.jsonObject(with: try Data(contentsOf: staged.fileURL)) as? [String: Any]
        check(stagedJSON?["local_only"] as? Bool == true
                && stagedJSON?["auth_mode"] as? String == "local_loopback_only"
                && stagedJSON?["email"] as? String == "tranthaiduong196@gmail.com"
                && stagedJSON?["project_id"] as? String == "proj-agy240"
                && stagedJSON?["access_token"] == nil
                && stagedJSON?["refresh_token"] == nil
                && stagedJSON?["id_token"] == nil,
              "[AGY 2.40] Live loopback staging persists zero OAuth tokens (#11021)")

        // MARK: 2. Menu Bar 5h·Weekly Split Formatter (EN / VI / ZH)
        let agyEN = [
            QuotaWindow(label: "Gemini · 5h", remainingPercent: 46, usedPercent: 54, value: "46%", note: "", resetAt: nil),
            QuotaWindow(label: "Gemini · Weekly", remainingPercent: 32, usedPercent: 68, value: "32%", note: "", resetAt: nil),
            QuotaWindow(label: "Claude + GPT · 5h", remainingPercent: 100, usedPercent: 0, value: "100%", note: "", resetAt: nil),
            QuotaWindow(label: "Claude + GPT · Weekly", remainingPercent: 59, usedPercent: 41, value: "59%", note: "", resetAt: nil)
        ]
        let agyVI = [
            QuotaWindow(label: "Gemini · 5 giờ", remainingPercent: 46, usedPercent: 54, value: "46%", note: "", resetAt: nil),
            QuotaWindow(label: "Gemini · Hàng tuần", remainingPercent: 32, usedPercent: 68, value: "32%", note: "", resetAt: nil),
            QuotaWindow(label: "Claude + GPT · 5 giờ", remainingPercent: 100, usedPercent: 0, value: "100%", note: "", resetAt: nil),
            QuotaWindow(label: "Claude + GPT · Hàng tuần", remainingPercent: 59, usedPercent: 41, value: "59%", note: "", resetAt: nil)
        ]
        let agyZH = [
            QuotaWindow(label: "Gemini · 5小时", remainingPercent: 46, usedPercent: 54, value: "46%", note: "", resetAt: nil),
            QuotaWindow(label: "Gemini · 周限", remainingPercent: 32, usedPercent: 68, value: "32%", note: "", resetAt: nil),
            QuotaWindow(label: "Claude + GPT · 5小时", remainingPercent: 100, usedPercent: 0, value: "100%", note: "", resetAt: nil),
            QuotaWindow(label: "Claude + GPT · 周限", remainingPercent: 59, usedPercent: 41, value: "59%", note: "", resetAt: nil)
        ]
        for (lang, wins) in [("EN", agyEN), ("VI", agyVI), ("ZH", agyZH)] {
            let text = MenuBarQuotaFormatter.plainText(
                segments: MenuBarQuotaFormatter.segments(
                    providerId: "antigravity",
                    windows: wins,
                    fallbackRemainingPercent: 32,
                    format: .windowSplit
                )
            )
            check(text == "G 46%·32% / C 100%·59%", "[MenuBar] \(lang) Antigravity split formats as 'G 46%·32% / C 100%·59%' (got: \(text))")
        }

        let agyLowest = MenuBarQuotaFormatter.plainText(
            segments: MenuBarQuotaFormatter.segments(
                providerId: "antigravity",
                windows: agyEN,
                fallbackRemainingPercent: 32,
                format: .lowestPercent
            )
        )
        check(agyLowest == "32%", "[MenuBar] .lowestPercent shows 32%")
        let argonWeekly = QuotaWindow(label: "Gemini 4 Argon · Weekly", remainingPercent: 0.08, usedPercent: 99.92, value: "0.08%", note: "", resetAt: nil)
        let agyLowestWithArgon = MenuBarQuotaFormatter.plainText(
            segments: MenuBarQuotaFormatter.segments(
                providerId: "antigravity",
                windows: agyEN + [argonWeekly],
                fallbackRemainingPercent: 32,
                format: .lowestPercent
            )
        )
        check(agyLowestWithArgon == "32%", "[MenuBar] Antigravity Lowest % ignores exhausted Argon (got: \(agyLowestWithArgon))")

        let codexEN = [
            QuotaWindow(label: "5h Window", remainingPercent: 67, usedPercent: 33, value: "67%", note: "", resetAt: nil),
            QuotaWindow(label: "Weekly Window", remainingPercent: 73, usedPercent: 27, value: "73%", note: "", resetAt: nil)
        ]
        let codexVI = [
            QuotaWindow(label: "Cửa sổ 5 giờ", remainingPercent: 67, usedPercent: 33, value: "67%", note: "", resetAt: nil),
            QuotaWindow(label: "Cửa sổ 7 ngày", remainingPercent: 73, usedPercent: 27, value: "73%", note: "", resetAt: nil)
        ]
        let codexZH = [
            QuotaWindow(label: "5 小时", remainingPercent: 67, usedPercent: 33, value: "67%", note: "", resetAt: nil),
            QuotaWindow(label: "7 天", remainingPercent: 73, usedPercent: 27, value: "73%", note: "", resetAt: nil)
        ]
        for (lang, wins) in [("EN", codexEN), ("VI", codexVI), ("ZH", codexZH)] {
            let text = MenuBarQuotaFormatter.plainText(
                segments: MenuBarQuotaFormatter.segments(
                    providerId: "codex",
                    windows: wins,
                    fallbackRemainingPercent: 67,
                    format: .windowSplit
                )
            )
            check(text == "67%·73%", "[MenuBar] \(lang) Codex split formats as '67%·73%' (got: \(text))")
        }

        let spark5h = QuotaWindow(label: "GPT-5.3-Codex-Spark · 5h", remainingPercent: 0, usedPercent: 100, value: "0%", note: "", resetAt: nil)
        let codexLowestWithSpark = MenuBarQuotaFormatter.plainText(
            segments: MenuBarQuotaFormatter.segments(
                providerId: "codex",
                windows: codexEN + [spark5h],
                fallbackRemainingPercent: 67,
                format: .lowestPercent
            )
        )
        check(codexLowestWithSpark == "67%", "[MenuBar] Codex Lowest % ignores exhausted Spark (got: \(codexLowestWithSpark))")

        for (lang, wins, sparkLabel) in [
            ("EN", codexEN, spark5h.label),
            ("VI", codexVI, "GPT-5.3-Codex-Spark · 5 giờ"),
            ("ZH", codexZH, "GPT-5.3-Codex-Spark · 5小时")
        ] {
            let localizedSpark = QuotaWindow(label: sparkLabel, remainingPercent: 0, usedPercent: 100, value: "0%", note: "", resetAt: nil)
            let text = MenuBarQuotaFormatter.plainText(
                segments: MenuBarQuotaFormatter.segments(
                    providerId: "codex",
                    windows: [wins[1], localizedSpark],
                    fallbackRemainingPercent: 73,
                    format: .windowSplit
                )
            )
            check(text == "73%", "[MenuBar] \(lang) Codex weekly-only split does not use Spark as the 5h window (got: \(text))")
        }

        // MARK: 3. Sidebar Retirement + Lean V2 + Cost Hiding
        check(!SidebarNavigation.primaryTop.contains(where: { $0.section == .apiProviders }),
              "[LeanCut] API Providers removed from SidebarNavigation.primaryTop")
        check(!SidebarNavigation.isVisible(.apiProviders, hidden: []),
              "[LeanCut] SidebarNavigation.isVisible(.apiProviders) returns false")
        let leanHidden = PersonalLeanV2Probe.personalLeanV2DefaultHiddenSections
        let visibleSections = SidebarNavigation.all.filter { SidebarNavigation.isVisible($0.section, hidden: leanHidden) }.map(\.section)
        check(Set(visibleSections) == Set([.dashboard, .providerAccounts, .codexLocalManagement, .antigravityManagement, .settings]),
              "[LeanCut] Personal Lean V2 leaves exactly Dashboard, Subscriptions, Local Codex/Antigravity, Settings (got: \(visibleSections))")
        check(AgentVisibility.isProviderHidden("codex-cost", hidden: [AppSection.costTracking.rawValue])
                && AgentVisibility.isProviderHidden("antigravity-cost", hidden: [AppSection.costTracking.rawValue])
                && !AgentVisibility.isProviderHidden("codex-cost", hidden: [])
                && !AgentVisibility.isProviderHidden("codex", hidden: [AppSection.codexProxyManagement.rawValue, AppSection.costTracking.rawValue]),
              "[LeanCut] Hidden costTracking skips cost providers while keeping Codex local quota visible")

        // MARK: 4. Antigravity Deterministic Card Window Order
        let scrambled = [
            QuotaWindow(label: "Claude + GPT · Hàng tuần", remainingPercent: 59, usedPercent: 41, value: "59%", note: "", resetAt: nil),
            QuotaWindow(label: "Gemini · Hàng tuần", remainingPercent: 32, usedPercent: 68, value: "32%", note: "", resetAt: nil),
            QuotaWindow(label: "Claude + GPT · 5 giờ", remainingPercent: 100, usedPercent: 0, value: "100%", note: "", resetAt: nil),
            QuotaWindow(label: "Gemini · 5 giờ", remainingPercent: 46, usedPercent: 54, value: "46%", note: "", resetAt: nil)
        ]
        let sorted = WindowOrderProbe.orderedWindows(scrambled, providerId: "antigravity")
        check(sorted.map(\.label) == ["Gemini · 5 giờ", "Gemini · Hàng tuần", "Claude + GPT · 5 giờ", "Claude + GPT · Hàng tuần"],
              "[UI] Antigravity 2x2 grid order normalized to Gemini 5h/Weekly then Claude+GPT 5h/Weekly")

        // MARK: 5. Codex Round 1 & Round 2 Regressions (#1–#5)
        // 5.1 (R1 #1 + R2 #5) Real extracted ProxyViewModel persistence guards
        let coldSuite = "aiusage.cold-stats-\(UUID().uuidString)"
        var seededStats = ProxyStatistics.empty
        seededStats.totalRequests = 42
        let seedDefaults = UserDefaults(suiteName: coldSuite)!
        seedDefaults.removePersistentDomain(forName: coldSuite)
        seedDefaults.set(try JSONEncoder().encode(["node-a": seededStats]), forKey: DefaultsKey.proxyStatistics)

        let coldBootFlush = ColdProxyStatsHarness(suiteName: coldSuite)
        coldBootFlush.defaults.set(try JSONEncoder().encode(["node-a": seededStats]), forKey: DefaultsKey.proxyStatistics)
        await coldBootFlush.flushPersistenceAsync()
        let afterColdFlush = try? JSONDecoder().decode([String: ProxyStatistics].self, from: coldBootFlush.defaults.data(forKey: DefaultsKey.proxyStatistics) ?? Data())
        check(afterColdFlush?["node-a"]?.totalRequests == 42,
              "[R1 #1 / R2 #5] Cold flushPersistenceAsync preserves existing 42 saved proxy requests")
        coldBootFlush.addConfiguration(ProxyConfiguration(id: "node-b"))
        ProxyPersistence.queue.sync {}
        let afterColdAdd = try? JSONDecoder().decode([String: ProxyStatistics].self, from: coldBootFlush.defaults.data(forKey: DefaultsKey.proxyStatistics) ?? Data())
        check(afterColdAdd?["node-a"]?.totalRequests == 42 && afterColdAdd?["node-b"]?.totalRequests == 0,
              "[R1 #1 / R2 #5] Cold addConfiguration preserves node-a (42) and adds node-b")

        let coldBootProfile = ColdProxyStatsHarness(suiteName: coldSuite)
        coldBootProfile.defaults.set(try JSONEncoder().encode(["node-a": seededStats]), forKey: DefaultsKey.proxyStatistics)
        coldBootProfile.addProfile(NodeProfile.fromLegacyConfiguration(ProxyConfiguration(id: "node-c")))
        ProxyPersistence.queue.sync {}
        let afterColdProf = try? JSONDecoder().decode([String: ProxyStatistics].self, from: coldBootProfile.defaults.data(forKey: DefaultsKey.proxyStatistics) ?? Data())
        check(afterColdProf?["node-a"]?.totalRequests == 42 && afterColdProf?["node-c"]?.totalRequests == 0,
              "[R2 #5] Cold addProfile loads before mutating and preserves node-a (42)")
        coldBootProfile.defaults.removePersistentDomain(forName: coldSuite)

        // 5.2 (R1 #2 + R2 #1) Real Connect flow with summary-only project resolution, nil consumer, drift & unavailable guards
        ProviderManagedImportStore.customRoot = tempRoot.appendingPathComponent("managed-store-r2", isDirectory: true)
        let connectHome = tempRoot.appendingPathComponent("connect-home-r2", isDirectory: true)
        try fm.createDirectory(at: connectHome, withIntermediateDirectories: true)
        ProbeFixture.homePath = connectHome.path

        func makeReader(
            statusProject: String? = nil,
            summaryResult: (@Sendable () -> (email: String?, projectId: String?)?)? = nil
        ) -> AntigravityLocalQuotaReader {
            AntigravityLocalQuotaReader(
                listProcesses: { [.init(pid: 99, csrfToken: "tok-r2", preferredPorts: [19999])] },
                listPorts: { _ in [] },
                callRPC: { _, method, _, _ in
                    if method.hasSuffix("GetUserStatus") {
                        var userStatus: [String: Any] = [
                            "email": "summary-user@example.invalid",
                            "userTier": ["id": "g1-pro-tier", "name": "Google AI Pro"]
                        ]
                        if let statusProject {
                            userStatus["cloudaicompanionProject"] = statusProject
                        }
                        return ["userStatus": userStatus]
                    }
                    guard let res = summaryResult?() else { return nil }
                    var payload: [String: Any] = [
                        "groups": [["displayName": "Gemini", "buckets": [["bucketId": "g-5h", "remainingFraction": 0.72, "resetTime": "2027-01-01T00:00:00Z"]]]]
                    ]
                    if let email = res.email { payload["email"] = email }
                    if let proj = res.projectId { payload["cloudaicompanionProject"] = proj }
                    return ["response": payload]
                }
            )
        }

        // Control: status already has project -> zero summary reads
        final class Counter: @unchecked Sendable { var value = 0 }
        let statusSummaryCounter = Counter()
        let statusProjectReader = AntigravityLocalQuotaReader(
            listProcesses: { [.init(pid: 98, csrfToken: "tok-s", preferredPorts: [19998])] },
            listPorts: { _ in [] },
            callRPC: { _, method, _, _ in
                if method.hasSuffix("GetUserStatus") {
                    return ["userStatus": ["email": "summary-user@example.invalid", "cloudaicompanionProject": "Status-Proj"]]
                }
                statusSummaryCounter.value += 1
                return nil
            }
        )
        let statusSession = await AntigravityProvider(homeDirectory: connectHome.path, localQuotaReader: statusProjectReader)
            .probeLocalActiveSession(allowCached: false, resolveSummaryProject: true)
        check(statusSession?.projectId == "Status-Proj" && statusSession?.isWorkspaceVerified == true && statusSummaryCounter.value == 0,
              "[R2 #1/#3] Status with concrete project skips extra RetrieveUserQuotaSummary RPC")

        // Summary-only stable A binds workspaceId, candidate ID & detail at discovery and succeeds Connect
        let readerSummaryA = makeReader(statusProject: nil) { ("summary-user@example.invalid", "Summary-Proj-A") }
        ProbeFixture.agyProvider = AntigravityProvider(homeDirectory: connectHome.path, localQuotaReader: readerSummaryA)
        let summaryCandidatesA = await ProviderAuthManager.discoverAntigravityCandidatesAsync(
            homeDirectory: connectHome.path,
            probeLiveSession: {
                await ProbeFixture.agyProvider!.probeLocalActiveSession(allowCached: false, resolveSummaryProject: true)
            }
        )
        check(summaryCandidatesA.count == 1
                && summaryCandidatesA[0].workspaceId == "summary-proj-a"
                && summaryCandidatesA[0].id.contains("#summary-proj-a")
                && summaryCandidatesA[0].detail.contains("Summary-Proj-A"),
              "[R2 #1] Summary-only discovery binds Summary-Proj-A onto candidate ID, workspaceId & detail")

        let (credSummaryA, usageSummaryA) = try await ProviderAuthManager.authenticateCandidate(
            summaryCandidatesA[0],
            localOnly: true,
            allowLocalMetadataFallback: true
        )
        let importedDir = try ProviderManagedImportStore.managedImportsRootDirectory().appendingPathComponent("antigravity")
        let filesAfterA = (try? fm.contentsOfDirectory(atPath: importedDir.path)) ?? []
        check(credSummaryA.metadata["projectId"] == "summary-proj-a"
                && (usageSummaryA.extra["projectId"]?.value as? String)?.lowercased() == "summary-proj-a"
                && filesAfterA.count == 1,
              "[R2 #1] Stable summary-only A Connect records matching metadata & usage with 1 managed file")

        // Summary-only A -> B drift before staging (with UI flags localOnly:true, allowLocalMetadataFallback:true)
        ProbeFixture.agyProvider = AntigravityProvider(
            homeDirectory: connectHome.path,
            localQuotaReader: makeReader(statusProject: nil) { ("summary-user@example.invalid", "Summary-Proj-B") }
        )
        var summaryDriftRejected = false
        do {
            _ = try await ProviderAuthManager.authenticateCandidate(
                summaryCandidatesA[0],
                localOnly: true,
                allowLocalMetadataFallback: true
            )
        } catch let err as ProviderError where err.code == "candidate_changed" {
            summaryDriftRejected = true
        }
        // Summary-only A -> unavailable summary (nil) before Connect
        ProbeFixture.agyProvider = AntigravityProvider(
            homeDirectory: connectHome.path,
            localQuotaReader: makeReader(statusProject: nil) { nil }
        )
        var summaryUnavailableRejected = false
        do {
            _ = try await ProviderAuthManager.authenticateCandidate(
                summaryCandidatesA[0],
                localOnly: true,
                allowLocalMetadataFallback: true
            )
        } catch let err as ProviderError where err.code == "candidate_changed" {
            summaryUnavailableRejected = true
        }
        let filesAfterDrifts = (try? fm.contentsOfDirectory(atPath: importedDir.path)) ?? []
        let stagingAfterDrifts = (try? fm.contentsOfDirectory(atPath: try ProviderManagedImportStore.stagingRootDirectory().path)) ?? []
        check(summaryDriftRejected && summaryUnavailableRejected
                && filesAfterDrifts.count == filesAfterA.count && stagingAfterDrifts.isEmpty,
              "[R2 #1] Summary A->B drift and A->unavailable reject with candidate_changed and zero extra staged/imported files")

        // Genuine nil-project consumer succeeds; mid-flight drift nil -> Summary-Proj-B rejects
        ProbeFixture.agyProvider = AntigravityProvider(
            homeDirectory: connectHome.path,
            localQuotaReader: makeReader(statusProject: nil) { ("summary-user@example.invalid", "aicode-consumers") }
        )
        let nilConsumerCands = await ProviderAuthManager.discoverAntigravityCandidatesAsync(
            homeDirectory: connectHome.path,
            probeLiveSession: {
                await ProbeFixture.agyProvider!.probeLocalActiveSession(allowCached: false, resolveSummaryProject: true)
            }
        )
        check(nilConsumerCands.count == 1 && nilConsumerCands[0].workspaceId == nil,
              "[R2 #1] Verified project-less consumer discovers with nil workspaceId")
        let (credNilConsumer, _) = try await ProviderAuthManager.authenticateCandidate(
            nilConsumerCands[0],
            localOnly: true,
            allowLocalMetadataFallback: true
        )
        let filesAfterNil = (try? fm.contentsOfDirectory(atPath: importedDir.path)) ?? []
        check(credNilConsumer.metadata["projectId"] == nil && filesAfterNil.count == 2,
              "[R2 #1] Genuine nil-project consumer connects with nil projectId")

        // Mid-flight drift between staging and validate: staging sees nil consumer, second call (validate) sees Summary-Proj-B
        let flipCallCounter = Counter()
        let flipNilToBReader = AntigravityLocalQuotaReader(
            listProcesses: { [.init(pid: 97, csrfToken: "tok-f", preferredPorts: [19997])] },
            listPorts: { _ in [] },
            callRPC: { _, method, _, _ in
                if method.hasSuffix("GetUserStatus") {
                    return ["userStatus": ["email": "summary-user@example.invalid"]]
                }
                flipCallCounter.value += 1
                let proj: String? = flipCallCounter.value == 1 ? nil : "Summary-Proj-B"
                var payload: [String: Any] = [
                    "email": "summary-user@example.invalid",
                    "groups": [["displayName": "Gemini", "buckets": [["bucketId": "g-5h", "remainingFraction": 0.72, "resetTime": "2027-01-01T00:00:00Z"]]]]
                ]
                if let proj { payload["cloudaicompanionProject"] = proj }
                return ["response": payload]
            }
        )
        ProbeFixture.agyProvider = AntigravityProvider(homeDirectory: connectHome.path, localQuotaReader: flipNilToBReader)
        var nilToBValidateRejected = false
        do {
            _ = try await ProviderAuthManager.authenticateCandidate(
                nilConsumerCands[0],
                localOnly: true,
                allowLocalMetadataFallback: true
            )
        } catch let err as ProviderError where err.code == "candidate_changed" {
            nilToBValidateRejected = true
        }
        // Unavailable summary at discovery returns empty instead of mislabeling nil consumer
        ProbeFixture.agyProvider = AntigravityProvider(
            homeDirectory: connectHome.path,
            localQuotaReader: makeReader(statusProject: nil) { nil }
        )
        let unavailableDiscovery = await ProviderAuthManager.discoverAntigravityCandidatesAsync(
            homeDirectory: connectHome.path,
            probeLiveSession: {
                await ProbeFixture.agyProvider!.probeLocalActiveSession(allowCached: false, resolveSummaryProject: true)
            }
        )
        let filesAfterNilDrift = (try? fm.contentsOfDirectory(atPath: importedDir.path)) ?? []
        check(nilToBValidateRejected && unavailableDiscovery.isEmpty && filesAfterNilDrift.count == filesAfterNil.count,
              "[R2 #1] Mid-connect nil->B drift cleans copy & rejects; unavailable summary is never treated as nil consumer")

        let rpcSessionA = AntigravityProvider.LocalActiveSessionInfo(
            email: "tranthaiduong196@gmail.com",
            tierId: "g1-pro-tier",
            tierName: "Google AI Pro",
            projectId: "proj-agy240"
        )
        let rpcHome = tempRoot.appendingPathComponent("rpc-drift-home", isDirectory: true)
        let rpcUnified = AntigravityAccountSwitcher.testUnifiedKeyringFilePath(homeDirectory: rpcHome.path)
        try fm.createDirectory(at: URL(fileURLWithPath: rpcUnified).deletingLastPathComponent(), withIntermediateDirectories: true)
        let rpcScopeDir = rpcHome.appendingPathComponent("Library/Application Support/Antigravity", isDirectory: true)
        try fm.createDirectory(at: rpcScopeDir, withIntermediateDirectories: true)
        try Data("uf600730ffe8561f3\n".utf8).write(to: rpcScopeDir.appendingPathComponent("credential-user-scope"))
        try Data(AntigravityAccountSwitcher.encodeKeyringSecret(unifiedData).utf8).write(to: URL(fileURLWithPath: rpcUnified))
        let driftStageRoot = tempRoot.appendingPathComponent("rpc-drift-stage", isDirectory: true)
        var unverifiedLiveRejected = false
        do {
            _ = try ProviderAuthManager.stageAntigravityIDECandidate(
                expectedSourceIdentifier: "antigravity-ide:summary-user@example.invalid",
                liveSessionOverride: AntigravityProvider.LocalActiveSessionInfo(
                    email: "summary-user@example.invalid",
                    projectId: nil,
                    isWorkspaceVerified: false
                ),
                requiresLiveSessionVerification: true,
                expectedWorkspaceId: nil,
                homeDirectory: rpcHome.path,
                stagingRootOverride: driftStageRoot
            )
        } catch let err as ProviderError where err.code == "candidate_changed" {
            unverifiedLiveRejected = true
        }
        check(unverifiedLiveRejected && !fm.fileExists(atPath: driftStageRoot.path),
              "[R2 #1] stageAntigravityIDECandidate rejects unverified nil proof with zero staged files")

        // Preserve storage-only candidate discovery when live IDE is offline
        let storageOnlyCands = await ProviderAuthManager.discoverAntigravityCandidatesAsync(
            homeDirectory: rpcHome.path,
            probeLiveSession: { nil }
        )
        check(storageOnlyCands.count == 1
                && storageOnlyCands[0].title == "tranthaiduong196@gmail.com"
                && !storageOnlyCands[0].requiresLiveSessionVerification,
              "[R2 #1] Offline IDE preserves storage-only discovery contract")

        // 5.3 (R1 #3 + R2 #2) Unified scope precedence beats newer legacy Keychain, touched standalone, and malformed legacy Keychain
        let precHome = tempRoot.appendingPathComponent("unified-precedence-home", isDirectory: true)
        let precAppSupport = precHome.appendingPathComponent("Library/Application Support/Antigravity", isDirectory: true)
        try fm.createDirectory(at: precAppSupport, withIntermediateDirectories: true)
        try Data("uf600730ffe8561f3\n".utf8).write(to: precAppSupport.appendingPathComponent("credential-user-scope"))
        let precUnified = AntigravityAccountSwitcher.testUnifiedKeyringFilePath(homeDirectory: precHome.path)
        try fm.createDirectory(at: URL(fileURLWithPath: precUnified).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(AntigravityAccountSwitcher.encodeKeyringSecret(unifiedData).utf8).write(to: URL(fileURLWithPath: precUnified))
        try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -86_400)], ofItemAtPath: precUnified)

        // (a) Newer flat legacy Keychain belonging to A
        let legacyAPayload: [String: Any] = [
            "email": "legacy-a@example.invalid",
            "project_id": "proj-legacy-a",
            "token": ["access_token": "ya29.legacyA", "refresh_token": "1//legacyA"]
        ]
        let precLegacy = AntigravityAccountSwitcher.testKeyringFilePath(homeDirectory: precHome.path)
        try Data(AntigravityAccountSwitcher.encodeKeyringSecret(try JSONSerialization.data(withJSONObject: legacyAPayload)).utf8)
            .write(to: URL(fileURLWithPath: precLegacy))
        try fm.setAttributes([.modificationDate: Date()], ofItemAtPath: precLegacy)
        check(AntigravityAccountSwitcher.detectActiveAccount(homeDirectory: precHome.path)?.email == "tranthaiduong196@gmail.com"
                && ProviderAuthManager.antigravityCandidates(homeDirectory: precHome.path).first?.title == "tranthaiduong196@gmail.com",
              "[R2 #2] Valid unified scope B beats newer flat legacy Keychain A")

        // (b) Malformed legacy Keychain must NOT veto valid unified scope B
        try Data("not-valid-keyring-json".utf8).write(to: URL(fileURLWithPath: precLegacy))
        check(AntigravityAccountSwitcher.detectActiveAccount(homeDirectory: precHome.path)?.email == "tranthaiduong196@gmail.com"
                && ProviderAuthManager.antigravityCandidates(homeDirectory: precHome.path).first?.title == "tranthaiduong196@gmail.com",
              "[R2 #2] Malformed legacy Keychain never vetoes valid unified scope B")
        try? fm.removeItem(atPath: precLegacy)

        // (c) Newer / timestamp-touched standalone token belonging to A
        let precStandalone = precHome.appendingPathComponent(".gemini/jetski-standalone-oauth-token")
        try fm.createDirectory(at: precStandalone.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: legacyAPayload).write(to: precStandalone)
        try fm.setAttributes([.modificationDate: Date().addingTimeInterval(600)], ofItemAtPath: precStandalone.path)
        check(AntigravityAccountSwitcher.detectActiveAccount(homeDirectory: precHome.path)?.email == "tranthaiduong196@gmail.com"
                && ProviderAuthManager.antigravityCandidates(homeDirectory: precHome.path).first?.title == "tranthaiduong196@gmail.com",
              "[R2 #2] Valid unified scope B beats newer/timestamp-touched standalone token A")

        // (d) Live RPC still overrides valid unified store B
        let liveOverPrec = await AntigravityAccountSwitcher.detectActiveAccountLive(homeDirectory: precHome.path, probeLiveSession: { rpcSessionA })
        check(liveOverPrec?.account.email == "tranthaiduong196@gmail.com"
                && liveOverPrec?.storageDisplayPath == "Antigravity IDE (Loopback RPC)",
              "[R2 #2] Live loopback RPC overrides valid unified storage")

        // (e) Legacy-only control without unified Keychain: newer mtime wins between legacy Keychain and standalone
        let legacyOnlyHome = tempRoot.appendingPathComponent("legacy-only-mtime-home", isDirectory: true)
        let loKeyring = AntigravityAccountSwitcher.testKeyringFilePath(homeDirectory: legacyOnlyHome.path)
        try fm.createDirectory(at: URL(fileURLWithPath: loKeyring).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(AntigravityAccountSwitcher.encodeKeyringSecret(try JSONSerialization.data(withJSONObject: legacyAPayload)).utf8)
            .write(to: URL(fileURLWithPath: loKeyring))
        try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: loKeyring)
        let loStandalone = legacyOnlyHome.appendingPathComponent(".gemini/jetski-standalone-oauth-token")
        try fm.createDirectory(at: loStandalone.deletingLastPathComponent(), withIntermediateDirectories: true)
        let standaloneBPayload: [String: Any] = ["email": "standalone-b@example.invalid", "token": ["access_token": "ya29.sb", "refresh_token": "1//sb"]]
        try JSONSerialization.data(withJSONObject: standaloneBPayload).write(to: loStandalone)
        try fm.setAttributes([.modificationDate: Date()], ofItemAtPath: loStandalone.path)
        check(AntigravityAccountSwitcher.detectActiveAccount(homeDirectory: legacyOnlyHome.path)?.email == "standalone-b@example.invalid",
              "[R2 #2] Legacy-only control preserves newer mtime ordering between legacy Keychain and standalone")

        // (f) Conflict stop: ambiguous unified Keychain beside old DB + WAL never revives SQLite
        let mixedHomeA = tempRoot.appendingPathComponent("mixed-no-selector", isDirectory: true)
        let mixedGSA = mixedHomeA.appendingPathComponent("Library/Application Support/Antigravity/User/globalStorage", isDirectory: true)
        try fm.createDirectory(at: mixedGSA, withIntermediateDirectories: true)
        try seedLegacyDB(at: mixedGSA.appendingPathComponent("state.vscdb"), email: "stale-sqlite@gmail.com", apiKey: "ya29.old", refreshToken: "1//old")
        let mixedKeyA = AntigravityAccountSwitcher.testUnifiedKeyringFilePath(homeDirectory: mixedHomeA.path)
        try fm.createDirectory(at: URL(fileURLWithPath: mixedKeyA).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(AntigravityAccountSwitcher.encodeKeyringSecret(unifiedData).utf8).write(to: URL(fileURLWithPath: mixedKeyA))
        check(AntigravityAccountSwitcher.detectActiveAccount(homeDirectory: mixedHomeA.path) == nil
                && ProviderAuthManager.antigravityCandidates(homeDirectory: mixedHomeA.path).isEmpty,
              "[R1 #3] Two unified scopes without selector beside old SQLite DB fails closed (0 candidates)")

        let mixedHomeB = tempRoot.appendingPathComponent("mixed-mismatch-wal", isDirectory: true)
        let mixedGSB = mixedHomeB.appendingPathComponent("Library/Application Support/Antigravity/User/globalStorage", isDirectory: true)
        try fm.createDirectory(at: mixedGSB, withIntermediateDirectories: true)
        let mixedDBB = mixedGSB.appendingPathComponent("state.vscdb")
        try seedLegacyDB(at: mixedDBB, email: "stale-sqlite-b@gmail.com", apiKey: "ya29.oldb", refreshToken: "1//oldb")
        let mixedScopeB = mixedHomeB.appendingPathComponent("Library/Application Support/Antigravity/credential-user-scope")
        try Data("unotmatching0000\n".utf8).write(to: mixedScopeB)
        let mixedKeyB = AntigravityAccountSwitcher.testUnifiedKeyringFilePath(homeDirectory: mixedHomeB.path)
        try fm.createDirectory(at: URL(fileURLWithPath: mixedKeyB).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(AntigravityAccountSwitcher.encodeKeyringSecret(unifiedData).utf8).write(to: URL(fileURLWithPath: mixedKeyB))
        let walB = URL(fileURLWithPath: mixedDBB.path + "-wal")
        try Data("wal".utf8).write(to: walB)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -600)], ofItemAtPath: mixedScopeB.path)
        try fm.setAttributes([.modificationDate: Date()], ofItemAtPath: walB.path)
        let liveOverMixed = await AntigravityAccountSwitcher.detectActiveAccountLive(homeDirectory: mixedHomeB.path, probeLiveSession: { liveInfo })
        check(AntigravityAccountSwitcher.detectActiveAccount(homeDirectory: mixedHomeB.path) == nil
                && liveOverMixed?.account.email == "tranthaiduong196@gmail.com",
              "[R1 #3] Mismatched selector + newer DB/WAL fails closed offline while valid live RPC still wins")

        // 5.3b (R3 #1) Identity-selector mismatch & mixed-shape storage conflicts
        let jwtA = makeSyntheticJWT(sub: "sub-r3-alpha", email: "r3-user-a@example.invalid")
        let jwtB = makeSyntheticJWT(sub: "sub-r3-beta", email: "r3-user-b@example.invalid")
        let scopeA = AntigravityAccountSwitcher.computeUserScope(fromIDToken: jwtA)!
        let scopeB = AntigravityAccountSwitcher.computeUserScope(fromIDToken: jwtB)!
        check(scopeA != scopeB, "[R3 #1] Distinct synthetic subjects produce distinct user scopes")

        func makeTokenRecord(email: String, idToken: String, projectId: String, suffix: String) -> [String: Any] {
            [
                "id_token_email": email,
                "id_token": idToken,
                "project_id": projectId,
                "token": [
                    "access_token": "ya29.\(suffix)",
                    "refresh_token": "1//\(suffix)"
                ]
            ]
        }

        let recordA = makeTokenRecord(email: "r3-user-a@example.invalid", idToken: jwtA, projectId: "proj-r3-a", suffix: "r3a")
        let recordB = makeTokenRecord(email: "r3-user-b@example.invalid", idToken: jwtB, projectId: "proj-r3-b", suffix: "r3b")

        // (1) Selector B + flat A in unified Keychain + B in standalone -> fail closed (nil, 0 candidates)
        let r3Conflict1 = tempRoot.appendingPathComponent("r3-selector-b-flat-a", isDirectory: true)
        let r3AppSup1 = r3Conflict1.appendingPathComponent("Library/Application Support/Antigravity", isDirectory: true)
        try fm.createDirectory(at: r3AppSup1, withIntermediateDirectories: true)
        try Data("\(scopeB)\n".utf8).write(to: r3AppSup1.appendingPathComponent("credential-user-scope"))
        let r3Unified1 = AntigravityAccountSwitcher.testUnifiedKeyringFilePath(homeDirectory: r3Conflict1.path)
        try fm.createDirectory(at: URL(fileURLWithPath: r3Unified1).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(AntigravityAccountSwitcher.encodeKeyringSecret(try JSONSerialization.data(withJSONObject: recordA)).utf8)
            .write(to: URL(fileURLWithPath: r3Unified1))
        let r3Standalone1 = r3Conflict1.appendingPathComponent(".gemini/jetski-standalone-oauth-token")
        try JSONSerialization.data(withJSONObject: recordB).write(to: r3Standalone1)
        let r3Live1 = await AntigravityAccountSwitcher.detectActiveAccountLive(homeDirectory: r3Conflict1.path, probeLiveSession: { nil })
        let r3Cands1 = await ProviderAuthManager.discoverAntigravityCandidatesAsync(homeDirectory: r3Conflict1.path, probeLiveSession: { nil })
        check(AntigravityAccountSwitcher.detectActiveAccount(homeDirectory: r3Conflict1.path) == nil
                && r3Live1 == nil && r3Cands1.isEmpty,
              "[R3 #1] Selector B + flat A in unified Keychain + B in standalone fails closed (never surfaces A or falls through to B)")

        // (2) Selector B + unified scopes[B] leaf containing A's id_token + B in standalone -> fail closed
        let r3Conflict2 = tempRoot.appendingPathComponent("r3-scopes-b-leaf-a", isDirectory: true)
        let r3AppSup2 = r3Conflict2.appendingPathComponent("Library/Application Support/Antigravity", isDirectory: true)
        try fm.createDirectory(at: r3AppSup2, withIntermediateDirectories: true)
        try Data("\(scopeB)\n".utf8).write(to: r3AppSup2.appendingPathComponent("credential-user-scope"))
        let r3Unified2 = AntigravityAccountSwitcher.testUnifiedKeyringFilePath(homeDirectory: r3Conflict2.path)
        try fm.createDirectory(at: URL(fileURLWithPath: r3Unified2).deletingLastPathComponent(), withIntermediateDirectories: true)
        let mismatchedLeafPayload: [String: Any] = ["scopes": [scopeB: recordA]]
        try Data(AntigravityAccountSwitcher.encodeKeyringSecret(try JSONSerialization.data(withJSONObject: mismatchedLeafPayload)).utf8)
            .write(to: URL(fileURLWithPath: r3Unified2))
        let r3Standalone2 = r3Conflict2.appendingPathComponent(".gemini/jetski-standalone-oauth-token")
        try JSONSerialization.data(withJSONObject: recordB).write(to: r3Standalone2)
        let r3Live2 = await AntigravityAccountSwitcher.detectActiveAccountLive(homeDirectory: r3Conflict2.path, probeLiveSession: { nil })
        let r3Cands2 = await ProviderAuthManager.discoverAntigravityCandidatesAsync(homeDirectory: r3Conflict2.path, probeLiveSession: { nil })
        check(AntigravityAccountSwitcher.detectActiveAccount(homeDirectory: r3Conflict2.path) == nil
                && r3Live2 == nil && r3Cands2.isEmpty,
              "[R3 #1] Selector B + scopes[B] containing A's id_token fails closed")

        // (3) Selector B + contradictory flat legacy Keychain A -> fail closed
        let r3Conflict3 = tempRoot.appendingPathComponent("r3-selector-b-legacy-a", isDirectory: true)
        let r3AppSup3 = r3Conflict3.appendingPathComponent("Library/Application Support/Antigravity", isDirectory: true)
        try fm.createDirectory(at: r3AppSup3, withIntermediateDirectories: true)
        try Data("\(scopeB)\n".utf8).write(to: r3AppSup3.appendingPathComponent("credential-user-scope"))
        let r3Legacy3 = AntigravityAccountSwitcher.testKeyringFilePath(homeDirectory: r3Conflict3.path)
        try fm.createDirectory(at: URL(fileURLWithPath: r3Legacy3).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(AntigravityAccountSwitcher.encodeKeyringSecret(try JSONSerialization.data(withJSONObject: recordA)).utf8)
            .write(to: URL(fileURLWithPath: r3Legacy3))
        let r3Live3 = await AntigravityAccountSwitcher.detectActiveAccountLive(homeDirectory: r3Conflict3.path, probeLiveSession: { nil })
        let r3Cands3 = await ProviderAuthManager.discoverAntigravityCandidatesAsync(homeDirectory: r3Conflict3.path, probeLiveSession: { nil })
        check(AntigravityAccountSwitcher.detectActiveAccount(homeDirectory: r3Conflict3.path) == nil
                && r3Live3 == nil && r3Cands3.isEmpty,
              "[R3 #1] Selector B + contradictory flat legacy Keychain A fails closed")

        // (4) Selector B + contradictory flat standalone A -> fail closed
        let r3Conflict4 = tempRoot.appendingPathComponent("r3-selector-b-standalone-a", isDirectory: true)
        let r3AppSup4 = r3Conflict4.appendingPathComponent("Library/Application Support/Antigravity", isDirectory: true)
        try fm.createDirectory(at: r3AppSup4, withIntermediateDirectories: true)
        try Data("\(scopeB)\n".utf8).write(to: r3AppSup4.appendingPathComponent("credential-user-scope"))
        let r3Standalone4 = r3Conflict4.appendingPathComponent(".gemini/jetski-standalone-oauth-token")
        try fm.createDirectory(at: r3Standalone4.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: recordA).write(to: r3Standalone4)
        let r3Live4 = await AntigravityAccountSwitcher.detectActiveAccountLive(homeDirectory: r3Conflict4.path, probeLiveSession: { nil })
        let r3Cands4 = await ProviderAuthManager.discoverAntigravityCandidatesAsync(homeDirectory: r3Conflict4.path, probeLiveSession: { nil })
        check(AntigravityAccountSwitcher.detectActiveAccount(homeDirectory: r3Conflict4.path) == nil
                && r3Live4 == nil && r3Cands4.isEmpty,
              "[R3 #1] Selector B + contradictory flat standalone A fails closed")

        // (5) Direct scope keys A+B mixed with flat A (with selector B AND with no selector) -> fail closed
        var mixedDirectShape: [String: Any] = [
            scopeA: recordA,
            scopeB: recordB
        ]
        for (k, v) in recordA { mixedDirectShape[k] = v }
        let mixedDirectData = try JSONSerialization.data(withJSONObject: mixedDirectShape)
        let r3MixedWithSel = tempRoot.appendingPathComponent("r3-mixed-direct-with-sel", isDirectory: true)
        let r3MixedAppSup = r3MixedWithSel.appendingPathComponent("Library/Application Support/Antigravity", isDirectory: true)
        try fm.createDirectory(at: r3MixedAppSup, withIntermediateDirectories: true)
        try Data("\(scopeB)\n".utf8).write(to: r3MixedAppSup.appendingPathComponent("credential-user-scope"))
        let r3MixedKeyWithSel = AntigravityAccountSwitcher.testUnifiedKeyringFilePath(homeDirectory: r3MixedWithSel.path)
        try fm.createDirectory(at: URL(fileURLWithPath: r3MixedKeyWithSel).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(AntigravityAccountSwitcher.encodeKeyringSecret(mixedDirectData).utf8).write(to: URL(fileURLWithPath: r3MixedKeyWithSel))
        let r3MixedNoSel = tempRoot.appendingPathComponent("r3-mixed-direct-no-sel", isDirectory: true)
        let r3MixedKeyNoSel = AntigravityAccountSwitcher.testUnifiedKeyringFilePath(homeDirectory: r3MixedNoSel.path)
        try fm.createDirectory(at: URL(fileURLWithPath: r3MixedKeyNoSel).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(AntigravityAccountSwitcher.encodeKeyringSecret(mixedDirectData).utf8).write(to: URL(fileURLWithPath: r3MixedKeyNoSel))
        let r3MixedCandsWithSel = await ProviderAuthManager.discoverAntigravityCandidatesAsync(homeDirectory: r3MixedWithSel.path, probeLiveSession: { nil })
        let r3MixedCandsNoSel = await ProviderAuthManager.discoverAntigravityCandidatesAsync(homeDirectory: r3MixedNoSel.path, probeLiveSession: { nil })
        check(AntigravityAccountSwitcher.detectActiveAccount(homeDirectory: r3MixedWithSel.path) == nil
                && r3MixedCandsWithSel.isEmpty
                && AntigravityAccountSwitcher.detectActiveAccount(homeDirectory: r3MixedNoSel.path) == nil
                && r3MixedCandsNoSel.isEmpty,
              "[R3 #1] Mixed direct scope keys A+B + flat A fails closed under both selector B and no selector")

        // (6) Passing control selector A + flat A -> Connect recheck after conflicting store mutation rejects with 0 new files
        let r3ConnectHome = tempRoot.appendingPathComponent("r3-connect-drift", isDirectory: true)
        let r3ConnectAppSup = r3ConnectHome.appendingPathComponent("Library/Application Support/Antigravity", isDirectory: true)
        try fm.createDirectory(at: r3ConnectAppSup, withIntermediateDirectories: true)
        let r3ConnectScopeFile = r3ConnectAppSup.appendingPathComponent("credential-user-scope")
        try Data("\(scopeA)\n".utf8).write(to: r3ConnectScopeFile)
        let r3ConnectUnified = AntigravityAccountSwitcher.testUnifiedKeyringFilePath(homeDirectory: r3ConnectHome.path)
        try fm.createDirectory(at: URL(fileURLWithPath: r3ConnectUnified).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(AntigravityAccountSwitcher.encodeKeyringSecret(try JSONSerialization.data(withJSONObject: recordA)).utf8)
            .write(to: URL(fileURLWithPath: r3ConnectUnified))
        let r3PassLiveA = await AntigravityAccountSwitcher.detectActiveAccountLive(homeDirectory: r3ConnectHome.path, probeLiveSession: { nil })
        let r3PassCandsA = await ProviderAuthManager.discoverAntigravityCandidatesAsync(homeDirectory: r3ConnectHome.path, probeLiveSession: { nil })
        check(r3PassLiveA?.account.email == "r3-user-a@example.invalid"
                && r3PassLiveA?.projectId == "proj-r3-a"
                && r3PassLiveA?.isWorkspaceVerified == true
                && r3PassCandsA.count == 1
                && r3PassCandsA[0].title == "r3-user-a@example.invalid"
                && r3PassCandsA[0].workspaceId == "proj-r3-a",
              "[R3 #1] Passing control: selector A + flat A resolves A cleanly")

        // Mutate store after discovery to conflicting selector B + flat A (+ standalone B) and verify Connect fails closed
        try Data("\(scopeB)\n".utf8).write(to: r3ConnectScopeFile)
        try JSONSerialization.data(withJSONObject: recordB).write(to: r3ConnectHome.appendingPathComponent(".gemini/jetski-standalone-oauth-token"))
        let savedHomePath = ProbeFixture.homePath
        let savedAgyProvider = ProbeFixture.agyProvider
        ProbeFixture.homePath = r3ConnectHome.path
        ProbeFixture.agyProvider = AntigravityProvider(homeDirectory: r3ConnectHome.path, localQuotaReader: nil)
        let managedBeforeR3 = (try? fm.contentsOfDirectory(atPath: importedDir.path)) ?? []
        var r3MutatedConnectRejected = false
        do {
            _ = try await ProviderAuthManager.authenticateCandidate(
                r3PassCandsA[0],
                localOnly: true,
                allowLocalMetadataFallback: true
            )
        } catch let err as ProviderError where err.code == "local_only_unavailable" || err.code == "candidate_changed" {
            r3MutatedConnectRejected = true
        }
        let managedAfterR3 = (try? fm.contentsOfDirectory(atPath: importedDir.path)) ?? []
        let stagingAfterR3 = (try? fm.contentsOfDirectory(atPath: try ProviderManagedImportStore.stagingRootDirectory().path)) ?? []
        ProbeFixture.homePath = savedHomePath
        ProbeFixture.agyProvider = savedAgyProvider
        check(r3MutatedConnectRejected && managedAfterR3 == managedBeforeR3 && stagingAfterR3.isEmpty,
              "[R3 #1] Mutating store to conflicting selector B + flat A before Connect rejects with zero staged/managed files")

        // (7) Passing control: selector B + correct two-entry direct scope map -> B
        let r3MapHome = tempRoot.appendingPathComponent("r3-direct-map-b", isDirectory: true)
        let r3MapAppSup = r3MapHome.appendingPathComponent("Library/Application Support/Antigravity", isDirectory: true)
        try fm.createDirectory(at: r3MapAppSup, withIntermediateDirectories: true)
        try Data("\(scopeB)\n".utf8).write(to: r3MapAppSup.appendingPathComponent("credential-user-scope"))
        let r3MapUnified = AntigravityAccountSwitcher.testUnifiedKeyringFilePath(homeDirectory: r3MapHome.path)
        try fm.createDirectory(at: URL(fileURLWithPath: r3MapUnified).deletingLastPathComponent(), withIntermediateDirectories: true)
        let directTwoEntryMap: [String: Any] = [scopeA: recordA, scopeB: recordB]
        try Data(AntigravityAccountSwitcher.encodeKeyringSecret(try JSONSerialization.data(withJSONObject: directTwoEntryMap)).utf8)
            .write(to: URL(fileURLWithPath: r3MapUnified))
        let r3MapLiveB = await AntigravityAccountSwitcher.detectActiveAccountLive(homeDirectory: r3MapHome.path, probeLiveSession: { nil })
        let r3MapCandsB = await ProviderAuthManager.discoverAntigravityCandidatesAsync(homeDirectory: r3MapHome.path, probeLiveSession: { nil })
        check(r3MapLiveB?.account.email == "r3-user-b@example.invalid"
                && r3MapLiveB?.projectId == "proj-r3-b"
                && r3MapCandsB.count == 1
                && r3MapCandsB[0].title == "r3-user-b@example.invalid"
                && r3MapCandsB[0].workspaceId == "proj-r3-b",
              "[R3 #1] Passing control: selector B + correct two-entry direct scope map resolves B")

        // (8) R4 #1: B record with only id_token_email changed to A + newer standalone B (selector B) -> fail closed
        let r4EmailMismatchHome = tempRoot.appendingPathComponent("r4-email-mismatch", isDirectory: true)
        let r4AppSup8 = r4EmailMismatchHome.appendingPathComponent("Library/Application Support/Antigravity", isDirectory: true)
        try fm.createDirectory(at: r4AppSup8, withIntermediateDirectories: true)
        try Data("\(scopeB)\n".utf8).write(to: r4AppSup8.appendingPathComponent("credential-user-scope"))
        var bWithEmailA = recordB
        bWithEmailA["id_token_email"] = "r3-user-a@example.invalid"
        let r4Unified8 = AntigravityAccountSwitcher.testUnifiedKeyringFilePath(homeDirectory: r4EmailMismatchHome.path)
        try fm.createDirectory(at: URL(fileURLWithPath: r4Unified8).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(AntigravityAccountSwitcher.encodeKeyringSecret(try JSONSerialization.data(withJSONObject: bWithEmailA)).utf8)
            .write(to: URL(fileURLWithPath: r4Unified8))
        let r4Standalone8 = r4EmailMismatchHome.appendingPathComponent(".gemini/jetski-standalone-oauth-token")
        try JSONSerialization.data(withJSONObject: recordB).write(to: r4Standalone8)
        try fm.setAttributes([.modificationDate: Date().addingTimeInterval(600)], ofItemAtPath: r4Standalone8.path)
        let r4Live8 = await AntigravityAccountSwitcher.detectActiveAccountLive(homeDirectory: r4EmailMismatchHome.path, probeLiveSession: { nil })
        let r4Cands8 = await ProviderAuthManager.discoverAntigravityCandidatesAsync(homeDirectory: r4EmailMismatchHome.path, probeLiveSession: { nil })
        check(AntigravityAccountSwitcher.detectActiveAccount(homeDirectory: r4EmailMismatchHome.path) == nil
                && r4Live8 == nil && r4Cands8.isEmpty,
              "[R4 #1] B record with contradictory id_token_email A fails closed even beside newer standalone B")

        // (9) R4 #1: Masked nested A (outer id_token="", token.id_token=jwtA) under selector B across unified/legacy/standalone, plus outer B + nested A
        var maskedNestedA: [String: Any] = [
            "id_token_email": "r3-user-a@example.invalid",
            "id_token": "",
            "project_id": "proj-r3-a",
            "token": [
                "access_token": "ya29.r4masked",
                "refresh_token": "1//r4masked",
                "id_token": jwtA
            ]
        ]
        for (storeLabel, writer) in [
            ("unified", { (home: String, data: Data) throws in
                let p = AntigravityAccountSwitcher.testUnifiedKeyringFilePath(homeDirectory: home)
                try fm.createDirectory(at: URL(fileURLWithPath: p).deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(AntigravityAccountSwitcher.encodeKeyringSecret(data).utf8).write(to: URL(fileURLWithPath: p))
            }),
            ("legacy", { (home: String, data: Data) throws in
                let p = AntigravityAccountSwitcher.testKeyringFilePath(homeDirectory: home)
                try fm.createDirectory(at: URL(fileURLWithPath: p).deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(AntigravityAccountSwitcher.encodeKeyringSecret(data).utf8).write(to: URL(fileURLWithPath: p))
            }),
            ("standalone", { (home: String, data: Data) throws in
                let p = URL(fileURLWithPath: home).appendingPathComponent(".gemini/jetski-standalone-oauth-token")
                try fm.createDirectory(at: p.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: p)
            })
        ] as [(String, (String, Data) throws -> Void)] {
            let maskedHome = tempRoot.appendingPathComponent("r4-masked-\(storeLabel)", isDirectory: true)
            let maskedAppSup = maskedHome.appendingPathComponent("Library/Application Support/Antigravity", isDirectory: true)
            try fm.createDirectory(at: maskedAppSup, withIntermediateDirectories: true)
            try Data("\(scopeB)\n".utf8).write(to: maskedAppSup.appendingPathComponent("credential-user-scope"))
            try writer(maskedHome.path, try JSONSerialization.data(withJSONObject: maskedNestedA))
            let maskedLive = await AntigravityAccountSwitcher.detectActiveAccountLive(homeDirectory: maskedHome.path, probeLiveSession: { nil })
            let maskedCands = await ProviderAuthManager.discoverAntigravityCandidatesAsync(homeDirectory: maskedHome.path, probeLiveSession: { nil })
            check(AntigravityAccountSwitcher.detectActiveAccount(homeDirectory: maskedHome.path) == nil
                    && maskedLive == nil && maskedCands.isEmpty,
                  "[R4 #1] Blank outer id_token cannot mask nested A token in \(storeLabel)")
        }

        // Two different subjects (outer jwtB, nested jwtA) even with both emails = B -> fail closed
        let conflictingSubjectsPayload: [String: Any] = [
            "id_token_email": "r3-user-b@example.invalid",
            "id_token": jwtB,
            "project_id": "proj-r3-b",
            "token": [
                "access_token": "ya29.r4split",
                "refresh_token": "1//r4split",
                "email": "r3-user-b@example.invalid",
                "id_token": jwtA
            ]
        ]
        let r4SplitSubjHome = tempRoot.appendingPathComponent("r4-split-subjects", isDirectory: true)
        let r4SplitAppSup = r4SplitSubjHome.appendingPathComponent("Library/Application Support/Antigravity", isDirectory: true)
        try fm.createDirectory(at: r4SplitAppSup, withIntermediateDirectories: true)
        try Data("\(scopeB)\n".utf8).write(to: r4SplitAppSup.appendingPathComponent("credential-user-scope"))
        let r4SplitUnified = AntigravityAccountSwitcher.testUnifiedKeyringFilePath(homeDirectory: r4SplitSubjHome.path)
        try fm.createDirectory(at: URL(fileURLWithPath: r4SplitUnified).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(AntigravityAccountSwitcher.encodeKeyringSecret(try JSONSerialization.data(withJSONObject: conflictingSubjectsPayload)).utf8)
            .write(to: URL(fileURLWithPath: r4SplitUnified))
        let r4SplitCands = await ProviderAuthManager.discoverAntigravityCandidatesAsync(homeDirectory: r4SplitSubjHome.path, probeLiveSession: { nil })
        check(AntigravityAccountSwitcher.detectActiveAccount(homeDirectory: r4SplitSubjHome.path) == nil && r4SplitCands.isEmpty,
              "[R4 #1] Outer jwtB + nested jwtA (even when both emails are B) fails closed")

        // (10) R4 #1: Discover valid flat A with selector A -> switch to selector B + standalone B + masked A in unified -> Connect rejects with 0 new files
        let r4DriftHome = tempRoot.appendingPathComponent("r4-masked-connect-drift", isDirectory: true)
        let r4DriftAppSup = r4DriftHome.appendingPathComponent("Library/Application Support/Antigravity", isDirectory: true)
        try fm.createDirectory(at: r4DriftAppSup, withIntermediateDirectories: true)
        let r4DriftScope = r4DriftAppSup.appendingPathComponent("credential-user-scope")
        try Data("\(scopeA)\n".utf8).write(to: r4DriftScope)
        let r4DriftUnified = AntigravityAccountSwitcher.testUnifiedKeyringFilePath(homeDirectory: r4DriftHome.path)
        try fm.createDirectory(at: URL(fileURLWithPath: r4DriftUnified).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(AntigravityAccountSwitcher.encodeKeyringSecret(try JSONSerialization.data(withJSONObject: recordA)).utf8)
            .write(to: URL(fileURLWithPath: r4DriftUnified))
        let r4InitialCandsA = await ProviderAuthManager.discoverAntigravityCandidatesAsync(homeDirectory: r4DriftHome.path, probeLiveSession: { nil })
        check(r4InitialCandsA.count == 1 && r4InitialCandsA[0].title == "r3-user-a@example.invalid",
              "[R4 #1] Initial flat A discovery succeeds under selector A")
        try Data("\(scopeB)\n".utf8).write(to: r4DriftScope)
        try JSONSerialization.data(withJSONObject: recordB).write(to: r4DriftHome.appendingPathComponent(".gemini/jetski-standalone-oauth-token"))
        maskedNestedA["project_id"] = "proj-r3-a"
        try Data(AntigravityAccountSwitcher.encodeKeyringSecret(try JSONSerialization.data(withJSONObject: maskedNestedA)).utf8)
            .write(to: URL(fileURLWithPath: r4DriftUnified))
        let savedHomeR4 = ProbeFixture.homePath
        let savedProviderR4 = ProbeFixture.agyProvider
        ProbeFixture.homePath = r4DriftHome.path
        ProbeFixture.agyProvider = AntigravityProvider(homeDirectory: r4DriftHome.path, localQuotaReader: nil)
        let managedBeforeR4 = (try? fm.contentsOfDirectory(atPath: importedDir.path)) ?? []
        var r4MaskedConnectRejected = false
        do {
            _ = try await ProviderAuthManager.authenticateCandidate(
                r4InitialCandsA[0],
                localOnly: true,
                allowLocalMetadataFallback: true
            )
        } catch let err as ProviderError where err.code == "local_only_unavailable" || err.code == "candidate_changed" {
            r4MaskedConnectRejected = true
        }
        let managedAfterR4 = (try? fm.contentsOfDirectory(atPath: importedDir.path)) ?? []
        let stagingAfterR4 = (try? fm.contentsOfDirectory(atPath: try ProviderManagedImportStore.stagingRootDirectory().path)) ?? []
        ProbeFixture.homePath = savedHomeR4
        ProbeFixture.agyProvider = savedProviderR4
        check(r4MaskedConnectRejected && managedAfterR4 == managedBeforeR4 && stagingAfterR4.isEmpty,
              "[R4 #1] Mutating to selector B + masked A in unified rejects Connect with zero new managed or staged files")

        // (11) R4 #2: Unbound flat A (no id_token) never beats selector-matched B across all 3 store pairings
        let unboundFlatA: [String: Any] = [
            "id_token_email": "r3-user-a@example.invalid",
            "project_id": "proj-r3-a",
            "token": ["access_token": "ya29.unboundA", "refresh_token": "1//unboundA"]
        ]
        // (11a) Unified unbound A + standalone matched B dated -600s -> B
        let r4UnboundHomeA = tempRoot.appendingPathComponent("r4-unbound-unified-vs-standalone-b", isDirectory: true)
        let r4UnboundSupA = r4UnboundHomeA.appendingPathComponent("Library/Application Support/Antigravity", isDirectory: true)
        try fm.createDirectory(at: r4UnboundSupA, withIntermediateDirectories: true)
        try Data("\(scopeB)\n".utf8).write(to: r4UnboundSupA.appendingPathComponent("credential-user-scope"))
        let r4UnboundUniA = AntigravityAccountSwitcher.testUnifiedKeyringFilePath(homeDirectory: r4UnboundHomeA.path)
        try fm.createDirectory(at: URL(fileURLWithPath: r4UnboundUniA).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(AntigravityAccountSwitcher.encodeKeyringSecret(try JSONSerialization.data(withJSONObject: unboundFlatA)).utf8)
            .write(to: URL(fileURLWithPath: r4UnboundUniA))
        let r4StandaloneB = r4UnboundHomeA.appendingPathComponent(".gemini/jetski-standalone-oauth-token")
        try JSONSerialization.data(withJSONObject: recordB).write(to: r4StandaloneB)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -600)], ofItemAtPath: r4StandaloneB.path)
        let r4Live11a = await AntigravityAccountSwitcher.detectActiveAccountLive(homeDirectory: r4UnboundHomeA.path, probeLiveSession: { nil })
        let r4Cands11a = await ProviderAuthManager.discoverAntigravityCandidatesAsync(homeDirectory: r4UnboundHomeA.path, probeLiveSession: { nil })
        check(r4Live11a?.account.email == "r3-user-b@example.invalid"
                && r4Live11a?.projectId == "proj-r3-b"
                && r4Cands11a.count == 1 && r4Cands11a[0].title == "r3-user-b@example.invalid",
              "[R4 #2] Unified unbound A never beats older selector-matched standalone B")

        // (11b) Unified unbound A + legacy matched B alone -> B
        let r4UnboundHomeB = tempRoot.appendingPathComponent("r4-unbound-unified-vs-legacy-b", isDirectory: true)
        let r4UnboundSupB = r4UnboundHomeB.appendingPathComponent("Library/Application Support/Antigravity", isDirectory: true)
        try fm.createDirectory(at: r4UnboundSupB, withIntermediateDirectories: true)
        try Data("\(scopeB)\n".utf8).write(to: r4UnboundSupB.appendingPathComponent("credential-user-scope"))
        let r4UnboundUniB = AntigravityAccountSwitcher.testUnifiedKeyringFilePath(homeDirectory: r4UnboundHomeB.path)
        try fm.createDirectory(at: URL(fileURLWithPath: r4UnboundUniB).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(AntigravityAccountSwitcher.encodeKeyringSecret(try JSONSerialization.data(withJSONObject: unboundFlatA)).utf8)
            .write(to: URL(fileURLWithPath: r4UnboundUniB))
        let r4LegacyB = AntigravityAccountSwitcher.testKeyringFilePath(homeDirectory: r4UnboundHomeB.path)
        try Data(AntigravityAccountSwitcher.encodeKeyringSecret(try JSONSerialization.data(withJSONObject: recordB)).utf8)
            .write(to: URL(fileURLWithPath: r4LegacyB))
        let r4Live11b = await AntigravityAccountSwitcher.detectActiveAccountLive(homeDirectory: r4UnboundHomeB.path, probeLiveSession: { nil })
        let r4Cands11b = await ProviderAuthManager.discoverAntigravityCandidatesAsync(homeDirectory: r4UnboundHomeB.path, probeLiveSession: { nil })
        check(r4Live11b?.account.email == "r3-user-b@example.invalid"
                && r4Live11b?.projectId == "proj-r3-b"
                && r4Cands11b.count == 1 && r4Cands11b[0].title == "r3-user-b@example.invalid",
              "[R4 #2] Unified unbound A never suppresses selector-matched legacy Keychain B")

        // (11c) No unified + legacy matched B + standalone unbound A dated +600s -> B
        let r4UnboundHomeC = tempRoot.appendingPathComponent("r4-legacy-b-vs-newer-unbound-standalone-a", isDirectory: true)
        let r4UnboundSupC = r4UnboundHomeC.appendingPathComponent("Library/Application Support/Antigravity", isDirectory: true)
        try fm.createDirectory(at: r4UnboundSupC, withIntermediateDirectories: true)
        try Data("\(scopeB)\n".utf8).write(to: r4UnboundSupC.appendingPathComponent("credential-user-scope"))
        let r4LegacyC = AntigravityAccountSwitcher.testKeyringFilePath(homeDirectory: r4UnboundHomeC.path)
        try fm.createDirectory(at: URL(fileURLWithPath: r4LegacyC).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(AntigravityAccountSwitcher.encodeKeyringSecret(try JSONSerialization.data(withJSONObject: recordB)).utf8)
            .write(to: URL(fileURLWithPath: r4LegacyC))
        let r4StandaloneA = r4UnboundHomeC.appendingPathComponent(".gemini/jetski-standalone-oauth-token")
        try JSONSerialization.data(withJSONObject: unboundFlatA).write(to: r4StandaloneA)
        try fm.setAttributes([.modificationDate: Date().addingTimeInterval(600)], ofItemAtPath: r4StandaloneA.path)
        let r4Live11c = await AntigravityAccountSwitcher.detectActiveAccountLive(homeDirectory: r4UnboundHomeC.path, probeLiveSession: { nil })
        let r4Cands11c = await ProviderAuthManager.discoverAntigravityCandidatesAsync(homeDirectory: r4UnboundHomeC.path, probeLiveSession: { nil })
        check(r4Live11c?.account.email == "r3-user-b@example.invalid"
                && r4Live11c?.projectId == "proj-r3-b"
                && r4Cands11c.count == 1 && r4Cands11c[0].title == "r3-user-b@example.invalid",
              "[R4 #2] Newer unbound standalone A never displaces selector-matched legacy Keychain B")

        // (11d) Conflicting unbound A + unbound B under selector B -> fail closed (0 candidates)
        let unboundFlatB: [String: Any] = [
            "id_token_email": "r3-user-b@example.invalid",
            "project_id": "proj-r3-b",
            "token": ["access_token": "ya29.unboundB", "refresh_token": "1//unboundB"]
        ]
        let r4UnboundConflict = tempRoot.appendingPathComponent("r4-unbound-conflict", isDirectory: true)
        let r4UnboundSupD = r4UnboundConflict.appendingPathComponent("Library/Application Support/Antigravity", isDirectory: true)
        try fm.createDirectory(at: r4UnboundSupD, withIntermediateDirectories: true)
        try Data("\(scopeB)\n".utf8).write(to: r4UnboundSupD.appendingPathComponent("credential-user-scope"))
        let r4UnboundUniD = AntigravityAccountSwitcher.testUnifiedKeyringFilePath(homeDirectory: r4UnboundConflict.path)
        try fm.createDirectory(at: URL(fileURLWithPath: r4UnboundUniD).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(AntigravityAccountSwitcher.encodeKeyringSecret(try JSONSerialization.data(withJSONObject: unboundFlatA)).utf8)
            .write(to: URL(fileURLWithPath: r4UnboundUniD))
        try JSONSerialization.data(withJSONObject: unboundFlatB).write(to: r4UnboundConflict.appendingPathComponent(".gemini/jetski-standalone-oauth-token"))
        let r4UnboundConflictCands = await ProviderAuthManager.discoverAntigravityCandidatesAsync(homeDirectory: r4UnboundConflict.path, probeLiveSession: { nil })
        check(AntigravityAccountSwitcher.detectActiveAccount(homeDirectory: r4UnboundConflict.path) == nil
                && r4UnboundConflictCands.isEmpty,
              "[R4 #2] Conflicting unbound A + unbound B under selector B fails closed")

        // (12) Passing control: matching B with case-only email difference resolves B cleanly
        var caseDiffB = recordB
        caseDiffB["id_token_email"] = "R3-User-B@Example.Invalid"
        let r4CaseHome = tempRoot.appendingPathComponent("r4-case-email-b", isDirectory: true)
        let r4CaseSup = r4CaseHome.appendingPathComponent("Library/Application Support/Antigravity", isDirectory: true)
        try fm.createDirectory(at: r4CaseSup, withIntermediateDirectories: true)
        try Data("\(scopeB)\n".utf8).write(to: r4CaseSup.appendingPathComponent("credential-user-scope"))
        let r4CaseUnified = AntigravityAccountSwitcher.testUnifiedKeyringFilePath(homeDirectory: r4CaseHome.path)
        try fm.createDirectory(at: URL(fileURLWithPath: r4CaseUnified).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(AntigravityAccountSwitcher.encodeKeyringSecret(try JSONSerialization.data(withJSONObject: caseDiffB)).utf8)
            .write(to: URL(fileURLWithPath: r4CaseUnified))
        let r4CaseLiveB = await AntigravityAccountSwitcher.detectActiveAccountLive(homeDirectory: r4CaseHome.path, probeLiveSession: { nil })
        let r4CaseCandsB = await ProviderAuthManager.discoverAntigravityCandidatesAsync(homeDirectory: r4CaseHome.path, probeLiveSession: { nil })
        check(r4CaseLiveB?.account.email == "R3-User-B@Example.Invalid"
                && r4CaseLiveB?.projectId == "proj-r3-b"
                && r4CaseCandsB.count == 1
                && r4CaseCandsB[0].workspaceId == "proj-r3-b",
              "[R4 #1] Passing control: case-only email difference on matching B resolves B")

        // (13) R5 #1: Explicit email alias conflicts without id_token fail closed (scopes[B], direct B with token.email, standalone) + case-only passing control
        let r5NoTokenLeafConflict: [String: Any] = [
            "id_token_email": "r3-user-a@example.invalid",
            "email": "r3-user-b@example.invalid",
            "project_id": "proj-r3-b",
            "token": ["access_token": "ya29.r5b-nojwt", "refresh_token": "1//r5b-nojwt"]
        ]
        // (13a) scopes[B] conflict + standalone B dated +600s -> fail closed
        let r5AliasHomeA = tempRoot.appendingPathComponent("r5-alias-scopes-b", isDirectory: true)
        let r5AliasSupA = r5AliasHomeA.appendingPathComponent("Library/Application Support/Antigravity", isDirectory: true)
        try fm.createDirectory(at: r5AliasSupA, withIntermediateDirectories: true)
        try Data("\(scopeB)\n".utf8).write(to: r5AliasSupA.appendingPathComponent("credential-user-scope"))
        let r5AliasUniA = AntigravityAccountSwitcher.testUnifiedKeyringFilePath(homeDirectory: r5AliasHomeA.path)
        try fm.createDirectory(at: URL(fileURLWithPath: r5AliasUniA).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(AntigravityAccountSwitcher.encodeKeyringSecret(
            try JSONSerialization.data(withJSONObject: ["scopes": [scopeB: r5NoTokenLeafConflict]])
        ).utf8).write(to: URL(fileURLWithPath: r5AliasUniA))
        let r5AliasStA = r5AliasHomeA.appendingPathComponent(".gemini/jetski-standalone-oauth-token")
        try JSONSerialization.data(withJSONObject: recordB).write(to: r5AliasStA)
        try fm.setAttributes([.modificationDate: Date().addingTimeInterval(600)], ofItemAtPath: r5AliasStA.path)
        let r5AliasLiveA = await AntigravityAccountSwitcher.detectActiveAccountLive(homeDirectory: r5AliasHomeA.path, probeLiveSession: { nil })
        let r5AliasCandsA = await ProviderAuthManager.discoverAntigravityCandidatesAsync(homeDirectory: r5AliasHomeA.path, probeLiveSession: { nil })
        check(AntigravityAccountSwitcher.detectActiveAccount(homeDirectory: r5AliasHomeA.path) == nil
                && r5AliasLiveA == nil && r5AliasCandsA.isEmpty,
              "[R5 #1] Scoped B leaf without id_token with id_token_email=A & email=B fails closed even beside newer standalone B")

        // (13b) Direct key scopeB with id_token_email=A + token.email=B -> fail closed
        let r5DirectLeafConflict: [String: Any] = [
            "id_token_email": "r3-user-a@example.invalid",
            "project_id": "proj-r3-b",
            "token": [
                "access_token": "ya29.r5b-direct",
                "refresh_token": "1//r5b-direct",
                "email": "r3-user-b@example.invalid"
            ]
        ]
        let r5AliasHomeB = tempRoot.appendingPathComponent("r5-alias-direct-b", isDirectory: true)
        let r5AliasSupB = r5AliasHomeB.appendingPathComponent("Library/Application Support/Antigravity", isDirectory: true)
        try fm.createDirectory(at: r5AliasSupB, withIntermediateDirectories: true)
        try Data("\(scopeB)\n".utf8).write(to: r5AliasSupB.appendingPathComponent("credential-user-scope"))
        let r5AliasUniB = AntigravityAccountSwitcher.testUnifiedKeyringFilePath(homeDirectory: r5AliasHomeB.path)
        try fm.createDirectory(at: URL(fileURLWithPath: r5AliasUniB).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(AntigravityAccountSwitcher.encodeKeyringSecret(
            try JSONSerialization.data(withJSONObject: [scopeB: r5DirectLeafConflict])
        ).utf8).write(to: URL(fileURLWithPath: r5AliasUniB))
        let r5AliasCandsB = await ProviderAuthManager.discoverAntigravityCandidatesAsync(homeDirectory: r5AliasHomeB.path, probeLiveSession: { nil })
        check(AntigravityAccountSwitcher.detectActiveAccount(homeDirectory: r5AliasHomeB.path) == nil && r5AliasCandsB.isEmpty,
              "[R5 #1] Direct scope key B without id_token with conflicting id_token_email & token.email fails closed")

        // (13c) Standalone alone with id_token_email=A & email=B (no id_token) -> fail closed
        let r5AliasHomeC = tempRoot.appendingPathComponent("r5-alias-standalone-only", isDirectory: true)
        let r5AliasStC = r5AliasHomeC.appendingPathComponent(".gemini/jetski-standalone-oauth-token")
        try fm.createDirectory(at: r5AliasStC.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: r5NoTokenLeafConflict).write(to: r5AliasStC)
        let r5AliasCandsC = await ProviderAuthManager.discoverAntigravityCandidatesAsync(homeDirectory: r5AliasHomeC.path, probeLiveSession: { nil })
        check(AntigravityAccountSwitcher.detectActiveAccount(homeDirectory: r5AliasHomeC.path) == nil && r5AliasCandsC.isEmpty,
              "[R5 #1] Standalone tokenless conflict (id_token_email=A vs email=B) fails closed")

        // (13d) Passing control: valid scoped B without id_token and case-only email aliases -> resolves B
        let r5NoTokenCaseSame: [String: Any] = [
            "id_token_email": "R3-User-B@Example.Invalid",
            "email": "r3-user-b@example.invalid",
            "project_id": "proj-r3-b",
            "token": [
                "access_token": "ya29.r5b-case",
                "refresh_token": "1//r5b-case",
                "email": "R3-USER-B@EXAMPLE.INVALID"
            ]
        ]
        let r5AliasHomeOk = tempRoot.appendingPathComponent("r5-alias-case-ok", isDirectory: true)
        let r5AliasSupOk = r5AliasHomeOk.appendingPathComponent("Library/Application Support/Antigravity", isDirectory: true)
        try fm.createDirectory(at: r5AliasSupOk, withIntermediateDirectories: true)
        try Data("\(scopeB)\n".utf8).write(to: r5AliasSupOk.appendingPathComponent("credential-user-scope"))
        let r5AliasUniOk = AntigravityAccountSwitcher.testUnifiedKeyringFilePath(homeDirectory: r5AliasHomeOk.path)
        try fm.createDirectory(at: URL(fileURLWithPath: r5AliasUniOk).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(AntigravityAccountSwitcher.encodeKeyringSecret(
            try JSONSerialization.data(withJSONObject: ["scopes": [scopeB: r5NoTokenCaseSame]])
        ).utf8).write(to: URL(fileURLWithPath: r5AliasUniOk))
        let r5AliasCandsOk = await ProviderAuthManager.discoverAntigravityCandidatesAsync(homeDirectory: r5AliasHomeOk.path, probeLiveSession: { nil })
        check(AntigravityAccountSwitcher.detectActiveAccount(homeDirectory: r5AliasHomeOk.path)?.email == "R3-User-B@Example.Invalid"
                && r5AliasCandsOk.count == 1
                && r5AliasCandsOk[0].workspaceId == "proj-r3-b",
              "[R5 #1] Passing control: scoped B without id_token and case-only email aliases resolves B")

        // (14) R5 #1: Outer vs nested concrete project_id mismatch fails closed, while blank/case-equivalent/sentinel controls pass
        let r5ProjConflictRecord: [String: Any] = [
            "id_token_email": "r3-user-b@example.invalid",
            "id_token": jwtB,
            "project_id": "proj-r3-a",
            "token": [
                "access_token": "ya29.r5proj-bad",
                "refresh_token": "1//r5proj-bad",
                "project_id": "proj-r3-b"
            ]
        ]
        let r5ProjHomeBad = tempRoot.appendingPathComponent("r5-proj-conflict", isDirectory: true)
        let r5ProjSupBad = r5ProjHomeBad.appendingPathComponent("Library/Application Support/Antigravity", isDirectory: true)
        try fm.createDirectory(at: r5ProjSupBad, withIntermediateDirectories: true)
        try Data("\(scopeB)\n".utf8).write(to: r5ProjSupBad.appendingPathComponent("credential-user-scope"))
        let r5ProjUniBad = AntigravityAccountSwitcher.testUnifiedKeyringFilePath(homeDirectory: r5ProjHomeBad.path)
        try fm.createDirectory(at: URL(fileURLWithPath: r5ProjUniBad).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(AntigravityAccountSwitcher.encodeKeyringSecret(try JSONSerialization.data(withJSONObject: r5ProjConflictRecord)).utf8)
            .write(to: URL(fileURLWithPath: r5ProjUniBad))
        let r5ProjStBad = r5ProjHomeBad.appendingPathComponent(".gemini/jetski-standalone-oauth-token")
        try JSONSerialization.data(withJSONObject: recordB).write(to: r5ProjStBad)
        try fm.setAttributes([.modificationDate: Date().addingTimeInterval(600)], ofItemAtPath: r5ProjStBad.path)
        let r5ProjCandsBad = await ProviderAuthManager.discoverAntigravityCandidatesAsync(homeDirectory: r5ProjHomeBad.path, probeLiveSession: { nil })
        check(AntigravityAccountSwitcher.detectActiveAccount(homeDirectory: r5ProjHomeBad.path) == nil && r5ProjCandsBad.isEmpty,
              "[R5 #1] Conflicting outer vs nested concrete project_id fails closed even beside newer standalone B")

        // (14b) Passing controls: blank outer / case-equivalent / sentinel + concrete nested
        var r5ProjBlankOuter = r5ProjConflictRecord
        r5ProjBlankOuter["project_id"] = "   "
        var r5ProjCaseEq = r5ProjConflictRecord
        r5ProjCaseEq["project_id"] = "Proj-R3-B"
        var r5ProjSentinelOuter = r5ProjConflictRecord
        r5ProjSentinelOuter["project_id"] = "aicode-consumers"
        let r5ProjSentinelOnly: [String: Any] = [
            "id_token_email": "r3-user-b@example.invalid",
            "id_token": jwtB,
            "project_id": "aicode-consumers",
            "token": ["access_token": "ya29.r5proj-sent", "refresh_token": "1//r5proj-sent"]
        ]
        for (label, payload, expectedWorkspace, expectDetectProject) in [
            ("blank-outer", r5ProjBlankOuter, "proj-r3-b", "proj-r3-b"),
            ("case-eq", r5ProjCaseEq, "proj-r3-b", "Proj-R3-B"),
            ("sentinel-outer", r5ProjSentinelOuter, "proj-r3-b", "proj-r3-b"),
            ("sentinel-only", r5ProjSentinelOnly, nil, "aicode-consumers")
        ] as [(String, [String: Any], String?, String)] {
            let pHome = tempRoot.appendingPathComponent("r5-proj-ok-\(label)", isDirectory: true)
            let pSup = pHome.appendingPathComponent("Library/Application Support/Antigravity", isDirectory: true)
            try fm.createDirectory(at: pSup, withIntermediateDirectories: true)
            try Data("\(scopeB)\n".utf8).write(to: pSup.appendingPathComponent("credential-user-scope"))
            let pUni = AntigravityAccountSwitcher.testUnifiedKeyringFilePath(homeDirectory: pHome.path)
            try fm.createDirectory(at: URL(fileURLWithPath: pUni).deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(AntigravityAccountSwitcher.encodeKeyringSecret(try JSONSerialization.data(withJSONObject: payload)).utf8)
                .write(to: URL(fileURLWithPath: pUni))
            let pLive = await AntigravityAccountSwitcher.detectActiveAccountLive(homeDirectory: pHome.path, probeLiveSession: { nil })
            let pCands = await ProviderAuthManager.discoverAntigravityCandidatesAsync(homeDirectory: pHome.path, probeLiveSession: { nil })
            check(pLive?.projectId == expectDetectProject
                    && pCands.count == 1
                    && pCands[0].workspaceId == expectedWorkspace,
                  "[R5 #1] Project ID control \(label) resolves B with expected workspace")
        }

        // (15) R5 #2: Selector-only drift on lone unboundFlatA rejects Connect with candidate_changed & zero files; stable A->A and nil->nil pass
        let r5DriftHomeA = tempRoot.appendingPathComponent("r5-selector-drift-unbound", isDirectory: true)
        let r5DriftSupA = r5DriftHomeA.appendingPathComponent("Library/Application Support/Antigravity", isDirectory: true)
        try fm.createDirectory(at: r5DriftSupA, withIntermediateDirectories: true)
        let r5DriftScopeA = r5DriftSupA.appendingPathComponent("credential-user-scope")
        try Data("\(scopeA)\n".utf8).write(to: r5DriftScopeA)
        let r5DriftUniA = AntigravityAccountSwitcher.testUnifiedKeyringFilePath(homeDirectory: r5DriftHomeA.path)
        try fm.createDirectory(at: URL(fileURLWithPath: r5DriftUniA).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(AntigravityAccountSwitcher.encodeKeyringSecret(try JSONSerialization.data(withJSONObject: unboundFlatA)).utf8)
            .write(to: URL(fileURLWithPath: r5DriftUniA))
        let r5CandsA = await ProviderAuthManager.discoverAntigravityCandidatesAsync(homeDirectory: r5DriftHomeA.path, probeLiveSession: { nil })
        check(r5CandsA.count == 1
                && r5CandsA[0].storageUserScope == scopeA
                && r5CandsA[0].sessionFingerprint == "r3-user-a@example.invalid",
              "[R5 #2] Unbound flat A captures in-memory storageUserScope without polluting fingerprint")

        let savedHomeR5 = ProbeFixture.homePath
        let savedProviderR5 = ProbeFixture.agyProvider

        // (15a) Overwrite selector A -> B leaving unboundFlatA untouched -> candidate_changed, 0 new files
        try Data("\(scopeB)\n".utf8).write(to: r5DriftScopeA)
        ProbeFixture.homePath = r5DriftHomeA.path
        ProbeFixture.agyProvider = AntigravityProvider(homeDirectory: r5DriftHomeA.path, localQuotaReader: nil)
        let managedBeforeR5a = (try? fm.contentsOfDirectory(atPath: importedDir.path)) ?? []
        var r5aRejectedChanged = false
        do {
            _ = try await ProviderAuthManager.authenticateCandidate(
                r5CandsA[0],
                localOnly: true,
                allowLocalMetadataFallback: true
            )
        } catch let err as ProviderError where err.code == "candidate_changed" {
            r5aRejectedChanged = true
        }
        let managedAfterR5a = (try? fm.contentsOfDirectory(atPath: importedDir.path)) ?? []
        let stagingAfterR5a = (try? fm.contentsOfDirectory(atPath: try ProviderManagedImportStore.stagingRootDirectory().path)) ?? []
        check(r5aRejectedChanged && managedAfterR5a == managedBeforeR5a && stagingAfterR5a.isEmpty,
              "[R5 #2] Changing only credential-user-scope A->B on lone unboundFlatA rejects Connect with candidate_changed & 0 files")

        // (15b) Deleting selector (lost selector) on lone unboundFlatA -> candidate_changed, 0 new files
        try? fm.removeItem(at: r5DriftScopeA)
        var r5bRejectedLost = false
        do {
            _ = try await ProviderAuthManager.authenticateCandidate(
                r5CandsA[0],
                localOnly: true,
                allowLocalMetadataFallback: true
            )
        } catch let err as ProviderError where err.code == "candidate_changed" {
            r5bRejectedLost = true
        }
        let managedAfterR5b = (try? fm.contentsOfDirectory(atPath: importedDir.path)) ?? []
        let stagingAfterR5b = (try? fm.contentsOfDirectory(atPath: try ProviderManagedImportStore.stagingRootDirectory().path)) ?? []
        check(r5bRejectedLost && managedAfterR5b == managedBeforeR5a && stagingAfterR5b.isEmpty,
              "[R5 #2] Losing credential-user-scope on previously selected unboundFlatA rejects Connect with candidate_changed & 0 files")

        // (15c) Passing control: stable A -> A succeeds and writes zero selector field into managed JSON
        try Data("\(scopeA)\n".utf8).write(to: r5DriftScopeA)
        let (r5StableCred, _) = try await ProviderAuthManager.authenticateCandidate(
            r5CandsA[0],
            localOnly: true,
            allowLocalMetadataFallback: true
        )
        let r5StableText = (try? String(contentsOfFile: r5StableCred.credential, encoding: .utf8)) ?? ""
        let stagingAfterR5c = (try? fm.contentsOfDirectory(atPath: try ProviderManagedImportStore.stagingRootDirectory().path)) ?? []
        check(r5StableCred.accountLabel == "r3-user-a@example.invalid"
                && !r5StableText.contains("storageUserScope")
                && !r5StableText.contains(scopeA)
                && stagingAfterR5c.isEmpty,
              "[R5 #2] Passing control: unchanged selector A->A connects unboundFlatA without persisting selector")

        // (15d) Passing control: legacy no-selector nil -> nil still succeeds
        let r5LegacyNilHome = tempRoot.appendingPathComponent("r5-legacy-nil-scope", isDirectory: true)
        let r5LegacyNilUni = AntigravityAccountSwitcher.testUnifiedKeyringFilePath(homeDirectory: r5LegacyNilHome.path)
        try fm.createDirectory(at: URL(fileURLWithPath: r5LegacyNilUni).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(AntigravityAccountSwitcher.encodeKeyringSecret(try JSONSerialization.data(withJSONObject: unboundFlatA)).utf8)
            .write(to: URL(fileURLWithPath: r5LegacyNilUni))
        let r5LegacyCands = await ProviderAuthManager.discoverAntigravityCandidatesAsync(homeDirectory: r5LegacyNilHome.path, probeLiveSession: { nil })
        ProbeFixture.homePath = r5LegacyNilHome.path
        ProbeFixture.agyProvider = AntigravityProvider(homeDirectory: r5LegacyNilHome.path, localQuotaReader: nil)
        let (r5LegacyCred, _) = try await ProviderAuthManager.authenticateCandidate(
            r5LegacyCands[0],
            localOnly: true,
            allowLocalMetadataFallback: true
        )
        let stagingAfterR5d = (try? fm.contentsOfDirectory(atPath: try ProviderManagedImportStore.stagingRootDirectory().path)) ?? []
        check(r5LegacyCands.count == 1
                && r5LegacyCands[0].storageUserScope == nil
                && r5LegacyCred.accountLabel == "r3-user-a@example.invalid"
                && stagingAfterR5d.isEmpty,
              "[R5 #2] Passing control: stable nil->nil legacy fallback still connects")

        // (16) R5 #2: Matching flat A -> switch selector to B + strip id_token (unboundFlatA) -> candidate_changed & 0 files (with and without standalone B)
        for withStandaloneB in [false, true] {
            let r5StripHome = tempRoot.appendingPathComponent("r5-strip-idtoken-\(withStandaloneB ? "with-b" : "alone")", isDirectory: true)
            let r5StripSup = r5StripHome.appendingPathComponent("Library/Application Support/Antigravity", isDirectory: true)
            try fm.createDirectory(at: r5StripSup, withIntermediateDirectories: true)
            let r5StripScope = r5StripSup.appendingPathComponent("credential-user-scope")
            try Data("\(scopeA)\n".utf8).write(to: r5StripScope)
            let r5StripUni = AntigravityAccountSwitcher.testUnifiedKeyringFilePath(homeDirectory: r5StripHome.path)
            try fm.createDirectory(at: URL(fileURLWithPath: r5StripUni).deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(AntigravityAccountSwitcher.encodeKeyringSecret(try JSONSerialization.data(withJSONObject: recordA)).utf8)
                .write(to: URL(fileURLWithPath: r5StripUni))
            let r5StripInitCands = await ProviderAuthManager.discoverAntigravityCandidatesAsync(homeDirectory: r5StripHome.path, probeLiveSession: { nil })
            check(r5StripInitCands.count == 1 && r5StripInitCands[0].storageUserScope == scopeA,
                  "[R5 #2] Initial matching flat A discovery records scopeA (standaloneB=\(withStandaloneB))")

            try Data("\(scopeB)\n".utf8).write(to: r5StripScope)
            try Data(AntigravityAccountSwitcher.encodeKeyringSecret(try JSONSerialization.data(withJSONObject: unboundFlatA)).utf8)
                .write(to: URL(fileURLWithPath: r5StripUni))
            if withStandaloneB {
                let stB = r5StripHome.appendingPathComponent(".gemini/jetski-standalone-oauth-token")
                try fm.createDirectory(at: stB.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONSerialization.data(withJSONObject: recordB).write(to: stB)
            }
            ProbeFixture.homePath = r5StripHome.path
            ProbeFixture.agyProvider = AntigravityProvider(homeDirectory: r5StripHome.path, localQuotaReader: nil)
            let managedBeforeStrip = (try? fm.contentsOfDirectory(atPath: importedDir.path)) ?? []
            var stripRejectedChanged = false
            do {
                _ = try await ProviderAuthManager.authenticateCandidate(
                    r5StripInitCands[0],
                    localOnly: true,
                    allowLocalMetadataFallback: true
                )
            } catch let err as ProviderError where err.code == "candidate_changed" {
                stripRejectedChanged = true
            }
            let managedAfterStrip = (try? fm.contentsOfDirectory(atPath: importedDir.path)) ?? []
            let stagingAfterStrip = (try? fm.contentsOfDirectory(atPath: try ProviderManagedImportStore.stagingRootDirectory().path)) ?? []
            check(stripRejectedChanged && managedAfterStrip == managedBeforeStrip && stagingAfterStrip.isEmpty,
                  "[R5 #2] Selector A->B + stripped id_token rejects Connect with candidate_changed & 0 files (standaloneB=\(withStandaloneB))")
        }

        // (17) R6 #1: Nil-payload selector drift & lost selector with scripted live IDE recovery
        let savedHomeR6 = savedHomeR5
        let savedProviderR6 = savedProviderR5
        final class R6Counter: @unchecked Sendable { var value = 0 }
        func makeScriptedR6Reader(
            statuses: [(email: String, project: String?)],
            summaryProject: String? = nil,
            summaryEmail: String? = nil
        ) -> AntigravityLocalQuotaReader {
            let statusIdx = R6Counter()
            return AntigravityLocalQuotaReader(
                listProcesses: { [.init(pid: 97, csrfToken: "tok-r6", preferredPorts: [19997])] },
                listPorts: { _ in [] },
                callRPC: { _, method, _, _ in
                    if method.hasSuffix("GetUserStatus") {
                        guard !statuses.isEmpty else { return nil }
                        let i = min(statusIdx.value, statuses.count - 1)
                        statusIdx.value += 1
                        var userStatus: [String: Any] = [
                            "email": statuses[i].email,
                            "userTier": ["id": "g1-pro-tier", "name": "Google AI Pro"]
                        ]
                        if let proj = statuses[i].project {
                            userStatus["cloudaicompanionProject"] = proj
                        }
                        return ["userStatus": userStatus]
                    }
                    var payload: [String: Any] = [
                        "groups": [["displayName": "Gemini", "buckets": [["bucketId": "g-5h", "remainingFraction": 0.72, "resetTime": "2027-01-01T00:00:00Z"]]]]
                    ]
                    if let sEmail = summaryEmail { payload["email"] = sEmail }
                    if let sProj = summaryProject { payload["cloudaicompanionProject"] = sProj }
                    return ["response": payload]
                }
            )
        }

        // (17a) Flat A (recordA with jwtA) under selector A -> selector B (nil storagePayload) + scripted [A/projA, B/projB] -> candidate_changed, 0 files
        let r6NilDriftHome = tempRoot.appendingPathComponent("r6-nil-payload-drift", isDirectory: true)
        let r6NilDriftSup = r6NilDriftHome.appendingPathComponent("Library/Application Support/Antigravity", isDirectory: true)
        try fm.createDirectory(at: r6NilDriftSup, withIntermediateDirectories: true)
        let r6NilDriftScope = r6NilDriftSup.appendingPathComponent("credential-user-scope")
        try Data("\(scopeA)\n".utf8).write(to: r6NilDriftScope)
        let r6NilDriftUni = AntigravityAccountSwitcher.testUnifiedKeyringFilePath(homeDirectory: r6NilDriftHome.path)
        try fm.createDirectory(at: URL(fileURLWithPath: r6NilDriftUni).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(AntigravityAccountSwitcher.encodeKeyringSecret(try JSONSerialization.data(withJSONObject: recordA)).utf8)
            .write(to: URL(fileURLWithPath: r6NilDriftUni))
        let r6InitCands17a = await ProviderAuthManager.discoverAntigravityCandidatesAsync(homeDirectory: r6NilDriftHome.path, probeLiveSession: { nil })
        check(r6InitCands17a.count == 1 && r6InitCands17a[0].storageUserScope == scopeA,
              "[R6 #1] Initial flat A discovery under selector A captures scopeA")

        try Data("\(scopeB)\n".utf8).write(to: r6NilDriftScope)
        check(AntigravityAccountSwitcher.discoverIDECandidatePayload(homeDirectory: r6NilDriftHome.path) == nil,
              "[R6 #1] Selector A->B with A id_token makes storagePayload nil")
        ProbeFixture.homePath = r6NilDriftHome.path
        ProbeFixture.agyProvider = AntigravityProvider(
            homeDirectory: r6NilDriftHome.path,
            localQuotaReader: makeScriptedR6Reader(statuses: [
                ("r3-user-a@example.invalid", "proj-r3-a"),
                ("r3-user-b@example.invalid", "proj-r3-b")
            ])
        )
        let managedBefore17a = (try? fm.contentsOfDirectory(atPath: importedDir.path)) ?? []
        var r6Rejected17a = false
        do {
            _ = try await ProviderAuthManager.authenticateCandidate(
                r6InitCands17a[0],
                localOnly: true,
                allowLocalMetadataFallback: true
            )
        } catch let err as ProviderError where err.code == "candidate_changed" {
            r6Rejected17a = true
        }
        let managedAfter17a = (try? fm.contentsOfDirectory(atPath: importedDir.path)) ?? []
        let stagingAfter17a = (try? fm.contentsOfDirectory(atPath: try ProviderManagedImportStore.stagingRootDirectory().path)) ?? []
        check(r6Rejected17a && managedAfter17a == managedBefore17a && stagingAfter17a.isEmpty,
              "[R6 #1] Nil storagePayload after selector A->B rejects Connect before staging with 0 files")

        // (17b) Two-entry map under selector A -> delete selector file (nil storagePayload) + scripted [A/projA] -> candidate_changed, 0 files
        let r6LostHome = tempRoot.appendingPathComponent("r6-nil-payload-lost-selector", isDirectory: true)
        let r6LostSup = r6LostHome.appendingPathComponent("Library/Application Support/Antigravity", isDirectory: true)
        try fm.createDirectory(at: r6LostSup, withIntermediateDirectories: true)
        let r6LostScope = r6LostSup.appendingPathComponent("credential-user-scope")
        try Data("\(scopeA)\n".utf8).write(to: r6LostScope)
        let r6LostUni = AntigravityAccountSwitcher.testUnifiedKeyringFilePath(homeDirectory: r6LostHome.path)
        try fm.createDirectory(at: URL(fileURLWithPath: r6LostUni).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(AntigravityAccountSwitcher.encodeKeyringSecret(
            try JSONSerialization.data(withJSONObject: ["scopes": [scopeA: recordA, scopeB: recordB]])
        ).utf8).write(to: URL(fileURLWithPath: r6LostUni))
        let r6InitCands17b = await ProviderAuthManager.discoverAntigravityCandidatesAsync(homeDirectory: r6LostHome.path, probeLiveSession: { nil })
        try? fm.removeItem(at: r6LostScope)
        check(r6InitCands17b.count == 1
                && r6InitCands17b[0].storageUserScope == scopeA
                && AntigravityAccountSwitcher.discoverIDECandidatePayload(homeDirectory: r6LostHome.path) == nil,
              "[R6 #1] Lost selector with 2-entry scope map yields nil storagePayload")
        ProbeFixture.homePath = r6LostHome.path
        ProbeFixture.agyProvider = AntigravityProvider(
            homeDirectory: r6LostHome.path,
            localQuotaReader: makeScriptedR6Reader(statuses: [("r3-user-a@example.invalid", "proj-r3-a")])
        )
        let managedBefore17b = (try? fm.contentsOfDirectory(atPath: importedDir.path)) ?? []
        var r6Rejected17b = false
        do {
            _ = try await ProviderAuthManager.authenticateCandidate(
                r6InitCands17b[0],
                localOnly: true,
                allowLocalMetadataFallback: true
            )
        } catch let err as ProviderError where err.code == "candidate_changed" {
            r6Rejected17b = true
        }
        let managedAfter17b = (try? fm.contentsOfDirectory(atPath: importedDir.path)) ?? []
        let stagingAfter17b = (try? fm.contentsOfDirectory(atPath: try ProviderManagedImportStore.stagingRootDirectory().path)) ?? []
        check(r6Rejected17b && managedAfter17b == managedBefore17b && stagingAfter17b.isEmpty,
              "[R6 #1] Lost selector with nil storagePayload rejects Connect with candidate_changed & 0 files")

        // (17c) Unbound flat A + selector A->B + scripted [A/projA] -> candidate_changed, 0 files
        try Data("\(scopeB)\n".utf8).write(to: r5DriftScopeA)
        ProbeFixture.homePath = r5DriftHomeA.path
        ProbeFixture.agyProvider = AntigravityProvider(
            homeDirectory: r5DriftHomeA.path,
            localQuotaReader: makeScriptedR6Reader(statuses: [("r3-user-a@example.invalid", "proj-r3-a")])
        )
        let managedBefore17c = (try? fm.contentsOfDirectory(atPath: importedDir.path)) ?? []
        var r6Rejected17c = false
        do {
            _ = try await ProviderAuthManager.authenticateCandidate(
                r5CandsA[0],
                localOnly: true,
                allowLocalMetadataFallback: true
            )
        } catch let err as ProviderError where err.code == "candidate_changed" {
            r6Rejected17c = true
        }
        let managedAfter17c = (try? fm.contentsOfDirectory(atPath: importedDir.path)) ?? []
        let stagingAfter17c = (try? fm.contentsOfDirectory(atPath: try ProviderManagedImportStore.stagingRootDirectory().path)) ?? []
        check(r6Rejected17c && managedAfter17c == managedBefore17c && stagingAfter17c.isEmpty,
              "[R6 #1] Selector A->B on unboundFlatA rejects even when scripted live IDE returns A")

        // (18) R6 #1: Live IDE identity contradiction while storage & selector stay at A ([B, B] and [A, B]) + stable passing controls
        try Data("\(scopeA)\n".utf8).write(to: r6NilDriftScope)
        let r6StableA = await ProviderAuthManager.discoverAntigravityCandidatesAsync(homeDirectory: r6NilDriftHome.path, probeLiveSession: { nil })
        for (label, statuses) in [
            ("live-B-both", [("r3-user-b@example.invalid", "proj-r3-b"), ("r3-user-b@example.invalid", "proj-r3-b")]),
            ("live-A-then-B", [("r3-user-a@example.invalid", "proj-r3-a"), ("r3-user-b@example.invalid", "proj-r3-b")])
        ] as [(String, [(email: String, project: String?)])] {
            ProbeFixture.homePath = r6NilDriftHome.path
            ProbeFixture.agyProvider = AntigravityProvider(
                homeDirectory: r6NilDriftHome.path,
                localQuotaReader: makeScriptedR6Reader(statuses: statuses)
            )
            let managedBefore18 = (try? fm.contentsOfDirectory(atPath: importedDir.path)) ?? []
            var r6Rejected18 = false
            do {
                _ = try await ProviderAuthManager.authenticateCandidate(
                    r6StableA[0],
                    localOnly: true,
                    allowLocalMetadataFallback: true
                )
            } catch let err as ProviderError where err.code == "candidate_changed" {
                r6Rejected18 = true
            }
            let managedAfter18 = (try? fm.contentsOfDirectory(atPath: importedDir.path)) ?? []
            let stagingAfter18 = (try? fm.contentsOfDirectory(atPath: try ProviderManagedImportStore.stagingRootDirectory().path)) ?? []
            check(r6Rejected18 && managedAfter18 == managedBefore18 && stagingAfter18.isEmpty,
                  "[R6 #1] Storage A + selector A rejects live contradiction \(label) with candidate_changed & cleans up copied managed file")
        }

        // (18c) Passing controls: stable matching live Connect (A/projA) & stable offline Connect (A->A) succeed
        ProbeFixture.homePath = r6NilDriftHome.path
        ProbeFixture.agyProvider = AntigravityProvider(
            homeDirectory: r6NilDriftHome.path,
            localQuotaReader: makeScriptedR6Reader(
                statuses: [
                    ("r3-user-a@example.invalid", "proj-r3-a"),
                    ("r3-user-a@example.invalid", "proj-r3-a")
                ],
                summaryProject: "proj-r3-a",
                summaryEmail: "r3-user-a@example.invalid"
            )
        )
        let (r6LiveOkCred, r6LiveOkUsage) = try await ProviderAuthManager.authenticateCandidate(
            r6StableA[0],
            localOnly: true,
            allowLocalMetadataFallback: true
        )
        let r6LiveQuotaSrc = r6LiveOkUsage.extra["quotaSource"]?.value as? String
        ProbeFixture.agyProvider = AntigravityProvider(homeDirectory: r6NilDriftHome.path, localQuotaReader: nil)
        let (r6OfflineOkCred, r6OfflineOkUsage) = try await ProviderAuthManager.authenticateCandidate(
            r6StableA[0],
            localOnly: true,
            allowLocalMetadataFallback: true
        )
        check(r6LiveOkCred.accountLabel == "r3-user-a@example.invalid"
                && r6LiveQuotaSrc == "groups"
                && r6OfflineOkCred.accountLabel == "r3-user-a@example.invalid"
                && (r6OfflineOkUsage.extra["snapshotState"]?.value as? String) == "pending",
              "[R6 #1] Passing controls: matching live Connect returns groups and genuinely offline A->A falls back to pending")

        // (19) R6 #2: Email used as project_id placeholder (no nested project) + email-outer/concrete-nested control
        let r6EmailProjRecord: [String: Any] = [
            "id_token_email": "r3-user-b@example.invalid",
            "id_token": jwtB,
            "project_id": "r3-user-b@example.invalid",
            "token": [
                "access_token": "ya29.r6emailproj",
                "refresh_token": "1//r6emailproj"
            ]
        ]
        let r6EmailProjHome = tempRoot.appendingPathComponent("r6-email-project-placeholder", isDirectory: true)
        let r6EmailProjSup = r6EmailProjHome.appendingPathComponent("Library/Application Support/Antigravity", isDirectory: true)
        try fm.createDirectory(at: r6EmailProjSup, withIntermediateDirectories: true)
        try Data("\(scopeB)\n".utf8).write(to: r6EmailProjSup.appendingPathComponent("credential-user-scope"))
        let r6EmailProjUni = AntigravityAccountSwitcher.testUnifiedKeyringFilePath(homeDirectory: r6EmailProjHome.path)
        try fm.createDirectory(at: URL(fileURLWithPath: r6EmailProjUni).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(AntigravityAccountSwitcher.encodeKeyringSecret(try JSONSerialization.data(withJSONObject: r6EmailProjRecord)).utf8)
            .write(to: URL(fileURLWithPath: r6EmailProjUni))

        let r6EmailProjDetect = await AntigravityAccountSwitcher.detectActiveAccountLive(homeDirectory: r6EmailProjHome.path, probeLiveSession: { nil })
        let r6EmailProjCands = await ProviderAuthManager.discoverAntigravityCandidatesAsync(homeDirectory: r6EmailProjHome.path, probeLiveSession: { nil })
        check(r6EmailProjDetect?.account.email == "r3-user-b@example.invalid"
                && r6EmailProjDetect?.projectId == nil
                && r6EmailProjDetect?.isWorkspaceVerified == false
                && r6EmailProjCands.count == 1
                && r6EmailProjCands[0].workspaceId == nil
                && r6EmailProjCands[0].id == "antigravity:antigravity-ide:r3-user-b@example.invalid",
              "[R6 #2] Email-shaped project_id resolves nil project (unverified consumer, no # suffix)")

        ProbeFixture.homePath = r6EmailProjHome.path
        ProbeFixture.agyProvider = AntigravityProvider(
            homeDirectory: r6EmailProjHome.path,
            localQuotaReader: makeScriptedR6Reader(
                statuses: [("r3-user-b@example.invalid", nil), ("r3-user-b@example.invalid", nil)],
                summaryProject: nil,
                summaryEmail: "r3-user-b@example.invalid"
            )
        )
        let (r6EmailProjCred, r6EmailProjUsage) = try await ProviderAuthManager.authenticateCandidate(
            r6EmailProjCands[0],
            localOnly: true,
            allowLocalMetadataFallback: true
        )
        let r6EmailProjJSONData = try Data(contentsOf: URL(fileURLWithPath: r6EmailProjCred.credential))
        let r6EmailProjJSON = try JSONSerialization.jsonObject(with: r6EmailProjJSONData) as? [String: Any]
        check((r6EmailProjUsage.extra["quotaSource"]?.value as? String) == "groups"
                && r6EmailProjCred.metadata["projectId"] == nil
                && r6EmailProjCred.metadata["project_id"] == nil
                && r6EmailProjJSON?["project_id"] == nil,
              "[R6 #2] Consumer with email-shaped project placeholder connects with grouped quota and nil stored project")

        // (19b) Passing control: email outer + concrete nested -> concrete nested project
        let r6EmailOuterNestedRecord: [String: Any] = [
            "id_token_email": "r3-user-b@example.invalid",
            "id_token": jwtB,
            "project_id": "r3-user-b@example.invalid",
            "token": [
                "access_token": "ya29.r6emailnested",
                "refresh_token": "1//r6emailnested",
                "project_id": "proj-r3-b"
            ]
        ]
        let r6EmailOuterHome = tempRoot.appendingPathComponent("r6-email-outer-nested-proj", isDirectory: true)
        let r6EmailOuterSup = r6EmailOuterHome.appendingPathComponent("Library/Application Support/Antigravity", isDirectory: true)
        try fm.createDirectory(at: r6EmailOuterSup, withIntermediateDirectories: true)
        try Data("\(scopeB)\n".utf8).write(to: r6EmailOuterSup.appendingPathComponent("credential-user-scope"))
        let r6EmailOuterUni = AntigravityAccountSwitcher.testUnifiedKeyringFilePath(homeDirectory: r6EmailOuterHome.path)
        try fm.createDirectory(at: URL(fileURLWithPath: r6EmailOuterUni).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(AntigravityAccountSwitcher.encodeKeyringSecret(try JSONSerialization.data(withJSONObject: r6EmailOuterNestedRecord)).utf8)
            .write(to: URL(fileURLWithPath: r6EmailOuterUni))
        let r6EmailOuterDetect = await AntigravityAccountSwitcher.detectActiveAccountLive(homeDirectory: r6EmailOuterHome.path, probeLiveSession: { nil })
        let r6EmailOuterCands = await ProviderAuthManager.discoverAntigravityCandidatesAsync(homeDirectory: r6EmailOuterHome.path, probeLiveSession: { nil })
        check(r6EmailOuterDetect?.projectId == "proj-r3-b"
                && r6EmailOuterDetect?.isWorkspaceVerified == true
                && r6EmailOuterCands.count == 1
                && r6EmailOuterCands[0].workspaceId == "proj-r3-b",
              "[R6 #2] Passing control: email-outer + concrete nested project_id preserves concrete workspace")

        // (20) R7 #1 & #2: Quota summary conflicts, first-read concrete project mismatch -> offline, and sessionCacheTTL=2.0 matrix
        let savedImportRootR7 = ProviderManagedImportStore.customRoot
        func makeScriptedR7Reader(
            statuses: [(email: String, project: String?)?],
            summary: (email: String?, project: String?)?
        ) -> AntigravityLocalQuotaReader {
            let statusIdx = R6Counter()
            return AntigravityLocalQuotaReader(
                listProcesses: { [.init(pid: 97, csrfToken: "tok-r7", preferredPorts: [19997])] },
                listPorts: { _ in [] },
                callRPC: { _, method, _, _ in
                    if method.hasSuffix("GetUserStatus") {
                        let i = statusIdx.value
                        statusIdx.value += 1
                        guard i < statuses.count, let entry = statuses[i] else {
                            return nil
                        }
                        var userStatus: [String: Any] = [
                            "email": entry.email,
                            "userTier": ["id": "g1-pro-tier", "name": "Google AI Pro"]
                        ]
                        if let proj = entry.project {
                            userStatus["cloudaicompanionProject"] = proj
                        }
                        return ["userStatus": userStatus]
                    }
                    guard let summary else { return nil }
                    var payload: [String: Any] = [
                        "groups": [["displayName": "Gemini", "buckets": [["bucketId": "g-5h", "remainingFraction": 0.72, "resetTime": "2027-01-01T00:00:00Z"]]]]
                    ]
                    if let sEmail = summary.email { payload["email"] = sEmail }
                    if let sProj = summary.project { payload["cloudaicompanionProject"] = sProj }
                    return ["response": payload]
                },
                sessionCacheTTL: 2.0
            )
        }

        func runR7ConnectCase(
            _ label: String,
            statuses: [(email: String, project: String?)?],
            summary: (email: String?, project: String?)?
        ) async throws -> (errorCode: String?, quotaSource: String?, snapshotState: String?, managedCount: Int, stagingCount: Int) {
            let caseRoot = tempRoot.appendingPathComponent("r7-case-\(label)", isDirectory: true)
            try fm.createDirectory(at: caseRoot, withIntermediateDirectories: true)
            ProviderManagedImportStore.customRoot = caseRoot
            ProbeFixture.homePath = r6NilDriftHome.path
            ProbeFixture.agyProvider = AntigravityProvider(
                homeDirectory: r6NilDriftHome.path,
                localQuotaReader: makeScriptedR7Reader(statuses: statuses, summary: summary)
            )
            var errorCode: String?
            var quotaSource: String?
            var snapshotState: String?
            do {
                let (_, usage) = try await ProviderAuthManager.authenticateCandidate(
                    r6StableA[0],
                    localOnly: true,
                    allowLocalMetadataFallback: true
                )
                quotaSource = usage.extra["quotaSource"]?.value as? String
                snapshotState = usage.extra["snapshotState"]?.value as? String
            } catch let err as ProviderError {
                errorCode = err.code
            }
            let caseManagedDir = try ProviderManagedImportStore.managedImportsRootDirectory().appendingPathComponent("antigravity")
            let caseStagingDir = try ProviderManagedImportStore.stagingRootDirectory()
            let managedCount = ((try? fm.contentsOfDirectory(atPath: caseManagedDir.path)) ?? []).count
            let stagingCount = ((try? fm.contentsOfDirectory(atPath: caseStagingDir.path)) ?? []).count
            return (errorCode, quotaSource, snapshotState, managedCount, stagingCount)
        }

        let emailA = "r3-user-a@example.invalid"
        let emailB = "r3-user-b@example.invalid"
        let projP = "proj-r3-a"
        let projQ = "proj-r3-b"

        let r7RejectionMatrix: [(String, [(email: String, project: String?)?], (email: String?, project: String?)?)] = [
            ("summary-b-p", [(emailA, projP), (emailA, projP)], (emailB, projP)),
            ("summary-a-q", [(emailA, projP), (emailA, projP)], (emailA, projQ)),
            ("status-a-nil-summary-b-q", [(emailA, nil), (emailA, nil)], (emailB, projQ)),
            ("status-a-q-then-offline", [(emailA, projQ)], nil),
            ("status-a-p-then-b-q", [(emailA, projP), (emailB, projQ)], nil),
            ("status-a-p-a-p-then-b-q-identityless-summary", [(emailA, projP), (emailA, projP), (emailB, projQ)], (nil, nil)),
            ("status-a-q-throughout", [(emailA, projQ), (emailA, projQ)], nil),
            ("status-a-nil-summary-a-q", [(emailA, nil), (emailA, nil)], (emailA, projQ)),
            ("summary-anon-q-then-offline", [(emailA, projP), (emailA, projP)], (nil, projQ))
        ]
        for (caseLabel, statuses, summary) in r7RejectionMatrix {
            let outcome = try await runR7ConnectCase(caseLabel, statuses: statuses, summary: summary)
            check(outcome.errorCode == "candidate_changed" && outcome.managedCount == 0 && outcome.stagingCount == 0,
                  "[R7] \(caseLabel) rejects with candidate_changed and 0/0 managed/staging files (got code=\(outcome.errorCode ?? "nil"), m=\(outcome.managedCount), s=\(outcome.stagingCount))")
        }

        let r7LiveOk = try await runR7ConnectCase(
            "control-live-a-p",
            statuses: [(emailA, projP), (emailA, projP)],
            summary: (emailA, projP)
        )
        check(r7LiveOk.errorCode == nil && r7LiveOk.quotaSource == "groups" && r7LiveOk.managedCount == 1 && r7LiveOk.stagingCount == 0,
              "[R7] Control stable A/P + summary A/P returns groups with 1/0 managed/staging files")

        let r7OfflineOk = try await runR7ConnectCase(
            "control-offline-absent",
            statuses: [],
            summary: nil
        )
        check(r7OfflineOk.errorCode == nil && r7OfflineOk.snapshotState == "pending" && r7OfflineOk.managedCount == 1 && r7OfflineOk.stagingCount == 0,
              "[R7] Control genuinely offline throughout falls back to pending A/P with 1/0 managed/staging files")

        // (21) R8 (§20 #1 & #2): Conflicting status aliases (mixed A/B) and verified project-less consumer vs missing/unusable summary
        func statusDict(_ email: String, projectId: String? = nil, cloudProject: String? = nil) -> [String: Any] {
            var userStatus: [String: Any] = [
                "email": email,
                "userTier": ["id": "g1-pro-tier", "name": "Google AI Pro"]
            ]
            if let projectId { userStatus["projectId"] = projectId }
            if let cloudProject { userStatus["cloudaicompanionProject"] = cloudProject }
            return ["userStatus": userStatus]
        }

        func summaryDict(
            email: String? = nil,
            projectId: String? = nil,
            cloudProject: String? = nil,
            includeGroups: Bool = true
        ) -> [String: Any] {
            var payload: [String: Any] = [:]
            if includeGroups {
                payload["groups"] = [["displayName": "Gemini", "buckets": [["bucketId": "g-5h", "remainingFraction": 0.72, "resetTime": "2027-01-01T00:00:00Z"]]]]
            }
            if let email { payload["email"] = email }
            if let projectId { payload["projectId"] = projectId }
            if let cloudProject { payload["cloudaicompanionProject"] = cloudProject }
            return ["response": payload]
        }

        func makeScriptedRawR8Reader(
            statuses: [[String: Any]?],
            summaryPayload: [String: Any]?
        ) -> AntigravityLocalQuotaReader {
            let statusIdx = R6Counter()
            return AntigravityLocalQuotaReader(
                listProcesses: { [.init(pid: 97, csrfToken: "tok-r8", preferredPorts: [19997])] },
                listPorts: { _ in [] },
                callRPC: { _, method, _, _ in
                    if method.hasSuffix("GetUserStatus") {
                        let i = statusIdx.value
                        statusIdx.value += 1
                        guard i < statuses.count else { return nil }
                        return statuses[i]
                    }
                    return summaryPayload
                },
                sessionCacheTTL: 2.0
            )
        }

        func runR8RawConnectCase(
            _ label: String,
            statuses: [[String: Any]?],
            summaryPayload: [String: Any]?
        ) async throws -> (errorCode: String?, quotaSource: String?, snapshotState: String?, managedCount: Int, stagingCount: Int) {
            let caseRoot = tempRoot.appendingPathComponent("r8-case-\(label)", isDirectory: true)
            try fm.createDirectory(at: caseRoot, withIntermediateDirectories: true)
            ProviderManagedImportStore.customRoot = caseRoot
            ProbeFixture.homePath = r6NilDriftHome.path
            ProbeFixture.agyProvider = AntigravityProvider(
                homeDirectory: r6NilDriftHome.path,
                localQuotaReader: makeScriptedRawR8Reader(statuses: statuses, summaryPayload: summaryPayload)
            )
            var errorCode: String?
            var quotaSource: String?
            var snapshotState: String?
            do {
                let (_, usage) = try await ProviderAuthManager.authenticateCandidate(
                    r6StableA[0],
                    localOnly: true,
                    allowLocalMetadataFallback: true
                )
                quotaSource = usage.extra["quotaSource"]?.value as? String
                snapshotState = usage.extra["snapshotState"]?.value as? String
            } catch let err as ProviderError {
                errorCode = err.code
            }
            let caseManagedDir = try ProviderManagedImportStore.managedImportsRootDirectory().appendingPathComponent("antigravity")
            let caseStagingDir = try ProviderManagedImportStore.stagingRootDirectory()
            let managedCount = ((try? fm.contentsOfDirectory(atPath: caseManagedDir.path)) ?? []).count
            let stagingCount = ((try? fm.contentsOfDirectory(atPath: caseStagingDir.path)) ?? []).count
            return (errorCode, quotaSource, snapshotState, managedCount, stagingCount)
        }

        let statusAP = statusDict(emailA, cloudProject: projP)
        let statusANil = statusDict(emailA)
        let statusASentinel = statusDict(emailA, cloudProject: "aicode-consumers")
        let mixedB = statusDict(emailB, projectId: projP, cloudProject: projQ)
        let mixedA = statusDict(emailA, projectId: projP, cloudProject: projQ)
        let validAnonSummary = summaryDict()
        let validConsumerSummaryA = summaryDict(email: emailA)
        let validSentinelSummaryA = summaryDict(email: emailA, cloudProject: "aicode-consumers")
        let validSummaryAP = summaryDict(email: emailA, cloudProject: projP)
        let mixedSummaryA = summaryDict(email: emailA, projectId: projP, cloudProject: projQ)

        let r8RejectionCases: [(String, [[String: Any]?], [String: Any]?)] = [
            ("ap-then-mixed-b", [statusAP, mixedB, mixedB], validSummaryAP),
            ("ap-then-mixed-a", [statusAP, mixedA, mixedA], validSummaryAP),
            ("ap-ap-then-mixed-b-anon-summary", [statusAP, statusAP, mixedB, mixedB], validAnonSummary),
            ("mixed-a-first-then-offline", [mixedA, mixedA], nil),
            ("verified-nil-consumer-all-three-reads", [statusANil, statusANil, statusANil], validConsumerSummaryA),
            ("verified-sentinel-consumer-all-three-reads", [statusASentinel, statusASentinel, statusASentinel], validSentinelSummaryA),
            ("summary-conflicting-project-fields", [statusAP, statusAP], mixedSummaryA)
        ]
        for (label, statuses, summaryPayload) in r8RejectionCases {
            let outcome = try await runR8RawConnectCase(label, statuses: statuses, summaryPayload: summaryPayload)
            check(outcome.errorCode == "candidate_changed" && outcome.managedCount == 0 && outcome.stagingCount == 0,
                  "[R8] \(label) rejects with candidate_changed and 0/0 managed/staging files (got code=\(outcome.errorCode ?? "nil"), m=\(outcome.managedCount), s=\(outcome.stagingCount))")
        }

        // R8 verified nil discovery check vs missing/unusable summary distinction
        let verifiedNilProbe = await AntigravityProvider(
            homeDirectory: r6NilDriftHome.path,
            localQuotaReader: makeScriptedRawR8Reader(statuses: [statusANil, statusANil], summaryPayload: validConsumerSummaryA)
        ).probeLocalActiveSession(allowCached: false, resolveSummaryProject: true)
        let unverifiedNoSummaryProbe = await AntigravityProvider(
            homeDirectory: r6NilDriftHome.path,
            localQuotaReader: makeScriptedRawR8Reader(statuses: [statusANil, statusANil], summaryPayload: nil)
        ).probeLocalActiveSession(allowCached: false, resolveSummaryProject: true)
        let r8EmptyLiveHome = tempRoot.appendingPathComponent("r8-empty-live-home", isDirectory: true)
        try fm.createDirectory(at: r8EmptyLiveHome, withIntermediateDirectories: true)
        let unverifiedNoSummaryCands = await ProviderAuthManager.discoverAntigravityCandidatesAsync(
            homeDirectory: r8EmptyLiveHome.path,
            probeLiveSession: { unverifiedNoSummaryProbe }
        )
        let missingSummaryPending = try await runR8RawConnectCase("a-nil-no-summary", statuses: [statusANil, statusANil], summaryPayload: nil)
        let unusableSummaryPending = try await runR8RawConnectCase("a-nil-empty-summary", statuses: [statusANil, statusANil], summaryPayload: summaryDict(includeGroups: false))
        check(verifiedNilProbe?.projectId == nil
                && verifiedNilProbe?.isWorkspaceVerified == true
                && unverifiedNoSummaryProbe?.isWorkspaceVerified == false
                && unverifiedNoSummaryCands.isEmpty
                && missingSummaryPending.errorCode == nil
                && missingSummaryPending.snapshotState == "pending"
                && missingSummaryPending.managedCount == 1
                && missingSummaryPending.stagingCount == 0
                && unusableSummaryPending.errorCode == nil
                && unusableSummaryPending.snapshotState == "pending"
                && unusableSummaryPending.managedCount == 1
                && unusableSummaryPending.stagingCount == 0,
              "[R8] Verified project-less consumer stays distinct from missing/unusable summary (live nil verified, no-summary unverified, storage fallback pending 1/0)")

        let statusNilSummaryAP = try await runR8RawConnectCase("a-nil-summary-ap", statuses: [statusANil, statusANil], summaryPayload: validSummaryAP)
        let caseOnlyAliasesStatus = statusDict(emailA, projectId: projP.uppercased(), cloudProject: projP)
        let caseOnlyAliasesOk = try await runR8RawConnectCase("status-case-aliases", statuses: [caseOnlyAliasesStatus, caseOnlyAliasesStatus], summaryPayload: validSummaryAP)
        check(statusNilSummaryAP.errorCode == nil
                && statusNilSummaryAP.quotaSource == "groups"
                && statusNilSummaryAP.managedCount == 1
                && statusNilSummaryAP.stagingCount == 0
                && caseOnlyAliasesOk.errorCode == nil
                && caseOnlyAliasesOk.quotaSource == "groups"
                && caseOnlyAliasesOk.managedCount == 1
                && caseOnlyAliasesOk.stagingCount == 0,
              "[R8] Controls: status A/nil + summary A/P and case-only status aliases succeed with groups and 1/0 files")

        // (22) R9 (§22 #1): Discovery/detection/environment/activation conflict suppression on populated home
        func runR9DiscoveryConnectCase(
            _ label: String,
            statuses: [[String: Any]?],
            summaryPayload: [String: Any]?
        ) async throws -> (discoveredCount: Int, firstCandidate: ProviderAuthCandidate?, errorCode: String?, quotaSource: String?, snapshotState: String?, managedCount: Int, stagingCount: Int) {
            let caseRoot = tempRoot.appendingPathComponent("r9-case-\(label)", isDirectory: true)
            try fm.createDirectory(at: caseRoot, withIntermediateDirectories: true)
            ProviderManagedImportStore.customRoot = caseRoot
            ProbeFixture.homePath = r6NilDriftHome.path
            let provider = AntigravityProvider(
                homeDirectory: r6NilDriftHome.path,
                localQuotaReader: makeScriptedRawR8Reader(statuses: statuses, summaryPayload: summaryPayload)
            )
            ProbeFixture.agyProvider = provider
            let discovered = await ProviderAuthManager.discoverAntigravityCandidatesAsync(
                homeDirectory: r6NilDriftHome.path,
                probeLiveSession: {
                    await provider.probeLocalActiveSession(allowCached: false, resolveSummaryProject: true)
                }
            )
            var errorCode: String?
            var quotaSource: String?
            var snapshotState: String?
            if let candidate = discovered.first {
                do {
                    let (_, usage) = try await ProviderAuthManager.authenticateCandidate(
                        candidate,
                        localOnly: true,
                        allowLocalMetadataFallback: true
                    )
                    quotaSource = usage.extra["quotaSource"]?.value as? String
                    snapshotState = usage.extra["snapshotState"]?.value as? String
                } catch let err as ProviderError {
                    errorCode = err.code
                }
            }
            let caseManagedDir = try ProviderManagedImportStore.managedImportsRootDirectory().appendingPathComponent("antigravity")
            let caseStagingDir = try ProviderManagedImportStore.stagingRootDirectory()
            let managedCount = ((try? fm.contentsOfDirectory(atPath: caseManagedDir.path)) ?? []).count
            let stagingCount = ((try? fm.contentsOfDirectory(atPath: caseStagingDir.path)) ?? []).count
            return (discovered.count, discovered.first, errorCode, quotaSource, snapshotState, managedCount, stagingCount)
        }

        let r9Activation = AgyActivationHarness()
        let r9PathAP = "/tmp/agy-r9-ap.json"
        let r9CredAP = AccountCredential(
            id: "cred-r9-ap",
            providerId: "antigravity",
            accountLabel: emailA,
            authMethod: .authFile,
            credential: r9PathAP,
            metadata: ["projectId": projP]
        )
        try AccountCredentialStore.shared.saveCredential(r9CredAP)
        let r9AcctAP = StoredProviderAccount(
            id: "id-r9-ap",
            providerId: "antigravity",
            email: emailA,
            displayName: nil,
            note: nil,
            accountId: projP,
            credentialId: "cred-r9-ap",
            createdAt: "",
            lastSeenAt: nil,
            sourceFilePath: r9PathAP
        )
        r9Activation.accountStore.accountRegistry = [r9AcctAP]
        let r9NormalizedAP = AccountCredentialStore.normalizedAuthFilePath(r9PathAP)

        func applyR9DetectionAndEnvCheck(
            statuses: [[String: Any]?],
            summaryPayload: [String: Any]?
        ) async -> (detect: AntigravityAccountSwitcher.LiveActiveDetection?, env: AntigravityEnvironmentSummary, activeAfterWarmDetect: String?, activeAfterColdDetect: String?, activeAfterWarmEnv: String?, activeAfterColdEnv: String?) {
            let pDetect = AntigravityProvider(
                homeDirectory: r6NilDriftHome.path,
                localQuotaReader: makeScriptedRawR8Reader(statuses: statuses, summaryPayload: summaryPayload)
            )
            let pEnv = AntigravityProvider(
                homeDirectory: r6NilDriftHome.path,
                localQuotaReader: makeScriptedRawR8Reader(statuses: statuses, summaryPayload: summaryPayload)
            )
            let detect = await AntigravityAccountSwitcher.detectActiveAccountLive(
                homeDirectory: r6NilDriftHome.path,
                probeLiveSession: {
                    await pDetect.probeLocalActiveSession(allowCached: false, resolveSummaryProject: true)
                }
            )
            let env = await AntigravityAccountSwitcher.inspectEnvironmentAsync(
                homeDirectory: r6NilDriftHome.path,
                probeLiveSession: {
                    await pEnv.probeLocalActiveSession(allowCached: false, resolveSummaryProject: true)
                }
            )

            func applyDetect(warm: Bool) -> String? {
                if warm { r9Activation.activeProviderAccountIds["antigravity"] = r9NormalizedAP }
                else { r9Activation.activeProviderAccountIds.removeAll() }
                let validEmail: String?
                let projectId: String?
                let workspaceVerified: Bool
                if let account = detect?.account, account.hasAccessToken || account.hasRefreshToken {
                    validEmail = account.email
                    projectId = detect?.projectId
                    workspaceVerified = detect?.isWorkspaceVerified ?? false
                } else {
                    validEmail = nil
                    projectId = nil
                    workspaceVerified = false
                }
                r9Activation.applyDetectedAntigravityEmail(validEmail, projectId: projectId, workspaceVerified: workspaceVerified)
                return r9Activation.activeProviderAccountIds["antigravity"]
            }

            func applyEnv(warm: Bool) -> String? {
                if warm { r9Activation.activeProviderAccountIds["antigravity"] = r9NormalizedAP }
                else { r9Activation.activeProviderAccountIds.removeAll() }
                r9Activation.applyDetectedAntigravityEmail(
                    env.activeAccountEmail,
                    projectId: env.activeProjectId,
                    workspaceVerified: env.activeWorkspaceVerified
                )
                return r9Activation.activeProviderAccountIds["antigravity"]
            }

            return (
                detect,
                env,
                applyDetect(warm: true),
                applyDetect(warm: false),
                applyEnv(warm: true),
                applyEnv(warm: false)
            )
        }

        // 22a. Detailed probe result preserves .conflict(unverified) vs .unavailable
        let r9ConflictProbe = await AntigravityProvider(
            homeDirectory: r6NilDriftHome.path,
            localQuotaReader: makeScriptedRawR8Reader(statuses: [mixedB], summaryPayload: nil)
        ).probeLocalActiveSessionResult(allowCached: false, resolveSummaryProject: true)
        let r9ConflictEmailMatches: Bool
        if case .conflict(let info) = r9ConflictProbe {
            r9ConflictEmailMatches = info?.email == emailB && info?.projectId == nil && info?.isWorkspaceVerified == false
        } else {
            r9ConflictEmailMatches = false
        }
        check(r9ConflictEmailMatches, "[R9] probeLocalActiveSessionResult returns .conflict(unverified emailB, nil project) on mixedB")

        // 22b. Repro 1+2+3: mixedB then offline on populated r6NilDriftHome -> 0 candidates, 0/0 files, no verified A/P, clears warm & cold A
        let r9MixedBDisc = try await runR9DiscoveryConnectCase("mixed-b-then-offline", statuses: [mixedB], summaryPayload: nil)
        let r9MixedBSignals = await applyR9DetectionAndEnvCheck(statuses: [mixedB], summaryPayload: nil)
        check(r9MixedBDisc.discoveredCount == 0
                && r9MixedBDisc.managedCount == 0
                && r9MixedBDisc.stagingCount == 0
                && r9MixedBSignals.detect?.account.email == emailB
                && r9MixedBSignals.detect?.projectId == nil
                && r9MixedBSignals.detect?.isWorkspaceVerified == false
                && r9MixedBSignals.env.activeAccountEmail == emailB
                && r9MixedBSignals.env.activeProjectId == nil
                && r9MixedBSignals.env.activeWorkspaceVerified == false
                && r9MixedBSignals.activeAfterWarmDetect == nil
                && r9MixedBSignals.activeAfterColdDetect == nil
                && r9MixedBSignals.activeAfterWarmEnv == nil
                && r9MixedBSignals.activeAfterColdEnv == nil,
              "[R9] Repro: mixedB then offline on populated home suppresses discovery (0/0), detection/env A/P, and clears warm/cold A")

        // 22c. Control: Mixed B persists through Connect -> suppressed at discovery AND rejected at Connect
        let r9MixedBPersistDisc = try await runR9DiscoveryConnectCase("mixed-b-persists-disc", statuses: [mixedB, mixedB, mixedB], summaryPayload: nil)
        let r9MixedBPersistConn = try await runR8RawConnectCase("r9-mixed-b-persists-conn", statuses: [mixedB, mixedB], summaryPayload: nil)
        check(r9MixedBPersistDisc.discoveredCount == 0
                && r9MixedBPersistDisc.managedCount == 0
                && r9MixedBPersistDisc.stagingCount == 0
                && r9MixedBPersistConn.errorCode == "candidate_changed"
                && r9MixedBPersistConn.managedCount == 0
                && r9MixedBPersistConn.stagingCount == 0,
              "[R9] Control: mixedB persists suppresses stale selection at discovery and retains Connect candidate_changed 0/0")

        // 22d. Control: Mixed A at discovery then offline -> 0 candidates, no verified P, clears warm & cold A
        let r9MixedADisc = try await runR9DiscoveryConnectCase("mixed-a-then-offline", statuses: [mixedA], summaryPayload: nil)
        let r9MixedASignals = await applyR9DetectionAndEnvCheck(statuses: [mixedA], summaryPayload: nil)
        check(r9MixedADisc.discoveredCount == 0
                && r9MixedADisc.managedCount == 0
                && r9MixedADisc.stagingCount == 0
                && r9MixedASignals.detect?.projectId == nil
                && r9MixedASignals.detect?.isWorkspaceVerified == false
                && r9MixedASignals.env.activeProjectId == nil
                && r9MixedASignals.env.activeWorkspaceVerified == false
                && r9MixedASignals.activeAfterWarmDetect == nil
                && r9MixedASignals.activeAfterWarmEnv == nil,
              "[R9] Control: mixedA at discovery then offline suppresses candidate & verified P and clears active A")

        // 22e. Control: Summary conflict on populated home -> 0 candidates, no active A path
        let r9SummaryConflictDisc = try await runR9DiscoveryConnectCase("summary-conflict", statuses: [statusANil, statusANil], summaryPayload: mixedSummaryA)
        let r9SummaryConflictSignals = await applyR9DetectionAndEnvCheck(statuses: [statusANil, statusANil], summaryPayload: mixedSummaryA)
        check(r9SummaryConflictDisc.discoveredCount == 0
                && r9SummaryConflictDisc.managedCount == 0
                && r9SummaryConflictDisc.stagingCount == 0
                && r9SummaryConflictSignals.detect?.projectId == nil
                && r9SummaryConflictSignals.detect?.isWorkspaceVerified == false
                && r9SummaryConflictSignals.env.activeProjectId == nil
                && r9SummaryConflictSignals.env.activeWorkspaceVerified == false
                && r9SummaryConflictSignals.activeAfterWarmDetect == nil
                && r9SummaryConflictSignals.activeAfterWarmEnv == nil,
              "[R9] Control: summary conflict on populated home suppresses discovery (0/0) and clears active A")

        // 22f. Control: Truly offline from the start -> stored A/P offered, pending 1/0
        let r9OfflineDisc = try await runR9DiscoveryConnectCase("truly-offline", statuses: [], summaryPayload: nil)
        check(r9OfflineDisc.discoveredCount == 1
                && r9OfflineDisc.firstCandidate?.workspaceId == projP
                && r9OfflineDisc.firstCandidate?.requiresLiveSessionVerification == false
                && r9OfflineDisc.errorCode == nil
                && r9OfflineDisc.snapshotState == "pending"
                && r9OfflineDisc.managedCount == 1
                && r9OfflineDisc.stagingCount == 0,
              "[R9] Control: truly offline from start offers stored A/P and Connect falls back to pending 1/0")

        // 22g. Control: Verified B/Q with A/P in storage -> live B/Q offered, grouped quota 1/0, A cleared
        let statusBQ = statusDict(emailB, cloudProject: projQ)
        let validSummaryBQ = summaryDict(email: emailB, cloudProject: projQ)
        let r9LiveBQDisc = try await runR9DiscoveryConnectCase("verified-b-q", statuses: [statusBQ, statusBQ, statusBQ], summaryPayload: validSummaryBQ)
        let r9LiveBQSignals = await applyR9DetectionAndEnvCheck(statuses: [statusBQ, statusBQ], summaryPayload: validSummaryBQ)
        check(r9LiveBQDisc.discoveredCount == 1
                && r9LiveBQDisc.firstCandidate?.sessionFingerprint == emailB
                && r9LiveBQDisc.firstCandidate?.workspaceId == projQ
                && r9LiveBQDisc.firstCandidate?.requiresLiveSessionVerification == true
                && r9LiveBQDisc.errorCode == nil
                && r9LiveBQDisc.quotaSource == "groups"
                && r9LiveBQDisc.managedCount == 1
                && r9LiveBQDisc.stagingCount == 0
                && r9LiveBQSignals.detect?.account.email == emailB
                && r9LiveBQSignals.detect?.projectId == projQ
                && r9LiveBQSignals.detect?.isWorkspaceVerified == true
                && r9LiveBQSignals.env.activeAccountEmail == emailB
                && r9LiveBQSignals.env.activeProjectId == projQ
                && r9LiveBQSignals.env.activeWorkspaceVerified == true
                && r9LiveBQSignals.activeAfterWarmDetect == nil
                && r9LiveBQSignals.activeAfterWarmEnv == nil,
              "[R9] Control: verified B/Q with A/P in storage offers live B/Q, returns grouped quota 1/0, and clears A")

        // 22h. R10 (§24 #1 & #2): Management Active Min Quota (no fallback to first row) & invalid live email guard
        func makeR9EntryAP(remainingPercent: Double) -> ProviderAccountEntry {
            let live = ProviderData(
                id: "antigravity:r9-ap",
                providerId: "antigravity",
                accountId: projP,
                name: "Antigravity",
                label: "Antigravity",
                description: "Antigravity",
                category: "ide",
                channel: nil,
                status: .healthy,
                statusLabel: "Healthy",
                theme: ProviderTheme(accent: "#000000", glow: "#000000"),
                sourceLabel: "local",
                sourceType: "local",
                fetchedAt: nil,
                accountLabel: emailA,
                membershipLabel: "Pro",
                headline: Headline(eyebrow: "Antigravity", primary: "\(Int(remainingPercent))%", secondary: "Remaining", supporting: nil),
                metrics: [],
                windows: [
                    QuotaWindow(
                        label: "Gemini · 5h",
                        remainingPercent: remainingPercent,
                        usedPercent: 100 - remainingPercent,
                        value: "\(Int(remainingPercent))%",
                        note: "",
                        resetAt: nil
                    )
                ],
                remainingPercent: remainingPercent,
                nextResetAt: nil,
                nextResetLabel: nil,
                spotlight: nil,
                models: nil,
                costSummary: nil,
                sourceFilePath: r9PathAP
            )
            return ProviderAccountEntry(
                id: live.id,
                providerId: "antigravity",
                providerTitle: "Antigravity",
                providerSubtitle: emailA,
                liveProvider: live,
                storedAccount: r9AcctAP
            )
        }

        func managementSummarySnapshot(
            env: AntigravityEnvironmentSummary,
            cachedPercent: Double,
            warmStart: Bool
        ) -> (isActive: Bool, hasActiveEntry: Bool, shortLabel: String, minQuota: String) {
            if warmStart {
                r9Activation.activeProviderAccountIds["antigravity"] = r9NormalizedAP
            } else {
                r9Activation.activeProviderAccountIds.removeAll()
            }
            r9Activation.applyDetectedAntigravityEmail(
                env.activeAccountEmail,
                projectId: env.activeProjectId,
                workspaceVerified: env.activeWorkspaceVerified
            )
            let entry = makeR9EntryAP(remainingPercent: cachedPercent)
            let harness = AgyManagementSummaryHarness(
                activation: r9Activation,
                envSummary: env,
                antigravityEntries: [entry]
            )
            return (
                r9Activation.isActiveAccount(entry),
                harness.activeEntry != nil,
                harness.activeAccountShortLabel,
                harness.activeMinQuotaLabel
            )
        }

        // Row 1 (§24): Mixed B, Mixed A, Summary conflict -> no active A, quota "—" regardless of A's 17% / 83% cached window
        for (label, sig) in [
            ("mixedB", r9MixedBSignals),
            ("mixedA", r9MixedASignals),
            ("summaryConflict", r9SummaryConflictSignals)
        ] {
            for pct in [17.0, 83.0] {
                let snap = managementSummarySnapshot(env: sig.env, cachedPercent: pct, warmStart: true)
                check(!snap.isActive && !snap.hasActiveEntry && snap.minQuota == "—",
                      "[R10] \(label) at \(Int(pct))% leaves activeEntry nil and Active Min Quota '—' (got label=\(snap.shortLabel), quota=\(snap.minQuota))")
            }
        }
        let mixedBSnap = managementSummarySnapshot(env: r9MixedBSignals.env, cachedPercent: 17, warmStart: true)
        check(mixedBSnap.shortLabel == "r3-user-b" && mixedBSnap.minQuota == "—",
              "[R10] mixedB displays detected shortLabel r3-user-b without borrowing A's 17% quota")

        // Row 2 (§24): Valid B/Q, only A/P saved -> B shortLabel, Active Min Quota "—" at 17% and 83%
        for pct in [17.0, 83.0] {
            let snapBQ = managementSummarySnapshot(env: r9LiveBQSignals.env, cachedPercent: pct, warmStart: true)
            check(!snapBQ.isActive && !snapBQ.hasActiveEntry && snapBQ.shortLabel == "r3-user-b" && snapBQ.minQuota == "—",
                  "[R10] Valid B/Q with only A/P saved shows r3-user-b and '—' at \(Int(pct))%")
        }

        // Row 3 (§24): Invalid email ("unknown") + concrete Q AND invalid email + missing summary -> 0 cands, 0/0 files, no verified A/P, active cleared, "None" / "—"
        let invalidEmailConcreteQ = statusDict("unknown", cloudProject: projQ)
        let invalidEmailMissingSummary = statusDict("unknown")
        for (label, statuses) in [
            ("invalid-email-concrete-q", [invalidEmailConcreteQ, invalidEmailConcreteQ] as [[String: Any]?]),
            ("invalid-email-no-summary", [invalidEmailMissingSummary, invalidEmailMissingSummary] as [[String: Any]?])
        ] {
            let disc = try await runR9DiscoveryConnectCase(label, statuses: statuses, summaryPayload: nil)
            let sig = await applyR9DetectionAndEnvCheck(statuses: statuses, summaryPayload: nil)
            let snap17 = managementSummarySnapshot(env: sig.env, cachedPercent: 17, warmStart: true)
            let snap83 = managementSummarySnapshot(env: sig.env, cachedPercent: 83, warmStart: false)
            check(disc.discoveredCount == 0
                    && disc.managedCount == 0
                    && disc.stagingCount == 0
                    && sig.detect?.account.email == nil
                    && sig.detect?.projectId == nil
                    && sig.detect?.isWorkspaceVerified == false
                    && sig.env.activeAccountEmail == nil
                    && sig.env.activeProjectId == nil
                    && sig.env.activeWorkspaceVerified == false
                    && sig.activeAfterWarmDetect == nil
                    && sig.activeAfterColdDetect == nil
                    && sig.activeAfterWarmEnv == nil
                    && sig.activeAfterColdEnv == nil
                    && !snap17.isActive && !snap17.hasActiveEntry && snap17.shortLabel == "None" && snap17.minQuota == "—"
                    && !snap83.isActive && !snap83.hasActiveEntry && snap83.shortLabel == "None" && snap83.minQuota == "—",
                  "[R10] \(label) returns 0 cands (0/0), empty unverified detect/env, clears warm/cold A, and displays None / '—'")
        }

        // Row 4 (§24): Matching live A/P and genuinely offline stored A/P keep A's 17% / 83% display, live groups, offline pending
        let r10LiveAPDisc = try await runR9DiscoveryConnectCase("r10-matching-live-ap", statuses: [statusAP, statusAP, statusAP], summaryPayload: validSummaryAP)
        let r10LiveAPSignals = await applyR9DetectionAndEnvCheck(statuses: [statusAP, statusAP], summaryPayload: validSummaryAP)
        let r10LiveAPSnap17 = managementSummarySnapshot(env: r10LiveAPSignals.env, cachedPercent: 17, warmStart: false)
        let r10LiveAPSnap83 = managementSummarySnapshot(env: r10LiveAPSignals.env, cachedPercent: 83, warmStart: false)
        check(r10LiveAPDisc.discoveredCount == 1
                && r10LiveAPDisc.errorCode == nil
                && r10LiveAPDisc.quotaSource == "groups"
                && r10LiveAPDisc.managedCount == 1
                && r10LiveAPDisc.stagingCount == 0
                && r10LiveAPSnap17.isActive && r10LiveAPSnap17.hasActiveEntry && r10LiveAPSnap17.shortLabel == "r3-user-a" && r10LiveAPSnap17.minQuota == "17%"
                && r10LiveAPSnap83.isActive && r10LiveAPSnap83.hasActiveEntry && r10LiveAPSnap83.shortLabel == "r3-user-a" && r10LiveAPSnap83.minQuota == "83%",
              "[R10] Control: matching live A/P connects with groups 1/0 and keeps 17% / 83% management display")

        let r10OfflineAPSignals = await applyR9DetectionAndEnvCheck(statuses: [], summaryPayload: nil)
        let r10OfflineSnap17 = managementSummarySnapshot(env: r10OfflineAPSignals.env, cachedPercent: 17, warmStart: false)
        let r10OfflineSnap83 = managementSummarySnapshot(env: r10OfflineAPSignals.env, cachedPercent: 83, warmStart: false)
        check(r9OfflineDisc.discoveredCount == 1
                && r9OfflineDisc.snapshotState == "pending"
                && r9OfflineDisc.managedCount == 1
                && r9OfflineDisc.stagingCount == 0
                && r10OfflineSnap17.isActive && r10OfflineSnap17.hasActiveEntry && r10OfflineSnap17.shortLabel == "r3-user-a" && r10OfflineSnap17.minQuota == "17%"
                && r10OfflineSnap83.isActive && r10OfflineSnap83.hasActiveEntry && r10OfflineSnap83.shortLabel == "r3-user-a" && r10OfflineSnap83.minQuota == "83%",
              "[R10] Control: genuinely offline stored A/P stays pending 1/0 and keeps 17% / 83% management display")

        ProviderManagedImportStore.customRoot = savedImportRootR7
        ProbeFixture.homePath = savedHomeR6
        ProbeFixture.agyProvider = savedProviderR6

        // 5.4 (R1 #4 + R2 #3/#5) Real extracted applyDetectedAntigravityEmail + summary-only detectActiveAccountLive & inspectEnvironmentAsync
        let envProbeB = await AntigravityAccountSwitcher.inspectEnvironmentAsync(
            homeDirectory: connectHome.path,
            probeLiveSession: {
                AntigravityProvider.LocalActiveSessionInfo(
                    email: "same@gmail.com",
                    projectId: "Summary-Proj-B",
                    isWorkspaceVerified: true
                )
            }
        )
        check(envProbeB.activeAccountEmail == "same@gmail.com"
                && envProbeB.activeProjectId == "Summary-Proj-B"
                && envProbeB.activeWorkspaceVerified,
              "[R2 #3] inspectEnvironmentAsync propagates verified summary project Summary-Proj-B")

        let activationHarness = AgyActivationHarness()
        let pathA = "/tmp/agy-same-a.json"
        let pathB = "/tmp/agy-same-b.json"
        let pathNil = "/tmp/agy-same-nil.json"
        let credA = AccountCredential(id: "cred-a", providerId: "antigravity", accountLabel: "same@gmail.com", authMethod: .authFile, credential: pathA, metadata: ["projectId": "proj-a"])
        let credB = AccountCredential(id: "cred-b", providerId: "antigravity", accountLabel: "same@gmail.com", authMethod: .authFile, credential: pathB, metadata: ["projectId": "proj-b"])
        let credNil = AccountCredential(id: "cred-nil", providerId: "antigravity", accountLabel: "same@gmail.com", authMethod: .authFile, credential: pathNil, metadata: [:])
        try AccountCredentialStore.shared.saveCredential(credA)
        try AccountCredentialStore.shared.saveCredential(credB)
        try AccountCredentialStore.shared.saveCredential(credNil)

        let acctA = StoredProviderAccount(id: "id-a", providerId: "antigravity", email: "same@gmail.com", displayName: nil, note: nil, accountId: "proj-a", credentialId: "cred-a", createdAt: "", lastSeenAt: nil, sourceFilePath: pathA)
        let acctB = StoredProviderAccount(id: "id-b", providerId: "antigravity", email: "same@gmail.com", displayName: nil, note: nil, accountId: "proj-b", credentialId: "cred-b", createdAt: "", lastSeenAt: nil, sourceFilePath: pathB)
        let acctNil = StoredProviderAccount(id: "id-nil", providerId: "antigravity", email: "same@gmail.com", displayName: nil, note: nil, accountId: nil, credentialId: "cred-nil", createdAt: "", lastSeenAt: nil, sourceFilePath: pathNil)

        // Saved A+B: warm A -> B and cold -> B
        activationHarness.accountStore.accountRegistry = [acctA, acctB]
        activationHarness.activeProviderAccountIds["antigravity"] = AccountCredentialStore.normalizedAuthFilePath(pathA)
        activationHarness.applyDetectedAntigravityEmail("same@gmail.com", projectId: "proj-b", workspaceVerified: true)
        check(activationHarness.activeProviderAccountIds["antigravity"] == AccountCredentialStore.normalizedAuthFilePath(pathB),
              "[R2 #3/#5] Warm switch same@gmail.com proj-a -> proj-b updates active path to proj-b")
        activationHarness.activeProviderAccountIds.removeAll()
        activationHarness.applyDetectedAntigravityEmail("same@gmail.com", projectId: "proj-b", workspaceVerified: true)
        check(activationHarness.activeProviderAccountIds["antigravity"] == AccountCredentialStore.normalizedAuthFilePath(pathB),
              "[R2 #3/#5] Cold detection with proj-b selects proj-b path")

        // Saved A only: proj-b or real nil consumer must clear instead of guessing concrete A
        activationHarness.accountStore.accountRegistry = [acctA]
        activationHarness.applyDetectedAntigravityEmail("same@gmail.com", projectId: "proj-b", workspaceVerified: true)
        check(activationHarness.activeProviderAccountIds["antigravity"] == nil,
              "[R2 #3] Active B with only A saved clears active path")
        activationHarness.activeProviderAccountIds["antigravity"] = AccountCredentialStore.normalizedAuthFilePath(pathA)
        activationHarness.applyDetectedAntigravityEmail("same@gmail.com", projectId: nil, workspaceVerified: true)
        check(activationHarness.activeProviderAccountIds["antigravity"] == nil,
              "[R2 #3] Real nil consumer with only A saved clears instead of single-email fallback to A")

        // Saved A + real nil consumer: verified nil consumer picks pathNil, unavailable (workspaceVerified: false) clears
        activationHarness.accountStore.accountRegistry = [acctA, acctNil]
        activationHarness.applyDetectedAntigravityEmail("same@gmail.com", projectId: nil, workspaceVerified: true)
        check(activationHarness.activeProviderAccountIds["antigravity"] == AccountCredentialStore.normalizedAuthFilePath(pathNil),
              "[R2 #3] Real nil consumer beside A selects genuine nil consumer")
        activationHarness.applyDetectedAntigravityEmail("same@gmail.com", projectId: nil, workspaceVerified: false)
        check(activationHarness.activeProviderAccountIds["antigravity"] == nil,
              "[R2 #3] Unavailable workspace proof clears active path")

        // 5.5 (R2 #4 + #5) Real extracted postGlobalRefreshCompletionNotifications with fixture results
        let isolatedNC = NotificationCenter()
        final class RefreshReconcileBox: @unchecked Sendable {
            var agyPosts = 0
            var codexPosts = 0
        }
        let box = RefreshReconcileBox()
        let obsAgy = isolatedNC.addObserver(forName: Notification.Name("com.aiusage.antigravityRefreshCompleted"), object: nil, queue: nil) { _ in
            box.agyPosts += 1
        }
        let obsCodex = isolatedNC.addObserver(forName: Notification.Name("com.aiusage.codexRefreshCompleted"), object: nil, queue: nil) { _ in
            box.codexPosts += 1
        }
        defer {
            isolatedNC.removeObserver(obsAgy)
            isolatedNC.removeObserver(obsCodex)
        }
        let failResult = ProviderRefreshResult.failure(userMessage: "offline")
        check(!failResult.shouldUpdateTimestamps, "[R2 #4] Failure refresh keeps cached timestamps unchanged")
        GlobalRefreshNotificationHarness.postGlobalRefreshCompletionNotifications(
            result: failResult,
            selectedProviderIDs: ["antigravity", "codex"],
            notificationCenter: isolatedNC
        )
        check(box.agyPosts == 1 && box.codexPosts == 1,
              "[R2 #4] Global failure with both selected posts both Antigravity & Codex notifications")

        let codexOnlyRow = ProviderData(
            id: "codex:cred:1",
            providerId: "codex",
            accountId: "acct-codex-1",
            name: "Codex",
            label: "Codex",
            description: "Codex",
            category: "cli",
            channel: nil,
            status: .healthy,
            statusLabel: "Healthy",
            theme: ProviderTheme(accent: "#000000", glow: "#000000"),
            sourceLabel: "local",
            sourceType: "local",
            fetchedAt: nil,
            accountLabel: "codex@example.invalid",
            membershipLabel: "Pro",
            headline: Headline(eyebrow: "Codex", primary: "90%", secondary: "Remaining", supporting: nil),
            metrics: [],
            windows: [],
            remainingPercent: 90,
            nextResetAt: nil,
            nextResetLabel: nil,
            spotlight: nil,
            models: nil,
            costSummary: nil
        )
        let partialCodexOnly = ProviderRefreshResult.partial(refreshedProviders: [codexOnlyRow], at: Date(), shouldUpdateErrorBanner: true)
        GlobalRefreshNotificationHarness.postGlobalRefreshCompletionNotifications(
            result: partialCodexOnly,
            selectedProviderIDs: ["antigravity", "codex"],
            notificationCenter: isolatedNC
        )
        // Simulate observer triggering activation reconciliation when popover is closed
        activationHarness.accountStore.accountRegistry = [acctA, acctB]
        activationHarness.activeProviderAccountIds["antigravity"] = AccountCredentialStore.normalizedAuthFilePath(pathA)
        if box.agyPosts == 2 {
            let liveSwitch = await AntigravityAccountSwitcher.detectActiveAccountLive(
                homeDirectory: connectHome.path,
                probeLiveSession: {
                    AntigravityProvider.LocalActiveSessionInfo(email: "same@gmail.com", projectId: "proj-b", isWorkspaceVerified: true)
                }
            )
            activationHarness.applyDetectedAntigravityEmail(
                liveSwitch?.account.email,
                projectId: liveSwitch?.projectId,
                workspaceVerified: liveSwitch?.isWorkspaceVerified ?? false
            )
        }
        check(box.agyPosts == 2 && box.codexPosts == 2
                && activationHarness.activeProviderAccountIds["antigravity"] == AccountCredentialStore.normalizedAuthFilePath(pathB),
              "[R2 #4] Codex-only partial global refresh reconciles Antigravity active A->B")

        // Deselected Antigravity & ignored batch controls
        GlobalRefreshNotificationHarness.postGlobalRefreshCompletionNotifications(
            result: partialCodexOnly,
            selectedProviderIDs: ["codex"],
            notificationCenter: isolatedNC
        )
        GlobalRefreshNotificationHarness.postGlobalRefreshCompletionNotifications(
            result: ProviderRefreshResult.ignored(),
            selectedProviderIDs: ["antigravity", "codex"],
            notificationCenter: isolatedNC
        )
        check(box.agyPosts == 2 && box.codexPosts == 3,
              "[R2 #4] Deselected Antigravity posts Codex only; .ignored posts nothing")

        // 5.6 (R1 #9) Auxiliary Argon/Carbon weekly pool excluded from main Gemini split and ordered after 4 core windows
        let argonOnlyWeekly = [
            QuotaWindow(label: "Gemini · 5h", remainingPercent: 81, usedPercent: 19, value: "81%", note: "", resetAt: nil),
            QuotaWindow(label: "Gemini 4 Argon · Weekly", remainingPercent: 0.08, usedPercent: 99.92, value: "0.08%", note: "", resetAt: nil)
        ]
        let argonSplit = MenuBarQuotaFormatter.plainText(
            segments: MenuBarQuotaFormatter.segments(
                providerId: "antigravity",
                windows: argonOnlyWeekly,
                fallbackRemainingPercent: 81,
                format: .windowSplit
            )
        )
        check(argonSplit == "G 81%", "[#9] Auxiliary Argon bucket excluded from main Gemini split (got: \(argonSplit))")

        let fiveWindows = [
            QuotaWindow(label: "Gemini 4 Argon · Weekly", remainingPercent: 10, usedPercent: 90, value: "10%", note: "", resetAt: nil),
            QuotaWindow(label: "Claude + GPT · Weekly", remainingPercent: 59, usedPercent: 41, value: "59%", note: "", resetAt: nil),
            QuotaWindow(label: "Gemini · Weekly", remainingPercent: 32, usedPercent: 68, value: "32%", note: "", resetAt: nil),
            QuotaWindow(label: "Claude + GPT · 5h", remainingPercent: 100, usedPercent: 0, value: "100%", note: "", resetAt: nil),
            QuotaWindow(label: "Gemini · 5h", remainingPercent: 46, usedPercent: 54, value: "46%", note: "", resetAt: nil)
        ]
        let orderedFive = WindowOrderProbe.orderedWindows(fiveWindows, providerId: "antigravity")
        check(orderedFive.last?.label == "Gemini 4 Argon · Weekly"
                && orderedFive.map(\.label) == ["Gemini · 5h", "Gemini · Weekly", "Claude + GPT · 5h", "Claude + GPT · Weekly", "Gemini 4 Argon · Weekly"],
              "[#9] Five-window Antigravity card puts auxiliary Argon 5th after both Claude windows")

        print("PASS: \(passed) Agy240MenuBarLeanUI behavioral & contract assertions")
    }

    private static func makeSyntheticJWT(sub: String, email: String) -> String {
        func b64url(_ data: Data) -> String {
            data.base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        let header = b64url(Data(#"{"alg":"RS256","typ":"JWT"}"#.utf8))
        let payloadData = try! JSONSerialization.data(withJSONObject: ["sub": sub, "email": email])
        return "\(header).\(b64url(payloadData)).sig"
    }

    private static func seedLegacyDB(at url: URL, email: String, apiKey: String, refreshToken: String) throws {
        var db: OpaquePointer?
        guard sqlite3_open(url.path, &db) == SQLITE_OK, let db else {
            throw NSError(domain: "SQLite", code: 1)
        }
        defer { sqlite3_close(db) }
        sqlite3_exec(db, "CREATE TABLE IF NOT EXISTS ItemTable (key TEXT UNIQUE ON CONFLICT REPLACE, value BLOB);", nil, nil, nil)
        let authJSON = #"{"email":"\#(email)","name":"\#(email)","apiKey":"\#(apiKey)"}"#
        // Field 6 (len-delimited) -> Field 3 (string refreshToken)
        var oauthInfo = Data([0x1A, UInt8(refreshToken.utf8.count)])
        oauthInfo.append(Data(refreshToken.utf8))
        var outer = Data([0x32, UInt8(oauthInfo.count)])
        outer.append(oauthInfo)
        let b64 = outer.base64EncodedString()
        sqlite3_exec(db, "INSERT INTO ItemTable VALUES ('antigravityAuthStatus', '\(authJSON)');", nil, nil, nil)
        sqlite3_exec(db, "INSERT INTO ItemTable VALUES ('jetskiStateSync.agentManagerInitState', '\(b64)');", nil, nil, nil)
    }
}
