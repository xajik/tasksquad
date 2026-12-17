import AppKit
import Observation
import TaskSquadCore
import TaskSquadPortal

@MainActor @Observable final class SandboxManager: Identifiable {
    enum Step { case agents, mac, ubuntu, login, connected }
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
    var current: SandboxMachine?
    var checks = [SandboxDependency]()
    var optional = Set<String>()
    var message = ""
    var error: String?
    var work: Task<Void, Never>?
    var states = [String: String]()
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
        boxes = (try? JSONDecoder().decode([SandboxMachine].self, from: defaults.data(forKey: Self.storage) ?? Data())) ?? []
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
        for box in local {
            states[box.id] = (try? await runner.status(box)) ?? "Lima unavailable"
        }
        try await loadAgents()
        message = ""
    }

    func begin(_ agent: Agent) async throws {
        let device = UUID()
        let slug = SandboxMachine.slug(agent.name)
        let collision = boxes.contains { $0.folder == slug } ||
            FileManager.default.fileExists(atPath: SandboxMachine.root.appendingPathComponent(slug).path)
        let folder = collision ? slug + "-" + device.uuidString.prefix(8).lowercased() : slug
        guard let port = (16100...17099).first(where: { port in !boxes.contains { $0.port == port } }) else {
            throw ConfigurationError("No available sandbox browser ports.")
        }
        let box = SandboxMachine(id: agent.id, team: team, server: client.baseURL.absoluteString, name: agent.name,
                                 provider: provider, folder: folder, port: port, device: device, takeoverApproved: agent.lastSeen != nil)
        try await scan(box, guest: false)
    }

    func scan(_ box: SandboxMachine, guest: Bool) async throws {
        current = box
        step = guest ? .ubuntu : .mac
        optional = []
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

    // Called only by the approval button. Recheck first because an earlier install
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
            } catch { checks[i].state = .failed; throw error }
        }
        if guest {
            message = "Configuring workspace, browser and memory…"
            guard try await runner.check(SandboxMachine.setup, in: box) else {
                throw ConfigurationError("Guest setup failed. Check the browser and memory services in Terminal.")
            }
            step = .login
            message = ""
        } else {
            if !boxes.contains(where: { $0.device == box.device }) { boxes.append(box) }
            message = "Starting Ubuntu in Lima…"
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
        message = "Removing \(box.name)…"
        let state = try await runner.status(box)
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
        boxes.removeAll { $0.device == box.device }
        try await refresh()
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
