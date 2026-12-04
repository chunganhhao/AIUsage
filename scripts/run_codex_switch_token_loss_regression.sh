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
    function_slice("    func flushPendingCodexDesktopCookieCleanupIfNeeded").replace(
        'NSString(string: "~/.codex").expandingTildeInPath',
        "testCodexDir"
    ),
    function_slice("    func reapplyCodexAccountForRestart").replace(
        'NSString(string: "~/.codex").expandingTildeInPath',
        "testCodexDir"
    ),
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
    var onRestore: (() throws -> Void)? = nil
    func restore(registerConfigRollback: ((@escaping () -> Bool) -> Void)? = nil) throws {
        restoreCount += 1
        try onRestore?()
    }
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
    var lastCodexPermissionDiagnostic: String?
    var simulateCodexDesktopRunning = false
    var testCodexDir = ""
    var testAuthPath = ""
    var deactivateCodexProxyBeforeSwitch: (@MainActor () async -> Void)? = nil
    var isCodexProxyActive: (() -> Bool)? = nil
    var isCodexProxyBusy: (() -> Bool)? = nil
    private var isCodexProxyBlockingSwitch: Bool {
        isCodexProxyActive?() == true || isCodexProxyBusy?() == true
    }
    static func codexUsesKeyring() -> Bool { false }
    func isRemoteViewOnly(_ entry: ProviderAccountEntry) -> Bool { false }
    func hasLocalAuthSource(for entry: ProviderAccountEntry) -> Bool { false }
    func resolveManagedSource(entry: ProviderAccountEntry) -> String? { nil }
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

# Also compile and run an isolated probe linking real CodexConfigManager.swift + CodexNoProxyFixer.swift
# with CFFIXED_USER_HOME pointed at a private temp home to verify §13.1 & §13.2 end-to-end.
python3 - "$TEMP/GeneratedActivationSlice.swift" "$TEMP/RealConfigSlice.swift" <<'PY'
from pathlib import Path
import sys

src = Path(sys.argv[1]).read_text()
stub_start = src.index("final class CodexConfigManager {")
stub_end = src.index("\nstruct ActivationTarget: Sendable {", stub_start)
out = src[:stub_start] + src[stub_end + 1:]
Path(sys.argv[2]).write_text(out)
PY

cat > "$TEMP/RealConfigManagerProbe.swift" <<'SWIFT'
import Darwin
import Foundation
import QuotaBackend
import SQLite3

enum AppSettings {
    struct Shared {
        func t(_ en: String, _ zh: String) -> String { en }
    }
    static let shared = Shared()
}

func aiusageCodexExecutable() -> String? { nil }
func aiusageDefaultCLIPath() -> String? { nil }

private func check(_ cond: @autoclosure () -> Bool, _ msg: String) {
    if !cond() {
        fputs("FAIL: \(msg)\n", stderr)
        exit(1)
    }
}

private func execSQL(_ dbPath: String, _ sql: String) {
    var db: OpaquePointer?
    check(sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK && db != nil, "open \(dbPath)")
    defer { if let db { sqlite3_close(db) } }
    check(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK, "sql \(sql)")
}

private func seedCookies(_ dbPath: String) {
    execSQL(dbPath, """
        CREATE TABLE IF NOT EXISTS cookies(host_key TEXT NOT NULL, name TEXT NOT NULL, value TEXT NOT NULL);
        DELETE FROM cookies;
        INSERT INTO cookies(host_key, name, value) VALUES
            ('.chatgpt.com', '_puid', 'old-puid'),
            ('.chatgpt.com', 'oai-sc', 'old-sc'),
            ('.openai.com', '_cfuvid', 'old-cfuvid'),
            ('github.com', '_gh_sess', 'keep-me');
        """)
}

