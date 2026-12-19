import Foundation

/// Plain-language digest of a role's structured result, so reviewers need not read raw JSON
/// (`portal/src/lib/graphSummary.ts`).
public struct GraphResultSummary: Equatable, Sendable {
    public struct Row: Equatable, Sendable { public var label, value: String }
    public var headline: String
    public var rows: [Row]
    public var consequence: String
}

/// Assignment context a reviewer's summary can use: goal titles and the plan's projected impact per goal.
public struct GraphSummaryContext: Equatable, Sendable {
    public var goals: [(id: String, title: String)]
    public var projected: [String: Double]
    public init(goals: [(id: String, title: String)] = [], projected: [String: Double] = [:]) { self.goals = goals; self.projected = projected }
    /// Reads `goals` and `plan.projected_impact` from an assignment's JSON input.
    public init(input: JSONValue?) {
        var goals: [(id: String, title: String)] = []
        for g in input?["goals"]?.array ?? [] {
            if let id = g["id"]?.string { goals.append((id: id, title: g["title"]?.string ?? "")) }
        }
        self.goals = goals
        var projected: [String: Double] = [:]
        for p in input?["plan"]?["projected_impact"]?.array ?? [] { if let id = p["goal_id"]?.string, let d = p["delta"]?.number { projected[id] = d } }
        self.projected = projected
    }
    public static func == (a: Self, b: Self) -> Bool { a.goals.map(\.id) == b.goals.map(\.id) && a.goals.map(\.title) == b.goals.map(\.title) && a.projected == b.projected }
}

public extension GraphKit {
    /// JSON values shown as text: strings as-is, anything else as compact JSON, truncated with "…".
    static func summaryText(_ value: JSONValue?, max: Int = 220) -> String {
        let s: String
        switch value {
        case .string(let text)?: s = text
        case nil, .null?: s = ""
        case .number(let n)?: s = number(n)
        case let other?: s = other.compactText
        }
        return s.count > max ? String(s.prefix(max - 1)) + "…" : s
    }
    private static func objects(_ value: JSONValue?) -> [JSONValue] { (value?.array ?? []).filter { $0.object != nil } }
    private static func fixed(_ value: JSONValue?) -> String { value?.number.map { String(format: "%.2f", $0) } ?? "unknown" }

