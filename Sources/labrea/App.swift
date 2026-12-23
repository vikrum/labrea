import AppKit
import ServiceManagement
import SwiftUI

// MARK: - App shell

/// Status item that opens (or closes) the labrea window on click; right-click
/// or control-click shows a small menu. No SwiftUI `App`: a plain NSStatusItem is
/// the only way to make a click open a window rather than a popover or menu.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let model = VaultModel()
    private var statusItem: NSStatusItem?
    private var window: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        CacheSettings.restore()
        // Accessory apps show no menu bar, but key equivalents still route through
        // the main menu: without it ⌘V, ⌘C, ⌘W and ⌘Q do nothing in the window.
        NSApp.mainMenu = Self.makeMainMenu()

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            button.image = NSImage(systemSymbolName: "key.fill", accessibilityDescription: "labrea")
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        statusItem = item
    }

    /// `open -a labrea` / `labrea app` while running.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWindow()
        return false
    }

    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true {
            showStatusMenu(from: sender)
        } else if let window, window.isVisible, window.isKeyWindow {
            window.performClose(nil)
        } else {
            showWindow()
        }
    }

    private func showStatusMenu(from button: NSStatusBarButton) {
        let menu = NSMenu()
        let open = menu.addItem(withTitle: "Open labrea", action: #selector(openFromMenu), keyEquivalent: "")
        open.target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit labrea", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 5), in: button)
    }

    @objc private func openFromMenu() { showWindow() }

    func showWindow() {
        model.reload()
        let window = self.window ?? makeWindow()
        self.window = window
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    private func makeWindow() -> NSWindow {
        let hosting = NSHostingController(rootView: MainView().environment(model))
        hosting.sizingOptions = [.minSize]
        let window = LabreaWindow(contentViewController: hosting)
        window.title = "labrea"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.setContentSize(NSSize(width: 600, height: 620))
        window.center()
        window.setFrameAutosaveName("labrea.main")
        return window
    }

    func windowDidBecomeKey(_ notification: Notification) {
        model.reload()
    }

    private static func makeMainMenu() -> NSMenu {
        let main = NSMenu()
        func submenu(_ title: String, _ items: [NSMenuItem]) {
            let item = NSMenuItem()
            item.submenu = NSMenu(title: title)
            items.forEach { item.submenu?.addItem($0) }
            main.addItem(item)
        }
        func item(_ title: String, _ action: String, _ key: String, _ modifiers: NSEvent.ModifierFlags = .command) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: Selector(action), keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            return item
        }
        submenu("labrea", [item("Quit labrea", "terminate:", "q")])
        submenu("File", [item("Close", "performClose:", "w")])
        submenu("Edit", [
            item("Undo", "undo:", "z"),
            item("Redo", "redo:", "z", [.command, .shift]),
            .separator(),
            item("Cut", "cut:", "x"),
            item("Copy", "copy:", "c"),
            item("Paste", "paste:", "v"),
            item("Select All", "selectAll:", "a"),
        ])
        return main
    }
}

/// Escape closes the window, like a sheet.
final class LabreaWindow: NSWindow {
    override func cancelOperation(_ sender: Any?) {
        performClose(sender)
    }
}

// MARK: - Model

@MainActor
@Observable
final class VaultModel {
    var entries: [Entry] = []
    var aws = AWS.Overview()
    var error: String?
    var launchAtLogin = SMAppService.mainApp.status == .enabled

    @ObservationIgnored private var watcher: DispatchSourceFileSystemObject?

    init() {
        reload()
        watchConfigDirectory()
    }

    var envEntries: [Entry] { entries.filter { $0.profile == nil } }
    var activeCount: Int { envEntries.filter(\.active).count }

    func entry(named name: String) -> Entry? { entries.first { $0.name == name } }
    func hasProfile(_ name: String) -> Bool { aws.profiles.contains { $0.name == name } }

    func reload() {
        do {
            let entries = try Vault.entries()
            let aws = AWS.overview(entries: entries)
            if entries != self.entries { self.entries = entries }
            if aws != self.aws { self.aws = aws }
        } catch {
            self.error = error.localizedDescription
        }
    }

    // Environment

    func toggle(_ entry: Entry) {
        perform { try Vault.setActive(entry.name, !entry.active) }
    }

    func remove(_ entry: Entry) {
        perform { try Vault.remove(entry.name) }
    }

    @discardableResult
    func saveEnv(name: String, value: String) -> Bool {
        perform {
            if let profile = entry(named: name)?.profile {
                throw LabreaError("\(name) belongs to the AWS profile \(profile); change it on the AWS tab")
            }
            try Vault.set(name, value: value)
        }
    }

    // AWS

    @discardableResult
    func saveAWS(profile: String, keyID: String, secret: String, token: String) -> Bool {
        perform { try AWS.save(profile: profile, keyID: keyID, secret: secret, token: token) }
    }