private func countCookies(_ dbPath: String, whereClause: String) -> Int {
    var db: OpaquePointer?
    check(sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK && db != nil, "open \(dbPath)")
    defer { if let db { sqlite3_close(db) } }
    var stmt: OpaquePointer?
    let q = "SELECT COUNT(*) FROM cookies WHERE \(whereClause)"
    check(sqlite3_prepare_v2(db, q, -1, &stmt, nil) == SQLITE_OK && stmt != nil, "prep \(q)")
    defer { sqlite3_finalize(stmt) }
    check(sqlite3_step(stmt) == SQLITE_ROW, "step \(q)")
    return Int(sqlite3_column_int(stmt, 0))
}

private func makeAuth(account: String, user: String, email: String, refresh: String) throws -> Data {
    let claims: [String: Any] = [
        "email": email,
        "https://api.openai.com/auth": [
            "chatgpt_account_id": account,
            "chatgpt_user_id": user
        ]
    ]
    let claimsData = try JSONSerialization.data(withJSONObject: claims, options: [.sortedKeys])
    let payloadB64 = claimsData.base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
    let headerB64 = Data("{\"alg\":\"none\"}".utf8).base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
    let jwt = "\(headerB64).\(payloadB64).sig"
    let obj: [String: Any] = [
        "auth_mode": "chatgpt",
        "last_refresh": "2026-12-03T10:00:00Z",
        "tokens": [
            "account_id": account,
            "access_token": "tok-\(account)",
            "refresh_token": refresh,
            "id_token": jwt
        ]
    ]
    return try JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
}

