import XCTest

final class RangerUITests: XCTestCase {
    @MainActor
    private func openServerEditor(in app: XCUIApplication) {
        let add = app.buttons["add-server"]
        let field = app.textFields["Name"]
        XCTAssertTrue(add.waitForExistence(timeout: 20))
        add.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        if !field.waitForExistence(timeout: 8), add.isHittable {
            add.tap()
        }
        XCTAssertTrue(field.waitForExistence(timeout: 15), app.debugDescription)
    }

    @MainActor
    private func fill(_ field: XCUIElement, _ value: String) {
        let focused = NSPredicate(format: "hasKeyboardFocus == true")
        for _ in 0..<4 {
            field.tap()
            if XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: focused, object: field)], timeout: 3) == .completed { break }
        }
        field.typeText(value)
    }

    @MainActor
    private func capture(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func open(_ identifier: String, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let control = app.buttons[identifier]
        XCTAssertTrue(control.waitForExistence(timeout: 20), app.debugDescription, file: file, line: line)
        for _ in 0..<4 where !control.isHittable { app.swipeUp() }
        control.tap()
    }

    @MainActor
    private func fillSSHAccount(in app: XCUIApplication, name: String) {
        fill(app.textFields["Name"], name)
        fill(app.textFields["Hostname"], "127.0.0.1")
        fill(app.textFields["sshPort"], "18766")
        fill(app.textFields["Username"], "ranger")
        fill(app.secureTextFields["Password"], "simulator-only")
    }

    @MainActor
    private func removeServer(in app: XCUIApplication) {
        app.buttons["Server options"].tap()
        app.buttons["Remove server"].tap()
        app.buttons["Remove server"].tap()
    }

    @MainActor
    func testSSHServerStoresReadingsOnPhone() throws {
        continueAfterFailure = false
        let fingerprint = try XCTUnwrap(ProcessInfo.processInfo.environment["RANGER_SSH_FINGERPRINT"])
        let app = XCUIApplication()
        app.launch()
        openServerEditor(in: app)
        let name = "SSH " + UUID().uuidString.prefix(6)
        fillSSHAccount(in: app, name: name)
        XCTAssertFalse(app.textFields["Host key fingerprint"].exists)
        app.buttons["Save"].tap()
        let review = app.alerts["Verify server identity"]
        XCTAssertTrue(review.waitForExistence(timeout: 20))
        let identity = review.staticTexts.matching(NSPredicate(
            format: "label CONTAINS %@ AND label CONTAINS %@", "127.0.0.1:18766", fingerprint
        )).firstMatch
        XCTAssertTrue(identity.exists, review.debugDescription)
        capture("Review SSH host key")
        review.buttons["Cancel"].tap()
        XCTAssertTrue(app.navigationBars["Add server"].exists)
        app.buttons["Save"].tap()
        XCTAssertTrue(identity.waitForExistence(timeout: 20))
        review.buttons["Trust and save"].tap()
        XCTAssertTrue(app.navigationBars["Add server"].waitForNonExistence(timeout: 10))
        app.terminate()
        app.launch()
        let row = app.buttons["server-card-" + name]
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
        let temperature = app.descendants(matching: .any)["server-temperature"]
        XCTAssertTrue(temperature.waitForExistence(timeout: 30), app.debugDescription)
        XCTAssertNotNil(temperature.label.range(of: #"^Temperature 4\d(\.\d)?°C$"#, options: .regularExpression), temperature.label)
        XCTAssertEqual(app.descendants(matching: .any)["ring-Disk"].value as? String, "17%, 12 TB")
        for tile in ["ring-CPU", "ring-Memory", "rate-Network", "rate-I/O"] {
            XCTAssertFalse((app.descendants(matching: .any)[tile].value as? String ?? "").contains("Unavailable"), tile)
        }
        XCTAssertTrue(app.staticTexts["Docker: paperless is unhealthy"].waitForExistence(timeout: 5), app.debugDescription)
        capture("Local SSH reading")
        let network = app.buttons["history-Network"]
        for _ in 0..<4 where !network.isHittable { app.buttons["history-Disk"].swipeLeft() }
        network.tap()
        XCTAssertTrue(network.isSelected)
        XCTAssertTrue(app.staticTexts["history-latest"].label.hasPrefix("Latest Network Received "))
        XCTAssertTrue(app.descendants(matching: .any)["history-chart"].exists)
        capture("Network history")
        open("browse-files", in: app)
        XCTAssertTrue(app.buttons["device-notes.txt"].waitForExistence(timeout: 15), app.debugDescription)
        capture("SFTP directory")
        app.buttons["reports"].tap()
        XCTAssertTrue(app.buttons["Parent folder"].waitForExistence(timeout: 10))
        app.buttons["Done"].tap()
        open("open-terminal", in: app)
        XCTAssertTrue(app.staticTexts["Connected"].waitForExistence(timeout: 15))
        let command = app.textFields["Command"]
        fill(command, "cd reports\n")
        fill(command, "pwd\n")
        let output = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "/fixture/home/reports")).firstMatch
        XCTAssertTrue(output.waitForExistence(timeout: 10))
        capture("Interactive SSH shell")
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
        XCTAssertTrue(temperature.waitForExistence(timeout: 15))
        removeServer(in: app)
        XCTAssertTrue(row.waitForNonExistence(timeout: 5))
    }

    @MainActor
    func testContainersOfAServer() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        openServerEditor(in: app)
        let name = "Docker " + UUID().uuidString.prefix(6)
        fillSSHAccount(in: app, name: name)
        app.swipeUp()
        let controls = app.switches["Allow container actions"]
        controls.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        XCTAssertEqual(controls.value as? String, "1")
        app.buttons["Save"].tap()
        let review = app.alerts["Verify server identity"]
        XCTAssertTrue(review.waitForExistence(timeout: 20))
        review.buttons["Trust and save"].tap()
        XCTAssertTrue(app.navigationBars["Add server"].waitForNonExistence(timeout: 10))
        // A relaunch drops the "Save Password?" sheet that iOS presents over the app.
        app.terminate()
        app.launch()

        app.tabBars.buttons["Containers"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["Docker version 29.1.0"].firstMatch.waitForExistence(timeout: 20))
        capture("Containers tab")
        open("container-server-" + name, in: app)
        XCTAssertTrue(app.buttons["container-portainer_agent"].waitForExistence(timeout: 20), app.debugDescription)
        XCTAssertEqual(app.descendants(matching: .any)["stat-Running"].value as? String, "5")
        capture("Containers of a server")
        app.buttons["filter-Running"].tap()
        open("container-portainer_agent", in: app)
        app.buttons["action-stop"].tap()
        app.alerts["Stop portainer_agent?"].buttons["Stop"].tap()
        XCTAssertTrue(app.buttons["action-start"].waitForExistence(timeout: 20), app.debugDescription)
        app.buttons["action-start"].tap()
        app.alerts["Start portainer_agent?"].buttons["Start"].tap()
        XCTAssertTrue(app.buttons["action-stop"].waitForExistence(timeout: 20), app.debugDescription)
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.buttons["container-portainer_agent"].waitForExistence(timeout: 5))
        app.buttons["filter-Stopped"].tap()
        XCTAssertTrue(app.buttons["container-portainer_agent"].waitForNonExistence(timeout: 5))
        open("project-media", in: app)
        XCTAssertTrue(app.staticTexts["4/5 running"].waitForExistence(timeout: 5), app.debugDescription)
        capture("Compose project")
        open("container-forgejo", in: app)
        XCTAssertTrue(app.staticTexts["Up 5 days"].waitForExistence(timeout: 5))
        capture("Container")
        app.buttons["action-stop"].tap()
        let confirmation = app.alerts["Stop forgejo?"]
        XCTAssertTrue(confirmation.waitForExistence(timeout: 5))
        XCTAssertTrue(confirmation.staticTexts["This changes the container on \(name)."].exists)
        confirmation.buttons["Stop"].tap()
        let start = app.buttons["action-start"]
        XCTAssertTrue(start.waitForExistence(timeout: 20), app.debugDescription)
        capture("Stopped container")
        start.tap()
        app.alerts["Start forgejo?"].buttons["Start"].tap()
        XCTAssertTrue(app.buttons["action-stop"].waitForExistence(timeout: 20), app.debugDescription)

        app.tabBars.buttons["Metrics"].tap()
        open("server-card-" + name, in: app)
        open("open-containers", in: app)
        XCTAssertTrue(app.buttons["container-portainer_agent"].waitForExistence(timeout: 5))
        let search = app.searchFields["Name, image, or project"]
        if !search.isHittable { app.swipeDown() }
        fill(search, "forgejo")
        XCTAssertTrue(app.buttons["container-portainer_agent"].waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["project-media"].exists)
        capture("Container search")
        app.terminate()
        app.launch()
        open("server-card-" + name, in: app)
        removeServer(in: app)
        XCTAssertTrue(app.buttons["server-card-" + name].waitForNonExistence(timeout: 5))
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
        fill(app.textFields["Name"], name)
        fill(app.textFields["Monitor URL"], origin)
        fill(app.secureTextFields["Access token"], token)
        app.buttons["Save"].tap()
        XCTAssertTrue(app.navigationBars["Add server"].waitForNonExistence(timeout: 10))
        app.terminate()
        app.launch()
        let row = app.buttons["server-card-" + name]
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        if !row.isHittable { app.swipeUp() }
        row.tap()
        XCTAssertTrue(app.staticTexts["Temperature at or above 80°C for 2 seconds"].waitForExistence(timeout: 20), app.debugDescription)
        XCTAssertEqual(app.descendants(matching: .any)["ring-CPU"].value as? String, "Unavailable")
        capture("Temperature alert on the test monitor")
        removeServer(in: app)
        XCTAssertTrue(row.waitForNonExistence(timeout: 5))
    }
}
