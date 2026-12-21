import XCTest
@testable import TaskSquadCore

private struct FixtureTokens: TokenProvider {
    func token(forceRotation: Bool) async throws -> String { "fixture-token" }
}

/// Worker double for a paused, multi-turn interactive session.
private actor InteractiveWorker {
    var assigned = false
    var replied = false
    var notifies: [String] = []
    var notifyBodies: [JSONValue] = []
    var close: JSONValue?
    /// Overrides for the assigned task: its thread and a provider session to resume.
    var taskMessages: [JSONValue]?
    var taskResume: JSONValue?
    func setTask(messages: [JSONValue], resume: JSONValue?) { taskMessages = messages; taskResume = resume }
    var statuses: [String] = []
    var uploads = 0
    var imageMessages: [JSONValue] = []
    var imageAttaches: [JSONValue] = []
    var metrics: [JSONValue] = []
    /// Manual mode: never auto-reply or auto-close (the test drives the session).
    var manual = false
    func setManual() { manual = true }
    var base = ""
    func setBase(_ value: String) { base = value }
    func handle(_ request: LocalHTTPRequest) -> LocalHTTPResponse {
        let body = (try? JSONDecoder().decode(JSONValue.self, from: request.body)) ?? .null
        switch request.path {
        case "/daemon/heartbeat/batch":
            let status = body["agents"]?.array?.first?["status"]?.string ?? ""
            statuses.append(status)
            var agent: [String: JSONValue] = ["agent_id": .string("fixture-agent"), "next_poll_ms": .number(50)]
            if !assigned {
                assigned = true
                let message = JSONValue.object(["role": .string("user"), "body": .string("first é猫")])
                var task: [String: JSONValue] = ["id": .string("fixture-task"), "subject": .string("s"), "messages": .array(taskMessages ?? [message])]
                if let taskResume { task["resume"] = taskResume }
                agent["task"] = .object(task)
            } else if status == "waiting_input" && !replied && !manual {
                replied = true
                agent["reply"] = .string("second turn")
            }
            return .json(.object(["agents": .array([.object(agent)])]))
        case "/daemon/session/open":
            return .json(.object(["session_id": .string("01FIXTURESESSION")]))
        case "/daemon/session/notify":
            notifies.append(body["message"]?.string ?? "")
            notifyBodies.append(body)
            // The second paused reply is auto-closed by the server.
            return .json(.object(["message_id": .string("m\(notifies.count)"), "close": .bool(notifies.count == 2 && !manual)]))
        case "/daemon/session/close":
            close = body
            return .json(.object(["message_id": .string("final")]))
        case "/daemon/r2/presign":
            return .json(.object(["upload_url": .string(base + "/upload"), "key": .string("k")]))
        case "/upload":
            uploads += 1
            return .init()
        case "/daemon/session/metrics":
            metrics.append(body)
            return .json(.object(["ok": .bool(true)]))
        case "/daemon/session/message":
            imageMessages.append(body)
            return .json(.object(["message_id": .string("img-msg")]))
        case "/daemon/messages/img-msg/attach":
            imageAttaches.append(body)
            return .json(.object([:]))
        default:
            return .json(.object([:]))
        }
    }
}

@MainActor final class InteractiveEngineTests: PlatformTestCase {
    private func tmuxConnection() throws -> TmuxConnection {
        guard let executable = ExecutableLocator.find("tmux") ?? ExecutableLocator.find("/opt/homebrew/bin/tmux") ?? ExecutableLocator.find("/usr/local/bin/tmux")
        else { throw XCTSkip("tmux is required for interactive provider tests") }
        return TmuxConnection(executable: executable, socketPath: "/tmp/tsq-engine-test-" + UUID().uuidString.prefix(8) + ".sock")
    }

