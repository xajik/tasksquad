import AppKit
import SwiftUI
import XCTest
import TaskSquadCore
import TaskSquadPortal
@testable import TaskSquad

private actor SandboxFixture {
    var commands = [ProcessSpecification]()
    var installed = false
    var fail = false
    func breakInstall() { fail = true }

    func run(_ command: ProcessSpecification) -> (Int32, String) {
        commands.append(command)
        let last = command.arguments.last ?? ""
        if last == "brew install lima" { installed = !fail; return (0, "") }
        if last.hasPrefix("limactl --version") || last == "command -v limactl" {
            return (installed ? 0 : 1, "")
        }
        if command.arguments.contains("list") { return (0, "") }
        return (0, "")
    }
}

@MainActor final class SandboxTests: XCTestCase {
    private func fixture(_ process: SandboxFixture) -> (SandboxManager, SandboxMachine) {
        let api = CustomerAPI(baseURL: URL(string: "https://fixture.invalid")!) { _ in "fixture" }
        let manager = SandboxManager(client: api, team: "team", defaults: UserDefaults(suiteName: UUID().uuidString)!,
                                     runner: SandboxRunner { await process.run($0) })
        let box = SandboxMachine(id: "agent", team: "team", server: api.baseURL.absoluteString, name: "Worker",
                                 provider: "codex", folder: "worker", port: 16100, device: UUID())
        return (manager, box)
    }

    func testChecksNeverInstallAndFailedVerificationCanRetry() async throws {
        let process = SandboxFixture()
        let (manager, box) = fixture(process)
        try await manager.scan(box, guest: false)
        XCTAssertEqual(manager.pending.map(\.id), ["Lima 2.2+"])
        let checks = await process.commands
        XCTAssertFalse(checks.contains { $0.arguments.contains("brew install lima") })
        await process.breakInstall()
        do { try await manager.approve(box); XCTFail("unverified install") } catch {}
        XCTAssertEqual(manager.checks.last?.state, .failed)
        XCTAssertFalse(manager.canContinue)
        try await manager.scan(box, guest: false)
        XCTAssertTrue(manager.canContinue)
        let commands = await process.commands
        XCTAssertEqual(commands.filter { $0.arguments.contains("brew install lima") }.count, 1)
        XCTAssertFalse(commands.contains { $0.arguments.contains("create") })
    }

    func testGuestChecklistAndCredentialTransport() async throws {
        let process = SandboxFixture()
        let (manager, box) = fixture(process)
        try await manager.scan(box, guest: true)
        XCTAssertGreaterThan(manager.checks.count, 45)
        XCTAssertEqual(Set(manager.checks.map(\.id)).count, manager.checks.count)
        XCTAssertTrue(manager.checks.allSatisfy { $0.state == .verified })
        let commands = await process.commands
        XCTAssertEqual(commands.count, manager.checks.count)
        XCTAssertTrue(commands.allSatisfy { $0.arguments.contains(box.vm) })
        let config = try box.configure(token: "tsq_box_secret")
        _ = try await manager.runner.shell(box, config)
        let command = await process.commands.last
        XCTAssertFalse(command!.arguments.joined().contains("tsq_box_secret"))
        XCTAssertTrue(String(decoding: command!.input!, as: UTF8.self).contains("tsq_box_secret"))
        XCTAssertThrowsError(try box.configure(token: "tsq_box_foo'\nexit"))
    }

    func testIsolationAndShellSyntax() async throws {
        let (_, box) = fixture(SandboxFixture())
        XCTAssertEqual(SandboxMachine.slug("../../Bad '$name/Agent"), "bad-name-agent")
        XCTAssertEqual(SandboxMachine.slug(".."), "agent")
        let yaml = try box.yaml()
        XCTAssertEqual(yaml.components(separatedBy: "mountPoint:").count, 2)
        XCTAssertTrue(yaml.contains("mountPoint: /root/workspace"))
        XCTAssertTrue(yaml.contains("forwardAgent: false"))
        XCTAssertTrue(yaml.contains("ignore: true"))
        XCTAssertFalse(yaml.contains("~"))
        let commands = (SandboxDependency.guest + SandboxDependency.runtime).flatMap { [$0.check, $0.install].compactMap { $0 } }
        var shared = box
        shared.mount = "/Volumes/Work/app"
        for script in commands + [box.setup, shared.setup, try box.configure(token: "tsq_box_test")] {
            let result = try await SandboxRunner().execute(.init(executable: "/bin/bash", arguments: ["-n"], input: Data(script.utf8)))
            XCTAssertEqual(result.0, 0, script)
        }
    }
}

