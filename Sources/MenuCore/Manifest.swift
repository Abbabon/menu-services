import Foundation
import TOMLKit

public struct ManifestError: Error, CustomStringConvertible {
    public let description: String
    init(_ d: String) { description = d }
}

public enum Action: Sendable {
    case signal(title: String, Int32)
    case exec(title: String, [String])
    case open(title: String, String)

    public var title: String {
        switch self {
        case .signal(let t, _), .exec(let t, _), .open(let t, _): return t
        }
    }
}

public struct Manifest: Sendable {
    public let id, name, icon: String
    public let run: [String]
    public let cwd: URL
    public let env: [String: String]
    public let staleAfter: TimeInterval
    public let actions: [Action]
    public let file: URL  // real (symlink-resolved) path
    public var port: Int? = nil   // loopback HTTP port the worker serves
    public var tailnet = true     // expose `port` on the tailnet (host runs `tailscale serve`)
    public var homepageOpen = true  // show the homepage's Open button for `port`
    public var migrate: [String] = []        // absolute paths (inside HOME) that must travel to another Mac
    public var keychain: [KeychainItem] = [] // generic-password items that must travel
    public var migrateExclude: [String] = [] // rsync-style name patterns skipped inside `migrate` directories
    public var setup: [String] = []          // argv rebuilding deps after import (run in the manifest dir)
    public var migrateNotes: [String] = []   // prerequisites / post-move steps listed in MIGRATION.md

    public struct KeychainItem: Sendable, Codable, Equatable { public let service, account: String }

    /// Expands a leading `~` (and a `~` after each `:`, for PATH-style lists) against `home`.
    static func tilde(_ s: String, home: String) -> String {
        s.split(separator: ":", omittingEmptySubsequences: false).map { seg -> String in
            seg == "~" || seg.hasPrefix("~/") ? home + seg.dropFirst() : String(seg)
        }.joined(separator: ":")
    }

    /// The port to expose with `tailscale serve`, if any.
    public var tailnetPort: Int? { tailnet ? port : nil }

    static let signals: [String: Int32] = [
        "USR1": SIGUSR1, "USR2": SIGUSR2, "HUP": SIGHUP, "INFO": SIGINFO, "TERM": SIGTERM, "INT": SIGINT,
    ]

