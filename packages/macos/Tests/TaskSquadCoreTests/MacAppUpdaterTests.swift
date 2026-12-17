import XCTest
@testable import TaskSquadCore
@testable import TaskSquadMacPlatform

/// The real download, disk image, signature and swap steps on throwaway bundles.
final class MacAppUpdaterTests: PlatformTestCase {
    private var root: URL!
    private var server: LocalHTTPServer?

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("tsq-updater-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDown() async throws {
        await server?.stop(); server = nil
        try? FileManager.default.removeItem(at: root)
    }

    private func app(_ path: String, id: String, version: String) async throws -> URL {
        let bundle = root.appendingPathComponent(path), binary = bundle.appendingPathComponent("Contents/MacOS/TaskSquad")
        try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: binary)
        let info = ["CFBundleIdentifier": id, "CFBundleExecutable": "TaskSquad", "CFBundlePackageType": "APPL", "TSQVersion": version]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: bundle.appendingPathComponent("Contents/Info.plist"))
        try await MacAppUpdater.tool("/usr/bin/codesign", ["--force", "--sign", "-", bundle.path]).require("codesign")
        return bundle
    }

    /// Serves one release, claimed as 1.1.0, containing the given app.
    private func updater(id: String = "ai.tasksquad.test", version: String = "1.1.0", tamper: Bool = false) async throws -> MacAppUpdater {
        let source = try await app("image/TaskSquad Native.app", id: id, version: version).deletingLastPathComponent()
        let image = root.appendingPathComponent("release.dmg")
        try await MacAppUpdater.tool("/usr/bin/hdiutil", ["create", "-quiet", "-volname", "TSQTest", "-srcfolder", source.path, "-format", "UDZO", image.path]).require("hdiutil")
        let sum = try MacAppUpdater.sha256(image), data = try Data(contentsOf: image) + (tamper ? Data([0]) : Data())
        let name = "TaskSquad-Native-1.1.0.dmg"
        let created = try LocalHTTPServer { request in
            let base = "http://" + (request.headers.first { $0.key.lowercased() == "host" }?.value ?? "")
            switch request.path {
            case "/feed":
                return .init(body: Data(#"[{"tag_name":"macos-v1.1.0","assets":[{"name":"\#(name)","browser_download_url":"\#(base)/dmg"},{"name":"\#(name).sha256","browser_download_url":"\#(base)/sum"}]}]"#.utf8))
            case "/dmg": return .init(body: data)
            case "/sum": return .init(body: Data("\(sum)  \(name)\n".utf8))
            default: return .init(status: 404)
            }
        }
        server = created
        let port = try await created.start()
        let installed = try await app("Applications/TaskSquad Native.app", id: "ai.tasksquad.test", version: "1.0.0")
        return try XCTUnwrap(MacAppUpdater(version: "1.0.0", executable: installed.appendingPathComponent("Contents/MacOS/TaskSquad"),
                                           environment: ["TSQ_UPDATE_FEED": "http://127.0.0.1:\(port)/feed"]))
    }

    private func installedVersion(_ updater: MacAppUpdater) -> String? { MacAppUpdater.info(updater.bundle)["TSQVersion"] as? String }
    private func files(_ updater: MacAppUpdater) throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: updater.bundle.deletingLastPathComponent().path) }

    func testReplacesTheInstalledApp() async throws {
        let updater = try await updater()
        let checked = try await updater.check(includePreviews: false)
        let update = try XCTUnwrap(checked)
        let staged = try await updater.stage(update)
        XCTAssertEqual(installedVersion(updater), "1.0.0", "staging must not change the installed app")
        try staged.install(); staged.discard()
        XCTAssertEqual(installedVersion(updater), "1.1.0")
        XCTAssertEqual(try files(updater), ["TaskSquad Native.app"])
        let running = await updater.isAppRunning()
        XCTAssertFalse(running)
    }

    private func assertRejected(_ updater: MacAppUpdater, _ reason: String) async throws {
        let checked = try await updater.check(includePreviews: false)
        do { _ = try await updater.stage(XCTUnwrap(checked)); XCTFail("accepted: \(reason)") }
        catch { XCTAssertTrue(error.localizedDescription.contains(reason), error.localizedDescription) }
        XCTAssertEqual(installedVersion(updater), "1.0.0")
        XCTAssertEqual(try files(updater), ["TaskSquad Native.app"])
    }
    func testRejectsTamperedDownload() async throws { try await assertRejected(updater(tamper: true), "checksum") }
    func testRejectsDifferentApp() async throws { try await assertRejected(updater(id: "com.example.other"), "different app") }
    func testRejectsWrongVersion() async throws { try await assertRejected(updater(version: "1.0.9"), "does not contain version 1.1.0") }

    func testFailedSwapPutsTheOldAppBack() async throws {
        let updater = try await updater()
        let checked = try await updater.check(includePreviews: false)
        let staged = try await updater.stage(XCTUnwrap(checked))
        staged.discard() // the new app is gone, so the second rename can't work
        XCTAssertThrowsError(try staged.install())
        XCTAssertEqual(installedVersion(updater), "1.0.0")
    }

    func testVersionIsFoundThroughACommandLineLink() async throws {
        let executable = try await app("App.app", id: "x", version: "1.2.3").appendingPathComponent("Contents/MacOS/TaskSquad")
        let link = root.appendingPathComponent("tsq")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: executable)
        XCTAssertEqual(MacAppUpdater.bundledVersion(executable: link), "1.2.3")
        XCTAssertEqual(MacAppUpdater(version: "1.2.3", executable: link)?.bundle.lastPathComponent, "App.app")
        XCTAssertNil(MacAppUpdater.bundledVersion(executable: URL(fileURLWithPath: "/usr/bin/true")))
    }

    func testOnlyReleasedAppBundlesCanUpdate() async throws {
        let executable = try await app("Dev.app", id: "x", version: "1.0.0").appendingPathComponent("Contents/MacOS/TaskSquad")
        XCTAssertNil(MacAppUpdater(version: "dev", executable: executable))
        XCTAssertNil(MacAppUpdater(version: "1.0.0", executable: URL(fileURLWithPath: "/usr/bin/true")))
        XCTAssertNotNil(MacAppUpdater(version: "1.0.0", executable: executable))
    }
}
