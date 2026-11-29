import SwiftUI
import QuotaBackend

// MARK: - Local Read-Only Antigravity Telemetry & Cache Insights Card

struct AntigravityTelemetryInsightsCard: View {
    let reloadToken: UUID

    @Environment(\.colorScheme) private var colorScheme
    @State private var summary: AntigravityInsightsSummary?
    @State private var isLoading = false
    @State private var showBreakdownDetail = false
    @State private var windowDays: Int = 7
    @State private var manualRefreshCount = 0

    init(reloadToken: UUID = UUID()) {
        self.reloadToken = reloadToken
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerRow

            if let summary {
                if summary.scannedConversations == 0 && summary.totalRequests == 0 {
                    emptyState
                } else {
                    kpiGrid(summary)
                    if let ctx = summary.latestSession?.contextBreakdown {
                        contextSection(ctx, model: summary.latestSession?.model)
                    }
                    if !summary.recentCacheDrops.isEmpty {
                        cacheDropsSection(summary.recentCacheDrops)
                    }
                }
            } else if isLoading {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(L("Scanning local Antigravity telemetry…", "正在读取本地 Antigravity 遥测数据…", "Đang đọc telemetry cục bộ của Antigravity…"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 6)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(AppSurface.card(colorScheme))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(AppStroke.card(colorScheme), lineWidth: 1)
        )
        .task(id: "\(reloadToken.uuidString)|\(windowDays)|\(manualRefreshCount)") {
            await loadSummary()
        }
    }

    private var headerRow: some View {
        HStack(spacing: 10) {
            Image(systemName: "waveform.path.ecg")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(AntigravityManagementView.brand)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(L("Local Telemetry & Cache Insights", "本地遥测与缓存洞察", "Telemetry & Bộ nhớ đệm cục bộ"))
                        .font(.subheadline.weight(.semibold))
                    TokenSaverStatusBadge(
                        text: L("Read-Only · 0 CDP", "只读 · 0 CDP", "Chỉ đọc · 0 CDP"),
                        tone: .active,
                        id: "agy-telemetry-readonly-badge"
                    )
                    if let currentSummary = summary, currentSummary.isSampleTruncated {
                        TokenSaverStatusBadge(
                            text: L(
                                "Top \(currentSummary.scannedConversations)/\(currentSummary.totalMatchingConversations)",
                                "仅最近 \(currentSummary.scannedConversations)/\(currentSummary.totalMatchingConversations)",
                                "Mẫu \(currentSummary.scannedConversations)/\(currentSummary.totalMatchingConversations)"
                            ),
                            tone: .warning,
                            id: "agy-telemetry-truncated-badge"
                        )
                        .help(L(
                            "Showing the \(currentSummary.scannedConversations) most recent conversations out of \(currentSummary.totalMatchingConversations) in this window.",
                            "当前窗口共有 \(currentSummary.totalMatchingConversations) 个会话，仅抽样分析最近 \(currentSummary.scannedConversations) 个。",
                            "Chỉ phân tích \(currentSummary.scannedConversations) hội thoại mới nhất trên tổng số \(currentSummary.totalMatchingConversations) hội thoại trong khung thời gian này."
                        ))
                    }
                    if let latestSession = summary?.latestSession,
                       let latestAt = latestSession.latestRequestAt {
                        AntigravityCacheTTLBadge(
                            latestRequestAt: latestAt,
                            ttlSeconds: latestSession.cacheTTLSeconds
                        )
                    }
                }
                Text(L(
                    "Analyzes local SQLite conversation DBs & protobuf metadata (Compactions, Cache Drops, ~5m TTL, Base Context Tax).",
                    "只读分析本地会话库与 Protobuf 元数据（压缩请求、掉缓存浪费、~5m 缓存保鲜与固定上下文税）。",
                    "Chỉ đọc SQLite & Protobuf cục bộ (tính cả lượt /compact, rớt cache tốn USD, TTL ~5p và thuế context nền)."
                ))
                .font(.caption2)
                .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)

            Picker("", selection: $windowDays) {
                Text("24h").tag(1)
                Text("7D").tag(7)
                Text("30D").tag(30)
            }
            .pickerStyle(.segmented)
            .controlSize(.mini)
            .frame(width: 126)

            Button {
                manualRefreshCount &+= 1
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .disabled(isLoading)
            .help(L("Rescan local conversation telemetry", "重新扫描本地会话遥测", "Quét lại telemetry cục bộ"))
        }
    }