    public static func load(_ url: URL, home: String = Paths.home()) throws -> Manifest {
        let file = url.resolvingSymlinksInPath()
        let dir = file.deletingLastPathComponent()
        let t: TOMLTable
        do { t = try TOMLTable(string: String(contentsOf: file, encoding: .utf8)) }
        catch { throw ManifestError("cannot read \(file.path): \(error)") }

        guard t["contract"]?.int == 1 else { throw ManifestError("unknown contract (expected contract = 1)") }
        guard let id = t["id"]?.string, id.range(of: "^[a-z0-9-]+$", options: .regularExpression) != nil
        else { throw ManifestError("bad id (must match [a-z0-9-]+)") }
        guard let name = t["name"]?.string, !name.isEmpty else { throw ManifestError("missing name") }

        // Relative paths containing a slash resolve from the real manifest dir; bare commands go through PATH.
        func resolve(_ raw: [String]) -> [String] {
            let argv = raw.map { tilde($0, home: home) }
            guard let first = argv.first, first.contains("/"), !first.hasPrefix("/") else { return argv }
            return [dir.appendingPathComponent(first).standardizedFileURL.path] + argv.dropFirst()
        }
        func strings(_ v: TOMLValueConvertible?) -> [String]? {
            guard let a = v?.array else { return nil }
            let s = a.compactMap { $0.string }
            return s.count == a.count ? s : nil
        }

        guard let runRaw = strings(t["run"]), !runRaw.isEmpty else { throw ManifestError("run must be a non-empty string array") }

        let cwd = URL(fileURLWithPath: tilde(t["cwd"]?.string ?? ".", home: home), relativeTo: dir).standardizedFileURL
        var env: [String: String] = [:]
        for (k, v) in t["env"]?.table ?? TOMLTable() {
            if let s = v.string { env[k] = tilde(s, home: home) }
            else if let i = v.int { env[k] = String(i) }
            else if let d = v.double { env[k] = String(d) }
            else if let b = v.bool { env[k] = String(b) }
            else { throw ManifestError("env.\(k) must be a string, number or boolean") }
        }
        var staleAfter: TimeInterval = 120
        if let v = t["stale_after_sec"] {
            guard let n = v.int.map(Double.init) ?? v.double, n > 0
            else { throw ManifestError("stale_after_sec must be a number greater than 0") }
            staleAfter = n
        }

        var port: Int?
        if let v = t["port"] {
            guard let n = v.int, (1...65535).contains(n) else { throw ManifestError("port must be an integer 1-65535") }
            guard n != Ports.homepage else { throw ManifestError("port \(n) is reserved for the Menu Services homepage") }
            port = n
        }
        var tailnet = true
        if let v = t["tailnet"] {
            guard let b = v.bool else { throw ManifestError("tailnet must be true or false") }
            tailnet = b
        }
        var homepageOpen = true
        if let v = t["homepage_open"] {
            guard let b = v.bool else { throw ManifestError("homepage_open must be true or false") }
            homepageOpen = b
        }

        let realHome = URL(fileURLWithPath: home).resolvingSymlinksInPath().path
        var migrate: [String] = []
        if t["migrate"] != nil {
            guard let raw = strings(t["migrate"]) else { throw ManifestError("migrate must be a string array") }
            for r in raw {
                let p = URL(fileURLWithPath: tilde(r, home: home), relativeTo: dir).standardizedFileURL.path
                guard p.hasPrefix(realHome + "/") || p.hasPrefix(home + "/")
                else { throw ManifestError("migrate path '\(r)' must be inside \(home)") }
                migrate.append(p)
            }
        }
        var migrateExclude: [String] = []
        if t["migrate_exclude"] != nil {
            guard let raw = strings(t["migrate_exclude"]) else { throw ManifestError("migrate_exclude must be a string array") }
            migrateExclude = raw
        }
        var keychain: [KeychainItem] = []
        if t["keychain"] != nil {
            guard let raw = strings(t["keychain"]) else { throw ManifestError("keychain must be a string array") }
            for r in raw {
                guard let i = r.firstIndex(of: "/"), i != r.startIndex, r.index(after: i) != r.endIndex
                else { throw ManifestError("keychain entry '\(r)' must be \"service/account\"") }
                keychain.append(KeychainItem(service: String(r[..<i]), account: String(r[r.index(after: i)...])))
            }
        }
        var setup: [String] = []
        if t["setup"] != nil {
            guard let raw = strings(t["setup"]), !raw.isEmpty else { throw ManifestError("setup must be a non-empty string array") }
            setup = resolve(raw)
        }

        var migrateNotes: [String] = []
        if t["migrate_notes"] != nil {
            guard let raw = strings(t["migrate_notes"]) else { throw ManifestError("migrate_notes must be a string array") }
            migrateNotes = raw
        }

        var actions: [Action] = []
        for a in t["actions"]?.array ?? [] {
            guard let at = a.table, let title = at["title"]?.string else { throw ManifestError("action missing title") }
            let kinds = ["signal", "exec", "open"].filter { at[$0] != nil }
            guard kinds.count == 1 else { throw ManifestError("action '\(title)' must have exactly one of signal, exec, open") }
            switch kinds[0] {
            case "signal":
                guard let n = at["signal"]?.string, let sig = signals[n]
                else { throw ManifestError("action '\(title)': unknown signal name '\(at["signal"]?.string ?? "?")'") }
                actions.append(.signal(title: title, sig))
            case "exec":
                guard let argv = strings(at["exec"]), !argv.isEmpty else { throw ManifestError("action '\(title)': exec must be a non-empty string array") }
                actions.append(.exec(title: title, resolve(argv)))
            default:
                guard let p = at["open"]?.string else { throw ManifestError("action '\(title)': open must be a string") }
                actions.append(.open(title: title, tilde(p, home: home)))
            }
        }

        return Manifest(id: id, name: name, icon: t["icon"]?.string ?? "gearshape", run: resolve(runRaw), cwd: cwd,
                        env: env, staleAfter: staleAfter,
                        actions: actions, file: file, port: port, tailnet: tailnet, homepageOpen: homepageOpen,
                        migrate: migrate, keychain: keychain, migrateExclude: migrateExclude, setup: setup, migrateNotes: migrateNotes)
    }
}
