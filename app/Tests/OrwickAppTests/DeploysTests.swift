import XCTest
@testable import OrwickApp

final class DeploysTests: XCTestCase {
    private func fixture() throws -> Data {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "deploy-status", withExtension: "json", subdirectory: "Fixtures"))
        return try Data(contentsOf: url)
    }

    func testDecodesStatus() throws {
        let report = try XCTUnwrap(DeployReport.decode(fixture()))
        XCTAssertEqual(report.items.count, 2)
        let item = report.items[0]
        XCTAssertEqual(item.title, "go_bonus_management · 6.00.09 · Jenkins #371")
        XCTAssertEqual(item.state, "running")
        XCTAssertEqual(item.jenkinsLink?.absoluteString, "https://jenkinsci.secure145.com/job/ci_go_bonus_management/371/")
        XCTAssertEqual(item.run?.stages?.map(\.symbol), ["✓", "●"])
        XCTAssertEqual(item.run?.stages?.first?.duration, "5m 14s")
        XCTAssertEqual(item.prs?.first?.mine, true)
        XCTAssertEqual(item.prs?.first?.inRun, true)
        XCTAssertEqual(item.notBuiltNote, "Latest commit 90118b7 not built yet — showing run #371 (1234567)")
        XCTAssertEqual(report.items[1].error, "branch not found")
        XCTAssertNil(report.items[1].jenkinsLink)
        XCTAssertNil(report.items[1].notBuiltNote)
    }

    func testWatchKeepsItsTargetRelease() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let storage = DeployStorage(folder: folder)
        storage.saveWatch(DeployWatch(name: "GS-1", items: [DeployRef(repo: "go_a", branch: "release/6.00.09")], target: "6.00.09"))
        XCTAssertEqual(storage.loadWatches().first?.target, "6.00.09")
        // A watch saved before targets existed still loads.
        try Data(#"{"watches":[{"name":"old","items":[]}]}"#.utf8).write(to: folder.appendingPathComponent("watches.json"))
        XCTAssertEqual(storage.loadWatches(), [DeployWatch(name: "old", items: [])])
        XCTAssertEqual(DeployItem.tone(for: "no_release"), .orange)
        storage.saveWatch(DeployWatch(name: "GS-2", items: []).marked(.qa))
        XCTAssertEqual(storage.loadWatches().first { $0.name == "GS-2" }?.mark, .qa)
    }

    func testFinishedWhenNoReleaseCanMove() throws {
        let report = try XCTUnwrap(DeployReport.decode(fixture()))
        XCTAssertFalse(report.isFinished)                 // the first one is still running
        func item(_ state: String) -> DeployItem {
            DeployItem(repo: "r", branch: "release/1", jobUrl: nil, head: nil, state: state,
                       stateText: nil, run: nil, prs: nil, error: nil)
        }
        XCTAssertTrue(DeployReport(checkedAt: "", items: [item("deployed"), item("failed")]).isFinished)
        XCTAssertFalse(DeployReport(checkedAt: "", items: [item("deployed"), item("waiting_approval")]).isFinished)
        XCTAssertFalse(item("not_started").isFinished)
        XCTAssertTrue(report.items[1].isFinished)         // an item with an error can't move
    }

    func testJenkinsLinkFallsBackToJob() throws {
        let item = try XCTUnwrap(DeployReport.decode(fixture())?.items[0])
        let noRun = DeployItem(repo: "r", branch: "release/1", jobUrl: "https://j/job/ci_r/", head: nil,
                               state: "not_started", stateText: nil, run: nil, prs: nil, error: nil)
        XCTAssertEqual(noRun.jenkinsLink?.absoluteString, "https://j/job/ci_r/")
        XCTAssertNotNil(item.run)
    }

    func testStageSymbols() {
        func symbol(_ status: String) -> String { DeployStage(name: "s", status: status, durationS: nil).symbol }
        XCTAssertEqual(symbol("SUCCESS"), "✓")
        XCTAssertEqual(symbol("FAILED"), "✗")
        XCTAssertEqual(symbol("UNSTABLE"), "✗")
        XCTAssertEqual(symbol("PAUSED_PENDING_INPUT"), "⏸")
        XCTAssertEqual(symbol("IN_PROGRESS"), "●")
        XCTAssertEqual(symbol("NOT_EXECUTED"), "·")
    }

    func testStateTones() {
        XCTAssertEqual(DeployItem.tone(for: "running"), .blue)
        XCTAssertEqual(DeployItem.tone(for: "waiting_approval"), .orange)
        XCTAssertEqual(DeployItem.tone(for: "deployed"), .green)
        XCTAssertEqual(DeployItem.tone(for: "failed"), .red)
        for state in ["queued", "not_started", "aborted", "done_no_prod", "no_job"] {
            XCTAssertEqual(DeployItem.tone(for: state), .grey, state)
        }
    }

    func testWatchesRoundTrip() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("deploys-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let storage = DeployStorage(folder: folder)
        XCTAssertEqual(storage.loadWatches(), [])
        let watch = DeployWatch(name: "6.00.09 rollout", items: [DeployRef(repo: "go_a", branch: "release/6.00.09")])
        storage.saveWatch(watch)
        storage.saveWatch(DeployWatch(name: "other", items: []))
        XCTAssertEqual(storage.loadWatches(), [watch, DeployWatch(name: "other", items: [])])
        storage.saveWatch(DeployWatch(name: "other", items: [DeployRef(repo: "go_b", branch: "release/1")]))
        XCTAssertEqual(storage.loadWatches().count, 2)
        storage.deleteWatch(named: "other")
        XCTAssertEqual(storage.loadWatches(), [watch])
        let json = try String(contentsOf: folder.appendingPathComponent("watches.json"))
        XCTAssertTrue(json.contains("\"watches\""))
    }

    func testCommandOutputParsing() {
        let ok = DeployCommand.parse(Data("noise\n{\"repos\": []}\n".utf8))
        XCTAssertEqual(try? ok.get(), Data("{\"repos\": []}".utf8))
        XCTAssertEqual(DeployCommand.parse(Data("{\"error\": \"no token\"}\n".utf8)), .failure(DeployFailure(message: "no token")))
        if case .success = DeployCommand.parse(Data()) { XCTFail("empty output is a failure") }
    }
}
