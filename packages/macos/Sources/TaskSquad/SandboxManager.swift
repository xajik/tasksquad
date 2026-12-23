import AppKit
import Observation
import TaskSquadCore
import TaskSquadPortal

@MainActor @Observable final class SandboxManager: Identifiable {
    /// The setup stages, in order, between the two resting states.
    enum Step: Int { case agents, mac, vm, ubuntu, login, waiting, connecting, connected }
    enum Page: Hashable { case new, box(UUID) }
    /// TaskSquad never installs software on the Mac by itself: the user approves the Homebrew command or installs Lima.
    enum Lima: Equatable { case ready, homebrew(command: String, outdated: Bool), manual(outdated: Bool) }
    struct Agent: Identifiable {
        let id: String
        let name: String
        let lastSeen: Date?
        let device: String?
        let heartbeat: Date?
        /// Has an open task or Portal.
        var busy = false
    }

    var step = Step.agents
    var agents = [Agent]()
    var selection = ""
    var provider = "claude"
    var mount: String?
    var sshKeys = false
    /// Logins and tokens entered in the form, written to the shared folder's secrets.env.
    var secrets = [SandboxSecrets.Entry()]
    var cpus = min(4, ProcessInfo.processInfo.activeProcessorCount)
    var memory = 8
    var disk = 50
    var extras = Set<String>()
    var page = Page.new
    /// Nil until checked.
    var lima: Lima?
    /// Setup is paused until the user signs in to the provider inside the VM.
    var awaitingLogin = false
    /// The provider that sign-in is for.
    var signingIn: SandboxProvider?
    /// The agent being added to a sandbox that already works.
    var adding: SandboxMachine.Member?
    /// Agents whose open tasks and Portals hold up a restart of the daemon.
    var waitingOn = [String]()
    /// The user chose to end them instead.
    var forceQuit = false
    var current: SandboxMachine?
    var checks = [SandboxDependency]()
    var optional = Set<String>()
    var message = ""
    var error: String?
    var work: Task<Void, Never>?
    var states = [String: String]()
    var updatingVM: String?
    var updatedVersions = [String: String]()
    /// What each running sandbox fails, by name: empty when healthy, absent until checked.
    var problems = [String: [String]]()
    /// The last verification the user asked for, by sandbox.
    var reports = [String: SandboxReport]()
    var boxes: [SandboxMachine] {
        didSet { defaults.set(try? JSONEncoder().encode(boxes), forKey: Self.storage) }
    }
    private static let storage = "sandbox.machines.v1"
    let defaults: UserDefaults
    let runner: SandboxRunner
    let client: CustomerAPI
    let team: String
    var local: [SandboxMachine] { boxes.filter { $0.team == team && $0.server == client.baseURL.absoluteString } }
    var eligible: [Agent] { agents.filter { a in a.device == nil && !local.contains { $0.members.contains { $0.id == a.id } } } }
    var selected: Agent? { eligible.first { $0.id == selection } }
    var busy: Bool { work != nil }

    init(client: CustomerAPI, team: String, defaults: UserDefaults = .standard, runner: SandboxRunner = SandboxRunner()) {
        self.client = client
        self.team = team
        self.defaults = defaults
        self.runner = runner
        boxes = Self.saved(defaults)
    }

    private static func saved(_ defaults: UserDefaults) -> [SandboxMachine] {
        (try? JSONDecoder().decode([SandboxMachine].self, from: defaults.data(forKey: storage) ?? Data())) ?? []
    }

    /// Run at launch: the Mac's SSH agent has a new socket after each login.
    static func relinkAgents(defaults: UserDefaults = .standard, runner: SandboxRunner = SandboxRunner()) async {
        for box in saved(defaults) where box.sshKeys == true { _ = try? await runner.linkAgent(box) }
    }

    func shareKeys(_ box: SandboxMachine, _ share: Bool) async throws {
        guard let i = boxes.firstIndex(where: { $0.device == box.device }) else { return }
        message = share ? "Sharing SSH keys…" : "Stopping SSH key sharing…"
        var updated = boxes[i]
        updated.sshKeys = share
        let socket = try await runner.linkAgent(updated)
        boxes[i] = updated
        guard let socket else { return }
        guard try await runner.agentHasKeys(socket) else {
            throw ConfigurationError("Sharing is on, but this Mac's SSH agent has no keys loaded. In Terminal, run ssh-add --apple-use-keychain followed by your key's path, such as ~/.ssh/id_ed25519.")
        }
        if states[box.vm] == "Running", try await !runner.check("test -S \(SandboxMachine.guestAgent)", in: box) {
            throw ConfigurationError("Sharing is on, but the sandbox isn't connected to it yet. Restart the sandbox.")
        }
    }

