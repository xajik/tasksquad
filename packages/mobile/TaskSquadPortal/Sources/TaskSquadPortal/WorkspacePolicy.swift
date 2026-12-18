import Foundation

public enum WorkspacePolicy {
    /// Inbox, supervisor and Portals are account-scoped resources filtered by `team_id`.
    public static func path(_ section: WorkspaceSection, id: String? = nil, project: String) -> [String] {
        let root = [.inbox, .supervisor, .portals].contains(section) ? [section.resource] : ["teams", project, section.resource]
        return root + (id.map { [$0] } ?? [])
    }
    public static func pollInterval(isPro: Bool) -> Double { isPro ? 2 : 5 }
    public static func canManage(role: String) -> Bool { ["owner", "maintainer"].contains(role) }
    public static func eligible(_ agent: CustomerRecord) -> Bool { !agent.flag("paused") && ["active", "idle"].contains(agent.status) }
    /// Portals open on any online agent, paused or not, as on the web.
    public static func portalAgent(_ agent: CustomerRecord) -> Bool { ["active", "idle"].contains(agent.status) }
    public static func canCreate(section: WorkspaceSection, project: String, role: String, isPro: Bool, agents: [CustomerRecord], records: [CustomerRecord]) -> Bool {
        guard !project.isEmpty else { return false }
        if [.inbox, .notes].contains(section) { return true }
        if section == .portals { return isPro && records.filter { PortalLifecycle.isLive($0.status) }.count < 3 }
        if section == .members { return role == "owner" }
        return canManage(role: role) && ![.supervisor, .memory, .analytics, .settings].contains(section)
    }
    /// Why a new Portal cannot be opened right now, or nil when it can.
    public static func portalBlocker(isPro: Bool, records: [CustomerRecord]) -> String? {
        if !isPro { return "Portals require Pro." }
        if records.filter({ PortalLifecycle.isLive($0.status) }).count >= 3 { return "Three Portals are already open. Close one to open another." }
        return nil
    }
    public static func createPayload(_ values: [String: JSONValue], section: WorkspaceSection, project: String) -> [String: JSONValue] {
        var body = values
        if [.inbox, .portals].contains(section) { body["team_id"] = .string(project) }
        if section == .inbox {
            body["save_tokens"] = .object(["enabled": body.removeValue(forKey: "save_tokens_enabled") ?? .bool(false), "level": body.removeValue(forKey: "save_tokens_level") ?? .string("full")])
            if body["scheduled_at"] == .null { body.removeValue(forKey: "scheduled_at") }
            if body["close_steps"] == .array([]) { body.removeValue(forKey: "close_steps") }
        }
        return body
    }
}

public struct StatusPresentation: Equatable, Sendable {
    public enum Variant: Sendable { case `default`, secondary, destructive, outline }
    /// The status colour (DESIGN.md §2.3). Native badges are tinted with it
    /// instead of filled, so a list of tasks reads at a glance.
    public enum Tone: Sendable { case neutral, info, success, warning, danger }
    public let label: String
    public let variant: Variant
    public var tone: Tone {
        switch status {
        case "done", "idle", "live", "approved", "completed", "online": .success
        case "running", "accumulating", "wrapping_up": .info
        case "waiting_input", "stuck", "rejected": .warning
        case "failed", "error": .danger
        default: .neutral
        }
    }
    private let status: String
    public init(_ status: String) {
        self.status = status
        label = status == "waiting_input" ? "Waiting for input" : status.replacingOccurrences(of: "_", with: " ").prefix(1).uppercased() + status.replacingOccurrences(of: "_", with: " ").dropFirst()
        switch status {
        case "running", "done", "idle", "live", "accumulating": variant = .default
        case "queued", "waiting_input", "scheduled", "stuck", "wrapping_up": variant = .secondary
        case "failed", "error": variant = .destructive
        default: variant = .outline
        }
    }
}
