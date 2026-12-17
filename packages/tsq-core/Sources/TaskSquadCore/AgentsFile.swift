import Foundation
import Crypto

/// Makes sure the root of every agent's work directory has an AGENTS.md that tells
/// the agent which tsq commands it can use. Port of packages/daemon/agentsfile;
/// AgentsFileTests compares the output with Go byte for byte.
enum AgentsFile {
    static let fileName = "AGENTS.md"

    /// The managed section, markers included (Go: agentsfile/block.md).
    static let block = #"""
    <!-- BEGIN TASKSQUAD (managed by tsq; edits inside this block are replaced) -->
    ## TaskSquad CLI (`tsq`)

    When you run as a TaskSquad agent, use these commands to work with your project. Inside a task session they authenticate automatically through `TSQ_AGENT_TOKEN`. Never print or copy that token, and never pass an agent or project ID.

    - `tsq note create --title <text> [--tags a,b] [--file <path>]`: save a note to the project. Reads stdin without `--file`.
    - `tsq note list [--query <text>] [--limit N]` and `tsq note get <note-id>`: read project notes.
    - `tsq skill list` and `tsq skill get <name>`: read project skills.
    - `tsq skill push --name tsq-<name> --description <text> [--file <path>]`: save a reusable skill. List skills first and update an existing one instead of adding a near-duplicate.
    - `tsq memory search <query>`: search local and project memory before starting work.
    - `tsq memory push --scope local|global --category <personal|preferences|structure|architecture|events> --title <text> [--tags a,b] --file <path>`: save a durable fact. `global` shares it with the project; `local` keeps it in this directory.
    - `tsq kb search <query>`: search the knowledge base in `tsq/kb/`, if this project has one.
    - `tsq send-image --task "$TSQ_TASK_ID" <path> [--caption <text>]`: attach an image to your reply.

    Never put credentials or personal data in notes, skills or memory.
    <!-- END TASKSQUAD -->
    """# + "\n"
    private static let beginMarker = Data("<!-- BEGIN TASKSQUAD".utf8)
    private static let endMarker = Data("<!-- END TASKSQUAD -->".utf8)

    /// Reviews AGENTS.md in the work directory of every configured agent. Agents only
    /// reach the engine through the configuration it starts with, so calling this at
    /// startup covers every way of adding one. The block is added once per agent: a
    /// block the user deleted stays deleted until another agent is added there.
    static func ensureAll(agents: [DaemonConfiguration.Agent], paths: TaskSquadPaths) {
        var directories: [String] = []
        for agent in agents where !agent.workDir.isEmpty && !directories.contains(agent.workDir) { directories.append(agent.workDir) }
        for directory in directories {
            let reviewed = loadReviewed(directory, paths: paths)
            let all = reviewed.union(agents.filter { $0.workDir == directory }.map(\.id))
            let isNew = all != reviewed
            do {
                if let action = try ensure(workDir: directory, add: isNew) {
                    Log.info("[agents-file] \(action) \(directory)/\(fileName)")
                }
                // Only reached on success, so a failed review is retried on the next start.
                if isNew { try saveReviewed(all, directory, paths: paths) }
            } catch { Log.warn("[agents-file] \(directory): \(error.localizedDescription)") }
        }
    }

    /// Brings AGENTS.md up to date and returns what it did, or nil for nothing. An
    /// existing managed block is always refreshed; a missing one is only added when
    /// `add` is set. Text outside the block is never changed.
    static func ensure(workDir: String, add: Bool) throws -> String? {
        let root = try resolve(workDir)
        let path = (root as NSString).appendingPathComponent(fileName)
        var info = stat()
        if lstat(path, &info) != 0 {
            guard errno == ENOENT else { throw ConfigurationError("Could not read \(fileName)") }
            guard add else { return nil }
            try write(Data(("# AGENTS.md\n\n" + block).utf8), to: path, mode: 0o644)
            return "Created"
        }
        // AGENTS.md is often a link to CLAUDE.md. Write through it, but never to a file
        // outside the work directory: a cloned repository controls where it points.
        let target = try resolve(path)
        guard target.hasPrefix(root == "/" ? root : root + "/") else {
            throw ConfigurationError("\(fileName) links outside the work directory; left unchanged")
        }
        let attributes = try FileManager.default.attributesOfItem(atPath: target)
        guard attributes[.type] as? FileAttributeType == .typeRegular else {
            throw ConfigurationError("\(fileName) is not a regular file; left unchanged")
        }
        let old = try Data(contentsOf: URL(fileURLWithPath: target))
        guard String(data: old, encoding: .utf8) != nil else { throw ConfigurationError("\(fileName) is not UTF-8; left unchanged") }
        guard let (data, action) = merge(old, add: add) else { return nil }
        try write(data, to: target, mode: (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0o644)
        return action
    }

    private static func merge(_ old: Data, add: Bool) -> (Data, String)? {
        if let start = old.range(of: beginMarker)?.lowerBound {
            // Half a block means the user edited it, so leave it alone.
            guard let end = old.range(of: endMarker, in: start..<old.endIndex)?.upperBound else { return nil }
            let body = Data(block.utf8).dropLast()
            guard old[start..<end] != body else { return nil }
            return (Data(old[..<start]) + body + old[end...], "Updated")
        }
        guard add else { return nil }
        let separator = old.isEmpty ? "" : old.last == UInt8(ascii: "\n") ? "\n" : "\n\n"
        return (old + Data((separator + block).utf8), "Appended to")
    }

    private static func resolve(_ path: String) throws -> String {
        guard let resolved = realpath(path, nil) else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// Atomic, so a CLI starting now reads a complete file.
    private static func write(_ data: Data, to path: String, mode: Int) throws {
        try data.write(to: URL(fileURLWithPath: path), options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: path)
    }

    /// JSON list of agent IDs already reviewed for a work directory, shared with Go.
    static func reviewedURL(_ workDir: String, paths: TaskSquadPaths) -> URL {
        let digest = SHA256.hash(data: Data(workDir.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return paths.root.appendingPathComponent("agents-file-\(digest).json")
    }
    private static func loadReviewed(_ workDir: String, paths: TaskSquadPaths) -> Set<String> {
        guard let data = try? Data(contentsOf: reviewedURL(workDir, paths: paths)),
              let ids = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return Set(ids)
    }
    private static func saveReviewed(_ ids: Set<String>, _ workDir: String, paths: TaskSquadPaths) throws {
        try paths.createRoot()
        let encoder = JSONEncoder(); encoder.outputFormatting = .withoutEscapingSlashes
        try write(try encoder.encode(ids.sorted()), to: reviewedURL(workDir, paths: paths).path, mode: 0o600)
    }
}
