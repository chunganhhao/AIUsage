import Foundation
#if canImport(CoreFoundation)
import CoreFoundation
#endif
import os.log

private let antigravityScanLog = Logger(subsystem: "com.aiusage.quotabackend", category: "AntigravityScanning")

// MARK: - Antigravity Cost Provider: File Scanning & Proxy Archive
// 负责扫描 ~/.gemini/antigravity/brain/*/transcript.jsonl 提取非代理 token，
// 以及读取 ~/.config/aiusage/usage-archive/proxy-usage-antigravity-v1.json 提取代理轨用量。

struct AntigravityTranscriptFileStamp: Equatable, Sendable {
    let size: Int64
    let modifiedAt: TimeInterval
    let fileNumber: UInt64
    let timeZoneId: String
    let timeZoneOffset: Int
}

struct AntigravityIndexedTurnEntry: Sendable {
    let entryKey: String
    let stepIndex: Int
    let createdAt: Date
    let byDay: [String: CodexAggregateBucket]
    let isExplicitZero: Bool
    let priorPositiveCompleteByDay: [String: CodexAggregateBucket]?
    var hadPositiveComplete: Bool { priorPositiveCompleteByDay != nil }
    let dayKey: String
    let hasCompleteCounters: Bool
    let hasExplicitModel: Bool
    let modelEvidenceTimestampMs: Int64?
    var hasTimestampedModelEvidence: Bool { modelEvidenceTimestampMs != nil }
    let modelKey: String

    init(
        entryKey: String,
        stepIndex: Int,
        createdAt: Date,
        byDay: [String: CodexAggregateBucket],
        isExplicitZero: Bool = false,
        priorPositiveCompleteByDay: [String: CodexAggregateBucket]? = nil,
        dayKey: String = "",
        hasCompleteCounters: Bool = true,
        hasExplicitModel: Bool = true,
        modelEvidenceTimestampMs: Int64? = nil,
        modelKey: String = ""
    ) {
        self.entryKey = entryKey
        self.stepIndex = stepIndex
        self.createdAt = createdAt
        self.byDay = byDay
        self.isExplicitZero = isExplicitZero
        self.priorPositiveCompleteByDay = priorPositiveCompleteByDay
        self.dayKey = dayKey
        self.hasCompleteCounters = hasCompleteCounters
        self.hasExplicitModel = hasExplicitModel
        self.modelEvidenceTimestampMs = modelEvidenceTimestampMs
        self.modelKey = modelKey
    }
}

struct AntigravityScannedTranscript: Sendable {
    let totalByDay: [String: CodexAggregateBucket]
    let indexedSteps: [Int: [String: CodexAggregateBucket]]
    let indexedEntries: [AntigravityIndexedTurnEntry]
    let unindexedByDay: [String: CodexAggregateBucket]
    let isFallback: Bool

    init(
        totalByDay: [String: CodexAggregateBucket],
        indexedSteps: [Int: [String: CodexAggregateBucket]],
        indexedEntries: [AntigravityIndexedTurnEntry],
        unindexedByDay: [String: CodexAggregateBucket],
        isFallback: Bool = false
    ) {
        self.totalByDay = totalByDay
        self.indexedSteps = indexedSteps
        self.indexedEntries = indexedEntries
        self.unindexedByDay = unindexedByDay
        self.isFallback = isFallback
    }
}

struct AntigravityTranscriptCacheEntry: Sendable {
    let stamp: AntigravityTranscriptFileStamp
    let scanned: AntigravityScannedTranscript
}

// shortcut: in-memory transcript scan cache (re-populates once per app launch for the 2-day window); add disk persistence only if cold-launch scan becomes noticeable.
actor AntigravityTranscriptScanCache {
    private var entries: [String: AntigravityTranscriptCacheEntry] = [:]

    func snapshot(for paths: [String]) -> [String: AntigravityTranscriptCacheEntry] {
        var result: [String: AntigravityTranscriptCacheEntry] = [:]
        for path in paths {
            if let entry = entries[path] {
                result[path] = entry
            }
        }
        return result
    }

    func update(
        _ updates: [String: AntigravityTranscriptCacheEntry],
        removing failedPaths: Set<String> = [],
        pruningBrainDirectory brainDirectory: String?,
        keeping activePaths: Set<String>
    ) {
        if let brainDirectory {
            let prefix = brainDirectory.hasSuffix("/") ? brainDirectory : brainDirectory + "/"
            entries = entries.filter { key, _ in
                !key.hasPrefix(prefix) || activePaths.contains(key)
            }
        }
        for path in failedPaths {
            entries.removeValue(forKey: path)
        }
        for (path, entry) in updates {
            entries[path] = entry
        }
    }
}

extension AntigravityCostProvider {