@main
struct RealConfigManagerProbe {
    @MainActor
    static func main() async throws {
        let envHome = ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"] ?? ""
        let normalizedEnvHome = envHome.isEmpty ? "" : URL(fileURLWithPath: envHome).standardizedFileURL.path
        let fm = FileManager.default
        let actualHome = URL(fileURLWithPath: fm.homeDirectoryForCurrentUser.path).standardizedFileURL.path
        check(!normalizedEnvHome.isEmpty && actualHome == normalizedEnvHome && actualHome.contains("aiusage-codex-switch-loss"),
              "Safety guard: CFFIXED_USER_HOME must isolate CodexConfigManager.shared (got \(actualHome))")
        check(CodexConfigManager.shared.configPath.hasPrefix(actualHome),
              "Safety guard: configPath must live inside isolated temp home")

        let home = URL(fileURLWithPath: actualHome, isDirectory: true)
        let dotCodex = home.appendingPathComponent(".codex", isDirectory: true)
        let managedDir = home.appendingPathComponent("AuthImports/codex", isDirectory: true)
        let appSupportCodex = home.appendingPathComponent("Library/Application Support/Codex", isDirectory: true)
        let defaultCookies = appSupportCodex.appendingPathComponent("Default/Cookies")
        let browserCookies = appSupportCodex.appendingPathComponent("codex-browser-app/Cookies")
        let nestedCookies = appSupportCodex.appendingPathComponent("Default/Partitions/codex-browser-app/Cookies")
        try fm.createDirectory(at: dotCodex, withIntermediateDirectories: true)
        try fm.createDirectory(at: managedDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: defaultCookies.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: browserCookies.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: nestedCookies.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer {
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dotCodex.path)
            _ = Darwin.chflags(dotCodex.appendingPathComponent("auth.json.bak").path, 0)
            _ = Darwin.chflags(dotCodex.appendingPathComponent("config.toml.aiusage.bak").path, 0)
        }

        let dataA = try makeAuth(account: "acct-rc-A", user: "user-rc-A", email: "a-rc@example.invalid", refresh: "rt-rc-A")
        let dataB = try makeAuth(account: "acct-rc-B", user: "user-rc-B", email: "b-rc@example.invalid", refresh: "rt-rc-B")
        let dataC = try makeAuth(account: "acct-rc-C", user: "user-rc-C", email: "c-rc@example.invalid", refresh: "rt-rc-C")
        let dataD = try makeAuth(account: "acct-rc-D", user: "user-rc-D", email: "d-rc@example.invalid", refresh: "rt-rc-D")
        let proxyStub = Data("{\"auth_mode\":\"apikey\",\"OPENAI_API_KEY\":\"sk-proxy\"}".utf8)
        let managedB = managedDir.appendingPathComponent("b.json")
        try dataB.write(to: managedB)
        let identityB = CodexAccountIdentity(accountId: "acct-rc-B", userId: "user-rc-B", email: "b-rc@example.invalid")

        let liveAuth = dotCodex.appendingPathComponent("auth.json")
        let liveBak = dotCodex.appendingPathComponent("auth.json.bak")
        let liveStash = dotCodex.appendingPathComponent("auth.json.aiusage.bak")
        let configToml = dotCodex.appendingPathComponent("config.toml")
        let configBak = dotCodex.appendingPathComponent("config.toml.aiusage.bak")
        let pendingMarker = dotCodex.appendingPathComponent(".aiusage-cookie-cleanup-pending")

        struct FileMeta: Equatable {
            let ino: UInt64
            let mtimeSec: Int
            let mtimeNsec: Int
            let mode: Int
            let bytes: Data
        }
        func meta(of url: URL) -> FileMeta {
            var st = stat()
            check(Darwin.lstat(url.path, &st) == 0, "lstat \(url.path)")
            guard let bytes = try? Data(contentsOf: url) else {
                check(false, "read \(url.path)")
                fatalError("unreachable")
            }
            return FileMeta(
                ino: st.st_ino,
                mtimeSec: st.st_mtimespec.tv_sec,
                mtimeNsec: st.st_mtimespec.tv_nsec,
                mode: Int(st.st_mode & 0o777),
                bytes: bytes
            )
        }

        // 1) §13.1 & §15.1 real CodexConfigManager.shared.restore() marker-persistence failure (dir marker & 0500 .codex)
        // must preserve exact file IDs (st_ino), mtimes (sec+nsec), permissions, and bytes across auth.json, stash, and config files.
        for mode in ["dir_marker", "chmod_0500"] {
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dotCodex.path)
            try? fm.removeItem(at: pendingMarker)
            try proxyStub.write(to: liveAuth)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: liveAuth.path)
            try dataB.write(to: liveStash)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: liveStash.path)
            try Data("model = \"o3\"\n".utf8).write(to: configBak)
            try Data("model = \"o3\"\nopenai_base_url = \"http://127.0.0.1:9999\"\n".utf8).write(to: configToml)
            let preAuthMeta = meta(of: liveAuth)
            let preStashMeta = meta(of: liveStash)
            let preCfgMeta = meta(of: configToml)
            let preCfgBakMeta = meta(of: configBak)

            if mode == "dir_marker" {
                try fm.createDirectory(at: pendingMarker, withIntermediateDirectories: true)
            } else {
                try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dotCodex.path)
            }

            var directRestoreErr: Error?
            do { try CodexConfigManager.shared.restore() } catch { directRestoreErr = error }
            if mode == "chmod_0500" {
                try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dotCodex.path)
            }
            check(directRestoreErr != nil
                  && meta(of: liveAuth) == preAuthMeta
                  && meta(of: liveStash) == preStashMeta
                  && meta(of: configToml) == preCfgMeta
                  && meta(of: configBak) == preCfgBakMeta,
                  "RealConfig (\(mode)): direct restore() refusal must preserve exact inode, mtime, mode, and bytes")
            if mode == "dir_marker" {
                check((directRestoreErr as? ProviderError)?.code == "codex_cookie_store_unsafe",
                      "RealConfig (dir_marker): must throw codex_cookie_store_unsafe")
            } else {
                try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dotCodex.path)
            }

            let harness = ActivationHarness()
            var deactivateCalls = 0
            harness.deactivateCodexProxyBeforeSwitch = {
                deactivateCalls += 1
                try? CodexConfigManager.shared.restore()
            }
            var sliceFailed = false
            do {
                try await harness.activateSlice(selected: ActivationTarget(authFileURL: managedB, expectedIdentity: identityB), testCodexDir: dotCodex.path)
            } catch {
                sliceFailed = true
            }
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dotCodex.path)
            try? fm.removeItem(at: pendingMarker)
            check(sliceFailed
                  && deactivateCalls == 0
                  && meta(of: liveAuth) == preAuthMeta
                  && meta(of: liveStash) == preStashMeta
                  && meta(of: configToml) == preCfgMeta
                  && meta(of: configBak) == preCfgBakMeta,
                  "RealConfig (\(mode)): activateSlice must fail before calling deactivateProxy() and preserve inode/mtime/mode/bytes")
        }

        // 1a) §15.2 & §15.1: Symlinked auth.json.aiusage.bak must be rejected by direct restore() BEFORE touching auth.json or config.toml.
        let extSymStash = home.appendingPathComponent("external-stash.json")
        try dataB.write(to: extSymStash)
        try proxyStub.write(to: liveAuth)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: liveAuth.path)
        try? fm.removeItem(at: liveStash)
        try fm.createSymbolicLink(at: liveStash, withDestinationURL: extSymStash)
        try Data("model = \"o3\"\n".utf8).write(to: configBak)
        try Data("model = \"o3\"\nopenai_base_url = \"http://127.0.0.1:9999\"\n".utf8).write(to: configToml)
        let preSymAuthMeta = meta(of: liveAuth)
        let preSymCfgMeta = meta(of: configToml)
        var symRestoreCode: String?
        do { try CodexConfigManager.shared.restore() } catch let err as ProviderError { symRestoreCode = err.code }
        try? fm.removeItem(at: liveStash)
        check(symRestoreCode == "codex_cookie_store_unsafe"
              && meta(of: liveAuth) == preSymAuthMeta
              && meta(of: configToml) == preSymCfgMeta
              && !fm.fileExists(atPath: pendingMarker.path),
              "RealConfig (symlink stash): direct restore() must reject symlinked stash before mutating files or marker")

        // 1c) §15.1 actual-mutation rollback: when config.toml.aiusage.bak is immutable, restore() writes config.toml and auth.json
        // then fails unlinking config.toml.aiusage.bak -> rolls back mutated files, clears newly created marker, and keeps untouched stash inode/mtime.
        try? fm.removeItem(at: pendingMarker)
        try proxyStub.write(to: liveAuth)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: liveAuth.path)
        try dataB.write(to: liveStash)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: liveStash.path)
        try Data("model = \"o3\"\n".utf8).write(to: configBak)
        try Data("model = \"o3\"\nopenai_base_url = \"http://127.0.0.1:9999\"\n".utf8).write(to: configToml)
        let preMutStashMeta = meta(of: liveStash)
        check(Darwin.chflags(configBak.path, UInt32(UF_IMMUTABLE)) == 0, "RealConfig: mark config.toml.aiusage.bak immutable")
        var mutRollbackFailed = false
        do { try CodexConfigManager.shared.restore() } catch { mutRollbackFailed = true }
        _ = Darwin.chflags(configBak.path, 0)
        check(mutRollbackFailed
              && (try? Data(contentsOf: liveAuth)) == proxyStub
              && (try? String(contentsOf: configToml, encoding: .utf8)) == "model = \"o3\"\nopenai_base_url = \"http://127.0.0.1:9999\"\n"
              && meta(of: liveStash) == preMutStashMeta
              && !fm.fileExists(atPath: pendingMarker.path),
              "RealConfig (actual-mutation rollback): must restore mutated files, clear transient marker, and preserve untouched stash inode/mtime")

        // 1b) When proxy deactivation runs real CodexConfigManager.shared.restore() and proxy remains busy, marker persists;
        // subsequent B retry cleans cookies, and subsequent ordinary B -> B preserves B cookies.
        seedCookies(defaultCookies.path)
        seedCookies(browserCookies.path)
        seedCookies(nestedCookies.path)
        let busyProxyHarness = ActivationHarness()
        busyProxyHarness.deactivateCodexProxyBeforeSwitch = {
            try? CodexConfigManager.shared.restore()
        }
        busyProxyHarness.isCodexProxyBusy = { true }
        var proxyAbortCode: String?
        do {
            try await busyProxyHarness.activateSlice(selected: ActivationTarget(authFileURL: managedB, expectedIdentity: identityB), testCodexDir: dotCodex.path)
        } catch let err as ProviderError {
            proxyAbortCode = err.code
        }
        check(proxyAbortCode == "proxy_deactivation_failed"
              && (try? Data(contentsOf: liveAuth)) == dataB
              && !fm.fileExists(atPath: liveStash.path)
              && fm.fileExists(atPath: pendingMarker.path),
              "RealConfig: real restore() during busy proxy deactivation must persist pending marker")

        try await ActivationHarness().reapplySlice(selected: ActivationTarget(authFileURL: managedB, expectedIdentity: identityB), testCodexDir: dotCodex.path)
        for db in [defaultCookies, browserCookies, nestedCookies] {
            check(countCookies(db.path, whereClause: "host_key LIKE '%chatgpt%' OR host_key LIKE '%openai%'") == 0,
                  "RealConfig: B retry after proxy-restore abort must clean \(db.path)")
        }
        check(!fm.fileExists(atPath: pendingMarker.path), "RealConfig: B retry must clear marker")

        seedCookies(defaultCookies.path)
        seedCookies(browserCookies.path)
        seedCookies(nestedCookies.path)
        try await ActivationHarness().reapplySlice(selected: ActivationTarget(authFileURL: managedB, expectedIdentity: identityB), testCodexDir: dotCodex.path)
        for db in [defaultCookies, browserCookies, nestedCookies] {
            check(countCookies(db.path, whereClause: "host_key = '.chatgpt.com' AND name = '_puid'") == 1,
                  "RealConfig: ordinary B -> B restart must preserve cookies in \(db.path)")
        }

        // 2) §13.2 real CodexConfigManager.shared.restore() consumes distinct stash D, then writeAuthFileWithBackup fails (immutable .bak):
        // Switch & Restart must restore auth=A, bak=C, stash=D (0600), preserve cookies, and clear marker.
        for isRestart in [false, true] {
            try? fm.removeItem(at: pendingMarker)
            try dataA.write(to: liveAuth)
            try dataC.write(to: liveBak)
            try dataD.write(to: liveStash)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: liveStash.path)
            try Data("model = \"o3\"\n".utf8).write(to: configBak)
            try Data("model = \"o3\"\n".utf8).write(to: configToml)
            seedCookies(defaultCookies.path)
            seedCookies(browserCookies.path)
            seedCookies(nestedCookies.path)
            check(Darwin.chflags(liveBak.path, UInt32(UF_IMMUTABLE)) == 0, "RealConfig: mark .bak immutable")

            var failed = false
            do {
                if isRestart {
                    try await ActivationHarness().reapplySlice(selected: ActivationTarget(authFileURL: managedB, expectedIdentity: identityB), testCodexDir: dotCodex.path)
                } else {
                    try await ActivationHarness().activateSlice(selected: ActivationTarget(authFileURL: managedB, expectedIdentity: identityB), testCodexDir: dotCodex.path)
                }
            } catch {
                failed = true
            }
            _ = Darwin.chflags(liveBak.path, 0)
            let stashAttrs = try fm.attributesOfItem(atPath: liveStash.path)
            let stashMode = ((stashAttrs[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o777
            check(failed
                  && (try? Data(contentsOf: liveAuth)) == dataA
                  && (try? Data(contentsOf: liveBak)) == dataC
                  && (try? Data(contentsOf: liveStash)) == dataD
                  && stashMode == 0o600
                  && !fm.fileExists(atPath: pendingMarker.path),
                  "RealConfig (\(isRestart ? "Restart" : "Switch")): failed publish after real restore() must restore auth A, bak C, stash D at 0600, and clear marker")
            for db in [defaultCookies, browserCookies, nestedCookies] {
                check(countCookies(db.path, whereClause: "host_key LIKE '%chatgpt%' OR host_key LIKE '%openai%'") == 3,
                      "RealConfig: failed publish must preserve outgoing cookies in \(db.path)")
            }
        }
        let envPath = dotCodex.appendingPathComponent(".env")
        let modelCatalog = dotCodex.appendingPathComponent(".aiusage-global-proxy-model-catalog.json")
        let proxyConfig = Data("model = \"o3\"\nforced_login_method = \"api\"\nopenai_base_url = \"http://127.0.0.1:9000/v1\"\n".utf8)
        let nativeConfig = Data("model = \"o3\"\n".utf8)
        let catalogData = Data("{}".utf8)
        var rollbackChecks: [Bool] = []
        for isRestart in [false, true] {
            try proxyStub.write(to: liveAuth)
            try dataC.write(to: liveBak)
            try dataD.write(to: liveStash)
            try proxyConfig.write(to: configToml)
            try nativeConfig.write(to: configBak)
            try catalogData.write(to: modelCatalog)
            try CodexNoProxyFixer.apply(openAIBaseURL: "http://127.0.0.1:9000/v1", openAIAPIKey: "sk-proxy")
            let envData = try Data(contentsOf: envPath)
            check(Darwin.chflags(liveBak.path, UInt32(UF_IMMUTABLE)) == 0, "RealConfig: mark proxy rollback .bak immutable")
            let harness = ActivationHarness()
            let target = ActivationTarget(authFileURL: managedB, expectedIdentity: identityB)
            var failed = false
            do {
                if isRestart {
                    try await harness.reapplySlice(selected: target, testCodexDir: dotCodex.path)
                } else {
                    harness.deactivateCodexProxyBeforeSwitch = {}
                    try await harness.activateSlice(selected: target, testCodexDir: dotCodex.path)
                }
            } catch {
                failed = true
            }
            _ = Darwin.chflags(liveBak.path, 0)
            let authRestored = (try? Data(contentsOf: liveAuth)) == proxyStub && (try? Data(contentsOf: liveStash)) == dataD
            let configRestored = (try? Data(contentsOf: configToml)) == proxyConfig
            let configBackupRestored = (try? Data(contentsOf: configBak)) == nativeConfig
            let envRestored = (try? Data(contentsOf: envPath)) == envData
            let catalogRestored = (try? Data(contentsOf: modelCatalog)) == catalogData
            print("PROXY_CONFIG_ROLLBACK restart=\(isRestart) failed=\(failed) auth=\(authRestored) config=\(configRestored) backup=\(configBackupRestored) env=\(envRestored) catalog=\(catalogRestored)")
            rollbackChecks.append(failed && authRestored && configRestored && configBackupRestored && envRestored && catalogRestored)
        }
        check(rollbackChecks.allSatisfy { $0 }, "RealConfig: failed switch and restart must restore proxy config with proxy auth")
        print("REAL_CONFIG_MANAGER_PROBE_OK")
    }
}
SWIFT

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
  "$ROOT/AIUsage/Services/CodexNoProxyFixer.swift" \
  "$ROOT/AIUsage/ViewModels/CodexConfigManager.swift" \
  "$TEMP/RealConfigSlice.swift" \
  "$TEMP/RealConfigManagerProbe.swift" \
  -o "$TEMP/real-config-manager-probe"

mkdir -p "$TEMP/real-config-home"
CFFIXED_USER_HOME="$TEMP/real-config-home" HOME="$TEMP/real-config-home" "$TEMP/real-config-manager-probe"
