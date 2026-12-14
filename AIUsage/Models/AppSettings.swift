import Darwin
import Foundation
import SwiftUI
import Combine
import AppKit

// MARK: - Navigation (used by AppState.selectedSection)

enum AppSection: String, Hashable {
    case dashboard
    /// 会话中心：浏览 Claude Code / Codex / OpenCode 的本地会话并一键继续（docs/SESSION_CENTER_DESIGN.md）。
    case sessions
    /// 订阅账号：监控登录类账号（Claude / Codex / Cursor 等）的订阅额度与用量。
    case providerAccounts
    /// CPA 网关：管理官方 CLIProxyAPI sidecar、版本更新与多订阅账号池（仅 Codex Go/Free）。
    case subscriptionGateway
    /// API 提供商：统一上游配置，分发到三套代理。
    case apiProviders
    case costTracking
    case callAnalytics
    case proxyManagement
    case codexProxyManagement
    case opencodeManagement
    case codexLocalManagement
    case antigravityManagement
    /// Claude Science 代理：免订阅启动 Science（隔离沙箱 + 本地虚拟登录），推理走第三方模型。
    case scienceProxyManagement
    case inbox
    case settings

    /// 旧版「服务商」入口的 rawValue。v0.11 后拆成 `providerAccounts` + `apiProviders`，
    /// 仅用于迁移历史持久化数据（隐藏状态等），不再作为有效导航分区。
    static let legacyProvidersRawValue = "providers"
}

// MARK: - Quota card appearance

enum CardQuotaIndicatorStyle: String, CaseIterable {
    case bar
    case ring
    case segments
}

enum CardQuotaIndicatorMetric: String, CaseIterable {
    case remaining
    case used
}

// MARK: - Menu bar display

enum MenuBarDisplayMode: String, CaseIterable {
    case iconOnly
    case iconAndMetric
    case metricOnly
}

enum MenuBarQuotaFormat: String, CaseIterable, Sendable {
    case windowSplit
    case lowestPercent
}

enum MenuBarMetricType: String, CaseIterable {
    case quota
    case cost
    case both

    var showsQuota: Bool { self == .quota || self == .both }
    var showsCost: Bool { self == .cost || self == .both }
}

// MARK: - Menu bar cost source config (per-source period + metric)

enum MenuBarCostPeriod: String, CaseIterable, Codable {
    case today
    case week
    case month
    case overall
}

enum MenuBarCostMetric: String, CaseIterable, Codable {
    case cost
    case tokens
}

struct MenuBarCostSourceConfig: Codable, Equatable {
    var period: MenuBarCostPeriod
    var metric: MenuBarCostMetric

    static let `default` = MenuBarCostSourceConfig(period: .month, metric: .cost)
}

extension MenuBarCostPeriod {
    /// Lower bound for filtering timestamped data, or nil for "all time".
    func sinceDate(calendar: Calendar = .current, now: Date = Date()) -> Date? {
        switch self {
        case .today:
            return calendar.startOfDay(for: now)
        case .week:
            return calendar.dateInterval(of: .weekOfYear, for: now)?.start
                ?? calendar.date(byAdding: .day, value: -7, to: calendar.startOfDay(for: now))
        case .month:
            return calendar.dateInterval(of: .month, for: now)?.start
                ?? calendar.date(byAdding: .day, value: -30, to: calendar.startOfDay(for: now))
        case .overall:
            return nil
        }
    }
}

// MARK: - UserDefaults keys

