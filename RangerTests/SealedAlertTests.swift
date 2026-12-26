import CryptoKit
import Foundation
import Testing
import UserNotifications
@testable import Ranger

struct SealedAlertTests {
    private static let attic = UUID(), cellar = UUID()
    private static let servers = [server("Cellar", cellar), server("Attic", attic)]

    private static func server(_ name: String, _ id: UUID) -> WidgetHostSummary {
        WidgetHostSummary(name: name, observedAt: nil, isOffline: false, temperatureCelsius: nil, alertCount: 0, id: id)
    }

    private func push(_ text: String, sealedFor key: Data) throws -> UNNotificationContent {
        var sender = try HPKE.Sender(recipientKey: Curve25519.KeyAgreement.PublicKey(rawRepresentation: key), ciphersuite: .Curve25519_SHA256_ChachaPoly,
                                     info: Data("ranger/alert/v1".utf8))
        let sealed = try sender.seal(Data(text.utf8))
        return push(sealed: (sender.encapsulatedKey + sealed).base64EncodedString())
    }

    private func push(sealed: String) -> UNNotificationContent {
        let push = UNMutableNotificationContent()
        push.title = "Ranger"
        push.body = "One of your servers has news."
        push.sound = .default
        push.userInfo = ["sealed": sealed]
        return push
    }

    private func shown(_ text: String) throws -> UNNotificationContent {
        let key = Curve25519.KeyAgreement.PrivateKey()
        let push = try push(text, sealedFor: key.publicKey.rawRepresentation)
        return try SealedAlert(in: push.userInfo, openedWith: key).content(for: push, servers: Self.servers)
    }

    @Test func thePhoneOpensWhatThePythonSenderSealed() throws {
        struct Fixture: Decodable {
            struct Alert: Decodable {
                let server: UUID
                let problems: [String]
            }
            let privateKey: Data
            let sealed: String
            let alert: Alert
        }
        let file = try #require(Bundle(for: LiveConnectionTests.self).url(forResource: "sealed-alert", withExtension: "json"))
        let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: file))
        let alert = try SealedAlert(in: ["sealed": fixture.sealed], openedWith: .init(rawRepresentation: fixture.privateKey))
        #expect(alert.server == fixture.alert.server && alert.problems == fixture.alert.problems)
    }

    @Test func anAlertShowsTheServerAndItsProblems() throws {
        let alert = try shown(#"{"server":"\#(Self.attic)","problems":["web stopped with exit code 1","Disk usage at or above 90%"]}"#)
        #expect(alert.title == "Attic" && alert.body == "web stopped with exit code 1\nDisk usage at or above 90%")
        #expect(alert.sound == .default && alert.interruptionLevel == .active)
    }

    @Test func anAlertWithoutProblemsIsGoodNewsOrATest() throws {
        #expect(try shown(#"{"server":"\#(Self.attic)","problems":[]}"#).body == "All is OK again.")
        #expect(try shown(#"{"server":"\#(Self.attic)","problems":[],"test":true}"#).body == "Alerts are on. This is a test.")
    }

    @Test func anAlertOfARemovedServerIsQuietAndNamesNoServer() throws {
        let alert = try shown(#"{"server":"\#(UUID())","problems":["web stopped with exit code 1"]}"#)
        #expect(alert.title == "Ranger" && alert.body.hasPrefix("A server that you removed from Ranger still sends alerts."))
        #expect(alert.sound == nil && alert.interruptionLevel == .passive)
    }

    @Test func theKeyOfThisPhoneOpensAnAlertAndTheGeneralTextStaysForOthers() throws {
        let before = try WidgetCache.read()
        defer { try? WidgetCache.write(before) }
        try WidgetCache.write(Self.servers)
        let text = #"{"server":"\#(Self.attic)","problems":["web stopped with exit code 1"]}"#
        let opened = try push(text, sealedFor: AlertEncryptionKey.publicKey()).openingSealedAlert()
        #expect(opened.title == "Attic" && opened.body == "web stopped with exit code 1")

        let otherKey = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        for unreadable in [try push(text, sealedFor: otherKey), push(sealed: "AAAA"), push(sealed: "?")] {
            let general = unreadable.openingSealedAlert()
            #expect(general.title == "Ranger" && general.body == "One of your servers has news." && general.sound == .default)
        }
    }
}
