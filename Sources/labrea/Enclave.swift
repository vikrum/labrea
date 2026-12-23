import CryptoKit
import Foundation
import LocalAuthentication

/// Encrypts every value to a P-256 key that lives in this Mac's Secure Enclave.
///
/// - The private key is generated inside the Secure Enclave and can't be exported.
///   What gets stored (keychain service `labrea-enclave`) is an opaque handle that
///   only this Mac's Secure Enclave can use.
/// - The key requires user presence (Touch ID or the login password), enforced by
///   the Secure Enclave itself, for every decryption.
/// - Encrypting needs only the public key, so storing a value never prompts.
///
/// Format of a stored value (ECIES):
///
///     magic "\0LB\u{1}" | ephemeral P-256 public key (65 bytes, X9.63) | AES-GCM nonce+ciphertext+tag
///
/// The AES key is HKDF-SHA256(ECDH(ephemeral, enclave key), salt: ephemeral public key,
/// info: "labrea v1 " + name), and the key name is also the AES-GCM associated data,
/// so a ciphertext can't be moved to another name.
enum Enclave {
    private static let service = "labrea-enclave"
    private static let magic: [UInt8] = [0x00, 0x4C, 0x42, 0x01]
    private static let publicKeyLength = 65

    /// Unattended debug tests use a separate key without the user-presence requirement.
    private static var unattendedDebug: Bool { TouchID.skippedForDebugTests }

    private static var account: String { unattendedDebug ? "key-v1-debug" : "key-v1" }

    // MARK: key

    /// Loads the enclave key, creating it on first use. An evaluated LAContext lets
    /// the Secure Enclave accept that Touch ID approval instead of prompting again.
    private static func privateKey(context: LAContext?) throws -> SecureEnclave.P256.KeyAgreement.PrivateKey {
        if let handle = try Keychain.getData(account, service: service) {
            return try SecureEnclave.P256.KeyAgreement.PrivateKey(
                dataRepresentation: handle, authenticationContext: context)
        }
        guard SecureEnclave.isAvailable else {
            throw LabreaError("this Mac has no Secure Enclave (Apple silicon or a T2 chip is required)")
        }
        var error: Unmanaged<CFError>?
        let flags: SecAccessControlCreateFlags = unattendedDebug ? [.privateKeyUsage] : [.privateKeyUsage, .userPresence]
        guard let access = SecAccessControlCreateWithFlags(
            nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, flags, &error) else {
            throw LabreaError("could not create access control: \(error?.takeRetainedValue().localizedDescription ?? "unknown")")
        }
        let key = try SecureEnclave.P256.KeyAgreement.PrivateKey(accessControl: access)
        do {
            try Keychain.setData(key.dataRepresentation, for: account, service: service,
                                 description: "labrea Secure Enclave key handle (usable only on this Mac)")
        } catch let failure as Keychain.Failure where failure.status == errSecDuplicateItem {
            // Another labrea process created it first; use that one.
            return try privateKey(context: context)
        }
        return key
    }

    // MARK: encrypt / decrypt

    static func seal(_ value: String, name: String) throws -> Data {
        let recipient = try privateKey(context: nil).publicKey
        let ephemeral = P256.KeyAgreement.PrivateKey()
        let shared = try ephemeral.sharedSecretFromKeyAgreement(with: recipient)
        let ephemeralPublic = ephemeral.publicKey.x963Representation
        let box = try AES.GCM.seal(Data(value.utf8), using: symmetricKey(shared, ephemeralPublic, name),
                                   authenticating: Data(name.utf8))
        guard let combined = box.combined else { throw LabreaError("encryption failed for \(name)") }
        return Data(magic) + ephemeralPublic + combined
    }

    /// Decrypts values in the Secure Enclave using one Touch ID approval. The key
    /// handle is loaded once, however many values are opened.
    struct Decryptor {
        private let key: SecureEnclave.P256.KeyAgreement.PrivateKey

        init(context: LAContext) throws {
            key = try Enclave.privateKey(context: context)
        }

        func open(_ data: Data, name: String) throws -> String {
            try Enclave.open(data, name: name, using: valueKey(data, name: name))
        }

        func valueKey(_ data: Data, name: String) throws -> SymmetricKey {
            guard data.starts(with: magic), data.count > magic.count + publicKeyLength + 28 else {
                throw LabreaError("\(name) is not stored in labrea's encrypted format")
            }
            let body = Data(data.dropFirst(magic.count))
            let ephemeralPublic = Data(body.prefix(publicKeyLength))
            let peer = try P256.KeyAgreement.PublicKey(x963Representation: ephemeralPublic)
            let shared = try key.sharedSecretFromKeyAgreement(with: peer)
            return Enclave.symmetricKey(shared, ephemeralPublic, name)
        }
    }

    static func open(_ data: Data, name: String, using key: SymmetricKey) throws -> String {
        let box = try AES.GCM.SealedBox(combined: Data(data.dropFirst(magic.count + publicKeyLength)))
        let plain = try AES.GCM.open(box, using: key, authenticating: Data(name.utf8))
        return String(decoding: plain, as: UTF8.self)
    }

    private static func symmetricKey(_ shared: SharedSecret, _ ephemeralPublic: Data, _ name: String) -> SymmetricKey {
        shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: ephemeralPublic,
                                       sharedInfo: Data("labrea v1 \(name)".utf8), outputByteCount: 32)
    }
}
