import AppKit
import SwiftUI
import TaskSquadCore
import TaskSquadMacPlatform
import TaskSquadDesign

@MainActor final class ControlPanelModel: ObservableObject {
    @Published var configuration: DaemonConfiguration?
    @Published var error: String?
    @Published var document = ""
    @Published var savedDocument = ""
    @Published var logFiles: [URL] = []
    @Published var logText = ""
    @Published var selectedLog: URL?
    @Published var loginInProgress = false
    @Published var loginEmail: String?
    @Published var engineRunning = false
    @Published var engineBusy = false
    @Published private(set) var appliedConfiguration: DaemonConfiguration?
    @Published private(set) var appliedDocument: String?
    @Published var engineCanDrain = false
    /// Menu "Pause Pulling": stops new task pickup and lets the Mac sleep (Go: ui.go toggle + wakelock).
    @Published var pullingPaused = false
    @Published var runOnLogin = LaunchAgent().isEnabled
    private let wakeLock = CaffeinateWakeLock()
    var configurationRestartRequired: Bool { engineRunning && appliedDocument != nil && appliedDocument != savedDocument }
    @Published var agentSnapshots: [AgentSnapshot] = []
    @Published var observedAgents: [ObservedAgent] = []
    @Published var selectedAgentID: String?
    @Published var observationDate: Date?
    @Published var observationError: String?
    func observeAgents() async {
        guard !engineRunning, let configuration else { if !observedAgents.isEmpty { observedAgents = [] }; return }
        do {
            let values = try await AgentObservation.read(port: configuration.ui.port)
            guard !engineRunning else { return }
            terminals.managedClient = ManagedTerminalClient(port: configuration.hooks.port)
            terminals.managedSessions = values.filter { !$0.session.isEmpty && !$0.taskID.isEmpty }.reduce(into: [:]) {
                $0[$1.session] = ManagedTerminalTarget(agentID: $1.id, taskID: $1.taskID, session: $1.session)
            }
            let visible = values.filter { value in configuration.agents.contains { $0.id == value.id } }
            if observedAgents != visible { observedAgents = visible }
            // The timestamp only matters while it is shown; refresh it on change or after a minute.
            if observationDate == nil || observationError != nil || Date().timeIntervalSince(observationDate!) > 60 { observationDate = Date() }
            if observationError != nil { observationError = nil }
        } catch {
            if !observedAgents.isEmpty { observedAgents = [] }
            if observationError == nil { observationError = "Existing daemon is unavailable" }
            if observationDate != nil { observationDate = nil }
            terminals.managedSessions = [:]
            terminals.managedClient = nil
        }
    }
    func applyNativeSnapshots(_ snapshots: [AgentSnapshot]) {
        // Assign only on change: every assignment republishes and redraws the toolbar.
        if agentSnapshots != snapshots { agentSnapshots = snapshots }
        if !observedAgents.isEmpty { observedAgents = [] }
        terminals.managedClient = appliedConfiguration.map { ManagedTerminalClient(port: $0.hooks.port) }
        terminals.managedSessions = snapshots.filter { !$0.sessionID.isEmpty && !$0.taskID.isEmpty }.reduce(into: [:]) {
            let session = "tsq-" + $1.sessionID
            $0[session] = ManagedTerminalTarget(agentID: $1.id, taskID: $1.taskID, session: session)
        }
    }
    func cancelAgent(_ id: String) async { await engine?.cancelAgent(id); agentSnapshots = await engine?.snapshots() ?? [] }

    let terminals = TerminalWorkspaceModel()
    let updates: UpdateModel
    let paths: TaskSquadPaths
    let configurationURL: URL
    private var watcher: ConfigurationWatcher?
    private var loginTask: Task<Void, Never>?
    private var engine: DaemonEngine?
    private var snapshotTask: Task<Void, Never>?
    private var authentication: Authentication?
    private var authenticationKey: (url: String, key: String)?

    /// Shared between manual sign-in and the running engine's own token
    /// refresh so both go through one actor's pending/credentialGeneration
    /// state — separate Authentication instances would each think they're the
    /// only writer of the (single, shared) Keychain entries, letting one
    /// silently revert what the other just wrote.
    private func sharedAuthentication() -> Authentication {
        let url = configuration?.server.url ?? "https://api.tasksquad.ai"
        let key = configuration?.firebase.apiKey ?? ""
        if let authentication, authenticationKey?.url == url, authenticationKey?.key == key { return authentication }
        let created = Authentication(apiURL: url, firebaseAPIKey: key)
        authentication = created; authenticationKey = (url, key)
        return created
    }

