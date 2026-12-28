import Foundation

public struct ActionRun: Codable, Sendable, Equatable {
    public let state: String   // running|ok|failed
    public let detail: String?
    public let at: Double
    public init(state: String, detail: String? = nil, at: Double) { self.state = state; self.detail = detail; self.at = at }
}

public struct HomeAction: Encodable, Sendable {
    public let index: Int
    public let title: String
    public let kind: String   // run|link
    public let url: String?
    public let last: ActionRun?
}

public struct HomeModule: Encodable, Sendable {
    public let id, name, icon, health: String
    public let paused: Bool
    public let headline: String?
    public let lines: [String]
    public let links: [Link]
    public let open: String?
    public let actions: [HomeAction]
}

public struct HomeAccount: Encodable, Sendable {
    public struct Login: Encodable, Sendable { public let url, code: String?; public let wantsCode: Bool }
    public let id, name, text: String
    public let signedIn: Bool
    public let waiting: Int      // modules waiting for this account
    public let login: Login?     // set while a sign-in runs
    public let failure: String?  // why the last sign-in failed
    public init(_ a: Account, _ s: AccountState, waiting: Int, login: AccountLogin?, failure: String?) {
        id = a.rawValue; name = a.name; text = s.text; self.waiting = waiting; self.failure = failure
        if case .signedIn = s { signedIn = true } else { signedIn = false }
        self.login = login.map { Login(url: $0.url, code: $0.code, wantsCode: a == .claude) }
    }
}

public enum Homepage {
    public static let tailnetID = "_homepage"   // can't collide: ids match [a-z0-9-]+

    public enum Control: Equatable { case pause, resume, restart, action(Int) }
    public enum AccountControl: String, Sendable { case login, cancel, code }
    public enum Route: Equatable { case account(Account, AccountControl), page, state, icon(String), control(String, Control) }

    static func validID(_ s: some StringProtocol) -> Bool {
        !s.isEmpty && s.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" }
    }

    public static func route(method: String, path: String) -> Route? {
        let p = path.split(separator: "/", omittingEmptySubsequences: false).dropFirst().map(String.init)
        if method == "GET" {
            if p == [""] { return .page }
            if p == ["api", "state"] { return .state }
            if p.count == 2, p[0] == "icon", validID(p[1]) { return .icon(p[1]) }
            return nil
        }
        if method == "POST", p.count == 4, p[0] == "api", p[1] == "accounts",
           let a = Account(rawValue: p[2]), let c = AccountControl(rawValue: p[3]) { return .account(a, c) }
        guard method == "POST", p.count >= 4, p[0] == "api", p[1] == "modules", validID(p[2]) else { return nil }
        let id = p[2]
        if p.count == 4 {
            switch p[3] {
            case "pause": return .control(id, .pause)
            case "resume": return .control(id, .resume)
            case "restart": return .control(id, .restart)
            default: return nil
            }
        }
        if p.count == 5, p[3] == "actions", !p[4].isEmpty, p[4].allSatisfy({ $0.isASCII && $0.isNumber }), let n = Int(p[4]) {
            return .control(id, .action(n))
        }
        return nil
    }

    /// True for every spelling of the Mac's own loopback: localhost, *.localhost, 127/8 (any inet_aton form),
    /// 0.0.0.0, and IPv6 ::1 / :: / v4-mapped ::ffff:127.x in any notation. `host` is lowercased, trailing dot stripped.
    static func isLoopback(_ host: String) -> Bool {
        if host.hasPrefix("[") && host.hasSuffix("]") {
            var a = in6_addr()
            guard inet_pton(AF_INET6, String(host.dropFirst().dropLast()), &a) == 1 else { return false }
            let b = withUnsafeBytes(of: a) { Array($0) }
            if b[..<15].allSatisfy({ $0 == 0 }) { return b[15] <= 1 }   // :: and ::1
            let v4Zero = b[12...].allSatisfy { $0 == 0 }
            if b[..<12].allSatisfy({ $0 == 0 }) { return b[12] == 127 || v4Zero }   // ::127.x (v4-compatible)
            return b[..<10].allSatisfy { $0 == 0 } && b[10] == 0xff && b[11] == 0xff && (b[12] == 127 || v4Zero)
        }
        if host == "localhost" || host.hasSuffix(".localhost") { return true }
        var a = in_addr()
        guard inet_aton(host, &a) == 1 else { return false }
        let v = UInt32(bigEndian: a.s_addr)
        return v >> 24 == 127 || v == 0
    }

