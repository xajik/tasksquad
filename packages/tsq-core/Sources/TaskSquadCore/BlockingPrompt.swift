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
    /// Only the user can get past it: the task fails at once.
    public var signIn = false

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
        BlockingPrompt(marker: "Select login method", signIn: true),
        BlockingPrompt(marker: "Sign in with ChatGPT", signIn: true),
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

/// The startup gate (Go: agent/prompt_watch.go). A spawn has started once the CLI shows it
/// took its prompt: a hook for this task or, for Codex (which gets no hooks), its session
/// file for the work dir. Until then a sign-in screen fails the task at once, and so does
/// running out of time, instead of a task that never moves.
public enum StartupGate {
    /// Providers that always report a start. Others are not gated.
    public static func gated(_ provider: ProviderKind) -> Bool {
        [.claudeCode, .codex, .agy, .opencode, .claw].contains(provider)
    }

    /// Why a CLI that hasn't started yet never will, or nil.
    public static func failure(cli: String, prompt: BlockingPrompt?, flagged: Bool, screen: String, waited: Duration,
                               startupDeadline: Duration, answerDeadline: Duration) -> String? {
        if let prompt, prompt.signIn {
            return "\(cli) is signed out (\"\(prompt.marker)\" is on screen). Sign in to it on this machine, then send the task again."
        }
        if flagged, let prompt, waited > answerDeadline {
            return "\(cli) stopped at \"\(prompt.marker)\" and nobody answered it within \(minutes(answerDeadline)). Answer it once in a terminal on this machine, then send the task again."
        }
        if !flagged, waited > startupDeadline {
            return "\(cli) did not take the prompt within \(minutes(startupDeadline)).\(lastLines(screen, 6))"
        }
        return nil
    }

    /// Go's time.Duration String for whole minutes and seconds ("2m0s", "10m0s", "80ms").
    static func minutes(_ d: Duration) -> String {
        let ms = Int(d.components.seconds) * 1000 + Int(d.components.attoseconds / 1_000_000_000_000_000)
        if ms < 1000 { return "\(ms)ms" }
        let s = ms / 1000
        return s >= 60 ? "\(s / 60)m\(s % 60)s" : "\(s)s"
    }

    /// Quotes the end of the screen, so the failure shows what the CLI showed.
    static func lastLines(_ screen: String, _ n: Int) -> String {
        let lines = screen.split(separator: "\n", omittingEmptySubsequences: false)
            .map { String($0).replacingOccurrences(of: "[ \t]+$", with: "", options: .regularExpression) }
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        guard !lines.isEmpty else { return "" }
        var text = lines.suffix(n).joined(separator: "\n")
        if text.utf8.count > 600 { text = String(decoding: text.utf8.suffix(600), as: UTF8.self) }
        return " Its screen ended with:\n" + text
    }

    /// A Codex session file for workDir written since spawned. Codex writes it when it takes
    /// its first prompt. Only the spawn day's and today's folders are read (sessions/YYYY/MM/DD).
    public static func codexSession(workDir: String, since spawned: Date, now: Date = Date(),
                                    environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        let home = environment["CODEX_HOME"].flatMap { $0.isEmpty ? nil : $0 }
            ?? TaskSquadPaths.userHome().appendingPathComponent(".codex").path
        let want = cleanDir(workDir)
        let since = spawned.addingTimeInterval(-2)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy/MM/dd"
        var seen = Set<String>()
        let fm = FileManager.default
        for day in [spawned, now] {
            let dir = URL(fileURLWithPath: home).appendingPathComponent("sessions").appendingPathComponent(formatter.string(from: day))
            guard seen.insert(dir.path).inserted else { continue }
            for name in ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).sorted()
            where name.hasPrefix("rollout-") && name.hasSuffix(".jsonl") {
                let path = dir.appendingPathComponent(name).path
                guard let modified = (try? fm.attributesOfItem(atPath: path))?[.modificationDate] as? Date, modified >= since else { continue }
                if sessionCwd(path) == want { return path }
            }
        }
        return nil
    }

    /// The cwd a Codex session file's first line (session_meta) records.
    static func sessionCwd(_ path: String) -> String {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .alwaysMapped) else { return "" }
        let line = data.prefix(16 << 20).split(separator: UInt8(ascii: "\n"), maxSplits: 1, omittingEmptySubsequences: false).first ?? Data()
        let object = HookAdapter.object(Data(line))
        guard object["type"]?.string == "session_meta", let cwd = object["payload"]?.object?["cwd"]?.string else { return "" }
        return cleanDir(cwd)
    }

    static func cleanDir(_ dir: String) -> String {
        guard !dir.isEmpty else { return "" }
        return URL(fileURLWithPath: dir).resolvingSymlinksInPath().standardizedFileURL.path
    }
}
