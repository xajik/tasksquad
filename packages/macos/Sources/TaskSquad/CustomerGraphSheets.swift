import SwiftUI
import TaskSquadPortal
import TaskSquadDesign

/// The graph forms (`portal/src/components/GraphCreate.tsx` and `GraphDialogs.tsx`).
enum GraphSheet: Identifiable {
    case create
    case clone(id: String, title: String)
    case settings
    case resource
    var id: String {
        switch self {
        case .create: "create"
        case .clone(let id, _): "clone-" + id
        case .settings: "settings"
        case .resource: "resource"
        }
    }
}

struct CustomerGraphSheet: View {
    @ObservedObject var model: CustomerWorkspaceModel
    @ObservedObject var graphs: GraphStore
    let sheet: GraphSheet
    var body: some View {
        switch sheet {
        case .create: GraphCreateSheet(model: model)
        case .clone(let id, let title): GraphCloneSheet(model: model, graphID: id, title: title)
        case .settings: GraphSettingsSheet(model: model, graphs: graphs)
        case .resource: GraphResourceSheet(model: model, graphs: graphs)
        }
    }
}

/// The (i) next to a graph field or section: what it means, with two examples.
struct GraphHelpButton: View {
    let key: String
    @State private var shown = false
    var body: some View {
        if let entry = GraphHelp.entry(key) {
            Button { shown.toggle() } label: { Image(systemName: "info.circle").foregroundStyle(.secondary) }
                .buttonStyle(.plain).help(entry.what).accessibilityLabel("About this field")
                .popover(isPresented: $shown, arrowEdge: .trailing) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(entry.what).fixedSize(horizontal: false, vertical: true)
                        Text("Examples").font(Theme.caption.weight(.semibold)).foregroundStyle(.secondary)
                        ForEach(entry.examples, id: \.self) { Text($0).font(Theme.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                    }.padding(14).frame(width: 340)
                }
        }
    }
}

/// A form label with its help button.
struct GraphFieldLabel: View {
    let title: String, key: String
    var body: some View { HStack(spacing: 4) { Text(title); GraphHelpButton(key: key) } }
}

/// Execution, decomposition, grading and fallback agents, capacity, threshold, acceptance and budgets.
/// Shared by "New graph" and "Graph settings".
struct GraphPolicyForm: View {
    @Binding var policy: GraphPolicy
    let agents: [CustomerRecord]
    @State private var budgetsExpanded = false

    /// Budget fields with their display unit (the API stores milliseconds for durations).
    private static let budgets: [(key: String, title: String, min: Double, unit: Double)] = [
        ("max_attempts", "Attempts per assignment", 1, 1), ("attempt_budget", "Total attempt budget", 1, 1),
        ("planning_budget", "Planning attempt budget", 1, 1), ("cost_budget", "Declared execution cost limit", 0, 1),
        ("recovery_budget", "Reserved recovery cost limit", 0, 1), ("deadline_ms", "Job deadline (minutes)", 1, 60_000),
        ("ttl_ms", "Candidate TTL (hours)", 1, 3_600_000), ("maintenance_ms", "Maintenance interval (minutes)", 1, 60_000),
        ("freshness_ms", "Evidence freshness (hours)", 1, 3_600_000),
    ]

    var body: some View {
        Section {
            ForEach(agents) { agent in
                Toggle(agent.title, isOn: Binding(
                    get: { policy.agents.contains(agent.id) },
                    set: { on in if on { if !policy.agents.contains(agent.id) { policy.agents.append(agent.id) } } else { policy.agents.removeAll { $0 == agent.id } } }))
            }
            if agents.isEmpty { Text("This project has no agents yet.").foregroundStyle(.secondary) }
        } header: { GraphFieldLabel(title: "Execution agents", key: "agents") }
        Section {
            agentPicker("Decomposition agent", key: "decomposer", selection: $policy.decomposer)
            agentPicker("Grading agent", key: "grader", selection: $policy.grader)
            Picker(selection: Binding(get: { policy.fallback ?? "" }, set: { policy.fallback = $0.isEmpty ? nil : $0 })) {
                Text("None").tag("")
                ForEach(agents) { Text($0.title).tag($0.id) }
            } label: { GraphFieldLabel(title: "Fallback agent", key: "fallback") }
        } footer: {
            Text("Execution needs an agent separate from the grader. Existing local agents remain trusted with machine access.")
        }
        Section {
            number("Execution slots", key: "capacity", min: 1, max: 32, step: 1)
            number("Necessity threshold", key: "threshold", min: 0, max: 1, step: 0.05)
            Picker(selection: $policy.review) {
                ForEach(GraphPolicy.Review.allCases) { Text($0.title).tag($0) }
            } label: { GraphFieldLabel(title: "Result acceptance", key: "review") }
        }
        Section {
            DisclosureGroup("Budgets, retries and maintenance", isExpanded: $budgetsExpanded) {
                ForEach(Self.budgets, id: \.key) { field in
                    number(field.title, key: field.key, min: field.min, max: nil, step: 1, unit: field.unit)
                }
            }
        }
    }

