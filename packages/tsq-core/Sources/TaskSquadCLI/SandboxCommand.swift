import Foundation
import TaskSquadCore

/// `tsq sandbox verify [<vm>] [--json] [--verbose]` (Go: cmd/sandbox).
enum SandboxCommand {
    static let usage = """
    usage: tsq sandbox verify [<vm>] [--json] [--verbose]

    Checks a sandbox's tools, sign-in and services without changing anything.
    Without <vm> it checks this machine: the sandbox when run inside one, or on
    a Mac whether it can run sandboxes. With <vm> it checks that sandbox from
    the Mac.

    """
    /// Appended to PATH, so Lima and Homebrew are found from any shell.
    private static let searchPath = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
    private static let repairHint = "To fix this, open Sandboxes in TaskSquad's This Mac window on the Mac."
    #if os(macOS)
    private static let isMac = true
    #else
    private static let isMac = false
    #endif

    private struct Failure: Error { let message: String }

    static func run(_ arguments: [String], _ c: CLIContext) async -> Int32 {
        guard arguments.first == "verify" else { c.stderr(usage); return 2 }
        let flags = GoFlagSet("tsq sandbox verify", output: { _ in })
        flags.bool("json", false, "")
        flags.bool("verbose", false, "")
        var target = "", rest = Array(arguments.dropFirst())
        // Flags may come before or after the VM's name.
        while true {
            do { try flags.parse(rest) } catch GoFlagSet.ParseError.help { c.stdout(usage); return 0 } catch {
                c.stderr(flags.lastError + "\n" + usage)
                return 2
            }
            guard let name = flags.arguments.first else { break }
            guard target.isEmpty, !name.isEmpty else { c.stderr(usage); return 2 }
            target = name
            rest = Array(flags.arguments.dropFirst())
        }
        let report: SandboxReport, title: String
        do {
            let guest = SandboxDependency.guest + SandboxDependency.runtime
            if !target.isEmpty {
                title = target
                report = try await verifyVM(target, guest, c)
            } else if isMac {
                title = "this Mac"
                report = try await verify(title, SandboxDependency.host, prefix: "", shell: ["/bin/bash", "-s"], c)
            } else if insideSandbox {
                title = "this sandbox"
                // The agent and its files belong to root; Lima's own user may use sudo.
                report = try await verify(title, guest, prefix: SandboxVerifier.guestEnvironment,
                                          shell: (geteuid() == 0 ? [] : ["sudo", "-n", "-H"]) + ["/bin/bash", "-s"], c)
            } else {
                throw Failure(message: "this machine isn't a TaskSquad sandbox. On the Mac that runs one, use: tsq sandbox verify <vm>")
            }
        } catch {
            c.printError("error: " + ((error as? Failure)?.message ?? error.localizedDescription))
            return 1
        }
        if flags[bool: "json"] {
            let checks = report.checks.map { GoJSONValue.object(["name": .string($0.id), "status": .string($0.status.rawValue)]) }
            c.stdout(GoJSONValue.object(["target": .string(title), "ok": .bool(report.ok), "checks": .array(checks)]).encoded(indent: ""))
        } else {
            show(report, title, verbose: flags[bool: "verbose"], c)
            if target.isEmpty, isMac { await listVMs(c) }
        }
        return report.ok ? 0 : 1
    }

    private static func show(_ report: SandboxReport, _ title: String, verbose: Bool, _ c: CLIContext) {
        c.print(report.ok ? "\(title): all \(report.total) checks passed."
                          : "\(title): \(report.names(.failed).count) of \(report.total) checks failed.")
        for check in report.checks where verbose || check.status == .failed {
            let mark = switch check.status { case .ok: "✓"; case .failed: "✗"; case .skipped: "-" }
            c.print("  \(mark) \(check.id)")
        }
        let skipped = report.names(.skipped)
        if !skipped.isEmpty { c.print("Optional, not set up: " + skipped.joined(separator: ", ")) }
        if !report.ok { c.print(repairHint) }
    }

