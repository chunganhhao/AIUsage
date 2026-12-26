import Foundation

extension UsageNormalizer {

    // MARK: - Antigravity

    static func normalizeAntigravity(base: inout ProviderSummary, usage: ProviderUsage) -> ProviderSummary {
        let trackedModels = extraTrackedModels(usage)
        let windows = trackedModels.map { model in
            WindowInfo(
                label: model.label,
                remainingPercent: model.remainingPercent,
                usedPercent: max(0, 100 - model.remainingPercent),
                value: "\(formatPercent(model.remainingPercent)) left",
                note: joinParts([model.providerLabel, formatShortDateTime(model.resetAt)]) ?? formatShortDateTime(model.resetAt) ?? "Live snapshot",
                resetAt: model.resetAt
            )
        }

        let coreModels = trackedModels.filter { !$0.isAuxiliary }
        let primaryModels = coreModels.isEmpty ? trackedModels : coreModels
        let remainingPercent = primaryModels.map(\.remainingPercent).min() ?? pickSmallestRemaining(windows)
        let (status, statusLabel) = resolveStatus(remainingPercent)
        let plan = usage.accountPlan ?? "Unknown"
        let projectId = extraString(usage, "projectId")
        let modelCount = extraInt(usage, "modelCount") ?? trackedModels.count
        let authFileCount = extraInt(usage, "authFileCount") ?? 1
        let selectedAuthFile = extraString(usage, "selectedAuthFile")
        // "groups": shared 5-hour / weekly windows; "models" or old snapshots: per-model quota.
        let isGrouped = extraString(usage, "quotaSource") == "groups"

        base.accountLabel = preferredAccountEmail(usage)
        base.membershipLabel = membershipBadge(from: plan)
        base.category = "quota"
        base.status = status
        base.statusLabel = statusLabel
        base.remainingPercent = remainingPercent
        base.nextResetAt = primaryModels.compactMap { $0.resetAt }.compactMap(parseDate).min().map { SharedFormatters.iso8601String(from: $0) }
        base.nextResetLabel = formatShortDateTime(base.nextResetAt)
        base.headline = HeadlineInfo(
            eyebrow: "Plan · \(plan)",
            primary: remainingPercent.map { formatPercent($0) } ?? "Connected",
            secondary: remainingPercent == nil
                ? "Antigravity quota snapshot"
                : (isGrouped ? "lowest remaining window" : "lowest remaining model"),
            supporting: usage.accountEmail ?? projectId ?? "Auth file"
        )
        var metrics = [
            MetricInfo(label: "Account", value: usage.accountEmail ?? "Unknown"),
            MetricInfo(label: "Project", value: projectId ?? "Unknown"),
            MetricInfo(label: isGrouped ? "Quota Windows" : "Tracked Models", value: formatInt(modelCount))
        ]
        if (usage.extra["fromBusinessAiCode"]?.value as? Bool) == true {
            metrics.append(MetricInfo(label: "Track", value: "Business AI Code"))
        }
        if let overageEnabled = usage.extra["overageEnabled"]?.value as? Bool {
            let prepaid = extraString(usage, "prepaidBalanceState")
            let overageText: String
            if overageEnabled {
                switch prepaid {
                case "AVAILABLE": overageText = "Enabled · Available"
                case "EXHAUSTED": overageText = "Enabled · Exhausted"
                default: overageText = "Enabled"
                }
            } else {
                overageText = "Disabled"
            }
            metrics.append(MetricInfo(label: "AI Credit Overages", value: overageText))
        }
        let bankedRemaining = extraInt(usage, "bankedResetsRemainingCount") ?? 0
        let bankedClaimable = extraInt(usage, "bankedResetsClaimableCount") ?? 0
        if bankedRemaining > 0 || bankedClaimable > 0 {
            let value = bankedRemaining >= bankedClaimable
                ? "\(formatInt(bankedClaimable)) claimable · \(formatInt(bankedRemaining)) total"
                : "\(formatInt(max(bankedRemaining, bankedClaimable))) available"
            metrics.append(MetricInfo(label: "Banked Resets", value: value))
        }
        if let availabilities = usage.extra["modelAvailabilities"]?.value as? [AnyCodable],
           !availabilities.isEmpty {
            let text: String
            if availabilities.count == 1,
               let dict = availabilities[0].value as? [String: AnyCodable],
               let modelId = dict["modelId"]?.value as? String,
               let state = dict["state"]?.value as? String {
                let shortState = state
                    .replacingOccurrences(of: "MODEL_AVAILABILITY_STATE_", with: "")
                    .replacingOccurrences(of: "_", with: " ")
                    .lowercased()
                text = "\(modelId) · \(shortState)"
            } else {
                text = "\(formatInt(availabilities.count)) degraded"
            }
            metrics.append(MetricInfo(label: "Model Status", value: text))
        }
        metrics.append(MetricInfo(label: "Source", value: formatSourceLabel(usage.source)))
        base.metrics = metrics
        base.windows = windows
        // retrieveUserQuotaSummary 返回的 4-5 个分组窗口已在 `windows` 区完整展示，
        // 再复制到 `models` 区会造成同屏重复；仅对旧 per-model 回退路径保留模型列表。
        base.models = trackedModels.isEmpty || isGrouped ? nil : trackedModels.map {
            ModelInfo(
                label: $0.label,
                value: formatPercent($0.remainingPercent),
                note: joinParts([$0.providerLabel, formatShortDateTime($0.resetAt)])
            )
        }
        base.spotlight = authFileCount > 1
            ? "Antigravity auth files detected: \(formatInt(authFileCount)). This snapshot uses the most recently updated file (\(selectedAuthFile ?? "unknown"))."
            : (isGrouped
                ? "Antigravity meters quota per model group, each with a 5-hour and a weekly limit, so the dashboard lists every window and puts the tightest ones first."
                : "Antigravity exposes per-model quotas, so the dashboard keeps each model separate and puts the tightest ones first.")

        if let error = extraString(usage, "circuitBreakerError"), !error.isEmpty {
            base.status = "watch"
            base.statusLabel = "Pool Protection Needs Attention"
            base.spotlight = "Unable to sync pool circuit breaker: \(error) Pool protection was not confirmed."
        } else if (usage.extra["circuitBreakerPartialTripped"]?.value as? Bool) == true {
            let pools = extraString(usage, "circuitBreakerTrippedPool") ?? ""
            base.status = "watch"
            base.statusLabel = "Pools Paused: \(pools)"
            base.spotlight = "\(extraString(usage, "circuitBreakerReason") ?? "") Recovery requires weekly > 3% and five-hour > 5%."
        }

        return base
    }
}
