import Foundation

/// Minimal line-preserving editor for the AWS INI files: only touches the lines
/// it changes, keeps comments, ordering and other sections intact.
struct Ini {
    var lines: [String] = []

    init() {}

    init(contentsOf url: URL) throws {
        let text = try String(contentsOf: url, encoding: .utf8)
        lines = text.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
    }

    private static func trimmed(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Section name with internal whitespace collapsed, e.g. "profile s3".
    static func header(_ line: String) -> String? {
        let t = trimmed(line)
        guard t.hasPrefix("["), t.hasSuffix("]"), t.count >= 2 else { return nil }
        return t.dropFirst().dropLast().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Top-level `key = value` (indented lines belong to nested blocks and are ignored).
    static func keyValue(_ line: String) -> (key: String, value: String)? {
        guard let first = line.first, !first.isWhitespace, first != "#", first != ";",
              let eq = line.firstIndex(of: "=") else { return nil }
        return (trimmed(String(line[..<eq])).lowercased(), trimmed(String(line[line.index(after: eq)...])))
    }

    func body(of section: String) -> Range<Int>? {
        guard let h = lines.firstIndex(where: { Self.header($0) == section }) else { return nil }
        let end = lines[(h + 1)...].firstIndex(where: { Self.header($0) != nil }) ?? lines.count
        return (h + 1)..<end
    }

    func value(_ key: String, in section: String) -> String? {
        guard let r = body(of: section) else { return nil }
        return r.lazy.compactMap { Self.keyValue(lines[$0]) }.first { $0.key == key }?.value
    }

    mutating func set(_ key: String, _ value: String, in section: String) {
        let line = "\(key) = \(value)"
        guard let r = body(of: section) else {
            lines.append("[\(section)]")
            lines.append(line)
            return
        }
        if let i = r.first(where: { Self.keyValue(lines[$0])?.key == key }) {
            lines[i] = line
        } else {
            // Directly under the header, so it can't land inside a nested block.
            lines.insert(line, at: r.lowerBound)
        }
    }

    /// Removes the keys; drops the whole section if nothing but blank lines would remain.
    mutating func remove(keys: Set<String>, in section: String) {
        guard let r = body(of: section) else { return }
        let doomed = r.filter { Self.keyValue(lines[$0]).map { keys.contains($0.key) } ?? false }
        let remaining = r.filter { !doomed.contains($0) && !Self.trimmed(lines[$0]).isEmpty }
        if remaining.isEmpty {
            lines.removeSubrange((r.lowerBound - 1)..<r.upperBound)
        } else {
            for i in doomed.reversed() { lines.remove(at: i) }
        }
    }

    /// Atomic replace that never leaves the file readable by others, even briefly.
    func write(to url: URL) throws {
        let target = url.resolvingSymlinksInPath()
        let fm = FileManager.default
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        let mode = (try? fm.attributesOfItem(atPath: target.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0o600
        let text = lines.isEmpty ? "" : lines.joined(separator: "\n") + "\n"
        let temp = target.deletingLastPathComponent().appendingPathComponent(".\(target.lastPathComponent).labrea-\(getpid())")
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL, mode_t(mode & 0o600))
        guard fd >= 0 else { throw AWS.Problem("could not create \(temp.path): \(String(cString: strerror(errno)))") }
        let bytes = Array(text.utf8)
        let written = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        let synced = fsync(fd) == 0
        close(fd)
        guard written == bytes.count, synced else {
            try? fm.removeItem(at: temp)
            throw AWS.Problem("could not write \(temp.path)")
        }
        guard rename(temp.path, target.path) == 0 else {
            let reason = String(cString: strerror(errno))
            try? fm.removeItem(at: temp)
            throw AWS.Problem("could not replace \(target.path): \(reason)")
        }
    }
}