extension SandboxTests {
    /// Keeps the app's guest setup in step with the pinned tsq-sandbox-setup commit.
    func testGuestFollowsSetupRepository() {
        let ids = Set(SandboxDependency.guest.map(\.id))
        for id in ["GitButler CLI", "GitButler skill", "rtk", "rtk hooks", "sandbox-browser", "tsq.service"] {
            XCTAssertTrue(ids.contains(id), id)
        }
        let (_, box) = fixture(SandboxFixture())
        XCTAssertTrue(box.setup.contains("loginctl enable-linger root"))
        // Both agent CLIs must open straight to their prompt: no folder trust, first-run or bypass question.
        let start = SandboxDependency.guest.first { $0.id == "Agent starts without a prompt" }
        XCTAssertFalse(start?.optional ?? true, "checked by the health loop and fixed by Repair")
        for part in [#"trust_level = "trusted""#, "skipDangerousModePermissionPrompt == true",
                     "hasCompletedOnboarding == true", #".projects["/root/workspace"].hasTrustDialogAccepted == true"#] {
            XCTAssertTrue(start?.check.contains(part) ?? false, part)
        }
        // rtk writes hooks into settings.json first, so the flag must be merged, not skipped.
        XCTAssertTrue(start?.install?.contains("jq '.skipDangerousModePermissionPrompt = true'") ?? false)
        XCTAssertTrue(start?.install?.contains(#"jq '.hasCompletedOnboarding = true | .projects["/root/workspace"].hasTrustDialogAccepted = true'"#) ?? false)
        XCTAssertFalse(box.setup.contains("skipDangerousModePermissionPrompt"), "one place applies it")
        // A Codex hook waits for a person to trust it, so unattended Codex tasks must not get one.
        let hooks = SandboxDependency.guest.first { $0.id == "rtk hooks" }
        XCTAssertFalse(hooks?.install?.contains("--codex") ?? true)
        XCTAssertFalse(hooks?.check.contains(".codex") ?? true)
        let codex = SandboxDependency.guest.first { $0.id == "No Codex hook to trust" }
        XCTAssertEqual(codex?.install, "rtk init -g --codex --uninstall")
        // The runner's own shell has /root/.local/bin on PATH, so this check must not rely on it.
        let path = SandboxDependency.guest.first { $0.id == "Tools on PATH" }
        XCTAssertTrue(path?.check.hasPrefix("env -i PATH=/usr/local/bin:/usr/bin:/bin") ?? false)
        XCTAssertTrue(path?.install?.contains("ln -sf \"/root/.local/bin/$tool\" \"/usr/local/bin/$tool\"") ?? false)
        XCTAssertTrue(box.setup.contains("the repository the task names"))
        // Guides from earlier versions lose only their stale sentences.
        XCTAssertTrue(box.setup.contains("sed -i -e 's|`/root/workspace/project` (clone of github.com/your-account/project)|"))
        XCTAssertTrue(box.setup.contains("in Codex there is no hook"))
        XCTAssertTrue(SandboxDependency.source.hasSuffix("/4d54acd95b7ccd07332906af27775a2d25bd62ba"))
    }
}

extension SandboxTests {
    /// A running sandbox reports what it fails, so the user knows to repair it before a task stalls.
    func testHealthCheckNamesWhatIsBroken() async throws {
        let api = CustomerAPI(baseURL: URL(string: "https://fixture.invalid")!) { _ in "fixture" }
        let scripts = SandboxScripts()
        let manager = SandboxManager(client: api, team: "team", defaults: UserDefaults(suiteName: UUID().uuidString)!,
                                     runner: SandboxRunner { await scripts.run($0) })
        var box = SandboxMachine(id: "agent", team: "team", server: api.baseURL.absoluteString, name: "Worker",
                                 provider: "codex", folder: "worker", port: 16100, device: UUID())
        await manager.checkHealth(box)
        XCTAssertNil(manager.problems[box.id], "an unfinished sandbox isn't checked")
        box.configured = true
        manager.states[box.id] = "Running"
        await manager.checkHealth(box)
        XCTAssertEqual(manager.problems[box.id], ["No Codex hook to trust", "Agent guide"])
        let script = await scripts.last
        XCTAssertTrue(script.contains("echo 'failed Agent starts without a prompt'; fi"))
        XCTAssertTrue(script.contains("then codex login status; else claude auth status; fi"), "a signed-out provider stalls every task")
        XCTAssertTrue(script.contains("(\nsystemctl is-active -q tsq\n) </dev/null >/dev/null 2>&1; then echo 'ok TaskSquad daemon running'"))
        XCTAssertFalse(script.contains("TaskSquad connection"), "the background loop doesn't call the server")
        XCTAssertEqual(manager.status(box).title, "Needs repair")
        let calls = await scripts.count
        XCTAssertEqual(calls, 1, "one pass, not one VM call per check")
        XCTAssertTrue(script.contains("then echo 'ok Tools on PATH'"))
        XCTAssertFalse(script.contains("echo 'GitHub SSH key'"), "an extra the user didn't choose is not a problem")
        await scripts.heal()
        await manager.checkHealth(box)
        XCTAssertEqual(manager.problems[box.id], [])
        XCTAssertNotEqual(manager.status(box).title, "Needs repair")
    }

    func testVerifyReportsEveryCheckAndRepairClearsIt() async throws {
        let api = CustomerAPI(baseURL: URL(string: "https://fixture.invalid")!) { _ in "fixture" }
        let scripts = SandboxScripts()
        let manager = SandboxManager(client: api, team: "team", defaults: UserDefaults(suiteName: UUID().uuidString)!,
                                     runner: SandboxRunner { await scripts.run($0) })
        var box = fixture(SandboxFixture()).1
        box.configured = true
        box.extras = ["GitHub SSH key"]
        manager.states[box.id] = "Running"
        await scripts.fail(["Agent guide", "TaskSquad connection", "GitHub SSH key", "OMLX on this Mac"])
        try await manager.verify(box)
        let report = try XCTUnwrap(manager.reports[box.id])
        XCTAssertEqual(report.checks.count, SandboxDependency.guest.count + SandboxDependency.runtime.count)
        XCTAssertEqual(report.names(.failed), ["GitHub SSH key", "Agent guide", "TaskSquad connection"])
        XCTAssertEqual(report.names(.skipped), ["OMLX on this Mac"])
        XCTAssertEqual(manager.problems[box.id], ["GitHub SSH key", "Agent guide"], "the same list the background check keeps")
        // A run that stops early is an error, never a healthy sandbox.
        await scripts.stop()
        do { try await manager.verify(box); XCTFail("accepted a cut-off run") } catch {}
        XCTAssertNil(manager.reports[box.id])
        manager.reports[box.id] = report
        do { try await manager.setUp(box) } catch {}
        XCTAssertNil(manager.reports[box.id], "Repair makes the last result stale")
    }
}

private actor SandboxScripts {
    var broken: Set = ["No Codex hook to trust", "Agent guide"]
    var stopped = false
    var count = 0
    var last = ""
    func heal() { broken = [] }
    func fail(_ names: Set<String>) { broken = names }
    func stop() { stopped = true }
    func run(_ spec: ProcessSpecification) -> (Int32, String) {
        count += 1
        last = spec.input.map { String(decoding: $0, as: UTF8.self) } ?? ""
        let names = last.split(separator: "\n").compactMap { $0.split(separator: "echo 'ok ").last?.split(separator: "'").first }
            .map(String.init)
        return (0, names.prefix(stopped ? 3 : .max).map { (broken.contains($0) ? "failed " : "ok ") + $0 }.joined(separator: "\n"))
    }
}

/// Answers every command from a list of scripts that fail, and records what ran.
private actor SandboxScript {
    var failing: Set<String>
    var ran = [String]()
    init(failing: Set<String> = []) { self.failing = failing }
    func pass(_ command: String) { failing.remove(command) }
    func run(_ spec: ProcessSpecification) -> (Int32, String) {
        let text = spec.input.map { String(decoding: $0, as: UTF8.self) } ?? spec.arguments.joined(separator: " ")
        ran.append(text)
        return (failing.contains { text.contains($0) } ? 1 : 0, "")
    }
}

private actor SandboxTransport: HTTPTransport {
    var claims = 0
    var device: String?
    func send(_ request: URLRequest) async throws -> HTTPResult {
        let response: String
        switch request.httpMethod {
        case "PUT":
            claims += 1
            let body = try JSONDecoder().decode(JSONValue.self, from: request.httpBody!)
            device = body["device"]?.string
            response = #"{"token":"tsq_box_fixture"}"#
        default:
            response = """
            {"agents":[{"id":"agent","name":"Worker","sandbox_id":"\(device ?? "")","sandbox_seen":1234}]}
            """
        }
        return .init(data: Data(response.utf8), status: 200)
    }
}

extension SandboxTests {
    func testGuestApprovalLoginHeartbeatAndPersistence() async throws {
        let transport = SandboxTransport()
        let api = CustomerAPI(baseURL: URL(string: "https://fixture.invalid")!, transport: transport) { _ in "fixture" }
        let process = SandboxFixture()
        let (_, box) = fixture(process)
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let manager = SandboxManager(client: api, team: "team", defaults: defaults,
                                     runner: SandboxRunner { await process.run($0) })
        manager.boxes = [box]
        try await manager.scan(box, guest: true)
        try await manager.approve(box)
        XCTAssertEqual(manager.step, .login)
        let count = await transport.claims
        XCTAssertEqual(count, 0)
        try await manager.connect(box)
        XCTAssertEqual(manager.step, .connected)
        let commands = await process.commands
        XCTAssertTrue(commands.contains { $0.arguments.contains("autostart") })
        let restored = SandboxManager(client: api, team: "team", defaults: defaults)
        XCTAssertTrue(restored.local.first?.configured == true)
        XCTAssertFalse(String(decoding: defaults.data(forKey: "sandbox.machines.v1")!, as: UTF8.self).contains("tsq_box_"))
    }

    private func folder(_ path: String, in home: URL) throws -> URL {
        let url = home.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func testOnlyProjectFoldersCanBeShared() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let project = try folder("Code/My \"App\"", in: home)
        let path = try SandboxMachine.shareable(project, home: home)
        XCTAssertTrue(path.hasSuffix("/Code/My \"App\""))
        XCTAssertNoThrow(try SandboxMachine.shareable(try folder(".tsq/sandbox/worker", in: home), home: home))
        // A link resolves to its target, so it can't be used to share a refused folder.
        let link = home.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: try folder(".ssh", in: home))
        let file = home.appendingPathComponent("Code/file")
        try Data().write(to: file)
        for refused in [home, home.deletingLastPathComponent(), link, file, home.appendingPathComponent("missing"),
                        try folder(".tsq/sandbox", in: home), try folder("Library/Keychains", in: home),
                        try folder("Code/{{.Dir}}", in: home), URL(fileURLWithPath: "/"), URL(fileURLWithPath: "/Users")] {
            XCTAssertThrowsError(try SandboxMachine.shareable(refused, home: home), refused.path)
        }
        XCTAssertTrue(SandboxMachine.overlaps("/a/b", "/a"))
        XCTAssertFalse(SandboxMachine.overlaps("/a/bc", "/a/b"))
    }

    func testSharedFolderIsMountedAndNeverModifiedOrDeleted() async throws {
        let project = try folder("tsq-sandbox-test-" + UUID().uuidString, in: FileManager.default.homeDirectoryForCurrentUser)
        defer { try? FileManager.default.removeItem(at: project) }
        let process = SandboxFixture()
        let (_, managed) = fixture(process)
        let api = CustomerAPI(baseURL: URL(string: "https://fixture.invalid")!, transport: SandboxTransport()) { _ in "fixture" }
        let manager = SandboxManager(client: api, team: "team", defaults: UserDefaults(suiteName: UUID().uuidString)!,
                                     runner: SandboxRunner { await process.run($0) })
        manager.choose(project)
        XCTAssertNil(manager.error)
        let box = try manager.prepare(.init(id: "agent", name: "Worker", lastSeen: nil, device: nil, heartbeat: nil))
        XCTAssertEqual(box.workspace.path, project.path)
        XCTAssertTrue(try box.yaml().contains("- location: \"\(project.path)\""))
        XCTAssertNoThrow(try box.prepareWorkspace())
        XCTAssertTrue(managed.setup.contains("> AGENTS.md"))
        XCTAssertFalse(box.setup.contains("cd /root/workspace"))
        XCTAssertFalse(box.setup.contains("SANDBOX.md"))

        manager.boxes = [box]
        manager.choose(nil)
        manager.choose(try folder("nested", in: project))
        XCTAssertNotNil(manager.error)
        XCTAssertNil(manager.mount)
        let before = await process.commands.count
        do { try await manager.remove(box, trash: true); XCTFail("trashed a chosen folder") } catch {}
        let after = await process.commands.count
        XCTAssertEqual(before, after)
        try await manager.remove(box, trash: false)
        XCTAssertTrue(FileManager.default.fileExists(atPath: project.path))
        try FileManager.default.removeItem(at: project)
        XCTAssertThrowsError(try box.prepareWorkspace())
        XCTAssertFalse(FileManager.default.fileExists(atPath: project.path))
    }

    func testSSHAgentIsSharedOnlyWhileEnabled() async throws {
        let links = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: links) }
        let socket = links.appendingPathComponent("agent")
        try FileManager.default.createDirectory(at: links, withIntermediateDirectories: true)
        try Data().write(to: socket)
        let config = { (path: String) in
            SandboxRunner(execute: { $0.arguments.contains("-G") ? (0, "user me\nidentityagent \(path)\n") : (0, "") }, links: links)
        }
        let (_, original) = fixture(SandboxFixture())
        let api = CustomerAPI(baseURL: URL(string: "https://fixture.invalid")!) { _ in "fixture" }
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let manager = SandboxManager(client: api, team: "team", defaults: defaults, runner: config(socket.path))
        manager.boxes = [original]
        let link = links.appendingPathComponent(original.vm + ".sock").path
        let target = { try? FileManager.default.destinationOfSymbolicLink(atPath: link) }

