import Foundation

// Action Graph models, mirroring `packages/portal/src/lib/graph.ts`.
//
// Every model is read leniently from `JSONValue`: a missing or mistyped field takes
// its default instead of failing the whole snapshot. Older Worker versions omit
// several fields, and the web portal tolerates that; the native app must too.

extension JSONValue {
    func text(_ key: String, _ fallback: String = "") -> String { self[key]?.string ?? fallback }
    func optionalText(_ key: String) -> String? { self[key]?.string }
    func double(_ key: String, _ fallback: Double = 0) -> Double { self[key]?.number ?? fallback }
    func optionalDouble(_ key: String) -> Double? { self[key]?.number }
    func list(_ key: String) -> [JSONValue] { self[key]?.array ?? [] }
    func strings(_ key: String) -> [String] { list(key).compactMap(\.string) }
    /// JSON booleans, and the 0/1 integers SQLite returns for them.
    func flag(_ key: String) -> Bool {
        switch self[key] {
        case .bool(let value)?: value
        case .number(let value)?: value != 0
        default: false
        }
    }
    /// Parses JSON text the API stores as strings (assignment input, results); nil when malformed.
    public static func parse(_ text: String?) -> JSONValue? {
        guard let text, let data = text.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(JSONValue.self, from: data)
    }
    /// Pretty JSON for display, or nil when the value cannot be encoded.
    public var prettyText: String? {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(self)).map { String(decoding: $0, as: UTF8.self) }
    }
    /// Compact JSON text, as `JSON.stringify` would write it (keys sorted for stability).
    public var compactText: String {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }
    public var bool: Bool? { if case .bool(let value) = self { return value }; return nil }
}

public struct GraphPolicy: Equatable, Sendable {
    /// `review` is `true`, `false`, `"quality_50"` or `"yolo"` on the wire.
    public enum Review: String, CaseIterable, Identifiable, Sendable {
        case always = "true", automatic = "false", quality50 = "quality_50", yolo
        public var id: String { rawValue }
        public var title: String {
            switch self {
            case .always: "Require review for every role"
            case .automatic: "Accept valid results automatically"
            case .quality50: "Accept executions with at least 50% quality and reject the rest"
            case .yolo: "YOLO"
            }
        }
        init(_ value: JSONValue?) {
            switch value {
            case .bool(false)?: self = .automatic
            case .string("quality_50")?: self = .quality50
            case .string("yolo")?: self = .yolo
            default: self = .always
            }
        }
        var json: JSONValue {
            switch self {
            case .always: .bool(true)
            case .automatic: .bool(false)
            case .quality50, .yolo: .string(rawValue)
            }
        }
    }
    public var agents: [String]
    public var grader: String
    public var decomposer: String
    public var fallback: String?
    public var capacity: Double
    public var threshold: Double
    public var review: Review
    public var deadlineMs: Double
    public var maxAttempts: Double
    public var attemptBudget: Double
    public var costBudget: Double
    public var recoveryBudget: Double
    public var planningBudget: Double
    public var ttlMs: Double
    public var maintenanceMs: Double
    public var freshnessMs: Double

    /// Field keys exactly as the API names them, for number fields and help text.
    public static let numberKeys = ["capacity", "threshold", "deadline_ms", "max_attempts", "attempt_budget", "cost_budget",
                                    "recovery_budget", "planning_budget", "ttl_ms", "maintenance_ms", "freshness_ms"]

    public init(_ json: JSONValue, defaults: GraphPolicy? = nil) {
        let d = defaults
        agents = json["agents"]?.array?.compactMap(\.string) ?? d?.agents ?? []
        grader = json["grader"]?.string ?? d?.grader ?? ""
        decomposer = json["decomposer"]?.string ?? d?.decomposer ?? ""
        fallback = json["fallback"].map { $0.string } ?? d?.fallback
        capacity = json["capacity"]?.number ?? d?.capacity ?? 1
        threshold = json["threshold"]?.number ?? d?.threshold ?? 0.5
        review = json["review"] == nil ? d?.review ?? .always : Review(json["review"])
        deadlineMs = json["deadline_ms"]?.number ?? d?.deadlineMs ?? 1_800_000
        maxAttempts = json["max_attempts"]?.number ?? d?.maxAttempts ?? 3
        attemptBudget = json["attempt_budget"]?.number ?? d?.attemptBudget ?? 100
        costBudget = json["cost_budget"]?.number ?? d?.costBudget ?? 100
        recoveryBudget = json["recovery_budget"]?.number ?? d?.recoveryBudget ?? 25
        planningBudget = json["planning_budget"]?.number ?? d?.planningBudget ?? 20
        ttlMs = json["ttl_ms"]?.number ?? d?.ttlMs ?? 86_400_000
        maintenanceMs = json["maintenance_ms"]?.number ?? d?.maintenanceMs ?? 3_600_000
        freshnessMs = json["freshness_ms"]?.number ?? d?.freshnessMs ?? 86_400_000
    }