    func removeAWS(_ profile: String) {
        perform { try AWS.remove(profile: profile) }
    }

    func configureAWS(_ profile: String) {
        perform { try AWS.configure(profile: profile) }
    }

    func importAWS(_ profiles: [String]) {
        perform { try AWS.performImport(try AWS.planImport(profiles)) }
    }

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            self.error = "Open at login: \(error.localizedDescription)"
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    @discardableResult
    private func perform(_ body: () throws -> Void) -> Bool {
        defer { reload() }
        do {
            try body()
            error = nil
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    /// Pick up changes the CLI makes while the app is running. The config file is
    /// replaced atomically, so watch the directory rather than the file.
    private func watchConfigDirectory() {
        try? FileManager.default.createDirectory(at: Vault.directory, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        let fd = open(Vault.directory.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write, queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.reload() }
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        watcher = source
    }
}

// MARK: - Window

struct MainView: View {
    @Environment(VaultModel.self) private var model
    @State private var tab = Tab.environment

    private enum Tab { case environment, aws, settings }

    private static let loadCommand = #"eval "$(labrea env)""#

    var body: some View {
        VStack(spacing: 0) {
            TabView(selection: $tab) {
                EnvironmentTab()
                    .tabItem { Text("Environment") }
                    .tag(Tab.environment)
                AWSTab()
                    .tabItem { Text("AWS") }
                    .tag(Tab.aws)
                CacheSettings()
                    .tabItem { Text("Settings") }
                    .tag(Tab.settings)
            }
            .padding(12)

            if let error = model.error {
                HStack(alignment: .top) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
                    Text(error).textSelection(.enabled)
                    Spacer()
                    Button {
                        model.error = nil
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .buttonStyle(.borderless)
                }
                .font(.callout)
                .padding(.horizontal, 16)
                .padding(.bottom, 10)
            }

            Divider()

            HStack {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(Self.loadCommand, forType: .string)
                } label: {
                    Label("Copy load command", systemImage: "doc.on.doc")
                }
                .help(Self.loadCommand)

                Spacer()

                Toggle("Open at login", isOn: Binding(
                    get: { model.launchAtLogin },
                    set: { model.setLaunchAtLogin($0) }
                ))
                .toggleStyle(.checkbox)

                Button("Quit") { NSApp.terminate(nil) }
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .frame(minWidth: 540, minHeight: 520)
    }
}

private let masked = "••••••••••••"

private struct DeleteControl: View {
    let isPending: Bool
    let onAsk: () -> Void
    let onCancel: () -> Void
    let onConfirm: () -> Void

    var body: some View {
        if isPending {
            Button("Cancel", action: onCancel)
                .controlSize(.small)
            Button("Delete", role: .destructive, action: onConfirm)
                .controlSize(.small)
                .tint(.red)
                .buttonStyle(.borderedProminent)
        } else {
            Button(action: onAsk) {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .help("Delete")
        }
    }
}

// MARK: Environment tab

struct EnvironmentTab: View {
    @Environment(VaultModel.self) private var model
    @State private var pendingDelete: String?
    @State private var name = ""
    @State private var value = ""
    @FocusState private var focus: Field?

    private enum Field { case name, value }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Checked keys are exported by `labrea env`; unchecked ones are unset.")
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(model.activeCount) of \(model.envEntries.count) active")
                    .foregroundStyle(.secondary)
            }
            .font(.callout)

            if model.envEntries.isEmpty {
                ContentUnavailableView("No keys yet", systemImage: "key",
                                       description: Text("Add one below."))
                    .frame(maxHeight: .infinity)
            } else {
                List {
                    ForEach(model.envEntries) { row($0) }
                }
                .listStyle(.inset)
            }

            form
        }
        .padding(8)
    }

    private func row(_ entry: Entry) -> some View {
        HStack(spacing: 10) {
            Button {
                model.toggle(entry)
            } label: {
                Image(systemName: entry.active ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 16))
                    .foregroundStyle(entry.active ? Color.accentColor : Color.secondary)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(entry.active ? "Active: exported by labrea env" : "Inactive: click to export")

            Text(entry.name)
                .font(.system(.body, design: .monospaced))
                .foregroundStyle(entry.active ? .primary : .secondary)
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer(minLength: 8)

            Text(masked).foregroundStyle(.tertiary)

            Button {
                name = entry.name
                value = ""
                focus = .value
            } label: {
                Image(systemName: "pencil")
            }
            .buttonStyle(.borderless)
            .help("Replace value")

            DeleteControl(
                isPending: pendingDelete == entry.name,
                onAsk: { pendingDelete = entry.name },
                onCancel: { pendingDelete = nil },
                onConfirm: {
                    pendingDelete = nil
                    model.remove(entry)
                }
            )
        }
        .padding(.vertical, 2)
    }

    private var trimmedName: String { name.trimmingCharacters(in: .whitespaces) }
    private var nameIsValid: Bool { Vault.isValidName(trimmedName) }
    private var isUpdate: Bool { model.entry(named: trimmedName) != nil }

    private var form: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    TextField("NAME", text: $name)
                        .font(.system(.body, design: .monospaced))
                        .autocorrectionDisabled()
                        .focused($focus, equals: .name)
                        .onSubmit { focus = .value }
                        .frame(width: 210)
                    SecureField("value", text: $value)
                        .focused($focus, equals: .value)
                        .onSubmit(submit)
                    Button(isUpdate ? "Update" : "Add", action: submit)
                        .buttonStyle(.borderedProminent)
                        .disabled(!nameIsValid || value.isEmpty)
                }
                .textFieldStyle(.roundedBorder)

                if !trimmedName.isEmpty && !nameIsValid {
                    Text("Use letters, digits and _, not starting with a digit.")
                        .font(.caption)
                        .foregroundStyle(.red)
                } else if isUpdate {
                    Text("Replaces the stored value for \(trimmedName).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(4)
        } label: {
            Text(isUpdate ? "Replace value" : "Add key")
        }
    }

    private func submit() {
        guard nameIsValid, !value.isEmpty else { return }
        if model.saveEnv(name: trimmedName, value: value) {
            name = ""
            value = ""
            focus = .name
        }
    }
}

// MARK: AWS tab

struct AWSTab: View {
    @Environment(VaultModel.self) private var model
    @State private var pendingDelete: String?
    @State private var profile = ""
    @State private var keyID = ""
    @State private var secret = ""
    @State private var token = ""
    @State private var showForm = false
    @FocusState private var focus: Field?

