import CryptoKit
import Foundation
import Security

enum CacheDuration: Int, CaseIterable {
    case minutes15 = 900, hour = 3600, hours12 = 43200

    init?(ticket: Data) {
        guard ticket.count == RequestCache.ticketSize else { return nil }
        let seconds = ticket.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        self.init(rawValue: Int(UInt32(bigEndian: seconds)))
    }

    var label: String {
        switch self {
        case .minutes15: "15 minutes"
        case .hour: "1 hour"
        case .hours12: "12 hours"
        }
    }
}

struct RequestCache {
    private var entries: [Data: (key: SymmetricKey, expires: ContinuousClock.Instant)] = [:]
    static let ticketSize = 20 // duration in seconds followed by a random UUID
    private var generation = Data()
    private var duration: CacheDuration?

    mutating func configure(_ choice: CacheDuration?) {
        entries.removeAll()
        generation = withUnsafeBytes(of: UInt32(choice?.rawValue ?? 0).bigEndian) { Data($0) }
        generation.append(withUnsafeBytes(of: UUID().uuid) { Data($0) })
        duration = choice
    }

    mutating func purge(at now: ContinuousClock.Instant = .now) {
        entries = entries.filter { $0.value.expires > now }
    }

    func lookup(_ digest: Data, at now: ContinuousClock.Instant = .now) -> Data? {
        guard duration != nil else { return nil }
        guard let entry = entries[digest], entry.expires > now else { return generation }
        return entry.key.withUnsafeBytes { Data($0) }
    }

    mutating func insert(_ key: SymmetricKey, for digest: Data, ticket: Data,
                         at now: ContinuousClock.Instant = .now) {
        guard let duration, ticket == generation else { return }
        purge(at: now)
        guard entries.count < 256, entries[digest] == nil else { return }
        entries[digest] = (key, now.advanced(by: .seconds(duration.rawValue)))
    }
}

