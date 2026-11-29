import CryptoKit
import Foundation
import QuotaBackend
import SQLite3

// Non-@testable regression executable: proves AIUsage's public QuotaBackend boundary as well as
// all Antigravity Telemetry & Cache Insights behaviors.

@main
struct AntigravityTelemetryInsightsRegression {
    private static var passed = 0

    static func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        guard condition() else {
            throw Failure("FAILED: \(message)")
        }
        passed += 1
        print("  [PASS] \(message)")
    }

    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    static func main() async throws {
        print("Running AntigravityTelemetryInsightsRegression (non-@testable)...")
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("agy-telemetry-insights-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try testNeonNormalization()
        try await testCheckpointExtractionDedupAndCostArchive(root: root)
        try await testV3AndV2MigrationPreservesPurgedHistory(root: root)
        try await testCheckpointDedupReconciliationAndLockedDBPreservation(root: root)
        try await testStagedCheckpointGenMetadataThenTranscriptLifecycle(root: root)
        try await testLedgerBackedReconciliationRestoredOldAndPurgedTranscript(root: root)
        try await testFallbackTranscriptReplacedByNonPrefixFilePreservesBothSteps(root: root)
        try await testDeletedDBCheckpointReconcilesWhenTranscriptArrivesLater(root: root)
        try await testLegacyV4UpgradeWithoutProvenanceFieldsPreservesPurgedAndShortenedHistory(root: root)
        try await testRound4LegacyUpgradeUsesExactAcceptedStepIDs(root: root)
        try await testLegacyOpaqueShortenedConvAcceptsNewPostUpgradeCheckpoint(root: root)
        try await testLegacyCheckpointBaseSurvivesPartialUnreadableDBAndDeletion(root: root)
        try await testCheckpointStepIDChangeWithIdenticalTotalsPersistsToDisk(root: root)
        try await testTimeZoneChangeAcrossMidnightDoesNotDoubleCountStep(root: root)
        try await testRound4LegacyKnownStepGrowthDoesNotDoubleCount(root: root)
        try await testPostWatermarkTranscriptNotAbsorbedByOpaqueLegacyHistory(root: root)
        try await testOpaqueCheckpointDoesNotPromoteSmallerPreWatermarkStep(root: root)
        try await testRound5SchemaMigrationPreservesLegacyCheckpointOnPartialDB(root: root)
        try await testRepeatedStepIndexAcrossSuccessiveTranscriptSnapshotsPreservesBothRows(root: root)
        try await testDeferredRound4AndOpaqueBackfillPreservesLateRestoredHistory(root: root)
        try await testRound5PartialUnbookedCheckpointStepDoesNotSubtractLegacyBase(root: root)
        try await testTimezoneShiftBackfillDoesNotClobberAdjacentDayStep(root: root)
        try await testRepairedCounterOnSameStepAndTimestampUpdatesInPlace(root: root)
        try await testRound7CounterSuffixedKeysNormalizeCleanlyWithoutDoubleCount(root: root)
        try await testSameRowCounterRepairsBothUpwardAndDownwardWhilePreservingMissing(root: root)
        try await testFailedArchiveSaveRetriesOnWarmRefreshAfterRecovery(root: root)
        try await testStaleFallbackDoesNotOverwritePrimaryConfirmedRepair(root: root)
        try await testExplicitZeroRepairUpdatesSavedEntryWhileIgnoringMalformedAndErrorRows(root: root)
        try await testNormalizedCollidingRound7KeysReconcilePurgedTotalsPreservingLegacyBase(root: root)
        try await testInitialPrimaryExplicitZeroBlocksStaleFallbackAndAllowsPrimaryGrowth(root: root)
        try await testExplicitZeroRequiresDoneStatusWhilePositiveRowsRemainCompatible(root: root)
        try await testTimezoneChangeWithOnlyStaleFallbackRebucketsPrimaryPayloadWithoutRevertingCounters(root: root)
        try await testIncompletePositiveRowDoesNotOverwriteConfirmedEntry(root: root)
        try await testSameSnapshotDuplicateLinesAndPositiveZeroConflictResolveDeterministically(root: root)
        try await testPrefixTruncationDroppingModelMarkerPreservesConfirmedModel(root: root)
        try await testDefaultProviderTracksProcessTimeZoneChangeAcrossRefreshes(root: root)
        try await testIncompleteTranscriptDoesNotRetireCheckpointAndLateCheckpointSupersedesProvisional(root: root)
        try await testExplicitZeroPreservesConfirmedModelAcrossColdLoad(root: root)
        try await testReplayedOldTurnAfterLaterModelMarkerKeepsOriginalModel(root: root)
        try await testExplicitZeroReplacingProvisionalEntryDoesNotRetireConcurrentCheckpoint(root: root)
        try await testRetiredCheckpointDoesNotBlockDistinctTimestampIncompleteRetry(root: root)
        try await testUndatedOrInvalidTimestampMarkerDoesNotOverwriteConfirmedModelOnShortenedSnapshot(root: root)
        try await testOlderSurvivingMarkerDoesNotOverwriteNewerConfirmedModelAcrossReload(root: root)
        try await testMergedLogReplayUpgradesToStrongerCausalMarkerWithoutDoubleCounting(root: root)
        try await testSameTimestampMarkerAfterFirstTurnIgnoredWithOrWithoutReplay(root: root)
        try await testProvisionalArchivedEntryUpgradesModelOnStrongerCausalMarkerMatchingFreshHome(root: root)
        try await testSameSnapshotPositiveCompleteThenExplicitZeroRetiresCheckpointConsistently(root: root)
        try await testFallbackOnlyProvisionalUpgradesCausalModelWhilePrimaryAuthorityStaysProtected(root: root)
        try await testLegacyKnownStepArchiveReconcilesSameSnapshotPositiveThenZero(root: root)
        try await testSharedLegacyDayPreservesUnrelatedStepWhenRepairedStepZeros(root: root)
        try await testDedicatedLegacyStepDownwardRepairTransfersWithoutResidual(root: root)
        try await testSharedLegacyDayDoesNotBorrowTokensFromUnrelatedModel(root: root)
        try await testJSONStepIndexZeroOneTwoAndBoolFloatRejection(root: root)
        try await testLockedOldDatabaseRetriesAfterUnlockWithoutMtimeBump(root: root)
        try await testUnsupportedCheckpointSchemaDoesNotWipeSavedLedger(root: root)
        try await testProtobufOutOfIntRangeAndWrongWireCounterPreservesLedger(root: root)
        try await testUnindexedTranscriptTurnDoesNotFalselyRetractCheckpoint(root: root)
        try await testProviderCostOverflowSaturatesSafely(root: root)
        try await testCacheDropsCompactionGuardAndWasteUSD(root: root)
        try await testCausalCacheDropColdStartAndPostCompactionReset(root: root)
        try await testSummarySamplingTruncationIndicator(root: root)
        try await testContextOverheadBurnRateAndTTL(root: root)
        try await testWALReadOnlyPreservationAndSymlinkConfinement(root: root)
        try await testProtobufAndCorruptDBResilience(root: root)
        try await testReadOnlyLiveHostSmoke()

        print("AntigravityTelemetryInsightsRegression: \(passed) checks passed, 0 failed.")
    }

    // MARK: - 1. Gemini 4 Neon Normalization

    private static func testNeonNormalization() throws {
        let cases: [(String, String?)] = [
            ("Orchestrator Gemini 4 Neon High", "gemini-4-neon"),
            ("Gemini 4 Neon (XHigh)", "gemini-4-neon"),
            ("Orchestrator (Neon)", "gemini-4-neon"),
            ("Orchestrator (Argon)", "gemini-4-argon"),
            ("Gemini 4 Carbon", "gemini-4-carbon"),
            ("Gemini 4 Hydrogen", "gemini-4-hydrogen")
        ]
        for (raw, expected) in cases {
            try check(AntigravityTelemetryInsightsReader.normalizeModel(raw) == expected, "normalizeModel(\(raw)) -> \(expected ?? "nil")")
        }
    }

    // MARK: - 2. CHECKPOINT Extraction, Dedup & Cost Archive Integration

    private static func testCheckpointExtractionDedupAndCostArchive(root: URL) async throws {
        let home = root.appendingPathComponent("home-checkpoint", isDirectory: true)
        let convDir = home.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        let cliConvDir = home.appendingPathComponent(".gemini/antigravity-cli/conversations", isDirectory: true)
        let brainLogDir = home.appendingPathComponent(".gemini/antigravity/brain/conv-cp-1/.system_generated/logs", isDirectory: true)
        let cliBrainLogDir = home.appendingPathComponent(".gemini/antigravity-cli/brain/conv-cli-1/.system_generated/logs", isDirectory: true)
        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cliConvDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: brainLogDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cliBrainLogDir, withIntermediateDirectories: true)

        let now = Date()
        let ts1 = Int(now.addingTimeInterval(-120).timeIntervalSince1970)
        let ts2 = Int(now.addingTimeInterval(-60).timeIntervalSince1970)

        // Desktop DB: 1 gen_metadata row (enum 1535 -> Neon) + 2 CHECKPOINT steps:
        // - step 10 (field 9 usage, unique) -> MUST count
        // - step 2 (already referenced by gen_metadata.stepIndices -> MUST deduplicate!)
        let gen1 = encodeGenMetadata(
            stepIndices: [1, 2],
            modelName: "Gemini 4 Neon (XHigh)",
            modelEnum: 1535,
            requestId: "req-1",
            inputTokens: 5_000,
            outputTokens: 500,
            cacheReadTokens: 20_000,
            contextUsed: 40_000,
            contextMax: 512_000,
            groups: []
        )
        let cpMetaField9 = encodeCheckpointStepMeta(createdSeconds: ts2, modelEnum: 1535, inTok: 300_000, outTok: 2_500, cacheTok: 100_000, useFallback28: false)
        let cpDupField9 = encodeCheckpointStepMeta(createdSeconds: ts1, modelEnum: 1535, inTok: 99_999, outTok: 999, cacheTok: 0, useFallback28: false)

        try createConversationDB(
            at: convDir.appendingPathComponent("conv-cp-1.db"),
            genRows: [(1, gen1)],
            stepRows: [
                (1, 5, 3, encodeStepCreatedMeta(seconds: ts1)),
                (2, 23, 3, cpDupField9),
                (10, 23, 3, cpMetaField9)
            ],
            walMode: false
        )

        // CLI DB: uses field 28.2 fallback with explicit enum=0 (falls back to latest gen model Gemini 4 Hydrogen).
        let cliGen = encodeGenMetadata(
            stepIndices: [1],
            modelName: "Gemini 4 Hydrogen (High)",
            modelEnum: 1525,
            requestId: "req-cli-1",
            inputTokens: 1_000,
            outputTokens: 200,
            cacheReadTokens: 10_000,
            contextUsed: 15_000,
            contextMax: 512_000,
            groups: []
        )
        let cpFallback28 = encodeCheckpointStepMeta(createdSeconds: ts2, modelEnum: 0, inTok: 150_000, outTok: 1_000, cacheTok: 0, useFallback28: true)
        try createConversationDB(
            at: cliConvDir.appendingPathComponent("conv-cli-1.db"),
            genRows: [(1, cliGen)],
            stepRows: [
                (1, 5, 3, encodeStepCreatedMeta(seconds: ts1)),
                (4, 23, 3, cpFallback28)
            ],
            walMode: false
        )

        let iso = ISO8601DateFormatter()
        let tStr = iso.string(from: now.addingTimeInterval(-90))
        try Data("""
        {"type":"USER_INPUT","created_at":"\(tStr)","content":"<USER_SETTINGS_CHANGE>changed setting `Model Selection` from None to Orchestrator Gemini 4 Neon High. No need</USER_SETTINGS_CHANGE>"}
        {"type":"PLANNER_RESPONSE","step_index":2,"created_at":"\(tStr)","input_tokens":5000,"output_tokens":500,"cache_read_tokens":20000}
        """.utf8).write(to: brainLogDir.appendingPathComponent("transcript.jsonl"))

        try Data("""
        {"type":"USER_INPUT","created_at":"\(tStr)","content":"<USER_SETTINGS_CHANGE>changed setting `Model Selection` from None to Gemini 4 Hydrogen (High). No need</USER_SETTINGS_CHANGE>"}
        {"type":"PLANNER_RESPONSE","created_at":"\(tStr)","input_tokens":1000,"output_tokens":200,"cache_read_tokens":10000}
        """.utf8).write(to: cliBrainLogDir.appendingPathComponent("transcript.jsonl"))

        let reader = AntigravityTelemetryInsightsReader()
        let summary = await reader.readSummary(homeDirectory: home.path, windowDays: 7, now: now)
        try check(summary.scannedConversations == 2, "Scanned both desktop + cli conversations")
        try check(summary.checkpointCount == 2, "Extracted exactly 2 deduplicated checkpoints (skipped dup step 2)")
        try check(summary.checkpointTotalTokens == (402_500 + 151_000), "Exact checkpoint token sum (field 9 + field 28.2)")

        let costProvider = AntigravityCostProvider(homeDirectory: home.path, timeZone: TimeZone(secondsFromGMT: 0)!)
        let usage = try await costProvider.fetchUsage()
        let todayTokens = usage.extra["today.totalTokens"]?.value as? Int
        // Desktop transcript (25,500) + CLI transcript (11,200) + Desktop CP (402,500) + CLI CP (151,000) = 590,200
        try check(todayTokens == 590_200, "AntigravityCostProvider today.totalTokens includes transcripts + CLI + deduplicated CHECKPOINTs (\(String(describing: todayTokens)))")
        let encodedUsage = try JSONEncoder().encode(usage)
        let usageJSON = try JSONSerialization.jsonObject(with: encodedUsage) as? [String: Any]
        let extraJSON = usageJSON?["extra"] as? [String: Any]
        let neonRecorded = extraJSON?["today.models"] as? [[String: Any]] ?? []
        let neonModel = neonRecorded.first { ($0["model"] as? String) == "gemini-4-neon (Non-Proxy)" }
        try check((neonModel?["totalTokens"] as? Int) == (25_500 + 402_500), "AntigravityCostProvider attributes Orchestrator Gemini 4 Neon + CHECKPOINT to gemini-4-neon (Non-Proxy)")

        let archiveURL = home.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
        try check(FileManager.default.fileExists(atPath: archiveURL.path), "Persisted archive v4 JSON")
    }

    // MARK: - 2b. v3 / v2 -> v4 Migration Preserves Purged Transcript History ([P1] #1)

    private static func testV3AndV2MigrationPreservesPurgedHistory(root: URL) async throws {
        let now = Date()
        let utc = TimeZone(secondsFromGMT: 0)!
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = utc
        let yesterday = cal.date(byAdding: .day, value: -1, to: cal.startOfDay(for: now))!.addingTimeInterval(3_600)
        let iso = ISO8601DateFormatter()
        let yStr = iso.string(from: yesterday)
        let yComps = cal.dateComponents([.year, .month, .day], from: yesterday)
        let yKey = String(format: "%04d-%02d-%02d", yComps.year!, yComps.month!, yComps.day!)

        // Case A: Real v3 archive (60 surviving + 40 purged in fileDays) + 50 new checkpoint -> 150
        let homeV3 = root.appendingPathComponent("home-mig-v3", isDirectory: true)
        let survivingLog = homeV3.appendingPathComponent(".gemini/antigravity/brain/conv-surv/.system_generated/logs/transcript.jsonl")
        let purgedLogPath = homeV3.appendingPathComponent(".gemini/antigravity/brain/conv-purged/.system_generated/logs/transcript.jsonl").path
        let convDirV3 = homeV3.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        let archiveDirV3 = homeV3.appendingPathComponent(".config/aiusage/usage-archive", isDirectory: true)
        try FileManager.default.createDirectory(at: survivingLog.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: convDirV3, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: archiveDirV3, withIntermediateDirectories: true)

        try Data("""
        {"type":"PLANNER_RESPONSE","created_at":"\(yStr)","input_tokens":50,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: survivingLog)

        let cp50 = encodeCheckpointStepMeta(
            createdSeconds: Int(yesterday.timeIntervalSince1970),
            modelEnum: 1535, inTok: 40, outTok: 10, cacheTok: 0, useFallback28: false
        )
        try createConversationDB(
            at: convDirV3.appendingPathComponent("conv-cp-mig.db"),
            genRows: [],
            stepRows: [(1, 23, 3, cp50)],
            walMode: false
        )

        let modelKey = "gemini-3.8-flash (Non-Proxy)"
        func bucketJSON(_ total: Int, _ input: Int, _ out: Int) -> [String: Any] {
            [
                "usageRows": 1,
                "totalTokens": total,
                "estimatedCostUsd": 0,
                "models": [
                    modelKey: [
                        "model": modelKey,
                        "totalTokens": total,
                        "inputTokens": input,
                        "outputTokens": out,
                        "cacheReadTokens": 0,
                        "cacheCreateTokens": 0,
                        "unpricedRequests": 0,
                        "estimatedCostUsd": 0
                    ]
                ]
            ]
        }
        let v3Payload: [String: Any] = [
            "version": 3,
            "updatedAt": yStr,
            "fullHistoryImportedAt": yStr,
            "days": [yKey: bucketJSON(100, 80, 20)],
            "fileDays": [
                survivingLog.path: [yKey: bucketJSON(60, 50, 10)],
                purgedLogPath: [yKey: bucketJSON(40, 30, 10)]
            ]
        ]
        let v3URL = archiveDirV3.appendingPathComponent("antigravity-non-proxy-usage-v3.json")
        try JSONSerialization.data(withJSONObject: v3Payload, options: [.sortedKeys]).write(to: v3URL)
        let v3HashBefore = try sha256(v3URL)

        let providerV3 = AntigravityCostProvider(homeDirectory: homeV3.path, timeZone: utc)
        let run1 = try await providerV3.fetchUsage()
        let run2 = try await providerV3.fetchUsage()
        let total1 = run1.extra["overall.nonProxy.totalTokens"]?.value as? Int
        let total2 = run2.extra["overall.nonProxy.totalTokens"]?.value as? Int
        try check(total1 == 150, "v3 -> v4 preserves purged 40 + surviving 60 + checkpoint 50 = 150 (\(String(describing: total1)))")
        try check(total2 == 150, "v3 -> v4 second refresh stays stable at 150 (\(String(describing: total2)))")
        let v3HashAfter = try sha256(v3URL)
        try check(v3HashAfter == v3HashBefore, "v3 archive left untouched on disk during v4 migration")

        // Case B: v2 archive without fileDays (`days[yKey] = 100`) + surviving 60 + checkpoint 50 -> 150
        let homeV2 = root.appendingPathComponent("home-mig-v2", isDirectory: true)
        let survivingV2 = homeV2.appendingPathComponent(".gemini/antigravity/brain/conv-surv2/.system_generated/logs/transcript.jsonl")
        let convDirV2 = homeV2.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        let archiveDirV2 = homeV2.appendingPathComponent(".config/aiusage/usage-archive", isDirectory: true)
        try FileManager.default.createDirectory(at: survivingV2.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: convDirV2, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: archiveDirV2, withIntermediateDirectories: true)
        try Data("""
        {"type":"PLANNER_RESPONSE","created_at":"\(yStr)","input_tokens":50,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: survivingV2)
        try createConversationDB(at: convDirV2.appendingPathComponent("conv-cp-mig2.db"), genRows: [], stepRows: [(1, 23, 3, cp50)], walMode: false)
        let v2Payload: [String: Any] = [
            "version": 2,
            "updatedAt": yStr,
            "days": [yKey: bucketJSON(100, 80, 20)]
        ]
        try JSONSerialization.data(withJSONObject: v2Payload).write(to: archiveDirV2.appendingPathComponent("antigravity-non-proxy-usage-v2.json"))
        let providerV2 = AntigravityCostProvider(homeDirectory: homeV2.path, timeZone: utc)
        let v2Run1 = try await providerV2.fetchUsage()
        let v2Run2 = try await providerV2.fetchUsage()
        try check((v2Run1.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 150, "v2 -> v4 preserves 40 unattributed remainder before adding checkpoint 50 (= 150)")
        try check((v2Run2.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 150, "v2 -> v4 second refresh stays 150")

        // Case C (§8 #1): v2 archive (100 = 60 surviving desktop + 40 purged) + NEW CLI 50 + checkpoint 50 -> 200 -> 200
        let homeV2CLI = root.appendingPathComponent("home-mig-v2-cli", isDirectory: true)
        let desktopV2CLI = homeV2CLI.appendingPathComponent(".gemini/antigravity/brain/conv-desk/.system_generated/logs/transcript.jsonl")
        let cliLogV2CLI = homeV2CLI.appendingPathComponent(".gemini/antigravity-cli/brain/conv-cli-new/.system_generated/logs/transcript.jsonl")
        let convDirV2CLI = homeV2CLI.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        let archiveDirV2CLI = homeV2CLI.appendingPathComponent(".config/aiusage/usage-archive", isDirectory: true)
        try FileManager.default.createDirectory(at: desktopV2CLI.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cliLogV2CLI.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: convDirV2CLI, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: archiveDirV2CLI, withIntermediateDirectories: true)
        try Data("""
        {"type":"PLANNER_RESPONSE","created_at":"\(yStr)","input_tokens":50,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: desktopV2CLI)
        try Data("""
        {"type":"PLANNER_RESPONSE","created_at":"\(yStr)","input_tokens":40,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: cliLogV2CLI)
        try createConversationDB(at: convDirV2CLI.appendingPathComponent("conv-cp-cli.db"), genRows: [], stepRows: [(1, 23, 3, cp50)], walMode: false)
        try JSONSerialization.data(withJSONObject: v2Payload).write(to: archiveDirV2CLI.appendingPathComponent("antigravity-non-proxy-usage-v2.json"))
        let providerV2CLI = AntigravityCostProvider(homeDirectory: homeV2CLI.path, timeZone: utc)
        let cliRun1 = try await providerV2CLI.fetchUsage()
        let cliRun2 = try await providerV2CLI.fetchUsage()
        try check((cliRun1.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 200, "v2 -> v4 with new CLI (50) + Desktop (60) + purged (40) + checkpoint (50) = 200")
        try check((cliRun2.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 200, "v2 -> v4 + CLI second refresh stays 200")
    }

    // MARK: - 2c. CHECKPOINT Reconciliation & Locked-DB Preservation ([P1] #2)

    private static func testCheckpointDedupReconciliationAndLockedDBPreservation(root: URL) async throws {
        let home = root.appendingPathComponent("home-reconcile", isDirectory: true)
        let convDir = home.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        let brainLog = home.appendingPathComponent(".gemini/antigravity/brain/conv-rec/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: brainLog.deletingLastPathComponent(), withIntermediateDirectories: true)

        let now = Date()
        let utc = TimeZone(secondsFromGMT: 0)!
        let ts = Int(now.addingTimeInterval(-30).timeIntervalSince1970)
        let tStr = ISO8601DateFormatter().string(from: now.addingTimeInterval(-30))
        let dbURL = convDir.appendingPathComponent("conv-rec.db")
        let cp100 = encodeCheckpointStepMeta(createdSeconds: ts, modelEnum: 1535, inTok: 90, outTok: 10, cacheTok: 0, useFallback28: false)

        // Phase 1: Checkpoint (100) only -> 100
        try createConversationDB(at: dbURL, genRows: [], stepRows: [(10, 23, 3, cp100)], walMode: false)
        let provider = AntigravityCostProvider(homeDirectory: home.path, timeZone: utc)
        let u1 = try await provider.fetchUsage()
        try check((u1.extra["today.totalTokens"]?.value as? Int) == 100, "Phase 1 checkpoint-only total = 100")

        // Phase 2: Transcript flushes step_index 10 (100) AND gen_metadata references step 10 -> checkpoint reconciles to 0, total stays 100
        try Data("""
        {"type":"USER_INPUT","created_at":"\(tStr)","content":"<USER_SETTINGS_CHANGE>changed setting `Model Selection` from None to Gemini 4 Neon (XHigh). No need</USER_SETTINGS_CHANGE>"}
        {"type":"PLANNER_RESPONSE","step_index":10,"created_at":"\(tStr)","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: brainLog)
        let genDedup = encodeGenMetadata(stepIndices: [10], modelName: "Gemini 4 Neon (XHigh)", modelEnum: 1535, requestId: "rec-1", inputTokens: 90, outputTokens: 10, cacheReadTokens: 0, contextUsed: 100, contextMax: 512_000, groups: [])
        try? FileManager.default.removeItem(at: dbURL)
        try createConversationDB(at: dbURL, genRows: [(1, genDedup)], stepRows: [(10, 23, 3, cp100)], walMode: false)
        let u2 = try await provider.fetchUsage()
        try check((u2.extra["today.totalTokens"]?.value as? Int) == 100, "Phase 2 late checkpoint dedup reconciles from 100 to 0 without double counting (= 100)")

        // Phase 3: Checkpoints cleared from DB -> stays 100
        try? FileManager.default.removeItem(at: dbURL)
        try createConversationDB(at: dbURL, genRows: [(1, genDedup)], stepRows: [], walMode: false)
        let u3 = try await provider.fetchUsage()
        try check((u3.extra["today.totalTokens"]?.value as? Int) == 100, "Phase 3 empty checkpoint list stays reconciled at 100")

        // Phase 4: Second DB adds 50; when locked/unreadable on next scan, previously saved 50 is preserved (= 150)
        let lockDB = convDir.appendingPathComponent("conv-lock.db")
        let cp50 = encodeCheckpointStepMeta(createdSeconds: ts, modelEnum: 1535, inTok: 40, outTok: 10, cacheTok: 0, useFallback28: false)
        try createConversationDB(at: lockDB, genRows: [], stepRows: [(2, 23, 3, cp50)], walMode: false)
        let u4 = try await provider.fetchUsage()
        try check((u4.extra["today.totalTokens"]?.value as? Int) == 150, "Phase 4 readable second DB contributes +50 (= 150)")

        try Data("unreadable-locked-db".utf8).write(to: lockDB)
        let u5 = try await provider.fetchUsage()
        try check((u5.extra["today.totalTokens"]?.value as? Int) == 150, "Phase 5 unreadable/locked DB preserves previously saved checkpoint 50 (= 150)")
    }

    // MARK: - 2c2. Staged Lifecycle: Checkpoint -> gen_metadata -> Transcript (§8 #2)

    private static func testStagedCheckpointGenMetadataThenTranscriptLifecycle(root: URL) async throws {
        let home = root.appendingPathComponent("home-staged", isDirectory: true)
        let convDir = home.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        let otherLog = home.appendingPathComponent(".gemini/antigravity/brain/conv-other/.system_generated/logs/transcript.jsonl")
        let stageLog = home.appendingPathComponent(".gemini/antigravity/brain/conv-stage/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: otherLog.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: stageLog.deletingLastPathComponent(), withIntermediateDirectories: true)

        let now = Date()
        let utc = TimeZone(secondsFromGMT: 0)!
        let ts = Int(now.addingTimeInterval(-30).timeIntervalSince1970)
        let tStr = ISO8601DateFormatter().string(from: now.addingTimeInterval(-30))

        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":1,"created_at":"\(tStr)","input_tokens":8,"output_tokens":2,"cache_read_tokens":0}
        """.utf8).write(to: otherLog)

        let stageDB = convDir.appendingPathComponent("conv-stage.db")
        let cp100 = encodeCheckpointStepMeta(createdSeconds: ts, modelEnum: 1535, inTok: 90, outTok: 10, cacheTok: 0, useFallback28: false)

        // State 1: Checkpoint (100) arrives before gen_metadata and transcript -> 110
        try createConversationDB(at: stageDB, genRows: [], stepRows: [(10, 23, 3, cp100)], walMode: false)
        let provider = AntigravityCostProvider(homeDirectory: home.path, timeZone: utc)
        let s1 = try await provider.fetchUsage()
        try check((s1.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 110, "Staged §8 #2 State 1 (checkpoint only + 10) = 110")

        // State 2: gen_metadata [step 10] arrives, transcript STILL absent -> MUST remain 110 across refreshes!
        let gen10 = encodeGenMetadata(stepIndices: [10], modelName: "Gemini 4 Neon", modelEnum: 1535, requestId: "st-1", inputTokens: 90, outputTokens: 10, cacheReadTokens: 0, contextUsed: 100, contextMax: 512_000, groups: [])
        try? FileManager.default.removeItem(at: stageDB)
        try createConversationDB(at: stageDB, genRows: [(1, gen10)], stepRows: [(10, 23, 3, cp100)], walMode: false)
        let s2a = try await provider.fetchUsage()
        let s2b = try await provider.fetchUsage()
        try check((s2a.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 110, "Staged §8 #2 State 2a (gen_metadata without transcript) keeps 110")
        try check((s2b.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 110, "Staged §8 #2 State 2b repeated refresh keeps 110")

        // State 2b: Transcript exists with an UNRELATED turn (step_index: 1, 5 tokens) -> 115 (checkpoint 100 NOT falsely dropped)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":1,"created_at":"\(tStr)","input_tokens":4,"output_tokens":1,"cache_read_tokens":0}
        """.utf8).write(to: stageLog)
        let s2c = try await provider.fetchUsage()
        try check((s2c.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 115, "Staged §8 #2 State 2c unrelated turn (+5) preserves checkpoint (+100) = 115")

        // State 3: Matching replacement turn (step_index: 10, 100 tokens) flushed -> reconciles cleanly at 115
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":1,"created_at":"\(tStr)","input_tokens":4,"output_tokens":1,"cache_read_tokens":0}
        {"type":"PLANNER_RESPONSE","step_index":10,"created_at":"\(tStr)","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: stageLog)
        let s3a = try await provider.fetchUsage()
        let s3b = try await provider.fetchUsage()
        try check((s3a.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 115, "Staged §8 #2 State 3a replacement turn flushed stays 115")
        try check((s3b.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 115, "Staged §8 #2 State 3b refresh stays 115")
    }

    // MARK: - 2c2a. Ledger-Backed Reconciliation: Restored Old & Purged Transcripts (§10 #1)

    private static func testLedgerBackedReconciliationRestoredOldAndPurgedTranscript(root: URL) async throws {
        let now = Date()
        let utc = TimeZone(secondsFromGMT: 0)!
        let ts = Int(now.addingTimeInterval(-30).timeIntervalSince1970)
        let tStr = ISO8601DateFormatter().string(from: now.addingTimeInterval(-30))
        let fiveDaysAgo = now.addingTimeInterval(-5 * 86_400)
        let cp100 = encodeCheckpointStepMeta(createdSeconds: ts, modelEnum: 1535, inTok: 90, outTok: 10, cacheTok: 0, useFallback28: false)

        // Probe A: Baseline 10 + checkpoint 100 = 110; restore old transcript (5d mtime outside scan window) -> 110 -> 110
        let homeA = root.appendingPathComponent("home-ledger-a", isDirectory: true)
        let convDirA = homeA.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        let baseLogA = homeA.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let restoredLogA = homeA.appendingPathComponent(".gemini/antigravity/brain/conv-rest/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: convDirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: baseLogA.deletingLastPathComponent(), withIntermediateDirectories: true)

        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":1,"created_at":"\(tStr)","input_tokens":8,"output_tokens":2,"cache_read_tokens":0}
        """.utf8).write(to: baseLogA)
        let dbA = convDirA.appendingPathComponent("conv-rest.db")
        try createConversationDB(at: dbA, genRows: [], stepRows: [(10, 23, 3, cp100)], walMode: false)

        let providerA = AntigravityCostProvider(homeDirectory: homeA.path, timeZone: utc)
        let a1 = try await providerA.fetchUsage()
        try check((a1.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 110, "§10 #1 Probe A baseline 10 + checkpoint 100 = 110")

        // Restore transcript with matching step_index=10 and mtime 5 days ago (skipped by scanWindowCutoff) + touch DB mtime
        try FileManager.default.createDirectory(at: restoredLogA.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":10,"created_at":"\(tStr)","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: restoredLogA)
        try FileManager.default.setAttributes([.modificationDate: fiveDaysAgo], ofItemAtPath: restoredLogA.path)
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: dbA.path)

        let a2 = try await providerA.fetchUsage()
        let a3 = try await providerA.fetchUsage()
        try check((a2.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 110, "§10 #1 Probe A keeps checkpoint 100 while old restored transcript is uncounted (= 110)")
        try check((a3.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 110, "§10 #1 Probe A stays stable at 110 on refresh")

        // Touch restored transcript to now -> transcript accepted + checkpoint reconciled, total stays 110
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: restoredLogA.path)
        let a4 = try await providerA.fetchUsage()
        try check((a4.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 110, "§10 #1 Probe A reconciles cleanly once transcript enters ledger (= 110)")

        // Probe B: Transcript (step 10, 100) + checkpoint (step 10, 100) + baseline 10 = 110; delete transcript, touch DB -> 110 -> 110 (including cold restart)
        let homeB = root.appendingPathComponent("home-ledger-b", isDirectory: true)
        let convDirB = homeB.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        let baseLogB = homeB.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let purgedLogB = homeB.appendingPathComponent(".gemini/antigravity/brain/conv-purge/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: convDirB, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: baseLogB.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: purgedLogB.deletingLastPathComponent(), withIntermediateDirectories: true)

        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":1,"created_at":"\(tStr)","input_tokens":8,"output_tokens":2,"cache_read_tokens":0}
        """.utf8).write(to: baseLogB)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":10,"created_at":"\(tStr)","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: purgedLogB)
        let dbB = convDirB.appendingPathComponent("conv-purge.db")
        try createConversationDB(at: dbB, genRows: [], stepRows: [(10, 23, 3, cp100)], walMode: false)

        let providerB = AntigravityCostProvider(homeDirectory: homeB.path, timeZone: utc)
        let b1 = try await providerB.fetchUsage()
        try check((b1.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 110, "§10 #1 Probe B baseline 10 + counted transcript 100 (deduped DB cp) = 110")

        try FileManager.default.removeItem(at: purgedLogB)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(2)], ofItemAtPath: dbB.path)
        let b2 = try await providerB.fetchUsage()
        let b3 = try await providerB.fetchUsage()
        try check((b2.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 110, "§10 #1 Probe B deleted transcript does NOT resurrect DB checkpoint (= 110)")
        try check((b3.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 110, "§10 #1 Probe B stays stable at 110 on refresh")

        // Simulate cold restart (fresh AntigravityUsageArchive load from disk without in-memory cache) in a new home path
        let v4URLB = homeB.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
        let v4Text = try String(contentsOf: v4URLB, encoding: .utf8)
        let homeRestart = root.appendingPathComponent("home-ledger-b-restart", isDirectory: true)
        let convDirR = homeRestart.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        let baseLogR = homeRestart.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let v4URLR = homeRestart.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
        try FileManager.default.createDirectory(at: convDirR, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: baseLogR.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: v4URLR.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: baseLogB, to: baseLogR)
        try FileManager.default.copyItem(at: dbB, to: convDirR.appendingPathComponent("conv-purge.db"))
        try Data(v4Text.replacingOccurrences(of: "home-ledger-b", with: "home-ledger-b-restart").utf8).write(to: v4URLR)

        let restartProvider = AntigravityCostProvider(homeDirectory: homeRestart.path, timeZone: utc)
        let bRestart = try await restartProvider.fetchUsage()
        let bRestartTokens = bRestart.extra["overall.nonProxy.totalTokens"]?.value as? Int
        try check(bRestartTokens == 110, "§10 #1 Probe B cold restart preserves persisted acceptedTranscriptStepIndices (= 110, got \(String(describing: bRestartTokens)))")
    }

    // MARK: - 2c2a1. Fallback Replaced by Non-Prefix Transcript Preserves Both Steps (§12 #1)

    private static func testFallbackTranscriptReplacedByNonPrefixFilePreservesBothSteps(root: URL) async throws {
        let home = root.appendingPathComponent("home-rot-s12-1", isDirectory: true)
        let convDir = home.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        let baseLog = home.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let rotLogDir = home.appendingPathComponent(".gemini/antigravity/brain/conv-rot/.system_generated/logs", isDirectory: true)
        let rotFullLog = rotLogDir.appendingPathComponent("transcript_full.jsonl")
        let rotPrimaryLog = rotLogDir.appendingPathComponent("transcript.jsonl")
        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: baseLog.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: rotLogDir, withIntermediateDirectories: true)

        let now = Date()
        let utc = TimeZone(secondsFromGMT: 0)!
        let ts = Int(now.addingTimeInterval(-30).timeIntervalSince1970)
        let tStr = ISO8601DateFormatter().string(from: now.addingTimeInterval(-30))
        let cp100 = encodeCheckpointStepMeta(createdSeconds: ts, modelEnum: 1535, inTok: 90, outTok: 10, cacheTok: 0, useFallback28: false)

        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":1,"created_at":"\(tStr)","input_tokens":8,"output_tokens":2,"cache_read_tokens":0}
        """.utf8).write(to: baseLog)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":9,"created_at":"\(tStr)","input_tokens":80,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: rotFullLog)
        try createConversationDB(
            at: convDir.appendingPathComponent("conv-rot.db"),
            genRows: [],
            stepRows: [(10, 23, 3, cp100)],
            walMode: false
        )

        let provider = AntigravityCostProvider(homeDirectory: home.path, timeZone: utc)
        let u1 = try await provider.fetchUsage()
        try check((u1.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 200, "§12 #1 baseline (10) + transcript_full step 9 (90) + checkpoint step 10 (100) = 200")

        // Replace transcript_full.jsonl priority with a non-prefix transcript.jsonl containing ONLY step 10 = 100
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":10,"created_at":"\(tStr)","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: rotPrimaryLog)

        let u2 = try await provider.fetchUsage()
        let u3 = try await provider.fetchUsage()
        let t2 = u2.extra["overall.nonProxy.totalTokens"]?.value as? Int
        let t3 = u3.extra["overall.nonProxy.totalTokens"]?.value as? Int
        try check(t2 == 200, "§12 #1 non-prefix replacement transcript keeps step 9 (90), adds step 10 (100), retires CP step 10 (= 200, got \(String(describing: t2)))")
        try check(t3 == 200, "§12 #1 refresh stays stable at 200 (got \(String(describing: t3)))")

        // Appending step 11 = 30 to the same file accrues accurately on top -> 230 -> 230
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":10,"created_at":"\(tStr)","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
        {"type":"PLANNER_RESPONSE","step_index":11,"created_at":"\(tStr)","input_tokens":25,"output_tokens":5,"cache_read_tokens":0}
        """.utf8).write(to: rotPrimaryLog)
        let u4 = try await provider.fetchUsage()
        try check((u4.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 230, "§12 #1 append step 11 (+30) accrues cleanly (= 230)")
    }

    // MARK: - 2c2a2. Deleted DB Checkpoint Reconciles When Transcript Arrives Later (§12 #2)

    private static func testDeletedDBCheckpointReconcilesWhenTranscriptArrivesLater(root: URL) async throws {
        let now = Date()
        let utc = TimeZone(secondsFromGMT: 0)!
        let ts = Int(now.addingTimeInterval(-30).timeIntervalSince1970)
        let tStr = ISO8601DateFormatter().string(from: now.addingTimeInterval(-30))
        let cp100 = encodeCheckpointStepMeta(createdSeconds: ts, modelEnum: 1535, inTok: 90, outTok: 10, cacheTok: 0, useFallback28: false)
        let cp50 = encodeCheckpointStepMeta(createdSeconds: ts, modelEnum: 1535, inTok: 40, outTok: 10, cacheTok: 0, useFallback28: false)

        // Case A: Single CP (step 10 = 100) -> delete DB -> transcript (step 10 = 100) arrives -> 110 -> 110 -> 110
        let homeA = root.appendingPathComponent("home-deldb-a", isDirectory: true)
        let convDirA = homeA.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        let baseLogA = homeA.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let targetLogA = homeA.appendingPathComponent(".gemini/antigravity/brain/conv-deldb/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: convDirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: baseLogA.deletingLastPathComponent(), withIntermediateDirectories: true)

        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":1,"created_at":"\(tStr)","input_tokens":8,"output_tokens":2,"cache_read_tokens":0}
        """.utf8).write(to: baseLogA)
        let dbA = convDirA.appendingPathComponent("conv-deldb.db")
        try createConversationDB(at: dbA, genRows: [], stepRows: [(10, 23, 3, cp100)], walMode: false)

        let providerA = AntigravityCostProvider(homeDirectory: homeA.path, timeZone: utc)
        let a1 = try await providerA.fetchUsage()
        try check((a1.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 110, "§12 #2 Case A baseline 10 + DB checkpoint 100 = 110")

        try FileManager.default.removeItem(at: dbA)
        try FileManager.default.createDirectory(at: targetLogA.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":10,"created_at":"\(tStr)","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: targetLogA)

        let a2 = try await providerA.fetchUsage()
        let a3 = try await providerA.fetchUsage()
        let a2Tok = a2.extra["overall.nonProxy.totalTokens"]?.value as? Int
        let a3Tok = a3.extra["overall.nonProxy.totalTokens"]?.value as? Int
        try check(a2Tok == 110, "§12 #2 Case A deleted DB checkpoint reconciles cleanly when transcript step 10 arrives (= 110, got \(String(describing: a2Tok)))")
        try check(a3Tok == 110, "§12 #2 Case A stays stable at 110")

        // Case B: Two CPs same day (step 10 = 100, step 11 = 50) + baseline 10 = 160 -> delete DB -> transcript step 10 = 100 arrives -> keep step 11 (50) -> 160 (including cold restart)
        let homeB = root.appendingPathComponent("home-deldb-b", isDirectory: true)
        let convDirB = homeB.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        let baseLogB = homeB.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let targetLogB = homeB.appendingPathComponent(".gemini/antigravity/brain/conv-deldb2/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: convDirB, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: baseLogB.deletingLastPathComponent(), withIntermediateDirectories: true)

        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":1,"created_at":"\(tStr)","input_tokens":8,"output_tokens":2,"cache_read_tokens":0}
        """.utf8).write(to: baseLogB)
        let dbB = convDirB.appendingPathComponent("conv-deldb2.db")
        try createConversationDB(at: dbB, genRows: [], stepRows: [(10, 23, 3, cp100), (11, 23, 3, cp50)], walMode: false)

        let providerB = AntigravityCostProvider(homeDirectory: homeB.path, timeZone: utc)
        let b1 = try await providerB.fetchUsage()
        try check((b1.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 160, "§12 #2 Case B baseline 10 + CP step 10 (100) + CP step 11 (50) = 160")

        try FileManager.default.removeItem(at: dbB)
        try FileManager.default.createDirectory(at: targetLogB.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":10,"created_at":"\(tStr)","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: targetLogB)

        let b2 = try await providerB.fetchUsage()
        let b2Tok = b2.extra["overall.nonProxy.totalTokens"]?.value as? Int
        try check(b2Tok == 160, "§12 #2 Case B reconciles step 10 (100) while preserving step 11 (50) with DB absent (= 160, got \(String(describing: b2Tok)))")

        // Cold restart verification
        let v4URLB = homeB.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
        let v4Text = try String(contentsOf: v4URLB, encoding: .utf8)
        let homeBRestart = root.appendingPathComponent("home-deldb-b-restart", isDirectory: true)
        let baseLogR = homeBRestart.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let targetLogR = homeBRestart.appendingPathComponent(".gemini/antigravity/brain/conv-deldb2/.system_generated/logs/transcript.jsonl")
        let v4URLR = homeBRestart.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
        try FileManager.default.createDirectory(at: baseLogR.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: targetLogR.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: v4URLR.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: baseLogB, to: baseLogR)
        try FileManager.default.copyItem(at: targetLogB, to: targetLogR)
        try Data(v4Text.replacingOccurrences(of: "home-deldb-b", with: "home-deldb-b-restart").utf8).write(to: v4URLR)

        let restartB = AntigravityCostProvider(homeDirectory: homeBRestart.path, timeZone: utc)
        let b3 = try await restartB.fetchUsage()
        try check((b3.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 160, "§12 #2 Case B cold restart preserves step 11 checkpoint and deduped step 10 (= 160)")
    }

    // MARK: - 2c2a3. Legacy v4 Upgrade Without Provenance Fields (§12 #3)

    private static func testLegacyV4UpgradeWithoutProvenanceFieldsPreservesPurgedAndShortenedHistory(root: URL) async throws {
        let now = Date()
        let utc = TimeZone(secondsFromGMT: 0)!
        let ts = Int(now.addingTimeInterval(-30).timeIntervalSince1970)
        let tStr = ISO8601DateFormatter().string(from: now.addingTimeInterval(-30))
        let cp100 = encodeCheckpointStepMeta(createdSeconds: ts, modelEnum: 1535, inTok: 90, outTok: 10, cacheTok: 0, useFallback28: false)
        let cp50 = encodeCheckpointStepMeta(createdSeconds: ts, modelEnum: 1535, inTok: 40, outTok: 10, cacheTok: 0, useFallback28: false)

        func stripProvenanceAndWriteLegacyV4(
            from srcV4URL: URL,
            oldHomeName: String,
            newHomeName: String,
            to dstV4URL: URL
        ) throws {
            let raw = try Data(contentsOf: srcV4URL)
            guard var dict = try JSONSerialization.jsonObject(with: raw) as? [String: Any] else {
                throw Failure("Failed decoding source v4 archive JSON")
            }
            for key in [
                "acceptedTranscriptStepIndices",
                "transcriptSteps",
                "checkpointSteps",
                "transcriptBaseDays",
                "legacyUnabsorbedTranscriptFiles",
                "legacyOpaqueTranscriptConvKeys"
            ] {
                dict.removeValue(forKey: key)
            }
            let encoded = try JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys])
            let text = String(data: encoded, encoding: .utf8)!
                .replacingOccurrences(of: oldHomeName, with: newHomeName)
            try FileManager.default.createDirectory(at: dstV4URL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: dstV4URL)
        }

        // Fixture A: Legacy v4 saved 110 (baseline 10 + purged transcript 100, CP deduped). On upgrade: transcript gone, DB readable -> 110 -> 110, AND new DB conv works (+50 -> 160).
        let seedHomeA = root.appendingPathComponent("home-legv4-seed-a", isDirectory: true)
        let seedConvDirA = seedHomeA.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        let seedBaseLogA = seedHomeA.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let seedPurgeLogA = seedHomeA.appendingPathComponent(".gemini/antigravity/brain/conv-purge/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: seedConvDirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: seedBaseLogA.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: seedPurgeLogA.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":1,"created_at":"\(tStr)","input_tokens":8,"output_tokens":2,"cache_read_tokens":0}
        """.utf8).write(to: seedBaseLogA)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":10,"created_at":"\(tStr)","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: seedPurgeLogA)
        try createConversationDB(at: seedConvDirA.appendingPathComponent("conv-purge.db"), genRows: [], stepRows: [(10, 23, 3, cp100)], walMode: false)
        _ = try await AntigravityCostProvider(homeDirectory: seedHomeA.path, timeZone: utc).fetchUsage()

        let upgHomeA = root.appendingPathComponent("home-legv4-upg-a", isDirectory: true)
        let upgConvDirA = upgHomeA.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        let upgBaseLogA = upgHomeA.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: upgConvDirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: upgBaseLogA.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: seedBaseLogA, to: upgBaseLogA)
        try FileManager.default.copyItem(
            at: seedConvDirA.appendingPathComponent("conv-purge.db"),
            to: upgConvDirA.appendingPathComponent("conv-purge.db")
        )
        try stripProvenanceAndWriteLegacyV4(
            from: seedHomeA.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json"),
            oldHomeName: "home-legv4-seed-a",
            newHomeName: "home-legv4-upg-a",
            to: upgHomeA.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
        )

        let upgProviderA = AntigravityCostProvider(homeDirectory: upgHomeA.path, timeZone: utc)
        let ua1 = try await upgProviderA.fetchUsage()
        let ua2 = try await upgProviderA.fetchUsage()
        let ua1Tok = ua1.extra["overall.nonProxy.totalTokens"]?.value as? Int
        let ua2Tok = ua2.extra["overall.nonProxy.totalTokens"]?.value as? Int
        try check(ua1Tok == 110, "§12 #3 Fixture A legacy v4 upgrade keeps purged transcript at 110 without resurrecting DB CP (got \(String(describing: ua1Tok)))")
        try check(ua2Tok == 110, "§12 #3 Fixture A refresh stays 110 (got \(String(describing: ua2Tok)))")

        // Unrelated conversation must NOT be blocked after legacy v4 upgrade
        try createConversationDB(at: upgConvDirA.appendingPathComponent("conv-fresh-other.db"), genRows: [], stepRows: [(5, 23, 3, cp50)], walMode: false)
        let ua3 = try await upgProviderA.fetchUsage()
        try check((ua3.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 160, "§12 #3 Fixture A new unrelated DB accrues +50 cleanly (= 160)")

        // Fixture B: Legacy v4 saved 200 (baseline 10 + step 9=90 + step 10=100). On upgrade: log shortened to ONLY step 10=100 -> 200 -> 200 -> step 11 (+40) -> 240
        let seedHomeB = root.appendingPathComponent("home-legv4-seed-b", isDirectory: true)
        let seedBaseLogB = seedHomeB.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let seedShortLogB = seedHomeB.appendingPathComponent(".gemini/antigravity/brain/conv-short/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: seedBaseLogB.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: seedShortLogB.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":1,"created_at":"\(tStr)","input_tokens":8,"output_tokens":2,"cache_read_tokens":0}
        """.utf8).write(to: seedBaseLogB)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":9,"created_at":"\(tStr)","input_tokens":80,"output_tokens":10,"cache_read_tokens":0}
        {"type":"PLANNER_RESPONSE","step_index":10,"created_at":"\(tStr)","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: seedShortLogB)
        _ = try await AntigravityCostProvider(homeDirectory: seedHomeB.path, timeZone: utc).fetchUsage()

        let upgHomeB = root.appendingPathComponent("home-legv4-upg-b", isDirectory: true)
        let upgBaseLogB = upgHomeB.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let upgShortLogB = upgHomeB.appendingPathComponent(".gemini/antigravity/brain/conv-short/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: upgBaseLogB.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: upgShortLogB.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: seedBaseLogB, to: upgBaseLogB)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":10,"created_at":"\(tStr)","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: upgShortLogB)
        try stripProvenanceAndWriteLegacyV4(
            from: seedHomeB.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json"),
            oldHomeName: "home-legv4-seed-b",
            newHomeName: "home-legv4-upg-b",
            to: upgHomeB.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
        )

        let upgProviderB = AntigravityCostProvider(homeDirectory: upgHomeB.path, timeZone: utc)
        let ub1 = try await upgProviderB.fetchUsage()
        let ub2 = try await upgProviderB.fetchUsage()
        let ub1Tok = ub1.extra["overall.nonProxy.totalTokens"]?.value as? Int
        let ub2Tok = ub2.extra["overall.nonProxy.totalTokens"]?.value as? Int
        try check(ub1Tok == 200, "§12 #3 Fixture B legacy v4 shortened transcript preserves missing step 9 remainder (= 200, got \(String(describing: ub1Tok)))")
        try check(ub2Tok == 200, "§12 #3 Fixture B refresh stays 200 (got \(String(describing: ub2Tok)))")

        // Appending future step 11 (+40) accrues without being swallowed by legacy base -> 240
        let tFutureStr = ISO8601DateFormatter().string(from: now.addingTimeInterval(20))
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":10,"created_at":"\(tStr)","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
        {"type":"PLANNER_RESPONSE","step_index":11,"created_at":"\(tFutureStr)","input_tokens":35,"output_tokens":5,"cache_read_tokens":0}
        """.utf8).write(to: upgShortLogB)
        let ub3 = try await upgProviderB.fetchUsage()
        try check((ub3.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 240, "§12 #3 Fixture B future step 11 (+40) accrues cleanly (= 240)")
    }

    // MARK: - 2c2a4. Round-4 Legacy v4 Upgrade Uses Exact acceptedTranscriptStepIndices (§14 #1)

    private static func testRound4LegacyUpgradeUsesExactAcceptedStepIDs(root: URL) async throws {
        let now = Date()
        let utc = TimeZone(secondsFromGMT: 0)!
        let ts = Int(now.addingTimeInterval(-30).timeIntervalSince1970)
        let tStr = ISO8601DateFormatter().string(from: now.addingTimeInterval(-30))
        let cp100 = encodeCheckpointStepMeta(createdSeconds: ts, modelEnum: 1535, inTok: 90, outTok: 10, cacheTok: 0, useFallback28: false)

        // Seed Round-4-shaped archive: base (step 1 = 10) + conv-r4 (step 9 = 100) with acceptedTranscriptStepIndices only (no Round-5 provenance fields)
        let seedHome = root.appendingPathComponent("home-r4-seed", isDirectory: true)
        let seedBaseLog = seedHome.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let seedR4Log = seedHome.appendingPathComponent(".gemini/antigravity/brain/conv-r4/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: seedBaseLog.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: seedR4Log.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":1,"created_at":"\(tStr)","input_tokens":8,"output_tokens":2,"cache_read_tokens":0}
        """.utf8).write(to: seedBaseLog)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":9,"created_at":"\(tStr)","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: seedR4Log)
        _ = try await AntigravityCostProvider(homeDirectory: seedHome.path, timeZone: utc).fetchUsage()

        let seedV4Data = try Data(contentsOf: seedHome.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json"))
        guard var dict = try JSONSerialization.jsonObject(with: seedV4Data) as? [String: Any] else {
            throw Failure("Failed decoding Round-4 seed archive")
        }
        for k in [
            "transcriptSteps", "checkpointSteps", "transcriptBaseDays",
            "legacyUnabsorbedTranscriptFiles", "legacyOpaqueTranscriptConvKeys",
            "checkpointBaseDays", "legacySuppressedCheckpointSteps", "legacyCheckpointWatermarkAt"
        ] {
            dict.removeValue(forKey: k)
        }
        dict["acceptedTranscriptStepIndices"] = [
            "desktop:conv-base": [1],
            "desktop:conv-r4": [9]
        ]

        let upgHome = root.appendingPathComponent("home-r4-upg", isDirectory: true)
        let upgConvDir = upgHome.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        let upgBaseLog = upgHome.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let upgR4Log = upgHome.appendingPathComponent(".gemini/antigravity/brain/conv-r4/.system_generated/logs/transcript.jsonl")
        let upgV4URL = upgHome.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
        try FileManager.default.createDirectory(at: upgConvDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: upgBaseLog.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: upgR4Log.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: upgV4URL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: seedBaseLog, to: upgBaseLog)
        // At upgrade time, conv-r4 log contains ONLY new step 10 = 100 on the SAME day!
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":10,"created_at":"\(tStr)","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: upgR4Log)
        let r4JSON = String(data: try JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]), encoding: .utf8)!
            .replacingOccurrences(of: "home-r4-seed", with: "home-r4-upg")
        try Data(r4JSON.utf8).write(to: upgV4URL)

        let upgProvider = AntigravityCostProvider(homeDirectory: upgHome.path, timeZone: utc)
        let u1 = try await upgProvider.fetchUsage()
        let u2 = try await upgProvider.fetchUsage()
        let t1 = u1.extra["overall.nonProxy.totalTokens"]?.value as? Int
        let t2 = u2.extra["overall.nonProxy.totalTokens"]?.value as? Int
        try check(t1 == 210, "§14 #1 Round-4 upgrade distinguishes accepted step 9 from new step 10 (= 210, got \(String(describing: t1)))")
        try check(t2 == 210, "§14 #1 refresh stays 210 (got \(String(describing: t2)))")

        // Step 9's legacy ID MUST remain protected against checkpoint step 9 in DB
        try createConversationDB(at: upgConvDir.appendingPathComponent("conv-r4.db"), genRows: [], stepRows: [(9, 23, 3, cp100)], walMode: false)
        let u3 = try await upgProvider.fetchUsage()
        try check((u3.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 210, "§14 #1 preserves legacy step 9 ID so DB checkpoint 9 does not double-count (= 210)")
    }

    // MARK: - 2c2a5. Legacy Opaque Shortened Conv Accepts Post-Upgrade Checkpoint (§14 #2)

    private static func testLegacyOpaqueShortenedConvAcceptsNewPostUpgradeCheckpoint(root: URL) async throws {
        let now = Date()
        let utc = TimeZone(secondsFromGMT: 0)!
        let tsOld = Int(now.addingTimeInterval(-30).timeIntervalSince1970)
        let tStr = ISO8601DateFormatter().string(from: now.addingTimeInterval(-30))
        let cp50New = encodeCheckpointStepMeta(createdSeconds: Int(now.addingTimeInterval(20).timeIntervalSince1970), modelEnum: 1535, inTok: 40, outTok: 10, cacheTok: 0, useFallback28: false)

        let seedHome = root.appendingPathComponent("home-s14-2-seed", isDirectory: true)
        let seedBase = seedHome.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let seedShort = seedHome.appendingPathComponent(".gemini/antigravity/brain/conv-short/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: seedBase.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: seedShort.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":1,"created_at":"\(tStr)","input_tokens":8,"output_tokens":2,"cache_read_tokens":0}
        """.utf8).write(to: seedBase)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":9,"created_at":"\(tStr)","input_tokens":80,"output_tokens":10,"cache_read_tokens":0}
        {"type":"PLANNER_RESPONSE","step_index":10,"created_at":"\(tStr)","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: seedShort)
        _ = try await AntigravityCostProvider(homeDirectory: seedHome.path, timeZone: utc).fetchUsage()

        let rawSeed = try Data(contentsOf: seedHome.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json"))
        guard var dict = try JSONSerialization.jsonObject(with: rawSeed) as? [String: Any] else {
            throw Failure("Failed decoding §14 #2 seed archive")
        }
        for k in [
            "acceptedTranscriptStepIndices", "transcriptSteps", "checkpointSteps", "transcriptBaseDays",
            "legacyUnabsorbedTranscriptFiles", "legacyOpaqueTranscriptConvKeys",
            "checkpointBaseDays", "legacySuppressedCheckpointSteps", "legacyCheckpointWatermarkAt"
        ] {
            dict.removeValue(forKey: k)
        }
        dict["updatedAt"] = SharedFormatters.iso8601String(from: now.addingTimeInterval(-10))
        dict["fullHistoryImportedAt"] = SharedFormatters.iso8601String(from: now.addingTimeInterval(-10))

        let upgHome = root.appendingPathComponent("home-s14-2-upg", isDirectory: true)
        let upgConvDir = upgHome.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        let upgBase = upgHome.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let upgShort = upgHome.appendingPathComponent(".gemini/antigravity/brain/conv-short/.system_generated/logs/transcript.jsonl")
        let upgV4 = upgHome.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
        try FileManager.default.createDirectory(at: upgConvDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: upgBase.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: upgShort.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: upgV4.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: seedBase, to: upgBase)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":10,"created_at":"\(tStr)","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: upgShort)
        let dbShort = upgConvDir.appendingPathComponent("conv-short.db")
        try createConversationDB(at: dbShort, genRows: [], stepRows: [], walMode: false)

        let upgJSON = String(data: try JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]), encoding: .utf8)!
            .replacingOccurrences(of: "home-s14-2-seed", with: "home-s14-2-upg")
        try Data(upgJSON.utf8).write(to: upgV4)

        let provider = AntigravityCostProvider(homeDirectory: upgHome.path, timeZone: utc)
        let s1 = try await provider.fetchUsage()
        let s2 = try await provider.fetchUsage()
        try check((s1.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 200, "§14 #2 Fetch 1 preserves shortened step 9 remainder (= 200)")
        try check((s2.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 200, "§14 #2 Fetch 2 stays 200")

        // Now SAME conversation adds pre-watermark old CP step 9 (90, must suppress) + NEW post-upgrade CP step 11 (50, must count -> 250)
        let cp90Old = encodeCheckpointStepMeta(createdSeconds: tsOld, modelEnum: 1535, inTok: 80, outTok: 10, cacheTok: 0, useFallback28: false)
        try? FileManager.default.removeItem(at: dbShort)
        try createConversationDB(at: dbShort, genRows: [], stepRows: [(9, 23, 3, cp90Old), (11, 23, 3, cp50New)], walMode: false)
        let s3 = try await provider.fetchUsage()
        let s4 = try await provider.fetchUsage()
        let t3 = s3.extra["overall.nonProxy.totalTokens"]?.value as? Int
        let t4 = s4.extra["overall.nonProxy.totalTokens"]?.value as? Int
        try check(t3 == 250, "§14 #2 same conv accepts post-upgrade CP step 11 (+50) while suppressing old step 9 (= 250, got \(String(describing: t3)))")
        try check(t4 == 250, "§14 #2 refresh stays 250 (got \(String(describing: t4)))")
    }

    // MARK: - 2c2a6. Legacy Checkpoint Base Survives Partial DB & Deletion (§14 #3)

    private static func testLegacyCheckpointBaseSurvivesPartialUnreadableDBAndDeletion(root: URL) async throws {
        let now = Date()
        let utc = TimeZone(secondsFromGMT: 0)!
        let ts = Int(now.addingTimeInterval(-30).timeIntervalSince1970)
        let tStr = ISO8601DateFormatter().string(from: now.addingTimeInterval(-30))
        let cp40 = encodeCheckpointStepMeta(createdSeconds: ts, modelEnum: 1535, inTok: 30, outTok: 10, cacheTok: 0, useFallback28: false)
        let cp30 = encodeCheckpointStepMeta(createdSeconds: ts, modelEnum: 1535, inTok: 25, outTok: 5, cacheTok: 0, useFallback28: false)

        // Seed pre-Round-5 legacy v4 archive with base 10 + checkpoint step 10 = 40 -> 50
        let seedHome = root.appendingPathComponent("home-s14-3-seed", isDirectory: true)
        let seedConvDir = seedHome.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        let seedBase = seedHome.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: seedConvDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: seedBase.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":1,"created_at":"\(tStr)","input_tokens":8,"output_tokens":2,"cache_read_tokens":0}
        """.utf8).write(to: seedBase)
        try createConversationDB(at: seedConvDir.appendingPathComponent("conv-part.db"), genRows: [], stepRows: [(10, 23, 3, cp40)], walMode: false)
        _ = try await AntigravityCostProvider(homeDirectory: seedHome.path, timeZone: utc).fetchUsage()

        let rawSeed = try Data(contentsOf: seedHome.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json"))
        guard var dict = try JSONSerialization.jsonObject(with: rawSeed) as? [String: Any] else {
            throw Failure("Failed decoding §14 #3 seed archive")
        }
        for k in [
            "acceptedTranscriptStepIndices", "transcriptSteps", "checkpointSteps", "transcriptBaseDays",
            "legacyUnabsorbedTranscriptFiles", "legacyOpaqueTranscriptConvKeys",
            "checkpointBaseDays", "legacySuppressedCheckpointSteps", "legacyCheckpointWatermarkAt"
        ] {
            dict.removeValue(forKey: k)
        }
        dict["updatedAt"] = SharedFormatters.iso8601String(from: now.addingTimeInterval(-10))
        dict["fullHistoryImportedAt"] = SharedFormatters.iso8601String(from: now.addingTimeInterval(-10))

        let upgHome = root.appendingPathComponent("home-s14-3-upg", isDirectory: true)
        let upgConvDir = upgHome.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        let upgBase = upgHome.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let upgV4 = upgHome.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
        try FileManager.default.createDirectory(at: upgConvDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: upgBase.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: upgV4.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: seedBase, to: upgBase)
        let upgJSON = String(data: try JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]), encoding: .utf8)!
            .replacingOccurrences(of: "home-s14-3-seed", with: "home-s14-3-upg")
        try Data(upgJSON.utf8).write(to: upgV4)

        // Mutated DB: step 10 counter out of Int (!isAuthoritative), step 11 = 30 readable
        let badUsage = fieldVarint(1, 1535) + fieldVarint(2, UInt64(Int.max) + 1)
        let badMeta = encodeStepCreatedMeta(seconds: ts) + fieldBytes(9, badUsage)
        let dbPart = upgConvDir.appendingPathComponent("conv-part.db")
        try createConversationDB(at: dbPart, genRows: [], stepRows: [(10, 23, 3, badMeta), (11, 23, 3, cp30)], walMode: false)

        let provider = AntigravityCostProvider(homeDirectory: upgHome.path, timeZone: utc)
        let u1 = try await provider.fetchUsage()
        try check((u1.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 50, "§14 #3 partial unreadable DB keeps legacy CP 40 + base 10 (= 50)")

        // Delete DB then add transcript step 11 = 30 -> 10 base + 40 legacy CP + 30 transcript step 11 = 80
        try FileManager.default.removeItem(at: dbPart)
        let partLog = upgHome.appendingPathComponent(".gemini/antigravity/brain/conv-part/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: partLog.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":11,"created_at":"\(tStr)","input_tokens":25,"output_tokens":5,"cache_read_tokens":0}
        """.utf8).write(to: partLog)

        let u2 = try await provider.fetchUsage()
        let u3 = try await provider.fetchUsage()
        let t2 = u2.extra["overall.nonProxy.totalTokens"]?.value as? Int
        let t3 = u3.extra["overall.nonProxy.totalTokens"]?.value as? Int
        try check(t2 == 80, "§14 #3 after DB deletion + transcript step 11 preserves legacy CP 40 (= 80, got \(String(describing: t2)))")
        try check(t3 == 80, "§14 #3 refresh stays 80 (got \(String(describing: t3)))")
    }

    // MARK: - 2c2a7. Checkpoint Step ID Change With Identical Totals Persists (§14 #4)

    private static func testCheckpointStepIDChangeWithIdenticalTotalsPersistsToDisk(root: URL) async throws {
        let now = Date()
        let utc = TimeZone(secondsFromGMT: 0)!
        let ts = Int(now.addingTimeInterval(-30).timeIntervalSince1970)
        let tStr = ISO8601DateFormatter().string(from: now.addingTimeInterval(-30))
        let cp100 = encodeCheckpointStepMeta(createdSeconds: ts, modelEnum: 1535, inTok: 90, outTok: 10, cacheTok: 0, useFallback28: false)

        let home = root.appendingPathComponent("home-s14-4-main", isDirectory: true)
        let convDir = home.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        let baseLog = home.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: baseLog.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":1,"created_at":"\(tStr)","input_tokens":8,"output_tokens":2,"cache_read_tokens":0}
        """.utf8).write(to: baseLog)
        let dbURL = convDir.appendingPathComponent("conv-rename.db")
        try createConversationDB(at: dbURL, genRows: [], stepRows: [(10, 23, 3, cp100)], walMode: false)

        let provider = AntigravityCostProvider(homeDirectory: home.path, timeZone: utc)
        let u1 = try await provider.fetchUsage()
        try check((u1.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 110, "§14 #4 baseline 10 + CP step 10 (100) = 110")
        let v4URL = home.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
        let bytes1 = try Data(contentsOf: v4URL)

        // Replace CP step 10 with step 11 using IDENTICAL model, timestamp, and counters (total still 110)
        try? FileManager.default.removeItem(at: dbURL)
        try createConversationDB(at: dbURL, genRows: [], stepRows: [(11, 23, 3, cp100)], walMode: false)
        let u2 = try await provider.fetchUsage()
        try check((u2.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 110, "§14 #4 renamed step 11 keeps total 110")
        let bytes2 = try Data(contentsOf: v4URL)
        try check(bytes1 != bytes2, "§14 #4 archive JSON on disk MUST update when checkpoint step ID changes even with identical bucket")

        // Delete DB + add transcript step 11 = 100 in a fresh cold-restart home copying the saved archive -> 110 (not 210!)
        let homeCold = root.appendingPathComponent("home-s14-4-cold", isDirectory: true)
        let coldBase = homeCold.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let coldRenameLog = homeCold.appendingPathComponent(".gemini/antigravity/brain/conv-rename/.system_generated/logs/transcript.jsonl")
        let coldV4 = homeCold.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
        try FileManager.default.createDirectory(at: coldBase.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: coldRenameLog.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: coldV4.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: baseLog, to: coldBase)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":11,"created_at":"\(tStr)","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: coldRenameLog)
        let v4Text = String(data: bytes2, encoding: .utf8)!
            .replacingOccurrences(of: "home-s14-4-main", with: "home-s14-4-cold")
        try Data(v4Text.utf8).write(to: coldV4)

        let coldProvider = AntigravityCostProvider(homeDirectory: homeCold.path, timeZone: utc)
        let uCold = try await coldProvider.fetchUsage()
        let coldTok = uCold.extra["overall.nonProxy.totalTokens"]?.value as? Int
        try check(coldTok == 110, "§14 #4 cold restart deduplicates transcript step 11 against persisted CP step 11 (= 110, got \(String(describing: coldTok)))")
    }

    // MARK: - 2c2a8. TimeZone Shift Across Midnight Does Not Double-Count Step (§14 #5)

    private static func testTimeZoneChangeAcrossMidnightDoesNotDoubleCountStep(root: URL) async throws {
        let now = Date()
        let utc = TimeZone(secondsFromGMT: 0)!
        let plus7 = TimeZone(secondsFromGMT: 7 * 3600)!
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = utc
        let todayStartUTC = cal.startOfDay(for: now)
        let yesterdayNoonUTC = todayStartUTC.addingTimeInterval(-12 * 3600)
        let yesterdayLateUTC = todayStartUTC.addingTimeInterval(-30 * 60) // 23:30Z -> next calendar day in UTC+07:00
        let iso = ISO8601DateFormatter()

        let home = root.appendingPathComponent("home-s14-5-tz", isDirectory: true)
        let baseLog = home.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let tzLog = home.appendingPathComponent(".gemini/antigravity/brain/conv-tz/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: baseLog.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tzLog.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":1,"created_at":"\(iso.string(from: yesterdayNoonUTC))","input_tokens":8,"output_tokens":2,"cache_read_tokens":0}
        """.utf8).write(to: baseLog)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":9,"created_at":"\(iso.string(from: yesterdayLateUTC))","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: tzLog)

        let pUTC = AntigravityCostProvider(homeDirectory: home.path, timeZone: utc)
        let uUTC = try await pUTC.fetchUsage()
        try check((uUTC.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 110, "§14 #5 UTC initial scan = 110")

        let pPlus7 = AntigravityCostProvider(homeDirectory: home.path, timeZone: plus7)
        let uP7_1 = try await pPlus7.fetchUsage()
        let uP7_2 = try await pPlus7.fetchUsage()
        let tokP7_1 = uP7_1.extra["overall.nonProxy.totalTokens"]?.value as? Int
        let tokP7_2 = uP7_2.extra["overall.nonProxy.totalTokens"]?.value as? Int
        try check(tokP7_1 == 110, "§14 #5 switching UTC -> UTC+07:00 moves step 9 day without double-counting (= 110, got \(String(describing: tokP7_1)))")
        try check(tokP7_2 == 110, "§14 #5 refresh in UTC+07:00 stays 110 (got \(String(describing: tokP7_2)))")
    }

    // MARK: - 2c2a9. Round-4 Legacy Known Step Growth Does Not Double-Count (§16 #1)

    private static func testRound4LegacyKnownStepGrowthDoesNotDoubleCount(root: URL) async throws {
        let now = Date()
        let utc = TimeZone(secondsFromGMT: 0)!
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = utc
        let dayAnchor = cal.startOfDay(for: now).addingTimeInterval(3_600) // 01:00Z today -> all offsets stay on same day
        let iso = ISO8601DateFormatter()
        let tBase = iso.string(from: dayAnchor.addingTimeInterval(-30))
        let tRow2Pre = iso.string(from: dayAnchor.addingTimeInterval(-20))
        let tWatermark = iso.string(from: dayAnchor.addingTimeInterval(-10))
        let tRow2Post = iso.string(from: dayAnchor.addingTimeInterval(20))

        func runCase(name: String, secondRowTimestamp: String) async throws {
            let seedHome = root.appendingPathComponent("home-s16-1-seed-\(name)", isDirectory: true)
            let seedBase = seedHome.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
            let seedR4 = seedHome.appendingPathComponent(".gemini/antigravity/brain/conv-r4/.system_generated/logs/transcript.jsonl")
            try FileManager.default.createDirectory(at: seedBase.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: seedR4.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("""
            {"type":"PLANNER_RESPONSE","step_index":1,"created_at":"\(tBase)","input_tokens":8,"output_tokens":2,"cache_read_tokens":0}
            """.utf8).write(to: seedBase)
            try Data("""
            {"type":"PLANNER_RESPONSE","step_index":9,"created_at":"\(tBase)","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
            """.utf8).write(to: seedR4)
            _ = try await AntigravityCostProvider(homeDirectory: seedHome.path, timeZone: utc).fetchUsage()

            let rawSeed = try Data(contentsOf: seedHome.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json"))
            guard var dict = try JSONSerialization.jsonObject(with: rawSeed) as? [String: Any] else {
                throw Failure("Failed decoding §16 #1 seed archive")
            }
            for k in [
                "transcriptSteps", "checkpointSteps", "transcriptBaseDays",
                "legacyUnabsorbedTranscriptFiles", "legacyOpaqueTranscriptConvKeys",
                "checkpointBaseDays", "legacySuppressedCheckpointSteps", "legacyCheckpointWatermarkAt"
            ] {
                dict.removeValue(forKey: k)
            }
            dict["updatedAt"] = tWatermark
            dict["fullHistoryImportedAt"] = tWatermark
            dict["acceptedTranscriptStepIndices"] = [
                "desktop:conv-base": [1],
                "desktop:conv-r4": [9]
            ]

            let upgHome = root.appendingPathComponent("home-s16-1-upg-\(name)", isDirectory: true)
            let upgBase = upgHome.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
            let upgR4 = upgHome.appendingPathComponent(".gemini/antigravity/brain/conv-r4/.system_generated/logs/transcript.jsonl")
            let upgV4 = upgHome.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
            try FileManager.default.createDirectory(at: upgBase.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: upgR4.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: upgV4.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: seedBase, to: upgBase)
            try Data("""
            {"type":"PLANNER_RESPONSE","step_index":9,"created_at":"\(tBase)","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
            {"type":"PLANNER_RESPONSE","step_index":9,"created_at":"\(secondRowTimestamp)","input_tokens":15,"output_tokens":5,"cache_read_tokens":0}
            """.utf8).write(to: upgR4)
            let r4JSON = String(data: try JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]), encoding: .utf8)!
                .replacingOccurrences(of: "home-s16-1-seed-\(name)", with: "home-s16-1-upg-\(name)")
            try Data(r4JSON.utf8).write(to: upgV4)

            let provider = AntigravityCostProvider(homeDirectory: upgHome.path, timeZone: utc)
            let u1 = try await provider.fetchUsage()
            let u2 = try await provider.fetchUsage()
            let tok1 = u1.extra["overall.nonProxy.totalTokens"]?.value as? Int
            let tok2 = u2.extra["overall.nonProxy.totalTokens"]?.value as? Int
            try check(tok1 == 130, "§16 #1 (\(name)) matched step 9 growth 100 -> 120 adds net +20 (= 130, got \(String(describing: tok1)))")
            try check(tok2 == 130, "§16 #1 (\(name)) refresh stays 130 (got \(String(describing: tok2)))")
        }

        try await runCase(name: "pre-wm", secondRowTimestamp: tRow2Pre)
        try await runCase(name: "post-wm", secondRowTimestamp: tRow2Post)
    }

    // MARK: - 2c2a10. Post-Watermark Transcript Not Absorbed by Opaque Legacy History (§16 #2)

    private static func testPostWatermarkTranscriptNotAbsorbedByOpaqueLegacyHistory(root: URL) async throws {
        let now = Date()
        let utc = TimeZone(secondsFromGMT: 0)!
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = utc
        let dayAnchor = cal.startOfDay(for: now).addingTimeInterval(3_600) // 01:00Z today -> +150s stays on same day
        let iso = ISO8601DateFormatter()
        let tOld = iso.string(from: dayAnchor.addingTimeInterval(-60))
        let tWatermark = iso.string(from: dayAnchor)
        let tPost = iso.string(from: dayAnchor.addingTimeInterval(150))

        let seedHome = root.appendingPathComponent("home-s16-2-seed", isDirectory: true)
        let seedBase = seedHome.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let seedWm = seedHome.appendingPathComponent(".gemini/antigravity/brain/conv-wm/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: seedBase.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: seedWm.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":1,"created_at":"\(tOld)","input_tokens":8,"output_tokens":2,"cache_read_tokens":0}
        """.utf8).write(to: seedBase)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":9,"created_at":"\(tOld)","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: seedWm)
        _ = try await AntigravityCostProvider(homeDirectory: seedHome.path, timeZone: utc).fetchUsage()

        let rawSeed = try Data(contentsOf: seedHome.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json"))
        guard var dict = try JSONSerialization.jsonObject(with: rawSeed) as? [String: Any] else {
            throw Failure("Failed decoding §16 #2 seed archive")
        }
        for k in [
            "acceptedTranscriptStepIndices", "transcriptSteps", "checkpointSteps", "transcriptBaseDays",
            "legacyUnabsorbedTranscriptFiles", "legacyOpaqueTranscriptConvKeys",
            "checkpointBaseDays", "legacySuppressedCheckpointSteps", "legacyCheckpointWatermarkAt"
        ] {
            dict.removeValue(forKey: k)
        }
        dict["updatedAt"] = tWatermark
        dict["fullHistoryImportedAt"] = tWatermark

        let upgHome = root.appendingPathComponent("home-s16-2-upg", isDirectory: true)
        let upgConvDir = upgHome.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        let upgBase = upgHome.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let upgWm = upgHome.appendingPathComponent(".gemini/antigravity/brain/conv-wm/.system_generated/logs/transcript.jsonl")
        let upgV4 = upgHome.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
        try FileManager.default.createDirectory(at: upgConvDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: upgBase.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: upgWm.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: upgV4.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: seedBase, to: upgBase)
        // New step 10 = 100 created 150s AFTER watermark on the SAME day
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":10,"created_at":"\(tPost)","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: upgWm)
        let upgJSON = String(data: try JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]), encoding: .utf8)!
            .replacingOccurrences(of: "home-s16-2-seed", with: "home-s16-2-upg")
        try Data(upgJSON.utf8).write(to: upgV4)

        let provider = AntigravityCostProvider(homeDirectory: upgHome.path, timeZone: utc)
        let u1 = try await provider.fetchUsage()
        let u2 = try await provider.fetchUsage()
        let t1 = u1.extra["overall.nonProxy.totalTokens"]?.value as? Int
        let t2 = u2.extra["overall.nonProxy.totalTokens"]?.value as? Int
        try check(t1 == 210, "§16 #2 post-watermark transcript (+150s same day) is NOT absorbed by opaque legacy base (= 210, got \(String(describing: t1)))")
        try check(t2 == 210, "§16 #2 refresh stays 210 (got \(String(describing: t2)))")

        // Pre-watermark DB checkpoint step 9 (100) still stays suppressed -> 210
        let cp100Old = encodeCheckpointStepMeta(createdSeconds: Int(dayAnchor.addingTimeInterval(-60).timeIntervalSince1970), modelEnum: 1535, inTok: 90, outTok: 10, cacheTok: 0, useFallback28: false)
        try createConversationDB(at: upgConvDir.appendingPathComponent("conv-wm.db"), genRows: [], stepRows: [(9, 23, 3, cp100Old)], walMode: false)
        let u3 = try await provider.fetchUsage()
        try check((u3.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 210, "§16 #2 old DB checkpoint step 9 stays suppressed (= 210)")
    }

    // MARK: - 2c2a11. Opaque Checkpoint Does Not Promote Smaller Pre-Watermark Step (§16 #3)

    private static func testOpaqueCheckpointDoesNotPromoteSmallerPreWatermarkStep(root: URL) async throws {
        let now = Date()
        let utc = TimeZone(secondsFromGMT: 0)!
        let tsOld = Int(now.addingTimeInterval(-30).timeIntervalSince1970)
        let tsNew = Int(now.addingTimeInterval(20).timeIntervalSince1970)
        let tOldStr = ISO8601DateFormatter().string(from: now.addingTimeInterval(-30))
        let cp50 = encodeCheckpointStepMeta(createdSeconds: tsOld, modelEnum: 1535, inTok: 40, outTok: 10, cacheTok: 0, useFallback28: false)
        let cp40Old = encodeCheckpointStepMeta(createdSeconds: tsOld, modelEnum: 1535, inTok: 30, outTok: 10, cacheTok: 0, useFallback28: false)
        let cp30New = encodeCheckpointStepMeta(createdSeconds: tsNew, modelEnum: 1535, inTok: 25, outTok: 5, cacheTok: 0, useFallback28: false)

        // Seed v4: baseline 10 + transcript 100 (step 9=40, step 10=60) + checkpoint step 20 = 50 -> 160
        let seedHome = root.appendingPathComponent("home-s16-3-seed", isDirectory: true)
        let seedConvDir = seedHome.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        let seedBase = seedHome.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let seedLog = seedHome.appendingPathComponent(".gemini/antigravity/brain/conv-opcp/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: seedConvDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: seedBase.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: seedLog.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":1,"created_at":"\(tOldStr)","input_tokens":8,"output_tokens":2,"cache_read_tokens":0}
        """.utf8).write(to: seedBase)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":9,"created_at":"\(tOldStr)","input_tokens":30,"output_tokens":10,"cache_read_tokens":0}
        {"type":"PLANNER_RESPONSE","step_index":10,"created_at":"\(tOldStr)","input_tokens":50,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: seedLog)
        try createConversationDB(at: seedConvDir.appendingPathComponent("conv-opcp.db"), genRows: [], stepRows: [(20, 23, 3, cp50)], walMode: false)
        _ = try await AntigravityCostProvider(homeDirectory: seedHome.path, timeZone: utc).fetchUsage()

        let rawSeed = try Data(contentsOf: seedHome.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json"))
        guard var dict = try JSONSerialization.jsonObject(with: rawSeed) as? [String: Any] else {
            throw Failure("Failed decoding §16 #3 seed archive")
        }
        for k in [
            "acceptedTranscriptStepIndices", "transcriptSteps", "checkpointSteps", "transcriptBaseDays",
            "legacyUnabsorbedTranscriptFiles", "legacyOpaqueTranscriptConvKeys",
            "checkpointBaseDays", "legacySuppressedCheckpointSteps", "legacyCheckpointWatermarkAt"
        ] {
            dict.removeValue(forKey: k)
        }
        dict["updatedAt"] = SharedFormatters.iso8601String(from: now.addingTimeInterval(-10))
        dict["fullHistoryImportedAt"] = SharedFormatters.iso8601String(from: now.addingTimeInterval(-10))

        let upgHome = root.appendingPathComponent("home-s16-3-upg", isDirectory: true)
        let upgConvDir = upgHome.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        let upgBase = upgHome.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let upgV4 = upgHome.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
        try FileManager.default.createDirectory(at: upgConvDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: upgBase.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: upgV4.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: seedBase, to: upgBase)
        let upgJSON = String(data: try JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]), encoding: .utf8)!
            .replacingOccurrences(of: "home-s16-3-seed", with: "home-s16-3-upg")
        try Data(upgJSON.utf8).write(to: upgV4)

        // Restore authoritative DB containing ONLY smaller pre-watermark step 9 = 40 (no step 20)
        let dbOp = upgConvDir.appendingPathComponent("conv-opcp.db")
        try createConversationDB(at: dbOp, genRows: [], stepRows: [(9, 23, 3, cp40Old)], walMode: false)

        let provider = AntigravityCostProvider(homeDirectory: upgHome.path, timeZone: utc)
        let u1 = try await provider.fetchUsage()
        let u2 = try await provider.fetchUsage()
        try check((u1.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 160, "§16 #3 smaller pre-watermark step 9 (40 <= 50) keeps opaque base (= 160)")
        try check((u2.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 160, "§16 #3 refresh stays 160")

        // Delete DB -> total MUST stay 160 (not 150) and step 9 must NOT be in checkpointSteps
        try FileManager.default.removeItem(at: dbOp)
        let u3 = try await provider.fetchUsage()
        try check((u3.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 160, "§16 #3 after DB deletion stays 160 without falsely promoting step 9")
        let savedObj = try JSONSerialization.jsonObject(with: try Data(contentsOf: upgV4)) as? [String: Any]
        let savedCPSteps = savedObj?["checkpointSteps"] as? [String: [String: Any]]
        try check(savedCPSteps?["desktop:conv-opcp"]?["9"] == nil, "§16 #3 checkpointSteps does NOT contain unverified pre-watermark step 9")

        // Post-watermark step 25 (30) alongside pre-watermark step 9 (40) still accrues -> 190
        try createConversationDB(at: dbOp, genRows: [], stepRows: [(9, 23, 3, cp40Old), (25, 23, 3, cp30New)], walMode: false)
        let u4 = try await provider.fetchUsage()
        try check((u4.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 190, "§16 #3 post-watermark step 25 (+30) accrues cleanly (= 190)")

        // Authoritative truly empty DB reconciles legacy base cleanly -> 110
        try? FileManager.default.removeItem(at: dbOp)
        try createConversationDB(at: dbOp, genRows: [], stepRows: [], walMode: false)
        let u5 = try await provider.fetchUsage()
        try check((u5.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 110, "§16 #3 authoritative empty DB reconciles legacy base cleanly (= 110)")
    }

    // MARK: - 2c2a12. Round-5 Schema Migration Preserves Legacy Checkpoint on Partial DB (§16 #4)

    private static func testRound5SchemaMigrationPreservesLegacyCheckpointOnPartialDB(root: URL) async throws {
        let now = Date()
        let utc = TimeZone(secondsFromGMT: 0)!
        let ts = Int(now.addingTimeInterval(-30).timeIntervalSince1970)
        let tStr = ISO8601DateFormatter().string(from: now.addingTimeInterval(-30))
        let cp40 = encodeCheckpointStepMeta(createdSeconds: ts, modelEnum: 1535, inTok: 30, outTok: 10, cacheTok: 0, useFallback28: false)
        let cp100 = encodeCheckpointStepMeta(createdSeconds: ts, modelEnum: 1535, inTok: 90, outTok: 10, cacheTok: 0, useFallback28: false)

        // Seed 150: base 10 + conv-r5 CP (40) + conv-r5-tracked CP (100)
        let seedHome = root.appendingPathComponent("home-s16-4-seed", isDirectory: true)
        let seedConvDir = seedHome.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        let seedBase = seedHome.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: seedConvDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: seedBase.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":1,"created_at":"\(tStr)","input_tokens":8,"output_tokens":2,"cache_read_tokens":0}
        """.utf8).write(to: seedBase)
        try createConversationDB(at: seedConvDir.appendingPathComponent("conv-r5.db"), genRows: [], stepRows: [(10, 23, 3, cp40)], walMode: false)
        try createConversationDB(at: seedConvDir.appendingPathComponent("conv-r5-tracked.db"), genRows: [], stepRows: [(1, 23, 3, cp100)], walMode: false)
        _ = try await AntigravityCostProvider(homeDirectory: seedHome.path, timeZone: utc).fetchUsage()

        // Mutate archive into valid Round-5 schema:
        // - HAS transcriptSteps (with plain "1" key)
        // - HAS checkpointSteps ONLY for conv-r5-tracked (conv-r5 remains aggregate-only in fileDays)
        // - NO checkpointBaseDays, NO legacyCheckpointWatermarkAt
        let rawSeed = try Data(contentsOf: seedHome.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json"))
        guard var dict = try JSONSerialization.jsonObject(with: rawSeed) as? [String: Any] else {
            throw Failure("Failed decoding §16 #4 seed archive")
        }
        if var cpSteps = dict["checkpointSteps"] as? [String: Any] {
            cpSteps.removeValue(forKey: "desktop:conv-r5")
            dict["checkpointSteps"] = cpSteps
        }
        for k in [
            "checkpointBaseDays", "legacyCheckpointWatermarkAt",
            "legacySuppressedCheckpointSteps", "acceptedTranscriptStepIndices"
        ] {
            dict.removeValue(forKey: k)
        }
        dict["updatedAt"] = SharedFormatters.iso8601String(from: now.addingTimeInterval(-10))
        dict["fullHistoryImportedAt"] = SharedFormatters.iso8601String(from: now.addingTimeInterval(-10))

        let upgHome = root.appendingPathComponent("home-s16-4-upg", isDirectory: true)
        let upgConvDir = upgHome.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        let upgBase = upgHome.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let upgV4 = upgHome.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
        try FileManager.default.createDirectory(at: upgConvDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: upgBase.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: upgV4.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: seedBase, to: upgBase)
        let upgJSON = String(data: try JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]), encoding: .utf8)!
            .replacingOccurrences(of: "home-s16-4-seed", with: "home-s16-4-upg")
        try Data(upgJSON.utf8).write(to: upgV4)

        // Fetch 1 (no DB): must be 150 (no drop of conv-r5's 40, no double-count of conv-r5-tracked's 100)
        let provider = AntigravityCostProvider(homeDirectory: upgHome.path, timeZone: utc)
        let u1 = try await provider.fetchUsage()
        let t1 = u1.extra["overall.nonProxy.totalTokens"]?.value as? Int
        try check(t1 == 150, "§16 #4 Round-5 archive without DB keeps 40 legacy + 100 tracked + 10 base (= 150, got \(String(describing: t1)))")

        // Fetch 2: DB appears with step 10 counter > Int.max (!isAuthoritative) -> MUST stay 150
        let badUsage = fieldVarint(1, 1535) + fieldVarint(2, UInt64(Int.max) + 1)
        let badMeta = encodeStepCreatedMeta(seconds: ts) + fieldBytes(9, badUsage)
        let dbR5 = upgConvDir.appendingPathComponent("conv-r5.db")
        try createConversationDB(at: dbR5, genRows: [], stepRows: [(10, 23, 3, badMeta)], walMode: false)
        let u2 = try await provider.fetchUsage()
        let t2 = u2.extra["overall.nonProxy.totalTokens"]?.value as? Int
        try check(t2 == 150, "§16 #4 non-authoritative partial DB preserves Round-5 legacy checkpoint 40 (= 150, got \(String(describing: t2)))")

        // Fetch 3: Delete DB -> stays 150
        try FileManager.default.removeItem(at: dbR5)
        let u3 = try await provider.fetchUsage()
        let t3 = u3.extra["overall.nonProxy.totalTokens"]?.value as? Int
        try check(t3 == 150, "§16 #4 after deleting partial DB stays 150 (got \(String(describing: t3)))")

        // Cold restart verification
        let coldHome = root.appendingPathComponent("home-s16-4-cold", isDirectory: true)
        let coldBase = coldHome.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let coldV4 = coldHome.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
        try FileManager.default.createDirectory(at: coldBase.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: coldV4.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: upgBase, to: coldBase)
        let coldText = try String(contentsOf: upgV4, encoding: .utf8)
            .replacingOccurrences(of: "home-s16-4-upg", with: "home-s16-4-cold")
        try Data(coldText.utf8).write(to: coldV4)
        let u4 = try await AntigravityCostProvider(homeDirectory: coldHome.path, timeZone: utc).fetchUsage()
        let t4 = u4.extra["overall.nonProxy.totalTokens"]?.value as? Int
        try check(t4 == 150, "§16 #4 cold restart preserves Round-5 checkpoint remainder (= 150, got \(String(describing: t4)))")
    }

    // MARK: - 2c2a13. Repeated step_index Across Successive Transcripts Preserves Both Rows (§16 #5)

    private static func testRepeatedStepIndexAcrossSuccessiveTranscriptSnapshotsPreservesBothRows(root: URL) async throws {
        let now = Date()
        let utc = TimeZone(secondsFromGMT: 0)!
        let iso = ISO8601DateFormatter()
        let tBase = iso.string(from: now.addingTimeInterval(-150))
        let tRow1 = iso.string(from: now.addingTimeInterval(-120))
        let tRow2 = iso.string(from: now.addingTimeInterval(-30))

        // Case A: successive non-prefix replacement with different row for same step_index -> 100 -> 200 -> 200
        let homeA = root.appendingPathComponent("home-s16-5-rot", isDirectory: true)
        let baseA = homeA.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let logDirA = homeA.appendingPathComponent(".gemini/antigravity/brain/conv-rep/.system_generated/logs", isDirectory: true)
        try FileManager.default.createDirectory(at: baseA.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: logDirA, withIntermediateDirectories: true)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":1,"created_at":"\(tBase)","input_tokens":8,"output_tokens":2,"cache_read_tokens":0}
        """.utf8).write(to: baseA)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":9,"created_at":"\(tRow1)","input_tokens":80,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: logDirA.appendingPathComponent("transcript_full.jsonl"))

        let providerA = AntigravityCostProvider(homeDirectory: homeA.path, timeZone: utc)
        let a1 = try await providerA.fetchUsage()
        try check((a1.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 100, "§16 #5 initial transcript_full step 9 (90) + base 10 = 100")

        // Create transcript.jsonl with ONLY a different row sharing step_index: 9 (= 100 at T2)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":9,"created_at":"\(tRow2)","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: logDirA.appendingPathComponent("transcript.jsonl"))
        let a2 = try await providerA.fetchUsage()
        let a3 = try await providerA.fetchUsage()
        let tokA2 = a2.extra["overall.nonProxy.totalTokens"]?.value as? Int
        let tokA3 = a3.extra["overall.nonProxy.totalTokens"]?.value as? Int
        try check(tokA2 == 200, "§16 #5 successive transcript with distinct step 9 row preserves earlier row (= 200, got \(String(describing: tokA2)))")
        try check(tokA3 == 200, "§16 #5 refresh stays 200 (got \(String(describing: tokA3)))")

        // Case B: one-file control containing both rows -> exact parity (= 200)
        let homeB = root.appendingPathComponent("home-s16-5-ctrl", isDirectory: true)
        let baseB = homeB.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let logB = homeB.appendingPathComponent(".gemini/antigravity/brain/conv-rep/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: baseB.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: logB.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: baseA, to: baseB)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":9,"created_at":"\(tRow1)","input_tokens":80,"output_tokens":10,"cache_read_tokens":0}
        {"type":"PLANNER_RESPONSE","step_index":9,"created_at":"\(tRow2)","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: logB)
        let b1 = try await AntigravityCostProvider(homeDirectory: homeB.path, timeZone: utc).fetchUsage()
        try check((b1.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 200, "§16 #5 single-file control with both step 9 rows matches (= 200)")

        // Case C: duplicate copy control (transcript.jsonl repeats exact same row as transcript_full.jsonl) -> 100 -> 100
        let homeC = root.appendingPathComponent("home-s16-5-dup", isDirectory: true)
        let baseC = homeC.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let logDirC = homeC.appendingPathComponent(".gemini/antigravity/brain/conv-dup/.system_generated/logs", isDirectory: true)
        try FileManager.default.createDirectory(at: baseC.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: logDirC, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: baseA, to: baseC)
        let exactRow1 = """
        {"type":"PLANNER_RESPONSE","step_index":9,"created_at":"\(tRow1)","input_tokens":80,"output_tokens":10,"cache_read_tokens":0}
        """
        try Data(exactRow1.utf8).write(to: logDirC.appendingPathComponent("transcript_full.jsonl"))
        let providerC = AntigravityCostProvider(homeDirectory: homeC.path, timeZone: utc)
        _ = try await providerC.fetchUsage()
        try Data(exactRow1.utf8).write(to: logDirC.appendingPathComponent("transcript.jsonl"))
        let c2 = try await providerC.fetchUsage()
        let c3 = try await providerC.fetchUsage()
        try check((c2.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 100, "§16 #5 identical row in transcript.jsonl does NOT double-count (= 100)")
        try check((c3.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 100, "§16 #5 duplicate control refresh stays 100")
    }

    // MARK: - 2c2a14. Deferred Round-4 & Opaque Backfill Preserves Late Restored History (§18 #1A & #1B)

    private static func testDeferredRound4AndOpaqueBackfillPreservesLateRestoredHistory(root: URL) async throws {
        let now = Date()
        let utc = TimeZone(secondsFromGMT: 0)!
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = utc
        let anchor = cal.startOfDay(for: now).addingTimeInterval(3_600)
        let iso = ISO8601DateFormatter()
        let tBase = iso.string(from: anchor.addingTimeInterval(-60))
        let tRow1 = iso.string(from: anchor.addingTimeInterval(-50))
        let tRow2 = iso.string(from: anchor.addingTimeInterval(-40))
        let tWatermark = iso.string(from: anchor.addingTimeInterval(-10))
        let tPost = iso.string(from: anchor.addingTimeInterval(30))

        // Probe A: Round-4 archive with step 9 = 90@T1 + 100@T2 (total 200 with base 10).
        // Upgrade initially sees only 90@T1 -> 200 -> 200 -> later 100@T2 returns -> stays 200 (not 300!), then post-wm +30 -> 230.
        let seedHomeA = root.appendingPathComponent("home-s18-1a-seed", isDirectory: true)
        let seedBaseA = seedHomeA.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let seedR4A = seedHomeA.appendingPathComponent(".gemini/antigravity/brain/conv-r4/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: seedBaseA.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: seedR4A.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":1,"created_at":"\(tBase)","input_tokens":8,"output_tokens":2,"cache_read_tokens":0}
        """.utf8).write(to: seedBaseA)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":9,"created_at":"\(tRow1)","input_tokens":80,"output_tokens":10,"cache_read_tokens":0}
        {"type":"PLANNER_RESPONSE","step_index":9,"created_at":"\(tRow2)","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: seedR4A)
        _ = try await AntigravityCostProvider(homeDirectory: seedHomeA.path, timeZone: utc).fetchUsage()

        let rawSeedA = try Data(contentsOf: seedHomeA.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json"))
        guard var dictA = try JSONSerialization.jsonObject(with: rawSeedA) as? [String: Any] else {
            throw Failure("Failed decoding §18 #1A seed archive")
        }
        for k in [
            "transcriptSteps", "checkpointSteps", "transcriptBaseDays",
            "legacyUnabsorbedTranscriptFiles", "legacyOpaqueTranscriptConvKeys",
            "checkpointBaseDays", "legacySuppressedCheckpointSteps", "legacyCheckpointWatermarkAt"
        ] {
            dictA.removeValue(forKey: k)
        }
        dictA["updatedAt"] = tWatermark
        dictA["fullHistoryImportedAt"] = tWatermark
        dictA["acceptedTranscriptStepIndices"] = ["desktop:conv-base": [1], "desktop:conv-r4": [9]]

        let upgHomeA = root.appendingPathComponent("home-s18-1a-upg", isDirectory: true)
        let upgBaseA = upgHomeA.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let upgR4A = upgHomeA.appendingPathComponent(".gemini/antigravity/brain/conv-r4/.system_generated/logs/transcript.jsonl")
        let upgV4A = upgHomeA.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
        try FileManager.default.createDirectory(at: upgBaseA.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: upgR4A.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: upgV4A.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: seedBaseA, to: upgBaseA)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":9,"created_at":"\(tRow1)","input_tokens":80,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: upgR4A)
        let upgJSONA = String(data: try JSONSerialization.data(withJSONObject: dictA, options: [.sortedKeys]), encoding: .utf8)!
            .replacingOccurrences(of: "home-s18-1a-seed", with: "home-s18-1a-upg")
        try Data(upgJSONA.utf8).write(to: upgV4A)

        let provA = AntigravityCostProvider(homeDirectory: upgHomeA.path, timeZone: utc)
        let a1 = try await provA.fetchUsage()
        let a2 = try await provA.fetchUsage()
        try check((a1.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 200, "§18 #1A partial Round-4 step 9 keeps 200")
        try check((a2.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 200, "§18 #1A refresh stays 200")

        // Restore 100@T2 row -> must NOT double-count
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":9,"created_at":"\(tRow1)","input_tokens":80,"output_tokens":10,"cache_read_tokens":0}
        {"type":"PLANNER_RESPONSE","step_index":9,"created_at":"\(tRow2)","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: upgR4A)
        let a3 = try await provA.fetchUsage()
        let a4 = try await provA.fetchUsage()
        try check((a3.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 200, "§18 #1A late restored 100@T2 absorbs cleanly without double-counting (= 200)")
        try check((a4.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 200, "§18 #1A refresh after restore stays 200")

        // Post-watermark retry step 9 (+30) accrues normally -> 230
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":9,"created_at":"\(tRow1)","input_tokens":80,"output_tokens":10,"cache_read_tokens":0}
        {"type":"PLANNER_RESPONSE","step_index":9,"created_at":"\(tRow2)","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
        {"type":"PLANNER_RESPONSE","step_index":9,"created_at":"\(tPost)","input_tokens":25,"output_tokens":5,"cache_read_tokens":0}
        """.utf8).write(to: upgR4A)
        let a5 = try await provA.fetchUsage()
        try check((a5.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 230, "§18 #1A post-watermark step 9 (+30) accrues cleanly (= 230)")

        // Probe B: Opaque v4 (no accepted IDs), baseline 10 + step 9 (100 @ T_old) = 110.
        // Upgrade sees ONLY post-watermark step 10 = 40 -> 150. Later full file (step 9 + step 10) returns -> stays 150 (not 250!), then step 11 (+25) -> 175.
        let seedHomeB = root.appendingPathComponent("home-s18-1b-seed", isDirectory: true)
        let seedBaseB = seedHomeB.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let seedOpB = seedHomeB.appendingPathComponent(".gemini/antigravity/brain/conv-op/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: seedBaseB.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: seedOpB.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":1,"created_at":"\(tBase)","input_tokens":8,"output_tokens":2,"cache_read_tokens":0}
        """.utf8).write(to: seedBaseB)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":9,"created_at":"\(tRow1)","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: seedOpB)
        _ = try await AntigravityCostProvider(homeDirectory: seedHomeB.path, timeZone: utc).fetchUsage()

        let rawSeedB = try Data(contentsOf: seedHomeB.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json"))
        guard var dictB = try JSONSerialization.jsonObject(with: rawSeedB) as? [String: Any] else {
            throw Failure("Failed decoding §18 #1B seed archive")
        }
        for k in [
            "acceptedTranscriptStepIndices", "transcriptSteps", "checkpointSteps", "transcriptBaseDays",
            "legacyUnabsorbedTranscriptFiles", "legacyOpaqueTranscriptConvKeys",
            "checkpointBaseDays", "legacySuppressedCheckpointSteps", "legacyCheckpointWatermarkAt"
        ] {
            dictB.removeValue(forKey: k)
        }
        dictB["updatedAt"] = tWatermark
        dictB["fullHistoryImportedAt"] = tWatermark

        let upgHomeB = root.appendingPathComponent("home-s18-1b-upg", isDirectory: true)
        let upgBaseB = upgHomeB.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let upgOpB = upgHomeB.appendingPathComponent(".gemini/antigravity/brain/conv-op/.system_generated/logs/transcript.jsonl")
        let upgV4B = upgHomeB.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
        try FileManager.default.createDirectory(at: upgBaseB.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: upgOpB.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: upgV4B.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: seedBaseB, to: upgBaseB)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":10,"created_at":"\(tPost)","input_tokens":35,"output_tokens":5,"cache_read_tokens":0}
        """.utf8).write(to: upgOpB)
        let upgJSONB = String(data: try JSONSerialization.data(withJSONObject: dictB, options: [.sortedKeys]), encoding: .utf8)!
            .replacingOccurrences(of: "home-s18-1b-seed", with: "home-s18-1b-upg")
        try Data(upgJSONB.utf8).write(to: upgV4B)

        let provB = AntigravityCostProvider(homeDirectory: upgHomeB.path, timeZone: utc)
        let b1 = try await provB.fetchUsage()
        try check((b1.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 150, "§18 #1B post-watermark step 10 (+40) accrues atop opaque 110 (= 150)")

        // Restore original step 9 alongside step 10 -> must absorb cleanly at 150
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":9,"created_at":"\(tRow1)","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
        {"type":"PLANNER_RESPONSE","step_index":10,"created_at":"\(tPost)","input_tokens":35,"output_tokens":5,"cache_read_tokens":0}
        """.utf8).write(to: upgOpB)
        let b2 = try await provB.fetchUsage()
        let b3 = try await provB.fetchUsage()
        try check((b2.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 150, "§18 #1B late restored pre-watermark step 9 stays 150 (not 250)")
        try check((b3.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 150, "§18 #1B refresh stays 150")

        let tPost2 = iso.string(from: anchor.addingTimeInterval(45))
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":9,"created_at":"\(tRow1)","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
        {"type":"PLANNER_RESPONSE","step_index":10,"created_at":"\(tPost)","input_tokens":35,"output_tokens":5,"cache_read_tokens":0}
        {"type":"PLANNER_RESPONSE","step_index":11,"created_at":"\(tPost2)","input_tokens":20,"output_tokens":5,"cache_read_tokens":0}
        """.utf8).write(to: upgOpB)
        let b4 = try await provB.fetchUsage()
        try check((b4.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 175, "§18 #1B new post-watermark step 11 (+25) accrues cleanly (= 175)")
    }

    // MARK: - 2c2a15. Round-5 Partial Unbooked Checkpoint Step Does Not Subtract Legacy Base (§18 #2)

    private static func testRound5PartialUnbookedCheckpointStepDoesNotSubtractLegacyBase(root: URL) async throws {
        let now = Date()
        let utc = TimeZone(secondsFromGMT: 0)!
        let ts = Int(now.addingTimeInterval(-30).timeIntervalSince1970)
        let tStr = ISO8601DateFormatter().string(from: now.addingTimeInterval(-30))
        let cp40 = encodeCheckpointStepMeta(createdSeconds: ts, modelEnum: 1535, inTok: 30, outTok: 10, cacheTok: 0, useFallback28: false)
        let cp30 = encodeCheckpointStepMeta(createdSeconds: ts, modelEnum: 1535, inTok: 25, outTok: 5, cacheTok: 0, useFallback28: false)
        let cp100 = encodeCheckpointStepMeta(createdSeconds: ts, modelEnum: 1535, inTok: 90, outTok: 10, cacheTok: 0, useFallback28: false)

        // Seed Round-5-shaped archive:
        // - base 10
        // - conv-r5m: fileDays has ONLY legacy 40 (step 10), while checkpointSteps ALSO contains unbooked partial step 11 = 30
        // - conv-r5m-exact: fileDays AND checkpointSteps both contain exact step 1 = 100
        let seedHome = root.appendingPathComponent("home-s18-2-seed", isDirectory: true)
        let seedConvDir = seedHome.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        let seedBase = seedHome.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: seedConvDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: seedBase.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":1,"created_at":"\(tStr)","input_tokens":8,"output_tokens":2,"cache_read_tokens":0}
        """.utf8).write(to: seedBase)
        try createConversationDB(at: seedConvDir.appendingPathComponent("conv-r5m.db"), genRows: [], stepRows: [(10, 23, 3, cp40)], walMode: false)
        try createConversationDB(at: seedConvDir.appendingPathComponent("conv-r5m-exact.db"), genRows: [], stepRows: [(1, 23, 3, cp100)], walMode: false)
        _ = try await AntigravityCostProvider(homeDirectory: seedHome.path, timeZone: utc).fetchUsage()

        // Also generate a 30-token step-11 checkpoint bucket in a helper home to inject into checkpointSteps["desktop:conv-r5m"]["11"]
        let step11Home = root.appendingPathComponent("home-s18-2-step11", isDirectory: true)
        let step11ConvDir = step11Home.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        try FileManager.default.createDirectory(at: step11ConvDir, withIntermediateDirectories: true)
        try createConversationDB(at: step11ConvDir.appendingPathComponent("conv-r5m.db"), genRows: [], stepRows: [(11, 23, 3, cp30)], walMode: false)
        _ = try await AntigravityCostProvider(homeDirectory: step11Home.path, timeZone: utc).fetchUsage()

        let step11Raw = try Data(contentsOf: step11Home.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json"))
        let step11Dict = try JSONSerialization.jsonObject(with: step11Raw) as? [String: Any]
        let step11CP = ((step11Dict?["checkpointSteps"] as? [String: Any])?["desktop:conv-r5m"] as? [String: Any])?["11"]

        let rawSeed = try Data(contentsOf: seedHome.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json"))
        guard var dict = try JSONSerialization.jsonObject(with: rawSeed) as? [String: Any],
              let step11CP else {
            throw Failure("Failed decoding §18 #2 seed archives")
        }
        var cpSteps = (dict["checkpointSteps"] as? [String: Any]) ?? [:]
        cpSteps["desktop:conv-r5m"] = ["11": step11CP]
        dict["checkpointSteps"] = cpSteps
        for k in [
            "checkpointBaseDays", "legacyCheckpointWatermarkAt",
            "legacySuppressedCheckpointSteps", "acceptedTranscriptStepIndices"
        ] {
            dict.removeValue(forKey: k)
        }
        dict["updatedAt"] = SharedFormatters.iso8601String(from: now.addingTimeInterval(-10))
        dict["fullHistoryImportedAt"] = SharedFormatters.iso8601String(from: now.addingTimeInterval(-10))

        let upgHome = root.appendingPathComponent("home-s18-2-upg", isDirectory: true)
        let upgBase = upgHome.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let upgV4 = upgHome.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
        try FileManager.default.createDirectory(at: upgBase.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: upgV4.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: seedBase, to: upgBase)
        let upgJSON = String(data: try JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]), encoding: .utf8)!
            .replacingOccurrences(of: "home-s18-2-seed", with: "home-s18-2-upg")
        try Data(upgJSON.utf8).write(to: upgV4)

        let provider = AntigravityCostProvider(homeDirectory: upgHome.path, timeZone: utc)
        let u1 = try await provider.fetchUsage()
        try check((u1.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 150, "§18 #2 Round-5 archive with unbooked step 11 starts at 150 (10 + 40 + 100)")

        // Now transcript step 11 = 30 arrives for conv-r5m while DB stays absent -> MUST add +30 (= 180, NOT stay 150!)
        let logR5m = upgHome.appendingPathComponent(".gemini/antigravity/brain/conv-r5m/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: logR5m.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":11,"created_at":"\(tStr)","input_tokens":25,"output_tokens":5,"cache_read_tokens":0}
        """.utf8).write(to: logR5m)
        let u2 = try await provider.fetchUsage()
        let u3 = try await provider.fetchUsage()
        try check((u2.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 180, "§18 #2 transcript step 11 (+30) accrues without subtracting from legacy 40 (= 180)")
        try check((u3.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 180, "§18 #2 refresh stays 180")

        // Proven tracked step 1 = 100 arriving for conv-r5m-exact MUST still reconcile cleanly without double-counting -> 180
        let logExact = upgHome.appendingPathComponent(".gemini/antigravity/brain/conv-r5m-exact/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: logExact.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":1,"created_at":"\(tStr)","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: logExact)
        let u4 = try await provider.fetchUsage()
        try check((u4.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 180, "§18 #2 proven tracked step 1 (100) still reconciles cleanly (= 180)")
    }

    // MARK: - 2c2a16. TimeZone Shift Backfill Does Not Clobber Adjacent Day Step (§18 #3)

    private static func testTimezoneShiftBackfillDoesNotClobberAdjacentDayStep(root: URL) async throws {
        let utc = TimeZone(secondsFromGMT: 0)!
        let plus7 = TimeZone(secondsFromGMT: 7 * 3600)!
        let tBase = "2026-11-14T12:00:00Z"
        let tStep9 = "2026-11-14T23:30:00Z"   // 14/11 in UTC, 15/11 in UTC+07
        let tStep10 = "2026-11-15T11:00:00Z"  // 15/11 in UTC and UTC+07
        let tWatermark = "2026-11-15T12:00:00Z"
        let tPost = "2026-11-15T12:01:00Z"

        // Case A: Multi-day Round-4 archive in UTC (base 10 + step 9=100 on 14/11 + step 10=60 on 15/11 = 170).
        // Upgrade in UTC+07 with log shortened to ONLY step 9 -> must NOT clobber step 10 (60) on 15/11 (= 170, not 210!).
        let seedHome = root.appendingPathComponent("home-s18-3-seed", isDirectory: true)
        let seedBase = seedHome.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let seedTz = seedHome.appendingPathComponent(".gemini/antigravity/brain/conv-tz2/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: seedBase.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: seedTz.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":1,"created_at":"\(tBase)","input_tokens":8,"output_tokens":2,"cache_read_tokens":0}
        """.utf8).write(to: seedBase)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":9,"created_at":"\(tStep9)","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
        {"type":"PLANNER_RESPONSE","step_index":10,"created_at":"\(tStep10)","input_tokens":50,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: seedTz)
        _ = try await AntigravityCostProvider(homeDirectory: seedHome.path, timeZone: utc).fetchUsage()

        let rawSeed = try Data(contentsOf: seedHome.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json"))
        guard var dict = try JSONSerialization.jsonObject(with: rawSeed) as? [String: Any] else {
            throw Failure("Failed decoding §18 #3 seed archive")
        }
        for k in [
            "transcriptSteps", "checkpointSteps", "transcriptBaseDays",
            "legacyUnabsorbedTranscriptFiles", "legacyOpaqueTranscriptConvKeys",
            "checkpointBaseDays", "legacySuppressedCheckpointSteps", "legacyCheckpointWatermarkAt"
        ] {
            dict.removeValue(forKey: k)
        }
        dict["updatedAt"] = tWatermark
        dict["fullHistoryImportedAt"] = tWatermark
        dict["acceptedTranscriptStepIndices"] = ["desktop:conv-base": [1], "desktop:conv-tz2": [9, 10]]

        let upgHome = root.appendingPathComponent("home-s18-3-upg", isDirectory: true)
        let upgConvDir = upgHome.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        let upgBase = upgHome.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let upgTz = upgHome.appendingPathComponent(".gemini/antigravity/brain/conv-tz2/.system_generated/logs/transcript.jsonl")
        let upgV4 = upgHome.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
        try FileManager.default.createDirectory(at: upgConvDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: upgBase.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: upgTz.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: upgV4.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: seedBase, to: upgBase)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":9,"created_at":"\(tStep9)","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: upgTz)
        let upgJSON = String(data: try JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]), encoding: .utf8)!
            .replacingOccurrences(of: "home-s18-3-seed", with: "home-s18-3-upg")
        try Data(upgJSON.utf8).write(to: upgV4)

        let provPlus7 = AntigravityCostProvider(homeDirectory: upgHome.path, timeZone: plus7)
        let u1 = try await provPlus7.fetchUsage()
        let u2 = try await provPlus7.fetchUsage()
        let u3 = try await provPlus7.fetchUsage()
        try check((u1.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 170, "§18 #3 multi-day Round-4 TZ shift preserves 170 without clobbering adjacent day step 10")
        try check((u2.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 170, "§18 #3 refresh 2 stays idempotent at 170")
        try check((u3.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 170, "§18 #3 refresh 3 stays idempotent at 170")

        // Post-watermark step 11 (+40) accrues normally and legacy DB checkpoints 9 & 10 stay suppressed
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":9,"created_at":"\(tStep9)","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
        {"type":"PLANNER_RESPONSE","step_index":11,"created_at":"\(tPost)","input_tokens":35,"output_tokens":5,"cache_read_tokens":0}
        """.utf8).write(to: upgTz)
        let cp100 = encodeCheckpointStepMeta(createdSeconds: 1_763_163_000, modelEnum: 1535, inTok: 90, outTok: 10, cacheTok: 0, useFallback28: false)
        try createConversationDB(at: upgConvDir.appendingPathComponent("conv-tz2.db"), genRows: [], stepRows: [(9, 23, 3, cp100)], walMode: false)
        let u4 = try await provPlus7.fetchUsage()
        try check((u4.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 210, "§18 #3 post-watermark step 11 (+40) accrues and DB step 9 stays suppressed (= 210)")

        // Case B: Unambiguous single-day Round-4 TZ shift (base 10 + step 9=100 on 14/11 only) still shifts cleanly -> 110 -> 110
        let singleSeed = root.appendingPathComponent("home-s18-3b-seed", isDirectory: true)
        let sBase = singleSeed.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let sTz = singleSeed.appendingPathComponent(".gemini/antigravity/brain/conv-tz1/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: sBase.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sTz.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":1,"created_at":"\(tBase)","input_tokens":8,"output_tokens":2,"cache_read_tokens":0}
        """.utf8).write(to: sBase)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":9,"created_at":"\(tStep9)","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: sTz)
        _ = try await AntigravityCostProvider(homeDirectory: singleSeed.path, timeZone: utc).fetchUsage()

        let rawSingle = try Data(contentsOf: singleSeed.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json"))
        guard var dictS = try JSONSerialization.jsonObject(with: rawSingle) as? [String: Any] else {
            throw Failure("Failed decoding §18 #3B seed archive")
        }
        for k in [
            "transcriptSteps", "checkpointSteps", "transcriptBaseDays",
            "legacyUnabsorbedTranscriptFiles", "legacyOpaqueTranscriptConvKeys",
            "checkpointBaseDays", "legacySuppressedCheckpointSteps", "legacyCheckpointWatermarkAt"
        ] {
            dictS.removeValue(forKey: k)
        }
        dictS["updatedAt"] = tWatermark
        dictS["fullHistoryImportedAt"] = tWatermark
        dictS["acceptedTranscriptStepIndices"] = ["desktop:conv-base": [1], "desktop:conv-tz1": [9]]

        let singleUpg = root.appendingPathComponent("home-s18-3b-upg", isDirectory: true)
        let uBaseS = singleUpg.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let uTzS = singleUpg.appendingPathComponent(".gemini/antigravity/brain/conv-tz1/.system_generated/logs/transcript.jsonl")
        let uV4S = singleUpg.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
        try FileManager.default.createDirectory(at: uBaseS.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: uTzS.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: uV4S.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: sBase, to: uBaseS)
        try FileManager.default.copyItem(at: sTz, to: uTzS)
        let sJSON = String(data: try JSONSerialization.data(withJSONObject: dictS, options: [.sortedKeys]), encoding: .utf8)!
            .replacingOccurrences(of: "home-s18-3b-seed", with: "home-s18-3b-upg")
        try Data(sJSON.utf8).write(to: uV4S)
        let sPlus7 = try await AntigravityCostProvider(homeDirectory: singleUpg.path, timeZone: plus7).fetchUsage()
        try check((sPlus7.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 110, "§18 #3B unambiguous single-day Round-4 TZ shift stays 110")
    }

    // MARK: - 2c2a17. Repaired Counter on Same Step and Timestamp Updates In Place (§18 #4)

    private static func testRepairedCounterOnSameStepAndTimestampUpdatesInPlace(root: URL) async throws {
        let now = Date()
        let utc = TimeZone(secondsFromGMT: 0)!
        let iso = ISO8601DateFormatter()
        let tBase = iso.string(from: now.addingTimeInterval(-120))
        let tRow = iso.string(from: now.addingTimeInterval(-60))

        let home = root.appendingPathComponent("home-s18-4-repair", isDirectory: true)
        let baseLog = home.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let logDir = home.appendingPathComponent(".gemini/antigravity/brain/conv-rep-fix/.system_generated/logs", isDirectory: true)
        try FileManager.default.createDirectory(at: baseLog.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":1,"created_at":"\(tBase)","input_tokens":8,"output_tokens":2,"cache_read_tokens":0}
        """.utf8).write(to: baseLog)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tRow)","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: logDir.appendingPathComponent("transcript_full.jsonl"))

        let provider = AntigravityCostProvider(homeDirectory: home.path, timeZone: utc)
        let u1 = try await provider.fetchUsage()
        try check((u1.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 110, "§18 #4 initial step 9 (100) + base 10 = 110")

        // Replace fallback with primary transcript repairing SAME step 9 & SAME timestamp from 100 -> 120
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tRow)","input_tokens":105,"output_tokens":15,"cache_read_tokens":0}
        """.utf8).write(to: logDir.appendingPathComponent("transcript.jsonl"))
        let u2 = try await provider.fetchUsage()
        let u3 = try await provider.fetchUsage()
        try check((u2.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 130, "§18 #4 repaired counter on same step & timestamp updates in place (= 130, not 230)")
        try check((u3.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 130, "§18 #4 refresh stays 130")

        // Single-file control containing only repaired row -> exact parity (= 130)
        let ctrlHome = root.appendingPathComponent("home-s18-4-ctrl", isDirectory: true)
        let ctrlBase = ctrlHome.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let ctrlLog = ctrlHome.appendingPathComponent(".gemini/antigravity/brain/conv-rep-fix/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: ctrlBase.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: ctrlLog.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: baseLog, to: ctrlBase)
        try FileManager.default.copyItem(at: logDir.appendingPathComponent("transcript.jsonl"), to: ctrlLog)
        let c1 = try await AntigravityCostProvider(homeDirectory: ctrlHome.path, timeZone: utc).fetchUsage()
        try check((c1.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 130, "§18 #4 single-file control matches repaired total (= 130)")
    }

    // MARK: - 2c2a18. Round-7 Counter-Suffixed Keys Normalize Cleanly Without Double-Count (§20 #1)

    private static func testRound7CounterSuffixedKeysNormalizeCleanlyWithoutDoubleCount(root: URL) async throws {
        let now = Date()
        let utc = TimeZone(secondsFromGMT: 0)!
        let iso = ISO8601DateFormatter()
        let tBase = iso.string(from: now.addingTimeInterval(-120))
        let tMs = Int64((SharedFormatters.parseISO8601(tBase)!.timeIntervalSince1970 * 1000.0).rounded())

        let seedHome = root.appendingPathComponent("home-s20-1-seed", isDirectory: true)
        let seedBase = seedHome.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let seedR7 = seedHome.appendingPathComponent(".gemini/antigravity/brain/conv-r7/.system_generated/logs/transcript.jsonl")
        let seedPurged = seedHome.appendingPathComponent(".gemini/antigravity/brain/conv-r7-purged/.system_generated/logs/transcript.jsonl")
        let seedPlain = seedHome.appendingPathComponent(".gemini/antigravity/brain/conv-r7-plain/.system_generated/logs/transcript.jsonl")
        for p in [seedBase, seedR7, seedPurged, seedPlain] {
            try FileManager.default.createDirectory(at: p.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":1,"created_at":"\(tBase)","input_tokens":8,"output_tokens":2,"cache_read_tokens":0}
        """.utf8).write(to: seedBase)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":9,"created_at":"\(tBase)","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: seedR7)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":5,"created_at":"\(tBase)","input_tokens":40,"output_tokens":5,"cache_read_tokens":0}
        """.utf8).write(to: seedPurged)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":7,"created_at":"\(tBase)","input_tokens":20,"output_tokens":5,"cache_read_tokens":0}
        """.utf8).write(to: seedPlain)
        _ = try await AntigravityCostProvider(homeDirectory: seedHome.path, timeZone: utc).fetchUsage()

        // Also generate a 95-token bucket to inject as a colliding Round-7 suffixed key ("9@<tsMs>|85|10|0")
        let colHome = root.appendingPathComponent("home-s20-1-col", isDirectory: true)
        let colLog = colHome.appendingPathComponent(".gemini/antigravity/brain/conv-r7/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: colLog.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":9,"created_at":"\(tBase)","input_tokens":85,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: colLog)
        _ = try await AntigravityCostProvider(homeDirectory: colHome.path, timeZone: utc).fetchUsage()
        let colRaw = try Data(contentsOf: colHome.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json"))
        let colDict = try JSONSerialization.jsonObject(with: colRaw) as? [String: Any]
        let colBucket = ((colDict?["transcriptSteps"] as? [String: Any])?["desktop:conv-r7"] as? [String: Any])?["9@\(tMs)"]

        let rawSeed = try Data(contentsOf: seedHome.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json"))
        guard var dict = try JSONSerialization.jsonObject(with: rawSeed) as? [String: Any],
              var tSteps = dict["transcriptSteps"] as? [String: [String: Any]],
              let colBucket else {
            throw Failure("Failed decoding §20 #1 seed archives")
        }

        // Convert keys to Round-7 format: step@tsMs|in|out|cache (plus plain Round-5 key "7" on conv-r7-plain)
        if let baseMap = tSteps["desktop:conv-base"], let b1 = baseMap["1@\(tMs)"] {
            tSteps["desktop:conv-base"] = ["1@\(tMs)|8|2|0": b1]
        }
        if let r7Map = tSteps["desktop:conv-r7"], let b9 = r7Map["9@\(tMs)"] {
            tSteps["desktop:conv-r7"] = [
                "9@\(tMs)|90|10|0": b9,
                "9@\(tMs)|85|10|0": colBucket
            ]
        }
        if let pMap = tSteps["desktop:conv-r7-purged"], let b5 = pMap["5@\(tMs)"] {
            tSteps["desktop:conv-r7-purged"] = ["5@\(tMs)|40|5|0": b5]
        }
        if let plMap = tSteps["desktop:conv-r7-plain"], let b7 = plMap["7@\(tMs)"] {
            tSteps["desktop:conv-r7-plain"] = ["7": b7]
        }
        dict["transcriptSteps"] = tSteps

        let upgHome = root.appendingPathComponent("home-s20-1-upg", isDirectory: true)
        let upgBase = upgHome.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let upgR7 = upgHome.appendingPathComponent(".gemini/antigravity/brain/conv-r7/.system_generated/logs/transcript.jsonl")
        let upgV4 = upgHome.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
        try FileManager.default.createDirectory(at: upgBase.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: upgR7.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: upgV4.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: seedBase, to: upgBase)
        try FileManager.default.copyItem(at: seedR7, to: upgR7)
        let upgJSON = String(data: try JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]), encoding: .utf8)!
            .replacingOccurrences(of: "home-s20-1-seed", with: "home-s20-1-upg")
        try Data(upgJSON.utf8).write(to: upgV4)

        let provider = AntigravityCostProvider(homeDirectory: upgHome.path, timeZone: utc)
        let u1 = try await provider.fetchUsage()
        let u2 = try await provider.fetchUsage()
        let t1 = u1.extra["overall.nonProxy.totalTokens"]?.value as? Int
        let t2 = u2.extra["overall.nonProxy.totalTokens"]?.value as? Int
        try check(t1 == 180, "§20 #1 Round-7 keys normalize without double-counting (= 180, got \(String(describing: t1)))")
        try check(t2 == 180, "§20 #1 refresh stays 180 (got \(String(describing: t2)))")

        // Verify persisted JSON on disk contains ONLY normalized canonical keys (no "|", plain "7" preserved)
        let savedObj = try JSONSerialization.jsonObject(with: try Data(contentsOf: upgV4)) as? [String: Any]
        let savedTSteps = savedObj?["transcriptSteps"] as? [String: [String: Any]]
        let allSavedKeys = savedTSteps?.values.flatMap(\.keys) ?? []
        try check(!allSavedKeys.contains { $0.contains("|") }, "§20 #1 persisted transcriptSteps contains zero '|' suffixed Round-7 keys")
        try check(savedTSteps?["desktop:conv-r7"]?.keys.sorted() == ["9@\(tMs)"], "§20 #1 conv-r7 holds single canonical key 9@tsMs")
        try check(savedTSteps?["desktop:conv-r7-purged"]?.keys.sorted() == ["5@\(tMs)"], "§20 #1 purged Round-7 entry preserved with normalized key")
        try check(savedTSteps?["desktop:conv-r7-plain"]?.keys.sorted() == ["7"], "§20 #1 plain Round-5 key '7' preserved verbatim")

        // Cold restart verification
        let coldHome = root.appendingPathComponent("home-s20-1-cold", isDirectory: true)
        let coldBase = coldHome.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let coldR7 = coldHome.appendingPathComponent(".gemini/antigravity/brain/conv-r7/.system_generated/logs/transcript.jsonl")
        let coldV4 = coldHome.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
        try FileManager.default.createDirectory(at: coldBase.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: coldR7.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: coldV4.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: upgBase, to: coldBase)
        try FileManager.default.copyItem(at: upgR7, to: coldR7)
        let coldText = try String(contentsOf: upgV4, encoding: .utf8)
            .replacingOccurrences(of: "home-s20-1-upg", with: "home-s20-1-cold")
        try Data(coldText.utf8).write(to: coldV4)
        let uCold = try await AntigravityCostProvider(homeDirectory: coldHome.path, timeZone: utc).fetchUsage()
        try check((uCold.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 180, "§20 #1 cold restart stays 180")
    }

    // MARK: - 2c2a19. Same-Row Counter Repairs Both Upward & Downward While Preserving Missing (§20 #4)

    private static func testSameRowCounterRepairsBothUpwardAndDownwardWhilePreservingMissing(root: URL) async throws {
        let now = Date()
        let utc = TimeZone(secondsFromGMT: 0)!
        let iso = ISO8601DateFormatter()
        let tBase = iso.string(from: now.addingTimeInterval(-150))
        let tRow1 = iso.string(from: now.addingTimeInterval(-90))
        let tRow2 = iso.string(from: now.addingTimeInterval(-30))

        let home = root.appendingPathComponent("home-s20-4-two-way", isDirectory: true)
        let baseLog = home.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let logDir = home.appendingPathComponent(".gemini/antigravity/brain/conv-rep2/.system_generated/logs", isDirectory: true)
        try FileManager.default.createDirectory(at: baseLog.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":1,"created_at":"\(tBase)","input_tokens":8,"output_tokens":2,"cache_read_tokens":0}
        """.utf8).write(to: baseLog)
        let fullFile = logDir.appendingPathComponent("transcript_full.jsonl")
        let primaryFile = logDir.appendingPathComponent("transcript.jsonl")
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tRow1)","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: fullFile)

        let provider = AntigravityCostProvider(homeDirectory: home.path, timeZone: utc)
        let u1 = try await provider.fetchUsage()
        try check((u1.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 110, "§20 #4 initial step 9 (100) + base 10 = 110")

        // Downward counter repair (100 -> 80) on SAME step 9 & SAME timestamp -> 90 -> 90
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tRow1)","input_tokens":70,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: primaryFile)
        let u2 = try await provider.fetchUsage()
        let u3 = try await provider.fetchUsage()
        try check((u2.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 90, "§20 #4 downward counter repair 100 -> 80 updates in place (= 90)")
        try check((u3.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 90, "§20 #4 downward repair refresh stays 90")

        // Single-file control containing only 80 -> parity 90
        let ctrlHome = root.appendingPathComponent("home-s20-4-ctrl", isDirectory: true)
        let ctrlBase = ctrlHome.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let ctrlLog = ctrlHome.appendingPathComponent(".gemini/antigravity/brain/conv-rep2/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: ctrlBase.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: ctrlLog.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: baseLog, to: ctrlBase)
        try FileManager.default.copyItem(at: primaryFile, to: ctrlLog)
        let c1 = try await AntigravityCostProvider(homeDirectory: ctrlHome.path, timeZone: utc).fetchUsage()
        try check((c1.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 90, "§20 #4 single-file control matches downward repair (= 90)")

        // Upward repair (80 -> 120) on SAME step 9 & T1 -> 130, identical re-scan stays 130
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tRow1)","input_tokens":105,"output_tokens":15,"cache_read_tokens":0}
        """.utf8).write(to: primaryFile)
        let u4 = try await provider.fetchUsage()
        let u5 = try await provider.fetchUsage()
        try check((u4.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 130, "§20 #4 upward counter repair 80 -> 120 updates in place (= 130)")
        try check((u5.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 130, "§20 #4 identical re-scan stays 130")

        // Distinct retry with different timestamp T2 != T1 adds +50 -> 180
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tRow1)","input_tokens":105,"output_tokens":15,"cache_read_tokens":0}
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tRow2)","input_tokens":40,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: primaryFile)
        let u6 = try await provider.fetchUsage()
        try check((u6.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 180, "§20 #4 distinct retry timestamp T2 adds +50 (= 180)")

        // Missing/deleted transcript files preserve saved 180
        try FileManager.default.removeItem(at: primaryFile)
        try FileManager.default.removeItem(at: fullFile)
        let u7 = try await provider.fetchUsage()
        try check((u7.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 180, "§20 #4 deleted transcript files preserve saved 180")
    }

    // MARK: - 2c2a20. Failed Archive Save Retries on Warm Refresh After Recovery (§22 #1)

    private static func testFailedArchiveSaveRetriesOnWarmRefreshAfterRecovery(root: URL) async throws {
        let now = Date()
        let utc = TimeZone(secondsFromGMT: 0)!
        let iso = ISO8601DateFormatter()
        let t1 = iso.string(from: now.addingTimeInterval(-120))
        let t2 = iso.string(from: now.addingTimeInterval(-60))

        let home = root.appendingPathComponent("home-s22-1", isDirectory: true)
        let baseLog = home.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let workLog = home.appendingPathComponent(".gemini/antigravity/brain/conv-retry/.system_generated/logs/transcript.jsonl")
        let archiveDir = home.appendingPathComponent(".config/aiusage/usage-archive", isDirectory: true)
        let archiveFile = archiveDir.appendingPathComponent("antigravity-non-proxy-usage-v4.json")
        try FileManager.default.createDirectory(at: baseLog.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: workLog.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":1,"created_at":"\(t1)","input_tokens":8,"output_tokens":2,"cache_read_tokens":0}
        """.utf8).write(to: baseLog)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":2,"created_at":"\(t1)","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: workLog)

        let provider = AntigravityCostProvider(homeDirectory: home.path, timeZone: utc)
        let u1 = try await provider.fetchUsage()
        try check((u1.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 110, "§22 #1 initial persisted archive = 110")
        let bytes110 = try Data(contentsOf: archiveFile)

        // Block archive directory writes once, add +40 turn -> RAM returns 150 while disk remains 110 bytes
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: archiveDir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: archiveDir.path) }
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":2,"created_at":"\(t1)","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
        {"type":"PLANNER_RESPONSE","step_index":3,"created_at":"\(t2)","input_tokens":35,"output_tokens":5,"cache_read_tokens":0}
        """.utf8).write(to: workLog)

        let uBlocked = try await provider.fetchUsage()
        try check((uBlocked.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 150, "§22 #1 blocked write returns updated RAM total 150")
        let bytesDuringBlock = try Data(contentsOf: archiveFile)
        try check(bytesDuringBlock == bytes110, "§22 #1 blocked write leaves prior 110-byte archive untouched on disk")

        // Restore write permissions and refresh with UNCHANGED sources -> must retry save to disk
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: archiveDir.path)
        let uRecovered = try await provider.fetchUsage()
        try check((uRecovered.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 150, "§22 #1 unchanged warm refresh stays 150")
        let bytesAfterRecovery = try Data(contentsOf: archiveFile)
        try check(bytesAfterRecovery != bytes110, "§22 #1 unchanged warm refresh retries save and updates archive bytes on disk")

        // Delete sources and cold-load archive in fresh home -> must preserve 150 (not 110!)
        let coldHome = root.appendingPathComponent("home-s22-1-cold", isDirectory: true)
        let coldV4 = coldHome.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
        try FileManager.default.createDirectory(at: coldV4.deletingLastPathComponent(), withIntermediateDirectories: true)
        let rewritten = String(data: bytesAfterRecovery, encoding: .utf8)!
            .replacingOccurrences(of: "home-s22-1", with: "home-s22-1-cold")
        try Data(rewritten.utf8).write(to: coldV4)
        let uCold = try await AntigravityCostProvider(homeDirectory: coldHome.path, timeZone: utc).fetchUsage()
        try check((uCold.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 150, "§22 #1 cold-load after log deletion preserves retried 150")

        // Round-7 key normalization blocked-write must also retry on warm refresh after recovery
        let normHome = root.appendingPathComponent("home-s22-1-norm", isDirectory: true)
        let normDir = normHome.appendingPathComponent(".config/aiusage/usage-archive", isDirectory: true)
        let normV4 = normDir.appendingPathComponent("antigravity-non-proxy-usage-v4.json")
        try FileManager.default.createDirectory(at: normDir, withIntermediateDirectories: true)
        let normSource = rewritten.replacingOccurrences(of: "home-s22-1-cold", with: "home-s22-1-norm")
        guard var normObj = try JSONSerialization.jsonObject(with: Data(normSource.utf8)) as? [String: Any],
              var normTSteps = normObj["transcriptSteps"] as? [String: [String: Any]],
              let t1Ms = SharedFormatters.parseISO8601(t1).map({ Int64(($0.timeIntervalSince1970 * 1000.0).rounded()) }),
              let baseStepVal = normTSteps["desktop:conv-base"]?["1@\(t1Ms)"] else {
            throw Failure("Failed building §22 #1 normalization retry fixture")
        }
        normTSteps["desktop:conv-base"] = ["1@\(t1Ms)|8|2|0": baseStepVal]
        normObj["transcriptSteps"] = normTSteps
        try Data(try JSONSerialization.data(withJSONObject: normObj, options: [.sortedKeys])).write(to: normV4)

        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: normDir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: normDir.path) }
        let normProvider = AntigravityCostProvider(homeDirectory: normHome.path, timeZone: utc)
        let uNormBlocked = try await normProvider.fetchUsage()
        try check((uNormBlocked.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 150, "§22 #1 blocked normalization load stays 150")
        let diskWhileNormBlocked = try String(contentsOf: normV4, encoding: .utf8)
        try check(diskWhileNormBlocked.contains("|8|2|0"), "§22 #1 blocked normalization leaves legacy '|' key on disk")

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: normDir.path)
        let uNormRecovered = try await normProvider.fetchUsage()
        try check((uNormRecovered.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 150, "§22 #1 recovered normalization refresh stays 150")
        let diskAfterNormRecovery = try String(contentsOf: normV4, encoding: .utf8)
        try check(!diskAfterNormRecovery.contains("|"), "§22 #1 recovered warm refresh flushes normalized keys without '|'")
    }

    // MARK: - 2c2a21. Stale Fallback Does Not Overwrite Primary-Confirmed Repair (§22 #2)

    private static func testStaleFallbackDoesNotOverwritePrimaryConfirmedRepair(root: URL) async throws {
        let now = Date()
        let utc = TimeZone(secondsFromGMT: 0)!
        let iso = ISO8601DateFormatter()
        let tBase = iso.string(from: now.addingTimeInterval(-150))
        let tRow1 = iso.string(from: now.addingTimeInterval(-90))
        let tRow2 = iso.string(from: now.addingTimeInterval(-30))

        let home = root.appendingPathComponent("home-s22-2", isDirectory: true)
        let baseLog = home.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let logDir = home.appendingPathComponent(".gemini/antigravity/brain/conv-fb/.system_generated/logs", isDirectory: true)
        let fullFile = logDir.appendingPathComponent("transcript_full.jsonl")
        let primaryFile = logDir.appendingPathComponent("transcript.jsonl")
        try FileManager.default.createDirectory(at: baseLog.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":1,"created_at":"\(tBase)","input_tokens":8,"output_tokens":2,"cache_read_tokens":0}
        """.utf8).write(to: baseLog)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tRow1)","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: fullFile)

        let provider = AntigravityCostProvider(homeDirectory: home.path, timeZone: utc)
        let u1 = try await provider.fetchUsage()
        try check((u1.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 110, "§22 #2 initial fallback step 9 (100) + base 10 = 110")

        // Primary repairs step 9@T1 from 100 -> 80 -> 90
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tRow1)","input_tokens":70,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: primaryFile)
        let u2 = try await provider.fetchUsage()
        try check((u2.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 90, "§22 #2 primary repair 100 -> 80 updates to 90")

        // Delete primary leaving stale transcript_full.jsonl (= 100) -> MUST stay 90 on warm refresh!
        try FileManager.default.removeItem(at: primaryFile)
        let u3 = try await provider.fetchUsage()
        let u4 = try await provider.fetchUsage()
        try check((u3.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 90, "§22 #2 stale fallback after primary removal stays 90")
        try check((u4.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 90, "§22 #2 repeat fallback refresh stays 90")

        // Cold-load in fresh home with stale fallback still on disk -> MUST stay 90!
        let coldHome = root.appendingPathComponent("home-s22-2-cold", isDirectory: true)
        let coldBase = coldHome.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let coldFull = coldHome.appendingPathComponent(".gemini/antigravity/brain/conv-fb/.system_generated/logs/transcript_full.jsonl")
        let coldV4 = coldHome.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
        try FileManager.default.createDirectory(at: coldBase.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: coldFull.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: coldV4.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: baseLog, to: coldBase)
        try FileManager.default.copyItem(at: fullFile, to: coldFull)
        let coldV4Text = try String(
            contentsOf: home.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json"),
            encoding: .utf8
        ).replacingOccurrences(of: "home-s22-2", with: "home-s22-2-cold")
        try Data(coldV4Text.utf8).write(to: coldV4)
        let uCold = try await AntigravityCostProvider(homeDirectory: coldHome.path, timeZone: utc).fetchUsage()
        try check((uCold.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 90, "§22 #2 cold-load with persisted primaryConfirmed stays 90")

        // Unseen step 10@T2 (+50) added in fallback alongside stale step 9@T1 (100) -> adds +50 (= 140), never reverts step 9
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tRow1)","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
        {"type":"PLANNER_RESPONSE","step_index":10,"status":"DONE","created_at":"\(tRow2)","input_tokens":40,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: fullFile)
        let u5 = try await provider.fetchUsage()
        try check((u5.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 140, "§22 #2 unseen fallback step 10 (+50) accrues while primary-confirmed step 9 stays 80 (= 140)")

        // Primary can still update step 9 later (80 -> 120) -> 180
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tRow1)","input_tokens":105,"output_tokens":15,"cache_read_tokens":0}
        {"type":"PLANNER_RESPONSE","step_index":10,"status":"DONE","created_at":"\(tRow2)","input_tokens":40,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: primaryFile)
        let u6 = try await provider.fetchUsage()
        try check((u6.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 180, "§22 #2 newer primary repair on step 9 (80 -> 120) updates cleanly (= 180)")
    }

    // MARK: - 2c2a22. Explicit Zero Repair Updates Saved Entry While Ignoring Malformed/Error Rows (§22 #3)

    private static func testExplicitZeroRepairUpdatesSavedEntryWhileIgnoringMalformedAndErrorRows(root: URL) async throws {
        let now = Date()
        let utc = TimeZone(secondsFromGMT: 0)!
        let iso = ISO8601DateFormatter()
        let tBase = iso.string(from: now.addingTimeInterval(-150))
        let tRow = iso.string(from: now.addingTimeInterval(-90))

        let home = root.appendingPathComponent("home-s22-3", isDirectory: true)
        let baseLog = home.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let logDir = home.appendingPathComponent(".gemini/antigravity/brain/conv-zero/.system_generated/logs", isDirectory: true)
        let fullFile = logDir.appendingPathComponent("transcript_full.jsonl")
        let primaryFile = logDir.appendingPathComponent("transcript.jsonl")
        try FileManager.default.createDirectory(at: baseLog.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":1,"created_at":"\(tBase)","input_tokens":8,"output_tokens":2,"cache_read_tokens":0}
        """.utf8).write(to: baseLog)
        let row100 = """
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tRow)","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
        """
        try Data(row100.utf8).write(to: primaryFile)
        try Data(row100.utf8).write(to: fullFile)

        let provider = AntigravityCostProvider(homeDirectory: home.path, timeZone: utc)
        let u1 = try await provider.fetchUsage()
        try check((u1.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 110, "§22 #3 baseline 10 + DONE step 9 (100) = 110")

        // Non-authoritative / malformed / missing-counter / ERROR zero-like rows MUST NOT clear saved 100!
        let rejectedPayloads: [(label: String, body: String)] = [
            ("missing cache_read_tokens", "{\"type\":\"PLANNER_RESPONSE\",\"step_index\":9,\"status\":\"DONE\",\"created_at\":\"\(tRow)\",\"input_tokens\":0,\"output_tokens\":0}\n"),
            ("string counter", "{\"type\":\"PLANNER_RESPONSE\",\"step_index\":9,\"status\":\"DONE\",\"created_at\":\"\(tRow)\",\"input_tokens\":\"0\",\"output_tokens\":0,\"cache_read_tokens\":0}\n"),
            ("bool counter", "{\"type\":\"PLANNER_RESPONSE\",\"step_index\":9,\"status\":\"DONE\",\"created_at\":\"\(tRow)\",\"input_tokens\":false,\"output_tokens\":0,\"cache_read_tokens\":0}\n"),
            ("float zero counter", "{\"type\":\"PLANNER_RESPONSE\",\"step_index\":9,\"status\":\"DONE\",\"created_at\":\"\(tRow)\",\"input_tokens\":0.0,\"output_tokens\":0,\"cache_read_tokens\":0}\n"),
            ("ERROR status", "{\"type\":\"PLANNER_RESPONSE\",\"step_index\":9,\"status\":\"ERROR\",\"created_at\":\"\(tRow)\",\"input_tokens\":0,\"output_tokens\":0,\"cache_read_tokens\":0}\n"),
            ("non-empty error field", "{\"type\":\"PLANNER_RESPONSE\",\"step_index\":9,\"status\":\"DONE\",\"error\":\"timeout\",\"created_at\":\"\(tRow)\",\"input_tokens\":0,\"output_tokens\":0,\"cache_read_tokens\":0}\n"),
            ("partial corrupt positive row", "{\"type\":\"PLANNER_RESPONSE\",\"step_index\":9,\"status\":\"DONE\",\"created_at\":\"\(tRow)\",\"input_tokens\":50,\"output_tokens\":\"bad\",\"cache_read_tokens\":0}\n"),
            ("truncated JSON", "{\"type\":\"PLANNER_RESPONSE\",\"step_index\":9,\"input_tokens\":0"),
            ("empty file (disappeared row)", "")
        ]
        for (label, body) in rejectedPayloads {
            try Data(body.utf8).write(to: primaryFile)
            let u = try await provider.fetchUsage()
            try check((u.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 110, "§22 #3 ignores \(label) (= 110)")
        }

        // Valid explicit-zero DONE repair (all 3 integer counters explicitly 0) -> 10 -> 10 (matches single-file control)
        let rowZero = """
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tRow)","input_tokens":0,"output_tokens":0,"cache_read_tokens":0}
        """
        try Data(rowZero.utf8).write(to: primaryFile)
        let uZero1 = try await provider.fetchUsage()
        let uZero2 = try await provider.fetchUsage()
        try check((uZero1.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 10, "§22 #3 valid explicit-zero DONE repair updates saved entry to 0 (total = 10)")
        try check((uZero2.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 10, "§22 #3 refresh after explicit-zero repair stays 10")

        let ctrlHome = root.appendingPathComponent("home-s22-3-ctrl", isDirectory: true)
        let ctrlBase = ctrlHome.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let ctrlZero = ctrlHome.appendingPathComponent(".gemini/antigravity/brain/conv-zero/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: ctrlBase.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: ctrlZero.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: baseLog, to: ctrlBase)
        try Data(rowZero.utf8).write(to: ctrlZero)
        let cZero = try await AntigravityCostProvider(homeDirectory: ctrlHome.path, timeZone: utc).fetchUsage()
        try check((cZero.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 10, "§22 #3 single-file explicit-zero control matches (= 10)")

        // Deleting primary while stale fallback (= 100) still sits on disk MUST NOT resurrect 100!
        try FileManager.default.removeItem(at: primaryFile)
        let uAfterDel = try await provider.fetchUsage()
        try check((uAfterDel.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 10, "§22 #3 stale fallback cannot resurrect explicit-zero entry (= 10)")

        // Primary can still repair back up later (0 -> 60 -> 70)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tRow)","input_tokens":50,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: primaryFile)
        let uBackUp = try await provider.fetchUsage()
        try check((uBackUp.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 70, "§22 #3 subsequent primary update 0 -> 60 updates cleanly (= 70)")
    }

    // MARK: - 2c2a23. Normalized Colliding Round-7 Keys Reconcile Purged Totals Preserving Legacy Base (§22 #4)

    private static func testNormalizedCollidingRound7KeysReconcilePurgedTotalsPreservingLegacyBase(root: URL) async throws {
        let now = Date()
        let utc = TimeZone(secondsFromGMT: 0)!
        let iso = ISO8601DateFormatter()
        let tBase = iso.string(from: now.addingTimeInterval(-150))
        let tRow = iso.string(from: now.addingTimeInterval(-90))
        let dayKey: String = {
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = utc
            let c = cal.dateComponents([.year, .month, .day], from: SharedFormatters.parseISO8601(tRow)!)
            return String(format: "%04d-%02d-%02d", c.year!, c.month!, c.day!)
        }()
        let tMs = Int64((SharedFormatters.parseISO8601(tRow)!.timeIntervalSince1970 * 1000.0).rounded())

        // Seed clean v4 pieces for baseline (10), turn (100), and legacy remainder (30)
        let seedHome = root.appendingPathComponent("home-s22-4-seed", isDirectory: true)
        let seedBase = seedHome.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let seedTurn = seedHome.appendingPathComponent(".gemini/antigravity/brain/conv-r8-only/.system_generated/logs/transcript.jsonl")
        let seedLeg = seedHome.appendingPathComponent(".gemini/antigravity/brain/conv-r8-leg/.system_generated/logs/transcript.jsonl")
        for p in [seedBase, seedTurn, seedLeg] {
            try FileManager.default.createDirectory(at: p.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":1,"created_at":"\(tBase)","input_tokens":8,"output_tokens":2,"cache_read_tokens":0}
        """.utf8).write(to: seedBase)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":9,"created_at":"\(tRow)","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: seedTurn)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":3,"created_at":"\(tBase)","input_tokens":25,"output_tokens":5,"cache_read_tokens":0}
        """.utf8).write(to: seedLeg)
        _ = try await AntigravityCostProvider(homeDirectory: seedHome.path, timeZone: utc).fetchUsage()
        let seedData = try Data(contentsOf: seedHome.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json"))
        guard let seedDict = try JSONSerialization.jsonObject(with: seedData) as? [String: Any],
              let seedSteps = seedDict["transcriptSteps"] as? [String: [String: Any]],
              let seedFileDays = seedDict["fileDays"] as? [String: [String: Any]],
              let baseBucket = (seedFileDays[seedBase.path]?[dayKey]) as? [String: Any],
              let step100Bucket = seedSteps["desktop:conv-r8-only"]?["9@\(tMs)"],
              let day100Bucket = (seedSteps["desktop:conv-r8-only"]?["9@\(tMs)"] as? [String: Any])?[dayKey] as? [String: Any],
              let leg30Bucket = (seedFileDays[seedLeg.path]?[dayKey]) as? [String: Any] else {
            throw Failure("Failed decoding §22 #4 seed fixtures")
        }

        // Helper to merge two raw bucket JSON dicts with same model key
        func sumBuckets(_ lhs: [String: Any], _ rhs: [String: Any]) -> [String: Any] {
            var out = lhs
            out["totalTokens"] = (lhs["totalTokens"] as? Int ?? 0) + (rhs["totalTokens"] as? Int ?? 0)
            out["usageRows"] = (lhs["usageRows"] as? Int ?? 0) + (rhs["usageRows"] as? Int ?? 0)
            var models = lhs["models"] as? [String: [String: Any]] ?? [:]
            let rModels = rhs["models"] as? [String: [String: Any]] ?? [:]
            for (k, rv) in rModels {
                if var lv = models[k] {
                    lv["totalTokens"] = (lv["totalTokens"] as? Int ?? 0) + (rv["totalTokens"] as? Int ?? 0)
                    lv["inputTokens"] = (lv["inputTokens"] as? Int ?? 0) + (rv["inputTokens"] as? Int ?? 0)
                    lv["outputTokens"] = (lv["outputTokens"] as? Int ?? 0) + (rv["outputTokens"] as? Int ?? 0)
                    lv["cacheReadTokens"] = (lv["cacheReadTokens"] as? Int ?? 0) + (rv["cacheReadTokens"] as? Int ?? 0)
                    models[k] = lv
                } else {
                    models[k] = rv
                }
            }
            out["models"] = models
            return out
        }

        // Case A: Exact double-counted Round-8 archive (10 base + 200 dup for conv-r8-only = 210), NO transcripts -> 110
        let dup200 = sumBuckets(day100Bucket, day100Bucket)
        let total210 = sumBuckets(baseBucket, dup200)
        var caseADict: [String: Any] = [
            "version": 4,
            "updatedAt": tRow,
            "fullHistoryImportedAt": tRow,
            "days": [dayKey: total210],
            "fileDays": [
                seedBase.path: [dayKey: baseBucket],
                seedTurn.path: [dayKey: dup200]
            ],
            "transcriptSteps": [
                "desktop:conv-base": ["1@\(Int64((SharedFormatters.parseISO8601(tBase)!.timeIntervalSince1970 * 1000.0).rounded()))": seedSteps["desktop:conv-base"]!["1@\(Int64((SharedFormatters.parseISO8601(tBase)!.timeIntervalSince1970 * 1000.0).rounded()))"]!],
                "desktop:conv-r8-only": [
                    "9@\(tMs)|90|10|0": step100Bucket,
                    "9@\(tMs)": step100Bucket
                ]
            ],
            "checkpointSteps": [String: Any](),
            "transcriptBaseDays": [String: Any](),
            "checkpointBaseDays": [String: Any]()
        ]
        let homeA = root.appendingPathComponent("home-s22-4-a", isDirectory: true)
        let v4A = homeA.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
        try FileManager.default.createDirectory(at: v4A.deletingLastPathComponent(), withIntermediateDirectories: true)
        let jsonA = String(data: try JSONSerialization.data(withJSONObject: caseADict, options: [.sortedKeys]), encoding: .utf8)!
            .replacingOccurrences(of: "home-s22-4-seed", with: "home-s22-4-a")
        try Data(jsonA.utf8).write(to: v4A)

        // Cold-load with zero transcript logs on disk -> reconciles 210 -> 110!
        let uA1 = try await AntigravityCostProvider(homeDirectory: homeA.path, timeZone: utc).fetchUsage()
        let uA2 = try await AntigravityCostProvider(homeDirectory: homeA.path, timeZone: utc).fetchUsage()
        try check((uA1.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 110, "§22 #4 Case A double-counted purged archive reconciles 210 -> 110")
        try check((uA2.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 110, "§22 #4 Case A warm refresh stays 110")

        // Second cold-load in new home (no rewriting needed — verify persisted disk JSON is already clean 110)
        let savedA = try JSONSerialization.jsonObject(with: try Data(contentsOf: v4A)) as? [String: Any]
        let savedDaysA = savedA?["days"] as? [String: [String: Any]]
        let savedTStepsA = savedA?["transcriptSteps"] as? [String: [String: Any]]
        try check((savedDaysA?[dayKey]?["totalTokens"] as? Int) == 110, "§22 #4 Case A persisted days rewritten to 110")
        try check(savedTStepsA?["desktop:conv-r8-only"]?.keys.sorted() == ["9@\(tMs)"], "§22 #4 Case A persisted transcriptSteps normalized to canonical key")

        let homeA2 = root.appendingPathComponent("home-s22-4-a2", isDirectory: true)
        let v4A2 = homeA2.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
        try FileManager.default.createDirectory(at: v4A2.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: v4A, to: v4A2)
        let uACold2 = try await AntigravityCostProvider(homeDirectory: homeA2.path, timeZone: utc).fetchUsage()
        try check((uACold2.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 110, "§22 #4 Case A second cold-load stays 110")

        // Case B: Purged double-counted conv ALSO carries transcriptBaseDays (= 30) AND non-rewritten fileDays home paths -> 240 -> 140
        let dup230 = sumBuckets(leg30Bucket, dup200)
        let total240 = sumBuckets(baseBucket, dup230)
        caseADict["days"] = [dayKey: total240]
        caseADict["fileDays"] = [
            seedBase.path: [dayKey: baseBucket],
            seedTurn.path: [dayKey: dup230]
        ]
        caseADict["transcriptBaseDays"] = [
            seedTurn.path: [dayKey: leg30Bucket]
        ]
        let homeB = root.appendingPathComponent("home-s22-4-b", isDirectory: true)
        let v4B = homeB.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
        try FileManager.default.createDirectory(at: v4B.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(try JSONSerialization.data(withJSONObject: caseADict, options: [.sortedKeys])).write(to: v4B)
        let uB1 = try await AntigravityCostProvider(homeDirectory: homeB.path, timeZone: utc).fetchUsage()
        try check((uB1.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 140, "§22 #4 Case B purged archive preserves 30 legacy base while removing 100 dup (240 -> 140)")
    }

    // MARK: - 2c2a24. Initial Primary Explicit-Zero Blocks Stale Fallback & Allows Primary Growth (§24 #1)

    private static func testInitialPrimaryExplicitZeroBlocksStaleFallbackAndAllowsPrimaryGrowth(root: URL) async throws {
        let now = Date()
        let utc = TimeZone(secondsFromGMT: 0)!
        let iso = ISO8601DateFormatter()
        let tBase = iso.string(from: now.addingTimeInterval(-150))
        let tRow1 = iso.string(from: now.addingTimeInterval(-90))
        let tRow2 = iso.string(from: now.addingTimeInterval(-30))

        let home = root.appendingPathComponent("home-s24-1", isDirectory: true)
        let baseLog = home.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let logDir = home.appendingPathComponent(".gemini/antigravity/brain/conv-z0/.system_generated/logs", isDirectory: true)
        let primaryFile = logDir.appendingPathComponent("transcript.jsonl")
        let fullFile = logDir.appendingPathComponent("transcript_full.jsonl")
        let cpConvDir = home.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        let cpZeroLog = home.appendingPathComponent(".gemini/antigravity/brain/conv-z-cp/.system_generated/logs/transcript.jsonl")
        let v4URL = home.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
        try FileManager.default.createDirectory(at: baseLog.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cpConvDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cpZeroLog.deletingLastPathComponent(), withIntermediateDirectories: true)

        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":1,"created_at":"\(tBase)","input_tokens":8,"output_tokens":2,"cache_read_tokens":0}
        """.utf8).write(to: baseLog)
        let rowZero = """
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tRow1)","input_tokens":0,"output_tokens":0,"cache_read_tokens":0}
        """
        let rowFallback100 = """
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tRow1)","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
        """
        try Data(rowZero.utf8).write(to: primaryFile)
        try Data(rowFallback100.utf8).write(to: fullFile)

        // First read sees primary explicit-zero + baseline 10 -> 10
        let provider = AntigravityCostProvider(homeDirectory: home.path, timeZone: utc)
        let u1 = try await provider.fetchUsage()
        try check((u1.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 10, "§24 #1 initial primary DONE zero with stale fallback present stays 10")
        let snapshotBeforeDelete = try String(contentsOf: v4URL, encoding: .utf8)

        // Delete primary leaving stale fallback 100 -> warm refresh stays 10 -> 10
        try FileManager.default.removeItem(at: primaryFile)
        let u2 = try await provider.fetchUsage()
        let u3 = try await provider.fetchUsage()
        try check((u2.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 10, "§24 #1 removing primary while stale fallback (= 100) stays keeps 10")
        try check((u3.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 10, "§24 #1 repeat fallback refresh stays 10")

        // Cold-load from archive captured BEFORE deleting primary (still has stale fallback on disk) -> stays 10
        let coldHome = root.appendingPathComponent("home-s24-1-cold", isDirectory: true)
        let coldBase = coldHome.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let coldFull = coldHome.appendingPathComponent(".gemini/antigravity/brain/conv-z0/.system_generated/logs/transcript_full.jsonl")
        let coldV4 = coldHome.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
        try FileManager.default.createDirectory(at: coldBase.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: coldFull.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: coldV4.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: baseLog, to: coldBase)
        try FileManager.default.copyItem(at: fullFile, to: coldFull)
        try Data(snapshotBeforeDelete.replacingOccurrences(of: "home-s24-1", with: "home-s24-1-cold").utf8).write(to: coldV4)
        let coldProv = AntigravityCostProvider(homeDirectory: coldHome.path, timeZone: utc)
        let uCold = try await coldProv.fetchUsage()
        try check((uCold.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 10, "§24 #1 cold-load from archive captured before primary removal stays 10")

        // Primary later updates step 9@T1 -> 60 on coldHome -> 70
        let coldPrimary = coldFull.deletingLastPathComponent().appendingPathComponent("transcript.jsonl")
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tRow1)","input_tokens":50,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: coldPrimary)
        let uColdGrow = try await coldProv.fetchUsage()
        try check((uColdGrow.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 70, "§24 #1 primary returning with 60 updates to 70")

        // Fallback still accepts genuinely unseen step 10 (+50 -> 60) while keeping step 9 blocked
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tRow1)","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
        {"type":"PLANNER_RESPONSE","step_index":10,"status":"DONE","created_at":"\(tRow2)","input_tokens":40,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: fullFile)
        let uUnseen = try await provider.fetchUsage()
        try check((uUnseen.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 60, "§24 #1 fallback unseen step 10 (+50) accrues while confirmed zero step 9 stays blocked (= 60)")

        // Unseen primary explicit-zero on conv-z-cp MUST NOT retract SQLite checkpoint for step 9 (= 40)
        try Data(rowZero.utf8).write(to: cpZeroLog)
        let ts = Int(now.addingTimeInterval(-90).timeIntervalSince1970)
        let cp40 = encodeCheckpointStepMeta(createdSeconds: ts, modelEnum: 1535, inTok: 35, outTok: 5, cacheTok: 0, useFallback28: false)
        try createConversationDB(at: cpConvDir.appendingPathComponent("conv-z-cp.db"), genRows: [], stepRows: [(9, 23, 3, cp40)], walMode: false)
        let uCP = try await provider.fetchUsage()
        try check((uCP.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 100, "§24 #1 unseen primary explicit-zero does not falsely retract SQLite checkpoint 40 (= 100)")
    }

    // MARK: - 2c2a25. Explicit-Zero Requires DONE Status While Positive Rows Stay Compatible (§24 #2)

    private static func testExplicitZeroRequiresDoneStatusWhilePositiveRowsRemainCompatible(root: URL) async throws {
        let now = Date()
        let utc = TimeZone(secondsFromGMT: 0)!
        let iso = ISO8601DateFormatter()
        let tBase = iso.string(from: now.addingTimeInterval(-150))
        let tRow1 = iso.string(from: now.addingTimeInterval(-90))
        let tRow2 = iso.string(from: now.addingTimeInterval(-30))

        let home = root.appendingPathComponent("home-s24-2", isDirectory: true)
        let baseLog = home.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let workLog = home.appendingPathComponent(".gemini/antigravity/brain/conv-stat/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: baseLog.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: workLog.deletingLastPathComponent(), withIntermediateDirectories: true)

        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":1,"created_at":"\(tBase)","input_tokens":8,"output_tokens":2,"cache_read_tokens":0}
        """.utf8).write(to: baseLog)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tRow1)","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: workLog)

        let provider = AntigravityCostProvider(homeDirectory: home.path, timeZone: utc)
        let u1 = try await provider.fetchUsage()
        try check((u1.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 110, "§24 #2 baseline 10 + DONE step 9 (100) = 110")

        // 0/0/0 WITHOUT status must NOT clear saved 100
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":9,"created_at":"\(tRow1)","input_tokens":0,"output_tokens":0,"cache_read_tokens":0}
        """.utf8).write(to: workLog)
        let uNoStatusZero = try await provider.fetchUsage()
        try check((uNoStatusZero.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 110, "§24 #2 explicit 0/0/0 omitting status does NOT retract saved 100 (= 110)")

        // DONE 0/0/0 clears step 9 -> 10
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tRow1)","input_tokens":0,"output_tokens":0,"cache_read_tokens":0}
        """.utf8).write(to: workLog)
        let uDoneZero = try await provider.fetchUsage()
        try check((uDoneZero.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 10, "§24 #2 explicit DONE 0/0/0 updates saved step 9 to 0 (= 10)")

        // Positive row without status still counts normally (+30 -> 40)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tRow1)","input_tokens":0,"output_tokens":0,"cache_read_tokens":0}
        {"type":"PLANNER_RESPONSE","step_index":10,"created_at":"\(tRow2)","input_tokens":25,"output_tokens":5,"cache_read_tokens":0}
        """.utf8).write(to: workLog)
        let uPosNoStatus = try await provider.fetchUsage()
        try check((uPosNoStatus.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 40, "§24 #2 positive row without status still counts (+30 = 40)")
    }

    // MARK: - 2c2a26. TimeZone Shift with Only Stale Fallback Rebuckets Primary Payload Cleanly (§24 #3)

    private static func testTimezoneChangeWithOnlyStaleFallbackRebucketsPrimaryPayloadWithoutRevertingCounters(root: URL) async throws {
        let utc = TimeZone(secondsFromGMT: 0)!
        let plus7 = TimeZone(secondsFromGMT: 7 * 3600)!
        var utcCal = Calendar(identifier: .gregorian)
        utcCal.timeZone = utc
        let baseDayStart = utcCal.date(byAdding: .day, value: -2, to: utcCal.startOfDay(for: Date()))!
        let nextDayStart = utcCal.date(byAdding: .day, value: 1, to: baseDayStart)!
        let dUTC = String(format: "%04d-%02d-%02d", utcCal.component(.year, from: baseDayStart), utcCal.component(.month, from: baseDayStart), utcCal.component(.day, from: baseDayStart))
        let dPlus7 = String(format: "%04d-%02d-%02d", utcCal.component(.year, from: nextDayStart), utcCal.component(.month, from: nextDayStart), utcCal.component(.day, from: nextDayStart))
        let tBase = "\(dUTC)T12:00:00Z"
        let tTurn = "\(dUTC)T23:55:00Z" // dUTC in UTC, dPlus7 in UTC+07

        let home = root.appendingPathComponent("home-s24-3", isDirectory: true)
        let baseLog = home.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let logDir = home.appendingPathComponent(".gemini/antigravity/brain/conv-tzfb/.system_generated/logs", isDirectory: true)
        let primaryFile = logDir.appendingPathComponent("transcript.jsonl")
        let fullFile = logDir.appendingPathComponent("transcript_full.jsonl")
        let v4URL = home.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
        try FileManager.default.createDirectory(at: baseLog.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)

        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":1,"status":"DONE","created_at":"\(tBase)","input_tokens":8,"output_tokens":2,"cache_read_tokens":0}
        """.utf8).write(to: baseLog)
        // Primary sets Gemini 4 Neon & 80 tokens; stale fallback has default flash & 100 tokens
        try Data("""
        {"type":"USER_INPUT","created_at":"\(tTurn)","content":"<USER_SETTINGS_CHANGE>changed setting `Model Selection` from None to Gemini 4 Neon (XHigh)</USER_SETTINGS_CHANGE>"}
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tTurn)","input_tokens":70,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: primaryFile)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tTurn)","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: fullFile)

        // Helper to read persisted days tokens + timeline.daily tokens for a day
        func timelineTokens(_ usage: ProviderUsage, day: String) -> Int? {
            let daily = usage.extra["timeline.daily"]?.foundationValue as? [[String: Any]]
            return daily?.first(where: { ($0["bucket"] as? String) == day })?["totalTokens"] as? Int
        }
        func persistedDayInfo(url: URL, day: String) throws -> (total: Int?, models: [String]) {
            let obj = try JSONSerialization.jsonObject(with: try Data(contentsOf: url)) as? [String: Any]
            let days = obj?["days"] as? [String: [String: Any]]
            let bucket = days?[day]
            let models = (bucket?["models"] as? [String: Any]).map { Array($0.keys).sorted() } ?? []
            return (bucket?["totalTokens"] as? Int, models)
        }

        // Seed in UTC: dUTC = 90 (10 base + 80 neon), dPlus7 = nil
        let uUTC = try await AntigravityCostProvider(homeDirectory: home.path, timeZone: utc).fetchUsage()
        try check((uUTC.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 90, "§24 #3 UTC initial total = 90")
        try check(timelineTokens(uUTC, day: dUTC) == 90 && timelineTokens(uUTC, day: dPlus7) == 0, "§24 #3 UTC places 90 on \(dUTC) and 0 on \(dPlus7)")

        // Remove primary leaving ONLY stale fallback (100 flash), then switch to UTC+07
        try FileManager.default.removeItem(at: primaryFile)
        let provPlus7 = AntigravityCostProvider(homeDirectory: home.path, timeZone: plus7)
        let uP7_1 = try await provPlus7.fetchUsage()
        let uP7_2 = try await provPlus7.fetchUsage()
        try check((uP7_1.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 90, "§24 #3 UTC+07 with only fallback keeps total = 90 (not 110)")
        try check((uP7_2.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 90, "§24 #3 UTC+07 refresh stays 90")
        try check(timelineTokens(uP7_1, day: dUTC) == 10 && timelineTokens(uP7_1, day: dPlus7) == 80, "§24 #3 timeline.daily moves 80 from \(dUTC) (now 10) to \(dPlus7) (now 80)")
        let diskP7_1 = try persistedDayInfo(url: v4URL, day: dUTC)
        let diskP7_2 = try persistedDayInfo(url: v4URL, day: dPlus7)
        try check(diskP7_1.total == 10 && diskP7_2.total == 80, "§24 #3 persisted days equal \(dUTC)=10 and \(dPlus7)=80")
        try check(diskP7_2.models == ["gemini-4-neon (Non-Proxy)"], "§24 #3 moved day preserves primary model gemini-4-neon (Non-Proxy)")

        // Cold-load under UTC+07 with stale fallback still present stays 90 (10 / 80)
        let coldHome = root.appendingPathComponent("home-s24-3-cold", isDirectory: true)
        let coldBase = coldHome.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let coldFull = coldHome.appendingPathComponent(".gemini/antigravity/brain/conv-tzfb/.system_generated/logs/transcript_full.jsonl")
        let coldV4 = coldHome.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
        try FileManager.default.createDirectory(at: coldBase.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: coldFull.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: coldV4.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: baseLog, to: coldBase)
        try FileManager.default.copyItem(at: fullFile, to: coldFull)
        let coldText = try String(contentsOf: v4URL, encoding: .utf8).replacingOccurrences(of: "home-s24-3", with: "home-s24-3-cold")
        try Data(coldText.utf8).write(to: coldV4)
        let uCold = try await AntigravityCostProvider(homeDirectory: coldHome.path, timeZone: plus7).fetchUsage()
        try check((uCold.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 90, "§24 #3 cold-load in UTC+07 stays 90")
        try check(timelineTokens(uCold, day: dUTC) == 10 && timelineTokens(uCold, day: dPlus7) == 80, "§24 #3 cold-load keeps \(dUTC)=10 and \(dPlus7)=80")
    }

    // MARK: - 2c2a27. Incomplete Positive Row Does Not Overwrite Confirmed Entry (§26 #1)

    private static func testIncompletePositiveRowDoesNotOverwriteConfirmedEntry(root: URL) async throws {
        let now = Date()
        let utc = TimeZone(secondsFromGMT: 0)!
        let iso = ISO8601DateFormatter()
        let tBase = iso.string(from: now.addingTimeInterval(-150))
        let tRow1 = iso.string(from: now.addingTimeInterval(-90))
        let tRow2 = iso.string(from: now.addingTimeInterval(-30))

        let home = root.appendingPathComponent("home-s26-1", isDirectory: true)
        let baseLog = home.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let workLog = home.appendingPathComponent(".gemini/antigravity/brain/conv-inc/.system_generated/logs/transcript.jsonl")
        let v4URL = home.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
        try FileManager.default.createDirectory(at: baseLog.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: workLog.deletingLastPathComponent(), withIntermediateDirectories: true)

        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":1,"created_at":"\(tBase)","input_tokens":8,"output_tokens":2,"cache_read_tokens":0}
        """.utf8).write(to: baseLog)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tRow1)","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: workLog)

        let provider = AntigravityCostProvider(homeDirectory: home.path, timeZone: utc)
        let u1 = try await provider.fetchUsage()
        try check((u1.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 110, "§26 #1 initial complete DONE step 9 (100) + base 10 = 110")

        // Partial positive row (`input_tokens: 1`, missing output_tokens/cache_read_tokens) MUST NOT overwrite 100!
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tRow1)","input_tokens":1}
        """.utf8).write(to: workLog)
        let uPartial = try await provider.fetchUsage()
        try check((uPartial.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 110, "§26 #1 partial positive row does NOT overwrite saved 100 (= 110, not 11)")

        // Cold-load without logs keeps 110
        let coldHome = root.appendingPathComponent("home-s26-1-cold", isDirectory: true)
        let coldV4 = coldHome.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
        try FileManager.default.createDirectory(at: coldV4.deletingLastPathComponent(), withIntermediateDirectories: true)
        let archiveText = try String(contentsOf: v4URL, encoding: .utf8).replacingOccurrences(of: "home-s26-1", with: "home-s26-1-cold")
        try Data(archiveText.utf8).write(to: coldV4)
        let uCold = try await AntigravityCostProvider(homeDirectory: coldHome.path, timeZone: utc).fetchUsage()
        try check((uCold.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 110, "§26 #1 cold-load without source logs preserves 110")

        // Complete valid DONE 0/0/0 updates step 9 -> 10
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tRow1)","input_tokens":0,"output_tokens":0,"cache_read_tokens":0}
        """.utf8).write(to: workLog)
        let uZero = try await provider.fetchUsage()
        try check((uZero.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 10, "§26 #1 complete DONE 0/0/0 repairs saved step 9 to 0 (= 10)")

        // Brand-new unseen step 10 with partial positive row (`input_tokens: 25`, omitting status) STILL counts cleanly -> 35
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tRow1)","input_tokens":0,"output_tokens":0,"cache_read_tokens":0}
        {"type":"PLANNER_RESPONSE","step_index":10,"created_at":"\(tRow2)","input_tokens":25}
        """.utf8).write(to: workLog)
        let uNewPartial = try await provider.fetchUsage()
        try check((uNewPartial.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 35, "§26 #1 brand-new partial positive ID counts legacy-style (+25 = 35)")

        // Subsequent complete row for step 10 updates cleanly -> 60
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tRow1)","input_tokens":0,"output_tokens":0,"cache_read_tokens":0}
        {"type":"PLANNER_RESPONSE","step_index":10,"status":"DONE","created_at":"\(tRow2)","input_tokens":40,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: workLog)
        let uNewComplete = try await provider.fetchUsage()
        try check((uNewComplete.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 60, "§26 #1 complete update on step 10 settles at 60")
    }

    // MARK: - 2c2a28. Same-Snapshot Duplicate Lines & Positive/Zero Conflict Resolve Deterministically (§26 #2)

    private static func testSameSnapshotDuplicateLinesAndPositiveZeroConflictResolveDeterministically(root: URL) async throws {
        let now = Date()
        let utc = TimeZone(secondsFromGMT: 0)!
        let iso = ISO8601DateFormatter()
        let tBase = iso.string(from: now.addingTimeInterval(-150))
        let tRow1 = iso.string(from: now.addingTimeInterval(-90))
        let tRow2 = iso.string(from: now.addingTimeInterval(-30))

        // Helper for single-file runs
        func runSingleFileSnapshot(name: String, lines: String) async throws -> (tokens: Int?, rows: Int?) {
            let h = root.appendingPathComponent(name, isDirectory: true)
            let b = h.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
            let w = h.appendingPathComponent(".gemini/antigravity/brain/conv-dup/.system_generated/logs/transcript.jsonl")
            try FileManager.default.createDirectory(at: b.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: w.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("""
            {"type":"PLANNER_RESPONSE","step_index":1,"created_at":"\(tBase)","input_tokens":8,"output_tokens":2,"cache_read_tokens":0}
            """.utf8).write(to: b)
            try Data(lines.utf8).write(to: w)
            let u = try await AntigravityCostProvider(homeDirectory: h.path, timeZone: utc).fetchUsage()
            return (u.extra["overall.nonProxy.totalTokens"]?.value as? Int, u.extra["overall.usageRows"]?.value as? Int)
        }

        let r100 = """
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tRow1)","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
        """
        let rZero = """
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tRow1)","input_tokens":0,"output_tokens":0,"cache_read_tokens":0}
        """
        let r80 = """
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tRow1)","input_tokens":70,"output_tokens":10,"cache_read_tokens":0}
        """
        let rRetry50 = """
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tRow2)","input_tokens":40,"output_tokens":10,"cache_read_tokens":0}
        """

        // Exact duplicate line in same JSONL -> 110 tokens, 2 usageRows (NOT 210 / 3)
        let dupRes = try await runSingleFileSnapshot(name: "home-s26-2-dup", lines: r100 + "\n" + r100 + "\n")
        try check(dupRes.tokens == 110 && dupRes.rows == 2, "§26 #2 exact duplicate DONE line in same snapshot deduplicates cleanly (110 tokens, 2 rows)")

        // Positive then explicit-zero in same snapshot -> later DONE 0/0/0 wins -> 10 (matches single-line zero file)
        let posZeroRes = try await runSingleFileSnapshot(name: "home-s26-2-pz", lines: r100 + "\n" + rZero + "\n")
        let onlyZeroRes = try await runSingleFileSnapshot(name: "home-s26-2-zonly", lines: rZero + "\n")
        try check(posZeroRes.tokens == 10 && onlyZeroRes.tokens == 10, "§26 #2 positive followed by DONE zero on same ID resolves to 10 (matches zero-only control)")

        // Explicit-zero then complete positive repair on same ID -> later complete positive 80 wins -> 90
        let zeroPosRes = try await runSingleFileSnapshot(name: "home-s26-2-zp", lines: rZero + "\n" + r80 + "\n")
        try check(zeroPosRes.tokens == 90 && zeroPosRes.rows == 2, "§26 #2 DONE zero followed by DONE 80 on same ID resolves to 90")

        // Complete positive 100 followed by incomplete partial row on same ID -> complete 100 wins -> 110
        let rPartial = """
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tRow1)","input_tokens":1}
        """
        let compPartialRes = try await runSingleFileSnapshot(name: "home-s26-2-cp", lines: r100 + "\n" + rPartial + "\n")
        try check(compPartialRes.tokens == 110, "§26 #2 incomplete same-key line after complete row does not clobber 100 (= 110)")

        // Control: two retries with distinct timestamps T1 != T2 -> both count (= 160, 3 rows)
        let retryRes = try await runSingleFileSnapshot(name: "home-s26-2-retry", lines: r100 + "\n" + rRetry50 + "\n")
        try check(retryRes.tokens == 160 && retryRes.rows == 3, "§26 #2 distinct retry timestamps T1 != T2 both count (= 160, 3 rows)")
    }

    // MARK: - 2c2a29. Prefix Truncation Dropping Model Marker Preserves Confirmed Model (§26 #3)

    private static func testPrefixTruncationDroppingModelMarkerPreservesConfirmedModel(root: URL) async throws {
        let now = Date()
        let utc = TimeZone(secondsFromGMT: 0)!
        let iso = ISO8601DateFormatter()
        let tBase = iso.string(from: now.addingTimeInterval(-150))
        let tTurn = iso.string(from: now.addingTimeInterval(-90))

        let home = root.appendingPathComponent("home-s26-3", isDirectory: true)
        let baseLog = home.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let logDir = home.appendingPathComponent(".gemini/antigravity/brain/conv-mod/.system_generated/logs", isDirectory: true)
        let primaryFile = logDir.appendingPathComponent("transcript.jsonl")
        let fullFile = logDir.appendingPathComponent("transcript_full.jsonl")
        try FileManager.default.createDirectory(at: baseLog.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)

        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":1,"status":"DONE","created_at":"\(tBase)","input_tokens":8,"output_tokens":2,"cache_read_tokens":0}
        """.utf8).write(to: baseLog)

        let markerNeon = """
        {"type":"USER_INPUT","created_at":"\(tTurn)","content":"<USER_SETTINGS_CHANGE>changed setting `Model Selection` from None to Gemini 4 Neon (XHigh)</USER_SETTINGS_CHANGE>"}
        """
        let row80 = """
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tTurn)","input_tokens":70,"output_tokens":10,"cache_read_tokens":0}
        """
        try Data((markerNeon + "\n" + row80 + "\n").utf8).write(to: primaryFile)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tTurn)","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: fullFile)

        func modelTotals(_ usage: ProviderUsage) -> [String: Int] {
            let list = usage.extra["overall.models"]?.foundationValue as? [[String: Any]] ?? []
            var out: [String: Int] = [:]
            for item in list {
                if let name = item["model"] as? String, let tok = item["totalTokens"] as? Int {
                    out[name] = tok
                }
            }
            return out
        }

        let provider = AntigravityCostProvider(homeDirectory: home.path, timeZone: utc)
        let u1 = try await provider.fetchUsage()
        try check(modelTotals(u1) == ["gemini-4-neon (Non-Proxy)": 80, "gemini-3.8-flash (Non-Proxy)": 10], "§26 #3 initial model breakdown = Neon 80 + Flash 10")

        // Prefix-truncated primary (same exact PLANNER_RESPONSE bytes, dropped leading model marker) -> MUST keep Neon 80!
        try Data((row80 + "\n").utf8).write(to: primaryFile)
        let u2 = try await provider.fetchUsage()
        try check(modelTotals(u2) == ["gemini-4-neon (Non-Proxy)": 80, "gemini-3.8-flash (Non-Proxy)": 10], "§26 #3 prefix truncation dropping marker keeps Neon 80 + Flash 10")

        // Removing primary leaving stale fallback (Flash 100) STILL keeps Neon 80!
        try FileManager.default.removeItem(at: primaryFile)
        let u3 = try await provider.fetchUsage()
        try check(modelTotals(u3) == ["gemini-4-neon (Non-Proxy)": 80, "gemini-3.8-flash (Non-Proxy)": 10], "§26 #3 fallback after prefix truncation keeps Neon 80 + Flash 10")

        // Valid counter repair 80 -> 120 without marker keeps confirmed Neon model -> Neon 120 + Flash 10 = 130
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tTurn)","input_tokens":105,"output_tokens":15,"cache_read_tokens":0}
        """.utf8).write(to: primaryFile)
        let u4 = try await provider.fetchUsage()
        try check(modelTotals(u4) == ["gemini-4-neon (Non-Proxy)": 120, "gemini-3.8-flash (Non-Proxy)": 10], "§26 #3 counter repair without marker preserves Neon (= 120)")

        // Explicit new model marker (Argon) + 120 updates model cleanly -> Argon 120 + Flash 10
        try Data("""
        {"type":"USER_INPUT","created_at":"\(tTurn)","content":"<USER_SETTINGS_CHANGE>changed setting `Model Selection` from Gemini 4 Neon (XHigh) to Orchestrator (Argon)</USER_SETTINGS_CHANGE>"}
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tTurn)","input_tokens":105,"output_tokens":15,"cache_read_tokens":0}
        """.utf8).write(to: primaryFile)
        let u5 = try await provider.fetchUsage()
        try check(modelTotals(u5) == ["gemini-4-argon (Non-Proxy)": 120, "gemini-3.8-flash (Non-Proxy)": 10], "§26 #3 explicit new Argon marker updates model cleanly")
    }

    // MARK: - 2c2a30. Default Provider Tracks Process TimeZone Change Across Refreshes (§26 #4)

    private static func testDefaultProviderTracksProcessTimeZoneChangeAcrossRefreshes(root: URL) async throws {
        let savedTZ = getenv("TZ").map { String(cString: $0) }
        defer {
            if let savedTZ {
                setenv("TZ", savedTZ, 1)
            } else {
                unsetenv("TZ")
            }
            tzset()
            NSTimeZone.resetSystemTimeZone()
        }

        setenv("TZ", "Etc/UTC", 1)
        tzset()
        NSTimeZone.resetSystemTimeZone()

        var utcCal = Calendar(identifier: .gregorian)
        utcCal.timeZone = TimeZone(identifier: "Etc/UTC")!
        let baseDayStart = utcCal.date(byAdding: .day, value: -2, to: utcCal.startOfDay(for: Date()))!
        let nextDayStart = utcCal.date(byAdding: .day, value: 1, to: baseDayStart)!
        let dUTC = String(format: "%04d-%02d-%02d", utcCal.component(.year, from: baseDayStart), utcCal.component(.month, from: baseDayStart), utcCal.component(.day, from: baseDayStart))
        let dPlus7 = String(format: "%04d-%02d-%02d", utcCal.component(.year, from: nextDayStart), utcCal.component(.month, from: nextDayStart), utcCal.component(.day, from: nextDayStart))
        let tBase = "\(dUTC)T12:00:00Z"
        let tTurn = "\(dUTC)T23:55:00Z"

        let home = root.appendingPathComponent("home-s26-4", isDirectory: true)
        let baseLog = home.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let logDir = home.appendingPathComponent(".gemini/antigravity/brain/conv-proctz/.system_generated/logs", isDirectory: true)
        let primaryFile = logDir.appendingPathComponent("transcript.jsonl")
        let fullFile = logDir.appendingPathComponent("transcript_full.jsonl")
        try FileManager.default.createDirectory(at: baseLog.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)

        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":1,"status":"DONE","created_at":"\(tBase)","input_tokens":8,"output_tokens":2,"cache_read_tokens":0}
        """.utf8).write(to: baseLog)
        try Data("""
        {"type":"USER_INPUT","created_at":"\(tTurn)","content":"<USER_SETTINGS_CHANGE>changed setting `Model Selection` from None to Gemini 4 Neon (XHigh)</USER_SETTINGS_CHANGE>"}
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tTurn)","input_tokens":70,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: primaryFile)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tTurn)","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: fullFile)

        func timelineTokens(_ usage: ProviderUsage, day: String) -> Int? {
            let daily = usage.extra["timeline.daily"]?.foundationValue as? [[String: Any]]
            return daily?.first(where: { ($0["bucket"] as? String) == day })?["totalTokens"] as? Int
        }

        // Default provider WITHOUT explicit timeZone (ProviderRegistry pattern)
        let defaultProvider = AntigravityCostProvider(homeDirectory: home.path)
        let uUTC = try await defaultProvider.fetchUsage()
        try check((uUTC.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 90, "§26 #4 default provider initial UTC total = 90")
        try check(timelineTokens(uUTC, day: dUTC) == 90 && timelineTokens(uUTC, day: dPlus7) == 0, "§26 #4 initial UTC places 90 on \(dUTC) and 0 on \(dPlus7)")

        // Remove primary leaving stale fallback 100, switch process TZ to Asia/Bangkok, refresh SAME instance
        try FileManager.default.removeItem(at: primaryFile)
        setenv("TZ", "Asia/Bangkok", 1)
        tzset()
        NSTimeZone.resetSystemTimeZone()

        let uBKK = try await defaultProvider.fetchUsage()
        try check((uBKK.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 90, "§26 #4 same default provider after TZ -> Asia/Bangkok keeps total 90")
        try check(timelineTokens(uBKK, day: dUTC) == 10 && timelineTokens(uBKK, day: dPlus7) == 80, "§26 #4 same default provider moves 80 from \(dUTC) (10) to \(dPlus7) (80)")

        // Control: explicitly pinned UTC provider ignores process TZ change to Asia/Bangkok
        let pinnedHome = root.appendingPathComponent("home-s26-4-pinned", isDirectory: true)
        let pBase = pinnedHome.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let pLog = pinnedHome.appendingPathComponent(".gemini/antigravity/brain/conv-proctz/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: pBase.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: pLog.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: baseLog, to: pBase)
        try FileManager.default.copyItem(at: fullFile, to: pLog)
        let pinnedUTC = AntigravityCostProvider(homeDirectory: pinnedHome.path, timeZone: TimeZone(identifier: "Etc/UTC")!)
        let uPinned = try await pinnedUTC.fetchUsage()
        try check(timelineTokens(uPinned, day: dUTC) == 110 && timelineTokens(uPinned, day: dPlus7) == 0, "§26 #4 explicitly pinned UTC provider stays on \(dUTC) despite Asia/Bangkok process TZ")
    }

    // MARK: - 2c2a31. Incomplete Transcript Does Not Retire Checkpoint & Late Checkpoint Supersedes Provisional (§28 #1)

    private static func testIncompleteTranscriptDoesNotRetireCheckpointAndLateCheckpointSupersedesProvisional(root: URL) async throws {
        let now = Date()
        let utc = TimeZone(secondsFromGMT: 0)!
        let ts = Int(now.addingTimeInterval(-60).timeIntervalSince1970)
        let iso = ISO8601DateFormatter()
        let tBase = iso.string(from: now.addingTimeInterval(-150))
        let tStep9 = iso.string(from: Date(timeIntervalSince1970: TimeInterval(ts)))
        let tStep10 = iso.string(from: now.addingTimeInterval(-20))
        let cp100 = encodeCheckpointStepMeta(createdSeconds: ts, modelEnum: 1535, inTok: 90, outTok: 10, cacheTok: 0, useFallback28: false)

        // Path A: Saved checkpoint first (baseline 10 + CP step 9 100 = 110)
        let homeA = root.appendingPathComponent("home-s28-1a", isDirectory: true)
        let baseA = homeA.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let workA = homeA.appendingPathComponent(".gemini/antigravity/brain/conv-cp1/.system_generated/logs/transcript.jsonl")
        let convDirA = homeA.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        let dbA = convDirA.appendingPathComponent("conv-cp1.db")
        let v4A = homeA.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
        try FileManager.default.createDirectory(at: baseA.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: workA.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: convDirA, withIntermediateDirectories: true)

        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":1,"status":"DONE","created_at":"\(tBase)","input_tokens":8,"output_tokens":2,"cache_read_tokens":0}
        """.utf8).write(to: baseA)
        try createConversationDB(at: dbA, genRows: [], stepRows: [(9, 23, 3, cp100)], walMode: false)

        let provA = AntigravityCostProvider(homeDirectory: homeA.path, timeZone: utc)
        let uA1 = try await provA.fetchUsage()
        try check((uA1.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 110, "§28 #1 Path A initial baseline 10 + SQLite checkpoint 100 = 110")

        // Introduce incomplete transcript for step 9 while DB is still present -> MUST remain 110
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tStep9)","input_tokens":1}
        """.utf8).write(to: workA)
        let uA2 = try await provA.fetchUsage()
        try check((uA2.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 110, "§28 #1 Path A incomplete DONE transcript does NOT retire checkpoint (= 110, not 11)")

        // Cold-load archive into clean home (no DB/JSONL) -> MUST stay 110
        let coldA = root.appendingPathComponent("home-s28-1a-cold", isDirectory: true)
        let coldV4A = coldA.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
        try FileManager.default.createDirectory(at: coldV4A.deletingLastPathComponent(), withIntermediateDirectories: true)
        let archiveAText = try String(contentsOf: v4A, encoding: .utf8).replacingOccurrences(of: "home-s28-1a", with: "home-s28-1a-cold")
        try Data(archiveAText.utf8).write(to: coldV4A)
        let uACold = try await AntigravityCostProvider(homeDirectory: coldA.path, timeZone: utc).fetchUsage()
        try check((uACold.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 110, "§28 #1 Path A cold-load archive without DB/JSONL preserves 110")

        // Bidirectional control: complete transcript DONE 70/10/0 = 80 cleanly replaces checkpoint -> 90
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tStep9)","input_tokens":70,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: workA)
        let uA3 = try await provA.fetchUsage()
        try check((uA3.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 90, "§28 #1 Path A complete transcript 80 bidirectionally replaces checkpoint (= 90)")

        // Path B: Transcript incomplete step 9 arrives BEFORE SQLite checkpoint DB
        let homeB = root.appendingPathComponent("home-s28-1b", isDirectory: true)
        let baseB = homeB.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let workB = homeB.appendingPathComponent(".gemini/antigravity/brain/conv-cp2/.system_generated/logs/transcript.jsonl")
        let convDirB = homeB.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        let dbB = convDirB.appendingPathComponent("conv-cp2.db")
        let v4B = homeB.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
        try FileManager.default.createDirectory(at: baseB.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: workB.deletingLastPathComponent(), withIntermediateDirectories: true)

        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":1,"status":"DONE","created_at":"\(tBase)","input_tokens":8,"output_tokens":2,"cache_read_tokens":0}
        """.utf8).write(to: baseB)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tStep9)","input_tokens":1}
        """.utf8).write(to: workB)

        let provB = AntigravityCostProvider(homeDirectory: homeB.path, timeZone: utc)
        let uB1 = try await provB.fetchUsage()
        try check((uB1.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 11, "§28 #1 Path B unmatched incomplete transcript step 9 counts provisionally (= 11)")

        // Cold-load archive B into home that ONLY has SQLite DB (no transcript) -> checkpoint 100 supersedes provisional 1 (= 110, neither 11 nor 111)
        let coldB = root.appendingPathComponent("home-s28-1b-cold", isDirectory: true)
        let coldBConvDir = coldB.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        let coldBDB = coldBConvDir.appendingPathComponent("conv-cp2.db")
        let coldBV4 = coldB.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
        try FileManager.default.createDirectory(at: coldBConvDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: coldBV4.deletingLastPathComponent(), withIntermediateDirectories: true)
        let archiveBText = try String(contentsOf: v4B, encoding: .utf8).replacingOccurrences(of: "home-s28-1b", with: "home-s28-1b-cold")
        try Data(archiveBText.utf8).write(to: coldBV4)
        try createConversationDB(at: coldBDB, genRows: [], stepRows: [(9, 23, 3, cp100)], walMode: false)
        let uBCold = try await AntigravityCostProvider(homeDirectory: coldB.path, timeZone: utc).fetchUsage()
        try check((uBCold.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 110, "§28 #1 Path B cold-load late SQLite DB supersedes provisional 1 with checkpoint 100 (= 110)")

        // Warm refresh on homeB when late DB arrives alongside incomplete transcript -> 110 and stays 110
        try FileManager.default.createDirectory(at: convDirB, withIntermediateDirectories: true)
        try createConversationDB(at: dbB, genRows: [], stepRows: [(9, 23, 3, cp100)], walMode: false)
        let uB2 = try await provB.fetchUsage()
        let uB3 = try await provB.fetchUsage()
        try check((uB2.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 110 && (uB3.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 110, "§28 #1 Path B warm late DB supersedes provisional 1 -> 110 and stays idempotent")

        // Complete step 9 = 80 plus unrelated incomplete step 10 = 25 (no DB step 10) -> 10 + 80 + 25 = 115
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tStep9)","input_tokens":70,"output_tokens":10,"cache_read_tokens":0}
        {"type":"PLANNER_RESPONSE","step_index":10,"created_at":"\(tStep10)","input_tokens":25}
        """.utf8).write(to: workB)
        let uB4 = try await provB.fetchUsage()
        try check((uB4.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 115, "§28 #1 Path B complete step 9 (80) + unrelated incomplete step 10 (25) = 115")
    }

    // MARK: - 2c2a32. Explicit Zero Preserves Confirmed Model Across Cold Load (§28 #2)

    private static func testExplicitZeroPreservesConfirmedModelAcrossColdLoad(root: URL) async throws {
        let now = Date()
        let utc = TimeZone(secondsFromGMT: 0)!
        let iso = ISO8601DateFormatter()
        let tBase = iso.string(from: now.addingTimeInterval(-150))
        let tTurn = iso.string(from: now.addingTimeInterval(-90))

        let home = root.appendingPathComponent("home-s28-2", isDirectory: true)
        let baseLog = home.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let logDir = home.appendingPathComponent(".gemini/antigravity/brain/conv-zeromodel/.system_generated/logs", isDirectory: true)
        let primaryFile = logDir.appendingPathComponent("transcript.jsonl")
        let fullFile = logDir.appendingPathComponent("transcript_full.jsonl")
        let v4URL = home.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
        try FileManager.default.createDirectory(at: baseLog.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)

        func modelTotals(_ usage: ProviderUsage) -> [String: Int] {
            let list = usage.extra["overall.models"]?.foundationValue as? [[String: Any]] ?? []
            var out: [String: Int] = [:]
            for item in list {
                if let name = item["model"] as? String, let tok = item["totalTokens"] as? Int {
                    out[name] = tok
                }
            }
            return out
        }

        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":1,"status":"DONE","created_at":"\(tBase)","input_tokens":8,"output_tokens":2,"cache_read_tokens":0}
        """.utf8).write(to: baseLog)

        let neonMarker = """
        {"type":"USER_INPUT","created_at":"\(tTurn)","content":"<USER_SETTINGS_CHANGE>changed setting `Model Selection` from None to Gemini 4 Neon (XHigh)</USER_SETTINGS_CHANGE>"}
        """
        let neon80 = """
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tTurn)","input_tokens":70,"output_tokens":10,"cache_read_tokens":0}
        """
        let zeroRow = """
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tTurn)","input_tokens":0,"output_tokens":0,"cache_read_tokens":0}
        """
        let fallback100 = """
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tTurn)","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
        """
        try Data((neonMarker + "\n" + neon80 + "\n").utf8).write(to: primaryFile)
        try Data((fallback100 + "\n").utf8).write(to: fullFile)

        let provider = AntigravityCostProvider(homeDirectory: home.path, timeZone: utc)
        let u1 = try await provider.fetchUsage()
        try check(modelTotals(u1) == ["gemini-4-neon (Non-Proxy)": 80, "gemini-3.8-flash (Non-Proxy)": 10], "§28 #2 initial Flash 10 + Neon 80")

        // Valid repair to DONE 0/0/0 (with Neon marker) -> total 10 (Flash 10 only)
        try Data((neonMarker + "\n" + zeroRow + "\n").utf8).write(to: primaryFile)
        let u2 = try await provider.fetchUsage()
        try check(modelTotals(u2) == ["gemini-3.8-flash (Non-Proxy)": 10], "§28 #2 DONE 0/0/0 contributes 0 tokens (= Flash 10 only)")

        // Remove primary leaving stale fallback 100 Flash -> fallback remains blocked (= Flash 10)
        try FileManager.default.removeItem(at: primaryFile)
        let u3 = try await provider.fetchUsage()
        try check(modelTotals(u3) == ["gemini-3.8-flash (Non-Proxy)": 10], "§28 #2 fallback remains blocked after zero")

        // Cold-load archive after zero into clean home and introduce positive 120 WITHOUT marker -> Flash 10 + Neon 120
        let coldHome = root.appendingPathComponent("home-s28-2-cold", isDirectory: true)
        let coldBase = coldHome.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let coldPrimary = coldHome.appendingPathComponent(".gemini/antigravity/brain/conv-zeromodel/.system_generated/logs/transcript.jsonl")
        let coldV4 = coldHome.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
        try FileManager.default.createDirectory(at: coldBase.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: coldPrimary.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: coldV4.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: baseLog, to: coldBase)
        let archiveText = try String(contentsOf: v4URL, encoding: .utf8).replacingOccurrences(of: "home-s28-2", with: "home-s28-2-cold")
        try Data(archiveText.utf8).write(to: coldV4)
        let positive120NoMarker = """
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tTurn)","input_tokens":105,"output_tokens":15,"cache_read_tokens":0}
        """
        try Data((positive120NoMarker + "\n").utf8).write(to: coldPrimary)
        let uCold = try await AntigravityCostProvider(homeDirectory: coldHome.path, timeZone: utc).fetchUsage()
        try check(modelTotals(uCold) == ["gemini-4-neon (Non-Proxy)": 120, "gemini-3.8-flash (Non-Proxy)": 10], "§28 #2 cold-load after zero restores Neon 120 + Flash 10 (not Flash 130)")

        // Warm recovery on original provider WITHOUT marker -> Flash 10 + Neon 120
        try Data((positive120NoMarker + "\n").utf8).write(to: primaryFile)
        let u4 = try await provider.fetchUsage()
        try check(modelTotals(u4) == ["gemini-4-neon (Non-Proxy)": 120, "gemini-3.8-flash (Non-Proxy)": 10], "§28 #2 warm recovery after zero without marker keeps Neon 120 + Flash 10")

        // Control: explicit Argon marker updates model cleanly -> Flash 10 + Argon 120
        let argonMarker = """
        {"type":"USER_INPUT","created_at":"\(tTurn)","content":"<USER_SETTINGS_CHANGE>changed setting `Model Selection` from Gemini 4 Neon (XHigh) to Orchestrator (Argon)</USER_SETTINGS_CHANGE>"}
        """
        try Data((argonMarker + "\n" + positive120NoMarker + "\n").utf8).write(to: primaryFile)
        let u5 = try await provider.fetchUsage()
        try check(modelTotals(u5) == ["gemini-4-argon (Non-Proxy)": 120, "gemini-3.8-flash (Non-Proxy)": 10], "§28 #2 explicit Argon marker cleanly switches model to Argon 120")
    }

    // MARK: - 2c2a33. Replayed Old Turn After Later Model Marker Keeps Original Model (§28 #3)

    private static func testReplayedOldTurnAfterLaterModelMarkerKeepsOriginalModel(root: URL) async throws {
        let now = Date()
        let utc = TimeZone(secondsFromGMT: 0)!
        let iso = ISO8601DateFormatter()
        let tBase = iso.string(from: now.addingTimeInterval(-300))
        let t1 = iso.string(from: now.addingTimeInterval(-180))
        let t2 = iso.string(from: now.addingTimeInterval(-60))

        func modelTotals(_ usage: ProviderUsage) -> [String: Int] {
            let list = usage.extra["overall.models"]?.foundationValue as? [[String: Any]] ?? []
            var out: [String: Int] = [:]
            for item in list {
                if let name = item["model"] as? String, let tok = item["totalTokens"] as? Int {
                    out[name] = tok
                }
            }
            return out
        }

        let neonMarker = """
        {"type":"USER_INPUT","created_at":"\(t1)","content":"<USER_SETTINGS_CHANGE>changed setting `Model Selection` from None to Gemini 4 Neon (XHigh)</USER_SETTINGS_CHANGE>"}
        """
        let neonRowT1 = """
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(t1)","input_tokens":70,"output_tokens":10,"cache_read_tokens":0}
        """
        let argonMarker = """
        {"type":"USER_INPUT","created_at":"\(t2)","content":"<USER_SETTINGS_CHANGE>changed setting `Model Selection` from Gemini 4 Neon (XHigh) to Orchestrator (Argon)</USER_SETTINGS_CHANGE>"}
        """
        let argonRowT2 = """
        {"type":"PLANNER_RESPONSE","step_index":10,"status":"DONE","created_at":"\(t2)","input_tokens":35,"output_tokens":5,"cache_read_tokens":0}
        """

        // Control without replay: Flash 10 + Neon 80 + Argon 40 = 130, 3 rows
        let homeCtrl = root.appendingPathComponent("home-s28-3-ctrl", isDirectory: true)
        let baseCtrl = homeCtrl.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let workCtrl = homeCtrl.appendingPathComponent(".gemini/antigravity/brain/conv-replay/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: baseCtrl.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: workCtrl.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":1,"status":"DONE","created_at":"\(tBase)","input_tokens":8,"output_tokens":2,"cache_read_tokens":0}
        """.utf8).write(to: baseCtrl)
        try Data(([neonMarker, neonRowT1, argonMarker, argonRowT2].joined(separator: "\n") + "\n").utf8).write(to: workCtrl)
        let uCtrl = try await AntigravityCostProvider(homeDirectory: homeCtrl.path, timeZone: utc).fetchUsage()
        try check((uCtrl.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 130 && (uCtrl.extra["overall.usageRows"]?.value as? Int) == 3, "§28 #3 control total = 130, 3 rows")
        try check(modelTotals(uCtrl) == ["gemini-4-neon (Non-Proxy)": 80, "gemini-4-argon (Non-Proxy)": 40, "gemini-3.8-flash (Non-Proxy)": 10], "§28 #3 control breakdown = Flash 10 + Neon 80 + Argon 40")

        // Byte-identical replay of Neon T1 appended AFTER Argon T2 marker -> STILL Flash 10 + Neon 80 + Argon 40 (NOT Argon 120)
        let homeReplay = root.appendingPathComponent("home-s28-3-replay", isDirectory: true)
        let baseReplay = homeReplay.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let workReplay = homeReplay.appendingPathComponent(".gemini/antigravity/brain/conv-replay/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: baseReplay.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: workReplay.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: baseCtrl, to: baseReplay)
        try Data(([neonMarker, neonRowT1, argonMarker, argonRowT2, neonRowT1].joined(separator: "\n") + "\n").utf8).write(to: workReplay)
        let provReplay = AntigravityCostProvider(homeDirectory: homeReplay.path, timeZone: utc)
        let uReplay = try await provReplay.fetchUsage()
        try check((uReplay.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 130 && (uReplay.extra["overall.usageRows"]?.value as? Int) == 3, "§28 #3 replayed turn keeps total = 130, 3 rows")
        try check(modelTotals(uReplay) == ["gemini-4-neon (Non-Proxy)": 80, "gemini-4-argon (Non-Proxy)": 40, "gemini-3.8-flash (Non-Proxy)": 10], "§28 #3 replayed T1 row after Argon marker keeps Neon 80 + Argon 40")

        // Prefix-truncated snapshot keeping ONLY Argon marker (T2 > T1) + T2 row + T1 row on persisted archive -> preserves Neon 80 + Argon 40
        try Data(([argonMarker, argonRowT2, neonRowT1].joined(separator: "\n") + "\n").utf8).write(to: workReplay)
        let uTrunc = try await provReplay.fetchUsage()
        try check(modelTotals(uTrunc) == ["gemini-4-neon (Non-Proxy)": 80, "gemini-4-argon (Non-Proxy)": 40, "gemini-3.8-flash (Non-Proxy)": 10], "§28 #3 prefix-truncated snapshot keeping Argon T2 marker + T1 row preserves Neon 80 + Argon 40")

        // Untimestamped USER_SETTINGS_CHANGE marker control: replay after Argon marker without created_at still keeps Neon 80
        let homeNoTS = root.appendingPathComponent("home-s28-3-nots", isDirectory: true)
        let baseNoTS = homeNoTS.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let workNoTS = homeNoTS.appendingPathComponent(".gemini/antigravity/brain/conv-replay/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: baseNoTS.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: workNoTS.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: baseCtrl, to: baseNoTS)
        let neonNoTS = #"{"type":"USER_INPUT","content":"<USER_SETTINGS_CHANGE>changed setting `Model Selection` from None to Gemini 4 Neon (XHigh)</USER_SETTINGS_CHANGE>"}"#
        let argonNoTS = #"{"type":"USER_INPUT","content":"<USER_SETTINGS_CHANGE>changed setting `Model Selection` from Gemini 4 Neon (XHigh) to Orchestrator (Argon)</USER_SETTINGS_CHANGE>"}"#
        try Data(([neonNoTS, neonRowT1, argonNoTS, argonRowT2, neonRowT1].joined(separator: "\n") + "\n").utf8).write(to: workNoTS)
        let uNoTS = try await AntigravityCostProvider(homeDirectory: homeNoTS.path, timeZone: utc).fetchUsage()
        try check(modelTotals(uNoTS) == ["gemini-4-neon (Non-Proxy)": 80, "gemini-4-argon (Non-Proxy)": 40, "gemini-3.8-flash (Non-Proxy)": 10], "§28 #3 untimestamped marker replay after Argon marker still keeps Neon 80 + Argon 40")
    }

    // MARK: - 2c2a34. Explicit Zero Replacing Provisional Entry Does Not Retire Concurrent Checkpoint (§30 #1)

    private static func testExplicitZeroReplacingProvisionalEntryDoesNotRetireConcurrentCheckpoint(root: URL) async throws {
        let now = Date()
        let utc = TimeZone(secondsFromGMT: 0)!
        let ts = Int(now.addingTimeInterval(-60).timeIntervalSince1970)
        let iso = ISO8601DateFormatter()
        let tBase = iso.string(from: now.addingTimeInterval(-150))
        let tStep9 = iso.string(from: Date(timeIntervalSince1970: TimeInterval(ts)))
        let cp100 = encodeCheckpointStepMeta(createdSeconds: ts, modelEnum: 1535, inTok: 90, outTok: 10, cacheTok: 0, useFallback28: false)

        // Order A: provisional incomplete transcript arrives first (11) -> same refresh receives DONE 0/0/0 AND SQLite CP 100 -> 110
        let homeA = root.appendingPathComponent("home-s30-1a", isDirectory: true)
        let baseA = homeA.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let workA = homeA.appendingPathComponent(".gemini/antigravity/brain/conv-zcp/.system_generated/logs/transcript.jsonl")
        let convDirA = homeA.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        let dbA = convDirA.appendingPathComponent("conv-zcp.db")
        let v4A = homeA.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
        try FileManager.default.createDirectory(at: baseA.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: workA.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: convDirA, withIntermediateDirectories: true)

        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":1,"status":"DONE","created_at":"\(tBase)","input_tokens":8,"output_tokens":2,"cache_read_tokens":0}
        """.utf8).write(to: baseA)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tStep9)","input_tokens":1}
        """.utf8).write(to: workA)

        let provA = AntigravityCostProvider(homeDirectory: homeA.path, timeZone: utc)
        let uA1 = try await provA.fetchUsage()
        try check((uA1.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 11, "§30 #1 Order A provisional partial row gives 11")

        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tStep9)","input_tokens":0,"output_tokens":0,"cache_read_tokens":0}
        """.utf8).write(to: workA)
        try createConversationDB(at: dbA, genRows: [], stepRows: [(9, 23, 3, cp100)], walMode: false)
        let uA2 = try await provA.fetchUsage()
        try check((uA2.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 110, "§30 #1 Order A concurrent zero + checkpoint keeps checkpoint (= 110, not 10)")

        // Cold-load archive without DB/JSONL preserves 110
        let coldA = root.appendingPathComponent("home-s30-1a-cold", isDirectory: true)
        let coldV4A = coldA.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
        try FileManager.default.createDirectory(at: coldV4A.deletingLastPathComponent(), withIntermediateDirectories: true)
        let archiveAText = try String(contentsOf: v4A, encoding: .utf8).replacingOccurrences(of: "home-s30-1a", with: "home-s30-1a-cold")
        try Data(archiveAText.utf8).write(to: coldV4A)
        let uACold = try await AntigravityCostProvider(homeDirectory: coldA.path, timeZone: utc).fetchUsage()
        try check((uACold.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 110, "§30 #1 Order A cold-load archive preserves 110")

        // Order B: clean home starting directly with DONE 0/0/0 + SQLite CP 100 -> 110
        let homeB = root.appendingPathComponent("home-s30-1b", isDirectory: true)
        let baseB = homeB.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let workB = homeB.appendingPathComponent(".gemini/antigravity/brain/conv-zcp/.system_generated/logs/transcript.jsonl")
        let convDirB = homeB.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        let dbB = convDirB.appendingPathComponent("conv-zcp.db")
        try FileManager.default.createDirectory(at: baseB.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: workB.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: convDirB, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: baseA, to: baseB)
        try FileManager.default.copyItem(at: workA, to: workB)
        try createConversationDB(at: dbB, genRows: [], stepRows: [(9, 23, 3, cp100)], walMode: false)
        let uB = try await AntigravityCostProvider(homeDirectory: homeB.path, timeZone: utc).fetchUsage()
        try check((uB.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 110, "§30 #1 Order B clean home with same final zero + checkpoint = 110")

        // Order C: checkpoint first (110) -> then DONE 0/0/0 -> keeps 110
        let homeC = root.appendingPathComponent("home-s30-1c", isDirectory: true)
        let baseC = homeC.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let workC = homeC.appendingPathComponent(".gemini/antigravity/brain/conv-zcp/.system_generated/logs/transcript.jsonl")
        let convDirC = homeC.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        let dbC = convDirC.appendingPathComponent("conv-zcp.db")
        try FileManager.default.createDirectory(at: baseC.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: workC.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: convDirC, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: baseA, to: baseC)
        try createConversationDB(at: dbC, genRows: [], stepRows: [(9, 23, 3, cp100)], walMode: false)
        let provC = AntigravityCostProvider(homeDirectory: homeC.path, timeZone: utc)
        let uC1 = try await provC.fetchUsage()
        try check((uC1.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 110, "§30 #1 Order C checkpoint-first = 110")
        try FileManager.default.copyItem(at: workA, to: workC)
        let uC2 = try await provC.fetchUsage()
        try check((uC2.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 110, "§30 #1 Order C zero after checkpoint preserves 110")

        // Fallback-block control after provisional -> zero (no DB): stale fallback 100 remains blocked (= 10)
        let homeFB = root.appendingPathComponent("home-s30-1-fb", isDirectory: true)
        let baseFB = homeFB.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let logDirFB = homeFB.appendingPathComponent(".gemini/antigravity/brain/conv-zfb/.system_generated/logs", isDirectory: true)
        let primaryFB = logDirFB.appendingPathComponent("transcript.jsonl")
        let fullFB = logDirFB.appendingPathComponent("transcript_full.jsonl")
        try FileManager.default.createDirectory(at: baseFB.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: logDirFB, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: baseA, to: baseFB)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tStep9)","input_tokens":1}
        """.utf8).write(to: primaryFB)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tStep9)","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: fullFB)
        let provFB = AntigravityCostProvider(homeDirectory: homeFB.path, timeZone: utc)
        _ = try await provFB.fetchUsage()
        try FileManager.default.copyItem(at: workA, to: primaryFB.deletingLastPathComponent().appendingPathComponent("tmp.jsonl"))
        try FileManager.default.removeItem(at: primaryFB)
        try FileManager.default.moveItem(at: primaryFB.deletingLastPathComponent().appendingPathComponent("tmp.jsonl"), to: primaryFB)
        let uFBZero = try await provFB.fetchUsage()
        try check((uFBZero.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 10, "§30 #1 fallback control provisional -> DONE 0/0/0 = 10")
        try FileManager.default.removeItem(at: primaryFB)
        let uFBAfter = try await provFB.fetchUsage()
        try check((uFBAfter.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 10, "§30 #1 fallback control stale fallback 100 remains blocked (= 10)")

        // Complete-then-zero control: complete 80 accepted over CP 100 (90) -> DONE 0/0/0 repairs cleanly to 10 (does NOT resurrect CP 100)
        let homeComp = root.appendingPathComponent("home-s30-1-comp", isDirectory: true)
        let baseComp = homeComp.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let workComp = homeComp.appendingPathComponent(".gemini/antigravity/brain/conv-zcomp/.system_generated/logs/transcript.jsonl")
        let convDirComp = homeComp.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        let dbComp = convDirComp.appendingPathComponent("conv-zcomp.db")
        try FileManager.default.createDirectory(at: baseComp.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: workComp.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: convDirComp, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: baseA, to: baseComp)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tStep9)","input_tokens":70,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: workComp)
        try createConversationDB(at: dbComp, genRows: [], stepRows: [(9, 23, 3, cp100)], walMode: false)
        let provComp = AntigravityCostProvider(homeDirectory: homeComp.path, timeZone: utc)
        let uComp1 = try await provComp.fetchUsage()
        try check((uComp1.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 90, "§30 #1 complete-then-zero control initial = 90")
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tStep9)","input_tokens":0,"output_tokens":0,"cache_read_tokens":0}
        """.utf8).write(to: workComp)
        let uComp2 = try await provComp.fetchUsage()
        try check((uComp2.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 10, "§30 #1 complete-then-zero control stays 10 without resurrecting CP 100")
    }

    // MARK: - 2c2a35. Retired Checkpoint Does Not Block Distinct-Timestamp Incomplete Retry (§30 #2)

    private static func testRetiredCheckpointDoesNotBlockDistinctTimestampIncompleteRetry(root: URL) async throws {
        let now = Date()
        let utc = TimeZone(secondsFromGMT: 0)!
        let ts1 = Int(now.addingTimeInterval(-90).timeIntervalSince1970)
        let ts2 = Int(now.addingTimeInterval(-30).timeIntervalSince1970)
        let iso = ISO8601DateFormatter()
        let tBase = iso.string(from: now.addingTimeInterval(-150))
        let t1 = iso.string(from: Date(timeIntervalSince1970: TimeInterval(ts1)))
        let t2 = iso.string(from: Date(timeIntervalSince1970: TimeInterval(ts2)))
        let cp100 = encodeCheckpointStepMeta(createdSeconds: ts1, modelEnum: 1535, inTok: 90, outTok: 10, cacheTok: 0, useFallback28: false)

        let completeRowT1 = """
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(t1)","input_tokens":70,"output_tokens":10,"cache_read_tokens":0}
        """
        let partialRetryT2 = """
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(t2)","input_tokens":25}
        """

        // With intact SQLite DB checkpoint (100) + T1 complete (80) + T2 incomplete retry (25) -> 10 + 80 + 25 = 115 across 2 refreshes and cold load
        let home = root.appendingPathComponent("home-s30-2", isDirectory: true)
        let baseLog = home.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let workLog = home.appendingPathComponent(".gemini/antigravity/brain/conv-retry/.system_generated/logs/transcript.jsonl")
        let convDir = home.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        let dbURL = convDir.appendingPathComponent("conv-retry.db")
        let v4URL = home.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
        try FileManager.default.createDirectory(at: baseLog.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: workLog.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":1,"status":"DONE","created_at":"\(tBase)","input_tokens":8,"output_tokens":2,"cache_read_tokens":0}
        """.utf8).write(to: baseLog)
        try createConversationDB(at: dbURL, genRows: [], stepRows: [(9, 23, 3, cp100)], walMode: false)

        let prov = AntigravityCostProvider(homeDirectory: home.path, timeZone: utc)
        let u1 = try await prov.fetchUsage()
        try check((u1.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 110, "§30 #2 initial baseline 10 + CP 100 = 110")

        try Data((completeRowT1 + "\n" + partialRetryT2 + "\n").utf8).write(to: workLog)
        let u2 = try await prov.fetchUsage()
        let u3 = try await prov.fetchUsage()
        try check((u2.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 115 && (u3.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 115, "§30 #2 complete T1 (80) retires CP 100 and keeps partial retry T2 (25) = 115 across 2 refreshes")

        let coldHome = root.appendingPathComponent("home-s30-2-cold", isDirectory: true)
        let coldV4 = coldHome.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
        try FileManager.default.createDirectory(at: coldV4.deletingLastPathComponent(), withIntermediateDirectories: true)
        let archiveText = try String(contentsOf: v4URL, encoding: .utf8).replacingOccurrences(of: "home-s30-2", with: "home-s30-2-cold")
        try Data(archiveText.utf8).write(to: coldV4)
        let uCold = try await AntigravityCostProvider(homeDirectory: coldHome.path, timeZone: utc).fetchUsage()
        try check((uCold.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 115, "§30 #2 cold-load archive without DB/JSONL preserves 115")

        // Reverse order in JSONL (incomplete first, complete second) -> STILL 115 (phase ordering handles both orders!)
        let homeRev = root.appendingPathComponent("home-s30-2-rev", isDirectory: true)
        let baseRev = homeRev.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let workRev = homeRev.appendingPathComponent(".gemini/antigravity/brain/conv-retry/.system_generated/logs/transcript.jsonl")
        let convDirRev = homeRev.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        let dbRev = convDirRev.appendingPathComponent("conv-retry.db")
        try FileManager.default.createDirectory(at: baseRev.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: workRev.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: convDirRev, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: baseLog, to: baseRev)
        try createConversationDB(at: dbRev, genRows: [], stepRows: [(9, 23, 3, cp100)], walMode: false)
        let provRev = AntigravityCostProvider(homeDirectory: homeRev.path, timeZone: utc)
        _ = try await provRev.fetchUsage()
        try Data((partialRetryT2 + "\n" + completeRowT1 + "\n").utf8).write(to: workRev)
        let uRev1 = try await provRev.fetchUsage()
        let uRev2 = try await provRev.fetchUsage()
        try check((uRev1.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 115 && (uRev2.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 115, "§30 #2 reverse order (partial before complete) also settles at 115 across 2 refreshes")

        // Control without DB matches 115
        let homeCtrl = root.appendingPathComponent("home-s30-2-ctrl", isDirectory: true)
        let baseCtrl = homeCtrl.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let workCtrl = homeCtrl.appendingPathComponent(".gemini/antigravity/brain/conv-retry/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: baseCtrl.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: workCtrl.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: baseLog, to: baseCtrl)
        try Data((completeRowT1 + "\n" + partialRetryT2 + "\n").utf8).write(to: workCtrl)
        let uCtrl = try await AntigravityCostProvider(homeDirectory: homeCtrl.path, timeZone: utc).fetchUsage()
        try check((uCtrl.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 115, "§30 #2 control without DB matches 115")
    }

    // MARK: - 2c2a36. Undated or Invalid-Timestamp Marker Does Not Overwrite Confirmed Model on Shortened Snapshot (§30 #3)

    private static func testUndatedOrInvalidTimestampMarkerDoesNotOverwriteConfirmedModelOnShortenedSnapshot(root: URL) async throws {
        let now = Date()
        let utc = TimeZone(secondsFromGMT: 0)!
        let iso = ISO8601DateFormatter()
        let tBase = iso.string(from: now.addingTimeInterval(-300))
        let t1 = iso.string(from: now.addingTimeInterval(-180))
        let t2 = iso.string(from: now.addingTimeInterval(-60))
        let t3 = iso.string(from: now.addingTimeInterval(-30))

        func modelTotals(_ usage: ProviderUsage) -> [String: Int] {
            let list = usage.extra["overall.models"]?.foundationValue as? [[String: Any]] ?? []
            var out: [String: Int] = [:]
            for item in list {
                if let name = item["model"] as? String, let tok = item["totalTokens"] as? Int {
                    out[name] = tok
                }
            }
            return out
        }

        let neonMarkerT1 = """
        {"type":"USER_INPUT","created_at":"\(t1)","content":"<USER_SETTINGS_CHANGE>changed setting `Model Selection` from None to Gemini 4 Neon (XHigh)</USER_SETTINGS_CHANGE>"}
        """
        let neonRowT1 = """
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(t1)","input_tokens":70,"output_tokens":10,"cache_read_tokens":0}
        """
        let argonMarkerT2 = """
        {"type":"USER_INPUT","created_at":"\(t2)","content":"<USER_SETTINGS_CHANGE>changed setting `Model Selection` from Gemini 4 Neon (XHigh) to Orchestrator (Argon)</USER_SETTINGS_CHANGE>"}
        """
        let argonRowT2 = """
        {"type":"PLANNER_RESPONSE","step_index":10,"status":"DONE","created_at":"\(t2)","input_tokens":35,"output_tokens":5,"cache_read_tokens":0}
        """
        let argonMarkerUndated = """
        {"type":"USER_INPUT","content":"<USER_SETTINGS_CHANGE>changed setting `Model Selection` from Gemini 4 Neon (XHigh) to Orchestrator (Argon)</USER_SETTINGS_CHANGE>"}
        """
        let argonMarkerInvalidTS = """
        {"type":"USER_INPUT","created_at":"not-a-timestamp","content":"<USER_SETTINGS_CHANGE>changed setting `Model Selection` from Gemini 4 Neon (XHigh) to Orchestrator (Argon)</USER_SETTINGS_CHANGE>"}
        """

        // Subcase A: Confirmed Flash 10 + Neon 80 + Argon 40 -> shortened snapshot with undated Argon marker + T2 + single T1 row
        let homeA = root.appendingPathComponent("home-s30-3a", isDirectory: true)
        let baseA = homeA.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let workA = homeA.appendingPathComponent(".gemini/antigravity/brain/conv-short/.system_generated/logs/transcript.jsonl")
        let v4A = homeA.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
        try FileManager.default.createDirectory(at: baseA.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: workA.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":1,"status":"DONE","created_at":"\(tBase)","input_tokens":8,"output_tokens":2,"cache_read_tokens":0}
        """.utf8).write(to: baseA)
        try Data(([neonMarkerT1, neonRowT1, argonMarkerT2, argonRowT2].joined(separator: "\n") + "\n").utf8).write(to: workA)

        let provA = AntigravityCostProvider(homeDirectory: homeA.path, timeZone: utc)
        let uA1 = try await provA.fetchUsage()
        try check(modelTotals(uA1) == ["gemini-4-neon (Non-Proxy)": 80, "gemini-4-argon (Non-Proxy)": 40, "gemini-3.8-flash (Non-Proxy)": 10], "§30 #3 initial Flash 10 + Neon 80 + Argon 40")

        try Data(([argonMarkerUndated, argonRowT2, neonRowT1].joined(separator: "\n") + "\n").utf8).write(to: workA)
        let uA2 = try await provA.fetchUsage()
        try check((uA2.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 130 && (uA2.extra["overall.usageRows"]?.value as? Int) == 3, "§30 #3 Subcase A keeps total = 130, 3 rows")
        try check(modelTotals(uA2) == ["gemini-4-neon (Non-Proxy)": 80, "gemini-4-argon (Non-Proxy)": 40, "gemini-3.8-flash (Non-Proxy)": 10], "§30 #3 Subcase A undated marker does NOT overwrite confirmed Neon 80")

        // Subcase B: Invalid timestamp ("not-a-timestamp") on shortened snapshot -> warm & cold-load both preserve Neon 80 + Argon 40
        try Data(([argonMarkerInvalidTS, argonRowT2, neonRowT1].joined(separator: "\n") + "\n").utf8).write(to: workA)
        let uB1 = try await provA.fetchUsage()
        try check(modelTotals(uB1) == ["gemini-4-neon (Non-Proxy)": 80, "gemini-4-argon (Non-Proxy)": 40, "gemini-3.8-flash (Non-Proxy)": 10], "§30 #3 Subcase B warm invalid-timestamp marker keeps Neon 80 + Argon 40")

        let coldB = root.appendingPathComponent("home-s30-3b-cold", isDirectory: true)
        let coldBBase = coldB.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let coldBWork = coldB.appendingPathComponent(".gemini/antigravity/brain/conv-short/.system_generated/logs/transcript.jsonl")
        let coldBV4 = coldB.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
        try FileManager.default.createDirectory(at: coldBBase.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: coldBWork.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: coldBV4.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: baseA, to: coldBBase)
        try FileManager.default.copyItem(at: workA, to: coldBWork)
        let coldBText = try String(contentsOf: v4A, encoding: .utf8).replacingOccurrences(of: "home-s30-3a", with: "home-s30-3b-cold")
        try Data(coldBText.utf8).write(to: coldBV4)
        let uBCold = try await AntigravityCostProvider(homeDirectory: coldB.path, timeZone: utc).fetchUsage()
        try check(modelTotals(uBCold) == ["gemini-4-neon (Non-Proxy)": 80, "gemini-4-argon (Non-Proxy)": 40, "gemini-3.8-flash (Non-Proxy)": 10], "§30 #3 Subcase B cold-load invalid-timestamp marker keeps Neon 80 + Argon 40")

        // Subcase C: Brand-new turn IDs — invalid timestamp marker is ignored (-> Flash), while genuinely undated marker works (-> Argon)
        let newInvalidStep = """
        {"type":"PLANNER_RESPONSE","step_index":11,"status":"DONE","created_at":"\(t3)","input_tokens":15,"output_tokens":5,"cache_read_tokens":0}
        """
        let homeCInv = root.appendingPathComponent("home-s30-3c-inv", isDirectory: true)
        let workCInv = homeCInv.appendingPathComponent(".gemini/antigravity/brain/conv-c1/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: workCInv.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(([argonMarkerInvalidTS, newInvalidStep].joined(separator: "\n") + "\n").utf8).write(to: workCInv)
        let uCInv = try await AntigravityCostProvider(homeDirectory: homeCInv.path, timeZone: utc).fetchUsage()
        try check(modelTotals(uCInv) == ["gemini-3.8-flash (Non-Proxy)": 20], "§30 #3 Subcase C invalid-timestamp marker is discarded for brand-new ID (-> Flash 20)")

        let newUndatedStep = """
        {"type":"PLANNER_RESPONSE","step_index":12,"status":"DONE","created_at":"\(t3)","input_tokens":15,"output_tokens":5,"cache_read_tokens":0}
        """
        let homeCUnd = root.appendingPathComponent("home-s30-3c-und", isDirectory: true)
        let workCUnd = homeCUnd.appendingPathComponent(".gemini/antigravity/brain/conv-c2/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: workCUnd.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(([argonMarkerUndated, newUndatedStep].joined(separator: "\n") + "\n").utf8).write(to: workCUnd)
        let uCUnd = try await AntigravityCostProvider(homeDirectory: homeCUnd.path, timeZone: utc).fetchUsage()
        try check(modelTotals(uCUnd) == ["gemini-4-argon (Non-Proxy)": 20], "§30 #3 Subcase C genuinely undated marker still applies to brand-new ID (-> Argon 20)")

        // Subcase D: Control — valid timestamped Argon marker with created_at == T1 legitimately updates T1 to Argon
        let argonMarkerAtT1 = """
        {"type":"USER_INPUT","created_at":"\(t1)","content":"<USER_SETTINGS_CHANGE>changed setting `Model Selection` from Gemini 4 Neon (XHigh) to Orchestrator (Argon)</USER_SETTINGS_CHANGE>"}
        """
        try Data(([argonMarkerAtT1, argonRowT2, neonRowT1].joined(separator: "\n") + "\n").utf8).write(to: workA)
        let uD = try await provA.fetchUsage()
        try check(modelTotals(uD) == ["gemini-4-argon (Non-Proxy)": 120, "gemini-3.8-flash (Non-Proxy)": 10], "§30 #3 Subcase D valid timestamped marker at T1 legitimately updates T1 to Argon 120")
    }

    // MARK: - 2c2a37. Older Surviving Marker Does Not Overwrite Newer Confirmed Model Across Reload (§32 #1)

    private static func testOlderSurvivingMarkerDoesNotOverwriteNewerConfirmedModelAcrossReload(root: URL) async throws {
        let now = Date()
        let utc = TimeZone(secondsFromGMT: 0)!
        let iso = ISO8601DateFormatter()
        let t280 = iso.string(from: now.addingTimeInterval(-280))
        let t240 = iso.string(from: now.addingTimeInterval(-240))
        let t200 = iso.string(from: now.addingTimeInterval(-200))
        let t180 = iso.string(from: now.addingTimeInterval(-180))

        func modelTotals(_ usage: ProviderUsage) -> [String: Int] {
            let list = usage.extra["overall.models"]?.foundationValue as? [[String: Any]] ?? []
            var out: [String: Int] = [:]
            for item in list {
                if let name = item["model"] as? String, let tok = item["totalTokens"] as? Int {
                    out[name] = tok
                }
            }
            return out
        }

        let argon280 = """
        {"type":"USER_INPUT","created_at":"\(t280)","content":"<USER_SETTINGS_CHANGE>changed setting `Model Selection` from None to Orchestrator (Argon)</USER_SETTINGS_CHANGE>"}
        """
        let neon240 = """
        {"type":"USER_INPUT","created_at":"\(t240)","content":"<USER_SETTINGS_CHANGE>changed setting `Model Selection` from Orchestrator (Argon) to Gemini 4 Neon (XHigh)</USER_SETTINGS_CHANGE>"}
        """
        let hydrogen200 = """
        {"type":"USER_INPUT","created_at":"\(t200)","content":"<USER_SETTINGS_CHANGE>changed setting `Model Selection` from Gemini 4 Neon (XHigh) to Gemini 4 Hydrogen (High)</USER_SETTINGS_CHANGE>"}
        """
        let argonUndated = """
        {"type":"USER_INPUT","content":"<USER_SETTINGS_CHANGE>changed setting `Model Selection` from None to Orchestrator (Argon)</USER_SETTINGS_CHANGE>"}
        """
        let neon180Marker = """
        {"type":"USER_INPUT","created_at":"\(t180)","content":"<USER_SETTINGS_CHANGE>changed setting `Model Selection` from Gemini 4 Hydrogen (High) to Gemini 4 Neon (XHigh)</USER_SETTINGS_CHANGE>"}
        """
        let step9Row80 = """
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(t180)","input_tokens":70,"output_tokens":10,"cache_read_tokens":0}
        """

        let home = root.appendingPathComponent("home-s32-1", isDirectory: true)
        let workLog = home.appendingPathComponent(".gemini/antigravity/brain/conv-older/.system_generated/logs/transcript.jsonl")
        let v4URL = home.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
        try FileManager.default.createDirectory(at: workLog.deletingLastPathComponent(), withIntermediateDirectories: true)

        // Initial: Argon(-280s) -> Neon(-240s) -> step 9(-180s, 80) -> Neon 80 / 1 row
        try Data(([argon280, neon240, step9Row80].joined(separator: "\n") + "\n").utf8).write(to: workLog)
        let provider = AntigravityCostProvider(homeDirectory: home.path, timeZone: utc)
        let u1 = try await provider.fetchUsage()
        try check((u1.extra["overall.usageRows"]?.value as? Int) == 1 && modelTotals(u1) == ["gemini-4-neon (Non-Proxy)": 80], "§32 #1 initial Neon 80 / 1 row")

        // Drop Neon(-240s) marker leaving ONLY older Argon(-280s) + exact step 9 bytes -> warm MUST stay Neon 80
        try Data(([argon280, step9Row80].joined(separator: "\n") + "\n").utf8).write(to: workLog)
        let uWarmShort = try await provider.fetchUsage()
        try check((uWarmShort.extra["overall.usageRows"]?.value as? Int) == 1 && modelTotals(uWarmShort) == ["gemini-4-neon (Non-Proxy)": 80], "§32 #1 dropping Neon(-240s) keeps Neon 80 instead of older Argon(-280s)")

        // Cold-load persisted archive into clean home without DB/JSONL -> Neon 80 / 1 row
        let coldNoLog = root.appendingPathComponent("home-s32-1-cold-nolog", isDirectory: true)
        let coldNoLogV4 = coldNoLog.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
        try FileManager.default.createDirectory(at: coldNoLogV4.deletingLastPathComponent(), withIntermediateDirectories: true)
        let archiveText = try String(contentsOf: v4URL, encoding: .utf8).replacingOccurrences(of: "home-s32-1", with: "home-s32-1-cold-nolog")
        try Data(archiveText.utf8).write(to: coldNoLogV4)
        let uColdNoLog = try await AntigravityCostProvider(homeDirectory: coldNoLog.path, timeZone: utc).fetchUsage()
        try check((uColdNoLog.extra["overall.usageRows"]?.value as? Int) == 1 && modelTotals(uColdNoLog) == ["gemini-4-neon (Non-Proxy)": 80], "§32 #1 cold-load without DB/JSONL preserves Neon 80 / 1 row")

        // Cold-load persisted archive WITH shortened JSONL (only Argon(-280s) + step 9) -> STILL Neon 80 / 1 row
        let coldWithLog = root.appendingPathComponent("home-s32-1-cold-withlog", isDirectory: true)
        let coldWithLogFile = coldWithLog.appendingPathComponent(".gemini/antigravity/brain/conv-older/.system_generated/logs/transcript.jsonl")
        let coldWithLogV4 = coldWithLog.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
        try FileManager.default.createDirectory(at: coldWithLogFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: coldWithLogV4.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: workLog, to: coldWithLogFile)
        let coldWithLogText = try String(contentsOf: v4URL, encoding: .utf8).replacingOccurrences(of: "home-s32-1", with: "home-s32-1-cold-withlog")
        try Data(coldWithLogText.utf8).write(to: coldWithLogV4)
        let uColdWithLog = try await AntigravityCostProvider(homeDirectory: coldWithLog.path, timeZone: utc).fetchUsage()
        try check((uColdWithLog.extra["overall.usageRows"]?.value as? Int) == 1 && modelTotals(uColdWithLog) == ["gemini-4-neon (Non-Proxy)": 80], "§32 #1 cold-load with surviving Argon(-280s) still keeps Neon 80 / 1 row")

        // Control 1: newer Hydrogen(-200s > -240s) marker updates confirmed model cleanly -> Hydrogen 80 / 1 row
        try Data(([hydrogen200, step9Row80].joined(separator: "\n") + "\n").utf8).write(to: workLog)
        let uHydrogen = try await provider.fetchUsage()
        try check((uHydrogen.extra["overall.usageRows"]?.value as? Int) == 1 && modelTotals(uHydrogen) == ["gemini-4-hydrogen (Non-Proxy)": 80], "§32 #1 newer Hydrogen(-200s) updates confirmed model cleanly")

        // Control 2: legacy pre-R15 archive without confirmedTranscriptStepModelTimestampsMs protects model against undated marker, while valid timestamped marker upgrades cleanly
        let legacyHome = root.appendingPathComponent("home-s32-1-legacy", isDirectory: true)
        let legacyLog = legacyHome.appendingPathComponent(".gemini/antigravity/brain/conv-older/.system_generated/logs/transcript.jsonl")
        let legacyV4 = legacyHome.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
        try FileManager.default.createDirectory(at: legacyLog.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: legacyV4.deletingLastPathComponent(), withIntermediateDirectories: true)
        let rawLegacyText = try String(contentsOf: v4URL, encoding: .utf8).replacingOccurrences(of: "home-s32-1", with: "home-s32-1-legacy")
        var legacyObj = try JSONSerialization.jsonObject(with: Data(rawLegacyText.utf8)) as! [String: Any]
        legacyObj.removeValue(forKey: "confirmedTranscriptStepModelTimestampsMs")
        let legacyData = try JSONSerialization.data(withJSONObject: legacyObj)
        try legacyData.write(to: legacyV4)
        try Data(([argonUndated, step9Row80].joined(separator: "\n") + "\n").utf8).write(to: legacyLog)
        let legacyProvider = AntigravityCostProvider(homeDirectory: legacyHome.path, timeZone: utc)
        let uLegUndated = try await legacyProvider.fetchUsage()
        try check(modelTotals(uLegUndated) == ["gemini-4-hydrogen (Non-Proxy)": 80], "§32 #1 legacy archive without timestamps preserves Hydrogen 80 against undated marker")

        try Data(([neon180Marker, step9Row80].joined(separator: "\n") + "\n").utf8).write(to: legacyLog)
        let uLegTimestamped = try await legacyProvider.fetchUsage()
        try check(modelTotals(uLegTimestamped) == ["gemini-4-neon (Non-Proxy)": 80], "§32 #1 legacy archive upgrades cleanly on valid timestamped Neon(-180s) marker")
    }

    // MARK: - 2c2a38. Merged Log Replay Upgrades To Stronger Causal Marker Without Double Counting (§32 #2)

    private static func testMergedLogReplayUpgradesToStrongerCausalMarkerWithoutDoubleCounting(root: URL) async throws {
        let now = Date()
        let utc = TimeZone(secondsFromGMT: 0)!
        let iso = ISO8601DateFormatter()
        let t0 = iso.string(from: now.addingTimeInterval(-240))
        let t1 = iso.string(from: now.addingTimeInterval(-180))
        let t2 = iso.string(from: now.addingTimeInterval(-120))
        let t3 = iso.string(from: now.addingTimeInterval(-60))

        func modelTotals(_ usage: ProviderUsage) -> [String: Int] {
            let list = usage.extra["overall.models"]?.foundationValue as? [[String: Any]] ?? []
            var out: [String: Int] = [:]
            for item in list {
                if let name = item["model"] as? String, let tok = item["totalTokens"] as? Int {
                    out[name] = tok
                }
            }
            return out
        }

        let argonT0 = """
        {"type":"USER_INPUT","created_at":"\(t0)","content":"<USER_SETTINGS_CHANGE>changed setting `Model Selection` from None to Orchestrator (Argon)</USER_SETTINGS_CHANGE>"}
        """
        let neonT1 = """
        {"type":"USER_INPUT","created_at":"\(t1)","content":"<USER_SETTINGS_CHANGE>changed setting `Model Selection` from Orchestrator (Argon) to Gemini 4 Neon (XHigh)</USER_SETTINGS_CHANGE>"}
        """
        let argonT3 = """
        {"type":"USER_INPUT","created_at":"\(t3)","content":"<USER_SETTINGS_CHANGE>changed setting `Model Selection` from Gemini 4 Neon (XHigh) to Orchestrator (Argon)</USER_SETTINGS_CHANGE>"}
        """
        let argonUndated = """
        {"type":"USER_INPUT","content":"<USER_SETTINGS_CHANGE>changed setting `Model Selection` from Gemini 4 Neon (XHigh) to Orchestrator (Argon)</USER_SETTINGS_CHANGE>"}
        """
        let step9T2 = """
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(t2)","input_tokens":70,"output_tokens":10,"cache_read_tokens":0}
        """

        // Clean home: Argon(T0) -> step 9(T2, 80) -> Neon(T1) -> identical bytes step 9(T2, 80) with T0 < T1 < T2 => Neon 80 / 1 row
        let homeReplay = root.appendingPathComponent("home-s32-2-replay", isDirectory: true)
        let logReplay = homeReplay.appendingPathComponent(".gemini/antigravity/brain/conv-merge/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: logReplay.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(([argonT0, step9T2, neonT1, step9T2].joined(separator: "\n") + "\n").utf8).write(to: logReplay)
        let uReplay = try await AntigravityCostProvider(homeDirectory: homeReplay.path, timeZone: utc).fetchUsage()
        try check((uReplay.extra["overall.usageRows"]?.value as? Int) == 1 && (uReplay.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 80, "§32 #2 merged replay keeps 80 tokens and 1 row")
        try check(modelTotals(uReplay) == ["gemini-4-neon (Non-Proxy)": 80], "§32 #2 merged replay upgrades to causal Neon(T1) instead of stale Argon(T0)")

        // Control 1: ordered Neon(T1) -> step 9(T2) -> future Argon(T3 > T2) -> identical step 9(T2) => keeps Neon 80 / 1 row
        let homeFuture = root.appendingPathComponent("home-s32-2-future", isDirectory: true)
        let logFuture = homeFuture.appendingPathComponent(".gemini/antigravity/brain/conv-merge/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: logFuture.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(([neonT1, step9T2, argonT3, step9T2].joined(separator: "\n") + "\n").utf8).write(to: logFuture)
        let uFuture = try await AntigravityCostProvider(homeDirectory: homeFuture.path, timeZone: utc).fetchUsage()
        try check((uFuture.extra["overall.usageRows"]?.value as? Int) == 1 && modelTotals(uFuture) == ["gemini-4-neon (Non-Proxy)": 80], "§32 #2 control future marker Argon(T3 > T2) does not override Neon(T1)")

        // Control 2: out-of-order merged log WITHOUT duplicate turn line: Argon(T0) -> step 9(T2) -> Neon(T1) => ALSO Neon 80 / 1 row
        let homeNoDup = root.appendingPathComponent("home-s32-2-nodup", isDirectory: true)
        let logNoDup = homeNoDup.appendingPathComponent(".gemini/antigravity/brain/conv-merge/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: logNoDup.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(([argonT0, step9T2, neonT1].joined(separator: "\n") + "\n").utf8).write(to: logNoDup)
        let uNoDup = try await AntigravityCostProvider(homeDirectory: homeNoDup.path, timeZone: utc).fetchUsage()
        try check((uNoDup.extra["overall.usageRows"]?.value as? Int) == 1 && modelTotals(uNoDup) == ["gemini-4-neon (Non-Proxy)": 80], "§32 #2 out-of-order Neon(T1) without duplicate line also resolves to Neon 80 / 1 row")

        // Control 3: undated Argon marker between Neon(T1)+step 9(T2) and replay does not override timestamped Neon(T1)
        let homeUnd = root.appendingPathComponent("home-s32-2-und", isDirectory: true)
        let logUnd = homeUnd.appendingPathComponent(".gemini/antigravity/brain/conv-merge/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: logUnd.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(([neonT1, step9T2, argonUndated, step9T2].joined(separator: "\n") + "\n").utf8).write(to: logUnd)
        let uUnd = try await AntigravityCostProvider(homeDirectory: homeUnd.path, timeZone: utc).fetchUsage()
        try check((uUnd.extra["overall.usageRows"]?.value as? Int) == 1 && modelTotals(uUnd) == ["gemini-4-neon (Non-Proxy)": 80], "§32 #2 control undated marker before replay does not override Neon(T1)")
    }

    // MARK: - 2c2a39. Same-Timestamp Post-Turn Marker Ignored With or Without Replay (§34 #1)

    private static func testSameTimestampMarkerAfterFirstTurnIgnoredWithOrWithoutReplay(root: URL) async throws {
        let now = Date()
        let utc = TimeZone(secondsFromGMT: 0)!
        let iso = ISO8601DateFormatter()
        let t0 = iso.string(from: now.addingTimeInterval(-240))
        let t1 = iso.string(from: now.addingTimeInterval(-180))
        let t2 = iso.string(from: now.addingTimeInterval(-120))

        func modelTotals(_ usage: ProviderUsage) -> [String: Int] {
            let list = usage.extra["overall.models"]?.foundationValue as? [[String: Any]] ?? []
            var out: [String: Int] = [:]
            for item in list {
                if let name = item["model"] as? String, let tok = item["totalTokens"] as? Int {
                    out[name] = tok
                }
            }
            return out
        }

        let argonT0 = """
        {"type":"USER_INPUT","created_at":"\(t0)","content":"<USER_SETTINGS_CHANGE>changed setting `Model Selection` from None to Orchestrator (Argon)</USER_SETTINGS_CHANGE>"}
        """
        let neonT1 = """
        {"type":"USER_INPUT","created_at":"\(t1)","content":"<USER_SETTINGS_CHANGE>changed setting `Model Selection` from Orchestrator (Argon) to Gemini 4 Neon (XHigh)</USER_SETTINGS_CHANGE>"}
        """
        let neonT2 = """
        {"type":"USER_INPUT","created_at":"\(t2)","content":"<USER_SETTINGS_CHANGE>changed setting `Model Selection` from Orchestrator (Argon) to Gemini 4 Neon (XHigh)</USER_SETTINGS_CHANGE>"}
        """
        let step9T2 = """
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(t2)","input_tokens":70,"output_tokens":10,"cache_read_tokens":0}
        """

        // Home A (no replay): Argon(T0) -> step 9(T2, 80) -> Neon(T2) => Argon 80 / 1 row
        let homeA = root.appendingPathComponent("home-s34-1a", isDirectory: true)
        let logA = homeA.appendingPathComponent(".gemini/antigravity/brain/conv-tie/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: logA.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(([argonT0, step9T2, neonT2].joined(separator: "\n") + "\n").utf8).write(to: logA)
        let uA = try await AntigravityCostProvider(homeDirectory: homeA.path, timeZone: utc).fetchUsage()
        try check((uA.extra["overall.usageRows"]?.value as? Int) == 1 && modelTotals(uA) == ["gemini-4-argon (Non-Proxy)": 80], "§34 #1 no replay keeps Argon 80 / 1 row despite post-turn same-timestamp Neon(T2)")

        // Home B (with byte-identical replay): Argon(T0) -> step 9(T2, 80) -> Neon(T2) -> step 9(T2, 80) => ALSO Argon 80 / 1 row
        let homeB = root.appendingPathComponent("home-s34-1b", isDirectory: true)
        let logB = homeB.appendingPathComponent(".gemini/antigravity/brain/conv-tie/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: logB.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(([argonT0, step9T2, neonT2, step9T2].joined(separator: "\n") + "\n").utf8).write(to: logB)
        let uB = try await AntigravityCostProvider(homeDirectory: homeB.path, timeZone: utc).fetchUsage()
        try check((uB.extra["overall.usageRows"]?.value as? Int) == 1 && modelTotals(uB) == ["gemini-4-argon (Non-Proxy)": 80], "§34 #1 replay after post-turn same-timestamp Neon(T2) also keeps Argon 80 / 1 row")

        // Control 1: same-timestamp Neon(T2) BEFORE first step 9(T2, 80) => Neon 80 / 1 row
        let homeBefore = root.appendingPathComponent("home-s34-1-before", isDirectory: true)
        let logBefore = homeBefore.appendingPathComponent(".gemini/antigravity/brain/conv-tie/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: logBefore.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(([argonT0, neonT2, step9T2].joined(separator: "\n") + "\n").utf8).write(to: logBefore)
        let uBefore = try await AntigravityCostProvider(homeDirectory: homeBefore.path, timeZone: utc).fetchUsage()
        try check((uBefore.extra["overall.usageRows"]?.value as? Int) == 1 && modelTotals(uBefore) == ["gemini-4-neon (Non-Proxy)": 80], "§34 #1 control same-timestamp Neon(T2) before first occurrence selects Neon 80")

        // Control 2: strictly earlier late marker Neon(T1) (T0 < T1 < T2) with replay => Neon 80 / 1 row
        let homeEarlier = root.appendingPathComponent("home-s34-1-earlier", isDirectory: true)
        let logEarlier = homeEarlier.appendingPathComponent(".gemini/antigravity/brain/conv-tie/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: logEarlier.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(([argonT0, step9T2, neonT1, step9T2].joined(separator: "\n") + "\n").utf8).write(to: logEarlier)
        let uEarlier = try await AntigravityCostProvider(homeDirectory: homeEarlier.path, timeZone: utc).fetchUsage()
        try check((uEarlier.extra["overall.usageRows"]?.value as? Int) == 1 && modelTotals(uEarlier) == ["gemini-4-neon (Non-Proxy)": 80], "§34 #1 control strictly earlier late Neon(T1 < T2) still upgrades to Neon 80")
    }

    // MARK: - 2c2a40. Archived Provisional Entry Upgrades Model On Stronger Causal Marker (§34 #2)

    private static func testProvisionalArchivedEntryUpgradesModelOnStrongerCausalMarkerMatchingFreshHome(root: URL) async throws {
        let now = Date()
        let utc = TimeZone(secondsFromGMT: 0)!
        let ts = Int(now.addingTimeInterval(-120).timeIntervalSince1970)
        let iso = ISO8601DateFormatter()
        let t0 = iso.string(from: now.addingTimeInterval(-240))
        let t1 = iso.string(from: now.addingTimeInterval(-180))
        let t2 = iso.string(from: Date(timeIntervalSince1970: TimeInterval(ts)))

        func modelTotals(_ usage: ProviderUsage) -> [String: Int] {
            let list = usage.extra["overall.models"]?.foundationValue as? [[String: Any]] ?? []
            var out: [String: Int] = [:]
            for item in list {
                if let name = item["model"] as? String, let tok = item["totalTokens"] as? Int {
                    out[name] = tok
                }
            }
            return out
        }

        let argonT0 = """
        {"type":"USER_INPUT","created_at":"\(t0)","content":"<USER_SETTINGS_CHANGE>changed setting `Model Selection` from None to Orchestrator (Argon)</USER_SETTINGS_CHANGE>"}
        """
        let neonT1 = """
        {"type":"USER_INPUT","created_at":"\(t1)","content":"<USER_SETTINGS_CHANGE>changed setting `Model Selection` from Orchestrator (Argon) to Gemini 4 Neon (XHigh)</USER_SETTINGS_CHANGE>"}
        """
        let partialStep9 = """
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(t2)","input_tokens":25}
        """
        let completeStep9_80 = """
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(t2)","input_tokens":70,"output_tokens":10,"cache_read_tokens":0}
        """
        let completeStep9_100 = """
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(t2)","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
        """
        let partialStep9_1 = """
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(t2)","input_tokens":1}
        """

        // Warm home: Argon(T0) + partial step 9(T2, 25) -> Argon 25 / 1 row
        let warmHome = root.appendingPathComponent("home-s34-2-warm", isDirectory: true)
        let warmLog = warmHome.appendingPathComponent(".gemini/antigravity/brain/conv-prov/.system_generated/logs/transcript.jsonl")
        let warmV4 = warmHome.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
        try FileManager.default.createDirectory(at: warmLog.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(([argonT0, partialStep9].joined(separator: "\n") + "\n").utf8).write(to: warmLog)
        let warmProvider = AntigravityCostProvider(homeDirectory: warmHome.path, timeZone: utc)
        let u1 = try await warmProvider.fetchUsage()
        try check((u1.extra["overall.usageRows"]?.value as? Int) == 1 && modelTotals(u1) == ["gemini-4-argon (Non-Proxy)": 25], "§34 #2 initial archived provisional = Argon 25 / 1 row")

        // Append causal Neon(T1) with T0 < T1 < T2 keeping identical partial step 9 -> warm updates to Neon 25 / 1 row
        try Data(([argonT0, partialStep9, neonT1].joined(separator: "\n") + "\n").utf8).write(to: warmLog)
        let u2 = try await warmProvider.fetchUsage()
        try check((u2.extra["overall.usageRows"]?.value as? Int) == 1 && modelTotals(u2) == ["gemini-4-neon (Non-Proxy)": 25], "§34 #2 warm refresh upgrades provisional entry to Neon 25 / 1 row")

        // Cold-load archive into clean home without DB/JSONL -> preserves Neon 25 / 1 row
        let coldHome = root.appendingPathComponent("home-s34-2-cold", isDirectory: true)
        let coldV4 = coldHome.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
        try FileManager.default.createDirectory(at: coldV4.deletingLastPathComponent(), withIntermediateDirectories: true)
        let archiveText = try String(contentsOf: warmV4, encoding: .utf8).replacingOccurrences(of: "home-s34-2-warm", with: "home-s34-2-cold")
        try Data(archiveText.utf8).write(to: coldV4)
        let uCold = try await AntigravityCostProvider(homeDirectory: coldHome.path, timeZone: utc).fetchUsage()
        try check((uCold.extra["overall.usageRows"]?.value as? Int) == 1 && modelTotals(uCold) == ["gemini-4-neon (Non-Proxy)": 25], "§34 #2 cold-load without DB/JSONL preserves Neon 25 / 1 row")

        // Fresh home reading exact same final JSONL matches Neon 25 / 1 row
        let freshHome = root.appendingPathComponent("home-s34-2-fresh", isDirectory: true)
        let freshLog = freshHome.appendingPathComponent(".gemini/antigravity/brain/conv-prov/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: freshLog.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: warmLog, to: freshLog)
        let uFresh = try await AntigravityCostProvider(homeDirectory: freshHome.path, timeZone: utc).fetchUsage()
        try check((uFresh.extra["overall.usageRows"]?.value as? Int) == 1 && modelTotals(uFresh) == ["gemini-4-neon (Non-Proxy)": 25], "§34 #2 fresh home on same final JSONL matches Neon 25 / 1 row")

        // Guard 1: provisional flag stays intact so late SQLite checkpoint 100 still supersedes provisional 25 -> 100
        let cp100 = encodeCheckpointStepMeta(createdSeconds: ts, modelEnum: 1535, inTok: 90, outTok: 10, cacheTok: 0, useFallback28: false)
        let warmConvDir = warmHome.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        try FileManager.default.createDirectory(at: warmConvDir, withIntermediateDirectories: true)
        try createConversationDB(at: warmConvDir.appendingPathComponent("conv-prov.db"), genRows: [], stepRows: [(9, 23, 3, cp100)], walMode: false)
        let uCP = try await warmProvider.fetchUsage()
        try check((uCP.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 100, "§34 #2 guard late SQLite checkpoint 100 still supersedes upgraded provisional 25 (= 100)")

        // Complete counters arriving after provisional upgrade settle cleanly -> Neon 80
        try Data(([argonT0, neonT1, completeStep9_80].joined(separator: "\n") + "\n").utf8).write(to: warmLog)
        let uComplete = try await warmProvider.fetchUsage()
        try check((uComplete.extra["overall.usageRows"]?.value as? Int) == 1 && modelTotals(uComplete) == ["gemini-4-neon (Non-Proxy)": 80], "§34 #2 complete counters update settles cleanly to Neon 80")

        // Guard 2: complete saved entry is NOT overwritten by partial row even with Neon(T1) marker (§26 #1 preserved)
        let compHome = root.appendingPathComponent("home-s34-2-complete-guard", isDirectory: true)
        let compLog = compHome.appendingPathComponent(".gemini/antigravity/brain/conv-comp/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: compLog.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(([argonT0, completeStep9_100].joined(separator: "\n") + "\n").utf8).write(to: compLog)
        let compProvider = AntigravityCostProvider(homeDirectory: compHome.path, timeZone: utc)
        _ = try await compProvider.fetchUsage()
        try Data(([argonT0, neonT1, partialStep9_1].joined(separator: "\n") + "\n").utf8).write(to: compLog)
        let uCompGuard = try await compProvider.fetchUsage()
        try check((uCompGuard.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 100 && modelTotals(uCompGuard) == ["gemini-4-argon (Non-Proxy)": 100], "§34 #2 guard complete saved Argon 100 ignores partial row + marker (= Argon 100)")
    }

    // MARK: - 2c2a41. Same-Snapshot Positive Complete -> Explicit Zero Retires Checkpoint Consistently (§36 #1)

    private static func testSameSnapshotPositiveCompleteThenExplicitZeroRetiresCheckpointConsistently(root: URL) async throws {
        let now = Date()
        let utc = TimeZone(secondsFromGMT: 0)!
        let ts = Int(now.addingTimeInterval(-120).timeIntervalSince1970)
        let tStr = ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: TimeInterval(ts)))
        let cp100 = encodeCheckpointStepMeta(createdSeconds: ts, modelEnum: 1535, inTok: 90, outTok: 10, cacheTok: 0, useFallback28: false)

        let baseRow = """
        {"type":"PLANNER_RESPONSE","step_index":99,"status":"DONE","created_at":"\(tStr)","input_tokens":8,"output_tokens":2,"cache_read_tokens":0}
        """
        let complete70_10 = """
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tStr)","input_tokens":70,"output_tokens":10,"cache_read_tokens":0}
        """
        let partial25 = """
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tStr)","input_tokens":25}
        """
        let zeroDone = """
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tStr)","input_tokens":0,"output_tokens":0,"cache_read_tokens":0}
        """

        @discardableResult
        func seedHome(_ name: String, rows: [String], withCheckpoint: Bool) throws -> URL {
            let home = root.appendingPathComponent(name, isDirectory: true)
            let baseLog = home.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
            try FileManager.default.createDirectory(at: baseLog.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data((baseRow + "\n").utf8).write(to: baseLog)

            let convLog = home.appendingPathComponent(".gemini/antigravity/brain/conv-zcp/.system_generated/logs/transcript.jsonl")
            try FileManager.default.createDirectory(at: convLog.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data((rows.joined(separator: "\n") + "\n").utf8).write(to: convLog)

            if withCheckpoint {
                let convDir = home.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
                try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)
                try createConversationDB(at: convDir.appendingPathComponent("conv-zcp.db"), genRows: [], stepRows: [(9, 23, 3, cp100)], walMode: false)
            }
            return home
        }

        func coldLoad(from srcHome: URL, srcName: String, dstName: String, copySQLite: Bool) async throws -> ProviderUsage {
            let dstHome = root.appendingPathComponent(dstName, isDirectory: true)
            let srcV4 = srcHome.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
            let dstV4 = dstHome.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
            try FileManager.default.createDirectory(at: dstV4.deletingLastPathComponent(), withIntermediateDirectories: true)
            let archiveText = try String(contentsOf: srcV4, encoding: .utf8).replacingOccurrences(of: srcName, with: dstName)
            try Data(archiveText.utf8).write(to: dstV4)
            if copySQLite {
                let dstConvDir = dstHome.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
                try FileManager.default.createDirectory(at: dstConvDir, withIntermediateDirectories: true)
                try createConversationDB(at: dstConvDir.appendingPathComponent("conv-zcp.db"), genRows: [], stepRows: [(9, 23, 3, cp100)], walMode: false)
            }
            return try await AntigravityCostProvider(homeDirectory: dstHome.path, timeZone: utc).fetchUsage()
        }

        // 1. Warm two-pass: positive DONE 70/10/0 (90 / 2 rows) -> append DONE 0/0/0 (10 / 1 row), cold-load w/ and w/o DB -> 10 / 1 row
        let warmHome = try seedHome("home-s36-1-warm", rows: [complete70_10], withCheckpoint: true)
        let warmProvider = AntigravityCostProvider(homeDirectory: warmHome.path, timeZone: utc)
        let w1 = try await warmProvider.fetchUsage()
        try check((w1.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 90 && (w1.extra["overall.usageRows"]?.value as? Int) == 2, "§36 #1 warm read 1 = 90 / 2 rows")
        let warmConvLog = warmHome.appendingPathComponent(".gemini/antigravity/brain/conv-zcp/.system_generated/logs/transcript.jsonl")
        try Data(([complete70_10, zeroDone].joined(separator: "\n") + "\n").utf8).write(to: warmConvLog)
        let w2 = try await warmProvider.fetchUsage()
        try check((w2.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 10 && (w2.extra["overall.usageRows"]?.value as? Int) == 1, "§36 #1 warm read 2 retires checkpoint (= 10 / 1 row)")
        let wColdNoDB = try await coldLoad(from: warmHome, srcName: "home-s36-1-warm", dstName: "home-s36-1-warm-cold-nodb", copySQLite: false)
        try check((wColdNoDB.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 10 && (wColdNoDB.extra["overall.usageRows"]?.value as? Int) == 1, "§36 #1 warm cold-load without DB/JSONL = 10 / 1 row")
        let wColdWithDB = try await coldLoad(from: warmHome, srcName: "home-s36-1-warm", dstName: "home-s36-1-warm-cold-db", copySQLite: true)
        try check((wColdWithDB.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 10 && (wColdWithDB.extra["overall.usageRows"]?.value as? Int) == 1, "§36 #1 warm cold-load with SQLite DB keeps checkpoint retired (= 10 / 1 row)")

        // 2. Fresh home reading exact same final JSONL + SQLite -> must ALSO retire checkpoint (= 10 / 1 row)
        let freshHome = try seedHome("home-s36-1-fresh", rows: [complete70_10, zeroDone], withCheckpoint: true)
        let f1 = try await AntigravityCostProvider(homeDirectory: freshHome.path, timeZone: utc).fetchUsage()
        try check((f1.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 10 && (f1.extra["overall.usageRows"]?.value as? Int) == 1, "§36 #1 fresh single-pass positive->zero retires checkpoint (= 10 / 1 row)")
        let fColdNoDB = try await coldLoad(from: freshHome, srcName: "home-s36-1-fresh", dstName: "home-s36-1-fresh-cold-nodb", copySQLite: false)
        try check((fColdNoDB.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 10 && (fColdNoDB.extra["overall.usageRows"]?.value as? Int) == 1, "§36 #1 fresh cold-load without DB/JSONL = 10 / 1 row")
        let fColdWithDB = try await coldLoad(from: freshHome, srcName: "home-s36-1-fresh", dstName: "home-s36-1-fresh-cold-db", copySQLite: true)
        try check((fColdWithDB.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 10 && (fColdWithDB.extra["overall.usageRows"]?.value as? Int) == 1, "§36 #1 fresh cold-load with SQLite DB keeps checkpoint retired (= 10 / 1 row)")

        // 3. Warm provisional -> same-snapshot positive->zero also retires checkpoint cleanly (= 10 / 1 row)
        let warmProvHome = try seedHome("home-s36-1-warm-prov", rows: [partial25], withCheckpoint: false)
        let warmProvProvider = AntigravityCostProvider(homeDirectory: warmProvHome.path, timeZone: utc)
        _ = try await warmProvProvider.fetchUsage()
        let warmProvConvDir = warmProvHome.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        try FileManager.default.createDirectory(at: warmProvConvDir, withIntermediateDirectories: true)
        try createConversationDB(at: warmProvConvDir.appendingPathComponent("conv-zcp.db"), genRows: [], stepRows: [(9, 23, 3, cp100)], walMode: false)
        let warmProvLog = warmProvHome.appendingPathComponent(".gemini/antigravity/brain/conv-zcp/.system_generated/logs/transcript.jsonl")
        try Data(([complete70_10, zeroDone].joined(separator: "\n") + "\n").utf8).write(to: warmProvLog)
        let wp2 = try await warmProvProvider.fetchUsage()
        try check((wp2.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 10 && (wp2.extra["overall.usageRows"]?.value as? Int) == 1, "§36 #1 warm provisional -> positive->zero drops provisional and retires checkpoint (= 10 / 1 row)")

        // 4. Control A: zero-only + checkpoint 100 keeps checkpoint (110 / 2 rows)
        let zeroOnlyHome = try seedHome("home-s36-1-ctrl-zero", rows: [zeroDone], withCheckpoint: true)
        let cz = try await AntigravityCostProvider(homeDirectory: zeroOnlyHome.path, timeZone: utc).fetchUsage()
        try check((cz.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 110 && (cz.extra["overall.usageRows"]?.value as? Int) == 2, "§36 #1 control zero-only keeps checkpoint 100 (= 110 / 2 rows)")
        let czCold = try await coldLoad(from: zeroOnlyHome, srcName: "home-s36-1-ctrl-zero", dstName: "home-s36-1-ctrl-zero-cold", copySQLite: false)
        try check((czCold.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 110 && (czCold.extra["overall.usageRows"]?.value as? Int) == 2, "§36 #1 control zero-only cold-load = 110 / 2 rows")

        // 5. Control B: incomplete positive -> zero + checkpoint 100 keeps checkpoint (110 / 2 rows)
        let partialZeroHome = try seedHome("home-s36-1-ctrl-partial", rows: [partial25, zeroDone], withCheckpoint: true)
        let cpz = try await AntigravityCostProvider(homeDirectory: partialZeroHome.path, timeZone: utc).fetchUsage()
        try check((cpz.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 110 && (cpz.extra["overall.usageRows"]?.value as? Int) == 2, "§36 #1 control incomplete->zero keeps checkpoint 100 (= 110 / 2 rows)")
        let cpzCold = try await coldLoad(from: partialZeroHome, srcName: "home-s36-1-ctrl-partial", dstName: "home-s36-1-ctrl-partial-cold", copySQLite: false)
        try check((cpzCold.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 110 && (cpzCold.extra["overall.usageRows"]?.value as? Int) == 2, "§36 #1 control incomplete->zero cold-load = 110 / 2 rows")
    }

    // MARK: - 2c2a42. Fallback-Only Provisional Upgrades Causal Model Without Weakening Primary Authority (§36 #2)

    private static func testFallbackOnlyProvisionalUpgradesCausalModelWhilePrimaryAuthorityStaysProtected(root: URL) async throws {
        let now = Date()
        let utc = TimeZone(secondsFromGMT: 0)!
        let ts = Int(now.addingTimeInterval(-120).timeIntervalSince1970)
        let iso = ISO8601DateFormatter()
        let t0 = iso.string(from: now.addingTimeInterval(-240))
        let t1 = iso.string(from: now.addingTimeInterval(-180))
        let t2 = iso.string(from: Date(timeIntervalSince1970: TimeInterval(ts)))

        func modelTotals(_ usage: ProviderUsage) -> [String: Int] {
            let list = usage.extra["overall.models"]?.foundationValue as? [[String: Any]] ?? []
            var out: [String: Int] = [:]
            for item in list {
                if let name = item["model"] as? String, let tok = item["totalTokens"] as? Int {
                    out[name] = tok
                }
            }
            return out
        }

        let argonT0 = """
        {"type":"USER_INPUT","created_at":"\(t0)","content":"<USER_SETTINGS_CHANGE>changed setting `Model Selection` from None to Orchestrator (Argon)</USER_SETTINGS_CHANGE>"}
        """
        let neonT1 = """
        {"type":"USER_INPUT","created_at":"\(t1)","content":"<USER_SETTINGS_CHANGE>changed setting `Model Selection` from Orchestrator (Argon) to Gemini 4 Neon (XHigh)</USER_SETTINGS_CHANGE>"}
        """
        let partial25 = """
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(t2)","input_tokens":25}
        """
        let complete70_10 = """
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(t2)","input_tokens":70,"output_tokens":10,"cache_read_tokens":0}
        """
        let complete90_10 = """
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(t2)","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
        """

        // 1. Warm fallback-only: Argon(T0) + step 9(T2, input=25) -> Argon 25 / 1 row
        let warmHome = root.appendingPathComponent("home-s36-2-warm", isDirectory: true)
        let warmFullLog = warmHome.appendingPathComponent(".gemini/antigravity/brain/conv-fbp/.system_generated/logs/transcript_full.jsonl")
        let warmV4 = warmHome.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
        try FileManager.default.createDirectory(at: warmFullLog.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(([argonT0, partial25].joined(separator: "\n") + "\n").utf8).write(to: warmFullLog)
        let warmProvider = AntigravityCostProvider(homeDirectory: warmHome.path, timeZone: utc)
        let u1 = try await warmProvider.fetchUsage()
        try check((u1.extra["overall.usageRows"]?.value as? Int) == 1 && modelTotals(u1) == ["gemini-4-argon (Non-Proxy)": 25], "§36 #2 initial fallback-only provisional = Argon 25 / 1 row")
        let step1ArchiveSnapshot = try String(contentsOf: warmV4, encoding: .utf8)

        // Append Neon(T1) with T0 < T1 < T2 to fallback -> warm upgrades to Neon 25 / 1 row
        let finalFallbackPayload = [argonT0, partial25, neonT1].joined(separator: "\n") + "\n"
        try Data(finalFallbackPayload.utf8).write(to: warmFullLog)
        let u2 = try await warmProvider.fetchUsage()
        try check((u2.extra["overall.usageRows"]?.value as? Int) == 1 && modelTotals(u2) == ["gemini-4-neon (Non-Proxy)": 25], "§36 #2 warm fallback-only upgrades provisional to Neon 25 / 1 row")

        // Cold-load without DB/JSONL preserves Neon 25 / 1 row
        let coldNoLogHome = root.appendingPathComponent("home-s36-2-cold-nolog", isDirectory: true)
        let coldNoLogV4 = coldNoLogHome.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
        try FileManager.default.createDirectory(at: coldNoLogV4.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(try String(contentsOf: warmV4, encoding: .utf8).replacingOccurrences(of: "home-s36-2-warm", with: "home-s36-2-cold-nolog").utf8).write(to: coldNoLogV4)
        let uCold = try await AntigravityCostProvider(homeDirectory: coldNoLogHome.path, timeZone: utc).fetchUsage()
        try check((uCold.extra["overall.usageRows"]?.value as? Int) == 1 && modelTotals(uCold) == ["gemini-4-neon (Non-Proxy)": 25], "§36 #2 cold-load without DB/JSONL preserves Neon 25 / 1 row")

        // Fresh home reading exact same final fallback matches Neon 25 / 1 row
        let freshHome = root.appendingPathComponent("home-s36-2-fresh", isDirectory: true)
        let freshFullLog = freshHome.appendingPathComponent(".gemini/antigravity/brain/conv-fbp/.system_generated/logs/transcript_full.jsonl")
        try FileManager.default.createDirectory(at: freshFullLog.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(finalFallbackPayload.utf8).write(to: freshFullLog)
        let uFresh = try await AntigravityCostProvider(homeDirectory: freshHome.path, timeZone: utc).fetchUsage()
        try check((uFresh.extra["overall.usageRows"]?.value as? Int) == 1 && modelTotals(uFresh) == ["gemini-4-neon (Non-Proxy)": 25], "§36 #2 fresh home on same fallback matches Neon 25 / 1 row")

        // Cold restart between step 1 and step 2 (load Step-1 archive + Step-2 fallback on disk) -> also upgrades to Neon 25 / 1 row
        let restartHome = root.appendingPathComponent("home-s36-2-restart", isDirectory: true)
        let restartV4 = restartHome.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
        let restartFullLog = restartHome.appendingPathComponent(".gemini/antigravity/brain/conv-fbp/.system_generated/logs/transcript_full.jsonl")
        try FileManager.default.createDirectory(at: restartV4.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: restartFullLog.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(step1ArchiveSnapshot.replacingOccurrences(of: "home-s36-2-warm", with: "home-s36-2-restart").utf8).write(to: restartV4)
        try Data(finalFallbackPayload.utf8).write(to: restartFullLog)
        let uRestart = try await AntigravityCostProvider(homeDirectory: restartHome.path, timeZone: utc).fetchUsage()
        try check((uRestart.extra["overall.usageRows"]?.value as? Int) == 1 && modelTotals(uRestart) == ["gemini-4-neon (Non-Proxy)": 25], "§36 #2 cold-restart from Step-1 archive preserves fallback provisional ownership and upgrades to Neon 25")

        // Guard 1: late SQLite checkpoint 100 supersedes fallback-upgraded provisional 25 -> 100
        let cp100 = encodeCheckpointStepMeta(createdSeconds: ts, modelEnum: 1535, inTok: 90, outTok: 10, cacheTok: 0, useFallback28: false)
        let warmConvDir = warmHome.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        try FileManager.default.createDirectory(at: warmConvDir, withIntermediateDirectories: true)
        try createConversationDB(at: warmConvDir.appendingPathComponent("conv-fbp.db"), genRows: [], stepRows: [(9, 23, 3, cp100)], walMode: false)
        let uCP = try await warmProvider.fetchUsage()
        try check((uCP.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 100, "§36 #2 guard late SQLite checkpoint 100 supersedes fallback provisional 25 (= 100)")

        // Guard 2: primary-confirmed complete entry stays protected against stale/newer fallback markers & counters
        let priCompHome = root.appendingPathComponent("home-s36-2-pri-comp", isDirectory: true)
        let priCompLog = priCompHome.appendingPathComponent(".gemini/antigravity/brain/conv-pric/.system_generated/logs/transcript.jsonl")
        let priCompFull = priCompHome.appendingPathComponent(".gemini/antigravity/brain/conv-pric/.system_generated/logs/transcript_full.jsonl")
        try FileManager.default.createDirectory(at: priCompLog.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(([argonT0, complete90_10].joined(separator: "\n") + "\n").utf8).write(to: priCompLog)
        try Data(([argonT0, neonT1, partial25].joined(separator: "\n") + "\n").utf8).write(to: priCompFull)
        let priCompProvider = AntigravityCostProvider(homeDirectory: priCompHome.path, timeZone: utc)
        _ = try await priCompProvider.fetchUsage()
        try FileManager.default.removeItem(at: priCompLog)
        let uPriPartialFb = try await priCompProvider.fetchUsage()
        try check((uPriPartialFb.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 100 && modelTotals(uPriPartialFb) == ["gemini-4-argon (Non-Proxy)": 100], "§36 #2 guard fallback partial + Neon(T1) cannot overwrite primary-confirmed Argon 100")
        try Data(([argonT0, neonT1, complete70_10].joined(separator: "\n") + "\n").utf8).write(to: priCompFull)
        let uPriCompleteFb = try await priCompProvider.fetchUsage()
        try check((uPriCompleteFb.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 100 && modelTotals(uPriCompleteFb) == ["gemini-4-argon (Non-Proxy)": 100], "§36 #2 guard fallback complete + Neon(T1) cannot overwrite primary-confirmed Argon 100")

        // Guard 3: primary-created provisional entry does NOT allow subsequent fallback-only refresh to override its model
        let priProvHome = root.appendingPathComponent("home-s36-2-pri-prov", isDirectory: true)
        let priProvLog = priProvHome.appendingPathComponent(".gemini/antigravity/brain/conv-prip/.system_generated/logs/transcript.jsonl")
        let priProvFull = priProvHome.appendingPathComponent(".gemini/antigravity/brain/conv-prip/.system_generated/logs/transcript_full.jsonl")
        try FileManager.default.createDirectory(at: priProvLog.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(([argonT0, partial25].joined(separator: "\n") + "\n").utf8).write(to: priProvLog)
        let priProvProvider = AntigravityCostProvider(homeDirectory: priProvHome.path, timeZone: utc)
        _ = try await priProvProvider.fetchUsage()
        try FileManager.default.removeItem(at: priProvLog)
        try Data(([argonT0, neonT1, partial25].joined(separator: "\n") + "\n").utf8).write(to: priProvFull)
        let uPriProv = try await priProvProvider.fetchUsage()
        try check((uPriProv.extra["overall.usageRows"]?.value as? Int) == 1 && modelTotals(uPriProv) == ["gemini-4-argon (Non-Proxy)": 25], "§36 #2 guard fallback cannot modify provisional entry created by primary")
    }

    // MARK: - 2c2a43. Known-ID Legacy Archive Reconciles Same-Snapshot Positive -> Zero (§38 #1)

    private static func testLegacyKnownStepArchiveReconcilesSameSnapshotPositiveThenZero(root: URL) async throws {
        let now = Date()
        let utc = TimeZone(secondsFromGMT: 0)!
        let calUTC = { () -> Calendar in
            var c = Calendar(identifier: .gregorian)
            c.timeZone = utc
            return c
        }()
        // Anchor timestamps in the middle of UTC day (~12:00Z) so single-day legacy match is unambiguous.
        let noon = calUTC.date(bySettingHour: 12, minute: 0, second: 0, of: now.addingTimeInterval(-3600)) ?? now.addingTimeInterval(-3600)
        let turnDate = noon
        let watermarkDate = noon.addingTimeInterval(60)
        let postDate = noon.addingTimeInterval(120)
        let iso = ISO8601DateFormatter()
        let tTurnStr = iso.string(from: turnDate)
        let tWatermarkStr = iso.string(from: watermarkDate)
        let tPostStr = iso.string(from: postDate)
        let dayFmt = DateFormatter()
        dayFmt.calendar = calUTC
        dayFmt.timeZone = utc
        dayFmt.dateFormat = "yyyy-MM-dd"
        let dayKey = dayFmt.string(from: turnDate)

        let turnTs = Int(turnDate.timeIntervalSince1970)
        let postTs = Int(postDate.timeIntervalSince1970)
        let cp100Pre = encodeCheckpointStepMeta(createdSeconds: turnTs, modelEnum: 1535, inTok: 90, outTok: 10, cacheTok: 0, useFallback28: false)
        let cp100Post = encodeCheckpointStepMeta(createdSeconds: postTs, modelEnum: 1535, inTok: 90, outTok: 10, cacheTok: 0, useFallback28: false)

        let argonModel = "gemini-4-argon (Non-Proxy)"
        let neonModel = "gemini-4-neon (Non-Proxy)"

        func makeBucket(rows: Int, inTok: Int, outTok: Int, model: String) -> String {
            let total = inTok + outTok
            return """
            {"usageRows":\(rows),"totalTokens":\(total),"estimatedCostUsd":0,"models":{"\(model)":{"model":"\(model)","totalTokens":\(total),"inputTokens":\(inTok),"outputTokens":\(outTok),"cacheReadTokens":0,"cacheCreateTokens":0,"estimatedCostUsd":0}}}
            """
        }

        let baseBucketJSON = makeBucket(rows: 1, inTok: 8, outTok: 2, model: neonModel)
        let step9BucketJSON = makeBucket(rows: 1, inTok: 70, outTok: 10, model: argonModel)
        let total90BucketJSON = """
        {"usageRows":2,"totalTokens":90,"estimatedCostUsd":0,"models":{"\(neonModel)":{"model":"\(neonModel)","totalTokens":10,"inputTokens":8,"outputTokens":2,"cacheReadTokens":0,"cacheCreateTokens":0,"estimatedCostUsd":0},"\(argonModel)":{"model":"\(argonModel)","totalTokens":80,"inputTokens":70,"outputTokens":10,"cacheReadTokens":0,"cacheCreateTokens":0,"estimatedCostUsd":0}}}
        """

        let baseRow = """
        {"type":"PLANNER_RESPONSE","step_index":99,"status":"DONE","created_at":"\(tTurnStr)","input_tokens":8,"output_tokens":2,"cache_read_tokens":0}
        """
        let complete70_10 = """
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tTurnStr)","input_tokens":70,"output_tokens":10,"cache_read_tokens":0}
        """
        let partial25 = """
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tTurnStr)","input_tokens":25}
        """
        let zeroDone = """
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tTurnStr)","input_tokens":0,"output_tokens":0,"cache_read_tokens":0}
        """
        let postComplete70_10 = """
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tPostStr)","input_tokens":70,"output_tokens":10,"cache_read_tokens":0}
        """
        let postZeroDone = """
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tPostStr)","input_tokens":0,"output_tokens":0,"cache_read_tokens":0}
        """

        enum LegacyFormat {
            case acceptedStepIndices
            case plainNumericStepKey
            case opaqueUnabsorbed
        }

        @discardableResult
        func seedLegacyHome(
            _ name: String,
            format: LegacyFormat,
            rows: [String],
            checkpointMeta: Data? = cp100Pre
        ) throws -> URL {
            let home = root.appendingPathComponent(name, isDirectory: true)
            let baseLog = home.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
            let legLog = home.appendingPathComponent(".gemini/antigravity/brain/conv-leg/.system_generated/logs/transcript.jsonl")
            try FileManager.default.createDirectory(at: baseLog.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: legLog.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data((baseRow + "\n").utf8).write(to: baseLog)
            try Data((rows.joined(separator: "\n") + "\n").utf8).write(to: legLog)

            if let checkpointMeta {
                let convDir = home.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
                try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)
                try createConversationDB(at: convDir.appendingPathComponent("conv-leg.db"), genRows: [], stepRows: [(9, 23, 3, checkpointMeta)], walMode: false)
            }

            let v4URL = home.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
            try FileManager.default.createDirectory(at: v4URL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let archiveJSON: String
            switch format {
            case .acceptedStepIndices:
                archiveJSON = """
                {"version":4,"updatedAt":"\(tWatermarkStr)","fullHistoryImportedAt":"\(tWatermarkStr)","days":{"\(dayKey)":\(total90BucketJSON)},"fileDays":{"\(baseLog.path)":{"\(dayKey)":\(baseBucketJSON)},"\(legLog.path)":{"\(dayKey)":\(step9BucketJSON)}},"acceptedTranscriptStepIndices":{"desktop:conv-base":[99],"desktop:conv-leg":[9]}}
                """
            case .plainNumericStepKey:
                archiveJSON = """
                {"version":4,"updatedAt":"\(tWatermarkStr)","fullHistoryImportedAt":"\(tWatermarkStr)","days":{"\(dayKey)":\(total90BucketJSON)},"fileDays":{"\(baseLog.path)":{"\(dayKey)":\(baseBucketJSON)},"\(legLog.path)":{"\(dayKey)":\(step9BucketJSON)}},"transcriptSteps":{"desktop:conv-base":{"99@\(turnTs * 1000)":{"\(dayKey)":\(baseBucketJSON)}},"desktop:conv-leg":{"9":{"\(dayKey)":\(step9BucketJSON)}}},"legacyCheckpointWatermarkAt":"\(tWatermarkStr)"}
                """
            case .opaqueUnabsorbed:
                archiveJSON = """
                {"version":4,"updatedAt":"\(tWatermarkStr)","fullHistoryImportedAt":"\(tWatermarkStr)","days":{"\(dayKey)":\(total90BucketJSON)},"fileDays":{"\(baseLog.path)":{"\(dayKey)":\(baseBucketJSON)},"\(legLog.path)":{"\(dayKey)":\(step9BucketJSON)}}}
                """
            }
            try Data(archiveJSON.utf8).write(to: v4URL)
            return home
        }

        func coldLoad(from srcHome: URL, srcName: String, dstName: String, copySQLite: Bool) async throws -> ProviderUsage {
            let dstHome = root.appendingPathComponent(dstName, isDirectory: true)
            let srcV4 = srcHome.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
            let dstV4 = dstHome.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
            try FileManager.default.createDirectory(at: dstV4.deletingLastPathComponent(), withIntermediateDirectories: true)
            let archiveText = try String(contentsOf: srcV4, encoding: .utf8).replacingOccurrences(of: srcName, with: dstName)
            try Data(archiveText.utf8).write(to: dstV4)
            if copySQLite {
                let dstConvDir = dstHome.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
                try FileManager.default.createDirectory(at: dstConvDir, withIntermediateDirectories: true)
                try createConversationDB(at: dstConvDir.appendingPathComponent("conv-leg.db"), genRows: [], stepRows: [(9, 23, 3, cp100Pre)], walMode: false)
            }
            return try await AntigravityCostProvider(homeDirectory: dstHome.path, timeZone: utc).fetchUsage()
        }

        for (label, format) in [("FormatA-acceptedIDs", LegacyFormat.acceptedStepIndices), ("FormatB-plainKey", LegacyFormat.plainNumericStepKey)] {
            // 1. Two-refresh control: read DONE 70/10/0 (90 / 2 rows) -> append DONE 0/0/0 (10 / 1 row)
            let twoStepHome = try seedLegacyHome("home-s38-\(label)-twostep", format: format, rows: [complete70_10])
            let twoStepProv = AntigravityCostProvider(homeDirectory: twoStepHome.path, timeZone: utc)
            let t1 = try await twoStepProv.fetchUsage()
            try check((t1.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 90 && (t1.extra["overall.usageRows"]?.value as? Int) == 2, "§38 #1 \(label) two-step read 1 = 90 / 2 rows")
            let twoStepLog = twoStepHome.appendingPathComponent(".gemini/antigravity/brain/conv-leg/.system_generated/logs/transcript.jsonl")
            try Data(([complete70_10, zeroDone].joined(separator: "\n") + "\n").utf8).write(to: twoStepLog)
            let t2 = try await twoStepProv.fetchUsage()
            try check((t2.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 10 && (t2.extra["overall.usageRows"]?.value as? Int) == 1, "§38 #1 \(label) two-step read 2 = 10 / 1 row")

            // 2. Direct single-pass upgrade onto DONE 70/10/0 -> DONE 0/0/0 + checkpoint 100
            let directHome = try seedLegacyHome("home-s38-\(label)-direct", format: format, rows: [complete70_10, zeroDone])
            let directProv = AntigravityCostProvider(homeDirectory: directHome.path, timeZone: utc)
            let d1 = try await directProv.fetchUsage()
            try check((d1.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 10 && (d1.extra["overall.usageRows"]?.value as? Int) == 1, "§38 #1 \(label) direct upgrade subtracts legacy 80 and retires CP (= 10 / 1 row)")
            let d2 = try await directProv.fetchUsage()
            try check((d2.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 10 && (d2.extra["overall.usageRows"]?.value as? Int) == 1, "§38 #1 \(label) direct upgrade repeat refresh stays 10 / 1 row")
            let dColdNoDB = try await coldLoad(from: directHome, srcName: "home-s38-\(label)-direct", dstName: "home-s38-\(label)-cold-nodb", copySQLite: false)
            try check((dColdNoDB.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 10 && (dColdNoDB.extra["overall.usageRows"]?.value as? Int) == 1, "§38 #1 \(label) cold-load without DB/JSONL = 10 / 1 row")
            let dColdDB = try await coldLoad(from: directHome, srcName: "home-s38-\(label)-direct", dstName: "home-s38-\(label)-cold-db", copySQLite: true)
            try check((dColdDB.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 10 && (dColdDB.extra["overall.usageRows"]?.value as? Int) == 1, "§38 #1 \(label) cold-load with SQLite DB keeps 10 / 1 row")

            // 3. Control: zero-only keeps legacy 80 (= 90 / 2 rows)
            let zeroOnlyHome = try seedLegacyHome("home-s38-\(label)-zero-only", format: format, rows: [zeroDone])
            let uZeroOnly = try await AntigravityCostProvider(homeDirectory: zeroOnlyHome.path, timeZone: utc).fetchUsage()
            try check((uZeroOnly.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 90 && (uZeroOnly.extra["overall.usageRows"]?.value as? Int) == 2, "§38 #1 \(label) control zero-only keeps legacy 80 (= 90 / 2 rows)")

            // 4. Control: incomplete 25 -> DONE 0/0/0 keeps legacy 80 (= 90 / 2 rows)
            let partialZeroHome = try seedLegacyHome("home-s38-\(label)-partial-zero", format: format, rows: [partial25, zeroDone])
            let uPartialZero = try await AntigravityCostProvider(homeDirectory: partialZeroHome.path, timeZone: utc).fetchUsage()
            try check((uPartialZero.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 90 && (uPartialZero.extra["overall.usageRows"]?.value as? Int) == 2, "§38 #1 \(label) control incomplete->zero keeps legacy 80 (= 90 / 2 rows)")
        }

        // 5. Control: post-watermark distinct-timestamp retry (9@T_post > watermark) positive->zero preserves pre-watermark legacy 80 while retiring post-watermark checkpoint
        let postHome = try seedLegacyHome("home-s38-post-watermark", format: .plainNumericStepKey, rows: [postComplete70_10, postZeroDone], checkpointMeta: cp100Post)
        let uPost = try await AntigravityCostProvider(homeDirectory: postHome.path, timeZone: utc).fetchUsage()
        try check((uPost.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 90 && (uPost.extra["overall.usageRows"]?.value as? Int) == 2, "§38 #1 control post-watermark retry preserves pre-watermark legacy 80 and retires CP (= 90 / 2 rows)")

        // 6. Control (§22 opaque policy preserved): opaque archive without step IDs keeps 80 (does not guess-subtract)
        let opaqueHome = try seedLegacyHome("home-s38-opaque", format: .opaqueUnabsorbed, rows: [complete70_10, zeroDone], checkpointMeta: nil)
        let uOpaque = try await AntigravityCostProvider(homeDirectory: opaqueHome.path, timeZone: utc).fetchUsage()
        try check((uOpaque.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 90 && (uOpaque.extra["overall.usageRows"]?.value as? Int) == 2, "§38 #1 control opaque archive preserves §22 policy (= 90 / 2 rows)")
    }

    // MARK: - 2c2a44. Shared Legacy Day Preserves Unrelated Purged Turn on Repaired Positive -> Zero (§40 #1)

    private static func testSharedLegacyDayPreservesUnrelatedStepWhenRepairedStepZeros(root: URL) async throws {
        let now = Date()
        let utc = TimeZone(secondsFromGMT: 0)!
        var calUTC = Calendar(identifier: .gregorian)
        calUTC.timeZone = utc
        let noon = calUTC.date(bySettingHour: 12, minute: 0, second: 0, of: now.addingTimeInterval(-3600)) ?? now.addingTimeInterval(-3600)
        let turnDate = noon
        let watermarkDate = noon.addingTimeInterval(60)
        let iso = ISO8601DateFormatter()
        let tTurnStr = iso.string(from: turnDate)
        let tWatermarkStr = iso.string(from: watermarkDate)
        let dayFmt = DateFormatter()
        dayFmt.calendar = calUTC
        dayFmt.timeZone = utc
        dayFmt.dateFormat = "yyyy-MM-dd"
        let dayKey = dayFmt.string(from: turnDate)

        let turnTs = Int(turnDate.timeIntervalSince1970)
        let cp100 = encodeCheckpointStepMeta(createdSeconds: turnTs, modelEnum: 1535, inTok: 90, outTok: 10, cacheTok: 0, useFallback28: false)

        let argonModel = "gemini-4-argon (Non-Proxy)"
        let neonModel = "gemini-4-neon (Non-Proxy)"

        let baseBucketJSON = """
        {"usageRows":1,"totalTokens":10,"estimatedCostUsd":0,"models":{"\(neonModel)":{"model":"\(neonModel)","totalTokens":10,"inputTokens":8,"outputTokens":2,"cacheReadTokens":0,"cacheCreateTokens":0,"estimatedCostUsd":0}}}
        """
        let convSharedBucketJSON = """
        {"usageRows":2,"totalTokens":120,"estimatedCostUsd":0,"models":{"\(argonModel)":{"model":"\(argonModel)","totalTokens":120,"inputTokens":100,"outputTokens":20,"cacheReadTokens":0,"cacheCreateTokens":0,"estimatedCostUsd":0}}}
        """
        let total130BucketJSON = """
        {"usageRows":3,"totalTokens":130,"estimatedCostUsd":0,"models":{"\(neonModel)":{"model":"\(neonModel)","totalTokens":10,"inputTokens":8,"outputTokens":2,"cacheReadTokens":0,"cacheCreateTokens":0,"estimatedCostUsd":0},"\(argonModel)":{"model":"\(argonModel)","totalTokens":120,"inputTokens":100,"outputTokens":20,"cacheReadTokens":0,"cacheCreateTokens":0,"estimatedCostUsd":0}}}
        """

        let tMarkerStr = iso.string(from: turnDate.addingTimeInterval(-60))
        let baseRow = """
        {"type":"PLANNER_RESPONSE","step_index":99,"status":"DONE","created_at":"\(tTurnStr)","input_tokens":8,"output_tokens":2,"cache_read_tokens":0}
        """
        let argonMarker = """
        {"type":"USER_INPUT","created_at":"\(tMarkerStr)","content":"<USER_SETTINGS_CHANGE>changed setting `Model Selection` from None to Orchestrator (Argon)</USER_SETTINGS_CHANGE>"}
        """
        let step9_80 = """
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tTurnStr)","input_tokens":70,"output_tokens":10,"cache_read_tokens":0}
        """
        let step9_120 = """
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tTurnStr)","input_tokens":100,"output_tokens":20,"cache_read_tokens":0}
        """
        let step9_0 = """
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tTurnStr)","input_tokens":0,"output_tokens":0,"cache_read_tokens":0}
        """

        @discardableResult
        func seedSharedLegacyHome(_ name: String, rows: [String]) throws -> URL {
            let home = root.appendingPathComponent(name, isDirectory: true)
            let baseLog = home.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
            let legLog = home.appendingPathComponent(".gemini/antigravity/brain/conv-leg/.system_generated/logs/transcript.jsonl")
            try FileManager.default.createDirectory(at: baseLog.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: legLog.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data((baseRow + "\n").utf8).write(to: baseLog)
            try Data(([argonMarker] + rows).joined(separator: "\n").appending("\n").utf8).write(to: legLog)

            let convDir = home.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
            try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)
            try createConversationDB(at: convDir.appendingPathComponent("conv-leg.db"), genRows: [], stepRows: [(9, 23, 3, cp100)], walMode: false)

            let v4URL = home.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
            try FileManager.default.createDirectory(at: v4URL.deletingLastPathComponent(), withIntermediateDirectories: true)
            // Shared Round-4 day bucket: conv-base step 99 (10 / 1 row) + conv-leg [step 9 (80) + step 10 (40) = 120 / 2 rows], total 130 / 3 rows; step 10 purged from JSONL.
            let archiveJSON = """
            {"version":4,"updatedAt":"\(tWatermarkStr)","fullHistoryImportedAt":"\(tWatermarkStr)","days":{"\(dayKey)":\(total130BucketJSON)},"fileDays":{"\(baseLog.path)":{"\(dayKey)":\(baseBucketJSON)},"\(legLog.path)":{"\(dayKey)":\(convSharedBucketJSON)}},"acceptedTranscriptStepIndices":{"desktop:conv-base":[99],"desktop:conv-leg":[9,10]}}
            """
            try Data(archiveJSON.utf8).write(to: v4URL)
            return home
        }

        func coldLoad(from srcHome: URL, srcName: String, dstName: String, copySQLite: Bool) async throws -> ProviderUsage {
            let dstHome = root.appendingPathComponent(dstName, isDirectory: true)
            let srcV4 = srcHome.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
            let dstV4 = dstHome.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
            try FileManager.default.createDirectory(at: dstV4.deletingLastPathComponent(), withIntermediateDirectories: true)
            let archiveText = try String(contentsOf: srcV4, encoding: .utf8).replacingOccurrences(of: srcName, with: dstName)
            try Data(archiveText.utf8).write(to: dstV4)
            if copySQLite {
                let dstConvDir = dstHome.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
                try FileManager.default.createDirectory(at: dstConvDir, withIntermediateDirectories: true)
                try createConversationDB(at: dstConvDir.appendingPathComponent("conv-leg.db"), genRows: [], stepRows: [(9, 23, 3, cp100)], walMode: false)
            }
            return try await AntigravityCostProvider(homeDirectory: dstHome.path, timeZone: utc).fetchUsage()
        }

        // 1. Staged 3-read control: 80 (130 / 3) -> 120 (170 / 3) -> 0 (50 / 2, keeping baseline 10 + step 10 = 40)
        let stagedHome = try seedSharedLegacyHome("home-s40-staged", rows: [step9_80])
        let stagedProv = AntigravityCostProvider(homeDirectory: stagedHome.path, timeZone: utc)
        let s1 = try await stagedProv.fetchUsage()
        try check((s1.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 130 && (s1.extra["overall.usageRows"]?.value as? Int) == 3, "§40 #1 staged read 1 (80) = 130 / 3 rows")
        let stagedLog = stagedHome.appendingPathComponent(".gemini/antigravity/brain/conv-leg/.system_generated/logs/transcript.jsonl")
        try Data(([argonMarker, step9_80, step9_120].joined(separator: "\n") + "\n").utf8).write(to: stagedLog)
        let s2 = try await stagedProv.fetchUsage()
        try check((s2.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 170 && (s2.extra["overall.usageRows"]?.value as? Int) == 3, "§40 #1 staged read 2 (80->120) = 170 / 3 rows")
        try Data(([argonMarker, step9_80, step9_120, step9_0].joined(separator: "\n") + "\n").utf8).write(to: stagedLog)
        let s3 = try await stagedProv.fetchUsage()
        try check((s3.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 50 && (s3.extra["overall.usageRows"]?.value as? Int) == 2, "§40 #1 staged read 3 (80->120->0) = 50 / 2 rows")

        // 2. Direct single-pass: 80 -> 120 -> 0 + checkpoint 100 -> must preserve step 10 (40) = 50 / 2 rows
        let directHome = try seedSharedLegacyHome("home-s40-direct", rows: [step9_80, step9_120, step9_0])
        let directProv = AntigravityCostProvider(homeDirectory: directHome.path, timeZone: utc)
        let d1 = try await directProv.fetchUsage()
        try check((d1.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 50 && (d1.extra["overall.usageRows"]?.value as? Int) == 2, "§40 #1 direct 80->120->0 preserves step 10 (= 50 / 2 rows)")
        let d2 = try await directProv.fetchUsage()
        try check((d2.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 50 && (d2.extra["overall.usageRows"]?.value as? Int) == 2, "§40 #1 direct repeat refresh stays 50 / 2 rows")
        let dColdNoDB = try await coldLoad(from: directHome, srcName: "home-s40-direct", dstName: "home-s40-cold-nodb", copySQLite: false)
        try check((dColdNoDB.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 50 && (dColdNoDB.extra["overall.usageRows"]?.value as? Int) == 2, "§40 #1 cold-load without DB/JSONL keeps 50 / 2 rows")
        let dColdDB = try await coldLoad(from: directHome, srcName: "home-s40-direct", dstName: "home-s40-cold-db", copySQLite: true)
        try check((dColdDB.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 50 && (dColdDB.extra["overall.usageRows"]?.value as? Int) == 2, "§40 #1 cold-load with SQLite DB keeps 50 / 2 rows")

        // 3. Control A: 80 -> 0 on same shared seed -> 50 / 2 rows
        let c80ZeroHome = try seedSharedLegacyHome("home-s40-ctrl-80-0", rows: [step9_80, step9_0])
        let u80Zero = try await AntigravityCostProvider(homeDirectory: c80ZeroHome.path, timeZone: utc).fetchUsage()
        try check((u80Zero.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 50 && (u80Zero.extra["overall.usageRows"]?.value as? Int) == 2, "§40 #1 control 80->0 keeps step 10 (= 50 / 2 rows)")

        // 4. Control B: upward repair 80 -> 120 (without zero) preserves step 10 (170 / 3 rows), then appending 0 settles at 50 / 2 rows
        let upHome = try seedSharedLegacyHome("home-s40-ctrl-up", rows: [step9_80, step9_120])
        let upProv = AntigravityCostProvider(homeDirectory: upHome.path, timeZone: utc)
        let uUp1 = try await upProv.fetchUsage()
        try check((uUp1.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 170 && (uUp1.extra["overall.usageRows"]?.value as? Int) == 3, "§40 #1 control direct 80->120 preserves step 10 (= 170 / 3 rows)")
        let upLog = upHome.appendingPathComponent(".gemini/antigravity/brain/conv-leg/.system_generated/logs/transcript.jsonl")
        try Data(([argonMarker, step9_80, step9_120, step9_0].joined(separator: "\n") + "\n").utf8).write(to: upLog)
        let uUp2 = try await upProv.fetchUsage()
        try check((uUp2.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 50 && (uUp2.extra["overall.usageRows"]?.value as? Int) == 2, "§40 #1 control 80->120 then 0 settles at 50 / 2 rows")

        // 5. Control C: downward repair 120 -> 80 -> 0 keeps step 10 (= 50 / 2 rows)
        let downHome = try seedSharedLegacyHome("home-s40-ctrl-down", rows: [step9_120, step9_80, step9_0])
        let uDown = try await AntigravityCostProvider(homeDirectory: downHome.path, timeZone: utc).fetchUsage()
        try check((uDown.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 50 && (uDown.extra["overall.usageRows"]?.value as? Int) == 2, "§40 #1 control downward 120->80->0 preserves step 10 (= 50 / 2 rows)")

        // 6. Control D: unprovable 120 -> 0 (only 120 seen, would over-subtract 120 from 120 / 2 rows wiping step 10) preserves baseMap (130 / 3) and retires CP
        let unprovableHome = try seedSharedLegacyHome("home-s40-ctrl-unprovable", rows: [step9_120, step9_0])
        let unprovableProv = AntigravityCostProvider(homeDirectory: unprovableHome.path, timeZone: utc)
        let uUnp1 = try await unprovableProv.fetchUsage()
        try check((uUnp1.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 130 && (uUnp1.extra["overall.usageRows"]?.value as? Int) == 3, "§40 #1 control unprovable 120->0 preserves shared base and retires CP (= 130 / 3 rows)")
        let uUnp2 = try await unprovableProv.fetchUsage()
        try check((uUnp2.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 130 && (uUnp2.extra["overall.usageRows"]?.value as? Int) == 3, "§40 #1 control unprovable refresh stays 130 / 3 rows")
        let uUnpCold = try await coldLoad(from: unprovableHome, srcName: "home-s40-ctrl-unprovable", dstName: "home-s40-unp-cold", copySQLite: true)
        try check((uUnpCold.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 130 && (uUnpCold.extra["overall.usageRows"]?.value as? Int) == 3, "§40 #1 control unprovable cold-load with DB keeps 130 / 3 rows")
    }

    // MARK: - 2c2a45. Dedicated Legacy Key Downward Repair Transfers Without Residual (§42 #1)

    private static func testDedicatedLegacyStepDownwardRepairTransfersWithoutResidual(root: URL) async throws {
        let now = Date()
        let utc = TimeZone(secondsFromGMT: 0)!
        var calUTC = Calendar(identifier: .gregorian)
        calUTC.timeZone = utc
        let noon = calUTC.date(bySettingHour: 12, minute: 0, second: 0, of: now.addingTimeInterval(-3600)) ?? now.addingTimeInterval(-3600)
        let turnDate = noon
        let watermarkDate = noon.addingTimeInterval(60)
        let iso = ISO8601DateFormatter()
        let tMarkerStr = iso.string(from: turnDate.addingTimeInterval(-60))
        let tTurnStr = iso.string(from: turnDate)
        let tWatermarkStr = iso.string(from: watermarkDate)
        let dayFmt = DateFormatter()
        dayFmt.calendar = calUTC
        dayFmt.timeZone = utc
        dayFmt.dateFormat = "yyyy-MM-dd"
        let dayKey = dayFmt.string(from: turnDate)

        let turnTs = Int(turnDate.timeIntervalSince1970)
        let cp100 = encodeCheckpointStepMeta(createdSeconds: turnTs, modelEnum: 1535, inTok: 90, outTok: 10, cacheTok: 0, useFallback28: false)

        let flashModel = "gemini-3.8-flash (Non-Proxy)"
        let argonModel = "gemini-4-argon (Non-Proxy)"
        let neonModel = "gemini-4-neon (Non-Proxy)"

        func modelTotals(_ usage: ProviderUsage) -> [String: Int] {
            let list = usage.extra["overall.models"]?.foundationValue as? [[String: Any]] ?? []
            var out: [String: Int] = [:]
            for item in list {
                if let name = item["model"] as? String, let tok = item["totalTokens"] as? Int {
                    out[name] = tok
                }
            }
            return out
        }

        func makeSingleBucket(rows: Int, inTok: Int, outTok: Int, model: String) -> String {
            let total = inTok + outTok
            return """
            {"usageRows":\(rows),"totalTokens":\(total),"estimatedCostUsd":0,"models":{"\(model)":{"model":"\(model)","totalTokens":\(total),"inputTokens":\(inTok),"outputTokens":\(outTok),"cacheReadTokens":0,"cacheCreateTokens":0,"estimatedCostUsd":0}}}
            """
        }

        let baseBucketJSON = makeSingleBucket(rows: 1, inTok: 8, outTok: 2, model: flashModel)
        let step9BucketJSON = makeSingleBucket(rows: 1, inTok: 70, outTok: 10, model: argonModel)
        let step9MultiRowJSON = makeSingleBucket(rows: 2, inTok: 100, outTok: 20, model: argonModel)
        let step10BucketJSON = makeSingleBucket(rows: 1, inTok: 30, outTok: 10, model: neonModel)

        let baseRow = """
        {"type":"PLANNER_RESPONSE","step_index":99,"status":"DONE","created_at":"\(tTurnStr)","input_tokens":8,"output_tokens":2,"cache_read_tokens":0}
        """
        let argonMarker = """
        {"type":"USER_INPUT","created_at":"\(tMarkerStr)","content":"<USER_SETTINGS_CHANGE>changed setting `Model Selection` from None to Orchestrator (Argon)</USER_SETTINGS_CHANGE>"}
        """
        let step9_80 = """
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tTurnStr)","input_tokens":70,"output_tokens":10,"cache_read_tokens":0}
        """
        let step9_40 = """
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tTurnStr)","input_tokens":30,"output_tokens":10,"cache_read_tokens":0}
        """
        let step9_0 = """
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tTurnStr)","input_tokens":0,"output_tokens":0,"cache_read_tokens":0}
        """
        let step9_partial25 = """
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tTurnStr)","input_tokens":25}
        """

        @discardableResult
        func seedDedicatedHome(_ name: String, rows: [String], multiTurnStep9: Bool = false) throws -> URL {
            let home = root.appendingPathComponent(name, isDirectory: true)
            let baseLog = home.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
            let legLog = home.appendingPathComponent(".gemini/antigravity/brain/conv-leg/.system_generated/logs/transcript.jsonl")
            try FileManager.default.createDirectory(at: baseLog.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: legLog.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data((baseRow + "\n").utf8).write(to: baseLog)
            try Data(([argonMarker] + rows).joined(separator: "\n").appending("\n").utf8).write(to: legLog)

            let convDir = home.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
            try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)
            try createConversationDB(at: convDir.appendingPathComponent("conv-leg.db"), genRows: [], stepRows: [(9, 23, 3, cp100)], walMode: false)

            let convLegDayJSON: String
            let totalDayJSON: String
            let step9JSON: String
            if multiTurnStep9 {
                step9JSON = step9MultiRowJSON
                convLegDayJSON = """
                {"usageRows":3,"totalTokens":160,"estimatedCostUsd":0,"models":{"\(argonModel)":{"model":"\(argonModel)","totalTokens":120,"inputTokens":100,"outputTokens":20,"cacheReadTokens":0,"cacheCreateTokens":0,"estimatedCostUsd":0},"\(neonModel)":{"model":"\(neonModel)","totalTokens":40,"inputTokens":30,"outputTokens":10,"cacheReadTokens":0,"cacheCreateTokens":0,"estimatedCostUsd":0}}}
                """
                totalDayJSON = """
                {"usageRows":4,"totalTokens":170,"estimatedCostUsd":0,"models":{"\(flashModel)":{"model":"\(flashModel)","totalTokens":10,"inputTokens":8,"outputTokens":2,"cacheReadTokens":0,"cacheCreateTokens":0,"estimatedCostUsd":0},"\(argonModel)":{"model":"\(argonModel)","totalTokens":120,"inputTokens":100,"outputTokens":20,"cacheReadTokens":0,"cacheCreateTokens":0,"estimatedCostUsd":0},"\(neonModel)":{"model":"\(neonModel)","totalTokens":40,"inputTokens":30,"outputTokens":10,"cacheReadTokens":0,"cacheCreateTokens":0,"estimatedCostUsd":0}}}
                """
            } else {
                step9JSON = step9BucketJSON
                convLegDayJSON = """
                {"usageRows":2,"totalTokens":120,"estimatedCostUsd":0,"models":{"\(argonModel)":{"model":"\(argonModel)","totalTokens":80,"inputTokens":70,"outputTokens":10,"cacheReadTokens":0,"cacheCreateTokens":0,"estimatedCostUsd":0},"\(neonModel)":{"model":"\(neonModel)","totalTokens":40,"inputTokens":30,"outputTokens":10,"cacheReadTokens":0,"cacheCreateTokens":0,"estimatedCostUsd":0}}}
                """
                totalDayJSON = """
                {"usageRows":3,"totalTokens":130,"estimatedCostUsd":0,"models":{"\(flashModel)":{"model":"\(flashModel)","totalTokens":10,"inputTokens":8,"outputTokens":2,"cacheReadTokens":0,"cacheCreateTokens":0,"estimatedCostUsd":0},"\(argonModel)":{"model":"\(argonModel)","totalTokens":80,"inputTokens":70,"outputTokens":10,"cacheReadTokens":0,"cacheCreateTokens":0,"estimatedCostUsd":0},"\(neonModel)":{"model":"\(neonModel)","totalTokens":40,"inputTokens":30,"outputTokens":10,"cacheReadTokens":0,"cacheCreateTokens":0,"estimatedCostUsd":0}}}
                """
            }

            let v4URL = home.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
            try FileManager.default.createDirectory(at: v4URL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let archiveJSON = """
            {"version":4,"updatedAt":"\(tWatermarkStr)","fullHistoryImportedAt":"\(tWatermarkStr)","days":{"\(dayKey)":\(totalDayJSON)},"fileDays":{"\(baseLog.path)":{"\(dayKey)":\(baseBucketJSON)},"\(legLog.path)":{"\(dayKey)":\(convLegDayJSON)}},"transcriptSteps":{"desktop:conv-base":{"99@\(turnTs * 1000)":{"\(dayKey)":\(baseBucketJSON)}},"desktop:conv-leg":{"9":{"\(dayKey)":\(step9JSON)},"10":{"\(dayKey)":\(step10BucketJSON)}}},"legacyCheckpointWatermarkAt":"\(tWatermarkStr)"}
            """
            try Data(archiveJSON.utf8).write(to: v4URL)
            return home
        }

        func coldLoad(from srcHome: URL, srcName: String, dstName: String, copySQLite: Bool) async throws -> ProviderUsage {
            let dstHome = root.appendingPathComponent(dstName, isDirectory: true)
            let srcV4 = srcHome.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
            let dstV4 = dstHome.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
            try FileManager.default.createDirectory(at: dstV4.deletingLastPathComponent(), withIntermediateDirectories: true)
            let archiveText = try String(contentsOf: srcV4, encoding: .utf8).replacingOccurrences(of: srcName, with: dstName)
            try Data(archiveText.utf8).write(to: dstV4)
            if copySQLite {
                let dstConvDir = dstHome.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
                try FileManager.default.createDirectory(at: dstConvDir, withIntermediateDirectories: true)
                try createConversationDB(at: dstConvDir.appendingPathComponent("conv-leg.db"), genRows: [], stepRows: [(9, 23, 3, cp100)], walMode: false)
            }
            return try await AntigravityCostProvider(homeDirectory: dstHome.path, timeZone: utc).fetchUsage()
        }

        // 1. Staged 3-read control: 80 (130 / 3) -> 40 (90 / 3) -> 0 (50 / 2)
        let stagedHome = try seedDedicatedHome("home-s42-1-staged", rows: [step9_80])
        let stagedProv = AntigravityCostProvider(homeDirectory: stagedHome.path, timeZone: utc)
        let s1 = try await stagedProv.fetchUsage()
        try check((s1.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 130 && (s1.extra["overall.usageRows"]?.value as? Int) == 3, "§42 #1 staged read 1 = 130 / 3")
        let stagedLog = stagedHome.appendingPathComponent(".gemini/antigravity/brain/conv-leg/.system_generated/logs/transcript.jsonl")
        try Data(([argonMarker, step9_80, step9_40].joined(separator: "\n") + "\n").utf8).write(to: stagedLog)
        let s2 = try await stagedProv.fetchUsage()
        try check((s2.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 90 && (s2.extra["overall.usageRows"]?.value as? Int) == 3, "§42 #1 staged read 2 (80->40) = 90 / 3")
        try Data(([argonMarker, step9_80, step9_40, step9_0].joined(separator: "\n") + "\n").utf8).write(to: stagedLog)
        let s3 = try await stagedProv.fetchUsage()
        try check((s3.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 50 && (s3.extra["overall.usageRows"]?.value as? Int) == 2 && modelTotals(s3)[argonModel] == nil && modelTotals(s3)[neonModel] == 40, "§42 #1 staged read 3 (80->40->0) = 50 / 2 (Neon 40, Argon 0)")

        // 2. Direct single-pass: 80 -> 40 -> 0 must settle cleanly at 50 / 2 (zero residual!)
        let directZeroHome = try seedDedicatedHome("home-s42-1-direct-zero", rows: [step9_80, step9_40, step9_0])
        let dzProv = AntigravityCostProvider(homeDirectory: directZeroHome.path, timeZone: utc)
        let dz1 = try await dzProv.fetchUsage()
        try check((dz1.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 50 && (dz1.extra["overall.usageRows"]?.value as? Int) == 2 && modelTotals(dz1)[argonModel] == nil && modelTotals(dz1)[neonModel] == 40, "§42 #1 direct 80->40->0 clears full step 9 without 40 residual (= 50 / 2)")
        let dz2 = try await dzProv.fetchUsage()
        try check((dz2.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 50 && (dz2.extra["overall.usageRows"]?.value as? Int) == 2, "§42 #1 direct zero repeat refresh stays 50 / 2")
        let dzColdNoDB = try await coldLoad(from: directZeroHome, srcName: "home-s42-1-direct-zero", dstName: "home-s42-1-dz-cold-nodb", copySQLite: false)
        try check((dzColdNoDB.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 50 && (dzColdNoDB.extra["overall.usageRows"]?.value as? Int) == 2 && modelTotals(dzColdNoDB)[argonModel] == nil, "§42 #1 cold-load without DB/JSONL preserves 50 / 2")
        let dzColdDB = try await coldLoad(from: directZeroHome, srcName: "home-s42-1-direct-zero", dstName: "home-s42-1-dz-cold-db", copySQLite: true)
        try check((dzColdDB.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 50 && (dzColdDB.extra["overall.usageRows"]?.value as? Int) == 2, "§42 #1 cold-load with SQLite DB keeps 50 / 2")

        // 3. Direct positive downward repair: 80 -> 40 (no zero) -> 90 / 3 (Argon 40, Neon 40)
        let directDownHome = try seedDedicatedHome("home-s42-1-direct-down", rows: [step9_80, step9_40])
        let dd1 = try await AntigravityCostProvider(homeDirectory: directDownHome.path, timeZone: utc).fetchUsage()
        try check((dd1.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 90 && (dd1.extra["overall.usageRows"]?.value as? Int) == 3 && modelTotals(dd1)[argonModel] == 40 && modelTotals(dd1)[neonModel] == 40, "§42 #1 direct 80->40 drops full 40 residual (= 90 / 3, Argon 40)")
        let ddColdNoDB = try await coldLoad(from: directDownHome, srcName: "home-s42-1-direct-down", dstName: "home-s42-1-dd-cold-nodb", copySQLite: false)
        try check((ddColdNoDB.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 90 && (ddColdNoDB.extra["overall.usageRows"]?.value as? Int) == 3 && modelTotals(ddColdNoDB)[argonModel] == 40, "§42 #1 downward cold-load preserves 90 / 3 (Argon 40)")

        // 4. Control: multi-turn dedicated step key (2 rows / 120 Argon) stays cautious on 1 entry (80 -> 40 -> 0) and preserves second turn (120 - 40 = 80 => total 130 / 3)
        let multiHome = try seedDedicatedHome("home-s42-1-multi", rows: [step9_80, step9_40, step9_0], multiTurnStep9: true)
        let uMulti = try await AntigravityCostProvider(homeDirectory: multiHome.path, timeZone: utc).fetchUsage()
        try check((uMulti.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 130 && (uMulti.extra["overall.usageRows"]?.value as? Int) == 3 && modelTotals(uMulti)[argonModel] == 80 && modelTotals(uMulti)[neonModel] == 40, "§42 #1 multi-turn dedicated step key stays cautious and preserves second turn (= 130 / 3)")

        // 5. Control: incomplete partial row (input=25) on dedicated key does NOT transfer away confirmed tokens (keeps 80 total + 40 + 10 = 130)
        let partialHome = try seedDedicatedHome("home-s42-1-partial", rows: [step9_partial25])
        let uPartial = try await AntigravityCostProvider(homeDirectory: partialHome.path, timeZone: utc).fetchUsage()
        try check((uPartial.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 130, "§42 #1 incomplete partial stub does not erase confirmed dedicated tokens (= 130)")
    }

    // MARK: - 2c2a46. Shared Legacy Day Refuses Cross-Model Borrowing (§42 #2)

    private static func testSharedLegacyDayDoesNotBorrowTokensFromUnrelatedModel(root: URL) async throws {
        let now = Date()
        let utc = TimeZone(secondsFromGMT: 0)!
        var calUTC = Calendar(identifier: .gregorian)
        calUTC.timeZone = utc
        let noon = calUTC.date(bySettingHour: 12, minute: 0, second: 0, of: now.addingTimeInterval(-3600)) ?? now.addingTimeInterval(-3600)
        let turnDate = noon
        let watermarkDate = noon.addingTimeInterval(60)
        let iso = ISO8601DateFormatter()
        let tMarkerStr = iso.string(from: turnDate.addingTimeInterval(-60))
        let tTurnStr = iso.string(from: turnDate)
        let tWatermarkStr = iso.string(from: watermarkDate)
        let dayFmt = DateFormatter()
        dayFmt.calendar = calUTC
        dayFmt.timeZone = utc
        dayFmt.dateFormat = "yyyy-MM-dd"
        let dayKey = dayFmt.string(from: turnDate)

        let turnTs = Int(turnDate.timeIntervalSince1970)
        let cp100 = encodeCheckpointStepMeta(createdSeconds: turnTs, modelEnum: 1535, inTok: 90, outTok: 10, cacheTok: 0, useFallback28: false)

        let flashModel = "gemini-3.8-flash (Non-Proxy)"
        let argonModel = "gemini-4-argon (Non-Proxy)"
        let neonModel = "gemini-4-neon (Non-Proxy)"

        func modelTotals(_ usage: ProviderUsage) -> [String: Int] {
            let list = usage.extra["overall.models"]?.foundationValue as? [[String: Any]] ?? []
            var out: [String: Int] = [:]
            for item in list {
                if let name = item["model"] as? String, let tok = item["totalTokens"] as? Int {
                    out[name] = tok
                }
            }
            return out
        }

        func modelJSON(_ key: String, _ input: Int, _ output: Int) -> String {
            """
            "\(key)":{"model":"\(key)","totalTokens":\(input + output),"inputTokens":\(input),"outputTokens":\(output),"cacheReadTokens":0,"cacheCreateTokens":0,"estimatedCostUsd":0}
            """
        }
        func bucketJSON(_ tokens: Int, _ rows: Int, _ models: String...) -> String {
            """
            {"usageRows":\(rows),"totalTokens":\(tokens),"estimatedCostUsd":0,"models":{\(models.joined(separator: ","))}}
            """
        }
        let flash = modelJSON(flashModel, 8, 2)
        let neon = modelJSON(neonModel, 30, 10)

        let baseRow = """
        {"type":"PLANNER_RESPONSE","step_index":99,"status":"DONE","created_at":"\(tTurnStr)","input_tokens":8,"output_tokens":2,"cache_read_tokens":0}
        """
        let argonMarker = """
        {"type":"USER_INPUT","created_at":"\(tMarkerStr)","content":"<USER_SETTINGS_CHANGE>changed setting `Model Selection` from None to Orchestrator (Argon)</USER_SETTINGS_CHANGE>"}
        """
        let step9_80 = """
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tTurnStr)","input_tokens":70,"output_tokens":10,"cache_read_tokens":0}
        """
        let step9_100 = """
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tTurnStr)","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
        """
        let step9_0 = """
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tTurnStr)","input_tokens":0,"output_tokens":0,"cache_read_tokens":0}
        """

        @discardableResult
        func seedMixedModelSharedHome(
            _ name: String, rows: [String], extraArgonNeighbor: Bool = false, separateNeonDay: Bool = false
        ) throws -> URL {
            let home = root.appendingPathComponent(name, isDirectory: true)
            let baseLog = home.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
            let legLog = home.appendingPathComponent(".gemini/antigravity/brain/conv-leg/.system_generated/logs/transcript.jsonl")
            try FileManager.default.createDirectory(at: baseLog.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: legLog.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data((baseRow + "\n").utf8).write(to: baseLog)
            try Data(([argonMarker] + rows).joined(separator: "\n").appending("\n").utf8).write(to: legLog)

            let convDir = home.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
            try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)
            try createConversationDB(at: convDir.appendingPathComponent("conv-leg.db"), genRows: [], stepRows: [(9, 23, 3, cp100)], walMode: false)

            let v4URL = home.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
            try FileManager.default.createDirectory(at: v4URL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let extra = extraArgonNeighbor ? 40 : 0
            let extraRows = extraArgonNeighbor ? 1 : 0
            let argon = modelJSON(argonModel, extraArgonNeighbor ? 105 : 70, extraArgonNeighbor ? 15 : 10)
            let day = "\(dayKey)"
            let convFileDays: String
            let allDays: String
            if separateNeonDay {
                let neighborDay = dayFmt.string(from: turnDate.addingTimeInterval(-4 * 86_400))
                let neonDay = "\"\(neighborDay)\":\(bucketJSON(40, 1, neon))"
                convFileDays = "\"\(day)\":\(bucketJSON(80, 1, argon)),\(neonDay)"
                allDays = "\"\(day)\":\(bucketJSON(90, 2, flash, argon)),\(neonDay)"
            } else {
                convFileDays = "\"\(day)\":\(bucketJSON(120 + extra, 2 + extraRows, argon, neon))"
                allDays = "\"\(day)\":\(bucketJSON(130 + extra, 3 + extraRows, flash, argon, neon))"
            }
            let stepIDs = extraArgonNeighbor ? "9,10,11" : "9,10"
            let archiveJSON = """
            {"version":4,"updatedAt":"\(tWatermarkStr)","fullHistoryImportedAt":"\(tWatermarkStr)","days":{\(allDays)},"fileDays":{"\(baseLog.path)":{"\(dayKey)":\(bucketJSON(10, 1, flash))},"\(legLog.path)":{\(convFileDays)}},"acceptedTranscriptStepIndices":{"desktop:conv-base":[99],"desktop:conv-leg":[\(stepIDs)]}}
            """
            try Data(archiveJSON.utf8).write(to: v4URL)
            return home
        }

        func coldLoad(from srcHome: URL, srcName: String, dstName: String, copySQLite: Bool) async throws -> ProviderUsage {
            let dstHome = root.appendingPathComponent(dstName, isDirectory: true)
            let srcV4 = srcHome.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
            let dstV4 = dstHome.appendingPathComponent(".config/aiusage/usage-archive/antigravity-non-proxy-usage-v4.json")
            try FileManager.default.createDirectory(at: dstV4.deletingLastPathComponent(), withIntermediateDirectories: true)
            let archiveText = try String(contentsOf: srcV4, encoding: .utf8).replacingOccurrences(of: srcName, with: dstName)
            try Data(archiveText.utf8).write(to: dstV4)
            if copySQLite {
                let dstConvDir = dstHome.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
                try FileManager.default.createDirectory(at: dstConvDir, withIntermediateDirectories: true)
                try createConversationDB(at: dstConvDir.appendingPathComponent("conv-leg.db"), genRows: [], stepRows: [(9, 23, 3, cp100)], walMode: false)
            }
            return try await AntigravityCostProvider(homeDirectory: dstHome.path, timeZone: utc).fetchUsage()
        }

        // 1. Unproven Argon 100 -> 0 (original 80 absent): must NOT borrow 20 from Neon 40; keeps Neon == 40, total 130 / 3, and retires CP 100
        let crossHome = try seedMixedModelSharedHome("home-s42-2-cross", rows: [step9_100, step9_0])
        let crossProv = AntigravityCostProvider(homeDirectory: crossHome.path, timeZone: utc)
        let u1 = try await crossProv.fetchUsage()
        try check((u1.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 130 && (u1.extra["overall.usageRows"]?.value as? Int) == 3 && modelTotals(u1)[neonModel] == 40 && modelTotals(u1)[argonModel] == 80, "§42 #2 unproven Argon 100->0 preserves Neon 40 (no cross-model borrow, 130 / 3, CP retired)")
        let u2 = try await crossProv.fetchUsage()
        try check((u2.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 130 && modelTotals(u2)[neonModel] == 40, "§42 #2 repeat refresh keeps Neon 40 (130 / 3)")
        let uColdNoDB = try await coldLoad(from: crossHome, srcName: "home-s42-2-cross", dstName: "home-s42-2-cold-nodb", copySQLite: false)
        try check((uColdNoDB.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 130 && modelTotals(uColdNoDB)[neonModel] == 40, "§42 #2 cold-load without DB/JSONL preserves Neon 40 (130 / 3)")
        let uColdDB = try await coldLoad(from: crossHome, srcName: "home-s42-2-cross", dstName: "home-s42-2-cold-db", copySQLite: true)
        try check((uColdDB.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 130 && modelTotals(uColdDB)[neonModel] == 40, "§42 #2 cold-load with SQLite DB keeps Neon 40 (130 / 3)")

        // 2. Control with original Argon 80 present (80 -> 100 -> 0): deducts exact Argon 80 leaving 50 / 2 with Neon 40
        let provHome = try seedMixedModelSharedHome("home-s42-2-proven", rows: [step9_80, step9_100, step9_0])
        let uProv = try await AntigravityCostProvider(homeDirectory: provHome.path, timeZone: utc).fetchUsage()
        try check((uProv.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 50 && (uProv.extra["overall.usageRows"]?.value as? Int) == 2 && modelTotals(uProv)[neonModel] == 40 && modelTotals(uProv)[argonModel] == nil, "§42 #2 control with Argon 80 present settles at 50 / 2 with Neon 40")
        let uProvCold = try await coldLoad(from: provHome, srcName: "home-s42-2-proven", dstName: "home-s42-2-prov-cold", copySQLite: false)
        try check((uProvCold.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 50 && (uProvCold.extra["overall.usageRows"]?.value as? Int) == 2 && modelTotals(uProvCold)[neonModel] == 40, "§42 #2 control cold-load preserves 50 / 2 with Neon 40")

        // §44.1: two timestamps for step 9 do not account for step 10's row in the shared day.
        let tRetry = iso.string(from: turnDate.addingTimeInterval(10))
        let retry20 = """
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tRetry)","input_tokens":15,"output_tokens":5,"cache_read_tokens":0}
        """
        let retryZero = """
        {"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"\(tRetry)","input_tokens":0,"output_tokens":0,"cache_read_tokens":0}
        """
        let retryRows = [step9_80, step9_0, retry20, retryZero]
        func checkRetries(_ usage: ProviderUsage, tokens: Int, rows: Int, _ label: String) throws {
            let actualTokens = usage.extra["overall.nonProxy.totalTokens"]?.value as? Int
            let actualRows = usage.extra["overall.usageRows"]?.value as? Int
            let neon = modelTotals(usage)[neonModel]
            try check(actualTokens == tokens && actualRows == rows && neon == 40,
                      "§44 #1 \(label): expected \(tokens) tokens / \(rows) rows, Neon 40; got \(actualTokens ?? -1) / \(actualRows ?? -1), Neon \(neon ?? -1)")
        }
        let merged = try seedMixedModelSharedHome("home-s44-merged", rows: retryRows)
        let mergedProvider = AntigravityCostProvider(homeDirectory: merged.path, timeZone: utc)
        // Without per-turn archive identity, preserve the unresolved bucket but do not add the checkpoint.
        try checkRetries(try await mergedProvider.fetchUsage(), tokens: 130, rows: 3, "merged preserves unresolved history")
        try checkRetries(try await mergedProvider.fetchUsage(), tokens: 130, rows: 3, "unchanged refresh stays stable")
        for copySQLite in [false, true] {
            let cold = try await coldLoad(from: merged, srcName: "home-s44-merged",
                                         dstName: "home-s44-cold-\(copySQLite)", copySQLite: copySQLite)
            try checkRetries(cold, tokens: 130, rows: 3, "cold load, SQLite=\(copySQLite)")
        }

        let staged = try seedMixedModelSharedHome("home-s44-staged", rows: [step9_80, step9_0])
        let stagedProvider = AntigravityCostProvider(homeDirectory: staged.path, timeZone: utc)
        try checkRetries(try await stagedProvider.fetchUsage(), tokens: 50, rows: 2, "original timestamp identified first")
        let stagedLog = staged.appendingPathComponent(".gemini/antigravity/brain/conv-leg/.system_generated/logs/transcript.jsonl")
        try Data(([argonMarker] + retryRows).joined(separator: "\n").appending("\n").utf8).write(to: stagedLog)
        try checkRetries(try await stagedProvider.fetchUsage(), tokens: 50, rows: 2, "later retry cannot touch remaining Neon")

        let sharedArgon = try seedMixedModelSharedHome("home-s44-shared-argon", rows: retryRows, extraArgonNeighbor: true)
        let sharedArgonProvider = AntigravityCostProvider(homeDirectory: sharedArgon.path, timeZone: utc)
        try checkRetries(try await sharedArgonProvider.fetchUsage(), tokens: 170, rows: 4, "two retries cannot consume a third row from the same model")

        let stagedArgon = try seedMixedModelSharedHome("home-s44-staged-argon", rows: [step9_80, step9_0], extraArgonNeighbor: true)
        let stagedArgonProvider = AntigravityCostProvider(homeDirectory: stagedArgon.path, timeZone: utc)
        try checkRetries(try await stagedArgonProvider.fetchUsage(), tokens: 90, rows: 3, "single match leaves the other Argon and Neon rows")
        let stagedArgonLog = stagedArgon.appendingPathComponent(".gemini/antigravity/brain/conv-leg/.system_generated/logs/transcript.jsonl")
        try Data(([argonMarker] + retryRows).joined(separator: "\n").appending("\n").utf8).write(to: stagedArgonLog)
        try checkRetries(try await stagedArgonProvider.fetchUsage(), tokens: 90, rows: 3, "later retry cannot deduct from the other Argon row")

        let separate = try seedMixedModelSharedHome("home-s44-separate-day", rows: [step9_80, step9_0], separateNeonDay: true)
        let separateProvider = AntigravityCostProvider(homeDirectory: separate.path, timeZone: utc)
        try checkRetries(try await separateProvider.fetchUsage(), tokens: 50, rows: 2, "exact one-row day clears even with a separate day and step")
    }

    // MARK: - 2c2b. JSON Integer 0/1/2 vs Bool/Float Rejection (§10 #2)

    private static func testJSONStepIndexZeroOneTwoAndBoolFloatRejection(root: URL) async throws {
        let home = root.appendingPathComponent("home-json-step", isDirectory: true)
        let convDir = home.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)

        let now = Date()
        let utc = TimeZone(secondsFromGMT: 0)!
        let ts = Int(now.addingTimeInterval(-30).timeIntervalSince1970)
        let tStr = ISO8601DateFormatter().string(from: now.addingTimeInterval(-30))
        let cp100 = encodeCheckpointStepMeta(createdSeconds: ts, modelEnum: 1535, inTok: 90, outTok: 10, cacheTok: 0, useFallback28: false)

        // Baseline 10 tokens (distinct step 99)
        let baseLog = home.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: baseLog.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":99,"created_at":"\(tStr)","input_tokens":8,"output_tokens":2,"cache_read_tokens":0}
        """.utf8).write(to: baseLog)

        // Empty gen_metadata (`genRows: []`) for step_index = 0, 1, 2 (each 100 tokens in both SQLite + transcript) -> must NOT double-count!
        for stepIdx in [0, 1, 2] {
            let cid = "conv-idx-\(stepIdx)"
            let log = home.appendingPathComponent(".gemini/antigravity/brain/\(cid)/.system_generated/logs/transcript.jsonl")
            try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("""
            {"type":"PLANNER_RESPONSE","step_index":\(stepIdx),"created_at":"\(tStr)","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
            """.utf8).write(to: log)
            try createConversationDB(
                at: convDir.appendingPathComponent("\(cid).db"),
                genRows: [],
                stepRows: [(stepIdx, 23, 3, cp100)],
                walMode: false
            )
        }

        let provider = AntigravityCostProvider(homeDirectory: home.path, timeZone: utc)
        let u1 = try await provider.fetchUsage()
        try check((u1.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 310, "§10 #2 step_index 0/1/2 with empty gen_metadata dedupes all three checkpoints (3*100 + 10 = 310)")

        // Bool (`true`/`false`) & Float (`1.5`/`1.0`) step_index must NOT match checkpoint step 0/1
        let homeReject = root.appendingPathComponent("home-json-reject", isDirectory: true)
        let convDirR = homeReject.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        try FileManager.default.createDirectory(at: convDirR, withIntermediateDirectories: true)
        let nonIntCases: [(id: String, jsonVal: String, dbStep: Int)] = [
            ("conv-bool-true", "true", 1),
            ("conv-bool-false", "false", 0),
            ("conv-float-half", "1.5", 1),
            ("conv-float-zero", "1.0", 1)
        ]
        for item in nonIntCases {
            let log = homeReject.appendingPathComponent(".gemini/antigravity/brain/\(item.id)/.system_generated/logs/transcript.jsonl")
            try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("""
            {"type":"PLANNER_RESPONSE","step_index":\(item.jsonVal),"created_at":"\(tStr)","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
            """.utf8).write(to: log)
            try createConversationDB(
                at: convDirR.appendingPathComponent("\(item.id).db"),
                genRows: [],
                stepRows: [(item.dbStep, 23, 3, cp100)],
                walMode: false
            )
        }
        let rejectProvider = AntigravityCostProvider(homeDirectory: homeReject.path, timeZone: utc)
        let uReject = try await rejectProvider.fetchUsage()
        // 4 transcripts * 100 + 4 non-retracted checkpoints * 100 = 800
        try check((uReject.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 800, "§10 #2 JSON true/false/1.5/1.0 rejected cleanly without matching integer checkpoint steps (= 800)")
    }

    // MARK: - 2c3. Locked Old Database Retries After Unlock Without Mtime Bump (§8 #3)

    private static func testLockedOldDatabaseRetriesAfterUnlockWithoutMtimeBump(root: URL) async throws {
        let home = root.appendingPathComponent("home-locked-old", isDirectory: true)
        let convDir = home.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        let brainLog = home.appendingPathComponent(".gemini/antigravity/brain/conv-txt/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: brainLog.deletingLastPathComponent(), withIntermediateDirectories: true)

        let now = Date()
        let utc = TimeZone(secondsFromGMT: 0)!
        let fiveDaysAgo = now.addingTimeInterval(-5 * 86_400)
        let tNowStr = ISO8601DateFormatter().string(from: now.addingTimeInterval(-30))
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":1,"created_at":"\(tNowStr)","input_tokens":8,"output_tokens":2,"cache_read_tokens":0}
        """.utf8).write(to: brainLog)

        let dbURL = convDir.appendingPathComponent("conv-locked-old.db")
        let cp50 = encodeCheckpointStepMeta(createdSeconds: Int(fiveDaysAgo.timeIntervalSince1970), modelEnum: 1535, inTok: 40, outTok: 10, cacheTok: 0, useFallback28: false)
        try createConversationDB(at: dbURL, genRows: [], stepRows: [(1, 23, 3, cp50)], walMode: false)
        try FileManager.default.setAttributes([.modificationDate: fiveDaysAgo], ofItemAtPath: dbURL.path)

        // Hold real SQLite exclusive lock during initial full import
        var lockConn: OpaquePointer?
        guard sqlite3_open_v2(dbURL.path, &lockConn, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              let lockConn,
              sqlite3_exec(lockConn, "BEGIN EXCLUSIVE;", nil, nil, nil) == SQLITE_OK else {
            sqlite3_close(lockConn)
            throw Failure("Failed to acquire SQLite BEGIN EXCLUSIVE lock in test")
        }

        let provider = AntigravityCostProvider(homeDirectory: home.path, timeZone: utc)
        let uLocked = try await provider.fetchUsage()
        try check((uLocked.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 10, "Locked 5d-old DB during initial import yields transcript-only 10")

        sqlite3_exec(lockConn, "ROLLBACK;", nil, nil, nil)
        sqlite3_close(lockConn)
        try FileManager.default.setAttributes([.modificationDate: fiveDaysAgo], ofItemAtPath: dbURL.path)

        let uUnlocked1 = try await provider.fetchUsage()
        let uUnlocked2 = try await provider.fetchUsage()
        try check((uUnlocked1.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 60, "After unlock with unchanged 5d-old mtime, retry recovers checkpoint +50 (= 60)")
        try check((uUnlocked2.extra["overall.nonProxy.totalTokens"]?.value as? Int) == 60, "Subsequent fetch stays stable at 60")
    }

    // MARK: - 2c4. Unsupported Checkpoint Schema Does Not Wipe Saved Ledger (§8 #4)

    private static func testUnsupportedCheckpointSchemaDoesNotWipeSavedLedger(root: URL) async throws {
        let home = root.appendingPathComponent("home-schema-v2", isDirectory: true)
        let convDir = home.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        let brainLog = home.appendingPathComponent(".gemini/antigravity/brain/conv-sch/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: brainLog.deletingLastPathComponent(), withIntermediateDirectories: true)

        let now = Date()
        let utc = TimeZone(secondsFromGMT: 0)!
        let ts = Int(now.addingTimeInterval(-30).timeIntervalSince1970)
        let tStr = ISO8601DateFormatter().string(from: now.addingTimeInterval(-30))
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":1,"created_at":"\(tStr)","input_tokens":8,"output_tokens":2,"cache_read_tokens":0}
        """.utf8).write(to: brainLog)

        let dbURL = convDir.appendingPathComponent("conv-schema.db")
        let cp50 = encodeCheckpointStepMeta(createdSeconds: ts, modelEnum: 1535, inTok: 40, outTok: 10, cacheTok: 0, useFallback28: false)
        try createConversationDB(at: dbURL, genRows: [], stepRows: [(1, 23, 3, cp50)], walMode: false)

        let provider = AntigravityCostProvider(homeDirectory: home.path, timeZone: utc)
        let u1 = try await provider.fetchUsage()
        try check((u1.extra["today.totalTokens"]?.value as? Int) == 60, "Baseline with readable checkpoint 50 + transcript 10 = 60")

        // Rename `metadata` column -> `metadata_v2` (SQLite opens cleanly + gen_metadata valid, but checkpoint usage unreadable)
        try? FileManager.default.removeItem(at: dbURL)
        var rawDB: OpaquePointer?
        guard sqlite3_open_v2(dbURL.path, &rawDB, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK,
              let rawDB else {
            throw Failure("Could not open conv-schema.db")
        }
        defer { sqlite3_close(rawDB) }
        let altSchema = """
        CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB);
        CREATE TABLE steps (idx INTEGER PRIMARY KEY, step_type INTEGER, status INTEGER, metadata_v2 BLOB);
        """
        guard sqlite3_exec(rawDB, altSchema, nil, nil, nil) == SQLITE_OK else {
            throw Failure("Failed creating metadata_v2 table")
        }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(rawDB, "INSERT INTO steps(idx, step_type, status, metadata_v2) VALUES (1, 23, 3, ?)", -1, &stmt, nil) == SQLITE_OK else {
            throw Failure("Prepare metadata_v2 insert failed")
        }
        _ = cp50.withUnsafeBytes { buf in
            sqlite3_bind_blob(stmt, 1, buf.baseAddress, Int32(cp50.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        guard sqlite3_step(stmt) == SQLITE_DONE else { sqlite3_finalize(stmt); throw Failure("Step insert failed") }
        sqlite3_finalize(stmt)

        let u2 = try await provider.fetchUsage()
        try check((u2.extra["today.totalTokens"]?.value as? Int) == 60, "Unsupported steps.metadata_v2 preserves saved checkpoint 50 (= 60, not 10)")

        // Separate DB with valid empty `steps` schema STILL reconciles cleanly to 0
        let emptyDB = convDir.appendingPathComponent("conv-valid-empty.db")
        try createConversationDB(at: emptyDB, genRows: [], stepRows: [(1, 23, 3, cp50)], walMode: false)
        let u3 = try await provider.fetchUsage()
        try check((u3.extra["today.totalTokens"]?.value as? Int) == 110, "Valid second DB adds +50 (= 110)")
        try? FileManager.default.removeItem(at: emptyDB)
        try createConversationDB(at: emptyDB, genRows: [], stepRows: [], walMode: false)
        let u4 = try await provider.fetchUsage()
        try check((u4.extra["today.totalTokens"]?.value as? Int) == 60, "Valid empty `steps` schema reconciles second DB to 0 while keeping metadata_v2 DB's 50 (= 60)")
    }

    // MARK: - 2c5. Out-of-Int-Range / Wrong-Wire Protobuf Counters Preserve Ledger (§10 #3)

    private static func testProtobufOutOfIntRangeAndWrongWireCounterPreservesLedger(root: URL) async throws {
        let home = root.appendingPathComponent("home-pb-counter-invalid", isDirectory: true)
        let convDir = home.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        let brainLog = home.appendingPathComponent(".gemini/antigravity/brain/conv-pb/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: brainLog.deletingLastPathComponent(), withIntermediateDirectories: true)

        let now = Date()
        let utc = TimeZone(secondsFromGMT: 0)!
        let ts = Int(now.addingTimeInterval(-30).timeIntervalSince1970)
        let tStr = ISO8601DateFormatter().string(from: now.addingTimeInterval(-30))
        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":1,"created_at":"\(tStr)","input_tokens":8,"output_tokens":2,"cache_read_tokens":0}
        """.utf8).write(to: brainLog)

        let dbURL = convDir.appendingPathComponent("conv-pb-err.db")
        let cp50 = encodeCheckpointStepMeta(createdSeconds: ts, modelEnum: 1535, inTok: 40, outTok: 10, cacheTok: 0, useFallback28: false)
        try createConversationDB(at: dbURL, genRows: [], stepRows: [(2, 23, 3, cp50)], walMode: false)

        let provider = AntigravityCostProvider(homeDirectory: home.path, timeZone: utc)
        let u1 = try await provider.fetchUsage()
        try check((u1.extra["today.totalTokens"]?.value as? Int) == 60, "§10 #3 baseline checkpoint 50 + transcript 10 = 60")

        // Replace checkpoint field 2 (input_tokens) with valid UInt64 varint > Int.max (Int.max + 1), same schema & step ID=2
        let overIntMax: UInt64 = UInt64(Int.max) + 1
        let badCounterUsage = fieldVarint(1, 1535) + fieldVarint(2, overIntMax)
        let badCounterMeta = encodeStepCreatedMeta(seconds: ts) + fieldBytes(9, badCounterUsage)
        try? FileManager.default.removeItem(at: dbURL)
        try createConversationDB(at: dbURL, genRows: [], stepRows: [(2, 23, 3, badCounterMeta)], walMode: false)

        let u2 = try await provider.fetchUsage()
        let u3 = try await provider.fetchUsage()
        try check((u2.extra["today.totalTokens"]?.value as? Int) == 60, "§10 #3 out-of-Int-range varint counter marks non-authoritative & keeps 60 (not 10)")
        try check((u3.extra["today.totalTokens"]?.value as? Int) == 60, "§10 #3 refresh stays 60")

        // Wrong wire type on counter (length-delimited bytes for field 2) also keeps 60
        let wrongWireUsage = fieldVarint(1, 1535) + fieldString(2, "bad-wire")
        let wrongWireMeta = encodeStepCreatedMeta(seconds: ts) + fieldBytes(9, wrongWireUsage)
        try? FileManager.default.removeItem(at: dbURL)
        try createConversationDB(at: dbURL, genRows: [], stepRows: [(2, 23, 3, wrongWireMeta)], walMode: false)
        let uWrongWire = try await provider.fetchUsage()
        try check((uWrongWire.extra["today.totalTokens"]?.value as? Int) == 60, "§10 #3 wrong wire type on counter marks non-authoritative & keeps 60")

        // Separate DB with valid empty `steps` STILL reconciles cleanly to 0 while keeping invalid DB's 50
        let emptyDB = convDir.appendingPathComponent("conv-pb-empty.db")
        try createConversationDB(at: emptyDB, genRows: [], stepRows: [(1, 23, 3, cp50)], walMode: false)
        let uAdd = try await provider.fetchUsage()
        try check((uAdd.extra["today.totalTokens"]?.value as? Int) == 110, "§10 #3 valid second DB adds +50 (= 110)")
        try? FileManager.default.removeItem(at: emptyDB)
        try createConversationDB(at: emptyDB, genRows: [], stepRows: [], walMode: false)
        let uReconciled = try await provider.fetchUsage()
        try check((uReconciled.extra["today.totalTokens"]?.value as? Int) == 60, "§10 #3 valid empty `steps` DB reconciles to 0 while keeping out-of-Int DB's 50 (= 60)")
    }

    // MARK: - 2c6. Unindexed Transcript Turn Must Not Falsely Retract Checkpoint (§10 #4)

    private static func testUnindexedTranscriptTurnDoesNotFalselyRetractCheckpoint(root: URL) async throws {
        let home = root.appendingPathComponent("home-unindexed-p2", isDirectory: true)
        let convDir = home.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        let baseLog = home.appendingPathComponent(".gemini/antigravity/brain/conv-base/.system_generated/logs/transcript.jsonl")
        let turnLog = home.appendingPathComponent(".gemini/antigravity/brain/conv-unidx/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: baseLog.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: turnLog.deletingLastPathComponent(), withIntermediateDirectories: true)

        let now = Date()
        let utc = TimeZone(secondsFromGMT: 0)!
        let ts = Int(now.addingTimeInterval(-30).timeIntervalSince1970)
        let tStr = ISO8601DateFormatter().string(from: now.addingTimeInterval(-30))

        try Data("""
        {"type":"PLANNER_RESPONSE","step_index":1,"created_at":"\(tStr)","input_tokens":8,"output_tokens":2,"cache_read_tokens":0}
        """.utf8).write(to: baseLog)

        let cp100 = encodeCheckpointStepMeta(createdSeconds: ts, modelEnum: 1535, inTok: 90, outTok: 10, cacheTok: 0, useFallback28: false)
        let gen10 = encodeGenMetadata(stepIndices: [10], modelName: "Gemini 4 Neon", modelEnum: 1535, requestId: "unidx-1", inputTokens: 90, outputTokens: 10, cacheReadTokens: 0, contextUsed: 100, contextMax: 512_000, groups: [])
        try createConversationDB(
            at: convDir.appendingPathComponent("conv-unidx.db"),
            genRows: [(1, gen10)],
            stepRows: [(10, 23, 3, cp100)],
            walMode: false
        )

        let provider = AntigravityCostProvider(homeDirectory: home.path, timeZone: utc)
        let u1 = try await provider.fetchUsage()
        try check((u1.extra["today.totalTokens"]?.value as? Int) == 110, "§10 #4 baseline 10 + checkpoint 100 = 110")

        // Separate unindexed turn on the same day with identical tokens (90/10/0 = 100) must add +100 -> 210, NOT retract step 10!
        try Data("""
        {"type":"PLANNER_RESPONSE","created_at":"\(tStr)","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
        """.utf8).write(to: turnLog)
        let u2 = try await provider.fetchUsage()
        let u3 = try await provider.fetchUsage()
        try check((u2.extra["today.totalTokens"]?.value as? Int) == 210, "§10 #4 unindexed turn with same tokens does NOT falsely retract checkpoint step 10 (= 210)")
        try check((u3.extra["today.totalTokens"]?.value as? Int) == 210, "§10 #4 refresh stays stable at 210")
    }

    // MARK: - 2d. Provider-Wide Saturating Arithmetic ([P1] #3)

    private static func testProviderCostOverflowSaturatesSafely(root: URL) async throws {
        let home = root.appendingPathComponent("home-overflow", isDirectory: true)
        let convDir = home.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        let brainLog = home.appendingPathComponent(".gemini/antigravity/brain/conv-ovf/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: brainLog.deletingLastPathComponent(), withIntermediateDirectories: true)

        let now = Date()
        let ts = Int(now.addingTimeInterval(-30).timeIntervalSince1970)
        let tStr = ISO8601DateFormatter().string(from: now.addingTimeInterval(-30))
        try Data("""
        {"type":"PLANNER_RESPONSE","created_at":"\(tStr)","input_tokens":80,"output_tokens":20,"cache_read_tokens":0}
        """.utf8).write(to: brainLog)

        let halfPlus = (Int.max / 2) + 1
        let hugeCP = encodeCheckpointStepMeta(createdSeconds: ts, modelEnum: 1535, inTok: halfPlus, outTok: 0, cacheTok: 0, useFallback28: false)
        try createConversationDB(at: convDir.appendingPathComponent("conv-ovf-1.db"), genRows: [], stepRows: [(1, 23, 3, hugeCP)], walMode: false)
        try createConversationDB(at: convDir.appendingPathComponent("conv-ovf-2.db"), genRows: [], stepRows: [(1, 23, 3, hugeCP)], walMode: false)

        let provider = AntigravityCostProvider(homeDirectory: home.path, timeZone: TimeZone(secondsFromGMT: 0)!)
        let u1 = try await provider.fetchUsage()
        let u2 = try await provider.fetchUsage()
        try check((u1.extra["today.totalTokens"]?.value as? Int) == Int.max, "Fetch 1 with two (Int.max/2)+1 checkpoints + 100 transcript saturates cleanly to Int.max")
        try check((u2.extra["overall.nonProxy.totalTokens"]?.value as? Int) == Int.max, "Fetch 2 reload saturates cleanly to Int.max without trapping")
    }

    // MARK: - 3. Cache Drop Anomaly Detection + Compaction Guard + USD Waste

    private static func testCacheDropsCompactionGuardAndWasteUSD(root: URL) async throws {
        let convDir = root.appendingPathComponent("conv-drops", isDirectory: true)
        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)

        let baseTime = Date().addingTimeInterval(-300)
        let t0 = Int(baseTime.timeIntervalSince1970)
        let t1 = Int(baseTime.addingTimeInterval(40).timeIntervalSince1970)   // Cold start + Warm
        let t2 = Int(baseTime.addingTimeInterval(90).timeIntervalSince1970)   // Cleared (0 cache within 50s -> $ waste!)
        let t3 = Int(baseTime.addingTimeInterval(150).timeIntervalSince1970)  // Warm again
        let t4 = Int(baseTime.addingTimeInterval(200).timeIntervalSince1970)  // Compaction checkpoint BEFORE next turn
        let t5 = Int(baseTime.addingTimeInterval(240).timeIntervalSince1970)  // Uncached AFTER compaction -> MUST NOT flag!

        let g1 = encodeGenMetadata(stepIndices: [1], modelName: "Gemini 4 Neon", modelEnum: 1535, requestId: "r1", inputTokens: 1_000, outputTokens: 200, cacheReadTokens: 19_000, contextUsed: 20_000, contextMax: 512_000, groups: [])
        let g2 = encodeGenMetadata(stepIndices: [2], modelName: "Gemini 4 Neon", modelEnum: 1535, requestId: "r2", inputTokens: 20_000, outputTokens: 300, cacheReadTokens: 0, contextUsed: 25_000, contextMax: 512_000, groups: [])
        let g3 = encodeGenMetadata(stepIndices: [3], modelName: "Gemini 4 Neon", modelEnum: 1535, requestId: "r3", inputTokens: 2_000, outputTokens: 200, cacheReadTokens: 28_000, contextUsed: 32_000, contextMax: 512_000, groups: [])
        let g5 = encodeGenMetadata(stepIndices: [5], modelName: "Gemini 4 Neon", modelEnum: 1535, requestId: "r5", inputTokens: 22_000, outputTokens: 400, cacheReadTokens: 0, contextUsed: 30_000, contextMax: 512_000, groups: [])

        try createConversationDB(
            at: convDir.appendingPathComponent("conv-drop-1.db"),
            genRows: [(1, g1), (2, g2), (3, g3), (4, g5)],
            stepRows: [
                (1, 5, 3, encodeStepCreatedMeta(seconds: t1)),
                (2, 5, 3, encodeStepCreatedMeta(seconds: t2)),
                (3, 5, 3, encodeStepCreatedMeta(seconds: t3)),
                (4, 23, 3, encodeStepCreatedMeta(seconds: t4)), // CHECKPOINT clears baseline
                (5, 5, 3, encodeStepCreatedMeta(seconds: t5))
            ],
            walMode: false
        )

        let reader = AntigravityTelemetryInsightsReader()
        let tel = await reader.readSession(conversationId: "conv-drop-1", conversationsDirectory: convDir.path, now: Date(timeIntervalSince1970: Double(t0 + 350)))
        guard let tel else { throw Failure("Expected telemetry for conv-drop-1") }
        try check(tel.cacheDropCount == 1, "Detected 1 true cache drop and suppressed post-compaction false positive")
        try check(tel.recentCacheDrops.first?.kind == .cleared, "Drop classified as .cleared")
        // Expected USD waste for Gemini 4 Neon: 20_000 * (3.0 - 0.15) / 1_000_000 = 0.057
        try check(abs(tel.estimatedCacheWasteUsd - 0.057) < 0.0001, "Exact cache waste USD = $0.057 (\(tel.estimatedCacheWasteUsd))")
    }

    // MARK: - 3b. Causal Cache-Hit Tracking: Cold Start & Post-Compaction Reset ([P2] #4)

    private static func testCausalCacheDropColdStartAndPostCompactionReset(root: URL) async throws {
        let convDir = root.appendingPathComponent("conv-drops-causal", isDirectory: true)
        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)

        let baseTime = Date().addingTimeInterval(-300)
        let t1 = Int(baseTime.addingTimeInterval(30).timeIntervalSince1970)
        let t2 = Int(baseTime.addingTimeInterval(60).timeIntervalSince1970)
        let t3 = Int(baseTime.addingTimeInterval(90).timeIntervalSince1970)

        // Counterexample A: cold start 0% -> 0% -> 90% MUST NOT emit .missed
        let c1 = encodeGenMetadata(stepIndices: [1], modelName: "Gemini 4 Neon", modelEnum: 1535, requestId: "cs1", inputTokens: 20_000, outputTokens: 200, cacheReadTokens: 0, contextUsed: 20_000, contextMax: 512_000, groups: [])
        let c2 = encodeGenMetadata(stepIndices: [2], modelName: "Gemini 4 Neon", modelEnum: 1535, requestId: "cs2", inputTokens: 20_000, outputTokens: 200, cacheReadTokens: 0, contextUsed: 20_000, contextMax: 512_000, groups: [])
        let c3 = encodeGenMetadata(stepIndices: [3], modelName: "Gemini 4 Neon", modelEnum: 1535, requestId: "cs3", inputTokens: 2_000, outputTokens: 200, cacheReadTokens: 18_000, contextUsed: 22_000, contextMax: 512_000, groups: [])
        try createConversationDB(
            at: convDir.appendingPathComponent("conv-cold-start.db"),
            genRows: [(1, c1), (2, c2), (3, c3)],
            stepRows: [
                (1, 5, 3, encodeStepCreatedMeta(seconds: t1)),
                (2, 5, 3, encodeStepCreatedMeta(seconds: t2)),
                (3, 5, 3, encodeStepCreatedMeta(seconds: t3))
            ],
            walMode: false
        )

        let reader = AntigravityTelemetryInsightsReader()
        let coldTel = await reader.readSession(conversationId: "conv-cold-start", conversationsDirectory: convDir.path)
        try check(coldTel?.cacheDropCount == 0 && coldTel?.estimatedCacheWasteUsd == 0, "Cold start 0% -> 0% -> 90% emits 0 .missed drops & $0 waste")

        // Counterexample B: 95% -> CHECKPOINT -> 0% -> 0% MUST NOT emit .missed
        let t4 = Int(baseTime.addingTimeInterval(120).timeIntervalSince1970)
        let p1 = encodeGenMetadata(stepIndices: [1], modelName: "Gemini 4 Neon", modelEnum: 1535, requestId: "pc1", inputTokens: 1_000, outputTokens: 200, cacheReadTokens: 19_000, contextUsed: 20_000, contextMax: 512_000, groups: [])
        let p2 = encodeGenMetadata(stepIndices: [3], modelName: "Gemini 4 Neon", modelEnum: 1535, requestId: "pc2", inputTokens: 20_000, outputTokens: 200, cacheReadTokens: 0, contextUsed: 20_000, contextMax: 512_000, groups: [])
        let p3 = encodeGenMetadata(stepIndices: [4], modelName: "Gemini 4 Neon", modelEnum: 1535, requestId: "pc3", inputTokens: 20_000, outputTokens: 200, cacheReadTokens: 0, contextUsed: 20_000, contextMax: 512_000, groups: [])
        try createConversationDB(
            at: convDir.appendingPathComponent("conv-post-cp.db"),
            genRows: [(1, p1), (2, p2), (3, p3)],
            stepRows: [
                (1, 5, 3, encodeStepCreatedMeta(seconds: t1)),
                (2, 23, 3, encodeStepCreatedMeta(seconds: t2)),
                (3, 5, 3, encodeStepCreatedMeta(seconds: t3)),
                (4, 5, 3, encodeStepCreatedMeta(seconds: t4))
            ],
            walMode: false
        )
        let postCpTel = await reader.readSession(conversationId: "conv-post-cp", conversationsDirectory: convDir.path)
        try check(postCpTel?.cacheDropCount == 0 && postCpTel?.estimatedCacheWasteUsd == 0, "Post-compaction 95% -> CHECKPOINT -> 0% -> 0% emits 0 drops & $0 waste")

        // Counterexample C (§8 #5): Idle 20m TTL expiry (95% -> 20m -> 0% -> 30s -> 0%) MUST emit 0 drops
        let idleT1 = Int(baseTime.timeIntervalSince1970)
        let idleT2 = Int(baseTime.addingTimeInterval(1_200).timeIntervalSince1970)
        let idleT3 = Int(baseTime.addingTimeInterval(1_230).timeIntervalSince1970)
        let i1 = encodeGenMetadata(stepIndices: [1], modelName: "Gemini 4 Neon", modelEnum: 1535, requestId: "id1", inputTokens: 1_000, outputTokens: 200, cacheReadTokens: 19_000, contextUsed: 20_000, contextMax: 512_000, groups: [])
        let i2 = encodeGenMetadata(stepIndices: [2], modelName: "Gemini 4 Neon", modelEnum: 1535, requestId: "id2", inputTokens: 20_000, outputTokens: 200, cacheReadTokens: 0, contextUsed: 20_000, contextMax: 512_000, groups: [])
        let i3 = encodeGenMetadata(stepIndices: [3], modelName: "Gemini 4 Neon", modelEnum: 1535, requestId: "id3", inputTokens: 20_000, outputTokens: 200, cacheReadTokens: 0, contextUsed: 20_000, contextMax: 512_000, groups: [])
        try createConversationDB(
            at: convDir.appendingPathComponent("conv-idle-ttl.db"),
            genRows: [(1, i1), (2, i2), (3, i3)],
            stepRows: [
                (1, 5, 3, encodeStepCreatedMeta(seconds: idleT1)),
                (2, 5, 3, encodeStepCreatedMeta(seconds: idleT2)),
                (3, 5, 3, encodeStepCreatedMeta(seconds: idleT3))
            ],
            walMode: false
        )
        let idleTel = await reader.readSession(conversationId: "conv-idle-ttl", conversationsDirectory: convDir.path)
        try check(idleTel?.cacheDropCount == 0 && idleTel?.estimatedCacheWasteUsd == 0, "Idle 20m TTL expiry (95% -> 20m -> 0% -> +30s 0%) emits 0 drops & $0 waste")

        // Hot cache clear + follow-up .missed within TTL MUST still emit 2 drops
        let h2 = encodeGenMetadata(stepIndices: [2], modelName: "Gemini 4 Neon", modelEnum: 1535, requestId: "h2", inputTokens: 20_000, outputTokens: 200, cacheReadTokens: 0, contextUsed: 20_000, contextMax: 512_000, groups: [])
        let h3 = encodeGenMetadata(stepIndices: [3], modelName: "Gemini 4 Neon", modelEnum: 1535, requestId: "h3", inputTokens: 20_000, outputTokens: 200, cacheReadTokens: 0, contextUsed: 20_000, contextMax: 512_000, groups: [])
        try createConversationDB(
            at: convDir.appendingPathComponent("conv-hot-missed.db"),
            genRows: [(1, i1), (2, h2), (3, h3)],
            stepRows: [
                (1, 5, 3, encodeStepCreatedMeta(seconds: idleT1)),
                (2, 5, 3, encodeStepCreatedMeta(seconds: idleT1 + 50)),
                (3, 5, 3, encodeStepCreatedMeta(seconds: idleT1 + 90))
            ],
            walMode: false
        )
        let hotTel = await reader.readSession(conversationId: "conv-hot-missed", conversationsDirectory: convDir.path)
        try check(hotTel?.cacheDropCount == 2 && hotTel?.recentCacheDrops.map(\.kind).sorted { "\($0)" < "\($1)" }.count == 2,
                  "Hot cache clear (50s) + follow-up missed (90s) within TTL still detects 2 drops")
    }

    // MARK: - 3c. Explicit 80-Conversation Sampling Truncation Indicator ([P2] #5)

    private static func testSummarySamplingTruncationIndicator(root: URL) async throws {
        let home = root.appendingPathComponent("home-truncate", isDirectory: true)
        let convDir = home.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)

        let now = Date()
        let ts = Int(now.timeIntervalSince1970)
        let sampleGen = encodeGenMetadata(stepIndices: [1], modelName: "Gemini 4 Neon", modelEnum: 1535, requestId: "s1", inputTokens: 100, outputTokens: 10, cacheReadTokens: 0, contextUsed: 100, contextMax: 512_000, groups: [])
        let stepMeta = encodeStepCreatedMeta(seconds: ts)

        for idx in 1...80 {
            try createConversationDB(
                at: convDir.appendingPathComponent("conv-cap-\(idx).db"),
                genRows: [(1, sampleGen)],
                stepRows: [(1, 5, 3, stepMeta)],
                walMode: false
            )
        }
        let reader = AntigravityTelemetryInsightsReader()
        let sum80 = await reader.readSummary(homeDirectory: home.path, windowDays: 7, now: now)
        try check(sum80.scannedConversations == 80 && sum80.totalMatchingConversations == 80 && !sum80.isSampleTruncated,
                  "80 DBs -> scanned=80, totalMatching=80, isSampleTruncated=false")

        try createConversationDB(
            at: convDir.appendingPathComponent("conv-cap-81.db"),
            genRows: [(1, sampleGen)],
            stepRows: [(1, 5, 3, stepMeta)],
            walMode: false
        )
        let sum81 = await reader.readSummary(homeDirectory: home.path, windowDays: 7, now: now)
        try check(sum81.scannedConversations == 80 && sum81.totalMatchingConversations == 81 && sum81.isSampleTruncated,
                  "81 DBs -> scanned=80, totalMatching=81, isSampleTruncated=true")
    }

    // MARK: - 4. Context Base Overhead + Burn Rate + ~5m TTL

    private static func testContextOverheadBurnRateAndTTL(root: URL) async throws {
        let convDir = root.appendingPathComponent("conv-ctx", isDirectory: true)
        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)

        let reqDate = Date(timeIntervalSince1970: 1_800_000_000)
        let groups: [(String, Int, [(String, Int)])] = [
            ("Tools", 10_000, [("run_command", 3_000), ("read_file", 1_200)]),
            ("Skills", 9_000, [("skills", 9_000)]),
            ("System Prompt", 5_000, [("guidelines", 2_000)]),
            ("Rules", 6_000, [("user_rules", 6_000)]),
            ("Chat Messages", 370_000, [("10: USER_INPUT", 1_000)])
        ]
        let g1 = encodeGenMetadata(stepIndices: [1], modelName: "Gemini 4 Neon", modelEnum: 1535, requestId: "c1", inputTokens: 1_000, outputTokens: 100, cacheReadTokens: 10_000, contextUsed: 380_000, contextMax: 512_000, groups: groups)
        let g2 = encodeGenMetadata(stepIndices: [2], modelName: "Gemini 4 Neon", modelEnum: 1535, requestId: "c2", inputTokens: 1_000, outputTokens: 100, cacheReadTokens: 20_000, contextUsed: 400_000, contextMax: 512_000, groups: groups)

        try createConversationDB(
            at: convDir.appendingPathComponent("conv-ctx-1.db"),
            genRows: [(1, g1), (2, g2)],
            stepRows: [
                (1, 5, 3, encodeStepCreatedMeta(seconds: Int(reqDate.timeIntervalSince1970) - 60)),
                (2, 5, 3, encodeStepCreatedMeta(seconds: Int(reqDate.timeIntervalSince1970)))
            ],
            walMode: false
        )

        let reader = AntigravityTelemetryInsightsReader()
        guard let tel = await reader.readSession(conversationId: "conv-ctx-1", conversationsDirectory: convDir.path, now: reqDate) else {
            throw Failure("Expected telemetry for conv-ctx-1")
        }
        guard let ctx = tel.contextBreakdown else { throw Failure("Missing contextBreakdown") }
        try check(ctx.baseOverheadTokens == 30_000, "Base overhead = Tools+Skills+System+Rules = 30,000")
        try check(ctx.chatTokens == 370_000, "Chat tokens = 370,000")
        try check(ctx.overheadGroups.first?.label == "Tools", "Overhead groups sorted heaviest-first")
        try check(ctx.burnPerTurnTokens == 20_000, "Burn per turn = +20,000 tokens")
        // 80% of 512,000 = 409,600; 409,600 - 400,000 = 9,600 -> 1 turn left
        try check(ctx.estimatedTurnsToWarn == 1, "Estimated turns to 80% warning == 1")
        try check(tel.cacheTTLRemaining(at: reqDate.addingTimeInterval(90)) == 210, "TTL at +90s == 210s")
        try check(tel.cacheTTLRemaining(at: reqDate.addingTimeInterval(400)) == 0, "TTL at +400s == 0s")
        try check(tel.cacheTTLRemaining(at: reqDate.addingTimeInterval(-10)) == nil, "Future clock skew >5s returns nil")
    }

    // MARK: - 5. WAL Read-Only Hash Preservation & Symlink Confinement

    private static func testWALReadOnlyPreservationAndSymlinkConfinement(root: URL) async throws {
        let convDir = root.appendingPathComponent("conv-wal", isDirectory: true)
        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)

        let dbURL = convDir.appendingPathComponent("conv-wal-1.db")
        let walURL = URL(fileURLWithPath: dbURL.path + "-wal")
        let g1 = encodeGenMetadata(stepIndices: [1], modelName: "Gemini 4 Neon", modelEnum: 1535, requestId: "w1", inputTokens: 1_500, outputTokens: 250, cacheReadTokens: 8_500, contextUsed: 50_000, contextMax: 512_000, groups: [])
        try createConversationDB(
            at: dbURL,
            genRows: [(1, g1)],
            stepRows: [(1, 5, 3, encodeStepCreatedMeta(seconds: 1_800_000_000))],
            walMode: true
        )

        let dbHashBefore = try sha256(dbURL)
        let walExistsBefore = FileManager.default.fileExists(atPath: walURL.path)
        let walHashBefore = walExistsBefore ? try sha256(walURL) : nil

        let reader = AntigravityTelemetryInsightsReader()
        let tel = await reader.readSession(conversationId: "conv-wal-1", conversationsDirectory: convDir.path)
        try check(tel?.requestCount == 1 && tel?.inputTokens == 1_500, "Active WAL DB read succeeded with mode=ro")
        let dbHashAfter = try sha256(dbURL)
        try check(dbHashAfter == dbHashBefore, ".db SHA-256 unchanged after read")
        if let walHashBefore {
            let walHashAfter = try sha256(walURL)
            try check(walHashAfter == walHashBefore, ".db-wal SHA-256 unchanged after read")
        }

        // Symlink confinement outside conversations directory MUST fail closed -> nil
        let outsideDB = root.appendingPathComponent("outside-secret.db")
        try Data("not-allowed".utf8).write(to: outsideDB)
        let linkDB = convDir.appendingPathComponent("evil-link.db")
        try FileManager.default.createSymbolicLink(at: linkDB, withDestinationURL: outsideDB)
        let blocked = await reader.readSession(conversationId: "evil-link", conversationsDirectory: convDir.path)
        try check(blocked == nil, "Symlink escaping conversationsDirectory rejected")
    }

    // MARK: - 6. Protobuf Varint 10th-Byte Overflow & Resilience

    private static func testProtobufAndCorruptDBResilience(root: URL) async throws {
        // Construct length-delimited field 1 wrapping an overflowing 10th-byte varint (> 0x01)
        let overflowVarint = Data([0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x02])
        let corruptGen = Data([0x0A]) + encodeVarint(UInt64(overflowVarint.count + 1)) + Data([0x18]) + overflowVarint
        let convDir = root.appendingPathComponent("conv-corrupt", isDirectory: true)
        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)
        let dbURL = convDir.appendingPathComponent("conv-bad-1.db")
        try createConversationDB(at: dbURL, genRows: [(1, corruptGen)], stepRows: [], walMode: false)

        let reader = AntigravityTelemetryInsightsReader()
        let tel = await reader.readSession(conversationId: "conv-bad-1", conversationsDirectory: convDir.path)
        try check(tel != nil && tel?.requestCount == 0, "Overflowing 10th-byte varint cleanly discarded without crashing")

        // Two large valid 9-byte varint rows (> Int.max/2 each) MUST saturate cleanly without trapping
        let halfPlus = (Int.max / 2) + 1
        let gBig1 = encodeGenMetadata(stepIndices: [1], modelName: "Gemini 4 Neon", modelEnum: 1535, requestId: "big-1", inputTokens: halfPlus, outputTokens: 1, cacheReadTokens: 100, contextUsed: 0, contextMax: 0, groups: [])
        let gBig2 = encodeGenMetadata(stepIndices: [2], modelName: "Gemini 4 Neon", modelEnum: 1535, requestId: "big-2", inputTokens: halfPlus, outputTokens: 1, cacheReadTokens: 100, contextUsed: 0, contextMax: 0, groups: [])
        let bigDB = convDir.appendingPathComponent("conv-big-1.db")
        try createConversationDB(
            at: bigDB,
            genRows: [(1, gBig1), (2, gBig2)],
            stepRows: [
                (1, 5, 3, encodeStepCreatedMeta(seconds: 1_800_000_000)),
                (2, 5, 3, encodeStepCreatedMeta(seconds: 1_800_000_030))
            ],
            walMode: false
        )
        let bigTel = await reader.readSession(conversationId: "conv-big-1", conversationsDirectory: convDir.path)
        try check(bigTel?.inputTokens == Int.max, "Large varint aggregation saturates safely to Int.max without trapping")
    }

    // MARK: - 7. Read-Only Live Host Smoke Check (Optional)

    private static func testReadOnlyLiveHostSmoke() async throws {
        let hostConv = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/antigravity/conversations")
        guard FileManager.default.fileExists(atPath: hostConv.path) else {
            passed += 1
            print("  [PASS] Host live smoke skipped cleanly (no ~/.gemini/antigravity/conversations)")
            return
        }
        let summary = await AntigravityTelemetryInsightsReader.shared.readSummary(windowDays: 7)
        try check(summary.scannedConversations >= 0 && summary.estimatedCacheWasteUsd >= 0,
                  "Host read-only live summary smoke passed (scanned=\(summary.scannedConversations), reqs=\(summary.totalRequests), cp=\(summary.checkpointCount), drops=\(summary.cacheDropCount))")
    }

    // MARK: - Protobuf & SQLite Test Helpers

    private static func sha256(_ url: URL) throws -> Data {
        Data(SHA256.hash(data: try Data(contentsOf: url)))
    }

    private static func encodeVarint(_ value: UInt64) -> Data {
        var v = value
        var data = Data()
        while true {
            var byte = UInt8(v & 0x7F)
            v >>= 7
            if v != 0 { byte |= 0x80 }
            data.append(byte)
            if v == 0 { break }
        }
        return data
    }

    private static func fieldVarint(_ fieldNumber: UInt64, _ value: UInt64) -> Data {
        encodeVarint((fieldNumber << 3) | 0) + encodeVarint(value)
    }

    private static func fieldBytes(_ fieldNumber: UInt64, _ payload: Data) -> Data {
        encodeVarint((fieldNumber << 3) | 2) + encodeVarint(UInt64(payload.count)) + payload
    }

    private static func fieldString(_ fieldNumber: UInt64, _ text: String) -> Data {
        fieldBytes(fieldNumber, Data(text.utf8))
    }

    private static func encodeStepCreatedMeta(seconds: Int) -> Data {
        fieldBytes(1, fieldVarint(1, UInt64(seconds)))
    }

    private static func encodeCheckpointStepMeta(
        createdSeconds: Int,
        modelEnum: Int,
        inTok: Int,
        outTok: Int,
        cacheTok: Int,
        useFallback28: Bool
    ) -> Data {
        var data = encodeStepCreatedMeta(seconds: createdSeconds)
        var usageMsg = Data()
        if modelEnum > 0 { usageMsg.append(fieldVarint(1, UInt64(modelEnum))) }
        usageMsg.append(fieldVarint(2, UInt64(inTok)))
        usageMsg.append(fieldVarint(3, UInt64(outTok)))
        if cacheTok > 0 { usageMsg.append(fieldVarint(5, UInt64(cacheTok))) }
        if useFallback28 {
            data.append(fieldBytes(28, fieldBytes(2, usageMsg)))
        } else {
            data.append(fieldBytes(9, usageMsg))
        }
        return data
    }

    private static func encodeGenMetadata(
        stepIndices: [Int],
        modelName: String,
        modelEnum: Int,
        requestId: String,
        inputTokens: Int,
        outputTokens: Int,
        cacheReadTokens: Int,
        contextUsed: Int,
        contextMax: Int,
        groups: [(String, Int, [(String, Int)])]
    ) -> Data {
        var usage = Data()
        usage.append(fieldVarint(2, UInt64(inputTokens)))
        usage.append(fieldVarint(3, UInt64(outputTokens)))
        if cacheReadTokens > 0 { usage.append(fieldVarint(5, UInt64(cacheReadTokens))) }

        var chat = Data()
        chat.append(fieldVarint(3, UInt64(modelEnum)))
        chat.append(fieldBytes(4, usage))
        chat.append(fieldString(21, modelName))
        let reqEntry = fieldString(1, "request_id") + fieldString(2, requestId)
        chat.append(fieldBytes(20, reqEntry))

        if contextMax > 0 {
            var bd = Data()
            for (gLabel, gTok, kids) in groups {
                var gf = fieldString(1, gLabel) + fieldVarint(4, UInt64(gTok))
                for (kLabel, kTok) in kids {
                    gf.append(fieldBytes(5, fieldString(1, kLabel) + fieldVarint(3, UInt64(kTok))))
                }
                bd.append(fieldBytes(1, gf))
            }
            var ctx = fieldVarint(1, UInt64(contextUsed)) + fieldVarint(4, UInt64(contextMax))
            if !bd.isEmpty { ctx.append(fieldBytes(3, bd)) }
            chat.append(fieldBytes(9, fieldBytes(10, ctx)))
        }

        var gen = fieldBytes(1, chat)
        for sIdx in stepIndices {
            gen.append(fieldVarint(2, UInt64(sIdx)))
        }
        return gen
    }

    private static func createConversationDB(
        at url: URL,
        genRows: [(Int, Data)],
        stepRows: [(Int, Int, Int, Data)],
        walMode: Bool
    ) throws {
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK,
              let db else {
            throw Failure("Could not open SQLite at \(url.path)")
        }
        defer { sqlite3_close(db) }

        if walMode {
            guard sqlite3_exec(db, "PRAGMA journal_mode=WAL;", nil, nil, nil) == SQLITE_OK else {
                throw Failure("Failed setting WAL")
            }
        }
        let schema = """
        CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB);
        CREATE TABLE steps (idx INTEGER PRIMARY KEY, step_type INTEGER, status INTEGER, metadata BLOB);
        """
        guard sqlite3_exec(db, schema, nil, nil, nil) == SQLITE_OK else {
            throw Failure("Failed creating schema")
        }

        for (idx, data) in genRows {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "INSERT INTO gen_metadata(idx, data) VALUES (?, ?)", -1, &stmt, nil) == SQLITE_OK else {
                throw Failure("Prepare gen_metadata failed")
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, Int64(idx))
            _ = data.withUnsafeBytes { buf in
                sqlite3_bind_blob(stmt, 2, buf.baseAddress, Int32(data.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw Failure("Insert gen_metadata failed") }
        }

        for (idx, stepType, status, meta) in stepRows {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "INSERT INTO steps(idx, step_type, status, metadata) VALUES (?, ?, ?, ?)", -1, &stmt, nil) == SQLITE_OK else {
                throw Failure("Prepare steps failed")
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, Int64(idx))
            sqlite3_bind_int64(stmt, 2, Int64(stepType))
            sqlite3_bind_int64(stmt, 3, Int64(status))
            _ = meta.withUnsafeBytes { buf in
                sqlite3_bind_blob(stmt, 4, buf.baseAddress, Int32(meta.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw Failure("Insert steps failed") }
        }
    }
}
