import Foundation

/// When daemon and agent logins were last revoked (`worker/src/routes/revoke-access.ts`).
/// Logins from before then are refused until someone signs in again.
public struct AccessStatus: Equatable, Sendable {
    public enum Scope: Hashable, Sendable { case daemons, project, agent(String) }
    public let daemonsRevokedAt: Date?
    public let agents: [CustomerRecord]
    /// Owners and maintainers may revoke agents; anyone their own daemons.
    public let canManage: Bool

    public init(_ value: JSONValue) {
        let record = CustomerRecord(value)
        daemonsRevokedAt = Self.date(value["daemons_revoked_at"])
        agents = record.records("agents"); canManage = record.flag("can_manage")
    }
    public static func revokedAt(_ agent: CustomerRecord) -> Date? { date(agent.value["revoked_at"]) }
    private static func date(_ value: JSONValue?) -> Date? { value?.number.map { Date(timeIntervalSince1970: $0 / 1000) } }
    public static func path(project: String) -> [String] { ["teams", project, "revoke-access"] }
}