    private struct ProxyUsageModelAggDTO: Decodable {
        let inputTokens: Int
        let outputTokens: Int
        let cacheReadTokens: Int
        let cacheCreateTokens: Int
        let costUSD: Double
        let requests: Int
        let pricingResolvedRequests: Int?
    }

    private struct ProxyUsageDayDTO: Decodable {
        let models: [String: ProxyUsageModelAggDTO]
    }

    private struct ProxyUsageArchiveDTO: Decodable {
        let version: Int
        let updatedAt: String
        let days: [String: ProxyUsageDayDTO]
    }

    func resolveBrainDirectory() -> String? {
        resolveBrainDirectories().first
    }

    func resolveBrainDirectories() -> [String] {
        let candidates = [
            (homeDirectory as NSString).appendingPathComponent(".gemini/antigravity/brain"),
            (homeDirectory as NSString).appendingPathComponent(".gemini/antigravity-cli/brain")
        ]
        var out: [String] = []
        var seen = Set<String>()
        for path in candidates {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else {
                continue
            }
            let canonical = (path as NSString).resolvingSymlinksInPath
            if seen.insert(canonical).inserted {
                out.append(path)
            }
        }
        return out
    }

    func collectTranscriptFiles(brainDirectories: [String], scanWindowCutoff: Date?) -> [String] {
        var files: [String] = []
        var seen = Set<String>()
        for dir in brainDirectories {
            for file in collectTranscriptFiles(brainDirectory: dir, scanWindowCutoff: scanWindowCutoff) {
                if seen.insert(file).inserted {
                    files.append(file)
                }
            }
        }
        return files
    }

    func collectTranscriptFiles(brainDirectory: String, scanWindowCutoff: Date?) -> [String] {
        let fm = FileManager.default
        guard let conversations = try? fm.contentsOfDirectory(atPath: brainDirectory) else {
            return []
        }

        var files: [String] = []
        for convId in conversations {
            let logDir = (brainDirectory as NSString)
                .appendingPathComponent(convId)
                .appending("/.system_generated/logs")
            
            let transcriptPath = (logDir as NSString).appendingPathComponent("transcript.jsonl")
            var targetPath: String?
            if fm.fileExists(atPath: transcriptPath) {
                targetPath = transcriptPath
            } else {
                let fullPath = (logDir as NSString).appendingPathComponent("transcript_full.jsonl")
                if fm.fileExists(atPath: fullPath) {
                    targetPath = fullPath
                }
            }

            guard let foundPath = targetPath else { continue }

            if let scanWindowCutoff {
                let resolvedPath = (foundPath as NSString).resolvingSymlinksInPath
                if let attrs = try? fm.attributesOfItem(atPath: resolvedPath),
                   let mtime = attrs[.modificationDate] as? Date {
                    if mtime < scanWindowCutoff {
                        continue
                    }
                }
            }

            files.append(foundPath)
        }

        return files
    }

    func scanFiles(_ files: [String]) -> [String: CodexAggregateBucket] {
        let byFile = scanFilesByPath(files)
        var out: [String: CodexAggregateBucket] = [:]
        for fileBuckets in byFile.values {
            for (dKey, bucket) in fileBuckets {
                out[dKey, default: .empty].merge(bucket)
            }
        }
        return out
    }

    static func canonicalTranscriptKey(_ filePath: String) -> String {
        if filePath.hasSuffix("/transcript_full.jsonl") {
            return String(filePath.dropLast("/transcript_full.jsonl".count)) + "/transcript.jsonl"
        }
        if filePath == "transcript_full.jsonl" {
            return "transcript.jsonl"
        }
        return filePath
    }

    static func isFallbackTranscriptPath(_ filePath: String) -> Bool {
        filePath.hasSuffix("/transcript_full.jsonl") || filePath == "transcript_full.jsonl"
    }

    func scanFilesByPath(_ files: [String]) -> [String: [String: CodexAggregateBucket]] {
        var out: [String: [String: CodexAggregateBucket]] = [:]

        for filePath in files {
            let key = Self.canonicalTranscriptKey(filePath)
            #if canImport(Darwin)
            autoreleasepool {
                if let fileBuckets = processFile(filePath), !fileBuckets.isEmpty {
                    out[key] = fileBuckets
                }
            }
            #else
            if let fileBuckets = processFile(filePath), !fileBuckets.isEmpty {
                out[key] = fileBuckets
            }
            #endif
        }

        return out
    }

    func scanFilesByPathCached(
        _ files: [String],
        brainDirectory: String? = nil,
        parseFile: (@Sendable (String) -> [String: CodexAggregateBucket]?)? = nil
    ) async -> [String: [String: CodexAggregateBucket]] {
        let result = await scanFilesByPathWithStepsCached(
            files,
            brainDirectory: brainDirectory,
            parseFile: parseFile
        )
        return result.bucketsByPath
    }

