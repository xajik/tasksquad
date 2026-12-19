import Charts
import SwiftUI
import TaskSquadPortal
import TaskSquadDesign

// The dashboard tabs other than Home, Inbox and Activity
// (`GraphDashboardPanels.tsx`, `GraphPredictionTree.tsx` and the Statistics part of `Graphs.tsx`).

private func date(_ ms: Double) -> String { GraphKit.date(ms).formatted(date: .abbreviated, time: .shortened) }

/// A link to the latest inbox task of an assignment.
private struct TaskLink: View {
    let graph: GraphSnapshot, assignment: GraphAssignment
    let open: (String) -> Void
    var body: some View {
        if let attempt = graph.latestAttempt(for: assignment.id) { Button("Open Task") { open(attempt.taskID) }.buttonStyle(.link) }
    }
}

// MARK: Candidates

struct GraphCandidatesPanel: View {
    let graph: GraphSnapshot
    let inspect: (String) -> Void
    let openTask: (String) -> Void
    @State private var selected: String?
    @State private var filter = ""

    var body: some View {
        if let data = graph.scheduler { content(data) }
        else { GraphPanel("Live candidate weights") { GraphEmpty("Scheduler telemetry is unavailable. Refresh after the API update.") } }
    }

    @ViewBuilder private func content(_ data: GraphScheduler) -> some View {
        let byID = Dictionary(graph.assignments.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let weights = Dictionary(data.candidates.map { ($0.assignmentID, $0) }, uniquingKeysWith: { a, _ in a })
        let heap = data.heap.compactMap { byID[$0] }
        let candidate = selected.flatMap { byID[$0] } ?? heap.first
        let running = Set(graph.attempts.filter { GraphKit.isActiveAttempt($0.status) }.map(\.assignmentID))
        let cellWeight = { (a: GraphAssignment) in weights[a.id]?.weight ?? a.priority }
        var seen = Set<String>()
        let cells = (heap.map(\.id) + running.sorted()).filter { seen.insert($0).inserted }.compactMap { byID[$0] }
            .sorted { cellWeight($0) != cellWeight($1) ? cellWeight($0) > cellWeight($1) : GraphLayout.localeLess($0.id, $1.id) }
        let maxWeight = max(0.0001, cells.map(cellWeight).max() ?? 0)
        let minWeight = min(maxWeight, cells.map(cellWeight).min() ?? maxWeight)
        let heat = { (w: Double) in maxWeight == minWeight ? 1 : (w - minWeight) / (maxWeight - minWeight) }
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                GraphMetricTile(label: "Execution candidates", value: "\(heap.count)", detail: "Available by time; eligibility still applies")
                GraphMetricTile(label: "Highest weight", value: heap.first.map { GraphKit.score(weights[$0.id]?.weight) } ?? "—")
                GraphMetricTile(label: "Next heap selection", value: data.nextSelection == "lowest" ? "Explore" : "Highest", detail: "Every fifth allocation samples the lowest weight")
                GraphMetricTile(label: "Serial reviews ahead", value: "\(data.serialQueue.count)", detail: "Control work runs before execution candidates")
            }.fixedSize(horizontal: false, vertical: true)
            HStack(alignment: .top, spacing: 16) {
                GraphPanel("Candidate heatmap", description: "Work valued most to run next, hottest first, including what is running now. Select a cell to inspect its evidence and dispatch gate.") {
                    if cells.isEmpty { GraphEmpty("No candidates are waiting or running right now.") }
                    else {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 8)], spacing: 8) {
                            ForEach(Array(cells.prefix(60).enumerated()), id: \.element.id) { index, a in
                                cell(a, index: index, weight: cellWeight(a), heat: heat(cellWeight(a)), running: running.contains(a.id), selected: candidate?.id == a.id)
                            }
                        }
                        HStack(spacing: 6) {
                            Text("Cooler")
                            LinearGradient(colors: [Theme.amber.opacity(0.04), Theme.amber.opacity(0.24)], startPoint: .leading, endPoint: .trailing).frame(width: 96, height: 8).clipShape(Capsule())
                            Text("Hotter (higher weight)")
                            Circle().fill(Theme.green).frame(width: 8, height: 8).padding(.leading, 10)
                            Text("Running now")
                        }.font(.system(size: 10)).foregroundStyle(.secondary).padding(.top, 10)
                        if cells.count > 60 {
                            Text("Showing the hottest 60 of \(cells.count). All candidates appear in the weight list below.").font(Theme.caption).foregroundStyle(.secondary).padding(.top, 6)
                        }
                    }
                }
                GraphPanel("Weight inspector", description: "Heuristic priority, not a probability of success.") {
                    inspector(candidate, details: candidate.flatMap { weights[$0.id] })
                }.frame(width: 320)
            }
            GraphPanel("Candidate weights and dispatch gates", description: "Includes delayed candidates outside the heap. A high weight does not override permissions, recovery, agent availability, or budgets.") {
                VStack(alignment: .leading, spacing: 8) {
                    TextField("Filter candidates…", text: $filter).textFieldStyle(.roundedBorder).frame(maxWidth: 320).accessibilityLabel("Filter candidates")
                    let rows = data.candidates
                        .sorted { $0.weight != $1.weight ? $0.weight > $1.weight : GraphLayout.localeLess($0.assignmentID, $1.assignmentID) }
                        .compactMap { c in byID[c.assignmentID].map { (c, $0) } }
                        .filter { filter.isEmpty || "\(graph.assignmentTitle($0.1)) \($0.1.role)".localizedCaseInsensitiveContains(filter) }
                    Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
                        GridRow { Text("Candidate"); Text("Weight"); Text("Local / goal"); Text("Dispatch gate") }.font(Theme.caption).foregroundStyle(.secondary)
                        ForEach(rows, id: \.1.id) { c, a in
                            Divider()
                            GridRow(alignment: .top) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Button(graph.assignmentTitle(a)) { selected = a.id }.buttonStyle(.plain).fontWeight(.medium)
                                    HStack(spacing: 4) { GraphPhaseBadge(role: a.role); Text("\(a.role) · \(String(a.id.suffix(8)))") }.font(Theme.caption).foregroundStyle(.secondary)
                                }
                                Text(GraphKit.score(c.weight)).monospacedDigit()
                                Text("\(GraphKit.score(c.localScore)) / \(GraphKit.score(c.goalScore))").monospacedDigit()
                                Text(graph.waiting?[a.id]?.message ?? "No diagnostic").foregroundStyle(.secondary).frame(maxWidth: 360, alignment: .leading)
                            }
                        }
                    }.font(Theme.callout)
                    if data.candidates.isEmpty { GraphEmpty("No pending candidates.") }
                }
            }
        }
    }

    private func cell(_ a: GraphAssignment, index: Int, weight: Double, heat: Double, running: Bool, selected isSelected: Bool) -> some View {
        Button { selected = a.id } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(GraphKit.score(weight)).font(.system(size: 15, weight: .semibold).monospacedDigit())
                    Spacer()
                    Text("#\(index + 1)").font(.system(size: 10)).foregroundStyle(.secondary)
                }
                Text(graph.assignmentTitle(a)).font(Theme.caption.weight(.medium)).lineLimit(1)
                if running { Text("● Running now").font(.system(size: 10)).foregroundStyle(Theme.green) }
                else { HStack(spacing: 4) { GraphPhaseBadge(role: a.role); Text(a.role).font(.system(size: 10)) }.lineLimit(1) }
            }
            .padding(8).frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.amber.opacity(0.04 + 0.2 * heat), in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(isSelected ? Theme.tint : running ? Theme.green : Theme.border, lineWidth: isSelected ? 2 : 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("\(graph.assignmentTitle(a)) · \(running ? "Running now" : graph.waiting?[a.id]?.message ?? "Eligibility pending")")
        .accessibilityLabel("\(graph.assignmentTitle(a)), weight \(GraphKit.score(weight))\(running ? ", running now" : "")")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    @ViewBuilder private func inspector(_ candidate: GraphAssignment?, details: GraphScheduler.Candidate?) -> some View {
        if let candidate {
            VStack(alignment: .leading, spacing: 10) {
                Text(graph.assignmentTitle(candidate)).fontWeight(.medium)
                Text(candidate.id).font(Theme.caption).foregroundStyle(.secondary).textSelection(.enabled)
                if let details {
                    Text(GraphKit.score(details.weight)).font(.largeTitle.weight(.semibold).monospacedDigit())
                    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                        GridRow { Text("Expected quality"); Text(GraphKit.score(graph.edges.first { $0.id == candidate.edgeID }?.expectedScore)) }
                        GridRow { Text("Observed quality"); Text(GraphKit.score(details.localScore)) }
                        GridRow { Text("Goal alignment"); Text(GraphKit.score(details.goalScore)) }
                        GridRow { Text("Evidence visits"); Text(GraphKit.number(details.evidenceCount)) }
                        GridRow { Text("Latest evaluation"); Text(details.observedAt.map(date) ?? "None") }
                    }
                    Text(graph.waiting?[candidate.id]?.message ?? "Waiting for dispatch diagnostics.")
                        .padding(10).frame(maxWidth: .infinity, alignment: .leading).background(Theme.muted, in: RoundedRectangle(cornerRadius: 6))
                    Text("Weight = 60% quality + 20% uncertainty + 10% freshness + 10% recovery. Quality combines observed local and goal scores; absent scores use a neutral prior.")
                        .font(Theme.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("Running now — no longer competing for dispatch, so it has no live weight.")
                        .padding(10).frame(maxWidth: .infinity, alignment: .leading).background(Theme.muted, in: RoundedRectangle(cornerRadius: 6))
                }
                HStack {
                    if let node = candidate.nodeID { Button("Inspect on Graph") { inspect(node) } }
                    TaskLink(graph: graph, assignment: candidate, open: openTask)
                }
            }.font(Theme.callout)
        } else { GraphEmpty("Select a candidate.") }
    }
}

