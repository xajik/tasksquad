import Foundation

/// The kill switches a project member sees. While one is on, every daemon it covers
/// closes its sessions and quits on its next heartbeat (`worker/src/routes/kill-switch.ts`).
public struct KillSwitch: Equatable, Sendable {
    public enum Scope: Hashable, Sendable { case account, project, agent(String) }
    public let account: Bool
    public let project: Bool
    public let agents: [CustomerRecord]
    /// Owners and maintainers may switch the project and its agents; anyone their own account.
    public let canManage: Bool

    public init(_ value: JSONValue) {
        let record = CustomerRecord(value)
        account = record.flag("account"); project = record.flag("project")
        agents = record.records("agents"); canManage = record.flag("can_manage")
    }
    public func isOn(_ scope: Scope) -> Bool {
        switch scope {
        case .account: account
        case .project: project
        case .agent(let id): agents.first { $0.id == id }?.flag("enabled") ?? false
        }
    }
    public static func path(project: String) -> [String] { ["teams", project, "kill-switch"] }
}
