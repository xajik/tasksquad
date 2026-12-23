import SwiftUI
import TaskSquadDesign
import TaskSquadPortal

/// Settings › Kill Switch on iOS and macOS (web: `portal/src/pages/KillSwitch.tsx`).
/// Turning a switch on asks first; turning it off does not.
public struct KillSwitchView: View {
    @ObservedObject var model: WorkspaceStore
    @State private var state: KillSwitch?
    @State private var pending: KillSwitch.Scope?
    /// `state` is for previews and tests; the view loads its own.
    public init(model: WorkspaceStore, state: KillSwitch? = nil) { self.model = model; _state = State(initialValue: state) }

    public var body: some View {
        Form {
            #if os(iOS)
            if let error = model.error { TSQErrorBanner(error, identifier: "kill-switch-error") { model.error = nil } }
            #endif
            Section {
                Text("Use this to stop agents immediately. Daemons close every TaskSquad session and quit on their next check-in, usually within a minute. They don’t restart, and any daemon started while a switch is on quits too.")
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let state {
                Section {
                    toggle("My account", .account, state)
                } header: { Text("Account") } footer: { Text("Every daemon signed in as you, in all projects.") }
                Section {
                    toggle(model.currentProject?.title ?? "This project", .project, state).disabled(!state.canManage)
                } header: { Text("Project") } footer: { Text("Every daemon that runs an agent of this project, including agents added later and other members’ daemons.") }
                Section {
                    if state.agents.isEmpty { Text("This project has no agents.").foregroundStyle(.secondary) }
                    ForEach(state.agents) { agent in toggle(agent.title, .agent(agent.id), state) }.disabled(!state.canManage)
                } header: { Text("Agents") } footer: {
                    Text("The daemon that runs the agent quits, so its other agents stop too." + (state.canManage ? "" : " Only owners and maintainers can change the project and its agents."))
                }
                Section { } footer: { Text("After you turn a switch off, start the daemon again on each machine.") }
            } else if model.error == nil {
                ProgressView().frame(maxWidth: .infinity)
            } else {
                Button("Retry") { Task { await load() } }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Kill Switch")
        .task(id: model.projectID) { await load() }
        .confirmationDialog(title(pending), isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }), titleVisibility: .visible, presenting: pending) { scope in
            Button("Stop Now", role: .destructive) { set(scope, true) }
            Button("Cancel", role: .cancel) { }
        } message: { _ in
            Text("Running tasks are interrupted and the daemons quit. You have to start them again yourself.")
        }
    }

    private func toggle(_ label: String, _ scope: KillSwitch.Scope, _ state: KillSwitch) -> some View {
        let operation = WorkspaceOperation.setKillSwitch(project: model.projectID, scope, true)
        return Toggle(label, isOn: Binding(get: { state.isOn(scope) }, set: { on in if on { pending = scope } else { set(scope, false) } }))
            .tint(TSQTheme.destructive).disabled(model.isRunning(operation))
            .accessibilityIdentifier(identifier(scope))
    }
    private func identifier(_ scope: KillSwitch.Scope) -> String {
        switch scope {
        case .account: "kill-switch-account"
        case .project: "kill-switch-project"
        case .agent(let id): "kill-switch-agent-" + id
        }
    }
    private func title(_ scope: KillSwitch.Scope?) -> String {
        switch scope {
        case .account, nil: "Stop all your daemons?"
        case .project: "Stop every daemon in \(model.currentProject?.title ?? "this project")?"
        case .agent(let id): "Stop the daemon that runs \(state?.agents.first { $0.id == id }?.title ?? "this agent")?"
        }
    }
    private func set(_ scope: KillSwitch.Scope, _ on: Bool) {
        let project = model.projectID
        Task {
            guard let result = await model.perform(.setKillSwitch(project: project, scope, on)), project == model.projectID else { return }
            state = KillSwitch(result)
        }
    }
    private func load() async {
        let project = model.projectID
        guard !project.isEmpty else { return }
        do {
            let next = KillSwitch(try await model.api.request(KillSwitch.path(project: project)))
            guard project == model.projectID else { return }
            model.error = nil; state = next
        } catch { if project == model.projectID { state = nil; model.handle(error) } }
    }
}
