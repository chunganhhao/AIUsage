#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
RENDER_OUT="${1:-}"
TEMP="$(mktemp -d "${TMPDIR:-/tmp}/aiusage-agy240-lean-ui.XXXXXX")"
trap 'rm -rf "$TEMP"' EXIT

BUILD_ARGS=(--package-path "$ROOT/QuotaBackend")
if [[ -n "${AIUSAGE_SWIFTPM_SCRATCH:-}" ]]; then
  BUILD_ARGS+=(--scratch-path "$AIUSAGE_SWIFTPM_SCRATCH")
fi
swift build "${BUILD_ARGS[@]}" --target QuotaBackend >/dev/null
BIN="$(swift build "${BUILD_ARGS[@]}" --show-bin-path)"
jq -r '.swiftCommands[] | select(.moduleName == "QuotaBackend") | .objects[]' \
  "$BIN/description.json" | awk '!seen[$0]++' > "$TEMP/backend-objects.txt"

python3 - "$ROOT" "$TEMP" <<'PY'
from pathlib import Path
import sys

root, temp = map(Path, sys.argv[1:])

def declaration(source, marker, indent=""):
    start = source.index(marker)
    brace = source.index("{", start)
    depth = 1
    i = brace + 1
    while depth > 0:
        if source[i] == "{":
            depth += 1
        elif source[i] == "}":
            depth -= 1
        i += 1
    return source[start:i]

settings_src = (root / "AIUsage/Models/AppSettings.swift").read_text()
nav_src = (root / "AIUsage/Views/SidebarNavigation.swift").read_text().replace("import SwiftUI\n", "")
vis_src = (root / "AIUsage/Models/AgentVisibility.swift").read_text().replace("import Foundation\nimport QuotaBackend\n", "")
status_src = (root / "AIUsage/Views/StatusBarItemView.swift").read_text()
discovery_src = (root / "AIUsage/Services/ProviderAuth/ProviderAuthCandidateDiscovery.swift").read_text()
card_src = (root / "AIUsage/Views/ProviderCard.swift").read_text()
proxy_src = (root / "AIUsage/ViewModels/ProxyViewModel.swift").read_text()
proxy_cfg_src = (root / "AIUsage/Models/ProxyConfiguration.swift").read_text()
proxy_log_src = (root / "AIUsage/ViewModels/ProxyViewModel+LogManagement.swift").read_text()
activation_src = (root / "AIUsage/ViewModels/ProviderActivationManager.swift").read_text()
coord_src = (root / "AIUsage/ViewModels/ProviderRefreshCoordinator.swift").read_text()
parsing_src = (root / "AIUsage/Services/ProviderAuth/ProviderAuthParsing.swift").read_text()
dashboard_src = (root / "AIUsage/Views/DashboardView.swift").read_text()
app_src = (root / "AIUsage/AIUsageApp.swift").read_text()
autosync_src = (root / "AIUsage/ViewModels/ModelAutoSyncCoordinator.swift").read_text()
pins_src = (root / "AIUsage/Views/SettingsView+MenuBarPins.swift").read_text()
tokens_src = (root / "AIUsage/Views/AppSurfaceTokens.swift").read_text()
auth_src = (root / "AIUsage/Services/ProviderAuthManager.swift").read_text()
agy_mgmt_src = (root / "AIUsage/Views/AntigravityManagementView.swift").read_text()

# Contract assertions for Codex Round 1 fixes #1-#11
assert "loadLogs()" not in declaration(proxy_src, "    init() {")
assert "loadStatistics()" not in declaration(proxy_src, "    init() {")
assert "func ensureLogsLoadedIfNeeded(" in proxy_src
save_stats_fn = declaration(proxy_log_src, "    func saveStatistics() {")
flush_pers_fn = declaration(proxy_log_src, "    func flushPersistence() {")
add_cfg_fn = declaration(proxy_src, "    func addConfiguration(")
add_prof_fn = declaration(proxy_src, "    func addProfile(")
assert "guard hasLoadedStatisticsAndLogs else { return }" in save_stats_fn
assert "guard hasLoadedStatisticsAndLogs else { return }" in flush_pers_fn
assert "ensureLogsLoadedIfNeeded(notify: false)" in add_cfg_fn
assert "ensureLogsLoadedIfNeeded(notify: false)" in add_prof_fn

assert "requiresLiveSessionVerification: Bool = false" in (root / "AIUsage/Services/ProviderAuth/ProviderAuthTypes.swift").read_text()
assert "candidate.requiresLiveSessionVerification" in auth_src
assert "allowLocalMetadataFallback: false" in auth_src
assert 'code == "local_only_unavailable"' in auth_src

