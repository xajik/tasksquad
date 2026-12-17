import Crypto
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// What a session token stands for (Go: sessionauth.Binding).
public struct AgentSessionBinding: Equatable, Sendable {
    public let agentID: String
    public let taskID: String
    public let sessionID: String
    /// Unix milliseconds.
    public let createdAt: Int64
}

/// The per-session credential an agent uses to call TaskSquad from inside its own
/// session (`tsq note|skill|memory` → hooks `/agent/*`). Port of Go's sessionauth:
/// same token shape, same ~/.tasksquad/agent-sessions.json (hashes only, written
/// byte-identically through GoJSONValue), so either daemon keeps serving sessions
/// that survive a restart in tmux.
public final class AgentSessionAuth: @unchecked Sendable {
    public static let prefix = "tsq_ses_"
    public static let environmentVariable = "TSQ_AGENT_TOKEN"
    public static let portEnvironmentVariable = "TSQ_HOOK_PORT"
    /// Housekeeping bound for bindings whose revoke was missed.
    public static let maxAgeMilliseconds: Int64 = 7 * 24 * 3600 * 1000

    private let lock = NSLock()
    private let file: URL
    private let now: @Sendable () -> Date
    private var sessions: [String: AgentSessionBinding] = [:]

    public static func file(paths: TaskSquadPaths) -> URL { paths.root.appendingPathComponent("agent-sessions.json") }

    public init(file: URL, now: @escaping @Sendable () -> Date = Date.init) {
        self.file = file; self.now = now
        sessions = Self.load(file)
        lock.withLock { if expireLocked() { try? saveLocked() } }
    }

    public convenience init(paths: TaskSquadPaths) { self.init(file: Self.file(paths: paths)) }

    private var nowMilliseconds: Int64 { Int64((now().timeIntervalSince1970 * 1000).rounded(.down)) }

    static func hash(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Issues a token for one provider process, replacing any earlier one for the same agent and task.
    public func mint(agentID: String, taskID: String, sessionID: String) throws -> String {
        var generator = SystemRandomNumberGenerator()
        let token = Self.prefix + (0..<32).map { _ in String(format: "%02x", UInt8.random(in: 0...255, using: &generator)) }.joined()
        try lock.withLock {
            dropLocked { $0.agentID == agentID && $0.taskID == taskID }
            sessions[Self.hash(token)] = AgentSessionBinding(agentID: agentID, taskID: taskID, sessionID: sessionID, createdAt: nowMilliseconds)
            try saveLocked()
        }
        return token
    }

    public func resolve(_ token: String) -> AgentSessionBinding? {
        guard token.hasPrefix(Self.prefix), token.utf8.count == Self.prefix.utf8.count + 64 else { return nil }
        return lock.withLock {
            guard let binding = sessions[Self.hash(token)], nowMilliseconds - binding.createdAt <= Self.maxAgeMilliseconds else { return nil }
            return binding
        }
    }

    /// Ends every token of an agent's task; called when its provider process ends.
    public func revokeTask(agentID: String, taskID: String) {
        guard !taskID.isEmpty else { return }
        lock.withLock {
            if dropLocked({ $0.agentID == agentID && $0.taskID == taskID }) { try? saveLocked() }
        }
    }

    @discardableResult
    private func dropLocked(_ match: (AgentSessionBinding) -> Bool) -> Bool {
        let before = sessions.count
        sessions = sessions.filter { !match($0.value) }
        return sessions.count != before
    }

    private func expireLocked() -> Bool {
        let now = nowMilliseconds
        return dropLocked { now - $0.createdAt > Self.maxAgeMilliseconds }
    }

    private static func load(_ file: URL) -> [String: AgentSessionBinding] {
        var info = stat()
        guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o077 == 0,
              let data = try? Data(contentsOf: file), let root = try? GoJSONValue.parse(data, strict: true),
              root["version"]?.number == 1, let entries = root["sessions"]?.object else { return [:] }
        var result: [String: AgentSessionBinding] = [:]
        for (key, value) in entries {
            guard let agentID = value["agent_id"]?.string, let taskID = value["task_id"]?.string,
                  let sessionID = value["session_id"]?.string, case .number(let created)? = value["created_at"],
                  let createdAt = Int64(created) else { continue }
            result[key] = AgentSessionBinding(agentID: agentID, taskID: taskID, sessionID: sessionID, createdAt: createdAt)
        }
        return result
    }

    /// Same bytes as Go's json.Marshal of sessionauth's fileFormat.
    static func encode(_ sessions: [String: AgentSessionBinding]) -> Data {
        GoJSONValue.object([
            "sessions": .object(sessions.mapValues { binding in
                .object(["agent_id": .string(binding.agentID), "created_at": .number(String(binding.createdAt)),
                         "session_id": .string(binding.sessionID), "task_id": .string(binding.taskID)])
            }),
            "version": .number("1"),
        ]).data
    }

    private func saveLocked() throws {
        let directory = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let temporary = directory.appendingPathComponent(".agent-sessions-\(UUID().uuidString).json")
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: Self.encode(sessions))
            try handle.close()
            guard rename(temporary.path, file.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        } catch {
            unlink(temporary.path)
            throw error
        }
    }
}