// MARK: Goals

struct GraphGoalsPanel: View {
    @ObservedObject var model: CustomerWorkspaceModel
    let graph: GraphSnapshot
    let observations: Set<String>
    let now: Double
    let inspect: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            GraphPredictionTree(model: model, graph: graph, observations: observations, inspect: inspect)
            HStack(alignment: .top, spacing: 16) {
                GraphPanel("Goal state", description: "\(graph.rule.op == "AND" ? "All" : "Any") of these predicates must be verified in \(graph.rule.scope).") {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(graph.rule.predicates, id: \.self) { predicate in
                            let state = graph.predicateState(predicate, now: now)
                            HStack(alignment: .top, spacing: 10) {
                                Image(systemName: "checkmark.circle").foregroundStyle(state == "Verified" ? Theme.green : .secondary)
                                Text(predicate).frame(maxWidth: .infinity, alignment: .leading)
                                Badge(state, variant: .outline)
                            }.padding(.vertical, 8)
                            Divider()
                        }
                    }.font(Theme.callout)
                }
                GraphPanel("Observed goal alignment", description: "Independent projections from accepted execution results. These scores are not sales forecasts or goal verification.") {
                    let projections = graph.nodes
                        .filter { $0.state == "active" && $0.sourceResultID.map(observations.contains) == true }
                        .map { ($0, graph.goalProjection($0.id)) }.filter { $0.1.evaluated }
                    if projections.isEmpty { GraphEmpty("No accepted goal projections yet.") }
                    else {
                        VStack(alignment: .leading, spacing: 12) {
                            ForEach(projections, id: \.0.id) { node, projection in
                                VStack(alignment: .leading, spacing: 6) {
                                    HStack(alignment: .top) {
                                        Button(node.title) { inspect(node.id) }.buttonStyle(.plain).fontWeight(.medium)
                                        Spacer()
                                        Text(GraphKit.score(projection.score)).font(Theme.monoSmall)
                                    }
                                    ProgressView(value: min(1, max(0, projection.score ?? 0))).tint(.blue)
                                    Text(projection.reason).foregroundStyle(.secondary)
                                }
                                Divider()
                            }
                        }.font(Theme.callout)
                    }
                }
            }
        }
    }
}