/// Central namespace for `UserDefaults` / `@AppStorage` keys (values must stay stable for migration).
enum DefaultsKey {
    static let activeCodexAccountId = "activeCodexAccountId"
    static let activeProviderAccountIds = "activeProviderAccountIds"
    static let appLanguage = "appLanguage"
    static let autoRefreshInterval = "autoRefreshInterval"
    static let backendMode = "backendMode"
    static let ccSwitchConfigDirOverride = "ccSwitchConfigDirOverride"
    static let claudeCodeDailyThreshold = "claudeCodeDailyThreshold"
    static let claudeCodeLastNotifiedDate = "claudeCodeLastNotifiedDate"
    static let claudeCodeRefreshInterval = "claudeCodeRefreshInterval"
    static let claudeHubSelectedTab = "claudeHubSelectedTab"
    /// 关闭主窗口时最小化到托盘（issue #39）：Dock 可见时关窗即隐藏 Dock 图标并常驻菜单栏，
    /// 从菜单栏唤起时再恢复 Dock 图标。缺省=false。
    static let closeToTray = "closeToTray"
    static let cnyExchangeRate = "cnyExchangeRate"
    static let displayCurrency = "displayCurrency"
    static let hiddenSidebarSections = "hiddenSidebarSections"
    static let hideDockIcon = "hideDockIcon"
    /// 关闭主窗口后是否保持后台运行（issue #31，与隐藏 Dock 解耦）。缺省=true（保持历史行为）。
    static let keepRunningInBackground = "keepRunningInBackground"
    /// 启动后是否隐藏主窗口、仅驻留菜单栏（issue #30 静默自启动）。缺省=false。
    static let launchHidden = "launchHidden"
    static let lowQuotaThreshold = "lowQuotaThreshold"
    static let menuBarDisplayMode = "menuBarDisplayMode"
    static let menuBarQuotaFormat = "menuBarQuotaFormat"
    static let menuBarMetricType = "menuBarMetricType"
    static let menuBarAutoFollowActiveProviders = "menuBarAutoFollowActiveProviders"
    static let menuBarPinnedQuotaAccountIds = "menuBarPinnedQuotaAccountIds"
    static let menuBarPinnedCostSourceIds = "menuBarPinnedCostSourceIds"
    static let menuBarCostSourceConfigs = "menuBarCostSourceConfigs"
    static let proxyActivatedConfigId = "proxyActivatedConfigId"
    static let proxyActivatedCodexConfigId = "proxyActivatedCodexConfigId"
    static let proxyAutoRestoreOnLaunch = "proxyAutoRestoreOnLaunch"
    static let proxyOnlyRunningIds = "proxyOnlyRunningIds"
    static let proxyConnectivityResults = "proxyConnectivityResults"
    static let proxyConfigurations = "proxyConfigurations"
    static let proxyLogRetentionDays = "proxyLogRetentionDays"
    static let proxyLogs = "proxyLogs"
    static let proxyStatistics = "proxyStatistics"
    static let proxyStatsChartRange = "proxyStatsChartRange"
    static let proxyStatsMetric = "proxyStatsMetric"
    static let proxyStatsPeriod = "proxyStatsPeriod"
    static let proxyStatsFamily = "proxyStatsFamily"
    static let proxyStatsTrack = "proxyStatsTrack"
    static let quotaIndicatorMetric = "quotaIndicatorMetric"
    static let quotaIndicatorStyle = "quotaIndicatorStyle"
    static let readAlertIds = "readAlertIds"
    static let remoteHost = "remoteHost"
    static let remotePort = "remotePort"
    static let selectedProviderIds = "selectedProviderIds"
    /// 会话中心「继续对话」使用的终端（SessionTerminal.rawValue）。缺省=按已安装情况自动选择。
    static let sessionResumeTerminal = "sessionResumeTerminal"
    /// 菜单栏「最近会话」是否展开。缺省=true。
    static let menuBarRecentSessionsExpanded = "menuBarRecentSessionsExpanded"
    /// 菜单栏「费用」「用量」区块是否展开。缺省=true。
    static let menuBarCostExpanded = "menuBarCostExpanded"
    static let menuBarUsageExpanded = "menuBarUsageExpanded"
    /// 后台自动同步各节点的上游模型与 models.dev 公开价格。缺省=true。
    static let modelAutoSyncEnabled = "modelAutoSyncEnabled"
    /// 侧边栏左下角的合作服务商推荐位。缺省=false，可在设置里按需开启。
    static let showSponsorSpot = "showSponsorSpot"
    /// 会话中心全文搜索：在本机缓存目录建正文索引，搜索也覆盖回复与工具调用。缺省=false（用户确认后开启）。
    static let sessionFullTextSearch = "sessionFullTextSearch"
    /// 主机端：是否把本机额度快照只读共享给远程模式的其它 AIUsage。缺省=false。
    static let shareQuotaEnabled = "shareQuotaEnabled"
    static let shareQuotaPort = "shareQuotaPort"
    static let showNotifications = "showNotifications"
    /// 侧边栏「本地」分组的展开/收起状态。缺省=true（展开）。
    static let sidebarLocalGroupExpanded = "sidebarLocalGroupExpanded"
    /// 侧边栏「代理」分组的展开/收起状态。缺省=true（展开）。
    static let sidebarProxiesGroupExpanded = "sidebarProxiesGroupExpanded"
    static let themeMode = "themeMode"
}

// MARK: - AppSettings

/// User-facing preferences persisted in `UserDefaults` (non-secret): theme, language, refresh cadence, remote backend, quota card UI.
final class AppSettings: ObservableObject {
    static let shared = AppSettings()

    static let supportedAutoRefreshIntervals: [Int] = [30, 60, 180, 300, 600, 900, 1800, 3600, 0]
    static let defaultAutoRefreshInterval = 300

    static let supportedClaudeCodeRefreshIntervals: [Int] = [10, 30, 60, 180, 300, 600, 0]
    static let defaultClaudeCodeRefreshInterval = 30

    /// CNY/USD 近似汇率默认值（1 USD ≈ 7 CNY）。仅用于把人民币录入价折算成 USD 落盘、
    /// 以及费用以人民币显示时的换算；非真实计费汇率，可由用户在设置里调整。
    static let defaultCNYPerUSD: Double = 7.0

