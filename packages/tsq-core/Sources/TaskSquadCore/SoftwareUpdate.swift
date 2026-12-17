import Foundation

/// A release version: `X.Y.Z`, or `X.Y.Z-preview.N` for a preview of it.
public struct ReleaseVersion: Comparable, Sendable, CustomStringConvertible {
    public let description: String
    private let numbers: [Int]
    public var isPreview: Bool { numbers[3] != .max }

    /// nil for development builds and anything else that is not a release.
    public init?(_ string: String) {
        let parts = string.components(separatedBy: "-preview.")
        guard parts.count <= 2 else { return nil }
        func number(_ s: some StringProtocol) -> Int? { !s.isEmpty && s.allSatisfy({ $0.isASCII && $0.isNumber }) ? Int(s) : nil }
        let core = parts[0].split(separator: ".", omittingEmptySubsequences: false).compactMap(number)
        guard core.count == 3, parts[0].filter({ $0 == "." }).count == 2 else { return nil }
        var preview = Int.max // a release comes after its previews
        if parts.count == 2 { guard let n = number(parts[1]) else { return nil }; preview = n }
        numbers = core + [preview]; description = string
    }
    public static func == (a: Self, b: Self) -> Bool { a.numbers == b.numbers }
    public static func < (a: Self, b: Self) -> Bool { a.numbers.lexicographicallyPrecedes(b.numbers) }
}

/// A newer release of this app and the files needed to install it.
public struct AvailableUpdate: Equatable, Sendable {
    public let version: String
    public let pageURL: URL?
    public let archiveName: String
    public let archive: URL
    public let checksum: URL
    public init(version: String, pageURL: URL?, archiveName: String, archive: URL, checksum: URL) {
        self.version = version; self.pageURL = pageURL; self.archiveName = archiveName; self.archive = archive; self.checksum = checksum
    }
}

public struct UpdateError: LocalizedError, Equatable {
    public let errorDescription: String?
    public init(_ message: String) { errorDescription = message }
}

/// Finds and installs updates of the running app (Go: packages/daemon/update).
public protocol SoftwareUpdater: Sendable {
    var currentVersion: String { get }
    func check(includePreviews: Bool) async throws -> AvailableUpdate?
    /// Downloads and verifies an update without touching the installed app.
    func stage(_ update: AvailableUpdate) async throws -> any StagedUpdate
    /// True when the app itself is open, not only this command.
    func isAppRunning() async -> Bool
}

public protocol StagedUpdate: Sendable {
    /// Replaces the installed app, putting the old one back on failure.
    func install() throws
    func discard()
}

/// The GitHub release list. Native releases are tagged `macos-vX.Y.Z`; plain `v*` tags are the Go daemon's.
public enum UpdateFeed {
    public static let tagPrefix = "macos-v"
    public static let defaultURL = "https://api.github.com/repos/xajik/tasksquad/releases?per_page=100"

    private struct Release: Decodable {
        struct Asset: Decodable { let name: String; let browser_download_url: String }
        let tag_name: String
        let draft: Bool?
        let html_url: String?
        let assets: [Asset]
    }

    /// The highest version above `current` that has both the archive and its `.sha256`.
    public static func newest(in data: Data, above current: ReleaseVersion, includePreviews: Bool,
                              archiveName: (String) -> String) throws -> AvailableUpdate? {
        var best = current, found: AvailableUpdate?
        for release in try JSONDecoder().decode([Release].self, from: data) where release.draft != true && release.tag_name.hasPrefix(tagPrefix) {
            guard let version = ReleaseVersion(String(release.tag_name.dropFirst(tagPrefix.count))), version > best,
                  includePreviews || !version.isPreview else { continue }
            let name = archiveName(version.description)
            func url(_ asset: String) -> URL? { release.assets.first { $0.name == asset }.flatMap { URL(string: $0.browser_download_url) } }
            guard let archive = url(name), let checksum = url(name + ".sha256") else { continue }
            let page = release.html_url.flatMap(URL.init(string:)).flatMap { $0.scheme == "https" && $0.host == "github.com" ? $0 : nil }
            best = version
            found = AvailableUpdate(version: version.description, pageURL: page, archiveName: name, archive: archive, checksum: checksum)
        }
        return found
    }

    /// Reads a `<sha256>  <file>` line, as shasum writes it.
    public static func checksum(in text: String, for name: String) throws -> String {
        for line in text.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            guard fields.count == 2, fields[1] == name || fields[1] == "*" + name else { continue }
            let sum = fields[0].lowercased()
            if sum.utf8.count == 64, sum.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) { return sum }
        }
        throw UpdateError("No valid checksum is published for \(name).")
    }
}
