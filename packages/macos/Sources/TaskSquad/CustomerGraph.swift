import SwiftUI
import TaskSquadPortal
import TaskSquadDesign
import TaskSquadPortalUI

/// One graph's dashboard: the detail column of the Graph section
/// (`portal/src/pages/Graphs.tsx`). It observes `GraphStore` directly, so a poll
/// that changes the graph redraws only this view.
struct CustomerGraph: View {
    @ObservedObject var model: CustomerWorkspaceModel
    @ObservedObject var ui: WorkspaceUI
    @ObservedObject var graphs: GraphStore
    let record: CustomerRecord
    @AppStorage("graph.view") private var viewName = GraphKit.View.home.rawValue
    @AppStorage("graph.range") private var range: Double = 86_400_000
    /// The node or edge open in the inspector.
    @State private var selection: String?
    @FocusState private var searchFocused: Bool

    private var view: GraphKit.View { GraphKit.View(viewName) }

    var body: some View {
        Group {
            if let graph = graphs.snapshot, graph.id == record.id { content(graph) }
            else if let error = graphs.error {
                EmptyState(icon: .network, title: "Graph Unavailable", message: error) {
                    Button("Try Again") { Task { await graphs.refresh() } }
                }
            } else { ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity) }
        }
        .task(id: record.id) {
            selection = nil
            graphs.select(project: model.teamID, graph: record.id)
            if graphs.snapshot == nil { await graphs.refresh() }
        }
        .toolbar {
            ToolbarItemGroup {
                let graph = graphs.snapshot
                if model.isMaintainer, let graph, graph.status != "stopped" {
                    let running = graph.status == "running"
                    Button {
                        Task { await graphs.command(running ? .pauseGraph(project: graphs.project, graph: graph.id) : .runGraph(project: graphs.project, graph: graph.id)) }
                    } label: { Label(running ? "Pause Graph" : "Run Graph", systemImage: running ? "pause.circle" : "play.circle") }
                        .help(running ? "Pause: new execution and planning wait; reviews and recovery may still finish" : "Run this graph")
                        .disabled(graphs.busy).accessibilityIdentifier("graph-run")
                }
                Button { ui.graphSheet = .settings } label: { Label("Graph Settings", systemImage: "slider.horizontal.3") }
                    .help("Graph settings").disabled(graph == nil).accessibilityIdentifier("graph-settings")
            }
        }
    }

    @ViewBuilder private func content(_ graph: GraphSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                header(graph)
                if let error = graphs.error { ErrorBanner(message: error) { Task { await graphs.refresh() } } }
                liveBar
                GraphMetrics(graph: graph)
            }.padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 8)
            tabs(graph)
            Divider()
            tabContent(graph)
        }
    }

    // MARK: Header

    private func header(_ graph: GraphSnapshot) -> some View {
        let observations = graph.observedResultIDs
        let states = graph.nodes.filter { !$0.isGuidance }
        let proposed = states.filter { graph.nodeRole($0, observed: observations) == "Proposed state" }.count
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(graph.title).font(Theme.title).textSelection(.enabled)
                if graph.status == "stopped" { Badge("Closed", variant: .outline) } else { Badge(status: graph.status) }
                Spacer()
            }
            if !graph.description.isEmpty { Text(graph.description).foregroundStyle(.secondary).textSelection(.enabled) }
            Text("Goal: **\(GraphKit.goalVerificationLabel(graph.goalVerification))** · \(graph.status) · \(GraphKit.plural(proposed, "proposed state")) · \(GraphKit.plural(states.count - proposed, "observed state")) · \(GraphKit.plural(graph.edges.count, "action plan")) · \(GraphKit.plural(graph.nodes.count - states.count, "guidance item"))")
                .font(Theme.callout)
            GraphSectionBox(id: "goal", title: "Goal description", help: "section_goal", defaultOpen: false) {
                Text(graph.body).foregroundStyle(.secondary).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var liveBar: some View {
        HStack(spacing: 10) {
            StatusDot(active: graphs.live && graphs.error == nil, size: 7)
            Text(graphs.live ? "Live · refresh every \(model.isPro ? 2 : 5)s" : "Refresh paused").font(Theme.callout).foregroundStyle(.secondary)
            Text("Updated \(graphs.updatedAt.map { $0.formatted(date: .omitted, time: .standard) } ?? "—")").font(Theme.caption).foregroundStyle(.secondary)
            Spacer()
            Picker("Time range", selection: $range) {
                Text("Last 1 hour").tag(3_600_000.0)
                Text("Last 6 hours").tag(21_600_000.0)
                Text("Last 24 hours").tag(86_400_000.0)
                Text("All time").tag(0.0)
            }.labelsHidden().fixedSize().help("Applies to Statistics and Activity. Other tabs show current state.")
            Button(graphs.live ? "Pause Refresh" : "Resume Refresh") { graphs.live.toggle() }
            Button { Task { await graphs.refresh() } } label: { Image(systemName: "arrow.clockwise") }
                .help("Refresh graph dashboard").accessibilityLabel("Refresh graph dashboard")
        }.controlSize(.small)
    }

    // MARK: Tabs

    private func tabs(_ graph: GraphSnapshot) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 2) {
                ForEach(GraphKit.View.allCases) { tab in
                    let count = tab == .inbox ? (graph.waiting ?? [:]).values.filter { GraphKit.needsOwner($0.action) }.count
                        : tab == .deactivated ? graph.nodes.filter { $0.state == "deactivated" }.count : 0
                    Button { viewName = tab.rawValue } label: {
                        HStack(spacing: 6) {
                            Image(systemName: tab.symbol)
                            Text(tab.title)
                            if count > 0 { Text("\(count)").font(Theme.caption.monospacedDigit()).padding(.horizontal, 5).background(Theme.muted, in: Capsule()) }
                        }
                        .padding(.horizontal, 10).padding(.vertical, 8)
                        .foregroundStyle(view == tab ? Color.primary : Color.secondary)
                        .overlay(alignment: .bottom) { Rectangle().fill(view == tab ? Theme.tint : .clear).frame(height: 2) }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).accessibilityAddTraits(view == tab ? .isSelected : []).accessibilityIdentifier("graph-tab-" + tab.rawValue)
                }
            }.padding(.horizontal, 12)
        }
    }

    @ViewBuilder private func tabContent(_ graph: GraphSnapshot) -> some View {
        let now = graphs.updatedAt.map { $0.timeIntervalSince1970 * 1000 } ?? GraphKit.now
        let since = range > 0 ? now - range : 0
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                switch view {
                case .home:
                    runExplanation(graph)
                    runningJobs(graph)
                    canvasSection(graph)
                case .inbox:
                    runExplanation(graph)
                    proposals(graph)
                    CustomerGraphWork(model: model, ui: ui, graphs: graphs, graph: graph, activity: false, since: since)
                case .activity:
                    CustomerGraphWork(model: model, ui: ui, graphs: graphs, graph: graph, activity: true, since: since)
                case .candidates:
                    GraphCandidatesPanel(graph: graph, inspect: inspect, openTask: model.openTask)
                case .goals:
                    GraphGoalsPanel(model: model, graph: graph, observations: graph.observedResultIDs, now: now, inspect: inspect)
                case .stale:
                    GraphStalePanel(graph: graph, now: now, openTask: model.openTask)
                case .deactivated:
                    GraphDeactivatedPanel(graph: graph, inspect: inspect)
                case .statistics:
                    GraphStatisticsPanel(model: model, graphs: graphs, graph: graph, since: since, now: now)
                case .reports:
                    GraphReportsPanel(model: model, graphs: graphs, graph: graph)
                }
            }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
        }
        .id(graph.id + view.rawValue)
        .background {
            // ⌘K jumps to the graph search, as on the web.
            Button("Search Graph") { viewName = GraphKit.View.home.rawValue; searchFocused = true }
                .keyboardShortcut("k", modifiers: .command).hidden()
        }
    }

    private func canvasSection(_ graph: GraphSnapshot) -> some View {
        let observations = graph.observedResultIDs
        let attention = graph.attention()
        let node = graph.nodes.first { $0.id == selection }
        let projection = node.flatMap { $0.isGuidance ? nil : graph.goalProjection($0.id) }
        let nodeAttention = node.map { attention.nodes[$0.id] ?? [] } ?? selection.map { attention.edges[$0] ?? [] } ?? []
        return GraphSectionBox(id: "canvas", title: "Action graph and inspector", help: "section_canvas") {
            VStack(alignment: .leading, spacing: 10) {
                TextField("Search nodes, edges and resources…", text: $graphs.search)
                    .textFieldStyle(.roundedBorder).focused($searchFocused)
                    .onExitCommand { graphs.search = "" }
                    .accessibilityLabel("Search graph")
                if let matches = graphs.matches {
                    FlowRow(spacing: 6) {
                        ForEach(matches.nodes) { hit in Button(hit.title) { selection = hit.id } }
                        ForEach(matches.edges) { hit in Button(hit.title) { selection = hit.id } }
                        ForEach(matches.resources) { r in
                            Menu(r.title) { Text(r.body) }.fixedSize()
                        }
                    }.controlSize(.small).accessibilityLabel("Search results")
                }
                HStack(spacing: 0) {
                    CustomerGraphCanvas(graph: graph, observations: observations, projection: projection, attention: attention.nodes,
                                        selection: $selection, search: graphs.search, matchedIDs: graphs.matches.map { Set($0.nodes.map(\.id)) },
                                        openTask: model.openTask)
                    Divider()
                    CustomerGraphInspector(model: model, ui: ui, graphs: graphs, graph: graph, observations: observations,
                                           attention: nodeAttention, projection: projection, selection: $selection, search: graphs.search)
                        .frame(width: 300)
                }
                .frame(height: 620)
                .clipShape(RoundedRectangle(cornerRadius: Theme.radius))
                .overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(Theme.border))
            }
        }
    }

    private func inspect(_ id: String) { selection = id; viewName = GraphKit.View.home.rawValue }

    private func runExplanation(_ graph: GraphSnapshot) -> some View {
        let reviews = graph.results.contains { $0.status == "review" }
        let blocked = graph.assignments.contains { $0.role != "repair" && ["blocked", "error", "reconciling"].contains($0.status) }
        let warn = view == .home && (reviews || blocked)
        return HStack(spacing: 8) {
            Text(graph.runExplanation).fixedSize(horizontal: false, vertical: true)
            if warn { Button("Open Inbox") { model.section = .inbox }.buttonStyle(.link) }
            Spacer(minLength: 0)
        }
        .font(Theme.callout).padding(.horizontal, 12).padding(.vertical, 8)
        .background(warn ? Theme.amber.opacity(0.1) : Theme.muted.opacity(0.5), in: RoundedRectangle(cornerRadius: Theme.radius))
        .overlay(alignment: .leading) { if warn { Rectangle().fill(Theme.amber).frame(width: 3) } }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func runningJobs(_ graph: GraphSnapshot) -> some View {
        let active = graph.attempts.filter { $0.status == "running" || $0.status == "pending" }
        if !active.isEmpty {
            FlowRow {
                ForEach(active) { t in
                    Button("\(model.agentName(t.agentID)): \(graph.assignments.first { $0.id == t.assignmentID }?.role ?? "") · \(t.status)") { model.openTask(t.taskID) }
                        .buttonStyle(.link)
                }
            }.accessibilityLabel("Running jobs")
        }
    }

    @ViewBuilder private func proposals(_ graph: GraphSnapshot) -> some View {
        let open = graph.proposals.filter { $0.status == "pending" || $0.status == "uncertain" }
        if !open.isEmpty {
            GraphSectionBox(id: "proposals", title: "Proposals awaiting independent review", help: "section_proposals") {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(open) { p in
                        let content = JSONValue.parse(p.content)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("**\(content?["title"]?.string ?? content?["kind"]?.string ?? "Proposal")** · \(graph.proposalState(p.id, status: p.status))")
                            if let description = content?["description"]?.string { Text(description).foregroundStyle(.secondary) }
                        }.font(Theme.callout).padding(.vertical, 6)
                        Divider()
                    }
                }
            }.padding(12).overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(Theme.border))
        }
    }
}