    /// Copied from `packages/worker/src/graph/default-policy.json` (the server's `policy()` defaults);
    /// `GraphModelTests` fails if the two drift. Execution agents start empty, as on the web.
    public static let `default` = GraphPolicy(.object([
        "agents": .array([]), "grader": .string(""), "decomposer": .string(""), "fallback": .null,
        "capacity": .number(1), "threshold": .number(0.5), "review": .bool(true), "deadline_ms": .number(1_800_000),
        "max_attempts": .number(3), "attempt_budget": .number(100), "cost_budget": .number(100), "recovery_budget": .number(25),
        "planning_budget": .number(20), "ttl_ms": .number(86_400_000), "maintenance_ms": .number(3_600_000), "freshness_ms": .number(86_400_000),
    ]))

    public var json: JSONValue {
        .object([
            "agents": .array(agents.map(JSONValue.string)), "grader": .string(grader), "decomposer": .string(decomposer),
            "fallback": fallback.map(JSONValue.string) ?? .null, "capacity": .number(capacity), "threshold": .number(threshold),
            "review": review.json, "deadline_ms": .number(deadlineMs), "max_attempts": .number(maxAttempts),
            "attempt_budget": .number(attemptBudget), "cost_budget": .number(costBudget), "recovery_budget": .number(recoveryBudget),
            "planning_budget": .number(planningBudget), "ttl_ms": .number(ttlMs), "maintenance_ms": .number(maintenanceMs),
            "freshness_ms": .number(freshnessMs),
        ])
    }

    /// Reads and writes a number field by its API key.
    public subscript(number key: String) -> Double {
        get {
            switch key {
            case "capacity": capacity; case "threshold": threshold; case "deadline_ms": deadlineMs
            case "max_attempts": maxAttempts; case "attempt_budget": attemptBudget; case "cost_budget": costBudget
            case "recovery_budget": recoveryBudget; case "planning_budget": planningBudget; case "ttl_ms": ttlMs
            case "maintenance_ms": maintenanceMs; case "freshness_ms": freshnessMs
            default: 0
            }
        }
        set {
            switch key {
            case "capacity": capacity = newValue; case "threshold": threshold = newValue; case "deadline_ms": deadlineMs = newValue
            case "max_attempts": maxAttempts = newValue; case "attempt_budget": attemptBudget = newValue; case "cost_budget": costBudget = newValue
            case "recovery_budget": recoveryBudget = newValue; case "planning_budget": planningBudget = newValue; case "ttl_ms": ttlMs = newValue
            case "maintenance_ms": maintenanceMs = newValue; case "freshness_ms": freshnessMs = newValue
            default: break
            }
        }
    }
}

public struct GraphRule: Equatable, Sendable {
    public var op: String
    public var predicates: [String]
    public var scope: String
    public init(op: String = "AND", predicates: [String] = [], scope: String = "") { self.op = op; self.predicates = predicates; self.scope = scope }
    public init(_ json: JSONValue) { op = json.text("op", "AND"); predicates = json.strings("predicates"); scope = json.text("scope") }
    public var json: JSONValue { .object(["op": .string(op), "predicates": .array(predicates.map(JSONValue.string)), "scope": .string(scope)]) }
}

public struct GraphSummary: Equatable, Identifiable, Sendable {
    public var id, title, description, body, startState, status: String
    public var version: Double
    public var createdAt: Double
    public init(_ json: JSONValue) {
        id = json.text("id"); title = json.text("title"); description = json.text("description"); body = json.text("body")
        startState = json.text("start_state"); status = json.text("status"); version = json.double("version"); createdAt = json.double("created_at")
    }
}

