import Foundation

// Ports of `portal/src/lib/graph.ts`, `graphStatus.ts`, `graphPhase.ts`, `graphWork.ts`,
// `graphError.ts`, `graphDashboard.ts`, `graphReport.ts` and `GraphMaintenance.tsx`'s
// `maintenanceOutcome`. Keep the wording identical to the web: both clients describe
// the same graph to the same people.

/// Stateless graph helpers shared by every view.
public enum GraphKit {
    /// Milliseconds since 1970, the API's time unit.
    public static var now: Double { Date().timeIntervalSince1970 * 1000 }
    public static func date(_ ms: Double) -> Date { Date(timeIntervalSince1970: ms / 1000) }

    // MARK: graphStatus.ts

    public static func isActiveAttempt(_ status: String) -> Bool { status == "pending" || status == "running" }
    /// The owner must reply or review in the inbox before this assignment can move.
    public static func needsOwner(_ action: String?) -> Bool { action == "reply" || action == "review" }
    public static func goalVerificationLabel(_ verification: String) -> String {
        verification == "true" ? "Verified" : verification == "false" ? "Not met" : "Unverified"
    }

    // MARK: graphPhase.ts

    /// Planning proposes and reviews actions; execution runs them.
    public enum Phase: String, Sendable { case plan = "PLAN", execution = "EXECUTION", grading = "GRADING", recovery = "RECOVERY" }
    public static func phase(_ role: String) -> Phase {
        switch role {
        case "decompose", "plan", "merge": .plan
        case "execute", "undo": .execution
        case "grade", "project": .grading
        default: .recovery
        }
    }

    // MARK: graphWork.ts

    /// What the person must look at first: their decisions, then recovery, running work, then queued work.
    public static func workRank(_ status: String) -> Int {
        if ["review", "blocked", "error"].contains(status) { return 0 }
        if ["reconciling", "restoring"].contains(status) { return 1 }
        if status == "running" || status == "continuation" { return 2 }
        if status == "pending" { return 3 }
        return 4
    }
    public static func plural(_ n: Int, _ noun: String) -> String { "\(n) \(noun)\(n == 1 ? "" : "s")" }
    /// Pretty-printed JSON when the text is JSON, otherwise the text itself.
    public static func pretty(_ value: String) -> String { JSONValue.parse(value)?.prettyText ?? value }
    public static func stamp(_ time: Double?) -> String {
        guard let time, time != 0 else { return "Pending" }
        return date(time).formatted(date: .numeric, time: .standard)
    }

    // MARK: graphError.ts

    /// Readable text for a failed graph request.
    public static func errorText(_ error: Error) -> String {
        errorText(message: (error as? CustomerAPIError)?.message ?? error.localizedDescription)
    }

    /// `errorText` for a message the workspace store already extracted.
    public static func errorText(message: String) -> String {
        if message.contains("graph_dispatch_disabled") { return "Graph is not enabled for this workspace." }
        if message.contains("not_found") { return "Graph is not enabled for this workspace." }
        if message.contains("forbidden") { return "Only an owner or maintainer can change this graph." }
        return message
    }

    // MARK: graphDashboard.ts

