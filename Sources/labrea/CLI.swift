import CryptoKit
import Foundation

enum CLI {
    static let usage = """
    labrea: keychain-backed environment secrets

    usage:
      eval "$(labrea env)"        export the active keys into the current shell
      labrea env [options]        print shell statements for the active keys
          --shell sh|fish           output syntax (default: sh, which works for bash and zsh)
          --no-unset                do not emit `unset` for inactive keys
      labrea exec [--] CMD ...    run CMD with the active keys in its environment
      labrea get NAME             print the value of NAME, active or not
      labrea list                 list keys (✓ = active)
      labrea add NAME             store a value for NAME (prompted, or read from stdin)
      labrea rm NAME              delete NAME and its value
      labrea on NAME...           mark keys active
      labrea off NAME...          mark keys inactive
      labrea aws [--profile NAME] AWS credential_process helper (see below)
      labrea aws import PROFILE.. move keys out of ~/.aws/credentials into labrea
      labrea aws rm PROFILE...    delete a profile's keys and its credential_process line
      labrea app                  open the menu bar app
      labrea help                 show this help

    Commands except help and app require Touch ID or your password.
    Settings can enable temporary reuse for matching get requests only.

    AWS: `labrea aws import s3` stores the [s3] keys as S3_AWS_ACCESS_KEY_ID etc., sets
    `credential_process = labrea aws --profile s3` in ~/.aws/config, and deletes the keys
    from ~/.aws/credentials. Pass --no-write to store only and print the config to add.
    """

    static func run(_ args: [String]) -> Int32 {
        guard let command = args.first else {
            print(usage)
            return 0
        }
        let rest = Array(args.dropFirst())
        do {
            switch command {
            case "env", "export": return try env(rest)
            case "exec", "run": return try exec(rest)
            case "get": return try get(rest)
            case "list", "ls": return try list()
            case "add", "set": return try add(rest)
            case "rm", "remove", "delete": return try remove(rest)
            case "on", "enable", "activate": return try toggle(rest, active: true)
            case "off", "disable", "deactivate": return try toggle(rest, active: false)
            case "aws": return try AWS.run(rest)
            #if DEBUG
            case "debug-raw":
                // Debug builds only: show what the keychain actually holds for a key.
                guard let name = rest.first, let data = try Keychain.getData(name) else { return 1 }
                print("\(data.count) bytes, head=\(data.prefix(12).map { String(format: "%02x", $0) }.joined())")
                return 0
            #endif
            case "app", "open": return openApp()
            case "help", "-h", "--help": print(usage); return 0
            default:
                fail("unknown command '\(command)'\n\n\(usage)")
                return 2
            }
        } catch {
            fail(error.localizedDescription)
            return 1
        }
    }

    // MARK: env / exec

    /// Collects values for the active keys. Keys whose value can't be read are
    /// reported on stderr and skipped, so one bad item doesn't block the rest.
    private static func activeValues(using decryptor: Enclave.Decryptor) throws -> (values: [(String, String)], inactive: [String], ok: Bool) {
        var values: [(String, String)] = []
        var inactive: [String] = []
        var ok = true
        for entry in try Vault.entries() where entry.profile == nil {
            guard entry.active else { inactive.append(entry.name); continue }
            do {
                if let value = try Vault.value(entry.name, using: decryptor) {
                    values.append((entry.name, value))
                } else {
                    fail("\(entry.name): no value in keychain, skipped")
                    ok = false
                }
            } catch {
                fail("\(entry.name): \(error.localizedDescription), skipped")
                ok = false
            }
        }
        return (values, inactive, ok)
    }