public struct GraphNode: Equatable, Identifiable, Sendable {
    public struct StateChange: Equatable, Sendable {
        public var id: Double, state: String, reason: String?, createdAt: Double
    }
    public var id, kind, title, description, body, state: String
    public var reason: String?
    public var createdAt: Double
    public var parentID: String?
    public var sourceResultID: String?
    public var tags: [String]?
    public var stateChangedAt: Double?
    public var stateHistory: [StateChange]?
    public init(_ json: JSONValue) {
        id = json.text("id"); kind = json.text("kind"); title = json.text("title"); description = json.text("description")
        body = json.text("body"); state = json.text("state"); reason = json.optionalText("reason"); createdAt = json.double("created_at")
        parentID = json.optionalText("parent_id"); sourceResultID = json.optionalText("source_result_id")
        tags = json["tags"]?.array?.compactMap(\.string); stateChangedAt = json.optionalDouble("state_changed_at")
        stateHistory = json["state_history"]?.array?.map {
            StateChange(id: $0.double("id"), state: $0.text("state"), reason: $0.optionalText("reason"), createdAt: $0.double("created_at"))
        }
    }
}

public struct GraphEdge: Equatable, Identifiable, Sendable {
    public var id, fromID, toID, title, description, body, baseline, predicates, steps, undoSteps, resourceVersions, effects: String
    public var expectedScore: Double?
    public var cost, recoveryCost: Double
    public init(_ json: JSONValue) {
        id = json.text("id"); fromID = json.text("from_id"); toID = json.text("to_id"); title = json.text("title")
        description = json.text("description"); body = json.text("body"); baseline = json.text("baseline")
        predicates = json.text("predicates"); steps = json.text("steps"); undoSteps = json.text("undo_steps")
        resourceVersions = json.text("resource_versions"); effects = json.text("effects")
        expectedScore = json.optionalDouble("expected_score"); cost = json.double("cost"); recoveryCost = json.double("recovery_cost")
    }
}

public struct GraphAssignment: Equatable, Identifiable, Sendable {
    public var id, role, status, input: String
    public var nodeID, edgeID, parentID: String?
    public var priority, configVersion, attemptCount, maxAttempts, createdAt: Double
    public var availableAt: Double?
    public var cancelReason: String?
    public init(_ json: JSONValue) {
        id = json.text("id"); role = json.text("role"); status = json.text("status"); input = json.text("input")
        nodeID = json.optionalText("node_id"); edgeID = json.optionalText("edge_id"); parentID = json.optionalText("parent_id")
        priority = json.double("priority"); configVersion = json.double("config_version"); attemptCount = json.double("attempt_count")
        maxAttempts = json.double("max_attempts"); createdAt = json.double("created_at")
        availableAt = json.optionalDouble("available_at"); cancelReason = json.optionalText("cancel_reason")
    }
}

public struct GraphAttempt: Equatable, Identifiable, Sendable {
    public var id, assignmentID, taskID, agentID, status: String
    public var sessionID: String?
    public var deadline, createdAt: Double
    public var completedAt: Double?
    public var epoch: Double?
    public var taskStatus: String?
    public var tuiBlocked: Bool
    public init(_ json: JSONValue) {
        id = json.text("id"); assignmentID = json.text("assignment_id"); taskID = json.text("task_id"); agentID = json.text("agent_id")
        status = json.text("status"); sessionID = json.optionalText("session_id"); deadline = json.double("deadline")
        createdAt = json.double("created_at"); completedAt = json.optionalDouble("completed_at"); epoch = json.optionalDouble("epoch")
        taskStatus = json.optionalText("task_status"); tuiBlocked = json.flag("tui_blocked")
    }
}

public struct GraphResult: Equatable, Identifiable, Sendable {
    public var id, attemptID, raw, outputHash, status: String
    public var parsed, validationError: String?
    public var createdAt: Double
    public var acceptedAt: Double?
    public init(_ json: JSONValue) {
        id = json.text("id"); attemptID = json.text("attempt_id"); raw = json.text("raw"); outputHash = json.text("output_hash")
        status = json.text("status"); parsed = json.optionalText("parsed"); validationError = json.optionalText("validation_error")
        createdAt = json.double("created_at"); acceptedAt = json.optionalDouble("accepted_at")
    }
}

public struct GraphResource: Equatable, Identifiable, Sendable {
    public var id, title, description, body, visibility: String
    public var version: Double
    public init(_ json: JSONValue) {
        id = json.text("id"); title = json.text("title"); description = json.text("description"); body = json.text("body")
        visibility = json.text("visibility"); version = json.double("version")
    }
}

