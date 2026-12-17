import Foundation
import TaskSquadCore

/// The `tsq` side of the daemon's `/agent/*` API (Go: cmd/agentclient, cmd/note):
/// calls an agent makes from inside its own session, authenticated by the
/// session's TSQ_AGENT_TOKEN. No command takes an agent or project argument.
enum AgentClient {
    static let noSession = "not inside a TaskSquad task session (\(AgentSessionAuth.environmentVariable) is not set)"

    struct Failure: LocalizedError { let message: String; var errorDescription: String? { message } }

    static func inSession(_ c: CLIContext) -> Bool { !(c.environment[AgentSessionAuth.environmentVariable] ?? "").isEmpty }

    static func port(_ c: CLIContext) -> Int {
        if let port = Int(c.environment[AgentSessionAuth.portEnvironmentVariable] ?? ""), port > 0 { return port }
        if let configuration = try? DaemonConfiguration.load(from: c.paths.config), configuration.hooks.port > 0 { return configuration.hooks.port }
        return 7374
    }

    static func call(_ method: String, _ path: String, body: GoJSONValue? = nil, _ c: CLIContext) async throws -> JSONValue {
        let token = c.environment[AgentSessionAuth.environmentVariable] ?? ""
        guard !token.isEmpty else { throw Failure(message: noSession) }
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port(c))\(path)")!, timeoutInterval: 70)
        request.httpMethod = method
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body.data
        }
        let result: HTTPResult
        do { result = try await c.transport.send(request) }
        catch { throw Failure(message: "TaskSquad daemon unreachable: \(error.localizedDescription)") }
        let decoded = (try? JSONDecoder().decode(JSONValue.self, from: result.data)) ?? .object([:])
        guard (200..<300).contains(result.status) else {
            let message = decoded["error"]?.string ?? String(decoding: result.data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw Failure(message: "HTTP \(result.status): \(message)")
        }
        return decoded
    }

    static func readContent(_ path: String, _ c: CLIContext) throws -> String {
        if path.isEmpty || path == "-" { return String(decoding: c.stdin(), as: UTF8.self) }
        guard let data = FileManager.default.contents(atPath: path) else { throw Failure(message: "open \(path): no such file or directory") }
        return String(decoding: data, as: UTF8.self)
    }

    static func printJSON(_ value: JSONValue, _ c: CLIContext) { c.print(GoJSONValue(value).marshal(indent: "  ")) }

    static func string(_ value: JSONValue?) -> String {
        switch value {
        case .string(let s)?: return s
        case .number(let n)?: return String(Int64(n))
        default: return ""
        }
    }

    /// `<cmd> <id> [flags]` or `<cmd> [flags] <id>`, as Go's notecmd.get accepts.
    static func positional(_ args: [String], _ flags: GoFlagSet) throws -> String {
        if let first = args.first, !first.hasPrefix("-") {
            try flags.parse(Array(args.dropFirst()))
            return first
        }
        try flags.parse(args)
        return flags.arguments.first ?? ""
    }
}

enum AgentCommands {
    static let noteUsage = """
    usage: tsq note create --title <title> [--tags a,b] [--file <path>|-] [--json]
           tsq note list [--query <text>] [--limit N] [--json]
           tsq note get <note-id> [--json]

    Run from inside a TaskSquad task session: the note is created in your project
    and attributed to you (the agent). Content is read from --file, or stdin.
    """

    static func note(_ args: [String], _ c: CLIContext) async -> Int32 {
        guard let sub = args.first else { c.printError(noteUsage); return 1 }
        let rest = Array(args.dropFirst())
        do {
            switch sub {
            case "create": return try await noteCreate(rest, c)
            case "list", "ls": return try await noteList(rest, c)
            case "get", "show": return try await noteGet(rest, c)
            case "-h", "--help", "help": c.print(noteUsage); return 0
            default: c.printError("unknown note subcommand \(GoFlagSet.goQuote(sub))"); c.printError(noteUsage); return 1
            }
        } catch is GoFlagSet.ParseError { return 1 }
        catch { c.printError("error: \(error.localizedDescription)"); return 1 }
    }

