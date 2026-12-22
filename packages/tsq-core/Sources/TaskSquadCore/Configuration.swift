import Foundation

public struct DaemonConfiguration: Codable, Equatable, Sendable {
    /// Built-in defaults with no agents (Go: embedded defaults before the user file).
    public static var defaults: DaemonConfiguration { DaemonConfiguration() }
    public struct Server: Codable, Equatable, Sendable {
        public var url = "https://api.tasksquad.ai"
        public var pollInterval = 60
        public var cleanupTimeoutSeconds: Int?
        public var cleanupTimeout: Duration {
            guard let seconds = cleanupTimeoutSeconds, seconds > 0, seconds <= Int64.max / 1_000_000_000 else { return .seconds(3600) }
            return .seconds(seconds)
        }
        enum CodingKeys: String, CodingKey { case url = "URL", pollInterval = "PollInterval", cleanupTimeoutSeconds = "CleanupTimeoutSeconds" }
    }
    public struct Agent: Codable, Equatable, Sendable, Identifiable {
        public var id: String
        public var name: String
        public var command: String
        public var workDir: String
        public var provider: String
        enum CodingKeys: String, CodingKey {
            case id = "ID", name = "Name", command = "Command", workDir = "WorkDir", provider = "Provider"
        }
    }
    public struct Port: Codable, Equatable, Sendable {
        public var port: Int
        enum CodingKeys: String, CodingKey { case port = "Port" }
    }
    public struct Firebase: Codable, Equatable, Sendable {
        public var apiKey = ""
        public var authDomain = ""
        enum CodingKeys: String, CodingKey { case apiKey = "APIKey", authDomain = "AuthDomain" }
    }
    public struct Analytics: Codable, Equatable, Sendable {
        public var apiKey = "f9b76851c13dec7adb26c8552028913c"
        public var enabled = false
        enum CodingKeys: String, CodingKey { case apiKey = "APIKey", enabled = "Enabled" }
    }
    /// Updates of tsq itself. The macOS app has its own switches in Settings.
    public struct Update: Codable, Equatable, Sendable {
        public var check = true
        public var auto = false
        enum CodingKeys: String, CodingKey { case check = "Check", auto = "Auto" }
    }
    public struct Supervisor: Codable, Equatable, Sendable {
        public var command: String
        enum CodingKeys: String, CodingKey { case command = "Command" }
    }
    public struct Dreamer: Codable, Equatable, Sendable {
        public var command: String
        public var windowStart: String
        public var windowEnd: String
        enum CodingKeys: String, CodingKey { case command = "Command", windowStart = "WindowStart", windowEnd = "WindowEnd" }
    }

    public var server = Server()
    public var agents: [Agent] = []
    public var hooks = Port(port: 7374)
    public var ui = Port(port: 7373)
    public var firebase = Firebase()
    public var analytics = Analytics()
    public var update = Update()
    public var supervisor: Supervisor?
    public var dreamer: Dreamer?
    enum CodingKeys: String, CodingKey {
        case server = "Server", agents = "Agents", hooks = "Hooks", ui = "UI", firebase = "Firebase"
        case analytics = "Analytics", update = "Update", supervisor = "Supervisor", dreamer = "Dreamer"
    }