public struct GraphEvent: Equatable, Identifiable, Sendable {
    public var sequence: Double, kind: String, entityID: String?, data: String, createdAt: Double
    public var id: Double { sequence }
    public init(_ json: JSONValue) {
        sequence = json.double("sequence"); kind = json.text("kind"); entityID = json.optionalText("entity_id")
        data = json["data"]?.string ?? json["data"].map(\.compactText) ?? ""; createdAt = json.double("created_at")
    }
}

public struct GraphEvaluation: Equatable, Identifiable, Sendable {
    public var id: Double, edgeID, sourceResultID, evidenceID, context: String
    public var localScore, goalScore: Double?
    public init(_ json: JSONValue) {
        id = json.double("id"); edgeID = json.text("edge_id"); sourceResultID = json.text("source_result_id")
        evidenceID = json.text("evidence_id"); context = json.text("context")
        localScore = json.optionalDouble("local_score"); goalScore = json.optionalDouble("goal_score")
    }
}

public struct GraphWaiting: Equatable, Sendable {
    public var code, message: String
    public var taskID: String?
    /// `reply`, `review`, `view` or nil.
    public var action: String?
    public var requestTitle: String?
    public var hasRequest: Bool?
    public init(_ json: JSONValue) {
        code = json.text("code"); message = json.text("message"); taskID = json.optionalText("task_id")
        action = json.optionalText("action"); requestTitle = json.optionalText("request_title"); hasRequest = json["has_request"]?.bool
    }
}

public struct GraphMaintenanceJob: Equatable, Identifiable, Sendable {
    public var kind: String, nextAt: Double, lastRunAt: Double?, lastOutcome, lastTrigger: String?
    public var id: String { kind }
    public init(_ json: JSONValue) {
        kind = json.text("kind"); nextAt = json.double("next_at"); lastRunAt = json.optionalDouble("last_run_at")
        lastOutcome = json.optionalText("last_outcome"); lastTrigger = json.optionalText("last_trigger")
    }
}

public struct GraphProposal: Equatable, Identifiable, Sendable {
    public var id, status, content, sourceResultID: String
    public init(_ json: JSONValue) { id = json.text("id"); status = json.text("status"); content = json.text("content"); sourceResultID = json.text("source_result_id") }
}

public struct GraphEvidence: Equatable, Sendable {
    public var nodeID, resourceID, predicate, value, sourceResultID: String
    public var observedAt, expiresAt: Double?
    public var scope: String?
    public init(_ json: JSONValue) {
        nodeID = json.text("node_id"); resourceID = json.text("resource_id"); predicate = json.text("predicate")
        value = json.text("value"); sourceResultID = json.text("source_result_id"); observedAt = json.optionalDouble("observed_at")
        expiresAt = json.optionalDouble("expires_at"); scope = json.optionalText("scope")
    }
}

public struct GraphResourceLink: Equatable, Sendable {
    public var nodeID, resourceID: String
    public init(_ json: JSONValue) { nodeID = json.text("node_id"); resourceID = json.text("resource_id") }
}

public struct GraphScheduler: Equatable, Sendable {
    public struct Candidate: Equatable, Sendable {
        public var assignmentID: String, weight: Double, localScore, goalScore: Double?, evidenceCount: Double, observedAt: Double?
    }
    public struct QueueItem: Equatable, Sendable { public var sequence: Double, kind, workID, status: String, createdAt: Double }
    public struct Reservation: Equatable, Sendable { public var agentID, attemptID, kind, graphID: String }
    public var sampledAt: Double
    public var nextSelection: String
    public var candidates: [Candidate]
    public var heap: [String]
    public var serialQueue: [QueueItem]
    public var reservations: [Reservation]
    public init(_ json: JSONValue) {
        sampledAt = json.double("sampled_at"); nextSelection = json.text("next_selection", "highest")
        candidates = json.list("candidates").map {
            Candidate(assignmentID: $0.text("assignment_id"), weight: $0.double("weight"), localScore: $0.optionalDouble("local_score"),
                      goalScore: $0.optionalDouble("goal_score"), evidenceCount: $0.double("evidence_count"), observedAt: $0.optionalDouble("observed_at"))
        }
        heap = json.strings("heap")
        serialQueue = json.list("serial_queue").map {
            QueueItem(sequence: $0.double("sequence"), kind: $0.text("kind"), workID: $0.text("work_id"), status: $0.text("status"), createdAt: $0.double("created_at"))
        }
        reservations = json.list("reservations").map {
            Reservation(agentID: $0.text("agent_id"), attemptID: $0.text("attempt_id"), kind: $0.text("kind"), graphID: $0.text("graph_id"))
        }
    }
}

