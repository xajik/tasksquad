import Foundation

/// A terminal prompt that stops a task before its first turn (Go: agent.blockingPrompts).
/// It matches only while every marker is on screen and a selection cursor points at one
/// of its options, so a reply that merely quotes the text is not a prompt (pressing a key
/// then would interrupt the turn). Rules without options match on their markers alone and
/// are only ever flagged. key, when set, is the one answer that is always safe to give
/// unattended; any other prompt is left to a person and shown to the user.
public struct BlockingPrompt: Equatable, Sendable {
    public let marker: String
    public var more: [String] = []
    public var options: [String] = []
    public var key: String? = nil
    public var answer = ""

    public static let rules = [
        // Codex: a new or changed hook must be trusted first. Esc is "Continue without
        // trusting": the task starts and the hooks don't run. Trusting them unattended
        // would run hooks a task or a cloned repo wrote itself.
        BlockingPrompt(marker: "Hooks need review", options: ["Review hooks", "Trust all and continue", "Continue without trusting"],
                       key: "Escape", answer: "continued without trusting the new hooks; they won't run"),
        // Claude Code: a CLAUDE.md imports files from outside the project. Esc disables
        // those imports; the task starts without them.
        BlockingPrompt(marker: "Allow external CLAUDE.md file imports?", options: ["No, disable external imports", "Yes, allow external imports"],
                       key: "Escape", answer: "disabled imports from outside the project"),
        // Codex and Claude Code: an untrusted folder. Codex is trusted per run
        // (workDirArguments); Claude Code's trust is set up with the machine.
        BlockingPrompt(marker: "Trust this folder?", options: ["Trust and continue", "Back to Agent", "No, exit", "Yes, I trust this folder"]),
        BlockingPrompt(marker: "Do you trust", options: ["Yes", "No", "Trust", "Back"]), // older Codex, Claude Code and agy
        // Claude Code in bypass mode, until skipDangerousModePermissionPrompt is set.
        BlockingPrompt(marker: "running in Bypass Permissions mode", options: ["No, exit", "Yes, I accept"]),
        // Codex: an update notice. Its extra arguments turn the startup check off.
        BlockingPrompt(marker: "Update available", more: ["Skip until next version"], options: ["Update now", "Skip"]),
        // Signed out: only the user can sign in again.
        BlockingPrompt(marker: "Select login method"),
        BlockingPrompt(marker: "Sign in with ChatGPT"),
    ]

    public static var markers: [String] { rules.map(\.marker) }

    public static func find(in screen: String) -> BlockingPrompt? {
        var lines = screen.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        while lines.last == "" { lines.removeLast() }
        lines = Array(lines.suffix(40))
        let text = lines.joined(separator: "\n")
        let cursors = lines.map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.hasPrefix("❯") || $0.hasPrefix("›") }
        return rules.first { rule in
            ([rule.marker] + rule.more).allSatisfy(text.contains)
                && (rule.options.isEmpty || cursors.contains { line in rule.options.contains(where: line.contains) })
        }
    }
}