    public enum View: String, CaseIterable, Identifiable, Sendable {
        case home, candidates, inbox, goals, stale, deactivated, statistics, reports, activity
        public var id: String { rawValue }
        public var title: String {
            switch self {
            case .home: "Home"; case .candidates: "Candidates"; case .inbox: "Inbox"; case .goals: "Goals & predictions"
            case .stale: "Stale jobs"; case .deactivated: "Deactivated"; case .statistics: "Statistics"; case .reports: "Reports"; case .activity: "Activity"
            }
        }
        public init(_ value: String?) { self = value.flatMap(View.init(rawValue:)) ?? .home }
    }
    /// "every day", "every 6 hours": the largest unit that shows the cadence as a whole number.
    public static func cadence(_ ms: Double) -> String {
        let (n, unit) = ms.truncatingRemainder(dividingBy: 86_400_000) == 0 ? (ms / 86_400_000, "day")
            : ms.truncatingRemainder(dividingBy: 3_600_000) == 0 ? (ms / 3_600_000, "hour") : (ms / 60_000, "minute")
        return n == 1 ? "every \(unit)" : "every \(Int(n)) \(unit)s"
    }
    /// Human wording for the last scheduled report run (`reportOutcome` in `GraphReports.tsx`).
    public static func reportOutcome(_ outcome: String?) -> String {
        switch outcome {
        case nil: "No report yet"
        case "queued", "manual_pending": "Report in progress"
        case "reported": "Report written"
        case "skipped_unchanged": "No changes since last report"
        case "skipped_busy": "Skipped: the previous report is still running"
        case "failed": "The last report failed; the next one runs on schedule"
        case let other?: other
        }
    }
    public static func reportStatus(_ status: String) -> String {
        switch status {
        case "on_track": "On track"; case "at_risk": "At risk"; case "off_track": "Off track"; case "achieved": "Achieved"
        default: "Unknown"
        }
    }
    public static func duration(_ ms: Double) -> String {
        let seconds = max(0, Int((ms / 1000).rounded(.down)))
        if seconds < 60 { return "\(seconds)s" }
        if seconds < 3600 { return "\(seconds / 60)m" }
        if seconds < 86400 { return "\(seconds / 3600)h \((seconds % 3600) / 60)m" }
        return "\(seconds / 86400)d \((seconds % 86400) / 3600)h"
    }
    public static func score(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "Not evaluated" }
        return String(format: "%.3f", value)
    }

    // MARK: GraphMaintenance.tsx

    public static let maintenanceOrder = ["decomposition", "revival", "cleanup", "timeout"]
    public static func maintenanceJob(_ kind: String) -> (title: String, what: String) {
        switch kind {
        case "decomposition": ("Review goals", "Reviews the milestone hierarchy against the goal and proposes changes.")
        case "revival": ("Review tasks", "Plans alternatives for deactivated paths when nothing else is running.")
        case "cleanup": ("Expire stale work", "Expires queued work that has waited past its time limit.")
        case "timeout": ("Check timeouts", "Times out attempts that passed their deadline.")
        default: (kind, "")
        }
    }
    /// Human wording for a job's recorded outcome, e.g. `planned:3`.
    public static func maintenanceOutcome(_ outcome: String?) -> String {
        guard let outcome else { return "Has not run yet" }
        let parts = outcome.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        let code = parts[0], n = parts.count > 1 ? parts[1] : ""
        switch code {
        case "nothing_to_do": return "Ran: nothing to do"
        case "review_queued": return "Queued a review"
        case "planned": return "Queued planning for \(n) path\(n == "1" ? "" : "s")"
        case "expired": return "Expired \(n) stale assignment\(n == "1" ? "" : "s")"
        case "timed_out": return "Timed out \(n) attempt\(n == "1" ? "" : "s")"
        case "skipped_busy": return "Skipped: other work is still active"
        case "skipped_unchanged": return "Skipped: nothing changed since the last review"
        case "skipped_stalled": return "Skipped: the graph is blocked on an owner step"
        case "skipped_not_running": return "Skipped: the graph is not running"
        default: return outcome
        }
    }

    // MARK: graphReport.ts

    /// First useful sentence of a JSON or YAML agent reply.
    public static func summarize(_ raw: String, max: Int = 280) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let value = JSONValue.parse(text), value.object != nil {
            if let pick = ["reason", "description", "title", "outcome"].lazy.compactMap({ value[$0]?.string }).first { text = pick }
        } else if JSONValue.parse(text) == nil,
                  let match = text.firstMatch(of: /(?m)^(?:reason|description|title):\s*"?(.+?)"?\s*$/) {
            text = String(match.1)
        }
        text = text.replacing(/\s+/, with: " ")
        return text.count > max ? String(text.prefix(max - 1)) + "…" : text
    }

    /// Lists values the way the web joins counts: "2 merge, 1 project".
    static func count(_ items: [String]) -> String {
        var order: [String] = [], totals: [String: Int] = [:]
        for item in items { if totals[item] == nil { order.append(item) }; totals[item, default: 0] += 1 }
        return order.map { "\(totals[$0]!) \($0)" }.joined(separator: ", ")
    }
}