    init(paths: TaskSquadPaths = .init(), loadSavedAccount: Bool = true, updates: UpdateModel? = nil) {
        self.paths = paths
        self.updates = updates ?? UpdateModel()
        let args = CommandLine.arguments
        if let index = args.firstIndex(of: "--config"), args.indices.contains(index + 1), !args[index + 1].hasPrefix("-") {
            configurationURL = URL(fileURLWithPath: args[index + 1])
        } else { configurationURL = paths.config }
        self.updates.host = .init(hold: { [weak self] in await self?.holdForUpdate() ?? true },
                                  release: { [weak self] in await self?.releaseAfterFailedUpdate() },
                                  reopen: {
            let arguments = Array(CommandLine.arguments.dropFirst())
            try MacAppUpdater.reopenAfterExit(bundle: Bundle.main.bundleURL, arguments: arguments)
            NSApp.quitFromTask()
        })
        // An unfamiliar executable may need Keychain authorization. Account
        // display must never block window creation or trigger that prompt.
        if loadSavedAccount {
            Task { [weak self] in
                let email = await Task.detached { try? KeychainCredentialStore().readWithoutPrompt(.email) }.value
                if self?.loginEmail == nil { self?.loginEmail = email }
            }
        }
    }

    func load() async {
        let url = configurationURL
        do {
            let (configuration, text) = try await Task.detached {
                (try DaemonConfiguration.load(from: url), try String(contentsOf: url, encoding: .utf8))
            }.value
            self.configuration = configuration
            // Only advance savedDocument when there are no unsaved local edits.
            // Otherwise an external change (another process, a text editor) would
            // silently become the new "original" and defeat save()'s conflict check.
            if document == savedDocument { document = text; savedDocument = text }
            error = nil
            if watcher == nil {
                watcher = try ConfigurationWatcher(url: url) { [weak self] result in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        switch result {
                        case .success: await self.load()
                        case .failure(let error): self.error = error.localizedDescription
                        }
                    }
                }
            }
        } catch { self.error = error.localizedDescription }
    }

    func save() async {
        let text = document, url = configurationURL, original = savedDocument
        do {
            try await Task.detached {
                _ = try DaemonConfiguration.parse(text)
                let existing = try String(contentsOf: url, encoding: .utf8)
                guard existing == original else { throw ConfigurationError("Configuration changed on disk. Reload before saving.") }
                let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
                try Data(text.utf8).write(to: url, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: attributes[.posixPermissions] ?? 0o600], ofItemAtPath: url.path)
            }.value
            savedDocument = text
            await load()
        } catch { self.error = error.localizedDescription }
    }

    func revealConfiguration() { NSWorkspace.shared.activateFileViewerSelecting([configurationURL]) }
    func signIn() {
        guard !loginInProgress else { return }
        loginInProgress = true
        let dashboardURL = configuration?.dashboardURL ?? "https://tasksquad.ai"
        let auth = sharedAuthentication()
        loginTask = Task {
            defer { loginInProgress = false; loginTask = nil }
            do {
                let flow = try await LoginFlow.begin(dashboardURL: dashboardURL)
                NSWorkspace.shared.open(flow.browserURL)
                let callback = try await flow.result()
                try await auth.acceptLogin(idToken: callback.idToken, refreshToken: callback.refreshToken, email: callback.email)
                loginEmail = callback.email
                error = nil
            } catch where isCancellation(error) { }
            catch { self.error = error.localizedDescription }
        }
    }
    func cancelLogin() { loginTask?.cancel() }
    func startEngine() async {
        guard !engineBusy, !engineRunning, let configuration else { return }
        let text = savedDocument
        engineBusy = true
        defer { engineBusy = false }
        await startEngineInternal(configuration, document: text)
    }
    private func startEngineInternal(_ configuration: DaemonConfiguration, document: String) async {
        // Same daemon log as Go's tray app (and the headless tsq).
        Log.configure(logs: paths.logs) { FileHandle.standardOutput.write(Data($0.utf8)) }
        let email = await Task.detached { (try? KeychainCredentialStore().readWithoutPrompt(.email)) ?? "" }.value
        Log.daemonStarting(configuration, version: Bundle.main.object(forInfoDictionaryKey: "TSQVersion") as? String ?? "dev", email: email)
        let candidate = DaemonEngine(configuration: configuration, paths: paths, tokens: sharedAuthentication(), onError: { [weak self] message in
            Task { @MainActor [weak self] in
                self?.error = message
                if message == CredentialError.accessRevoked.localizedDescription { self?.loginEmail = nil }
            }
        }, onKill: {
            // Everything is closed already; a normal quit could still wait on the network.
            UserDefaults.standard.synchronize()
            exit(0)
        })
        do {
            try await candidate.start()
            engine = candidate
            appliedConfiguration = configuration
            appliedDocument = document
            engineRunning = true
            error = nil
            Log.info("Running — waiting for tasks...")
            await candidate.setPullingPaused(pullingPaused)
            if !pullingPaused { wakeLock.acquire() }
            // Go registers run-on-boot once, on the first successful daemon start.
            if (try? LaunchAgent().enableOnFirstRun(executable: Self.loginExecutable, paths: paths)) != nil { runOnLogin = LaunchAgent().isEnabled }
            snapshotTask = Task {
                while !Task.isCancelled {
                    applyNativeSnapshots(await candidate.snapshots())
                    let canDrain = await candidate.canDrain(); if engineCanDrain != canDrain { engineCanDrain = canDrain }
                    do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                }
            }
        } catch { self.error = error.localizedDescription }
    }
    func drainAndRestart() async {
        guard !engineBusy, configurationRestartRequired, let configuration else { return }
        let text = savedDocument
        engineBusy = true
        defer { engineBusy = false }
        guard await engine?.drain() == true else {
            error = "Finish active tasks and close Portals before restarting with this configuration. No work was stopped."
            return
        }
        await engine?.stop()
        snapshotTask?.cancel(); await snapshotTask?.value; snapshotTask = nil
        engine = nil; engineRunning = false; agentSnapshots = []; engineCanDrain = false
        terminals.managedSessions = [:]; terminals.managedClient = nil
        appliedConfiguration = nil; appliedDocument = nil
        await startEngineInternal(configuration, document: text)
    }
    /// Stops task pickup for an update. False while a task or Portal is active.
    private func holdForUpdate() async -> Bool {
        guard !engineBusy else { return false }
        guard engineRunning, let engine else { return true }
        engineBusy = true
        defer { engineBusy = false }
        return await engine.drain()
    }
    /// A drained engine can't resume polling, so start a fresh one.
    private func releaseAfterFailedUpdate() async {
        guard engineRunning else { return }
        await stopEngine()
        await startEngine()
    }
    func stopEngine() async {
        guard !engineBusy else { return }
        engineBusy = true
        defer { engineBusy = false }
        await engine?.stop()
        // Await the poll loop's exit before touching agentSnapshots: cancelling it
        // only requests cancellation, it doesn't interrupt an in-flight snapshot
        // fetch, which could otherwise resolve after (and overwrite) the reset below.
        snapshotTask?.cancel()
        await snapshotTask?.value
        snapshotTask = nil
        agentSnapshots = []
        terminals.managedSessions = [:]
        terminals.managedClient = nil
        appliedConfiguration = nil
        appliedDocument = nil; engineCanDrain = false
        engine = nil
        engineRunning = false
        wakeLock.release()
    }

    /// The bundle's executable, as Go registers its own binary in the LaunchAgent.
    static var loginExecutable: String { Bundle.main.executableURL?.path ?? CommandLine.arguments[0] }

    func togglePulling() async {
        pullingPaused.toggle()
        await engine?.setPullingPaused(pullingPaused)
        if pullingPaused || !engineRunning { wakeLock.release() } else { wakeLock.acquire() }
    }

    func toggleRunOnLogin() {
        do {
            if LaunchAgent().isEnabled { try LaunchAgent().disable() } else { try LaunchAgent().enable(executable: Self.loginExecutable) }
        } catch { self.error = error.localizedDescription }
        runOnLogin = LaunchAgent().isEnabled
    }

    func logout() async {
        await stopEngine()
        do { try await sharedAuthentication().logout(); loginEmail = nil } catch { self.error = error.localizedDescription }
    }

    /// "1 running · 2 idle · 0 waiting" (Go: ui.statsLabel, without the last-pull time).
    var statsLabel: String {
        let modes = agentSnapshots.map(\.mode)
        return "\(modes.filter { $0 == .running }.count) running · \(modes.filter { $0 == .idle }.count) idle · \(modes.filter { $0 == .waitingInput }.count) waiting"
    }
    func forcePoll() async { await engine?.forcePoll() }
    func shutdown() async {
        terminals.detach()
        cancelLogin()
        await loginTask?.value
        // A launch operation contains only short startup awaits, so wait for it
        // before terminating; otherwise the new engine could outlive this cleanup.
        while engineBusy { try? await Task.sleep(for: .milliseconds(20)) }
        await stopEngine()
    }
    func refreshLogs() async {
        let roots = [paths.logs, paths.tasks]
        logFiles = await Task.detached {
            let keys: [URLResourceKey] = [.isRegularFileKey, .contentModificationDateKey]
            return roots.flatMap { root -> [URL] in
                guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys,
                    options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [] }
                return enumerator.compactMap { $0 as? URL }
            }.filter {
                ["log", "jsonl", "json", "md", "markdown"].contains($0.pathExtension.lowercased()) && (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            }.sorted { $0.lastPathComponent > $1.lastPathComponent }
        }.value
    }
    func readLog(_ url: URL?) async {
        selectedLog = url
        guard let url else { logText = ""; return }
        do {
            let text = try await Task.detached {
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                let size = try handle.seekToEnd()
                let limit: UInt64 = 512 * 1024
                try handle.seek(toOffset: size > limit ? size - limit : 0)
                let data = try handle.readToEnd() ?? Data()
                return (size > limit ? "Showing the last 512 KiB.\n\n" : "") + String(decoding: data, as: UTF8.self)
            }.value
            if selectedLog == url { logText = text }
        } catch { self.error = error.localizedDescription }
    }
}

