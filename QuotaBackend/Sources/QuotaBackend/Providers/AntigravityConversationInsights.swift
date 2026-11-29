import Foundation
#if canImport(Darwin)
import Darwin
#endif

// MARK: - Public Telemetry & Cache Insights Models

public struct AntigravityContextChild: Equatable, Sendable {
    public let label: String
    public let tokens: Int

    public init(label: String, tokens: Int) {
        self.label = label
        self.tokens = tokens
    }
}

public struct AntigravityContextGroup: Equatable, Sendable, Identifiable {
    public var id: String { label }
    public let label: String
    public let tokens: Int
    public let isChat: Bool
    public let topChildren: [AntigravityContextChild]

    public init(label: String, tokens: Int, isChat: Bool, topChildren: [AntigravityContextChild]) {
        self.label = label
        self.tokens = tokens
        self.isChat = isChat
        self.topChildren = topChildren
    }
}

public struct AntigravityContextBreakdown: Equatable, Sendable {
    public let usedTokens: Int
    public let maxTokens: Int
    public let baseOverheadTokens: Int
    public let chatTokens: Int
    public let overheadGroups: [AntigravityContextGroup]
    public let isPostCompaction: Bool
    public let burnPerTurnTokens: Int?
    public let estimatedTurnsToWarn: Int?

    public var usedPercent: Double {
        guard maxTokens > 0 else { return 0 }
        return min(100, max(0, Double(usedTokens) * 100.0 / Double(maxTokens)))
    }

    public var baseOverheadPercentOfUsed: Double {
        guard usedTokens > 0 else { return 0 }
        return min(100, max(0, Double(baseOverheadTokens) * 100.0 / Double(usedTokens)))
    }

    public var baseOverheadPercentOfMax: Double {
        guard maxTokens > 0 else { return 0 }
        return min(100, max(0, Double(baseOverheadTokens) * 100.0 / Double(maxTokens)))
    }
}

public enum AntigravityCacheDropKind: String, Equatable, Sendable {
    case cleared
    case dropped
    case missed
}

public struct AntigravityCacheDropEvent: Equatable, Sendable, Identifiable {
    public let id: String
    public let conversationId: String
    public let timestamp: Date
    public let model: String
    public let kind: AntigravityCacheDropKind
    public let gapSeconds: Double
    public let previousHitPercent: Double
    public let currentHitPercent: Double
    public let uncachedInputTokens: Int
    public let estimatedWasteUsd: Double
}

public struct AntigravitySessionTelemetry: Equatable, Sendable {
    public let conversationId: String
    public let model: String?
    public let requestCount: Int
    public let inputTokens: Int
    public let cacheReadTokens: Int
    public let outputTokens: Int
    public let cacheHitPercent: Double?
    public let latestRequestAt: Date?
    public let cacheTTLSeconds: TimeInterval
    public let checkpointCount: Int
    public let checkpointTotalTokens: Int
    public let cacheDropCount: Int
    public let estimatedCacheWasteUsd: Double
    public let recentCacheDrops: [AntigravityCacheDropEvent]
    public let contextBreakdown: AntigravityContextBreakdown?

    public func cacheTTLRemaining(at now: Date = Date()) -> TimeInterval? {
        guard let latestRequestAt else { return nil }
        let elapsed = now.timeIntervalSince(latestRequestAt)
        if elapsed < -5 { return nil }
        return max(0, cacheTTLSeconds - max(0, elapsed))
    }
}

public struct AntigravityInsightsSummary: Equatable, Sendable {
    public let windowDays: Int
    public let scannedConversations: Int
    public let totalMatchingConversations: Int
    public let isSampleTruncated: Bool
    public let totalRequests: Int
    public let totalInputTokens: Int
    public let totalCacheReadTokens: Int
    public let overallCacheHitPercent: Double?
    public let checkpointCount: Int
    public let checkpointTotalTokens: Int
    public let cacheDropCount: Int
    public let estimatedCacheWasteUsd: Double
    public let recentCacheDrops: [AntigravityCacheDropEvent]
    public let latestSession: AntigravitySessionTelemetry?

    public static let empty = AntigravityInsightsSummary(
        windowDays: 7,
        scannedConversations: 0,
        totalMatchingConversations: 0,
        isSampleTruncated: false,
        totalRequests: 0,
        totalInputTokens: 0,
        totalCacheReadTokens: 0,
        overallCacheHitPercent: nil,
        checkpointCount: 0,
        checkpointTotalTokens: 0,
        cacheDropCount: 0,
        estimatedCacheWasteUsd: 0,
        recentCacheDrops: [],
        latestSession: nil
    )
}

// MARK: - Overflow-Safe Protobuf Wire Reader

enum AntigravityWireReader {
    enum Value {
        case varint(UInt64)
        case fixed64(UInt64)
        case bytes(Data)
        case fixed32(UInt32)
    }

    static let maxDepth = 8
    static let maxFieldNumber: UInt64 = 0x1FFF_FFFF

    static func decodeFields(_ data: Data, depth: Int = 0) -> [Int: [Value]]? {
        guard depth <= maxDepth else { return nil }
        var out: [Int: [Value]] = [:]
        var offset = 0
        let count = data.count

        while offset < count {
            guard let (tag, afterTag) = readVarint(data, from: offset) else { return nil }
            offset = afterTag
            let fieldNumber = tag >> 3
            let wireType = tag & 0x07
            guard fieldNumber >= 1, fieldNumber <= maxFieldNumber, let key = Int(exactly: fieldNumber) else {
                return nil
            }

            switch wireType {
            case 0:
                guard let (val, afterVal) = readVarint(data, from: offset) else { return nil }
                offset = afterVal
                out[key, default: []].append(.varint(val))
            case 1:
                guard count - offset >= 8 else { return nil }
                var raw: UInt64 = 0
                for i in 0..<8 {
                    raw |= UInt64(data[offset + i]) << (i * 8)
                }
                offset += 8
                out[key, default: []].append(.fixed64(raw))
            case 2:
                guard let (lengthU64, contentStart) = readVarint(data, from: offset) else { return nil }
                let remaining = count - contentStart
                guard remaining >= 0, lengthU64 <= UInt64(remaining), let length = Int(exactly: lengthU64) else {
                    return nil
                }
                let slice = data.subdata(in: contentStart..<(contentStart + length))
                offset = contentStart + length
                out[key, default: []].append(.bytes(slice))
            case 5:
                guard count - offset >= 4 else { return nil }
                var raw: UInt32 = 0
                for i in 0..<4 {
                    raw |= UInt32(data[offset + i]) << (i * 8)
                }
                offset += 4
                out[key, default: []].append(.fixed32(raw))
            default:
                return nil
            }
        }
        return out
    }

