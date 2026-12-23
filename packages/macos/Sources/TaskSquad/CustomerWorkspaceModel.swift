import AppKit
import Combine
import CryptoKit
import SwiftUI
import TaskSquadCore
import TaskSquadPortal
import TaskSquadMacPlatform
import UserNotifications

typealias CustomerSection = WorkspaceSection

extension WorkspaceSection {
    var icon: LucideIcon {
        switch self {
        case .inbox: .inbox; case .notes: .fileText; case .portals: .monitor; case .conveyors: .repeat
        case .planners: .layers; case .graphs: .network; case .supervisor: .shieldAlert; case .skills: .bookOpen; case .subAgents: .bot
        case .commands: .squareTerminal; case .memory: .database; case .analytics: .chartColumn; case .agents: .bot; case .members: .users
        case .settings: .settings
        }
    }
}

@MainActor final class CustomerWorkspaceModel: ObservableObject {
    private(set) var workspace: WorkspaceStore!
    let detailStore = RecordDetailStore()
    /// The selected graph's snapshot. Graph views observe it directly so a poll redraws only them.
    private(set) var graphs: GraphStore!
    private var subscriptions: Set<AnyCancellable> = []
    var section: CustomerSection { get { workspace.section } set { if workspace.section != newValue { workspace.section = newValue; resetSelection() } } }
    var teamID: String { get { workspace.projectID } set { if workspace.projectID != newValue { workspace.projectID = newValue; resetSelection(); taskStatuses = [:]; didSeedNotificationStatuses = false } } }
    var profile: CustomerRecord? { workspace.profile }
    var teams: [CustomerRecord] { workspace.projects }
    var agents: [CustomerRecord] { workspace.agents }
    var records: [CustomerRecord] { workspace.records }
    @Published var selectedID: String? { didSet { if oldValue != selectedID { detailStore.reset() } } }
    var detail: CustomerRecord? { detailStore.detail }
    var messages: [CustomerRecord] { detailStore.messages }
    var comments: [CustomerRecord] { detailStore.comments }
    var related: [CustomerRecord] { detailStore.related }
    var rollups: [CustomerRecord] { workspace.rollups }
    var error: String? { get { workspace.error ?? detailStore.error } set { workspace.error = newValue } }
    var busy: Bool { workspace.busy }
    var loading: Bool { workspace.loading }
    @Published var signingIn = false
    @Published var active = false
    var search: String { get { workspace.search } set { workspace.search = newValue } }
    var statusFilter: String { get { workspace.status } set { workspace.status = newValue } }
    var sourceFilter: String { get { workspace.origin } set { workspace.origin = newValue } }
    var archived: Bool { get { workspace.archived } set { workspace.archived = newValue } }
    var memoryCategory: String { get { workspace.memoryCategory } set { workspace.memoryCategory = newValue } }
    var memoryTag: String { get { workspace.memoryTag } set { workspace.memoryTag = newValue } }
    var rollupPeriod: String { get { workspace.rollupPeriod } set { workspace.rollupPeriod = newValue } }
    var hasMore: Bool { workspace.hasMore }
    @Published var apiURL: String
    @Published var dashboardURL: String
    @Published var firebaseAPIKey: String
    @Published var notifications: Bool
    private let defaults: UserDefaults
    private var authentication: Authentication?
    private var loginTask: Task<Void, Never>?
    private var generation = UUID()
    private var didRestore = false
    private var taskStatuses: [String: String] = [:]
    private var didSeedNotificationStatuses = false
    private var notificationTask: Task<Void, Never>?
    private var notificationRefreshing = false
    private let suppliedAPI: CustomerAPI?
    private var sandboxes: SandboxManager?
    /// The project This Mac shows sandboxes for, chosen there and not in the main window.
    @Published private var sandboxTeamID: String?
    private static let sandboxTeamKey = "sandbox.project"
    /// Unsent editor and reply text, scoped by `WorkspaceStore.draftScope`; cleared on sign-out.
    var drafts: WorkspaceDraftStore { WorkspaceDraftStore(defaults: defaults, prefix: "customer.draft.") }

