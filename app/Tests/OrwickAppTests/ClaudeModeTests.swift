import XCTest
@testable import OrwickApp

final class ClaudeModeTests: XCTestCase {
    private let uuid = "0b5f6c1e-2d3a-4e5f-8a9b-1c2d3e4f5a6b"

    func testClaudeNewRunUsesSessionID() {
        XCTAssertEqual(Session.commandLine(kind: .claude, id: uuid, resume: false, related: [URL(fileURLWithPath: "/x")]),
                       "exec claude --session-id '\(uuid)'")
    }

    func testClaudeResume() {
        XCTAssertEqual(Session.commandLine(kind: .claude, id: uuid, resume: true, related: []),
                       "exec claude --resume '\(uuid)'")
    }

    func testOrwickCommandsAreUnchanged() {
        let id = "2026-11-12_114105_a3f9"
        XCTAssertEqual(Session.commandLine(kind: .orwick, id: id, resume: false, related: [URL(fileURLWithPath: "/a b")]),
                       "exec orwick --session-id '\(id)' --related '/a b'")
        XCTAssertEqual(Session.commandLine(kind: .orwick, id: id, resume: true, related: []),
                       "exec orwick --resume '\(id)'")
    }

    func testTranscriptIsFoundInAnyProjectFolder() throws {
        let projects = FileManager.default.temporaryDirectory.appendingPathComponent("claude-\(UUID().uuidString)")
        let other = projects.appendingPathComponent("-Users-me-other", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: projects) }

        XCTAssertFalse(Session.claudeTranscriptExists(uuid, projects: projects))
        try Data().write(to: other.appendingPathComponent("\(uuid).jsonl"))
        XCTAssertTrue(Session.claudeTranscriptExists(uuid, projects: projects))
        XCTAssertFalse(Session.claudeTranscriptExists("another-id", projects: projects))
    }

    func testMissingProjectsFolderMeansNoTranscript() {
        XCTAssertFalse(Session.claudeTranscriptExists(uuid, projects: URL(fileURLWithPath: "/nonexistent-\(UUID().uuidString)")))
    }
}
