import SwiftUI
import QuotaBackend

// MARK: - Menu Bar Quota Formatting

struct MenuBarQuotaSegment: Equatable, Sendable {
    let prefix: String?
    let values: [Int]
}

enum MenuBarQuotaFormatter {
    static func segments(
        providerId: String,
        windows: [QuotaWindow],
        fallbackRemainingPercent: Double?,
        format: MenuBarQuotaFormat
    ) -> [MenuBarQuotaSegment] {
        let clampedFallback = fallbackRemainingPercent.map { Int(min(100, max(0, $0)).rounded()) }
        guard format == .windowSplit else {
            guard let pct = clampedFallback ?? windows.compactMap(\.remainingPercent).min()
                .map({ Int(min(100, max(0, $0)).rounded()) }) else { return [] }
            return [MenuBarQuotaSegment(prefix: nil, values: [pct])]
        }

        let normalizedProvider = providerId.lowercased()
        if normalizedProvider == "antigravity" {
            var gemini5h: Int?
            var geminiWeekly: Int?
            var claude5h: Int?
            var claudeWeekly: Int?

            for window in windows {
                guard let remaining = window.remainingPercent else { continue }
                let pct = Int(min(100, max(0, remaining)).rounded())
                let lower = window.label.lowercased()
                if isAuxiliaryAntigravityLabel(lower) { continue }
                let is5h = isFiveHourLabel(lower)
                let isWeekly = isWeeklyLabel(lower)

                if lower.contains("gemini") {
                    if is5h { gemini5h = gemini5h ?? pct }
                    else if isWeekly { geminiWeekly = geminiWeekly ?? pct }
                    else if gemini5h == nil { gemini5h = pct }
                    else if geminiWeekly == nil { geminiWeekly = pct }
                } else if lower.contains("claude") || lower.contains("gpt") {
                    if is5h { claude5h = claude5h ?? pct }
                    else if isWeekly { claudeWeekly = claudeWeekly ?? pct }
                    else if claude5h == nil { claude5h = pct }
                    else if claudeWeekly == nil { claudeWeekly = pct }
                }
            }

            var result: [MenuBarQuotaSegment] = []
            let gValues = [gemini5h, geminiWeekly].compactMap { $0 }
            if !gValues.isEmpty {
                result.append(MenuBarQuotaSegment(prefix: "G", values: gValues))
            }
            let cValues = [claude5h, claudeWeekly].compactMap { $0 }
            if !cValues.isEmpty {
                result.append(MenuBarQuotaSegment(prefix: "C", values: cValues))
            }
            if !result.isEmpty {
                return result
            }
        } else if normalizedProvider == "codex" {
            var fiveHour: Int?
            var weekly: Int?
            for window in windows {
                guard let remaining = window.remainingPercent else { continue }
                let pct = Int(min(100, max(0, remaining)).rounded())
                switch window.label.lowercased() {
                case "5h window", "cửa sổ 5 giờ", "5 小时":
                    fiveHour = fiveHour ?? pct
                case "weekly window", "cửa sổ 7 ngày", "7 天":
                    weekly = weekly ?? pct
                default:
                    break
                }
            }
            let codexValues = [fiveHour, weekly].compactMap { $0 }
            if !codexValues.isEmpty {
                return [MenuBarQuotaSegment(prefix: nil, values: codexValues)]
            }
            return clampedFallback.map { [MenuBarQuotaSegment(prefix: nil, values: [$0])] } ?? []
        }

        let genericValues = windows.compactMap(\.remainingPercent).prefix(2).map {
            Int(min(100, max(0, $0)).rounded())
        }
        if !genericValues.isEmpty {
            return [MenuBarQuotaSegment(prefix: nil, values: Array(genericValues))]
        }
        if let clampedFallback {
            return [MenuBarQuotaSegment(prefix: nil, values: [clampedFallback])]
        }
        return []
    }

    static func plainText(segments: [MenuBarQuotaSegment]) -> String {
        segments.map { segment in
            let body = segment.values.map { "\($0)%" }.joined(separator: "·")
            if let prefix = segment.prefix {
                return "\(prefix) \(body)"
            }
            return body
        }
        .joined(separator: " / ")
    }

    private static func isAuxiliaryAntigravityLabel(_ lower: String) -> Bool {
        lower.contains("argon") || lower.contains("carbon")
    }

    private static func isFiveHourLabel(_ lower: String) -> Bool {
        lower.contains("5h")
            || lower.contains("5 giờ")
            || lower.contains("5小时")
            || lower.contains("5 小时")
            || lower.contains("5-hour")
            || lower.contains("5 hour")
    }

