import Foundation
import TaskSquadCore

/// `tsq skill push <folder|archive.zip>` (Go: cmd/hooks/skillarchive.go): uploads a whole
/// skill in one request. Pushing the same name again replaces the skill, including files
/// that are no longer in the archive.
enum SkillArchive {
    // The worker stores at most 1 MB of files per skill. These bounds only stop an
    // obviously wrong path early; the worker reports the exact limits.
    static let maxFolderBytes = 4 << 20
    static let maxArchiveBytes = 5 << 19 // 2.5 MiB, under the agent API's 4 MiB body once in base64

    static func push(_ path: String, _ args: [String], _ c: CLIContext) async -> Int32 {
        let flags = GoFlagSet("skill push", output: c.stderr)
        flags.string("name", "", "skill name (default: from SKILL.md)")
        flags.string("description", "", "one-line description (default: from SKILL.md)")
        do {
            try flags.parse(args)
            let absolute = path.hasPrefix("/") ? path : c.workingDirectory + "/" + path
            var payload = ["archive": try read(absolute, shownAs: path).base64EncodedString()]
            for key in ["name", "description"] where !flags[string: key].isEmpty { payload[key] = flags[string: key] }
            let response: JSONValue
            if AgentClient.inSession(c) {
                response = try await AgentClient.call("POST", "/agent/skills", body: .object(payload.mapValues(GoJSONValue.string)), c)
            } else {
                // From a terminal it goes to the project of the agent whose work_dir holds the current directory.
                let configuration = try c.loadConfiguration()
                let agentID = c.currentAgentID(configuration)
                guard !agentID.isEmpty else {
                    throw AgentClient.Failure(message: "run this from a configured agent's work_dir, so the skill goes to that agent's project")
                }
                response = try await KnowledgeCommands.request("POST", "/daemon/skills", agentID: agentID,
                                                               body: .object(payload.mapValues(JSONValue.string)), configuration, c)
            }
            c.print("Pushed \(AgentClient.string(response["name"])) version \(AgentClient.string(response["version"])) "
                + "(\(AgentClient.string(response["file_count"])) files besides SKILL.md)")
            return 0
        } catch is GoFlagSet.ParseError { return 1 }
        catch { c.printError("error: \(error.localizedDescription)"); return 1 }
    }

    /// The .zip for `path`: the file itself, or a folder packed with its SKILL.md at the
    /// top. Hidden files are left out.
    static func read(_ path: String, shownAs shown: String) throws -> Data {
        func failure(_ message: String) -> AgentClient.Failure { .init(message: message) }
        let root = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        let manager = FileManager.default
        var isDirectory: ObjCBool = false
        guard manager.fileExists(atPath: root, isDirectory: &isDirectory) else { throw failure("\(shown): no such file or directory") }
        guard isDirectory.boolValue else {
            guard ["zip", "skill"].contains(URL(fileURLWithPath: path).pathExtension.lowercased()) else {
                throw failure("\(shown) is not a folder or a .zip file (for a single SKILL.md use --file)")
            }
            guard let data = manager.contents(atPath: root) else { throw failure("cannot read \(shown)") }
            guard data.count <= maxArchiveBytes else { throw failure("the archive is too large: skill files can total at most 1 MB") }
            return data
        }
        // Checked first, so a wrong folder is never uploaded.
        guard manager.fileExists(atPath: root + "/SKILL.md") else { throw failure("no SKILL.md in \(shown)") }

        var files: [(String, Data)] = [], total = 0
        func walk(_ relative: String) throws {
            for name in try manager.contentsOfDirectory(atPath: root + "/" + relative).sorted() where !name.hasPrefix(".") {
                let child = relative.isEmpty ? name : relative + "/" + name
                let attributes = try manager.attributesOfItem(atPath: root + "/" + child)
                switch attributes[.type] as? FileAttributeType {
                case .typeDirectory?: try walk(child)
                case .typeRegular?:
                    total += (attributes[.size] as? NSNumber)?.intValue ?? 0
                    guard total <= maxFolderBytes else { throw failure("the folder is too large: skill files can total at most 1 MB") }
                    guard let data = manager.contents(atPath: root + "/" + child) else { throw failure("cannot read \(child)") }
                    files.append((child, data))
                default: throw failure("\(child) is not a regular file: replace links with the files they point to")
                }
            }
        }
        try walk("")
        let archive = zip(files)
        guard archive.count <= maxArchiveBytes else { throw failure("the folder is too large: skill files can total at most 1 MB") }
        return archive
    }

    /// A .zip with uncompressed entries: Foundation has no zip writer on either OS, and
    /// skills are small.
    static func zip(_ files: [(String, Data)]) -> Data {
        var body = Data(), directory = Data()
        func u16(_ value: Int) -> Data { Data([UInt8(value & 0xff), UInt8(value >> 8 & 0xff)]) }
        func u32(_ value: Int) -> Data { u16(value & 0xffff) + u16(value >> 16 & 0xffff) }
        for (path, data) in files {
            let name = Data(path.utf8), offset = body.count
            // Version 2.0, UTF-8 names, stored, 1980-01-01.
            let common = u16(20) + u16(0x800) + u16(0) + u16(0) + u16(0x21)
                + u32(Int(crc32(data))) + u32(data.count) + u32(data.count) + u16(name.count) + u16(0)
            body += u32(0x0403_4b50) + common + name + data
            directory += u32(0x0201_4b50) + u16(20) + common + u16(0) + u16(0) + u16(0) + u32(0) + u32(offset) + name
        }
        return body + directory + u32(0x0605_4b50) + u16(0) + u16(0) + u16(files.count) + u16(files.count)
            + u32(directory.count) + u32(body.count) + u16(0)
    }

    private static let crcTable: [UInt32] = (0..<256).map { index in
        (0..<8).reduce(UInt32(index)) { value, _ in value & 1 == 1 ? 0xedb8_8320 ^ value >> 1 : value >> 1 }
    }

    static func crc32(_ data: Data) -> UInt32 {
        ~data.reduce(~UInt32(0)) { crcTable[Int(($0 ^ UInt32($1)) & 0xff)] ^ $0 >> 8 }
    }
}
