import XCTest
@testable import TaskSquadCore

final class SandboxVerifierTests: PlatformTestCase {
    /// The Go `tsq` embeds the list the app sets sandboxes up from. After changing it, run
    /// `TSQ_WRITE_SANDBOX_CHECKS=1 swift test --filter SandboxVerifierTests` in packages/macos.
    func testGoRunsTheSameChecks() throws {
        func encode(_ checks: [SandboxDependency]) -> GoJSONValue {
            .array(checks.map {
                var fields: [String: GoJSONValue] = ["name": .string($0.id), "check": .string($0.check)]
                if $0.optional { fields["optional"] = .bool(true) }
                return .object(fields)
            })
        }
        let expected = GoJSONValue.object(["host": encode(SandboxDependency.host),
                                           "guest": encode(SandboxDependency.guest + SandboxDependency.runtime)])
        var packages = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath()
        for _ in 0..<5 { packages.deleteLastPathComponent() }
        let file = packages.appendingPathComponent("daemon/cmd/sandbox/checks.json")
        if ProcessInfo.processInfo.environment["TSQ_WRITE_SANDBOX_CHECKS"] != nil {
            try Data(expected.encoded(indent: "  ").utf8).write(to: file)
        }
        XCTAssertEqual(try GoJSONValue.parse(try Data(contentsOf: file)), expected)
    }

    func testReportNeedsEveryCheckAndCountsOnlyChosenExtras() async throws {
        let checks: [SandboxDependency] = [.init("Good", "true"), .init("Bad", "echo noise; false"),
                                           .init("Reads stdin", "cat"), .init("Extra", "false", optional: true)]
        XCTAssertEqual(Set((SandboxDependency.guest + SandboxDependency.runtime).map(\.id)).count,
                       SandboxDependency.guest.count + SandboxDependency.runtime.count)
        XCTAssertFalse((SandboxDependency.host + SandboxDependency.guest + SandboxDependency.runtime).contains { $0.id.contains("'") })
        let output = Collected()
        _ = try await NativeProcess.run(.init(executable: "/bin/bash", arguments: ["-s"], input: Data(SandboxVerifier.script(checks).utf8)),
                                        output: { await output.append($0, $1) })
        let text = await output.text
        XCTAssertEqual(text, "ok Good\nfailed Bad\nok Reads stdin\nfailed Extra\n")
        let report = try XCTUnwrap(SandboxVerifier.report(text, for: checks))
        XCTAssertEqual(report.names(.failed), ["Bad"])
        XCTAssertEqual(report.names(.skipped), ["Extra"])
        XCTAssertEqual(report.total, 3)
        XCTAssertEqual(SandboxVerifier.report(text, for: checks, extras: ["Extra"])?.names(.failed), ["Bad", "Extra"])
        XCTAssertNil(SandboxVerifier.report("ok Good\nfailed Bad\n", for: checks), "a cut-off run isn't a result")
    }

    private actor Collected {
        var text = ""
        func append(_ channel: ProcessChannel, _ data: Data) { if channel == .stdout { text += String(decoding: data, as: UTF8.self) } }
    }
}
