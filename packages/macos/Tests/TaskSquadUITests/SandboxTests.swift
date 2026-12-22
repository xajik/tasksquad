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
        if let input = command.input, String(decoding: input, as: UTF8.self).contains("bin=/usr/local/bin/tsq\n") {
            return fail ? (1, "restart") : (0, "restart\ntsq 0.3.46")
        }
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

    func testForceUpdateOnlyRestartsTheSelectedRunningGuest() async throws {
        let process = SandboxFixture()
        let api = CustomerAPI(baseURL: URL(string: "https://fixture.invalid")!, transport: SandboxTransport()) { _ in "fixture" }
        let manager = SandboxManager(client: api, team: "team", defaults: UserDefaults(suiteName: UUID().uuidString)!,
                                     runner: SandboxRunner { await process.run($0) })
        var box = fixture(process).1
        box.configured = true
        do { try await manager.forceUpdate(box); XCTFail("Stopped guest was updated") } catch {}
        let initial = await process.commands
        XCTAssertTrue(initial.isEmpty)

        manager.states[box.vm] = "Running"
        try await manager.forceUpdate(box)
        XCTAssertEqual(manager.updatedVersions[box.vm], "tsq 0.3.46")
        XCTAssertNil(manager.updatingVM)
        let commands = await process.commands
        XCTAssertTrue(commands.allSatisfy { $0.arguments.contains(box.vm) && $0.arguments.contains("shell") })
        let input = try XCTUnwrap(commands.first?.input)
        let script = String(decoding: input, as: UTF8.self)
        XCTAssertTrue(script.contains("\"$bin\" update"))
        XCTAssertTrue(script.contains("sha256sum -c -"))
        XCTAssertTrue(script.contains("systemctl restart tsq"))
        XCTAssertFalse(script.contains("config.toml"))
        XCTAssertFalse(script.contains("sandbox-token"))

        await process.breakInstall()
        do { try await manager.forceUpdate(box); XCTFail("Failed restart was reported as successful") }
        catch { XCTAssertTrue(error.localizedDescription.contains("Logs")) }
        XCTAssertNil(manager.updatedVersions[box.vm])
        XCTAssertNil(manager.updatingVM)
    }

    func testUpdateScriptRestartsOnlyAfterSuccessfulDownload() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let script = try SandboxMachine.forceUpdateScript()
            .replacingOccurrences(of: "/usr/local/bin/tsq", with: "./tsq")
            .replacingOccurrences(of: "/sys/fs/cgroup", with: "./cgroup")
            .replacingOccurrences(of: "/proc/", with: "./proc/")
        let fixture = """
        cat > tsq <<'SH'
        #!/bin/bash
        case "$1" in
          --sandbox-support) echo self-update-v1; echo agent-token-v1 ;;
          update) test -e download-ready ;;
          --version) echo 'tsq 1.2.3' ;;
        esac
        SH
        chmod +x tsq
        sleep() { :; }
        curl() { exit 1; }
        systemctl() {
          case "$1" in
            restart) touch restarted ;;
            show) echo /service ;;
            is-active) test -e restarted ;;
          esac
        }
        mkdir -p cgroup/service proc/42
        printf '41\\n42\\n' > cgroup/service/cgroup.procs
        ln -sf ../../tsq proc/42/exe
        """
        for ready in [false, true] {
            let setup = fixture + (ready ? "\ntouch download-ready\n" : "\n")
            let result = try await SandboxRunner().execute(.init(executable: "/bin/bash", arguments: ["-se", "-o", "pipefail"],
                                                                 directory: dir.path, input: Data((setup + script + "\n").utf8)))
            XCTAssertEqual(result.0 == 0, ready, result.1)
            XCTAssertEqual(FileManager.default.fileExists(atPath: dir.appendingPathComponent("restarted").path), ready)
            if ready { XCTAssertTrue(result.1.hasSuffix("tsq 1.2.3")) }
        }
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
        var crowded = box
        for provider in SandboxProvider.allCases {
            crowded.members.append(.init(id: provider.rawValue, name: "Worker", provider: provider.rawValue, configName: crowded.configName(for: "Worker")))
        }
        XCTAssertEqual(crowded.members.map(\.configName), ["worker", "worker-2", "worker-3", "worker-4", "worker-5"])
        for script in commands + [try SandboxMachine.forceUpdateScript(), box.setup, shared.setup, try box.configure(token: "tsq_box_test"), try crowded.configure(token: nil)] {
            let result = try await SandboxRunner().execute(.init(executable: "/bin/bash", arguments: ["-n"], input: Data(script.utf8)))
            XCTAssertEqual(result.0, 0, script)
        }
    }
}

