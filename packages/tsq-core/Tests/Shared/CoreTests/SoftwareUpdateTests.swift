import XCTest
@testable import TaskSquadCore

final class SoftwareUpdateTests: PlatformTestCase {
    func testVersionOrderAndRejectedStrings() throws {
        let ordered = ["0.4.9", "0.4.10-preview.2", "0.4.10-preview.10", "0.4.10", "0.5.0-preview.1", "1.0.0"]
        let versions = try ordered.map { try XCTUnwrap(ReleaseVersion($0), $0) }
        XCTAssertEqual(versions.shuffled().sorted().map(\.description), ordered)
        for text in ["", "dev", "1.2", "1.2.3.4", "1..3", "1.2.3-dev", "0.1.0-preview", "1.2.3-preview.x", "v1.2.3", "1.2.-3"] {
            XCTAssertNil(ReleaseVersion(text), text)
        }
    }

    private func feed(_ releases: [(tag: String, assets: [String], draft: Bool)]) -> Data {
        let items = releases.map { release in
            let assets = release.assets.map { #"{"name":"\#($0)","browser_download_url":"https://example.invalid/\#($0)"}"# }.joined(separator: ",")
            return #"{"tag_name":"\#(release.tag)","draft":\#(release.draft),"html_url":"https://github.com/xajik/tasksquad/releases/tag/\#(release.tag)","assets":[\#(assets)]}"#
        }
        return Data("[\(items.joined(separator: ","))]".utf8)
    }

    func testPicksNewestNativeReleaseForTheChosenChannel() throws {
        func files(_ v: String) -> [String] { ["app-\(v).dmg", "app-\(v).dmg.sha256"] }
        let data = feed([("v9.9.9", files("9.9.9"), false), ("macos-v0.7.0", files("0.7.0"), true), ("macos-v0.6.0", ["app-0.6.0.dmg"], false),
                         ("macos-v0.5.1-preview.1", files("0.5.1-preview.1"), false), ("macos-v0.4.9", files("0.4.9"), false), ("macos-v0.5.0", files("0.5.0"), false)])
        func newest(_ current: String, previews: Bool) throws -> String? {
            try UpdateFeed.newest(in: data, above: XCTUnwrap(ReleaseVersion(current)), includePreviews: previews) { "app-\($0).dmg" }?.version
        }
        XCTAssertEqual(try newest("0.4.0", previews: false), "0.5.0")
        XCTAssertEqual(try newest("0.4.0", previews: true), "0.5.1-preview.1")
        XCTAssertNil(try newest("0.5.0", previews: false))
        XCTAssertNil(try newest("0.5.1", previews: true))
    }

    func testChecksumFile() throws {
        let sum = String(repeating: "ab", count: 32)
        XCTAssertEqual(try UpdateFeed.checksum(in: "\(sum.uppercased())  a.dmg\n", for: "a.dmg"), sum)
        for bad in ["\(sum)  b.dmg", "\(sum.dropLast())  a.dmg", "", "<html>"] {
            XCTAssertThrowsError(try UpdateFeed.checksum(in: bad, for: "a.dmg"), bad)
        }
    }

    func testUpdateConfiguration() throws {
        let agent = "[[agents]]\nid = 'a'\n"
        XCTAssertEqual(try DaemonConfiguration.parse(agent).update, .init())
        let custom = try DaemonConfiguration.parse("[update]\ncheck = false\nauto = true\n" + agent).update
        XCTAssertFalse(custom.check); XCTAssertTrue(custom.auto)
        XCTAssertThrowsError(try DaemonConfiguration.parse("[update]\nauto = 'yes'\n" + agent))
    }
}