    private enum Field { case profile, keyID, secret, token }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("The AWS CLI and SDKs get these through `credential_process`, with Touch ID each time.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
                if !showForm {
                    Button {
                        clear()
                        showForm = true
                        focus = .profile
                    } label: {
                        Label("Add profile", systemImage: "plus")
                    }
                    .controlSize(.small)
                }
            }

            if model.aws.profiles.isEmpty && model.aws.importable.isEmpty {
                ContentUnavailableView("No AWS profiles", systemImage: "cloud",
                                       description: Text("Add one below."))
                    .frame(maxHeight: .infinity)
            } else {
                List {
                    ForEach(model.aws.profiles) { p in
                        Section {
                            details(p)
                        } header: {
                            header(p)
                        }
                    }
                    if !model.aws.importable.isEmpty {
                        Section {
                            ForEach(model.aws.importable, id: \.self) { name in
                                HStack {
                                    Image(systemName: "doc.text").foregroundStyle(.orange)
                                    Text(name).font(.system(.body, design: .monospaced))
                                    Spacer()
                                    Button("Move into labrea") { model.importAWS([name]) }
                                        .controlSize(.small)
                                }
                            }
                        } header: {
                            Text("Keys still on disk in ~/.aws/credentials")
                        }
                    }
                }
                .listStyle(.inset)
            }

