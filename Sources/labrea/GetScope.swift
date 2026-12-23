import CryptoKit
import Foundation

/// Never trust argv[0], SHELL, PPID or a caller-supplied cache identifier.
struct GetScope {
    struct ProcessIdentity: Equatable {
        let pid: pid_t
        let parent: pid_t
        let seconds: UInt64
        let micros: UInt64
        let path: String
        let fileID: String

        static func read(_ pid: pid_t) -> Self? {
            guard pid > 1 else { return nil }
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout.size(ofValue: info))
            var path = [CChar](repeating: 0, count: 4096)
            var file = stat()
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
                  info.pbi_pid == pid, info.pbi_uid == getuid(), info.pbi_ruid == getuid(),
                  info.pbi_start_tvsec > 0,
                  proc_pidpath(pid, &path, UInt32(path.count)) > 0,
                  let executable = path.withUnsafeBufferPointer({ String(validatingCString: $0.baseAddress!) }),
                  executable.hasPrefix("/"), lstat(executable, &file) == 0,
                  file.st_mode & S_IFMT == S_IFREG
            else { return nil }
            let change = file.st_ctimespec
            let fileID = "\(file.st_dev):\(file.st_ino):\(change.tv_sec):\(change.tv_nsec)"
            return Self(pid: pid, parent: pid_t(info.pbi_ppid), seconds: info.pbi_start_tvsec,
                        micros: info.pbi_start_tvusec, path: executable, fileID: fileID)
        }

        var isShell: Bool {
            ["sh", "bash", "zsh", "fish", "dash", "ksh", "tcsh", "csh"].contains(
                (path as NSString).lastPathComponent)
        }
    }

    let command: ProcessIdentity
    let shell: ProcessIdentity

    static func current() -> Self? {
        guard !TouchID.skippedForDebugTests, getuid() == geteuid(),
              let command = ProcessIdentity.read(getppid()) else { return nil }
        // Direct invocation, or a command directly launched by a shell.
        // Don't skip arbitrary intermediaries looking for a common ancestor.
        guard let shell = command.isShell ? command : ProcessIdentity.read(command.parent),
              shell.isShell else { return nil }
        return Self(command: command, shell: shell)
    }

    var stillCurrent: Bool {
        getppid() == command.pid && ProcessIdentity.read(command.pid) == command
            && ProcessIdentity.read(shell.pid) == shell
    }

    func digest(name: String, ciphertext: Data) -> Data {
        // Length prefixes keep field boundaries unambiguous. A command can be
        // relaunched, but a shell with a recycled PID must never match.
        var hash = SHA256()
        let fields = ["labrea get v1", String(getuid()), Vault.configURL.path, name,
                      command.path, command.fileID, shell.path, shell.fileID, String(shell.pid),
                      String(shell.seconds), String(shell.micros)]
        for field in fields {
            withUnsafeBytes(of: UInt64(field.utf8.count).bigEndian) { hash.update(bufferPointer: $0) }
            hash.update(data: Data(field.utf8))
        }
        hash.update(data: ciphertext)
        return Data(hash.finalize())
    }
}
