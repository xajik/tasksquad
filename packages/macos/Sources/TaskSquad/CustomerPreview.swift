#if DEBUG
import SwiftUI
import TaskSquadCore
import TaskSquadPortal

/// A disposable native preview: no Keychain, daemon, or network access. The
/// separate preview bundle identifier also isolates window/user preferences.
struct CustomerPreviewApplication: App {
    @NSApplicationDelegateAdaptor(CustomerPreviewDelegate.self) private var delegate
    @StateObject private var customer: CustomerWorkspaceModel
    @StateObject private var control = ControlPanelModel(paths: TaskSquadPaths(home: FileManager.default.temporaryDirectory.appendingPathComponent("tsq-customer-preview")), loadSavedAccount: false)
    init() {
        let api = CustomerAPI(baseURL: URL(string: "https://preview.invalid")!, transport: CustomerPreviewTransport()) { _ in "preview-only" }
        _customer = StateObject(wrappedValue: CustomerWorkspaceModel(api: api))
    }
    var body: some Scene {
        WindowGroup("TaskSquad · Customer Preview") {
            MainWindow(control: control, customer: customer, initialSection: .inbox)
                .frame(minWidth: 1000, minHeight: 650)
                // TSQ_PREVIEW_SELECT=<id> opens a record, for screenshots.
                .task {
                    guard let id = ProcessInfo.processInfo.environment["TSQ_PREVIEW_SELECT"] else { return }
                    for _ in 0..<50 where customer.records.isEmpty { try? await Task.sleep(for: .milliseconds(100)) }
                    customer.selectedID = id
                }
        }.defaultSize(width: 1200, height: 800)
    }
}

@MainActor private final class CustomerPreviewDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }
}

private actor CustomerPreviewTransport: HTTPTransport {
    private var records: [String: [JSONValue]] = [:]
    private let item: JSONValue = .object([
        "id": .string("preview-task"), "name": .string("Review the native workspace"), "subject": .string("Review the native workspace"),
        "title": .string("Desktop release plan"), "status": .string("waiting_input"), "role": .string("agent"),
        "agent_id": .string("preview-agent"), "sender_id": .string("preview-user"),
        "body": .string("## Ready for review\n\nYour customer workspace uses the same cloud data as the web app.\n\n- [x] Native inbox and replies\n- [x] Independent daemon controls\n- [ ] Review the release"),
        "content": .string("# Desktop release plan\n\nKeep the customer workspace independent from local agent execution."),
        "description": .string("Shared project knowledge"), "created_at": .number(1_790_000_000_000),
        "tags": .array([.string("native"), .string("release")]), "attachments": .array([]), "phases": .array([]), "category": .string("architecture")
    ])
    /// One task in each status, so the inbox shows every badge.
    private static let inbox: [JSONValue] = [
        ("preview-task", "Review the native workspace", "waiting_input", 5), ("preview-2", "Ship the auto-update banner", "running", 40),
        ("preview-3", "Draft the release notes", "pending", 90), ("preview-4", "Migrate skills to archives", "done", 600),
        ("preview-5", "Grade milestone evidence", "failed", 1200), ("preview-6", "Nightly knowledge base refresh", "done", 3000),
    ].map { id, title, status, minutes in
        .object(["id": .string(id), "title": .string(title), "subject": .string(title), "status": .string(status), "agent_id": .string("preview-agent"),
                 "created_at": .number((Date().timeIntervalSince1970 - Double(minutes) * 60) * 1000)])
    }
    private static let conversation: [JSONValue] = [
        ("m1", "user", "preview-user", "Please review the native workspace against the design system. Check status colours, message surfaces and the reply bar, and list anything that does not follow Liquid Glass.", 30),
        ("m2", "agent", "", "## Findings\n\n- Status badges use solid fills; tint them instead.\n- Message cards draw a border on a dark slab.\n- The reply bar's **Send** button uses a different style.\n\n```swift\n.buttonStyle(.glassProminent)\n```\n\nShould I apply these changes?", 20),
        ("m3", "user", "preview-user", "Yes, apply them and keep transitions short.", 10),
        ("m4", "agent", "", "Done. Badges are tinted, cards are borderless, and new messages fade in. Waiting for your review.", 5),
    ].map { id, role, sender, body, minutes in
        .object(["id": .string(id), "role": .string(role), "sender_id": .string(sender), "body": .string(body), "type": .string("message"), "attachments": .array([]),
                 "created_at": .number((Date().timeIntervalSince1970 - Double(minutes) * 60) * 1000)])
    }
    func send(_ request: URLRequest) async throws -> HTTPResult {
        let path = request.url!.path, parts = path.split(separator: "/").map(String.init)
        let value: JSONValue
        if path == "/me" { value = .object(["id": .string("preview-user"), "email": .string("preview@example.invalid"), "plan": .string("pro")]) }
        else if path == "/teams" { value = .object(["teams": .array([.object(["id": .string("preview-team"), "name": .string("TaskSquad Preview"), "role": .string("owner"), "memory_enabled": .bool(true)])])]) }
        else if parts.last == "agents" { value = .object(["agents": .array([.object(["id": .string("preview-agent"), "name": .string("Builder"), "status": .string("online")])])]) }
        else if request.httpMethod == "POST" || request.httpMethod == "PUT" || request.httpMethod == "PATCH" {
            var fields = (try? JSONDecoder().decode(JSONValue.self, from: request.httpBody ?? Data()))?.object ?? [:]
            fields["id"] = .string(UUID().uuidString); fields["role"] = .string("user"); fields["created_at"] = .number(Date().timeIntervalSince1970 * 1000)
            let key = parts.last ?? "tasks"
            records[key] = (records[key] ?? [item]) + [.object(fields)]
            value = .object(fields)
        } else if parts.last?.hasPrefix("preview-") == true {
            value = item
        } else if parts.last == "tasks", request.httpMethod == "GET", records["tasks"] == nil {
            value = .object(["tasks": .array(Self.inbox), "has_more": .bool(false)])
        } else if parts.last == "messages", records["messages"] == nil {
            value = .object(["messages": .array(Self.conversation), "has_more": .bool(false)])
        } else {
            let resource = parts.last ?? "tasks", envelope = resource == "sub-agents" ? "sub_agents" : resource
            value = .object([envelope: .array(records[resource] ?? [item]), "has_more": .bool(false)])
        }
        return HTTPResult(data: try JSONEncoder().encode(value), status: 200)
    }
}
#endif