    func scanFilesByPathWithStepsCached(
        _ files: [String],
        brainDirectory: String? = nil,
        parseFile: (@Sendable (String) -> [String: CodexAggregateBucket]?)? = nil
    ) async -> (
        bucketsByPath: [String: [String: CodexAggregateBucket]],
        scannedByFile: [String: AntigravityScannedTranscript],
        scannedConvKeys: Set<String>
    ) {
        var stampsByPath: [String: AntigravityTranscriptFileStamp] = [:]
        stampsByPath.reserveCapacity(files.count)
        for filePath in files {
            if let stamp = transcriptFileStamp(for: filePath) {
                stampsByPath[filePath] = stamp
            }
        }

        let cached = await Self.transcriptScanCache.snapshot(for: files)
        var updates: [String: AntigravityTranscriptCacheEntry] = [:]
        var failedPaths: Set<String> = []
        var out: [String: [String: CodexAggregateBucket]] = [:]
        var scannedByFile: [String: AntigravityScannedTranscript] = [:]
        var scannedConvKeys = Set<String>()

        func recordScanned(_ scanned: AntigravityScannedTranscript, for key: String) {
            if !scanned.totalByDay.isEmpty {
                out[key] = scanned.totalByDay
            }
            if !scanned.totalByDay.isEmpty || !scanned.indexedEntries.isEmpty {
                scannedByFile[key] = scanned
                if let convKey = Self.conversationKey(fromTranscriptPath: key, homeDirectory: homeDirectory) {
                    scannedConvKeys.insert(convKey)
                }
            }
        }

        for filePath in files {
            let key = Self.canonicalTranscriptKey(filePath)
            let stamp = stampsByPath[filePath]
            if let stamp, let entry = cached[filePath], entry.stamp == stamp {
                recordScanned(entry.scanned, for: key)
                continue
            }

            let isFallback = Self.isFallbackTranscriptPath(filePath)
            let parsedResult: AntigravityScannedTranscript?
            #if canImport(Darwin)
            parsedResult = autoreleasepool {
                if let parseFile {
                    return parseFile(filePath).map {
                        AntigravityScannedTranscript(totalByDay: $0, indexedSteps: [:], indexedEntries: [], unindexedByDay: $0, isFallback: isFallback)
                    }
                }
                return processFileWithSteps(filePath)
            }
            #else
            if let parseFile {
                parsedResult = parseFile(filePath).map {
                    AntigravityScannedTranscript(totalByDay: $0, indexedSteps: [:], indexedEntries: [], unindexedByDay: $0, isFallback: isFallback)
                }
            } else {
                parsedResult = processFileWithSteps(filePath)
            }
            #endif

            guard let parsedResult else {
                failedPaths.insert(filePath)
                continue
            }

            if let stamp {
                updates[filePath] = AntigravityTranscriptCacheEntry(stamp: stamp, scanned: parsedResult)
            }
            recordScanned(parsedResult, for: key)
        }

        if !updates.isEmpty || !failedPaths.isEmpty || brainDirectory != nil {
            await Self.transcriptScanCache.update(
                updates,
                removing: failedPaths,
                pruningBrainDirectory: brainDirectory,
                keeping: Set(files)
            )
        }

        return (out, scannedByFile, scannedConvKeys)
    }

    static func conversationKey(fromTranscriptPath path: String, homeDirectory: String) -> String? {
        let resolvedHome = URL(fileURLWithPath: homeDirectory, isDirectory: true).resolvingSymlinksInPath().path
        let candidatePaths = [
            path,
            URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        ]
        let roots: [(tag: String, dir: String)] = [
            ("desktop", (homeDirectory as NSString).appendingPathComponent(".gemini/antigravity/brain")),
            ("desktop", (resolvedHome as NSString).appendingPathComponent(".gemini/antigravity/brain")),
            ("cli", (homeDirectory as NSString).appendingPathComponent(".gemini/antigravity-cli/brain")),
            ("cli", (resolvedHome as NSString).appendingPathComponent(".gemini/antigravity-cli/brain"))
        ]
        for candidate in candidatePaths {
            for (tag, root) in roots {
                let prefix = root.hasSuffix("/") ? root : root + "/"
                guard candidate.hasPrefix(prefix) else { continue }
                let rel = String(candidate.dropFirst(prefix.count))
                guard let convId = rel.split(separator: "/", maxSplits: 1).first, !convId.isEmpty else {
                    continue
                }
                return "\(tag):\(convId)"
            }
        }
        return nil
    }

