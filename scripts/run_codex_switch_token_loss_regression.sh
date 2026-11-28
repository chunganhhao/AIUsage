#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMP="$(mktemp -d "${TMPDIR:-/tmp}/aiusage-codex-switch-loss.XXXXXX")"
trap 'rm -rf "$TEMP"' EXIT

python3 - "$ROOT" "$TEMP/GeneratedActivationSlice.swift" <<'PY'
from pathlib import Path
import sys

root = Path(sys.argv[1])
out_file = Path(sys.argv[2])
src = (root / "AIUsage/ViewModels/ProviderActivationManager.swift").read_text()

def function_slice(signature: str) -> str:
    start = src.index(signature)
    paren = src.find("(", start)
    brace = src.index("{", start)
    if paren != -1 and paren < brace:
        pdepth = 1
        pos = paren + 1
        while pdepth:
            pdepth += (src[pos] == "(") - (src[pos] == ")")
            pos += 1
        opening = src.index("{", pos)
    else:
        opening = brace
    depth = 1
    pos = opening + 1
    while depth:
        depth += (src[pos] == "{") - (src[pos] == "}")
        pos += 1
    return src[start:pos]

start = src.index("            let codexDir = NSString(string: \"~/.codex\").expandingTildeInPath", src.index("func reapplyCodexAccountForRestart"))
end = src.index("            let genAfter", start)
reapply_slice = src[start:end].replace('NSString(string: "~/.codex").expandingTildeInPath', "testCodexDir")

act_start = src.index("        guard !isCodexSwitching else {", src.index("func activateCodexAccount"))
act_end = src.index("        codexSwitchGeneration &+= 1", act_start)
act_slice = src[act_start:act_end]

detect_slice = function_slice("    func detectActiveCodexAccount").replace(
    'NSString(string: "~/.codex/auth.json").expandingTildeInPath',
    "testAuthPath"
)

helpers = "\n".join([
    function_slice("    struct CodexRestartTargetCandidate"),
    function_slice("    func markCodexSubscriptionInactiveForProxy"),
    function_slice("    static func selectCodexRestartTarget"),
    function_slice("    private static func codexSwitchLockKeys"),
    function_slice("    private static func loadJSON"),
    function_slice("    static func validateNativeCodexWriteTargets"),
    function_slice("    private func convertToCodexNativeFormat"),
    function_slice("    func writeAuthFileWithBackup"),
    function_slice("    private func applyDetectedActiveId"),
    detect_slice,
])

generated = """import Foundation
import os.log
import QuotaBackend

private let providerActivationLog = Logger(subsystem: "local.aiusage.codex-switch-loss", category: "fixture")

extension Notification.Name {
    static let codexSubscriptionAccountActivating = Notification.Name("codexSubscriptionAccountActivating")
}

struct ActivationSettings {
    func t(_ en: String, _ zh: String) -> String { en }
}

enum ActivationStateResult {
    case failure(String)
}

final class CodexConfigManager {
    static let shared = CodexConfigManager()
    var restoreCount = 0
    func restore() throws { restoreCount += 1 }
}

struct ActivationTarget: Sendable {
    let authFileURL: URL
    let expectedIdentity: CodexAccountIdentity
}

final class ActivationHarness {
    let accountStore = AccountStore.shared
    let settings = ActivationSettings()
    var activationResult: ActivationStateResult?
    var activeProviderAccountIds: [String: String] = [:]
    var persistedActiveIds: [String: String] = [:]
    var lastActivatedCodexTarget: CodexRestartTargetCandidate?
    var codexSwitchGeneration: UInt64 = 0
    var isCodexSwitching = false
    var simulateCodexDesktopRunning = false
    var testAuthPath = ""
    var deactivateCodexProxyBeforeSwitch: (@MainActor () async -> Void)? = nil
    var isCodexProxyActive: (() -> Bool)? = nil
    var isCodexProxyBusy: (() -> Bool)? = nil
    private var isCodexProxyBlockingSwitch: Bool {
        isCodexProxyActive?() == true || isCodexProxyBusy?() == true
    }
    func persistActiveIds() { persistedActiveIds = activeProviderAccountIds }
    func isCodexDesktopRunning() -> Bool { simulateCodexDesktopRunning }
    func allKnownCodexOwnerHashes(excluding: String? = nil) -> Set<String> { [] }

    func resolvedSwitchLockKeys(expectedIdentity: CodexAccountIdentity, sourcePath: String, liveAuthPath: String) -> [String] {
        Self.codexSwitchLockKeys(expectedIdentity: expectedIdentity, sourcePath: sourcePath, liveAuthPath: liveAuthPath)
    }

    @MainActor
    func activateSlice(selected: ActivationTarget, testCodexDir: String) async throws {
        let resolved = selected.authFileURL.path
        let codexDir = testCodexDir
        let targetPath = "\\(codexDir)/auth.json"
        let expectedIdentity = selected.expectedIdentity
""" + act_slice + """
        _ = effectiveIdentity
    }

    func reapplySlice(selected: ActivationTarget, testCodexDir: String) async throws {
        let genBefore: UInt64 = 0
        for _ in 0..<1 {
""" + reapply_slice + """
            _ = effectiveIdentity
        }
    }

""" + helpers + """
}
"""
out_file.write_text(generated)
PY

swift build --package-path "$ROOT/QuotaBackend" --target QuotaBackend >/dev/null
BIN="$(swift build --package-path "$ROOT/QuotaBackend" --show-bin-path)"
jq -r '.swiftCommands[] | select(.moduleName == "QuotaBackend") | .objects[]' "$BIN/description.json" > "$TEMP/objects.txt"

swiftc -parse-as-library -swift-version 5 \
  -I "$BIN/Modules" -Xlinker -filelist -Xlinker "$TEMP/objects.txt" -lsqlite3 \
  "$ROOT/AIUsage/Models/ProviderModels.swift" \
  "$ROOT/AIUsage/Models/AccountStore.swift" \
  "$ROOT/AIUsage/Models/AccountStore+Persistence.swift" \
  "$ROOT/AIUsage/Models/AccountStore+Matching.swift" \
  "$ROOT/AIUsage/Services/ProviderAuth/ProviderAuthTypes.swift" \
  "$ROOT/AIUsage/Services/ProviderAuth/ProviderAuthParsing.swift" \
  "$ROOT/AIUsage/Services/ProviderAuth/LoginPhase.swift" \
  "$ROOT/AIUsage/Services/ProviderAuth/AntigravityLoginCoordinator.swift" \
  "$ROOT/AIUsage/Services/AntigravityAccountSwitcher.swift" \
  "$ROOT/scripts/AccountIdentityRegressionSupport.swift" \
  "$ROOT/QuotaBackend/Tests/QuotaBackendTests/Support/StubURLProtocol.swift" \
  "$TEMP/GeneratedActivationSlice.swift" \
  "$ROOT/scripts/CodexSwitchTokenLossRegression.swift" \
  -o "$TEMP/codex-switch-token-loss-regression"

"$TEMP/codex-switch-token-loss-regression"
