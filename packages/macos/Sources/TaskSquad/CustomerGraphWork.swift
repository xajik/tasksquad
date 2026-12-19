import SwiftUI
import TaskSquadPortal
import TaskSquadDesign

/// The owner's work queue (reviews, replies, recovery) on Inbox, or the activity log and
/// scheduled jobs on Activity (`GraphWorkSection.tsx`, `GraphMaintenance.tsx`).
struct CustomerGraphWork: View {
    @ObservedObject var model: CustomerWorkspaceModel
    @ObservedObject var ui: WorkspaceUI
    @ObservedObject var graphs: GraphStore
    let graph: GraphSnapshot
    let activity: Bool
    let since: Double

    private static let planning: Set<String> = ["decompose", "plan", "merge"]

    var body: some View {
        GraphSectionBox(id: "work", title: activity ? "Activity log" : "Work queue", help: "section_work") {
            if activity {
                VStack(alignment: .leading, spacing: 12) { maintenance; events }
            } else { queue }
        }
    }

    // MARK: Work queue

    private func weight(_ a: GraphAssignment) -> Double { graph.scheduler?.candidates.first { $0.assignmentID == a.id }?.weight ?? a.priority }

    private var work: [GraphAssignment] {
        graph.assignments
            .filter { GraphKit.workRank($0.status) < 4 }
            .filter { a in a.status != "continuation" || !graph.assignments.contains { $0.parentID == a.id } }
            .enumerated()
            .sorted { l, r in
                let a = l.element, b = r.element
                if GraphKit.workRank(a.status) != GraphKit.workRank(b.status) { return GraphKit.workRank(a.status) < GraphKit.workRank(b.status) }
                if weight(a) != weight(b) { return weight(a) > weight(b) }
                return l.offset < r.offset
            }.map(\.element)
    }

    private var blocked: Bool {
        graph.assignments.contains { $0.role != "repair" && ["blocked", "error", "reconciling"].contains($0.status) }
    }

