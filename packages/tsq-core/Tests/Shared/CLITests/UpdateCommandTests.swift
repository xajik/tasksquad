import XCTest
@testable import TaskSquadCLI
@testable import TaskSquadCore

private final class FakeUpdater: SoftwareUpdater, StagedUpdate, @unchecked Sendable {
    let currentVersion = "1.0.0"
    let latest: String?, running: Bool
    private(set) var installed = false, discarded = false
    init(latest: String?, running: Bool = false) { self.latest = latest; self.running = running }
    func check(includePreviews: Bool) async throws -> AvailableUpdate? {
        let url = URL(string: "https://example.invalid/a")!
        return latest.map { AvailableUpdate(version: $0, pageURL: url, archiveName: "a", archive: url, checksum: url) }
    }
    func stage(_ update: AvailableUpdate) async throws -> any StagedUpdate { self }
    func isAppRunning() async -> Bool { running }
    func install() throws { installed = true }
    func discard() { discarded = true }
}

final class UpdateCommandTests: PlatformTestCase {
    private func run(_ arguments: [String], _ updater: FakeUpdater?) async -> (code: Int32, output: Captured) {
        let captured = Captured()
        var context = CLIContext(environment: [:], stdout: { captured.write($0, error: false) }, stderr: { captured.write($0, error: true) }, version: "1.0.0")
        context.updater = { _ in updater }
        XCTAssertTrue(TSQCommandLine.handles(["update"]))
        return (await TSQCommandLine.run(["update"] + arguments, context: context), captured)
    }

    func testCheckReportsWithoutInstalling() async {
        let updater = FakeUpdater(latest: "1.1.0")
        let (code, output) = await run(["--check"], updater)
        XCTAssertEqual(code, 0)
        XCTAssertEqual(output.stdout, "tsq 1.1.0 is available (installed: 1.0.0).\nhttps://example.invalid/a\nRun: tsq update\n")
        XCTAssertFalse(updater.installed)
        let current = await run([], FakeUpdater(latest: nil))
        XCTAssertEqual(current.output.stdout, "tsq 1.0.0 is up to date.\n")
    }

    func testInstallsAndCleansUp() async {
        let updater = FakeUpdater(latest: "1.1.0")
        let (code, output) = await run([], updater)
        XCTAssertEqual(code, 0, output.stderr)
        XCTAssertTrue(updater.installed && updater.discarded)
    }

    func testRefusesWhileTheAppIsOpenOrUnsupported() async {
        let updater = FakeUpdater(latest: "1.1.0", running: true)
        let (code, output) = await run([], updater)
        XCTAssertEqual(code, 1); XCTAssertFalse(updater.installed)
        XCTAssertTrue(output.stderr.contains("TaskSquad is open"), output.stderr)
        let unsupported = await run([], nil)
        XCTAssertEqual(unsupported.code, 1)
        XCTAssertTrue(unsupported.output.stderr.contains("can't update itself"))
    }
}
