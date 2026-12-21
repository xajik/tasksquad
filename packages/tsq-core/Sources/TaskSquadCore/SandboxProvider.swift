import Foundation

/// The agent CLIs a sandbox can run. The raw value is stored with each sandbox and starts the agent's command.
public enum SandboxProvider: String, CaseIterable, Sendable {
    case claude, codex, opencode, pi

    public var title: String {
        switch self {
        case .claude: "Claude Code"
        case .codex: "Codex"
        case .opencode: "OpenCode"
        case .pi: "Pi"
        }
    }

    /// What the daemon runs. OpenCode's permissions come from its configuration, and Pi doesn't ask for any.
    public var command: String {
        switch self {
        case .claude: "claude --dangerously-skip-permissions"
        case .codex: "codex --yolo"
        case .opencode: "opencode"
        case .pi: "pi"
        }
    }

    /// Succeeds once the CLI has a model to talk to.
    public var loginCheck: String {
        switch self {
        case .claude: "claude auth status"
        case .codex: "codex login status"
        // Works signed out, on OpenCode's free models.
        case .opencode: "opencode --version"
        // Lists models only for providers it can use. Reads to the end, because pipefail would report a closed pipe.
        case .pi: "pi --list-models 2>/dev/null | grep '^provider ' >/dev/null"
        }
    }

    public var login: [String] {
        switch self {
        case .claude: ["claude", "auth", "login"]
        case .codex: ["codex", "login", "--device-auth"]
        case .opencode: ["opencode", "auth", "login"]
        case .pi: ["pi"]
        }
    }

    /// Shown next to the sign-in button when the command alone doesn't make it clear.
    public var loginHint: String? { self == .pi ? "In Pi, type /login and choose a provider. Then type /quit." : nil }

    /// Setup continues without a sign-in.
    public var worksSignedOut: Bool { self == .opencode }
}