/// Only the same hardened executable in the same login session may send or
/// receive value keys. Verify the kernel's socket audit token on both ends.
enum CacheSocket {
    private static var address: sockaddr_un? {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        var directory = [CChar](repeating: 0, count: Int(PATH_MAX))
        let length = confstr(_CS_DARWIN_USER_TEMP_DIR, &directory, directory.count)
        guard length > 0, length <= directory.count,
              let base = String(bytes: directory.prefix(length - 1).map { UInt8(bitPattern: $0) }, encoding: .utf8) else { return nil }
        let path = (base + "dev.labrea.get.sock").utf8CString
        guard path.count <= MemoryLayout.size(ofValue: address.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.map { UInt8(bitPattern: $0) }) }
        return address
    }

    private static var sessionID: UInt32? {
        var token = audit_token_t()
        var count = mach_msg_type_number_t(MemoryLayout<audit_token_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &token) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_AUDIT_TOKEN), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? token.val.6 : nil
    }

    private static func trusted(_ fd: Int32) -> Bool {
        var token = audit_token_t()
        var size = socklen_t(MemoryLayout.size(ofValue: token))
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &size) == 0,
              size == MemoryLayout.size(ofValue: token),
              token.val.1 == geteuid(), token.val.3 == getuid(),
              token.val.6 == sessionID else { return false }
        let attributes = [kSecGuestAttributeAudit: withUnsafeBytes(of: token) { Data($0) }] as CFDictionary
        var peer: SecCode?
        var me: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &peer) == errSecSuccess,
              SecCodeCopySelf([], &me) == errSecSuccess, let peer, let me,
              let ownHash = hardenedHash(me) else { return false }
        return hardenedHash(peer) == ownHash
    }

    private static func hardenedHash(_ code: SecCode) -> Data? {
        var info: CFDictionary?
        var signed: SecStaticCode?
        guard SecCodeCheckValidity(code, [], nil) == errSecSuccess,
              SecCodeCopyStaticCode(code, [], &signed) == errSecSuccess, let signed,
              SecCodeCopySigningInformation(signed, [], &info) == errSecSuccess,
              let fields = info as? [String: Any],
              let flags = fields[kSecCodeInfoFlags as String] as? UInt32,
              flags & 0x10000 != 0 else { return nil } // kSecCodeSignatureRuntime
        return fields[kSecCodeInfoUnique as String] as? Data
    }

    private static func setup(_ fd: Int32) -> Bool {
        var one: Int32 = 1
        var timeout = timeval(tv_sec: 1, tv_usec: 0)
        return setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, 4) == 0
            && setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))) == 0
            && setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))) == 0
    }

    static func listener() -> Int32? {
        guard var address else { return nil }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        withUnsafeBytes(of: address.sun_path) { bytes in
            let path = bytes.bindMemory(to: CChar.self).baseAddress!
            var file = stat()
            if lstat(path, &file) == 0, file.st_mode & S_IFMT == S_IFSOCK, file.st_uid == getuid() {
                unlink(path)
            }
        }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t($0.pointee.sa_len)) }
        }
        guard result == 0, listen(fd, 8) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else {
            close(fd)
            return nil
        }
        return fd
    }

    // A lookup sends a digest and receives a 20-byte ticket on miss or
    // a 32-byte AES key on hit. An insert appends the generation and key.
    static func exchange(_ request: Data) -> Data? {
        guard var address else { return nil }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        guard setup(fd) else { return nil }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t($0.pointee.sa_len)) }
        }
        guard result == 0, trusted(fd), sendFrame(fd, request) else { return nil }
        return receive(fd, limit: 32)
    }

    static func serve(_ fd: Int32, cache: inout RequestCache) {
        defer { close(fd) }
        let insertSize = 64 + RequestCache.ticketSize
        guard fcntl(fd, F_SETFL, 0) == 0, setup(fd), trusted(fd),
              let request = receive(fd, limit: insertSize) else { return }
        if request.count == 32, let reply = cache.lookup(request) {
            _ = sendFrame(fd, reply)
        } else if request.count == insertSize {
            cache.insert(SymmetricKey(data: request.suffix(32)), for: request.prefix(32),
                         ticket: request.subdata(in: 32..<(insertSize - 32)))
        }
    }

    private static func sendFrame(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) == $0.count }
            && shutdown(fd, SHUT_WR) == 0
    }

    private static func receive(_ fd: Int32, limit: Int) -> Data? {
        var bytes = [UInt8](repeating: 0, count: limit + 1)
        let count = recv(fd, &bytes, limit + 1, MSG_WAITALL)
        guard count > 0, count <= limit else { return nil }
        return Data(bytes.prefix(count))
    }
}

/// All mutable state is confined to queue. Settings changes synchronously
/// discard prior keys and invalidate any approvals still in flight.
final class CacheServer: @unchecked Sendable {
    static let shared = CacheServer()
    private let queue = DispatchQueue(label: "dev.labrea.get")
    private var cache = RequestCache()
    private var listener: DispatchSourceRead?
    private var timer: DispatchSourceTimer?

    func configure(_ duration: CacheDuration?) {
        queue.sync {
            cache.configure(duration)
            guard duration != nil else {
                listener?.cancel()
                timer?.cancel()
                listener = nil
                timer = nil
                return
            }
            guard listener == nil, let fd = CacheSocket.listener() else { return }
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            source.setEventHandler {
                let client = accept(fd, nil, nil)
                if client >= 0 { CacheSocket.serve(client, cache: &self.cache) }
            }
            source.setCancelHandler { close(fd) }
            listener = source
            source.resume()
            let cleanup = DispatchSource.makeTimerSource(queue: queue)
            cleanup.schedule(deadline: .now() + 30, repeating: 30)
            cleanup.setEventHandler { self.cache.purge() }
            timer = cleanup
            cleanup.resume()
        }
    }
}
