import XCTest
@testable import TaskSquadCore

/// Ported from packages/daemon/agent/live_input_test.go (TestDescribeHook*).
final class LiveStatusTests: PlatformTestCase {
    private func describe(_ json: String) -> String? { LiveStatus.describe(Data(json.utf8)) }

    func testDescribeHook() {
        let cases: [(String, String, String?)] = [
            ("edit names the file only", #"{"hook_event_name":"PreToolUse","tool_name":"Edit","tool_input":{"file_path":"/Users/me/repo/src/api.ts"}}"#, "Editing api.ts"),
            ("read", #"{"hook_event_name":"PreToolUse","tool_name":"Read","tool_input":{"file_path":"/a/b/README.md"}}"#, "Reading README.md"),
            ("bash prefers its description", #"{"hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"npm test","description":"Run the unit tests"}}"#, "Run the unit tests"),
            ("bash without description shows the program, not its arguments",
             #"{"hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"API_KEY=sk-secret /usr/bin/curl -H 'Authorization: x' https://x"}}"#, "Running curl"),
            ("subagent", #"{"hook_event_name":"PreToolUse","tool_name":"Task","tool_input":{"subagent_type":"Explore"}}"#, "Running subagent Explore"),
            ("mcp tool", #"{"hook_event_name":"PreToolUse","tool_name":"mcp__github__create_issue"}"#, "Using create_issue (github)"),
            ("unknown tool", #"{"hook_event_name":"PreToolUse","tool_name":"Frobnicate"}"#, "Using Frobnicate"),
            ("tool finished", #"{"hook_event_name":"PostToolUse","tool_name":"Edit"}"#, "Thinking…"),
            ("prompt starts", #"{"hook_event_name":"UserPromptSubmit"}"#, "Thinking…"),
            ("permission prompt", #"{"hook_event_name":"Notification","notification_type":"permission_prompt"}"#, "Waiting for permission"),
            ("idle notification leaves the line alone", #"{"hook_event_name":"Notification","notification_type":"idle_prompt"}"#, nil),
            ("turn end clears the line", #"{"hook_event_name":"Stop"}"#, ""),
            ("unrelated event", #"{"hook_event_name":"SessionStart"}"#, nil),
            ("claw names the event in the URL, so the tool may be empty", #"{"hook_event_name":"PreToolUse","tool_name":""}"#, "Working…"),
            ("not JSON", "nope", nil),
        ]
        for (name, json, want) in cases {
            XCTAssertEqual(describe(json), want, name)
        }
    }

    func testDescribeHookTruncatesLongLines() throws {
        let long = String(repeating: "word ", count: 100)
        let got = try XCTUnwrap(describe(#"{"hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"description":"\#(long)"}}"#))
        XCTAssertEqual(got.unicodeScalars.count, LiveStatus.maxCharacters)
        XCTAssertTrue(got.hasSuffix("…"))
    }

    func testFrameMatchesTheRelayContract() {
        XCTAssertEqual(LiveStatus.frame("Reading a/b"), #"{"t":"status","text":"Reading a/b"}"#)
        XCTAssertEqual(LiveStatus.frame(""), #"{"t":"status","text":""}"#)
    }

    /// Claude Code runs a hidden subagent (its prompt suggestion) after Stop; its
    /// SubagentStop must not bring "Thinking…" back (Go: TestStatusLineStaysClearedAfterTheTurn).
    func testLineStaysClearedAfterTheTurn() {
        var turn = LiveStatus.Turn()
        let steps: [(String, String?)] = [
            (#"{"hook_event_name":"SubagentStop","agent_id":"s0"}"#, "Thinking…"),
            (#"{"hook_event_name":"Stop"}"#, ""),
            (#"{"hook_event_name":"SubagentStop","agent_id":"s1"}"#, nil),
            (#"{"hook_event_name":"PreToolUse","tool_name":"Read","agent_id":"s1"}"#, nil),
            (#"{"hook_event_name":"PreToolUse","tool_name":"Read"}"#, "Reading a file"),
            (#"{"hook_event_name":"PostToolUse","tool_name":"Read"}"#, "Thinking…"),
            (#"{"hook_event_name":"StopFailure"}"#, ""),
            (#"{"hook_event_name":"PostModelSwitch"}"#, nil),
            (#"{"hook_event_name":"UserPromptSubmit"}"#, "Thinking…"),
        ]
        for (json, want) in steps { XCTAssertEqual(turn.line(Data(json.utf8)), want, json) }
    }
}