extension SandboxTests {
    /// Keeps the app's guest setup in step with the pinned tsq-sandbox-setup commit.
    func testGuestFollowsSetupRepository() {
        let ids = Set(SandboxDependency.guest.map(\.id))
        for id in ["GitButler CLI", "GitButler skill", "Access skills", "rtk", "rtk hooks", "sandbox-browser", "tsq.service"] {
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
        XCTAssertTrue(SandboxDependency.source.hasSuffix("/77e852ebc696f7ad6e575ec5b542fab3366a00c6"))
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
        XCTAssertNil(manager.problems[box.vm], "an unfinished sandbox isn't checked")
        box.configured = true
        manager.states[box.vm] = "Running"
        await manager.checkHealth(box)
        XCTAssertEqual(manager.problems[box.vm], ["No Codex hook to trust", "Agent guide"])
        let script = await scripts.last
        XCTAssertTrue(script.contains("echo 'failed Agent starts without a prompt'; fi"))
        XCTAssertTrue(script.contains("codex) codex login status ;;") && script.contains("claude) claude auth status ;;"), "a signed-out provider stalls every task")
        XCTAssertTrue(script.contains("(\nsystemctl is-active -q tsq\n) </dev/null >/dev/null 2>&1; then echo 'ok TaskSquad daemon running'"))
        XCTAssertFalse(script.contains("TaskSquad connection"), "the background loop doesn't call the server")
        XCTAssertEqual(manager.status(box).title, "Needs repair")
        let calls = await scripts.count
        XCTAssertEqual(calls, 1, "one pass, not one VM call per check")
        XCTAssertTrue(script.contains("then echo 'ok Tools on PATH'"))
        XCTAssertFalse(script.contains("echo 'GitHub SSH key'"), "an extra the user didn't choose is not a problem")
        await scripts.heal()
        await manager.checkHealth(box)
        XCTAssertEqual(manager.problems[box.vm], [])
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
        manager.states[box.vm] = "Running"
        await scripts.fail(["Agent guide", "TaskSquad connection", "GitHub SSH key", "OMLX on this Mac"])
        try await manager.verify(box)
        let report = try XCTUnwrap(manager.reports[box.vm])
        XCTAssertEqual(report.checks.count, SandboxDependency.guest.count + SandboxDependency.runtime.count)
        XCTAssertEqual(report.names(.failed), ["GitHub SSH key", "Agent guide", "TaskSquad connection"])
        XCTAssertEqual(report.names(.skipped), ["OMLX on this Mac"])
        XCTAssertEqual(manager.problems[box.vm], ["GitHub SSH key", "Agent guide"], "the same list the background check keeps")
        // A run that stops early is an error, never a healthy sandbox.
        await scripts.stop()
        do { try await manager.verify(box); XCTFail("accepted a cut-off run") } catch {}
        XCTAssertNil(manager.reports[box.vm])
        manager.reports[box.vm] = report
        do { try await manager.setUp(box) } catch {}
        XCTAssertNil(manager.reports[box.vm], "Repair makes the last result stale")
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
        manager.secrets = [.init(key: "MAIL_ADDRESS", value: "ops@example.invalid"), .init()]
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
        XCTAssertEqual(try SandboxSecrets.load(from: project).map(\.key), ["MAIL_ADDRESS"])
        XCTAssertEqual(try String(contentsOf: project.appendingPathComponent(".gitignore"), encoding: .utf8), "# TaskSquad sandbox secrets\n/secrets.env\n")
        XCTAssertEqual(manager.secrets.count, 1)
        XCTAssertTrue(manager.secrets[0].key.isEmpty)
    }

    func testSecretsAreSavedPrivateAndGitIgnored() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let env = folder.appendingPathComponent("secrets.env"), ignore = folder.appendingPathComponent(".gitignore")
        try Data("node_modules".utf8).write(to: ignore)

        let tricky = "p@ss word #1 $HOME it's"
        try SandboxSecrets.save(try SandboxSecrets.validated([.init(key: "MAIL_ADDRESS", value: "ops@example.invalid"),
                                                              .init(key: "MAIL_PASSWORD", value: tricky), .init()]), in: folder)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: env.path)[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(try String(contentsOf: ignore, encoding: .utf8), "node_modules\n# TaskSquad sandbox secrets\n/secrets.env\n")
        XCTAssertEqual(try SandboxSecrets.load(from: folder).map(\.value), ["ops@example.invalid", tricky])

        // A shell reads back exactly what was typed.
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/bash")
        shell.arguments = ["-c", "set -a; . \"$1\"; printf %s \"$MAIL_PASSWORD\"", "bash", env.path]
        let pipe = Pipe()
        shell.standardOutput = pipe
        try shell.run(); shell.waitUntilExit()
        XCTAssertEqual(String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self), tricky)

