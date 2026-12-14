import SwiftUI
import QuotaBackend

// MARK: - Multi-Window Quota View
// Codex / Kimi / MiniMax 默认展示两条；Droid Individual 展示 5 小时 / 周 / 月三条。

struct MultiWindowQuotaView: View {
    let windows: [QuotaWindow]
    let accentColor: Color
    var visibleWindowLimit: Int = 2
    var suppressWindowPastResetWarning: Bool = false

    @EnvironmentObject var appState: AppState
    @EnvironmentObject var settings: AppSettings
    @Environment(\.colorScheme) private var colorScheme

    private var displayedWindows: [QuotaWindow] {
        Array(windows.prefix(visibleWindowLimit))
    }

    private var ringSize: CGFloat {
        displayedWindows.count >= 3 ? 52 : 62
    }

    private var ringSpacing: CGFloat {
        displayedWindows.count >= 3 ? 12 : 20
    }

    private func windowLabel(_ label: String) -> String {
        switch label {
        case "5h Window", "5-hour":
            return L("5 hours", "5 小时")
        case "Weekly Window", "Weekly":
            return L("7 days", "7 天")
        case "Monthly Window", "Monthly":
            return L("1 month", "1 个月")
        case "Code Review":
            return L("Code Review", "代码审查")
        case "Rate Limit":
            return L("Rate Limit", "频限明细")
        default:
            return label
        }
    }

    var body: some View {
        switch settings.quotaIndicatorStyle {
        case .bar:
            barLayout
        case .ring:
            ringLayout
        case .segments:
            segmentsLayout
        }
    }

    // MARK: - Bar Layout

    private var barLayout: some View {
        VStack(spacing: 10) {
            ForEach(displayedWindows) { window in
                MultiWindowBarRow(
                    window: window,
                    label: windowLabel(window.label),
                    accentColor: accentColor,
                    suppressPastResetWarning: suppressWindowPastResetWarning
                )
                    .environmentObject(appState)
                    .environmentObject(settings)
            }
        }
    }

    // MARK: - Ring Layout

    private var ringRows: [[QuotaWindow]] {
        let columns = displayedWindows.count == 4 ? 2 : 3
        guard !displayedWindows.isEmpty else { return [] }
        return stride(from: 0, to: displayedWindows.count, by: columns).map { start in
            Array(displayedWindows[start..<min(start + columns, displayedWindows.count)])
        }
    }