            if showForm { form }
        }
        .padding(8)
    }

    private func header(_ p: AWS.Profile) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "cloud.fill").foregroundStyle(.secondary)
            Text(p.name)
                .font(.system(.headline, design: .monospaced))
                .foregroundStyle(.primary)
            if let region = p.region {
                Text(region)
                    .font(.caption)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(.quaternary, in: Capsule())
            }
            Spacer()
            Button {
                clear()
                profile = p.name
                showForm = true
                focus = .keyID
            } label: {
                Image(systemName: "pencil")
            }
            .buttonStyle(.borderless)
            .help("Replace keys")

            DeleteControl(
                isPending: pendingDelete == p.name,
                onAsk: { pendingDelete = p.name },
                onCancel: { pendingDelete = nil },
                onConfirm: {
                    pendingDelete = nil
                    model.removeAWS(p.name)
                }
            )
            .help("Delete the keys and the credential_process line")
        }
        .padding(.top, 6)
    }

    @ViewBuilder
    private func details(_ p: AWS.Profile) -> some View {
        let names = AWS.keyNames(for: p.name)
        keyRow("Access key ID", names.id, present: p.hasKeyID)
        keyRow("Secret access key", names.secret, present: p.hasSecret)
        if p.hasToken {
            keyRow("Session token", names.token, present: true)
        }

        if !(p.hasKeyID && p.hasSecret) {
            status("Keys are missing, so AWS calls with this profile will fail.", warning: true)
        }
        if p.shadowed {
            status("~/.aws/credentials still has keys for this profile, and AWS uses those first.",
                   warning: true, fix: "Remove from file") { model.configureAWS(p.name) }
        } else if !p.configured {
            status("~/.aws/config doesn't send this profile to labrea.",
                   warning: true, fix: "Fix") { model.configureAWS(p.name) }
        } else if p.hasKeyID && p.hasSecret {
            status("credential_process → labrea", warning: false)
        }
    }

    private func keyRow(_ label: String, _ name: String, present: Bool) -> some View {
        HStack {
            Text(label).frame(width: 130, alignment: .leading)
            Text(present ? masked : "missing")
                .foregroundStyle(present ? .tertiary : .secondary)
            Spacer()
            Text(name)
                .font(.caption.monospaced())
                .foregroundStyle(.tertiary)
                .textSelection(.enabled)
        }
    }

    private func status(_ text: String, warning: Bool, fix: String? = nil, action: (() -> Void)? = nil) -> some View {
        HStack {
            Image(systemName: warning ? "exclamationmark.triangle.fill" : "checkmark.seal.fill")
                .foregroundStyle(warning ? .orange : .green)
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            if let fix, let action {
                Button(fix, action: action).controlSize(.small)
            }
        }
    }

    private var trimmedProfile: String { profile.trimmingCharacters(in: .whitespaces) }
    private var profileIsValid: Bool { AWS.isValidProfileName(trimmedProfile) }
    private var isReplace: Bool { model.hasProfile(trimmedProfile) }
    private var canSave: Bool { profileIsValid && !keyID.isEmpty && !secret.isEmpty }

    private var form: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 6) {
                    GridRow {
                        Text("Profile")
                        TextField("name, e.g. prod", text: $profile)
                            .font(.system(.body, design: .monospaced))
                            .autocorrectionDisabled()
                            .focused($focus, equals: .profile)
                            .onSubmit { focus = .keyID }
                    }
                    GridRow {
                        Text("Access key ID")
                        SecureField("AKIA…", text: $keyID)
                            .focused($focus, equals: .keyID)
                            .onSubmit { focus = .secret }
                    }
                    GridRow {
                        Text("Secret access key")
                        SecureField("", text: $secret)
                            .focused($focus, equals: .secret)
                            .onSubmit { focus = .token }
                    }
                    GridRow {
                        Text("Session token")
                        SecureField("optional", text: $token)
                            .focused($focus, equals: .token)
                            .onSubmit(submit)
                    }
                }
                .textFieldStyle(.roundedBorder)

                HStack(alignment: .firstTextBaseline) {
                    Group {
                        if !trimmedProfile.isEmpty && !profileIsValid {
                            Text("Profile names use letters, digits, - _ and .")
                                .foregroundStyle(.red)
                        } else if isReplace {
                            Text("Replaces all keys for \(trimmedProfile). An empty session token removes the stored one.")
                                .foregroundStyle(.secondary)
                        } else {
                            Text("Also points this profile's credential_process at labrea in ~/.aws/config.")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)

                    Spacer()

                    Button("Cancel") {
                        clear()
                        showForm = false
                    }
                    .keyboardShortcut(.cancelAction)
                    Button(isReplace ? "Replace keys" : "Add profile", action: submit)
                        .buttonStyle(.borderedProminent)
                        .disabled(!canSave)
                }
            }
            .padding(4)
        } label: {
            Text(isReplace ? "Replace keys for \(trimmedProfile)" : "Add profile")
        }
    }

    private func clear() {
        profile = ""
        keyID = ""
        secret = ""
        token = ""
    }

    private func submit() {
        guard canSave else { return }
        if model.saveAWS(profile: trimmedProfile, keyID: keyID, secret: secret, token: token) {
            clear()
            showForm = false
        }
    }
}

private struct CacheSettings: View {
    private static let enabledKey = "cacheRequests"
    private static let durationKey = "cacheDuration"
    @AppStorage(CacheSettings.enabledKey) private var enabled = false
    @AppStorage(CacheSettings.durationKey) private var duration = CacheDuration.minutes15

    static func restore() {
        let defaults = UserDefaults.standard
        let duration = CacheDuration(rawValue: defaults.integer(forKey: durationKey)) ?? .minutes15
        CacheServer.shared.configure(defaults.bool(forKey: enabledKey) ? duration : nil)
    }

    var body: some View {
        Form {
            Section {
                Toggle("Cache requests", isOn: $enabled)
                Picker("Cache for", selection: $duration) {
                    ForEach(CacheDuration.allCases, id: \.self) { Text($0.label) }
                }
                .disabled(!enabled)
            } footer: {
                Text("After you approve labrea get, the same command in the same shell can read that secret again without Touch ID. The timer starts at approval. Changing these settings or quitting labrea clears the cache.")
            }
        }
        .formStyle(.grouped)
        .onChange(of: enabled ? duration : nil) { _, choice in CacheServer.shared.configure(choice) }
    }
}
