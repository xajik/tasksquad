import Combine
import XCTest
@testable import TaskSquadPortal

private actor GraphTransport: HTTPTransport {
    var snapshots = 0, commands = 0, searches = 0
    var delay: Duration = .zero
    var status = "running"
    var failCommand = false
    func set(delay: Duration) { self.delay = delay }
    func set(status: String) { self.status = status }
    func refuseCommands() { failCommand = true }
    func counts() -> (snapshots: Int, commands: Int, searches: Int) { (snapshots, commands, searches) }
    func send(_ request: URLRequest) async throws -> HTTPResult {
        let path = request.url!.path
        if request.httpMethod == "POST" {
            commands += 1
            if failCommand { return HTTPResult(data: Data(#"{"error":"graph_dispatch_disabled"}"#.utf8), status: 409) }
            return HTTPResult(data: Data(#"{"ok":true}"#.utf8), status: 200)
        }
        if path.hasSuffix("/search") {
            searches += 1
            return HTTPResult(data: Data(#"{"nodes":[{"id":"n","title":"Found"}],"edges":[],"resources":[]}"#.utf8), status: 200)
        }
        snapshots += 1
        try await Task.sleep(for: delay)
        let id = path.split(separator: "/").last!
        return HTTPResult(data: Data(#"{"id":"\#(id)","title":"Graph \#(id)","status":"\#(status)","nodes":[],"edges":[]}"#.utf8), status: 200)
    }
}

final class GraphStoreTests: XCTestCase {
    @MainActor private func store(_ transport: GraphTransport) -> GraphStore {
        let workspace = WorkspaceStore(api: CustomerAPI(baseURL: URL(string: "https://example.test")!, transport: transport) { _ in "token" })
        workspace.projectID = "p"
        return GraphStore(workspace: workspace)
    }

    @MainActor func testUnchangedPollDoesNotPublish() async {
        let transport = GraphTransport(), graphs = store(transport)
        graphs.select(project: "p", graph: "g")
        await graphs.refresh()
        XCTAssertEqual(graphs.snapshot?.title, "Graph g")
        var snapshotChanges = 0
        let watch = graphs.$snapshot.dropFirst().sink { _ in snapshotChanges += 1 }
        await graphs.refresh(poll: true)
        XCTAssertEqual(snapshotChanges, 0, "An identical snapshot must not redraw the dashboard")
        await transport.set(status: "paused")
        await graphs.refresh(poll: true)
        XCTAssertEqual(snapshotChanges, 1)
        XCTAssertEqual(graphs.snapshot?.status, "paused")
        watch.cancel()
    }

    @MainActor func testPollSkipsWhilePausedOrInFlight() async throws {
        let transport = GraphTransport(), graphs = store(transport)
        graphs.select(project: "p", graph: "g")
        graphs.live = false
        await graphs.refresh(poll: true)
        var counts = await transport.counts()
        XCTAssertEqual(counts.snapshots, 0)
        graphs.live = true
        await transport.set(delay: .milliseconds(80))
        let slow = Task { await graphs.refresh(poll: true) }
        try await Task.sleep(for: .milliseconds(10))
        await graphs.refresh(poll: true)
        await slow.value
        counts = await transport.counts()
        XCTAssertEqual(counts.snapshots, 1, "A tick must not supersede a slow snapshot")
        XCTAssertNotNil(graphs.snapshot)
    }

    @MainActor func testSwitchingGraphDropsLateResponse() async throws {
        let transport = GraphTransport(), graphs = store(transport)
        await transport.set(delay: .milliseconds(60))
        graphs.select(project: "p", graph: "old")
        let late = Task { await graphs.refresh() }
        try await Task.sleep(for: .milliseconds(10))
        graphs.select(project: "p", graph: "new")
        await graphs.refresh(); await late.value
        XCTAssertEqual(graphs.snapshot?.id, "new")
    }

    @MainActor func testCommandRefreshesAndReportsRefusal() async {
        let transport = GraphTransport(), graphs = store(transport)
        graphs.select(project: "p", graph: "g")
        let ok = await graphs.command(.runGraph(project: "p", graph: "g"))
        XCTAssertTrue(ok)
        var counts = await transport.counts()
        XCTAssertEqual(counts.snapshots, 1)
        await transport.refuseCommands()
        let refused = await graphs.command(.pauseGraph(project: "p", graph: "g"))
        XCTAssertFalse(refused)
        XCTAssertEqual(graphs.error, "Graph is not enabled for this workspace.")
        XCTAssertNil(graphs.workspace.error, "Graph errors show on the graph, not as a second banner")
        counts = await transport.counts()
        XCTAssertEqual(counts.commands, 2)
    }

    @MainActor func testSearchIsDebounced() async throws {
        let transport = GraphTransport(), graphs = store(transport)
        graphs.searchDelay = 0.05
        graphs.select(project: "p", graph: "g")
        graphs.search = "f"; graphs.search = "fo"; graphs.search = "found"
        try await Task.sleep(for: .milliseconds(200))
        let counts = await transport.counts()
        XCTAssertEqual(counts.searches, 1)
        XCTAssertEqual(graphs.matches?.nodes.first?.title, "Found")
        graphs.search = ""
        XCTAssertNil(graphs.matches)
    }
}