/// Plans from observed states, highest predicted quality first, laid out as a binary tree
/// three levels deep; "View branches" re-roots it on a deeper plan.
struct GraphPredictionTree: View {
    @ObservedObject var model: CustomerWorkspaceModel
    let graph: GraphSnapshot
    let observations: Set<String>
    let inspect: (String) -> Void
    @State private var scope: String?
    @State private var branch: String?
    @State private var open: GraphRankedPlan?

    var body: some View {
        let plans = graph.rankedPlans(observations: observations)
        let pending = plans.filter(\.pending)
        let current = scope ?? (pending.isEmpty ? "all" : "pending")
        let visible = current == "pending" ? pending : plans
        let root = max(0, visible.firstIndex { $0.edge.id == branch } ?? 0)
        GraphPanel("Execution candidate tree", description: "Highest predicted quality first, ranked left to right at each level.") {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Picker("Plans shown in tree", selection: Binding(get: { current }, set: { scope = $0; branch = nil })) {
                        Text("Pending executions (\(pending.count))").tag("pending")
                        Text("All plans (\(plans.count))").tag("all")
                    }.fixedSize()
                    if root > 0 { Button { branch = nil } label: { Label("Back to Highest Score", systemImage: "arrow.turn.left.up") } }
                }
                if visible.isEmpty {
                    GraphEmpty(current == "pending" ? "No executions are pending from an active observed state." : "No plans from observed states yet.")
                } else {
                    VStack(spacing: 14) {
                        ForEach(0..<3, id: \.self) { depth in
                            let first = Self.levelStart(root, depth: depth)
                            let indices = (0..<(1 << depth)).map { first + $0 }.filter { $0 < visible.count }
                            if !indices.isEmpty {
                                HStack(alignment: .top, spacing: 10) {
                                    ForEach(indices, id: \.self) { index in node(visible[index], index: index, depth: depth, hasChildren: 2 * index + 1 < visible.count) }
                                }
                            }
                        }
                    }.frame(maxWidth: .infinity)
                }
            }
        }
        .sheet(item: $open) { plan in PlanDetails(model: model, graph: graph, plan: plan) { inspect($0); open = nil } }
    }

    /// The first index of `depth` levels below `root` in a heap-ordered array.
    static func levelStart(_ root: Int, depth: Int) -> Int { (0..<depth).reduce(root) { i, _ in 2 * i + 1 } }

    private func node(_ plan: GraphRankedPlan, index: Int, depth: Int, hasChildren: Bool) -> some View {
        let red = Int(log2(Double(index + 1))) % 2 == 1
        return VStack(spacing: 4) {
            Button { open = plan } label: {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Circle().fill(red ? Color(red: 0.75, green: 0.07, blue: 0.24) : Color(white: 0.05)).frame(width: 11, height: 11)
                        Text(plan.edge.expectedScore == nil ? "Unscored" : GraphKit.score(plan.edge.expectedScore)).font(Theme.callout.weight(.semibold).monospacedDigit())
                        Spacer()
                        Text("#\(index + 1)").font(Theme.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    Text(plan.edge.title).font(Theme.callout.weight(.medium)).lineLimit(2, reservesSpace: true)
                    Text(plan.source.title).font(Theme.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                .padding(10).frame(maxWidth: 260, alignment: .leading)
                .background(Theme.card, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.border))
                .contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel("Predicted quality \(GraphKit.score(plan.edge.expectedScore)), \(plan.edge.title)")
            if hasChildren && depth == 2 {
                Button { branch = plan.edge.id } label: { Label("View Branches", systemImage: "chevron.down") }
                    .buttonStyle(.link).font(Theme.caption).accessibilityLabel("View branches under \(plan.edge.title)")
            }
        }
    }
}

private struct PlanDetails: View {
    @ObservedObject var model: CustomerWorkspaceModel
    let graph: GraphSnapshot, plan: GraphRankedPlan
    let inspect: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        let grade = graph.executionGrade(plan.work)
        let agentID = grade.map(\.agentID).flatMap { $0.isEmpty ? nil : $0 } ?? graph.policy.grader
        let steps = JSONValue.parse(plan.edge.steps)?.array ?? []
        VStack(alignment: .leading, spacing: 12) {
            Text(plan.edge.title).font(Theme.headline)
            Text("Predicted quality \(GraphKit.score(plan.edge.expectedScore)) · \(plan.work?.status ?? "Unscheduled")").foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    section("Plan") {
                        if !plan.edge.description.isEmpty { Text(plan.edge.description) }
                        if !plan.edge.body.isEmpty, plan.edge.body != plan.edge.description { Text(plan.edge.body) }
                        ForEach(Array(steps.enumerated()), id: \.offset) { i, step in Text("\(i + 1). \(step.string ?? step.compactText)") }
                    }
                    section("Grader") {
                        Text("\(grade == nil ? "Configured grader" : "Graded by") · \(agentID.isEmpty ? "Unassigned" : model.agentName(agentID))")
                        Text(grade.map { "Observed quality · " + GraphKit.score($0.localScore) } ?? "No accepted grade yet.").foregroundStyle(.secondary)
                        if let reason = grade?.reason { Text(reason) }
                    }
                    section("Observed starting state") {
                        Text("\(plan.source.title) · \(plan.source.state)")
                        if !plan.source.description.isEmpty { Text(plan.source.description).foregroundStyle(.secondary) }
                        if !plan.source.body.isEmpty, plan.source.body != plan.source.description { Text(plan.source.body) }
                        if let work = plan.work, let gate = graph.waiting?[work.id] { Text(gate.message).foregroundStyle(.secondary) }
                    }
                }.textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Button("Inspect on Graph") { inspect(plan.edge.id) }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }.font(Theme.callout).padding(20).frame(width: 540, height: 520)
    }
    private func section<C: View>(_ title: String, @ViewBuilder content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 4) { Text(title).fontWeight(.semibold); content() }
    }
}

