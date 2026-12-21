import AppKit
import SwiftUI
import TaskSquadCore
import TaskSquadDesign
import TaskSquadPortalUI

extension CustomerWorkspaceModel {
    func openSandbox(agent: String, _ openWindow: OpenWindowAction) {
        do { try sandboxManager().open(agent: agent) } catch { self.error = error.localizedDescription }
        ThisMacWindow.show(.sandboxes, openWindow)
    }
}

/// "Sandboxes" in the This Mac window: create a VM for an agent, and manage the current project's.
struct SandboxSection: View {
    @ObservedObject var customer: CustomerWorkspaceModel

    var body: some View {
        // This window can open without the main one, which otherwise restores the sign-in.
        content.task { await customer.restore() }
    }

    @ViewBuilder private var content: some View {
        if customer.profile == nil {
            unavailable("Sign In First", "Sign in to TaskSquad in the main window to create a sandbox.")
        } else if !customer.isMaintainer {
            unavailable("Maintainers Only", "Ask an owner or maintainer of this project to set up its sandboxes.")
        } else if let manager = try? customer.sandboxManager() {
            SandboxWorkspace(manager: manager).id(ObjectIdentifier(manager))
                .navigationSubtitle(customer.teams.first { $0.id == manager.team }?.title ?? "")
        } else {
            unavailable("Check the Server Address", "Sandboxes need a valid HTTPS server address in Settings.")
        }
    }

    private func unavailable(_ title: String, _ message: String) -> some View {
        ContentUnavailableView(title, systemImage: "shippingbox", description: Text(message))
    }
}

struct SandboxWorkspace: View {
    @Bindable var manager: SandboxManager
    /// False in render tests: no polling or commands.
    var live = true

    var body: some View {
        HSplitView {
            List(selection: Binding<SandboxManager.Page?>(get: { manager.page }, set: { if let page = $0 { manager.page = page } })) {
                Label("New Sandbox", systemImage: "plus").tag(SandboxManager.Page.new).accessibilityIdentifier("sandbox-new")
                if !manager.local.isEmpty {
                    Section("On This Mac") {
                        ForEach(manager.local, id: \.device) { box in
                            let status = manager.status(box)
                            Label {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(box.name).lineLimit(1)
                                    Text(status.title).font(.caption).foregroundStyle(.secondary)
                                }
                            } icon: { Image(systemName: "circle.fill").font(.system(size: 8)).foregroundStyle(status.color) }
                            .tag(SandboxManager.Page.box(box.device))
                        }
                    }
                }
            }
            .listStyle(.inset)
            .frame(minWidth: 180, idealWidth: 210, maxWidth: 300, maxHeight: .infinity)
            Group {
                if case .box(let device) = manager.page, let box = manager.local.first(where: { $0.device == device }) {
                    SandboxDetail(manager: manager, box: box).id(device)
                } else { SandboxForm(manager: manager) }
            }
            .safeAreaInset(edge: .top, spacing: 0) { if let error = manager.error { banner(error) } }
            .frame(minWidth: 440, maxWidth: .infinity, maxHeight: .infinity)
        }
        .toolbar {
            Button { manager.perform { try await manager.refresh() } } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                .help("Check the VMs and agents again").disabled(manager.busy)
        }
        .task {
            guard live else { return }
            if manager.current == nil { manager.perform { try await manager.refresh() } }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                await reload()
            }
        }
        // Someone who just created the agent on the web finds it here on return.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if live { Task { await reload() } }
        }
    }

    private func reload() async {
        guard !manager.busy else { return }
        // Notices Lima installed outside the app.
        if manager.lima != .ready { try? await manager.checkLima() }
        try? await manager.loadAgents()
        // A sandbox can break after setup (a tool update, a hook a task added): keep its warning current.
        for box in manager.local where !manager.busy { await manager.checkHealth(box) }
    }

    private func banner(_ error: String) -> some View {
        HStack(alignment: .top) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(error).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button { manager.error = nil } label: { Image(systemName: "xmark") }.buttonStyle(.plain).accessibilityLabel("Dismiss")
        }
        .padding(12).background(.orange.opacity(0.12)).background(.background)
    }
}