    private var ringLayout: some View {
        VStack(spacing: 12) {
            ForEach(Array(ringRows.enumerated()), id: \.offset) { _, row in
                HStack(spacing: ringSpacing) {
                    ForEach(row) { window in
                        MultiWindowRingItem(
                            window: window,
                            label: windowLabel(window.label),
                            accentColor: accentColor,
                            ringSize: ringSize,
                            suppressPastResetWarning: suppressWindowPastResetWarning
                        )
                            .frame(maxWidth: .infinity)
                            .environmentObject(appState)
                            .environmentObject(settings)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Segments Layout

    private var segmentsLayout: some View {
        VStack(spacing: 10) {
            ForEach(displayedWindows) { window in
                MultiWindowSegmentsRow(
                    window: window,
                    label: windowLabel(window.label),
                    accentColor: accentColor,
                    suppressPastResetWarning: suppressWindowPastResetWarning
                )
                    .environmentObject(appState)
                    .environmentObject(settings)
            }
        }
    }
}

// MARK: - Bar Row

struct MultiWindowBarRow: View {
    let window: QuotaWindow
    let label: String
    let accentColor: Color
    var suppressPastResetWarning: Bool = false

    @EnvironmentObject var appState: AppState
    @EnvironmentObject var settings: AppSettings
    @Environment(\.colorScheme) private var colorScheme

    private var clampedRemaining: Double {
        min(max(window.remainingPercent ?? 0, 0), 100)
    }

    private var displayPercent: Double {
        settings.quotaIndicatorMetric == .remaining ? clampedRemaining : 100 - clampedRemaining
    }

    private var displayText: String {
        let rounded = (displayPercent * 10).rounded() / 10
        if abs(rounded.rounded() - rounded) < 0.05 {
            return "\(Int(rounded.rounded()))%"
        }
        return String(format: "%.1f%%", rounded)
    }

    private var riskColor: Color {
        AppStatusColor.quota(percent: clampedRemaining, colorScheme: colorScheme)
    }

    private var trackColor: Color {
        colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.06)
    }

    private var borderColor: Color {
        colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.05)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(label)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                Spacer()

                Text(L(settings.quotaIndicatorMetric == .remaining ? "Remaining " : "Used ", settings.quotaIndicatorMetric == .remaining ? "剩余 " : "已用 ") + displayText)
                    .font(.caption.weight(.bold))
                    .monospacedDigit()
                    .foregroundStyle(riskColor)

                if let resetText = compactResetText {
                    Text("·")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    Text(resetText)
                        .font(.caption2)
                        .monospacedDigit()
                        .foregroundStyle(resetHighlightColor)
                }
            }

            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 4)
                        .fill(trackColor)
                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(borderColor, lineWidth: 0.75))

                    RoundedRectangle(cornerRadius: 4)
                        .fill(riskColor)
                        .frame(width: max(geometry.size.width * (displayPercent / 100), displayPercent > 0 ? 6 : 0))
                }
            }
            .frame(height: 7)
        }
    }

    private var compactResetText: String? {
        if suppressPastResetWarning, QuotaResetFormatter.isPastReset(resetAt: window.resetAt) {
            return L("Past", "已过", "Đã qua")
        }
        return QuotaResetFormatter.compactText(resetAt: window.resetAt, language: appState.language)
    }

    private var resetHighlightColor: Color {
        if suppressPastResetWarning, QuotaResetFormatter.isPastReset(resetAt: window.resetAt) {
            return AppContent.tertiary(colorScheme)
        }
        return QuotaResetFormatter.highlightColor(resetAt: window.resetAt)
    }
}

// MARK: - Ring Item

struct MultiWindowRingItem: View {
    let window: QuotaWindow
    let label: String
    let accentColor: Color
    var ringSize: CGFloat = 62
    var suppressPastResetWarning: Bool = false

    @EnvironmentObject var appState: AppState
    @EnvironmentObject var settings: AppSettings
    @Environment(\.colorScheme) private var colorScheme

    private var clampedRemaining: Double {
        min(max(window.remainingPercent ?? 0, 0), 100)
    }

    private var displayPercent: Double {
        settings.quotaIndicatorMetric == .remaining ? clampedRemaining : 100 - clampedRemaining
    }

    private var displayText: String {
        let rounded = (displayPercent * 10).rounded() / 10
        if abs(rounded.rounded() - rounded) < 0.05 {
            return "\(Int(rounded.rounded()))%"
        }
        return String(format: "%.1f%%", rounded)
    }

    private var riskColor: Color {
        AppStatusColor.quota(percent: clampedRemaining, colorScheme: colorScheme)
    }

