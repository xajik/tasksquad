import XCTest
@testable import TaskSquadCore

/// Ported from packages/daemon/agentsfile/agentsfile_test.go, plus a golden run
/// through Go (Tests/GoReference `agents-file`).
final class AgentsFileTests: PlatformTestCase {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
    private func text(_ url: URL) throws -> String { try String(contentsOf: url, encoding: .utf8) }
    private func put(_ text: String, _ url: URL) throws { try Data(text.utf8).write(to: url) }
    private func agents(_ ids: [String], _ workDir: URL) throws -> [DaemonConfiguration.Agent] {
        try DaemonConfiguration.parse(ids.map { "[[agents]]\nid = '\($0)'\nname = 'A'\ncommand = 'claude'\nwork_dir = '\(workDir.path)'\n" }.joined()).agents
    }

    private static let stale = "<!-- BEGIN TASKSQUAD old -->\nold\n<!-- END TASKSQUAD -->"

    func testEnsure() throws {
        let b = AgentsFile.block
        let cases: [(String, Bool, String, String?)] = [
            ("# Mine\n", true, "# Mine\n\n" + b, "Appended to"),
            ("# Mine", true, "# Mine\n\n" + b, "Appended to"),
            ("", true, b, "Appended to"),
            ("# Mine\n", false, "# Mine\n", nil),
            ("# Mine\n\n" + b + "tail", true, "# Mine\n\n" + b + "tail", nil),
            ("a\n" + Self.stale + "\nz\n", false, "a\n" + b + "z\n", "Updated"),
            ("<!-- BEGIN TASKSQUAD\nx", true, "<!-- BEGIN TASKSQUAD\nx", nil),
        ]
        for (old, add, want, action) in cases {
            let dir = try directory(), file = dir.appendingPathComponent("AGENTS.md")
            try put(old, file)
            XCTAssertEqual(try AgentsFile.ensure(workDir: dir.path, add: add), action, old)
            XCTAssertEqual(try text(file), want)
        }
    }

    func testFollowsLinksOnlyInsideWorkDir() throws {
        let dir = try directory(), link = dir.appendingPathComponent("AGENTS.md"), claude = dir.appendingPathComponent("CLAUDE.md")
        try put("# Claude\n", claude)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: claude.path)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "CLAUDE.md")
        _ = try AgentsFile.ensure(workDir: dir.path, add: true)
        XCTAssertEqual(try text(claude), "# Claude\n\n" + AgentsFile.block)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), "CLAUDE.md")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: claude.path)[.posixPermissions] as? Int, 0o600)

        let outside = try directory().appendingPathComponent("profile")
        try put("secret\n", outside)
        for target in [outside.path, "missing.md"] {
            try FileManager.default.removeItem(at: link)
            try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: target)
            XCTAssertThrowsError(try AgentsFile.ensure(workDir: dir.path, add: true), target)
        }
        XCTAssertEqual(try text(outside), "secret\n")
    }

    func testReviewsOncePerAgent() throws {
        let paths = TaskSquadPaths(home: try directory()), dir = try directory(), file = dir.appendingPathComponent("AGENTS.md")
        AgentsFile.ensureAll(agents: try agents(["a"], dir), paths: paths)
        XCTAssertEqual(try text(file), "# AGENTS.md\n\n" + AgentsFile.block)
        // The user removed the block: a restart keeps it removed, a new agent adds it back.
        try put("# Mine\n", file)
        AgentsFile.ensureAll(agents: try agents(["a"], dir), paths: paths)
        XCTAssertEqual(try text(file), "# Mine\n")
        AgentsFile.ensureAll(agents: try agents(["a", "b"], dir), paths: paths)
        XCTAssertEqual(try text(file), "# Mine\n\n" + AgentsFile.block)

        let missing = dir.appendingPathComponent("later")
        AgentsFile.ensureAll(agents: try agents(["c"], missing), paths: paths)
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
        try FileManager.default.createDirectory(at: missing, withIntermediateDirectories: true)
        AgentsFile.ensureAll(agents: try agents(["c"], missing), paths: paths)
        XCTAssertTrue(FileManager.default.fileExists(atPath: missing.appendingPathComponent("AGENTS.md").path))
    }

    func testMatchesGoAndSharesItsRecord() throws {
        guard let oracle = ProcessInfo.processInfo.environment["TSQ_GO_ORACLE"] else {
            throw XCTSkip("Use make test-compatibility to build the Go reference executable")
        }
        for old in [nil, "# Mine\n", "# Mine", "a\r\n" + Self.stale + "\r\nz"] as [String?] {
            let home = try directory(), goDir = try directory(), swiftDir = try directory()
            let goFile = goDir.appendingPathComponent("AGENTS.md"), swiftFile = swiftDir.appendingPathComponent("AGENTS.md")
            if let old { try put(old, goFile); try put(old, swiftFile) }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: oracle)
            process.arguments = ["agents-file", goDir.path, "a"]
            process.environment = ["HOME": home.path]
            process.standardOutput = FileHandle.nullDevice
            try process.run(); process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
            let paths = TaskSquadPaths(home: home)
            AgentsFile.ensureAll(agents: try agents(["a"], swiftDir), paths: paths)
            XCTAssertEqual(try Data(contentsOf: swiftFile), try Data(contentsOf: goFile))
            XCTAssertEqual(try text(AgentsFile.reviewedURL(goDir.path, paths: paths)), try text(AgentsFile.reviewedURL(swiftDir.path, paths: paths)))
            // Swift honours Go's record: the agent was already reviewed.
            try put("# Mine\n", goFile)
            AgentsFile.ensureAll(agents: try agents(["a"], goDir), paths: paths)
            XCTAssertEqual(try text(goFile), "# Mine\n")
        }
    }
}