assert 'Notification.Name("com.aiusage.codexRefreshCompleted")' in coord_src
assert 'Notification.Name("com.aiusage.codexRefreshCompleted")' in activation_src
assert 'Notification.Name("com.aiusage.antigravityRefreshCompleted")' in coord_src
assert 'Notification.Name("com.aiusage.antigravityRefreshCompleted")' in activation_src
assert "postGlobalRefreshCompletionNotifications(" in coord_src
assert "detectActiveCodexAccount()" in activation_src
assert "summary.activeProjectId" in agy_mgmt_src
assert "summary.activeWorkspaceVerified" in agy_mgmt_src
assert "let target = activeEntry\n" in agy_mgmt_src
assert "activeEntry ?? antigravityEntries.first" not in agy_mgmt_src

assert "isCostTrackingHidden && !isAccountsModuleHidden" in dashboard_src
assert "guard !isAccountsModuleHidden else { return }" in dashboard_src

show_ctx_fn = declaration(app_src, "    private func showContextMenu(")
open_cost_fn = declaration(app_src, "    @objc func openCostTracking(")
assert "costTrackingVisible" in show_ctx_fn
assert "SidebarNavigation.isVisible(.costTracking, hidden: AppSettings.shared.hiddenSidebarSections)" in open_cost_fn
assert "let costTrackingBecameVisible" in coord_src

assert "func reconcileAutoSyncVisibility(" in autosync_src
assert "func stop()" in autosync_src
assert "Self.hasVisibleProxySections()" in declaration(autosync_src, "    func start() {")
assert "reconcileAutoSyncVisibility(hidden:" in app_src

for dead_token in ("static let control:", "static let pill:", "sectionGap:", "inlineGap:"):
    assert dead_token not in tokens_src, f"Unused token {dead_token} should be deleted"
assert "StatusBarItemView.displayedItemIDs(" in pins_src
assert "auto-follow" in pins_src.lower()

# Verify Localizable.strings syntax cleanly
import subprocess
for lang in ("en", "vi", "zh_CN"):
    subprocess.run(["plutil", "-lint", str(root / f"AIUsage/Resources/{lang}.lproj/Localizable.strings")], check=True, stdout=subprocess.DEVNULL)

app_section_decl = declaration(settings_src, "enum AppSection: String, Hashable")
menu_fmt_decl = declaration(settings_src, "enum MenuBarQuotaFormat: String, CaseIterable, Sendable")
v2_start = settings_src.index("    static let personalLeanV2DefaultHiddenSections: Set<String> = [")
v2_end = settings_src.index("]", v2_start) + 1
personal_lean_v2 = settings_src[v2_start:v2_end]

fmt_seg_decl = declaration(status_src, "struct MenuBarQuotaSegment:")
fmt_decl = declaration(status_src, "enum MenuBarQuotaFormatter {")
norm_ws_fn = declaration(discovery_src, "    static func normalizedAntigravityWorkspaceId(")
agy_candidates_fn = declaration(discovery_src, "    internal static func antigravityCandidates(")
discover_async_fn = declaration(discovery_src, "    internal static func discoverAntigravityCandidatesAsync(")
stage_fn = declaration(discovery_src, "    static func stageAntigravityIDECandidate(")
auth_resolved_ws_fn = declaration(auth_src, "    static func resolvedAntigravityWorkspaceId(")
auth_managed_async_fn = declaration(auth_src, "    static func isCandidateManagedAsync(")
auth_cand_fn = declaration(auth_src, "    static func authenticateCandidate(")
auth_stage_helper = declaration(auth_src, "    private static func stageDeferredAuthFileIfNeeded(").replace(
    "expectedWorkspaceId: expectedWorkspace\n        )",
    "expectedWorkspaceId: expectedWorkspace,\n            homeDirectory: ProbeFixture.homePath\n        )",
)
assert "homeDirectory: ProbeFixture.homePath" in auth_stage_helper
auth_validate_fn = declaration(auth_src, "    private static func validate(")
auth_validate_meta_fn = declaration(auth_src, "    private static func validateLocalAuthFileMetadata(")
auth_copy_fn = declaration(auth_src, "    private static func copyImportedAuthFile(")
auth_dir_fn = declaration(auth_src, "    private static func managedImportDirectory(")

ordered_win_fn = declaration(card_src, "    static func orderedWindows(")
rank_fn = declaration(card_src, "    private static func antigravityWindowRank(")

