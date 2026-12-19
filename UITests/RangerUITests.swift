import XCTest

final class RangerUITests: XCTestCase {
    @MainActor
    func testMonitorToDashboard() async throws {
        continueAfterFailure = false
        let origin = "http://127.0.0.1:18765"
        let address = URL(string: origin + "/v1/health")!
        var request = URLRequest(url: address)
        let token = "ranger-simulator-integration-token-only"
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        let (_, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200, "Start the integration collector with scripts/test-monitor-ui.sh")
        let app = XCUIApplication()
        app.launch()
        let addButton = app.buttons.matching(NSPredicate(format: "label == %@ OR label == %@", "Add", "Add server")).firstMatch
        XCTAssertTrue(addButton.waitForExistence(timeout: 10))
        addButton.tap()
        let name = "Test " + UUID().uuidString.prefix(6)
        let nameField = app.textFields["Name"]
        nameField.tap()
        nameField.typeText(name)
        let endpoint = app.textFields["Monitor URL"]
        endpoint.tap()
        endpoint.typeText(origin)
        let secret = app.secureTextFields["Access token"]
        secret.tap()
        secret.typeText(token)
        app.buttons["Save"].tap()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let passwordPrompt = springboard.buttons["Not Now"]
        if passwordPrompt.waitForExistence(timeout: 3) {
            passwordPrompt.tap()
        } else if app.buttons["Not Now"].exists {
            app.buttons["Not Now"].tap()
        }
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", name)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        XCTAssertTrue(app.navigationBars["Add server"].waitForNonExistence(timeout: 5))
        if !row.isHittable { app.swipeUp() }
        row.tap()
        XCTAssertTrue(app.staticTexts["System metrics"].waitForExistence(timeout: 20), app.debugDescription)
        XCTAssertTrue(app.staticTexts["Temperature at or above 80°C for 2 seconds"].exists)
        let capture = XCTAttachment(screenshot: app.screenshot())
        capture.name = "Temperature alert on the test monitor"
        capture.lifetime = .keepAlways
        add(capture)
        app.buttons["Server options"].tap()
        app.buttons["Remove server"].tap()
        app.buttons["Remove server"].tap()
        XCTAssertTrue(row.waitForNonExistence(timeout: 5))
    }
}