    func perform(_ action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        error = nil
        work = Task {
            defer { work = nil }
            do { try await action() }
            catch where Task.isCancelled { self.error = "Setup paused. Retry to check the current state." }
            catch { self.error = error.localizedDescription }
        }
    }

    func loadAgents() async throws {
        let result = try await client.request(["teams", team, "sandboxes"])
        agents = (result["agents"]?.array ?? []).compactMap { row in
            guard let id = row["id"]?.string, let name = row["name"]?.string else { return nil }
            return Agent(id: id, name: name,
                         lastSeen: row["last_seen"]?.number.map { Date(timeIntervalSince1970: $0 / 1000) },
                         device: row["sandbox_id"]?.string,
                         heartbeat: row["sandbox_seen"]?.number.map { Date(timeIntervalSince1970: $0 / 1000) },
                         busy: row["busy"]?.number == 1)
        }
        if selected == nil { selection = eligible.first?.id ?? "" }
    }

    func refresh() async throws {
        step = .agents
        current = nil
        adding = nil
        message = "Checking sandboxes…"
        try await checkLima()
        for box in local {
            states[box.vm] = (try? await runner.status(box)) ?? "Lima unavailable"
            Task { await checkHealth(box) }
        }
        try await loadAgents()
        message = ""
    }

    /// Validates a folder to share with the next sandbox. Nil goes back to a new managed folder.
    func choose(_ url: URL?) {
        error = nil
        do { mount = try url.map(available) }
        catch { self.error = error.localizedDescription }
    }

    private func available(_ url: URL) throws -> String {
        let path = try SandboxMachine.shareable(url)
        if let other = boxes.first(where: { SandboxMachine.overlaps(path, $0.workspace.path) }) {
            throw ConfigurationError("This folder overlaps the one shared with \(other.name). Choose a separate folder for each sandbox.")
        }
        return path
    }

    /// Shows an agent's sandbox, or the form with that agent selected.
    func open(agent id: String) {
        if let box = local.first(where: { $0.members.contains { $0.id == id } }) { page = .box(box.device) }
        else { page = .new; selection = id }
    }

    func createAgent(named name: String) async throws {
        message = "Creating \(name)…"
        let result = try await client.request(["teams", team, "agents"], method: "POST", body: .object(["name": .string(name)]))
        if let id = result["id"]?.string { selection = id }
        try await loadAgents()
    }

    func checkLima() async throws {
        guard let item = SandboxDependency.host.first(where: { $0.id == "Lima 2.2+" }) else { return }
        if try await runner.check(item.check, in: nil) { lima = .ready; return }
        let outdated = try await runner.check("command -v limactl", in: nil)
        // Homebrew can only upgrade a Lima that it installed.
        let homebrew = try await runner.check(outdated ? "brew list --versions lima" : "brew --version", in: nil)
        lima = homebrew ? .homebrew(command: outdated ? "brew upgrade lima" : "brew install lima", outdated: outdated)
                        : .manual(outdated: outdated)
    }

    /// Runs only from the button that shows this command.
    func installLima() async throws {
        guard case .homebrew(let command, _) = lima else { return }
        message = "Running \(command)…"
        let finished = try await runner.check(command, in: nil)
        try await checkLima()
        guard finished, lima == .ready else {
            throw ConfigurationError("Homebrew couldn't finish. Run \(command) in Terminal to see why, then check again.")
        }
    }

    /// Everything from the form to a running agent. The form lists what gets installed.
    func create(_ agent: Agent) async throws {
        let entered = try SandboxSecrets.validated(secrets)
        let box = try prepare(agent)
        // Only secrets the user typed change the folder: a chosen folder is otherwise left as it is.
        if !entered.isEmpty {
            try box.prepareWorkspace()
            try SandboxSecrets.save(entered, in: box.workspace)
        }
        boxes.append(box)
        page = .box(box.device)
        mount = nil; sshKeys = false; extras = []; secrets = [.init()]
        try await setUp(box)
    }