    func testLargeInitialPromptReachesInteractiveCLIIntact() async throws {
        let tmux = try tmuxConnection()
        let session = try TmuxTaskSession(tmux: tmux, sessionID: "large-prompt")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let prompt = String(repeating: "goal: '猫' $(exit 9) `literal`\n", count: 1100) + "\n"
        let command = ["/bin/sh", "-c", #"test -t 0 && test "$1" = resume && test "$2" = -- && printf %s "$3" > received && mv received done"#, "fake-codex", "resume"]
        try await session.start(command: command, initialArguments: ProviderKind.codex.initialPromptArguments(prompt),
                                directory: dir.path, environment: [:])
        let done = dir.appendingPathComponent("done")
        try await wait { FileManager.default.fileExists(atPath: done.path) }
        XCTAssertEqual(try Data(contentsOf: done), Data(prompt.utf8))
    }

    private func freePort() async throws -> Int {
        let probe = try LocalHTTPServer { _ in .init() }
        let port = try await probe.start()
        await probe.stop()
        return Int(port)
    }

    private func wait(_ timeout: Duration = .seconds(15), until condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !(await condition()) {
            guard ContinuousClock.now < deadline else { XCTFail("Timed out waiting for condition"); return }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private func makeEngine(script: String, binary: String = "claude", worker: InteractiveWorker, tmux: TmuxConnection, relay: String? = nil,
                            environment: [String: String] = ProcessInfo.processInfo.environment,
                            adjust: (inout InteractiveTiming) -> Void = { _ in },
                            errors: @escaping @Sendable (String) -> Void) async throws -> (DaemonEngine, LocalHTTPServer, URL) {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let bin = home.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        // Named `claude` so provider detection chooses Claude Code with no override.
        let executable = bin.appendingPathComponent(binary)
        try Data(script.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        let server = try LocalHTTPServer { await worker.handle($0) }
        let port = try await server.start()
        await worker.setBase("http://127.0.0.1:\(port)")
        let hooksPort = try await freePort()
        try Data("\(hooksPort)\n".utf8).write(to: home.appendingPathComponent("hooks-port"))
        let config = try DaemonConfiguration.parse("""
        [server]
        url = 'http://127.0.0.1:\(port)'
        [hooks]
        port = \(hooksPort)
        [[agents]]
        id = 'fixture-agent'
        name = 'Claude fixture'
        command = '\(executable.path)\(binary == "claude" ? " --dangerously-skip-permissions" : "")'
        work_dir = '\(home.path)'
        """)
        var timing = InteractiveTiming()
        timing.readyWait = .milliseconds(300); timing.submitWait = .milliseconds(100); timing.replyDelay = .milliseconds(100)
        adjust(&timing)
        let engine = DaemonEngine(configuration: config, paths: TaskSquadPaths(home: home), tokens: FixtureTokens(), environment: environment,
                                  tmux: tmux, timing: timing, relayServerURL: relay, onError: errors)
        return (engine, server, home)
    }

    func testOpenCodeGetsItsPromptOnlyOnceItsInputBoxIsDrawn() async throws {
        let tmux = try tmuxConnection()
        defer { Task { _ = try? await tmux.run(["kill-server"]) } }
        // Drops what is typed while it loads, as the real one does on a slow machine.
        let script = """
        #!/bin/bash
        cd "$(dirname "$0")"
        while read -r -t 2 early; do echo "$early" >> early; done
        echo 'tab agents  ctrl+p commands'
        IFS= read -r line; echo "$line" > typed
        sleep 30
        """
        let (engine, server, home) = try await makeEngine(script: script, binary: "opencode", worker: InteractiveWorker(), tmux: tmux, errors: { _ in })
        defer { try? FileManager.default.removeItem(at: home) }
        try await engine.start()
        let typed = home.appendingPathComponent("bin/typed")
        try await wait { FileManager.default.fileExists(atPath: typed.path) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent("bin/early").path), "typed before the box was drawn")
        await engine.stop()
        await server.stop()
    }

    func testClaudeRunsInTmuxPausesOnStopHookTakesReplyAndAutoCloses() async throws {
        let tmux = try tmuxConnection()
        defer { Task { _ = try? await tmux.run(["kill-server"]) } }
        // Reads each typed prompt, then reports the turn through the Stop hook URL
        // from the per-invocation --settings file, exactly as Claude Code would.
        let script = """
        #!/bin/sh
        settings=""
        while [ $# -gt 0 ]; do [ "$1" = "--settings" ] && settings="$2"; shift; done
        url=$(grep -o 'http://localhost:[0-9]*/hooks/stop?agent=[^"]*' "$settings" | grep -v failure | head -1 | sed -e 's/localhost/127.0.0.1/' -e 's/\\\\u0026/\\&/g')
        [ -n "$url" ] || exit 9
        printf 'READY %s\\n' "$TSQ_TASK_ID"
        n=0
        while IFS= read -r line; do
          n=$((n+1))
          printf 'got:%s\\n' "$line"
          curl -s -H "Authorization: Bearer $TSQ_HOOK_TOKEN" -X POST "$url" -H 'Content-Type: application/json' --data-binary "{\\"session_id\\":\\"cli-1\\",\\"stop_reason\\":\\"end_turn\\",\\"last_assistant_message\\":\\"turn$n:$line\\"}" >/dev/null
        done
        """
        let worker = InteractiveWorker()
        let (engine, server, home) = try await makeEngine(script: script, worker: worker, tmux: tmux, errors: { XCTFail($0) })
        defer { try? FileManager.default.removeItem(at: home) }
        try await engine.start()
        try await wait { await worker.notifies.count >= 1 }
        try await wait { await worker.notifies.count >= 2 }
        try await wait { await engine.snapshots().first?.mode == .idle }
        try await wait { (try? await tmux.panes().isEmpty) ?? true }
        let notifies = await worker.notifies
        XCTAssertEqual(notifies, ["turn1:first é猫", "turn2:second turn"])
        let close = await worker.close
        XCTAssertNil(close, "an auto-closed session must not post a second close")
        try await wait { await worker.uploads >= 2 }
        let statuses = await worker.statuses
        XCTAssertTrue(statuses.contains("waiting_input"))
        let taskID = await engine.snapshots().first?.taskID
        XCTAssertEqual(taskID, "")
        let journal = try String(contentsOf: home.appendingPathComponent(".tasksquad/tasks/fixture-task.jsonl"), encoding: .utf8)
        XCTAssertTrue(journal.contains("\"agent_turn\""))
        XCTAssertTrue(journal.contains("\"user_reply\""))
        let log = try String(contentsOf: home.appendingPathComponent(".tasksquad/logs/Claude-fixture/fixture-task.log"), encoding: .utf8)
        XCTAssertNotNil(log.range(of: #"(?m)^\S+ \[EVENT\] event=running via=tmux$"#, options: .regularExpression), log)
        XCTAssertTrue(log.contains("READY fixture-task"), log)
        XCTAssertTrue(log.contains("got:first é猫"), log)
        XCTAssertFalse(FileManager.default.fileExists(atPath: "/tmp/tsq-01FIXTURESESSION.fifo"))
        await engine.stop()
        await server.stop()
    }

    /// The startup gate: a CLI that never takes its prompt fails the task with a message that
    /// quotes its screen, instead of a task that never moves (Go: TestStartGateFailsWhenNothingStarts).
    func testCLIThatNeverStartsFailsWithItsScreen() async throws {
        let tmux = try tmuxConnection()
        defer { Task { _ = try? await tmux.run(["kill-server"]) } }
        let worker = InteractiveWorker()
        let (engine, server, home) = try await makeEngine(script: "#!/bin/sh\nprintf 'Choose the text style\\n'\nsleep 30\n",
                                                          worker: worker, tmux: tmux,
                                                          adjust: { $0.promptWatchInterval = .milliseconds(100); $0.startupDeadline = .seconds(1) },
                                                          errors: { XCTFail($0) })
        defer { try? FileManager.default.removeItem(at: home) }
        try await engine.start()
        try await wait { await worker.close != nil }
        let close = await worker.close
        XCTAssertEqual(close?["status"], .string("crashed"))
        let text = close?["final_text"]?.string ?? ""
        XCTAssertTrue(text.hasPrefix("Task could not start: claude-code did not take the prompt within 1s."), text)
        XCTAssertTrue(text.contains("Choose the text style"), text)
        try await wait { await engine.snapshots().first?.mode == .idle }
        await engine.stop()
        await server.stop()
    }

    /// A hook for the task opens the gate: the same slow screen is left alone once the CLI reports in.
    func testCLIThatReportsAHookPassesTheStartupGate() async throws {
        let tmux = try tmuxConnection()
        defer { Task { _ = try? await tmux.run(["kill-server"]) } }
        // Posts UserPromptSubmit to /hooks/event, as Claude Code's per-invocation settings make it do.
        let script = """
        #!/bin/sh
        settings=""
        while [ $# -gt 0 ]; do [ "$1" = "--settings" ] && settings="$2"; shift; done
        url=$(grep -o 'http://localhost:[0-9]*/hooks/event?agent=[^"]*' "$settings" | head -1 | sed -e 's/localhost/127.0.0.1/' -e 's/\\\\u0026/\\&/g')
        [ -n "$url" ] || exit 9
        curl -s -H "Authorization: Bearer $TSQ_HOOK_TOKEN" -X POST "$url" -H 'Content-Type: application/json' --data-binary '{"hook_event_name":"UserPromptSubmit"}' >/dev/null
        printf 'working\\n'
        sleep 30
        """
        let worker = InteractiveWorker()
        await worker.setManual()
        let (engine, server, home) = try await makeEngine(script: script, worker: worker, tmux: tmux,
                                                          adjust: { $0.promptWatchInterval = .milliseconds(100); $0.startupDeadline = .seconds(1) },
                                                          errors: { XCTFail($0) })
        defer { try? FileManager.default.removeItem(at: home) }
        try await engine.start()
        try await wait { await engine.snapshots().first?.mode == .running }
        try await Task.sleep(for: .seconds(2.5))
        let close = await worker.close
        XCTAssertNil(close, "a CLI that reported its start was stopped")
        let log = try String(contentsOf: home.appendingPathComponent(".tasksquad/logs/Claude-fixture/fixture-task.log"), encoding: .utf8)
        XCTAssertTrue(log.contains(#"event=started via="UserPromptSubmit hook""#), log)
        await engine.stop()
        await server.stop()
    }

    func testSessionEndingWithoutHookIsReportedAsCrash() async throws {
        let tmux = try tmuxConnection()
        defer { Task { _ = try? await tmux.run(["kill-server"]) } }
        let worker = InteractiveWorker()
        let (engine, server, home) = try await makeEngine(script: "#!/bin/sh\nprintf 'starting\\n'\nsleep 1\nprintf 'bye\\n'\nexit 3\n",
                                                          worker: worker, tmux: tmux, errors: { XCTFail($0) })
        defer { try? FileManager.default.removeItem(at: home) }
        try await engine.start()
        try await wait { await worker.close != nil }
        let close = await worker.close
        XCTAssertEqual(close?["status"], .string("crashed"))
        XCTAssertEqual(close?["final_text"]?.string?.contains("bye"), true)
        try await wait { await engine.snapshots().first?.mode == .idle }
        await engine.stop()
        await server.stop()
    }

    /// Claude Code's Stop hook URL from the per-invocation --settings file, then
    /// `line` reads one typed prompt. Shared by the resume tests below.
    private static let claudeHookPrelude = """
    #!/bin/sh
    printf '%s\\n' "$@" > "$PWD/argv.txt"
    settings=""
    while [ $# -gt 0 ]; do [ "$1" = "--settings" ] && settings="$2"; shift; done
    url=$(grep -o 'http://localhost:[0-9]*/hooks/stop?agent=[^"]*' "$settings" | grep -v failure | head -1 | sed -e 's/localhost/127.0.0.1/' -e 's/\\\\u0026/\\&/g')
    [ -n "$url" ] || exit 9
    IFS= read -r line

    """

    func testCLIExitingWhileWaitingDetachesInsteadOfFailing() async throws {
        let tmux = try tmuxConnection()
        defer { Task { _ = try? await tmux.run(["kill-server"]) } }
        // One turn through the Stop hook, then the CLI goes away while waiting.
        let script = Self.claudeHookPrelude + """
        curl -s -H "Authorization: Bearer $TSQ_HOOK_TOKEN" -X POST "$url" -H 'Content-Type: application/json' --data-binary '{"session_id":"cli-1","stop_reason":"end_turn","last_assistant_message":"done one"}' >/dev/null
        sleep 1
        exit 0
        """
        let worker = InteractiveWorker()
        await worker.setManual()
        let (engine, server, home) = try await makeEngine(script: script, worker: worker, tmux: tmux, errors: { XCTFail($0) })
        defer { try? FileManager.default.removeItem(at: home) }
        try await engine.start()
        try await wait { await worker.close != nil }
        let notify = await worker.notifyBodies.first
        XCTAssertEqual(notify?["provider"], .string("claude-code"))
        XCTAssertEqual(notify?["provider_session_id"], .string("cli-1"), "the CLI session must reach the server for a later resume")
        let close = await worker.close
        XCTAssertEqual(close?["status"], .string("detached"))
        XCTAssertEqual(close?["resume_failed"], .bool(false))
        XCTAssertNil(close?["final_text"], "detaching must not post a reply")
        try await wait { await engine.snapshots().first?.mode == .idle }
        let journal = try String(contentsOf: home.appendingPathComponent(".tasksquad/tasks/fixture-task.jsonl"), encoding: .utf8)
        XCTAssertTrue(journal.contains(#""type":"task_end","status":"detached""#), journal)
        await engine.stop()
        await server.stop()
    }

    func testStoppingTheEngineKeepsARunningTaskOpen() async throws {
        let tmux = try tmuxConnection()
        defer { Task { _ = try? await tmux.run(["kill-server"]) } }
        let worker = InteractiveWorker()
        await worker.setManual()
        let (engine, server, home) = try await makeEngine(script: "#!/bin/sh\ntouch \"$PWD/up\"\nsleep 60\n", worker: worker, tmux: tmux, errors: { XCTFail($0) })
        defer { try? FileManager.default.removeItem(at: home) }
        try await engine.start()
        try await wait { FileManager.default.fileExists(atPath: home.appendingPathComponent("up").path) }
        await engine.stop()
        let close = await worker.close
        XCTAssertEqual(close?["status"], .string("detached"), "quitting the daemon must not fail the task")
        XCTAssertNil(close?["final_text"], "a scrape of the terminal is not a reply")
        let messages = await worker.imageMessages
        XCTAssertEqual(messages.map { $0["message"]?.string }, [DaemonEngine.interruptedMessage])
        let panes = (try? await tmux.panes().count) ?? 0
        XCTAssertEqual(panes, 0)
        await server.stop()
    }

    func testStoppingTheEngineWhileWaitingForAReplyKeepsTheTaskOpenQuietly() async throws {
        let tmux = try tmuxConnection()
        defer { Task { _ = try? await tmux.run(["kill-server"]) } }
        let script = Self.claudeHookPrelude + """
        curl -s -H "Authorization: Bearer $TSQ_HOOK_TOKEN" -X POST "$url" -H 'Content-Type: application/json' --data-binary '{"session_id":"cli-1","stop_reason":"end_turn","last_assistant_message":"which file?"}' >/dev/null
        sleep 60
        """
        let worker = InteractiveWorker()
        await worker.setManual()
        let (engine, server, home) = try await makeEngine(script: script, worker: worker, tmux: tmux, errors: { XCTFail($0) })
        defer { try? FileManager.default.removeItem(at: home) }
        try await engine.start()
        try await wait { await engine.snapshots().first?.mode == .waitingInput }
        await engine.stop()
        let close = await worker.close
        XCTAssertEqual(close?["status"], .string("detached"))
        let messages = await worker.imageMessages
        XCTAssertTrue(messages.isEmpty, "the agent's question is already the last message")
        await server.stop()
    }

    func testResumedTaskReopensTheCLISessionWithOnlyTheNewReply() async throws {
        let tmux = try tmuxConnection()
        defer { Task { _ = try? await tmux.run(["kill-server"]) } }
        let resumeID = "6f75c202-a633-4804-8b23-5937aa47f17f"
        let claudeDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: claudeDir) }
        let project = claudeDir.appendingPathComponent("projects/-fixture")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try Data("{}\n".utf8).write(to: project.appendingPathComponent(resumeID + ".jsonl"))
        let script = Self.claudeHookPrelude + """
        curl -s -H "Authorization: Bearer $TSQ_HOOK_TOKEN" -X POST "$url" -H 'Content-Type: application/json' --data-binary "{\\"session_id\\":\\"\(resumeID)\\",\\"stop_reason\\":\\"end_turn\\",\\"last_assistant_message\\":\\"resumed:$line\\"}" >/dev/null
        sleep 30
        """
        let worker = InteractiveWorker()
        await worker.setManual()
        await worker.setTask(messages: [
            .object(["role": .string("user"), "body": .string("first")]),
            .object(["role": .string("agent"), "body": .string("which file?")]),
            .object(["role": .string("user"), "body": .string("the config one")]),
        ], resume: .object(["provider": .string("claude-code"), "session_id": .string(resumeID)]))
        var environment = ProcessInfo.processInfo.environment
        environment["CLAUDE_CONFIG_DIR"] = claudeDir.path
        let (engine, server, home) = try await makeEngine(script: script, worker: worker, tmux: tmux, environment: environment, errors: { XCTFail($0) })
        defer { try? FileManager.default.removeItem(at: home) }
        try await engine.start()
        try await wait { await worker.notifies.count >= 1 }
        let notifies = await worker.notifies
        XCTAssertEqual(notifies, ["resumed:the config one"], "a resumed session gets only the unanswered reply")
        let argv = try String(contentsOf: home.appendingPathComponent("argv.txt"), encoding: .utf8).split(separator: "\n").map(String.init)
        XCTAssertEqual(Array(argv.suffix(2)), ["--resume", resumeID])
        let journal = try String(contentsOf: home.appendingPathComponent(".tasksquad/tasks/fixture-task.jsonl"), encoding: .utf8)
        XCTAssertTrue(journal.contains(#""type":"resume","provider":"claude-code","cli_session_id":"\#(resumeID)""#), journal)
        await engine.stop()
        await server.stop()
    }

    func testPiHookDoesNotMaskFailedExitAndStderrBecomesTheMessage() async throws {
        let tmux = try tmuxConnection()
        // Real Pi fires agent_end (-> stop hook, empty message) even when the model
        // call fails, then prints the error to stderr and exits non-zero.
        let script = """
        #!/bin/sh
        [ "$1" = "-p" ] || exit 23
        ext=.pi/extensions/tasksquad.ts
        port=$(grep -o 'http://localhost:[0-9]*' "$ext" | head -1 | sed 's/.*://')
        grep -q 'process.env.TSQ_TASK_ID' "$ext" || exit 25
        path="/hooks/stop?agent=$TSQ_AGENT_ID&task_id=$TSQ_TASK_ID&provider=pi"
        curl -s -H "Authorization: Bearer $TSQ_HOOK_TOKEN" -X POST "http://127.0.0.1:$port$path" -H 'Content-Type: application/json' --data-binary '{"stop_reason":"idle","message":""}' >/dev/null
        echo 'Error: model omlx/default is not loaded' >&2
        exit 1
        """
        let worker = InteractiveWorker()
        let (engine, server, home) = try await makeEngine(script: script, binary: "pi", worker: worker, tmux: tmux, errors: { XCTFail($0) })
        defer { try? FileManager.default.removeItem(at: home) }
        try await engine.start()
        try await wait { await worker.close != nil }
        let close = await worker.close
        XCTAssertEqual(close?["status"], .string("crashed"))
        XCTAssertEqual(close?["final_text"], .string("Agent process failed:\nError: model omlx/default is not loaded"))
        try await wait { await engine.snapshots().first?.mode == .idle }
        await engine.stop()
        await server.stop()
    }

    /// A Pi turn posts its reply, reports the Pi session and detaches (task open,
    /// agent idle). A task carrying that session re-spawns `pi --session <id> -p
    /// <only the new reply>`.
    func testPiFollowUpResumesTheSessionAndEachTurnDetaches() async throws {
        let tmux = try tmuxConnection()
        defer { Task { _ = try? await tmux.run(["kill-server"]) } }
        let id = "01a1807b-d4cf-732f-a57d-cc9414b962bd"
        let sessions = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: sessions) }
        try FileManager.default.createDirectory(at: sessions.appendingPathComponent("--work--"), withIntermediateDirectories: true)
        let transcript = sessions.appendingPathComponent("--work--/2026-10-28T03-00-00-000Z_\(id).jsonl")
        let script = """
        #!/bin/sh
        printf '%s\\n' "$@" > "$PWD/argv.txt"
        ext=.pi/extensions/tasksquad.ts
        port=$(grep -o 'http://localhost:[0-9]*' "$ext" | head -1 | sed 's/.*://')
        grep -q 'process.env.TSQ_TASK_ID' "$ext" || exit 25
        path="/hooks/stop?agent=$TSQ_AGENT_ID&task_id=$TSQ_TASK_ID&provider=pi"
        curl -s -H "Authorization: Bearer $TSQ_HOOK_TOKEN" -X POST "http://127.0.0.1:$port$path" -H 'Content-Type: application/json' --data-binary '{"stop_reason":"idle","message":"answer","transcript_path":"\(transcript.path)"}' >/dev/null
        exit 0
        """
        let worker = InteractiveWorker()
        await worker.setManual()
        await worker.setTask(messages: [
            .object(["role": .string("user"), "body": .string("first question")]),
            .object(["role": .string("agent"), "body": .string("earlier answer")]),
            .object(["role": .string("user"), "body": .string("follow up")]),
        ], resume: .object(["provider": .string("pi"), "session_id": .string(id)]))
        var environment = ProcessInfo.processInfo.environment
        environment["PI_CODING_AGENT_SESSION_DIR"] = sessions.path
        let (engine, server, home) = try await makeEngine(script: script, binary: "pi", worker: worker, tmux: tmux, environment: environment, errors: { XCTFail($0) })
        defer { try? FileManager.default.removeItem(at: home) }
        // The session is recorded for the agent's work dir (makeEngine uses home).
        try Data(#"{"type":"session","id":"\#(id)","cwd":"\#(home.path)"}"#.utf8 + Data("\n".utf8)).write(to: transcript)
        try await engine.start()
        try await wait { await worker.close != nil }
        let argv = try String(contentsOf: home.appendingPathComponent("argv.txt"), encoding: .utf8).split(separator: "\n").map(String.init)
        XCTAssertEqual(Array(argv.prefix(2)), ["--session", id])
        XCTAssertEqual(Array(argv.suffix(2)), ["-p", "follow up"], "a resumed Pi session gets only the new reply")
        let notify = await worker.notifyBodies.first
        XCTAssertEqual(notify?["message"], .string("answer"))
        XCTAssertEqual(notify?["provider"], .string("pi"))
        XCTAssertEqual(notify?["provider_session_id"], .string(id))
        let close = await worker.close
        XCTAssertEqual(close?["status"], .string("detached"), "a finished Pi turn keeps the task open")
        try await wait { await engine.snapshots().first?.mode == .idle }
        await engine.stop()
        await server.stop()
    }

    /// Like Go, stdout-only agents still get the hook listener (`tsq send-image`,
    /// supervisor). Unlike Go's silent goroutine, a taken port fails start clearly.
    func testStdoutOnlyConfigurationListensForHooksAndReportsABusyPort() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        func config(_ port: Int) throws -> DaemonConfiguration {
            try DaemonConfiguration.parse("""
            [server]
            url = 'http://127.0.0.1:1'
            [hooks]
            port = \(port)
            [[agents]]
            id = 'a'
            name = 'a'
            command = '/bin/echo'
            provider = 'stdout'
            work_dir = '/tmp'
            """)
        }
        let port = try await freeLoopbackPort()
        let engine = DaemonEngine(configuration: try config(port), paths: TaskSquadPaths(home: home), tokens: FixtureTokens())
        try await engine.start()
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/hooks/attach")!)
        request.httpMethod = "POST"
            request.setValue("Bearer " + (try LocalHookAuth.read(port: request.url!.port!, paths: .init(home: home))), forHTTPHeaderField: "Authorization")
        request.httpBody = Data(#"{"task_id":"none","path":"/tmp/x.png"}"#.utf8)
        let (_, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 404, "listener up, no agent on that task")
        func hook(_ path: String, _ body: String) async throws -> (Int, String) {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
            request.httpMethod = "POST"; request.httpBody = Data(body.utf8)
            request.setValue("Bearer " + (try LocalHookAuth.read(port: request.url!.port!, paths: .init(home: home))), forHTTPHeaderField: "Authorization")
            let (data, response) = try await URLSession.shared.data(for: request)
            return ((response as? HTTPURLResponse)?.statusCode ?? 0, String(decoding: data, as: UTF8.self))
        }
        // Go hooks_test: verdict validation and a trigger with the supervisor disabled.
        let r1 = try await hook("/hooks/supervisor", #"{"status":"resolved"}"#); XCTAssertEqual(r1.0, 400)
        let r2 = try await hook("/hooks/supervisor", #"{"task_id":"t","status":"bogus"}"#); XCTAssertEqual(r2.0, 400)
        let r3 = try await hook("/hooks/supervisor", #"{"task_id":"t","status":"resolved","summary":"\#(String(repeating: "x", count: 1001))"}"#); XCTAssertEqual(r3.0, 400)
        let r4 = try await hook("/hooks/supervisor", #"{"task_id":"t","status":"resolved","summary":"ok"}"#); XCTAssertEqual(r4.0, 200)
        let trigger = try await hook("/hooks/trigger-supervisor", #"{"task_id":"t"}"#)
        XCTAssertEqual(trigger.0, 409)
        XCTAssertTrue(trigger.1.contains("supervisor disabled"), trigger.1)
        let r5 = try await hook("/hooks/trigger-supervisor", "{}"); XCTAssertEqual(r5.0, 400)
        await engine.stop()

        let blocker = try LocalHTTPServer { _ in .init() }
        let busy = try await blocker.start()
        let second = DaemonEngine(configuration: try config(Int(busy)), paths: TaskSquadPaths(home: home), tokens: FixtureTokens())
        do { try await second.start(); XCTFail("expected a busy-port error"); await second.stop() }
        catch { XCTAssertTrue(error.localizedDescription.contains("Could not listen for provider hooks"), error.localizedDescription) }
        await blocker.stop()
    }

    /// `tsq send-image` → POST /hooks/attach: a message, then an encrypted image upload routed to image_key.
    func testAttachHookSendsImageForCurrentTaskOnly() async throws {
        let tmux = try tmuxConnection()
        defer { Task { _ = try? await tmux.run(["kill-server"]) } }
        let script = """
        #!/bin/sh
        settings=""
        while [ $# -gt 0 ]; do [ "$1" = "--settings" ] && settings="$2"; shift; done
        url=$(grep -o 'http://localhost:[0-9]*/hooks/stop?agent=[^"]*' "$settings" | grep -v failure | head -1 | sed -e 's/localhost/127.0.0.1/' -e 's/\\\\u0026/\\&/g')
        base=${url%%/hooks/*}
        printf 'READY\\n'
        IFS= read -r line
        printf 'PNG' > shot.png
        printf 'txt' > notes.txt
        curl -s -H "Authorization: Bearer $TSQ_HOOK_TOKEN" -o /dev/null -w '%{http_code}\\n' -X POST "$base/hooks/attach" --data-binary "{\\"task_id\\":\\"stale\\",\\"path\\":\\"$PWD/shot.png\\"}" > codes
        curl -s -H "Authorization: Bearer $TSQ_HOOK_TOKEN" -o /dev/null -w '%{http_code}\\n' -X POST "$base/hooks/attach" --data-binary "{\\"task_id\\":\\"$TSQ_TASK_ID\\",\\"path\\":\\"$PWD/notes.txt\\"}" >> codes
        curl -s -H "Authorization: Bearer $TSQ_HOOK_TOKEN" -o /dev/null -w '%{http_code}\\n' -X POST "$base/hooks/attach" --data-binary "{\\"task_id\\":\\"$TSQ_TASK_ID\\"}" >> codes
        curl -s -H "Authorization: Bearer $TSQ_HOOK_TOKEN" -o /dev/null -w '%{http_code}\\n' -X POST "$base/hooks/attach" --data-binary "{\\"task_id\\":\\"$TSQ_TASK_ID\\",\\"path\\":\\"$PWD/shot.png\\",\\"caption\\":\\"Look 猫\\"}" >> codes
        curl -s -H "Authorization: Bearer $TSQ_HOOK_TOKEN" -X POST "$url" --data-binary '{"session_id":"cli-1","stop_reason":"end_turn","last_assistant_message":"done"}' >/dev/null
        sleep 30
        """
        let worker = InteractiveWorker()
        // No automatic reply: it would resume the task before stop(), which then posts an
        // "interrupted" session message and races with the image message this test counts.
        await worker.setManual()
        let errors = AttachErrors()
        let (engine, server, home) = try await makeEngine(script: script, worker: worker, tmux: tmux, errors: { message in Task { await errors.add(message) } })
        defer { try? FileManager.default.removeItem(at: home) }
        try await engine.start()
        try await wait { await worker.notifies.count >= 1 }
        await engine.stop()
        await server.stop()
        let codes = try String(contentsOf: home.appendingPathComponent("codes"), encoding: .utf8)
        XCTAssertEqual(codes.split(separator: "\n"), ["404", "500", "400", "200"])
        let messages = await worker.imageMessages
        XCTAssertEqual(messages.count, 1)
        XCTAssertEqual(messages.first?["message"]?.string, "Look 猫")
        XCTAssertEqual(messages.first?["type"]?.string, "output")
        XCTAssertEqual(messages.first?["session_id"]?.string, "01FIXTURESESSION")
        let attaches = await worker.imageAttaches
        XCTAssertEqual(attaches.first?["image_key"]?.string, "k")
        XCTAssertEqual(attaches.first?["filename"]?.string, "shot.png")
        XCTAssertEqual(attaches.first?["mime_type"]?.string, "image/png")
        XCTAssertNil(attaches.first?["transcript_key"])
        XCTAssertEqual(DaemonEngine.imageMIMEType(forExtension: "JPEG"), "image/jpeg")
        XCTAssertNil(DaemonEngine.imageMIMEType(forExtension: "bmp"))
    }


    /// Ported from hooks/event_test.go: /hooks/event feeds only the current task's
    /// collector (body-less Claw events too) and its lifecycle reaches the session report.
    func testEventHookFeedsCurrentTaskLifecycleIntoSessionReport() async throws {
        let tmux = try tmuxConnection()
        defer { Task { _ = try? await tmux.run(["kill-server"]) } }
        let script = """
        #!/bin/sh
        settings=""
        while [ $# -gt 0 ]; do [ "$1" = "--settings" ] && settings="$2"; shift; done
        url=$(grep -o 'http://localhost:[0-9]*/hooks/stop?agent=[^"]*' "$settings" | grep -v failure | head -1 | sed -e 's/localhost/127.0.0.1/' -e 's/\\\\u0026/\\&/g')
        event=$(grep -o 'http://localhost:[0-9]*/hooks/event?agent=[^"]*' "$settings" | head -1 | sed -e 's/localhost/127.0.0.1/' -e 's/\\\\u0026/\\&/g')
        stale=$(printf '%s' "$event" | sed 's/task_id=[^&]*/task_id=stale/')
        printf 'READY\\n'
        IFS= read -r line
        curl -s -H "Authorization: Bearer $TSQ_HOOK_TOKEN" -X POST "$event" --data-binary '{"hook_event_name":"PreToolUse","tool_name":"Bash","tool_use_id":"x"}' > reply
        curl -s -H "Authorization: Bearer $TSQ_HOOK_TOKEN" -X POST "$stale" --data-binary '{"hook_event_name":"PreToolUse","tool_name":"Read","tool_use_id":"y"}' >/dev/null
        curl -s -H "Authorization: Bearer $TSQ_HOOK_TOKEN" -X POST "$event&event=PreToolUse&tool=Glob" >/dev/null
        curl -s -H "Authorization: Bearer $TSQ_HOOK_TOKEN" -X POST "$event&event=PostToolUse&tool=Glob" >/dev/null
        curl -s -H "Authorization: Bearer $TSQ_HOOK_TOKEN" -X POST "$url" --data-binary '{"session_id":"cli-1","stop_reason":"end_turn","last_assistant_message":"done"}' >/dev/null
        # The server auto-closes the second paused reply, which posts the session report.
        while IFS= read -r line; do
          curl -s -H "Authorization: Bearer $TSQ_HOOK_TOKEN" -X POST "$url" --data-binary '{"session_id":"cli-1","stop_reason":"end_turn","last_assistant_message":"again"}' >/dev/null
        done
        """
        let worker = InteractiveWorker()
        let (engine, server, home) = try await makeEngine(script: script, worker: worker, tmux: tmux, errors: { _ in })
        defer { try? FileManager.default.removeItem(at: home) }
        try await engine.start()
        try await wait { await worker.notifies.count >= 1 }
        try await wait { await !worker.metrics.isEmpty }
        await engine.stop()
        await server.stop()
        XCTAssertEqual(try String(contentsOf: home.appendingPathComponent("reply"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines), "{}")
        let lifecycle = await worker.metrics.first?["lifecycle"]
        XCTAssertEqual(lifecycle?["tools"]?["Bash"]?["calls"]?.number, 1)
        XCTAssertEqual(lifecycle?["tools"]?["Glob"]?["calls"]?.number, 1)
        XCTAssertNil(lifecycle?["tools"]?["Read"], "a hook for a stale task was recorded")
        XCTAssertEqual(lifecycle?["source"]?.string, "hooks")
    }


    /// Go's terminal relay for regular tasks: raw PTY bytes stream to /terminal/<session>
    /// with daemon auth headers, and browser input reaches the CLI mid-turn. A prompt typed
    /// while the task waits opens a new turn whose reply is posted too.
    func testTaskStreamsToRelayAndTakesBrowserInputAtAnyTime() async throws {
        let tmux = try tmuxConnection()
        defer { Task { _ = try? await tmux.run(["kill-server"]) } }
        let relay = try RelayFixture()
        defer { relay.stop() }
        let script = """
        #!/bin/sh
        settings=""
        while [ $# -gt 0 ]; do [ "$1" = "--settings" ] && settings="$2"; shift; done
        url=$(grep -o 'http://localhost:[0-9]*/hooks/stop?agent=[^"]*' "$settings" | grep -v failure | head -1 | sed -e 's/localhost/127.0.0.1/' -e 's/\\\\u0026/\\&/g')
        event=$(grep -o 'http://localhost:[0-9]*/hooks/event?agent=[^"]*' "$settings" | head -1 | sed -e 's/localhost/127.0.0.1/' -e 's/\\\\u0026/\\&/g')
        printf 'RELAY-OUT \\342\\234\\223\\n'
        IFS= read -r line
        printf 'prompt:%s\\n' "$line"
        touch ready
        IFS= read -r second
        printf 'second:%s\\n' "$second"
        curl -s -H "Authorization: Bearer $TSQ_HOOK_TOKEN" -X POST "$url" --data-binary '{"session_id":"cli-1","stop_reason":"end_turn","last_assistant_message":"done"}' >/dev/null
        while IFS= read -r more; do
          curl -s -H "Authorization: Bearer $TSQ_HOOK_TOKEN" -X POST "$event" --data-binary '{"hook_event_name":"UserPromptSubmit"}' >/dev/null
          curl -s -H "Authorization: Bearer $TSQ_HOOK_TOKEN" -X POST "$url" --data-binary "{\\"session_id\\":\\"cli-1\\",\\"stop_reason\\":\\"end_turn\\",\\"last_assistant_message\\":\\"typed:$more\\"}" >/dev/null
        done
        """
        let worker = InteractiveWorker()
        await worker.setManual()
        let (engine, server, home) = try await makeEngine(script: script, worker: worker, tmux: tmux, relay: "http://127.0.0.1:\(relay.port)", errors: { _ in })
        defer { try? FileManager.default.removeItem(at: home) }
        try await engine.start()
        try await wait { FileManager.default.fileExists(atPath: home.appendingPathComponent("ready").path) }
        XCTAssertEqual(relay.connectionCount, 1)
        XCTAssertEqual(relay.firstHeaders["authorization"], "Bearer fixture-token")
        XCTAssertEqual(relay.firstHeaders["x-tsq-agent"], "fixture-agent")
        try await wait { String(decoding: relay.bytes, as: UTF8.self).contains("RELAY-OUT ✓") }
        let port = try XCTUnwrap(try String(contentsOf: home.appendingPathComponent("hooks-port"), encoding: .utf8).split(separator: "\n").first)
        // Lifecycle hooks become the inbox's live status line, sent as relay text frames.
        var event = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/hooks/event?agent=fixture-agent&task_id=fixture-task")!)
        event.httpMethod = "POST"
        event.setValue("Bearer " + (try LocalHookAuth.read(port: event.url!.port!, paths: .init(home: home))), forHTTPHeaderField: "Authorization")
        event.httpBody = Data(#"{"hook_event_name":"PreToolUse","tool_name":"Read","tool_input":{"file_path":"/repo/README.md"}}"#.utf8)
        _ = try await URLSession.shared.data(for: event)
        try await wait { relay.texts.contains(#"{"t":"status","text":"Reading README.md"}"#) }
        XCTAssertFalse(String(decoding: relay.bytes, as: UTF8.self).contains("Reading README.md"), "status stays out of the PTY stream")
        relay.send(#"{"t":"i","d":"\#(Data("late\r".utf8).base64EncodedString())"}"#)
        try await wait { String(decoding: relay.bytes, as: UTF8.self).contains("second:late") }
        try await wait { await engine.snapshots().first?.mode == .waitingInput }
        // The paused turn clears the status line, even with no Stop lifecycle hook.
        try await wait { relay.texts.last == #"{"t":"status","text":""}"# }
        relay.send(#"{"t":"i","d":"\#(Data("idle\r".utf8).base64EncodedString())"}"#)
        try await wait { await worker.notifies.count >= 2 }
        let notifies = await worker.notifies
        XCTAssertEqual(notifies, ["done", "typed:idle"])
        await engine.stop()
        await server.stop()
    }


    /// Go hooks codex_test: the title-generation turn is ignored, a real turn pauses
    /// once, duplicates are dropped, and the next turn is accepted.
    func testCodexIgnoresTitleTurnAndDuplicateCallbacks() async throws {
        let tmux = try tmuxConnection()
        defer { Task { _ = try? await tmux.run(["kill-server"]) } }
        let script = """
        #!/bin/sh
        url=$(printf '%s ' "$@" | grep -o 'http://127.0.0.1:[0-9]*/hooks/codex?[^" ]*' | head -1 | sed 's/\\\\u0026/\\&/g')
        post() { curl -s -H "Authorization: Bearer $TSQ_HOOK_TOKEN" -X POST "$url" -H 'Content-Type: application/json' --data-binary "$1" >/dev/null; }
        printf 'READY\\n'
        post '{"type":"agent-turn-complete","thread-id":"title-thread","turn-id":"t1","input-messages":["Generate a concise, single-line task title of at most 36 characters."],"last-assistant-message":"{\\"title\\":\\"x\\"}"}'
        post '{"type":"agent-turn-complete","thread-id":"thread-a","turn-id":"1","last-assistant-message":"REAL"}'
        post '{"type":"agent-turn-complete","thread-id":"thread-a","turn-id":"1","last-assistant-message":"DUPLICATE"}'
        n=1
        while IFS= read -r line; do n=$((n+1)); post "{\\"type\\":\\"agent-turn-complete\\",\\"thread-id\\":\\"thread-a\\",\\"turn-id\\":\\"$n\\",\\"last-assistant-message\\":\\"again\\"}"; done
        """
        let worker = InteractiveWorker()
        let (engine, server, home) = try await makeEngine(script: script, binary: "codex", worker: worker, tmux: tmux, errors: { _ in })
        defer { try? FileManager.default.removeItem(at: home) }
        try await engine.start()
        try await wait { await worker.notifies.count >= 2 }
        let notifies = await worker.notifies
        XCTAssertEqual(notifies, ["REAL", "again"])
        await engine.stop()
        await server.stop()
    }

    /// Go hooks_test (Pi): an empty agent_end defers to the exit code (crashed on
    /// exit 1); an error stop carries its text into the final reply.
    func testPiStopEmptyDefersToExitAndErrorCarriesMessage() async throws {
        let tmux = try tmuxConnection()
        for (message, expected) in [("", ""), ("Pi model call failed (google/gemini): API key not valid.", "Pi model call failed (google/gemini): API key not valid.")] {
            let reason = message.isEmpty ? "idle" : "error"
            let script = """
            #!/bin/sh
            url=$(grep -o 'http://localhost:[0-9]*' .pi/extensions/tasksquad.ts | head -1)
            query="/hooks/stop?agent=$TSQ_AGENT_ID&task_id=$TSQ_TASK_ID&provider=pi"
            curl -s -H "Authorization: Bearer $TSQ_HOOK_TOKEN" -X POST "$url$query" --data-binary '{"stop_reason":"\(reason)","message":"\(message)","transcript_path":""}' >/dev/null
            sleep 0.3
            exit 1
            """
            let worker = InteractiveWorker()
            let (engine, server, home) = try await makeEngine(script: script, binary: "pi", worker: worker, tmux: tmux, errors: { _ in })
            try await engine.start()
            try await wait { await worker.close != nil }
                let close = await worker.close
            XCTAssertEqual(close?["status"]?.string, "crashed", "exit 1 decides, whatever the hook said")
            if !expected.isEmpty { XCTAssertEqual(close?["final_text"]?.string, expected) }
            await engine.stop()
            await server.stop()
            try? FileManager.default.removeItem(at: home)
        }
    }


    /// Go agent/terminal_control_test: native terminal input joins the task lifecycle
    /// (origin/pane/task checks, Unicode, waiting_input → running, one reply per turn)
    /// and a scoped close completes the task "closed" without touching other sessions.
    func testManagedTerminalTwoTurnsAndScopedClose() async throws {
        let tmux = try tmuxConnection()
        defer { Task { _ = try? await tmux.run(["kill-server"]) } }
        let script = """
        #!/bin/sh
        url=$(printf '%s ' "$@" | grep -o 'http://127.0.0.1:[0-9]*/hooks/codex?[^" ]*' | head -1 | sed 's/\\\\u0026/\\&/g')
        post() { curl -s -H "Authorization: Bearer $TSQ_HOOK_TOKEN" -X POST "$url" -H 'Content-Type: application/json' --data-binary "{\\"type\\":\\"agent-turn-complete\\",\\"thread-id\\":\\"thread\\",\\"turn-id\\":\\"$1\\",\\"last-assistant-message\\":\\"$2\\"}" >/dev/null; }
        post 1 FIRST
        while IFS= read -r line; do post 2 "SECOND $line"; post 2 DUPLICATE; done
        """
        let worker = InteractiveWorker()
        await worker.setManual()
        let (engine, server, home) = try await makeEngine(script: script, binary: "codex", worker: worker, tmux: tmux, errors: { _ in })
        defer { try? FileManager.default.removeItem(at: home) }
        _ = try await tmux.run(["new-session", "-d", "-s", "unrelated", "/bin/cat"])
        try await engine.start()
        try await wait { await worker.notifies == ["FIRST"] }
        try await wait { await engine.snapshots().first?.mode == .waitingInput }
        let port = try String(contentsOf: home.appendingPathComponent("hooks-port"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let pane = try await tmux.run(["display-message", "-p", "-t", "tsq-01FIXTURESESSION", "#{pane_id}"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let other = try await tmux.run(["display-message", "-p", "-t", "unrelated", "#{pane_id}"]).trimmingCharacters(in: .whitespacesAndNewlines)
        func call(_ path: String, _ body: [String: Any], origin: String? = nil) async throws -> Int {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
            request.httpMethod = "POST"
            request.setValue("Bearer " + (try LocalHookAuth.read(port: request.url!.port!, paths: .init(home: home))), forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if let origin { request.setValue(origin, forHTTPHeaderField: "Origin") }
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            return (try await URLSession.shared.data(for: request).1 as? HTTPURLResponse)?.statusCode ?? 0
        }
        var input: [String: Any] = ["agent_id": "fixture-agent", "task_id": "fixture-task", "session": "tsq-01FIXTURESESSION", "pane": pane,
                                    "data": Data("café 猫\r".utf8).base64EncodedString(), "submit": true]
        var code = try await call("/hooks/terminal/input", input, origin: "https://untrusted.example"); XCTAssertEqual(code, 403)
        input["pane"] = other
        code = try await call("/hooks/terminal/input", input); XCTAssertEqual(code, 409, "cross-session input")
        input["pane"] = pane; input["task_id"] = "stale"
        code = try await call("/hooks/terminal/input", input); XCTAssertEqual(code, 409, "stale task input")
        input["task_id"] = "fixture-task"
        code = try await call("/hooks/terminal/input", input); XCTAssertEqual(code, 204)
        try await wait { await worker.notifies.count >= 2 }
        try await Task.sleep(for: .milliseconds(200))
        let notifies = await worker.notifies
        XCTAssertEqual(notifies, ["FIRST", "SECOND café 猫"], "one reply per turn; the duplicate is dropped")
        let journal = try String(contentsOf: home.appendingPathComponent(".tasksquad/tasks/fixture-task.jsonl"), encoding: .utf8)
        XCTAssertEqual(journal.components(separatedBy: #""type":"agent_turn""#).count - 1, 2, journal)

        var close: [String: Any] = ["agent_id": "fixture-agent", "task_id": "stale", "session": "tsq-01FIXTURESESSION"]
        code = try await call("/hooks/terminal/close", close); XCTAssertEqual(code, 409, "stale close")
        close["task_id"] = "fixture-task"
        code = try await call("/hooks/terminal/close", close); XCTAssertEqual(code, 204)
        try await wait { await worker.close != nil }
        let closeBody = await worker.close
        XCTAssertEqual(closeBody?["status"]?.string, "closed")
        try await wait { await engine.snapshots().first?.mode == .idle }
        let sessions = try await tmux.run(["list-sessions", "-F", "#{session_name}"])
        XCTAssertFalse(sessions.contains("tsq-01FIXTURESESSION")); XCTAssertTrue(sessions.contains("unrelated"))
        code = try await call("/hooks/terminal/close", close); XCTAssertEqual(code, 409, "repeated close")
        await engine.stop()
        await server.stop()
    }


    /// Go agent/spawn_failure_test: a missing CLI (pipe provider) or missing tmux
    /// (interactive provider) closes the server session "crashed", leaves the agent
    /// idle and writes task_end — without waiting on an output reader that never opens.
    func testSpawnFailureClosesSessionAndLeavesAgentIdle() async throws {
        for (name, provider, tmuxPath) in [("missing-command", "stdout", "tmux"), ("missing-tmux", "codex", "/nonexistent/tmux")] {
            let worker = InteractiveWorker()
            await worker.setManual()
            let server = try LocalHTTPServer { await worker.handle($0) }
            let port = try await server.start()
            let home = FileManager.default.temporaryDirectory.appendingPathComponent("tsq-spawn-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            let hooksPort = try await freePort()
            let config = try DaemonConfiguration.parse("""
            [server]
            url = 'http://127.0.0.1:\(port)'
            [hooks]
            port = \(hooksPort)
            [[agents]]
            id = 'fixture-agent'
            name = 'spawn-test'
            command = 'missing-cli'
            provider = '\(provider)'
            work_dir = '\(home.path)'
            """)
            let engine = DaemonEngine(configuration: config, paths: TaskSquadPaths(home: home), tokens: FixtureTokens(),
                                      environment: ["PATH": home.path], tmux: TmuxConnection(executable: tmuxPath))
            let started = ContinuousClock.now
            try await engine.start()
            try await wait { await worker.close != nil }
            XCTAssertLessThan(ContinuousClock.now - started, .seconds(12), "\(name): failure must not wait for output")
            let close = await worker.close
            XCTAssertEqual(close?["status"]?.string, "crashed", name)
            XCTAssertEqual(close?["session_id"]?.string, "01FIXTURESESSION", name)
            try await wait { await engine.snapshots().first?.mode == .idle }
            let journal = try String(contentsOf: home.appendingPathComponent(".tasksquad/tasks/fixture-task.jsonl"), encoding: .utf8)
            XCTAssertTrue(journal.contains(#""type":"task_end""#), "\(name): \(journal)")
            await engine.stop()
            await server.stop()
            try? FileManager.default.removeItem(at: home)
        }
    }

}

private actor AttachErrors {
    var messages: [String] = []
    func add(_ message: String) { messages.append(message) }
}