    public static func load(from url: URL, paths: TaskSquadPaths = .init()) throws -> Self {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw ConfigurationError("config file not found at \(url.path)\nRun: tsq init")
        }
        return try parse(String(contentsOf: url, encoding: .utf8), paths: paths)
    }

    /// Go's config.LoadCustomer: built-in defaults when the file is missing, and no agents required.
    public static func loadCustomer(from url: URL, paths: TaskSquadPaths = .init()) throws -> Self {
        guard FileManager.default.fileExists(atPath: url.path) else { return Self() }
        return try parse(String(contentsOf: url, encoding: .utf8), paths: paths, requireAgents: false)
    }

    public static func parse(_ source: String, paths: TaskSquadPaths = .init(), requireAgents: Bool = true) throws -> Self {
        let root = try TOMLDocument(source).root
        var result = Self()
        func table(_ key: String) throws -> [String: TOMLValue] {
            guard let value = root[key] else { return [:] }
            guard case .table(let fields) = value else { throw ConfigurationError("\(key) must be a table") }
            return fields
        }
        func string(_ table: [String: TOMLValue], _ key: String, _ fallback: String = "") throws -> String {
            guard let value = table[key] else { return fallback }
            guard case .string(let s) = value else { throw ConfigurationError("\(key) must be a string") }
            return s
        }
        func integer(_ table: [String: TOMLValue], _ key: String, _ fallback: Int) throws -> Int {
            guard let value = table[key] else { return fallback }
            guard case .integer(let n) = value, let result = Int(exactly: n) else { throw ConfigurationError("\(key) must be an integer") }
            return result
        }
        let server = try table("server")
        result.server.url = try string(server, "url", result.server.url)
        if server["cleanup_timeout_seconds"] != nil {
            result.server.cleanupTimeoutSeconds = try integer(server, "cleanup_timeout_seconds", 3600)
        }
        result.server.pollInterval = try integer(server, "poll_interval", result.server.pollInterval)
        result.hooks.port = try integer(table("hooks"), "port", result.hooks.port)
        result.ui.port = try integer(table("ui"), "port", result.ui.port)
        let firebase = try table("firebase")
        result.firebase.apiKey = try string(firebase, "api_key")
        result.firebase.authDomain = try string(firebase, "auth_domain")
        let analytics = try table("analytics")
        result.analytics.apiKey = try string(analytics, "api_key", result.analytics.apiKey)
        func boolean(_ table: [String: TOMLValue], _ key: String, _ fallback: Bool) throws -> Bool {
            guard let value = table[key] else { return fallback }
            guard case .bool(let flag) = value else { throw ConfigurationError("\(key) must be a boolean") }
            return flag
        }
        result.analytics.enabled = try boolean(analytics, "enabled", result.analytics.enabled)
        let update = try table("update")
        result.update.check = try boolean(update, "check", result.update.check)
        result.update.auto = try boolean(update, "auto", result.update.auto)
        if root["supervisor"] != nil { result.supervisor = try Supervisor(command: string(table("supervisor"), "command")) }
        if root["dreamer"] != nil {
            let dreamer = try table("dreamer")
            result.dreamer = try Dreamer(command: string(dreamer, "command"),
                                        windowStart: string(dreamer, "window_start"), windowEnd: string(dreamer, "window_end"))
        }
        if let entries = root["agents"] {
            guard case .array(let array) = entries else { throw ConfigurationError("agents must be an array of tables") }
            for (index, entry) in array.enumerated() {
                guard case .table(let fields) = entry else { throw ConfigurationError("agents[\(index)] must be a table") }
                let id = try string(fields, "id")
                guard !id.isEmpty else { throw ConfigurationError("agents[\(index)].id is required") }
                result.agents.append(try Agent(id: id, name: string(fields, "name"), command: string(fields, "command"),
                                               workDir: paths.expandHome(string(fields, "work_dir")), provider: string(fields, "provider")))
            }
        }
        guard !requireAgents || !result.agents.isEmpty else { throw ConfigurationError("at least one [[agents]] entry is required") }
        // Deliberately not checking agent ID uniqueness here: Go's config.Load
        // doesn't either (see packages/daemon/config/config.go), and this parser
        // exists to match it byte-for-byte (see GoCompatibilityTests). A config
        // accepted by the Go binary must still be accepted by --check-config.
        // DaemonEngine.start() enforces uniqueness as an engine-capability gate.
        return result
    }

    public var dashboardURL: String {
        if let override = ProcessInfo.processInfo.environment["TSQ_DASHBOARD_URL"], !override.isEmpty { return override }
        if server.url == "https://api.tasksquad.ai" || server.url.hasSuffix(".api.tasksquad.ai") { return "https://tasksquad.ai" }
        return server.url.hasSuffix("/api") ? String(server.url.dropLast(4)) : server.url
    }
}

public struct ConfigurationError: LocalizedError, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}