    private static func env(_ args: [String]) throws -> Int32 {
        var shell = "sh"
        var unset = true
        var i = 0
        while i < args.count {
            switch args[i] {
            case "--shell":
                i += 1
                guard i < args.count else { fail("--shell needs a value"); return 2 }
                shell = args[i]
            case let a where a.hasPrefix("--shell="):
                shell = String(a.dropFirst("--shell=".count))
            case "--no-unset":
                unset = false
            default:
                fail("unknown option '\(args[i])'")
                return 2
            }
            i += 1
        }
        guard shell == "sh" || shell == "bash" || shell == "zsh" || shell == "fish" else {
            fail("unsupported shell '\(shell)' (use sh or fish)")
            return 2
        }
        let fish = shell == "fish"

        let count = try Vault.entries().filter { $0.active && $0.profile == nil }.count
        let decryptor = try Enclave.Decryptor(context: TouchID.authorize(
            "export \(count) \(count == 1 ? "secret" : "secrets") into your shell"))
        let (values, inactive, ok) = try activeValues(using: decryptor)
        var lines: [String] = []
        for (name, value) in values {
            lines.append(fish ? "set -gx \(name) \(fishQuote(value));" : "export \(name)=\(shQuote(value))")
        }
        if unset {
            for name in inactive {
                lines.append(fish ? "set -e \(name);" : "unset \(name)")
            }
        }
        if !lines.isEmpty { print(lines.joined(separator: "\n")) }

        if isatty(STDOUT_FILENO) != 0 {
            fail(fish ? "# to load these: labrea env --shell fish | source"
                      : "# to load these: eval \"$(labrea env)\"")
        }
        return ok ? 0 : 1
    }

    private static func exec(_ args: [String]) throws -> Int32 {
        let command = args.first == "--" ? Array(args.dropFirst()) : args
        guard !command.isEmpty else {
            fail("usage: labrea exec [--] CMD [ARGS...]")
            return 2
        }
        let decryptor = try Enclave.Decryptor(context: TouchID.authorize("run \(command[0]) with your secrets"))
        let (values, inactive, _) = try activeValues(using: decryptor)
        for name in inactive { unsetenv(name) }
        for (name, value) in values { setenv(name, value, 1) }

        let cArgs = command.map { strdup($0) } + [nil]
        execvp(command[0], cArgs)
        fail("\(command[0]): \(String(cString: strerror(errno)))")
        return 127
    }

    /// Prints one value, whether or not the key is active. Nothing goes to
    /// stdout on failure, so callers can rely on the exit status.
    private static func get(_ args: [String]) throws -> Int32 {
        guard args.count == 1, let name = args.first else {
            fail("usage: labrea get NAME")
            return 2
        }
        guard try Vault.entries().contains(where: { $0.name == name }) else { throw Vault.Problem.unknown(name) }
        guard let data = try Keychain.getData(name) else {
            throw LabreaError("\(name): no value in keychain")
        }
        let scope = GetScope.current()
        let digest = scope?.digest(name: name, ciphertext: data)
        let reply = digest.flatMap(CacheSocket.exchange)
        if let reply, reply.count == 32, scope?.stillCurrent == true,
           let value = try? Enclave.open(data, name: name, using: SymmetricKey(data: reply)) {
            print(value)
            return 0
        }

        let duration = scope?.stillCurrent == true ? reply.flatMap(CacheDuration.init(ticket:)) : nil
        var reason = "reveal the secret \(name)"
        if let duration, let scope {
            reason = "cache access to \(name) for \(duration.label) for \(scope.command.path) in shell PID \(scope.shell.pid)"
        }
        let decryptor = try Enclave.Decryptor(context: TouchID.authorize(reason))
        let key = try decryptor.valueKey(data, name: name)
        let value = try Enclave.open(data, name: name, using: key)
        if duration != nil, let digest, let reply, scope?.stillCurrent == true {
            _ = CacheSocket.exchange(digest + reply + key.withUnsafeBytes { Data($0) })
        }
        print(value)
        return 0
    }

    // MARK: management

    private static func list() throws -> Int32 {
        try TouchID.authorize("list your secrets")
        let all = try Vault.entries()
        let env = all.filter { $0.profile == nil }
        if all.isEmpty {
            print("no keys yet (add one with `labrea add NAME` or from the menu bar)")
        }
        for e in env {
            print("\(e.active ? "✓" : " ") \(e.name)")
        }
        let aws = AWS.overview(entries: all).profiles
        if !aws.isEmpty {
            if !env.isEmpty { print("") }
            print("aws profiles:")
            for p in aws {
                var notes: [String] = []
                if !(p.hasKeyID && p.hasSecret) { notes.append("missing keys") }
                if !p.configured { notes.append("not in ~/.aws/config") }
                if p.shadowed { notes.append("overridden by ~/.aws/credentials") }
                if p.hasToken { notes.append("session token") }
                print("  \(p.name)\(notes.isEmpty ? "" : "  (" + notes.joined(separator: ", ") + ")")")
            }
        }
        return 0
    }

