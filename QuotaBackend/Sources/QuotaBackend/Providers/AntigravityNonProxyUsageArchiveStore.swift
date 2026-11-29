import Foundation
import os.log

private let antigravityNonProxyArchiveLog = Logger(subsystem: "com.aiusage.quotabackend", category: "AntigravityNonProxyUsageArchive")

// MARK: - Antigravity Non-Proxy Usage Archive Store
// 非代理轨的「永久每日用量归档」：Antigravity 会话 transcript.jsonl 非代理行只统计 token、成本恒 0，并逐日冻结。
// 账号无关、每个 home 一张（按 homeDirectory 区分以隔离测试 / 多配置）。
//
// 冻结规则：
// - 「今天之前」的日期：首次写入后即冻结，之后改价 / 重扫都不再变动 → 历史不可篡改。
// - 「今天」：仍在累加，每次扫描用当前日志 token 重算并覆盖；跨天后自然冻结。
//
// 持久化:
//   <home>/.config/aiusage/usage-archive/antigravity-non-proxy-usage-v<version>.json

struct AntigravityUsageArchive: Codable, Sendable {
    let version: Int
    var updatedAt: String
    var days: [String: CodexAggregateBucket]
    var fullHistoryImportedAt: String?
    /// Per-file daily contributions (`[filePath: [dayKey: bucket]]`) so incremental mtime scans
    /// can apply exact per-file deltas to historical days without losing un-scanned closed files.
    var fileDays: [String: [String: CodexAggregateBucket]]?
    var pendingCheckpointRetryKeys: [String]? = nil
    /// Legacy Round-4 step index set (kept read-only for backward compatibility on upgrade).
    var acceptedTranscriptStepIndices: [String: [Int]]? = nil
    /// Step-level provenance for indexed transcript turns (`[convKey: [String(stepIndex): [dayKey: bucket]]]`).
    var transcriptSteps: [String: [String: [String: CodexAggregateBucket]]]? = nil
    /// Step-level provenance for un-reconciled checkpoints (`[convKey: [String(stepIndex): [dayKey: bucket]]]`).
    var checkpointSteps: [String: [String: [String: CodexAggregateBucket]]]? = nil
    /// Per-file unindexed or preserved legacy transcript remainder (`[filePath: [dayKey: bucket]]`).
    var transcriptBaseDays: [String: [String: CodexAggregateBucket]]? = nil
    /// Legacy `fileDays` transcript paths not yet absorbed into per-step provenance.
    var legacyUnabsorbedTranscriptFiles: [String]? = nil
    /// Conversations whose legacy transcript history lacks per-step provenance.
    var legacyOpaqueTranscriptConvKeys: [String]? = nil
    /// Per-conversation legacy aggregate-only checkpoint remainder (`[convKey: [dayKey: bucket]]`).
    var checkpointBaseDays: [String: [String: CodexAggregateBucket]]? = nil
    /// ISO-8601 timestamp watermark of a pre-provenance legacy archive.
    var legacyCheckpointWatermarkAt: String? = nil
    /// Entry keys (`step@tsMs`) confirmed by primary `transcript.jsonl` so stale `transcript_full.jsonl` fallbacks cannot overwrite them.
    var primaryConfirmedTranscriptStepKeys: [String: [String]]? = nil
    /// Provisional incomplete-counter transcript entry keys (`step@tsMs`) that must not retire SQLite checkpoints until complete.
    var incompleteTranscriptStepKeys: [String: [String]]? = nil
    /// Provisional incomplete-counter entry keys created by fallback `transcript_full.jsonl`
    /// so fallback refreshes can upgrade their causal model without overriding primary-owned entries.
    var fallbackProvisionalTranscriptStepKeys: [String: [String]]? = nil
    /// Confirmed explicit model attribution per indexed turn (`[convKey: [entryKey: modelKey]]`) preserved across explicit-zero repairs and cold loads.
    var confirmedTranscriptStepModels: [String: [String: String]]? = nil
    /// Effective marker timestamp (epoch ms) backing `confirmedTranscriptStepModels` (`[convKey: [entryKey: markerTsMs]]`)
    /// so older surviving markers cannot overwrite a model confirmed by a newer causal marker across reloads.
    var confirmedTranscriptStepModelTimestampsMs: [String: [String: Int64]]? = nil
}

