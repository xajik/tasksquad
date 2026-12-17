import SwiftUI

struct SandboxView: View {
    @State var manager: SandboxManager
    @Environment(\.dismiss) private var dismiss
    @State private var removing: SandboxMachine?
    @State private var trash = false
    @State private var takeover = false
    let dashboard: String

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label("Agent Sandboxes", systemImage: "shippingbox").font(.title2.bold())
                Spacer()
                if manager.busy { ProgressView().controlSize(.small) }
                Button("Done") { dismiss() }.disabled(manager.busy)
            }
            Divider()
            switch manager.step {
            case .agents: agents
            case .mac, .ubuntu: checklist
            case .login: login
            case .connected:
                ContentUnavailableView("Sandbox connected", systemImage: "checkmark.circle",
                                       description: Text(manager.message))
            }
            if let error = manager.error {
                Text(error).foregroundStyle(.red).textSelection(.enabled)
            } else if manager.busy {
                Text(manager.message).foregroundStyle(.secondary)
            }
            Divider()
            actions
        }
        .padding(22).frame(width: 620, height: 608)
        .interactiveDismissDisabled(manager.busy)
        .onAppear { manager.perform { try await manager.refresh() } }
        .onDisappear { manager.work?.cancel() }
        .confirmationDialog("Delete \(removing?.name ?? "") and revoke its sandbox connection?",
                            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            titleVisibility: .visible, presenting: removing) { box in
            Button("Delete VM and Keep Workspace", role: .destructive) {
                manager.perform { try await manager.remove(box, trash: false) }
            }
            Button("Delete VM and Move Workspace to Trash", role: .destructive) { trash = true }
        } message: { _ in
            Text("The VM disk, guest logins and memory database will be lost. The portal agent will remain.")
        }
        .alert("Move all workspace files to Trash?", isPresented: $trash) {
            Button("Cancel", role: .cancel) {}
            Button("Move to Trash", role: .destructive) {
                if let box = trashBox { manager.perform { try await manager.remove(box, trash: true) } }
            }
        }
    }
    @State private var trashBox: SandboxMachine?

    private var agents: some View {
        @Bindable var model = manager
        return ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if !manager.local.isEmpty {
                    Text("On this Mac").font(.headline)
                    ForEach(manager.local) { box in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(box.name).font(.headline)
                                Text("\(box.provider) · \(manager.states[box.id] ?? "Checking") · \(connection(box))")
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if !box.configured {
                                Button("Resume Setup") { manager.perform { try await manager.scan(box, guest: false) } }
                            }
                            Menu("Manage") { controls(box) }.fixedSize()
                        }
                        Divider()
                    }
                }
                Text("Create Sandbox").font(.headline)
                if manager.eligible.isEmpty {
                    Text("Create an agent in the portal or choose one that has been offline for five minutes.")
                    if let url = URL(string: dashboard + "/dashboard/agents") { Link("Open Agents in Portal", destination: url) }
                } else {
                    Picker("Agent", selection: $model.selection) {
                        ForEach(manager.eligible) { agent in
                            Text(agent.name + (agent.lastSeen == nil ? " · Never connected" : " · Offline")).tag(agent.id)
                        }
                    }.onChange(of: manager.selection) { takeover = false }
                    Picker("Provider", selection: $model.provider) {
                        Text("Claude Code").tag("claude")
                        Text("Codex").tag("codex")
                    }
                    if let agent = manager.selected, let date = agent.lastSeen {
                        Text("Last seen \(date.formatted()). Connecting this sandbox will block the previous daemon.")
                        Toggle("Reassign this agent", isOn: $takeover)
                    }
                    Text("Ubuntu 24.04 · 4 CPUs · 8 GB RAM · 50 GB sparse disk")
                        .foregroundStyle(.secondary)
                    Text("You'll review missing software on your Mac and inside Ubuntu before installation.")
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.disabled(manager.busy)
    }

    private func connection(_ box: SandboxMachine) -> String {
        guard box.configured else { return "Setup incomplete" }
        guard manager.states[box.id] == "Running", let last = manager.agents.first(where: { $0.device == box.device.uuidString })?.heartbeat,
              last.timeIntervalSinceNow > -300 else { return "Offline" }
        return "Online"
    }

    @ViewBuilder private func controls(_ box: SandboxMachine) -> some View {
        let running = manager.states[box.id] == "Running"
        ForEach(running ? ["Restart","Stop"] : ["Start"], id: \.self) { action in
            Button(action) { manager.perform { try await manager.control(box, action: action) } }
        }
        Button("Show Workspace in Finder") { NSWorkspace.shared.open(box.workspace) }
        Group {
            Button("Open Terminal") { manager.terminal(box) }
            Button("View Logs") { manager.terminal(box, ["journalctl", "-u", "tsq", "-n", "100", "-f"]) }
            browser(box)
        }.disabled(!running)
        Button("Retry Setup") { manager.perform { try await manager.scan(box, guest: false) } }
        Divider()
        Button("Delete Sandbox…", role: .destructive) { removing = box; trashBox = box }
    }

    private func browser(_ box: SandboxMachine) -> some View {
        Link("Open Browser", destination: URL(string: "http://127.0.0.1:\(box.port)/vnc.html")!)
    }

    @ViewBuilder private var checklist: some View {
        Text(manager.step == .mac ? "Mac requirements" : "Ubuntu requirements").font(.headline)
        if let box = manager.current { Text(box.workspace.path).textSelection(.enabled).foregroundStyle(.secondary) }
        ScrollViewReader { scroll in
            List(manager.checks) { item in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        if item.optional && item.install != nil && item.needsInstall {
                            Toggle("", isOn: Binding(get: { manager.optional.contains(item.id) }, set: {
                                if $0 { manager.optional.insert(item.id) } else { manager.optional.remove(item.id) }
                            })).labelsHidden().disabled(manager.busy)
                        }
                        Text(item.id)
                        if item.optional { Text("Optional").foregroundStyle(.secondary) }
                        Spacer()
                        Text(item.state.rawValue.capitalized)
                            .foregroundStyle(item.state == .verified ? Color.green : item.needsInstall ? Color.orange : Color.secondary)
                    }
                    if item.needsInstall || item.state == .failed, let command = item.install {
                        DisclosureGroup("Review command") {
                            Text(command).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                        }
                    }
                }.padding(.vertical, 3).id(item.id)
            }.onChange(of: manager.message) {
                if let item = manager.checks.first(where: { $0.state == .checking || $0.state == .installing }) {
                    scroll.scrollTo(item.id)
                }
            }
        }
        if !manager.busy {
            if !manager.canContinue {
                Text("Resolve required checks, then retry. If Lima is missing, install Homebrew or Lima manually.")
                Link("Lima installation instructions", destination: URL(string: "https://lima-vm.io/docs/installation/")!)
            } else if manager.step == .mac {
                Text("Continuing starts the VM and shares this folder read/write. Only the listed missing or incompatible tools will be installed.")
            } else {
                Text("Ubuntu will update package indexes and install the listed tools as root. The daemon checks for updates hourly.")
            }
        }
    }

    @ViewBuilder private var login: some View {
        if let box = manager.current {
            Text("Sign in to \(box.provider == "codex" ? "Codex" : "Claude Code")").font(.headline)
            Text("Complete login inside the VM. TaskSquad will verify it before connecting \(box.name).")
            Button("Open Login in Terminal") { manager.terminal(box, box.login) }
            Divider()
            Text("Optional accounts").font(.headline)
            Text("Sign in to websites in the sandbox browser. Use Terminal to register the GitHub public key and clone your repository into /root/workspace.")
            HStack {
                browser(box)
                Button("Open Terminal") { manager.terminal(box) }
                Button("Daemon Logs") { manager.terminal(box, ["journalctl", "-u", "tsq", "-n", "100"]) }
            }
            Spacer()
            Text("The agent runs as root inside Ubuntu with unattended tool permissions. It can change files in the shared workspace and will start at Mac login.")
                .foregroundStyle(.secondary)
        }
    }

    private var actions: some View {
        HStack {
            if manager.busy {
                Button("Cancel") { manager.work?.cancel() }
                Spacer()
            } else {
                Button(manager.step == .agents ? "Refresh" : "All Sandboxes") {
                    manager.perform { try await manager.refresh() }
                }
                Spacer()
                if manager.step == .agents, let agent = manager.selected {
                    Button("Check Requirements") { manager.perform { try await manager.begin(agent) } }
                        .disabled(agent.lastSeen != nil && !takeover).buttonStyle(.borderedProminent)
                } else if let box = manager.current {
                    if manager.step == .mac || manager.step == .ubuntu {
                        Button("Retry Checks") { manager.perform { try await manager.scan(box, guest: manager.step == .ubuntu) } }
                        Button(manager.pending.isEmpty ? "Continue" : "Install \(manager.pending.count) and Continue") {
                            manager.perform { try await manager.approve(box) }
                        }.disabled(!manager.canContinue).buttonStyle(.borderedProminent)
                    } else if manager.step == .login {
                        Button("Verify and Connect") { manager.perform { try await manager.connect(box) } }
                            .buttonStyle(.borderedProminent)
                    }
                }
            }
        }
    }
}
