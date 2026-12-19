import SwiftUI
import TaskSquadPortal
import TaskSquadDesign

/// The side panel for the selected node or action (`portal/src/components/GraphInspector.tsx`):
/// state, history, evidence, projection, tags and resources.
struct CustomerGraphInspector: View {
    @ObservedObject var model: CustomerWorkspaceModel
    @ObservedObject var ui: WorkspaceUI
    @ObservedObject var graphs: GraphStore
    let graph: GraphSnapshot
    let observations: Set<String>
    let attention: [GraphAttention]
    let projection: GraphProjection?
    @Binding var selection: String?
    let search: String
    @State private var tag = ""

    private var node: GraphNode? { graph.nodes.first { $0.id == selection } }
    private var edge: GraphEdge? { graph.edges.first { $0.id == selection } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(node?.title ?? edge?.title ?? "Inspector").font(Theme.headline).textSelection(.enabled)
                if !attention.isEmpty { attentionBox }
                if let node { nodeView(node) }
                else if let edge { edgeView(edge) }
                else {
                    Text("Select a node or action to inspect its state, evidence and restoration contract.").foregroundStyle(.secondary)
                }
                Divider()
                resources
            }
            .font(Theme.callout).padding(14).frame(maxWidth: .infinity, alignment: .leading)
        }
        .onChange(of: selection) { tag = "" }
    }

    private var attentionBox: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(attention.contains { $0.kind == .reply } ? "Waiting for your response"
                 : attention.contains { $0.kind == .review } ? "Result awaiting review" : "Recovery in progress")
                .fontWeight(.medium).foregroundStyle(Theme.amber)
            ForEach(attention) { item in
                Button { if let task = item.taskID { model.openTask(task) } else { model.section = .inbox } } label: {
                    Text(item.label).frame(maxWidth: .infinity)
                }
            }
        }
        .padding(10)
        .background(Theme.amber.opacity(0.1), in: RoundedRectangle(cornerRadius: Theme.radius))
        .overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(Theme.amber.opacity(0.3)))
        .accessibilityElement(children: .contain).accessibilityLabel("Inbox attention")
    }

    @ViewBuilder private func nodeView(_ node: GraphNode) -> some View {
        let role = graph.nodeRole(node, observed: observations)
        Badge("\(role) · \(node.state)\(node.reason.map { " / " + $0 } ?? "")", variant: .outline)
        Text(node.isGuidance ? "Guides planning and goal evaluation."
             : role == "Proposed state" ? "Expected outcome of an action plan."
             : node.kind == "observed" ? "Starting observation for this graph." : "Recorded outcome of execution.")
            .font(Theme.caption).foregroundStyle(.secondary)
        history(node)
        if let projection { projectionBox(projection) }
        if let tags = node.tags, !tags.isEmpty {
            FlowRow(spacing: 4) { ForEach(tags, id: \.self) { Badge($0) } }
        }
        ForEach(Array((graph.evidence ?? []).filter { $0.nodeID == node.id }.enumerated()), id: \.offset) { _, e in
            Text("\(e.predicate): \(e.value) · source \(e.resourceID)").font(Theme.caption).textSelection(.enabled)
        }
        if model.isMaintainer {
            HStack {
                TextField("Add tag", text: Binding(get: { tag }, set: { tag = String($0.prefix(99)) }))
                    .textFieldStyle(.roundedBorder).accessibilityLabel("New node tag")
                    .onSubmit(addTag)
                Button("Add", action: addTag).disabled(graphs.busy || tag.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        if !node.description.isEmpty { Text(node.description).textSelection(.enabled) }
        if !node.body.isEmpty { Text(node.body).textSelection(.enabled) }
    }

    private func addTag() {
        guard let node, !tag.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        let value = tag
        Task { if await graphs.command(.tagGraphNode(project: graphs.project, graph: graph.id, node: node.id, tag: value)) { tag = "" } }
    }

    private func history(_ node: GraphNode) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Node history").fontWeight(.medium)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(graph.nodeHistory(node)) { entry in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.title).fontWeight(.medium)
                            if let detail = entry.detail { Text(detail).textSelection(.enabled) }
                            if let child = entry.child { Button(child.title) { selection = child.id }.buttonStyle(.link) }
                            HStack(spacing: 8) {
                                Text(GraphKit.stamp(entry.at)).foregroundStyle(.secondary)
                                if let task = entry.taskID { Button("View task") { model.openTask(task) }.buttonStyle(.link) }
                            }
                        }
                        .padding(.leading, 10)
                        .overlay(alignment: .leading) { Rectangle().fill(Theme.border).frame(width: 1) }
                    }
                }.font(Theme.caption).frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxHeight: 280)
            if node.stateHistory == nil { Text("Earlier transitions unavailable.").font(Theme.caption).foregroundStyle(.secondary) }
            if let parentID = node.parentID, let parent = graph.nodes.first(where: { $0.id == parentID }) {
                HStack(spacing: 4) { Text("Parent node ·"); Button(parent.title) { selection = parent.id }.buttonStyle(.link) }.font(Theme.caption)
            }
        }
        .padding(10).overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(Theme.border))
        .accessibilityElement(children: .contain).accessibilityLabel("Node history")
    }

    private func projectionBox(_ projection: GraphProjection) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Projection towards goal").fontWeight(.medium)
            Text(projection.evaluated ? "Goal alignment: " + (projection.score.map { String(format: "%.2f", $0) } ?? "Unknown") : "Not evaluated")
            Text(projection.reason).font(Theme.caption).foregroundStyle(.secondary)
            Text("Goal verification: " + GraphKit.goalVerificationLabel(graph.goalVerification)).font(Theme.caption)
            if !projection.evidenceIDs.isEmpty {
                DisclosureGroup("Projection evidence") {
                    VStack(alignment: .leading, spacing: 2) { ForEach(projection.evidenceIDs, id: \.self) { Text("• " + $0) } }
                        .font(Theme.caption).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }.font(Theme.caption)
            }
        }
        .padding(10)
        .background(Color.blue.opacity(0.05), in: RoundedRectangle(cornerRadius: Theme.radius))
        .overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(Color.blue.opacity(0.2)))
        .accessibilityElement(children: .contain).accessibilityLabel("Projection towards goal")
    }

    @ViewBuilder private func edgeView(_ edge: GraphEdge) -> some View {
        Badge("Action edge · plan", variant: .outline)
        Text("Expected quality: " + (edge.expectedScore.map { GraphKit.number($0) } ?? "unknown"))
        if !edge.description.isEmpty { Text(edge.description).textSelection(.enabled) }
        if !edge.body.isEmpty { Text(edge.body).textSelection(.enabled) }
        Text("Baseline").fontWeight(.semibold)
        Text(edge.baseline).textSelection(.enabled)
        EdgeContract(title: "Forward plan", text: edge.steps)
        EdgeContract(title: "Undo plan", text: edge.undoSteps, open: true)
        EdgeContract(title: "Restoration predicates", text: edge.predicates)
        EdgeContract(title: "Resource versions", text: edge.resourceVersions)
        Text("Declared cost \(GraphKit.number(edge.cost)) · recovery \(GraphKit.number(edge.recoveryCost))")
        ForEach(graph.evaluations.filter { $0.edgeID == edge.id }.suffix(4)) { v in
            Text("Local \(v.localScore.map { GraphKit.number($0) } ?? "unknown") · goal alignment \(v.goalScore.map { GraphKit.number($0) } ?? "unknown") · evidence \(v.evidenceID)")
                .font(Theme.caption).textSelection(.enabled)
        }
    }

    private var resources: some View {
        GraphSectionBox(id: "inspector-resources", title: "Resources", help: "section_resources") {
            VStack(alignment: .leading, spacing: 8) {
                if let node, model.isMaintainer, !graph.resources.isEmpty {
                    Menu("Attach Resource…") {
                        ForEach(graph.resources) { r in
                            Button("\(r.title) · v\(GraphKit.number(r.version))") {
                                Task { await graphs.command(.linkGraphResource(project: graphs.project, graph: graph.id, node: node.id, resource: r.id)) }
                            }
                        }
                    }.accessibilityLabel("Attach resource to node").disabled(graphs.busy)
                }
                if let node {
                    ForEach((graph.resourceLinks ?? []).filter { $0.nodeID == node.id }, id: \.resourceID) { link in
                        Text("Attached: " + (graph.resources.first { $0.id == link.resourceID }?.title ?? link.resourceID)).font(Theme.caption)
                    }
                }
                ForEach(graph.resources.filter { search.isEmpty || "\($0.title) \($0.description) \($0.body)".localizedCaseInsensitiveContains(search) }) { r in
                    DisclosureGroup("\(r.title) · v\(GraphKit.number(r.version))") {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("\(r.visibility) · \(r.id)").font(Theme.caption).foregroundStyle(.secondary)
                            if !r.description.isEmpty { Text(r.description) }
                            if !r.body.isEmpty { Text(r.body) }
                        }.textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Divider()
                }
                if model.isMaintainer { Button("Add Resource…") { ui.graphSheet = .resource } }
            }
        }
    }
}

/// One of an action's plan fields (steps, undo, predicates, resource versions), pretty-printed.
private struct EdgeContract: View {
    let title: String, text: String
    @State private var open: Bool
    init(title: String, text: String, open: Bool = false) { self.title = title; self.text = text; _open = State(initialValue: open) }
    var body: some View {
        DisclosureGroup(isExpanded: $open) {
            Text(GraphKit.pretty(text)).font(Theme.monoSmall).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 4)
        } label: { Text(title).fontWeight(.medium) }
    }
}
