import CryptoKit
import Foundation
import TaskSquadCore

/// Updates the .app this executable belongs to from its GitHub DMG: download,
/// compare the checksum, check that it is the same app with a valid signature,
/// then swap the bundle by renaming (Go: packages/daemon/update).
public struct MacAppUpdater: SoftwareUpdater {
    public let currentVersion: String
    public let bundle: URL
    private let version: ReleaseVersion
    private let feed: URL

    /// nil outside an app bundle and for development versions.
    public init?(version: String, executable: URL? = Bundle.main.executableURL,
                 environment: [String: String] = ProcessInfo.processInfo.environment) {
        guard let parsed = ReleaseVersion(version), let executable = executable?.resolvingSymlinksInPath() else { return nil }
        let contents = executable.deletingLastPathComponent().deletingLastPathComponent()
        let bundle = contents.deletingLastPathComponent()
        guard contents.lastPathComponent == "Contents", bundle.pathExtension == "app",
              let feed = URL(string: environment["TSQ_UPDATE_FEED"].flatMap { $0.isEmpty ? nil : $0 } ?? UpdateFeed.defaultURL) else { return nil }
        currentVersion = version; self.version = parsed; self.bundle = bundle; self.feed = feed
    }

    /// The release version of the app containing this executable. `Bundle.main`
    /// finds no app when `tsq` is started through its ~/.local/bin link.
    public static func bundledVersion(executable: URL? = Bundle.main.executableURL) -> String? {
        guard let contents = executable?.resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent(),
              contents.lastPathComponent == "Contents" else { return nil }
        return info(contents.deletingLastPathComponent())["TSQVersion"] as? String
    }

    public func check(includePreviews: Bool) async throws -> AvailableUpdate? {
        let file = try await download(feed)
        defer { try? FileManager.default.removeItem(at: file) }
        return try UpdateFeed.newest(in: Data(contentsOf: file), above: version, includePreviews: includePreviews) { "TaskSquad-Native-\($0).dmg" }
    }