    private static func isWeeklyLabel(_ lower: String) -> Bool {
        lower.contains("week")
            || lower.contains("hàng tuần")
            || lower.contains("7 ngày")
            || lower.contains("7 day")
            || lower.contains("7天")
            || lower.contains("7 天")
            || lower.contains("周")
    }
}

// MARK: - Status Bar Item View
// Displays provider icons + quota/cost metrics in the macOS menu bar.
// Embedded via NSHostingView in AppDelegate.setupMenuBar().

struct StatusBarItemView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var activationManager: ProviderActivationManager
    @ObservedObject var refreshCoordinator: ProviderRefreshCoordinator
    @ObservedObject var settings: AppSettings
    @Environment(\.colorScheme) private var colorScheme

    static let recommendedMaxAccounts = 4

    private static let autoFollowProviderOrder = ["antigravity", "codex"]

    private var displayMode: MenuBarDisplayMode { settings.menuBarDisplayMode }
    private var metricType: MenuBarMetricType { settings.menuBarMetricType }
    private var quotaFormat: MenuBarQuotaFormat { settings.menuBarQuotaFormat }
    private var autoFollowProviders: Set<String> { settings.menuBarAutoFollowActiveProviders }
    private var pinnedQuotaIds: Set<String> { settings.menuBarPinnedQuotaAccountIds }
    private var pinnedCostIds: Set<String> { settings.menuBarPinnedCostSourceIds }

    private var items: [StatusBarMetricItem] {
        Self.displayedItems(
            groups: appState.providerAccountGroups,
            hiddenSections: settings.hiddenSidebarSections,
            metricType: metricType,
            quotaFormat: quotaFormat,
            autoFollowProviders: autoFollowProviders,
            pinnedQuotaIds: pinnedQuotaIds,
            pinnedCostIds: pinnedCostIds,
            costSourceConfig: { settings.costSourceConfig(for: $0) },
            isActive: { activationManager.isActiveAccount($0) }
        )
    }

    @MainActor
    static func displayedItemIDs(
        groups: [ProviderAccountGroup],
        hiddenSections: Set<String>,
        metricType: MenuBarMetricType,
        quotaFormat: MenuBarQuotaFormat,
        autoFollowProviders: Set<String>,
        pinnedQuotaIds: Set<String>,
        pinnedCostIds: Set<String>,
        costSourceConfig: (String) -> MenuBarCostSourceConfig,
        isActive: (ProviderAccountEntry) -> Bool,
        proxyOverallStats: ((Date?) -> (cost: Double, tokens: Int))? = nil
    ) -> [String] {
        displayedItems(
            groups: groups,
            hiddenSections: hiddenSections,
            metricType: metricType,
            quotaFormat: quotaFormat,
            autoFollowProviders: autoFollowProviders,
            pinnedQuotaIds: pinnedQuotaIds,
            pinnedCostIds: pinnedCostIds,
            costSourceConfig: costSourceConfig,
            isActive: isActive,
            proxyOverallStats: proxyOverallStats
        ).map(\.id)
    }

    @MainActor
    private static func displayedItems(
        groups: [ProviderAccountGroup],
        hiddenSections: Set<String>,
        metricType: MenuBarMetricType,
        quotaFormat: MenuBarQuotaFormat,
        autoFollowProviders: Set<String>,
        pinnedQuotaIds: Set<String>,
        pinnedCostIds: Set<String>,
        costSourceConfig: (String) -> MenuBarCostSourceConfig,
        isActive: (ProviderAccountEntry) -> Bool,
        proxyOverallStats: ((Date?) -> (cost: Double, tokens: Int))? = nil
    ) -> [StatusBarMetricItem] {
        var result: [StatusBarMetricItem] = []

        if metricType.showsQuota {
            result.append(contentsOf: quotaItemsList(
                groups: groups,
                hiddenSections: hiddenSections,
                quotaFormat: quotaFormat,
                autoFollowProviders: autoFollowProviders,
                pinnedQuotaIds: pinnedQuotaIds,
                isActive: isActive
            ))
        }
        if metricType.showsCost {
            result.append(contentsOf: costItemsList(
                groups: groups,
                hiddenSections: hiddenSections,
                pinnedCostIds: pinnedCostIds,
                costSourceConfig: costSourceConfig,
                proxyOverallStats: proxyOverallStats
            ))
        }

        return result
    }

    private static func quotaItemsList(
        groups: [ProviderAccountGroup],
        hiddenSections: Set<String>,
        quotaFormat: MenuBarQuotaFormat,
        autoFollowProviders: Set<String>,
        pinnedQuotaIds: Set<String>,
        isActive: (ProviderAccountEntry) -> Bool
    ) -> [StatusBarMetricItem] {
        var candidateEntries: [(providerId: String, entry: ProviderAccountEntry)] = []

        for group in groups {
            guard !AgentVisibility.isProviderHidden(group.providerId, hidden: hiddenSections) else { continue }
            for entry in group.accounts where entry.isConnected {
                guard AgentVisibility.isQuotaAccount(
                    providerId: group.providerId,
                    category: entry.liveProvider?.category
                ) else { continue }
                candidateEntries.append((group.providerId, entry))
            }
        }

        var selected: [StatusBarMetricItem] = []
        var seenIds = Set<String>()

        func makeQuotaItem(providerId: String, entry: ProviderAccountEntry) -> StatusBarMetricItem? {
            guard let live = entry.liveProvider else { return nil }
            let segments = MenuBarQuotaFormatter.segments(
                providerId: providerId,
                windows: live.windows,
                fallbackRemainingPercent: live.remainingPercent,
                format: quotaFormat
            )
            guard !segments.isEmpty else { return nil }
            let accountTitle = entry.accountEmail ?? entry.accountDisplayName ?? entry.providerTitle
            let formatted = MenuBarQuotaFormatter.plainText(segments: segments)
            let resetNote = live.windows.compactMap { $0.note.nilIfBlank }.first
            let tooltipParts = [entry.providerTitle, accountTitle, formatted, resetNote].compactMap { $0 }
            return StatusBarMetricItem(
                id: entry.id,
                providerId: providerId,
                kind: .quotaSegments(segments),
                icon: nil,
                helpText: tooltipParts.joined(separator: " · ")
            )
        }

        // 1. Auto-followed active accounts (deduplicated against manual pins below)
        for providerId in autoFollowProviderOrder where autoFollowProviders.contains(providerId) {
            for pair in candidateEntries where pair.providerId == providerId {
                guard isActive(pair.entry),
                      seenIds.insert(pair.entry.id).inserted,
                      let item = makeQuotaItem(providerId: pair.providerId, entry: pair.entry) else {
                    continue
                }
                selected.append(item)
            }
        }

        // 2. Manually pinned accounts (deduplicated)
        if !pinnedQuotaIds.isEmpty {
            for pair in candidateEntries where pinnedQuotaIds.contains(pair.entry.id) {
                guard seenIds.insert(pair.entry.id).inserted,
                      let item = makeQuotaItem(providerId: pair.providerId, entry: pair.entry) else {
                    continue
                }
                selected.append(item)
            }
        }

        return selected
    }

    @MainActor
    private static func costItemsList(
        groups: [ProviderAccountGroup],
        hiddenSections: Set<String>,
        pinnedCostIds: Set<String>,
        costSourceConfig: (String) -> MenuBarCostSourceConfig,
        proxyOverallStats: ((Date?) -> (cost: Double, tokens: Int))?
    ) -> [StatusBarMetricItem] {
        var all: [StatusBarMetricItem] = []

        for group in groups {
            guard !AgentVisibility.isProviderHidden(group.providerId, hidden: hiddenSections) else { continue }
            for entry in group.accounts where entry.isConnected {
                guard AgentVisibility.isCostAccount(
                    providerId: group.providerId,
                    category: entry.liveProvider?.category
                ) else { continue }
                guard pinnedCostIds.contains(entry.id) else { continue }
                guard let summary = entry.liveProvider?.costSummary else { continue }

                let config = costSourceConfig(entry.id)
                guard let kind = costKindFromSummary(summary: summary, config: config) else { continue }

                all.append(StatusBarMetricItem(
                    id: entry.id,
                    providerId: group.providerId,
                    kind: kind,
                    icon: nil,
                    helpText: entry.accountPrimaryLabel
                ))
            }
        }

        if pinnedCostIds.contains("proxy-stats"),
           !hiddenSections.contains(AppSection.costTracking.rawValue),
           SidebarNavigation.proxies.contains(where: { SidebarNavigation.isVisible($0.section, hidden: hiddenSections) }) {
            let config = costSourceConfig("proxy-stats")
            let stats: (cost: Double, tokens: Int)
            if let proxyOverallStats {
                stats = proxyOverallStats(config.period.sinceDate())
            } else {
                let raw = ProxyViewModel.shared.overallStats(nodeFilter: nil, modelFilter: nil, since: config.period.sinceDate())
                stats = (raw.cost, raw.tokens)
            }
            let hasValue = config.metric == .cost ? stats.cost > 0 : stats.tokens > 0
            if hasValue {
                let kind: StatusBarMetricItem.Kind = config.metric == .cost
                    ? .cost(stats.cost)
                    : .tokens(stats.tokens)
                all.append(StatusBarMetricItem(
                    id: "proxy-stats",
                    providerId: "proxy",
                    kind: kind,
                    icon: "point.3.connected.trianglepath.dotted",
                    helpText: L("Proxy Stats", "代理统计", "Thống kê Proxy")
                ))
            }
        }

        return all
    }

    private static func costKindFromSummary(summary: CostSummary, config: MenuBarCostSourceConfig) -> StatusBarMetricItem.Kind? {
        let period: CostPeriod?
        switch config.period {
        case .today:   period = summary.today
        case .week:    period = summary.week
        case .month:   period = summary.month
        case .overall: period = summary.overall
        }
        guard let period else { return nil }
        switch config.metric {
        case .cost:   return .cost(period.usd)
        case .tokens:
            guard let tokens = period.tokens else { return nil }
            return .tokens(tokens)
        }
    }

    var body: some View {
        if items.isEmpty {
            fallbackIcon
        } else {
            HStack(spacing: 4) {
                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    if index > 0 { statusBarDivider }
                    statusBarEntry(item)
                }
            }
            .fixedSize()
        }
    }

    // MARK: - Subviews

    private var fallbackIcon: some View {
        Image("MenuBarIcon")
            .renderingMode(.template)
            .resizable()
            .aspectRatio(contentMode: .fit)
            .frame(width: 18, height: 18)
    }

    private var statusBarDivider: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.22))
            .frame(width: 1, height: 13)
            .padding(.horizontal, 2)
    }

    @ViewBuilder
    private func statusBarEntry(_ item: StatusBarMetricItem) -> some View {
        HStack(spacing: 4) {
            if displayMode != .metricOnly {
                if let icon = item.icon {
                    Image(systemName: icon)
                        .font(.system(size: 13))
                } else {
                    StatusBarProviderIcon(providerId: item.providerId, size: 15)
                }
            }

            if displayMode != .iconOnly {
                switch item.kind {
                case .quotaSegments(let segments):
                    HStack(spacing: 3) {
                        ForEach(Array(segments.enumerated()), id: \.offset) { segIdx, segment in
                            if segIdx > 0 {
                                Text("/")
                                    .font(.system(size: 11, weight: .regular, design: .rounded))
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                            HStack(spacing: 2) {
                                if let prefix = segment.prefix {
                                    Text(prefix)
                                        .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: true, vertical: false)
                                }
                                HStack(spacing: 1) {
                                    ForEach(Array(segment.values.enumerated()), id: \.offset) { valIdx, pct in
                                        if valIdx > 0 {
                                            Text("·")
                                                .font(.system(size: 11.5, weight: .medium, design: .rounded))
                                                .foregroundStyle(.secondary)
                                                .fixedSize(horizontal: true, vertical: false)
                                        }
                                        Text("\(pct)%")
                                            .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                                            .monospacedDigit()
                                            .foregroundStyle(quotaColor(Double(pct)))
                                            .fixedSize(horizontal: true, vertical: false)
                                    }
                                }
                            }
                        }
                    }
                    .fixedSize(horizontal: true, vertical: false)
                case .cost(let cost):
                    Text(formatCostCompact(cost))
                        .font(.system(size: 12, weight: .medium, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: true, vertical: false)
                case .tokens(let tokens):
                    Text(formatCompactNumber(Double(tokens)))
                        .font(.system(size: 12, weight: .medium, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.purple)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
        }
        .help(item.helpText)
        .accessibilityLabel(item.helpText)
    }

    // MARK: - Helpers

    private func quotaColor(_ percent: Double) -> Color {
        AppStatusColor.quota(percent: percent, colorScheme: colorScheme)
    }

    private func formatCostCompact(_ usd: Double) -> String {
        // 跟随「显示货币」（USD/CNY），与菜单栏/仪表盘币种一致。
        formatCurrencyCompact(usd)
    }
}

// MARK: - Data

private struct StatusBarMetricItem: Identifiable {
    let id: String
    let providerId: String
    let kind: Kind
    let icon: String?
    let helpText: String

    enum Kind {
        case quotaSegments([MenuBarQuotaSegment])
        case cost(Double)
        case tokens(Int)
    }
}

// MARK: - Status Bar Provider Icon

struct StatusBarProviderIcon: View {
    let providerId: String
    let size: CGFloat

    private var assetName: String { ProviderIconView.assetName(for: providerId) }

    var body: some View {
        Group {
            if let img = NSImage(named: assetName) {
                Image(nsImage: img)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
            } else {
                Image(systemName: "app.fill")
                    .font(.system(size: size * 0.8))
            }
        }
        .frame(width: size, height: size)
    }
}