// MARK: - graph.ts

public extension GraphSnapshot {
    /// The newest attempt of an assignment by epoch, then creation, then id.
    func latestAttempt(for assignmentID: String) -> GraphAttempt? {
        attempts.filter { $0.assignmentID == assignmentID }.min { a, b in
            if (a.epoch ?? 0) != (b.epoch ?? 0) { return (a.epoch ?? 0) > (b.epoch ?? 0) }
            if a.createdAt != b.createdAt { return a.createdAt > b.createdAt }
            return a.id > b.id
        }
    }

    var runExplanation: String {
        if status == "paused" { return "Paused. New execution and planning wait for Run; reviews and recovery may still finish." }
        if status == "stopped" { return "Closed. This graph cannot be resumed." }
        let active = attempts.filter { GraphKit.isActiveAttempt($0.status) }.count
        if active > 0 { return "\(active) active job\(active == 1 ? "" : "s")." }
        if grading.contains(where: { $0.status == "blocked" }) {
            return "Blocked: review failed. Open the work queue to retry or cancel it; grading remains incomplete."
        }
        if (waiting ?? [:]).values.contains(where: { $0.action == "reply" || $0.action == "review" }) {
            return "Waiting for your input or review. Open the highlighted inbox task below."
        }
        if let pending = assignments.first(where: { $0.status == "pending" }), let wait = waiting?[pending.id] { return wait.message }
        return "No active jobs. Check the work queue and verified goal evidence."
    }

    /// A format-repair assignment stands in for its parent role: its accepted result IS the parent's result.
    func originalAssignment(_ assignmentID: String?) -> GraphAssignment? {
        var a = assignments.first { $0.id == assignmentID }
        var guardCount = 0
        while let current = a, current.role == "repair", let parent = current.parentID, guardCount < 4 {
            a = assignments.first { $0.id == parent }; guardCount += 1
        }
        return a
    }
    func effectiveRole(_ assignmentID: String?) -> String { originalAssignment(assignmentID)?.role ?? "" }

    /// Accepted execute/undo results: the source of observed (not merely proposed) states.
    var observedResultIDs: Set<String> {
        let byAttempt = Dictionary(attempts.map { ($0.id, $0.assignmentID) }, uniquingKeysWith: { first, _ in first })
        return Set(results.filter { $0.status == "accepted" && ["execute", "undo"].contains(effectiveRole(byAttempt[$0.attemptID])) }.map(\.id))
    }

    func nodeRole(_ node: GraphNode, observed: Set<String>) -> String {
        if node.kind == "goal" { return "Goal" }
        if node.kind == "milestone" { return "Milestone" }
        if node.kind == "restoration" { return "Restoration" }
        if node.kind == "observed" || (node.sourceResultID.map(observed.contains) ?? false) { return "Observed state" }
        return "Proposed state"
    }

    // MARK: graphWork.ts

    /// Where a pending proposal really stands: its independent merge review may be queued, running, held or blocked.
    func proposalState(_ proposalID: String, status: String) -> String {
        let merge = assignments.first { $0.role == "merge" && JSONValue.parse($0.input)?["proposal_id"]?.string == proposalID }
        switch merge?.status {
        case "pending": return "merge review queued"
        case "running": return "merge review running"
        case "review": return "merge review waiting for your decision in the inbox"
        case "blocked", "error": return "merge review blocked or rejected — reply in the inbox to continue"
        default: return status
        }
    }

    // MARK: graphDashboard.ts

    func assignmentTitle(_ a: GraphAssignment) -> String {
        let edge = edges.first { $0.id == a.edgeID }, node = nodes.first { $0.id == a.nodeID }
        if let title = edge?.title, !title.isEmpty { return title }
        if let title = node?.title, !title.isEmpty { return title }
        guard let input = JSONValue.parse(a.input) else { return a.role }
        return input["plan"]?["title"]?.string ?? input["title"]?.string
            ?? input["operation"]?.string?.replacingOccurrences(of: "_", with: " ") ?? a.role
    }

