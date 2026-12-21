import Foundation

/// Runs a list of sandbox checks as one script and reads back what it found. Used by the macOS app and
/// `tsq sandbox verify`; the script and its output match Go's cmd/sandbox.
public enum SandboxVerifier {
    /// Every script in the VM starts with this, whoever's shell runs it.
    public static let guestEnvironment =
        "export HOME=/root PATH=/root/.local/bin:$PATH DEBIAN_FRONTEND=noninteractive PLAYWRIGHT_BROWSERS_PATH=/opt/pw\n"

    /// Prints `ok <name>` or `failed <name>` for each check. The checks only read, and never see the script on stdin.
    public static func script(_ checks: [SandboxDependency]) -> String {
        checks.map { "if (\n\($0.check)\n) </dev/null >/dev/null 2>&1; then echo 'ok \($0.id)'; else echo 'failed \($0.id)'; fi\n" }.joined()
    }

    /// Nil when the script didn't get through every check, so a cut-off run never looks healthy.
    /// `extras` are the optional tools this sandbox was set up with.
    public static func report(_ output: String, for checks: [SandboxDependency], extras: Set<String> = []) -> SandboxReport? {
        let lines = Set(output.split(separator: "\n").map(String.init))
        var results = [SandboxReport.Check]()
        for check in checks {
            if lines.contains("ok " + check.id) { results.append(.init(id: check.id, status: .ok)) }
            else if lines.contains("failed " + check.id) {
                results.append(.init(id: check.id, status: check.optional && !extras.contains(check.id) ? .skipped : .failed))
            } else { return nil }
        }
        return SandboxReport(checks: results)
    }
}

public struct SandboxReport: Equatable, Sendable {
    /// `skipped` is an optional tool that isn't set up.
    public enum Status: String, Sendable { case ok, failed, skipped }
    public struct Check: Identifiable, Equatable, Sendable {
        public let id: String
        public let status: Status
        public init(id: String, status: Status) { self.id = id; self.status = status }
    }
    public let checks: [Check]
    public let date: Date

    public init(checks: [Check], date: Date = Date()) { self.checks = checks; self.date = date }

    public func names(_ status: Status) -> [String] { checks.filter { $0.status == status }.map(\.id) }
    public var ok: Bool { names(.failed).isEmpty }
    /// The checks that count: everything but optional tools that aren't set up.
    public var total: Int { checks.count - names(.skipped).count }
}
