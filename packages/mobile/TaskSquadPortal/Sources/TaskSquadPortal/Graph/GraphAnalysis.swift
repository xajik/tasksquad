import Foundation

// Ports of `graphAttention.ts`, `graphProjection.ts`, `graphNodeHistory.ts` and
// `graphPredictions.ts`.

public struct GraphAttention: Equatable, Identifiable, Sendable {
    public enum Kind: String, Sendable { case reply, review, recovering }
    public var assignmentID: String
    public var taskID: String?
    public var kind: Kind
    public var label: String
    public var id: String { assignmentID }
}

public struct GraphProjection: Equatable, Sendable {
    /// Accepted alignment per goal id (root goal and milestones); nil means "scored, unknown".
    public var impacts: [String: Double?]
    /// Projected delta per goal id from the plan of the execution.
    public var planned: [String: Double]
    public var score: Double?
    public var evaluated: Bool
    public var executionResultID: String?
    public var resultID: String?
    public var reason: String
    public var evidenceIDs: [String]

    /// Expected and observed alignment for one goal or milestone.
    public func linkScores(goalID: String, kind: String) -> (expected: Double?, observed: Double?) {
        let observed: Double? = impacts.keys.contains(goalID) ? impacts[goalID]! : kind == "goal" ? score : nil
        return (planned[goalID], observed)
    }
}

public struct GraphHistoryEntry: Equatable, Identifiable, Sendable {
    public var id: String
    public var at: Double
    public var title: String
    public var detail: String?
    public var taskID: String?
    public var child: GraphNode?
}

public struct GraphRankedPlan: Equatable, Identifiable, Sendable {
    public var edge: GraphEdge
    public var source: GraphNode
    public var work: GraphAssignment?
    public var pending: Bool
    public var id: String { edge.id }
}

public struct GraphExecutionGrade: Equatable, Sendable {
    public var agentID: String
    public var localScore: Double?
    public var reason: String?
}

public extension GraphSnapshot {
    // MARK: graphAttention.ts

    /// Resolve attention through assignment/attempt identity, including result nodes and repairs.
    func attention() -> (nodes: [String: [GraphAttention]], edges: [String: [GraphAttention]]) {
        var nodeItems: [String: [GraphAttention]] = [:], edgeItems: [String: [GraphAttention]] = [:]
        func add(_ map: inout [String: [GraphAttention]], _ id: String?, _ item: GraphAttention) {
            guard let id, !(map[id]?.contains { $0.assignmentID == item.assignmentID } ?? false) else { return }
            map[id, default: []].append(item)
        }
        func recovering(_ a: GraphAssignment) -> Bool { ["reconciling", "restoring"].contains(a.status) }
        for a in assignments {
            // A restoring execution and the undo/reconcile child working on it are one recovery:
            // surface only the newest link of the chain.
            if recovering(a) && assignments.contains(where: { $0.parentID == a.id && recovering($0) }) { continue }
            let own = attempts.filter { $0.assignmentID == a.id }
            let latest = latestAttempt(for: a.id)
            let diagnostic = waiting?[a.id]
            let waitingInput = a.status == "running" && latest?.status == "running" && (latest?.taskStatus == "waiting_input" || latest?.tuiBlocked == true)
            let kind: GraphAttention.Kind? =
                (["blocked", "error"].contains(a.status) && (waiting == nil || diagnostic?.action == "reply")) || waitingInput ? .reply
                : a.status == "review" ? .review
                : recovering(a) ? .recovering : nil
            guard let kind else { continue }
            let parent = a.role == "repair" ? assignments.first { $0.id == a.parentID } : nil
            let replyTask = parent != nil && kind == .reply ? latestAttempt(for: parent!.id) : nil
            let item = GraphAttention(assignmentID: a.id, taskID: replyTask?.taskID ?? latest?.taskID, kind: kind,
                                      label: kind == .reply ? "Reply in inbox" : kind == .review ? "Review in inbox" : "View recovery in inbox")
            var linked: GraphAssignment? = a
            var seen = Set<String>()
            while let current = linked, current.nodeID == nil, current.edgeID == nil, let parentID = current.parentID, !seen.contains(current.id) {
                seen.insert(current.id)
                linked = assignments.first { $0.id == parentID }
            }
            let edge = edges.first { $0.id == linked?.edgeID }
            add(&nodeItems, linked?.nodeID ?? edge?.toID ?? nodes.first { $0.kind == "goal" }?.id, item)
            add(&edgeItems, linked?.edgeID, item)
            let ownResults = Set(results.filter { r in own.contains { $0.id == r.attemptID } }.map(\.id))
            for n in nodes where n.sourceResultID.map(ownResults.contains) ?? false { add(&nodeItems, n.id, item) }
        }
        return (nodeItems, edgeItems)
    }