    static func readVarint(_ data: Data, from start: Int) -> (UInt64, Int)? {
        var result: UInt64 = 0
        var shift = 0
        var idx = start
        let count = data.count

        while idx < count {
            guard shift < 64 else { return nil }
            let byte = data[idx]
            idx += 1
            // Mirror AntigravityAccountSwitcher.swift:1575+ 10th-byte overflow guard.
            if shift == 63 && byte > 0x01 { return nil }
            result |= UInt64(byte & 0x7F) << shift
            if (byte & 0x80) == 0 {
                return (result, idx)
            }
            shift += 7
        }
        return nil
    }

    static func nested(_ fields: [Int: [Value]]?, _ key: Int, depth: Int) -> [Int: [Value]]? {
        guard let fields, let first = fields[key]?.first, case .bytes(let sub) = first else {
            return nil
        }
        return decodeFields(sub, depth: depth + 1)
    }

    enum OptionalIntField: Equatable {
        case absent
        case valid(Int)
        case invalid
    }

    static func firstInt(_ fields: [Int: [Value]]?, _ key: Int) -> Int? {
        guard let fields, let first = fields[key]?.first, case .varint(let raw) = first else {
            return nil
        }
        return Int(exactly: raw)
    }

    static func optionalInt(_ fields: [Int: [Value]]?, _ key: Int) -> OptionalIntField {
        guard let values = fields?[key], !values.isEmpty else {
            return .absent
        }
        var lastValid: Int?
        for value in values {
            guard case .varint(let raw) = value, let exact = Int(exactly: raw) else {
                return .invalid
            }
            lastValid = exact
        }
        return lastValid.map(OptionalIntField.valid) ?? .invalid
    }

    static func firstString(_ fields: [Int: [Value]]?, _ key: Int) -> String? {
        guard let fields, let first = fields[key]?.first, case .bytes(let data) = first,
              let text = String(data: data, encoding: .utf8) else {
            return nil
        }
        return text
    }

    static func bytesArray(_ fields: [Int: [Value]]?, _ key: Int) -> [Data] {
        guard let values = fields?[key] else { return [] }
        return values.compactMap {
            if case .bytes(let data) = $0 { return data }
            return nil
        }
    }

    static func decodeStepIndices(_ fields: [Int: [Value]]?, _ key: Int) -> [Int] {
        guard let values = fields?[key] else { return [] }
        var indices: [Int] = []
        for value in values {
            switch value {
            case .varint(let raw):
                if let idx = Int(exactly: raw) { indices.append(idx) }
            case .bytes(let packed):
                var pos = 0
                while pos < packed.count {
                    guard let (raw, nextPos) = readVarint(packed, from: pos) else { break }
                    pos = nextPos
                    if let idx = Int(exactly: raw) { indices.append(idx) }
                }
            default:
                break
            }
        }
        return indices
    }

    static func decodeTimestamp(_ data: Data) -> Date? {
        guard let fields = decodeFields(data, depth: 1),
              let seconds = firstInt(fields, 1),
              seconds >= 1_577_836_800, seconds <= 4_102_444_800 else {
            return nil
        }
        let nanos = firstInt(fields, 2) ?? 0
        guard nanos >= 0, nanos < 1_000_000_000 else { return nil }
        return Date(timeIntervalSince1970: Double(seconds) + Double(nanos) / 1_000_000_000.0)
    }

    static func checkedSum(_ values: [Int]) -> Int? {
        var total = 0
        for val in values {
            guard val >= 0 else { return nil }
            let (next, overflow) = total.addingReportingOverflow(val)
            if overflow { return nil }
            total = next
        }
        return total
    }

