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
    static let service = "labrea-enclave"
    private static let magic: [UInt8] = [0x00, 0x4C, 0x42, 0x01]
    private static let publicKeyLength = 65

    struct Failure: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    /// Debug builds running unattended tests use a separate key without the
    /// user-presence requirement. Release builds don't contain this.
    private static var unattendedDebug: Bool {
        #if DEBUG
        return ProcessInfo.processInfo.environment["LABREA_DEBUG_SKIP_AUTH"] == "1"
        #else
        return false
        #endif
    }

    private static var account: String { unattendedDebug ? "key-v1-debug" : "key-v1" }

    static func isEncrypted(_ data: Data) -> Bool { data.starts(with: magic) }

    // MARK: key

    /// Loads the enclave key, creating it on first use. Passing an LAContext that
    /// has already been evaluated lets the decryption reuse that Touch ID approval.
    private static func privateKey(context: LAContext?) throws -> SecureEnclave.P256.KeyAgreement.PrivateKey {
        if let handle = try Keychain.getData(account, service: service) {
            return try SecureEnclave.P256.KeyAgreement.PrivateKey(
                dataRepresentation: handle, authenticationContext: context)
        }
        guard SecureEnclave.isAvailable else {
            throw Failure("this Mac has no Secure Enclave (Apple silicon or a T2 chip is required)")
        }
        var error: Unmanaged<CFError>?
        let flags: SecAccessControlCreateFlags = unattendedDebug ? [.privateKeyUsage] : [.privateKeyUsage, .userPresence]
        guard let access = SecAccessControlCreateWithFlags(
            nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, flags, &error) else {
            throw Failure("could not create access control: \(error?.takeRetainedValue().localizedDescription ?? "unknown")")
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
        guard let combined = box.combined else { throw Failure("encryption failed for \(name)") }
        return Data(magic) + ephemeralPublic + combined
    }

    /// Decrypts in the Secure Enclave. Without an evaluated `context`, the Secure
    /// Enclave shows its own Touch ID prompt.
    static func open(_ data: Data, name: String, context: LAContext?) throws -> String {
        guard isEncrypted(data), data.count > magic.count + publicKeyLength + 28 else {
            throw Failure("\(name) is not stored in labrea's encrypted format")
        }
        let body = Data(data.dropFirst(magic.count))
        let ephemeralPublic = Data(body.prefix(publicKeyLength))
        let peer = try P256.KeyAgreement.PublicKey(x963Representation: ephemeralPublic)
        let shared = try privateKey(context: context).sharedSecretFromKeyAgreement(with: peer)
        let box = try AES.GCM.SealedBox(combined: Data(body.dropFirst(publicKeyLength)))
        let plain = try AES.GCM.open(box, using: symmetricKey(shared, ephemeralPublic, name),
                                     authenticating: Data(name.utf8))
        return String(decoding: plain, as: UTF8.self)
    }

    private static func symmetricKey(_ shared: SharedSecret, _ ephemeralPublic: Data, _ name: String) -> SymmetricKey {
        shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: ephemeralPublic,
                                       sharedInfo: Data("labrea v1 \(name)".utf8), outputByteCount: 32)
    }
}