extension SandboxManager {
    func status(_ box: SandboxMachine) -> (title: String, color: Color) {
        if current?.device == box.device, busy { return awaitingLogin ? ("Sign-in needed", .orange) : ("Setting up…", .blue) }
        guard box.configured else { return ("Setup incomplete", .orange) }
        guard states[box.id] == "Running" else { return (states[box.id] ?? "Checking…", .gray) }
        if problems[box.id]?.isEmpty == false { return ("Needs repair", .orange) }
        let seen = agents.first { $0.device == box.device.uuidString }?.heartbeat
        return seen.map { $0.timeIntervalSinceNow > -300 } == true ? ("Agent online", .green) : ("Agent offline", .orange)
    }
}

/// Shown while Lima is missing or too old: offers Homebrew if the Mac has it, otherwise Lima's own instructions.
private struct LimaSection: View {
    let manager: SandboxManager

    var body: some View {
        switch manager.lima {
        case .homebrew(let command, let outdated):
            section(outdated) {
                Text(outdated ? "Update it with Homebrew? Running Lima VMs may need a restart afterwards." : "Install it with Homebrew?")
                LabeledContent("Command") { Text(command).font(.system(.body, design: .monospaced)).textSelection(.enabled) }
                HStack {
                    Button(outdated ? "Update with Homebrew" : "Install with Homebrew") { manager.perform { try await manager.installLima() } }
                        .buttonStyle(.borderedProminent).accessibilityIdentifier("sandbox-install-lima")
                    link("Other Ways to Install")
                }
            }
        case .manual(let outdated):
            section(outdated) {
                Text(outdated ? "It wasn't installed with Homebrew, so update it the way you installed it."
                              : "Homebrew isn't on this Mac either. Follow Lima's instructions to install it, then check again.")
                HStack {
                    link("Open Installation Instructions")
                    Button("Check Again") { manager.perform { try await manager.checkLima() } }
                }
            }
        case .ready, nil: EmptyView()
        }
    }

    private func section<Content: View>(_ outdated: Bool, @ViewBuilder content: () -> Content) -> some View {
        Section {
            Label {
                Text(outdated ? "Lima needs an update" : "Lima isn't installed").font(.headline)
                Text("Sandboxes run in Lima 2.2 or later, a free app for running Linux VMs.")
            } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
            content()
        }.disabled(manager.busy)
    }

    private func link(_ title: String) -> some View {
        Link(title, destination: URL(string: "https://lima-vm.io/docs/installation/")!)
    }
}

/// Choose the agent, folder and VM size, then create everything with one button.
private struct SandboxForm: View {
    @Bindable var manager: SandboxManager
    @State private var takeover = false
    @State private var naming = false
    @State private var name = ""

    private static let gigabytes = Int(ProcessInfo.processInfo.physicalMemory / 1_073_741_824)