    /// 线程安全读取当前 CNY/USD 汇率（模型/工具层折算可能跑在非主线程，故直接读 UserDefaults，
    /// 与 `formatCurrency` 同源）。未设置或非正数时回退默认 7。
    static var cnyPerUSD: Double {
        let raw = UserDefaults.standard.double(forKey: DefaultsKey.cnyExchangeRate)
        return raw > 0 ? raw : defaultCNYPerUSD
    }

    @Published var themeMode: String = UserDefaults.standard.string(forKey: DefaultsKey.themeMode) ?? "system"

    @Published var autoRefreshInterval: Int = {
        let defaults = UserDefaults.standard
        let storedValue = defaults.object(forKey: DefaultsKey.autoRefreshInterval) != nil
            ? defaults.integer(forKey: DefaultsKey.autoRefreshInterval)
            : AppSettings.defaultAutoRefreshInterval
        return AppSettings.normalizedAutoRefreshInterval(storedValue)
    }()

    @Published var claudeCodeRefreshInterval: Int = {
        let defaults = UserDefaults.standard
        let storedValue = defaults.object(forKey: DefaultsKey.claudeCodeRefreshInterval) != nil
            ? defaults.integer(forKey: DefaultsKey.claudeCodeRefreshInterval)
            : AppSettings.defaultClaudeCodeRefreshInterval
        return AppSettings.normalizedClaudeCodeRefreshInterval(storedValue)
    }()

    /// CNY/USD 汇率（1 USD = ? CNY），默认 7；设置页可调，三处折算（OpenCode 定价录入、
    /// 费用显示、Claude/Codex 代理定价）统一读它，保证录入与显示口径一致。
    @Published var cnyExchangeRate: Double = {
        let raw = UserDefaults.standard.double(forKey: DefaultsKey.cnyExchangeRate)
        return raw > 0 ? raw : AppSettings.defaultCNYPerUSD
    }()

    @Published var language: String = UserDefaults.standard.string(forKey: DefaultsKey.appLanguage) ?? "en"
    @Published var quotaIndicatorStyle: CardQuotaIndicatorStyle = CardQuotaIndicatorStyle(rawValue: UserDefaults.standard.string(forKey: DefaultsKey.quotaIndicatorStyle) ?? "") ?? .bar
    @Published var quotaIndicatorMetric: CardQuotaIndicatorMetric = CardQuotaIndicatorMetric(rawValue: UserDefaults.standard.string(forKey: DefaultsKey.quotaIndicatorMetric) ?? "") ?? .remaining

    /// Claude Gateway ledger threshold. The persisted key retains its legacy
    /// name so existing user preferences migrate without a reset.
    @Published var claudeDailyThreshold: Double = {
        let defaults = UserDefaults.standard
        let storedValue = defaults.object(forKey: DefaultsKey.claudeCodeDailyThreshold) != nil
            ? defaults.double(forKey: DefaultsKey.claudeCodeDailyThreshold)
            : 0.0
        return storedValue
    }()

    /// Persisted calendar day string (YYYY-MM-DD) for Claude cost alert de-duplication.
    var lastNotifiedDate: String? {
        get { UserDefaults.standard.string(forKey: DefaultsKey.claudeCodeLastNotifiedDate) }
        set { UserDefaults.standard.set(newValue, forKey: DefaultsKey.claudeCodeLastNotifiedDate) }
    }

    private static let menuBarAutoFollowMigrationKey = "menuBarAutoFollowMigration.v1"

    @Published var menuBarDisplayMode: MenuBarDisplayMode = MenuBarDisplayMode(rawValue: UserDefaults.standard.string(forKey: DefaultsKey.menuBarDisplayMode) ?? "") ?? .iconAndMetric
    @Published var menuBarQuotaFormat: MenuBarQuotaFormat = MenuBarQuotaFormat(rawValue: UserDefaults.standard.string(forKey: DefaultsKey.menuBarQuotaFormat) ?? "") ?? .windowSplit
    @Published var menuBarMetricType: MenuBarMetricType = MenuBarMetricType(rawValue: UserDefaults.standard.string(forKey: DefaultsKey.menuBarMetricType) ?? "") ?? .quota
    @Published var menuBarAutoFollowActiveProviders: Set<String> = {
        let defaults = UserDefaults.standard
        if let stored = defaults.stringArray(forKey: DefaultsKey.menuBarAutoFollowActiveProviders) {
            return Set(stored)
        }
        if !defaults.bool(forKey: AppSettings.menuBarAutoFollowMigrationKey) {
            let initial: Set<String> = ["antigravity"]
            defaults.set(Array(initial), forKey: DefaultsKey.menuBarAutoFollowActiveProviders)
            defaults.set(true, forKey: AppSettings.menuBarAutoFollowMigrationKey)
            return initial
        }
        return []
    }()
    @Published var menuBarPinnedQuotaAccountIds: Set<String> = {
        let stored = UserDefaults.standard.stringArray(forKey: DefaultsKey.menuBarPinnedQuotaAccountIds) ?? []
        return Set(stored)
    }()
    @Published var menuBarPinnedCostSourceIds: Set<String> = {
        let stored = UserDefaults.standard.stringArray(forKey: DefaultsKey.menuBarPinnedCostSourceIds) ?? []
        return Set(stored)
    }()
    @Published var menuBarCostSourceConfigs: [String: MenuBarCostSourceConfig] = {
        guard let data = UserDefaults.standard.data(forKey: DefaultsKey.menuBarCostSourceConfigs),
              let decoded = try? JSONDecoder().decode([String: MenuBarCostSourceConfig].self, from: data) else {
            return [:]
        }
        return decoded
    }()