    private func agentPicker(_ title: String, key: String, selection: Binding<String>) -> some View {
        Picker(selection: selection) {
            Text("Select agent").tag("")
            ForEach(agents) { Text($0.title).tag($0.id) }
        } label: { GraphFieldLabel(title: title, key: key) }
    }

    private func number(_ title: String, key: String, min: Double, max: Double?, step: Double, unit: Double = 1) -> some View {
        let value = Binding<Double>(get: { policy[number: key] / unit }, set: { policy[number: key] = $0 * unit })
        return LabeledContent {
            HStack(spacing: 6) {
                TextField(title, value: value, format: .number).labelsHidden().multilineTextAlignment(.trailing).frame(width: 90)
                Stepper(title, value: value, in: min...(max ?? .greatestFiniteMagnitude), step: step).labelsHidden()
            }
        } label: { GraphFieldLabel(title: title, key: key) }
    }
}

/// Footer buttons shared by the graph sheets.
private struct SheetButtons<Primary: View>: View {
    let error: String?
    @ViewBuilder let primary: Primary
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let error { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(Theme.destructive).textSelection(.enabled) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                primary
            }
        }.padding(16)
    }
}

struct GraphCreateSheet: View {
    @ObservedObject var model: CustomerWorkspaceModel
    @Environment(\.dismiss) private var dismiss
    @State private var form = NewGraph()
    @State private var predicates = ""
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("New action graph").font(Theme.headline)
                Text("Define an observed baseline and measurable success, then assign existing agents.").font(Theme.callout).foregroundStyle(.secondary)
            }.padding(.horizontal, 20).padding(.top, 16)
            Form {
                Section {
                    limited("Graph name", key: "title", text: $form.title, limit: 199)
                    limited("Short description", key: "description", text: $form.description, limit: 199)
                }
                Section { long(text: $form.body, limit: 3999) } header: { GraphFieldLabel(title: "Goal and success definition", key: "body") }
                Section { long(text: $form.startState, limit: 3999) } header: { GraphFieldLabel(title: "Observed start state", key: "start_state") }
                Section {
                    TextEditor(text: $predicates).font(Theme.body).frame(minHeight: 60).accessibilityLabel("Success predicates")
                } header: { GraphFieldLabel(title: "Success predicates (one per line)", key: "predicates") }
                  footer: { Text("For example: Measured result meets the target over the declared window") }
                Section {
                    Picker(selection: $form.rule.op) { Text("AND").tag("AND"); Text("OR").tag("OR") } label: { GraphFieldLabel(title: "Sufficient rule", key: "rule") }
                    LabeledContent {
                        TextField("Production · declared cohort/window", text: Binding(get: { form.rule.scope }, set: { form.rule.scope = String($0.prefix(299)) })).labelsHidden()
                    } label: { GraphFieldLabel(title: "Evidence scope", key: "scope") }
                }
                GraphPolicyForm(policy: $form.policy, agents: model.agents)
                GraphReportForm(settings: $form.reports, agents: model.agents, grader: form.policy.grader)
            }.formStyle(.grouped)
            Divider()
            SheetButtons(error: error) {
                Button(busy ? "Creating…" : "Create Draft Graph") { submit() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(busy || model.agents.isEmpty).accessibilityIdentifier("graph-create-submit")
            }
        }.frame(width: 640, height: 720)
    }

    private func limited(_ title: String, key: String, text: Binding<String>, limit: Int) -> some View {
        LabeledContent {
            VStack(alignment: .trailing, spacing: 2) {
                TextField(title, text: Binding(get: { text.wrappedValue }, set: { text.wrappedValue = String($0.prefix(limit)) })).labelsHidden()
                Text("\(limit - text.wrappedValue.count) characters left").font(Theme.caption).foregroundStyle(.secondary)
            }
        } label: { GraphFieldLabel(title: title, key: key) }
    }
    private func long(text: Binding<String>, limit: Int) -> some View {
        TextEditor(text: Binding(get: { text.wrappedValue }, set: { text.wrappedValue = String($0.prefix(limit)) }))
            .font(Theme.body).frame(minHeight: 70)
    }

    private func submit() {
        var graph = form
        graph.rule.predicates = NewGraph.predicates(predicates)
        let missing = [("graph name", graph.title), ("short description", graph.description), ("goal", graph.body),
                       ("start state", graph.startState), ("evidence scope", graph.rule.scope)]
            .first { $0.1.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if let missing { error = "Enter the \(missing.0)."; return }
        if graph.rule.predicates.isEmpty { error = "Add at least one success predicate."; return }
        if graph.policy.grader.isEmpty || graph.policy.decomposer.isEmpty { error = "Choose a decomposition agent and a grading agent."; return }
        if graph.reports.enabled, let cadence = GraphReportSettings.cadenceError(graph.reports.intervalMs) { error = cadence; return }
        busy = true; error = nil
        Task {
            defer { busy = false }
            guard let result = await model.perform(.createGraph(project: model.teamID, graph)) else {
                error = model.error.map(GraphKit.errorText(message:)) ?? "Could not create the graph."
                model.error = nil; return
            }
            dismiss()
            await model.refresh()
            if let id = result["id"]?.string { model.selectedID = id }
        }
    }
}