// MARK: Stale and deactivated

struct GraphStalePanel: View {
    let graph: GraphSnapshot
    let now: Double
    let openTask: (String) -> Void
    @State private var age: Double = 3_600_000

    var body: some View {
        let jobs = graph.staleJobs(now: now, waitingAge: age)
        let outdated = graph.results.filter { ["stale", "invalid", "rejected"].contains($0.status) }
        VStack(alignment: .leading, spacing: 16) {
            GraphPanel("Stale and unresolved jobs", description: "Overdue active attempts, expired candidates, timeouts, and work waiting longer than the selected threshold.") {
                VStack(alignment: .leading, spacing: 0) {
                    Picker("Waiting threshold", selection: $age) {
                        Text("15 minutes").tag(900_000.0); Text("1 hour").tag(3_600_000.0)
                        Text("6 hours").tag(21_600_000.0); Text("24 hours").tag(86_400_000.0)
                    }.fixedSize().padding(.bottom, 8)
                    ForEach(jobs) { job in
                        HStack(alignment: .top, spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(graph.assignmentTitle(job.assignment)).fontWeight(.medium)
                                HStack(spacing: 4) {
                                    GraphPhaseBadge(role: job.assignment.role)
                                    Text("\(job.assignment.role) · \(job.assignment.status) · age \(GraphKit.duration(job.age))" + (job.attempt.map { " · deadline " + date($0.deadline) } ?? ""))
                                }.foregroundStyle(.secondary)
                                Text(graph.waiting?[job.assignment.id]?.message ?? "Inspect the latest task and result before retrying.").foregroundStyle(.secondary)
                            }.frame(maxWidth: .infinity, alignment: .leading)
                            Badge(job.diagnosis, variant: .outline)
                            TaskLink(graph: graph, assignment: job.assignment, open: openTask)
                        }.padding(.vertical, 8)
                        Divider()
                    }
                    if jobs.isEmpty { GraphEmpty("No jobs match the current threshold.") }
                }.font(Theme.callout)
            }
            GraphPanel("Out-of-date and rejected results", description: "Historical results retained for diagnosis, including results later repaired. These do not all represent currently stuck jobs.") {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(outdated) { r in
                        DisclosureGroup {
                            VStack(alignment: .leading, spacing: 6) {
                                if let attempt = graph.attempts.first(where: { $0.id == r.attemptID }) { Button("Open Task") { openTask(attempt.taskID) }.buttonStyle(.link) }
                                Text(r.raw).font(Theme.monoSmall).textSelection(.enabled).lineLimit(40)
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        } label: {
                            Text("\(r.status) · \(date(r.createdAt)) · \(r.validationError ?? GraphKit.summarize(r.parsed ?? r.raw))").lineLimit(2)
                        }.padding(.vertical, 6)
                        Divider()
                    }
                    if outdated.isEmpty { GraphEmpty("No out-of-date results.") }
                }.font(Theme.callout)
            }
        }
    }
}

