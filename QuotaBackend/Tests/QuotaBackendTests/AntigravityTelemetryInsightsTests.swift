import XCTest
@testable import QuotaBackend

final class AntigravityTelemetryInsightsTests: XCTestCase {
    func testNeonModelNormalizationPreservesArgonCompatibility() {
        let neonLine = "<USER_SETTINGS_CHANGE>changed setting `Model Selection` from None to Orchestrator Gemini 4 Neon High. No need</USER_SETTINGS_CHANGE>"
        let argonLine = "<USER_SETTINGS_CHANGE>changed setting `Model Selection` from None to Orchestrator (Argon). No need</USER_SETTINGS_CHANGE>"

        XCTAssertEqual(AntigravityCostProvider.extractSelectedModel(from: neonLine), "gemini-4-neon")
        XCTAssertEqual(AntigravityCostProvider.extractSelectedModel(from: argonLine), "gemini-4-argon")
    }

    func testWireReaderRejects10thByteOverflowVarint() {
        let overflow = Data([0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x02])
        XCTAssertNil(AntigravityWireReader.readVarint(overflow, from: 0))

        let maxValid = Data([0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x01])
        let parsed = AntigravityWireReader.readVarint(maxValid, from: 0)
        XCTAssertEqual(parsed?.0, UInt64.max)
    }

    func testCacheDropDetectionExcludesPostCompactionTurnsAndComputesWaste() {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let gens = [
            AntigravityTelemetryInsightsReader.RawGeneration(
                index: 1, stepIndices: [1], minStepIndex: 1, maxStepIndex: 1,
                timestamp: t0, model: "gemini-4-neon", modelEnum: 1535, requestId: "r1",
                error: "", inputTokens: 1_000, cacheReadTokens: 19_000, outputTokens: 200,
                contextUsedTokens: 20_000, contextMaxTokens: 512_000, contextGroups: []
            ),
            AntigravityTelemetryInsightsReader.RawGeneration(
                index: 2, stepIndices: [2], minStepIndex: 2, maxStepIndex: 2,
                timestamp: t0.addingTimeInterval(60), model: "gemini-4-neon", modelEnum: 1535, requestId: "r2",
                error: "", inputTokens: 20_000, cacheReadTokens: 0, outputTokens: 200,
                contextUsedTokens: 25_000, contextMaxTokens: 512_000, contextGroups: []
            ),
            AntigravityTelemetryInsightsReader.RawGeneration(
                index: 3, stepIndices: [4], minStepIndex: 4, maxStepIndex: 4,
                timestamp: t0.addingTimeInterval(120), model: "gemini-4-neon", modelEnum: 1535, requestId: "r3",
                error: "", inputTokens: 20_000, cacheReadTokens: 0, outputTokens: 200,
                contextUsedTokens: 22_000, contextMaxTokens: 512_000, contextGroups: []
            )
        ]

        let drops = AntigravityTelemetryInsightsReader.detectCacheDrops(
            conversationId: "conv-test",
            generations: gens,
            checkpointSteps: [3]
        )
        XCTAssertEqual(drops.count, 1)
        XCTAssertEqual(drops.first?.kind, .cleared)
        XCTAssertEqual(drops.first?.estimatedWasteUsd ?? -1, 0.057, accuracy: 0.0001)
    }

