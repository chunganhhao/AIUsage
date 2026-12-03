// OS/auth seams are fake. Flow, both callers and banner are extracted from production.
import Foundation
import SwiftUI
import AppKit
import os.log
import QuotaBackend

private let providerActivationLog = Logger(subsystem: "local.aiusage.restart-fixture", category: "ProviderActivation")
struct ProviderAccountEntry {}
final class Settings {
    var chinese = false
    func t(_ en: String, _ zh: String) -> String { chinese ? zh : en }
}
func L(_ en: String, _ zh: String) -> String { en }
struct MenuBarRestartPrompt {
    var providerId = "codex"
    let entry = ProviderAccountEntry()
    let appDisplayName = "Codex"
    let accountLabel = "Fixture account"
}
// No real process is queried, terminated or launched by these types.
final class FakeApplication {
    var isTerminated: Bool {
        if !Boundary.running { return true }
        if Boundary.quitRequested && Boundary.quitPollsRemaining > 0 {
            Boundary.quitPollsRemaining -= 1
            if Boundary.quitPollsRemaining == 0 {
                Boundary.running = false
                return true
            }
        }
        return false
    }
    func terminate() -> Bool {
        Boundary.quitRequested = true
        if Boundary.quitAccepted && !Boundary.stuck && Boundary.quitPollsRemaining == 0 {
            Boundary.running = false
        }
        return Boundary.quitAccepted
    }
}
enum NSRunningApplication {
    static func runningApplications(withBundleIdentifier: String) -> [FakeApplication] { Boundary.running ? [FakeApplication()] : [] }
}
final class NSWorkspace {
    static let shared = NSWorkspace()
    class OpenConfiguration { var activates = false }
    func openApplication(at: URL, configuration: OpenConfiguration) async throws {
        if Boundary.launchFails { throw NSError(domain: "fixture-secret-domain", code: 42, userInfo: [NSLocalizedDescriptionKey: "fixture-secret-token"]) }
        Boundary.opened = true
    }
}
enum Boundary {
    static var installed = true, running = true, quitAccepted = true, stuck = false, helpers = false
    static var helpersExitOnTerminate = false, helperTerminateCalls = 0, quitPollsRemaining = 0
    static var reapplyFails = false, launchFails = false, quitRequested = false, reapplied = false, opened = false
    static var permissionDiagnostic: String? = nil
    static var reapplyError: Error? = nil
    static func reset() {
        installed = true; running = true; quitAccepted = true; stuck = false; helpers = false
        helpersExitOnTerminate = false; helperTerminateCalls = 0; quitPollsRemaining = 0
        reapplyFails = false; launchFails = false; quitRequested = false; reapplied = false; opened = false
        permissionDiagnostic = nil; reapplyError = nil
    }
}
final class ProviderActivationManager: ObservableObject {
    static let shared = ProviderActivationManager()
    let settings = Settings()
    @Published var isCodexRestarting = false
    @Published var lastCodexPermissionDiagnostic: String? = nil
    var isCodexAppInstalled: Bool { Boundary.installed }
    static let codexBundleIdentifier = "fixture-only"
    static func resolveInstalledCodexAppURL() -> URL? { Boundary.installed ? URL(fileURLWithPath: "/tmp/fixture-only.app") : nil }
    static func isCodexChildHelperRunning(appBundlePath: String) -> Bool { Boundary.helpers }
    static func terminateOrphanedCodexChildHelpers(appBundlePath: String) {
        Boundary.helperTerminateCalls += 1
        if Boundary.helpersExitOnTerminate {
            Boundary.helpers = false
        }
    }
    func activateCodexAccount(entry: ProviderAccountEntry) async throws {
        Boundary.reapplied = true
        lastCodexPermissionDiagnostic = Boundary.permissionDiagnostic
        if let err = Boundary.reapplyError { throw err }
    }
    func reapplyCodexAccountForRestart(fallbackEntry: ProviderAccountEntry?) async throws {
        Boundary.reapplied = true
        lastCodexPermissionDiagnostic = Boundary.permissionDiagnostic
        if let err = Boundary.reapplyError { throw err }
        if Boundary.reapplyFails { throw NSError(domain: "fixture-secret-domain", code: 41, userInfo: [NSLocalizedDescriptionKey: "fixture-secret-token"]) }
    }
    func restartAntigravityApp(fallbackEntry: ProviderAccountEntry?) async -> Bool { false }
    // PRODUCTION_FLOW
}
@MainActor final class LocalCaller {
    let activation = ProviderActivationManager.shared
    var activeEntry: ProviderAccountEntry? = ProviderAccountEntry()
    var isRestartingCodex = false
    var statusBannerIsError = false
    var statusBannerMessage: String?
    var refreshCount = 0
    func refreshEnvironment() { refreshCount += 1 }
    // PRODUCTION_LOCAL
}
@MainActor final class MenuCaller {
    var isConfirmingRestart = false
    var pendingRestartPrompt: MenuBarRestartPrompt?
    var activationSuccess = false
    var activationMessage: String?
    // PRODUCTION_MENU
}
struct DiagnosticBanner: View {
    let message: String
    @State var statusBannerMessage: String?
    let isRestartingCodex = false
    @ObservedObject var activation = ProviderActivationManager.shared
    struct EnvironmentSummary { let isAppInstalled = true }
    let envSummary = EnvironmentSummary()
    let colorScheme = ColorScheme.dark
    func restartCodex() {}
    var body: some View { statusBanner(message, isError: true).padding().frame(width: 950) }
    // PRODUCTION_BANNER
}
@main struct Regression {
    @MainActor static var assertions = 0
    @MainActor static func check(_ value: @autoclosure () -> Bool, _ message: String) {
        assertions += 1; precondition(value(), message)
    }
    @MainActor static func verify(_ output: URL) async {
        let manager = ProviderActivationManager.shared
        for stage in ["resolve_app", "request_quit", "wait_for_quit", "wait_for_helpers", "reapply_account", "launch_app", "busy"] {
            Boundary.reset()
            switch stage {
            case "resolve_app": Boundary.installed = false
            case "request_quit": Boundary.quitAccepted = false
            case "wait_for_quit": Boundary.stuck = true
            case "wait_for_helpers": Boundary.helpers = true
            case "reapply_account": Boundary.reapplyFails = true
            case "launch_app": Boundary.launchFails = true
            default: manager.isCodexRestarting = true
            }
            for chinese in [false, true] {
                manager.settings.chinese = chinese
                do {
                    try await manager.restartCodexApp(timeoutSeconds: 0.02, pollIntervalMilliseconds: 10)
                    fatalError("missing failure for \(stage)")
                } catch let error as ProviderError {
                    check(error.code == "codex_restart_" + stage, "wrong phase")
                    check(!error.localizedDescription.contains("fixture-secret"), "secret escaped")
                    check(error.message.contains(chinese ? "Codex" : "Codex") || stage == "launch_app", "missing explanation")
                } catch { fatalError("wrong error type: \(error)") }
                check(manager.isCodexRestarting == (stage == "busy"), "busy lifecycle changed")
                check(!Boundary.opened, "unsafe relaunch after failure")
            }
            manager.isCodexRestarting = false
        }
        manager.settings.chinese = false
        for running in [true, false] {
            Boundary.reset(); Boundary.running = running
            do { try await manager.restartCodexApp() } catch { fatalError("success control failed") }
            check(Boundary.opened && Boundary.reapplied && !manager.isCodexRestarting, "success path changed")
            check(Boundary.quitRequested == running, "quit requested for absent app")
        }
        // Multi-tick graceful quit with default 20s timeout and helper SIGTERM drain recovery must both succeed.
        Boundary.reset(); Boundary.quitPollsRemaining = 3
        do { try await manager.restartCodexApp(pollIntervalMilliseconds: 10) } catch { fatalError("delayed quit recovery failed: \(error)") }
        check(Boundary.opened && Boundary.reapplied && Boundary.quitPollsRemaining == 0 && !manager.isCodexRestarting, "delayed quit failed")

        Boundary.reset(); Boundary.helpers = true; Boundary.helpersExitOnTerminate = true
        do { try await manager.restartCodexApp(timeoutSeconds: 0.3, pollIntervalMilliseconds: 10) } catch { fatalError("helper SIGTERM recovery failed: \(error)") }
        check(Boundary.opened && Boundary.reapplied && Boundary.helperTerminateCalls == 1 && !Boundary.helpers && !manager.isCodexRestarting, "helper drain recovery failed")
        // Execute both exact production UI callbacks, not a rewritten error mapper.
        for fails in [true, false] {
            Boundary.reset(); Boundary.installed = !fails
            let local = LocalCaller(); local.restartCodex()
            for _ in 0..<200 where local.isRestartingCodex { try? await Task.sleep(nanoseconds: 10_000_000) }
            check(!local.isRestartingCodex && local.refreshCount == 1, "Local caller stuck")
            check(local.statusBannerIsError == fails, "Local caller error styling")
            check(local.statusBannerMessage?.contains("codex_restart_resolve_app") == fails, "Local caller lost phase")
            Boundary.reset(); Boundary.installed = !fails
            let menu = MenuCaller(); menu.pendingRestartPrompt = .init(); menu.confirmAndRestartApp(for: .init())
            for _ in 0..<200 where menu.isConfirmingRestart { try? await Task.sleep(nanoseconds: 10_000_000) }
            check(!menu.isConfirmingRestart && menu.pendingRestartPrompt == nil, "Menu caller stuck")
            check(menu.activationSuccess == !fails, "Menu caller success state")
            check(menu.activationMessage?.contains("codex_restart_resolve_app") == fails, "Menu caller lost phase")
        }
        Boundary.reset(); Boundary.permissionDiagnostic = "Could not tighten Codex managed auth permissions (errno 1)."
        let localPerm = LocalCaller(); localPerm.restartCodex()
        for _ in 0..<200 where localPerm.isRestartingCodex { try? await Task.sleep(nanoseconds: 10_000_000) }
        check(!localPerm.statusBannerIsError
              && (localPerm.statusBannerMessage?.contains("Codex.app restarted") == true)
              && (localPerm.statusBannerMessage?.contains("errno 1") == true),
              "Local restart success must include redacted permission diagnostic when set")
        let menuPerm = MenuCaller(); menuPerm.pendingRestartPrompt = .init(); menuPerm.confirmAndRestartApp(for: .init())
        for _ in 0..<200 where menuPerm.isConfirmingRestart { try? await Task.sleep(nanoseconds: 10_000_000) }
        check(menuPerm.activationSuccess
              && (menuPerm.activationMessage?.contains("restarted") == true)
              && (menuPerm.activationMessage?.contains("errno 1") == true),
              "Menu restart success must include redacted permission diagnostic when set")

        Boundary.reset(); Boundary.permissionDiagnostic = nil
        let localClean = LocalCaller(); localClean.restartCodex()
        for _ in 0..<200 where localClean.isRestartingCodex { try? await Task.sleep(nanoseconds: 10_000_000) }
        check(manager.lastCodexPermissionDiagnostic == nil
              && (localClean.statusBannerMessage?.contains("errno") == false),
              "Clean follow-up Local restart must reset stale permission diagnostic")
        let menuClean = MenuCaller(); menuClean.pendingRestartPrompt = .init(); menuClean.confirmAndRestartApp(for: .init())
        for _ in 0..<200 where menuClean.isConfirmingRestart { try? await Task.sleep(nanoseconds: 10_000_000) }
        check(manager.lastCodexPermissionDiagnostic == nil
              && (menuClean.activationMessage?.contains("errno") == false),
              "Clean follow-up Menu restart must reset stale permission diagnostic")

        Boundary.reset()
        Boundary.reapplyError = ProviderError(
            "codex_cookie_cleanup_failed",
            "Could not clear Codex Desktop session cookies because a cookie store is busy or unavailable. Quit Codex and try again."
        )
        let localBusy = LocalCaller(); localBusy.restartCodex()
        for _ in 0..<200 where localBusy.isRestartingCodex { try? await Task.sleep(nanoseconds: 10_000_000) }
        check(localBusy.statusBannerIsError && !Boundary.opened
              && (localBusy.statusBannerMessage?.contains("codex_restart_reapply_account") == true)
              && (localBusy.statusBannerMessage?.contains("cookie store is busy") == true)
              && (localBusy.statusBannerMessage?.contains("Reconnect") == false),
              "Local busy-store restart failure must preserve sanitized retry guidance without relaunch")
        let menuBusy = MenuCaller(); menuBusy.pendingRestartPrompt = .init(); menuBusy.confirmAndRestartApp(for: .init())
        for _ in 0..<200 where menuBusy.isConfirmingRestart { try? await Task.sleep(nanoseconds: 10_000_000) }
        check(!menuBusy.activationSuccess && !Boundary.opened
              && (menuBusy.activationMessage?.contains("codex_restart_reapply_account") == true)
              && (menuBusy.activationMessage?.contains("cookie store is busy") == true)
              && (menuBusy.activationMessage?.contains("Reconnect") == false),
              "Menu busy-store restart failure must preserve sanitized retry guidance without relaunch")

        Boundary.reset()
        Boundary.reapplyError = ProviderError(
            "codex_cookie_cleanup_incomplete",
            "Could not finish clearing all Codex Desktop session cookies after updating credentials. Retry switching accounts before opening Codex."
        )
        let localIncomplete = LocalCaller(); localIncomplete.restartCodex()
        for _ in 0..<200 where localIncomplete.isRestartingCodex { try? await Task.sleep(nanoseconds: 10_000_000) }
        check(localIncomplete.statusBannerIsError && !Boundary.opened
              && (localIncomplete.statusBannerMessage?.contains("codex_restart_reapply_account") == true)
              && (localIncomplete.statusBannerMessage?.contains("Could not finish clearing all Codex Desktop session cookies") == true)
              && (localIncomplete.statusBannerMessage?.contains("Reconnect") == false),
              "Local incomplete-cookie restart failure must preserve sanitized retry guidance without relaunch")

        Boundary.reset()
        Boundary.reapplyError = ProviderError(
            "codex_cookie_cleanup_incomplete",
            "Could not finalize Codex Desktop session cookie cleanup state. Quit Codex and retry before opening Codex."
        )
        let localMarkerFinalize = LocalCaller(); localMarkerFinalize.restartCodex()
        for _ in 0..<200 where localMarkerFinalize.isRestartingCodex { try? await Task.sleep(nanoseconds: 10_000_000) }
        check(localMarkerFinalize.statusBannerIsError && !Boundary.opened
              && (localMarkerFinalize.statusBannerMessage?.contains("codex_restart_reapply_account") == true)
              && (localMarkerFinalize.statusBannerMessage?.contains("finalize Codex Desktop session cookie cleanup state") == true)
              && (localMarkerFinalize.statusBannerMessage?.contains("Reconnect") == false),
              "Local marker-finalize restart failure must preserve sanitized retry guidance without relaunch")
        let menuMarkerFinalize = MenuCaller(); menuMarkerFinalize.pendingRestartPrompt = .init(); menuMarkerFinalize.confirmAndRestartApp(for: .init())
        for _ in 0..<200 where menuMarkerFinalize.isConfirmingRestart { try? await Task.sleep(nanoseconds: 10_000_000) }
        check(!menuMarkerFinalize.activationSuccess && !Boundary.opened
              && (menuMarkerFinalize.activationMessage?.contains("codex_restart_reapply_account") == true)
              && (menuMarkerFinalize.activationMessage?.contains("finalize Codex Desktop session cookie cleanup state") == true)
              && (menuMarkerFinalize.activationMessage?.contains("Reconnect") == false),
              "Menu marker-finalize restart failure must preserve sanitized retry guidance without relaunch")

        Boundary.reset()
        Boundary.reapplyError = ProviderError(
            "codex_auth_rollback_incomplete",
            "Could not fully restore the previous Codex credentials and backup after a write failure. Verify your account before opening Codex."
        )
        let localRollbackErr = LocalCaller(); localRollbackErr.restartCodex()
        for _ in 0..<200 where localRollbackErr.isRestartingCodex { try? await Task.sleep(nanoseconds: 10_000_000) }
        check(localRollbackErr.statusBannerIsError && !Boundary.opened
              && (localRollbackErr.statusBannerMessage?.contains("codex_restart_reapply_account") == true)
              && (localRollbackErr.statusBannerMessage?.contains("restore the previous Codex credentials") == true)
              && (localRollbackErr.statusBannerMessage?.contains("Reconnect") == false),
              "Local auth-rollback-incomplete restart failure must preserve sanitized retry guidance without relaunch")

        Boundary.reset(); Boundary.reapplyFails = true
        let local = LocalCaller(); local.restartCodex()
        for _ in 0..<200 where local.isRestartingCodex { try? await Task.sleep(nanoseconds: 10_000_000) }
        let message = local.statusBannerMessage!
        check(message.contains("codex_restart_reapply_account"), "missing native banner phase")
        let host = NSHostingView(rootView: DiagnosticBanner(message: message))
        host.frame = CGRect(x: 0, y: 0, width: 950, height: 140)
        host.layoutSubtreeIfNeeded()
        let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try! bitmap.representation(using: .png, properties: [:])!.write(to: output.appendingPathComponent("restart-failure-banner.png"))
        print("PASS: \(assertions) restart diagnostics assertions; exact flow, Local/Menu callbacks and native SwiftUI banner; fake OS/auth only")
    }
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        if CommandLine.arguments.contains("--verify") {
            Task { await verify(URL(fileURLWithPath: CommandLine.arguments.last!)); app.terminate(nil) }
        } else {
            let message = ProviderError("codex_restart_reapply_account", "Codex quit, but the selected account could not be reapplied safely. Reconnect or select the account again before retrying.").localizedDescription
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 950, height: 160), styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.title = "AIUsage Restart Diagnostics — Isolated Fixture"
            window.contentView = NSHostingView(rootView: DiagnosticBanner(message: message))
            window.center(); window.makeKeyAndOrderFront(nil)
            app.activate(ignoringOtherApps: true)
        }
        app.run()
    }
}