    /// Replaces the sandbox's secrets with these. Agents read them at their next command; nothing restarts.
    func saveSecrets(_ entries: [SandboxSecrets.Entry], for box: SandboxMachine) throws {
        let pairs = try SandboxSecrets.validated(entries)
        try box.prepareWorkspace()
        try SandboxSecrets.save(pairs, in: box.workspace, replacing: true)
    }

    /// Safe to repeat: each stage checks what is already there, so this also resumes and repairs.
    func setUp(_ box: SandboxMachine) async throws {
        reports[box.vm] = nil
        try await scan(box, guest: false)
        try await checkLima()
        guard lima == .ready else { throw ConfigurationError("Sandboxes need Lima 2.2 or later. Install it, then resume setup.") }
        guard canContinue else { throw ConfigurationError("This Mac can't run sandboxes: \(blockers) unavailable.") }
        try await approve(box)
        guard canContinue else { throw ConfigurationError("The Ubuntu VM isn't usable: \(blockers) unavailable. Restart the sandbox, then retry.") }
        try await approve(box)
        let skipped = checks.filter { $0.state == .failed }.map(\.id)
        try await signIn(box.members, in: box)
        if box.members.count > 1 { try await requireSeveralAgents(box) }
        let lost = try await connect(box)
        try? await refresh()
        if box.sshKeys == true { try await shareKeys(box, true) }
        guard lost.isEmpty else {
            throw ConfigurationError("The sandbox is running, but TaskSquad no longer lets it run \(lost.formatted()). If you deleted the agent or moved it elsewhere, remove it from the sandbox.")
        }
        guard skipped.isEmpty else {
            throw ConfigurationError("The sandbox is running, but couldn't install \(skipped.formatted()). Use Repair to try again.")
        }
    }

    /// Setup goes on by itself once the user has signed in to each provider these agents use.
    private func signIn(_ members: [SandboxMachine.Member], in box: SandboxMachine) async throws {
        message = "Checking provider login…"
        defer { awaitingLogin = false; signingIn = nil }
        for provider in Set(members.map(\.cli)).sorted(by: { $0.rawValue < $1.rawValue }) {
            while try await !runner.check(provider.loginCheck, in: box) {
                signingIn = provider
                awaitingLogin = true
                message = "Waiting for you to sign in…"
                try await Task.sleep(for: .seconds(4))
            }
            awaitingLogin = false
        }
    }

    /// The daemon in the VM updates itself, but only once it's idle, so it can still be too old for a second agent.
    private func requireSeveralAgents(_ box: SandboxMachine) async throws {
        if try await runner.check(SandboxMachine.supportsSeveralAgents, in: box) { return }
        message = "Updating the TaskSquad daemon…"
        guard let install = SandboxDependency.guest.first(where: { $0.id == "TaskSquad daemon" })?.install,
              try await runner.check(install, in: box),
              try await runner.check(SandboxMachine.supportsSeveralAgents, in: box) else {
            throw ConfigurationError("Couldn't get a TaskSquad daemon that runs several agents. Check the sandbox's internet connection, then try again.")
        }
    }

    private func index(_ box: SandboxMachine) throws -> Int {
        guard let i = boxes.firstIndex(where: { $0.device == box.device }) else { throw ConfigurationError("This sandbox no longer exists.") }
        return i
    }

    /// Adds an agent to a working sandbox. Its other agents keep running until the daemon has to restart.
    func add(_ agent: Agent, to box: SandboxMachine) async throws {
        let i = try index(box)
        guard boxes[i].configured else { throw ConfigurationError("Finish setting up the sandbox first.") }
        guard !boxes.contains(where: { $0.members.contains { $0.id == agent.id } }) else {
            throw ConfigurationError("\(agent.name) already has a sandbox on this Mac.")
        }
        let member = SandboxMachine.Member(id: agent.id, name: agent.name, provider: provider,
                                           configName: boxes[i].configName(for: agent.name), takeover: agent.lastSeen != nil)
        boxes[i].members.append(member)
        try await finishAdding(member, to: boxes[i])
    }