struct GraphCloneSheet: View {
    @ObservedObject var model: CustomerWorkspaceModel
    let graphID: String, title: String
    @Environment(\.dismiss) private var dismiss
    @State private var busy = false
    @State private var error: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Clone “\(title)”").font(Theme.headline)
            Text("Create a fresh graph with the same goal, start state, settings and success rule. Results and run history are never copied.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 6) {
                Text("Start from the goal with an empty action graph.").font(Theme.callout).foregroundStyle(.secondary)
                Button("Clone Without Nodes") { clone(false) }.disabled(busy)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("Also copy nodes, actions, plans, resources and tags.").font(Theme.callout).foregroundStyle(.secondary)
                Button("Clone With Nodes") { clone(true) }.disabled(busy)
            }
            if let error { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(Theme.destructive) }
            HStack { Spacer(); Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(busy) }
        }.padding(20).frame(width: 460)
    }
    private func clone(_ withNodes: Bool) {
        busy = true; error = nil
        Task {
            defer { busy = false }
            guard let result = await model.perform(.cloneGraph(project: model.teamID, graph: graphID, withNodes: withNodes)) else {
                error = model.error.map(GraphKit.errorText(message:)) ?? "Could not clone the graph."
                model.error = nil; return
            }
            dismiss()
            await model.refresh()
            if let id = result["id"]?.string { model.selectedID = id }
        }
    }
}

struct GraphSettingsSheet: View {
    @ObservedObject var model: CustomerWorkspaceModel
    @ObservedObject var graphs: GraphStore
    @Environment(\.dismiss) private var dismiss
    @State private var policy: GraphPolicy?
    @State private var reports: GraphReportSettings?
    @State private var confirmClose = false
    @State private var error: String?