    private func transcriptFileStamp(for filePath: String) -> AntigravityTranscriptFileStamp? {
        let resolvedPath = (filePath as NSString).resolvingSymlinksInPath
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: resolvedPath),
              let sizeNumber = attrs[.size] as? NSNumber,
              let modDate = attrs[.modificationDate] as? Date else {
            return nil
        }
        let fileNumber = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        return AntigravityTranscriptFileStamp(
            size: sizeNumber.int64Value,
            modifiedAt: modDate.timeIntervalSinceReferenceDate,
            fileNumber: fileNumber,
            timeZoneId: timeZone.identifier,
            timeZoneOffset: timeZone.secondsFromGMT()
        )
    }

    static func parseExactJSONInt(_ value: Any?) -> Int? {
        guard let num = value as? NSNumber else { return nil }
        #if canImport(CoreFoundation)
        if CFGetTypeID(num) == CFBooleanGetTypeID() || CFNumberIsFloatType(num) {
            return nil
        }
        #else
        let typeStr = String(cString: num.objCType)
        if typeStr == "B" || typeStr == "f" || typeStr == "d" {
            return nil
        }
        #endif
        let typeChar = UnicodeScalar(UInt8(bitPattern: num.objCType.pointee))
        switch typeChar {
        case "c", "s", "i", "l", "q":
            return Int(exactly: num.int64Value)
        case "C", "S", "I", "L", "Q":
            return Int(exactly: num.uint64Value)
        default:
            return nil
        }
    }

    func processFile(_ filePath: String) -> [String: CodexAggregateBucket]? {
        processFileWithSteps(filePath)?.totalByDay
    }

    func processFileWithSteps(_ filePath: String) -> AntigravityScannedTranscript? {
        guard let content = try? String(contentsOfFile: filePath, encoding: .utf8) else {
            return nil
        }

        struct PendingIndexedEntry {
            let stepIndex: Int
            let createdAt: Date
            let byDay: [String: CodexAggregateBucket]
            let isExplicitZero: Bool
            let priorPositiveCompleteByDay: [String: CodexAggregateBucket]?
            let dayKey: String
            let hasCompleteCounters: Bool
            let hasExplicitModel: Bool
            let modelEvidenceTimestampMs: Int64?
            let modelKey: String
            let inTokens: Int
            let outTokens: Int
            let cacheRead: Int
        }

        let defaultModelKey = "gemini-3.8-flash" + Self.nonProxySourceSuffix
        var modelMarkers: [(modelKey: String, createdAt: Date?)] = []

        func resolveModel(
            for turnCreatedAt: Date,
            strictBefore: Bool = false
        ) -> (modelKey: String, hasExplicitModel: Bool, evidenceTimestampMs: Int64?) {
            var bestTimestamped: (modelKey: String, createdAt: Date)?
            var lastUndated: String?
            for marker in modelMarkers {
                if let markerDate = marker.createdAt {
                    guard strictBefore ? (markerDate < turnCreatedAt) : (markerDate <= turnCreatedAt) else { continue }
                    if let current = bestTimestamped {
                        if markerDate >= current.createdAt {
                            bestTimestamped = (marker.modelKey, markerDate)
                        }
                    } else {
                        bestTimestamped = (marker.modelKey, markerDate)
                    }
                } else if !strictBefore {
                    lastUndated = marker.modelKey
                }
            }
            if let bestTimestamped {
                let evidenceTsMs = Int64((bestTimestamped.createdAt.timeIntervalSince1970 * 1000.0).rounded())
                return (bestTimestamped.modelKey, true, evidenceTsMs)
            }
            if let lastUndated {
                return (lastUndated, true, nil)
            }
            return (defaultModelKey, false, nil)
        }

        func isStrongerModelEvidence(incomingTsMs: Int64?, existingTsMs: Int64?) -> Bool {
            guard let incomingTsMs else { return false }
            guard let existingTsMs else { return true }
            return incomingTsMs > existingTsMs
        }

        var indexedEntriesByKey: [String: PendingIndexedEntry] = [:]
        var unindexedByDay: [String: CodexAggregateBucket] = [:]

        func appendTurn(
            into dayMap: inout [String: CodexAggregateBucket],
            dayKey: String,
            modelKey: String,
            inTokens: Int,
            outTokens: Int,
            cacheRead: Int,
            total: Int
        ) {
            var bucket = dayMap[dayKey] ?? .empty
            var m = bucket.models[modelKey] ?? CodexModelAggregate(model: modelKey)
            m.inputTokens = AntigravityWireReader.saturatingAdd(m.inputTokens, inTokens)
            m.outputTokens = AntigravityWireReader.saturatingAdd(m.outputTokens, outTokens)
            m.cacheReadTokens = AntigravityWireReader.saturatingAdd(m.cacheReadTokens, cacheRead)
            m.totalTokens = AntigravityWireReader.saturatingAdd(m.totalTokens, total)
            m.estimatedCostUsd = 0
            bucket.models[modelKey] = m
            bucket.totalTokens = AntigravityWireReader.saturatingAdd(bucket.totalTokens, total)
            bucket.usageRows = AntigravityWireReader.saturatingAdd(bucket.usageRows, 1)
            dayMap[dayKey] = bucket
        }

        content.enumerateLines { line, _ in
            if line.contains("\"USER_INPUT\""),
               line.contains("<USER_SETTINGS_CHANGE>"),
               line.contains("Model Selection"),
               let updatedModel = Self.extractSelectedModel(from: line) {
                if let lineData = line.data(using: .utf8),
                   let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                   json["type"] as? String == "USER_INPUT" {
                    var validTimestamp = true
                    var markerCreatedAt: Date?
                    if let rawCreatedAt = json["created_at"] {
                        if let createdAtStr = rawCreatedAt as? String,
                           let parsedDate = SharedFormatters.parseISO8601(createdAtStr) {
                            markerCreatedAt = parsedDate
                        } else {
                            validTimestamp = false
                        }
                    }
                    if validTimestamp {
                        modelMarkers.append((modelKey: updatedModel + Self.nonProxySourceSuffix, createdAt: markerCreatedAt))
                    }
                }
            }

            guard line.contains("\"PLANNER_RESPONSE\"") && line.contains("\"input_tokens\"") else {
                return
            }

            guard let lineData = line.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                  json["type"] as? String == "PLANNER_RESPONSE" else {
                return
            }

            guard let createdAtStr = json["created_at"] as? String,
                  let createdAt = SharedFormatters.parseISO8601(createdAtStr) else {
                return
            }

            func parseNonNegativeCounter(_ key: String) -> (present: Bool, value: Int?) {
                guard let raw = json[key] else { return (false, nil) }
                guard let parsed = Self.parseExactJSONInt(raw), parsed >= 0 else { return (true, nil) }
                return (true, parsed)
            }

            let cIn = parseNonNegativeCounter("input_tokens")
            let cOut = parseNonNegativeCounter("output_tokens")
            let cCache = parseNonNegativeCounter("cache_read_tokens")
            guard (!cIn.present || cIn.value != nil),
                  (!cOut.present || cOut.value != nil),
                  (!cCache.present || cCache.value != nil) else {
                return
            }

            let hasCompleteCounters = cIn.present && cOut.present && cCache.present
            let inTokens = cIn.value ?? 0
            let outTokens = cOut.value ?? 0
            let cacheRead = cCache.value ?? 0
            let total = AntigravityWireReader.saturatingAdd(
                AntigravityWireReader.saturatingAdd(inTokens, outTokens),
                cacheRead
            )
            let dKey = self.dayKey(createdAt)
            let resolvedModel = resolveModel(for: createdAt)

            if total == 0 {
                guard hasCompleteCounters,
                      json["status"] as? String == "DONE",
                      let stepIndex = Self.parseExactJSONInt(json["step_index"]) else {
                    return
                }
                if let rawError = json["error"], !(rawError is NSNull) {
                    if let errStr = rawError as? String {
                        guard errStr.isEmpty else { return }
                    } else {
                        return
                    }
                }
                let tsMs = Int64((createdAt.timeIntervalSince1970 * 1000.0).rounded())
                let entryKey = "\(stepIndex)@\(tsMs)"
                let existingEntry = indexedEntriesByKey[entryKey]
                if let existing = existingEntry,
                   existing.isExplicitZero,
                   existing.inTokens == 0,
                   existing.outTokens == 0,
                   existing.cacheRead == 0,
                   existing.hasCompleteCounters {
                    return
                }
                let zeroModelKey = existingEntry?.modelKey ?? resolvedModel.modelKey
                let zeroHasExplicitModel = existingEntry?.hasExplicitModel ?? resolvedModel.hasExplicitModel
                let zeroEvidenceTsMs = existingEntry != nil ? existingEntry?.modelEvidenceTimestampMs : resolvedModel.evidenceTimestampMs
                let zeroPriorPositiveByDay = existingEntry?.priorPositiveCompleteByDay
                indexedEntriesByKey[entryKey] = PendingIndexedEntry(
                    stepIndex: stepIndex,
                    createdAt: createdAt,
                    byDay: [:],
                    isExplicitZero: true,
                    priorPositiveCompleteByDay: zeroPriorPositiveByDay,
                    dayKey: dKey,
                    hasCompleteCounters: true,
                    hasExplicitModel: zeroHasExplicitModel,
                    modelEvidenceTimestampMs: zeroEvidenceTsMs,
                    modelKey: zeroModelKey,
                    inTokens: 0,
                    outTokens: 0,
                    cacheRead: 0
                )
                return
            }

            // shortcut: checkpoint dedup requires exact integer step_index (present on 100% of current Antigravity PLANNER_RESPONSE logs); legacy logs lacking step_index do not retract saved checkpoints to avoid false collisions.
            if let stepIndex = Self.parseExactJSONInt(json["step_index"]) {
                let tsMs = Int64((createdAt.timeIntervalSince1970 * 1000.0).rounded())
                let entryKey = "\(stepIndex)@\(tsMs)"
                let existingEntry = indexedEntriesByKey[entryKey]
                if let existing = existingEntry {
                    if existing.hasCompleteCounters && !hasCompleteCounters {
                        return
                    }
                    if !existing.isExplicitZero,
                       existing.inTokens == inTokens,
                       existing.outTokens == outTokens,
                       existing.cacheRead == cacheRead,
                       existing.hasCompleteCounters == hasCompleteCounters {
                        return
                    }
                }

                let rowModelKey = existingEntry?.modelKey ?? resolvedModel.modelKey
                let rowHasExplicitModel = existingEntry?.hasExplicitModel ?? resolvedModel.hasExplicitModel
                let rowEvidenceTsMs = existingEntry != nil ? existingEntry?.modelEvidenceTimestampMs : resolvedModel.evidenceTimestampMs

                var entryByDay: [String: CodexAggregateBucket] = [:]
                appendTurn(
                    into: &entryByDay,
                    dayKey: dKey,
                    modelKey: rowModelKey,
                    inTokens: inTokens,
                    outTokens: outTokens,
                    cacheRead: cacheRead,
                    total: total
                )
                let rowPriorPositiveByDay: [String: CodexAggregateBucket]?
                if hasCompleteCounters {
                    if let existingPrior = existingEntry?.priorPositiveCompleteByDay {
                        let existingPriorTokens = existingPrior.values.reduce(0) { AntigravityWireReader.saturatingAdd($0, $1.totalTokens) }
                        rowPriorPositiveByDay = total < existingPriorTokens ? entryByDay : existingPrior
                    } else {
                        rowPriorPositiveByDay = entryByDay
                    }
                } else {
                    rowPriorPositiveByDay = existingEntry?.priorPositiveCompleteByDay
                }
                indexedEntriesByKey[entryKey] = PendingIndexedEntry(
                    stepIndex: stepIndex,
                    createdAt: createdAt,
                    byDay: entryByDay,
                    isExplicitZero: false,
                    priorPositiveCompleteByDay: rowPriorPositiveByDay,
                    dayKey: dKey,
                    hasCompleteCounters: hasCompleteCounters,
                    hasExplicitModel: rowHasExplicitModel,
                    modelEvidenceTimestampMs: rowEvidenceTsMs,
                    modelKey: rowModelKey,
                    inTokens: inTokens,
                    outTokens: outTokens,
                    cacheRead: cacheRead
                )
            } else {
                appendTurn(
                    into: &unindexedByDay,
                    dayKey: dKey,
                    modelKey: resolvedModel.modelKey,
                    inTokens: inTokens,
                    outTokens: outTokens,
                    cacheRead: cacheRead,
                    total: total
                )
            }
        }

        for (entryKey, entry) in indexedEntriesByKey {
            let late = resolveModel(for: entry.createdAt, strictBefore: true)
            guard isStrongerModelEvidence(incomingTsMs: late.evidenceTimestampMs, existingTsMs: entry.modelEvidenceTimestampMs) else {
                continue
            }
            var rebuiltDayMap: [String: CodexAggregateBucket] = [:]
            if !entry.isExplicitZero {
                let total = AntigravityWireReader.saturatingAdd(
                    AntigravityWireReader.saturatingAdd(entry.inTokens, entry.outTokens),
                    entry.cacheRead
                )
                appendTurn(
                    into: &rebuiltDayMap,
                    dayKey: entry.dayKey,
                    modelKey: late.modelKey,
                    inTokens: entry.inTokens,
                    outTokens: entry.outTokens,
                    cacheRead: entry.cacheRead,
                    total: total
                )
            }
            indexedEntriesByKey[entryKey] = PendingIndexedEntry(
                stepIndex: entry.stepIndex,
                createdAt: entry.createdAt,
                byDay: rebuiltDayMap,
                isExplicitZero: entry.isExplicitZero,
                priorPositiveCompleteByDay: entry.priorPositiveCompleteByDay,
                dayKey: entry.dayKey,
                hasCompleteCounters: entry.hasCompleteCounters,
                hasExplicitModel: true,
                modelEvidenceTimestampMs: late.evidenceTimestampMs,
                modelKey: late.modelKey,
                inTokens: entry.inTokens,
                outTokens: entry.outTokens,
                cacheRead: entry.cacheRead
            )
        }

        let indexedEntries = indexedEntriesByKey
            .map {
                AntigravityIndexedTurnEntry(
                    entryKey: $0.key,
                    stepIndex: $0.value.stepIndex,
                    createdAt: $0.value.createdAt,
                    byDay: $0.value.byDay,
                    isExplicitZero: $0.value.isExplicitZero,
                    priorPositiveCompleteByDay: $0.value.priorPositiveCompleteByDay,
                    dayKey: $0.value.dayKey,
                    hasCompleteCounters: $0.value.hasCompleteCounters,
                    hasExplicitModel: $0.value.hasExplicitModel,
                    modelEvidenceTimestampMs: $0.value.modelEvidenceTimestampMs,
                    modelKey: $0.value.modelKey
                )
            }
            .sorted { lhs, rhs in
                if lhs.stepIndex != rhs.stepIndex { return lhs.stepIndex < rhs.stepIndex }
                return lhs.entryKey < rhs.entryKey
            }

        var totalByDay = unindexedByDay
        var indexedSteps: [Int: [String: CodexAggregateBucket]] = [:]
        for entry in indexedEntries where !entry.isExplicitZero {
            for (day, bucket) in entry.byDay where !bucket.models.isEmpty && bucket.totalTokens > 0 {
                totalByDay[day, default: .empty].merge(bucket)
                var stepDays = indexedSteps[entry.stepIndex] ?? [:]
                stepDays[day, default: .empty].merge(bucket)
                indexedSteps[entry.stepIndex] = stepDays
            }
        }

        return AntigravityScannedTranscript(
            totalByDay: totalByDay,
            indexedSteps: indexedSteps,
            indexedEntries: indexedEntries,
            unindexedByDay: unindexedByDay,
            isFallback: Self.isFallbackTranscriptPath(filePath)
        )
    }

    static func extractSelectedModel(from line: String) -> String? {
        guard line.contains("<USER_SETTINGS_CHANGE>") else { return nil }
        let markers = ["changed setting `Model Selection`", "`Model Selection`", "Model Selection changed"]
        guard let markerRange = markers
            .compactMap({ line.range(of: $0, options: .backwards) })
            .max(by: { $0.upperBound < $1.upperBound }) else { return nil }
        let tail = line[markerRange.upperBound...]
        guard let toRange = tail.range(of: " to ") else { return nil }
        let afterTo = tail[toRange.upperBound...]
        let delimiters: [(pattern: String, options: String.CompareOptions)] = [
            (". No need", .caseInsensitive),
            ("\\n", []),
            ("\n", []),
            ("\r", []),
            ("</USER_SETTINGS_CHANGE>", []),
            ("<", [])
        ]
        var endIndex = afterTo.endIndex
        for (pattern, options) in delimiters {
            if let range = afterTo.range(of: pattern, options: options),
               range.lowerBound < endIndex {
                endIndex = range.lowerBound
            }
        }
        let trimmed = String(afterTo[..<endIndex]).trimmingCharacters(in: CharacterSet(charactersIn: ". \t\r\n"))
        return normalizeSelectedModelName(trimmed)
    }

    static func normalizeSelectedModelName(_ raw: String) -> String? {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !cleaned.isEmpty, cleaned != "none" else { return nil }
        // Reject prose/code discussion fragments that mention USER_SETTINGS_CHANGE + Model Selection.
        if cleaned.contains("\"") || cleaned.contains("'") || cleaned.contains("`")
            || cleaned.contains("\\") || cleaned.contains(":") || cleaned.contains("{") || cleaned.contains("}")
            || cleaned.contains("[") || cleaned.contains("]") {
            return nil
        }
        if cleaned.split(whereSeparator: \.isWhitespace).count > 5 {
            return nil
        }
        let withoutParen: String
        if cleaned.hasSuffix(")"), let parenIndex = cleaned.lastIndex(of: "(") {
            let inside = cleaned[cleaned.index(after: parenIndex)..<cleaned.index(before: cleaned.endIndex)]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let allowedEffortChars = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_ "))
            guard !inside.isEmpty,
                  inside.unicodeScalars.allSatisfy({ allowedEffortChars.contains($0) }) else {
                return nil
            }
            withoutParen = String(cleaned[..<parenIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            withoutParen = cleaned
        }
        guard !withoutParen.contains("("), !withoutParen.contains(")") else {
            return nil
        }
        if cleaned.contains("orchestrator") {
            if cleaned.contains("neon") { return "gemini-4-neon" }
            if cleaned.contains("carbon") { return "gemini-4-carbon" }
            if cleaned.contains("hydrogen") { return "gemini-4-hydrogen" }
            if cleaned.contains("flash") { return "gemini-3.8-flash" }
            return "gemini-4-argon"
        }
        if cleaned.contains("gemini 4 neon") || cleaned.contains("gemini-4-neon") {
            return "gemini-4-neon"
        }
        if cleaned.contains("gemini 4 hydrogen") || cleaned.contains("gemini-4-hydrogen") {
            return "gemini-4-hydrogen"
        }
        if cleaned.contains("gemini 4 carbon") || cleaned.contains("gemini-4-carbon") {
            return "gemini-4-carbon"
        }
        if cleaned.contains("gemini 4 argon") || cleaned.contains("gemini-4-argon") {
            return "gemini-4-argon"
        }
        if cleaned.contains("gemini 3.8 flash") || cleaned.contains("gemini-3.8-flash") {
            return "gemini-3.8-flash"
        }
        if cleaned.contains("gemini 3.5 flash") || cleaned.contains("gemini-3.5-flash") {
            return "gemini-3.5-flash-lite"
        }
        if cleaned.contains("gemini 3.1 pro") || cleaned.contains("gemini-3.1-pro") {
            return "gemini-3.1-pro"
        }
        if cleaned.contains("gemini 3 pro") || cleaned.contains("gemini-3-pro") {
            return "gemini-3-pro"
        }
        if cleaned.contains("gemini 2.5 pro") || cleaned.contains("gemini-2.5-pro") {
            return "gemini-2.5-pro"
        }
        if cleaned.contains("gemini 2.5 flash") || cleaned.contains("gemini-2.5-flash") {
            return "gemini-2.5-flash"
        }
        if cleaned.contains("claude opus 5.5") || cleaned.contains("claude-opus-5-5") || cleaned.contains("claude-opus-5.5") {
            return "claude-opus-5.5"
        }
        if cleaned.contains("claude sonnet 5.5") || cleaned.contains("claude-sonnet-5-5") || cleaned.contains("claude-sonnet-5.5") {
            return "claude-sonnet-5.5"
        }
        if cleaned.contains("claude opus 4.6") || cleaned.contains("claude-opus-4-6") || cleaned.contains("claude-opus-4.6") {
            return "claude-opus-4.6"
        }
        if cleaned.contains("claude sonnet 4.6") || cleaned.contains("claude-sonnet-4-6") || cleaned.contains("claude-sonnet-4.6") {
            return "claude-sonnet-4.6"
        }
        if cleaned.contains("claude 3.7 sonnet") || cleaned.contains("claude-3-7-sonnet") || cleaned.contains("claude-3.7-sonnet") {
            return "claude-3.7-sonnet"
        }
        if cleaned.contains("gpt-oss") {
            return "gpt-oss-120b"
        }
        let slug = withoutParen
            .components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-")).inverted)
            .filter { !$0.isEmpty }
            .joined(separator: "-")
            .trimmingCharacters(in: CharacterSet(charactersIn: ".-"))
        let knownPrefixes = ["gemini-", "claude-", "gpt-", "o1", "o3", "o4"]
        guard !slug.isEmpty, knownPrefixes.contains(where: { slug.hasPrefix($0) }) else {
            return nil
        }
        return slug
    }

    // MARK: - Proxy Archive

    func proxyUsageArchivePath() -> String {
        (homeDirectory as NSString)
            .appendingPathComponent(".config/aiusage/usage-archive/proxy-usage-antigravity-v1.json")
    }

    func loadProxyArchive() -> [String: CodexAggregateBucket] {
        let path = proxyUsageArchivePath()
        guard let data = FileManager.default.contents(atPath: path),
              let dto = try? JSONDecoder().decode(ProxyUsageArchiveDTO.self, from: data) else {
            return [:]
        }

        var out: [String: CodexAggregateBucket] = [:]
        for (day, dayDTO) in dto.days {
            var bucket = CodexAggregateBucket.empty
            for (rawModel, modelDTO) in dayDTO.models {
                let modelKey = rawModel.hasSuffix(Self.proxySourceSuffix) ? rawModel : (rawModel + Self.proxySourceSuffix)
                var m = CodexModelAggregate(model: modelKey)
                m.inputTokens = modelDTO.inputTokens
                m.outputTokens = modelDTO.outputTokens
                m.cacheReadTokens = modelDTO.cacheReadTokens
                m.cacheCreateTokens = modelDTO.cacheCreateTokens
                m.totalTokens = AntigravityWireReader.saturatingAdd(
                    AntigravityWireReader.saturatingAdd(modelDTO.inputTokens, modelDTO.outputTokens),
                    AntigravityWireReader.saturatingAdd(modelDTO.cacheReadTokens, modelDTO.cacheCreateTokens)
                )
                m.estimatedCostUsd = modelDTO.costUSD

                bucket.models[modelKey] = m
                bucket.totalTokens = AntigravityWireReader.saturatingAdd(bucket.totalTokens, m.totalTokens)
                bucket.estimatedCostUsd += m.estimatedCostUsd
                bucket.usageRows = AntigravityWireReader.saturatingAdd(bucket.usageRows, modelDTO.requests)
            }
            if !bucket.models.isEmpty {
                out[day] = bucket
            }
        }
        return out
    }
}
