import Foundation
import Crypto

/// Files bundled next to a skill's SKILL.md: scripts/, references/, assets/ or any
/// other nested path. Port of packages/daemon/skills/files.go; both daemons share the
/// manifest, ~/.tasksquad/skill-files-<hash>.json.
struct SkillFile: Sendable {
    let path: String
    let data: Data
    let executable: Bool

    /// Server paths are joined to the skill directory. Same rule as Go's validFilePath.
    static func isSafe(_ path: String) -> Bool {
        let segments = path.split(separator: "/", omittingEmptySubsequences: false)
        guard path.utf8.count <= 200, segments.count <= 8,
              segments.allSatisfy({ $0.range(of: "^[A-Za-z0-9_][A-Za-z0-9._-]{0,99}$", options: .regularExpression) == $0.startIndex..<$0.endIndex })
        else { return false }
        return segments.last?.lowercased() != "skill.md"
    }

    /// One bad entry rejects the whole bundle, so a skill never misses some of its files.
    static func parse(_ value: JSONValue?) throws -> [SkillFile] {
        try (value?.array ?? []).map { item in
            let path = item["path"]?.string ?? ""
            guard isSafe(path) else { throw ConfigurationError("unsafe file path \(Log.quote(path))") }
            guard let content = item["content"]?.string else { throw ConfigurationError("file \(Log.quote(path)) has no content") }
            var data = Data(content.utf8)
            if item["encoding"]?.string == "base64" {
                guard let decoded = Data(base64Encoded: content) else { throw ConfigurationError("file \(Log.quote(path)) is not valid base64") }
                data = decoded
            }
            return SkillFile(path: path, data: data, executable: item["executable"] == .bool(true))
        }
    }
}

/// What the sync wrote for each skill: name → etag and files.
struct SkillFileManifest {
    struct File: Codable, Equatable { var sha256: String; var executable: Bool }
    struct Skill: Codable { var etag: String; var files: [String: File] }

    private let url: URL
    private var skills: [String: Skill]

    init(url: URL) {
        self.url = url
        skills = (try? JSONDecoder().decode([String: Skill].self, from: Data(contentsOf: url))) ?? [:]
    }

    func save() {
        guard !skills.isEmpty else { try? FileManager.default.removeItem(at: url); return }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try? encoder.encode(skills).write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    /// Makes each directory hold exactly `files`, dropping what an earlier version installed.
    mutating func install(_ name: String, etag: String, files: [SkillFile], directories: [URL]) throws {
        let next = Dictionary(files.map { ($0.path, File(sha256: Self.hash($0.data), executable: $0.executable)) }, uniquingKeysWith: { $1 })
        for directory in directories {
            for (path, file) in skills[name]?.files ?? [:] where next[path] == nil { Self.remove(path, file, from: directory) }
            for file in files { try Self.write(file, to: directory) }
        }
        skills[name] = files.isEmpty ? nil : Skill(etag: etag, files: next)
    }

    mutating func remove(_ name: String, directories: [URL]) {
        for directory in directories {
            for (path, file) in skills[name]?.files ?? [:] { Self.remove(path, file, from: directory) }
        }
        skills[name] = nil
    }

    func inSync(_ name: String, etag: String, directories: [URL]) -> Bool {
        guard (skills[name]?.etag ?? "") == etag else { return false }
        return directories.allSatisfy { directory in
            (skills[name]?.files ?? [:]).allSatisfy { path, file in
                let url = directory.appendingPathComponent(path)
                guard let data = try? Data(contentsOf: url), Self.hash(data) == file.sha256 else { return false }
                return FileManager.default.isExecutableFile(atPath: url.path) == file.executable
            }
        }
    }

    private static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func write(_ file: SkillFile, to directory: URL) throws {
        // Never write through a symlinked subdirectory: it could lead out of the skill.
        var parent = directory
        for segment in file.path.split(separator: "/").dropLast() {
            parent.appendPathComponent(String(segment))
            if (try? FileManager.default.destinationOfSymbolicLink(atPath: parent.path)) != nil {
                throw ConfigurationError("\(parent.path) is a symlink")
            }
        }
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let destination = directory.appendingPathComponent(file.path)
        try file.data.write(to: destination, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: file.executable ? 0o755 : 0o644], ofItemAtPath: destination.path)
    }

    /// Deletes an unedited file and any parent directories left empty.
    private static func remove(_ path: String, _ file: File, from directory: URL) {
        guard SkillFile.isSafe(path) else { return }
        let url = directory.appendingPathComponent(path)
        guard let data = try? Data(contentsOf: url), hash(data) == file.sha256 else { return }
        try? FileManager.default.removeItem(at: url)
        var segments = path.split(separator: "/").dropLast()
        while !segments.isEmpty {
            let parent = directory.appendingPathComponent(segments.joined(separator: "/"))
            guard (try? FileManager.default.contentsOfDirectory(atPath: parent.path)) == [] else { return }
            try? FileManager.default.removeItem(at: parent)
            segments = segments.dropLast()
        }
    }
}
