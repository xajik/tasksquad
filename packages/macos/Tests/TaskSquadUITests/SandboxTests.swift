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
        let commands = SandboxDependency.guest.flatMap { [$0.check, $0.install].compactMap { $0 } }
        for script in commands + [SandboxMachine.setup, try box.configure(token: "tsq_box_test")] {
            let result = try await SandboxRunner().execute(.init(executable: "/bin/bash", arguments: ["-n"], input: Data(script.utf8)))
            XCTAssertEqual(result.0, 0, script)
        }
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
