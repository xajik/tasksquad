import AppKit
import SwiftUI
import XCTest
@testable import TaskSquad
@testable import TaskSquadCore
import TaskSquadPortal
import TaskSquadPortalUI

private actor WorkspaceTransport: HTTPTransport {
    var requests: [URLRequest] = []
    var portalClosed = false
    var portalRecord: String { "{\"id\":\"item-1\",\"team_id\":\"team-1\",\"agent_id\":\"agent-1\",\"status\":\"\(portalClosed ? "done" : "pending")\",\"created_at\":1800000000000}" }
    var holdTasks = false
    var pending: CheckedContinuation<HTTPResult, Never>?
    private(set) var taskStatus = "waiting_input"
    func setTaskStatus(_ status: String) { taskStatus = status }
    private var messages: String?
    func setMessages(_ json: String) { messages = json }
    private var taskGraph: String?
    func setTaskGraph(_ json: String?) { taskGraph = json }
    var record: String {
        let task = Self.template.replacingOccurrences(of: "\"status\":\"waiting_input\"", with: "\"status\":\"\(taskStatus)\"")
        return taskGraph.map { "{\"graph\":\($0)," + task.dropFirst() } ?? task
    }
    private static let template = ###"{"id":"item-1","name":"Builder","title":"Architecture review","subject":"Review the native workspace","status":"waiting_input","role":"owner","agent_id":"agent-1","sender_id":"user-1","first_message_role":"user","first_message_type":"note-to-inbox","scheduled_at":1577836800000,"body":"## Ready for review\n\nThe native workspace shares the cloud backend.\n\n- [x] Task inbox\n- [x] Team switching\n- [ ] Release verification","content":"# Shared project knowledge\n\nKeep the customer UI independent from the local engine.","description":"Coordinate the next release","created_at":1800000000000,"tags":["native","release"],"phases":[{"phase_id":"phase-1","name":"Implementation","status":"completed","retry_count":0,"max_retries":3,"last_response":"Ready for review"}],"attachments":[],"auto_install":1,"category":"architecture"}"###
    static let stats = ###"{"range":{"from":0,"to":1},"totals":{"created":42,"started":40,"done":31,"failed":5,"cancelled":2,"in_progress":4,"scheduled":1,"grades_up":7,"grades_down":1,"success_rate":0.861,"median_completion_ms":372000},"daily":[{"date":"2026-09-24","created":4,"done":3,"failed":1},{"date":"2026-09-25","created":7,"done":6,"failed":0},{"date":"2026-09-26","created":2,"done":2,"failed":0},{"date":"2026-09-27","created":9,"done":6,"failed":2},{"date":"2026-09-28","created":8,"done":7,"failed":1},{"date":"2026-09-29","created":6,"done":4,"failed":1},{"date":"2026-09-30","created":6,"done":3,"failed":0}],"usage":{"sessions_reported":38,"active_ms":15840000,"turns":112,"input_tokens":1840000,"output_tokens":232000,"cache_read_tokens":0,"cache_write_tokens":0,"tool_calls":1284,"tool_errors":17,"models":[{"name":"claude-opus","sessions":20}]},"tools":[{"name":"Bash","count":612},{"name":"Read","count":301},{"name":"Edit","count":190},{"name":"Write","count":88},{"name":"mcp__browser__batch","count":41}],"skills":[{"name":"tsq-end-session-learning","count":24},{"name":"tsq-end-session-memory","count":21},{"name":"tsq-cli-commands","count":6}],"agents":[{"agent_id":"agent-1","name":"Builder","tasks":30,"started":29,"done":24,"failed":3,"cancelled":1,"in_progress":2,"success_rate":0.889,"median_completion_ms":301000,"grades_up":6,"grades_down":0,"sessions_reported":28,"active_ms":11000000,"turns":80,"input_tokens":1500000,"output_tokens":190000,"tool_calls":1001,"tool_errors":9},{"agent_id":"agent-2","name":"Reviewer","tasks":12,"started":11,"done":7,"failed":2,"cancelled":1,"in_progress":2,"success_rate":0.778,"median_completion_ms":544000,"grades_up":1,"grades_down":1,"sessions_reported":10,"active_ms":4840000,"turns":32,"input_tokens":340000,"output_tokens":42000,"tool_calls":283,"tool_errors":8}]}"###
    static let graph = ###"{"id":"item-1","title":"Grow trial conversions","description":"Lift weekly trial-to-paid conversion","body":"Increase weekly trial conversions to 12% over four weeks.","start_state":"Conversion is 8%.","status":"running","created_at":1800000000000,"goal_verification":"unknown","config":{"version":2,"policy":{"agents":["agent-1"],"grader":"agent-2","decomposer":"agent-1","capacity":2,"threshold":0.6,"review":true},"rule":{"op":"AND","predicates":["Weekly conversion is at least 12%","Measured over four weeks"],"scope":"Production · all trials"}},"budgets":{"attempts":6,"execution_cost":3,"recovery_reserved":1},"nodes":[{"id":"goal","kind":"goal","title":"Trial conversion 12%","description":"","body":"","state":"active","created_at":1800000000000},{"id":"m1","kind":"milestone","parent_id":"goal","title":"Onboarding friction removed","description":"","body":"","state":"active","created_at":1800000000001},{"id":"start","kind":"observed","title":"Conversion is 8%","description":"Baseline","body":"","state":"active","created_at":1800000000002},{"id":"plan","kind":"outcome","title":"Checklist shipped","description":"","body":"","state":"active","created_at":1800000000003},{"id":"result","kind":"outcome","parent_id":"plan","source_result_id":"r1","title":"Checklist live for 40% of trials","description":"","body":"","state":"active","created_at":1800000000004},{"id":"old","kind":"outcome","title":"Discount banner","description":"","body":"","state":"deactivated","reason":"Hurt margin","created_at":1800000000005}],"edges":[{"id":"act","from_id":"start","to_id":"plan","title":"Ship onboarding checklist","description":"Add a checklist","body":"","baseline":"8%","expected_score":0.72,"steps":"[\"Design\",\"Build\"]","undo_steps":"[\"Remove flag\"]","predicates":"[]","resource_versions":"{}","cost":2,"recovery_cost":1},{"id":"act2","from_id":"start","to_id":"old","title":"Try discount banner","description":"","body":"","baseline":"8%","expected_score":0.4,"steps":"[]","undo_steps":"[]","predicates":"[]","resource_versions":"{}","cost":1,"recovery_cost":1}],"assignments":[{"id":"as1","role":"execute","status":"completed","edge_id":"act","priority":1,"created_at":1800000000000},{"id":"as2","role":"grade","status":"pending","edge_id":"act","priority":0.5,"created_at":1800000000000}],"attempts":[{"id":"at1","assignment_id":"as1","agent_id":"agent-1","task_id":"item-1","status":"completed","deadline":1800003600000,"created_at":1800000000000,"completed_at":1800000600000},{"id":"at2","assignment_id":"as2","agent_id":"agent-2","task_id":"item-1","status":"completed","deadline":1800003600000,"created_at":1800000700000,"completed_at":1800000800000}],"results":[{"id":"r2","attempt_id":"at2","status":"review","raw":"{\"local_score\":0.81,\"reason\":\"Checklist reached 40% of trials with no drop in activation.\"}","parsed":"{\"local_score\":0.81,\"reason\":\"Checklist reached 40% of trials with no drop in activation.\"}","created_at":1800000800000,"output_hash":"h2"},{"id":"r1","attempt_id":"at1","status":"accepted","raw":"{}","parsed":"{\"outcome\":\"complete\"}","created_at":1800000600000,"accepted_at":1800000700000,"output_hash":"h"}],"evaluations":[{"id":1,"edge_id":"act","local_score":0.81,"goal_score":0.6,"source_result_id":"r1","evidence_id":"e1","context":""}],"resources":[{"id":"res1","title":"Funnel dashboard","description":"Weekly funnel","body":"Signups → trials → paid","visibility":"execution","version":1}],"events":[],"proposals":[],"scheduler":{"sampled_at":1800000900000,"next_selection":"highest","candidates":[{"assignment_id":"as2","weight":0.64,"local_score":0.5,"goal_score":null,"evidence_count":2,"observed_at":1800000800000}],"heap":["as2"],"serial_queue":[],"reservations":[]},"waiting":{"as2":{"code":"waiting","message":"Waiting for a grading slot","action":"review"}}}"###
    func suspendTasks() { holdTasks = true }
    func releaseTasks() { pending?.resume(returning: response("{\"tasks\":[\(record)]}")); pending = nil; holdTasks = false }
    func isWaiting() -> Bool { pending != nil }
    private func response(_ text: String) -> HTTPResult { .init(data: Data(text.utf8), status: 200) }
    func send(_ request: URLRequest) async throws -> HTTPResult {
        requests.append(request)
        let path = request.url!.path
        if path == "/portals/item-1/close", request.httpMethod == "POST" { portalClosed = true; return response(#"{"ok":true}"#) }
        if path == "/portals" { return response("{\"portals\":[\(portalRecord)]}") }
        if path == "/portals/item-1" { return response(portalRecord) }
        if request.httpMethod != "GET" { return response(#"{"ok":true,"id":"created"}"#) }
        if path == "/me" { return response(#"{"id":"user-1","email":"fixture@example.invalid","plan":"pro"}"#) }
        if path == "/teams" { return response(#"{"teams":[{"id":"team-1","name":"Product","role":"owner","memory_enabled":true},{"id":"team-2","name":"Research","role":"viewer"}]}"#) }
        if path == "/tasks", holdTasks { return await withCheckedContinuation { pending = $0 } }
        let last = path.split(separator: "/").last.map(String.init) ?? ""
        if path.hasSuffix("/graphs/item-1") { return response(Self.graph) }
        if last == "item-1" { return response(record) }
        if last == "messages", let messages { return response(messages) }
        if last == "agents" { return response(#"{"agents":[{"id":"agent-1","name":"Builder","status":"online"}]}"#) }
        if last == "kill-switch" { return response(#"{"account":false,"project":true,"agents":[{"id":"agent-1","name":"Builder","enabled":true}],"can_manage":true}"#) }
        if last == "revoke-access" { return response(#"{"daemons_revoked_at":1800000000000,"agents":[{"id":"agent-1","name":"Builder","revoked_at":null}],"can_manage":true}"#) }
        if last == "stats" { return response(Self.stats) }
        let envelope = last == "sub-agents" ? "sub_agents" : last
        if last == "notes" {
            let offset = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "offset" })?.value ?? "0"
            if offset != "0" { return response(#"{"notes":[{"id":"note-page2","title":"Second page"}],"has_more":false}"#) }
            return response("{\"notes\":[\(record)],\"has_more\":true}")
        }
        return response("{\"\(envelope)\":[\(record)]}")
    }
}

@MainActor final class CustomerWorkspaceTests: PlatformTestCase {
    private func fixture(_ transport: WorkspaceTransport = .init()) -> CustomerWorkspaceModel {
        let defaults = UserDefaults(suiteName: "ai.tasksquad.customer-tests." + UUID().uuidString)!
        let api = CustomerAPI(baseURL: URL(string: "https://fixture.invalid")!, transport: transport) { _ in "fixture-token" }
        return CustomerWorkspaceModel(defaults: defaults, api: api)
    }

    /// The project window around `model`, with a daemon model that touches no real state.
    private func window(_ model: CustomerWorkspaceModel, section: CustomerSection? = nil) -> MainWindow {
        let control = ControlPanelModel(paths: TaskSquadPaths(home: FileManager.default.temporaryDirectory.appendingPathComponent("tsq-preview-fixture")), loadSavedAccount: false)
        return MainWindow(control: control, customer: model, initialSection: section ?? model.section)
    }

    func testCustomerCanLoadEverySectionWithoutDaemonConfiguration() async throws {
        let transport = WorkspaceTransport(), model = fixture(transport)
        await model.restore()
        XCTAssertEqual(model.profile?.text("email"), "fixture@example.invalid")
        XCTAssertEqual(model.teamID, "team-1")
        for section in CustomerSection.allCases {
            model.section = section
            await model.refresh()
            XCTAssertNil(model.error, section.rawValue)
            if ![.settings, .analytics].contains(section) { XCTAssertFalse(model.records.isEmpty, section.rawValue) }
        }
        let requests = await transport.requests
        XCTAssertTrue(requests.allSatisfy { $0.value(forHTTPHeaderField: "X-TSQ-Agent") == nil })
        XCTAssertFalse(requests.contains { $0.url?.path.contains("heartbeat") == true })
        XCTAssertTrue(model.isOwner)
        model.teamID = "team-2"
        XCTAssertFalse(model.isMaintainer); XCTAssertTrue(model.records.isEmpty)
    }

    func testLateProjectResponseCannotPopulateNewProject() async throws {
        let transport = WorkspaceTransport(), model = fixture(transport)
        await model.restore(); await transport.suspendTasks()
        let refresh = Task { await model.refresh() }
        for _ in 0..<100 {
            if await transport.isWaiting() { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let waiting = await transport.isWaiting(); XCTAssertTrue(waiting)
        model.teamID = "team-2"
        await transport.releaseTasks(); await refresh.value
        XCTAssertTrue(model.records.isEmpty)
        XCTAssertNil(model.detail)
        await model.refresh()
        XCTAssertFalse(model.records.isEmpty)
    }

    func testNotesPaginationAndSelectedDetailsStayAvailable() async throws {
        let model = fixture()
        await model.restore(); model.section = .notes
        await model.refresh(); XCTAssertTrue(model.hasMore)
        await model.refresh(loadMore: true)
        XCTAssertEqual(model.records.count, 2); XCTAssertFalse(model.hasMore)
        await model.refresh()
        XCTAssertEqual(model.records.count, 2)
        model.section = .inbox; model.selectedID = "item-1"
        await model.refresh()
        XCTAssertEqual(model.detail?.id, "item-1")
        XCTAssertEqual(model.messages.count, 1)
    }

    func testInboxOriginsExcludeNoteTasksFromMineAndIgnoreHistoricalSchedule() async throws {
        let model = fixture(); await model.restore(); model.section = .inbox; await model.refresh()
        XCTAssertEqual(model.visibleRecords.map(\.id), ["item-1"])
        model.sourceFilter = "mine"
        XCTAssertTrue(model.visibleRecords.isEmpty)
        model.sourceFilter = "system"
        XCTAssertTrue(model.visibleRecords.isEmpty)
        model.sourceFilter = "from-note"
        XCTAssertEqual(model.visibleRecords.map(\.id), ["item-1"])
        model.sourceFilter = "scheduled"
        XCTAssertTrue(model.visibleRecords.isEmpty, "A historical scheduled message is not scheduled work")
    }

    func testRemoteTerminalFramesPreserveUnicodeAndResize() throws {
        let bytes = Data("café 猫\u{1b}[A\r".utf8)
        let frame = try JSONDecoder().decode(JSONValue.self, from: PortalTerminalSession.inputFrame(bytes))
        XCTAssertEqual(frame["t"]?.string, "i")
        XCTAssertEqual(Data(base64Encoded: frame["d"]!.string!), bytes)
        let resize = try JSONDecoder().decode(JSONValue.self, from: PortalTerminalSession.resizeFrame(cols: 132, rows: 40))
        XCTAssertEqual(resize["c"]?.number, 132); XCTAssertEqual(resize["r"]?.number, 40)
        let model = PortalTerminalSession(sessionID: "fixture", ticketProvider: { _ in throw URLError(.userAuthenticationRequired) },
                                          socketURLProvider: { _, _, _ in throw URLError(.userAuthenticationRequired) })
        model.disconnect(); XCTAssertFalse(model.connected)
    }

    func testPortalModelWorkflow15RunsWithRetainedHistory() async throws {
        _ = NSApplication.shared
        var randomState: UInt64 = 0x51C0_FFEE
        func next(_ upperBound: UInt64) -> UInt64 {
            randomState = randomState &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return (randomState >> 32) % upperBound
        }
        var runs: [[String: Any]] = []
        for iteration in 1...15 {
            let transport = WorkspaceTransport(), model = fixture(transport)
            let launchStart = Date()
            await model.restore()
            model.section = .portals
            await model.refresh()
            let listMilliseconds = Date().timeIntervalSince(launchStart) * 1_000
            XCTAssertFalse(model.records.isEmpty, "iteration \(iteration): Portal list loads")
            model.selectedID = "item-1"
            let openStart = Date()
            await model.refresh()
            XCTAssertEqual(model.detail?.id, "item-1", "iteration \(iteration): Portal detail opens")
            let openMilliseconds = Date().timeIntervalSince(openStart) * 1_000
            if iteration == 1 {
                try render(window(model), name: "portal-native-detail", appearance: .aqua)
            }
            var trace: [String] = []
            for _ in 0..<5 {
                switch next(3) {
                case 0:
                    trace.append("refresh-list")
                    model.selectedID = nil
                    await model.refresh()
                    XCTAssertFalse(model.records.isEmpty)
                case 1:
                    trace.append("cancel-selection")
                    model.selectedID = nil
                    XCTAssertNil(model.selectedID)
                default:
                    trace.append("back-reopen")
                    model.selectedID = nil
                    model.selectedID = "item-1"
                    await model.refresh()
                    XCTAssertEqual(model.detail?.id, "item-1")
                }
            }
            let closeStart = Date()
            await model.run(.closePortal("item-1"))
            let closeMilliseconds = Date().timeIntervalSince(closeStart) * 1_000
            XCTAssertNil(model.error, "iteration \(iteration): close request succeeds")
            XCTAssertEqual(model.records.first?.status, "done", "Closed Portals remain as completed history")
            let requests = await transport.requests
            XCTAssertTrue(requests.contains { $0.url?.path == "/portals/item-1/close" }, "iteration \(iteration): close endpoint called")
            trace.append("confirmed-close")
            runs.append(["iteration": iteration, "listMilliseconds": listMilliseconds,
                         "openMilliseconds": openMilliseconds, "closeMilliseconds": closeMilliseconds,
                         "actionTrace": trace])
        }
        let data = try JSONSerialization.data(withJSONObject: runs, options: [.prettyPrinted, .sortedKeys])
        if let directory = ProcessInfo.processInfo.environment["TSQ_UI_ARTIFACTS"] {
            try data.write(to: URL(fileURLWithPath: directory).appendingPathComponent("portal-monkey-metrics.json"))
        }
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
        attachment.name = "macOS Portal model fixture · 15 iterations"
        attachment.lifetime = .keepAlways
        add(attachment)
        func average(_ key: String) -> Double {
            runs.compactMap { ($0[key] as? NSNumber)?.doubleValue }.reduce(0, +) / Double(runs.count)
        }
        print(String(format: "PORTAL_MAC_MODEL_METRICS iterations=15 seed=0x51C0FFEE averageListMs=%.2f averageOpenMs=%.2f averageCloseMs=%.2f", average("listMilliseconds"), average("openMilliseconds"), average("closeMilliseconds")))
    }

    func testNativeCustomerScreensRenderInLightAndDark() async throws {
        _ = NSApplication.shared
        let model = fixture(); await model.restore()
        for section in [CustomerSection.inbox, .notes, .planners, .skills, .memory, .settings] {
            model.section = section; model.selectedID = section == .settings ? nil : "item-1"
            await model.refresh()
            try render(window(model), name: "customer-" + section.resource, appearance: .aqua)
        }
        model.section = .inbox; model.selectedID = "item-1"; await model.refresh()
        try render(window(model), name: "customer-inbox-dark", appearance: .darkAqua)
        let switches = KillSwitch(try await model.workspace.api.request(KillSwitch.path(project: "team-1")))
        try render(KillSwitchView(model: model.workspace, state: switches), name: "customer-kill-switch", appearance: .aqua, size: NSSize(width: 700, height: 760))
        let access = AccessStatus(try await model.workspace.api.request(AccessStatus.path(project: "team-1")))
        try render(RevokeAccessView(model: model.workspace, signsOutThisApp: true, status: access), name: "customer-revoke-access", appearance: .aqua, size: NSSize(width: 700, height: 760))
        let request = CustomerEditorRequest(title: "New Task", fields: CustomerField.fields(for: .inbox), attachments: true) { _, _ in false }
        try render(CustomerEditor(model: model, request: request), name: "customer-compose", appearance: .aqua)
        let working = VStack(spacing: 12) {
            CustomerLiveStatusBubble(agentName: "Builder", text: "Editing CustomerTaskDetail.swift")
            CustomerLiveStatusBubble(agentName: "Builder", text: "")
            CustomerLiveStatusBubble(agentName: "Builder", text: String(repeating: "Running a very long command description ", count: 6))
        }.padding(20).frame(width: 640)
        try render(working, name: "customer-live-status", appearance: .aqua, size: NSSize(width: 640, height: 260))
        try render(working, name: "customer-live-status-dark", appearance: .darkAqua, size: NSSize(width: 640, height: 260))
        model.section = .graphs; model.selectedID = "item-1"; await model.refresh()
        try await until { model.graphs.snapshot != nil }
        try render(window(model), name: "customer-graph", appearance: .aqua, settle: 0.4, size: NSSize(width: 1500, height: 1000))
        try render(window(model), name: "customer-graph-dark", appearance: .darkAqua, settle: 0.4, size: NSSize(width: 1500, height: 1000))
        let graph = try XCTUnwrap(model.graphs.snapshot), ui = WorkspaceUI(model: model), now = 1_800_001_000_000.0
        let panels: [(String, AnyView)] = [
            ("candidates", AnyView(GraphCandidatesPanel(graph: graph, inspect: { _ in }, openTask: { _ in }))),
            ("goals", AnyView(GraphGoalsPanel(model: model, graph: graph, observations: graph.observedResultIDs, now: now, inspect: { _ in }))),
            ("stale", AnyView(GraphStalePanel(graph: graph, now: now, openTask: { _ in }))),
            ("statistics", AnyView(GraphStatisticsPanel(model: model, graphs: model.graphs, graph: graph, since: 0, now: now))),
            ("work", AnyView(CustomerGraphWork(model: model, ui: ui, graphs: model.graphs, graph: graph, activity: false, since: 0))),
        ]
        XCTAssertEqual(graph.results.filter { $0.status == "review" }.map(\.attemptID), ["at2"], "results: \(graph.results.map(\.id))")
        XCTAssertEqual(graph.attempts.map(\.taskID), ["item-1", "item-1"])
        let context = try XCTUnwrap(GraphInboxContext(.object(["graph_id": .string("item-1"), "team_id": .string("team-1"), "assignment_id": .string("as2"), "role": .string("grade"), "status": .string("review"), "can_reply": .bool(false), "can_manage": .bool(true), "latest": .bool(true)])))
        try render(CustomerGraphInbox(model: model, taskID: "item-1", context: context, graph: graph).padding(16).frame(width: 760), name: "customer-graph-inbox", appearance: .aqua, settle: 1.5, size: NSSize(width: 800, height: 520))
        for (name, panel) in panels {
            try render(ScrollView { panel.padding(16) }, name: "customer-graph-" + name, appearance: .aqua, size: NSSize(width: 1200, height: 900))
        }
    }

    func testEveryLucideIconAndBrandImageLoadsAsTemplate() {
        _ = NSApplication.shared
        for icon in LucideIcon.allCases {
            XCTAssertTrue(icon.image.isValid, icon.rawValue)
            XCTAssertTrue(icon.image.representations.contains { $0.pixelsWide != 0 || $0.size.width > 0 }, icon.rawValue)
            XCTAssertTrue(icon.image.isTemplate, icon.rawValue)
        }
        XCTAssertEqual(LucideIcon.load("Brand/logo", template: false).size.width, 512)
        XCTAssertTrue(BrandImage.tray.isTemplate)
    }

    func testCancellationNeverSurfacesAsAnError() {
        XCTAssertTrue(isCancellation(CancellationError()))
        XCTAssertTrue(isCancellation(URLError(.cancelled)))
        XCTAssertFalse(isCancellation(URLError(.timedOut)))
    }

    func testMainWindowListsOnlyProjectSectionsAndCoversEveryWebPage() {
        let shown = Set(MainWindow.sections), library: Set<CustomerSection> = [.subAgents, .commands]
        XCTAssertEqual(shown.union(library), Set(CustomerSection.allCases))
        XCTAssertEqual(MainWindow.sections.first, .inbox)
        // The first nine destinations are reachable with ⌘1…⌘9.
        XCTAssertEqual(MainWindow.sections.prefix(9).compactMap(\.shortcutDigit), Array(1...9))
    }

    func testFailedTaskDisablesReplyAndErrorToastRenders() async throws {
        _ = NSApplication.shared
        let transport = WorkspaceTransport(), model = fixture(transport)
        await model.restore()
        model.section = .inbox; model.selectedID = "item-1"; await model.refresh()
        let ui = WorkspaceUI(model: model)
        XCTAssertTrue(ui.canReply)
        await transport.setTaskStatus("failed"); await model.refresh()
        XCTAssertEqual(model.selected?.status, "failed")
        XCTAssertFalse(ui.canReply)
        model.drafts.save(["body": .string("Unsent reply")], scope: model.workspace.draftScope("reply.item-1"))
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            model.error = CustomerAPIError(status: 403, message: "task_closed").localizedDescription
            try render(window(model), name: "task-failed-error-" + name, appearance: appearance, settle: 0.6)
        }
        model.drafts.remove(model.workspace.draftScope("reply.item-1"))
    }

    func testDoneTaskRendersSupervisorCards() async throws {
        _ = NSApplication.shared
        let transport = WorkspaceTransport(), model = fixture(transport)
        await transport.setTaskStatus("done")
        await transport.setMessages(###"{"messages":[{"id":"m1","role":"agent","body":"All seven reels are imported.","created_at":1800000000000,"attachments":[]},{"id":"m2","role":"supervisor","type":"report","body":"[Supervisor] Rate limit menu was open, sent 2 to stop gracefully\nStatus: resolved\nFound: usage limit prompt\nAction: sent 2","created_at":1800000001000,"attachments":[{"id":"a1","filename":"supervisor-snapshot.png","mime_type":"image/png","size":10}]},{"id":"m3","role":"supervisor","type":"report","body":"Raw supervisor output","created_at":1800000002000,"attachments":[]}]}"###)
        await model.restore()
        model.section = .inbox; model.selectedID = "item-1"; await model.refresh()
        XCTAssertEqual(model.messages.count, 3)
        XCTAssertFalse(WorkspaceUI(model: model).canReply)
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            try render(window(model), name: "task-supervisor-" + name, appearance: appearance, settle: 0.6)
            let detail = CustomerTaskDetail(model: model, ui: WorkspaceUI(model: model), record: try XCTUnwrap(model.selected), supervisorOnly: true)
            try render(detail, name: "supervisor-reports-" + name, appearance: appearance, settle: 0.6, size: NSSize(width: 800, height: 600))
            // Folded cards on their own: offscreen, a scroll view under the glass reply bar draws blank.
            let cards = VStack { ForEach(model.messages.filter { $0.text("role") == "supervisor" }) { SupervisorMessageCard(message: $0) { EmptyView() } } }.padding(40)
            try render(cards, name: "supervisor-folded-" + name, appearance: appearance, size: NSSize(width: 800, height: 240))
        }
    }

    /// The Supervisor section shows reports only; its thread button leads to the reply field.
    func testSupervisorItemOpensThreadThatTakesReply() async throws {
        _ = NSApplication.shared
        let graph = #"{"graph_id":"graph-1","team_id":"team-1","assignment_id":"a1","role":"merge","status":"running","can_reply":false,"can_manage":true,"latest":true}"#
        for (kind, context) in [("task", nil), ("graph", graph)] {
            let transport = WorkspaceTransport(), model = fixture(transport), ui = WorkspaceUI(model: model)
            await transport.setTaskGraph(context)
            await transport.setMessages(#"{"messages":[]}"#)
            await model.restore()
            model.section = .supervisor; model.selectedID = "item-1"; await model.refresh()
            let record = try XCTUnwrap(model.selected)
            XCTAssertEqual(record.value["graph"]?.object != nil, context != nil)
            XCTAssertFalse(ui.canReply)
            for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                let detail = CustomerTaskDetail(model: model, ui: ui, record: record, supervisorOnly: true)
                try render(detail, name: "supervisor-thread-\(kind)-" + name, appearance: appearance, settle: 0.6, size: NSSize(width: 800, height: 600))
            }
            model.openTask(record.id); await model.refresh()
            XCTAssertEqual(model.section, .inbox)
            XCTAssertEqual(model.selectedID, "item-1")
            XCTAssertTrue(ui.canReply, kind)
        }
    }

    /// This Mac has its own project choice for sandboxes, apart from the main window's.
    func testSandboxProjectIsChosenApartFromTheMainWindow() async throws {
        let model = fixture(); await model.restore()
        XCTAssertEqual(model.sandboxTeam?.id, "team-1")
        model.selectSandboxTeam("team-2")
        XCTAssertEqual(model.teamID, "team-1")
        XCTAssertEqual(try model.sandboxManager().team, "team-2")
        XCTAssertFalse(CustomerWorkspaceModel.canSetUpSandboxes(try XCTUnwrap(model.sandboxTeam)))
        model.selectSandboxTeam("team-1"); model.teamID = "team-2"
        let manager = try model.sandboxManager()
        XCTAssertEqual(manager.team, "team-1")
        model.selectSandboxTeam("missing")
        XCTAssertEqual(model.sandboxTeam?.id, "team-1")
        // A setup in progress keeps its project.
        manager.work = Task {}
        model.selectSandboxTeam("team-2")
        XCTAssertEqual(model.sandboxTeam?.id, "team-1")
        XCTAssertTrue(try model.sandboxManager() === manager)
        manager.work = nil
    }

    func testMainWindowRendersSignedInAndSignedOut() async throws {
        _ = NSApplication.shared
        let control = ControlPanelModel(paths: TaskSquadPaths(home: FileManager.default.temporaryDirectory.appendingPathComponent("tsq-preview-fixture")), loadSavedAccount: false)
        control.configuration = try DaemonConfiguration.parse("""
        [[agents]]
        id = 'builder'
        name = 'Builder'
        command = 'claude'
        work_dir = '/tmp/tasksquad'
        """)
        control.selectedAgentID = "builder"
        let signedOut = CustomerWorkspaceModel(defaults: UserDefaults(suiteName: "ai.tasksquad.window-tests." + UUID().uuidString)!)
        try render(MainWindow(control: control, customer: signedOut, initialSection: .inbox), name: "window-signed-out", appearance: .aqua)
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            try render(ThisMacWindow(control: control, customer: signedOut, initialSection: .agents), name: "this-mac-agents-" + name, appearance: appearance)
            try render(ThisMacWindow(control: control, customer: signedOut, initialSection: .tools), name: "this-mac-tools-" + name, appearance: appearance)
        }
        let model = fixture(); await model.restore()
        try render(ThisMacWindow(control: control, customer: model, initialSection: .sandboxes), name: "this-mac-sandboxes", appearance: .aqua, settle: 1)
        model.section = .inbox; model.selectedID = "item-1"; await model.refresh()
        try render(MainWindow(control: control, customer: model, initialSection: .inbox), name: "window-inbox-light", appearance: .aqua)
        try render(MainWindow(control: control, customer: model, initialSection: .inbox), name: "window-inbox-dark", appearance: .darkAqua)
        try render(SettingsView(control: control, customer: model), name: "settings-general", appearance: .aqua, size: NSSize(width: 520, height: 420))
        model.section = .analytics; await model.refresh()
        XCTAssertNil(model.error)
        let stats = CustomerRecord(try await model.api().request(["teams", model.teamID, "stats"]))
        XCTAssertEqual(stats.records("agents").count, 2)
        try render(CustomerAnalytics(model: model, initialStats: stats), name: "analytics-light", appearance: .aqua, settle: 0.3)
        try render(CustomerAnalytics(model: model, initialStats: stats), name: "analytics-dark", appearance: .darkAqua, settle: 0.3)
    }

    /// Renders in a titled window so the toolbar, title bar and sidebar material
    /// are part of the image, as they are in the running app.
    /// Offscreen images drop the sidebar's vibrant text, so the system lists are
    /// checked through their tables: sidebar (every destination plus group
    /// headers) and the record list.
    func testProjectWindowUsesSystemListsForSidebarAndRecords() async throws {
        _ = NSApplication.shared
        let model = fixture(); await model.restore()
        model.section = .inbox; model.selectedID = "item-1"; await model.refresh()
        let rows = try tableRowCounts(window(model))
        XCTAssertEqual(rows.count, 2, "sidebar and record list are both system lists: \(rows)")
        XCTAssertEqual(rows.last, MainWindow.sections.count + CustomerSection.groups.count, "sidebar shows every destination under its group")
        XCTAssertEqual(rows.first, 1, "record list shows the fixture task")
    }

    /// Polling that finds nothing new must not redraw the window. Every redraw
    /// rebuilds the toolbar, which showed as it flickering every poll.
    func testRefreshingUnchangedDataDoesNotRedrawTheWindow() async throws {
        let model = fixture(); await model.restore()
        model.section = .inbox; model.selectedID = "item-1"
        await model.refresh(); await model.refresh()
        var redraws = 0
        let subscription = model.objectWillChange.sink { redraws += 1 }
        for _ in 0..<5 { await model.refresh() }
        subscription.cancel()
        XCTAssertEqual(redraws, 0, "five identical refreshes redrew the window \(redraws) times")
    }

    /// The daemon pill observes the control model, which re-reads the engine twice
    /// a second. Unchanged snapshots must not republish, or the pill blinks.
    func testUnchangedDaemonSnapshotsDoNotRedrawThePill() {
        let control = ControlPanelModel(paths: TaskSquadPaths(home: FileManager.default.temporaryDirectory.appendingPathComponent("tsq-preview-fixture")), loadSavedAccount: false)
        control.applyNativeSnapshots([])
        var redraws = 0
        let subscription = control.objectWillChange.sink { redraws += 1 }
        for _ in 0..<5 { control.applyNativeSnapshots([]) }
        subscription.cancel()
        XCTAssertEqual(redraws, 0, "identical snapshots redrew the toolbar \(redraws) times")
    }

    /// The window restores a saved session by itself when it appears, with no
    /// help from the caller: this is what happens when the installed app launches.
    func testWindowRestoresTheSavedSessionOnItsOwn() async throws {
        _ = NSApplication.shared
        let model = fixture()
        XCTAssertNil(model.profile)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 820), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        let view = NSHostingView(rootView: self.window(model))
        window.contentView = view; defer { window.contentView = nil }
        window.orderFront(nil)
        for _ in 0..<60 where model.profile == nil { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertNotNil(model.profile, "the window never restored the session")
        for _ in 0..<60 where model.records.isEmpty { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertFalse(model.records.isEmpty, "the inbox never loaded")
        XCTAssertEqual(model.teamID, "team-1")
    }

    private func tableRowCounts<V: View>(_ value: V) throws -> [Int] {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 820), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        let view = NSHostingView(rootView: value)
        window.contentView = view; defer { window.contentView = nil }
        view.layoutSubtreeIfNeeded(); RunLoop.current.run(until: Date().addingTimeInterval(0.3)); view.layoutSubtreeIfNeeded()
        func tables(_ view: NSView) -> [NSTableView] { (view as? NSTableView).map { [$0] } ?? view.subviews.flatMap(tables) }
        return tables(try XCTUnwrap(window.contentView?.superview)).map(\.numberOfRows).sorted()
    }

    private func until(_ condition: () -> Bool) async throws {
        let end = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition(), ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(30)) }
        XCTAssertTrue(condition(), "UI model did not reach expected state")
    }
    private func render<V: View>(_ value: V, name: String, appearance: NSAppearance.Name, settle: TimeInterval = 0.15, size: NSSize = NSSize(width: 1200, height: 820)) throws {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: appearance)
        window.toolbarStyle = .unified
        let view = NSHostingView(rootView: value)
        window.contentView = view; defer { window.contentView = nil }
        window.setContentSize(size)
        view.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(settle))
        view.layoutSubtreeIfNeeded()
        let frame = try XCTUnwrap(view.superview ?? view)
        let bitmap = try XCTUnwrap(frame.bitmapImageRepForCachingDisplay(in: frame.bounds))
        frame.cacheDisplay(in: frame.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        XCTAssertGreaterThan(png.count, 5000)
        if let directory = ProcessInfo.processInfo.environment["TSQ_UI_ARTIFACTS"] {
            try png.write(to: URL(fileURLWithPath: directory).appendingPathComponent(name + ".png"))
        }
    }
}