proxy_persistence_decl = declaration(proxy_src, "enum ProxyPersistence {")
proxy_stats_decl = declaration(proxy_cfg_src, "struct ProxyStatistics: Codable, Equatable {")
ensure_logs_fn = declaration(proxy_src, "    func ensureLogsLoadedIfNeeded(")
add_cfg_fn_ext = add_cfg_fn
add_prof_fn_ext = add_prof_fn
load_stats_fn = declaration(proxy_log_src, "    func loadStatistics(")
save_stats_fn_ext = save_stats_fn
flush_pers_fn_ext = flush_pers_fn
flush_pers_async_fn = declaration(proxy_log_src, "    func flushPersistenceAsync() async {")

proxy_extracted_block = "\n".join([
    ensure_logs_fn,
    add_cfg_fn_ext,
    add_prof_fn_ext,
    load_stats_fn,
    save_stats_fn_ext,
    flush_pers_fn_ext,
    flush_pers_async_fn,
]).replace("UserDefaults.standard", "self.defaults").replace("proxyPersistenceLog.error(", "ProxyProbeLog.error(").replace(", privacy: .public", "").replace("logPersistenceError(", "ProxyProbeLog.log(")

agy_identity_for_acct_fn = declaration(activation_src, "    private func antigravitySessionIdentity(for account:")
apply_agy_fn = declaration(activation_src, "    func applyDetectedAntigravityEmail(")
is_active_acct_fn = declaration(activation_src, "    func isActiveAccount(")
active_entry_prop = declaration(agy_mgmt_src, "    private var activeEntry: ProviderAccountEntry? {").replace("private var ", "var ", 1)
active_short_label_prop = declaration(agy_mgmt_src, "    private var activeAccountShortLabel: String {").replace("private var ", "var ", 1)
active_min_quota_prop = declaration(agy_mgmt_src, "    private var activeMinQuotaLabel: String {").replace("private var ", "var ", 1)
post_global_notif_fn = declaration(coord_src, "    static func postGlobalRefreshCompletionNotifications(")

