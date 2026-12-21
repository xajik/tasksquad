import Foundation

/// The short status line the inbox shows while an agent works, built from the
/// CLI's lifecycle hooks (Go: describeHook in agent/live_input.go). The engine
/// sends it to the session's terminal relay as `{"t":"status","text":…}`.
enum LiveStatus {
    static let maxCharacters = 120
    /// Status frames are sent at most this often; the latest line wins (Go: statusMinInterval).
    static let minInterval: Duration = .milliseconds(400)

    /// The line for one /hooks/event body; nil when the event doesn't change it.
    /// An empty line clears the status (the turn ended).
    static func describe(_ body: Data) -> String? {
        guard let hook = try? JSONDecoder().decode(JSONValue.self, from: body),
              let event = hook["hook_event_name"]?.string, !event.isEmpty else { return nil }
        let text: String
        switch event {
        case "UserPromptSubmit", "PostToolUse", "PostToolUseFailure", "SubagentStop", "PostModelSwitch":
            text = "Thinking…"
        case "PreToolUse":
            text = describeTool(hook)
        case "SubagentStart":
            text = "Running subagent " + orDefault(hook["agent_type"]?.string ?? "", "task")
        case "PreCompact":
            text = "Compacting context…"
        case "Notification":
            guard hook["notification_type"]?.string == "permission_prompt" else { return nil }
            text = "Waiting for permission"
        case "Stop", "StopFailure", "SessionEnd":
            text = ""
        default:
            return nil
        }
        return truncate(text)
    }

    /// Decides which hooks may change the line. Once the main turn ended, only a new
    /// one brings it back: Claude Code still runs hidden subagents (its prompt
    /// suggestion) after Stop, and their SubagentStop would otherwise leave
    /// "Thinking…" up with nothing to clear it (Go: Agent.statusLine).
    struct Turn: Sendable {
        private(set) var ended = false

        mutating func line(_ body: Data) -> String? {
            guard let hook = try? JSONDecoder().decode(JSONValue.self, from: body) else { return nil }
            switch hook["hook_event_name"]?.string {
            case "Stop", "StopFailure", "SessionEnd": ended = true
            case "UserPromptSubmit": ended = false
            case "PreToolUse" where (hook["agent_id"]?.string ?? "").isEmpty: ended = false
            default: if ended { return nil }
            }
            return LiveStatus.describe(body)
        }
    }

    static func frame(_ text: String) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let encoded = (try? encoder.encode(JSONValue.object(["t": .string("status"), "text": .string(text)]))) ?? Data()
        return String(decoding: encoded, as: UTF8.self)
    }

    private static func describeTool(_ hook: JSONValue) -> String {
        let tool = hook["tool_name"]?.string ?? ""
        func input(_ key: String) -> String { hook["tool_input"]?[key]?.string ?? "" }
        let file = baseName(firstNonEmpty(input("file_path"), input("notebook_path")))
        switch tool {
        case "Read":
            return "Reading " + orDefault(file, "a file")
        case "Edit", "MultiEdit", "Write", "NotebookEdit":
            return "Editing " + orDefault(file, "a file")
        case "Bash", "BashOutput":
            if !input("description").isEmpty { return input("description") }
            let program = commandProgram(input("command"))
            return program.isEmpty ? "Running a command" : "Running " + program
        case "Grep", "Glob":
            return input("pattern").isEmpty ? "Searching the code" : "Searching for " + input("pattern")
        case "WebSearch":
            return "Searching the web"
        case "WebFetch":
            return "Reading a web page"
        case "Task", "Agent":
            return "Running subagent " + orDefault(firstNonEmpty(input("subagent_type"), input("description")), "task")
        case "TodoWrite":
            return "Updating the plan"
        case "Skill":
            return "Using skill " + input("skill")
        case "AskUserQuestion":
            return "Waiting for your answer"
        case "ExitPlanMode":
            return "Finishing the plan"
        default:
            break
        }
        if tool.hasPrefix("mcp__") {
            let rest = tool.dropFirst("mcp__".count)
            if let range = rest.range(of: "__") {
                return "Using " + rest[range.upperBound...] + " (" + rest[..<range.lowerBound] + ")"
            }
        }
        return tool.isEmpty ? "Working…" : "Using " + tool
    }

    /// The program a shell command runs, skipping `VAR=value`, sudo and env (Go: commandProgram).
    static func commandProgram(_ command: String) -> String {
        for field in command.split(whereSeparator: \.isWhitespace).map(String.init) {
            if field.contains("="), !field.hasPrefix("-") { continue }
            if field == "sudo" || field == "env" { continue }
            return baseName(field)
        }
        return ""
    }

    /// Collapses whitespace and caps the line at `maxCharacters` code points (Go: truncateStatus).
    static func truncate(_ text: String) -> String {
        let collapsed = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let scalars = Array(collapsed.unicodeScalars)
        guard scalars.count > maxCharacters else { return collapsed }
        var view = String.UnicodeScalarView()
        view.append(contentsOf: scalars.prefix(maxCharacters - 1))
        return String(view) + "…"
    }

    private static func baseName(_ path: String) -> String {
        path.isEmpty ? "" : (path as NSString).lastPathComponent
    }

    private static func firstNonEmpty(_ values: String...) -> String {
        values.first { !$0.isEmpty && $0 != "." } ?? ""
    }

    private static func orDefault(_ value: String, _ fallback: String) -> String {
        value.isEmpty || value == "." ? fallback : value
    }
}
