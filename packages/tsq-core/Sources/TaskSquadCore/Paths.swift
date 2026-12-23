import Foundation

public struct TaskSquadPaths: Sendable {
    public let home: URL
    public init(home: URL = TaskSquadPaths.userHome()) {
        self.home = home
    }

    /// Go's os.UserHomeDir: $HOME. The account's passwd entry is only a fallback for
    /// an unset HOME (where Go has no home at all); it differs from $HOME in
    /// containers and under sudo, and Go expands `~` and finds ~/.tasksquad via $HOME.
    public static func userHome(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let home = environment["HOME"], !home.isEmpty { return URL(fileURLWithPath: home, isDirectory: true) }
        return FileManager.default.homeDirectoryForCurrentUser
    }
    public var root: URL { home.appendingPathComponent(".tasksquad", isDirectory: true) }
    public var config: URL { root.appendingPathComponent("config.toml") }
    public var logs: URL { root.appendingPathComponent("logs", isDirectory: true) }
    public var tasks: URL { root.appendingPathComponent("tasks", isDirectory: true) }
    public var lock: URL { root.appendingPathComponent("daemon.lock") }
    /// Left by either daemon when a kill switch stopped it, until a heartbeat is not told
    /// to stop (Go: killMarker). The app does not start the daemon by itself meanwhile.
    public var killMarker: URL { root.appendingPathComponent("killed") }
    public var stoppedByKillSwitch: Bool { FileManager.default.fileExists(atPath: killMarker.path) }

    public func createRoot() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    public func deviceID() throws -> String {
        let url = root.appendingPathComponent("device-id")
        if let value = try? String(contentsOf: url, encoding: .utf8) {
            return value.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        try createRoot()
        let value = UUID().uuidString.lowercased()
        // O_EXCL prevents two first launches from replacing one another's identity.
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            if errno == EEXIST {
                return try String(contentsOf: url, encoding: .utf8)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: Data(value.utf8))
        try handle.close()
        return value
    }

    public func expandHome(_ path: String) -> String {
        guard path.hasPrefix("~/") else { return path }
        return home.appendingPathComponent(String(path.dropFirst(2))).standardizedFileURL.path
    }

    /// Go's prepareAppEnvironment: the app bundle always widens PATH; the plain CLI
    /// only when launchd started it (parent PID 1), keeping a terminal's PATH intact.
    public static func needsSearchPath(executable: String, parentPID: pid_t) -> Bool {
        let macOS = URL(fileURLWithPath: executable).deletingLastPathComponent()
        let contents = macOS.deletingLastPathComponent()
        let isBundle = macOS.lastPathComponent == "MacOS" && contents.lastPathComponent == "Contents"
            && contents.deletingLastPathComponent().path.hasSuffix(".app")
        return isBundle || parentPID == 1
    }

    /// Go's prepareAppEnvironment, called first by every entry point.
    public static func prepareEnvironment() {
        guard let executable = Bundle.main.executablePath, needsSearchPath(executable: executable, parentPID: getppid()) else { return }
        let inherited = ProcessInfo.processInfo.environment["PATH"] ?? ""
        setenv("PATH", TaskSquadPaths().searchPath(executable: executable, inherited: inherited), 1)
    }

    public func searchPath(executable: String, inherited: String) -> String {
        let candidates = [URL(fileURLWithPath: executable).deletingLastPathComponent().path]
            + inherited.components(separatedBy: ":")
            + ["/opt/homebrew/bin", "/usr/local/bin", home.path + "/.local/bin",
               home.path + "/.bun/bin", home.path + "/.cargo/bin", home.path + "/.opencode/bin"]
            + nodeToolPaths()
            + ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        var seen = Set<String>()
        return candidates.filter { $0.hasPrefix("/") && seen.insert($0).inserted }.joined(separator: ":")
    }

    /// Global npm CLIs (pi, codex, opencode) commonly live under a Node
    /// version manager that only an interactive shell puts on PATH. Finder
    /// launches never run that shell, so list the managers' bin folders directly.
    private func nodeToolPaths() -> [String] {
        let versions = home.appendingPathComponent(".nvm/versions/node", isDirectory: true)
        let installed = ((try? FileManager.default.contentsOfDirectory(atPath: versions.path)) ?? [])
            .filter { $0.hasPrefix("v") }
            .sorted { $0.compare($1, options: .numeric) == .orderedDescending } // newest first
            .map { versions.path + "/" + $0 + "/bin" }
        return installed + [home.path + "/.volta/bin", home.path + "/Library/pnpm",
                            home.path + "/.npm-global/bin", home.path + "/.yarn/bin"]
    }
}

/// Uses the same inode and BSD flock protocol as app_darwin.go. Never unlink this file.
public final class DaemonLock {
    private let descriptor: Int32
    public init(paths: TaskSquadPaths) throws {
        try paths.createRoot()
        let fd = open(paths.lock.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            close(fd)
            throw LockError.unavailable(code)
        }
        descriptor = fd
    }
    deinit { close(descriptor) }

    public enum LockError: LocalizedError {
        case unavailable(Int32)
        public var errorDescription: String? {
            "TaskSquad is already running, or its daemon lock is unavailable. Quit the running app or CLI daemon before starting another."
        }
    }
}