slots = f"""
func L(_ english: String, _ _: String, _ _: String? = nil, key _: String? = nil) -> String {{ english }}

enum ProbeFixture {{
    static var homePath: String = NSTemporaryDirectory()
    static var agyProvider: AntigravityProvider?
}}

enum ProviderRegistry {{
    static func provider(for id: String) -> Any? {{
        id == "antigravity" ? ProbeFixture.agyProvider : nil
    }}
}}

enum GeminiCredentialBridge {{
    static func makeNativePayload(from data: Data) throws -> Data {{ data }}
}}

enum TokenSaverSettingsStore {{
    static func rejectSymlinks(_ url: URL) throws {{}}
}}

enum DefaultsKey {{
    static let proxyStatistics = "proxyStatistics"
}}

struct AccountCheckError: Equatable {{ let message: String }}

{app_section_decl}

{menu_fmt_decl}

{vis_src}

{nav_src}

{fmt_seg_decl}

{fmt_decl}

enum PersonalLeanV2Probe {{
{personal_lean_v2}
}}

extension ProviderManagedImportStore {{
    static var customRoot: URL!
    static func stagingRootDirectory() throws -> URL {{
        customRoot.appendingPathComponent("staging", isDirectory: true)
    }}
    static func managedImportsRootDirectory() throws -> URL {{
        customRoot.appendingPathComponent("managed-imports", isDirectory: true)
    }}
}}

extension ProviderAuthManager {{
{norm_ws_fn}
{agy_candidates_fn}
{discover_async_fn}
{stage_fn}
{auth_resolved_ws_fn}
{auth_managed_async_fn}
{auth_cand_fn}
{auth_stage_helper}
{auth_validate_fn}
{auth_validate_meta_fn}
{auth_copy_fn}
{auth_dir_fn}
}}

enum WindowOrderProbe {{
{ordered_win_fn.replace('    static func orderedWindows', 'static func orderedWindows')}
{rank_fn}
}}

enum ProxyProbeLog {{
    static func error(_ msg: String) {{}}
    static func log(_ msg: String, error _: Error) {{}}
}}

{proxy_persistence_decl}

{proxy_stats_decl}

enum ProxyNodeType {{
    case openaiProxy, codexProxy, other
}}

struct ProxyConfiguration {{
    let id: String
    var nodeType: ProxyNodeType = .codexProxy
}}

struct NodeProfile {{
    struct ProxyMeta {{
        func toProxyConfiguration(metadata: Meta) -> ProxyConfiguration {{
            ProxyConfiguration(id: id, nodeType: nodeType)
        }}
        let id: String
        let nodeType: ProxyNodeType
    }}
    struct Meta {{
        let nodeType: ProxyNodeType
        let proxy: ProxyMeta
    }}
    let id: String
    let metadata: Meta
    static func fromLegacyConfiguration(_ cfg: ProxyConfiguration) -> NodeProfile {{
        NodeProfile(id: cfg.id, metadata: Meta(nodeType: cfg.nodeType, proxy: ProxyMeta(id: cfg.id, nodeType: cfg.nodeType)))
    }}
}}

final class ProfileStoreStub {{
    var savedIds: [String] = []
    func save(_ profile: NodeProfile) {{ savedIds.append(profile.id) }}
}}

final class ColdProxyStatsHarness {{
    let defaults: UserDefaults
    let profileStore = ProfileStoreStub()
    var hasLoadedStatisticsAndLogs = false
    var persistenceWorkItem: DispatchWorkItem?
    var statistics: [String: ProxyStatistics] = [:]
    var configurations: [ProxyConfiguration] = []
    var recentLogs: [String: [String]] = [:]

    init(suiteName: String) {{
        defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
    }}

    func loadLogs(notify _: Bool = true) {{}}
    func saveLogs() {{}}
    func invalidateLogCaches() {{}}
    func flushLogsRefresh() {{}}
    func foldDaysIntoUsageArchive(_ days: Set<String>) {{}}
    var logsDirtyDays: Set<String> = []

{proxy_extracted_block}
}}

final class HarnessAccountStore {{
    var accountRegistry: [StoredProviderAccount] = []
}}

final class AgyActivationHarness {{
    let accountStore = HarnessAccountStore()
    var activeProviderAccountIds: [String: String] = [:]
    var lastActivatedAntigravityTarget: AntigravityAccountSwitcher.RestartTargetCandidate?

    func applyDetectedActiveId(_ id: String?, for providerId: String, reason _: String) {{
        if let id {{ activeProviderAccountIds[providerId] = id }}
        else {{ activeProviderAccountIds.removeValue(forKey: providerId) }}
    }}

{agy_identity_for_acct_fn}
{apply_agy_fn}
{is_active_acct_fn}
}}

struct AgyManagementSummaryHarness {{
    let activation: AgyActivationHarness
    var envSummary: AntigravityEnvironmentSummary
    var antigravityEntries: [ProviderAccountEntry]

{active_entry_prop}

{active_short_label_prop}

{active_min_quota_prop}
}}

enum GlobalRefreshNotificationHarness {{
{post_global_notif_fn}
}}
"""

reg_src = (root / "scripts/Agy240MenuBarLeanUIRegression.swift").read_text()
reg_src = reg_src.replace("// PRODUCTION_EXTRACTED_SLOTS", slots)
(temp / "BehavioralSuite.swift").write_text(reg_src)
PY

swiftc -parse-as-library -swift-version 5 -target arm64-apple-macos14.0 \
  -I "$BIN/Modules" \
  -Xlinker -filelist -Xlinker "$TEMP/backend-objects.txt" \
  -lsqlite3 \
  "$ROOT/AIUsage/Models/ProviderModels.swift" \
  "$ROOT/AIUsage/Models/AccountStore.swift" \
  "$ROOT/AIUsage/Models/AccountStore+Persistence.swift" \
  "$ROOT/AIUsage/Models/AccountStore+Matching.swift" \
  "$ROOT/AIUsage/ViewModels/ProviderRefreshResult.swift" \
  "$ROOT/scripts/AccountIdentityRegressionSupport.swift" \
  "$ROOT/AIUsage/Services/ProviderAuth/ProviderAuthTypes.swift" \
  "$ROOT/AIUsage/Services/ProviderAuth/ProviderAuthParsing.swift" \
  "$ROOT/AIUsage/Services/ProviderAuth/LoginPhase.swift" \
  "$ROOT/AIUsage/Services/ProviderAuth/AntigravityLoginCoordinator.swift" \
  "$ROOT/AIUsage/Services/AntigravityAccountSwitcher.swift" \
  "$TEMP/BehavioralSuite.swift" \
  -o "$TEMP/agy240-behavior"

"$TEMP/agy240-behavior"

# Part 2: Offscreen SwiftUI Dark/Light PNG Visual QA Renderer
if [[ -n "$RENDER_OUT" ]]; then
  mkdir -p "$RENDER_OUT"