    func testCacheTTLRemainingBounds() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let tel = AntigravitySessionTelemetry(
            conversationId: "conv-ttl",
            model: "gemini-4-neon",
            requestCount: 1,
            inputTokens: 1_000,
            cacheReadTokens: 10_000,
            outputTokens: 200,
            cacheHitPercent: 90.9,
            latestRequestAt: now,
            cacheTTLSeconds: 300,
            checkpointCount: 0,
            checkpointTotalTokens: 0,
            cacheDropCount: 0,
            estimatedCacheWasteUsd: 0,
            recentCacheDrops: [],
            contextBreakdown: nil
        )
        XCTAssertEqual(tel.cacheTTLRemaining(at: now.addingTimeInterval(45)), 255)
        XCTAssertEqual(tel.cacheTTLRemaining(at: now.addingTimeInterval(350)), 0)
        XCTAssertNil(tel.cacheTTLRemaining(at: now.addingTimeInterval(-10)))
    }

    func testColdStartAndPostCompactionResetDoNotEmitMissedDrops() {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let coldGens = [
            AntigravityTelemetryInsightsReader.RawGeneration(
                index: 1, stepIndices: [1], minStepIndex: 1, maxStepIndex: 1,
                timestamp: t0, model: "gemini-4-neon", modelEnum: 1535, requestId: "c1",
                error: "", inputTokens: 20_000, cacheReadTokens: 0, outputTokens: 200,
                contextUsedTokens: 20_000, contextMaxTokens: 512_000, contextGroups: []
            ),
            AntigravityTelemetryInsightsReader.RawGeneration(
                index: 2, stepIndices: [2], minStepIndex: 2, maxStepIndex: 2,
                timestamp: t0.addingTimeInterval(30), model: "gemini-4-neon", modelEnum: 1535, requestId: "c2",
                error: "", inputTokens: 20_000, cacheReadTokens: 0, outputTokens: 200,
                contextUsedTokens: 20_000, contextMaxTokens: 512_000, contextGroups: []
            ),
            AntigravityTelemetryInsightsReader.RawGeneration(
                index: 3, stepIndices: [3], minStepIndex: 3, maxStepIndex: 3,
                timestamp: t0.addingTimeInterval(60), model: "gemini-4-neon", modelEnum: 1535, requestId: "c3",
                error: "", inputTokens: 2_000, cacheReadTokens: 18_000, outputTokens: 200,
                contextUsedTokens: 22_000, contextMaxTokens: 512_000, contextGroups: []
            )
        ]
        XCTAssertTrue(AntigravityTelemetryInsightsReader.detectCacheDrops(conversationId: "cold", generations: coldGens, checkpointSteps: []).isEmpty)

        let postCompactionGens = [
            AntigravityTelemetryInsightsReader.RawGeneration(
                index: 1, stepIndices: [1], minStepIndex: 1, maxStepIndex: 1,
                timestamp: t0, model: "gemini-4-neon", modelEnum: 1535, requestId: "p1",
                error: "", inputTokens: 1_000, cacheReadTokens: 19_000, outputTokens: 200,
                contextUsedTokens: 20_000, contextMaxTokens: 512_000, contextGroups: []
            ),
            AntigravityTelemetryInsightsReader.RawGeneration(
                index: 2, stepIndices: [3], minStepIndex: 3, maxStepIndex: 3,
                timestamp: t0.addingTimeInterval(30), model: "gemini-4-neon", modelEnum: 1535, requestId: "p2",
                error: "", inputTokens: 20_000, cacheReadTokens: 0, outputTokens: 200,
                contextUsedTokens: 20_000, contextMaxTokens: 512_000, contextGroups: []
            ),
            AntigravityTelemetryInsightsReader.RawGeneration(
                index: 3, stepIndices: [4], minStepIndex: 4, maxStepIndex: 4,
                timestamp: t0.addingTimeInterval(60), model: "gemini-4-neon", modelEnum: 1535, requestId: "p3",
                error: "", inputTokens: 20_000, cacheReadTokens: 0, outputTokens: 200,
                contextUsedTokens: 20_000, contextMaxTokens: 512_000, contextGroups: []
            )
        ]
        XCTAssertTrue(AntigravityTelemetryInsightsReader.detectCacheDrops(conversationId: "post-cp", generations: postCompactionGens, checkpointSteps: [2]).isEmpty)
    }

    func testIdleTTLExpiryDoesNotEmitMissedDropWhileHotClearAndFollowupMissedStillFire() {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        // Idle 20m -> 0% -> +30s 0% MUST yield 0 drops
        let idleGens = [
            AntigravityTelemetryInsightsReader.RawGeneration(
                index: 1, stepIndices: [1], minStepIndex: 1, maxStepIndex: 1,
                timestamp: t0, model: "gemini-4-neon", modelEnum: 1535, requestId: "i1",
                error: "", inputTokens: 1_000, cacheReadTokens: 19_000, outputTokens: 200,
                contextUsedTokens: 20_000, contextMaxTokens: 512_000, contextGroups: []
            ),
            AntigravityTelemetryInsightsReader.RawGeneration(
                index: 2, stepIndices: [2], minStepIndex: 2, maxStepIndex: 2,
                timestamp: t0.addingTimeInterval(1_200), model: "gemini-4-neon", modelEnum: 1535, requestId: "i2",
                error: "", inputTokens: 20_000, cacheReadTokens: 0, outputTokens: 200,
                contextUsedTokens: 20_000, contextMaxTokens: 512_000, contextGroups: []
            ),
            AntigravityTelemetryInsightsReader.RawGeneration(
                index: 3, stepIndices: [3], minStepIndex: 3, maxStepIndex: 3,
                timestamp: t0.addingTimeInterval(1_230), model: "gemini-4-neon", modelEnum: 1535, requestId: "i3",
                error: "", inputTokens: 20_000, cacheReadTokens: 0, outputTokens: 200,
                contextUsedTokens: 20_000, contextMaxTokens: 512_000, contextGroups: []
            )
        ]
        XCTAssertTrue(AntigravityTelemetryInsightsReader.detectCacheDrops(conversationId: "idle", generations: idleGens, checkpointSteps: []).isEmpty)

        // Hot cache -> 0% (50s) -> 0% (90s) MUST emit .cleared + .missed
        let hotGens = [
            AntigravityTelemetryInsightsReader.RawGeneration(
                index: 1, stepIndices: [1], minStepIndex: 1, maxStepIndex: 1,
                timestamp: t0, model: "gemini-4-neon", modelEnum: 1535, requestId: "h1",
                error: "", inputTokens: 1_000, cacheReadTokens: 19_000, outputTokens: 200,
                contextUsedTokens: 20_000, contextMaxTokens: 512_000, contextGroups: []
            ),
            AntigravityTelemetryInsightsReader.RawGeneration(
                index: 2, stepIndices: [2], minStepIndex: 2, maxStepIndex: 2,
                timestamp: t0.addingTimeInterval(50), model: "gemini-4-neon", modelEnum: 1535, requestId: "h2",
                error: "", inputTokens: 20_000, cacheReadTokens: 0, outputTokens: 200,
                contextUsedTokens: 20_000, contextMaxTokens: 512_000, contextGroups: []
            ),
            AntigravityTelemetryInsightsReader.RawGeneration(
                index: 3, stepIndices: [3], minStepIndex: 3, maxStepIndex: 3,
                timestamp: t0.addingTimeInterval(90), model: "gemini-4-neon", modelEnum: 1535, requestId: "h3",
                error: "", inputTokens: 20_000, cacheReadTokens: 0, outputTokens: 200,
                contextUsedTokens: 20_000, contextMaxTokens: 512_000, contextGroups: []
            )
        ]
        let hotDrops = AntigravityTelemetryInsightsReader.detectCacheDrops(conversationId: "hot", generations: hotGens, checkpointSteps: [])
        XCTAssertEqual(hotDrops.map(\.kind), [.cleared, .missed])
    }

    func testParseExactJSONIntDistinguishesZeroOneTwoFromBoolAndFloats() throws {
        let jsonData = Data(#"{"z":0,"o":1,"t":2,"bt":true,"bf":false,"f1":1.5,"f2":1.0,"s":"1"}"#.utf8)
        let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: jsonData) as? [String: Any])

        XCTAssertEqual(AntigravityCostProvider.parseExactJSONInt(obj["z"]), 0)
        XCTAssertEqual(AntigravityCostProvider.parseExactJSONInt(obj["o"]), 1)
        XCTAssertEqual(AntigravityCostProvider.parseExactJSONInt(obj["t"]), 2)
        XCTAssertNil(AntigravityCostProvider.parseExactJSONInt(obj["bt"]))
        XCTAssertNil(AntigravityCostProvider.parseExactJSONInt(obj["bf"]))
        XCTAssertNil(AntigravityCostProvider.parseExactJSONInt(obj["f1"]))
        XCTAssertNil(AntigravityCostProvider.parseExactJSONInt(obj["f2"]))
        XCTAssertNil(AntigravityCostProvider.parseExactJSONInt(obj["s"]))
    }

    func testWireReaderOptionalIntDistinguishesAbsentValidAndInvalid() {
        let absent = AntigravityWireReader.optionalInt([:], 2)
        XCTAssertEqual(absent, .absent)

        let validFields: [Int: [AntigravityWireReader.Value]] = [2: [.varint(42)]]
        XCTAssertEqual(AntigravityWireReader.optionalInt(validFields, 2), .valid(42))

        let overflowFields: [Int: [AntigravityWireReader.Value]] = [2: [.varint(UInt64(Int.max) + 1)]]
        XCTAssertEqual(AntigravityWireReader.optionalInt(overflowFields, 2), .invalid)

        let wrongWireFields: [Int: [AntigravityWireReader.Value]] = [2: [.bytes(Data([0x01]))]]
        XCTAssertEqual(AntigravityWireReader.optionalInt(wrongWireFields, 2), .invalid)
    }

    func testProcessFileWithStepsSeparatesIndexedAndUnindexedTurns() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agy-steps-unit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let file = dir.appendingPathComponent("transcript.jsonl")
        let payload = """
        {"type":"PLANNER_RESPONSE","step_index":0,"created_at":"2026-11-29T01:00:00Z","input_tokens":10,"output_tokens":5,"cache_read_tokens":0}
        {"type":"PLANNER_RESPONSE","step_index":1,"created_at":"2026-11-29T01:01:00Z","input_tokens":20,"output_tokens":5,"cache_read_tokens":0}
        {"type":"PLANNER_RESPONSE","step_index":1,"created_at":"2026-11-29T01:02:00Z","input_tokens":15,"output_tokens":0,"cache_read_tokens":0}
        {"type":"PLANNER_RESPONSE","created_at":"2026-11-29T01:03:00Z","input_tokens":30,"output_tokens":10,"cache_read_tokens":0}
        """
        try Data(payload.utf8).write(to: file)

        let provider = AntigravityCostProvider(homeDirectory: dir.path, timeZone: TimeZone(secondsFromGMT: 0)!)
        let scanned = try XCTUnwrap(provider.processFileWithSteps(file.path))
        XCTAssertEqual(scanned.totalByDay["2026-11-29"]?.totalTokens, 95)
        XCTAssertEqual(scanned.indexedSteps[0]?["2026-11-29"]?.totalTokens, 15)
        XCTAssertEqual(scanned.indexedSteps[1]?["2026-11-29"]?.totalTokens, 40)
        XCTAssertEqual(scanned.indexedEntries.count, 3)
        XCTAssertEqual(scanned.unindexedByDay["2026-11-29"]?.totalTokens, 40)
    }

    func testProcessFileWithStepsTracksFallbackAndExplicitZeroVsMalformed() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agy-zero-unit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let primary = dir.appendingPathComponent("transcript.jsonl")
        let fallback = dir.appendingPathComponent("transcript_full.jsonl")
        let payload = """
        {"type":"PLANNER_RESPONSE","step_index":1,"status":"DONE","created_at":"2026-11-29T01:00:00Z","input_tokens":0,"output_tokens":0,"cache_read_tokens":0}
        {"type":"PLANNER_RESPONSE","step_index":2,"status":"ERROR","created_at":"2026-11-29T01:01:00Z","input_tokens":0,"output_tokens":0,"cache_read_tokens":0}
        {"type":"PLANNER_RESPONSE","step_index":3,"status":"DONE","created_at":"2026-11-29T01:02:00Z","input_tokens":0,"output_tokens":0}
        {"type":"PLANNER_RESPONSE","step_index":4,"status":"DONE","created_at":"2026-11-29T01:03:00Z","input_tokens":"0","output_tokens":0,"cache_read_tokens":0}
        {"type":"PLANNER_RESPONSE","step_index":5,"created_at":"2026-11-29T01:04:00Z","input_tokens":0,"output_tokens":0,"cache_read_tokens":0}
        """
        try Data(payload.utf8).write(to: primary)
        try Data(payload.utf8).write(to: fallback)

        let provider = AntigravityCostProvider(homeDirectory: dir.path, timeZone: TimeZone(secondsFromGMT: 0)!)
        let pScan = try XCTUnwrap(provider.processFileWithSteps(primary.path))
        let fScan = try XCTUnwrap(provider.processFileWithSteps(fallback.path))
        XCTAssertFalse(pScan.isFallback)
        XCTAssertTrue(fScan.isFallback)
        XCTAssertTrue(pScan.totalByDay.isEmpty)
        XCTAssertEqual(pScan.indexedEntries.map(\.stepIndex), [1])
        XCTAssertEqual(pScan.indexedEntries.first?.isExplicitZero, true)
        XCTAssertEqual(pScan.indexedEntries.first?.dayKey, "2026-11-29")
    }

    func testProcessFileWithStepsDeduplicatesSameKeyAndTracksCompletenessAndExplicitModel() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agy-dedup-unit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let file = dir.appendingPathComponent("transcript.jsonl")
        let payload = """
        {"type":"USER_INPUT","created_at":"2026-11-29T01:00:00Z","content":"<USER_SETTINGS_CHANGE>changed setting `Model Selection` from None to Gemini 4 Neon (XHigh)</USER_SETTINGS_CHANGE>"}
        {"type":"PLANNER_RESPONSE","step_index":1,"status":"DONE","created_at":"2026-11-29T01:00:00Z","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
        {"type":"PLANNER_RESPONSE","step_index":1,"status":"DONE","created_at":"2026-11-29T01:00:00Z","input_tokens":90,"output_tokens":10,"cache_read_tokens":0}
        {"type":"PLANNER_RESPONSE","step_index":2,"status":"DONE","created_at":"2026-11-29T01:01:00Z","input_tokens":40,"output_tokens":10,"cache_read_tokens":0}
        {"type":"PLANNER_RESPONSE","step_index":2,"status":"DONE","created_at":"2026-11-29T01:01:00Z","input_tokens":0,"output_tokens":0,"cache_read_tokens":0}
        {"type":"PLANNER_RESPONSE","step_index":3,"created_at":"2026-11-29T01:02:00Z","input_tokens":15}
        """
        try Data(payload.utf8).write(to: file)

        let provider = AntigravityCostProvider(homeDirectory: dir.path, timeZone: TimeZone(secondsFromGMT: 0)!)
        let scanned = try XCTUnwrap(provider.processFileWithSteps(file.path))
        XCTAssertEqual(scanned.totalByDay["2026-11-29"]?.totalTokens, 115)
        XCTAssertEqual(scanned.totalByDay["2026-11-29"]?.usageRows, 2)
        XCTAssertEqual(scanned.indexedEntries.count, 3)
        XCTAssertEqual(scanned.indexedEntries[0].hasExplicitModel, true)
        XCTAssertEqual(scanned.indexedEntries[0].hasCompleteCounters, true)
        XCTAssertEqual(scanned.indexedEntries[0].modelKey, "gemini-4-neon (Non-Proxy)")
        XCTAssertEqual(scanned.indexedEntries[1].isExplicitZero, true)
        XCTAssertEqual(scanned.indexedEntries[1].modelKey, "gemini-4-neon (Non-Proxy)")
        XCTAssertEqual(scanned.indexedEntries[2].hasCompleteCounters, false)
    }

    func testProcessFileWithStepsKeepsOriginalModelAcrossLaterMarkerAndReplay() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agy-replay-unit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let file = dir.appendingPathComponent("transcript.jsonl")
        let neonRow = #"{"type":"PLANNER_RESPONSE","step_index":1,"status":"DONE","created_at":"2026-11-29T01:00:00Z","input_tokens":70,"output_tokens":10,"cache_read_tokens":0}"#
        let payload = """
        {"type":"USER_INPUT","created_at":"2026-11-29T01:00:00Z","content":"<USER_SETTINGS_CHANGE>changed setting `Model Selection` from None to Gemini 4 Neon (XHigh)</USER_SETTINGS_CHANGE>"}
        \(neonRow)
        {"type":"USER_INPUT","created_at":"2026-11-29T01:05:00Z","content":"<USER_SETTINGS_CHANGE>changed setting `Model Selection` from Gemini 4 Neon (XHigh) to Orchestrator (Argon)</USER_SETTINGS_CHANGE>"}
        {"type":"PLANNER_RESPONSE","step_index":2,"status":"DONE","created_at":"2026-11-29T01:05:00Z","input_tokens":35,"output_tokens":5,"cache_read_tokens":0}
        \(neonRow)
        """
        try Data(payload.utf8).write(to: file)

        let provider = AntigravityCostProvider(homeDirectory: dir.path, timeZone: TimeZone(secondsFromGMT: 0)!)
        let scanned = try XCTUnwrap(provider.processFileWithSteps(file.path))
        let dayBucket = try XCTUnwrap(scanned.totalByDay["2026-11-29"])
        XCTAssertEqual(dayBucket.totalTokens, 120)
        XCTAssertEqual(dayBucket.usageRows, 2)
        XCTAssertEqual(dayBucket.models["gemini-4-neon (Non-Proxy)"]?.totalTokens, 80)
        XCTAssertEqual(dayBucket.models["gemini-4-argon (Non-Proxy)"]?.totalTokens, 40)
        XCTAssertEqual(scanned.indexedEntries[0].hasTimestampedModelEvidence, true)
        XCTAssertEqual(scanned.indexedEntries[1].hasTimestampedModelEvidence, true)
    }

    func testProcessFileWithStepsDistinguishesUndatedAndInvalidTimestampMarkers() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agy-tsmarker-unit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let file = dir.appendingPathComponent("transcript.jsonl")
        let payload = """
        {"type":"USER_INPUT","created_at":"not-a-timestamp","content":"<USER_SETTINGS_CHANGE>changed setting `Model Selection` from None to Orchestrator (Argon)</USER_SETTINGS_CHANGE>"}
        {"type":"PLANNER_RESPONSE","step_index":1,"status":"DONE","created_at":"2026-11-29T01:00:00Z","input_tokens":15,"output_tokens":5,"cache_read_tokens":0}
        {"type":"USER_INPUT","content":"<USER_SETTINGS_CHANGE>changed setting `Model Selection` from None to Gemini 4 Neon (XHigh)</USER_SETTINGS_CHANGE>"}
        {"type":"PLANNER_RESPONSE","step_index":2,"status":"DONE","created_at":"2026-11-29T01:05:00Z","input_tokens":25,"output_tokens":5,"cache_read_tokens":0}
        """
        try Data(payload.utf8).write(to: file)

        let provider = AntigravityCostProvider(homeDirectory: dir.path, timeZone: TimeZone(secondsFromGMT: 0)!)
        let scanned = try XCTUnwrap(provider.processFileWithSteps(file.path))
        XCTAssertEqual(scanned.indexedEntries.count, 2)
        XCTAssertEqual(scanned.indexedEntries[0].hasExplicitModel, false)
        XCTAssertEqual(scanned.indexedEntries[0].hasTimestampedModelEvidence, false)
        XCTAssertEqual(scanned.indexedEntries[0].modelKey, "gemini-3.8-flash (Non-Proxy)")
        XCTAssertEqual(scanned.indexedEntries[1].hasExplicitModel, true)
        XCTAssertEqual(scanned.indexedEntries[1].hasTimestampedModelEvidence, false)
        XCTAssertEqual(scanned.indexedEntries[1].modelKey, "gemini-4-neon (Non-Proxy)")
    }

    func testProcessFileWithStepsUpgradesReplayedTurnWhenStrongerCausalMarkerAppears() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agy-causal-replay-unit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let file = dir.appendingPathComponent("transcript.jsonl")
        let rowT2 = #"{"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"2026-11-29T01:02:00Z","input_tokens":70,"output_tokens":10,"cache_read_tokens":0}"#
        let payload = """
        {"type":"USER_INPUT","created_at":"2026-11-29T01:00:00Z","content":"<USER_SETTINGS_CHANGE>changed setting `Model Selection` from None to Orchestrator (Argon)</USER_SETTINGS_CHANGE>"}
        \(rowT2)
        {"type":"USER_INPUT","created_at":"2026-11-29T01:01:00Z","content":"<USER_SETTINGS_CHANGE>changed setting `Model Selection` from Orchestrator (Argon) to Gemini 4 Neon (XHigh)</USER_SETTINGS_CHANGE>"}
        \(rowT2)
        """
        try Data(payload.utf8).write(to: file)

        let provider = AntigravityCostProvider(homeDirectory: dir.path, timeZone: TimeZone(secondsFromGMT: 0)!)
        let scanned = try XCTUnwrap(provider.processFileWithSteps(file.path))
        let dayBucket = try XCTUnwrap(scanned.totalByDay["2026-11-29"])
        XCTAssertEqual(dayBucket.totalTokens, 80)
        XCTAssertEqual(dayBucket.usageRows, 1)
        XCTAssertEqual(dayBucket.models["gemini-4-neon (Non-Proxy)"]?.totalTokens, 80)
        let expectedT1Ms = Int64((SharedFormatters.parseISO8601("2026-11-29T01:01:00Z")!.timeIntervalSince1970 * 1000.0).rounded())
        XCTAssertEqual(scanned.indexedEntries.first?.modelEvidenceTimestampMs, expectedT1Ms)
    }

    func testProcessFileWithStepsIgnoresSameTimestampPostTurnMarkerAcrossReplay() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agy-tie-replay-unit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let file = dir.appendingPathComponent("transcript.jsonl")
        let rowT2 = #"{"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"2026-11-29T01:02:00Z","input_tokens":70,"output_tokens":10,"cache_read_tokens":0}"#
        let payload = """
        {"type":"USER_INPUT","created_at":"2026-11-29T01:00:00Z","content":"<USER_SETTINGS_CHANGE>changed setting `Model Selection` from None to Orchestrator (Argon)</USER_SETTINGS_CHANGE>"}
        \(rowT2)
        {"type":"USER_INPUT","created_at":"2026-11-29T01:02:00Z","content":"<USER_SETTINGS_CHANGE>changed setting `Model Selection` from Orchestrator (Argon) to Gemini 4 Neon (XHigh)</USER_SETTINGS_CHANGE>"}
        \(rowT2)
        """
        try Data(payload.utf8).write(to: file)

        let provider = AntigravityCostProvider(homeDirectory: dir.path, timeZone: TimeZone(secondsFromGMT: 0)!)
        let scanned = try XCTUnwrap(provider.processFileWithSteps(file.path))
        let dayBucket = try XCTUnwrap(scanned.totalByDay["2026-11-29"])
        XCTAssertEqual(dayBucket.totalTokens, 80)
        XCTAssertEqual(dayBucket.usageRows, 1)
        XCTAssertEqual(dayBucket.models["gemini-4-argon (Non-Proxy)"]?.totalTokens, 80)
        let expectedT0Ms = Int64((SharedFormatters.parseISO8601("2026-11-29T01:00:00Z")!.timeIntervalSince1970 * 1000.0).rounded())
        XCTAssertEqual(scanned.indexedEntries.first?.modelEvidenceTimestampMs, expectedT0Ms)
    }

    func testProcessFileWithStepsTracksHadPositiveCompleteBeforeExplicitZero() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agy-pos-zero-unit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let argonT0 = #"{"type":"USER_INPUT","created_at":"2026-11-29T01:00:00Z","content":"<USER_SETTINGS_CHANGE>changed setting `Model Selection` from None to Orchestrator (Argon)</USER_SETTINGS_CHANGE>"}"#
        let neonT1 = #"{"type":"USER_INPUT","created_at":"2026-11-29T01:01:00Z","content":"<USER_SETTINGS_CHANGE>changed setting `Model Selection` from Orchestrator (Argon) to Gemini 4 Neon (XHigh)</USER_SETTINGS_CHANGE>"}"#
        let completeT2 = #"{"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"2026-11-29T01:02:00Z","input_tokens":70,"output_tokens":10,"cache_read_tokens":0}"#
        let partialT2 = #"{"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"2026-11-29T01:02:00Z","input_tokens":25}"#
        let zeroT2 = #"{"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"2026-11-29T01:02:00Z","input_tokens":0,"output_tokens":0,"cache_read_tokens":0}"#

        let provider = AntigravityCostProvider(homeDirectory: dir.path, timeZone: TimeZone(secondsFromGMT: 0)!)

        let posToZero = dir.appendingPathComponent("pos-zero.jsonl")
        try Data(([argonT0, completeT2, neonT1, zeroT2, zeroT2].joined(separator: "\n") + "\n").utf8).write(to: posToZero)
        let scannedPos = try XCTUnwrap(provider.processFileWithSteps(posToZero.path))
        XCTAssertTrue(scannedPos.totalByDay.isEmpty)
        let posEntry = try XCTUnwrap(scannedPos.indexedEntries.first)
        XCTAssertTrue(posEntry.isExplicitZero)
        XCTAssertTrue(posEntry.hadPositiveComplete)
        XCTAssertEqual(posEntry.priorPositiveCompleteByDay?["2026-11-29"]?.totalTokens, 80)
        XCTAssertEqual(posEntry.priorPositiveCompleteByDay?["2026-11-29"]?.usageRows, 1)
        XCTAssertEqual(posEntry.modelKey, "gemini-4-neon (Non-Proxy)")

        let zeroOnly = dir.appendingPathComponent("zero-only.jsonl")
        try Data(([argonT0, zeroT2].joined(separator: "\n") + "\n").utf8).write(to: zeroOnly)
        let scannedZero = try XCTUnwrap(provider.processFileWithSteps(zeroOnly.path))
        let zeroEntry = try XCTUnwrap(scannedZero.indexedEntries.first)
        XCTAssertTrue(zeroEntry.isExplicitZero)
        XCTAssertFalse(zeroEntry.hadPositiveComplete)
        XCTAssertNil(zeroEntry.priorPositiveCompleteByDay)

        let partialToZero = dir.appendingPathComponent("partial-zero.jsonl")
        try Data(([argonT0, partialT2, zeroT2].joined(separator: "\n") + "\n").utf8).write(to: partialToZero)
        let scannedPartial = try XCTUnwrap(provider.processFileWithSteps(partialToZero.path))
        let partialEntry = try XCTUnwrap(scannedPartial.indexedEntries.first)
        XCTAssertTrue(partialEntry.isExplicitZero)
        XCTAssertFalse(partialEntry.hadPositiveComplete)
        XCTAssertNil(partialEntry.priorPositiveCompleteByDay)

        let complete120T2 = #"{"type":"PLANNER_RESPONSE","step_index":9,"status":"DONE","created_at":"2026-11-29T01:02:00Z","input_tokens":100,"output_tokens":20,"cache_read_tokens":0}"#
        let upZero = dir.appendingPathComponent("up-zero.jsonl")
        try Data(([argonT0, completeT2, complete120T2, neonT1, zeroT2].joined(separator: "\n") + "\n").utf8).write(to: upZero)
        let scannedUpZero = try XCTUnwrap(provider.processFileWithSteps(upZero.path))
        let upZeroEntry = try XCTUnwrap(scannedUpZero.indexedEntries.first)
        XCTAssertEqual(upZeroEntry.priorPositiveCompleteByDay?["2026-11-29"]?.totalTokens, 80)

        let downZero = dir.appendingPathComponent("down-zero.jsonl")
        try Data(([argonT0, complete120T2, completeT2, zeroT2].joined(separator: "\n") + "\n").utf8).write(to: downZero)
        let scannedDownZero = try XCTUnwrap(provider.processFileWithSteps(downZero.path))
        let downZeroEntry = try XCTUnwrap(scannedDownZero.indexedEntries.first)
        XCTAssertEqual(downZeroEntry.priorPositiveCompleteByDay?["2026-11-29"]?.totalTokens, 80)

        let upPositive = dir.appendingPathComponent("up-pos.jsonl")
        try Data(([argonT0, completeT2, complete120T2, neonT1].joined(separator: "\n") + "\n").utf8).write(to: upPositive)
        let scannedUpPos = try XCTUnwrap(provider.processFileWithSteps(upPositive.path))
        let upPosEntry = try XCTUnwrap(scannedUpPos.indexedEntries.first)
        XCTAssertEqual(upPosEntry.byDay["2026-11-29"]?.totalTokens, 120)
        XCTAssertEqual(upPosEntry.priorPositiveCompleteByDay?["2026-11-29"]?.totalTokens, 80)
    }
}
