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
        AlertRegistration(answer, at: Self.address, on: Self.start, replacing: nil)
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
        #expect(running.localAlerts(with: registration(try answer())) == [Self.memory])
        #expect(running.alerts == [Self.heat, Self.memory, Self.web, Self.disk])
        #expect(running.localAlerts(with: nil) == running.alerts)
    }

    @Test func thePhoneKeepsTheAlertsThatTheSenderCannotSend() throws {
        let running = try snapshotWithProblems([sender("running")])
        #expect(running.localAlerts(with: registration(try answer(temperature: false))) == [Self.heat, Self.memory])
        let refused = registration(try answer(apple: #"{"status":403,"reason":"InvalidProviderToken"}"#))
        #expect(running.localAlerts(with: refused) == running.alerts)
    }

    @Test(arguments: ["exited", "restarting", "paused", nil])
    func thePhoneAlertsItselfWhenTheSenderDoesNotRun(state: String?) throws {
        let alerts = try snapshotWithProblems(state.map { [sender($0)] } ?? []).localAlerts(with: registration(try answer()))
        #expect(Set(alerts).isSuperset(of: [Self.heat, Self.memory, Self.web, Self.disk, Self.noSender]))
    }

    @Test func onlyARegisteredPhoneMissesTheSender() throws {
        #expect(try !snapshotWithProblems([], registered: false).alerts.contains(Self.noSender))
        let unknown = try snapshotWithProblems([], error: "Docker is unavailable")
        #expect(!unknown.alerts.contains(Self.noSender))
        #expect(unknown.localAlerts(with: registration(try answer())) == [Self.heat, Self.memory, Self.disk])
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

    @Test func aLaterAnswerKeepsWhatAppleSaid() throws {
        let later = AlertRegistration(try answer(temperature: false, apple: "null"), at: Self.address, on: Self.start, replacing: registration(try answer()))
        #expect(later.isAccepted && !later.answer.temperature)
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

    @Test func settingsSaysWhatTheSenderCanDo() throws {
        let saved = registration(try answer(temperature: false)), running = [sender("running")]
        #expect(state(running, saved).title == "Alerts are on")
        #expect(state(running, saved).details == ["The sender finds no temperature sensor."])
        #expect(state(nil, saved).title == "Alerts were on at the last reading")
        #expect(state(running).title == "Turning on alerts…")
        #expect(state(running, saved, isAllowed: false).title == "Alert notifications are off on this iPhone")
        #expect(state([sender("exited")], saved).title == "The alert sender does not run")
        #expect(state([], saved).title == "The alert sender is not on this server anymore")
        #expect(state(running, failure: "Set the key first.").details == ["Set the key first."])
    }

    @Test func settingsSaysWhyAppleRefused() throws {
        let running = [sender("running")]
        let refused = state(running, registration(try answer(apple: #"{"status":403,"reason":"InvalidProviderToken"}"#)))
        #expect(refused.title == "Apple refused the test alert")
        #expect(refused.details == ["Check the Apple key and its key ID on the server.", "Apple’s answer: InvalidProviderToken"])
        #expect(state(running, registration(try answer(apple: #"{"status":null,"reason":null}"#))).title == "The server could not reach Apple")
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
