import XCTest
@testable import TaskSquadPortal

private actor PollingTransport: HTTPTransport {
    var agentLists = 0, taskLists = 0
    var taskStatus = "done"
    func counts() -> (agents: Int, tasks: Int) { (agentLists, taskLists) }
    func setStatus(_ status: String) { taskStatus = status }
    func send(_ request: URLRequest) async throws -> HTTPResult {
        let path = request.url!.path
        var body = "{}"
        if path.hasSuffix("/agents") { agentLists += 1; body = "{\"agents\":[{\"id\":\"a\",\"name\":\"A\",\"status\":\"active\"}]}" }
        else if path == "/tasks" { taskLists += 1; body = "{\"tasks\":[{\"id\":\"t\",\"subject\":\"T\",\"status\":\"\(taskStatus)\"}]}" }
        else if path == "/me" { body = "{\"id\":\"u\",\"plan\":\"pro\"}" }
        return HTTPResult(data: Data(body.utf8), status: 200)
    }
}

final class WorkspacePollingTests: XCTestCase {
    func testPollDelayBacksOffWhenQuietAndInBackground() {
        XCTAssertEqual(WorkspacePolicy.pollDelay(isPro: true, idle: 5, foreground: true), 2)
        XCTAssertEqual(WorkspacePolicy.pollDelay(isPro: false, idle: 5, foreground: true), 5)
        XCTAssertEqual(WorkspacePolicy.pollDelay(isPro: true, idle: 60, foreground: true), 10)
        XCTAssertEqual(WorkspacePolicy.pollDelay(isPro: true, idle: 600, foreground: true), 30)
        XCTAssertEqual(WorkspacePolicy.pollDelay(isPro: true, idle: 0, foreground: false), 20)
    }

    func testLiveWorkIsOnlyUnfinishedTasks() {
        let running = CustomerRecord(.object(["id": .string("t"), "status": .string("running")]))
        let done = CustomerRecord(.object(["id": .string("t"), "status": .string("done")]))
        XCTAssertTrue(WorkspacePolicy.isLive(running, section: .inbox))
        XCTAssertFalse(WorkspacePolicy.isLive(done, section: .inbox))
        XCTAssertFalse(WorkspacePolicy.isLive(running, section: .notes))
    }

    @MainActor func testPollTicksReuseAgentsButExplicitRefreshFetchesThem() async {
        let transport = PollingTransport()
        let store = WorkspaceStore(api: CustomerAPI(baseURL: URL(string: "https://example.test")!, transport: transport) { _ in "token" })
        store.projectID = "p"
        await store.refresh()
        await store.refresh(coalesce: true)
        await store.refresh(coalesce: true)
        var counts = await transport.counts()
        XCTAssertEqual(counts.tasks, 3)
        XCTAssertEqual(counts.agents, 1, "Poll ticks within 30 s keep the agents they have")
        await store.refresh()
        counts = await transport.counts()
        XCTAssertEqual(counts.agents, 2, "A user refresh always reloads agents")
    }

    @MainActor func testReturningToForegroundEndsTheBackgroundWait() async throws {
        let transport = PollingTransport()
        let store = WorkspaceStore(api: CustomerAPI(baseURL: URL(string: "https://example.test")!, transport: transport) { _ in "token" })
        store.projectID = "p"
        store.foreground = false
        let poller = Task { await store.poll() }
        defer { poller.cancel() }
        try await Task.sleep(for: .milliseconds(400))
        let before = await transport.counts().tasks
        XCTAssertEqual(before, 1, "In the background the next tick is 20 s away")
        store.foreground = true
        try await Task.sleep(for: .milliseconds(700))
        let after = await transport.counts().tasks
        XCTAssertEqual(after, 2, "Coming to the front polls at once")
    }
}