else
  RENDER_OUT="$TEMP/renders"
  mkdir -p "$RENDER_OUT"
fi

python3 - "$ROOT" "$TEMP" <<'PY'
from pathlib import Path
import sys

root, temp = map(Path, sys.argv[1:])

def declaration(source, marker):
    start = source.index(marker)
    brace = source.index("{", start)
    depth = 1
    i = brace + 1
    while depth > 0:
        if source[i] == "{":
            depth += 1
        elif source[i] == "}":
            depth -= 1
        i += 1
    return source[start:i]

card = (root / "AIUsage/Views/ProviderCard.swift").read_text().split("#Preview {")[0]
(temp / "PreviewCard.swift").write_text(card)

utilities = (root / "AIUsage/Views/Utilities.swift").read_text().split("// MARK: - Refreshable Time Views", 2)[1]
(temp / "PreviewUtilities.swift").write_text("import SwiftUI\nimport Combine\nimport QuotaBackend\n" + utilities)

widgets = (root / "AIUsage/Views/AgentToolsView.swift").read_text().split("struct AgentConfigToolsView")[0]
assert "static let shared = EnvironmentOverrideModel()" in widgets
widgets = widgets.replace("static let shared = EnvironmentOverrideModel()", "static let shared = EnvironmentOverrideModel(home: FixtureResetEnvironment.home)")
(temp / "PreviewWidgets.swift").write_text(widgets)

coordinator_reset = (root / "AIUsage/ViewModels/CodexResetCreditsCoordinator.swift").read_text()
assert "static let shared = CodexResetCreditsCoordinator()" in coordinator_reset
coordinator_reset = coordinator_reset.replace(
    "static let shared = CodexResetCreditsCoordinator()",
    "static var shared: CodexResetCreditsCoordinator { FixtureResetEnvironment.coordinator }"
)
(temp / "PreviewResetCoordinator.swift").write_text(coordinator_reset)

providers_view = (root / "AIUsage/Views/ProvidersView.swift").read_text()
search_ctrl = declaration(providers_view, "struct ProviderSearchControl: View {")
action_lbl = declaration(providers_view, "struct ProviderActionLabel: View {")

status_src = (root / "AIUsage/Views/StatusBarItemView.swift").read_text()
settings_src = (root / "AIUsage/Models/AppSettings.swift").read_text()
fmt_enum = declaration(settings_src, "enum MenuBarQuotaFormat: String, CaseIterable, Sendable {")
fmt_seg = declaration(status_src, "struct MenuBarQuotaSegment:")
fmt_decl = declaration(status_src, "enum MenuBarQuotaFormatter {")

support = (root / "scripts/ProviderCardResetPreviewSupport.swift").read_text()
support = support.replace(
    "var quotaIndicatorStyle: IndicatorStyle { .bar }",
    "static var fixtureIndicatorStyle: IndicatorStyle = .ring\n    var quotaIndicatorStyle: IndicatorStyle { Self.fixtureIndicatorStyle }\n    var menuBarQuotaFormat: MenuBarQuotaFormat { .windowSplit }"
)
support = support.replace(
    "    func lastCheckError(for provider: ProviderData) -> AccountCheckError? { nil }\n",
    "    func lastCheckError(for provider: ProviderData) -> AccountCheckError? { nil }\n    func isProviderRefreshInFlight(_ providerId: String) -> Bool { false }\n"
)
support = support.replace(
    "@MainActor var fixtureLanguage = \"en\"\n@MainActor func L(",
    "nonisolated(unsafe) var fixtureLanguage = \"en\"\nfunc L("
)
(temp / "VisualSupport.swift").write_text(support + f"\n{fmt_enum}\n{fmt_seg}\n{fmt_decl}\n")

