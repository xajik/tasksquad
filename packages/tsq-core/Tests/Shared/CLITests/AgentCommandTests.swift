import XCTest
@testable import TaskSquadCLI
@testable import TaskSquadCore

/// Stands in for the daemon's /agent/* routes and records what `tsq` sent.
private actor AgentDaemon {
    var requests: [(method: String, target: String, authorization: String, body: JSONValue)] = []
    func handle(_ request: LocalHTTPRequest) -> LocalHTTPResponse {
        requests.append((request.method, request.target, request.headers["authorization"] ?? "",
                         (try? JSONDecoder().decode(JSONValue.self, from: request.body)) ?? .null))
        switch (request.method, request.path) {
        case ("POST", "/agent/notes"): return .json(.object(["id": .string("n1"), "title": .string("Findings")]), status: 201)
        case ("GET", "/agent/notes"):
            return .json(.object(["notes": .array([.object(["id": .string("n1"), "title": .string("Findings"), "agent_name": .string("coder")])])]))
        case ("GET", "/agent/notes/n1"): return .json(.object(["title": .string("Findings"), "content": .string("body")]))
        case ("POST", "/agent/skills"), ("POST", "/agent/memory"): return .json(.object(["id": .string("x1")]), status: 201)
        case ("GET", "/agent/skills"): return .json(.object(["skills": .array([.object(["name": .string("tsq-a"), "description": .string("d")])])]))
        case ("GET", "/agent/memory/search"): return .json(.object(["memory": .array([])]))
        default: return .json(.object(["error": .string("session token is no longer active")]), status: 401)
        }
    }
}

final class AgentCommandTests: PlatformTestCase {
    private let token = AgentSessionAuth.prefix + String(repeating: "a", count: 64)

    private func run(_ args: [String], stdin: String = "", inSession: Bool = true, files: [String: String] = [:]) async throws
        -> (code: Int32, out: String, err: String, requests: [(method: String, target: String, authorization: String, body: JSONValue)]) {
        let daemon = AgentDaemon()
        let server = try LocalHTTPServer { await daemon.handle($0) }
        let port = try await server.start()
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("tsq-agent-cli-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        for (path, content) in files {
            let url = home.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(content.utf8).write(to: url)
        }
        var environment = ["HOME": home.path, "TZ": "UTC"]
        if inSession {
            environment[AgentSessionAuth.environmentVariable] = token
            environment[AgentSessionAuth.portEnvironmentVariable] = String(port)
        }
        let captured = Captured()
        let context = CLIContext(environment: environment, stdout: { captured.write($0, error: false) },
                                 stderr: { captured.write($0, error: true) }, stdin: { Data(stdin.utf8) }, workingDirectory: home.path)
        let code = await TSQCommandLine.run(args, context: context)
        await server.stop()
        return (code, captured.stdout, captured.stderr, await daemon.requests)
    }

    func testNoteCreateSendsSessionTokenAndNoIdentity() async throws {
        let result = try await run(["note", "create", "--title", "Findings", "--tags", "infra, ci"], stdin: "body")
        XCTAssertEqual(result.code, 0, result.err)
        XCTAssertEqual(result.out, "Created note n1: Findings\n")
        let request = try XCTUnwrap(result.requests.first)
        XCTAssertEqual(request.target, "/agent/notes")
        XCTAssertEqual(request.authorization, "Bearer " + token)
        XCTAssertEqual(request.body, .object(["title": .string("Findings"), "content": .string("body"), "tags": .array([.string("infra"), .string("ci")])]))
    }

    func testNoteListAndGet() async throws {
        let list = try await run(["note", "list", "--query", "a b"])
        XCTAssertEqual(list.out, "n1  Findings (by coder)\n")
        XCTAssertEqual(list.requests.first?.target, "/agent/notes?limit=20&q=a+b")
        let get = try await run(["note", "get", "n1"])
        XCTAssertEqual(get.out, "# Findings\n\nbody\n")
    }