    func costSourceConfig(for id: String) -> MenuBarCostSourceConfig {
        menuBarCostSourceConfigs[id] ?? .default
    }

    func setCostSourceConfig(_ config: MenuBarCostSourceConfig, for id: String) {
        var next = menuBarCostSourceConfigs
        next[id] = config
        menuBarCostSourceConfigs = next
    }

    @Published var backendMode: String = UserDefaults.standard.string(forKey: DefaultsKey.backendMode) ?? "local"
    @Published var remoteHost: String = UserDefaults.standard.string(forKey: DefaultsKey.remoteHost) ?? "127.0.0.1"
    @Published var remotePort: Int = UserDefaults.standard.integer(forKey: DefaultsKey.remotePort) == 0 ? 4318 : UserDefaults.standard.integer(forKey: DefaultsKey.remotePort)

    /// 远程后端的基础 URL：容忍用户粘贴的 `http://host:port/`，并给 IPv6 字面量加方括号。
    var remoteBaseURL: String {
        Self.remoteBaseURL(host: remoteHost, port: remotePort)
    }

    static func remoteBaseURL(host rawHost: String, port: Int) -> String {
        let trimmed = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let scheme = trimmed.lowercased().hasPrefix("https://") ? "https" : "http"
        var host = parseRemoteAddress(trimmed).host
        if host.isEmpty { host = "127.0.0.1" }
        let formattedHost = host.contains(":") ? "[\(host)]" : host
        return "\(scheme)://\(formattedHost):\(port)"
    }

    static func resolveRemoteSettingsAddress(
        _ input: String, savedHost: String, savedPort: Int, portInput: String
    ) -> (host: String, port: Int) {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let usesHTTPS = trimmed.lowercased().hasPrefix("https://")
        let parsed = parseRemoteAddress(trimmed)
        let host = parsed.host.isEmpty ? "127.0.0.1" : (usesHTTPS ? "https://\(parsed.host)" : parsed.host)
        let savedTrimmed = savedHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let savedUsesHTTPS = savedTrimmed.lowercased().hasPrefix("https://")
        let savedParsedHost = parseRemoteAddress(savedTrimmed).host
        let isSameEndpoint = usesHTTPS == savedUsesHTTPS
            && remoteHostsMatch(
                parsed.host.isEmpty ? "127.0.0.1" : parsed.host,
                savedParsedHost.isEmpty ? "127.0.0.1" : savedParsedHost
            )
        let enteredPort = Int(portInput.trimmingCharacters(in: .whitespaces))
        let shouldDefaultHTTPSPort = usesHTTPS && !isSameEndpoint && (enteredPort == nil || enteredPort == savedPort)
        let port = parsed.port ?? (shouldDefaultHTTPSPort ? 443 : enteredPort) ?? (usesHTTPS ? 443 : 4318)
        return (host, port)
    }

