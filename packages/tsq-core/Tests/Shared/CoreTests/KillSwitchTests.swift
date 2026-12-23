import XCTest
@testable import TaskSquadCore

private struct KillTokens: TokenProvider { func token(forceRotation: Bool) async throws -> String { "t" } }

private actor KillWorker {
    var kill = false, heartbeats = 0, opened = 0
    func turnOn() { kill = true }
    func handle(_ request: LocalHTTPRequest) -> LocalHTTPResponse {
        switch request.path {
        case "/daemon/heartbeat/batch":
            heartbeats += 1
            var agent: [String: JSONValue] = ["agent_id": .string("a"), "next_poll_ms": .number(50)]
            if kill { agent["kill"] = .bool(true); agent["reset"] = .bool(true); agent["stop_pulling"] = .bool(true) }
            else { agent["task"] = .object(["id": .string("t1"), "subject": .string("s"), "messages": .array([])]) }
            return .json(.object(["agents": .array([.object(agent)])]))
        case "/daemon/session/open":
            opened += 1
            return .json(.object(["session_id": .string("s1")]))
        default: return .json(.object([:]))
        }
    }
}
private actor Flag { var count = 0; func raise() { count += 1 } }

final class KillSwitchTests: PlatformTestCase {
    func testKillClosesTaskSquadSessionsStopsTheTaskAndNeverRestarts() async throws {
        guard let executable = ExecutableLocator.find("tmux") ?? ExecutableLocator.find("/opt/homebrew/bin/tmux") ?? ExecutableLocator.find("/usr/local/bin/tmux")
        else { throw XCTSkip("tmux is required") }
        let tmux = TmuxConnection(executable: executable, socketPath: "/tmp/tsq-kill-test-" + UUID().uuidString.prefix(8) + ".sock")
        defer { Task { _ = try? await tmux.run(["kill-server"]) } }
        for name in ["tsq-portal-1", "tsq-sup-1", "mine"] { _ = try await tmux.run(["new-session", "-d", "-s", name, "sleep 300"]) }
        let worker = KillWorker(), flag = Flag()
        let server = try LocalHTTPServer { await worker.handle($0) }
        let port = try await server.start()
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("tsq-kill-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let paths = TaskSquadPaths(home: home)
        try paths.createRoot()
        try Data().write(to: paths.killMarker) // from an earlier kill
        let autostart = Platform.current.autostart(home: home)
        try autostart.enable(executable: "/bin/tsq")
        let hooks = try await freeLoopbackPort()
        let config = try DaemonConfiguration.parse("""
        [server]
        url = 'http://127.0.0.1:\(port)'
        [hooks]
        port = \(hooks)
        [[agents]]
        id = 'a'
        name = 'a'
        command = '/bin/sleep 300'
        provider = 'stdout'
        work_dir = '\(home.path)'
        """)
        let engine = DaemonEngine(configuration: config, paths: paths, tokens: KillTokens(), tmux: tmux, onKill: { await flag.raise() })
        try await engine.start()
        for _ in 0..<100 where await worker.opened == 0 { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertFalse(paths.stoppedByKillSwitch, "a heartbeat that isn't told to stop clears the marker")

        await worker.turnOn()
        for _ in 0..<200 where await flag.count == 0 { try await Task.sleep(for: .milliseconds(50)) }
        let sessions = try await tmux.run(["list-sessions", "-F", "#{session_name}"])
        XCTAssertEqual(sessions.trimmingCharacters(in: .whitespacesAndNewlines), "mine")
        XCTAssertTrue(paths.stoppedByKillSwitch)
        XCTAssertFalse(autostart.isEnabled)
        let beats = await worker.heartbeats
        try await Task.sleep(for: .milliseconds(300))
        let later = await worker.heartbeats, kills = await flag.count
        XCTAssertEqual(later, beats, "no more heartbeats")
        XCTAssertEqual(kills, 1)
        await engine.stop(); await server.stop()
    }
}