    /// Safe to repeat, like `setUp`.
    func finishAdding(_ member: SandboxMachine.Member, to box: SandboxMachine) async throws {
        guard states[box.vm] == "Running" else { throw ConfigurationError("Start the sandbox, then try again.") }
        reports[box.vm] = nil
        adding = member
        try await scan(box, guest: true, for: box.connected + [member])
        guard canContinue else { throw ConfigurationError("The Ubuntu VM isn't usable: \(blockers) unavailable. Restart the sandbox, then retry.") }
        try await install(in: box)
        guard try await runner.check(box.guide, in: box) else { throw ConfigurationError("Couldn't write the agent's guide. Try again.") }
        try await requireSeveralAgents(box)
        step = .login
        try await signIn([member], in: box)
        try await waitUntilIdle(box)
        step = .connecting
        message = "Connecting \(member.name)…"
        _ = try await client.request(box.path(member), method: "PUT", body: .object([
            "device": .string(box.device.uuidString), "takeover": .bool(member.takeover), "join": .bool(true)
        ]))
        do {
            guard try await runner.check(box.configure(token: nil, for: box.connected + [member]), in: box) else {
                throw ConfigurationError("Could not restart the daemon. Check its service logs and retry.")
            }
            try await waitForHeartbeat([member], in: box)
        } catch {
            // The other agents worked before this, so put the daemon back. Not cancelled along with the setup.
            let runner = runner
            _ = try? await Task.detached { try await runner.check(box.configure(token: nil, for: box.connected), in: box) }.value
            throw error
        }
        let i = try index(box)
        if let m = boxes[i].members.firstIndex(where: { $0.id == member.id }) { boxes[i].members[m].connected = true }
        try? await refresh()
        message = "\(member.name) is online."
    }

    /// Takes one agent out of a sandbox. The agent stays in the project.
    func removeAgent(_ member: SandboxMachine.Member, from box: SandboxMachine) async throws {
        let others = box.connected.filter { $0.id != member.id }
        guard !others.isEmpty else { throw ConfigurationError("A sandbox needs an agent. Add another one first, or delete the sandbox.") }
        if member.connected {
            guard states[box.vm] == "Running" else { throw ConfigurationError("Start the sandbox, then try again.") }
            try await waitUntilIdle(box)
        }
        message = "Removing \(member.name)…"
        _ = try await client.request(box.path(member), method: "DELETE", body: .object(["device": .string(box.device.uuidString)]))
        if member.connected {
            guard try await runner.check(box.configure(token: nil, for: others), in: box) else {
                throw ConfigurationError("\(member.name) no longer gets tasks, but the daemon didn't restart. Try again.")
            }
        }
        let i = try index(box)
        boxes[i].members.removeAll { $0.id == member.id }
        reports[box.vm] = nil
        try? await refresh()
    }

    /// The daemon reads its agents only when it starts, and a restart ends their open tasks and Portals.
    private func waitUntilIdle(_ box: SandboxMachine) async throws {
        forceQuit = false
        defer { waitingOn = []; forceQuit = false }
        let ids = Set(box.connected.map(\.id))
        while true {
            try await loadAgents()
            waitingOn = agents.filter { $0.busy && $0.device == box.device.uuidString && ids.contains($0.id) }.map(\.name)
            if waitingOn.isEmpty { return }
            step = .waiting
            message = "Waiting for running tasks to finish…"
            for _ in 0..<20 {
                if forceQuit { return }
                try await Task.sleep(for: .milliseconds(200))
            }
        }
    }

    private func waitForHeartbeat(_ members: [SandboxMachine.Member], in box: SandboxMachine) async throws {
        message = "Waiting for the first sandbox heartbeat…"
        for _ in 0..<45 {
            try await loadAgents()
            let online = Set(agents.filter { $0.device == box.device.uuidString && $0.heartbeat != nil }.map(\.id))
            if members.allSatisfy({ online.contains($0.id) }) { return }
            try await Task.sleep(for: .seconds(2))
        }
        throw ConfigurationError("The sandbox has not checked in yet. Check the daemon logs and retry.")
    }

    private var blockers: String { checks.filter { $0.state != .verified && !$0.optional && $0.install == nil }.map(\.id).formatted() }

