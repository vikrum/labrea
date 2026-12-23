import CryptoKit
import Foundation
import Testing
@testable import labrea

@Test func fixedLifetime() throws {
    let start = ContinuousClock.now
    let digest = Data(repeating: 1, count: 32)
    let bytes = Data(repeating: 2, count: 32)
    var cache = RequestCache()
    #expect(cache.lookup(digest) == nil)
    #expect(CacheDuration.allCases.map(\.rawValue) == [900, 3600, 43200])
    for duration in CacheDuration.allCases {
        cache.configure(duration)
        let ticket = try #require(cache.lookup(digest, at: start))
        #expect(CacheDuration(ticket: ticket) == duration)
        cache.insert(SymmetricKey(data: bytes), for: digest, ticket: ticket, at: start)
        let expiry = start.advanced(by: .seconds(duration.rawValue))
        #expect(cache.lookup(bytes, at: start) == ticket)
        #expect(cache.lookup(digest, at: expiry - .seconds(1)) == bytes)
        #expect(cache.lookup(digest, at: expiry) == ticket)
    }
}

@Test func settingsInvalidateKeysAndPendingApprovals() throws {
    let digest = Data(repeating: 1, count: 32)
    var cache = RequestCache()
    cache.configure(.hour)
    let ticket = try #require(cache.lookup(digest))
    let key = SymmetricKey(size: .bits256)
    cache.insert(key, for: digest, ticket: ticket)
    cache.configure(.hours12)
    let next = try #require(cache.lookup(digest))
    #expect(CacheDuration(ticket: next) == .hours12 && next != ticket)
    cache.configure(nil)
    #expect(cache.lookup(digest) == nil)
    cache.configure(.hour)
    cache.insert(key, for: digest, ticket: ticket)
    #expect(cache.lookup(digest)?.count == RequestCache.ticketSize)
}

@Test func requestIsolation() {
    func digest(name: String = "TOKEN", ciphertext: UInt8 = 1,
                command: String = "/usr/bin/example", commandPID: Int32 = 42,
                shell: String = "/bin/zsh", pid: Int32 = 20,
                seconds: UInt64 = 100, micros: UInt64 = 3, file: String = "command") -> Data {
        let scope = GetScope(
            command: .init(pid: commandPID, parent: pid, seconds: 120, micros: 2, path: command, fileID: file),
            shell: .init(pid: pid, parent: 10, seconds: seconds, micros: micros, path: shell, fileID: "shell"))
        return scope.digest(name: name, ciphertext: Data([ciphertext]))
    }
    #expect(digest() == digest(commandPID: 43))
    #expect(Set([digest(), digest(name: "OTHER"), digest(ciphertext: 2),
                 digest(command: "/tmp/example"), digest(shell: "/bin/bash"),
                 digest(pid: 21), digest(seconds: 101), digest(micros: 4), digest(file: "new")]).count == 9)
}

@Test func processIdentity() throws {
    let process = try #require(GetScope.ProcessIdentity.read(getpid()))
    #expect(process.parent == getppid())
    #expect(process == GetScope.ProcessIdentity.read(getpid()))
    #expect(GetScope.ProcessIdentity.read(1) == nil)
}
