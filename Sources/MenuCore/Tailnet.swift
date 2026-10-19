import Foundation

public struct TailnetError: Error, CustomStringConvertible {
    public let description: String
    init(_ d: String) { description = d }
}

/// Exposes module ports on the tailnet with `tailscale serve --https=<port> http://127.0.0.1:<port>` and keeps
/// those entries in line with which modules should be running.
///
/// Threading: public members may be called from any thread and never block on the CLI, except `dnsName()`,
/// `removeAll()` and `wait()`. CLI calls run one at a time, in call order, on a serial queue, so the serve and
/// off for one port can't overtake each other.
public final class Tailnet: @unchecked Sendable {
    /// Runs `tailscale <args>` and returns its exit code and combined stdout/stderr. nil: CLI not found.
    public typealias Runner = @Sendable (_ args: [String], _ timeout: TimeInterval) -> (code: Int32, out: String)?

    /// Called on the tailnet queue when exposing a module fails (module id, message), unless superseded.
    public var onError: (@Sendable (String, String) -> Void)? {
        get { lock.withLock { _onError } }
        set { lock.withLock { _onError = newValue } }
    }

    let run: Runner
    private let queue = DispatchQueue(label: "menu-services.tailnet")
    private let lock = NSLock()
    private var served: [String: Int] = [:]   // module id -> port served (or queued to be)
    private var errors: [String: String] = [:]
    private var name: String?
    private var fails: [String: (n: Int, next: Date)] = [:]  // consecutive serve failures, earliest retry
    private var pendingOff: [Int: (n: Int, next: Date)] = [:]  // startup clears that failed, retried by retryFailed()
    private var lookupFailedAt: Date?  // last failed name lookup, so a wedged tailscaled costs one timeout per 30 s
    private var healing = false  // a heal() check is queued
    private var _onError: (@Sendable (String, String) -> Void)?
    private let now: @Sendable () -> Date

    public init(run: @escaping Runner = Tailnet.cli, now: @escaping @Sendable () -> Date = Date.init) {
        self.run = run
        self.now = now
    }

    // MARK: lifecycle

    /// Startup: remove entries a killed host left behind on these ports (installed modules' ports only).
    public func clear(ports: [Int]) {
        guard !ports.isEmpty else { return }
        queue.async { for p in ports { self.clearOne(p, n: 0) } }
    }

    /// `off` for a port nobody serves; failures (Tailscale not up yet) go to `pendingOff` with a doubling backoff.
    private func clearOne(_ p: Int, n: Int) {
        // On a retry, a port served since needs no off: the serve replaced the entry (and an off would kill it).
        if n > 0, lock.withLock({ served.values.contains(p) }) { lock.withLock { pendingOff[p] = nil }; return }
        let ok = off(p)
        lock.withLock {
            pendingOff[p] = ok ? nil : (n + 1, now().addingTimeInterval(min(10 * pow(2, Double(n)), 300)))
        }
    }

    /// Serve `port` for module `id`, or nothing when nil. No-op when already in that state, so restarts and crash
    /// relaunches don't touch tailscale. `retry`: run `serve` again if the last attempt failed.
    public func set(_ id: String, port: Int?, retry: Bool = false) {
        let change: Int?? = lock.withLock {  // nil: nothing to do; .some(old port)
            let old = served[id]
            guard old != port || (retry && port != nil && errors[id] != nil) else { return nil }
            served[id] = port
            errors[id] = nil
            if old != port { fails[id] = nil }
            if let port { pendingOff[port] = nil }  // serving replaces any stale entry
            return .some(old)
        }
        guard let old = change else { return }
        queue.async {
            if let old, old != port { _ = self.off(old) }
            if let port { self.serveNow(id, port) }
        }
    }

    /// On the queue: `serve`, recording a failure for `retryFailed()` unless superseded.
    private func serveNow(_ id: String, _ port: Int) {
        do {
            try serve(port)
            lock.withLock { if served[id] == port { fails[id] = nil } }
        } catch {
            let msg = "\(error)"
            let cb: (@Sendable (String, String) -> Void)? = lock.withLock {
                guard served[id] == port else { return nil }  // superseded by a later set()
                errors[id] = msg
                let n = (fails[id]?.n ?? 0) + 1
                fails[id] = (n, now().addingTimeInterval(min(10 * pow(2, Double(n - 1)), 300)))
                return _onError
            }
            cb?(id, msg)
        }
    }

    /// Re-serve entries that were served fine but are gone from tailscaled (another process ran `serve off`).
    /// One `serve status --json` per call, none while the last is still queued or nothing is believed served;
    /// failed entries are left to `retryFailed()`.
    public func heal() {
        let go = lock.withLock {
            guard !healing, served.keys.contains(where: { errors[$0] == nil }) else { return false }
            healing = true
            return true
        }
        guard go else { return }
        queue.async {
            let live = self.servedPorts()
            let missing = self.lock.withLock {
                self.healing = false
                return live.map { live in self.served.filter { self.errors[$0.key] == nil && !live.contains($0.value) } } ?? [:]
            }
            for (id, p) in missing { self.serveNow(id, p) }
        }
    }

    /// Re-serve every failed, still-wanted entry whose backoff (10 s doubling to 5 min) has elapsed, so a Tailscale
    /// that comes up after the host started gets its entries without a menu action.
    public func retryFailed() {
        let due = lock.withLock {
            let t = now()
            return errors.keys.compactMap { id -> (String, Int)? in
                guard let p = served[id], let f = fails[id], f.next <= t else { return nil }
                return (id, p)
            }
        }
        for (id, p) in due { set(id, port: p, retry: true) }
        let clears = lock.withLock {
            let t = now()
            return pendingOff.compactMap { p, f in f.next <= t && !served.values.contains(p) ? (p, f.n) : nil }
        }
        for (p, n) in clears { queue.async { self.clearOne(p, n: n) } }
    }