    func prepare(_ agent: Agent) throws -> SandboxMachine {
        guard client.baseURL.scheme == "https" else { throw ConfigurationError("Sandboxes need an HTTPS server address.") }
        let mount = try mount.map { try available(URL(fileURLWithPath: $0)) }
        let device = UUID()
        let slug = SandboxMachine.slug(agent.name)
        let collision = boxes.contains { $0.folder == slug } ||
            FileManager.default.fileExists(atPath: SandboxMachine.root.appendingPathComponent(slug).path)
        let folder = collision ? slug + "-" + device.uuidString.prefix(8).lowercased() : slug
        guard let port = (16100...17099).first(where: { port in !boxes.contains { $0.port == port } }) else {
            throw ConfigurationError("No available sandbox browser ports.")
        }
        let box = SandboxMachine(id: agent.id, team: team, server: client.baseURL.absoluteString, name: agent.name,
                                 provider: provider, folder: folder, port: port, device: device, takeoverApproved: agent.lastSeen != nil, mount: mount, sshKeys: sshKeys,
                                 cpus: cpus, memory: memory, disk: disk, extras: extras.sorted())
        return box
    }

    func scan(_ box: SandboxMachine, guest: Bool, for members: [SandboxMachine.Member]? = nil) async throws {
        current = box
        step = guest ? .ubuntu : .mac
        optional = box.tools(for: members ?? box.members)
        checks = guest ? SandboxDependency.guest : SandboxDependency.host
        for i in checks.indices {
            try Task.checkCancellation()
            checks[i].state = .checking
            message = "Checking \(checks[i].id)…"
            let target = guest ? box : nil
            if try await runner.check(checks[i].check, in: target) {
                checks[i].state = .verified
            } else if let existing = checks[i].existing, try await runner.check(existing, in: target) {
                checks[i].state = .incompatible
                if !guest { checks[i].install = "brew upgrade lima" }
            } else {
                checks[i].state = .missing
            }
        }
        message = ""
    }

    var pending: [SandboxDependency] { checks.filter { $0.needsInstall && (!$0.optional || optional.contains($0.id)) } }
    var canContinue: Bool {
        guard !checks.isEmpty, checks.allSatisfy({ $0.state == .verified || $0.needsInstall || $0.state == .skipped }),
              pending.allSatisfy({ $0.install != nil }) else { return false }
        return !(step == .mac && pending.contains { $0.id == "Lima 2.2+" } &&
                 checks.contains { $0.id == "Homebrew" && $0.needsInstall })
    }

    // Runs only after the user starts setup from the form that lists these installs. Recheck first because an earlier install
    // may have provided a later dependency (for example, Node.js provides npm).
    func approve(_ box: SandboxMachine) async throws {
        guard current?.device == box.device, (step == .mac || step == .ubuntu), canContinue else { throw ConfigurationError("Resolve the failed checks before continuing.") }
        let guest = step == .ubuntu
        try await install(in: guest ? box : nil)
        if guest {
            message = "Configuring workspace, browser and memory…"
            guard try await runner.check(box.setup, in: box) else {
                throw ConfigurationError("Guest setup failed. Check the browser and memory services in Terminal.")
            }
            step = .login
            message = ""
        } else {
            if !boxes.contains(where: { $0.device == box.device }) { boxes.append(box) }
            step = .vm
            message = "Creating the Ubuntu VM and mounting the folder…"
            try await runner.start(box, create: true)
            try await scan(box, guest: true)
        }
    }

    /// Installs what the last scan found missing, in the VM or, without one, on this Mac.
    private func install(in target: SandboxMachine?) async throws {
        var updated = false
        for i in checks.indices where checks[i].needsInstall {
            let item = checks[i]
            if item.optional && !optional.contains(item.id) { checks[i].state = .skipped; continue }
            guard let install = item.install else { throw ConfigurationError("Missing \(item.id).") }
            checks[i].state = .installing
            message = "Installing \(item.id)…"
            do {
                if try await !runner.check(item.check, in: target) {
                    if let target, !updated {
                        guard try await runner.check("apt-get update", in: target) else { throw ConfigurationError("Could not update Ubuntu package indexes.") }
                        updated = true
                    }
                    guard try await runner.check(install, in: target),
                          try await runner.check(item.check, in: target) else {
                        throw ConfigurationError("Could not verify \(item.id). Review the command and retry.")
                    }
                }
                checks[i].state = .verified
            } catch {
                checks[i].state = .failed
                // An optional tool must not cost the user the whole sandbox.
                if item.optional && item.provider == nil && !Task.isCancelled { continue }
                throw error
            }
        }
    }

