import Foundation
import LocalAuthentication

/// Requires the user to authenticate before a CLI command runs. Every invocation
/// asks again: each run is a new process with a fresh LAContext, and the reuse
/// window is pinned to zero.
///
/// Uses `.deviceOwnerAuthentication`: Touch ID first, with the system's
/// "Use Password" fallback for when Touch ID is unavailable (lid closed, sensor
/// locked out after failed attempts).
enum TouchID {
    /// Debug builds only: skip authentication so tests can run unattended.
    /// Enclave also reads this to pick a key without the user-presence requirement.
    static var skippedForDebugTests: Bool {
        #if DEBUG
        return ProcessInfo.processInfo.environment["LABREA_DEBUG_SKIP_AUTH"] == "1"
        #else
        return false
        #endif
    }

    private final class Outcome: @unchecked Sendable {
        var success = false
        var error: Error?
    }

    /// `reason` completes the system's sentence "labrea is trying to …".
    /// Returns the evaluated context; pass it to `Vault.value` so the Secure Enclave
    /// accepts this approval rather than prompting a second time.
    @discardableResult
    static func authorize(_ reason: String) throws -> LAContext {
        #if DEBUG
        // Debug builds only, for automated tests. Release builds (what `make` installs)
        // do not contain this branch. A debug binary also has a different code
        // signature, so the keychain won't hand it items created by the installed app.
        if skippedForDebugTests {
            FileHandle.standardError.write(Data("labrea (debug build): skipping authentication\n".utf8))
            return LAContext()
        }
        #endif
        let context = LAContext()
        context.touchIDAuthenticationAllowableReuseDuration = 0

        var unavailable: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &unavailable) else {
            throw LabreaError("authentication unavailable: \(unavailable?.localizedDescription ?? "unknown reason")")
        }

        let outcome = Outcome()
        let done = DispatchSemaphore(value: 0)
        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { success, error in
            outcome.success = success
            outcome.error = error
            done.signal()
        }
        done.wait()

        guard outcome.success else {
            if let error = outcome.error as? LAError, error.code == .userCancel || error.code == .systemCancel {
                throw LabreaError("authentication cancelled")
            }
            throw LabreaError("authentication failed: \(outcome.error?.localizedDescription ?? "denied")")
        }
        return context
    }
}
