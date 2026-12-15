import Foundation

/// AWS `credential_process` support.
///
///     [profile s3]
///     credential_process = /Users/me/.local/bin/labrea aws --profile s3
///
/// A profile's keys are stored as labrea keys named from the profile:
/// S3_AWS_ACCESS_KEY_ID, S3_AWS_SECRET_ACCESS_KEY and, optionally,
/// S3_AWS_SESSION_TOKEN (the `default` profile has no prefix). Their entries
/// carry `profile`, which keeps them out of `labrea env` and on the AWS tab.
enum AWS {
    static let accessKeyID = "AWS_ACCESS_KEY_ID"
    static let secretAccessKey = "AWS_SECRET_ACCESS_KEY"
    static let sessionToken = "AWS_SESSION_TOKEN"

    struct Problem: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    static let usage = """
    usage:
      labrea aws [--profile NAME | --prefix PREFIX]   print credentials for AWS credential_process
      labrea aws import PROFILE... [--no-write]       move a profile's keys from ~/.aws/credentials into labrea
      labrea aws rm PROFILE...                        delete a profile's keys and its credential_process line
    """

    // MARK: naming

    static func prefix(forProfile profile: String) -> String {
        if profile == "default" { return "" }
        let alnum = CharacterSet.alphanumerics
        var p = String(String.UnicodeScalarView(profile.uppercased().unicodeScalars.map {
            $0.isASCII && alnum.contains($0) ? $0 : "_"
        }))
        if let first = p.unicodeScalars.first, CharacterSet.decimalDigits.contains(first) { p = "_" + p }
        return p + "_"
    }

    struct KeyNames {
        let id: String
        let secret: String
        let token: String
        var all: [String] { [id, secret, token] }
    }

    static func keyNames(for profile: String) -> KeyNames {
        let p = prefix(forProfile: profile)
        return KeyNames(id: p + accessKeyID, secret: p + secretAccessKey, token: p + sessionToken)
    }

    static func isValidProfileName(_ name: String) -> Bool {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.")
        return !name.isEmpty && name.unicodeScalars.allSatisfy(allowed.contains)
    }

    static func configSection(_ profile: String) -> String {
        profile == "default" ? "default" : "profile \(profile)"
    }

    // MARK: ~/.aws files

    private static let secretKeys: Set<String> =
        ["aws_access_key_id", "aws_secret_access_key", "aws_session_token", "aws_security_token"]

    struct Files {
        let credentialsURL: URL
        let configURL: URL
        let credentialsExist: Bool
        var credentials: Ini
        var config: Ini

        static func load() throws -> Files {
            let credentialsURL = sharedFile(env: "AWS_SHARED_CREDENTIALS_FILE", default: "credentials")
            let configURL = sharedFile(env: "AWS_CONFIG_FILE", default: "config")
            let fm = FileManager.default
            let credentialsExist = fm.fileExists(atPath: credentialsURL.path)
            return Files(
                credentialsURL: credentialsURL,
                configURL: configURL,
                credentialsExist: credentialsExist,
                credentials: credentialsExist ? try Ini(contentsOf: credentialsURL) : Ini(),
                config: fm.fileExists(atPath: configURL.path) ? try Ini(contentsOf: configURL) : Ini()
            )
        }

        /// Config first: if that fails, keys are still in the credentials file and nothing breaks.
        func save() throws {
            try config.write(to: configURL)
            if credentialsExist { try credentials.write(to: credentialsURL) }
        }

        func hasStaticKeys(_ profile: String) -> Bool {
            credentials.value("aws_access_key_id", in: profile) != nil
                || credentials.value("aws_secret_access_key", in: profile) != nil
        }