    /// Match the API's three-valued rule: conflicting fresh evidence is unknown.
    func predicateState(_ predicate: String, now: Double) -> String {
        let values = Set(evidence.filter { $0.predicate == predicate && $0.scope == rule.scope && ($0.expiresAt ?? 0) > now }.map(\.value))
        if values == ["true"] { return "Verified" }
        if values == ["false"] { return "Not met" }
        return "Unverified"
    }

    struct StaleJob: Equatable, Identifiable, Sendable {
        public var assignment: GraphAssignment
        public var attempt: GraphAttempt?
        public var result: GraphResult?
        public var age: Double
        public var diagnosis: String
        public var id: String { assignment.id }
    }
    /// Age is a diagnostic, not proof a queued or blocked job has failed.
    func staleJobs(now: Double, waitingAge: Double) -> [StaleJob] {
        assignments.compactMap { a -> StaleJob? in
            let attempt = latestAttempt(for: a.id)
            let result = attempt.flatMap { t in results.first { $0.attemptID == t.id } }
            let live = attempt.map { GraphKit.isActiveAttempt($0.status) } ?? false
            let age = now - (attempt?.createdAt ?? a.createdAt)
            let diagnosis: String? =
                live && attempt!.deadline <= now ? "Past deadline"
                : a.status == "expired" ? "Expired candidate"
                : !["accepted", "cancelled", "continuation"].contains(a.status) && attempt?.status == "timeout" ? "Timed out"
                : a.status == "pending" && age >= waitingAge ? "Long waiting"
                : ["blocked", "error", "reconciling", "restoring"].contains(a.status) && age >= waitingAge ? "Unresolved"
                : nil
            return diagnosis.map { StaleJob(assignment: a, attempt: attempt, result: result, age: age, diagnosis: $0) }
        }.enumerated().sorted { $0.element.age != $1.element.age ? $0.element.age > $1.element.age : $0.offset < $1.offset }.map(\.element)
    }

    struct ExecutionStats: Equatable, Sendable {
        public struct Role: Equatable, Identifiable, Sendable { public var role: String, finished: Int, timeouts: Int, duration: Double; public var id: String { role } }
        public struct Bucket: Equatable, Sendable { public var at: Double, completed: Int, timeout: Int }
        public var finished: [GraphAttempt]
        public var accepted: Int
        public var results: Int
        public var roles: [Role]
        public var buckets: [Bucket]
        public var median: Double?
        public var p95: Double?
        public var timeouts: Int
    }
    func executionStats(since: Double, now: Double) -> ExecutionStats {
        let finished = attempts.filter { ($0.completedAt ?? -.infinity) >= since && $0.completedAt != nil }
        let durations = finished.map { max(0, $0.completedAt! - $0.createdAt) }.sorted()
        let recent = results.filter { $0.createdAt >= since }
        var roles: [ExecutionStats.Role] = []
        for a in finished {
            let role = assignments.first { $0.id == a.assignmentID }?.role ?? "unknown"
            let index = roles.firstIndex { $0.role == role } ?? { roles.append(.init(role: role, finished: 0, timeouts: 0, duration: 0)); return roles.count - 1 }()
            roles[index].finished += 1
            roles[index].timeouts += a.status == "timeout" ? 1 : 0
            roles[index].duration += max(0, a.completedAt! - a.createdAt)
        }
        let start = since != 0 ? since : min(createdAt, now)
        let width = max(1, (now - start) / 24)
        var buckets = (0..<24).map { ExecutionStats.Bucket(at: start + Double($0) * width, completed: 0, timeout: 0) }
        for a in finished {
            let index = min(23, max(0, Int(((a.completedAt! - start) / width).rounded(.down))))
            if a.status == "timeout" { buckets[index].timeout += 1 } else { buckets[index].completed += 1 }
        }
        let n = durations.count
        return ExecutionStats(
            finished: finished, accepted: recent.filter { $0.status == "accepted" }.count, results: recent.count, roles: roles, buckets: buckets,
            median: n > 0 ? (durations[(n - 1) / 2] + durations[n / 2]) / 2 : nil,
            p95: n > 0 ? durations[max(0, Int((Double(n) * 0.95).rounded(.up)) - 1)] : nil,
            timeouts: finished.filter { $0.status == "timeout" }.count)
    }

