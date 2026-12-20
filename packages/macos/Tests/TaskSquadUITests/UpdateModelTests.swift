import AppKit
import SwiftUI
import XCTest
@testable import TaskSquad
@testable import TaskSquadCore
import TaskSquadPortal

private final class FakeUpdater: SoftwareUpdater, StagedUpdate, @unchecked Sendable {
    let currentVersion = "1.0.0"
    var latest: String? = "1.1.0"
    var failure: UpdateError?
    private(set) var installs = 0, discards = 0
    func check(includePreviews: Bool) async throws -> AvailableUpdate? {
        let url = URL(string: "https://github.com/xajik/tasksquad/releases")!
        return latest.map { AvailableUpdate(version: $0, pageURL: url, archiveName: "a", archive: url, checksum: url) }
    }
    func stage(_ update: AvailableUpdate) async throws -> any StagedUpdate { self }
    func isAppRunning() async -> Bool { true }
    func install() throws { if let failure { throw failure }; installs += 1 }
    func discard() { discards += 1 }
}

@MainActor final class UpdateModelTests: PlatformTestCase {
    private var defaults: UserDefaults!
    private var suite = ""
    override func setUp() async throws { suite = "ai.tasksquad.update-tests." + UUID().uuidString; defaults = UserDefaults(suiteName: suite) }
    override func tearDown() async throws { defaults.removePersistentDomain(forName: suite) }

    private func model(_ updater: FakeUpdater) -> UpdateModel {
        UpdateModel(version: "1.0.0", updater: updater, defaults: defaults, idlePoll: .milliseconds(5))
    }
    private func until(_ what: String, _ condition: () -> Bool) async throws {
        let end = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition(), ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition(), what)
    }

    func testClickInstallsOnlyOnceTasksFinishThenReopens() async throws {
        let updater = FakeUpdater(), updates = model(updater)
        var idle = false, reopened = 0, released = 0
        updates.host = .init(hold: { idle }, release: { released += 1 }, reopen: { reopened += 1 })
        await updates.check()
        XCTAssertTrue(updates.showsBanner && updates.canInstall)
        updates.install()
        try await until("waits for tasks") { updates.phase == .waiting }
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(updater.installs, 0)
        idle = true
        try await until("reopens") { reopened == 1 && !updates.isInstalling }
        XCTAssertEqual(updater.installs, 1); XCTAssertEqual(updater.discards, 1); XCTAssertEqual(released, 0)
        XCTAssertFalse(updates.showsBanner)
    }

    func testFailureRestartsTheDaemonAndCanBeRetried() async throws {
        let updater = FakeUpdater(), updates = model(updater)
        var released = 0, reopened = 0
        updates.host = .init(hold: { true }, release: { released += 1 }, reopen: { reopened += 1 })
        updater.failure = UpdateError("Disk full.")
        await updates.check(); updates.install()
        try await until("fails") { updates.phase.isFailure && !updates.isInstalling }
        XCTAssertEqual(released, 1); XCTAssertEqual(reopened, 0)
        XCTAssertEqual(updates.message, "TaskSquad 1.1.0 was not installed. Disk full.")
        updater.failure = nil; updates.install()
        try await until("retry") { reopened == 1 }
    }

    func testCancelWhileWaitingKeepsTheUpdateAvailable() async throws {
        let updater = FakeUpdater(), updates = model(updater)
        updates.host = .init(hold: { false }, release: {}, reopen: { XCTFail("reopened") })
        await updates.check(); updates.install()
        try await until("waits") { updates.phase == .waiting }
        updates.cancel()
        try await until("cancels") { !updates.isInstalling }
        XCTAssertEqual(updates.phase, .idle); XCTAssertTrue(updates.canInstall)
        XCTAssertEqual(updater.installs, 0); XCTAssertEqual(updater.discards, 1)
    }

    func testLaterHidesOnlyThatVersion() async {
        let updater = FakeUpdater(), updates = model(updater)
        await updates.check(); updates.dismiss()
        XCTAssertFalse(updates.showsBanner); XCTAssertTrue(updates.canInstall, "menus still offer it")
        let relaunched = model(updater)
        await relaunched.check(); XCTAssertFalse(relaunched.showsBanner)
        updater.latest = "1.2.0"
        await relaunched.check(); XCTAssertTrue(relaunched.showsBanner)
    }

    func testRendersBannerAndSettings() async throws {
        _ = NSApplication.shared
        let updates = model(FakeUpdater()), control = ControlPanelModel(paths: TaskSquadPaths(home: FileManager.default.temporaryDirectory.appendingPathComponent("tsq-preview-fixture")), loadSavedAccount: false, updates: updates)
        let customer = CustomerWorkspaceModel(defaults: defaults)
        await updates.check()
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            try render(ThisMacWindow(control: control, customer: customer, initialSection: .tools), name: "update-banner-" + name, appearance: appearance, size: NSSize(width: 1000, height: 600))
        }
        try render(SettingsView(control: control, customer: customer), name: "settings-updates", appearance: .aqua, size: NSSize(width: 520, height: 760))
        updates.host = .init(hold: { false }, release: {}, reopen: {})
        updates.install()
        try await until("waits") { updates.phase == .waiting }
        try render(UpdateBanner(updates: updates), name: "update-banner-waiting", appearance: .aqua, size: NSSize(width: 900, height: 60))
        updates.cancel()
    }

    private func render<V: View>(_ value: V, name: String, appearance: NSAppearance.Name, size: NSSize) throws {
        let view = NSHostingView(rootView: value.background(Color(nsColor: .windowBackgroundColor)))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = view
        defer { window.contentView = nil }
        view.appearance = NSAppearance(named: appearance)
        view.frame = NSRect(origin: .zero, size: size)
        view.layoutSubtreeIfNeeded(); RunLoop.current.run(until: Date().addingTimeInterval(0.1)); view.layoutSubtreeIfNeeded()
        guard let directory = ProcessInfo.processInfo.environment["TSQ_UI_ARTIFACTS"] else { return }
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: directory).appendingPathComponent(name + ".png"))
    }
}
