import CryptoKit
import UserNotifications

struct SealedAlert: Decodable, Equatable {
    let server: UUID
    let problems: [String]
    private(set) var test: Bool? = nil

    init(in push: [AnyHashable: Any], openedWith key: Curve25519.KeyAgreement.PrivateKey) throws {
        guard let text = push["sealed"] as? String, let sealed = Data(base64Encoded: text) else { throw CocoaError(.coderReadCorrupt) }
        let keyLength = 32
        var recipient = try HPKE.Recipient(privateKey: key, ciphersuite: .Curve25519_SHA256_ChachaPoly,
                                           info: Data("ranger/alert/v1".utf8), encapsulatedKey: sealed.prefix(keyLength))
        self = try JSONDecoder().decode(Self.self, from: recipient.open(sealed.dropFirst(keyLength)))
    }

    func content(for push: UNNotificationContent, servers: [WidgetHostSummary]) -> UNNotificationContent {
        guard let content = push.mutableCopy() as? UNMutableNotificationContent else { return push }
        if let server = servers.first(where: { $0.id == server }) {
            content.title = server.name
            content.body = if !problems.isEmpty { problems.joined(separator: "\n") }
                else if test == true { "Alerts are on. This is a test." }
                else { "All is OK again." }
        } else {
            // To hide a push completely, an app needs an entitlement that Apple gives on request.
            content.body = "A server that you removed from Ranger still sends alerts. To stop them, add the server and remove it again."
            content.sound = nil
            content.interruptionLevel = .passive
        }
        return content
    }
}

extension UNNotificationContent {
    func openingSealedAlert() -> UNNotificationContent {
        guard let alert = try? SealedAlert(in: userInfo, openedWith: AlertEncryptionKey.privateKey()),
              let servers = try? WidgetCache.read() else { return self }
        return alert.content(for: self, servers: servers)
    }
}
