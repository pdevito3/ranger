import CryptoKit
import Foundation
import Security
import Testing
@testable import Ranger

struct AlertSenderTests {
    private static let accepted = AlertSender.Answer.Apple(status: 200, reason: nil)
    private static let address = AlertRegistration.Address(container: "a", token: "01")
    private static let start = Date(timeIntervalSince1970: 1_000_000)

    private func answer(temperature: Bool = true, apple: String = #"{"status":200,"reason":null}"#) throws -> AlertSender.Answer {
        try AlertSender.answer(in: #"{"containers":true,"temperature":\#(temperature),"disk":true,"apple":\#(apple)}"#)
    }

    private func registration(_ answer: AlertSender.Answer) -> AlertRegistration {
        AlertRegistration(address: Self.address, date: Self.start, answer: answer)
    }

    private func sender(_ state: String) -> ManagedContainer {
        ManagedContainer(id: "a", name: "ranger", image: "ranger", state: state, isAlertSender: true)
    }

    private func snapshotWithProblems(_ containers: [ManagedContainer], error: String? = nil, registered: Bool = true) throws -> Snapshot {
        let sick = ManagedContainer(id: "b", name: "web", image: "web", state: "running", status: "Up 1 hour (unhealthy)")
        var history = LocalHistory()
        for second in stride(from: 0.0, through: 360, by: 60) {
            let hot = Reading(timestamp: 0, temperature: 90, memoryPercent: 95, diskPercent: 95, load: 1, freshFor: nil)
            history.observe(hot, containers: containers + [sick], containersError: error, controlsEnabled: false,
                            expectsAlertSender: registered, at: second)
        }
        return try #require(history.snapshot)
    }

    private static let memory = "Memory usage at or above 90% for 5 minutes", web = "Docker: web is unhealthy"
    private static let heat = "Temperature at or above 80°C for 5 minutes", disk = "Disk usage at or above 90%"
    private static let noSender = "The alert sender does not run on this server"

    @Test func thePhoneLeavesTheAlertsOfARunningSenderToIt() throws {
        let running = try snapshotWithProblems([sender("running")])
        #expect(running.localAlerts(with: registration(try answer()), at: Self.start) == [Self.memory])
        #expect(running.alerts == [Self.heat, Self.memory, Self.web, Self.disk])
        #expect(running.localAlerts(with: nil, at: Self.start) == running.alerts)
    }

    @Test func thePhoneKeepsTheAlertsThatTheSenderCannotSend() throws {
        let running = try snapshotWithProblems([sender("running")])
        #expect(running.localAlerts(with: registration(try answer(temperature: false)), at: Self.start) == [Self.heat, Self.memory])
        let refused = registration(try answer(apple: #"{"status":403,"reason":"InvalidProviderToken"}"#))
        #expect(running.localAlerts(with: refused, at: Self.start) == running.alerts)
    }

    @Test(arguments: ["exited", "restarting", "paused", nil])
    func thePhoneAlertsItselfWhenTheSenderDoesNotRun(state: String?) throws {
        let alerts = try snapshotWithProblems(state.map { [sender($0)] } ?? []).localAlerts(with: registration(try answer()), at: Self.start)
        #expect(Set(alerts).isSuperset(of: [Self.heat, Self.memory, Self.web, Self.disk, Self.noSender]))
    }

    @Test func onlyARegisteredPhoneMissesTheSender() throws {
        #expect(try !snapshotWithProblems([], registered: false).alerts.contains(Self.noSender))
        let unknown = try snapshotWithProblems([], error: "Docker is unavailable")
        #expect(!unknown.alerts.contains(Self.noSender))
        #expect(unknown.localAlerts(with: registration(try answer()), at: Self.start) == [Self.heat, Self.memory, Self.disk])
    }

    @Test func aRegistrationIsDueAgainAfterADayOrAChange() throws {
        let saved = registration(try answer())
        let hour = 3_600.0
        #expect(saved.isCurrent(for: Self.address, at: Self.start + 23 * hour))
        #expect(!saved.isCurrent(for: Self.address, at: Self.start + 24 * hour))
        #expect(!saved.isCurrent(for: Self.address, at: Self.start - hour))
        #expect(!saved.isCurrent(for: .init(container: "a", token: "02"), at: Self.start))
        #expect(!saved.isCurrent(for: .init(container: "b", token: "01"), at: Self.start))
        #expect(!registration(try answer(apple: #"{"status":null,"reason":null}"#)).isCurrent(for: Self.address, at: Self.start))
    }

    @Test func anAnswerWithoutATestAlertMeansThatAppleAcceptedOneBefore() throws {
        #expect(state([sender("running")], registration(try answer(apple: "null"))).title == "Alerts are on")
    }

    @Test func aNewSenderThatDoesNotKnowThePhoneIsNotTrusted() throws {
        let new = ManagedContainer(id: "new", name: "ranger", image: "ranger", state: "running", isAlertSender: true)
        let saved = registration(try answer()), running = try snapshotWithProblems([new])
        #expect(running.localAlerts(with: saved, at: Self.start) == running.alerts)
        #expect(state([new], saved).title == "Turning on alerts…")
        #expect(state([new], saved, failure: "Set the key first.").title == "Ranger could not turn on alerts")
    }

    @Test func anOldRegistrationIsNotTrusted() throws {
        let running = try snapshotWithProblems([sender("running")]), saved = registration(try answer())
        #expect(running.localAlerts(with: saved, at: Self.start + 47 * 3_600) == [Self.memory])
        #expect(running.localAlerts(with: saved, at: Self.start + 48 * 3_600) == running.alerts)
    }

    @Test(arguments: [
        (ManagedContainer(id: "c", name: "job", image: "job", state: "restarting"), "Docker: job is restarting"),
        (ManagedContainer(id: "c", name: "job", image: "job", state: "running", status: "Up 1 hour (unhealthy)", isOneOff: true), "Docker: job is unhealthy")
    ])
    func thePhoneReportsAContainerThatTheSenderIgnores(container: ManagedContainer, alert: String) throws {
        let running = try snapshotWithProblems([sender("running"), container])
        #expect(running.localAlerts(with: registration(try answer()), at: Self.start) == [Self.memory, alert])
    }

    private func state(_ containers: [ManagedContainer]?, _ registration: AlertRegistration? = nil, isRegistering: Bool = false,
                       failure: String? = nil, isAllowed: Bool = true) -> ServerAlerts {
        ServerAlerts(readableInventory: containers, registration: registration, isRegistering: isRegistering, failure: failure, isAllowed: isAllowed)
    }

    @Test func settingsStaysCalmWithoutASender() {
        for state in [state([]), state(nil), state([], failure: "No network", isAllowed: false)] {
            #expect(state.title == "No alert sender" && state.details.isEmpty && state.severity == nil)
        }
    }

    @MainActor
    @Test func settingsKeepsAFailureWhileTheServerCannotBeReached() async throws {
        let registrar = AlertRegistrar(), host = Host(id: UUID(), name: "Attic", url: try #require(URL(string: "ssh://ranger@127.0.0.1")))
        defer { registrar.forget(host) }
        registrar.failedToGetToken(CocoaError(.featureUnsupported))
        #expect(registrar.state(of: host, inventory: nil).title == "No alert sender")

        registrar.received(token: "5e")
        registrar.update(host, with: [sender("running")])
        await registrar.finishRegistrations()
        // The unit tests have no permission for alerts.
        for inventory in [[sender("running")], nil] {
            #expect(registrar.state(of: host, inventory: inventory).title != "No alert sender")
        }
        registrar.update(host, with: [])
        #expect(registrar.state(of: host, inventory: nil).title == "No alert sender")
    }

    @Test func settingsSaysWhatTheSenderCanDo() throws {
        let saved = registration(try answer(temperature: false)), running = [sender("running")]
        #expect(state(running, saved).title == "Alerts are on")
        #expect(state(running, saved).details == ["The sender finds no temperature sensor."])
        #expect(state(nil, saved).title == "Alerts were on at the last reading")
        #expect(state(running).title == "Turning on alerts…")
        #expect(state(running, saved, isAllowed: false).title == "Alert notifications are off on this iPhone")
        #expect(state([sender("exited")], saved).title == "The alert sender does not run")
        #expect(state([], saved).title == "The alert sender is not on this server anymore")
        for inventory in [running, nil] {
            #expect(state(inventory, failure: "Set the key first.").details == ["Set the key first."])
        }
    }

    @Test func settingsSaysWhyAppleRefused() throws {
        let running = [sender("running")]
        let refused = state(running, registration(try answer(apple: #"{"status":403,"reason":"InvalidProviderToken"}"#)))
        #expect(refused.title == "Apple refused the test alert")
        #expect(refused.details == ["Check the Apple key and its key ID on the server.", "Apple’s answer: InvalidProviderToken"])
        let offline = state(running, registration(try answer(apple: #"{"status":null,"reason":"No route"}"#)))
        #expect(offline.title == "The server could not reach Apple" && offline.details == ["No route"])
    }

    @Test func theKeyStaysTheSameInTheGroupThatExtensionsCanRead() throws {
        let sent = try AlertEncryptionKey.publicKey()
        #expect(try sent.count == 32 && AlertEncryptionKey.publicKey() == sent)
        let group = try #require(Bundle.main.object(forInfoDictionaryKey: "RangerSummaryGroup") as? String)
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrAccessGroup as String: group,
                                    kSecAttrService as String: "com.paul.ranger.push", kSecReturnData as String: true]
        var value: CFTypeRef?
        #expect(SecItemCopyMatching(query as CFDictionary, &value) == errSecSuccess)
        let key = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: try #require(value as? Data))
        #expect(key.publicKey.rawRepresentation == sent)
    }
}