        try await manager.runner.linkAgent(original)
        XCTAssertNil(target())
        try await manager.shareKeys(original, true)
        XCTAssertEqual(target(), socket.path)
        XCTAssertEqual(manager.boxes.first?.sshKeys, true)

        // A new login moves the socket, and the saved sandbox follows it.
        let moved = links.appendingPathComponent("moved")
        try Data().write(to: moved)
        await SandboxManager.relinkAgents(defaults: defaults, runner: config(moved.path))
        XCTAssertEqual(target(), moved.path)

        // With no agent the stale link goes away instead of pointing elsewhere.
        do { try await config("none").linkAgent(manager.boxes[0]); XCTFail("linked without an agent") } catch {}
        XCTAssertNil(target())
        try await manager.shareKeys(original, true)
        try await manager.shareKeys(original, false)
        XCTAssertNil(target())
        XCTAssertTrue(FileManager.default.fileExists(atPath: socket.path))

        let yaml = try original.yaml()
        XCTAssertTrue(yaml.contains("hostSocket: \"\(SandboxRunner.agentLinks.path)/\(original.vm).sock\"\n    reverse: true"))
        XCTAssertTrue(original.setup.contains("IdentityAgent \(SandboxMachine.guestAgent)"))
    }

    func testSandboxSavedBeforeFolderChoiceStillLoads() throws {
        let (_, box) = fixture(SandboxFixture())
        let data = try JSONEncoder().encode(box)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("mount"))
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("sshKeys"))
        XCTAssertEqual(try JSONDecoder().decode(SandboxMachine.self, from: data).workspace, box.workspace)
    }

    private func configurator(_ script: SandboxScript) -> (SandboxManager, SandboxManager.Agent) {
        let api = CustomerAPI(baseURL: URL(string: "https://fixture.invalid")!, transport: SandboxTransport()) { _ in "fixture" }
        let links = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let manager = SandboxManager(client: api, team: "team", defaults: UserDefaults(suiteName: UUID().uuidString)!,
                                     runner: SandboxRunner(execute: { await script.run($0) }, links: links))
        return (manager, .init(id: "agent", name: "Worker", lastSeen: nil, device: nil, heartbeat: nil))
    }

    func testCreateRunsFromFormToOnlineAgentAndWaitsForLogin() async throws {
        let project = try folder("tsq-sandbox-test-" + UUID().uuidString, in: FileManager.default.homeDirectoryForCurrentUser)
        defer { try? FileManager.default.removeItem(at: project) }
        let script = SandboxScript(failing: ["claude auth status"])
        let (manager, agent) = configurator(script)
        manager.choose(project)
        manager.cpus = 2; manager.memory = 4; manager.disk = 100
        manager.perform { try await manager.create(agent) }
        for _ in 0..<200 where !manager.awaitingLogin { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(manager.awaitingLogin, manager.error ?? "")
        XCTAssertEqual(manager.step, .login)
        XCTAssertEqual(manager.local.first?.configured, false)
        await script.pass("claude auth status")
        await manager.work?.value
        XCTAssertNil(manager.error)
        XCTAssertFalse(manager.awaitingLogin)
        let box = try XCTUnwrap(manager.local.first)
        XCTAssertTrue(box.configured)
        XCTAssertEqual(manager.page, .box(box.device))
        let yaml = await script.ran.first { $0.contains("vmType: vz") }
        for line in ["cpus: 2", "memory: 4GiB", "disk: 100GiB", project.path] { XCTAssertTrue(yaml?.contains(line) == true, line) }
    }

    func testFailedSetupStaysListedAndCanBeRetriedOrRemoved() async throws {
        let script = SandboxScript(failing: ["limactl", "brew"])
        let (manager, agent) = configurator(script)
        manager.perform { try await manager.create(agent) }
        await manager.work?.value
        XCTAssertTrue(manager.error?.contains("Lima 2.2") == true, manager.error ?? "no error")
        XCTAssertEqual(manager.lima, .manual(outdated: false))
        let box = try XCTUnwrap(manager.local.first)
        XCTAssertEqual(manager.page, .box(box.device))
        let ran = await script.ran
        XCTAssertFalse(ran.contains { $0.contains("vmType") })
        manager.perform { try await manager.remove(box, trash: false) }
        await manager.work?.value
        XCTAssertNil(manager.error)
        XCTAssertTrue(manager.local.isEmpty)
        XCTAssertEqual(manager.page, .new)
    }

    func testLimaIsInstalledOnlyWhenTheUserAgrees() async throws {
        let script = SandboxScript(failing: ["limactl"])
        let (manager, agent) = configurator(script)
        try await manager.refresh()
        XCTAssertEqual(manager.lima, .homebrew(command: "brew install lima", outdated: false))
        manager.perform { try await manager.create(agent) }
        await manager.work?.value
        XCTAssertNotNil(manager.error)
        var ran = await script.ran
        XCTAssertFalse(ran.contains { $0.contains("brew install") })
        // Homebrew reports success but Lima still doesn't run.
        do { try await manager.installLima(); XCTFail("accepted a broken install") } catch {}
        await script.pass("limactl")
        try await manager.checkLima()
        XCTAssertEqual(manager.lima, .ready)
        ran = await script.ran
        XCTAssertEqual(ran.filter { $0.contains("brew install lima") }.count, 1)

        // An old Lima is updated by Homebrew only if Homebrew installed it.
        let old = SandboxScript(failing: ["limactl --version"])
        let (outdated, _) = configurator(old)
        try await outdated.checkLima()
        XCTAssertEqual(outdated.lima, .homebrew(command: "brew upgrade lima", outdated: true))
        let (foreign, _) = configurator(SandboxScript(failing: ["limactl --version", "brew list"]))
        try await foreign.checkLima()
        XCTAssertEqual(foreign.lima, .manual(outdated: true))
    }

    func testOptionalToolFailureDoesNotStopSetup() async throws {
        let project = try folder("tsq-sandbox-test-" + UUID().uuidString, in: FileManager.default.homeDirectoryForCurrentUser)
        defer { try? FileManager.default.removeItem(at: project) }
        let (manager, agent) = configurator(SandboxScript(failing: ["OMLX_URL"]))
        manager.choose(project)
        manager.extras = ["OMLX on this Mac"]
        manager.perform { try await manager.create(agent) }
        await manager.work?.value
        XCTAssertEqual(manager.local.first?.configured, true)
        XCTAssertTrue(manager.error?.contains("OMLX on this Mac") == true, manager.error ?? "no error")
    }

    /// `make test-ui` saves these renders to .build/ui-artifacts.
    func testConfiguratorRenders() async throws {
        _ = NSApplication.shared
        let (manager, _) = configurator(SandboxScript())
        manager.agents = [.init(id: "a", name: "Researcher", lastSeen: nil, device: nil, heartbeat: nil)]
        manager.selection = "a"
        manager.mount = "/Volumes/Work/website"
        manager.sshKeys = true
        manager.lima = .homebrew(command: "brew install lima", outdated: false)
        try render(manager, "sandbox-lima-homebrew")
        manager.lima = .manual(outdated: false)
        try render(manager, "sandbox-lima-manual")
        manager.lima = .ready
        try render(manager, "sandbox-form")
        var box = fixture(SandboxFixture()).1
        box.mount = "/Volumes/Work/app"
        manager.boxes = [box]
        manager.page = .box(box.device)
        manager.current = box
        manager.step = .ubuntu
        manager.checks = SandboxDependency.guest
        for i in manager.checks.indices { manager.checks[i].state = i < 20 ? .verified : i == 20 ? .installing : .missing }
        manager.message = "Installing xdotool…"
        manager.work = Task {}
        try render(manager, "sandbox-progress")
        manager.step = .login
        manager.awaitingLogin = true
        try render(manager, "sandbox-login")
        manager.work = nil; manager.awaitingLogin = false; manager.current = nil; manager.step = .agents
        manager.boxes[0].configured = true
        manager.states[box.id] = "Running"
        manager.agents = [.init(id: box.id, name: box.name, lastSeen: Date(), device: box.device.uuidString, heartbeat: Date())]
        try render(manager, "sandbox-running")
        let checks = SandboxDependency.guest + SandboxDependency.runtime
        let results = { (failed: Set<String>) in
            SandboxReport(checks: checks.map { .init(id: $0.id, status: $0.optional ? .skipped : failed.contains($0.id) ? .failed : .ok) })
        }
        manager.reports[box.id] = results([])
        try render(manager, "sandbox-verified")
        manager.reports[box.id] = results(["rtk", "TaskSquad connection"])
        manager.problems[box.id] = ["rtk"]
        try render(manager, "sandbox-verify-failed")
    }

    private func render(_ manager: SandboxManager, _ name: String) throws {
        let size = NSSize(width: 880, height: 900)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        let view = NSHostingView(rootView: SandboxWorkspace(manager: manager, live: false))
        window.contentView = view; defer { window.contentView = nil }
        window.setContentSize(size)
        view.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        XCTAssertGreaterThan(png.count, 5000)
        if let directory = ProcessInfo.processInfo.environment["TSQ_UI_ARTIFACTS"] {
            try png.write(to: URL(fileURLWithPath: directory).appendingPathComponent(name + ".png"))
        }
    }

    func testRealHostChecksAreReadOnly() async throws {
        let (_, box) = fixture(SandboxFixture())
        let api = CustomerAPI(baseURL: URL(string: "https://fixture.invalid")!) { _ in "fixture" }
        let manager = SandboxManager(client: api, team: "team")
        try await manager.scan(box, guest: false)
        XCTAssertEqual(manager.step, .mac)
        XCTAssertEqual(manager.checks.count, 4)
        XCTAssertTrue(manager.checks.allSatisfy { $0.needsInstall || $0.state == .verified })
    }
}
