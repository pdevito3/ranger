import CryptoKit
import Foundation
import Security

enum AlertEncryptionKey {
    static func publicKey() throws -> Data { try privateKey().publicKey.rawRepresentation }

    private static func privateKey() throws -> Curve25519.KeyAgreement.PrivateKey {
        let item = try SharedKeychain.item(service: "com.paul.ranger.push", account: "key")
        var value: CFTypeRef?
        let status = SecItemCopyMatching(item.merging([kSecReturnData as String: true]) { $1 } as CFDictionary, &value)
        if status == errSecSuccess, let data = value as? Data { return try .init(rawRepresentation: data) }
        guard status == errSecItemNotFound else { throw unavailable }
        let key = Curve25519.KeyAgreement.PrivateKey()
        let new: [String: Any] = [kSecValueData as String: key.rawRepresentation,
                                  kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        guard SecItemAdd(item.merging(new) { $1 } as CFDictionary, nil) == errSecSuccess else { throw unavailable }
        return key
    }

    private static let unavailable = RangerError("The key for alerts is not available in the Keychain of this iPhone.")
}