extension GraphKit.View {
    var symbol: String {
        switch self {
        case .home: "point.3.connected.trianglepath.dotted"
        case .candidates: "square.3.layers.3d"
        case .inbox: "line.3.horizontal.decrease"
        case .goals: "target"
        case .stale: "clock"
        case .deactivated: "archivebox"
        case .statistics, .activity: "waveform.path.ecg"
        case .reports: "doc.text"
        }
    }
}

/// The four headline numbers above the tabs.
struct GraphMetrics: View {
    let graph: GraphSnapshot
    var body: some View {
        let active = graph.attempts.filter { GraphKit.isActiveAttempt($0.status) }.count
        let needsInput = (graph.waiting ?? [:]).values.filter { GraphKit.needsOwner($0.action) }.count
        let pending = graph.assignments.filter { $0.status == "pending" }.count
        let items: [(String, String, String)] = [
            ("Goal evidence", GraphKit.goalVerificationLabel(graph.goalVerification), "\(graph.rule.predicates.count) success predicates"),
            ("Active jobs", "\(active)", "\(GraphKit.number(graph.policy.capacity)) execution slots"),
            ("Pending work", "\(pending)", "\(graph.scheduler.map { String($0.heap.count) } ?? "—") execution candidates in heap"),
            ("Needs your attention", "\(needsInput)", "Input and result reviews"),
        ]
        HStack(alignment: .top, spacing: 16) {
            ForEach(items, id: \.0) { label, value, detail in
                VStack(alignment: .leading, spacing: 2) {
                    Text(label).font(Theme.caption).foregroundStyle(.secondary)
                    Text(value).font(Theme.callout.weight(.semibold).monospacedDigit())
                }.frame(maxWidth: .infinity, alignment: .leading).help(detail)
                    .accessibilityElement(children: .combine).accessibilityHint(detail)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.radius))
        .overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(Theme.border))
        .accessibilityLabel("Graph summary")
    }
}

