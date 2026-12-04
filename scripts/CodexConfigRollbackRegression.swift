import Darwin
import Foundation
import QuotaBackend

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
struct CodexConfigRollbackRegression {
    @MainActor
    static func main() async throws {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.standardizedFileURL
        let fixture = ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"] ?? ""
        check(!fixture.isEmpty && URL(fileURLWithPath: fixture).standardizedFileURL == home
              && home.path.contains("aiusage-codex-config-rollback"),
              "CodexConfigManager must use an isolated fixture home")
        let dotCodex = home.appendingPathComponent(".codex", isDirectory: true)
        check(CodexConfigManager.shared.configPath == dotCodex.appendingPathComponent("config.toml").path,
              "Codex config must be inside the fixture home")
        try fm.createDirectory(at: dotCodex, withIntermediateDirectories: true)

        let dataB = try makeAuth(account: "acct-B", user: "user-B", email: "b@example.invalid", refresh: "rt-B")
        let dataC = try makeAuth(account: "acct-C", user: "user-C", email: "c@example.invalid", refresh: "rt-C")
        let dataD = try makeAuth(account: "acct-D", user: "user-D", email: "d@example.invalid", refresh: "rt-D")
        let proxyStub = Data("{\"auth_mode\":\"apikey\",\"OPENAI_API_KEY\":\"sk-proxy\"}".utf8)
        let managedB = home.appendingPathComponent("managed-B.json")
        try dataB.write(to: managedB)
        let identityB = CodexAccountIdentity(accountId: "acct-B", userId: "user-B", email: "b@example.invalid")

        let liveAuth = dotCodex.appendingPathComponent("auth.json")
        let liveBak = dotCodex.appendingPathComponent("auth.json.bak")
        let liveStash = dotCodex.appendingPathComponent("auth.json.aiusage.bak")
        let configToml = dotCodex.appendingPathComponent("config.toml")
        let configBak = dotCodex.appendingPathComponent("config.toml.aiusage.bak")
        defer { _ = Darwin.chflags(liveBak.path, 0) }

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
        print("CODEX_CONFIG_ROLLBACK_REGRESSION_OK")
    }
}
