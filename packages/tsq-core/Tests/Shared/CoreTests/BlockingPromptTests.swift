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
        XCTAssertEqual(BlockingPrompt.find(in: codexHookReview)?.marker, "Hooks need review")
        XCTAssertEqual(BlockingPrompt.find(in: "  Folder access\n  /root/worktrees/x\n  Trust this folder? Codex can read")?.marker, "Trust this folder?")
        XCTAssertEqual(BlockingPrompt.find(in: " Trust this folder?\n /tmp/w1\n ❯ No, exit")?.marker, "Trust this folder?")
        XCTAssertEqual(BlockingPrompt.find(in: "> Do you trust the files in this folder?")?.marker, "Do you trust")
        XCTAssertEqual(BlockingPrompt.find(in: "  WARNING: Claude Code running in Bypass Permissions mode")?.marker, "running in Bypass Permissions mode")
        XCTAssertEqual(BlockingPrompt.find(in: "  Allow external CLAUDE.md file imports?\n  ❯ No, disable external imports")?.marker,
                       "Allow external CLAUDE.md file imports?")
        XCTAssertNil(BlockingPrompt.find(in: "• Ran git status\n  On branch main"))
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
                                                "running in Bypass Permissions mode"])
    }
}