    private var current: GraphSnapshot? { graphs.snapshot }
    private var closed: Bool { current?.status == "stopped" }
    private var editable: Bool { model.isMaintainer && !closed }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Graph settings").font(Theme.headline)
                Text(closed ? "This graph is closed. Settings are read-only; clone it from the graphs list to start a new graph."
                     : !model.isMaintainer ? "Settings are read-only. An owner or maintainer can change this graph."
                     : "Pause and resolve existing assignments before creating a configuration revision.")
                    .font(Theme.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }.padding(.horizontal, 20).padding(.top, 16)
            if current != nil {
                Form {
                    GraphPolicyForm(policy: Binding(get: { policy ?? current!.policy }, set: { policy = $0 }), agents: model.agents).disabled(!editable)
                    // Saved on its own: no pause and no configuration revision.
                    GraphReportForm(settings: Binding(get: { reports ?? current!.reportSettings }, set: { reports = $0 }),
                                    agents: model.agents, grader: current!.policy.grader).disabled(!editable)
                    if editable {
                        Section {
                            Button("Save Report Settings") { saveReports() }
                                .disabled(graphs.busy || reports == nil || (reports!.enabled && GraphReportSettings.cadenceError(reports!.intervalMs) != nil))
                                .accessibilityIdentifier("graph-report-settings-save")
                        } footer: { Text("Applies right away, even while the graph runs.") }
                    }
                    if editable {
                        Section {
                            Button("Rebuild Search Index") { Task { if !(await graphs.command(.reindexGraph(project: graphs.project, graph: current!.id))) { error = graphs.error } } }
                            Button("Close Graph…", role: .destructive) { confirmClose = true }
                                .help("Close graph permanently: stops all work and cannot be reopened")
                        }
                    } else if closed {
                        Section { Badge("Closed", variant: .outline) }
                    }
                }.formStyle(.grouped)
            } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
            Divider()
            SheetButtons(error: error) {
                if editable {
                    Button("Save Revision") { save() }.keyboardShortcut(.defaultAction).disabled(graphs.busy)
                }
            }
        }
        .frame(width: 600, height: 640)
        .confirmationDialog("Close this graph?", isPresented: $confirmClose) {
            Button("Close Graph", role: .destructive) {
                Task {
                    if await graphs.command(.closeGraph(project: graphs.project, graph: current?.id ?? "")) { dismiss(); await model.refresh() }
                    else { error = "Could not close this graph. Please try again." }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Closing “\(current?.title ?? "")” is permanent. Work will stop and this graph cannot be reopened. You can clone it later to start a new graph.")
        }
    }
    private func saveReports() {
        guard let current, let next = reports else { return }
        Task {
            if await graphs.command(.graphReportSettings(project: graphs.project, graph: current.id, next)) { reports = nil }
            else { error = graphs.error }
        }
    }
    private func save() {
        guard let current else { return }
        let next = policy ?? current.policy
        Task {
            if await graphs.command(.configureGraph(project: graphs.project, graph: current.id, policy: next)) { dismiss() }
            else { error = graphs.error }
        }
    }
}

struct GraphResourceSheet: View {
    @ObservedObject var model: CustomerWorkspaceModel
    @ObservedObject var graphs: GraphStore
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var description = ""
    @State private var content = ""
    @State private var visibility = "execution"
    @State private var error: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Add versioned resource").font(Theme.headline)
                Text("Resources are immutable. Add a new version to preserve existing evidence.").font(Theme.callout).foregroundStyle(.secondary)
            }.padding(.horizontal, 20).padding(.top, 16)
            Form {
                TextField("Title", text: Binding(get: { title }, set: { title = String($0.prefix(299)) }))
                TextField("Description", text: Binding(get: { description }, set: { description = String($0.prefix(299)) }))
                Section("Content") {
                    TextEditor(text: Binding(get: { content }, set: { content = String($0.prefix(3999)) })).font(Theme.body).frame(minHeight: 120)
                }
                Picker("Visibility", selection: $visibility) {
                    Text("Execution context").tag("execution")
                    Text("Private planning").tag("private")
                }
            }.formStyle(.grouped)
            Divider()
            SheetButtons(error: error) {
                Button("Add Resource") {
                    guard let graph = graphs.graphID else { return }
                    guard !title.trimmingCharacters(in: .whitespaces).isEmpty else { error = "Enter a title."; return }
                    Task {
                        if await graphs.command(.addGraphResource(project: graphs.project, graph: graph, title: title, description: description, body: content, visibility: visibility)) { dismiss() }
                        else { error = graphs.error }
                    }
                }.keyboardShortcut(.defaultAction).disabled(graphs.busy)
            }
        }.frame(width: 520, height: 520)
    }
}