    var body: some View {
        Form {
            LimaSection(manager: manager)
            Section {
                if manager.eligible.isEmpty {
                    Text(manager.busy ? "Loading agents…" : "No agents are available.").foregroundStyle(.secondary)
                } else {
                    Picker("Agent", selection: $manager.selection) {
                        ForEach(manager.eligible) { agent in
                            Text(agent.name + (agent.lastSeen == nil ? "" : " (offline)")).tag(agent.id)
                        }
                    }.onChange(of: manager.selection) { takeover = false }.accessibilityIdentifier("sandbox-agent")
                }
                if let date = manager.selected?.lastSeen {
                    Toggle(isOn: $takeover) {
                        Text("Move this agent to the sandbox")
                        Text("It last ran elsewhere on \(date.formatted(date: .abbreviated, time: .shortened)). That daemon will stop receiving its tasks.")
                    }
                }
                Picker("Runs with", selection: $manager.provider) {
                    Text("Claude Code").tag("claude")
                    Text("Codex").tag("codex")
                }
                Button("New Agent…") { name = ""; naming = true }.accessibilityIdentifier("sandbox-new-agent")
            } header: { Text("Agent") } footer: {
                Text("Lists agents that have never connected or have been offline for five minutes.").foregroundStyle(.secondary)
            }
            Section {
                LabeledContent("Shared folder") {
                    if let mount = manager.mount { SandboxPath(path: mount) }
                    else { Text("New folder in ~/.tsq/sandbox").foregroundStyle(.secondary) }
                }
                HStack {
                    Button("Choose Folder…") { chooseFolder() }.accessibilityIdentifier("sandbox-choose-folder")
                    if manager.mount != nil { Button("Use New Folder") { manager.choose(nil) } }
                }
                Toggle(isOn: $manager.sshKeys) {
                    Text("Use this Mac's SSH keys")
                    Text("Private keys stay on this Mac, but anything in the sandbox can sign in wherever they work.")
                }.accessibilityIdentifier("sandbox-ssh-keys")
            } header: { Text("Access to This Mac") } footer: {
                Text("The agent can change everything in the shared folder, including scripts and git hooks that later run on your Mac. It can't see your other files.")
                    .foregroundStyle(.secondary)
            }
            Section("Virtual Machine") {
                Stepper("CPUs: \(manager.cpus)", value: $manager.cpus, in: 1...ProcessInfo.processInfo.activeProcessorCount)
                Picker("Memory", selection: $manager.memory) {
                    ForEach([4, 8, 12, 16, 24, 32, 64].filter { $0 <= max(8, Self.gigabytes) }, id: \.self) { Text("\($0) GB") }
                }
                Picker("Disk limit", selection: $manager.disk) {
                    ForEach([25, 50, 100, 200], id: \.self) { Text("\($0) GB") }
                }
            }
            Section {
                ForEach(SandboxDependency.guest.filter(\.optional)) { item in
                    Toggle(isOn: Binding(get: { manager.extras.contains(item.id) }, set: {
                        if $0 { manager.extras.insert(item.id) } else { manager.extras.remove(item.id) }
                    })) {
                        Text(item.id)
                        Text(item.id == "GitHub SSH key" ? "Creates a separate key in the VM for you to add to GitHub. Used for GitHub instead of this Mac's keys."
                                                         : "Connects to the OMLX model server already running on this Mac.")
                    }
                }
                DisclosureGroup("Everything that will be installed") {
                    ForEach(SandboxDependency.guest.filter { $0.install != nil && !$0.optional }) { item in
                        DisclosureGroup(item.id) {
                            Text(item.install ?? "").font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            } header: { Text("Software") } footer: {
                Text("Everything is installed inside the VM, where the agent runs as root without asking for permission. The sandbox starts when you log in to this Mac.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped).disabled(manager.busy)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            HStack {
                if manager.busy { ProgressView().controlSize(.small); Text(manager.message).foregroundStyle(.secondary) }
                Spacer()
                Button("Create Sandbox") {
                    if let agent = manager.selected { manager.perform { try await manager.create(agent) } }
                }
                .buttonStyle(.borderedProminent).controlSize(.large).keyboardShortcut(.defaultAction)
                .disabled(manager.busy || manager.lima != .ready || manager.selected == nil || (manager.selected?.lastSeen != nil && !takeover))
                .accessibilityIdentifier("sandbox-create")
            }.padding(14).background(.bar)
        }
        .alert("New Agent", isPresented: $naming) {
            TextField("Name", text: $name)
            Button("Cancel", role: .cancel) {}
            Button("Create") {
                let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty { manager.perform { try await manager.createAgent(named: name) } }
            }
        } message: { Text("The agent is added to this project.") }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Share"
        panel.message = "Choose a folder to share with the sandbox, such as a project."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        manager.choose(url)
    }
}

private struct SandboxPath: View {
    let path: String
    var body: some View {
        Text((path as NSString).abbreviatingWithTildeInPath).lineLimit(1).truncationMode(.middle).help(path).textSelection(.enabled)
    }
}

/// One sandbox: its setup while that runs, then its controls.
private struct SandboxDetail: View {
    let manager: SandboxManager
    let box: SandboxMachine
    @State private var removing = false
    @State private var trash = false

    private var active: Bool { manager.current?.device == box.device && manager.step != .agents }
    private var running: Bool { manager.states[box.id] == "Running" }
    private var providerName: String { box.provider == "codex" ? "Codex" : "Claude Code" }

    var body: some View {
        Form {
            Section {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(box.name).font(.title2.bold())
                        let status = manager.status(box)
                        Label { Text(status.title) } icon: { Image(systemName: "circle.fill").font(.system(size: 8)).foregroundStyle(status.color) }
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    primary
                }
            }
            LimaSection(manager: manager)
            if !active, let problems = manager.problems[box.id], !problems.isEmpty {
                Section {
                    Label {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Needs repair").bold()
                            Text("Tasks can stall or fail until these are fixed: \(problems.formatted()).").foregroundStyle(.secondary)
                        }
                    } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                    Button("Repair") { setUp() }.disabled(manager.busy)
                }
            }
            if active { progress } else if box.configured { controls; verification } else {
                Section { Text("Setup didn't finish. Resume it to continue from where it stopped.") }
            }
            Section("Configuration") {
                LabeledContent("Runs with", value: providerName)
                LabeledContent("Shared folder") { SandboxPath(path: box.workspace.path) }
                LabeledContent("In the sandbox", value: "/root/workspace")
                LabeledContent("VM name") { Text(box.vm).textSelection(.enabled) }
                    .help("In Terminal: tsq sandbox verify \(box.vm)")
                LabeledContent("Virtual machine", value: "Ubuntu 24.04 · \(box.cpus ?? 4) CPUs · \(box.memory ?? 8) GB memory · \(box.disk ?? 50) GB disk")
                Toggle("Use this Mac's SSH keys", isOn: Binding(get: { box.sshKeys == true }, set: { share in
                    manager.perform { try await manager.shareKeys(box, share) }
                })).disabled(manager.busy)
            }
            Section {
                HStack {
                    if box.configured { Button("Repair") { setUp() }.help("Check every tool and reinstall what's missing") }
                    Spacer()
                    Button("Delete Sandbox…", role: .destructive) { removing = true }
                }.disabled(manager.busy)
            }
        }
        .formStyle(.grouped)
        .confirmationDialog("Delete \(box.name)'s sandbox?", isPresented: $removing, titleVisibility: .visible) {
            Button(box.mount == nil ? "Delete VM and Keep Folder" : "Delete VM", role: .destructive) {
                manager.perform { try await manager.remove(box, trash: false) }
            }
            if box.mount == nil { Button("Delete VM and Move Folder to Trash", role: .destructive) { trash = true } }
        } message: {
            Text("The VM's disk, sign-ins and memory will be lost. The agent stays in your project."
                 + (box.mount.map { " Your folder \($0) will not be changed." } ?? ""))
        }
        .alert("Move all files in the shared folder to the Trash?", isPresented: $trash) {
            Button("Cancel", role: .cancel) {}
            Button("Move to Trash", role: .destructive) { manager.perform { try await manager.remove(box, trash: true) } }
        }
    }

    private func setUp() { manager.perform { try await manager.setUp(box) } }

    @ViewBuilder private var primary: some View {
        if manager.busy {
            if active { Button("Pause") { manager.work?.cancel() }.help("Stop setup. You can resume it later.") }
            else { ProgressView().controlSize(.small) }
        } else if !box.configured || active {
            Button("Resume Setup") { setUp() }.buttonStyle(.borderedProminent).disabled(manager.lima != .ready)
        } else if running {
            Button("Restart") { control("Restart") }
            Button("Stop") { control("Stop") }
        } else {
            Button("Start") { control("Start") }.buttonStyle(.borderedProminent)
        }
    }

    private func control(_ action: String) { manager.perform { try await manager.control(box, action: action) } }

    @ViewBuilder private var progress: some View {
        Section("Setup") {
            stage(.mac, "Prepare this Mac")
            stage(.vm, "Create the VM and mount the folder")
            stage(.ubuntu, "Install tools")
            stage(.login, "Sign in to \(providerName)")
            stage(.connecting, "Connect and start the agent")
        }
        if manager.awaitingLogin {
            Section {
                Text("Sign in to \(providerName) inside the sandbox. Setup continues by itself when you're done.")
                Button("Sign In in Terminal") { manager.terminal(box, box.login) }.buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("sandbox-login")
            }
        }
        if !manager.checks.isEmpty {
            Section {
                DisclosureGroup("Checks") {
                    ForEach(manager.checks) { item in
                        LabeledContent(item.id) {
                            Text(item.state.rawValue.capitalized)
                                .foregroundStyle(item.state == .verified ? Color.green : item.state == .failed ? Color.red : Color.secondary)
                        }
                    }
                }
            }
        }
    }

    private func stage(_ step: SandboxManager.Step, _ title: String) -> some View {
        let now = manager.step == step
        let done = manager.step.rawValue > step.rawValue
        return HStack(spacing: 10) {
            Group {
                if done { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
                else if now && manager.awaitingLogin { Image(systemName: "person.crop.circle.badge.exclamationmark").foregroundStyle(.orange) }
                else if now && manager.busy { ProgressView().controlSize(.small) }
                else if now { Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange) }
                else { Image(systemName: "circle").foregroundStyle(.tertiary) }
            }.frame(width: 20)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).foregroundStyle(done || now ? .primary : .secondary)
                if now && manager.busy {
                    Text(manager.message).font(.callout).foregroundStyle(.secondary)
                    if step == .ubuntu {
                        ProgressView(value: Double(manager.checks.filter { [.verified, .skipped].contains($0.state) }.count),
                                     total: Double(max(1, manager.checks.count)))
                    }
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(done ? "Done" : now ? "In progress" : "Not started")
    }

    private var verification: some View {
        Section {
            HStack {
                if let report = manager.reports[box.id] {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(report.ok ? "All \(report.total) checks passed" : "\(report.names(.failed).count) of \(report.total) checks failed")
                            Text("Verified \(report.date.formatted(date: .abbreviated, time: .shortened))").font(.callout).foregroundStyle(.secondary)
                        }
                    } icon: {
                        Image(systemName: report.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(report.ok ? .green : .orange)
                    }
                } else {
                    Text(running ? "Not verified yet" : "Start the sandbox to verify it.").foregroundStyle(.secondary)
                }
                Spacer()
                Button(manager.reports[box.id] == nil ? "Verify" : "Verify Again") { manager.perform { try await manager.verify(box) } }
                    .disabled(manager.busy || !running).accessibilityIdentifier("sandbox-verify")
            }
            if let report = manager.reports[box.id] {
                ForEach(report.checks.filter { $0.status == .failed }) { row($0) }
                if !report.ok { Text("Repair reinstalls what's missing and reconnects the agent.").font(.callout).foregroundStyle(.secondary) }
                DisclosureGroup("All checks") { ForEach(report.checks) { row($0) } }
            }
        } header: { Text("Verification") } footer: {
            Text("Checks every tool, sign-in and service in the sandbox, and its connection to TaskSquad. Nothing is changed.")
                .foregroundStyle(.secondary)
        }
    }

    private func row(_ check: SandboxReport.Check) -> some View {
        LabeledContent(check.id) {
            switch check.status {
            case .ok: Text("Passed").foregroundStyle(.green)
            case .failed: Text("Failed").foregroundStyle(.red)
            case .skipped: Text("Optional, not set up").foregroundStyle(.secondary)
            }
        }
    }

    private var controls: some View {
        Section("Tools") {
            HStack {
                Button("Show Folder") { NSWorkspace.shared.open(box.workspace) }
                Group {
                    Button("Terminal") { manager.terminal(box) }
                    Button("Logs") { manager.terminal(box, ["journalctl", "-u", "tsq", "-n", "100", "-f"]) }
                    Link("Browser", destination: URL(string: "http://127.0.0.1:\(box.port)/vnc.html")!)
                    Button("Copy Browser Password") { manager.perform { try await manager.copyBrowserPassword(box) } }
                        .disabled(manager.busy)
                        .help("The browser viewer asks for this password.")
                }.disabled(!running)
            }
        }
    }
}