enum PanelSection: String, CaseIterable, Identifiable {
    case agents = "Local Agents", sandboxes = "Sandboxes", sessions = "Sessions", tasks = "Local Tasks"
    case logs = "Logs", configuration = "Configuration", tools = "Tools"
    var id: String { rawValue }
    var icon: LucideIcon {
        switch self {
        case .agents: .bot
        case .sandboxes: .package
        case .sessions: .terminal
        case .tasks: .listChecks
        case .logs: .scrollText
        case .configuration: .fileCog
        case .tools: .wrench
        }
    }
}

/// Content for the sidebar's "This Mac" group: the local daemon's agents,
/// tmux sessions, task journals, logs, and configuration.
struct LocalSectionView: View {
    @ObservedObject var model: ControlPanelModel
    var section: PanelSection
    var isActive = true
    var body: some View {
        VStack(spacing: 0) {
            if let error = model.error { ErrorBanner(message: error) { model.error = nil } }
            detail.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .task(id: isActive) {
            guard isActive else { return }
            while !Task.isCancelled {
                await model.observeAgents()
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
        }
    }

    @ViewBuilder private var detail: some View {
        switch section {
        case .agents:
            AgentWorkspace(model: model) { pane in
                model.terminals.attach(pane)
                NotificationCenter.default.post(name: .showLocalSection, object: PanelSection.sessions)
            }
        case .configuration:
            VStack(alignment: .leading, spacing: 0) {
                Text(model.configurationURL.path).font(Theme.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                    .padding(.horizontal, 20).padding(.vertical, 10)
                TextEditor(text: $model.document).font(Theme.monoSmall)
                    .scrollContentBackground(.hidden).padding(8)
                    .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.radius, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous).strokeBorder(Theme.border))
                    .padding(.horizontal, 20)
                    .accessibilityLabel("Configuration file")
                if model.configurationRestartRequired {
                    HStack(spacing: 12) {
                        Text("Saved settings differ from the running daemon. Active tasks and Portals must finish before applying them.")
                            .font(Theme.caption).foregroundStyle(Theme.mutedForeground)
                        Spacer()
                        Button("Drain and Restart") { Task { await model.drainAndRestart() } }
                            .buttonStyle(.glassProminent).disabled(model.engineBusy || !model.engineCanDrain)
                    }.padding(.horizontal, 20).padding(.top, 12)
                }
                HStack {
                    Spacer()
                    Button("Discard Changes") { model.document = model.savedDocument }
                        .disabled(model.document == model.savedDocument)
                    Button("Save") { Task { await model.save() } }.buttonStyle(.glassProminent).keyboardShortcut("s")
                        .disabled(model.document == model.savedDocument).help("Save configuration (⌘S)")
                }.padding(20)
            }
            .toolbar {
                ToolbarItemGroup {
                    Button { Task { await model.load() } } label: { Label("Reload from Disk", systemImage: "arrow.clockwise") }.help("Reload from disk")
                    Button { model.revealConfiguration() } label: { Label("Show in Finder", systemImage: "folder") }.help("Show in Finder")
                }
            }
        case .tasks:
            TaskWorkspace(model: model)
        case .logs:
            HSplitView {
                List(selection: $model.selectedLog) {
                    ForEach(model.logFiles.filter { $0.pathExtension == "log" }, id: \.self) { url in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(url.lastPathComponent).font(Theme.body.weight(.medium)).lineLimit(1).truncationMode(.middle)
                            Text(url.deletingLastPathComponent().lastPathComponent).font(Theme.caption).foregroundStyle(.secondary)
                        }.padding(.vertical, 2).tag(url)
                    }
                }
                .listStyle(.inset)
                .overlay {
                    if model.logFiles.filter({ $0.pathExtension == "log" }).isEmpty {
                        ContentUnavailableView("No Logs Yet", systemImage: "doc.text", description: Text("Logs appear after the daemon runs a task."))
                    }
                }
                .frame(minWidth: 220, idealWidth: 260, maxWidth: 340, maxHeight: .infinity)
                if let url = model.selectedLog { DocumentPreview(url: url).id(url) }
                else { EmptyState(icon: .scrollText, title: "Read your agent's activity", message: "Select a log or task journal. New output appears automatically.") }
            }
            .task {
                while !Task.isCancelled { await model.refreshLogs(); do { try await Task.sleep(for: .seconds(2)) } catch { return } }
            }
        case .sandboxes:
            EmptyView() // Needs the signed-in project, so ThisMacWindow shows SandboxSection.
        case .sessions:
            TerminalWorkspace(model: model.terminals)
        case .tools:
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Card {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("Daemon account").font(Theme.headline)
                            if let email = model.loginEmail { row("Signed in", email) }
                            if model.loginInProgress {
                                HStack { ProgressView().controlSize(.small); Text("Waiting for browser sign-in").foregroundStyle(Theme.mutedForeground); Spacer(); Button("Cancel") { model.cancelLogin() } }
                            } else if model.loginEmail == nil { Button("Sign In…") { model.signIn() }.buttonStyle(.glassProminent) }
                            Text("The local daemon signs in separately from the project workspace.").font(Theme.caption).foregroundStyle(Theme.mutedForeground)
                        }
                    }
                    Card {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("Paths").font(Theme.headline)
                            row("Configuration", model.configurationURL.path)
                            row("Logs", model.paths.logs.path)
                            if let config = model.configuration {
                                row("API", config.server.url)
                                row("Hooks port", String(config.hooks.port))
                                row("Poll interval", "\(config.server.pollInterval) seconds")
                            }
                            HStack {
                                Button { NSWorkspace.shared.open(model.paths.logs) } label: { Label("Open Logs in Finder", systemImage: "folder") }
                                if model.engineRunning { Button { Task { await model.forcePoll() } } label: { Label("Poll Now", systemImage: "arrow.clockwise") } }
                            }
                        }
                    }
                    Card {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("Supervisor").font(Theme.headline)
                            row("Supervisor", model.configuration?.supervisor?.command ?? "Not configured")
                            row("Dreamer", model.configuration?.dreamer?.command ?? "Uses supervisor command")
                            row("Dreaming window", "\(model.configuration?.dreamer?.windowStart.nonEmpty ?? "01:00") – \(model.configuration?.dreamer?.windowEnd.nonEmpty ?? "05:00")")
                        }
                    }
                }.padding(20).frame(maxWidth: 720, alignment: .leading).frame(maxWidth: .infinity, alignment: .leading)
            }.textSelection(.enabled)
        }
    }
    private func row(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label).font(Theme.body).foregroundStyle(Theme.mutedForeground).frame(width: 130, alignment: .leading)
            Text(value).font(Theme.body).foregroundStyle(Theme.foreground).lineLimit(2)
        }
    }
}

extension Notification.Name {
    /// Posted with a `PanelSection` to switch the main window's selection.
    static let showLocalSection = Notification.Name("ai.tasksquad.showLocalSection")
}

private extension String { var nonEmpty: String? { isEmpty ? nil : self } }