    static func saturatingAdd(_ lhs: Int, _ rhs: Int) -> Int {
        let (next, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? Int.max : next
    }
}

// MARK: - Read-Only Insights Reader Actor

public actor AntigravityTelemetryInsightsReader {
    public static let shared = AntigravityTelemetryInsightsReader()

    static let defaultCacheTTLSeconds: TimeInterval = 300
    private static let maxCachedConversations = 128
    private static let maxSummaryConversations = 80
    private static let knownModelEnumFallback: [Int: String] = [
        1525: "gemini-4-hydrogen",
        1535: "gemini-4-neon"
    ]

    struct DBFileStamp: Equatable {
        let dbMtime: TimeInterval
        let dbSize: Int64
        let walMtime: TimeInterval
        let walSize: Int64
        let fileNumber: UInt64
    }

    struct RawGeneration: Equatable {
        let index: Int
        let stepIndices: [Int]
        let minStepIndex: Int?
        let maxStepIndex: Int?
        let timestamp: Date?
        let model: String
        let modelEnum: Int?
        let requestId: String
        let error: String
        let inputTokens: Int
        let cacheReadTokens: Int
        let outputTokens: Int
        let contextUsedTokens: Int
        let contextMaxTokens: Int
        let contextGroups: [AntigravityContextGroup]
    }

    struct RawCheckpoint: Equatable {
        let stepIndex: Int
        let timestamp: Date?
        let model: String
        let inputTokens: Int
        let cacheReadTokens: Int
        let outputTokens: Int
        let overlapsGenMetadata: Bool
        var totalTokens: Int? {
            AntigravityWireReader.checkedSum([inputTokens, cacheReadTokens, outputTokens])
        }
    }

    struct ParsedConversation: Equatable {
        let conversationId: String
        let dbModifiedAt: Date
        let generations: [RawGeneration]
        let checkpointSteps: [Int]
        let latestCompletedCheckpointIdx: Int?
        let checkpoints: [RawCheckpoint]
        let allCompletedCheckpoints: [RawCheckpoint]
        let checkpointSchemaAuthoritative: Bool
        let latestModel: String?
    }

    private var cache: [String: (stamp: DBFileStamp, parsed: ParsedConversation)] = [:]
    private var cacheOrder: [String] = []

    public init() {}

    // MARK: - Public API

    public func readSession(
        conversationId: String,
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> AntigravitySessionTelemetry? {
        let now = Date()
        for dir in Self.conversationDirectories(homeDirectory: homeDirectory) {
            if let result = readSession(conversationId: conversationId, conversationsDirectory: dir, now: now) {
                return result
            }
        }
        return nil
    }

    public func readSession(
        conversationId: String,
        conversationsDirectory: String,
        now: Date = Date()
    ) -> AntigravitySessionTelemetry? {
        guard let dbPath = Self.validatedDBPath(conversationId: conversationId, conversationsDirectory: conversationsDirectory),
              let parsed = loadConversation(conversationId: conversationId, dbPath: dbPath) else {
            return nil
        }
        return Self.buildSessionTelemetry(from: parsed, cutoff: nil, now: now)
    }

    public func readSummary(
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
        windowDays: Int = 7,
        now: Date = Date()
    ) -> AntigravityInsightsSummary {
        let days = max(1, windowDays)
        let cutoff = Calendar(identifier: .gregorian).date(byAdding: .day, value: -days, to: now)
            ?? now.addingTimeInterval(-Double(days) * 86_400)

        let discovered = Self.discoverDatabaseFiles(
            homeDirectory: homeDirectory,
            modifiedAfter: cutoff,
            limit: Self.maxSummaryConversations
        )
        let candidates = discovered.entries
        let totalMatching = discovered.totalMatching
        let isTruncated = totalMatching > candidates.count
        guard !candidates.isEmpty else {
            return AntigravityInsightsSummary(
                windowDays: days,
                scannedConversations: 0,
                totalMatchingConversations: totalMatching,
                isSampleTruncated: false,
                totalRequests: 0,
                totalInputTokens: 0,
                totalCacheReadTokens: 0,
                overallCacheHitPercent: nil,
                checkpointCount: 0,
                checkpointTotalTokens: 0,
                cacheDropCount: 0,
                estimatedCacheWasteUsd: 0,
                recentCacheDrops: [],
                latestSession: nil
            )
        }

        var scanned = 0
        var totalRequests = 0
        var totalInput = 0
        var totalCacheRead = 0
        var totalCheckpoints = 0
        var totalCheckpointTokens = 0
        var totalDrops = 0
        var totalWasteUsd = 0.0
        var allDrops: [AntigravityCacheDropEvent] = []
        var latestSession: AntigravitySessionTelemetry?
        var latestSessionOrderDate: Date = .distantPast

        for item in candidates {
            guard let parsed = loadConversation(conversationId: item.conversationId, dbPath: item.dbPath) else { continue }
            scanned += 1
            let session = Self.buildSessionTelemetry(from: parsed, cutoff: cutoff, now: now)
            totalRequests = AntigravityWireReader.saturatingAdd(totalRequests, session.requestCount)
            totalInput = AntigravityWireReader.saturatingAdd(totalInput, session.inputTokens)
            totalCacheRead = AntigravityWireReader.saturatingAdd(totalCacheRead, session.cacheReadTokens)
            totalCheckpoints = AntigravityWireReader.saturatingAdd(totalCheckpoints, session.checkpointCount)
            totalCheckpointTokens = AntigravityWireReader.saturatingAdd(totalCheckpointTokens, session.checkpointTotalTokens)
            totalDrops = AntigravityWireReader.saturatingAdd(totalDrops, session.cacheDropCount)
            totalWasteUsd += session.estimatedCacheWasteUsd
            allDrops.append(contentsOf: session.recentCacheDrops)

            let candidateDate = session.latestRequestAt ?? parsed.dbModifiedAt
            if session.requestCount > 0 || session.contextBreakdown != nil {
                if latestSession == nil || candidateDate > latestSessionOrderDate {
                    latestSession = session
                    latestSessionOrderDate = candidateDate
                }
            }
        }

        let totalIn = AntigravityWireReader.saturatingAdd(totalInput, totalCacheRead)
        let overallHit = totalIn > 0 ? (Double(totalCacheRead) * 100.0 / Double(totalIn)) : nil
        let sortedDrops = allDrops
            .sorted { $0.timestamp != $1.timestamp ? $0.timestamp > $1.timestamp : $0.id < $1.id }
            .prefix(5)

        return AntigravityInsightsSummary(
            windowDays: days,
            scannedConversations: scanned,
            totalMatchingConversations: totalMatching,
            isSampleTruncated: isTruncated,
            totalRequests: totalRequests,
            totalInputTokens: totalInput,
            totalCacheReadTokens: totalCacheRead,
            overallCacheHitPercent: overallHit,
            checkpointCount: totalCheckpoints,
            checkpointTotalTokens: totalCheckpointTokens,
            cacheDropCount: totalDrops,
            estimatedCacheWasteUsd: totalWasteUsd,
            recentCacheDrops: Array(sortedDrops),
            latestSession: latestSession
        )
    }

    // MARK: - Internal Integration with AntigravityCostProvider

    struct CheckpointConversationUpdate: Sendable {
        let stepsByIndex: [Int: [String: CodexAggregateBucket]]
        let stepTimestampsByIndex: [Int: Date]
        let isAuthoritative: Bool
    }

    struct CheckpointScanResult: Sendable {
        let updatesByConvKey: [String: CheckpointConversationUpdate]
        let failedRetryKeys: Set<String>
        let resolvedRetryKeys: Set<String>
        let discoveredConvKeys: Set<String>
    }

    func readCheckpointBucketsByConversation(
        homeDirectory: String,
        timeZone: TimeZone,
        scanWindowCutoff: Date?,
        alwaysIncludeKeys: Set<String> = []
    ) -> CheckpointScanResult {
        let cal: Calendar = {
            var c = Calendar(identifier: .gregorian)
            c.timeZone = timeZone
            return c
        }()

        func dayKey(_ date: Date) -> String {
            let comps = cal.dateComponents([.year, .month, .day], from: date)
            return String(format: "%04d-%02d-%02d", comps.year ?? 1970, comps.month ?? 1, comps.day ?? 1)
        }

        let candidates = Self.discoverDatabaseFiles(
            homeDirectory: homeDirectory,
            modifiedAfter: scanWindowCutoff,
            limit: nil,
            alwaysIncludeKeys: alwaysIncludeKeys
        ).entries
        var updatesByConvKey: [String: CheckpointConversationUpdate] = [:]
        var failedRetryKeys = Set<String>()
        var resolvedRetryKeys = Set<String>()
        var discoveredConvKeys = Set<String>()

        for item in candidates {
            let convKey = "\(item.sourceTag):\(item.conversationId)"
            discoveredConvKeys.insert(convKey)

            // Only emit reconciliation entries for DBs we actually opened and parsed;
            // unreadable/locked DBs stay absent and are queued for retry after unlock.
            guard let parsed = loadConversation(conversationId: item.conversationId, dbPath: item.dbPath) else {
                failedRetryKeys.insert(convKey)
                continue
            }
            resolvedRetryKeys.insert(convKey)

            var stepsByIndex: [Int: [String: CodexAggregateBucket]] = [:]
            var stepTimestampsByIndex: [Int: Date] = [:]
            for cp in parsed.allCompletedCheckpoints {
                let effectiveDate = cp.timestamp ?? parsed.dbModifiedAt
                guard let total = cp.totalTokens, total > 0 else { continue }
                let dKey = dayKey(effectiveDate)
                let modelKey = cp.model + AntigravityCostProvider.nonProxySourceSuffix
                if let ts = cp.timestamp {
                    stepTimestampsByIndex[cp.stepIndex] = stepTimestampsByIndex[cp.stepIndex].map { max($0, ts) } ?? ts
                }
                var dayMap = stepsByIndex[cp.stepIndex] ?? [:]
                var bucket = dayMap[dKey] ?? .empty
                var modelAgg = bucket.models[modelKey] ?? CodexModelAggregate(model: modelKey)
                modelAgg.inputTokens = AntigravityWireReader.saturatingAdd(modelAgg.inputTokens, cp.inputTokens)
                modelAgg.outputTokens = AntigravityWireReader.saturatingAdd(modelAgg.outputTokens, cp.outputTokens)
                modelAgg.cacheReadTokens = AntigravityWireReader.saturatingAdd(modelAgg.cacheReadTokens, cp.cacheReadTokens)
                modelAgg.totalTokens = AntigravityWireReader.saturatingAdd(modelAgg.totalTokens, total)
                modelAgg.estimatedCostUsd = 0
                bucket.models[modelKey] = modelAgg
                bucket.totalTokens = AntigravityWireReader.saturatingAdd(bucket.totalTokens, total)
                bucket.usageRows = AntigravityWireReader.saturatingAdd(bucket.usageRows, 1)
                dayMap[dKey] = bucket
                stepsByIndex[cp.stepIndex] = dayMap
            }
            updatesByConvKey[convKey] = CheckpointConversationUpdate(
                stepsByIndex: stepsByIndex,
                stepTimestampsByIndex: stepTimestampsByIndex,
                isAuthoritative: parsed.checkpointSchemaAuthoritative
            )
        }
        return CheckpointScanResult(
            updatesByConvKey: updatesByConvKey,
            failedRetryKeys: failedRetryKeys,
            resolvedRetryKeys: resolvedRetryKeys,
            discoveredConvKeys: discoveredConvKeys
        )
    }

    // MARK: - File Discovery & Symlink Confinement

    static func isValidConversationId(_ id: String) -> Bool {
        guard !id.isEmpty, id.count <= 128 else { return false }
        let scalars = Array(id.unicodeScalars)
        guard let first = scalars.first,
              (first.isASCII && (first.properties.isAlphabetic || CharacterSet.decimalDigits.contains(first))) else {
            return false
        }
        return scalars.allSatisfy { s in
            s.isASCII && (s.properties.isAlphabetic || CharacterSet.decimalDigits.contains(s) || s == "_" || s == "-")
        }
    }

    static func validatedDBPath(conversationId: String, conversationsDirectory: String) -> String? {
        guard isValidConversationId(conversationId) else { return nil }
        let dirURL = URL(fileURLWithPath: conversationsDirectory).resolvingSymlinksInPath()
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dirURL.path, isDirectory: &isDir), isDir.boolValue else {
            return nil
        }
        let candidate = dirURL.appendingPathComponent("\(conversationId).db", isDirectory: false)
        guard FileManager.default.fileExists(atPath: candidate.path) else { return nil }
        let resolvedDB = candidate.resolvingSymlinksInPath().path
        let prefix = dirURL.path.hasSuffix("/") ? dirURL.path : dirURL.path + "/"
        guard resolvedDB.hasPrefix(prefix) else { return nil }
        return resolvedDB
    }

    static func conversationDirectories(homeDirectory: String) -> [String] {
        let candidates = [
            (homeDirectory as NSString).appendingPathComponent(".gemini/antigravity/conversations"),
            (homeDirectory as NSString).appendingPathComponent(".gemini/antigravity-cli/conversations")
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

    private struct DBFileEntry {
        let conversationId: String
        let dbPath: String
        let sourceTag: String
        let modifiedAt: Date
    }

    private static func discoverDatabaseFiles(
        homeDirectory: String,
        modifiedAfter cutoff: Date?,
        limit: Int?,
        alwaysIncludeKeys: Set<String> = []
    ) -> (entries: [DBFileEntry], totalMatching: Int) {
        let fm = FileManager.default
        let roots: [(tag: String, path: String)] = [
            ("desktop", (homeDirectory as NSString).appendingPathComponent(".gemini/antigravity/conversations")),
            ("cli", (homeDirectory as NSString).appendingPathComponent(".gemini/antigravity-cli/conversations"))
        ]
        var entries: [DBFileEntry] = []
        var seenResolved = Set<String>()

        for (tag, dir) in roots {
            let resolvedDir = URL(fileURLWithPath: dir).resolvingSymlinksInPath().path
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: resolvedDir, isDirectory: &isDir), isDir.boolValue,
                  let names = try? fm.contentsOfDirectory(atPath: resolvedDir) else {
                continue
            }
            for name in names where name.hasSuffix(".db") {
                let convId = String(name.dropLast(3))
                guard let resolvedDB = validatedDBPath(conversationId: convId, conversationsDirectory: resolvedDir),
                      seenResolved.insert(resolvedDB).inserted,
                      let mtime = effectiveModificationDate(dbPath: resolvedDB) else {
                    continue
                }
                let convKey = "\(tag):\(convId)"
                if let cutoff, mtime < cutoff, !alwaysIncludeKeys.contains(convKey) { continue }
                entries.append(DBFileEntry(conversationId: convId, dbPath: resolvedDB, sourceTag: tag, modifiedAt: mtime))
            }
        }

        entries.sort { $0.modifiedAt > $1.modifiedAt }
        let totalMatching = entries.count
        if let limit, totalMatching > limit {
            return (Array(entries.prefix(limit)), totalMatching)
        }
        return (entries, totalMatching)
    }

    private static func effectiveModificationDate(dbPath: String) -> Date? {
        let fm = FileManager.default
        let dbAttrs = try? fm.attributesOfItem(atPath: dbPath)
        let dbDate = dbAttrs?[.modificationDate] as? Date
        let walDate = (try? fm.attributesOfItem(atPath: dbPath + "-wal"))?[.modificationDate] as? Date
        switch (dbDate, walDate) {
        case let (a?, b?): return max(a, b)
        case let (a?, nil): return a
        case let (nil, b?): return b
        case (nil, nil): return nil
        }
    }

    private static func makeStamp(dbPath: String) -> (stamp: DBFileStamp, modifiedAt: Date)? {
        let fm = FileManager.default
        guard let dbAttrs = try? fm.attributesOfItem(atPath: dbPath),
              let dbSize = (dbAttrs[.size] as? NSNumber)?.int64Value,
              let dbDate = dbAttrs[.modificationDate] as? Date else {
            return nil
        }
        let fileNumber = (dbAttrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        let walAttrs = try? fm.attributesOfItem(atPath: dbPath + "-wal")
        let walSize = (walAttrs?[.size] as? NSNumber)?.int64Value ?? 0
        let walDate = walAttrs?[.modificationDate] as? Date
        let stamp = DBFileStamp(
            dbMtime: dbDate.timeIntervalSinceReferenceDate,
            dbSize: dbSize,
            walMtime: walDate?.timeIntervalSinceReferenceDate ?? 0,
            walSize: walSize,
            fileNumber: fileNumber
        )
        let latestMod = walDate.map { max($0, dbDate) } ?? dbDate
        return (stamp, latestMod)
    }

    private func loadConversation(conversationId: String, dbPath: String) -> ParsedConversation? {
        guard let (stamp, modifiedAt) = Self.makeStamp(dbPath: dbPath) else { return nil }
        if let cached = cache[dbPath], cached.stamp == stamp {
            return cached.parsed
        }
        guard let parsed = Self.parseSQLiteDatabase(conversationId: conversationId, dbPath: dbPath, modifiedAt: modifiedAt) else {
            cache.removeValue(forKey: dbPath)
            return nil
        }
        cache[dbPath] = (stamp, parsed)
        cacheOrder.removeAll { $0 == dbPath }
        cacheOrder.append(dbPath)
        if cacheOrder.count > Self.maxCachedConversations, let oldest = cacheOrder.first {
            cacheOrder.removeFirst()
            cache.removeValue(forKey: oldest)
        }
        return parsed
    }

    // MARK: - SQLite Parsing (Strictly Read-Only, Single Connection)

    static func parseSQLiteDatabase(
        conversationId: String,
        dbPath: String,
        modifiedAt: Date
    ) -> ParsedConversation? {
        guard let db = SessionSQLite(path: dbPath, strictNoImmutable: true) else { return nil }
        guard db.tableExists("gen_metadata") || db.tableExists("steps") else { return nil }

        // 1. Parse steps for timestamps and CHECKPOINT (step_type = 23) rows.
        var stepTimes: [Int: (created: Date?, completed: Date?)] = [:]
        var checkpointSteps: [Int] = []
        var latestCompletedCheckpointIdx: Int?
        var rawCheckpointRows: [(idx: Int, metadata: Data)] = []
        var checkpointSchemaAuthoritative = false

        if db.tableExists("steps") {
            let cols = db.columns(of: "steps")
            let hasStepType = cols.contains("step_type")
            let hasStatus = cols.contains("status")
            let hasMetadata = cols.contains("metadata")
            checkpointSchemaAuthoritative = cols.contains("idx") && hasStepType && hasMetadata
            let selectCols = [
                "idx",
                hasStepType ? "step_type" : nil,
                hasStatus ? "status" : nil,
                hasMetadata ? "metadata" : nil
            ].compactMap { $0 }.joined(separator: ", ")

            let ok = db.query("SELECT \(selectCols) FROM steps ORDER BY idx ASC") { row in
                guard let idx64 = row.int64("idx"), let stepIdx = Int(exactly: idx64) else {
                    if hasStepType, row.int64("step_type") == 23 {
                        checkpointSchemaAuthoritative = false
                    }
                    return
                }
                let metadata = hasMetadata ? (row.data("metadata") ?? Data()) : Data()
                let mf = metadata.isEmpty ? nil : AntigravityWireReader.decodeFields(metadata)

                let created = AntigravityWireReader.bytesArray(mf, 1).first.flatMap(AntigravityWireReader.decodeTimestamp)
                let completed = (AntigravityWireReader.bytesArray(mf, 8).first ?? AntigravityWireReader.bytesArray(mf, 7).first)
                    .flatMap(AntigravityWireReader.decodeTimestamp)
                stepTimes[stepIdx] = (created, completed)

                if hasStepType, row.int64("step_type") == 23 {
                    checkpointSteps.append(stepIdx)
                    let isCompleted = !hasStatus || row.int64("status") == 3
                    if isCompleted {
                        latestCompletedCheckpointIdx = max(latestCompletedCheckpointIdx ?? stepIdx, stepIdx)
                        if metadata.isEmpty {
                            checkpointSchemaAuthoritative = false
                        } else {
                            rawCheckpointRows.append((stepIdx, metadata))
                        }
                    }
                }
            }
            if !ok { return nil }
        }

        // 2. Parse gen_metadata rows.
        var generations: [RawGeneration] = []
        var genStepIndices = Set<Int>()
        var genRequestIds = Set<String>()
        var enumToModel: [Int: String] = [:]
        var lastKnownModel: String?

        if db.tableExists("gen_metadata") {
            let ok = db.query("SELECT idx, data FROM gen_metadata ORDER BY idx ASC") { row in
                guard let idx64 = row.int64("idx"), let genIdx = Int(exactly: idx64),
                      let data = row.data("data"), !data.isEmpty,
                      let gen = AntigravityWireReader.decodeFields(data),
                      let chat = AntigravityWireReader.nested(gen, 1, depth: 0) else {
                    return
                }
                let usage = AntigravityWireReader.nested(chat, 4, depth: 1)
                let start = AntigravityWireReader.nested(chat, 9, depth: 1)
                let context = AntigravityWireReader.nested(start, 10, depth: 2)
                let breakdown = AntigravityWireReader.nested(context, 3, depth: 3)

                let stepIndices = AntigravityWireReader.decodeStepIndices(gen, 2)
                for sIdx in stepIndices { genStepIndices.insert(sIdx) }

                let modelEnum = AntigravityWireReader.firstInt(chat, 3)
                let modelRaw = AntigravityWireReader.firstString(chat, 21) ?? AntigravityWireReader.firstString(chat, 19) ?? ""
                let normalizedModel = Self.normalizeModel(modelRaw) ?? (modelEnum.flatMap { enumToModel[$0] ?? knownModelEnumFallback[$0] }) ?? ""
                if !normalizedModel.isEmpty {
                    lastKnownModel = normalizedModel
                    if let modelEnum, modelEnum > 0, enumToModel[modelEnum] == nil {
                        enumToModel[modelEnum] = normalizedModel
                    }
                }

                let error = AntigravityWireReader.firstString(gen, 5) ?? ""
                var requestId = ""
                for entryData in AntigravityWireReader.bytesArray(chat, 20) {
                    if let entry = AntigravityWireReader.decodeFields(entryData, depth: 2),
                       AntigravityWireReader.firstString(entry, 1) == "request_id",
                       let reqVal = AntigravityWireReader.firstString(entry, 2), !reqVal.isEmpty {
                        requestId = reqVal
                        genRequestIds.insert(reqVal)
                        break
                    }
                }

                let inTok = max(0, AntigravityWireReader.firstInt(usage, 2) ?? 0)
                let outTok = max(0, AntigravityWireReader.firstInt(usage, 3) ?? 0)
                let cacheTok = max(0, AntigravityWireReader.firstInt(usage, 5) ?? 0)
                let usedTok = max(0, AntigravityWireReader.firstInt(context, 1) ?? 0)
                let maxTok = max(0, AntigravityWireReader.firstInt(context, 4) ?? 0)

                var contextGroups: [AntigravityContextGroup] = []
                if maxTok > 0 {
                    for gData in AntigravityWireReader.bytesArray(breakdown, 1) {
                        guard let gf = AntigravityWireReader.decodeFields(gData, depth: 4) else { continue }
                        let label = (AntigravityWireReader.firstString(gf, 1) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        let tokens = max(0, AntigravityWireReader.firstInt(gf, 4) ?? 0)
                        guard !label.isEmpty || tokens > 0 else { continue }
                        let kids: [AntigravityContextChild] = AntigravityWireReader.bytesArray(gf, 5).compactMap { kData in
                            guard let kf = AntigravityWireReader.decodeFields(kData, depth: 5) else { return nil }
                            let kLabel = (AntigravityWireReader.firstString(kf, 1) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                            let kTokens = max(0, AntigravityWireReader.firstInt(kf, 3) ?? 0)
                            guard !kLabel.isEmpty, kTokens > 0 else { return nil }
                            return AntigravityContextChild(label: kLabel, tokens: kTokens)
                        }
                        .sorted { $0.tokens > $1.tokens }
                        let isChat = label.lowercased().contains("chat")
                        contextGroups.append(AntigravityContextGroup(
                            label: label.isEmpty ? "Other" : label,
                            tokens: tokens,
                            isChat: isChat,
                            topChildren: Array(kids.prefix(6))
                        ))
                    }
                }

                guard !normalizedModel.isEmpty || !error.isEmpty || outTok > 0 || inTok > 0 || cacheTok > 0 || maxTok > 0 else {
                    return
                }

                let timestamps = stepIndices.compactMap { stepTimes[$0]?.created }
                let earliestTimestamp = timestamps.min()

                generations.append(RawGeneration(
                    index: genIdx,
                    stepIndices: stepIndices,
                    minStepIndex: stepIndices.min(),
                    maxStepIndex: stepIndices.max(),
                    timestamp: earliestTimestamp,
                    model: normalizedModel.isEmpty ? (lastKnownModel ?? "gemini-3.8-flash") : normalizedModel,
                    modelEnum: modelEnum,
                    requestId: requestId,
                    error: error,
                    inputTokens: inTok,
                    cacheReadTokens: cacheTok,
                    outputTokens: outTok,
                    contextUsedTokens: usedTok,
                    contextMaxTokens: maxTok,
                    contextGroups: contextGroups
                ))
            }
            if !ok { return nil }
        }

        // 3. Extract & deduplicate CHECKPOINT compaction calls (steps.metadata field 9 / fallback 28.2).
        var checkpoints: [RawCheckpoint] = []
        var allCompletedCheckpoints: [RawCheckpoint] = []
        for (stepIdx, metaData) in rawCheckpointRows {
            guard let mf = AntigravityWireReader.decodeFields(metaData) else {
                checkpointSchemaAuthoritative = false
                continue
            }
            let hasField9 = mf[9]?.isEmpty == false
            let field9 = AntigravityWireReader.nested(mf, 9, depth: 0)
            let hasField28 = mf[28]?.isEmpty == false
            let field28 = AntigravityWireReader.nested(mf, 28, depth: 0)
            let hasField28_2 = field28?[2]?.isEmpty == false
            let field28_2 = AntigravityWireReader.nested(field28, 2, depth: 1)
            if (hasField9 && field9 == nil) || (hasField28 && field28 == nil) || (hasField28_2 && field28_2 == nil) {
                checkpointSchemaAuthoritative = false
            }
            let usageFields = field9 ?? field28_2
            guard let usageFields else {
                checkpointSchemaAuthoritative = false
                continue
            }

            let cpReqId = AntigravityWireReader.firstString(usageFields, 20)
            let overlapsGen = genStepIndices.contains(stepIdx)
                || (cpReqId.map { !$0.isEmpty && genRequestIds.contains($0) } ?? false)

            let inField = AntigravityWireReader.optionalInt(usageFields, 2)
            let outField = AntigravityWireReader.optionalInt(usageFields, 3)
            let cacheField = AntigravityWireReader.optionalInt(usageFields, 5)
            guard case let .valid(inTok) = (inField == .absent ? .valid(0) : inField),
                  case let .valid(outTok) = (outField == .absent ? .valid(0) : outField),
                  case let .valid(cacheTok) = (cacheField == .absent ? .valid(0) : cacheField),
                  inTok >= 0, outTok >= 0, cacheTok >= 0,
                  let total = AntigravityWireReader.checkedSum([inTok, outTok, cacheTok]) else {
                checkpointSchemaAuthoritative = false
                continue
            }
            guard total > 0 else { continue }

            let modelEnum = AntigravityWireReader.firstInt(field9, 1)
                ?? AntigravityWireReader.firstInt(field28_2, 1)
                ?? 0
            let model = (modelEnum > 0 ? (enumToModel[modelEnum] ?? knownModelEnumFallback[modelEnum]) : nil)
                ?? lastKnownModel
                ?? "gemini-3.8-flash"

            let ts = stepTimes[stepIdx]?.created ?? stepTimes[stepIdx]?.completed
            let cp = RawCheckpoint(
                stepIndex: stepIdx,
                timestamp: ts,
                model: model,
                inputTokens: inTok,
                cacheReadTokens: cacheTok,
                outputTokens: outTok,
                overlapsGenMetadata: overlapsGen
            )
            allCompletedCheckpoints.append(cp)
            if !overlapsGen {
                checkpoints.append(cp)
            }
        }

        return ParsedConversation(
            conversationId: conversationId,
            dbModifiedAt: modifiedAt,
            generations: generations,
            checkpointSteps: checkpointSteps.sorted(),
            latestCompletedCheckpointIdx: latestCompletedCheckpointIdx,
            checkpoints: checkpoints,
            allCompletedCheckpoints: allCompletedCheckpoints,
            checkpointSchemaAuthoritative: checkpointSchemaAuthoritative,
            latestModel: lastKnownModel
        )
    }

    // MARK: - Metric Computation

    static func buildSessionTelemetry(
        from parsed: ParsedConversation,
        cutoff: Date?,
        now: Date
    ) -> AntigravitySessionTelemetry {
        let filteredGens: [RawGeneration] = parsed.generations.filter { gen in
            guard let cutoff else { return true }
            let ts = gen.timestamp ?? parsed.dbModifiedAt
            return ts >= cutoff
        }

        let filteredCheckpoints: [RawCheckpoint] = parsed.checkpoints.filter { cp in
            guard let cutoff else { return true }
            let ts = cp.timestamp ?? parsed.dbModifiedAt
            return ts >= cutoff
        }

        let inputTokens = filteredGens.reduce(0) { AntigravityWireReader.saturatingAdd($0, $1.inputTokens) }
        let cacheReadTokens = filteredGens.reduce(0) { AntigravityWireReader.saturatingAdd($0, $1.cacheReadTokens) }
        let outputTokens = filteredGens.reduce(0) { AntigravityWireReader.saturatingAdd($0, $1.outputTokens) }
        let totalIn = AntigravityWireReader.saturatingAdd(inputTokens, cacheReadTokens)
        let cacheHitPercent = totalIn > 0 ? (Double(cacheReadTokens) * 100.0 / Double(totalIn)) : nil

        let cpInput = filteredCheckpoints.reduce(0) { AntigravityWireReader.saturatingAdd($0, $1.inputTokens) }
        let cpCache = filteredCheckpoints.reduce(0) { AntigravityWireReader.saturatingAdd($0, $1.cacheReadTokens) }
        let cpOutput = filteredCheckpoints.reduce(0) { AntigravityWireReader.saturatingAdd($0, $1.outputTokens) }
        let cpTotalTokens = AntigravityWireReader.saturatingAdd(
            AntigravityWireReader.saturatingAdd(cpInput, cpCache),
            cpOutput
        )

        let drops = detectCacheDrops(
            conversationId: parsed.conversationId,
            generations: filteredGens,
            checkpointSteps: parsed.checkpointSteps
        )
        let wasteUsd = drops.reduce(0.0) { $0 + $1.estimatedWasteUsd }

        let latestRequestAt = parsed.generations.compactMap(\.timestamp).max()
        let latestModel = parsed.latestModel ?? filteredGens.last?.model
        let contextBreakdown = computeContextBreakdown(from: parsed)

        return AntigravitySessionTelemetry(
            conversationId: parsed.conversationId,
            model: latestModel,
            requestCount: filteredGens.count,
            inputTokens: inputTokens,
            cacheReadTokens: cacheReadTokens,
            outputTokens: outputTokens,
            cacheHitPercent: cacheHitPercent,
            latestRequestAt: latestRequestAt,
            cacheTTLSeconds: defaultCacheTTLSeconds,
            checkpointCount: filteredCheckpoints.count,
            checkpointTotalTokens: cpTotalTokens,
            cacheDropCount: drops.count,
            estimatedCacheWasteUsd: wasteUsd,
            recentCacheDrops: drops.sorted { $0.timestamp > $1.timestamp },
            contextBreakdown: contextBreakdown
        )
    }

    static func computeContextBreakdown(from parsed: ParsedConversation) -> AntigravityContextBreakdown? {
        guard let latestWithCtx = parsed.generations.last(where: { $0.contextMaxTokens > 0 }) else {
            return nil
        }
        let maxTokens = latestWithCtx.contextMaxTokens
        let usedTokens = latestWithCtx.contextUsedTokens
        let overheadGroups = latestWithCtx.contextGroups
            .filter { !$0.isChat && $0.tokens > 0 }
            .sorted { $0.tokens > $1.tokens }
        let baseOverheadTokens = overheadGroups.reduce(0) { AntigravityWireReader.saturatingAdd($0, $1.tokens) }
        let explicitChat = latestWithCtx.contextGroups
            .filter { $0.isChat }
            .reduce(0) { AntigravityWireReader.saturatingAdd($0, $1.tokens) }
        let chatTokens = explicitChat > 0 ? explicitChat : max(0, usedTokens - baseOverheadTokens)

        let latestCpIdx = parsed.latestCompletedCheckpointIdx
        let latestGenMaxStep = latestWithCtx.maxStepIndex ?? -1
        let isPostCompaction = latestCpIdx.map { $0 > latestGenMaxStep } ?? false

        // Burn-rate forecast from generations strictly after latest completed checkpoint.
        let postCpGens = parsed.generations.filter { gen in
            guard gen.contextUsedTokens > 0 else { return false }
            guard let latestCpIdx else { return true }
            return (gen.minStepIndex ?? Int.min) > latestCpIdx
        }

        var burnPerTurn: Int?
        var estTurnsToWarn: Int?
        if postCpGens.count >= 2,
           let firstUsed = postCpGens.first?.contextUsedTokens,
           let lastUsed = postCpGens.last?.contextUsedTokens,
           lastUsed > firstUsed {
            let avgGrowth = (lastUsed - firstUsed) / (postCpGens.count - 1)
            if avgGrowth > 0 {
                burnPerTurn = avgGrowth
                let warnThreshold = Int(Double(maxTokens) * 0.80)
                if lastUsed >= warnThreshold {
                    estTurnsToWarn = 0
                } else {
                    let remaining = warnThreshold - lastUsed
                    estTurnsToWarn = remaining > 0 ? ((remaining - 1) / avgGrowth) + 1 : 0
                }
            }
        }

        return AntigravityContextBreakdown(
            usedTokens: usedTokens,
            maxTokens: maxTokens,
            baseOverheadTokens: baseOverheadTokens,
            chatTokens: chatTokens,
            overheadGroups: overheadGroups,
            isPostCompaction: isPostCompaction,
            burnPerTurnTokens: burnPerTurn,
            estimatedTurnsToWarn: estTurnsToWarn
        )
    }

    static func detectCacheDrops(
        conversationId: String,
        generations: [RawGeneration],
        checkpointSteps: [Int],
        maxGapSeconds: TimeInterval = 180,
        minPrevCache: Int = 4_000,
        minPrevHitPercent: Double = 50.0,
        minCurInput: Int = 4_000,
        minMissedInput: Int = 16_000,
        minKeepRatio: Double = 0.6
    ) -> [AntigravityCacheDropEvent] {
        let ordered = generations
            .filter { $0.error.isEmpty && $0.timestamp != nil }
            .sorted { lhs, rhs in
                let lt = lhs.timestamp!
                let rt = rhs.timestamp!
                if lt != rt { return lt < rt }
                return lhs.index < rhs.index
            }
        guard !ordered.isEmpty else { return [] }

        var lastCacheHitAtByModel: [String: Date] = [:]

        struct PrevState {
            let timestamp: Date
            let maxStepIndex: Int
            let cache: Int
            let hit: Double
            let totalIn: Int
            let wasAnomalous: Bool
        }

        var lastByModel: [String: PrevState] = [:]
        var events: [AntigravityCacheDropEvent] = []

        for gen in ordered {
            guard let ts = gen.timestamp else { continue }
            let curIn = gen.inputTokens
            let curCache = gen.cacheReadTokens
            let curTotalIn = AntigravityWireReader.saturatingAdd(curIn, curCache)
            let curHit: Double? = curTotalIn > 0 ? (Double(curCache) * 100.0 / Double(curTotalIn)) : nil

            var anomalous = false
            if let prev = lastByModel[gen.model] {
                let curMinStep = gen.minStepIndex ?? Int.max
                let hasCompactionBetween = checkpointSteps.contains { cpIdx in
                    cpIdx > prev.maxStepIndex && cpIdx < curMinStep
                }
                let gap = ts.timeIntervalSince(prev.timestamp)
                let cacheTTL = AntigravityTelemetryInsightsReader.defaultCacheTTLSeconds
                let hitExpired: Bool = {
                    guard let lastHitAt = lastCacheHitAtByModel[gen.model] else { return false }
                    let sinceHit = ts.timeIntervalSince(lastHitAt)
                    return sinceHit < 0 || sinceHit > cacheTTL
                }()

                if hasCompactionBetween || gap < 0 || gap > maxGapSeconds || hitExpired {
                    lastCacheHitAtByModel.removeValue(forKey: gen.model)
                } else if let curHit {
                    if curTotalIn >= minCurInput,
                       Double(curTotalIn) >= Double(prev.totalIn) * minKeepRatio {
                        var detectedKind: AntigravityCacheDropKind?
                        if prev.cache >= minPrevCache, prev.hit >= minPrevHitPercent {
                            if curCache == 0 {
                                detectedKind = .cleared
                            } else if (prev.hit - curHit) >= 40.0,
                                      curHit < 20.0,
                                      Double(curCache) < Double(prev.cache) * 0.5 {
                                detectedKind = .dropped
                            }
                        } else if curCache == 0,
                                  let lastHitAt = lastCacheHitAtByModel[gen.model],
                                  ts.timeIntervalSince(lastHitAt) <= cacheTTL,
                                  (prev.wasAnomalous || prev.totalIn >= minMissedInput) {
                            detectedKind = .missed
                        }

                        if let kind = detectedKind {
                            anomalous = true
                            let waste = estimatedCacheWasteUSD(model: gen.model, uncachedInputTokens: curIn)
                            let eventId = gen.requestId.isEmpty ? "\(conversationId):\(gen.index)" : gen.requestId
                            events.append(AntigravityCacheDropEvent(
                                id: eventId,
                                conversationId: conversationId,
                                timestamp: ts,
                                model: gen.model,
                                kind: kind,
                                gapSeconds: gap,
                                previousHitPercent: prev.hit,
                                currentHitPercent: curHit,
                                uncachedInputTokens: curIn,
                                estimatedWasteUsd: waste
                            ))
                        }
                    }
                }
            }

            if curCache > 0 {
                lastCacheHitAtByModel[gen.model] = ts
            }

            if curTotalIn >= 2_000, let curHit {
                lastByModel[gen.model] = PrevState(
                    timestamp: ts,
                    maxStepIndex: gen.maxStepIndex ?? gen.index,
                    cache: curCache,
                    hit: curHit,
                    totalIn: curTotalIn,
                    wasAnomalous: anomalous
                )
            }
        }

        return events
    }

    // MARK: - Reference Pricing & Model Normalization

    static func estimatedCacheWasteUSD(model: String, uncachedInputTokens: Int) -> Double {
        guard uncachedInputTokens > 0, let rate = referenceRateUSDPerMillion(forModel: model) else {
            return 0
        }
        return Double(uncachedInputTokens) * max(0, rate.input - rate.cacheRead) / 1_000_000.0
    }

    static func referenceRateUSDPerMillion(forModel model: String) -> (input: Double, cacheRead: Double)? {
        switch normalizeModel(model) ?? model.lowercased() {
        case "gemini-4-neon": return (3.0, 0.15)
        case "gemini-4-carbon": return (2.0, 0.10)
        case "gemini-4-argon": return (2.0, 0.10)
        case "gemini-4-hydrogen": return (1.5, 0.075)
        case "gemini-3.8-flash": return (0.30, 0.03)
        case "gemini-3.5-flash-lite": return (0.10, 0.01)
        case "gemini-3.1-pro", "gemini-3-pro": return (2.0, 0.20)
        case "gemini-2.5-pro": return (1.25, 0.125)
        case "gemini-2.5-flash": return (0.30, 0.03)
        case "claude-opus-5.5", "claude-opus-4.6": return (5.0, 0.50)
        case "claude-sonnet-5.5", "claude-sonnet-4.6", "claude-3.7-sonnet": return (3.0, 0.30)
        case "gpt-oss-120b": return (0.15, 0.0375)
        default: return nil
        }
    }

    public static func normalizeModel(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return AntigravityCostProvider.normalizeSelectedModelName(trimmed)
    }
}
