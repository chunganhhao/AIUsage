import SwiftUI
import QuotaBackend

// MARK: - Menu Bar Pin & Cost-Source Helpers
// 菜单栏「配额账号 / 费用来源」固定选择器与每来源的周期/指标配置，以及固定计数校验。
// 从 SettingsView+Cards.swift 拆出以控制单文件规模；供 menuBarSection 调用。

extension SettingsView {

    func pruneStaleMenuBarPins() {
        let allEntries = appState.providerAccountGroups.flatMap { group in
            group.accounts.map { (providerId: group.providerId, entry: $0) }
        }
        let quotaIds = Set(allEntries.compactMap { pair in
            AgentVisibility.isQuotaAccount(providerId: pair.providerId, category: pair.entry.liveProvider?.category)
                ? pair.entry.id : nil
        })
        let costIds = Set(allEntries.compactMap { pair in
            AgentVisibility.isCostAccount(providerId: pair.providerId, category: pair.entry.liveProvider?.category)
                ? pair.entry.id : nil
        })
        settings.pruneMenuBarPinnedIds(validQuotaIds: quotaIds, validCostIds: costIds)
    }

    var menuBarAutoFollowPicker: some View {
        settingsBlock(
            title: L("Auto-follow active account", "自动跟随当前使用账号", "Tự động ghim tài khoản đang dùng"),
            subtitle: L(
                "Automatically pin whichever account is currently active in the app so the menu bar stays in sync.",
                "自动固定应用内当前正在使用的账号，切换账号后菜单栏同步更新。",
                "Tự động ghim tài khoản đang hoạt động trong ứng dụng lên thanh menu."
            )
        ) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach([
                    (id: "antigravity", title: "Antigravity", detail: L("Tracks active Antigravity IDE session", "跟随当前 Antigravity IDE 登录账号", "Theo dõi phiên Antigravity IDE đang dùng")),
                    (id: "codex", title: "Codex", detail: L("Tracks active Codex CLI / Desktop session", "跟随当前 Codex CLI / 桌面端账号", "Theo dõi tài khoản Codex đang dùng"))
                ], id: \.id) { provider in
                    let isOn = settings.menuBarAutoFollowActiveProviders.contains(provider.id)
                    Button {
                        var next = settings.menuBarAutoFollowActiveProviders
                        if isOn { next.remove(provider.id) } else { next.insert(provider.id) }
                        settings.menuBarAutoFollowActiveProviders = next
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(isOn ? AppStatusColor.active(colorScheme) : Color.secondary)
                                .font(.system(size: 14))
                            ProviderIconView(provider.id, size: 14)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(provider.title)
                                    .font(.caption.weight(.medium))
                                Text(provider.detail)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    var menuBarQuotaFormatPicker: some View {
        settingsBlock(
            title: L("Menu bar quota style", "菜单栏额度格式", "Kiểu hiển thị thanh menu"),
            subtitle: L(
                "Show both 5h and Weekly windows side by side (e.g. G 46%·32% / C 100%·59%) or only the lowest remaining %.",
                "同时显示 5 小时与每周额度（如 G 46%·32% / C 100%·59%），或仅显示最低剩余百分比。",
                "Hiển thị cả 5h & Tuần (vd G 46%·32% / C 100%·59%) hoặc chỉ phần trăm thấp nhất."
            )
        ) {
            CapsuleSegmentedPicker(
                options: [
                    CapsuleSegmentOption(MenuBarQuotaFormat.windowSplit, title: L("5h · Weekly", "5小时 · 周限", "5h · Tuần")),
                    CapsuleSegmentOption(MenuBarQuotaFormat.lowestPercent, title: L("Lowest %", "最低 %", "Thấp nhất %"))
                ],
                selection: $settings.menuBarQuotaFormat
            )
        }
    }

    var menuBarQuotaAccountsPicker: some View {
        settingsBlock(
            title: L("Quota accounts", "配额账号"),
            subtitle: L(
                "Select extra quota accounts to pin in the menu bar. Leaving this empty keeps auto-followed active accounts visible (or shows icon only when auto-follow is off). Right-click accounts in the popover to pin.",
                "选择额外固定在菜单栏的配额账号。留空时仍会显示已启用的自动跟随账号（仅当自动跟随也关闭时才只显示图标）。也可在弹窗中右键账号固定。",
                "Chọn thêm tài khoản hạn mức để ghim trên thanh menu. Để trống vẫn hiển thị tài khoản đang tự động ghim (chỉ hiện biểu tượng khi tắt tự động ghim). Cũng có thể chuột phải trong popover để ghim."
            )
        ) {
            let hidden = settings.hiddenSidebarSections
            let groups = appState.providerAccountGroups.filter {
                !AgentVisibility.isProviderHidden($0.providerId, hidden: hidden)
            }
            let quotaEntries = groups.flatMap { group in
                group.accounts
                    .filter {
                        AgentVisibility.isQuotaAccount(
                            providerId: group.providerId,
                            category: $0.liveProvider?.category
                        )
                    }
                    .map { (group: group, entry: $0) }
            }

            if quotaEntries.isEmpty {
                Text(L("No quota accounts available", "暂无配额账号"))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            } else {
                pinnedAccountList(
                    entries: quotaEntries,
                    selectedIds: $settings.menuBarPinnedQuotaAccountIds
                )
            }
        }
    }

    var menuBarCostSourcesPicker: some View {
        settingsBlock(
            title: L("Cost sources", "费用来源"),
            subtitle: L("Select cost sources to show in the menu bar.", "选择显示在菜单栏的费用来源。")
        ) {
            let hidden = settings.hiddenSidebarSections
            let groups = appState.providerAccountGroups.filter {
                !AgentVisibility.isProviderHidden($0.providerId, hidden: hidden)
            }
            let costEntries = groups.flatMap { group in
                group.accounts
                    .filter {
                        AgentVisibility.isCostAccount(
                            providerId: group.providerId,
                            category: $0.liveProvider?.category
                        )
                    }
                    .map { (group: group, entry: $0) }
            }

            VStack(alignment: .leading, spacing: 4) {
                ForEach(costEntries, id: \.entry.id) { pair in
                    let isSelected = settings.menuBarPinnedCostSourceIds.contains(pair.entry.id)
                    HStack(spacing: 8) {
                        Button {
                            var ids = settings.menuBarPinnedCostSourceIds
                            if isSelected { ids.remove(pair.entry.id) } else { ids.insert(pair.entry.id) }
                            settings.menuBarPinnedCostSourceIds = ids
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(isSelected ? Color.orange : Color.secondary)
                                    .font(.system(size: 14))
                                ProviderIconView(pair.group.providerId, size: 14)
                                Text(pair.entry.accountEmail ?? pair.entry.accountDisplayName ?? pair.entry.providerTitle)
                                    .font(.caption).lineLimit(1)
                                Spacer()
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        if isSelected {
                            costSourceConfigMenu(for: pair.entry.id)
                        }
                    }
                }

                let proxySelected = settings.menuBarPinnedCostSourceIds.contains("proxy-stats")
                HStack(spacing: 8) {
                    Button {
                        var ids = settings.menuBarPinnedCostSourceIds
                        if proxySelected { ids.remove("proxy-stats") } else { ids.insert("proxy-stats") }
                        settings.menuBarPinnedCostSourceIds = ids
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: proxySelected ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(proxySelected ? Color.blue : Color.secondary)
                                .font(.system(size: 14))
                            Image(systemName: "point.3.connected.trianglepath.dotted")
                                .font(.system(size: 12))
                                .frame(width: 14, height: 14)
                            Text(L("Proxy Stats", "代理统计"))
                                .font(.caption).lineLimit(1)
                            Spacer()
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if proxySelected {
                        costSourceConfigMenu(for: "proxy-stats")
                    }
                }

                if costEntries.isEmpty && !proxySelected {
                    Text(L("No cost sources available", "暂无费用来源"))
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.vertical, 4)
        }
    }

    @ViewBuilder
    private func costSourceConfigMenu(for sourceId: String) -> some View {
        let config = settings.costSourceConfig(for: sourceId)
        HStack(spacing: 6) {
            Menu {
                ForEach(MenuBarCostPeriod.allCases, id: \.self) { period in
                    Button {
                        var next = config
                        next.period = period
                        settings.setCostSourceConfig(next, for: sourceId)
                    } label: {
                        Label {
                            Text(periodDisplayLabel(period))
                        } icon: {
                            Image(systemName: period == config.period ? "checkmark" : "")
                        }
                    }
                }
            } label: {
                Text(periodDisplayLabel(config.period))
                    .font(.caption)
                    .frame(minWidth: 44)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()

            Menu {
                ForEach(MenuBarCostMetric.allCases, id: \.self) { metric in
                    Button {
                        var next = config
                        next.metric = metric
                        settings.setCostSourceConfig(next, for: sourceId)
                    } label: {
                        Label {
                            Text(metricDisplayLabel(metric))
                        } icon: {
                            Image(systemName: metric == config.metric ? "checkmark" : "")
                        }
                    }
                }
            } label: {
                Text(metricDisplayLabel(config.metric))
                    .font(.caption)
                    .frame(minWidth: 44)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
    }

    private func periodDisplayLabel(_ period: MenuBarCostPeriod) -> String {
        switch period {
        case .today:   return L("Today", "今日")
        case .week:    return L("Week", "本周")
        case .month:   return L("Month", "本月")
        case .overall: return L("All", "全部")
        }
    }

    private func metricDisplayLabel(_ metric: MenuBarCostMetric) -> String {
        switch metric {
        case .cost:   return L("Cost", "费用")
        case .tokens: return L("Tokens", "Tokens")
        }
    }

    var totalPinnedCount: Int {
        Set(
            StatusBarItemView.displayedItemIDs(
                groups: appState.providerAccountGroups,
                hiddenSections: settings.hiddenSidebarSections,
                metricType: settings.menuBarMetricType,
                quotaFormat: settings.menuBarQuotaFormat,
                autoFollowProviders: settings.menuBarAutoFollowActiveProviders,
                pinnedQuotaIds: settings.menuBarPinnedQuotaAccountIds,
                pinnedCostIds: settings.menuBarPinnedCostSourceIds,
                costSourceConfig: { settings.costSourceConfig(for: $0) },
                isActive: { appState.isActiveAccount($0) }
            )
        ).count
    }

    private func pinnedAccountList(
        entries: [(group: ProviderAccountGroup, entry: ProviderAccountEntry)],
        selectedIds: Binding<Set<String>>
    ) -> some View {
        let grouped = Dictionary(grouping: entries, by: { $0.group.providerId })
        let orderedProviderIds: [String] = {
            var seen = Set<String>()
            return entries.compactMap { pair in
                seen.insert(pair.group.providerId).inserted ? pair.group.providerId : nil
            }
        }()

        return VStack(alignment: .leading, spacing: 8) {
            ForEach(orderedProviderIds, id: \.self) { providerId in
                let items = grouped[providerId] ?? []
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 4) {
                        ProviderIconView(providerId, size: 12)
                        Text(items.first?.group.title ?? providerId)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.bottom, 1)

                    let columns = [GridItem(.adaptive(minimum: 180), spacing: 6)]
                    LazyVGrid(columns: columns, alignment: .leading, spacing: 3) {
                        ForEach(items, id: \.entry.id) { pair in
                            let isSelected = selectedIds.wrappedValue.contains(pair.entry.id)
                            Button {
                                var ids = selectedIds.wrappedValue
                                if isSelected { ids.remove(pair.entry.id) } else { ids.insert(pair.entry.id) }
                                selectedIds.wrappedValue = ids
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(isSelected ? Color.blue : Color.secondary)
                                        .font(.system(size: 13))
                                    VStack(alignment: .leading, spacing: 0) {
                                        Text(pair.entry.accountEmail ?? pair.entry.accountDisplayName ?? pair.entry.providerTitle)
                                            .font(.caption).lineLimit(1)
                                        if let ws = pair.entry.workspaceLabel, ws != "Personal" {
                                            Text(ws)
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                    }
                                    Spacer()
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }
}