    /// Link as the phone should see it: loopback URLs on `ownPort` move to `tailnetURL`, other loopback URLs and
    /// Mac-local paths are hidden (nil), scripting schemes are hidden, everything else is unchanged.
    public static func phoneURL(_ s: String, ownPort: Int?, tailnetURL: String?) -> String? {
        // What a browser would see: no leading/trailing junk, no tabs/newlines anywhere (interior spaces stay).
        let t = String(String.UnicodeScalarView(s.unicodeScalars.filter { $0 != "\t" && $0 != "\n" && $0 != "\r" }))
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
        guard let colon = t.firstIndex(of: ":"), let first = t.first, first.isASCII, first.isLetter,
              t[..<colon].allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "+.-".contains($0)) })
        else { return nil }   // no scheme: relative or absolute path, "~/..."
        let scheme = t[..<colon].lowercased()
        if ["file", "javascript", "data", "vbscript"].contains(scheme) { return nil }
        guard scheme == "http" || scheme == "https" else { return s }
        // Browsers treat any run of / and \ (or none) after "http:" as the authority marker.
        let afterColon = t[t.index(after: colon)...].drop { $0 == "/" || $0 == "\\" }
        let end = afterColon.firstIndex { "/\\?#".contains($0) } ?? afterColon.endIndex
        let hostPort = afterColon[..<end].split(separator: "@", omittingEmptySubsequences: false).last ?? ""
        guard !hostPort.isEmpty else { return nil }
        var rest = String(afterColon[end...])
        if rest.hasPrefix("\\") { rest = "/" + rest.dropFirst() }
        var host = hostPort, portText: Substring? = nil
        if hostPort.hasPrefix("[") {
            guard let close = hostPort.firstIndex(of: "]") else { return nil }
            host = hostPort[...close]
            let tail = hostPort[hostPort.index(after: close)...]
            if tail.hasPrefix(":") { portText = tail.dropFirst() } else if !tail.isEmpty { return nil }
        } else if let c = hostPort.lastIndex(of: ":") {
            host = hostPort[..<c]; portText = hostPort[hostPort.index(after: c)...]
        }
        // Browsers decode %-escapes and IDNA/fullwidth forms in hosts; we can't tell where those land, so hide them.
        guard !host.contains("%"), host.unicodeScalars.allSatisfy(\.isASCII) else { return nil }
        var h = host.lowercased()
        if !h.hasPrefix("["), h.hasSuffix(".") { h.removeLast() }
        guard isLoopback(h) else { return s }
        let port = portText.map { $0.isEmpty ? nil : Int($0) } ?? (scheme == "http" ? 80 : 443)
        guard let port, port == ownPort, var base = tailnetURL else { return nil }
        while base.hasSuffix("/") { base.removeLast() }
        return base + rest
    }

    public static func module(_ m: Manifest, status: ModuleStatus?, health: Health, paused: Bool,
                              openURL: String?, runs: [Int: ActionRun]) -> HomeModule {
        let links = (status?.links ?? []).compactMap { l in
            phoneURL(l.url, ownPort: m.port, tailnetURL: openURL).map { Link(title: l.title, url: $0) }
        }
        let actions = m.actions.enumerated().compactMap { i, a -> HomeAction? in
            switch a {
            case .signal(let t, _), .exec(let t, _):
                return HomeAction(index: i, title: t, kind: "run", url: nil, last: runs[i])
            case .open(let t, let u):
                return phoneURL(u, ownPort: m.port, tailnetURL: openURL).map { HomeAction(index: i, title: t, kind: "link", url: $0, last: nil) }
            }
        }
        return HomeModule(id: m.id, name: m.name, icon: m.icon, health: String(describing: health), paused: paused,
                          headline: status?.headline, lines: status?.lines ?? [], links: links, open: m.homepageOpen ? openURL : nil, actions: actions)
    }

    /// Problems first (stuck, error), then paused, then the rest; by name within a group.
    public static func sorted(_ ms: [HomeModule]) -> [HomeModule] {
        func rank(_ h: String) -> Int { h == "stuck" ? 0 : h == "error" ? 1 : h == "paused" ? 2 : 3 }
        return ms.sorted { (rank($0.health), $0.name) < (rank($1.health), $1.name) }
    }

    public static func origins(port: Int, tailnetURL: String?) -> Set<String> {
        var tail = tailnetURL ?? ""
        while tail.hasSuffix("/") { tail.removeLast() }
        return Set(["http://127.0.0.1:\(port)", "http://localhost:\(port)"] + (tail.isEmpty ? [] : [tail]))
    }

    /// nil = allowed, else the HTTP status to answer with.
    public static func reject(_ r: HTTPRequest, origins: Set<String>) -> Int? {
        let lower = Set(origins.map { $0.lowercased() })
        let hosts = Set(lower.compactMap { $0.components(separatedBy: "://").last })
        guard let host = r.headers["host"]?.lowercased(), hosts.contains(host) else { return 403 }   // DNS rebinding
        guard r.method != "GET" else { return nil }
        guard let origin = r.headers["origin"]?.lowercased(), lower.contains(origin) else { return 403 }
        let type = (r.headers["content-type"] ?? "").split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased()
        return type == "application/json" ? nil : 415
    }

    public static func validate(_ c: Control, manifest: Manifest?, paused: Bool, title: String? = nil) -> (status: Int, error: String)? {
        guard let manifest else { return (404, "no such module") }
        guard case .action(let i) = c else { return nil }
        guard manifest.actions.indices.contains(i) else { return (404, "no such action") }
        guard title == manifest.actions[i].title else { return (409, "actions changed, reload") }  // stale index or old page
        if case .open = manifest.actions[i] { return (400, "not a runnable action") }
        return paused ? (409, "module is paused") : nil
    }
}