    // MARK: graphProjection.ts

    /// Read accepted per-execution projections, never infer goal alignment from local quality.
    func goalProjection(_ nodeID: String) -> GraphProjection {
        let node = nodes.first { $0.id == nodeID }
        let byAttempt = Dictionary(attempts.map { ($0.id, $0.assignmentID) }, uniquingKeysWith: { first, _ in first })
        func assignmentOf(_ r: GraphResult) -> GraphAssignment? { originalAssignment(byAttempt[r.attemptID]) }
        func newest(_ a: GraphResult, _ b: GraphResult) -> Bool {
            let x = a.acceptedAt ?? a.createdAt, y = b.acceptedAt ?? b.createdAt
            return x != y ? x > y : a.id > b.id
        }
        let outcomes = results.filter { $0.status == "accepted" && ["execute", "undo"].contains(assignmentOf($0)?.role ?? "") }
        let incoming = Set(edges.filter { $0.toID == nodeID }.map(\.id))
        func targetsNode(_ a: GraphAssignment?) -> Bool { a?.nodeID == nodeID || (a?.edgeID.map(incoming.contains) ?? false) }
        var execution = outcomes.first { $0.id == node?.sourceResultID }
        if execution == nil { execution = outcomes.filter { targetsNode(assignmentOf($0)) }.sorted(by: newest).first }
        let projection = execution.flatMap { exec in
            results.filter { r in
                let a = assignmentOf(r)
                return r.status == "accepted" && a?.role == "project" && JSONValue.parse(a?.input)?["execution_result_id"]?.string == exec.id
            }.sorted(by: newest).first
        }
        let data = projection.flatMap { JSONValue.parse($0.parsed) }.flatMap { $0.object == nil ? nil : $0 }
        let score = data?["goal_score"]?.number.flatMap { $0.isFinite && $0 >= 0 && $0 <= 1 ? $0 : nil }
        var impacts: [String: Double?] = [:]
        for row in data?["goal_impacts"]?.array ?? [] {
            guard let goal = row["goal_id"]?.string else { continue }
            impacts.updateValue(row["actual"]?.number.flatMap { $0.isFinite ? $0 : nil }, forKey: goal)
        }
        var planned: [String: Double] = [:]
        // Once there is a result, compare it with the plan of that exact execution.
        let work = execution.flatMap(assignmentOf) ?? (execution == nil
            ? assignments.first { $0.role == "execute" && incoming.count == 1 && ($0.edgeID.map(incoming.contains) ?? false) } : nil)
        var plan: JSONValue? = work?.role == "execute" ? JSONValue.parse(work?.input)?["plan"] : nil
        if plan?.object == nil { plan = nil }
        if plan == nil, execution == nil, incoming.count == 1,
           let source = results.first(where: { $0.id == node?.sourceResultID }), let merge = assignmentOf(source), merge.role == "merge",
           let proposalID = JSONValue.parse(merge.input)?["proposal_id"]?.string,
           let proposal = proposals.first(where: { $0.id == proposalID }) {
            plan = JSONValue.parse(proposal.content).flatMap { $0.object == nil ? nil : $0 }
        }
        for entry in plan?["projected_impact"]?.array ?? [] {
            if let goal = entry["goal_id"]?.string, let delta = entry["delta"]?.number, delta.isFinite { planned[goal] = delta }
        }
        return GraphProjection(
            impacts: impacts, planned: planned, score: score, evaluated: projection != nil,
            executionResultID: execution?.id, resultID: projection?.id,
            reason: data?["reason"]?.string ?? "Goal alignment has not been evaluated for this state.",
            evidenceIDs: data?["evidence_ids"]?.array?.compactMap(\.string) ?? [])
    }

    // MARK: graphNodeHistory.ts

