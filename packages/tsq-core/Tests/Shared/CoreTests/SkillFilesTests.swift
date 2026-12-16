import XCTest
@testable import TaskSquadCore

private struct FileTokens: TokenProvider { func token(forceRotation: Bool) async throws -> String { "token" } }

private actor SkillServer {
    var present = true
    var etag = "f1"
    var files: JSONValue = .array([
        .object(["path": .string("scripts/run.sh"), "content": .string("#!/bin/sh\n"), "encoding": .string("utf8"), "executable": .bool(true)]),
        .object(["path": .string("assets/logo.bin"), "content": .string("AP8="), "encoding": .string("base64"), "executable": .bool(false)]),
    ])
    var fetches = 0
    func publish(etag: String, files: JSONValue) { self.etag = etag; self.files = files }
    func drop() { present = false }
    func handle(_ request: LocalHTTPRequest) -> LocalHTTPResponse {
        let summary: [String: JSONValue] = ["id": .string("s1"), "name": .string("deploy"), "auto_install": .number(1),
                                            "etag": .string("e1"), "files_etag": .string(etag)]
        switch request.path {
        case "/daemon/user/skills": return .json(.object(["skills": .array(present ? [.object(summary)] : [])]))
        case "/daemon/skills/s1":
            fetches += 1
            return .json(.object(summary.merging(["content": .string("body"), "files": files]) { $1 }))
        default: return .json(.object([:]))
        }
    }
}

final class SkillFilesTests: PlatformTestCase {
    func testPathRules() {
        for path in ["scripts/run.sh", "reference.md", "agents/openai.yaml", "scripts/pkg/__init__.py"] { XCTAssertTrue(SkillFile.isSafe(path), path) }
        for path in ["", "/etc/passwd", "../x", "a/../b", "a//b", "a/", ".git/config", "a\\b", "SKILL.md", "sub/skill.md", "a\n",
                     "a/b/c/d/e/f/g/h/i", String(repeating: "a", count: 101)] { XCTAssertFalse(SkillFile.isSafe(path), path) }
    }

    func testBundledFilesLifecycle() async throws {
        let server = SkillServer()
        let http = try LocalHTTPServer { await server.handle($0) }
        let port = try await http.start()
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let work = home.appendingPathComponent("project")
        // The user's own skill of the same name must not receive our scripts.
        let mine = work.appendingPathComponent(".agents/skills/deploy")
        try FileManager.default.createDirectory(at: mine, withIntermediateDirectories: true)
        try Data("mine".utf8).write(to: mine.appendingPathComponent("SKILL.md"))
        let config = try DaemonConfiguration.parse("[[agents]]\nid = 'a'\nname = 'A'\ncommand = 'claude'\nwork_dir = '\(work.path)'\n")
        let sync = ResourceSync(api: WorkerAPI(baseURL: "http://127.0.0.1:\(port)"), tokens: FileTokens(),
                                paths: TaskSquadPaths(home: home), agents: config.agents) { XCTFail($0) }
        func text(_ path: String) -> String? { try? String(contentsOf: work.appendingPathComponent(path), encoding: .utf8) }
        func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: work.appendingPathComponent(path).path) }

        await sync.syncAll()
        for base in [".tsq", ".claude", ".agent", ".gemini", ".pi", ".forge"] {
            let directory = work.appendingPathComponent("\(base)/skills/deploy")
            XCTAssertEqual(text("\(base)/skills/deploy/scripts/run.sh"), "#!/bin/sh\n", base)
            XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("assets/logo.bin")), Data([0, 255]), base)
            XCTAssertTrue(FileManager.default.isExecutableFile(atPath: directory.appendingPathComponent("scripts/run.sh").path), base)
            XCTAssertFalse(FileManager.default.isExecutableFile(atPath: directory.appendingPathComponent("assets/logo.bin").path), base)
        }
        XCTAssertFalse(exists(".agents/skills/deploy/scripts"))
        // The bytes Go's encoding/json would also read and write.
        let manifest = await sync.manifestURL(workDir: work.path)
        XCTAssertTrue(try String(contentsOf: manifest, encoding: .utf8).hasPrefix(#"{"deploy":{"etag":"f1","files":{"assets/logo.bin":{"executable":false,"sha256":""#))

        await sync.syncAll()
        let fetches = await server.fetches
        XCTAssertEqual(fetches, 1, "an unchanged skill is not fetched again")

        try Data("edited".utf8).write(to: work.appendingPathComponent(".claude/skills/deploy/scripts/run.sh"))
        try Data("mine".utf8).write(to: work.appendingPathComponent(".claude/skills/deploy/scripts/mine.sh"))
        await sync.syncAll()
        XCTAssertEqual(text(".claude/skills/deploy/scripts/run.sh"), "#!/bin/sh\n")

        await server.publish(etag: "f2", files: .array([.object(["path": .string("assets"), "content": .string("now a file")])]))
        await sync.syncAll()
        XCTAssertEqual(text(".claude/skills/deploy/assets"), "now a file")
        XCTAssertFalse(exists(".pi/skills/deploy/scripts"))

        await server.drop()
        await sync.syncAll()
        XCTAssertFalse(exists(".tsq/skills/deploy"))
        XCTAssertFalse(exists(".pi/skills/deploy"))
        XCTAssertEqual(text(".claude/skills/deploy/scripts/mine.sh"), "mine")
        XCTAssertEqual(text(".agents/skills/deploy/SKILL.md"), "mine")
        XCTAssertFalse(FileManager.default.fileExists(atPath: manifest.path))
        await http.stop()
    }

    func testRefusesSymlinkedSubdirectory() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let skill = root.appendingPathComponent("skill"), outside = root.appendingPathComponent("outside")
        for url in [skill, outside] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        try FileManager.default.createSymbolicLink(at: skill.appendingPathComponent("scripts"), withDestinationURL: outside)
        var manifest = SkillFileManifest(url: root.appendingPathComponent("manifest.json"))
        let file = SkillFile(path: "scripts/x.sh", data: Data("x".utf8), executable: false)
        XCTAssertThrowsError(try manifest.install("s", etag: "e", files: [file], directories: [skill]))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outside.path), [])
    }
}