    public func stage(_ update: AvailableUpdate) async throws -> any StagedUpdate {
        let parent = bundle.deletingLastPathComponent()
        // Beside the installed app, so the swap is a rename on one volume.
        let directory = parent.appendingPathComponent(".tasksquad-update-" + UUID().uuidString)
        do { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]) } catch {
            throw UpdateError("TaskSquad can't write to \(parent.path). Move it to your Applications folder and open it from there.")
        }
        do {
            let sums = try await download(update.checksum)
            defer { try? FileManager.default.removeItem(at: sums) }
            let expected = try UpdateFeed.checksum(in: String(contentsOf: sums, encoding: .utf8), for: update.archiveName)
            let image = directory.appendingPathComponent("update.dmg")
            let archive = try await download(update.archive)
            try FileManager.default.moveItem(at: archive, to: image)
            guard try Self.sha256(image) == expected else {
                throw UpdateError("The download does not match its published checksum. Nothing was installed.")
            }
            let staged = directory.appendingPathComponent("new.app")
            try await extractApp(from: image, to: staged, mount: directory.appendingPathComponent("mount"))
            try await verify(staged, version: update.version)
            try? FileManager.default.removeItem(at: image)
            return StagedApp(directory: directory, staged: staged, installed: bundle)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    public func isAppRunning() async -> Bool {
        guard let name = Self.info(bundle)["CFBundleExecutable"] as? String,
              let list = try? await Self.tool("/bin/ps", ["-axo", "comm="]).output else { return false }
        let main = bundle.appendingPathComponent("Contents/MacOS/" + name).path
        return list.split(separator: "\n").contains { $0.trimmingCharacters(in: .whitespaces) == main }
    }

    /// Opens the app again once this process has exited. The helper gets its own
    /// session, because launchd ends a login item's whole process group with it.
    public static func reopenAfterExit(bundle: URL, arguments: [String]) throws {
        let script = #"pid=$1; app=$2; shift 2; while kill -0 "$pid" 2>/dev/null; do sleep 0.2; done; if [ $# -gt 0 ]; then exec /usr/bin/open "$app" --args "$@"; fi; exec /usr/bin/open "$app""#
        let argv = ["/bin/sh", "-c", script, "sh", String(getpid()), bundle.path] + arguments
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))
        var pointers = argv.map { strdup($0) } + [nil]
        defer { pointers.forEach { free($0) } }
        var pid: pid_t = 0
        let status = posix_spawn(&pid, argv[0], nil, &attributes, &pointers, environ)
        guard status == 0 else { throw POSIXError(POSIXErrorCode(rawValue: status) ?? .EIO) }
    }

    // MARK: - Steps

    private func download(_ url: URL) async throws -> URL {
        guard url.scheme == "https" || feed.scheme != "https" else { throw UpdateError("Refusing to download over an insecure connection.") }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 15 * 60
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("tsq-updater", forHTTPHeaderField: "User-Agent")
        let (file, response) = try await session.download(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            try? FileManager.default.removeItem(at: file)
            throw UpdateError("The update server answered with HTTP \(status).")
        }
        return file
    }

    static func sha256(_ file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hash.update(data: chunk) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func extractApp(from image: URL, to staged: URL, mount: URL) async throws {
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: false)
        try await Self.tool("/usr/bin/hdiutil", ["attach", "-nobrowse", "-readonly", "-noautoopen", "-mountpoint", mount.path, image.path]).require("The disk image could not be opened")
        var failure: (any Error)?
        do {
            let apps = try FileManager.default.contentsOfDirectory(at: mount, includingPropertiesForKeys: nil).filter { $0.pathExtension == "app" }
            guard apps.count == 1 else { throw UpdateError("The disk image does not contain exactly one app.") }
            try await Self.tool("/usr/bin/ditto", [apps[0].path, staged.path]).require("The new app could not be copied")
        } catch { failure = error }
        // Always detach: the directory must not be deleted with the image still mounted.
        if try await Self.tool("/usr/bin/hdiutil", ["detach", mount.path]).status != 0 {
            try await Self.tool("/usr/bin/hdiutil", ["detach", "-force", mount.path]).require("The disk image could not be closed")
        }
        if let failure { throw failure }
    }

    private func verify(_ staged: URL, version: String) async throws {
        let new = Self.info(staged), old = Self.info(bundle)
        guard let id = new["CFBundleIdentifier"] as? String, id == old["CFBundleIdentifier"] as? String else {
            throw UpdateError("The disk image contains a different app.")
        }
        guard new["TSQVersion"] as? String == version else { throw UpdateError("The disk image does not contain version \(version).") }
        var arguments = ["--verify", "--deep", "--strict"]
        // Once the installed app is Developer ID signed, only the same team may replace it.
        let signature = try await Self.tool("/usr/bin/codesign", ["-dv", bundle.path]).output
        if let team = signature.firstMatch(of: /(?m)^TeamIdentifier=([A-Z0-9]{10})$/)?.1 {
            arguments.append("-R=anchor apple generic and certificate leaf[subject.OU] = \"\(team)\"")
        }
        try await Self.tool("/usr/bin/codesign", arguments + [staged.path]).require("The new app's signature is not valid")
    }

    /// Read from disk: `Bundle` caches what it has seen at a path.
    static func info(_ bundle: URL) -> [String: Any] {
        guard let data = try? Data(contentsOf: bundle.appendingPathComponent("Contents/Info.plist")) else { return [:] }
        return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] ?? [:]
    }

    struct ToolResult: Sendable {
        let status: Int32, output: String
        func require(_ message: String) throws {
            guard status == 0 else { throw UpdateError("\(message): \(output.split(separator: "\n").last ?? "exit \(status)")") }
        }
    }

    /// Runs a system tool off the caller's thread; output is stdout and stderr together.
    static func tool(_ path: String, _ arguments: [String]) async throws -> ToolResult {
        try await Task.detached {
            let process = Process(), pipe = Pipe()
            process.executableURL = URL(fileURLWithPath: path); process.arguments = arguments
            process.standardInput = FileHandle.nullDevice; process.standardOutput = pipe; process.standardError = pipe
            try process.run()
            let data = try pipe.fileHandleForReading.readToEnd() ?? Data()
            process.waitUntilExit()
            return ToolResult(status: process.terminationStatus, output: String(decoding: data, as: UTF8.self))
        }.value
    }
}

private struct StagedApp: StagedUpdate {
    let directory: URL, staged: URL, installed: URL

    func install() throws {
        let files = FileManager.default, backup = directory.appendingPathComponent("previous.app")
        try files.moveItem(at: installed, to: backup)
        do { try files.moveItem(at: staged, to: installed) } catch {
            do { try files.moveItem(at: backup, to: installed) } catch let undo {
                // Keep the only remaining copy where discard() won't delete it.
                let kept = installed.deletingLastPathComponent().appendingPathComponent("TaskSquad (previous).app")
                try? files.moveItem(at: backup, to: kept)
                throw UpdateError("The update failed and the previous version is now at \(kept.path): \(undo.localizedDescription)")
            }
            throw error
        }
    }

    func discard() { try? FileManager.default.removeItem(at: directory) }
}
