import SwiftUI
import TaskSquadPortal
import TaskSquadDesign

/// The graph panel at the top of a graph inbox task (`GraphInboxPanel.tsx`): the step's
/// phase, status notes, and exact-output review with Accept / Reject. Recovery replies
/// go through the thread's regular composer.
struct CustomerGraphInbox: View {
    @ObservedObject var model: CustomerWorkspaceModel
    let taskID: String
    let context: GraphInboxContext
    @State private var graph: GraphSnapshot?
    @State private var error: String?
    @State private var busy = false
    @State private var notice: WorkspaceOperation.GraphVerdict?

    init(model: CustomerWorkspaceModel, taskID: String, context: GraphInboxContext, graph: GraphSnapshot? = nil) {
        self.model = model; self.taskID = taskID; self.context = context
        _graph = State(initialValue: graph)
    }

    private var reviews: [GraphResult] {
        guard let graph else { return [] }
        let attempts = Set(graph.attempts.filter { $0.taskID == taskID }.map(\.id))
        return graph.results.filter { $0.status == "review" && attempts.contains($0.attemptID) }
    }

    var body: some View {
        let attention = context.latest && (!reviews.isEmpty || context.canReply || ["review", "blocked", "error"].contains(context.status))
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                GraphPhaseBadge(role: context.role)
                Text("Graph task · \(context.role)").fontWeight(.semibold)
                Spacer()
                Button("Open Graph") { model.openGraph(context.graphID) }.buttonStyle(.link)
            }
            if context.canReply {
                Text("This \(context.role) step is blocked — either the agent asked for input or a result was rejected. Reply in this thread to request a checked continuation.")
            }
            if !context.canManage, ["blocked", "error"].contains(context.status) { Text("An owner or maintainer must reply to continue this task.") }
            if context.status == "continuation" {
                Text("Reply received. A continuation is checking the checkpoint; follow-up work appears as a new inbox task.")
            }
            if !context.latest { Text("This is an earlier attempt. Continue the conversation in the latest inbox task.").foregroundStyle(.secondary) }
            ForEach(reviews) { result in review(result) }
            if let notice, error == nil {
                Text(notice == .accept ? "Accepted. The graph applies this result and moves to the next step."
                     : "Rejected. This step is blocked; reply in this thread to continue it.")
                    .foregroundStyle(notice == .accept ? Theme.green : Theme.amber)
            }
            if let error { Text(error).foregroundStyle(Theme.destructive).textSelection(.enabled) }
        }
        .font(Theme.callout).fixedSize(horizontal: false, vertical: true)
        .padding(14)
        .background(attention ? Theme.amber.opacity(0.05) : Theme.card, in: RoundedRectangle(cornerRadius: Theme.radius))
        .overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(attention ? Theme.amber.opacity(0.3) : Theme.border))
        .accessibilityElement(children: .contain).accessibilityLabel("Graph inbox task")
        .task(id: taskID + context.graphID) {
            if graph?.id != context.graphID { graph = nil }
            error = nil; notice = nil
            // Same cadence as the workspace poll: 2 s on Pro, 5 s otherwise.
            while !Task.isCancelled {
                await load()
                try? await Task.sleep(for: .seconds(model.isPro ? 2 : 5))
            }
        }
    }

    private func review(_ result: GraphResult) -> some View {
        let attempt = graph?.attempts.first { $0.id == result.attemptID }
        let assignment = graph?.assignments.first { $0.id == attempt?.assignmentID }
        let input = JSONValue.parse(assignment?.input)
        let summary = GraphKit.summarizeResult(role: context.role, raw: result.parsed ?? result.raw,
                                               operation: input?["operation"]?.string, context: GraphSummaryContext(input: input))
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) { GraphPhaseBadge(role: context.role); Text("Review \(context.role) result").fontWeight(.medium) }
            if let summary {
                Text(summary.headline)
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 3) {
                    ForEach(Array(summary.rows.enumerated()), id: \.offset) { _, row in
                        GridRow { Text(row.label).foregroundStyle(.secondary); Text(row.value).textSelection(.enabled) }
                    }
                }.font(Theme.caption)
                Text(summary.consequence).font(Theme.caption).foregroundStyle(.secondary)
            }
            DisclosureGroup("Exact result to review (raw)") {
                ScrollView { Text(result.parsed ?? result.raw).font(Theme.monoSmall).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                    .frame(maxHeight: 240)
            }.font(Theme.caption)
            if context.canManage {
                HStack {
                    Button("Accept Result") { Task { await verdict(result, .accept) } }.buttonStyle(.borderedProminent)
                    Button("Reject Result") { Task { await verdict(result, .reject) } }
                }.disabled(busy || graph == nil)
            } else {
                Text("An owner or maintainer must review this result.").font(Theme.caption)
            }
        }
    }

    private func load() async {
        do {
            let next = GraphSnapshot(try await model.workspace.api.request(WorkspaceOperation.graphsPath(project: context.teamID) + [context.graphID]))
            if next != graph { graph = next }
        } catch where !isCancellation(error) { self.error = GraphKit.errorText(error) } catch {}
    }

    private func verdict(_ result: GraphResult, _ verdict: WorkspaceOperation.GraphVerdict) async {
        guard let graph, !busy else { return }
        busy = true; error = nil
        defer { busy = false }
        guard await model.perform(.reviewGraphResult(project: context.teamID, graph: context.graphID, result: result, configVersion: graph.configVersion, verdict)) != nil else {
            error = model.error.map(GraphKit.errorText(message:)); model.error = nil; return
        }
        await load()
        notice = verdict
        await model.refresh()
    }
}