    init(defaults: UserDefaults = .standard, api: CustomerAPI? = nil) {
        self.defaults = defaults; suppliedAPI = api
        apiURL = defaults.string(forKey: "customer.api") ?? "https://api.tasksquad.ai"
        dashboardURL = defaults.string(forKey: "customer.dashboard") ?? "https://tasksquad.ai"
        firebaseAPIKey = defaults.string(forKey: "customer.firebase") ?? ""
        notifications = defaults.bool(forKey: "customer.notifications")
        configureWorkspace()
    }

    var currentTeam: CustomerRecord? { workspace.currentProject }
    var isOwner: Bool { workspace.isOwner }
    var isMaintainer: Bool { workspace.canManage }
    var isPro: Bool { workspace.isPro }
    var selectionKey: String { "\(generation):\(workspace.context):\(teamID):\(section):\(selectedID ?? ""):\(archived):\(memoryCategory):\(rollupPeriod)" }
    var selected: CustomerRecord? { detail ?? records.first { $0.id == selectedID } }
    var visibleRecords: [CustomerRecord] { workspace.visibleRecords }
    func agentName(_ id: String) -> String { workspace.agentName(id) }
    private var store: KeychainCredentialStore {
        let scope = SHA256.hash(data: Data(apiURL.utf8)).map { String(format: "%02x", $0) }.joined()
        return KeychainCredentialStore(service: "tasksquad-customer-" + scope)
    }
    private func auth() -> Authentication {
        if let authentication { return authentication }
        let value = Authentication(store: store, apiURL: apiURL, firebaseAPIKey: firebaseAPIKey)
        authentication = value; return value
    }
    func api() throws -> CustomerAPI {
        if let suppliedAPI { return suppliedAPI }
        guard let url = URL(string: apiURL), url.scheme == "https" || (url.scheme == "http" && ["localhost", "127.0.0.1", "::1"].contains(url.host ?? "")) else {
            throw ConfigurationError("Use an HTTPS API address, or HTTP on localhost for development.")
        }
        let authentication = auth()
        return CustomerAPI(baseURL: url) { [weak self] force in
            do { return try await authentication.token(forceRotation: force) }
            catch let error as HTTPError where error.isAccessRevoked {
                await self?.signOutRevoked()
                throw CredentialError.accessRevoked
            }
        }
    }
    /// The project chosen in This Mac. Until there is one: the main window's, or the first whose
    /// sandboxes the user may set up.
    var sandboxTeam: CustomerRecord? {
        let saved = sandboxTeamID ?? defaults.string(forKey: Self.sandboxTeamKey)
        return teams.first { $0.id == saved } ?? teams.first { $0.id == teamID && Self.canSetUpSandboxes($0) }
            ?? teams.first(where: Self.canSetUpSandboxes) ?? currentTeam
    }
    static func canSetUpSandboxes(_ team: CustomerRecord) -> Bool { WorkspacePolicy.canManage(role: team.text("role")) }
    /// Ignored during a setup, which keeps its project until it ends.
    func selectSandboxTeam(_ id: String) {
        guard sandboxes?.busy != true, teams.contains(where: { $0.id == id }) else { return }
        sandboxTeamID = id
        defaults.set(id, forKey: Self.sandboxTeamKey)
    }
    /// One manager for the app, so closing the window doesn't interrupt a setup. A setup in
    /// progress also outlives a project switch.
    func sandboxManager() throws -> SandboxManager {
        let api = try api(), team = sandboxTeam?.id ?? ""
        if let sandboxes, sandboxes.busy || (sandboxes.team == team && sandboxes.client.baseURL == api.baseURL) { return sandboxes }
        let manager = SandboxManager(client: api, team: team)
        sandboxes = manager
        return manager
    }
    /// Restores a saved sign-in. Runs to completion even if the view task that
    /// started it is cancelled, because it only ever runs once.
    func restore() async {
        guard !didRestore else { return }; didRestore = true
        let work = Task { @MainActor in
            guard suppliedAPI == nil else { await connect(); return }
            let store = store
            let saved = await Task.detached { try? store.readWithoutPrompt(.email) }.value
            if saved != nil { await connect() }
        }
        await work.value
    }
    func signIn() {
        guard !signingIn else { return }
        signingIn = true; error = nil
        loginTask = Task {
            defer { signingIn = false; loginTask = nil }
            do {
                guard let url = URL(string: dashboardURL), url.scheme == "https" || (url.scheme == "http" && ["localhost", "127.0.0.1"].contains(url.host ?? "")) else { throw URLError(.badURL) }
                let flow = try await LoginFlow.begin(dashboardURL: dashboardURL, secureCallback: true)
                guard NSWorkspace.shared.open(flow.browserURL) else { await flow.cancel(); throw ConfigurationError("Could not open the sign-in page.") }
                let callback = try await flow.result()
                // Clear any credentials left by a previous unsuccessful login
                // before minting for the new account; never reuse its CLI token.
                try await auth().logout()
                if !callback.firebaseAPIKey.isEmpty {
                    firebaseAPIKey = callback.firebaseAPIKey; defaults.set(firebaseAPIKey, forKey: "customer.firebase"); authentication = nil
                }
                try await auth().acceptLogin(idToken: callback.idToken, refreshToken: callback.refreshToken, email: callback.email)
                await connect()
            } catch where isCancellation(error) { }
            catch { self.error = error.localizedDescription }
        }
    }
    func cancelLogin() { loginTask?.cancel() }
    private func configureWorkspace() {
        let client = (try? api()) ?? CustomerAPI(baseURL: URL(string: "https://invalid.invalid")!) { _ in throw ConfigurationError("Use a valid API address.") }
        workspace = WorkspaceStore(api: client, preferences: defaults)
        graphs = GraphStore(workspace: workspace)
        subscriptions.removeAll()
        workspace.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(in: &subscriptions)
        detailStore.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(in: &subscriptions)
    }
    func connect() async {
        do { _ = try api() } catch { self.error = error.localizedDescription; return }
        await workspace.connect(refresh: false)
        if profile != nil { startNotificationMonitor() }
    }
    /// This window signs in as a daemon does, so revoking daemons signs it out too.
    private func signOutRevoked() {
        guard profile != nil else { return }
        Task { await signOut(); error = "Access was revoked. Sign in again." }
    }
    func signOut() async {
        notificationTask?.cancel(); notificationTask = nil
        sandboxes?.work?.cancel(); sandboxes = nil
        cancelLogin(); await loginTask?.value
        generation = UUID(); clearAccount(); drafts.clear()
        do { try await auth().logout() } catch { self.error = error.localizedDescription }
        authentication = nil
        configureWorkspace()
    }
    func saveConnection() async {
        guard profile == nil, !signingIn else { return }
        authentication = nil
        do { _ = try api() } catch { self.error = error.localizedDescription; return }
        defaults.set(apiURL, forKey: "customer.api"); defaults.set(dashboardURL, forKey: "customer.dashboard")
        defaults.set(firebaseAPIKey, forKey: "customer.firebase")
        generation = UUID(); didRestore = false; clearAccount(); configureWorkspace(); await restore()
    }
    private func clearAccount() { workspace.resetAccount(); resetSelection() }
    private func resetSelection() {
        generation = UUID(); selectedID = nil; detailStore.reset()
    }
    func refresh(loadMore: Bool = false) async {
        guard profile != nil else { return }
        let key = selectionKey
        await workspace.refresh(loadMore: loadMore)
        guard selectionKey == key, !Task.isCancelled else { return }
        await workspaceDidRefresh()
    }
    func setForeground(_ foreground: Bool) { if workspace?.foreground != foreground { workspace?.foreground = foreground } }
    /// Drives the visible window from the shared poller: workspace first, then
    /// the selected record, then inbox notifications from the same response.
    func poll() async {
        guard profile != nil else { return }
        await workspace.poll(onTick: { [weak self] in await self?.workspaceDidRefresh() }, live: { [weak self] in
            guard let self, let detail = self.detailStore.detail else { return false }
            return WorkspacePolicy.isLive(detail, section: self.section)
        })
    }
    private func workspaceDidRefresh() async {
        if section == .inbox, workspace.refreshedAt != nil { notifyTransitions(records) }
        if section == .graphs {
            graphs.select(project: teamID, graph: selectedID)
            await graphs.refresh(poll: true)
            return
        }
        if let id = selectedID { await detailStore.refresh(workspace: workspace, id: id) }
    }
    /// The visible inbox already fetches the tasks the notifier needs.
    private var inboxIsPolled: Bool { active && section == .inbox }
    @discardableResult func perform(_ operation: WorkspaceOperation) async -> JSONValue? { await workspace.perform(operation) }
    /// Sends the operation and refreshes the workspace and selection on success.
    func run(_ operation: WorkspaceOperation) async { if await perform(operation) != nil { await refresh() } }
    func openTask(_ id: String) { section = .inbox; selectedID = id }
    func openGraph(_ id: String) { section = .graphs; selectedID = id }
    func open(_ route: String) { if let url = URL(string: dashboardURL + route) { NSWorkspace.shared.open(url) } }
    func openInBrowser() {
        let route: String
        switch section {
        case .inbox, .supervisor: route = selectedID.map { "/dashboard/tasks/" + $0 } ?? "/dashboard"
        case .conveyors: route = "/dashboard/conveyor"
        case .planners: route = "/dashboard/planner" + (selectedID.map { "/" + $0 } ?? "")
        case .graphs: route = "/dashboard/graphs" + (selectedID.map { "/" + $0 } ?? "")
        case .subAgents, .commands: route = "/dashboard/skills"
        default: route = "/dashboard/" + section.resource + ([.notes, .portals].contains(section) ? (selectedID.map { "/" + $0 } ?? "") : "")
        }
        if let url = URL(string: dashboardURL + route) { NSWorkspace.shared.open(url) }
    }
    func setNotifications(_ enabled: Bool) async {
        guard Bundle.main.bundleIdentifier != nil else { error = "Notifications require the installed .app."; return }
        do {
            notifications = enabled ? try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) : false
            defaults.set(notifications, forKey: "customer.notifications")
        } catch { self.error = error.localizedDescription }
    }
    private func notifyTransitions(_ tasks: [CustomerRecord]) {
        defer { taskStatuses = Dictionary(tasks.map { ($0.id, $0.status) }, uniquingKeysWith: { _, new in new }) }
        if !didSeedNotificationStatuses { didSeedNotificationStatuses = true; return }
        guard notifications, Bundle.main.bundleIdentifier != nil else { return }
        for task in tasks where taskStatuses[task.id] != nil && taskStatuses[task.id] != task.status {
            guard ["running", "waiting_input", "done", "failed"].contains(task.status) else { continue }
            let content = UNMutableNotificationContent()
            content.title = agentName(task.text("agent_id")) + " · " + task.status.replacingOccurrences(of: "_", with: " ")
            content.body = task.title; content.sound = .default
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: task.id, content: content, trigger: nil))
        }
    }
    private func startNotificationMonitor() {
        notificationTask?.cancel()
        guard suppliedAPI == nil, profile != nil, !teamID.isEmpty else { return }
        notificationTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refreshNotificationSnapshot()
                guard let self else { return }
                do { try await Task.sleep(for: .seconds(self.workspace.pollDelay)) } catch { return }
            }
        }
    }
    private func refreshNotificationSnapshot() async {
        guard profile != nil, !teamID.isEmpty, !notificationRefreshing, !inboxIsPolled else { return }
        notificationRefreshing = true; defer { notificationRefreshing = false }
        let team = teamID
        do {
            let snapshot = try CustomerRecord(await api().request(["tasks"], query: ["team_id": team]))
            guard teamID == team, !Task.isCancelled else { return }
            notifyTransitions(snapshot.records("tasks"))
        } catch where isCancellation(error) { }
        catch { /* The view reports interactive failures; background notification polling retries. */ }
    }
    func shutdown() async { generation = UUID(); notificationTask?.cancel(); notificationTask = nil; cancelLogin(); await loginTask?.value }
}

/// Cancellation is routine (a view's `.task` restarting, the user closing the
/// browser sign-in); it must never surface as an error banner.
func isCancellation(_ error: Error) -> Bool {
    if error is CancellationError { return true }
    if let error = error as? URLError, error.code == .cancelled { return true }
    return (error as NSError).domain == NSURLErrorDomain && (error as NSError).code == NSURLErrorCancelled
}