    private var emptyState: some View {
        Text(L(
            "No recent local Antigravity conversation telemetry found in this window.",
            "当前时间窗口内暂无本地 Antigravity 会话遥测记录。",
            "Không có dữ liệu hội thoại Antigravity cục bộ nào trong khoảng thời gian này."
        ))
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.vertical, 4)
    }

    private func kpiGrid(_ summary: AntigravityInsightsSummary) -> some View {
        let hitText = summary.overallCacheHitPercent.map { String(format: "%.1f%%", $0) } ?? "—"
        let hitTint: Color = {
            guard let pct = summary.overallCacheHitPercent else { return .secondary }
            return pct >= 70 ? .green : (pct >= 40 ? .orange : .red)
        }()

        let dropsValue: String
        let dropsSub: String
        let dropsTint: Color
        if summary.cacheDropCount == 0 {
            dropsValue = "0"
            dropsSub = L("No drops detected", "未检测到异常掉缓存", "Không rớt cache")
            dropsTint = .green
        } else {
            dropsValue = "\(summary.cacheDropCount)"
            dropsSub = summary.estimatedCacheWasteUsd > 0
                ? String(format: "+$%.2f est. waste", summary.estimatedCacheWasteUsd)
                : L("API-equiv. uncached", "未命中缓存重算", "Mất cache cục bộ")
            dropsTint = .orange
        }

        let cpValue = "\(summary.checkpointCount)"
        let cpSub = summary.checkpointTotalTokens > 0
            ? formatCompactNumber(Double(summary.checkpointTotalTokens)) + " tok"
            : L("No compactions", "无压缩请求", "Chưa có /compact")

        let ctx = summary.latestSession?.contextBreakdown
        let baseTaxValue = ctx.map { formatCompactNumber(Double($0.baseOverheadTokens)) } ?? "—"
        let baseTaxSub: String = {
            guard let ctx else {
                return L("No active context data", "暂无上下文明细", "Chưa có dữ liệu context")
            }
            let pctStr = String(format: "%.0f%%", ctx.baseOverheadPercentOfUsed)
            if let burn = ctx.burnPerTurnTokens, let turns = ctx.estimatedTurnsToWarn {
                return "+\(formatCompactNumber(Double(burn)))/t · ~\(turns)t -> 80%"
            }
            return ctx.isPostCompaction
                ? "\(pctStr) · " + L("Post-compact", "刚压缩", "Sau compact")
                : "\(pctStr) " + L("of used", "占已用", "đã dùng")
        }()

        return LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 10)], spacing: 10) {
            kpiTile(
                icon: "bolt.horizontal.circle.fill",
                title: L("Cache Hit", "缓存命中率", "Tỉ lệ Cache Hit"),
                value: hitText,
                subtitle: L("\(summary.totalRequests) reqs", "\(summary.totalRequests) 次请求", "\(summary.totalRequests) lượt"),
                tint: hitTint
            )
            kpiTile(
                icon: "exclamationmark.arrow.trianglehead.counterclockwise.rotate.90",
                title: L("Cache Drops", "异常掉缓存", "Rớt Cache"),
                value: dropsValue,
                subtitle: dropsSub,
                tint: dropsTint,
                help: L(
                    "Detects sudden cache misses within 3 minutes (excluding cold starts & compactions); USD is an API-equivalent uncached estimate.",
                    "检测 3 分钟内异常掉缓存（已排除冷启动与上下文压缩）；费用按公开 API 差价估算。",
                    "Phát hiện tụt cache đột ngột trong 3 phút (đã loại cold start & /compact); số USD là ước tính quy đổi theo giá API."
                )
            )
            kpiTile(
                icon: "arrow.triangle.2.circlepath",
                title: L("Compactions", "压缩请求", "Lượt /compact"),
                value: cpValue,
                subtitle: cpSub,
                tint: .indigo
            )
            kpiTile(
                icon: "square.stack.3d.up.fill",
                title: L("Base Context Tax", "固定上下文税", "Thuế Context nền"),
                value: baseTaxValue,
                subtitle: baseTaxSub,
                tint: AntigravityManagementView.brand
            )
        }
    }

    private func kpiTile(
        icon: String,
        title: String,
        value: String,
        subtitle: String,
        tint: Color,
        help: String? = nil
    ) -> some View {
        let content = VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(tint)
                Text(title)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Text(value)
                .font(.system(size: 16, weight: .bold, design: .rounded))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Text(subtitle)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(tint.opacity(colorScheme == .dark ? 0.11 : 0.06))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .stroke(tint.opacity(0.20), lineWidth: 0.75)
        )

        return Group {
            if let help {
                content.help(help)
            } else {
                content
            }
        }
    }

    private func contextSection(_ ctx: AntigravityContextBreakdown, model: String?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()

            Button {
                withAnimation(.easeInOut(duration: 0.15)) {
                    showBreakdownDetail.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    Text(L("Latest Context Breakdown", "最近会话上下文构成", "Cấu trúc Context phiên mới nhất"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                    if let model, !model.isEmpty {
                        Text(model)
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Color.primary.opacity(0.06)))
                    }
                    Spacer()
                    Text("\(formatCompactNumber(Double(ctx.usedTokens))) / \(formatCompactNumber(Double(ctx.maxTokens))) (\(Int(ctx.usedPercent.rounded()))%)")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Image(systemName: showBreakdownDetail ? "chevron.up" : "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            GeometryReader { geo in
                let width = max(1, geo.size.width)
                let maxT = max(1, ctx.maxTokens)
                let baseW = width * min(1, Double(ctx.baseOverheadTokens) / Double(maxT))
                let chatW = width * min(max(0, 1 - Double(ctx.baseOverheadTokens) / Double(maxT)),
                                       Double(ctx.chatTokens) / Double(maxT))
                let warnX = width * 0.80

                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.08))
                    HStack(spacing: 0) {
                        Rectangle()
                            .fill(Color.cyan)
                            .frame(width: baseW)
                        Rectangle()
                            .fill(Color.indigo.opacity(0.85))
                            .frame(width: chatW)
                    }
                    .clipShape(Capsule())

                    Rectangle()
                        .fill(Color.orange.opacity(0.75))
                        .frame(width: 1.5, height: 10)
                        .offset(x: max(0, min(width - 2, warnX)))
                }
            }
            .frame(height: 8)

            HStack(spacing: 12) {
                legendDot(.cyan, L("Base Tax", "固定开销", "Thuế nền") + " \(formatCompactNumber(Double(ctx.baseOverheadTokens)))")
                legendDot(.indigo.opacity(0.85), L("Chat", "对话", "Chat") + " \(formatCompactNumber(Double(ctx.chatTokens)))")
                Spacer()
                if let burn = ctx.burnPerTurnTokens {
                    Text(L("Burn", "增速", "Tốc độ") + ": +\(formatCompactNumber(Double(burn)))/t")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            if showBreakdownDetail && !ctx.overheadGroups.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(ctx.overheadGroups) { group in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 8) {
                                Text(group.label)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.primary)
                                Spacer()
                                let share = ctx.baseOverheadTokens > 0
                                    ? Int((Double(group.tokens) * 100.0 / Double(ctx.baseOverheadTokens)).rounded())
                                    : 0
                                Text("\(formatCompactNumber(Double(group.tokens))) · \(share)%")
                                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                            if !group.topChildren.isEmpty {
                                Text(group.topChildren.prefix(4).map { "\($0.label) (\(formatCompactNumber(Double($0.tokens))))" }.joined(separator: " · "))
                                    .font(.system(size: 10))
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
                .padding(.top, 2)
            }
        }
    }

    private func legendDot(_ color: Color, _ text: String) -> some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(text).font(.caption2).foregroundStyle(.secondary)
        }
    }

    private func cacheDropsSection(_ drops: [AntigravityCacheDropEvent]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Divider()
            Text(L("Recent Cache Drops", "近期异常掉缓存", "Các lần rớt Cache gần đây"))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            ForEach(drops.prefix(3)) { drop in
                HStack(spacing: 8) {
                    Text(drop.kind.rawValue.uppercased())
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.orange.opacity(0.14)))

                    Text(drop.model)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .lineLimit(1)

                    Text(String(format: "%.0f%% -> %.0f%%", drop.previousHitPercent, drop.currentHitPercent))
                        .font(.caption2)
                        .foregroundStyle(.secondary)

                    Spacer()

                    if drop.estimatedWasteUsd > 0 {
                        Text(String(format: "+$%.2f", max(0.01, drop.estimatedWasteUsd)))
                            .font(.system(size: 11, weight: .semibold, design: .rounded))
                            .foregroundStyle(.orange)
                    }

                    Text(drop.timestamp, style: .relative)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }

    private func loadSummary() async {
        isLoading = true
        defer { isLoading = false }
        let days = windowDays
        let result = await AntigravityTelemetryInsightsReader.shared.readSummary(windowDays: days)
        guard !Task.isCancelled, days == windowDays else { return }
        summary = result
    }
}

