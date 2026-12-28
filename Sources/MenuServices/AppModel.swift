import AppKit
import MenuCore
import UserNotifications

struct ModuleVM: Identifiable {
    let manifest: Manifest
    let status: ModuleStatus?
    let health: Health
    let paused: Bool
    let tailnetURL: String?    // set while served on the tailnet without error
    let tailnetError: String?
    var id: String { manifest.id }
}

enum ModuleCommand { case togglePause, restart, openLog }

/// Owns one Supervisor per installed module and keeps that set in sync with `modules/` (reconcile),
/// polls status files every 3 s, posts module notifications.
@MainActor final class AppModel: ObservableObject {
    @Published var modules: [ModuleVM] = []
    @Published private(set) var accounts: [Account: AccountState] = [:]
    @Published private(set) var logins: [Account: AccountLogin] = [:]
    private(set) var loginFailures: [Account: String] = [:]
    private var checking = false, checkAgain = false
    private var needed = Set<String>()  // accounts modules waited for at the last refresh

    let paths = Paths.current()
    var registry: Registry { Registry(paths: paths) }
    private var sups: [String: Supervisor] = [:]
    private var manifestData: [String: Data] = [:]  // manifest file content each supervisor was started with
    private let defaults: UserDefaults
    private var ledger: NotifyLedger
    private var keep: [AnyObject] = []  // timer, file watchers, signal sources
    private let tailnet: Tailnet = {
        let off: Tailnet.Runner = { _, _ in nil }
        return Tailnet(run: ProcessInfo.processInfo.environment["MENU_TAILNET"] == "off" ? off : Tailnet.cli)
    }()
    private var listening: [String: Bool] = [:]  // module id -> port accepted a connection at the last tick
    private var ports: [String: Int] = [:]  // module id -> effective port, persisted so auto ports stay stable
    private(set) var runs: [String: [Int: ActionRun]] = [:]  // module id -> action index -> last run, for the homepage
    private lazy var homepage = HomepageServer(model: self, tailnet: tailnet)
    var homepagePort: Int { HomepageServer.port }

    /// UNUserNotificationCenter aborts in a process without a bundle id (bare `swift build` binary).
    private let canNotify = Bundle.main.bundleIdentifier != nil
    private let notifyDelegate = NotifyDelegate()