struct GraphDeactivatedPanel: View {
    let graph: GraphSnapshot
    let inspect: (String) -> Void
    var body: some View {
        let nodes = graph.nodes.filter { $0.state == "deactivated" }
        GraphPanel("Deactivated nodes", description: "Retired paths and their recorded reasons. History and evidence remain available for inspection.") {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(nodes) { n in
                    HStack(alignment: .top, spacing: 16) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(n.title).fontWeight(.medium)
                            Text("\(n.kind) · \(n.reason ?? "No reason recorded") · \(date(n.stateChangedAt ?? n.createdAt))").foregroundStyle(.secondary)
                            if !n.description.isEmpty { Text(n.description).foregroundStyle(.secondary) }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                        Button("Inspect Node") { inspect(n.id) }
                    }.padding(.vertical, 10)
                    Divider()
                }
                if nodes.isEmpty { GraphEmpty("No deactivated nodes.") }
            }.font(Theme.callout)
        }
    }
}

// MARK: Statistics

struct GraphStatisticsPanel: View {
    @ObservedObject var model: CustomerWorkspaceModel
    @ObservedObject var graphs: GraphStore
    let graph: GraphSnapshot
    let since: Double, now: Double
    @State private var nodeLimit = 20

    var body: some View {
        let stats = graph.executionStats(since: since, now: now)
        VStack(alignment: .leading, spacing: 16) {
            if let latest = graph.latestMessage {
                GraphSectionBox(id: "latest", title: "Latest message", help: "section_latest") {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("**\(latest.role)** · \(latest.status) · \(GraphKit.stamp(latest.at))")
                        Text(latest.text).foregroundStyle(.secondary).textSelection(.enabled)
                        if let task = latest.taskID { Button("Open Inbox Task") { model.openTask(task) }.buttonStyle(.link) }
                    }.font(Theme.callout).padding(10).frame(maxWidth: .infinity, alignment: .leading)
                        .background(Theme.muted.opacity(0.5), in: RoundedRectangle(cornerRadius: Theme.radius))
                }
            }
            report
            HStack(spacing: 12) {
                GraphMetricTile(label: "Finished attempts", value: "\(stats.finished.count)", detail: "All roles, including timeouts")
                GraphMetricTile(label: "Median duration", value: stats.median.map(GraphKit.duration) ?? "—")
                GraphMetricTile(label: "P95 duration", value: stats.p95.map(GraphKit.duration) ?? "—")
                GraphMetricTile(label: "Accepted results", value: stats.results > 0 ? "\(Int((Double(stats.accepted) / Double(stats.results) * 100).rounded()))%" : "—",
                                detail: "\(stats.accepted) of \(stats.results) received in this window")
            }.fixedSize(horizontal: false, vertical: true)
            GraphPanel("Attempt throughput", description: "Finished attempts by completion time. Timeouts are shown separately.") {
                Chart {
                    ForEach(Array(stats.buckets.enumerated()), id: \.offset) { _, b in
                        BarMark(x: .value("Time", GraphKit.date(b.at)), y: .value("Attempts", b.completed)).foregroundStyle(by: .value("Kind", "Finished"))
                        BarMark(x: .value("Time", GraphKit.date(b.at)), y: .value("Attempts", b.timeout)).foregroundStyle(by: .value("Kind", "Timeout"))
                    }
                }
                .chartForegroundStyleScale(["Finished": Color.blue, "Timeout": Theme.amber])
                .frame(height: 180)
                .accessibilityLabel("\(stats.finished.count) finished attempts including \(stats.timeouts) timeouts across 24 time buckets")
            }
            HStack(alignment: .top, spacing: 16) {
                GraphPanel("Work by role") {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(stats.roles.sorted { $0.finished > $1.finished }) { r in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(r.role); Spacer()
                                    Text("\(r.finished) finished · \(r.timeouts) timeouts · avg \(GraphKit.duration(r.finished > 0 ? r.duration / Double(r.finished) : 0))").monospacedDigit()
                                }
                                ProgressView(value: Double(r.finished) / Double(max(1, stats.finished.count))).tint(.blue)
                            }
                        }
                        if stats.roles.isEmpty { GraphEmpty("No finished attempts in this window.") }
                    }.font(Theme.callout)
                }
                GraphPanel("Execution outcomes", description: "Accepted execution results only. Step completion is separate from achieving the graph goal.") {
                    let outcomes = outcomes
                    Grid(horizontalSpacing: 12, verticalSpacing: 12) {
                        GridRow {
                            GraphMetricTile(label: "Complete", value: "\(outcomes.filter { $0 == "complete" }.count)")
                            GraphMetricTile(label: "Blocked", value: "\(outcomes.filter { $0 == "blocked" }.count)")
                        }
                        GridRow {
                            GraphMetricTile(label: "Failed", value: "\(outcomes.filter { $0 == "failed" }.count)")
                            GraphMetricTile(label: "Other / unknown", value: "\(outcomes.filter { !["complete", "blocked", "failed"].contains($0) }.count)")
                        }
                    }
                }
            }
            GraphPanel("Lifetime budget utilization", description: "Engine-declared cost units; this is not a cash-spend ledger. Budgets are lifetime totals, independent of the selected time window.") {
                HStack(alignment: .top, spacing: 20) {
                    budget("Attempts", graph.budgets.attempts, graph.policy.attemptBudget)
                    budget("Execution cost", graph.budgets.executionCost, graph.policy.costBudget)
                    budget("Recovery reserved", graph.budgets.recoveryReserved, graph.policy.recoveryBudget)
                }
            }
        }
    }

    private var outcomes: [String] {
        graph.results.filter { r in
            r.createdAt >= since && r.status == "accepted"
                && graph.effectiveRole(graph.attempts.first { $0.id == r.attemptID }?.assignmentID) == "execute"
        }.map { JSONValue.parse($0.parsed ?? "{}")?["outcome"]?.string ?? "unknown" }
    }

    private func budget(_ label: String, _ used: Double, _ limit: Double) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack { Text(label); Spacer(); Text("\(GraphKit.number(used)) / \(GraphKit.number(limit))").fontWeight(.semibold).monospacedDigit() }
            ProgressView(value: limit > 0 ? min(1, used / limit) : 0)
        }.font(Theme.callout).frame(maxWidth: .infinity)
    }

    private static func day(_ ms: Double) -> String { String(ISO8601DateFormatter().string(from: GraphKit.date(ms)).prefix(10)) }

    private var report: some View {
        let report = graph.dailyReport(now: now)
        let today = Self.day(now)
        let completed = graph.attempts.filter { $0.completedAt.map { Self.day($0) == today } == true }
        return GraphSectionBox(id: "report", title: "Daily report", help: "section_report") {
            VStack(alignment: .leading, spacing: 6) {
                Text(report.headline).fontWeight(.medium)
                ForEach(report.lines, id: \.self) { Text("• " + $0).foregroundStyle(.secondary) }
                DisclosureGroup("Details") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Today (\(today), UTC) · goal \(graph.goalVerification)")
                        Text("Completed attempts").fontWeight(.medium)
                        ForEach(completed) { t in
                            let a = graph.assignments.first { $0.id == t.assignmentID }
                            let r = graph.results.first { $0.attemptID == t.id }
                            HStack(spacing: 6) {
                                Button("\(a?.role ?? "") · \(t.status)") { model.openTask(t.taskID) }.buttonStyle(.link)
                                Text("· completed \(GraphKit.stamp(t.completedAt)) · \(r?.status ?? "grade pending") · accepted \(GraphKit.stamp(r?.acceptedAt))")
                                if model.isMaintainer, a?.role == "execute", let r, r.status == "accepted" {
                                    Button("Request Regrade") { Task { await graphs.command(.regradeGraphResult(project: graphs.project, graph: graph.id, executionResult: r.id)) } }
                                        .controlSize(.small).disabled(graphs.busy)
                                }
                            }
                        }
                        Text("Every node").fontWeight(.medium)
                        ForEach(graph.nodes.prefix(nodeLimit)) { n in
                            let updated = Self.day(max(n.createdAt, n.stateChangedAt ?? 0)) == today
                                || graph.events.contains { $0.entityID == n.id && Self.day($0.createdAt) == today }
                            Text("\(n.title) · \(n.state) · \(updated ? "updated today" : "unchanged today")")
                        }
                        if graph.nodes.count > nodeLimit {
                            Button("Show More (\(graph.nodes.count - nodeLimit) left)") { nodeLimit += 20 }.controlSize(.small)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(.top, 6)
                }.font(Theme.caption)
            }
            .font(Theme.callout).padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(Theme.border))
        }
    }
}
