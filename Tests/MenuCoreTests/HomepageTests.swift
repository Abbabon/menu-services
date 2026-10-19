import Testing
import Foundation
@testable import MenuCore

private let t = "https://mac.ts.net:8791"

private func mf(_ name: String, actions: [Action] = [], port: Int? = nil) -> Manifest {
    Manifest(id: name, name: name, icon: "x", run: ["true"], cwd: URL(fileURLWithPath: "/"), env: [:], staleAfter: 10,
             actions: actions, file: URL(fileURLWithPath: "/m.toml"), port: port)
}

private func req(_ method: String, _ path: String, _ h: [String: String]) -> HTTPRequest {
    HTTPRequest(method: method, path: path, headers: h, body: Data())
}

@Test func phoneURLVariants() {
    func p(_ s: String, own: Int? = 8791, url: String? = t) -> String? { Homepage.phoneURL(s, ownPort: own, tailnetURL: url) }
    #expect(p("http://127.0.0.1:8791/chat?id=3#m") == t + "/chat?id=3#m")
    #expect(p("HTTP://LOCALHOST:8791/") == t + "/")
    #expect(p("http://[::1]:8791/x") == t + "/x")
    #expect(p("http://127.0.0.1:8791") == t)
    #expect(p("http://localhost/") == nil)
    #expect(p("http://127.0.0.1:9999/x") == nil)
    #expect(p("http://127.0.0.1:8791/x", url: nil) == nil)
    for s in ["~/notes/a.md", "/Users/someone/x", "file:///Users/someone/x", "notes/today.md"] { #expect(p(s) == nil) }
    for s in ["obsidian://open?vault=MyVault&file=Voice%2Fa.md", "https://example.com/a", "shortcuts://run-shortcut?name=X"] {
        #expect(p(s) == s)
    }
}

@Test func moduleRowFiltersAndKeepsIndexes() {
    let m = mf("w", actions: [.signal(title: "Go", SIGUSR1), .open(title: "Cfg", "~/cfg.toml"),
                              .open(title: "Web", "http://127.0.0.1:8791/"), .exec(title: "Retry", ["true"])], port: 8791)
    let row = Homepage.module(m, status: nil, health: .stuck, paused: false, openURL: t,
                              runs: [3: ActionRun(state: "failed", detail: "boom", at: 1)])
    #expect(row.actions.map(\.index) == [0, 2, 3])
    #expect(row.actions[1].kind == "link" && row.actions[1].url == t + "/")
    #expect(row.actions[2].last?.detail == "boom")
    #expect(row.health == "stuck")
}

@Test func openButtonHiddenWhenHomepageOpenFalse() {
    var m = mf("w", actions: [.open(title: "Web", "http://127.0.0.1:8791/x")], port: 8791)
    #expect(Homepage.module(m, status: nil, health: .ok, paused: false, openURL: t, runs: [:]).open == t)
    m.homepageOpen = false
    let row = Homepage.module(m, status: nil, health: .ok, paused: false, openURL: t, runs: [:])
    #expect(row.open == nil && row.actions.first?.url == t + "/x")
}

@Test func sortPutsProblemsFirst() {
    let rows = [("b", Health.ok), ("a", .paused), ("z", .error), ("c", .stuck), ("d", .working)].map {
        Homepage.module(mf($0.0), status: nil, health: $0.1, paused: false, openURL: nil, runs: [:])
    }
    #expect(Homepage.sorted(rows).map(\.name) == ["c", "z", "a", "b", "d"])
}

@Test func routes() {
    #expect(Homepage.route(method: "POST", path: "/api/modules/voice/actions/2") == .control("voice", .action(2)))
    #expect(Homepage.route(method: "GET", path: "/api/modules/voice/restart") == nil)
    #expect(Homepage.route(method: "POST", path: "/api/modules/voice/actions/x") == nil)
    #expect(Homepage.route(method: "GET", path: "/icon/voice") == .icon("voice"))
    #expect(Homepage.route(method: "GET", path: "/") == .page)
    #expect(Homepage.route(method: "GET", path: "/api/state") == .state)
    #expect(Homepage.route(method: "POST", path: "/api/modules/voice/pause") == .control("voice", .pause))
}

@Test func rejectChecksHostOriginAndContentType() {
    let o = Homepage.origins(port: 8700, tailnetURL: "https://mac.ts.net:8700")
    #expect(Homepage.reject(req("GET", "/api/state", ["host": "127.0.0.1:8700"]), origins: o) == nil)
    #expect(Homepage.reject(req("GET", "/api/state", ["host": "mac.ts.net:8700"]), origins: o) == nil)
    #expect(Homepage.reject(req("GET", "/api/state", ["host": "evil.test:8700"]), origins: o) == 403)
    let h = ["host": "mac.ts.net:8700", "content-type": "application/json"]
    #expect(Homepage.reject(req("POST", "/x", h), origins: o) == 403)
    #expect(Homepage.reject(req("POST", "/x", h.merging(["origin": "null"]) { $1 }), origins: o) == 403)
    #expect(Homepage.reject(req("POST", "/x", h.merging(["origin": "https://evil.test"]) { $1 }), origins: o) == 403)
    let ok = h.merging(["origin": "https://mac.ts.net:8700"]) { $1 }
    #expect(Homepage.reject(req("POST", "/x", ok.merging(["content-type": "text/plain"]) { $1 }), origins: o) == 415)
    #expect(Homepage.reject(req("POST", "/x", ok.merging(["content-type": "application/json; charset=utf-8"]) { $1 }), origins: o) == nil)
}

@Test func validateRejectsStaleControls() {
    let m = mf("v", actions: [.signal(title: "Go", SIGUSR1), .open(title: "Cfg", "/x")])
    #expect(Homepage.validate(.restart, manifest: nil, paused: false)?.status == 404)
    #expect(Homepage.validate(.action(5), manifest: m, paused: false, title: "Go")?.status == 404)
    #expect(Homepage.validate(.action(1), manifest: m, paused: false, title: "Cfg")?.status == 400)
    #expect(Homepage.validate(.action(0), manifest: m, paused: true, title: "Go")?.status == 409)
    #expect(Homepage.validate(.action(0), manifest: m, paused: false, title: "Go") == nil)
    #expect(Homepage.validate(.action(0), manifest: m, paused: false, title: "Cfg")?.error == "actions changed, reload")
    #expect(Homepage.validate(.action(0), manifest: m, paused: false)?.status == 409)  // old page: no title
    #expect(Homepage.validate(.pause, manifest: m, paused: true) == nil)
}

@Test func phoneURLLoopbackSpellingsAndSchemes() {
    func p(_ s: String, url: String? = t) -> String? { Homepage.phoneURL(s, ownPort: 8791, tailnetURL: url) }
    for h in ["localhost.", "127.0.0.2", "127.1", "0.0.0.0", "[::ffff:127.0.0.1]", "[0:0:0:0:0:0:0:1]", "foo.localhost", "LocalHost"] {
        #expect(p("http://\(h):8791/x") == t + "/x", "\(h) own port")
        #expect(p("http://\(h):9999/x") == nil, "\(h) other port")
    }
    #expect(p("http://127.0.0.1.evil.com:8791/") == "http://127.0.0.1.evil.com:8791/")
    for u in ["http:127.0.0.1:8791/a", "http:/127.0.0.1:8791/a", "http:\\\\127.0.0.1:8791\\a", "https:///127.0.0.1:8791/a"] {
        #expect(p(u) == t + "/a", "\(u)")
    }
    #expect(p("http://") == nil)
    #expect(p("http:/") == nil)
    for u in ["javascript:alert(1)", "JaVaScRiPt:alert(1)", "  \tjavascript:alert(1)", "java\nscript:alert(1)", "data:text/html,x", "vbscript:x"] {
        #expect(p(u) == nil, "\(u)")
    }
    #expect(p("http://evil@127.0.0.1:8791/z") == t + "/z")
    #expect(p("http://evil@127.0.0.1:9999/z") == nil)
    #expect(p("http://127.0.0.1:8791@evil.com/") == "http://127.0.0.1:8791@evil.com/")
    #expect(Homepage.phoneURL("https://localhost/q", ownPort: 443, tailnetURL: "https://mac.ts.net:443") == "https://mac.ts.net:443/q")
    #expect(Homepage.phoneURL("http://127.0.0.1:8791/x", ownPort: 8791, tailnetURL: t + "/") == t + "/x")
    #expect(Homepage.origins(port: 8700, tailnetURL: "https://mac.ts.net:8700/").contains("https://mac.ts.net:8700"))
}

@Test func rejectHostEdgeCases() {
    let o = Homepage.origins(port: 8700, tailnetURL: "https://mac.ts.net:8700")
    func g(_ h: String?) -> Int? { Homepage.reject(req("GET", "/", h.map { ["host": $0] } ?? [:]), origins: o) }
    #expect(g("MAC.ts.net:8700") == nil)
    #expect(g("mac.ts.net.:8700") == 403)
    #expect(g("mac.ts.net:8701") == 403)
    #expect(g("mac.ts.net") == 403)
    #expect(g(nil) == 403)
}

@Test func routeRejectsNonAsciiAndTraversal() {
    #expect(Homepage.route(method: "POST", path: "/api/modules/Bad_ID/pause") == nil)
    #expect(Homepage.route(method: "GET", path: "/icon/../x") == nil)
    #expect(Homepage.route(method: "GET", path: "/icon/vo\u{131}ce") == nil)
    #expect(Homepage.route(method: "POST", path: "/api/modules/voice/actions/\u{663}") == nil)
}

@Test func phoneURLEncodedHostsAndPathSpaces() {
    func p(_ s: String) -> String? { Homepage.phoneURL(s, ownPort: 8791, tailnetURL: t) }
    for u in ["http://%31%32%37.0.0.1:8791/", "http://localhost%2e:8791/", "http://127\u{3002}0\u{3002}0\u{3002}1:9999/",
              "http://\u{FF4C}\u{FF4F}\u{FF43}\u{FF41}\u{FF4C}\u{FF48}\u{FF4F}\u{FF53}\u{FF54}:9999/"] {
        #expect(p(u) == nil, "\(u)")
    }
    for h in ["[::ffff:0.0.0.0]", "[::127.0.0.1]", "[::ffff:7f00:1]"] {
        #expect(p("http://\(h):8791/x") == t + "/x", "\(h)")
        #expect(p("http://\(h):9999/x") == nil, "\(h) other port")
    }
    #expect(p("http://127.0.0.1:8791/a b?q=x y#f g") == t + "/a b?q=x y#f g")
    #expect(p("https://example.com/a b") == "https://example.com/a b")
}