    /// Host quit: remove every entry this host serves, waiting for the CLI.
    public func removeAll() {
        let ports = lock.withLock { () -> [Int] in
            defer { served = [:]; errors = [:]; fails = [:]; pendingOff = [:] }
            return Array(served.values)
        }
        queue.sync { for p in ports { _ = off(p) } }
    }

    /// Port currently served for `id` (nil also while not wanted).
    public func port(_ id: String) -> Int? { lock.withLock { served[id] } }
    public func error(_ id: String) -> String? { lock.withLock { errors[id] } }

    /// Block until queued CLI calls are done (tests).
    public func wait() { queue.sync {} }

    // MARK: CLI

    /// `https://<MagicDNS name>:<port>`, nil when Tailscale isn't up. Blocks on `tailscale status` until a name is
    /// known, then reuses it. A failed lookup is remembered for 30 s.
    public func url(port: Int) -> String? {
        let cached: (name: String?, failedRecently: Bool) = lock.withLock {
            (name, lookupFailedAt.map { now().timeIntervalSince($0) < 30 } ?? false)
        }
        if let n = cached.name { return Self.url(n, port) }
        if cached.failedRecently { return nil }
        guard let n = try? dnsName() else {
            lock.withLock { lookupFailedAt = now() }
            return nil
        }
        lock.withLock { name = n; lookupFailedAt = nil }
        return Self.url(n, port)
    }

    static func url(_ dnsName: String, _ port: Int) -> String { "https://\(dnsName):\(port)" }

    /// MagicDNS name of this machine without the trailing dot, or why there is none.
    public func dnsName() throws -> String {
        guard let r = run(["status", "--json"], 5) else { throw TailnetError("tailscale CLI not found") }
        struct Status: Decodable {
            struct Me: Decodable { let DNSName: String? }
            let BackendState: String?
            let me: Me?
            enum CodingKeys: String, CodingKey { case BackendState, me = "Self" }
        }
        guard r.code == 0, let st = try? JSONDecoder().decode(Status.self, from: Data(r.out.utf8))
        else { throw TailnetError("tailscale status failed: \(Self.trim(r.out))") }
        let n = (st.me?.DNSName ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard st.BackendState == "Running", !n.isEmpty
        else { throw TailnetError("tailscale is not running or logged out (state \(st.BackendState ?? "unknown"))") }
        return n
    }

    private func serve(_ port: Int) throws {
        guard let r = run(["serve", "--bg", "--yes", "--https=\(port)", "http://127.0.0.1:\(port)"], 15)
        else { throw TailnetError("tailscale CLI not found") }
        // The output says how to enable HTTPS / Serve (with an admin URL) when the tailnet hasn't.
        guard r.code == 0 else { throw TailnetError("tailscale serve failed: \(Self.trim(r.out))") }
    }

    /// HTTPS ports in tailscaled's serve config; nil when it can't be read. An empty config prints `null` or `{}`.
    private func servedPorts() -> Set<Int>? {
        guard let r = run(["serve", "status", "--json"], 5), r.code == 0,
              let j = try? JSONSerialization.jsonObject(with: Data(r.out.utf8), options: .fragmentsAllowed)
        else { return nil }
        return Set(((j as? [String: Any])?["TCP"] as? [String: Any] ?? [:]).keys.compactMap { Int($0) })
    }

    /// Best effort: fails harmlessly when nothing is served on the port.
    /// true: nothing is served on the port any more ("handler does not exist" means it never was).
    private func off(_ port: Int) -> Bool {
        guard let r = run(["serve", "--https=\(port)", "off"], 10) else { return false }
        return r.code == 0 || r.out.contains("handler does not exist")
    }

    private static func trim(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? "no output" : t.split(whereSeparator: \.isNewline).joined(separator: " ")
    }

    /// The host runs under launchd with a minimal PATH, so also look in the usual install locations.
    public static func findCLI(env: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        let dirs = (env["PATH"] ?? "").split(separator: ":").map { "\($0)/tailscale" }
        return (dirs + ["/usr/local/bin/tailscale", "/opt/homebrew/bin/tailscale",
                        "/Applications/Tailscale.app/Contents/MacOS/Tailscale"])
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// The real CLI. Killed after `timeout`: `serve` can wait indefinitely for an admin to enable HTTPS.
    public static let cli: Runner = { args, timeout in
        guard let exe = findCLI() else { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        let out = Pipe()
        // The App Store CLI refuses to start without TERM, which launchd doesn't set.
        p.environment = ProcessInfo.processInfo.environment.merging(["TERM": "dumb"]) { old, _ in old }
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = out
        p.standardError = out
        do { try p.run() } catch { return (127, "\(error)") }
        let kill = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: kill)
        let data = out.fileHandleForReading.readDataToEndOfFile()  // EOF once it exits or is killed
        p.waitUntilExit()
        kill.cancel()
        let text = String(decoding: data, as: UTF8.self)
        return p.terminationReason == .uncaughtSignal ? (-1, "timed out after \(Int(timeout)) s: \(text)")
                                                     : checked(p.terminationStatus, text)
    }

    /// The App Store CLI reports "GUI failed to start" with exit code 0; that is a failure.
    static func checked(_ code: Int32, _ out: String) -> (code: Int32, out: String) {
        (code == 0 && out.contains("GUI failed to start") ? 1 : code, out)
    }
}