public struct GraphGrading: Equatable, Sendable {
    public var sequence: Double, stage, status: String, assignmentID: String?, executionResultID: String
    public init(_ json: JSONValue) {
        sequence = json.double("sequence"); stage = json.text("stage"); status = json.text("status")
        assignmentID = json.optionalText("assignment_id"); executionResultID = json.text("execution_result_id")
    }
}

public struct GraphBudgets: Equatable, Sendable {
    public var attempts, executionCost, recoveryReserved, allocations: Double
    public init(_ json: JSONValue) {
        attempts = json.double("attempts"); executionCost = json.double("execution_cost")
        recoveryReserved = json.double("recovery_reserved"); allocations = json.double("allocations")
    }
}

/// A graph's report schedule (`GraphReportSettings` in `portal/src/lib/graph.ts`). Kept outside the
/// versioned policy, so it changes while the graph runs.
public struct GraphReportSettings: Equatable, Sendable {
    public static let minMs: Double = 30 * 60_000
    public static let maxMs: Double = 90 * 86_400_000
    public static let defaultMs: Double = 86_400_000
    public var enabled = false
    public var intervalMs = GraphReportSettings.defaultMs
    public var agentID: String?
    public var nextAt, lastRunAt: Double?
    public var lastOutcome: String?
    public init() {}
    public init(_ json: JSONValue) {
        enabled = json.flag("enabled"); intervalMs = json.double("interval_ms", Self.defaultMs); agentID = json.optionalText("agent_id")
        nextAt = json.optionalDouble("next_at"); lastRunAt = json.optionalDouble("last_run_at"); lastOutcome = json.optionalText("last_outcome")
    }
    /// What the client sends: the schedule fields only.
    public var json: JSONValue {
        .object(["enabled": .bool(enabled), "interval_ms": .number(intervalMs), "agent_id": agentID.map(JSONValue.string) ?? .null])
    }
    /// Nil when the cadence is within 30 minutes and 90 days.
    public static func cadenceError(_ ms: Double) -> String? {
        ms.isFinite && ms >= minMs && ms <= maxMs ? nil : "Choose a cadence between 30 minutes and 90 days."
    }
}

/// One progress report (`GET /teams/:team/graphs/:graph/reports`).
public struct GraphReport: Equatable, Identifiable, Sendable {
    public struct Goal: Equatable, Identifiable, Sendable {
        public var goalID, status: String, progress: Double, note: String?
        public var id: String { goalID }
        init(_ json: JSONValue) { goalID = json.text("goal_id"); status = json.text("status", "unknown"); progress = json.double("progress"); note = json.optionalText("note") }
    }
    public var id, overall, title, summary, body: String
    public var agentID, previousID: String?
    public var goals: [Goal]
    public var changes, risks, nextSteps: [String]
    public var periodStart: Double?
    public var createdAt: Double
    public init(_ json: JSONValue) {
        id = json.text("id"); overall = json.text("overall", "unknown"); title = json.text("title"); summary = json.text("summary"); body = json.text("body")
        agentID = json.optionalText("agent_id"); previousID = json.optionalText("previous_id")
        goals = json.list("goals").map(Goal.init)
        changes = json.strings("changes_since_last"); risks = json.strings("risks"); nextSteps = json.strings("next_steps")
        periodStart = json.optionalDouble("period_start"); createdAt = json.double("created_at")
    }
}

/// One graph with everything the dashboard shows (`GET /teams/:team/graphs/:graph`).
public struct GraphSnapshot: Equatable, Identifiable, Sendable {
    public var id, title, description, body, startState, status: String
    public var version, createdAt: Double
    /// Owner-facing diagnostics keyed by assignment id; nil when the server predates them.
    public var waiting: [String: GraphWaiting]?
    public var maintenance: [GraphMaintenanceJob]?
    public var proposals: [GraphProposal]
    public var evidence: [GraphEvidence]
    public var resourceLinks: [GraphResourceLink]
    public var scheduler: GraphScheduler?
    public var policy: GraphPolicy
    public var rule: GraphRule
    public var configVersion: Double
    public var nodes: [GraphNode]
    public var edges: [GraphEdge]
    public var assignments: [GraphAssignment]
    public var attempts: [GraphAttempt]
    public var results: [GraphResult]
    public var resources: [GraphResource]
    public var events: [GraphEvent]
    public var evaluations: [GraphEvaluation]
    /// `"true"`, `"false"` or anything else for unknown.
    public var goalVerification: String
    public var budgets: GraphBudgets
    public var grading: [GraphGrading]
    /// Report schedule and counts; report bodies are fetched separately.
    public var reportSettings: GraphReportSettings
    public var reportCount: Double
    public var latestReportAt: Double?

