import CryptoKit
import Foundation

struct Fixture: Decodable {
    struct Alert: Decodable, Equatable {
        let server: UUID
        let problems: [String]
    }
    let privateKey: Data
    let sealed: Data
    let alert: Alert
}

func open(_ sealed: Data, with key: Curve25519.KeyAgreement.PrivateKey, info: String = "ranger/alert/v1") throws -> Data {
    var recipient = try HPKE.Recipient(privateKey: key, ciphersuite: .Curve25519_SHA256_ChachaPoly,
                                       info: Data(info.utf8), encapsulatedKey: sealed.prefix(32))
    return try recipient.open(sealed.dropFirst(32))
}

let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: URL(fileURLWithPath: "Monitor/sealed-alert.json")))
let key = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: fixture.privateKey)
let alert = try JSONDecoder().decode(Fixture.Alert.self, from: open(fixture.sealed, with: key))
precondition(alert == fixture.alert, "The sealed text of the monitor has different contents")
precondition((try? open(fixture.sealed, with: .init())) == nil, "A different key opened the text")
precondition((try? open(fixture.sealed, with: key, info: "other")) == nil, "A text for a different purpose opened")
print("CryptoKit opens the sealed alert of the monitor")