// MARK: - Live ~5m Prompt Cache TTL Badge

private struct BoundedSecondSchedule: TimelineSchedule {
    let endDate: Date

    func entries(from startDate: Date, mode: Mode) -> Entries {
        Entries(cursor: startDate, endDate: endDate)
    }

    struct Entries: Sequence, IteratorProtocol {
        var cursor: Date
        let endDate: Date

        mutating func next() -> Date? {
            guard cursor <= endDate.addingTimeInterval(1) else { return nil }
            let current = cursor
            cursor = cursor.addingTimeInterval(1)
            return current
        }
    }
}

struct AntigravityCacheTTLBadge: View {
    let latestRequestAt: Date
    let ttlSeconds: TimeInterval

    var body: some View {
        let initialRemaining = remaining(at: Date())
        if initialRemaining > 0 {
            let endDate = latestRequestAt.addingTimeInterval(ttlSeconds)
            TimelineView(BoundedSecondSchedule(endDate: endDate)) { context in
                badge(remaining: remaining(at: context.date))
            }
        } else {
            badge(remaining: 0)
        }
    }

    private func remaining(at now: Date) -> TimeInterval {
        let elapsed = now.timeIntervalSince(latestRequestAt)
        if elapsed < -5 { return 0 }
        return max(0, ttlSeconds - max(0, elapsed))
    }