    // MARK: graphReport.ts

    struct DailyReport: Equatable, Sendable { public var headline: String; public var lines: [String] }
    /// A plain-language account of what the graph did since local midnight.
    func dailyReport(now: Double = GraphKit.now) -> DailyReport {
        let start = Calendar.current.startOfDay(for: GraphKit.date(now)).timeIntervalSince1970 * 1000
        func roleOf(_ id: String) -> String { assignments.first { $0.id == id }?.role ?? "step" }
        let done = attempts.filter { ($0.completedAt ?? 0) != 0 && $0.completedAt! >= start }
        let recent = results.filter { $0.createdAt >= start }
        let accepted = recent.filter { $0.status == "accepted" }.count
        let bad = recent.filter { ["invalid", "rejected", "stale"].contains($0.status) }.count
        let attention = assignments.filter { a in
            waiting.map { GraphKit.needsOwner($0[a.id]?.action) } ?? (["blocked", "error", "review"].contains(a.status) && a.role != "repair")
        }
        let changed = nodes.filter { max($0.createdAt, $0.stateChangedAt ?? 0) >= start }
        let goal = goalVerification == "true" ? "The goal is verified." : goalVerification == "false" ? "The goal is not met." : "The goal is not verified yet."
        var lines: [String] = []
        if !done.isEmpty { lines.append("Finished: \(GraphKit.count(done.map { roleOf($0.assignmentID) })).") }
        if !recent.isEmpty { lines.append("Results: \(accepted) accepted\(bad > 0 ? ", \(bad) invalid, rejected or out of date" : "").") }
        lines.append(attention.isEmpty ? "Nothing is waiting on you."
            : "Needs you: \(attention.count) step\(attention.count == 1 ? "" : "s") (\(GraphKit.count(attention.map(\.role)))) blocked or waiting for review.")
        if !changed.isEmpty {
            lines.append("Nodes changed: \(changed.prefix(5).map(\.title).joined(separator: "; "))\(changed.count > 5 ? " and \(changed.count - 5) more" : "").")
        }
        lines.append("Budget used: \(GraphKit.number(budgets.attempts)) of \(GraphKit.number(policy.attemptBudget)) attempts, cost \(GraphKit.number(budgets.executionCost)) of \(GraphKit.number(policy.costBudget)).")
        let headline = done.isEmpty ? "No steps finished today. \(goal)" : "\(done.count) step\(done.count == 1 ? "" : "s") finished today. \(goal)"
        return DailyReport(headline: headline, lines: lines)
    }

    struct LatestMessage: Equatable, Sendable { public var role, status: String, at: Double, text: String, taskID: String? }
    /// The newest agent result in plain words, falling back to the newest event.
    var latestMessage: LatestMessage? {
        if let r = results.enumerated().max(by: { $0.element.createdAt != $1.element.createdAt ? $0.element.createdAt < $1.element.createdAt : $0.offset > $1.offset })?.element {
            let attempt = attempts.first { $0.id == r.attemptID }
            let role = assignments.first { $0.id == attempt?.assignmentID }?.role ?? "step"
            return LatestMessage(role: role, status: r.status, at: r.createdAt, text: GraphKit.summarize(r.parsed ?? r.raw), taskID: attempt?.taskID)
        }
        guard let e = events.max(by: { $0.sequence < $1.sequence }) else { return nil }
        return LatestMessage(role: "graph", status: "event", at: e.createdAt, text: e.kind.replacingOccurrences(of: "_", with: " "), taskID: nil)
    }
}

extension GraphKit {
    /// Numbers as JavaScript prints them: integers without a decimal point.
    public static func number(_ value: Double) -> String {
        value.isFinite && value == value.rounded() && abs(value) < 1e15 ? String(Int64(value)) : String(value)
    }
}