    private var queue: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(work) { a in row(a); Divider() }
            if model.isMaintainer, blocked {
                Button("Dismiss Out-of-Date Steps") { run(.dismissGraphSteps(project: graphs.project, graph: graph.id)) }
                    .help("Cancels blocked steps whose result went out of date, and repair errors. Steps that may hold approvals or side effects are kept.")
                    .disabled(graphs.busy).padding(.top, 10)
            }
            Text("Grading follows durable completion intake. Failed reviews wait for recovery while independent work continues. Dispatch also checks agent availability, role isolation and budgets.")
                .font(Theme.caption).foregroundStyle(.secondary).padding(.top, 10).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func row(_ a: GraphAssignment) -> some View {
        let waiting = graph.waiting?[a.id]
        let reviewBlocked = graph.grading.contains { $0.assignmentID == a.id && $0.status == "blocked" }
        let failed = ["blocked", "error"].contains(a.status)
        return HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    if GraphKit.needsOwner(waiting?.action) {
                        Text(waiting?.action == "review" ? "Review result" : waiting?.hasRequest == false ? "Blocked — no approval requested" : "Needs your approval or input")
                            .font(Theme.caption.weight(.semibold)).foregroundStyle(Theme.amber)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Theme.amber.opacity(0.1), in: RoundedRectangle(cornerRadius: 4))
                    }
                    GraphPhaseBadge(role: a.role)
                    Text("\(a.role) · \(a.status) · priority \(String(format: "%.3f", weight(a))) · \(GraphKit.number(a.attemptCount)) attempts")
                }
                if let title = waiting?.requestTitle { Text(title).fontWeight(.semibold) }
                if let waiting { Text(waiting.message).font(Theme.caption).foregroundStyle(.secondary).textSelection(.enabled) }
            }.frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 8) {
                if let attempt = graph.latestAttempt(for: a.id) {
                    Button(waiting?.action == "reply" ? "Answer in Inbox" : waiting?.action == "review" ? "Review in Inbox" : "Open Inbox Task") { model.openTask(attempt.taskID) }
                        .buttonStyle(.link)
                }
                if model.isMaintainer, reviewBlocked {
                    Button("Retry Review") { run(.graphAssignment(project: graphs.project, graph: graph.id, assignment: a.id, .retryReview)) }
                        .help("Runs a fresh review with a new retry allowance. Previous attempts and evidence are preserved.")
                    Button("Cancel Review…") {
                        confirm("Cancel this review?", "The review is cancelled without a passing grade. The execution result stays ungraded and its evidence unverified; independent work continues. You can regrade it later.",
                                "Cancel Review", .graphAssignment(project: graphs.project, graph: graph.id, assignment: a.id, .cancelReview))
                    }.help("Cancels this review without recording a passing grade or changing the execution evidence.")
                }
                if model.isMaintainer, Self.planning.contains(a.role), failed {
                    Button("Fail & Retry") { run(.graphAssignment(project: graphs.project, graph: graph.id, assignment: a.id, .fail)) }
                        .help("Marks this planning step as failed, cancels it and queues a fresh attempt. Safe: planning steps have no side effects.")
                }
                if model.isMaintainer, a.role != "repair", !Self.planning.contains(a.role), !reviewBlocked, failed {
                    Button("Abandon…") {
                        confirm("Abandon this step?", "It is not retried, its follow-ups are cancelled and its path is deactivated. Anything the agent may have changed stays unverified.",
                                "Abandon", .graphAssignment(project: graphs.project, graph: graph.id, assignment: a.id, .abandon))
                    }.help("Gives up on this step: cancels it and its follow-ups, deactivates its path and lets the graph move on to other candidates.")
                }
            }.disabled(graphs.busy).controlSize(.small)
        }
        .font(Theme.callout).padding(.vertical, 8)
    }

    private func run(_ operation: WorkspaceOperation) { Task { await graphs.command(operation) } }

    private func confirm(_ title: String, _ message: String, _ action: String, _ operation: WorkspaceOperation) {
        ui.confirmation = CustomerConfirmation(title: title, message: message, action: action) { [graphs] in
            await graphs.command(operation)
        }
    }

    // MARK: Activity

    @ViewBuilder private var maintenance: some View {
        let jobs = (graph.maintenance ?? []).sorted {
            (GraphKit.maintenanceOrder.firstIndex(of: $0.kind) ?? -1) < (GraphKit.maintenanceOrder.firstIndex(of: $1.kind) ?? -1)
        }
        if !jobs.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text("Scheduled jobs").fontWeight(.medium)
                ForEach(jobs) { job in
                    let meta = GraphKit.maintenanceJob(job.kind)
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(meta.title).fontWeight(.medium).help(meta.what)
                            Text((job.lastRunAt.map { "Last run \(GraphKit.stamp($0)) (\(job.lastTrigger == "manual" ? "manual" : "scheduled")) · " } ?? "")
                                 + GraphKit.maintenanceOutcome(job.lastOutcome) + " · Next " + (job.nextAt > 0 ? GraphKit.stamp(job.nextAt) : "now"))
                                .font(Theme.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if model.isMaintainer {
                            Button("Run Now") { run(.runGraphMaintenance(project: graphs.project, graph: graph.id, kind: job.kind)) }
                                .help("Run “\(meta.title)” now instead of waiting for the schedule.")
                                .controlSize(.small).disabled(graphs.busy)
                        }
                    }.padding(.vertical, 4)
                    Divider()
                }
            }
            .font(Theme.callout).padding(10)
            .overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(Theme.border))
            .accessibilityElement(children: .contain).accessibilityLabel("Scheduled jobs")
        }
    }

    private var events: some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(graph.events.filter { since == 0 || $0.createdAt >= since }) { e in
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 12) {
                        Text(GraphKit.stamp(e.createdAt)).foregroundStyle(.secondary)
                        Text(e.kind.replacingOccurrences(of: "_", with: " "))
                    }
                    DisclosureGroup("Event #\(GraphKit.number(e.sequence))") {
                        Text(GraphKit.pretty(e.data)).font(Theme.monoSmall).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }.font(Theme.caption)
                }.font(Theme.callout).padding(.vertical, 8)
                Divider()
            }
        }
    }
}