    func testSkillAndMemoryUseTheSessionInsideOne() async throws {
        let push = try await run(["skill", "push", "--name", "tsq-a", "--description", "d"], stdin: "# skill")
        XCTAssertEqual(push.code, 0, push.err)
        XCTAssertEqual(push.out, #"HTTP 200: {"id":"x1"}"# + "\n")
        XCTAssertEqual(push.requests.first?.target, "/agent/skills")
        let legacy = try await run(["skill", "--name", "tsq-a", "--description", "d"], stdin: "# skill")
        XCTAssertEqual(legacy.requests.first?.target, "/agent/skills", "bare `tsq skill` is push")
        let list = try await run(["skill", "list"])
        XCTAssertEqual(list.out, "tsq-a — d\n")
        let memory = try await run(["memory", "push", "--scope", "global", "--category", "events", "--title", "T"], stdin: "c")
        XCTAssertEqual(memory.code, 0, memory.err)
        XCTAssertEqual(memory.requests.first?.target, "/agent/memory")
        let search = try await run(["memory", "search", "deploy"])
        XCTAssertEqual(search.requests.first?.target, "/agent/memory/search?q=deploy")
    }

    func testSkillPushSendsAFolderAsOneArchive() async throws {
        let files = ["s/SKILL.md": "---\nname: tsq-a\n---\n", "s/notes.md": "n", "s/scripts/run.sh": "#!/bin/sh\n", "s/.env": "secret"]
        let push = try await run(["skill", "push", "s", "--description", "d"], files: files)
        XCTAssertEqual(push.code, 0, push.err)
        XCTAssertEqual(push.requests.count, 1)
        let request = try XCTUnwrap(push.requests.first)
        XCTAssertEqual(request.target, "/agent/skills")
        XCTAssertEqual(request.body["description"]?.string, "d")
        XCTAssertNil(request.body["name"], "the name comes from SKILL.md")
        let expected = SkillArchive.zip([("SKILL.md", Data(files["s/SKILL.md"]!.utf8)), ("notes.md", Data("n".utf8)), ("scripts/run.sh", Data("#!/bin/sh\n".utf8))])
        XCTAssertEqual(request.body["archive"]?.string, expected.base64EncodedString())

        let wrongFolder = try await run(["skill", "push", "s"], files: ["s/notes.md": "n"])
        XCTAssertEqual(wrongFolder.code, 1)
        XCTAssertEqual(wrongFolder.err, "error: no SKILL.md in s\n")
        XCTAssertTrue(wrongFolder.requests.isEmpty)
    }

    func testZipWriter() {
        XCTAssertEqual(SkillArchive.crc32(Data("123456789".utf8)), 0xcbf4_3926)
        // The worker's skill-files.test.ts unpacks the same bytes.
        XCTAssertEqual(SkillArchive.zip([("SKILL.md", Data("s".utf8)), ("a/b", Data("x".utf8))]).base64EncodedString(), "UEsDBBQAAAgAAAAAIQALzw4bAQAAAAEAAAAIAAAAU0tJTEwubWRzUEsDBBQAAAgAAAAAIQCDFtyMAQAAAAEAAAADAAAAYS9ieFBLAQIUABQAAAgAAAAAIQALzw4bAQAAAAEAAAAIAAAAAAAAAAAAAAAAAAAAAABTS0lMTC5tZFBLAQIUABQAAAgAAAAAIQCDFtyMAQAAAAEAAAADAAAAAAAAAAAAAAAAACcAAABhL2JQSwUGAAAAAAIAAgBnAAAASQAAAAAA")
    }

    func testOutsideASessionNoteFailsClearly() async throws {
        let result = try await run(["note", "create", "--title", "T"], inSession: false)
        XCTAssertEqual(result.code, 1)
        XCTAssertEqual(result.err, "error: not inside a TaskSquad task session (TSQ_AGENT_TOKEN is not set)\n")
        XCTAssertTrue(result.requests.isEmpty)
    }

    func testDaemonRejectionIsReported() async throws {
        let result = try await run(["note", "get", "missing"])
        XCTAssertEqual(result.code, 1)
        XCTAssertEqual(result.err, "error: HTTP 401: session token is no longer active\n")
    }
}
