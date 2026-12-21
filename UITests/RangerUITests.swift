import XCTest

final class RangerUITests: XCTestCase {
    @MainActor
    private func openServerEditor(in app: XCUIApplication) {
        let add = app.buttons.matching(NSPredicate(format: "label IN %@", ["Add", "Add server"])).firstMatch
        let field = app.textFields["Name"]
        XCTAssertTrue(add.waitForExistence(timeout: 20))
        add.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        if !field.waitForExistence(timeout: 8), add.isHittable {
            add.tap()
        }
        XCTAssertTrue(field.waitForExistence(timeout: 15), app.debugDescription)
    }

    @MainActor
    func testSSHServerStoresReadingsOnPhone() throws {
        continueAfterFailure = false
        let fingerprint = try XCTUnwrap(ProcessInfo.processInfo.environment["RANGER_SSH_FINGERPRINT"])
        let app = XCUIApplication()
        app.launch()
        openServerEditor(in: app)
        func fill(_ field: XCUIElement, _ value: String) {
            field.tap()
            field.typeText(value)
        }
        let name = "SSH " + UUID().uuidString.prefix(6)
        fill(app.textFields["Name"], name)
        fill(app.textFields["Hostname"], "127.0.0.1")
        fill(app.textFields["sshPort"], "18766")
        fill(app.textFields["Username"], "ranger")
        fill(app.secureTextFields["Password"], "simulator-only")
        XCTAssertFalse(app.textFields["Host key fingerprint"].exists)
        app.buttons["Save"].tap()
        let review = app.alerts["Verify server identity"]
        XCTAssertTrue(review.waitForExistence(timeout: 20))
        let identity = review.staticTexts.matching(NSPredicate(
            format: "label CONTAINS %@ AND label CONTAINS %@", "127.0.0.1:18766", fingerprint
        )).firstMatch
        XCTAssertTrue(identity.exists, review.debugDescription)
        let capture = XCTAttachment(screenshot: app.screenshot())
        capture.name = "Review SSH host key"
        capture.lifetime = .keepAlways
        add(capture)
        review.buttons["Cancel"].tap()
        XCTAssertTrue(app.navigationBars["Add server"].exists)
        app.buttons["Save"].tap()
        XCTAssertTrue(identity.waitForExistence(timeout: 20))
        review.buttons["Trust and save"].tap()
        XCTAssertTrue(app.navigationBars["Add server"].waitForNonExistence(timeout: 10))
        app.terminate()
        app.launch()
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", name)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
        XCTAssertTrue(app.staticTexts["48.5 °C"].waitForExistence(timeout: 30), app.debugDescription)
        let dockerAlert = app.staticTexts.matching(NSPredicate(
            format: "label CONTAINS[c] %@ AND label CONTAINS[c] %@", "fixture-api", "unhealthy"
        )).firstMatch
        XCTAssertTrue(dockerAlert.waitForExistence(timeout: 5), app.debugDescription)
        let proof = XCTAttachment(screenshot: app.screenshot())
        proof.name = "Local SSH reading"
        proof.lifetime = .keepAlways
        add(proof)
        let browse = app.buttons["Browse files"]
        for _ in 0..<3 where !browse.isHittable { app.swipeUp() }
        browse.tap()
        XCTAssertTrue(app.buttons["device-notes.txt"].waitForExistence(timeout: 15), app.debugDescription)
        let files = XCTAttachment(screenshot: app.screenshot())
        files.name = "SFTP directory"
        files.lifetime = .keepAlways
        add(files)
        app.buttons["reports"].tap()
        XCTAssertTrue(app.buttons["Parent folder"].waitForExistence(timeout: 10))
        app.buttons["Done"].tap()
        let terminal = app.buttons["Open terminal"]
        for _ in 0..<3 where !terminal.isHittable { app.swipeUp() }
        terminal.tap()
        XCTAssertTrue(app.staticTexts["Connected"].waitForExistence(timeout: 15))
        let command = app.textFields["Command"]
        fill(command, "cd reports\n")
        fill(command, "pwd\n")
        let output = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "/fixture/home/reports")).firstMatch
        XCTAssertTrue(output.waitForExistence(timeout: 10))
        let shellProof = XCTAttachment(screenshot: app.screenshot())
        shellProof.name = "Interactive SSH shell"
        shellProof.lifetime = .keepAlways
        add(shellProof)
        app.buttons["Use concealed input"].tap()
        let concealed = app.secureTextFields["Concealed input"]
        XCTAssertTrue(concealed.waitForExistence(timeout: 5))
        fill(concealed, "discard")
        app.buttons["Use visible input"].tap()
        XCTAssertEqual(command.value as? String, command.placeholderValue)
        fill(command, "exit\n")
        XCTAssertTrue(app.staticTexts["Disconnected"].waitForExistence(timeout: 10))
        app.buttons["Done"].tap()
        app.buttons["Server options"].tap()
        app.buttons["Edit server"].tap()
        let replaceKey = app.switches["Replace trusted host key"]
        XCTAssertTrue(replaceKey.waitForExistence(timeout: 5))
        replaceKey.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        XCTAssertEqual(replaceKey.value as? String, "1", app.debugDescription)
        app.buttons["Save"].tap()
        let passwordRequired = app.alerts["Couldn’t save server"]
        XCTAssertTrue(passwordRequired.waitForExistence(timeout: 5))
        passwordRequired.buttons["OK"].tap()
        fill(app.secureTextFields["Password"], "simulator-only")
        app.buttons["Save"].tap()
        XCTAssertTrue(identity.waitForExistence(timeout: 20))
        review.buttons["Trust and save"].tap()
        XCTAssertTrue(app.navigationBars["Edit server"].waitForNonExistence(timeout: 10))
        app.terminate()
        app.launch()
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
        XCTAssertTrue(app.staticTexts["48.5 °C"].waitForExistence(timeout: 15))
        app.buttons["Server options"].tap()
        app.buttons["Remove server"].tap()
        app.buttons["Remove server"].tap()
        XCTAssertTrue(row.waitForNonExistence(timeout: 5))
    }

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
        openServerEditor(in: app)
        app.buttons["Collector"].tap()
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
        XCTAssertTrue(app.navigationBars["Add server"].waitForNonExistence(timeout: 10))
        app.terminate()
        app.launch()
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", name)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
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
