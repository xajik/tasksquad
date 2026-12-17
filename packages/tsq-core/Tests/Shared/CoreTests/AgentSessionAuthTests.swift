import XCTest
@testable import TaskSquadCore

final class AgentSessionAuthTests: PlatformTestCase {
    private func temporaryFile() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("tsq-ses-" + UUID().uuidString).appendingPathComponent("agent-sessions.json")
    }

    func testMintResolveRevokeAndPersist() throws {
        let file = temporaryFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let auth = AgentSessionAuth(file: file)
        let token = try auth.mint(agentID: "agent-1", taskID: "task-1", sessionID: "sess-1")
        XCTAssertTrue(token.hasPrefix(AgentSessionAuth.prefix))
        XCTAssertEqual(token.count, AgentSessionAuth.prefix.count + 64)
        let binding = try XCTUnwrap(auth.resolve(token))
        XCTAssertEqual([binding.agentID, binding.taskID, binding.sessionID], ["agent-1", "task-1", "sess-1"])

        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let text = try String(contentsOf: file, encoding: .utf8)
        XCTAssertFalse(text.contains(String(token.dropFirst(AgentSessionAuth.prefix.count))), "raw token persisted")
        XCTAssertEqual(AgentSessionAuth(file: file).resolve(token), binding, "a restarted daemon keeps the session")

        let replacement = try auth.mint(agentID: "agent-1", taskID: "task-1", sessionID: "sess-1")
        XCTAssertNil(auth.resolve(token), "a re-spawn replaces the old credential")
        let other = try auth.mint(agentID: "agent-2", taskID: "task-2", sessionID: "sess-2")
        auth.revokeTask(agentID: "agent-1", taskID: "task-1")
        XCTAssertNil(auth.resolve(replacement))
        XCTAssertNil(AgentSessionAuth(file: file).resolve(replacement), "revoke persisted")
        XCTAssertNotNil(auth.resolve(other))
    }

    func testRejectsForeignExpiredAndWorldReadable() throws {
        let file = temporaryFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let auth = AgentSessionAuth(file: file)
        for bad in ["", "tsq_box_abc", AgentSessionAuth.prefix + "short", AgentSessionAuth.prefix + String(repeating: "0", count: 64)] {
            XCTAssertNil(auth.resolve(bad), bad)
        }
        let token = try auth.mint(agentID: "a", taskID: "t", sessionID: "s")
        let later = AgentSessionAuth(file: file, now: { Date().addingTimeInterval(8 * 24 * 3600) })
        XCTAssertNil(later.resolve(token), "expired")
        let fresh = try auth.mint(agentID: "a", taskID: "t", sessionID: "s")
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        XCTAssertNil(AgentSessionAuth(file: file).resolve(fresh), "world-readable file ignored")
    }

    /// Same literal as Go's sessionauth TestFileFormatMatchesSwift.
    func testFileFormatMatchesGo() throws {
        let golden = #"{"sessions":{"9782227e17571ae77d95ba9686b595ead295688cd5c30ca3006399bcc09e831e":{"agent_id":"agent-1","created_at":1765000000000,"session_id":"sess-1","task_id":"task-1"}},"version":1}"#
        let token = AgentSessionAuth.prefix + String(repeating: "0", count: 64)
        let encoded = AgentSessionAuth.encode([AgentSessionAuth.hash(token): .init(agentID: "agent-1", taskID: "task-1", sessionID: "sess-1", createdAt: 1765000000000)])
        XCTAssertEqual(String(decoding: encoded, as: UTF8.self), golden)

        // A file the Go daemon wrote resolves in Swift.
        let file = temporaryFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        FileManager.default.createFile(atPath: file.path, contents: Data(golden.replacingOccurrences(of: "1765000000000", with: String(now)).utf8),
                                       attributes: [.posixPermissions: 0o600])
        XCTAssertEqual(AgentSessionAuth(file: file).resolve(token)?.taskID, "task-1")
    }

    func testRoutesForwardOnlyAllowedFields() throws {
        func route(_ method: String, _ target: String, _ body: String = "") -> AgentAPIRoute.Outcome {
            AgentAPIRoute.resolve(.init(method: method, target: target, headers: ["host": "127.0.0.1:7374"], body: Data(body.utf8)))
        }
        guard case .forward(let note) = route("POST", "/agent/notes?agent=x", #"{"title":"T","content":"C","agent_id":"spoof","team_id":"spoof"}"#) else {
            return XCTFail("note create not routed")
        }
        XCTAssertEqual(note.path, "/daemon/notes")
        XCTAssertEqual(String(decoding: note.body ?? Data(), as: UTF8.self), #"{"content":"C","title":"T"}"#)
        let cases: [(String, String, String, String)] = [
            ("GET", "/agent/notes?q=a%20b&limit=5&agent=x", "", "/daemon/notes?limit=5&q=a+b"),
            ("GET", "/agent/notes/01HXYZ", "", "/daemon/notes/01HXYZ"),
            ("POST", "/agent/skills", #"{"name":"tsq-x","content":"c"}"#, "/daemon/skills"),
            ("GET", "/agent/skills", "", "/daemon/skills"),
            ("GET", "/agent/skills/tsq-x", "", "/daemon/skills?name=tsq-x"),
            ("POST", "/agent/memory", #"{"category":"events","title":"t","content":"c"}"#, "/daemon/memory"),
            ("GET", "/agent/memory/search?q=deploy", "", "/daemon/memory/search?q=deploy"),
        ]
        for (method, target, body, expected) in cases {
            guard case .forward(let upstream) = route(method, target, body) else { return XCTFail("\(method) \(target) not routed") }
            XCTAssertEqual(upstream.path, expected, target)
            XCTAssertEqual(upstream.method, method, target)
        }
        XCTAssertEqual(route("GET", "/agent/notes/..%2Fteams"), .invalid("invalid id"))
        XCTAssertEqual(route("POST", "/agent/notes", "[]"), .invalid("body must be a JSON object"))
        XCTAssertEqual(route("DELETE", "/agent/notes/1"), .notFound)
        XCTAssertEqual(AgentAPIRoute.rejection(.init(method: "GET", target: "/agent/skills", headers: ["host": "127.0.0.1:7374", "origin": "https://evil.example"], body: Data())), 403)
        XCTAssertEqual(AgentAPIRoute.rejection(.init(method: "GET", target: "/agent/skills", headers: ["host": "evil.example"], body: Data())), 403)
        XCTAssertNil(AgentAPIRoute.rejection(.init(method: "GET", target: "/agent/skills", headers: ["host": "localhost:7374"], body: Data())))
    }
}
