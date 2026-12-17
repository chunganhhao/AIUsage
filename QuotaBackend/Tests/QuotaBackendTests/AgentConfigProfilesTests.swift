import XCTest
@testable import QuotaBackend

final class AgentConfigProfilesTests: XCTestCase {
    func testDisablingRelativeSkillLinkDoesNotMarkItBroken() throws {
        let files = FileManager.default
        let home = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: home) }

        let store = AgentMCPStore(home: home, platform: .codex)
        let profiles = AgentConfigProfiles(mcp: store)
        let source = store.skillsURL.appendingPathComponent("example")
        let target = home.appendingPathComponent(".codex/shared/example")
        try files.createDirectory(at: store.skillsURL, withIntermediateDirectories: true)
        try files.createDirectory(at: target, withIntermediateDirectories: true)
        try Data().write(to: target.appendingPathComponent("SKILL.md"))
        try files.createSymbolicLink(atPath: source.path, withDestinationPath: "../shared/example")

        XCTAssertFalse(try XCTUnwrap(profiles.skills().first).broken)
        try profiles.setSkill("example", enabled: false)
        let disabled = try XCTUnwrap(profiles.skills().first)
        XCTAssertFalse(disabled.enabled)
        XCTAssertFalse(disabled.broken)

        try profiles.setSkill("example", enabled: true)
        let enabled = try XCTUnwrap(profiles.skills().first)
        XCTAssertTrue(enabled.enabled)
        XCTAssertFalse(enabled.broken)
        XCTAssertEqual(try files.destinationOfSymbolicLink(atPath: source.path), "../shared/example")
    }

    func testRepairDisabledLinkUsesItsActiveLocation() throws {
        let files = FileManager.default
        let home = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: home) }

        let store = AgentMCPStore(home: home, platform: .codex)
        let profiles = AgentConfigProfiles(mcp: store)
        let disabledRoot = store.skillsURL.appendingPathComponent(".aiusage-disabled")
        let wrongTarget = store.skillsURL.appendingPathComponent("shared/example")
        let repairedTarget = home.appendingPathComponent("replacement")
        for directory in [disabledRoot, wrongTarget, repairedTarget] {
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try Data().write(to: repairedTarget.appendingPathComponent("SKILL.md"))
        let link = disabledRoot.appendingPathComponent("example")
        try files.createSymbolicLink(atPath: link.path, withDestinationPath: "../shared/example")
        XCTAssertTrue(files.fileExists(atPath: link.path))
        XCTAssertTrue(try XCTUnwrap(profiles.skills().first).broken)

        try profiles.repairSkill("example", target: repairedTarget)
        let repaired = try XCTUnwrap(profiles.skills().first)
        XCTAssertFalse(repaired.enabled)
        XCTAssertFalse(repaired.broken)
    }
}