/// The `/agent/*` routes of the hook server (Go: hooks/agent_api.go): which worker
/// call each agent request becomes. Identity is added by the engine from the
/// session token; only the listed body fields are ever forwarded.
public enum AgentAPIRoute {
    public struct Upstream: Equatable, Sendable {
        public let method: String
        public let path: String
        public let body: Data?
    }
    public enum Outcome: Equatable, Sendable { case forward(Upstream), invalid(String), notFound }

    /// Native local callers only; unlike provider hooks, GET is allowed (reads).
    public static func rejection(_ request: LocalHTTPRequest) -> Int? {
        guard request.headers["origin"] == nil, request.headers["sec-fetch-site"] == nil,
              let host = request.headers["host"], let url = URLComponents(string: "http://" + host),
              url.user == nil, url.password == nil, url.path.isEmpty, url.query == nil, url.fragment == nil,
              ["localhost", "127.0.0.1", "::1", "[::1]"].contains(url.host?.lowercased() ?? "") else { return 403 }
        return nil
    }

    public static func bearer(_ request: LocalHTTPRequest) -> String {
        let authorization = request.headers["authorization"] ?? ""
        return authorization.hasPrefix("Bearer ") ? String(authorization.dropFirst(7)) : ""
    }

    public static func resolve(_ request: LocalHTTPRequest) -> Outcome {
        // Split before decoding, as Go's ServeMux matches {id}: an encoded "/" stays inside one segment.
        let encodedPath = request.components?.percentEncodedPath ?? request.path
        let segments = encodedPath.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
            .map { String($0).removingPercentEncoding ?? String($0) }
        let query = Dictionary((request.components?.queryItems ?? []).map { ($0.name, $0.value ?? "") }) { first, _ in first }
        func encode(_ keys: [String]) -> String {
            let pairs = keys.sorted().compactMap { key in query[key].flatMap { $0.isEmpty ? nil : GoJSON.queryEscape(key) + "=" + GoJSON.queryEscape($0) } }
            return pairs.isEmpty ? "" : "?" + pairs.joined(separator: "&")
        }
        func post(_ path: String, _ fields: [String]) -> Outcome {
            guard case .object(let object)? = try? GoJSONValue.parse(request.body, strict: true) else { return .invalid("body must be a JSON object") }
            return .forward(.init(method: "POST", path: path, body: GoJSONValue.object(object.filter { fields.contains($0.key) }).data))
        }
        func get(_ path: String) -> Outcome { .forward(.init(method: "GET", path: path, body: nil)) }
        switch (request.method, segments) {
        case ("POST", ["agent", "notes"]): return post("/daemon/notes", ["title", "content", "tags"])
        case ("GET", ["agent", "notes"]): return get("/daemon/notes" + encode(["q", "limit"]))
        case ("GET", let s) where s.count == 3 && s[0] == "agent" && s[1] == "notes":
            return validID(s[2]) ? get("/daemon/notes/" + s[2]) : .invalid("invalid id")
        case ("POST", ["agent", "skills"]): return post("/daemon/skills", ["name", "description", "content", "archive"])
        case ("GET", ["agent", "skills"]): return get("/daemon/skills")
        case ("GET", let s) where s.count == 3 && s[0] == "agent" && s[1] == "skills":
            return validID(s[2]) ? get("/daemon/skills?name=" + GoJSON.queryEscape(s[2])) : .invalid("invalid id")
        case ("POST", ["agent", "memory"]): return post("/daemon/memory", ["category", "title", "content", "tags"])
        case ("GET", ["agent", "memory", "search"]): return get("/daemon/memory/search" + encode(["q"]))
        default: return .notFound
        }
    }

    static func validID(_ id: String) -> Bool {
        id.range(of: "^[A-Za-z0-9][A-Za-z0-9_-]{0,127}$", options: .regularExpression) != nil
    }
}
