import Foundation

/// Decodes an array one element at a time: bad entries are dropped and described in `dropped`.
struct Lenient<T: Decodable>: Decodable {
    var items: [T] = [], dropped: [String] = []
    init(from d: Decoder) throws {
        var c = try d.unkeyedContainer()
        while !c.isAtEnd {
            do { items.append(try c.decode(T.self)) }
            catch { dropped.append("\(error)"); _ = try? c.decode(Skip.self) }  // advance past the bad element
        }
    }
    private struct Skip: Decodable { init(from d: Decoder) throws {} }
}

public struct Link: Codable, Sendable, Equatable {
    public let title, url: String
}

public struct Note: Decodable, Sendable, Equatable {
    public let id, title: String
    public let body: String?
    public let url: String?
    public init(id: String, title: String, body: String? = nil, url: String? = nil) {
        self.id = id; self.title = title; self.body = body; self.url = url
    }
}

/// Contents of a worker's `status.json`. Only `heartbeat` and `state` are required; unknown fields are ignored.
public struct ModuleStatus: Decodable, Sendable {
    public let heartbeat: Double
    public let state: String
    public let headline: String?
    public let lines: [String]
    public let links: [Link]
    public let notify: [Note]
    /// Accounts the module is waiting for, e.g. `["claude"]`; names this host does not know are ignored.
    public let needs: [String]
    /// Why entries of `links`/`notify` were dropped; empty when all were valid.
    public let dropped: [String]

    public init(heartbeat: Double, state: String, headline: String? = nil,
                lines: [String] = [], links: [Link] = [], notify: [Note] = [], needs: [String] = []) {
        self.heartbeat = heartbeat; self.state = state; self.headline = headline
        self.lines = lines; self.links = links; self.notify = notify; self.needs = needs; dropped = []
    }

    enum CodingKeys: CodingKey { case heartbeat, state, headline, lines, links, notify, needs }

    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        heartbeat = try c.decode(Double.self, forKey: .heartbeat)
        state = try c.decode(String.self, forKey: .state)
        headline = try c.decodeIfPresent(String.self, forKey: .headline)
        lines = try c.decodeIfPresent([String].self, forKey: .lines) ?? []
        needs = try c.decodeIfPresent([String].self, forKey: .needs) ?? []
        let l = try c.decodeIfPresent(Lenient<Link>.self, forKey: .links)
        let n = try c.decodeIfPresent(Lenient<Note>.self, forKey: .notify)
        links = l?.items ?? []; notify = n?.items ?? []
        dropped = (l?.dropped ?? []).map { "links: \($0)" } + (n?.dropped ?? []).map { "notify: \($0)" }
    }

    /// nil for missing, half-written or invalid data; never throws.
    public static func parse(_ data: Data) -> ModuleStatus? { try? JSONDecoder().decode(ModuleStatus.self, from: data) }
}

/// Ordered best → worst, so `max()` gives the worst state. `.stopped` = intentionally not running (Supervisor.health()).
public enum Health: Comparable, Sendable { case stopped, ok, paused, starting, working, error, stuck }

public func health(status: ModuleStatus?, running: Bool, paused: Bool, startedAt: Date, now: Date,
                   staleAfter: TimeInterval) -> Health {
    if paused { return .paused }
    if !running { return .error }  // exited; supervisor restarts it after the delay
    guard let s = status else { return now.timeIntervalSince(startedAt) < staleAfter ? .starting : .stuck }
    if now.timeIntervalSince1970 - s.heartbeat > staleAfter { return .stuck }
    switch s.state {
    case "working": return .working
    case "error": return .error
    default: return .ok
    }
}

/// Remembers shown notification ids per module (last 200) in UserDefaults key `notified.<id>`.
public struct NotifyLedger {
    let defaults: UserDefaults
    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    public mutating func fresh(_ notes: [Note], module: String) -> [Note] {
        let key = "notified.\(module)"
        var seen = defaults.stringArray(forKey: key) ?? []
        var known = Set(seen)
        let new = notes.filter { known.insert($0.id).inserted }
        guard !new.isEmpty else { return [] }
        seen += new.map(\.id)
        defaults.set(Array(seen.suffix(200)), forKey: key)
        return new
    }
}
