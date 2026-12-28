import AppKit
import MenuCore
import SwiftUI

struct MenuServicesApp: App {
    @StateObject private var model: AppModel

    init() {
        Self.ensureSingleInstance()
        NSApplication.shared.setActivationPolicy(.accessory)  // bare binary; the bundle sets LSUIElement
        let m = AppModel()  // eager, so modules start at launch rather than on first menu render
        _model = StateObject(wrappedValue: m)
    }

    var body: some Scene {
        MenuBarExtra {
            MenuContent(model: model)
        } label: {
            Image(systemName: Self.icon(model.worst))
        }
        .menuBarExtraStyle(.menu)
    }

    static func icon(_ h: Health) -> String {
        switch h {
        case .error, .stuck: return "exclamationmark.triangle"
        case .working: return "square.grid.2x2.fill"
        default: return "square.grid.2x2"
        }
    }

    /// Exclusive lock file in the state root, however the host was launched: the bundle, the `~/.local/bin`
    /// symlink (no bundle id there) or a bare build all share it, so a second host can't strip the first one's
    /// tailnet entries on its quit.
    private static func ensureSingleInstance() {
        let root = Paths.current().stateRoot
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        // CLOEXEC: a worker orphaned by a SIGKILLed host must not keep the lock.
        let fd = open(root.appendingPathComponent("app.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o644)
        if fd < 0 || flock(fd, LOCK_EX | LOCK_NB) != 0 {
            FileHandle.standardError.write(Data("menu-services: already running\n".utf8))
            exit(0)
        }
        // fd stays open for the life of the process; the lock goes away when it exits.
    }
}

struct MenuContent: View {
    @ObservedObject var model: AppModel

    var body: some View {
        if model.modules.isEmpty { Text("No modules installed") }
        ForEach(model.modules) { m in
            Menu {
                ModuleMenu(model: model, m: m)
            } label: {
                Label("\(m.manifest.name)\(Self.suffix(m.health))", systemImage: m.manifest.icon)
            }
        }
        Divider()
        ForEach(model.shownAccounts, id: \.self) { AccountMenu(model: model, a: $0) }
        Button("Open Homepage") {
            if let u = model.homepageURL { NSWorkspace.shared.open(u) }
        }
        Button("Manage Modules…") {
            ManageWindow.show(model)
        }
        Button("Fix Permissions…") {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!)
        }
        Divider()
        Button("Quit Menu Services") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }

    static func suffix(_ h: Health) -> String {
        switch h {
        case .ok, .stopped: return ""
        case .paused: return " — paused"
        case .starting: return " — starting"
        case .working: return " — working"
        case .error: return " — error"
        case .stuck: return " — stuck"
        }
    }
}

struct AccountMenu: View {
    @ObservedObject var model: AppModel
    let a: Account

    var body: some View {
        let login = model.logins[a], waiting = model.waiting(for: a)
        Menu("\(a.name): \(login != nil ? "signing in…" : model.accounts[a]?.text ?? "")\(waiting > 0 ? " (\(waiting) waiting)" : "")") {
            if let login {
                if let u = login.url.flatMap(URL.init(string:)) { Button("Open Sign-in Page") { NSWorkspace.shared.open(u) } }
                Button("Enter Code on Homepage…") { if let u = model.homepageURL { NSWorkspace.shared.open(u) } }
                Button("Cancel Sign-in") { login.cancel() }
            } else {
                Button(model.accounts[a] == .signedOut ? "Sign In…" : "Sign In Again…") { model.signIn(a, remote: false) }
                if let f = model.loginFailures[a] { Text("Last attempt: \(f)") }
                Button("Check Now") { model.checkAccounts() }
            }
        }
    }
}

struct ModuleMenu: View {
    @ObservedObject var model: AppModel
    let m: ModuleVM

    var body: some View {
        if let h = m.status?.headline { Text(h) }
        ForEach(Array((m.status?.lines ?? []).enumerated()), id: \.offset) { Text($0.element) }
        if let u = m.tailnetURL { Button("Open \(u)") { if let u = URL(string: u) { NSWorkspace.shared.open(u) } } }
        if let e = m.tailnetError { Text("Tailnet: \(e)") }
        if let links = m.status?.links, !links.isEmpty {
            Divider()
            ForEach(Array(links.enumerated()), id: \.offset) { _, l in
                Button(l.title) { if let u = url(l.url) { NSWorkspace.shared.open(u) } }
            }
        }
        if !m.manifest.actions.isEmpty {
            Divider()
            ForEach(Array(m.manifest.actions.enumerated()), id: \.offset) { i, a in
                Button(a.title) { model.run(action: i, in: m.id) }.disabled(m.paused)
            }
        }
        Divider()
        Button(m.paused ? "Resume" : "Pause") { model.run(.togglePause, in: m.id) }
        Button("Restart") { model.run(.restart, in: m.id) }
        Button("Open Log") { model.run(.openLog, in: m.id) }
    }
}
