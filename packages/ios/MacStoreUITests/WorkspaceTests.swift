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
        let task = app.descendants(matching: .any)["record-t-heatmap"].firstMatch
        guard task.waitForExistence(timeout: 15) else { XCTFail("Sample heatmap task missing"); return }
        task.click()
        let reply = app.descendants(matching: .any).matching(NSPredicate(format: "identifier == 'reply-task'")).firstMatch
        XCTAssertTrue(reply.waitForExistence(timeout: 10))
        let response = app.descendants(matching: .any)["message-h2"].firstMatch
        XCTAssertTrue(response.waitForExistence(timeout: 10))
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5))
        let shot = XCTAttachment(screenshot: window.screenshot())
        shot.name = "Mac inbox"
        shot.lifetime = .keepAlways
        add(shot)
    }
}