harness = f"""import AppKit
import SwiftUI
@testable import QuotaBackend

{search_ctrl}
{action_lbl}

struct VisualMenuBarPreviewStrip: View {{
    @Environment(\\.colorScheme) private var colorScheme
    let agySegments: [MenuBarQuotaSegment]
    let codexSegments: [MenuBarQuotaSegment]

    var body: some View {{
        HStack(spacing: 6) {{
            ProviderIconView("antigravity", size: 15)
            segmentView(agySegments)
            Rectangle()
                .fill(Color.primary.opacity(0.22))
                .frame(width: 1, height: 13)
                .padding(.horizontal, 2)
            ProviderIconView("codex", size: 15)
            segmentView(codexSegments)
        }}
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(AppSurface.toolbar(colorScheme))
    }}

    private func segmentView(_ segments: [MenuBarQuotaSegment]) -> some View {{
        HStack(spacing: 3) {{
            ForEach(Array(segments.enumerated()), id: \\.offset) {{ segIdx, segment in
                if segIdx > 0 {{
                    Text("/")
                        .font(.system(size: 11, weight: .regular, design: .rounded))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: true, vertical: false)
                }}
                HStack(spacing: 2) {{
                    if let prefix = segment.prefix {{
                        Text(prefix)
                            .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: true, vertical: false)
                    }}
                    HStack(spacing: 1) {{
                        ForEach(Array(segment.values.enumerated()), id: \\.offset) {{ valIdx, pct in
                            if valIdx > 0 {{
                                Text("·")
                                    .font(.system(size: 11.5, weight: .medium, design: .rounded))
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: true, vertical: false)
                            }}
                            Text("\\(pct)%")
                                .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(AppStatusColor.quota(percent: Double(pct), colorScheme: colorScheme))
                                .fixedSize(horizontal: true, vertical: false)
                        }}
                    }}
                }}
            }}
        }}
    }}
}}

struct VisualToolbarChromePreview: View {{
    @Environment(\\.colorScheme) private var colorScheme
    @State private var searchText = ""
    @State private var appSelection = "all"
    @State private var selectedFilter = "all"

    var body: some View {{
        VStack(alignment: .leading, spacing: 10) {{
            HStack(spacing: 10) {{
                ProviderSearchControl(placeholder: "Tìm tài khoản...", text: $searchText)
                    .frame(minWidth: 160, maxWidth: .infinity)
                ProviderActionLabel(title: "Hàng loạt", systemImage: "checklist")
                ProviderActionLabel(title: "Nguồn", systemImage: "slider.horizontal.3")
                ProviderActionLabel(title: "Đã ẩn", systemImage: "eye.slash")
                ProviderActionLabel(title: "Thêm App", systemImage: "plus", style: .primary)
            }}
            .padding(.horizontal, 18)
            .padding(.top, 14)

            HStack(spacing: 8) {{
                SubscriptionAppScopeControl(
                    options: [.all(accountCount: 17)],
                    selection: $appSelection
                )
                ForEach([("all", "Tất cả", 17), ("ready", "Trực tuyến", 17), ("attention", "Cần chú ý", 0)], id: \\.0) {{ item in
                    let isSelected = selectedFilter == item.0
                    let tint = item.0 == "ready" ? AppStatusColor.healthy(colorScheme) : AppAccent.control(colorScheme)
                    HStack(spacing: 5) {{
                        Text(item.1)
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                        Text("\\(item.2)")
                            .font(.caption2.weight(.bold).monospacedDigit())
                            .foregroundStyle(isSelected ? tint : AppContent.tertiary(colorScheme))
                    }}
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundStyle(isSelected ? tint : AppContent.secondary(colorScheme))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(isSelected ? tint.opacity(colorScheme == .dark ? 0.18 : 0.12) : AppSurface.chip(colorScheme)))
                }}
                Spacer(minLength: 0)
            }}
            .padding(.horizontal, 18)
            .padding(.bottom, 12)
        }}
        .background(AppSurface.page(colorScheme))
    }}
}}

@main
struct Agy240VisualRenderer {{
    @MainActor
    static func main() async throws {{
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        fixtureLanguage = "vi"

        guard let outPath = CommandLine.arguments.dropFirst().first else {{
            fputs("Missing output dir\\n", stderr)
            Foundation.exit(1)
        }}
        let outDir = URL(fileURLWithPath: outPath, isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        let fixtureHome = FileManager.default.temporaryDirectory.appendingPathComponent("agy240-vis-home-\\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: fixtureHome, withIntermediateDirectories: true)
        defer {{ try? FileManager.default.removeItem(at: fixtureHome) }}
        FixtureResetEnvironment.home = fixtureHome
        FixtureResetEnvironment.coordinator = CodexResetCreditsCoordinator(
            operations: .init(journalURL: fixtureHome.appendingPathComponent("pending.json")),
            loadCredential: {{ _ in nil }},
            isLocal: {{ false }}
        )

        let now = Date()
        let pastISO = SharedFormatters.iso8601String(from: now.addingTimeInterval(-3600))
        let f27m = SharedFormatters.iso8601String(from: now.addingTimeInterval(27 * 60))
        let f1d = SharedFormatters.iso8601String(from: now.addingTimeInterval(26 * 3600))
        let f6d = SharedFormatters.iso8601String(from: now.addingTimeInterval(6 * 86400 + 14 * 3600))

        let agyActive = ProviderData(
            id: "antigravity:cred:active",
            providerId: "antigravity",
            accountId: "tranthaiduong196@gmail.com",
            name: "Antigravity",
            label: "Antigravity",
            description: "",
            category: "quota",
            channel: "ide",
            status: .watch,
            statusLabel: "Watch",
            theme: .init(accent: "cyan", glow: "#22d3ee"),
            sourceLabel: "IDE Loopback",
            sourceType: "loopback",
            fetchedAt: SharedFormatters.iso8601String(from: now),
            accountLabel: "tranthaiduong196@gmail.com",
            membershipLabel: "Pro",
            headline: .init(eyebrow: "", primary: "32%", secondary: "", supporting: ""),
            metrics: [],
            windows: [
                .init(label: "Claude + GPT · Hàng tuần", remainingPercent: 59, usedPercent: 41, value: "59%", note: "", resetAt: f6d),
                .init(label: "Gemini · Hàng tuần", remainingPercent: 32, usedPercent: 68, value: "32%", note: "", resetAt: f1d),
                .init(label: "Claude + GPT · 5 giờ", remainingPercent: 100, usedPercent: 0, value: "100%", note: "", resetAt: nil),
                .init(label: "Gemini · 5 giờ", remainingPercent: 46, usedPercent: 54, value: "46%", note: "", resetAt: f27m)
            ],
            remainingPercent: 32,
            nextResetAt: f27m,
            nextResetLabel: nil,
            spotlight: nil,
            models: nil,
            costSummary: nil
        )
        let agyActiveEntry = ProviderAccountEntry(
            id: "antigravity:cred:active",
            providerId: "antigravity",
            providerTitle: "Antigravity",
            providerSubtitle: nil,
            liveProvider: agyActive,
            storedAccount: nil
        )

        let agyDormant = ProviderData(
            id: "antigravity:cred:dormant",
            providerId: "antigravity",
            accountId: "chunganhhao03121996@gmail.com",
            name: "Antigravity",
            label: "Antigravity",
            description: "",
            category: "quota",
            channel: "ide",
            status: .critical,
            statusLabel: "Critical",
            theme: .init(accent: "cyan", glow: "#22d3ee"),
            sourceLabel: "Cached",
            sourceType: "cache",
            fetchedAt: SharedFormatters.iso8601String(from: now.addingTimeInterval(-86400)),
            accountLabel: "chunganhhao03121996@gmail.com",
            membershipLabel: "Pro",
            headline: .init(eyebrow: "", primary: "5.3%", secondary: "", supporting: ""),
            metrics: [],
            windows: [
                .init(label: "Gemini · 5 giờ", remainingPercent: 5.3, usedPercent: 94.7, value: "5.3%", note: "", resetAt: pastISO),
                .init(label: "Gemini · Hàng tuần", remainingPercent: 75.8, usedPercent: 24.2, value: "75.8%", note: "", resetAt: f6d),
                .init(label: "Claude + GPT · 5 giờ", remainingPercent: 100, usedPercent: 0, value: "100%", note: "", resetAt: nil),
                .init(label: "Claude + GPT · Hàng tuần", remainingPercent: 100, usedPercent: 0, value: "100%", note: "", resetAt: nil)
            ],
            remainingPercent: 5.3,
            nextResetAt: pastISO,
            nextResetLabel: nil,
            spotlight: nil,
            models: nil,
            costSummary: nil
        )
        let agyDormantEntry = ProviderAccountEntry(
            id: "antigravity:cred:dormant",
            providerId: "antigravity",
            providerTitle: "Antigravity",
            providerSubtitle: nil,
            liveProvider: agyDormant,
            storedAccount: nil
        )

        ProviderActivationManager.shared.activeAccountIds = [agyActiveEntry.id]

        let agySegments = MenuBarQuotaFormatter.segments(providerId: "antigravity", windows: agyActive.windows, fallbackRemainingPercent: 32, format: .windowSplit)
        let codexSegments = MenuBarQuotaFormatter.segments(providerId: "codex", windows: [
            .init(label: "Cửa sổ 5 giờ", remainingPercent: 67, usedPercent: 33, value: "67%", note: "", resetAt: f27m),
            .init(label: "Cửa sổ 7 ngày", remainingPercent: 73, usedPercent: 27, value: "73%", note: "", resetAt: f6d)
        ], fallbackRemainingPercent: 67, format: .windowSplit)

        let menuStrip = VisualMenuBarPreviewStrip(agySegments: agySegments, codexSegments: codexSegments)
            .fixedSize()
        try await render(menuStrip, scheme: .dark, width: 320, minHeight: 36, to: outDir.appendingPathComponent("menubar_split_dark.png"))
        try await render(menuStrip, scheme: .light, width: 320, minHeight: 36, to: outDir.appendingPathComponent("menubar_split_light.png"))

        let cardsView = HStack(alignment: .top, spacing: 14) {{
            ProviderCard(provider: agyActive, accountEntry: agyActiveEntry)
                .frame(width: 310)
            ProviderCard(provider: agyDormant, accountEntry: agyDormantEntry)
                .frame(width: 310)
        }}
        .padding(14)
        .background(Color(nsColor: .windowBackgroundColor))
        .environmentObject(AppState())
        .environmentObject(ProviderRefreshCoordinator())
        .environmentObject(ProviderActivationManager.shared)
        .environmentObject(AppSettings.shared)

        AppSettings.fixtureIndicatorStyle = .ring
        try await render(cardsView, scheme: .dark, width: 660, minHeight: 280, to: outDir.appendingPathComponent("provider_card_ring_dark.png"))
        try await render(cardsView, scheme: .light, width: 660, minHeight: 280, to: outDir.appendingPathComponent("provider_card_ring_light.png"))

        AppSettings.fixtureIndicatorStyle = .bar
        try await render(cardsView, scheme: .dark, width: 660, minHeight: 260, to: outDir.appendingPathComponent("provider_card_bar_dark.png"))

        let toolbarView = VisualToolbarChromePreview()
        try await render(toolbarView, scheme: .dark, width: 900, minHeight: 100, to: outDir.appendingPathComponent("providers_toolbar_vi_dark.png"))

        print("PASS: rendered 6 Dark/Light visual QA PNGs into \\(outDir.path)")
    }}

    @MainActor
    static func render<V: View>(_ root: V, scheme: ColorScheme, width: CGFloat, minHeight: CGFloat, to url: URL) async throws {{
        let hosting = NSHostingView(rootView: root.environment(\\.colorScheme, scheme))
        let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: width, height: 1), styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        window.contentView = hosting
        hosting.setFrameSize(NSSize(width: width, height: 1))
        let height = ceil(hosting.fittingSize.height)
        let size = NSSize(width: width, height: max(height, minHeight))
        window.setContentSize(size)
        hosting.frame = NSRect(origin: .zero, size: size)
        hosting.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        await Task.yield()
        hosting.layoutSubtreeIfNeeded()
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(size.width * 2),
            pixelsHigh: Int(size.height * 2),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {{
            throw NSError(domain: "Render", code: 1)
        }}
        bitmap.size = size
        hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else {{
            throw NSError(domain: "Render", code: 2)
        }}
        try png.write(to: url)
        window.contentView = nil
    }}
}}
"""
(temp / "VisualRenderer.swift").write_text(harness)
PY

