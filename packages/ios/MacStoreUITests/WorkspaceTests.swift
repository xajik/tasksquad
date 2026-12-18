import XCTest

@MainActor
final class WorkspaceTests: XCTestCase {
    func testSharedInbox() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-test-api", "http://127.0.0.1:18743", "--ui-test-appearance", "light"]
        app.launch()
        defer { app.terminate() }
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        let records = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'record-'"))
        let task = records.firstMatch
        guard task.waitForExistence(timeout: 15) else { XCTFail("No tasks in sample workspace"); return }
        task.click()
        let reply = app.descendants(matching: .any).matching(NSPredicate(format: "identifier == 'reply-task'")).firstMatch
        XCTAssertTrue(reply.waitForExistence(timeout: 10))
        let shot = XCTAttachment(screenshot: window.screenshot())
        shot.name = "Mac inbox"
        shot.lifetime = .keepAlways
        add(shot)
    }
}
