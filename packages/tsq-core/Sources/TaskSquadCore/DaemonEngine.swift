import Foundation

public struct AgentSnapshot: Sendable, Identifiable, Equatable {
    public let id: String
    public let name: String
    public let mode: AgentMode
    public let taskID: String
    public let sessionID: String
}

public actor DaemonEngine {
    private struct AgentRuntime {
        let configuration: DaemonConfiguration.Agent
        let provider: ProviderKind
        var state = AgentState()
        var output = TaskOutput()
        var artifacts: RunArtifacts?
        var completionOverride: CompletionStatus?
        var serverClosed = false
        var cleanupTimer: Task<Void, Never>?
        var resetRequested = false
        /// Server auto-closed after a paused reply: reset without posting a close.
        var autoClosed = false
        /// A hook, cancel or terminal close has claimed this task's completion.
        var completionRequested = false
        var tmux: TmuxTaskSession?
        var hookMessage = ""
        var transcriptPath = ""
        var terminalCapture = ""
        var lastPrompt = ""
        var codexThread = ""
        var codexTurns: Set<String> = []
        /// Session report inputs: when the session opened, and what the engine typed.
        var sessionOpenedAt: Date?
        var typedTurns = 0
        var typedSkills: [String] = []
        /// Last bytes a pipe provider wrote to stderr; explains a failed exit.
        var stderrTail = Data()
        /// Last meaningful task event (start, notification); the supervisor's inactivity clock.
        var lastActivityAt: Date?
        /// Live terminal relay for the web/iOS task view (Go: Agent.relayConn).
        var relay: (any WebSocketConnection)?
        var relayInput: Task<Void, Never>?
        /// Live status line sent to the relay from lifecycle hooks, at most every
        /// LiveStatus.minInterval; the latest line wins (Go: Agent.status*).
        var statusSent = ""
        var statusNext = ""
        var statusAt: ContinuousClock.Instant?
        var statusFlush: Task<Void, Never>?
        var statusTurn = LiveStatus.Turn()
        /// When the CLI last reported a prompt starting, so a turn end can tell a
        /// queued follow-up already began (Go: AgentState.promptStartedAt).
        var promptStartedAt: ContinuousClock.Instant?
        /// Set with a `.detached` result: the resumed spawn never got going, so the
        /// server should drop the provider session and replay the thread next time.
        var detachResumeFailed = false
        /// A graph step: the graph retries it itself, so it is never left waiting for a reply.
        var isGraphTask = false
        /// A pipe provider (Pi) reported a finished turn; its exit posts the reply and detaches.
        var pipeTurnEnded = false
        var pipeTurnTranscript = ""
        init(configuration: DaemonConfiguration.Agent) {
            self.configuration = configuration
            provider = ProviderKind.detect(command: configuration.command, override: configuration.provider)
        }
    }
    private let configuration: DaemonConfiguration
    private let paths: TaskSquadPaths
    private let api: WorkerAPI
    private let tokens: any TokenProvider
    private let environment: [String: String]
    private let tmux: TmuxConnection
    private let timing: InteractiveTiming
    private let onError: @Sendable (String) -> Void
    /// A kill switch stopped this daemon and its sessions are closed: the process must end now.
    private let onKill: @Sendable () async -> Void
    private var killed = false
    private var agents: [String: AgentRuntime] = [:]
    private var order: [String] = []
    private var deviceID = ""
    private func serverID(_ runtime: String) -> String { agents[runtime]?.configuration.id ?? runtime }
    private var runtimeKeys: [String] { order + agents.keys.filter { $0 != serverID($0) } }
    private var tasks: [String: Task<Void, Never>] = [:]
    private var daemonLock: DaemonLock?
    private var poller: BatchPoller?
    private var portals: PortalHost?
    private var portalTasks: [String: Task<Void, Never>] = [:]
    private var resourceSync: ResourceSync?
    private var orphanSweep: OrphanSweep?
    private var supervisor: Supervisor?
    private var dreamer: Dreamer?
    private let analytics: Analytics
    /// Live session analytics keyed "agent/task" (Go: metrics registry).
    private var lifecycles: [String: SessionLifecycle] = [:]
    private var hookServer: LocalHTTPServer?
    private var startedAt = ContinuousClock.now
    private var running = false
    /// "Pause Pulling": heartbeats continue (agents stay online) but no new task is taken.
    public private(set) var pullingPaused = false
    private var stopping = false

    public init(configuration: DaemonConfiguration, paths: TaskSquadPaths = .init(),
                tokens: (any TokenProvider)? = nil, transport: any HTTPTransport = NativeHTTPTransport(),
                environment: [String: String] = ProcessInfo.processInfo.environment,
                tmux: TmuxConnection = TmuxConnection(), timing: InteractiveTiming = InteractiveTiming(),
                appVersion: String = "", analytics: Analytics? = nil, relayServerURL: String? = nil,
                onError: @escaping @Sendable (String) -> Void = { _ in },
                onKill: @escaping @Sendable () async -> Void = { }) {
        self.configuration = configuration; self.paths = paths
        api = WorkerAPI(baseURL: configuration.server.url, transport: transport)
        self.tokens = tokens ?? Authentication(transport: transport, apiURL: configuration.server.url, firebaseAPIKey: configuration.firebase.apiKey)
        self.environment = environment; self.tmux = tmux; self.timing = timing; self.onError = onError; self.onKill = onKill
        // Opt-in: [analytics] enabled with an api_key (Go: analytics.Init).
        self.analytics = analytics ?? Analytics(enabled: configuration.analytics.enabled, apiKey: configuration.analytics.apiKey,
                                                deviceID: (try? paths.deviceID()) ?? "", appVersion: appVersion, transport: transport)
        self.appVersion = appVersion
        self.relayServerURL = relayServerURL ?? configuration.server.url
        sessionAuth = AgentSessionAuth(paths: paths)
    }
    /// Where the TerminalRelay lives: the API server (tests point it elsewhere).
    private let relayServerURL: String
    private let appVersion: String
    private var hookCapability = ""
    /// TSQ_AGENT_TOKEN credentials of running sessions (Go: sessionauth.Default()).
    private let sessionAuth: AgentSessionAuth

    public func start() async throws {
        guard !running, !stopping else { return }
        guard Set(configuration.agents.map(\.id)).count == configuration.agents.count else {
            throw ConfigurationError("Each configured agent must have a unique ID")
        }
        let lock = try DaemonLock(paths: paths)
        deviceID = try paths.deviceID()
        let runtimes = configuration.agents.map { AgentRuntime(configuration: $0) }
        // Always listen, as Go does: stdout agents use it too (`tsq send-image`,
        // `tsq report`, supervisor verdicts, Portal-triggered supervisor runs).
        guard let port = UInt16(exactly: configuration.hooks.port), port > 0 else {
            throw ConfigurationError("hooks.port must be between 1 and 65535")
        }
        hookCapability = try LocalHookAuth.loadOrCreate(port: Int(port), paths: paths)
        let server = try LocalHTTPServer(port: port) { [weak self] request in
            await self?.handleHook(request) ?? .init(status: 503)
        }
        do { _ = try await server.start() } catch {
            throw ConfigurationError("Could not listen for provider hooks on 127.0.0.1:\(port): \(error.localizedDescription). Quit any other TaskSquad daemon using this port.")
        }
        hookServer = server
        Log.info("[hooks] Server listening on http://127.0.0.1:\(port)")
        daemonLock = lock
        running = true
        analytics.track("daemon_start", ["version": .string(appVersion)])
        startedAt = .now
        agents = Dictionary(uniqueKeysWithValues: runtimes.map { ($0.configuration.id, $0) })
        order = configuration.agents.map(\.id)
        let poller = BatchPoller(api: api, tokens: tokens, pollInterval: configuration.server.pollInterval,
            entries: { [weak self] in await self?.heartbeatEntries() ?? [] },
            receive: { [weak self] response in await self?.heartbeat(response) },
            onError: { [weak self] error in self?.onError(error.localizedDescription) }, // BatchPoller logs Go's wording
            track: { [analytics] event, properties in analytics.track(event, properties) })
        self.poller = poller
        portals = PortalHost(serverURL: configuration.server.url, tmux: tmux, environment: environment, timing: timing, tokens: tokens,
            post: { [weak self] agentID, path, body in
                guard let self else { throw CancellationError() }
                return try await self.post(agentID: agentID, path: path, body: body)
            },
            log: { [weak self] message in self?.fail(message) })
        // Before the first poll, so a new agent's first task already sees AGENTS.md.
        AgentsFile.ensureAll(agents: configuration.agents, paths: paths)
        await poller.start()
        // Server-managed skills, sub-agents and commands (Go: skills/agents/commands StartSync).
        let sync = ResourceSync(api: api, tokens: tokens, paths: paths, agents: configuration.agents) { [weak self] message in self?.fail(message) }
        resourceSync = sync
        await sync.start()
        // Startup + hourly cleanup of task sessions the server closed (Go: orphan.New(...).Run()).
        // Like Go, failures are only logged; a missed sweep retries next hour.
        let sweep = OrphanSweep(api: api, tokens: tokens, tmux: tmux,
                                tracked: { [weak self] name in await self?.ownsTmuxSession(name) ?? true }) { message in Log.error(message) }
        orphanSweep = sweep
        await sweep.start()
        // Disabled (but still answering hooks) without [supervisor] or when its CLI is not on PATH.
        let executableDir = URL(fileURLWithPath: CommandLine.arguments.first ?? "").deletingLastPathComponent().path
        let supervisor = Supervisor(command: configuration.supervisor?.command, searchPath: environment["PATH"] ?? "",
            daemonBinDir: executableDir, paths: paths, tmux: tmux,
            post: { [weak self] agentID, path, body in
                guard let self else { throw CancellationError() }
                return try await self.post(agentID: agentID, path: path, body: body)
            },
            attachScreenshot: { [api, tokens] agentID, sessionID, messageID, png in
                try await ArtifactUploader(api: api, tokens: tokens, agentID: agentID)
                    .attach(sessionID: sessionID, messageID: messageID, filename: "supervisor-snapshot.png", data: png, imageMIMEType: "image/png")
            },
            screenshot: { [tmux] session in try? await TerminalScreenshot.capture(session: session, tmux: tmux) },
            track: { [analytics] event, properties in analytics.track(event, properties) })
        self.supervisor = supervisor
        await supervisor.start { [weak self] in await self?.supervisedAgents() ?? [] }
        // Nightly Dreaming per project (Go: dreamer.New(cfg).Monitor).
        let dreamer = Dreamer(configuration: configuration, searchPath: environment["PATH"] ?? "", daemonBinDir: executableDir, paths: paths, tmux: tmux,
            post: { [weak self] agentID, path, body in
                guard let self else { throw CancellationError() }
                return try await self.post(agentID: agentID, path: path, body: body)
            },
            get: { [weak self] agentID, path in
                guard let self else { throw CancellationError() }
                return try await self.get(agentID: agentID, path: path)
            })
        self.dreamer = dreamer
        await dreamer.start(agents: configuration.agents.map { DreamAgent(agentID: $0.id, workDir: $0.workDir, name: $0.name) })
    }

    private func supervisedAgents() -> [SupervisedAgent] {
        runtimeKeys.compactMap { id in
            guard let agent = agents[id] else { return nil }
            return SupervisedAgent(name: agent.configuration.name, agentID: agent.configuration.id, mode: agent.state.mode.rawValue, taskID: agent.state.taskID,
                                   tmuxSession: agent.tmux?.name ?? "", sessionID: agent.state.sessionID, workDir: agent.configuration.workDir,
                                   logPath: agent.artifacts?.logURL.path ?? "", lastActivityAt: agent.lastActivityAt)
        }
    }

    public func stop() async {
        guard !stopping, running || daemonLock != nil else { return }
        stopping = true; running = false
        await poller?.stop(); poller = nil
        await resourceSync?.stop(); resourceSync = nil
        await orphanSweep?.stop(); orphanSweep = nil
        await supervisor?.stop(); supervisor = nil
        await dreamer?.stop(); dreamer = nil
        await analytics.flush()
        // Close live portals so their tmux sessions and relay sockets don't
        // outlive the engine (Go: CloseActivePortal on shutdown).
        await portals?.closeAll()
        for task in portalTasks.values { await task.value }
        portalTasks.removeAll(); portals = nil
        let active = Array(tasks.values)
        for task in active { task.cancel() }
        for task in active { await task.value }
        tasks.removeAll()
        await hookServer?.stop(); hookServer = nil
        daemonLock = nil
        stopping = false
    }

    /// Stops new task claims only when every task and Portal has fully drained.
    /// The caller may then stop the engine without cancelling user work.
    public func drain() async -> Bool {
        guard running, !stopping, tasks.isEmpty, portalTasks.isEmpty,
              agents.values.allSatisfy({ $0.state.mode == .idle && $0.state.sessionID.isEmpty }) else { return false }
        running = false
        await poller?.stop(); poller = nil
        return true
    }

    public func canDrain() -> Bool {
        running && !stopping && tasks.isEmpty && portalTasks.isEmpty
            && agents.values.allSatisfy { $0.state.mode == .idle && $0.state.sessionID.isEmpty }
    }

    public func cancelAgent(_ id: String) async {
        guard let task = tasks[id] else { return }
        agents[id]?.completionOverride = .cancelled
        task.cancel()
        await task.value
    }

    public func forcePoll() async { await poller?.forcePoll() }
    public func setPullingPaused(_ paused: Bool) {
        pullingPaused = paused
        for id in order { Log.info("[\(name(id))] Pulling \(paused ? "paused" : "resumed")") }
    }
    /// Re-syncs skills, sub-agents and commands now (Go: Syncer.ForceSync).
    /// Starts Claude Code as the graph role's sub-agent (`claude --agent <name>`) so the identity and its
    /// tool limits apply to the whole session. Empty (fall back to the worker's Skills instruction) when the
    /// CLI is not Claude Code or the sub-agent is not installed in this work directory yet.
    static func graphSubAgent(role: String) -> String? {
        switch role {
        // Reconciliation needs process and baseline inspection unavailable to the grader.
        case "grade", "project": "tsq-graph-grader"
        // Scheduled progress reports only read the supplied graph context.
        case "report": "tsq-graph-reporter"
        case "execute", "undo", "continue": "tsq-graph-executor"
        // Planning steps propose bounded actions and never execute them.
        case "decompose", "plan", "merge": "tsq-graph-planner"
        // Every other graph step delivered through the inbox (repair, reconcile).
        default: role.isEmpty ? nil : "tsq-graph-agent"
        }
    }

    static func graphAgentArguments(provider: ProviderKind, task: JSONValue, workDir: String) -> [String] {
        guard provider == .claudeCode, let role = task["graph"]?["role"]?.string, let name = graphSubAgent(role: role) else { return [] }
        let file = URL(fileURLWithPath: workDir).appendingPathComponent(".claude/agents/\(name).md").path
        guard FileManager.default.fileExists(atPath: file) else { return [] }
        return ["--agent", name]
    }

    /// Fallback identity text read from whichever harness directory the sub-agent sync wrote it to.
    static func graphIdentityText(task: JSONValue, workDir: String) -> String? {
        guard let role = task["graph"]?["role"]?.string, let name = graphSubAgent(role: role) else { return nil }
        for base in [".claude", ".agents", ".agent", ".pi", ".forge"] {
            let url = URL(fileURLWithPath: workDir).appendingPathComponent("\(base)/agents/\(name).md")
            guard var text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            if text.hasPrefix("---"), let end = text.range(of: "\n---", range: text.index(text.startIndex, offsetBy: 3)..<text.endIndex) {
                text = String(text[end.upperBound...])
            }
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.count > 1600 ? String(text.prefix(1600)) + "…" : text
        }
        return nil
    }

    public func forceResourceSync() async { await resourceSync?.forceSync() }
    public func snapshots() -> [AgentSnapshot] {
        runtimeKeys.compactMap { id in
            guard let agent = agents[id] else { return nil }
            return AgentSnapshot(id: id, name: agent.configuration.name, mode: agent.state.mode,
                                 taskID: agent.state.taskID, sessionID: agent.state.sessionID)
        }
    }
    private func heartbeatEntries() -> [JSONValue] {
        guard running else { return [] }
        let uptime = startedAt.duration(to: .now).components
        let milliseconds = uptime.seconds * 1000 + uptime.attoseconds / 1_000_000_000_000_000
        return order.compactMap { id in
            guard var entry = agents[id]?.state.heartbeat(agentID: id, uptimeMilliseconds: milliseconds).object else { return nil }
            entry["daemon_device"] = .string(deviceID)
            entry["active_tasks"] = .array(agents.values.compactMap { agent in
                guard agent.configuration.id == id, agent.state.mode != .idle, !agent.state.taskID.isEmpty else { return nil }
                return agent.state.heartbeat(agentID: id, uptimeMilliseconds: milliseconds)
            })
            return .object(entry)
        }
    }
    private func heartbeat(_ response: [JSONValue]) {
        guard response.contains(where: { $0["kill"] == .bool(true) }) else {
            try? FileManager.default.removeItem(at: paths.killMarker)
            return receive(response)
        }
        guard running, !killed else { return }
        killed = true; running = false
        // Not awaited: the poll loop that called this has to end first.
        Task { await kill() }
    }

    /// Ends every session and process this daemon runs, and its run-on-login registration
    /// (Go: engageKillSwitch).
    private func kill() async {
        Log.warn("[kill-switch] Turned on for this agent, project or account — closing all sessions and quitting for good")
        pullingPaused = true
        do { try Data().write(to: paths.killMarker) } catch { Log.warn("[kill-switch] \(error.localizedDescription)") }
        do { try Platform.current.autostart(home: paths.home).disable() }
        catch { Log.warn("[kill-switch] could not turn off run-on-boot: \(error.localizedDescription)") }
        await poller?.stop(); poller = nil
        for task in tasks.values { task.cancel() }
        await killSessions()
        // A task that was starting may only have its session now, and a cancelled
        // process has this long before it is killed (NativeProcess).
        let deadline = ContinuousClock.now + .seconds(4)
        repeat { try? await Task.sleep(for: .milliseconds(500)) } while !tasks.isEmpty && ContinuousClock.now < deadline
        await killSessions()
        Log.warn("[kill-switch] Daemon stopped. Turn the kill switch off, then start it yourself.")
        await onKill()
    }

    /// Every session TaskSquad started, and no other tmux session of the user.
    private func killSessions() async {
        let names = (try? await tmux.run(["list-sessions", "-F", "#{session_name}"])) ?? "" // no server: none
        for name in names.split(separator: "\n") where name.hasPrefix("tsq-") {
            if (try? await tmux.run(["kill-session", "-t", "=" + name])) != nil { Log.info("[kill-switch] closed \(name)") }
        }
    }

    private func receive(_ response: [JSONValue]) {
        guard running else { return }
        for item in response {
            guard let id = item["agent_id"]?.string, let agent = agents[id] else { continue }
            if item["reset"] == .bool(true) {
                for key in runtimeKeys where key != id && serverID(key) == id {
                    receive([.object(["agent_id": .string(key), "reset": .bool(true)])])
                }
            }
            for update in item["task_updates"]?.array ?? [] {
                guard let taskID = update["task_id"]?.string, let key = matchingAgent(id, taskID), var payload = update.object else { continue }
                payload["agent_id"] = .string(key)
                receive([.object(payload)])
            }
            if !pullingPaused {
                for offer in item["offers"]?.array ?? [] {
                    guard let task = offer["task"], let taskID = task["id"]?.string, !taskID.isEmpty,
                          matchingAgent(id, taskID) == nil else { continue }
                    let key = tasks[id] == nil && agents[id]?.state.mode == .idle ? id : id + "/" + taskID
                    if key != id { agents[key] = AgentRuntime(configuration: agent.configuration) }
                    beginTask(agentID: key, task: task, memoryRollup: offer["memory_rollup"]?.string ?? "")
                }
            }
            // Reset applies in any mode; a user close only while running or awaiting input — during
            // a close sequence (wrapping_up) Go ignores it and lets the steps finish.
            let userClose = item["close"] == .bool(true) && (agent.state.mode == .running || agent.state.mode == .waitingInput)
            if item["reset"] == .bool(true) || userClose {
                if item["reset"] == .bool(true) {
                    Log.info("[\(name(id))] Reset requested by server — killing tmux sessions and going idle")
                    analytics.track("task_reset_requested", ["task_id": .string(agent.state.taskID), "agent_name": .string(agent.configuration.name)])
                }
                if item["reset"] != .bool(true) { Log.info("[\(name(id))] Session closed by server (user completed)") }
                agents[id]?.serverClosed = true
                agents[id]?.resetRequested = item["reset"] == .bool(true)
                if tasks[id] == nil { agents[id]?.state.reset() }
                tasks[id]?.cancel()
                continue
            }
            // Browser closed the portal or the server detected a crash; with no
            // live session here, report it closed so the server marks it terminal.
            if let close = item["close_portal"], let portalID = close["id"]?.string, !portalID.isEmpty, let portals {
                let crashed = close["crashed"] == .bool(true)
                Task {
                    if await !portals.close(portalID: portalID) {
                        await portals.reportClosed(agentID: id, portalID: portalID, crashed: crashed)
                    }
                }
            }
            let mode = agent.state.mode
            // Portals are assigned to idle agents only, ahead of task pickup as in Go.
            if mode == .idle, portalTasks[id] == nil, let portalID = item["portal"]?["id"]?.string, !portalID.isEmpty {
                startPortal(agentID: id, portalID: portalID)
            }
            if mode != .idle, item["cancel"] == .bool(true) {
                let generation = agent.state.generation
                Task {
                    guard self.agents[id]?.state.generation == generation else { return }
                    await self.requestCompletion(agentID: id, status: .cancelled, expectedTask: agent.state.taskID)
                }
                continue
            }
            if mode == .running || mode == .waitingInput {
                if mode == .waitingInput, let steps = item["close_steps"]?.array?.compactMap({ $0.string }).filter({ !$0.isEmpty }), !steps.isEmpty {
                    Log.info("[\(name(id))] Server requested close sequence (\(steps.count) steps)")
                    startCloseSequence(agentID: id, steps: steps)
                    continue
                }
            }
            if mode == .waitingInput {
                let reply = item["reply"]?.string ?? ""
                if !reply.isEmpty || !(item["reply_attachments"]?.array ?? []).isEmpty {
                    Log.info("[\(name(id))] User replied — resuming via tmux")
                    analytics.track("user_reply_received", ["task_id": .string(agent.state.taskID)])
                    deliverReply(agentID: id, reply: reply, response: item)
                }
                continue // never pick up a new task while the session is still open
            }
            if mode == .idle, !pullingPaused, let task = item["task"], task.object != nil {
                Log.info("[\(name(id))] Task received: \(task["id"]?.string ?? "") — \"\(task["subject"]?.string ?? "")\"")
                analytics.track("task_received", ["task_id": .string(task["id"]?.string ?? ""), "agent_id": .string(id),
                                                  "agent_name": .string(agent.configuration.name)])
                beginTask(agentID: id, task: task, memoryRollup: task["graph"] == nil ? (item["memory_rollup"]?.string ?? "") : "")
            } else if mode == .idle {
                Log.debug("[\(name(id))] No pending tasks")
            }
        }
    }

    private func startPortal(agentID: String, portalID: String) {
        guard let portals, let agent = agents[agentID]?.configuration else { return }
        agents[agentID]?.state.portalActive = true
        portalTasks[agentID] = Task {
            await portals.run(portalID: portalID, agent: agent, directory: agent.workDir)
            self.portalFinished(agentID: agentID)
        }
    }
    private func portalFinished(agentID: String) {
        agents[agentID]?.state.portalActive = false
        portalTasks[agentID] = nil
    }

    private func beginTask(agentID: String, task: JSONValue, memoryRollup: String) {
        guard let taskID = task["id"]?.string, !taskID.isEmpty else { return }
        do {
            guard let generation = try agents[agentID]?.state.beginTask(taskID) else { return }
            agents[agentID]?.output = TaskOutput()
            agents[agentID]?.completionOverride = nil
            agents[agentID]?.serverClosed = false
            agents[agentID]?.resetRequested = false
            agents[agentID]?.autoClosed = false
            agents[agentID]?.completionRequested = false
            agents[agentID]?.tmux = nil
            agents[agentID]?.hookMessage = ""
            agents[agentID]?.transcriptPath = ""
            agents[agentID]?.terminalCapture = ""
            agents[agentID]?.lastPrompt = ""
            agents[agentID]?.codexThread = ""
            agents[agentID]?.codexTurns = []
            agents[agentID]?.sessionOpenedAt = nil
            agents[agentID]?.typedTurns = 0
            agents[agentID]?.typedSkills = []
            agents[agentID]?.stderrTail = Data()
            agents[agentID]?.detachResumeFailed = false
            agents[agentID]?.isGraphTask = task["graph"] != nil
            agents[agentID]?.pipeTurnEnded = false
            agents[agentID]?.pipeTurnTranscript = ""
            agents[agentID]?.lastActivityAt = Date()
            tasks[agentID] = Task { await self.execute(agentID: agentID, task: task, memoryRollup: memoryRollup, generation: generation) }
        } catch { report(error) }
    }

    private func execute(agentID: String, task: JSONValue, memoryRollup: String, generation: UInt64) async {
        guard let agent = agents[agentID] else { return }
        let taskID = task["id"]?.string ?? "", subject = task["subject"]?.string ?? ""
        let name = agent.configuration.name
        Log.event("[\(name)] event=started task_id=\(taskID) subject=\(Log.quote(subject))")
        Log.info("[\(name)] Starting task \(taskID): \"\(subject)\"")
        var artifacts: RunArtifacts?
        var status = CompletionStatus.crashed
        do {
            artifacts = try RunArtifacts(paths: paths, agentName: agent.configuration.name, taskID: taskID)
            agents[agentID]?.artifacts = artifacts
            try await artifacts?.writeLines(["# TaskSquad run log", "# agent=\(agent.configuration.name)  task_id=\(taskID)  subject=\(subject)",
                                             "# started=\(GoTime.rfc3339(Date()))", ""])
            let opened: JSONValue
            do { opened = try await post(agentID: agentID, path: "/daemon/session/open", body: .object(["task_id": .string(taskID), "daemon_device": .string(deviceID)])) }
            catch {
                analytics.track("task_spawn_failed", ["task_id": .string(taskID), "agent_name": .string(agent.configuration.name),
                                                      "error": .string("session_open_failed")])
                throw ConfigurationError("[\(name)] Session open failed: \(error.localizedDescription)")
            }
            guard let sessionID = opened["session_id"]?.string, !sessionID.isEmpty else { throw ConfigurationError("Session open response missing session_id") }
            guard agents[agentID]?.state.openedSession(sessionID, generation: generation) == true else { throw CancellationError() }
            agents[agentID]?.sessionOpenedAt = Date()
            // Raw PTY bytes stream to the portal's live terminal (Go: dialTerminalRelay after session open).
            if let token = try? await tokens.token(forceRotation: false) {
                agents[agentID]?.relay = TerminalRelay.dial(serverURL: relayServerURL, token: token, agentID: agent.configuration.id, sessionID: sessionID)
                if agents[agentID]?.relay != nil { Log.info("[terminal relay] connected for session \(sessionID)") }
            }
            try await artifacts?.event(["type": "task_start", "task_id": taskID, "agent": agent.configuration.name, "agent_id": serverID(agentID),
                                        "session_id": sessionID, "subject": subject, "log_path": artifacts?.logURL.path ?? ""])
            let messages = await InboundAttachments(api: api, tokens: tokens, report: { [weak self] in self?.fail($0) })
                .materialize(task["messages"]?.array ?? [], agentID: serverID(agentID), workDir: agent.configuration.workDir)
            try Task.checkCancellation()
            guard agents[agentID]?.state.generation == generation else { throw CancellationError() }
            for message in messages {
                try await artifacts?.event(["type": "message", "role": message["role"]?.string ?? "", "body": message["body"]?.string ?? ""])
            }
            let provider = agent.provider
            if provider.usesHooks {
                do { try provider.setupForTask(workDir: agent.configuration.workDir, hooksPort: configuration.hooks.port, agentID: serverID(agentID), taskID: taskID, hookToken: hookCapability) }
                catch { Log.warn("[\(name)] Provider setup warning: \(error.localizedDescription)") }
            }
            // A resumed CLI session already holds the thread, memory and KB note,
            // so it only gets what it hasn't seen.
            let resumeID = await resumeTarget(agent: agent, task: task)
            var prompt: String
            if let resumeID {
                prompt = TaskPrompt.resume(messages: messages)
                agents[agentID]?.state.markResumed()
                Log.event("[\(name)] event=resuming task_id=\(taskID) provider=\(provider.rawValue) cli_session=\(resumeID)")
                try? await artifacts?.writeTimestamped("[EVENT] event=resuming cli_session=\(resumeID)")
                try? await artifacts?.event(["type": "resume", "provider": provider.rawValue, "cli_session_id": resumeID])
            } else {
                let supplied = TaskPrompt.build(subject: subject, messages: messages, memoryRollup: task["graph"] == nil ? memoryRollup : "")
                prompt = task["graph"] == nil ? Self.injectKBNote(supplied, workDir: agent.configuration.workDir) : supplied
            }
            // Claude Code runs graph roles as their published sub-agent (--agent); every other CLI, or a work
            // directory without the sub-agent, gets the same identity as plain text in the prompt.
            let subAgent = Self.graphAgentArguments(provider: provider, task: task, workDir: agent.configuration.workDir)
            if task["graph"] != nil, subAgent.isEmpty, resumeID == nil,
               let identity = Self.graphIdentityText(task: task, workDir: agent.configuration.workDir) {
                prompt = "Identity:\n" + identity + "\n\n" + prompt
            }
            agents[agentID]?.lastPrompt = prompt
            recordTyped(agentID: agentID, prompt)
            let parts = agent.configuration.command.split(whereSeparator: \.isWhitespace).map(String.init)
            guard let executable = parts.first else { throw ConfigurationError("Agent command is empty") }
            if let reason = ProviderKind.retiredCommand(agent.configuration.command) {
                agents[agentID]?.hookMessage = "Task could not start: " + reason
                throw ConfigurationError("[\(name)] \(reason)")
            }
            var arguments = Array(parts.dropFirst()) + provider.extraArguments
                + (try provider.setupArguments(hooksPort: configuration.hooks.port, agentID: serverID(agentID), taskID: taskID))
                + provider.workDirArguments(agent.configuration.workDir) + subAgent
            if let resumeID { arguments = provider.resumeArguments(arguments, id: resumeID) }
            var environment = environment
            environment["TSQ_AGENT_ID"] = agent.configuration.id
            environment["TSQ_TASK_ID"] = taskID
            environment["TSQ_HOOK_TOKEN"] = hookCapability
            // This process's own identity for `tsq note|skill|memory` (hooks /agent/*).
            do {
                environment[AgentSessionAuth.environmentVariable] = try sessionAuth.mint(agentID: serverID(agentID), taskID: taskID, sessionID: sessionID)
                environment[AgentSessionAuth.portEnvironmentVariable] = String(configuration.hooks.port)
            } catch { Log.warn("[\(name)] agent session token unavailable: \(error.localizedDescription)") }
            environment.merge(provider.environment) { _, new in new }
            if provider.interactive {
                status = try await runInteractive(agentID: agentID, generation: generation, sessionID: sessionID,
                    command: [executable] + arguments, prompt: prompt, environment: environment, artifacts: artifacts)
            } else {
                let process = ProcessSpecification(executable: executable, arguments: arguments + ["-p", prompt],
                    directory: agent.configuration.workDir, environment: environment)
                trackStarted(agent, taskID: taskID, via: "pipe")
                let result = try await NativeProcess.run(process, output: { [weak self] channel, data in
                    switch channel {
                    case .stdout: try await self?.output(agentID: agentID, generation: generation, data: data)
                    case .stderr: await self?.recordStderr(agentID: agentID, generation: generation, data: data)
                    }
                }, started: { [artifacts] pid in
                    Log.event("[\(name)] event=running task_id=\(taskID) via=pipe pid=\(pid)")
                    try? await artifacts?.writeTimestamped("[EVENT] event=running via=pipe pid=\(pid)")
                })
                // Go's ExitCode(): -1 when a signal ended the process.
                let code = result.signal == nil ? result.code : -1
                Log.info("[\(name)] Process exited (code \(code))")
                Log.event("[\(name)] event=exit code=\(code) task_id=\(taskID)")
                try? await artifacts?.writeTimestamped("[EVENT] event=exit code=\(code)")
                status = code == 0 ? .closed : .crashed
                if code == 0, let turn = await finishPipeTurn(agentID: agentID, generation: generation) { status = turn }
                // A resumed one-shot run that never reported a turn (e.g. Pi declining a
                // session from another directory) failed to resume: replay the thread.
                else if let reason = agents[agentID]?.state.detachReason(), agents[agentID]?.state.generation == generation,
                        reason.detach, reason.resumeFailed {
                    agents[agentID]?.detachResumeFailed = true
                    status = .detached
                }
            }
        } catch is CancellationError { status = .cancelled }
        catch { if Task.isCancelled { status = .cancelled } else { report(error) } }
        // The provider process is gone: its TSQ_AGENT_TOKEN stops working.
        sessionAuth.revokeTask(agentID: agent.configuration.id, taskID: taskID)
        let cleanup = Task { await self.complete(agentID: agentID, generation: generation, status: status) }
        await cleanup.value
        try? await artifacts?.close()
        if agents[agentID]?.state.generation == generation {
            tasks[agentID] = nil
            agents[agentID]?.artifacts = nil
            if agentID != serverID(agentID) { agents.removeValue(forKey: agentID) }
        }
    }

    /// Ports the tmux branch of agent/lifecycle.go startTask: the CLI runs in a
    /// detached tmux session, its pane is piped through a FIFO, and the prompt is
    /// typed once the TUI is ready. Returns when the session ends.
    private func runInteractive(agentID: String, generation: UInt64, sessionID: String, command: [String], prompt: String,
                                environment: [String: String], artifacts: RunArtifacts?) async throws -> CompletionStatus {
        guard let agent = agents[agentID] else { throw CancellationError() }
        let provider = agent.provider
        guard ExecutableLocator.find(tmux.executable, environment: environment) != nil else {
            throw ConfigurationError("[\(agent.configuration.name)] tmux is required but not found — cannot start task")
        }
        let session = try TmuxTaskSession(tmux: tmux, sessionID: sessionID)
        let formatted = provider.formatPrompt(prompt)
        var sessionEnvironment = provider.environment
        sessionEnvironment["TSQ_AGENT_ID"] = environment["TSQ_AGENT_ID"]
        sessionEnvironment["TSQ_TASK_ID"] = environment["TSQ_TASK_ID"]
        sessionEnvironment["TSQ_HOOK_TOKEN"] = environment["TSQ_HOOK_TOKEN"]
        sessionEnvironment[AgentSessionAuth.environmentVariable] = environment[AgentSessionAuth.environmentVariable]
        sessionEnvironment[AgentSessionAuth.portEnvironmentVariable] = environment[AgentSessionAuth.portEnvironmentVariable]
        // An already-running tmux server would otherwise supply its own PATH.
        if let path = environment["PATH"] { sessionEnvironment["PATH"] = path }
        try await session.start(command: command, initialArguments: provider.initialPromptArguments(formatted),
                                directory: agent.configuration.workDir, environment: sessionEnvironment)
        let stream: AsyncStream<Data>
        do { stream = try await session.pipeOutput(timeout: timing.fifoOpenTimeout) }
        catch {
            await session.kill(); session.removeFIFO()
            throw ConfigurationError("[\(agent.configuration.name)] FIFO open failed — cannot start task: \(error.localizedDescription)")
        }
        defer { session.removeFIFO() }
        guard agents[agentID]?.state.generation == generation else { await session.kill(); throw CancellationError() }
        agents[agentID]?.tmux = session
        // Browser keystrokes reach the CLI at any time, mid-turn included: the user
        // drives it directly, so Esc or Ctrl-C interrupts it (Go: lifecycle.go).
        if let relay = agents[agentID]?.relay {
            agents[agentID]?.relayInput = Task {
                await TerminalRelay.forwardInput(from: relay, to: session)
            }
        }
        Log.info("[\(agent.configuration.name)] tmux session started — attach: tmux attach-session -t \(session.name)")
        Log.event("[\(agent.configuration.name)] event=running task_id=\(agent.state.taskID) via=tmux session=tsq-\(sessionID.prefix(8))")
        try? await artifacts?.writeTimestamped("[EVENT] event=running via=tmux")
        trackStarted(agent, taskID: agent.state.taskID, via: "tmux")
        let promptWatch = Task { [weak self] in
            await self?.watchBlockingPrompts(agentID: agentID, generation: generation, session: session, artifacts: artifacts, spawned: Date())
        }
        defer { promptWatch.cancel() }
        let reader = Task {
            for await chunk in stream {
                do { try await self.output(agentID: agentID, generation: generation, data: chunk) }
                catch { self.report(error) }
            }
        }
        await withTaskCancellationHandler {
            if !provider.promptInArguments {
                do {
                    try await Task.sleep(for: timing.readyWait)
                    if let marker = provider.readyMarker { try await session.waitForScreen(marker, limit: timing.readyMarkerWait) }
                    try await session.sendText(formatted, timing: timing)
                } catch is CancellationError { }
                catch { report(ConfigurationError("[\(agent.configuration.name)] Could not type prompt into tmux: \(error.localizedDescription)")) }
            }
            await reader.value
        } onCancel: {
            Task { await session.kill() }
        }
        if agents[agentID]?.state.generation == generation { agents[agentID]?.tmux = nil }
        if Task.isCancelled { return .cancelled }
        guard provider.usesHooks else { return .closed }
        // The CLI exited without a Stop/close. If it was only waiting for the user
        // (or was a resume that never got going), keep the task open: the next reply
        // re-spawns it, resuming when possible (Go: detachReason in startTask).
        if let current = agents[agentID], current.state.generation == generation, !current.completionRequested,
           !current.serverClosed, !current.autoClosed, !current.resetRequested {
            let reason = current.state.detachReason()
            if reason.detach {
                agents[agentID]?.detachResumeFailed = reason.resumeFailed
                return .detached
            }
        }
        // A session that ends without a completion hook is a crash (Go: tmux EOF path).
        return .crashed
    }

    private func trackStarted(_ agent: AgentRuntime, taskID: String, via: String) {
        analytics.track("task_started", ["task_id": .string(taskID), "agent_name": .string(agent.configuration.name),
                                         "provider": .string(agent.provider.rawValue), "via": .string(via)])
    }

    /// Whether one of this engine's agents is running the named task tmux session.
    private func ownsTmuxSession(_ name: String) -> Bool {
        agents.values.contains { $0.tmux?.name == name }
    }

    /// Flags the task while its tmux screen shows a BlockingPrompt and clears the flag
    /// once the prompt is gone. Clears only a flag it set itself, never one a hook set.
    /// Answers a prompt with its safe answer once per appearance, flags the task when a prompt
    /// needs a person or is still there after it, and holds the startup gate (Go: Agent.watchScreen).
    private func watchBlockingPrompts(agentID: String, generation: UInt64, session: TmuxTaskSession, artifacts: RunArtifacts?, spawned: Date) async {
        guard let initial = agents[agentID] else { return }
        let clock = ContinuousClock(), start = clock.now
        let provider = initial.provider, workDir = initial.configuration.workDir, cli = provider.rawValue
        var flagged = false, answered = false, started = !StartupGate.gated(provider)
        while true {
            do { try await Task.sleep(for: timing.promptWatchInterval) } catch { return }
            guard let agent = agents[agentID], agent.state.generation == generation, agent.tmux?.name == session.name else { return }
            let screen = (try? await session.tmux.run(["capture-pane", "-t", session.name, "-p"])) ?? ""
            guard agents[agentID]?.state.generation == generation else { return }
            let prompt = BlockingPrompt.find(in: screen)
            if !started {
                if agents[agentID]?.state.startedVia.isEmpty == true, provider == .codex,
                   let path = StartupGate.codexSession(workDir: workDir, since: spawned) {
                    agents[agentID]?.state.markStarted("Codex session " + URL(fileURLWithPath: path).lastPathComponent)
                }
                let waited = clock.now - start
                if let via = agents[agentID]?.state.startedVia, !via.isEmpty {
                    started = true
                    Log.info("[\(agent.configuration.name)] Started (\(via)) after \(StartupGate.minutes(.seconds(Int(waited.components.seconds))))")
                    try? await artifacts?.writeTimestamped("[EVENT] event=started via=\"\(via)\"")
                } else if let reason = StartupGate.failure(cli: cli, prompt: prompt, flagged: flagged, screen: screen, waited: waited,
                                                           startupDeadline: timing.startupDeadline, answerDeadline: timing.answerDeadline) {
                    Log.error("[\(agent.configuration.name)] Task could not start: \(reason)")
                    try? await artifacts?.writeTimestamped("[EVENT] event=start_failed reason=\(Log.quote(reason))")
                    agents[agentID]?.hookMessage = "Task could not start: " + reason
                    await session.kill()
                    return
                }
            }
            guard let prompt else {
                answered = false
                if flagged {
                    flagged = false
                    agents[agentID]?.state.setTUIBlocked(false)
                    Log.info("[\(agent.configuration.name)] Terminal prompt answered")
                }
                continue
            }
            if let key = prompt.key, !answered {
                answered = true
                if (try? await session.tmux.run(["send-keys", "-t", session.name, key])) != nil {
                    Log.info("[\(agent.configuration.name)] \"\(prompt.marker)\": \(prompt.answer)")
                    try? await artifacts?.writeTimestamped("[EVENT] event=answered prompt=\"\(prompt.marker)\" key=\(key)")
                    continue
                }
            }
            if !flagged {
                flagged = true
                agents[agentID]?.state.setTUIBlocked(true)
                Log.warn("[\(agent.configuration.name)] Waiting on a terminal prompt (\"\(prompt.marker)\"): answer it in the task's live terminal")
                try? await artifacts?.writeTimestamped("[EVENT] event=blocked prompt=\"\(prompt.marker)\"")
            }
        }
    }

    private func closeRelay(_ agentID: String) {
        agents[agentID]?.statusFlush?.cancel(); agents[agentID]?.statusFlush = nil
        agents[agentID]?.statusSent = ""; agents[agentID]?.statusNext = ""; agents[agentID]?.statusAt = nil
        agents[agentID]?.statusTurn = .init(); agents[agentID]?.promptStartedAt = nil
        agents[agentID]?.relayInput?.cancel(); agents[agentID]?.relayInput = nil
        agents[agentID]?.relay?.close(); agents[agentID]?.relay = nil
    }

    private func output(agentID: String, generation: UInt64, data: Data) async throws {
        // Relay errors are non-fatal: local capture continues (Go: relayWriter).
        if agents[agentID]?.state.generation == generation, let relay = agents[agentID]?.relay { try? await relay.send(data) }
        guard agents[agentID]?.state.generation == generation else { return }
        let lines = try agents[agentID]?.output.append(data) ?? []
        try await agents[agentID]?.artifacts?.writeLines(lines)
    }

    private func recordStderr(agentID: String, generation: UInt64, data: Data) {
        guard agents[agentID]?.state.generation == generation, var tail = agents[agentID]?.stderrTail else { return }
        tail.append(data)
        agents[agentID]?.stderrTail = tail.suffix(8 * 1024)
    }

    private func complete(agentID: String, generation: UInt64, status: CompletionStatus) async {
        guard agents[agentID]?.state.generation == generation else { return }
        agents[agentID]?.cleanupTimer?.cancel()
        agents[agentID]?.cleanupTimer = nil
        closeRelay(agentID)
        let reportedSession = agents[agentID]?.state.sessionID ?? ""
        let tail = agents[agentID]?.output.finish() ?? []
        try? await agents[agentID]?.artifacts?.writeLines(tail)
        if agents[agentID]?.serverClosed == true || agents[agentID]?.autoClosed == true {
            let reset = agents[agentID]?.resetRequested == true || agents[agentID]?.autoClosed == true
            if agents[agentID]?.autoClosed == true {
                try? await agents[agentID]?.artifacts?.writeEnd("[EVENT] event=success")
                Log.info("[\(name(agentID))] Auto-close: agent reset to idle")
            } else if agents[agentID]?.resetRequested != true {
                try? await agents[agentID]?.artifacts?.writeEnd("[EVENT] event=closed_by_user")
                Log.info("[\(name(agentID))] Session closed by user — tmux killed, agent reset to idle")
            } else {
                Log.info("[\(name(agentID))] Reset complete — idle, ready to pull new tasks on next heartbeat")
            }
            try? await agents[agentID]?.artifacts?.close()
            agents[agentID]?.artifacts = nil
            await postSessionReport(agentID: agentID, sessionID: reportedSession)
            tasks[agentID] = nil
            if reset { agents[agentID]?.state.reset() }
            else { agents[agentID]?.state.finishCompletion(generation: generation) }
            return // The server already closed this session; do not post a second reply.
        }
        if status == .detached, agents[agentID]?.completionOverride == nil {
            await detach(agentID: agentID, generation: generation)
            return
        }
        // Quitting or restarting the daemon (an update, macOS "Quit & Reopen") is not the
        // task's failure: keep it open. Only a user's Stop or a server cancel ends it.
        if status == .cancelled, stopping, let agent = agents[agentID], agent.completionOverride == nil, !agent.isGraphTask,
           !agent.state.sessionID.isEmpty, agent.state.mode == .running || agent.state.mode == .waitingInput {
            await detach(agentID: agentID, generation: generation, daemonStopped: true)
            return
        }
        let wasLearning = agents[agentID]?.state.mode == .learning
        guard agents[agentID]?.state.beginCompletion(generation: generation) == true, let agent = agents[agentID] else {
            try? agents[agentID]?.state.transition(.spawnFailed)
            return
        }
        // A pipe provider's own non-zero exit outranks a completion hook: Pi fires
        // agent_end even when its model call failed (Go reports that as success).
        let exitFailed = !agent.provider.interactive && status == .crashed
        let status = exitFailed && agent.completionOverride == .closed ? .crashed : (agent.completionOverride ?? status)
        let agentName = agent.configuration.name
        // Go logs this in internalComplete, which both the hook and the process-exit paths reach.
        Log.info("[\(agentName)] internalComplete called — status=\(Log.quote(status.rawValue)) taskID=\(agent.state.taskID) transcriptPath=\(Log.quote(agent.transcriptPath))")
        Log.info("[\(agentName)] Completing task \(agent.state.taskID) — status=\(status.rawValue)")
        if status == .closed { Log.event("[\(agentName)] event=success task_id=\(agent.state.taskID)") }
        else { Log.event("[\(agentName)] event=failure task_id=\(agent.state.taskID) status=\(status.rawValue)") }
        let duration = JSONValue.number(agent.sessionOpenedAt.map { Date().timeIntervalSince($0) } ?? 0)
        let common: [String: JSONValue] = ["task_id": .string(agent.state.taskID), "agent_name": .string(agent.configuration.name)]
        switch status {
        case .closed: analytics.track("task_completed", common.merging(["provider": .string(agent.provider.rawValue), "duration_secs": duration]) { $1 })
        case .crashed: analytics.track("task_failed", common.merging(["provider": .string(agent.provider.rawValue), "duration_secs": duration]) { $1 })
        case .cancelled: analytics.track("task_cancelled", common.merging(["duration_secs": duration]) { $1 })
        case .detached: break // only reached with a completion override, which is never .detached
        }
        let sessionID = agent.state.sessionID
        let capture = agent.terminalCapture
        var finalText = wasLearning ? "" : await Self.finalText(hookMessage: agent.hookMessage, provider: agent.provider,
            transcriptPath: agent.transcriptPath, capture: capture, output: agent.output, agentName: agentName)
        if finalText.isEmpty && status == .crashed && !agent.stderrTail.isEmpty {
            let lines = String(decoding: agent.stderrTail, as: UTF8.self).components(separatedBy: "\n")
                .map(TaskOutput.cleanLine).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            finalText = "Agent process failed:\n" + lines.suffix(40).joined(separator: "\n")
            try? await agent.artifacts?.writeLines(["", "# --- stderr ---"] + lines)
        }
        try? await agent.artifacts?.writeEnd(status == .closed ? "[EVENT] event=success" : "[EVENT] event=failure status=\(status.rawValue)")
        if !capture.isEmpty { try? await agent.artifacts?.writeLines(["", "# --- terminal scrollback ---", capture]) }
        var messageID = "", r2LogKey = ""
        do {
            let response = try await post(agentID: agentID, path: "/daemon/session/close", body: .object([
                "session_id": .string(sessionID), "agent_id": .string(serverID(agentID)),
                "status": .string(status.rawValue), "final_text": .string(finalText),
            ]))
            messageID = response["message_id"]?.string ?? ""
            r2LogKey = response["r2_log_key"]?.string ?? ""
            Log.debug("[\(agentName)] Session close response: \(Self.goMap(response))")
        } catch { fail("[\(agentName)] Session close error: \(error.localizedDescription)") }
        let uploader = ArtifactUploader(api: api, tokens: tokens, agentID: serverID(agentID))
        let log = capture.isEmpty ? agent.output.logContent : capture
        do {
            if let key = try await uploader.attachLog(sessionID: sessionID, content: log) {
                Log.info("[\(agentName)] Uploaded \(log.utf8.count) bytes to R2: full.log")
                Log.debug("[\(agentName)] Attached R2 log key \(key) to session \(sessionID)")
            }
        } catch { Log.warn("[\(agentName)] Upload failed: \(error.localizedDescription)"); onError(error.localizedDescription) }
        await attachTranscript(uploader: uploader, sessionID: sessionID, messageID: messageID,
                               transcriptPath: agent.transcriptPath, capture: capture)
        try? await agent.artifacts?.event(["type": "task_end", "status": status.rawValue, "final_text": finalText, "r2_log_key": r2LogKey],
                                          omitEmpty: ["r2_log_key"])
        await postSessionReport(agentID: agentID, sessionID: sessionID)
        agents[agentID]?.state.finishCompletion(generation: generation)
    }

    /// Ports Agent.detach (agent/complete.go): ends this spawn without finishing
    /// the task. No reply is posted and the task is not failed; the server keeps
    /// it open and the next spawn resumes the reported CLI session, or replays
    /// the thread when resume_failed made the server drop that session.
    /// daemonStopped: the engine is shutting down. A turn cut off by that says so
    /// in the thread, since nothing else would tell the user to reply.
    private func detach(agentID: String, generation: UInt64, daemonStopped: Bool = false) async {
        let interrupted = daemonStopped && agents[agentID]?.state.mode == .running
        guard agents[agentID]?.state.beginCompletion(generation: generation) == true, let agent = agents[agentID] else { return }
        let agentName = agent.configuration.name
        let resumeFailed = agent.detachResumeFailed
        let reason = daemonStopped ? "daemon_stopped" : resumeFailed ? "resume_failed" : "exited_waiting_for_input"
        Log.info("[\(agentName)] CLI process ended without finishing task \(agent.state.taskID) (\(reason)) — detaching; the next reply re-spawns it")
        Log.event("[\(agentName)] event=detached task_id=\(agent.state.taskID) reason=\(reason)")
        try? await agent.artifacts?.writeEnd("[EVENT] event=detached reason=\(reason)")
        analytics.track("task_detached", ["task_id": .string(agent.state.taskID), "agent_name": .string(agentName),
                                          "provider": .string(agent.provider.rawValue), "reason": .string(reason)])
        let sessionID = agent.state.sessionID
        if interrupted {
            do {
                _ = try await post(agentID: agentID, path: "/daemon/session/message", body: .object([
                    "session_id": .string(sessionID), "message": .string(Self.interruptedMessage),
                ]))
            } catch { fail("[\(agentName)] Interrupted-task message error: \(error.localizedDescription)") }
        }
        do {
            _ = try await post(agentID: agentID, path: "/daemon/session/close", body: .object([
                "session_id": .string(sessionID), "agent_id": .string(serverID(agentID)),
                "status": .string(CompletionStatus.detached.rawValue), "resume_failed": .bool(resumeFailed),
            ]))
        } catch { fail("[\(agentName)] Session detach error: \(error.localizedDescription)") }
        let log = agent.output.logContent
        if !log.isEmpty {
            let uploader = ArtifactUploader(api: api, tokens: tokens, agentID: serverID(agentID))
            do { try await uploader.attachLog(sessionID: sessionID, content: log) } catch { Log.warn("[\(agentName)] Upload failed: \(error.localizedDescription)") }
        }
        try? await agent.artifacts?.event(["type": "task_end", "status": CompletionStatus.detached.rawValue, "final_text": ""])
        if interrupted { await postSessionReport(agentID: agentID, sessionID: sessionID) }
        agents[agentID]?.detachResumeFailed = false
        agents[agentID]?.state.finishCompletion(generation: generation)
    }

    static let interruptedMessage = "TaskSquad was stopped on this machine before this turn finished. Work done so far is kept. Reply to continue once it is running again."

    /// Ports Agent.finishPipeTurn (agent/lifecycle.go): a pipe provider that exited
    /// cleanly after reporting its turn posts the reply (waiting_input, or closed by
    /// auto_close) and detaches, so the agent is free and the next reply re-spawns
    /// `pi --session <id>`. nil when no turn was reported (the exit code decides).
    private func finishPipeTurn(agentID: String, generation: UInt64) async -> CompletionStatus? {
        guard let agent = agents[agentID], agent.state.generation == generation, agent.pipeTurnEnded else { return nil }
        let message = agent.hookMessage, transcript = agent.pipeTurnTranscript
        agents[agentID]?.hookMessage = ""
        await pause(agentID: agentID, hookMessage: message, transcriptPath: transcript)
        guard agents[agentID]?.state.generation == generation, agents[agentID]?.state.mode == .waitingInput else {
            return .closed // auto-closed by the server: complete() resets without a second close
        }
        await postSessionReport(agentID: agentID, sessionID: agents[agentID]?.state.sessionID ?? "")
        agents[agentID]?.detachResumeFailed = false
        return .detached
    }

    /// The provider CLI session to reopen for task, or nil to start fresh. Used
    /// only when this agent's provider can resume and the session is in the CLI's
    /// local store (Go: Agent.resumeTarget).
    private func resumeTarget(agent: AgentRuntime, task: JSONValue) async -> String? {
        guard task["graph"] == nil, let resume = task["resume"], let id = resume["session_id"]?.string,
              resume["provider"]?.string == agent.provider.rawValue, agent.provider.resumable,
              ProviderKind.validResumeID(id) else { return nil }
        guard await agent.provider.canResume(id: id, command: agent.configuration.command, workDir: agent.configuration.workDir,
                                             environment: environment) else {
            Log.info("[\(agent.configuration.name)] CLI session \(id) not found locally — replaying the thread instead of resuming")
            return nil
        }
        return id
    }

    /// Adds the provider CLI session this task can later be resumed from to a
    /// /daemon/session/notify body (Go: Agent.withResume).
    private func withResume(_ agentID: String, _ body: [String: JSONValue]) -> [String: JSONValue] {
        guard let agent = agents[agentID], agent.provider.resumable, ProviderKind.validResumeID(agent.state.cliSessionID) else { return body }
        var body = body
        body["provider"] = .string(agent.provider.rawValue)
        body["provider_session_id"] = .string(agent.state.cliSessionID)
        return body
    }

    // MARK: Session report (POST /daemon/session/metrics)

    private func recordTyped(agentID: String, _ text: String) {
        agents[agentID]?.typedTurns += 1
        agents[agentID]?.typedSkills += SessionReportParser.skills(in: text)
    }

    /// Aggregate usage for the analytics dashboard: counts only, never content.
    /// Best-effort — a failure (e.g. an older worker) must not affect the task.
    private func postSessionReport(agentID: String, sessionID: String) async {
        let taken = takeLifecycle(agentID: agentID, taskID: agents[agentID]?.state.taskID ?? "")
        guard !sessionID.isEmpty, let agent = agents[agentID] else { return }
        let opened = agent.sessionOpenedAt ?? Date()
        var report = SessionReport()
        report.provider = agent.provider.rawValue
        report.durationMs = max(Int(Date().timeIntervalSince(opened) * 1000), 0)
        report.turns = agent.typedTurns
        for skill in agent.typedSkills { report.addSkill(skill) }
        let provider = agent.provider, workDir = agent.configuration.workDir, hookTranscript = agent.transcriptPath, thread = agent.codexThread
        let parsed = await Task.detached(priority: .utility) { () -> SessionReport in
            var full = report
            var lifecycle = taken
            let transcript = hookTranscript.isEmpty ? (lifecycle?.transcriptPath ?? "") : hookTranscript
            let home = TaskSquadPaths.userHome()
            if let url = SessionReportParser.transcript(provider: provider, workDir: workDir, hookTranscript: transcript,
                                                        codexThread: thread, since: opened, home: home) {
                SessionReportParser.read(url, provider: provider, into: &full)
                if lifecycle == nil, provider == .codex { lifecycle = SessionLifecycle.codex(path: url, home: home, since: opened) }
            }
            lifecycle?.merge(into: &full, provider: provider)
            return full
        }.value
        var body = parsed.json.object ?? [:]
        body["session_id"] = .string(sessionID)
        do { _ = try await post(agentID: agentID, path: "/daemon/session/metrics", body: .object(body)) }
        catch { Log.debug("[metrics] session report for \(sessionID) not accepted: \(error.localizedDescription)") }
    }

    // MARK: Hook-driven lifecycle (agent/session.go)

    /// Go's Complete/completeScoped: claims completion, captures the terminal, then
    /// ends the session so the FIFO drains and `execute` posts the close.
    @discardableResult
    private func requestCompletion(agentID: String, status: CompletionStatus, transcriptPath: String = "",
                                   expectedTask: String? = nil, expectedSession: String? = nil) async -> Bool {
        guard let agent = agents[agentID], !agent.completionRequested, !agent.state.completing, !agent.state.sessionID.isEmpty,
              expectedTask.map({ $0 == agent.state.taskID }) ?? true,
              expectedSession.map({ $0 == agent.tmux?.name }) ?? true else { return false }
        let generation = agent.state.generation
        agents[agentID]?.completionRequested = true
        agents[agentID]?.completionOverride = status
        if !transcriptPath.isEmpty { agents[agentID]?.transcriptPath = transcriptPath }
        if let session = agent.tmux {
            let capture = await session.capture()
            if agents[agentID]?.state.generation == generation { agents[agentID]?.terminalCapture = capture }
            // A failed kill must not strand a completionRequested runtime. The
            // stream reader still owns the slot until the session actually exits.
            repeat {
                await session.kill()
                guard agents[agentID]?.state.generation == generation,
                      agents[agentID]?.tmux?.name == session.name,
                      (try? await tmux.run(["has-session", "-t", "=" + session.name])) != nil else { break }
                do { try await Task.sleep(for: .seconds(1)) } catch { break }
            } while agents[agentID]?.state.generation == generation && agents[agentID]?.tmux?.name == session.name
        } else if status == .cancelled {
            tasks[agentID]?.cancel()
        } else {
            // Pipe providers (Pi) exit on their own after the hook; bound the wait.
            let grace = timing.pipeExitGrace
            Task {
                try? await Task.sleep(for: grace)
                await self.cancelIfStillRunning(agentID: agentID, generation: generation)
            }
        }
        return true
    }

    private func cancelIfStillRunning(agentID: String, generation: UInt64) {
        guard agents[agentID]?.state.generation == generation else { return }
        tasks[agentID]?.cancel()
    }

    /// Go's StopAndPause: posts this turn's reply and keeps the session open for a follow-up.
    private func pause(agentID: String, hookMessage: String, transcriptPath: String, fallback: String? = nil) async {
        agents[agentID]?.state.markStarted(fallback == nil ? "turn end" : "waiting for input")
        guard let agent = agents[agentID], !agent.completionRequested else { return }
        let generation = agent.state.generation, stopAt = ContinuousClock.now
        guard agents[agentID]?.state.claimNotification(generation: generation) == true else { return }
        agents[agentID]?.lastActivityAt = Date()
        try? await Task.sleep(for: .milliseconds(300)) // let the FIFO drain
        let capture = await agent.tmux?.capture() ?? ""
        guard let current = agents[agentID], current.state.generation == generation else { return }
        var text = hookMessage.isEmpty ? await Self.transcriptText(provider: agent.provider, path: transcriptPath) : hookMessage
        if text.isEmpty, let fallback { text = Self.notifyMessage(capture: capture, prompt: current.lastPrompt, fallback: fallback) }
        if text.isEmpty { text = Self.tail(capture) }
        if text.isEmpty { text = current.output.finalText }
        let sessionID = current.state.sessionID
        var response: JSONValue?
        do {
            response = try await post(agentID: agentID, path: "/daemon/session/notify", body: .object(withResume(agentID, [
                "session_id": .string(sessionID), "agent_id": .string(serverID(agentID)), "message": .string(text),
                // This daemon can run close steps after a graph result: the server then keeps the session open
                // and returns the steps instead of asking for an immediate close (Go: StopAndPause).
                "close_steps": .bool(true),
            ])))
        } catch { fail("[\(current.configuration.name)] StopAndPause notify error: \(error.localizedDescription)") }
        // A close/reset may have won while the notify request was in flight.
        guard let latest = agents[agentID], latest.state.generation == generation, !latest.completionRequested, !latest.state.completing else { return }
        try? await latest.artifacts?.event(["type": "agent_turn", "body": text, "transcript_path": transcriptPath], omitEmpty: ["transcript_path"])
        analytics.track("task_waiting_for_input", ["task_id": .string(latest.state.taskID), "agent_name": .string(latest.configuration.name)])
        let uploader = ArtifactUploader(api: api, tokens: tokens, agentID: serverID(agentID))
        let log = capture.isEmpty ? latest.output.logContent : capture
        Task {
            await self.attachTranscript(uploader: uploader, sessionID: sessionID, messageID: response?["message_id"]?.string ?? "",
                                        transcriptPath: transcriptPath, capture: capture)
            do { try await uploader.attachLog(sessionID: sessionID, content: log) } catch { self.report(error) }
        }
        // The journal write above awaited: re-check before touching the session (Go holds the state lock).
        guard agents[agentID]?.state.generation == generation, agents[agentID]?.completionRequested == false else { return }
        if response?["close"] == .bool(true) {
            agents[agentID]?.autoClosed = true
            if let session = latest.tmux { await session.kill() } else { tasks[agentID]?.cancel() }
            return
        }
        if !transcriptPath.isEmpty { agents[agentID]?.transcriptPath = transcriptPath }
        if agents[agentID]?.state.mode == .running { try? agents[agentID]?.state.transition(.hookStop) }
        // A graph result was recorded and the server kept the session open for its end-of-session steps: run them
        // one at a time (each ends with the Stop hook, which injects the next), then close the session.
        let steps = response?["graph_result"] == .bool(true) ? (response?["close_steps"]?.array?.compactMap(\.string).filter { !$0.isEmpty } ?? []) : []
        if !steps.isEmpty {
            Log.info("[\(latest.configuration.name)] Graph result posted — running \(steps.count) end-of-session step(s) before closing")
            startCloseSequence(agentID: agentID, steps: steps)
            return
        }
        // A follow-up the CLI had queued started its turn while this reply was being
        // posted: stay running so that turn's Stop posts its own reply.
        if let started = agents[agentID]?.promptStartedAt, started > stopAt {
            if agents[agentID]?.state.mode == .waitingInput { try? agents[agentID]?.state.userReplied() }
            Log.info("[\(latest.configuration.name)] Reply posted — a queued follow-up is already running")
            return
        }
        publishStatus(agentID: agentID, text: "")
        Log.info("[\(latest.configuration.name)] Paused after response — tmux session kept alive, waiting for reply or close")
    }

    private func deliverReply(agentID: String, reply: String, response: JSONValue) {
        guard let agent = agents[agentID], let session = agent.tmux else { return }
        // Transition before typing so a repeated heartbeat cannot deliver it twice.
        do { try agents[agentID]?.state.userReplied() } catch { report(error); return }
        let provider = agent.provider, timing = timing, artifacts = agent.artifacts
        Task {
            let message = JSONValue.object(["id": response["reply_message_id"] ?? .string(""),
                                             "body": .string(reply), "attachments": response["reply_attachments"] ?? .array([])])
            let materialized = await InboundAttachments(api: api, tokens: tokens, report: { [weak self] in self?.fail($0) })
                .materialize([message], agentID: serverID(agentID), workDir: agent.configuration.workDir)
            let reply = materialized.first?["body"]?.string ?? reply
            guard agents[agentID]?.state.generation == agent.state.generation,
                  agents[agentID]?.tmux?.name == session.name, agents[agentID]?.completionRequested == false else { return }
            agents[agentID]?.lastPrompt = reply
            recordTyped(agentID: agentID, reply)
            try? await artifacts?.event(["type": "user_reply", "body": reply])
            do {
                try await Task.sleep(for: timing.replyDelay)
                guard agents[agentID]?.state.generation == agent.state.generation,
                      agents[agentID]?.completionRequested == false else { return }
                try await self.type(provider.formatPrompt(reply), into: session, provider: provider)
            } catch { self.report(error) }
        }
    }

    private func startCloseSequence(agentID: String, steps: [String]) {
        do { try agents[agentID]?.state.transition(.learnStart) } catch { report(error); return }
        if let agent = agents[agentID] {
            analytics.track("task_close_sequence_started", ["task_id": .string(agent.state.taskID), "agent_name": .string(agent.configuration.name),
                                                            "step_count": .number(Double(steps.count))])
        }
        agents[agentID]?.state.pendingSteps = steps
        agents[agentID]?.state.executedSteps = []
        guard let agent = agents[agentID], agent.tmux != nil else {
            Log.warn("[\(name(agentID))] startCloseSequence: no tmux session — completing task directly")
            Task { await self.requestCompletion(agentID: agentID, status: .closed) }
            return
        }
        let timeout = configuration.server.cleanupTimeout
        let generation = agent.state.generation
        agents[agentID]?.cleanupTimer = Task { [weak self] in
            do { try await Task.sleep(for: timeout) } catch { return }
            await self?.expireCleanup(agentID: agentID, generation: generation)
        }
        injectNextStep(agentID: agentID)
    }

    private func expireCleanup(agentID: String, generation: UInt64) async {
        guard let agent = agents[agentID], agent.state.generation == generation, agent.state.mode == .learning else { return }
        Log.warn("[\(name(agentID))] Cleanup timed out for task \(agent.state.taskID)")
        await requestCompletion(agentID: agentID, status: .closed)
    }

    private func advanceCloseStep(agentID: String) async {
        guard var state = agents[agentID]?.state else { return }
        if !state.pendingSteps.isEmpty { state.executedSteps.append(state.pendingSteps.removeFirst()) }
        agents[agentID]?.state.pendingSteps = state.pendingSteps
        agents[agentID]?.state.executedSteps = state.executedSteps
        if state.pendingSteps.isEmpty { await requestCompletion(agentID: agentID, status: .closed) }
        else { injectNextStep(agentID: agentID) }
    }

    private func injectNextStep(agentID: String) {
        guard let agent = agents[agentID], let step = agent.state.pendingSteps.first, let session = agent.tmux else { return }
        let index = agent.state.executedSteps.count + 1, total = index + agent.state.pendingSteps.count - 1
        Log.info("[\(agent.configuration.name)] Close step \(index)/\(total): \(Log.quote(step))")
        recordTyped(agentID: agentID, step)
        let provider = agent.provider
        Task {
            do {
                try await Task.sleep(for: .milliseconds(500))
                try await self.type(provider.formatPrompt(step), into: session, provider: provider)
            } catch { self.report(error) }
        }
    }

    /// Codex rewrites TaskSquad's `/tsq-x` skill calls to `$tsq-x` anywhere after whitespace.
    static func opensCodexSkillPicker(_ text: String) -> Bool {
        text.range(of: #"(^|\s)\$tsq-[A-Za-z0-9_-]+"#, options: .regularExpression) != nil
    }

    private nonisolated func type(_ text: String, into session: TmuxTaskSession, provider: ProviderKind) async throws {
        if provider == .codex {
            try await session.pasteText(text, timing: timing)
            // A `$tsq-…` skill token opens Codex's skill picker: the first Enter only
            // selects the skill, the second submits. An Enter on an empty composer is a no-op.
            if Self.opensCodexSkillPicker(text) {
                try await Task.sleep(for: timing.submitWait)
                _ = try await session.tmux.run(["send-keys", "-t", session.name, "C-m"])
            }
        } else { try await session.sendText(text, timing: timing) }
    }

    // MARK: Hook server (hooks/server.go, hooks/handlers.go)

    private func handleHook(_ request: LocalHTTPRequest) async -> LocalHTTPResponse {
        if request.path.hasPrefix("/agent/") { return await handleAgentAPI(request) }
        if let status = LocalHookAuth.rejection(request, token: hookCapability) { return .init(status: status) }
        let ok = LocalHTTPResponse.json(.object(["status": .string("ok")]))
        let query = Dictionary((request.components?.queryItems ?? []).map { ($0.name, $0.value ?? "") }) { first, _ in first }
        let agentParam = query["agent"] ?? "", taskParam = query["task_id"] ?? "", providerParam = query["provider"] ?? ""
        switch request.path {
        case "/hooks/stop":
            Log.info("[hooks] ★ POST /hooks/stop from 127.0.0.1 body: \(String(decoding: request.body, as: UTF8.self))")
            let event = HookAdapter.parseStop(provider: providerParam, body: request.body, isFailure: query["failure"] == "true")
            if event.ignore {
                Log.debug("[hooks] Stop ignored: the main turn is not over (provider=\(providerParam) session=\(event.sessionID))")
                return .json(.object(["status": .string("ignored")]))
            }
            if event.isFailure { Log.warn("[hooks] StopFailure received: agent=\(agentParam) task_id=\(taskParam) error_type=\(event.reason)") }
            Log.info("[hooks] Stop received: provider=\(providerParam) stop_reason=\(event.reason) transcript_path=\(event.transcriptPath)")
            analytics.track(event.isFailure ? "task_stop_failure" : "task_stop_received", ["task_id": .string(taskParam), "provider": .string(providerParam)])
            await dispatchStop(agentParam: agentParam, taskParam: taskParam, provider: providerParam, event: event)
            if !taskParam.isEmpty { await supervisor?.cancelForTask(taskParam) }
            return ok
        case "/hooks/codex":
            guard request.method == "POST" else { return .init(status: 405) }
            guard !agentParam.isEmpty, !taskParam.isEmpty else { return .init(status: 400) }
            let payload = HookAdapter.object(request.body)
            guard let thread = payload["thread-id"]?.string, !thread.isEmpty else { return .init(status: 400) }
            guard payload["type"]?.string == "agent-turn-complete" else { return .json(.object(["status": .string("ignored")])) }
            // Codex titles the thread in an auxiliary thread that also completes a turn; letting it
            // through would pin the wrong thread and post {"title":…} as the reply (Go: isCodexTitleTurn).
            if let inputs = payload["input-messages"]?.array?.map(\.string), inputs.count == 1,
               let first = inputs[0], first.hasPrefix("Generate a concise, single-line task title") {
                Log.debug("[hooks] Ignoring codex title-generation turn (thread=\(thread))")
                return .json(.object(["status": .string("ignored")]))
            }
            guard let key = matchingAgent(agentParam, taskParam), claimCodexTurn(agentID: key, taskID: taskParam, thread: thread, turn: payload["turn-id"]?.string ?? "") else {
                return .json(.object(["status": .string("ignored")]))
            }
            let event = HookAdapter.parseStop(provider: "codex", body: request.body, isFailure: false)
            await dispatchStop(agentParam: agentParam, taskParam: taskParam, provider: "codex", event: event)
            return ok
        case "/hooks/notification":
            Log.info("[hooks] ★ POST /hooks/notification from 127.0.0.1 body: \(String(decoding: request.body, as: UTF8.self))")
            let (message, transcript) = HookAdapter.parseNotification(body: request.body)
            Log.info("[hooks] Notification received: provider=\(providerParam) msg=\(Log.quote(message)) transcript_path=\(transcript)")
            let notifySession = HookAdapter.notificationSessionID(provider: providerParam, body: request.body)
            if let id = matchingAgent(agentParam, taskParam), agents[id]?.state.pinCLISessionID(notifySession) == false,
               ProviderKind.strictSessionPin(provider: providerParam) {
                Log.warn("[hooks] Notification session_id=\(Log.quote(notifySession)) does not match agent \(name(id))'s pinned CLI session for task_id=\(Log.quote(taskParam)) — ignoring")
            } else if let id = matchingAgent(agentParam, taskParam), agents[id]?.state.mode == .running {
                Task { await self.pause(agentID: id, hookMessage: "", transcriptPath: transcript,
                                        fallback: message.isEmpty ? "Waiting for your input" : message) }
            }
            return ok
        case "/hooks/after_agent":
            // No bundled CLI reports single model turns; Go accepts and ignores the payload too.
            return ok
        case "/hooks/tui-blocked":
            if let id = matchingAgent(agentParam, taskParam) {
                agents[id]?.state.setTUIBlocked(query["state"] == "on")
                Log.info("[hooks] tui-blocked: agent=\(name(id)) task_id=\(taskParam) blocked=\(query["state"] == "on")")
            } else { Log.debug("[hooks] tui-blocked ignored: no matching agent (agent=\(Log.quote(agentParam)) task_id=\(Log.quote(taskParam)))") }
            Task { await self.forcePoll() }
            return ok
        case "/hooks/opencode":
            return ok
        case "/hooks/terminal/input", "/hooks/terminal/close":
            return await handleTerminal(request)
        case "/hooks/skill":
            return await handleSkill(request, agentParam: agentParam)
        case "/hooks/attach":
            return await handleAttach(request)
        case "/hooks/supervisor":
            return await handleSupervisorVerdict(request)
        case "/hooks/trigger-supervisor":
            return await handleTriggerSupervisor(request)
        case "/hooks/event":
            return handleEvent(request, agentParam: agentParam, taskParam: taskParam, query: query)
        default:
            return .init(status: 404)
        }
    }

    /// `/agent/*` (Go: hooks/agent_api.go): an agent calls TaskSquad from inside its
    /// session with its TSQ_AGENT_TOKEN. The token names the agent and task; the call
    /// is forwarded as that agent with the daemon's own credential. The hook
    /// capability is not accepted here: it names no agent.
    private func handleAgentAPI(_ request: LocalHTTPRequest) async -> LocalHTTPResponse {
        func failure(_ status: Int, _ message: String) -> LocalHTTPResponse { .json(.object(["error": .string(message)]), status: status) }
        if let status = AgentAPIRoute.rejection(request) {
            return failure(status, "local native client required")
        }
        guard let binding = sessionAuth.resolve(AgentAPIRoute.bearer(request)) else {
            return failure(401, "missing or expired session token: run this from inside a TaskSquad task session")
        }
        guard runtimeKeys.contains(where: { agents[$0]?.configuration.id == binding.agentID && agents[$0]?.state.taskID == binding.taskID }) else {
            return failure(401, "session token is no longer active: its task has ended on this machine")
        }
        guard request.body.count <= 4 << 20 else { return failure(413, "request body too large") }
        let upstream: AgentAPIRoute.Upstream
        switch AgentAPIRoute.resolve(request) {
        case .forward(let route): upstream = route
        case .invalid(let message): return failure(400, message)
        case .notFound: return failure(404, "not found")
        }
        do {
            let token = try await tokens.token(forceRotation: false)
            var outgoing = try api.request(method: upstream.method, path: upstream.path, token: token, agentID: binding.agentID)
            if let body = upstream.body {
                outgoing.httpBody = body
                outgoing.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
            outgoing.setValue(binding.taskID, forHTTPHeaderField: "X-TSQ-Task")
            let result = try await api.transport.send(outgoing)
            Log.info("[hooks/agent] agent \(binding.agentID) task \(binding.taskID): \(request.method) \(request.path) → \(result.status)")
            return .init(status: result.status, headers: ["Content-Type": "application/json"], body: result.data)
        } catch {
            Log.error("[hooks/agent] \(upstream.method) \(upstream.path) for agent \(binding.agentID) task \(binding.taskID) failed: \(error.localizedDescription)")
            return failure(502, "TaskSquad API unreachable: \(error.localizedDescription)")
        }
    }

    /// POST /hooks/skill: a running session pushes a learned skill (Go: handleSkill).
    /// The pushing agent is the one wrapping up, else the `?agent=` match.
    private func handleSkill(_ request: LocalHTTPRequest, agentParam: String) async -> LocalHTTPResponse {
        guard request.method == "POST" else { return .init(status: 405) }
        guard let payload = try? JSONDecoder().decode(JSONValue.self, from: request.body),
              let name = payload["name"]?.string, !name.isEmpty, let content = payload["content"]?.string, !content.isEmpty
        else { return .init(status: 400, body: Data("invalid payload: name and content required".utf8)) }
        guard name.hasPrefix("tsq-") else { return .init(status: 400, body: Data("skill name must start with tsq-".utf8)) }
        let active = order.first { agents[$0]?.state.mode == .learning } ?? order.first { !agentParam.isEmpty && $0 == agentParam }
        guard let agentID = active else {
            Log.warn("[hooks/skill] No active agent found for skill push")
            return .init(status: 404, body: Data("no active agent".utf8))
        }
        do {
            let response = try await post(agentID: agentID, path: "/daemon/skills", body: .object([
                "name": .string(name), "description": .string(payload["description"]?.string ?? ""), "content": .string(content)]))
            Log.info("[hooks/skill] Agent \(self.name(agentID)) pushed skill \(Log.quote(name))")
            return .json(response)
        } catch {
            Log.error("[hooks/skill] Failed to push skill \(Log.quote(name)): \(error.localizedDescription)")
            return .init(status: 502, body: Data("upstream error: \(error.localizedDescription)".utf8)) }
    }

    private static let unsafeVerdictCharacters = try! NSRegularExpression(pattern: "[^\\x09\\x0A\\x0D\\x20-\\x7E]")

    /// POST /hooks/supervisor: `tsq report` from the supervisor session (Go: handleSupervisor).
    private func handleSupervisorVerdict(_ request: LocalHTTPRequest) async -> LocalHTTPResponse {
        guard request.method == "POST" else { return .init(status: 405, body: Data("method not allowed\n".utf8)) }
        guard let payload = try? JSONDecoder().decode(JSONValue.self, from: request.body), case .object = payload,
              let taskID = payload["task_id"]?.string, !taskID.isEmpty
        else { return .init(status: 400, body: Data("invalid payload: task_id required\n".utf8)) }
        let status = payload["status"]?.string ?? ""
        guard ["working_fine", "resolved", "cannot_help"].contains(status) else {
            return .init(status: 400, body: Data("status must be working_fine|resolved|cannot_help\n".utf8))
        }
        var fields = ["summary", "found", "action"].map { payload[$0]?.string ?? "" }
        guard fields.allSatisfy({ $0.utf8.count <= 1000 }) else {
            return .init(status: 400, body: Data("summary/found/action fields must be ≤1000 chars\n".utf8))
        }
        // Printable ASCII only, so nothing renders as markup or corrupts the thread.
        fields = fields.map { Self.unsafeVerdictCharacters.stringByReplacingMatches(in: $0, range: NSRange($0.startIndex..., in: $0), withTemplate: "") }
        Log.info("[hooks/supervisor] Verdict for task \(taskID): status=\(status) summary=\(Log.quote(fields[0]))")
        await supervisor?.handleVerdict(taskID: taskID, status: status, summary: fields[0], found: fields[1], action: fields[2])
        return .json(.object(["status": .string("ok")]))
    }

    /// POST /hooks/trigger-supervisor: the portal asks for a supervisor run now (Go: handleTriggerSupervisor).
    private func handleTriggerSupervisor(_ request: LocalHTTPRequest) async -> LocalHTTPResponse {
        guard request.method == "POST" else { return .init(status: 405, body: Data("method not allowed\n".utf8)) }
        guard let supervisor else { return .init(status: 503, body: Data("supervisor not configured\n".utf8)) }
        guard let taskID = (try? JSONDecoder().decode(JSONValue.self, from: request.body))?["task_id"]?.string, !taskID.isEmpty
        else { return .init(status: 400, body: Data("invalid payload: task_id required\n".utf8)) }
        do { try await supervisor.triggerForTask(taskID) } catch {
            Log.warn("[hooks/trigger-supervisor] \(error.localizedDescription)")
            var response = LocalHTTPResponse.json(.object(["error": .string(error.localizedDescription)]))
            response.status = 409
            return response
        }
        Log.info("[hooks/trigger-supervisor] Manual trigger accepted for task \(taskID)")
        return .json(.object(["status": .string("ok")]))
    }

    /// POST /hooks/event feeds the task's analytics collector. Observational only:
    /// it answers `{}` so blocking events (PreToolUse, UserPromptSubmit) proceed (Go: handleEvent).
    private func handleEvent(_ request: LocalHTTPRequest, agentParam: String, taskParam: String, query: [String: String]) -> LocalHTTPResponse {
        guard request.method == "POST" else { return .init(status: 405) }
        var body = request.body
        // Harnesses whose hooks POST no body (Claw) name the event in the URL.
        if let event = query["event"], !event.isEmpty, String(decoding: body, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            body = (try? JSONEncoder().encode(JSONValue.object(["hook_event_name": .string(event), "tool_name": .string(query["tool"] ?? "")]))) ?? Data()
        }
        // Only the agent's current task: a hook after close must not start an orphan collector.
        if !agentParam.isEmpty, !taskParam.isEmpty, body.count <= 4 << 20, let runtime = matchingAgent(agentParam, taskParam) {
            let key = runtime + "/" + taskParam
            let lifecycle = lifecycles[key] ?? SessionLifecycle()
            lifecycles[key] = lifecycle
            lifecycle.hook(body, now: Date())
            if let event = HookAdapter.object(body)["hook_event_name"]?.string, !event.isEmpty {
                agents[runtime]?.state.markStarted(event + " hook")
            }
            // A prompt typed in the terminal while the task waits opens a new turn, so
            // its Stop hook posts its own reply (Go: OnLifecycleHook).
            if HookAdapter.object(body)["hook_event_name"]?.string == "UserPromptSubmit" {
                agents[runtime]?.promptStartedAt = .now
                if agents[runtime]?.state.mode == .waitingInput { try? agents[runtime]?.state.userReplied() }
            }
            if let text = agents[runtime]?.statusTurn.line(body) { publishStatus(agentID: runtime, text: text) }
        }
        return .json(.object([:]))
    }

    /// Sends the inbox's live status line to the session's relay, throttled so a
    /// burst of tool calls sends only its latest line (Go: Agent.PublishStatus).
    func publishStatus(agentID: String, text: String) {
        guard let agent = agents[agentID], agent.relay != nil else { return }
        if text == agent.statusSent, agent.statusFlush == nil { return }
        agents[agentID]?.statusNext = text
        guard agent.statusFlush == nil else { return }
        let wait = agent.statusAt.map { LiveStatus.minInterval - (ContinuousClock.now - $0) } ?? .zero
        agents[agentID]?.statusFlush = Task { [weak self] in
            if wait > .zero { try? await Task.sleep(for: wait) }
            guard !Task.isCancelled else { return }
            await self?.flushStatus(agentID: agentID)
        }
    }

    private func flushStatus(agentID: String) async {
        agents[agentID]?.statusFlush = nil
        guard let agent = agents[agentID], let relay = agent.relay, agent.statusNext != agent.statusSent else { return }
        let text = agent.statusNext
        // Claimed before the send so a hook arriving meanwhile schedules its own flush.
        agents[agentID]?.statusSent = text
        agents[agentID]?.statusAt = .now
        do { try await relay.sendText(LiveStatus.frame(text)) }
        catch { Log.debug("[\(agent.configuration.name)] status frame not sent: \(error.localizedDescription)") }
    }

    /// Removes every collector for the agent, returning the task's (Go: metrics.Take).
    func takeLifecycle(agentID: String, taskID: String) -> SessionLifecycle? {
        let taken = lifecycles[agentID + "/" + taskID]
        lifecycles = lifecycles.filter { !$0.key.hasPrefix(agentID + "/") }
        return taken
    }

    /// POST /hooks/attach: `tsq send-image --task <id> <path>` sends an image back
    /// as part of the agent's response (Go: handleAttach, Agent.AttachImage).
    private func handleAttach(_ request: LocalHTTPRequest) async -> LocalHTTPResponse {
        guard request.method == "POST" else { return .init(status: 405) }
        guard let payload = try? JSONDecoder().decode(JSONValue.self, from: request.body),
              let taskID = payload["task_id"]?.string, !taskID.isEmpty, let path = payload["path"]?.string, !path.isEmpty
        else { return .init(status: 400, body: Data("invalid payload: task_id and path required".utf8)) }
        guard let agentID = matchingAgent("", taskID) else { return .init(status: 404, body: Data("no active agent for task".utf8)) }
        do {
            try await attachImage(agentID: agentID, path: path, caption: payload["caption"]?.string ?? "")
            return .json(.object(["status": .string("ok")]))
        } catch {
            fail("[hooks/attach] AttachImage failed for task \(taskID): \(error.localizedDescription)")
            return .init(status: 500, body: Data("attach failed: \(error.localizedDescription)".utf8))
        }
    }

    static func imageMIMEType(forExtension ext: String) -> String? {
        switch ext.lowercased() {
        case "png": "image/png"
        case "jpg", "jpeg": "image/jpeg"
        case "webp": "image/webp"
        case "gif": "image/gif"
        default: nil
        }
    }

    private func attachImage(agentID: String, path: String, caption: String) async throws {
        guard let sessionID = agents[agentID]?.state.sessionID, !sessionID.isEmpty else { throw ConfigurationError("no active session") }
        let url = URL(fileURLWithPath: path)
        let content: Data
        do { content = try Data(contentsOf: url) } catch { throw ConfigurationError("read image file: \(error.localizedDescription)") }
        guard let mime = Self.imageMIMEType(forExtension: url.pathExtension) else {
            throw ConfigurationError("unsupported image type: \(url.pathExtension.isEmpty ? "" : "." + url.pathExtension)")
        }
        let response = try await post(agentID: agentID, path: "/daemon/session/message", body: .object([
            "session_id": .string(sessionID), "type": .string("output"),
            "message": .string(caption.isEmpty ? "📎 Attached image" : caption)]))
        guard let messageID = response["message_id"]?.string, !messageID.isEmpty else { throw ConfigurationError("no message_id in response") }
        let uploader = ArtifactUploader(api: api, tokens: tokens, agentID: serverID(agentID))
        try await uploader.attach(sessionID: sessionID, messageID: messageID, filename: url.lastPathComponent, data: content, imageMIMEType: mime)
        Log.info("[\(name(agentID))] Sent image \(path) (message \(messageID))")
    }

    /// Hooks are routed by agent ID and rejected when their task is stale.
    private func matchingAgent(_ agentParam: String, _ taskParam: String) -> String? {
        runtimeKeys.first { id in
            guard let agent = agents[id], agentParam.isEmpty || id == agentParam || agent.configuration.id == agentParam else { return false }
            return taskParam.isEmpty || agent.state.taskID == taskParam
        }
    }

    private func claimCodexTurn(agentID: String, taskID: String, thread: String, turn: String) -> Bool {
        guard let agent = agents[agentID], agent.state.taskID == taskID, agents[agentID]?.state.pinCLISessionID(thread) == true else { return false }
        if agent.codexThread != thread { agents[agentID]?.codexThread = thread; agents[agentID]?.codexTurns = [] }
        if !turn.isEmpty && agents[agentID]?.codexTurns.contains(turn) == true { return false }
        agents[agentID]?.codexTurns.insert(turn)
        return true
    }

    private func dispatchStop(agentParam: String, taskParam: String, provider: String, event: HookStopEvent) async {
        guard let id = matchingAgent(agentParam, taskParam) else {
            Log.warn("[hooks] Stop received but no matching active agent found (agent=\(Log.quote(agentParam)) task_id=\(Log.quote(taskParam)))")
            return
        }
        // Reject hooks from an unrelated CLI process sharing this agent's hook URL.
        guard agents[id]?.state.pinCLISessionID(event.sessionID) == true || !ProviderKind.strictSessionPin(provider: provider) else {
            Log.warn("[hooks] Stop hook session_id=\(Log.quote(event.sessionID)) does not match agent \(name(id))'s pinned CLI session for task_id=\(Log.quote(taskParam)) — ignoring")
            return
        }
        switch agents[id]?.state.mode {
        case .learning:
            Log.debug("[hooks] Advancing close step for agent \(name(id))")
            Task { await self.advanceCloseStep(agentID: id) }
        case .running, .waitingInput:
            if event.isFailure {
                // Carry the provider's error text (e.g. Pi's "API key not valid") into the thread.
                agents[id]?.hookMessage = event.hookMessage
                Task { await self.requestCompletion(agentID: id, status: .crashed, transcriptPath: event.transcriptPath) }
            } else if provider == "pi", event.hookMessage.isEmpty {
                Log.debug("[hooks] PI stop with no message for agent \(name(id)) — deferring to process exit")
                // Pi fires agent_end with no text when its model call failed; completing "closed"
                // here would hide the exit code, so the process exit decides closed vs crashed.
                return
            } else if provider == "pi" {
                // Pi exits right after agent_end, so the turn is only recorded here (before
                // this response lets Pi exit); the exit path posts the reply and keeps the
                // task open for a follow-up that resumes the Pi session (Go: EndPipeTurn).
                guard agents[id]?.state.mode == .running, agents[id]?.completionRequested == false else { return }
                agents[id]?.hookMessage = event.hookMessage
                agents[id]?.pipeTurnTranscript = event.transcriptPath
                agents[id]?.pipeTurnEnded = true
            } else {
                Task { await self.pause(agentID: id, hookMessage: event.hookMessage, transcriptPath: event.transcriptPath) }
            }
        default:
            break
        }
    }

    private struct TerminalRequest: Decodable {
        let agentID: String, taskID: String, session: String
        let pane: String?, data: Data?, submit: Bool?
        enum CodingKeys: String, CodingKey { case agentID = "agent_id", taskID = "task_id", session, pane, data, submit }
    }

    /// Native-client terminal control; identity is rechecked against the live task.
    private func handleTerminal(_ request: LocalHTTPRequest) async -> LocalHTTPResponse {
        guard request.method == "POST" else { return .init(status: 405) }
        guard request.headers["origin"] == nil, request.headers["content-type"]?.hasPrefix("application/json") == true else {
            return .init(status: 403)
        }
        guard request.body.count <= 16 * 1024, let body = try? JSONDecoder().decode(TerminalRequest.self, from: request.body),
              !body.agentID.isEmpty, !body.taskID.isEmpty, !body.session.isEmpty else { return .init(status: 400) }
        guard agents[body.agentID] != nil else { return .init(status: 404) }
        guard let key = matchingAgent(body.agentID, body.taskID) else { return .init(status: 409) }
        if request.path == "/hooks/terminal/close" {
            guard await requestCompletion(agentID: key, status: .closed, expectedTask: body.taskID, expectedSession: body.session)
            else { return .init(status: 409) }
            await forcePoll()
            return .init(status: 204)
        }
        let data = body.data ?? Data(), submit = body.submit ?? false, pane = body.pane ?? ""
        guard !data.isEmpty, data.count <= 4096, !submit || data.contains(10) || data.contains(13) else { return .init(status: 409) }
        func active() -> TmuxTaskSession? {
            guard let agent = agents[key], agent.state.taskID == body.taskID, !agent.completionRequested, !agent.state.completing,
                  agent.state.mode == .running || agent.state.mode == .waitingInput,
                  let session = agent.tmux, session.name == body.session else { return nil }
            return session
        }
        guard let session = active(), await session.owns(pane: pane) else { return .init(status: 409) }
        // Revalidate after the ownership await, then reserve the new turn before
        // tmux can trigger a completion hook. Never roll back after a write error:
        // bytes may already have reached the provider.
        guard active() != nil else { return .init(status: 409) }
        if submit, active() != nil, agents[key]?.state.mode == .waitingInput {
            try? agents[key]?.state.userReplied()
        }
        do { try await session.sendBytes(data, pane: pane) } catch { report(error); return .init(status: 409) }
        if submit { await forcePoll() }
        return .init(status: 204)
    }

    // MARK: Text extraction

    static func injectKBNote(_ prompt: String, workDir: String) -> String {
        // Go's kb.Exists: at least one regular .md file under tsq/kb.
        guard Dreamer.kbExists(workDir: workDir) else { return prompt }
        return prompt + "\n\n## Knowledge base available\n"
            + "This project has a knowledge base at tsq/kb/. Run `tsq kb search <query>` "
            + "to look up package/API details before exploring the codebase from scratch."
    }

    /// Transcripts are written asynchronously by the CLI; retry briefly while empty.
    private static func transcriptText(provider: ProviderKind, path: String, retry: Bool = true) async -> String {
        guard !path.isEmpty else { return "" }
        let deadline = ContinuousClock.now.advanced(by: .seconds(retry ? 10 : 0))
        while true {
            let text = HookAdapter.extractTranscript(provider: provider, path: path)
            if !text.isEmpty || ContinuousClock.now >= deadline { return text }
            try? await Task.sleep(for: .milliseconds(500))
        }
    }

    private static func finalText(hookMessage: String, provider: ProviderKind, transcriptPath: String,
                                  capture: String, output: TaskOutput, agentName: String) async -> String {
        if !hookMessage.isEmpty {
            Log.info("[\(agentName)] Final text from hook message (\(hookMessage.count) chars)")
            return hookMessage
        }
        let transcript = await transcriptText(provider: provider, path: transcriptPath)
        if !transcript.isEmpty {
            Log.info("[\(agentName)] Final text from transcript (\(transcript.count) chars)")
            return transcript
        }
        if !capture.isEmpty {
            if !transcriptPath.isEmpty { Log.warn("[\(agentName)] Transcript read returned empty after 10s, falling back to stored tmux capture") }
            Log.info("[\(agentName)] Final text from tmux capture (\(capture.count) chars)")
            return capture
        }
        return output.finalText
    }

    private static func tail(_ text: String) -> String {
        String(decoding: text.utf8.suffix(10_000), as: UTF8.self)
    }

    /// Last visible terminal lines, minus echoes of the prompt (agent/output.go).
    private static func notifyMessage(capture: String, prompt: String, fallback: String) -> String {
        let cleanPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let lines = capture.components(separatedBy: "\n")
            .map { TaskOutput.cleanLine($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && (cleanPrompt.isEmpty || (!$0.contains(cleanPrompt) && !cleanPrompt.contains($0))) }
        return lines.isEmpty ? fallback : lines.suffix(15).joined(separator: "\n")
    }

    private func attachTranscript(uploader: ArtifactUploader, sessionID: String, messageID: String,
                                  transcriptPath: String, capture: String) async {
        guard !messageID.isEmpty else { return }
        do {
            if !transcriptPath.isEmpty, let data = FileManager.default.contents(atPath: transcriptPath) {
                try await uploader.attach(sessionID: sessionID, messageID: messageID, filename: "transcript.jsonl", data: data)
            } else if !capture.isEmpty {
                try await uploader.attach(sessionID: sessionID, messageID: messageID, filename: "transcript.txt", data: Data(capture.utf8))
            }
        } catch { report(error) }
    }

    private func post(agentID: String, path: String, body: JSONValue) async throws -> JSONValue {
        let token = try await tokens.token(forceRotation: false)
        let response = try await api.send(path: path, token: token, agentID: serverID(agentID), body: body)
        return response.data.isEmpty ? .object([:]) : try JSONDecoder().decode(JSONValue.self, from: response.data)
    }
    private func get(agentID: String, path: String) async throws -> JSONValue {
        let token = try await tokens.token(forceRotation: false)
        let response = try await api.send(method: "GET", path: path, token: token, agentID: serverID(agentID))
        return response.data.isEmpty ? .object([:]) : try JSONDecoder().decode(JSONValue.self, from: response.data)
    }
    private nonisolated func report(_ error: Error) { fail(error.localizedDescription) }
    /// Logged at ERROR (Go's logger) and shown by the app through onError.
    private nonisolated func fail(_ message: String) { Log.error(message); onError(message) }
    private func name(_ agentID: String) -> String { agents[agentID]?.configuration.name ?? agentID }
    /// Go's %v of a map[string]any: map[k:v ...] with sorted keys.
    static func goMap(_ value: JSONValue) -> String {
        guard case .object(let object) = value else { return "\(value)" }
        let fields = object.keys.sorted().map { key -> String in
            switch object[key] {
            case .string(let s)?: "\(key):\(s)"
            case .bool(let b)?: "\(key):\(b)"
            case .number(let n)?: "\(key):\(n == n.rounded() && abs(n) < 1e15 ? String(Int64(n)) : String(n))"
            case .null?, nil: "\(key):<nil>"
            default: "\(key):\(object[key]!)"
            }
        }
        return "map[" + fields.joined(separator: " ") + "]"
    }
}
