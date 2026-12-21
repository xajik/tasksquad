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
        XCTAssertEqual(BlockingPrompt.find(in: codexHookReview), "Hooks need review")
        XCTAssertEqual(BlockingPrompt.find(in: "> Do you trust the files in this folder?"), "Do you trust")
        XCTAssertNil(BlockingPrompt.find(in: "• Ran git status\n  On branch main"))
    }

    func testMatchesTheGoDaemon() {
        // packages/daemon/agent/prompt_watch.go blockingPrompts, in order.
        XCTAssertEqual(BlockingPrompt.markers, ["Hooks need review", "Do you trust"])
    }
}