    var body: some View {
        VStack(spacing: 4) {
            ZStack {
                Circle()
                    .stroke(colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.06), lineWidth: 5.5)
                Circle()
                    .trim(from: 0, to: displayPercent / 100)
                    .stroke(
                        riskColor,
                        style: StrokeStyle(lineWidth: 5.5, lineCap: .round)
                    )
                    .rotationEffect(.degrees(-90))

                Text(displayText)
                    .font(.system(size: ringSize >= 62 ? 14 : 11.5, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(AppContent.primary(colorScheme))
            }
            .frame(width: ringSize, height: ringSize)

            Text(label)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)

            if let resetText = compactResetText {
                Text(resetText)
                    .font(.system(size: 10, weight: .medium, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(resetHighlightColor)
            }
        }
    }

    private var compactResetText: String? {
        if suppressPastResetWarning, QuotaResetFormatter.isPastReset(resetAt: window.resetAt) {
            return L("Past", "已过", "Đã qua")
        }
        return QuotaResetFormatter.compactText(resetAt: window.resetAt, language: appState.language)
    }

    private var resetHighlightColor: Color {
        if suppressPastResetWarning, QuotaResetFormatter.isPastReset(resetAt: window.resetAt) {
            return AppContent.tertiary(colorScheme)
        }
        return QuotaResetFormatter.highlightColor(resetAt: window.resetAt)
    }
}

// MARK: - Segments Row

struct MultiWindowSegmentsRow: View {
    let window: QuotaWindow
    let label: String
    let accentColor: Color
    var suppressPastResetWarning: Bool = false

    @EnvironmentObject var appState: AppState
    @EnvironmentObject var settings: AppSettings
    @Environment(\.colorScheme) private var colorScheme

    private let segmentHeights: [CGFloat] = [10, 13, 17, 22, 28, 32, 32, 28, 22, 17, 13, 10]

    private var clampedRemaining: Double {
        min(max(window.remainingPercent ?? 0, 0), 100)
    }

    private var displayPercent: Double {
        settings.quotaIndicatorMetric == .remaining ? clampedRemaining : 100 - clampedRemaining
    }

    private var displayText: String {
        let rounded = (displayPercent * 10).rounded() / 10
        if abs(rounded.rounded() - rounded) < 0.05 {
            return "\(Int(rounded.rounded()))%"
        }
        return String(format: "%.1f%%", rounded)
    }

    private var trackColor: Color {
        colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.06)
    }

    private var borderColor: Color {
        colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.05)
    }

    private var riskColor: Color {
        AppStatusColor.quota(percent: clampedRemaining, colorScheme: colorScheme)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(label)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(L(settings.quotaIndicatorMetric == .remaining ? "Remaining " : "Used ", settings.quotaIndicatorMetric == .remaining ? "剩余 " : "已用 ") + displayText)
                    .font(.caption.weight(.bold))
                    .monospacedDigit()
                    .foregroundStyle(riskColor)
                if let resetText = compactResetText {
                    Text("·")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    Text(resetText)
                        .font(.caption2)
                        .monospacedDigit()
                        .foregroundStyle(resetHighlightColor)
                }
            }

            HStack(alignment: .bottom, spacing: 3) {
                ForEach(Array(segmentHeights.enumerated()), id: \.offset) { index, height in
                    segmentView(at: index, height: height)
                }
            }
            .frame(height: 36)
        }
    }

    private var compactResetText: String? {
        if suppressPastResetWarning, QuotaResetFormatter.isPastReset(resetAt: window.resetAt) {
            return L("Past", "已过", "Đã qua")
        }
        return QuotaResetFormatter.compactText(resetAt: window.resetAt, language: appState.language)
    }

    private var resetHighlightColor: Color {
        if suppressPastResetWarning, QuotaResetFormatter.isPastReset(resetAt: window.resetAt) {
            return AppContent.tertiary(colorScheme)
        }
        return QuotaResetFormatter.highlightColor(resetAt: window.resetAt)
    }

    private func segmentView(at index: Int, height: CGFloat) -> some View {
        let ratio = segmentFillRatio(for: index)
        return ZStack(alignment: .bottom) {
            RoundedRectangle(cornerRadius: 4)
                .fill(trackColor)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(borderColor, lineWidth: 0.75))
            RoundedRectangle(cornerRadius: 4)
                .fill(riskColor)
                .frame(height: max(height * ratio, ratio > 0 ? 6 : 0))
        }
        .frame(maxWidth: .infinity)
        .frame(height: height, alignment: .bottom)
    }

    private func segmentFillRatio(for index: Int) -> CGFloat {
        let count = Double(segmentHeights.count)
        let start = (Double(index) / count) * 100
        let end = (Double(index + 1) / count) * 100
        if displayPercent >= end { return 1 }
        if displayPercent <= start { return 0 }
        return CGFloat(min(max((displayPercent - start) / (end - start), 0), 1))
    }
}