    nonisolated static func remoteHostsMatch(_ lhs: String, _ rhs: String) -> Bool {
        func decodeIPv6Zone(_ raw: Substring) -> String? {
            raw.hasPrefix("25") ? String(raw.dropFirst(2)).removingPercentEncoding : String(raw)
        }
        let left = lhs.hasPrefix("[") && lhs.hasSuffix("]") ? lhs.dropFirst().dropLast() : lhs[...]
        let right = rhs.hasPrefix("[") && rhs.hasSuffix("]") ? rhs.dropFirst().dropLast() : rhs[...]
        let lhsParts = left.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false)
        let rhsParts = right.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false)
        var lhsAddress = in6_addr()
        var rhsAddress = in6_addr()
        let lhsBase = String(lhsParts[0])
        let rhsBase = String(rhsParts[0])
        if lhsBase.withCString({ inet_pton(AF_INET6, $0, &lhsAddress) }) == 1,
           rhsBase.withCString({ inet_pton(AF_INET6, $0, &rhsAddress) }) == 1 {
            if let lhsZone = lhsParts.dropFirst().first ?? (rhsParts.count > 1 ? ""[...] : nil),
               let rhsZone = rhsParts.dropFirst().first ?? (lhsParts.count > 1 ? ""[...] : nil) {
                guard let decodedLeft = decodeIPv6Zone(lhsZone),
                      let decodedRight = decodeIPv6Zone(rhsZone),
                      !decodedLeft.isEmpty,
                      decodedLeft == decodedRight else {
                    return false
                }
            }
            return withUnsafeBytes(of: lhsAddress) { lhsBytes in
                withUnsafeBytes(of: rhsAddress) { rhsBytes in lhsBytes.elementsEqual(rhsBytes) }
            }
        }
        return lhsParts.count == 1 && rhsParts.count == 1 && lhsBase.caseInsensitiveCompare(rhsBase) == .orderedSame
    }

    /// 把「地址」输入拆成主机与可选端口：`http://100.64.1.2:4318/`、`mini.tailnet.ts.net`、`[fd7a::1]:4318` 都能识别。
    static func parseRemoteAddress(_ raw: String) -> (host: String, port: Int?) {
        func normalizeIPv6Zone(_ host: String) -> String {
            let parts = host.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, parts[1].hasPrefix("25") else { return host }
            var address = in6_addr()
            let base = String(parts[0])
            guard base.withCString({ inet_pton(AF_INET6, $0, &address) }) == 1,
                  let zone = String(parts[1].dropFirst(2)).removingPercentEncoding,
                  !zone.isEmpty else {
                return host
            }
            return "\(base)%\(zone)"
        }
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let schemeRange = text.range(of: "://") {
            text = String(text[schemeRange.upperBound...])
        }
        if let slash = text.firstIndex(of: "/") {
            text = String(text[..<slash])
        }
        if text.hasPrefix("[") {
            let host = normalizeIPv6Zone(String(text.dropFirst().prefix { $0 != "]" }))
            let rest = text.drop { $0 != "]" }.dropFirst()
            let port = rest.hasPrefix(":") ? Int(rest.dropFirst()) : nil
            return (host, port)
        }
        if text.filter({ $0 == ":" }).count == 1, let colon = text.firstIndex(of: ":") {
            return (String(text[..<colon]), Int(text[text.index(after: colon)...]))
        }
        return (normalizeIPv6Zone(text), nil)
    }

    @Published var shareQuotaEnabled: Bool = UserDefaults.standard.bool(forKey: DefaultsKey.shareQuotaEnabled)
    @Published var shareQuotaPort: Int = UserDefaults.standard.integer(forKey: DefaultsKey.shareQuotaPort) == 0 ? 4318 : UserDefaults.standard.integer(forKey: DefaultsKey.shareQuotaPort)

    @Published var proxyAutoRestoreOnLaunch: Bool = UserDefaults.standard.bool(forKey: DefaultsKey.proxyAutoRestoreOnLaunch)

    static let personalLeanDefaultHiddenSections: Set<String> = [
        AppSection.sessions.rawValue,
        AppSection.callAnalytics.rawValue,
        AppSection.proxyManagement.rawValue,
        AppSection.opencodeManagement.rawValue,
    ]
    private static let personalLeanSidebarMigrationKey = "hiddenSidebarSectionsMigration.personalLean.v1"

    static let personalLeanV2DefaultHiddenSections: Set<String> = [
        AppSection.sessions.rawValue,
        AppSection.subscriptionGateway.rawValue,
        AppSection.apiProviders.rawValue,
        AppSection.callAnalytics.rawValue,
        AppSection.proxyManagement.rawValue,
        AppSection.codexProxyManagement.rawValue,
        AppSection.opencodeManagement.rawValue,
        AppSection.costTracking.rawValue,
        AppSection.inbox.rawValue,
    ]
    private static let personalLeanV2SidebarMigrationKey = "hiddenSidebarSectionsMigration.personalLean.v2"

    /// 侧边栏中被用户隐藏的导航分区（存 `AppSection.rawValue`）。常驻分区即使被写入也不会真正隐藏。
    @Published var hiddenSidebarSections: Set<String> = {
        let defaults = UserDefaults.standard
        var stored = Set(defaults.stringArray(forKey: DefaultsKey.hiddenSidebarSections) ?? [])
        var changed = false
        // 迁移：旧版「服务商」(providers) 已拆成「订阅账号」+「API 提供商」两个入口。
        // 曾隐藏旧入口的用户，两个新入口都继承隐藏；同时清除不再有效的孤儿键并落盘。
        if stored.remove(AppSection.legacyProvidersRawValue) != nil {
            stored.insert(AppSection.providerAccounts.rawValue)
            stored.insert(AppSection.apiProviders.rawValue)
            changed = true
        }
        // One-shot migration for personal lean mode v1: hide Sessions, Call Analytics, Claude, and OpenCode once.
        if !defaults.bool(forKey: AppSettings.personalLeanSidebarMigrationKey) {
            stored.formUnion(AppSettings.personalLeanDefaultHiddenSections)
            defaults.set(true, forKey: AppSettings.personalLeanSidebarMigrationKey)
            changed = true
        }
        // One-shot migration for personal lean mode v2: keep Dashboard, Subscriptions, Local Codex/Antigravity, Settings.
        if !defaults.bool(forKey: AppSettings.personalLeanV2SidebarMigrationKey) {
            stored.formUnion(AppSettings.personalLeanV2DefaultHiddenSections)
            defaults.set(true, forKey: AppSettings.personalLeanV2SidebarMigrationKey)
            changed = true
        }
        if changed {
            defaults.set(Array(stored), forKey: DefaultsKey.hiddenSidebarSections)
        }
        return stored
    }()

    /// 侧边栏「本地」分组是否展开；默认展开。
    @Published var sidebarLocalGroupExpanded: Bool =
        UserDefaults.standard.object(forKey: DefaultsKey.sidebarLocalGroupExpanded) as? Bool ?? true

    /// 侧边栏「代理」分组是否展开；默认展开，保持与折叠前的可见性一致。
    @Published var sidebarProxiesGroupExpanded: Bool =
        UserDefaults.standard.object(forKey: DefaultsKey.sidebarProxiesGroupExpanded) as? Bool ?? true

    /// 会话中心「继续对话」使用的终端；空串表示按已安装情况自动选择。
    @Published var sessionResumeTerminal: String =
        UserDefaults.standard.string(forKey: DefaultsKey.sessionResumeTerminal) ?? ""

    @Published var menuBarRecentSessionsExpanded: Bool =
        UserDefaults.standard.object(forKey: DefaultsKey.menuBarRecentSessionsExpanded) as? Bool ?? true

    @Published var menuBarCostExpanded: Bool =
        UserDefaults.standard.object(forKey: DefaultsKey.menuBarCostExpanded) as? Bool ?? true

    @Published var menuBarUsageExpanded: Bool =
        UserDefaults.standard.object(forKey: DefaultsKey.menuBarUsageExpanded) as? Bool ?? true

    /// 后台自动同步模型与公开价格（见 ModelAutoSyncCoordinator）。只追加上游新上架的模型、
    /// 只填空白价格或刷新来源为 models.dev 的价格；手动价格与已删除的模型不受影响。
    @Published var modelAutoSyncEnabled: Bool =
        UserDefaults.standard.object(forKey: DefaultsKey.modelAutoSyncEnabled) as? Bool ?? true

    /// 侧边栏合作服务商推荐位（见 SidebarSponsorSpot）。
    @Published var showSponsorSpot: Bool =
        UserDefaults.standard.object(forKey: DefaultsKey.showSponsorSpot) as? Bool ?? false

    /// 会话中心全文搜索；关闭时删除索引（见 SessionCenterStore）。
    @Published var sessionFullTextSearch: Bool =
        UserDefaults.standard.bool(forKey: DefaultsKey.sessionFullTextSearch)

    private var cancellables = Set<AnyCancellable>()

    func pruneMenuBarPinnedIds(validQuotaIds: Set<String>, validCostIds: Set<String>) {
        let cleanedQuota = menuBarPinnedQuotaAccountIds.intersection(validQuotaIds)
        let cleanedCost = menuBarPinnedCostSourceIds.intersection(validCostIds)
        if cleanedQuota != menuBarPinnedQuotaAccountIds {
            menuBarPinnedQuotaAccountIds = cleanedQuota
        }
        if cleanedCost != menuBarPinnedCostSourceIds {
            menuBarPinnedCostSourceIds = cleanedCost
        }
    }

    private init() {
        autoRefreshInterval = Self.normalizedAutoRefreshInterval(autoRefreshInterval)
        claudeCodeRefreshInterval = Self.normalizedClaudeCodeRefreshInterval(claudeCodeRefreshInterval)

        menuBarDisplayMode = .iconAndMetric
        menuBarMetricType = .both

        setupAutoPersist()
        applyAppearance(for: themeMode)
    }

    /// 使用 AppKit 的应用级 appearance 作为唯一主题入口。
    /// `nil` 会原生继承 macOS，并持续跟随系统变化；不会出现 SwiftUI 从显式值切回 nil 时残留旧主题的问题。
    private func applyAppearance(for mode: String) {
        switch mode {
        case "light":
            NSApplication.shared.appearance = NSAppearance(named: .aqua)
        case "dark":
            NSApplication.shared.appearance = NSAppearance(named: .darkAqua)
        default:
            NSApplication.shared.appearance = nil
        }
    }

    private func setupAutoPersist() {
        let defaults = UserDefaults.standard

        $themeMode
            .dropFirst()
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] mode in
                defaults.set(mode, forKey: DefaultsKey.themeMode)
                self?.applyAppearance(for: mode)
            }
            .store(in: &cancellables)
        $language.dropFirst().sink { defaults.set($0, forKey: DefaultsKey.appLanguage) }.store(in: &cancellables)
        $quotaIndicatorStyle.dropFirst().sink { defaults.set($0.rawValue, forKey: DefaultsKey.quotaIndicatorStyle) }.store(in: &cancellables)
        $quotaIndicatorMetric.dropFirst().sink { defaults.set($0.rawValue, forKey: DefaultsKey.quotaIndicatorMetric) }.store(in: &cancellables)
        $claudeDailyThreshold.dropFirst().sink { defaults.set($0, forKey: DefaultsKey.claudeCodeDailyThreshold) }.store(in: &cancellables)
        $cnyExchangeRate.dropFirst().sink { defaults.set($0, forKey: DefaultsKey.cnyExchangeRate) }.store(in: &cancellables)
        $menuBarDisplayMode.dropFirst().sink { defaults.set($0.rawValue, forKey: DefaultsKey.menuBarDisplayMode) }.store(in: &cancellables)
        $menuBarQuotaFormat.dropFirst().sink { defaults.set($0.rawValue, forKey: DefaultsKey.menuBarQuotaFormat) }.store(in: &cancellables)
        $menuBarMetricType.dropFirst().sink { defaults.set($0.rawValue, forKey: DefaultsKey.menuBarMetricType) }.store(in: &cancellables)
        $menuBarAutoFollowActiveProviders.dropFirst().sink { defaults.set(Array($0), forKey: DefaultsKey.menuBarAutoFollowActiveProviders) }.store(in: &cancellables)
        $menuBarPinnedQuotaAccountIds.dropFirst().sink { defaults.set(Array($0), forKey: DefaultsKey.menuBarPinnedQuotaAccountIds) }.store(in: &cancellables)
        $menuBarPinnedCostSourceIds.dropFirst().sink { defaults.set(Array($0), forKey: DefaultsKey.menuBarPinnedCostSourceIds) }.store(in: &cancellables)
        $menuBarCostSourceConfigs.dropFirst().sink { configs in
            guard let data = try? JSONEncoder().encode(configs) else { return }
            defaults.set(data, forKey: DefaultsKey.menuBarCostSourceConfigs)
        }.store(in: &cancellables)
        $backendMode.dropFirst().sink { defaults.set($0, forKey: DefaultsKey.backendMode) }.store(in: &cancellables)
        $autoRefreshInterval.dropFirst().sink { [weak self] val in
            let normalized = Self.normalizedAutoRefreshInterval(val)
            if normalized != val { self?.autoRefreshInterval = normalized }
            defaults.set(normalized, forKey: DefaultsKey.autoRefreshInterval)
        }.store(in: &cancellables)
        $claudeCodeRefreshInterval.dropFirst().sink { [weak self] val in
            let normalized = Self.normalizedClaudeCodeRefreshInterval(val)
            if normalized != val { self?.claudeCodeRefreshInterval = normalized }
            defaults.set(normalized, forKey: DefaultsKey.claudeCodeRefreshInterval)
        }.store(in: &cancellables)
        $remoteHost.dropFirst().sink { [weak self] host in
            defaults.set(host, forKey: DefaultsKey.remoteHost)
            guard let self else { return }
            self.onRemoteSettingsChanged?(Self.remoteBaseURL(host: host, port: self.remotePort))
        }.store(in: &cancellables)
        $remotePort.dropFirst().sink { [weak self] port in
            defaults.set(port, forKey: DefaultsKey.remotePort)
            guard let self else { return }
            self.onRemoteSettingsChanged?(Self.remoteBaseURL(host: self.remoteHost, port: port))
        }.store(in: &cancellables)
        $shareQuotaEnabled.dropFirst().sink { defaults.set($0, forKey: DefaultsKey.shareQuotaEnabled) }.store(in: &cancellables)
        $shareQuotaPort.dropFirst().sink { defaults.set($0, forKey: DefaultsKey.shareQuotaPort) }.store(in: &cancellables)
        $proxyAutoRestoreOnLaunch.dropFirst().sink { defaults.set($0, forKey: DefaultsKey.proxyAutoRestoreOnLaunch) }.store(in: &cancellables)
        $hiddenSidebarSections.dropFirst().sink { defaults.set(Array($0), forKey: DefaultsKey.hiddenSidebarSections) }.store(in: &cancellables)
        $sidebarLocalGroupExpanded.dropFirst().sink { defaults.set($0, forKey: DefaultsKey.sidebarLocalGroupExpanded) }.store(in: &cancellables)
        $sidebarProxiesGroupExpanded.dropFirst().sink { defaults.set($0, forKey: DefaultsKey.sidebarProxiesGroupExpanded) }.store(in: &cancellables)
        $sessionResumeTerminal.dropFirst().sink { defaults.set($0, forKey: DefaultsKey.sessionResumeTerminal) }.store(in: &cancellables)
        $menuBarRecentSessionsExpanded.dropFirst().sink { defaults.set($0, forKey: DefaultsKey.menuBarRecentSessionsExpanded) }.store(in: &cancellables)
        $menuBarCostExpanded.dropFirst().sink { defaults.set($0, forKey: DefaultsKey.menuBarCostExpanded) }.store(in: &cancellables)
        $menuBarUsageExpanded.dropFirst().sink { defaults.set($0, forKey: DefaultsKey.menuBarUsageExpanded) }.store(in: &cancellables)
        $modelAutoSyncEnabled.dropFirst().sink { defaults.set($0, forKey: DefaultsKey.modelAutoSyncEnabled) }.store(in: &cancellables)
        $showSponsorSpot.dropFirst().sink { defaults.set($0, forKey: DefaultsKey.showSponsorSpot) }.store(in: &cancellables)
        $sessionFullTextSearch.dropFirst().sink { defaults.set($0, forKey: DefaultsKey.sessionFullTextSearch) }.store(in: &cancellables)
    }

    static func normalizedAutoRefreshInterval(_ value: Int) -> Int {
        guard value > 0 else { return 0 }
        guard !supportedAutoRefreshIntervals.contains(value) else { return value }

        return supportedAutoRefreshIntervals
            .filter { $0 > 0 }
            .min(by: { abs($0 - value) < abs($1 - value) })
            ?? defaultAutoRefreshInterval
    }

    static func normalizedClaudeCodeRefreshInterval(_ value: Int) -> Int {
        guard value > 0 else { return 0 }
        guard !supportedClaudeCodeRefreshIntervals.contains(value) else { return value }

        return supportedClaudeCodeRefreshIntervals
            .filter { $0 > 0 }
            .min(by: { abs($0 - value) < abs($1 - value) })
            ?? defaultClaudeCodeRefreshInterval
    }

    /// Kept for backward compatibility; auto-persist via Combine now handles all @Published properties.
    func saveSettings() {
        autoRefreshInterval = Self.normalizedAutoRefreshInterval(autoRefreshInterval)
        claudeCodeRefreshInterval = Self.normalizedClaudeCodeRefreshInterval(claudeCodeRefreshInterval)
    }

    /// Called when remote backend URL changes. Wired in AppState init.
    var onRemoteSettingsChanged: ((String) -> Void)?

    func t(_ en: String, _ zh: String, _ vi: String? = nil) -> String {
        switch language {
        case "zh": return zh
        case "vi": return vi ?? LocalizationBundleCache.lookup(en, fallback: en, lproj: "vi")
        default: return en
        }
    }

    static func localized(_ en: String, _ zh: String, _ vi: String? = nil) -> String {
        AppSettings.shared.t(en, zh, vi)
    }
}