    public init(_ json: JSONValue) {
        id = json.text("id"); title = json.text("title"); description = json.text("description"); body = json.text("body")
        startState = json.text("start_state"); status = json.text("status"); version = json.double("version"); createdAt = json.double("created_at")
        waiting = json["waiting"]?.object?.mapValues(GraphWaiting.init)
        maintenance = json["maintenance"]?.array?.map(GraphMaintenanceJob.init)
        proposals = json.list("proposals").map(GraphProposal.init)
        evidence = json.list("evidence").map(GraphEvidence.init)
        resourceLinks = json.list("resource_links").map(GraphResourceLink.init)
        scheduler = json["scheduler"].flatMap { $0.object == nil ? nil : GraphScheduler($0) }
        let config = json["config"] ?? .object([:])
        policy = GraphPolicy(config["policy"] ?? .object([:]), defaults: .default)
        rule = GraphRule(config["rule"] ?? .object([:]))
        configVersion = config.double("version")
        nodes = json.list("nodes").map(GraphNode.init)
        edges = json.list("edges").map(GraphEdge.init)
        assignments = json.list("assignments").map(GraphAssignment.init)
        attempts = json.list("attempts").map(GraphAttempt.init)
        results = json.list("results").map(GraphResult.init)
        resources = json.list("resources").map(GraphResource.init)
        events = json.list("events").map(GraphEvent.init)
        evaluations = json.list("evaluations").map(GraphEvaluation.init)
        goalVerification = json["goal_verification"]?.string ?? json["goal_verification"]?.bool.map { $0 ? "true" : "false" } ?? "unknown"
        budgets = GraphBudgets(json["budgets"] ?? .object([:]))
        grading = json.list("grading").map(GraphGrading.init)
        reportSettings = json["report_settings"].map(GraphReportSettings.init) ?? GraphReportSettings()
        reportCount = json.double("report_count"); latestReportAt = json.optionalDouble("latest_report_at")
    }
}

/// `GET /teams/:team/graphs/:graph/search?q=`.
public struct GraphSearchResults: Equatable, Sendable {
    public struct Hit: Equatable, Identifiable, Sendable {
        public var id, title, description, body: String
        init(_ json: JSONValue) { id = json.text("id"); title = json.text("title"); description = json.text("description"); body = json.text("body") }
    }
    public var nodes: [Hit], edges: [Hit], resources: [GraphResource]
    public init(_ json: JSONValue) {
        nodes = json.list("nodes").map(Hit.init); edges = json.list("edges").map(Hit.init); resources = json.list("resources").map(GraphResource.init)
    }
}

/// The inbox task's `graph` context (`GraphInboxContext` in `portal/src/lib/api.ts`).
public struct GraphInboxContext: Equatable, Sendable {
    public var graphID, teamID, assignmentID, role, status: String
    public var nodeID, edgeID: String?
    public var canReply, canManage, latest: Bool
    public init?(_ json: JSONValue?) {
        guard let json, json.object != nil else { return nil }
        graphID = json.text("graph_id"); teamID = json.text("team_id"); assignmentID = json.text("assignment_id")
        role = json.text("role"); status = json.text("status"); nodeID = json.optionalText("node_id"); edgeID = json.optionalText("edge_id")
        canReply = json.flag("can_reply"); canManage = json.flag("can_manage"); latest = json["latest"] == nil ? true : json.flag("latest")
    }
}

/// The form behind "New graph" (`NewGraph` in `portal/src/lib/graph.ts`).
public struct NewGraph: Equatable, Sendable {
    public var title = "", description = "", body = "", startState = ""
    public var policy = GraphPolicy.default
    public var rule = GraphRule()
    /// Off unless the creator turns reports on.
    public var reports = GraphReportSettings()
    public init() {}
    /// Predicates are typed one per line; blank lines are dropped.
    public static func predicates(_ text: String) -> [String] {
        text.split(separator: "\n", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
    public var json: JSONValue {
        .object(["title": .string(title), "description": .string(description), "body": .string(body),
                 "start_state": .string(startState), "policy": policy.json, "rule": rule.json, "reports": reports.json])
    }
}