    /// Whether the app set this machine up, or started to.
    private static var insideSandbox: Bool {
        FileManager.default.fileExists(atPath: "/etc/systemd/system/tsq.service.d/sandbox.conf")
            || ProcessInfo.processInfo.hostName.hasPrefix("lima-tsq-")
    }

    /// The sandboxes on this machine, leaving out the user's other Lima VMs.
    private static func vms(_ c: CLIContext) async throws -> [(name: String, status: String)] {
        guard let result = try? await execute(["limactl", "list", "--format", "{{.Name}} {{.Status}}"], "", c), result.code == 0 else {
            throw Failure(message: "couldn't list the sandboxes on this machine. Run this on the Mac that runs them, with Lima installed")
        }
        return result.out.split(separator: "\n").compactMap { line in
            guard line.hasPrefix("tsq-"), let space = line.firstIndex(of: " ") else { return nil }
            return (String(line[..<space]), String(line[line.index(after: space)...]))
        }
    }

    private static func listVMs(_ c: CLIContext) async {
        guard let found = try? await vms(c), !found.isEmpty else { return }
        c.print("\nSandboxes on this Mac:")
        for vm in found { c.print("  \(vm.name)  \(vm.status)") }
        c.print("Check one with: tsq sandbox verify <vm>")
    }

    private static func verifyVM(_ name: String, _ checks: [SandboxDependency], _ c: CLIContext) async throws -> SandboxReport {
        let found = try await vms(c)
        guard !found.isEmpty else { throw Failure(message: "there are no sandboxes on this machine") }
        guard let vm = found.first(where: { $0.name == name }) else {
            throw Failure(message: "no sandbox named \(name) on this machine. Found: \(found.map(\.name).joined(separator: ", "))")
        }
        guard vm.status == "Running" else {
            throw Failure(message: "\(name) isn't running (\(vm.status)). Start it in TaskSquad, then try again")
        }
        // The checks come from this tsq, so they work whatever tsq the VM has.
        return try await verify(name, checks, prefix: SandboxVerifier.guestEnvironment,
                                shell: ["limactl", "shell", "--workdir=/", name, "sudo", "-H", "bash", "-s"], c)
    }

    private static func verify(_ target: String, _ checks: [SandboxDependency], prefix: String, shell: [String],
                               _ c: CLIContext) async throws -> SandboxReport {
        let result = try await execute(shell + ["-o", "pipefail"], prefix + SandboxVerifier.script(checks), c)
        if result.code == 0, let report = SandboxVerifier.report(result.out, for: checks) { return report }
        let detail = result.err.trimmingCharacters(in: .whitespacesAndNewlines)
        throw Failure(message: "the checks didn't finish on \(target)" + (detail.isEmpty ? "" : ": " + detail))
    }

    private static func execute(_ arguments: [String], _ input: String, _ c: CLIContext) async throws -> (code: Int32, out: String, err: String) {
        var environment = c.environment
        // The app keeps its VMs in Lima's default home.
        environment["LIMA_HOME"] = nil
        environment["PATH"] = (environment["PATH"].map { $0.isEmpty ? "" : $0 + ":" } ?? "") + searchPath
        let output = Output()
        let exit = try await NativeProcess.run(.init(executable: "/usr/bin/env", arguments: arguments, directory: "/",
                                                     environment: environment, input: Data(input.utf8)),
                                               output: { await output.append($1, $0) })
        return (exit.code, await output.text(.stdout), await output.text(.stderr))
    }

    private actor Output {
        private var out = Data(), err = Data()
        func append(_ data: Data, _ channel: ProcessChannel) { if channel == .stdout { out += data } else { err += data } }
        func text(_ channel: ProcessChannel) -> String { String(decoding: channel == .stdout ? out : err, as: UTF8.self) }
    }
}