    init() {
        // Bundled: the app's own domain. Bare binary: a plist in the state root, so a temp HOME (smoke test,
        // development) never reads or writes the real user's pause flags and notify ledger.
        // ponytail: an absolute-path suite name is long-standing but undocumented CFPreferences behaviour.
        defaults = canNotify ? .standard
            : UserDefaults(suiteName: paths.stateRoot.appendingPathComponent("defaults").path) ?? .standard
        ledger = NotifyLedger(defaults: defaults)
        if canNotify {
            let c = UNUserNotificationCenter.current()
            c.delegate = notifyDelegate
            c.requestAuthorization(options: [.alert, .sound]) { _, _ in }
        }
        try? FileManager.default.createDirectory(at: paths.modulesDir, withIntermediateDirectories: true)
        tailnet.onError = { id, msg in DispatchQueue.main.async { MainActor.assumeIsolated {
            if let s = self.sups[id] { s.log("menu-services: tailnet: \(msg)\n") }
            else { FileHandle.standardError.write(Data("menu-services: tailnet: \(id): \(msg)\n".utf8)) }
            self.refresh()
        } } }
        // tailscaled keeps serve config, so a killed host leaves entries behind: clear installed modules' ports
        // before reconcile() re-applies them for the ones that run.
        ports = (defaults.dictionary(forKey: "ports") as? [String: Int]) ?? [:]
        tailnet.clear(ports: withPorts(registry.installed().compactMap { try? $0.result.get() }).compactMap(\.tailnetPort) + [homepagePort])
        reconcile()

        keep.append(Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.reconcile() }
        })
        checkAccounts()
        keep.append(Timer.scheduledTimer(withTimeInterval: 600, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkAccounts() }
        })
        // modules/ changes on install/remove; configDir changes when sources.txt is (atomically) rewritten.
        for dir in [paths.modulesDir, paths.configDir] {
            let fd = open(dir.path, O_EVTONLY)
            guard fd >= 0 else { continue }
            let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete],
                                                                queue: .main)
            src.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.reconcile() } }
            src.setCancelHandler { close(fd) }
            src.resume()
            keep.append(src)
        }

        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil,
                                               queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.stopAll() }
        }
        // launchd and `kill` send SIGTERM, which would otherwise end the process without willTerminate.
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { NSApplication.shared.terminate(nil) }
            src.resume()
            keep.append(src)
        }
    }

    // MARK: reconcile

    /// Start new valid manifests, stop removed ones, restart ones whose manifest file changed; then refresh.
    func reconcile() {
        var current: [String: Manifest] = [:]
        for m in withPorts(registry.installed().compactMap({ try? $0.result.get() })) { current[m.id] = m }

        for (id, s) in sups where current[id] == nil {
            s.stop()
            sups[id] = nil
            manifestData[id] = nil
            listening[id] = nil
            runs[id] = nil
            tailnet.set(id, port: nil)
        }
        for (id, m) in current {
            // ponytail: probes run on the main actor every 3 s; loopback connect refuses or accepts at once, 0.2 s cap.
            listening[id] = m.tailnetPort.map { isListening(port: $0) } ?? false
            let data = (try? Data(contentsOf: m.file)) ?? Data()
            if let s = sups[id] {
                if data != manifestData[id] || m.port != s.manifest.port { runs[id] = nil; s.tailnetURL = tailnetURL(m); s.restart(with: m) }
                syncTailnet(s)
            } else {
                let s = Supervisor(manifest: m, paths: paths, defaults: defaults)
                sups[id] = s
                s.tailnetURL = tailnetURL(m)
                s.start()
                syncTailnet(s)
            }
            manifestData[id] = data
        }
        homepage.ensureRunning()
        tailnet.set(Homepage.tailnetID, port: wantedTailnetPort(port: homepagePort, paused: false,
                                                                listening: isListening(port: homepagePort),
                                                                served: tailnet.port(Homepage.tailnetID)))
        tailnet.retryFailed()
        tailnet.heal()  // entries another process removed (e.g. a second host's quit) come back within 3 s
        for (id, s) in sups where needsTailnetURL(have: s.tailnetURL, served: tailnet.port(id) != nil, error: tailnet.error(id)) {
            guard let u = tailnetURL(s.manifest) else { continue }
            s.tailnetURL = u  // Tailscale came up after launch: relaunch once so the worker gets MENU_TAILNET_URL
            s.restart()
        }
        refresh()
    }

    /// Manifests with their effective port set; persists the assignment when it changed.
    private func withPorts(_ ms: [Manifest]) -> [Manifest] {
        let assigned = assignPorts(ms, saved: ports)
        if assigned != ports { ports = assigned; defaults.set(assigned, forKey: "ports") }
        return ms.map { var m = $0; m.port = assigned[m.id]; return m }
    }

    private func refresh() {
        modules = sups.values.map { s in
            let st = s.readStatus()
            if let st { for n in ledger.fresh(st.notify, module: s.manifest.id) {
                post(n.title, n.body ?? "", url: n.url.flatMap(url(_:)))
            } }
            let id = s.manifest.id, err = tailnet.error(id)
            return ModuleVM(manifest: s.manifest, status: st, health: s.health(), paused: s.isPaused,
                            tailnetURL: listening[id] == true && tailnet.port(id) != nil && err == nil ? s.tailnetURL : nil, tailnetError: err)
        }.sorted { $0.manifest.name.localizedStandardCompare($1.manifest.name) == .orderedAscending }
        let now = Set(modules.filter { !$0.paused }.flatMap { $0.status?.needs ?? [] })
        if !now.subtracting(needed).isEmpty { checkAccounts() }  // a module just hit it: do not wait for the timer
        needed = now
    }

    /// Worst state across modules; paused and stopped modules don't count.
    var worst: Health { modules.map(\.health).filter { $0 != .paused && $0 != .stopped }.max() ?? .ok }

    private func stopAll() {
        logins.values.forEach { $0.cancel() }
        homepage.stop()
        tailnet.removeAll()  // first: quick, and must not be lost if launchd kills us during the worker grace
        Supervisor.stopAll(Array(sups.values), wait: 10)
    }

    // MARK: accounts

    /// Accounts to show: those whose CLI is installed.
    var shownAccounts: [Account] { Account.allCases.filter { ![nil, .notInstalled].contains(accounts[$0]) } }

    func waiting(for a: Account) -> Int { modules.filter { !$0.paused && $0.status?.needs.contains(a.rawValue) == true }.count }

    /// Ask the CLIs in the background; a request during a running check runs one more afterwards.
    func checkAccounts() {
        if checking { checkAgain = true; return }
        checking = true
        Task.detached {
            var found: [Account: AccountState] = [:]
            for a in Account.allCases { found[a] = a.check() }
            await self.checked(found)
        }
    }

    private func checked(_ found: [Account: AccountState]) {
        for (a, s) in found {
            if case .signedIn? = accounts[a], s == .signedOut {
                post("\(a.name) is signed out", "Sign in from the Menu Services menu or homepage. Waiting work continues by itself.", url: homepageURL)
            }
            if let e = s.expiring(), !ledger.fresh([Note(id: "expires-\(Int(e.timeIntervalSince1970))", title: "")], module: "_\(a.rawValue)").isEmpty {
                post("\(a.name) sign-in expires soon", "Sign in again before \(e.formatted(date: .abbreviated, time: .shortened)).", url: homepageURL)
            }
        }
        accounts = found
        checking = false
        if checkAgain { checkAgain = false; checkAccounts() }
    }

    var homepageURL: URL? { URL(string: "http://127.0.0.1:\(homepagePort)/") }

    /// Start a sign-in. False when one is already running or the CLI cannot start.
    @discardableResult func signIn(_ a: Account, remote: Bool) -> Bool {
        guard logins[a] == nil else { return false }
        loginFailures[a] = nil
        do {
            logins[a] = try AccountLogin(a, remote: remote, changed: { [weak self] in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.objectWillChange.send() } }
            }, done: { [weak self] failure in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.signInEnded(a, failure) } }
            })
            return true
        } catch {
            loginFailures[a] = "cannot start `\(a.rawValue)`"
            return false
        }
    }

    private func signInEnded(_ a: Account, _ failure: String?) {
        logins[a] = nil
        loginFailures[a] = failure
        post(failure == nil ? "Signed in to \(a.name)" : "\(a.name) sign-in failed", failure ?? "Waiting work continues by itself.", url: nil)
        checkAccounts()
    }

    // MARK: tailnet

    /// `MENU_TAILNET_URL` for a worker of `m`; nil when it has no tailnet port or Tailscale is down.
    /// ponytail: blocks the main actor on `tailscale status` until the name is known once (local, normally ms).
    private func tailnetURL(_ m: Manifest) -> String? { m.tailnetPort.flatMap { tailnet.url(port: $0) } }

    /// Serve the module's port while it should run (installed, not paused). Failures reach its log and menu via
    /// `onError`; the worker runs regardless.
    private func syncTailnet(_ s: Supervisor, retry: Bool = false) {
        let id = s.manifest.id
        tailnet.set(id, port: wantedTailnetPort(port: s.manifest.tailnetPort, paused: s.isPaused,
                                                listening: listening[id] ?? false, served: tailnet.port(id)), retry: retry)
    }

    // MARK: actions

    /// Run action `index` of module `id`. A signal records `ok` at once; an exec records `running`, then its outcome.
    func run(action index: Int, in id: String) {
        guard let s = sups[id], s.manifest.actions.indices.contains(index) else { return }
        switch s.manifest.actions[index] {
        case .signal(_, let sig): s.signal(sig); record(id, index, "ok")
        case .open(_, let target): if let u = url(target) { NSWorkspace.shared.open(u) }
        case .exec(let title, let argv): exec(argv, title: title, index: index, s)
        }
    }

    private func record(_ id: String, _ index: Int, _ state: String, _ detail: String? = nil) {
        runs[id, default: [:]][index] = ActionRun(state: state, detail: detail, at: Date().timeIntervalSince1970)
    }

    func run(_ cmd: ModuleCommand, in id: String) {
        guard let s = sups[id] else { return }
        switch cmd {
        case .togglePause:
            if s.isPaused { s.tailnetURL = tailnetURL(s.manifest) }  // before the resumed launch reads it
            s.isPaused.toggle()
            syncTailnet(s)
        case .restart:
            s.tailnetURL = tailnetURL(s.manifest)
            syncTailnet(s, retry: true)
            s.restart()
        case .openLog: NSWorkspace.shared.open(s.logFile)
        }
        refresh()
    }

    /// Detached: not supervised, the menu doesn't wait. Non-zero exit → notification with the last stderr line.
    private func exec(_ argv: [String], title: String, index: Int, _ s: Supervisor) {
        let id = s.manifest.id
        record(id, index, "running")
        let p = Process()
        Supervisor.configure(p, argv: argv, manifest: s.manifest, statusFile: s.statusFile, tailnetURL: s.tailnetURL)
        let err = Pipe()
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = err
        let name = s.manifest.name
        DispatchQueue.global().async {
            var msg: String?
            do {
                try p.run()
                let data = err.fileHandleForReading.readDataToEndOfFile()  // EOF once the child exits
                p.waitUntilExit()
                if p.terminationStatus != 0 {
                    let last = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).last
                    msg = last.map(String.init) ?? "exit status \(p.terminationStatus)"
                }
            } catch { msg = "\(error)" }
            DispatchQueue.main.async { MainActor.assumeIsolated {
                if let msg {
                    self.post("\(name): \(title) failed", msg, url: nil)
                    self.record(id, index, "failed", msg)
                } else { self.record(id, index, "ok") }
            } }
        }
    }

    // MARK: notifications

    func post(_ title: String, _ body: String, url: URL?) {
        guard canNotify else {
            FileHandle.standardError.write(Data("notification: \(title) — \(body)\n".utf8))
            return
        }
        let c = UNMutableNotificationContent()
        c.title = title
        c.body = body
        if let url { c.userInfo = ["url": url.absoluteString] }
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }
}

/// A string from a manifest or status file: a URL with a scheme, or a file path.
func url(_ s: String) -> URL? {
    if s.hasPrefix("/") || s.hasPrefix("~") { return URL(fileURLWithPath: (s as NSString).expandingTildeInPath) }
    guard let u = URL(string: s), u.scheme != nil else { return nil }
    return u
}

final class NotifyDelegate: NSObject, UNUserNotificationCenterDelegate {
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler done: @escaping () -> Void) {
        if let s = response.notification.request.content.userInfo["url"] as? String, let u = URL(string: s) {
            NSWorkspace.shared.open(u)
        }
        done()
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent n: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .sound])
    }
}
