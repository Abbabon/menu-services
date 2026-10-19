import Testing
import Foundation
@testable import MenuCore

private func decode(_ s: String) -> ModuleStatus? { ModuleStatus.parse(Data(s.utf8)) }

@Test func halfWrittenStatusIsNil() {
    #expect(decode(#"{"heartbeat": 1760000000, "state": "o"#) == nil)
    #expect(decode("") == nil)
    #expect(decode(#"{"state": "ok"}"#) == nil)  // heartbeat required
}

@Test func unknownFieldsIgnoredAndArraysDefault() throws {
    let s = try #require(decode(#"{"heartbeat": 5, "state": "working", "extra": {"x": 1}, "notify": [{"id": "a", "title": "A"}]}"#))
    #expect(s.state == "working" && s.headline == nil && s.lines.isEmpty && s.links.isEmpty)
    #expect(s.notify.map(\.id) == ["a"] && s.notify[0].url == nil)
}

@Test func healthRules() {
    let t0 = Date(timeIntervalSince1970: 1000)
    func st(_ hb: Double, _ state: String = "ok") -> ModuleStatus { ModuleStatus(heartbeat: hb, state: state) }
    func h(_ s: ModuleStatus?, running: Bool = true, paused: Bool = false, at: Double) -> Health {
        health(status: s, running: running, paused: paused, startedAt: t0, now: Date(timeIntervalSince1970: at), staleAfter: 10)
    }
    #expect(h(nil, at: 1005) == .starting)
    #expect(h(nil, at: 1011) == .stuck)
    #expect(h(st(1000), at: 1005) == .ok)
    #expect(h(st(1000, "working"), at: 1005) == .working)
    #expect(h(st(1000, "error"), at: 1005) == .error)
    #expect(h(st(1000), at: 1020) == .stuck)  // stale heartbeat
    #expect(h(st(1000), paused: true, at: 1005) == .paused)
    #expect(h(st(1000, "error"), running: false, paused: true, at: 9999) == .paused)
    #expect(h(nil, running: false, at: 1005) == .error)  // crashed, waiting for restart
    #expect([Health.ok, .stuck, .working].max() == .stuck)
}

@Test func ledgerReturnsEachIdOnce() {
    let suite = UUID().uuidString
    let d = UserDefaults(suiteName: suite)!
    defer { d.removePersistentDomain(forName: suite) }
    func n(_ id: String) -> Note { Note(id: id, title: id) }
    var l = NotifyLedger(defaults: d)
    #expect(l.fresh([n("a"), n("b"), n("a")], module: "m").map(\.id) == ["a", "b"])
    #expect(l.fresh([n("a"), n("c")], module: "m").map(\.id) == ["c"])
    #expect(l.fresh([n("a")], module: "other").map(\.id) == ["a"])
    var l2 = NotifyLedger(defaults: d)  // persisted
    #expect(l2.fresh([n("b")], module: "m").isEmpty)
    _ = l2.fresh((0..<250).map { n("x\($0)") }, module: "m")
    #expect(d.stringArray(forKey: "notified.m")?.count == 200)
}

@Test func badLinkAndNotifyEntriesAreDroppedNotFatal() throws {
    let s = try #require(decode(#"""
    {"heartbeat": 5, "state": "ok",
     "links": [{"title": "A", "url": "u"}, {"title": "no url"}, 7, {"title": "B", "url": "v"}],
     "notify": [{"id": "a"}, {"id": "b", "title": "B"}]}
    """#))
    #expect(s.links.map(\.title) == ["A", "B"])
    #expect(s.notify.map(\.id) == ["b"])
    #expect(s.dropped.count == 3)
}