        // Adding keeps the others; replacing removes what is gone. Comments stay, and git ignores the file once.
        try SandboxSecrets.save([("GITHUB_USERNAME", "ops")], in: folder)
        XCTAssertEqual(try SandboxSecrets.load(from: folder).map(\.key), ["MAIL_ADDRESS", "MAIL_PASSWORD", "GITHUB_USERNAME"])
        try SandboxSecrets.save([("MAIL_PASSWORD", "new")], in: folder, replacing: true)
        XCTAssertEqual(try SandboxSecrets.load(from: folder).map(\.key), ["MAIL_PASSWORD"])
        XCTAssertTrue(try String(contentsOf: env, encoding: .utf8).hasPrefix(SandboxSecrets.header[0]))
        XCTAssertEqual(try String(contentsOf: ignore, encoding: .utf8).components(separatedBy: "/secrets.env").count, 2)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(), [".gitignore", "secrets.env"])

        for bad: [SandboxSecrets.Entry] in [[.init(key: "1PASS", value: "x")], [.init(key: "MAIL-PASSWORD", value: "x")],
                                            [.init(key: "", value: "x")], [.init(key: "A", value: "one\ntwo")],
                                            [.init(key: "A", value: "1"), .init(key: "A", value: "2")]] {
            XCTAssertThrowsError(try SandboxSecrets.validated(bad))
        }

        try FileManager.default.removeItem(at: env)
        try FileManager.default.createSymbolicLink(at: env, withDestinationURL: ignore)
        XCTAssertThrowsError(try SandboxSecrets.save([("A", "1")], in: folder))
        XCTAssertThrowsError(try SandboxSecrets.load(from: folder))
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
        manager.secrets = [.init(key: "MAIL_ADDRESS", value: "ops@example.invalid"), .init(key: "MAIL_PASSWORD", value: "secret")]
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
        manager.states[box.vm] = "Running"
        manager.agents = [.init(id: box.id, name: box.name, lastSeen: Date(), device: box.device.uuidString, heartbeat: Date())]
        try render(manager, "sandbox-running")
        manager.boxes[0].members += [
            .init(id: "pi", name: "Researcher", provider: "pi", configName: "researcher", connected: true),
            .init(id: "oc", name: "Reviewer", provider: "opencode", configName: "reviewer")
        ]
        manager.agents.append(.init(id: "pi", name: "Researcher", lastSeen: Date(), device: box.device.uuidString, heartbeat: Date()))
        try render(manager, "sandbox-agents")
        manager.agents.append(.init(id: "new", name: "Writer", lastSeen: nil, device: nil, heartbeat: nil))
        manager.selection = "new"
        manager.provider = "opencode"
        try render(SandboxAddView(manager: manager, box: manager.boxes[0]), "sandbox-add", size: NSSize(width: 480, height: 440))
        manager.current = manager.boxes[0]
        manager.adding = manager.boxes[0].members[2]
        manager.step = .waiting
        manager.waitingOn = ["Worker", "Researcher"]
        manager.work = Task {}
        try render(SandboxWaitView(manager: manager), "sandbox-wait", size: NSSize(width: 420, height: 220))
        manager.waitingOn = []
        manager.message = "Waiting for running tasks to finish…"
        try render(manager, "sandbox-adding")
        manager.work = nil; manager.current = nil; manager.adding = nil; manager.step = .agents
        let checks = SandboxDependency.guest + SandboxDependency.runtime
        let results = { (failed: Set<String>) in
            SandboxReport(checks: checks.map { .init(id: $0.id, status: $0.optional ? .skipped : failed.contains($0.id) ? .failed : .ok) })
        }
        manager.reports[box.vm] = results([])
        try render(manager, "sandbox-verified")
        manager.reports[box.vm] = results(["rtk", "TaskSquad connection"])
        manager.problems[box.vm] = ["rtk"]
        try render(manager, "sandbox-verify-failed")
    }

    private func render(_ manager: SandboxManager, _ name: String) throws {
        try render(SandboxWorkspace(manager: manager, live: false), name, size: NSSize(width: 880, height: 900))
    }

    private func render(_ root: some View, _ name: String, size: NSSize) throws {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        let view = NSHostingView(rootView: root.background(Color(nsColor: .windowBackgroundColor)))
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

/// A server with one running sandbox and one free agent.
private actor SandboxServer: HTTPTransport {
    let device: String
    var members: Set<String>
    var busy: Set<String>
    var deleted = Set<String>()
    /// Whether an agent that joins ever checks in.
    var answers = true
    var calls = [String]()
    init(device: UUID, members: Set<String>, busy: Set<String> = []) { self.device = device.uuidString; self.members = members; self.busy = busy }
    func finish() { busy = [] }
    func silence() { answers = false }
    func delete(_ id: String) { deleted.insert(id); members.remove(id) }

    func send(_ request: URLRequest) async throws -> HTTPResult {
        let id = request.url!.lastPathComponent
        switch request.httpMethod {
        case "PUT":
            let join = try JSONDecoder().decode(JSONValue.self, from: request.httpBody!)["join"] == .bool(true)
            calls.append((join ? "join " : "claim ") + id)
            guard !deleted.contains(id) else { return .init(data: Data(#"{"error":"agent_unavailable"}"#.utf8), status: 409) }
            members.insert(id)
            return .init(data: Data((join ? #"{"joined":true}"# : #"{"token":"tsq_box_fixture"}"#).utf8), status: 200)
        case "DELETE":
            calls.append("release " + id)
            members.remove(id)
            return .init(data: Data(#"{"ok":true}"#.utf8), status: 200)
        default:
            let rows = ["agent", "second"].filter { !deleted.contains($0) }.map { id in
                let member = members.contains(id)
                return #"{"id":"\#(id)","name":"\#(id)","sandbox_id":\#(member ? "\"\(device)\"" : "null"),"sandbox_seen":\#(member && answers ? "1234" : "null"),"busy":\#(busy.contains(id) ? 1 : 0)}"#
            }
            return .init(data: Data("{\"agents\":[\(rows.joined(separator: ","))]}".utf8), status: 200)
        }
    }
}

extension SandboxTests {
    private func shared(_ script: SandboxScript, busy: Set<String> = [], second: Bool = false) -> (SandboxManager, SandboxServer) {
        var box = fixture(SandboxFixture()).1
        box.configured = true
        if second { box.members = box.members + [.init(id: "second", name: "second", provider: "pi", configName: "second", connected: true)] }
        let server = SandboxServer(device: box.device, members: second ? ["agent", "second"] : ["agent"], busy: busy)
        let api = CustomerAPI(baseURL: URL(string: "https://fixture.invalid")!, transport: server) { _ in "fixture" }
        let links = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let manager = SandboxManager(client: api, team: "team", defaults: UserDefaults(suiteName: UUID().uuidString)!,
                                     runner: SandboxRunner(execute: { await script.run($0) }, links: links))
        manager.boxes = [box]
        manager.states[box.vm] = "Running"
        manager.provider = "pi"
        return (manager, server)
    }
    private var second: SandboxManager.Agent { .init(id: "second", name: "second", lastSeen: nil, device: nil, heartbeat: nil) }
    private func until(_ condition: () -> Bool) async throws {
        for _ in 0..<300 where !condition() { try await Task.sleep(for: .milliseconds(20)) }
    }
    private func configs(_ script: SandboxScript) async -> [String] { await script.ran.filter { $0.contains("config.toml <<") } }

    func testConfigurationListsEveryAgent() throws {
        var box = fixture(SandboxFixture()).1
        let single = try box.configure(token: "tsq_box_test")
        XCTAssertTrue(single.contains("name = \"worker\"\ncommand = \"codex --yolo\""), "unchanged for one agent")
        box.members.append(.init(id: "b", name: "Pi", provider: "pi", configName: "pi"))
        box.members.append(.init(id: "c", name: "OC", provider: "opencode", configName: "oc"))
        let config = try box.configure(token: nil)
        XCTAssertEqual(config.components(separatedBy: "[[agents]]").count, 4)
        XCTAssertTrue(config.contains("id = \"b\"\nname = \"pi\"\ncommand = \"pi\"\nwork_dir = \"/root/workspace\""))
        XCTAssertFalse(config.contains("tsq_box_"), "keeps the credential it has")
        XCTAssertEqual(box.tools(for: box.members), ["Pi", "OpenCode"])
        XCTAssertThrowsError(try box.configure(token: nil, for: []))
        XCTAssertThrowsError(try box.configure(token: nil, for: [.init(id: "x\"", name: "", provider: "pi", configName: "x")]))
        let saved = try JSONDecoder().decode(SandboxMachine.self, from: JSONEncoder().encode(box))
        XCTAssertEqual(saved.members, box.members)
    }

    func testAddingWaitsForSignInAndRunningTasks() async throws {
        let script = SandboxScript(failing: ["pi --list-models"])
        let (manager, server) = shared(script, busy: ["agent"])
        manager.perform { try await manager.add(self.second, to: manager.boxes[0]) }
        try await until { manager.awaitingLogin }
        XCTAssertEqual(manager.signingIn, .pi)
        var calls = await server.calls
        XCTAssertEqual(calls, [])
        await script.pass("pi --list-models")
        try await until { !manager.waitingOn.isEmpty }
        XCTAssertEqual(manager.waitingOn, ["agent"], manager.error ?? "")
        calls = await server.calls
        XCTAssertEqual(calls, [], "nothing changes while a task runs")
        await server.finish()
        await manager.work?.value
        XCTAssertNil(manager.error)
        calls = await server.calls
        XCTAssertEqual(calls, ["join second"])
        XCTAssertEqual(manager.boxes[0].connected.map(\.id), ["agent", "second"])
        let written = await configs(script)
        XCTAssertEqual(written.count, 1)
        XCTAssertFalse(written[0].contains("tsq_box_"))
        let ran = await script.ran
        XCTAssertFalse(ran.contains { $0.contains("systemctl restart tsq-browser") }, "the other agents' browser keeps running")
        XCTAssertTrue(manager.eligible.isEmpty)
    }

    func testForceQuitSkipsTheWaitAndCancelKeepsTheAgentForLater() async throws {
        let script = SandboxScript()
        let (manager, server) = shared(script, busy: ["agent"])
        manager.perform { try await manager.add(self.second, to: manager.boxes[0]) }
        try await until { !manager.waitingOn.isEmpty }
        manager.work?.cancel()
        await manager.work?.value
        XCTAssertNotNil(manager.error)
        XCTAssertTrue(manager.waitingOn.isEmpty)
        XCTAssertEqual(manager.boxes[0].members.map(\.connected), [true, false])
        var written = await configs(script)
        XCTAssertEqual(written, [])
        manager.perform { try await manager.finishAdding(manager.boxes[0].members[1], to: manager.boxes[0]) }
        try await until { !manager.waitingOn.isEmpty }
        manager.forceQuit = true
        await manager.work?.value
        XCTAssertNil(manager.error)
        XCTAssertEqual(manager.boxes[0].members.map(\.connected), [true, true])
        let calls = await server.calls
        XCTAssertEqual(calls, ["join second"])
        written = await configs(script)
        XCTAssertEqual(written.count, 1)
    }

    func testFailedAddPutsTheOtherAgentsBack() async throws {
        let script = SandboxScript()
        let (manager, server) = shared(script)
        await server.silence()
        manager.perform { try await manager.add(self.second, to: manager.boxes[0]) }
        try await until { manager.message.contains("heartbeat") }
        manager.work?.cancel()
        await manager.work?.value
        let written = await configs(script)
        XCTAssertEqual(written.map { $0.components(separatedBy: "[[agents]]").count - 1 }, [2, 1])
        XCTAssertEqual(manager.boxes[0].members.map(\.connected), [true, false])

        let old = SandboxScript(failing: ["multi-agent-v1"])
        let (outdated, untouched) = shared(old)
        outdated.perform { try await outdated.add(self.second, to: outdated.boxes[0]) }
        await outdated.work?.value
        XCTAssertTrue(outdated.error?.contains("several agents") == true, outdated.error ?? "no error")
        let calls = await untouched.calls
        XCTAssertEqual(calls, [])
    }

    func testRemovingAnAgentKeepsTheOthers() async throws {
        let script = SandboxScript()
        let (manager, server) = shared(script, second: true)
        manager.perform { try await manager.removeAgent(manager.boxes[0].members[0], from: manager.boxes[0]) }
        await manager.work?.value
        XCTAssertNil(manager.error)
        XCTAssertEqual(manager.boxes[0].members.map(\.id), ["second"])
        let written = await configs(script)
        XCTAssertEqual(written.count, 1)
        XCTAssertFalse(written[0].contains("id = \"agent\""))
        manager.perform { try await manager.removeAgent(manager.boxes[0].members[0], from: manager.boxes[0]) }
        await manager.work?.value
        XCTAssertNotNil(manager.error, "the last one goes with the sandbox")
        let calls = await server.calls
        XCTAssertEqual(calls, ["release agent"])
    }

    func testRepairReconnectsEveryAgentAndNamesTheOnesThatAreGone() async throws {
        let script = SandboxScript()
        let (manager, server) = shared(script, second: true)
        manager.current = manager.boxes[0]
        manager.step = .login
        var lost = try await manager.connect(manager.boxes[0])
        XCTAssertEqual(lost, [])
        await server.delete("agent")
        manager.step = .login
        lost = try await manager.connect(manager.boxes[0])
        XCTAssertEqual(lost, ["Worker"])
        let calls = await server.calls
        XCTAssertEqual(calls, ["claim agent", "join second", "claim agent", "claim second"])
        XCTAssertEqual(manager.boxes[0].members.map(\.connected), [false, true])
        try await manager.remove(manager.boxes[0], trash: false)
        let released = await server.calls.suffix(2)
        XCTAssertEqual(Array(released), ["release agent", "release second"])
        XCTAssertTrue(manager.boxes.isEmpty)
    }
}
