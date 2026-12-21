import Foundation

/// A terminal prompt that stops a task before its first turn (Go: agent.blockingPrompts).
/// key, when set, is the one answer that is always safe to give unattended; any other
/// prompt is left to a person and shown to the user.
public struct BlockingPrompt: Equatable, Sendable {
    public let marker: String
    public let key: String?
    public let answer: String

    public static let rules = [
        // Codex: a new or changed hook must be trusted first. Esc is "Continue without
        // trusting": the task starts and the hooks don't run. Trusting them unattended
        // would run hooks a task or a cloned repo wrote itself.
        BlockingPrompt(marker: "Hooks need review", key: "Escape", answer: "continued without trusting the new hooks; they won't run"),
        // Claude Code: a CLAUDE.md imports files from outside the project. Esc disables
        // those imports; the task starts without them.
        BlockingPrompt(marker: "Allow external CLAUDE.md file imports?", key: "Escape", answer: "disabled imports from outside the project"),
        // Codex and Claude Code: an untrusted folder. Codex is trusted per run
        // (workDirArguments); Claude Code's trust is set up with the machine.
        BlockingPrompt(marker: "Trust this folder?", key: nil, answer: ""),
        BlockingPrompt(marker: "Do you trust", key: nil, answer: ""), // older Codex, Claude Code and agy
        // Claude Code in bypass mode, until skipDangerousModePermissionPrompt is set.
        BlockingPrompt(marker: "running in Bypass Permissions mode", key: nil, answer: ""),
    ]

    public static var markers: [String] { rules.map(\.marker) }

    public static func find(in screen: String) -> BlockingPrompt? {
        rules.first { screen.contains($0.marker) }
    }
}
