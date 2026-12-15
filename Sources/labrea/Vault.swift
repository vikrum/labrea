import Foundation

/// The error for failures that only need a message.
struct LabreaError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct Entry: Codable, Identifiable, Equatable, Sendable {
    var name: String
    var active: Bool
    /// Set for keys that belong to an AWS profile. Those are served by
    /// `labrea aws` and shown on the AWS tab, never exported by `labrea env`.
    var profile: String? = nil
    var id: String { name }
}

/// The list of key names and which are active lives in a small JSON file;
/// the values live only in the keychain. Every mutation re-reads the file first,
/// so the app and the CLI can both change it without clobbering each other.
enum Vault {
    struct Config: Codable {
        var entries: [Entry] = []
    }

    enum Problem: LocalizedError {
        case invalidName(String)
        case unknown(String)
        case emptyValue

        var errorDescription: String? {
            switch self {
            case .invalidName(let n):
                return "'\(n)' is not a valid variable name (letters, digits and _, not starting with a digit)"
            case .unknown(let n):
                return "no key named '\(n)'"
            case .emptyValue:
                return "value is empty"
            }
        }
    }

    static var directory: URL {
        if let dir = ProcessInfo.processInfo.environment["LABREA_CONFIG_DIR"], !dir.isEmpty {
            return URL(fileURLWithPath: dir, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/labrea", isDirectory: true)
    }

    static var configURL: URL { directory.appendingPathComponent("config.json") }

    static func isValidName(_ name: String) -> Bool {
        guard let first = name.unicodeScalars.first else { return false }
        let head = CharacterSet.letters.union(CharacterSet(charactersIn: "_"))
        let tail = head.union(.decimalDigits)
        return name.unicodeScalars.allSatisfy { $0.isASCII && tail.contains($0) }
            && first.isASCII && head.contains(first)
    }

    // MARK: config file

    static func load() throws -> Config {
        guard let data = try? Data(contentsOf: configURL) else { return Config() }
        return try JSONDecoder().decode(Config.self, from: data)
    }

    private static func save(_ config: Config) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(config).write(to: configURL, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configURL.path)
    }

    private static func mutate(_ body: (inout Config) throws -> Void) throws {
        var config = try load()
        try body(&config)
        try save(config)
    }

    // MARK: operations

    static func entries() throws -> [Entry] { try load().entries }

    /// Store or replace a value. `activeIfNew` decides the checkmark for a key
    /// that didn't exist yet; an existing key keeps its current state.
    static func set(_ name: String, value: String, activeIfNew: Bool = true, profile: String? = nil) throws {
        guard isValidName(name) else { throw Problem.invalidName(name) }
        guard !value.isEmpty else { throw Problem.emptyValue }
        let sealed = try Enclave.seal(value, name: name)
        try Keychain.setData(sealed, for: name)
        guard try Keychain.getData(name) == sealed else {
            throw LabreaError("the keychain did not keep the value for \(name)")
        }
        try mutate { config in
            if let i = config.entries.firstIndex(where: { $0.name == name }) {
                if let profile {
                    config.entries[i].profile = profile
                    config.entries[i].active = false
                }
            } else {
                config.entries.append(Entry(name: name, active: profile == nil && activeIfNew, profile: profile))
            }
        }
    }

    static func remove(_ name: String) throws {
        try Keychain.delete(name)
        try mutate { config in
            config.entries.removeAll { $0.name == name }
        }
    }

    static func setActive(_ name: String, _ active: Bool) throws {
        try mutate { config in
            guard let i = config.entries.firstIndex(where: { $0.name == name }) else {
                throw Problem.unknown(name)
            }
            config.entries[i].active = active
        }
    }

    static func value(_ name: String, using decryptor: Enclave.Decryptor) throws -> String? {
        guard let data = try Keychain.getData(name) else { return nil }
        return try decryptor.open(data, name: name)
    }
}
