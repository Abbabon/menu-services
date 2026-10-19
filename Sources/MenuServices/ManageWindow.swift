import AppKit
import MenuCore
import SwiftUI
import UniformTypeIdentifiers

/// Install/uninstall modules and manage the folders searched for installable ones.
/// Every mutation goes through Registry (same code as the CLI), then AppModel.reconcile().
struct ManageWindow: View {
    @ObservedObject var model: AppModel
    @State private var installed: [Registry.Entry] = []
    @State private var available: [Manifest] = []
    @State private var sources: [URL] = []
    @State private var error: String?
    @State private var scanning = false
    @State private var scanGen = 0

    /// A plain NSWindow rather than a SwiftUI Window scene: scenes open at launch on macOS 14 and
    /// `.defaultLaunchBehavior(.suppressed)` needs 15, so a login-launched menu bar app would pop it up.
    @MainActor private static var window: NSWindow?

    @MainActor static func show(_ model: AppModel) {
        if window == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView: ManageWindow(model: model)))
            w.title = "Manage Modules"
            w.styleMask = [.titled, .closable, .resizable, .miniaturizable]
            w.isReleasedWhenClosed = false
            w.center()
            window = w
        }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private var registry: Registry { model.registry }

    var body: some View {
        List {
            if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }

            Section("Installed") {
                if installed.isEmpty { Text("Nothing installed").foregroundStyle(.secondary) }
                ForEach(installed, id: \.link) { e in
                    switch e.result {
                    case .success(let m):
                        row(m, trailing: health(m.id), button: "Remove") { act { try registry.remove(id: m.id) } }
                    case .failure(let err):
                        VStack(alignment: .leading) {
                            HStack {
                                Text(e.link.lastPathComponent).bold()
                                Spacer()
                                Button("Remove") { act { try registry.remove(id: Self.linkId(e.link)) } }
                            }
                            Text(String(describing: err)).foregroundStyle(.red).font(.caption).textSelection(.enabled)
                        }
                    }
                }
            }

            Section("Available") {
                if available.isEmpty { Text(scanning ? "Scanning…" : "No installable modules found in the source folders")
                    .foregroundStyle(.secondary) }
                ForEach(available, id: \.id) { m in
                    row(m, trailing: nil, button: "Install") { act { try registry.install(m.file) } }
                }
            }

            Section("Source folders") {
                ForEach(sources, id: \.path) { s in
                    HStack {
                        Text(s.path).textSelection(.enabled)
                        Spacer()
                        Button("Remove") { act { try registry.removeSource(s) } }
                    }
                }
                HStack {
                    Button("Add Module…") { pick(files: true) { u in act { try registry.install(u) } } }
                    Button("Add Folder…") { pick(files: false) { u in act { try registry.addSource(u) } } }
                    Spacer()
                    if scanning { ProgressView().controlSize(.small) }
                    Button("Rescan") { reload() }
                }
            }
        }
        .frame(minWidth: 560, minHeight: 440)
        .onAppear { reload() }
        .onReceive(model.$modules) { _ in installed = registry.installed() }
    }

    private func row(_ m: Manifest, trailing: String?, button: String, _ action: @escaping () -> Void) -> some View {
        HStack {
            VStack(alignment: .leading) {
                Text(m.name).bold()
                Text(m.id).font(.caption).foregroundStyle(.secondary)
                Text(m.file.path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            Spacer()
            if let trailing { Text(trailing).foregroundStyle(.secondary) }
            Button(button, action: action)
        }
    }

    private func health(_ id: String) -> String {
        model.modules.first { $0.id == id }.map { "\($0.health)" } ?? "starting"
    }

    /// Link file name minus ".menu-module.toml": what Registry.remove falls back to for unreadable entries.
    private static func linkId(_ link: URL) -> String { String(link.lastPathComponent.dropLast(".menu-module.toml".count)) }

    private func act(_ body: () throws -> some Any) {
        do { _ = try body(); error = nil } catch { self.error = "\(error)" }
        model.reconcile()
        reload()
    }

    /// Installed/sources are cheap; the recursive source scan runs off the main actor.
    private func reload() {
        installed = registry.installed()
        sources = registry.sources()
        scanning = true
        let r = registry
        scanGen += 1
        let gen = scanGen
        Task {
            let found = await Task.detached { r.available() }.value
            guard gen == scanGen else { return }  // a newer scan owns the result
            available = found
            scanning = false
        }
    }

    private func pick(files: Bool, _ done: (URL) -> Void) {
        let p = NSOpenPanel()
        p.canChooseFiles = files
        p.canChooseDirectories = !files
        p.allowsMultipleSelection = false
        if files, let t = UTType(filenameExtension: "toml") { p.allowedContentTypes = [t] }
        if files { p.message = "Choose a *.menu-module.toml file" }
        NSApp.activate(ignoringOtherApps: true)
        if p.runModal() == .OK, let u = p.url {
            if files && !u.lastPathComponent.hasSuffix(".menu-module.toml") {
                error = "Not a *.menu-module.toml file: \(u.lastPathComponent)"
            } else { done(u) }
        }
    }
}