/// PLAN / EXECUTION / GRADING / RECOVERY: whether a step plans the work or executes it.
struct GraphPhaseBadge: View {
    let role: String
    var body: some View {
        let phase = GraphKit.phase(role)
        Text(phase.rawValue)
            .font(.system(size: 9, weight: .semibold)).tracking(0.4)
            .padding(.horizontal, 5).padding(.vertical, 2)
            .foregroundStyle(phase.color)
            .background(phase.color.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
    }
}

extension GraphKit.Phase {
    var color: Color {
        switch self {
        case .plan: Theme.brand
        case .execution: Theme.green
        case .grading: .purple
        case .recovery: Theme.amber
        }
    }
}

/// A titled, collapsible block with an (i) explanation. Its open state is remembered.
struct GraphSectionBox<Content: View>: View {
    let id: String, title: String, help: String
    var defaultOpen = true
    @ViewBuilder let content: Content
    @AppStorage private var open: Bool
    init(id: String, title: String, help: String, defaultOpen: Bool = true, @ViewBuilder content: () -> Content) {
        self.id = id; self.title = title; self.help = help; self.defaultOpen = defaultOpen; self.content = content()
        _open = AppStorage(wrappedValue: defaultOpen, "graph-section:" + id)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 4) {
                Button { open.toggle() } label: {
                    HStack(spacing: 6) {
                        Image(systemName: open ? "chevron.down" : "chevron.right").font(.caption.weight(.semibold)).frame(width: 10)
                        Text(title).font(Theme.headline)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityValue(open ? "Expanded" : "Collapsed")
                GraphHelpButton(key: help)
            }
            if open { content }
        }
    }
}

/// A bordered dashboard panel with a title and optional description.
struct GraphPanel<Content: View>: View {
    let title: String
    var description: String?
    @ViewBuilder let content: Content
    init(_ title: String, description: String? = nil, @ViewBuilder content: () -> Content) { self.title = title; self.description = description; self.content = content() }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(Theme.headline)
                if let description { Text(description).font(Theme.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            }.padding(.horizontal, 14).padding(.vertical, 10)
            Divider()
            content.padding(14).frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.radius))
        .overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(Theme.border))
    }
}

/// A large number with its label, for dashboard summaries.
struct GraphMetricTile: View {
    let label: String, value: String
    var detail: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(Theme.callout).foregroundStyle(.secondary)
            Text(value).font(.title2.weight(.semibold).monospacedDigit())
            if let detail { Text(detail).font(Theme.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
        }
        .padding(.horizontal, 14).padding(.vertical, 10).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.radius))
        .overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(Theme.border))
        .accessibilityElement(children: .combine)
    }
}

/// Muted centred text for an empty panel.
struct GraphEmpty: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View { Text(text).font(Theme.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.vertical, 24) }
}

/// Wraps its children onto new lines like CSS `flex-wrap`.
struct FlowRow: Layout {
    var spacing: CGFloat = 8
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, row: CGFloat = 0, widest: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > width { y += row + spacing; x = 0; row = 0 }
            x += size.width + spacing; row = max(row, size.height); widest = max(widest, x - spacing)
        }
        return CGSize(width: proposal.width ?? widest, height: y + row)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, row: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX { y += row + spacing; x = bounds.minX; row = 0 }
            view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing; row = max(row, size.height)
        }
    }
}