    /// Connects every agent on a new credential. Returns the ones the server refused, unless it refused them all.
    @discardableResult func connect(_ box: SandboxMachine) async throws -> [String] {
        guard step == .login && current?.device == box.device else { throw ConfigurationError("Complete setup first.") }
        for provider in Set(box.members.map(\.cli)) {
            guard try await runner.check(provider.loginCheck, in: box) else {
                throw ConfigurationError("Finish \(provider.title) login in Terminal, then retry.")
            }
        }
        step = .connecting
        message = "Connecting the daemon…"
        var token: String?, claimed = [SandboxMachine.Member](), lost = [String](), refusal: (any Error)?
        // The first one accepted renews the credential for all that are in the sandbox; the rest join it.
        for member in box.connected + box.members.filter({ !$0.connected }) {
            var body: [String: JSONValue] = ["device": .string(box.device.uuidString), "takeover": .bool(member.takeover)]
            if token != nil { body["join"] = .bool(true) }
            do {
                let result = try await client.request(box.path(member), method: "PUT", body: .object(body))
                token = token ?? result["token"]?.string
                claimed.append(member)
            } catch let error as CustomerAPIError where error.status == 409 {
                lost.append(member.name)
                refusal = error
            }
        }
        if claimed.isEmpty, let refusal { throw refusal }
        guard let token, try await runner.check(box.configure(token: token, for: claimed), in: box) else {
            throw ConfigurationError("Could not start the daemon. Check its service logs and retry.")
        }
        try await waitForHeartbeat(claimed, in: box)
        try await runner.lima(["autostart", "enable", "--condition=login", box.vm])
        if let i = boxes.firstIndex(where: { $0.device == box.device }) {
            boxes[i].configured = true
            // Left alone in a sandbox with only its first agent, so an older app can still read it.
            if boxes[i].agents != nil {
                for m in boxes[i].members.indices { boxes[i].members[m].connected = claimed.contains { $0.id == boxes[i].members[m].id } }
            }
        }
        step = .connected
        message = "\(box.name) is online."
        return lost
    }

    /// Explicitly confirmed in SandboxDetail, including the restart of busy agents.
    func forceUpdate(_ box: SandboxMachine) async throws {
        guard box.configured, states[box.vm] == "Running" else {
            throw ConfigurationError("Start a configured sandbox before updating tsq.")
        }
        updatingVM = box.vm
        defer { updatingVM = nil }
        updatedVersions[box.vm] = nil
        reports[box.vm] = nil
        let (status, output) = try await runner.shell(box, SandboxMachine.forceUpdateScript())
        guard status == 0, let version = output.split(separator: "\n").last, version.hasPrefix("tsq ") else {
            if output.split(separator: "\n").contains("restart") {
                throw ConfigurationError("Couldn’t verify the restarted tsq service in \(box.name). Check Logs in Tools.")
            }
            throw ConfigurationError("Couldn’t update tsq in \(box.name). Check the VM’s internet connection or run Repair.")
        }
        updatedVersions[box.vm] = String(version)
        await checkHealth(box)
        try? await loadAgents()
    }

    func control(_ box: SandboxMachine, action: String) async throws {
        message = "\(action) \(box.name)…"
        if action == "Stop" || action == "Restart" {
            if box.configured { try await runner.lima(["autostart", "disable", box.vm]) }
            try await runner.lima(["stop", box.vm])
        }
        if action != "Stop" {
            try await runner.start(box, create: false)
            // A kill switch disables these in the guest; starting the sandbox by hand brings them back.
            if box.configured { _ = try await runner.check(SandboxMachine.enableDaemon, in: box) }
            if box.configured { try await runner.lima(["autostart", "enable", "--condition=login", box.vm]) }
        }
        try await refresh()
    }

