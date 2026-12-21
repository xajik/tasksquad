import XCTest
@testable import TaskSquadCore

final class BlockingPromptTests: XCTestCase {
    /// The Codex screen from a sandbox task that waited 10 minutes for a hook review.
    let codexHookReview = """
          Hooks need review
          1 hook is new or changed.
          Hooks can run outside the sandbox after you trust them.

        › 1. Review hooks
          2. Trust all and continue
          3. Continue without trusting (hooks won't run)

          enter confirm · esc skip
        """

    func testFindsPromptsThatBlockATask() {
        let screens: [(String, String)] = [
            (codexHookReview, "Hooks need review"),
            ("  Folder access\n  /root/worktrees/x\n  Trust this folder? Codex can read\n› 1. Trust and continue\n  2. Back to Agent Command Center", "Trust this folder?"),
            (" Trust this folder?\n /tmp/w1\n ❯ No, exit\n   Yes, I trust this folder", "Trust this folder?"),
            ("> Do you trust the files in this folder?\n❯ 1. Yes, proceed\n  2. No, exit", "Do you trust"),
            ("  WARNING: Claude Code running in Bypass Permissions mode\n  ❯ No, exit\n    Yes, I accept", "running in Bypass Permissions mode"),
            ("  Allow external CLAUDE.md file imports?\n  ❯ No, disable external imports", "Allow external CLAUDE.md file imports?"),
            ("  Update available! 0.179 -> 0.180\n› 1. Update now\n  2. Skip\n  3. Skip until next version", "Update available"),
            ("  Sign in with ChatGPT to use Codex", "Sign in with ChatGPT"),
        ]
        for (screen, marker) in screens { XCTAssertEqual(BlockingPrompt.find(in: screen)?.marker, marker, screen) }
        XCTAssertNil(BlockingPrompt.find(in: "• Ran git status\n  On branch main"))
    }

    /// A turn that prints a prompt's words (reading the watcher's source, say) is not the prompt.
    func testQuotedTextIsNotAPrompt() {
        let quoted = "• Read prompt_watch.go\n  {marker: \"Hooks need review\", options: \"Trust all and continue\"}\n› Ask Codex to do anything"
        XCTAssertNil(BlockingPrompt.find(in: quoted))
        XCTAssertNil(BlockingPrompt.find(in: codexHookReview + String(repeating: "\nworking", count: 40)), "scrolled off the last 40 lines")
    }

    /// Only prompts whose Esc turns something down are answered unattended. Trust is never given.
    func testOnlyRefusalsAreAnswered() {
        XCTAssertEqual(BlockingPrompt.rules.filter { $0.key != nil }.map(\.marker), ["Hooks need review", "Allow external CLAUDE.md file imports?"])
        XCTAssertEqual(Set(BlockingPrompt.rules.compactMap(\.key)), ["Escape"])
        XCTAssertEqual(BlockingPrompt.find(in: codexHookReview)?.key, "Escape")
    }

    func testMatchesTheGoDaemon() {
        // packages/daemon/agent/prompt_watch.go blockingPrompts, in order.
        XCTAssertEqual(BlockingPrompt.markers, ["Hooks need review", "Allow external CLAUDE.md file imports?", "Trust this folder?", "Do you trust",
                                                "running in Bypass Permissions mode", "Update available", "Select login method",
                                                "Sign in with ChatGPT"])
    }

    func testStartupGateMessages() {
        let deadline = Duration.seconds(120), answer = Duration.seconds(600)
        let signIn = BlockingPrompt.find(in: "  Sign in with ChatGPT to use Codex")
        XCTAssertEqual(StartupGate.failure(cli: "codex", prompt: signIn, flagged: false, screen: "", waited: .zero,
                                           startupDeadline: deadline, answerDeadline: answer),
                       "codex is signed out (\"Sign in with ChatGPT\" is on screen). Sign in to it on this machine, then send the task again.")
        let trust = BlockingPrompt.find(in: " Trust this folder?\n ❯ No, exit")
        XCTAssertNil(StartupGate.failure(cli: "claude-code", prompt: trust, flagged: true, screen: "", waited: .seconds(300),
                                         startupDeadline: deadline, answerDeadline: answer), "a person gets longer to answer")
        XCTAssertEqual(StartupGate.failure(cli: "claude-code", prompt: trust, flagged: true, screen: "", waited: .seconds(601),
                                           startupDeadline: deadline, answerDeadline: answer),
                       "claude-code stopped at \"Trust this folder?\" and nobody answered it within 10m0s. Answer it once in a terminal on this machine, then send the task again.")
        XCTAssertNil(StartupGate.failure(cli: "codex", prompt: nil, flagged: false, screen: "x", waited: .seconds(119),
                                         startupDeadline: deadline, answerDeadline: answer))
        XCTAssertEqual(StartupGate.failure(cli: "codex", prompt: nil, flagged: false, screen: "1\n2\n\n3\n4\n5\n6\n7   \n", waited: .seconds(121),
                                           startupDeadline: deadline, answerDeadline: answer),
                       "codex did not take the prompt within 2m0s. Its screen ended with:\n2\n3\n4\n5\n6\n7")
        XCTAssertFalse(StartupGate.gated(.pi))
        XCTAssertTrue(StartupGate.gated(.codex))
    }

    func testCodexSessionFileForTheWorkDirOpensTheGate() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let work = root.appendingPathComponent("work"), codex = root.appendingPathComponent("codex")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let now = Date()
        let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.dateFormat = "yyyy/MM/dd"
        let dir = codex.appendingPathComponent("sessions").appendingPathComponent(formatter.string(from: now))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        func write(_ name: String, _ cwd: String) throws {
            let line = #"{"type":"session_meta","payload":{"id":"x","cwd":"\#(cwd)","base_instructions":"\#(String(repeating: "x", count: 200 << 10))"}}"# + "\n{}\n"
            try Data(line.utf8).write(to: dir.appendingPathComponent(name))
        }
        let env = ["CODEX_HOME": codex.path]
        try write("rollout-a-other.jsonl", "/elsewhere")
        XCTAssertNil(StartupGate.codexSession(workDir: work.path, since: now, environment: env), "another folder's session")
        try write("rollout-b-task.jsonl", work.path)
        XCTAssertEqual(StartupGate.codexSession(workDir: work.path, since: now, environment: env).map { URL(fileURLWithPath: $0).lastPathComponent },
                       "rollout-b-task.jsonl")
        XCTAssertNil(StartupGate.codexSession(workDir: work.path, since: now.addingTimeInterval(60), environment: env), "written before the spawn")
    }
}