    func nodeHistory(_ node: GraphNode) -> [GraphHistoryEntry] {
        let source = results.first { $0.id == node.sourceResultID }
        let origin = source.flatMap { s in attempts.first { $0.id == s.attemptID } }
        let history = node.stateHistory ?? []
        let initial = history.first?.createdAt == node.createdAt ? history.first : nil
        var entries = [GraphHistoryEntry(id: "created", at: node.createdAt, title: initial.map { "Created · \($0.state)" } ?? "Created",
                                         detail: initial?.reason, taskID: origin?.taskID)]
        for (index, state) in history.enumerated() {
            if index == 0, initial != nil { continue }
            let previous = index > 0 ? history[index - 1].state : nil
            entries.append(.init(id: "state-\(GraphKit.number(state.id))", at: state.createdAt,
                                 title: previous.map { "\($0) → \(state.state)" } ?? state.state, detail: state.reason))
        }
        let work = assignments.filter { a in
            if a.nodeID == node.id { return true }
            // Reviews target the planned node, but evaluate the resulting observation.
            guard let source, a.role == "grade" || a.role == "project" else { return false }
            return JSONValue.parse(a.input)?["execution_result_id"]?.string == source.id
        }
        let roles = Dictionary(work.map { ($0.id, $0.role) }, uniquingKeysWith: { first, _ in first })
        let own = attempts.filter { roles[$0.assignmentID] != nil }
        for a in work { entries.append(.init(id: a.id, at: a.createdAt, title: "Queued · \(a.role)")) }
        for a in own {
            let role = roles[a.assignmentID]!
            entries.append(.init(id: a.id, at: a.createdAt, title: "Dispatched · \(role)", taskID: a.taskID))
            if let completed = a.completedAt {
                entries.append(.init(id: "finished-\(a.id)", at: completed, title: "Attempt finished · \(role)", detail: a.status, taskID: a.taskID))
            }
        }
        for result in results {
            guard let attempt = own.first(where: { $0.id == result.attemptID }) else { continue }
            let role = roles[attempt.assignmentID]!
            entries.append(.init(id: result.id, at: result.createdAt, title: "Result received · \(role)", detail: result.validationError, taskID: attempt.taskID))
            if let accepted = result.acceptedAt {
                let data = JSONValue.parse(result.parsed)
                let reason = data?["reason"]?.string.flatMap { $0.isEmpty ? nil : $0 }
                entries.append(.init(id: "accepted-\(result.id)", at: accepted, title: "Result accepted · \(role)",
                                     detail: reason ?? data?["title"]?.string, taskID: attempt.taskID))
            }
        }
        for child in nodes where child.parentID == node.id {
            entries.append(.init(id: child.id, at: child.createdAt, title: "Derived node created", child: child))
        }
        // Stable: equal times keep the order they were recorded in.
        return entries.enumerated().sorted { $0.element.at != $1.element.at ? $0.element.at < $1.element.at : $0.offset < $1.offset }.map(\.element)
    }

    // MARK: graphPredictions.ts

    func rankedPlans(observations: Set<String>) -> [GraphRankedPlan] {
        let sources = Dictionary(nodes.filter { $0.kind == "observed" || ($0.sourceResultID.map(observations.contains) ?? false) }.map { ($0.id, $0) },
                                 uniquingKeysWith: { first, _ in first })
        var executions: [String: GraphAssignment] = [:]
        // A pending run represents the next execution. Otherwise show the latest recorded run.
        let byRecency = assignments.filter { $0.role == "execute" }.sorted { a, b in
            let pa = a.status == "pending", pb = b.status == "pending"
            if pa != pb { return pa }
            if a.createdAt != b.createdAt { return a.createdAt > b.createdAt }
            return a.id > b.id
        }
        for work in byRecency { if let edge = work.edgeID, executions[edge] == nil { executions[edge] = work } }
        return edges.compactMap { edge -> GraphRankedPlan? in
            guard let source = sources[edge.fromID] else { return nil }
            let work = executions[edge.id]
            return GraphRankedPlan(edge: edge, source: source, work: work, pending: work?.status == "pending" && source.state == "active")
        }.sorted { a, b in
            let x = a.edge.expectedScore ?? -1, y = b.edge.expectedScore ?? -1
            return x != y ? x > y : a.edge.id < b.edge.id
        }
    }

    /// The accepted local grade for this execution, including format repairs and regrades.
    func executionGrade(_ work: GraphAssignment?) -> GraphExecutionGrade? {
        guard let work else { return nil }
        let byID = Dictionary(attempts.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let executionResults = Set(results.filter { originalAssignment(byID[$0.attemptID]?.assignmentID)?.id == work.id }.map(\.id))
        let grades = results.compactMap { result -> (result: GraphResult, agent: String)? in
            guard result.status == "accepted", let attempt = byID[result.attemptID],
                  let assignment = originalAssignment(attempt.assignmentID), assignment.role == "grade",
                  let execution = JSONValue.parse(assignment.input)?["execution_result_id"]?.string, executionResults.contains(execution)
            else { return nil }
            return (result, attempt.agentID)
        }
        guard let latest = grades.min(by: { a, b in
            let x = a.result.acceptedAt ?? a.result.createdAt, y = b.result.acceptedAt ?? b.result.createdAt
            return x != y ? x > y : a.result.id > b.result.id
        }) else { return nil }
        let data = JSONValue.parse(latest.result.parsed)
        return GraphExecutionGrade(agentID: latest.agent, localScore: data?["local_score"]?.number, reason: data?["reason"]?.string)
    }
}