    func remove(_ box: SandboxMachine, trash: Bool) async throws {
        guard !trash || box.mount == nil else { throw ConfigurationError("TaskSquad never deletes a folder you chose to share.") }
        message = "Removing \(box.name)…"
        // Setup can fail before Lima is there, and that sandbox must still be removable.
        let state = try await runner.check("command -v limactl", in: nil) ? runner.status(box) : "Missing"
        if state != "Missing" {
            if box.configured && state == "Running" { try await runner.lima(["autostart", "disable", box.vm]) }
            if state == "Running" { try await runner.lima(["stop", box.vm]) }
        }
        for member in box.members {
            _ = try await client.request(box.path(member), method: "DELETE", body: .object(["device": .string(box.device.uuidString)]))
        }
        if state != "Missing" { try await runner.lima(["delete", "--force", box.vm]) }
        if trash && FileManager.default.fileExists(atPath: box.workspace.path) {
            try box.prepareWorkspace()
            try FileManager.default.trashItem(at: box.workspace, resultingItemURL: nil)
        }
        var unshared = box
        unshared.sshKeys = false
        try await runner.linkAgent(unshared)
        boxes.removeAll { $0.device == box.device }
        reports[box.vm] = nil
        page = .new
        try await refresh()
    }

    /// Runs every setup check inside a running sandbox in one pass, so the user learns what to repair before
    /// a task stalls on it (a Codex hook nobody can trust, a tool missing from an agent's PATH, a stale guide,
    /// a provider signed out, a daemon that stopped).
    func checkHealth(_ box: SandboxMachine) async {
        guard box.configured, states[box.vm] == "Running" else { problems[box.vm] = nil; return }
        let extras = box.tools(for: box.connected)
        let checks = (SandboxDependency.guest + SandboxDependency.runtime).filter { !$0.online && (!$0.optional || extras.contains($0.id)) }
        guard let report = try? await runChecks(checks, in: box) else { return }
        problems[box.vm] = report.names(.failed)
    }

    /// The same checks as `tsq sandbox verify <vm>`: everything above, and that the server accepts this sandbox.
    func verify(_ box: SandboxMachine) async throws {
        message = "Verifying \(box.name)…"
        reports[box.vm] = nil
        guard let report = try await runChecks(SandboxDependency.guest + SandboxDependency.runtime, in: box) else {
            throw ConfigurationError("The checks didn't finish. Make sure the sandbox is running, then verify again.")
        }
        reports[box.vm] = report
        let online = Set(SandboxDependency.runtime.filter(\.online).map(\.id))
        problems[box.vm] = report.names(.failed).filter { !online.contains($0) }
    }

    private func runChecks(_ checks: [SandboxDependency], in box: SandboxMachine) async throws -> SandboxReport? {
        let (code, output) = try await runner.shell(box, SandboxVerifier.script(checks))
        return code == 0 ? SandboxVerifier.report(output, for: checks, extras: box.tools(for: box.connected)) : nil
    }

    /// The browser viewer's password stays in the VM and is read only when asked for.
    func copyBrowserPassword(_ box: SandboxMachine) async throws {
        let (code, password) = try await runner.shell(box, "cat \(SandboxMachine.viewerPassword)")
        guard code == 0, !password.isEmpty, !password.contains(where: \.isWhitespace) else {
            throw ConfigurationError("The browser has no password yet. Use Repair to update the sandbox, then retry.")
        }
        let item = NSPasteboardItem()
        item.setString(password, forType: .string)
        // Asks clipboard managers not to keep it.
        item.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([item])
        message = "Browser password copied."
    }

    func terminal(_ box: SandboxMachine, _ command: [String] = ["bash", "-l"]) {
        let args = ["limactl", "shell", "--workdir=/", box.vm, "sudo", "-H"] + command
        let line = "export PATH=\(SandboxRunner.path); unset LIMA_HOME; " + args.joined(separator: " ")
        // Use a private, self-removing Terminal launcher. No Apple Events permission
        // or credentials in the command. All arguments are fixed or derived from UUIDs.
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("TaskSquad-\(UUID()).command")
        let script = "#!/bin/bash\nrm -f -- \"$0\"\n" + line + "\n"
        guard FileManager.default.createFile(atPath: file.path, contents: Data(script.utf8), attributes: [.posixPermissions: 0o700]),
              NSWorkspace.shared.open(file) else {
            try? FileManager.default.removeItem(at: file)
            error = "Run this in Terminal\n\(line)"
            return
        }
    }
}
