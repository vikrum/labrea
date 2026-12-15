import AppKit

// One executable serves as both the menu bar app and the CLI. Sharing a binary
// means the keychain items the app creates are readable by the CLI without an
// access prompt, because the keychain ACL trusts the binary that created them.
//
//   - launched by Finder / `open` / login items (no tty, no args) -> menu bar app
//   - invoked with arguments, or from a terminal                   -> CLI

let args = Array(CommandLine.arguments.dropFirst())
let launchedByLaunchServices = args.first?.hasPrefix("-psn_") == true

if launchedByLaunchServices || (args.isEmpty && isatty(STDIN_FILENO) == 0) {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
} else {
    exit(CLI.run(args))
}