    private static func add(_ args: [String]) throws -> Int32 {
        guard args.count == 1, let name = args.first else {
            fail("usage: labrea add NAME   (value is prompted for, or read from stdin)")
            return 2
        }
        guard Vault.isValidName(name) else { throw Vault.Problem.invalidName(name) }
        let existed = try Vault.entries().contains { $0.name == name }
        try TouchID.authorize("\(existed ? "replace" : "store") the secret \(name)")
        try Vault.set(name, value: try readValue(prompt: "value for \(name): "))
        fail(existed ? "updated \(name)" : "added \(name) (active)")
        return 0
    }

    private static func remove(_ args: [String]) throws -> Int32 {
        guard !args.isEmpty else { fail("usage: labrea rm NAME..."); return 2 }
        let known = Set(try Vault.entries().map(\.name))
        for name in args where !known.contains(name) { throw Vault.Problem.unknown(name) }
        try TouchID.authorize("delete \(args.joined(separator: ", "))")
        for name in args {
            try Vault.remove(name)
            fail("removed \(name)")
        }
        return 0
    }

    private static func toggle(_ args: [String], active: Bool) throws -> Int32 {
        guard !args.isEmpty else { fail("usage: labrea \(active ? "on" : "off") NAME..."); return 2 }
        let known = Set(try Vault.entries().map(\.name))
        for name in args where !known.contains(name) { throw Vault.Problem.unknown(name) }
        try TouchID.authorize("\(active ? "activate" : "deactivate") \(args.joined(separator: ", "))")
        for name in args { try Vault.setActive(name, active) }
        return 0
    }

    private static func openApp() -> Int32 {
        // Resolve the ~/.local/bin symlink back to .../labrea.app/Contents/MacOS/labrea.
        let exe = Bundle.main.executableURL?.resolvingSymlinksInPath()
        let bundle = exe?.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        if let bundle, bundle.pathExtension == "app" {
            process.arguments = [bundle.path]
        } else {
            process.arguments = ["-a", "labrea"]
        }
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        } catch {
            fail(error.localizedDescription)
            return 1
        }
    }

    // MARK: helpers

    private static func readValue(prompt: String) throws -> String {
        if isatty(STDIN_FILENO) != 0 {
            var buffer = [CChar](repeating: 0, count: 64 * 1024)
            guard readpassphrase(prompt, &buffer, buffer.count, RPP_REQUIRE_TTY) != nil else {
                throw Vault.Problem.emptyValue
            }
            let length = buffer.firstIndex(of: 0) ?? buffer.count
            let value = String(decoding: buffer[..<length].map { UInt8(bitPattern: $0) }, as: UTF8.self)
            buffer.withUnsafeMutableBufferPointer { _ = memset_s($0.baseAddress, $0.count, 0, $0.count) }
            return value
        }
        var value = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
        // "\r\n" is a single Character in Swift, so one removeLast() handles both.
        if value.hasSuffix("\r\n") || value.hasSuffix("\n") { value.removeLast() }
        return value
    }

    /// POSIX single-quoting: wrap in '...' and turn each ' into '\''.
    static func shQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Quote only when the shell would otherwise split or interpret it.
    static func shQuoteIfNeeded(_ s: String) -> String {
        let safe = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-./+:@%,=")
        return !s.isEmpty && s.unicodeScalars.allSatisfy(safe.contains) ? s : shQuote(s)
    }

    /// fish single quotes only treat \\ and \' specially.
    static func fishQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'") + "'"
    }

    static func fail(_ message: String) {
        FileHandle.standardError.write(Data((message + "\n").utf8))
    }
}