    static func summarizeResult(role: String, raw: String?, operation: String? = nil, context: GraphSummaryContext? = nil) -> GraphResultSummary? {
        guard let d = JSONValue.parse(raw), d.object != nil || d.array != nil else { return nil }
        var rows: [GraphResultSummary.Row] = []
        func row(_ label: String, _ value: String) { rows.append(.init(label: label, value: value)) }
        switch role {
        case "decompose":
            let goals = objects(d["subgoals"])
            for (i, g) in goals.enumerated() { row("Subgoal \(i + 1) · necessity \(fixed(g["necessity_confidence"]))", summaryText(g["title"])) }
            if let retire = d["retire_ids"]?.array, !retire.isEmpty { row("Retire milestones", String(retire.count)) }
            return .init(headline: "The agent proposes \(goals.count) subgoal\(goals.count == 1 ? "" : "s") towards the goal.", rows: rows,
                         consequence: "Accepting sends each subgoal to independent merge review; nothing runs yet.")
        case "plan":
            let actions = objects(d["actions"])
            for (i, a) in actions.enumerated() {
                row("Action \(i + 1)", summaryText(a["title"]))
                row("  steps · undo steps · cost",
                    "\(a["steps"]?.array?.count ?? 0) · \(a["undo_steps"]?.array?.count ?? 0) · \(summaryText(a["cost"])) (recovery \(summaryText(a["recovery_cost"])))")
                row("  restoration checks", String(a["restoration_predicates"]?.array?.count ?? 0))
            }
            return .init(headline: "The agent proposes \(actions.count) reversible action\(actions.count == 1 ? "" : "s").", rows: rows,
                         consequence: "Accepting sends the plan to independent merge review; the action runs only after that.")
        case "merge":
            let decision = d["decision"]?.string
            row("Decision", summaryText(d["decision"]))
            if let same = d["equivalent_node_id"], same != .null, same != .string("") { row("Same as", summaryText(same)) }
            row("Reason", summaryText(d["reason"], max: 320))
            return .init(
                headline: decision == "distinct" ? "Reviewer says this candidate is new and distinct."
                    : decision == "equivalent" ? "Reviewer says this candidate duplicates an existing item."
                    : "Reviewer is \(summaryText(d["decision"])) about this candidate.",
                rows: rows,
                consequence: decision == "distinct" ? "Accepting publishes it to the graph (an action will start executing)."
                    : "Accepting records the reviewer decision; uncertain or rejected candidates stay unpublished.")
        case "execute", "undo":
            let outcome = d["outcome"] ?? (d["restored"] == .bool(true) ? .string("restored") : d["restored"] == .bool(false) ? .string("not restored") : .string(""))
            row("Outcome", summaryText(outcome))
            row("Result", summaryText(d["title"]))
            row("What happened", summaryText(d["description"], max: 320))
            for e in objects(d["evidence"]) {
                let source = summaryText(e["resource_id"], max: 60)
                row("Evidence · \(summaryText(e["predicate"], max: 60))", "\(summaryText(e["value"])) (source \(source.isEmpty ? "none" : source))")
            }
            return .init(headline: role == "undo" ? "The agent reports a restoration attempt." : "The agent reports it ran the action.", rows: rows,
                         consequence: "Accepting queues serial grading and goal projection. Rejecting blocks this action; side effects are not rolled back automatically.")
        case "grade":
            row("Local quality", fixed(d["local_score"]))
            row("Reason", summaryText(d["reason"], max: 320))
            return .init(headline: "Local grade \(fixed(d["local_score"])) for the executed action.", rows: rows,
                         consequence: "Accepting records the score and backs it up along the executed path.")
        case "project":
            let feedback = d["decomposition_feedback"]?.array
            if operation == "decomposition_review" {
                row("Decomposition alignment", fixed(d["goal_score"]))
                row("Reason", summaryText(d["reason"], max: 420))
                for (i, f) in (feedback ?? []).enumerated() { row("Feedback \(i + 1)", summaryText(f, max: 320)) }
                return .init(headline: "Decomposition alignment \(fixed(d["goal_score"])) — plan quality only.", rows: rows,
                             consequence: "This reviews the plan structure. It does not measure sales or verified goal achievement.")
            }
            row("Goal alignment", fixed(d["goal_score"]))
            for i in objects(d["goal_impacts"]) {
                let goal = i["goal_id"]?.string
                let title = context?.goals.first { $0.id == goal }?.title ?? summaryText(i["goal_id"], max: 40)
                let projected = goal.flatMap { context?.projected[$0] }
                let predicates = i["predicates"]?.array?.count ?? 0
                let primary = goal != nil && i["goal_id"] == d["primary_goal_id"]
                row("\(primary ? "Most moved · " : "")\(summaryText(.string(title), max: 60))",
                    "actual \(fixed(i["actual"]))\(projected.map { " vs projected \(String(format: "%.2f", $0))" } ?? "") · \(predicates) predicate\(predicates == 1 ? "" : "s")")
            }
            row("Reason", summaryText(d["reason"], max: 420))
            for (i, f) in (feedback ?? []).enumerated() { row("Feedback \(i + 1)", summaryText(f, max: 320)) }
            return .init(headline: "Goal alignment \(fixed(d["goal_score"])) (a belief, not proof).", rows: rows,
                         consequence: "Accepting records the projection; the goal stays unverified until evidence satisfies the success rule.")
        case "continue":
            row("Decision", summaryText(d["decision"])); row("Reason", summaryText(d["reason"], max: 320))
            return .init(headline: "Continuation decision: \(summaryText(d["decision"])).", rows: rows,
                         consequence: "Accepting applies the decision (resume, restart or stay blocked).")
        case "reconcile":
            row("Decision", summaryText(d["decision"])); row("Reason", summaryText(d["reason"], max: 320))
            return .init(headline: "Reconciliation: \(summaryText(d["decision"])).", rows: rows,
                         consequence: "Accepting lets recovery proceed only if side effects are accounted for.")
        default:
            return nil
        }
    }
}