        /// The profile a `credential_process` line serves, if it runs labrea.
        func labreaProfile(forSection section: String) -> String? {
            guard let command = config.value("credential_process", in: section) else { return nil }
            let tokens = command.split(whereSeparator: \.isWhitespace)
                .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "'\"")) }
            guard tokens.count >= 2, (tokens[0] as NSString).lastPathComponent == "labrea", tokens[1] == "aws" else {
                return nil
            }
            if let i = tokens.firstIndex(of: "--profile"), i + 1 < tokens.count { return tokens[i + 1] }
            if let t = tokens.first(where: { $0.hasPrefix("--profile=") }) { return String(t.dropFirst(10)) }
            return tokens.contains { $0.hasPrefix("--prefix") } ? nil : "default"
        }

        func points(atLabrea profile: String) -> Bool {
            labreaProfile(forSection: configSection(profile)) == profile
        }

        /// Profiles named in ~/.aws/config whose credential_process runs labrea.
        var labreaConfiguredProfiles: [String] {
            config.lines.compactMap(Ini.header).compactMap { section -> String? in
                let name = section == "default" ? "default"
                    : section.hasPrefix("profile ") ? String(section.dropFirst(8)) : nil
                guard let name, points(atLabrea: name) else { return nil }
                return name
            }
        }

        /// Sections of ~/.aws/credentials that hold an access key and secret.
        var credentialProfiles: [String] {
            credentials.lines.compactMap(Ini.header).filter {
                credentials.value("aws_access_key_id", in: $0) != nil
                    && credentials.value("aws_secret_access_key", in: $0) != nil
            }
        }

        mutating func pointAtLabrea(_ profile: String) {
            let command = "\(CLI.shQuoteIfNeeded(installedPath())) aws --profile \(CLI.shQuoteIfNeeded(profile))"
            config.set("credential_process", command, in: configSection(profile))
            credentials.remove(keys: secretKeys, in: profile)
        }
    }

    private static func sharedFile(env: String, default name: String) -> URL {
        if let path = ProcessInfo.processInfo.environment[env], !path.isEmpty {
            return URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".aws/\(name)")
    }

    /// The path to put in credential_process: a `labrea` symlink to this binary on
    /// PATH or in a usual bin directory (survives reinstalls), else this executable.
    /// The menu bar app runs with launchd's minimal PATH, hence the explicit list.
    static func installedPath() -> String {
        let me = Bundle.main.executableURL?.resolvingSymlinksInPath()
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let dirs = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
            + ["\(home)/.local/bin", "/usr/local/bin", "/opt/homebrew/bin"]
        for dir in dirs {
            let candidate = URL(fileURLWithPath: dir).appendingPathComponent("labrea")
            if FileManager.default.isExecutableFile(atPath: candidate.path),
               candidate.resolvingSymlinksInPath() == me {
                return candidate.path
            }
        }
        return me?.path ?? CommandLine.arguments[0]
    }

    // MARK: overview (for the app and `labrea list`)

    struct Profile: Identifiable, Equatable, Sendable {
        let name: String
        var id: String { name }
        let region: String?
        let hasKeyID: Bool
        let hasSecret: Bool
        let hasToken: Bool
        /// ~/.aws/config runs labrea for this profile.
        let configured: Bool
        /// ~/.aws/credentials still has keys for it, which AWS would use instead of labrea.
        let shadowed: Bool
    }

    struct Overview: Equatable, Sendable {
        var profiles: [Profile] = []
        /// Profiles in ~/.aws/credentials that labrea doesn't manage yet.
        var importable: [String] = []
    }

    static func overview(entries: [Entry]) -> Overview {
        let files = try? Files.load()
        let stored = Set(entries.map(\.name))
        var names: [String] = []
        for entry in entries { if let p = entry.profile, !names.contains(p) { names.append(p) } }
        for p in files?.labreaConfiguredProfiles ?? [] where !names.contains(p) { names.append(p) }

        let profiles = names.map { name in
            let keys = keyNames(for: name)
            return Profile(
                name: name,
                region: files?.config.value("region", in: configSection(name)),
                hasKeyID: stored.contains(keys.id),
                hasSecret: stored.contains(keys.secret),
                hasToken: stored.contains(keys.token),
                configured: files?.points(atLabrea: name) ?? false,
                shadowed: files?.hasStaticKeys(name) ?? false
            )
        }
        let importable = (files?.credentialProfiles ?? []).filter { !names.contains($0) }
        return Overview(profiles: profiles, importable: importable)
    }

    // MARK: operations (shared by the CLI and the app; callers handle authentication)

    /// Stores keys for a profile, points ~/.aws/config at labrea and removes any keys
    /// for it from ~/.aws/credentials. A nil or empty token removes a stored one.
    static func save(profile: String, keyID: String, secret: String, token: String?) throws {
        guard isValidProfileName(profile) else {
            throw Problem("'\(profile)' is not a valid profile name (letters, digits, - _ .)")
        }
        guard !keyID.isEmpty, !secret.isEmpty else { throw Problem("access key ID and secret are both required") }
        var files = try Files.load()
        let keys = keyNames(for: profile)
        var values = [(keys.id, keyID), (keys.secret, secret)]
        if let token, !token.isEmpty { values.append((keys.token, token)) }
        // Vault.set confirms the keychain holds exactly what was written before
        // returning; decrypting here would need Touch ID in the app.
        for (name, value) in values {
            try Vault.set(name, value: value, activeIfNew: false, profile: profile)
        }
        if token?.isEmpty ?? true, try Vault.entries().contains(where: { $0.name == keys.token }) {
            try Vault.remove(keys.token)
        }
        files.pointAtLabrea(profile)
        try files.save()
    }

    /// Writes the credential_process line (and clears shadowing keys) without touching stored values.
    static func configure(profile: String) throws {
        var files = try Files.load()
        files.pointAtLabrea(profile)
        try files.save()
    }

    /// Deletes the profile's keys and its labrea credential_process line. Other
    /// settings for the profile (region etc.) are left in ~/.aws/config.
    static func remove(profile: String) throws {
        let stored = Set(try Vault.entries().map(\.name))
        for name in keyNames(for: profile).all where stored.contains(name) { try Vault.remove(name) }
        let files = try Files.load()
        if files.points(atLabrea: profile) {
            var config = files.config
            config.remove(keys: ["credential_process"], in: configSection(profile))
            try config.write(to: files.configURL)
        }
    }

    struct ImportPlan {
        let profile: String
        let keyID: String
        let secret: String
        let token: String?
    }

    /// Reads keys from ~/.aws/credentials without changing anything.
    static func planImport(_ profiles: [String]) throws -> [ImportPlan] {
        let files = try Files.load()
        guard files.credentialsExist else { throw Problem("\(files.credentialsURL.path) does not exist") }
        return try profiles.map { profile in
            guard isValidProfileName(profile) else { throw Problem("'\(profile)' is not a valid profile name") }
            guard files.credentials.body(of: profile) != nil else {
                throw Problem("no [\(profile)] section in \(files.credentialsURL.path)")
            }
            guard let id = files.credentials.value("aws_access_key_id", in: profile), !id.isEmpty,
                  let secret = files.credentials.value("aws_secret_access_key", in: profile), !secret.isEmpty else {
                throw Problem("[\(profile)] in \(files.credentialsURL.path) has no aws_access_key_id/aws_secret_access_key")
            }
            let token = files.credentials.value("aws_session_token", in: profile)
                ?? files.credentials.value("aws_security_token", in: profile)
            return ImportPlan(profile: profile, keyID: id, secret: secret, token: token?.isEmpty == false ? token : nil)
        }
    }

    static func performImport(_ plans: [ImportPlan]) throws {
        for plan in plans {
            try save(profile: plan.profile, keyID: plan.keyID, secret: plan.secret, token: plan.token)
        }
    }

    // MARK: CLI

    static func run(_ args: [String]) throws -> Int32 {
        switch args.first {
        case "import": return try importCommand(Array(args.dropFirst()))
        case "rm", "remove": return try removeCommand(Array(args.dropFirst()))
        default: return try credentialProcess(args)
        }
    }

    private static func removeCommand(_ profiles: [String]) throws -> Int32 {
        guard !profiles.isEmpty else { throw Problem(usage) }
        let known = Set(overview(entries: try Vault.entries()).profiles.map(\.name))
        for p in profiles where !known.contains(p) { throw Problem("labrea has no AWS profile '\(p)'") }
        try TouchID.authorize("delete the AWS profile\(profiles.count == 1 ? "" : "s") \(profiles.joined(separator: ", "))")
        for p in profiles {
            try remove(profile: p)
            print("removed \(p)")
        }
        return 0
    }

    private static func credentialProcess(_ args: [String]) throws -> Int32 {
        var profile = "default"
        var prefix: String?
        var i = 0
        while i < args.count {
            let arg = args[i]
            func value() throws -> String {
                if let eq = arg.firstIndex(of: "=") { return String(arg[arg.index(after: eq)...]) }
                i += 1
                guard i < args.count else { throw Problem("\(arg) needs a value\n\n\(usage)") }
                return args[i]
            }
            switch arg {
            case _ where arg == "--profile" || arg.hasPrefix("--profile="): profile = try value()
            case _ where arg == "--prefix" || arg.hasPrefix("--prefix="): prefix = try value()
            default: throw Problem("unknown option '\(arg)'\n\n\(usage)")
            }
            i += 1
        }
        let p = prefix ?? self.prefix(forProfile: profile)
        let label = prefix == nil ? "the \(profile) profile" : "prefix \(p)"

        let known = Set(try Vault.entries().map(\.name))
        guard known.contains(p + accessKeyID), known.contains(p + secretAccessKey) else {
            throw Problem("labrea has no \(p)\(accessKeyID) / \(p)\(secretAccessKey); "
                          + "add the profile in the labrea app, or run `labrea aws import \(profile)`")
        }

        let context = try TouchID.authorize("provide AWS credentials for \(label)")

        guard let id = try Vault.value(p + accessKeyID, context: context),
              let secret = try Vault.value(p + secretAccessKey, context: context) else {
            throw Problem("keychain is missing the value for \(p)\(accessKeyID) or \(p)\(secretAccessKey)")
        }
        var output: [String: Any] = ["Version": 1, "AccessKeyId": id, "SecretAccessKey": secret]
        if known.contains(p + sessionToken), let token = try Vault.value(p + sessionToken, context: context) {
            output["SessionToken"] = token
        }
        var data = try JSONSerialization.data(withJSONObject: output, options: [.sortedKeys])
        data.append(0x0A)
        FileHandle.standardOutput.write(data)
        return 0
    }

    private static func importCommand(_ args: [String]) throws -> Int32 {
        var profiles: [String] = []
        var write = true
        for arg in args {
            switch arg {
            case "--no-write": write = false
            case _ where arg.hasPrefix("-"): throw Problem("unknown option '\(arg)'\n\n\(usage)")
            default: profiles.append(arg)
            }
        }
        guard !profiles.isEmpty else { throw Problem(usage) }

        // Check everything before asking for Touch ID or changing anything.
        let plans = try planImport(profiles)
        try TouchID.authorize("import AWS credentials for \(profiles.joined(separator: ", "))")

        if write {
            try performImport(plans)
            let files = try Files.load()
            print("stored \(profiles.joined(separator: ", ")); updated \(files.configURL.path) "
                  + "and removed the keys from \(files.credentialsURL.path)")
            return 0
        }

        for plan in plans {
            let keys = keyNames(for: plan.profile)
            try Vault.set(keys.id, value: plan.keyID, profile: plan.profile)
            try Vault.set(keys.secret, value: plan.secret, profile: plan.profile)
            if let token = plan.token { try Vault.set(keys.token, value: token, profile: plan.profile) }
            print("stored \(plan.profile)")
        }
        let files = try Files.load()
        print("\nnothing on disk was changed. To finish by hand, add to \(files.configURL.path):")
        for plan in plans {
            print("  [\(configSection(plan.profile))]\n  credential_process = "
                  + "\(CLI.shQuoteIfNeeded(installedPath())) aws --profile \(CLI.shQuoteIfNeeded(plan.profile))")
        }
        print("and delete the key lines for these profiles from \(files.credentialsURL.path).")
        return 0
    }
}
