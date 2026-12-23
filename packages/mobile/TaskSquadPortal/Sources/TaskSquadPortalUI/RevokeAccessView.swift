import SwiftUI
import TaskSquadDesign
import TaskSquadPortal

/// Settings › Revoke Access on iOS and macOS (web: `portal/src/pages/RevokeAccess.tsx`).
public struct RevokeAccessView: View {
    @ObservedObject var model: WorkspaceStore
    @State private var status: AccessStatus?
    @State private var pending: AccessStatus.Scope?
    /// The native Mac app signs in as a daemon does, so it is signed out as well.
    private let signsOutThisApp: Bool
    /// `status` is for previews and tests; the view loads its own.
    public init(model: WorkspaceStore, signsOutThisApp: Bool = false, status: AccessStatus? = nil) {
        self.model = model; self.signsOutThisApp = signsOutThisApp; _status = State(initialValue: status)
    }

    public var body: some View {
        Form {
            #if os(iOS)
            if let error = model.error { TSQErrorBanner(error, identifier: "revoke-access-error") { model.error = nil } }
            #endif
            Section {
                Text("Use this if a machine is lost or a login may have leaked. Current logins stop working at once, and someone has to sign in again. Sessions already running on a machine aren’t closed; use the Kill Switch for that.")
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let status {
                Section {
                    row("All my daemons", status.daemonsRevokedAt, .daemons, enabled: true)
                } header: { Text("Daemons") } footer: {
                    Text("Logs out every daemon and sandbox signed in as you, in all projects." + (signsOutThisApp ? " This app is signed out too." : ""))
                }
                Section {
                    if status.agents.isEmpty { Text("This project has no agents.").foregroundStyle(.secondary) }
                    else { row("All agents in this project", nil, .project, enabled: status.canManage) }
                    ForEach(status.agents) { agent in
                        row(agent.title, AccessStatus.revokedAt(agent), .agent(agent.id), enabled: status.canManage)
                    }
                } header: { Text("Agents") } footer: {
                    Text("The agent can’t get or upload work until its daemon is signed in again. Other agents on that daemon keep working." + (status.canManage ? "" : " Only owners and maintainers can revoke agents."))
                }
                Section { } footer: { Text("To sign in again, run tsq login on the machine, or Repair for a sandbox.") }
            } else if model.error == nil {
                ProgressView().frame(maxWidth: .infinity)
            } else {
                Button("Retry") { Task { await load() } }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Revoke Access")
        .task(id: model.projectID) { await load() }
        .confirmationDialog(title(pending), isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }), titleVisibility: .visible, presenting: pending) { scope in
            Button("Revoke Access", role: .destructive) { revoke(scope) }
            Button("Cancel", role: .cancel) { }
        } message: { _ in
            Text("This can’t be undone. Someone has to sign in again on each machine.")
        }
    }

    private func row(_ label: String, _ date: Date?, _ scope: AccessStatus.Scope, enabled: Bool) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(label)
                if let date {
                    Text("Last revoked \(date.formatted(date: .abbreviated, time: .shortened))").font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            Button("Revoke", role: .destructive) { pending = scope }
                .buttonStyle(.borderless).foregroundStyle(enabled ? TSQTheme.destructive : Color.secondary)
                .disabled(!enabled || model.isRunning(.revokeAccess(project: model.projectID, scope)))
                .accessibilityLabel("Revoke access: " + label)
                .accessibilityIdentifier(identifier(scope))
        }
    }
    private func identifier(_ scope: AccessStatus.Scope) -> String {
        switch scope {
        case .daemons: "revoke-daemons"
        case .project: "revoke-project"
        case .agent(let id): "revoke-agent-" + id
        }
    }
    private func title(_ scope: AccessStatus.Scope?) -> String {
        switch scope {
        case .daemons, nil: "Log out all your daemons?"
        case .project: "Revoke access for every agent in \(model.currentProject?.title ?? "this project")?"
        case .agent(let id): "Revoke access for \(status?.agents.first { $0.id == id }?.title ?? "this agent")?"
        }
    }
    private func revoke(_ scope: AccessStatus.Scope) {
        let project = model.projectID
        Task {
            guard let result = await model.perform(.revokeAccess(project: project, scope)), project == model.projectID else { return }
            status = AccessStatus(result)
        }
    }
    private func load() async {
        let project = model.projectID
        guard !project.isEmpty else { return }
        do {
            let next = AccessStatus(try await model.api.request(AccessStatus.path(project: project)))
            guard project == model.projectID else { return }
            model.error = nil; status = next
        } catch { if project == model.projectID { status = nil; model.handle(error) } }
    }
}
