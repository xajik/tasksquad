import AppKit
import Observation
import TaskSquadCore
import TaskSquadPortal

@MainActor @Observable final class SandboxManager: Identifiable {
    /// The setup stages, in order, between the two resting states.
    enum Step: Int { case agents, mac, vm, ubuntu, login, connecting, connected }
    enum Page: Hashable { case new, box(UUID) }
    /// TaskSquad never installs software on the Mac by itself: the user approves the Homebrew command or installs Lima.
    enum Lima: Equatable { case ready, homebrew(command: String, outdated: Bool), manual(outdated: Bool) }
    struct Agent: Identifiable {
        let id: String
        let name: String
        let lastSeen: Date?
        let device: String?
        let heartbeat: Date?
    }

    var step = Step.agents
    var agents = [Agent]()
    var selection = ""
    var provider = "claude"
    var mount: String?
    var sshKeys = false
    var cpus = min(4, ProcessInfo.processInfo.activeProcessorCount)
    var memory = 8
    var disk = 50
    var extras = Set<String>()
    var page = Page.new
    /// Nil until checked.
    var lima: Lima?
    /// Setup is paused until the user signs in to the provider inside the VM.
    var awaitingLogin = false
    var current: SandboxMachine?
    var checks = [SandboxDependency]()
    var optional = Set<String>()
    var message = ""
    var error: String?
    var work: Task<Void, Never>?
    var states = [String: String]()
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
    var eligible: [Agent] { agents.filter { a in a.device == nil && !local.contains { $0.id == a.id } } }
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
        if states[box.id] == "Running", try await !runner.check("test -S \(SandboxMachine.guestAgent)", in: box) {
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
                         heartbeat: row["sandbox_seen"]?.number.map { Date(timeIntervalSince1970: $0 / 1000) })
        }
        if selected == nil { selection = eligible.first?.id ?? "" }
    }

    func refresh() async throws {
        step = .agents
        current = nil
        message = "Checking sandboxes…"
        try await checkLima()
        for box in local {
            states[box.id] = (try? await runner.status(box)) ?? "Lima unavailable"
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
        if let box = local.first(where: { $0.id == id }) { page = .box(box.device) }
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
        let box = try prepare(agent)
        boxes.append(box)
        page = .box(box.device)
        mount = nil; sshKeys = false; extras = []
        try await setUp(box)
    }

    /// Safe to repeat: each stage checks what is already there, so this also resumes and repairs.
    func setUp(_ box: SandboxMachine) async throws {
        reports[box.id] = nil
        try await scan(box, guest: false)
        try await checkLima()
        guard lima == .ready else { throw ConfigurationError("Sandboxes need Lima 2.2 or later. Install it, then resume setup.") }
        guard canContinue else { throw ConfigurationError("This Mac can't run sandboxes: \(blockers) unavailable.") }
        try await approve(box)
        guard canContinue else { throw ConfigurationError("The Ubuntu VM isn't usable: \(blockers) unavailable. Restart the sandbox, then retry.") }
        try await approve(box)
        let skipped = checks.filter { $0.state == .failed }.map(\.id)
        message = "Checking provider login…"
        defer { awaitingLogin = false }
        while try await !runner.check(box.loginCheck, in: box) {
            awaitingLogin = true
            message = "Waiting for you to sign in…"
            try await Task.sleep(for: .seconds(4))
        }
        awaitingLogin = false
        try await connect(box)
        try? await refresh()
        if box.sshKeys == true { try await shareKeys(box, true) }
        guard skipped.isEmpty else {
            throw ConfigurationError("The sandbox is running, but couldn't install \(skipped.formatted()). Use Repair to try again.")
        }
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

    func scan(_ box: SandboxMachine, guest: Bool) async throws {
        current = box
        step = guest ? .ubuntu : .mac
        optional = Set(box.extras ?? [])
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
        guard current == box, (step == .mac || step == .ubuntu), canContinue else { throw ConfigurationError("Resolve the failed checks before continuing.") }
        let guest = step == .ubuntu
        let target = guest ? box : nil
        var updated = false
        for i in checks.indices where checks[i].needsInstall {
            let item = checks[i]
            if item.optional && !optional.contains(item.id) { checks[i].state = .skipped; continue }
            guard let install = item.install else { throw ConfigurationError("Missing \(item.id).") }
            checks[i].state = .installing
            message = "Installing \(item.id)…"
            do {
                if try await !runner.check(item.check, in: target) {
                    if guest && !updated {
                        guard try await runner.check("apt-get update", in: box) else { throw ConfigurationError("Could not update Ubuntu package indexes.") }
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
                if item.optional && !Task.isCancelled { continue }
                throw error
            }
        }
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

    func connect(_ box: SandboxMachine) async throws {
        guard step == .login && current == box else { throw ConfigurationError("Complete setup first.") }
        message = "Checking provider login…"
        guard try await runner.check(box.loginCheck, in: box) else {
            throw ConfigurationError("Finish \(box.provider) login in Terminal, then retry.")
        }
        step = .connecting
        message = "Connecting the daemon…"
        let result = try await client.request(box.path, method: "PUT", body: .object([
            "device": .string(box.device.uuidString), "takeover": .bool(box.takeoverApproved)
        ]))
        guard let token = result["token"]?.string,
              try await runner.check(box.configure(token: token), in: box) else {
            throw ConfigurationError("Could not start the daemon. Check its service logs and retry.")
        }
        message = "Waiting for the first sandbox heartbeat…"
        for _ in 0..<45 {
            try await loadAgents()
            if agents.contains(where: { $0.device == box.device.uuidString && $0.heartbeat != nil }) {
                try await runner.lima(["autostart", "enable", "--condition=login", box.vm])
                if let i = boxes.firstIndex(where: { $0.device == box.device }) { boxes[i].configured = true }
                step = .connected
                message = "\(box.name) is online."
                return
            }
            try await Task.sleep(for: .seconds(2))
        }
        throw ConfigurationError("The sandbox has not checked in yet. Check the daemon logs and retry.")
    }

    func control(_ box: SandboxMachine, action: String) async throws {
        message = "\(action) \(box.name)…"
        if action == "Stop" || action == "Restart" {
            if box.configured { try await runner.lima(["autostart", "disable", box.vm]) }
            try await runner.lima(["stop", box.vm])
        }
        if action != "Stop" {
            try await runner.start(box, create: false)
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
        _ = try await client.request(box.path, method: "DELETE", body: .object(["device": .string(box.device.uuidString)]))
        if state != "Missing" { try await runner.lima(["delete", "--force", box.vm]) }
        if trash && FileManager.default.fileExists(atPath: box.workspace.path) {
            try box.prepareWorkspace()
            try FileManager.default.trashItem(at: box.workspace, resultingItemURL: nil)
        }
        var unshared = box
        unshared.sshKeys = false
        try await runner.linkAgent(unshared)
        boxes.removeAll { $0.device == box.device }
        reports[box.id] = nil
        page = .new
        try await refresh()
    }

    /// Runs every setup check inside a running sandbox in one pass, so the user learns what to repair before
    /// a task stalls on it (a Codex hook nobody can trust, a tool missing from an agent's PATH, a stale guide,
    /// a provider signed out, a daemon that stopped).
    func checkHealth(_ box: SandboxMachine) async {
        guard box.configured, states[box.id] == "Running" else { problems[box.id] = nil; return }
        let extras = Set(box.extras ?? [])
        let checks = (SandboxDependency.guest + SandboxDependency.runtime).filter { !$0.online && (!$0.optional || extras.contains($0.id)) }
        guard let report = try? await runChecks(checks, in: box) else { return }
        problems[box.id] = report.names(.failed)
    }

    /// The same checks as `tsq sandbox verify <vm>`: everything above, and that the server accepts this sandbox.
    func verify(_ box: SandboxMachine) async throws {
        message = "Verifying \(box.name)…"
        reports[box.id] = nil
        guard let report = try await runChecks(SandboxDependency.guest + SandboxDependency.runtime, in: box) else {
            throw ConfigurationError("The checks didn't finish. Make sure the sandbox is running, then verify again.")
        }
        reports[box.id] = report
        let online = Set(SandboxDependency.runtime.filter(\.online).map(\.id))
        problems[box.id] = report.names(.failed).filter { !online.contains($0) }
    }

    private func runChecks(_ checks: [SandboxDependency], in box: SandboxMachine) async throws -> SandboxReport? {
        let (code, output) = try await runner.shell(box, SandboxVerifier.script(checks))
        return code == 0 ? SandboxVerifier.report(output, for: checks, extras: Set(box.extras ?? [])) : nil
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
