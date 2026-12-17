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

    private func run(_ args: [String], stdin: String = "", inSession: Bool = true) async throws
        -> (code: Int32, out: String, err: String, requests: [(method: String, target: String, authorization: String, body: JSONValue)]) {
        let daemon = AgentDaemon()
        let server = try LocalHTTPServer { await daemon.handle($0) }
        let port = try await server.start()
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("tsq-agent-cli-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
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