    private func badge(remaining: TimeInterval) -> some View {
        let secs = Int(remaining.rounded(.down))
        let tone: Color = secs > 60 ? .green : (secs > 0 ? .orange : .secondary)
        let label: String
        if secs > 0 {
            let m = secs / 60
            let s = secs % 60
            let timeStr = m > 0 ? "\(m)m\(String(format: "%02d", s))s" : "\(s)s"
            label = "TTL ~\(timeStr)"
        } else {
            label = L("Cache Cold", "缓存已冷", "Cache nguội")
        }

        return HStack(spacing: 4) {
            Circle().fill(tone).frame(width: 6, height: 6)
            Text(label)
                .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                .foregroundStyle(tone)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .background(tone.opacity(0.12), in: Capsule())
        .help(L(
            "Estimated ~5m server prompt cache freshness since latest request.",
            "距上次请求的约 5 分钟服务端缓存保鲜估计。",
            "Ước tính độ tươi cache server ~5 phút từ lượt gọi gần nhất."
        ))
    }
}

// MARK: - Compact Strip for SessionReaderView (Antigravity Only)

struct AntigravitySessionTelemetryStrip: View {
    let telemetry: AntigravitySessionTelemetry
    @Environment(\.colorScheme) private var colorScheme
    @State private var showOverheadGroups = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    if let hit = telemetry.cacheHitPercent {
                        chip(
                            icon: "bolt.horizontal.circle",
                            text: String(format: "Cache %.1f%%", hit),
                            tint: hit >= 70 ? .green : (hit >= 40 ? .orange : .red)
                        )
                    }
                    if let latestAt = telemetry.latestRequestAt {
                        AntigravityCacheTTLBadge(
                            latestRequestAt: latestAt,
                            ttlSeconds: telemetry.cacheTTLSeconds
                        )
                    }
                    if let ctx = telemetry.contextBreakdown {
                        Button {
                            withAnimation(.easeInOut(duration: 0.15)) {
                                showOverheadGroups.toggle()
                            }
                        } label: {
                            chip(
                                icon: "square.stack.3d.up",
                                text: L("Base Tax", "固定税", "Thuế nền") + " \(formatCompactNumber(Double(ctx.baseOverheadTokens))) / \(formatCompactNumber(Double(ctx.usedTokens)))",
                                tint: .cyan
                            )
                        }
                        .buttonStyle(.plain)

                        if let burn = ctx.burnPerTurnTokens, let turns = ctx.estimatedTurnsToWarn {
                            chip(
                                icon: "flame",
                                text: "+\(formatCompactNumber(Double(burn)))/t · ~\(turns)t->80%",
                                tint: turns <= 3 ? .orange : .secondary
                            )
                        }
                    }
                    if telemetry.checkpointCount > 0 {
                        chip(
                            icon: "arrow.triangle.2.circlepath",
                            text: "\(telemetry.checkpointCount) compact (\(formatCompactNumber(Double(telemetry.checkpointTotalTokens))))",
                            tint: .indigo
                        )
                    }
                    if telemetry.cacheDropCount > 0 {
                        let wasteSuffix = telemetry.estimatedCacheWasteUsd > 0
                            ? String(format: " · +$%.2f", max(0.01, telemetry.estimatedCacheWasteUsd))
                            : ""
                        chip(
                            icon: "exclamationmark.triangle",
                            text: "\(telemetry.cacheDropCount) drop\(wasteSuffix)",
                            tint: .orange
                        )
                    }
                }
            }

            if showOverheadGroups, let groups = telemetry.contextBreakdown?.overheadGroups, !groups.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(groups) { group in
                            Text("\(group.label): \(formatCompactNumber(Double(group.tokens)))")
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(Color.primary.opacity(colorScheme == .dark ? 0.07 : 0.04))
                                )
                        }
                    }
                }
            }
        }
    }

    private func chip(icon: String, text: String, tint: Color) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(tint)
            Text(text)
                .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                .foregroundStyle(tint == .secondary ? .secondary : tint)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .background(tint.opacity(0.10), in: Capsule())
    }
}
