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
}
