import Combine
import Foundation

/// The open graph's snapshot, its search, and its commands (the `refresh`/`command` logic of
/// `portal/src/pages/Graphs.tsx`). Polling is driven by the caller's shared poll loop
/// (`WorkspaceStore.poll`); this store only makes each tick cheap and correct:
/// a tick is skipped while a fetch is still running (a slow snapshot must be allowed to
/// finish, or every response would be superseded), stale responses for another graph are
/// dropped, and an unchanged snapshot is not republished, so views do not redraw.
@MainActor public final class GraphStore: ObservableObject {
    @Published public private(set) var snapshot: GraphSnapshot?
    @Published public private(set) var project = ""
    @Published public private(set) var graphID: String?
    /// Off pauses polling ("Pause refresh"); explicit refreshes still run.
    @Published public var live = true
    @Published public private(set) var updatedAt: Date?
    @Published public private(set) var loading = false
    @Published public private(set) var error: String?
    @Published public var search = "" { didSet { if oldValue != search { scheduleSearch() } } }
    @Published public private(set) var matches: GraphSearchResults?

    public let workspace: WorkspaceStore
    private var generation = UUID()
    private var inFlight = false
    private var searchTask: Task<Void, Never>?
    /// Seconds to wait after typing before searching.
    public var searchDelay: Double = 0.25

    public init(workspace: WorkspaceStore) { self.workspace = workspace }

    public var busy: Bool { workspace.busy }

    /// Opens a graph; clears everything from the previous one.
    public func select(project: String, graph: String?) {
        guard project != self.project || graph != graphID else { return }
        generation = UUID(); inFlight = false
        self.project = project; graphID = graph
        snapshot = nil; updatedAt = nil; error = nil; matches = nil; search = ""
        searchTask?.cancel()
        loading = graph != nil
    }

    /// Fetches the snapshot. `poll` ticks are skipped while paused or while another fetch is running.
    public func refresh(poll: Bool = false) async {
        guard let graph = graphID, !project.isEmpty else { return }
        if poll && (!live || inFlight) { return }
        let key = generation, team = project
        inFlight = true
        defer { if key == generation { inFlight = false; if loading { loading = false } } }
        do {
            let next = GraphSnapshot(try await workspace.api.request(WorkspaceOperation.graphsPath(project: team) + [graph]))
            guard key == generation, !Task.isCancelled else { return }
            if snapshot != next { snapshot = next }
            updatedAt = Date()
            if error != nil { error = nil }
        } catch where Self.isCancellation(error) {
        } catch {
            if key == generation { self.error = GraphKit.errorText(error) }
        }
    }

    /// Sends a graph command and reloads the snapshot; false when the server refused it.
    @discardableResult public func command(_ operation: WorkspaceOperation) async -> Bool {
        error = nil
        guard await workspace.perform(operation) != nil else {
            if let message = workspace.error { error = GraphKit.errorText(CustomerAPIError(status: 0, message: message)); workspace.error = nil }
            return false
        }
        await refresh()
        return true
    }

    /// One page of reports, newest first; `before` is the previous page's last `createdAt`.
    public func reports(before: Double? = nil, limit: Int = 20) async throws -> (reports: [GraphReport], hasMore: Bool) {
        guard let graph = graphID, !project.isEmpty else { return ([], false) }
        var query = ["limit": String(limit)]
        if let before { query["before"] = String(Int64(before)) }
        let value = try await workspace.api.request(WorkspaceOperation.graphsPath(project: project) + [graph, "reports"], query: query)
        return (value.list("reports").map(GraphReport.init), value.flag("has_more"))
    }

    private func scheduleSearch() {
        searchTask?.cancel()
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let graph = graphID, !query.isEmpty else { matches = nil; return }
        let key = generation, team = project, delay = searchDelay
        searchTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self else { return }
            do {
                let value = try await self.workspace.api.request(WorkspaceOperation.graphsPath(project: team) + [graph, "search"], query: ["q": self.search])
                guard key == self.generation, !Task.isCancelled else { return }
                self.matches = GraphSearchResults(value)
            } catch {
                if key == self.generation, !Task.isCancelled { self.matches = nil }
            }
        }
    }

    nonisolated static func isCancellation(_ error: Error) -> Bool {
        error is CancellationError || (error as? URLError)?.code == .cancelled
    }
}