    private static func noteCreate(_ args: [String], _ c: CLIContext) async throws -> Int32 {
        let flags = GoFlagSet("note create", output: c.stderr)
        flags.string("title", "", "note title (required)")
        flags.string("tags", "", "comma-separated tags")
        flags.string("file", "", "markdown content file (stdin if omitted or -)")
        flags.bool("json", false, "print the raw JSON response")
        try flags.parse(args)
        let title = flags[string: "title"]
        guard !title.trimmingCharacters(in: .whitespaces).isEmpty else { c.printError(noteUsage); return 1 }
        guard AgentClient.inSession(c) else { throw AgentClient.Failure(message: AgentClient.noSession) }
        let content = try AgentClient.readContent(flags[string: "file"], c)
        let tags = flags[string: "tags"].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let response = try await AgentClient.call("POST", "/agent/notes", body: .object([
            "title": .string(title), "content": .string(content), "tags": .array(tags.map(GoJSONValue.string))]), c)
        if flags[bool: "json"] { AgentClient.printJSON(response, c) }
        else { c.print("Created note \(AgentClient.string(response["id"])): \(AgentClient.string(response["title"]))") }
        return 0
    }

    private static func noteList(_ args: [String], _ c: CLIContext) async throws -> Int32 {
        let flags = GoFlagSet("note list", output: c.stderr)
        flags.string("query", "", "only notes whose title or content contains this text")
        flags.int("limit", 20, "maximum notes to return (1-100)")
        flags.bool("json", false, "print the raw JSON response")
        try flags.parse(args)
        var query = "limit=\(flags[int: "limit"])"
        if !flags[string: "query"].isEmpty { query += "&q=" + GoJSON.queryEscape(flags[string: "query"]) }
        let response = try await AgentClient.call("GET", "/agent/notes?" + query, c)
        if flags[bool: "json"] { AgentClient.printJSON(response, c); return 0 }
        let notes = response["notes"]?.array ?? []
        if notes.isEmpty { c.print("No notes found.") }
        for note in notes {
            let name = AgentClient.string(note["agent_name"])
            c.print("\(AgentClient.string(note["id"]))  \(AgentClient.string(note["title"]))\(name.isEmpty ? "" : " (by \(name))")")
        }
        return 0
    }

    private static func noteGet(_ args: [String], _ c: CLIContext) async throws -> Int32 {
        let flags = GoFlagSet("note get", output: c.stderr)
        flags.bool("json", false, "print the raw JSON response")
        let id = try AgentClient.positional(args, flags)
        guard !id.isEmpty else { c.printError(noteUsage); return 1 }
        let escaped = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? id
        let response = try await AgentClient.call("GET", "/agent/notes/" + escaped, c)
        if flags[bool: "json"] { AgentClient.printJSON(response, c) }
        else { c.print("# \(AgentClient.string(response["title"]))\n\n\(AgentClient.string(response["content"]))") }
        return 0
    }

    static func skillPush(name: String, description: String, content: String, _ c: CLIContext) async -> Int32 {
        do {
            let response = try await AgentClient.call("POST", "/agent/skills", body: .object([
                "name": .string(name), "description": .string(description), "content": .string(content)]), c)
            c.print("HTTP 200: \(GoJSON.encode(response))")
            return 0
        } catch { c.printError("error: \(error.localizedDescription)"); return 1 }
    }

    static func skillList(_ args: [String], _ c: CLIContext) async -> Int32 {
        let flags = GoFlagSet("skill list", output: c.stderr)
        flags.bool("json", false, "print the raw JSON response")
        do {
            try flags.parse(args)
            let response = try await AgentClient.call("GET", "/agent/skills", c)
            if flags[bool: "json"] { AgentClient.printJSON(response, c); return 0 }
            for skill in response["skills"]?.array ?? [] {
                var line = AgentClient.string(skill["name"])
                let description = AgentClient.string(skill["description"]), agent = AgentClient.string(skill["agent_name"])
                if !description.isEmpty { line += " — " + description }
                if !agent.isEmpty { line += " (by \(agent))" }
                c.print(line)
            }
            return 0
        } catch is GoFlagSet.ParseError { return 1 }
        catch { c.printError("error: \(error.localizedDescription)"); return 1 }
    }

    static func skillGet(_ args: [String], _ c: CLIContext) async -> Int32 {
        let flags = GoFlagSet("skill get", output: c.stderr)
        flags.bool("json", false, "print the raw JSON response")
        do {
            let name = try AgentClient.positional(args, flags)
            guard !name.isEmpty else { c.printError("usage: tsq skill get <name> [--json]"); return 1 }
            let escaped = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? name
            let response = try await AgentClient.call("GET", "/agent/skills/" + escaped, c)
            if flags[bool: "json"] { AgentClient.printJSON(response, c) } else { c.print(AgentClient.string(response["content"])) }
            return 0
        } catch is GoFlagSet.ParseError { return 1 }
        catch { c.printError("error: \(error.localizedDescription)"); return 1 }
    }
}