private enum LocalizationBundleCache {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [String: Bundle?] = [:]

    static func bundle(for lproj: String) -> Bundle? {
        lock.lock()
        if let existing = cache[lproj] {
            lock.unlock()
            return existing
        }
        lock.unlock()

        let resolved: Bundle? = Bundle.main.path(forResource: lproj, ofType: "lproj").flatMap(Bundle.init(path:))
        lock.lock()
        cache[lproj] = resolved
        lock.unlock()
        return resolved
    }

    static func lookup(_ key: String, fallback: String, lproj: String) -> String {
        guard let bundle = bundle(for: lproj) else { return fallback }
        let value = bundle.localizedString(forKey: key, value: nil, table: "Localizable")
        return value != key ? value : fallback
    }
}

/// Localization bridge used while the app migrates from inline bilingual strings to
/// stable `.strings` keys. Prefer passing `key:` for new static UI copy so generated
/// `Localizable.strings` entries are no longer tied to call-site file paths.
/// Strategy note: `docs/LOCALIZATION_STRATEGY.md`.
func L(_ en: String, _ zh: String, _ vi: String? = nil, key: String? = nil, file: StaticString = #fileID) -> String {
    let lang = AppSettings.shared.language
    let fallback: String
    let lproj: String
    switch lang {
    case "zh":
        fallback = zh
        lproj = "zh_CN"
    case "vi":
        fallback = vi ?? en
        lproj = "vi"
    default:
        fallback = en
        lproj = "en"
    }

    guard let bundle = LocalizationBundleCache.bundle(for: lproj) else {
        return fallback
    }

    let contextualKey = key ?? "\(String(describing: file))::\(en)"
    let contextualValue = bundle.localizedString(forKey: contextualKey, value: nil, table: "Localizable")
    if contextualValue != contextualKey {
        return contextualValue
    }

    let plainValue = bundle.localizedString(forKey: en, value: nil, table: "Localizable")
    if plainValue != en {
        return plainValue
    }

    return fallback
}

extension ProviderCatalogItem {
    func title(for language: String) -> String {
        localizedCatalogText(en: titleEn, zh: titleZh, language: language)
    }

    func summary(for language: String) -> String {
        localizedCatalogText(en: summaryEn, zh: summaryZh, language: language)
    }

    func restriction(for language: String) -> String? {
        guard let restrictionEn else { return nil }
        return localizedCatalogText(en: restrictionEn, zh: restrictionZh ?? restrictionEn, language: language)
    }

    private func localizedCatalogText(en: String, zh: String, language: String) -> String {
        switch language {
        case "zh":
            return zh
        case "vi":
            return LocalizationBundleCache.bundle(for: "vi")?
                .localizedString(forKey: en, value: en, table: "Localizable") ?? en
        default:
            return en
        }
    }
}