actor AntigravityNonProxyUsageArchiveStore {
    static let artifactVersion = 4
    private static let checkpointKeyPrefix = "checkpoint:"
    private static let legacyPreservedKey = "legacy-preserved:unattributed"

    private var archives: [String: AntigravityUsageArchive] = [:]
    private var loaded: Set<String> = []
    private var dirtyHomes: Set<String> = []

    func needsFullHistoryImport(homeDirectory: String) -> Bool {
        load(homeDirectory).fullHistoryImportedAt == nil
    }

    func consumeFullHistoryImportRequest(homeDirectory: String) -> Bool {
        load(homeDirectory).fullHistoryImportedAt == nil
    }

    func pendingCheckpointRetryKeys(homeDirectory: String) -> Set<String> {
        Set(load(homeDirectory).pendingCheckpointRetryKeys ?? [])
    }

    func freeze(
        homeDirectory: String,
        computed: [String: CodexAggregateBucket],
        scannedByFile: [String: [String: CodexAggregateBucket]]? = nil,
        scannedTranscripts: [String: AntigravityScannedTranscript] = [:],
        checkpointUpdatesByConvKey: [String: AntigravityTelemetryInsightsReader.CheckpointConversationUpdate] = [:],
        checkpointFailedRetryKeys: Set<String> = [],
        checkpointResolvedRetryKeys: Set<String> = [],
        checkpointDiscoveredConvKeys: Set<String>? = nil,
        alwaysIncludedRetryKeys: Set<String> = [],
        todayKey: String,
        completedFullHistory: Bool
    ) -> [String: CodexAggregateBucket] {
        var archive = load(homeDirectory)
        let initialArchive = archive
        let wasDirty = dirtyHomes.contains(homeDirectory)
        var changed = false

        if let scannedByFile, completedFullHistory || archive.fileDays != nil {
            var trackedFiles = Self.canonicalizeFileDays(archive.fileDays ?? [:])
            var transcriptSteps = archive.transcriptSteps ?? [:]
            var checkpointSteps = archive.checkpointSteps ?? [:]
            var transcriptBaseDays = Self.canonicalizeFileDays(archive.transcriptBaseDays ?? [:])
            var checkpointBaseDays = archive.checkpointBaseDays ?? [:]
            var unabsorbedFiles = Set((archive.legacyUnabsorbedTranscriptFiles ?? []).map(AntigravityCostProvider.canonicalTranscriptKey))
            var opaqueConvKeys = Set(archive.legacyOpaqueTranscriptConvKeys ?? [])
            let watermark: (date: Date, hasFractional: Bool)? = archive.legacyCheckpointWatermarkAt.flatMap { raw in
                guard let parsed = SharedFormatters.parseISO8601(raw) else { return nil }
                return (parsed, raw.contains("."))
            }
            var legacyAccepted = (archive.acceptedTranscriptStepIndices ?? [:]).mapValues { Set($0.map(String.init)) }
            var primaryConfirmed = (archive.primaryConfirmedTranscriptStepKeys ?? [:]).mapValues { Set($0) }
            var incompleteSteps = (archive.incompleteTranscriptStepKeys ?? [:]).mapValues { Set($0) }
            var fallbackProvisional = (archive.fallbackProvisionalTranscriptStepKeys ?? [:]).mapValues { Set($0) }
            var confirmedModels = archive.confirmedTranscriptStepModels ?? [:]
            var confirmedModelTimestamps = archive.confirmedTranscriptStepModelTimestampsMs ?? [:]
            let defaultFlashModelKey = "gemini-3.8-flash" + AntigravityCostProvider.nonProxySourceSuffix
            var changedDays = Set<String>()

            func isPostWatermark(_ stepIdx: Int, in update: AntigravityTelemetryInsightsReader.CheckpointConversationUpdate) -> Bool {
                guard let stepTs = update.stepTimestampsByIndex[stepIdx] else {
                    return false
                }
                return Self.isStrictlyAfterWatermark(stepTs, watermark: watermark)
            }

            if completedFullHistory && archive.fileDays == nil && !archive.days.isEmpty {
                var legacyDesktopDays: [String: CodexAggregateBucket] = [:]
                for (rawKey, dayMap) in scannedByFile {
                    let key = AntigravityCostProvider.canonicalTranscriptKey(rawKey)
                    guard !key.hasPrefix(Self.checkpointKeyPrefix),
                          !Self.isCLITranscriptKey(key, homeDirectory: homeDirectory) else { continue }
                    for (day, bucket) in dayMap where !bucket.models.isEmpty {
                        legacyDesktopDays[day, default: .empty].merge(bucket)
                    }
                }
                for (day, existingBucket) in archive.days {
                    let attributed = legacyDesktopDays[day] ?? .empty
                    if let remainder = Self.preservedRemainderBucket(existing: existingBucket, attributed: attributed) {
                        var remDays = trackedFiles[Self.legacyPreservedKey] ?? [:]
                        remDays[day] = remainder
                        trackedFiles[Self.legacyPreservedKey] = remDays
                    }
                }
            }

            // Pass 1: apply per-step transcript provenance (handling Round-4 exact IDs, opaque v4/v3 absorption, and TZ shifts).
            var canonicalScannedDays: [String: [String: CodexAggregateBucket]] = [:]
            for (rawFilePath, dayMap) in scannedByFile {
                let key = AntigravityCostProvider.canonicalTranscriptKey(rawFilePath)
                canonicalScannedDays[key] = dayMap
            }
            var canonicalScannedTranscripts: [String: AntigravityScannedTranscript] = [:]
            for (rawFilePath, scanned) in scannedTranscripts {
                let key = AntigravityCostProvider.canonicalTranscriptKey(rawFilePath)
                canonicalScannedTranscripts[key] = scanned
            }

            for filePath in Set(canonicalScannedDays.keys).union(canonicalScannedTranscripts.keys).sorted() {
                guard !filePath.hasPrefix(Self.checkpointKeyPrefix) else { continue }
                let newDayMap = canonicalScannedDays[filePath] ?? [:]
                let isFallback = AntigravityCostProvider.isFallbackTranscriptPath(filePath)
                let scanned = canonicalScannedTranscripts[filePath]
                    ?? AntigravityScannedTranscript(totalByDay: newDayMap, indexedSteps: [:], indexedEntries: [], unindexedByDay: newDayMap, isFallback: isFallback)

                guard let convKey = AntigravityCostProvider.conversationKey(fromTranscriptPath: filePath, homeDirectory: homeDirectory) else {
                    guard !scanned.totalByDay.isEmpty else { continue }
                    var updatedDayMap = trackedFiles[filePath] ?? [:]
                    let fileNew = trackedFiles[filePath] == nil
                    let diffDays = Self.mergePositiveDayMap(into: &updatedDayMap, from: scanned.totalByDay)
                    if fileNew || !diffDays.isEmpty {
                        trackedFiles[filePath] = updatedDayMap
                        transcriptBaseDays[filePath] = updatedDayMap
                        changedDays.formUnion(diffDays)
                        changed = true
                    }
                    continue
                }

                let isUnabsorbed = unabsorbedFiles.contains(filePath)
                var baseMap = transcriptBaseDays[filePath] ?? [:]
                var convSteps = transcriptSteps[convKey] ?? [:]
                var convLegacyIDs = legacyAccepted[convKey] ?? []
                var convPrimaryConfirmed = primaryConfirmed[convKey] ?? []
                var convIncomplete = incompleteSteps[convKey] ?? []
                var convFallbackProvisional = fallbackProvisional[convKey] ?? []
                var convConfirmedModels = confirmedModels[convKey] ?? [:]
                var convConfirmedModelTimestamps = confirmedModelTimestamps[convKey] ?? [:]

                func canOverwriteConfirmedModel(incomingTsMs: Int64?, existingTsMs: Int64?) -> Bool {
                    guard let incomingTsMs else { return false }
                    guard let existingTsMs else { return true }
                    return incomingTsMs >= existingTsMs
                }

                func stepHasActiveCheckpoint(_ stepIdx: Int) -> Bool {
                    let sKey = String(stepIdx)
                    let stepAccepted = convLegacyIDs.contains(sKey)
                        || convSteps.keys.contains { Self.stepIndexKey(from: $0) == sKey && !convIncomplete.contains($0) }
                    if stepAccepted {
                        return false
                    }
                    let hasPersisted = checkpointSteps[convKey]?[sKey]?.values.contains { !$0.models.isEmpty && $0.totalTokens > 0 } ?? false
                    if let update = checkpointUpdatesByConvKey[convKey] {
                        let hasIncoming = update.stepsByIndex[stepIdx]?.values.contains { !$0.models.isEmpty && $0.totalTokens > 0 } ?? false
                        if hasIncoming {
                            if opaqueConvKeys.contains(convKey)
                                || (!update.isAuthoritative && !(checkpointBaseDays[convKey]?.isEmpty ?? true)) {
                                return hasPersisted || isPostWatermark(stepIdx, in: update)
                            }
                            return true
                        }
                        if update.isAuthoritative && !opaqueConvKeys.contains(convKey) {
                            return false
                        }
                    }
                    return hasPersisted
                }

                @discardableResult
                func recordConfirmedModel(for entry: AntigravityIndexedTurnEntry, fallbackDays: [String: CodexAggregateBucket]? = nil) -> Bool {
                    if convConfirmedModels[entry.entryKey] == nil,
                       let fallbackDays,
                       let existingModel = Self.dominantModelKey(in: fallbackDays),
                       existingModel != defaultFlashModelKey {
                        convConfirmedModels[entry.entryKey] = existingModel
                        changed = true
                    }
                    if let incomingTsMs = entry.modelEvidenceTimestampMs, !entry.modelKey.isEmpty {
                        let existingTsMs = convConfirmedModelTimestamps[entry.entryKey]
                        if convConfirmedModels[entry.entryKey] == nil
                            || canOverwriteConfirmedModel(incomingTsMs: incomingTsMs, existingTsMs: existingTsMs) {
                            if convConfirmedModels[entry.entryKey] != entry.modelKey {
                                convConfirmedModels[entry.entryKey] = entry.modelKey
                                changed = true
                            }
                            if convConfirmedModelTimestamps[entry.entryKey] != incomingTsMs {
                                convConfirmedModelTimestamps[entry.entryKey] = incomingTsMs
                                changed = true
                            }
                            return true
                        }
                        return false
                    }
                    if convConfirmedModels[entry.entryKey] == nil,
                       entry.hasExplicitModel,
                       !entry.modelKey.isEmpty {
                        convConfirmedModels[entry.entryKey] = entry.modelKey
                        changed = true
                        return true
                    }
                    return convConfirmedModels[entry.entryKey] == nil
                }

                func mergeEntryBuckets(
                    _ entries: [AntigravityIndexedTurnEntry],
                    usePriorPositiveForLegacy: Bool = false
                ) -> CodexAggregateBucket {
                    var out = CodexAggregateBucket.empty
                    for entry in entries {
                        let sourceMap: [String: CodexAggregateBucket]
                        if usePriorPositiveForLegacy, let prior = entry.priorPositiveCompleteByDay {
                            sourceMap = prior
                        } else {
                            sourceMap = entry.byDay
                        }
                        for bucket in sourceMap.values where !bucket.models.isEmpty && bucket.totalTokens > 0 {
                            out.merge(bucket)
                        }
                    }
                    return out
                }

                func resolvePreEntries(
                    _ preEntries: [AntigravityIndexedTurnEntry],
                    against targetMap: inout [String: CodexAggregateBucket],
                    clampToBase: Bool,
                    promoteIfNoCandidateDay: Bool,
                    usePriorPositiveForLegacy: Bool = false,
                    isDedicatedStepBucket: Bool = false
                ) {
                    var bookedSharedDays: Set<String> = []
                    if !isDedicatedStepBucket, usePriorPositiveForLegacy, let entry = preEntries.first {
                        let prefix = "\(entry.stepIndex)@"
                        for key in convSteps.keys where key.hasPrefix(prefix) {
                            guard let ms = Int64(key.dropFirst(prefix.count)) else { continue }
                            let date = Date(timeIntervalSince1970: Double(ms) / 1000)
                            if !Self.isStrictlyAfterWatermark(date, watermark: watermark) {
                                bookedSharedDays.formUnion(Self.possibleDayKeys(for: date))
                            }
                        }
                    }
                    var bySingleDay: [String: [AntigravityIndexedTurnEntry]] = [:]
                    for entry in preEntries {
                        let candidateDays = Self.possibleDayKeys(for: entry.createdAt).filter { targetMap[$0] != nil }
                        if candidateDays.count == 1 {
                            bySingleDay[candidateDays[0], default: []].append(entry)
                        } else if candidateDays.isEmpty && promoteIfNoCandidateDay {
                            convSteps[entry.entryKey] = entry.byDay
                            changed = true
                        }
                        // If candidateDays.count > 1: ambiguous multi-day archive; keep unreconciled in targetMap.
                    }
                    for onlyDay in bySingleDay.keys.sorted() {
                        let dayEntries = bySingleDay[onlyDay] ?? []
                        if clampToBase {
                            let existingBase = targetMap[onlyDay] ?? .empty
                            let mergedBucket = mergeEntryBuckets(dayEntries, usePriorPositiveForLegacy: usePriorPositiveForLegacy)
                            let remainingRows = existingBase.usageRows - mergedBucket.usageRows
                            let exceedsMatchingModel = mergedBucket.models.contains { modelKey, stepModel in
                                stepModel.totalTokens > (existingBase.models[modelKey]?.totalTokens ?? 0)
                            }
                            let canMatchSharedStep = dayEntries.count == 1 && !bookedSharedDays.contains(onlyDay)
                            let matchesWholeDay = isDedicatedStepBucket
                                || (canMatchSharedStep && existingBase.usageRows == 1 && Self.bucketsEquivalent(existingBase, mergedBucket))
                            let canTransferWholeDay = matchesWholeDay && existingBase.usageRows > 0
                                && remainingRows <= 0 && dayEntries.allSatisfy(\.hasCompleteCounters)
                            if canTransferWholeDay {
                                targetMap.removeValue(forKey: onlyDay)
                                for entry in dayEntries {
                                    convSteps[entry.entryKey] = entry.byDay
                                }
                                changed = true
                            } else {
                                // shortcut: shared legacy totals have no per-turn identity. Keep unresolved
                                // retry amounts; the number of distinct timestamps is not archive coverage.
                                let wouldOverSubtractSharedBase = (!isDedicatedStepBucket && !canMatchSharedStep)
                                    || remainingRows <= 0 || exceedsMatchingModel
                                    || existingBase.totalTokens < mergedBucket.totalTokens
                                    || (existingBase.totalTokens - mergedBucket.totalTokens) < remainingRows
                                if wouldOverSubtractSharedBase {
                                    for entry in dayEntries where entry.isExplicitZero {
                                        convSteps[entry.entryKey] = entry.byDay
                                        changed = true
                                    }
                                } else {
                                    Self.subtractLegacyBucket(
                                        from: &targetMap,
                                        day: onlyDay,
                                        subtracting: mergedBucket,
                                        clampToBase: false
                                    )
                                    for entry in dayEntries {
                                        convSteps[entry.entryKey] = entry.byDay
                                    }
                                    changed = true
                                }
                            }
                        } else {
                            let ordered = dayEntries.sorted { Self.totalTokens(in: $0.byDay) > Self.totalTokens(in: $1.byDay) }
                            for entry in ordered {
                                let entryBucket = mergeEntryBuckets([entry], usePriorPositiveForLegacy: usePriorPositiveForLegacy)
                                Self.subtractLegacyBucket(
                                    from: &targetMap,
                                    day: onlyDay,
                                    subtracting: entryBucket,
                                    clampToBase: false
                                )
                                convSteps[entry.entryKey] = entry.byDay
                            }
                            changed = true
                        }
                    }
                }

                var entriesByStep: [Int: [AntigravityIndexedTurnEntry]] = [:]
                for rawEntry in scanned.indexedEntries {
                    let cleaned = rawEntry.byDay.filter { !$0.value.models.isEmpty && $0.value.totalTokens > 0 }
                    let cleanedPriorPositive = rawEntry.priorPositiveCompleteByDay?
                        .filter { !$0.value.models.isEmpty && $0.value.totalTokens > 0 }
                    let priorPositive = (cleanedPriorPositive?.isEmpty == false) ? cleanedPriorPositive : nil
                    if !cleaned.isEmpty {
                        entriesByStep[rawEntry.stepIndex, default: []].append(
                            AntigravityIndexedTurnEntry(
                                entryKey: rawEntry.entryKey,
                                stepIndex: rawEntry.stepIndex,
                                createdAt: rawEntry.createdAt,
                                byDay: cleaned,
                                priorPositiveCompleteByDay: priorPositive,
                                dayKey: rawEntry.dayKey,
                                hasCompleteCounters: rawEntry.hasCompleteCounters,
                                hasExplicitModel: rawEntry.hasExplicitModel,
                                modelEvidenceTimestampMs: rawEntry.modelEvidenceTimestampMs,
                                modelKey: rawEntry.modelKey
                            )
                        )
                    } else if rawEntry.isExplicitZero {
                        entriesByStep[rawEntry.stepIndex, default: []].append(
                            AntigravityIndexedTurnEntry(
                                entryKey: rawEntry.entryKey,
                                stepIndex: rawEntry.stepIndex,
                                createdAt: rawEntry.createdAt,
                                byDay: [:],
                                isExplicitZero: true,
                                priorPositiveCompleteByDay: priorPositive,
                                dayKey: rawEntry.dayKey,
                                hasCompleteCounters: rawEntry.hasCompleteCounters,
                                hasExplicitModel: rawEntry.hasExplicitModel,
                                modelEvidenceTimestampMs: rawEntry.modelEvidenceTimestampMs,
                                modelKey: rawEntry.modelKey
                            )
                        )
                    }
                }

                func commitNewEntries(_ newEntries: [AntigravityIndexedTurnEntry], stepKey: String) {
                    guard !newEntries.isEmpty else { return }
                    let preEntries = newEntries.filter { !Self.isStrictlyAfterWatermark($0.createdAt, watermark: watermark) }
                    let postEntries = newEntries.filter { Self.isStrictlyAfterWatermark($0.createdAt, watermark: watermark) }

                    if convLegacyIDs.contains(stepKey) {
                        if !preEntries.isEmpty {
                            resolvePreEntries(
                                preEntries,
                                against: &baseMap,
                                clampToBase: true,
                                promoteIfNoCandidateDay: true,
                                usePriorPositiveForLegacy: true,
                                isDedicatedStepBucket: convLegacyIDs.count == 1
                            )
                        }
                        if !postEntries.isEmpty {
                            for entry in postEntries {
                                convSteps[entry.entryKey] = entry.byDay
                            }
                            changed = true
                        }
                    } else if var legacyPlainDays = convSteps[stepKey] {
                        if !preEntries.isEmpty {
                            resolvePreEntries(
                                preEntries,
                                against: &legacyPlainDays,
                                clampToBase: true,
                                promoteIfNoCandidateDay: true,
                                usePriorPositiveForLegacy: true,
                                isDedicatedStepBucket: true
                            )
                            if legacyPlainDays.isEmpty {
                                convSteps.removeValue(forKey: stepKey)
                            } else {
                                convSteps[stepKey] = legacyPlainDays
                            }
                        }
                        if !postEntries.isEmpty {
                            for entry in postEntries {
                                convSteps[entry.entryKey] = entry.byDay
                            }
                            changed = true
                        }
                    } else if isUnabsorbed {
                        // shortcut: opaque v3/pre-R4 archives lack step IDs, so pre-watermark turns on a single candidate day absorb into baseMap to avoid double-counting real v3->v4 upgrades; post-upgrade turns (> watermark) and new v4 step@tsMs archives are exact.
                        let nonZeroPre = preEntries.filter { !$0.isExplicitZero }
                        let zeroPre = preEntries.filter(\.isExplicitZero)
                        if !nonZeroPre.isEmpty {
                            resolvePreEntries(
                                nonZeroPre,
                                against: &baseMap,
                                clampToBase: false,
                                promoteIfNoCandidateDay: true
                            )
                        }
                        if !zeroPre.isEmpty || !postEntries.isEmpty {
                            for entry in zeroPre + postEntries {
                                convSteps[entry.entryKey] = entry.byDay
                            }
                            changed = true
                        }
                    } else {
                        for entry in newEntries {
                            convSteps[entry.entryKey] = entry.byDay
                        }
                        changed = true
                    }
                    for entry in newEntries where convSteps[entry.entryKey] != nil {
                        if !entry.hasCompleteCounters {
                            if convIncomplete.insert(entry.entryKey).inserted {
                                changed = true
                            }
                            if scanned.isFallback {
                                if convFallbackProvisional.insert(entry.entryKey).inserted {
                                    changed = true
                                }
                            } else if convFallbackProvisional.remove(entry.entryKey) != nil {
                                changed = true
                            }
                        } else if convFallbackProvisional.remove(entry.entryKey) != nil {
                            changed = true
                        }
                        recordConfirmedModel(for: entry)
                    }
                }

                for stepIdx in entriesByStep.keys.sorted() {
                    let stepKey = String(stepIdx)
                    let entries = entriesByStep[stepIdx] ?? []
                    let completeEntries = entries.filter(\.hasCompleteCounters)
                    let incompleteEntries = entries.filter { !$0.hasCompleteCounters }
                    for phaseEntries in [completeEntries, incompleteEntries] where !phaseEntries.isEmpty {
                        var newEntries: [AntigravityIndexedTurnEntry] = []
                        for entry in phaseEntries {
                            if let existingDays = convSteps[entry.entryKey] {
                                let blockedByPrimaryAuthority = scanned.isFallback && convPrimaryConfirmed.contains(entry.entryKey)
                                if blockedByPrimaryAuthority || !entry.hasCompleteCounters {
                                    let canUpdateProvisionalModel = !scanned.isFallback || (!blockedByPrimaryAuthority && convFallbackProvisional.contains(entry.entryKey))
                                    if !scanned.isFallback, convFallbackProvisional.remove(entry.entryKey) != nil {
                                        changed = true
                                    }
                                    let targetDay = entry.dayKey.isEmpty ? (entry.byDay.keys.sorted().first ?? "") : entry.dayKey
                                    var updatedDays = Self.rebucketDayMap(existingDays, to: targetDay)
                                    if canUpdateProvisionalModel,
                                       !entry.hasCompleteCounters,
                                       convIncomplete.contains(entry.entryKey),
                                       !entry.modelKey.isEmpty,
                                       canOverwriteConfirmedModel(
                                           incomingTsMs: entry.modelEvidenceTimestampMs,
                                           existingTsMs: convConfirmedModelTimestamps[entry.entryKey]
                                       ),
                                       recordConfirmedModel(for: entry, fallbackDays: existingDays) {
                                        updatedDays = Self.preservingModel(in: updatedDays, modelKey: entry.modelKey)
                                    }
                                    if !Self.differingDays(existingDays, updatedDays).isEmpty {
                                        convSteps[entry.entryKey] = updatedDays
                                        changed = true
                                    }
                                } else {
                                    let wasIncomplete = convIncomplete.remove(entry.entryKey) != nil
                                    if wasIncomplete {
                                        changed = true
                                    }
                                    if convFallbackProvisional.remove(entry.entryKey) != nil {
                                        changed = true
                                    }
                                    let acceptedIncomingModel = recordConfirmedModel(for: entry, fallbackDays: existingDays)
                                    if entry.isExplicitZero && wasIncomplete && !entry.hadPositiveComplete {
                                        // Replacing a provisional incomplete entry with DONE 0/0/0 drops the provisional row
                                        // without booking an accepted zero that would falsely retire a valid SQLite checkpoint.
                                        convSteps.removeValue(forKey: entry.entryKey)
                                        changed = true
                                    } else {
                                        let candidateDays: [String: CodexAggregateBucket]
                                        if entry.isExplicitZero {
                                            candidateDays = [:]
                                        } else if acceptedIncomingModel {
                                            candidateDays = entry.byDay
                                        } else {
                                            let preservedModel = convConfirmedModels[entry.entryKey] ?? Self.dominantModelKey(in: existingDays)
                                            candidateDays = Self.preservingModel(in: entry.byDay, modelKey: preservedModel)
                                        }
                                        if !Self.differingDays(existingDays, candidateDays).isEmpty {
                                            convSteps[entry.entryKey] = candidateDays
                                            changed = true
                                        }
                                    }
                                }
                            } else if entry.isExplicitZero {
                                if !(scanned.isFallback && convPrimaryConfirmed.contains(entry.entryKey)) {
                                    if convIncomplete.remove(entry.entryKey) != nil {
                                        changed = true
                                    }
                                    if convFallbackProvisional.remove(entry.entryKey) != nil {
                                        changed = true
                                    }
                                    recordConfirmedModel(for: entry)
                                    if entry.hadPositiveComplete {
                                        newEntries.append(entry)
                                    }
                                }
                            } else {
                                if convPrimaryConfirmed.contains(entry.entryKey) && (scanned.isFallback || !entry.hasCompleteCounters) {
                                    continue
                                }
                                if !entry.hasCompleteCounters && stepHasActiveCheckpoint(stepIdx) {
                                    continue
                                }
                                if let savedModel = convConfirmedModels[entry.entryKey],
                                   !canOverwriteConfirmedModel(
                                       incomingTsMs: entry.modelEvidenceTimestampMs,
                                       existingTsMs: convConfirmedModelTimestamps[entry.entryKey]
                                   ) {
                                    newEntries.append(
                                        AntigravityIndexedTurnEntry(
                                            entryKey: entry.entryKey,
                                            stepIndex: entry.stepIndex,
                                            createdAt: entry.createdAt,
                                            byDay: Self.preservingModel(in: entry.byDay, modelKey: savedModel),
                                            priorPositiveCompleteByDay: entry.priorPositiveCompleteByDay,
                                            dayKey: entry.dayKey,
                                            hasCompleteCounters: entry.hasCompleteCounters,
                                            hasExplicitModel: entry.hasExplicitModel,
                                            modelEvidenceTimestampMs: entry.modelEvidenceTimestampMs,
                                            modelKey: entry.modelKey
                                        )
                                    )
                                } else {
                                    newEntries.append(entry)
                                }
                            }
                        }
                        commitNewEntries(newEntries, stepKey: stepKey)
                    }
                }

                if !scanned.isFallback {
                    for entries in entriesByStep.values {
                        for entry in entries where entry.hasCompleteCounters && (convSteps[entry.entryKey] != nil || entry.isExplicitZero) {
                            if convPrimaryConfirmed.insert(entry.entryKey).inserted {
                                changed = true
                            }
                        }
                    }
                }

                if convIncomplete.isEmpty {
                    incompleteSteps.removeValue(forKey: convKey)
                } else {
                    incompleteSteps[convKey] = convIncomplete
                }
                if convFallbackProvisional.isEmpty {
                    fallbackProvisional.removeValue(forKey: convKey)
                } else {
                    fallbackProvisional[convKey] = convFallbackProvisional
                }
                if convConfirmedModels.isEmpty {
                    confirmedModels.removeValue(forKey: convKey)
                } else {
                    confirmedModels[convKey] = convConfirmedModels
                }
                if convConfirmedModelTimestamps.isEmpty {
                    confirmedModelTimestamps.removeValue(forKey: convKey)
                } else {
                    confirmedModelTimestamps[convKey] = convConfirmedModelTimestamps
                }

                if baseMap.isEmpty {
                    let coveredStepKeys = Set(convSteps.keys.map(Self.stepIndexKey(from:)))
                    if !convLegacyIDs.isDisjoint(with: coveredStepKeys) {
                        convLegacyIDs.subtract(coveredStepKeys)
                        changed = true
                    }
                    if isUnabsorbed {
                        unabsorbedFiles.remove(filePath)
                        opaqueConvKeys.remove(convKey)
                        changed = true
                    }
                }

                if convLegacyIDs.isEmpty {
                    legacyAccepted.removeValue(forKey: convKey)
                } else {
                    legacyAccepted[convKey] = convLegacyIDs
                }
                if convPrimaryConfirmed.isEmpty {
                    primaryConfirmed.removeValue(forKey: convKey)
                } else {
                    primaryConfirmed[convKey] = convPrimaryConfirmed
                }

                if !scanned.unindexedByDay.isEmpty {
                    if convSteps.isEmpty && !isUnabsorbed && !opaqueConvKeys.contains(convKey) {
                        if Self.mergeStepDayMap(into: &baseMap, from: scanned.unindexedByDay) {
                            changed = true
                        }
                    } else if !Self.mergePositiveDayMap(into: &baseMap, from: scanned.unindexedByDay).isEmpty {
                        changed = true
                    }
                }

                if baseMap.isEmpty {
                    transcriptBaseDays.removeValue(forKey: filePath)
                } else {
                    transcriptBaseDays[filePath] = baseMap
                }
                if convSteps.isEmpty {
                    transcriptSteps.removeValue(forKey: convKey)
                } else {
                    transcriptSteps[convKey] = convSteps
                }

                let combinedFileMap = Self.combineDayMaps((baseMap.isEmpty ? [] : [baseMap]) + Array(convSteps.values))
                let oldFileMap = trackedFiles[filePath] ?? [:]
                let diffDays = Self.differingDays(oldFileMap, combinedFileMap)
                if !diffDays.isEmpty || (trackedFiles[filePath] == nil && !combinedFileMap.isEmpty) {
                    if combinedFileMap.isEmpty {
                        trackedFiles.removeValue(forKey: filePath)
                    } else {
                        trackedFiles[filePath] = combinedFileMap
                    }
                    changedDays.formUnion(diffDays)
                    changed = true
                }
            }

            // Pass 2: reconcile checkpoints across open DBs, persisted checkpoint steps, and legacy checkpoint bases.
            let allCheckpointConvKeys = Set(checkpointUpdatesByConvKey.keys)
                .union(checkpointSteps.keys)
                .union(checkpointBaseDays.keys)
            for convKey in allCheckpointConvKeys.sorted() {
                let storageKey = Self.checkpointKeyPrefix + convKey
                let convIncomplete = incompleteSteps[convKey] ?? []
                var accepted = Set(
                    (transcriptSteps[convKey] ?? [:]).keys
                        .filter { !convIncomplete.contains($0) }
                        .map(Self.stepIndexKey(from:))
                )
                if let extraAccepted = legacyAccepted[convKey] {
                    accepted.formUnion(extraAccepted)
                }
                let oldFileMap = trackedFiles[storageKey] ?? [:]
                var baseMap = checkpointBaseDays[convKey] ?? [:]
                var persistedSteps = checkpointSteps[convKey] ?? [:]
                for accKey in accepted where persistedSteps.removeValue(forKey: accKey) != nil {
                    changed = true
                }

                if let update = checkpointUpdatesByConvKey[convKey] {
                    var filteredIncoming: [String: [String: CodexAggregateBucket]] = [:]
                    for (stepIdx, dayMap) in update.stepsByIndex {
                        let stepKey = String(stepIdx)
                        guard !accepted.contains(stepKey) else { continue }
                        let cleaned = dayMap.filter { !$0.value.models.isEmpty && $0.value.totalTokens > 0 }
                        if !cleaned.isEmpty {
                            filteredIncoming[stepKey] = cleaned
                        }
                    }

                    if opaqueConvKeys.contains(convKey) {
                        var preWatermarkSteps: [String: [String: CodexAggregateBucket]] = [:]
                        var eligibleSteps: [String: [String: CodexAggregateBucket]] = [:]
                        for (stepKey, dayMap) in filteredIncoming {
                            if persistedSteps[stepKey] != nil {
                                eligibleSteps[stepKey] = dayMap
                            } else if let stepIdx = Int(stepKey), isPostWatermark(stepIdx, in: update) {
                                eligibleSteps[stepKey] = dayMap
                            } else {
                                preWatermarkSteps[stepKey] = dayMap
                            }
                        }

                        if update.isAuthoritative {
                            if preWatermarkSteps.isEmpty {
                                baseMap = [:]
                            }
                            persistedSteps = eligibleSteps
                        } else {
                            for (stepKey, incomingDays) in eligibleSteps {
                                var existingStepDays = persistedSteps[stepKey] ?? [:]
                                if Self.mergeStepDayMap(into: &existingStepDays, from: incomingDays) {
                                    persistedSteps[stepKey] = existingStepDays
                                    changed = true
                                }
                            }
                        }
                    } else if update.isAuthoritative {
                        baseMap = [:]
                        persistedSteps = filteredIncoming
                    } else {
                        // Unreadable/partial DB: NEVER wipe legacy checkpointBaseDays; update only post-watermark/step entries.
                        for (stepKey, incomingDays) in filteredIncoming {
                            let stepIdx = Int(stepKey) ?? Int.min
                            if baseMap.isEmpty || persistedSteps[stepKey] != nil || isPostWatermark(stepIdx, in: update) {
                                var existingStepDays = persistedSteps[stepKey] ?? [:]
                                if Self.mergeStepDayMap(into: &existingStepDays, from: incomingDays) {
                                    persistedSteps[stepKey] = existingStepDays
                                    changed = true
                                }
                            }
                        }
                    }
                }
                // If update == nil (DB absent/deleted): keep baseMap & remaining persistedSteps untouched (accepted already pruned).

                if baseMap.isEmpty {
                    checkpointBaseDays.removeValue(forKey: convKey)
                } else {
                    checkpointBaseDays[convKey] = baseMap
                }
                if persistedSteps.isEmpty {
                    checkpointSteps.removeValue(forKey: convKey)
                } else {
                    checkpointSteps[convKey] = persistedSteps
                }

                let activeCheckpointSteps = Set(persistedSteps.compactMap { stepKey, dayMap in
                    dayMap.values.contains { !$0.models.isEmpty && $0.totalTokens > 0 } ? stepKey : nil
                })
                if !activeCheckpointSteps.isEmpty,
                   var convSteps = transcriptSteps[convKey],
                   var convInc = incompleteSteps[convKey],
                   !convInc.isEmpty {
                    let evictedKeys = convInc.filter { activeCheckpointSteps.contains(Self.stepIndexKey(from: $0)) }
                    if !evictedKeys.isEmpty {
                        for k in evictedKeys {
                            convSteps.removeValue(forKey: k)
                            convInc.remove(k)
                        }
                        if var convFallback = fallbackProvisional[convKey] {
                            convFallback.subtract(evictedKeys)
                            if convFallback.isEmpty {
                                fallbackProvisional.removeValue(forKey: convKey)
                            } else {
                                fallbackProvisional[convKey] = convFallback
                            }
                        }
                        if convSteps.isEmpty {
                            transcriptSteps.removeValue(forKey: convKey)
                        } else {
                            transcriptSteps[convKey] = convSteps
                        }
                        if convInc.isEmpty {
                            incompleteSteps.removeValue(forKey: convKey)
                        } else {
                            incompleteSteps[convKey] = convInc
                        }
                        let matchingPaths = Set(trackedFiles.keys)
                            .union(transcriptBaseDays.keys)
                            .filter { path in
                                path != Self.legacyPreservedKey
                                    && !path.hasPrefix(Self.checkpointKeyPrefix)
                                    && Self.conversationKeyOrSuffix(fromTranscriptPath: path, homeDirectory: homeDirectory) == convKey
                            }
                            .sorted()
                        for filePath in matchingPaths {
                            let baseMap = transcriptBaseDays[filePath] ?? [:]
                            let combinedFileMap = Self.combineDayMaps((baseMap.isEmpty ? [] : [baseMap]) + Array(convSteps.values))
                            let oldTranscriptMap = trackedFiles[filePath] ?? [:]
                            let txDiff = Self.differingDays(oldTranscriptMap, combinedFileMap)
                            if !txDiff.isEmpty || (trackedFiles[filePath] != nil && combinedFileMap.isEmpty) {
                                if combinedFileMap.isEmpty {
                                    trackedFiles.removeValue(forKey: filePath)
                                } else {
                                    trackedFiles[filePath] = combinedFileMap
                                }
                                changedDays.formUnion(txDiff)
                                changed = true
                            }
                        }
                        changed = true
                    }
                }

                let newFileMap = Self.combineDayMaps((baseMap.isEmpty ? [] : [baseMap]) + Array(persistedSteps.values))
                let diffDays = Self.differingDays(oldFileMap, newFileMap)
                if !diffDays.isEmpty || (trackedFiles[storageKey] == nil && !newFileMap.isEmpty) || (trackedFiles[storageKey] != nil && newFileMap.isEmpty) {
                    if newFileMap.isEmpty {
                        trackedFiles.removeValue(forKey: storageKey)
                    } else {
                        trackedFiles[storageKey] = newFileMap
                    }
                    changedDays.formUnion(diffDays)
                    changed = true
                }
            }

            if completedFullHistory {
                archive.days = Self.rebuildAllDays(from: trackedFiles)
                changed = true
            } else {
                for day in changedDays {
                    if let rebuilt = Self.rebuildDayBucket(day: day, from: trackedFiles) {
                        archive.days[day] = rebuilt
                    } else {
                        archive.days.removeValue(forKey: day)
                    }
                }
            }
            archive.fileDays = trackedFiles
            archive.transcriptSteps = transcriptSteps
            archive.checkpointSteps = checkpointSteps
            archive.transcriptBaseDays = transcriptBaseDays
            archive.checkpointBaseDays = checkpointBaseDays
            archive.legacyUnabsorbedTranscriptFiles = unabsorbedFiles.isEmpty ? nil : unabsorbedFiles.sorted()
            archive.legacyOpaqueTranscriptConvKeys = opaqueConvKeys.isEmpty ? nil : opaqueConvKeys.sorted()
            let hasRemainingLegacyState = !opaqueConvKeys.isEmpty
                || !checkpointBaseDays.isEmpty
                || !unabsorbedFiles.isEmpty
                || !legacyAccepted.isEmpty
                || transcriptSteps.values.contains { $0.keys.contains { !$0.contains("@") } }
            archive.legacyCheckpointWatermarkAt = hasRemainingLegacyState ? archive.legacyCheckpointWatermarkAt : nil
            var encodedLegacyAccepted: [String: [Int]] = [:]
            for (convKey, keySet) in legacyAccepted {
                let ints = keySet.compactMap(Int.init).sorted()
                if !ints.isEmpty { encodedLegacyAccepted[convKey] = ints }
            }
            archive.acceptedTranscriptStepIndices = encodedLegacyAccepted.isEmpty ? nil : encodedLegacyAccepted
            let encodedPrimaryConfirmed = primaryConfirmed.compactMapValues { $0.isEmpty ? nil : $0.sorted() }
            archive.primaryConfirmedTranscriptStepKeys = encodedPrimaryConfirmed.isEmpty ? nil : encodedPrimaryConfirmed
            let encodedIncomplete = incompleteSteps.compactMapValues { $0.isEmpty ? nil : $0.sorted() }
            archive.incompleteTranscriptStepKeys = encodedIncomplete.isEmpty ? nil : encodedIncomplete
            let encodedFallbackProvisional = fallbackProvisional.compactMapValues { $0.isEmpty ? nil : $0.sorted() }
            archive.fallbackProvisionalTranscriptStepKeys = encodedFallbackProvisional.isEmpty ? nil : encodedFallbackProvisional
            let encodedConfirmedModels = confirmedModels.compactMapValues { $0.isEmpty ? nil : $0 }
            archive.confirmedTranscriptStepModels = encodedConfirmedModels.isEmpty ? nil : encodedConfirmedModels
            let encodedConfirmedModelTimestamps = confirmedModelTimestamps.compactMapValues { $0.isEmpty ? nil : $0 }
            archive.confirmedTranscriptStepModelTimestampsMs = encodedConfirmedModelTimestamps.isEmpty ? nil : encodedConfirmedModelTimestamps
        } else {
            for (day, bucket) in computed where !bucket.models.isEmpty {
                if day == todayKey {
                    archive.days[day] = bucket
                    changed = true
                } else if completedFullHistory {
                    if let existing = archive.days[day], bucket.totalTokens < existing.totalTokens {
                        // Preserve unrepresented historical tokens from purged transcripts during v1 -> v2 migration
                        let merged = Self.mergingPreservedRemainder(existing: existing, rescanned: bucket)
                        archive.days[day] = merged
                    } else {
                        archive.days[day] = bucket
                    }
                    changed = true
                } else if archive.days[day] == nil {
                    archive.days[day] = bucket
                    changed = true
                }
            }
            if let scannedByFile, !scannedByFile.isEmpty {
                archive.fileDays = Self.canonicalizeFileDays(scannedByFile)
                changed = true
            }
        }

        let usedPerStepLedger = scannedByFile != nil && (completedFullHistory || archive.fileDays != nil)
        if !usedPerStepLedger,
           computed[todayKey]?.models.isEmpty != false,
           archive.days.removeValue(forKey: todayKey) != nil {
            changed = true
        }

        if completedFullHistory, archive.fullHistoryImportedAt == nil {
            archive.fullHistoryImportedAt = SharedFormatters.iso8601String(from: Date())
            changed = true
        }

        var nextRetries = Set(archive.pendingCheckpointRetryKeys ?? [])
        nextRetries.subtract(checkpointResolvedRetryKeys)
        if let checkpointDiscoveredConvKeys {
            for pendingKey in alwaysIncludedRetryKeys where !checkpointDiscoveredConvKeys.contains(pendingKey) {
                nextRetries.remove(pendingKey)
            }
        }
        nextRetries.formUnion(checkpointFailedRetryKeys)
        let sortedRetries: [String]? = nextRetries.isEmpty ? nil : nextRetries.sorted()
        if archive.pendingCheckpointRetryKeys != sortedRetries {
            archive.pendingCheckpointRetryKeys = sortedRetries
            changed = true
        }

        if !changed && Self.archiveProvenanceChanged(before: initialArchive, after: archive) {
            changed = true
        }

        if changed || wasDirty {
            archive.updatedAt = SharedFormatters.iso8601String(from: Date())
            archives[homeDirectory] = archive
            if save(homeDirectory, archive) {
                dirtyHomes.remove(homeDirectory)
            } else {
                dirtyHomes.insert(homeDirectory)
            }
        } else {
            archives[homeDirectory] = archive
        }
        return archive.days
    }

    private static func isStrictlyAfterWatermark(
        _ date: Date,
        watermark: (date: Date, hasFractional: Bool)?
    ) -> Bool {
        guard let watermark else { return false }
        if watermark.hasFractional {
            return date > watermark.date
        }
        // Whole-second ISO-8601 watermark truncates [T, T+1s); require >= T+1s to avoid same-second false positives.
        return date >= watermark.date.addingTimeInterval(1.0)
    }

    private static func stepIndexKey(from entryKey: String) -> String {
        if let atIdx = entryKey.firstIndex(of: "@") {
            return String(entryKey[..<atIdx])
        }
        return entryKey
    }

    private static func normalizeLegacyEntryKey(_ rawKey: String) -> String {
        guard rawKey.contains("@"), let pipeIdx = rawKey.firstIndex(of: "|") else {
            return rawKey
        }
        return String(rawKey[..<pipeIdx])
    }

    private static func normalizeTranscriptStepKeys(
        _ raw: [String: [String: [String: CodexAggregateBucket]]]
    ) -> (
        normalized: [String: [String: [String: CodexAggregateBucket]]],
        didNormalize: Bool,
        droppedByConv: [String: [String: CodexAggregateBucket]],
        rawCombinedByConv: [String: [String: CodexAggregateBucket]]
    ) {
        var out: [String: [String: [String: CodexAggregateBucket]]] = [:]
        var didNormalize = false
        var droppedByConv: [String: [String: CodexAggregateBucket]] = [:]
        var rawCombinedByConv: [String: [String: CodexAggregateBucket]] = [:]
        for (convKey, stepMap) in raw {
            var normMap: [String: [String: CodexAggregateBucket]] = [:]
            var chosenRawKey: [String: String] = [:]
            var droppedDayMaps: [[String: CodexAggregateBucket]] = []
            for rawKey in stepMap.keys.sorted() {
                let dayMap = stepMap[rawKey] ?? [:]
                let normKey = normalizeLegacyEntryKey(rawKey)
                if normKey != rawKey { didNormalize = true }
                if let existing = normMap[normKey] {
                    didNormalize = true
                    let existingRaw = chosenRawKey[normKey] ?? normKey
                    let existingIsCanonical = existingRaw == normKey
                    let incomingIsCanonical = rawKey == normKey
                    let shouldReplace: Bool
                    if incomingIsCanonical != existingIsCanonical {
                        shouldReplace = incomingIsCanonical
                    } else {
                        shouldReplace = totalTokens(in: dayMap) > totalTokens(in: existing)
                    }
                    if shouldReplace {
                        droppedDayMaps.append(existing)
                        normMap[normKey] = dayMap
                        chosenRawKey[normKey] = rawKey
                    } else {
                        droppedDayMaps.append(dayMap)
                    }
                } else {
                    normMap[normKey] = dayMap
                    chosenRawKey[normKey] = rawKey
                }
            }
            if !normMap.isEmpty {
                out[convKey] = normMap
            }
            if !droppedDayMaps.isEmpty {
                let droppedCombined = combineDayMaps(droppedDayMaps)
                if !droppedCombined.isEmpty {
                    droppedByConv[convKey] = droppedCombined
                    rawCombinedByConv[convKey] = combineDayMaps(Array(stepMap.values))
                }
            }
        }
        return (out, didNormalize, droppedByConv, rawCombinedByConv)
    }

    private static func conversationKeyOrSuffix(fromTranscriptPath filePath: String, homeDirectory: String) -> String? {
        if let direct = AntigravityCostProvider.conversationKey(fromTranscriptPath: filePath, homeDirectory: homeDirectory) {
            return direct
        }
        let markers: [(tag: String, marker: String)] = [
            ("desktop", "/.gemini/antigravity/brain/"),
            ("cli", "/.gemini/antigravity-cli/brain/")
        ]
        for (tag, marker) in markers {
            guard let range = filePath.range(of: marker) else { continue }
            let rel = filePath[range.upperBound...]
            if let convId = rel.split(separator: "/", maxSplits: 1).first, !convId.isEmpty {
                return "\(tag):\(convId)"
            }
        }
        return nil
    }

    /// All calendar days a UTC instant can map to across valid Earth timezones (UTC-12:00 .. UTC+14:00).
    private static func possibleDayKeys(for date: Date) -> [String] {
        let offsets = [-12 * 3600, 0, 14 * 3600]
        var seen = Set<String>()
        var out: [String] = []
        for offset in offsets {
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = TimeZone(secondsFromGMT: offset) ?? .current
            let comps = cal.dateComponents([.year, .month, .day], from: date)
            let key = String(format: "%04d-%02d-%02d", comps.year ?? 1970, comps.month ?? 1, comps.day ?? 1)
            if seen.insert(key).inserted {
                out.append(key)
            }
        }
        return out
    }

    private static func subtractLegacyBucket(
        from baseMap: inout [String: CodexAggregateBucket],
        day targetDay: String,
        subtracting stepBucket: CodexAggregateBucket,
        clampToBase: Bool
    ) {
        guard !stepBucket.models.isEmpty, stepBucket.totalTokens > 0,
              let existingBase = baseMap[targetDay] else {
            return
        }
        if existingBase.totalTokens >= stepBucket.totalTokens {
            if let reduced = subtractLegacyStep(from: existingBase, subtracting: stepBucket) {
                baseMap[targetDay] = reduced
            } else {
                baseMap.removeValue(forKey: targetDay)
            }
        } else if clampToBase {
            baseMap.removeValue(forKey: targetDay)
        }
    }

    private static func totalTokens(in dayMap: [String: CodexAggregateBucket]) -> Int {
        dayMap.values.reduce(0) { CodexAggregateBucket.saturatingAdd($0, $1.totalTokens) }
    }

    private static func mergeStepDayMap(
        into existing: inout [String: CodexAggregateBucket],
        from incoming: [String: CodexAggregateBucket]
    ) -> Bool {
        let cleaned = incoming.filter { !$0.value.models.isEmpty && $0.value.totalTokens > 0 }
        guard !cleaned.isEmpty else { return false }
        let oldTotal = totalTokens(in: existing)
        let newTotal = totalTokens(in: cleaned)
        guard newTotal >= oldTotal else { return false }
        guard !differingDays(existing, cleaned).isEmpty else { return false }
        existing = cleaned
        return true
    }

    private static func fileDayMapsEquivalent(
        _ lhs: [String: [String: CodexAggregateBucket]]?,
        _ rhs: [String: [String: CodexAggregateBucket]]?
    ) -> Bool {
        let l = lhs ?? [:]
        let r = rhs ?? [:]
        guard Set(l.keys) == Set(r.keys) else { return false }
        for key in l.keys where !differingDays(l[key] ?? [:], r[key] ?? [:]).isEmpty {
            return false
        }
        return true
    }

    private static func nestedStepMapsEquivalent(
        _ lhs: [String: [String: [String: CodexAggregateBucket]]]?,
        _ rhs: [String: [String: [String: CodexAggregateBucket]]]?
    ) -> Bool {
        let l = lhs ?? [:]
        let r = rhs ?? [:]
        guard Set(l.keys) == Set(r.keys) else { return false }
        for key in l.keys where !fileDayMapsEquivalent(l[key], r[key]) {
            return false
        }
        return true
    }

    private static func archiveProvenanceChanged(
        before: AntigravityUsageArchive,
        after: AntigravityUsageArchive
    ) -> Bool {
        (before.legacyUnabsorbedTranscriptFiles ?? []) != (after.legacyUnabsorbedTranscriptFiles ?? [])
            || (before.legacyOpaqueTranscriptConvKeys ?? []) != (after.legacyOpaqueTranscriptConvKeys ?? [])
            || before.legacyCheckpointWatermarkAt != after.legacyCheckpointWatermarkAt
            || (before.acceptedTranscriptStepIndices ?? [:]) != (after.acceptedTranscriptStepIndices ?? [:])
            || (before.primaryConfirmedTranscriptStepKeys ?? [:]) != (after.primaryConfirmedTranscriptStepKeys ?? [:])
            || (before.incompleteTranscriptStepKeys ?? [:]) != (after.incompleteTranscriptStepKeys ?? [:])
            || (before.fallbackProvisionalTranscriptStepKeys ?? [:]) != (after.fallbackProvisionalTranscriptStepKeys ?? [:])
            || (before.confirmedTranscriptStepModels ?? [:]) != (after.confirmedTranscriptStepModels ?? [:])
            || (before.confirmedTranscriptStepModelTimestampsMs ?? [:]) != (after.confirmedTranscriptStepModelTimestampsMs ?? [:])
            || !nestedStepMapsEquivalent(before.transcriptSteps, after.transcriptSteps)
            || !nestedStepMapsEquivalent(before.checkpointSteps, after.checkpointSteps)
            || !fileDayMapsEquivalent(before.transcriptBaseDays, after.transcriptBaseDays)
            || !fileDayMapsEquivalent(before.checkpointBaseDays, after.checkpointBaseDays)
            || !fileDayMapsEquivalent(before.fileDays, after.fileDays)
            || !differingDays(before.days, after.days).isEmpty
    }

    @discardableResult
    private static func mergePositiveDayMap(
        into target: inout [String: CodexAggregateBucket],
        from incoming: [String: CodexAggregateBucket]
    ) -> Set<String> {
        var diffDays = Set<String>()
        for (day, newBucket) in incoming where !newBucket.models.isEmpty && newBucket.totalTokens > 0 {
            let oldBucket = target[day] ?? .empty
            guard newBucket.totalTokens > oldBucket.totalTokens else { continue }
            let delta = positiveDelta(from: oldBucket, to: newBucket)
            guard delta.totalTokens > 0 else { continue }
            var merged = oldBucket
            merged.merge(delta)
            target[day] = merged
            diffDays.insert(day)
        }
        return diffDays
    }

    private static func combineDayMaps(_ maps: [[String: CodexAggregateBucket]]) -> [String: CodexAggregateBucket] {
        var combined: [String: CodexAggregateBucket] = [:]
        for map in maps {
            for (day, bucket) in map where !bucket.models.isEmpty && bucket.totalTokens > 0 {
                combined[day, default: .empty].merge(bucket)
            }
        }
        return combined.filter { !$0.value.models.isEmpty && $0.value.totalTokens > 0 }
    }

    private static func rebucketDayMap(
        _ existingDays: [String: CodexAggregateBucket],
        to targetDay: String
    ) -> [String: CodexAggregateBucket] {
        guard !targetDay.isEmpty else { return existingDays }
        var merged = CodexAggregateBucket.empty
        for bucket in existingDays.values where !bucket.models.isEmpty && bucket.totalTokens > 0 {
            merged.merge(bucket)
        }
        guard !merged.models.isEmpty && merged.totalTokens > 0 else { return [:] }
        return [targetDay: merged]
    }

    private static func dominantModelKey(in dayMap: [String: CodexAggregateBucket]) -> String? {
        dayMap.values
            .flatMap { $0.models.values }
            .max(by: { $0.totalTokens < $1.totalTokens })?.model
    }

    private static func preservingModel(
        in incoming: [String: CodexAggregateBucket],
        modelKey: String?
    ) -> [String: CodexAggregateBucket] {
        guard let existingModelKey = modelKey, !existingModelKey.isEmpty else {
            return incoming
        }
        var remapped: [String: CodexAggregateBucket] = [:]
        for (day, bucket) in incoming where !bucket.models.isEmpty && bucket.totalTokens > 0 {
            var m = CodexModelAggregate(model: existingModelKey)
            for src in bucket.models.values {
                m.totalTokens = CodexAggregateBucket.saturatingAdd(m.totalTokens, src.totalTokens)
                m.inputTokens = CodexAggregateBucket.saturatingAdd(m.inputTokens, src.inputTokens)
                m.outputTokens = CodexAggregateBucket.saturatingAdd(m.outputTokens, src.outputTokens)
                m.cacheReadTokens = CodexAggregateBucket.saturatingAdd(m.cacheReadTokens, src.cacheReadTokens)
                m.cacheCreateTokens = CodexAggregateBucket.saturatingAdd(m.cacheCreateTokens, src.cacheCreateTokens)
            }
            m.estimatedCostUsd = 0
            remapped[day] = CodexAggregateBucket(
                usageRows: bucket.usageRows,
                totalTokens: bucket.totalTokens,
                estimatedCostUsd: 0,
                models: [existingModelKey: m]
            )
        }
        return remapped
    }

    private static func differingDays(
        _ lhs: [String: CodexAggregateBucket],
        _ rhs: [String: CodexAggregateBucket]
    ) -> Set<String> {
        var diff = Set<String>()
        for day in Set(lhs.keys).union(rhs.keys) where !bucketsEquivalent(lhs[day], rhs[day]) {
            diff.insert(day)
        }
        return diff
    }

    private static func subtractLegacyStep(
        from base: CodexAggregateBucket,
        subtracting step: CodexAggregateBucket
    ) -> CodexAggregateBucket? {
        guard base.totalTokens >= step.totalTokens, step.totalTokens > 0 else { return base }
        var remainingModels = base.models
        var unmatchedTokens = step.totalTokens

        for (modelKey, stepModel) in step.models {
            guard var baseModel = remainingModels[modelKey], baseModel.totalTokens > 0 else { continue }
            let deductTotal = min(baseModel.totalTokens, stepModel.totalTokens)
            baseModel.inputTokens = max(0, baseModel.inputTokens - min(baseModel.inputTokens, stepModel.inputTokens))
            baseModel.outputTokens = max(0, baseModel.outputTokens - min(baseModel.outputTokens, stepModel.outputTokens))
            baseModel.cacheReadTokens = max(0, baseModel.cacheReadTokens - min(baseModel.cacheReadTokens, stepModel.cacheReadTokens))
            baseModel.cacheCreateTokens = max(0, baseModel.cacheCreateTokens - min(baseModel.cacheCreateTokens, stepModel.cacheCreateTokens))
            baseModel.totalTokens -= deductTotal
            unmatchedTokens -= deductTotal
            if baseModel.totalTokens > 0 {
                remainingModels[modelKey] = baseModel
            } else {
                remainingModels.removeValue(forKey: modelKey)
            }
        }

        if unmatchedTokens > 0 {
            for modelKey in remainingModels.keys.sorted(by: {
                (remainingModels[$0]?.totalTokens ?? 0) > (remainingModels[$1]?.totalTokens ?? 0)
            }) {
                guard unmatchedTokens > 0, var baseModel = remainingModels[modelKey] else { break }
                let take = min(baseModel.totalTokens, unmatchedTokens)
                baseModel.totalTokens -= take
                unmatchedTokens -= take
                // Proportionally trim sub-counters when legacy model name wasn't matched.
                var rem = take
                let dIn = min(baseModel.inputTokens, rem); baseModel.inputTokens -= dIn; rem -= dIn
                let dOut = min(baseModel.outputTokens, rem); baseModel.outputTokens -= dOut; rem -= dOut
                let dRead = min(baseModel.cacheReadTokens, rem); baseModel.cacheReadTokens -= dRead; rem -= dRead
                let dCreate = min(baseModel.cacheCreateTokens, rem); baseModel.cacheCreateTokens -= dCreate
                if baseModel.totalTokens > 0 {
                    remainingModels[modelKey] = baseModel
                } else {
                    remainingModels.removeValue(forKey: modelKey)
                }
            }
        }

        let total = base.totalTokens - step.totalTokens
        guard total > 0, !remainingModels.isEmpty else { return nil }
        let rows = max(0, base.usageRows - step.usageRows)
        return CodexAggregateBucket(
            usageRows: rows,
            totalTokens: total,
            estimatedCostUsd: 0,
            models: remainingModels
        )
    }

    private static func isCLITranscriptKey(_ key: String, homeDirectory: String) -> Bool {
        let rawCLIRoot = (homeDirectory as NSString).appendingPathComponent(".gemini/antigravity-cli/")
        let resolvedHome = URL(fileURLWithPath: homeDirectory, isDirectory: true).resolvingSymlinksInPath().path
        let resolvedCLIRoot = (resolvedHome as NSString).appendingPathComponent(".gemini/antigravity-cli/")
        let resolvedKey = URL(fileURLWithPath: key).resolvingSymlinksInPath().path
        return key.hasPrefix(rawCLIRoot)
            || key.hasPrefix(resolvedCLIRoot)
            || resolvedKey.hasPrefix(resolvedCLIRoot)
            || key.contains("/.gemini/antigravity-cli/")
    }

    private static func positiveDelta(from old: CodexAggregateBucket, to new: CodexAggregateBucket) -> CodexAggregateBucket {
        guard old.totalTokens > 0 else { return new }
        var delta = CodexAggregateBucket.empty
        for (modelKey, newModel) in new.models {
            let oldModel = old.models[modelKey]
            let oldIn = oldModel?.inputTokens ?? 0
            let oldOut = oldModel?.outputTokens ?? 0
            let oldRead = oldModel?.cacheReadTokens ?? 0
            let oldCreate = oldModel?.cacheCreateTokens ?? 0
            let oldTotal = oldModel?.totalTokens ?? 0
            let dIn = newModel.inputTokens > oldIn ? (newModel.inputTokens - oldIn) : 0
            let dOut = newModel.outputTokens > oldOut ? (newModel.outputTokens - oldOut) : 0
            let dRead = newModel.cacheReadTokens > oldRead ? (newModel.cacheReadTokens - oldRead) : 0
            let dCreate = newModel.cacheCreateTokens > oldCreate ? (newModel.cacheCreateTokens - oldCreate) : 0
            let dTotal = newModel.totalTokens > oldTotal ? (newModel.totalTokens - oldTotal) : 0
            guard dTotal > 0 else { continue }
            let m = CodexModelAggregate(
                model: modelKey,
                totalTokens: dTotal,
                inputTokens: dIn,
                outputTokens: dOut,
                cacheReadTokens: dRead,
                cacheCreateTokens: dCreate,
                estimatedCostUsd: 0
            )
            delta.models[modelKey] = m
            delta.totalTokens = CodexAggregateBucket.saturatingAdd(delta.totalTokens, dTotal)
        }
        delta.usageRows = new.usageRows > old.usageRows ? (new.usageRows - old.usageRows) : 0
        return delta
    }

    private static func preservedRemainderBucket(
        existing: CodexAggregateBucket,
        attributed: CodexAggregateBucket
    ) -> CodexAggregateBucket? {
        guard existing.totalTokens > attributed.totalTokens else { return nil }
        let missingTotal = existing.totalTokens - attributed.totalTokens
        let fallbackModelKey = existing.models.values.max(by: { $0.totalTokens < $1.totalTokens })?.model
            ?? ("gemini-3.8-flash" + AntigravityCostProvider.nonProxySourceSuffix)
        let attrIn = attributed.models.values.reduce(0) { CodexAggregateBucket.saturatingAdd($0, $1.inputTokens) }
        let attrOut = attributed.models.values.reduce(0) { CodexAggregateBucket.saturatingAdd($0, $1.outputTokens) }
        let attrRead = attributed.models.values.reduce(0) { CodexAggregateBucket.saturatingAdd($0, $1.cacheReadTokens) }
        let attrCreate = attributed.models.values.reduce(0) { CodexAggregateBucket.saturatingAdd($0, $1.cacheCreateTokens) }
        let exIn = existing.models.values.reduce(0) { CodexAggregateBucket.saturatingAdd($0, $1.inputTokens) }
        let exOut = existing.models.values.reduce(0) { CodexAggregateBucket.saturatingAdd($0, $1.outputTokens) }
        let exRead = existing.models.values.reduce(0) { CodexAggregateBucket.saturatingAdd($0, $1.cacheReadTokens) }
        let exCreate = existing.models.values.reduce(0) { CodexAggregateBucket.saturatingAdd($0, $1.cacheCreateTokens) }

        let remainderModel = CodexModelAggregate(
            model: fallbackModelKey,
            totalTokens: missingTotal,
            inputTokens: exIn > attrIn ? (exIn - attrIn) : 0,
            outputTokens: exOut > attrOut ? (exOut - attrOut) : 0,
            cacheReadTokens: exRead > attrRead ? (exRead - attrRead) : 0,
            cacheCreateTokens: exCreate > attrCreate ? (exCreate - attrCreate) : 0,
            estimatedCostUsd: 0
        )
        return CodexAggregateBucket(
            usageRows: existing.usageRows > attributed.usageRows ? (existing.usageRows - attributed.usageRows) : 0,
            totalTokens: missingTotal,
            estimatedCostUsd: 0,
            models: [fallbackModelKey: remainderModel]
        )
    }

    private static func mergingPreservedRemainder(
        existing: CodexAggregateBucket,
        rescanned: CodexAggregateBucket
    ) -> CodexAggregateBucket {
        guard let remainder = preservedRemainderBucket(existing: existing, attributed: rescanned) else {
            return rescanned
        }
        var merged = rescanned
        merged.merge(remainder)
        merged.totalTokens = existing.totalTokens
        merged.usageRows = max(existing.usageRows, rescanned.usageRows)
        return merged
    }

    private static func seedUnattributedRemainderIfNeeded(
        days: [String: CodexAggregateBucket],
        fileDays: inout [String: [String: CodexAggregateBucket]]
    ) {
        let attributedByDay = rebuildAllDays(from: fileDays)
        for (day, existingBucket) in days {
            let attributed = attributedByDay[day] ?? .empty
            if let remainder = preservedRemainderBucket(existing: existingBucket, attributed: attributed) {
                var remDays = fileDays[legacyPreservedKey] ?? [:]
                if let existingRem = remDays[day] {
                    var combined = existingRem
                    combined.merge(remainder)
                    remDays[day] = combined
                } else {
                    remDays[day] = remainder
                }
                fileDays[legacyPreservedKey] = remDays
            }
        }
    }

    private static func rebuildDayBucket(
        day: String,
        from fileDays: [String: [String: CodexAggregateBucket]]
    ) -> CodexAggregateBucket? {
        var rebuilt = CodexAggregateBucket.empty
        for dayMap in fileDays.values {
            guard let bucket = dayMap[day], !bucket.models.isEmpty else { continue }
            rebuilt.merge(bucket)
        }
        return rebuilt.models.isEmpty ? nil : rebuilt
    }

    private static func rebuildAllDays(
        from fileDays: [String: [String: CodexAggregateBucket]]
    ) -> [String: CodexAggregateBucket] {
        var rebuilt: [String: CodexAggregateBucket] = [:]
        for dayMap in fileDays.values {
            for (day, bucket) in dayMap where !bucket.models.isEmpty {
                rebuilt[day, default: .empty].merge(bucket)
            }
        }
        return rebuilt
    }

    private static func bucketsEquivalent(_ lhs: CodexAggregateBucket?, _ rhs: CodexAggregateBucket?) -> Bool {
        let l = (lhs?.models.isEmpty == false) ? lhs! : .empty
        let r = (rhs?.models.isEmpty == false) ? rhs! : .empty
        guard l.totalTokens == r.totalTokens,
              l.usageRows == r.usageRows,
              l.models.count == r.models.count else {
            return false
        }
        for (modelKey, lm) in l.models {
            guard let rm = r.models[modelKey],
                  lm.totalTokens == rm.totalTokens,
                  lm.inputTokens == rm.inputTokens,
                  lm.outputTokens == rm.outputTokens,
                  lm.cacheReadTokens == rm.cacheReadTokens,
                  lm.cacheCreateTokens == rm.cacheCreateTokens else {
                return false
            }
        }
        return true
    }

    private static func canonicalizeFileDays(
        _ raw: [String: [String: CodexAggregateBucket]]
    ) -> [String: [String: CodexAggregateBucket]] {
        var out: [String: [String: CodexAggregateBucket]] = [:]
        for (rawKey, dayMap) in raw {
            let key = AntigravityCostProvider.canonicalTranscriptKey(rawKey)
            guard var existingMap = out[key] else {
                out[key] = dayMap
                continue
            }
            for (day, bucket) in dayMap {
                if let existingBucket = existingMap[day] {
                    if bucket.totalTokens > existingBucket.totalTokens {
                        existingMap[day] = bucket
                    }
                } else {
                    existingMap[day] = bucket
                }
            }
            out[key] = existingMap
        }
        return out
    }

    // MARK: - Disk Operations

    private func load(_ homeDirectory: String) -> AntigravityUsageArchive {
        if let archive = archives[homeDirectory], loaded.contains(homeDirectory) { return archive }
        loaded.insert(homeDirectory)

        func seedMissingCheckpointBaseDays(into archive: inout AntigravityUsageArchive, fileDays: [String: [String: CodexAggregateBucket]]) {
            var cpSteps = archive.checkpointSteps ?? [:]
            var cpBaseDays = archive.checkpointBaseDays ?? [:]
            var fileDaysByConv: [String: [String: CodexAggregateBucket]] = [:]
            for (key, dayMap) in fileDays where key.hasPrefix(Self.checkpointKeyPrefix) {
                let convKey = String(key.dropFirst(Self.checkpointKeyPrefix.count))
                guard !convKey.isEmpty else { continue }
                let cleaned = dayMap.filter { !$0.value.models.isEmpty && $0.value.totalTokens > 0 }
                if !cleaned.isEmpty {
                    fileDaysByConv[convKey] = cleaned
                }
            }
            for convKey in Set(fileDaysByConv.keys).union(cpSteps.keys) {
                let cleaned = fileDaysByConv[convKey] ?? [:]
                var convCPSteps = cpSteps[convKey] ?? [:]
                let persistedCombined = Self.combineDayMaps(Array(convCPSteps.values))
                var provenDays = Set<String>()
                var remainderDays: [String: CodexAggregateBucket] = [:]
                for (day, fileBucket) in cleaned {
                    // shortcut: unshipped R5 archives lack checkpointBaseDays, so an exact bucketsEquivalent match is the information-theoretic boundary between tracked R5 provenance and unbooked legacy buckets; shipped v4 always writes checkpointBaseDays explicitly.
                    if let persistedDay = persistedCombined[day],
                       Self.bucketsEquivalent(fileBucket, persistedDay) {
                        provenDays.insert(day)
                    } else {
                        remainderDays[day] = fileBucket
                    }
                }
                for (stepKey, stepDays) in convCPSteps {
                    let filtered = stepDays.filter { provenDays.contains($0.key) }
                    if filtered.isEmpty {
                        convCPSteps.removeValue(forKey: stepKey)
                    } else {
                        convCPSteps[stepKey] = filtered
                    }
                }
                if convCPSteps.isEmpty {
                    cpSteps.removeValue(forKey: convKey)
                } else {
                    cpSteps[convKey] = convCPSteps
                }
                if !remainderDays.isEmpty {
                    cpBaseDays[convKey] = remainderDays
                }
            }
            archive.checkpointSteps = cpSteps
            archive.checkpointBaseDays = cpBaseDays
        }

        func seedWatermarkIfNeeded(into archive: inout AntigravityUsageArchive) {
            guard archive.legacyCheckpointWatermarkAt == nil else { return }
            let hasLegacyTranscriptPlainKeys = (archive.transcriptSteps ?? [:]).values.contains {
                $0.keys.contains { !$0.contains("@") }
            }
            let hasLegacyState = !(archive.legacyOpaqueTranscriptConvKeys ?? []).isEmpty
                || !(archive.legacyUnabsorbedTranscriptFiles ?? []).isEmpty
                || !(archive.checkpointBaseDays ?? [:]).isEmpty
                || !(archive.acceptedTranscriptStepIndices ?? [:]).isEmpty
                || hasLegacyTranscriptPlainKeys
            guard hasLegacyState else { return }
            let candidates = [archive.updatedAt, archive.fullHistoryImportedAt ?? ""].compactMap(SharedFormatters.parseISO8601)
            if let latest = candidates.max() {
                archive.legacyCheckpointWatermarkAt = SharedFormatters.iso8601String(from: latest)
            }
        }

        func seedLegacyProvenance(into archive: inout AntigravityUsageArchive, fileDays: [String: [String: CodexAggregateBucket]]) {
            archive.transcriptSteps = archive.transcriptSteps ?? [:]
            var baseDays: [String: [String: CodexAggregateBucket]] = [:]
            var opaqueKeys = Set(archive.legacyOpaqueTranscriptConvKeys ?? [])
            let hasExactLegacyIDs = archive.acceptedTranscriptStepIndices != nil
            for (key, dayMap) in fileDays where key != Self.legacyPreservedKey && !key.hasPrefix(Self.checkpointKeyPrefix) {
                let cleaned = dayMap.filter { !$0.value.models.isEmpty && $0.value.totalTokens > 0 }
                guard !cleaned.isEmpty else { continue }
                baseDays[key] = cleaned
                if !hasExactLegacyIDs,
                   let convKey = AntigravityCostProvider.conversationKey(fromTranscriptPath: key, homeDirectory: homeDirectory) {
                    opaqueKeys.insert(convKey)
                }
            }
            archive.transcriptBaseDays = baseDays
            archive.legacyUnabsorbedTranscriptFiles = (!hasExactLegacyIDs && !baseDays.isEmpty) ? baseDays.keys.sorted() : nil
            archive.legacyOpaqueTranscriptConvKeys = opaqueKeys.isEmpty ? nil : opaqueKeys.sorted()
            seedMissingCheckpointBaseDays(into: &archive, fileDays: fileDays)
            seedWatermarkIfNeeded(into: &archive)
        }

        let url = Self.fileURL(homeDirectory: homeDirectory)
        if let data = try? Data(contentsOf: url),
           var decoded = try? JSONDecoder().decode(AntigravityUsageArchive.self, from: data),
           decoded.version == Self.artifactVersion {
            var droppedByConv: [String: [String: CodexAggregateBucket]] = [:]
            var rawCombinedByConv: [String: [String: CodexAggregateBucket]] = [:]
            if let existingSteps = decoded.transcriptSteps {
                let norm = Self.normalizeTranscriptStepKeys(existingSteps)
                if norm.didNormalize {
                    decoded.transcriptSteps = norm.normalized
                    droppedByConv = norm.droppedByConv
                    rawCombinedByConv = norm.rawCombinedByConv
                    dirtyHomes.insert(homeDirectory)
                }
            }
            if let existingFiles = decoded.fileDays {
                var canonical = Self.canonicalizeFileDays(existingFiles)
                Self.seedUnattributedRemainderIfNeeded(days: decoded.days, fileDays: &canonical)
                if !droppedByConv.isEmpty {
                    let canonicalBaseDays = Self.canonicalizeFileDays(decoded.transcriptBaseDays ?? [:])
                    var reconciledDays = Set<String>()
                    for filePath in canonical.keys.sorted() {
                        guard filePath != Self.legacyPreservedKey,
                              !filePath.hasPrefix(Self.checkpointKeyPrefix),
                              let convKey = Self.conversationKeyOrSuffix(fromTranscriptPath: filePath, homeDirectory: homeDirectory),
                              let droppedDays = droppedByConv[convKey] else {
                            continue
                        }
                        var fileMap = canonical[filePath] ?? [:]
                        let baseMap = canonicalBaseDays[filePath] ?? [:]
                        let rawStepDays = rawCombinedByConv[convKey] ?? [:]
                        var fileChanged = false
                        for (day, droppedBucket) in droppedDays {
                            guard droppedBucket.totalTokens > 0,
                                  let fileBucket = fileMap[day] else {
                                continue
                            }
                            var expectedWithDuplicates = baseMap[day] ?? .empty
                            if let rawStepBucket = rawStepDays[day], !rawStepBucket.models.isEmpty {
                                expectedWithDuplicates.merge(rawStepBucket)
                            }
                            guard fileBucket.totalTokens >= expectedWithDuplicates.totalTokens else { continue }
                            if let reduced = Self.subtractLegacyStep(from: fileBucket, subtracting: droppedBucket) {
                                fileMap[day] = reduced
                            } else {
                                fileMap.removeValue(forKey: day)
                            }
                            reconciledDays.insert(day)
                            fileChanged = true
                        }
                        if fileChanged {
                            if fileMap.isEmpty {
                                canonical.removeValue(forKey: filePath)
                            } else {
                                canonical[filePath] = fileMap
                            }
                            droppedByConv.removeValue(forKey: convKey)
                        }
                    }
                    for day in reconciledDays {
                        if let rebuilt = Self.rebuildDayBucket(day: day, from: canonical) {
                            decoded.days[day] = rebuilt
                        } else {
                            decoded.days.removeValue(forKey: day)
                        }
                    }
                }
                decoded.fileDays = canonical
                if decoded.transcriptSteps == nil {
                    decoded.primaryConfirmedTranscriptStepKeys = nil
                    decoded.incompleteTranscriptStepKeys = nil
                    decoded.fallbackProvisionalTranscriptStepKeys = nil
                    decoded.confirmedTranscriptStepModels = nil
                    decoded.confirmedTranscriptStepModelTimestampsMs = nil
                    seedLegacyProvenance(into: &decoded, fileDays: canonical)
                } else if decoded.checkpointBaseDays == nil {
                    seedMissingCheckpointBaseDays(into: &decoded, fileDays: canonical)
                }
                seedWatermarkIfNeeded(into: &decoded)
            }
            if decoded.fullHistoryImportedAt != nil && decoded.fileDays == nil {
                decoded.fullHistoryImportedAt = nil
            }
            archives[homeDirectory] = decoded
            return decoded
        }

        // Seed days (and per-file provenance when present in v3) so v4 preserves purged transcripts before merging checkpoints.
        for legacyVersion in [3, 2, 1] {
            let legacyURL = Self.fileURL(homeDirectory: homeDirectory, version: legacyVersion)
            guard let data = try? Data(contentsOf: legacyURL) else { continue }
            if let decodedLegacy = try? JSONDecoder().decode(AntigravityUsageArchive.self, from: data) {
                let migratedDays = decodedLegacy.days.mapValues(Self.migratedLegacyDayBucket)
                var migratedFileDays: [String: [String: CodexAggregateBucket]]?
                if let legacyFiles = decodedLegacy.fileDays {
                    var migrated = legacyFiles.mapValues { dayMap in
                        dayMap.mapValues(Self.migratedLegacyDayBucket)
                    }
                    migrated = Self.canonicalizeFileDays(migrated)
                    Self.seedUnattributedRemainderIfNeeded(days: migratedDays, fileDays: &migrated)
                    migratedFileDays = migrated
                }
                var seeded = AntigravityUsageArchive(
                    version: Self.artifactVersion,
                    updatedAt: decodedLegacy.updatedAt,
                    days: migratedDays,
                    fullHistoryImportedAt: nil,
                    fileDays: migratedFileDays
                )
                if let migratedFileDays {
                    seedLegacyProvenance(into: &seeded, fileDays: migratedFileDays)
                }
                archives[homeDirectory] = seeded
                return seeded
            }
            if legacyVersion == 1,
               let decodedV1 = try? JSONDecoder().decode(CodexUsageArchive.self, from: data) {
                let migratedDays = decodedV1.days.mapValues(Self.migratedLegacyDayBucket)
                let seeded = AntigravityUsageArchive(
                    version: Self.artifactVersion,
                    updatedAt: decodedV1.updatedAt,
                    days: migratedDays,
                    fullHistoryImportedAt: nil,
                    fileDays: nil
                )
                archives[homeDirectory] = seeded
                return seeded
            }
        }

        let fresh = AntigravityUsageArchive(
            version: Self.artifactVersion,
            updatedAt: "",
            days: [:],
            transcriptSteps: [:],
            checkpointSteps: [:],
            transcriptBaseDays: [:],
            checkpointBaseDays: [:]
        )
        archives[homeDirectory] = fresh
        return fresh
    }

    private static func migratedLegacyDayBucket(_ bucket: CodexAggregateBucket) -> CodexAggregateBucket {
        let suffix = AntigravityCostProvider.nonProxySourceSuffix
        let orchestratorKey = "orchestrator" + suffix
        let unknownKey = "unknown-model" + suffix
        let argonKey = "gemini-4-argon" + suffix
        let flashKey = "gemini-3.8-flash" + suffix

        var out = CodexAggregateBucket(usageRows: bucket.usageRows, totalTokens: 0, estimatedCostUsd: 0, models: [:])
        for (rawKey, modelAgg) in bucket.models {
            let targetKey: String
            switch rawKey {
            case orchestratorKey: targetKey = argonKey
            case unknownKey: targetKey = flashKey
            default: targetKey = rawKey
            }
            var item = modelAgg
            item.model = targetKey
            if var existing = out.models[targetKey] {
                existing.merge(item)
                out.models[targetKey] = existing
            } else {
                out.models[targetKey] = item
            }
            out.totalTokens = CodexAggregateBucket.saturatingAdd(out.totalTokens, item.totalTokens)
            out.estimatedCostUsd += item.estimatedCostUsd
        }
        return out
    }

    @discardableResult
    private func save(_ homeDirectory: String, _ archive: AntigravityUsageArchive) -> Bool {
        let normalized = AntigravityUsageArchive(
            version: Self.artifactVersion,
            updatedAt: archive.updatedAt,
            days: archive.days,
            fullHistoryImportedAt: archive.fullHistoryImportedAt,
            fileDays: archive.fileDays,
            pendingCheckpointRetryKeys: archive.pendingCheckpointRetryKeys,
            acceptedTranscriptStepIndices: archive.acceptedTranscriptStepIndices,
            transcriptSteps: archive.transcriptSteps,
            checkpointSteps: archive.checkpointSteps,
            transcriptBaseDays: archive.transcriptBaseDays,
            legacyUnabsorbedTranscriptFiles: archive.legacyUnabsorbedTranscriptFiles,
            legacyOpaqueTranscriptConvKeys: archive.legacyOpaqueTranscriptConvKeys,
            checkpointBaseDays: archive.checkpointBaseDays,
            legacyCheckpointWatermarkAt: archive.legacyCheckpointWatermarkAt,
            primaryConfirmedTranscriptStepKeys: archive.primaryConfirmedTranscriptStepKeys,
            incompleteTranscriptStepKeys: archive.incompleteTranscriptStepKeys,
            fallbackProvisionalTranscriptStepKeys: archive.fallbackProvisionalTranscriptStepKeys,
            confirmedTranscriptStepModels: archive.confirmedTranscriptStepModels,
            confirmedTranscriptStepModelTimestampsMs: archive.confirmedTranscriptStepModelTimestampsMs
        )
        let url = Self.fileURL(homeDirectory: homeDirectory)
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let data = try JSONEncoder().encode(normalized)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            antigravityNonProxyArchiveLog.warning("Failed to save Antigravity non-proxy usage archive: \(String(describing: error), privacy: .public)")
            return false
        }
    }

    static func fileURL(homeDirectory: String, version: Int = artifactVersion) -> URL {
        URL(fileURLWithPath: homeDirectory, isDirectory: true)
            .appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v\(version).json")
    }
}
