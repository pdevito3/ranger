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
    private func fillSSHAccount(in app: XCUIApplication, name: String, username: String = "ranger", port: String = "18766") {
        fill(app.textFields["Name"], name)
        fill(app.textFields["Hostname"], "127.0.0.1")
        fill(app.textFields["sshPort"], port)
        fill(app.textFields["Username"], username)
        fill(app.secureTextFields["Password"], "simulator-only")
    }

    @MainActor
    private func restartAndExpectNoSecondAction(on name: String, openedBy link: String, in app: XCUIApplication) {
        let stop = app.buttons["action-stop"]
        app.buttons["action-restart"].tap()
        app.alerts["Restart \(name)?"].buttons["Restart"].tap()
        let isDisabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == false"), object: stop)
        XCTAssertEqual(XCTWaiter.wait(for: [isDisabled], timeout: 20), .completed, "The actions must wait for the restart")
        capture("Restart of " + name)
        app.navigationBars.buttons.element(boundBy: 0).tap()
        open(link, in: app)
        XCTAssertTrue(stop.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(stop.isEnabled, "The actions must wait for the restart after the page opens again")
        let isEnabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: stop)
        XCTAssertEqual(XCTWaiter.wait(for: [isEnabled], timeout: 45), .completed, app.debugDescription)
    }

    @MainActor
    private func removeServer(in app: XCUIApplication) {
        let options = app.buttons["Server options"]
        XCTAssertTrue(options.waitForExistence(timeout: 20), app.debugDescription)
        options.tap()
        app.buttons["Remove server"].tap()
        app.buttons["Remove server"].tap()
    }

    @MainActor
    private func addDockerServer(in app: XCUIApplication, username: String = "ranger", label: String = "Docker", port: String = "18766") -> String {
        app.launch()
        openServerEditor(in: app)
        let name = label + " " + UUID().uuidString.prefix(6)
        fillSSHAccount(in: app, name: name, username: username, port: port)
        app.swipeUp()
        let controls = app.switches["Allow container actions"]
        // iOS ignores a tap while the form still moves after the swipe.
        for _ in 0..<3 where controls.value as? String != "1" {
            controls.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
            let isOn = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == '1'"), object: controls)
            _ = XCTWaiter.wait(for: [isOn], timeout: 5)
        }
        XCTAssertEqual(controls.value as? String, "1")
        app.buttons["Save"].tap()
        let review = app.alerts["Verify server identity"]
        XCTAssertTrue(review.waitForExistence(timeout: 20))
        review.buttons["Trust and save"].tap()
        XCTAssertTrue(app.navigationBars["Add server"].waitForNonExistence(timeout: 10))
        // A relaunch drops the "Save Password?" sheet that iOS presents over the app.
        app.terminate()
        app.launch()
        return name
    }

    @MainActor
    private func value(_ identifier: String, in app: XCUIApplication) -> String? {
        app.descendants(matching: .any)[identifier].value as? String
    }

    @MainActor
    private func search(_ text: String, for prompt: String, in app: XCUIApplication) {
        let field = app.searchFields[prompt]
        for _ in 0..<3 where !field.isHittable { app.swipeDown() }
        fill(field, text)
    }

    @MainActor
    private func endSearch(in app: XCUIApplication) {
        // Newer iOS versions show "Close" next to the field instead of "Cancel".
        app.buttons.matching(NSPredicate(format: "label IN {'Close', 'Cancel'}")).firstMatch.tap()
    }

    @MainActor
    private func scroll(to identifier: String, in app: XCUIApplication) {
        let element = app.descendants(matching: .any)[identifier].firstMatch, title = app.navigationBars.firstMatch
        for _ in 0..<8 where !element.isHittable || element.frame.maxY > app.tabBars.firstMatch.frame.minY || title.exists && element.frame.minY < title.frame.maxY {
            let middle = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            let isAbove = element.exists && element.frame.midY < app.frame.midY
            middle.press(forDuration: 0.05, thenDragTo: middle.withOffset(CGVector(dx: 0, dy: isAbove ? 200 : -200)))
        }
    }

    @MainActor
    private func openSystem(in app: XCUIApplication) {
        let system = app.buttons["section-System"]
        for _ in 0..<6 where !system.isHittable {
            let row = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.width * 0.8, dy: system.frame.midY))
            row.press(forDuration: 0.05, thenDragTo: row.withOffset(CGVector(dx: -200, dy: 0)))
        }
        system.tap()
    }

    @MainActor
    private func expectShareSheet(in app: XCUIApplication) {
        let file = app.descendants(matching: .any).matching(NSPredicate(format: "label MATCHES 'portainer_agent [0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}[.][0-9]{2}([.]log)?'")).firstMatch
        XCTAssertTrue(file.waitForExistence(timeout: 20), app.debugDescription)
        capture("Share sheet")
        // The share sheet belongs to another process, and it can lose a tap while it opens.
        for _ in 0..<3 where file.exists {
            app.buttons["header.closeButton"].tap()
            _ = file.waitForNonExistence(timeout: 5)
        }
        XCTAssertFalse(file.exists, app.debugDescription)
    }

    @MainActor
    private func firstLogCount(in app: XCUIApplication) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label MATCHES 'Last 2[0-9]{2} lines'")).firstMatch
    }

    @MainActor
    private func newestLogLine(in app: XCUIApplication) -> XCUIElement {
        // The number of lines on the page can change between two queries, so one snapshot gives the label.
        func labels(_ element: XCUIElementSnapshot) -> [String] { [element.label] + element.children.flatMap(labels) }
        let lines = ((try? app.snapshot()).map(labels) ?? []).filter { $0.contains(" completed in ") }
        return app.staticTexts[lines.last ?? "no log line"].firstMatch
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
        scroll(to: "history-Disk", in: app)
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
    func testTerminalOfAServer() throws {
        continueAfterFailure = false
        let record = URL(filePath: try XCTUnwrap(ProcessInfo.processInfo.environment["RANGER_FIXTURE"])).appending(path: "terminal.jsonl")
        func values(_ event: String) -> [Any] {
            ((try? String(contentsOf: record, encoding: .utf8)) ?? "").split(separator: "\n").compactMap {
                let row = try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [Any]
                return row?.first as? String == event ? row?.last : nil
            }
        }
        func input() -> String { values("input").compactMap { $0 as? String }.joined() }
        var checkedInput = ""
        func expectInput(_ expected: String, file: StaticString = #filePath, line: UInt = #line) {
            checkedInput += expected
            for _ in 0..<50 where input().count < checkedInput.count { Thread.sleep(forTimeInterval: 0.2) }
            XCTAssertEqual(String(input().suffix(expected.count + 10)), String(checkedInput.suffix(expected.count + 10)), file: file, line: line)
            checkedInput = input()
        }
        let app = XCUIApplication()
        let name = addDockerServer(in: app, label: "Terminal")
        func element(_ identifier: String) -> XCUIElement { app.descendants(matching: .any)[identifier].firstMatch }
        func key(_ name: String) -> XCUIElement { element("key-" + name) }
        let status = app.staticTexts["terminal-status"], end = app.staticTexts["terminal-end-reason"]
        func waitForShell() {
            let isConnected = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == 'ranger@127.0.0.1'"), object: status)
            XCTAssertEqual(XCTWaiter.wait(for: [isConnected], timeout: 20), .completed, app.debugDescription)
            XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10))
        }
        func openTerminal() {
            open("server-card-" + name, in: app)
            open("open-terminal", in: app)
            waitForShell()
            checkedInput = input()
        }
        func showPage(_ page: String, left: Bool) {
            let bar = app.buttons["terminal-keyboard"].frame, start = CGVector(dx: left ? bar.minX - 60 : 60, dy: bar.midY)
            let from = app.coordinate(withNormalizedOffset: .zero).withOffset(start)
            from.press(forDuration: 0.05, thenDragTo: from.withOffset(CGVector(dx: left ? -180 : 180, dy: 0)))
            XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "identifier == 'terminal-key-page' AND label BEGINSWITH %@", page))
                .firstMatch.waitForExistence(timeout: 5), app.debugDescription)
        }
        func tapInEditor(_ identifier: String, velocity: XCUIGestureVelocity = .slow) {
            XCTAssertTrue(app.navigationBars["Key bar"].waitForExistence(timeout: 5))
            XCTAssertFalse(app.keyboards.firstMatch.exists, "The keyboard must not type in the terminal behind the editor")
            // A row that the list loaded outside the screen has no frame, and isHittable then fails the test.
            func isVisible() -> Bool { element(identifier).exists && !element(identifier).frame.isEmpty && element(identifier).isHittable }
            for _ in 0..<12 where !isVisible() { app.swipeUp(velocity: velocity) }
            element(identifier).tap()
        }

        openTerminal()
        let start = try XCTUnwrap(values("start").last as? [Any])
        XCTAssertEqual(start.first as? String, "xterm-256color")
        XCTAssertGreaterThan(start[1] as? Int ?? 0, 40)
        app.typeText("ls\n")
        expectInput("ls\r")
        key("ctrl").tap()
        XCTAssertEqual(key("ctrl").value as? String, "On for the next key")
        app.typeText("aa")
        expectInput("\u{1}a")
        XCTAssertEqual(key("ctrl").value as? String, "Off")
        key("ctrl").press(forDuration: 1)
        XCTAssertEqual(key("ctrl").value as? String, "Locked")
        app.typeText("ab")
        key("tab").tap()
        app.typeText("e")
        key("ctrl").tap()
        app.typeText("e")
        expectInput("\u{1}\u{2}\t\u{5}e")
        key("arrows").tap()
        app.buttons["arrow-up"].tap()
        key("ctrl").tap()
        app.buttons["arrow-left"].tap()
        app.buttons["arrow-right"].tap()
        expectInput("\u{1B}[A\u{1B}[1;5D\u{1B}[C")
        capture("Arrow pad of the terminal")
        key("arrows").tap()
        showPage("Page 2 of", left: true)
        key("alt").tap()
        app.typeText("bb")
        key("^C").tap()
        expectInput("\u{1B}bb\u{3}")
        key("alt").tap()
        showPage("Page 1 of", left: false)
        key("ctrl").tap()
        app.typeText("ab")
        expectInput("\u{1B}\u{1}b")
        app.typeText("\n")
        expectInput("\r")

        app.typeText("clipboard\nls\n")
        expectInput("clipboard\rls\r")

        app.buttons["terminal-compose"].tap()
        let message = app.textViews["terminal-message"]
        XCTAssertTrue(message.waitForExistence(timeout: 5))
        message.typeText("echo \"it's\" -- two")
        // typeText does not use the shortcuts of the keyboard, and one of them makes a period from two spaces.
        let introduction = app.keyboards.buttons["Continue"]
        if introduction.exists { introduction.tap() }
        for _ in 0..<2 { app.keys["space"].tap() }
        message.typeText("spaces...\nsecond line")
        capture("Message for the terminal")
        app.buttons["terminal-send"].tap()
        expectInput("echo \"it's\" -- two  spaces...\rsecond line\r")
        XCTAssertEqual(message.value as? String, "")
        element("terminal").tap()
        app.buttons["terminal-keyboard"].tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        app.buttons["terminal-keyboard"].tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        app.buttons["terminal-compose"].tap()

        for _ in 0..<2 {
            app.buttons["terminal-options"].tap()
            app.buttons["terminal-edit-keys"].tap()
            tapInEditor("add-custom")
            fill(app.textFields["custom-label"], "up")
            fill(app.textViews["custom-text"], "docker ps\nls")
            app.buttons["custom-add"].tap()
            XCTAssertTrue(app.navigationBars["Key bar"].waitForExistence(timeout: 5))
            app.buttons["Done"].tap()
        }
        XCTAssertEqual(app.buttons.matching(identifier: "key-up").count, 2, "Two equal keys are two keys")
        key("up").tap()
        expectInput("docker ps\rls\r")
        capture("Terminal with custom keys")
        app.buttons["terminal-close"].tap()
        app.terminate()
        app.launch()
        openTerminal()
        key("up").tap()
        expectInput("docker ps\rls\r")
        app.buttons["terminal-options"].tap()
        app.buttons["terminal-edit-keys"].tap()
        tapInEditor("reset-keys", velocity: .default)
        app.buttons["Reset"].firstMatch.tap()
        app.buttons["Done"].tap()
        XCTAssertTrue(key("esc").waitForExistence(timeout: 5))
        XCTAssertFalse(key("up").exists)

        app.typeText("flood\n")
        expectInput("flood\r")
        for _ in 0..<50 where values("flood").count < 20 { Thread.sleep(forTimeInterval: 0.2) }
        key("ctrl").tap()
        app.typeText("c")
        app.typeText("ls\n")
        expectInput("\u{3}ls\r")
        let count = values("flood").count
        XCTAssertGreaterThanOrEqual(count, 20)
        Thread.sleep(forTimeInterval: 1)
        XCTAssertEqual(values("flood").count, count, "Ctrl+C must stop the output")

        app.typeText("slow\ndrop\n")
        XCTAssertTrue(end.waitForExistence(timeout: 20), app.debugDescription)
        XCTAssertEqual(end.label, "The connection to the server was lost.")
        XCTAssertFalse(app.buttons["terminal-compose"].isEnabled)
        capture("Terminal without a connection")
        let shells = values("start").count
        app.buttons["terminal-reconnect"].tap()
        app.buttons["terminal-options"].tap()
        app.buttons["terminal-edit-keys"].tap()
        XCTAssertTrue(app.navigationBars["Key bar"].waitForExistence(timeout: 5))
        for _ in 0..<100 where values("start").count == shells { Thread.sleep(forTimeInterval: 0.2) }
        XCTAssertFalse(app.keyboards.firstMatch.waitForExistence(timeout: 2), "A new shell must not take the keyboard from the editor")
        app.buttons["Done"].tap()
        waitForShell()
        checkedInput = input()
        app.typeText("exit\n")
        XCTAssertTrue(end.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertEqual(end.label, "The session ended.")
        app.buttons["terminal-close"].tap()
        removeServer(in: app)
    }

    @MainActor
    func testReadingsChangeWithoutATouch() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        let name = addDockerServer(in: app)
        open("server-card-" + name, in: app)
        let network = app.descendants(matching: .any)["rate-Network"]
        XCTAssertTrue(network.waitForExistence(timeout: 20), app.debugDescription)
        for change in 1...3 {
            let shown = network.value as? String ?? ""
            let isNew = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value != %@", shown), object: network)
            XCTAssertEqual(XCTWaiter.wait(for: [isNew], timeout: 30), .completed, "Change \(change): still \(shown)")
        }
        let live = app.segmentedControls.buttons["Live"]
        XCTAssertTrue(live.isSelected, app.debugDescription)
        XCTAssertTrue(app.descendants(matching: .any)["history-chart"].exists)
        capture("Live readings")
        app.segmentedControls.buttons["1h"].tap()
        let isLeft = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isSelected == false"), object: live)
        XCTAssertEqual(XCTWaiter.wait(for: [isLeft], timeout: 5), .completed, "A new reading must not undo a tap on a range")
        app.buttons["Server options"].tap()
        let longerThanTheTimeBetweenReadings: TimeInterval = 3
        app.buttons["Edit server"].press(forDuration: longerThanTheTimeBetweenReadings)
        XCTAssertTrue(app.navigationBars["Edit server"].waitForExistence(timeout: 10), "A new reading must not cancel a touch in the menu")
        app.buttons["Cancel"].tap()
        XCTAssertTrue(app.navigationBars["Edit server"].waitForNonExistence(timeout: 10))
        removeServer(in: app)
    }

    @MainActor
    func testALostConnectionComesBackWithoutATouch() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        let name = addDockerServer(in: app, username: "flaky")
        open("server-card-" + name, in: app)
        let offline = app.staticTexts["Offline"]
        for _ in 1...2 {
            XCTAssertTrue(offline.waitForExistence(timeout: 20), app.debugDescription)
            XCTAssertTrue(offline.waitForNonExistence(timeout: 20), app.debugDescription)
        }
        removeServer(in: app)
    }

    @MainActor
    func testContainersOfAServer() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        let name = addDockerServer(in: app)

        app.tabBars.buttons["Containers"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["Docker version 29.1.0"].firstMatch.waitForExistence(timeout: 20))
        capture("Containers tab")
        open("container-server-" + name, in: app)
        XCTAssertTrue(app.buttons["container-portainer_agent"].waitForExistence(timeout: 20), app.debugDescription)
        XCTAssertEqual(app.descendants(matching: .any)["stat-Running"].value as? String, "5")
        capture("Containers of a server")
        app.buttons["filter-Running"].tap()
        open("container-portainer_agent", in: app)
        restartAndExpectNoSecondAction(on: "portainer_agent", openedBy: "container-portainer_agent", in: app)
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
        let status = app.staticTexts.matching(NSPredicate(format: "label MATCHES 'Up [0-9]+ seconds'")).firstMatch
        XCTAssertTrue(status.waitForExistence(timeout: 5), app.debugDescription)
        let firstStatus = status.label
        let top = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
        top.press(forDuration: 0.1, thenDragTo: top.withOffset(CGVector(dx: 0, dy: 400)))
        let isReadAgain = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label != %@", firstStatus), object: status)
        XCTAssertEqual(XCTWaiter.wait(for: [isReadAgain], timeout: 15), .completed, "A pull must read the server again")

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
    func testLoadOfAServer() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        let name = addDockerServer(in: app, username: "loaded", label: "Load")
        let card = app.buttons["server-card-" + name]
        let namesTheCauses = NSPredicate(format: "label CONTAINS 'photos-machine-learning' AND label CONTAINS 'photos-web' AND label CONTAINS 'download-sync is near the memory limit'")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: namesTheCauses, object: card)], timeout: 30), .completed, app.debugDescription)
        capture("Card of a busy server")
        open("server-card-" + name, in: app)
        XCTAssertTrue(app.staticTexts["download-sync uses 94% of its 536.9 MB."].waitForExistence(timeout: 20), app.debugDescription)
        capture("Load of a busy server")

        func top(_ container: String) -> CGFloat { app.buttons["load-" + container].frame.minY }
        scroll(to: "load-outside", in: app)
        capture("CPU by container")
        XCTAssertLessThan(top("photos-machine-learning"), top("postgres"))
        XCTAssertLessThan(top("postgres"), top("photos-web"))
        func waitForNewOrder() -> Bool {
            let wasFirst = top("home-hub") < top("media-server")
            return (0..<60).contains { _ in
                Thread.sleep(forTimeInterval: 0.25)
                return (top("home-hub") < top("media-server")) != wasFirst
            }
        }
        XCTAssertTrue(waitForNewOrder(), "The containers must change places")
        let row = app.buttons[top("home-hub") < top("media-server") ? "load-home-hub" : "load-media-server"]
        let container = row.identifier.dropFirst("load-".count)
        let longerThanTheTimeBetweenContainerReadings: TimeInterval = 12
        row.press(forDuration: longerThanTheTimeBetweenContainerReadings)
        XCTAssertTrue(app.navigationBars[String(container)].waitForExistence(timeout: 5), "A new order of the rows must not cancel a touch")
        app.navigationBars.buttons.element(boundBy: 0).tap()

        scroll(to: "load-bar-Memory", in: app)
        app.buttons["load-bar-Memory"].tap()
        XCTAssertTrue(app.staticTexts["Memory by container"].waitForExistence(timeout: 5))
        XCTAssertLessThan(top("photos-web"), top("photos-machine-learning"))
        XCTAssertFalse(app.buttons["load-proxy"].exists)
        open("load-show-all", in: app)
        scroll(to: "load-outside", in: app)
        XCTAssertTrue(app.buttons["load-proxy"].exists)
        XCTAssertFalse(app.buttons["load-nightly-backup"].exists)
        capture("Memory by container")
        open("load-download-sync", in: app)
        XCTAssertTrue(app.staticTexts["Near the memory limit"].waitForExistence(timeout: 5), app.debugDescription)
        capture("Container near its memory limit")
        app.buttons["action-stop"].tap()
        app.alerts["Stop download-sync?"].buttons["Stop"].tap()
        XCTAssertTrue(app.buttons["action-start"].waitForExistence(timeout: 20), "The page must stay open when its row is gone")
        XCTAssertFalse(app.staticTexts["Near the memory limit"].exists)
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.buttons["load-download-sync"].waitForNonExistence(timeout: 5))
        scroll(to: "load-photos-machine-learning", in: app)
        open("load-photos-machine-learning", in: app)
        XCTAssertEqual(value("stat-CPU", in: app), "66%, 2.7 cores")
        XCTAssertFalse(app.staticTexts["Near the memory limit"].exists)
        app.navigationBars.buttons.element(boundBy: 0).tap()
        scroll(to: "open-containers", in: app)
        open("open-containers", in: app)
        XCTAssertTrue(app.descendants(matching: .any)["stat-CPU"].waitForExistence(timeout: 5))
        capture("Containers of a busy server")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        removeServer(in: app)
    }

    @MainActor
    func testDockerPagesOfAServer() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        let name = addDockerServer(in: app)
        app.tabBars.buttons["Containers"].tap()
        open("container-server-" + name, in: app)
        XCTAssertTrue(app.buttons["container-portainer_agent"].waitForExistence(timeout: 20), app.debugDescription)

        open("section-Images", in: app)
        let used = app.descendants(matching: .any)["image-0a07c107c107"].firstMatch
        XCTAssertTrue(used.waitForExistence(timeout: 20), app.debugDescription)
        XCTAssertTrue(used.label.contains("codeberg.org/forgejo/forgejo, 16"), used.label)
        XCTAssertTrue(used.label.hasSuffix("1 container"), used.label)
        XCTAssertEqual(["Images", "Size", "Unused"].map { value("stat-" + $0, in: app) }, ["8", "4.1 GB", "2"])
        capture("Images")
        app.buttons["filter-Unused"].tap()
        XCTAssertTrue(used.waitForNonExistence(timeout: 5))
        app.buttons["filter-All"].tap()
        search("jellyfin", for: "Repository, tag, or ID", in: app)
        XCTAssertTrue(used.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.descendants(matching: .any)["image-0d37c137c137"].firstMatch.exists, app.debugDescription)
        capture("Image search")
        endSearch(in: app)

        open("section-Volumes", in: app)
        let volume = app.descendants(matching: .any)["volume-media_postgres"].firstMatch
        XCTAssertTrue(volume.waitForExistence(timeout: 20), app.debugDescription)
        XCTAssertTrue(volume.label.hasSuffix("2 containers"), volume.label)
        XCTAssertEqual(["Volumes", "In use", "Unused"].map { value("stat-" + $0, in: app) }, ["4", "3", "1"])
        capture("Volumes")
        app.buttons["filter-Unused"].tap()
        XCTAssertTrue(volume.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.descendants(matching: .any)["volume-old_downloads"].firstMatch.exists)

        open("section-Networks", in: app)
        let network = app.descendants(matching: .any)["network-media_default"].firstMatch
        XCTAssertTrue(network.waitForExistence(timeout: 20), app.debugDescription)
        XCTAssertTrue(network.label.contains("172.20.0.0/16"), network.label)
        XCTAssertEqual(["Networks", "Endpoints", "Empty"].map { value("stat-" + $0, in: app) }, ["5", "6", "1"])
        XCTAssertTrue(app.staticTexts["Built-in"].exists, app.debugDescription)
        capture("Networks")
        search("172.17", for: "Name, driver, or subnet", in: app)
        XCTAssertTrue(network.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.descendants(matching: .any)["network-bridge"].firstMatch.exists)
        endSearch(in: app)

        open("section-Containers", in: app)
        open("container-portainer_agent", in: app)
        open("open-logs", in: app)
        XCTAssertTrue(firstLogCount(in: app).waitForExistence(timeout: 20), app.debugDescription)
        XCTAssertTrue(newestLogLine(in: app).isHittable, "The page must open at the newest line")
        capture("Container logs")
        search("warn", for: "Filter logs", in: app)
        let warning = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'WARN portainer_agent retried a slow query'")).firstMatch
        XCTAssertTrue(warning.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.staticTexts["log-count"].label.wholeMatch(of: #/[45] of 2[0-9]{2} lines/#) != nil, app.staticTexts["log-count"].label)
        capture("Log filter")
        app.buttons["pause-logs"].tap()
        XCTAssertTrue(app.staticTexts["Paused"].waitForExistence(timeout: 5), app.debugDescription)
        let count = try XCTUnwrap(app.staticTexts["log-count"].label.split(separator: " ").first)
        app.buttons["log-actions"].tap()
        capture("Log actions")
        app.buttons["Copy \(count) lines"].tap()
        XCTAssertTrue(app.staticTexts["Copied \(count) lines"].waitForExistence(timeout: 5), app.debugDescription)
        capture("Copied logs")
        warning.press(forDuration: 1.5)
        let copyLine = app.buttons["Copy line"]
        XCTAssertTrue(copyLine.waitForExistence(timeout: 5), app.debugDescription)
        capture("Log line actions")
        // The menu can lose a tap while it opens. The text goes away after 4 seconds.
        var isCopied = false
        for _ in 0..<3 where !isCopied && copyLine.exists {
            copyLine.tap()
            isCopied = app.staticTexts["Copied 1 line"].waitForExistence(timeout: 3)
        }
        XCTAssertTrue(isCopied, app.debugDescription)
        app.buttons["log-actions"].tap()
        app.buttons["Share as file"].tap()
        expectShareSheet(in: app)
        endSearch(in: app)
        app.navigationBars.buttons.element(boundBy: 0).tap()
        app.navigationBars.buttons.element(boundBy: 0).tap()

        open("project-media", in: app)
        XCTAssertTrue(app.staticTexts["4/5 running"].waitForExistence(timeout: 5))
        capture("Compose project actions")
        restartAndExpectNoSecondAction(on: "media", openedBy: "project-media", in: app)
        app.buttons["action-stop"].tap()
        let confirmation = app.alerts["Stop media?"]
        XCTAssertTrue(confirmation.waitForExistence(timeout: 5))
        XCTAssertTrue(confirmation.staticTexts["This changes 4 containers on \(name)."].exists, confirmation.debugDescription)
        capture("Project confirmation")
        confirmation.buttons["Stop"].tap()
        XCTAssertTrue(app.staticTexts["0/5 running"].waitForExistence(timeout: 20), app.debugDescription)
        XCTAssertFalse(app.buttons["action-stop"].exists)
        app.buttons["action-start"].tap()
        app.alerts["Start media?"].buttons["Start"].tap()
        app.tabBars.buttons["Metrics"].tap()
        openServerEditor(in: app)
        let unsavedName = app.textFields["Name"]
        fill(unsavedName, "Unsaved")
        let failure = app.alerts["Could not start media on \(name)"]
        XCTAssertTrue(failure.waitForExistence(timeout: 60), app.debugDescription)
        XCTAssertTrue(failure.staticTexts["""
        4 of 5 containers started. Docker did not start nightly-backup. \
        Docker reported: error while mounting volume: no such device
        """].exists, failure.debugDescription)
        capture("Partial project failure")
        failure.buttons["OK"].tap()
        XCTAssertTrue(failure.waitForNonExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(unsavedName.exists, "The failure must not close the form")
        XCTAssertEqual(unsavedName.value as? String, "Unsaved")
        app.buttons["Cancel"].tap()
        app.tabBars.buttons["Containers"].tap()
        XCTAssertTrue(app.staticTexts["4/5 running"].waitForExistence(timeout: 20), app.debugDescription)
        open("open-logs", in: app)
        XCTAssertTrue(firstLogCount(in: app).waitForExistence(timeout: 20), app.debugDescription)
        capture("Project logs")

        app.terminate()
        app.launch()
        open("server-card-" + name, in: app)
        removeServer(in: app)
        XCTAssertTrue(app.buttons["server-card-" + name].waitForNonExistence(timeout: 5))
    }

    @MainActor
    func testDockerSystemOfAServer() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        let name = addDockerServer(in: app, username: "cleanup")
        app.tabBars.buttons["Containers"].tap()
        open("container-server-" + name, in: app)
        XCTAssertTrue(app.buttons["container-portainer_agent"].waitForExistence(timeout: 20), app.debugDescription)

        openSystem(in: app)
        let total = app.descendants(matching: .any)["disk-total"].firstMatch
        XCTAssertTrue(total.waitForExistence(timeout: 20), app.debugDescription)
        XCTAssertEqual(["CPUs", "Memory", "Images"].map { value("stat-" + $0, in: app) }, ["4", "8.1 GB", "8"])
        XCTAssertTrue(app.staticTexts["Root directory, /srv/storage/docker"].exists, app.debugDescription)
        XCTAssertEqual(total.label, "57.2 GB, used")
        XCTAssertEqual(app.descendants(matching: .any)["disk-Images"].firstMatch.label, "Images, 8 total, 6 in use, 4.1 GB, 805 MB reclaimable")
        capture("Docker system")

        search("backup", for: "Filter events", in: app)
        XCTAssertTrue(total.waitForNonExistence(timeout: 5))
        XCTAssertEqual(app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'event-'")).count, 2)
        capture("Event filter")
        endSearch(in: app)

        scroll(to: "clean-up", in: app)
        XCTAssertTrue(app.buttons["cleanup-dangling images"].isSelected && app.buttons["cleanup-build cache"].isSelected)
        XCTAssertFalse(app.buttons["cleanup-stopped containers"].isSelected || app.buttons["cleanup-unused volumes"].isSelected)
        capture("Cleanup")
        app.buttons["clean-up"].tap()
        let confirmation = app.alerts["Clean up \(name)?"]
        XCTAssertTrue(confirmation.waitForExistence(timeout: 5))
        XCTAssertTrue(confirmation.staticTexts["This removes dangling images and build cache from \(name)."].exists, confirmation.debugDescription)
        confirmation.buttons["Cancel"].tap()
        let progress = app.descendants(matching: .any)["cleanup-progress"].firstMatch
        XCTAssertFalse(progress.waitForExistence(timeout: 2), "Cancel must not start a cleanup")
        app.buttons["clean-up"].tap()
        confirmation.buttons["Clean up"].tap()
        XCTAssertTrue(progress.waitForExistence(timeout: 5), app.debugDescription)
        capture("Cleanup progress")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        open("container-server-" + name, in: app)
        open("container-portainer_agent", in: app)
        XCTAssertTrue(app.buttons["action-restart"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["action-restart"].isEnabled, "Container actions must wait for the cleanup")
        capture("Container during a cleanup")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        openSystem(in: app)
        XCTAssertTrue(total.waitForExistence(timeout: 10))
        XCTAssertTrue(progress.exists, "The progress must show after the page opens again")
        let result = app.descendants(matching: .any)["cleanup-result"].firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 40), app.debugDescription)
        XCTAssertTrue(result.label.contains("Docker freed 2.5 GB"), result.label)
        let isReadAgain = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == '54.7 GB, used'"), object: total)
        XCTAssertEqual(XCTWaiter.wait(for: [isReadAgain], timeout: 15), .completed, total.label)
        scroll(to: "cleanup-result", in: app)
        capture("Cleanup result")

        for part in ["stopped containers", "all unused images", "unused networks"] {
            scroll(to: "cleanup-" + part, in: app)
            app.buttons["cleanup-" + part].tap()
        }
        scroll(to: "clean-up", in: app)
        app.buttons["clean-up"].tap()
        XCTAssertTrue(confirmation.waitForExistence(timeout: 5))
        // A query by identifier takes at most 128 characters.
        XCTAssertEqual(confirmation.staticTexts.element(boundBy: 1).label, """
        This removes stopped containers, dangling images, all unused images, unused networks, and build cache from \(name). \
        The data in the stopped containers will be lost. To use an image again, you must download or build it again. \
        Docker removes the stopped containers first, so it also removes the images and networks that only they used.
        """)
        capture("Cleanup confirmation")
        confirmation.buttons["Clean up"].tap()
        XCTAssertTrue(progress.waitForExistence(timeout: 5), app.debugDescription)
        app.tabBars.buttons["Metrics"].tap()
        let failure = app.alerts["Could not finish the cleanup of \(name)"]
        XCTAssertTrue(failure.waitForExistence(timeout: 40), app.debugDescription)
        XCTAssertTrue(failure.staticTexts["""
        Docker did not finish removing unused networks. Docker reported: a prune operation is already running
        """].exists, failure.debugDescription)
        capture("Partial cleanup failure")
        failure.buttons["OK"].tap()
        app.tabBars.buttons["Containers"].tap()
        XCTAssertTrue(result.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(result.label.contains("Docker freed 276.6 MB"), result.label)
        capture("Partial cleanup result")
        open("section-Containers", in: app)
        XCTAssertTrue(app.buttons["project-media"].waitForExistence(timeout: 10))
        XCTAssertEqual(value("stat-Stopped", in: app), "0")

        app.terminate()
        app.launch()
        open("server-card-" + name, in: app)
        removeServer(in: app)
        XCTAssertTrue(app.buttons["server-card-" + name].waitForNonExistence(timeout: 5))
    }

    @MainActor
    func testLiveLogsOfAContainer() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        let name = addDockerServer(in: app)
        app.tabBars.buttons["Containers"].tap()
        open("container-server-" + name, in: app)
        open("container-portainer_agent", in: app)
        open("open-logs", in: app)
        let state = app.staticTexts["log-state"], pause = app.buttons["pause-logs"], latest = app.buttons["latest-logs"]
        func waitForState(_ label: String) {
            let shows = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", label), object: state)
            XCTAssertEqual(XCTWaiter.wait(for: [shows], timeout: 20), .completed, app.debugDescription)
        }
        func waitForNewLine() {
            let line = newestLogLine(in: app).label
            let isNew = NSPredicate { [self] _, _ in newestLogLine(in: app).label != line }
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: isNew, object: nil)], timeout: 15), .completed, app.debugDescription)
        }

        waitForState("Live")
        waitForNewLine()
        waitForNewLine()
        XCTAssertTrue(newestLogLine(in: app).isHittable, "The page must follow the newest line")
        capture("Live logs")
        let longerThanTheTimeBetweenNewLines: TimeInterval = 6
        let copy = app.buttons.matching(NSPredicate(format: "label MATCHES 'Copy [0-9]+ lines'")).firstMatch
        let copied = app.staticTexts.matching(NSPredicate(format: "label MATCHES 'Copied [0-9]+ lines'")).firstMatch
        var hasCopied = false
        // The page shows "Copied" for only 4 seconds, and a slow Mac can miss it.
        for _ in 0..<3 where !hasCopied {
            app.buttons["log-actions"].tap()
            copy.press(forDuration: longerThanTheTimeBetweenNewLines)
            hasCopied = copied.exists || copied.waitForExistence(timeout: 3)
            XCTAssertTrue(copy.waitForNonExistence(timeout: 5), "A new line must not cancel a touch in the menu")
        }
        XCTAssertTrue(hasCopied, "The menu must copy the lines")
        app.buttons["log-actions"].tap()
        app.buttons["Share as file"].press(forDuration: longerThanTheTimeBetweenNewLines)
        expectShareSheet(in: app)
        waitForNewLine()

        XCTAssertFalse(latest.exists)
        app.swipeDown()
        XCTAssertTrue(latest.waitForExistence(timeout: 5), app.debugDescription)
        sleep(1)
        let seen = app.staticTexts.matching(NSPredicate(format: "label CONTAINS ' completed in '")).allElementsBoundByIndex.first { $0.isHittable }
        let (label, frame) = try (XCTUnwrap(seen).label, XCTUnwrap(seen).frame)
        capture("Logs scrolled up")
        sleep(8)
        XCTAssertEqual(app.staticTexts[label].frame, frame, "New lines must not move the page")
        latest.tap()
        XCTAssertTrue(latest.waitForNonExistence(timeout: 5))
        XCTAssertTrue(newestLogLine(in: app).isHittable)
        waitForNewLine()

        // A tap on the status bar goes to the oldest line without a drag.
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 80, dy: 20)).tap()
        XCTAssertTrue(latest.waitForExistence(timeout: 5), app.debugDescription)
        sleep(5)
        capture("Logs after a tap on the status bar")
        XCTAssertTrue(latest.exists, "The page must stay at the oldest line")
        app.searchFields["Filter logs"].tap()
        sleep(1)
        endSearch(in: app)
        sleep(2)
        XCTAssertTrue(latest.exists, "The search field must not end the reading of older lines")
        latest.tap()
        XCTAssertTrue(latest.waitForNonExistence(timeout: 5))

        pause.tap()
        waitForState("Paused")
        let newest = newestLogLine(in: app).label
        sleep(8)
        XCTAssertEqual(newestLogLine(in: app).label, newest, "A pause must hold the lines")
        capture("Paused logs")
        app.searchFields["Filter logs"].tap()
        sleep(1)
        endSearch(in: app)
        sleep(2)
        capture("Paused logs after an empty filter")
        XCTAssertFalse(latest.exists, "The search field must not move the page")
        XCTAssertLessThanOrEqual(newestLogLine(in: app).frame.maxY, state.frame.minY, "The newest line must be completely visible")
        pause.tap()
        waitForState("Live")
        waitForNewLine()

        for text in ["", "retried", "no line has this text", ""] {
            if text.isEmpty { app.searchFields["Filter logs"].tap() } else { search(text, for: "Filter logs", in: app) }
            sleep(1)
            capture("Log filter '\(text)'")
            endSearch(in: app)
            sleep(2)
            capture("Logs after the filter '\(text)'")
            XCTAssertFalse(latest.exists, "The page must return to the newest line after the filter '\(text)'")
            XCTAssertTrue(newestLogLine(in: app).isHittable, app.debugDescription)
            waitForNewLine()
        }
        app.searchFields["Filter logs"].tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        app.swipeDown()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5), "A scroll must close the keyboard")
        app.swipeDown()
        XCTAssertTrue(latest.waitForExistence(timeout: 5), app.debugDescription)
        sleep(5)
        XCTAssertTrue(latest.exists, "A scroll after a filter must hold")

        app.terminate()
        app.launch()
        open("server-card-" + name, in: app)
        removeServer(in: app)
    }

    @MainActor
    func testAlertsWhileRangerIsClosed() throws {
        continueAfterFailure = false
        let fixture = URL(filePath: try XCTUnwrap(ProcessInfo.processInfo.environment["RANGER_FIXTURE"]))
        let stopSender = fixture.appending(path: "stop-sender")
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let app = XCUIApplication()
        app.launchEnvironment["RANGER_DEVICE_TOKEN"] = String(repeating: "5e", count: 32)
        let plain = addDockerServer(in: app, label: "Plain")
        let refused = addDockerServer(in: app, username: "refused", label: "Refused")
        let name = addDockerServer(in: app, username: "alerts", label: "Alerts")
        func row(_ server: String, shows text: String) {
            let label = app.descendants(matching: .any)["server-alerts-" + server].staticTexts[text]
            XCTAssertTrue(label.waitForExistence(timeout: 20), text + "\n" + app.debugDescription)
        }
        app.tabBars.buttons["Settings"].tap()
        let enable = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Alert notifications'")).firstMatch
        XCTAssertTrue(enable.waitForExistence(timeout: 5), app.debugDescription)
        if enable.isEnabled {
            row(name, shows: "Alert notifications are off on this iPhone")
            capture("Alerts are off")
            enable.tap()
            let allow = springboard.alerts.buttons["Allow"]
            XCTAssertTrue(allow.waitForExistence(timeout: 20), "iOS must ask for permission")
            allow.tap()
        }
        app.swipeUp()
        row(name, shows: "Alerts are on")
        row(plain, shows: "No alert sender")
        row(refused, shows: "Apple refused the test alert")
        row(refused, shows: "Apple’s answer: InvalidProviderToken")
        capture("Alerts of each server")
        app.buttons["Try again"].tap()
        row(refused, shows: "Alerts are on")
        row(refused, shows: "The sender finds no temperature sensor.")
        capture("Alerts without a temperature sensor")

        let attention = springboard.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", name + " needs attention")).firstMatch
        XCUIDevice.shared.press(.home)
        XCTAssertFalse(attention.waitForExistence(timeout: 30), "The sender sends the alert about the container")
        app.activate()
        try Data().write(to: stopSender)
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(attention.waitForExistence(timeout: 45), springboard.debugDescription)
        capture("Alert of the app")
        XCTAssertTrue(attention.label.contains("Docker: paperless is unhealthy"), attention.label)
        XCTAssertTrue(attention.label.contains("The alert sender does not run on this server"), attention.label)
        attention.tap()
        XCTAssertTrue(app.navigationBars[name].waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(app.staticTexts["The alert sender does not run on this server"].waitForExistence(timeout: 20), app.debugDescription)
        capture("Server of the alert")
        app.tabBars.buttons["Settings"].tap()
        app.swipeUp()
        row(name, shows: "The alert sender does not run")
        capture("Stopped alert sender")

        try FileManager.default.removeItem(at: stopSender)
        for server in [plain, refused, name] {
            app.terminate()
            app.launch()
            open("server-card-" + server, in: app)
            removeServer(in: app)
            XCTAssertTrue(app.buttons["server-card-" + server].waitForNonExistence(timeout: 5))
        }
    }

    @MainActor
    func testPastLoadOfAServer() throws {
        continueAfterFailure = false
        let fixture = URL(filePath: try XCTUnwrap(ProcessInfo.processInfo.environment["RANGER_FIXTURE"]))
        func requestedSeconds() throws -> [Int] {
            let requests = try String(contentsOf: fixture.appending(path: "timeline-requests-past.jsonl"), encoding: .utf8)
            return try requests.split(separator: "\n").map { try JSONDecoder().decode([String: Int].self, from: Data($0.utf8))["seconds"] ?? -1 }
        }
        let app = XCUIApplication()
        let name = addDockerServer(in: app, username: "past", label: "Past")
        open("server-card-" + name, in: app)
        let chart = app.descendants(matching: .any)["load-chart"], time = app.staticTexts["load-time"]
        let day = app.segmentedControls["load-range"].buttons["24h"], week = app.segmentedControls["load-range"].buttons["7d"]
        XCTAssertTrue(chart.waitForExistence(timeout: 30), app.debugDescription)
        func point(_ hoursAgo: Double) -> XCUICoordinate {
            let partWithoutTheLabels = 0.898
            return chart.coordinate(withNormalizedOffset: CGVector(dx: (24 - hoursAgo) / 24 * partWithoutTheLabels, dy: 0.5))
        }
        func expectGreatest(_ container: String, file: StaticString = #filePath, line: UInt = #line) {
            let value = chart.value as? String ?? ""
            XCTAssertTrue(value.contains(try! Regex("[0-9]+%, \(container) ")), value, file: file, line: line)
        }

        let top = chart.frame.minY
        point(12).press(forDuration: 0.05, thenDragTo: point(12).withOffset(CGVector(dx: 6, dy: -300)))
        XCTAssertLessThan(chart.frame.minY, top - 150, "A vertical swipe that starts on the chart must scroll the page")
        XCTAssertEqual(time.label, "Now")
        capture("Load now")

        point(20).press(forDuration: 0.05, thenDragTo: point(3.7))
        XCTAssertTrue(app.navigationBars[name].exists, "A drag to the right must not go back")
        XCTAssertNotEqual(time.label, "Now")
        expectGreatest("photos-machine-learning")
        XCTAssertTrue(app.buttons["load-photos-machine-learning"].exists)
        capture("Load in the past")
        point(15.1).tap()
        XCTAssertTrue(app.descendants(matching: .any)["load-media-server"].firstMatch.label.contains("Peak 82%"), app.debugDescription)
        capture("Short peak")
        point(9.7).tap()
        XCTAssertTrue(app.staticTexts["No container readings at this time."].exists, app.debugDescription)
        capture("Gap")
        app.buttons["load-now"].tap()
        XCTAssertEqual(time.label, "Now")

        week.tap()
        XCTAssertTrue(week.isSelected)
        capture("Load of a week")
        point(18).tap()
        XCTAssertTrue(time.label.contains(try! Regex("^[A-Z][a-z]{2}, [A-Z][a-z]{2} [0-9]+, ")), time.label)
        XCTAssertTrue(app.descendants(matching: .any)["load-old-importer"].firstMatch.exists, "A removed container stays in the past")
        scroll(to: "load-bar-Memory", in: app)
        app.buttons["load-bar-Memory"].tap()
        expectGreatest("photos-web")
        capture("Memory of a week")
        scroll(to: "history-chart", in: app)
        app.segmentedControls["history-range"].buttons["7d"].tap()
        XCTAssertTrue(app.segmentedControls["history-range"].buttons["7d"].isSelected)
        XCTAssertGreaterThanOrEqual(app.descendants(matching: .any)["history-chart"].children(matching: .any).count, 2, app.debugDescription)
        capture("History of a week")
        XCTAssertEqual(try requestedSeconds().prefix(2), [86_400, 604_800])

        app.terminate()
        app.launch()
        open("server-card-" + name, in: app)
        XCTAssertTrue(chart.waitForExistence(timeout: 30), app.debugDescription)
        XCTAssertTrue(day.isSelected)
        XCTAssertEqual(try requestedSeconds().filter { $0 >= 86_400 }, [86_400, 604_800], "The app does not ask again for the steps that it has")
        removeServer(in: app)
    }

    /// The chart has one element for each part of its time axis that has readings.
    @MainActor
    private func expectLastDay(of server: String, in app: XCUIApplication, isFull: Bool) {
        open("server-card-" + server, in: app)
        let chart = app.descendants(matching: .any)["history-chart"], day = app.segmentedControls["history-range"].buttons["24h"]
        XCTAssertTrue(day.waitForExistence(timeout: 30), app.debugDescription)
        day.tap()
        XCTAssertTrue(chart.waitForExistence(timeout: 20), app.debugDescription)
        XCTAssertTrue(day.isSelected, "A new reading must not undo a tap on a range")
        let parts = chart.children(matching: .any)
        if isFull {
            let isFilled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "count >= 8"), object: parts)
            XCTAssertEqual(XCTWaiter.wait(for: [isFilled], timeout: 30), .completed, app.debugDescription)
        } else {
            XCTAssertLessThanOrEqual(parts.count, 2, app.debugDescription)
        }
    }

    @MainActor
    func testHistoryOfTheTimeWhileRangerWasClosed() throws {
        continueAfterFailure = false
        let fixture = URL(filePath: try XCTUnwrap(ProcessInfo.processInfo.environment["RANGER_FIXTURE"]))
        let stopSender = fixture.appending(path: "stop-sender")
        addTeardownBlock { try? FileManager.default.removeItem(at: stopSender) }
        func requestedTimes() throws -> [Double] {
            let requests = try String(contentsOf: fixture.appending(path: "history-requests.jsonl"), encoding: .utf8)
            return try requests.split(separator: "\n").map { try JSONDecoder().decode([String: Double].self, from: Data($0.utf8))["after"] ?? -1 }
        }
        let app = XCUIApplication()
        // With this value, the app does its background refresh when it leaves the screen.
        app.launchEnvironment["RANGER_DEVICE_TOKEN"] = String(repeating: "5f", count: 32)
        try Data().write(to: stopSender)
        let name = addDockerServer(in: app, username: "stored", label: "Stored")
        expectLastDay(of: name, in: app, isFull: false)
        capture("24 hours without stored samples")

        app.terminate()
        try FileManager.default.removeItem(at: stopSender)
        app.launch()
        expectLastDay(of: name, in: app, isFull: true)
        capture("24 hours with stored samples")
        let network = app.buttons["history-Network"]
        for _ in 0..<4 where !network.isHittable { app.buttons["history-Disk"].swipeLeft() }
        network.tap()
        let isSelected = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isSelected == true"), object: network)
        XCTAssertEqual(XCTWaiter.wait(for: [isSelected], timeout: 10), .completed, app.debugDescription)
        capture("24 hours of network throughput with stored samples")
        XCTAssertEqual(try requestedTimes(), [0], "One connection reads the stored samples one time")

        XCUIDevice.shared.press(.home)
        let deadline = Date(timeIntervalSinceNow: 30)
        while try requestedTimes().count < 2, .now < deadline { usleep(200_000) }
        let times = try requestedTimes()
        XCTAssertEqual(times.count, 2, "The background refresh reads the stored samples")
        XCTAssertGreaterThan(try XCTUnwrap(times.last), Date.now.timeIntervalSince1970 - 3_600, "The app asks only for new samples")

        app.terminate()
        try Data().write(to: stopSender)
        app.launch()
        expectLastDay(of: name, in: app, isFull: true)
        capture("24 hours after a restart of the app")
        removeServer(in: app)
        XCTAssertTrue(app.buttons["server-card-" + name].waitForNonExistence(timeout: 5))
    }

    @MainActor
    func testLatestLogsOfABusyContainer() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        let name = addDockerServer(in: app, username: "busy")
        app.tabBars.buttons["Containers"].tap()
        open("container-server-" + name, in: app)
        open("container-portainer_agent", in: app)
        open("open-logs", in: app)
        let state = app.staticTexts["log-state"], count = app.staticTexts["log-count"], latest = app.buttons["latest-logs"]
        func newestLineBottom() throws -> CGFloat? {
            func rows(_ element: XCUIElementSnapshot) -> [CGRect] {
                (element.label.contains(" completed in ") ? [element.frame] : []) + element.children.flatMap(rows)
            }
            return try rows(app.snapshot()).filter { $0.minY > 180 && $0.minY < state.frame.minY }.map(\.maxY).max()
        }
        XCTAssertTrue(count.waitForExistence(timeout: 20), app.debugDescription)
        for round in 1...5 {
            // New lines that arrive at the moment of the tap keep the page at the end.
            for _ in 0..<4 where !latest.exists {
                app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 80, dy: 20)).tap()
                _ = latest.waitForExistence(timeout: 5)
            }
            XCTAssertTrue(latest.exists, app.debugDescription)
            let isLong = NSPredicate { _, _ in Int(count.label.filter(\.isNumber)) ?? 0 > 2_300 }
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: isLong, object: nil)], timeout: 60), .completed, count.label)
            latest.tap()
            var bottoms: [CGFloat?] = []
            for _ in 0..<10 {
                usleep(300_000)
                bottoms.append(try newestLineBottom())
                if bottoms.last == .some(nil) { capture("Empty logs page \(round)") }
            }
            let end = state.frame.minY
            XCTAssertTrue(bottoms.dropFirst(2).allSatisfy { $0.map { end - $0 < 60 } ?? false }, "The page must show the newest line: \(bottoms), end \(end)")
            XCTAssertFalse(latest.exists)
            capture("Latest of a busy container \(round)")
        }
        app.terminate()
        app.launch()
        open("server-card-" + name, in: app)
        removeServer(in: app)
    }

    @MainActor
    func testLogsComeBackAfterALostConnection() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        let name = addDockerServer(in: app, username: "flaky")
        app.tabBars.buttons["Containers"].tap()
        open("container-server-" + name, in: app)
        open("project-media", in: app)
        open("open-logs", in: app)
        let state = app.staticTexts["log-state"]
        for label in ["Live", "Reconnecting", "Live"] {
            let shows = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", label), object: state)
            XCTAssertEqual(XCTWaiter.wait(for: [shows], timeout: 30), .completed, app.debugDescription)
            XCTAssertTrue(newestLogLine(in: app).exists, "The lines must stay")
            capture("Logs of an unstable server " + label)
        }
        app.terminate()
        app.launch()
        open("server-card-" + name, in: app)
        removeServer(in: app)
    }

    @MainActor
    func testLogsStateThatDockerReturnsNone() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        let name = addDockerServer(in: app, username: "recreated")
        app.tabBars.buttons["Containers"].tap()
        open("container-server-" + name, in: app)
        open("container-portainer_agent", in: app)
        open("open-logs", in: app)
        let state = app.staticTexts["log-state"], failure = app.staticTexts["log-failure"]
        func waitForFailure(_ label: String, state expected: String) {
            let shows = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", label), object: failure)
            XCTAssertEqual(XCTWaiter.wait(for: [shows], timeout: 30), .completed, app.debugDescription)
            XCTAssertEqual(state.label, expected)
            XCTAssertTrue(newestLogLine(in: app).isHittable, "The lines must stay")
            capture("Logs " + expected + " with a failure")
        }
        waitForFailure("Docker did not return new lines.\nportainer_agent: No such container: 111111111111", state: "Unavailable")
        for _ in 1...2 { app.navigationBars.buttons.element(boundBy: 0).tap() }
        open("project-media", in: app)
        open("open-logs", in: app)
        waitForFailure("Some logs are unavailable.\njellyfin: No such container: 222222222222", state: "Live")
        app.terminate()
        app.launch()
        open("server-card-" + name, in: app)
        removeServer(in: app)
    }

    @MainActor
    func testComposeProjects() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        let name = addDockerServer(in: app, username: "compose", label: "NAS", port: ProcessInfo.processInfo.environment["RANGER_COMPOSE_PORT"] ?? "18766")
        func openProject(_ project: String) {
            app.tabBars.buttons["Containers"].tap()
            open("container-server-" + name, in: app)
            open("project-" + project, in: app)
        }
        func element(_ identifier: String) -> XCUIElement { app.descendants(matching: .any)[identifier].firstMatch }
        func press(_ button: String, in title: String, containing text: String, as picture: String) {
            let alert = app.alerts[title]
            XCTAssertTrue(alert.waitForExistence(timeout: 10), app.debugDescription)
            XCTAssertTrue(alert.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", text)).firstMatch.exists, alert.debugDescription)
            capture(picture)
            alert.buttons[button].tap()
        }
        func waitUntilEnabled(_ button: XCUIElement) {
            let isEnabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: button)
            XCTAssertEqual(XCTWaiter.wait(for: [isEnabled], timeout: 40), .completed, app.debugDescription)
        }
        let update = app.buttons["action-update"], down = app.buttons["action-down"], result = element("update-result")

        openProject("media")
        XCTAssertTrue(app.staticTexts["2/2 running"].waitForExistence(timeout: 20), app.debugDescription)
        waitUntilEnabled(update)
        capture("Compose project with Update and Down")
        open("open-compose-file", in: app)
        let text = element("compose-file-text")
        XCTAssertTrue(text.waitForExistence(timeout: 20), app.debugDescription)
        XCTAssertTrue(text.label.contains("PASSWORD: fixture-secret"), text.label)
        capture("Compose file")
        app.navigationBars.buttons.element(boundBy: 0).tap()

        update.tap()
        press("Update", in: "Update media?", containing: "Ranger runs docker compose pull and then docker compose up -d with compose.yml in /srv/media on \(name).", as: "Update confirmation")
        XCTAssertTrue(element("update-progress").waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertFalse(down.isEnabled, "Down must wait for the update")
        let gets = NSPredicate(format: "label CONTAINS 'Docker gets the new images.'")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: gets, object: element("update-progress"))], timeout: 20), .completed)
        capture("Update in progress")
        app.terminate()
        app.launch()
        openProject("media")
        XCTAssertTrue(element("update-progress").waitForExistence(timeout: 5), "The update must continue without the app")
        XCTAssertTrue(result.waitForExistence(timeout: 90), app.debugDescription)
        XCTAssertTrue(result.label.hasPrefix("Updated"), result.label)
        let status = app.staticTexts.matching(NSPredicate(format: "label MATCHES 'Up ([0-9]+ seconds|Less than a second)'"))
        XCTAssertTrue(status.firstMatch.waitForExistence(timeout: 20), "Docker must have a new container")
        capture("Updated project")

        waitUntilEnabled(down)
        down.tap()
        press("Down", in: "Take down media?", containing: "This removes 2 containers and the networks", as: "Down confirmation")
        XCTAssertTrue(app.staticTexts["No service containers"].waitForExistence(timeout: 60), app.debugDescription)
        XCTAssertFalse(element("container-media-web-1").exists || update.exists || result.exists, "Only the container of docker compose run stays")
        capture("Project after Down")
        app.navigationBars.buttons.element(boundBy: 0).tap()

        open("project-broken", in: app)
        waitUntilEnabled(update)
        update.tap()
        press("Update", in: "Update broken?", containing: "in /srv/broken on", as: "Update confirmation of a missing image")
        let failure = app.alerts["Could not update broken on \(name)"]
        XCTAssertTrue(failure.waitForExistence(timeout: 90), app.debugDescription)
        let message = "Docker could not get the new images. No container changed. The page of the project shows the reason."
        XCTAssertTrue(failure.staticTexts[message].exists, failure.debugDescription)
        capture("Failed pull alert")
        failure.buttons["OK"].tap()
        XCTAssertTrue(result.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(result.label.contains("Docker reported:") && result.label.contains("not found"), result.label)
        capture("Failed pull")
        app.navigationBars.buttons.element(boundBy: 0).tap()

        let reason = element("compose-unavailable")
        open("project-mixed", in: app)
        XCTAssertTrue(reason.waitForExistence(timeout: 30), app.debugDescription)
        XCTAssertTrue(reason.label.hasPrefix("Update is unavailable. The containers of this project name different compose files"), reason.label)
        XCTAssertFalse(update.exists)
        capture("Containers with different compose files")
        app.navigationBars.buttons.element(boundBy: 0).tap()

        open("project-portainer", in: app)
        XCTAssertTrue(reason.waitForExistence(timeout: 30), app.debugDescription)
        XCTAssertTrue(reason.label.hasPrefix("Update and the compose file are unavailable. Portainer probably manages this project."), reason.label)
        XCTAssertFalse(update.exists || app.buttons["open-compose-file"].exists)
        capture("Unreadable compose file")
        down.tap()
        press("Down", in: "Take down portainer?", containing: "For that, redeploy the stack in Portainer.", as: "Down confirmation of a Portainer stack")
        XCTAssertTrue(app.staticTexts["Project unavailable"].waitForExistence(timeout: 60), app.debugDescription)

        app.terminate()
        app.launch()
        open("server-card-" + name, in: app)
        removeServer(in: app)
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
        let monitorURL = app.textFields["Monitor URL"]
        for _ in 0..<4 where !monitorURL.exists {
            app.buttons["Collector"].tap()
            _ = monitorURL.waitForExistence(timeout: 3)
        }
        let name = "Test " + UUID().uuidString.prefix(6)
        fill(app.textFields["Name"], name)
        fill(monitorURL, origin)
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
        XCTAssertFalse(app.segmentedControls.buttons["Live"].exists)
        XCTAssertFalse(app.staticTexts["Where the load is"].exists)
        XCTAssertTrue(app.segmentedControls.buttons["1h"].isSelected)
        capture("Temperature alert on the test monitor")
        open("open-containers", in: app)
        XCTAssertTrue(app.staticTexts["Containers unavailable"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(app.buttons["section-Containers"].exists)
        app.navigationBars.buttons.element(boundBy: 0).tap()
        removeServer(in: app)
        XCTAssertTrue(row.waitForNonExistence(timeout: 5))
    }
}
