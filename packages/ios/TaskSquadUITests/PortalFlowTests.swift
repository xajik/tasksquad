import XCTest
import CryptoKit

/// Native journeys through production views, HTTP and WebSocket code.
/// The fixture is loopback and stateful, not an in-app demo or a live daemon.
@MainActor final class PortalFlowTests: XCTestCase {
    private let app = XCUIApplication()
    private let base = URL(string: "http://127.0.0.1:18743")!
    private func control(_ route: String, body: [String: Any]? = nil) async throws -> [String: Any] {
        var req = URLRequest(url: base.appendingPathComponent("__test/" + route))
        if let body { req.httpMethod = "POST"; req.setValue("application/json", forHTTPHeaderField: "Content-Type"); req.httpBody = try JSONSerialization.data(withJSONObject: body) }
        let (data, _) = try await URLSession.shared.data(for: req)
        return try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
    }
    private static let tabs = ["Inbox", "Notes", "Portals", "Agents"]
    /// iPhone shows a tab bar; iPad shows the sidebar instead. Width, not the
    /// tab bar, decides: record screens hide the tab bar.
    private var compact: Bool { app.tabBars.firstMatch.exists }
    private func waitForWorkspace(timeout: TimeInterval = 10) {
        XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: timeout) || app.buttons["switch-project"].waitForExistence(timeout: 2), "Workspace did not appear")
    }
    private func launch(project: Bool = true) async throws {
        XCUIDevice.shared.orientation = .portrait // A failed landscape test must not affect the next one.
        _ = try await control("reset")
        app.launchArguments = ["--ui-test-api", base.absoluteString, "--ui-test-reset-drafts", "--ui-test-appearance", "light"]
        app.launch()
        waitForWorkspace()
        if project { chooseProject("Test workspace") }
    }
    /// Opens a destination by its `nav-…` identifier: a tab, a row under More, or a sidebar row.
    private func navigate(_ identifier: String) {
        let name = String(identifier.dropFirst(4))
        if compact {
            if Self.tabs.contains(name) { app.tabBars.buttons[name].tap(); return }
            app.tabBars.buttons["More"].tap()
            let item = app.buttons[identifier]
            // More keeps its last screen; step back to the list of destinations.
            for _ in 0..<3 where !item.exists { if app.navigationBars.buttons.element(boundBy: 0).exists { back() } }
            XCTAssertTrue(item.waitForExistence(timeout: 5), identifier)
            for _ in 0..<4 where !item.isHittable { app.swipeUp() }
            item.tap()
        } else {
            // In portrait the system keeps the sidebar behind its toggle, as an
            // overlay; open it for the tap and close it again afterwards.
            let toggle = app.buttons.matching(NSPredicate(format: "identifier == 'ToggleSidebar' OR label CONTAINS[c] 'sidebar'")).firstMatch
            var opened = false
            if !app.descendants(matching: .any)[identifier].firstMatch.waitForExistence(timeout: 2), toggle.waitForExistence(timeout: 3) { toggle.tap(); opened = true }
            // Lower sections can be offscreen in the unfolded Duo sidebar.
            let target = app.descendants(matching: .any)[identifier].firstMatch
            if !target.waitForExistence(timeout: 2) {
                let sidebar = app.collectionViews["Sidebar"]
                for _ in 0..<3 where sidebar.exists && !target.exists { sidebar.swipeUp() }
            }
            let item = element(identifier)
            XCTAssertTrue(item.exists, identifier); item.tap()
            if opened, !["nav-projects", "nav-account"].contains(identifier), app.descendants(matching: .any)[identifier].firstMatch.exists, toggle.exists, toggle.isHittable { toggle.tap() }
        }
    }
    /// Taps an item in an open menu. A slow simulator can drop a tap while the
    /// menu is still opening, so tap again, but only while the menu is open.
    private func pick(_ item: XCUIElement) {
        XCTAssertTrue(item.waitForExistence(timeout: 5)); item.tap()
        for _ in 0..<2 where !item.waitForNonExistence(timeout: 3) { if item.isHittable { item.tap() } }
        XCTAssertFalse(item.exists, "Menu stayed open")
    }
    private func chooseProject(_ name: String) {
        let menu = app.buttons["switch-project"]
        let usesMenu = menu.waitForExistence(timeout: 5)
        if usesMenu { menu.tap() } else { navigate("nav-projects") }
        let project = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'project-' AND label CONTAINS %@", name)).firstMatch
        guard usesMenu else { XCTAssertTrue(project.waitForExistence(timeout: 5)); project.tap(); return }
        pick(project)
        let switched = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "Project: " + name), object: menu)
        XCTAssertEqual(XCTWaiter.wait(for: [switched], timeout: 5), .completed, "Project did not switch to \(name)")
    }
    private func section(_ name: String) {
        let library = ["Skills", "Sub-agents", "Commands"].contains(name)
        navigate("nav-" + (library ? "Skills" : name))
        if library {
            let picker = app.segmentedControls["library-selector"]
            XCTAssertTrue(picker.waitForExistence(timeout: 5)); picker.buttons[name].tap()
        }
        let title = library ? "Library" : ["Settings": "Project Settings", "Conveyors": "Conveyor", "Planners": "Planner"][name] ?? name
        XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 5), title)
    }
    /// A list row. iPhone rows are links (buttons); iPad rows are selectable cells.
    private func record(_ id: String) -> XCUIElement { element("record-" + id) }
    /// The first hittable element with this identifier, of any type.
    private func element(_ identifier: String) -> XCUIElement {
        let matches = app.descendants(matching: .any).matching(identifier: identifier)
        _ = matches.firstMatch.waitForExistence(timeout: 5)
        for index in 0..<min(matches.count, 6) where matches.element(boundBy: index).isHittable { return matches.element(boundBy: index) }
        return matches.firstMatch
    }
    private func create() { let button = app.buttons["create-item"]; XCTAssertTrue(button.waitForExistence(timeout: 5)); XCTAssertTrue(button.isHittable); button.tap() }
    private func attachImage() { app.buttons["attach-images"].tap(); pick(app.buttons["Attach test image"]) }
    private func agent() {
        let field = app.buttons["field-agent_id"]
        XCTAssertTrue(field.waitForExistence(timeout: 5)); field.tap()
        pick(app.buttons["Fixture Agent"])
        // Wait for the menu to close and the choice to show before moving on.
        let chosen = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS 'Fixture Agent' OR value CONTAINS 'Fixture Agent'"), object: field)
        _ = XCTWaiter.wait(for: [chosen], timeout: 3)
    }
    private func type(_ id: String, _ text: String) { let field = app.descendants(matching: .any)["field-"+id].firstMatch; XCTAssertTrue(field.waitForExistence(timeout: 5)); field.tap(); field.typeText(text); if app.buttons["Done editing"].exists { app.buttons["Done editing"].tap() } }
    private func back() {
        let back = app.descendants(matching: .any).matching(identifier: "BackButton").firstMatch
        (back.exists ? back : app.navigationBars.buttons.element(boundBy: 0)).tap()
    }
    private func openTask() { let row = record("task"); XCTAssertTrue(row.waitForExistence(timeout: 5)); row.tap(); XCTAssertTrue(app.buttons["reply-task"].waitForExistence(timeout: 5)) }
    private func openPortal() async throws -> String {
        section("Portals"); create(); agent(); app.buttons["editor-submit"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["live-terminal"].firstMatch.waitForExistence(timeout: 12))
        let state = try await control("state"), portals = state["portals"] as! [String: Any]
        return try XCTUnwrap(portals.keys.first)
    }
    private func filterStatus(_ value: String) {
        app.buttons["view-options"].tap()
        let status = app.buttons["status-filter"]
        XCTAssertTrue(status.waitForExistence(timeout: 5)); status.tap()
        let option = app.buttons.matching(NSPredicate(format: "label == %@", value)).firstMatch
        XCTAssertTrue(option.waitForExistence(timeout: 5)); option.tap()
        screenshot("filters-" + value)
        app.buttons["filters-done"].tap()
    }
    private func scrollTo(_ element: XCUIElement) {
        for _ in 0..<6 { if element.exists && element.isHittable && app.frame.contains(element.frame) { break }; app.swipeUp() }
        XCTAssertTrue(element.exists); XCTAssertTrue(element.isHittable)
    }
    /// iOS 26 confirmation dialogs have no Cancel button on iPhone; tapping outside cancels.
    private func dismissDialog() {
        if app.buttons["Cancel"].waitForExistence(timeout: 1) { app.buttons["Cancel"].tap() }
        else { app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.08)).tap() }
    }
    private func screenshot(_ name: String) { let a = XCTAttachment(screenshot: app.screenshot()); a.name = name; a.lifetime = .keepAlways; add(a) }
    private func assertImageRoundTrip(taskID: String, message: [String: Any]) async throws {
        let attachment = (message["attachments"] as! [[String: Any]])[0]
        let attachmentID = attachment["id"] as! String
        let messageID = message["id"] as! String
        // A received image is a button that opens it full screen.
        let image = app.buttons["test.png"].firstMatch
        scrollTo(image)
        XCTAssertTrue(image.waitForExistence(timeout: 8), "Authenticated download renders the uploaded image")
        var request = URLRequest(url: base.appendingPathComponent("tasks/\(taskID)/messages/\(messageID)/attachments/\(attachmentID)"))
        request.setValue("Bearer fixture-token", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertGreaterThan(data.count, 100)
        XCTAssertEqual(data.count, attachment["size"] as? Int)
        XCTAssertEqual(data.prefix(8), Data([137,80,78,71,13,10,26,10]))
        XCTAssertEqual(SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(), attachment["sha256"] as? String)
    }
    private func assertFits(_ element: XCUIElement) {
        XCTAssertTrue(element.isHittable)
        // On Duo the application frame can be portrait even when the window is landscape.
        let bounds = app.windows.firstMatch.frame
        XCTAssertTrue(bounds.contains(element.frame), "Control outside window: \(element.frame), window \(bounds)")
    }

    /// For the seeded sample workspace only. The host captures the active display,
    /// which can differ from the primary display on a two-screen simulator.
    func testStoreWalkthrough() async throws {
        guard let appearance = ProcessInfo.processInfo.environment["STORE_APPEARANCE"] else {
            throw XCTSkip("Requires the App Store sample workspace")
        }
        continueAfterFailure = false
        func capture(_ name: String) {
            XCTAssertFalse(app.staticTexts["workspace-error"].exists)
            RunLoop.current.run(until: Date().addingTimeInterval(0.8))
            print("TSQ_CAPTURE_\(name)")
            RunLoop.current.run(until: Date().addingTimeInterval(3))
        }
        app.launchArguments = ["--ui-test-api", base.absoluteString, "--ui-test-appearance", appearance]
        app.launch()
        let task = record("t-release")
        XCTAssertTrue(task.waitForExistence(timeout: 10))
        // The cover display can render tabs in a vertical rail.
        let usesTabs = app.windows.firstMatch.frame.width < 760
        func show(_ section: String) {
            if usesTabs && !compact {
                let tab = app.buttons[section]
                if tab.exists { tab.tap() } else { element("nav-" + section).tap() }
            } else { navigate("nav-" + section) }
        }
        if usesTabs { capture("inbox") }
        task.tap()
        let reply = app.buttons["reply-task"]
        XCTAssertTrue(reply.waitForExistence(timeout: 5))
        assertFits(reply)
        capture("conversation")
        if ProcessInfo.processInfo.environment["STORE_RESIZE"] == "1" {
            // The host changes the active Device Hub window twice.
            for width in [318, 424] {
                print("TSQ_RESIZE_\(width)")
                let window = app.windows.firstMatch
                let expectedWidth = CGFloat(width) * 3
                for _ in 0..<36 {
                    if abs(window.frame.width - expectedWidth) < 2 { break }
                    try await Task.sleep(for: .milliseconds(250))
                }
                XCTAssertEqual(window.frame.width, expectedWidth, accuracy: 2)
                XCTAssertTrue(reply.waitForExistence(timeout: 5))
                XCTAssertTrue(reply.isHittable)
                XCTAssertFalse(reply.frame.isEmpty)
                XCTAssertTrue(window.frame.contains(reply.frame), "Reply frame \(reply.frame) outside \(window.frame)")
            }
            print("TSQ_END_RESIZE")
            for _ in 0..<36 {
                if reply.isHittable && app.windows.firstMatch.frame.width == 466 { break }
                try await Task.sleep(for: .milliseconds(250))
            }
            assertFits(reply)
            reply.tap()
            XCTAssertTrue(app.textViews["field-body"].waitForExistence(timeout: 5))
            return
        }
        if usesTabs { back() }
        show("Notes")
        let note = record("n-spec")
        XCTAssertTrue(note.waitForExistence(timeout: 6))
        if usesTabs { capture("notes") }
        note.tap()
        capture("spec")
        XCTAssertTrue(app.buttons["edit-record"].waitForExistence(timeout: 5) || app.buttons["add-comment"].exists)
        if usesTabs { back() }
        show("Agents")
        let agent = record("claude")
        XCTAssertTrue(agent.waitForExistence(timeout: 6))
        if !usesTabs { agent.tap() }
        capture("agents")
    }

    func test01EmptyProjectKeepsNavigationAndNativeLayout() async throws {
        try await launch(project: false)
        XCTAssertTrue(app.staticTexts["No tasks yet"].waitForExistence(timeout: 5))
        if compact { assertFits(app.tabBars.buttons["Inbox"]); assertFits(app.tabBars.buttons["More"]) }
        assertFits(app.buttons["view-options"]); assertFits(app.buttons["create-item"])
        screenshot("01-empty-project")
        chooseProject("Test workspace"); XCTAssertTrue(record("task").waitForExistence(timeout: 5))
        screenshot("02-inbox")
    }
    func test02ProjectSwitchClearsOldRecords() async throws {
        try await launch(); XCTAssertTrue(record("task").waitForExistence(timeout: 5))
        chooseProject("Empty project"); XCTAssertTrue(app.staticTexts["No tasks yet"].waitForExistence(timeout: 5)); XCTAssertFalse(record("task").exists)
        chooseProject("Test workspace"); XCTAssertTrue(record("task").waitForExistence(timeout: 5))
    }
    func test03InboxStatusFilter() async throws {
        try await launch(); filterStatus("Done")
        XCTAssertTrue(app.staticTexts["No matching results"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.buttons["view-options"].label, "View options, filtered")
        filterStatus("Waiting for input")
        XCTAssertTrue(record("task").waitForExistence(timeout: 5))
    }
    func test04CreateUnicodeTaskAndInitialImage() async throws {
        try await launch(); create(); type("subject", "Unicode 猫 café"); agent(); type("body", "Review 🚀")
        attachImage(); app.buttons["editor-submit"].tap()
        XCTAssertTrue(app.buttons["reply-task"].waitForExistence(timeout: 8))
        let state = try await control("state"), tasks = state["tasks"] as! [String:[String:Any]]
        XCTAssertEqual(tasks.count,2); XCTAssertTrue(tasks.values.contains { $0["subject"] as? String == "Unicode 猫 café" })
        let messages = state["messages"] as! [String:[[String:Any]]]
        XCTAssertTrue(messages.values.contains { ($0.first?["attachments"] as? [Any])?.count == 1 })
        let createdID = tasks.first { $0.value["subject"] as? String == "Unicode 猫 café" }!.key
        try await assertImageRoundTrip(taskID: createdID, message: messages[createdID]![0])
        screenshot("03-created-task")
    }
    func test05ReplyAndImageRoundTrip() async throws {
        try await launch(); openTask(); screenshot("04-conversation")
        app.buttons["reply-task"].tap(); type("body", "Reply café 猫")
        attachImage(); app.buttons["editor-submit"].tap()
        XCTAssertTrue(app.staticTexts["Reply café 猫"].waitForExistence(timeout: 8))
        let state = try await control("state"), messages = state["messages"] as! [String:[[String:Any]]]
        XCTAssertEqual(messages["task"]!.count,2); XCTAssertEqual((messages["task"]!.last!["attachments"] as! [Any]).count,1)
        try await assertImageRoundTrip(taskID: "task", message: messages["task"]!.last!)
        screenshot("13-reply-image")
    }
    func test06CreateErrorRetainsDraft() async throws {
        try await launch(); _ = try await control("fail", body:["method":"POST","path":"/tasks","error":"Creation rejected"])
        create(); type("subject","Retry this task"); agent(); app.buttons["editor-submit"].tap()
        XCTAssertTrue(app.staticTexts["editor-error"].waitForExistence(timeout: 5)); XCTAssertEqual(app.textFields["field-subject"].value as? String,"Retry this task")
        app.buttons["editor-submit"].tap(); XCTAssertTrue(app.buttons["reply-task"].waitForExistence(timeout: 8))
    }
    func test07PendingPortalStartsRealTerminal() async throws {
        try await launch(); _ = try await openPortal()
        XCTAssertTrue(app.staticTexts["Connected"].waitForExistence(timeout: 8)); assertFits(app.buttons["close-portal"])
        let terminal = app.descendants(matching: .any)["live-terminal"].firstMatch
        XCTAssertTrue((terminal.value as? String)?.contains("Fixture shell ready") == true, "Actual socket output reaches SwiftTerm")
        XCTAssertGreaterThan(terminal.frame.height, 200)
        screenshot("05-live-terminal")
        let state = try await control("state"), portals = state["portals"] as! [String:[String:Any]]
        XCTAssertEqual(portals.values.first!["status"] as? String,"running")
    }
    func test08TerminalControlInputAndResize() async throws {
        try await launch(); _ = try await openPortal(); XCTAssertTrue(app.staticTexts["Connected"].waitForExistence(timeout: 8))
        let terminal = app.descendants(matching: .any)["live-terminal"].firstMatch
        app.textFields["terminal-input"].tap(); app.textFields["terminal-input"].typeText("echo café"); app.buttons["send-terminal-input"].tap()
        app.buttons["Tab"].tap(); app.buttons["Ctrl-C"].tap()
        for label in ["Tab", "Ctrl-C", "Reconnect terminal"] {
            XCTAssertGreaterThanOrEqual(app.buttons[label].frame.width, 44)
            XCTAssertGreaterThanOrEqual(app.buttons[label].frame.height, 44)
        }
        if app.buttons["Hide keyboard"].exists { app.buttons["Hide keyboard"].tap() }
        XCUIDevice.shared.orientation = .landscapeLeft
        let landscape = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            self.app.frame.width > self.app.frame.height && self.app.buttons["close-portal"].isHittable && self.app.frame.contains(self.app.buttons["close-portal"].frame)
        }, object: app)
        XCTAssertEqual(XCTWaiter.wait(for: [landscape], timeout: 8), .completed)
        assertFits(app.buttons["close-portal"])
        XCTAssertGreaterThan(terminal.frame.height, 100)
        let rotated = XCUIScreen.main.screenshot()
        XCTAssertGreaterThan(rotated.image.size.width, rotated.image.size.height)
        let attachment = XCTAttachment(screenshot: rotated); attachment.name = "06-terminal-landscape"; attachment.lifetime = .keepAlways; add(attachment)
        XCUIDevice.shared.orientation = .portrait
        let (data,_) = try await URLSession.shared.data(from:base.appendingPathComponent("__test/events"))
        let events = String(decoding:data,as:UTF8.self)
        let inputs = events.split(separator: "\n").compactMap { line -> String? in
            guard let value = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any], value["kind"] as? String == "input" else { return nil }
            return value["text"] as? String
        }.joined()
        XCTAssertTrue(inputs.contains("echo café")); XCTAssertTrue(events.contains("\"kind\": \"input\"")); XCTAssertTrue(events.contains("\"kind\": \"resize\""))
    }
    func test09ReconnectMakesNewSocket() async throws {
        try await launch(); _ = try await openPortal(); XCTAssertTrue(app.staticTexts["Connected"].waitForExistence(timeout: 8))
        app.buttons["Reconnect terminal"].tap(); XCTAssertTrue(app.staticTexts["Connected"].waitForExistence(timeout: 8))
        XCUIDevice.shared.press(.home); app.activate()
        XCTAssertTrue(app.buttons["close-portal"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["Connected"].waitForExistence(timeout: 8))
        let (data,_) = try await URLSession.shared.data(from:base.appendingPathComponent("__test/events"))
        XCTAssertGreaterThanOrEqual(String(decoding:data,as:UTF8.self).components(separatedBy:"\"kind\": \"socket_open\"").count-1,2)
    }
    func test10CancelClosePreservesRunningSession() async throws {
        try await launch(); let id = try await openPortal(); app.buttons["close-portal"].tap()
        XCTAssertTrue(app.buttons["Close Portal"].waitForExistence(timeout: 5)); dismissDialog()
        XCTAssertTrue(app.buttons["close-portal"].waitForExistence(timeout: 5)); XCTAssertTrue(app.buttons["close-portal"].isHittable)
        let state = try await control("state"), portals = state["portals"] as! [String:[String:Any]]; XCTAssertEqual(portals[id]!["status"] as? String,"running")
    }
    func test11CloseErrorKeepsDetailOpen() async throws {
        try await launch(); let id = try await openPortal()
        _ = try await control("fail",body:["method":"POST","path":"/portals/\(id)/close","error":"Close rejected"])
        app.buttons["close-portal"].tap(); app.buttons["Close Portal"].tap()
        XCTAssertTrue(app.staticTexts["detail-error"].waitForExistence(timeout: 5)); XCTAssertTrue(app.buttons["close-portal"].isHittable)
    }
    func test12CloseRetainsCompletedHistory() async throws {
        try await launch(); let id = try await openPortal(); app.buttons["close-portal"].tap(); app.buttons["Close Portal"].tap()
        XCTAssertTrue(app.staticTexts["Portal completed"].waitForExistence(timeout: 8)); XCTAssertFalse(app.descendants(matching: .any)["live-terminal"].firstMatch.exists)
        back(); XCTAssertTrue(app.staticTexts["History"].waitForExistence(timeout: 5)); XCTAssertTrue(record(id).exists)
        screenshot("07-portal-history")
    }
    func test13NotesCreateEditAndComment() async throws {
        try await launch(); section("Notes"); create(); type("title","Test note"); type("content","Note content"); app.buttons["editor-submit"].tap()
        XCTAssertTrue(app.buttons["add-comment"].waitForExistence(timeout: 5)); app.buttons["add-comment"].tap(); type("content","Review comment"); app.buttons["editor-submit"].tap()
        XCTAssertTrue(app.staticTexts["Review comment"].waitForExistence(timeout: 5)); screenshot("08-note")
    }
    func test14AllWorkspaceSectionsLoad() async throws {
        try await launch()
        for name in ["Agents","Members","Skills","Sub-agents","Commands","Memory","Analytics","Conveyors","Planners","Supervisor","Settings"] { section(name); XCTAssertFalse(app.staticTexts["workspace-error"].exists) }
        screenshot("09-settings")
    }
    func test17DarkAppearanceAndLargeTextRemainUsable() async throws {
        _ = try await control("reset")
        app.launchArguments = ["--ui-test-api", base.absoluteString, "--ui-test-reset-drafts", "--ui-test-appearance", "dark", "--ui-test-large-text"]
        app.launch()
        waitForWorkspace()
        chooseProject("Test workspace")
        screenshot("11-dark-large-inbox")
        scrollTo(record("task")); record("task").tap()
        scrollTo(app.buttons["reply-task"]); assertFits(app.buttons["reply-task"])
        screenshot("12-dark-large-conversation")
    }
    func test33ConversationSurvivesWindowChanges() async throws {
        try await launch()
        record("task").tap()
        let reply = app.buttons["reply-task"]
        XCTAssertTrue(reply.waitForExistence(timeout: 5))
        let initialWidth = app.windows.firstMatch.frame.width
        defer { XCUIDevice.shared.orientation = .portrait }
        for orientation in [UIDeviceOrientation.landscapeLeft, .portrait] {
            XCUIDevice.shared.orientation = orientation
            XCTAssertTrue(reply.waitForExistence(timeout: 5))
            let width = app.windows.firstMatch.frame.width
            print("Conversation width \(initialWidth) → \(width)")
            if ProcessInfo.processInfo.environment["REQUIRE_SPLIT_TRANSITION"] == "1" {
                XCTAssertLessThan(initialWidth, 760)
                XCTAssertEqual(width >= 760, orientation == .landscapeLeft)
                XCTAssertEqual(app.buttons["switch-project"].exists, orientation == .landscapeLeft)
            }
            assertFits(reply)
        }
    }

    func test16BrowserPKCEKeychainAndLogout() async throws {
        _ = try await control("reset")
        app.launchArguments = ["--ui-test-auth", base.absoluteString, "--ui-test-reset-auth", "--ui-test-reset-drafts"]
        app.launch()
        XCTAssertTrue(app.buttons["Continue to sign in"].waitForExistence(timeout: 10)); screenshot("00-sign-in"); app.buttons["Continue to sign in"].tap()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        if app.buttons["Continue"].waitForExistence(timeout: 3) { app.buttons["Continue"].tap() }
        else if springboard.buttons["Continue"].exists { springboard.buttons["Continue"].tap() }
        let link = app.webViews.links["Authorize fixture"]
        XCTAssertTrue(link.waitForExistence(timeout: 12)); link.tap()
        waitForWorkspace()
        screenshot("10-authenticated-workspace")
        let (data,_) = try await URLSession.shared.data(from: base.appendingPathComponent("__test/events"))
        XCTAssertTrue(String(decoding:data,as:UTF8.self).contains("\"verified\": true"))
        navigate("nav-account"); app.buttons["Sign out"].tap()
        XCTAssertTrue(app.buttons["Sign Out"].waitForExistence(timeout: 5), "Signing out asks for confirmation"); app.buttons["Sign Out"].tap()
        XCTAssertTrue(app.buttons["Continue to sign in"].waitForExistence(timeout: 10))
        app.terminate(); app.launchArguments = ["--ui-test-auth", base.absoluteString]; app.launch()
        XCTAssertTrue(app.buttons["Continue to sign in"].waitForExistence(timeout: 10), "Logout purges the persisted credential")
    }
    func test15SeededNavigationAndForegroundRecovery() async throws {
        try await launch(); var seed: UInt64 = 0x51C0FFEE
        let names = ["Inbox","Notes","Agents","Portals","Analytics","Skills"]
        for _ in 0..<15 { seed = seed &* 6364136223846793005 &+ 1442695040888963407; section(names[Int((seed>>32)%UInt64(names.count))]); if compact { assertFits(app.tabBars.buttons["More"]) } }
        XCUIDevice.shared.press(.home); app.activate()
        waitForWorkspace(timeout: 5)
    }
    func test18UtilityBackAndRecordActionsStayReachable() async throws {
        try await launch()
        let phone = compact // Read here: record screens hide the tab bar.
        XCTAssertTrue(app.buttons["create-item"].isHittable)
        navigate("nav-account")
        XCTAssertTrue(app.navigationBars["Account"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.switches["Project memory"].exists)
        if compact { back(); navigate("nav-Inbox") } else { app.buttons["Done"].tap() }
        XCTAssertTrue(app.buttons["create-item"].waitForExistence(timeout: 5))
        openTask()
        XCTAssertTrue(app.buttons["more-actions"].isHittable)
        app.buttons["more-actions"].tap()
        XCTAssertTrue(app.buttons["Forward to Agent…"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Close Task"].exists)
        XCTAssertTrue(app.buttons["Delete Task"].exists)
        app.buttons["Forward to Agent…"].tap()
        XCTAssertTrue(app.buttons["Cancel"].waitForExistence(timeout: 5)); app.buttons["Cancel"].tap()
        if phone { back() }
        chooseProject("Empty project")
        XCTAssertTrue(app.staticTexts["No tasks yet"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["reply-task"].exists)
    }
    func test19NavigationScreenshots() async throws {
        try await launch()
        for appearance in ["light", "dark"] {
            app.terminate()
            app.launchArguments = ["--ui-test-api", base.absoluteString, "--ui-test-appearance", appearance]
            app.launch()
            waitForWorkspace()
            chooseProject("Test workspace")
            XCTAssertTrue(record("task").waitForExistence(timeout: 5))
            screenshot("navigation-inbox-" + appearance)
            if compact { app.tabBars.buttons["More"].tap(); XCTAssertTrue(app.buttons["nav-Conveyors"].waitForExistence(timeout: 5)); screenshot("navigation-more-" + appearance) }
            navigate("nav-projects"); screenshot("navigation-projects-" + appearance)
            if compact { back() } else { app.buttons["Done"].tap() }
            navigate("nav-account"); screenshot("navigation-account-" + appearance)
            if compact { back() } else { app.buttons["Done"].tap() }
        }
    }

    func test20ProjectsSearchAndRetry() async throws {
        try await launch()
        _ = try await control("fail", body: ["method": "GET", "path": "/teams", "status": 503, "error": "Projects unavailable"])
        navigate("nav-projects")
        XCTAssertTrue(app.buttons["Retry"].waitForExistence(timeout: 5)); app.buttons["Retry"].tap()
        XCTAssertTrue(app.buttons["project-demo"].waitForExistence(timeout: 5))
        let search = app.searchFields.firstMatch
        search.tap(); search.typeText("Test workspace")
        XCTAssertFalse(app.buttons["project-empty"].exists)
        app.buttons["project-demo"].tap()
        XCTAssertTrue(record("task").waitForExistence(timeout: 5))
    }
    func test21NoProjectsStillAllowsAccountAndProjectRefresh() async throws {
        _ = try await control("reset")
        _ = try await control("projects", body: ["projects": []])
        app.launchArguments = ["--ui-test-api", base.absoluteString]
        app.launch()
        XCTAssertTrue(app.staticTexts["No projects"].waitForExistence(timeout: 10))
        navigate("nav-account")
        XCTAssertTrue(app.buttons["Sign out"].waitForExistence(timeout: 5))
        if compact { back() } else { app.buttons["Done"].tap() }
        navigate("nav-projects")
        XCTAssertTrue(app.staticTexts["No projects"].waitForExistence(timeout: 5))
    }
    func test22ProjectSettingsRespectMemberRole() async throws {
        _ = try await control("reset")
        _ = try await control("projects", body: ["projects": [["id": "demo", "name": "A project with a very long name for a small screen", "role": "member"]]])
        app.launchArguments = ["--ui-test-api", base.absoluteString]
        app.launch()
        XCTAssertTrue(record("task").waitForExistence(timeout: 10))
        section("Settings")
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Your role' OR (label == 'Member')")).firstMatch.waitForExistence(timeout: 5))
        XCTAssertFalse(app.switches["Project memory"].exists)
        XCTAssertFalse(app.buttons["Sign out"].exists)
    }
    func test34KillSwitchAsksBeforeStoppingAndTurnsOffDirectly() async throws {
        try await launch()
        section("Settings")
        let link = app.descendants(matching: .any)["kill-switch"].firstMatch
        for _ in 0..<4 where !link.exists || !link.isHittable { app.swipeUp() }
        link.tap()
        XCTAssertTrue(app.navigationBars["Kill Switch"].waitForExistence(timeout: 5))
        let project = app.switches["kill-switch-project"].firstMatch
        XCTAssertTrue(project.waitForExistence(timeout: 5))
        func flip() { project.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap() }
        func wait(_ value: String) async {
            await fulfillment(of: [expectation(for: NSPredicate(format: "value == %@", value), evaluatedWith: project)], timeout: 5)
        }
        flip()
        let stop = app.buttons["Stop Now"].firstMatch
        XCTAssertTrue(stop.waitForExistence(timeout: 5))
        XCTAssertEqual(project.value as? String, "0", "nothing changes before confirming")
        stop.tap()
        await wait("1")
        screenshot("40-kill-switch")
        flip()
        await wait("0")
    }
    func test35RevokeAccessAsksFirstAndShowsWhen() async throws {
        try await launch()
        section("Settings")
        let link = app.descendants(matching: .any)["revoke-access"].firstMatch
        for _ in 0..<4 where !link.exists || !link.isHittable { app.swipeUp() }
        link.tap()
        XCTAssertTrue(app.navigationBars["Revoke Access"].waitForExistence(timeout: 5))
        let revoke = app.buttons["revoke-agent-agent"].firstMatch
        XCTAssertTrue(revoke.waitForExistence(timeout: 5))
        let stamp = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Last revoked'"))
        revoke.tap()
        let confirm = app.buttons.matching(NSPredicate(format: "label == 'Revoke Access'")).firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        XCTAssertEqual(stamp.count, 0, "nothing changes before confirming")
        confirm.tap()
        XCTAssertTrue(stamp.firstMatch.waitForExistence(timeout: 5))
        XCTAssertEqual(stamp.count, 1)
        screenshot("41-revoke-access")
    }
    func test23TabBarAndMoreReachEverySection() async throws {
        try await launch()
        guard compact else { throw XCTSkip("Regular width shows every section in the sidebar") }
        for name in Self.tabs { XCTAssertTrue(app.tabBars.buttons[name].exists, name) }
        app.tabBars.buttons["Notes"].tap()
        XCTAssertTrue(app.navigationBars["Notes"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.tabBars.buttons["Notes"].isSelected)
        app.tabBars.buttons["More"].tap()
        for id in ["nav-projects", "nav-Conveyors", "nav-Planners", "nav-Supervisor", "nav-Skills", "nav-Memory", "nav-Members", "nav-Analytics", "nav-Settings", "nav-account"] {
            let row = app.buttons[id]
            for _ in 0..<3 where !row.exists { app.swipeUp() }
            XCTAssertTrue(row.exists, id)
        }
        screenshot("39-more")
        app.tabBars.buttons["Inbox"].tap()
        XCTAssertTrue(record("task").waitForExistence(timeout: 5))
    }

    func test32SwipeAndContextMenuOfferRecordActions() async throws {
        try await launch()
        let row = record("task")
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.swipeLeft()
        XCTAssertTrue(app.buttons["Delete Task"].waitForExistence(timeout: 5), "Trailing swipe offers Delete")
        screenshot("40-swipe-actions")
        app.buttons["Delete Task"].tap()
        XCTAssertTrue(app.buttons["Delete"].waitForExistence(timeout: 5), "Delete asks for confirmation")
        dismissDialog()
        XCTAssertTrue(row.waitForExistence(timeout: 5), "Cancelling keeps the task")
        let state = try await control("state")
        XCTAssertEqual((state["tasks"] as? [String: Any])?.count, 1)
        row.press(forDuration: 1.2)
        XCTAssertTrue(app.buttons["Forward to Agent…"].waitForExistence(timeout: 5), "Long press shows the record's actions")
        screenshot("41-context-menu")
    }

    /// Baseline usability evidence: required inputs are discovered on submit,
    /// and a task can be created with a subject and agent but no message.
    func test24TaskRequirementsAndEditorLayout() async throws {
        try await launch(); create()
        screenshot("24-task-editor")
        app.buttons["editor-submit"].tap()
        XCTAssertTrue(app.staticTexts["editor-error"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["editor-error"].label.contains("Subject is required"))
        XCTAssertLessThan(app.staticTexts["editor-error"].frame.height, 100, "Validation must not consume the editor")
        screenshot("25-task-required-subject")
        type("subject", "Usability audit task")
        XCTAssertFalse(app.staticTexts["editor-error"].exists, "Correcting a field clears its error")
        app.buttons["editor-submit"].tap()
        XCTAssertTrue(app.staticTexts["editor-error"].label.contains("Agent is required"))
        agent()
        XCTAssertFalse(app.staticTexts["editor-error"].exists, "Selecting an agent clears its error")
        app.buttons["editor-advanced"].tap()
        scrollTo(app.switches["Save tokens"])
        XCTAssertFalse(app.buttons["field-save_tokens_level"].exists)
        app.switches["Save tokens"].coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        XCTAssertEqual(app.switches["Save tokens"].value as? String, "1")
        let tokenLevel = app.descendants(matching: .any)["field-save_tokens_level"].firstMatch
        scrollTo(tokenLevel)
        XCTAssertTrue(tokenLevel.exists)
        scrollTo(app.switches["Save tokens"])
        app.switches["Save tokens"].coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        XCTAssertEqual(app.switches["Save tokens"].value as? String, "0")
        XCTAssertFalse(app.buttons["field-save_tokens_level"].exists)
        screenshot("26-task-options")
        let before = try await control("state")
        XCTAssertEqual((before["tasks"] as? [String: Any])?.count, 1, "Invalid submissions do not create tasks")
        app.buttons["editor-submit"].tap()
        XCTAssertTrue(app.buttons["reply-task"].waitForExistence(timeout: 8))
        let after = try await control("state")
        XCTAssertEqual((after["tasks"] as? [String: Any])?.count, 2)
    }

    func test25ReplyCancellationRestoresTextDraft() async throws {
        try await launch(); openTask(); app.buttons["reply-task"].tap()
        screenshot("27-reply-editor")
        type("body", "Keep this reply draft")
        attachImage()
        XCTAssertTrue(app.staticTexts["test.png"].exists)
        app.buttons["Cancel"].tap()
        app.buttons["reply-task"].tap()
        let body = app.textViews["field-body"]
        XCTAssertTrue(body.waitForExistence(timeout: 5))
        XCTAssertEqual(body.value as? String, "Keep this reply draft")
        XCTAssertTrue(app.staticTexts["test.png"].exists, "Selected images are restored with the text")
        app.buttons["Cancel"].tap()
        app.terminate()
        app.launchArguments = ["--ui-test-api", base.absoluteString, "--ui-test-appearance", "light"]
        app.launch()
        chooseProject("Test workspace"); openTask(); app.buttons["reply-task"].tap()
        XCTAssertEqual(app.textViews["field-body"].value as? String, "Keep this reply draft")
        XCTAssertTrue(app.staticTexts["test.png"].exists, "Images survive a process relaunch")
        body.tap()
        screenshot("28-reply-keyboard")
        let state = try await control("state")
        let messages = state["messages"] as? [String: [[String: Any]]]
        XCTAssertEqual(messages?["task"]?.count, 1, "Cancelling does not send a reply")
    }

    func test26NoteEditingActionLayout() async throws {
        try await launch(); section("Notes"); create()
        screenshot("29-note-editor")
        type("title", "Usability audit note"); type("content", "Content comes first.")
        app.buttons["editor-submit"].tap()
        XCTAssertTrue(app.buttons["add-comment"].waitForExistence(timeout: 5))
        screenshot("30-note-detail")
        assertFits(app.buttons["edit-record"])
        app.buttons["edit-record"].tap()
        screenshot("31-note-edit")
        XCTAssertEqual(app.textFields["field-title"].value as? String, "Usability audit note")
        XCTAssertEqual(app.textViews["field-content"].value as? String, "Content comes first.")
    }

    func test27ProjectNameSwitchesWorkspaceDirectly() async throws {
        try await launch()
        assertFits(app.buttons["switch-project"])
        app.buttons["switch-project"].tap()
        pick(app.buttons["project-empty"])
        XCTAssertTrue(app.staticTexts["No tasks yet"].waitForExistence(timeout: 5))
        app.buttons["switch-project"].tap()
        pick(app.buttons["project-demo"])
        XCTAssertTrue(record("task").waitForExistence(timeout: 5))
        screenshot("32-project-switcher")
    }

    func test28ScheduleShowsOnlyRelevantDayControls() async throws {
        try await launch(); section("Conveyors"); create()
        type("subject", "Scheduled review"); agent(); type("body", "Review the project")
        XCTAssertFalse(app.buttons["schedule-weekday"].exists)
        XCTAssertFalse(app.buttons["schedule-monthday"].exists)
        app.buttons["field-frequency"].tap(); pick(app.buttons["Weekly"])
        XCTAssertTrue(app.buttons["schedule-weekday"].exists)
        XCTAssertFalse(app.buttons["schedule-monthday"].exists)
        app.buttons["field-frequency"].tap(); pick(app.buttons["Monthly"])
        XCTAssertFalse(app.buttons["schedule-weekday"].exists)
        scrollTo(app.buttons["schedule-monthday"])
        screenshot("33-schedule-fields")
        app.buttons["editor-submit"].tap()
        XCTAssertTrue(app.staticTexts["Scheduled review"].waitForExistence(timeout: 8))
    }

    func test29InlineReplyRetainsFailedDraftAndClearsAfterSend() async throws {
        try await launch(); openTask(); app.buttons["reply-task"].tap()
        XCTAssertFalse(app.navigationBars["Reply"].exists, "Reply stays inside the conversation")
        type("body", "Retry this reply"); attachImage()
        _ = try await control("fail", body: ["method": "POST", "path": "/tasks/task/messages", "error": "Reply rejected"])
        app.buttons["editor-submit"].tap()
        XCTAssertTrue(app.staticTexts["editor-error"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.textViews["field-body"].value as? String, "Retry this reply")
        XCTAssertTrue(app.staticTexts["test.png"].exists)
        screenshot("34-reply-retry")
        app.buttons["editor-submit"].tap()
        XCTAssertTrue(app.buttons["reply-task"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["Retry this reply"].waitForExistence(timeout: 5))
        app.buttons["reply-task"].tap()
        XCTAssertEqual(app.textViews["field-body"].value as? String, "")
        XCTAssertFalse(app.staticTexts["test.png"].exists, "Sent images are removed from the draft")
        let state = try await control("state"), messages = state["messages"] as? [String: [[String: Any]]]
        XCTAssertEqual(messages?["task"]?.count, 2, "Retry creates exactly one reply")
    }

    func test30InboxScopeAndEmptyResultsCanBeCleared() async throws {
        try await launch()
        let scope = app.segmentedControls["inbox-scope"]
        XCTAssertTrue(scope.waitForExistence(timeout: 5))
        scope.buttons["Running"].tap()
        XCTAssertTrue(app.staticTexts["No matching results"].waitForExistence(timeout: 5))
        assertFits(app.buttons["clear-filters"])
        screenshot("35-filtered-empty")
        app.buttons["clear-filters"].tap()
        XCTAssertTrue(record("task").waitForExistence(timeout: 5))
        scope.buttons["Needs input"].tap()
        XCTAssertTrue(scope.buttons["Needs input"].isSelected)
        XCTAssertTrue(record("task").exists)
        screenshot("36-inbox-scope")
    }

    func test31ReplyControlsStayAboveSoftwareKeyboard() async throws {
        guard ProcessInfo.processInfo.environment["SOFTWARE_KEYBOARD"] == "1" else {
            throw XCTSkip("Run with TEST_RUNNER_SOFTWARE_KEYBOARD=1 and the simulator software keyboard enabled")
        }
        try await launch(); openTask(); app.buttons["reply-task"].tap()
        let body = app.textViews["field-body"]
        body.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        assertFits(app.buttons["editor-submit"])
        XCTAssertLessThanOrEqual(app.buttons["editor-submit"].frame.maxY, app.keyboards.firstMatch.frame.minY)
        screenshot("37-reply-software-keyboard")
        app.buttons["Done editing"].tap()
        type("body", "Keyboard reply"); attachImage(); body.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        assertFits(app.buttons["editor-submit"])
        XCTAssertLessThanOrEqual(app.buttons["editor-submit"].frame.maxY, app.keyboards.firstMatch.frame.minY)
        screenshot("38-reply-image-keyboard")
    }

}
