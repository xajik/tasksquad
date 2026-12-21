import Foundation

/// Screens on which a CLI waits for a person before it does anything else; ports
/// packages/daemon/agent/prompt_watch.go. Nobody answers them in an unattended run,
/// so the task would look busy forever: the engine reports them as a terminal prompt,
/// which the portal shows as "Agent is waiting on a terminal prompt".
public enum BlockingPrompt {
    public static let markers = [
        "Hooks need review", // Codex: a new or changed hook must be trusted first
        "Do you trust",      // Codex, Claude Code and agy: an untrusted folder
    ]

    /// The blocking prompt shown on `screen`, or nil.
    public static func find(in screen: String) -> String? {
        markers.first { screen.contains($0) }
    }
}
