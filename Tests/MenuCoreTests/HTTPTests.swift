import Testing
import Foundation
@testable import MenuCore

@Test func parseWaitsForBody() {
    let head = "POST /api/x?a=1 HTTP/1.1\r\nHost: 127.0.0.1\r\nOrigin: http://127.0.0.1:8700\r\nContent-Length: 2\r\n\r\n"
    guard case .incomplete = HTTPRequest.parse(Data((head + "{").utf8)) else { Issue.record("expected incomplete"); return }
    guard case .done(let r) = HTTPRequest.parse(Data((head + "{}").utf8)) else { Issue.record("expected done"); return }
    #expect(r.method == "POST" && r.path == "/api/x" && r.headers["origin"] != nil && r.body == Data("{}".utf8))
}

@Test func parseRejectsGarbage() {
    guard case .invalid = HTTPRequest.parse(Data("NOT HTTP\r\n\r\n".utf8)) else { Issue.record("expected invalid"); return }
}

@Test func serverRoundTrip() async throws {
    let s = HTTPServer(port: 0) { r, reply in reply(.json(200, ["path": r.path])) }
    try s.start()
    defer { s.stop() }
    var port: Int?
    for _ in 0..<50 { port = s.port; if port != nil { break }; try await Task.sleep(nanoseconds: 100_000_000) }
    let p = try #require(port)
    let (data, resp) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(p)/hello")!)
    #expect((resp as? HTTPURLResponse)?.statusCode == 200)
    #expect(String(decoding: data, as: UTF8.self) == #"{"path":"/hello"}"#)
    #expect(isListening(port: p))
    s.stop()
    var down = false
    for _ in 0..<20 { if !isListening(port: p) { down = true; break }; try await Task.sleep(nanoseconds: 100_000_000) }
    #expect(down)
}

@Test func parseRejectsSmugglingShapes() {
    let bad = [
        "POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n",
        "POST / HTTP/1.1\r\nContent-Length: 2\r\nContent-Length: 2\r\n\r\n{}",
        "POST / HTTP/1.1\r\nContent-Length : 2\r\n\r\n{}",
    ]
    for r in bad {
        guard case .invalid = HTTPRequest.parse(Data(r.utf8)) else { Issue.record("expected invalid: \(r)"); continue }
    }
}

@Test func outOfRangePortThrows() {
    for p in [-1, 65536, 99999] {
        let s = HTTPServer(port: p) { _, reply in reply(.json(200, ["ok": true])) }
        #expect(throws: (any Error).self) { try s.start() }
        #expect(s.failure != nil)
    }
}