swiftc -parse-as-library -swift-version 5 -target arm64-apple-macos14.0 \
  -I "$BIN/Modules" \
  -Xlinker -filelist -Xlinker "$TEMP/backend-objects.txt" \
  -lsqlite3 \
  "$ROOT/AIUsage/Models/ProviderModels.swift" \
  "$ROOT/AIUsage/ViewModels/ProviderRefreshResult.swift" \
  "$ROOT/AIUsage/Views/AppSurfaceTokens.swift" \
  "$ROOT/AIUsage/Views/GatewayChrome.swift" \
  "$ROOT/AIUsage/Views/CodexResetCreditsView.swift" \
  "$TEMP/VisualSupport.swift" \
  "$TEMP/PreviewResetCoordinator.swift" \
  "$TEMP/PreviewUtilities.swift" \
  "$TEMP/PreviewWidgets.swift" \
  "$TEMP/PreviewCard.swift" \
  "$ROOT/AIUsage/Views/ProviderIconView.swift" \
  "$ROOT/AIUsage/Views/ProviderCard+MultiWindowQuota.swift" \
  "$ROOT/AIUsage/Views/ProviderCard+QuotaIndicator.swift" \
  "$ROOT/AIUsage/Views/SmallProgressView.swift" \
  "$ROOT/AIUsage/Views/SubscriptionAppScopeControl.swift" \
  "$TEMP/VisualRenderer.swift" \
  -o "$TEMP/agy240-visual"

"$TEMP/agy240-visual" "$RENDER_OUT"
